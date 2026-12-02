# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.MCPRateLimitTest do
  use ExUnit.Case, async: false

  alias Cyfr.Test.Settings
  alias CyfrWeb.Plugs.MCPRateLimit

  setup tags do
    # The limits are the machine's, which no row changes: a case that
    # writes a row or breaks the store does it on its own connection.
    Cyfr.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()

    original_trust = Application.fetch_env(:sanctum, :proxy_trust)

    Settings.machine(:mcp_rate_limit_max, 3)
    Settings.machine(:mcp_rate_limit_window_ms, 60_000)

    on_exit(fn ->
      case original_trust do
        {:ok, value} -> Application.put_env(:sanctum, :proxy_trust, value)
        :error -> Application.delete_env(:sanctum, :proxy_trust)
      end

      Prima.Test.RateLimiter.reset!()
    end)

    :ok
  end

  defp conn_from(ip, path \\ "/mcp") do
    Plug.Test.conn(:post, path)
    |> Map.put(:remote_ip, ip)
  end

  # The plug as a pipeline mounts it: its options through `init/1`.
  defp limit(conn, opts \\ []), do: MCPRateLimit.call(conn, MCPRateLimit.init(opts))

  test "allows requests under the limit" do
    for _ <- 1..3 do
      refute limit(conn_from({127, 0, 0, 10})).halted
    end
  end

  test "429s over the limit with retry-after and a JSON-RPC body" do
    ip = {127, 0, 0, 11}

    for _ <- 1..3 do
      refute limit(conn_from(ip), errors: Emissary.Web.MCPError).halted
    end

    blocked = limit(conn_from(ip), errors: Emissary.Web.MCPError)
    assert blocked.halted
    assert blocked.status == 429
    assert [retry_after] = Plug.Conn.get_resp_header(blocked, "retry-after")
    assert String.to_integer(retry_after) >= 1

    body = Jason.decode!(blocked.resp_body)
    assert body["jsonrpc"] == "2.0"
    assert body["error"]["code"] == Prima.MCP.Message.error_code(:rate_limited)
    assert body["error"]["message"] =~ "Rate limit"
    assert body["id"] == nil
  end

  test "without a renderer the 429 is a plain JSON refusal" do
    ip = {127, 0, 0, 16}

    for _ <- 1..3 do
      refute limit(conn_from(ip)).halted
    end

    blocked = limit(conn_from(ip))
    assert blocked.status == 429

    body = Jason.decode!(blocked.resp_body)
    assert body["code"] == "rate_limited"
    refute Map.has_key?(body, "jsonrpc")
  end

  test "the bucket's maximum comes from its variable alone: a stored row of the old setting is no limit" do
    ip = {127, 0, 0, 20}

    # A row an earlier release stored under the old setting's name.
    {:ok, %{revision: revision}} = Arca.PlatformSettings.all(Arca.Test.SuiteBoot.instance())

    {1, _} =
      Arca.Repo.insert_all(Arca.PlatformSettings.Row, [
        %{key: "mcp_rate_limit_max", value: "1", revision: revision, set_at: DateTime.utc_now()}
      ])

    for _ <- 1..3, do: refute(limit(conn_from(ip)).halted)
    assert limit(conn_from(ip)).halted

    # The operator's value, where the boot writes it, is the next request's.
    Settings.machine(:mcp_rate_limit_max, 5)

    for _ <- 1..2, do: refute(limit(conn_from(ip)).halted)
    assert limit(conn_from(ip)).halted
  end

  test "the :api bucket takes the MCP pair while its own is unset, and its own once set" do
    api = MCPRateLimit.init(bucket: :api)
    ip = {127, 0, 0, 21}

    for _ <- 1..3, do: refute(MCPRateLimit.call(conn_from(ip, "/api/x"), api).halted)
    assert MCPRateLimit.call(conn_from(ip, "/api/x"), api).halted

    Settings.machine(:api_rate_limit_max, 4)
    refute MCPRateLimit.call(conn_from(ip, "/api/x"), api).halted
    assert MCPRateLimit.call(conn_from(ip, "/api/x"), api).halted
  end

  test "a bucket the plug does not know is refused where it is declared" do
    assert_raise ArgumentError, ~r/:bucket must be :mcp or :api/, fn ->
      MCPRateLimit.init(bucket: :tincture)
    end
  end

  @tag :capture_log
  test "a store that cannot answer changes nothing: the limits are never read from it" do
    ref = :telemetry_test.attach_event_handlers(self(), [Arca.PlatformSettings.stale_event()])
    on_exit(fn -> :telemetry.detach(ref) end)

    ip = {127, 0, 0, 22}
    Settings.break_store!()

    for _ <- 1..3, do: refute(limit(conn_from(ip)).halted)
    assert limit(conn_from(ip)).status == 429

    refute_received {[:cyfr, :platform_settings, :stale_served], ^ref, _, _}
  end

  test "different client IPs have independent buckets" do
    for _ <- 1..3 do
      limit(conn_from({127, 0, 0, 12}))
    end

    refute limit(conn_from({127, 0, 0, 13})).halted
  end

  test "SSE GET establishment is throttled like any request" do
    ip = {127, 0, 0, 14}

    for _ <- 1..3 do
      conn = Plug.Test.conn(:get, "/mcp") |> Map.put(:remote_ip, ip)
      refute limit(conn).halted
    end

    conn = Plug.Test.conn(:get, "/mcp") |> Map.put(:remote_ip, ip)
    assert limit(conn).halted
  end

  test "keying honors the XFF trust boundary (spoofed leftmost shares the socket bucket)" do
    # Trust OFF: XFF is ignored, so varying spoofed XFF values all land in
    # the socket-IP bucket and the limit still binds.
    Application.delete_env(:sanctum, :proxy_trust)
    ip = {127, 0, 0, 15}

    for i <- 1..3 do
      conn =
        conn_from(ip)
        |> Plug.Conn.put_req_header("x-forwarded-for", "1.2.3.#{i}")

      refute limit(conn).halted
    end

    blocked =
      conn_from(ip)
      |> Plug.Conn.put_req_header("x-forwarded-for", "9.9.9.9")
      |> limit()

    assert blocked.halted
    assert blocked.status == 429
  end
end
