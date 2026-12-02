# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ClaimWritersBetweenOpeningsTest do
  @moduledoc """
  Between openings no file is open and no repo runs: every Arca function
  that writes a claim answers its refusal (`Arca.ControlPlane.claimable/0`)
  and raises nothing. Each case stops the suite's opening for real and puts
  it back, as `Arca.InstanceTest` does; in an umbrella's VM the running
  opening is the host's, set aside for the module
  (`Arca.Test.SuiteBoot.own_opening!/0`).
  """

  # Stops the suite's opening, which every other case's pool is: alone.
  use ExUnit.Case, async: false

  alias Arca.Test.SuiteBoot

  setup_all do
    SuiteBoot.own_opening!()
  end

  setup do
    {:ok, suite, suite_target} = Arca.Instance.current()

    # Registered before the suite's opening stops.
    on_exit(fn ->
      :ok = SuiteBoot.stop_opening!()
      SuiteBoot.start_opening!({suite, suite_target})
    end)

    :ok = SuiteBoot.stop_opening!()
    assert Arca.Instance.current() == :none
    {:ok, actor: Arca.Test.Actor.in_athanor("ath_between"), activation: suite.activation}
  end

  test "an admission answers :not_owner", %{actor: actor} do
    assert {:error, :not_owner} =
             Arca.Execution.admit(
               %{
                 id: "exec_between",
                 reference: "r:local.demo:1.0.0",
                 user_id: "usr_between",
                 athanor_id: actor.athanor_id,
                 function: "api#run",
                 origin: :programmatic
               },
               grant: grant!(actor.athanor_id),
               verify: &Arca.Test.Actor.admits/1
             )
  end

  # A standing grant, built without the database there is none of.
  defp grant!(athanor_id) do
    {:ok, grant} = Prima.ExecutionGrant.new(athanor_id, 1)
    grant
  end

  test "an occurrence's claim and its recovery answer :not_owner", %{
    actor: actor,
    activation: activation
  } do
    schedule = %{
      id: "sched_between",
      athanor_id: actor.athanor_id,
      next_run_at: DateTime.utc_now()
    }

    cadence = %{next_after: fn instant -> {:ok, instant} end, missed_bound_ms: 0}

    assert {:error, :not_owner} = Arca.ScheduleOccurrences.claim(schedule, activation, cadence)

    assert {:error, :not_owner} =
             Arca.ScheduleOccurrences.recover(actor, "occ_between", "boot-gone", activation)
  end

  test "a turn's acceptance, start, takeover and recovered pause answer :not_owner", %{
    actor: actor
  } do
    assert {:error, :not_owner} = Arca.TurnStorage.accept_message(actor, "thr_between", %{})
    assert {:error, :not_owner} = Arca.TurnStorage.start(actor, "trn_between", %{})
    assert {:error, :not_owner} = Arca.TurnStorage.takeover(actor, "trn_between", %{})
    assert {:error, :not_owner} = Arca.TurnStorage.pause_recovered(actor, "trn_between", %{})
  end

  test "a budget charge and a provisioning claim answer :not_owner", %{
    actor: actor,
    activation: activation
  } do
    assert {:error, :not_owner} =
             Arca.BudgetReservations.charge(actor, "rsv_between", %{id: "c1", attempt: "att"}, 1)

    assert {:error, :not_owner} =
             Arca.ProvisioningClaims.claim(actor, activation <> "/a", "first_need", 1_000, :none)
  end

  test "a job claim's take answers :not_owner, and its renewal and release :taken", %{
    activation: activation
  } do
    held = %{kind: "worker_watch", key: "svc-between", owner: activation, fence: 1}

    assert {:error, :not_owner} =
             Arca.JobClaims.claim("worker_watch", "svc-between", activation, 1_000)

    assert :taken = Arca.JobClaims.renew(held, 1_000)
    assert :taken = Arca.JobClaims.release(held)
  end
end
