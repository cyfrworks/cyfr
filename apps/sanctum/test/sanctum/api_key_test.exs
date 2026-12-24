# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ApiKeyTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Sanctum.ApiKey
  alias Sanctum.Context

  @prefix "cyfr_sk_"

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.issuer!(Sanctum.TestContext.local())}
  end

  describe "create/2" do
    test "a key made without permissions holds the first preset's, and runs any tool",
         %{ctx: ctx} do
      {:ok, result} = create_key(ctx, %{name: "test-key"})

      assert %{
               api_key: @prefix <> _,
               name: "test-key",
               scope: ["execute", "entry_read", "storage_read"],
               tools: [],
               created_at: created_at
             } = result

      assert Map.keys(result) |> Enum.sort() == [:api_key, :created_at, :name, :scope, :tools]
      assert is_binary(created_at)
      assert {"Run tools and read their runs", result.scope} == hd(ApiKey.presets())
    end

    test "each preset makes a key holding exactly its permissions", %{ctx: ctx} do
      for {{_preset, scope}, n} <- Enum.with_index(ApiKey.presets()) do
        assert {:ok, %{scope: ^scope, tools: []}} =
                 create_key(ctx, %{name: "preset-#{n}", scope: scope})
      end
    end

    test "an entry outside the key's permissions refuses the whole list, naming the entry",
         %{ctx: ctx} do
      for {scope, entry} <- [
            {[nil, "*"], nil},
            {[nil], nil},
            {["*"], "*"},
            {["execute", "*"], "*"},
            {["execute", 7], 7},
            {["execute", "storage"], "storage"},
            {["execute", "r:local.ship"], "r:local.ship"},
            {"execute", "execute"}
          ] do
        assert {:error, {:unknown_permission, ^entry}} =
                 create_key(ctx, %{name: "wide", scope: scope})
      end

      assert {:ok, []} = ApiKey.list(ctx)
    end

    # Every value the column can hold that is not a JSON list of permission
    # and tool names. The column is NOT NULL, so an absent value cannot be
    # stored.
    test "a stored scope no rule admits makes the key invalid, never a narrower or wider one",
         %{ctx: ctx} do
      for {stored, n} <-
            Enum.with_index([
              ~s(["execute", "*"]),
              ~s([null, "*"]),
              ~s(["execute", 7]),
              ~s(["execute", "agent:local.ship"]),
              ~s(["execute", "r:local.ship:1.0.0"]),
              ~s({"execute": true}),
              ~s("execute"),
              "null",
              "",
              "   ",
              "not json"
            ]) do
        name = "stored-#{n}"
        {:ok, %{api_key: raw}} = create_key(ctx, %{name: name, tools: ["r:local.ship"]})
        {:ok, %{id: id}} = ApiKey.get(ctx, name)

        Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.id == ^id),
          set: [scope: stored]
        )

        log =
          capture_log(fn -> assert {:error, :invalid_key} = ApiKey.validate(instance(), raw) end)

        assert log =~
                 ~r/stored scope (holds an entry no rule admits|is not valid JSON) \(\d+ bytes\)/

        # The line names the column's size, never its bytes (a blank value
        # has no bytes to look for).
        if String.trim(stored) != "", do: refute(log =~ stored)

        key_ctx = %{ctx | api_key_id: id}

        capture_log(fn ->
          for target <- [
                {:reagent, "r:local.ship:1.0.0"},
                {:reagent, "r:local.other:1.0.0"},
                {:outside, "greeter:hello"}
              ] do
            assert {:error, :invalid_api_key} = ApiKey.admit_tool(key_ctx, target)
          end
        end)

        capture_log(fn ->
          assert {:ok, %{scope: [], tools: [], scope_unreadable: true}} = ApiKey.get(ctx, name)
          assert {:error, :invalid_key} = rotate_key(ctx, name)
        end)
      end
    end

    test "tools are kept by name without a version; a versioned or bare name makes no key",
         %{ctx: ctx} do
      for tool <- [
            "r:local.ship:1.0.0",
            "r:ship",
            "ship",
            "agent:local.aqua",
            "greeter: hello",
            7
          ] do
        assert {:error, {:invalid_tool, ^tool}} =
                 create_key(ctx, %{name: "narrow", tools: [tool]})
      end

      # An entry by its canonical name; an outside server's tool as
      # written.
      named = ["r:local.ship", "r:acme.io.fetch", "greeter:hello"]

      assert {:ok, %{scope: ["execute"], tools: ^named}} =
               create_key(ctx, %{
                 name: "narrow",
                 scope: ["execute"],
                 tools: [
                   "r:local.ship",
                   "r:acme.io.fetch",
                   "r:local.ship",
                   "greeter:hello"
                 ]
               })

      assert {:ok, %{scope: ["execute"], tools: ^named}} = ApiKey.get(ctx, "narrow")

      # The tools never reach the key's permissions.
      {:ok, key} = ApiKey.list(ctx)
      [%{id: id}] = key
      [row] = Arca.Repo.all(from(k in Arca.Schemas.ApiKey, where: k.id == ^id, select: k.scope))

      assert Jason.decode!(row) == ["execute" | named]
    end

    test "generates unique keys", %{ctx: ctx} do
      {:ok, r1} = create_key(ctx, %{name: "key1", scope: []})
      {:ok, r2} = create_key(ctx, %{name: "key2", scope: []})

      assert r1.api_key != r2.api_key
    end

    test "returns error for duplicate name", %{ctx: ctx} do
      {:ok, _} = create_key(ctx, %{name: "duplicate", scope: []})
      assert {:error, :already_exists} = create_key(ctx, %{name: "duplicate", scope: []})
    end

    test "returns error without name", %{ctx: ctx} do
      assert {:error, "name is required"} = create_key(ctx, %{scope: []})
    end
  end

  describe "get/2" do
    test "retrieves key by name with redacted value", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "test-key"})
      {:ok, retrieved} = ApiKey.get(ctx, "test-key")

      assert retrieved.name == "test-key"
      refute Map.has_key?(retrieved, :type)
      assert String.ends_with?(retrieved.key_prefix, "...")
      assert String.starts_with?(retrieved.key_prefix, @prefix)
      # Full key should not be returned
      refute retrieved.key_prefix == created.api_key
    end

    test "returns error for non-existent key", %{ctx: ctx} do
      assert {:error, :not_found} = ApiKey.get(ctx, "nonexistent")
    end
  end

  describe "list/1" do
    test "returns empty list when no keys exist", %{ctx: ctx} do
      {:ok, keys} = ApiKey.list(ctx)
      assert keys == []
    end

    test "returns all non-revoked keys", %{ctx: ctx} do
      create_key(ctx, %{name: "key1", scope: []})
      create_key(ctx, %{name: "key2", scope: []})
      create_key(ctx, %{name: "key3", scope: []})

      {:ok, keys} = ApiKey.list(ctx)

      assert length(keys) == 3
      names = Enum.map(keys, & &1.name)
      assert "key1" in names
      assert "key2" in names
      assert "key3" in names
    end

    test "excludes revoked keys", %{ctx: ctx} do
      create_key(ctx, %{name: "active", scope: []})
      create_key(ctx, %{name: "revoked", scope: []})
      Sanctum.TestContext.revoke_key(ctx, "revoked")

      {:ok, keys} = ApiKey.list(ctx)

      assert length(keys) == 1
      assert hd(keys).name == "active"
    end

    test "returns keys sorted by creation time", %{ctx: ctx} do
      create_key(ctx, %{name: "first", scope: []})
      # sleep-ok: the clock ticks between the two keys, so creation time orders them
      :timer.sleep(10)
      create_key(ctx, %{name: "second", scope: []})

      {:ok, keys} = ApiKey.list(ctx)

      names = Enum.map(keys, & &1.name)
      assert names == ["first", "second"]
    end
  end

  describe "revoke/2" do
    test "revokes an existing key", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "to-revoke", scope: []})

      assert :ok = Sanctum.TestContext.revoke_key(ctx, "to-revoke")

      # Validate should fail
      assert {:error, :revoked} = ApiKey.validate(instance(), created.api_key)
    end

    test "returns error for non-existent key", %{ctx: ctx} do
      assert {:error, :not_found} = ApiKey.revoke(ctx, "nonexistent", nil)
    end

    test "a revoked key's name can be reused", %{ctx: ctx} do
      {:ok, first} = create_key(ctx, %{name: "reusable", scope: ["execute"]})
      :ok = Sanctum.TestContext.revoke_key(ctx, "reusable")

      assert {:ok, second} =
               create_key(ctx, %{name: "reusable", scope: ["execute", "storage_read"]})

      refute second.api_key == first.api_key

      # The old credential stays dead; the new one works
      assert {:error, :revoked} = ApiKey.validate(instance(), first.api_key)
      assert {:ok, _} = ApiKey.validate(instance(), second.api_key)
    end

    test "an active key still blocks duplicate names", %{ctx: ctx} do
      {:ok, _} = create_key(ctx, %{name: "occupied", scope: ["execute"]})

      assert {:error, :already_exists} =
               create_key(ctx, %{name: "occupied", scope: ["execute"]})
    end

    test "multiple revoked keys with the same name coexist", %{ctx: ctx} do
      {:ok, _} = create_key(ctx, %{name: "recycled", scope: ["execute"]})
      :ok = Sanctum.TestContext.revoke_key(ctx, "recycled")
      {:ok, _} = create_key(ctx, %{name: "recycled", scope: ["execute"]})
      :ok = Sanctum.TestContext.revoke_key(ctx, "recycled")

      assert {:ok, third} = create_key(ctx, %{name: "recycled", scope: ["execute"]})
      assert {:ok, _} = ApiKey.validate(instance(), third.api_key)
    end

    test "revoke by name targets the active row, not a revoked namesake", %{ctx: ctx} do
      {:ok, _} = create_key(ctx, %{name: "target", scope: ["execute"]})
      :ok = Sanctum.TestContext.revoke_key(ctx, "target")
      {:ok, active} = create_key(ctx, %{name: "target", scope: ["execute"]})

      assert :ok = Sanctum.TestContext.revoke_key(ctx, "target")
      assert {:error, :revoked} = ApiKey.validate(instance(), active.api_key)
    end

    # Warm validation before revocation; the immediately following request must reject the key.
    test "a validated key fails on the very next request after revoke", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "warm-then-revoke", scope: []})

      # Warm: a successful validation (would populate any future cache).
      assert {:ok, _} = ApiKey.validate(instance(), created.api_key)

      assert :ok = Sanctum.TestContext.revoke_key(ctx, "warm-then-revoke")

      # Immediately after — no sleep, no TTL window.
      assert {:error, :revoked} = ApiKey.validate(instance(), created.api_key)
    end

    test "a validated key fails immediately after rotate (old secret dies)", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "warm-then-rotate", scope: []})
      assert {:ok, _} = ApiKey.validate(instance(), created.api_key)

      assert {:ok, %{api_key: new_key}} = rotate_key(ctx, "warm-then-rotate")
      refute new_key == created.api_key

      assert {:error, :invalid_key} = ApiKey.validate(instance(), created.api_key)
      assert {:ok, _} = ApiKey.validate(instance(), new_key)
    end
  end

  describe "rotate/2" do
    test "issues a new secret keeping the key's permissions and tools", %{ctx: ctx} do
      {:ok, original} =
        create_key(ctx, %{name: "rotating", scope: ["execute"], tools: ["r:local.ship"]})

      {:ok, rotated} = rotate_key(ctx, "rotating")

      assert %{
               api_key: @prefix <> _,
               name: "rotating",
               scope: ["execute"],
               tools: ["r:local.ship"],
               rotated_at: rotated_at
             } = rotated

      assert is_binary(rotated_at)
      assert rotated.api_key != original.api_key
    end

    test "old key no longer works after rotation", %{ctx: ctx} do
      {:ok, original} = create_key(ctx, %{name: "rotating", scope: []})
      {:ok, _rotated} = rotate_key(ctx, "rotating")

      assert {:error, :invalid_key} = ApiKey.validate(instance(), original.api_key)
    end

    test "new key works after rotation", %{ctx: ctx} do
      {:ok, _original} =
        create_key(ctx, %{name: "rotating", scope: ["vault_read"]})

      {:ok, rotated} = rotate_key(ctx, "rotating")

      {:ok, validated} = ApiKey.validate(instance(), rotated.api_key)
      assert validated.name == "rotating"
      assert validated.scope == ["vault_read"]
    end

    test "returns error for non-existent key", %{ctx: ctx} do
      assert {:error, :not_found} = rotate_key(ctx, "nonexistent")
    end
  end

  describe "validate/1" do
    test "validates active key and returns its metadata", %{ctx: ctx} do
      {:ok, created} =
        create_key(ctx, %{
          name: "valid-key",
          scope: ["vault_read", "entry_manage"]
        })

      {:ok, validated} = ApiKey.validate(instance(), created.api_key)

      assert validated.name == "valid-key"
      refute Map.has_key?(validated, :type)
      assert validated.scope == ["vault_read", "entry_manage"]
      refute Map.has_key?(validated, :rate_limit)
    end

    test "a key's tools stay out of its metadata and its context", %{ctx: ctx} do
      {:ok, created} =
        create_key(ctx, %{name: "narrow-valid", scope: ["execute"], tools: ["r:local.ship"]})

      {:ok, validated} = ApiKey.validate(instance(), created.api_key)

      assert validated.scope == ["execute"]

      assert ApiKey.context_from_metadata(instance(), validated, :mcp).permissions ==
               MapSet.new([:execute])
    end

    test "returns error for invalid key format", %{ctx: _ctx} do
      assert {:error, :invalid_key_format} = ApiKey.validate(instance(), "invalid_key")
    end

    test "a string with another prefix is no key", %{ctx: _ctx} do
      for prefix <- ["cyfr_zz_", "cyfr_pk_", "cyfr_ak_"] do
        assert {:error, :invalid_key_format} =
                 ApiKey.validate(instance(), prefix <> "abc123456789012345678901")
      end
    end

    test "returns error for non-existent key", %{ctx: _ctx} do
      fake_key = @prefix <> "nonexistent12345678901234"
      assert {:error, :invalid_key} = ApiKey.validate(instance(), fake_key)
    end

    test "returns error for revoked key", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "revoked-key", scope: []})
      Sanctum.TestContext.revoke_key(ctx, "revoked-key")

      assert {:error, :revoked} = ApiKey.validate(instance(), created.api_key)
    end
  end

  describe "IP allowlist" do
    test "creates key with IP allowlist", %{ctx: ctx} do
      {:ok, result} =
        create_key(ctx, %{
          name: "admin-with-ip",
          scope: [],
          ip_allowlist: ["192.168.1.0/24", "10.0.0.1"]
        })

      assert result.name == "admin-with-ip"
    end

    test "validate allows key without IP check when no allowlist", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "no-ip-key", scope: []})

      {:ok, validated} = ApiKey.validate(instance(), created.api_key)
      assert validated.name == "no-ip-key"

      # Also works with explicit IP
      {:ok, validated2} = ApiKey.validate(instance(), created.api_key, client_ip: "1.2.3.4")
      assert validated2.name == "no-ip-key"
    end

    test "validate allows matching IP in allowlist", %{ctx: ctx} do
      {:ok, created} =
        create_key(ctx, %{
          name: "ip-allowed-key",
          scope: [],
          ip_allowlist: ["192.168.1.10", "10.0.0.0/8"]
        })

      # Exact match
      {:ok, validated1} = ApiKey.validate(instance(), created.api_key, client_ip: "192.168.1.10")
      assert validated1.name == "ip-allowed-key"

      # CIDR match
      {:ok, validated2} =
        ApiKey.validate(instance(), created.api_key, client_ip: "10.255.255.255")

      assert validated2.name == "ip-allowed-key"
    end

    test "validate rejects non-matching IP", %{ctx: ctx} do
      {:ok, created} =
        create_key(ctx, %{
          name: "ip-restricted-key",
          scope: [],
          ip_allowlist: ["192.168.1.0/24"]
        })

      assert {:error, :ip_not_allowed} =
               ApiKey.validate(instance(), created.api_key, client_ip: "10.0.0.1")
    end

    test "validate without client_ip fails closed for an allowlisted key", %{ctx: ctx} do
      {:ok, created} =
        create_key(ctx, %{
          name: "ip-key-no-check",
          scope: [],
          ip_allowlist: ["192.168.1.0/24"]
        })

      # No caller-supplied IP is not proof the restriction is satisfied.
      assert {:error, :ip_not_allowed} = ApiKey.validate(instance(), created.api_key)
    end

    test "ip_allowlist is included in list output", %{ctx: ctx} do
      create_key(ctx, %{
        name: "key-with-ips",
        scope: [],
        ip_allowlist: ["192.168.1.0/24"]
      })

      {:ok, keys} = ApiKey.list(ctx)
      key = Enum.find(keys, &(&1.name == "key-with-ips"))

      assert key.ip_allowlist == ["192.168.1.0/24"]
    end
  end

  describe "ip_allowed?/2" do
    test "exact IP match" do
      assert ApiKey.ip_allowed?("192.168.1.10", ["192.168.1.10"])
      refute ApiKey.ip_allowed?("192.168.1.11", ["192.168.1.10"])
    end

    test "CIDR /24 match" do
      assert ApiKey.ip_allowed?("192.168.1.0", ["192.168.1.0/24"])
      assert ApiKey.ip_allowed?("192.168.1.255", ["192.168.1.0/24"])
      refute ApiKey.ip_allowed?("192.168.2.1", ["192.168.1.0/24"])
    end

    test "CIDR /8 match" do
      assert ApiKey.ip_allowed?("10.0.0.1", ["10.0.0.0/8"])
      assert ApiKey.ip_allowed?("10.255.255.255", ["10.0.0.0/8"])
      refute ApiKey.ip_allowed?("11.0.0.1", ["10.0.0.0/8"])
    end

    test "CIDR /32 match (single IP)" do
      assert ApiKey.ip_allowed?("192.168.1.10", ["192.168.1.10/32"])
      refute ApiKey.ip_allowed?("192.168.1.11", ["192.168.1.10/32"])
    end

    test "multiple patterns in allowlist" do
      allowlist = ["192.168.1.0/24", "10.0.0.0/8", "172.16.0.1"]

      assert ApiKey.ip_allowed?("192.168.1.50", allowlist)
      assert ApiKey.ip_allowed?("10.20.30.40", allowlist)
      assert ApiKey.ip_allowed?("172.16.0.1", allowlist)
      refute ApiKey.ip_allowed?("8.8.8.8", allowlist)
    end

    test "empty allowlist rejects all" do
      refute ApiKey.ip_allowed?("192.168.1.10", [])
    end

    test "IPv6 exact match" do
      assert ApiKey.ip_allowed?("2001:db8::1", ["2001:db8::1"])
      refute ApiKey.ip_allowed?("2001:db8::2", ["2001:db8::1"])
    end

    test "IPv6 CIDR /64 match" do
      assert ApiKey.ip_allowed?("2001:db8:85a3::1", ["2001:db8:85a3::/64"])
      assert ApiKey.ip_allowed?("2001:db8:85a3::ffff:ffff:ffff:ffff", ["2001:db8:85a3::/64"])
      refute ApiKey.ip_allowed?("2001:db8:85a4::1", ["2001:db8:85a3::/64"])
    end

    test "IPv6 CIDR /48 match" do
      assert ApiKey.ip_allowed?("2001:db8:abcd::1", ["2001:db8:abcd::/48"])
      assert ApiKey.ip_allowed?("2001:db8:abcd:ffff::1", ["2001:db8:abcd::/48"])
      refute ApiKey.ip_allowed?("2001:db8:abce::1", ["2001:db8:abcd::/48"])
    end

    test "an IPv4-mapped IPv6 address is matched against an IPv4 range by its IPv4 form" do
      assert ApiKey.ip_allowed?("::ffff:10.1.2.3", ["10.0.0.0/8"])
      refute ApiKey.ip_allowed?("::ffff:11.0.0.1", ["10.0.0.0/8"])
    end

    test "IPv6 loopback" do
      assert ApiKey.ip_allowed?("::1", ["::1"])
      refute ApiKey.ip_allowed?("::2", ["::1"])
    end

    test "mixed IPv4 and IPv6 allowlist" do
      allowlist = ["192.168.1.0/24", "2001:db8::/32"]

      assert ApiKey.ip_allowed?("192.168.1.50", allowlist)
      assert ApiKey.ip_allowed?("2001:db8:abcd::1", allowlist)
      refute ApiKey.ip_allowed?("10.0.0.1", allowlist)
      refute ApiKey.ip_allowed?("2001:db9::1", allowlist)
    end

    # Malformed or out-of-range CIDR prefixes must match no address, including the network address.
    test "malformed CIDR fails closed (no fail-open / allowlist widening)" do
      for bad <- [
            "192.168.1.0/99",
            "192.168.1.0/33",
            "192.168.1.0/-1",
            "192.168.1.0/64",
            "192.168.1.0/abc",
            "192.168.1.0/",
            "not-an-ip/24",
            "2001:db8::/129",
            "2001:db8::/-1"
          ] do
        refute ApiKey.ip_allowed?("8.8.8.8", [bad]),
               "#{bad} must not match an arbitrary IP"

        refute ApiKey.ip_allowed?("192.168.1.0", [bad]),
               "#{bad} must not even match its own network address"

        refute ApiKey.ip_allowed?("2001:db8::1", [bad]),
               "#{bad} must not match an arbitrary IPv6"
      end
    end

    test "a malformed entry does not disable a valid sibling entry" do
      allowlist = ["192.168.1.0/99", "10.0.0.0/8"]
      assert ApiKey.ip_allowed?("10.1.2.3", allowlist)
      refute ApiKey.ip_allowed?("8.8.8.8", allowlist)
    end
  end

  # ACCEPTED-RISK DESIGN (do not "fix" this into the inverse): an API key is an
  # athanor credential. The 192-bit hash IS the credential; athanor_id is read
  # back from the stored key row, never from the request, and the tenant is
  # enforced on the resulting Context via Sanctum.TenantPolicy.require_athanor/1
  # (see Sanctum.ApiKey.context_from_metadata/3 and
  # Emissary.Web.Plugs.MCPRequestMetadata). Key validity is intentionally
  # DECOUPLED from the creator's *current* athanor membership — revocation is
  # the control. The consequence (an offboarded person's key keeps athanor
  # access until the key is revoked) is the deliberate model, not an oversight.
  # Cross-tenant isolation for keys is proved separately in the cross-tenant
  # proof suite.
  describe "a key is a standing channel of its athanor" do
    test "it stops when the athanor is archived, and when its creator is denied" do
      n = System.unique_integer([:positive])
      # The creator is a person this server knows, named by their own id.
      {ctx, creator} =
        Sanctum.TestContext.person!(Sanctum.TestContext.local(), %{email: "keys#{n}@example.com"})

      athanor = Sanctum.Test.People.athanor!(creator)
      in_athanor = %{ctx | athanor_id: athanor.id, credential_binding: nil}

      {:ok, %{api_key: key}} =
        create_key(in_athanor, %{name: "chan-#{n}"},
          generation_snapshot: Sanctum.TestContext.snapshot!(in_athanor)
        )

      assert {:ok, _} = ApiKey.validate(instance(), key, [])

      # an archived athanor closes its channels
      Sanctum.TestContext.archive!(athanor.id)
      assert {:error, :channel_closed} = ApiKey.validate(instance(), key, [])
      Sanctum.TestContext.reopen!(athanor.id)

      # a key minted in the reopened athanor works
      {:ok, %{api_key: key}} =
        create_key(in_athanor, %{name: "chan2-#{n}"},
          generation_snapshot: Sanctum.TestContext.snapshot!(in_athanor)
        )

      assert {:ok, _} = ApiKey.validate(instance(), key, [])
      assert {:ok, established} = Sanctum.Caller.establish(instance(), {:api_key, key}, via: :mcp)

      # a creator that names nobody, a person's id or any other shape with
      # no row, closes it at the door and at the revalidation of a context
      # already established under it
      for nobody <- ["local|local|nobody-#{n}", "usr_nobody-#{n}"] do
        creator!("chan2-#{n}", nobody)
        assert {:error, :channel_closed} = ApiKey.validate(instance(), key, [])

        assert {:error, :revoked} =
                 Sanctum.Caller.establish(instance(), {:api_key, key}, via: :mcp)

        assert {:error, :not_standing} =
                 Sanctum.Caller.revalidate_session(%{established | user_id: nobody})
      end

      # one of the server's own principals keeps it, with no person behind
      # it to issue under
      creator!("chan2-#{n}", "_seed")
      assert {:ok, %{credential_binding: nil}} = ApiKey.validate(instance(), key, [])
      assert {:ok, _} = Sanctum.Caller.establish(instance(), {:api_key, key}, via: :mcp)
      creator!("chan2-#{n}", creator.id)

      # the creator's denial, which archives their athanor, revokes its keys
      # for good — the allow that reopens it does not bring a revoked
      # credential back
      {:ok, _} = Sanctum.Tenancy.Users.deny(instance(), creator)
      assert {:error, :revoked} = ApiKey.validate(instance(), key, [])
      {:ok, _} = Sanctum.Tenancy.Users.allow(instance(), creator)
      assert {:error, :revoked} = ApiKey.validate(instance(), key, [])
    end
  end

  # The key named `name` recorded as created by `creator_id`.
  defp creator!(name, creator_id) do
    {1, _} =
      Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.name == ^name),
        set: [created_by: creator_id]
      )

    :ok
  end

  describe "validate without a pre-supplied athanor" do
    test "validate derives the athanor from the DB record", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "ext-validate-key", scope: []})

      {:ok, validated} = ApiKey.validate(instance(), created.api_key)
      assert validated.name == "ext-validate-key"
      assert validated.athanor_id == ctx.athanor_id
    end
  end

  describe "API-key athanor scoping" do
    # API keys are ATHANOR credentials. `validate/2` resolves a key by its
    # globally-unique hash and returns the key's OWN athanor_id from the stored
    # row — it takes no caller athanor and cannot be steered by one. A key
    # minted in athanor A therefore always resolves to a context bound to
    # athanor A and can never be "used as" athanor B. Two keys with the same
    # name in different athanors coexist (no unique-constraint collision).

    setup do
      person = %Context{
        instance: instance(),
        via: :screen,
        permissions: MapSet.new([:*]),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        request_id: nil
      }

      ctx_a = Sanctum.TestContext.issuer!(%{person | user_id: "github|https://github.com|user-x"})
      ctx_b = Sanctum.TestContext.issuer!(%{person | user_id: "github|https://github.com|user-y"})

      {:ok, ctx_a: ctx_a, ctx_b: ctx_b}
    end

    test "key resolves to its own creation athanor, never the caller's (cannot be used as athanor B)",
         %{ctx_a: ctx_a, ctx_b: _ctx_b} do
      {:ok, created} =
        create_key(ctx_a, %{name: "scoped-key", scope: []})

      # validate/2 takes no caller athanor: it returns the key's OWN athanor
      # straight from the stored row — authoritative.
      assert {:ok, meta} = ApiKey.validate(instance(), created.api_key)
      assert meta.athanor_id == ctx_a.athanor_id

      # The shared builder binds the context to the KEY's athanor (A's), not
      # to any caller/request context — so the key cannot operate as athanor
      # B even though an attacker controls the request.
      ctx = ApiKey.context_from_metadata(instance(), meta, :mcp)
      assert ctx.athanor_id == ctx_a.athanor_id
      assert ctx.scope == :athanor
      assert ctx.auth_method == :api_key
    end

    test "context_from_metadata binds to the key row, ignoring the tenancy resolver",
         %{ctx_a: ctx_a} do
      # A key-derived context must never be re-resolved from the creating
      # user's *current* athanor. Point the tenancy resolver at a different
      # athanor and assert the key-derived context is unaffected (the athanor
      # comes from the row).
      original_resolver = Application.get_env(:sanctum, :tenancy_resolver_override)

      Application.put_env(
        :sanctum,
        :tenancy_resolver_override,
        Sanctum.Test.OtherAthanorResolver
      )

      on_exit(fn ->
        if original_resolver,
          do: Application.put_env(:sanctum, :tenancy_resolver_override, original_resolver),
          else: Application.delete_env(:sanctum, :tenancy_resolver_override)
      end)

      {:ok, created} = create_key(ctx_a, %{name: "no-override-key", scope: []})
      {:ok, meta} = ApiKey.validate(instance(), created.api_key)

      ctx = ApiKey.context_from_metadata(instance(), meta, :mcp)
      assert ctx.athanor_id == ctx_a.athanor_id
    end

    test "two keys with the same name in different athanors coexist",
         %{ctx_a: ctx_a, ctx_b: ctx_b} do
      assert {:ok, _} = create_key(ctx_a, %{name: "dup-name", scope: []})

      # Same name in a different athanor is NOT a unique-constraint violation.
      assert {:ok, _} = create_key(ctx_b, %{name: "dup-name", scope: []})
    end
  end

  describe "a stored allowlist that does not read" do
    # A corrupt allowlist is a corrupt security row, not an absent
    # restriction: it admits no address. The listing admits nothing and
    # keeps its display default.
    for {label, stored} <- [
          {"not JSON", ~s(["192.168.1.0/24")},
          {"not a list", ~s({"allow": "192.168.1.0/24"})},
          {"not strings", "[1, 2]"},
          {"empty", ""}
        ] do
      test "#{label} refuses every address", %{ctx: ctx} do
        stored = unquote(stored)
        name = "corrupt-allowlist-#{System.unique_integer([:positive])}"

        {:ok, %{api_key: key}} =
          create_key(ctx, %{name: name, ip_allowlist: ["192.168.1.0/24"]})

        assert {:ok, _} = ApiKey.validate(instance(), key, client_ip: "192.168.1.10")

        Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.name == ^name),
          set: [ip_allowlist: stored]
        )

        log =
          capture_log(fn ->
            assert ApiKey.validate(instance(), key, client_ip: "192.168.1.10") ==
                     {:error, :ip_not_allowed}

            assert ApiKey.validate(instance(), key, client_ip: "10.0.0.1") ==
                     {:error, :ip_not_allowed}

            assert ApiKey.validate(instance(), key, client_ip: nil) == {:error, :ip_not_allowed}

            # The display default: the column as it decodes, nil when it
            # does not.
            displayed =
              case Prima.Json.decode(stored) do
                {:ok, value} -> value
                {:error, :invalid_json} -> nil
              end

            {:ok, keys} = ApiKey.list(ctx)
            assert Enum.find(keys, &(&1.name == name)).ip_allowlist == displayed
          end)

        assert log =~
                 ~r/\[Sanctum\.ApiKey\] stored ip_allowlist is not (valid JSON|a list of strings) \(#{byte_size(stored)} bytes\)/

        if stored != "", do: refute(log =~ stored)
      end
    end

    test "an absent column is no restriction", %{ctx: ctx} do
      name = "absent-allowlist-#{System.unique_integer([:positive])}"
      {:ok, %{api_key: key}} = create_key(ctx, %{name: name, ip_allowlist: ["192.168.1.0/24"]})

      Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.name == ^name),
        set: [ip_allowlist: nil]
      )

      assert {:ok, _} = ApiKey.validate(instance(), key, client_ip: "10.0.0.1")
    end
  end

  describe "sequential operations" do
    test "sequential key operations succeed", %{ctx: ctx} do
      for i <- 1..3 do
        {:ok, _} = create_key(ctx, %{name: "seq-key-#{i}", scope: []})
      end

      {:ok, keys} = ApiKey.list(ctx)
      names = Enum.map(keys, & &1.name)

      for i <- 1..3 do
        assert "seq-key-#{i}" in names
      end
    end
  end

  describe "issuing a key is a sensitive change" do
    test "minted or rotated from a session with no proof, it answers the signal and mints nothing",
         %{ctx: ctx} do
      assert {:error, {:confirmation_required, %{id: id, operation: "key.create"}}} =
               ApiKey.create(ctx, %{name: "unproven", scope: []})

      assert is_binary(id)
      assert {:ok, []} = ApiKey.list(ctx)

      # A request that could make or replace no key asks for no confirmation.
      assert {:error, {:unknown_permission, nil}} =
               ApiKey.create(ctx, %{name: "unproven", scope: [nil, "*"]})

      assert {:error, {:invalid_tool, "ship"}} =
               ApiKey.create(ctx, %{name: "unproven", tools: ["ship"]})

      assert {:error, :not_found} = ApiKey.rotate(ctx, "no-such-key")

      {:ok, _} = create_key(ctx, %{name: "proven", scope: []})

      assert {:error, {:confirmation_required, %{operation: "key.rotate"}}} =
               ApiKey.rotate(ctx, "proven")

      assert {:ok, [%{name: "proven"}]} = ApiKey.list(ctx)
    end

    # Revoked and made again under its name while the question stood, the key
    # is another one, and the answer was not of it.
    test "a rotation confirmed of one key never replaces another that took its name",
         %{ctx: ctx} do
      {:ok, _} = create_key(ctx, %{name: "twin", scope: []})
      {:ok, %{id: first}} = ApiKey.get(ctx, "twin")
      me = self()

      # The person answers; before the change is repeated the name is another key's.
      answer =
        Sanctum.TestContext.confirming(ctx, fn asking ->
          if asking.confirmation_id do
            :ok = ApiKey.revoke(ctx, "twin", first)
            {:ok, second} = create_key(ctx, %{name: "twin", scope: []})
            send(me, {:second, second.api_key})
          end

          ApiKey.rotate(asking, "twin")
        end)

      assert_received {:second, second}
      assert {:error, _} = answer
      assert {:ok, %{name: "twin"}} = ApiKey.validate(instance(), second)
    end

    test "the confirmation asked shows what the key may do and the tools it may run",
         %{ctx: ctx} do
      assert {:error, {:confirmation_required, %{id: secret}}} =
               ApiKey.create(ctx, %{
                 name: "narrow",
                 scope: ["execute", "admin"],
                 tools: ["r:local.ship", "t:local.fetch", "r:local.ship"]
               })

      {:ok, record} =
        Arca.PendingConfirmations.get(Context.actor(ctx), Prima.Confirmation.ref(secret))

      assert %{
               "operation" => "key.create",
               "resource" => "narrow",
               "details" => %{
                 "scope" => ["Run tools", "Manage keys, webhooks, programs and MCP servers"],
                 "tools" => ["r:local.ship", "t:local.fetch"]
               }
             } = Jason.decode!(record.preview)

      # A key with no tools named runs any tool, and
      # holds the first preset's permissions when none are named.
      assert {:error, {:confirmation_required, %{id: secret}}} =
               ApiKey.create(ctx, %{name: "plain"})

      {:ok, record} =
        Arca.PendingConfirmations.get(Context.actor(ctx), Prima.Confirmation.ref(secret))

      assert Jason.decode!(record.preview)["details"] == %{
               "scope" =>
                 for(
                   {name, what} <- ApiKey.permissions(),
                   name in ["execute", "entry_read", "storage_read"],
                   do: what
                 )
             }
    end

    test "a confirmation proves its one key: another name asks again", %{ctx: ctx} do
      confirmed =
        Sanctum.TestContext.confirmed(
          ctx,
          :credential_issuance,
          Sanctum.TestContext.key_creation(%{name: "one", scope: []})
        )

      assert {:error, {:confirmation_required, _}} =
               ApiKey.create(confirmed, %{name: "two", scope: []})

      assert {:ok, %{name: "one"}} = ApiKey.create(confirmed, %{name: "one", scope: []})
    end

    test "a key is revoked from a session alone", %{ctx: ctx} do
      {:ok, created} = create_key(ctx, %{name: "revoked-by-session", scope: []})

      assert :ok =
               Sanctum.TestContext.revoke_key(%{ctx | confirmation_id: nil}, "revoked-by-session")

      assert {:error, :revoked} = ApiKey.validate(instance(), created.api_key, [])
    end
  end

  # ---------------------------------------------------------------------------
  # A declared restore
  # ---------------------------------------------------------------------------

  # The declared restore as the boot runs it (`Arca.SecurityTransitions`):
  # every unrevoked key suspended. Answers the restore id.
  defp declared_restore! do
    {:ok, restore_id} =
      Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance()), :none)

    {:ok, %{restore_id: ^restore_id}} = Arca.SecurityTransitions.restore(instance(), slot: :none)
    restore_id
  end

  defp suspend!(%Context{athanor_id: athanor_id}, name) do
    {1, _} =
      Arca.Repo.update_all(
        from(k in Arca.Schemas.ApiKey,
          where: k.athanor_id == ^athanor_id and k.name == ^name and k.revoked == false
        ),
        set: [suspended: true]
      )

    :ok
  end

  defp key_id!(ctx, name) do
    {:ok, %{id: id}} = ApiKey.get(ctx, name)
    id
  end

  defp stored_key(id), do: Arca.Repo.get!(Arca.Schemas.ApiKey, id)

  defp reenable_confirmed(ctx, key_id) do
    Sanctum.TestContext.confirming(ctx, &ApiKey.reenable(&1, key_id))
  end

  describe "a key a declared restore suspended" do
    test "authenticates nothing, and its refusal says it waits", %{ctx: ctx} do
      {:ok, %{api_key: raw}} = create_key(ctx, %{name: "restored", scope: []})
      assert {:ok, _} = ApiKey.validate(instance(), raw, [])

      assert {:ok, _} =
               Sanctum.Caller.establish(instance(), {:api_key, raw},
                 client_ip: "127.0.0.1",
                 via: :mcp
               )

      declared_restore!()

      assert {:error, :suspended} = ApiKey.validate(instance(), raw, [])

      assert {:error, :suspended} =
               Sanctum.Caller.establish(instance(), {:api_key, raw},
                 client_ip: "127.0.0.1",
                 via: :mcp
               )
    end

    test "derives no credential, and a context built from it does not revalidate", %{ctx: ctx} do
      {:ok, %{api_key: raw}} = create_key(ctx, %{name: "held", scope: []})

      {:ok, key_ctx} =
        Sanctum.Caller.establish(instance(), {:api_key, raw}, client_ip: "127.0.0.1", via: :mcp)

      key_ctx = %{key_ctx | client_ip: "127.0.0.1"}

      claims =
        Map.merge(key_ctx.credential_binding, %{
          user_id: key_ctx.user_id,
          athanor_id: key_ctx.athanor_id
        })

      assert {:ok, _} = Sanctum.Caller.derived_standing(instance(), claims, entry: :loopback)
      assert {:ok, _} = Sanctum.Caller.revalidate_session(key_ctx)

      # Suspended alone, generations untouched: the key row is what refuses.
      :ok = suspend!(ctx, "held")

      assert {:error, :not_standing} =
               Sanctum.Caller.derived_standing(instance(), claims, entry: :loopback)

      assert {:error, :unauthenticated} = Sanctum.Caller.revalidate_session(key_ctx)
    end

    test "is listed as suspended, by the id that re-enables it", %{ctx: ctx} do
      {:ok, _} = create_key(ctx, %{name: "held", scope: []})
      {:ok, _} = create_key(ctx, %{name: "live", scope: []})
      :ok = suspend!(ctx, "held")

      {:ok, keys} = ApiKey.list(ctx)
      by_name = Map.new(keys, &{&1.name, &1})

      assert %{suspended: true, id: "key_" <> _} = by_name["held"]
      assert %{suspended: false} = by_name["live"]
      assert {:ok, %{suspended: true}} = ApiKey.get(ctx, "held")
    end

    test "is not rotated: its successor would stand unsuspended", %{ctx: ctx} do
      {:ok, %{api_key: raw}} = create_key(ctx, %{name: "held", scope: []})
      id = key_id!(ctx, "held")
      :ok = suspend!(ctx, "held")

      assert {:error, :suspended} = rotate_key(ctx, "held")
      assert %{suspended: true, revoked: false} = stored_key(id)
      assert {:error, :suspended} = ApiKey.validate(instance(), raw, [])
    end
  end

  describe "reenable/2" do
    setup %{ctx: ctx} do
      {:ok, %{api_key: raw}} = create_key(ctx, %{name: "held", scope: []})
      id = key_id!(ctx, "held")
      :ok = suspend!(ctx, "held")
      %{raw: raw, key_id: id}
    end

    test "asks the person's fresh confirmation, then the key authenticates again", %{
      ctx: ctx,
      raw: raw,
      key_id: id
    } do
      assert {:error, {:confirmation_required, _}} =
               ApiKey.reenable(%{ctx | confirmation_id: nil}, id)

      assert %{suspended: true} = stored_key(id)

      assert {:ok, %{id: ^id, name: "held", suspended: false}} = reenable_confirmed(ctx, id)
      assert %{suspended: false, revoked: false} = stored_key(id)
      assert {:ok, %{name: "held"}} = ApiKey.validate(instance(), raw, [])
    end

    test "another person's key is not found, and asks no confirmation", %{key_id: id} do
      other =
        Sanctum.TestContext.issuer!(
          %{Sanctum.TestContext.local() | user_id: "local|local|other"},
          %{
            email: "other@example.com"
          }
        )

      assert {:error, :not_found} =
               ApiKey.reenable(%{other | confirmation_id: nil}, id)

      assert %{suspended: true} = stored_key(id)
    end

    test "a revoked key is never revived, and a standing key is not suspended", %{
      ctx: ctx,
      key_id: id
    } do
      :ok = Sanctum.TestContext.revoke_key(ctx, "held")

      assert {:error, :revoked} =
               ApiKey.reenable(%{ctx | confirmation_id: nil}, id)

      assert %{revoked: true} = stored_key(id)

      {:ok, _} = create_key(ctx, %{name: "live", scope: []})
      live = key_id!(ctx, "live")

      assert {:error, :not_suspended} =
               ApiKey.reenable(%{ctx | confirmation_id: nil}, live)
    end
  end

  # A key minted, or rotated, as a person does it: the fresh confirmation
  # its issuance needs, proven by the person's passkey, and then the call
  # (`Sanctum.TestContext.confirmed/3`).
  defp create_key(ctx, opts, issuance \\ []) do
    confirmed =
      Sanctum.TestContext.confirmed(
        ctx,
        :credential_issuance,
        Sanctum.TestContext.key_creation(opts)
      )

    ApiKey.create(confirmed, opts, issuance)
  end

  defp rotate_key(ctx, name, issuance \\ []) do
    ctx |> Sanctum.TestContext.confirmed_rotation(name) |> ApiKey.rotate(name, issuance)
  end
end
