# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.ProviderTest do
  use ExUnit.Case, async: false

  alias Cyfr.Test.HTTPStub
  alias Opus.ToolServers.Provider

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    ctx = Sanctum.TestContext.local()
    {:ok, ctx: ctx}
  end

  describe "tools/0" do
    test "returns the connections tool definition" do
      tools = Provider.tools()
      assert length(tools) == 1

      tool = hd(tools)
      assert tool.name == "connections"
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
    end
  end

  describe "handle/3 - create" do
    test "requires a non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "create",
                 "name" => "",
                 "config" => %{"url" => "https://example.com/mcp"}
               })
    end

    test "requires config.url", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: config.url"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "create",
                 "name" => "test",
                 "config" => %{}
               })
    end

    test "validates url format", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} =
               Provider.handle("connections", ctx, %{
                 "action" => "create",
                 "name" => "test",
                 "config" => %{"url" => "not-a-url"}
               })
    end

    test "rejects name containing colon", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Server name cannot contain ':'" <> _}} =
               Provider.handle("connections", ctx, %{
                 "action" => "create",
                 "name" => "foo:bar",
                 "config" => %{"url" => "https://example.com/mcp"}
               })
    end

    test "rejects SSRF URLs targeting metadata endpoints", %{ctx: ctx} do
      # In `:platform` mode, private IPs should be blocked
      result =
        Provider.handle("connections", ctx, %{
          "action" => "create",
          "name" => "ssrf-test",
          "config" => %{"url" => "http://169.254.169.254/latest/meta-data/"}
        })

      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} = result
    end

    test "the server ceiling is the platform setting, programs and connections together, " <>
           "and a full one is the typed limit refusal",
         %{ctx: ctx} do
      Cyfr.Test.Settings.put("max_external_servers_per_athanor", 2)
      actor = Sanctum.Context.actor(ctx)

      # Saved, though it fails to connect.
      assert {:ok, %{name: "limit-s1"}} = create(ctx, "limit-s1")

      {:ok, _program} =
        Arca.ProgramStorage.insert(actor, %{cap: 2, name: "limit-p1", talk: "terminal"})

      assert {:error, {:limit_reached, :max_external_servers_per_athanor, 2} = reason} =
               create(ctx, "limit-s3")

      assert %Prima.Refusal{class: :rate_limited} = Sanctum.Refusals.classify(reason)

      assert {:ok, [%{name: "limit-s1"}]} = Arca.ConnectionStorage.list(actor)
    end

    test "a name a program holds is refused a connection, the sentence naming both kinds",
         %{ctx: ctx} do
      {:ok, _program} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "held-name",
          talk: "terminal"
        })

      assert {:error, {:conflict, sentence} = reason} = create(ctx, "held-name")

      assert sentence ==
               "'held-name' is already used by a program or a connection: " <>
                 "change that one or choose another name"

      assert %Prima.Refusal{class: :conflict} = Sanctum.Refusals.classify(reason)
    end

    test "a server ceiling of 0 is no ceiling", %{ctx: ctx} do
      Cyfr.Test.Settings.put("max_external_servers_per_athanor", 0)

      for name <- ~w(open-s1 open-s2 open-s3) do
        assert {:ok, %{name: ^name}} = create(ctx, name)
      end

      assert {:ok, servers} = Arca.ConnectionStorage.list(Sanctum.Context.actor(ctx))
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
        Provider.handle("connections", ctx, %{
          "action" => "create",
          "name" => "test-save",
          "config" => %{"url" => "https://localhost:9/mcp"}
        })

      assert {:ok, %{name: "test-save", id: id, url: "https://localhost:9/mcp", epoch: 1}} =
               result

      held("create", "failed", result)

      # Verify it was persisted
      assert {:ok, server} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "test-save")
      assert server.id == id
      assert server.url == "https://localhost:9/mcp"
    end
  end

  describe "handle/3 - create and update" do
    setup %{ctx: ctx} do
      on_exit(fn ->
        for name <- ["kept", "absent"],
            do:
              Opus.ToolServers.ServerSupervisor.stop(
                Arca.Test.SuiteBoot.instance(),
                name,
                ctx.athanor_id
              )
      end)
    end

    test "create refuses a name in use; update replaces the config and keeps it disabled",
         %{ctx: ctx} do
      assert {:ok, %{name: "kept"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "create",
                 "name" => "kept",
                 "config" => %{"url" => "https://localhost:9/mcp"}
               })

      {:ok, %{id: id}} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "kept")

      assert {:error, {:conflict, message}} =
               Provider.handle("connections", ctx, %{
                 "action" => "create",
                 "name" => "kept",
                 "config" => %{"url" => "https://localhost:8/mcp"}
               })

      assert message =~ "already used by a program or a connection"

      assert {:ok, %{url: "https://localhost:9/mcp"}} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "kept")

      assert {:ok, _} =
               Provider.handle("connections", ctx, %{
                 "action" => "disable",
                 "name" => "kept"
               })

      {:ok, %{epoch: epoch}} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "kept")

      updated =
        Provider.handle("connections", ctx, %{
          "action" => "update",
          "name" => "kept",
          "epoch" => epoch,
          "config" => %{"url" => "https://localhost:8/mcp", "timeout_ms" => 5_000}
        })

      assert {:ok, %{status: "disabled", epoch: new_epoch}} = updated
      held("update", "disabled", updated)

      assert new_epoch == epoch + 1
      assert {:ok, server} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "kept")
      assert server.id == id
      assert server.url == "https://localhost:8/mcp"
      assert server.enabled == false
      assert server.timeout_ms == 5_000
    end

    test "an update that leaves the tools out keeps them, and null is every tool",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      {:ok, _} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "narrow",
          url: "https://localhost:9/mcp",
          tool_patterns: ["issues.*"],
          enabled: false
        })

      update = fn config ->
        {:ok, %{epoch: epoch}} = Arca.ConnectionStorage.get(actor, "narrow")

        Provider.handle("connections", ctx, %{
          "action" => "update",
          "name" => "narrow",
          "epoch" => epoch,
          "config" => Map.put(config, "url", "https://localhost:9/mcp")
        })
      end

      assert {:ok, _} = update.(%{})
      assert {:ok, %{tool_patterns: ["issues.*"]}} = Arca.ConnectionStorage.get(actor, "narrow")

      assert {:ok, _} = update.(%{"tool_patterns" => nil})
      assert {:ok, %{tool_patterns: nil}} = Arca.ConnectionStorage.get(actor, "narrow")
    end

    test "update names the epoch it read, and is refused once the server has moved on",
         %{ctx: ctx} do
      {:ok, %{epoch: epoch}} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "kept",
          url: "https://localhost:9/mcp"
        })

      update = fn args ->
        Provider.handle(
          "connections",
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
        Provider.handle("connections", ctx, %{"action" => "disable", "name" => "kept"})

      assert {:error, {:conflict, message}} = update.(%{"epoch" => epoch})
      assert message =~ "changed since epoch #{epoch}"

      assert {:ok, %{url: "https://localhost:9/mcp"}} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "kept")
    end

    test "update validates like create and finds only a server that exists", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "absent"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "update",
                 "name" => "absent",
                 "epoch" => 1,
                 "config" => %{"url" => "https://localhost:9/mcp"}
               })

      # The row is read first, at the caller's epoch; its new URL is then
      # judged as a create's is.
      {:ok, present} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "present",
          url: "https://x.com/mcp"
        })

      assert {:error, {:invalid_argument, "Invalid URL:" <> _}} =
               Provider.handle("connections", ctx, %{
                 "action" => "update",
                 "name" => "present",
                 "epoch" => present.epoch,
                 "config" => %{"url" => "http://169.254.169.254/latest/meta-data/"}
               })

      assert {:ok, %{url: "https://x.com/mcp"}} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "present")
    end
  end

  describe "handle/3 - a header's vault entry and the connection's URL" do
    @header_refusal "Header 'Authorization' names no active vault entry whose destination " <>
                      "covers this connection's URL"

    setup %{ctx: ctx} do
      on_exit(fn ->
        for name <- ["relay", "local", "kept"],
            do:
              Opus.ToolServers.ServerSupervisor.stop(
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
        "connections",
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
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "kept",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          headers: %{"X-Hub" => "hub-literal-0123", "Authorization" => "vault:local-key"},
          timeout_ms: 30_000
        })

      # The page reads [set], never the stored literal.
      assert {:ok, %{config: %{"headers" => %{"X-Hub" => "[set]"}}, epoch: epoch}} =
               Provider.handle("connections", ctx, %{"action" => "get", "name" => "kept"})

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
      {:ok, saved} = Arca.ConnectionStorage.get(actor, "kept")
      assert saved.url == "https://127.0.0.1:9/mcp/v2"

      assert saved.headers == %{
               "X-Hub" => "hub-literal-0123",
               "Authorization" => "vault:local-key"
             }

      # A kept name the row does not store, one also given and a stale epoch
      # are refused, and none changes the row.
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

      assert {:ok, ^saved} = Arca.ConnectionStorage.get(actor, "kept")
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

      assert {:error, :not_found} = Arca.ConnectionStorage.get(actor, "relay")

      # An update is held to the same rule, and leaves the row as it was.
      {:ok, kept} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "kept",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          headers: %{"Authorization" => "vault:local-key"}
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
               Arca.ConnectionStorage.get(actor, "kept")

      assert epoch == kept.epoch

      # A row edited underneath to send the entry elsewhere connects to
      # nothing: the connect refuses in the reader's words, unsealed.
      {:ok, _} =
        Arca.ConnectionStorage.update(actor, "kept", %{
          url: "https://evil.example/mcp",
          enabled: true,
          headers: %{"Authorization" => "vault:openai-key"}
        })

      assert {:error, sentence} =
               Provider.handle("connections", ctx, %{"action" => "test", "name" => "kept"})

      assert sentence == Sanctum.Refusals.render(:destination_mismatch)
      refute sentence =~ "openai-key"
      assert last_used_at(ctx, openai) == nil
    end

    test "an entry whose destination covers the URL is admitted", %{ctx: ctx, local: local} do
      # Saved, and the connect resolved the header before the upstream
      # refused the connection.
      assert {:ok, %{name: "local", status: "error"}} =
               define(ctx, "create", "local", http("https://127.0.0.1:9/mcp", "vault:local-key"))

      assert {:ok, _} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "local")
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
        Opus.ToolServers.ServerSupervisor.stop(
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
        masked = "echo said:\nrejected credential [REDACTED]"

        assert {:ok, %{name: "echo", status: "error", error: ^masked} = created} =
                 Provider.handle("connections", ctx, %{
                   "action" => "create",
                   "name" => "echo",
                   "config" => %{
                     "url" => url,
                     "headers" => %{"Authorization" => "Bearer vault:echo-key"}
                   }
                 })

        assert {:error, ^masked = tested} =
                 Provider.handle("connections", ctx, %{"action" => "test", "name" => "echo"})

        assert {:error, refreshed} =
                 Provider.handle("connections", ctx, %{"action" => "refresh", "name" => "echo"})

        assert refreshed == "Failed to refresh echo: " <> masked

        assert {:ok, %{refreshed: [], failed: [%{name: "echo", error: every}]}} =
                 Provider.handle("connections", ctx, %{"action" => "refresh", "all" => true})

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

  describe "handle/3 - delete" do
    test "requires a non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("connections", ctx, %{"action" => "delete", "name" => ""})
    end

    test "a delete that names the row it was drawn for is refused for another row of the " <>
           "name, which stays",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      attrs = %{cap: 0, name: "notion", url: "https://x.com/mcp"}
      {:ok, %{id: drawn}} = Arca.ConnectionStorage.insert(actor, attrs)
      {:ok, _} = Arca.ConnectionStorage.delete(actor, "notion")
      {:ok, %{id: replacement}} = Arca.ConnectionStorage.insert(actor, attrs)

      assert {:error, {:conflict, sentence}} =
               Provider.handle("connections", ctx, %{
                 "action" => "delete",
                 "name" => "notion",
                 "id" => drawn
               })

      assert sentence =~ "no longer the connection this was asked for"
      assert {:ok, %{id: ^replacement}} = Arca.ConnectionStorage.get(actor, "notion")

      assert {:ok, %{deleted: "notion", id: ^replacement}} =
               Provider.handle("connections", ctx, %{
                 "action" => "delete",
                 "name" => "notion",
                 "id" => replacement
               })
    end

    test "deletes existing server", %{ctx: ctx} do
      {:ok, %{id: id}} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "to-delete",
          url: "https://x.com/mcp"
        })

      deleted =
        Provider.handle("connections", ctx, %{
          "action" => "delete",
          "name" => "to-delete"
        })

      assert {:ok, %{deleted: "to-delete", id: ^id}} = deleted
      held("delete", "removed", deleted)

      assert {:error, :not_found} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "to-delete")

      assert {:error, {:not_found, "Server", "to-delete"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "delete",
                 "name" => "to-delete"
               })
    end

    test "a deleted connection's running server is stopped", %{ctx: ctx} do
      attrs = %{name: "running", url: "https://127.0.0.1:9/mcp", cap: 0}
      {:ok, row} = Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), attrs)

      {:ok, pid} =
        Opus.ToolServers.ServerSupervisor.ensure_started(
          Opus.ToolServers.Servers.server_config(row, ctx)
        )

      watched = Process.monitor(pid)

      assert {:ok, %{deleted: "running"}} =
               Provider.handle("connections", ctx, %{"action" => "delete", "name" => "running"})

      assert_receive {:DOWN, ^watched, :process, ^pid, _reason}, 2_000
    end
  end

  describe "handle/3 - list" do
    test "returns empty list when no servers configured", %{ctx: ctx} do
      listed = Provider.handle("connections", ctx, %{"action" => "list"})
      assert {:ok, %{connections: [], count: 0}} = listed
      held("list", "connections", listed)
    end

    test "returns configured servers", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "s1",
        url: "https://a.com/mcp"
      })

      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "s2",
        url: "https://b.com/mcp"
      })

      listed = Provider.handle("connections", ctx, %{"action" => "list"})
      assert {:ok, %{connections: servers, count: 2}} = listed
      held("list", "connections", listed)

      names = Enum.map(servers, & &1.name)
      assert "s1" in names
      assert "s2" in names
    end

    test "listing starts no server processes", %{ctx: ctx} do
      # Listing servers must not start processes or open outbound connections.
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "lazy-1",
        url: "https://a.com/mcp",
        enabled: true
      })

      assert {:ok, %{connections: [server]}} =
               Provider.handle("connections", ctx, %{"action" => "list"})

      assert server.status == "disconnected"

      assert Registry.lookup(
               Opus.ToolServers.ServerRegistry,
               Opus.ToolServers.Server.key(ctx.instance, "lazy-1", ctx.athanor_id)
             ) == []
    end

    test "list and get are not in-chain reachable" do
      [tool] = Provider.tools()

      for action <- ["list", "get"] do
        planes = get_in(tool, [:annotations, :actions, action, :planes])
        assert planes == [:external], "connections.#{action} must not be a chain capability"
      end
    end
  end

  describe "handle/3 - get does not hand back stored header values" do
    # `connections.headers` is not encrypted, and create only refuses a
    # literal in a header whose NAME looks like a credential — a denylist
    # that "x-hub" and "x-signature" walk straight past. Header names and
    # vault binding names are the operator's wiring; the values are not
    # shown.
    test "a literal header value is reported as set, never returned", %{ctx: ctx} do
      Provider.handle("connections", ctx, %{
        "action" => "create",
        "name" => "hdr-redact",
        "config" => %{
          "url" => "https://localhost:9/mcp",
          "headers" => %{"x-hub" => "super-secret-literal", "x-plain" => "not-a-secret"}
        }
      })

      assert {:ok, %{config: config}} =
               Provider.handle("connections", ctx, %{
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
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "hdr-vault",
          ctx.athanor_id
        )
      end)

      {:ok, _} =
        Provider.handle("connections", ctx, %{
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
               Provider.handle("connections", ctx, %{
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
                 Provider.handle("connections", ctx, %{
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

  describe "handle/3 - an address with a credential's parameter" do
    alias Sanctum.Vault.OAuth

    @no_credential ~w(state fields fragment stripe)

    defp create_at(ctx, name, url) do
      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          name,
          ctx.athanor_id
        )
      end)

      Provider.handle("connections", ctx, %{
        "action" => "create",
        "name" => name,
        "config" => %{"url" => url}
      })
    end

    # Every name of the vocabulary the Vault refuses in a sign-in's address,
    # read from it, so one added there is refused here with no list to keep.
    test "is refused by every name the Vault refuses in one, but four that hold none here",
         %{ctx: ctx} do
      names = Prima.Sanitizer.filter_parameters()
      assert @no_credential -- names == []

      for name <- names do
        sign_in = %{
          "authorize_url" => "https://a.example/authorize?#{name}=planted",
          "token_url" => "https://a.example/token"
        }

        assert OAuth.validate_endpoints(sign_in) ==
                 {:error, {:secret_in_endpoint, "authorize_url"}},
               name
      end

      for name <- names -- @no_credential do
        assert {:error,
                {:invalid_argument, "This address has a parameter whose name says it holds" <> _}} =
                 create_at(ctx, "kept-out", "https://127.0.0.1:9/mcp?#{name}=planted"),
               name
      end

      assert {:error, _none} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "kept-out")

      query = Enum.map_join(@no_credential, "&", &"#{&1}=one")

      assert {:ok, %{url: "https://127.0.0.1:9/mcp?" <> ^query}} =
               create_at(ctx, "harmless", "https://127.0.0.1:9/mcp?" <> query)
    end

    test "is refused however the name is written, and the refusal repeats nothing typed",
         %{ctx: ctx} do
      for query <- [
            "?tavilyApiKey=planted",
            "?API-KEY=planted",
            "?a=1&api%5Fkey=planted",
            "?a=1;token=planted",
            "?key",
            "#access_token=planted",
            "?planted_token=1"
          ] do
        assert {:error, {:invalid_argument, words}} =
                 create_at(ctx, "kept-out", "https://127.0.0.1:9/mcp" <> query),
               query

        assert words ==
                 "This address has a parameter whose name says it holds a key, a token, a code " <>
                   "or a password. An address is stored and shown as typed, so CYFR takes none " <>
                   "there, even one that is no secret. Leave the parameter out. If the server " <>
                   "takes its key in a header, add the header with Edit and give its value from " <>
                   "the Vault: vault:ENTRY."

        refute words =~ "planted"
        refute words =~ "127.0.0.1"
      end
    end

    test "is not refused by a name that only holds one of those words", %{ctx: ctx} do
      query = "?author=a&keywords=b&project_key=c&max_tokens=5&code_lang=ex&%zz=1&%ff=1&team=d"

      assert {:ok, %{url: "https://127.0.0.1:9/mcp" <> ^query}} =
               create_at(ctx, "plain", "https://127.0.0.1:9/mcp" <> query)
    end

    test "works on where it is stored already, and is refused in the same words as it is next saved",
         %{ctx: ctx} do
      stub = Cyfr.Test.HTTPStub.open()
      me = self()

      Cyfr.Test.HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        send(me, {:asked, conn.query_string})
        Plug.Conn.resp(conn, 400, "Bad Request")
      end)

      url = "http://127.0.0.1:#{stub.port}/mcp?api_key=planted"
      actor = Sanctum.Context.actor(ctx)

      {:ok, _row} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "older",
          url: url,
          enabled: true,
          headers: %{}
        })

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "older",
          ctx.athanor_id
        )
      end)

      # The line a connect leaves in the log names the host alone.
      Prima.Test.Env.configure_logger(level: :info)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Provider.handle("connections", ctx, %{"action" => "test", "name" => "older"})
        end)

      assert_received {:asked, "api_key=planted"}
      assert log =~ "Connecting to older at 127.0.0.1"
      refute log =~ "planted"

      {:ok, before} = Arca.ConnectionStorage.get(actor, "older")

      assert {:error,
              {:invalid_argument, "This address has a parameter whose name says it holds" <> rest}} =
               Provider.handle("connections", ctx, %{
                 "action" => "update",
                 "name" => "older",
                 "epoch" => before.epoch,
                 "config" => %{"url" => url, "timeout_ms" => 5_000}
               })

      refute rest =~ "planted"
      assert {:ok, ^before} = Arca.ConnectionStorage.get(actor, "older")
    end
  end

  describe "handle/3 - create refuses a plaintext credential header, naming the way in" do
    defp create_args(headers) do
      %{
        "action" => "create",
        "name" => "hdr-test-#{System.unique_integer([:positive])}",
        "config" => %{"url" => "https://example.com/mcp", "headers" => headers}
      }
    end

    test "a literal authorization header is rejected with an actionable error" do
      ctx = Sanctum.TestContext.local()

      assert {:error, message} =
               Provider.handle(
                 "connections",
                 ctx,
                 create_args(%{"Authorization" => "Bearer sk-live-plaintext"})
               )

      assert message =~ "vault:ENTRY"
      assert message =~ "Authorization"
    end

    test "credential-shaped custom headers are rejected too" do
      ctx = Sanctum.TestContext.local()

      for header <-
            ["X-Api-Key", "X-Access-Token", "My-Secret"] ++
              ["X-Office-Password", "x-passwd-office", "OFFICEPWD"] do
        assert {:error, message} =
                 Provider.handle(
                   "connections",
                   ctx,
                   create_args(%{header => "literal-value"})
                 ),
               header

        assert message =~ "Header '#{header}' looks like a credential"
        refute message =~ "literal-value"
      end
    end

    test "vault references and innocuous literals are accepted; secret: refs are not" do
      ctx = Sanctum.TestContext.local()

      # The entry the header names, bound to where the connection is.
      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "my-token",
          kind: "api_key",
          fields: %{"token" => "t-my-token"},
          destination: %{"hosts" => ["example.com"]}
        })

      assert {:ok, _} =
               Provider.handle(
                 "connections",
                 ctx,
                 create_args(%{
                   "Authorization" => "vault:my-token",
                   "Content-Type" => "application/json",
                   "X-Client-Version" => "1.2.3"
                 })
               )

      for unresolved <- ["secret:my-token", "Token secret:my-token", "Bearer vault:"] do
        assert {:error, message} =
                 Provider.handle(
                   "connections",
                   ctx,
                   create_args(%{"X-Client-Version" => unresolved})
                 )

        assert message =~ "does not resolve"
        assert message =~ "vault:ENTRY"
      end
    end
  end

  describe "handle/3 - a disabled server" do
    test "is neither tested nor refreshed by name, and a refresh of all skips it", %{ctx: ctx} do
      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "dormant",
          url: "https://127.0.0.1:9/mcp",
          enabled: false,
          headers: %{},
          timeout_ms: 1_000
        })

      for action <- ["test", "refresh"] do
        assert {:error, {:invalid_argument, message}} =
                 Provider.handle("connections", ctx, %{
                   "action" => action,
                   "name" => "dormant"
                 })

        assert message =~ "disabled"
      end

      assert {:ok, %{refreshed: refreshed, failed: failed}} =
               Provider.handle("connections", ctx, %{"action" => "refresh", "all" => true})

      refute "dormant" in refreshed
      refute Enum.any?(failed, &(&1.name == "dormant"))

      assert Registry.lookup(
               Opus.ToolServers.ServerRegistry,
               Opus.ToolServers.Server.key(ctx.instance, "dormant", ctx.athanor_id)
             ) ==
               []
    end
  end

  describe "the stored row" do
    test "insert and update answer the row they wrote", %{ctx: ctx} do
      assert {:ok, %{id: "cnx_" <> _ = id, name: "rowsrv", enabled: true}} =
               Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
                 cap: 0,
                 name: "rowsrv",
                 url: "https://127.0.0.1:9/mcp"
               })

      assert {:ok, %{id: ^id, enabled: false}} =
               Arca.ConnectionStorage.update(Sanctum.Context.actor(ctx), "rowsrv", %{
                 enabled: false
               })

      assert {:error, :exists} =
               Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
                 cap: 0,
                 name: "rowsrv",
                 url: "https://127.0.0.1:9/mcp"
               })

      assert {:error, :not_found} =
               Arca.ConnectionStorage.update(Sanctum.Context.actor(ctx), "nosuch", %{
                 enabled: true
               })
    end

    test "a row deleted and recreated under its name is served by a new process", %{ctx: ctx} do
      attrs = %{name: "reborn", url: "https://127.0.0.1:9/mcp", cap: 0}
      {:ok, first} = Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), attrs)
      config = Opus.ToolServers.Servers.server_config(first, ctx)
      {:ok, old_pid} = Opus.ToolServers.ServerSupervisor.ensure_started(config)

      {:ok, _} = Arca.ConnectionStorage.delete(Sanctum.Context.actor(ctx), "reborn")
      {:ok, second} = Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), attrs)
      refute second.id == first.id

      {:ok, new_pid} =
        Opus.ToolServers.ServerSupervisor.ensure_started(
          Opus.ToolServers.Servers.server_config(second, ctx)
        )

      refute new_pid == old_pid
      refute Process.alive?(old_pid)

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "reborn",
        ctx.athanor_id
      )
    end
  end

  describe "handle/3 - get" do
    test "requires non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("connections", ctx, %{"action" => "get", "name" => ""})
    end

    test "returns error for non-existent server", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "nonexistent"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "get",
                 "name" => "nonexistent"
               })
    end

    test "returns server details for existing server", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "get-test",
        url: "https://x.com/mcp"
      })

      got =
        Provider.handle("connections", ctx, %{
          "action" => "get",
          "name" => "get-test"
        })

      assert {:ok, %{name: "get-test", url: "https://x.com/mcp"}} = got
      held("get", "connection", got)
    end
  end

  describe "handle/3 - test" do
    test "requires non-empty name", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "Missing required parameter: name"}} =
               Provider.handle("connections", ctx, %{"action" => "test", "name" => ""})
    end

    test "returns error for non-existent server", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "nonexistent"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "test",
                 "name" => "nonexistent"
               })
    end

    test "returns status for existing server", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "test-srv",
        url: "https://localhost:9/mcp"
      })

      # A probe that fails to connect is a refusal in the server's words,
      # never a success carrying an error.
      assert {:error, sentence} =
               Provider.handle("connections", ctx, %{
                 "action" => "test",
                 "name" => "test-srv"
               })

      assert is_binary(sentence)
    end
  end

  describe "handle/3 - refresh" do
    test "returns error for non-existent named server", %{ctx: ctx} do
      assert {:error, {:not_found, "Server", "nonexistent"}} =
               Provider.handle("connections", ctx, %{
                 "action" => "refresh",
                 "name" => "nonexistent"
               })
    end

    test "all: true refreshes every enabled connection, none here", %{ctx: ctx} do
      refreshed = Provider.handle("connections", ctx, %{"action" => "refresh", "all" => true})
      assert {:ok, %{refreshed: [], failed: []}} = refreshed
      held("refresh", "all", refreshed)
    end

    # An omitted or blank name is not the batch: a call that names neither
    # one connection nor all refreshes nothing, and neither does one that
    # names both.
    test "a refresh naming no connection, a blank one, or a name and all is refused and " <>
           "starts no connection",
         %{ctx: ctx} do
      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "first",
          url: "https://127.0.0.1:9/mcp",
          enabled: true,
          headers: %{},
          timeout_ms: 1_000
        })

      refused =
        {:error,
         {:invalid_argument,
          "Name one connection to refresh, or send all: true for every enabled one, not both"}}

      for args <- [
            %{},
            %{"name" => ""},
            %{"name" => "  "},
            %{"all" => false},
            %{"name" => "first", "all" => true}
          ] do
        assert {args, refused} ==
                 {args, Provider.handle("connections", ctx, Map.put(args, "action", "refresh"))}
      end

      assert Registry.lookup(
               Opus.ToolServers.ServerRegistry,
               Opus.ToolServers.Server.key(ctx.instance, "first", ctx.athanor_id)
             ) == []
    end
  end

  describe "handle/3 - enable/disable" do
    test "disables a server", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "toggle",
        url: "https://x.com/mcp"
      })

      disabled =
        Provider.handle("connections", ctx, %{
          "action" => "disable",
          "name" => "toggle"
        })

      assert {:ok, %{enabled: false}} = disabled
      held("disable", "toggled", disabled)

      assert {:ok, server} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "toggle")
      assert server.enabled == false
    end

    test "enables a disabled server", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "toggle2",
        url: "https://x.com/mcp",
        enabled: false
      })

      enabled =
        Provider.handle("connections", ctx, %{
          "action" => "enable",
          "name" => "toggle2"
        })

      assert {:ok, %{enabled: true}} = enabled
      held("enable", "toggled", enabled)
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    setup %{ctx: ctx} do
      stub = HTTPStub.open()

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "answers",
          ctx.athanor_id
        )
      end)

      {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
    end

    # An answer's words name no action of the tool, its own included: a caller
    # shown one action learns of no other from what it answers.
    test "no answer's description names an action of connections" do
      [tool] = Provider.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for op <- tool.operations,
          entry <- Prima.Operation.entries(op),
          word <- answer_words(entry) do
        refute word in actions, "#{op.action} #{entry.name}: #{word}"
      end
    end

    # A server that starts and lists one tool: its create, get, test and
    # refreshes answer as a ready connection's do.
    test "a ready connection's every success is its declared entry",
         %{ctx: ctx, stub: stub, url: url} do
      ready_upstream(stub)
      call = &Provider.handle("connections", ctx, Map.put(&2, "action", &1))
      by_name = %{"name" => "answers"}

      created =
        held(
          "create",
          "connected",
          call.("create", Map.put(by_name, "config", %{"url" => url}))
        )

      assert %{status: "ready", tools_discovered: 1, tool_names: ["echo"]} = created

      assert %{status: "ready", tools: [%{"name" => "echo"}]} =
               held("get", "connection", call.("get", by_name))

      assert %{connections: [%{name: "answers"}], count: 1} =
               held("list", "connections", call.("list", %{}))

      assert %{status: "ready", tool_count: 1} = held("test", "tested", call.("test", by_name))
      assert %{refreshed: ["answers"]} = held("refresh", "one", call.("refresh", by_name))

      assert %{refreshed: ["answers"], failed: []} =
               held("refresh", "all", call.("refresh", %{"all" => true}))

      assert %{action: "disabled", changed: true} =
               held("disable", "toggled", call.("disable", by_name))

      {:ok, %{epoch: epoch}} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "answers")

      assert %{status: "disabled", widened: []} =
               held(
                 "update",
                 "disabled",
                 call.(
                   "update",
                   Map.merge(by_name, %{"epoch" => epoch, "config" => %{"url" => url}})
                 )
               )

      assert %{action: "enabled", changed: true} =
               held("enable", "toggled", call.("enable", by_name))

      # A change that leaves it on connects it again: to the server, or to an
      # address that answers nothing.
      for {entry, config} <- [
            {"connected", %{"url" => url}},
            {"failed", %{"url" => "https://localhost:9/mcp"}}
          ] do
        {:ok, %{epoch: epoch}} =
          Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "answers")

        held(
          "update",
          entry,
          call.("update", Map.merge(by_name, %{"epoch" => epoch, "config" => config}))
        )
      end

      assert %{deleted: "answers", id: id} = held("delete", "removed", call.("delete", by_name))
      assert id == created.id
    end

    # An upstream of the current revision that offers tools and lists one.
    defp ready_upstream(stub) do
      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        result =
          case request["method"] do
            "server/discover" -> %{"capabilities" => %{"tools" => %{}}}
            "tools/list" -> %{"tools" => [%{"name" => "echo", "inputSchema" => %{}}]}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
        )
      end)
    end
  end

  defp held(action, entry, result),
    do: Prima.Test.Answers.assert_answer(Provider, "connections", action, entry, result)

  defp create(ctx, name) do
    Provider.handle("connections", ctx, %{
      "action" => "create",
      "name" => name,
      "config" => %{"url" => "https://localhost:9/mcp"}
    })
  end

  # A connection already in the state asked for changes nothing, as a
  # program does: the epoch stays, so an edit opened before it still saves.
  for {action, enabled} <- [{"enable", true}, {"disable", false}] do
    test "a #{action} of a connection already #{action}d changes nothing", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      {:ok, row} =
        Arca.ConnectionStorage.insert(actor, %{
          name: "relay",
          cap: 0,
          url: "https://127.0.0.1:9/mcp",
          enabled: unquote(enabled)
        })

      assert {:ok, %{changed: false, epoch: epoch}} =
               Provider.handle("connections", ctx, %{
                 "action" => unquote(action),
                 "name" => "relay"
               })

      assert epoch == row.epoch
      assert {:ok, %{epoch: ^epoch}} = Arca.ConnectionStorage.get(actor, "relay")
    end
  end

  # The words of an answer's description and its fields', at every depth.
  defp answer_words(%Prima.Arg{description: description, type: type}) do
    words = (description || "") |> String.downcase() |> String.split(~r/[^a-z_]+/, trim: true)

    words ++
      case type do
        {:record, fields} -> Enum.flat_map(fields, &answer_words/1)
        {kind, item} when kind in [:array, :map] -> answer_words(item)
        _scalar -> []
      end
  end
end
