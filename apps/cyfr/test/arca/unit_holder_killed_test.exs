# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.UnitHolderKilledTest.Park do
  @moduledoc false
  # Parks the armed holder once: at its delete of a tree — a removal's
  # delete of the retired revision's prefix — or at its first put — a
  # publication staging its revision.
  use Arca.Storage.TestDouble

  @gate {__MODULE__, :gate}
  def arm(parent, operation), do: :persistent_term.put(@gate, {parent, self(), operation})
  def clear, do: :persistent_term.erase(@gate)

  def delete_tree(actor, path) do
    park(:delete_tree)
    Arca.Adapters.Local.delete_tree(actor, path)
  end

  def put(actor, path, content) do
    park(:put)
    Arca.Adapters.Local.put(actor, path, content)
  end

  defp park(operation) do
    case :persistent_term.get(@gate, nil) do
      {parent, holder, ^operation} when holder == self() ->
        clear()
        send(parent, {:parked, holder, operation})

        receive do
          :continue -> :ok
        end

      _ ->
        :ok
    end
  end
end

defmodule Arca.UnitHolderKilledTest do
  @moduledoc """
  A holder killed with an untrappable exit while it holds a unit served
  from its revision prefixes, and one whose section raises. A
  publication holder is parked while it stages, or after its commit and
  before its release, where the lease is held and the revision already
  published; the removal holder at its delete of the retired revision's
  prefix. While it lives the next taker is told the write is running.
  The node lock releases with the process, and the dead holder's draft —
  this server's own activation's — is taken at once: the next write
  lands, repair releases the dead draft and a removal finishes, well
  inside the draft's lifetime. A raise gives the draft back on its way
  out.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.UnitHolderKilledTest.Park
  alias Arca.Schemas.StorageUnit
  alias Arca.Storage.UnitLocator
  alias Arca.StorageUnits

  @unit ["entries", "local", "r", "killed-fence", "1.0.0"]
  @wasm @unit ++ ["reagent.wasm"]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base =
      Path.join(System.tmp_dir!(), "unit_holder_killed_#{System.unique_integer([:positive])}")

    previous =
      for key <- [:test_storage, :seed_path, :test_storage_adapter],
          do: {key, Application.fetch_env(:arca, key)}

    on_exit(fn ->
      Park.clear()

      for {key, value} <- previous do
        case value do
          {:ok, present} -> Application.put_env(:arca, key, present)
          :error -> Application.delete_env(:arca, key)
        end
      end

      File.rm_rf!(base)
    end)

    File.mkdir_p!(Path.join(base, "seed"))
    Application.put_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Application.put_env(:arca, :seed_path, Path.join(base, "seed"))
    Application.put_env(:arca, :test_storage_adapter, Park)
    {:ok, actor: Sanctum.Context.actor(Sanctum.TestContext.local())}
  end

  test "a publication holder killed while it stages gives its unit to the next write at once",
       %{actor: actor} do
    {holder, monitor} = park_holder(:put, fn -> commit(actor) end)
    assert %StorageUnit{state: "draft", draft_writer_token: "wrt_" <> _} = row(actor)

    # Running: the next write is told so, and takes nothing.
    assert {:error, :unit_busy} = commit(actor, "V2")

    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}, 10_000

    # Dead: its draft is taken at once, nowhere near the draft's lifetime.
    assert {:ok, _written} = after_lock_down(fn -> commit(actor, "V2") end)
    assert {:ok, "V2"} = Arca.get(actor, @wasm)
    assert %StorageUnit{state: "committed", draft_writer_token: nil} = row(actor)
  end

  test "a publication whose source raises gives its draft back on the way out", %{actor: actor} do
    assert {:ok, _} = commit(actor)

    assert_raise RuntimeError, "the source broke", fn ->
      commit(actor, fn -> raise "the source broke" end)
    end

    # Given back before the raise left the section: no draft is held, and
    # the committed revision stands.
    assert %StorageUnit{state: "committed", draft_writer_token: nil} = row(actor)
    assert {:ok, "V1"} = Arca.get(actor, @wasm)
    assert {:ok, _} = commit(actor, "V2")
    assert {:ok, "V2"} = Arca.get(actor, @wasm)
  end

  test "a publication whose source throws or exits gives its draft back on the way out", %{
    actor: actor
  } do
    assert {:ok, _} = commit(actor)

    assert :hello == catch_throw(commit(actor, fn -> throw(:hello) end))
    assert %StorageUnit{state: "committed", draft_writer_token: nil} = row(actor)

    assert :goodbye == catch_exit(commit(actor, fn -> exit(:goodbye) end))
    assert %StorageUnit{state: "committed", draft_writer_token: nil} = row(actor)
    assert {:ok, "V1"} = Arca.get(actor, @wasm)
  end

  test "a write nested inside a write of the same unit is refused as running, and the outer " <>
         "write lands",
       %{actor: actor} do
    parent = self()

    outer =
      commit(actor, fn ->
        send(parent, {:nested, commit(actor, "nested")})
        {:ok, "outer"}
      end)

    assert_receive {:nested, {:error, :unit_busy}}, 10_000
    assert {:ok, _written} = outer
    assert {:ok, "outer"} = Arca.get(actor, @wasm)

    # A nested create is answered by the row, and another process is still
    # refused while the outer writer runs.
    again =
      commit(actor, fn ->
        created = create(actor)
        other = Task.async(fn -> commit(actor, "other") end) |> Task.await(10_000)
        send(parent, {:inside, created, other})
        {:ok, "again"}
      end)

    assert_receive {:inside, {:error, :exists}, {:error, :unit_busy}}, 10_000
    assert {:ok, _written} = again
    assert {:ok, "again"} = Arca.get(actor, @wasm)
  end

  test "a write whose draft the collector cleared after its commit answers as landed", %{
    actor: actor
  } do
    # A revision before it, which the collector examines and clears.
    assert {:ok, _} = commit(actor, "V0")
    parent = self()
    {holder, monitor} = park_after_commit(actor, fn -> send(parent, {:answer, commit(actor)}) end)
    assert %StorageUnit{draft_writer_token: "wrt_" <> _} = row(actor)

    later = DateTime.add(Arca.ServerMetaStorage.now!(), 48, :hour)
    assert {:ok, %{errors: []}} = Arca.StorageGC.sweep(actor, now: later)
    assert %StorageUnit{state: "committed", draft_writer_token: nil} = row(actor)

    send(holder, :continue)
    assert_receive {:answer, {:ok, _written}}, 10_000
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, 10_000
    assert {:ok, "V1"} = Arca.get(actor, @wasm)
  end

  test "a killed publication holder releases its node lock and its committed revision is " <>
         "released by repair at once",
       %{actor: actor} do
    {holder, monitor} = park_after_commit(actor, fn -> commit(actor) end)

    assert %StorageUnit{state: "committed", current_revision: revision, draft_writer_token: token} =
             row(actor)

    assert is_binary(token)
    # Published already: readers resolve the row and read the revision.
    assert {:ok, "V1"} = Arca.get(actor, @wasm)
    assert {:error, :unit_busy} = Arca.Overlay.repair_unit(actor, @unit)

    # An untrappable kill does not execute fenced/3's after block, and the
    # draft stays the dead writer's until a taker frees it.
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}, 10_000

    assert {:ok, :repaired} = after_lock_down(fn -> Arca.Overlay.repair_unit(actor, @unit) end)
    assert {:ok, "V1"} = Arca.get(actor, @wasm)

    assert %StorageUnit{state: "committed", current_revision: ^revision, draft_writer_token: nil} =
             row(actor)

    assert {:ok, :nothing_pending} = Arca.Overlay.repair_unit(actor, @unit)
    assert %{ready: true, source_revision: ^revision} = change(actor)
  end

  test "a killed removal holder releases its node lock and the next removal finishes at once",
       %{actor: actor} do
    assert {:ok, _} = commit(actor)
    {holder, monitor} = park_holder(:delete_tree, fn -> Arca.Overlay.drop_unit(actor, @unit) end)
    assert %StorageUnit{state: "retiring", draft_writer_token: token} = row(actor)
    assert is_binary(token)

    # Readers see no unit from the retirement on, so the drop verb has
    # nothing to drop; a removal at the unit's path is the holder's.
    assert {:error, :not_found} = Arca.Overlay.drop_unit(actor, @unit)
    assert {:error, :unit_busy} = Arca.delete_tree(actor, @unit)

    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}, 10_000

    # The dead removal is taken at once and finished at the unit's path,
    # where a removal clears what a dead one left.
    assert :ok = after_lock_down(fn -> Arca.delete_tree(actor, @unit) end)
    assert %StorageUnit{state: "retired", draft_writer_token: nil} = row(actor)
    assert {:error, :not_found} = Arca.get(actor, @wasm)
    assert {:ok, _} = commit(actor)
    assert {:ok, "V1"} = Arca.get(actor, @wasm)
  end

  # The holder parked by a telemetry handler on its commit's announcement,
  # which runs in the holder's process after the pointer moved and before
  # the draft is released.
  defp park_after_commit(actor, action) do
    parent = self()
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)
    {root, key} = UnitLocator.unit_key(@unit)

    :ok =
      :telemetry.attach(
        handler,
        Arca.StorageProjectionChanges.event(),
        fn _event, _measurements, metadata, _config ->
          if metadata.athanor_id == actor.athanor_id and metadata.root == root and
               not metadata.ready and self() != parent and
               match?({:ok, _committed}, StorageUnits.current(actor, root, key)) do
            :telemetry.detach(handler)
            send(parent, {:parked, self(), :commit})

            receive do
              :continue -> :ok
            end
          end
        end,
        nil
      )

    {holder, monitor} = spawn_monitor(action)
    stop_on_exit(holder)
    assert_receive {:parked, ^holder, :commit}, 10_000
    {holder, monitor}
  end

  defp park_holder(operation, action) do
    parent = self()

    {holder, monitor} =
      spawn_monitor(fn ->
        Park.arm(parent, operation)
        action.()
      end)

    stop_on_exit(holder)
    assert_receive {:parked, ^holder, ^operation}, 10_000
    {holder, monitor}
  end

  defp stop_on_exit(holder) do
    on_exit(fn ->
      cleanup_monitor = Process.monitor(holder)
      Process.exit(holder, :kill)

      receive do
        {:DOWN, ^cleanup_monitor, :process, ^holder, _} -> :ok
      after
        10_000 -> raise "holder did not stop"
      end
    end)
  end

  # Global's own monitor and this test's monitor need not deliver DOWN in
  # the same order. Only a refusal is retried; a completed repair is final.
  defp after_lock_down(action, remaining \\ 100) do
    case action.() do
      {:error, :unit_busy} when remaining > 0 ->
        # sleep-ok: backoff of after_lock_down's bounded retry (100 tries) while global's monitor
        # has not yet heard the DOWN
        Process.sleep(10)
        after_lock_down(action, remaining - 1)

      answer ->
        answer
    end
  end

  defp commit(actor, wasm \\ "V1") do
    Arca.Overlay.commit_unit(
      actor,
      @unit,
      {:files, [{["cyfr-manifest.json"], ~s({"v":1})}, {["reagent.wasm"], wasm}]},
      cap: :exempt
    )
  end

  defp create(actor) do
    Arca.Overlay.commit_unit(
      actor,
      @unit,
      {:files, [{["cyfr-manifest.json"], ~s({"v":1})}, {["reagent.wasm"], "created"}]},
      cap: :exempt,
      if_absent: true
    )
  end

  defp row(actor) do
    {root, key} = UnitLocator.unit_key(@unit)

    Arca.Repo.one(
      from u in StorageUnit,
        where: u.athanor_id == ^actor.athanor_id and u.root == ^root and u.unit_key == ^key
    )
  end

  defp change(actor) do
    {root, key} = UnitLocator.unit_key(@unit)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, root, units: [key])
    Enum.find(token.units, &(&1.unit_key == key))
  end
end
