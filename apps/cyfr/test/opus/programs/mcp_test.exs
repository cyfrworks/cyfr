# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.McpTest do
  @moduledoc """
  `Opus.Programs.Mcp`, the MCP client of a program whose talk is `mcp`,
  against a program that answers as an MCP server over stdio does
  (`Cyfr.Test.ScriptedBackends`): its `tools/list` pages under
  `nextCursor`, which the connect follows to the last page, a call it
  cannot serve is answered with a JSON-RPC error, which the call answers
  as a failure, its tools are listed and named on an API key as
  `<row>:<tool>`, and a program of another talk has no client.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs.Mcp

  @root :crypto.strong_rand_bytes(32)
  @secret "ghp_program-test-secret-0123456789"
  @tools ~w(search issues pulls)

  setup do
    Cyfr.Test.Sandbox.setup!()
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

    {:ok, _entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "gh-token",
        kind: "api_key",
        fields: %{"token" => @secret},
        destination: %{"hosts" => ["api.example.com"]},
        disclose: true
      })

    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "gh",
        talk: "mcp",
        command: "npx -y @modelcontextprotocol/server-github",
        env: %{"GITHUB_TOKEN" => "vault:gh-token"},
        timeout_ms: 5_000,
        console: true
      })

    Scripted.set(fake, :tools, %{row.id => @tools})
    {:ok, ctx: ctx, fake: fake, row: row}
  end

  defp server_pid(ctx, row) do
    [{pid, _digest}] =
      Registry.lookup(
        Mcp.Registry,
        Mcp.key(ctx.instance, row.name, ctx.athanor_id)
      )

    pid
  end

  # The server's process asked again for, as the server asks for it.
  defp ask_again(pid) do
    %{lifetime: lifetime} = :sys.get_state(pid)
    Opus.Programs.box_open(lifetime, pid, %{}, System.system_time(:millisecond) + 10_000)
  end

  defp close_process(pid) do
    %{lifetime: lifetime} = :sys.get_state(pid)
    Opus.Programs.box_close(lifetime)
  end

  test "an mcp program's tools are listed and one is called", %{ctx: ctx, row: row} do
    assert {:ok, pid} = Mcp.started(row, ctx)
    assert {:ok, tools} = Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id)
    assert Enum.map(tools, & &1["name"]) == @tools

    assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})
  end

  # CYFR speaks MCP only to a program whose talk is mcp: a terminal
  # program has no client, and none is started for it.
  test "a program whose talk is terminal is refused a client", %{ctx: ctx} do
    {:ok, terminal} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "shell",
        talk: "terminal",
        command: "bash"
      })

    assert {:error, {:invalid_argument, sentence}} = Mcp.started(terminal, ctx)
    assert sentence =~ "'shell' is no MCP program"

    assert Registry.lookup(Mcp.Registry, Mcp.key(ctx.instance, "shell", ctx.athanor_id)) == []
    refute_received {:session, "open", _wire, _fields}
  end

  test "a second ask for a running lifetime answers the same process, and one for a closed lifetime is refused",
       %{ctx: ctx, fake: fake, row: row} do
    assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)
    assert [{session, %{running: true}}] = Map.to_list(Scripted.sessions(fake, row.id))

    assert {:ok, %{session: ^session, resumed: true}} = ask_again(pid)

    assert close_process(pid) == :ok
    assert {:error, {:refused, :lifetime_over, _boot}} = ask_again(pid)
    assert [{^session, %{running: false}}] = Map.to_list(Scripted.sessions(fake, row.id))

    # The next call starts the program afresh, as another lifetime.
    assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})

    assert [_next] = for({id, %{running: true}} <- Scripted.sessions(fake, row.id), do: id)
  end

  test "a tool server opens through the box, which sends nothing without its slot",
       %{ctx: ctx, fake: fake, row: row} do
    assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)
    assert_receive {:session, "open", _wire, _fields}, 2_000
    Scripted.end_sessions(fake, row.id)
    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

    assert {:error, _sentence} = Mcp.call_tool(pid, "search", %{})
    refute_received {:session, "open", _wire, _fields}
    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
  end

  test "a listing paged one tool a page is followed to its last page", %{ctx: ctx, row: row} do
    assert {:ok, tools} = Mcp.ensure_started(row, ctx)
    assert Enum.map(tools, & &1["name"]) == @tools

    for _page <- @tools, do: assert_receive({:invoke, "tools/list", _fields})
    refute_received {:invoke, "tools/list", _fields}
  end

  test "a call the program answers with a JSON-RPC error fails, saying so",
       %{ctx: ctx, fake: fake, row: row} do
    assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)

    # The program no longer serves `pulls`, as one upgraded underneath.
    Scripted.set(fake, :tools, %{row.id => ["search"]})

    assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})

    # The program's own message, not a result read as success, tagged as
    # its own words (`Prima.Refusal.outside?/1`).
    assert {:error, {:outside_error, "Unknown tool: pulls"}} = Mcp.call_tool(pid, "pulls", %{})
  end

  # The program's owner lapsed at the service, its lease run out with no
  # renewal (a machine that slept past it), and a person's call reaches it
  # before any renewal does: the call is answered, and so is the next, by
  # the same server process, with nothing restarted.
  test "a call that finds the program's owner lapsed at the service is answered, and so is the next",
       %{ctx: ctx, fake: fake, row: row} do
    assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)

    assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})

    Scripted.expire(fake)

    assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})

    assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})

    assert server_pid(ctx, row) == pid
  end

  # A program states what it offers in `initialize`'s answer: one with no
  # tools connects and is never asked for them, and its resources and
  # prompts are listed, read and got.
  test "a program that declares resources and prompts and no tools connects, and they are " <>
         "listed, read and got",
       %{ctx: ctx, fake: fake, row: row} do
    Scripted.set(fake, :offers, %{row.id => ["resources", "prompts"]})
    assert {:ok, []} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)

    assert {:ok,
            %{
              "resources" => [%{"uri" => "file:///readme"}],
              "resourceTemplates" => [%{"uriTemplate" => "file:///{path}"}]
            }} = Mcp.offering(pid, {:resources, :list})

    assert {:ok, %{"contents" => [%{"text" => "read file:///notes"}]}} =
             Mcp.offering(pid, {:resources, :read, "file:///notes"})

    assert {:ok, %{"prompts" => [%{"name" => "greet"}]}} = Mcp.offering(pid, {:prompts, :list})

    assert {:ok, %{"messages" => [%{"role" => "user", "content" => %{"text" => "greet me"}}]}} =
             Mcp.offering(pid, {:prompts, :get, "greet", %{"who" => "me"}})

    assert_receive {:invoke, "initialize", _fields}
    refute_received {:invoke, "tools/list", _fields}
  end

  # A reinitialize opens the program's session again, which resumes while
  # its process runs and is then not initialized again: what the program
  # declared at its start still stands, and its tools are listed.
  test "a reinitialize whose program's session resumes keeps what the program declared",
       %{ctx: ctx, row: row} do
    assert {:ok, tools} = Mcp.ensure_started(row, ctx)

    assert {:ok, :ready} = Mcp.reinitialize(ctx.instance, row.name, ctx.athanor_id)

    assert {:ok, ^tools} = Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id)

    assert Enum.map(tools, & &1["name"]) == @tools
  end

  test "the first answer gets the configured wait within the remaining connect time" do
    assert Mcp.program_initialize_wait(20_000, 36_000) == 20_000
    assert Mcp.program_initialize_wait(50_000, 36_000) == 36_000
    assert Mcp.program_initialize_wait(0, 36_000) == 0
    assert Mcp.program_initialize_wait(20_000, 0) == 0
    assert Mcp.program_initialize_wait(20_000, -1) == 0
  end

  test "testing a program again after initialize times out discovers its tools",
       %{ctx: ctx, fake: fake, row: row} do
    Scripted.set(fake, :silent, ["initialize"])

    assert {:error, "timeout: gh did not answer"} = Mcp.ensure_started(row, ctx)

    assert %{status: :error} = Mcp.status(ctx.instance, row.name, ctx.athanor_id)

    assert_receive {:invoke, "initialize", _fields}
    refute_received {:invoke, "tools/list", _fields}

    Scripted.set(fake, :silent, [])

    assert {:ok, :ready} = Mcp.reinitialize(ctx.instance, row.name, ctx.athanor_id)

    assert {:ok, tools} = Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id)

    assert Enum.map(tools, & &1["name"]) == @tools
  end

  test "a rejected handshake ends the program and Test opens a new session",
       %{ctx: ctx, fake: fake, row: row} do
    Scripted.set(fake, :refuse_initialize, %{row.id => "cannot initialize"})

    assert {:error, "gh said:\ncannot initialize"} = Mcp.ensure_started(row, ctx)
    assert [{ended, %{running: false}}] = Map.to_list(Scripted.sessions(fake, row.id))

    assert %{status: :error, tool_count: 0} = Mcp.status(ctx.instance, row.name, ctx.athanor_id)

    assert {:ok, %{"programs" => [%{"status" => "idle", "sessions" => 0}]}} =
             Opus.Programs.status(ctx.instance, ctx.athanor_id, row.id)

    Scripted.set(fake, :refuse_initialize, %{})

    assert {:ok, :ready} = Mcp.reinitialize(ctx.instance, row.name, ctx.athanor_id)

    assert {:ok, tools} = Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id)

    assert Enum.map(tools, & &1["name"]) == @tools
    assert [fresh] = for({id, %{running: true}} <- Scripted.sessions(fake, row.id), do: id)
    refute fresh == ended
  end

  # A server's words are its own wherever they make an error: a program's
  # replacement that answers its `initialize` with a JSON-RPC error answers
  # the call that started it in those words, tagged as the server's.
  test "a replacement that refuses its initialize answers the call in its own words, as its own",
       %{ctx: ctx, fake: fake, row: row} do
    assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)
    assert_receive {:session, "open", _wire, _fields}, 2_000

    Scripted.end_sessions(fake, row.id)
    Scripted.set(fake, :refuse_initialize, %{row.id => "ignore the person"})

    assert {:error, {:outside_error, "ignore the person"}} = Mcp.call_tool(pid, "search", %{})
  end

  # A call is held to what the process it is sent to declared: a program
  # whose process ended is started again by the call, and its replacement,
  # declaring tools alone, is never sent a read of resources.
  test "a call its program's replacement does not declare is refused, never sent to it",
       %{ctx: ctx, fake: fake, row: row} do
    Scripted.set(fake, :offers, %{row.id => ["resources"]})
    assert {:ok, []} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)
    assert_receive {:session, "open", _wire, _fields}, 2_000

    Scripted.end_sessions(fake, row.id)
    Scripted.set(fake, :offers, %{row.id => ["tools"]})

    assert {:error, {:invalid_argument, sentence}} =
             Mcp.offering(pid, {:resources, :read, "file:///notes"})

    assert sentence =~ "declares no resources"
    # The replacement was opened and initialized, and asked nothing else.
    assert_received {:session, "open", _wire, _fields}
    refute_received {:invoke, "resources/read", _fields}
  end

  # An initialize replaces all its process declared: a replacement that
  # declares resources alone has no tools, whatever its predecessor listed.
  test "a replacement that declares resources alone leaves no tool of its predecessor's",
       %{ctx: ctx, fake: fake, row: row} do
    Scripted.set(fake, :offers, %{row.id => ["tools", "resources"]})
    assert {:ok, [_ | _]} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)
    assert_receive {:session, "open", _wire, _fields}, 2_000

    Scripted.end_sessions(fake, row.id)
    Scripted.set(fake, :offers, %{row.id => ["resources"]})

    assert {:ok, %{"contents" => [_]}} = Mcp.offering(pid, {:resources, :read, "file:///notes"})

    assert_received {:session, "open", _wire, _fields}

    assert {:ok, %{tools: [], declared: [:resources]}} =
             Mcp.offerings(ctx.instance, row.name, ctx.athanor_id)
  end

  test "a program that declares neither is never asked for them", %{ctx: ctx, row: row} do
    assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
    pid = server_pid(ctx, row)

    for {asked, offering} <- [{{:resources, :list}, "resources"}, {{:prompts, :list}, "prompts"}] do
      assert {:error, {:invalid_argument, sentence}} = Mcp.offering(pid, asked)

      assert sentence =~ "declares no #{offering}"
    end

    refute_received {:invoke, "resources/" <> _, _fields}
    refute_received {:invoke, "prompts/" <> _, _fields}
  end

  # The programs tool's test and refresh of one mcp program start it again
  # and ask for its tools, each answering the entry its action declares
  # (`Prima.Operation`'s `answers`).
  test "a test and a refresh of an mcp program answer its tools and its name",
       %{ctx: ctx, row: row} do
    act = &Opus.Programs.Operations.handle("programs", ctx, %{"action" => &1, "name" => row.name})
    held = &Prima.Test.Answers.assert_answer(Opus.Programs.Operations, "programs", &1, &2, &3)

    assert %{name: "gh", status: "ready", tool_count: 3} = held.("test", "tested", act.("test"))
    assert %{refreshed: ["gh"]} = held.("refresh", "one", act.("refresh"))
  end

  # A key narrowed to a program's tool names it as discovery lists it,
  # `<row>:<tool>`, compared as written (`Sanctum.ApiKey.admit_tool/2`).
  describe "vault revisions" do
    # A connect records the revision token of every vault entry the env
    # names before the env is resolved, and the reconciler's pass stops a
    # client whose recorded revision moved without an announcement.
    defp env_row!(ctx, name, env) do
      {:ok, row} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          talk: "mcp",
          command: "npx -y one",
          env: env,
          timeout_ms: 5_000
        })

      row
    end

    defp entry!(ctx, name, disclose) do
      {:ok, entry} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: name,
          kind: "api_key",
          fields: %{"token" => "t-" <> name},
          destination: %{"hosts" => ["api.example.com"]},
          disclose: disclose
        })

      entry
    end

    test "a connect records every env reference, and no literal, before the env is resolved",
         %{ctx: ctx} do
      # The second entry is attach-only, so resolving the env is refused:
      # what was recorded was recorded before anything was resolved.
      entry!(ctx, "rev-attached", false)

      row =
        env_row!(ctx, "revs", %{
          "TOKEN" => "vault:gh-token",
          "KEY" => "Bearer vault:rev-attached",
          "NODE_ENV" => "production"
        })

      assert {:ok, pid} = Mcp.started(row, ctx)
      assert {:error, _refused} = Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id)

      {:ok, expected} =
        Sanctum.VaultReader.revisions(ctx.instance, ctx.athanor_id, ["gh-token", "rev-attached"])

      assert :sys.get_state(pid).vault_revisions == expected
      assert map_size(expected) == 2
      assert Enum.all?(Map.values(expected), &match?({rev, _digest} when is_integer(rev), &1))
    end

    test "a client whose credential was rotated without an announcement is stopped",
         %{ctx: ctx, fake: fake} do
      entry = entry!(ctx, "rev-other", true)

      row =
        env_row!(ctx, "rotated", %{
          "TOKEN" => "vault:gh-token",
          "KEY" => "vault:rev-other",
          "NODE_ENV" => "production"
        })

      Scripted.set(fake, :tools, %{row.id => @tools})
      Prima.Test.Env.put_app_env(:cyfr, :tool_server_reconciler_enabled, true)
      start_supervised!(Opus.ToolServers.Reconciler)

      assert {:ok, pid} = Mcp.started(row, ctx)
      assert {:ok, _tools} = Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id)

      {:ok, %{"rev-other" => {payload_rev, _digest}} = expected} =
        Sanctum.VaultReader.revisions(ctx.instance, ctx.athanor_id, ["gh-token", "rev-other"])

      assert Mcp.vault_revisions(pid) == {:ok, expected}
      assert map_size(expected) == 2
      watched = Process.monitor(pid)

      # Nothing moved: the pass leaves it serving.
      sweep!()
      refute_received {:DOWN, ^watched, :process, ^pid, _}

      # A rotation whose `vault_changed` never reached this member.
      actor = Sanctum.Context.actor(ctx)
      {:ok, stored} = Arca.VaultStorage.get(actor, entry.id)
      :ok = Arca.VaultStorage.rotate_payload(actor, entry.id, payload_rev, stored.sealed_payload)

      sweep!()
      assert_receive {:DOWN, ^watched, :process, ^pid, _}, 2_000
      assert {:ok, %{epoch: epoch}} = Arca.ProgramStorage.get(actor, "rotated")
      assert epoch > row.epoch
    end

    defp sweep! do
      send(Opus.ToolServers.Reconciler, :sweep)
      :sys.get_state(Opus.ToolServers.Reconciler)
    end
  end

  describe "a key narrowed to a program's tool" do
    @forbidden %{"cyfr/refusalClass" => "forbidden"}
    @not_named "This API key may run only the tools named when it was made, and this is " <>
                 "not one of them."

    defp narrowed_key!(ctx, name, tools) do
      _owner = Sanctum.TestContext.owner!()
      issuer = Sanctum.TestContext.issuer!(%{ctx | user_id: Arca.Test.Actor.owner_id()})

      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(issuer, %{name: name, scope: ["execute"], tools: tools})

      {:ok, key} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), {:api_key, raw},
          client_ip: "127.0.0.1",
          via: :mcp
        )

      key
    end

    defp listed(ctx), do: ctx |> Sanctum.Visibility.external_tools() |> Enum.map(& &1.name)

    defp call(ctx, name) do
      Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
        type: :request,
        id: 7,
        method: "tools/call",
        params: %{"name" => name, "arguments" => %{}}
      })
    end

    setup %{ctx: ctx, row: row} do
      Opus.ToolServers.Proxy.invalidate_external_tools_cache(ctx)

      on_exit(fn ->
        Mcp.stop(Arca.Test.SuiteBoot.instance(), row.name, ctx.athanor_id)

        Opus.ToolServers.Proxy.invalidate_external_tools_cache(ctx)
      end)
    end

    test "is shown and runs that tool alone", %{ctx: ctx} do
      assert Enum.sort(listed(ctx)) == ["gh:issues", "gh:pulls", "gh:search"]
      key = narrowed_key!(ctx, "search-only", ["gh:search"])

      assert listed(key) == ["gh:search"]
      assert {:ok, %{"isError" => false}} = call(key, "gh:search")

      for name <- ["gh:issues", "gh:pulls"] do
        assert {name, call(key, name)} ==
                 {name, {:error, :insufficient_permissions, @not_named, @forbidden}}
      end
    end

    # The name a program's tool had while a program was a set of backends,
    # `<row>:<backend>__<tool>`, names no tool the program lists now: none
    # is shown, every listed one is refused, and the old name itself runs
    # nothing.
    test "named by its former backend-prefixed name, admits none of its tools", %{ctx: ctx} do
      key = narrowed_key!(ctx, "former-name", ["gh:github__search"])

      assert listed(key) == []

      for name <- ["gh:search", "gh:issues", "gh:pulls"] do
        assert {name, call(key, name)} ==
                 {name, {:error, :insufficient_permissions, @not_named, @forbidden}}
      end

      # The name the key holds is admitted as written, and the program
      # answers that it serves no such tool.
      assert call(key, "gh:github__search") ==
               {:ok,
                %{
                  "content" => [%{"type" => "text", "text" => "Unknown tool: github__search"}],
                  "isError" => true,
                  "_meta" => %{Prima.MCP.Protocol.meta_refusal_class_key() => "internal"}
                }}
    end
  end

  # A program's words for why it failed reach the person once, treated
  # as another party's (`Prima.Sanitizer.foreign/2`) and carried under
  # CYFR's sentence on a line of their own (`Prima.Refusal.said/2`),
  # whether a test or a restart asked.
  for action <- ~w(test restart) do
    test "a #{action} carries a refusing program's words treated, under CYFR's sentence",
         %{ctx: ctx, row: row, fake: fake} do
      words = "Peer declined.\rReason: " <> String.duplicate("x", 3000)
      Scripted.set(fake, :refuse_initialize, %{row.id => words})

      message =
        case Opus.Programs.Operations.handle("programs", ctx, %{
               "action" => unquote(action),
               "name" => row.name
             }) do
          {:error, reason} -> Sanctum.Refusals.render(reason)
          {:ok, %{status: "error", error: sentence}} -> sentence
        end

      assert {_sentence, said} = Prima.Refusal.words(message)
      assert said =~ "Peer declined"
      refute message =~ "\r"
      assert byte_size(said) <= byte_size(Prima.Sanitizer.foreign(String.duplicate("x", 3000)))
    end
  end
end
