# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.EntryStorageTest do
  use ExUnit.Case, async: false

  alias Arca.EntryStorage

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    actor = Sanctum.Context.actor(Sanctum.TestContext.local())

    {:ok, actor: actor}
  end

  defp entry_attrs(name, version, overrides \\ %{}) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        name: name,
        version: version,
        kind: "r",
        description: "Test entry #{name}",
        tags: "[]",
        category: "test",
        license: "MIT",
        digest:
          "sha256:#{:crypto.hash(:sha256, "#{name}:#{version}") |> Base.encode16(case: :lower)}",
        release_digest:
          "sha256:#{:crypto.hash(:sha256, "release #{name}:#{version}") |> Base.encode16(case: :lower)}",
        size: 1024,
        exports: "[]",
        manifest: "{}",
        publisher: "local",
        publisher_id: nil,
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        signer_identity: nil,
        signer_issuer: nil,
        inserted_at: now,
        updated_at: now
      },
      overrides
    )
  end

  describe "put_entry/2 and get_entry/3" do
    test "refuses a source outside the closed roster — forged rows cannot land", %{actor: actor} do
      attrs = entry_attrs("forged", "1.0.0", %{source: "local"})

      assert_raise ArgumentError, ~r/unknown entry source/, fn ->
        EntryStorage.put_entry(actor, attrs)
      end

      assert_raise ArgumentError, ~r/unknown entry source/, fn ->
        EntryStorage.insert_entry(actor, attrs)
      end
    end

    test "stores and retrieves an entry", %{actor: actor} do
      attrs = entry_attrs("my-entry", "1.0.0")
      assert {:ok, _} = EntryStorage.put_entry(actor, attrs)

      assert {:ok, entry} =
               EntryStorage.get_entry(actor, "my-entry", "1.0.0", nil, "r")

      assert entry.name == "my-entry"
      assert entry.version == "1.0.0"
      assert entry.kind == "r"
    end

    test "a reagent and a tincture of one publisher, name and version are two entries", %{
      actor: actor
    } do
      functions = ~s({"api#forecast":{"params":[],"result":null}})
      imports = ~s(["cyfr:host/http@1.0.0"])

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("twin", "1.0.0", %{functions: functions, imports: imports})
        )

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("twin", "1.0.0", %{id: Ecto.UUID.generate(), kind: "t"})
        )

      # A second write of the reagent replaces the reagent alone.
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("twin", "1.0.0", %{
            id: Ecto.UUID.generate(),
            description: "again",
            functions: functions,
            imports: imports
          })
        )

      assert {:ok, %{kind: "r", description: "again", functions: ^functions, imports: ^imports}} =
               EntryStorage.get_entry(actor, "twin", "1.0.0", "local", "r")

      assert {:ok, %{kind: "t", functions: nil, imports: nil}} =
               EntryStorage.get_entry(actor, "twin", "1.0.0", "local", "t")
    end

    test "returns not_found for missing entry", %{actor: actor} do
      assert {:error, :not_found} =
               EntryStorage.get_entry(actor, "missing", "1.0.0", nil, "r")
    end

    test "upserts on conflict", %{actor: actor} do
      attrs = entry_attrs("upsert-entry", "1.0.0", %{description: "original"})
      assert {:ok, _} = EntryStorage.put_entry(actor, attrs)

      updated = %{attrs | description: "updated", id: attrs.id}
      assert {:ok, _} = EntryStorage.put_entry(actor, updated)

      assert {:ok, entry} =
               EntryStorage.get_entry(actor, "upsert-entry", "1.0.0", nil, "r")

      assert entry.description == "updated"
    end

    # Entry-identity validation moved to Compendium.Registry (the Compendium
    # domain); EntryStorage persists already-validated attributes. Validation
    # coverage now lives in Compendium.EntryValidationTest.
  end

  describe "get_entry/5 with publisher and kind filters" do
    test "filters by publisher", %{actor: actor} do
      attrs = entry_attrs("pub-entry", "1.0.0", %{publisher: "acme"})
      {:ok, _} = EntryStorage.put_entry(actor, attrs)

      assert {:ok, _} =
               EntryStorage.get_entry(
                 actor,
                 "pub-entry",
                 "1.0.0",
                 "acme",
                 "r"
               )

      assert {:error, :not_found} =
               EntryStorage.get_entry(
                 actor,
                 "pub-entry",
                 "1.0.0",
                 "other",
                 "r"
               )
    end

    test "filters by kind", %{actor: actor} do
      attrs = entry_attrs("typed-entry", "1.0.0", %{kind: "t"})
      {:ok, _} = EntryStorage.put_entry(actor, attrs)

      assert {:ok, _} =
               EntryStorage.get_entry(
                 actor,
                 "typed-entry",
                 "1.0.0",
                 nil,
                 "t"
               )

      assert {:error, :not_found} =
               EntryStorage.get_entry(
                 actor,
                 "typed-entry",
                 "1.0.0",
                 nil,
                 "r"
               )
    end
  end

  describe "get_by_digest/2" do
    test "retrieves an entry by digest", %{actor: actor} do
      digest = "sha256:abc123unique"
      attrs = entry_attrs("digest-entry", "1.0.0", %{digest: digest})
      {:ok, _} = EntryStorage.put_entry(actor, attrs)

      assert {:ok, entry} = EntryStorage.get_by_digest(actor, digest)
      assert entry.name == "digest-entry"
    end

    test "returns not_found for unknown digest", %{actor: actor} do
      assert {:error, :not_found} =
               EntryStorage.get_by_digest(actor, "sha256:nonexistent")
    end
  end

  describe "delete_entry/5" do
    test "deletes an entry", %{actor: actor} do
      attrs = entry_attrs("del-entry", "1.0.0")
      {:ok, _} = EntryStorage.put_entry(actor, attrs)

      assert {:ok, _} =
               EntryStorage.delete_entry(actor, "del-entry", "1.0.0", nil, "r")

      assert {:error, :not_found} =
               EntryStorage.get_entry(actor, "del-entry", "1.0.0", nil, "r")
    end

    test "delete of missing entry returns ok", %{actor: actor} do
      assert {:ok, _} =
               EntryStorage.delete_entry(
                 actor,
                 "nonexistent",
                 "1.0.0",
                 nil,
                 "r"
               )
    end
  end

  describe "list_entries/2" do
    test "lists all entries", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("list-a", "1.0.0")
        )

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("list-b", "2.0.0")
        )

      assert {:ok, entries} = EntryStorage.list_entries(actor)
      names = Enum.map(entries, & &1.name)
      assert "list-a" in names
      assert "list-b" in names
    end

    test "filters by name", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("filter-name", "1.0.0")
        )

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("other", "1.0.0")
        )

      assert {:ok, entries} =
               EntryStorage.list_entries(actor, name: "filter-name")

      assert length(entries) == 1
      assert hd(entries).name == "filter-name"
    end

    test "filters by kind", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("rea", "1.0.0", %{kind: "r"})
        )

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("tin", "1.0.0", %{kind: "t"})
        )

      assert {:ok, entries} =
               EntryStorage.list_entries(actor,
                 kind: "t"
               )

      assert Enum.all?(entries, &(&1.kind == "t"))
    end

    test "text search in name/description", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("search-target", "1.0.0", %{description: "findme widget"})
        )

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("other-entry", "1.0.0", %{description: "nothing here"})
        )

      assert {:ok, entries} =
               EntryStorage.list_entries(actor, query: "findme")

      assert length(entries) == 1
      assert hd(entries).name == "search-target"
    end

    test "returns empty list when no entries match", %{actor: actor} do
      assert {:ok, []} =
               EntryStorage.list_entries(actor, name: "nonexistent")
    end

    test "respects limit option", %{actor: actor} do
      for i <- 1..5 do
        {:ok, _} =
          EntryStorage.put_entry(
            actor,
            entry_attrs("lim-#{i}", "1.0.0")
          )
      end

      assert {:ok, entries} = EntryStorage.list_entries(actor, limit: 2)
      assert length(entries) == 2
    end

    test "limit: :none returns every row past the default page", %{actor: actor} do
      for i <- 1..105 do
        {:ok, _} =
          EntryStorage.put_entry(
            actor,
            entry_attrs("all-#{i}", "1.0.0")
          )
      end

      assert {:ok, paged} = EntryStorage.list_entries(actor)
      assert length(paged) == 100

      assert {:ok, entries} =
               EntryStorage.list_entries(actor, limit: :none)

      assert length(entries) == 105
    end
  end

  describe "timestamp parsing" do
    test "get_entry returns DateTime structs for timestamps", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("ts-entry", "1.0.0")
        )

      assert {:ok, entry} =
               EntryStorage.get_entry(actor, "ts-entry", "1.0.0", nil, "r")

      assert %DateTime{} = entry.inserted_at
      assert %DateTime{} = entry.updated_at
    end

    test "list_entries returns DateTime structs for timestamps", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("ts-list", "1.0.0")
        )

      assert {:ok, [entry | _]} =
               EntryStorage.list_entries(actor, name: "ts-list")

      assert %DateTime{} = entry.inserted_at
      assert %DateTime{} = entry.updated_at
    end

    test "get_by_digest returns DateTime structs for timestamps", %{actor: actor} do
      digest = "sha256:ts_digest_test"

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("ts-digest", "1.0.0", %{digest: digest})
        )

      assert {:ok, entry} = EntryStorage.get_by_digest(actor, digest)
      assert %DateTime{} = entry.inserted_at
      assert %DateTime{} = entry.updated_at
    end
  end

  describe "exists?/5" do
    test "returns true for existing entry", %{actor: actor} do
      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("exists-entry", "1.0.0")
        )

      assert EntryStorage.exists?(actor, "exists-entry", "1.0.0", nil, "r")
    end

    test "returns false for missing entry", %{actor: actor} do
      refute EntryStorage.exists?(actor, "missing", "1.0.0", nil, "r")
    end
  end

  describe "replace_projection/3" do
    alias Arca.{StorageProjectionChanges, StorageProjectionRoots, StorageUnits}

    @root "entries"

    setup do
      athanor = "ath_projection_#{System.unique_integer([:positive])}"

      {:ok,
       projector: %Prima.Actor{
         instance: Arca.Test.Actor.instance(),
         athanor_id: athanor,
         user_id: "usr_projection"
       }}
    end

    # A unit published and served: its change ready and pending.
    defp published!(actor, key) do
      {:ok, token} = StorageUnits.new_writer_token(actor, [])
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, token)

      {:committed, generation} =
        StorageUnits.stamped_commit(actor, draft, nil, token, %{
          new_revision: "rev_#{generation_tag()}",
          content_identity: "sha256:#{key}",
          commit_identity: "usr_projection"
        })

      {:ok, %{units: units}} = StorageProjectionChanges.snapshot(actor, @root, units: [key])
      %{source_revision: revision} = Enum.find(units, &(&1.unit_key == key))
      :ok = StorageProjectionChanges.mark_ready(actor, @root, key, generation, revision)
      generation
    end

    defp generation_tag, do: System.unique_integer([:positive])

    defp token(actor) do
      {:ok, token} = StorageProjectionChanges.snapshot(actor, @root)
      token
    end

    defp standing(actor) do
      {:ok, standing} = StorageProjectionRoots.epoch(actor, @root)
      standing
    end

    defp names(actor) do
      {:ok, rows} = EntryStorage.list_entries(actor, limit: :none)
      rows |> Enum.map(&{&1.name, &1.kind, &1.source}) |> Enum.sort()
    end

    test "writes the rows and acknowledges the snapshot in one transaction", %{projector: actor} do
      generation = published!(actor, "local/r/proj/1.0.0")
      assert %{epoch: ^generation, acknowledged_epoch: 0} = standing(actor)

      assert {:ok, %{put: [_], deleted: []}} =
               EntryStorage.replace_projection(actor, token(actor), %{
                 put: [entry_attrs("proj", "1.0.0")],
                 delete: []
               })

      assert names(actor) == [{"proj", "r", "filesystem"}]
      assert %{epoch: ^generation, acknowledged_epoch: ^generation} = standing(actor)
    end

    test "a removal names kind, publisher, name and version, narrowed by source", %{
      projector: actor
    } do
      {:ok, _} = EntryStorage.put_entry(actor, entry_attrs("twin", "1.0.0"))

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("twin", "1.0.0", %{
            id: Ecto.UUID.generate(),
            kind: "t",
            source: Compendium.Source.oci()
          })
        )

      published!(actor, "local/r/twin/1.0.0")

      # The reagent's row is the filesystem's: a removal of the same kind,
      # name and version from another source leaves it.
      assert {:ok, %{deleted: []}} =
               EntryStorage.replace_projection(actor, token(actor), %{
                 put: [],
                 delete: [
                   %{
                     kind: "r",
                     publisher: "local",
                     name: "twin",
                     version: "1.0.0",
                     source: Compendium.Source.oci()
                   }
                 ]
               })

      assert names(actor) == [{"twin", "r", "filesystem"}, {"twin", "t", "oci"}]
    end

    test "a removal that names no kind removes nothing", %{projector: actor} do
      {:ok, _} = EntryStorage.put_entry(actor, entry_attrs("twin", "1.0.0"))

      {:ok, _} =
        EntryStorage.put_entry(
          actor,
          entry_attrs("twin", "1.0.0", %{id: Ecto.UUID.generate(), kind: "t"})
        )

      published!(actor, "local/r/twin/1.0.0")

      # The same name and version stand under both kinds: a removal
      # without its kind would take both.
      assert_raise FunctionClauseError, fn ->
        EntryStorage.replace_projection(actor, token(actor), %{
          put: [],
          delete: [%{publisher: "local", name: "twin", version: "1.0.0"}]
        })
      end

      assert names(actor) == [{"twin", "r", "filesystem"}, {"twin", "t", "filesystem"}]
    end

    @tag :capture_log
    test "the rows and the acknowledgment roll back together", %{projector: actor} do
      {:ok, _} = EntryStorage.put_entry(actor, entry_attrs("kept", "1.0.0"))
      generation = published!(actor, "local/r/kept/1.0.0")

      # `digest` is NOT NULL: the put fails after the removal ran, inside
      # the transaction that would have acknowledged the change.
      assert {:error, :database_error} =
               EntryStorage.replace_projection(actor, token(actor), %{
                 put: [entry_attrs("kept", "2.0.0", %{digest: nil})],
                 delete: [%{kind: "r", publisher: "local", name: "kept", version: "1.0.0"}]
               })

      assert names(actor) == [{"kept", "r", "filesystem"}]
      assert %{epoch: ^generation, acknowledged_epoch: 0} = standing(actor)
    end

    test "a change the snapshot did not see writes nothing", %{projector: actor} do
      published!(actor, "local/r/early/1.0.0")
      stale = token(actor)
      latest = published!(actor, "local/r/late/1.0.0")

      assert {:error, :generation_conflict} =
               EntryStorage.replace_projection(actor, stale, %{
                 put: [entry_attrs("early", "1.0.0")],
                 delete: []
               })

      assert names(actor) == []
      assert %{epoch: ^latest, acknowledged_epoch: 0} = standing(actor)
    end

    test "an actor without an athanor, and another athanor's token, are refused", %{
      projector: actor
    } do
      published!(actor, "local/r/mine/1.0.0")
      token = token(actor)
      rows = %{put: [entry_attrs("mine", "1.0.0")], delete: []}

      for nobody <- [
            %Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: nil},
            %Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: ""}
          ] do
        assert {:error, :no_athanor} = EntryStorage.replace_projection(nobody, token, rows)
      end

      other = %{actor | athanor_id: actor.athanor_id <> "_other"}
      assert {:error, :cross_tenant} = EntryStorage.replace_projection(other, token, rows)
      assert names(other) == []
      assert names(actor) == []
      assert %{acknowledged_epoch: 0} = standing(actor)
    end
  end

  describe "an athanor-less actor" do
    test "is refused before any query, nil and empty alike", %{actor: actor} do
      for anon <- [%{actor | athanor_id: nil}, %{actor | athanor_id: ""}] do
        assert {:error, :no_athanor} =
                 EntryStorage.put_entry(anon, entry_attrs("x", "1.0.0"))

        assert {:error, :no_athanor} =
                 EntryStorage.insert_entry(anon, entry_attrs("x", "1.0.0"))

        assert {:error, :no_athanor} =
                 EntryStorage.get_entry(anon, "x", "1.0.0", nil, "r")

        assert {:error, :no_athanor} = EntryStorage.list_entries(anon)
      end
    end

    test "a context is not an actor: no head matches it" do
      context = Sanctum.TestContext.local()

      assert_raise FunctionClauseError, fn ->
        EntryStorage.list_entries(context)
      end

      assert_raise FunctionClauseError, fn ->
        EntryStorage.put_entry(
          context,
          entry_attrs("x", "1.0.0")
        )
      end
    end
  end
end
