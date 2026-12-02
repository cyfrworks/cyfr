# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.TinctureRateLimit do
  @moduledoc """
  Transport-level rate limiting for the public tincture surface.

  Keys buckets per (CYFR, bucket, client IP, athanor, publisher,
  tincture_name) so one hot dashboard can't starve another, one hostile IP
  can't exhaust a shared budget, and two athanors hosting the same
  publisher/name never share a counter, nor two CYFRs that hold the same
  athanor id. The IP comes from `Sanctum.ClientIp.resolve/1`,
  honoring the same X-Forwarded-For trust boundary as the other limiters.
  Configured per pipeline via `init/1` opts:

      plug CyfrWeb.Plugs.TinctureRateLimit,
        bucket: :page,
        max_requests: 60,
        window_ms: 60_000

  A private tincture version's files (`/_s/<credential>/…`) key per asset
  credential instead: the credential is the whole of what such a request
  presents, so one person's version window is one budget whatever address
  it is fetched from. The key holds the credential's SHA-256, never the
  credential. Routes without the tincture route's params (the tincture
  data routes, `/_f/v1/*`) key as `{"unknown", "unknown", "unknown"}`, making
  their limit effectively per-IP — a transport back-stop under the
  per-frame limits the data routes hold themselves.

  `:errors` names the `CyfrWeb.ErrorRenderer` a refusal is rendered with
  (`CyfrWeb.ApiError` unless the pipeline speaks another wire).

  This is a transport back-stop under the policy-level limit: a tincture
  policy's `rate_limit` (when configured) throttles invokes per
  tenant+reagent via `Opus.Rates`, while this plug always bounds
  per-IP request volume — including for tinctures with no policy limit.

  Counters live in `Prima.RateLimiter` (ETS) so the plug is single-node only; the
  off-by-concurrency overshoot on boundary requests (N concurrent readers
  can each pass the cap check) is acceptable for rate limits (not a
  security boundary).

  `config :cyfr, :tincture_rate_limit_max` overrides `max_requests` in a
  test build alone (`Prima.TestSeam.value/2`), so unrelated controller suites don't
  trip the limit; a release meters at `max_requests` whatever its
  configuration says.
  """

  require Prima.TestSeam

  @asset_prefix Prima.TinctureUrl.asset_prefix()

  @doc "The per-window invoke budget of the tincture data routes."
  defdelegate default_invoke_max, to: Cyfr.RuntimeConfig, as: :tincture_default_invoke_max

  @doc "The rate window (ms) every tincture pipeline meters over."
  defdelegate default_window_ms, to: Cyfr.RuntimeConfig, as: :tincture_rate_window_ms

  def init(opts) do
    %{
      bucket: Keyword.fetch!(opts, :bucket),
      max_requests: Keyword.fetch!(opts, :max_requests),
      window_ms: Keyword.fetch!(opts, :window_ms),
      errors: Keyword.get(opts, :errors, CyfrWeb.ApiError)
    }
  end

  def call(conn, %{bucket: bucket, max_requests: default_max, window_ms: window_ms} = opts) do
    max_requests =
      Prima.TestSeam.value(nil, fn -> Application.get_env(:cyfr, :tincture_rate_limit_max) end) ||
        default_max

    case Prima.RateLimiter.check(
           {CyfrWeb.Ingress.instance!(conn).id, key(conn, bucket)},
           max_requests,
           window_ms
         ) do
      :ok ->
        conn

      {:deny, retry_after} ->
        CyfrWeb.RateLimitRefusal.halt(conn, retry_after, opts.errors)
    end
  end

  # Within the request's CYFR, whose id leads every key (`call/2`): a
  # served private file is its asset credential's; everything else is
  # its address's, per tincture where the route names one.
  defp key(%Plug.Conn{path_info: [@asset_prefix, credential | _]}, bucket)
       when is_binary(credential) do
    {:rate_limit, bucket, :asset_credential, :crypto.hash(:sha256, credential)}
  end

  defp key(conn, bucket) do
    ip = Sanctum.ClientIp.resolve(conn)

    case conn.path_params do
      %{"athanor" => athanor, "publisher" => publisher, "tincture_name" => name} ->
        {:rate_limit, bucket, ip, athanor, publisher, name}

      _ ->
        {:rate_limit, bucket, ip, "unknown", "unknown", "unknown"}
    end
  end
end
