# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentFeaturesAdmissionTest do
  @moduledoc """
  A reagent whose component uses a feature the runtime refuses
  (`Prima.ComponentFeatures`) is never stored as runnable: a publish and a
  registration from the stored tree both refuse it, leaving no row and,
  for a publish, no bytes, in a sentence naming its digest; a reagent that
  uses none is admitted. Every component committed to this tree passes
  the same check, except the hostile guests that use a refused feature on
  purpose: refused for its feature, or, for a feature the validator's own
  defaults leave off, as invalid WebAssembly, as the JSON form's boundary
  fixture is for its error-context type. That the runtime refuses one
  again before compiling it is the runner's (`apps/locus/runner/tests/engine.rs`).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Compendium.{ComponentPath, Registry}

  @root Path.expand("../../../..", __DIR__)
  @hostile Path.join(@root, "tests/wasm/hostile")
  @refused ~w(gc_alloc exception_throw externref_table atomic_fence shared_memory)

  # The guests whose feature the validator's defaults leave off, which the
  # check answers as invalid WebAssembly.
  @invalid ~w(stackful_lift async_cancel error_context thread_index legacy_try)

  # The JSON form's boundary fixture (tests/wasm/json_form/build.sh): one
  # export per type of json_form.json's types cases, error-context among
  # them, which the validator's defaults leave off. It is compiled by the
  # runner's boundary tests and never registered.
  @fixtures_invalid ~w(tests/wasm/json_form/types.wasm)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "cyfr_features_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    base = Application.fetch_env!(:arca, :base_path)
    Application.put_env(:arca, :base_path, dir)

    on_exit(fn ->
      Application.put_env(:arca, :base_path, base)
      File.rm_rf!(dir)
    end)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp guest(name), do: File.read!(Path.join(@hostile, "#{name}.wasm"))

  defp sentence(digest), do: Prima.Refusal.message({:reagent_feature_refused, digest})

  test "a publish refuses a reagent using a refused feature, and stores nothing of it",
       %{ctx: ctx} do
    for name <- @refused do
      bytes = guest(name)
      digest = Prima.Digest.sha256(bytes)
      metadata = %{name: String.replace(name, "_", "-"), version: "1.0.0"}

      capture_log(fn ->
        assert Registry.publish_bytes(ctx, bytes, metadata) ==
                 {:error, {:reagent_feature_refused, digest}}
      end)

      assert {:error, _} = Registry.get(ctx, metadata.name, "1.0.0", "local", "r")
      assert {:error, _} = Registry.get_blob(ctx, digest)

      assert {:error, _} =
               Arca.get(
                 Sanctum.Context.actor(ctx),
                 ComponentPath.wasm_path("local", metadata.name, "1.0.0")
               )

      assert %Prima.Refusal{class: :invalid_argument, message: message} =
               Prima.Refusal.classify({:reagent_feature_refused, digest})

      assert message == sentence(digest)
    end

    # The test guest uses none of them, and is admitted with its WIT folder.
    wasm = Cyfr.Test.Guests.wasm(:reagent)

    wit = Cyfr.Test.Guests.unit_files(:reagent)

    assert {:ok, %{digest: digest}} =
             Registry.publish_bytes(ctx, wasm, %{name: "admitted", version: "1.0.0"},
               unit_files: wit
             )

    assert digest == Prima.Digest.sha256(wasm)
  end

  test "a registration from the stored tree refuses it and leaves no row", %{ctx: ctx} do
    bytes = guest("gc_alloc")
    segments = ComponentPath.version_dir("r", "local", "gc-alloc", "0.1.0")

    Arca.Test.UnitFixtures.lay_unit!(ctx, segments, [
      {ComponentPath.manifest_name(), Jason.encode!(%{"version" => "0.1.0"})},
      {ComponentPath.wasm_name(), bytes}
    ])

    capture_log(fn ->
      assert Registry.register_from_arca(ctx, segments) ==
               {:error, {:reagent_feature_refused, Prima.Digest.sha256(bytes)}}
    end)

    assert {:error, _} = Registry.get(ctx, "gc-alloc", "0.1.0", "local", "r")
  end

  test "every committed component passes, except the guests that use a refused feature" do
    # The list is every `.wasm` git tracks here, read from the tree, and
    # the two agree, so a component added anywhere is checked.
    found =
      @root
      |> Path.join("**/*.wasm")
      |> Path.wildcard()
      |> Enum.reject(&String.contains?(&1, ["/deps/", "/_build/", "/node_modules/", "/_tools/"]))
      |> Enum.map(&Path.relative_to(&1, @root))
      |> Enum.sort()

    # git runs with PATH alone of this environment.
    env = for {name, _} <- System.get_env(), name != "PATH", do: {name, nil}
    {tracked, 0} = System.cmd("git", ["-C", @root, "ls-files", "*.wasm"], env: env)
    assert found == tracked |> String.split("\n", trim: true) |> Enum.sort()

    refused =
      for path <- found, Path.basename(path, ".wasm") in @refused, do: path

    invalid =
      for path <- found,
          Path.basename(path, ".wasm") in @invalid or path in @fixtures_invalid,
          do: path

    assert length(refused) == length(@refused)
    assert length(invalid) == length(@invalid) + length(@fixtures_invalid)

    for path <- found, path not in refused and path not in invalid do
      assert Prima.ComponentFeatures.check(File.read!(Path.join(@root, path))) == :ok, path
    end

    capture_log(fn ->
      for path <- refused do
        assert {:error, {:reagent_feature_refused, _digest}} =
                 Prima.ComponentFeatures.check(File.read!(Path.join(@root, path))),
               path
      end

      for path <- invalid do
        assert {:error, {:component_invalid, _digest}} =
                 Prima.ComponentFeatures.check(File.read!(Path.join(@root, path))),
               path
      end
    end)
  end
end
