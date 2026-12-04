# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.IngressInstanceTest do
  @moduledoc """
  The CYFR a request reaches (`CyfrWeb.Ingress`): before the endpoint
  reads anything of a request, a cookie among it, the listener's route is
  resolved through the port (`Cyfr.Instances.Resolver.acquire/1`) and the
  request takes a ticket of that opening's gate (`Cyfr.Instances.Gate`).

  Both listeners run here on ports of the system's choosing, under an
  endpoint of this test that tells the test each request it was handed,
  behind a resolver of this test (`CyfrWeb.ServedInstance`) that reports
  each route it was asked and answers as the case says. Which hosts the
  ordinary release's resolver answers is `Cyfr.Instances.Configured`'s;
  this test holds what the ingress makes of the answer.
  """

  # The resolver, the registry and the endpoint's configuration are global.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.{Gate, Route}
  alias Cyfr.Instances.Registry, as: Openings
  alias CyfrWeb.ServedInstance

  @observer __MODULE__.Observer

  # A machine ready to serve that holds no CYFR it would open by a route of
  # these tests.
  defmodule ReadyMachine do
    @moduledoc false
    @behaviour Cyfr.Instances.Resolver

    @impl true
    def boot, do: []

    @impl true
    def held, do: []

    @impl true
    def ready?, do: true

    @impl true
    def acquire(%Cyfr.Instances.Route{}), do: {:error, :unknown}
  end

  @browser "cyfr.example.com"

  defmodule Socket do
    @moduledoc false
    use Phoenix.Socket

    @impl true
    def connect(_params, socket, _connect_info), do: {:ok, socket}

    @impl true
    def id(_socket), do: nil
  end

  defmodule AdmittingSocket do
    @moduledoc false
    # A socket whose connect is admitted as the product's are.
    use Phoenix.Socket

    @impl true
    def connect(_params, socket, connect_info) do
      case CyfrWeb.Ingress.admit_connect(connect_info) do
        {:ok, _instance} -> {:ok, socket}
        {:error, _refusal} -> :error
      end
    end

    @impl true
    def id(_socket), do: nil
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :cyfr

    socket "/live", CyfrWeb.IngressInstanceTest.Socket, websocket: true, longpoll: false

    socket "/admitted", CyfrWeb.IngressInstanceTest.AdmittingSocket,
      websocket: [connect_info: [:x_headers, :uri]],
      longpoll: false

    plug :answer

    # Tells the test the request reached the endpoint, the first thing
    # that could read its cookie; `/hold` waits for the test's word.
    def answer(conn, _opts) do
      send(CyfrWeb.IngressInstanceTest.Observer, {:reached, self(), conn.request_path})

      if conn.request_path == "/hold" do
        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end
      end

      Plug.Conn.send_resp(conn, 200, "served")
    end
  end

  @loopback {127, 0, 0, 1}

  setup do
    Process.register(self(), @observer)
    Prima.Test.Env.put_app_env(:sanctum, :proxy_trust, {:cidrs, ["127.0.0.1"]})

    Prima.Test.Env.put_app_env(:cyfr, Endpoint,
      adapter: CyfrWeb.Ingress,
      http: [ip: @loopback, port: 0, startup_log: false],
      proxy: [ip: @loopback, port: 0],
      secret_key_base: String.duplicate("ingress-instance-", 4),
      pubsub_server: Cyfr.PubSub,
      check_origin: false,
      server: true
    )

    :ok
  end

  # Serve one instance whose resolver reports every route it is asked and
  # answers `answer.(route, instance)`, then start the endpoint.
  defp serve(answer) do
    test = self()

    instance =
      ServedInstance.serve(
        acquire: fn route, instance ->
          send(test, {:asked, route})
          answer.(route, instance)
        end
      )

    start_supervised!(Endpoint)
    {instance, ports(Endpoint)}
  end

  # The browser address's host alone is served on the proxy listener, and
  # every host on the loopback listener: the ordinary release's answer.
  defp ordinary(%Route{entry: :loopback}, instance), do: {:ok, instance}
  defp ordinary(%Route{entry: :proxy, host: @browser}, instance), do: {:ok, instance}
  defp ordinary(%Route{}, _instance), do: {:error, :unknown}

  defp ports(endpoint) do
    children = Supervisor.which_children(endpoint)
    {_, loopback, _, _} = List.keyfind(children, {endpoint, :http}, 0)
    {_, proxy, _, _} = List.keyfind(children, CyfrWeb.Ingress.Proxy, 0)
    [{_, server, _, _}] = Supervisor.which_children(proxy)
    %{loopback: port(loopback), proxy: port(server)}
  end

  defp port(server) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    socket
  end

  defp send_request(socket, path, headers) do
    head = Enum.map_join(headers, "", fn {name, value} -> "#{name}: #{value}\r\n" end)
    :ok = :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\n#{head}\r\n")
  end

  # The status line, the headers (names in lower case) and the body of
  # one answer on a connection that closes after it.
  defp answer(port, path, headers) do
    head =
      Enum.map_join([{"connection", "close"} | headers], "", fn {name, value} ->
        "#{name}: #{value}\r\n"
      end)

    raw_answer(port, "GET #{path} HTTP/1.1\r\n#{head}\r\n")
  end

  # The answer to `request`, sent as it is written: a request line and
  # headers a client chose, an absolute-form target among them.
  defp raw_answer(port, request) do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, request)
    [head, body] = socket |> read_to_close("") |> String.split("\r\n\r\n", parts: 2)
    [status | lines] = String.split(head, "\r\n")

    {status,
     for line <- lines do
       [name, value] = String.split(line, ":", parts: 2)
       {String.downcase(name), String.trim(value)}
     end, body}
  end

  # `raw_answer/2` with its status line's version dropped: Bandit answers
  # an HTTP/1.0 request in HTTP/1.0.
  defp request_answer(port, request) do
    {"HTTP/1." <> <<_minor, " ", status::binary>>, headers, body} = raw_answer(port, request)
    {status, headers, body}
  end

  defp read_to_close(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read_to_close(socket, acc <> bytes)
      {:error, :closed} -> acc
    end
  end

  # One whole answer on a keep-alive connection, read by its length.
  defp keep_alive_answer(socket, acc \\ "") do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, body] ->
        [_, length] = Regex.run(~r/content-length: (\d+)/i, head)

        if byte_size(body) >= String.to_integer(length),
          do: head |> String.split("\r\n") |> hd(),
          else: keep_alive_answer(socket, acc <> recv!(socket))

      [_partial] ->
        keep_alive_answer(socket, acc <> recv!(socket))
    end
  end

  defp recv!(socket) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, 5_000)
    bytes
  end

  # Until the gate of `instance` has `count` tickets out: a returned
  # ticket is a message to the gate, which may follow the answer.
  defp await_tickets(instance, count, deadline_ms \\ 5_000) do
    cond do
      Gate.tickets(instance) == count ->
        :ok

      deadline_ms <= 0 ->
        flunk("the gate has #{Gate.tickets(instance)} tickets out, not #{count}")

      true ->
        # sleep-ok: poll interval of await_tickets' bounded wait (5 s)
        Process.sleep(10)
        await_tickets(instance, count, deadline_ms - 10)
    end
  end

  describe "the proxy listener" do
    test "refuses a host that is not the browser address's 404, naming nothing, before any cookie is read" do
      {instance, ports} = serve(&ordinary/2)

      assert {"HTTP/1.1 404 Not Found", headers, "Not found."} =
               answer(ports.proxy, "/api/health", [
                 {"host", "Evil.Example:8443"},
                 {"cookie", "_cyfr_key=a-session"}
               ])

      assert {"content-type", "text/plain; charset=utf-8"} in headers
      assert_received {:asked, %Route{entry: :proxy, host: "evil.example", peer: nil}}
      refute_received {:reached, _handler, _path}
      assert Gate.tickets(instance) == 0
    end

    test "serves the browser address, whatever its case and port" do
      {instance, ports} = serve(&ordinary/2)

      assert {"HTTP/1.1 200 OK", _headers, "served"} =
               answer(ports.proxy, "/api/health", [{"host", "CYFR.example.com:443"}])

      assert_received {:asked, %Route{entry: :proxy, host: @browser}}
      assert_received {:reached, _handler, "/api/health"}
      await_tickets(instance, 0)
    end

    test "serves an absolute-form target that names the Host header's host, and one final dot" do
      {instance, ports} = serve(&ordinary/2)

      for request <- [
            "GET http://#{@browser}/ HTTP/1.1\r\nhost: #{@browser}\r\nconnection: close\r\n\r\n",
            "GET http://#{@browser}/ HTTP/1.0\r\nhost: #{@browser}:443\r\n\r\n",
            "GET / HTTP/1.1\r\nhost: #{@browser}.\r\nconnection: close\r\n\r\n"
          ] do
        assert {"200 OK", _headers, "served"} = request_answer(ports.proxy, request)
        assert_received {:asked, %Route{entry: :proxy, host: @browser}}
        assert_received {:reached, _handler, "/"}
      end

      await_tickets(instance, 0)
    end

    test "refuses 404, asking no CYFR, a target whose host is not the Host header's" do
      {instance, ports} = serve(&ordinary/2)

      for request <- [
            # Bandit routes HTTP/1.1 by the target's authority, after
            # checking the Host header's grammar alone.
            "GET http://#{@browser}/ HTTP/1.1\r\nhost: evil.example\r\nconnection: close\r\n\r\n",
            # And HTTP/1.0 by the target, consulting no Host header.
            "GET http://#{@browser}/ HTTP/1.0\r\nhost: evil.example\r\n\r\n",
            "GET http://#{@browser}/ HTTP/1.0\r\n\r\n",
            "GET / HTTP/1.0\r\n\r\n"
          ] do
        assert {"404 Not Found", _headers, "Not found."} = request_answer(ports.proxy, request),
               request
      end

      refute_received {:asked, _route}
      refute_received {:reached, _handler, _path}
      assert Gate.tickets(instance) == 0
    end

    # The routing key drops one final dot (`Cyfr.Instances.Route.routing_host/1`),
    # so a second is an empty label.
    test "refuses 404, asking no CYFR, a host with an empty label" do
      {instance, ports} = serve(&ordinary/2)

      for host <- ["#{@browser}..", "#{@browser}..:443", "cyfr..example.com", ".#{@browser}"] do
        assert {"404 Not Found", _headers, "Not found."} =
                 request_answer(
                   ports.proxy,
                   "GET / HTTP/1.1\r\nhost: #{host}\r\nconnection: close\r\n\r\n"
                 ),
               host
      end

      refute_received {:asked, _route}
      refute_received {:reached, _handler, _path}
      assert Gate.tickets(instance) == 0
    end

    # In HTTP/1.0 Bandit checks the absolute-form target's authority and
    # leaves the Host header to the ingress: a Host that is a host, or a
    # bracketed IPv6 literal, then at most a colon and digits, has a
    # routing key; anything else has none and reaches no CYFR.
    test "refuses 404, asking no CYFR, an HTTP/1.0 absolute-form request whose Host is a malformed authority" do
      {instance, ports} =
        serve(fn
          %Route{entry: :proxy, host: "[::1]"}, instance -> {:ok, instance}
          route, instance -> ordinary(route, instance)
        end)

      for {target, host} <- [{@browser, "#{@browser}:443"}, {"[::1]", "[::1]:443"}] do
        assert {"200 OK", _headers, "served"} =
                 request_answer(
                   ports.proxy,
                   "GET http://#{target}/ HTTP/1.0\r\nhost: #{host}\r\n\r\n"
                 ),
               host

        assert_received {:asked, %Route{entry: :proxy}}
        assert_received {:reached, _handler, "/"}
      end

      for {target, host} <- [
            # A port that is not digits.
            {@browser, "#{@browser}:abc"},
            {@browser, "#{@browser}:443x"},
            {@browser, "#{@browser}:"},
            # Text after the IPv6 literal's bracket.
            {"[::1]", "[::1]junk"},
            {"[::1]", "[::1]:80x"}
          ] do
        assert {"404 Not Found", _headers, "Not found."} =
                 request_answer(
                   ports.proxy,
                   "GET http://#{target}/ HTTP/1.0\r\nhost: #{host}\r\n\r\n"
                 ),
               host
      end

      refute_received {:asked, _route}
      refute_received {:reached, _handler, _path}
      await_tickets(instance, 0)
    end
  end

  describe "the loopback listener" do
    test "serves any host, as the machine's own listener" do
      {instance, ports} = serve(&ordinary/2)

      for host <- ["localhost", "127.0.0.1", "evil.example", @browser] do
        assert {"HTTP/1.1 200 OK", _headers, "served"} =
                 answer(ports.loopback, "/", [{"host", host}])

        assert_received {:asked, %Route{entry: :loopback, host: ^host}}
        assert_received {:reached, _handler, "/"}
      end

      await_tickets(instance, 0)
    end
  end

  describe "a refused route" do
    test "a closing CYFR answers 503 with Retry-After: 5, and the endpoint reads nothing" do
      {_instance, ports} = serve(fn _route, _instance -> {:error, :closing} end)

      assert {"HTTP/1.1 503 Service Unavailable", headers,
              "This CYFR is resting. Try again in a moment."} =
               answer(ports.loopback, "/", [{"host", "localhost"}])

      assert {"retry-after", "5"} in headers
      refute_received {:reached, _handler, _path}
    end

    test "an unavailable CYFR answers 503, and the endpoint reads nothing" do
      {_instance, ports} = serve(fn _route, _instance -> {:error, :unavailable} end)

      assert {"HTTP/1.1 503 Service Unavailable", headers,
              "This CYFR is being looked after. Try again later."} =
               answer(ports.proxy, "/", [{"host", @browser}])

      refute List.keymember?(headers, "retry-after", 0)
      refute_received {:reached, _handler, _path}
    end

    test "an opening whose gate has ended is refused as unavailable" do
      {instance, ports} = serve(fn _route, instance -> {:ok, instance} end)
      :ok = Gate.shut(instance)

      assert {"HTTP/1.1 503 Service Unavailable", _headers,
              "This CYFR is being looked after. Try again later."} =
               answer(ports.loopback, "/", [{"host", "localhost"}])

      refute_received {:reached, _handler, _path}
    end
  end

  describe "the machine's health" do
    # The product's endpoint behind its own loopback listener, on a port of
    # its own: health is its controller's answer, not this test's.
    defp product_loopback do
      endpoint = CyfrWeb.Endpoint

      [loopback] =
        endpoint.config(:adapter).child_specs(endpoint,
          otp_app: endpoint.config(:otp_app),
          code_reloader: endpoint.config(:code_reloader),
          http:
            Keyword.merge(endpoint.config(:http),
              ip: @loopback,
              port: 0,
              startup_log: false
            )
        )

      loopback |> start_supervised!() |> port()
    end

    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    test "on the loopback listener is answered with the gate shut, with no ticket and no CYFR chosen, naming its state" do
      test = self()

      instance =
        ServedInstance.serve(
          acquire: fn route, instance ->
            send(test, {:asked, route})
            {:ok, instance}
          end
        )

      :ok = Gate.shut(instance)
      port = product_loopback()

      assert {"HTTP/1.1 200 OK", _headers, live} =
               answer(port, "/api/health", [{"host", "localhost"}])

      assert %{"status" => "ok"} = Jason.decode!(live)

      assert {status, _headers, ready} =
               answer(port, "/api/health/ready", [{"host", "localhost"}])

      assert status in ["HTTP/1.1 200 OK", "HTTP/1.1 503 Service Unavailable"]

      assert %{"status" => _ready_or_not, "checks" => %{"control_plane" => _}} =
               Jason.decode!(ready)

      refute_received {:asked, _route}

      # Anything else on the same listener is a CYFR's request, refused
      # while no opening admits it.
      assert {"HTTP/1.1 503 Service Unavailable", _headers,
              "This CYFR is being looked after. Try again later."} =
               answer(port, "/", [{"host", "localhost"}])

      assert_received {:asked, %Route{entry: :loopback}}
    end

    test "on the proxy listener under a host that is not the browser address's is 404, as any request" do
      {_instance, ports} = serve(&ordinary/2)

      for path <- ["/api/health", "/api/health/ready"] do
        assert {"HTTP/1.1 404 Not Found", _headers, "Not found."} =
                 answer(ports.proxy, path, [{"host", "evil.example"}])

        assert_received {:asked, %Route{entry: :proxy, host: "evil.example"}}
      end

      refute_received {:reached, _handler, _path}
    end
  end

  describe "a refusal no opening admits" do
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    # The ingress around the product's endpoint, called in the test's own
    # process, which holds the sandbox the decision is written in.
    defp through_loopback(conn) do
      ingress = CyfrWeb.Ingress.init({:loopback, CyfrWeb.Endpoint, CyfrWeb.Endpoint})
      CyfrWeb.Ingress.call(conn, ingress)
    end

    defp decisions(request_id) do
      import Ecto.Query, only: [from: 2]
      Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id))
    end

    # The opening is one with a file of its own (`Cyfr.Test.Instances.open_b!/1`),
    # closed when the test ends, since a shut gate never opens again; the
    # served CYFR has none to record in.
    test "at a shut gate, while an opening holds the file, is recorded once as the lost lease's admission decision" do
      instance = Cyfr.Test.Instances.open_b!()
      _owner = Arca.Test.Sandbox.owner!(instance)
      ServedInstance.serve(acquire: fn _route, _served -> {:ok, instance} end)
      :ok = Gate.shut(instance)
      conn = through_loopback(Plug.Test.conn(:get, "/a/home/chat"))

      assert conn.halted
      assert conn.status == 503
      assert conn.resp_body == "This CYFR is being looked after. Try again later."
      assert [request_id] = Plug.Conn.get_resp_header(conn, "x-request-id")
      assert request_id == conn.assigns.request_id

      assert [decision] = Arca.Instance.bind(instance, fn -> decisions(request_id) end)
      assert decision.call_id == conn.assigns.call_id
      assert decision.admission == "refused"
      assert decision.refusal_class == "not_owner"
      assert is_nil(decision.athanor_id)
    end

    test "a host no CYFR answers to records nothing and mints no identity" do
      ServedInstance.serve(acquire: fn _route, _instance -> {:error, :unknown} end)
      conn = through_loopback(Plug.Test.conn(:get, "/a/home/chat"))

      assert conn.status == 404
      assert Plug.Conn.get_resp_header(conn, "x-request-id") == []
      refute Map.has_key?(conn.assigns, :call_id)
    end
  end

  describe "with no opening live" do
    # The suite's CYFR closes for the case, so no opening runs and none of
    # its writers; it opens again, as the boot opens it, when the case ends
    # (registered first, before the close) or when the case reopens it.
    setup do
      on_exit(&reopen_the_suites_opening/0)
      {:ok, owner, _footprint} = Openings.lookup({:owner, suite_id()})
      Process.put(:suites_owner, owner)
      :ok
    end

    defp suite_id, do: Cyfr.RuntimeConfig.instance_description().id

    defp close_the_suites_opening do
      :ok =
        DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, Process.get(:suites_owner))

      assert Arca.Instance.lookup(suite_id()) == :none
    end

    # Opened from the environment's description, as the boot opens it:
    # a case may have a stand-in resolver installed, which boots nothing.
    defp reopen_the_suites_opening do
      if Openings.lookup({:owner, suite_id()}) == :error do
        {:ok, instance} = Cyfr.Instances.open(Cyfr.RuntimeConfig.instance_description())
        :ok = Arca.Test.SuiteBoot.manual!(instance)
      end

      :ok
    end

    defp ready(port) do
      {status, _headers, body} = answer(port, "/api/health/ready", [{"host", "localhost"}])
      {status, Jason.decode!(body)}
    end

    test "readiness on the loopback listener is 503 not_ready, straight after a green probe and cold" do
      Cyfr.Test.Settings.put("health_ready_cache_ms", 60_000)
      Arca.Cache.invalidate({Emissary.Web.HealthController, :ready_cache})
      on_exit(fn -> Arca.Cache.invalidate({Emissary.Web.HealthController, :ready_cache}) end)
      port = product_loopback()

      # A green probe, kept for the window: the listener's process reads
      # the database through a shared sandbox, closed before the opening.
      {:ok, pool} = Arca.Instance.pool(Arca.Test.SuiteBoot.instance())
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(pool, shared: true)
      assert {"HTTP/1.1 200 OK", %{"status" => "ready"}} = ready(port)
      :ok = Arca.Test.Sandbox.stop_owner(pool, owner)

      close_the_suites_opening()

      {answers, log} =
        ExUnit.CaptureLog.with_log(fn ->
          straight_after = ready(port)
          Arca.Cache.invalidate({Emissary.Web.HealthController, :ready_cache})
          [straight_after, ready(port)]
        end)

      for answer <- answers do
        assert answer ==
                 {"HTTP/1.1 503 Service Unavailable", %{"status" => "not_ready"}}
      end

      assert log =~ "[HealthController] not_ready: this machine is not ready to serve"
      refute log =~ "RuntimeError"
    end

    # A machine of many CYFRs is ready before it opens any: its probe with
    # none open is ready, with no CYFR's checks to report.
    test "readiness on the loopback listener of a machine ready with no opening live is 200 ready" do
      port = product_loopback()
      close_the_suites_opening()
      Prima.Test.Env.put_persistent_term({Cyfr.Instances.Resolver, :impl}, ReadyMachine)

      assert ready(port) == {"HTTP/1.1 200 OK", %{"status" => "ready", "checks" => %{}}}
    end

    test "a refusal no opening admits is counted as lost and logged, writing no row" do
      handler = {__MODULE__, make_ref()}
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :lost],
          fn _event, measurements, metadata, _config ->
            send(test, {:lost, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      ServedInstance.serve(acquire: fn _route, _instance -> {:error, :unavailable} end)
      close_the_suites_opening()

      {conn, log} =
        ExUnit.CaptureLog.with_log(fn ->
          through_loopback(Plug.Test.conn(:get, "/a/home/chat"))
        end)

      assert conn.halted
      assert conn.status == 503
      assert conn.resp_body == "This CYFR is being looked after. Try again later."
      assert [request_id] = Plug.Conn.get_resp_header(conn, "x-request-id")
      assert_received {:lost, %{count: 1}, %{kind: :unavailable}}

      assert log =~
               "[CyfrWeb.Ingress] refused a request on the loopback listener: no opening of " <>
                 "this CYFR admits it now"

      # The suite's file, opened again, holds no row of the refusal.
      :ok = reopen_the_suites_opening()
      Arca.Test.Sandbox.setup!(%{async: false})
      assert decisions(request_id) == []
    end
  end

  describe "a request's ticket" do
    test "is held while the endpoint serves and returned when its call returns, on a keep-alive connection too" do
      {instance, ports} = serve(fn _route, instance -> {:ok, instance} end)
      socket = connect(ports.loopback)

      for _request <- 1..2 do
        send_request(socket, "/hold", [{"host", "localhost"}])
        assert_receive {:reached, handler, "/hold"}, 5_000
        assert Gate.tickets(instance) == 1
        send(handler, :release)
        assert keep_alive_answer(socket) == "HTTP/1.1 200 OK"
        await_tickets(instance, 0)
      end

      :ok = :gen_tcp.close(socket)
    end

    test "is kept by an upgraded socket for its life, and returned at its end" do
      {instance, ports} = serve(fn _route, instance -> {:ok, instance} end)
      socket = connect(ports.loopback)

      send_request(socket, "/live/websocket?vsn=2.0.0", [
        {"host", "localhost"},
        {"connection", "upgrade"},
        {"upgrade", "websocket"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"}
      ])

      assert "HTTP/1.1 101 Switching Protocols" =
               socket |> recv!() |> String.split("\r\n") |> hd()

      assert Gate.tickets(instance) == 1
      :ok = :gen_tcp.close(socket)
      await_tickets(instance, 0)
    end

    # The upgrade of a socket whose connect is admitted: the request's
    # ticket and the connect's.
    defp admitted_upgrade(socket, headers) do
      send_request(
        socket,
        "/admitted/websocket?vsn=2.0.0",
        [{"host", "localhost"}, {"connection", "upgrade"}, {"upgrade", "websocket"}] ++ headers
      )
    end

    test "an upgraded socket keeps its connect's ticket too, and returns both at its end" do
      {instance, ports} = serve(fn _route, instance -> {:ok, instance} end)
      socket = connect(ports.loopback)

      admitted_upgrade(socket, [
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"}
      ])

      assert "HTTP/1.1 101 Switching Protocols" =
               socket |> recv!() |> String.split("\r\n") |> hd()

      assert Gate.tickets(instance) == 2
      :ok = :gen_tcp.close(socket)
      await_tickets(instance, 0)
    end

    test "an upgrade that fails after its connect returns the connect's ticket, the connection kept alive" do
      {instance, ports} = serve(fn _route, instance -> {:ok, instance} end)
      socket = connect(ports.loopback)

      # No key and no version: Phoenix has run the connect, and the
      # upgrade it then attempts is refused 400.
      admitted_upgrade(socket, [])
      assert keep_alive_answer(socket) == "HTTP/1.1 400 Bad Request"
      await_tickets(instance, 0)

      # The connection is still the client's.
      send_request(socket, "/", [{"host", "localhost"}])
      assert keep_alive_answer(socket) == "HTTP/1.1 200 OK"
      :ok = :gen_tcp.close(socket)
    end
  end

  describe "a socket's connect" do
    # `connect_info` as a listener's upgrade carries it: its tag and the
    # request's URI.
    defp connect_info(entry, host) do
      %{
        peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
        x_headers: [{"x-cyfr-ingress", Atom.to_string(entry)}],
        uri: URI.parse("https://#{host}/live/websocket")
      }
    end

    defp device_connect(info) do
      Emissary.Web.DeviceChannel.connect(%{
        endpoint: CyfrWeb.Endpoint,
        transport: :websocket,
        options: [],
        params: %{},
        connect_info: info
      })
    end

    # `connect` run in a process of its own, the socket's, which lives
    # until the test says; answers its result and the process.
    defp in_socket_process(connect) do
      test = self()

      pid =
        spawn(fn ->
          send(test, {:connected, self(), connect.()})

          receive do
            :close -> :ok
          end
        end)

      assert_receive {:connected, ^pid, result}, 5_000
      {result, pid}
    end

    test "is admitted by the route its connect_info names, and reaches no CYFR without a listener or a host" do
      test = self()

      instance =
        ServedInstance.serve(
          acquire: fn route, instance ->
            send(test, {:asked, route})
            ordinary(route, instance)
          end
        )

      {admitted, socket} =
        in_socket_process(fn -> CyfrWeb.Ingress.admit_connect(connect_info(:proxy, @browser)) end)

      assert {:ok, ^instance} = admitted
      assert_received {:asked, %Route{entry: :proxy, host: @browser}}

      # The socket's process holds its ticket for its life.
      assert Gate.tickets(instance) == 1
      send(socket, :close)
      await_tickets(instance, 0)

      assert {:error, :unknown} =
               CyfrWeb.Ingress.admit_connect(connect_info(:proxy, "evil.example"))

      assert {:error, :unknown} =
               CyfrWeb.Ingress.admit_connect(%{connect_info(:proxy, @browser) | x_headers: []})

      assert {:error, :unknown} =
               CyfrWeb.Ingress.admit_connect(Map.delete(connect_info(:loopback, "x"), :uri))

      assert Gate.tickets(instance) == 0
    end

    test "the LiveView socket and the device channel are admitted under the CYFR they reach, holding its ticket" do
      instance = ServedInstance.serve(acquire: &ordinary/2)
      refused = connect_info(:proxy, "evil.example")
      served = connect_info(:proxy, @browser)

      assert :error = CyfrWeb.LiveSocket.connect(%{}, %Phoenix.Socket{}, refused)
      assert :error = device_connect(refused)
      assert Gate.tickets(instance) == 0

      {live, live_socket} =
        in_socket_process(fn -> CyfrWeb.LiveSocket.connect(%{}, %Phoenix.Socket{}, served) end)

      # Its views take their CYFR from the socket's connect info, which
      # LiveView builds them from.
      assert {:ok,
              %Phoenix.Socket{
                assigns: %{instance: ^instance},
                private: %{connect_info: %{instance: ^instance}}
              }} = live

      {device, device_socket} = in_socket_process(fn -> device_connect(served) end)
      assert {:ok, %{instance: ^instance}} = device
      assert Gate.tickets(instance) == 2

      send(live_socket, :close)
      send(device_socket, :close)
      await_tickets(instance, 0)
    end

    test "is refused once the lease's countdown has run out, though the route still names the opening" do
      countdown = :atomics.new(1, [])
      instance = ServedInstance.serve(held?: fn -> :atomics.get(countdown, 1) == 0 end)
      served = connect_info(:proxy, @browser)
      :ok = :atomics.put(countdown, 1, 1)

      assert {:ok, ^instance} = Cyfr.Instances.Resolver.acquire(Route.new(:proxy, @browser))
      assert {:error, :closed} = CyfrWeb.Ingress.admit_connect(served)
      assert :error = CyfrWeb.LiveSocket.connect(%{}, %Phoenix.Socket{}, served)
      assert :error = device_connect(served)

      # And by a gate that has shut.
      :ok = :atomics.put(countdown, 1, 0)
      :ok = Gate.shut(instance)
      assert :error = CyfrWeb.LiveSocket.connect(%{}, %Phoenix.Socket{}, served)
      assert :error = device_connect(served)
      assert Gate.tickets(instance) == 0
    end
  end
end
