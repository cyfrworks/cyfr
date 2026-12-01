# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.CellTest do
  @moduledoc """
  This server's claim on its database: the claimant of its `cell_leases`
  slot, and the refusal of a second server beside a live one.

  The claimant writes the process-wide standing record, so this file runs
  alone and puts back what it found. Every case that touches a row names a
  node slot of its own: `cell_leases` is cell-global, and a case asserting
  an absolute over it would be testing the suite's ordering rather than
  its own run.
  """

  # Starts the claimant against the sandbox and flips the process-wide
  # standing record, so it owns both for its run.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ControlPlane
  alias Arca.Schemas.CellLease
  alias Cyfr.Cell

  @standing_key {Arca.ControlPlane, :standing}
  @generation_key {Arca.ControlPlane, :generation}
  @slot_key {Arca.ControlPlane, :slot}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Process.flag(:trap_exit, true)

    saved = for key <- keys(), do: {key, :persistent_term.get(key, :absent)}
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    # Saving and restoring leaves this file clean behind it, which is not
    # the same as starting clean: these three are `:persistent_term`, so any
    # other file that recorded a standing or a generation and did not put it
    # back is state this case inherits. "Holds no generation" then reads a
    # neighbour's instead of nothing, and the case passes or fails on the
    # suite's order. Each case starts from erased, and the restore still
    # hands back whatever the run had before the file.
    for key <- keys(), do: :persistent_term.erase(key)

    on_exit(fn ->
      for {key, value} <- saved, do: restore(key, value)
      Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    {:ok, node: "node-#{System.unique_integer([:positive])}"}
  end

  defp keys, do: [@standing_key, @generation_key, @slot_key]

  defp restore(key, :absent), do: :persistent_term.erase(key)
  defp restore(key, value), do: :persistent_term.put(key, value)

  defp me, do: Prima.Boot.id()

  # One renew tick, sent and then waited on: the claimant's own timer is
  # set beyond every case in this file, so a tick happens when a case
  # makes one and at no other moment.
  defp tick(pid) do
    send(pid, :renew)
    _ = :sys.get_state(pid)
    :ok
  end

  # Under the test's supervisor, so a failing case still stops it before
  # the sandbox and the standing records go; temporary, so a claimant that
  # exits is never restarted in its place.
  defp start_cell!(opts),
    do: start_supervised!(Supervisor.child_spec({Cell, opts}, restart: :temporary))

  defp claim_enabled(enabled) do
    previous = Application.get_env(:arca, :control_plane_claim_enabled)
    Application.put_env(:arca, :control_plane_claim_enabled, enabled)
    on_exit(fn -> Application.put_env(:arca, :control_plane_claim_enabled, previous) end)
  end

  # A live row of another server under `node`-peer, written as its take
  # would write it; a take here would record its standing in this process.
  defp live_peer!(node) do
    now = Arca.ServerMetaStorage.now!()
    owner = "boot-peer"

    {1, _} =
      Arca.Repo.insert_all(CellLease, [
        %{
          node: node <> "-peer",
          owner: owner,
          generation: 1,
          fence: 1,
          lease_until: DateTime.add(now, 60_000, :millisecond),
          taken_at: now,
          release: Prima.Version.current(),
          inserted_at: now,
          updated_at: now
        }
      ])

    owner
  end

  defp expire(node) do
    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

    {1, _} =
      Arca.Repo.update_all(from(l in CellLease, where: l.node == ^node),
        set: [lease_until: past]
      )

    :ok
  end

  # ---------------------------------------------------------------------------
  # The claimant
  # ---------------------------------------------------------------------------

  describe "the claimant" do
    test "a member takes its slot at start and gives it back at stop", %{node: node} do
      claim_enabled(true)

      start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)

      assert ControlPlane.held?()
      assert {:ok, generation} = ControlPlane.generation()
      assert {:ok, %{node: ^node, owner: owner}} = ControlPlane.held()
      assert owner == me()

      :ok = stop_supervised(Cell)
      refute ControlPlane.held?()
      assert ControlPlane.generation() == {:error, :unavailable}
      assert ControlPlane.held() == :none

      # The row is left with its lease run out, so a successor takes it at
      # once — one generation up, because a take past the lease is a
      # takeover whoever made it.
      assert {:ok, next} = ControlPlane.take(node, "boot-next", 60_000)
      assert next.generation == generation + 1
    end

    test "a member believes it holds for less than its row lives", %{node: node} do
      claim_enabled(true)

      start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)

      {:held, deadline} = :persistent_term.get(@standing_key)
      believes_ms = deadline - System.monotonic_time(:millisecond)

      {:ok, row} = ControlPlane.slot(node)
      row_ms = DateTime.diff(row.lease_until, Arca.ServerMetaStorage.now!(), :millisecond)

      assert believes_ms < row_ms
      :ok = stop_supervised(Cell)
    end

    test "a renew tick after a lapse wins the slot back", %{node: node} do
      claim_enabled(true)

      # The tick is driven here rather than waited for: the member's own
      # timer is set beyond every case in this file, so a tick happens
      # when a case makes one and at no other moment.
      pid =
        start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)

      assert ControlPlane.held?()

      # The member's countdown ran out — a database it could not reach for
      # longer than a lease — while nobody took its row.
      ControlPlane.record(:lost)
      ControlPlane.forget_generation()
      expire(node)
      refute ControlPlane.held?()

      tick(pid)
      assert ControlPlane.held?()
      assert {:ok, %{generation: 1, fence: 2}} = ControlPlane.held()

      :ok = stop_supervised(Cell)
    end

    test "a member taken over by a successor admits nothing and does not take a live slot back",
         %{node: node} do
      claim_enabled(true)

      pid =
        start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)

      assert {:ok, mine} = ControlPlane.held()

      # The interleaving is made: the row goes past its lease and a
      # successor takes it while this member still believes it holds.
      expire(node)
      assert {:ok, successor} = ControlPlane.take(node, "boot-successor", 60_000)
      assert successor.generation == mine.generation + 1

      # The take above wrote this VM's one standing record, which is the
      # test standing in for a second member; put back what the
      # taken-over member still believed.
      ControlPlane.record_slot(mine)
      ControlPlane.record_generation(mine.generation)
      ControlPlane.record({:held, 60_000})

      tick(pid)
      refute ControlPlane.held?()
      assert ControlPlane.generation() == {:error, :unavailable}

      # And it does not take the successor's live slot back on the tick
      # after.
      tick(pid)
      refute ControlPlane.held?()
      assert {:ok, %{owner: "boot-successor"}} = ControlPlane.slot(node)

      :ok = stop_supervised(Cell)
    end

    test "a successor's take is refused while the predecessor's lease stands", %{node: node} do
      claim_enabled(true)
      assert {:ok, _} = ControlPlane.take(node, "boot-live", 60_000)

      assert {:error, {%RuntimeError{message: message}, _stack}} =
               Cell.start_link(name: nil, node_name: node, lease_ms: 500, renew_ms: 60_000)

      assert message =~ "another control plane (boot-live on #{node})"
    end

    test "a slot whose holder stopped without releasing is waited out and taken", %{node: node} do
      claim_enabled(true)
      assert {:ok, _} = ControlPlane.take(node, "boot-killed", 300)

      started = System.monotonic_time(:millisecond)
      start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)
      waited = System.monotonic_time(:millisecond) - started

      assert waited >= 250
      assert ControlPlane.held?()
      assert {:ok, %{owner: owner}} = ControlPlane.held()
      assert owner == me()

      :ok = stop_supervised(Cell)
    end

    test "a member that finds a live peer refuses to boot, whatever its release", %{node: node} do
      claim_enabled(true)
      peer = node <> "-peer"

      # A peer holding a lease longer than this member's own is a live
      # server, not a predecessor to wait out: refused at once.
      assert {:ok, _} = ControlPlane.take(peer, "boot-peer", 60_000)

      assert {:error, {%RuntimeError{message: message}, _stack}} =
               Cell.start_link(name: nil, node_name: node, lease_ms: 500, renew_ms: 60_000)

      assert message =~ "another control plane (boot-peer on #{peer})"
      assert message =~ "Stop the other one."

      # The refused take wrote nothing, so it left the database as it
      # found it.
      assert ControlPlane.slot(node) == {:error, :not_found}
    end

    test "a member connected to another Erlang node refuses to start, before any take", %{
      node: node
    } do
      claim_enabled(true)

      assert {:error, {%RuntimeError{message: message}, _stack}} =
               Cell.start_link(
                 name: nil,
                 node_name: node,
                 lease_ms: 60_000,
                 renew_ms: 60_000,
                 nodes: fn -> [:"cyfr@other-host"] end
               )

      assert message =~ "connected to other Erlang nodes (1 in total)"
      assert message =~ "never distributed"
      assert ControlPlane.slot(node) == {:error, :not_found}
    end

    test "a member whose lease ran out while another server took the database stays fenced " <>
           "on its renew tick and on a reclaim",
         %{node: node} do
      claim_enabled(true)
      pid = start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)
      assert {:ok, mine} = ControlPlane.held()

      # The member's countdown ran out, its row lapsed, and another server
      # took the database meanwhile.
      ControlPlane.record(:lost)
      expire(node)
      peer = live_peer!(node)

      # The renew is a revival, refused while the other server lives, and
      # the loss is recorded: no slot and no generation an assignment could
      # be signed under.
      tick(pid)
      refute ControlPlane.held?()
      assert ControlPlane.held() == :none
      assert ControlPlane.generation() == {:error, :unavailable}
      assert Opus.Keys.generation() == {:error, :unavailable}
      assert {:ok, %{owner: owner, fence: fence}} = ControlPlane.slot(node)
      assert {owner, fence} == {mine.owner, mine.fence}

      # The next tick finds nothing held and asks through a take, refused
      # while the other server lives.
      tick(pid)
      assert ControlPlane.held() == :none

      # A successor took this member's own row over and lapsed while the
      # member still believed it held: the renew answers :taken and the
      # reclaim's take is refused too.
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      Arca.Repo.update_all(from(l in CellLease, where: l.node == ^node),
        set: [owner: "boot-successor", fence: fence + 1, lease_until: past]
      )

      ControlPlane.record_slot(mine)
      ControlPlane.record_generation(mine.generation)
      ControlPlane.record({:held, 60_000})

      tick(pid)
      refute ControlPlane.held?()
      assert ControlPlane.held() == :none
      assert {:ok, %{owner: "boot-successor"}} = ControlPlane.slot(node)
      assert {:ok, %{owner: ^peer}} = ControlPlane.slot(node <> "-peer")

      :ok = stop_supervised(Cell)
    end

    @tag :capture_log
    test "a peer whose name changed under it is waited out, not refused", %{node: node} do
      claim_enabled(true)
      peer = node <> "-peer"

      # The predecessor came back on a new address, so its old slot is a
      # row nobody renews: waited out once, within a lease of our own.
      assert {:ok, _} = ControlPlane.take(peer, "boot-gone", 300)

      started = System.monotonic_time(:millisecond)
      start_cell!(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)
      waited = System.monotonic_time(:millisecond) - started

      assert waited >= 250
      assert ControlPlane.held?()

      :ok = stop_supervised(Cell)
    end

    @tag :capture_log
    test "a member that cannot read its slot refuses to start and holds no generation", %{
      node: node
    } do
      claim_enabled(true)
      Arca.Repo.query!("DROP TABLE cell_leases")

      assert {:error, {%RuntimeError{message: message}, _stack}} =
               Cell.start_link(name: nil, node_name: node, lease_ms: 60_000, renew_ms: 60_000)

      assert message =~ "could not be read or written"
      refute ControlPlane.held?()
      assert ControlPlane.generation() == {:error, :unavailable}
    end
  end
end
