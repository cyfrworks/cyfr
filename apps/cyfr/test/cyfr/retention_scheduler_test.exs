# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RetentionSchedulerTest do
  @moduledoc """
  The retention cycle is the CYFR's: one claimant acts,
  a member that loses the claim stops where it stands, and the cursor it
  leaves on the row is what its successor carries on from.

  `job_claims` is shared, cross-node, node-global state that many test
  files write. Every case here takes a claim key of its own and measures
  the row it wrote, never a count of rows.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.JobClaims
  alias Arca.Schemas.JobClaim
  alias Cyfr.Instances.Gate
  alias Cyfr.RetentionScheduler

  @kind "retention"

  setup tags do
    # handle_continue(:first_run, ...) runs a cycle, which hits the DB
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok,
     key: "instance-retention-#{System.unique_integer([:positive])}",
     instance: Arca.Test.SuiteBoot.instance()}
  end

  describe "init/1" do
    test "starts with {:continue, :first_run} and no cycle running" do
      # In a process of its own: init subscribes its caller to the host
      # topic and traps its exits.
      assert {:ok, %{interval: _, running: running}, {:continue, :first_run}} =
               Task.await(Task.async(fn -> RetentionScheduler.init([]) end))

      assert running == %{}
    end
  end

  describe "handle_info/2" do
    test "handles unexpected messages gracefully" do
      state = %{interval: :timer.hours(6), running: %{}}
      assert {:noreply, ^state} = RetentionScheduler.handle_info(:unexpected, state)
    end
  end

  describe "the CYFR's claim" do
    test "two members on one sweep: one acts, and the loser can tell which case it is", %{
      key: key,
      instance: instance
    } do
      {:ok, held} = JobClaims.claim(instance, @kind, key, "member-a", 60_000)

      assert {:busy, "member-a"} =
               RetentionScheduler.cycle(instance, key: key, owner: "member-b")

      # Nothing is written under a claim this member never held: same
      # fence, same (absent) cursor.
      assert {:ok, untouched} = JobClaims.read(instance, @kind, key)
      assert untouched.fence == held.fence
      assert untouched.owner == "member-a"
      assert untouched.detail == nil
    end

    test "a tick on a member that holds no slot asks the store nothing", %{instance: instance} do
      :ok = Cyfr.Test.Lease.keep!(instance)
      :ok = Arca.ControlPlane.record(instance, :lost)

      state = %{interval: :timer.hours(999), running: %{}}

      assert {:noreply, ^state} =
               Arca.Test.QueryCounter.assert_queries(0, fn ->
                 RetentionScheduler.handle_info(:run_cleanup, state)
               end)

      assert {:error, :not_found} = JobClaims.read(instance, @kind, JobClaims.instance_key())
    end

    test "a cycle that completes releases the row and records that it finished", %{
      key: key,
      instance: instance
    } do
      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")

      refute summary.resumed
      assert "flush" in summary.steps
      assert "blobs" in summary.steps

      assert {:ok, done} = JobClaims.read(instance, @kind, key)
      assert done.owner == "member-a"
      refute JobClaims.live?(instance, done)
      assert %{"step" => nil} = Jason.decode!(done.detail)
    end

    test "the cycle reclaims the rate-window rows nobody claims any more", %{
      key: key,
      instance: instance
    } do
      # A bucket is whatever a caller names and admission names one per
      # client address, so the rows an athanor can open are as wide as the
      # addresses that reach it. This is the sweep that covers a tenant
      # which stopped claiming and left them behind.
      actor = Sanctum.Context.actor(Sanctum.TestContext.local())
      bucket = "retention-sweep-#{System.unique_integer([:positive])}"

      assert {:ok, _remaining} = Arca.RateWindows.claim(actor, bucket, 10, 1)
      assert rows(bucket) == 1

      # Two widths past its start, which is when the row decides nothing.
      # sleep-ok: two widths of the 1 ms rate window pass, after which the row decides nothing
      Process.sleep(10)

      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert "rates" in summary.steps
      assert rows(bucket) == 0
    end

    # A share's day counts are rows of its owner's athanor, one per person
    # it reaches and day: the cycle's own step sweeps them by age across
    # every athanor, after the rate windows, keeping the days the owner's
    # usage view can still ask for.
    test "the cycle sweeps share usage days past the kept window", %{
      key: key,
      instance: instance
    } do
      owner = Arca.Test.Shares.owner!()
      entry = Arca.Test.Shares.entry!(owner.actor)
      share = Arca.Test.Shares.share!(owner.actor, entry.id)

      today = DateTime.to_date(Arca.ServerMetaStorage.now!())
      kept = Arca.ShareUsage.kept_days()

      {2, _} =
        Arca.Repo.insert_all(
          Arca.Schemas.ShareUsage,
          for {who, days_ago} <- [{"usr_old", kept + 1}, {"usr_kept", kept}] do
            %{
              athanor_id: owner.athanor.id,
              share_id: share.id,
              user_id: who,
              day: Date.add(today, -days_ago),
              count: 1,
              updated_at: DateTime.utc_now()
            }
          end
        )

      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")

      assert ["rates", "share_usage"] =
               Enum.filter(summary.steps, &(&1 in ["rates", "share_usage"]))

      left =
        Arca.Repo.all(
          from(u in Arca.Schemas.ShareUsage,
            where: u.athanor_id == ^owner.athanor.id and u.share_id == ^share.id,
            select: u.user_id
          )
        )

      assert left == ["usr_kept"]
    end
  end

  describe "the cycle's ticket" do
    test "a cycle holds a ticket of its opening's gate until it ends, and its death returns it",
         %{key: key, instance: instance} do
      base = Gate.tickets(instance)

      # Finished: the ticket is back once the cycle has answered.
      assert {:ok, _summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert Gate.tickets(instance) == base

      # Held at its first query, the cycle holds one ticket more.
      hold_first_query!()
      test = self()

      cycle =
        spawn(fn ->
          Process.put(:retention_hold, test)
          RetentionScheduler.cycle(instance, key: key <> "-killed", owner: "member-a")
        end)

      assert_receive {:held, ^cycle}
      assert Gate.tickets(instance) == base + 1

      # Killed there, its ticket returns with it.
      Process.exit(cycle, :kill)

      Prima.Test.Wait.wait_until(
        fn -> Gate.tickets(instance) == base end,
        2_000,
        "the ticket back"
      )
    end

    test "a gate that is closing starts no cycle, and nothing is written", %{
      key: key,
      instance: instance
    } do
      hash = expired_session!(instance)

      gate_state!(instance, :closing)
      on_exit(fn -> gate_state!(instance, :open) end)

      assert {:error, :closing} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert {:error, :not_found} = JobClaims.read(instance, @kind, key)
      assert sessions(hash) == 1

      # The control: open again, the same cycle sweeps the session.
      gate_state!(instance, :open)
      assert {:ok, _summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert sessions(hash) == 0
    end

    test "an ended opening's cycle is refused :closed, and nothing is written", %{
      key: key,
      instance: instance
    } do
      ended = %{instance | activation: Prima.Instance.new_activation()}

      assert {:error, :closed} = RetentionScheduler.cycle(ended, key: key, owner: "member-a")
      assert {:error, :not_found} = JobClaims.read(instance, @kind, key)
    end
  end

  describe "the record of who used what" do
    # Days written straight into the record, of one athanor, so the
    # cycle's own step is what removes them.
    defp days!(days_ago) do
      today = Date.utc_today()

      rows =
        for n <- days_ago do
          %{
            athanor_id: "ath_retention",
            endpoint: "wrk_retention",
            boot: String.duplicate("a", 32),
            day: Date.add(today, -n),
            kind: "run",
            subject: "",
            rev: n + 1,
            shown: "run",
            name: nil,
            bytes: 0,
            mib_ms: 0,
            measured_ms: 0,
            peak_bytes: 0,
            cap: 0,
            machine: 0,
            either: 0
          }
        end

      {_count, _} = Arca.Repo.insert_all(Arca.Schemas.MemoryCounter, rows)
      :ok
    end

    defp days_left do
      today = Date.utc_today()

      from(c in Arca.Schemas.MemoryCounter, where: c.athanor_id == "ath_retention", select: c.day)
      |> Arca.Repo.all()
      |> Enum.map(&Date.diff(today, &1))
      |> Enum.sort()
    end

    test "with the setting at 90 the day 89 days back stays and the day 90 back goes",
         %{key: key, instance: instance} do
      Cyfr.Test.Settings.put("memory_retention_days", 90)
      days!([0, 89, 90, 400])

      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert "memory" in summary.steps
      assert days_left() == [0, 89]
    end

    test "with the setting at 1 today stays and every day before it goes", %{
      key: key,
      instance: instance
    } do
      Cyfr.Test.Settings.put("memory_retention_days", 1)
      days!([0, 1, 2])

      assert {:ok, _summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert days_left() == [0]
    end
  end

  describe "the host's decisions" do
    setup do
      Cyfr.Test.Settings.put("decision_retention_days", 30)
    end

    test "the cycle purges the rows without a tenant past the host's days, under its claim",
         %{key: key, instance: instance} do
      decision = fn days_ago, admission ->
        Prima.Decision.new(
          call_id: "call_host_#{System.unique_integer([:positive])}",
          plane: :external,
          admission: admission,
          refusal_class: if(admission == :refused, do: :unauthenticated),
          inserted_at:
            DateTime.utc_now()
            |> DateTime.add(-days_ago * 86_400, :second)
            |> DateTime.truncate(:microsecond)
        )
      end

      actor = Sanctum.Context.actor(Sanctum.TestContext.local())
      old_host = decision.(40, :refused)
      recent_host = decision.(10, :refused)
      old_tenant = decision.(40, :admitted)
      :ok = Arca.DecisionLog.append(instance, old_host)
      :ok = Arca.DecisionLog.append(instance, recent_host)
      :ok = Arca.DecisionLog.append(actor, old_tenant)

      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert "decisions_global" in summary.steps

      admin = %{Prima.Actor.system(instance) | platform_admin: true}
      assert {:error, :not_found} = Arca.DecisionLog.get_global(admin, old_host.call_id)
      assert {:ok, _} = Arca.DecisionLog.get_global(admin, recent_host.call_id)
      # An athanor's decisions are its own policy's (90 days by default), never the host's.
      assert {:ok, _} = Arca.DecisionLog.get(actor, old_tenant.call_id)
    end

    test "a member without the claim runs no host decision purge", %{
      key: key,
      instance: instance
    } do
      old_host =
        Prima.Decision.new(
          call_id: "call_host_#{System.unique_integer([:positive])}",
          plane: :external,
          admission: :refused,
          refusal_class: :unauthenticated,
          inserted_at:
            DateTime.utc_now()
            |> DateTime.add(-40 * 86_400, :second)
            |> DateTime.truncate(:microsecond)
        )

      :ok = Arca.DecisionLog.append(instance, old_host)
      {:ok, _held} = JobClaims.claim(instance, @kind, key, "member-a", 60_000)

      assert {:busy, "member-a"} = RetentionScheduler.cycle(instance, key: key, owner: "member-b")

      admin = %{Prima.Actor.system(instance) | platform_admin: true}
      assert {:ok, _} = Arca.DecisionLog.get_global(admin, old_host.call_id)
    end
  end

  describe "the webhook deliveries" do
    test "the sweep keeps a claim inside the idempotency window and drops one past it", %{
      instance: instance
    } do
      ctx = Sanctum.TestContext.local()
      Sanctum.Test.EntryHelpers.register_test_entry("handler", "1.0.0", "r", %{})
      profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.handler")

      {:ok, %{slug: slug}} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: "retention-#{System.unique_integer([:positive])}",
          target_ref: "r:local.handler",
          function: "api#run",
          profile_id: profile,
          idempotency_key_header: "X-Cyfr-Delivery"
        })

      {:ok, hook} = Arca.WebhookStorage.get_by_slug(instance, slug)
      assert :fresh = Arca.WebhookDeliveryStorage.record(instance, hook.id, "evt-old")

      two_hours_ago =
        DateTime.utc_now() |> DateTime.add(-7_200, :second) |> DateTime.truncate(:microsecond)

      from(d in Arca.Schemas.WebhookDelivery, where: d.webhook_id == ^hook.id)
      |> Arca.Repo.update_all(set: [first_seen_at: two_hours_ago])

      Cyfr.Test.Settings.put("webhook_idempotency_ttl_seconds", 10_800)
      cycle_key = "instance-retention-#{System.unique_integer([:positive])}"

      assert {:ok, _summary} =
               RetentionScheduler.cycle(instance, key: cycle_key, owner: "member-a")

      assert {:duplicate, _} = Arca.WebhookDeliveryStorage.record(instance, hook.id, "evt-old")

      Cyfr.Test.Settings.put("webhook_idempotency_ttl_seconds", 3_600)
      cycle_key = "instance-retention-#{System.unique_integer([:positive])}"

      assert {:ok, summary} =
               RetentionScheduler.cycle(instance, key: cycle_key, owner: "member-a")

      assert "webhooks" in summary.steps
      assert :fresh = Arca.WebhookDeliveryStorage.record(instance, hook.id, "evt-old")
    end
  end

  describe "losing the claim mid-cycle" do
    test "a lapse stops the cycle and still records the cursor a successor inherits", %{
      key: key,
      instance: instance
    } do
      first = List.first(active_ids())

      # The lease runs out under the walk, with nobody taking the row:
      # the write that expires it touches no fence, so the row still reads
      # this member at the fence it holds — which is what `:lapsed` means.
      expire_on_first_athanor(key)

      assert {:stopped, :lapsed, summary} =
               RetentionScheduler.cycle(instance, key: key, owner: "member-a", renew_ms: 0)

      # It stopped where it stood rather than finishing under a lease it
      # no longer held.
      refute "sessions" in summary.steps
      assert summary.athanors == [first]

      # Recording is an act of evidence, so it lands lease or no lease.
      assert {:ok, row} = JobClaims.read(instance, @kind, key)
      assert row.owner == "member-a"
      assert %{"step" => "retention", "athanor" => ^first} = Jason.decode!(row.detail)
    end

    test "a reopening under the walk stops the cycle: it acts for the opening it began in alone",
         %{key: key, instance: instance} do
      first = List.first(active_ids())

      # Another activation of this CYFR holds the lease from the first
      # athanor on. No renewal falls due before the next athanor, so what
      # stops the walk is the cycle asking whether its own still acts.
      on_first_athanor(&Cyfr.Test.Lease.held_by_another!/0)

      assert {:stopped, :not_held, summary} = RetentionScheduler.cycle(instance, key: key)
      refute "sessions" in summary.steps
      assert summary.athanors == [first]
    end

    test "a claim a peer took stops the cycle, and the loser writes nothing more", %{
      key: key,
      instance: instance
    } do
      steal_on_first_athanor(key, "member-b")

      assert {:stopped, :taken, summary} =
               RetentionScheduler.cycle(instance, key: key, owner: "member-a", renew_ms: 0)

      refute "sessions" in summary.steps

      assert {:ok, row} = JobClaims.read(instance, @kind, key)
      assert row.owner == "member-b"
      assert JobClaims.live?(instance, row)

      # The cursor on the peer's row is the one the loser wrote while it
      # still held the claim — the athanor it finished afterwards never
      # landed. Nothing issued under the old claim reaches the row.
      assert %{"step" => "retention", "athanor" => nil} = Jason.decode!(row.detail)
    end

    test "the successor resumes from the cursor rather than restarting or skipping", %{
      key: key,
      instance: instance
    } do
      active = active_ids()
      assert length(active) > 1, "this case needs more than one active athanor to resume inside"

      cursor_at = Enum.at(active, div(length(active), 2) - 1)
      left = Enum.filter(active, &(&1 > cursor_at))

      # A predecessor that reached `cursor_at` and then lapsed. The
      # takeover leaves `detail` exactly as it found it.
      {:ok, lapsing} = JobClaims.claim(instance, @kind, key, "member-a", 1)

      {:ok, _} =
        JobClaims.record(
          instance,
          lapsing,
          Jason.encode!(%{
            "cycle" => DateTime.to_iso8601(Arca.ServerMetaStorage.now!()),
            "step" => "retention",
            "athanor" => cursor_at
          })
        )

      # sleep-ok: the 1 ms claim lapses, so the cycle finds the recorded cycle to resume
      Process.sleep(10)

      assert {:ok, summary} =
               RetentionScheduler.cycle(
                 instance,
                 key: key,
                 owner: "member-b",
                 renew_ms: 0,
                 interval: :timer.hours(1)
               )

      assert summary.resumed
      # Neither restarted (the steps before the cursor are not repeated,
      # nor the athanors already swept) nor skipped (every athanor after
      # the cursor is).
      refute "flush" in summary.steps
      refute cursor_at in summary.athanors
      assert summary.athanors == left
      assert "sessions" in summary.steps
    end

    test "a cycle older than the tick interval is due again, not resumed", %{
      key: key,
      instance: instance
    } do
      {:ok, stale} = JobClaims.claim(instance, @kind, key, "member-a", 1)

      {:ok, _} =
        JobClaims.record(
          instance,
          stale,
          Jason.encode!(%{
            "cycle" =>
              Arca.ServerMetaStorage.now!()
              |> DateTime.add(-2, :hour)
              |> DateTime.to_iso8601(),
            "step" => "retention",
            "athanor" => List.first(active_ids())
          })
        )

      # sleep-ok: the 1 ms claim lapses, so the cycle finds the stale cycle to judge
      Process.sleep(10)

      assert {:ok, summary} =
               RetentionScheduler.cycle(
                 instance,
                 key: key,
                 owner: "member-b",
                 renew_ms: 0,
                 interval: :timer.minutes(30)
               )

      refute summary.resumed
      assert "flush" in summary.steps
      assert summary.athanors == active_ids()
    end
  end

  describe "a CYFR that closes during its flush" do
    # B's sink is held still, so B's flush waits there while B closes; the
    # close ends the sink, and the flush answers closed.
    test "stops that CYFR's cycle, answered closed, and the next CYFR's cycle runs whole",
         %{key: key, instance: instance} = tags do
      b = Cyfr.Test.Instances.open_b!()
      _owner = Arca.Test.Sandbox.owner!(b, tags)
      sink = Arca.Instance.whereis(b, Arca.RecordSink)
      :ok = :sys.suspend(sink)

      cycle = Task.async(fn -> RetentionScheduler.cycle(b, key: key, owner: "member-a") end)

      Prima.Test.Wait.wait_until(
        fn -> flush_waiting?(sink) end,
        5_000,
        "B's flush waiting at its sink"
      )

      {:ok, owner, _footprint} = Cyfr.Instances.Registry.lookup({:owner, b.id})
      :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)

      assert {:stopped, :closed, %{steps: []}} = Task.await(cycle, 30_000)

      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
      assert "flush" in summary.steps
    end
  end

  defp flush_waiting?(sink) do
    {:messages, messages} = Process.info(sink, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, :flush}, &1))
  end

  describe "an opening that has not been declared open" do
    test "a tick of a reopening that holds the lease before its checks pass claims nothing and sweeps nothing",
         %{instance: instance} do
      test = self()
      on_first_athanor(fn -> send(test, :swept) end)
      before = JobClaims.read(instance, @kind, JobClaims.instance_key())

      # The lease is the open opening's own, and its checks have not all
      # passed: it holds the row and does not act yet.
      open = Cyfr.Test.Lease.held_undeclared!(instance)
      assert Arca.ControlPlane.held?(instance)
      assert Arca.ControlPlane.owner(instance) == :none

      state = %{interval: :timer.hours(999), running: %{}}
      assert {:noreply, ^state} = RetentionScheduler.handle_info(:run_cleanup, state)

      assert JobClaims.read(instance, @kind, JobClaims.instance_key()) == before
      refute_received :swept
      assert {:ok, %{owner: ^open}} = Arca.ControlPlane.held(instance)
    end
  end

  describe "the athanors it walks" do
    test "an athanor archived after the list was read is passed over, and its rows freeze", %{
      key: key,
      instance: instance
    } do
      # Ids minted in one millisecond are not ordered, so the walk's order
      # is read off them rather than assumed from the creation order.
      [first, archived] = Enum.sort_by([athanor!("walked"), athanor!("archived")], & &1.id)

      for athanor <- [first, archived] do
        over_limit!(athanor.id)
      end

      # Archived while the walk is on an earlier athanor: after the list of
      # active athanors was read, before the walk reaches this one.
      on_first_athanor(fn ->
        Sanctum.TestContext.archive!(archived.id)
      end)

      assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")

      refute archived.id in summary.athanors
      assert first.id in summary.athanors
      assert executions(archived.id) == 3
      assert executions(first.id) == 1
    end

    test "an athanor whose settings are corrupt is logged against it, and the walk goes on", %{
      key: key,
      instance: instance
    } do
      [corrupt, next] = Enum.sort_by([athanor!("corrupt"), athanor!("next")], & &1.id)

      over_limit!(corrupt.id)
      over_limit!(next.id)

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.RetentionSettings, where: r.athanor_id == ^corrupt.id),
          set: [settings: "not valid json {{{"]
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")
          assert corrupt.id in summary.athanors
          assert next.id in summary.athanors
        end)

      assert log =~ "Retention skipped: :corrupt"
      assert log =~ "athanor_id=#{corrupt.id}"
      assert executions(corrupt.id) == 3
      assert executions(next.id) == 1
    end
  end

  describe "the account head sweep" do
    test "runs after the session sweep, and keeps sweeping while a batch of heads fills",
         %{key: key, instance: instance} do
      # One more head cached for no one here than one batch of the sweep
      # takes, each verified longer ago than a sign-in request lives.
      heads = orphan_heads!(501)

      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, summary} = RetentionScheduler.cycle(instance, key: key, owner: "member-a")

          assert ["sessions", "heads"] =
                   Enum.filter(summary.steps, &(&1 in ["sessions", "heads"]))
        end)

      Logger.configure(level: previous)

      # A first batch filled, so a second one ran: every one of this test's
      # heads is gone. The count the sweep logs also takes any head another
      # test left cached for no one, so it is read as at least this test's.
      assert Arca.Repo.aggregate(
               from(h in Arca.Schemas.DirectoryHead, where: h.identifier in ^heads),
               :count
             ) == 0

      assert [_line, removed] =
               Regex.run(~r/Removed (\d+) cached account head\(s\) no one here holds/, log)

      assert String.to_integer(removed) >= 501
    end
  end

  # `n` heads cached for identifiers no person or invitation here names,
  # each last verified twice a sign-in request's lifetime ago.
  defp orphan_heads!(n) do
    now = Arca.ServerMetaStorage.now!()
    verified_at = DateTime.add(now, -2 * Prima.SignIn.lifetime_ms(), :millisecond)
    batch = System.unique_integer([:positive])

    rows =
      for i <- 1..n do
        epoch = Prima.Digest.sha256("orphan-#{batch}-#{i}")

        %{
          identifier: "per_" <> Prima.Digest.sha256_hex("orphan-#{batch}-#{i}"),
          genesis: "genesis-bytes",
          directory_url: "https://dir.example",
          head_hash: epoch,
          state: "{}",
          keys_added: "{}",
          verified_at: verified_at,
          revision: 1,
          inserted_at: now,
          updated_at: now
        }
      end

    {^n, _} = Arca.Repo.insert_all(Arca.Schemas.DirectoryHead, rows)
    Enum.map(rows, & &1.identifier)
  end

  defp athanor!(name) do
    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create(Arca.Test.SuiteBoot.instance(), %{
        name: name,
        slug: "#{name}-#{System.unique_integer([:positive])}",
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        created_by: "test"
      })

    athanor
  end

  # Three finished executions in an athanor whose settings keep one.
  defp over_limit!(athanor_id) do
    actor = %Prima.Actor{
      instance: Arca.Test.SuiteBoot.instance(),
      athanor_id: athanor_id,
      user_id: "usr_retention"
    }

    {:ok, _} =
      Arca.Retention.set_settings(actor, %{"executions" => 1, "execution_days" => 10_000})

    for i <- 1..3 do
      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "#{athanor_id}_exec_#{i}",
          request_id: "req_retention",
          user_id: actor.user_id,
          athanor_id: athanor_id,
          reference: "r:local.test:0.1.0",
          function: "api#run",
          started_at: DateTime.add(DateTime.utc_now(), -i, :minute),
          status: "completed"
        })
    end

    :ok
  end

  defp executions(athanor_id),
    do:
      length(
        Arca.Execution.list(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
          limit: 100
        )
      )

  defp active_ids,
    do:
      Arca.Test.SuiteBoot.instance()
      |> Sanctum.Tenancy.Athanors.list_active()
      |> Enum.map(& &1.id)
      |> Enum.sort()

  # This case's own bucket, counted rather than the table's size: the
  # rate windows are CYFR-wide rows other files write too.
  defp rows(bucket),
    do:
      Arca.Repo.aggregate(from(w in Arca.Schemas.RateWindow, where: w.bucket == ^bucket), :count)

  # The gate of `instance`'s opening put in `state`, from inside its own
  # process, which alone may change the value it registers. The gate has
  # no call that turns it `:closing` and back (the close's own is not
  # built here).
  defp gate_state!(%Prima.Instance{id: id, activation: activation}, state) do
    {:ok, pid, _value} = Cyfr.Instances.Registry.lookup({:gate, id})

    :sys.replace_state(pid, fn gate ->
      {_new, _old} =
        Registry.update_value(Cyfr.Instances.Registry, {:gate, id}, fn _ ->
          {activation, state}
        end)

      %{gate | state: state}
    end)

    :ok
  end

  # An expired session of the suite's CYFR, which the cycle's `sessions`
  # step sweeps. Answers its token's hash.
  defp expired_session!(instance) do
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

    hash
  end

  defp sessions(hash),
    do: Arca.Repo.aggregate(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash), :count)

  # Holds the first query of a process that put `:retention_hold` (the
  # test's pid) in its dictionary: it tells the test `{:held, pid}` and
  # waits there until it is killed.
  defp hold_first_query! do
    handler = "retention-hold-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.hold/4, nil)
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  @doc false
  def hold(_event, _measurements, _metadata, _config) do
    case Process.delete(:retention_hold) do
      nil ->
        :ok

      test ->
        send(test, {:held, self()})

        # Bounded, so a case that fails before its kill leaves no process
        # behind for good.
        receive do
          :never -> :ok
        after
          30_000 -> :ok
        end
    end
  end

  # `[:cyfr, :storage_gc, :sweep]` fires inside the staged-revision
  # retention kind, synchronously in the sweeping process, once per
  # athanor. It is the observable event this member reaching its first
  # athanor produces, so what these hooks do to the row lands before the
  # renew that follows that athanor — no sleeping on a race.
  defp on_first_athanor(fun) do
    handler = "retention-claim-#{System.unique_integer([:positive])}"
    once = :counters.new(1, [:atomics])

    :telemetry.attach(
      handler,
      [:cyfr, :storage_gc, :sweep],
      fn _event, _measurements, _metadata, _config ->
        if :counters.get(once, 1) == 0 do
          :counters.add(once, 1, 1)
          fun.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  # Time passing under the holder: the lease runs out and no fence moves,
  # so the row still reads the holder at the fence it carries.
  defp expire_on_first_athanor(key) do
    on_first_athanor(fn ->
      Arca.Repo.update_all(
        from(c in JobClaim, where: c.kind == ^@kind and c.key == ^key),
        set: [lease_until: DateTime.add(Arca.ServerMetaStorage.now!(), -1, :second)]
      )
    end)
  end

  # The same lapse, and then a peer that takes the row.
  defp steal_on_first_athanor(key, peer) do
    on_first_athanor(fn ->
      Arca.Repo.update_all(
        from(c in JobClaim, where: c.kind == ^@kind and c.key == ^key),
        set: [lease_until: DateTime.add(Arca.ServerMetaStorage.now!(), -1, :second)]
      )

      {:ok, _} = JobClaims.claim(Arca.Test.SuiteBoot.instance(), @kind, key, peer, 60_000)
    end)
  end
end
