# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ShippedTincturesTest do
  @moduledoc """
  The shipped tincture that is no desktop, weather-lookup 0.5.0, ships one
  version under `seed/entries/local/t`, and a fill registers it as the
  tincture `t:local.<name>:<version>` with the manifest it ships. It reaches wttr.in through the shipped
  http reagent: its manifest declares no `connect` and names
  `r:local.http:2.0.4` as its one dependency, and its page asks that
  reagent's `api#fetch`.
  """
  use ExUnit.Case, async: false

  alias Arca.EntryStorage

  @repo_tinctures Path.expand("../../../../seed/entries/local/t", __DIR__)
  @shipped [{"weather-lookup", "0.5.0"}]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_shipped_tinctures_#{System.unique_integer([:positive])}")

    seed = Path.join(test_dir, "seed")
    File.mkdir_p!(Path.join(seed, "entries/local/t"))
    on_exit(fn -> File.rm_rf!(test_dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(test_dir, "data")})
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

  # What the repository's seed holds under `local/t`, each at its newest
  # version, with whether it is a desktop.
  defp seeded do
    for name <- @repo_tinctures |> File.ls!() |> Enum.sort() do
      version = @repo_tinctures |> Path.join(name) |> File.ls!() |> Enum.sort() |> List.last()
      {name, version, Map.has_key?(shipped_manifest(name, version)["tincture"], "canvas")}
    end
  end

  test "the seed holds these tinctures and no other that is not a desktop" do
    assert for({name, version, false} <- seeded(), do: {name, version}) == @shipped
    assert for({name, _version, true} <- seeded(), do: name) == ~w(canvas kanban overview village)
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

    {:ok, rows} = EntryStorage.list_entries(actor, limit: :none)

    assert rows |> Enum.map(&{&1.publisher, &1.kind, &1.name, &1.version}) |> Enum.sort() ==
             for({name, version} <- @shipped, do: {"local", "t", name, version})

    for {name, version} <- @shipped do
      assert {:ok, row} = EntryStorage.get_entry(actor, name, version, "local", "t")
      assert Jason.decode!(row.manifest) == shipped_manifest(name, version)

      assert EntryStorage.get_entry(actor, name, version, "local", "r") ==
               {:error, :not_found}
    end
  end

  test "weather-lookup reaches wttr.in through the http reagent 2.0.4",
       %{seed: seed, ctx: ctx} do
    ship!(seed)
    fill!(ctx)
    actor = Sanctum.Context.actor(ctx)

    {:ok, row} = EntryStorage.get_entry(actor, "weather-lookup", "0.5.0", "local", "t")
    manifest = Jason.decode!(row.manifest)

    refute Map.has_key?(manifest["tincture"], "connect")
    assert manifest["dependencies"] == %{"static" => ["r:local.http:2.0.4"]}

    page = File.read!(Path.join([@repo_tinctures, "weather-lookup", "0.5.0", "app.js"]))
    assert page =~ "https://wttr.in/"
    assert page =~ ~s|cyfr.invoke("r:local.http:2.0.4", "api#fetch"|
  end

  # On a phone's card the city's box gives way and the button keeps its
  # width, so Search stays inside the card.
  test "weather-lookup's Search button fits a phone's card" do
    css = File.read!(Path.join([@repo_tinctures, "weather-lookup", "0.5.0", "style.css"]))

    rule = fn selector ->
      Regex.run(~r/#{selector}\s*\{([^}]*)\}/, css, capture: :all_but_first)
    end

    assert [input] = rule.("#city-input")
    assert input =~ ~r/(^|;|\s)min-width:\s*0;/
    assert [button] = rule.("#search-btn")
    assert button =~ ~r/(^|;|\s)flex-shrink:\s*0;/
  end
end
