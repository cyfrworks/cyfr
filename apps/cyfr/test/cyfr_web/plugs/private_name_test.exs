# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.PrivateNameTest do
  @moduledoc """
  A page asked for at the loopback listener under another host than the
  private name is sent to the same path and query at the private address
  (`CyfrWeb.Plugs.PrivateName`), through the endpoint and the router as a
  browser's request reaches it; at the private name, at the proxy
  listener, and on a route a program calls, it is served as it came. The
  OAuth return under `localhost` completes there
  (`Emissary.Web.OAuthCallbackControllerTest`).
  """

  use CyfrWeb.ConnCase, async: false

  defp to_host(host, entry \\ :loopback) do
    Sanctum.ClientIp.put_ingress(%{build_conn() | host: host}, entry)
  end

  test "a page at localhost or 127.0.0.1 is sent to the same path and query at the private address" do
    private = Sanctum.private_address(Arca.Test.SuiteBoot.instance())

    assert redirected_to(get(to_host("localhost"), "/"), 302) == private <> "/"

    assert redirected_to(get(to_host("127.0.0.1"), "/login?error=signed_out"), 302) ==
             private <> "/login?error=signed_out"

    # Whatever the request names as its host, the destination is the
    # configured one.
    assert redirected_to(get(to_host("evil.example"), "/login"), 302) == private <> "/login"
  end

  test "a page at the private name is served" do
    host = URI.parse(Sanctum.private_address(Arca.Test.SuiteBoot.instance())).host

    assert get(to_host(host), "/login").status == 200
    assert get(to_host(String.upcase(host)), "/login").status == 200
  end

  test "a route a program calls is served under localhost as before" do
    health = get(to_host("localhost"), "/api/health")

    assert health.status == 200
    assert get_resp_header(health, "location") == []
  end

  test "the proxy listener never sends a page anywhere" do
    # Here the proxy listener's request reaches the suite's CYFR whatever
    # its host, so `localhost` there reaches the plug as `cyfr.example`
    # does; a release's resolver routes the browser address's host alone.
    instance = Arca.Test.SuiteBoot.instance()
    CyfrWeb.ServedInstance.serve(acquire: fn _route, _served -> {:ok, instance} end)
    Cyfr.Test.SanctumValues.browser!(instance, {:domain, "https://cyfr.example"})

    for host <- ["cyfr.example", "localhost"] do
      assert get(to_host(host, :proxy), "/login").status == 200, host
    end
  end
end
