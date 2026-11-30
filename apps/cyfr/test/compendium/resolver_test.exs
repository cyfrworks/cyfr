# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ResolverTest do
  use ExUnit.Case, async: false

  alias Compendium.Resolver
  alias Compendium.Registry

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_resolver_test_#{:rand.uniform(100_000)}")
    File.mkdir_p!(test_dir)
    prev_base = Application.fetch_env!(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_dir)

    ctx = Sanctum.TestContext.local()

    on_exit(fn ->
      Application.put_env(:arca, :base_path, prev_base)
      File.rm_rf!(test_dir)
    end)

    {:ok, test_dir: test_dir, ctx: ctx}
  end

  # A reagent of the test guest, its WIT folder under `wit/`.
  defp register_reagent(ctx, name, version) do
    {:ok, row} =
      Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: name, version: version, description: "Test reagent"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    row
  end

  describe "resolve/2 with already-pinned ref" do
    test "passes through exact version refs", %{ctx: ctx} do
      register_reagent(ctx, "claude", "0.1.0")

      assert {:ok, "r:local.claude:0.1.0", metadata} =
               Resolver.resolve(ctx, "r:local.claude:0.1.0")

      assert metadata.was_resolved == false
      assert metadata.resolved_from == "r:local.claude:0.1.0"
      assert metadata.resolved_to == "r:local.claude:0.1.0"
    end
  end

  describe "resolve/2 with version-less ref" do
    test "resolves to latest version", %{ctx: ctx} do
      register_reagent(ctx, "claude", "0.1.0")

      assert {:ok, resolved, metadata} = Resolver.resolve(ctx, "r:local.claude")
      assert resolved == "r:local.claude:0.1.0"
      assert metadata.was_resolved == true
      assert metadata.resolved_from == "r:local.claude"
      assert metadata.resolved_to == "r:local.claude:0.1.0"
      assert %DateTime{} = metadata.resolved_at
    end

    test "resolves to latest among multiple versions", %{ctx: ctx} do
      register_reagent(ctx, "claude", "0.1.0")
      register_reagent(ctx, "claude", "0.2.0")

      assert {:ok, resolved, _metadata} = Resolver.resolve(ctx, "r:local.claude")
      # get_latest returns the highest semver version, which should be 0.2.0
      assert resolved == "r:local.claude:0.2.0"
    end

    test "resolves within the reference's kind: a reagent's name is no tincture", %{ctx: ctx} do
      register_reagent(ctx, "claude", "0.1.0")

      assert {:error, {:not_found, {:component, "t:local.claude"}}} =
               Resolver.resolve(ctx, "t:local.claude")
    end
  end

  describe "resolve/2 error cases" do
    test "errors when the kind's letter is missing", %{ctx: ctx} do
      assert {:error, msg} = Resolver.resolve(ctx, "local.claude")
      assert msg =~ "begins with its kind"
    end

    test "refuses a word or a reserved letter in place of the kind's letter", %{ctx: ctx} do
      for ref <- ["reagent:local.claude:0.1.0", "c:local.claude"] do
        assert {:error, msg} = Resolver.resolve(ctx, ref)
        assert msg =~ "is not a kind"
      end

      assert {:error, msg} = Resolver.resolve(ctx, "s:local.claude")
      assert msg =~ "reserved for scrolls"
    end

    test "errors when the entry is not found", %{ctx: ctx} do
      assert {:error, {:not_found, {:component, "r:local.nonexistent"}} = reason} =
               Resolver.resolve(ctx, "r:local.nonexistent")

      assert Prima.Refusal.message(reason) =~ "Entry not found"
    end

    test "errors on empty ref", %{ctx: ctx} do
      assert {:error, _} = Resolver.resolve(ctx, "")
    end
  end
end
