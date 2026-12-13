# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.RawBodyReaderTest do
  use ExUnit.Case, async: true

  alias CyfrWeb.Plugs.RawBodyReader

  defp build_conn(method, path, body) do
    Plug.Test.conn(method, path, body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
  end

  test "caches raw body in conn.assigns[:raw_body] for /hooks/* paths" do
    body = ~s({"x":1})
    conn = build_conn(:post, "/hooks/wh_abc123", body)

    {:ok, returned, conn} = RawBodyReader.read_body(conn, [])

    assert returned == body
    assert conn.assigns[:raw_body] == body
  end

  test "does NOT cache raw body for /mcp" do
    conn = build_conn(:post, "/mcp", ~s({"jsonrpc":"2.0"}))

    {:ok, _body, conn} = RawBodyReader.read_body(conn, [])

    refute Map.has_key?(conn.assigns, :raw_body)
  end

  test "does NOT cache raw body for /t/* (tinctures)" do
    conn = build_conn(:post, "/t/home/local/dashboard/invoke", ~s({}))

    {:ok, _body, conn} = RawBodyReader.read_body(conn, [])

    refute Map.has_key?(conn.assigns, :raw_body)
  end

  test "does NOT cache raw body for /api/health" do
    conn = build_conn(:get, "/api/health", "")

    {:ok, _body, conn} = RawBodyReader.read_body(conn, [])

    refute Map.has_key?(conn.assigns, :raw_body)
  end

  test "preserves the parser-visible body unchanged for /hooks/* (parsers re-read after assign)" do
    body = ~s({"hello":"world"})
    conn = build_conn(:post, "/hooks/wh_test", body)

    {:ok, returned, conn} = RawBodyReader.read_body(conn, [])

    # Caller (Plug.Parsers) gets the same body bytes; assigns mirror them.
    assert returned == body
    assert conn.assigns[:raw_body] == body
  end

  test "passes through {:error, _} from Plug.Conn.read_body" do
    # We can't easily induce an error in Plug.Test, but ensure no nesting
    # transformation occurs. Smoke-tests the function shape.
    body = "ok"
    conn = build_conn(:post, "/hooks/wh_smoke", body)

    assert {:ok, ^body, _} = RawBodyReader.read_body(conn, [])
  end

  test "accumulates chunks across multiple read_body calls (chunked bodies)" do
    # Simulates Plug.Parsers' iterative invocation when read_body returns
    # {:more, _, _}: each call appends to conn.assigns[:raw_body].
    body = "abcdefghij" |> String.duplicate(2_000_000)
    conn = build_conn(:post, "/hooks/wh_chunked", body)

    # Read in 100KB slices to force chunking via Plug.Conn.read_body's :length
    # opt. Plug.Test's adapter respects this.
    {:more, chunk1, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    assert byte_size(chunk1) == 100_000
    assert conn.assigns[:raw_body] == chunk1

    {:more, chunk2, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    assert byte_size(chunk2) == 100_000
    # The accumulated raw_body now spans both chunks.
    assert conn.assigns[:raw_body] == chunk1 <> chunk2
    assert byte_size(conn.assigns[:raw_body]) == 200_000
  end

  test "a doubled slash, which the router still routes to /hooks, is cached and capped the same" do
    cap = Prima.Limits.default_max_request_size()
    conn = build_conn(:post, "http://www.example.com//hooks/wh_double", ~s({"x":1}))
    assert ["hooks", "wh_double"] = conn.path_info

    assert {:ok, ~s({"x":1}), conn} = RawBodyReader.read_body(conn, [])
    assert conn.assigns[:raw_body] == ~s({"x":1})

    big =
      build_conn(:post, "http://www.example.com//hooks/wh_double", :binary.copy(<<?x>>, cap + 1))

    assert {:more, chunk, _conn} = RawBodyReader.read_body(big, length: 28_000_000)
    assert byte_size(chunk) == cap
  end

  test "accumulates correctly when final read returns {:ok, last_chunk, conn}" do
    # 250KB body, read in 100KB chunks → two :more, then one :ok with 50KB tail.
    body = :binary.copy(<<?z>>, 250_000)
    conn = build_conn(:post, "/hooks/wh_tail", body)

    {:more, _c1, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    {:more, _c2, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    {:ok, c3, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)

    assert byte_size(c3) == 50_000
    assert byte_size(conn.assigns[:raw_body]) == 250_000
    assert conn.assigns[:raw_body] == body
  end

  describe "a caller no pipeline has authenticated" do
    # The webhook cap is configurable, and another module may change it; the
    # endpoint's own suite covers it.
    test "is held to a host call's body on every path, the account service's former paths included" do
      for {path, cap} <- [
            {"/_f/v1/invoke", Prima.HostAPI.max_body_bytes()},
            {"/auth/logout", Prima.HostAPI.max_body_bytes()},
            {"/mcp", Prima.HostAPI.max_body_bytes()},
            {"/no-route-matches-this", Prima.HostAPI.max_body_bytes()},
            {"/directory/v1/register", Prima.HostAPI.max_body_bytes()},
            {"/v1/namespaces/personal/claim", Prima.HostAPI.max_body_bytes()}
          ] do
        conn = build_conn(:post, path, :binary.copy(<<?x>>, cap + 1))
        assert RawBodyReader.cap(conn) == {:ok, cap}, path

        assert {:more, chunk, _conn} = RawBodyReader.read_body(conn, length: 28_000_000)
        assert byte_size(chunk) == cap, path
      end
    end

    test "a context its pipeline authenticated is granted the attachment allowance" do
      authenticated =
        &Plug.Conn.assign(&1, :context, %Sanctum.Context{
          instance: Arca.Test.SuiteBoot.instance(),
          via: :screen,
          authenticated: true
        })

      unauthenticated =
        &Plug.Conn.assign(&1, :context, %Sanctum.Context{
          instance: Arca.Test.SuiteBoot.instance(),
          via: :screen,
          authenticated: false
        })

      assert RawBodyReader.cap(authenticated.(build_conn(:post, "/mcp", ""))) == {:ok, 28_000_000}

      assert RawBodyReader.cap(unauthenticated.(build_conn(:post, "/mcp", ""))) ==
               {:ok, Prima.HostAPI.max_body_bytes()}
    end
  end

  test "marks a body read to its end, and only then" do
    conn = build_conn(:post, "/_f/v1/invoke", :binary.copy(<<?x>>, 250_000))
    refute RawBodyReader.read?(conn)

    {:more, _chunk, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    refute RawBodyReader.read?(conn)

    {:more, _chunk, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    {:ok, _tail, conn} = RawBodyReader.read_body(conn, length: 100_000, read_length: 100_000)
    assert RawBodyReader.read?(conn)
  end
end
