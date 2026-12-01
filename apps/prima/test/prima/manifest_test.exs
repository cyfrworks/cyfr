# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ManifestTest do
  use ExUnit.Case, async: true

  doctest Prima.Manifest

  import ExUnit.CaptureLog

  alias Prima.Manifest

  describe "decode_strict/1" do
    test "returns empty map for nil" do
      assert Manifest.decode_strict(nil) == {:ok, %{}}
    end

    test "passes through maps unchanged" do
      map = %{"caps" => %{"tools" => []}}
      assert Manifest.decode_strict(map) == {:ok, map}
    end

    test "decodes valid JSON string" do
      json = ~s({"name": "test"})
      assert Manifest.decode_strict(json) == {:ok, %{"name" => "test"}}
    end

    test "rejects invalid JSON" do
      assert Manifest.decode_strict("not json") == {:error, :malformed_manifest}
    end

    # A malformed manifest may carry anything, a credential included; the
    # caller that refuses it as damage logs its entry ref.
    test "logs nothing for a manifest that does not decode" do
      malformed = ~s({"needs": {"token": "sk-live-abcdef"})

      # Other async modules log while this one runs; only this module's
      # words and the manifest's bytes are looked for.
      log =
        capture_log(fn ->
          assert Manifest.decode_strict(malformed) == {:error, :malformed_manifest}
          assert Manifest.decode_strict(~s(["sk-live-abcdef"])) == {:error, :malformed_manifest}
        end)

      refute log =~ "Prima.Manifest"
      refute log =~ "sk-live"
    end

    test "rejects JSON that decodes to non-map" do
      assert Manifest.decode_strict(~s(["array"])) == {:error, :malformed_manifest}
    end

    test "rejects unexpected types" do
      assert Manifest.decode_strict(42) == {:error, :malformed_manifest}
      assert Manifest.decode_strict(:atom) == {:error, :malformed_manifest}
    end
  end

  # The storage boundary's guest-scope predicate is the caller's; these
  # cases pass a stand-in that admits `data/` alone.
  defp guest_path?(path), do: path == "data" or String.starts_with?(path, "data/")

  defp validate(manifest), do: Manifest.validate(manifest, &guest_path?/1)

  describe "validate/2" do
    test "a well-formed manifest, and a value that is not a map, pass" do
      assert :ok =
               validate(%{
                 "name" => "x",
                 "examples" => %{"api#query" => [%{"args" => %{"q" => "x"}}]},
                 "caps" => %{"storage" => %{"paths" => ["data/"], "actions" => ["read"]}},
                 "tincture" => %{"connect" => ["api.example.com", "*.example.org"]},
                 "dependencies" => %{"static" => ["r:local.files"]}
               })

      assert :ok = validate(nil)
      assert :ok = validate("not a map")
    end

    test "the first failure is the refusal, as its block spelled it" do
      # Unknown keys come first, even beside a malformed caps block.
      assert {:error, {:invalid_manifest, [{:unknown_manifest_keys, message}]}} =
               validate(%{"setup" => %{}, "caps" => "nope"})

      assert message ==
               "setup is no manifest key; remove it, or use one of " <>
                 Enum.join(Manifest.known_keys(), ", ")

      # The block validators speak sentences; needs and caps their terms.
      assert {:error, {:invalid_manifest, [{:invalid_tincture, text}]}} =
               validate(%{"tincture" => %{"connect" => ["https://x.com"]}})

      assert is_binary(text)

      assert {:error, {:invalid_manifest, [{:invalid_caps, {:not_a_map, "nope"}}]}} =
               validate(%{"caps" => "nope"})

      assert {:error, {:invalid_manifest, [{:invalid_needs, {:not_a_map, 7}}]}} =
               validate(%{"needs" => 7})

      # A manifest's kind is its blocks': a tincture block and an agent
      # block are two kinds, refused before any block is read.
      assert {:error, {:invalid_manifest, [{:invalid_kind, _}]}} =
               validate(%{"tincture" => %{}, "agent" => %{}, "caps" => "nope"})

      assert {:error, {:invalid_manifest, [{:invalid_examples, _}]}} =
               validate(%{"examples" => [%{"args" => %{}}]})

      assert {:error, {:invalid_manifest, [{:invalid_agent, _}]}} =
               validate(%{"agent" => %{"reagent" => "r:local.openai"}})

      assert {:error, {:invalid_manifest, [{:invalid_dependencies, _}]}} =
               validate(%{"dependencies" => ["r:local.files"]})
    end

    test "examples are keyed by a function's canonical name, each with its args" do
      assert :ok = validate(%{"examples" => %{}})
      assert :ok = validate(%{"examples" => %{"query" => [], "api#query" => [%{"args" => %{}}]}})

      for examples <- [
            %{"api#" => [%{"args" => %{}}]},
            %{"api#query" => %{"args" => %{}}},
            %{"api#query" => [%{"input" => %{}}]},
            %{"api#query" => [%{"args" => []}]},
            %{"api#query" => List.duplicate(%{"args" => %{}}, 17)}
          ] do
        assert {:error, {:invalid_manifest, [{:invalid_examples, _}]}} =
                 validate(%{"examples" => examples}),
               inspect(examples)
      end
    end

    test "an agent block names its brain, a reagent's reference at its name" do
      assert :ok = validate(%{"agent" => %{}})
      assert :ok = validate(%{"agent" => %{"brain" => "r:local.openai", "model" => "gpt-5"}})

      for brain <- ["t:local.openai", "r:local.openai:1.0.0", "", 7] do
        assert {:error, {:invalid_manifest, [{:invalid_agent, _}]}} =
                 validate(%{"agent" => %{"brain" => brain}}),
               inspect(brain)
      end
    end

    test "a provides block is read, and refused as its owner spells it" do
      provides = %{
        "dependencies" => %{"static" => ["r:local.supabase"]},
        "provides" => %{
          "r:local.supabase" => %{
            "database" => %{
              "destination" => %{"hosts" => ["abc.supabase.co"]},
              "values" => %{"anon_key" => "public"}
            }
          }
        }
      }

      assert :ok = validate(provides)

      assert {:error, {:invalid_manifest, [{:invalid_provides, {:undeclared_dependency, _}}]}} =
               validate(Map.put(provides, "dependencies", %{"static" => []}))

      # A malformed dependencies block is refused first, as its own.
      assert {:error, {:invalid_manifest, [{:invalid_dependencies, _}]}} =
               validate(Map.put(provides, "dependencies", ["r:local.supabase"]))
    end

    test "a need's hosts are refused outside the egress the manifest asks" do
      needs = %{
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:openai.com",
            "reason" => "to call OpenAI",
            "hosts" => ["api.openai.com"]
          }
        }
      }

      assert {:error,
              {:invalid_manifest,
               [{:invalid_caps, {:need_host_outside_egress, "api_key", "api.openai.com"}}]}} =
               validate(needs)

      assert :ok =
               validate(Map.put(needs, "caps", %{"egress" => %{"domains" => ["api.openai.com"]}}))
    end

    test "the storage-path check is the caller's predicate, never a default" do
      caps = %{"caps" => %{"storage" => %{"paths" => ["aqua/"], "actions" => ["read"]}}}

      assert {:error, {:invalid_manifest, [{:invalid_caps, {:invalid_storage_path, _}}]}} =
               validate(caps)

      assert :ok = Manifest.validate(caps, fn _path -> true end)
    end

    test "a results block is read on a manifest of any kind, and refused as its owner spells it" do
      results = %{
        "api#quote" => %{
          "type" => "object",
          "fields" => %{"price" => %{"type" => "number"}, "symbol" => %{"type" => "string"}}
        }
      }

      for blocks <- [%{}, %{"tincture" => %{}}, %{"agent" => %{}}] do
        assert :ok = validate(Map.put(blocks, "results", results))
      end

      assert :ok = validate(%{"results" => %{}})

      # Whatever the block's owner refuses is the manifest's refusal, its
      # sentence as the owner wrote it.
      for block <- ["quote", [], %{"quote" => %{"type" => "nope"}}, %{"" => %{"type" => "json"}}] do
        assert {:error, {:invalid_manifest, [{:invalid_results, sentence}]}} =
                 validate(%{"results" => block})

        assert {:error, {:invalid_results, ^sentence}} = Prima.Manifest.Results.validate(block)
      end

      assert {:error, {:invalid_manifest, [{:invalid_results, sentence}]}} =
               validate(%{"results" => %{"quote" => %{"type" => "nope"}}})

      assert sentence =~ "results.quote"

      # In the refusal order, after the tincture block and before examples.
      assert {:error, {:invalid_manifest, [{:invalid_tincture, _}]}} =
               validate(%{"tincture" => "nope", "results" => "nope"})

      assert {:error, {:invalid_manifest, [{:invalid_results, _}]}} =
               validate(%{"results" => "nope", "examples" => "nope"})
    end
  end

  describe "words/1" do
    # Each block refusal the validator answers, the manifest that meets
    # it and its words: a block's sentence as it is, a block that refuses
    # in its own terms worded by its owner.
    @worded [
      {%{"setup" => %{}}, :unknown_manifest_keys, "setup is no manifest key; remove it"},
      {%{"tincture" => %{}, "agent" => %{}}, :invalid_kind,
       "it declares both a tincture block and an agent block; keep the tincture block for " <>
         "a tincture, or the agent block for an agent"},
      {%{"tincture" => %{"connect" => ["https://x.com"]}}, :invalid_tincture,
       ~s(tincture.connect names "https://x.com"; each entry is a bare domain)},
      {%{"results" => 5}, :invalid_results,
       "results must be an object of function names to shapes"},
      {%{"examples" => 5}, :invalid_examples,
       "examples must be an object of function names to examples"},
      {%{"agent" => %{"tools" => []}}, :invalid_agent,
       "agent has no key tools; its keys are brain and model"},
      {%{"asks" => 5}, :invalid_asks, "asks must be a list"},
      {%{"dependencies" => %{"static" => [7]}}, :invalid_dependencies,
       "dependencies.static entry 1 is 7; each entry is a reference such as r:local.helper, " <>
         "or an object whose ref is one"},
      {%{"provides" => %{"r:local.db" => %{}}}, :invalid_provides,
       "provides names r:local.db, which dependencies.static does not; add it there, or " <>
         "remove it from provides"},
      {%{"caps" => %{"flows" => []}}, :invalid_caps,
       "caps has no key flows; its keys are egress, storage, tools, limits"},
      {%{"caps" => %{"egress" => 5}}, :invalid_caps,
       "caps.egress must be an object of domains, methods, schemes, private_ips, each a " <>
         "list of text"},
      {%{"needs" => 7}, :invalid_needs,
       "needs must be an object of need names, each to the need it declares"},
      {%{"needs" => %{"api" => 7}}, :invalid_needs,
       "needs.api must be an object with at least its type and its reason"},
      {%{"asks" => List.duplicate(%{"name" => "notify", "title" => "Notify"}, 2)}, :invalid_asks,
       "asks names notify more than once; name each action once"}
    ]

    test "each block refusal reads as its words, and Prima.Refusal says them" do
      for {manifest, tag, words} <- @worded do
        assert {:error, {:invalid_manifest, [{^tag, _detail} = failure]} = refused} =
                 validate(manifest)

        assert Manifest.words(failure) =~ words, inspect(tag)

        assert %Prima.Refusal{class: :invalid_argument, message: message} =
                 Prima.Refusal.classify(refused)

        assert message == "The manifest is refused: #{Manifest.words(failure)}.", inspect(tag)
      end
    end

    test "a refused key, path or value is named printable and bounded, never raw" do
      short = "probe\n\e[31mred"
      long = String.duplicate("marker-", 572)

      for raw <- [short, long],
          manifest <- [
            %{raw => true},
            %{"examples" => %{raw => []}},
            %{"agent" => %{raw => 1}},
            %{"dependencies" => %{"static" => [raw]}},
            %{"tincture" => %{"connect" => [raw]}},
            %{"tincture" => %{"frame" => %{raw => 1}}},
            %{"caps" => %{"storage" => %{"paths" => [raw]}}},
            %{"caps" => %{raw => 1}},
            %{"needs" => %{"api" => %{"type" => "api_key:x.com", "reason" => "r", raw => 1}}},
            %{"needs" => %{raw => %{}}},
            %{"provides" => %{raw => %{}}}
          ] do
        assert {:error, {:invalid_manifest, [failure]}} = validate(manifest)
        words = Manifest.words(failure)

        refute String.contains?(words, ["\n", "\e", String.slice(long, 0, 70)]),
               "#{inspect(manifest, limit: 3, printable_limit: 20)} reads #{words}"
      end

      assert Prima.JCS.words(
               {:invalid_value, ["dependencies", "dynamic", short], :nil_not_permitted}
             ) ==
               "dependencies.dynamic.probe??[31mred is null: remove the key; a digest covers " <>
                 "text, whole numbers, true, false, lists and objects alone"

      assert Prima.JCS.words(
               {:invalid_value, ["dependencies", "dynamic", long], :nil_not_permitted}
             ) =~
               "dependencies.dynamic.a key of 4004 characters is null"
    end

    test "a credential need's empty hosts or paths is told it needs at least one" do
      need = %{"type" => "api_key:x.com", "reason" => "r", "hosts" => ["x.com"]}

      assert {:error, {:invalid_manifest, [hosts]}} =
               validate(%{"needs" => %{"api" => Map.put(need, "hosts", [])}})

      assert Manifest.words(hosts) == "needs.api.hosts must be a list of at least one host name"

      assert {:error, {:invalid_manifest, [paths]}} =
               validate(%{"needs" => %{"api" => Map.put(need, "paths", [])}})

      assert Manifest.words(paths) ==
               "needs.api.paths must be a list of at least one path, each beginning with /, " <>
                 "or left out"
    end

    test "provides refusals the registry makes at publish read in the block's words" do
      assert Manifest.words({:invalid_provides, {:undeclared, "r:local.db", "absent"}}) ==
               "provides gives r:local.db the need absent, which r:local.db does not declare; " <>
                 "remove it, or name a need r:local.db declares"

      assert Manifest.words({:invalid_provides, {:no_attach, "r:local.db", "signing"}}) ==
               "provides gives r:local.db the need signing, which r:local.db only discloses " <>
                 "and never attaches, so providing it does nothing; remove it"
    end
  end

  describe "known_keys/0, kind/1 and what a manifest declares it reaches" do
    test "the roster names every block the validator reads, and no type, schema or contracts" do
      for key <-
            ~w(needs caps dependencies tincture examples agent provides results asks name version) do
        assert key in Manifest.known_keys()
      end

      for key <- ~w(type schema contracts) do
        refute key in Manifest.known_keys()

        assert {:error, {:invalid_manifest, [{:unknown_manifest_keys, _}]}} =
                 validate(%{key => []})
      end
    end

    # The guide's field table documents every key of the roster, this one
    # among them (`Cyfr.DocsDriftTest`, outside this application).
    test "results is a key of the roster, so a manifest carrying it is no unknown key" do
      assert "results" in Manifest.known_keys()
      assert :ok = validate(%{"results" => %{}})
    end

    test "a manifest's kind is its blocks': a tincture's, an agent's, or else a reagent's" do
      assert Manifest.kind(%{"tincture" => %{}}) == {:ok, "t"}
      assert Manifest.kind(%{"agent" => %{}}) == {:ok, "agent"}
      assert Manifest.kind(%{"caps" => %{}}) == {:ok, "r"}
      assert Manifest.kind(%{}) == {:ok, "r"}
      assert Manifest.kind(%{"tincture" => %{}, "agent" => %{}}) == :error
    end

    test "a dependency is a non-empty static list, and a tool a non-empty caps.tools" do
      assert Manifest.declares_dependencies?(%{
               "dependencies" => %{"static" => ["r:local.files"]}
             })

      refute Manifest.declares_dependencies?(%{"dependencies" => %{"static" => []}})
      # A dynamic block reaches reagents that hold no authority: no dependency.
      refute Manifest.declares_dependencies?(%{"dependencies" => %{"dynamic" => %{}}})
      refute Manifest.declares_dependencies?(%{"dependencies" => ["r:local.files"]})
      refute Manifest.declares_dependencies?(%{})
      refute Manifest.declares_dependencies?(nil)

      assert Manifest.declares_tools?(%{"caps" => %{"tools" => ["entry.search"]}})
      refute Manifest.declares_tools?(%{"caps" => %{"tools" => []}})
      refute Manifest.declares_tools?(%{"caps" => "nope"})
      refute Manifest.declares_tools?(%{})
      refute Manifest.declares_tools?(nil)
    end
  end

  describe "valid_connect_domain?/1" do
    test "a bare domain, optionally wildcarded, and nothing else" do
      for good <- ["api.example.com", "*.example.org", "a-b.example.io"] do
        assert Manifest.valid_connect_domain?(good), good
      end

      for bad <- ["*", "https://x.com", "1.2.3.4", "x.com/path", "x.com:8080", "evil.com\n", 7] do
        refute Manifest.valid_connect_domain?(bad), inspect(bad)
      end
    end
  end
end
