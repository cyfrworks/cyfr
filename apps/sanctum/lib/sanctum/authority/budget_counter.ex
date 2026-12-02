# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BudgetCounter do
  @moduledoc """
  The node-local slots behind a `Prima.Authority.Budget`, and so its count.

  Each held slot is one row of a table that outlives
  `Sanctum.Authority.BudgetGuard`: `{{instance_id, budget_id, key}, holder,
  charge, monitor_ref}`, under the id of the CYFR whose budget it is (a
  budget is one CYFR's state, and two CYFRs' ids never share a count),
  its holder the process whose death gives it back, its
  charge the waiting call's row given back with it, and the reference of
  the guard's monitor on the holder. A budget's count is the number of its
  rows under its CYFR, shared by every Authority in the tree that carries
  the id, so the
  table holds only budgets with work in flight and a guard that starts
  again finds every slot still held.

  Only the guard writes here, one call at a time, so a count and the
  insert it admits are never interleaved with another take; the one
  exception is `BudgetGuard.release_after_exit/4`, which deletes a row
  while no guard is running to.
  """

  alias Prima.Authority.Budget

  @table __MODULE__

  @typedoc "A held slot: its CYFR's id, its budget's id, its key, its holder, its charge and the guard's monitor on the holder."
  @type slot ::
          {instance_id :: String.t(), budget_id :: String.t(), key :: String.t(), holder :: pid(),
           charge :: term(), monitor_ref :: reference() | nil}

  @doc """
  Create the slot table. Called once, by `Sanctum.Supervisor.start/2`,
  from the process that lives as long as the application: an ETS table
  dies with its owner, and the slots must outlive every request that
  charges them and the guard that watches them. Ordered, so one budget's
  rows are a key prefix and its count a bounded walk. Public, so the
  guard and a release after its exit both reach it.
  """
  @spec ensure_table() :: :ok
  def ensure_table do
    :ets.new(@table, [:named_table, :public, :ordered_set, write_concurrency: true])
    :ok
  end

  @doc """
  Take one slot of `budget`, of the CYFR `instance_id`, under `key` for
  `holder`, with `charge`, not yet watched. `:held` when the key already
  holds a slot of `budget`, which is that slot: nothing more is taken.
  `{:error, :invoke_budget_exhausted}` when the budget's rows reach its
  cap.
  """
  @spec take(String.t(), Budget.t(), String.t(), pid(), term()) ::
          :ok | :held | {:error, :invoke_budget_exhausted}
  def take(instance_id, %Budget{id: id, cap: cap}, key, holder, charge) do
    cond do
      :ets.member(@table, {instance_id, id, key}) ->
        :held

      in_flight(instance_id, id) >= cap ->
        {:error, :invoke_budget_exhausted}

      true ->
        true = :ets.insert(@table, {{instance_id, id, key}, holder, charge, nil})
        :ok
    end
  end

  @doc "The holder, charge and monitor of the CYFR's slot of `budget_id` under `key`, or `nil`."
  @spec lookup(String.t(), String.t(), String.t()) :: {pid(), term(), reference() | nil} | nil
  def lookup(instance_id, budget_id, key) do
    case :ets.lookup(@table, {instance_id, budget_id, key}) do
      [{_slot, holder, charge, ref}] -> {holder, charge, ref}
      [] -> nil
    end
  end

  @doc """
  Name `holder` and the guard's monitor `ref` on it as the slot's own;
  `:gone` when the slot was taken out first.
  """
  @spec watch(String.t(), String.t(), String.t(), pid(), reference()) :: :ok | :gone
  def watch(instance_id, budget_id, key, holder, ref) do
    if :ets.update_element(@table, {instance_id, budget_id, key}, [{2, holder}, {4, ref}]),
      do: :ok,
      else: :gone
  end

  @doc "Take the CYFR's slot of `budget_id` under `key` out; a key of no slot takes out nothing."
  @spec release(String.t(), String.t(), String.t()) :: :ok
  def release(instance_id, budget_id, key) do
    :ets.delete(@table, {instance_id, budget_id, key})
    :ok
  end

  @doc """
  Take the slot of `budget_id` under `key` out when it is still watched by
  `ref`, answering its charge: a slot released already, or one handed to
  another holder, is not this monitor's, and `:none` is taken out.
  """
  @spec release_watched(String.t(), String.t(), String.t(), reference()) :: {:ok, term()} | :none
  def release_watched(instance_id, budget_id, key, ref) do
    with {_holder, charge, ^ref} <- lookup(instance_id, budget_id, key),
         1 <-
           :ets.select_delete(@table, [
             {{{instance_id, budget_id, key}, :_, :_, ref}, [], [true]}
           ]) do
      {:ok, charge}
    else
      _ -> :none
    end
  end

  @doc "Every held slot of this node."
  @spec held() :: [slot()]
  def held do
    for {{instance_id, id, key}, holder, charge, ref} <- :ets.tab2list(@table),
        do: {instance_id, id, key, holder, charge, ref}
  end

  @doc "How many slots of the CYFR's budget `budget_id` are held."
  @spec in_flight(String.t(), String.t()) :: non_neg_integer()
  def in_flight(instance_id, budget_id) do
    :ets.select_count(@table, [{{{instance_id, budget_id, :_}, :_, :_, :_}, [], [true]}])
  end
end
