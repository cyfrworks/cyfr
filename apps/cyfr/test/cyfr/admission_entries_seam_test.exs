# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.AdmissionEntriesSeamTest do
  @moduledoc """
  Every admission entry `Cyfr.Boundaries.admission_entries/0` rosters,
  driven to its refusal: exactly one decision is recorded for the request,
  with the refusal's class, a null tenant and no call row when no caller
  had been established, its call row beside it naming the door the
  request came in by when one had (`Prima.Via`), and no second row from
  the transport.

  One driver per roster row: a row without a driver, or a driver without
  a row, fails the seam. HTTP entries are driven through the endpoint;
  the gate heads and the HostAPI entry by direct call; the scheduler by
  a due schedule whose run admission fails; the device channel through
  its transport callbacks, since no WebSocket client is in the
  dependencies.
  """

  # Flips rate limits, ownership standing and scheduler configuration.
  use Emissary.Web.ConnCase, async: false

  @moduletag auth: :key

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Boundaries
  alias Emissary.Web.DeviceChannel

  @mcp_unknown_tool_class "not_found"

  # The rows this seam drives: every entry.
  @entries Boundaries.admission_entries()

  setup do
    # The device channel's connect resolves its CYFR first: the configured
    # resolver answers the loopback listener with the suite's, whose file
    # every decision here is recorded in but the ingress's own.

    # The suite's CYFR's cached lease state, put back when the test ends.
    :ok = Cyfr.Test.Lease.keep!()
    Prima.Test.RateLimiter.reset!()

    keys = [
      cyfr: :tincture_rate_limit_max,
      cyfr: :cron_scheduler_enabled
    ]

    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    on_exit(fn ->
      for {{app, key}, value} <- prev do
        if is_nil(value),
          do: Application.delete_env(app, key),
          else: Application.put_env(app, key, value)
      end

      Prima.Test.RateLimiter.reset!()
    end)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # ==========================================================================
  # The roster and its drivers agree
  # ==========================================================================

  # Each driver answers `{where, expected}`: `where` finds the request's
  # decisions (`{:request, id}` by the transport's correlation id, `{:tool,
  # name}` by a name only this run used), and `expected` is the admission
  # and class the row must carry, and whether a caller had been established
  # and through which door.
  @drivers %{
    {Sanctum.Gate, :call_external} => :gate_external_head,
    {Sanctum.Gate, :call_in_chain} => :gate_in_chain_head,
    {Sanctum.Gate, :call_in_turn} => :gate_in_turn_head,
    {Sanctum.Gate, :open_stream} => :gate_stream_undeclared,
    {Emissary.MCP.Router, :dispatch} => :router_unknown_tool,
    {Emissary.Web.MCPController, :handle} => :mcp_batch,
    {Emissary.Web.MCPController, :method_not_allowed} => :mcp_get,
    {CyfrWeb.Plugs.Authenticate, :call} => :invalid_api_key,
    {CyfrWeb.Plugs.FrameRequest, :call} => :frame_request,
    {CyfrWeb.Plugs.ApiOrigin, :call} => :origin_rejected,
    {CyfrWeb.Plugs.ApiRateLimit, :call} => :mcp_rate_limited,
    {Emissary.Web.Plugs.MCPRequestMetadata, :call} => :missing_protocol_header,
    {CyfrWeb.Ingress, :call} => :slot_lost,
    {CyfrWeb.Plugs.TinctureRateLimit, :call} => :tincture_rate_limited,
    {Emissary.Web.TinctureDataController, :invoke} => :tincture_data_invoke_no_frame,
    {Emissary.Web.TinctureDataController, :system_action} => :tincture_data_action_no_frame,
    {Emissary.Web.TinctureDataController, :socket} => :tincture_socket_no_upgrade,
    {Emissary.Web.TinctureDataController, :canvas_socket} => :tincture_canvas_socket_no_upgrade,
    {Emissary.Web.WebhookController, :invoke} => :webhook_archived_athanor,
    {CyfrWeb.Plugs.VerifyWebhookSignature, :call} => :webhook_unsigned,
    {CyfrWeb.Plugs.WebhookIdempotency, :call} => :webhook_missing_idempotency_key,
    {CyfrWeb.Plugs.WebhookRateLimit, :call} => :webhook_rate_limited,
    {Emissary.Web.ExecutionEventsController, :stream} => :execution_events_unknown,
    {PrismWeb.DeviceUnlockController, :redeem} => :device_unlock_ticket_unknown,
    {Emissary.Web.OAuthCallbackController, :callback} => :oauth_callback_unknown_state,
    {CyfrWeb.Plugs.AuthRateLimit, :call} => :device_unlock_rate_limited,
    {PrismWeb.PasskeyController, :complete} => :sign_in_passkey_ticket_unknown,
    {Opus.Schedules.Scheduler, :handle_info} => :schedule_fire_refused,
    {Opus.Host.Children, :call} => :host_api_lost_attempt,
    {Emissary.Web.DeviceChannel, :handle_in} => :device_channel_unproven,
    {Emissary.Web.FrameSocket, :handle_in} => :frame_socket_no_credential
  }

  test "every roster row has one driver and every driver a row" do
    roster = Enum.map(@entries, &{&1.module, &1.site})
    assert Enum.sort(roster) == Enum.sort(Map.keys(@drivers))
  end

  # The entries that are not the endpoint's: the HostAPI's, the
  # scheduler's and the paired glass's.
  @off_endpoint [Opus.Host.Children, Opus.Schedules.Scheduler, DeviceChannel]

  # Whichever of the endpoint's listeners accepted a request, the request
  # meets every entry the endpoint carries: the loopback listener's path
  # carries each entry the HTTP drivers here reach the endpoint through,
  # and the proxy listener's path carries none the loopback's does not.
  test "every entry the endpoint carries is on the loopback path, and the proxy's on it too" do
    [loopback, proxy] =
      for path <- [:loopback, :http],
          do: Enum.find(Cyfr.Admission.roster(), &(&1.path == path))

    endpoint =
      for %{module: module} <- @entries, module not in @off_endpoint, uniq: true do
        inspect(module)
      end

    assert Enum.sort(loopback.entries) == Enum.sort(endpoint)
    assert proxy.entries -- loopback.entries == []
    assert loopback.listener == "CyfrWeb.Endpoint"
  end

  for %{module: module, site: site, plane: plane} <- @entries do
    @tag entry: {module, site}, plane: plane
    test "#{inspect(module)}.#{site} refuses as one recorded decision on the #{plane} plane",
         %{conn: conn, ctx: ctx, entry: entry, plane: plane} do
      driver = Map.fetch!(@drivers, entry)
      {where, expected} = apply(__MODULE__, driver, [conn, ctx])
      assert_one_decision(where, expected, plane)
    end
  end

  # ==========================================================================
  # The assertion
  # ==========================================================================

  defp assert_one_decision(where, expected, plane) do
    assert [decision] = decisions(where),
           "#{inspect(where)}: expected one decision, found #{inspect(decisions(where))}"

    assert decision.plane == Atom.to_string(plane)
    assert decision.admission == expected.admission

    case expected do
      %{class: class} -> assert decision.refusal_class == class
      %{completion: completion} -> assert decision.completion == completion
    end

    case expected.caller do
      :none ->
        # No caller was established: no actor, a null tenant, and no
        # call row (the table's tenant columns stay non-null).
        assert is_nil(decision.athanor_id)
        assert is_nil(decision.user_id)
        assert mcp_rows(where) == []

      {:established, via} ->
        refute is_nil(decision.athanor_id)
        # The transport writes no row of its own: the decision's is the one,
        # and it names the door the request came in by.
        assert [row] = mcp_rows(where)
        assert row.id == decision.call_id
        assert row.via == via
    end
  end

  # A decision recorded in another opening's file than the suite's.
  defp decisions({:in, instance, where}),
    do: Arca.Instance.bind(instance, fn -> decisions(where) end)

  defp decisions({:request, request_id}),
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id))

  defp decisions({:tool, tool}),
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == ^tool))

  defp mcp_rows({:in, instance, where}),
    do: Arca.Instance.bind(instance, fn -> mcp_rows(where) end)

  defp mcp_rows({:request, request_id}),
    do: Arca.Repo.all(from(l in Arca.Schemas.CallLog, where: l.request_id == ^request_id))

  defp mcp_rows({:tool, tool}),
    do: Arca.Repo.all(from(l in Arca.Schemas.CallLog, where: l.tool == ^tool))

  defp refused(class, caller), do: %{admission: "refused", class: class, caller: caller}

  defp request_id_of(conn) do
    assert [request_id] = get_resp_header(conn, "x-request-id")
    assert "req_" <> _ = request_id
    {:request, request_id}
  end

  # The wire's own answer names the class: the row must carry the same.
  defp api_class(conn) do
    assert conn.status >= 400
    Jason.decode!(conn.resp_body)["code"]
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  # ==========================================================================
  # Drivers: the gate's heads
  # ==========================================================================

  def gate_external_head(_conn, ctx) do
    request_id = Prima.UUID7.request_id()
    guest = Sanctum.Context.enter_guest(%{ctx | request_id: request_id})

    assert {:error, %Prima.Refusal{stage: :admission, class: :forbidden}} =
             Sanctum.Gate.call_external("system", guest, %{"action" => "status"})

    {{:request, request_id}, refused("forbidden", {:established, "screen"})}
  end

  def gate_in_chain_head(_conn, ctx) do
    request_id = Prima.UUID7.request_id()

    assert {:error, %Prima.Refusal{stage: :admission, class: :invalid_argument}} =
             Sanctum.Gate.call_in_chain(
               "system",
               %{ctx | request_id: request_id},
               "not an object",
               %Prima.Authority{},
               []
             )

    {{:request, request_id}, refused("invalid_argument", {:established, "screen"})}
  end

  def gate_in_turn_head(_conn, ctx) do
    request_id = Prima.UUID7.request_id()

    assert {:error, %Prima.Refusal{stage: :admission, class: :invalid_argument}} =
             Sanctum.Gate.call_in_turn("system", %{ctx | request_id: request_id}, "not an object")

    {{:request, request_id}, refused("invalid_argument", {:established, "screen"})}
  end

  def gate_stream_undeclared(_conn, ctx) do
    request_id = Prima.UUID7.request_id()

    assert {:error, %Prima.Refusal{stage: :admission, class: :not_found}} =
             Sanctum.Gate.open_stream(%{ctx | request_id: request_id}, "nobody.declares")

    {{:request, request_id}, refused("not_found", {:established, "screen"})}
  end

  # ==========================================================================
  # Drivers: the MCP transport
  # ==========================================================================

  defp mcp_call(conn, name, arguments) do
    conn
    |> put_req_header("content-type", "application/json")
    |> mcp_post(%{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments}
    })
  end

  def router_unknown_tool(conn, _ctx) do
    conn = mcp_call(conn, unique("no-such-tool"), %{"action" => "x"})
    assert json_response(conn, 400)["error"]["code"] == -32_602
    {request_id_of(conn), refused(@mcp_unknown_tool_class, {:established, "mcp"})}
  end

  def mcp_batch(conn, _ctx) do
    conn = mcp_post_as_is(conn, [%{"jsonrpc" => "2.0", "id" => 1, "method" => "server/discover"}])

    assert json_response(conn, 400)["error"]["code"] == -32_600
    {request_id_of(conn), refused("invalid_argument", {:established, "mcp"})}
  end

  def mcp_get(conn, _ctx) do
    conn = get(conn, "/mcp")
    assert json_response(conn, 405)
    {request_id_of(conn), refused("invalid_argument", {:established, "mcp"})}
  end

  def invalid_api_key(conn, _ctx) do
    conn =
      conn
      |> put_req_header("authorization", "Bearer cyfr_sk_" <> unique("nope"))
      |> mcp_call("system", %{"action" => "status"})

    assert json_response(conn, 401)
    {request_id_of(conn), refused("unauthenticated", :none)}
  end

  def origin_rejected(conn, _ctx) do
    conn =
      conn
      |> put_req_header("origin", "http://evil.example")
      |> mcp_call("system", %{"action" => "status"})

    assert json_response(conn, 403)
    {request_id_of(conn), refused("forbidden", :none)}
  end

  def frame_request(conn, _ctx) do
    conn =
      conn
      |> put_req_header("sec-fetch-dest", "iframe")
      |> mcp_call("system", %{"action" => "status"})

    assert json_response(conn, 403)
    {request_id_of(conn), refused("forbidden", :none)}
  end

  def mcp_rate_limited(conn, _ctx) do
    Cyfr.Test.Settings.machine(:mcp_rate_limit_max, 1)
    Cyfr.Test.Settings.machine(:mcp_rate_limit_window_ms, 60_000)
    Prima.Test.RateLimiter.reset!()

    first = mcp_call(conn, "system", %{"action" => "status"})
    assert first.status == 200

    second = conn |> recycle() |> mcp_call("system", %{"action" => "status"})
    assert json_response(second, 429)
    {request_id_of(second), refused("rate_limited", :none)}
  end

  def missing_protocol_header(conn, _ctx) do
    # `mcp_post_as_is/2` rather than `mcp_post/3`: no protocol version anywhere.
    conn =
      mcp_post_as_is(conn, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "system", "arguments" => %{"action" => "status"}}
      })

    assert json_response(conn, 400)["error"]["code"] == -32_020
    {request_id_of(conn), refused("invalid_argument", {:established, "mcp"})}
  end

  # The ingress around the product's endpoint, at the shut gate of an
  # opening that still holds its file, which admits nothing: refused before
  # the endpoint reads anything, and recorded in that opening's file. The
  # opening is one of its own (`Cyfr.Test.Instances.open_b!/1`), closed when
  # the test ends, since a shut gate never opens again; a lost lease would
  # write nothing (`Arca.DecisionLog`).
  def slot_lost(_conn, _ctx) do
    instance = Cyfr.Test.Instances.open_b!()
    _owner = Arca.Test.Sandbox.owner!(instance)
    CyfrWeb.ServedInstance.serve(acquire: fn _route, _served -> {:ok, instance} end)
    :ok = Cyfr.Instances.Gate.shut(instance)
    ingress = CyfrWeb.Ingress.init({:loopback, CyfrWeb.Endpoint, CyfrWeb.Endpoint})
    conn = CyfrWeb.Ingress.call(Plug.Test.conn(:post, "/mcp"), ingress)

    assert conn.status == 503
    {{:in, instance, request_id_of(conn)}, refused("not_owner", :none)}
  end

  # ==========================================================================
  # Drivers: the tincture routes
  # ==========================================================================

  # A data request with no frame credential: the
  # wire's own refusal, whose class the row carries.
  defp tincture_data_no_frame(conn, kind, fields) do
    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "null")
      |> post(Prima.TinctureWire.route(kind), Prima.TinctureWire.request(kind, fields))

    assert conn.status == 401

    assert {:refused, %{class: class, stage: "admission"}} =
             Prima.TinctureWire.decode_answer(kind, Jason.decode!(conn.resp_body))

    {request_id_of(conn), refused(class, :none)}
  end

  def tincture_data_invoke_no_frame(conn, _ctx),
    do:
      tincture_data_no_frame(conn, :invoke, %{ref: "r:local.echo", function: "api#run", args: %{}})

  def tincture_data_action_no_frame(conn, _ctx),
    do: tincture_data_no_frame(conn, :action, %{operation: "system.status", args: %{}})

  # A stream connection's path asked with no upgrade: the route admits
  # nothing, and refuses a request that is no upgrade in the wire's shape.
  defp socket_no_upgrade(conn, path) do
    conn = get(conn, path)
    assert conn.status == 400

    assert {:refused, %{class: class, stage: "admission"}} =
             Prima.TinctureWire.decode_answer(:invoke, Jason.decode!(conn.resp_body))

    {request_id_of(conn), refused(class, :none)}
  end

  def tincture_socket_no_upgrade(conn, _ctx),
    do: socket_no_upgrade(conn, Prima.TinctureWire.socket_path())

  # A canvas open's own stream connection.
  def tincture_canvas_socket_no_upgrade(conn, _ctx) do
    socket_no_upgrade(conn, Prima.TinctureWire.socket_path("frm_seam_" <> unique("canvas")))
  end

  # The data routes' per-address back-stop: a second request in the
  # window is refused before the controller reads it, in the wire's shape.
  def tincture_rate_limited(conn, _ctx) do
    Application.put_env(:cyfr, :tincture_rate_limit_max, 1)
    Prima.Test.RateLimiter.reset!()
    fields = %{ref: "r:local.echo", function: "api#run", args: %{}}

    post_invoke = fn conn ->
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "null")
      |> post(Prima.TinctureWire.route(:invoke), Prima.TinctureWire.request(:invoke, fields))
    end

    _first = post_invoke.(conn)
    second = conn |> recycle() |> post_invoke.()
    assert second.status == 429

    assert {:refused, %{class: "rate_limited", stage: "admission"}} =
             Prima.TinctureWire.decode_answer(:invoke, Jason.decode!(second.resp_body))

    {request_id_of(second), refused("rate_limited", :none)}
  end

  # ==========================================================================
  # Drivers: the webhook route
  # ==========================================================================

  defp hook!(ctx, opts) do
    name = unique("seam-target")
    Sanctum.Test.EntryHelpers.register_test_entry(name, "1.0.0", "r", %{}, ctx)

    {:ok, hook} =
      Sanctum.TestContext.create_webhook(
        ctx,
        Map.merge(
          %{
            name: unique("seam"),
            target_ref: "r:local.#{name}",
            function: "api#run"
          },
          opts
        )
      )

    hook
  end

  defp post_signed(conn, slug, secret, body) do
    sig = "sha256=" <> (:crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower))

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-cyfr-signature", sig)
    |> post("/hooks/" <> slug, body)
  end

  def webhook_archived_athanor(conn, ctx) do
    n = System.unique_integer([:positive])
    # The hook's creator works in their own athanor, which is archived
    # under it.
    {ctx, creator} = Sanctum.TestContext.person!(ctx, %{email: "seam#{n}@example.com"})
    own = Sanctum.Test.People.athanor!(creator)

    %{slug: slug, secret: secret} =
      hook!(%{ctx | athanor_id: own.id}, %{replay_protection: "none"})

    Sanctum.TestContext.archive!(own.id)
    conn = post_signed(conn, slug, secret, ~s({}))
    Sanctum.TestContext.reopen!(own.id)

    assert conn.status == 404
    {request_id_of(conn), refused(api_class(conn), :none)}
  end

  def webhook_unsigned(conn, ctx) do
    %{slug: slug} = hook!(ctx, %{replay_protection: "none"})

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/hooks/" <> slug, ~s({}))

    assert conn.status == 401
    {request_id_of(conn), refused(api_class(conn), :none)}
  end

  def webhook_missing_idempotency_key(conn, ctx) do
    %{slug: slug, secret: secret} = hook!(ctx, %{idempotency_key_header: "idempotency-key"})
    conn = post_signed(conn, slug, secret, ~s({}))
    assert conn.status == 400
    {request_id_of(conn), refused(api_class(conn), :none)}
  end

  def webhook_rate_limited(conn, ctx) do
    Cyfr.Test.Settings.machine(:webhook_per_ip_rate_limit_max, 1)
    Prima.Test.RateLimiter.reset!()
    %{slug: slug, secret: secret} = hook!(ctx, %{replay_protection: "none"})

    first = post_signed(conn, slug, secret, ~s({}))
    second = conn |> recycle() |> post_signed(slug, secret, ~s({}))
    assert second.status == 429

    # The first delivery was admitted, and its run goes on after its answer:
    # the run has ended once its decision carries a completion.
    wait_until(
      fn -> match?([%{completion: done}] when done != nil, decisions(request_id_of(first))) end,
      10_000,
      "the first delivery's run to end"
    )

    {request_id_of(second), refused("rate_limited", :none)}
  end

  # ==========================================================================
  # Drivers: the entries that admit for themselves
  # ==========================================================================

  def device_unlock_ticket_unknown(_conn, _ctx) do
    conn = build_conn() |> post("/auth/device/complete", %{"ticket" => "nope"})

    assert conn.status == 403
    {request_id_of(conn), refused("forbidden", :none)}
  end

  # A protected device's unlock page is metered thirty requests a minute
  # an address.
  def device_unlock_rate_limited(_conn, _ctx) do
    Prima.Test.RateLimiter.reset!()

    spend = fn -> get(build_conn(), "/auth/device/complete") end

    for _ <- 1..30, do: assert(spend.().status == 200)

    conn = spend.()
    assert conn.status == 429
    {request_id_of(conn), refused("rate_limited", :none)}
  end

  def oauth_callback_unknown_state(_conn, _ctx) do
    conn = get(build_conn(), "/auth/oauth/callback", %{"code" => "c", "state" => "no-such-state"})
    assert conn.status == 400
    assert conn.resp_body =~ "invalid or expired state parameter"
    {request_id_of(conn), refused("not_found", :none)}
  end

  # The browser's sign-in: each refused with no person or athanor recorded.
  defp sign_in_refused(conn, status, class) do
    assert conn.status == status
    {request_id_of(conn), refused(class, :none)}
  end

  def sign_in_passkey_ticket_unknown(_conn, _ctx),
    do: build_conn() |> get("/auth/passkey/complete/nope") |> sign_in_refused(302, "not_found")

  # ==========================================================================
  # Drivers: the execution-events stream
  # ==========================================================================

  def execution_events_unknown(conn, _ctx) do
    conn = get(conn, "/api/executions/exec_nope/events")
    assert conn.status == 404
    {request_id_of(conn), refused(api_class(conn), {:established, "api"})}
  end

  # ==========================================================================
  # Drivers: the scheduler and the HostAPI
  # ==========================================================================

  def schedule_fire_refused(_conn, ctx) do
    # The schedule's creator: a person this server knows, so the fire
    # stands and the run's own admission is what refuses.
    {ctx, _person} = Sanctum.TestContext.person!(ctx)
    Application.put_env(:cyfr, :cron_scheduler_enabled, true)
    reference = "r:local.#{unique("seam-missing")}:1.0.0"

    {:ok, _schedule} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        set_by: "person",
        athanor_id: ctx.athanor_id,
        name: unique("seam-schedule"),
        # Its next turn is far off: at the top of an hour the clock would fire it again.
        cron_expression: "0 0 1 1 *",
        reference: reference,
        input: ~s({"function":"api#run","args":{}}),
        resolved_reference: reference,
        next_run_at: DateTime.add(DateTime.utc_now(), -5, :second),
        cap: 1_000
      })

    start_supervised!(Opus.Schedules.Scheduler)

    # The sandbox holds this run's rows alone, so the fire's decision is
    # the one "schedule" decision there is.
    where = {:tool, "schedule"}
    wait_until(fn -> match?([%{completion: "failed"}], decisions(where)) end)

    # The fire's own admission is the claimed occurrence; the run's
    # admission refusal is its failed completion.
    {where, %{admission: "admitted", completion: "failed", caller: {:established, "schedule"}}}
  end

  def host_api_lost_attempt(_conn, ctx) do
    tool = unique("seam-tool")

    caller = %{
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      execution_id: Prima.UUID7.execution_id(),
      attempt: "att_" <> unique("seam"),
      fence: 1,
      generation: 1,
      service: "wrk_locus",
      boot: "boot_seam",
      runner: "runner_seam",
      member: "member_seam",
      ts: System.system_time(:second)
    }

    assert {:error, reason} =
             Opus.Host.Children.call(
               caller,
               {:tool_call, %{name: tool, args: %{}, guest_fn: :call}}
             )

    assert reason in [:lost, :unavailable]

    class = Atom.to_string(Sanctum.Refusals.classify(reason).class)
    {{:tool, tool}, refused(class, :none)}
  end

  # ==========================================================================
  # Drivers: the device channel
  # ==========================================================================

  # A glass connects under a certificate naming a client this home does
  # not hold, so no challenge can be bound to its key: the refusal is the
  # decision under the call id the channel assigned the connect. The
  # transport still delivers what arrives before the peer's close: more
  # frames record nothing, so the connection, counted by its request id,
  # holds that one decision.
  # A subscription under a credential this CYFR did not sign: refused by
  # its connection before anything of it is read, under no caller.
  def frame_socket_no_credential(_conn, _ctx) do
    request_id = Prima.UUID7.request_id()
    socket = Cyfr.Test.FrameSocket.connect(:shared, request_id)
    Cyfr.Test.FrameSocket.subscribe(socket, 1, "frm.v1.unsigned", "connections.changes")

    assert_receive {:socket, ^socket,
                    %{"sub" => 1, "type" => "ended", "error" => %{"class" => "unauthenticated"}}},
                   10_000

    {{:request, request_id}, refused("unauthenticated", :none)}
  end

  def device_channel_unproven(_conn, ctx) do
    {device_key, _device_private} = :crypto.generate_key(:eddsa, :ed25519)
    {_public, installation} = Sanctum.Cipher.installation_key(ctx.instance)
    {:ok, home} = Sanctum.SignIn.audience(ctx.instance, :loopback)
    now = System.system_time(:millisecond)
    client_id = Prima.UUID7.generate_id("pcl")

    {:ok, cert} =
      Prima.DeviceCert.new(
        kid: Prima.Identity.Key.kid(device_key),
        client_id: client_id,
        identifier: "per_" <> String.duplicate("a", 64),
        head: "sha256:" <> String.duplicate("b", 64),
        athanor: Prima.UUID7.generate_id("ath"),
        audience: home,
        not_before: now,
        expires_at: now + 3_600_000
      )

    connect =
      {:connect, %{client_id: client_id, certificate: Prima.DeviceCert.sign(cert, installation)}}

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

    assert {:stop, :normal, {4401, "unauthenticated"}, closed} =
             DeviceChannel.handle_in({device_frame(connect), [opcode: :text]}, state)

    after_close = [
      fn -> DeviceChannel.handle_in({device_frame(connect), [opcode: :text]}, closed) end,
      fn -> DeviceChannel.handle_in({"{}", [opcode: :text]}, closed) end
    ]

    # Whatever arrives after the close stops the connection and records
    # nothing.
    for delivered <- after_close,
        do: assert(delivered.() == {:stop, {:shutdown, :closed}, closed})

    where = {:request, closed.ctx.request_id}
    assert [%{call_id: call_id}] = decisions(where)
    assert call_id == closed.call_id

    {where, refused("unauthenticated", :none)}
  end

  defp device_frame(message), do: message |> Prima.Device.encode() |> Jason.encode!()

  # ==========================================================================
  # A path outside the roster
  # ==========================================================================

  describe "a revalidated session context" do
    test "keeps the door it was established through, and its call is stored with it" do
      token = Sanctum.TestContext.session_token!()
      instance = Arca.Test.SuiteBoot.instance()

      assert {:ok, %{via: :screen} = held} =
               Sanctum.Caller.establish(instance, token, entry: :loopback, via: :screen)

      assert {:ok, %{via: :screen} = fresh} = Sanctum.Caller.revalidate_session(held)

      request_id = Prima.UUID7.request_id()

      assert {:ok, _whoami} =
               Sanctum.Gate.call_external("session", %{fresh | request_id: request_id}, %{
                 "action" => "whoami"
               })

      assert [decision] = decisions({:request, request_id})
      assert decision.admission == "admitted"
      assert [row] = mcp_rows({:request, request_id})
      assert row.id == decision.call_id
      assert row.via == "screen"
    end
  end
end
