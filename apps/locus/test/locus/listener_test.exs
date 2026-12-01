# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.ListenerTest do
  @moduledoc """
  What the island's signed listener answers before a request runs, as one
  table: the backends service's control, session and close routes
  (`Locus.Backends.Service`, cases C, S, SH and CL).
  Each case is driven against the real plug on a loopback port and asserts
  the answer's status, its exact body and its connection handling: "close"
  is a `connection: close` header and a socket the listener closed, "open"
  is no such header and a second request on the same socket answered.

  The listener refuses a request whose header does not verify before it
  reads a byte of the body: those cases promise a body and never send it,
  and the answer must come within 2 s. The cases whose body cannot be read
  call the plug on a connection whose adapter answers every read with
  `{:error, :closed}`, since Bandit raises instead of answering one.

  The checks the listener's routes share (`Locus.Listener`) are held on
  their own too: the one header, each answer of the bounded read, and the
  clock.
  """

  use ExUnit.Case, async: false

  alias Locus.Backends.{Owners, Service}
  alias Locus.Listener
  alias Prima.LocusBackends, as: LB

  @vectors Path.expand("../../../../tests/fixtures/locus_backends.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @key Base.decode16!(@vectors["key_hex"], case: :lower)
  @boot @vectors["sync"]["fields"]["boot"]
  @cyfr_boot @vectors["sync"]["fields"]["cyfr_boot"]
  @athanor @vectors["owner"]["athanor"]
  @server @vectors["owner"]["server"]
  @g @vectors["owner"]["generation"]
  @e @vectors["owner"]["epoch"]
  @instant @vectors["hello"]["ts"]
  @lease_ms 30_000

  # An answer that must come before the body it waits on would arrive.
  @unread_ms 2_000

  defmodule Unread do
    @moduledoc false
    # A connection whose body cannot be read, as a peer that left mid-body
    # leaves one; every other callback is Plug's test adapter's.
    @behaviour Plug.Conn.Adapter

    alias Plug.Adapters.Test.Conn, as: TestConn

    @impl true
    def read_req_body(_state, _opts), do: {:error, :closed}

    @impl true
    defdelegate send_resp(state, status, headers, body), to: TestConn
    @impl true
    defdelegate send_file(state, status, headers, path, offset, length), to: TestConn
    @impl true
    defdelegate send_chunked(state, status, headers), to: TestConn
    @impl true
    defdelegate chunk(state, body), to: TestConn
    @impl true
    defdelegate inform(state, status, headers), to: TestConn
    @impl true
    defdelegate upgrade(state, protocol, opts), to: TestConn
    @impl true
    defdelegate push(state, path, headers), to: TestConn
    @impl true
    defdelegate get_peer_data(state), to: TestConn
    @impl true
    defdelegate get_sock_data(state), to: TestConn
    @impl true
    defdelegate get_ssl_data(state), to: TestConn
    @impl true
    defdelegate get_http_protocol(state), to: TestConn
  end

  defmodule Launcher do
    @moduledoc false
    # Starts nothing: a spawn answers a handle whose process never speaks,
    # and a release is never reported.
    import Kernel, except: [send: 2]

    def pool_stats(_server, "backends"), do: {:ok, %{size: 64, free: 64, quarantined: 0}}
    def spawn(_server, _spec), do: {:ok, %{ref: make_ref(), spawn_id: nil, uid: nil, pid: nil}}
    def send(_handle, _data), do: :ok
    def taken(_handle), do: :ok
    def signal(_handle, _sig), do: :ok
    def release(_server, _handle, _grace_ms), do: :ok
    def fence(_server, _tag), do: :pending
    def adopt(_server, _ledger, _heir), do: {:ok, []}
    def place(_server, _id, _whose, _owner), do: {:ok, nil}
    def drop(_server, _id), do: :ok
  end

  # ————— a client of the wire, over a plain socket —————

  defp connect(port) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw], 5_000)

    %{socket: socket, buffer: ""}
  end

  # Writes a request: its head, declaring the length of `body` unless
  # `headers` declare a length or an encoding of their own, then `sent`
  # (the whole body unless the case leaves it unsent).
  defp send_request(client, method, path, headers, body, sent \\ :all) do
    framed? =
      Enum.any?(headers, fn {name, _} -> name in ["content-length", "transfer-encoding"] end)

    headers =
      if framed?, do: headers, else: [{"content-length", "#{byte_size(body)}"} | headers]

    head = [
      "#{method} #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]

    sent =
      case sent do
        :all -> body
        :none -> ""
        bytes when is_binary(bytes) -> bytes
      end

    :ok = :gen_tcp.send(client.socket, [head, sent])
    client
  end

  defp send_bytes(client, bytes) do
    :ok = :gen_tcp.send(client.socket, bytes)
    client
  end

  # The next final answer on the connection, past any `100 Continue`: its
  # status, its headers by lower-case name and its body, read to its
  # length within `timeout_ms`.
  defp answer(client, timeout_ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    {status, headers, client} = head(client, deadline)

    if status == 100 do
      answer(client, max(deadline - System.monotonic_time(:millisecond), 0))
    else
      length = String.to_integer(headers["content-length"] || "0")
      {body, client} = take(client, length, deadline)
      {%{status: status, headers: headers, body: body}, client}
    end
  end

  # The listener's informational `100 Continue`, which it sends once it
  # asks for a held request's body: the checks before the body passed.
  defp continued(client) do
    deadline = System.monotonic_time(:millisecond) + 10_000
    {status, _headers, client} = head(client, deadline)
    assert status == 100
    client
  end

  defp head(client, deadline) do
    case :erlang.decode_packet(:http_bin, client.buffer, []) do
      {:ok, {:http_response, _version, status, _reason}, rest} ->
        headers(%{client | buffer: rest}, status, %{}, deadline)

      {:more, _} ->
        head(more(client, deadline), deadline)
    end
  end

  defp headers(client, status, acc, deadline) do
    case :erlang.decode_packet(:httph_bin, client.buffer, []) do
      {:ok, {:http_header, _, name, _, value}, rest} ->
        name = name |> to_string() |> String.downcase()
        headers(%{client | buffer: rest}, status, Map.put(acc, name, value), deadline)

      {:ok, :http_eoh, rest} ->
        {status, acc, %{client | buffer: rest}}

      {:more, _} ->
        headers(more(client, deadline), status, acc, deadline)
    end
  end

  defp take(client, length, _deadline) when byte_size(client.buffer) >= length do
    <<body::binary-size(^length), rest::binary>> = client.buffer
    {body, %{client | buffer: rest}}
  end

  defp take(client, length, deadline), do: take(more(client, deadline), length, deadline)

  defp more(client, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case :gen_tcp.recv(client.socket, 0, left) do
      {:ok, bytes} -> %{client | buffer: client.buffer <> bytes}
      {:error, :timeout} -> flunk("no whole answer within the bound; read: #{client.buffer}")
      {:error, reason} -> flunk("the connection ended before its answer: #{inspect(reason)}")
    end
  end

  defp assert_closed(client) do
    assert client.buffer == ""
    assert {:error, reason} = :gen_tcp.recv(client.socket, 0, 5_000)
    assert reason in [:closed, :econnreset]
  end

  # The answer's status, exact body and connection handling. An open
  # connection's second request is the case's to send.
  defp assert_answer(answer, status, body, connection) do
    assert {answer.status, answer.body} == {status, body}

    case connection do
      :close -> assert answer.headers["connection"] == "close"
      :open -> assert answer.headers["connection"] == nil
    end
  end

  defp assert_refused(client, status, body, connection, timeout_ms \\ 10_000) do
    {answer, client} = answer(client, timeout_ms)
    assert_answer(answer, status, body, connection)
    if connection == :close, do: assert_closed(client)
    {answer, client}
  end

  # A plug called on a connection whose body cannot be read.
  defp unread(plug, opts, path, headers) do
    conn = Plug.Test.conn("POST", path, "")
    conn = Enum.reduce(headers, conn, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
    {Plug.Adapters.Test.Conn, state} = conn.adapter
    conn = %{conn | adapter: {Unread, state}}
    conn = plug.call(conn, plug.init(opts))

    connection =
      case Plug.Conn.get_resp_header(conn, "connection") do
        [] -> nil
        [value] -> value
      end

    %{status: conn.status, body: conn.resp_body, headers: %{"connection" => connection}}
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  # ————— backends —————

  defp backends(context) do
    :ets.delete_all_objects(Service.Nonces)

    clock = start_supervised!({Agent, fn -> 1_000_000 end}, id: :clock)
    now = start_supervised!({Agent, fn -> @instant end}, id: :now)
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :backends)

    owners =
      start_supervised!(
        {Owners,
         boot: @boot,
         supervisor: supervisor,
         clock: fn -> Agent.get(clock, & &1) end,
         stop_grace_ms: 100,
         launcher: Launcher,
         launcher_server: :none}
      )

    opts = [
      owners: owners,
      key: Map.get(context, :key, @key),
      now: fn -> Agent.get(now, & &1) end
    ]

    server =
      start_supervised!(
        Locus.Backends.listener(
          plug: {Service, opts},
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{port: port, clock: clock, now: now, opts: opts}
  end

  defp control_route, do: LB.route(:control)
  defp session_route, do: LB.route(:session)
  defp close_route, do: LB.route(:close)
  defp backends_health_route, do: LB.route(:health)

  defp lb(code), do: ~s({"error":"#{code}","version":9})

  defp seq, do: System.unique_integer([:positive, :monotonic]) + 1_000

  defp status_message do
    {:ok, body} = LB.encode_control(%{type: :status, owners: []})
    body
  end

  defp control_header(ctx, body, opts \\ []) do
    fields = %{
      generation: Keyword.get(opts, :generation, @g),
      seq: Keyword.get_lazy(opts, :seq, &seq/0),
      cyfr_boot: @cyfr_boot,
      boot: Keyword.get(opts, :boot, @boot),
      ts: Keyword.get_lazy(opts, :ts, fn -> Agent.get(ctx.now, & &1) end)
    }

    {:ok, header} =
      LB.control_header(LB.control_key(Keyword.get(opts, :key, @key)), fields, body)

    header
  end

  defp sync!(ctx) do
    owner = %{athanor: @athanor, server: @server}

    {:ok, sealed} =
      LB.seal(
        LB.seal_key(@key),
        Map.merge(owner, %{generation: @g, epoch: @e}),
        @boot,
        Jason.encode!(%{"fetch" => %{}})
      )

    message = %{
      type: :sync,
      owner: owner,
      e: @e,
      lease_ms: @lease_ms,
      idle_ms: 600_000,
      programs: [
        %{
          name: "fetch",
          command: "exec cat",
          env_names: [],
          home: :scratch,
          home_max_bytes: nil
        }
      ],
      sealed: sealed
    }

    {:ok, body} = LB.encode_control(message)

    client =
      ctx.port
      |> connect()
      |> send_request("POST", control_route(), [{"x-cyfr-auth", control_header(ctx, body)}], body)

    {answer, _client} = answer(client)
    assert answer.status == 200, answer.body
    :ok
  end

  # An open of the synced program, under a key of its own.
  defp open_body do
    {:ok, body} =
      LB.encode_session(%{
        type: :open,
        owner: %{athanor: @athanor, server: @server},
        e: @e,
        program: "fetch",
        home_id: nil,
        key: "k#{System.unique_integer([:positive])}",
        mode: :run,
        lifetime: LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16)),
        argv: []
      })

    body
  end

  defp invoke_header(ctx, body, opts \\ []) do
    owner = %{
      athanor: @athanor,
      server: Keyword.get(opts, :server, @server),
      generation: @g,
      epoch: Keyword.get(opts, :epoch, @e)
    }

    {:ok, owner_key} = LB.owner_key(Keyword.get(opts, :key, @key), owner)

    fields =
      Map.merge(owner, %{
        boot: Keyword.get(opts, :boot, @boot),
        ts: Keyword.get_lazy(opts, :ts, fn -> Agent.get(ctx.now, & &1) end),
        nonce: Keyword.get_lazy(opts, :nonce, &nonce/0)
      })

    {:ok, header} = LB.invoke_header(owner_key, fields, body)
    header
  end

  defp assert_backends_health_answered(client) do
    client = send_request(client, "POST", backends_health_route(), [], LB.health_body())
    {answer, client} = answer(client)
    assert answer.status == 200
    assert answer.headers["x-cyfr-boot"] == @boot
    client
  end

  describe "the backends service's control route" do
    setup context, do: {:ok, backends(context)}

    test "C1: a method or path that is no operation is bad_request, naming the lifetime", ctx do
      for {method, path} <- [{"GET", control_route()}, {"POST", "/locus/v1/backends/nope"}] do
        client = ctx.port |> connect() |> send_request(method, path, [], "")
        {answer, _client} = assert_refused(client, 400, lb(:bad_request), :close)
        assert answer.headers["x-cyfr-boot"] == @boot
      end
    end

    test "C3: a header that does not verify is unauthorized, answered before the body", ctx do
      body = status_message()
      header = control_header(ctx, body)
      [_, mac] = String.split(header, " mac=")
      "v1 " <> rest = header
      stale = control_header(ctx, body, ts: @instant - LB.window_ms() - 1)
      other_key = control_header(ctx, body, key: :crypto.strong_rand_bytes(32))

      for headers <- [
            [],
            [{"x-cyfr-auth", header}, {"x-cyfr-auth", header}],
            [{"x-cyfr-auth", other_key}],
            [{"x-cyfr-auth", invoke_header(ctx, body)}],
            [{"x-cyfr-auth", String.replace(header, mac, String.reverse(mac))}],
            [{"x-cyfr-auth", "v2 " <> rest}],
            [{"x-cyfr-auth", stale}]
          ] do
        client =
          ctx.port |> connect() |> send_request("POST", control_route(), headers, body, :none)

        assert_refused(client, 401, lb(:unauthorized), :close, @unread_ms)
      end
    end

    test "C4: a header naming neither this lifetime nor none is stale_boot", ctx do
      body = status_message()
      header = control_header(ctx, body, boot: "bb_" <> String.duplicate("0", 32))

      client =
        ctx.port
        |> connect()
        |> send_request("POST", control_route(), [{"x-cyfr-auth", header}], body, :none)

      assert_refused(client, 409, lb(:stale_boot), :close, @unread_ms)
    end

    test "C5: an applied header again is stale_control", ctx do
      body = status_message()
      header = control_header(ctx, body)

      client =
        ctx.port
        |> connect()
        |> send_request("POST", control_route(), [{"x-cyfr-auth", header}], body)

      {answer, _client} = answer(client)
      assert answer.status == 200

      client =
        ctx.port
        |> connect()
        |> send_request("POST", control_route(), [{"x-cyfr-auth", header}], body, :none)

      assert_refused(client, 409, lb(:stale_control), :close, @unread_ms)
    end

    test "C6: a body past its bound, declared or chunked, is too_large", ctx do
      max = LB.max_control_bytes()
      body = status_message()

      client =
        ctx.port
        |> connect()
        |> send_request(
          "POST",
          control_route(),
          [{"content-length", "#{max + 1}"}, {"x-cyfr-auth", control_header(ctx, body)}],
          "",
          :none
        )

      assert_refused(client, 413, lb(:too_large), :close, @unread_ms)

      over = String.duplicate(" ", max + 1)

      client =
        ctx.port
        |> connect()
        |> send_request(
          "POST",
          control_route(),
          [{"transfer-encoding", "chunked"}, {"x-cyfr-auth", control_header(ctx, over)}],
          "",
          :none
        )
        |> send_bytes([Integer.to_string(max + 1, 16), "\r\n", over, "\r\n0\r\n\r\n"])

      assert_refused(client, 413, lb(:too_large), :close)
    end

    test "C7: a body that cannot be read is bad_request", ctx do
      body = status_message()

      answer =
        unread(Service, ctx.opts, control_route(), [{"x-cyfr-auth", control_header(ctx, body)}])

      assert_answer(answer, 400, lb(:bad_request), :close)
    end

    test "C8: a body other than the hashed one is unauthorized, the connection kept", ctx do
      body = status_message()

      client =
        ctx.port
        |> connect()
        |> send_request(
          "POST",
          control_route(),
          [{"x-cyfr-auth", control_header(ctx, body)}],
          body <> " "
        )

      {_answer, client} = assert_refused(client, 401, lb(:unauthorized), :open)
      assert_backends_health_answered(client)
    end

    test "C9: a body at another version is version", ctx do
      body = ~s({"owners":[],"type":"status","version":1})

      client =
        ctx.port
        |> connect()
        |> send_request(
          "POST",
          control_route(),
          [{"x-cyfr-auth", control_header(ctx, body)}],
          body
        )

      {_answer, client} = assert_refused(client, 409, lb(:version), :open)
      assert_backends_health_answered(client)
    end

    test "C10: a message naming the other lifetime than its type does is stale_boot", ctx do
      {:ok, hello} = LB.encode_control(%{type: :hello, g: @g, cyfr_boot: @cyfr_boot})

      for {body, boot} <- [{status_message(), "-"}, {hello, @boot}] do
        client =
          ctx.port
          |> connect()
          |> send_request(
            "POST",
            control_route(),
            [{"x-cyfr-auth", control_header(ctx, body, boot: boot)}],
            body
          )

        {_answer, client} = assert_refused(client, 409, lb(:stale_boot), :open)
        assert_backends_health_answered(client)
      end
    end
  end

  describe "the backends service without a key" do
    @describetag key: nil
    setup context, do: {:ok, backends(context)}

    test "C2: a control message is unauthorized before its header is read", ctx do
      body = status_message()

      client =
        ctx.port
        |> connect()
        |> send_request(
          "POST",
          control_route(),
          [{"x-cyfr-auth", control_header(ctx, body)}],
          body,
          :none
        )

      assert_refused(client, 401, lb(:unauthorized), :close, @unread_ms)
    end

    test "S2: a session message is unauthorized before its header is read", ctx do
      body = open_body()
      headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]

      client =
        ctx.port |> connect() |> send_request("POST", session_route(), headers, body, :none)

      assert_refused(client, 401, lb(:unauthorized), :close, @unread_ms)
    end
  end

  describe "the backends service's session route" do
    setup context do
      ctx = backends(context)
      :ok = sync!(ctx)
      {:ok, ctx}
    end

    test "S1: a method other than POST is bad_request", ctx do
      client = ctx.port |> connect() |> send_request("GET", session_route(), [], "")
      assert_refused(client, 400, lb(:bad_request), :close)
    end

    test "S3: a header that does not verify is unauthorized, answered before the body", ctx do
      body = open_body()
      header = invoke_header(ctx, body)
      "v1 " <> rest = header

      for auth <- [
            [],
            [{"x-cyfr-auth", control_header(ctx, body)}],
            [{"x-cyfr-auth", invoke_header(ctx, body, key: :binary.copy(<<7>>, 32))}],
            [{"x-cyfr-auth", "v2 " <> rest}],
            [{"x-cyfr-auth", invoke_header(ctx, body, ts: @instant - LB.window_ms() - 1)}]
          ] do
        client =
          ctx.port |> connect() |> send_request("POST", session_route(), auth, body, :none)

        assert_refused(client, 401, lb(:unauthorized), :close, @unread_ms)
      end
    end

    test "S4: a session message naming another lifetime is stale_boot", ctx do
      body = open_body()
      header = invoke_header(ctx, body, boot: "bb_" <> String.duplicate("0", 32))

      client =
        ctx.port
        |> connect()
        |> send_request("POST", session_route(), [{"x-cyfr-auth", header}], body, :none)

      assert_refused(client, 409, lb(:stale_boot), :close, @unread_ms)
    end

    test "S5: an owner the message does not reach is refused with its code", ctx do
      body = open_body()
      other = "mcp_01a09fee-1b2c-7d3e-8f40-5a6b7c8d9e0f"

      for {opts, code} <- [
            {[server: other], :unknown_owner},
            {[epoch: @e - 1], :stale_epoch},
            {[epoch: @e + 1], :epoch_ahead}
          ] do
        headers = [{"x-cyfr-auth", invoke_header(ctx, body, opts)}]

        client =
          ctx.port |> connect() |> send_request("POST", session_route(), headers, body, :none)

        assert_refused(client, 409, lb(code), :close, @unread_ms)
      end

      Agent.update(ctx.clock, &(&1 + @lease_ms))
      headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]

      client =
        ctx.port |> connect() |> send_request("POST", session_route(), headers, body, :none)

      assert_refused(client, 409, lb(:lapsed), :close, @unread_ms)
    end

    test "S6: a recorded nonce is replay, and an owner at its nonce cap nonce_cache_full", ctx do
      body = open_body()
      headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]

      {answer, _client} =
        ctx.port |> connect() |> send_request("POST", session_route(), headers, body) |> answer()

      assert answer.status == 200, answer.body

      client =
        ctx.port |> connect() |> send_request("POST", session_route(), headers, body, :none)

      assert_refused(client, 409, lb(:replay), :close, @unread_ms)

      live = System.system_time(:millisecond) * 2

      rows =
        for i <- 1..LB.max_nonces(), do: {{@athanor, @server, @g, @e, "held_#{i}"}, live}

      true = :ets.insert(Service.Nonces, rows)

      headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]

      client =
        ctx.port |> connect() |> send_request("POST", session_route(), headers, body, :none)

      assert_refused(client, 503, lb(:nonce_cache_full), :close, @unread_ms)
    end

    test "S7: a body past its bound, declared or chunked, is too_large", ctx do
      max = LB.max_session_bytes()
      body = open_body()

      headers = [{"content-length", "#{max + 1}"}, {"x-cyfr-auth", invoke_header(ctx, body)}]
      client = ctx.port |> connect() |> send_request("POST", session_route(), headers, "", :none)
      assert_refused(client, 413, lb(:too_large), :close, @unread_ms)

      over = String.duplicate(" ", max + 1)
      headers = [{"transfer-encoding", "chunked"}, {"x-cyfr-auth", invoke_header(ctx, over)}]

      client =
        ctx.port
        |> connect()
        |> send_request("POST", session_route(), headers, "", :none)
        |> send_bytes([Integer.to_string(max + 1, 16), "\r\n", over, "\r\n0\r\n\r\n"])

      assert_refused(client, 413, lb(:too_large), :close)
    end

    test "S8: a body that cannot be read is bad_request", ctx do
      body = open_body()
      headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]
      answer = unread(Service, ctx.opts, session_route(), headers)
      assert_answer(answer, 400, lb(:bad_request), :close)
    end

    test "S9: a nonce is recorded only once its body was the one signed", ctx do
      body = open_body()
      headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]

      client =
        ctx.port |> connect() |> send_request("POST", session_route(), headers, body <> " ")

      {_answer, client} = assert_refused(client, 401, lb(:unauthorized), :open)

      client = send_request(client, "POST", session_route(), headers, body)
      {answer, client} = answer(client)
      assert answer.status == 200
      assert answer.headers["connection"] == nil

      client = send_request(client, "POST", session_route(), headers, body)
      assert_refused(client, 409, lb(:replay), :close)
    end

    test "S10: an owner whose lease passes while its body arrives is lapsed", ctx do
      body = open_body()
      headers = [{"expect", "100-continue"}, {"x-cyfr-auth", invoke_header(ctx, body)}]

      client =
        ctx.port
        |> connect()
        |> send_request("POST", session_route(), headers, body, :none)
        |> continued()

      Agent.update(ctx.clock, &(&1 + @lease_ms))
      client = send_bytes(client, body)
      {_answer, client} = assert_refused(client, 409, lb(:lapsed), :open)
      assert_backends_health_answered(client)
    end

    test "S11: a body that is no session message is bad_request", ctx do
      client =
        Enum.reduce(["{nope", "[]", status_message()], connect(ctx.port), fn body, client ->
          headers = [{"x-cyfr-auth", invoke_header(ctx, body)}]
          client = send_request(client, "POST", session_route(), headers, body)
          {_answer, client} = assert_refused(client, 400, lb(:bad_request), :open)
          client
        end)

      assert_backends_health_answered(client)
    end

    test "CL: a close is refused before its body as a session message is, its owner apart", ctx do
      {:ok, body} =
        LB.encode_close(%{
          owner: %{athanor: @athanor, server: @server},
          e: @e,
          program: "fetch",
          home_id: nil,
          key: "never-opened",
          mode: :run,
          lifetime: LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
        })

      signed = fn opts -> [{"x-cyfr-auth", invoke_header(ctx, body, opts)}] end

      for {headers, status, code} <- [
            {[], 401, :unauthorized},
            {signed.(key: :binary.copy(<<7>>, 32)), 401, :unauthorized},
            {signed.(boot: "bb_" <> String.duplicate("0", 32)), 409, :stale_boot},
            {[{"content-length", "#{LB.max_control_bytes() + 1}"} | signed.([])], 413, :too_large}
          ] do
        sent = if code == :too_large, do: "", else: body

        client =
          ctx.port |> connect() |> send_request("POST", close_route(), headers, sent, :none)

        assert_refused(client, status, lb(code), :close, @unread_ms)
      end

      # No owner runs at that version, and the close asks for none.
      Agent.update(ctx.clock, &(&1 + @lease_ms))
      client = ctx.port |> connect() |> send_request("POST", close_route(), signed.([]), body)
      {answer, _client} = answer(client)
      assert answer.status == 200, answer.body
    end

    test "SH: health past its bound, at another version or none, or with a field it lacks",
         ctx do
      over = String.duplicate(" ", 4_097)

      client =
        ctx.port |> connect() |> send_request("POST", backends_health_route(), [], over, :none)

      assert_refused(client, 413, lb(:too_large), :close, @unread_ms)

      for {body, status, code} <- [
            {~s({"version":2}), 409, :version},
            {~s({}), 409, :version},
            {~s({"version":9,"x":1}), 400, :bad_request}
          ] do
        client = ctx.port |> connect() |> send_request("POST", backends_health_route(), [], body)
        {_answer, client} = assert_refused(client, status, lb(code), :open)
        assert_backends_health_answered(client)
      end
    end
  end

  # ————— the shared checks —————

  defp posted(body, headers \\ []) do
    Enum.reduce(headers, Plug.Test.conn("POST", "/", body), fn {name, value}, conn ->
      Plug.Conn.put_req_header(conn, name, value)
    end)
  end

  describe "Locus.Listener" do
    test "the auth header is the request's one x-cyfr-auth header" do
      assert Listener.auth_header(posted("")) == :error
      assert Listener.auth_header(posted("", [{"x-cyfr-auth", "v1 a"}])) == {:ok, "v1 a"}

      two = %{posted("") | req_headers: [{"x-cyfr-auth", "v1 a"}, {"x-cyfr-auth", "v1 b"}]}
      assert Listener.auth_header(two) == :error
    end

    test "a body within its bound is read whole" do
      assert {:ok, "0123456789", _conn} = Listener.read_bounded(posted("0123456789"), 10, true)

      conn = posted("0123456789", [{"content-length", "10"}])
      assert {:ok, "0123456789", _conn} = Listener.read_bounded(conn, 10, true)
    end

    test "a declared length past the bound is refused before a byte is read" do
      conn = posted("0123456789a", [{"content-length", "11"}])
      assert {:too_large, conn, {:declared, 11}} = Listener.read_bounded(conn, 10, true)

      # Every byte is still there to be read.
      assert {:ok, "0123456789a", _conn} = Plug.Conn.read_body(conn)
    end

    test "a body past the bound as it is read is too large, declared or not" do
      for {headers, declared?} <- [{[{"content-length", "11"}], false}, {[], true}] do
        conn = posted("0123456789a", headers)
        assert {:too_large, conn, :read} = Listener.read_bounded(conn, 10, declared?)

        # Read up to the bound, and no further.
        assert {:ok, "a", _conn} = Plug.Conn.read_body(conn)
      end
    end

    test "a body that cannot be read is unread" do
      conn = posted("")
      {Plug.Adapters.Test.Conn, state} = conn.adapter
      conn = %{conn | adapter: {Unread, state}}
      assert {:unread, ^conn} = Listener.read_bounded(conn, 10, true)
    end

    test "the clock is the plug's own when it was given one, the system's otherwise" do
      given = Plug.Conn.assign(posted(""), :service_opts, now: fn -> 42 end)
      assert Listener.now(given) == 42

      before = System.system_time(:millisecond)
      read = Listener.now(Plug.Conn.assign(posted(""), :service_opts, []))
      assert read >= before and read <= System.system_time(:millisecond)
    end
  end
end
