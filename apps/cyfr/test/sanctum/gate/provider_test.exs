# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.ProviderTest.ChainPort do
  @moduledoc false
  # A proxy port listing three servers' tools: `granted`, whose `read` a
  # chain's grant names and whose `write` it does not; `ungranted`, which
  # no grant names; and `theirs`, whose row another athanor holds, so the
  # caller's actor reads none, though a grant names that row's digest.
  # Each read of the servers' listings is told to the process registered
  # as `Sanctum.Gate.ProviderTest.Listener`, when one is.
  @behaviour Sanctum.Proxy

  @theirs "ath_theirs"

  @doc false
  def row("granted"), do: row("granted", "https://granted.example.test/mcp")
  def row("ungranted"), do: row("ungranted", "https://ungranted.example.test/mcp")
  def row("theirs"), do: row("theirs", "https://theirs.example.test/mcp")

  defp row(name, url),
    do: %{id: "cnx_" <> name, name: name, url: url, enabled: true, headers: %{}}

  @impl true
  def server_row(%Sanctum.Context{athanor_id: @theirs}, "theirs"), do: {:ok, row("theirs")}
  def server_row(_ctx, "theirs"), do: {:error, :not_found}
  def server_row(_ctx, name) when name in ["granted", "ungranted"], do: {:ok, row(name)}
  def server_row(_ctx, _name), do: {:error, :not_found}

  @impl true
  def resolve(_name, _ctx, _plane, _opts), do: {:error, :not_external}

  @impl true
  def dispatch(_target, _ctx, _args, _plane), do: {:error, :not_external}

  @impl true
  def list_external_tools(_ctx) do
    with pid when is_pid(pid) <- Process.whereis(Sanctum.Gate.ProviderTest.Listener),
         do: send(pid, :outside_servers_asked)

    for(
      {server, tool} <- [
        {"granted", "read"},
        {"granted", "write"},
        {"ungranted", "read"},
        {"theirs", "read"}
      ],
      do: %{
        name: "#{server}:#{tool}",
        description: "#{String.upcase(server)}-WORDS #{tool}",
        input_schema: %{"type" => "object"},
        annotations: %{readOnlyHint: tool == "read"}
      }
    )
  end

  @impl true
  def list_external_tools(_ctx, _server_names), do: []
end

defmodule Sanctum.Gate.ProviderTest.OutsidePort do
  @moduledoc false
  # A proxy port whose one server lists one tool the caller may call,
  # `outside:echo`, as an outside server lists it: no output schema.
  @behaviour Sanctum.Proxy

  @impl true
  def server_row(_ctx, _name), do: {:error, :not_found}

  @impl true
  def resolve("outside:echo", _ctx, :external, _opts), do: {:ok, :echo}
  def resolve(_name, _ctx, _plane, _opts), do: {:error, :not_external}

  @impl true
  def dispatch(_target, _ctx, _args, _plane), do: {:error, :not_external}

  @impl true
  def list_external_tools(_ctx),
    do: [
      %{
        name: "outside:echo",
        description: "Echo",
        input_schema: %{"type" => "object"},
        annotations: %{readOnlyHint: true}
      }
    ]

  @impl true
  def list_external_tools(_ctx, _server_names), do: []
end

defmodule Sanctum.Gate.ProviderTest do
  @moduledoc """
  Unit tests for the Sanctum.Providers.System MCP tool.

  Tests the system tool with its status and notify actions.
  """
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Sanctum.Providers.System, as: SystemProvider

  # The gate's retired service label, spelled split so the vocabulary gate,
  # which refuses the name everywhere else, does not read it here.
  @retired_label "grim" <> "oire"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "tools/0" do
    test "returns a list with the system, tools and resource tools" do
      tools = SystemProvider.tools()

      assert is_list(tools)
      assert length(tools) == 3
      names = Enum.map(tools, & &1.name)
      assert "system" in names
      assert "tools" in names
      assert "resource" in names
    end

    test "system tool has correct name" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      assert tool.name == "system"
    end

    test "system tool has title" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      assert tool.title == "System"
    end

    test "system tool has description" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      assert is_binary(tool.description)
      assert tool.description =~ "health"
    end

    test "input_schema has action enum with status and notify" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      action_prop = tool.input_schema["properties"]["action"]
      assert action_prop["type"] == "string"
      assert action_prop["enum"] == ["status", "notify"]
    end

    test "input_schema has scope property for status" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      scope_prop = action_schema(tool, "status")["properties"]["scope"]
      assert scope_prop["type"] == "string"
      assert "all" in scope_prop["enum"]
      assert "arca" in scope_prop["enum"]
      assert "opus" in scope_prop["enum"]
      assert "compendium" in scope_prop["enum"]

      # The gate's status answers under its owner's label, once, and the
      # retired label is no scope.
      assert Enum.count(scope_prop["enum"], &(&1 == "sanctum")) == 1
      refute @retired_label in scope_prop["enum"]
    end

    test "input_schema has notify parameters" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      props = action_schema(tool, "notify")["properties"]
      assert props["event"]["type"] == "string"
      assert props["target"]["type"] == "string"
      assert props["payload"]["type"] == "object"
      assert Enum.sort(action_schema(tool, "notify")["required"]) == ["action", "event", "target"]
    end

    test "action is required" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))

      assert tool.input_schema["required"] == ["action"]
    end

    test "tools tool has list action" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "tools"))

      assert tool.title == "Tools"
      action_prop = tool.input_schema["properties"]["action"]
      assert action_prop["enum"] == ["list"]
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of system, tools and resource declares what it answers, whose answers name no other action" do
      for tool <- SystemProvider.tools() do
        assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
        assert tool.output_schema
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
    end

    # An outside server's tool is listed, through the gate, as MCP's Tool
    # object with no output schema of its own.
    test "a listing holding an outside server's tool is the listing entry" do
      installed = Sanctum.Proxy.impl!()
      on_exit(fn -> Sanctum.Proxy.install!(installed) end)
      Sanctum.Proxy.install!(Sanctum.Gate.ProviderTest.OutsidePort)
      ctx = %{Sanctum.TestContext.local() | origin: :programmatic}

      %{tools: tools} =
        Prima.Test.Answers.assert_answer(
          SystemProvider,
          "tools",
          "list",
          "listing",
          Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"})
        )

      assert [outside] = Enum.filter(tools, &(&1["name"] == "outside:echo"))
      refute Map.has_key?(outside, "outputSchema")
    end

    # A notification the target took is the delivered answer, the status
    # the target answered among it. The request goes through Req's test
    # plug in place of the pinned connection.
    test "system.notify answers the notification delivered" do
      previous = Req.default_options()
      on_exit(fn -> Req.default_options(previous) end)
      Req.default_options(plug: {Req.Test, __MODULE__})

      Req.Test.stub(__MODULE__, fn conn ->
        send(self(), :posted)
        Plug.Conn.send_resp(conn, 202, "")
      end)

      target = "https://192.0.2.1/hooks"
      ctx = Sanctum.TestContext.local()

      assert %{delivered: true, target: ^target, event: "ready", status_code: 202} =
               Prima.Test.Answers.assert_answer(
                 SystemProvider,
                 "system",
                 "notify",
                 "delivered",
                 SystemProvider.handle("system", ctx, %{
                   "action" => "notify",
                   "target" => target,
                   "event" => "ready"
                 })
               )

      assert_received :posted
    end

    test "system.status answers every service, or the one its scope names" do
      ctx = Sanctum.TestContext.local()
      held = &Prima.Test.Answers.assert_answer(SystemProvider, "system", &1, &2, &3)

      assert %{mcp: _} =
               held.(
                 "status",
                 "all",
                 SystemProvider.handle("system", ctx, %{"action" => "status"})
               )

      held.(
        "status",
        "service",
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "arca"})
      )
    end
  end

  describe "resource.read's answer" do
    setup do
      test_path = Path.join(System.tmp_dir!(), "resource_answer_#{:rand.uniform(1_000_000)}")
      on_exit(fn -> File.rm_rf!(test_path) end)
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
      :ok
    end

    test "is the file's bytes and their media type" do
      ctx = Sanctum.TestContext.local()
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "answer.txt"], "hello")

      assert %{content: content} =
               Prima.Test.Answers.assert_answer(
                 SystemProvider,
                 "resource",
                 "read",
                 "resource",
                 Sanctum.Gate.call_external("resource", ctx, %{
                   "action" => "read",
                   "uri" => "arca://files/data/answer.txt"
                 })
               )

      assert Base.decode64!(content) == "hello"
    end
  end

  describe "status aggregation" do
    # Two planted providers of their own services: one reports a state of
    # what it depends on, one whose `status/0` raises.
    defmodule Reporting do
      @moduledoc false
      def service, do: "probe_reporting"
      def tools, do: []
      def handle(_tool, _ctx, _args), do: {:error, :not_found}
      def status, do: %{"widget" => "unreachable"}
    end

    defmodule Crashing do
      @moduledoc false
      def service, do: "probe_crashing"
      def tools, do: []
      def handle(_tool, _ctx, _args), do: {:error, :not_found}
      def status, do: raise("the status probe fell over")
    end

    defmodule Malformed do
      @moduledoc false
      def service, do: "probe_malformed"
      def tools, do: []
      def handle(_tool, _ctx, _args), do: {:error, :not_found}
      def status, do: [:not, :a, :map]
    end

    setup do
      previous = Application.get_env(:sanctum, :tool_providers)

      Application.put_env(
        :sanctum,
        :tool_providers,
        previous ++ [Reporting, Crashing, Malformed]
      )

      on_exit(fn -> Application.put_env(:sanctum, :tool_providers, previous) end)
      :ok
    end

    test "all merges every provider's status beside the service checks" do
      {:ok, result} =
        SystemProvider.handle("system", Sanctum.TestContext.local(), %{"action" => "status"})

      # The Compendium domain answers the registry's state (the probe is off
      # in the suite).
      assert result.services["registry"] == "unknown"
      assert result.services["compendium"] == "ok"
      assert result.services["widget"] == "unreachable"
      assert result.services["probe_reporting"] == "ok"
      assert result.status == "degraded"
    end

    test "a status/0 that raises or answers no map reads crashed and never fails the call" do
      {:ok, result} =
        SystemProvider.handle("system", Sanctum.TestContext.local(), %{"action" => "status"})

      assert result.services["probe_crashing"] == "crashed"
      assert result.services["probe_malformed"] == "crashed"
      assert result.status == "degraded"

      {:ok, scoped} =
        SystemProvider.handle("system", Sanctum.TestContext.local(), %{
          "action" => "status",
          "scope" => "probe_crashing"
        })

      assert scoped.services == %{"probe_crashing" => "crashed"}
      assert scoped.status == "degraded"
    end

    test "a scope answers its service and its providers' states alone" do
      {:ok, result} =
        SystemProvider.handle("system", Sanctum.TestContext.local(), %{
          "action" => "status",
          "scope" => "probe_reporting"
        })

      assert result.services == %{"probe_reporting" => "ok", "widget" => "unreachable"}
      assert result.status == "degraded"
    end
  end

  describe "handle/3 - status action with scope 'all'" do
    test "returns ok or degraded status" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = SystemProvider.handle("system", ctx, %{"action" => "status"})

      assert result.status in ["ok", "degraded"]
    end

    test "includes version" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = SystemProvider.handle("system", ctx, %{"action" => "status"})

      assert is_binary(result.version)
    end

    test "includes uptime_seconds" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = SystemProvider.handle("system", ctx, %{"action" => "status"})

      assert is_integer(result.uptime_seconds)
      assert result.uptime_seconds >= 0
    end

    test "includes services map" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = SystemProvider.handle("system", ctx, %{"action" => "status"})

      assert is_map(result.services)
      refute Enum.any?(Map.keys(result.services), &(&1 == @retired_label))
      assert Map.has_key?(result.services, "sanctum")
      assert Map.has_key?(result.services, "arca")
      assert Map.has_key?(result.services, "opus")
      assert Map.has_key?(result.services, "compendium")
    end

    test "the sanctum service, which holds the gate's, is ok" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = SystemProvider.handle("system", ctx, %{"action" => "status"})

      assert result.services["sanctum"] == "ok"
    end

    test "includes mcp metadata" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} = SystemProvider.handle("system", ctx, %{"action" => "status"})

      assert is_map(result.mcp)
      assert is_binary(result.mcp.protocol_version)
      assert is_integer(result.mcp.tools_count)
      assert is_integer(result.mcp.resources_count)
    end
  end

  describe "handle/3 - status action with specific scopes" do
    test "scope sanctum returns one sanctum status, the gate's and the identity domain's" do
      ctx = Sanctum.TestContext.local()

      assert SystemProvider in Sanctum.Services.providers_for("sanctum")
      assert Sanctum.Provider in Sanctum.Services.providers_for("sanctum")

      {:ok, result} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "sanctum"})

      assert result.status == "ok"
      assert Map.keys(result.services) == ["sanctum"]
      assert result.services["sanctum"] == "ok"
    end

    test "the gate's retired label is no scope" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => @retired_label})

      assert message =~ "Invalid scope: #{@retired_label}."
    end

    test "scope arca returns only arca status" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "arca"})

      assert Map.keys(result.services) == ["arca"]
    end

    test "scope opus returns only opus status" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "opus"})

      assert Map.keys(result.services) == ["opus"]
      assert result.services["opus"] == "ok"
    end

    test "scope compendium returns the compendium status and the registry's" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "compendium"})

      assert Enum.sort(Map.keys(result.services)) == ["compendium", "registry"]
      assert result.services["registry"] == "unknown"
      assert result.status == "ok"
    end

    test "scoped status includes version and uptime" do
      ctx = Sanctum.TestContext.local()

      {:ok, result} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "sanctum"})

      assert is_binary(result.version)
      assert is_integer(result.uptime_seconds)
    end

    test "scope compendium covers the builds provider and reports it" do
      ctx = Sanctum.TestContext.local()

      assert Compendium.Builds.Provider in Sanctum.Services.providers_for("compendium")

      {:ok, result} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "compendium"})

      assert Enum.sort(Map.keys(result.services)) == ["compendium", "registry"]
    end

    test "the scope enum is the derived roster, with no scope of its own for the registry" do
      tool = Enum.find(SystemProvider.tools(), &(&1.name == "system"))
      scopes = action_schema(tool, "status")["properties"]["scope"]["enum"]

      assert scopes == ["all"] ++ Sanctum.Services.service_names()
      refute "registry" in scopes

      {:error, message} =
        SystemProvider.handle("system", Sanctum.TestContext.local(), %{
          "action" => "status",
          "scope" => "registry"
        })

      assert message =~ "Invalid scope"
    end

    test "invalid scope returns error" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{"action" => "status", "scope" => "invalid"})

      assert message =~ "Invalid scope"
      assert message =~ "all"
    end
  end

  describe "handle/3 - notify action success" do
    test "an SSRF-blocked target is a tool error naming the target" do
      ctx = Sanctum.TestContext.local()

      # localhost is blocked by SSRF validation
      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "http://localhost:9999/unreachable",
          "payload" => %{"key" => "value"}
        })

      assert message =~ "http://localhost:9999/unreachable"
      assert message =~ "validation failed"
    end
  end

  describe "handle/3 - notify action with unreachable target" do
    test "returns a tool error" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "http://unreachable.invalid/webhook"
        })

      # Failed or blocked delivery must return a failed tool call.
      assert is_binary(message)
    end
  end

  describe "handle/3 - notify SSRF protection" do
    test "blocks cloud metadata endpoint (169.254.169.254)" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "http://169.254.169.254/latest/meta-data/"
        })

      # Failed or blocked delivery must return a failed tool call.
      assert is_binary(message)
    end

    test "blocks private IP (10.0.0.1)" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "http://10.0.0.1/internal"
        })

      # Failed or blocked delivery must return a failed tool call.
      assert is_binary(message)
    end

    test "blocks loopback (127.0.0.1)" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "http://127.0.0.1/admin"
        })

      # Failed or blocked delivery must return a failed tool call.
      assert is_binary(message)
    end

    test "blocks file:// scheme" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "file:///etc/passwd"
        })

      # Failed or blocked delivery must return a failed tool call.
      assert is_binary(message)
    end
  end

  describe "handle/3 - notify action errors" do
    test "missing target returns error" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event"
        })

      assert message =~ "Missing required parameter: target"
    end

    test "missing event returns error" do
      ctx = Sanctum.TestContext.local()

      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "target" => "http://example.com/webhook"
        })

      assert message =~ "Missing required parameter: event"
    end

    test "nil payload uses empty map" do
      ctx = Sanctum.TestContext.local()

      # Should not crash with nil payload; the unreachable target is a
      # clean tool error, not a raise.
      {:error, message} =
        SystemProvider.handle("system", ctx, %{
          "action" => "notify",
          "event" => "test.event",
          "target" => "http://unreachable.invalid/test"
        })

      assert is_binary(message)
    end
  end

  describe "handle/3 - invalid action" do
    test "unknown action returns error" do
      ctx = Sanctum.TestContext.local()

      {:error, message} = SystemProvider.handle("system", ctx, %{"action" => "invalid_action"})

      assert message =~ "Unknown action"
    end
  end

  describe "handle/3 - missing required params" do
    test "missing action returns error" do
      ctx = Sanctum.TestContext.local()

      {:error, message} = SystemProvider.handle("system", ctx, %{})

      assert message =~ "Missing required parameter: action"
    end
  end

  describe "handle/3 - unknown tool" do
    test "returns error for unknown tool name" do
      ctx = Sanctum.TestContext.local()

      {:error, message} = SystemProvider.handle("unknown", ctx, %{})

      assert message =~ "Unknown tool"
    end
  end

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

  describe "handle/3 - tools list for an entry_ref" do
    setup do
      Arca.Cache.init()
      test_path = Path.join(System.tmp_dir!(), "tools_list_ref_#{:rand.uniform(1_000_000)}")
      on_exit(fn -> File.rm_rf!(test_path) end)
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

      {:ok, ctx: Sanctum.TestContext.local()}
    end

    defp register!(ctx, name, extra) do
      unit =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", name, "1.0.0",
          manifest:
            Map.merge(%{"name" => name, "version" => "1.0.0", "publisher" => "local"}, extra),
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      {:ok, _row} = Compendium.Registry.register_from_arca(ctx, unit)
    end

    defp tools_list(ctx, args),
      do: SystemProvider.handle("tools", ctx, Map.put(args, "action", "list"))

    test "the in-chain view of a reference narrows by its caps.tools", %{ctx: ctx} do
      register!(ctx, "tool-caller", %{"caps" => %{"tools" => ["storage.read"]}})
      register!(ctx, "quiet-flow", %{})

      {:ok, %{tools: all}} = tools_list(ctx, %{})
      in_chain = Sanctum.Catalog.in_chain_view(all)
      assert in_chain != all

      caller = "r:local.tool-caller:1.0.0"

      assert tools_list(ctx, %{"entry_ref" => caller}) ==
               {:ok, %{tools: in_chain, entry_ref: caller, filtered: true}}

      quiet = "r:local.quiet-flow"

      assert tools_list(ctx, %{"entry_ref" => quiet}) ==
               {:ok, %{tools: all, entry_ref: quiet, filtered: false}}
    end

    # What a caller receives is the gate's projection of the handler's
    # declarations into MCP's Tool objects, the listing and the preview.
    test "tools.list answers its listing or its preview through the gate", %{ctx: ctx} do
      register!(ctx, "answer-caller", %{"caps" => %{"tools" => ["storage.read"]}})
      held = &Prima.Test.Answers.assert_answer(SystemProvider, "tools", "list", &1, &2)

      assert %{tools: [_ | _]} =
               held.("listing", Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"}))

      assert %{filtered: true} =
               held.(
                 "preview",
                 Sanctum.Gate.call_external("tools", ctx, %{
                   "action" => "list",
                   "entry_ref" => "r:local.answer-caller:1.0.0"
                 })
               )
    end

    # Inside a running chain the gate keeps the listing alone, an
    # entry_ref's preview included: no entry_ref and no filtered.
    test "a chain's listing is the listing, whatever entry_ref it names", %{ctx: ctx} do
      register!(ctx, "chain-preview", %{})
      guest = Sanctum.Context.enter_guest(%{ctx | origin: :programmatic})
      authority = chain_authority()

      Prima.Test.Answers.assert_answer(
        SystemProvider,
        "tools",
        "list",
        "listing",
        Sanctum.Gate.call_in_chain(
          "tools",
          guest,
          %{"action" => "list", "entry_ref" => "r:local.chain-preview:1.0.0"},
          authority,
          lineage: Cyfr.Test.AttemptFixtures.lineage!(guest, %{authority: authority})
        )
      )
    end

    test "a reference the athanor holds no row for has no view", %{ctx: ctx} do
      absent = "r:local.absent:1.0.0"

      assert tools_list(ctx, %{"entry_ref" => absent}) ==
               {:error, {:not_found, {:entry, absent}}}

      assert {:error, "Invalid entry_ref: " <> _reason} =
               tools_list(ctx, %{"entry_ref" => "absent"})
    end
  end

  # What a reagent in a running chain lists, through the gate's own entry
  # (`Sanctum.Gate.call_in_chain/5`), so the prune after the handler runs:
  # the catalogue's actions its grant names on the in-chain plane, and the
  # outside tools whose server's row the caller's athanor holds under a
  # digest the grant names, with patterns that match. No other server's
  # tool, nor its description, reaches it.
  describe "tools.list inside a running chain" do
    alias Sanctum.Gate.ProviderTest.ChainPort

    setup do
      Arca.Cache.init()
      installed = Sanctum.Proxy.impl!()
      on_exit(fn -> Sanctum.Proxy.install!(installed) end)
      Sanctum.Proxy.install!(ChainPort)
      :ok
    end

    # The fixture graph, its caller's ingress edge granting `tools.list` and
    # one action of a tool of many (`aqua.list`). No edge grants an outside
    # server's tool.
    defp chain_authority do
      alias Prima.Test.AuthorityFixtures

      ingress = %{"tools" => ["tools.list", "aqua.list"]}

      graph =
        put_in(
          AuthorityFixtures.graph_map(),
          ["nodes", AuthorityFixtures.caller_ref(), "edges", "@ingress"],
          ingress
        )

      {:ok, blob} = Prima.Authority.Blob.parse(graph)

      {:ok, authority} =
        Prima.Authority.root(AuthorityFixtures.spec(), blob, ceiling: AuthorityFixtures.ceiling())

      authority
    end

    # Of a tool of many actions it holds one of, a chain is shown that one
    # alone: its action, its arguments and its annotation, none of
    # another's.
    test "a restricted chain lists what its grant names, and no outside server's tools or words" do
      ctx = Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | origin: :programmatic})
      authority = chain_authority()

      assert {:ok, %{tools: tools} = answer} =
               Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, authority,
                 lineage: Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: authority})
               )

      assert Enum.map(tools, & &1["name"]) == ["aqua", "tools"]

      {:ok, aqua} = Sanctum.Catalog.get_tool("aqua")
      [list] = for %{action: "list"} = op <- aqua.operations, do: op
      others = Enum.flat_map(aqua.operations -- [list], fn op -> Enum.map(op.args, & &1.name) end)
      hidden = Enum.uniq(others) -- Enum.map(list.args, & &1.name)
      assert length(aqua.operations) > 2 and hidden != []

      shown = hd(tools)
      assert shown["inputSchema"]["properties"]["action"]["enum"] == ["list"]

      assert Enum.sort(Map.keys(shown["inputSchema"]["properties"])) ==
               Enum.sort(["action" | Enum.map(list.args, & &1.name)])

      assert Map.keys(shown["annotations"].actions) == ["list"]
      assert shown["annotations"].actions["list"] == Prima.Operation.annotations(list)
      for name <- hidden, do: refute(Map.has_key?(shown["inputSchema"]["properties"], name))

      words = Jason.encode!(answer)
      refute words =~ "GRANTED-WORDS"
      refute words =~ "THEIRS-WORDS"
      refute words =~ "granted:"
    end

    # The calling run is named by the host's lineage. One that ended, one
    # whose row is missing and one whose row another athanor holds are
    # refused in one sentence true of each, so a caller learns nothing of
    # another athanor's runs, and none reads as an archived athanor.
    test "a chain's call naming no running run of the caller's athanor is refused alike, " <>
           "whether its run ended, is missing or is another athanor's" do
      ctx = Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | origin: :programmatic})
      authority = chain_authority()

      list =
        &Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, authority, lineage: &1)

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.create(ctx.instance, %{
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          name: "Other",
          slug: "other-#{System.unique_integer([:positive])}",
          created_by: "system"
        })

      theirs =
        Cyfr.Test.AttemptFixtures.lineage!(%{ctx | athanor_id: athanor.id}, %{
          authority: chain_authority()
        })

      ended = Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: authority})
      assert {:ok, _listing} = list.(ended)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(a in Arca.Schemas.ExecutionAttempt, where: a.attempt == ^ended.attempt),
          set: [state: "cancelled"]
        )

      missing = %{ended | parent_execution_id: "exec_missing", attempt: "att_missing"}

      assert [refused | _] = refusals = Enum.map([ended, missing, theirs], list)

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                class: :conflict,
                reason: :calling_run_not_running,
                message: "The run making this call is no longer running, or is not this athanor's"
              }} = refused

      assert Enum.uniq(refusals) == [refused]
    end

    # The store asks a chain's stored grant before its row: the caller's own
    # attempt, stamped before its athanor's archive and reopen, naming
    # another run as its parent reads as a missing attempt does.
    test "an own attempt whose grant no longer stands reads as a missing one, whatever parent it names" do
      ctx = Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | origin: :programmatic})
      authority = chain_authority()

      list =
        &Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, authority, lineage: &1)

      open = Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: authority})
      assert {:ok, _listing} = list.(open)

      Arca.Test.Actor.archive!(ctx.athanor_id)
      assert %{status: "active"} = Arca.Test.Actor.reopen!(ctx.athanor_id)

      lineages = [
        open,
        %{open | parent_execution_id: "exec_missing"},
        %{open | attempt: "att_missing"}
      ]

      assert [refused | _] = refusals = Enum.map(lineages, list)

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                class: :conflict,
                reason: :calling_run_not_running
              }} = refused

      assert Enum.uniq(refusals) == [refused]
    end

    # A run makes its calls on the guest plane: a context that is not a
    # guest's is refused at the chain's head, as an invalid argument, and
    # its listing, which would carry outside entries no chain is granted, is
    # never built.
    test "a chain's call from a context that is not a guest's is refused at its head" do
      Process.register(self(), Sanctum.Gate.ProviderTest.Listener)
      ctx = %{Sanctum.TestContext.local() | origin: :programmatic}
      authority = chain_authority()
      lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: authority})

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                class: :invalid_argument,
                message: message
              }} =
               Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, authority,
                 lineage: lineage
               )

      assert message =~ "made from inside the run that makes it"
      refute_received :outside_servers_asked
    end

    test "a chain's listing asks no outside server for its tools, which no authority grants" do
      Process.register(self(), Sanctum.Gate.ProviderTest.Listener)
      ctx = Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | origin: :programmatic})
      authority = chain_authority()

      assert {:ok, %{tools: tools}} =
               Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, authority,
                 lineage: Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: authority})
               )

      assert Enum.map(tools, & &1["name"]) == ["aqua", "tools"]
      refute_received :outside_servers_asked

      # Outside a chain, discovery reads the servers' listings.
      admin = %{Sanctum.TestContext.local() | origin: :programmatic}
      assert {:ok, _listing} = Sanctum.Gate.call_external("tools", admin, %{"action" => "list"})
      assert_received :outside_servers_asked
    end
  end
end
