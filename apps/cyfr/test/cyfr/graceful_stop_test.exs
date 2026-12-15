# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.GracefulStopTest do
  @moduledoc """
  A graceful stop refuses before it drains: `Cyfr.Application.prep_stop/1`
  turns each open CYFR's gate closing and closes the endpoint's listening
  ports, its loopback listener's and, with a browser address, its
  proxy listener's, before the supervision tree stops. A new connection, a tab the
  LiveView drainer tells to reconnect included, is refused by the server
  that is stopping, and so is a LiveView connect on
  a connection already open, while a request already open finishes within
  the drain. The suspension fails safe: a server that cannot be suspended
  is logged and one that does not answer holds the stop no longer than its
  deadline. The usage poller and the programs box, stopped after the
  gates have closed, give back their claims all the same.

  Driven against socket servers this test starts on port 0, and against
  the running endpoint's `/live` socket through `Phoenix.ConnTest`; the
  running application, whose endpoint serves no listener here, is never
  stopped. Every gate a test turns closing, the suite's CYFR's among
  them, admits again after it.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Plug.Conn, only: [put_req_header: 3]

  alias Cyfr.Application, as: App
  alias Cyfr.Instances.Gate

  @endpoint CyfrWeb.Endpoint

  # Each request and connect reaches one live CYFR
  # (`CyfrWeb.ServedInstance`). A stop turns the gate of each live CYFR
  # closing, the suite's among them, which only a new activation leaves
  # behind, so each test opens again every gate it may have closed.
  setup do
    instance = CyfrWeb.ServedInstance.serve()
    live = Cyfr.Instances.open_instances()
    # A gate the stop turned closing never opens again (`Gate.stop/1`): the
    # suite's CYFR is then opened anew, as a restarted server opens it.
    on_exit(fn ->
      if Enum.any?(live, &(Gate.reopen(&1) == {:error, :closing})),
        do: Cyfr.Test.Instances.reopen_suite!()
    end)

    {:ok, instance: instance}
  end

  defmodule HoldPlug do
    @moduledoc false
    # Holds each request open: it tells the test which process holds it,
    # then answers once the test releases it.
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(test), do: test

    @impl true
    def call(conn, test) do
      send(test, {:held, self()})

      receive do
        :release -> send_resp(conn, 200, "finished")
      after
        10_000 -> send_resp(conn, 504, "never released")
      end
    end
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :cyfr

    socket "/live", CyfrWeb.LiveSocket, websocket: true

    plug :answer

    def answer(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  @loopback {127, 0, 0, 1}

  defp connect(port), do: :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000)

  defp port(server) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  # Everything the server writes to `socket` until it closes the
  # connection, which it does once the answer is written.
  defp read_until_closed(socket, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> read_until_closed(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  # The connection process `handler` has been told to stop: the drain has
  # begun, and it waits for the request the process holds.
  defp draining?(handler) do
    {:messages, messages} = Process.info(handler, :messages)
    Enum.any?(messages, &match?({:EXIT, _supervisor, :shutdown}, &1))
  end

  # One HTTP/1.1 response read off `socket`, which stays open: its status
  # line and the body its content-length names.
  defp recv_response(socket, acc \\ "") do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/\r\ncontent-length: *(\d+)/i, head),
         length = String.to_integer(length),
         true <- byte_size(body) >= length do
      {head |> String.split("\r\n") |> hd(), binary_part(body, 0, length)}
    else
      _ ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        recv_response(socket, acc <> data)
    end
  end

  # A page's request, which leaves its keep-alive connection open, and the
  # LiveView client's one way in, a WebSocket upgrade. `vsn` is the
  # protocol the client speaks.
  @page "GET / HTTP/1.1\r\nhost: localhost\r\n\r\n"
  @websocket "GET /live/websocket?vsn=2.0.0 HTTP/1.1\r\nhost: localhost\r\n" <>
               "connection: upgrade\r\nupgrade: websocket\r\n" <>
               "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\n\r\n"

  defp websocket_upgrade do
    # `Plug.Conn` keeps the host out of the headers; the upgrade's
    # validation reads it from them, as a real request carries it. The
    # endpoint is called without its listener, so the request carries the
    # loopback listener's tag as that listener sets it (`CyfrWeb.Ingress`),
    # which the connect's route is read from.
    conn = build_conn()

    %{conn | req_headers: [{"host", "localhost"} | conn.req_headers]}
    |> put_req_header("x-cyfr-ingress", "loopback")
    |> put_req_header("connection", "upgrade")
    |> put_req_header("upgrade", "websocket")
    |> put_req_header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
    |> put_req_header("sec-websocket-version", "13")
    |> get("/live/websocket?vsn=2.0.0")
  end

  defp await(condition, deadline_ms \\ 5_000) do
    cond do
      condition.() ->
        :ok

      deadline_ms <= 0 ->
        flunk("the condition did not hold in time")

      true ->
        # sleep-ok: poll interval of await's bounded wait (5 s)
        Process.sleep(10)
        await(condition, deadline_ms - 10)
    end
  end

  describe "a suspended server" do
    setup context do
      server =
        start_supervised!(
          Supervisor.child_spec(
            {Bandit,
             plug: {HoldPlug, self()},
             scheme: :http,
             ip: Map.get(context, :listen_ip, @loopback),
             port: 0,
             startup_log: false,
             thousand_island_options: [shutdown_timeout: 5_000]},
            restart: :temporary
          )
        )

      %{server: server, port: port(server)}
    end

    test "refuses a new connection at once, and a request already open finishes in the drain",
         %{server: server, port: port} do
      {:ok, open} = connect(port)
      :ok = :gen_tcp.send(open, "GET / HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n")
      assert_receive {:held, handler}, 5_000

      assert App.suspend_server(server) == :ok

      # A tab told to reconnect opens a new connection, as any client does:
      # the server that is stopping refuses it, so it reaches the restarted
      # server.
      assert {:error, :econnrefused} = connect(port)

      stopping = Task.async(fn -> ThousandIsland.stop(server, 15_000) end)
      await(fn -> draining?(handler) end)

      # Still refused while the stop drains.
      assert {:error, :econnrefused} = connect(port)

      send(handler, :release)
      response = read_until_closed(open)
      assert response =~ "HTTP/1.1 200"
      assert response =~ "finished"
      assert Task.await(stopping, 15_000) == :ok
    end

    test "a server already suspended stays suspended", %{server: server, port: port} do
      assert App.suspend_server(server) == :ok
      assert App.suspend_server(server) == :ok
      assert {:error, :econnrefused} = connect(port)
    end

    # A socket that still listens takes the probe's connection and drops it
    # as it closes, a close and then a reset, which a connect read after
    # both answers as :epipe: the suspension probes again until refused.
    test "a probe a closing listen socket took and dropped is probed again", %{server: server} do
      assert App.suspend_server(server) == :ok
      parent = self()

      dropper =
        Task.async(fn ->
          {:ok, listening} = :gen_tcp.listen(0, [:binary, active: false, ip: @loopback])
          {:ok, port} = :inet.port(listening)
          send(parent, {:dropping, port})

          for _ <- 1..3 do
            {:ok, socket} = :gen_tcp.accept(listening, 5_000)
            :ok = :gen_tcp.shutdown(socket, :write)
            :ok = :inet.setopts(socket, linger: {true, 0})
            :ok = :gen_tcp.close(socket)
          end

          :gen_tcp.close(listening)
        end)

      assert_receive {:dropping, port}, 5_000

      {_, retained, _, _} =
        List.keyfind(Supervisor.which_children(server), {App, :listener_address}, 0)

      :ok = Agent.update(retained, fn _ -> {:ok, {@loopback, port}} end)

      assert App.suspend_server(server) == :ok
      assert Task.await(dropper) == :ok
    end

    @tag timeout: 30_000
    test "a failed closure confirmation is retried after the listener exits",
         %{server: server, port: port} do
      {:ok, open} = connect(port)
      :ok = :gen_tcp.send(open, "GET / HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n")
      assert_receive {:held, handler}, 5_000

      listener = ThousandIsland.Server.listener_pid(server)
      {listening, _span} = ThousandIsland.Listener.acceptor_info(listener, 1)
      on_exit(fn -> :gen_tcp.close(listening) end)
      owner = self()

      # Keep the original socket alive past the listener's exit, as a
      # delayed kernel close would. Each suspension runs in a fresh caller.
      :sys.replace_state(listener, fn state ->
        :ok = :gen_tcp.controlling_process(listening, owner)
        state
      end)

      acceptor = {:kept_listener, make_ref()}
      acceptor_pid = start_supervised!({Task, fn -> accept_probes(listening) end}, id: acceptor)
      monitor = Process.monitor(acceptor_pid)

      suspend = fn ->
        Task.async(fn -> App.suspend_server(server) end) |> Task.await(10_000)
      end

      try do
        log = capture_log(fn -> assert suspend.() == :error end)
        assert log =~ "listener_close_timeout"
        assert ThousandIsland.listener_info(server) == :error

        # Losing the listener does not end a request already open.
        send(handler, :release)
        assert read_until_closed(open) =~ "finished"

        {:ok, still_open} = connect(port)
        :ok = :gen_tcp.close(still_open)

        log = capture_log(fn -> assert suspend.() == :error end)
        assert log =~ "listener_close_timeout"

        :ok = :gen_tcp.close(listening)
        assert_receive {:DOWN, ^monitor, :process, ^acceptor_pid, :normal}, 5_000

        assert suspend.() == :ok
        assert {:error, :econnrefused} = connect(port)
      after
        :gen_tcp.close(open)
        :gen_tcp.close(listening)
        stop_supervised(acceptor)
      end
    end

    test "an absent listener without a retained address cannot confirm refusal", %{server: server} do
      assert ThousandIsland.suspend(server) == :ok

      log = capture_log(fn -> assert App.suspend_server(server) == :error end)
      assert log =~ "listener_address_unavailable"
    end

    @tag listen_ip: {0, 0, 0, 0}
    test "a wildcard listener is checked through loopback", %{server: server, port: port} do
      assert App.suspend_server(server) == :ok
      assert {:error, :econnrefused} = connect(port)
    end

    test "a server that is gone is logged and answered :error, never raised", %{server: server} do
      :ok = ThousandIsland.stop(server)

      log = capture_log(fn -> assert App.suspend_server(server) == :error end)
      assert log =~ "could not stop accepting"
    end
  end

  # Keep accepting until the listening socket closes. A probe's connection
  # stays open until its caller closes it, so a successful connect is not
  # raced by this helper resetting the connection.
  defp accept_probes(listening) do
    case :gen_tcp.accept(listening) do
      {:ok, socket} ->
        :gen_tcp.recv(socket, 0, 1_000)
        :gen_tcp.close(socket)
        accept_probes(listening)

      {:error, :closed} ->
        :ok
    end
  end

  @tag timeout: 30_000
  test "repeated suspensions refuse immediately with every listen socket under load" do
    server =
      start_supervised!(
        {Bandit,
         plug: {HoldPlug, self()},
         scheme: :http,
         ip: @loopback,
         port: 0,
         startup_log: false,
         thousand_island_options: [
           num_acceptors: 16,
           num_listen_sockets: 16,
           transport_options: [reuseport: true]
         ]}
      )

    # More listening ports and busy schedulers expose a process exit
    # overtaking the ports' exit signals. Each resume binds fresh port 0.
    loaders =
      for id <- 1..System.schedulers_online() do
        child_id = {:scheduler_load, id}
        start_supervised!({Task, &scheduler_load/0}, id: child_id)
        child_id
      end

    try do
      for iteration <- 1..200 do
        port = port(server)
        assert App.suspend_server(server) == :ok

        case connect(port) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
            flunk("suspension #{iteration} left a listening socket open")

          result ->
            assert result == {:error, :econnrefused},
                   "suspension #{iteration}: #{inspect(result)}"
        end

        assert ThousandIsland.resume(server) == :ok
      end
    after
      for child_id <- loaders, do: stop_supervised(child_id)
    end
  end

  defp scheduler_load do
    :crypto.hash(:sha256, <<0::8192>>)
    scheduler_load()
  end

  describe "an endpoint's servers" do
    setup do
      Application.put_env(:cyfr, Endpoint,
        adapter: Bandit.PhoenixAdapter,
        http: [ip: @loopback, port: 0, startup_log: false],
        secret_key_base: String.duplicate("graceful-stop-", 5),
        pubsub_server: Cyfr.PubSub,
        server: true
      )

      on_exit(fn -> Application.delete_env(:cyfr, Endpoint) end)
    end

    test "are found by the lookup, and suspending the endpoint refuses a new connection" do
      start_supervised!(Endpoint)

      assert [server] = App.endpoint_servers(Endpoint)
      port = port(server)

      {:ok, probe} = connect(port)
      :ok = :gen_tcp.close(probe)

      assert App.suspend_endpoint(Endpoint) == :ok
      assert {:error, :econnrefused} = connect(port)
    end

    test "refuse a LiveView connect over a connection already open once its CYFR's gate closes",
         %{instance: instance} do
      start_supervised!(Endpoint)
      [server] = App.endpoint_servers(Endpoint)
      port = port(server)

      # A keep-alive connection, open before the stop, that the LiveView
      # client could upgrade over.
      {:ok, open} = connect(port)
      :ok = :gen_tcp.send(open, @page)
      assert {"HTTP/1.1 200 OK", "ok"} = recv_response(open)

      # The stop's first two steps, in `prep_stop/1`'s order.
      assert Gate.stop([instance]) == :ok
      assert App.suspend_endpoint(Endpoint) == :ok
      assert {:error, :econnrefused} = connect(port)

      :ok = :gen_tcp.send(open, @websocket)
      assert {"HTTP/1.1 403 Forbidden", ""} = recv_response(open)
    end
  end

  # With a browser address the endpoint serves two listeners
  # (`CyfrWeb.Ingress`): the stop closes both, and a LiveView connect is
  # refused over a connection already open to either.
  describe "an endpoint's two listeners" do
    setup do
      Application.put_env(:cyfr, Endpoint,
        adapter: CyfrWeb.Ingress,
        http: [ip: @loopback, port: 0, startup_log: false],
        proxy: [ip: @loopback, port: 0],
        secret_key_base: String.duplicate("graceful-stop-", 5),
        pubsub_server: Cyfr.PubSub,
        server: true
      )

      on_exit(fn -> Application.delete_env(:cyfr, Endpoint) end)
    end

    test "are both found, and suspending the endpoint refuses a new connection on each" do
      start_supervised!(Endpoint)

      assert [_, _] = servers = App.endpoint_servers(Endpoint)
      ports = Enum.map(servers, &port/1)
      assert Enum.uniq(ports) == ports

      for port <- ports do
        {:ok, probe} = connect(port)
        :ok = :gen_tcp.close(probe)
      end

      assert App.suspend_endpoint(Endpoint) == :ok

      for port <- ports, do: assert({:error, :econnrefused} = connect(port))
    end

    test "refuse a LiveView connect over a connection already open to either once its CYFR's gate closes",
         %{instance: instance} do
      start_supervised!(Endpoint)
      ports = Enum.map(App.endpoint_servers(Endpoint), &port/1)

      open =
        for port <- ports do
          {:ok, socket} = connect(port)
          :ok = :gen_tcp.send(socket, @page)
          assert {"HTTP/1.1 200 OK", "ok"} = recv_response(socket)
          socket
        end

      assert {:ok, _tickets} = Gate.begin_close(instance)
      assert App.suspend_endpoint(Endpoint) == :ok

      # Behind the ingress the upgrade's request meets the closing gate
      # before the endpoint, as every request to the CYFR does.
      for socket <- open do
        :ok = :gen_tcp.send(socket, @websocket)

        assert {"HTTP/1.1 503 Service Unavailable",
                "This CYFR is resting. Try again in a moment."} = recv_response(socket)
      end
    end
  end

  describe "the LiveView socket" do
    test "admits a connect while its CYFR's gate is open", %{instance: instance} do
      assert Gate.state(instance) == :open

      conn = websocket_upgrade()
      assert conn.state == :upgraded
      assert_received {_ref, :upgrade, {:websocket, {CyfrWeb.LiveSocket, _state, _opts}}}
    end

    test "is served again by a later opening of the CYFR, under another activation",
         %{instance: instance} do
      assert {:ok, _tickets} = Gate.begin_close(instance)
      assert Gate.state(instance) == :closing

      # A later opening's gate is its own, and admits.
      later = %{instance | activation: Prima.Instance.new_activation()}
      :ok = stop_supervised({Gate, instance.id})

      start_supervised!(
        Supervisor.child_spec({Gate, {later, held?: fn -> true end}}, id: {Gate, :later})
      )

      assert Gate.state(later) == :open
      assert {:ok, _ticket} = Gate.admit(later)
    end

    test "refuses a connect once its CYFR's gate closes", %{instance: instance} do
      assert {:ok, _tickets} = Gate.begin_close(instance)
      assert Gate.state(instance) == :closing

      conn = websocket_upgrade()
      assert conn.state == :sent
      assert conn.status == 403
      refute_received {_ref, :upgrade, _}
    end
  end

  describe "the running application's endpoint" do
    test "serves no listener under test, so the lookup answers nothing and prep_stop leaves it be",
         %{instance: instance} do
      assert App.endpoint_servers(CyfrWeb.Endpoint) == []
      live = Cyfr.Instances.open_instances()
      assert instance in live and Arca.Test.SuiteBoot.instance() in live
      assert Enum.all?(live, &(Gate.state(&1) == :open))

      endpoint = Process.whereis(CyfrWeb.Endpoint)
      tree = Process.whereis(Cyfr.Supervisor)

      assert App.prep_stop(:state) == :state

      # Each open CYFR's gate turns closing whether or not there is a
      # listener to close.
      assert Enum.all?(live, &(Gate.state(&1) == :closing))
      assert is_pid(endpoint) and Process.alive?(endpoint)
      assert is_pid(tree) and Process.alive?(tree)
      assert Process.whereis(CyfrWeb.Endpoint) == endpoint
    end

    # The endpoint serves no listener here, so the case above passes
    # whether or not `prep_stop/1` suspends it. The suspension is what
    # closes a release's listening ports ("are found by the lookup, and
    # suspending the endpoint refuses a new connection"), and it follows
    # the gates' closing, so a tab told to reconnect meets a closed port.
    test "prep_stop turns each open CYFR's gate closing, then suspends the application's endpoint, once",
         %{instance: instance} do
      close = {Gate, :stop, 1}
      suspend = {App, :suspend_endpoint, 1}
      live = Cyfr.Instances.open_instances()
      assert instance in live and Arca.Test.SuiteBoot.instance() in live

      calls = traced([close, suspend], fn -> assert App.prep_stop(:state) == :state end)

      assert calls ==
               [{Gate, :stop, [live]}, {App, :suspend_endpoint, [CyfrWeb.Endpoint]}]
    end
  end

  # The calls this process made to `mfas` while `fun` ran, in order. A
  # process's call trace is not delivered to itself, so a collector takes
  # it, and every trace message is delivered before the collector is asked
  # for what it holds. `prep_stop/1` calls `suspend_endpoint/1` locally,
  # so the patterns are local ones.
  defp traced(mfas, fun) do
    test = self()
    collector = spawn_link(fn -> collect(test, []) end)

    on_exit(fn -> for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:local]) end)

    # A pattern applies only to a loaded module, so each is loaded first,
    # and one that matched nothing fails here rather than tracing nothing.
    for {module, _function, _arity} = mfa <- mfas do
      Code.ensure_loaded!(module)
      assert :erlang.trace_pattern(mfa, true, [:local]) == 1
    end

    1 = :erlang.trace(test, true, [:call, {:tracer, collector}])

    try do
      fun.()
    after
      :erlang.trace(test, false, [:call])
    end

    delivered = :erlang.trace_delivered(test)
    assert_receive {:trace_delivered, ^test, ^delivered}, 5_000
    send(collector, {:done, delivered})
    assert_receive {:collected, ^delivered, calls}, 5_000
    calls
  end

  defp collect(test, calls) do
    receive do
      {:trace, ^test, :call, call} -> collect(test, [call | calls])
      {:done, ref} -> send(test, {:collected, ref, Enum.reverse(calls)})
    end
  end

  describe "the suspension fails safe" do
    test "an endpoint that is not running has nothing to suspend" do
      name = __MODULE__.NotRunning

      assert App.endpoint_servers(name) == []
      assert App.suspend_endpoint(name) == :ok
    end

    test "a server the endpoint serves that cannot be suspended is logged and answered :error" do
      name = __MODULE__.Unsuspendable

      # The shape the Phoenix adapter builds, `{endpoint, scheme}`, a
      # socket server by its module, over a supervisor that runs no
      # acceptors.
      server = %{
        id: {name, :http},
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor,
        modules: [ThousandIsland]
      }

      start_supervised!(%{
        id: name,
        start: {Supervisor, :start_link, [[server], [strategy: :one_for_one, name: name]]},
        type: :supervisor
      })

      log = capture_log(fn -> assert App.suspend_endpoint(name) == :error end)
      assert log =~ "could not stop accepting"
    end

    test "an endpoint that does not answer holds the stop no longer than the deadline" do
      name = __MODULE__.Silent

      silent =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      Process.register(silent, name)
      on_exit(fn -> send(silent, :stop) end)

      log =
        capture_log(fn ->
          {micros, answer} = :timer.tc(fn -> App.suspend_endpoint(name, 100) end)
          assert answer == :error
          assert micros < 2_000_000
        end)

      assert log =~ "did not stop accepting within 100 ms"

      # The lookup reached the endpoint and was cut off there, and the
      # abandoned suspension left nothing in the caller's mailbox.
      assert {:messages, [{:"$gen_call", _from, :which_children}]} =
               Process.info(silent, :messages)

      refute_received {:DOWN, _ref, :process, _pid, _reason}
    end
  end

  # The real application tree is never stopped here, so the case stops
  # the two processes as the tree's stop stops them, after the stop's
  # first step (`Gate.stop/1`): a program's holder releases its owner
  # first, or is stopped with it, then the usage poller stops, then the programs box, each with
  # the supervisor's `:shutdown`, the CYFR's opening still running.
  describe "the server's stop gives back the usage poller's and the programs box's claims" do
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Arca.Cache.init()
      root = :crypto.strong_rand_bytes(32)
      fake = Cyfr.Test.ScriptedBackends.start(self(), root)

      opts =
        Keyword.merge(Cyfr.Test.ScriptedBackends.controller_defaults(),
          url: fake.url,
          root: root,
          tick_ms: 3_600_000
        )

      box = start_supervised!({Opus.Programs.Box, opts})
      assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000
      %{box: box}
    end

    # A program's work is stopped with the server, so its owner may still
    # run on the service when the box stops.
    for {left, released?} <- [{"an owner released", true}, {"an owner still held", false}] do
      test "so neither waits out its lease: #{left}", %{box: box} do
        # The suite's CYFR, whose gate the module's setup opens anew after.
        ctx = Sanctum.TestContext.local()
        instance = ctx.instance

        {:ok, row} =
          Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
            cap: 0,
            name: "stopped",
            talk: "mcp",
            command: "npx -y @modelcontextprotocol/server-github"
          })

        owner = %{
          instance: instance,
          athanor_id: ctx.athanor_id,
          server_id: row.id,
          epoch: row.epoch
        }

        assert {:ok, _grant} = Opus.Programs.hold(owner)
        poller = start_supervised!({Opus.Memory, endpoints: []})
        # Its first poll, sent at its start, has run once its state reads.
        _state = :sys.get_state(poller)

        claims = [
          {"memory", Arca.JobClaims.instance_key()},
          {"program", ctx.athanor_id <> ":" <> row.id}
        ]

        assert Enum.map(claims, &claim_live?(instance, &1)) == [true, true]

        assert Gate.stop([instance]) == :ok
        if unquote(released?), do: assert(Opus.Programs.release(owner) == :ok)
        assert Process.alive?(box)
        :ok = stop_supervised(Opus.Memory)
        :ok = stop_supervised({Opus.Programs.Box, Opus.Programs.local()})

        assert Gate.state(instance) == :closing
        assert Enum.map(claims, &claim_live?(instance, &1)) == [false, false]
      end
    end
  end

  # Whether the claim's lease stands now, read from its row.
  defp claim_live?(instance, {kind, key}) do
    {:ok, claim} = Arca.JobClaims.read(instance, kind, key)
    DateTime.compare(claim.lease_until, DateTime.utc_now()) == :gt
  end
end
