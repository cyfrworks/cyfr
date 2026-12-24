# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.TenantIsolationTest do
  use ExUnit.Case, async: false

  alias Sanctum.TestContext

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "tenant_test_#{:rand.uniform(100_000)}")
    File.mkdir_p!(test_dir)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    on_exit(fn ->
      File.rm_rf!(test_dir)
    end)

    :ok
  end

  # ============================================================================
  # EntryStorage Isolation
  # ============================================================================

  describe "EntryStorage tenant isolation" do
    test "create as A, B cannot see" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      attrs = %{
        id: "ent_tenant_test_1",
        name: "tenant-widget",
        version: "1.0.0",
        kind: "r",
        description: "A's widget",
        tags: "[]",
        digest: "sha256:aaa",
        release_digest: "sha256:release_aaa",
        size: 100,
        exports: "[]",
        manifest: nil,
        publisher: "local",
        publisher_id: ctx_a.user_id,
        athanor_id: ctx_a.athanor_id,
        source: "oci",
        signature_verified: false,
        signer_identity: nil,
        signer_issuer: nil,
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }

      {:ok, _} = Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx_a), attrs)

      # A can see it
      {:ok, entry} =
        Arca.EntryStorage.get_entry(
          Sanctum.Context.actor(ctx_a),
          "tenant-widget",
          "1.0.0",
          nil,
          "r"
        )

      assert entry.name == "tenant-widget"

      # B cannot see it
      {:error, :not_found} =
        Arca.EntryStorage.get_entry(
          Sanctum.Context.actor(ctx_b),
          "tenant-widget",
          "1.0.0",
          nil,
          "r"
        )

      # list_entries for A includes it
      {:ok, a_list} = Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx_a))
      assert Enum.any?(a_list, &(&1.name == "tenant-widget"))

      # list_entries for B does NOT include it
      {:ok, b_list} = Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx_b))
      refute Enum.any?(b_list, &(&1.name == "tenant-widget"))
    end

    test "exists? respects tenant boundary" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      attrs = %{
        id: "ent_exists_test",
        name: "exists-widget",
        version: "1.0.0",
        kind: "r",
        description: "exists check",
        tags: "[]",
        digest: "sha256:ccc",
        release_digest: "sha256:release_ccc",
        size: 100,
        exports: "[]",
        manifest: nil,
        publisher: "local",
        publisher_id: ctx_a.user_id,
        athanor_id: ctx_a.athanor_id,
        source: "oci",
        signature_verified: false,
        signer_identity: nil,
        signer_issuer: nil,
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }

      {:ok, _} = Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx_a), attrs)

      assert Arca.EntryStorage.exists?(
               Sanctum.Context.actor(ctx_a),
               "exists-widget",
               "1.0.0",
               nil,
               "r"
             )

      refute Arca.EntryStorage.exists?(
               Sanctum.Context.actor(ctx_b),
               "exists-widget",
               "1.0.0",
               nil,
               "r"
             )
    end

    test "delete respects tenant boundary" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      attrs = %{
        id: "ent_delete_test",
        name: "delete-widget",
        version: "1.0.0",
        kind: "r",
        description: "delete check",
        tags: "[]",
        digest: "sha256:ddd",
        release_digest: "sha256:release_ddd",
        size: 100,
        exports: "[]",
        manifest: nil,
        publisher: "local",
        publisher_id: ctx_a.user_id,
        athanor_id: ctx_a.athanor_id,
        source: "oci",
        signature_verified: false,
        signer_identity: nil,
        signer_issuer: nil,
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }

      {:ok, _} = Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx_a), attrs)

      # B tries to delete — should not affect A's entry
      Arca.EntryStorage.delete_entry(
        Sanctum.Context.actor(ctx_b),
        "delete-widget",
        "1.0.0",
        nil,
        "r"
      )

      # A can still see it
      assert Arca.EntryStorage.exists?(
               Sanctum.Context.actor(ctx_a),
               "delete-widget",
               "1.0.0",
               nil,
               "r"
             )
    end
  end

  # ============================================================================
  # Execution Isolation
  # ============================================================================

  describe "Execution get_tenant/2 tenant isolation" do
    test "cross-tenant get returns nil" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "exec_cross_a",
          reference: "r:local.test:0.1.0",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running"
        })

      # A can get their own execution
      assert %{id: "exec_cross_a"} =
               Arca.Execution.get_tenant(Sanctum.Context.actor(ctx_a), "exec_cross_a")

      # B cannot get A's execution
      assert nil == Arca.Execution.get_tenant(Sanctum.Context.actor(ctx_b), "exec_cross_a")
    end

    test "platform scope bypasses tenant check" do
      {ctx_a, _ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "exec_platform_test",
          reference: "r:local.test:0.1.0",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running"
        })

      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: "platform_admin",
          permissions: [:*],
          auth_method: :session,
          namespace: "testns"
        )

      assert %{id: "exec_platform_test"} =
               Arca.Execution.get_tenant(
                 Sanctum.Context.actor(platform_ctx),
                 "exec_platform_test"
               )
    end
  end

  describe "Execution tenant filtering" do
    test "list filters by athanor_id" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "exec_tenant_a",
          reference: "r:local.test:0.1.0",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running"
        })

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "exec_tenant_b",
          reference: "r:local.test:0.1.0",
          user_id: ctx_b.user_id,
          athanor_id: ctx_b.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running"
        })

      # Query with A's tenant filters
      a_results = Arca.Execution.list(Arca.Test.Actor.in_athanor(ctx_a.athanor_id), [])
      assert length(a_results) == 1
      assert hd(a_results).id == "exec_tenant_a"

      # Query with B's tenant filters
      b_results = Arca.Execution.list(Arca.Test.Actor.in_athanor(ctx_b.athanor_id), [])
      assert length(b_results) == 1
      assert hd(b_results).id == "exec_tenant_b"
    end
  end

  # ============================================================================
  # CronSchedule Isolation
  # ============================================================================

  describe "CronSchedule tenant isolation" do
    test "list scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.CronSchedule.create(Sanctum.Context.actor(ctx_a), %{
          user_id: ctx_a.user_id,
          set_by: "person",
          name: "sched-a",
          cron_expression: "*/5 * * * *",
          reference: "r:local.test:0.1.0",
          resolved_reference: "r:local.test:0.1.0",
          athanor_id: ctx_a.athanor_id,
          cap: 1_000
        })

      {:ok, _} =
        Arca.CronSchedule.create(Sanctum.Context.actor(ctx_b), %{
          user_id: ctx_b.user_id,
          set_by: "person",
          name: "sched-b",
          cron_expression: "*/10 * * * *",
          reference: "r:local.test:0.1.0",
          resolved_reference: "r:local.test:0.1.0",
          athanor_id: ctx_b.athanor_id,
          cap: 1_000
        })

      {:ok, a_schedules} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx_a))
      assert length(a_schedules) == 1
      assert hd(a_schedules).name == "sched-a"

      {:ok, b_schedules} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx_b))
      assert length(b_schedules) == 1
      assert hd(b_schedules).name == "sched-b"
    end

    test "count_active scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.CronSchedule.create(Sanctum.Context.actor(ctx_a), %{
          user_id: ctx_a.user_id,
          set_by: "person",
          name: "count-sched-a",
          cron_expression: "*/5 * * * *",
          reference: "r:local.test:0.1.0",
          resolved_reference: "r:local.test:0.1.0",
          athanor_id: ctx_a.athanor_id,
          cap: 1_000
        })

      assert Arca.Test.CronSlots.occupied(Sanctum.Context.actor(ctx_a), "schedule") == {:ok, 1}
      assert Arca.Test.CronSlots.occupied(Sanctum.Context.actor(ctx_b), "schedule") == {:ok, 0}
    end

    test "get_by_id_or_name scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, sched} =
        Arca.CronSchedule.create(Sanctum.Context.actor(ctx_a), %{
          user_id: ctx_a.user_id,
          set_by: "person",
          name: "get-sched-a",
          cron_expression: "*/5 * * * *",
          reference: "r:local.test:0.1.0",
          resolved_reference: "r:local.test:0.1.0",
          athanor_id: ctx_a.athanor_id,
          cap: 1_000
        })

      # A can find by name
      assert {:ok, _} =
               Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx_a), "get-sched-a")

      # B cannot find A's schedule even by ID
      assert Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx_b), sched.id) ==
               {:error, :not_found}
    end
  end

  # ============================================================================
  # Entry ID Collision (1a)
  # ============================================================================

  describe "Entry ID includes tenant fields" do
    test "two tenants registering the same entry get different IDs" do
      {ctx_a, ctx_b} = TestContext.two_contexts()
      now = DateTime.utc_now()

      attrs_a = %{
        id: make_entry_id("local", "shared-tool", "1.0.0", "r", ctx_a),
        name: "shared-tool",
        version: "1.0.0",
        kind: "r",
        description: "Same entry, tenant A",
        tags: "[]",
        digest: "sha256:same_digest",
        release_digest: "sha256:release_same_digest",
        size: 100,
        exports: "[]",
        manifest: nil,
        publisher: "local",
        publisher_id: ctx_a.user_id,
        athanor_id: ctx_a.athanor_id,
        source: "oci",
        signature_verified: false,
        signer_identity: nil,
        signer_issuer: nil,
        inserted_at: now,
        updated_at: now
      }

      attrs_b = %{
        id: make_entry_id("local", "shared-tool", "1.0.0", "r", ctx_b),
        name: "shared-tool",
        version: "1.0.0",
        kind: "r",
        description: "Same entry, tenant B",
        tags: "[]",
        digest: "sha256:same_digest",
        release_digest: "sha256:release_same_digest",
        size: 100,
        exports: "[]",
        manifest: nil,
        publisher: "local",
        publisher_id: ctx_b.user_id,
        athanor_id: ctx_b.athanor_id,
        source: "oci",
        signature_verified: false,
        signer_identity: nil,
        signer_issuer: nil,
        inserted_at: now,
        updated_at: now
      }

      # IDs must differ
      assert attrs_a.id != attrs_b.id

      # Both rows survive in the database
      {:ok, _} = Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx_a), attrs_a)
      {:ok, _} = Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx_b), attrs_b)

      {:ok, entry_a} =
        Arca.EntryStorage.get_entry(
          Sanctum.Context.actor(ctx_a),
          "shared-tool",
          "1.0.0",
          nil,
          "r"
        )

      {:ok, entry_b} =
        Arca.EntryStorage.get_entry(
          Sanctum.Context.actor(ctx_b),
          "shared-tool",
          "1.0.0",
          nil,
          "r"
        )

      assert entry_a.description == "Same entry, tenant A"
      assert entry_b.description == "Same entry, tenant B"
      assert entry_a.id != entry_b.id
    end
  end

  # ============================================================================
  # Call Log Retention Isolation (1d)
  # ============================================================================

  describe "call log retention tenant isolation" do
    test "cleanup for one tenant doesn't affect another" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      old_time = DateTime.utc_now() |> DateTime.add(-60 * 86_400, :second)

      # Insert old log for tenant A
      {:ok, _} =
        seed_log(%{
          id: "log_tenant_a",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: old_time,
          status: "success",
          tool: "test",
          action: "run"
        })

      # Insert old log for tenant B
      {:ok, _} =
        seed_log(%{
          id: "log_tenant_b",
          user_id: ctx_b.user_id,
          athanor_id: ctx_b.athanor_id,
          timestamp: old_time,
          status: "success",
          tool: "test",
          action: "run"
        })

      # Cleanup for tenant A with 1-day retention
      assert {:ok, 1} =
               Arca.Retention.cleanup(Sanctum.Context.actor(ctx_a), "call_log_days", value: 1)

      # Tenant A's log is gone
      assert Arca.Repo.get(Arca.Schemas.CallLog, "log_tenant_a") == nil

      # Tenant B's log survives
      assert Arca.Repo.get(Arca.Schemas.CallLog, "log_tenant_b") != nil
    end

    test "dry_run scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      old_time = DateTime.utc_now() |> DateTime.add(-60 * 86_400, :second)

      {:ok, _} =
        seed_log(%{
          id: "log_dry_a",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: old_time,
          status: "success"
        })

      {:ok, _} =
        seed_log(%{
          id: "log_dry_b",
          user_id: ctx_b.user_id,
          athanor_id: ctx_b.athanor_id,
          timestamp: old_time,
          status: "success"
        })

      assert {:ok, 1} =
               Arca.Retention.cleanup(Sanctum.Context.actor(ctx_a), "call_log_days",
                 value: 1,
                 dry_run: true
               )

      assert {:ok, 1} =
               Arca.Retention.cleanup(Sanctum.Context.actor(ctx_b), "call_log_days",
                 value: 1,
                 dry_run: true
               )
    end
  end

  # ============================================================================
  # Policy Log Retention Isolation
  # ============================================================================

  describe "policy log retention tenant isolation" do
    test "a dry run counts and a cleanup deletes only the actor's own expired rows" do
      {ctx_a, ctx_b} = TestContext.two_contexts()
      old = DateTime.add(DateTime.utc_now(), -60 * 86_400, :second)
      recent = DateTime.utc_now()

      for {id, ctx, timestamp} <- [
            {"policy_old_a", ctx_a, old},
            {"policy_recent_a", ctx_a, recent},
            {"policy_old_b", ctx_b, old}
          ] do
        {:ok, _} =
          Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
            id: id,
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            timestamp: timestamp,
            event_type: "decision"
          })
      end

      present = fn ->
        for id <- ["policy_old_a", "policy_recent_a", "policy_old_b"],
            Arca.Repo.get(Arca.Schemas.PolicyLog, id) != nil,
            do: id
      end

      actor_a = Sanctum.Context.actor(ctx_a)

      assert {:ok, 1} =
               Arca.Retention.cleanup(actor_a, "policy_log_days", value: 1, dry_run: true)

      assert present.() == ["policy_old_a", "policy_recent_a", "policy_old_b"]

      assert {:ok, 1} = Arca.Retention.cleanup(actor_a, "policy_log_days", value: 1)
      assert present.() == ["policy_recent_a", "policy_old_b"]
    end
  end

  # ============================================================================
  # Execution Retention Tenant Isolation (Tier 1a)
  # ============================================================================

  describe "Execution retention tenant isolation" do
    test "cleanup for one tenant doesn't affect another" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      # Create 5 executions for each tenant
      for i <- 1..5 do
        {:ok, _} =
          Arca.Test.Writers.record_start(%{
            id: "ret_a_#{i}",
            reference: "r:local.test:0.1.0",
            user_id: ctx_a.user_id,
            athanor_id: ctx_a.athanor_id,
            function: "api#run",
            started_at: DateTime.utc_now() |> DateTime.add(-i * 60, :second),
            status: "completed"
          })

        {:ok, _} =
          Arca.Test.Writers.record_start(%{
            id: "ret_b_#{i}",
            reference: "r:local.test:0.1.0",
            user_id: ctx_b.user_id,
            athanor_id: ctx_b.athanor_id,
            function: "api#run",
            started_at: DateTime.utc_now() |> DateTime.add(-i * 60, :second),
            status: "completed"
          })
      end

      # Cleanup tenant A, keeping 2
      {:ok, count} = Arca.Retention.cleanup(Sanctum.Context.actor(ctx_a), "executions", value: 2)
      assert count == 3

      # Tenant A has 2
      a_results =
        Arca.Execution.list(Arca.Test.Actor.in_athanor(ctx_a.athanor_id), limit: 100)

      assert length(a_results) == 2

      # Tenant B still has 5
      b_results =
        Arca.Execution.list(Arca.Test.Actor.in_athanor(ctx_b.athanor_id), limit: 100)

      assert length(b_results) == 5
    end

    test "execution cleanup scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      for i <- 1..4 do
        {:ok, _} =
          Arca.Test.Writers.record_start(%{
            id: "all_a_#{i}",
            reference: "r:local.test:0.1.0",
            user_id: ctx_a.user_id,
            athanor_id: ctx_a.athanor_id,
            function: "api#run",
            started_at: DateTime.utc_now() |> DateTime.add(-i * 60, :second),
            status: "completed"
          })

        {:ok, _} =
          Arca.Test.Writers.record_start(%{
            id: "all_b_#{i}",
            reference: "r:local.test:0.1.0",
            user_id: ctx_b.user_id,
            athanor_id: ctx_b.athanor_id,
            function: "api#run",
            started_at: DateTime.utc_now() |> DateTime.add(-i * 60, :second),
            status: "completed"
          })
      end

      # Cleanup scoped to tenant A — retention is per-athanor.
      assert {:ok, 3} =
               Arca.Retention.cleanup(Sanctum.Context.actor(ctx_a), "executions", value: 1)

      # Tenant B unaffected
      b_results =
        Arca.Execution.list(Arca.Test.Actor.in_athanor(ctx_b.athanor_id), limit: 100)

      assert length(b_results) == 4
    end

    test "dry_run scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      for i <- 1..3 do
        {:ok, _} =
          Arca.Test.Writers.record_start(%{
            id: "dry_a_#{i}",
            reference: "r:local.test:0.1.0",
            user_id: ctx_a.user_id,
            athanor_id: ctx_a.athanor_id,
            function: "api#run",
            started_at: DateTime.utc_now() |> DateTime.add(-i * 60, :second),
            status: "completed"
          })

        {:ok, _} =
          Arca.Test.Writers.record_start(%{
            id: "dry_b_#{i}",
            reference: "r:local.test:0.1.0",
            user_id: ctx_b.user_id,
            athanor_id: ctx_b.athanor_id,
            function: "api#run",
            started_at: DateTime.utc_now() |> DateTime.add(-i * 60, :second),
            status: "completed"
          })
      end

      assert {:ok, 2} =
               Arca.Retention.cleanup(Sanctum.Context.actor(ctx_a), "executions",
                 value: 1,
                 dry_run: true
               )

      # All records still exist
      all_a = Arca.Execution.list(Arca.Test.Actor.in_athanor(ctx_a.athanor_id), limit: 100)
      assert length(all_a) == 3
    end
  end

  # ============================================================================
  # CallLog Tenant Isolation
  # ============================================================================

  describe "CallLog.get_tenant/2 tenant isolation" do
    test "cross-tenant get returns nil" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        seed_log(%{
          id: "mlog_cross_a",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: DateTime.utc_now(),
          status: "success",
          tool: "test",
          action: "run"
        })

      # A can get their own log
      assert %{id: "mlog_cross_a"} =
               Arca.CallLog.get_tenant(Sanctum.Context.actor(ctx_a), "mlog_cross_a")

      # B cannot get A's log
      assert nil == Arca.CallLog.get_tenant(Sanctum.Context.actor(ctx_b), "mlog_cross_a")
    end

    test "platform scope bypasses tenant check" do
      {ctx_a, _ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        seed_log(%{
          id: "mlog_platform_test",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: DateTime.utc_now(),
          status: "success"
        })

      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: "platform_admin",
          permissions: [:*],
          auth_method: :session,
          namespace: "testns"
        )

      assert %{id: "mlog_platform_test"} =
               Arca.CallLog.get_tenant(Sanctum.Context.actor(platform_ctx), "mlog_platform_test")
    end
  end

  # ============================================================================
  # PolicyLog Tenant Isolation
  # ============================================================================

  describe "PolicyLog.get_tenant/2 tenant isolation" do
    test "cross-tenant get returns nil" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
          id: "plog_cross_a",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: DateTime.utc_now(),
          event_type: "policy_consultation",
          request_id: "req_plog_a"
        })

      # A can get their own log
      assert %{id: "plog_cross_a"} =
               Arca.PolicyLog.get_tenant(Sanctum.Context.actor(ctx_a), "plog_cross_a")

      # B cannot get A's log
      assert nil == Arca.PolicyLog.get_tenant(Sanctum.Context.actor(ctx_b), "plog_cross_a")
    end

    test "platform scope bypasses tenant check" do
      {ctx_a, _ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
          id: "plog_platform_test",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: DateTime.utc_now(),
          event_type: "policy_consultation"
        })

      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: "platform_admin",
          permissions: [:*],
          auth_method: :session,
          namespace: "testns"
        )

      assert %{id: "plog_platform_test"} =
               Arca.PolicyLog.get_tenant(
                 Sanctum.Context.actor(platform_ctx),
                 "plog_platform_test"
               )
    end
  end

  describe "PolicyLog.get_by_request_id_tenant/2 tenant isolation" do
    test "cross-tenant returns nil" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
          id: "plog_reqid_a",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: DateTime.utc_now(),
          event_type: "policy_consultation",
          request_id: "req_cross_tenant_123"
        })

      # A can find by request_id
      assert %{id: _} =
               Arca.PolicyLog.get_by_request_id_tenant(
                 Sanctum.Context.actor(ctx_a),
                 "req_cross_tenant_123"
               )

      # B cannot find A's log by request_id
      assert nil ==
               Arca.PolicyLog.get_by_request_id_tenant(
                 Sanctum.Context.actor(ctx_b),
                 "req_cross_tenant_123"
               )
    end

    test "platform scope bypasses tenant check" do
      {ctx_a, _ctx_b} = TestContext.two_contexts()

      {:ok, _} =
        Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
          id: "plog_reqid_plat",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          timestamp: DateTime.utc_now(),
          event_type: "policy_consultation",
          request_id: "req_platform_456"
        })

      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: "platform_admin",
          permissions: [:*],
          auth_method: :session,
          namespace: "testns"
        )

      assert %{id: _} =
               Arca.PolicyLog.get_by_request_id_tenant(
                 Sanctum.Context.actor(platform_ctx),
                 "req_platform_456"
               )
    end
  end

  # ============================================================================
  # CallLog.stats Tenant Isolation
  # ============================================================================

  describe "CallLog.stats tenant scoping" do
    test "stats scoped to tenant" do
      {ctx_a, ctx_b} = TestContext.two_contexts()

      now = DateTime.utc_now()

      # Insert 3 logs for tenant A
      for i <- 1..3 do
        {:ok, _} =
          seed_log(%{
            id: "stats_a_#{i}",
            user_id: ctx_a.user_id,
            athanor_id: ctx_a.athanor_id,
            timestamp: now,
            status: "success",
            duration_ms: 100
          })
      end

      # Insert 2 logs for tenant B
      for i <- 1..2 do
        {:ok, _} =
          seed_log(%{
            id: "stats_b_#{i}",
            user_id: ctx_b.user_id,
            athanor_id: ctx_b.athanor_id,
            timestamp: now,
            status: "success",
            duration_ms: 200
          })
      end

      # Stats for A should show 3
      stats_a =
        Arca.CallLog.stats(Arca.Test.Actor.in_athanor(ctx_a.athanor_id), [])
        |> then(fn {:ok, s} -> s end)

      assert stats_a.total == 3

      # Stats for B should show 2
      stats_b =
        Arca.CallLog.stats(Arca.Test.Actor.in_athanor(ctx_b.athanor_id), [])
        |> then(fn {:ok, s} -> s end)

      assert stats_b.total == 2
    end
  end

  # ============================================================================
  # API Key Tenant Isolation
  # ============================================================================

  describe "ApiKeyStorage tenant isolation" do
    test "get_key_by_hash/1 returns the key's own athanor (tenant binding is Context-layer)" do
      key_hash = :crypto.hash(:sha256, "test_key_cross_ath_#{:rand.uniform(100_000)}")

      # Create key for ath_alpha
      :ok =
        Arca.ApiKeyStorage.create_key(
          Arca.Test.SuiteBoot.instance(),
          %{
            name: "cross-athanor-key",
            key_hash: key_hash,
            key_prefix: "cyfr_sk_",
            scope: "[]",
            ip_allowlist: nil,
            created_by: "user_a",
            athanor_id: "ath_alpha"
          },
          Arca.Test.Actor.issuance("user_a")
        )

      # API keys are athanor credentials: the (sole) hash lookup returns the
      # key's OWN athanor from the row. Cross-tenant rejection happens on the
      # resulting Sanctum.Context (require_tenant!), covered by
      # Arca.AthanorLessFailClosedTest and Sanctum.ApiKeyTest.
      {:ok, row} = Arca.ApiKeyStorage.get_key_by_hash(Arca.Test.SuiteBoot.instance(), key_hash)
      assert row.athanor_id == "ath_alpha"
    end

    test "key's athanor_id flows through build_key_metadata" do
      key_hash = :crypto.hash(:sha256, "test_key_metadata_#{:rand.uniform(100_000)}")

      :ok =
        Arca.ApiKeyStorage.create_key(
          Arca.Test.SuiteBoot.instance(),
          %{
            name: "metadata-key",
            key_hash: key_hash,
            key_prefix: "cyfr_sk_",
            scope: "[]",
            ip_allowlist: nil,
            created_by: "user_a",
            athanor_id: "ath_gamma"
          },
          Arca.Test.Actor.issuance("user_a")
        )

      # Verify the row returned by get_key_by_hash includes athanor_id
      {:ok, row} = Arca.ApiKeyStorage.get_key_by_hash(Arca.Test.SuiteBoot.instance(), key_hash)
      assert row.athanor_id == "ath_gamma"
    end
  end

  # ============================================================================
  # SessionStorage Tenant Isolation
  # ============================================================================

  # ============================================================================
  # Helpers
  # ============================================================================

  defp make_entry_id(publisher, name, version, kind, ctx) do
    athanor = ctx.athanor_id

    hash =
      :crypto.hash(:sha256, "#{athanor}:#{publisher}:#{name}:#{version}:#{kind}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "ent_#{hash}"
  end

  # A call row as the gate writes one: the projection of an
  # admission decision, appended with it in one transaction.
  defp seed_log(%{id: id, athanor_id: athanor_id, user_id: user_id, timestamp: at} = attrs) do
    actor = %{Arca.Test.Actor.in_athanor(athanor_id) | user_id: user_id}

    decision =
      Prima.Decision.new(
        call_id: id,
        plane: :external,
        tool: attrs[:tool],
        action: attrs[:action],
        inserted_at: at,
        admission: :admitted
      )

    :ok =
      Arca.DecisionLog.append(actor, decision,
        call_log: attrs |> Map.delete(:athanor_id) |> Map.put_new(:via, "screen")
      )

    {:ok, attrs}
  end
end
