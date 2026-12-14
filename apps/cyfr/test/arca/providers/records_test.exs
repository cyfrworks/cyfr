# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Providers.RecordsTest do
  @moduledoc """
  The record tools (`Arca.Providers.Records`) and its `retention` tool,
  handed the caller's actor alone; and its files-resource reader, given
  the roots the admitted caller may read.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Arca.Providers.Records, as: MCP

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # Use a test-specific base path to avoid polluting real config
    test_path = Path.join(System.tmp_dir!(), "arca_mcp_test_#{:rand.uniform(100_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local(:api), test_path: test_path}
  end

  # ============================================================================
  # Tool Discovery
  # ============================================================================

  describe "tools/0" do
    test "returns the record tool and the retention tool" do
      tools = MCP.tools()

      assert Enum.map(tools, & &1.name) == ["record", "retention"]

      assert MCP.service() == "arca"
      refute Code.ensure_loaded?(Cyfr.Retention)
    end

    test "retention tool has 3 actions" do
      tool = Enum.find(MCP.tools(), &(&1.name == "retention"))
      actions = tool.input_schema["properties"]["action"]["enum"]
      assert actions == ["get", "set", "cleanup"]
    end

    test "record tool has 3 read-only actions" do
      tools = MCP.tools()
      tool = Enum.find(tools, &(&1.name == "record"))
      actions = tool.input_schema["properties"]["action"]["enum"]
      assert actions == ["get", "list", "payload"]
    end

    test "each tool has required schema fields" do
      for tool <- MCP.tools() do
        assert is_binary(tool.name)
        assert is_binary(tool.title)
        assert is_binary(tool.description)
        assert is_map(tool.input_schema)
        assert tool.input_schema["type"] == "object"
        assert "action" in tool.input_schema["required"]
      end
    end

    test "the record tools and the retention tool take the actor" do
      assert Prima.Provider.context_kind(MCP) == :actor
    end
  end

  # ============================================================================
  # The files resource
  # ============================================================================

  describe "the arca://files/{path} template" do
    test "is advertised by the system provider that declares its read" do
      Code.ensure_loaded!(MCP)
      refute function_exported?(MCP, :resource_templates, 0)
      templates = Sanctum.Providers.System.resource_templates()
      assert [%{uriTemplate: "arca://files/{path}"} = template] = templates

      # Rendered from the layout table, so the advertised vocabulary can
      # never drift from it.
      for root <- Arca.Storage.tenant_roots() ++ Arca.Storage.key_read_roots() do
        assert template.description =~ root <> "/"
      end
    end

    test "the key roots are tenant roots" do
      assert Arca.Storage.key_read_roots() == ["threads", "data"]
      assert Arca.Storage.key_read_roots() -- Arca.Storage.tenant_roots() == []
    end
  end

  describe "read/3" do
    test "reads file resource", %{ctx: ctx} do
      :ok = Arca.put(actor(ctx), ["data", "test.txt"], "hello world")

      {:ok, result} = MCP.read(actor(ctx), "arca://files/data/test.txt", all_roots())
      assert result.mimeType == "application/octet-stream"
      assert Base.decode64!(result.content) == "hello world"
    end

    test "returns error for missing file", %{ctx: ctx} do
      {:error, msg} = MCP.read(actor(ctx), "arca://files/data/missing.txt", all_roots())
      assert err_msg(msg) =~ "not found"
    end

    test "an unknown resource is a typed argument refusal", %{ctx: ctx} do
      assert {:error, {:invalid_argument, msg}} =
               MCP.read(actor(ctx), "arca://unknown/path", all_roots())

      assert msg =~ "Unknown resource"
    end

    # The path is caller input — the boundary answers, it never raises.
    test "a traversal path answers a typed error, never raises", %{ctx: ctx} do
      {:error, msg} = MCP.read(actor(ctx), "arca://files/data/../aqua/agent.json", all_roots())
      assert err_msg(msg) =~ "Invalid path"
    end

    test "an unknown root answers a typed error", %{ctx: ctx} do
      {:error, msg} = MCP.read(actor(ctx), "arca://files/nope/x", all_roots())
      assert err_msg(msg) =~ "Forbidden path"
    end

    test "an actor with no athanor is refused before any blob is read", %{ctx: ctx} do
      :ok = Arca.put(actor(ctx), ["data", "x"], "bytes")

      for tenantless <- [
            Sanctum.Context.actor(
              Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(), via: :system)
            ),
            %{actor(ctx) | athanor_id: nil},
            %{actor(ctx) | athanor_id: ""}
          ] do
        assert {:error, :missing_tenant} =
                 MCP.read(tenantless, "arca://files/data/x", all_roots())
      end
    end

    test "the roots it is given are the reach, intersected with the tenant roots", %{ctx: ctx} do
      :ok = Arca.put(actor(ctx), ["data", "reach.txt"], "g")
      :ok = Arca.put(actor(ctx), ["threads", "thread_r", "reach.bin"], "t")
      :ok = Arca.put(actor(ctx), ["aqua", "reach.md"], "a")

      key_roots = Arca.Storage.key_read_roots()
      assert {:ok, _} = MCP.read(actor(ctx), "arca://files/data/reach.txt", key_roots)
      assert {:ok, _} = MCP.read(actor(ctx), "arca://files/threads/thread_r/reach.bin", key_roots)

      # A root outside the list, a traversal out of a listed root and the
      # empty path refuse before any read.
      for uri <- [
            "arca://files/aqua/reach.md",
            "arca://files/data/../aqua/reach.md",
            "arca://files/data/../threads/thread_r/reach.bin",
            "arca://files/",
            "arca://files///"
          ] do
        assert {:error, {:invalid_argument, msg}} = MCP.read(actor(ctx), uri, key_roots)
        assert msg =~ "Forbidden path" or msg =~ "Invalid path", "#{uri}: #{msg}"
      end

      assert {:error, {:invalid_argument, "Forbidden path: aqua"}} =
               MCP.read(actor(ctx), "arca://files/aqua/reach.md", key_roots)

      # A root the layout does not know is no reach, whoever names it.
      assert {:error, {:invalid_argument, "Forbidden path: cache"}} =
               MCP.read(actor(ctx), "arca://files/cache/x", ["cache" | all_roots()])

      assert {:ok, _} = MCP.read(actor(ctx), "arca://files/aqua/reach.md", all_roots())

      assert {:error, {:invalid_argument, _}} =
               MCP.read(actor(ctx), "arca://files/aqua/reach.md", [])
    end
  end

  describe "record.payload" do
    # A completed execution's result is a payload a member reads by the
    # execution's id; another athanor reads nothing.
    test "record.payload answers a retained result to a member of the athanor", %{ctx: ctx} do
      exec = "exec_payload_#{System.unique_integer([:positive])}"
      now = DateTime.utc_now()

      {1, _} =
        Arca.Repo.insert_all(Arca.Schemas.Execution, [
          %{
            id: exec,
            root_execution_id: exec,
            athanor_id: ctx.athanor_id,
            user_id: ctx.user_id,
            reference: "r:local.pay:0.1.0",
            function: "api#run",
            status: "completed",
            started_at: now
          }
        ])

      {:ok, _} =
        Arca.ExecutionPayloads.put(
          Sanctum.Context.actor(ctx),
          exec,
          "result",
          ~s({"answer":42}),
          "api"
        )

      assert {:ok, %{execution_id: ^exec, kind: "result", bytes: 13, content: content}} =
               MCP.handle("record", actor(ctx), %{"action" => "payload", "id" => exec})

      assert Base.decode64!(content) == ~s({"answer":42})

      assert {:error, {:not_found, "Payload", _}} =
               MCP.handle("record", actor(ctx), %{
                 "action" => "payload",
                 "id" => exec,
                 "kind" => "input"
               })

      assert {:error, {:not_found, "Payload", _}} =
               MCP.handle("record", actor(%{ctx | athanor_id: "ath_elsewhere"}), %{
                 "action" => "payload",
                 "id" => exec
               })
    end

    test "in-chain, record.payload answers the calling execution its own payload for its attempt",
         %{ctx: ctx} do
      exec = "exec_payload_#{System.unique_integer([:positive])}"

      {1, _} =
        Arca.Repo.insert_all(Arca.Schemas.Execution, [
          %{
            id: exec,
            root_execution_id: exec,
            athanor_id: ctx.athanor_id,
            user_id: ctx.user_id,
            reference: "r:local.pay:0.1.0",
            function: "api#run",
            status: "running",
            started_at: DateTime.utc_now(),
            current_attempt: "att_1"
          }
        ])

      {:ok, _} =
        Arca.ExecutionPayloads.put(
          Sanctum.Context.actor(ctx),
          exec,
          "input",
          ~s({"given":1}),
          "api"
        )

      guest = Context.enter_guest(ctx)

      # The lineage the host stamps names the caller and its attempt.
      stamped = %{
        "action" => "payload",
        "id" => exec,
        "kind" => "input",
        "parent_execution_id" => exec,
        "attempt" => "att_1"
      }

      assert {:ok, %{content: content}} = MCP.handle("record", actor(guest), stamped)
      assert Base.decode64!(content) == ~s({"given":1})

      # Another execution's payload, a stale attempt, or no attempt at all.
      assert {:error, {:invalid_argument, _}} =
               MCP.handle("record", actor(guest), %{
                 stamped
                 | "parent_execution_id" => "exec_other"
               })

      assert {:error, {:invalid_argument, _}} =
               MCP.handle("record", actor(guest), %{stamped | "attempt" => "att_0"})

      assert {:error, {:invalid_argument, _}} =
               MCP.handle("record", actor(guest), Map.delete(stamped, "attempt"))

      # A member names an attempt outright, and reads that attempt's.
      member = %{"action" => "payload", "id" => exec, "kind" => "input", "attempt" => "att_1"}
      assert {:ok, _} = MCP.handle("record", actor(ctx), member)

      assert {:error, {:not_found, "Payload", _}} =
               MCP.handle("record", actor(ctx), %{member | "attempt" => "att_0"})
    end
  end

  # ============================================================================
  # Retention Tool
  # ============================================================================

  describe "retention get action" do
    test "get returns default settings", %{ctx: ctx} do
      {:ok, result} = MCP.handle("retention", actor(ctx), %{"action" => "get"})

      assert result.action == "get"
      assert is_map(result.settings)
      assert result.settings["executions"] == 10_000
      assert result.settings["builds"] == 100
    end
  end

  describe "retention set action" do
    test "set updates settings", %{ctx: ctx} do
      {:ok, result} =
        MCP.handle("retention", actor(ctx), %{
          "action" => "set",
          "settings" => %{"executions" => 5, "builds" => 3}
        })

      assert result.updated == true
      assert result.settings["executions"] == 5
      assert result.settings["builds"] == 3

      # Verify persisted
      {:ok, get_result} = MCP.handle("retention", actor(ctx), %{"action" => "get"})

      assert get_result.settings["executions"] == 5
    end

    test "set refuses an unknown key and a bad value in today's words", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Unknown retention setting: made_up"}} =
               MCP.handle("retention", actor(ctx), %{
                 "action" => "set",
                 "settings" => %{"made_up" => 5}
               })

      assert {:error,
              {:invalid_argument,
               "Invalid value for retention setting executions — use a positive integer"}} =
               MCP.handle("retention", actor(ctx), %{
                 "action" => "set",
                 "settings" => %{"executions" => 0}
               })

      assert {:error,
              {:invalid_argument, "Missing required parameter: settings (must be a JSON object)"}} =
               MCP.handle("retention", actor(ctx), %{"action" => "set"})
    end
  end

  describe "retention cleanup action" do
    # An omitted dry_run is not a real delete, nor an omitted kind the
    # executions: a cleanup that leaves either out is refused at the
    # declaration and at the owner alike, and deletes nothing.
    test "a cleanup that leaves out dry_run or cleanup_type is refused and deletes nothing",
         %{ctx: ctx} do
      actor = actor(ctx)

      {:ok, _} =
        MCP.handle("retention", actor, %{"action" => "set", "settings" => %{"executions" => 2}})

      for i <- 1..4 do
        Arca.Test.Writers.record_start(%{
          id: "omitted_exec_#{i}",
          request_id: "req_test",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          reference: "r:local.test:0.1.0",
          function: "api#run",
          started_at: DateTime.add(~U[2025-01-01 10:00:00Z], i, :day),
          # Terminal: retention never prunes a row still running.
          status: "completed"
        })
      end

      assert Sanctum.Catalog.validate_arguments("retention", %{
               "action" => "cleanup",
               "cleanup_type" => "executions"
             }) == {:error, {:invalid_argument, "Missing required field: dry_run"}}

      assert Sanctum.Catalog.validate_arguments("retention", %{
               "action" => "cleanup",
               "dry_run" => false
             }) == {:error, {:invalid_argument, "Missing required field: cleanup_type"}}

      refused =
        {:error,
         {:invalid_argument,
          "Missing required parameters: cleanup_type and dry_run (true or false)"}}

      for args <- [%{"cleanup_type" => "executions"}, %{"dry_run" => false}, %{}] do
        assert {args, refused} ==
                 {args, MCP.handle("retention", actor, Map.put(args, "action", "cleanup"))}
      end

      assert {:ok, %{would_delete: 2}} =
               MCP.handle("retention", actor, %{
                 "action" => "cleanup",
                 "cleanup_type" => "executions",
                 "dry_run" => true
               })
    end

    test "cleanup runs with dry_run", %{ctx: ctx} do
      {:ok, result} =
        MCP.handle("retention", actor(ctx), %{
          "action" => "cleanup",
          "cleanup_type" => "executions",
          "dry_run" => true
        })

      assert result.action == "cleanup"
      assert result.dry_run == true
      assert is_integer(result.would_delete)
    end

    test "the cleanup vocabulary and settable keys are the retention roster", %{ctx: _ctx} do
      # A kind added to Arca.Retention.kinds/0 must be on this surface the
      # moment it exists — the enum fell two kinds behind once.
      retention =
        MCP.tools()
        |> Enum.find(&(&1.name == "retention"))

      roster = Enum.map(Arca.Retention.kinds(), & &1.key())

      assert action_schema(retention, "cleanup")["properties"]["cleanup_type"]["enum"] == roster

      assert action_schema(retention, "set")["properties"]["settings"]["properties"]
             |> Map.keys()
             |> Enum.sort() == Enum.sort(roster)
    end

    test "every kind is cleanable through the tool", %{ctx: ctx} do
      for kind <- Arca.Retention.kinds() do
        # A kind of unit `:archive_days` archives; every other deletes.
        done = if kind.unit() == :archive_days, do: :archived, else: :deleted

        assert {:ok, %{^done => n}} =
                 MCP.handle("retention", actor(ctx), %{
                   "action" => "cleanup",
                   "cleanup_type" => kind.key(),
                   "dry_run" => false
                 })

        assert is_integer(n)
      end
    end

    test "cleanup runs for executions", %{ctx: ctx} do
      {:ok, result} =
        MCP.handle("retention", actor(ctx), %{
          "action" => "cleanup",
          "cleanup_type" => "executions",
          "dry_run" => false
        })

      assert result.action == "cleanup"
      assert result.cleanup_type == "executions"
      assert is_integer(result.deleted)
    end

    test "a kind whose store refuses renders as retention cleanup unavailable", %{ctx: ctx} do
      instance = Arca.Test.SuiteBoot.instance()
      cached = Arca.ControlPlane.cached_state(instance)
      on_exit(fn -> Arca.ControlPlane.restore_cached_state(instance, cached) end)
      Arca.ControlPlane.record(instance, :lost)

      assert {:error, {:unavailable, "Retention cleanup"} = reason} =
               MCP.handle("retention", actor(ctx), %{
                 "action" => "cleanup",
                 "cleanup_type" => "staging_days",
                 "dry_run" => false
               })

      assert err_msg(reason) =~ "unavailable"
    end

    test "returns error for invalid action", %{ctx: ctx} do
      {:error, msg} = MCP.handle("retention", actor(ctx), %{"action" => "invalid"})
      assert err_msg(msg) =~ "Invalid retention action"
    end
  end

  # The tool as the wire reaches it: the gate authorizes with the caller's
  # context and hands the handler the actor it projects.
  describe "retention through the gate" do
    test "an actor with no athanor is refused, whatever its scope" do
      platform =
        Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
          permissions: [:storage_read, :storage_write, :admin],
          via: :system
        )

      tenantless = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :screen,
        user_id: "no_tenant_user",
        athanor_id: nil,
        permissions: MapSet.new([:storage_read, :storage_write, :admin]),
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      }

      for ctx <- [platform, tenantless],
          args <- [
            %{"action" => "get"},
            %{"action" => "set", "settings" => %{"executions" => 5}},
            %{"action" => "cleanup", "cleanup_type" => "executions", "dry_run" => false}
          ] do
        assert {:error, :missing_tenant} = Sanctum.Gate.call_external("retention", ctx, args),
               "#{inspect(ctx.scope)} #{args["action"]}"
      end
    end

    test "set answers the merged settings", %{ctx: ctx} do
      assert {:ok, _} =
               Sanctum.Gate.call_external("retention", ctx, %{
                 "action" => "set",
                 "settings" => %{"executions" => 5}
               })

      assert {:ok, %{action: "set", updated: true, settings: settings}} =
               Sanctum.Gate.call_external("retention", ctx, %{
                 "action" => "set",
                 "settings" => %{"builds" => 3}
               })

      assert settings["executions"] == 5
      assert settings["builds"] == 3
      assert settings["call_log_days"] == Arca.Retention.CallLogs.default()
      assert map_size(settings) == length(Arca.Retention.kinds())
    end

    test "corrupt settings render as corrupt, from every action", %{ctx: ctx} do
      now = DateTime.utc_now()

      {1, _} =
        Arca.Repo.insert_all(Arca.Schemas.RetentionSettings, [
          %{
            athanor_id: ctx.athanor_id,
            settings: ~s({"executions": 0}),
            revision: 1,
            inserted_at: now,
            updated_at: now
          }
        ])

      for args <- [
            %{"action" => "get"},
            %{"action" => "set", "settings" => %{"builds" => 3}},
            %{"action" => "cleanup", "cleanup_type" => "executions", "dry_run" => false}
          ] do
        assert {:error, {:corrupt, {:settings, :retention}} = reason} =
                 Sanctum.Gate.call_external("retention", ctx, args),
               args["action"]

        assert err_msg(reason) == "The stored retention settings are damaged."
      end
    end

    test "settings that cannot be read render as unavailable", %{ctx: ctx} do
      # Dropped inside the sandbox transaction, which rolls it back.
      Arca.Repo.query!("DROP TABLE retention_settings")

      assert {:error, {:unavailable, "Retention settings"} = reason} =
               Sanctum.Gate.call_external("retention", ctx, %{"action" => "get"})

      assert err_msg(reason) =~ "unavailable"
    end
  end

  # ============================================================================
  # Record Tool (Execution Records)
  # ============================================================================

  describe "record.get action" do
    test "returns execution by id", %{ctx: ctx} do
      exec_id = "exec_get_#{:rand.uniform(100_000)}"

      # Create record via internal API (kernel-only operation)
      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: exec_id,
          reference: "r:local.test:0.1.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running",
          input: "{}"
        })

      {:ok, result} =
        MCP.handle("record", actor(ctx), %{
          "action" => "get",
          "id" => exec_id
        })

      assert result.id == exec_id
      assert result.status == "running"
    end

    test "returns error for nonexistent execution", %{ctx: ctx} do
      {:error, msg} =
        MCP.handle("record", actor(ctx), %{
          "action" => "get",
          "id" => "nonexistent_id"
        })

      assert err_msg(msg) =~ "not found"
    end

    test "returns error without id", %{ctx: ctx} do
      {:error, msg} = MCP.handle("record", actor(ctx), %{"action" => "get"})
      assert err_msg(msg) =~ "Missing required"
    end
  end

  describe "record.list action" do
    test "returns empty list when no executions", %{ctx: ctx} do
      {:ok, result} = MCP.handle("record", actor(ctx), %{"action" => "list"})
      assert is_list(result.executions)
    end

    test "returns executions after recording", %{ctx: ctx} do
      exec_id = "exec_list_#{:rand.uniform(100_000)}"

      # Create record via internal API (kernel-only operation)
      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: exec_id,
          reference: "r:local.test:0.1.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running",
          input: "{}"
        })

      {:ok, result} =
        MCP.handle("record", actor(ctx), %{
          "action" => "list"
        })

      ids = Enum.map(result.executions, & &1.id)
      assert exec_id in ids
    end

    test "invalid action returns error", %{ctx: ctx} do
      {:error, msg} = MCP.handle("record", actor(ctx), %{"action" => "invalid"})
      assert err_msg(msg) =~ "Invalid record action"
    end
  end

  # ============================================================================
  # Error Handling
  # ============================================================================

  describe "error handling" do
    test "returns a typed not-found for an unknown tool", %{ctx: ctx} do
      assert {:error, {:not_found, "tool", "unknown_tool"} = msg} =
               MCP.handle("unknown_tool", actor(ctx), %{})

      assert err_msg(msg) == "tool not found: unknown_tool"
    end
  end

  # ============================================================================
  # Authorization Rejection Tests
  # ============================================================================

  # ============================================================================
  # Retention Authorization
  # ============================================================================

  describe "retention authorization with application API key" do
    setup do
      app_ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :mcp,
        user_id: "app_user",
        namespace: "app_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:execute, :storage_read]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, app_ctx: app_ctx}
    end

    test "can get retention settings", %{app_ctx: app_ctx} do
      {:ok, result} = Sanctum.Gate.call_external("retention", app_ctx, %{"action" => "get"})
      assert is_map(result.settings)
    end

    test "cannot set retention settings", %{app_ctx: app_ctx} do
      # The dispatcher must enforce the declared :storage_write permission.
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :storage_write}}} =
               Sanctum.Gate.call_external("retention", app_ctx, %{
                 "action" => "set",
                 "settings" => %{"executions" => 5}
               })
    end

    test "cannot run cleanup", %{app_ctx: app_ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:missing_permission, :admin}}} =
               Sanctum.Gate.call_external("retention", app_ctx, %{
                 "action" => "cleanup",
                 "cleanup_type" => "executions"
               })
    end
  end

  describe "retention authorization with a signed-in session" do
    setup do
      session_ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :screen,
        user_id: "session_user",
        namespace: "session_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:execute, :read, :write, :storage_read, :storage_write, :admin]),
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      }

      {:ok, session_ctx: session_ctx}
    end

    test "can set retention settings", %{session_ctx: session_ctx} do
      {:ok, result} =
        Sanctum.Gate.call_external("retention", session_ctx, %{
          "action" => "set",
          "settings" => %{"executions" => 5}
        })

      assert result.updated == true
    end

    test "can run cleanup", %{session_ctx: session_ctx} do
      {:ok, result} =
        Sanctum.Gate.call_external("retention", session_ctx, %{
          "action" => "cleanup",
          "cleanup_type" => "executions",
          "dry_run" => true
        })

      assert result.dry_run == true
    end
  end

  # ============================================================================
  # Record Authorization (non-admin denied)
  # ============================================================================

  describe "record authorization with non-admin context" do
    setup do
      non_admin_ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :mcp,
        user_id: "regular_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:execute, :storage_read]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, non_admin_ctx: non_admin_ctx}
    end

    test "cross-tenant record.get returns not-found", %{ctx: _ctx} do
      # Create execution in athanor alpha
      ctx_a =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: "user_a",
          athanor_id: "ath_alpha",
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          namespace: "testns",
          authenticated: true,
          via: :screen
        )

      exec_id = "exec_cross_tenant_#{:rand.uniform(100_000)}"

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: exec_id,
          reference: "r:local.test:0.1.0",
          user_id: ctx_a.user_id,
          athanor_id: ctx_a.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running",
          input: "{}"
        })

      # Different tenant tries to get it
      ctx_b =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: "user_b",
          athanor_id: "ath_beta",
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          namespace: "testns",
          authenticated: true,
          via: :screen
        )

      {:error, msg} =
        MCP.handle("record", actor(ctx_b), %{
          "action" => "get",
          "id" => exec_id
        })

      assert err_msg(msg) =~ "not found"

      # Original tenant can still get it
      {:ok, result} =
        MCP.handle("record", actor(ctx_a), %{
          "action" => "get",
          "id" => exec_id
        })

      assert result.id == exec_id
    end

    test "any member can see the athanor's records", %{
      ctx: ctx,
      non_admin_ctx: non_admin_ctx
    } do
      # Create a record owned by one user via the internal API
      exec_id = "exec_auth_#{:rand.uniform(100_000)}"

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: exec_id,
          reference: "r:local.test:0.1.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running",
          input: "{}"
        })

      # A fellow member of the same tenant can read it (members interchangeable).
      assert {:ok, _result} =
               MCP.handle("record", actor(non_admin_ctx), %{
                 "action" => "get",
                 "id" => exec_id
               })
    end
  end

  # ============================================================================
  # Edge Cases: Retention
  # ============================================================================

  describe "retention edge cases" do
    test "cleanup with unknown type returns error", %{ctx: ctx} do
      {:error, msg} =
        MCP.handle("retention", actor(ctx), %{
          "action" => "cleanup",
          "cleanup_type" => "unknown_type",
          "dry_run" => true
        })

      assert err_msg(msg) =~ "Cleanup failed" or err_msg(msg) =~ "Unknown cleanup_type"
    end

    test "cleanup with builds type works", %{ctx: ctx} do
      {:ok, result} =
        MCP.handle("retention", actor(ctx), %{
          "action" => "cleanup",
          "cleanup_type" => "builds",
          "dry_run" => true
        })

      assert result.cleanup_type == "builds"
    end

    test "cleanup returns integer count when not dry_run", %{ctx: ctx} do
      {:ok, result} =
        MCP.handle("retention", actor(ctx), %{
          "action" => "cleanup",
          "cleanup_type" => "executions",
          "dry_run" => false
        })

      assert result.cleanup_type == "executions"
      assert is_integer(result.deleted)
    end
  end

  # ============================================================================
  # Tool Discovery - Updated
  # ============================================================================

  # ============================================================================
  # Tool Schema Hardening
  # ============================================================================

  # ============================================================================
  # Retired Write Actions Denied (kernel-only)
  # ============================================================================

  describe "retired write/delete verbs are unknown at dispatch" do
    test "kernel-only and append-only verbs no longer exist on the surface", %{ctx: ctx} do
      # Undeclared actions must be refused before handler dispatch.
      retired = [
        {"record", "record_start"},
        {"record", "record_complete"}
      ]

      for {tool, verb} <- retired do
        {:error, %Prima.Refusal{stage: :admission, reason: {:unknown_action, name_action}}} =
          Sanctum.Gate.call_external(tool, ctx, %{"action" => verb})

        assert name_action == "#{tool}.#{verb}"
      end
    end
  end

  # ============================================================================
  # Edge Cases: Error Paths
  # ============================================================================

  describe "resource read error paths" do
    test "reads a file whole", %{ctx: ctx} do
      :ok = Arca.put(actor(ctx), ["data", "resource_test.txt"], "content")

      {:ok, result} = MCP.read(actor(ctx), "arca://files/data/resource_test.txt", all_roots())
      assert Base.decode64!(result.content) == "content"
    end

    test "handles nested path in resource URI", %{ctx: ctx} do
      :ok = Arca.put(actor(ctx), ["data", "nested", "file.txt"], "nested content")

      {:ok, result} = MCP.read(actor(ctx), "arca://files/data/nested/file.txt", all_roots())
      assert Base.decode64!(result.content) == "nested content"
    end
  end

  # Walks every action each tool declares in its input schema and asserts the
  # handler denies an unprivileged context. Pins authorization on all current
  # actions and fails when a future action ships without an authorize call
  # (an unauthorized probe must never fall through to a data-bearing path).
  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of record and retention declares what it answers, whose answers name no other action" do
      for tool <- MCP.tools() do
        assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
        assert tool.output_schema
        assert_views_name_no_other_action(tool)
      end
    end

    test "each success of record is its declared entry", %{ctx: ctx} do
      exec = "exec_answers_#{System.unique_integer([:positive])}"

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: exec,
          reference: "r:local.test:0.1.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running",
          input: "{}"
        })

      {:ok, _} =
        Arca.ExecutionPayloads.put(actor(ctx), exec, "result", ~s({"answer":42}), "api")

      held = &Prima.Test.Answers.assert_answer(MCP, "record", &1, &2, &3)

      call = fn action, args ->
        MCP.handle("record", actor(ctx), Map.put(args, "action", action))
      end

      held.("get", "execution", call.("get", %{"id" => exec}))
      assert %{executions: [_ | _]} = held.("list", "executions", call.("list", %{}))
      held.("payload", "payload", call.("payload", %{"id" => exec}))
    end

    # The store refuses an execution without a function, and each
    # retention action answers its own name alone.
    test "an execution's function is never null, and retention's action is the operation's own" do
      [record, retention] = MCP.tools()
      get = Enum.find(record.operations, &(&1.action == "get"))
      execution = Prima.Operation.example_answer(get, "execution", :full)
      refute Prima.Operation.answer_error(get, "execution", %{execution | function: nil}) == nil

      for {action, entry} <- [{"get", "settings"}, {"set", "updated"}, {"cleanup", "archived"}] do
        op = Enum.find(retention.operations, &(&1.action == action))
        answer = Prima.Operation.example_answer(op, entry, :least)
        assert answer.action == action
        refute Prima.Operation.answer_error(op, entry, %{answer | action: "wrong"}) == nil, action
      end
    end

    test "each success of retention is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(MCP, "retention", &1, &2, &3)

      call = fn action, args ->
        MCP.handle("retention", actor(ctx), Map.put(args, "action", action))
      end

      held.("get", "settings", call.("get", %{}))
      held.("set", "updated", call.("set", %{"settings" => %{"executions" => 50}}))

      for {type, dry_run, entry} <- [
            {"executions", false, "deleted"},
            {"executions", true, "would_delete"},
            {"archive_days", false, "archived"},
            {"archive_days", true, "would_archive"}
          ] do
        held.(
          "cleanup",
          entry,
          call.("cleanup", %{"cleanup_type" => type, "dry_run" => dry_run})
        )
      end
    end
  end

  describe "declared tool actions all authorize" do
    test "every declared action denies a context without permissions" do
      no_perm_ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :mcp,
        user_id: "no_perm_user",
        athanor_id: "ath_test",
        permissions: MapSet.new(),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      # Minimal args per action so the call reaches the authorize path
      # instead of the missing-required-argument clause. A new action with
      # required args must be added here — the "Unauthorized" assert below
      # fails on the missing-arg error otherwise, forcing the pin.
      extra_args = fn
        {"retention", "get"} -> %{}
        {_, action} when action in ["get", "payload"] -> %{"id" => "guard_probe"}
        {_, "correlate"} -> %{"request_id" => "guard_probe"}
        {_, "set"} -> %{"settings" => %{"executions" => 5}}
        _ -> %{}
      end

      for tool <- MCP.tools(),
          action <- tool.input_schema["properties"]["action"]["enum"] do
        args = Map.put(extra_args.({tool.name, action}), "action", action)

        case Sanctum.Gate.call_external(tool.name, no_perm_ctx, args) do
          {:error, %Prima.Refusal{stage: :admission, reason: reason}} ->
            assert Sanctum.Unauthorized.reason?(reason),
                   "#{tool.name}.#{action} error is not a permission denial: #{inspect(reason)}"

          {:error, reason} ->
            assert Sanctum.Unauthorized.reason?(reason),
                   "#{tool.name}.#{action} error is not a permission denial: #{inspect(reason)}"

          other ->
            flunk(
              "#{tool.name}.#{action} succeeded for an unprivileged context: #{inspect(other)}"
            )
        end
      end
    end
  end

  describe "a storage outage is a refusal, never a crash" do
    # `get_tenant/2` is db-rescued, so an outage answers
    # `{:error, :database_error}`. Bound as the row it reaches
    # `execution_to_map/1`, whose `is_struct or is_map` guard raises —
    # and `list` answered the storage refusal while `get` answered "the
    # tool crashed". Dropping the table inside the sandbox transaction is
    # the outage: it rolls back with the test.
    test "record.get", %{ctx: ctx} do
      drop_executions!()

      assert {:error, reason} =
               MCP.handle("record", actor(ctx), %{"action" => "get", "id" => "exec_x"})

      assert err_msg(reason) =~ "unavailable"
    end
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # A caller shown one action of the tool learns of no other from what it
  # answers: no word of an entry or a field names another action.
  defp assert_views_name_no_other_action(tool) do
    actions = Enum.map(tool.operations, & &1.action)

    for action <- actions do
      view = Prima.Operation.restrict(tool, [action])

      words =
        view.output_schema
        |> Jason.encode!()
        |> String.downcase()
        |> String.split(~r/[^a-z_]+/)

      assert Enum.filter(actions -- [action], &(&1 in words)) == [], "#{tool.name}.#{action}"
    end
  end

  defp all_roots, do: Arca.Storage.tenant_roots()

  # The provider answers typed reasons where the class is clear; the shared
  # renderer is the one spelling of every sentence, so assert through it.
  # Plain strings pass through unchanged.
  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end

  # An outage, simulated: the table is gone.
  defp drop_executions!, do: Arca.Repo.query!("DROP TABLE executions")

  # One action's own declaration, as `Prima.Operation.cast/2` applies it;
  # the tool's discovery schema merges every action into one flat object.
  defp action_schema(tool, action) do
    case Enum.find(tool.operations, &(&1.action == action)) do
      nil ->
        flunk("missing schema for #{tool.name}.#{action}")

      operation ->
        operation.args
        |> Prima.Arg.schema()
        |> put_in(["properties", "action"], %{"type" => "string", "const" => action})
        |> Map.update!("required", &["action" | &1])
    end
  end
end
