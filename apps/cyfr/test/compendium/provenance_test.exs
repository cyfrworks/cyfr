# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ProvenanceTest do
  @moduledoc """
  Checks tree-derived provenance and its delete/reset behavior: a unit at
  a path the server ships is a shipped copy whatever its bytes, restored
  by reset and never deleted; an edit shows as drift.
  """

  use ExUnit.Case, async: false

  alias Compendium.Provenance
  alias Compendium.Registry

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  # The guest's WIT folder as a publish's unit files, under `wit/`.
  @guest_wit Cyfr.Test.Guests.unit_files(:reagent)

  @bundled_dir ["entries", "local", "r", "bundled-tool", "1.0.0"]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()

    base = Path.join(System.tmp_dir!(), "provenance_#{System.unique_integer([:positive])}")

    prev_seed = Application.fetch_env!(:arca, :seed_path)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Application.put_env(:arca, :seed_path, Path.join(base, "seed"))

    Arca.Test.UnitFixtures.seed_entry!("r", "local", "bundled-tool", "1.0.0",
      manifest: %{"version" => "1.0.0", "description" => "shipped"},
      wasm: @valid_wasm
    )

    on_exit(fn ->
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(base)
    end)

    ctx = Sanctum.TestContext.local()
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), @bundled_dir)
    {:ok, bundled} = Registry.register_from_arca(ctx, @bundled_dir)

    {:ok, ctx: ctx, bundled: bundled}
  end

  test "of/2 tells the three classes apart", %{ctx: ctx, bundled: bundled} do
    assert Provenance.of(ctx, bundled) == {:ok, :bundled}

    # An edit does not change whose unit it is.
    :ok = Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["notes.txt"], "edited")
    assert Provenance.of(ctx, bundled) == {:ok, :bundled}

    # The athanor's own reagent: tenant bytes, no seed counterpart.
    own_dir = ["entries", "local", "r", "own-tool", "0.1.0"]

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "own-tool", "0.1.0",
      manifest: %{"version" => "0.1.0"},
      wasm: @valid_wasm
    )

    {:ok, own} = Registry.register_from_arca(ctx, own_dir)
    assert Provenance.of(ctx, own) == {:ok, :user}

    # A published or pulled entry is remote whatever the tree says.
    {:ok, remote} =
      Registry.publish_bytes(ctx, @valid_wasm, %{name: "remote-tool", version: "1.0.0"},
        unit_files: @guest_wit
      )

    assert Provenance.of(ctx, remote) == {:ok, :remote}
  end

  test "label/1 is closed over the provenance vocabulary" do
    for provenance <- [:bundled, :bundled_modified, :user, :remote] do
      assert Provenance.label(provenance) == Atom.to_string(provenance)
    end

    # A word from outside the vocabulary raises rather than minting a
    # label. The compiler refuses a literal call; what this guards is a
    # word that reaches it at runtime, as a stored row's would, so the
    # call is dynamic.
    assert_raise FunctionClauseError, fn -> apply(Provenance, :label, [:shipped]) end
  end

  test "shipped_versions/2 reads the release catalog from the seed", %{ctx: _ctx} do
    assert Provenance.shipped_versions(Arca.Test.SuiteBoot.instance(), "r", "bundled-tool") ==
             {:ok, ["1.0.0"]}

    assert Provenance.shipped_versions(Arca.Test.SuiteBoot.instance(), "r", "nope") == {:ok, []}
  end

  test "shipped_versions/2 reads one kind: a tincture of a reagent's name is its own catalog" do
    Arca.Test.UnitFixtures.seed_entry!("t", "local", "bundled-tool", "2.0.0",
      manifest: %{"version" => "2.0.0", "tincture" => %{"entry" => "index.html"}},
      files: [{"index.html", "<html></html>"}]
    )

    assert Provenance.shipped_versions(Arca.Test.SuiteBoot.instance(), "r", "bundled-tool") ==
             {:ok, ["1.0.0"]}

    assert Provenance.shipped_versions(Arca.Test.SuiteBoot.instance(), "t", "bundled-tool") ==
             {:ok, ["2.0.0"]}

    # A word in place of the letter names no seed directory.
    assert {:error, {:invalid_kind, _}} =
             Provenance.shipped_versions(
               Arca.Test.SuiteBoot.instance(),
               "reagent",
               "bundled-tool"
             )
  end

  test "shipped_canvases/1 reads each local canvas the seed ships at its newest version" do
    canvas = fn name, version, block ->
      Arca.Test.UnitFixtures.seed_entry!("t", "local", name, version,
        manifest: %{
          "name" => name,
          "version" => version,
          "tincture" => Map.put(block, "entry", "index.html")
        },
        files: [{"index.html", "<html></html>"}]
      )
    end

    canvas.("kanban", "1.0.0", %{"canvas" => %{}})
    canvas.("canvas", "0.10.0", %{"canvas" => %{}})
    canvas.("canvas", "0.10.1", %{"canvas" => %{}})
    # A tincture that is no canvas, and one whose newest version stopped
    # being one, are no shipped canvas.
    canvas.("notes", "1.0.0", %{})
    canvas.("was-canvas", "1.0.0", %{"canvas" => %{}})
    canvas.("was-canvas", "2.0.0", %{})

    assert Provenance.shipped_canvases(Arca.Test.SuiteBoot.instance()) ==
             {:ok, [%{name: "canvas", version: "0.10.1"}, %{name: "kanban", version: "1.0.0"}]}

    # A shipped manifest that cannot be read fails the whole answer.
    File.write!(Path.join(canvas.("broken", "1.0.0", %{}), "cyfr-manifest.json"), "{")
    assert {:error, _} = Provenance.shipped_canvases(Arca.Test.SuiteBoot.instance())
  end

  describe "offers/1" do
    defp ship!(name, version, manifest \\ %{}) do
      Arca.Test.UnitFixtures.seed_entry!("r", "local", name, version,
        manifest: Map.merge(%{"version" => version, "name" => name}, manifest),
        wasm: @valid_wasm
      )
    end

    defp offered(ctx) do
      # What the tree holds is registered as every reader has it, first.
      {:ok, _rows} = Registry.search(ctx)
      {:ok, offers} = Provenance.offers(ctx)
      Enum.map(offers, &{&1.entry_ref, &1.held})
    end

    test "a new name and a newer version are the same offer, and taking it ends it", %{ctx: ctx} do
      assert offered(ctx) == []

      # The next release ships a newer version of what is held, and two
      # versions of a name that is not.
      ship!("bundled-tool", "1.1.0")
      ship!("new-tool", "0.9.0")
      ship!("new-tool", "0.10.0", %{"description" => "It is new", "tags" => ["fresh"]})

      assert offered(ctx) == [
               {"r:local.bundled-tool:1.1.0", "1.0.0"},
               {"r:local.new-tool:0.10.0", nil}
             ]

      assert {:ok, [_, %{description: "It is new", tags: ["fresh"], version: "0.10.0"}]} =
               Provenance.offers(ctx)

      for {name, version} <- [{"bundled-tool", "1.1.0"}, {"new-tool", "0.10.0"}] do
        dir = ["entries", "local", "r", name, version]
        :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), dir)
      end

      assert offered(ctx) == []
    end

    test "nothing is offered under the athanor's own newer version", %{ctx: ctx} do
      ship!("bundled-tool", "1.1.0")

      Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "bundled-tool", "2.0.0",
        manifest: %{"version" => "2.0.0"},
        wasm: @valid_wasm
      )

      assert offered(ctx) == []
    end

    test "an unbuilt draft holds back its own version and no other", %{ctx: ctx} do
      draft = fn version ->
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "bundled-tool", version,
          manifest: %{"version" => version},
          wasm: false
        )
      end

      # It runs nothing, so what is held is still the installed 1.0.0.
      draft.("2.0.0")
      ship!("bundled-tool", "1.1.0")
      assert offered(ctx) == [{"r:local.bundled-tool:1.1.0", "1.0.0"}]

      # A pull of the version it stands at is refused, so none is offered.
      draft.("1.1.0")
      assert offered(ctx) == []
    end

    test "a shipped manifest that cannot be read fails the answer, never shortens it", %{ctx: ctx} do
      ship!("good-tool", "1.0.0")
      File.write!(Path.join(ship!("bad-tool", "1.0.0"), "cyfr-manifest.json"), "{")
      assert {:error, _} = Provenance.offers(ctx)
      # What reads names and versions alone still answers.
      assert {:ok, [%{name: "bad-tool"}, %{name: "good-tool"}]} = Provenance.waiting(ctx)
    end
  end

  test "overview/1 answers the whole athanor, whatever the seed ships beside it", %{ctx: ctx} do
    Arca.Test.UnitFixtures.seed_entry!("r", "local", "bundled-tool", "1.1.0",
      manifest: %{"version" => "1.1.0"},
      wasm: @valid_wasm
    )

    {:ok, _} =
      Registry.publish_bytes(ctx, @valid_wasm, %{name: "remote-tool", version: "1.0.0"},
        unit_files: @guest_wit
      )

    {:ok, rows} = Provenance.overview(ctx)

    assert rows |> Enum.map(&{&1.entry.name, &1.provenance}) |> Enum.sort() == [
             {"bundled-tool", :bundled},
             {"remote-tool", :remote}
           ]
  end

  test "status/2 answers drift pristine and modified honestly", %{ctx: ctx, bundled: bundled} do
    assert {:ok, %{drift: :pristine}} = Provenance.status(ctx, bundled)

    # An edit that leaves the shipped content as it was is still pristine
    # by bytes — the diff decides.
    :ok = Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["notes.txt"], "x")
    :ok = Arca.delete(Sanctum.Context.actor(ctx), @bundled_dir ++ ["notes.txt"])
    assert {:ok, %{drift: :pristine}} = Provenance.status(ctx, bundled)

    :ok =
      Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"], @valid_wasm <> <<0>>)

    assert {:ok, %{drift: {:modified, %{changed: [["reagent.wasm"]]}}}} =
             Provenance.status(ctx, bundled)
  end

  test "deleting a bundled reagent refuses — the resurrection bug stays dead", %{
    ctx: ctx,
    bundled: bundled
  } do
    assert {:error, :bundled} =
             Registry.delete(ctx, "bundled-tool", "1.0.0", "local", "r", %{
               registrations: [],
               answers: true
             })

    # Row intact, bytes still visible — nothing half-deleted.
    assert {:ok, _} = Registry.get(ctx, "bundled-tool", "1.0.0", "local", "r")
    assert Arca.exists?(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"])

    # And the next scan registers nothing new: there is nothing to resurrect.
    assert {:ok, %{registered: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    assert Provenance.of(ctx, bundled) == {:ok, :bundled}
  end

  test "deleting an edited bundled copy refuses and points at reset", %{ctx: ctx} do
    :ok = Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["notes.txt"], "edited")

    assert {:error, :bundled} =
             Registry.delete(ctx, "bundled-tool", "1.0.0", "local", "r", %{
               registrations: [],
               answers: true
             })

    assert {:ok, _} = Registry.get(ctx, "bundled-tool", "1.0.0", "local", "r")
  end

  test "reset/5 restores a bundled copy to shipped and refuses everything else", %{
    ctx: ctx,
    bundled: bundled
  } do
    # An unedited copy resets to itself.
    assert {:ok, :reset} = Registry.reset(ctx, "bundled-tool", "1.0.0", "local", "r")

    :ok =
      Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"], @valid_wasm <> <<0>>)

    assert {:ok, %{provenance: :bundled_modified}} = Provenance.status(ctx, bundled)

    assert {:ok, :reset} = Registry.reset(ctx, "bundled-tool", "1.0.0", "local", "r")
    assert {:ok, %{provenance: :bundled, drift: :pristine}} = Provenance.status(ctx, bundled)

    assert {:ok, @valid_wasm} =
             Arca.get(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"])

    # The row survived the revert and matches the pristine bytes again.
    assert {:ok, row} = Registry.get(ctx, "bundled-tool", "1.0.0", "local", "r")
    assert row.source == "filesystem"

    # The athanor's own reagent has nothing shipped to revert to.
    {:ok, _} =
      Registry.publish_bytes(ctx, @valid_wasm, %{name: "remote-tool", version: "1.0.0"},
        unit_files: @guest_wit
      )

    assert {:error, :not_bundled} = Registry.reset(ctx, "remote-tool", "1.0.0", "local", "r")
  end

  test "a user reagent at a path a LATER release ships becomes the bundled copy", %{ctx: ctx} do
    # The athanor scaffolds mine-first 1.0.0 while no release ships it.
    own_dir = ["entries", "local", "r", "mine-first", "1.0.0"]
    # Landed the one way a unit lands: its row publishes it, so it is a
    # complete copy once a release ships the same path.
    {:ok, _written} =
      Arca.Overlay.commit_unit(
        Sanctum.Context.actor(ctx),
        own_dir,
        {:files,
         [
           {["reagent.wasm"], @valid_wasm},
           {["cyfr-manifest.json"], Jason.encode!(%{"version" => "1.0.0"})}
           | @guest_wit
         ]},
        cap: :exempt
      )

    {:ok, own} = Registry.register_from_arca(ctx, own_dir)
    assert Provenance.of(ctx, own) == {:ok, :user}

    # A later release ships the very same name and version.
    Arca.Test.UnitFixtures.seed_entry!("r", "local", "mine-first", "1.0.0",
      manifest: %{"version" => "1.0.0", "description" => "shipped"},
      wasm: @valid_wasm
    )

    # Bundled now, and edited by its bytes: delete refuses, reset puts the
    # shipped bytes there.
    assert Provenance.of(ctx, own) == {:ok, :bundled}
    assert {:ok, %{provenance: :bundled_modified}} = Provenance.status(ctx, own)

    assert {:error, :bundled} =
             Registry.delete(ctx, "mine-first", "1.0.0", "local", "r", %{
               registrations: [],
               answers: true
             })

    assert {:ok, :reset} = Registry.reset(ctx, "mine-first", "1.0.0", "local", "r")

    assert {:ok, manifest} =
             Arca.get(Sanctum.Context.actor(ctx), own_dir ++ ["cyfr-manifest.json"])

    assert %{"description" => "shipped"} = Jason.decode!(manifest)
    assert {:ok, %{provenance: :bundled, drift: :pristine}} = Provenance.status(ctx, own)
  end

  describe "a server that lost its control-plane slot" do
    setup do
      on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)
    end

    test "the entry tool's reset refused for ownership answers the ownership refusal and keeps the edit",
         %{ctx: ctx} do
      edited = @valid_wasm <> <<0>>
      :ok = Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"], edited)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, :not_owner} =
               Compendium.Providers.Entry.handle(ctx, %{
                 "action" => "reset",
                 "reference" => "r:local.bundled-tool:1.0.0"
               })

      assert {:ok, ^edited} =
               Arca.get(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"])
    end

    test "the entry tool's pull of a shipped version refused for ownership answers the ownership refusal and copies nothing",
         %{ctx: ctx} do
      Arca.Test.UnitFixtures.seed_entry!("r", "local", "bundled-tool", "1.1.0",
        manifest: %{"version" => "1.1.0", "description" => "shipped"},
        wasm: @valid_wasm
      )

      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, :not_owner} =
               Compendium.Providers.Entry.handle(ctx, %{
                 "action" => "pull",
                 "reference" => "r:local.bundled-tool:1.1.0"
               })

      refute Arca.exists?(Sanctum.Context.actor(ctx), [
               "entries",
               "local",
               "r",
               "bundled-tool",
               "1.1.0",
               "reagent.wasm"
             ])
    end
  end

  test "status/2 answers provenance and drift in one probe", %{ctx: ctx, bundled: bundled} do
    assert {:ok, %{provenance: :bundled, drift: :pristine}} = Provenance.status(ctx, bundled)

    :ok =
      Arca.put(Sanctum.Context.actor(ctx), @bundled_dir ++ ["reagent.wasm"], @valid_wasm <> <<0>>)

    assert {:ok,
            %{
              provenance: :bundled_modified,
              drift: {:modified, %{changed: [["reagent.wasm"]]}}
            }} = Provenance.status(ctx, bundled)

    {:ok, remote} =
      Registry.publish_bytes(ctx, @valid_wasm, %{name: "remote-tool", version: "1.0.0"},
        unit_files: @guest_wit
      )

    assert {:ok, %{provenance: :remote, drift: nil}} = Provenance.status(ctx, remote)
  end

  test "annotate/2 carries fork lineage, and malformed lineage never raises", %{ctx: ctx} do
    # The upstream line, two versions of it — the fork was cut from 1.0.0.
    for version <- ["1.0.0", "1.1.0"] do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{name: "base", version: version, publisher: "acme"},
          unit_files: @guest_wit
        )
    end

    {:ok, fork} =
      Registry.publish_bytes(
        ctx,
        @valid_wasm,
        %{
          name: "my-fork",
          version: "1.0.0",
          manifest: Jason.encode!(%{"forked_from" => "r:acme.base:1.0.0"})
        },
        unit_files: @guest_wit
      )

    assert %{
             forked_from: "r:acme.base:1.0.0",
             upstream_versions: ["1.1.0", "1.0.0"],
             upstream_superseded: true
           } = Provenance.upstream_status(ctx, fork)

    {:ok, [entry]} = Provenance.annotate(ctx, [fork])
    assert entry.forked_from == "r:acme.base:1.0.0"
    assert entry.upstream_superseded

    # A fork cut from the newest known upstream is not superseded.
    {:ok, current_fork} =
      Registry.publish_bytes(
        ctx,
        @valid_wasm,
        %{
          name: "current-fork",
          version: "1.0.0",
          manifest: Jason.encode!(%{"forked_from" => "r:acme.base:1.1.0"})
        },
        unit_files: @guest_wit
      )

    {:ok, [current]} = Provenance.annotate(ctx, [current_fork])
    refute current.upstream_superseded

    # Malformed lineage answers nothing, never a raise.
    {:ok, weird} =
      Registry.publish_bytes(
        ctx,
        @valid_wasm,
        %{
          name: "weird-fork",
          version: "1.0.0",
          manifest: Jason.encode!(%{"forked_from" => "not a ref at all"})
        },
        unit_files: @guest_wit
      )

    assert Provenance.upstream_status(ctx, weird) == nil
    {:ok, [w]} = Provenance.annotate(ctx, [weird])
    assert w.forked_from == nil
    refute w.upstream_superseded
  end

  test "the fork stamp reads through the manifest decode, whatever the shape", %{ctx: ctx} do
    # Decode provenance from valid maps; malformed JSON and non-string values return nil.
    map_row = %{manifest: %{"forked_from" => "r:acme.up:1.0.0"}, name: "x", version: "1"}
    assert %{forked_from: "r:acme.up:1.0.0"} = lineage(ctx, map_row)

    broken_row = %{manifest: ~s({"forked_from": broken json), name: "x", version: "1"}
    assert lineage(ctx, broken_row) == nil

    non_string = %{manifest: %{"forked_from" => 42}, name: "x", version: "1"}
    assert lineage(ctx, non_string) == nil
  end

  defp lineage(ctx, row), do: Provenance.upstream_status(ctx, row)

  test "deleting a user reagent still deletes outright", %{ctx: ctx} do
    {:ok, _} =
      Registry.publish_bytes(ctx, @valid_wasm, %{name: "gone-tool", version: "1.0.0"},
        unit_files: @guest_wit
      )

    assert {:ok, _} =
             Registry.delete(ctx, "gone-tool", "1.0.0", "local", "r", %{
               registrations: [],
               answers: true
             })

    assert {:error, :not_found} = Registry.get(ctx, "gone-tool", "1.0.0", "local", "r")

    refute Arca.exists?(Sanctum.Context.actor(ctx), [
             "entries",
             "local",
             "r",
             "gone-tool",
             "1.0.0",
             "reagent.wasm"
           ])
  end
end
