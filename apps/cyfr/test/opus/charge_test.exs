# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ChargeTest do
  @moduledoc """
  A child under a known attempt charges the root's reservation row under
  a charge Sanctum's authority mints (`Sanctum.Authority.charge_identity/2`),
  whatever the caller passed, held by the id Opus mints for the child, and the
  row refuses the run when the reservation is full. A charge whose transaction finds this member's
  slot lost refuses the run as a lost slot, never as a budget.
  """

  use ExUnit.Case, async: false

  alias Prima.Test.AuthorityFixtures

  @child "r:local.ta:1.0.0"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    ctx = Sanctum.TestContext.local(:api)
    auth = AuthorityFixtures.root!()
    root_id = "exec_charge_id_root_#{System.unique_integer([:positive])}"

    {:ok, %{attempt: root_attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: root_id,
          reference: "#{AuthorityFixtures.caller_ref()}:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: auth.budget.id, cap: 1},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
      )

    {:ok, ctx: ctx, auth: auth, root_id: root_id, attempt: root_attempt.attempt}
  end

  # Opus mints the child's id, the holder's, before it asks for the
  # identity; that an admitted child's charge is held by it is
  # `Cyfr.Test.ScriptedWorkerTest`'s.
  test "charge_identity/2 mints a call's charge under its attempt, held by its execution", %{
    attempt: attempt
  } do
    opts = Sanctum.Authority.charge_identity([execution_id: "exec_child"], attempt)

    assert %{id: "chg_" <> _, attempt: ^attempt, holder_execution_id: "exec_child"} =
             Keyword.fetch!(opts, :charge)

    refute Map.has_key?(Keyword.fetch!(opts, :charge), :generation)

    # A charge the options carry is discarded: one is minted in its place,
    # and there is none without an attempt to mint it under.
    named = %{id: "chg_named", attempt: attempt, holder_execution_id: "exec_x"}
    opts = Sanctum.Authority.charge_identity([charge: named], attempt)
    assert %{id: "chg_" <> minted, attempt: ^attempt} = Keyword.fetch!(opts, :charge)
    refute "chg_" <> minted == named.id

    assert_raise FunctionClauseError, fn ->
      apply(Sanctum.Authority, :charge_identity, [[charge: named], nil])
    end
  end

  test "a child that names no parent, or no parent's attempt, is refused alike and admits nothing",
       %{ctx: ctx, auth: auth, root_id: root_id, attempt: attempt} do
    for unnamed <- [[attempt: attempt], [parent_execution_id: root_id]] do
      assert_raise ArgumentError, "a child names its parent and the parent's attempt", fn ->
        Opus.run_child(auth, @child, nil, @call, [ctx: ctx, declared_needs: []] ++ unnamed)
      end

      assert_raise ArgumentError, "a child names its parent and the parent's attempt", fn ->
        Opus.admit_child(
          auth,
          @child,
          nil,
          @call,
          [ctx: ctx, declared_needs: [], child_key: "key_unnamed"] ++ unnamed
        )
      end
    end

    assert [] =
             Arca.Repo.all(Arca.Schemas.ExecutionAttempt)
             |> Enum.reject(&(&1.execution_id == root_id))

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
  end

  test "a full reservation refuses an unnamed child before anything runs", %{
    ctx: ctx,
    auth: auth,
    root_id: root_id,
    attempt: attempt
  } do
    # The one slot is taken by another dispatch.
    :ok =
      Arca.BudgetReservations.charge(
        Sanctum.Context.actor(ctx),
        auth.budget.id,
        %{id: "other", attempt: attempt, holder_execution_id: nil},
        1
      )

    assert {:error, {:invoke_denied, :invoke_budget_exhausted}} =
             Opus.run_child(auth, @child, nil, @call,
               ctx: ctx,
               attempt: attempt,
               parent_execution_id: root_id,
               declared_needs: []
             )

    # Nothing was admitted, and the slot the transition took is back.
    assert [] =
             Arca.Repo.all(Arca.Schemas.ExecutionAttempt)
             |> Enum.reject(&(&1.execution_id == root_id))

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

    assert {:ok, [%{id: "other"}]} =
             Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), auth.budget.id)
  end

  test "a refused charge gives its slot back through its guard, so its holder's end frees no other",
       %{ctx: ctx, auth: auth, root_id: root_id, attempt: attempt} do
    test = self()

    # Another holder keeps one slot of the same budget.
    sibling =
      spawn(fn ->
        :ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, auth, "chg_sibling")
        send(test, :held)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :held

    :ok =
      Arca.BudgetReservations.charge(
        Sanctum.Context.actor(ctx),
        auth.budget.id,
        %{id: "other", attempt: attempt, holder_execution_id: nil},
        1
      )

    {holder, ref} =
      spawn_monitor(fn ->
        send(
          test,
          {:refused,
           Opus.run_child(auth, @child, nil, @call,
             ctx: ctx,
             attempt: attempt,
             parent_execution_id: root_id,
             declared_needs: []
           )}
        )
      end)

    assert_receive {:refused, {:error, {:invoke_denied, :invoke_budget_exhausted}}}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^holder, :normal}

    # The guard has taken the holder's end: a guard left behind would give
    # back a second slot, the sibling's.
    _ = :sys.get_state(Sanctum.Authority.BudgetGuard)
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

    Process.exit(sibling, :kill)
    Prima.Test.Wait.wait_until(fn -> Sanctum.TestContext.invoke_budget(auth).in_flight == 0 end)
  end

  # This member still believes it holds its slot (its cached standing)
  # after a successor took it over: the charge's own transaction finds it
  # lost, and the child is refused as its admission refuses a lost slot.
  test "a charge under a slot a successor took refuses the child as a lost slot, its slot given back",
       %{ctx: ctx, auth: auth, root_id: root_id, attempt: attempt} do
    slot = Arca.Test.Lease.hold!()
    :ok = Arca.Test.Lease.take_over!(slot)

    assert {:error, :control_plane_lost} =
             Opus.run_child(auth, @child, nil, @call,
               ctx: ctx,
               attempt: attempt,
               parent_execution_id: root_id,
               declared_needs: []
             )

    assert [] =
             Arca.Repo.all(Arca.Schemas.ExecutionAttempt)
             |> Enum.reject(&(&1.execution_id == root_id))

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), auth.budget.id)
  end
end
