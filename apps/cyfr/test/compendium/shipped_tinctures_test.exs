# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ShippedTincturesTest do
  @moduledoc """
  The shipped tinctures that are not desktops, vault and weather-lookup,
  each ship one version, 0.2.0, under `seed/entries/local/t`, and a fill
  registers each as the tincture `t:local.<name>:0.2.0` with the manifest
  it ships. weather-lookup reaches wttr.in itself, from its own frame: its
  manifest grants that host and names no reagent it depends on.
  """
  use ExUnit.Case, async: false

  alias Arca.ComponentStorage

  @repo_tinctures Path.expand("../../../../seed/entries/local/t", __DIR__)
  @shipped [{"vault", "0.2.0"}, {"weather-lookup", "0.2.0"}]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_shipped_tinctures_#{System.unique_integer([:positive])}")

    seed = Path.join(test_dir, "seed")
    File.mkdir_p!(Path.join(seed, "entries/local/t"))
    on_exit(fn -> File.rm_rf!(test_dir) end)
    Prima.Test.Env.put_app_env(:arca, :base_path, Path.join(test_dir, "data"))
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)

    {:ok, seed: seed, ctx: Sanctum.TestContext.local()}
  end

  # The seed ships each tincture's one version, copied from the repository's.
  defp ship!(seed) do
    for {name, version} <- @shipped do
      target = Path.join([seed, "entries/local/t", name, version])
      File.mkdir_p!(target)
      File.cp_r!(Path.join([@repo_tinctures, name, version]), target)
    end
  end

  # The athanor filled as a fill fills it: what the seed ships copied in
  # and the scan minting its rows.
  defp fill!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, _copied} = Arca.Overlay.materialize_shipped(actor, "entries")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
  end

  defp shipped_manifest(name, version) do
    [@repo_tinctures, name, version, "cyfr-manifest.json"]
    |> Path.join()
    |> File.read!()
    |> Jason.decode!()
  end

  test "the seed ships each tincture at its one version and no other" do
    for {name, version} <- @shipped do
      assert File.ls!(Path.join(@repo_tinctures, name)) == [version], name
    end
  end

  test "a fill registers each as a tincture at its one version, with the manifest it ships",
       %{seed: seed, ctx: ctx} do
    ship!(seed)
    fill!(ctx)
    actor = Sanctum.Context.actor(ctx)

    {:ok, rows} = ComponentStorage.list_components(actor, limit: :none)

    assert rows |> Enum.map(&{&1.publisher, &1.kind, &1.name, &1.version}) |> Enum.sort() ==
             for({name, version} <- @shipped, do: {"local", "t", name, version})

    for {name, version} <- @shipped do
      assert {:ok, row} = ComponentStorage.get_component(actor, name, version, "local", "t")
      assert Jason.decode!(row.manifest) == shipped_manifest(name, version)

      assert ComponentStorage.get_component(actor, name, version, "local", "r") ==
               {:error, :not_found}
    end
  end

  test "weather-lookup reaches wttr.in from its own frame and depends on no reagent",
       %{seed: seed, ctx: ctx} do
    ship!(seed)
    fill!(ctx)
    actor = Sanctum.Context.actor(ctx)

    {:ok, row} = ComponentStorage.get_component(actor, "weather-lookup", "0.2.0", "local", "t")
    manifest = Jason.decode!(row.manifest)

    assert manifest["tincture"]["connect"] == ["wttr.in"]
    assert manifest["dependencies"] == %{"static" => []}

    page = File.read!(Path.join([@repo_tinctures, "weather-lookup", "0.2.0", "app.js"]))
    assert page =~ "https://wttr.in/"
    refute page =~ "cyfr.invoke("
  end
end
