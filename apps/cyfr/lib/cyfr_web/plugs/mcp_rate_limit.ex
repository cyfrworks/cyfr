# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.MCPRateLimit do
  @moduledoc """
  Transport-level, per-IP rate limiting.

  Runs before `CyfrWeb.Plugs.Authenticate` so unauthenticated floods are
  dropped before touching DB state. Keyed by `Sanctum.ClientIp.resolve/1` so
  the key honors the same X-Forwarded-For trust boundary as the API-key
  allowlist. Long-lived SSE streams count once at connection establishment; the
  open stream itself is not throttled.

  On breach, replies 429 with a `retry-after` header.

  ## Options

  - `:bucket` — counter namespace, `:mcp` (the default) or `:api`. Each
    bucket reads its own maximum and window (`Cyfr.RuntimeConfig.rate_limit/1`);
    the `:api` pair, unset, is the MCP pair's value.
  - `:errors` — rejection renderer, default `CyfrWeb.ApiError`. A JSON-RPC
    route passes its own renderer.

  The limits protect the machine from one client address, so they are the
  operator's, set in the machine's environment and read at boot:
  `CYFR_MCP_RATE_LIMIT_MAX` / `CYFR_MCP_RATE_LIMIT_WINDOW_MS` and
  `CYFR_API_RATE_LIMIT_MAX` / `CYFR_API_RATE_LIMIT_WINDOW_MS` (defaults are
  generous — legitimate MCP clients make many calls in a row: 120 requests
  a minute).

  Counters live in `Prima.RateLimiter` (ETS) — per member, same caveat as
  `CyfrWeb.Plugs.AuthRateLimit`.
  """

  @default_errors CyfrWeb.ApiError
  @default_bucket :mcp
  @buckets [:mcp, :api]

  def init(opts) do
    bucket = Keyword.get(opts, :bucket, @default_bucket)

    unless bucket in @buckets do
      raise ArgumentError, "CyfrWeb.Plugs.MCPRateLimit: :bucket must be :mcp or :api"
    end

    opts
    |> Keyword.put_new(:errors, @default_errors)
    |> Keyword.put(:bucket, bucket)
  end

  def call(conn, opts) do
    bucket = Keyword.fetch!(opts, :bucket)
    {max_requests, window_ms} = Cyfr.RuntimeConfig.rate_limit(bucket)

    ip = Sanctum.ClientIp.resolve(conn)
    key = {:rate_limit, bucket, ip}

    case Prima.RateLimiter.check(key, max_requests, window_ms) do
      :ok ->
        conn

      {:deny, retry_after} ->
        CyfrWeb.RateLimitRefusal.halt(conn, retry_after, Keyword.fetch!(opts, :errors))
    end
  end
end
