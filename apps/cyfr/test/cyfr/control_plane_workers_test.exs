# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ControlPlaneWorkersTest do
  @moduledoc """
  Background work runs only while this opening holds its CYFR's lease,
  and is asked on every tick: once the lease lapses under a running
  worker, its next tick writes nothing, and once the opening holds again
  the work goes on.
  """

  # Flips the suite's CYFR's standing record, which every test reads.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ControlPlane

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cyfr.Test.Lease.keep!(instance)
    {:ok, instance: instance}
  end

  test "the retention tick deletes nothing without the slot, and sweeps once it is regained",
       %{instance: instance} do
    hash = :crypto.hash(:sha256, "expired-#{System.unique_integer([:positive])}")

    :ok =
      Arca.SessionStorage.create_session(
        instance,
        hash,
        %{
          user_id: "user_1",
          address: Sanctum.private_address(instance),
          email: "user@example.com",
          provider: "github",
          permissions: "[]",
          expires_at: DateTime.add(DateTime.utc_now(), -60, :second),
          token_prefix: "cyfr_"
        },
        Arca.Test.Actor.issuance("user_1")
      )

    Prima.Test.Env.put_app_env(:cyfr, :retention_scheduler_enabled, true)

    ControlPlane.record(instance, :lost)
    tick!()
    # Without the slot the tick does nothing at all: it does not even ask
    # for the cycle's claim.
    assert {:error, :not_found} =
             Arca.JobClaims.read(instance, "retention", Arca.JobClaims.instance_key())

    assert sessions(hash) == 1

    ControlPlane.record(instance, :unclaimed)
    tick!()
    assert sessions(hash) == 0
  end

  for loss <- [:lost, :expired] do
    test "no runner starts when the slot is #{loss}", %{instance: instance} do
      standing =
        case unquote(loss) do
          :lost -> :lost
          :expired -> {:held, 0}
        end

      ControlPlane.record(instance, standing)
      thread_id = "thr_#{System.unique_integer([:positive])}"

      assert {:error, :control_plane_lost} = Aqua.Runner.ensure(instance, thread_id, "ath_test")
      assert :ignore = Aqua.Runner.start_link({instance, thread_id, "ath_test"})
      assert Aqua.Runner.whereis(instance, thread_id) == nil
    end
  end

  # One tick of the shipped scheduler, entered by its start: its first
  # cycles run in tasks of its own, awaited here before its stop, which
  # cancels the next.
  defp tick! do
    pid = start_supervised!(Cyfr.RetentionScheduler)

    Prima.Test.Wait.wait_until(
      fn -> :sys.get_state(pid).running == %{} end,
      5_000,
      "the first cycles to end"
    )

    :ok = stop_supervised(Cyfr.RetentionScheduler)
  end

  defp sessions(hash) do
    Arca.Repo.aggregate(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash), :count)
  end
end
