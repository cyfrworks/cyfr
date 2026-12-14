# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BudgetCounter do
  @moduledoc """
  The slots behind a `Prima.Authority.Budget`, and so its count, and
  behind a turn's places (`t:count/0`), for every CYFR this BEAM serves.

  Each held slot is one row of a table that outlives
  `Sanctum.Authority.BudgetGuard`: `{{instance_id, budget_id, key},
  holder, charge, monitor_ref, activation, written}`, keyed by the CYFR
  whose budget it is, its holder the process whose death gives it back,
  its charge the waiting call's row given back with it, the reference of
  the guard's monitor on the holder, the opening that took it, and
  whether the charge row its key names has been written
  (`charge_written/3`), which a settlement requires before it gives the
  slot back (`Sanctum.Authority.release_settled/2`). A budget
  is its CYFR's: two CYFRs whose files name the same budget id each count
  only their own slots, and a key held in one is free in the other. A
  slot answers only to the opening that took it: a lookup, take or
  release made under another activation of its CYFR finds no slot of its
  own. A budget's count is the number of its CYFR's rows, whichever
  opening took them, shared by every Authority in the tree that carries
  the id, so the table holds only budgets with work in flight and a guard
  that starts again finds every slot still held.

  The table is protected: every process reads it, and only the process
  that owns it writes. The guard owns it while it runs, taking it at its
  start (`claim/0`, which hands it to the registered guard and no other
  process), so no code but the guard takes, watches, marks or
  gives back a slot, one call at a time, and a count and the insert it
  admits are never interleaved with another take. This module's process
  creates the table and is its heir: it holds the table while no guard
  runs and hands it to the guard that starts next. While it holds the
  table it writes one thing, the give-back of a slot whose holder let it
  go while no guard ran (`release_unguarded/3`), and never a take or a
  mark. It starts before the guard, and each is restarted on its own
  (`Sanctum.Supervisor`). A keeper that starts while the guard owns the
  table is named its heir again by the guard
  (`Sanctum.Authority.BudgetGuard.adopt_keeper/0`), asked again each
  second while the guard is too busy to answer, and one that finds no
  table creates an empty one. So the table, and with it every slot, is
  lost only when the guard and its keeper end together; nothing rebuilds
  it then. Each budget's count then reads 0 while its holders live: a
  run's children are still held to their reservation's cap by its charge
  rows (`Sanctum.Authority.take_charge/5`), and a turn's places, which
  hold no row, are free again until their calls end.
  """

  use GenServer

  alias Prima.Instance

  @table __MODULE__

  # The gift every hand-over of the table carries, so its new owner tells
  # it from any other table's.
  @gift __MODULE__

  # How long a keeper waits to ask a guard too busy to answer again.
  @adopt_again_ms 1_000

  @typedoc """
  What a count of slots is kept under: a run's budget, by its id
  (`Prima.Authority.Budget`), or a turn's places at one fence,
  `{:turn, turn_id, fence}` (`Sanctum.Authority.take_turn_place/4`), a
  term no budget's id can equal.
  """
  @type count :: String.t() | {:turn, String.t(), integer()}

  @typedoc "A count and its cap: a `Prima.Authority.Budget`, or a turn's places."
  @type slots :: %{
          required(:id) => count(),
          required(:cap) => non_neg_integer(),
          optional(atom()) => term()
        }

  @typedoc "A held slot: its CYFR's id, its count, its key, its holder, its charge and the guard's monitor on the holder."
  @type slot ::
          {instance_id :: String.t(), budget_id :: count(), key :: String.t(), holder :: pid(),
           charge :: term(), monitor_ref :: reference() | nil}

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Hand the table to the calling process when it is the process registered
  as `Sanctum.Authority.BudgetGuard`, the guard as it starts, which then
  owns it and alone writes it. Called once per guard, from its `init/1`,
  where its name is already registered. Any other caller is refused
  `{:error, :not_the_guard}` and the table stays here. A guard's name is
  free only once its table has come back here.
  """
  @spec claim() :: :ok | {:error, :not_the_guard}
  def claim, do: GenServer.call(__MODULE__, :claim)

  @doc """
  Give back `instance`'s slot of `budget_id` under `key` while no guard
  runs, the table then held here: a release the guard could not answer
  (`Sanctum.Authority.BudgetGuard.release_after_exit/4`). `:guarded`
  when a guard holds the table again, which gives the slot back itself;
  `:ok` when it was given back here, or when this process does not
  answer, its table gone with it.
  """
  @spec release_unguarded(Instance.t(), count(), String.t()) :: :ok | :guarded
  def release_unguarded(%Instance{} = instance, budget_id, key) do
    GenServer.call(__MODULE__, {:release, instance, budget_id, key})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Name `keeper` the table's heir, from the process that owns it: the
  guard, adopting a keeper that started while it held the table.
  """
  @spec name_heir(pid()) :: :ok
  def name_heir(keeper) when is_pid(keeper) do
    true = :ets.setopts(@table, {:heir, keeper, @gift})
    :ok
  end

  # A table that outlived the keeper before this one is the guard's: the
  # guard names this keeper its heir, after this keeper has started, so a
  # guard too busy to answer delays no start and fails none. With none, the
  # table starts empty here.
  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      new_table()
      {:ok, nil}
    else
      {:ok, nil, {:continue, :adopt}}
    end
  end

  # A guard that did not answer in time is asked again. A table gone
  # meanwhile ended with its guard, its heir being the keeper before this
  # one: it starts empty here.
  @impl true
  def handle_continue(:adopt, state), do: adopt(state)

  defp adopt(state) do
    cond do
      :ets.whereis(@table) == :undefined -> new_table()
      Sanctum.Authority.BudgetGuard.adopt_keeper() == :ok -> :ok
      true -> Process.send_after(self(), :adopt, @adopt_again_ms)
    end

    {:noreply, state}
  end

  defp new_table,
    do: :ets.new(@table, [:named_table, :protected, :ordered_set, {:heir, self(), @gift}])

  @impl true
  def handle_call(:claim, {pid, _tag}, state) do
    if held?() and pid == Process.whereis(Sanctum.Authority.BudgetGuard) do
      true = :ets.give_away(@table, pid, @gift)
      {:reply, :ok, state}
    else
      {:reply, {:error, :not_the_guard}, state}
    end
  end

  def handle_call({:release, instance, budget_id, key}, _from, state) do
    if held?(),
      do: {:reply, release(instance, budget_id, key), state},
      else: {:reply, :guarded, state}
  end

  # A guard ended and the table came back here, for the next guard.
  @impl true
  def handle_info({:"ETS-TRANSFER", _table, _from, @gift}, state), do: {:noreply, state}

  def handle_info(:adopt, state), do: adopt(state)

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp held?, do: :ets.info(@table, :owner) == self()

  @doc """
  Take one slot of `instance`'s `budget` under `key` for `holder`, with
  `charge`, not yet watched. `:held` when the key already holds this
  opening's slot of `budget`, which is that slot: nothing more is taken.
  `{:error, :invoke_budget_exhausted}` when the CYFR's rows of the budget
  reach its cap, and when the key holds a slot an earlier opening of the
  CYFR took, which is not this one's to take.
  """
  @spec take(Instance.t(), slots(), String.t(), pid(), term()) ::
          :ok | :held | {:error, :invoke_budget_exhausted}
  def take(
        %Instance{id: instance_id, activation: activation},
        %{id: id, cap: cap},
        key,
        holder,
        charge
      ) do
    case :ets.lookup(@table, {instance_id, id, key}) do
      [{_slot, _holder, _charge, _ref, ^activation, _written}] ->
        :held

      [_an_earlier_openings] ->
        {:error, :invoke_budget_exhausted}

      [] ->
        if in_flight(instance_id, id) >= cap do
          {:error, :invoke_budget_exhausted}
        else
          true =
            :ets.insert(@table, {{instance_id, id, key}, holder, charge, nil, activation, false})

          :ok
        end
    end
  end

  @doc """
  The holder, charge and monitor of `instance`'s slot of `budget_id` under
  `key`, or `nil`, also when another opening of the CYFR took it.
  """
  @spec lookup(Instance.t(), count(), String.t()) :: {pid(), term(), reference() | nil} | nil
  def lookup(%Instance{id: instance_id, activation: activation}, budget_id, key) do
    case :ets.lookup(@table, {instance_id, budget_id, key}) do
      [{_slot, holder, charge, ref, ^activation, _written}] -> {holder, charge, ref}
      _none_or_another_openings -> nil
    end
  end

  @doc """
  Mark `instance`'s slot of `budget_id` under `key` as one whose charge
  row has been written; a key of no slot, or of one another opening of
  the CYFR took, marks nothing. A slot is never unmarked: its row, once
  written, is gone only by a give-back, a settlement or a sweep.
  """
  @spec charge_written(Instance.t(), String.t(), String.t()) :: :ok
  def charge_written(%Instance{id: instance_id, activation: activation}, budget_id, key) do
    slot = {instance_id, budget_id, key}

    case :ets.lookup(@table, slot) do
      [{_slot, _holder, _charge, _ref, ^activation, _written}] ->
        true = :ets.update_element(@table, slot, {6, true})
        :ok

      _none_or_another_openings ->
        :ok
    end
  end

  @doc """
  Whether `instance`'s slot of `budget_id` under `key` is held and its
  charge row has been written (`charge_written/3`).
  """
  @spec charge_written?(Instance.t(), String.t(), String.t()) :: boolean()
  def charge_written?(%Instance{id: instance_id, activation: activation}, budget_id, key) do
    match?(
      [{_slot, _holder, _charge, _ref, ^activation, true}],
      :ets.lookup(@table, {instance_id, budget_id, key})
    )
  end

  @doc """
  The holder, charge and monitor of the CYFR `instance_id`'s slot of
  `budget_id` under `key`, whichever opening took it, or `nil`: for the
  guard's own monitor, which watches a slot it took or found and asks no
  opening.
  """
  @spec watched(String.t(), count(), String.t()) :: {pid(), term(), reference() | nil} | nil
  def watched(instance_id, budget_id, key) do
    case :ets.lookup(@table, {instance_id, budget_id, key}) do
      [{_slot, holder, charge, ref, _activation, _written}] -> {holder, charge, ref}
      [] -> nil
    end
  end

  @doc "Name `holder` and the guard's monitor `ref` on it as the held slot's own."
  @spec watch(String.t(), count(), String.t(), pid(), reference()) :: :ok
  def watch(instance_id, budget_id, key, holder, ref) do
    true = :ets.update_element(@table, {instance_id, budget_id, key}, [{2, holder}, {4, ref}])
    :ok
  end

  @doc """
  Take `instance`'s slot of `budget_id` under `key` out; a key of no slot,
  or of one another opening of the CYFR took, takes out nothing.
  """
  @spec release(Instance.t(), count(), String.t()) :: :ok
  def release(%Instance{id: instance_id, activation: activation}, budget_id, key) do
    :ets.match_delete(@table, {{instance_id, budget_id, key}, :_, :_, :_, activation, :_})
    :ok
  end

  @doc """
  Take the CYFR `instance_id`'s slot of `budget_id` under `key` out when
  it is still watched by `ref`, answering its charge: a slot released
  already, or one handed to another holder, is not this monitor's, and
  `:none` is taken out.
  """
  @spec release_watched(String.t(), count(), String.t(), reference()) :: {:ok, term()} | :none
  def release_watched(instance_id, budget_id, key, ref) do
    slot = {instance_id, budget_id, key}

    with [{_slot, _holder, charge, ^ref, _activation, _written}] <- :ets.lookup(@table, slot),
         1 <- :ets.select_delete(@table, [{{slot, :_, :_, ref, :_, :_}, [], [true]}]) do
      {:ok, charge}
    else
      _ -> :none
    end
  end

  @doc "Every held slot, of every CYFR."
  @spec held() :: [slot()]
  def held do
    for {{instance_id, id, key}, holder, charge, ref, _activation, _written} <-
          :ets.tab2list(@table),
        do: {instance_id, id, key, holder, charge, ref}
  end

  @doc "How many slots of the CYFR `instance_id`'s budget `budget_id` are held."
  @spec in_flight(String.t(), count()) :: non_neg_integer()
  def in_flight(instance_id, budget_id) do
    :ets.select_count(@table, [{{{instance_id, budget_id, :_}, :_, :_, :_, :_, :_}, [], [true]}])
  end
end
