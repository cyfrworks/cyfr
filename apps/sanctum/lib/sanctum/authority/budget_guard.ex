# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BudgetGuard do
  @moduledoc """
  Holds every invoke-budget slot of this BEAM, each under its CYFR and
  key, and gives each back exactly once.

  A budget is one CYFR's state: every call names the opening whose budget
  it charges (`Prima.Instance`), and the slot is keyed by that CYFR and
  held for that opening (`Sanctum.Authority.BudgetCounter`), so a call
  naming another CYFR, or another opening of the same CYFR, finds no slot
  to release, take over or take again. A CYFR's count is its own: another
  CYFR's slots count none of it, and every opening's slots of the CYFR
  count all of it.

  A slot is taken here and guarded in one call (`acquire/5`), under the
  key its taker names: a child's or a chain's call's charge id, or a
  turn's call's key of its own (a turn's place holds no charge). Its
  holder, the process that took it or the one it was handed to
  (`handover/5`), is monitored. The slot
  comes back when it is released by its key (`release/3`), whoever
  releases it, or when its holder dies, whichever comes first; any later
  release of the same key, a holder's `DOWN` or the settlement of the
  descendant that held it after a release, finds no slot and gives back
  nothing. A process may hold any number of slots, of one budget or
  several, each under its own key.

  The slots live in a table that outlives this process
  (`Sanctum.Authority.BudgetCounter`), each row naming its holder and
  charge, and a budget's count is the number of its rows. The guard owns
  the table while it runs and is the one process that writes it, a mark
  included (`charge_written/3`). A guard that ends while a living keeper
  is its heir leaves the table with that keeper, and one that starts again
  takes it back and monitors every holder it finds there, so such a
  restart loses no slot, no monitor and no count: a holder still alive
  keeps its slot until it is released or the holder dies, and one that
  died while no guard ran is given back, slot and charge, as the new guard
  starts. A guard that ends while no living keeper is its heir takes the
  table with it (`Sanctum.Authority.BudgetCounter`). A
  guard that is not running hands out no slot, so none is ever taken
  unwatched. The root's reservation and its charge rows
  (`Sanctum.Authority.take_charge/5`) are the authority on what is in
  flight, and the count only their pre-check.

  A slot taken for a call that waits (`waits: true`, `Prima.Operation`)
  is guarded with its charge's row (`acquire/5`): the holder's death
  gives the row back too, off this process, since such a call has no
  effect left to finish and its row has no window to pass. The slot is
  held until that give-back's task has ended, however it ends, and is
  taken out after it, so a guard that dies meanwhile leaves the slot to
  the guard that starts next, which finds its holder dead and gives the
  row back again (`Sanctum.Authority.give_back_charge/3` is idempotent).
  A give-back that fails, dies or cannot be started leaves the row to its
  attempt's end (`Sanctum.Authority.sweep_charges/1`), and its slot comes
  back all the same; one that fails or cannot start is logged. Any other
  call's row stands at its holder's death until its window passes, so a
  row reclaimed is never one whose handler can still act.
  """

  use GenServer

  require Logger

  alias Prima.Instance
  alias Sanctum.Authority.BudgetCounter

  @typedoc """
  A waiting call's charge row, given back at its holder's death: the
  actor whose athanor holds it, the reservation and the row's id.
  """
  @type charge :: {Prima.Actor.t(), String.t(), String.t()} | nil

  @typedoc "The key a slot is held under within its budget: its charge's id, or a turn's call's own."
  @type key :: String.t()

  # A budget's id, or a turn's places (`t:Sanctum.Authority.BudgetCounter.count/0`).
  defguardp is_count(count)
            when is_binary(count) or
                   (is_tuple(count) and tuple_size(count) == 3 and elem(count, 0) == :turn)

  # Explicit rather than inherited: every charge and release in the system
  # funnels through this one process, so its call timeout is a parameter of
  # the spawn hot path and belongs in view.
  @call_timeout_ms 5_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Take one slot of `instance`'s `budget` under `key` for `pid` and guard
  it, in one call of this process (`Sanctum.Authority.BudgetCounter.take/5`, then the
  monitor): a holder that dies at any point after the call leaves no
  slot, and one that dies before it took none. A key that already holds a
  slot of `budget` is that slot: nothing more is taken. With `charge`, a
  waiting call's row, the holder's death gives the row back too; a row not
  yet written then gives back nothing. `{:error, :invoke_budget_exhausted}`
  when no slot is free, and when the guard does not answer: a call that
  times out may still land, its slot then given back at the holder's
  death, and a guard that is not running takes none.
  """
  @spec acquire(Instance.t(), BudgetCounter.slots(), key(), pid(), charge()) ::
          :ok | {:error, :invoke_budget_exhausted}
  def acquire(%Instance{} = instance, %{id: _, cap: _} = budget, key, pid, charge \\ nil)
      when is_binary(key) and is_pid(pid) do
    GenServer.call(
      __MODULE__,
      {:acquire, instance, budget, key, pid, charge},
      @call_timeout_ms
    )
  catch
    :exit, _ -> {:error, :invoke_budget_exhausted}
  end

  @doc """
  Move the guard on `instance`'s slot of `budget` under `key` from `from`
  to `to`, which then holds it. Answers `:ok` when the slot moved, and
  `:released` when `from` holds no such slot of that CYFR (it was
  released, or its holder died and it was given back), so `to` holds
  nothing. A call the guard does not
  answer is `:released` too: `to` holds nothing it could release twice.
  """
  @spec handover(Instance.t(), BudgetCounter.slots(), key(), pid(), pid()) :: :ok | :released
  def handover(%Instance{} = instance, %{id: _, cap: _} = budget, key, from, to)
      when is_binary(key) and is_pid(from) and is_pid(to) do
    GenServer.call(
      __MODULE__,
      {:handover, instance, budget.id, key, from, to},
      @call_timeout_ms
    )
  catch
    :exit, _ -> :released
  end

  @doc """
  Give back `instance`'s slot of the budget `budget_id` under `key`, once:
  a key that holds no slot of that CYFR, released or given back already,
  gives back nothing. A call the guard does not answer is settled by
  `release_after_exit/4`.
  """
  @spec release(Instance.t(), BudgetCounter.count(), key()) :: :ok
  def release(%Instance{} = instance, budget_id, key)
      when is_count(budget_id) and is_binary(key) do
    GenServer.call(__MODULE__, {:release, instance, budget_id, key}, @call_timeout_ms)
  catch
    :exit, reason -> release_after_exit(instance, budget_id, key, reason)
  end

  @doc """
  Give back `instance`'s slot of the budget `budget_id` under `key` only
  when `pid` holds it: a take refused after its step gives back what that
  step took, and nothing of a slot another holds under the same key,
  which its step found taken and took nothing of (`acquire/5`). A call
  the guard does not answer is settled as `release/3`'s is, for `pid`'s
  slot alone.
  """
  @spec release_held(Instance.t(), String.t(), key(), pid()) :: :ok
  def release_held(%Instance{} = instance, budget_id, key, pid)
      when is_binary(budget_id) and is_binary(key) and is_pid(pid) do
    GenServer.call(__MODULE__, {:release, instance, budget_id, key, pid}, @call_timeout_ms)
  catch
    :exit, reason ->
      case BudgetCounter.lookup(instance, budget_id, key) do
        {^pid, _charge, _ref} -> release_after_exit(instance, budget_id, key, reason)
        _another_holders_or_none -> :ok
      end
  end

  @doc """
  Mark `instance`'s slot of the budget `budget_id` under `key` as one
  whose charge row has been written (`Sanctum.Authority.take_charge/5`,
  after the store took the row): only such a slot is given back by a
  settlement (`Sanctum.Authority.release_settled/2`), so a slot taken a
  moment before its row is written, or one with no row at all, is never
  given back by another's settlement. Only a slot the calling process
  holds is marked, as `release_held/4` gives back only its caller's: a
  key of no slot, or of one another process holds, marks nothing. A call
  the guard does not answer marks nothing either, and the slot then goes
  back by its key or its holder's death, as every slot does.
  """
  @spec charge_written(Instance.t(), String.t(), key()) :: :ok
  def charge_written(%Instance{} = instance, budget_id, key)
      when is_binary(budget_id) and is_binary(key) do
    GenServer.call(
      __MODULE__,
      {:charge_written, instance, budget_id, key, self()},
      @call_timeout_ms
    )
  catch
    :exit, _ -> :ok
  end

  @doc """
  Whether `instance`'s slot of the budget `budget_id` under `key` is held
  and marked as one whose charge row has been written (`charge_written/3`).
  """
  @spec charge_written?(Instance.t(), String.t(), key()) :: boolean()
  defdelegate charge_written?(instance, budget_id, key), to: BudgetCounter

  @doc """
  Ask the guard, without waiting, to name the calling process the table's
  heir: a keeper that started again while this guard owns the table
  (`Sanctum.Authority.BudgetCounter`). The guard names it when it reads
  the request, if it is then the process registered as the keeper, and
  nothing otherwise; a request no guard reads is dropped.
  """
  @spec adopt_keeper() :: :ok
  def adopt_keeper, do: GenServer.cast(__MODULE__, {:adopt_keeper, self()})

  @doc """
  What a `release/3` call the guard did not answer means for the slot.

  A timeout is not a failed release: the call gave up on the reply, but
  its message is in the guard's mailbox and the guard releases the slot.
  Any other exit means the call never landed (no guard is running) or the
  guard died before handling it, and the slot outlives the guard
  (`Sanctum.Authority.BudgetCounter`): it is given back by the table's
  keeper while no guard runs, or by the guard that took the table back
  since, so it is never left held by a holder that let it go. A guard
  that ends again before it answers leaves the slot to its holder's death.
  """
  @spec release_after_exit(Instance.t(), BudgetCounter.count(), key(), term()) :: :ok
  def release_after_exit(%Instance{}, _budget_id, _key, {:timeout, _}), do: :ok

  def release_after_exit(%Instance{} = instance, budget_id, key, _reason) do
    case BudgetCounter.release_unguarded(instance, budget_id, key) do
      :ok ->
        :ok

      :guarded ->
        GenServer.call(__MODULE__, {:release, instance, budget_id, key}, @call_timeout_ms)
    end
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_opts) do
    # The table is this process's while it runs, so no other writes it.
    :ok = BudgetCounter.claim()

    # The slots outlive the guard: a holder found here is watched again,
    # and one that died while no guard ran answers `:noproc` at once.
    # refs: ref => {instance_id, budget_id, key}; give_backs: a dead
    # waiting holder's give-back task's ref => {slot, the holder's ref}.
    state =
      Enum.reduce(BudgetCounter.held(), %{refs: %{}, give_backs: %{}}, fn
        {instance_id, budget_id, key, holder, _charge, _ref}, state ->
          watch(state, {instance_id, budget_id, key}, holder)
      end)

    {:ok, state}
  end

  @impl true
  def handle_call({:acquire, instance, budget, key, pid, charge}, _from, state) do
    case BudgetCounter.take(instance, budget, key, pid, charge) do
      :ok ->
        {:reply, :ok, watch(state, {instance.id, budget.id, key}, pid)}

      :held ->
        {:reply, :ok, state}

      exhausted ->
        {:reply, exhausted, state}
    end
  end

  def handle_call({:handover, instance, budget_id, key, from, to}, _from, state) do
    case BudgetCounter.lookup(instance, budget_id, key) do
      {^from, _charge, ref} ->
        unwatch(ref)
        state = %{state | refs: Map.delete(state.refs, ref)}
        {:reply, :ok, watch(state, {instance.id, budget_id, key}, to)}

      _not_held_by_from ->
        {:reply, :released, state}
    end
  end

  def handle_call({:charge_written, instance, budget_id, key, pid}, _from, state) do
    case BudgetCounter.lookup(instance, budget_id, key) do
      {^pid, _charge, _ref} ->
        {:reply, BudgetCounter.charge_written(instance, budget_id, key), state}

      _another_holders_or_none ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:release, instance, budget_id, key}, _from, state) do
    case BudgetCounter.lookup(instance, budget_id, key) do
      nil -> {:reply, :ok, state}
      {_holder, _charge, ref} -> {:reply, :ok, released(state, instance, budget_id, key, ref)}
    end
  end

  def handle_call({:release, instance, budget_id, key, pid}, _from, state) do
    case BudgetCounter.lookup(instance, budget_id, key) do
      {^pid, _charge, ref} -> {:reply, :ok, released(state, instance, budget_id, key, ref)}
      _another_holders_or_none -> {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast({:adopt_keeper, keeper}, state) do
    if keeper == Process.whereis(BudgetCounter), do: BudgetCounter.name_heir(keeper)
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _} ->
        {:noreply, given_back(state, ref)}

      {slot, refs} ->
        state = %{state | refs: refs}

        # A slot released directly after its holder let it go, or taken
        # again since, carries no ref of this monitor: nothing is given back.
        state =
          case watched(slot) do
            {_holder, nil, ^ref} ->
              release_watched(slot, ref)
              state

            {_holder, charge, ^ref} ->
              give_back(state, charge, slot, ref)

            _released_or_taken_again ->
              state
          end

        {:noreply, state}
    end
  end

  # The table's hand-over at this guard's start (`init/1`).
  def handle_info({:"ETS-TRANSFER", _table, _from, BudgetCounter}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp released(state, instance, budget_id, key, ref) do
    unwatch(ref)
    :ok = BudgetCounter.release(instance, budget_id, key)
    %{state | refs: Map.delete(state.refs, ref)}
  end

  # A dead waiting holder's row, given back off this process: every charge
  # and release passes through it, and a store write has no place on that
  # path. Idempotent with the holder's own release, which a death after it
  # finds already made. The slot is taken out when the give-back's task
  # ends, however it ends, or at once when it cannot start, by the monitor
  # the slot was held under: a guard that started since watches it under
  # another, and gives the row back itself.
  #
  # The give-back writes to its opening's file, so its close waits for it
  # (`Sanctum.Outstanding`), from the moment this process reports it.
  defp give_back(state, {actor, reservation_id, id}, slot, ref) do
    case start_give_back(actor, reservation_id, id) do
      {:ok, pid} ->
        task = Process.monitor(pid)
        Sanctum.Outstanding.report(actor.instance, :budget_give_back, pid)
        %{state | give_backs: Map.put(state.give_backs, task, {slot, ref})}

      {:error, reason} ->
        release_watched(slot, ref)
        not_given_back(reason)
        state
    end
  end

  defp start_give_back(actor, reservation_id, id) do
    Task.Supervisor.start_child(Sanctum.TaskSupervisor, fn ->
      case released(actor, reservation_id, id) do
        :ok -> :ok
        failed -> not_given_back(failed)
      end
    end)
  catch
    :exit, reason -> {:error, reason}
  end

  # A give-back's task ended: its slot comes out, by the holder's monitor.
  defp given_back(state, task) do
    case Map.pop(state.give_backs, task) do
      {nil, _} ->
        state

      {{slot, ref}, give_backs} ->
        release_watched(slot, ref)
        %{state | give_backs: give_backs}
    end
  end

  # Whatever the store does, the task logs one sentence and ends: a raise
  # or an exit is a give-back that failed.
  defp released(actor, reservation_id, id) do
    Sanctum.Authority.give_back_charge(actor, reservation_id, id)
  rescue
    exception -> {:raised, exception.__struct__}
  catch
    :exit, reason -> {:exit, reason}
  end

  defp not_given_back(reason) do
    Logger.warning(
      "[Sanctum.Authority.BudgetGuard] A dead holder's charge was not given back; " <>
        "its attempt's end reclaims it: #{Prima.LogFilter.inspect_reason(reason)}"
    )
  end

  # Only this process writes the table, so a slot it read or took is still
  # there to watch.
  defp watch(state, {instance_id, budget_id, key} = slot, holder) do
    ref = Process.monitor(holder)
    :ok = BudgetCounter.watch(instance_id, budget_id, key, holder, ref)
    %{state | refs: Map.put(state.refs, ref, slot)}
  end

  defp watched({instance_id, budget_id, key}),
    do: BudgetCounter.watched(instance_id, budget_id, key)

  defp release_watched({instance_id, budget_id, key}, ref),
    do: BudgetCounter.release_watched(instance_id, budget_id, key, ref)

  defp unwatch(nil), do: :ok
  defp unwatch(ref), do: Process.demonitor(ref, [:flush])
end
