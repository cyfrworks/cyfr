# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.IngressTunnelTest do
  @moduledoc """
  The endpoint's tunnel listener (`CyfrWeb.Ingress`), served on a Unix
  socket of this test under an endpoint whose plug tells the test it ran
  and answers what the request carries, and whose socket tells the test
  what a transport's `connect_info` carried and which process holds it.

  Every request is decided before it is routed: a peer header missing,
  doubled or malformed answers 400; `/link/control` is the link service's
  alone, and only with its protocol; a refused peer is answered alike for
  a path that exists and one that does not, and reaches no plug; a
  provisional peer reaches the setup surface alone, which on the product's
  own endpoint is its setup and sign-in pages, its two sockets and its
  static paths; a joining peer reaches the joining surface alone, the
  discovery at `/login` and the device channel's upgrade, every other
  route and socket of the product's endpoint refused, and its sockets past
  their bounds refused 429; a standing peer is served as its installation, its socket
  opens from a page at the private address alone, a refusal logged as on
  every listener, and its open socket ends when its install row is
  removed. The header is read
  on every request: two peers' requests in turn over one kept-alive
  connection are each answered as their own.
  """

  # The endpoint's configuration, the link's secret, the shared state of
  # `Sanctum.Link` and a registered observer are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Sanctum.ClientIp
  alias Sanctum.Link

  @observer __MODULE__.Observer
  @secret String.duplicate("5e", 32)

  defmodule Socket do
    @moduledoc false
    # Tells the test what a transport's connect carried, and the process
    # that holds the socket.
    use Phoenix.Socket

    @impl true
    def connect(_params, socket, connect_info) do
      send(CyfrWeb.IngressTunnelTest.Observer, {:connected, connect_info, self()})
      {:ok, socket}
    end

    @impl true
    def id(_socket), do: nil
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :cyfr

    socket "/live", CyfrWeb.IngressTunnelTest.Socket,
      websocket: [connect_info: [:peer_data, :x_headers]]

    plug :answer

    # Tells the test the plug ran, and answers what the request arrived
    # as, in JSON.
    def answer(conn, _opts) do
      send(CyfrWeb.IngressTunnelTest.Observer, {:served, conn.request_path})

      body =
        Jason.encode!(%{
          ingress: ClientIp.ingress(conn),
          peer: ClientIp.peer(conn),
          client_ip: ClientIp.resolve(conn)
        })

      Plug.Conn.send_resp(conn, 200, body)
    end
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    # A joining peer's requests a minute are counted per peer.
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)
    # Every route reaches one live CYFR, the suite's, whose file holds the
    # install rows a peer stands on: the link's own checks are this test's,
    # the choice `CyfrWeb.IngressInstanceTest`'s.
    CyfrWeb.ServedInstance.serve(acquire: fn _route, _served -> {:ok, instance()} end)
    Link.changed_all(instance())
    on_exit(fn -> Link.changed_all(instance()) end)
    Process.register(self(), @observer)

    dir = Path.join(System.tmp_dir!(), "cyfr-tun-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(dir)
    path = Path.join(dir, "t.sock")
    # A socket's address holds at most 107 bytes and its terminating NUL.
    assert byte_size(path) <= 107, "the socket path #{path} is too long for a Unix socket"

    Prima.Test.Env.put_app_env(:sanctum, :link_secret, @secret)

    Prima.Test.Env.put_app_env(:cyfr, Endpoint,
      adapter: CyfrWeb.Ingress,
      http: [ip: {127, 0, 0, 1}, port: 0, startup_log: false],
      tunnel: path,
      secret_key_base: String.duplicate("tunnel-test-", 6),
      pubsub_server: Cyfr.PubSub,
      # As the product's endpoint: the ingress compares a socket's origin
      # with its listener's address, and Phoenix's own check is off.
      check_origin: false,
      server: true
    )

    start_supervised!(Endpoint)

    {:ok, path: path}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  # A person the door admits, as every person an admission makes is: an
  # installation stands only while the door admits its person.
  defp person do
    {:ok, %{id: user_id}} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|tunnel-#{System.unique_integer([:positive])}",
        provider: "github"
      })

    Sanctum.Test.People.admit!(user_id)
    {user_id, Sanctum.Test.People.athanor!(user_id).id}
  end

  # A peer on the device list: an install row of a new person, its key's
  # hex, and the actor that removes it.
  defp standing do
    {user_id, athanor_id} = person()
    key = key()
    actor = Prima.Actor.in_athanor(instance(), athanor_id)
    {:ok, row} = Arca.PairedClients.record_install(actor, %{user_id: user_id, tunnel_key: key})
    Link.changed_all(instance())
    %{peer: hex(key), row: row, actor: actor}
  end

  # The body `CyfrWeb.ApiError` answers a refusal with.
  defp refusal(reason) do
    refusal = Sanctum.Refusals.classify(reason)
    %{"code" => Atom.to_string(refusal.class), "message" => refusal.message}
  end

  defp request(path, target, headers) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 5_000)

    head =
      Enum.map_join([{"host", "cyfr.link"} | headers], "", fn {name, value} ->
        "#{name}: #{value}\r\n"
      end)

    :ok = :gen_tcp.send(socket, "GET #{target} HTTP/1.1\r\n#{head}\r\n")
    socket
  end

  # The status line and body of the answer to a request for `target`, on
  # a connection this closes once it is read.
  defp answer(path, target, headers) do
    socket = request(path, target, headers)
    answer = read_answer(socket, "")
    :ok = :gen_tcp.close(socket)
    answer
  end

  # The status line and body of the answer to a WebSocket upgrade of
  # `target`, and the connection, left open.
  defp upgrade(path, target, headers) do
    socket =
      request(path, target, [
        {"connection", "upgrade"},
        {"upgrade", "websocket"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"} | headers
      ])

    {status, body} = read_answer(socket, "")
    {status, body, socket}
  end

  # One answer: its head, then as many bytes of body as it says it has.
  defp read_answer(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [status | lines] = String.split(head, "\r\n")
        {status, read_body(socket, rest, content_length(lines))}

      [_partial] ->
        {:ok, bytes} = :gen_tcp.recv(socket, 0, 5_000)
        read_answer(socket, acc <> bytes)
    end
  end

  defp content_length(lines) do
    Enum.find_value(lines, 0, fn line ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          if String.downcase(name) == "content-length",
            do: value |> String.trim() |> String.to_integer()

        _no_header ->
          nil
      end
    end)
  end

  defp read_body(_socket, body, length) when byte_size(body) >= length, do: body

  defp read_body(socket, body, length) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, 5_000)
    read_body(socket, body <> bytes, length)
  end

  defp peer_header(peer), do: {"x-cyfr-link-peer", peer}

  # A route's path with each parameter given a value.
  defp concrete(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", fn
      ":" <> _param -> "x"
      "*" <> _glob -> "x"
      segment -> segment
    end)
  end

  describe "the socket's folder" do
    test "missing, not a folder, or not this server's to write refuses the boot in a " <>
           "sentence naming it and what makes it, and a folder of its own passes",
         %{path: path} do
      dir = Path.dirname(path)
      assert CyfrWeb.Ingress.tunnel_folder(path) == :ok

      missing = Path.join([dir, "gone", "endpoint.sock"])
      assert {:error, sentence} = CyfrWeb.Ingress.tunnel_folder(missing)

      for words <-
            [missing, Path.dirname(missing) <> ", does not exist", "/run/cyfr-link"] ++
              ["outside the image", "Nothing started", "cyfr access link off"],
          do: assert(sentence =~ words, words)

      plain = Path.join(dir, "plain")
      File.write!(plain, "")
      assert {:error, sentence} = CyfrWeb.Ingress.tunnel_folder(Path.join(plain, "e.sock"))
      assert sentence =~ plain <> ", is not a folder"

      closed = Path.join(dir, "closed")
      File.mkdir_p!(closed)
      File.chmod!(closed, 0o500)
      on_exit(fn -> File.chmod(closed, 0o700) end)

      # Root writes any folder, so a folder closed to it is another user's.
      if File.stat!(closed).access != :read_write do
        assert {:error, sentence} = CyfrWeb.Ingress.tunnel_folder(Path.join(closed, "e.sock"))
        assert sentence =~ closed <> ", is not this server's to write"
      end

      # A folder inside one this server cannot search does not read; root
      # searches any.
      locked = Path.join(dir, "locked")
      inner = Path.join(locked, "inner")
      File.mkdir_p!(inner)
      File.chmod!(locked, 0o600)
      on_exit(fn -> File.chmod(locked, 0o700) end)

      if File.stat(inner) == {:error, :eacces} do
        assert {:error, sentence} = CyfrWeb.Ingress.tunnel_folder(Path.join(inner, "e.sock"))
        assert sentence =~ inner <> ", could not be read (permission denied)"
        refute sentence =~ "does not exist"
      end
    end
  end

  describe "the peer header" do
    test "missing, doubled or malformed answers 400 link_peer_invalid, before any plug", %{
      path: path
    } do
      [a, b] = [hex(key()), hex(key())]

      for headers <- [
            [],
            [peer_header(a), peer_header(b)],
            [peer_header(a), peer_header(a)],
            [peer_header(String.upcase(a))],
            [peer_header(binary_part(a, 0, 63))],
            [peer_header(a <> "0")],
            [peer_header("not a key")]
          ] do
        assert {"HTTP/1.1 400 Bad Request", body} = answer(path, "/setup", headers),
               inspect(headers)

        assert Jason.decode!(body) == refusal(:link_peer_invalid), inspect(headers)
        refute_received {:served, _path}
      end
    end
  end

  describe "the control channel" do
    @protocol {"sec-websocket-protocol", "cyfr-link-control/v1"}

    test "with a peer header, or without the link's secret, is refused 403", %{path: path} do
      peer = hex(key())

      for headers <- [
            [{"x-cyfr-link-secret", @secret}, peer_header(peer)],
            [],
            [{"x-cyfr-link-secret", String.duplicate("0", 64)}],
            [{"x-cyfr-link-secret", @secret}, {"x-cyfr-link-secret", @secret}]
          ] do
        assert {"HTTP/1.1 403 Forbidden", body, socket} =
                 upgrade(path, "/link/control", [@protocol | headers]),
               inspect(headers)

        :ok = :gen_tcp.close(socket)
        assert Jason.decode!(body) == refusal(:link_refused), inspect(headers)
        refute_received {:served, _path}
      end

      # Without its protocol, though it carries the secret.
      assert {"HTTP/1.1 403 Forbidden", body, socket} =
               upgrade(path, "/link/control", [{"x-cyfr-link-secret", @secret}])

      :ok = :gen_tcp.close(socket)
      assert Jason.decode!(body) == refusal(:link_refused)
      refute_received {:served, _path}

      # The secret alone, with no peer, opens it.
      assert {"HTTP/1.1 101 Switching Protocols", _none, socket} =
               upgrade(path, "/link/control", [@protocol, {"x-cyfr-link-secret", @secret}])

      :ok = :gen_tcp.close(socket)
    end

    test "holds the link it was sent while it is open, and none once its connection closes",
         %{path: path} do
      link = "cyfr://link/1/4000/ingress-tunnel-test"
      peer = hex(key())
      assert Link.link(instance()) == nil

      assert {"HTTP/1.1 101 Switching Protocols", _none, socket} =
               upgrade(path, "/link/control", [@protocol, {"x-cyfr-link-secret", @secret}])

      # The answer to the admit that follows the link says the link was read.
      :ok = :gen_tcp.send(socket, text_frame(Jason.encode!(%{type: "link", text: link})))
      :ok = :gen_tcp.send(socket, text_frame(Jason.encode!(%{type: "admit", key: peer})))
      assert %{"type" => "answer", "key" => ^peer} = Jason.decode!(read_frame(socket))
      assert Link.link(instance()) == link

      [{channel, _held}] = Registry.lookup(Sanctum.Link.Channels, {:control, instance().id})
      ref = Process.monitor(channel)
      :ok = :gen_tcp.close(socket)
      assert_receive {:DOWN, ^ref, :process, ^channel, _reason}, 5_000
      assert Link.link(instance()) == nil
    end
  end

  # A text frame as a client sends it, masked (RFC 6455 §5.3).
  defp text_frame(text) do
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(text)
    length = if size < 126, do: <<1::1, size::7>>, else: <<1::1, 126::7, size::16>>
    keys = :binary.bin_to_list(mask)

    masked =
      text
      |> :binary.bin_to_list()
      |> Enum.with_index(fn byte, i -> Bitwise.bxor(byte, Enum.at(keys, rem(i, 4))) end)
      |> :binary.list_to_bin()

    <<0x81, length::binary, mask::binary, masked::binary>>
  end

  # The payload of one unmasked text frame the server sends.
  defp read_frame(socket) do
    {:ok, <<0x81, size>>} = :gen_tcp.recv(socket, 2, 5_000)
    {:ok, payload} = :gen_tcp.recv(socket, size, 5_000)
    payload
  end

  describe "a refused peer" do
    test "is answered 403 link_refused alike for a path that exists and one that does not, " <>
           "and reaches no plug",
         %{path: path} do
      _person = person()
      Link.changed_all(instance())
      peer = hex(key())
      assert Link.reach(instance(), peer) == :refused

      assert {"HTTP/1.1 403 Forbidden", setup} = answer(path, "/setup", [peer_header(peer)])
      assert {"HTTP/1.1 403 Forbidden", none} = answer(path, "/no-such-path", [peer_header(peer)])
      assert setup == none
      assert Jason.decode!(setup) == refusal(:link_refused)

      assert {"HTTP/1.1 403 Forbidden", ^setup, socket} =
               upgrade(path, "/live/websocket?vsn=2.0.0", [peer_header(peer)])

      :ok = :gen_tcp.close(socket)

      refute_received {:served, _path}
      refute_received {:connected, _info, _pid}
    end
  end

  describe "a provisional peer" do
    test "is served the setup surface alone while no person is set up", %{path: path} do
      peer = hex(key())
      assert Link.reach(instance(), peer) == :provisional

      for target <- ["/setup", "/login"] do
        assert {"HTTP/1.1 200 OK", _body} = answer(path, target, [peer_header(peer)])
        assert_received {:served, ^target}
      end

      assert {"HTTP/1.1 403 Forbidden", body} = answer(path, "/api/x", [peer_header(peer)])
      assert Jason.decode!(body) == refusal(:link_refused)
      refute_received {:served, _path}
    end
  end

  describe "a provisional peer, on the product's own endpoint" do
    # Each target answered through the tunnel as a provisional peer and on
    # the loopback listener: the setup surface is served alike, whatever
    # the endpoint answers it with, and anything else is refused.
    test "reaches its two sockets and its static paths as the machine's own entry does" do
      peer = hex(key())
      assert Link.reach(instance(), peer) == :provisional
      tunnel = CyfrWeb.Ingress.init({:tunnel, CyfrWeb.Endpoint, CyfrWeb.Endpoint})
      loopback = CyfrWeb.Ingress.init({:loopback, CyfrWeb.Endpoint, CyfrWeb.Endpoint})

      call = fn target, ingress, headers ->
        Enum.reduce(headers, Plug.Test.conn(:get, target), fn {name, value}, conn ->
          Plug.Conn.put_req_header(conn, name, value)
        end)
        |> CyfrWeb.Ingress.call(ingress)
      end

      statics = Enum.map(CyfrWeb.static_paths(), &("/" <> &1))

      for target <- ["/live/websocket", "/device/websocket" | statics] do
        through = call.(target, tunnel, [peer_header(peer)])
        here = call.(target, loopback, [])
        assert through.status == here.status, target
        refute through.resp_body == Jason.encode!(refusal(:link_refused)), target
      end

      refused = call.("/api/health/ready", tunnel, [peer_header(peer)])
      assert refused.status == 403
      assert Jason.decode!(refused.resp_body) == refusal(:link_refused)
    end
  end

  describe "a joining peer, on the product's own endpoint" do
    # A person is set up and the switch is on, so a key on no install row
    # is joining (`Sanctum.Link`).
    setup do
      {user_id, _athanor_id} = person()
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", user_id)
      peer = hex(key())
      assert Link.reach(instance(), peer) == :joining

      tunnel = CyfrWeb.Ingress.init({:tunnel, CyfrWeb.Endpoint, CyfrWeb.Endpoint})
      loopback = CyfrWeb.Ingress.init({:loopback, CyfrWeb.Endpoint, CyfrWeb.Endpoint})

      call = fn method, target, ingress, headers ->
        Enum.reduce(headers, Plug.Test.conn(method, target), fn {name, value}, conn ->
          Plug.Conn.put_req_header(conn, name, value)
        end)
        |> CyfrWeb.Ingress.call(ingress)
      end

      %{peer: peer, tunnel: tunnel, loopback: loopback, call: call}
    end

    test "is answered the discovery at /login: the directory, and no page, session or " <>
           "LiveView",
         %{peer: peer, tunnel: tunnel, call: call} do
      for method <- [:get, :head] do
        conn = call.(method, "/login", tunnel, [peer_header(peer)])
        assert conn.status == 200, inspect(method)
        assert Plug.Conn.get_resp_header(conn, "set-cookie") == []
        assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
      end

      body = call.(:get, "/login", tunnel, [peer_header(peer)]).resp_body
      directory = Sanctum.directory_url()

      assert [[^directory]] =
               Regex.scan(~r/data-account-directory="([^"]*)"/, body, capture: :all_but_first)

      refute body =~ "phx-"
      refute body =~ "<script"
      refute body =~ "csrf"
      refute_received {:served, _path}
    end

    test "is served the device channel's upgrade, and refused 403 every other route and " <>
           "socket the endpoint has",
         %{peer: peer, tunnel: tunnel, loopback: loopback, call: call} do
      through = call.(:get, "/device/websocket", tunnel, [peer_header(peer)])
      here = call.(:get, "/device/websocket", loopback, [])
      assert through.status == here.status
      refute through.resp_body == Jason.encode!(refusal(:link_refused))

      sockets =
        for path <- CyfrWeb.Endpoint.socket_transports(),
            path != ["device", "websocket"],
            do: {:get, "/" <> Enum.join(path, "/")}

      routes =
        for %{verb: verb, path: path} <- CyfrWeb.Router.__routes__(),
            {verb, path} not in [{:get, "/login"}, {:head, "/login"}],
            method = if(verb == :*, do: :get, else: verb),
            uniq: true,
            do: {method, concrete(path)}

      assert routes != [] and sockets != []
      statics = Enum.map(CyfrWeb.static_paths(), &{:get, "/" <> &1 <> "/x"})

      for {method, target} <- [{:post, "/login"} | routes ++ sockets ++ statics] do
        # Past the bound on its requests it would read 429: each is the
        # first of its minute.
        Prima.Test.RateLimiter.reset!()
        refused = call.(method, target, tunnel, [peer_header(peer)])
        assert refused.status == 403, "#{method} #{target} answered #{refused.status}"

        assert Jason.decode!(refused.resp_body) == refusal(:link_refused),
               "#{method} #{target}"
      end
    end

    # A request that is not upgraded holds no socket: its connection
    # process lives on for the next request of a kept-alive connection.
    test "a request to the device channel's path that is not upgraded leaves no seat taken",
         %{peer: peer, tunnel: tunnel, call: call} do
      answered = call.(:get, "/device/websocket", tunnel, [peer_header(peer)])
      refute answered.state == :upgraded
      assert Sanctum.Link.joining_socket(instance(), hex(key()), 1, 1) == :ok
    end

    test "its sockets past two for one peer, or eight among every joining peer, are refused " <>
           "429 before they are upgraded, a peer's own told apart",
         %{tunnel: tunnel, call: call} do
      upgrade = fn peer -> call.(:get, "/device/websocket", tunnel, [peer_header(peer)]) end
      peers = for _n <- 1..5, do: hex(key())
      test = self()

      # Live joining sockets, each its own process, ended with the test.
      for peer <- Enum.take(peers, 4), _twice <- 1..2 do
        spawn_link(fn ->
          :ok = Link.joining_socket(instance(), peer, 8, 2)
          send(test, :seated)
          receive do: (:never -> :ok)
        end)

        assert_receive :seated
      end

      full = upgrade.(List.last(peers))
      assert full.status == 429
      assert Jason.decode!(full.resp_body) == refusal(:joining_full)
      assert refusal(:joining_full)["message"] =~ "Too many people are joining this CYFR"

      # One peer past its own two is told so, never as other people.
      own = upgrade.(hd(peers))
      assert own.status == 429
      assert Jason.decode!(own.resp_body) == refusal(:asking_too_often)
    end

    test "a joining peer's requests past thirty a minute are refused 429, as its own asks",
         %{peer: peer, tunnel: tunnel, call: call} do
      for _n <- 1..30,
          do: assert(call.(:get, "/login", tunnel, [peer_header(peer)]).status == 200)

      refused = call.(:get, "/login", tunnel, [peer_header(peer)])
      assert refused.status == 429
      assert Jason.decode!(refused.resp_body) == refusal(:asking_too_often)
      assert refusal(:asking_too_often)["message"] =~ "This computer asked this CYFR too often"
    end
  end

  describe "one kept-alive connection" do
    test "carries two peers' requests in turn, each answered as its own header says",
         %{path: path} do
      %{peer: a} = standing()
      %{peer: b} = standing()
      refused = hex(key())
      {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 5_000)

      ask = fn peer ->
        :ok =
          :gen_tcp.send(
            socket,
            "GET /api/x HTTP/1.1\r\nhost: cyfr.link\r\nx-cyfr-link-peer: #{peer}\r\n\r\n"
          )

        read_answer(socket, "")
      end

      for peer <- [a, b, a] do
        assert {"HTTP/1.1 200 OK", body} = ask.(peer)
        assert %{"peer" => ^peer, "client_ip" => "link:" <> ^peer} = Jason.decode!(body)
      end

      assert {"HTTP/1.1 403 Forbidden", body} = ask.(refused)
      assert Jason.decode!(body) == refusal(:link_refused)
      :ok = :gen_tcp.close(socket)
    end
  end

  describe "a standing peer" do
    test "is served as its installation", %{path: path} do
      %{peer: peer} = standing()

      assert {"HTTP/1.1 200 OK", body} = answer(path, "/api/x", [peer_header(peer)])
      assert_received {:served, "/api/x"}

      assert Jason.decode!(body) == %{
               "ingress" => "tunnel",
               "peer" => peer,
               "client_ip" => "link:" <> peer
             }
    end

    test "opens its socket from a page at the private address alone, and a refused one says " <>
           "so in the server's log, a few lines a minute at most, as on every listener",
         %{path: path} do
      %{peer: peer} = standing()
      key = {CyfrWeb.Ingress, :origin_refused, :tunnel}
      table = Prima.RateLimiter.table_name()
      on_exit(fn -> :ets.delete(table, key) end)
      :ets.delete(table, key)
      private = Sanctum.private_address(instance())
      live = "/live/websocket?vsn=2.0.0"

      assert {"HTTP/1.1 101 Switching Protocols", _none, socket} =
               upgrade(path, live, [peer_header(peer), {"origin", private}])

      assert_receive {:connected, _info, _holder}, 5_000
      :ok = :gen_tcp.close(socket)

      log =
        capture_log(fn ->
          assert {"HTTP/1.1 403 Forbidden", body, socket} =
                   upgrade(path, live, [
                     peer_header(peer),
                     {"origin", "https://elsewhere.example"}
                   ])

          :ok = :gen_tcp.close(socket)
          assert Jason.decode!(body) == refusal(:origin_rejected)
        end)

      refute_received {:connected, _info, _holder}

      assert log =~
               ~s(refused a live connection on the tunnel listener: its page is at ) <>
                 ~s("https://elsewhere.example", and this listener answers #{private}.)

      flood =
        capture_log(fn ->
          for _ <- 1..20 do
            {_status, _body, socket} =
              upgrade(path, live, [peer_header(peer), {"origin", "https://elsewhere.example"}])

            :ok = :gen_tcp.close(socket)
          end
        end)

      assert length(Regex.scan(~r/refused a live connection/, flood)) == 4
    end

    test "its open socket closes once its install row is removed, and its next request is 403",
         %{path: path} do
      %{peer: peer, row: row, actor: actor} = standing()

      assert {"HTTP/1.1 101 Switching Protocols", _none, socket} =
               upgrade(path, "/live/websocket?vsn=2.0.0", [peer_header(peer)])

      assert_receive {:connected, info, holder}, 5_000
      assert ClientIp.peer_from_connect_info(info) == peer
      assert ClientIp.from_connect_info(info) == "link:" <> peer
      ref = Process.monitor(holder)

      assert {:ok, %{standing: "removed"}} = Arca.PairedClients.remove(actor, row.id)
      :ok = Link.changed(instance(), [peer])

      assert_receive {:DOWN, ^ref, :process, ^holder, :killed}, 5_000
      assert :gen_tcp.recv(socket, 0, 5_000) == {:error, :closed}

      assert {"HTTP/1.1 403 Forbidden", body} = answer(path, "/api/x", [peer_header(peer)])
      assert Jason.decode!(body) == refusal(:link_refused)
      refute_received {:served, _path}
    end
  end
end
