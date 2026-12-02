# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.MCPOriginTest do
  @moduledoc """
  The MCP Origin check: an origin is allowed when it is the address of
  the listener that accepted the request, the private address on the
  loopback listener and the browser address on the proxy listener, or one
  of `CYFR_MCP_ALLOWED_ORIGINS`'s extras.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias CyfrWeb.Plugs.MCPOrigin

  @browser "https://cyfr.tail1a2b3c.ts.net"
  @link Path.expand("../../../../../tests/fixtures/link.json", __DIR__)

  setup do
    Prima.Test.Env.put_app_env(:sanctum, :browser_address, @browser)
    :ok
  end

  defp call(origin, entry \\ :loopback) do
    conn =
      CyfrWeb.Ingress.put_instance(
        Plug.Test.conn(:post, "/mcp", "{}"),
        Arca.Test.SuiteBoot.instance()
      )

    conn = if entry, do: Sanctum.ClientIp.put_ingress(conn, entry), else: conn
    conn = if origin, do: Plug.Conn.put_req_header(conn, "origin", origin), else: conn
    MCPOrigin.call(conn, MCPOrigin.init([]))
  end

  test "passes through when no Origin header is present" do
    conn = call(nil)
    refute conn.halted
    assert conn.status == nil
  end

  test "the loopback listener allows the private address alone" do
    refute call(Sanctum.private_address(Arca.Test.SuiteBoot.instance()), :loopback).halted

    for origin <- [
          @browser,
          "http://localhost:4002",
          "http://127.0.0.1:4002",
          "http://h-aaaaaaaaaaaaaaaa.localhost:4002",
          "https://evil.example"
        ] do
      assert call(origin, :loopback).status == 403, origin
    end
  end

  # A browser serialises an http origin on port 80 with no port, and the
  # private address the boot resolves for port 80 is that origin.
  test "the loopback listener on port 80 allows the origin its page sends" do
    %{"public" => public} = hd(Jason.decode!(File.read!(@link))["names"])
    assert {:ok, private} = Cyfr.RuntimeConfig.resolve_link(public, 80, true)
    Prima.Test.Env.put_app_env(:sanctum, :private_address, private)

    origin = "http://" <> URI.parse(private).host
    refute call(origin, :loopback).halted
    assert call(origin <> ":80", :loopback).status == 403
  end

  test "the proxy listener allows the browser address alone" do
    refute call(@browser, :proxy).halted

    for origin <- [
          Sanctum.private_address(Arca.Test.SuiteBoot.instance()),
          "http://cyfr.tail1a2b3c.ts.net",
          @browser <> ":8443"
        ] do
      assert call(origin, :proxy).status == 403, origin
    end
  end

  test "a request no listener tagged allows no origin but the extras" do
    for origin <- [Sanctum.private_address(Arca.Test.SuiteBoot.instance()), @browser] do
      assert call(origin, nil).status == 403, origin
    end
  end

  test "the extras are allowed at either entry, a localhost one on any port" do
    Prima.Test.Env.put_app_env(:cyfr, :mcp_extra_origins, [
      "https://tool.example",
      "http://localhost"
    ])

    for entry <- [:loopback, :proxy] do
      refute call("https://tool.example", entry).halted
      refute call("http://localhost:5173", entry).halted
      assert call("https://evil.example.com", entry).halted
    end
  end

  # A client writes the Origin: the warning takes it quoted, at most 200
  # bytes of it and well formed, and a flood of them writes a few lines a
  # minute, as a refused socket upgrade's line does (CyfrWeb.Ingress).
  test "a rejected origin is logged quoted, cut to 200 bytes, a few lines a minute at most" do
    key = {CyfrWeb.Ingress, :origin_refused, {:mcp, :proxy}}
    table = Prima.RateLimiter.table_name()
    on_exit(fn -> :ets.delete(table, key) end)

    for origin <- [
          "https://a.example/" <> String.duplicate("\u0301", 3_000),
          "https://a.example/\n" <> String.duplicate(<<0xFF, 0xFE>>, 300)
        ] do
      :ets.delete(table, key)
      log = capture_log(fn -> assert call(origin, :proxy).status == 403 end)

      assert [_, logged] = Regex.run(~r/\[MCP Origin\] Rejected origin: (".*")$/sum, log)
      assert String.valid?(log)
      {quoted, _} = Code.eval_string(logged)
      assert String.starts_with?(quoted, "https://a.example/")
      assert byte_size(String.replace(quoted, "\uFFFD", "")) <= 200
    end

    :ets.delete(table, key)

    flood =
      capture_log(fn ->
        for _ <- 1..20, do: assert(call("https://evil.example", :proxy).status == 403)
      end)

    assert length(Regex.scan(~r/\[MCP Origin\] Rejected origin: "https:\/\/evil.example"/, flood)) ==
             5
  end
end
