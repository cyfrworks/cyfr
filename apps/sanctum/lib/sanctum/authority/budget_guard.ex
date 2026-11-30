# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BudgetGuard do
  @moduledoc """
  Holds every invoke-budget slot of this node, each under its key, and
  gives each back exactly once.

  A slot is taken here and guarded in one call (`acquire/4`), under the
  key its taker names: a child's or a tool call's charge id, or a key of
  its own where the call has no charge. Its holder, the process that took
  it or the one it was handed to (`handover/4`), is monitored. The slot
  comes back when it is released by its key (`release/2`), whoever
  releases it, or when its holder dies, whichever comes first; any later
  release of the same key, a holder's `DOWN` or the settlement of the
  descendant that held it after a release, finds no slot and gives back
  nothing. A process may hold any number of slots, of one budget or
  several, each under its own key.

  The counter behind the slots (`Sanctum.Authority.BudgetCounter`) is this
  process's alone: every count it holds is a slot held here. A guard that
  is not running hands out no slot, so none is ever held unwatched, and a
  guard that starts again starts the counter from nothing, since the slots
  it guarded died with its state; the root's reservation row
  (`Arca.BudgetReservations`) is the authority on what is in flight, and
  the counter only its pre-check.

  A slot taken for a call that waits (`waits: true`, `Prima.Operation`)
  is guarded with its charge's row (`acquire/4`): the holder's death
  gives the row back too, off this process, since such a call has no
  effect left to finish and its row has no window to pass. A give-back
  that fails is logged and leaves the row to its attempt's end
  (`Arca.BudgetReservations.sweep/1`). Any other call's row stands at its
  holder's death until its window passes, so a row reclaimed is never one
  whose handler can still act.
  """

  use GenServer

  require Logger

  alias Prima.Authority.Budget
  alias Sanctum.Authority.BudgetCounter

  @typedoc """
  A waiting call's charge row, given back at its holder's death: the
  actor whose athanor holds it, the reservation and the row's id.
  """
  @type charge :: {Prima.Actor.t(), String.t(), String.t()} | nil

  @typedoc "The key a slot is held under within its budget: its charge's id, or one of its own."
  @type key :: String.t()

  # Explicit rather than inherited: every charge and release in the system
  # funnels through this one process, so its call timeout is a parameter of
  # the spawn hot path and belongs in view.
  @call_timeout_ms 5_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Take one slot of `budget` under `key` for `pid` and guard it, in one call
  of this process (`Sanctum.Authority.BudgetCounter.try_acquire/1`, then
  the monitor): a holder that dies at any point after the call leaves no
  slot, and one that dies before it took none. A key that already holds a
  slot of `budget` is that slot: nothing more is taken. With `charge`, a
  waiting call's row, the holder's death gives the row back too; a row not
  yet written then gives back nothing. `{:error, :invoke_budget_exhausted}`
  when no slot is free, and when the guard does not answer: a call that
  times out may still land, its slot then given back at the holder's
  death, and a guard that is not running takes none.
  """
  @spec acquire(Budget.t(), key(), pid(), charge()) :: :ok | {:error, :invoke_budget_exhausted}
  def acquire(%Budget{} = budget, key, pid, charge \\ nil) when is_binary(key) and is_pid(pid) do
    GenServer.call(__MODULE__, {:acquire, budget, key, pid, charge}, @call_timeout_ms)
  catch
    :exit, _ -> {:error, :invoke_budget_exhausted}
  end

  @doc """
  Move the guard on the slot of `budget` under `key` from `from` to `to`,
  which then holds it. Answers `:ok` when the slot moved, and `:released`
  when `from` holds no such slot (it was released, or its holder died and
  it was given back), so `to` holds nothing. A call the guard does not
  answer is `:released` too: `to` holds nothing it could release twice.
  """
  @spec handover(Budget.t(), key(), pid(), pid()) :: :ok | :released
  def handover(%Budget{} = budget, key, from, to)
      when is_binary(key) and is_pid(from) and is_pid(to) do
    GenServer.call(__MODULE__, {:handover, budget.id, key, from, to}, @call_timeout_ms)
  catch
    :exit, _ -> :released
  end

  @doc """
  Give back the slot of the budget `budget_id` under `key`, once: a key
  that holds no slot, released or given back already, gives back nothing.
  A call that times out has still reached the guard, which releases the
  slot; one that never reached it found no guard, whose slots and counts
  are gone with it.
  """
  @spec release(String.t(), key()) :: :ok
  def release(budget_id, key) when is_binary(budget_id) and is_binary(key) do
    GenServer.call(__MODULE__, {:release, budget_id, key}, @call_timeout_ms)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_opts) do
    # The slots a guard before this one held went with it.
    :ok = BudgetCounter.reset()
    # slots: {budget_id, key} => {monitor_ref, budget, holder, charge};
    # refs: ref => {budget_id, key}.
    {:ok, %{slots: %{}, refs: %{}}}
  end

  @impl true
  def handle_call({:acquire, budget, key, pid, charge}, _from, state) do
    if Map.has_key?(state.slots, {budget.id, key}) do
      {:reply, :ok, state}
    else
      case BudgetCounter.try_acquire(budget) do
        :ok -> {:reply, :ok, put_slot(state, budget, key, pid, charge)}
        exhausted -> {:reply, exhausted, state}
      end
    end
  end

  def handle_call({:handover, budget_id, key, from, to}, _from, state) do
    case Map.get(state.slots, {budget_id, key}) do
      {ref, budget, ^from, charge} ->
        Process.demonitor(ref, [:flush])

        state = %{
          state
          | slots: Map.delete(state.slots, {budget_id, key}),
            refs: Map.delete(state.refs, ref)
        }

        {:reply, :ok, put_slot(state, budget, key, to, charge)}

      _not_held_by_from ->
        {:reply, :released, state}
    end
  end

  def handle_call({:release, budget_id, key}, _from, state) do
    case Map.pop(state.slots, {budget_id, key}) do
      {nil, _} ->
        {:reply, :ok, state}

      {{ref, budget, _holder, _charge}, slots} ->
        Process.demonitor(ref, [:flush])
        BudgetCounter.release(budget)
        {:reply, :ok, %{state | slots: slots, refs: Map.delete(state.refs, ref)}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _} ->
        {:noreply, state}

      {slot, refs} ->
        {{^ref, budget, _holder, charge}, slots} = Map.pop(state.slots, slot)
        BudgetCounter.release(budget)
        give_back(charge)
        {:noreply, %{state | slots: slots, refs: refs}}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # A dead waiting holder's row, given back off this process: every charge
  # and release passes through it, and a store write has no place on that
  # path. Idempotent with the holder's own release, which a death after it
  # finds already made.
  defp give_back(nil), do: :ok

  defp give_back({actor, reservation_id, id}) do
    Task.Supervisor.start_child(Sanctum.TaskSupervisor, fn ->
      case released(actor, reservation_id, id) do
        :ok -> :ok
        failed -> not_given_back(failed)
      end
    end)
  catch
    :exit, reason -> not_given_back(reason)
  end

  # Whatever the store does, the task logs one sentence and ends: a raise
  # or an exit is a give-back that failed.
  defp released(actor, reservation_id, id) do
    Arca.BudgetReservations.release(actor, reservation_id, id)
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

  defp put_slot(state, budget, key, pid, charge) do
    ref = Process.monitor(pid)

    %{
      state
      | slots: Map.put(state.slots, {budget.id, key}, {ref, budget, pid, charge}),
        refs: Map.put(state.refs, ref, {budget.id, key})
    }
  end
end
