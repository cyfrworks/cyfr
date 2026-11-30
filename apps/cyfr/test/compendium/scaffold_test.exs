# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ScaffoldTest do
  use ExUnit.Case, async: false

  alias Compendium.Scaffold

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_scaffold_test_#{System.unique_integer([:positive])}")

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
  # Validation
  # ============================================================================

  describe "name validation" do
    test "rejects invalid names", %{ctx: ctx} do
      assert {:error, msg} = Scaffold.create(ctx, "My-Api", "catalyst", "0.1.0")
      assert msg =~ "Invalid component name"

      assert {:error, msg} = Scaffold.create(ctx, "-bad", "catalyst", "0.1.0")
      assert msg =~ "Invalid component name"

      assert {:error, msg} = Scaffold.create(ctx, "bad-", "catalyst", "0.1.0")
      assert msg =~ "Invalid component name"

      assert {:error, msg} = Scaffold.create(ctx, "has space", "catalyst", "0.1.0")
      assert msg =~ "Invalid component name"

      assert {:error, msg} = Scaffold.create(ctx, nil, "catalyst", "0.1.0")
      assert msg =~ "name"
    end

    test "accepts valid names", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "my-api", "catalyst", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "a", "reagent", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "my-api-v2", "formula", "0.1.0")
    end
  end

  describe "type validation" do
    test "rejects invalid types", %{ctx: ctx} do
      assert {:error, msg} = Scaffold.create(ctx, "test", "plugin", "0.1.0")
      assert msg =~ "Invalid component type"

      assert {:error, msg} = Scaffold.create(ctx, "test", nil, "0.1.0")
      assert msg =~ "type"
    end

    test "accepts valid types", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "test-r", "reagent", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "test-c", "catalyst", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "test-f", "formula", "0.1.0")
    end
  end

  describe "version validation" do
    test "rejects invalid versions", %{ctx: ctx} do
      assert {:error, msg} = Scaffold.create(ctx, "test", "reagent", "not-a-version")
      assert msg =~ "Invalid version"

      assert {:error, msg} = Scaffold.create(ctx, "test", "reagent", nil)
      assert msg =~ "version"
    end

    test "accepts valid semver", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "test", "reagent", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "test2", "reagent", "1.2.3")
    end
  end

  # ============================================================================
  # Duplicate Prevention
  # ============================================================================

  describe "duplicate prevention" do
    test "rejects scaffold when component already exists", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "existing", "catalyst", "0.1.0")
      assert {:error, msg} = Scaffold.create(ctx, "existing", "catalyst", "0.1.0")
      assert msg =~ "already exists"
    end

    test "allows same name with different version", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "my-comp", "catalyst", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "my-comp", "catalyst", "0.2.0")
    end

    test "allows same name with different type", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "my-comp2", "catalyst", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "my-comp2", "reagent", "0.1.0")
    end

    test "a version the seed ships refuses with the bundled explanation", %{ctx: ctx} do
      seed = Path.join(System.tmp_dir!(), "scaffold_seed_#{System.unique_integer([:positive])}")
      shipped = Path.join(seed, "components/catalysts/local/shipped-tool/1.0.0")
      File.mkdir_p!(shipped)
      File.write!(Path.join(shipped, "cyfr-manifest.json"), ~s({"type":"catalyst"}))

      prev_seed = Application.fetch_env!(:arca, :seed_path)
      Application.put_env(:arca, :seed_path, seed)

      on_exit(fn ->
        Application.put_env(:arca, :seed_path, prev_seed)
        File.rm_rf!(seed)
      end)

      assert {:error, msg} = Scaffold.create(ctx, "shipped-tool", "catalyst", "1.0.0")
      assert msg =~ "bundled with the server"

      # A version the seed does not ship scaffolds normally.
      assert {:ok, _} = Scaffold.create(ctx, "shipped-tool", "catalyst", "2.0.0")
    end

    test "the manifest lands last, so a crashed scaffold never reads complete", %{ctx: ctx} do
      assert {:ok, %{files: files}} = Scaffold.create(ctx, "ordered", "catalyst", "0.1.0")
      assert List.last(files) |> Path.basename() == Compendium.ComponentPath.manifest_name()
    end

    test "what scaffold writes, media discovery finds", %{ctx: ctx} do
      # The `public/media/` convention has one spelling
      # (Compendium.Tincture); the scaffolder's placeholders must land
      # exactly where discovery probes.
      assert {:ok, _} = Scaffold.create(ctx, "branded", "tincture", "0.1.0")

      version_segs =
        Compendium.ComponentPath.version_dir(
          "tincture",
          Compendium.ComponentPath.default_publisher(),
          "branded",
          "0.1.0"
        )

      assert %{icon: "public/media/icon.svg", previews: ["public/media/preview-1.svg"]} =
               Compendium.Tincture.media(ctx, version_segs)
    end
  end

  # ============================================================================
  # Scaffold Output
  # ============================================================================

  describe "scaffold for catalyst" do
    test "creates all expected files", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "weather-api", "catalyst", "0.1.0")
      assert result.status == "created"
      assert result.reference == "catalyst:local.weather-api:0.1.0"
      assert is_list(result.files)
      assert Enum.any?(result.next_steps, &(&1 =~ "cyfr-manifest.json through Files"))
      refute Enum.any?(result.next_steps, &(&1 =~ "Edit cyfr-manifest.json"))

      base = ["components", "catalysts", "local", "weather-api", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/Cargo.toml")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/src/lib.rs")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/wit/world.wit")

      # Verify manifest content
      manifest_json = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")
      {:ok, manifest} = Jason.decode(manifest_json)
      assert manifest["name"] == "weather-api"
      assert manifest["type"] == "catalyst"
      assert manifest["version"] == "0.1.0"
      assert manifest["publisher"] == "local"
      assert is_map(manifest["caps"]["egress"])
      assert manifest["caps"]["egress"]["domains"] == []
      refute Map.has_key?(manifest, "needs")
      refute Map.has_key?(manifest, "setup")
      refute Map.has_key?(manifest, "wasi")

      # Verify lib.rs contains catalyst pattern
      lib_rs = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/src/lib.rs")
      assert lib_rs =~ "cyfr::catalyst::run::Guest"
      assert lib_rs =~ "fn run"
      refute lib_rs =~ "vault::read"
      refute lib_rs =~ "Authorization"

      guidance = [
        {lib_rs,
         [
           "api_key:<provider>",
           "fields",
           "hosts",
           "attach",
           "connection",
           "cyfr:http/fetch",
           "control plane"
         ]},
        {Enum.join(result.next_steps, "\n"),
         [
           "api_key:<provider>",
           "fields",
           "hosts",
           "attach",
           "connection",
           "cyfr:http/fetch",
           "control plane"
         ]}
      ]

      missing =
        for {{text, terms}, output} <- Enum.zip(guidance, [:source, :next_steps]),
            term <- terms,
            not String.contains?(text, term),
            do: {output, term}

      assert missing == [], "the catalyst's public scaffold lacks attachment guidance"

      # Every type's Cargo.toml is the one template; lib.rs names the world.
      cargo = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/Cargo.toml")
      assert cargo == Prima.CargoToml.template()
      assert lib_rs =~ ~s(world: "catalyst")
    end
  end

  describe "scaffold for formula" do
    test "creates all expected files", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "my-workflow", "formula", "0.1.0")
      assert result.reference == "formula:local.my-workflow:0.1.0"

      base = ["components", "formulas", "local", "my-workflow", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/src/lib.rs")

      # Verify manifest has formula-specific fields
      manifest_json = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")
      {:ok, manifest} = Jason.decode(manifest_json)
      assert manifest["type"] == "formula"
      assert is_list(manifest["caps"]["tools"])
      assert is_map(manifest["dependencies"])

      # Verify lib.rs contains formula pattern
      lib_rs = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/src/lib.rs")
      assert lib_rs =~ "cyfr::formula::run::Guest"
      assert lib_rs =~ "invoke"
    end
  end

  describe "scaffold for reagent" do
    test "creates all expected files", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "my-transform", "reagent", "0.1.0")
      assert result.reference == "reagent:local.my-transform:0.1.0"

      base = ["components", "reagents", "local", "my-transform", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/src/lib.rs")

      # Verify manifest is minimal for reagent
      manifest_json = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")
      {:ok, manifest} = Jason.decode(manifest_json)
      assert manifest["type"] == "reagent"
      refute Map.has_key?(manifest, "setup")

      # Verify lib.rs contains reagent pattern
      lib_rs = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/src/lib.rs")
      assert lib_rs =~ "cyfr::reagent::compute::Guest"
      assert lib_rs =~ "fn compute"
    end

    # Each step names where the files are and a command and a tool call
    # that exist; a compile registers, so no register step follows it.
    test "the next steps name where to edit and the real compile", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "steps-transform", "reagent", "0.1.0")

      assert result.next_steps == [
               "The files are under components/reagents/local/steps-transform/0.1.0/ in the " <>
                 "athanor's storage: edit them through Files, the console's Files page or " <>
                 "the files tool",
               "Edit src/src/lib.rs to implement your compute logic",
               "Compile: cyfr build compile reagent:local.steps-transform:0.1.0, or the build " <>
                 "tool's compile action with reference 'reagent:local.steps-transform:0.1.0'; " <>
                 "a compile registers what it built"
             ]
    end
  end

  # ============================================================================
  # React Tincture Scaffold
  # ============================================================================

  describe "scaffold for tincture with react template" do
    test "creates React project files", %{ctx: ctx} do
      assert {:ok, result} =
               Scaffold.create(ctx, "test-dash", "tincture", "0.1.0", template: "react")

      assert result.status == "created"
      assert result.reference == "tincture:local.test-dash:0.1.0"

      base = ["components", "tinctures", "local", "test-dash", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "package.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "package-lock.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "tsconfig.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "vite.config.ts")
      # The source entry sits at the root; the build it feeds lands in dist/.
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "index.html")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "dist")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/main.tsx")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/App.tsx")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "src/index.css")

      # No vanilla files
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "app.js")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "style.css")
    end

    test "react manifest includes build field", %{ctx: ctx} do
      assert {:ok, _} =
               Scaffold.create(ctx, "build-dash", "tincture", "0.1.0", template: "react")

      base = ["components", "tinctures", "local", "build-dash", "0.1.0"]

      raw = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")
      {:ok, manifest} = Jason.decode(raw)

      assert manifest["type"] == "tincture"
      assert get_in(manifest, ["tincture", "build", "tool"]) == "vite"
      assert get_in(manifest, ["tincture", "entry"]) == "dist/index.html"
    end

    test "a tincture's manifest describes it in a person's words, with nothing left to fill in",
         %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "said-dash", "tincture", "0.1.0")
      base = ["components", "tinctures", "local", "said-dash", "0.1.0"]

      manifest =
        Jason.decode!(Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json"))

      assert manifest["description"] == "A tincture made in CYFR."
    end

    test "a vanilla tincture's first page speaks of a tincture", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "said-page", "tincture", "0.1.0")
      base = ["components", "tinctures", "local", "said-page", "0.1.0"]
      page = Arca.Test.UnitFixtures.unit_file!(ctx, base, "index.html")

      assert page =~ "Edit this tincture to build your page."
      assert app_words(page) == []

      # The check reads the page's visible copy, not its markup: the
      # element id "app" and the script app.js are no words a person reads.
      assert app_words(~s(<div id="app"><script src="app.js"></script></div>)) == []

      assert app_words(~s(<h1>Your app</h1><p>Apps</p><button title="x">Open App</button>)) ==
               ["app", "Apps", "App"]
    end

    test "a tincture's manifest declares no window hints, and holds", %{ctx: ctx} do
      for {name, template} <- [{"plain-dash", "vanilla"}, {"hinted-dash", "react"}] do
        assert {:ok, _} = Scaffold.create(ctx, name, "tincture", "0.1.0", template: template)

        base = ["components", "tinctures", "local", name, "0.1.0"]

        manifest =
          Jason.decode!(Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json"))

        assert %{"entry" => _, "icon" => "palette"} = block = manifest["tincture"]
        refute Map.has_key?(block, "window"), template
        assert :ok = Prima.Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1)
      end
    end

    test "package.json has correct dependencies", %{ctx: ctx} do
      assert {:ok, _} =
               Scaffold.create(ctx, "pkg-dash", "tincture", "0.1.0", template: "react")

      base = ["components", "tinctures", "local", "pkg-dash", "0.1.0"]

      raw = Arca.Test.UnitFixtures.unit_file!(ctx, base, "package.json")
      {:ok, pkg} = Jason.decode(raw)

      assert Map.has_key?(pkg["dependencies"], "react")
      assert Map.has_key?(pkg["dependencies"], "react-dom")
      assert Map.has_key?(pkg["devDependencies"], "vite")
      assert Map.has_key?(pkg["devDependencies"], "typescript")
      assert pkg["scripts"]["build"] =~ "tsc"
    end

    # `tsc -b` only type-checks, so it writes nothing beside the sources:
    # no `src/*.js` for Vite to bundle in place of the `.tsx` it came from
    # (`./App` resolves to `.js` first), and its build info under
    # `node_modules/`, which no version holds.
    test "the TypeScript configuration type-checks and emits nothing beside the sources", %{
      ctx: ctx
    } do
      assert {:ok, _} = Scaffold.create(ctx, "ts-dash", "tincture", "0.1.0", template: "react")
      tsconfig = read_json(ctx, tincture_base(ctx, "ts-dash"), "tsconfig.json")

      assert %{"noEmit" => true, "tsBuildInfoFile" => "./node_modules/.tmp/" <> _} =
               tsconfig["compilerOptions"]

      assert tsconfig["include"] == ["src"]

      assert read_json(ctx, tincture_base(ctx, "ts-dash"), "package.json")["scripts"]["build"] ==
               "tsc -b && vite build"
    end

    test "the template's own files are the ones every React scaffold ships", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "own-dash", "tincture", "0.1.0", template: "react")
      own = Scaffold.react_template_files("own-dash")

      assert Enum.sort(Map.keys(own)) ==
               ~w(package-lock.json package.json tsconfig.json vite.config.ts)

      for {path, content} <- own do
        assert Arca.Test.UnitFixtures.unit_file!(ctx, tincture_base(ctx, "own-dash"), path) ==
                 content,
               path
      end
    end

    test "vite config uses relative base path", %{ctx: ctx} do
      assert {:ok, _} =
               Scaffold.create(ctx, "vite-dash", "tincture", "0.1.0", template: "react")

      base = ["components", "tinctures", "local", "vite-dash", "0.1.0"]

      config = Arca.Test.UnitFixtures.unit_file!(ctx, base, "vite.config.ts")
      assert config =~ ~s(base: "./")
    end

    test "next steps reference build.compile", %{ctx: ctx} do
      assert {:ok, result} =
               Scaffold.create(ctx, "steps-dash", "tincture", "0.1.0", template: "react")

      assert Enum.any?(result.next_steps, &(&1 =~ "cyfr build compile tincture:local.steps-dash"))
      assert Enum.any?(result.next_steps, &(&1 =~ "src/App.tsx"))
    end
  end

  # ============================================================================
  # Vite Tincture Scaffold, and the lockfiles of the built templates
  # ============================================================================

  defp tincture_base(_ctx, name), do: ["components", "tinctures", "local", name, "0.1.0"]

  defp read_json(ctx, base, file),
    do: Arca.Test.UnitFixtures.unit_file!(ctx, base, file) |> Jason.decode!()

  describe "scaffold for tincture with vite template" do
    test "creates a Vite project that builds into dist/", %{ctx: ctx} do
      assert {:ok, result} =
               Scaffold.create(ctx, "vite-app", "tincture", "0.1.0", template: "vite")

      base = tincture_base(ctx, "vite-app")

      for file <-
            ~w(package.json package-lock.json vite.config.js index.html src/main.js src/style.css) do
        assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, file), file
      end

      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "tsconfig.json")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "dist")

      manifest = read_json(ctx, base, "cyfr-manifest.json")
      assert get_in(manifest, ["tincture", "build", "tool"]) == "vite"
      assert get_in(manifest, ["tincture", "entry"]) == "dist/index.html"

      assert Arca.Test.UnitFixtures.unit_file!(ctx, base, "vite.config.js") =~ ~s(base: "./")
      assert Enum.any?(result.next_steps, &(&1 =~ "cyfr build compile tincture:local."))
      assert Enum.any?(result.next_steps, &(&1 =~ "package-lock.json"))
    end

    test "every template the frame's rules list scaffolds, with the entry and build they name",
         %{ctx: ctx} do
      for template <- Compendium.tincture_templates() do
        name = "every-" <> template.name
        assert {:ok, _} = Scaffold.create(ctx, name, "tincture", "0.1.0", template: template.name)

        tincture = read_json(ctx, tincture_base(ctx, name), "cyfr-manifest.json")["tincture"]
        assert tincture["entry"] == template.entry
        assert get_in(tincture, ["build", "tool"]) == template.build
      end
    end

    test "a template the rules do not list is refused, naming the ones they do", %{ctx: ctx} do
      assert {:error, message} =
               Scaffold.create(ctx, "odd", "tincture", "0.1.0", template: "svelte")

      assert message =~ "svelte"
      for template <- Compendium.tincture_templates(), do: assert(message =~ template.name)

      assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), tincture_base(ctx, "odd")) ==
               {:ok, :absent}
    end
  end

  describe "the built templates' lockfiles" do
    test "each ships the rules' lockfile, pinning exactly what its package manifest asks for",
         %{ctx: ctx} do
      for template <- ~w(vite react) do
        name = "lock-" <> template
        assert {:ok, _} = Scaffold.create(ctx, name, "tincture", "0.1.0", template: template)
        base = tincture_base(ctx, name)

        package = read_json(ctx, base, "package.json")
        lock = read_json(ctx, base, Compendium.Tincture.Rules.lockfile())
        root = lock["packages"][""]

        # `npm ci` holds the lockfile's root to the package manifest.
        assert lock["lockfileVersion"] == 3
        assert lock["name"] == name and root["name"] == name
        assert root["dependencies"] == package["dependencies"]
        assert root["devDependencies"] == package["devDependencies"]

        # Every package is pinned by version, source and integrity hash.
        entries = Map.delete(lock["packages"], "")
        assert map_size(entries) > 0

        for {path, entry} <- entries do
          assert String.starts_with?(path, "node_modules/"), path
          assert is_binary(entry["version"]), path
          assert "https://registry.npmjs.org/" <> _ = entry["resolved"]
          assert "sha512-" <> _ = entry["integrity"]
        end

        # Every dependency a package names resolves inside the lockfile, or
        # is one npm may skip (optional, or a peer it does not install).
        for {path, entry} <- entries,
            dep <- Map.keys(entry["dependencies"] || %{}) do
          assert Enum.any?(lock_candidates(path, dep), &Map.has_key?(entries, &1)),
                 "#{path} depends on #{dep}, which the lockfile does not hold"
        end
      end
    end

    test "the Vite lockfile holds Vite's closure alone, the React one React's beside it", %{
      ctx: ctx
    } do
      assert {:ok, _} = Scaffold.create(ctx, "only-vite", "tincture", "0.1.0", template: "vite")
      assert {:ok, _} = Scaffold.create(ctx, "with-react", "tincture", "0.1.0", template: "react")

      vite = read_json(ctx, tincture_base(ctx, "only-vite"), "package-lock.json")["packages"]
      react = read_json(ctx, tincture_base(ctx, "with-react"), "package-lock.json")["packages"]

      assert Map.has_key?(vite, "node_modules/vite")
      assert Map.has_key?(vite, "node_modules/rolldown")
      refute Map.has_key?(vite, "node_modules/esbuild")
      refute Map.has_key?(vite, "node_modules/react")
      refute Map.has_key?(vite, "node_modules/typescript")

      for path <- Map.keys(vite), path != "", do: assert(react[path] == vite[path], path)
      assert Map.has_key?(react, "node_modules/react-dom")
      assert Map.has_key?(react, "node_modules/typescript")
    end
  end

  # Where Node looks for `dep` from the package at `path`: its own
  # node_modules, then each enclosing one, then the root's.
  defp lock_candidates(path, dep) do
    parts = String.split(path, "/node_modules/")

    for n <- length(parts)..1//-1 do
      Enum.join(Enum.take(parts, n), "/node_modules/") <> "/node_modules/" <> dep
    end ++ ["node_modules/" <> dep]
  end

  describe "scaffold for vanilla tincture (no template)" do
    test "unchanged - creates vanilla files", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "vanilla", "tincture", "0.1.0")
      assert result.status == "created"

      base = ["components", "tinctures", "local", "vanilla", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "app.js")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "style.css")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "index.html")

      # No React files
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "package.json")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "tsconfig.json")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "vite.config.ts")

      # Manifest has no build field
      raw = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")
      {:ok, manifest} = Jason.decode(raw)
      refute Map.has_key?(manifest["tincture"] || %{}, "build")

      # What the scaffold writes passes the publish check as it stands.
      {:ok, pairs} = Arca.read_subtree(Sanctum.Context.actor(ctx), base)
      assert {:ok, _} = Compendium.TinctureValidator.validate_from_pairs(pairs)

      # Nothing to compile: it is registered by the scan, which takes no
      # reference.
      assert List.last(result.next_steps) ==
               "Register: cyfr register, or the component tool's register action, which " <>
                 "registers every local component"
    end
  end

  describe "athanor-scoped scaffold" do
    test "creates scaffold under the context's athanor", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_scaffold"}

      assert {:ok, result} = Scaffold.create(ctx_other, "other-tool", "catalyst", "0.1.0")
      assert result.status == "created"

      base = ["components", "catalysts", "local", "other-tool", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx_other, base, "cyfr-manifest.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx_other, base, "src/Cargo.toml")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
    end

    test "the test context scaffolds under its own athanor", %{ctx: ctx} do
      assert ctx.athanor_id == Sanctum.TestContext.athanor_id()

      assert {:ok, _} = Scaffold.create(ctx, "flat-tool", "reagent", "0.1.0")

      base = ["components", "reagents", "local", "flat-tool", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
    end

    test "detects duplicate within an athanor", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_dup"}

      assert {:ok, _} = Scaffold.create(ctx_other, "dup-check", "catalyst", "0.1.0")
      assert {:error, msg} = Scaffold.create(ctx_other, "dup-check", "catalyst", "0.1.0")
      assert msg =~ "already exists"
    end
  end

  describe "every tincture template speaks the shipped SDK" do
    test "the app source calls the SDK as it ships", %{ctx: ctx} do
      for {template, file} <- [{nil, "app.js"}, {"vite", "src/main.js"}, {"react", "src/App.tsx"}] do
        name = "sdk-#{template || "vanilla"}"
        opts = if template, do: [template: template], else: []
        assert {:ok, _} = Scaffold.create(ctx, name, "tincture", "0.1.0", opts)

        source = Arca.Test.UnitFixtures.unit_file!(ctx, tincture_base(ctx, name), file)

        assert source =~ ~s{cyfr.invoke("c:local.my-component", "run", }, file
        assert source =~ "cyfr.ready()", file
      end

      react =
        Arca.Test.UnitFixtures.unit_file!(ctx, tincture_base(ctx, "sdk-react"), "src/App.tsx")

      for member <- ~w(invoke action stream open close title ready credential),
          do: assert(react =~ ~r/^\s+#{member}\(/m, "App.tsx declares no cyfr.#{member}")
    end
  end

  # Every app word in a page's visible copy: its text with the tags, and
  # so their attributes, taken out.
  defp app_words(page) do
    copy = Regex.replace(~r/<[^>]*>/, page, " ")
    ~r/\bapps?\b/i |> Regex.scan(copy) |> List.flatten()
  end
end
