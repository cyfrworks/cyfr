# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.DependencyResolverTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Compendium.DependencyResolver

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_dep_test_#{:rand.uniform(100_000)}")
    File.mkdir_p!(test_dir)
    prev_base = Application.fetch_env!(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_dir)

    ctx = Sanctum.TestContext.local()

    on_exit(fn ->
      Application.put_env(:arca, :base_path, prev_base)
      File.rm_rf!(test_dir)
    end)

    {:ok, ctx: ctx, test_dir: test_dir}
  end

  # ============================================================================
  # extract_from_manifest/2
  # ============================================================================

  describe "extract_from_manifest/2" do
    test "extracts static dependencies from manifest" do
      manifest = %{
        "dependencies" => %{
          "static" => [
            %{
              "ref" => "r:local.claude:0.1.0",
              "optional" => false,
              "reason" => "Claude API provider"
            },
            %{
              "ref" => "r:local.openai:0.1.0",
              "optional" => true,
              "reason" => "OpenAI API provider"
            }
          ]
        }
      }

      assert {:ok, deps} = DependencyResolver.extract_from_manifest(manifest, "comp_test")
      assert length(deps) == 2

      claude = Enum.find(deps, &(&1.dep_name == "claude"))
      assert claude.dependency_ref == "r:local.claude:0.1.0"
      assert claude.dep_kind == "r"
      assert claude.dep_namespace == "local"
      assert claude.dep_version == "0.1.0"
      assert claude.optional == false
      assert claude.reason == "Claude API provider"

      openai = Enum.find(deps, &(&1.dep_name == "openai"))
      assert openai.optional == true
    end

    test "returns empty list when no dependencies declared" do
      manifest = %{"version" => "1.0.0"}
      assert {:ok, []} = DependencyResolver.extract_from_manifest(manifest, "comp_test")
    end

    test "returns empty list for nil manifest" do
      assert {:ok, []} = DependencyResolver.extract_from_manifest(nil, "comp_test")
    end

    test "returns empty list when static is nil" do
      manifest = %{"dependencies" => %{"dynamic" => %{"discovery" => "entry.search"}}}
      assert {:ok, []} = DependencyResolver.extract_from_manifest(manifest, "comp_test")
    end

    test "returns error for invalid ref" do
      # Empty, kindless, a kind's word in place of its letter, and the
      # scrolls' reserved letter.
      for ref <- ["", "local.claude:0.1.0", "reagent:local.claude:0.1.0", "s:local.notes"] do
        manifest = %{
          "dependencies" => %{
            "static" => [
              %{"ref" => ref, "optional" => false}
            ]
          }
        }

        assert {:error, _reason} = DependencyResolver.extract_from_manifest(manifest, "comp_test")
      end
    end

    test "accepts versionless dependency ref" do
      manifest = %{
        "dependencies" => %{
          "static" => [
            %{"ref" => "t:local.claude", "optional" => false}
          ]
        }
      }

      assert {:ok, [dep]} = DependencyResolver.extract_from_manifest(manifest, "comp_test")
      assert dep.dep_name == "claude"
      assert dep.dep_kind == "t"
      assert dep.dep_namespace == "local"
      assert dep.dep_version == nil
    end

    test "defaults optional to false when not specified" do
      manifest = %{
        "dependencies" => %{
          "static" => [
            %{"ref" => "r:local.claude:0.1.0"}
          ]
        }
      }

      assert {:ok, [dep]} = DependencyResolver.extract_from_manifest(manifest, "comp_test")
      assert dep.optional == false
    end
  end

  # ============================================================================
  # classify_availability/2
  # ============================================================================

  describe "classify_availability/2" do
    test "classifies present deps as present", %{ctx: ctx} do
      # Register a reagent that a dep refers to
      {:ok, _} = register_test_reagent(ctx, "claude", "0.1.0")

      deps = [
        %{
          dependency_ref: "r:local.claude:0.1.0",
          dep_kind: "r",
          dep_namespace: "local",
          dep_name: "claude",
          dep_version: "0.1.0",
          optional: false
        }
      ]

      result = DependencyResolver.classify_availability(ctx, deps)
      assert length(result.present) == 1
      assert result.missing == []
      assert result.optional_missing == []
      assert result.all_satisfied == true
    end

    test "classifies missing required deps as missing", %{ctx: ctx} do
      deps = [
        %{
          dependency_ref: "r:local.nonexistent:0.1.0",
          dep_kind: "r",
          dep_namespace: "local",
          dep_name: "nonexistent",
          dep_version: "0.1.0",
          optional: false
        }
      ]

      result = DependencyResolver.classify_availability(ctx, deps)
      assert result.present == []
      assert length(result.missing) == 1
      assert result.all_satisfied == false
    end

    test "classifies missing optional deps as optional_missing", %{ctx: ctx} do
      deps = [
        %{
          dependency_ref: "r:local.nonexistent:0.1.0",
          dep_kind: "r",
          dep_namespace: "local",
          dep_name: "nonexistent",
          dep_version: "0.1.0",
          optional: true
        }
      ]

      result = DependencyResolver.classify_availability(ctx, deps)
      assert result.present == []
      assert result.missing == []
      assert length(result.optional_missing) == 1
      assert result.all_satisfied == true
    end

    test "a dependency is met only by an entry of its kind", %{ctx: ctx} do
      # A tincture named board; no reagent of that name.
      unit =
        Arca.Test.UnitFixtures.tenant_component!(ctx, "t", "local", "board", "1.0.0",
          manifest: %{
            "name" => "board",
            "version" => "1.0.0",
            "tincture" => %{"entry" => "index.html"}
          },
          files: [{"index.html", "<html></html>"}]
        )

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, unit)

      manifest = %{
        "dependencies" => %{
          "static" => [
            "r:local.board:1.0.0",
            "r:local.board",
            "t:local.board:1.0.0",
            "t:local.board"
          ]
        }
      }

      {:ok, deps} = DependencyResolver.extract_from_manifest(manifest, "comp_root")
      result = DependencyResolver.classify_availability(ctx, deps)

      assert Enum.map(result.present, & &1.dependency_ref) == [
               "t:local.board:1.0.0",
               "t:local.board"
             ]

      assert Enum.map(result.missing, & &1.dependency_ref) == [
               "r:local.board:1.0.0",
               "r:local.board"
             ]

      assert result.all_satisfied == false
    end

    test "handles empty deps list", %{ctx: ctx} do
      result = DependencyResolver.classify_availability(ctx, [])
      assert result.present == []
      assert result.missing == []
      assert result.optional_missing == []
      assert result.all_satisfied == true
    end
  end

  # ============================================================================
  # has_dynamic_deps?/1
  # ============================================================================

  describe "has_dynamic_deps?/1" do
    test "returns true when dynamic section exists" do
      manifest = %{
        "dependencies" => %{
          "dynamic" => %{
            "discovery" => "entry.search",
            "description" => "Discovers providers at runtime"
          }
        }
      }

      assert DependencyResolver.has_dynamic_deps?(manifest) == true
    end

    test "returns false when no dynamic section" do
      manifest = %{
        "dependencies" => %{
          "static" => [%{"ref" => "r:local.claude:0.1.0"}]
        }
      }

      assert DependencyResolver.has_dynamic_deps?(manifest) == false
    end

    test "returns false for nil manifest" do
      assert DependencyResolver.has_dynamic_deps?(nil) == false
    end

    test "returns false when no dependencies at all" do
      assert DependencyResolver.has_dynamic_deps?(%{}) == false
    end
  end

  # ============================================================================
  # resolve_tree/3
  # ============================================================================

  describe "resolve_tree/3" do
    test "returns empty tree when no dependencies", %{ctx: ctx} do
      manifest = %{"version" => "1.0.0"}
      assert {:ok, []} = DependencyResolver.resolve_tree(ctx, "comp_test", manifest)
    end

    test "returns tree with deps", %{ctx: ctx} do
      manifest = %{
        "dependencies" => %{
          "static" => [
            %{"ref" => "r:local.claude:0.1.0", "optional" => false}
          ]
        }
      }

      assert {:ok, tree} = DependencyResolver.resolve_tree(ctx, "comp_test", manifest)
      assert length(tree) == 1

      node = hd(tree)
      assert node.dep_name == "claude"
      assert node.cycle == false
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  # A reagent of the test guest, its WIT folder under `wit/`.
  defp register_test_reagent(ctx, name, version, metadata \\ %{}) do
    Compendium.Registry.publish_bytes(
      ctx,
      Cyfr.Test.Guests.wasm(:reagent),
      Map.merge(%{name: name, version: version, description: "Test #{name}"}, metadata),
      unit_files: Cyfr.Test.Guests.unit_files(:reagent)
    )
  end

  # ============================================================================
  # A stored manifest that does not decode
  # ============================================================================

  # A row altered outside the publish path: its manifest column holds bytes
  # that are not JSON.
  defp corrupt_manifest!(name) do
    {1, _} =
      Ecto.Query.from(c in Arca.Schemas.Component, where: c.name == ^name)
      |> Arca.Repo.update_all(set: [manifest: ~s({"dependencies": )])

    :ok
  end

  describe "a dependency whose stored manifest does not decode" do
    test "fails the tree rather than reading as a leaf", %{ctx: ctx} do
      {:ok, _} = register_test_reagent(ctx, "damaged-dep", "1.0.0")
      corrupt_manifest!("damaged-dep")

      ref = "r:local.damaged-dep:1.0.0"
      manifest = %{"dependencies" => %{"static" => [%{"ref" => ref}]}}

      assert {:error, {:dependency_unreadable, ^ref, :malformed_manifest}} =
               DependencyResolver.resolve_tree(ctx, "comp_root", manifest)
    end

    test "is no missing dependency to pull: the closure reads as an error", %{ctx: ctx} do
      {:ok, _} = register_test_reagent(ctx, "damaged-root", "1.0.0")
      corrupt_manifest!("damaged-root")

      {:ok, row} = Compendium.Registry.get(ctx, "damaged-root", "1.0.0", "local", "r")
      assert is_binary(row.manifest)
      assert {:error, :malformed_manifest} = Compendium.Pull.missing_deps(ctx, row)

      {:ok, %{entries: rows}} = Compendium.Registry.search(ctx, %{query: "damaged-root"})
      assert [%{manifest: stored}] = Enum.filter(rows, &(&1.name == "damaged-root"))
      assert is_binary(stored)
    end
  end

  # ============================================================================
  # Versionless "latest" determinism
  # ============================================================================

  describe "versionless dependency resolution" do
    test "resolves to the semver-latest release, not adapter row order", %{ctx: ctx} do
      {:ok, _} = register_test_reagent(ctx, "marker-dep", "1.0.0")
      {:ok, _} = register_test_reagent(ctx, "multi-ver", "1.0.0")
      {:ok, _} = register_test_reagent(ctx, "multi-ver", "1.2.0")

      # "1.10.0" sorts before "1.2.0" lexically but after it semantically.
      # Only this release declares a child, so a subtree under the node
      # proves which release's manifest was resolved.
      {:ok, _} =
        register_test_reagent(ctx, "multi-ver", "1.10.0", %{
          manifest:
            Jason.encode!(%{
              "dependencies" => %{"static" => [%{"ref" => "r:local.marker-dep:1.0.0"}]}
            })
        })

      manifest = %{"dependencies" => %{"static" => [%{"ref" => "r:local.multi-ver"}]}}

      assert {:ok, [node]} = DependencyResolver.resolve_tree(ctx, "comp_root", manifest)
      assert node.dep_name == "multi-ver"
      assert [child] = node.children
      assert child.dep_name == "marker-dep"
    end
  end
end
