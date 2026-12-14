# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority do
  @moduledoc """
  The live half of `Prima.Authority`: what an authority does against this
  node's running state rather than as data.

    * `step/5` is `Prima.Authority.Transition.step/3` with the root budget
      of the CYFR it is given charged. Every outcome that starts work — a
      child, or an allowed tool dispatch, whether called or spawned —
      takes one slot of the root-keyed invoke budget at this single
      chokepoint, under the key its caller names; exhaustion turns the
      outcome into `{:deny, :invoke_budget_exhausted}`. A denied or
      malformed step consumes nothing. The slot is taken guarded, its
      holder the calling process, and goes back once: by its key
      (`release_invoke/3`) when the work settles, by its charge once a
      settlement of the descendant that holds it has deleted the charge's
      row (`release_settled/2`), or by its holder's death.
    * The invoke-budget slots (`Sanctum.Authority.BudgetCounter`) behind
      the budget id, whose count is the slots held, reached only through
      the guard: `guarded_acquire_invoke/4`, `take_over_invoke/4`,
      `release_invoke/3` and `release_settled/2`. A budget is one CYFR's
      state, so each takes the opening it charges first (`Prima.Instance`),
      and its slots are held under that CYFR's id. The id names the root's
      reservation row (`Arca.BudgetReservations`), which is the authority
      on what is in flight; the count on this node is a pre-check.
    * The charge rows held against that reservation, one per child or
      call under a chain's attempt, which nothing above this module names.
      No caller names who owns a place: a charge's id, its holder, the
      hold an admission stamps, a slot's key and a budget's id are minted
      here or in Opus from the admitted attempt and its authority, or
      checked by the store in the transaction that takes or admits them;
      a settlement's list of charges gives back only the slots whose rows
      were written and are gone.
    * A turn's places (`take_turn_place/4`, `give_back_turn_place/4`):
      the count of a turn's calls in flight, one guarded slot per call,
      held under the turn and the fence the gate verified it running at,
      to the one limit `Prima.TurnStep.in_flight/0` defines. A turn is no
      execution and holds no reservation, so its places are slots alone,
      counted under a term (`t:Sanctum.Authority.BudgetCounter.count/0`).
      A budget's id is text, which every slot function of a run requires,
      so only these two name a turn's count.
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
  gives back the slot (`release_settled/2`). With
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
       when elem(outcome, 0) in [:child, :allow_tool] do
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
        %Authority{budget: %Budget{id: id} = budget},
        key,
        charge \\ nil
      )
      when is_binary(id),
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
        %Authority{budget: %Budget{id: id} = budget},
        key,
        from
      )
      when is_binary(id) and is_pid(from),
      do: BudgetGuard.handover(instance, budget, key, from, self())

  @doc """
  Give back `instance`'s slot of the budget `budget_id` (a `Prima.Authority.Budget`'s
  id, which is its root's reservation's) under `key`, once, whoever holds
  it: a later release of the same key gives back nothing.
  """
  @spec release_invoke(Instance.t(), String.t(), BudgetGuard.key()) :: :ok
  def release_invoke(%Instance{} = instance, budget_id, key) when is_binary(budget_id),
    do: BudgetGuard.release(instance, budget_id, key)

  @doc """
  Give back the slot of each of `charges` (`%{reservation_id, id}`, as a
  settlement answers them, `Arca.Execution.settle_descendants!/2`) whose
  charge row was written and is gone. A slot is marked once the store has
  taken its row (`take_charge/5`), and the mark is read before the store
  is, so a row absent after it was deleted, by the settlement in its
  transaction, a give-back or a sweep, and its slot is owed back. A slot
  with no mark is never given back here: neither one taken a moment
  before its row is written nor a turn's place, which writes none. A
  charge whose row stands is a live holder's, and a reservation
  `actor`'s athanor does not hold names no charge of its own (a charge
  stands only in its reservation's athanor): neither gives back
  anything. A store that cannot answer gives back nothing of that
  reservation and answers its error; each of its slots then goes back
  with its holder.
  """
  @spec release_settled(Prima.Actor.t(), [%{reservation_id: String.t(), id: String.t()}]) ::
          :ok | {:error, term()}
  def release_settled(%Prima.Actor{} = actor, charges) when is_list(charges) do
    charges
    |> Enum.filter(&BudgetGuard.charge_written?(actor.instance, &1.reservation_id, &1.id))
    |> Enum.group_by(& &1.reservation_id, & &1.id)
    |> Enum.map(fn {budget_id, ids} -> release_gone(actor, budget_id, ids) end)
    |> Enum.find(:ok, &match?({:error, _}, &1))
  end

  defp release_gone(actor, budget_id, ids) do
    with %{} <- Arca.BudgetReservations.lookup(actor, budget_id),
         {:ok, live} <- Arca.BudgetReservations.charges(actor, budget_id) do
      standing = MapSet.new(live, & &1.id)

      ids
      |> Enum.reject(&MapSet.member?(standing, &1))
      |> Enum.each(&release_invoke(actor.instance, budget_id, &1))
    else
      nil -> :ok
      {:error, _} = error -> error
    end
  end

  # ============================================================================
  # A turn's places
  # ============================================================================

  @doc """
  Take one place among the calls in flight of the turn `turn_id` at
  `fence`, under `key`, held by the calling process and guarded in the
  same call (`Sanctum.Authority.BudgetGuard.acquire/5`), so its death
  gives it back. The turn and fence are those the gate verified running
  in the caller's athanor, and the limit is `Prima.TurnStep.in_flight/0`:
  no caller names whose places they are or how many there may be. A turn
  taken over runs at a new fence, which counts afresh; the places of the
  calls still running at the old one go back as each ends.
  `{:error, :invoke_budget_exhausted}` when the turn holds as many.
  """
  @spec take_turn_place(Instance.t(), String.t(), integer(), BudgetGuard.key()) ::
          :ok | {:error, :invoke_budget_exhausted}
  def take_turn_place(%Instance{} = instance, turn_id, fence, key)
      when is_binary(turn_id) and is_integer(fence) and is_binary(key) do
    places = %{id: turn_places(turn_id, fence), cap: Prima.TurnStep.in_flight()}
    BudgetGuard.acquire(instance, places, key, self())
  end

  @doc "Give back the place `take_turn_place/4` took under `key`, once."
  @spec give_back_turn_place(Instance.t(), String.t(), integer(), BudgetGuard.key()) :: :ok
  def give_back_turn_place(%Instance{} = instance, turn_id, fence, key)
      when is_binary(turn_id) and is_integer(fence) and is_binary(key),
      do: BudgetGuard.release(instance, turn_places(turn_id, fence), key)

  # What a turn's places are counted under at one fence: a term, which no
  # budget's id, a string, can equal, whatever an authority names.
  defp turn_places(turn_id, fence), do: {:turn, turn_id, fence}

  # ============================================================================
  # Charge rows
  # ============================================================================

  @typedoc "What a refused charge answers, the same for a child and for a call."
  @type charge_refusal ::
          {:invoke_denied,
           :invoke_budget_exhausted
           | :stale_attempt
           | :reservation_released
           | :foreign_reservation}
          | :control_plane_lost
          | :no_athanor
          | :unavailable

  @doc """
  The options of a child or a call under `attempt` with the charge this
  module mints for it (`%{id, attempt, holder_execution_id}`), held by
  `opts[:execution_id]`, a child's own; a call names none, and its window
  holds its charge. A charge `opts` already carries is discarded: a
  charge's id is minted here alone, once per dispatch, so no two
  dispatches hold one key.
  """
  @spec charge_identity(keyword(), String.t()) :: keyword()
  def charge_identity(opts, attempt) when is_list(opts) and is_binary(attempt) do
    Keyword.put(opts, :charge, %{
      id: Prima.UUID7.generate_id("chg"),
      attempt: attempt,
      holder_execution_id: Keyword.get(opts, :execution_id)
    })
  end

  @doc """
  Take `charge`'s row against the reservation of `authority`'s budget, in
  `actor`'s athanor. A row with no holder is held for `window` ms on the
  database's clock, from inside the transaction that writes it; with
  `nil` it stands until its holder or its attempt ends. A row taken marks
  the slot under `slot` as charged (`BudgetGuard.charge_written/3`), the
  one mark a settlement gives a slot back by (`release_settled/2`). An
  actor with no athanor takes no row and answers `:ok`.

  A refused row gives back the slot the step took under `slot`, with its
  guard, so the holder's later death gives back nothing twice; a slot
  another process holds under the same key, which the step found taken
  and took nothing of, is not this take's and stays
  (`BudgetGuard.release_held/4`). A slot
  lost under the charge's transaction is refused as admission refuses a
  member that knew it (`:control_plane_lost`); an actor the store finds
  no athanor for, as its credential (`:no_athanor`); any other failure of
  the store, `:unavailable`.
  """
  @spec take_charge(
          Prima.Actor.t(),
          Authority.t(),
          Arca.BudgetReservations.charge(),
          BudgetGuard.key(),
          pos_integer() | nil
        ) :: :ok | {:error, charge_refusal()}
  def take_charge(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %Authority{budget: %Budget{id: budget_id}},
        %{id: _} = charge,
        slot,
        window
      )
      when is_binary(athanor_id) do
    case Arca.BudgetReservations.charge(actor, budget_id, charge, 1, holder_window_ms: window) do
      :ok ->
        BudgetGuard.charge_written(actor.instance, budget_id, slot)

      refused ->
        BudgetGuard.release_held(actor.instance, budget_id, slot, self())
        {:error, charge_refusal(refused)}
    end
  end

  def take_charge(%Prima.Actor{}, %Authority{}, %{id: _}, _slot, _window), do: :ok

  defp charge_refusal(:exhausted), do: {:invoke_denied, :invoke_budget_exhausted}
  defp charge_refusal(:stale_attempt), do: {:invoke_denied, :stale_attempt}
  defp charge_refusal(:released), do: {:invoke_denied, :reservation_released}
  defp charge_refusal(:foreign_reservation), do: {:invoke_denied, :foreign_reservation}
  defp charge_refusal({:error, :not_owner}), do: :control_plane_lost
  defp charge_refusal({:error, :no_athanor}), do: :no_athanor
  defp charge_refusal({:error, _}), do: :unavailable

  @doc """
  Give back the charge row `id` against the reservation `budget_id` (a
  `Prima.Authority.Budget`'s id), in `actor`'s athanor, idempotently: a
  row already given back, settled or swept answers `:ok`. A store that
  cannot take it answers its error, and the row is reclaimed by
  `sweep_charges/1` once its holder or its attempt has ended.
  """
  @spec give_back_charge(Prima.Actor.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def give_back_charge(%Prima.Actor{} = actor, budget_id, id)
      when is_binary(budget_id) and is_binary(id),
      do: Arca.BudgetReservations.release(actor, budget_id, id)

  @doc """
  Reclaim the charge rows of `actor`'s athanor that no live holder will
  give back: a child's that never reached admission in time, one whose
  admitted holder has ended, and one with no holder whose window has
  passed or whose attempt has ended (`Arca.BudgetReservations.sweep/1`).
  Answers how many were reclaimed.
  """
  @spec sweep_charges(Prima.Actor.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep_charges(%Prima.Actor{} = actor), do: Arca.BudgetReservations.sweep(actor)
end
