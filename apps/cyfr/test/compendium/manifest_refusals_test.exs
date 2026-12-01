# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ManifestRefusalsTest do
  @moduledoc """
  A person whose manifest is wrong reads what is wrong. The entry tool's
  register (which a compile runs too) answers each refused unit in its
  manifest's own words: the block, what is wrong with it and what to do
  (`Prima.Manifest.words/1`), never the sentence an unknown refusal reads
  as. A publish, the ingress a pull lands through, answers the same.
  """

  use ExUnit.Case, async: false

  alias Arca.Test.UnitFixtures
  alias Compendium.Provider

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "manifest_refusals_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    Prima.Test.Env.put_app_env(:arca, :base_path, dir)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp manifest(name, blocks),
    do: Map.merge(%{"name" => name, "version" => "0.1.0"}, blocks)

  # Each unit, its kind's letter and manifest, and the sentence the
  # register answers it with.
  defp refused_units do
    known = Enum.join(Prima.Manifest.known_keys(), ", ")

    [
      {"r", "unknown-key", manifest("unknown-key", %{"setup" => %{}}),
       "setup is no manifest key; remove it, or use one of #{known}"},
      {"t", "bad-tincture", manifest("bad-tincture", %{"tincture" => %{"entry" => 5}}),
       "tincture.entry must be a string"},
      {"r", "bad-results", manifest("bad-results", %{"results" => 5}),
       "results must be an object of function names to shapes"},
      {"r", "bad-examples", manifest("bad-examples", %{"examples" => 5}),
       "examples must be an object of function names to examples"},
      {"r", "bad-asks", manifest("bad-asks", %{"asks" => 5}), "asks must be a list"},
      {"r", "bad-dependencies",
       manifest("bad-dependencies", %{"dependencies" => %{"static" => [%{"nope" => true}]}}),
       "dependencies.static entry 1 is an object; each entry is a reference such as " <>
         "r:local.helper, or an object whose ref is one"},
      {"r", "bad-provides",
       manifest("bad-provides", %{
         "provides" => %{
           "r:local.db" => %{
             "database" => %{"destination" => %{"hosts" => ["db.example"]}, "values" => %{}}
           }
         }
       }),
       "provides names r:local.db, which dependencies.static does not; add it there, " <>
         "or remove it from provides"},
      # A tincture block beside an agent block, and an agent block on a
      # reagent, are refused by the kind their place names before the
      # blocks are read: the kind's refusal is what the person reads.
      {"t", "two-kinds",
       manifest("two-kinds", %{"tincture" => %{}, "agent" => %{"brain" => "r:local.openai"}}),
       "the manifest has both a tincture and an agent block, so it declares no kind"},
      {"r", "agent-block", manifest("agent-block", %{"agent" => 5}),
       "the manifest declares an agent, and its reference's r: names a reagent"},
      # Text that reads as no manifest, and a value the release digest
      # cannot cover.
      {"r", "not-json", "{not json", "#{Compendium.EntryPath.manifest_name()} is not valid JSON"},
      {"r", "fraction",
       manifest("fraction", %{"dependencies" => %{"dynamic" => %{"weight" => 1.5}}}),
       "dependencies.dynamic.weight holds a number with a fraction: give a whole number, " <>
         "or the value as text; a digest covers text, whole numbers, true, false, lists " <>
         "and objects alone"}
    ]
  end

  test "register answers each refused manifest in its block's words", %{ctx: ctx} do
    units = refused_units()

    for {kind, name, manifest, _sentence} <- units,
        do: UnitFixtures.tenant_entry!(ctx, kind, "local", name, "0.1.0", manifest: manifest)

    assert {:ok, %{entries: entries}} = Provider.handle("entry", ctx, %{"action" => "register"})

    # The whole answer at once, so a unit read any other way shows beside
    # every other.
    answered = for entry <- entries, into: %{}, do: {entry.name, {entry.status, entry[:error]}}

    expected =
      for {_kind, name, _manifest, sentence} <- units,
          into: %{},
          do: {name, {"error", "The manifest is refused: #{sentence}."}}

    assert answered == expected
  end

  test "a publish, the ingress a pull lands through, answers in the block's words", %{ctx: ctx} do
    for {blocks, sentence} <- [
          {%{"results" => 5}, "results must be an object of function names to shapes"},
          {%{"examples" => 5}, "examples must be an object of function names to examples"}
        ] do
      assert {:error, reason} =
               Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm(:reagent), %{
                 name: "published",
                 version: "0.1.0",
                 manifest: Jason.encode!(manifest("published", blocks))
               })

      assert %Prima.Refusal{class: :invalid_argument, message: message} =
               Sanctum.Refusals.classify(reason)

      assert message == "The manifest is refused: #{sentence}."
    end
  end
end
