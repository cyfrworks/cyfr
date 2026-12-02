# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ControlPlaneTest do
  @moduledoc """
  The one `leases` row an opening claims, and the cached standing every
  gate in the product reads.

  The record is the suite's opening's, one for the CYFR, so each case
  saves what it finds and puts it back: the suite's other cases read the
  same row, and a case that leaves its own standing behind would be
  deciding theirs. The row is the case's own: it is written inside the
  case's sandbox, and each case names its own node, the BEAM stamped on
  the row. The opening's takes are the suite's activation's
  (`Arca.ControlPlane.take/4`); another opening's, a successor or a peer,
  are the same transition of the row under another activation, which
  records nothing in this opening (`Arca.ControlPlane.take_row/3`).
  """

  # Writes the suite's opening's standing record and the application's
  # claim switch, so it runs alone and restores both.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ControlPlane
  alias Arca.Schemas.Lease

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    instance = instance()
    cached = ControlPlane.cached_state(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      ControlPlane.restore_cached_state(instance, cached)
      Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    # The BEAM this case's takes stamp on the row.
    {:ok, node: "node-#{System.unique_integer([:positive])}"}
  end

  describe "the hot path" do
    test "held?/1 answers without a query" do
      :ok = ControlPlane.record(instance(), {:held, 60_000})

      assert assert_queries(0, fn -> ControlPlane.held?(instance()) end)

      # And the same when it answers no, whichever way it gets there.
      :ok = ControlPlane.record(instance(), :lost)
      refute assert_queries(0, fn -> ControlPlane.held?(instance()) end)

      # The one branch that reads anything outside the record reads the
      # deployment's switch, which is an application key and not a query.
      claimed_here(true)
      :ok = ControlPlane.record(instance(), :unclaimed)
      refute assert_queries(0, fn -> ControlPlane.held?(instance()) end)
    end

    test "generation/1 answers without a query" do
      :ok = ControlPlane.record_generation(instance(), 7)
      assert assert_queries(0, fn -> ControlPlane.generation(instance()) end) == {:ok, 7}

      :ok = ControlPlane.forget_generation(instance())
      claimed_here(true)

      assert assert_queries(0, fn -> ControlPlane.generation(instance()) end) ==
               {:error, :unavailable}
    end

    test "a slot won is still answered without a query", %{node: node} do
      assert {:ok, _slot} = ControlPlane.take(instance(), node, 60_000)

      assert assert_queries(0, fn -> ControlPlane.held?(instance()) end)
      assert assert_queries(0, fn -> ControlPlane.generation(instance()) end) == {:ok, 1}
      assert {:ok, %{node: ^node}} = assert_queries(0, fn -> ControlPlane.held(instance()) end)
    end
  end

  describe "what a member holds" do
    test "a member that has recorded nothing holds nothing while a claimant runs here" do
      claimed_here(true)
      :ok = ControlPlane.record(instance(), :unclaimed)

      refute ControlPlane.held?(instance())
      assert ControlPlane.generation(instance()) == {:error, :unavailable}
    end

    test "with no claimant there is no slot to take, so every boot holds and none is fenced" do
      claimed_here(false)
      :ok = ControlPlane.record(instance(), :unclaimed)
      :ok = ControlPlane.forget_generation(instance())

      assert ControlPlane.held?(instance())
      assert ControlPlane.generation(instance()) == :none
    end

    test "a lapse is not held, whatever the deployment's switch says" do
      :ok = ControlPlane.record(instance(), :lost)

      claimed_here(false)
      refute ControlPlane.held?(instance())

      claimed_here(true)
      refute ControlPlane.held?(instance())
    end
  end

  describe "the local clock" do
    test "a hold is a duration counted down, and runs out on its own" do
      :ok = ControlPlane.record(instance(), {:held, 60})
      assert ControlPlane.held?(instance())

      # sleep-ok: the 60 ms hold under test runs out on the local clock
      Process.sleep(100)
      refute ControlPlane.held?(instance())

      # Recording again is how a renewal is heard; nothing else moves it.
      :ok = ControlPlane.record(instance(), {:held, 60_000})
      assert ControlPlane.held?(instance())
    end

    test "a hold of no time left is already over" do
      :ok = ControlPlane.record(instance(), {:held, 0})
      refute ControlPlane.held?(instance())
    end

    test "the countdown is monotonic: it is stored as an instant, not a wall time" do
      :ok = ControlPlane.record(instance(), {:held, 60_000})

      assert {:held, deadline} = standing()
      assert is_integer(deadline)

      # Within a lease of now on the monotonic clock, and far from any
      # value a wall clock in milliseconds would produce.
      left = deadline - System.monotonic_time(:millisecond)
      assert left > 59_000 and left <= 60_000
    end
  end

  describe "the generation" do
    test "a recorded generation is the member's, and forgetting it is not the same as none" do
      claimed_here(true)

      :ok = ControlPlane.record_generation(instance(), 3)
      assert ControlPlane.generation(instance()) == {:ok, 3}

      # A successor's take raises it; nothing else does.
      :ok = ControlPlane.record_generation(instance(), 4)
      assert ControlPlane.generation(instance()) == {:ok, 4}

      :ok = ControlPlane.forget_generation(instance())
      assert ControlPlane.generation(instance()) == {:error, :unavailable}

      :ok = ControlPlane.record_generation(instance(), :none)
      assert ControlPlane.generation(instance()) == :none
    end
  end

  describe "taking a slot" do
    test "a slot nobody has held opens at generation 1 and fence 1", %{node: node} do
      before = Arca.ServerMetaStorage.now!()
      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)

      me = me()
      assert %{node: ^node, owner: ^me, generation: 1, fence: 1} = slot
      assert {:ok, row} = ControlPlane.slot(instance())

      # The lease is counted from the DATABASE's clock inside the write,
      # not from anything the caller passed in.
      assert DateTime.compare(row.lease_until, DateTime.add(before, 60_000, :millisecond)) != :lt
      assert DateTime.compare(row.taken_at, before) != :lt
    end

    test "a second member cannot hold a slot while the first's lease stands", %{node: node} do
      assert {:ok, %{fence: 1}} = ControlPlane.take(instance(), node, 60_000)

      assert {:busy, row} = ControlPlane.take_row(node, "boot_b", 60_000)
      assert row.owner == me()
      assert row.generation == 1
      assert row.fence == 1

      # And nothing was written: the refused taker left the row as it
      # found it.
      me = me()
      assert {:ok, %{owner: ^me, generation: 1, fence: 1}} = ControlPlane.slot(instance())
    end

    test "past lease_until the takeover raises the generation and the fence, and the old " <>
           "owner's writes are refused",
         %{node: node} do
      assert {:ok, first} = ControlPlane.take(instance(), node, 60_000)

      # The interleaving is made here rather than waited for: the row is
      # put past its lease on the database's clock, which is the one
      # condition a takeover turns on.
      expire()

      assert {:ok, second} = ControlPlane.take_row(node, "boot_b", 60_000)
      assert second.owner == "boot_b"
      assert second.generation == first.generation + 1
      assert second.fence == first.fence + 1

      # The predecessor's own renew names the fence it last wrote, which
      # the takeover moved: it writes nothing and it holds nothing.
      :ok = ControlPlane.record_slot(instance(), first)
      :ok = ControlPlane.record(instance(), {:held, 60_000})

      assert ControlPlane.renew(instance(), 60_000) == :lost
      refute ControlPlane.held?(instance())
      taken_at = second.generation
      assert {:ok, %{owner: "boot_b", generation: ^taken_at}} = ControlPlane.slot(instance())
    end

    test "the same activation taking its own live row renews it: the fence rises, the " <>
           "generation does not",
         %{node: node} do
      assert {:ok, first} = ControlPlane.take(instance(), node, 60_000)
      assert {:ok, again} = ControlPlane.take(instance(), node, 60_000)

      assert again.generation == first.generation
      assert again.fence == first.fence + 1
      assert ControlPlane.held?(instance())
    end

    test "a slot released is takeable at once, keeping its owner and its generation", %{
      node: node
    } do
      claimed_here(true)
      assert {:ok, first} = ControlPlane.take(instance(), node, 60_000)
      assert ControlPlane.release(instance()) == :ok

      refute ControlPlane.held?(instance())
      assert ControlPlane.generation(instance()) == {:error, :unavailable}
      assert ControlPlane.held(instance()) == :none

      # The row is kept — never deleted — so the successor's generation
      # carries on from its predecessor's instead of starting again at one.
      assert {:ok, row} = ControlPlane.slot(instance())
      assert row.owner == me()
      assert row.generation == first.generation

      assert {:ok, second} = ControlPlane.take_row(node, "boot_b", 60_000)
      assert second.generation == first.generation + 1
    end

    test "another opening's take, from another BEAM, beside a held row is refused and leaves " <>
           "it as it stood",
         %{node: node} do
      peer = node <> "-peer"
      assert {:ok, held} = ControlPlane.take(instance(), node, 60_000)
      assert {:ok, row} = ControlPlane.slot(instance())

      # One opening holds a file: the other's take names the live row and
      # writes nothing.
      me = me()
      assert {:busy, %{node: ^node, owner: ^me}} = ControlPlane.take_row(peer, "boot_p1", 60_000)

      assert ControlPlane.slot(instance()) == {:ok, row}
      assert {row.owner, row.generation, row.fence} == {me, held.generation, held.fence}
      assert Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(held) end) == {:ok, :ok}
    end
  end

  describe "renewing" do
    test "a renew that finds a newer generation flips held?/1 to false before returning", %{
      node: node
    } do
      claimed_here(true)
      assert {:ok, mine} = ControlPlane.take(instance(), node, 60_000)
      assert ControlPlane.held?(instance())

      # A successor takes the row while this opening believes it holds it.
      expire()
      assert {:ok, successor} = ControlPlane.take_row(node, "boot_b", 60_000)
      assert successor.generation > mine.generation

      :ok = ControlPlane.record_slot(instance(), mine)
      :ok = ControlPlane.record(instance(), {:held, 60_000})
      assert ControlPlane.held?(instance())

      # The renew is this member's own call, so "before returning" is
      # exactly this: nothing of this member's runs between the discovery
      # and the answer, and the answer arrives with the standing already
      # down.
      assert ControlPlane.renew(instance(), 60_000) == :lost
      refute ControlPlane.held?(instance())
      assert ControlPlane.generation(instance()) == {:error, :unavailable}
      assert ControlPlane.held(instance()) == :none
    end

    test "a renewal that finds its own lease run out is a loss: nothing is written, the loss " <>
           "is recorded before it returns, and the next opening takes the row over",
         %{node: node} do
      claimed_here(true)
      assert {:ok, mine} = ControlPlane.take(instance(), node, 60_000)
      expire()
      {:ok, row} = ControlPlane.slot(instance())

      # Nobody took it, and it is still not renewed: the opening that held
      # it has ended.
      assert ControlPlane.renew(instance(), 60_000) == :lost
      assert ControlPlane.slot(instance()) == {:ok, row}

      refute ControlPlane.held?(instance())
      assert ControlPlane.held(instance()) == :none
      assert ControlPlane.generation(instance()) == {:error, :unavailable}
      assert ControlPlane.renew(instance(), 60_000) == :unclaimed

      assert Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(mine) end) ==
               {:ok, :lost}

      # The next opening is another activation, and its take raises the
      # generation above the ended one's; it is that opening's, and the
      # ended one still holds none.
      assert {:ok, next} = ControlPlane.take_row(node, "boot_b", 60_000)
      assert next.generation == mine.generation + 1
      assert ControlPlane.generation(instance()) == {:error, :unavailable}
    end

    test "a member holding nothing renews nothing" do
      :ok = ControlPlane.forget(instance())
      assert ControlPlane.renew(instance(), 60_000) == :unclaimed
      assert ControlPlane.release(instance()) == :unclaimed
    end
  end

  describe "one opening" do
    test "a take while another opening's row stands is refused, whatever its release or its " <>
           "BEAM, and writes nothing",
         %{node: node} do
      for release <- [Prima.Version.current(), "0.0.0-other"] do
        peer = node <> "-peer-" <> release
        peer!(peer, release, 60_000)
        {:ok, row} = ControlPlane.slot(instance())
        before = ControlPlane.cached_state(instance())

        assert {:busy, %{node: ^peer, release: ^release}} =
                 ControlPlane.take(instance(), node, 60_000)

        assert ControlPlane.slot(instance()) == {:ok, row}
        assert ControlPlane.cached_state(instance()) == before
      end
    end

    test "another opening's row run out is taken over, and the take stamps this release", %{
      node: node
    } do
      peer!(node <> "-peer", "0.0.0-other", -1_000)

      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)
      assert slot.release == Prima.Version.current()
      assert slot.generation == 2
      me = me()
      assert {:ok, %{node: ^node, owner: ^me}} = ControlPlane.slot(instance())
    end

    test "a take after a loss is refused while the successor's lease stands", %{node: node} do
      assert {:ok, _} = ControlPlane.take(instance(), node, 60_000)

      # A successor took this row over: the renewal finds it no longer this
      # opening's, and the opening holds nothing.
      later = DateTime.add(Arca.ServerMetaStorage.now!(), 60_000, :millisecond)

      Arca.Repo.update_all(from(l in Lease, where: l.id == 1),
        set: [owner: "boot_b", generation: 2, fence: 2, lease_until: later]
      )

      assert ControlPlane.renew(instance(), 60_000) == :lost

      assert {:busy, %{owner: "boot_b"}} = ControlPlane.take(instance(), node, 60_000)
      refute ControlPlane.held?(instance())
      assert ControlPlane.held(instance()) == :none
      assert {:ok, %{owner: "boot_b"}} = ControlPlane.slot(instance())
    end
  end

  describe "the release on the row" do
    test "the insert, the same activation's take and a takeover each stamp the release", %{
      node: node
    } do
      assert {:ok, %{release: "1.0.0"}} =
               ControlPlane.take(instance(), node, 60_000, release: "1.0.0")

      assert {:ok, %{release: "1.0.0"}} = ControlPlane.slot(instance())

      # A live row of another activation is `:busy`.
      assert {:busy, _row} = ControlPlane.take_row(node, "boot_b", 60_000)

      Arca.Repo.update_all(from(l in Lease, where: l.id == 1), set: [release: "0.0.0-older"])

      assert {:ok, %{release: "1.0.0"}} =
               ControlPlane.take(instance(), node, 60_000, release: "1.0.0")

      assert {:ok, %{release: "1.0.0"}} = ControlPlane.slot(instance())

      # Another activation's row run out, taken over by this opening.
      Arca.Repo.update_all(from(l in Lease, where: l.id == 1), set: [owner: "boot_b"])
      expire()

      assert {:ok, %{release: "2.0.0"}} =
               ControlPlane.take(instance(), node, 60_000, release: "2.0.0")

      me = me()
      assert {:ok, %{owner: ^me, release: "2.0.0"}} = ControlPlane.slot(instance())
    end
  end

  describe "the two clocks" do
    test "a member with a clock ahead of the database cannot hold past the point its row " <>
           "became takeable",
         %{node: node} do
      lease_ms = 60_000
      assert {:ok, _slot} = ControlPlane.take(instance(), node, lease_ms)

      # The member's own belief, and the row's own life, each measured as
      # this case's own delta against the clock that decides it.
      {:held, deadline} = standing()
      believes_ms = deadline - System.monotonic_time(:millisecond)

      {:ok, row} = ControlPlane.slot(instance())
      row_ms = DateTime.diff(row.lease_until, Arca.ServerMetaStorage.now!(), :millisecond)

      # What the member believes runs out FIRST, by the margin it gives up
      # for the two clocks' rate difference.
      assert believes_ms < row_ms
      assert row_ms - believes_ms >= ControlPlane.margin_ms() - 500

      # And the belief is not read off the row. A member whose own wall
      # clock ran an hour ahead of the database's would have written this
      # lease for itself under the old contract; the countdown does not
      # move, because it was never a deadline taken from the row.
      far = DateTime.add(Arca.ServerMetaStorage.now!(), 3_600_000, :millisecond)
      Arca.Repo.update_all(from(l in Lease, where: l.id == 1), set: [lease_until: far])

      {:held, unchanged} = standing()
      assert unchanged == deadline
    end
  end

  describe "a pause after the write" do
    test "a take paused between its write and its record publishes no deadline past its lease",
         %{node: node} do
      claimed_here(true)
      test = self()

      Prima.Test.Env.put_app_env(:arca, :control_plane_before_standing, fn ->
        send(test, {:paused, self()})

        receive do
          :go -> :ok
        end
      end)

      # Counted, the lease leaves 500 ms; the pause outlasts it.
      lease_ms = ControlPlane.margin_ms() + 500
      take = Task.async(fn -> ControlPlane.take(instance(), node, lease_ms) end)
      assert_receive {:paused, taker}, 5_000

      # sleep-ok: the pause must outlast the lease on the monotonic clock, which no event marks.
      Process.sleep(lease_ms)
      send(taker, :go)
      assert {:ok, _slot} = Task.await(take)

      refute ControlPlane.held?(instance())
    end
  end

  describe "the live member" do
    test "live_member?/2 is asked of an activation, so an ended opening is not live while the " <>
           "next one holds the row",
         %{node: node} do
      assert {:ok, _} = ControlPlane.take(instance(), node, 60_000)
      assert ControlPlane.live_member?(instance(), me())

      # The next opening took the row over; what the ended one claimed is
      # no longer held by anyone.
      expire()
      assert {:ok, _} = ControlPlane.take_row(node, node <> "#boot_b", 60_000)

      assert ControlPlane.live_member?(instance(), node <> "#boot_b")
      refute ControlPlane.live_member?(instance(), me())
      refute ControlPlane.live_member?(instance(), "")
    end
  end

  describe "verifying the slot inside a transaction" do
    test "a slot this member still holds verifies, moving neither the fence nor the cache", %{
      node: node
    } do
      claimed_here(true)
      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)

      cached =
        {ControlPlane.held(instance()), ControlPlane.generation(instance()),
         ControlPlane.held?(instance())}

      assert {:ok, :ok} = Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(slot) end)

      assert {:ok, %{fence: fence}} = ControlPlane.slot(instance())
      assert fence == slot.fence

      assert {ControlPlane.held(instance()), ControlPlane.generation(instance()),
              ControlPlane.held?(instance())} == cached
    end

    test "the claimant's renew moving the fence does not unseat it", %{node: node} do
      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)
      assert {:ok, renewed} = ControlPlane.renew(instance(), 60_000)
      assert renewed.fence > slot.fence

      # Node, owner and generation name the slot; the fence is the renew's.
      assert {:ok, :ok} = Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(slot) end)
    end

    test "a successor's generation, another owner or a lapsed lease is :lost", %{node: node} do
      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)
      verify = fn s -> Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(s) end) end

      assert {:ok, :lost} = verify.(%{slot | owner: "boot_other"})
      assert {:ok, :lost} = verify.(%{slot | generation: slot.generation + 1})

      expire()
      assert {:ok, :lost} = verify.(slot)

      assert {:ok, successor} = ControlPlane.take_row(node, "boot_b", 60_000)
      assert {:ok, :lost} = verify.(slot)
      assert {:ok, :ok} = verify.(successor)
    end

    test "outside a transaction it refuses to answer", %{node: node} do
      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)

      assert_raise ArgumentError, ~r/inside a locking transaction/, fn ->
        ControlPlane.verify_held(slot)
      end
    end
  end

  describe "the slot a host-owned write names" do
    test "member_slot/1 answers the slot this member won and still believes it holds", %{
      node: node
    } do
      claimed_here(true)
      assert {:ok, slot} = ControlPlane.take(instance(), node, 60_000)
      assert {:ok, ^slot} = assert_queries(0, fn -> ControlPlane.member_slot(instance()) end)

      # A slot of an activation that is not the open instance's is not this
      # opening's, though it stands.
      :ok = ControlPlane.record_slot(instance(), %{slot | owner: "boot_other"})
      assert {:error, :not_owner} = ControlPlane.member_slot(instance())
      :ok = ControlPlane.record_slot(instance(), slot)

      # Its own countdown ran out: no slot to name, whatever the row says.
      :ok = ControlPlane.record(instance(), :lost)
      assert {:error, :not_owner} = ControlPlane.member_slot(instance())
    end

    test "no slot is :none only where no claimant runs" do
      :ok = ControlPlane.forget(instance())
      :ok = ControlPlane.forget_generation(instance())
      :ok = ControlPlane.record(instance(), :unclaimed)

      claimed_here(false)
      refute ControlPlane.claimed?()
      assert {:ok, :none} = ControlPlane.member_slot(instance())

      # A generation known with no slot beside it is not a deployment
      # without a claimant.
      :ok = ControlPlane.record_generation(instance(), 3)
      assert {:error, :not_owner} = ControlPlane.member_slot(instance())
      :ok = ControlPlane.forget_generation(instance())

      claimed_here(true)
      assert ControlPlane.claimed?()
      assert {:error, :not_owner} = ControlPlane.member_slot(instance())

      # Only an explicit false turns the claimant off.
      claimed_here(nil)
      assert ControlPlane.claimed?()
    end

    test "verify_held/1 passes :none only where no claimant runs, inside a transaction" do
      claimed_here(true)

      assert {:ok, :lost} =
               Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(:none) end)

      assert {:ok, :lost} =
               Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(:none) end)

      claimed_here(false)
      assert {:ok, :ok} = Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(:none) end)

      assert_raise ArgumentError, ~r/inside a locking transaction/, fn ->
        ControlPlane.verify_held(:none)
      end
    end
  end

  # The row put past its lease on the database's clock — the one condition
  # a takeover turns on, made rather than waited for.
  defp expire do
    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

    {1, _} = Arca.Repo.update_all(from(l in Lease, where: l.id == 1), set: [lease_until: past])

    :ok
  end

  # Another opening's row written straight to the table, from the BEAM
  # `node`: `release` as it stamped it, live for `lease_ms` on the
  # database's clock or, negative, already lapsed.
  defp peer!(node, release, lease_ms) do
    now = Arca.ServerMetaStorage.now!()

    {1, _} =
      Arca.Repo.insert_all(
        Lease,
        [
          %{
            id: 1,
            node: node,
            owner: node <> "#boot",
            generation: 1,
            fence: 1,
            lease_until: DateTime.add(now, lease_ms, :millisecond),
            taken_at: now,
            release: release,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :replace_all,
        conflict_target: :id
      )

    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # The opening's own activation: the owner its takes write.
  defp me, do: instance().activation

  # The standing the opening's row holds, as it is stored.
  defp standing do
    {_id, _activation, standing, _generation, _slot, _declared} =
      ControlPlane.cached_state(instance())

    standing
  end

  defp claimed_here(enabled),
    do: Application.put_env(:arca, :control_plane_claim_enabled, enabled)

  defp assert_queries(n, fun), do: Arca.Test.QueryCounter.assert_queries(n, fun)
end

defmodule Arca.ControlPlaneLockTest do
  @moduledoc """
  `Arca.ControlPlane.verify_held/1` under real connections, outside the
  sandbox, on the suite file's one lease row: a verify that waited behind a release decides on the
  database's clock read after the wait, so it answers `:lost` rather
  than passing on an instant taken before the slot was given up; and a
  release that comes while a holder-only write (`Arca.Repo.owned/3`) has
  verified its slot waits for that write to commit, after which the
  released slot refuses the next one. The release is the product's own.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ControlPlane
  alias Arca.Schemas.Lease
  alias Ecto.Adapters.SQL.Sandbox

  # Outside the sandbox, on a real connection of the suite's opening's
  # pool, bound to its CYFR.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup do
    instance = instance()
    saved = ControlPlane.cached_state(instance)
    node = "node-lock-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(l in Lease, where: like(l.node, ^"#{node}%")))
        Arca.Repo.delete_all(from(m in "server_meta", where: like(m.key, ^"#{node}%")))
      end)

      ControlPlane.restore_cached_state(instance, saved)
    end)

    {:ok, node: node}
  end

  test "a verify waiting behind a release answers :lost on the clock read after its wait", %{
    node: node
  } do
    {:ok, slot} = unboxed(fn -> ControlPlane.take(instance(), node, 60_000) end)
    test = self()

    releaser = held_open(test, fn -> :ok = ControlPlane.release(instance()) end)
    assert_receive {:held_open, _pid}, 5_000

    verifier =
      Task.async(fn ->
        unboxed(fn -> Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(slot) end) end)
      end)

    refute Task.yield(verifier, 300), "the verify answered while the release held the row"
    # The release instant is now in the past on every clock the verify
    # could read after its wait.
    # sleep-ok: the release instant falls into the past on every clock the verify reads, as the
    # comment above says
    Process.sleep(20)
    send(releaser.pid, :commit)
    assert {:ok, :ok} = Task.await(releaser, 25_000)
    assert {:ok, :lost} = Task.await(verifier, 25_000)
  end

  test "a release waits for a holder-only write that verified its slot, which then commits", %{
    node: node
  } do
    {:ok, slot} = unboxed(fn -> ControlPlane.take(instance(), node, 60_000) end)
    test = self()

    # Paused after its verification and before its first write.
    writer =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.owned(instance(), "lock test", slot, fn ->
            send(test, {:verified, self()})

            receive do
              :write -> :ok
            end

            mark!(node <> "-first")
            {:ok, :written}
          end)
        end)
      end)

    assert_receive {:verified, writing}, 5_000
    releaser = Task.async(fn -> unboxed(fn -> ControlPlane.release(instance()) end) end)

    refute Task.yield(releaser, 300), "the release answered while a verified write was open"
    send(writing, :write)
    assert {:ok, :written} = Task.await(writer, 25_000)
    assert :ok = Task.await(releaser, 25_000)
    assert marked?(node <> "-first")

    # The released slot refuses the next holder-only write, which writes
    # nothing.
    assert {:error, :not_owner} =
             unboxed(fn ->
               Arca.Repo.owned(instance(), "lock test", slot, fn ->
                 mark!(node <> "-second")
                 {:ok, :written}
               end)
             end)

    refute marked?(node <> "-second")
  end

  # `step` inside an outer transaction held open until `:commit`: the
  # product's own take or release, whose lock on the row lasts as long.
  defp held_open(test, step) do
    Task.async(fn ->
      unboxed(fn ->
        Arca.Repo.locking_transaction(fn ->
          step.()
          send(test, {:held_open, self()})

          receive do
            :commit -> :ok
          end
        end)
      end)
    end)
  end

  # A row that names no slot, written under `name`: the holder-only
  # write's own.
  defp mark!(name), do: {:ok, :recorded} = Arca.ServerMetaStorage.put_new(name, "mark")

  defp marked?(name),
    do: unboxed(fn -> Arca.ServerMetaStorage.get(instance(), name) == {:ok, "mark"} end)
end

defmodule Arca.ControlPlaneOneServerTest do
  @moduledoc """
  One opening under two real connections, outside the sandbox: two first
  takes of the one row at once, from two BEAMs, and only the write lock
  the locking transaction holds from its start makes the second wait for
  the first and read its row. The first is the suite's opening's; the
  second another opening's, the same transition of the row under another
  activation (`Arca.ControlPlane.take_row/3`).
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ControlPlane
  alias Arca.Schemas.Lease
  alias Ecto.Adapters.SQL.Sandbox

  # Outside the sandbox, on a real connection of the suite's opening's
  # pool, bound to its CYFR.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup do
    instance = instance()
    saved = ControlPlane.cached_state(instance)
    prefix = "node-one-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(l in Lease, where: like(l.node, ^"#{prefix}%")))
      end)

      ControlPlane.restore_cached_state(instance, saved)
    end)

    {:ok, first: prefix <> "-a", second: prefix <> "-b"}
  end

  test "two first takes at once end with the second refused", %{
    first: first,
    second: second
  } do
    test = self()

    # The first take has written its row and holds its transaction open:
    # the write is made and not yet committed.
    taking =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.locking_transaction(fn ->
            {:ok, _slot} = ControlPlane.take(instance(), first, 60_000)
            send(test, :written)

            receive do
              :commit -> :ok
            end
          end)
        end)
      end)

    assert_receive :written, 5_000

    second_take =
      Task.async(fn -> unboxed(fn -> ControlPlane.take_row(second, "boot_b", 60_000) end) end)

    refute Task.yield(second_take, 300), "the second take answered while the first held its lock"
    send(taking.pid, :commit)
    assert {:ok, :ok} = Task.await(taking, 25_000)

    assert {:busy, %{node: ^first}} = Task.await(second_take, 25_000)
    me = instance().activation
    assert {:ok, %{node: ^first, owner: ^me}} = unboxed(fn -> ControlPlane.slot(instance()) end)
  end
end

defmodule Arca.ControlPlaneOwnPoolTest do
  @moduledoc """
  The control plane's writes on a pool of their own, outside the sandbox
  and on the suite file's one lease row, removed after each case: an exhausted ordinary pool delays no
  renewal; an own pool configured and not running fails the write and
  never falls back; a failure after the update and before the commit
  publishes nothing. A writer the arbiter does not order delays a
  renewal only while it holds the lock, and under the recorded audit
  burst every renewal lands.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Arca.ControlPlane
  alias Arca.Schemas.Lease
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    instance = instance()
    saved = standing()
    pool = Application.get_env(:arca, :control_plane_pool)
    turn = Application.get_env(:arca, :write_turn)
    node = "node-own-#{System.unique_integer([:positive])}"

    # Every process takes a real connection of its own, as a deployment's
    # does; the suite's mode is put back after.
    {:ok, main} = Arca.Instance.pool(instance)
    Sandbox.mode(main, :auto)

    on_exit(fn ->
      Application.put_env(:arca, :control_plane_pool, pool)
      Application.put_env(:arca, :write_turn, turn)
      run(fn -> Arca.Repo.delete_all(from(l in Lease, where: l.node == ^node)) end)
      Arca.Test.SuiteBoot.manual!(instance)
      ControlPlane.restore_cached_state(instance, saved)
    end)

    # The control plane on its own pool, and the writers taking turns at
    # the write lock, as a deployment's do.
    Application.put_env(:arca, :control_plane_pool, true)
    Application.put_env(:arca, :write_turn, true)
    {:ok, node: node}
  end

  test "an exhausted ordinary pool delays no renewal: the writes have their own connection", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    test = self()

    holders =
      for _ <- 1..Arca.Repo.config()[:pool_size] do
        pid =
          spawn(fn ->
            Arca.Instance.bind(instance(), fn ->
              Arca.Repo.checkout(
                fn ->
                  send(test, :out)
                  receive do: (:go -> :ok)
                end,
                timeout: :infinity
              )
            end)
          end)

        on_exit(fn -> Process.exit(pid, :kill) end)
        pid
      end

    for _ <- holders, do: assert_receive(:out, 10_000)

    # Every ordinary connection is out and stays out until the renewal has
    # answered: one waiting for the ordinary pool could not answer at all.
    assert {:ok, _slot} = ControlPlane.renew(instance(), 60_000)
    assert {:ok, _slot} = ControlPlane.member_slot(instance())

    for pid <- holders, do: send(pid, :go)
  end

  test "an own pool configured and not running fails the write, and nothing falls back", %{
    node: node
  } do
    :ok = ControlPlane.forget(instance())

    log =
      capture_log(fn ->
        assert {:error, :database_error} = ControlPlane.take(instance(), node, 60_000)
      end)

    assert log =~ "own pool is not running"
    assert ControlPlane.held(instance()) == :none
    assert {:error, :not_found} = run(fn -> ControlPlane.slot(instance()) end)

    # A member already holding a slot keeps its standing: the failed renew
    # publishes nothing and the countdown runs on.
    slot = %{
      node: node,
      owner: instance().activation,
      generation: 1,
      fence: 1,
      lease_until: DateTime.utc_now(),
      release: Prima.Version.current()
    }

    :ok = ControlPlane.record_slot(instance(), slot)
    :ok = ControlPlane.record(instance(), {:held, 60_000})
    before = standing()

    capture_log(fn ->
      assert {:error, :database_error} = ControlPlane.renew(instance(), 60_000)
    end)

    assert standing() == before
    assert {:error, :not_found} = run(fn -> ControlPlane.slot(instance()) end)
  end

  @tag capture_log: true
  test "an own pool that stops while a write waits for its connection fails the write", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    before = standing()
    pool = ControlPlane.pool_spec(instance()).id
    test = self()

    # The pool's one connection is out, so the renewal waits for it.
    holder =
      spawn(fn ->
        Arca.Instance.bind(instance(), :control_plane, fn ->
          Arca.Repo.checkout(
            fn ->
              send(test, :holding)
              receive do: (:never -> :ok)
            end,
            timeout: :infinity
          )
        end)
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive :holding, 5_000
    renewal = Task.async(fn -> ControlPlane.renew(instance(), 60_000) end)
    await(fn -> checking_out?(renewal.pid) end)

    :ok = stop_supervised(pool)
    assert {:error, :database_error} = Task.await(renewal, 10_000)
    assert standing() == before
  end

  test "an own pool that stops between its lookup and the write fails the write", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    before = standing()
    pool = ControlPlane.pool_spec(instance()).id
    test = self()

    # The renewal runs inside a binding of the control plane's pool, so
    # its write uses the pool that binding looked up.
    renewal =
      Task.async(fn ->
        Arca.Instance.bind(instance(), :control_plane, fn ->
          send(test, {:bound, Arca.Repo.get_dynamic_repo()})
          receive do: (:go -> ControlPlane.renew(instance(), 60_000))
        end)
      end)

    assert_receive {:bound, repo}, 5_000
    :ok = stop_supervised(pool)
    await(fn -> :ets.lookup(Ecto.Repo.Registry, repo) == [] end)

    log =
      capture_log(fn ->
        send(renewal.pid, :go)
        assert {:error, :database_error} = Task.await(renewal, 10_000)
      end)

    assert log =~ "own pool is not running"
    assert standing() == before
  end

  test "a write failing after its update and before its commit publishes nothing", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    {:ok, row} = run(fn -> ControlPlane.slot(instance()) end)
    before = standing()

    # Raised in the update's own statement, after the row changed.
    fail_after_update!(node)

    capture_log(fn ->
      assert {:error, :database_error} = ControlPlane.renew(instance(), 60_000)
      assert {:error, :database_error} = ControlPlane.take(instance(), node, 60_000)
    end)

    assert standing() == before

    assert {:ok, %{fence: fence, generation: generation}} =
             run(fn -> ControlPlane.slot(instance()) end)

    assert {fence, generation} == {row.fence, row.generation}
  end

  test "a writer killed after its update and before its commit publishes nothing", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    {:ok, row} = run(fn -> ControlPlane.slot(instance()) end)
    before = standing()
    test = self()

    renewer =
      spawn(fn ->
        receive do: (:go -> ControlPlane.renew(instance(), 60_000))
        send(test, :returned)
      end)

    handler = {__MODULE__, renewer}

    :ok =
      :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.kill_after_update/4, renewer)

    on_exit(fn -> :telemetry.detach(handler) end)
    ref = Process.monitor(renewer)
    send(renewer, :go)

    assert_receive {:DOWN, ^ref, :process, ^renewer, :killed}, 10_000
    refute_received :returned
    assert standing() == before
    assert {:ok, %{fence: fence}} = run(fn -> ControlPlane.slot(instance()) end)
    assert fence == row.fence

    # The pool's connection comes back, and the next renewal lands.
    :telemetry.detach(handler)
    assert {:ok, %{fence: renewed}} = ControlPlane.renew(instance(), 60_000)
    assert renewed == row.fence + 1
  end

  @doc false
  # Kills `target` as its lease update returns, inside its transaction.
  def kill_after_update(_event, _measurements, %{query: query}, target) do
    if self() == target and String.starts_with?(query, ~s(UPDATE "leases")),
      do: Process.exit(self(), :kill)
  end

  @tag timeout: 180_000
  test "under the recorded audit burst, 200 calls at concurrency 16, every renewal lands", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    prefix = "call_burst_#{System.unique_integer([:positive])}_"

    on_exit(fn ->
      run(fn ->
        Arca.Repo.delete_all(from(r in "decision_logs", where: like(r.call_id, ^"#{prefix}%")))
      end)
    end)

    sampler = sample(fn -> Arca.DecisionLog.writers(instance()) end)
    # Back to back, so the burst never passes between two renewals.
    renewer = renew_every(10)
    actor = Arca.Test.Actor.in_athanor("ath_test")

    1..200
    |> Task.async_stream(fn i -> audited_call(actor, prefix <> "#{i}") end,
      max_concurrency: 16,
      timeout: 60_000
    )
    |> Enum.each(fn {:ok, _answer} -> :ok end)

    renewals = stop(renewer)
    writers = stop(sampler)

    assert renewals != []
    assert Enum.all?(renewals, &match?({{:ok, _slot}, _ms}, &1)), inspect(renewals)
    assert Enum.max(writers) <= Arca.DecisionLog.max_writers()
    assert ControlPlane.held?(instance())
  end

  # ---- the write lock ----------------------------------------------------------

  test "a writer the arbiter does not order delays a renewal only while it holds the lock", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    blocker = hold_write_lock()

    # The renewal holds its turn and steps its lock attempt inside the
    # driver before the lock goes: it waits only for the lock's holder,
    # and then at most a lock quantum.
    renewal = Task.async(fn -> timed(fn -> ControlPlane.renew(instance(), 60_000) end) end)

    await(fn ->
      match?(
        %{holder: %{kind: :control_plane}},
        Arca.WriteTurn.status(Arca.Instance.via(instance(), Arca.WriteTurn))
      )
    end)

    await(fn -> stepping?(renewal.pid) end)
    released = unlock(blocker)

    assert {{:ok, _slot}, _ms, done} = Task.await(renewal, 15_000)
    assert done >= released
    assert done - released < 100, "the renewal came #{done - released} ms after"
  end

  # Inside the driver running a statement: stepping it, not preparing it.
  defp stepping?(pid) do
    case Process.info(pid, :current_function) do
      {:current_function, {Exqlite.Sqlite3NIF, step, _arity}} -> step in [:step, :multi_step]
      _elsewhere -> false
    end
  end

  test "a standalone write racing a renewal delays it by that statement and a quantum", %{
    node: node
  } do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)

    # A standalone write that holds the lock for a while, standing in for
    # any ordinary write outside the arbiter's order
    # (`Arca.BuildRecords`' `update_all` among them).
    writer =
      Task.async(fn ->
        Arca.Instance.bind(instance(), fn ->
          Arca.Repo.query!(long_statement(400), [], log: false, timeout: 15_000)
        end)

        System.monotonic_time(:millisecond)
      end)

    await_held!()
    {result, _ms, done} = timed(fn -> ControlPlane.renew(instance(), 60_000) end)
    ended = Task.await(writer, 15_000)

    # That statement and at most a lock quantum more.
    assert {:ok, _slot} = result
    assert done - ended < 100, "the renewal came #{done - ended} ms after"
  end

  @tag timeout: 120_000
  test "renewals go on answering under a sustained non-audit write burst, never prioritized",
       %{node: node} do
    own_pool!()
    {:ok, _} = ControlPlane.take(instance(), node, 60_000)
    noise = node <> "-noise"
    until = System.monotonic_time(:millisecond) + 2_000
    renewer = renew_every(100)

    writers =
      for _ <- 1..16 do
        Task.async(fn ->
          Arca.Instance.bind(instance(), fn -> standalone_writes(noise, until, []) end)
        end)
      end

    writes = writers |> Enum.flat_map(&Task.await(&1, 60_000))
    renewals = stop(renewer)

    # Outside the audit's guarantee: the renewals go on answering, and
    # what they answer is not bounded. Standalone writers take the lock
    # through the lock step and no turn, so a renewal waits for them as
    # for any writer, within its lock step's deadline.
    assert writes != []
    assert renewals != []
  end

  # Standalone writes until `until`, each answered or refused busy by its
  # lock step.
  defp standalone_writes(node, until, answered) do
    if System.monotonic_time(:millisecond) >= until do
      answered
    else
      answer =
        try do
          Arca.Repo.update_all(from(l in Lease, where: l.node == ^node),
            set: [updated_at: DateTime.utc_now()]
          )

          :ok
        rescue
          _e in Arca.Repo.BusyTimeoutError -> :busy
        end

      standalone_writes(node, until, [answer | answered])
    end
  end

  defp database, do: Arca.Repo.config()[:database]

  defp hold_write_lock do
    {:ok, conn} = Exqlite.Sqlite3.open(database())
    :ok = Exqlite.Sqlite3.execute(conn, "BEGIN IMMEDIATE")
    conn
  end

  defp unlock(conn) do
    :ok = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
    released = System.monotonic_time(:millisecond)
    :ok = Exqlite.Sqlite3.close(conn)
    released
  end

  # A write that takes the lock when it starts and then runs for about
  # `ms`: a recursive count that inserts nothing.
  defp long_statement(ms) do
    {:ok, conn} = Exqlite.Sqlite3.open(database())

    {us, :ok} =
      :timer.tc(fn ->
        Exqlite.Sqlite3.execute(
          conn,
          "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 500000) " <>
            "SELECT count(*) FROM c WHERE x < 0"
        )
      end)

    :ok = Exqlite.Sqlite3.close(conn)
    rows = max(ms * div(500_000 * 1_000, max(us, 1)), 1_000)

    "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < #{rows}) " <>
      ~s|INSERT INTO "schema_migrations" (version) SELECT x FROM c WHERE x < 0|
  end

  # Until a connection of the repo's holds the lock, a probe outside every
  # pool takes and gives it back; then it finds it busy.
  defp await_held!(tries \\ 3_000) do
    {:ok, probe} = Exqlite.Sqlite3.open(database())
    :ok = Exqlite.Sqlite3.execute(probe, "PRAGMA busy_timeout = 0")

    try do
      probe(probe, tries)
    after
      Exqlite.Sqlite3.close(probe)
    end
  end

  defp probe(_probe, 0), do: flunk("no other connection took the lock")

  defp probe(probe, tries) do
    case Exqlite.Sqlite3.execute(probe, "BEGIN IMMEDIATE") do
      :ok ->
        :ok = Exqlite.Sqlite3.execute(probe, "ROLLBACK")
        # sleep-ok: poll interval of await_held!'s bounded probe (3,000 tries) until a repo
        # connection holds the lock
        Process.sleep(1)
        probe(probe, tries - 1)

      {:error, _busy} ->
        :ok
    end
  end

  # Raised in the update's own statement, from a trigger on the own pool's
  # one connection, gone with it.
  defp fail_after_update!(node) do
    run(:control_plane, fn ->
      Arca.Repo.query!(
        "CREATE TEMP TRIGGER r0_fail_after_update AFTER UPDATE ON leases " <>
          "WHEN NEW.node = '#{node}' BEGIN SELECT RAISE(ABORT, 'failed after the update'); END"
      )
    end)
  end

  # ---- helpers ------------------------------------------------------------------

  defp own_pool!,
    do: start_supervised!(ControlPlane.pool_spec(instance(), pool: DBConnection.ConnectionPool))

  # Waiting in the pool's checkout for a connection.
  defp checking_out?(pid) do
    match?(
      {:current_function, {DBConnection.Holder, :checkout_call, _arity}},
      Process.info(pid, :current_function)
    )
  end

  defp await(fun, within_ms \\ 5_000),
    do: await_until(fun, System.monotonic_time(:millisecond) + within_ms)

  defp await_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("the condition never held")

      true ->
        # sleep-ok: poll interval of await_until's bounded wait (await/2, 5 s)
        Process.sleep(1)
        await_until(fun, deadline)
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp standing, do: ControlPlane.cached_state(instance())

  # `fun` in a process of its own, bound to the suite's CYFR's pool of
  # `role`.
  defp run(role \\ :main, fun) do
    instance = instance()

    fn -> Arca.Instance.bind(instance, role, fun) end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    done = System.monotonic_time(:millisecond)
    {result, done - started, done}
  end

  # One call as the gate records it: its decision, then its completion.
  defp audited_call(actor, call_id) do
    decision =
      Prima.Decision.new(
        call_id: call_id,
        plane: :external,
        tool: "vault",
        action: "status",
        admission: :admitted,
        inserted_at: DateTime.utc_now()
      )

    appended = Arca.DecisionLog.append(actor, decision)
    {appended, Arca.DecisionLog.finish(actor, call_id, %{completion: :succeeded, duration_ms: 1})}
  end

  # A process renewing this member's slot every `ms` until stopped, keeping
  # each answer and how long it took.
  defp renew_every(ms) do
    spawn_link(fn -> renewing(ms, []) end)
  end

  defp renewing(ms, done) do
    {answer, took, _} = timed(fn -> ControlPlane.renew(instance(), 60_000) end)
    done = [{answer, took} | done]

    receive do
      {:stop, from} -> send(from, {:stopped, Enum.reverse(done)})
    after
      ms -> renewing(ms, done)
    end
  end

  # A process reading `fun` every 5 ms until stopped, keeping each value.
  defp sample(fun), do: spawn_link(fn -> sampling(fun, []) end)

  defp sampling(fun, seen) do
    receive do
      {:stop, from} -> send(from, {:stopped, [fun.() | seen]})
    after
      5 -> sampling(fun, [fun.() | seen])
    end
  end

  defp stop(pid) do
    send(pid, {:stop, self()})
    assert_receive {:stopped, values}, 30_000
    values
  end
end
