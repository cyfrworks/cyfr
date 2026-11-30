# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentValidationTest do
  use ExUnit.Case, async: false

  # Entry-identity validation lives with the registry (the entry domain),
  # not the Arca storage layer — Arca persists already-validated attributes.
  alias Compendium.{ComponentPath, Registry}

  @wasm Cyfr.Test.Guests.wasm(:reagent)

  # A core module exporting `sum` and `multiply`: valid WebAssembly, but no
  # component.
  @core_module File.read!(Path.join(__DIR__, "../../../../tests/wasm/math.wasm"))

  @valid_attrs %{name: "my-tool", version: "1.0.0", publisher: "local"}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    original_base_path = Application.fetch_env!(:arca, :base_path)
    on_exit(fn -> Application.put_env(:arca, :base_path, original_base_path) end)

    test_path = Path.join(System.tmp_dir!(), "component_validation_#{:rand.uniform(1_000_000)}")
    on_exit(fn -> File.rm_rf!(test_path) end)
    Application.put_env(:arca, :base_path, test_path)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # A reagent's publish with the test guest's WIT folder, under `wit/`.
  defp publish(ctx, bytes, attrs) do
    Registry.publish_bytes(ctx, bytes, attrs, unit_files: Cyfr.Test.Guests.unit_files(:reagent))
  end

  # Nothing of `my-tool` was written: no reagent row and no version directory.
  defp refute_written(ctx) do
    assert {:error, :not_found} = Registry.get(ctx, "my-tool", "1.0.0", "local", "r")

    refute Arca.exists?(
             Sanctum.Context.actor(ctx),
             ComponentPath.version_dir("r", "local", "my-tool", "1.0.0")
           )
  end

  describe "publishing a reagent's identity" do
    test "accepts valid attributes", %{ctx: ctx} do
      assert {:ok, %{name: "my-tool", version: "1.0.0"}} = publish(ctx, @wasm, @valid_attrs)
    end

    test "refuses a missing or empty name or version", %{ctx: ctx} do
      for key <- [:name, :version] do
        assert {:error, {:missing_required, ^key}} =
                 publish(ctx, @wasm, Map.delete(@valid_attrs, key))

        assert {:error, {:missing_required, ^key}} =
                 publish(ctx, @wasm, %{@valid_attrs | key => ""})
      end
    end

    test "refuses an invalid name, version or publisher", %{ctx: ctx} do
      for {key, value} <- [
            name: "MY_CAPS",
            version: "not-semver",
            publisher: "UPPER_CASE"
          ] do
        assert {:error, _} = publish(ctx, @wasm, %{@valid_attrs | key => value}),
               "#{key} #{inspect(value)} was accepted"
      end
    end

    test "refuses a core module as one, writing nothing", %{ctx: ctx} do
      assert {:error, {:core_module, message}} = publish(ctx, @core_module, @valid_attrs)

      assert message =~ "core WebAssembly module, not a component"
      refute_written(ctx)
    end

    test "refuses a reagent without its WIT folder, writing nothing", %{ctx: ctx} do
      assert {:error, {:wit_mismatch, _path}} = Registry.publish_bytes(ctx, @wasm, @valid_attrs)

      refute_written(ctx)
    end

    test "refuses a manifest of another kind or an invalid publisher before the unit is written",
         %{ctx: ctx} do
      tincture = Jason.encode!(%{"tincture" => %{}})

      assert {:error, {:manifest_identity_mismatch, _}} =
               publish(ctx, @wasm, Map.put(@valid_attrs, :manifest, tincture))

      refute_written(ctx)

      assert {:error, {:invalid_publisher, _}} =
               publish(ctx, @wasm, %{@valid_attrs | publisher: "UPPER_CASE"})

      assert {:error, :not_found} = Registry.get(ctx, "my-tool", "1.0.0", "UPPER_CASE", "r")
    end
  end
end
