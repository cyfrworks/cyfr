# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ProjectionReconcilerTest.Adapter do
  @moduledoc false
  # Local's bytes behind a hook the test sets: `hook.(op, path)` runs in
  # the calling process before a read and may do anything a concurrent
  # writer would.
  use Arca.Storage.TestDouble

  @hook {__MODULE__, :hook}

  def hook(fun) when is_function(fun, 2), do: :persistent_term.put(@hook, fun)
  def clear, do: :persistent_term.erase(@hook)

  def get(actor, path) do
    case :persistent_term.get(@hook, nil) do
      nil -> :ok
      hook -> hook.(:get, path)
    end

    Arca.Adapters.Local.get(actor, path)
  end

  def put(actor, path, content) do
    case :persistent_term.get(@hook, nil) do
      nil ->
        Arca.Adapters.Local.put(actor, path, content)

      hook ->
        case hook.(:put, path) do
          {:error, _} = error -> error
          _pass -> Arca.Adapters.Local.put(actor, path, content)
        end
    end
  end
end

defmodule Compendium.ProjectionReconcilerTest do
  @moduledoc """
  The entry registry and Aqua's agent index, a projection handed in
  (`Aqua.Files.Index`), follow the seeded roots:
  a read after a successful write observes it — with no notification
  delivered, no reconciler running, or one that crashed — or answers
  `{:error, :projection_unavailable}`, never a stale row. A replacement
  the tree moved under is retried, three conflicts at most, and leaves
  the old rows standing. The process is only ever a hastener: its
  notification, its startup recovery and its tick each converge on their
  own.
  """

  use ExUnit.Case, async: false

  alias Arca.{StorageProjectionChanges, StorageProjectionRoots}
  alias Aqua.Files.Index, as: AgentIndex
  alias Compendium.{ProjectionReconciler, Registry}
  alias Compendium.ProjectionReconcilerTest.Adapter

  @moduletag :capture_log

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "projection_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Adapter)

    on_exit(fn ->
      Adapter.clear()

      File.rm_rf!(base)
    end)

    ctx = Sanctum.TestContext.local()
    name = "proj-#{System.unique_integer([:positive])}"
    {:ok, ctx: ctx, actor: Sanctum.Context.actor(ctx), name: name}
  end

  defp unit(name), do: ["entries", "local", "r", name, "1.0.0"]

  defp manifest(description),
    do: Jason.encode!(%{"version" => "1.0.0", "description" => description})

  # The reagent's files, its binary and WIT folder, with its manifest.
  defp files(description),
    do:
      [
        {["reagent.wasm"], Cyfr.Test.Guests.wasm(:reagent)}
        | Cyfr.Test.Guests.unit_files(:reagent)
      ] ++
        [{["cyfr-manifest.json"], manifest(description)}]

  # A unit landed the one way a unit lands, by its commit; its row is
  # committed and its generation not yet consumed.
  defp lay!(actor, name, description) do
    {:ok, _written} =
      Arca.Overlay.commit_unit(actor, unit(name), {:files, files(description)}, cap: :exempt)

    :ok
  end

  defp stored(actor, name) do
    case Arca.EntryStorage.get_entry(actor, name, "1.0.0", "local", "r") do
      {:ok, row} -> row.description
      {:error, :not_found} -> nil
    end
  end

  defp standing(actor, root) do
    {:ok, standing} = StorageProjectionRoots.epoch(actor, root)
    standing
  end

  defp caught_up?(actor, root \\ "entries") do
    %{epoch: epoch, acknowledged_epoch: acknowledged} = standing(actor, root)
    epoch == acknowledged
  end

  # Bounded: a condition checked every 20 ms for at most two seconds.
  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      # sleep-ok: poll interval of eventually's bounded wait (100 tries, two seconds)
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  describe "a read after a write" do
    test "observes the write with no reconciler and no notification", %{
      ctx: ctx,
      actor: actor,
      name: name
    } do
      lay!(actor, name, "first")
      refute caught_up?(actor)

      assert {:ok, %{description: "first", source: "filesystem"}} =
               Registry.get(ctx, name, "1.0.0", "local", "r")

      assert caught_up?(actor)

      :ok = Arca.put(actor, unit(name) ++ ["cyfr-manifest.json"], manifest("second"))
      assert {:ok, %{description: "second"}} = Registry.get(ctx, name, "1.0.0", "local", "r")

      assert {:ok, %{entries: [%{description: "second"}]}} =
               Registry.search(ctx, %{query: name})
    end

    test "of a deleted unit observes the row gone", %{ctx: ctx, actor: actor, name: name} do
      lay!(actor, name, "doomed")
      assert {:ok, _} = Registry.get(ctx, name, "1.0.0", "local", "r")

      :ok = Arca.delete_tree(actor, unit(name))
      assert {:error, :not_found} = Registry.get(ctx, name, "1.0.0", "local", "r")
      assert stored(actor, name) == nil
    end

    test "of a manifest that no longer validates keeps the row that stood", %{
      ctx: ctx,
      actor: actor,
      name: name
    } do
      lay!(actor, name, "valid")
      assert {:ok, %{description: "valid"}} = Registry.get(ctx, name, "1.0.0", "local", "r")

      # Its identity now disagrees with its directory: no row derives.
      broken = Jason.encode!(%{"version" => "9.9.9"})
      :ok = Arca.put(actor, unit(name) ++ ["cyfr-manifest.json"], broken)

      assert {:ok, %{description: "valid"}} = Registry.get(ctx, name, "1.0.0", "local", "r")
      assert caught_up?(actor)
    end

    test "of the agent tree observes the crew member in the index", %{ctx: ctx, actor: actor} do
      # The soul and a crew member are file units: each lands by its commit.
      for {unit, body} <- [
            {["aqua", "aqua.md"], "---\ntitle: Soul\n---\n\nsoul\n"},
            {["aqua", "crew", "scout.md"], "---\ntitle: Scout\n---\n"}
          ] do
        {:ok, _} = Arca.Overlay.commit_unit(actor, unit, {:files, [{[], body}]}, cap: :exempt)
      end

      assert {:ok, rows} = AgentIndex.list(ctx)
      assert "scout" in Enum.map(rows, & &1.name)
      assert caught_up?(actor, "aqua")

      :ok = Arca.delete(actor, ["aqua", "crew", "scout.md"])
      assert {:ok, rows} = AgentIndex.list(ctx)
      refute "scout" in Enum.map(rows, & &1.name)
    end
  end

  describe "a pending change" do
    # A publication whose writer died between its commit and its release:
    # committed and read already, its generation not ready, its draft held
    # — and aged past the draft's lifetime, so a repair may take it.
    defp interrupted!(actor, name) do
      {root, key} = Arca.Storage.UnitLocator.unit_key(unit(name))
      handler = {__MODULE__, make_ref()}
      on_exit(fn -> :telemetry.detach(handler) end)
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler,
          StorageProjectionChanges.event(),
          fn _event, _measurements, metadata, _config ->
            if metadata.athanor_id == actor.athanor_id and metadata.root == root and
                 not metadata.ready and self() != test_pid and
                 match?(
                   {:ok, %{draft_writer_token: token}} when is_binary(token),
                   Arca.StorageUnits.current(actor, root, key)
                 ) do
              :telemetry.detach(handler)
              # Outright: an exit raised in a telemetry handler is caught.
              Process.exit(self(), :kill)
            end
          end,
          nil
        )

      files = files("promoted")

      {pid, ref} =
        spawn_monitor(fn ->
          Arca.Overlay.commit_unit(actor, unit(name), {:files, files}, cap: :exempt)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 30_000
      # The dead writer's node-local lock outlives it by a moment, and a
      # repair that finds it held takes nothing.
      Arca.Test.LockWait.await_unit_lock_free!(actor, unit(name))

      long_ago =
        DateTime.add(DateTime.utc_now(), -2 * Arca.StorageUnits.draft_ttl_ms(), :millisecond)

      Arca.Repo.update_all(Arca.Schemas.StorageUnit, set: [updated_at: long_ago])
    end

    # The pending change outlives the shipped settle: its writer is gone.
    defp backdate_changes! do
      long_ago =
        DateTime.add(DateTime.utc_now(), -2 * Arca.StorageUnits.draft_ttl_ms(), :millisecond)

      Arca.Repo.update_all(Arca.Schemas.StorageProjectionChange, set: [updated_at: long_ago])
    end

    test "younger than the settle answers unavailable, never the row before it", %{
      ctx: ctx,
      actor: actor,
      name: name
    } do
      interrupted!(actor, name)

      assert {:error, :projection_unavailable} = Registry.get(ctx, name, "1.0.0", "local", "r")
      assert {:error, :projection_unavailable} = Registry.search(ctx, %{})

      # The entry reads above the registry pass the refusal on as
      # itself.
      reference = "r:local.#{name}:1.0.0"

      assert {:error, :projection_unavailable} =
               Compendium.Entry.resolve_entry(ctx, reference)

      assert {:error, :projection_unavailable} = Compendium.inspect_entry(ctx, reference)
      refute caught_up?(actor)

      # The agent index is another root's projection, and stands.
      assert {:ok, _} = AgentIndex.list(ctx)
    end

    test "older than the settle is given one repair, and then observed", %{
      ctx: ctx,
      actor: actor,
      name: name
    } do
      interrupted!(actor, name)
      backdate_changes!()

      assert :ok = ProjectionReconciler.await(ctx, "entries")
      assert caught_up?(actor)
      assert {:ok, %{description: "promoted"}} = Registry.get(ctx, name, "1.0.0", "local", "r")
    end
  end

  describe "generation conflicts" do
    test "three answer projection_unavailable and leave the old rows and the change pending", %{
      ctx: ctx,
      actor: actor,
      name: name
    } do
      lay!(actor, name, "old")
      assert {:ok, %{description: "old"}} = Registry.get(ctx, name, "1.0.0", "local", "r")
      :ok = Arca.put(actor, unit(name) ++ ["cyfr-manifest.json"], manifest("new"))

      # Every derivation reads the manifest — under the committed revision's
      # prefix, where the unit's objects are — and each read lands a change
      # elsewhere under the root: every replacement meets an epoch it did
      # not snapshot.
      test = self()
      staging = Arca.Storage.UnitLocator.staging_prefix(unit(name))

      Adapter.hook(fn op, path ->
        if op == :get and List.starts_with?(path, staging) and
             List.last(path) == "cyfr-manifest.json" do
          send(test, :derived)
          key = "local/r/bystander/#{System.unique_integer([:positive])}"
          {:ok, pending} = StorageProjectionChanges.begin_edit(actor, "entries", key)
          {:ok, _} = StorageProjectionChanges.finish_edit(actor, "entries", key, pending)
        end

        :pass
      end)

      assert {:error, :projection_unavailable} = Registry.get(ctx, name, "1.0.0", "local", "r")
      assert_received :derived
      assert_received :derived
      assert_received :derived
      refute_received :derived

      assert stored(actor, name) == "old"
      refute caught_up?(actor)

      Adapter.clear()
      assert {:ok, %{description: "new"}} = Registry.get(ctx, name, "1.0.0", "local", "r")
      assert caught_up?(actor)
    end
  end

  describe "the process" do
    # Never restarted: a case about a reconciler that is gone keeps it gone.
    defp start!(opts) do
      name = :projection_reconciler_under_test
      opts = Keyword.merge([name: name, enabled: true], opts)

      pid =
        start_supervised!(
          Supervisor.child_spec({ProjectionReconciler, opts}, restart: :temporary)
        )

      {name, pid}
    end

    # Its mailbox drained and its recovery done, so nothing is left running
    # when the test's connection goes.
    defp settle(pid), do: :sys.get_state(pid)

    # The node's handlers that send to the reconciler registered as `name`.
    defp handlers(name) do
      for %{config: %{name: ^name}, function: function} = handler <-
            :telemetry.list_handlers([]),
          function == (&ProjectionReconciler.handle_event/4),
          do: handler
    end

    # The notification lost: the reconciler's handlers go, as a node that
    # never delivered them would leave it.
    defp lose_notifications!(name) do
      for %{id: id} <- handlers(name), do: :ok = :telemetry.detach(id)
      assert handlers(name) == []
    end

    test "attaches exactly the catalog's :projection roster, and detaches when it stops" do
      {name, pid} = start!(interval_ms: :timer.hours(1))
      settle(pid)

      attached = for %{event_name: event} <- handlers(name), do: event
      assert Enum.sort(attached) == Cyfr.Telemetry.Catalog.consumed_by(:projection)

      :ok = stop_supervised!(name)

      assert handlers(name) == []
    end

    test "not enabled, it starts, attaches nothing and ticks nothing", %{actor: actor, name: name} do
      {process, pid} = start!(enabled: false, interval_ms: 10)
      lay!(actor, name, "unwatched")
      # sleep-ok: ten 10 ms ticks pass in which a reconciler not enabled must not catch up
      Process.sleep(100)

      refute caught_up?(actor)
      assert Process.alive?(pid)

      assert handlers(process) == []
    end

    test "a notification reconciles the athanor it names", %{actor: actor, name: name} do
      {_process, pid} = start!(interval_ms: :timer.hours(1))
      settle(pid)

      lay!(actor, name, "notified")
      assert eventually(fn -> caught_up?(actor) end)
      settle(pid)
      assert stored(actor, name) == "notified"
    end

    test "a process of a projection handed in follows its own root alone", %{
      actor: actor,
      name: name
    } do
      {_process, pid} = start!(projections: [AgentIndex], interval_ms: :timer.hours(1))
      settle(pid)

      for {unit, body} <- [
            {["aqua", "aqua.md"], "---\ntitle: Soul\n---\n\nsoul\n"},
            {["aqua", "crew", "scout.md"], "---\ntitle: Scout\n---\n"}
          ] do
        {:ok, _} = Arca.Overlay.commit_unit(actor, unit, {:files, [{[], body}]}, cap: :exempt)
      end

      lay!(actor, name, "not this process's")

      assert eventually(fn -> caught_up?(actor, "aqua") end)
      assert {:ok, rows} = Arca.AgentStorage.list(actor)
      assert "scout" in Enum.map(rows, & &1.name)
      settle(pid)
      refute caught_up?(actor)
    end

    test "a lost notification is recovered by the tick", %{actor: actor, name: name} do
      {process, pid} = start!(interval_ms: 25)
      settle(pid)
      lose_notifications!(process)

      lay!(actor, name, "recovered")
      assert eventually(fn -> caught_up?(actor) end)
      settle(pid)
      assert stored(actor, name) == "recovered"
    end

    test "one that starts recovers what was left pending, before any read", %{
      actor: actor,
      name: name
    } do
      lay!(actor, name, "left")
      refute caught_up?(actor)

      {_process, pid} = start!(interval_ms: :timer.hours(1))
      settle(pid)

      assert caught_up?(actor)
      assert stored(actor, name) == "left"
    end

    test "one that crashed costs the next read a reconciliation, nothing more", %{
      ctx: ctx,
      actor: actor,
      name: name
    } do
      {process, pid} = start!(interval_ms: :timer.hours(1))
      settle(pid)
      lose_notifications!(process)
      Process.exit(pid, :kill)
      refute Process.alive?(pid)

      lay!(actor, name, "after the crash")

      assert {:ok, %{description: "after the crash"}} =
               Registry.get(ctx, name, "1.0.0", "local", "r")

      assert caught_up?(actor)
    end
  end
end
