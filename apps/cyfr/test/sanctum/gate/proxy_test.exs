# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.ProxyTest.Stub do
  @moduledoc false
  # A proxy that answers from the name alone, so a case can see that the
  # table asked the installed port and nothing else.
  @behaviour Sanctum.Proxy

  @impl true
  def server_row(_ctx, _name), do: {:error, :not_found}

  @impl true
  def resolve("stub:closed", _ctx, _plane, _opts),
    do: {:error, {:invalid_argument, "Server 'stub' is disabled"}}

  def resolve("stub:" <> tool, _ctx, _plane, _opts), do: {:ok, {:stub, tool}}
  def resolve(_name, _ctx, _plane, _opts), do: {:error, :not_external}

  @impl true
  def dispatch({:stub, tool}, _ctx, _args, plane, _opts),
    do: {:ok, %{"answered_by" => "stub", "tool" => tool, "plane" => Atom.to_string(plane)}}

  @impl true
  def list_external_tools(_ctx),
    do: [%{"name" => "stub:echo", "description" => "stub", "inputSchema" => %{}}]

  @impl true
  def list_external_tools(ctx, _server_names),
    do: [
      %{
        server_name: "stub",
        server_digest: nil,
        tool_patterns: ["*"],
        tools: list_external_tools(ctx)
      }
    ]
end

defmodule Sanctum.Gate.ProxyTest.Partial do
  @moduledoc false
  def list_external_tools(_ctx), do: []
end

defmodule Sanctum.Gate.ProxyTest do
  @moduledoc """
  The proxied-tool port: declared by the gate, implemented by the
  transport, written once at boot, and the only way the operation table
  reaches the tools an athanor's external servers define.

  The port owns a `:persistent_term`, so these cases are synchronous and
  put back the implementation the boot installed.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.HTTPStub
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Sanctum.Proxy
  alias Sanctum.Gate.ProxyTest.{Partial, Stub}

  setup do
    installed = Proxy.impl!()
    on_exit(fn -> Proxy.install!(installed) end)
    :ok
  end

  test "the one implementation is the transport's external half, and it declares the port" do
    assert Proxy.impl!() == Emissary.External.Proxy

    behaviours =
      Emissary.External.Proxy.__info__(:attributes)
      |> Keyword.get_values(:behaviour)
      |> List.flatten()

    assert Sanctum.Proxy in behaviours
  end

  test "an uninstalled port raises where it is asked" do
    Sanctum.TestContext.uninstall_port(Proxy)

    error = assert_raise Proxy.NotInstalledError, fn -> Proxy.impl!() end
    assert error.message =~ "Sanctum.Proxy.install!/1"
  end

  test "an install that does not answer every callback is refused, and changes nothing" do
    for module <- [Partial, Sanctum.Gate.ProxyTest.NoSuchModule] do
      assert_raise ArgumentError, ~r/does not implement Sanctum.Proxy: missing/, fn ->
        Proxy.install!(module)
      end
    end

    assert Proxy.impl!() == Emissary.External.Proxy
  end

  describe "the operation table asks the installed port" do
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Proxy.install!(Stub)
      {:ok, ctx: Sanctum.TestContext.local()}
    end

    test "a proxied name is dispatched to it, from the caller's plane", %{ctx: ctx} do
      assert {:ok, %{"answered_by" => "stub", "tool" => "echo", "plane" => "external"}} =
               Sanctum.Gate.call_external("stub:echo", ctx, %{})
    end

    test "a name the port resolves is admitted, then dispatched: one decision", %{ctx: ctx} do
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}

      assert {:ok, %{"answered_by" => "stub"}} =
               Sanctum.Gate.call_external("stub:echo", ctx, %{})

      assert {:ok, [decision]} =
               Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

      assert decision.tool == "stub:echo"
      assert decision.admission == :admitted
      assert decision.completion == :succeeded
    end

    test "a name the port refuses to resolve is refused at admission, never dispatched",
         %{ctx: ctx} do
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}

      assert {:error, %Prima.Refusal{stage: :admission, class: :invalid_argument}} =
               Sanctum.Gate.call_external("stub:closed", ctx, %{})

      assert {:ok, [decision]} =
               Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

      assert decision.admission == :refused
      assert decision.refusal_class == :invalid_argument
      assert decision.completion == nil
    end

    test "a name the port does not know is an unknown tool", %{ctx: ctx} do
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                class: :not_found,
                reason: {:unknown_tool, "other:echo"},
                message: "Unknown tool: other:echo"
              }} = Sanctum.Gate.call_external("other:echo", ctx, %{})
    end

    test "the tool listing carries the port's proxied tools", %{ctx: ctx} do
      assert {:ok, %{tools: tools}} =
               Sanctum.Providers.System.handle("tools", ctx, %{"action" => "list"})

      assert Enum.any?(tools, &(&1["name"] == "stub:echo"))
    end
  end

  # The installed port lists the tools of both tables a server lives in:
  # a connection's, reached at its URL, and a program's whose `talk` is
  # `mcp`, run on the scripted backends service. A program that talks
  # another way serves no tools, though its command would answer as an
  # MCP server if spoken to as one.
  describe "the installed port's listing" do
    @root :crypto.strong_rand_bytes(32)

    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Arca.Cache.init()

      ctx = Sanctum.TestContext.local()
      fake = Scripted.start(self(), @root)

      on_exit(fn ->
        Arca.ControlPlane.forget_generation(Arca.Test.SuiteBoot.instance())
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      end)

      Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
      assert_receive {:control, "hello", %{"g" => 1}, _fields}, 2_000
      assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000

      Emissary.External.Proxy.invalidate_external_tools_cache(ctx)
      on_exit(fn -> Emissary.External.Proxy.invalidate_external_tools_cache(ctx) end)

      {:ok, ctx: ctx, fake: fake}
    end

    test "names a connection's tools and an mcp program's, and none of a terminal program's",
         %{ctx: ctx, fake: fake} do
      actor = Sanctum.Context.actor(ctx)
      stub = HTTPStub.open()

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}}}

            "tools/list" ->
              %{"tools" => [%{"name" => "probe", "inputSchema" => %{"type" => "object"}}]}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      {:ok, _connection} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "upstream",
          url: "http://127.0.0.1:#{stub.port}/mcp",
          console: true
        })

      {:ok, mcp} =
        Arca.ProgramStorage.insert(actor, %{
          cap: 0,
          name: "gh",
          talk: "mcp",
          command: "npx -y @modelcontextprotocol/server-github",
          timeout_ms: 5_000,
          console: true
        })

      {:ok, terminal} =
        Arca.ProgramStorage.insert(actor, %{
          cap: 0,
          name: "term",
          talk: "terminal",
          command: "npx -y @modelcontextprotocol/server-github",
          timeout_ms: 5_000,
          console: true
        })

      Scripted.tools(fake, mcp.id, ["search", "issues"])
      Scripted.tools(fake, terminal.id, ["shell"])

      assert {:ok, %{tools: tools}} =
               Sanctum.Providers.System.handle("tools", ctx, %{"action" => "list"})

      outside = for %{"name" => name} <- tools, String.contains?(name, ":"), do: name
      assert Enum.sort(outside) == ["gh:issues", "gh:search", "upstream:probe"]

      # Discovery started no client for the terminal program: the listing
      # alone cannot say, since the gate resolves every listed name again.
      assert Registry.lookup(
               Opus.Programs.Mcp.Registry,
               Opus.Programs.Mcp.key(ctx.instance, terminal.name, ctx.athanor_id)
             ) == []

      # The box's teardown waits for every owner to be released, and a
      # program's MCP process holds one while it runs.
      Opus.Programs.Mcp.stop(ctx.instance, mcp.name, ctx.athanor_id)
    end

    # The two tables are read one after the other: a connection replaced
    # by a program of its name between the reads is in the first read and
    # its successor in the second. The name lists one server, the one it
    # resolves to, and the replaced connection's client is never started.
    test "a name replaced between the two reads lists its one server and starts no other",
         %{ctx: ctx, fake: fake} do
      actor = Sanctum.Context.actor(ctx)
      stub = HTTPStub.open()
      test = self()

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        send(test, :replaced_connection_asked)
        Plug.Conn.resp(conn, 500, "")
      end)

      {:ok, _connection} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "dup",
          url: "http://127.0.0.1:#{stub.port}/mcp"
        })

      # Right after the connections are read, in the reading process.
      handler = "proxy-test-replace-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measures, meta, _config ->
          if meta.source == "connections" and Process.delete(:replace_armed) do
            {:ok, _gone} = Arca.ConnectionStorage.delete(actor, "dup")

            {:ok, program} =
              Arca.ProgramStorage.insert(actor, %{
                cap: 0,
                name: "dup",
                talk: "mcp",
                command: "npx -y @modelcontextprotocol/server-github",
                timeout_ms: 5_000
              })

            Scripted.tools(fake, program.id, ["search"])
            Process.put(:replacement, program)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      Process.put(:replace_armed, true)
      listings = Emissary.External.Proxy.list_external_tools(ctx, ["dup"])
      program = Process.get(:replacement)
      assert %{id: _} = program

      assert [%{server_name: "dup", tools: tools}] = listings
      assert Enum.map(tools, & &1["name"]) == ["dup:search"]

      refute_received :replaced_connection_asked

      assert Registry.lookup(
               Emissary.External.ServerRegistry,
               Emissary.External.Server.key(ctx.instance, "dup", ctx.athanor_id)
             ) == []

      Opus.Programs.Mcp.stop(ctx.instance, "dup", ctx.athanor_id)
    end

    # A connection deleted, or replaced by a program of its name, right
    # after the read that resolves its name and before its server starts:
    # the read after the start sees the row gone and stops what the start
    # put up, so no server of it runs, nothing is asked of its URL, and the
    # listing does not name it.
    for replaced_by <- [:nothing, :program] do
      test "a connection gone between its read and its start leaves no server of it (#{replaced_by})",
           %{ctx: ctx} do
        actor = Sanctum.Context.actor(ctx)
        name = "gone-#{System.unique_integer([:positive])}"
        stub = HTTPStub.open()
        test = self()

        HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
          send(test, :gone_connection_asked)
          Plug.Conn.resp(conn, 503, "")
        end)

        {:ok, _connection} =
          Arca.ConnectionStorage.insert(actor, %{
            cap: 0,
            name: name,
            url: "http://127.0.0.1:#{stub.port}/mcp"
          })

        # At the first read of the row by its name, which resolves it.
        armed = :atomics.new(1, [])
        handler = "proxy-test-gone-#{name}"

        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measures, meta, _config ->
            if meta.source == "connections" and name in (meta[:params] || []) and
                 :atomics.compare_exchange(armed, 1, 0, 1) == :ok do
              {:ok, _gone} = Arca.ConnectionStorage.delete(actor, name)

              if unquote(replaced_by) == :program do
                {:ok, _program} =
                  Arca.ProgramStorage.insert(actor, %{
                    cap: 0,
                    name: name,
                    talk: "mcp",
                    command: "npx -y @modelcontextprotocol/server-github"
                  })
              end
            end
          end,
          nil
        )

        on_exit(fn -> :telemetry.detach(handler) end)

        assert Emissary.External.Proxy.list_external_tools(ctx, [name]) == []
        assert :atomics.get(armed, 1) == 1

        for {pid, _registration} <-
              Registry.lookup(
                Emissary.External.ServerRegistry,
                Emissary.External.Server.key(ctx.instance, name, ctx.athanor_id)
              ),
            do: refute(Process.alive?(pid))

        refute_received :gone_connection_asked
      end
    end

    # A program that talks mcp, deleted right after the read that resolves
    # its name and before its client starts: the read after the start sees
    # the row gone and stops the client the start put up.
    test "a program gone between its read and its start leaves no client of it", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      name = "gone-#{System.unique_integer([:positive])}"

      {:ok, _program} =
        Arca.ProgramStorage.insert(actor, %{
          cap: 0,
          name: name,
          talk: "mcp",
          command: "npx -y @modelcontextprotocol/server-github"
        })

      # At the first read of the row by its name, which resolves it.
      armed = :atomics.new(1, [])
      handler = "proxy-test-gone-#{name}"

      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measures, meta, _config ->
          if meta.source == "programs" and name in (meta[:params] || []) and
               :atomics.compare_exchange(armed, 1, 0, 1) == :ok do
            {:ok, _gone} = Arca.ProgramStorage.delete(actor, name)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert Emissary.External.Proxy.list_external_tools(ctx, [name]) == []
      assert :atomics.get(armed, 1) == 1

      for {pid, _registration} <-
            Registry.lookup(
              Opus.Programs.Mcp.Registry,
              Opus.Programs.Mcp.key(ctx.instance, name, ctx.athanor_id)
            ),
          do: refute(Process.alive?(pid))
    end
  end
end
