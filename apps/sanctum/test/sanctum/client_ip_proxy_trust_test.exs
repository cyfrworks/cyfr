# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ClientIpProxyTrustTest do
  @moduledoc """
  Checks trusted proxy handling on the proxy listener and non-nil
  client-IP resolution. A missing address resolves to `0.0.0.0` for
  allowlist checks.
  """
  use ExUnit.Case, async: false

  alias Sanctum.ClientIp

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    original = Application.fetch_env(:sanctum, :proxy_trust)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:sanctum, :proxy_trust, value)
        :error -> Application.delete_env(:sanctum, :proxy_trust)
      end
    end)

    :ok
  end

  # A request the proxy listener accepted, the one listener whose
  # forwarded headers are read.
  defp conn(remote_ip, xff \\ nil) do
    headers =
      case xff do
        nil -> []
        list when is_list(list) -> Enum.map(list, &{"x-forwarded-for", &1})
        value -> [{"x-forwarded-for", value}]
      end

    Sanctum.ClientIp.put_ingress(%Plug.Conn{remote_ip: remote_ip, req_headers: headers}, :proxy)
  end

  defp trust(trust), do: Application.put_env(:sanctum, :proxy_trust, trust)

  describe "X-Forwarded-For trust boundary" do
    test "XFF is IGNORED by default (spoofing cannot defeat an allowlist)" do
      Application.delete_env(:sanctum, :proxy_trust)
      assert ClientIp.resolve(conn({10, 0, 0, 5}, "1.2.3.4")) == "10.0.0.5"
    end

    test "trusted XFF resolves the RIGHTMOST untrusted hop, not the client-claimed left" do
      trust({:hops, 1})
      # Chain is [claimed..., appended-by-proxy, socket]; with 1 trusted hop
      # (the socket peer), the proxy-appended entry wins.
      assert ClientIp.resolve(conn({10, 0, 0, 5}, "1.2.3.4, 9.9.9.9")) == "9.9.9.9"
    end

    test "a client-prepended XFF entry cannot spoof the resolved IP" do
      trust({:hops, 1})
      # Attacker at 8.8.8.8 sends "X-Forwarded-For: 203.0.113.9"; Caddy appends
      # the peer it saw. The spoofed leftmost entry must never be selected.
      assert ClientIp.resolve(conn({172, 18, 0, 2}, "203.0.113.9, 8.8.8.8")) == "8.8.8.8"
    end

    test "two trusted hops strip two proxy layers" do
      trust({:hops, 2})
      assert ClientIp.resolve(conn({10, 0, 0, 5}, "1.2.3.4, 9.9.9.9, 10.0.0.9")) == "9.9.9.9"
    end

    test "zero trusted hops resolve the socket peer" do
      trust({:hops, 0})
      assert ClientIp.resolve(conn({203, 0, 113, 7}, "1.2.3.4")) == "203.0.113.7"
    end

    test "trusted CIDRs strip any number of matching trailing hops" do
      trust({:cidrs, ["10.0.0.0/8", "172.16.0.0/12"]})

      assert ClientIp.resolve(conn({172, 18, 0, 2}, "203.0.113.9, 10.0.0.9")) == "203.0.113.9"
    end

    test "an all-trusted chain resolves the socket peer, not the hop the caller wrote" do
      # Every hop matched, so there is no untrusted hop to name the client and
      # the caller IS a proxy. The innermost entry is the socket peer, the one
      # address in the chain nobody could forge — the leftmost is whatever the
      # caller typed, and returning that would let anyone inside the trusted
      # range pick their own address for an API key's IP allowlist.
      trust({:cidrs, ["10.0.0.0/8"]})

      assert ClientIp.resolve(conn({10, 0, 0, 5}, "10.1.2.3")) == "10.0.0.5"
      assert ClientIp.resolve(conn({10, 0, 0, 5}, "10.1.2.3, 10.9.9.9")) == "10.0.0.5"
    end

    test "XFF chains split across multiple header instances are joined" do
      trust({:hops, 1})
      assert ClientIp.resolve(conn({10, 0, 0, 5}, ["1.2.3.4", "203.0.113.9"])) == "203.0.113.9"
    end

    test "hop count exceeding the chain falls back to remote_ip" do
      trust({:hops, 7})
      assert ClientIp.resolve(conn({10, 0, 0, 5}, "1.2.3.4")) == "10.0.0.5"
    end

    test "trusted but absent/invalid XFF falls back to remote_ip" do
      trust({:hops, 1})
      assert ClientIp.resolve(conn({10, 0, 0, 5})) == "10.0.0.5"
      assert ClientIp.resolve(conn({10, 0, 0, 5}, "not-an-ip")) == "10.0.0.5"
    end
  end

  describe "never nil — fail-closed contract" do
    test "a non-tuple / unresolvable remote_ip yields \"0.0.0.0\", not nil" do
      assert ClientIp.resolve(conn(nil)) == "0.0.0.0"
      assert ClientIp.resolve(conn(:bogus)) == "0.0.0.0"
    end

    test "deterministic for a given conn (single SSOT for every caller)" do
      c = conn({203, 0, 113, 7})
      assert ClientIp.resolve(c) == ClientIp.resolve(c)
      assert ClientIp.resolve(c) == "203.0.113.7"
    end
  end

  describe "the allowlist is enforced, never skipped" do
    test "an allowlisted key with an unresolvable IP is REJECTED" do
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())

      {:ok, %{api_key: key}} =
        Sanctum.TestContext.create_key(ctx, %{name: "ip-key", ip_allowlist: ["203.0.113.0/24"]})

      # Resolve the missing IP before validation; 0.0.0.0 must fail this allowlist.
      no_ip = ClientIp.resolve(conn(nil))
      assert no_ip == "0.0.0.0"

      assert Sanctum.ApiKey.validate(ctx.instance, key, client_ip: no_ip) ==
               {:error, :ip_not_allowed}

      # Sanity: an in-allowlist IP still authenticates.
      assert {:ok, _} =
               Sanctum.ApiKey.validate(ctx.instance, key,
                 client_ip: ClientIp.resolve(conn({203, 0, 113, 9}))
               )
    end

    test "a spoofed leftmost XFF entry cannot satisfy the allowlist behind a proxy" do
      trust({:hops, 1})
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())

      {:ok, %{api_key: key}} =
        Sanctum.TestContext.create_key(ctx, %{name: "xff-key", ip_allowlist: ["203.0.113.0/24"]})

      # Attacker at 8.8.8.8 claims an allowlisted IP; the proxy appends the
      # real peer. Resolution must pick 8.8.8.8 and the allowlist must reject.
      spoofed = ClientIp.resolve(conn({172, 18, 0, 2}, "203.0.113.9, 8.8.8.8"))
      assert spoofed == "8.8.8.8"

      assert Sanctum.ApiKey.validate(ctx.instance, key, client_ip: spoofed) ==
               {:error, :ip_not_allowed}

      # The same topology with a genuinely allowlisted client authenticates.
      real = ClientIp.resolve(conn({172, 18, 0, 2}, "203.0.113.9"))
      assert real == "203.0.113.9"
      assert {:ok, _} = Sanctum.ApiKey.validate(ctx.instance, key, client_ip: real)
    end
  end
end
