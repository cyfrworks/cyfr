# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.JobClaimsTest do
  @moduledoc """
  The CYFR's singleton jobs: one row per `(kind, key)`, taken at a new
  fence, held against another member while its lease stands, taken over
  once it ran out — and written only by the owner and fence it still
  reads.

  `job_claims` is shared, cross-node, node-global state, so every case
  here works under a key nothing else uses and measures its own delta.
  An absolute count over the table, or a well-known key another file also
  writes, would make a case assert the order the suite happened to run
  in rather than anything about this code.
  """

  # Eight members race one claim row: eight write transactions queueing
  # on one lock for as long as the busy timeout allows, which is long
  # enough that a neighbouring case's write is told the database is busy,
  # so this one runs alone.
  use ExUnit.Case, async: false

  import Prima.Test.Wait
  import Ecto.Query

  alias Arca.JobClaims
  alias Arca.Schemas.JobClaim

  @lease_ms 60_000

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    {:ok, key: "svc-#{System.unique_integer([:positive])}"}
  end

  defp inst, do: Arca.Test.SuiteBoot.instance()

  defp watch(key, owner, lease_ms \\ @lease_ms),
    do: JobClaims.claim(inst(), "worker_watch", key, owner, lease_ms)

  # A claim with a lease this short has run out by the time anyone looks.
  defp lapsed!(key, owner) do
    {:ok, claim} = watch(key, owner, 1)
    wait_until(fn -> not JobClaims.live?(inst(), claim) end, 2_000, "the lease to run out")
    claim
  end

  defp rows(key), do: Arca.Repo.aggregate(from(c in JobClaim, where: c.key == ^key), :count)

  describe "taking the row" do
    test "one member holds it while its lease stands, and the next is told it is busy", %{
      key: key
    } do
      before = rows(key)

      assert {:ok, %{owner: "boot_a", fence: 1} = held} = watch(key, "boot_a")
      assert JobClaims.live?(inst(), held)

      assert {:busy, busy} = watch(key, "boot_b")
      assert busy.owner == "boot_a"
      assert busy.fence == 1

      # Asking again is how a member holds through its tick, so its own
      # live claim answers itself and raises nothing.
      assert {:ok, ^held} = watch(key, "boot_a")

      # This case's own delta: one row, whatever the table held before.
      assert rows(key) - before == 1
    end

    test "past the lease the next member takes it and the fence rises", %{key: key} do
      lapsed = lapsed!(key, "boot_a")

      assert {:ok, taken} = watch(key, "boot_b")
      assert taken.owner == "boot_b"
      assert taken.fence == lapsed.fence + 1
      assert JobClaims.live?(inst(), taken)
      assert rows(key) == 1
    end

    test "the same key under another kind is another job", %{key: key} do
      assert {:ok, _} = watch(key, "boot_a")
      assert {:ok, other} = JobClaims.claim(inst(), "seed_release", key, "boot_b", @lease_ms)
      assert other.fence == 1
      assert rows(key) == 2
    end

    test "a kind the schema does not name is a caller's bug, not a silent pass", %{key: key} do
      assert_raise ArgumentError, fn ->
        JobClaims.claim(inst(), "whenever", key, "boot_a", @lease_ms)
      end

      assert_raise ArgumentError, fn -> JobClaims.read(inst(), "whenever", key) end
      assert rows(key) == 0
    end

    test "of several members claiming at once, one wins and the rest are told who holds it", %{
      key: key
    } do
      results =
        1..8
        |> Task.async_stream(fn n -> watch(key, "boot_#{n}") end,
          max_concurrency: 8,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert winner.fence == 1

      losers = for {:busy, claim} <- results, do: claim
      assert length(losers) == 7

      # Every loser is told the same holder, so none of them has a reason
      # to act and none of them is left guessing.
      assert Enum.all?(losers, &(&1.owner == winner.owner and &1.fence == winner.fence))
      assert rows(key) == 1
    end
  end

  describe "the two ways to lose" do
    test "a renew after a takeover is :taken, and it resurrects nothing", %{key: key} do
      stale = lapsed!(key, "boot_a")
      {:ok, taken} = watch(key, "boot_b")

      assert :taken = JobClaims.renew(inst(), stale, @lease_ms)
      assert :taken = JobClaims.record(inst(), stale, "boot_a was here")
      assert :taken = JobClaims.release(inst(), stale)

      assert {:ok, unchanged} = JobClaims.read(inst(), "worker_watch", key)
      assert unchanged.owner == "boot_b"
      assert unchanged.fence == taken.fence
      assert unchanged.lease_until == taken.lease_until
      assert unchanged.detail == nil
    end

    test "a renew whose own lease ran out first is :lapsed, and the row is still there to ask for",
         %{key: key} do
      lapsed = lapsed!(key, "boot_a")

      # Nobody has taken it: the holder was only too slow, which is the
      # answer that means ask again rather than stop.
      assert :lapsed = JobClaims.renew(inst(), lapsed, @lease_ms)

      assert {:ok, untouched} = JobClaims.read(inst(), "worker_watch", key)
      assert untouched.owner == "boot_a"
      assert untouched.fence == lapsed.fence

      # And asking again wins it back, one fence up.
      assert {:ok, again} = watch(key, "boot_a")
      assert again.fence == lapsed.fence + 1
      assert JobClaims.live?(inst(), again)
    end

    test "a release by a member that no longer holds the fence changes nothing", %{key: key} do
      {:ok, held} = watch(key, "boot_a")
      {:ok, renewed} = JobClaims.renew(inst(), held, @lease_ms)
      assert renewed.fence == held.fence + 1

      # The row this caller read is two writes ago; its release is refused
      # and the live lease stands.
      assert :taken = JobClaims.release(inst(), held)
      assert {:ok, standing} = JobClaims.read(inst(), "worker_watch", key)
      assert standing.fence == renewed.fence
      assert JobClaims.live?(inst(), standing)

      # Released at the fence it does hold, the row is takeable at once
      # and its owner is still on it.
      assert :ok = JobClaims.release(inst(), renewed)
      assert {:ok, given_up} = JobClaims.read(inst(), "worker_watch", key)
      refute JobClaims.live?(inst(), given_up)
      assert given_up.owner == "boot_a"
    end
  end

  describe "the evidence a successor inherits" do
    test "detail written by the winner is what the next taker reads", %{key: key} do
      {:ok, held} = watch(key, "boot_a", 1)
      assert {:ok, noted} = JobClaims.record(inst(), held, ~s({"misses":2}))
      assert noted.detail == ~s({"misses":2})
      assert noted.fence == held.fence + 1

      wait_until(fn -> not JobClaims.live?(inst(), noted) end, 2_000, "the lease to run out")

      # The takeover moves the owner and the fence and leaves the evidence
      # alone, which is what lets a miss count survive a rotation instead
      # of restarting and never reaching its threshold.
      assert {:ok, successor} = watch(key, "boot_b")
      assert successor.owner == "boot_b"
      assert successor.fence == noted.fence + 1
      assert successor.detail == ~s({"misses":2})

      # And the successor writes its own over it.
      assert {:ok, reset} = JobClaims.record(inst(), successor, ~s({"misses":0}))
      assert reset.detail == ~s({"misses":0})
    end

    test "recording writes evidence under the fence without extending the lease", %{key: key} do
      {:ok, held} = watch(key, "boot_a")

      assert {:ok, noted} = JobClaims.record(inst(), held, "one miss")
      assert noted.lease_until == held.lease_until
      assert noted.fence == held.fence + 1

      # A stale copy of the row cannot write over it: every write raises
      # the fence, so the holder carries the row it last wrote.
      assert :taken = JobClaims.record(inst(), held, "two misses")
      assert {:ok, %{detail: "one miss"}} = JobClaims.read(inst(), "worker_watch", key)
    end

    test "a renew carries the evidence in the same write as the lease", %{key: key} do
      {:ok, held} = watch(key, "boot_a")

      assert {:ok, renewed} = JobClaims.renew(inst(), held, @lease_ms, detail: "heard")
      assert renewed.detail == "heard"
      assert DateTime.compare(renewed.lease_until, held.lease_until) == :gt

      # Omitted, it is kept rather than cleared: a renewal is not an
      # erasure of what the job knows.
      assert {:ok, again} = JobClaims.renew(inst(), renewed, @lease_ms)
      assert again.detail == "heard"

      # And an explicit nil does clear it.
      assert {:ok, cleared} = JobClaims.renew(inst(), again, @lease_ms, detail: nil)
      assert cleared.detail == nil
    end

    test "a claim that has never been written has no evidence and reads as absent", %{key: key} do
      assert {:error, :not_found} = JobClaims.read(inst(), "worker_watch", key)
      assert {:ok, %{detail: nil}} = watch(key, "boot_a")
    end
  end

  describe "a claim is its taker's" do
    # The holder pauses once its write has landed; meanwhile its lease runs
    # out and another owner takes the row over. What the holder is answered
    # must be its own row.
    defp paused_after_write(write) do
      test = self()

      Prima.Test.Env.put_app_env(:arca, :job_claims_pause, fn
        :after_write ->
          send(test, {:written, self()})

          receive do
            :go -> :ok
          end

        _stage ->
          :ok
      end)

      task = Task.async(write)
      assert_receive {:written, holder}, 5_000
      Prima.Test.Env.delete_app_env(:arca, :job_claims_pause)
      {task, holder}
    end

    defp taken_over!(key) do
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        Arca.Repo.update_all(from(c in JobClaim, where: c.key == ^key), set: [lease_until: past])

      {:ok, successor} = watch(key, "boot_b")
      successor
    end

    test "a take paused after its write is answered its own row, which releases nothing of " <>
           "the successor's",
         %{key: key} do
      {task, holder} = paused_after_write(fn -> watch(key, "boot_a") end)
      successor = taken_over!(key)
      send(holder, :go)

      assert {:ok, %{owner: "boot_a", fence: 1} = mine} = Task.await(task)
      assert :taken = JobClaims.release(inst(), mine)
      assert {:ok, ^successor} = JobClaims.read(inst(), "worker_watch", key)
    end

    test "a renewal paused after its write is answered its own row", %{key: key} do
      {:ok, held} = watch(key, "boot_a")
      {task, holder} = paused_after_write(fn -> JobClaims.renew(inst(), held, @lease_ms) end)
      successor = taken_over!(key)
      send(holder, :go)

      assert {:ok, %{owner: "boot_a", fence: 2} = mine} = Task.await(task)
      assert :taken = JobClaims.release(inst(), mine)
      assert {:ok, ^successor} = JobClaims.read(inst(), "worker_watch", key)
    end

    test "an opening that ends between its caller's check and the write takes no claim", %{
      key: key
    } do
      slot = Arca.Test.Lease.hold!()
      test = self()

      Prima.Test.Env.put_app_env(:arca, :job_claims_pause, fn
        :before_write ->
          send(test, {:checked, self()})

          receive do
            :go -> :ok
          end

        _stage ->
          :ok
      end)

      take = Task.async(fn -> watch(key, slot.owner) end)
      assert_receive {:checked, taker}, 5_000

      # The next opening takes the file's lease over meanwhile.
      :ok = Arca.Test.Lease.take_over!(slot)
      send(taker, :go)

      assert {:error, :not_owner} = Task.await(take)
      assert rows(key) == 0
    end

    test "an opening that does not hold the file's lease takes no claim", %{key: key} do
      Arca.Test.Lease.hold!()
      :ok = Arca.ControlPlane.record(inst(), :lost)

      assert {:error, :not_owner} = watch(key, Arca.Test.SuiteBoot.activation())
      assert rows(key) == 0
    end

    test "a claim taken under one activation is not renewed or released once it no longer acts",
         %{key: key} do
      Arca.Test.Lease.hold!()
      {:ok, held} = watch(key, Arca.Test.SuiteBoot.activation())

      # The opening ended: its activation is no longer the one that acts.
      :ok = Arca.ControlPlane.record(inst(), :lost)

      assert :taken = JobClaims.renew(inst(), held, @lease_ms)
      assert :taken = JobClaims.release(inst(), held)
      assert {:ok, row} = JobClaims.read(inst(), "worker_watch", key)
      assert {row.owner, row.fence, row.lease_until} == {held.owner, held.fence, held.lease_until}
    end
  end

  describe "holding a claim inside a locking transaction" do
    test "the held row is answered as locked at the fence it was taken at", %{key: key} do
      {:ok, held} = watch(key, "boot_a")

      assert {:ok, {:ok, locked}} =
               Arca.Repo.locking_transaction(fn -> JobClaims.hold(inst(), held) end)

      assert locked.fence == held.fence
      assert locked.lease_until == held.lease_until
      assert :ok = JobClaims.release(inst(), locked)
    end

    test "a fence another write moved is :taken, and a lease that ran out is :lapsed", %{
      key: key
    } do
      {:ok, held} = watch(key, "boot_a")
      {:ok, _moved} = JobClaims.record(inst(), held, "moved")
      in_tx = fn fun -> Arca.Repo.locking_transaction(fun) end

      assert {:ok, :taken} = in_tx.(fn -> JobClaims.hold(inst(), held) end)

      lapsed = lapsed!(key <> "-l", "boot_a")
      assert {:ok, :lapsed} = in_tx.(fn -> JobClaims.hold(inst(), lapsed) end)
    end

    test "outside a transaction it does not answer", %{key: key} do
      {:ok, held} = watch(key, "boot_a")

      assert_raise ArgumentError, ~r/inside a locking transaction/, fn ->
        JobClaims.hold(inst(), held)
      end
    end
  end

  describe "an opening's close" do
    # A, the suite's CYFR, and B, one opened beside it on a file of its
    # own, each holding the same three claims: two owned by B's opening,
    # its activation and a name under it, and one by another owner.
    # The earlier opening's close is refused by its binding, and says so.
    @tag :capture_log
    test "deletes the claims B's opening owns in B's file alone", %{key: key} do
      b = open_b!()
      stale = %{b | activation: Prima.Instance.new_activation()}

      owners = %{
        "#{key}-own" => b.activation,
        "#{key}-under" => b.activation <> "/sub",
        "#{key}-other" => "boot_other"
      }

      for instance <- [inst(), b],
          {k, owner} <- owners,
          do: {:ok, _claim} = JobClaims.claim(instance, "worker_watch", k, owner, @lease_ms)

      kept = fn instance ->
        for {k, _owner} <- owners,
            match?({:ok, _}, JobClaims.read(instance, "worker_watch", k)),
            into: MapSet.new(),
            do: k
      end

      every = MapSet.new(Map.keys(owners))

      # An earlier opening of B, which is not open here, deletes nothing.
      assert :ok = JobClaims.close(stale)
      assert {kept.(inst()), kept.(b)} == {every, every}

      assert :ok = JobClaims.close(b)
      assert {kept.(inst()), kept.(b)} == {every, MapSet.new(["#{key}-other"])}
    end
  end

  # B: a CYFR opened beside the suite's, on a file of its own, for the
  # calling test.
  defp open_b! do
    root =
      Path.join(
        System.tmp_dir!(),
        "arca-claims-b-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    on_exit(fn -> Arca.Test.StoppedOpening.remove_folder!(root) end)
    b = %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}

    target = %Arca.Instance.Target{
      database: Path.join(root, "cyfr.db"),
      storage: {:local, Path.join(root, "data")}
    }

    start_supervised!(
      Supervisor.child_spec({Arca.Instance, {b, target}}, id: {Arca.Instance, b.id})
    )

    b
  end
end

defmodule Arca.JobClaimsLockTest do
  @moduledoc """
  `Arca.JobClaims.hold/1` under two real connections, outside the
  sandbox. A holder that waited for the row decides on the database's
  clock read after the wait: a lease that ran out while it waited is
  `:lapsed`, and a row a peer took meanwhile is `:taken`. Neither may
  pass on a timestamp captured before the lock was won.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.JobClaims
  alias Arca.Schemas.JobClaim
  alias Ecto.Adapters.SQL.Sandbox

  defp inst, do: Arca.Test.SuiteBoot.instance()

  # Outside the sandbox's owner: the run is on the suite's pool, bound to
  # the suite's CYFR in whichever process runs it.
  defp unboxed(fun) do
    {:ok, pool} = Arca.Instance.pool(inst())
    Sandbox.unboxed_run(pool, fn -> Arca.Instance.bind(inst(), fun) end)
  end

  setup do
    key = "svc-lock-#{System.unique_integer([:positive])}"
    on_exit(fn -> unboxed(fn -> Arca.Repo.delete_all(where(JobClaim, key: ^key)) end) end)
    {:ok, key: key}
  end

  # A transaction holding the claim's row until told to write and commit.
  defp blocker(claim, write) do
    test = self()

    Task.async(fn ->
      unboxed(fn ->
        Arca.Repo.locking_transaction(fn ->
          from(c in JobClaim, where: c.id == ^claim.id)
          |> Arca.Repo.one()

          send(test, :blocking)

          receive do
            :commit -> write.()
          end
        end)
      end)
    end)
  end

  defp holder(claim) do
    Task.async(fn ->
      unboxed(fn -> Arca.Repo.locking_transaction(fn -> JobClaims.hold(inst(), claim) end) end)
    end)
  end

  test "a lease that runs out while the holder waits for the row is :lapsed", %{key: key} do
    {:ok, claim} = unboxed(fn -> JobClaims.claim(inst(), "worker_watch", key, "boot_a", 400) end)

    blocking = blocker(claim, fn -> :ok end)
    assert_receive :blocking, 5_000
    waiting = holder(claim)

    refute Task.yield(waiting, 200)
    # Past the lease on every clock, then the lock is given up.
    # sleep-ok: the 400 ms lease under test runs out while the holder waits for the row
    Process.sleep(400)
    send(blocking.pid, :commit)
    assert {:ok, :ok} = Task.await(blocking, 25_000)
    assert {:ok, :lapsed} = Task.await(waiting, 25_000)
  end

  test "a takeover committed while the holder waits is :taken", %{key: key} do
    {:ok, claim} =
      unboxed(fn -> JobClaims.claim(inst(), "worker_watch", key, "boot_a", 60_000) end)

    blocking =
      blocker(claim, fn ->
        {1, _} =
          Arca.Repo.update_all(where(JobClaim, id: ^claim.id),
            set: [owner: "boot_b", fence: claim.fence + 1]
          )

        :ok
      end)

    assert_receive :blocking, 5_000
    waiting = holder(claim)

    refute Task.yield(waiting, 200)
    send(blocking.pid, :commit)
    assert {:ok, :ok} = Task.await(blocking, 25_000)
    assert {:ok, :taken} = Task.await(waiting, 25_000)
  end
end
