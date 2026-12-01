# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.RegistryTest.FailingPutAdapter do
  @moduledoc false
  # Delegates to the Local adapter but refuses to write `boom.js` —
  # simulates an object-store write failing partway through a multi-file
  # tincture store.
  use Arca.Storage.TestDouble

  def put(actor, path, content) do
    if List.last(path) == "boom.js" do
      {:error, :injected_write_failure}
    else
      Arca.Adapters.Local.put(actor, path, content)
    end
  end
end

defmodule Compendium.RegistryTest do
  use ExUnit.Case, async: false

  alias Compendium.Registry

  # The test guest: a reagent's component, and the WIT folder that
  # describes it, which every registration of a reagent reads.
  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  # The guest's WIT folder as a publish's unit files, under `wit/`.
  defp wit_unit_files,
    do: Cyfr.Test.Guests.unit_files(:reagent)

  # The same folder as `Arca.Test.UnitFixtures.lay_unit!/3` takes files.
  defp wit_layout,
    do:
      for(
        {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
        do: {Enum.join(segments, "/"), bytes}
      )

  # A reagent published with the guest and its WIT folder.
  defp publish(ctx, metadata, opts \\ []) do
    opts = Keyword.update(opts, :unit_files, wit_unit_files(), &(wit_unit_files() ++ &1))
    Registry.publish_bytes(ctx, @valid_wasm, metadata, opts)
  end

  # r:local.weather:1.0.0, a reagent, and t:local.weather:1.0.0, the page
  # of its name, laid in the tree and registered: two entries of one name
  # and version. Answers the two rows.
  defp lay_weather!(ctx) do
    reagent = Compendium.EntryPath.version_dir("r", "local", "weather", "1.0.0")
    tincture = Compendium.EntryPath.version_dir("t", "local", "weather", "1.0.0")

    Arca.Test.UnitFixtures.lay_unit!(
      ctx,
      reagent,
      [
        {"cyfr-manifest.json", Jason.encode!(%{"description" => "The weather, as data"})},
        {"reagent.wasm", @valid_wasm}
      ] ++ wit_layout()
    )

    Arca.Test.UnitFixtures.lay_unit!(ctx, tincture, [
      {"cyfr-manifest.json",
       Jason.encode!(%{
         "description" => "The weather, as a page",
         "tincture" => %{"entry" => "index.html"}
       })},
      {"index.html", "<html></html>"}
    ])

    # A registration reconciles every changed unit of the root with the
    # one it names, so the reagent's may register the tincture too, and
    # the tincture's then answers :unchanged: the rows are read back.
    {:ok, _} = Registry.register_from_arca(ctx, reagent)
    {:ok, _} = Registry.register_from_arca(ctx, tincture)
    {:ok, r} = Registry.get(ctx, "weather", "1.0.0", "local", "r")
    {:ok, t} = Registry.get(ctx, "weather", "1.0.0", "local", "t")
    {r, t}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_registry_test_#{:rand.uniform(100_000)}")
    File.mkdir_p!(test_dir)
    prev_base = Application.fetch_env!(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_dir)

    ctx = Sanctum.TestContext.local()

    on_exit(fn ->
      Application.put_env(:arca, :base_path, prev_base)
      File.rm_rf!(test_dir)
    end)

    {:ok, test_dir: test_dir, ctx: ctx}
  end

  describe "publish_bytes/4" do
    test "publishes a reagent's component to the registry", %{ctx: ctx} do
      {:ok, entry} =
        publish(ctx, %{
          name: "test-tool",
          version: "1.0.0",
          description: "A test reagent"
        })

      assert entry.name == "test-tool"
      assert entry.version == "1.0.0"
      assert entry.description == "A test reagent"
      assert entry.kind == "r"

      assert entry.id ==
               Compendium.EntryId.compute("r", "local", "test-tool", "1.0.0", ctx.athanor_id)

      assert String.starts_with?(entry.digest, "sha256:")
      assert entry.inserted_at != nil
    end

    test "stores the component and its WIT folder in the entry's directory", %{ctx: ctx} do
      {:ok, entry} =
        publish(ctx, %{
          name: "blob-test",
          version: "1.0.0"
        })

      # The canonical (athanor-scoped) path: publisher, kind, name, version.
      storage_path = ["entries", "local", "r", "blob-test", "1.0.0", "reagent.wasm"]

      {:ok, content} = Arca.get(Sanctum.Context.actor(ctx), storage_path)
      assert content == @valid_wasm

      for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent) do
        assert {:ok, ^bytes} =
                 Arca.get(
                   Sanctum.Context.actor(ctx),
                   ["entries", "local", "r", "blob-test", "1.0.0" | segments]
                 )
      end

      # Also verify we can get it via get_blob
      {:ok, blob} = Registry.get_blob(ctx, entry.digest)
      assert blob == @valid_wasm
    end

    test "rejects a malformed manifest instead of registering with no declarations", %{ctx: ctx} do
      assert {:error, {:invalid_manifest, _}} =
               publish(ctx, %{
                 name: "bad-manifest",
                 version: "1.0.0",
                 manifest: "{not json"
               })

      # A manifest that parses to a non-object is equally malformed
      assert {:error, {:invalid_manifest, _}} =
               publish(ctx, %{
                 name: "bad-manifest",
                 version: "1.0.0",
                 manifest: ~s(["not", "an", "object"])
               })
    end

    test "allows overwriting local publisher versions", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "overwrite-test",
          version: "1.0.0"
        })

      # Publishing same name:version again should succeed for local publisher
      {:ok, entry} =
        publish(ctx, %{
          name: "overwrite-test",
          version: "1.0.0",
          description: "Updated"
        })

      assert entry.name == "overwrite-test"
    end

    test "rejects duplicate name:version for non-local publisher", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "dup-test",
          version: "1.0.0",
          publisher: "acme"
        })

      assert {:error, {:already_exists, "dup-test", "1.0.0"}} =
               publish(ctx, %{
                 name: "dup-test",
                 version: "1.0.0",
                 publisher: "acme"
               })
    end

    test "validates name format", %{ctx: ctx} do
      assert {:error, {:invalid_name, _}} =
               publish(ctx, %{
                 name: "InvalidName",
                 version: "1.0.0"
               })

      assert {:error, {:invalid_name, _}} =
               publish(ctx, %{
                 name: "invalid name",
                 version: "1.0.0"
               })

      # Single lowercase alphanumeric char is allowed by validate_name/1
      assert {:ok, _} =
               publish(ctx, %{
                 name: "a",
                 version: "1.0.0"
               })
    end

    test "validates version format", %{ctx: ctx} do
      assert {:error, {:invalid_version, _}} =
               publish(ctx, %{
                 name: "valid-name",
                 version: "invalid"
               })

      assert {:error, {:invalid_version, _}} =
               publish(ctx, %{
                 name: "valid-name",
                 version: "1.0"
               })
    end

    test "requires name field", %{ctx: ctx} do
      assert {:error, {:missing_required, :name}} =
               publish(ctx, %{version: "1.0.0"})
    end

    test "requires version field", %{ctx: ctx} do
      assert {:error, {:missing_required, :version}} =
               publish(ctx, %{name: "valid-name"})
    end

    test "accepts metadata fields", %{ctx: ctx} do
      {:ok, entry} =
        publish(ctx, %{
          name: "meta-test",
          version: "1.0.0",
          description: "Test description",
          tags: ["test", "example"],
          category: "utilities",
          license: "MIT"
        })

      assert entry.kind == "r"
      assert entry.description == "Test description"
      assert entry.category == "utilities"
      assert entry.license == "MIT"
    end
  end

  describe "search/2" do
    setup %{ctx: ctx} do
      # Count pre-existing entries
      {:ok, pre_existing} = Registry.search(ctx, %{limit: 1000})
      pre_count = pre_existing.total

      for {name, version, meta} <- [
            {"tool-one", "1.0.0", %{category: "utilities", tags: ["json", "parse"]}},
            {"tool-three", "2.0.0",
             %{category: "utilities", tags: ["json", "format"], license: "MIT"}}
          ] do
        {:ok, _} = publish(ctx, Map.merge(%{name: name, version: version}, meta))
      end

      # A tincture beside them, registered from its tree.
      unit = ["entries", "local", "t", "tool-two", "1.0.0"]

      Arca.Test.UnitFixtures.lay_unit!(ctx, unit, [
        {"cyfr-manifest.json",
         Jason.encode!(%{
           "tincture" => %{"entry" => "index.html"},
           "category" => "api-integrations",
           "tags" => ["http"]
         })},
        {"index.html", "<html></html>"}
      ])

      {:ok, _} = Registry.register_from_arca(ctx, unit)

      {:ok, pre_count: pre_count}
    end

    test "returns all entries when no filters", %{ctx: ctx, pre_count: pre_count} do
      {:ok, result} = Registry.search(ctx, %{limit: 1000})

      assert result.total == 3 + pre_count
      assert length(result.entries) == 3 + pre_count
    end

    test "filters by kind, and refuses a kind that is not a letter", %{ctx: ctx} do
      {:ok, reagents} = Registry.search(ctx, %{kind: "r", query: "tool-"})

      assert reagents.total == 2
      assert Enum.all?(reagents.entries, &(&1.kind == "r"))
      assert Enum.all?(reagents.entries, &String.starts_with?(&1.entry_ref, "r:local.tool-"))

      {:ok, tinctures} = Registry.search(ctx, %{kind: "t", query: "tool-"})

      assert [%{name: "tool-two", kind: "t", entry_ref: "t:local.tool-two:1.0.0"}] =
               tinctures.entries

      for word <- ~w(reagent tincture entry s) do
        assert {:error, {:invalid_kind, _}} = Registry.search(ctx, %{kind: word})
      end
    end

    test "filters by category", %{ctx: ctx} do
      {:ok, result} = Registry.search(ctx, %{category: "utilities"})

      assert result.total == 2
      assert Enum.all?(result.entries, &(&1.category == "utilities"))
    end

    test "filters by tags (AND logic)", %{ctx: ctx} do
      {:ok, result} = Registry.search(ctx, %{tags: ["json"]})
      assert result.total == 2

      {:ok, result2} = Registry.search(ctx, %{tags: ["json", "parse"]})
      assert result2.total == 1
      assert hd(result2.entries).name == "tool-one"
    end

    test "filters by license", %{ctx: ctx} do
      {:ok, result} = Registry.search(ctx, %{license: "MIT"})

      assert result.total == 1
      assert hd(result.entries).name == "tool-three"
    end

    test "filters by text query", %{ctx: ctx} do
      {:ok, result} = Registry.search(ctx, %{query: "tool-one"})

      assert result.total == 1
      assert hd(result.entries).name == "tool-one"
    end

    test "respects limit", %{ctx: ctx} do
      {:ok, result} = Registry.search(ctx, %{limit: 2})

      assert result.total == 2
      assert length(result.entries) == 2
    end

    test "combines filters", %{ctx: ctx} do
      {:ok, result} = Registry.search(ctx, %{kind: "r", category: "utilities"})

      assert result.total == 2
    end
  end

  describe "get/5" do
    test "retrieves an entry by name and version", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "get-test",
          version: "1.0.0"
        })

      {:ok, entry} = Registry.get(ctx, "get-test", "1.0.0", nil, "r")

      assert entry.name == "get-test"
      assert entry.version == "1.0.0"
    end

    test "rejects nil as version" do
      ctx = Sanctum.TestContext.local()
      assert {:error, :version_required} = Registry.get(ctx, "latest-test", nil, nil, "r")
    end

    test "returns error for a non-existent entry", %{ctx: ctx} do
      assert {:error, :not_found} = Registry.get(ctx, "nonexistent", "1.0.0", nil, "r")
    end

    test "returns error for non-existent version", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "version-test",
          version: "1.0.0"
        })

      assert {:error, :not_found} = Registry.get(ctx, "version-test", "2.0.0", nil, "r")
    end
  end

  describe "get_latest/4" do
    test "retrieves most recently published version", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "latest-test",
          version: "1.0.0"
        })

      {:ok, _} =
        publish(ctx, %{
          name: "latest-test",
          version: "2.0.0"
        })

      {:ok, entry} = Registry.get_latest(ctx, "latest-test", nil, "r")

      # Should get most recently published (2.0.0)
      assert entry.version == "2.0.0"
    end

    test "returns error for a non-existent entry", %{ctx: ctx} do
      assert {:error, :not_found} = Registry.get_latest(ctx, "nonexistent", nil, "r")
    end

    test "returns highest semver, not most recently published", %{ctx: ctx} do
      # Publish 1.0.0 first, then 0.9.0 after — get_latest must return 1.0.0
      {:ok, _} =
        publish(ctx, %{
          name: "semver-test",
          version: "1.0.0"
        })

      {:ok, _} =
        publish(ctx, %{
          name: "semver-test",
          version: "0.9.0"
        })

      {:ok, entry} = Registry.get_latest(ctx, "semver-test", nil, "r")

      assert entry.version == "1.0.0"
    end

    test "returns highest semver across many versions", %{ctx: ctx} do
      for v <- ["0.1.0", "2.0.0", "1.5.0", "0.9.9", "2.1.0", "1.0.0"] do
        {:ok, _} =
          publish(ctx, %{
            name: "multi-semver",
            version: v
          })
      end

      {:ok, entry} = Registry.get_latest(ctx, "multi-semver", nil, "r")

      assert entry.version == "2.1.0"
    end
  end

  describe "the latest of a name's rows (Prima.EntryRow.latest_of/1)" do
    defp row(version, inserted_at), do: %{version: version, inserted_at: inserted_at}

    test "picks highest semver regardless of insertion order" do
      older = DateTime.utc_now() |> DateTime.add(-60)
      newer = DateTime.utc_now()

      # "1.2.0" inserted after "1.10.0" — semver must still win the pick.
      assert %{version: "1.10.0"} =
               Prima.EntryRow.latest_of([row("1.10.0", older), row("1.2.0", newer)])
    end

    test "breaks a version tie on inserted_at, and answers nil for no rows" do
      older = DateTime.utc_now() |> DateTime.add(-60)
      newer = DateTime.utc_now()

      assert %{inserted_at: ^newer} =
               Prima.EntryRow.latest_of([row("1.0.0", older), row("1.0.0", newer)])

      assert Prima.EntryRow.latest_of([]) == nil
    end
  end

  describe "get_blob/2" do
    test "retrieves blob by digest", %{ctx: ctx} do
      {:ok, entry} =
        publish(ctx, %{
          name: "blob-test",
          version: "1.0.0"
        })

      {:ok, blob} = Registry.get_blob(ctx, entry.digest)

      assert blob == @valid_wasm
    end

    test "returns error for non-existent blob", %{ctx: ctx} do
      assert {:error, :blob_not_found} = Registry.get_blob(ctx, "sha256:nonexistent")
    end
  end

  describe "delete/5" do
    test "deletes an entry from the registry", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "delete-test",
          version: "1.0.0"
        })

      assert {:ok, _} = Registry.delete(ctx, "delete-test", "1.0.0", nil, "r")
      assert {:error, :not_found} = Registry.get(ctx, "delete-test", "1.0.0", nil, "r")
    end

    # Delete cleanup for profiles and webhook registrations is covered by
    # the cascade test file; policy rows are unreferenced and drop with
    # their table.
    test "returns error for a non-existent entry", %{ctx: ctx} do
      assert {:error, :not_found} = Registry.delete(ctx, "nonexistent", "1.0.0", nil, "r")
    end

    test "deleting a reagent leaves the tincture of its name and version whole", %{ctx: ctx} do
      # The entry's key holds its kind, so r:local.weather:1.0.0 and
      # t:local.weather:1.0.0 are two entries — the delete must take exactly
      # the row it dispositioned, bytes and all.
      lay_weather!(ctx)

      assert {:ok, :deleted} = Registry.delete(ctx, "weather", "1.0.0", nil, "r")

      assert {:error, :not_found} = Registry.get(ctx, "weather", "1.0.0", nil, "r")
      assert {:ok, %{kind: "t"}} = Registry.get(ctx, "weather", "1.0.0", nil, "t")

      refute Arca.exists?(
               Sanctum.Context.actor(ctx),
               Compendium.EntryPath.wasm_path("local", "weather", "1.0.0")
             )

      assert Arca.exists?(
               Sanctum.Context.actor(ctx),
               Compendium.EntryPath.manifest_path("t", "local", "weather", "1.0.0")
             )
    end
  end

  describe "a published reagent's provides block" do
    @attach %{"in" => "header", "name" => "apikey", "template" => "{value}"}
    @provided %{
      "destination" => %{"hosts" => ["abc.supabase.co"]},
      "values" => %{"anon_key" => "eyJ-public"}
    }

    defp publish_db!(ctx) do
      {:ok, _} =
        publish(ctx, %{
          name: "db",
          version: "1.0.0",
          manifest:
            Jason.encode!(%{
              "name" => "db",
              "version" => "1.0.0",
              "needs" => %{
                "database" => %{
                  "type" => "api_key:supabase.co",
                  "reason" => "to reach the database",
                  "fields" => ["anon_key"],
                  "attach" => @attach,
                  "hosts" => ["*.supabase.co"]
                },
                "signing" => %{
                  "type" => "api_key:supabase.co",
                  "reason" => "to sign",
                  "fields" => ["secret"],
                  "hosts" => ["*.supabase.co"]
                }
              },
              "caps" => %{"egress" => %{"domains" => ["*.supabase.co"]}}
            })
        })
    end

    defp publish_app(ctx, name, provides) do
      publish(ctx, %{
        name: name,
        version: "1.0.0",
        manifest:
          Jason.encode!(%{
            "name" => name,
            "version" => "1.0.0",
            "dependencies" => %{"static" => [%{"ref" => "r:local.db"}]},
            "provides" => %{"r:local.db" => provides}
          })
      })
    end

    test "names a need the installed dependency declares with an attach rule, or is refused",
         %{ctx: ctx} do
      publish_db!(ctx)

      assert {:ok, entry} = publish_app(ctx, "app-ok", %{"database" => @provided})
      refute Map.has_key?(entry, :warnings)

      assert {:error, absent} = publish_app(ctx, "app-absent", %{"absent" => @provided})

      assert absent ==
               {:invalid_manifest, [{:invalid_provides, {:undeclared, "r:local.db", "absent"}}]}

      assert Sanctum.Refusals.render(absent) ==
               "The manifest is refused: provides gives r:local.db the need absent, which " <>
                 "r:local.db does not declare; remove it, or name a need r:local.db declares."

      assert {:error, signing} = publish_app(ctx, "app-signing", %{"signing" => @provided})

      assert signing ==
               {:invalid_manifest, [{:invalid_provides, {:no_attach, "r:local.db", "signing"}}]}

      assert Sanctum.Refusals.render(signing) ==
               "The manifest is refused: provides gives r:local.db the need signing, which " <>
                 "r:local.db only discloses and never attaches, so providing it does nothing; " <>
                 "remove it."

      assert {:error, :not_found} = Registry.get(ctx, "app-absent", "1.0.0", nil, "r")
    end

    test "a dependency that does not resolve at publish is not checked, and the publish says so",
         %{ctx: ctx} do
      assert {:ok, %{warnings: [warning]}} =
               publish_app(ctx, "app-early", %{"absent" => @provided})

      assert warning =~ "r:local.db"
      assert warning =~ "not checked"
    end

    test "a value that reads like a key is published with a warning, and refuses nothing",
         %{ctx: ctx} do
      publish_db!(ctx)

      key_like = Map.put(@provided, "values", %{"anon_key" => "eyJ", "private_key" => "-----"})

      assert {:ok, %{warnings: [warning]}} =
               publish_app(ctx, "app-keyed", %{"database" => key_like})

      assert warning =~ "private_key"
      refute warning =~ "-----"
    end
  end

  describe "publish_bytes/4 source field" do
    test "a publish of bytes lands a pulled row: source oci", %{ctx: ctx} do
      {:ok, entry} =
        publish(ctx, %{
          name: "pub-source",
          version: "1.0.0"
        })

      assert entry.source == "oci"
    end
  end

  describe "register_from_arca/3" do
    setup do
      # A reagent's unit with its manifest, component and WIT folder,
      # landed by its commit
      segments = ["entries", "local", "r", "test-tool", "0.1.0"]

      manifest = %{
        "version" => "0.1.0",
        "description" => "A test reagent",
        "license" => "MIT",
        "tags" => ["test"]
      }

      Arca.Test.UnitFixtures.lay_unit!(
        Sanctum.TestContext.local(),
        segments,
        [{"cyfr-manifest.json", Jason.encode!(manifest)}, {"reagent.wasm", @valid_wasm}] ++
          wit_layout()
      )

      {:ok, segments: segments}
    end

    test "registers a reagent from its stored tree, its functions described", %{
      ctx: ctx,
      segments: segments
    } do
      {:ok, entry} = Registry.register_from_arca(ctx, segments)

      assert entry.name == "test-tool"
      assert entry.version == "0.1.0"
      assert entry.kind == "r"
      assert entry.source == "filesystem"
      assert entry.description == "A test reagent"
      assert entry.license == "MIT"
      assert String.starts_with?(entry.digest, "sha256:")

      # The guest's one function, as its WIT folder describes it.
      {:ok, row} = Registry.get(ctx, "test-tool", "0.1.0", nil, "r")
      assert [%{"name" => "api#run", "json" => true}] = row.functions
      assert row.entry_ref == "r:local.test-tool:0.1.0"
      assert is_list(row.exports) and row.exports != []
      assert is_list(row.imports)
    end

    test "registered reagent is searchable", %{ctx: ctx, segments: segments} do
      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, result} = Registry.search(ctx, %{query: "test-tool"})
      assert result.total == 1
      assert hd(result.entries).name == "test-tool"
    end

    test "skips unchanged entry", %{ctx: ctx, segments: segments} do
      {:ok, _entry} = Registry.register_from_arca(ctx, segments)

      # Second registration should return :unchanged
      assert {:ok, :unchanged} = Registry.register_from_arca(ctx, segments)
    end

    test "re-registers when manifest changes", %{ctx: ctx, segments: segments} do
      {:ok, _entry} = Registry.register_from_arca(ctx, segments)

      # Update manifest without changing the component
      manifest =
        Arca.Test.UnitFixtures.unit_file!(ctx, segments, "cyfr-manifest.json") |> Jason.decode!()

      updated = Map.put(manifest, "description", "updated description")

      Arca.Test.UnitFixtures.unit_write!(
        ctx,
        segments,
        "cyfr-manifest.json",
        Jason.encode!(updated)
      )

      # Should re-register, not return :unchanged
      assert {:ok, %{name: _}} = Registry.register_from_arca(ctx, segments)
    end

    test "re-registers when force option is set", %{ctx: ctx, segments: segments} do
      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, entry} = Registry.register_from_arca(ctx, segments, force: true)
      assert entry.name == "test-tool"
    end

    test "infers name and version from the segment path", %{ctx: ctx} do
      segments = ["entries", "local", "r", "inferred", "2.0.0"]

      # Manifest without name/version — should be inferred from path
      manifest = %{"description" => "Inferred metadata"}

      Arca.Test.UnitFixtures.lay_unit!(
        Sanctum.TestContext.local(),
        segments,
        [{"cyfr-manifest.json", Jason.encode!(manifest)}, {"reagent.wasm", @valid_wasm}] ++
          wit_layout()
      )

      {:ok, entry} = Registry.register_from_arca(ctx, segments)

      assert entry.name == "inferred"
      assert entry.version == "2.0.0"
      assert entry.kind == "r"
    end

    test "refuses a manifest whose identity disagrees with its directory", %{ctx: ctx} do
      # The path is the identity; a manifest naming a different
      # name/version/publisher must be refused, not preferred.
      for {field, value} <- [
            {"name", "other-name"},
            {"version", "9.9.9"},
            {"publisher", "acme"}
          ] do
        segments = ["entries", "local", "r", "identity-#{field}", "0.1.0"]
        manifest = %{"description" => "lying manifest", field => value}

        Arca.Test.UnitFixtures.lay_unit!(
          Sanctum.TestContext.local(),
          segments,
          [{"cyfr-manifest.json", Jason.encode!(manifest)}, {"reagent.wasm", @valid_wasm}] ++
            wit_layout()
        )

        assert {:error, {:manifest_identity_mismatch, message}} =
                 Registry.register_from_arca(ctx, segments),
               "expected mismatched #{field} to be refused"

        assert message =~ field
      end
    end

    # The row's named check: r:local.weather and t:local.weather register
    # side by side, each its own row, path and id, and each read by its
    # own letter.
    test "a reagent and a tincture of one name register side by side", %{ctx: ctx} do
      {reagent, tincture} = lay_weather!(ctx)

      assert %{kind: "r", name: "weather", version: "1.0.0", publisher: "local"} = reagent
      assert %{kind: "t", name: "weather", version: "1.0.0", publisher: "local"} = tincture
      refute reagent.id == tincture.id
      refute reagent.digest == tincture.digest

      assert {:ok, %{kind: "r", entry_ref: "r:local.weather:1.0.0", functions: [_ | _]}} =
               Registry.get(ctx, "weather", "1.0.0", nil, "r")

      assert {:ok, %{kind: "t", entry_ref: "t:local.weather:1.0.0", functions: nil}} =
               Registry.get(ctx, "weather", "1.0.0", nil, "t")

      assert {:ok, %{kind: "r"}} = Registry.get_latest(ctx, "weather", nil, "r")
      assert {:ok, %{kind: "t"}} = Registry.get_latest(ctx, "weather", nil, "t")

      # Registering one again leaves the other standing: each unit's
      # derivation replaces only its own key.
      assert {:ok, :unchanged} =
               Registry.register_from_arca(
                 ctx,
                 Compendium.EntryPath.version_dir("r", "local", "weather", "1.0.0")
               )

      {:ok, rows} =
        Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx),
          name: "weather",
          limit: :none
        )

      assert rows |> Enum.map(& &1.kind) |> Enum.sort() == ["r", "t"]
    end

    # The row's named check: a manifest whose blocks declare another kind
    # than its directory's letter is refused, either way round, and
    # nothing registers.
    test "a manifest whose blocks disagree with its directory's letter is refused", %{ctx: ctx} do
      # A page's manifest under r/: its tincture block declares a tincture.
      as_reagent = Compendium.EntryPath.version_dir("r", "local", "posing-page", "1.0.0")

      Arca.Test.UnitFixtures.lay_unit!(
        ctx,
        as_reagent,
        [
          {"cyfr-manifest.json", Jason.encode!(%{"tincture" => %{"entry" => "index.html"}})},
          {"reagent.wasm", @valid_wasm},
          {"index.html", "<html></html>"}
        ] ++ wit_layout()
      )

      assert {:error, {:manifest_identity_mismatch, message}} =
               Registry.register_from_arca(ctx, as_reagent)

      assert message =~ "declares a tincture"
      assert message =~ "r:"

      # A reagent's manifest under t/: no tincture block declares a reagent.
      as_tincture = Compendium.EntryPath.version_dir("t", "local", "posing-tool", "1.0.0")

      Arca.Test.UnitFixtures.lay_unit!(ctx, as_tincture, [
        {"cyfr-manifest.json", Jason.encode!(%{"description" => "a reagent's manifest"})},
        {"index.html", "<html></html>"}
      ])

      assert {:error, {:manifest_identity_mismatch, message}} =
               Registry.register_from_arca(ctx, as_tincture)

      assert message =~ "declares a reagent"
      assert message =~ "t:"

      # An agent's manifest declares neither entry kind.
      as_agent = Compendium.EntryPath.version_dir("r", "local", "posing-agent", "1.0.0")

      Arca.Test.UnitFixtures.lay_unit!(
        ctx,
        as_agent,
        [
          {"cyfr-manifest.json", Jason.encode!(%{"agent" => %{"brain" => "r:local.openai"}})},
          {"reagent.wasm", @valid_wasm}
        ] ++ wit_layout()
      )

      assert {:error, {:manifest_identity_mismatch, _}} =
               Registry.register_from_arca(ctx, as_agent)

      for {kind, name} <- [{"r", "posing-page"}, {"t", "posing-tool"}, {"r", "posing-agent"}] do
        assert {:error, :not_found} = Registry.get(ctx, name, "1.0.0", nil, kind)
      end
    end

    test "a reagent without a WIT folder that describes it is refused", %{ctx: ctx} do
      # No folder at all: read as a folder with no world, which describes
      # no component.
      bare = Compendium.EntryPath.version_dir("r", "local", "undescribed", "1.0.0")

      Arca.Test.UnitFixtures.lay_unit!(ctx, bare, [
        {"cyfr-manifest.json", Jason.encode!(%{})},
        {"reagent.wasm", @valid_wasm}
      ])

      assert {:error, {:wit_mismatch, "exports: " <> _}} = Registry.register_from_arca(ctx, bare)

      # A folder whose world exports something else.
      other = Compendium.EntryPath.version_dir("r", "local", "misdescribed", "1.0.0")

      Arca.Test.UnitFixtures.lay_unit!(ctx, other, [
        {"cyfr-manifest.json", Jason.encode!(%{})},
        {"reagent.wasm", @valid_wasm},
        {"wit/world.wit",
         """
         package local:other@0.1.0;

         interface elsewhere {
           ping: func() -> u32;
         }

         world other {
           export elsewhere;
         }
         """}
      ])

      assert {:error, {:wit_mismatch, _path}} = Registry.register_from_arca(ctx, other)

      for name <- ~w(undescribed misdescribed) do
        assert {:error, :not_found} = Registry.get(ctx, name, "1.0.0", nil, "r")
      end
    end

    test "inspect_entry answers one key kind, signature status included", %{
      ctx: ctx,
      segments: segments
    } do
      {:ok, _} = Registry.register_from_arca(ctx, segments)

      {:ok, entry} =
        Compendium.Entry.inspect_entry(ctx, "r:local.test-tool:0.1.0")

      # The registry row arrives atom-keyed and the enrichment adds string
      # keys; the mixed map made readers grow `[:k] || ["k"]` — and the one
      # plain string read (the executor's signature_verified telemetry)
      # answered nil forever.
      assert Enum.all?(Map.keys(entry), &is_binary/1)
      assert is_boolean(entry["signature_verified"])
      assert entry["entry_ref"] == "r:local.test-tool:0.1.0"
      assert entry["digest"]
    end

    test "rejects non-local publisher namespaces", %{ctx: ctx} do
      segments = ["entries", "stripe", "r", "payment", "1.0.0"]
      manifest = %{"version" => "1.0.0"}

      Arca.Test.UnitFixtures.lay_unit!(
        Sanctum.TestContext.local(),
        segments,
        [{"cyfr-manifest.json", Jason.encode!(manifest)}, {"reagent.wasm", @valid_wasm}] ++
          wit_layout()
      )

      assert {:error, {:namespace_rejected, msg}} =
               Registry.register_from_arca(ctx, segments)

      assert msg =~ "stripe"
    end

    test "returns error for missing manifest", %{ctx: ctx} do
      segments = ["entries", "local", "r", "no-manifest", "0.1.0"]

      # A unit lands by its commit, which needs its manifest: a component
      # alone is no unit, and bytes laid beneath the overlay are nothing a
      # reader sees.
      assert {:error, :missing_sentinel} =
               Arca.Overlay.commit_unit(
                 Sanctum.Context.actor(ctx),
                 segments,
                 {:files, [{["reagent.wasm"], @valid_wasm}]},
                 cap: :exempt
               )

      entry_dir = Arca.Adapters.Local.build_path(Sanctum.Context.actor(ctx), segments)
      File.mkdir_p!(entry_dir)
      File.write!(Path.join(entry_dir, "reagent.wasm"), @valid_wasm)

      assert {:error, _} = Registry.register_from_arca(ctx, segments)
      assert {:error, :not_found} = Registry.get(ctx, "no-manifest", "0.1.0", nil, "r")
    end

    test "returns error for malformed manifest JSON", %{ctx: ctx} do
      segments = ["entries", "local", "r", "bad-json", "0.1.0"]

      Arca.Test.UnitFixtures.lay_unit!(Sanctum.TestContext.local(), segments, [
        {"cyfr-manifest.json", "{not json"},
        {"reagent.wasm", @valid_wasm}
      ])

      assert {:error, {:invalid_manifest, _}} = Registry.register_from_arca(ctx, segments)
    end

    test "returns error for missing component", %{ctx: ctx} do
      segments = ["entries", "local", "r", "no-wasm", "0.1.0"]
      manifest = %{"version" => "0.1.0"}

      Arca.Test.UnitFixtures.lay_unit!(Sanctum.TestContext.local(), segments, [
        {"cyfr-manifest.json", Jason.encode!(manifest)}
      ])

      assert {:error, {:missing_wasm, _}} = Registry.register_from_arca(ctx, segments)
    end
  end

  describe "publisher-aware get/5" do
    test "filters by publisher when provided", %{ctx: ctx} do
      {:ok, _} =
        publish(ctx, %{
          name: "pub-test",
          version: "1.0.0",
          publisher: "local"
        })

      {:ok, _} =
        publish(ctx, %{
          name: "pub-test",
          version: "1.0.0",
          publisher: "acme"
        })

      # Without a publisher, the local namespace's
      {:ok, entry} = Registry.get(ctx, "pub-test", "1.0.0", nil, "r")
      assert entry.publisher == "local"

      # With publisher "local", should return the local one
      {:ok, local_comp} = Registry.get(ctx, "pub-test", "1.0.0", "local", "r")
      assert local_comp.publisher == "local"

      # With publisher "acme", should return the acme one
      {:ok, acme_comp} = Registry.get(ctx, "pub-test", "1.0.0", "acme", "r")
      assert acme_comp.publisher == "acme"

      # With non-existent publisher, should return not_found
      assert {:error, :not_found} = Registry.get(ctx, "pub-test", "1.0.0", "nonexistent", "r")
    end

    test "two entries with the same name/version but different publishers don't collide", %{
      ctx: ctx
    } do
      {:ok, local} =
        publish(ctx, %{
          name: "collision-test",
          version: "1.0.0",
          publisher: "local",
          description: "Local version"
        })

      {:ok, acme} =
        publish(ctx, %{
          name: "collision-test",
          version: "1.0.0",
          publisher: "acme",
          description: "Acme version"
        })

      assert local.publisher == "local"
      assert acme.publisher == "acme"

      # Both should be retrievable by publisher filter
      {:ok, got_local} = Registry.get(ctx, "collision-test", "1.0.0", "local", "r")
      {:ok, got_acme} = Registry.get(ctx, "collision-test", "1.0.0", "acme", "r")

      assert got_local.description == "Local version"
      assert got_acme.description == "Acme version"
    end

    test "the 'cyfr' namespace is reserved for platform-scoped callers", %{ctx: ctx} do
      # Publishing in the cyfr namespace requires platform scope.
      assert {:error, {:namespace_reserved, _}} =
               publish(ctx, %{
                 name: "reserved-test",
                 version: "1.0.0",
                 publisher: "cyfr"
               })

      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: ctx.user_id,
          namespace: ctx.namespace,
          athanor_id: ctx.athanor_id,
          permissions: [:*]
        )

      assert {:ok, entry} =
               publish(platform_ctx, %{
                 name: "reserved-test",
                 version: "1.0.0",
                 publisher: "cyfr"
               })

      assert entry.publisher == "cyfr"
    end
  end

  describe "athanor-scoped storage" do
    test "the athanor is part of the storage path for get_blob", %{ctx: ctx} do
      # Publish under athanor A
      ctx_a = %{ctx | athanor_id: "ath_a"}

      {:ok, entry} =
        publish(ctx_a, %{
          name: "athanor-scoped",
          version: "1.0.0"
        })

      # Retrieve with the same athanor — works
      {:ok, blob} = Registry.get_blob(ctx_a, entry.digest)
      assert blob == @valid_wasm

      # Retrieve with a different athanor — the blob is not found (different path)
      ctx_b = %{ctx | athanor_id: "ath_b"}
      assert {:error, :blob_not_found} = Registry.get_blob(ctx_b, entry.digest)
    end

    test "the test context stores under its own athanor", %{ctx: ctx} do
      assert ctx.athanor_id == Sanctum.TestContext.athanor_id()

      {:ok, entry} =
        publish(ctx, %{
          name: "core-mode",
          version: "1.0.0"
        })

      # Verify stored at the canonical (athanor-scoped) path
      storage_path = ["entries", "local", "r", "core-mode", "1.0.0", "reagent.wasm"]

      {:ok, content} = Arca.get(Sanctum.Context.actor(ctx), storage_path)
      assert content == @valid_wasm

      # get_blob should also work
      {:ok, blob} = Registry.get_blob(ctx, entry.digest)
      assert blob == @valid_wasm
    end

    test "another athanor stores under its own id (no extra prefix)", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_myorg"}

      {:ok, entry} = publish(ctx_other, %{name: "ext-path-test", version: "1.0.0"})

      # Verify stored at athanors/{athanor_id}/entries/{publisher}/{kind}/...
      storage_path = ["entries", "local", "r", "ext-path-test", "1.0.0", "reagent.wasm"]

      {:ok, content} = Arca.get(Sanctum.Context.actor(ctx_other), storage_path)
      assert content == @valid_wasm

      {:ok, blob} = Registry.get_blob(ctx_other, entry.digest)
      assert blob == @valid_wasm
    end

    test "cleanup removes the athanor's directories", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_cleanup"}

      {:ok, _} =
        publish(ctx_other, %{
          name: "other-cleanup-test",
          version: "1.0.0"
        })

      # Verify stored
      storage_path = ["entries", "local", "r", "other-cleanup-test", "1.0.0", "reagent.wasm"]

      assert {:ok, _} = Arca.get(Sanctum.Context.actor(ctx_other), storage_path)

      # Delete the entry
      assert {:ok, _} = Registry.delete(ctx_other, "other-cleanup-test", "1.0.0", nil, "r")

      # Verify the version directory is cleaned up, and the name, kind and
      # publisher directories it emptied with it
      assert {:error, _} = Arca.get(Sanctum.Context.actor(ctx_other), storage_path)

      assert {:ok, []} =
               Arca.list_recursive(Sanctum.Context.actor(ctx_other), ["entries", "local"])
    end

    test "register_from_arca infers segment metadata under the athanor", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_reg"}

      # A reagent's unit under the other athanor
      segments = ["entries", "local", "r", "other-reg-test", "0.1.0"]
      manifest = %{"version" => "0.1.0", "description" => "Registered"}

      Arca.Test.UnitFixtures.lay_unit!(
        ctx_other,
        segments,
        [{"cyfr-manifest.json", Jason.encode!(manifest)}, {"reagent.wasm", @valid_wasm}] ++
          wit_layout()
      )

      {:ok, entry} = Registry.register_from_arca(ctx_other, segments)

      assert entry.name == "other-reg-test"
      assert entry.version == "0.1.0"
      assert entry.kind == "r"
      assert entry.source == "filesystem"
    end
  end

  describe "concurrency" do
    test "sequential publish operations succeed", %{ctx: ctx} do
      for i <- 1..3 do
        {:ok, _} =
          publish(ctx, %{
            name: "seq-tool-#{i}",
            version: "1.0.0"
          })
      end

      {:ok, search_result} = Registry.search(ctx, %{query: "seq-tool"})
      assert search_result.total == 3
    end
  end

  describe "publish_tincture_archive/4 — decompression bomb defense" do
    test "rejects an archive that decompresses beyond the configured limit", %{ctx: ctx} do
      configured = Application.fetch_env(:cyfr, :tincture_max_decompressed_bytes)

      on_exit(fn ->
        case configured do
          {:ok, limit} -> Application.put_env(:cyfr, :tincture_max_decompressed_bytes, limit)
          :error -> Application.delete_env(:cyfr, :tincture_max_decompressed_bytes)
        end
      end)

      Application.put_env(:cyfr, :tincture_max_decompressed_bytes, 1024)

      # A small gzip that expands to 50 KB — well past the 1 KB cap. It is
      # rejected at decompression, before any tar extraction or filesystem write.
      archive = :zlib.gzip(String.duplicate("A", 50_000))

      # Non-local publisher: this ingress refuses `local` outright, and the
      # point here is the decompression bound, not the namespace gate.
      assert {:error, msg} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "bomb-test",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest:
                   Jason.encode!(%{
                     "name" => "bomb-test",
                     "version" => "1.0.0",
                     "tincture" => %{"entry" => "index.html"}
                   })
               })

      assert msg =~ "decompresses beyond"
    end
  end

  describe "publish_tincture_archive/4 — athanor storage cap" do
    test "refuses when the extracted tree would pass the athanor cap", %{ctx: ctx} do
      Cyfr.Test.Settings.put("athanor_storage_bytes", 1)
      Arca.Usage.invalidate(Sanctum.Context.actor(ctx))

      manifest =
        Jason.encode!(%{
          "name" => "capped",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"}
        })

      archive =
        tincture_archive([{"cyfr-manifest.json", manifest}, {"index.html", "<html></html>"}])

      # The OCI-pull publish is capped like every other write: the check
      # sees the measured decompressed size and runs before any Arca write.
      assert {:error, {:limit_reached, :athanor_storage_bytes, 1}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "capped",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: manifest
               })

      assert {:error, :not_found} = Registry.get(ctx, "capped", "1.0.0", "acme", "t")

      version_dir = Compendium.EntryPath.version_dir("t", "acme", "capped", "1.0.0")

      case Arca.list(Sanctum.Context.actor(ctx), version_dir) do
        {:ok, entries} -> assert entries == []
        {:error, _} -> :ok
      end
    end
  end

  describe "the row lands only after the unit is whole" do
    test "every published unit carries its sentinel — completeness and rows agree", %{ctx: ctx} do
      assert {:ok, _} =
               publish(ctx, %{
                 name: "sentineled",
                 version: "1.0.0"
               })

      unit = ["entries", "local", "r", "sentineled", "1.0.0"]

      assert Arca.exists?(
               Sanctum.Context.actor(ctx),
               unit ++ [Compendium.EntryPath.manifest_name()]
             )

      assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), unit) == {:ok, :own}
    end

    test "a refused row rolls the committed unit back — no orphan for the scanner", %{ctx: ctx} do
      manifest =
        Jason.encode!(%{
          "name" => "rolled-back",
          "version" => "1.0.0",
          "publisher" => "local",
          "dependencies" => %{"static" => [%{"ref" => "not a valid ref !!"}]}
        })

      assert {:error, _} =
               publish(ctx, %{
                 name: "rolled-back",
                 version: "1.0.0",
                 manifest: manifest
               })

      assert {:error, :not_found} = Registry.get(ctx, "rolled-back", "1.0.0", nil, "r")

      assert {:ok, []} =
               Arca.list_recursive(Sanctum.Context.actor(ctx), [
                 "entries",
                 "local",
                 "r",
                 "rolled-back"
               ])
    end

    test "a tincture publish with a bad dependency ref leaves neither unit nor row", %{ctx: ctx} do
      manifest =
        Jason.encode!(%{
          "name" => "dep-broken",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"},
          "publisher" => "acme",
          "dependencies" => %{"static" => [%{"ref" => "not a valid ref !!"}]}
        })

      archive =
        tincture_archive([
          {"cyfr-manifest.json", manifest},
          {"index.html", "<html></html>"}
        ])

      assert {:error, {:invalid_manifest, [{:invalid_dependencies, _}]}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "dep-broken",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: manifest
               })

      # Validation failure leaves neither a registry row nor a committed unit.
      assert {:error, :not_found} = Registry.get(ctx, "dep-broken", "1.0.0", "acme", "t")

      assert {:ok, []} =
               Arca.list_recursive(Sanctum.Context.actor(ctx), [
                 "entries",
                 "acme",
                 "t",
                 "dep-broken"
               ])
    end
  end

  describe "remote-origin publishes — local namespace refusal" do
    test "publish_bytes refuses remote content into the local namespace", %{ctx: ctx} do
      assert {:error, {:namespace_rejected, msg}} =
               Registry.publish_bytes(
                 ctx,
                 @valid_wasm,
                 %{name: "sneaky", version: "1.0.0", publisher: "local"},
                 allow_overwrite: true,
                 origin: :remote
               )

      assert msg =~ "local"
      assert {:error, :not_found} = Registry.get(ctx, "sneaky", "1.0.0", nil, "r")
    end

    test "an absent publisher normalizes to local and is refused for remote content", %{ctx: ctx} do
      assert {:error, {:namespace_rejected, _}} =
               Registry.publish_bytes(
                 ctx,
                 @valid_wasm,
                 %{name: "sneaky-default", version: "1.0.0"},
                 origin: :remote
               )
    end

    test "a non-local publisher passes the origin gate", %{ctx: ctx} do
      assert {:ok, entry} =
               publish(ctx, %{name: "remote-fine", version: "1.0.0", publisher: "acme"},
                 origin: :remote
               )

      assert entry.publisher == "acme"
    end

    test "local publishes without a remote origin keep working", %{ctx: ctx} do
      assert {:ok, entry} =
               publish(ctx, %{
                 name: "local-still-ok",
                 version: "1.0.0"
               })

      assert entry.publisher == "local"
    end

    test "publish_tincture_archive refuses the local namespace unconditionally", %{ctx: ctx} do
      # The refusal fires before the archive is even decompressed, so any
      # bytes will do.
      archive = :zlib.gzip("irrelevant")

      assert {:error, {:namespace_rejected, _}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "sneaky-tincture",
                 version: "1.0.0",
                 publisher: "local"
               })

      # An absent publisher normalizes to local — refused all the same.
      assert {:error, {:namespace_rejected, _}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "sneaky-tincture",
                 version: "1.0.0"
               })
    end
  end

  describe "publish_tincture_archive/4 — the unit installed is the unit validated" do
    test "the stored unit re-validates to its row: the supplied manifest and the layers included",
         %{ctx: ctx} do
      archived =
        Jason.encode!(%{
          "name" => "layered",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"},
          "publisher" => "local"
        })

      # A pull's config blob is the stored manifest re-stamped with the
      # registry's publisher, never byte-equal to the archived one.
      supplied =
        Jason.encode!(%{
          "name" => "layered",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"},
          "publisher" => "acme",
          "description" => "as the registry holds it"
        })

      archive =
        tincture_archive([{"cyfr-manifest.json", archived}, {"index.html", "<html></html>"}])

      assert {:ok, entry} =
               Registry.publish_tincture_archive(
                 ctx,
                 archive,
                 %{
                   name: "layered",
                   version: "1.0.0",
                   publisher: "acme",
                   manifest: supplied
                 },
                 unit_files: [{["src", "app.ts"], "export {};\n"}, {["README.md"], "# layered\n"}]
               )

      version_dir = Compendium.EntryPath.version_dir("t", "acme", "layered", "1.0.0")
      {:ok, pairs} = Arca.read_subtree(Sanctum.Context.actor(ctx), version_dir)
      stored = Map.new(pairs, fn {segments, bytes} -> {Enum.join(segments, "/"), bytes} end)

      assert stored["cyfr-manifest.json"] == supplied
      assert entry.manifest == supplied

      assert Map.keys(stored) |> Enum.sort() ==
               ~w(README.md cyfr-manifest.json index.html src/app.ts)

      assert {:ok, %{digest: digest}} = Compendium.TinctureValidator.validate_from_pairs(pairs)
      assert digest == entry.digest
    end

    test "the manifest is the publish's, not the archive's: a publish without one is refused",
         %{ctx: ctx} do
      manifest =
        Jason.encode!(%{
          "name" => "unstated",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"}
        })

      archive =
        tincture_archive([{"cyfr-manifest.json", manifest}, {"index.html", "<html></html>"}])

      assert {:error, {:missing_required, :manifest}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "unstated",
                 version: "1.0.0",
                 publisher: "acme"
               })

      assert {:error, :not_found} = Registry.get(ctx, "unstated", "1.0.0", "acme", "t")
    end

    # A layer's file names come from the registry: a pull's src/ entries are
    # read from its tarball in memory, with no path check of their own.
    test "a layer path that climbs out of the scratch tree is refused and writes nothing",
         %{ctx: ctx} do
      manifest =
        Jason.encode!(%{
          "name" => "climber",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"}
        })

      archive =
        tincture_archive([{"cyfr-manifest.json", manifest}, {"index.html", "<html></html>"}])

      # The scratch tree is a directory of the temp dir, so two `..` above
      # its src/ name a file of the temp dir itself.
      escape = "climbed-#{System.unique_integer([:positive])}"
      escaped = Path.join(System.tmp_dir!(), escape)
      on_exit(fn -> File.rm(escaped) end)

      result =
        Registry.publish_tincture_archive(
          ctx,
          archive,
          %{
            name: "climber",
            version: "1.0.0",
            publisher: "acme",
            manifest: manifest
          },
          unit_files: [{["src", "..", "..", escape], "written outside the scratch tree"}]
        )

      refute File.exists?(escaped), "the layer's file was written outside the scratch tree"
      assert {:error, {:invalid_path, _}} = result
      assert {:error, :not_found} = Registry.get(ctx, "climber", "1.0.0", "acme", "t")
    end

    test "a layer path through a link the archive placed is refused before the write",
         %{ctx: ctx} do
      manifest =
        Jason.encode!(%{
          "name" => "linked",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"}
        })

      # The archive's src is a link to its assets/ directory, inside the
      # tree, as erl_tar extracts one.
      source = Path.join(System.tmp_dir!(), "linked_source_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(source) end)
      File.mkdir_p!(Path.join(source, "assets"))
      File.write!(Path.join(source, "assets/a.js"), "a")
      File.ln_s!("assets", Path.join(source, "src"))

      archive =
        tincture_archive([
          {"cyfr-manifest.json", manifest},
          {"index.html", "<html></html>"},
          {"assets/a.js", String.to_charlist(Path.join(source, "assets/a.js"))},
          {"src", String.to_charlist(Path.join(source, "src"))}
        ])

      # Refused by the lay, naming the link: the validator's own refusal of a
      # link would come only after the file was written through it.
      assert {:error, {:tincture_symlink_rejected, "src"}} =
               Registry.publish_tincture_archive(
                 ctx,
                 archive,
                 %{
                   name: "linked",
                   version: "1.0.0",
                   publisher: "acme",
                   manifest: manifest
                 },
                 unit_files: [{["src", "x.js"], "through the link"}]
               )

      assert {:error, :not_found} = Registry.get(ctx, "linked", "1.0.0", "acme", "t")
    end
  end

  describe "a publish's manifest declares the kind it registers as" do
    test "publish_bytes refuses a manifest that declares a tincture, and stores nothing", %{
      ctx: ctx
    } do
      manifest =
        Jason.encode!(%{
          "name" => "posing",
          "version" => "1.0.0",
          "publisher" => "acme",
          "tincture" => %{"entry" => "index.html"}
        })

      assert {:error, {:manifest_identity_mismatch, message}} =
               publish(ctx, %{
                 name: "posing",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: manifest
               })

      assert message =~ "declares a tincture"
      assert message =~ "r:"
      assert {:error, :not_found} = Registry.get(ctx, "posing", "1.0.0", "acme", "r")
      assert {:error, :not_found} = Registry.get(ctx, "posing", "1.0.0", "acme", "t")

      for kind <- ~w(r t) do
        case Arca.list(
               Sanctum.Context.actor(ctx),
               Compendium.EntryPath.version_dir(kind, "acme", "posing", "1.0.0")
             ) do
          {:ok, entries} -> assert entries == []
          {:error, _not_found} -> :ok
        end
      end
    end

    test "publish_bytes refuses a manifest with a type key: the key is not the manifest's", %{
      ctx: ctx
    } do
      assert {:error, {:invalid_manifest, [{:unknown_manifest_keys, message}]}} =
               publish(ctx, %{
                 name: "typed",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: Jason.encode!(%{"name" => "typed", "type" => "reagent"})
               })

      assert message =~ "type"
    end

    test "publish_bytes takes a manifest whose blocks declare a reagent", %{ctx: ctx} do
      assert {:ok, entry} =
               publish(ctx, %{
                 name: "plain",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: Jason.encode!(%{"name" => "plain"})
               })

      assert entry.kind == "r"
    end

    test "publish_tincture_archive refuses a supplied manifest that declares a reagent", %{
      ctx: ctx
    } do
      archived =
        Jason.encode!(%{
          "name" => "turncoat",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"}
        })

      supplied = Jason.encode!(%{"name" => "turncoat", "version" => "1.0.0"})

      archive =
        tincture_archive([{"cyfr-manifest.json", archived}, {"index.html", "<html></html>"}])

      assert {:error, {:manifest_identity_mismatch, message}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "turncoat",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: supplied
               })

      assert message =~ "declares a reagent"
      assert message =~ "t:"
      assert {:error, :not_found} = Registry.get(ctx, "turncoat", "1.0.0", "acme", "t")
    end
  end

  describe "publish_tincture_archive/4 — partial storage failure" do
    test "a failed file write aborts registration and cleans up partial files", %{ctx: ctx} do
      original = Application.get_env(:arca, :storage_adapter)
      Application.put_env(:arca, :storage_adapter, Compendium.RegistryTest.FailingPutAdapter)

      on_exit(fn ->
        if original,
          do: Application.put_env(:arca, :storage_adapter, original),
          else: Application.delete_env(:arca, :storage_adapter)
      end)

      manifest =
        Jason.encode!(%{
          "name" => "partial",
          "version" => "1.0.0",
          "tincture" => %{"entry" => "index.html"}
        })

      archive =
        tincture_archive([
          {"cyfr-manifest.json", manifest},
          {"index.html", "<html></html>"},
          {"boom.js", "this write fails"}
        ])

      assert {:error, {:tincture_store_failed, :injected_write_failure}} =
               Registry.publish_tincture_archive(ctx, archive, %{
                 name: "partial",
                 version: "1.0.0",
                 publisher: "acme",
                 manifest: manifest
               })

      # Nothing registered — an entry whose stored files do not match its
      # digest must never appear healthy.
      assert {:error, :not_found} = Registry.get(ctx, "partial", "1.0.0", "acme", "t")

      # And any files that landed before the failure were cleaned up.
      version_dir =
        Compendium.EntryPath.version_dir("t", "acme", "partial", "1.0.0")

      case Arca.list(Sanctum.Context.actor(ctx), version_dir) do
        {:ok, entries} -> assert entries == []
        {:error, _not_found} -> :ok
      end
    end
  end

  # Gzipped tar archive from {path, content} entries (OTP 28-compatible:
  # :erl_tar's :memory create is unreliable, so round-trip a tmp file).
  defp tincture_archive(files) do
    tmp = Path.join(System.tmp_dir!(), "cyfr_tincture_fixture_#{:rand.uniform(1_000_000)}.tar")
    entries = Enum.map(files, fn {path, content} -> {String.to_charlist(path), content} end)
    :ok = :erl_tar.create(String.to_charlist(tmp), entries)
    {:ok, tar} = File.read(tmp)
    File.rm!(tmp)
    :zlib.gzip(tar)
  end
end
