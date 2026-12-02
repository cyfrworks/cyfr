# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority do
  @moduledoc """
  The live half of `Prima.Authority`: what an authority does against this
  node's running state rather than as data.

    * `step/5` is `Prima.Authority.Transition.step/3` with the root budget
      of the CYFR it is given charged. Every outcome that starts work — a bound child, a zero
      child, or an allowed tool dispatch, whether called or spawned —
      takes one slot of the root-keyed invoke budget at this single
      chokepoint, under the key its caller names; exhaustion turns the
      outcome into `{:deny, :invoke_budget_exhausted}`. A denied or
      malformed step consumes nothing. The slot is taken guarded, its
      holder the calling process, and goes back once: by its key
      (`release_invoke/3`), when the work settles or the descendant that
      holds it is settled, or by its holder's death.
    * The invoke-budget slots (`Sanctum.Authority.BudgetCounter`) behind
      the budget id, whose count is the slots held, reached only through
      the guard:
      `guarded_acquire_invoke/4`, `take_over_invoke/4` and
      `release_invoke/3`. A budget is one CYFR's state, so each takes the
      opening it charges first (`Prima.Instance`), and its slots are held
      under that CYFR's id. The id names the root's
      reservation row (`Arca.BudgetReservations`), which is the authority
      on what is in flight; the count on this node is a pre-check.
  """

  alias Prima.Authority
  alias Prima.Authority.Budget
  alias Prima.Authority.Transition
  alias Prima.Instance
  alias Sanctum.Authority.BudgetGuard

  # ============================================================================
  # Charged transition
  # ============================================================================

  @doc """
  Apply one guest function to a target under an Authority, charging the
  root budget for every outcome that starts work.

  The decision is `Prima.Authority.Transition.step/3`'s; a caller that
  dispatches the outcome as work steps through here so no handler can
  forget the charge and no deny path needs a rollback.

  The slot is taken under `key` and its holder guarded, the calling
  process, in one call of the guard (`guarded_acquire_invoke/4`), so a
  holder stopped at any point after leaves no slot behind; it goes back
  with `release_invoke/3` under the same key. The key is the call's
  charge id where it has one, so a settlement that gives back the charge
  gives back the slot (`Opus.Dispatch.settled/1`). With
  `{:guarded, key, charge}`, a call that waits, its charge's row is given
  back at the holder's death too (`Sanctum.Authority.BudgetGuard`).
  """
  @spec step(
          Instance.t(),
          Authority.t(),
          Transition.guest_fn(),
          Transition.target(),
          {:guarded, BudgetGuard.key()} | {:guarded, BudgetGuard.key(), BudgetGuard.charge()}
        ) :: Transition.outcome()
  def step(%Instance{} = instance, %Authority{} = auth, guest_fn, target, hold) do
    auth
    |> Transition.step(guest_fn, target)
    |> charge_budget(instance, auth, hold)
  end

  defp charge_budget(outcome, instance, auth, hold)
       when elem(outcome, 0) in [:child, :child_zero, :allow_tool] do
    acquired =
      case hold do
        {:guarded, key} -> guarded_acquire_invoke(instance, auth, key)
        {:guarded, key, charge} -> guarded_acquire_invoke(instance, auth, key, charge)
      end

    case acquired do
      :ok -> outcome
      {:error, :invoke_budget_exhausted} -> {:deny, :invoke_budget_exhausted}
    end
  end

  defp charge_budget(outcome, _instance, _auth, _hold), do: outcome

  # ============================================================================
  # Root budget
  # ============================================================================

  @doc """
  Take one root-keyed invoke-budget slot of `instance` under `key`, held
  by the calling process and guarded in the same call
  (`Sanctum.Authority.BudgetGuard.acquire/5`): no instant exists at which
  the slot is taken and its holder's death would not give it back; with
  `charge`, nor its charge's row. A guard that does not answer hands out
  no slot.
  """
  @spec guarded_acquire_invoke(
          Instance.t(),
          Authority.t(),
          BudgetGuard.key(),
          BudgetGuard.charge()
        ) :: :ok | {:error, :invoke_budget_exhausted}
  def guarded_acquire_invoke(
        %Instance{} = instance,
        %Authority{budget: %Budget{} = budget},
        key,
        charge \\ nil
      ),
      do: BudgetGuard.acquire(instance, budget, key, self(), charge)

  @doc """
  Take over the guard on `instance`'s slot under `key` from `from`, the process that
  holds it: the calling process then holds the slot until it goes back by
  its key or its holder dies. `:released` means `from` no longer held it,
  so the caller holds nothing (`Sanctum.Authority.BudgetGuard.handover/5`).
  """
  @spec take_over_invoke(Instance.t(), Authority.t(), BudgetGuard.key(), pid()) ::
          :ok | :released
  def take_over_invoke(
        %Instance{} = instance,
        %Authority{budget: %Budget{} = budget},
        key,
        from
      )
      when is_pid(from),
      do: BudgetGuard.handover(instance, budget, key, from, self())

  @doc """
  Give back `instance`'s slot of the budget `budget_id` (a `Prima.Authority.Budget`'s
  id, which is its root's reservation's) under `key`, once, whoever holds
  it: a later release of the same key gives back nothing.
  """
  @spec release_invoke(Instance.t(), String.t(), BudgetGuard.key()) :: :ok
  def release_invoke(%Instance{} = instance, budget_id, key),
    do: BudgetGuard.release(instance, budget_id, key)
end
