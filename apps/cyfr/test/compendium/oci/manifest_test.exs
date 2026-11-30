# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.ManifestTest do
  use ExUnit.Case, async: true

  alias Compendium.OCI.Manifest
  alias Compendium.OCI.Reference

  @reagent_type "application/vnd.cyfr.reagent.v1+wasm"
  @tincture_type "application/vnd.cyfr.tincture.v1.tar+gzip"
  @functions_type "application/vnd.cyfr.functions.v1+json"
  @wit_type "application/vnd.cyfr.wit.v1.tar+gzip"

  # A reagent's content and the two layers that describe it, as opaque
  # bytes: the manifest only lays them out.
  @wasm <<0, 97, 115, 109, 1, 0, 0, 0>>
  @functions ~s([{"name":"api#run","docs":"","params":[],"result":null,"json":true}])
  @wit "wit-folder.tar.gz"
  @described [functions_bytes: @functions, wit_bytes: @wit]

  defp layer_types(json),
    do: json |> Jason.decode!() |> Map.fetch!("layers") |> Enum.map(& &1["mediaType"])

  describe "build/5" do
    test "builds a reagent's manifest: its component, then its functions and WIT folder" do
      config = %{"name" => "test", "version" => "1.0.0"}

      assert {:ok, manifest_json, config_digest, content_digest} =
               Manifest.build(config, @wasm, "r", %{}, @described)

      assert String.starts_with?(config_digest, "sha256:")
      assert content_digest == Prima.Digest.sha256(@wasm)

      assert {:ok, parsed} = Jason.decode(manifest_json)
      assert parsed["schemaVersion"] == 2
      assert parsed["mediaType"] == "application/vnd.oci.image.manifest.v1+json"
      assert parsed["artifactType"] == "application/vnd.cyfr.entry.v1"
      assert parsed["config"]["mediaType"] == "application/vnd.cyfr.manifest.v1+json"
      assert parsed["config"]["digest"] == config_digest

      assert parsed["layers"] == [
               %{
                 "mediaType" => @reagent_type,
                 "size" => byte_size(@wasm),
                 "digest" => content_digest
               },
               %{
                 "mediaType" => @functions_type,
                 "size" => byte_size(@functions),
                 "digest" => Prima.Digest.sha256(@functions)
               },
               %{
                 "mediaType" => @wit_type,
                 "size" => byte_size(@wit),
                 "digest" => Prima.Digest.sha256(@wit)
               }
             ]
    end

    test "builds a tincture's manifest: its tree is the one content layer" do
      tree = :crypto.strong_rand_bytes(128)

      assert {:ok, manifest_json, _config_digest, content_digest} =
               Manifest.build(%{"name" => "board", "version" => "1.0.0"}, tree, "t")

      assert {:ok, parsed} = Jason.decode(manifest_json)
      assert parsed["artifactType"] == "application/vnd.cyfr.entry.v1"

      assert parsed["layers"] == [
               %{
                 "mediaType" => @tincture_type,
                 "size" => byte_size(tree),
                 "digest" => content_digest
               }
             ]
    end

    test "builds with string config" do
      config_str = ~s({"name":"test","version":"1.0.0"})

      assert {:ok, _json, _cd, _wd} = Manifest.build(config_str, @wasm, "r", %{}, @described)
    end

    test "includes annotations" do
      annotations = %{"custom.key" => "value"}

      assert {:ok, json, _, _} =
               Manifest.build(%{"name" => "test"}, @wasm, "r", annotations, @described)

      assert {:ok, parsed} = Jason.decode(json)
      assert parsed["annotations"]["custom.key"] == "value"
    end

    test "a reagent's README and source tree follow its WIT folder, in that order" do
      readme = "# My Reagent\n\nThis is a test."
      source = :crypto.strong_rand_bytes(64)

      {:ok, json, _cd, _wd} =
        Manifest.build(
          %{"name" => "test", "version" => "1.0.0"},
          @wasm,
          "r",
          %{},
          @described ++ [readme_bytes: readme, source_bytes: source]
        )

      assert layer_types(json) == [
               @reagent_type,
               @functions_type,
               @wit_type,
               Manifest.readme_media_type(),
               Manifest.source_media_type()
             ]

      layers = Jason.decode!(json)["layers"]
      assert Enum.at(layers, 3)["size"] == byte_size(readme)
      assert Enum.at(layers, 4)["size"] == byte_size(source)
    end

    test "a tincture's README and source tree follow its content" do
      {:ok, json, _cd, _wd} =
        Manifest.build(%{}, "tree", "t", %{}, readme_bytes: "# README", source_bytes: "src")

      assert layer_types(json) == [
               @tincture_type,
               Manifest.readme_media_type(),
               Manifest.source_media_type()
             ]
    end

    test "refuses a reagent without its functions or its WIT folder" do
      for opts <- [[], [functions_bytes: @functions], [wit_bytes: @wit]] do
        assert Manifest.build(%{}, @wasm, "r", %{}, opts) ==
                 {:error, "a reagent's manifest carries its functions and its WIT folder"},
               "built a reagent's manifest with #{inspect(Keyword.keys(opts))}"
      end
    end

    test "refuses a tincture carrying functions or a WIT folder" do
      for opts <- [@described, [functions_bytes: @functions], [wit_bytes: @wit]] do
        assert Manifest.build(%{}, "tree", "t", %{}, opts) ==
                 {:error, "a tincture's manifest carries no functions or WIT folder"},
               "built a tincture's manifest with #{inspect(Keyword.keys(opts))}"
      end
    end
  end

  describe "parse/1" do
    # A digest is a path segment — it lands in `/v2/…/blobs/<digest>` and in
    # cache filenames — so the parser holds descriptors to the same grammar a
    # reference's own digest is held to.
    defp digest(seed),
      do: "sha256:" <> (:crypto.hash(:sha256, seed) |> Base.encode16(case: :lower))

    defp manifest_json(config_digest, layer_digest) do
      Jason.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => "application/vnd.oci.image.manifest.v1+json",
        "artifactType" => "application/vnd.cyfr.entry.v1",
        "config" => %{
          "mediaType" => "application/vnd.cyfr.manifest.v1+json",
          "size" => 42,
          "digest" => config_digest
        },
        "layers" => [
          %{
            "mediaType" => @reagent_type,
            "size" => 1024,
            "digest" => layer_digest
          }
        ],
        "annotations" => %{
          "org.opencontainers.image.title" => "test"
        }
      })
    end

    test "parses a valid manifest" do
      config_digest = digest("config")
      layer_digest = digest("layer")

      assert {:ok, parsed} = Manifest.parse(manifest_json(config_digest, layer_digest))
      assert parsed.config["digest"] == config_digest
      assert length(parsed.layers) == 1
      assert hd(parsed.layers)["digest"] == layer_digest
      assert parsed.annotations["org.opencontainers.image.title"] == "test"
      assert parsed.artifact_type == "application/vnd.cyfr.entry.v1"
    end

    test "refuses a layer digest that is not a digest" do
      # A hostile or compromised registry could otherwise steer the blob GET
      # to an arbitrary path on its own host; the post-download hash check
      # only rejects the bytes, and only after the request has been made.
      for hostile <- [
            "sha256:../../etc/passwd",
            "sha256:abc",
            "sha256:" <> String.duplicate("A", 64),
            "../evil",
            "sha512:" <> String.duplicate("a", 64)
          ] do
        assert {:error, msg} = Manifest.parse(manifest_json(digest("ok"), hostile)),
               "expected #{inspect(hostile)} to be refused"

        assert msg =~ "descriptor digest must be sha256:<64 hex chars>"
      end
    end

    test "refuses a config digest that is not a digest" do
      assert {:error, msg} = Manifest.parse(manifest_json("sha256:nope", digest("ok")))
      assert msg =~ "descriptor digest must be sha256:<64 hex chars>"
    end

    test "returns error for invalid JSON" do
      assert {:error, msg} = Manifest.parse("not json")
      assert msg =~ "Invalid manifest JSON"
    end

    test "returns error for missing schemaVersion" do
      assert {:error, "Manifest missing schemaVersion"} = Manifest.parse(~s({"mediaType":"test"}))
    end

    test "returns error for unsupported schema version" do
      json = Jason.encode!(%{"schemaVersion" => 1})
      assert {:error, msg} = Manifest.parse(json)
      assert msg =~ "Unsupported manifest schema version"
    end
  end

  describe "entry_layers/2" do
    defp layer(media_type, label),
      do: %{"mediaType" => media_type, "digest" => "sha256:" <> label, "size" => 1}

    defp reagent_layers,
      do: [layer(@reagent_type, "wasm"), layer(@functions_type, "fns"), layer(@wit_type, "wit")]

    defp entry_layers(layers, repository_kind \\ "r"),
      do: Manifest.entry_layers(%{layers: layers}, repository_kind)

    test "reads a reagent's layers and its kind" do
      [content, functions, wit] = reagent_layers()

      assert entry_layers(reagent_layers()) ==
               {:ok,
                %{
                  kind: "r",
                  content: content,
                  functions: functions,
                  wit: wit,
                  readme: nil,
                  source: nil
                }}
    end

    test "reads a tincture's layers and its kind" do
      content = layer(@tincture_type, "tree")

      assert entry_layers([content], "t") ==
               {:ok,
                %{kind: "t", content: content, functions: nil, wit: nil, readme: nil, source: nil}}
    end

    test "reads the README and source tree, and leaves a layer of another type alone" do
      readme = layer(Manifest.readme_media_type(), "readme")
      source = layer(Manifest.source_media_type(), "source")
      other = [layer("application/octet-stream", "other"), layer("text/plain", "txt")]

      assert {:ok, %{kind: "r", readme: ^readme, source: ^source}} =
               entry_layers(other ++ reagent_layers() ++ [readme, source])

      assert {:ok, %{kind: "t", readme: ^readme, source: ^source}} =
               entry_layers([layer(@tincture_type, "tree"), readme | other] ++ [source], "t")
    end

    test "refuses a manifest with no content layer" do
      for layers <- [
            [],
            [layer(@functions_type, "fns"), layer(@wit_type, "wit")],
            [layer("application/octet-stream", "other")]
          ] do
        assert entry_layers(layers) == {:error, "the manifest carries no entry's content layer"}
      end
    end

    test "refuses a manifest with two content layers" do
      for second <- [layer(@reagent_type, "wasm2"), layer(@tincture_type, "tree")] do
        assert entry_layers(reagent_layers() ++ [second]) ==
                 {:error, "the manifest carries more than one content layer"}
      end
    end

    test "refuses a reagent that lacks its functions or its WIT layer" do
      [content, functions, wit] = reagent_layers()

      for layers <- [[content], [content, functions], [content, wit]] do
        assert entry_layers(layers) ==
                 {:error, "a reagent's manifest lacks its functions or WIT layer"}
      end
    end

    test "refuses a tincture that carries a functions or WIT layer" do
      content = layer(@tincture_type, "tree")

      for described <- [
            [layer(@functions_type, "fns")],
            [layer(@wit_type, "wit")],
            [layer(@functions_type, "fns"), layer(@wit_type, "wit")]
          ] do
        assert entry_layers([content | described], "t") ==
                 {:error, "a tincture's manifest carries a reagent's layer"}
      end
    end

    test "refuses two of an optional layer" do
      for media_type <- [Manifest.readme_media_type(), Manifest.source_media_type()] do
        twice = [layer(media_type, "one"), layer(media_type, "two")]

        assert entry_layers(reagent_layers() ++ twice) ==
                 {:error, "the manifest carries more than one #{media_type} layer"}
      end
    end
  end

  describe "build_annotations/1" do
    test "carries OCI's own title, version, description and licenses, and nothing else" do
      annotations =
        Manifest.build_annotations(%{
          name: "test-tool",
          version: "1.0.0",
          description: "A test tool",
          license: "MIT"
        })

      assert annotations == %{
               "org.opencontainers.image.title" => "test-tool",
               "org.opencontainers.image.version" => "1.0.0",
               "org.opencontainers.image.description" => "A test tool",
               "org.opencontainers.image.licenses" => "MIT"
             }

      refute Enum.any?(Map.keys(annotations), &String.starts_with?(&1, "dev.cyfr."))
    end

    test "omits nil optional fields" do
      annotations =
        Manifest.build_annotations(%{
          name: "test",
          version: "1.0.0",
          description: nil,
          license: nil
        })

      assert annotations == %{
               "org.opencontainers.image.title" => "test",
               "org.opencontainers.image.version" => "1.0.0"
             }
    end
  end

  describe "content_media_type/1" do
    test "an unknown kind raises instead of silently tagging as a reagent" do
      for kind <- ["s", "reagent", "gadget"] do
        assert_raise KeyError, fn -> Manifest.content_media_type(kind) end
      end
    end
  end

  # The entry's OCI layout is one definition with cyfr.run's gateway and
  # indexer: registry_wire.json's oci section, played whole here, the
  # pusher's side and the puller's.
  describe "registry_wire.json's oci section" do
    @wire Path.expand("../../../../../tests/fixtures/registry_wire.json", __DIR__)

    # CYFR's reader (Manifest.parse/1, then entry_layers/2) refuses with a
    # sentence: each refusal the vector names is one of these, and no
    # sentence is two refusals'.
    @refusals %{
      "schema_version_not_2" => ["Unsupported manifest schema version: 1"],
      "no_content_layer" => ["the manifest carries no entry's content layer"],
      "two_content_layers" => ["the manifest carries more than one content layer"],
      "two_reagent_layers" => [
        "the manifest carries more than one application/vnd.cyfr.functions.v1+json layer",
        "the manifest carries more than one application/vnd.cyfr.wit.v1.tar+gzip layer"
      ],
      "reagent_layer_missing" => ["a reagent's manifest lacks its functions or WIT layer"],
      "tincture_with_reagent_layer" => ["a tincture's manifest carries a reagent's layer"],
      "two_optional_layers" => [
        "the manifest carries more than one application/vnd.cyfr.readme.v1+markdown layer",
        "the manifest carries more than one application/vnd.cyfr.source.v1.tar+gzip layer"
      ],
      "kind_not_the_paths" => [
        "the manifest's content is a tincture's, and its repository names a reagent (r/)",
        "the manifest's content is a reagent's, and its repository names a tincture (t/)"
      ]
    }

    @roles ~w(content functions wit readme source)a

    # Each blob of a built manifest is filled with its own byte, so a layer
    # carrying another role's digest shows.
    @fills %{config: "c", content: "n", functions: "f", wit: "w", readme: "r", source: "s"}

    defp oci, do: Jason.decode!(File.read!(@wire))["oci"]

    defp repository_kind(repository) do
      ref = %Reference{registry: "registry.example", repository: repository, tag: "0.1.0"}
      {:ok, %Prima.ComponentRef{kind: kind}} = Reference.to_component_ref(ref)
      kind
    end

    # A layer's role, by its media type.
    defp role(oci, media_type) do
      if media_type in Map.values(oci["content_media_types"]) do
        :content
      else
        Enum.find(@roles, &(oci["#{&1}_media_type"] == media_type))
      end
    end

    test "the layout's media types and annotations are the vector's" do
      oci = oci()

      assert Manifest.manifest_media_type() == oci["manifest_media_type"]
      assert Manifest.artifact_type() == oci["artifact_type"]
      assert Manifest.config_media_type() == oci["config_media_type"]

      assert Map.new(Prima.ComponentRef.kinds(), &{&1, Manifest.content_media_type(&1)}) ==
               oci["content_media_types"]

      assert Manifest.functions_media_type() == oci["functions_media_type"]
      assert Manifest.wit_media_type() == oci["wit_media_type"]
      assert Manifest.readme_media_type() == oci["readme_media_type"]
      assert Manifest.source_media_type() == oci["source_media_type"]

      every =
        Manifest.build_annotations(%{
          name: "city-greeting",
          version: "0.2.0",
          description: "Greets a city",
          license: "MIT"
        })

      assert Enum.sort(Map.keys(every)) == Enum.sort(oci["annotations"])
    end

    test "an entry's repository is <namespace>/<kind>/<name>, and every other repository is refused" do
      %{"valid" => valid, "invalid" => invalid} = oci()["repositories"]
      assert valid != [] and invalid != []

      for %{"repository" => repository} = entry <- valid do
        ref = %Reference{registry: "registry.example", repository: repository, tag: "0.1.0"}

        cref = %Prima.ComponentRef{
          kind: entry["kind"],
          namespace: entry["namespace"],
          name: entry["name"],
          version: "0.1.0"
        }

        assert Reference.to_component_ref(ref) == {:ok, cref}
        assert Reference.from_component_ref(cref, "registry.example") == {:ok, ref}
      end

      for %{"why" => why, "repository" => repository} <- invalid do
        ref = %Reference{registry: "registry.example", repository: repository, tag: "0.1.0"}

        assert {:error, sentence} = Reference.to_component_ref(ref), why
        assert sentence =~ "names no entry", why
      end
    end

    test "each valid manifest reads to its kind and its layers' digests by role, under its repository" do
      valid = oci()["manifests"]["valid"]
      assert valid != []

      for %{"why" => why, "repository" => repository, "manifest" => manifest} = entry <- valid do
        assert {:ok, parsed} = Manifest.parse(Jason.encode!(manifest)), why
        assert {:ok, layers} = Manifest.entry_layers(parsed, repository_kind(repository)), why

        read = %{
          "kind" => layers.kind,
          "layers" => Map.new(@roles, &{Atom.to_string(&1), layers[&1] && layers[&1]["digest"]})
        }

        assert read == Map.take(entry, ["kind", "layers"]), why
      end
    end

    test "each refused manifest is refused with the refusal it names, under its repository" do
      invalid = oci()["manifests"]["invalid"]

      assert invalid |> Enum.map(& &1["refusal"]) |> Enum.uniq() |> Enum.sort() ==
               @refusals |> Map.keys() |> Enum.sort()

      for %{"why" => why, "repository" => repository, "manifest" => manifest} = entry <- invalid do
        read =
          with {:ok, parsed} <- Manifest.parse(Jason.encode!(manifest)),
               do: Manifest.entry_layers(parsed, repository_kind(repository))

        assert {:error, sentence} = read, why
        assert sentence in Map.fetch!(@refusals, entry["refusal"]), "#{why}: #{sentence}"
      end
    end

    test "the pusher builds each valid manifest whole, from blobs of its sizes" do
      oci = oci()

      for %{"why" => why, "kind" => kind, "manifest" => manifest} <- oci["manifests"]["valid"] do
        blob = fn %{"size" => size}, role -> String.duplicate(@fills[role], size) end
        config = blob.(manifest["config"], :config)

        blobs =
          Map.new(manifest["layers"], fn layer ->
            role = role(oci, layer["mediaType"])
            {role, blob.(layer, role)}
          end)

        opts =
          for {role, key} <- [
                functions: :functions_bytes,
                wit: :wit_bytes,
                readme: :readme_bytes,
                source: :source_bytes
              ],
              Map.has_key?(blobs, role),
              do: {key, blobs[role]}

        annotations =
          Manifest.build_annotations(%{
            name: manifest["annotations"]["org.opencontainers.image.title"],
            version: manifest["annotations"]["org.opencontainers.image.version"]
          })

        assert {:ok, json, _config_digest, _content_digest} =
                 Manifest.build(config, blobs.content, kind, annotations, opts)

        digest = fn descriptor, bytes ->
          %{descriptor | "digest" => Prima.Digest.sha256(bytes)}
        end

        built =
          manifest
          |> Map.update!("config", &digest.(&1, config))
          |> Map.update!("layers", fn layers ->
            Enum.map(layers, &digest.(&1, blobs[role(oci, &1["mediaType"])]))
          end)

        assert Jason.decode!(json) == built, why
      end
    end
  end

  describe "build -> parse roundtrip" do
    test "manifest survives roundtrip" do
      config = %{"name" => "roundtrip-test", "version" => "1.0.0"}
      wasm = :crypto.strong_rand_bytes(256)
      annotations = %{"custom" => "value"}

      {:ok, json, config_digest, wasm_digest} =
        Manifest.build(config, wasm, "r", annotations, @described)

      {:ok, parsed} = Manifest.parse(json)

      assert parsed.config["digest"] == config_digest
      assert hd(parsed.layers)["digest"] == wasm_digest
      assert parsed.annotations["custom"] == "value"
    end

    test "roundtrip with all layers preserves layer descriptors" do
      config = %{"name" => "full-test", "version" => "2.0.0"}
      wasm = :crypto.strong_rand_bytes(128)
      readme = "# Full Test Reagent"
      source = :crypto.strong_rand_bytes(64)

      {:ok, json, config_digest, wasm_digest} =
        Manifest.build(
          config,
          wasm,
          "r",
          %{},
          @described ++ [readme_bytes: readme, source_bytes: source]
        )

      {:ok, parsed} = Manifest.parse(json)

      assert parsed.config["digest"] == config_digest
      assert {:ok, layers} = Manifest.entry_layers(parsed, "r")
      assert layers.kind == "r"
      assert layers.content["digest"] == wasm_digest
      assert layers.functions["digest"] == Prima.Digest.sha256(@functions)
      assert layers.wit["digest"] == Prima.Digest.sha256(@wit)
      assert layers.readme["size"] == byte_size(readme)
      assert layers.source["size"] == byte_size(source)
    end

    test "a tincture's manifest reads back as a tincture's" do
      tree = :crypto.strong_rand_bytes(128)
      {:ok, json, _config_digest, tree_digest} = Manifest.build(%{}, tree, "t")
      {:ok, parsed} = Manifest.parse(json)

      assert {:ok, %{kind: "t", content: %{"digest" => ^tree_digest}, functions: nil, wit: nil}} =
               Manifest.entry_layers(parsed, "t")
    end
  end
end
