# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.FacadeTest do
  @moduledoc """
  The component domain's door for callers outside it: an exact roster, so
  an entry added without a roster change fails here; each group of
  delegating entries answers what the internal it names answers; and the
  component facts the assistant reads — the athanor's model catalysts, its
  agent sources and its own formulas — each refused for a caller that may
  not read them and answered `:unavailable`, never empty, when the index
  or the store cannot answer.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "compendium_facade_#{System.unique_integer([:positive])}")

    original = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original,
        do: Application.put_env(:arca, :base_path, original),
        else: Application.delete_env(:arca, :base_path)
    end)

    # A filled athanor of its own, so a listing starts no fill behind the test.
    n = System.unique_integer([:positive])
    user = "local|idp|facade-#{n}"

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create_personal(
        %{name: "Facade #{n}", owner_user_id: user, created_by: user},
        ["facade-#{n}"]
      )

    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    ctx = %{Sanctum.TestContext.local() | user_id: user, athanor_id: athanor.id}

    {:ok, ctx: ctx}
  end

  defp put_component!(ctx, type, name, version, manifest) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    digest = "sha256:#{name}-#{version}"
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)

    {:ok, _} =
      Arca.ComponentStorage.put_component(Context.actor(ctx), %{
        id: "facade_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        component_type: type,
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

  # Widened by the packs of scrolls (`Compendium.Packs`), a stated decision
  # of that change: the Scrolls page reaches what Files cannot say through
  # the facade under the person's actor (`pack_sheet/4`, `bring_in_pack/4`,
  # `switch_pack/3`, `copy_scroll/3`, `packs/1`, `scroll_view/3`,
  # `pack_dir/1`, `first_pack/0`, `pack_archive_bound/0`), Download reads a
  # pack (`download_pack/2`), and the programs' folder reads the store
  # through `pack_digest/2`, `pack_view/3` and `pack_file/4`. `skill_dir/1`
  # went with the layout before packs.
  @roster [
    acknowledged_projection_epoch: 2,
    acknowledged_projection_epoch: 3,
    agent: 2,
    agent_capability_digest: 1,
    agent_crew_type: 0,
    agent_file_path: 1,
    agent_snapshot: 2,
    agent_soul_type: 0,
    agent_source_refs: 1,
    agent_tools_check: 1,
    agent_type_of: 1,
    agents: 1,
    # The athanor's rules file's path, which every brain's instructions
    # read (`Aqua.Prompt`) through the component domain's root.
    aqua_rules_file: 0,
    bring_in_pack: 4,
    # The builds service's report of who used what, which the record of it
    # asks (`Opus.Memory`) through the component domain's root rather
    # than a widened export of its builds client.
    builds_pool: 1,
    canvas_versions: 2,
    complete_registry: 2,
    copy_scroll: 3,
    crew_grant_row: 1,
    desktop_control: 4,
    desktop_prefs: 3,
    desktop_request: 3,
    discover_components: 1,
    download_pack: 2,
    encode_activation_graph: 1,
    first_pack: 0,
    get_blob: 2,
    group_by_component: 1,
    group_search_results: 1,
    inspect_component: 2,
    layout: 2,
    local_source_refs: 1,
    manifest_leaves: 1,
    model_catalysts: 1,
    pack_archive_bound: 0,
    pack_digest: 2,
    pack_dir: 1,
    pack_file: 4,
    pack_sheet: 4,
    pack_view: 3,
    packs: 1,
    parse_agent_frontmatter: 1,
    parse_component_path: 1,
    plain_entry: 1,
    put_desktop_prefs: 5,
    resolve: 2,
    resolve_activation: 2,
    resolve_agent: 3,
    resolve_verified_activation: 2,
    scroll_view: 3,
    shipped_versions: 2,
    skill: 2,
    skill_bound: 0,
    skills_index: 2,
    skills_index_limit: 0,
    switch_pack: 3,
    sync_seeds: 0,
    tincture_allow_attribute: 1,
    tincture_asset_rules: 0,
    tincture_canvas_connection_allowlist: 0,
    tincture_canvas_page_csp: 1,
    tincture_canvas_sandbox_tokens: 0,
    tincture_canvas_templates: 0,
    tincture_check_canvas_files: 2,
    tincture_check_chrome: 2,
    tincture_check_desktop: 2,
    tincture_check_streams: 2,
    tincture_connect_origins: 1,
    tincture_control_runs: 1,
    tincture_declaration: 1,
    tincture_entry: 1,
    tincture_files: 3,
    tincture_frame_policy: 2,
    tincture_grant_revision: 2,
    tincture_head_tags: 3,
    tincture_invokes?: 2,
    tincture_lockfile_required?: 1,
    tincture_media: 2,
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
    test "a tools list is checked as the aqua tool's write checks it" do
      for tools <- [["docs:read", "files.read", "native_search"], ["docs:ns:read"], ["a.b:c"]] do
        assert Compendium.agent_tools_check(tools) == Compendium.AquaAgent.check_tools(tools)
      end

      assert {:error, {:tools_invalid_entry, "docs:ns:read"}} =
               Compendium.agent_tools_check(["docs:read", "docs:ns:read"])
    end

    test "components: blobs, resolution and activation answer as their internals", %{ctx: ctx} do
      assert Compendium.get_blob(ctx, "sha256:absent") ==
               Compendium.Component.get_blob(ctx, "sha256:absent")

      assert Compendium.resolve(ctx, "catalyst:local.absent") ==
               Compendium.Resolver.resolve(ctx, "catalyst:local.absent")

      graph = %{"catalyst:local.b" => "catalyst:local.b:1.0.0"}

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

    test "path grammars answer as Compendium.ComponentPath and Compendium.AquaPath" do
      segments = ["components", "catalysts", "local", "claude", "1.0.0", "cyfr-manifest.json"]

      assert Compendium.parse_component_path(segments) ==
               Compendium.ComponentPath.parse(segments)

      assert {:ok, %{type: "catalyst", name: "claude"}} =
               Compendium.parse_component_path(segments)

      assert Compendium.parse_component_path(["elsewhere"]) == :error

      leaves = [segments, ["components", "catalysts", "local", "claude", "1.0.0", "x.wasm"]]

      assert Compendium.manifest_leaves(leaves) ==
               Compendium.ComponentPath.manifest_leaves(leaves)

      assert Compendium.agent_file_path("scout") == Compendium.AquaPath.agent_file("scout")
      assert Compendium.pack_dir("summarise") == Compendium.AquaPath.pack_dir("summarise")
    end

    test "agents and skills answer as Compendium.AquaAgent and Compendium.Packs", %{
      ctx: ctx
    } do
      assert Compendium.agent_crew_type() == Compendium.AquaAgent.crew_type()
      assert Compendium.agent_soul_type() == Compendium.AquaAgent.soul_type()
      assert Compendium.skills_index_limit() == Compendium.Packs.index_limit()
      assert Compendium.first_pack() == Compendium.Packs.mine()

      assert Compendium.parse_agent_frontmatter("no frontmatter") ==
               {:error, :frontmatter_missing}

      assert Compendium.agent(ctx, "absent") == Compendium.AquaAgent.get(ctx, "absent")
    end

    test "catalogue grouping answers as Compendium.Catalogue" do
      assert Compendium.group_by_component([]) == Compendium.Catalogue.group_by_component([])
      assert Compendium.group_search_results([]) == Compendium.Catalogue.group_search_results([])
    end
  end

  describe "model_catalysts/1" do
    test "every installed catalyst release, with the contracts its manifest declares", %{
      ctx: ctx
    } do
      chat = %{"contracts" => ["model/chat@1"]}
      :ok = put_component!(ctx, "catalyst", "claude", "1.2.0", chat)
      :ok = put_component!(ctx, "catalyst", "claude", "1.10.0", chat)
      :ok = put_component!(ctx, "catalyst", "files", "0.3.0", %{})
      :ok = put_component!(ctx, "formula", "not-a-catalyst", "1.0.0", chat)

      assert {:ok, rows} = Compendium.model_catalysts(ctx)

      assert rows |> Enum.map(&{&1.ref, &1.contracts}) |> Enum.sort() == [
               {"catalyst:local.claude:1.10.0", ["model/chat@1"]},
               {"catalyst:local.claude:1.2.0", ["model/chat@1"]},
               {"catalyst:local.files:0.3.0", []}
             ]

      for row <- rows do
        assert Map.keys(row) |> Enum.sort() ==
                 [:contracts, :name, :node_key, :publisher, :ref, :version]

        assert row.node_key == "catalyst:local.#{row.name}"
      end
    end

    test "refuses a caller that is not an authenticated reader focused on an athanor", %{
      ctx: ctx
    } do
      assert {:error, :forbidden} = Compendium.model_catalysts(%{ctx | authenticated: false})

      assert {:error, :forbidden} =
               Compendium.model_catalysts(%{ctx | athanor_id: nil, scope: :platform})

      assert {:error, :forbidden} = Compendium.model_catalysts(%{ctx | scope: :platform})

      assert {:error, :forbidden} =
               Compendium.model_catalysts(%{ctx | permissions: MapSet.new([:execute])})

      assert {:error, :forbidden} = Compendium.model_catalysts(Context.enter_guest(ctx))
    end

    test "an index behind its tree is unavailable, not an empty athanor", %{ctx: ctx} do
      :ok = put_component!(ctx, "catalyst", "claude", "1.0.0", %{"contracts" => ["model/chat@1"]})
      assert {:ok, [_]} = Compendium.model_catalysts(ctx)

      {:ok, _pending} =
        Arca.StorageProjectionChanges.begin_edit(
          Context.actor(ctx),
          "components",
          "catalysts/local/claude/1.0.0"
        )

      assert {:error, :unavailable} = Compendium.model_catalysts(ctx)
    end
  end

  describe "agent_source_refs/1" do
    test "an athanor that names no athanor is forbidden", %{ctx: ctx} do
      assert {:error, :forbidden} = Compendium.agent_source_refs(%{ctx | athanor_id: nil})
    end

    test "an agent index behind its tree is unavailable, not an empty roster", %{ctx: ctx} do
      assert {:ok, rows} = Compendium.agent_source_refs(ctx)
      assert is_list(rows)

      {:ok, _pending} =
        Arca.StorageProjectionChanges.begin_edit(Context.actor(ctx), "aqua", "roles/scout.md")

      assert {:error, :unavailable} = Compendium.agent_source_refs(ctx)
    end
  end

  describe "local_source_refs/1" do
    test "the athanor's own components that declare dependencies or tools, of any kind, " <>
           "once each",
         %{ctx: ctx} do
      deps = %{"dependencies" => %{"static" => ["catalyst:local.http"]}}
      tools = %{"caps" => %{"tools" => ["notes.keep"]}}

      :ok = put_component!(ctx, "formula", "report", "1.0.0", deps)
      :ok = put_component!(ctx, "formula", "report", "1.1.0", deps)
      :ok = put_component!(ctx, "reagent", "digest", "1.0.0", deps)
      :ok = put_component!(ctx, "catalyst", "relay", "1.0.0", deps)
      :ok = put_component!(ctx, "tincture", "notebook", "1.0.0", tools)
      :ok = put_component!(ctx, "catalyst", "claude", "1.0.0", %{})
      # Its latest release no longer declares any: its consent is judged
      # against that one.
      :ok = put_component!(ctx, "formula", "dropped", "1.0.0", deps)
      :ok = put_component!(ctx, "formula", "dropped", "2.0.0", %{})

      assert {:ok,
              [
                "catalyst:local.relay",
                "formula:local.report",
                "reagent:local.digest",
                "tincture:local.notebook"
              ]} = Compendium.local_source_refs(ctx)
    end

    test "a component whose blocks cannot be read is listed, never read as declaring neither",
         %{ctx: ctx} do
      :ok = put_component!(ctx, "reagent", "torn", "1.0.0", %{"dependencies" => "nothing"})
      :ok = put_component!(ctx, "catalyst", "frayed", "1.0.0", %{"caps" => %{"tools" => 7}})

      assert {:ok, ["catalyst:local.frayed", "reagent:local.torn"]} =
               Compendium.local_source_refs(ctx)
    end

    test "an athanor that names no athanor is forbidden", %{ctx: ctx} do
      assert {:error, :forbidden} = Compendium.local_source_refs(%{ctx | athanor_id: nil})
    end
  end
end
