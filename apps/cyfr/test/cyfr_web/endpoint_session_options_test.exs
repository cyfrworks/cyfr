# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.EndpointSessionOptionsTest do
  @moduledoc """
  The session cookie, `_cyfr_key`, the one cookie this server sets, as a
  browser gets it on each way in: the product's endpoint behind each of
  its listeners (`CyfrWeb.Ingress`), asked over a socket. It is `HttpOnly`
  and `SameSite=Lax` on all of them, and `Secure` but at the private
  address, whose pages come over plain http on this machine and where
  WebKit keeps no `Secure` cookie. No build or setting decides it.
  """

  use ExUnit.Case, async: false

  setup tags do
    # The sign-in page's request is served on the listener's own process.
    Cyfr.Test.Sandbox.setup!(tags)
    instance = Arca.Test.SuiteBoot.instance()
    # Every route reaches the suite's CYFR: which host reaches one is
    # `CyfrWeb.IngressInstanceTest`'s.
    CyfrWeb.ServedInstance.serve(acquire: fn _route, _served -> {:ok, instance} end)
    {:ok, host: URI.parse(Sanctum.private_address(instance)).host}
  end

  # The product's endpoint on the listener `ingress`, as its adapter starts
  # it: the port it took.
  defp listen!(ingress) do
    server =
      start_supervised!(
        {Bandit,
         plug: {CyfrWeb.Ingress, {ingress, CyfrWeb.Endpoint, CyfrWeb.Endpoint}},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: ingress
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  # The session cookies the sign-in page at `host` sets, attributes and all.
  defp cookies(port, host, headers \\ []) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)

    head =
      for {name, value} <- [{"host", host}, {"connection", "close"} | headers],
          into: "",
          do: "#{name}: #{value}\r\n"

    :ok = :gen_tcp.send(socket, "GET /login HTTP/1.1\r\n#{head}\r\n")
    [head | _body] = socket |> read("") |> String.split("\r\n\r\n", parts: 2)

    for line <- String.split(head, "\r\n"),
        [name, "_cyfr_key=" <> _ = cookie] <- [String.split(line, ": ", parts: 2)],
        String.downcase(name) == "set-cookie",
        do: cookie |> String.split("; ") |> tl() |> Enum.map(&String.downcase/1)
  end

  defp read(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read(socket, acc <> bytes)
      {:error, :closed} -> acc
    end
  end

  defp secure?(attributes) do
    assert "httponly" in attributes
    assert "samesite=lax" in attributes
    "secure" in attributes
  end

  # What a caller may say of the scheme it used, none of which is read.
  @said [
    [],
    [{"x-forwarded-proto", "https"}, {"forwarded", "proto=https"}, {"x-forwarded-ssl", "on"}],
    [{"x-forwarded-proto", "http"}, {"forwarded", "proto=http"}, {"x-cyfr-ingress", "loopback"}],
    [{"x-cyfr-ingress", "proxy"}]
  ]

  test "the session is the cookie's own, signed, and held by no server" do
    assert Keyword.fetch!(CyfrWeb.Endpoint.session_options(), :store) == :cookie
  end

  test "at the private address, over plain http, the cookie carries no Secure mark", %{host: host} do
    port = listen!(:loopback)

    for said <- @said, host <- [host, host <> ":4000", String.upcase(host)] do
      assert [attributes] = cookies(port, host, said)
      refute secure?(attributes), "#{host} #{inspect(said)}"
    end
  end

  test "behind a proxy, which speaks https to the browser, it is Secure", %{host: host} do
    port = listen!(:proxy)

    for said <- @said, host <- ["cyfr.example.com", "cyfr.example.com:8443", host] do
      assert [attributes] = cookies(port, host, said)
      assert secure?(attributes), "#{host} #{inspect(said)}"
    end
  end

  test "to the CYFR app, over the link, it is Secure", %{host: host} do
    instance = Arca.Test.SuiteBoot.instance()
    peer = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    # No person is set up here, so any peer is served the sign-in page.
    assert Sanctum.Link.reach(instance, peer) == :provisional
    port = listen!(:tunnel)
    assert [attributes] = cookies(port, host, [{"x-cyfr-link-peer", peer}])
    assert secure?(attributes)
  end

  # The private address alone gives the mark up: a page that reached the
  # loopback listener under another name is sent there before its session
  # is read, and what does answer there keeps the mark.
  test "on the loopback listener under another name, no cookie goes without the mark" do
    port = listen!(:loopback)

    for host <- ["localhost:4000", "127.0.0.1:4000", "cyfr.example.com"],
        attributes <- cookies(port, host),
        do: assert(secure?(attributes), host)
  end
end
