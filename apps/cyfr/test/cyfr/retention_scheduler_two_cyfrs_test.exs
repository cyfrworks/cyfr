# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RetentionSchedulerTwoCyfrsTest do
  @moduledoc """
  An opening runs its CYFR's retention cycle as it opens, not at the next
  six-hour tick, and that cycle is its CYFR's alone. B is opened beside A
  and seeded with A's local ids (`Cyfr.Test.Instances`); each holds an
  expired session under the same token hash, so a cycle of A's that
  reached B would read as B's own sweep.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.JobClaims
  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.Test.Instances

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup tags do
    Instances.checkout!(tags)
    Prima.Test.Env.put_app_env(:cyfr, :retention_scheduler_enabled, true)
    %{a: Instances.a(), b: Instances.b()}
  end

  test "an opening's cycle runs at once, sweeps its own CYFR and leaves the other's rows",
       %{a: a, b: b} do
    scheduler = start_supervised!(Cyfr.RetentionScheduler)

    # Its own start runs one cycle for each CYFR open then; both end.
    idle!(scheduler)
    assert {:ok, a_first} = JobClaims.read(a, "retention", JobClaims.instance_key())
    assert {:ok, b_first} = JobClaims.read(b, "retention", JobClaims.instance_key())

    hash = :crypto.hash(:sha256, "expired-#{System.unique_integer([:positive])}")
    :ok = expired_session!(a, :a, hash)
    :ok = expired_session!(b, :b, hash)

    # A opens: announced on the host topic, as its owner announces it.
    :ok = Cyfr.Bus.broadcast_host(Cyfr.Bus.instances(), InstanceEvent.new(:opened, a))

    Prima.Test.Wait.wait_until(
      fn -> sessions(a, hash) == 0 end,
      5_000,
      "A's cycle run by its opening"
    )

    idle!(scheduler)

    # A ran a cycle of its own; B's claim row and B's session are as they were.
    assert {:ok, a_now} = JobClaims.read(a, "retention", JobClaims.instance_key())
    assert a_now.fence > a_first.fence
    assert {:ok, ^b_first} = JobClaims.read(b, "retention", JobClaims.instance_key())
    assert sessions(b, hash) == 1
  end

  # Every cycle the scheduler started has ended.
  defp idle!(scheduler) do
    Prima.Test.Wait.wait_until(
      fn -> :sys.get_state(scheduler).running == %{} end,
      5_000,
      "the scheduler's cycles to end"
    )
  end

  # B is opened with no private address; each session names its own
  # CYFR's browser address on the proxy listener.
  defp expired_session!(instance, side, hash) do
    Arca.SessionStorage.create_session(
      instance,
      hash,
      %{
        user_id: "user_1",
        address: Instances.origin(side),
        email: "user@example.com",
        provider: "github",
        permissions: "[]",
        expires_at: DateTime.add(DateTime.utc_now(), -60, :second),
        token_prefix: "cyfr_"
      },
      Arca.Test.Actor.issuance("user_1")
    )
  end

  defp sessions(instance, hash) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.aggregate(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash), :count)
    end)
  end
end
