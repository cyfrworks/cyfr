# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ProjectionReconcilerTwoCyfrsTest do
  @moduledoc """
  The reconciler's recovery with two CYFRs open in one BEAM
  (`Cyfr.Test.Instances`, B seeded with A's local ids): each open CYFR
  whose opening acts is recovered under its own instance, and one whose
  opening does not act is passed over. Each change is left pending
  before the reconciler starts, so its startup recovery, not a
  notification, is what reconciles it.
  """

  use ExUnit.Case, async: false

  alias Arca.StorageProjectionRoots
  alias Compendium.ProjectionReconciler
  alias Cyfr.Test.Instances

  @moduletag :capture_log

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    Arca.Cache.init()
    {:ok, name: "proj-#{System.unique_integer([:positive])}"}
  end

  # The suite's person in `instance`'s athanor of the same local id.
  defp actor(instance),
    do: Sanctum.Context.actor(%{Sanctum.TestContext.local() | instance: instance})

  defp unit(name), do: ["entries", "local", "r", name, "1.0.0"]

  # A unit landed by its commit: its row is committed and its generation
  # not yet consumed.
  defp lay!(actor, name) do
    files =
      [
        {["reagent.wasm"], Cyfr.Test.Guests.wasm(:reagent)}
        | Cyfr.Test.Guests.unit_files(:reagent)
      ] ++
        [{["cyfr-manifest.json"], Jason.encode!(%{"version" => "1.0.0", "description" => name})}]

    {:ok, _written} =
      Arca.Overlay.commit_unit(actor, unit(name), {:files, files}, cap: :exempt)

    :ok
  end

  defp standing(actor) do
    {:ok, standing} = StorageProjectionRoots.epoch(actor, "entries")
    standing
  end

  defp caught_up?(actor) do
    %{epoch: epoch, acknowledged_epoch: acknowledged} = standing(actor)
    epoch == acknowledged
  end

  defp stored?(actor, name),
    do: match?({:ok, _row}, Arca.EntryStorage.get_entry(actor, name, "1.0.0", "local", "r"))

  # Started after the changes are laid; its recovery is done once its
  # state is read.
  defp start_and_settle! do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {ProjectionReconciler,
           name: :projection_reconciler_two_cyfrs, enabled: true, interval_ms: :timer.hours(1)},
          restart: :temporary
        )
      )

    :sys.get_state(pid)
  end

  # The change is laid in the CYFR sorted last, so a walk that stopped at
  # the first open CYFR would never reach it.
  test "a change left in one CYFR is recovered under it, and the other CYFR's file is untouched",
       %{name: name} do
    [first, last] = Cyfr.Instances.open_instances()
    assert Enum.sort([first.id, last.id]) == Enum.sort([Instances.a().id, Instances.b().id])

    lay!(actor(last), name)
    refute caught_up?(actor(last))
    first_before = standing(actor(first))

    start_and_settle!()

    assert caught_up?(actor(last))
    assert stored?(actor(last), name)

    assert standing(actor(first)) == first_before
    refute stored?(actor(first), name)
  end

  # A reconciler that recovers nothing and attaches nothing, so the one
  # message sent is what reconciles: a ready change in the CYFR sorted
  # last, under an athanor id the other holds too, so a reconciler that
  # read the first open CYFR rather than the message's would miss it.
  test "a notification of one CYFR's ready change reconciles it, and the other's file is untouched",
       %{name: name} do
    [first, last] = Cyfr.Instances.open_instances()
    lay!(actor(last), name)
    first_before = standing(actor(first))

    pid =
      start_supervised!(
        Supervisor.child_spec(
          {ProjectionReconciler, name: :projection_reconciler_notified, enabled: false},
          restart: :temporary
        )
      )

    send(pid, {:projection_changed, last, actor(last).athanor_id, "entries", true})
    :sys.get_state(pid)

    assert caught_up?(actor(last))
    assert stored?(actor(last), name)
    assert standing(actor(first)) == first_before
    refute stored?(actor(first), name)
  end

  test "a CYFR whose opening does not act is passed over, while the one that acts is recovered",
       %{name: name} do
    a = Instances.a()
    b = Instances.b()
    lay!(actor(a), name)
    lay!(actor(b), name)

    :ok = Cyfr.Test.Lease.keep!(b)
    saved = Arca.ControlPlane.cached_state(b)
    Arca.ControlPlane.record(b, :lost)
    assert Arca.ControlPlane.owner(b) == :none
    assert Arca.ControlPlane.owner(a) == {:ok, a.activation}

    start_and_settle!()

    # B read as it stood once it acts again, so what is read is its file.
    Arca.ControlPlane.restore_cached_state(b, saved)

    assert caught_up?(actor(a))
    assert stored?(actor(a), name)

    refute caught_up?(actor(b))
    refute stored?(actor(b), name)
  end
end
