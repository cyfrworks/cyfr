# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ShippedTincturesTest do
  @moduledoc """
  The shipped tinctures that are not desktops, vault 0.3.0 and
  weather-lookup 0.4.0, each ship one version under `seed/entries/local/t`,
  and a fill registers each as the tincture `t:local.<name>:<version>` with
  the manifest it ships. weather-lookup reaches wttr.in through the shipped
  http reagent: its manifest declares no `connect` and names
  `r:local.http:2.0.4` as its one dependency, and its page asks that
  reagent's `api#fetch`.
  """
  use ExUnit.Case, async: false

  alias Arca.EntryStorage

  @repo_tinctures Path.expand("../../../../seed/entries/local/t", __DIR__)
  @shipped [{"vault", "0.3.0"}, {"weather-lookup", "0.4.0"}]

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

    {:ok, row} = EntryStorage.get_entry(actor, "weather-lookup", "0.4.0", "local", "t")
    manifest = Jason.decode!(row.manifest)

    refute Map.has_key?(manifest["tincture"], "connect")
    assert manifest["dependencies"] == %{"static" => ["r:local.http:2.0.4"]}

    page = File.read!(Path.join([@repo_tinctures, "weather-lookup", "0.4.0", "app.js"]))
    assert page =~ "https://wttr.in/"
    assert page =~ ~s|cyfr.invoke("r:local.http:2.0.4", "api#fetch"|
  end

  # The service can match a city to another place (Rome to Lome): the
  # heading is what the person typed, and the match is named beside it.
  test "weather-lookup titles a result with the city typed and names the service's match beside it" do
    page = File.read!(Path.join([@repo_tinctures, "weather-lookup", "0.4.0", "app.js"]))

    assert [heading] =
             Regex.run(~r/elCity\.textContent\s*=\s*([^;\n]+)/, page, capture: :all_but_first)

    assert heading == "lastCity"
    assert page =~ "wttr.in matched ${matched}"

    # The match is the service's nearest area and its country, as it answers them.
    assert [match] = Regex.run(~r/const matched\s*=\s*([^;\n]+)/, page, capture: :all_but_first)
    assert match =~ "area?.areaName?.[0]?.value"
    assert match =~ "area?.country?.[0]?.value"
  end

  # On a phone's card the city's box gives way and the button keeps its
  # width, so Search stays inside the card.
  test "weather-lookup's Search button fits a phone's card" do
    css = File.read!(Path.join([@repo_tinctures, "weather-lookup", "0.4.0", "style.css"]))

    rule = fn selector ->
      Regex.run(~r/#{selector}\s*\{([^}]*)\}/, css, capture: :all_but_first)
    end

    assert [input] = rule.("#city-input")
    assert input =~ ~r/(^|;|\s)min-width:\s*0;/
    assert [button] = rule.("#search-btn")
    assert button =~ ~r/(^|;|\s)flex-shrink:\s*0;/
  end

  test "the vault tincture says where entries change in the product's words" do
    dir = Path.join([@repo_tinctures, "vault", "0.3.0"])

    words =
      for file <- ["index.html", "vault.js", "cyfr-manifest.json"],
          do: File.read!(Path.join(dir, file))

    assert hd(words) =~ "Entries are changed and removed on CYFR's Vault page."

    for text <- words, word <- ~w(shell console forms), do: refute(text =~ ~r/\b#{word}\b/i, word)
  end
end
