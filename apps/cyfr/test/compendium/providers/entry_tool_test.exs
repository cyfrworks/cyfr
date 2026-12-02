# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.EntryToolTest do
  @moduledoc """
  The `entry` tool finds an entry by what it is and does: `list` filters
  by kind, the reference's letter, and names each row by its pinned
  `entry_ref` and its `kind`; `inspect` answers a reagent's functions,
  each with the JSON Schemas of its arguments and result, and a
  tincture's none. A reagent and a tincture share a name and stay two
  entries.
  """

  use ExUnit.Case, async: false

  alias Compendium.Provider

  # The members a listed entry and an inspected one carry, exactly: the
  # answer names its entry by entry_ref and kind and by no other key.
  @listed_keys ~w(athanor_id category description digest entry_ref exports forked_from
                  functions id imports inserted_at kind license manifest name provenance
                  publisher publisher_id release_digest shipped_versions signature_verified
                  signer_identity signer_issuer size source superseded tags updated_at
                  upstream_superseded version)a
  @inspected_keys ~w(athanor_id category description digest entry_ref exports functions id
                     imports inserted_at kind license manifest name publisher publisher_id
                     release_digest signature_verified signer_identity signer_issuer size
                     source tags updated_at version)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "entry_tool_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, dir})

    ctx = Sanctum.TestContext.local()

    reagent =
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "weather", "0.1.0",
        manifest: %{"name" => "weather", "version" => "0.1.0", "description" => "Forecasts"},
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    tincture =
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "weather", "0.1.0",
        manifest: %{
          "name" => "weather",
          "version" => "0.1.0",
          "description" => "The forecast's page",
          "tincture" => %{"entry" => "index.html"}
        },
        files: [{"index.html", "<html><body>Weather</body></html>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, reagent)
    {:ok, _} = Compendium.Registry.register_from_arca(ctx, tincture)

    {:ok, ctx: ctx}
  end

  defp entry(ctx, args), do: Provider.handle("entry", ctx, args)

  test "list filters by kind, and names each row by its reference and kind", %{ctx: ctx} do
    for {kind, description} <- [{"r", "Forecasts"}, {"t", "The forecast's page"}] do
      assert {:ok, %{entries: entries, total: total}} =
               entry(ctx, %{"action" => "list", "kind" => kind})

      weather = Enum.filter(entries, &(&1.name == "weather"))

      assert [%{entry_ref: ref, kind: ^kind, description: ^description}] = weather,
             "list kind #{kind}"

      assert ref == "#{kind}:local.weather:0.1.0"
      assert total == length(entries)
      assert Enum.all?(entries, &(&1.kind == kind))
      for listed <- entries, do: assert(Enum.sort(Map.keys(listed)) == @listed_keys)
    end

    # Without a kind, both entries of the name are listed.
    assert {:ok, %{entries: entries}} = entry(ctx, %{"action" => "list"})

    assert entries
           |> Enum.filter(&(&1.name == "weather"))
           |> Enum.map(& &1.entry_ref)
           |> Enum.sort() ==
             ["r:local.weather:0.1.0", "t:local.weather:0.1.0"]
  end

  test "inspect lists a reagent's functions, each with its schemas", %{ctx: ctx} do
    assert {:ok, inspected} =
             entry(ctx, %{"action" => "inspect", "reference" => "r:local.weather:0.1.0"})

    assert %{"entry_ref" => "r:local.weather:0.1.0", "kind" => "r"} = inspected
    assert Enum.sort(Map.keys(inspected)) == @inspected_keys

    assert [_ | _] = functions = inspected["functions"]
    assert "api#run" in Enum.map(functions, & &1["name"])

    for function <- functions do
      expected =
        case Prima.JsonForm.schema(Map.delete(function, "schema")) do
          {:ok, schema} -> schema
          {:error, :no_json_form} -> nil
        end

      assert function["schema"] == expected, function["name"]
    end

    run = Enum.find(functions, &(&1["name"] == "api#run"))
    assert %{"args" => %{"type" => "object", "additionalProperties" => false}} = run["schema"]

    # Versionless, the newest is inspected and the asked-for spelling kept.
    assert {:ok, %{"entry_ref" => "r:local.weather:0.1.0", "resolved_from" => "r:local.weather"}} =
             entry(ctx, %{"action" => "inspect", "reference" => "r:local.weather"})
  end

  test "inspect of a tincture of the same name is the tincture, with no functions", %{ctx: ctx} do
    assert {:ok, %{"entry_ref" => "t:local.weather:0.1.0", "kind" => "t", "functions" => nil}} =
             entry(ctx, %{"action" => "inspect", "reference" => "t:local.weather:0.1.0"})
  end

  test "a kind that is not an entry's letter is refused by the tool's argument", %{ctx: ctx} do
    for kind <- ["reagent", "tincture", "s"] do
      assert {:error, _} =
               Sanctum.Gate.call_external("entry", ctx, %{"action" => "list", "kind" => kind})
    end
  end
end
