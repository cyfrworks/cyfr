# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RetentionStagedRevisionsTest do
  @moduledoc """
  The staged-revisions kind: on the roster, a day's grace by default,
  per athanor on the retention tick, and nothing at all on a boot that
  does not own the control plane.
  """

  use ExUnit.Case, async: false

  alias Arca.Storage.UnitLocator
  alias Arca.ControlPlane
  alias Arca.Retention.StagedRevisions

  @sentinel "cyfr-manifest.json"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    instance = Arca.Test.SuiteBoot.instance()
    # The opening's cached standing as it is now, put back when the test ends.
    :ok = Cyfr.Test.Lease.keep!(instance)

    base = Path.join(System.tmp_dir!(), "retention_staged_#{System.unique_integer([:positive])}")
    prev_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, Path.join(base, "data")})

    on_exit(fn ->
      if prev_storage,
        do: Application.put_env(:arca, :test_storage, prev_storage),
        else: Application.delete_env(:arca, :test_storage)

      File.rm_rf!(base)
    end)

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create(instance, %{
        name: "Staging",
        slug: "staging-#{System.unique_integer([:positive])}",
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        created_by: "test"
      })

    ctx =
      Sanctum.Context.internal(instance,
        user_id: "system",
        athanor_id: athanor.id,
        scope: :athanor,
        permissions: [:storage_read, :storage_write],
        via: :system
      )

    name = "kind-#{System.unique_integer([:positive])}"

    {:ok,
     instance: instance,
     ctx: ctx,
     actor: Sanctum.Context.actor(ctx),
     unit: Compendium.EntryPath.version_dir("r", "local", name, "1.0.0")}
  end

  # A whole revision no row names, begun `days` ago by its name's own time,
  # laid in the internal-write scope as a writer that died leaves it.
  defp lay_orphan(ctx, unit, days) do
    begun = System.system_time(:millisecond) - days * 86_400_000
    revision = "rev_" <> Prima.UUID7.generate_at(begun)

    Arca.Overlay.with_internal_writes(fn ->
      for {rel, bytes} <- [{[@sentinel], "{}"}, {["a.txt"], "a"}] do
        :ok =
          Arca.put(
            Sanctum.Context.actor(ctx),
            UnitLocator.staged_object(unit, revision, rel),
            bytes
          )
      end
    end)

    revision
  end

  defp staged(ctx, unit) do
    {:ok, leaves} =
      Arca.list_recursive(Sanctum.Context.actor(ctx), UnitLocator.staging_prefix(unit))

    leaves |> Enum.map(&Enum.at(&1, length(unit) + 1)) |> Enum.uniq()
  end

  test "is on the roster, in days, a day by default" do
    assert StagedRevisions in Arca.Retention.kinds()
    assert StagedRevisions.key() == "staging_days"
    assert StagedRevisions.unit() == :days
    assert StagedRevisions.default() == 1
    assert StagedRevisions.limit() > 0

    previous = Application.fetch_env(:arca, Arca.Retention)
    Application.put_env(:arca, Arca.Retention, staging_days: 3, staging_sweep_limit: 7)

    on_exit(fn ->
      case previous do
        {:ok, config} -> Application.put_env(:arca, Arca.Retention, config)
        :error -> Application.delete_env(:arca, Arca.Retention)
      end
    end)

    assert StagedRevisions.default() == 3
    assert StagedRevisions.limit() == 7
  end

  test "collects what is older than the athanor's days, and counts on a dry run", %{
    ctx: ctx,
    actor: actor,
    unit: unit
  } do
    old = lay_orphan(ctx, unit, 3)
    young = lay_orphan(ctx, unit, 0)

    assert {:ok, 0} = Arca.Retention.cleanup(actor, "staging_days", value: 5)
    assert {:ok, 1} = Arca.Retention.cleanup(actor, "staging_days", dry_run: true)
    assert Enum.sort(staged(ctx, unit)) == Enum.sort([old, young])

    assert {:ok, 1} = Arca.Retention.cleanup(actor, "staging_days")
    assert staged(ctx, unit) == [young]
  end

  test "reports each sweep as telemetry", %{ctx: ctx, actor: actor, unit: unit} do
    lay_orphan(ctx, unit, 3)
    test_pid = self()
    handler = "staged-revisions-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:cyfr, :storage_gc, :sweep],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:swept, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, 1} = Arca.Retention.cleanup(actor, "staging_days")
    athanor_id = ctx.athanor_id

    assert_received {:swept, %{collected: 1, examined: 1, errors: 0},
                     %{athanor_id: ^athanor_id, dry_run: false}}
  end

  test "refuses on a boot that does not own the control plane", %{
    instance: instance,
    ctx: ctx,
    actor: actor,
    unit: unit
  } do
    old = lay_orphan(ctx, unit, 3)

    ControlPlane.record(instance, :lost)
    assert {:error, :control_plane_lost} = Arca.Retention.cleanup(actor, "staging_days")
    assert {:error, :control_plane_lost} = StagedRevisions.prune(actor, 1, true)
    assert staged(ctx, unit) == [old]
  end

  test "the retention tick sweeps nothing without ownership, and sweeps once it is regained", %{
    instance: instance,
    ctx: ctx,
    unit: unit
  } do
    old = lay_orphan(ctx, unit, 3)
    Prima.Test.Env.put_app_env(:cyfr, :retention_scheduler_enabled, true)

    ControlPlane.record(instance, :lost)
    tick!()
    # Without the slot the tick does nothing at all: it does not even ask
    # for the cycle's claim.
    assert {:error, :not_found} =
             Arca.JobClaims.read(instance, "retention", Arca.JobClaims.instance_key())

    assert staged(ctx, unit) == [old]

    ControlPlane.record(instance, :unclaimed)
    tick!()
    assert staged(ctx, unit) == []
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
end
