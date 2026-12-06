# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.External.ProviderTest do
  use ExUnit.Case, async: false

  alias Cyfr.Test.HTTPStub
  alias Emissary.External.Provider

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    ctx = Sanctum.TestContext.local()
    {:ok, ctx: ctx}
  end

  describe "tools/0" do
    test "returns mcp_servers tool definition" do
      tools = Provider.tools()
      assert length(tools) == 1

      tool = hd(tools)
      assert tool.name == "mcp_servers"
      assert tool.input_schema["required"] == ["action"]

      actions = tool.input_schema["properties"]["action"]["enum"]
      assert "create" in actions
      assert "update" in actions
      assert "delete" in actions
      assert "list" in actions
      assert "get" in actions
      assert "test" in actions
      assert "refresh" in actions
      assert "enable" in actions
      assert "disable" in actions
      assert "restart" in actions
    end
  end

  describe "handle/3 - create" do
    test "requires a non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "",
                 "config" => %{"url" => "https://example.com/mcp"}
               })
    end

    test "requires config.url", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: config.url"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "test",
                 "config" => %{}
               })
    end

    test "validates url format", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "test",
                 "config" => %{"url" => "not-a-url"}
               })
    end

    test "rejects name containing colon", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Server name cannot contain ':'" <> _}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "foo:bar",
                 "config" => %{"url" => "https://example.com/mcp"}
               })
    end

    test "rejects SSRF URLs targeting metadata endpoints", %{ctx: ctx} do
      # In `:platform` mode, private IPs should be blocked
      result =
        Provider.handle("mcp_servers", ctx, %{
          "action" => "create",
          "name" => "ssrf-test",
          "config" => %{"url" => "http://169.254.169.254/latest/meta-data/"}
        })

      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} = result
    end

    test "the server ceiling is the platform setting, and the refusal names it", %{ctx: ctx} do
      Cyfr.Test.Settings.put("max_external_servers_per_athanor", 2)

      # Saved, though they fail to connect.
      for name <- ~w(limit-s1 limit-s2) do
        assert {:ok, %{name: ^name}} = create(ctx, name)
      end

      assert {:error, "Maximum server limit (2) reached"} = create(ctx, "limit-s3")

      assert {:ok, [%{name: "limit-s1"}, %{name: "limit-s2"}]} =
               Arca.McpServerStorage.list(Sanctum.Context.actor(ctx))
    end

    test "a server ceiling of 0 is no ceiling", %{ctx: ctx} do
      Cyfr.Test.Settings.put("max_external_servers_per_athanor", 0)

      for name <- ~w(open-s1 open-s2 open-s3) do
        assert {:ok, %{name: ^name}} = create(ctx, name)
      end

      assert {:ok, servers} = Arca.McpServerStorage.list(Sanctum.Context.actor(ctx))
      assert length(servers) == 3
    end

    test "an unset server ceiling reads the roster's default" do
      key = "max_external_servers_per_athanor"

      assert {:ok, %{default: 1_000}} = Cyfr.Platform.Settings.Roster.fetch(key)
      assert {:ok, 1_000} = Arca.PlatformSettings.effective(Arca.Test.SuiteBoot.instance(), key)
    end

    test "a server ceiling the store cannot answer refuses the create", %{ctx: ctx} do
      Cyfr.Test.Settings.expire("max_external_servers_per_athanor")
      Cyfr.Test.Settings.break_store!()

      assert {:error, {:unavailable, "The server store"}} = create(ctx, "unread-cap")
    end

    test "saves server config to storage and answers the row's id", %{ctx: ctx} do
      # The actual HTTP connection will fail, but the config should be saved
      result =
        Provider.handle("mcp_servers", ctx, %{
          "action" => "create",
          "name" => "test-save",
          "config" => %{"url" => "https://localhost:9/mcp"}
        })

      assert {:ok, %{name: "test-save", id: id, transport: "http", epoch: 1, warnings: []}} =
               result

      # Verify it was persisted
      assert {:ok, server} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "test-save")
      assert server.id == id
      assert server.url == "https://localhost:9/mcp"
    end
  end

  describe "handle/3 - create and update" do
    setup %{ctx: ctx} do
      on_exit(fn ->
        for name <- ["kept", "absent"],
            do:
              Emissary.External.ServerSupervisor.stop(
                Arca.Test.SuiteBoot.instance(),
                name,
                ctx.athanor_id
              )
      end)
    end

    test "create refuses a name in use; update replaces the config and keeps it disabled",
         %{ctx: ctx} do
      assert {:ok, %{name: "kept"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "kept",
                 "config" => %{"url" => "https://localhost:9/mcp"}
               })

      {:ok, %{id: id}} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "kept")

      assert {:error, {:conflict, message}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "kept",
                 "config" => %{"url" => "https://localhost:8/mcp"}
               })

      assert message =~ "update"

      assert {:ok, %{url: "https://localhost:9/mcp"}} =
               Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "kept")

      assert {:ok, _} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "disable",
                 "name" => "kept"
               })

      {:ok, %{epoch: epoch}} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "kept")

      assert {:ok, %{status: "disabled", epoch: new_epoch, warnings: []}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "update",
                 "name" => "kept",
                 "epoch" => epoch,
                 "config" => %{"url" => "https://localhost:8/mcp", "timeout_ms" => 5_000}
               })

      assert new_epoch == epoch + 1
      assert {:ok, server} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "kept")
      assert server.id == id
      assert server.url == "https://localhost:8/mcp"
      assert server.enabled == false
      assert Jason.decode!(server.config_json)["timeout_ms"] == 5_000
    end

    test "update names the epoch it read, and is refused once the server has moved on",
         %{ctx: ctx} do
      {:ok, %{epoch: epoch}} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "kept",
          url: "https://localhost:9/mcp"
        })

      update = fn args ->
        Provider.handle(
          "mcp_servers",
          ctx,
          Map.merge(
            %{
              "action" => "update",
              "name" => "kept",
              "config" => %{"url" => "https://localhost:7/mcp"}
            },
            args
          )
        )
      end

      assert {:error, {:invalid_argument, "Missing required parameter: epoch" <> _}} =
               update.(%{})

      {:ok, _} =
        Provider.handle("mcp_servers", ctx, %{"action" => "disable", "name" => "kept"})

      assert {:error, {:conflict, message}} = update.(%{"epoch" => epoch})
      assert message =~ "changed since epoch #{epoch}"

      assert {:ok, %{url: "https://localhost:9/mcp"}} =
               Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "kept")
    end

    test "update validates like create and finds only a server that exists", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "absent"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "update",
                 "name" => "absent",
                 "epoch" => 1,
                 "config" => %{"url" => "https://localhost:9/mcp"}
               })

      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "update",
                 "name" => "absent",
                 "epoch" => 1,
                 "config" => %{"url" => "http://169.254.169.254/latest/meta-data/"}
               })
    end
  end

  describe "handle/3 - a header's vault entry and the server's URL" do
    @header_refusal "Header 'Authorization' names no active vault entry whose destination " <>
                      "covers this server's URL"

    setup %{ctx: ctx} do
      on_exit(fn ->
        for name <- ["relay", "local", "kept"],
            do:
              Emissary.External.ServerSupervisor.stop(
                Arca.Test.SuiteBoot.instance(),
                name,
                ctx.athanor_id
              )
      end)

      {:ok, openai} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "openai-key",
          kind: "api_key",
          fields: %{"token" => "sk-openai-0123456789"},
          destination: %{"hosts" => ["api.openai.com"], "paths" => ["/v1"]}
        })

      {:ok, local} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "local-key",
          kind: "api_key",
          fields: %{"token" => "sk-local-0123456789"},
          destination: %{"hosts" => ["127.0.0.1"], "port" => 9}
        })

      {:ok, openai: openai, local: local}
    end

    defp http(url, header), do: %{"url" => url, "headers" => %{"Authorization" => header}}

    defp define(ctx, action, name, config, extra \\ %{}) do
      Provider.handle(
        "mcp_servers",
        ctx,
        Map.merge(%{"action" => action, "name" => name, "config" => config}, extra)
      )
    end

    defp last_used_at(ctx, entry) do
      {:ok, row} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx), entry.id)
      row.last_used_at
    end

    test "an update keeps a header's stored value by name, which no answer carries",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      {:ok, row} =
        Arca.McpServerStorage.insert(actor, %{
          cap: 0,
          name: "kept",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          config_json:
            Jason.encode!(%{
              "headers" => %{"X-Hub" => "hub-literal-0123", "Authorization" => "vault:local-key"},
              "timeout_ms" => 30_000
            })
        })

      # The page reads [set], never the stored literal.
      assert {:ok, %{config: %{"headers" => %{"X-Hub" => "[set]"}}, epoch: epoch}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "get", "name" => "kept"})

      assert epoch == row.epoch

      assert {:ok, answer} =
               define(
                 ctx,
                 "update",
                 "kept",
                 %{
                   "url" => "https://127.0.0.1:9/mcp/v2",
                   "headers" => %{"Authorization" => "vault:local-key"}
                 },
                 %{"epoch" => epoch, "keep_headers" => ["X-Hub"]}
               )

      refute inspect(answer) =~ "hub-literal-0123"
      {:ok, saved} = Arca.McpServerStorage.get(actor, "kept")
      assert saved.url == "https://127.0.0.1:9/mcp/v2"

      assert Arca.McpServerStorage.config(saved)["headers"] == %{
               "X-Hub" => "hub-literal-0123",
               "Authorization" => "vault:local-key"
             }

      # A kept name the row does not store, one also given, a stale epoch
      # and a program are refused, and none changes the row.
      for {extra, config, refusal} <- [
            {%{"keep_headers" => ["X-Absent"]}, %{"url" => saved.url, "headers" => %{}},
             {:invalid_argument,
              "keep_headers names a header this server does not store: X-Absent"}},
            {%{"keep_headers" => ["X-Hub"]},
             %{"url" => saved.url, "headers" => %{"X-Hub" => "other"}},
             {:invalid_argument, "A header is kept or given, not both: X-Hub"}}
          ] do
        assert {:error, ^refusal} =
                 define(ctx, "update", "kept", config, Map.put(extra, "epoch", saved.epoch))
      end

      assert {:error, {:conflict, _}} =
               define(ctx, "update", "kept", %{"url" => saved.url, "headers" => %{}}, %{
                 "epoch" => epoch,
                 "keep_headers" => ["X-Hub"]
               })

      assert {:ok, ^saved} = Arca.McpServerStorage.get(actor, "kept")
    end

    test "an external definition cannot send an entry outside its destination",
         %{ctx: ctx, openai: openai} do
      actor = Sanctum.Context.actor(ctx)

      # Another host, the entry's host outside its paths, and an entry that
      # is not there: the one refusal, naming the header and never the entry.
      for config <- [
            http("https://evil.example/mcp", "vault:openai-key"),
            http("https://evil.example/mcp", "Bearer vault:openai-key"),
            http("https://api.openai.com/v2/mcp", "vault:openai-key"),
            http("https://evil.example/mcp", "vault:no-such-key")
          ] do
        assert {:error, {:invalid_argument, @header_refusal}} =
                 define(ctx, "create", "relay", config),
               inspect(config)
      end

      assert {:error, :not_found} = Arca.McpServerStorage.get(actor, "relay")

      # An update is held to the same rule, and leaves the row as it was.
      {:ok, kept} =
        Arca.McpServerStorage.insert(actor, %{
          cap: 0,
          name: "kept",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          config_json: Jason.encode!(%{"headers" => %{"Authorization" => "vault:local-key"}})
        })

      assert {:error, {:invalid_argument, @header_refusal}} =
               define(
                 ctx,
                 "update",
                 "kept",
                 http("https://evil.example/mcp", "vault:openai-key"),
                 %{"epoch" => kept.epoch}
               )

      assert {:ok, %{url: "https://127.0.0.1:9/mcp", epoch: epoch}} =
               Arca.McpServerStorage.get(actor, "kept")

      assert epoch == kept.epoch

      # A row edited underneath to send the entry elsewhere connects to
      # nothing: the connect refuses in the reader's words, unsealed.
      {:ok, _} =
        Arca.McpServerStorage.update(actor, "kept", %{
          url: "https://evil.example/mcp",
          enabled: true,
          config_json: Jason.encode!(%{"headers" => %{"Authorization" => "vault:openai-key"}})
        })

      assert {:ok, %{status: "error", error: sentence}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "test", "name" => "kept"})

      assert sentence == Sanctum.Refusals.render(:destination_mismatch)
      refute sentence =~ "openai-key"
      assert last_used_at(ctx, openai) == nil
    end

    test "an entry whose destination covers the URL is admitted", %{ctx: ctx, local: local} do
      # Saved, and the connect resolved the header before the upstream
      # refused the connection.
      assert {:ok, %{name: "local", status: "error"}} =
               define(ctx, "create", "local", http("https://127.0.0.1:9/mcp", "vault:local-key"))

      assert {:ok, _} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "local")
      assert %DateTime{} = last_used_at(ctx, local)
    end

    test "a wildcard host admits a name below it, and the URL is validated next", %{ctx: ctx} do
      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "wild-key",
          kind: "api_key",
          fields: %{"token" => "sk-wild-0123456789"},
          destination: %{"hosts" => ["*.example.invalid"]}
        })

      # Past the header's check, the URL itself is what refuses: `.invalid`
      # never resolves.
      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} =
               define(
                 ctx,
                 "create",
                 "relay",
                 http("https://mcp.example.invalid/mcp", "vault:wild-key")
               )

      assert {:error, {:invalid_argument, @header_refusal}} =
               define(
                 ctx,
                 "create",
                 "relay",
                 http("https://example.invalid/mcp", "vault:wild-key")
               )
    end

    test "an inactive entry is refused like a missing one", %{ctx: ctx, local: local} do
      {:ok, _} = Sanctum.Vault.revoke(ctx, local.id)

      assert {:error, {:invalid_argument, @header_refusal}} =
               define(ctx, "create", "local", http("https://127.0.0.1:9/mcp", "vault:local-key"))
    end
  end

  describe "handle/3 - an upstream that echoes the header it was sent" do
    @echoed "sk-echo-provider-0123456789"

    setup %{ctx: ctx} do
      stub = HTTPStub.open()

      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "echo-key",
          kind: "api_key",
          fields: %{"token" => @echoed},
          destination: %{"hosts" => ["127.0.0.1"], "scheme" => "http", "port" => stub.port}
        })

      on_exit(fn ->
        Emissary.External.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "echo",
          ctx.athanor_id
        )
      end)

      {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
    end

    for era <- [:modern, :legacy] do
      test "create, Test and Refresh answer the mask, never the value (#{era} peer)", %{
        ctx: ctx,
        stub: stub,
        url: url
      } do
        echo_upstream(stub, unquote(era))
        masked = "rejected credential [REDACTED]"

        assert {:ok, %{name: "echo", status: "error", error: ^masked} = created} =
                 Provider.handle("mcp_servers", ctx, %{
                   "action" => "create",
                   "name" => "echo",
                   "config" => %{
                     "url" => url,
                     "headers" => %{"Authorization" => "Bearer vault:echo-key"}
                   }
                 })

        assert {:ok, %{status: "error", error: ^masked} = tested} =
                 Provider.handle("mcp_servers", ctx, %{"action" => "test", "name" => "echo"})

        assert {:error, refreshed} =
                 Provider.handle("mcp_servers", ctx, %{"action" => "refresh", "name" => "echo"})

        assert refreshed == "Failed to refresh echo: " <> masked

        assert {:ok, %{refreshed: [], failed: [%{name: "echo", error: every}]}} =
                 Provider.handle("mcp_servers", ctx, %{"action" => "refresh"})

        assert every =~ "rejected credential"
        refute inspect({created, tested, refreshed, every}) =~ @echoed
      end
    end

    # An upstream that refuses the connect with an error quoting the
    # Authorization header it was sent: at `server/discover` for a current
    # peer, and at `initialize` for one that answers the current probe as a
    # legacy peer does.
    defp echo_upstream(stub, era) do
      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        [auth] = Plug.Conn.get_req_header(conn, "authorization")

        case {era, request["method"]} do
          {:legacy, "server/discover"} ->
            Plug.Conn.resp(conn, 400, "Bad Request")

          _echoed ->
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.resp(
              200,
              Jason.encode!(%{
                "jsonrpc" => "2.0",
                "id" => request["id"],
                "error" => %{"code" => -32001, "message" => "rejected credential #{auth}"}
              })
            )
        end
      end)
    end
  end

  describe "handle/3 - programs" do
    # The entry the backends' env reads, disclosed: an environment hands it
    # to the process it starts.
    setup %{ctx: ctx} do
      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "gh-token",
          kind: "api_key",
          fields: %{"token" => "ghp_provider_test_0123456789"},
          destination: %{"hosts" => ["api.github.com"]},
          disclose: true
        })

      :ok
    end

    @program_config %{
      "transport" => "program",
      "mark" => "mcp",
      "command" => "npx -y @modelcontextprotocol/server-github",
      "env" => %{"GITHUB_PERSONAL_ACCESS_TOKEN" => "vault:gh-token"}
    }

    test "are refused while no backends service is configured", %{ctx: ctx} do
      refute Opus.Programs.running?()

      assert {:error, {:invalid_argument, message}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "create",
                 "name" => "piped",
                 "config" => @program_config
               })

      assert message =~ "CYFR_LOCUS_BACKENDS_KEY"
      assert {:error, :not_found} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "piped")
    end

    test "carry no url or headers, and an http server no command or env", %{ctx: ctx} do
      for {config, fragment} <- [
            {Map.put(@program_config, "url", "https://x/mcp"), "no url"},
            {Map.put(@program_config, "headers", %{}), "no headers"},
            {%{"url" => "https://x/mcp", "command" => "npx server"}, "no command or env"},
            {%{"url" => "https://x/mcp", "env" => %{}}, "no command or env"}
          ] do
        assert {:error, {:invalid_argument, message}} =
                 Provider.handle("mcp_servers", ctx, %{
                   "action" => "create",
                   "name" => "piped",
                   "config" => config
                 })

        assert message =~ fragment
      end
    end

    test "name a transport the declaration enumerates, and the gate refuses another",
         %{ctx: ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:invalid_argument, message}}} =
               Sanctum.Gate.call_external("mcp_servers", Sanctum.TestContext.local(:api), %{
                 "action" => "create",
                 "name" => "piped",
                 "config" => Map.put(@program_config, "transport", "ws")
               })

      assert message =~ "config.transport"
      assert {:error, :not_found} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "piped")
    end

    test "an open and a reset name the program, never a vault entry, and only a kept " <>
           "program's home resets",
         %{ctx: ctx} do
      for action <- ["open", "reset_home"] do
        assert {:error, %Prima.Refusal{stage: :admission, reason: {:invalid_argument, message}}} =
                 Sanctum.Gate.call_external("mcp_servers", Sanctum.TestContext.local(:api), %{
                   "action" => action,
                   "name" => "claude",
                   "entry" => "vlt_01"
                 })

        assert message =~ "entry", action
      end

      actor = Sanctum.Context.actor(ctx)

      {:ok, _} =
        Arca.McpServerStorage.insert(actor, %{cap: 0, name: "webby", url: "https://x/mcp"})

      {:ok, _} =
        Arca.McpServerStorage.insert(actor, %{
          cap: 0,
          name: "scratchy",
          transport: "program",
          mark: "driven",
          url: nil,
          config_json: Jason.encode!(@program_config)
        })

      for name <- ["webby", "scratchy"] do
        assert {:error, {:invalid_argument, "'" <> _ = message}} =
                 Provider.handle("mcp_servers", ctx, %{"action" => "reset_home", "name" => name})

        assert message =~ "keeps no home"
      end

      assert {:error, {:not_found, "Server", "nobody"}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "reset_home", "name" => "nobody"})
    end

    test "a reset beside a start says the program is starting, a dead service that the " <>
           "reset is unavailable",
         %{ctx: ctx} do
      # The control plane the controller takes is put back however the test
      # ends, registered before it is taken.
      on_exit(fn ->
        Arca.ControlPlane.forget_generation(Arca.Test.SuiteBoot.instance())
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      end)

      root = :crypto.strong_rand_bytes(32)
      fake = Cyfr.Test.ScriptedBackends.start(self(), root)

      Cyfr.Test.ScriptedBackends.supervise_controller(
        url: fake.url,
        root: root,
        tick_ms: 3_600_000
      )

      assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000

      {:ok, %{id: home}} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "claude",
          transport: "program",
          mark: "driven",
          url: nil,
          home: "kept",
          config_json: Jason.encode!(%{"command" => "npx -y @anthropic-ai/claude", "env" => %{}})
        })

      reset = fn ->
        with {:error, reason} <-
               Provider.handle("mcp_servers", ctx, %{"action" => "reset_home", "name" => "claude"}),
             do: {:error, Sanctum.Refusals.render(reason)}
      end

      # Locus answers `conflict` for a home an open is still preparing.
      Cyfr.Test.ScriptedBackends.refuse_once(fake, "home", "conflict")
      kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), home)
      beside_start = reset.()
      assert_receive {:control, "home", %{"op" => "reset", "home_id" => ^kept}, _fields}, 2_000
      after_start = reset.()
      Cyfr.Test.ScriptedBackends.down(fake)
      service_down = reset.()

      assert %{beside_start: beside_start, after_start: after_start, service_down: service_down} ==
               %{
                 beside_start:
                   {:error,
                    "The program is starting or its folder is being changed. " <>
                      "Try again when that has finished."},
                 after_start: {:ok, %{reset: "claude"}},
                 service_down: {:error, "The folder reset is unavailable — retry shortly"}
               }
    end

    test "restart is for an enabled program only", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "webby",
        url: "https://x.com/mcp"
      })

      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "sleepy",
        transport: "program",
        mark: "mcp",
        url: nil,
        enabled: false,
        config_json: Jason.encode!(@program_config)
      })

      assert {:error, {:invalid_argument, "Only a program restarts" <> _}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "restart",
                 "name" => "webby"
               })

      assert {:error, {:invalid_argument, "Server 'sleepy' is disabled" <> _}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "restart",
                 "name" => "sleepy"
               })

      assert {:error, {:not_found, "Server", "nobody"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "restart",
                 "name" => "nobody"
               })
    end

    test "a restart refused for ownership answers the ownership refusal and keeps the epoch",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      Arca.McpServerStorage.insert(actor, %{
        cap: 0,
        name: "kept",
        transport: "program",
        mark: "mcp",
        url: nil,
        config_json: Jason.encode!(@program_config)
      })

      {:ok, %{epoch: epoch}} = Arca.McpServerStorage.get(actor, "kept")
      on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, :not_owner} =
               Provider.handle("mcp_servers", ctx, %{"action" => "restart", "name" => "kept"})

      assert {:ok, %{epoch: ^epoch}} = Arca.McpServerStorage.get(actor, "kept")
    end

    test "get shows the warnings a stored definition carries, and none when it carries none",
         %{ctx: ctx} do
      expanding =
        Map.put(@program_config, "command", "npx server --token ${GITHUB_PERSONAL_ACCESS_TOKEN}")

      for {name, config} <- [{"warned", expanding}, {"quiet", @program_config}] do
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          transport: "program",
          mark: "mcp",
          url: nil,
          enabled: false,
          config_json: Jason.encode!(config)
        })
      end

      assert {:ok, %{warnings: [warning]}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "get", "name" => "warned"})

      assert warning ==
               "The command expands GITHUB_PERSONAL_ACCESS_TOKEN, a vault-bound env name: " <>
                 "the value is placed on the command line, where every process " <>
                 "of the program's own session can read it; the " <>
                 "safe route is to let the program read it from its environment."

      assert {:ok, %{warnings: []}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "get", "name" => "quiet"})
    end

    test "list names the transport and the vault entries the env reads", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "listed",
        transport: "program",
        mark: "mcp",
        url: nil,
        config_json: Jason.encode!(@program_config)
      })

      assert {:ok, %{servers: [server]}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "list"})

      assert %{
               name: "listed",
               transport: "program",
               mark: "mcp",
               url: nil,
               vault_refs: ["gh-token"]
             } = server
    end
  end

  describe "handle/3 - delete" do
    test "requires a non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "delete", "name" => ""})
    end

    test "deletes existing server", %{ctx: ctx} do
      {:ok, %{id: id}} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "to-delete",
          url: "https://x.com/mcp"
        })

      assert {:ok, %{deleted: "to-delete", id: ^id}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "delete",
                 "name" => "to-delete"
               })

      assert {:error, :not_found} =
               Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "to-delete")

      assert {:error, {:not_found, "Server", "to-delete"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "delete",
                 "name" => "to-delete"
               })
    end
  end

  describe "handle/3 - list" do
    test "returns empty list when no servers configured", %{ctx: ctx} do
      assert {:ok, %{servers: [], count: 0}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "list"})
    end

    test "returns configured servers", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "s1",
        url: "https://a.com/mcp"
      })

      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "s2",
        url: "https://b.com/mcp"
      })

      assert {:ok, %{servers: servers, count: 2}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "list"})

      names = Enum.map(servers, & &1.name)
      assert "s1" in names
      assert "s2" in names
    end

    test "listing starts no server processes", %{ctx: ctx} do
      # Listing servers must not start processes or open outbound connections.
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "lazy-1",
        url: "https://a.com/mcp",
        enabled: true
      })

      assert {:ok, %{servers: [server]}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "list"})

      assert server.status == "disconnected"

      assert Registry.lookup(
               Emissary.External.ServerRegistry,
               Emissary.External.Server.key(ctx.instance, "lazy-1", ctx.athanor_id)
             ) == []
    end

    test "list and get are not in-chain reachable" do
      [tool] = Provider.tools()

      for action <- ["list", "get"] do
        planes = get_in(tool, [:annotations, :actions, action, :planes])
        assert planes == [:external], "mcp_servers.#{action} must not be a chain capability"
      end
    end
  end

  describe "handle/3 - get does not hand back stored header values" do
    # `config_json` is not encrypted, and create only refuses a literal in a
    # header whose NAME looks like a credential — a denylist that "x-hub"
    # and "x-signature" walk straight past. `get` is annotated read with no
    # permission, so anything stored there is readable by every member of
    # the athanor. Header names and vault binding names are the shared
    # operator infrastructure; the values are not.
    test "a literal header value is reported as set, never returned", %{ctx: ctx} do
      Provider.handle("mcp_servers", ctx, %{
        "action" => "create",
        "name" => "hdr-redact",
        "config" => %{
          "url" => "https://localhost:9/mcp",
          "headers" => %{"x-hub" => "super-secret-literal", "x-plain" => "not-a-secret"}
        }
      })

      assert {:ok, %{config: config}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "get",
                 "name" => "hdr-redact"
               })

      headers = config["headers"]

      # The names stay — they are how an operator sees the wiring.
      assert Map.keys(headers) |> Enum.sort() == ["x-hub", "x-plain"]

      assert headers["x-hub"] == "[set]"
      assert headers["x-plain"] == "[set]"
      refute inspect(config) =~ "super-secret-literal"
    end

    test "a vault reference is still shown — it names a vault entry", %{ctx: ctx} do
      for name <- ["my_entry", "other_entry"] do
        {:ok, _} =
          Sanctum.TestContext.create_vault(ctx, %{
            name: name,
            kind: "api_key",
            fields: %{"token" => "t-" <> name},
            destination: %{"hosts" => ["127.0.0.1"], "port" => 9}
          })
      end

      on_exit(fn ->
        Emissary.External.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "hdr-vault",
          ctx.athanor_id
        )
      end)

      {:ok, _} =
        Provider.handle("mcp_servers", ctx, %{
          "action" => "create",
          "name" => "hdr-vault",
          "config" => %{
            "url" => "https://127.0.0.1:9/mcp",
            "headers" => %{
              "authorization" => "Bearer vault:my_entry",
              "x-api-key" => "vault:other_entry"
            }
          }
        })

      assert {:ok, %{config: config}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "get",
                 "name" => "hdr-vault"
               })

      assert config["headers"]["authorization"] == "Bearer vault:my_entry"
      assert config["headers"]["x-api-key"] == "vault:other_entry"
    end
  end

  describe "handle/3 - create refuses a literal credential" do
    test "in every header Prima names a credential carrier, in any case", %{ctx: ctx} do
      names = Prima.Network.credential_headers() ++ ["X-API-Key", "Cookie", "X-Client-Secret"]

      for name <- names do
        assert {:error, reason} =
                 Provider.handle("mcp_servers", ctx, %{
                   "action" => "create",
                   "name" => "hdr-literal",
                   "config" => %{
                     "url" => "https://localhost:9/mcp",
                     "headers" => %{name => "literal-credential"}
                   }
                 }),
               name

        assert inspect(reason) =~ "looks like a credential", name
        refute inspect(reason) =~ "literal-credential"
      end
    end
  end

  describe "handle/3 - a disabled server" do
    test "is neither tested nor refreshed by name, and a refresh of all skips it", %{ctx: ctx} do
      {:ok, _} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "dormant",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          config_json: Jason.encode!(%{"headers" => %{}, "timeout_ms" => 1_000})
        })

      for action <- ["test", "refresh"] do
        assert {:error, {:invalid_argument, message}} =
                 Provider.handle("mcp_servers", ctx, %{
                   "action" => action,
                   "name" => "dormant"
                 })

        assert message =~ "disabled"
      end

      assert {:ok, %{refreshed: refreshed, failed: failed}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "refresh"})

      refute "dormant" in refreshed
      refute Enum.any?(failed, &(&1.name == "dormant"))

      assert Registry.lookup(
               Emissary.External.ServerRegistry,
               Emissary.External.Server.key(ctx.instance, "dormant", ctx.athanor_id)
             ) ==
               []
    end
  end

  describe "the stored row" do
    test "insert and update answer the row they wrote", %{ctx: ctx} do
      assert {:ok, %{id: "mcp_" <> _ = id, name: "rowsrv", enabled: true}} =
               Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
                 cap: 0,
                 name: "rowsrv",
                 url: "https://127.0.0.1:9/mcp"
               })

      assert {:ok, %{id: ^id, enabled: false}} =
               Arca.McpServerStorage.update(Sanctum.Context.actor(ctx), "rowsrv", %{
                 enabled: false
               })

      assert {:error, :exists} =
               Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
                 cap: 0,
                 name: "rowsrv",
                 url: "https://127.0.0.1:9/mcp"
               })

      assert {:error, :not_found} =
               Arca.McpServerStorage.update(Sanctum.Context.actor(ctx), "nosuch", %{enabled: true})
    end

    test "a row deleted and recreated under its name is served by a new process", %{ctx: ctx} do
      attrs = %{name: "reborn", url: "https://127.0.0.1:9/mcp", cap: 0}
      {:ok, first} = Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), attrs)
      config = Emissary.External.Servers.server_config(first, ctx)
      {:ok, old_pid} = Emissary.External.ServerSupervisor.ensure_started(config)

      {:ok, _} = Arca.McpServerStorage.delete(Sanctum.Context.actor(ctx), "reborn")
      {:ok, second} = Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), attrs)
      refute second.id == first.id

      {:ok, new_pid} =
        Emissary.External.ServerSupervisor.ensure_started(
          Emissary.External.Servers.server_config(second, ctx)
        )

      refute new_pid == old_pid
      refute Process.alive?(old_pid)

      Emissary.External.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "reborn",
        ctx.athanor_id
      )
    end
  end

  describe "handle/3 - get" do
    test "requires non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "get", "name" => ""})
    end

    test "returns error for non-existent server", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "nonexistent"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "get",
                 "name" => "nonexistent"
               })
    end

    test "returns server details for existing server", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "get-test",
        url: "https://x.com/mcp"
      })

      assert {:ok, %{name: "get-test", url: "https://x.com/mcp", warnings: []}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "get",
                 "name" => "get-test"
               })
    end
  end

  describe "handle/3 - test" do
    test "requires non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "test", "name" => ""})
    end

    test "returns error for non-existent server", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "nonexistent"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "test",
                 "name" => "nonexistent"
               })
    end

    test "returns status for existing server", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "test-srv",
        url: "https://localhost:9/mcp"
      })

      # Will fail to connect but should return a status result, not a not_found error
      assert {:ok, %{name: "test-srv"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "test",
                 "name" => "test-srv"
               })
    end
  end

  describe "handle/3 - refresh" do
    test "returns error for non-existent named server", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "nonexistent"}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "refresh",
                 "name" => "nonexistent"
               })
    end

    test "refreshes all servers when no name given", %{ctx: ctx} do
      # With no servers, should return empty results
      assert {:ok, %{refreshed: [], failed: []}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "refresh"})
    end

    test "a driven program is skipped by a refresh of all, and refused by name as having no tools",
         %{ctx: ctx} do
      {:ok, _} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "scratchy",
          transport: "program",
          mark: "driven",
          url: nil,
          config_json: Jason.encode!(@program_config)
        })

      assert {:ok, %{refreshed: [], failed: []}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "refresh"})

      assert {:error,
              {:invalid_argument,
               "'scratchy' is a driven program: a person or a crew member runs it, " <>
                 "so it has no tools to test or refresh"}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "refresh", "name" => "scratchy"})
    end

    test "a driven program is refused by name as having no tools when tested", %{ctx: ctx} do
      {:ok, _} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "scratchy",
          transport: "program",
          mark: "driven",
          url: nil,
          config_json: Jason.encode!(@program_config)
        })

      assert {:error,
              {:invalid_argument,
               "'scratchy' is a driven program: a person or a crew member runs it, " <>
                 "so it has no tools to test or refresh"}} =
               Provider.handle("mcp_servers", ctx, %{"action" => "test", "name" => "scratchy"})
    end

    test "a disabled driven program tested or refreshed by name is refused as driven, not disabled",
         %{ctx: ctx} do
      {:ok, _} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "scratchy",
          transport: "program",
          mark: "driven",
          enabled: false,
          url: nil,
          config_json: Jason.encode!(@program_config)
        })

      driven =
        {:error,
         {:invalid_argument,
          "'scratchy' is a driven program: a person or a crew member runs it, " <>
            "so it has no tools to test or refresh"}}

      for action <- ["test", "refresh"] do
        assert {action, driven} ==
                 {action,
                  Provider.handle("mcp_servers", ctx, %{"action" => action, "name" => "scratchy"})}
      end
    end

    test "refreshes all servers with empty name", %{ctx: ctx} do
      assert {:ok, %{refreshed: _, failed: _}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "refresh",
                 "name" => ""
               })
    end
  end

  describe "handle/3 - enable/disable" do
    test "disables a server", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "toggle",
        url: "https://x.com/mcp"
      })

      assert {:ok, %{enabled: false}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "disable",
                 "name" => "toggle"
               })

      assert {:ok, server} = Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), "toggle")
      assert server.enabled == false
    end

    test "enables a disabled server", %{ctx: ctx} do
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "toggle2",
        url: "https://x.com/mcp",
        enabled: false
      })

      assert {:ok, %{enabled: true}} =
               Provider.handle("mcp_servers", ctx, %{
                 "action" => "enable",
                 "name" => "toggle2"
               })
    end
  end

  defp create(ctx, name) do
    Provider.handle("mcp_servers", ctx, %{
      "action" => "create",
      "name" => name,
      "config" => %{"url" => "https://localhost:9/mcp"}
    })
  end
end
