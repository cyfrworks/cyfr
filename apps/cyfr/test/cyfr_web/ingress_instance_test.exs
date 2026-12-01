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
  alias CyfrWeb.ServedInstance

  @observer __MODULE__.Observer
  @browser "cyfr.example.com"

  defmodule Socket do
    @moduledoc false
    use Phoenix.Socket

    @impl true
    def connect(_params, socket, _connect_info), do: {:ok, socket}

    @impl true
    def id(_socket), do: nil
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :cyfr

    socket "/live", CyfrWeb.IngressInstanceTest.Socket, websocket: true, longpoll: false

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
    trust = Application.fetch_env(:sanctum, :proxy_trust)

    on_exit(fn ->
      Application.delete_env(:cyfr, Endpoint)

      case trust do
        {:ok, value} -> Application.put_env(:sanctum, :proxy_trust, value)
        :error -> Application.delete_env(:sanctum, :proxy_trust)
      end
    end)

    Application.put_env(:sanctum, :proxy_trust, {:cidrs, ["127.0.0.1"]})

    Application.put_env(:cyfr, Endpoint,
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
    socket = connect(port)
    send_request(socket, path, [{"connection", "close"} | headers])
    [head, body] = socket |> read_to_close("") |> String.split("\r\n\r\n", parts: 2)
    [status | lines] = String.split(head, "\r\n")

    {status,
     for line <- lines do
       [name, value] = String.split(line, ":", parts: 2)
       {String.downcase(name), String.trim(value)}
     end, body}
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

    test "is recorded once as the lost lease's admission decision, at a shut gate and with no opening live" do
      for answer <- [:shut, :unavailable] do
        instance =
          ServedInstance.serve(
            acquire: fn _route, instance ->
              if answer == :shut, do: {:ok, instance}, else: {:error, :unavailable}
            end
          )

        :ok = Gate.shut(instance)
        conn = through_loopback(Plug.Test.conn(:get, "/a/home/chat"))

        assert conn.halted
        assert conn.status == 503
        assert conn.resp_body == "This CYFR is being looked after. Try again later."
        assert [request_id] = Plug.Conn.get_resp_header(conn, "x-request-id")
        assert request_id == conn.assigns.request_id

        assert [decision] = decisions(request_id)
        assert decision.call_id == conn.assigns.call_id
        assert decision.admission == "refused"
        assert decision.refusal_class == "not_owner"
        assert is_nil(decision.athanor_id)
      end
    end

    test "a host no CYFR answers to records nothing and mints no identity" do
      ServedInstance.serve(acquire: fn _route, _instance -> {:error, :unknown} end)
      conn = through_loopback(Plug.Test.conn(:get, "/a/home/chat"))

      assert conn.status == 404
      assert Plug.Conn.get_resp_header(conn, "x-request-id") == []
      refute Map.has_key?(conn.assigns, :call_id)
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

    test "resolves the route its connect_info names, and reaches no CYFR without a listener or a host" do
      test = self()

      instance =
        ServedInstance.serve(
          acquire: fn route, instance ->
            send(test, {:asked, route})
            ordinary(route, instance)
          end
        )

      assert {:ok, ^instance} = CyfrWeb.Ingress.acquire_connect(connect_info(:proxy, @browser))
      assert_received {:asked, %Route{entry: :proxy, host: @browser}}

      assert {:error, :unknown} =
               CyfrWeb.Ingress.acquire_connect(connect_info(:proxy, "evil.example"))

      assert {:error, :unknown} =
               CyfrWeb.Ingress.acquire_connect(%{connect_info(:proxy, @browser) | x_headers: []})

      assert {:error, :unknown} =
               CyfrWeb.Ingress.acquire_connect(Map.delete(connect_info(:loopback, "x"), :uri))
    end

    test "the LiveView socket and the device channel refuse a connect whose route reaches no CYFR" do
      ServedInstance.serve(acquire: &ordinary/2)
      refused = connect_info(:proxy, "evil.example")
      served = connect_info(:proxy, @browser)

      socket = %Phoenix.Socket{}
      assert :error = CyfrWeb.LiveSocket.connect(%{}, socket, refused)
      assert {:ok, %Phoenix.Socket{}} = CyfrWeb.LiveSocket.connect(%{}, socket, served)

      transport = fn info ->
        %{
          endpoint: CyfrWeb.Endpoint,
          transport: :websocket,
          options: [],
          params: %{},
          connect_info: info
        }
      end

      assert :error = Emissary.Web.DeviceChannel.connect(transport.(refused))
      assert {:ok, _state} = Emissary.Web.DeviceChannel.connect(transport.(served))
    end
  end
end
