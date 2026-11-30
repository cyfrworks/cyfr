# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentPathTest do
  use ExUnit.Case, async: true

  alias Compendium.ComponentId
  alias Compendium.ComponentPath

  describe "base_prefix/0 and root/0" do
    test "is tenant-relative — the context handed to Arca names the athanor" do
      assert ComponentPath.base_prefix() == ["entries"]
      assert ComponentPath.root() == "entries"
    end
  end

  describe "version_dir/4" do
    test "produces a tenant-relative version path, publisher before the kind's letter" do
      assert ComponentPath.version_dir("r", "local", "my-tool", "1.0.0") ==
               ["entries", "local", "r", "my-tool", "1.0.0"]
    end

    test "a reagent and a tincture of one name and version are two version directories" do
      reagent = ComponentPath.version_dir("r", "acme", "board", "1.0.0")
      tincture = ComponentPath.version_dir("t", "acme", "board", "1.0.0")

      refute reagent == tincture
      assert {:ok, %{kind: "r", name: "board"}} = ComponentPath.parse(reagent)
      assert {:ok, %{kind: "t", name: "board"}} = ComponentPath.parse(tincture)
      assert ComponentPath.locate(reagent) == {:dir, reagent, ComponentPath.manifest_name()}
      assert ComponentPath.locate(tincture) == {:dir, tincture, ComponentPath.manifest_name()}
    end
  end

  describe "a reagent's component and WIT folder" do
    test "wasm_name/0 is reagent.wasm and wasm_path/3 appends it to the reagent's version directory" do
      assert ComponentPath.wasm_name() == "reagent.wasm"

      assert ComponentPath.wasm_path("local", "my-tool", "1.0.0") ==
               ["entries", "local", "r", "my-tool", "1.0.0", "reagent.wasm"]
    end

    test "wit_dir/3 is the reagent's wit folder" do
      assert ComponentPath.wit_name() == "wit"

      assert ComponentPath.wit_dir("local", "my-tool", "1.0.0") ==
               ["entries", "local", "r", "my-tool", "1.0.0", "wit"]
    end
  end

  describe "artifact_path/4" do
    test "is a reagent's component and a tincture's version directory" do
      assert ComponentPath.artifact_path("r", "acme", "board", "1.0.0") ==
               ComponentPath.wasm_path("acme", "board", "1.0.0")

      assert ComponentPath.artifact_path("t", "acme", "board", "1.0.0") ==
               ComponentPath.version_dir("t", "acme", "board", "1.0.0")
    end
  end

  describe "file_path/5" do
    test "produces a tenant-relative path to an arbitrary file" do
      assert ComponentPath.file_path("t", "local", "my-page", "1.0.0", "README.md") ==
               ["entries", "local", "t", "my-page", "1.0.0", "README.md"]
    end
  end

  describe "name_dir/3" do
    test "produces a tenant-relative name directory" do
      assert ComponentPath.name_dir("r", "local", "my-tool") ==
               ["entries", "local", "r", "my-tool"]
    end
  end

  describe "kind_dir/2 and publisher_dir/1" do
    test "a publisher directory holds one directory per kind's letter" do
      assert ComponentPath.publisher_dir("acme") == ["entries", "acme"]
      assert ComponentPath.kind_dir("t", "acme") == ["entries", "acme", "t"]
      assert ComponentPath.publisher_dir(nil) == ["entries", "local"]
      assert ComponentPath.kind_dir("r", nil) == ["entries", "local", "r"]
    end
  end

  describe "the seed bundle" do
    test "lives under the reserved seed root, outside every athanor's tree" do
      assert Arca.Storage.seed_prefix("entries") == ["seed", "entries"]
      assert "entries" in Arca.Storage.seed_roots()
    end
  end

  describe "locate/1 — the overlay's unit grammar" do
    test "the unit is exactly the version directory, sentinel'd by the manifest" do
      vd = ComponentPath.version_dir("r", "local", "my-tool", "1.0.0")

      assert ComponentPath.locate(vd) == {:dir, vd, ComponentPath.manifest_name()}
      assert ComponentPath.locate(vd ++ ["src", "lib.rs"]) == {:dir, vd, "cyfr-manifest.json"}

      assert ComponentPath.locate(ComponentPath.name_dir("r", "local", "my-tool")) ==
               :above_unit

      assert ComponentPath.locate(ComponentPath.kind_dir("r", "local")) == :above_unit
      assert ComponentPath.locate(ComponentPath.publisher_dir("local")) == :above_unit
      assert ComponentPath.locate(ComponentPath.base_prefix()) == :above_unit
    end

    test "every path helper lands at or below the unit its own arguments name" do
      # The grammar and the constructors can never disagree about where
      # the unit sits.
      tincture = ComponentPath.version_dir("t", "acme", "widget", "2.1.0")

      for path <- [
            tincture,
            ComponentPath.artifact_path("t", "acme", "widget", "2.1.0"),
            ComponentPath.file_path("t", "acme", "widget", "2.1.0", "index.html"),
            ComponentPath.manifest_path("t", "acme", "widget", "2.1.0")
          ] do
        assert {:dir, ^tincture, _sentinel} = ComponentPath.locate(path)
      end

      reagent = ComponentPath.version_dir("r", "acme", "widget", "2.1.0")

      for path <- [
            reagent,
            ComponentPath.wasm_path("acme", "widget", "2.1.0"),
            ComponentPath.wit_dir("acme", "widget", "2.1.0") ++ ["world.wit"],
            ComponentPath.artifact_path("r", "acme", "widget", "2.1.0"),
            ComponentPath.manifest_path("r", "acme", "widget", "2.1.0")
          ] do
        assert {:dir, ^reagent, _sentinel} = ComponentPath.locate(path)
      end
    end

    test "only the grammar mints a unit — junk five-segment shapes stay plain storage" do
      # A unit is a claim the storage layer acts on (copy-on-write, origin,
      # status); depth alone must not create one.
      for junk <- [
            ["entries", "local", "x", "x", "1.0.0"],
            ["entries", "local", "r", "x", "not-semver"],
            ["entries", "local", "r", "!!", "1.0.0"],
            ["entries", "", "r", "x", "1.0.0"]
          ] do
        assert ComponentPath.locate(junk) == :above_unit
        assert ComponentPath.parse(junk) == :error
      end
    end
  end

  describe "parse/1" do
    test "answers the kind, publisher, name, version and what follows the version" do
      assert ComponentPath.parse(["entries", "acme", "t", "board", "1.0.0", "index.html"]) ==
               {:ok,
                %{
                  kind: "t",
                  publisher: "acme",
                  name: "board",
                  version: "1.0.0",
                  rest: ["index.html"]
                }}
    end

    test "reads back every kind's version directory" do
      for kind <- Prima.ComponentRef.kinds() do
        assert {:ok, %{kind: ^kind, rest: []}} =
                 ComponentPath.parse(ComponentPath.version_dir(kind, "local", "x", "1.0.0"))
      end
    end

    test "refuses a kind that is not a letter of the entry kinds" do
      # A plural or long word, the scrolls' reserved letter, an unknown
      # letter and the agent's source kind name no directory of an entry.
      for kind <- ["reagents", "tinctures", "reagent", "tincture", "s", "x", "agent"] do
        assert ComponentPath.parse(["entries", "local", kind, "x", "1.0.0"]) == :error
      end
    end

    test "refuses the kind before the publisher and any other root" do
      assert ComponentPath.parse(["entries", "r", "local", "x", "1.0.0"]) == :error
      assert ComponentPath.parse(["components", "local", "r", "x", "1.0.0"]) == :error
      assert ComponentPath.parse(["components", "reagents", "local", "x", "1.0.0"]) == :error
    end
  end

  describe "default_publisher/0" do
    test "is the local namespace, and local_publisher?/1 agrees" do
      assert ComponentPath.default_publisher() == "local"
      assert ComponentPath.local_publisher?(ComponentPath.default_publisher())
    end
  end

  describe "normalize_publisher/1" do
    test "collapses nil/empty to the local namespace" do
      assert ComponentPath.normalize_publisher(nil) == "local"
      assert ComponentPath.normalize_publisher("") == "local"
    end

    test "passes a concrete publisher through unchanged" do
      assert ComponentPath.normalize_publisher("acme") == "acme"
    end

    test "nil/empty/local publisher all yield the same version path" do
      paths =
        for pub <- [nil, "", "local"] do
          ComponentPath.version_dir("r", pub, "foo", "1.0.0")
        end

      assert Enum.uniq(paths) |> length() == 1
    end
  end

  describe "publisher normalization agrees with ComponentId" do
    test "an absent publisher resolves to the same id AND the same path as an explicit local" do
      # The id chokepoint and the path chokepoint must normalize publisher
      # identically, or a nil-publisher entry would be addressed by one id
      # and stored at a different path.
      assert ComponentId.compute("r", nil, "foo", "1.0.0", "ath_a") ==
               ComponentId.compute("r", "local", "foo", "1.0.0", "ath_a")

      assert ComponentPath.version_dir("r", nil, "foo", "1.0.0") ==
               ComponentPath.version_dir("r", "local", "foo", "1.0.0")
    end
  end
end
