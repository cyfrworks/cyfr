# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.EgressTest do
  @moduledoc """
  The control plane's outbound arm over `Sanctum.Network.pin/2`.

  Runtime resolution and policy are covered by `Sanctum.NetworkTest`;
  the shared contract's pure address decisions have their own suite. What is here is that the transport refuses
  BEFORE it connects — a refused destination must never reach `Req` — and
  that the streaming ceiling it hands the collector behaves on a real
  `Req.Response`, which is why these cases sit in the app that has `req`.

  Each request has a connection of its own: one answers while many others
  hold a long poll, and requests to many hosts or many to one leave
  nothing behind, a closed connection's wait included.
  """
  use ExUnit.Case, async: true

  alias Sanctum.Egress
  alias Sanctum.Test.Resolver

  @resolver [resolver: Resolver]
  @loopback [resolver: Sanctum.EgressTest.LoopbackResolver, private_policy: :allow_all]

  defmodule RebindingResolver do
    def getaddr(~c"rebind.test", :inet) do
      calls = Process.get({__MODULE__, :calls}, 0)
      Process.put({__MODULE__, :calls}, calls + 1)
      {:ok, if(calls == 0, do: {127, 0, 0, 1}, else: {169, 254, 169, 254})}
    end
  end

  # Every name is this machine's loopback, where the stand-in listens.
  defmodule LoopbackResolver do
    def getaddr(_name, :inet), do: {:ok, {127, 0, 0, 1}}
  end

  test "a request answers while 60 others each hold a long poll" do
    port = stand_in()
    url = "http://127.0.0.1:#{port}"
    opts = [private_policy: :allow_all, receive_timeout: 30_000]

    polls =
      for _ <- 1..60 do
        Task.async(fn -> Egress.pinned_request(:post, url <> "/hold", [], "{}", opts) end)
      end

    held =
      for n <- 1..60 do
        assert_receive {:held, handler}, 5_000, "only #{n - 1} of 60 long polls reached it"
        handler
      end

    assert {:ok, 200, _headers, "answered"} =
             Egress.pinned_request(:post, url <> "/answer", [], "{}", opts)

    Enum.each(held, &send(&1, :release))

    for poll <- polls do
      assert {:ok, 200, _headers, "released"} = Task.await(poll, 5_000)
    end
  end

  test "requests to many hosts leave nothing behind for any of them" do
    port = stand_in()
    ports = own_ports()

    for n <- 1..20 do
      url = "http://host-#{n}.test:#{port}/answer"

      assert {:ok, 200, _headers, "answered"} =
               Egress.pinned_request(:get, url, [], nil, @loopback)

      assert_receive {:client_closed, _reason},
                     5_000,
                     "the connection to host-#{n}.test stayed open"

      refute Process.whereis(req_pool(url)), "a pool was left for host-#{n}.test"
    end

    assert own_ports() == ports
  end

  test "300 requests to one address leave no socket on this side" do
    port = stand_in()

    for _ <- 1..300 do
      assert {:ok, 200, _headers, "answered"} =
               Egress.pinned_request(:get, "http://churn.test:#{port}/answer", [], nil, @loopback)

      assert_receive {:client_closed, _reason}, 5_000
    end

    assert sockets_to(port) == []
  end

  test "a trailer section after an empty body leaves the answer's head" do
    port = stand_in()

    assert {:ok, 200, headers, ""} =
             Egress.pinned_request(:get, "http://127.0.0.1:#{port}/trailers", [], nil,
               private_policy: :allow_all
             )

    assert {"trailer", "x-tail"} in headers
    refute {"x-tail", "yes"} in headers
  end

  # The ports this test's process holds: a connection the transport left
  # open would be one.
  defp own_ports,
    do: Enum.count(:erlang.ports(), &(Port.info(&1, :connected) == {:connected, self()}))

  # The name of the pool Req's own adapter starts for the connect options
  # `url` is pinned with (`Req.Finch.pool_name/1`).
  defp req_pool(url) do
    {:ok, %{req_opts: opts}} = Sanctum.Network.pin(url, @loopback)

    [connect_options: Keyword.fetch!(opts, :connect_options)]
    |> Req.Finch.pool_options()
    |> Req.Finch.pool_name()
  end

  # This machine's TCP sockets, in any state, whose far end is the
  # stand-in's port: a connection this side closed first stays one, in
  # TIME_WAIT, for a minute.
  defp sockets_to(port) do
    far = ":" <> String.upcase(Integer.to_string(port, 16) |> String.pad_leading(4, "0"))

    "/proc/net/tcp"
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.drop(1)
    |> Enum.map(&String.split/1)
    |> Enum.filter(fn [_sl, _local, remote, _state | _] -> String.ends_with?(remote, far) end)
    |> Enum.map(fn [_sl, _local, _remote, state | _] -> state end)
  end

  # A stand-in backends service, listening until the test ends. Each connection is
  # served by a process of its own, request after request: a `/hold` is
  # told to the test and answered once released, a `/trailers` is answered
  # with an empty chunked body and a trailer section, anything else at
  # once; when the client closes the connection, the test is told.
  defp stand_in do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 128])

    {:ok, {_, port}} = :inet.sockname(listener)
    caller = self()
    spawn(fn -> accept(listener, caller) end)
    port
  end

  # Until the listener closes with the test.
  defp accept(listener, caller) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      handler = spawn(fn -> receive(do: ({:socket, socket} -> serve(socket, caller, ""))) end)
      :ok = :gen_tcp.controlling_process(socket, handler)
      send(handler, {:socket, socket})
      accept(listener, caller)
    end
  end

  defp serve(socket, caller, read) do
    case String.split(read, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        rest = skip_body(socket, rest, content_length(head))
        :ok = :gen_tcp.send(socket, answer(head, caller))
        serve(socket, caller, rest)

      [_partial] ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, more} -> serve(socket, caller, read <> more)
          {:error, reason} -> send(caller, {:client_closed, reason})
        end
    end
  end

  defp answer("POST /hold" <> _, caller) do
    send(caller, {:held, self()})
    receive(do: (:release -> plain("released")))
  end

  defp answer("GET /trailers" <> _, _caller),
    do:
      "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ntrailer: x-tail\r\n\r\n" <>
        "0\r\nx-tail: yes\r\n\r\n"

  defp answer(_head, _caller), do: plain("answered")

  defp plain(body), do: "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <> body

  defp content_length(head) do
    case Regex.run(~r/^content-length: *(\d+)/im, head, capture: :all_but_first) do
      [length] -> String.to_integer(length)
      nil -> 0
    end
  end

  defp skip_body(_socket, read, length) when byte_size(read) >= length,
    do: binary_part(read, length, byte_size(read) - length)

  defp skip_body(socket, read, length) do
    {:ok, more} = :gen_tcp.recv(socket, 0)
    skip_body(socket, read <> more, length)
  end

  test "the connection uses one resolution and returns redirects without forwarding credentials" do
    response =
      "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

    with_server(response, fn port ->
      assert {:ok, 302, headers, ""} =
               Egress.pinned_request(
                 :get,
                 "http://rebind.test:#{port}/start",
                 [{"authorization", "Bearer fixture-token"}],
                 nil,
                 resolver: RebindingResolver,
                 private_policy: :allow_all
               )

      assert {"location", "http://169.254.169.254/"} in headers
      assert Process.get({RebindingResolver, :calls}) == 1
      assert_receive {:request, request}
      assert String.downcase(request) =~ "host: rebind.test:#{port}"
      assert String.downcase(request) =~ "authorization: bearer fixture-token"
    end)
  end

  test "the HTTP response is bounded during collection" do
    response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\n12345"

    with_server(response, fn port ->
      assert {:error, {:response_too_large, 5, 4}} =
               Egress.pinned_request(:get, "http://127.0.0.1:#{port}/", [], nil,
                 private_policy: :allow_all,
                 max_response_bytes: 4
               )
    end)
  end

  defp with_server(response, run) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)
    caller = self()

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)

        try do
          {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
          send(caller, {:request, request})
          :ok = :gen_tcp.send(socket, response)
        after
          :gen_tcp.close(socket)
        end
      end)

    try do
      run.(port)
      Task.await(server, 5_000)
    after
      Task.shutdown(server, :brutal_kill)
      :gen_tcp.close(listener)
    end
  end

  describe "pinned_request/5 SSRF + DNS-rebinding guard" do
    # The security contract: a private or metadata resolution is rejected BEFORE
    # any connection, and the connection (when allowed) targets the validated IP
    # — so there is no second DNS resolution to rebind.
    # Each refusal keeps its type, which a caller matches; the sentence is
    # for a person.
    test "blocks loopback before connecting" do
      assert {:error, {:refused, :private_ip_blocked, msg}} =
               Egress.pinned_request(:get, "http://127.0.0.1/")

      assert msg =~ "private IP"
    end

    test "always blocks the metadata endpoint" do
      assert {:error, {:refused, :private_ip_blocked, msg}} =
               Egress.pinned_request(:get, "http://169.254.169.254/latest/meta-data/", [], nil,
                 private_policy: :allow_all
               )

      assert msg =~ "metadata IP"
    end

    test "rejects non-http(s) schemes" do
      assert {:error, {:refused, :invalid_url, msg}} =
               Egress.pinned_request(:get, "file:///etc/passwd")

      assert msg =~ "blocked URL scheme"
    end

    test "returns a DNS error for an unresolvable host" do
      assert {:error, {:refused, :dns_error, msg}} =
               Egress.pinned_request(:get, "https://nonexistent.test/", [], nil, @resolver)

      assert msg == "DNS resolution failed for nonexistent.test: non-existing domain"
    end
  end

  describe "Prima.BoundedBody on the pinned transport's Req.Response" do
    test "collects into a Req.Response and halts past the ceiling" do
      collector = Prima.BoundedBody.collector(4)

      {:cont, {_req, resp}} = collector.({:data, "1234"}, {:req, %Req.Response{}})
      assert Prima.BoundedBody.read(resp, 4) == {:ok, "1234"}

      {:halt, {_req, resp}} = collector.({:data, "5"}, {:req, resp})
      assert Prima.BoundedBody.read(resp, 4) == {:error, {:response_too_large, 5, 4}}
    end
  end
end
