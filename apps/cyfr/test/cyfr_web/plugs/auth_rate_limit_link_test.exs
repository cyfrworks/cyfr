# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.AuthRateLimitLinkTest do
  @moduledoc """
  The sign-in throttle (`CyfrWeb.Plugs.AuthRateLimit`) on the tunnel
  entry, where every caller shares one socket address: it counts by
  installation (`Sanctum.ClientIp.resolve/1`'s `link:<key>`), so one that
  exhausts it leaves another served.
  """

  # The throttle's counters are global.
  use ExUnit.Case, async: false

  alias CyfrWeb.Plugs.AuthRateLimit

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    :ok
  end

  # A request the tunnel listener accepted from the installation `peer`,
  # at the one socket address every tunnel caller has.
  defp through(peer) do
    {:ok, conn} =
      Plug.Test.conn(:get, "/auth/passkey/complete/tkt_not_issued")
      |> Map.put(:remote_ip, {0, 0, 0, 0})
      |> Plug.Conn.put_req_header("x-cyfr-link-peer", peer)
      |> Sanctum.ClientIp.put_ingress(:tunnel)
      |> Sanctum.ClientIp.put_peer()

    conn
  end

  test "two installations are counted apart: one that exhausts it leaves the other served" do
    opts = AuthRateLimit.init(bucket: :passkey_complete, max_requests: 3, window_ms: 60_000)
    [a, b] = for _ <- 1..2, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    for _ <- 1..3, do: refute(AuthRateLimit.call(through(a), opts).halted)

    blocked = AuthRateLimit.call(through(a), opts)
    assert blocked.halted and blocked.status == 429

    for _ <- 1..3, do: refute(AuthRateLimit.call(through(b), opts).halted)
    assert AuthRateLimit.call(through(b), opts).status == 429
  end
end
