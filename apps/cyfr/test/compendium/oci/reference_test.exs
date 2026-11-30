# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.ReferenceTest do
  use ExUnit.Case, async: true

  alias Compendium.OCI.Reference

  describe "parse/1" do
    test "parses full OCI reference with registry, repo, and tag" do
      assert {:ok, ref} = Reference.parse("ghcr.io/cyfr/r/data-processor:1.2.0")
      assert ref.registry == "ghcr.io"
      assert ref.repository == "cyfr/r/data-processor"
      assert ref.tag == "1.2.0"
      assert ref.digest == nil
    end

    test "parses reference with digest" do
      assert {:ok, ref} =
               Reference.parse(
                 "ghcr.io/cyfr/r/data-processor@sha256:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
               )

      assert ref.registry == "ghcr.io"
      assert ref.repository == "cyfr/r/data-processor"
      assert ref.tag == nil

      assert ref.digest ==
               "sha256:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    end

    test "parses docker.io reference" do
      assert {:ok, ref} = Reference.parse("docker.io/library/nginx:latest")
      assert ref.registry == "docker.io"
      assert ref.repository == "library/nginx"
      assert ref.tag == "latest"
    end

    test "parses reference without tag" do
      assert {:ok, ref} = Reference.parse("ghcr.io/cyfr/r/claude")
      assert ref.registry == "ghcr.io"
      assert ref.repository == "cyfr/r/claude"
      assert ref.tag == nil
    end

    test "parses localhost registry with port" do
      assert {:ok, ref} = Reference.parse("localhost:5000/test/repo:v1")
      assert ref.registry == "localhost:5000"
      assert ref.repository == "test/repo"
      assert ref.tag == "v1"
    end

    test "parses reference with no explicit registry" do
      assert {:ok, ref} = Reference.parse("cyfr/r/data-processor:1.0.0")
      assert ref.registry == Compendium.RegistryHost.canonical_host()
      assert ref.repository == "cyfr/r/data-processor"
      assert ref.tag == "1.0.0"
    end

    test "single-segment reference defaults registry" do
      assert {:ok, ref} = Reference.parse("myrepo")
      assert ref.registry == Compendium.RegistryHost.canonical_host()
      assert ref.repository == "myrepo"
    end

    test "returns error for empty string" do
      assert {:error, "OCI reference cannot be empty"} = Reference.parse("")
    end

    test "returns error for non-string" do
      assert {:error, "OCI reference must be a string"} = Reference.parse(42)
    end
  end

  describe "to_string/1" do
    test "formats reference with tag" do
      ref = %Reference{registry: "ghcr.io", repository: "cyfr/r/dp", tag: "1.2.0"}
      assert Reference.to_string(ref) == "ghcr.io/cyfr/r/dp:1.2.0"
    end

    test "formats reference with digest" do
      ref = %Reference{
        registry: "ghcr.io",
        repository: "cyfr/r/dp",
        tag: nil,
        digest: "sha256:abc"
      }

      assert Reference.to_string(ref) == "ghcr.io/cyfr/r/dp@sha256:abc"
    end

    test "defaults tag to latest" do
      ref = %Reference{registry: "ghcr.io", repository: "cyfr/r/dp", tag: nil}
      assert Reference.to_string(ref) == "ghcr.io/cyfr/r/dp:latest"
    end
  end

  describe "from_component_ref/2" do
    test "builds a reagent's repository, <namespace>/r/<name>" do
      cref = %Prima.ComponentRef{
        kind: "r",
        namespace: "cyfr",
        name: "data-processor",
        version: "1.2.0"
      }

      assert {:ok, ref} = Reference.from_component_ref(cref, "ghcr.io")
      assert ref.registry == "ghcr.io"
      assert ref.repository == "cyfr/r/data-processor"
      assert ref.tag == "1.2.0"
    end

    test "builds a tincture's repository, <namespace>/t/<name>" do
      cref = %Prima.ComponentRef{kind: "t", namespace: "alice", name: "board", version: "2.0.0"}

      assert {:ok, ref} = Reference.from_component_ref(cref, "registry.cyfr.run")
      assert ref.repository == "alice/t/board"
    end

    test "refuses a kind that is not an entry kind's letter" do
      for kind <- ["reagent", "s"] do
        cref = %Prima.ComponentRef{kind: kind, namespace: "alice", name: "x", version: "1.0.0"}

        assert {:error, msg} = Reference.from_component_ref(cref, "registry.cyfr.run")
        assert msg =~ "an entry's kind is r for a reagent or t for a tincture"
      end
    end
  end

  describe "to_component_ref/1" do
    test "reads a reagent's repository" do
      ref = %Reference{
        registry: "registry.cyfr.run",
        repository: "cyfr/r/data-processor",
        tag: "1.2.0"
      }

      assert Reference.to_component_ref(ref) ==
               {:ok,
                %Prima.ComponentRef{
                  kind: "r",
                  namespace: "cyfr",
                  name: "data-processor",
                  version: "1.2.0"
                }}
    end

    test "reads a tincture's repository" do
      ref = %Reference{registry: "registry.cyfr.run", repository: "alice/t/board", tag: "0.1.0"}

      assert Reference.to_component_ref(ref) ==
               {:ok,
                %Prima.ComponentRef{
                  kind: "t",
                  namespace: "alice",
                  name: "board",
                  version: "0.1.0"
                }}
    end

    # Any repository but <namespace>/<kind>/<name>, its kind r or t and its
    # namespace and name in the reference grammar, names no entry.
    test "refuses a repository that names no entry" do
      for repository <- [
            # A plural word for a kind.
            "alice/catalysts/x",
            "alice/reagents/x",
            # A letter that is no entry kind's.
            "alice/c/x",
            # Reserved for scrolls.
            "alice/s/x",
            # A name outside the grammar.
            "alice/r/Bad_Name",
            "alice/r/-x",
            # A namespace outside the grammar.
            "Alice/r/x",
            # Two segments or four.
            "library/nginx",
            "alice/r/x/extra"
          ] do
        ref = %Reference{registry: "registry.cyfr.run", repository: repository, tag: "1.0.0"}

        assert {:error, msg} = Reference.to_component_ref(ref),
               "#{repository} was read as an entry"

        assert msg ==
                 "OCI repository '#{repository}' names no entry: an entry's repository is " <>
                   "<namespace>/<kind>/<name>, its kind r for a reagent or t for a tincture"
      end
    end
  end

  describe "roundtrip" do
    test "ComponentRef -> OCI Reference -> ComponentRef, for each entry kind" do
      for kind <- ["r", "t"] do
        original = %Prima.ComponentRef{
          kind: kind,
          namespace: "cyfr",
          name: "sentiment",
          version: "1.0.0"
        }

        assert {:ok, oci_ref} = Reference.from_component_ref(original, "ghcr.io")
        assert Reference.to_component_ref(oci_ref) == {:ok, original}
      end
    end

    test "parse -> to_string roundtrip" do
      input = "ghcr.io/cyfr/r/data-processor:1.2.0"
      assert {:ok, ref} = Reference.parse(input)
      assert Reference.to_string(ref) == input
    end
  end

  describe "oci_ref?/1" do
    test "returns true for OCI-style references" do
      assert Reference.oci_ref?("ghcr.io/cyfr/r/data-processor:1.2.0")
      assert Reference.oci_ref?("docker.io/library/nginx:latest")
      assert Reference.oci_ref?("localhost:5000/test/repo:v1")
    end

    test "returns false for local paths" do
      refute Reference.oci_ref?("./components/test.wasm")
      refute Reference.oci_ref?("/absolute/path/test.wasm")
    end

    test "returns false for registry references" do
      refute Reference.oci_ref?("r:local.claude:0.1.0")
      refute Reference.oci_ref?("local.claude:0.1.0")
    end

    test "returns false for non-strings" do
      refute Reference.oci_ref?(nil)
      refute Reference.oci_ref?(42)
    end
  end

  describe "api_base/1" do
    test "a registry off this machine is reached over https" do
      for registry <- ["registry.cyfr.run", "ghcr.io", "10.0.0.5:5000", "localhost.example"] do
        ref = %Reference{registry: registry, repository: "test", tag: nil}
        assert Reference.api_base(ref) == "https://" <> registry
      end
    end

    test "a loopback registry is reached over http" do
      for registry <- ["localhost:5000", "localhost", "127.0.0.1:19", "127.1.2.3", "[::1]:5000"] do
        ref = %Reference{registry: registry, repository: "test", tag: nil}
        assert Reference.api_base(ref) == "http://" <> registry
      end
    end
  end
end
