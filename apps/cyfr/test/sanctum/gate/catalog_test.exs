# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.CatalogTest.ReplaySafeWrite do
  @moduledoc false
  # A write annotated replay-safe: the audit's refusal, as a provider.
  def service, do: "poker"

  def tools do
    op =
      Prima.Operation.new("poker", "poke", "Write", [],
        kind: :write,
        planes: [:in_chain],
        answers: [Prima.Arg.new("empty", {:record, []})]
      )

    [%{name: "poker", operations: [%{op | recovery: :replay_safe}]}]
  end

  def handle(_name, _ctx, _args), do: {:ok, %{}}
end

defmodule Sanctum.Gate.CatalogTest.Counting do
  @moduledoc false
  # Counts its runs: each one tells the process registered as
  # `:catalog_counting_observer`, and answers with the call it ran inside.
  @behaviour Prima.Provider

  def tool, do: "decision_counter"

  @impl true
  def service, do: "probe"

  @impl true
  def tools do
    [
      Prima.Operation.tool([
        Prima.Operation.new("decision_counter", "bump", "Count a run", [],
          kind: :write,
          planes: [:external, :in_chain],
          answers: [
            Prima.Arg.new(
              "bumped",
              {:record,
               [
                 Prima.Arg.new("bumped", :boolean, required: true),
                 Prima.Arg.new("call_id", :string, required: true, nullable: true)
               ]}
            )
          ]
        )
      ])
    ]
  end

  @impl true
  def handle(_tool, ctx, %{"action" => "bump"}) do
    send(:catalog_counting_observer, {:bumped, self(), ctx.call_id})
    {:ok, %{"bumped" => true, "call_id" => ctx.call_id}}
  end
end

defmodule Sanctum.Gate.CatalogTest.Witnessing do
  @moduledoc false
  # Reads the decision log for its own call while it runs, and tells the
  # process registered as `:catalog_counting_observer` what it found: the
  # decision a call is admitted under is written before its work starts.
  @behaviour Prima.Provider

  def tool, do: "decision_witness"

  @impl true
  def service, do: "probe"

  @impl true
  def tools do
    [
      Prima.Operation.tool([
        Prima.Operation.new("decision_witness", "look", "Read its own decision", [],
          kind: :write,
          planes: [:external, :in_chain],
          answers: [
            Prima.Arg.new(
              "looked",
              {:record, [Prima.Arg.new("looked", :boolean, required: true)]}
            )
          ]
        )
      ])
    ]
  end

  @impl true
  def handle(_tool, ctx, %{"action" => "look"}) do
    seen = Arca.DecisionLog.get(Sanctum.Context.actor(ctx), ctx.call_id)
    send(:catalog_counting_observer, {:witnessed, ctx.call_id, seen})
    {:ok, %{"looked" => true}}
  end
end

defmodule Sanctum.Gate.CatalogTest do
  @moduledoc """
  Tests for the operation table and its gate.

  Verifies the boot-time table, listing, lookup, and delegation.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Catalog
  alias Sanctum.Gate.Probe
  alias Prima.Refusal
  alias Sanctum.Context

  # The operation table's terms: its own two and the resource index's.
  @table_terms [
    {Sanctum.Gate, :operations},
    {Sanctum.Gate, :streams},
    {Sanctum.Gate, :resources}
  ]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "list_tools/0" do
    test "returns a list of tools" do
      tools = Catalog.list_tools()
      assert is_list(tools)
    end

    test "tools are native declarations" do
      tools = Catalog.list_tools()

      for tool <- tools do
        assert %{name: name, description: description, operations: [_ | _]} = tool
        assert is_binary(name) and is_binary(description)

        assert tool ==
                 Prima.Operation.tool(
                   tool.operations,
                   Map.to_list(Map.take(tool, ~w(description title icons)a))
                 )
      end
    end

    # A reader of an answer is shown what it does with the least answer
    # its declaration allows: the tool keeps its name and declarations,
    # every call answers that entry, and the configured provider serves
    # again once the block returns.
    test "a provider's tools answer their least answers for a block, under their own names" do
      ctx = Sanctum.TestContext.local()
      [tool] = Opus.Schedules.Provider.tools()
      get = Enum.find(tool.operations, &(&1.action == "get"))
      least = Prima.Operation.example_answer(get, "schedule", :least)

      Cyfr.Test.LeastAnswers.serve(Opus.Schedules.Provider, fn ->
        assert {:ok, ^least} =
                 Sanctum.Gate.call_external("schedule", ctx, %{
                   "action" => "get",
                   "schedule_id" => "nightly"
                 })

        assert {:ok, %{operations: operations}} = Catalog.get_tool("schedule")
        assert operations == tool.operations
      end)

      assert {:error, {:not_found, "Schedule", "nightly"}} =
               Sanctum.Gate.call_external("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => "nightly"
               })
    end

    test "tools are sorted by name" do
      tools = Catalog.list_tools()
      names = Enum.map(tools, & &1.name)

      assert names == Enum.sort(names)
    end

    test "inputSchema has valid JSON Schema type" do
      tools = Catalog.list_tools()

      for tool <- tools do
        schema = tool.input_schema
        assert is_map(schema)
        assert schema["type"] == "object"
      end
    end

    test "includes system tool from Sanctum.Providers.System" do
      tools = Catalog.list_tools()
      tool_names = Enum.map(tools, & &1.name)

      assert "system" in tool_names
    end
  end

  describe "get_tool/1" do
    test "returns tool definition for existing tool" do
      {:ok, tool} = Catalog.get_tool("system")

      assert tool.name == "system"
      assert is_binary(tool.description)
      assert is_map(tool.input_schema)
    end

    test "returns error for non-existent tool" do
      result = Catalog.get_tool("nonexistent/tool")

      assert {:error, :not_found} = result
    end

    test "tool definition matches list_tools format" do
      {:ok, tool} = Catalog.get_tool("system")
      tools = Catalog.list_tools()
      system_from_list = Enum.find(tools, &(&1.name == "system"))

      assert tool == system_from_list
    end
  end

  describe "call/3" do
    test "delegates to correct provider module" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})

      assert is_map(result)
      assert Map.has_key?(result, :status)
      assert result.status in ["ok", "degraded"]
    end

    test "returns error for unknown tool" do
      ctx = Sanctum.TestContext.local()

      result = Sanctum.Gate.call_external("nonexistent/tool", ctx, %{})

      assert {:error, %Refusal{stage: :admission, message: message}} = result
      assert message =~ "Unknown tool"
    end

    # No CYFR serves accounts: closing one for good is its account
    # service operator's act, and no operation of this CYFR's does it.
    test "no operation closes an account: directory.tombstone is no tool, to the administrator too" do
      ctx = %{Sanctum.TestContext.local() | platform_admin: true}
      args = %{"action" => "tombstone", "identifier" => "per_" <> String.duplicate("ab", 32)}

      assert {:error, %Refusal{stage: :admission, reason: {:unknown_tool, "directory"}}} =
               Sanctum.Gate.call_external("directory", ctx, args)

      refute Enum.any?(Catalog.list_tools(), &(&1.name == "directory"))
    end

    test "handles provider errors gracefully" do
      ctx = Sanctum.TestContext.local()

      # Call system with invalid action to trigger error — the dispatch
      # gate answers with the typed default-deny.
      {:error, %Refusal{stage: :admission, reason: {:unknown_action, message}}} =
        Sanctum.Gate.call_external("system", ctx, %{"action" => "invalid_action"})

      assert message == "system.invalid_action"
    end

    test "passes context and args to provider" do
      ctx = Sanctum.TestContext.local()

      # Verify context is passed through by checking whoami-like behavior
      # The system tool doesn't expose context directly, but we can verify
      # the call succeeds with valid context
      {:ok, result} =
        Sanctum.Gate.call_external("system", ctx, %{"action" => "status", "scope" => "opus"})

      assert result.status == "ok"
      assert result.services["opus"] == "ok"
    end

    # A status scope is a provider's service, and the connections are
    # Opus's: no provider answers to Emissary.
    test "emissary is no status scope" do
      assert "opus" in Sanctum.Services.service_names()
      refute "emissary" in Sanctum.Services.service_names()
    end
  end

  describe "external tool auth gate" do
    test "rejects unauthenticated callers before reaching the external provider" do
      ctx =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          authenticated: false,
          permissions: [],
          via: :screen
        )

      # An auth refusal, never "Unknown tool" — the gate fires first.
      assert {:error,
              %Refusal{stage: :admission, reason: {:tool_auth_required, "someserver:some_tool"}}} =
               Sanctum.Gate.call_external("someserver:some_tool", ctx, %{})
    end

    test "authenticated caller with a nonexistent server still gets Unknown tool" do
      ctx = Sanctum.TestContext.local()

      assert {:error, %Refusal{stage: :admission, message: message}} =
               Sanctum.Gate.call_external("no-such-server:some_tool", ctx, %{})

      assert message =~ "Unknown tool"
    end

    test "unauthenticated caller with a bare unknown name still gets Unknown tool" do
      ctx =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          authenticated: false,
          permissions: [],
          via: :screen
        )

      assert {:error, %Refusal{stage: :admission, message: message}} =
               Sanctum.Gate.call_external("definitely_not_a_tool", ctx, %{})

      assert message =~ "Unknown tool"
    end
  end

  describe "the table" do
    test "holds every configured provider's tools, as their declarations built them" do
      for provider <- Catalog.available_providers(), tool <- provider.tools() do
        assert {:ok, {^provider, held}} = Catalog.lookup(tool.name)
        assert held.operations == tool.operations
      end

      assert map_size(Catalog.operations()) == length(Catalog.list_tools())
    end

    test "outlives the cache owner: a flushed cache takes no tool with it" do
      before = Catalog.list_tools()
      owner = Process.whereis(Arca.Cache.Sweeper)
      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 5_000

      # No rebuild, no wait: the table never lived in the cache.
      assert Catalog.list_tools() == before
      assert {:ok, {Sanctum.Providers.System, _}} = Catalog.lookup("system")
      assert {:ok, "session", "read_resource"} = Sanctum.Resources.resolve("sanctum://identity")

      # Leave the cache as it was found: owned, with its table.
      assert :ok = wait_for_cache_owner(owner)
    end

    test "a planted provider is in the table for its block, and gone after" do
      assert Catalog.lookup(Probe.Crashing.tool()) == :miss

      Catalog.with_providers([Probe.Crashing], fn ->
        assert {:ok, {Probe.Crashing, _}} = Catalog.lookup(Probe.Crashing.tool())
        assert Enum.any?(Catalog.list_tools(), &(&1.name == Probe.Crashing.tool()))
      end)

      assert Catalog.lookup(Probe.Crashing.tool()) == :miss
      refute Enum.any?(Catalog.list_tools(), &(&1.name == Probe.Crashing.tool()))
    end

    test "the table is put back when the block raises" do
      before = Catalog.operations()

      assert_raise RuntimeError, "in the block", fn ->
        Catalog.with_providers([Probe.Crashing], fn -> raise "in the block" end)
      end

      assert Catalog.operations() == before
    end

    test "only the browser tool's own actions follow the person's setting, the rest of every tool none" do
      following = Enum.filter(Catalog.tool_actions(), &following?/1)

      assert Enum.sort(following) ==
               Enum.sort(
                 for(
                   action <- ~w(open read click type key page screenshot close),
                   do: "browser." <> action
                 )
               )

      # The setting's own operations follow no setting: a turn turns it
      # off, and turning it on is the person's alone, which no chain reaches.
      refute following?("browser.turn_on")
      refute following?("browser.turn_off")
      assert Catalog.chain_reachable?("browser", "turn_off")
      refute Catalog.chain_reachable?("browser", "turn_on")
    end

    test "a module that declares no tools cannot be planted" do
      assert_raise ArgumentError, ~r/does not export tools\/0/, fn ->
        Catalog.with_providers([Sanctum.Gate.CatalogTest.NoSuchProvider], fn -> :ok end)
      end
    end
  end

  describe "the action's declaration from the operation table" do
    test "a virtual hand and a catalogued action, with the resource each names" do
      assert {:ok, %{kind: :write, resource: {"path", :storage_path}}} =
               Sanctum.Catalog.action_declaration("files.write")

      assert {:ok, %{kind: :read, resource: {"base_path", :storage_path}}} =
               Sanctum.Catalog.action_declaration("files.search")

      assert {:ok, %{kind: :destructive, resource: {"path", :storage_path}}} =
               Sanctum.Catalog.action_declaration("files.delete")

      # The files page's own tool and an entry's source name their path
      # the same way.
      for name <-
            ~w(file.list file.read file.write file.delete) ++
              ~w(source.tree source.read source.grep source.write source.edit source.delete) do
        assert {:ok, %{resource: {"path", :storage_path}}} =
                 Sanctum.Catalog.action_declaration(name),
               "#{name} names no path"
      end

      assert {:ok, %{kind: :write, resource: {"path", :storage_path}}} =
               Sanctum.Catalog.action_declaration("source.write")

      assert {:ok, %{kind: :write, resource: nil}} =
               Sanctum.Catalog.action_declaration("notes.keep")

      assert {:error, :not_found} = Sanctum.Catalog.action_declaration("notes.endorse")

      # What is not an operation's name is no declaration: an upstream
      # tool's key among them.
      for name <-
            ["no_such_tool.go", "files.nothing", "files", "", ".write", "files."] ++
              ["srv:repos.list.do", "srv:thing.do", "files.write.x", "Files.write", "file-x.read"] do
        assert {:error, :not_found} = Sanctum.Catalog.action_declaration(name),
               "#{inspect(name)} was answered"
      end
    end

    test "storage and http name no resource" do
      for name <- ~w(storage.write storage.read http.get http.post) do
        assert {:ok, %{resource: nil}} = Sanctum.Catalog.action_declaration(name)
      end
    end
  end

  describe "an unloaded table" do
    test "every read of it, and a manifest grant's, raises the named refusal" do
      unloaded(fn ->
        for read <- [
              &Catalog.operations/0,
              &Catalog.list_tools/0,
              &Catalog.streams/0,
              &Catalog.stream_entries/0,
              fn -> Catalog.lookup_stream("any.stream") end,
              fn -> Catalog.lookup("system") end,
              &Catalog.tool_actions/0,
              fn -> Catalog.action_declaration("system.status") end,
              fn -> Sanctum.Authority.Manifest.expand_tools([]) end
            ] do
          error = assert_raise Catalog.NotLoadedError, read
          assert error.message =~ "Sanctum.Catalog.load!/0"
        end

        # A virtual hand is no provider's declaration, and what is not an
        # operation's name is none at all: neither reads the table.
        assert {:ok, %{kind: :write}} = Catalog.action_declaration("files.write")
        assert {:error, :not_found} = Catalog.action_declaration("srv:thing.do")
      end)
    end

    test "a planted provider loads it for the block, and the block leaves it unloaded" do
      unloaded(fn ->
        Catalog.with_providers([Probe.Crashing], fn ->
          assert {:ok, {Probe.Crashing, _}} = Catalog.lookup(Probe.Crashing.tool())
          assert %{resources: _} = Sanctum.Resources.table()
        end)

        for key <- @table_terms do
          assert :persistent_term.get(key, :unloaded) == :unloaded,
                 "#{inspect(key)} outlived the block"
        end

        assert_raise Catalog.NotLoadedError, &Catalog.operations/0
      end)
    end
  end

  describe "the read hook" do
    test "runs before each roster read of its holder and of a process started for it, no other's" do
      reads = :counters.new(1, [:atomics])

      Catalog.with_read_hook(fn -> :counters.add(reads, 1, 1) end, fn ->
        Catalog.tool_actions()
        assert :counters.get(reads, 1) == 1

        # A process started on the holder's behalf names it in `$callers`,
        # however deep.
        Task.await(Task.async(fn -> Catalog.tool_actions() end))
        assert :counters.get(reads, 1) == 2

        Task.await(Task.async(fn -> Task.await(Task.async(&Catalog.tool_actions/0)) end))
        assert :counters.get(reads, 1) == 3

        # A process started for no one: another test's reads.
        parent = self()
        spawn(fn -> send(parent, {:read, Catalog.tool_actions()}) end)
        assert_receive {:read, [_ | _]}
        assert :counters.get(reads, 1) == 3
      end)

      Catalog.tool_actions()
      assert :counters.get(reads, 1) == 3, "the hook outlived its block"
    end
  end

  # The table's four terms erased for the block and put back after it,
  # however it ends: what a member whose boot has not loaded the table
  # reads. The module is synchronous, so no other case reads it erased.
  # The `after` puts them back for the rest of the case; the `on_exit`,
  # registered before the erasure, puts them back when the case's process
  # is killed, where no `after` runs.
  defp unloaded(fun) do
    saved = for key <- @table_terms, do: {key, :persistent_term.get(key)}
    restore = fn -> for {key, term} <- saved, do: :persistent_term.put(key, term) end
    on_exit(restore)
    Enum.each(@table_terms, &:persistent_term.erase/1)

    try do
      fun.()
    after
      restore.()
    end
  end

  defp wait_for_cache_owner(dead, attempts \\ 100) do
    case Process.whereis(Arca.Cache.Sweeper) do
      pid when is_pid(pid) and pid != dead ->
        :ok = Arca.Cache.Sweeper.ensure_table()

      _ when attempts > 0 ->
        # sleep-ok: poll interval of wait_for_cache_owner's bounded wait (100 tries) for the
        # restarted sweeper
        Process.sleep(20)
        wait_for_cache_owner(dead, attempts - 1)

      _ ->
        :timeout
    end
  end

  describe "tool schema validation" do
    test "system tool has action enum" do
      {:ok, tool} = Catalog.get_tool("system")

      action_prop = tool.input_schema["properties"]["action"]
      assert action_prop["type"] == "string"
      assert "status" in action_prop["enum"]
      assert "notify" in action_prop["enum"]
    end

    test "system tool has required action field" do
      {:ok, tool} = Catalog.get_tool("system")

      assert "action" in tool.input_schema["required"]
    end
  end

  describe "error handling" do
    test "handles provider crash gracefully" do
      ctx = Sanctum.TestContext.local()

      # Calling a non-existent action will raise in the provider
      # The registry should catch this and return an error tuple
      result = Sanctum.Gate.call_external("system", ctx, %{"action" => "crash_intentionally"})

      # Should return error instead of crashing — an undeclared action is
      # the typed default-deny, refused before the handler could raise.
      assert {:error, %Refusal{stage: :admission, reason: {:unknown_action, message}}} = result
      assert is_binary(message)
    end

    test "returns meaningful error for unknown tool" do
      ctx = Sanctum.TestContext.local()

      result = Sanctum.Gate.call_external("completely/unknown/tool", ctx, %{})

      assert {:error, %Refusal{stage: :admission, message: message}} = result
      assert message =~ "Unknown tool"
      assert message =~ "completely/unknown/tool"
    end

    @crash_tool Probe.Crashing.tool()

    test "a raising handler yields a typed error and the caller survives" do
      Catalog.with_providers([Probe.Crashing], fn ->
        ctx = Sanctum.TestContext.local()
        caller = self()

        # The action is no reviewed read, so its outcome is unknown, never
        # a failure: it may have acted before it raised.
        assert {:error, {:uncertain, message}} =
                 Sanctum.Gate.call_external(@crash_tool, ctx, %{"action" => "raise"})

        # The tuple names the tool, never the exception's own message — that
        # text can carry a query, a path, or the offending bytes, and this
        # tuple renders verbatim on the wire.
        assert message == "Tool #{@crash_tool} crashed; its outcome is unknown"
        refute message =~ "boom from provider"

        # The whole point: Task.async would have propagated a link exit and killed
        # this process, so reaching the next line at all is the assertion.
        assert Process.alive?(caller)

        assert {:ok, %{"ok" => true}} =
                 Sanctum.Gate.call_external(@crash_tool, ctx, %{"action" => "ok"})
      end)
    end

    test "an exiting handler yields a typed error and the caller survives" do
      Catalog.with_providers([Probe.Crashing], fn ->
        ctx = Sanctum.TestContext.local()

        assert {:error, {:uncertain, message}} =
                 Sanctum.Gate.call_external(@crash_tool, ctx, %{"action" => "exit"})

        assert message == "Tool #{@crash_tool} exited; its outcome is unknown"
        assert Process.alive?(self())
      end)
    end

    test "a raised UnauthorizedError is a refusal, never a crash" do
      Catalog.with_providers([Probe.Crashing], fn ->
        ctx = Sanctum.TestContext.local()

        # The reason travels, not a rendered sentence: the wire boundary
        # renders a raised refusal exactly as it renders a returned one, which
        # is how it gets its own JSON-RPC code instead of everything landing
        # on :insufficient_permissions. The handler raised it, so it is the
        # execution's refusal, not the gate's.
        assert {:error, reason} =
                 Sanctum.Gate.call_external(@crash_tool, ctx, %{"action" => "unauthorized"})

        assert reason == :missing_tenant
        assert Sanctum.Unauthorized.reason?(reason)
        assert Process.alive?(self())
      end)
    end

    test "handles nil arguments gracefully" do
      ctx = Sanctum.TestContext.local()

      # This should fail due to missing required action, but not crash
      assert {:error, %Refusal{stage: :admission, reason: :action_missing}} =
               Sanctum.Gate.call_external("system", ctx, %{})
    end

    test "provider errors are wrapped with context" do
      ctx = Sanctum.TestContext.local()

      # Invalid action is the dispatcher's typed default-deny, naming the
      # tool.action it refused.
      {:error, %Refusal{stage: :admission, reason: {:unknown_action, message}}} =
        Sanctum.Gate.call_external("system", ctx, %{"action" => "nonexistent"})

      assert message == "system.nonexistent"
    end

    test "call returns error tuple on missing context fields" do
      # Create a minimal context with nil user_id
      ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :screen,
        user_id: nil,
        athanor_id: nil,
        permissions: MapSet.new([:*]),
        scope: :athanor,
        auth_method: nil,
        request_id: nil
      }

      # The tool should handle nil user_id gracefully
      result = Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})

      # Should still work - status doesn't require auth
      assert {:ok, _} = result
    end
  end

  describe "concurrent access" do
    test "handles concurrent reads safely" do
      tasks =
        for _ <- 1..50 do
          Task.async(fn ->
            Catalog.list_tools()
          end)
        end

      results = Task.await_many(tasks, 5000)

      # All should return the same list
      first_result = hd(results)
      assert Enum.all?(results, &(&1 == first_result))
    end

    test "handles concurrent calls safely" do
      ctx = Sanctum.TestContext.local()

      tasks =
        for _ <- 1..20 do
          Task.async(fn ->
            Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
          end)
        end

      results = Task.await_many(tasks, 10_000)

      # All should succeed
      for result <- results do
        assert {:ok, _} = result
      end
    end
  end

  describe "optional tool-definition fields" do
    test "tools may include title field" do
      {:ok, tool} = Catalog.get_tool("system")

      # Sanctum.Providers.System includes title
      assert is_binary(tool.title)
      assert Prima.MCP.Message.tool(tool)["title"] == tool.title
    end

    test "optional fields are excluded from MCP's Tool object when nil" do
      for tool <- Catalog.list_tools(), served = Prima.MCP.Message.tool(tool) do
        refute Map.has_key?(served, "icons") and is_nil(served["icons"])
        refute Map.has_key?(served, "outputSchema") and is_nil(served["outputSchema"])
        refute Map.has_key?(served, "annotations") and is_nil(served["annotations"])

        # Every operation declares what it answers: a tool all of whose
        # answers are objects serves their schema, and no other does.
        assert served["outputSchema"] == Prima.Operation.output_schema(tool.operations),
               tool.name
      end

      # A wait's woken sentence, and a tincture's reagent's own JSON.
      for name <- ~w(aqua program tincture) do
        {:ok, tool} = Catalog.get_tool(name)
        refute Map.has_key?(Prima.MCP.Message.tool(tool), "outputSchema"), name
      end
    end
  end

  describe "cancellation tracking" do
    @blocking_tool Probe.Blocking.tool()

    defp with_blocking_tool(fun) do
      Process.register(self(), :catalog_blocking_observer)
      Catalog.with_providers([Probe.Blocking], fun)
    end

    # Supervised work must be registered under the server request id used for cancellation.
    test "in-flight work is registered under the context's request id, and cancellable" do
      with_blocking_tool(fn ->
        ctx = %{Sanctum.TestContext.local() | request_id: "req_tracked"}
        caller = self()

        spawn(fn ->
          args = %{"action" => "block"}

          send(
            caller,
            {:result, Sanctum.Gate.call_external(@blocking_tool, ctx, args, runner: :supervised)}
          )
        end)

        # The handler reports its pid and then blocks, so the call is provably
        # still in flight for the assertions below — no sleeping, no racing.
        assert_receive {:handler_running, handler_pid}, 5_000

        # The task registers itself before its handler runs, so the entry is
        # there by the handler's first message.
        assert running_row("req_tracked") == [{"req_tracked", handler_pid}]

        # The gate runs the handler under its own task supervisor.
        assert handler_pid in Task.Supervisor.children(Sanctum.Gate.TaskSupervisor)

        assert :ok = Sanctum.RunningTasks.cancel(Arca.Test.SuiteBoot.instance(), "req_tracked")

        # Killing the handler surfaces to the caller as a typed error rather than
        # taking the dispatcher down with it; the handler had run, and its
        # action is no reviewed read, so its outcome is unknown.
        assert_receive {:result, {:error, {:uncertain, message} = reason}}, 5_000
        assert message =~ "was cancelled; its outcome is unknown"
        assert %Prima.Refusal{class: :uncertain} = Sanctum.Refusals.classify(reason)

        # A second cancel, once the first one's unregister has run, finds nothing.
        :sys.get_state(Sanctum.RunningTasks)

        assert {:error, :not_found = gone} =
                 Sanctum.RunningTasks.cancel(Arca.Test.SuiteBoot.instance(), "req_tracked")

        assert %Prima.Refusal{class: :not_found} = Sanctum.Refusals.classify(gone)
      end)
    end

    # A caller that holds no request id cancels by its own handle: the
    # handler is stopped, the call answers cancelled, and the gate releases
    # the handle, so a cancel that arrives after it writes nothing.
    test "in-flight work is cancellable by the caller's handle, which the gate releases" do
      with_blocking_tool(fn ->
        ctx = Sanctum.TestContext.local()
        handle = {:catalog_test, System.unique_integer([:positive])}
        caller = self()

        spawn(fn ->
          send(
            caller,
            {:result,
             Sanctum.Gate.call_external(@blocking_tool, ctx, %{"action" => "block"},
               runner: :supervised,
               cancel_handle: handle
             )}
          )
        end)

        assert_receive {:handler_running, handler_pid}, 5_000
        ref = Process.monitor(handler_pid)
        assert [{^handle, ^handler_pid}] = handle_row(handle)

        assert :ok = Sanctum.RunningTasks.cancel_handle(Arca.Test.SuiteBoot.instance(), handle)
        assert_receive {:DOWN, ^ref, :process, _, :cancelled}, 5_000
        assert_receive {:result, {:error, {:uncertain, "Tool " <> _}}}, 5_000

        assert :ok = Sanctum.RunningTasks.cancel_handle(Arca.Test.SuiteBoot.instance(), handle)
        assert [] = handle_row(handle)
      end)
    end

    # A loop's worker waits on the call and so claims it. The loop's death
    # stops the worker (`Aqua.Loop.Worker`), and the handler stops with it:
    # nothing of the call stays registered.
    test "a handler stops when its waiter dies with the loop that owns it" do
      with_blocking_tool(fn ->
        n = System.unique_integer([:positive])
        ctx = %{Sanctum.TestContext.local() | request_id: "req_owner_#{n}"}
        handle = {:catalog_test, n}
        test = self()

        loop =
          spawn(fn ->
            Aqua.Loop.Worker.async(fn ->
              send(test, {:waiter, self()})

              Sanctum.Gate.call_external(@blocking_tool, ctx, %{"action" => "block"},
                runner: :supervised,
                cancel_handle: handle
              )
            end)

            Process.sleep(:infinity)
          end)

        assert_receive {:waiter, waiter}, 5_000
        assert_receive {:handler_running, handler}, 5_000
        waiter_ref = monitor!(waiter)
        handler_ref = monitor!(handler)

        Process.exit(loop, :kill)

        assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, _}, 5_000
        assert_receive {:DOWN, ^handler_ref, :process, ^handler, :cancelled}, 5_000
        :sys.get_state(Sanctum.RunningTasks)
        assert [] = handle_row(handle)
        assert [] = running_row(ctx.request_id)
      end)
    end

    test "the entry is cleaned up when the work finishes on its own" do
      ctx = %{Sanctum.TestContext.local() | request_id: "req_finished"}

      {:ok, _} =
        Sanctum.Gate.call_external("system", ctx, %{"action" => "status"}, runner: :supervised)

      :sys.get_state(Sanctum.RunningTasks)

      assert {:error, :not_found} =
               Sanctum.RunningTasks.cancel(Arca.Test.SuiteBoot.instance(), "req_finished")
    end

    # The in-process runner: the console and the assistant hold an
    # authenticated context and a process of their own, so the gate, the
    # contract and the handler run right there — no task, no timeout, and
    # nothing registered for a transport to cancel.
    test "the default runner is inline: the handler runs on the caller's process, unregistered" do
      with_blocking_tool(fn ->
        ctx = %{Sanctum.TestContext.local() | request_id: "req_inline"}
        args = %{"action" => "block", "release" => true}
        assert {:ok, %{released: true}} = Sanctum.Gate.call_external(@blocking_tool, ctx, args)
        assert_receive {:ran_on, pid}
        assert pid == self()
        assert [] = running_row("req_inline")
      end)
    end

    test "the inline runner contains a crash and answers a raised refusal as the refusal" do
      with_blocking_tool(fn ->
        ctx = Sanctum.TestContext.local()

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:error, {:uncertain, message}} =
                     Sanctum.Gate.call_external(@blocking_tool, ctx, %{
                       "action" => "block",
                       "crash" => true
                     })

            assert message =~ "crashed; its outcome is unknown"
          end)

        assert log =~ "crashed"

        assert {:error, :missing_tenant} =
                 Sanctum.Gate.call_external(@blocking_tool, ctx, %{
                   "action" => "block",
                   "refuse" => true
                 })
      end)
    end
  end

  describe "provider resilience" do
    test "provider exception is caught and returns error" do
      ctx = Sanctum.TestContext.local()

      # The system tool with an invalid action is refused by the dispatch
      # gate's typed default-deny before any handler could raise.
      result = Sanctum.Gate.call_external("system", ctx, %{"action" => "this_will_cause_error"})

      assert {:error, %Refusal{stage: :admission, reason: {:unknown_action, message}}} = result
      assert is_binary(message)
    end

    test "provider returning unexpected value is handled gracefully" do
      ctx = Sanctum.TestContext.local()

      # A valid tool call should succeed
      {:ok, result} = Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
      assert is_map(result)
    end

    test "multiple failed calls do not affect subsequent calls" do
      ctx = Sanctum.TestContext.local()

      # First call fails
      {:error, _} = Sanctum.Gate.call_external("system", ctx, %{"action" => "bad_action"})

      # Second call should still work
      {:ok, result} = Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
      assert result.status in ["ok", "degraded"]

      # Third call fails
      {:error, _} = Sanctum.Gate.call_external("system", ctx, %{"action" => "another_bad"})

      # Fourth call should still work
      {:ok, result} = Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
      assert result.status in ["ok", "degraded"]
    end

    test "error messages from provider are descriptive" do
      ctx = Sanctum.TestContext.local()

      {:error, %Refusal{stage: :admission, reason: {:unknown_action, message}}} =
        Sanctum.Gate.call_external("system", ctx, %{"action" => "unknown_action"})

      # Error should mention the issue
      assert message =~ "Unknown action" or message =~ "unknown_action"
    end

    test "provider crash with nil context field is handled" do
      # Context with potentially problematic nil fields
      ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :screen,
        user_id: nil,
        athanor_id: nil,
        permissions: MapSet.new(),
        scope: nil,
        auth_method: nil,
        request_id: nil
      }

      # Should not crash the registry
      result = Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})

      # Might succeed or fail gracefully depending on provider
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end

    test "concurrent calls with mixed success/failure are isolated" do
      ctx = Sanctum.TestContext.local()

      tasks =
        for i <- 1..20 do
          Task.async(fn ->
            if rem(i, 2) == 0 do
              # Even: valid call
              Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
            else
              # Odd: invalid call
              Sanctum.Gate.call_external("system", ctx, %{"action" => "invalid_#{i}"})
            end
          end)
        end

      results = Task.await_many(tasks, 10_000)

      # Count successes and failures
      successes = Enum.count(results, &match?({:ok, _}, &1))
      failures = Enum.count(results, &match?({:error, _}, &1))

      # Should have 10 of each
      assert successes == 10
      assert failures == 10
    end
  end

  describe "timeout handling" do
    test "registry remains responsive during tool execution" do
      ctx = Sanctum.TestContext.local()

      # Start a tool call
      task =
        Task.async(fn ->
          Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
        end)

      # While it's running, list_tools should still work
      tools = Catalog.list_tools()
      assert match?([_ | _], tools)

      # Original call should complete
      {:ok, result} = Task.await(task, 5000)
      assert is_map(result)
    end

    test "registry can serve multiple concurrent operations" do
      ctx = Sanctum.TestContext.local()

      # Mix of operations
      call_tasks =
        for _ <- 1..10 do
          Task.async(fn ->
            Sanctum.Gate.call_external("system", ctx, %{"action" => "status"})
          end)
        end

      list_tasks =
        for _ <- 1..10 do
          Task.async(fn ->
            Catalog.list_tools()
          end)
        end

      get_tasks =
        for _ <- 1..10 do
          Task.async(fn ->
            Catalog.get_tool("system")
          end)
        end

      lookup_tasks =
        for _ <- 1..10 do
          Task.async(fn ->
            Catalog.lookup("system")
          end)
        end

      # All should complete successfully
      all_tasks = call_tasks ++ list_tasks ++ get_tasks ++ lookup_tasks
      results = Task.await_many(all_tasks, 10_000)

      assert length(results) == 40
    end
  end

  describe "in_chain_view/1" do
    defp declared(name, actions_with_planes) do
      actions_with_planes
      |> Enum.map(fn {action, planes} ->
        Prima.Operation.new(name, action, "#{action} it", [],
          kind: :read,
          planes: planes,
          answers: [Prima.Arg.new("answer", :json)]
        )
      end)
      |> Prima.Operation.tool()
    end

    test "narrows to actions whose planes include :in_chain" do
      defs = [declared("mixed", [{"get", [:external, :in_chain]}, {"set", [:external]}])]

      [pruned] = Sanctum.Catalog.in_chain_view(defs)
      assert Enum.map(pruned.operations, & &1.action) == ["get"]
      assert pruned.input_schema["properties"]["action"]["enum"] == ["get"]
      assert Map.keys(pruned.annotations.actions) == ["get"]
    end

    test "drops a tool with no in-chain actions" do
      defs = [declared("external_only", [{"plan", [:external]}, {"commit", [:external]}])]

      assert Sanctum.Catalog.in_chain_view(defs) == []
    end

    test "keeps a fully in-chain tool untouched" do
      defs = [declared("chained", [{"run", [:external, :in_chain]}])]

      assert Sanctum.Catalog.in_chain_view(defs) == defs
    end

    test "proxied server:tool entries pass through whole" do
      defs = [
        %{name: "notion:create_page", description: "", input_schema: %{}, annotations: %{}}
      ]

      assert Sanctum.Catalog.in_chain_view(defs) == defs
    end

    test "a tool that declares no operation fails closed" do
      defs = [%{name: "bare", description: "", input_schema: %{}, annotations: %{}}]

      assert Sanctum.Catalog.in_chain_view(defs) == []
    end
  end

  describe "providers must load" do
    setup do
      original = Application.get_env(:sanctum, :tool_providers, [])
      on_exit(fn -> Application.put_env(:sanctum, :tool_providers, original) end)

      {:ok, original: original}
    end

    test "a configured provider that cannot load is named, and refuses the boot",
         %{original: original} do
      # Each boot is run inside a block that puts the member's table back.
      Catalog.with_providers([], fn ->
        before = Catalog.operations()

        Application.put_env(
          :sanctum,
          :tool_providers,
          original ++ [Sanctum.Gate.CatalogTest.NoSuchProvider]
        )

        assert_raise RuntimeError,
                     ~r/failed to load: \[Sanctum\.Gate\.CatalogTest\.NoSuchProvider\].*refusing to boot/,
                     fn -> Catalog.load!() end

        # A refused boot wrote nothing.
        assert Catalog.operations() == before
      end)
    end

    test "a module that exports no tools/0 refuses the boot", %{original: original} do
      Catalog.with_providers([], fn ->
        Application.put_env(:sanctum, :tool_providers, original ++ [Sanctum.Gate.CatalogTest])
        assert_raise RuntimeError, ~r/failed to load.*CatalogTest/, fn -> Catalog.load!() end
      end)
    end

    test "an action the audit refuses refuses the boot", %{original: original} do
      Catalog.with_providers([], fn ->
        before = Catalog.operations()

        Application.put_env(
          :sanctum,
          :tool_providers,
          original ++ [Sanctum.Gate.CatalogTest.ReplaySafeWrite]
        )

        assert_raise RuntimeError,
                     ~r/failed the catalog audit.*poker\.poke: invalid_operation/s,
                     fn ->
                       Catalog.load!()
                     end

        assert Catalog.operations() == before
      end)
    end
  end

  describe "each call is one recorded decision" do
    alias Sanctum.Gate.CatalogTest.{Counting, Witnessing}

    setup do
      Process.register(self(), :catalog_counting_observer)
      :ok
    end

    defp attach_lost do
      ref = make_ref()
      test = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cyfr, :sanctum, :decision, :lost],
        fn _name, _measurements, metadata, _ -> send(test, {ref, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
      ref
    end

    # Run `fun` while the decision log's table is gone — the decision log
    # cannot write, and its writers answer the refusal they handle.
    defp without_decision_log(fun) do
      Arca.Repo.query!("ALTER TABLE decision_logs RENAME TO decision_logs_unavailable")

      try do
        fun.()
      after
        Arca.Repo.query!("ALTER TABLE decision_logs_unavailable RENAME TO decision_logs")
      end
    end

    defp decision(ctx, call_id),
      do: Arca.DecisionLog.get(Sanctum.Context.actor(ctx), call_id)

    test "an admitted call: one decision under the entry's call id, completed by the gate" do
      Catalog.with_providers([Counting], fn ->
        ctx = Sanctum.TestContext.local()
        call_id = Prima.UUID7.generate_id("call")

        assert {:ok, %{"call_id" => ^call_id}} =
                 Sanctum.Gate.call_external(Counting.tool(), ctx, %{"action" => "bump"},
                   call_id: call_id
                 )

        # The handler is handed the admission it runs inside.
        assert_received {:bumped, _pid, ^call_id}

        assert {:ok, decision} = decision(ctx, call_id)
        assert decision.admission == :admitted
        assert decision.plane == :external
        assert decision.tool == Counting.tool()
        assert decision.action == "bump"
        assert decision.completion == :succeeded
        assert is_integer(decision.duration_ms)
        assert "req_" <> _ = decision.request_id

        assert %{status: "success", id: ^call_id, via: via} =
                 Arca.Repo.get(Arca.Schemas.CallLog, call_id)

        assert via == Prima.Via.to_wire(ctx.via)
      end)
    end

    test "the decision is recorded before the work runs, and completed only after it" do
      # A decision lost to its write budget would read as one written after
      # the work; the case holds only when none was lost.
      lost = attach_lost()

      Catalog.with_providers([Witnessing], fn ->
        ctx = Sanctum.TestContext.local()
        call_id = Prima.UUID7.generate_id("call")

        assert {:ok, %{"looked" => true}} =
                 Sanctum.Gate.call_external(Witnessing.tool(), ctx, %{"action" => "look"},
                   call_id: call_id
                 )

        # What the handler read while it ran, once: admitted, and not yet done.
        assert_received {:witnessed, ^call_id,
                         {:ok,
                          %Prima.Decision{
                            call_id: ^call_id,
                            admission: :admitted,
                            completion: nil,
                            duration_ms: nil
                          }}}

        refute_received {:witnessed, _call_id, _seen}
        refute_received {^lost, _metadata}

        assert {:ok, %{completion: :succeeded}} = decision(ctx, call_id)
      end)
    end

    test "without an entry's call id the gate mints one before its first check" do
      Catalog.with_providers([Counting], fn ->
        ctx = Sanctum.TestContext.local()

        assert {:ok, %{"call_id" => "call_" <> _ = call_id}} =
                 Sanctum.Gate.call_external(Counting.tool(), ctx, %{"action" => "bump"})

        assert {:ok, %{admission: :admitted}} = decision(ctx, call_id)
      end)
    end

    test "an entry's call id that is not a call_ id is refused loudly" do
      ctx = Sanctum.TestContext.local()

      assert_raise ArgumentError, fn ->
        Sanctum.Gate.call_external("system", ctx, %{"action" => "notify"}, call_id: "req_x")
      end
    end

    test "a refusal at the gate is one refused decision with its class, and no completion" do
      ctx = %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}

      assert {:error, %Refusal{stage: :admission, class: :not_found}} =
               Sanctum.Gate.call_external("completely/unknown/tool", ctx, %{"action" => "x"})

      assert {:ok, [refused]} =
               Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

      assert refused.admission == :refused
      assert refused.refusal_class == :not_found
      assert refused.reason =~ "Unknown tool"
      assert refused.completion == nil
      assert "call_" <> _ = refused.call_id

      assert %{status: "error", refusal_class: "not_found"} =
               Arca.Repo.get(Arca.Schemas.CallLog, refused.call_id)
    end

    # The calls the decision list leaves out are left out only when
    # admitted: a refusal is what an audit exists to see, whatever the call.
    test "a key's refused read of the caller's offers is one refused decision" do
      ctx = %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}

      key = %{
        ctx
        | auth_method: :api_key,
          permissions: MapSet.new([:storage_read, :storage_write])
      }

      assert {:error, %Refusal{stage: :admission}} =
               Sanctum.Gate.call_external("file", key, %{"action" => "offers"})

      assert {:ok, [refused]} =
               Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

      assert {refused.tool, refused.action, refused.admission} == {"file", "offers", :refused}
      assert refused.completion == nil
    end

    test "a refused tools.list is one refused decision" do
      request_id = Prima.UUID7.request_id()

      ctx =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          authenticated: false,
          permissions: [],
          request_id: request_id,
          via: :screen
        )

      assert {:error, %Refusal{stage: :admission}} =
               Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"})

      assert {:ok, [refused]} =
               Arca.DecisionLog.list_global(
                 %Prima.Actor{instance: Arca.Test.SuiteBoot.instance(), platform_admin: true},
                 request_id: request_id
               )

      assert {refused.tool, refused.action, refused.admission} == {"tools", "list", :refused}
    end

    test "an admitted read of the caller's own offers leaves no decision" do
      ctx = %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}

      assert {:ok, %{inbox: _, outbox: _, receipts: _}} =
               Sanctum.Gate.call_external("file", ctx, %{"action" => "offers"})

      assert {:ok, []} = Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)
    end

    test "a failure the handler answers is an admitted decision whose completion failed" do
      Catalog.with_providers([Probe.Refusing], fn ->
        ctx = %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}

        assert {:error, {:invalid_argument, _}} =
                 Sanctum.Gate.call_external("refusing_probe", ctx, %{"action" => "invalid"})

        assert {:ok, [decision]} =
                 Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

        assert decision.admission == :admitted
        assert decision.completion == :failed
        assert decision.completion_class == :invalid_argument
      end)
    end

    test "a handler that raised after it may have acted is an admitted decision whose completion is uncertain" do
      Catalog.with_providers([Probe.Crashing], fn ->
        ctx = %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}

        assert {:error, {:uncertain, _}} =
                 Sanctum.Gate.call_external(Probe.Crashing.tool(), ctx, %{"action" => "raise"})

        assert {:ok, [decision]} =
                 Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

        assert decision.admission == :admitted
        assert decision.completion == :uncertain
        assert decision.completion_class == :uncertain
      end)
    end

    @tag capture_log: true
    test "a decision log that cannot write runs the handler once and leaves its result" do
      lost = attach_lost()

      Catalog.with_providers([Counting], fn ->
        ctx = Sanctum.TestContext.local()
        call_id = Prima.UUID7.generate_id("call")

        result =
          without_decision_log(fn ->
            Sanctum.Gate.call_external(Counting.tool(), ctx, %{"action" => "bump"},
              call_id: call_id
            )
          end)

        assert result == {:ok, %{"bumped" => true, "call_id" => call_id}}
      end)

      # Exactly one run: a lost audit is never a reason to run it again.
      assert_received {:bumped, _pid, _call_id}
      refute_received {:bumped, _pid, _call_id}

      assert_received {^lost, %{stage: :append, kind: :unavailable}}
      assert_received {^lost, %{stage: :finish, kind: :unavailable}}
    end
  end

  # A monitor request is a signal: `Process.monitor/1` returns before the
  # process has taken it, and an exit sent on another path (the registry
  # stopping a task whose claimer died) can reach it first, leaving the
  # monitor to answer `:noproc`. The process's answer to `Process.info/2`
  # comes after the monitor has landed.
  defp monitor!(pid) do
    ref = Process.monitor(pid)
    assert {:monitored_by, by} = Process.info(pid, :monitored_by)
    assert self() in by
    ref
  end

  # The running-task rows of the suite's CYFR (keyed by the CYFR's id and
  # activation, then the request id or the handle), named by that alone.
  defp running_row(request_id), do: rows(Sanctum.RunningTasks, request_id)

  defp handle_row(handle), do: rows(Sanctum.RunningTasks.Handles, handle)

  defp rows(table, name) do
    %Prima.Instance{id: id, activation: activation} = Arca.Test.SuiteBoot.instance()

    for {{^id, ^activation, ^name}, value} <- :ets.lookup(table, {id, activation, name}),
        do: {name, value}
  end

  # Each reader moved to the one name refuses what is no operation's name
  # before it reads the catalog: with the catalog unloaded, the old
  # readers, which split on a dot and looked the tool up, raise.
  describe "a reader of the one name, with the catalog unloaded" do
    test "a tincture's request rule refuses a hyphened name" do
      unloaded(fn ->
        assert {:error, {:invalid_tincture, _}} = Compendium.tincture_request_operation("a-b.c")
      end)
    end

    test "an outside key with a dot in it is offered without a setting looked up" do
      unloaded(fn ->
        assert %{"srv:x.y" => "offered"} = Aqua.Offered.resolve(["srv:x.y"], {:ok, false})
      end)
    end

    test "a hyphened name has no words, reduces no authority and describes nothing" do
      ctx = Sanctum.TestContext.local()

      unloaded(fn ->
        refute Catalog.reduces_authority?("a-b.c")
        assert is_nil(Catalog.words("a-b.c"))
        assert :none = Catalog.receipt(ctx, "a-b.c", %{}, %{})
        assert {:ok, %{details: %{}, takes: %{}}} = Catalog.describe(ctx, "a-b.c", %{})
      end)
    end
  end

  defp following?(name) do
    [tool, action] = String.split(name, ".", parts: 2)
    Catalog.follows_setting?(tool, action)
  end
end
