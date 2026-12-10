# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.FacadeTest do
  @moduledoc """
  The Compendium's door for callers outside it: an exact roster, so a
  function added without a roster change fails here, and none lists
  brains or reads a model (the brain listing went with the registry's
  knowledge of models); each group of delegating functions answers what
  the internal it names answers; and the facts the assistant reads — the
  athanor's own entries — refused for a caller that may not read them and
  answered `:unavailable`, never empty, when the store cannot answer.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context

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

  defp put_entry!(ctx, kind, name, version, manifest) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    digest = "sha256:#{name}-#{version}"
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Context.actor(ctx), %{
        id: "facade_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        kind: kind,
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 1,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    :ok
  end

  @roster [
    acknowledged_projection_epoch: 2,
    acknowledged_projection_epoch: 3,
    # The builds service's report of who used what, which the record of it
    # asks (`Opus.Memory`) through the Compendium domain's root rather
    # than a widened export of its builds client.
    builds_pool: 1,
    canvas_versions: 2,
    complete_registry: 2,
    desktop_card: 4,
    desktop_prefs: 3,
    desktop_request: 3,
    discover_entries: 1,
    encode_activation_graph: 1,
    get_blob: 2,
    group_by_entry: 1,
    group_search_results: 1,
    # The documentation guides the `aqua` tool hands out (`Compendium.Guides`).
    guide: 1,
    inspect_entry: 2,
    layout: 2,
    local_source_refs: 1,
    manifest_leaves: 1,
    parse_entry_path: 1,
    participants: 0,
    plain_entry: 1,
    put_desktop_prefs: 5,
    release_integrity: 1,
    resolve: 2,
    resolve_activation: 2,
    resolve_verified_activation: 2,
    shipped_canvases: 1,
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
    tincture_frame_version: 3,
    tincture_frame_version: 4,
    tincture_grant_revision: 2,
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

  describe "local_source_refs/1" do
    test "the athanor's own entries that declare dependencies or tools, of either kind, " <>
           "once each",
         %{ctx: ctx} do
      deps = %{"dependencies" => %{"static" => ["r:local.http"]}}
      tools = %{"caps" => %{"tools" => ["notes.keep"]}}

      :ok = put_entry!(ctx, "r", "report", "1.0.0", deps)
      :ok = put_entry!(ctx, "r", "report", "1.1.0", deps)
      :ok = put_entry!(ctx, "r", "digest", "1.0.0", deps)
      :ok = put_entry!(ctx, "t", "notebook", "1.0.0", tools)
      :ok = put_entry!(ctx, "r", "openai", "1.0.0", %{})
      # A reagent and a tincture share a name: each is its own entry, and
      # only the one that declares is listed.
      :ok = put_entry!(ctx, "t", "digest", "1.0.0", %{})
      # Its latest release no longer declares any: its consent is judged
      # against that one.
      :ok = put_entry!(ctx, "r", "dropped", "1.0.0", deps)
      :ok = put_entry!(ctx, "r", "dropped", "2.0.0", %{})

      assert {:ok,
              [
                "r:local.digest",
                "r:local.report",
                "t:local.notebook"
              ]} = Compendium.local_source_refs(ctx)
    end

    test "an entry whose blocks cannot be read is listed, never read as declaring neither",
         %{ctx: ctx} do
      :ok = put_entry!(ctx, "r", "torn", "1.0.0", %{"dependencies" => "nothing"})
      :ok = put_entry!(ctx, "t", "frayed", "1.0.0", %{"caps" => %{"tools" => 7}})

      assert {:ok, ["r:local.torn", "t:local.frayed"]} = Compendium.local_source_refs(ctx)
    end

    test "an athanor that names no athanor is forbidden", %{ctx: ctx} do
      assert {:error, :forbidden} = Compendium.local_source_refs(%{ctx | athanor_id: nil})
    end
  end
end
