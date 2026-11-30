# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ForkTest do
  use ExUnit.Case, async: false

  alias Compendium.Fork
  alias Prima.ComponentRef

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_fork_test_#{:rand.uniform(100_000)}")
    File.mkdir_p!(test_dir)
    prev_base = Application.fetch_env!(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_dir)

    ctx = Sanctum.TestContext.local()

    on_exit(fn ->
      Application.put_env(:arca, :base_path, prev_base)
      File.rm_rf!(test_dir)
    end)

    {:ok, ctx: ctx}
  end

  # ============================================================================
  # Helpers — create a fake "published" entry at a non-local namespace
  # ============================================================================

  defp create_source_component(kind, publisher, name, version, opts \\ []) do
    files =
      if(Keyword.get(opts, :with_source, true),
        do: [
          {"src/Cargo.toml", "[package]\nname = \"test\""},
          {"src/src/lib.rs", "fn main() {}"}
        ],
        else: []
      ) ++
        if(Keyword.get(opts, :with_readme, false),
          do: [{"README.md", "# Test Component"}],
          else: []
        )

    Arca.Test.UnitFixtures.tenant_component!(
      Sanctum.TestContext.local(),
      kind,
      publisher,
      name,
      version,
      manifest: %{
        "name" => name,
        "version" => version,
        "publisher" => publisher,
        "description" => "A test reagent"
      },
      wasm: if(Keyword.get(opts, :with_wasm, false), do: "fake-wasm-binary", else: false),
      files: files
    )
  end

  defp create_tincture_component(publisher, name, version, opts \\ []) do
    files =
      [
        {"index.html", "<html><body>Hello</body></html>"},
        {"app.js", "console.log('hello')"},
        {"style.css", "body { color: red; }"}
      ] ++
        if(Keyword.get(opts, :with_source, true),
          do: [{"src/main.js", "export default function() {}"}],
          else: []
        ) ++ Keyword.get(opts, :files, [])

    Arca.Test.UnitFixtures.tenant_component!(
      Sanctum.TestContext.local(),
      "t",
      publisher,
      name,
      version,
      manifest: %{
        "name" => name,
        "version" => version,
        "publisher" => publisher,
        "description" => "A test tincture",
        "tincture" => %{"entry" => "index.html"}
      },
      files: files
    )
  end

  defp parse_ref!(ref_str) do
    {:ok, cref} = ComponentRef.parse(ref_str)
    cref
  end

  # ============================================================================
  # Happy Path
  # ============================================================================

  describe "fork happy path (WASM)" do
    test "forks a reagent to local namespace", %{ctx: ctx} do
      create_source_component("r", "acme", "my-tool", "1.0.0",
        with_wasm: true,
        with_readme: true
      )

      source_ref = parse_ref!("r:acme.my-tool:1.0.0")
      assert {:ok, result} = Fork.fork(ctx, source_ref)

      assert result.status == "forked"
      assert result.reference == "r:local.my-tool:1.0.0"
      assert result.forked_from == "r:acme.my-tool:1.0.0"
      assert is_list(result.files)

      assert result.next_steps == [
               "The files are under entries/local/r/my-tool/1.0.0/ in the " <>
                 "athanor's storage: edit them through Files, the console's Files page or " <>
                 "the files tool",
               "Edit src/src/lib.rs to change what the reagent does, and src/wit/ for what it exports",
               "Compile: cyfr build compile r:local.my-tool:1.0.0, or the build tool's " <>
                 "compile action with reference 'r:local.my-tool:1.0.0'; a compile " <>
                 "registers what it built"
             ]

      # Verify files at target path
      target_base = ["entries", "local", "r", "my-tool", "1.0.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "cyfr-manifest.json"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "reagent.wasm"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "README.md"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "src/Cargo.toml"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "src/src/lib.rs"
             )

      # Verify manifest was rewritten
      manifest_json =
        Arca.Test.UnitFixtures.unit_file!(
          Sanctum.TestContext.local(),
          target_base,
          "cyfr-manifest.json"
        )

      {:ok, manifest} = Jason.decode(manifest_json)
      assert manifest["publisher"] == "local"
      assert manifest["name"] == "my-tool"
      assert manifest["version"] == "1.0.0"
      assert manifest["forked_from"] == "r:acme.my-tool:1.0.0"
    end

    test "the stamped lineage is queryable end to end", %{ctx: ctx} do
      # Fork → register → the row's manifest carries the stamp and the
      # provenance surface reports the upstream line.
      valid_wasm = Cyfr.Test.Guests.wasm(:reagent)

      # Pulled entries carry rows; upstream_status reads what this
      # install KNOWS, so the upstream line must be registered. The
      # publish commits the unit wholesale, so the fixture's src/ tree is
      # laid AFTER it — as a pull's unit files would ride the commit.
      for version <- ["1.0.0", "1.1.0"] do
        {:ok, _} =
          Compendium.Registry.publish_bytes(
            ctx,
            valid_wasm,
            %{
              name: "lineage-tool",
              version: version,
              publisher: "acme"
            },
            unit_files: Cyfr.Test.Guests.unit_files(:reagent)
          )
      end

      create_source_component("r", "acme", "lineage-tool", "1.0.0", with_wasm: true)
      create_source_component("r", "acme", "lineage-tool", "1.1.0", with_wasm: true)

      source_ref = parse_ref!("r:acme.lineage-tool:1.0.0")
      assert {:ok, _} = Fork.fork(ctx, source_ref, name: "my-lineage")

      # The member rebuilds the fork; the fixture's source wasm is fake.
      target_dir = ["entries", "local", "r", "my-lineage", "1.0.0"]
      :ok = Arca.put(Sanctum.Context.actor(ctx), target_dir ++ ["reagent.wasm"], valid_wasm)
      {:ok, row} = Compendium.Registry.register_from_arca(ctx, target_dir)

      assert %{
               forked_from: "r:acme.lineage-tool:1.0.0",
               upstream_superseded: true
             } = Compendium.Provenance.upstream_status(ctx, row)

      {:ok, [entry]} = Compendium.Provenance.annotate(ctx, [row])
      assert entry.provenance == :user
      assert entry.forked_from == "r:acme.lineage-tool:1.0.0"
      assert entry.upstream_superseded
    end
  end

  describe "fork happy path (tincture)" do
    test "forks a tincture to local namespace", %{ctx: ctx} do
      create_tincture_component("acme", "my-dash", "1.0.0")

      source_ref = parse_ref!("t:acme.my-dash:1.0.0")
      assert {:ok, result} = Fork.fork(ctx, source_ref)

      assert result.status == "forked"
      assert result.reference == "t:local.my-dash:1.0.0"

      target_base = ["entries", "local", "t", "my-dash", "1.0.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "index.html"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "app.js"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "style.css"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "src/main.js"
             )
    end
  end

  # ============================================================================
  # Error Cases
  # ============================================================================

  describe "no source error" do
    test "errors when the entry has no src/ directory", %{ctx: ctx} do
      create_source_component("r", "acme", "no-src", "1.0.0", with_source: false)

      source_ref = parse_ref!("r:acme.no-src:1.0.0")

      assert Fork.fork(ctx, source_ref) ==
               {:error,
                "No source code available for r:acme.no-src:1.0.0: it was published without " <>
                  "a src/ folder, which is the source a fork copies and the only source a " <>
                  "push publishes."}
    end
  end

  describe "unparseable source manifest" do
    # Reject malformed manifests; a fork must record its own identity and forked_from.
    test "refuses rather than copying the source's identity", %{ctx: ctx} do
      create_source_component("r", "acme", "bad-manifest", "1.0.0")

      Arca.Test.UnitFixtures.unit_write!(
        ctx,
        Compendium.ComponentPath.version_dir("r", "acme", "bad-manifest", "1.0.0"),
        Compendium.ComponentPath.manifest_name(),
        "{not json"
      )

      source_ref = parse_ref!("r:acme.bad-manifest:1.0.0")
      assert {:error, reason} = Fork.fork(ctx, source_ref)
      assert inspect(reason) =~ "not a JSON object"

      # And nothing was written under the target's name.
      target = Compendium.ComponentPath.version_dir("r", "local", "bad-manifest", "1.0.0")

      refute Arca.exists?(
               Sanctum.Context.actor(ctx),
               target ++ [Compendium.ComponentPath.manifest_name()]
             )
    end
  end

  describe "entry not found" do
    test "errors when the entry is not pulled locally", %{ctx: ctx} do
      source_ref = parse_ref!("r:acme.nonexistent:1.0.0")
      assert {:error, msg} = Fork.fork(ctx, source_ref)
      assert msg =~ "not found locally"
      assert msg =~ "Pull it first"
    end
  end

  describe "target already exists" do
    test "errors when the target entry already exists", %{ctx: ctx} do
      create_source_component("r", "acme", "my-tool", "1.0.0")
      # Create the target too
      create_source_component("r", "local", "my-tool", "1.0.0")

      source_ref = parse_ref!("r:acme.my-tool:1.0.0")
      assert {:error, msg} = Fork.fork(ctx, source_ref)
      assert msg =~ "already exists"
    end
  end

  # ============================================================================
  # Custom Name / Version
  # ============================================================================

  describe "custom name" do
    test "forks with a different name", %{ctx: ctx} do
      create_source_component("r", "acme", "original", "1.0.0")

      source_ref = parse_ref!("r:acme.original:1.0.0")
      assert {:ok, result} = Fork.fork(ctx, source_ref, name: "my-fork")

      assert result.reference == "r:local.my-fork:1.0.0"
      assert result.forked_from == "r:acme.original:1.0.0"

      target_base = ["entries", "local", "r", "my-fork", "1.0.0"]

      manifest_json =
        Arca.Test.UnitFixtures.unit_file!(
          Sanctum.TestContext.local(),
          target_base,
          "cyfr-manifest.json"
        )

      {:ok, manifest} = Jason.decode(manifest_json)
      assert manifest["name"] == "my-fork"
      assert manifest["publisher"] == "local"
    end
  end

  describe "custom version" do
    test "forks with a different version", %{ctx: ctx} do
      create_source_component("r", "acme", "my-flow", "2.0.0")

      source_ref = parse_ref!("r:acme.my-flow:2.0.0")
      assert {:ok, result} = Fork.fork(ctx, source_ref, version: "0.1.0")

      assert result.reference == "r:local.my-flow:0.1.0"

      target_base = ["entries", "local", "r", "my-flow", "0.1.0"]

      manifest_json =
        Arca.Test.UnitFixtures.unit_file!(
          Sanctum.TestContext.local(),
          target_base,
          "cyfr-manifest.json"
        )

      {:ok, manifest} = Jason.decode(manifest_json)
      assert manifest["version"] == "0.1.0"
    end
  end

  describe "shipped files" do
    test "copies each file the version ships when forking a tincture", %{ctx: ctx} do
      create_tincture_component("acme", "db-dash", "1.0.0",
        files: [{"data.db", "fake-sqlite-db"}]
      )

      source_base = ["entries", "acme", "t", "db-dash", "1.0.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               source_base,
               "data.db"
             )

      source_ref = parse_ref!("t:acme.db-dash:1.0.0")
      assert {:ok, _result} = Fork.fork(ctx, source_ref)

      target_base = ["entries", "local", "t", "db-dash", "1.0.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "data.db"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "index.html"
             )

      assert Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               target_base,
               "cyfr-manifest.json"
             )
    end
  end

  # ============================================================================
  # MCP Handler Guards (tested via Fork module directly since they're in MCP)
  # These test the ComponentRef.parse guards that the MCP handler applies
  # ============================================================================

  describe "a server that lost its control-plane slot" do
    test "a fork refused for ownership answers the ownership refusal and lands nothing", %{
      ctx: ctx
    } do
      create_source_component("r", "acme", "unowned-tool", "1.0.0", with_wasm: true)
      on_exit(fn -> Arca.ControlPlane.record(:unclaimed) end)
      Arca.ControlPlane.record(:lost)

      assert {:error, :not_owner} = Fork.fork(ctx, parse_ref!("r:acme.unowned-tool:1.0.0"))

      Arca.ControlPlane.record(:unclaimed)

      refute Arca.Test.UnitFixtures.unit_exists?(
               Sanctum.TestContext.local(),
               ["entries", "local", "r", "unowned-tool", "1.0.0"],
               "cyfr-manifest.json"
             )
    end
  end

  describe "version required (guard at Fork level)" do
    test "fork validates version is present" do
      # ComponentRef with nil version would be caught by MCP handler,
      # but Fork.fork also validates via ComponentRef.validate_version
      cref = %ComponentRef{kind: "r", namespace: "acme", name: "tool", version: nil}
      ctx = Sanctum.TestContext.local()
      assert {:error, msg} = Fork.fork(ctx, cref)
      assert msg =~ "version"
    end
  end
end
