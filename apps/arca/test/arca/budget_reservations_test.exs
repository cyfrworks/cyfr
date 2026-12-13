# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.BudgetReservationsTest do
  @moduledoc """
  A charge is one dispatch's hold: inserted first so a retry conflicts
  instead of charging twice, incremented under the cap atomically,
  released idempotently, and reclaimed by the holder's fate — never by
  the parent's alone, never by age when a deadline is what the store
  enforces.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.BudgetReservations
  alias Arca.ExecutionAttempts

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()
    budget_id = "bgt_#{System.unique_integer([:positive])}"

    {:ok, %{execution: root, attempt: attempt}} =
      Arca.Execution.admit(
        actor.instance,
        %{
          id: "exec_root_#{System.unique_integer([:positive])}",
          reference: "r:local.demo:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: budget_id, cap: 3},
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    {:ok, actor: actor, root: root, attempt: attempt, budget: budget_id}
  end

  defp charge(actor, budget, attempt, id, opts \\ []) do
    BudgetReservations.charge(
      actor,
      budget,
      %{
        id: id,
        attempt: attempt,
        generation: Keyword.get(opts, :generation, 0),
        holder_execution_id: Keyword.get(opts, :holder)
      },
      1,
      Keyword.take(opts, [:holder_window_ms])
    )
  end

  defp charged(actor, budget),
    do: BudgetReservations.lookup(actor, budget).charged

  defp child!(actor, root, id) do
    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        actor.instance,
        %{
          id: id,
          reference: "r:local.files:0.1.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          parent_execution_id: root.id,
          root_execution_id: root.id
        },
        Arca.Test.Actor.standing(actor.athanor_id)
      )

    attempt
  end

  test "a charge counts once, a taken id is refused, the cap refuses the fourth, and release is idempotent",
       %{actor: actor, budget: budget, attempt: attempt} do
    a = attempt.attempt
    assert :ok = charge(actor, budget, a, "c1")
    assert {:error, :charge_taken} = charge(actor, budget, a, "c1")
    assert charged(actor, budget) == 1

    assert :ok = charge(actor, budget, a, "c2")
    assert :ok = charge(actor, budget, a, "c3")
    assert :exhausted = charge(actor, budget, a, "c4")
    assert charged(actor, budget) == 3
    assert {:ok, rows} = BudgetReservations.charges(actor, budget)
    assert Enum.map(rows, & &1.id) == ["c1", "c2", "c3"]

    assert :ok = BudgetReservations.release(actor, budget, "c2")
    assert :ok = BudgetReservations.release(actor, budget, "c2")
    assert charged(actor, budget) == 2
    assert :ok = charge(actor, budget, a, "c4")
  end

  test "a charge under a slot a successor took is refused, and nothing is charged", %{
    actor: actor,
    budget: budget,
    attempt: attempt
  } do
    slot = Arca.Test.Lease.hold!()
    :ok = Arca.Test.Lease.take_over!(slot)

    assert {:error, :not_owner} = charge(actor, budget, attempt.attempt, "c1")
    assert charged(actor, budget) == 0
    assert {:ok, []} = BudgetReservations.charges(actor, budget)
  end

  test "a charge names the owner of the slot its transaction verified", %{
    actor: actor,
    budget: budget,
    attempt: attempt
  } do
    slot = Arca.Test.Lease.hold!()
    assert :ok = charge(actor, budget, attempt.attempt, "c1")
    assert {:ok, [%{runner_id: runner}]} = BudgetReservations.charges(actor, budget)
    assert runner == slot.owner
  end

  test "one slot left, eight concurrent charges: exactly one lands", %{
    actor: actor,
    budget: budget,
    attempt: attempt
  } do
    a = attempt.attempt
    :ok = charge(actor, budget, a, "c1")
    :ok = charge(actor, budget, a, "c2")

    results =
      1..8
      |> Task.async_stream(fn i -> charge(actor, budget, a, "race_#{i}") end, max_concurrency: 8)
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &(&1 == :exhausted)) == 7
    assert charged(actor, budget) == 3
  end

  # A root admitted with a reservation of its own in the same athanor.
  defp other_root!(actor) do
    budget_id = "bgt_#{System.unique_integer([:positive])}"

    {:ok, %{execution: root, attempt: attempt}} =
      Arca.Execution.admit(
        actor.instance,
        %{
          id: "exec_root_#{System.unique_integer([:positive])}",
          reference: "r:local.demo:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: budget_id, cap: 3},
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    {root, attempt, budget_id}
  end

  test "an attempt charges only its own root's reservation, judged after its standing and the reservation's",
       %{actor: actor, root: root, budget: budget} do
    {_other, other_attempt, _other_budget} = other_root!(actor)

    # Another root's attempt, live, against this root's open reservation.
    assert :foreign_reservation = charge(actor, budget, other_attempt.attempt, "c_foreign")
    assert charged(actor, budget) == 0
    assert {:ok, []} = BudgetReservations.charges(actor, budget)

    # A descendant of the root charges it.
    child = child!(actor, root, "exec_child_#{System.unique_integer([:positive])}")
    assert :ok = charge(actor, budget, child.attempt, "c_child")

    # A stale attempt and a closed reservation are answered as themselves.
    {_third, third_attempt, _third_budget} = other_root!(actor)

    {:ok, _given} =
      Arca.Repo.transaction(fn -> BudgetReservations.settle!(actor, [], [root.id]) end)

    assert :released = charge(actor, budget, third_attempt.attempt, "c_released")

    :ok =
      ExecutionAttempts.close(
        actor,
        other_attempt.attempt,
        "completed",
        "ok",
        Arca.Test.Actor.stored()
      )

    assert :stale_attempt = charge(actor, budget, other_attempt.attempt, "c_stale")
  end

  test "a stale authorizing attempt and a released reservation cannot charge", %{
    actor: actor,
    root: root,
    budget: budget,
    attempt: attempt
  } do
    assert :ok = charge(actor, budget, attempt.attempt, "c1")

    assert {:ok, given} =
             Arca.Repo.transaction(fn ->
               BudgetReservations.settle!(actor, [], [root.id])
             end)

    assert given == %{}
    assert %{released_at: %DateTime{}} = BudgetReservations.lookup(actor, budget)

    assert :released = charge(actor, budget, attempt.attempt, "c2")

    :ok =
      ExecutionAttempts.close(actor, attempt.attempt, "completed", "ok", Arca.Test.Actor.stored())

    assert :stale_attempt = charge(actor, budget, attempt.attempt, "c3")
  end

  test "reclamation follows the holder's fate and drops dead holds",
       %{actor: actor, root: root, budget: budget, attempt: attempt} do
    a = attempt.attempt
    child_attempt = child!(actor, root, "exec_child_a")

    # An admitted charge whose holder still runs survives the sweep.
    :ok = charge(actor, budget, a, "held", holder: "exec_child_a")

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.BudgetCharge, where: c.id == "held"),
        set: [admitted_at: DateTime.utc_now()]
      )

    assert {:ok, 0} = BudgetReservations.sweep(actor)
    assert charged(actor, budget) == 1

    # The holder ends: its failed release is repaired by the sweep.
    :ok =
      ExecutionAttempts.close(
        actor,
        child_attempt.attempt,
        "completed",
        "ok",
        Arca.Test.Actor.stored()
      )

    assert {:ok, 1} = BudgetReservations.sweep(actor)
    assert charged(actor, budget) == 0

    # A hold that never reached admission is dropped once its window
    # passed, and only then.
    :ok = charge(actor, budget, a, "never", holder: "exec_never")
    assert {:ok, 0} = BudgetReservations.sweep(actor)

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.BudgetCharge, where: c.id == "never"),
        set: [admit_by: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

    assert {:ok, 1} = BudgetReservations.sweep(actor)

    # A charge with no holder goes with its deadline, or with its
    # authorizing attempt.
    :ok = charge(actor, budget, a, "call_late", holder_window_ms: 300_000)
    :ok = charge(actor, budget, a, "call_live", holder_window_ms: 300_000)

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.BudgetCharge, where: c.id == "call_late"),
        set: [holder_deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

    assert {:ok, 1} = BudgetReservations.sweep(actor)

    assert {:ok, [%{id: "call_live"}]} =
             BudgetReservations.charges(actor, budget)

    :ok = ExecutionAttempts.close(actor, a, "completed", "ok", Arca.Test.Actor.stored())
    assert {:ok, 1} = BudgetReservations.sweep(actor)
    assert charged(actor, budget) == 0
  end

  test "a new generation is a new charge, and the old generation's release cannot touch it", %{
    actor: actor,
    budget: budget,
    attempt: attempt
  } do
    a = attempt.attempt
    :ok = charge(actor, budget, a, "call:t:1:c1:g0", holder: "exec_g0")
    :ok = charge(actor, budget, a, "call:t:1:c1:g1", generation: 1, holder: "exec_g1")
    assert charged(actor, budget) == 2

    assert :ok = BudgetReservations.release(actor, budget, "call:t:1:c1:g0")

    assert {:ok, [%{id: "call:t:1:c1:g1"}]} =
             BudgetReservations.charges(actor, budget)

    assert charged(actor, budget) == 1
  end
end
