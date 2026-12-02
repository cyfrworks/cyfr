# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.AdmissionOriginTest.Probe do
  @moduledoc false
  # Answers the origin of the context the gate handed its handler, on both
  # planes. Its `origin` argument is one a caller may send; nothing reads it.
  @behaviour Prima.Provider

  alias Prima.{Arg, Operation}

  @tool "origin_probe"

  def tool, do: @tool

  @impl true
  def service, do: "probe"

  @impl true
  def tools do
    [
      Operation.tool([
        Operation.new(@tool, "peek", "Answer the handler's origin", [Arg.new("origin", :string)],
          kind: :read,
          planes: [:external, :in_chain]
        )
      ])
    ]
  end

  @impl true
  def handle(@tool, ctx, %{"action" => "peek"}),
    do: {:ok, %{"origin" => ctx.origin && Atom.to_string(ctx.origin)}}
end

defmodule Cyfr.AdmissionOriginTest do
  @moduledoc """
  Every admission entry `Cyfr.Boundaries.admission_entries/0` gives an
  origin builds a context carrying it. Each such row is driven through its
  entry — whatever the request, the context it arrived with or an argument
  names — and the context the entry hands on carries the row's origin; an
  in-chain entry (`:inherits`) carries the origin its root's row records.
  A row with an origin and no driver, or a driver whose row names none,
  fails the inventory.

  Beside the rows: the console's context, which decides no request itself
  and so is no row, is `interactive`; a root's row records its context's
  origin and a child's its parent's, so a child of a scheduled root is
  `schedule` and never `interactive`; a frame's run is rooted under the
  frame path's origin; a webhook replayed carries the same origin under
  the idempotency it already has; and a hidden frame its background grant
  keeps live is admitted on the frame path like a shown one.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.AdmissionOriginTest.Probe
  alias Cyfr.Boundaries
  alias Cyfr.Test.{AttemptFixtures, Guests, ScriptedWorker}
  alias Emissary.Web.DeviceChannel
  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Test.AuthorityFixtures, as: Graph
  alias Prima.TinctureWire
  alias Sanctum.TinctureAuth

  # The node an in-chain call's authority is rooted at.
  @node "r:local.origin-probe"
  # A parent reagent whose run admits a child of the target.
  @parent "r:local.origin-parent"
  @target "r:local.origin-target"
  @dep "r:local.origin-dep"
  @dep_ref "r:local.origin-dep:0.1.0"
  # The rows this test holds: every entry that names an origin.
  @rows for row <- Boundaries.admission_entries(), row.origin != :none, do: row

  @drivers %{
    {Sanctum.Gate, :call_in_chain} => :gate_in_chain,
    {Emissary.MCP.Router, :dispatch} => :mcp_router,
    {CyfrWeb.Plugs.Authenticate, :call} => :http_api,
    {Emissary.Web.TinctureDataController, :invoke} => :frame_invoke,
    {Emissary.Web.TinctureDataController, :system_action} => :frame_action,
    {Emissary.Web.WebhookController, :invoke} => :webhook_delivery,
    {Opus.Schedules.Scheduler, :handle_info} => :schedule_fire,
    {Opus.Host.Children, :call} => :host_tool_call,
    {Emissary.Web.DeviceChannel, :handle_in} => :device_channel,
    {Emissary.Web.FrameSocket, :handle_in} => :frame_socket
  }

  setup do
    # The device channel's connect resolves its CYFR first: the configured
    # resolver answers the loopback listener with the suite's, which every
    # fixture here writes into.
    Arca.Cache.init()
    Prima.Test.RateLimiter.reset!()
    _athanor = Sanctum.TestContext.athanor!()
    Sanctum.TestContext.ready!(Sanctum.TestContext.athanor_id())

    base = Path.join(System.tmp_dir!(), "admission_origin_#{System.unique_integer([:positive])}")
    keys = [cyfr: :locus_runtime_workers, cyfr: :cron_scheduler_enabled, arca: :test_storage]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      local = Sanctum.TestContext.local()

      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(local.instance, local.athanor_id)
      )

      Prima.Test.RateLimiter.reset!()
      File.rm_rf!(base)

      for {{app, key}, value} <- prev do
        if is_nil(value),
          do: Application.delete_env(app, key),
          else: Application.put_env(app, key, value)
      end
    end)

    # Registered after the directory's removal, so it runs before it: the
    # work a case started (a scheduled run, a delivery, a frame's run, a
    # child) stops before the directory it writes into is removed.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok
  end

  # ==========================================================================
  # The roster
  # ==========================================================================

  test "every entry that names an origin has one driver, and every driver such a row" do
    assert Enum.sort(Enum.map(@rows, &{&1.module, &1.site})) == Enum.sort(Map.keys(@drivers))
  end

  for %{module: module, site: site, origin: origin} <- @rows do
    label = if origin == :inherits, do: "its root's origin", else: "the origin #{origin}"

    @tag entry: {module, site}, origin: origin
    test "#{inspect(module)}.#{site} builds a context carrying #{label}",
         %{conn: conn, entry: entry, origin: origin} do
      driver = Map.fetch!(@drivers, entry)

      case apply(__MODULE__, driver, [conn]) do
        {:inherits, root, seen} ->
          assert origin == :inherits
          # The root was admitted on the scheduler's path, so a context
          # that fell back to the console's origin would show.
          assert root == :schedule
          assert seen != []
          assert Enum.all?(seen, &(&1 == root)), "#{inspect(entry)} carried #{inspect(seen)}"

        seen when is_list(seen) ->
          assert origin in Prima.Origin.values()
          assert seen != []
          assert Enum.all?(seen, &(&1 == origin)), "#{inspect(entry)} built #{inspect(seen)}"
      end
    end
  end

  # ==========================================================================
  # Drivers. Each answers the origins of the contexts its entry built, or
  # `{:inherits, root, seen}` for an in-chain entry. Wherever a request
  # can say something, it names another origin; the entry decides.
  # ==========================================================================

  def gate_in_chain(_conn) do
    ctx = scheduled()
    authority = granting()
    lineage = AttemptFixtures.lineage!(ctx, %{authority: authority})

    {:ok, %{"origin" => seen}} =
      with_probe(fn ->
        Sanctum.Gate.call_in_chain(
          Probe.tool(),
          Sanctum.Context.enter_guest(ctx),
          %{"action" => "peek", "origin" => "interactive"},
          authority,
          lineage: lineage
        )
      end)

    {:inherits, row_origin(lineage.root_execution_id), [origin(seen)]}
  end

  def host_tool_call(_conn) do
    fixture =
      AttemptFixtures.attached!(
        ctx: scheduled(),
        authority: granting(),
        entry_ref: "#{@node}:0.1.0",
        reservation: true
      )

    answer =
      with_probe(fn ->
        AttemptFixtures.call(fixture, "tool_call", %{
          "name" => Probe.tool(),
          "args" => %{"action" => "peek", "origin" => "interactive"},
          "origin" => "interactive"
        })
      end)

    assert %{"ok" => %{"origin" => seen}} = answer
    {:inherits, row_origin(fixture.execution_id), [origin(seen)]}
  end

  def mcp_router(_conn) do
    # The context arrives claiming the console's origin.
    ctx = %{
      Sanctum.TestContext.local()
      | origin: :interactive,
        call_id: Prima.UUID7.generate_id("call")
    }

    message = %Prima.MCP.Message{
      type: :request,
      id: 1,
      method: "tools/call",
      params: %{
        "name" => Probe.tool(),
        "arguments" => %{"action" => "peek", "origin" => "interactive"}
      }
    }

    assert {:ok, %{"content" => [%{"text" => text}], "isError" => false}} =
             with_probe(fn -> Emissary.MCP.Router.dispatch(ctx, message) end)

    [origin(Jason.decode!(text)["origin"])]
  end

  def http_api(_conn) do
    n = System.unique_integer([:positive])

    {ctx, user} =
      Sanctum.TestContext.person!(Sanctum.TestContext.local(), %{
        email: "origin#{n}@example.com"
      })

    # The key's context names its person's namespace and their own
    # athanor, as a signed-in person's does.
    {:ok, _} = Sanctum.Tenancy.Users.set_namespace(ctx.instance, user, ctx.namespace)
    ctx = %{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id}

    {:ok, key} =
      Sanctum.TestContext.create_key(ctx, %{
        name: "origin-#{n}",
        scope: ["execute"]
      })

    {:ok, session} = Sanctum.TestContext.create_session(Sanctum.TestContext.issuer!(ctx))

    # An API key, a session token and no credential at all: the HTTP API
    # is programmatic whichever proves who is calling.
    for bearer <- [key.api_key, session.token, nil] do
      conn =
        build_conn(:get, "/api/v1/whoami?origin=interactive")
        |> put_req_header("x-cyfr-origin", "interactive")

      conn = if bearer, do: put_req_header(conn, "authorization", "Bearer " <> bearer), else: conn

      conn =
        conn
        |> CyfrWeb.ConnCase.admitted()
        |> CyfrWeb.Plugs.CallIdentity.call(CyfrWeb.Plugs.CallIdentity.init([]))
        |> Sanctum.ClientIp.put_ingress(:loopback)
        |> CyfrWeb.Plugs.Authenticate.call(CyfrWeb.Plugs.Authenticate.init([]))

      refute conn.halted
      assert conn.assigns.context.authenticated == not is_nil(bearer)
      conn.assigns.context.origin
    end
  end

  def frame_invoke(_conn) do
    frame_calls(:invoke, %{ref: "r:local.undeclared", function: "api#run", args: %{}})
  end

  def frame_action(_conn) do
    frame_calls(:action, %{operation: "execution.list", args: %{}})
  end

  def webhook_delivery(conn) do
    ctx = Sanctum.TestContext.local()
    runnable!(ctx, [%{"ran" => true}])
    hook = hook!(ctx)
    watch_deliveries()

    # The body and a header name another origin; neither is read.
    delivered =
      conn
      |> put_req_header("x-cyfr-origin", "interactive")
      |> post_signed(hook, ~s({"origin":"interactive"}))

    request_id = json_response(delivered, 200)["request_id"]
    assert_receive {:delivered, ^request_id}, 30_000

    for execution <- executions(request_id: request_id), do: origin(execution.origin)
  end

  def schedule_fire(_conn) do
    {ctx, _person} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    runnable!(ctx, [%{"ran" => true}])
    Application.put_env(:cyfr, :cron_scheduler_enabled, true)

    {:ok, schedule} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        name: "origin-#{System.unique_integer([:positive])}",
        # An hourly time half an hour away whenever the case runs: no tick
        # reaches it again while the case does.
        cron_expression: "#{DateTime.add(DateTime.utc_now(), 1_800, :second).minute} * * * *",
        reference: "#{@dep}:0.1.0",
        resolved_reference: @dep_ref,
        # A reagent's schedule carries the call each fire runs.
        input: ~s({"function":"api#run","args":{}}),
        profile_id: "prof_origin_dep",
        next_run_at: DateTime.add(DateTime.utc_now(), -5, :second),
        cap: 1_000
      })

    start_supervised!(Opus.Schedules.Scheduler)

    wait_until(
      fn -> match?([%{status: "completed"}], executions(schedule_id: schedule.id)) end,
      30_000
    )

    for execution <- executions(schedule_id: schedule.id), do: origin(execution.origin)
  end

  def device_channel(_conn) do
    for origin <- ["programmatic", "webhook"] do
      {:ok, state} =
        DeviceChannel.connect(%{
          endpoint: CyfrWeb.Endpoint,
          transport: :websocket,
          options: [],
          params: %{"origin" => origin},
          connect_info: %{
            peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
            x_headers: [{"x-cyfr-ingress", "loopback"}],
            uri: URI.parse("http://localhost/device/websocket")
          }
        })

      {:ok, state} = DeviceChannel.init(state)
      state.ctx.origin
    end
  end

  # A subscription naming an origin is refused unread, building no
  # context; the one the connection binds to is the frame's.
  def frame_socket(_conn) do
    source = frame_source!()
    name = "origin-socket-#{System.unique_integer([:positive])}"
    frame = frame!(source, name, declared!(source, name))
    socket = Cyfr.Test.FrameSocket.connect(:shared)
    named = TinctureWire.subscribe(1, frame.bearer, "mcp_servers.changes", nil)
    Cyfr.Test.FrameSocket.send_text(socket, Map.put(named, "origin", "programmatic"))
    assert_receive {:socket, ^socket, %{"sub" => 1, "type" => "ended"}}, 10_000
    assert Cyfr.Test.FrameSocket.state(socket).caller == nil

    Cyfr.Test.FrameSocket.subscribe(socket, 2, frame.bearer, "mcp_servers.changes")
    assert_receive {:socket, ^socket, %{"sub" => 2, "type" => "subscribed"}}, 10_000
    [Cyfr.Test.FrameSocket.state(socket).caller.ctx.origin]
  end

  # ==========================================================================
  # Beside the rows
  # ==========================================================================

  describe "the console" do
    test "a mounted view's context and a per-request read's are interactive", %{conn: conn} do
      conn = log_in_user(conn, test_user())
      {view, _html} = mount_athanor(conn, "/executions")

      assert %{socket: %{assigns: %{context: %Sanctum.Context{origin: :interactive}}}} =
               :sys.get_state(view.pid)

      assert is_binary(Plug.Conn.get_session(conn, session_key()))

      assert {:ok, %Sanctum.Context{origin: :interactive}} =
               conn
               |> CyfrWeb.ConnCase.admitted()
               |> Sanctum.ClientIp.put_ingress(:loopback)
               |> CyfrWeb.ContextGuard.authenticate(seated_athanor().id)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the rows a run writes" do
    test "a root records its context's origin and names none of a caller's; a child records its parent's" do
      root =
        Opus.Record.new(scheduled(), "r:local.origin-root:0.1.0", %{},
          function: "api#run",
          origin: :interactive
        )

      :ok = Opus.Record.write_started(scheduled(), root)

      # A child whose context says `interactive` is still its parent's.
      interactive = %{scheduled() | origin: :interactive}

      child =
        Opus.Record.new(
          interactive,
          "r:local.origin-child:0.1.0",
          %{},
          function: "api#run",
          parent_execution_id: root.id,
          root_execution_id: root.id
        )

      {:ok, grant} =
        Opus.Record.inherited_grant(interactive.instance, interactive.athanor_id, root.id)

      :ok = Opus.Record.write_started(interactive, child, grant: grant)

      assert row_origin(root.id) == :schedule
      assert row_origin(child.id) == :schedule
    end

    test "a child a scheduled root admits through the HostAPI carries schedule, never interactive" do
      parent_and_target!()
      start_supervised!({ScriptedWorker, ref: "r:local.unscripted", script: []})

      fixture =
        AttemptFixtures.attached!(
          ctx: scheduled(),
          authority: parent_authority(),
          entry_ref: "#{@parent}:1.0.0",
          worker: ScriptedWorker.endpoint(),
          reservation: true
        )

      assert row_origin(fixture.execution_id) == :schedule

      # The runner's body names an origin; nothing reads it.
      assert %{"ok" => answer} =
               AttemptFixtures.call(fixture, "admit_child", %{
                 "reference" => "#{@target}:1.0.0",
                 "function" => "api#run",
                 "args" => %{},
                 "child_key" => "ck_#{System.unique_integer([:positive])}",
                 "origin" => "interactive"
               })

      child = child!(fixture, answer)
      assert row_origin(child.execution_id) == :schedule
      assert %{"ok" => _} = fail!(child, "done")
      assert %{"ok" => _} = fail!(fixture, "done")
    end

    test "a frame's invoke, and a public page's, root their runs on the frame path's origin" do
      source = frame_source!()
      runnable_dep!(source)

      node = tincture!(source, "origin-run", %{}, [%{"ref" => @dep, "reason" => "dep"}])
      _owner = tincture_profile!(source, node, :owner)
      frame = frame!(source, "origin-run", digest_of("origin-run"), 1)

      body = TinctureWire.request(:invoke, %{ref: @dep_ref, function: "api#run", args: %{}})
      assert data(:invoke, body, bearer: frame.bearer).status == 200

      public = tincture!(source, "origin-public", %{}, [%{"ref" => @dep, "reason" => "dep"}])
      _public = tincture_profile!(source, public, :public)

      public_body =
        TinctureWire.request(:invoke, %{
          ref: @dep_ref,
          function: "api#run",
          args: %{},
          public: %{athanor: address(source), publisher: "local", name: "origin-public"}
        })

      assert data(:invoke, public_body).status == 200

      rows =
        Arca.Repo.all(
          from(e in Arca.Schemas.Execution,
            where: like(e.reference, ^"#{@dep}%") and is_nil(e.parent_execution_id),
            select: {e.origin, e.caller}
          )
        )

      # Each run's caller is the tincture its frame or page shows, nearer
      # than the person behind the frame.
      assert Enum.sort(rows) == [
               {"interactive", "tincture:local.origin-public"},
               {"interactive", "tincture:local.origin-run"}
             ]
    end
  end

  describe "the caller a root records" do
    test "a person's session and a key on the HTTP API, a page and a paired device each name " <>
           "their starter, and no argument a caller sends names one" do
      %{source: source, user: user, session: session} = seated!()

      {:ok, key} =
        Sanctum.TestContext.create_key(source, %{
          name: "caller-#{System.unique_integer([:positive])}",
          scope: ["execute", "entry_read", "storage_read"]
        })

      runnable!(source, for(_ <- 1..4, do: %{"ran" => true}))

      # The cookie names the CYFR that issued it, as sign-in writes it
      # (`CyfrWeb.SessionCookie.put/3`).
      {:ok, page} =
        Plug.Test.conn(:get, "/")
        |> Plug.Test.init_test_session(%{
          CyfrWeb.ContextGuard.session_key() => session.token,
          "instance" => source.instance.id
        })
        |> CyfrWeb.ConnCase.admitted(source.instance)
        |> Sanctum.ClientIp.put_ingress(:loopback)
        |> CyfrWeb.ContextGuard.authenticate(source.athanor_id)

      keyed = api!(key.api_key)
      assert is_binary(keyed.api_key_id)

      ran =
        for ctx <- [api!(session.token), keyed, page] do
          assert {:ok, %{execution_id: id}} = run(ctx, %{}), inspect(ctx.auth_method)
          caller(id)
        end

      {client_id, device_run} = device_run!(user.id)

      assert ran ++ [caller(device_run)] == [
               "person",
               "key:" <> keyed.api_key_id,
               "person",
               "device:" <> client_id
             ]

      # The run's arguments are the operation's closed set: one naming a
      # caller is refused before anything is admitted.
      before = Arca.Repo.aggregate(Arca.Schemas.Execution, :count)

      assert {:error, %Prima.Refusal{reason: {:invalid_argument, "Unknown field: caller"}}} =
               run(page, %{"caller" => "agent:aqua"})

      assert Arca.Repo.aggregate(Arca.Schemas.Execution, :count) == before
    end

    test "a frame's declared execution.run names its tincture, the same for each of its " <>
           "versions" do
      %{source: source} = seated!()
      echo!(source)
      runnable!(source, [%{"ran" => true}, %{"ran" => true}])
      name = "caller-act-#{System.unique_integer([:positive])}"
      block = %{"actions" => ["execution.run"]}
      deps = [%{"ref" => "r:local.echo", "reason" => "echo"}]
      tincture!(source, name, block, deps)
      tincture!(source, name, block, deps, "2.0.0")
      revision = granted!(source, name)

      for version <- ["1.0.0", "2.0.0"] do
        frame = frame!(source, name, digest_of(name, version), revision, version)

        request =
          TinctureWire.request(:action, %{
            operation: "execution.run",
            args: %{"reference" => @dep_ref, "function" => "api#run", "args" => %{}}
          })

        assert data(:action, request, bearer: frame.bearer).status == 200, version
      end

      callers =
        Arca.Repo.all(
          from(e in Arca.Schemas.Execution,
            where: e.reference == ^@dep_ref and e.athanor_id == ^source.athanor_id,
            select: e.caller
          )
        )

      assert callers == ["tincture:local.#{name}", "tincture:local.#{name}"]
    end

    test "a webhook whose body names a caller records its own webhook" do
      ctx = Sanctum.TestContext.local()
      runnable!(ctx, [%{"ran" => true}])
      hook = hook!(ctx)
      watch_deliveries()

      delivered =
        build_conn()
        |> put_req_header("x-cyfr-caller", "agent:aqua")
        |> post_signed(hook, ~s({"caller":"agent:aqua","args":{"caller":"person"}}))

      request_id = json_response(delivered, 200)["request_id"]
      assert_receive {:delivered, ^request_id}, 30_000

      row = Arca.Repo.get_by!(Arca.Schemas.Webhook, slug: hook.slug)
      assert [execution] = executions(request_id: request_id)
      assert execution.caller == "webhook:" <> row.id
    end

    test "a reagent's child whose args name a caller records none and reads its root's" do
      parent_and_target!()
      start_supervised!({ScriptedWorker, ref: "r:local.unscripted", script: []})

      # A person's run of the parent reagent.
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:prism),
          authority: parent_authority(),
          entry_ref: "#{@parent}:1.0.0",
          worker: ScriptedWorker.endpoint(),
          reservation: true
        )

      assert caller(fixture.execution_id) == "person"

      # The child's args and the runner's body both name a caller;
      # nothing reads either.
      assert %{"ok" => answer} =
               AttemptFixtures.call(fixture, "admit_child", %{
                 "reference" => "#{@target}:1.0.0",
                 "function" => "api#run",
                 "args" => %{"caller" => "agent:aqua"},
                 "child_key" => "ck_#{System.unique_integer([:positive])}",
                 "caller" => "agent:aqua"
               })

      child = child!(fixture, answer)
      assert caller(child.execution_id) == nil
      {:ok, record} = Opus.Record.get(Sanctum.TestContext.local(:prism), child.execution_id)
      assert Opus.Record.caller(record) == {:ok, :person}
      assert %{"ok" => _} = fail!(child, "done")
      assert %{"ok" => _} = fail!(fixture, "done")
    end

    test "a key's invoke of a tincture names the tincture, over the key behind it" do
      %{source: source} = seated!()
      runnable_dep!(source)
      node = tincture!(source, "caller-key", %{}, [%{"ref" => @dep, "reason" => "dep"}])
      _owner = tincture_profile!(source, node, :owner)

      {:ok, key} =
        Sanctum.TestContext.create_key(source, %{
          name: "caller-#{System.unique_integer([:positive])}",
          scope: ["execute", "entry_read", "storage_read"]
        })

      keyed = api!(key.api_key)
      assert is_binary(keyed.api_key_id)

      # The tool answers the reagent's result alone; the run is the
      # dependency's root row.
      assert {:ok, _result} =
               Sanctum.Gate.call_external("tincture", keyed, %{
                 "action" => "invoke_protected",
                 "publisher" => "local",
                 "tincture_name" => "caller-key",
                 "reference" => @dep_ref,
                 "function" => "api#run",
                 "args" => %{}
               })

      [id] =
        Arca.Repo.all(
          from(e in Arca.Schemas.Execution,
            where: e.reference == ^@dep_ref and is_nil(e.parent_execution_id),
            select: e.id
          )
        )

      # The run's context still carries the key (`Sanctum.build_tincture_context/2`);
      # the tincture is nearer.
      assert caller(id) == "tincture:local.caller-key"
    end
  end

  describe "a webhook replayed" do
    test "runs once under its idempotency, and its row keeps the origin webhook", %{conn: conn} do
      ctx = Sanctum.TestContext.local()
      runnable!(ctx, [%{"ran" => true}, %{"ran" => true}])
      hook = hook!(ctx, idempotency_key_header: "x-delivery-id")
      watch_deliveries()

      first =
        conn
        |> put_req_header("x-delivery-id", "delivery-1")
        |> post_signed(hook, ~s({"n":1}))

      request_id = json_response(first, 200)["request_id"]
      assert_receive {:delivered, ^request_id}, 30_000

      replayed =
        build_conn()
        |> put_req_header("x-delivery-id", "delivery-1")
        |> post_signed(hook, ~s({"n":1}))

      assert %{"status" => "duplicate"} = json_response(replayed, 200)

      assert [%{origin: "webhook", caller: caller}] =
               Arca.Repo.all(
                 from(e in Arca.Schemas.Execution, where: like(e.reference, ^"#{@dep}%"))
               )

      # The run's caller is the webhook's row, which its controller hands in.
      row = Arca.Repo.get_by!(Arca.Schemas.Webhook, slug: hook.slug)
      assert caller == "webhook:" <> row.id
    end
  end

  describe "a hidden frame" do
    @window %{x: 0, y: 0, w: 3000, h: 5000}

    test "the shell suspends a hidden frame only when it holds no background grant" do
      # An app of the visible canvas, and two apps of a hidden one.
      idle = {:app, "work", "t:local.idle"}

      frames =
        [
          shell_frame({:app, "main", "t:local.shown"}, {:window, @window}, false),
          shell_frame({:app, "work", "t:local.kept"}, {:window, @window}, true),
          shell_frame(idle, {:tile, :right, 2500}, false)
        ]
        |> Enum.reduce(%{Prism.Frames.new() | canvas: "main"}, fn frame, t ->
          %{t | frames: Map.put(t.frames, frame.key, frame), order: t.order ++ [frame.key]}
        end)
        |> Prism.Frames.visibility()

      assert Prism.Frames.plan(frames) == [{:freeze, idle}]
    end

    test "one its background grant keeps live is admitted as interactive; a suspended one is refused" do
      source = frame_source!()
      frame = frame!(source, "hidden-dash", declared!(source, "hidden-dash"))

      # Hidden but standing, as its background grant leaves it: admitted on
      # the frame path, and the origin says how, not that anyone watches.
      conn = action(frame.bearer, "system.status")
      assert conn.status == 200
      assert conn.assigns.context.origin == :interactive

      {:ok, _} = TinctureAuth.suspend_frame(source, frame.id)
      assert action(frame.bearer, "system.status").status == 403
    end
  end

  # ==========================================================================
  # Helpers
  # ==========================================================================

  defp with_probe(fun), do: Sanctum.Catalog.with_providers([Probe], fun)

  # A context the scheduler's fire builds, in the fixture athanor.
  defp scheduled do
    local = Sanctum.TestContext.local()
    Sanctum.Context.for_scheduled(local.instance, local.user_id, athanor_id: local.athanor_id)
  end

  defp origin(nil), do: nil

  defp origin(spelling) when is_binary(spelling) do
    {:ok, origin} = Prima.Origin.from_wire(spelling)
    origin
  end

  defp row_origin(execution_id),
    do: origin(Arca.Repo.get!(Arca.Schemas.Execution, execution_id).origin)

  defp executions(filters),
    do: Arca.Repo.all(from(e in Arca.Schemas.Execution, where: ^filters))

  # An authority rooted at `@node` whose ingress edge grants the probe.
  defp granting do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @node => %{
            "limits" => Graph.limits_map(),
            "edges" => %{"@ingress" => %{"tools" => ["#{Probe.tool()}.peek"]}}
          }
        }
      })

    {:ok, authority} =
      Authority.root(
        %{
          profile_id: "prof-origin",
          consent_id: "consent-origin",
          source_ref: @node,
          kind: :owner,
          invoke_mode: :open_inert,
          activation: %{@node => "sha256:origin"}
        },
        blob,
        ceiling: Graph.ceiling()
      )

    authority
  end

  # The parent reagent and the target its run admits a child of, each
  # registered with its WIT folder.
  defp parent_and_target! do
    for name <- ["origin-parent", "origin-target"] do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          Sanctum.TestContext.local(),
          Guests.wasm(:reagent),
          %{name: name, version: "1.0.0"},
          unit_files: Guests.unit_files(:reagent)
        )
    end

    :ok
  end

  # A root authority bound at the parent reagent, consenting to invoke the
  # target.
  defp parent_authority do
    nodes = %{
      @parent => %{
        "limits" => Graph.limits_map(),
        "edges" => %{"@ingress" => %{"tools" => []}, @target => %{}}
      },
      @target => %{"limits" => Graph.limits_map(), "edges" => %{}}
    }

    {:ok, blob} = Blob.parse(%{"canonical" => "jcs-1", "nodes" => nodes})

    {:ok, authority} =
      Authority.root(
        %{
          profile_id: "prof-origin-parent",
          consent_id: "consent-origin-parent",
          source_ref: @parent,
          kind: :owner,
          invoke_mode: :open_inert,
          activation: %{@parent => Prima.Digest.sha256("origin-parent")}
        },
        blob,
        ceiling: Graph.ceiling()
      )

    authority
  end

  # The admitted child as its runner holds it: its keys, opened with the
  # calling attempt's seal key.
  defp child!(fixture, answer) do
    assert %{"assignment" => token, "attempt_keys" => sealed} = answer
    {:ok, keys} = Prima.WorkerAuth.open_attempt_keys(fixture.keys.seal, sealed)
    {:ok, assignment} = Prima.Assignment.read(token)

    Map.merge(keys.attempt, %{
      boot: fixture.boot,
      runner: fixture.runner,
      member: assignment.member,
      keys: keys,
      call_key: keys.call
    })
  end

  defp fail!(child, error) do
    AttemptFixtures.call(child, "fail", %{
      "outcome" => AttemptFixtures.outcome(child, "failed", %{"error" => error})
    })
  end

  # A reagent that runs: the dependency published, its profile's head
  # consent activating it, and a scripted worker service answering its
  # runs.
  defp runnable!(ctx, script) do
    runnable_dep!(ctx)

    :ok =
      Sanctum.Test.ConsentFixtures.seed_head!(
        ctx,
        %{
          id: "prof_origin_dep",
          kind: :owner,
          source_ref: @dep,
          label: "default",
          status: :active
        },
        %{
          id: "consent-prof_origin_dep",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: "sha256:shape-origin",
          commit_digest: "sha256:commit-origin",
          resolved_policy:
            Jason.encode!(%{
              "canonical" => "jcs-1",
              "nodes" => %{
                @dep => %{"limits" => Graph.limits_map(), "edges" => %{"@ingress" => %{}}}
              }
            }),
          activation: %{@dep => digest_of("origin-dep")},
          vault_refs: []
        }
      )

    start_supervised!({ScriptedWorker, ref: @dep_ref, script: script})
    ScriptedWorker.fresh_limits!(ctx, [@dep_ref])
  end

  defp runnable_dep!(ctx) do
    {:ok, _dep} =
      Compendium.Registry.publish_bytes(
        ctx,
        Guests.wasm(:reagent),
        %{name: "origin-dep", version: "0.1.0"},
        unit_files: Guests.unit_files(:reagent)
      )

    :ok
  end

  defp hook!(ctx, attrs \\ []) do
    {:ok, hook} =
      Sanctum.TestContext.create_webhook(
        ctx,
        Map.merge(
          %{
            name: "origin-#{System.unique_integer([:positive])}",
            target_ref: @dep_ref,
            function: "api#run",
            profile_id: "prof_origin_dep",
            replay_protection: "none"
          },
          Map.new(attrs)
        )
      )

    hook
  end

  defp post_signed(conn, hook, body) do
    signature =
      "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, hook.secret, body), case: :lower)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-cyfr-signature", signature)
    |> post("/hooks/" <> hook.slug, body)
  end

  # Each delivery's task ends with its stop event.
  defp watch_deliveries do
    id = {__MODULE__, make_ref()}
    test = self()

    :telemetry.attach(
      id,
      [:cyfr, :emissary, :webhook, :invoke, :stop],
      fn _event, _measurements, meta, _ -> send(test, {:delivered, meta.request_id}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # Every context the tincture data routes build for `kind`: a frame's,
  # under its credential, and a public page's. Each asks for what its
  # tincture does not declare, so it is refused after the caller is
  # established, before anything is dispatched.
  defp frame_calls(kind, request) do
    source = frame_source!()

    name = "origin-#{kind}-#{System.unique_integer([:positive])}"

    frame = frame!(source, name, declared!(source, name))
    public = public_tincture!(source)

    framed = data(kind, TinctureWire.request(kind, request), bearer: frame.bearer)

    paged =
      data(
        kind,
        TinctureWire.request(
          kind,
          Map.put(request, :public, %{athanor: address(source), publisher: "local", name: public})
        )
      )

    # A body naming an origin is refused unread: no context is built.
    named = Map.put(TinctureWire.request(kind, request), "origin", "programmatic")
    unread = data(kind, named, bearer: frame.bearer)
    assert unread.status == 400
    refute Map.has_key?(unread.assigns, :context)

    for conn <- [framed, paged] do
      assert conn.status == 403
      conn.assigns.context.origin
    end
  end

  # A person signed in and working in their own athanor, holding the
  # frames' dependency.
  defp frame_source! do
    %{source: source} = seated!()
    echo!(source)
    source
  end

  # A person, the session they signed in with to their own athanor, and
  # the context it establishes there, whose namespace a key of theirs names.
  defp seated! do
    {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    {:ok, _} = Sanctum.Tenancy.Users.set_namespace(person.instance, user, person.namespace)
    own = Sanctum.Test.People.athanor!(user)
    Sanctum.TestContext.ready!(own.id)
    issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
    {:ok, session} = Sanctum.TestContext.create_session(issuer)
    {:ok, source} = Sanctum.Caller.establish(issuer.instance, session.token, entry: :loopback)
    %{source: source, user: user, session: session}
  end

  # The context the HTTP API's plugs build for `bearer`.
  defp api!(bearer) do
    conn =
      build_conn(:post, "/api/v1/whoami")
      |> put_req_header("authorization", "Bearer " <> bearer)
      |> CyfrWeb.ConnCase.admitted()
      |> CyfrWeb.Plugs.CallIdentity.call(CyfrWeb.Plugs.CallIdentity.init([]))
      |> Sanctum.ClientIp.put_ingress(:loopback)
      |> CyfrWeb.Plugs.Authenticate.call(CyfrWeb.Plugs.Authenticate.init([]))

    refute conn.halted
    conn.assigns.context
  end

  # `execution.run` of the dependency's `api#run` through the gate, with
  # `extra` beside.
  defp run(ctx, extra) do
    Sanctum.Gate.call_external(
      "execution",
      ctx,
      Map.merge(
        %{"action" => "run", "reference" => @dep_ref, "function" => "api#run", "args" => %{}},
        extra
      )
    )
  end

  defp caller(execution_id), do: Arca.Repo.get!(Arca.Schemas.Execution, execution_id).caller

  # A device of `user_id`'s, paired and proven on a channel, whose intent
  # runs the dependency: its client id and the run's id.
  defp device_run!(user_id) do
    paired = Sanctum.Test.Devices.paired!(user_id)
    {_pub, private} = paired.key

    {:ok, state} =
      DeviceChannel.connect(%{
        endpoint: CyfrWeb.Endpoint,
        transport: :websocket,
        options: [],
        params: %{},
        connect_info: %{
          peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
          x_headers: [{"x-cyfr-ingress", "loopback"}],
          uri: URI.parse("http://localhost/device/websocket")
        }
      })

    {:ok, state} = DeviceChannel.init(state)

    {:reply, :ok, {:text, json}, state} =
      device_frame(
        state,
        {:connect, %{client_id: paired.client_id, certificate: paired.certificate}}
      )

    {:ok, {:challenge, %{challenge: challenge}}} = Prima.Device.decode(Jason.decode!(json), :home)

    {:push, [_standing], state} =
      device_frame(state, {:proof, %{proof: Prima.DeviceCert.Proof.sign(challenge, private)}})

    intent = %{
      id: "int_run",
      operation: "execution.run",
      args: %{"reference" => @dep_ref, "function" => "api#run"}
    }

    {:reply, :ok, {:text, json}, _state} = device_frame(state, {:intent, intent})

    assert {:ok, {:answer, %{id: "int_run", result: %{"execution_id" => id}}}} =
             Prima.Device.decode(Jason.decode!(json), :home)

    {paired.client_id, id}
  end

  defp device_frame(state, message),
    do:
      DeviceChannel.handle_in(
        {Jason.encode!(Prima.Device.encode(message)), [opcode: :text]},
        state
      )

  # A public tincture's address: its athanor's route segment.
  defp address(ctx) do
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    Sanctum.Tenancy.Athanors.route_slug(athanor)
  end

  # The reagent the frames' tinctures name as their static dependency,
  # installed so a tincture's closure resolves as an installed one does.
  defp echo!(ctx) do
    put_row!(ctx, "r", "echo", %{
      "name" => "echo",
      "version" => "1.0.0",
      "publisher" => "local"
    })
  end

  # A tincture version in the source's athanor declaring `block` and the
  # static dependencies `deps`. Answers its reference.
  defp tincture!(ctx, name, block, deps, version \\ "1.0.0") do
    put_version!(ctx, name, %{
      "name" => name,
      "version" => version,
      "publisher" => "local",
      "tincture" => Map.merge(%{"entry" => "index.html"}, block),
      "dependencies" => %{"static" => deps}
    })
  end

  # A version's row, as the registry records it. Answers its reference.
  defp put_version!(ctx, name, manifest), do: put_row!(ctx, "t", name, manifest)

  defp put_row!(ctx, kind, name, manifest) do
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: manifest["version"],
        kind: kind,
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    "t:local.#{name}"
  end

  # A tincture declaring one action and one stream. Answers its release digest.
  defp declared!(ctx, name) do
    tincture!(
      ctx,
      name,
      %{"actions" => ["system.status"], "streams" => [%{"name" => "mcp_servers.changes"}]},
      [%{"ref" => "r:local.echo", "reason" => "echo"}]
    )

    digest_of(name)
  end

  # A public tincture, as its public profile makes it. Answers its name.
  defp public_tincture!(ctx) do
    name = "origin-public-#{System.unique_integer([:positive])}"
    declared!(ctx, name)

    {:ok, _} =
      Arca.Test.Writers.put_profile(%{
        id: "prof_#{name}",
        athanor_id: ctx.athanor_id,
        source_ref: "t:local.#{name}",
        kind: "public",
        label: "public",
        status: "active"
      })

    name
  end

  # A profile of `kind` for the tincture `node`, whose head consent binds
  # its edge to the dependency.
  defp tincture_profile!(ctx, node, kind) do
    id = "prof_#{kind}_#{System.unique_integer([:positive])}"
    {:ok, entry, _ref} = Compendium.Entry.resolve_entry(ctx, node)
    {:ok, %{graph: activation}} = Compendium.Activation.resolve_verified(ctx, entry)

    :ok =
      Sanctum.Test.ConsentFixtures.seed_head!(
        ctx,
        %{id: id, kind: kind, source_ref: node, label: to_string(kind), status: :active},
        %{
          id: "consent_#{id}",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: if(kind == :public, do: :edge_only, else: :open_inert),
          shape_digest: "sha256:shape-#{id}",
          commit_digest: "sha256:commit-#{id}",
          resolved_policy:
            Jason.encode!(%{
              "canonical" => "jcs-1",
              "nodes" => %{
                node => %{
                  "limits" => Graph.limits_map(),
                  "edges" => %{"@ingress" => %{}, @dep => %{}}
                },
                @dep => %{"limits" => Graph.limits_map(), "edges" => %{}}
              }
            }),
          activation: activation,
          vault_refs: []
        }
      )

    start_worker_once!()
    id
  end

  # The dependency's scripted worker service, started by the first profile
  # a test makes.
  defp start_worker_once! do
    if is_nil(Process.whereis(ScriptedWorker)) do
      start_supervised!({ScriptedWorker, ref: @dep_ref, script: [%{"ok" => 1}, %{"ok" => 2}]})
      ScriptedWorker.fresh_limits!(Sanctum.TestContext.local(), [@dep_ref])
    end

    :ok
  end

  defp digest_of(name) do
    Arca.Repo.one!(
      from(c in Arca.Schemas.Entry,
        where: c.name == ^name,
        select: c.release_digest,
        limit: 1
      )
    )
  end

  defp digest_of(name, version) do
    Arca.Repo.one!(
      from(c in Arca.Schemas.Entry,
        where: c.name == ^name and c.version == ^version,
        select: c.release_digest
      )
    )
  end

  # A frame the shell would open for `name`, minted at `revision`, or by
  # default at revision 1 of a grant made as the person would make it: its
  # credential, row id and frame id.
  defp frame!(source, name, digest, revision \\ nil, version \\ "1.0.0") do
    revision = revision || granted!(source, name)
    reference = %{publisher: "local", name: name, version: version}
    frame_id = "frm_origin_#{System.unique_integer([:positive])}"

    {:ok, %{credential: bearer, id: id}} =
      TinctureAuth.mint_frame_credential(source, reference, digest, revision, frame_id)

    %{bearer: bearer, id: id, frame_id: frame_id}
  end

  defp granted!(source, name) do
    Sanctum.Test.ConsentFixtures.grant_tincture!(source, "t:local.#{name}")
    1
  end

  # A data request at the kind's route.
  defp data(kind, body, opts \\ []) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "null")

    conn =
      case Keyword.get(opts, :bearer) do
        nil -> conn
        bearer -> put_req_header(conn, "authorization", TinctureWire.bearer(bearer))
      end

    post(conn, TinctureWire.route(kind), Jason.encode!(body))
  end

  defp action(bearer, operation) do
    data(:action, TinctureWire.request(:action, %{operation: operation, args: %{}}),
      bearer: bearer
    )
  end

  # A frame as the shell holds one: shown or hidden by the canvas it sits
  # over and which canvas is visible, frozen by `plan/1` only when it may not run in
  # the background.
  defp shell_frame(key, placement, background) do
    %{
      key: key,
      id: "frm_#{inspect(key)}",
      tincture_id: "t:local.shell",
      reference: %{publisher: "local", name: "shell", version: "1.0.0"},
      src: nil,
      sandbox: nil,
      allow: nil,
      state: :live,
      refusal: nil,
      credential_id: nil,
      bearer: nil,
      placement: placement,
      stack: 0,
      minimised: false,
      visible: true,
      background: background,
      actions: [],
      boot: nil
    }
  end
end
