# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.CacheTest do
  use ExUnit.Case

  alias Arca.Test.SuiteBoot
  alias Compendium.OCI.Cache

  describe "blob operations" do
    test "put and get blob" do
      content = :crypto.strong_rand_bytes(256)
      digest = Prima.Digest.sha256(content)

      assert :ok = Cache.put_blob(SuiteBoot.instance(), digest, content)
      assert {:ok, ^content} = Cache.get_blob(SuiteBoot.instance(), digest)
    end

    test "get_blob returns :miss for uncached digest" do
      assert :miss =
               Cache.get_blob(
                 SuiteBoot.instance(),
                 "sha256:0000000000000000000000000000000000000000000000000000000000000000"
               )
    end

    test "get_blob returns :miss for invalid digest format" do
      assert :miss = Cache.get_blob(SuiteBoot.instance(), "invalid")
    end

    test "detects corrupted cache entries" do
      content = "test content"
      digest = Prima.Digest.sha256(content)
      Cache.put_blob(SuiteBoot.instance(), digest, content)

      # `put_blob/2` writes whatever bytes it is given at the path the digest
      # names — it does not verify them — so storing the wrong content under a
      # digest IS the corruption, without reaching around Arca for a real path.
      Cache.put_blob(SuiteBoot.instance(), digest, "corrupted data")

      assert :miss = Cache.get_blob(SuiteBoot.instance(), digest)
      # The corrupt entry is removed on detection, not left to be re-read.
      refute Arca.exists?(Prima.Actor.system(SuiteBoot.instance()), blob_segments(digest))
    end

    defp blob_segments("sha256:" <> hex), do: ["cache", "oci", "blobs", "sha256", hex]
  end

  describe "manifest operations" do
    test "put and get manifest" do
      registry = "ghcr.io"
      repo = "cyfr/r/test"
      tag = "1.0.0"
      manifest = ~s({"schemaVersion":2})
      digest = "sha256:abc123"

      assert :ok = Cache.put_manifest(SuiteBoot.instance(), registry, repo, tag, manifest, digest)

      assert {:ok, ^manifest, ^digest} =
               Cache.get_manifest(SuiteBoot.instance(), registry, repo, tag)
    end

    test "get_manifest returns :miss for uncached" do
      assert :miss = Cache.get_manifest(SuiteBoot.instance(), "unknown.io", "test/repo", "latest")
    end
  end

  describe "the entitlement memo" do
    setup do
      {:ok, registry: "memo-#{System.unique_integer([:positive])}.example"}
    end

    test "is one credential's, for one repository", %{registry: registry} do
      refute Cache.entitled?(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")
      assert :ok = Cache.entitle(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")
      assert Cache.entitled?(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")

      refute Cache.entitled?(SuiteBoot.instance(), "cred_b", registry, "alice/r/x")
      refute Cache.entitled?(SuiteBoot.instance(), "anonymous", registry, "alice/r/x")
      refute Cache.entitled?(SuiteBoot.instance(), "cred_a", registry, "alice/r/y")
      refute Cache.entitled?(SuiteBoot.instance(), "cred_a", "other.example", "alice/r/x")
    end

    test "is forgotten when the registry refuses", %{registry: registry} do
      :ok = Cache.entitle(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")
      :ok = Cache.entitle(SuiteBoot.instance(), "cred_b", registry, "alice/r/x")
      assert :ok = Cache.forget_entitlement(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")

      refute Cache.entitled?(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")
      assert Cache.entitled?(SuiteBoot.instance(), "cred_b", registry, "alice/r/x")
    end

    test "stands for five minutes and is never written to storage", %{registry: registry} do
      before = System.monotonic_time(:millisecond)
      :ok = Cache.entitle(SuiteBoot.instance(), "cred_a", registry, "alice/r/x")
      later = System.monotonic_time(:millisecond)

      assert [{_key, true, expires_at}] =
               :ets.match_object(
                 Arca.Cache.table_name(),
                 {{:oci_entitlement, registry, :_, :_}, :_, :_}
               )

      # Five minutes from the write, which the two clock reads bracket:
      # they may fall in different milliseconds.
      assert expires_at in (before + 300_000)..(later + 300_000)

      refute Arca.exists?(Prima.Actor.system(SuiteBoot.instance()), [
               "cache",
               "oci",
               "entitlements"
             ])
    end
  end

  describe "layout" do
    test "the cache lives under a global root — never a tenant's tree" do
      content = "layout-witness"
      digest = Prima.Digest.sha256(content)
      Cache.put_blob(SuiteBoot.instance(), digest, content)

      ctx = Sanctum.system_context(SuiteBoot.instance())
      {:ok, leaves} = Arca.list_recursive(Sanctum.Context.actor(ctx), ["cache"])

      assert leaves != []

      for leaf <- leaves do
        assert hd(leaf) in Arca.Storage.global_prefixes()
      end
    end
  end
end
