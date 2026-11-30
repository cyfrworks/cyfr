# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ChargeTest do
  @moduledoc """
  A child under a known attempt, called or spawned, charges the root's
  reservation row whether or not the caller named the charge: the
  chain gives an unnamed one an identity and a pre-minted child id, and
  the row refuses the run when the reservation is full.
  """

  use ExUnit.Case, async: false

  alias Opus.Charge
  alias Prima.Test.AuthorityFixtures

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    ctx = Sanctum.TestContext.local(:api)
    auth = AuthorityFixtures.root!()
    root_id = "exec_charge_id_root_#{System.unique_integer([:positive])}"

    {:ok, %{attempt: root_attempt}} =
      Arca.Execution.admit(
        %{
          id: root_id,
          reference: "#{AuthorityFixtures.formula_ref()}:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          component_type: "formula",
          origin: :programmatic
        },
        reservation: %{budget_id: auth.budget.id, cap: 1},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify/1
      )

    {:ok, ctx: ctx, auth: auth, root_id: root_id, attempt: root_attempt.attempt}
  end

  test "identify/1 names an unnamed child under its attempt and mints its id", %{
    attempt: attempt
  } do
    for guest_fn <- [:spawn, :call] do
      opts = Charge.identify(ctx: nil, attempt: attempt, guest_fn: guest_fn)

      assert %{id: "chg_" <> _, attempt: ^attempt, generation: 0, holder_execution_id: child} =
               Keyword.fetch!(opts, :charge)

      assert child == Keyword.fetch!(opts, :execution_id)
      assert String.starts_with?(child, "exec_")
    end

    # A given identity and id are kept; no attempt, no identity.
    given = %{
      id: "call:t:1:c1:g0",
      attempt: attempt,
      generation: 0,
      holder_execution_id: "exec_x"
    }

    assert [charge: ^given] = Charge.identify(charge: given)
    assert [guest_fn: :spawn] = Charge.identify(guest_fn: :spawn)
  end

  test "a full reservation refuses an unnamed spawn before anything runs", %{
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
        %{id: "other", attempt: attempt, generation: 0, holder_execution_id: nil},
        1
      )

    assert {:error, {:invoke_denied, :invoke_budget_exhausted}} =
             Opus.run_child(auth, "reagent:local.ta:1.0.0", nil, %{},
               ctx: ctx,
               attempt: attempt,
               parent_execution_id: root_id,
               root_execution_id: root_id,
               declared_needs: [],
               guest_fn: :spawn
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
        :ok = Sanctum.Authority.guarded_acquire_invoke(auth, "chg_sibling")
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
        %{id: "other", attempt: attempt, generation: 0, holder_execution_id: nil},
        1
      )

    {holder, ref} =
      spawn_monitor(fn ->
        send(
          test,
          {:refused,
           Opus.run_child(auth, "reagent:local.ta:1.0.0", nil, %{},
             ctx: ctx,
             attempt: attempt,
             parent_execution_id: root_id,
             root_execution_id: root_id,
             declared_needs: [],
             guest_fn: :call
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
end
