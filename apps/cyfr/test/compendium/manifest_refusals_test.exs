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

  import ExUnit.CaptureLog

  alias Arca.Test.UnitFixtures
  alias Compendium.Provider

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "manifest_refusals_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, dir})

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  @version "0.1.0"
  @digest_covers "a digest covers text, whole numbers, true, false, lists and objects alone"
  @one_object "a manifest is one JSON object of its keys, such as name and version"

  defp manifest(name, blocks),
    do: Jason.encode!(Map.merge(%{"name" => name, "version" => @version}, blocks))

  # Each unit, its kind's letter and manifest's text, and the sentence
  # every ingress answers it with after "The manifest is refused: ".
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
      # A tincture block beside an agent block, and an agent block with a
      # key of no agent's, read as the block's own refusal, never as the
      # kind the entry's place names.
      {"t", "two-kinds", manifest("two-kinds", %{"tincture" => %{}, "agent" => %{}}),
       "it declares both a tincture block and an agent block; keep the tincture block for " <>
         "a tincture, or the agent block for an agent"},
      {"r", "bad-agent", manifest("bad-agent", %{"agent" => %{"tools" => []}}),
       "agent has no key tools; its keys are brain and model"},
      {"r", "bad-caps", manifest("bad-caps", %{"caps" => %{"egress" => 5}}),
       "caps.egress must be an object of domains, methods, schemes, private_ips, each a " <>
         "list of text"},
      {"r", "bad-needs", manifest("bad-needs", %{"needs" => 5}),
       "needs must be an object of need names, each to the need it declares"},
      {"r", "duplicate-asks",
       manifest("duplicate-asks", %{
         "asks" => List.duplicate(%{"name" => "notify", "title" => "Notify"}, 2)
       }), "asks names notify more than once; name each action once"},
      # Text that reads as no manifest.
      {"r", "not-json", "{",
       "it is not valid JSON: it ends before its JSON does; #{@one_object}"},
      {"r", "json-list", "[]", "it is a JSON list, not an object; #{@one_object}"},
      # Values the release digest cannot cover.
      {"r", "fraction",
       manifest("fraction", %{"dependencies" => %{"dynamic" => %{"weight" => 1.5}}}),
       "dependencies.dynamic.weight is a number with a fraction: give a whole number, or " <>
         "the value as text; #{@digest_covers}"},
      {"r", "null-item", manifest("null-item", %{"dependencies" => %{"dynamic" => [nil]}}),
       "dependencies.dynamic item 1 is null: remove it from the list; #{@digest_covers}"}
    ]
  end

  defp refused(reason), do: Sanctum.Refusals.classify(reason).message

  test "register answers each refused manifest in its block's words", %{ctx: ctx} do
    units = [
      {"r", "bad-identity", manifest("bad-identity", %{"name" => %{"wrong" => true}}),
       ~s(its name is an object, and must be text: "bad-identity", as its folder names it)}
      | refused_units()
    ]

    for {kind, name, text, _sentence} <- units,
        do: UnitFixtures.tenant_entry!(ctx, kind, "local", name, @version, manifest: text)

    assert {:ok, %{entries: entries}} = Provider.handle("entry", ctx, %{"action" => "register"})

    # The whole answer at once, so a unit read any other way shows beside
    # every other.
    answered = for entry <- entries, into: %{}, do: {entry.name, {entry.status, entry[:error]}}

    expected =
      for {_kind, name, _text, sentence} <- units,
          into: %{},
          do: {name, {"error", "The manifest is refused: #{sentence}."}}

    assert answered == expected
  end

  test "a publish, the ingress a pull lands through, answers in the block's words", %{ctx: ctx} do
    answered =
      for {kind, name, text, _sentence} <- refused_units(), into: %{} do
        metadata = %{name: name, version: @version, publisher: "alice", manifest: text}

        result =
          case kind do
            "r" ->
              Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm(:reagent), metadata,
                unit_files: Cyfr.Test.Guests.unit_files(:reagent),
                origin: :remote
              )

            "t" ->
              Compendium.Registry.publish_tincture_archive(ctx, "", metadata)
          end

        assert {:error, reason} = result, name
        refusal = Sanctum.Refusals.classify(reason)
        {name, {refusal.class, refusal.message}}
      end

    expected =
      for {_kind, name, _text, sentence} <- refused_units(),
          into: %{},
          do: {name, {:invalid_argument, "The manifest is refused: #{sentence}."}}

    assert answered == expected
  end

  # A short value with a newline and a terminal escape, and a 4,004
  # character one: what a refusal names of each is printable and bounded.
  @short "probe\n\e[31mred"
  @long String.duplicate("marker-", 572)

  defp raw?(text),
    do: String.contains?(text, ["probe\n", "\e[31m", String.slice(@long, 0, 70)])

  test "a refused manifest's raw input reaches neither the reply nor the log", %{ctx: ctx} do
    units =
      for {label, raw} <- [short: @short, long: @long],
          {where, blocks} <- [
            name: %{"name" => raw},
            key: %{raw => true},
            dependency: %{"dependencies" => %{"static" => [raw]}},
            digest: %{"dependencies" => %{"dynamic" => %{raw => nil}}},
            caps: %{"caps" => %{"storage" => %{"paths" => [raw], "actions" => ["read"]}}}
          ] do
        name = "raw-#{where}-#{label}"
        manifest = Jason.encode!(Map.merge(%{"name" => name, "version" => @version}, blocks))
        UnitFixtures.tenant_entry!(ctx, "r", "local", name, @version, manifest: manifest)
        {name, label}
      end

    log =
      capture_log(fn ->
        assert {:ok, %{entries: entries}} =
                 Provider.handle("entry", ctx, %{"action" => "register"})

        send(self(), {:entries, entries})
      end)

    assert_received {:entries, entries}
    answered = Map.new(entries, &{&1.name, &1[:error]})

    for {name, label} <- units do
      assert "The manifest is refused: " <> _ = answer = answered[name], name
      refute raw?(answer), "#{name} answers #{answer}"
      if label == :short, do: assert(answer =~ "probe??[31mred", "#{name} answers #{answer}")
    end

    assert log =~ "raw-name-short"
    refute raw?(log), log
  end

  test "a version registered with no manifest file reads where its manifest goes", %{ctx: ctx} do
    unit = UnitFixtures.tenant_entry!(ctx, "r", "local", "no-manifest", @version)
    :ok = Arca.delete(Sanctum.Context.actor(ctx), unit ++ [Compendium.EntryPath.manifest_name()])

    assert {:error, reason} = Compendium.Registry.register_from_arca(ctx, unit, force: true)

    assert %Prima.Refusal{class: :not_found, message: message} = Sanctum.Refusals.classify(reason)

    assert message ==
             "The manifest is missing: the version's folder holds no " <>
               "#{Compendium.EntryPath.manifest_name()}; add one beside its files."
  end

  test "a shipped pull of a refused manifest answers its refusal", %{ctx: ctx} do
    seed = Application.fetch_env!(:arca, :seed_path)
    name = "shipped-refused-#{System.unique_integer([:positive])}"
    dir = Path.join([seed | Compendium.EntryPath.name_dir("r", "local", name)])
    on_exit(fn -> File.rm_rf!(dir) end)

    UnitFixtures.seed_entry!("r", "local", name, @version,
      manifest: manifest(name, %{"results" => 5})
    )

    assert {:error, reason} =
             Provider.handle("entry", ctx, %{
               "action" => "pull",
               "reference" => "r:local.#{name}:#{@version}"
             })

    assert refused(reason) ==
             "The manifest is refused: results must be an object of function names to shapes."
  end
end

defmodule Compendium.ManifestRefusalsPullTest do
  @moduledoc """
  A pull from a registry reads a release's config blob, its manifest,
  as every other ingress reads a manifest's text: one that is no
  manifest answers the manifest's refusal, and a malformed block its
  block's words.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Cyfr.Test.RegistryStub

  @version "0.1.0"
  @one_object "a manifest is one JSON object of its keys, such as name and version"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    RegistryStub.start(tags)
  end

  # A release of `name` whose config blob is `config`, beside the stub's
  # reagent layers.
  defp serve(agent, name, config) do
    Agent.update(agent, fn state ->
      descriptor = %{
        "mediaType" => "application/vnd.cyfr.manifest.v1+json",
        "size" => byte_size(config),
        "digest" => Prima.Digest.sha256(config)
      }

      manifest = state.manifest |> Jason.decode!() |> Map.put("config", descriptor)

      %{
        state
        | manifests: Map.put(state.manifests, {name, @version}, Jason.encode!(manifest)),
          blobs: Map.put(state.blobs, descriptor["digest"], config)
      }
    end)
  end

  test "the entry tool's pull answers a refused config blob as the manifest's refusal", %{
    a: ctx,
    agent: agent,
    registry: registry
  } do
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    RegistryStub.allow(agent, ["Bearer tok_a"])

    cases = [
      {"not-json", "{", "it is not valid JSON: it ends before its JSON does; #{@one_object}"},
      {"json-list", "[]", "it is a JSON list, not an object; #{@one_object}"},
      {"bad-agent",
       Jason.encode!(%{
         "name" => "bad-agent",
         "version" => @version,
         "agent" => %{"tools" => []}
       }), "agent has no key tools; its keys are brain and model"}
    ]

    answered =
      for {name, config, _sentence} <- cases, into: %{} do
        serve(agent, name, config)

        assert {:error, reason} =
                 Compendium.Provider.handle("entry", ctx, %{
                   "action" => "pull",
                   "reference" => "#{registry}/alice/r/#{name}:#{@version}"
                 }),
               name

        {name, Sanctum.Refusals.classify(reason).message}
      end

    assert answered ==
             Map.new(cases, fn {name, _config, sentence} ->
               {name, "The manifest is refused: #{sentence}."}
             end)
  end

  test "a pull's refused config blob reaches neither the reply nor the log raw", %{
    a: ctx,
    agent: agent,
    registry: registry
  } do
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    RegistryStub.allow(agent, ["Bearer tok_a"])
    long = String.duplicate("marker-", 572)

    for {name, raw} <- [{"raw-key", "probe\n\e[31mred"}, {"long-key", long}] do
      serve(agent, name, Jason.encode!(%{"name" => name, "version" => @version, raw => true}))

      log =
        capture_log(fn ->
          assert {:error, reason} =
                   Compendium.Provider.handle("entry", ctx, %{
                     "action" => "pull",
                     "reference" => "#{registry}/alice/r/#{name}:#{@version}"
                   })

          send(self(), {:answer, Sanctum.Refusals.classify(reason).message})
        end)

      assert_received {:answer, answer}
      assert answer =~ "The manifest is refused: "
      assert log =~ "Pull failed"

      for text <- [answer, log] do
        refute String.contains?(text, ["probe\n", "\e[31m", String.slice(long, 0, 70)]), text
      end
    end
  end
end
