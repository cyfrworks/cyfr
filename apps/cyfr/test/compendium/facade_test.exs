# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.FacadeTest do
  @moduledoc """
  The Compendium's door for callers outside it: an exact roster, so a
  function added without a roster change fails here, and none lists
  brains or reads a model (the brain listing went with the registry's
  knowledge of models); and each group of delegating functions answers
  what the internal it names answers.
  """

  use ExUnit.Case, async: false

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "compendium_facade_#{System.unique_integer([:positive])}")

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    # A filled athanor of its own, so a listing starts no fill behind the test.
    n = System.unique_integer([:positive])
    user = "local|idp|facade-#{n}"

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create_personal(
        Arca.Test.SuiteBoot.instance(),
        %{name: "Facade #{n}", owner_user_id: user, created_by: user},
        ["facade-#{n}"]
      )

    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    ctx = %{Sanctum.TestContext.local() | user_id: user, athanor_id: athanor.id}

    {:ok, ctx: ctx}
  end

  @roster [
    acknowledged_projection_epoch: 2,
    acknowledged_projection_epoch: 3,
    # The builds service's report of who used what, which the record of it
    # asks (`Opus.Memory`) through the Compendium domain's root rather
    # than a widened export of its builds client.
    # The builds that run now, which the Builds page names as it opens.
    builds_in_flight: 1,
    builds_pool: 1,
    canvas_versions: 2,
    # Whether a build compiles an entry: Builds' picker offers only those
    # (`Compendium.Builds.compiles?/2`).
    compiles?: 2,
    complete_registry: 2,
    desktop_card: 4,
    desktop_link: 3,
    desktop_prefs: 3,
    desktop_request: 3,
    discover_entries: 1,
    encode_activation_graph: 1,
    # The one refusal a frame whose release moved, or whose visit ended,
    # answers; `Emissary.Web.FrameAdmission` reads it for a visit's end.
    frame_moved: 0,
    frame_version: 2,
    get_blob: 2,
    group_by_entry: 1,
    group_search_results: 1,
    # The documentation guides the `aqua` tool hands out (`Compendium.Guides`).
    guide: 1,
    inspect_entry: 2,
    layout: 2,
    manifest_leaves: 1,
    parse_entry_path: 1,
    participants: 0,
    plain_entry: 1,
    put_desktop_prefs: 5,
    release_integrity: 1,
    # What a person's uninstall would take with it, read by the Compendium
    # page before its confirmation (`Compendium.Cascade.related/2`).
    removal_preview: 2,
    resolve: 2,
    resolve_activation: 2,
    resolve_verified_activation: 2,
    shipped_canvases: 1,
    # The manifest CYFR ships for a release, read from the seed while the
    # athanor's copy is byte for byte what ships, else `:not_shipped`
    # (`Compendium.Provenance.shipped_manifest/2`): what `Aqua.shipped_key/2`
    # reads a shipped key's definition from.
    shipped_manifest: 2,
    shipped_versions: 3,
    sync_seeds: 1,
    tincture_allow_attribute: 1,
    tincture_asset_rules: 0,
    tincture_canvas_connection_allowlist: 0,
    tincture_canvas_page_csp: 1,
    tincture_canvas_sandbox_tokens: 0,
    tincture_canvas_templates: 0,
    tincture_check_canvas_files: 2,
    tincture_check_chrome: 2,
    tincture_check_streams: 2,
    tincture_declaration: 1,
    tincture_entry: 1,
    tincture_files: 3,
    tincture_frame_policy: 2,
    tincture_head_tags: 3,
    tincture_invokes?: 2,
    tincture_lockfile_required?: 1,
    tincture_media: 2,
    tincture_playground_connection_allowlist: 0,
    tincture_playground_page_csp: 1,
    tincture_playground_sandbox_tokens: 0,
    tincture_request_operation: 1,
    tincture_sandbox_tokens: 1,
    tincture_sdk: 0,
    tincture_served_type: 1,
    tincture_served_types: 0,
    tincture_templates: 0
  ]

  test "the root answers exactly its roster" do
    exported =
      Compendium.__info__(:functions)
      |> Enum.reject(fn {name, _arity} -> name in [:__info__, :module_info] end)
      |> Enum.sort()

    assert exported == @roster
  end

  describe "delegating entries" do
    test "entries: blobs, resolution and activation answer as their internals", %{ctx: ctx} do
      assert Compendium.get_blob(ctx, "sha256:absent") ==
               Compendium.Entry.get_blob(ctx, "sha256:absent")

      assert Compendium.resolve(ctx, "r:local.absent") ==
               Compendium.Resolver.resolve(ctx, "r:local.absent")

      graph = %{"r:local.b" => "r:local.b:1.0.0"}

      assert Compendium.encode_activation_graph(graph) ==
               Compendium.Activation.encode_graph(graph)
    end

    test "a page's bytes answer as Compendium.Tincture" do
      assert Compendium.tincture_sdk() == Compendium.Tincture.sdk()
      assert Compendium.plain_entry("<p/>") == Compendium.Tincture.plain_entry("<p/>")

      assert Compendium.tincture_head_tags("<head></head>", "/b/", "n") ==
               Compendium.Tincture.head_tags("<head></head>", "/b/", "n")

      for file <- [
            ["index.html"],
            ["cyfr-manifest.json"],
            [".env.js"],
            ["a", "..", "b.js"],
            ["x.md"]
          ],
          do:
            assert(Compendium.tincture_served_type(file) == Compendium.Tincture.served_type(file))
    end

    test "path grammars answer as Compendium.EntryPath" do
      segments = ["entries", "local", "r", "openai", "2.0.0", "cyfr-manifest.json"]

      assert Compendium.parse_entry_path(segments) ==
               Compendium.EntryPath.parse(segments)

      assert {:ok, %{kind: "r", name: "openai"}} = Compendium.parse_entry_path(segments)

      assert Compendium.parse_entry_path(["elsewhere"]) == :error

      leaves = [segments, ["entries", "local", "r", "openai", "2.0.0", "reagent.wasm"]]

      assert Compendium.manifest_leaves(leaves) ==
               Compendium.EntryPath.manifest_leaves(leaves)
    end

    test "catalogue grouping answers as Compendium.Catalogue" do
      assert Compendium.group_by_entry([]) == Compendium.Catalogue.group_by_entry([])
      assert Compendium.group_search_results([]) == Compendium.Catalogue.group_search_results([])
    end
  end
end
