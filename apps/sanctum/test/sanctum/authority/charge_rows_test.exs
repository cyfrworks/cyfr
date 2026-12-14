# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.ChargeRowsTest do
  @moduledoc """
  A charge row is refused with one mapping, whoever takes it: each answer
  of the store reads as its own refusal, never as a spent budget it is
  not, and the slot the step took goes back with it. A row is taken,
  given back and swept in its own athanor alone.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Arca.Test.SuiteBoot
  alias Prima.Test.AuthorityFixtures
  alias Sanctum.Authority

  setup do
    Arca.Test.Sandbox.setup!(%{async: false})
    auth = AuthorityFixtures.root!()
    {actor, root_id, attempt} = root!(auth)
    {:ok, auth: auth, actor: actor, root_id: root_id, attempt: attempt}
  end

  # A root admitted with a reservation of one place, in an athanor of its
  # own.
  defp root!(auth) do
    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create(SuiteBoot.instance(), %{
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        name: "Charges",
        slug: "charges-#{System.unique_integer([:positive])}",
        created_by: "system"
      })

    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Sanctum.Context.internal(SuiteBoot.instance(),
          athanor_id: athanor.id,
          scope: :athanor,
          via: :system
        )
      )

    root_id = Prima.UUID7.execution_id()

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        SuiteBoot.instance(),
        %{
          id: root_id,
          reference: "#{AuthorityFixtures.caller_ref()}:1.0.0",
          user_id: "usr_charges",
          athanor_id: athanor.id,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: auth.budget.id, cap: 1},
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(SuiteBoot.instance(), &1)
      )

    {Prima.Actor.in_athanor(SuiteBoot.instance(), athanor.id), root_id, attempt.attempt}
  end

  # The step's slot under `id`, taken guarded as `Sanctum.Authority.step/5`
  # takes it, then the charge's row under the same id.
  defp take(actor, auth, attempt, id, window \\ 60_000) do
    :ok = Authority.guarded_acquire_invoke(actor.instance, auth, id)
    charge = %{id: id, attempt: attempt, holder_execution_id: nil}
    Authority.take_charge(actor, auth, charge, id, window)
  end

  defp in_flight(auth), do: Sanctum.TestContext.invoke_budget(auth).in_flight

  test "a full reservation is refused as a spent budget, its slot given back", %{
    auth: auth,
    actor: actor,
    attempt: attempt
  } do
    assert :ok = take(actor, auth, attempt, "chg_first")

    assert {:error, {:invoke_denied, :invoke_budget_exhausted}} =
             take(actor, auth, attempt, "chg_full")

    assert in_flight(auth) == 1
    assert {:ok, [%{id: "chg_first"}]} = Arca.BudgetReservations.charges(actor, auth.budget.id)

    assert :ok = Authority.give_back_charge(actor, auth.budget.id, "chg_first")
    assert :ok = Authority.give_back_charge(actor, auth.budget.id, "chg_first")
    :ok = Authority.release_invoke(actor.instance, auth.budget.id, "chg_first")
    assert %{charged: 0} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
  end

  test "a closed reservation is refused as released, its slot given back", %{
    auth: auth,
    actor: actor,
    root_id: root_id,
    attempt: attempt
  } do
    {:ok, _given} =
      Arca.Repo.transaction(fn -> Arca.BudgetReservations.settle!(actor, [], [root_id]) end)

    assert {:error, {:invoke_denied, :reservation_released}} = take(actor, auth, attempt, "chg_c")
    assert in_flight(auth) == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end

  test "an attempt that no longer holds its execution is refused as stale, its slot given back",
       %{auth: auth, actor: actor, attempt: attempt} do
    :ok =
      Arca.ExecutionAttempts.close(actor, attempt, "completed", "ok", Arca.Test.Actor.stored())

    assert {:error, {:invoke_denied, :stale_attempt}} = take(actor, auth, attempt, "chg_s")
    assert in_flight(auth) == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end

  # The store refuses the charge's row: a trigger, transactional test
  # state gone with the sandbox.
  test "a store that cannot take the charge is refused as unavailable, its slot given back", %{
    auth: auth,
    actor: actor,
    attempt: attempt
  } do
    Arca.Repo.query!("""
    CREATE TRIGGER test_charge_refused BEFORE INSERT ON budget_charges
    BEGIN SELECT RAISE(ABORT, 'test insert refused'); END
    """)

    assert {:error, :unavailable} = take(actor, auth, attempt, "chg_u")
    assert in_flight(auth) == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end

  # No retry helps an actor the store can name no athanor for: it is
  # refused as its credential is.
  # A take refused because its id is already taken gives back only what
  # its own step took: the slot under that key is the live holder's, which
  # the step found taken and took nothing of.
  test "a take of an id already taken leaves the live holder's slot and row", %{
    auth: auth,
    actor: actor,
    attempt: attempt
  } do
    test = self()

    holder =
      spawn(fn ->
        :ok = take(actor, auth, attempt, "chg_live")
        send(test, :taken)

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive :taken, 5_000

    assert {:error, :unavailable} = take(actor, auth, attempt, "chg_live")

    assert {1, 1, {:ok, [%{id: "chg_live"}]}} =
             {Arca.BudgetReservations.lookup(actor, auth.budget.id).charged,
              Sanctum.TestContext.invoke_budget(auth).in_flight,
              Arca.BudgetReservations.charges(actor, auth.budget.id)}
  end

  test "an actor with no athanor the store can name is refused as its credential", %{
    auth: auth,
    actor: actor,
    attempt: attempt
  } do
    assert {:error, :no_athanor} = take(%{actor | athanor_id: ""}, auth, attempt, "chg_a")
    assert in_flight(auth) == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end

  test "no charge, or no athanor, takes no row", %{auth: auth, actor: actor, attempt: attempt} do
    charge = %{id: "chg_n", attempt: attempt, holder_execution_id: nil}
    assert :ok = Authority.take_charge(actor, auth, nil, "chg_n", 60_000)
    assert :ok = Authority.take_charge(%{actor | athanor_id: nil}, auth, charge, "chg_n", 60_000)
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end

  test "another athanor gives back and sweeps none of this athanor's rows", %{
    auth: auth,
    actor: actor,
    attempt: attempt
  } do
    {other, _root_id, _attempt} = root!(AuthorityFixtures.root!())

    assert :ok = take(actor, auth, attempt, "chg_t", 1)
    :ok = Authority.release_invoke(actor.instance, auth.budget.id, "chg_t")

    assert {:ok, [%{holder_deadline: due}]} =
             Arca.BudgetReservations.charges(actor, auth.budget.id)

    wait_until(fn -> DateTime.compare(Arca.ServerMetaStorage.now!(), due) == :gt end, 5_000)

    assert :ok = Authority.give_back_charge(other, auth.budget.id, "chg_t")
    assert {:ok, 0} = Authority.sweep_charges(other)
    assert {:ok, [%{id: "chg_t"}]} = Arca.BudgetReservations.charges(actor, auth.budget.id)

    assert {:ok, 1} = Authority.sweep_charges(actor)
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end
end
