# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.ManifestTest do
  use ExUnit.Case, async: true

  alias Compendium.OCI.Manifest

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

  describe "entry_layers/1" do
    defp layer(media_type, label),
      do: %{"mediaType" => media_type, "digest" => "sha256:" <> label, "size" => 1}

    defp reagent_layers,
      do: [layer(@reagent_type, "wasm"), layer(@functions_type, "fns"), layer(@wit_type, "wit")]

    defp entry_layers(layers), do: Manifest.entry_layers(%{layers: layers})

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

      assert entry_layers([content]) ==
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
               entry_layers([layer(@tincture_type, "tree"), readme | other] ++ [source])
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
        assert entry_layers([content | described]) ==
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
    test "is the entry's kind: a reagent's component or a tincture's tree" do
      assert Manifest.content_media_type("r") == @reagent_type
      assert Manifest.content_media_type("t") == @tincture_type
    end

    test "names a media type for every entry kind" do
      for kind <- Prima.ComponentRef.kinds() do
        assert is_binary(Manifest.content_media_type(kind))
      end
    end

    test "an unknown kind raises instead of silently tagging as a reagent" do
      for kind <- ["s", "reagent", "gadget"] do
        assert_raise KeyError, fn -> Manifest.content_media_type(kind) end
      end
    end
  end

  describe "media type constants" do
    test "readme_media_type returns expected string" do
      assert Manifest.readme_media_type() == "application/vnd.cyfr.readme.v1+markdown"
    end

    test "source_media_type returns expected string" do
      assert Manifest.source_media_type() == "application/vnd.cyfr.source.v1.tar+gzip"
    end

    test "a reagent's functions and WIT folder media types" do
      assert Manifest.functions_media_type() == @functions_type
      assert Manifest.wit_media_type() == @wit_type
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
      assert {:ok, layers} = Manifest.entry_layers(parsed)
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
               Manifest.entry_layers(parsed)
    end
  end
end
