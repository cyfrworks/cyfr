# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.IngressConfiguredTest do
  @moduledoc """
  The ingress against the ordinary release's own resolver
  (`Cyfr.Instances.Configured`) and the suite's own opening, the one the
  boot made from the environment's description: a request the ingress
  admits holds a ticket of that opening's gate while the endpoint serves
  it. The loopback listener reaches it whatever the host; the proxy
  listener only under the browser address's host, and any other host is
  refused before the endpoint reads anything.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Instances.{Configured, Gate, Resolver, Route}

  setup do
    assert Resolver.impl!() == Configured
    assert [boot] = Cyfr.Instances.open_instances()
    assert boot.id == Cyfr.RuntimeConfig.instance_description().id

    # The boot opening's tickets, read as the endpoint starts serving: the
    # handler runs in the request's process, which is this test's.
    test = self()
    handler = "ingress-configured-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:phoenix, :endpoint, :start],
      fn _event, _measurements, _meta, _config -> send(test, {:serving, Gate.tickets(boot)}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, boot: boot}
  end

  # A request as a listener hands it over: its host, and the one Host
  # header it came with.
  defp through(entry, host, path) do
    ingress = CyfrWeb.Ingress.init({entry, CyfrWeb.Endpoint, CyfrWeb.Endpoint})
    conn = Plug.Test.conn(:get, path)
    conn = %{conn | host: host, req_headers: [{"host", host} | conn.req_headers]}
    CyfrWeb.Ingress.call(conn, ingress)
  end

  test "the loopback listener reaches the boot's own opening whatever the host", %{boot: boot} do
    before = Gate.tickets(boot)

    for host <- ["localhost", "127.0.0.1", "anything.example"] do
      assert {:ok, ^boot} = Resolver.acquire(Route.new(:loopback, host))

      conn = through(:loopback, host, "/")
      refute conn.status in [404, 503], "the ingress refused #{host}: #{conn.resp_body}"
      assert_received {:serving, during}
      assert during == before + 1
      assert Gate.tickets(boot) == before
    end
  end

  test "the proxy listener reaches it under the browser address's host alone", %{boot: boot} do
    Prima.Test.Env.put_app_env(:sanctum, :browser, :domain)
    Prima.Test.Env.put_app_env(:sanctum, :browser_address, "https://cyfr.example.com")

    assert {:ok, ^boot} = Resolver.acquire(Route.new(:proxy, "CYFR.example.com."))
    conn = through(:proxy, "cyfr.example.com", "/api/health")
    assert conn.status == 200
    assert_received {:serving, _tickets}

    for host <- ["localhost", "evil.example", "cyfr.example.com.evil.example"] do
      assert {:error, :unknown} = Resolver.acquire(Route.new(:proxy, host))
      conn = through(:proxy, host, "/api/health")
      assert {conn.status, conn.resp_body} == {404, "Not found."}
      refute_received {:serving, _tickets}
    end
  end

  test "the tunnel reaches nothing while the link is off" do
    assert Cyfr.RuntimeConfig.instance_description().link == :off
    assert {:error, :unknown} = Resolver.acquire(Route.new(:tunnel, "localhost", nil))
  end
end
