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
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    ctx = Sanctum.TestContext.local()

    on_exit(fn ->
      File.rm_rf!(test_dir)
    end)

    {:ok, ctx: ctx}
  end

  # ============================================================================
  # Validation
  # ============================================================================

  describe "name validation" do
    test "rejects invalid names", %{ctx: ctx} do
      assert {:error, msg} = Scaffold.create(ctx, "My-Api", "r", "0.1.0")
      assert msg =~ "Invalid entry name"

      assert {:error, msg} = Scaffold.create(ctx, "-bad", "r", "0.1.0")
      assert msg =~ "Invalid entry name"

      assert {:error, msg} = Scaffold.create(ctx, "bad-", "r", "0.1.0")
      assert msg =~ "Invalid entry name"

      assert {:error, msg} = Scaffold.create(ctx, "has space", "r", "0.1.0")
      assert msg =~ "Invalid entry name"

      assert {:error, msg} = Scaffold.create(ctx, nil, "r", "0.1.0")
      assert msg =~ "name"
    end

    test "accepts valid names", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "my-api", "r", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "a", "r", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "my-api-v2", "r", "0.1.0")
    end
  end

  describe "kind validation" do
    test "refuses anything but an entry's kind letter", %{ctx: ctx} do
      for kind <- ["plugin", "reagent", "tincture", "entry", "s", "R"] do
        assert {:error, msg} = Scaffold.create(ctx, "test", kind, "0.1.0")
        assert msg == "an entry's kind is r for a reagent or t for a tincture, not #{kind}"
      end

      assert {:error, "Missing required argument: kind"} =
               Scaffold.create(ctx, "test", nil, "0.1.0")
    end

    test "scaffolds a reagent and a tincture", %{ctx: ctx} do
      assert {:ok, %{reference: "r:local.test-r:0.1.0"}} =
               Scaffold.create(ctx, "test-r", "r", "0.1.0")

      assert {:ok, %{reference: "t:local.test-t:0.1.0"}} =
               Scaffold.create(ctx, "test-t", "t", "0.1.0")
    end
  end

  describe "version validation" do
    test "rejects invalid versions", %{ctx: ctx} do
      assert {:error, msg} = Scaffold.create(ctx, "test", "r", "not-a-version")
      assert msg =~ "Invalid version"

      assert {:error, msg} = Scaffold.create(ctx, "test", "r", nil)
      assert msg =~ "version"
    end

    test "accepts valid semver", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "test", "r", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "test2", "r", "1.2.3")
    end
  end

  # ============================================================================
  # Duplicate Prevention
  # ============================================================================

  describe "duplicate prevention" do
    test "rejects scaffold when the entry already exists", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "existing", "r", "0.1.0")
      assert {:error, {:conflict, msg}} = Scaffold.create(ctx, "existing", "r", "0.1.0")

      assert msg ==
               "There are already files for r:local.existing:0.1.0, so nothing was made. " <>
                 "Files are not a build: inspect the entry to see whether it is built."
    end

    test "allows same name with different version", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "my-entry", "r", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "my-entry", "r", "0.2.0")
    end

    # A reagent and a tincture may share a name: the kind is part of the key.
    test "allows the same name and version of the other kind", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "my-comp2", "r", "0.1.0")
      assert {:ok, _} = Scaffold.create(ctx, "my-comp2", "t", "0.1.0")
    end

    test "a version the seed ships refuses with the bundled explanation", %{ctx: ctx} do
      seed = Path.join(System.tmp_dir!(), "scaffold_seed_#{System.unique_integer([:positive])}")
      shipped = Path.join(seed, "entries/local/r/shipped-tool/1.0.0")
      File.mkdir_p!(shipped)
      File.write!(Path.join(shipped, "cyfr-manifest.json"), ~s({"version":"1.0.0"}))

      prev_seed = Application.fetch_env!(:arca, :seed_path)
      Application.put_env(:arca, :seed_path, seed)

      on_exit(fn ->
        Application.put_env(:arca, :seed_path, prev_seed)
        File.rm_rf!(seed)
      end)

      assert {:error, msg} = Scaffold.create(ctx, "shipped-tool", "r", "1.0.0")
      assert msg =~ "bundled with the server"

      # A version the seed does not ship scaffolds normally.
      assert {:ok, _} = Scaffold.create(ctx, "shipped-tool", "r", "2.0.0")
    end

    test "the manifest lands last, so a crashed scaffold never reads complete", %{ctx: ctx} do
      assert {:ok, %{files: files}} = Scaffold.create(ctx, "ordered", "r", "0.1.0")
      assert List.last(files) |> Path.basename() == Compendium.EntryPath.manifest_name()
    end

    test "what scaffold writes, media discovery finds", %{ctx: ctx} do
      # The `public/media/` convention has one spelling
      # (Compendium.Tincture); the scaffolder's placeholders must land
      # exactly where discovery probes.
      assert {:ok, _} = Scaffold.create(ctx, "branded", "t", "0.1.0")

      version_segs =
        Compendium.EntryPath.version_dir(
          "t",
          Compendium.EntryPath.default_publisher(),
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

  describe "scaffold for a reagent" do
    test "entry.create's answer tells Aqua it writes the new reagent's manifest with source",
         %{ctx: ctx} do
      args = %{"kind" => "r", "name" => "weather-api"}
      assert {:ok, call} = Aqua.Loop.Binding.resolve("entry.create", args)
      result = Compendium.Provider.handle("entry", ctx, Map.put(args, "action", "create"))
      assert {:ok, %{files: files}} = result
      path = Enum.find(files, &String.ends_with?(&1, "cyfr-manifest.json"))

      assert {:ok, _} =
               Compendium.Providers.Source.handle("source", ctx, %{
                 "action" => "write",
                 "path" => path,
                 "content" => ~s({"description":"landed"})
               })

      assert %{text: text, is_error: false} = Aqua.Loop.Binding.render(call, result)
      refute text =~ "never changes it"

      assert text =~
               "written like any other file of the entry; Aqua writes it with its source tool"
    end

    test "creates the one reagent template", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "weather-api", "r", "0.1.0")
      assert result.status == "created"
      assert result.reference == "r:local.weather-api:0.1.0"
      assert is_list(result.files)

      assert Enum.any?(
               result.next_steps,
               &(&1 =~
                   "cyfr-manifest.json, written like any other file of the entry; Aqua writes " <>
                     "it with its source tool")
             )

      refute Enum.any?(result.next_steps, &(&1 =~ "never changes it"))
      refute Enum.any?(result.next_steps, &(&1 =~ "Edit cyfr-manifest.json"))

      base = ["entries", "local", "r", "weather-api", "0.1.0"]

      host_wit =
        for {segments, _content} <- Prima.WIT.files(),
            do: Path.join(["src", "wit" | Prima.WIT.deps_dir()] ++ segments)

      assert Enum.sort(result.files) ==
               Enum.sort(
                 for rel <-
                       [
                         "cyfr-manifest.json",
                         "src/Cargo.toml",
                         "src/wit/world.wit",
                         "src/src/lib.rs"
                       ] ++ host_wit,
                     do: Path.join(base ++ [rel])
               )

      # The manifest: what the reagent is, and nothing it reaches yet.
      manifest_json = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")

      assert Jason.decode!(manifest_json) == %{
               "name" => "weather-api",
               "version" => "0.1.0",
               "publisher" => "local",
               "description" => "TODO: Describe your reagent",
               "dependencies" => %{"static" => []}
             }

      assert {:ok, "r"} = Prima.Manifest.kind(Jason.decode!(manifest_json))

      # The one Cargo.toml, CYFR's WIT as the crate's dependency, and a
      # world of its own that includes CYFR's and exports a plain-named
      # interface.
      cargo = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/Cargo.toml")
      assert cargo == Prima.CargoToml.template()

      for {segments, content} <- Prima.WIT.files() do
        path = Path.join(["src", "wit" | Prima.WIT.deps_dir()] ++ segments)
        assert Arca.Test.UnitFixtures.unit_file!(ctx, base, path) == content
      end

      world = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/wit/world.wit")
      assert world =~ "world reagent {"
      assert world =~ "include #{Prima.WIT.world()};"
      assert world =~ "export api: interface {"
      assert world =~ "greet: func(name: string) -> string;"

      lib_rs = Arca.Test.UnitFixtures.unit_file!(ctx, base, "src/src/lib.rs")
      assert lib_rs =~ ~s(world: "reagent")
      assert lib_rs =~ "use exports::api::Guest;"
      assert lib_rs =~ "fn greet(name: String) -> String"
      refute lib_rs =~ "serde_json::from_str"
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
           "cyfr:host/http",
           "control plane"
         ]},
        {Enum.join(result.next_steps, "\n"),
         [
           "api_key:<provider>",
           "fields",
           "hosts",
           "attach",
           "connection",
           "cyfr:host/http",
           "control plane"
         ]}
      ]

      missing =
        for {{text, terms}, output} <- Enum.zip(guidance, [:source, :next_steps]),
            term <- terms,
            not String.contains?(text, term),
            do: {output, term}

      assert missing == [], "the reagent's scaffold lacks attachment guidance"
    end

    # Each step names where the files are and a command and a tool call
    # that exist; a compile registers, so no register step follows it.
    test "the next steps name where to edit and the real compile", %{ctx: ctx} do
      assert {:ok, result} = Scaffold.create(ctx, "steps-transform", "r", "0.1.0")

      assert [
               "The files are under entries/local/r/steps-transform/0.1.0/ in the " <>
                 "athanor's storage: edit them on the console's Files page or at a terminal with " <>
                 "cyfr call file; Aqua edits them with its source tool",
               "Describe what the reagent exports in src/wit/world.wit — each function's doc " <>
                 "comment is the description its callers read — and implement it in " <>
                 "src/src/lib.rs",
               _manifest,
               _attach,
               "Compile: cyfr build compile r:local.steps-transform:0.1.0, or the build " <>
                 "tool's compile action with reference 'r:local.steps-transform:0.1.0'; " <>
                 "a compile registers what it built"
             ] = result.next_steps
    end
  end

  # ============================================================================
  # React Tincture Scaffold
  # ============================================================================

  describe "scaffold for tincture with react template" do
    test "creates React project files", %{ctx: ctx} do
      assert {:ok, result} =
               Scaffold.create(ctx, "test-dash", "t", "0.1.0", template: "react")

      assert result.status == "created"
      assert result.reference == "t:local.test-dash:0.1.0"

      base = ["entries", "local", "t", "test-dash", "0.1.0"]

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
               Scaffold.create(ctx, "build-dash", "t", "0.1.0", template: "react")

      base = ["entries", "local", "t", "build-dash", "0.1.0"]

      raw = Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json")
      {:ok, manifest} = Jason.decode(raw)

      refute Map.has_key?(manifest, "type")
      assert {:ok, "t"} = Prima.Manifest.kind(manifest)
      assert get_in(manifest, ["tincture", "build", "tool"]) == "vite"
      assert get_in(manifest, ["tincture", "entry"]) == "dist/index.html"
    end

    test "a tincture's manifest describes it in a person's words, with nothing left to fill in",
         %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "said-dash", "t", "0.1.0")
      base = ["entries", "local", "t", "said-dash", "0.1.0"]

      manifest =
        Jason.decode!(Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json"))

      assert manifest["description"] == "A tincture made in CYFR."
    end

    test "a vanilla tincture's first page speaks of a tincture", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "said-page", "t", "0.1.0")
      base = ["entries", "local", "t", "said-page", "0.1.0"]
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
        assert {:ok, _} = Scaffold.create(ctx, name, "t", "0.1.0", template: template)

        base = ["entries", "local", "t", name, "0.1.0"]

        manifest =
          Jason.decode!(Arca.Test.UnitFixtures.unit_file!(ctx, base, "cyfr-manifest.json"))

        assert %{"entry" => _, "icon" => "palette"} = block = manifest["tincture"]
        refute Map.has_key?(block, "window"), template
        assert :ok = Prima.Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1)
      end
    end

    test "package.json has correct dependencies", %{ctx: ctx} do
      assert {:ok, _} =
               Scaffold.create(ctx, "pkg-dash", "t", "0.1.0", template: "react")

      base = ["entries", "local", "t", "pkg-dash", "0.1.0"]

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
      assert {:ok, _} = Scaffold.create(ctx, "ts-dash", "t", "0.1.0", template: "react")
      tsconfig = read_json(ctx, tincture_base(ctx, "ts-dash"), "tsconfig.json")

      assert %{"noEmit" => true, "tsBuildInfoFile" => "./node_modules/.tmp/" <> _} =
               tsconfig["compilerOptions"]

      assert tsconfig["include"] == ["src"]

      assert read_json(ctx, tincture_base(ctx, "ts-dash"), "package.json")["scripts"]["build"] ==
               "tsc -b && vite build"
    end

    test "the template's own files are the ones every React scaffold ships", %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "own-dash", "t", "0.1.0", template: "react")
      own = Scaffold.template_files("own-dash", "react")

      assert Enum.sort(Map.keys(own)) ==
               ~w(package-lock.json package.json src/cards.js tsconfig.json vite.config.ts)

      for {path, content} <- own do
        assert Arca.Test.UnitFixtures.unit_file!(ctx, tincture_base(ctx, "own-dash"), path) ==
                 content,
               path
      end
    end

    test "vite config uses relative base path", %{ctx: ctx} do
      assert {:ok, _} =
               Scaffold.create(ctx, "vite-dash", "t", "0.1.0", template: "react")

      base = ["entries", "local", "t", "vite-dash", "0.1.0"]

      config = Arca.Test.UnitFixtures.unit_file!(ctx, base, "vite.config.ts")
      assert config =~ ~s(base: "./")
    end

    test "next steps reference build.compile", %{ctx: ctx} do
      assert {:ok, result} =
               Scaffold.create(ctx, "steps-dash", "t", "0.1.0", template: "react")

      assert Enum.any?(result.next_steps, &(&1 =~ "cyfr build compile t:local.steps-dash"))
      assert Enum.any?(result.next_steps, &(&1 =~ "src/App.tsx"))
    end
  end

  # ============================================================================
  # Vite Tincture Scaffold, and the lockfiles of the built templates
  # ============================================================================

  defp tincture_base(_ctx, name), do: ["entries", "local", "t", name, "0.1.0"]

  defp read_json(ctx, base, file),
    do: Arca.Test.UnitFixtures.unit_file!(ctx, base, file) |> Jason.decode!()

  describe "scaffold for tincture with vite template" do
    test "creates a Vite project that builds into dist/", %{ctx: ctx} do
      assert {:ok, result} =
               Scaffold.create(ctx, "vite-app", "t", "0.1.0", template: "vite")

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
      assert Enum.any?(result.next_steps, &(&1 =~ "cyfr build compile t:local."))
      assert Enum.any?(result.next_steps, &(&1 =~ "package-lock.json"))
    end

    test "every template the frame's rules list scaffolds, with the entry and build they name",
         %{ctx: ctx} do
      for template <- Compendium.tincture_templates() do
        name = "every-" <> template.name
        assert {:ok, _} = Scaffold.create(ctx, name, "t", "0.1.0", template: template.name)

        tincture = read_json(ctx, tincture_base(ctx, name), "cyfr-manifest.json")["tincture"]
        assert tincture["entry"] == template.entry
        assert get_in(tincture, ["build", "tool"]) == template.build
      end
    end

    test "a template the rules do not list is refused, naming the ones they do", %{ctx: ctx} do
      assert {:error, message} =
               Scaffold.create(ctx, "odd", "t", "0.1.0", template: "svelte")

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
        assert {:ok, _} = Scaffold.create(ctx, name, "t", "0.1.0", template: template)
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
      assert {:ok, _} = Scaffold.create(ctx, "only-vite", "t", "0.1.0", template: "vite")
      assert {:ok, _} = Scaffold.create(ctx, "with-react", "t", "0.1.0", template: "react")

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
      assert {:ok, result} = Scaffold.create(ctx, "vanilla", "t", "0.1.0")
      assert result.status == "created"

      base = ["entries", "local", "t", "vanilla", "0.1.0"]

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

      # Nothing to compile or register: the scaffold's write registers it.
      assert List.last(result.next_steps) ==
               "Nothing to compile or register: a vanilla tincture is registered as it is " <>
                 "written, and so is each change of its files under entries/ as it lands"
    end

    # The frame draws nothing beneath a tincture, so a page that paints no
    # background shows its text over whatever the screen shows behind it.
    test "each template's stylesheet paints its own background beneath its text",
         %{ctx: ctx} do
      for {name, opts, sheet} <- [
            {"plain-look", [], ["style.css"]},
            {"react-look", [template: "react"], ["src", "index.css"]},
            {"vite-look", [template: "vite"], ["src", "style.css"]}
          ] do
        assert {:ok, _} = Scaffold.create(ctx, name, "t", "0.1.0", opts)
        base = ["entries", "local", "t", name, "0.1.0"]
        css = Arca.Test.UnitFixtures.unit_file!(ctx, base, Path.join(sheet))

        # The look's own ink on its ground, light and dark as the system is
        # set (look_test.exs holds the pair's contrast).
        assert css =~ "color-scheme: light dark"
        page = File.read!(Path.expand("../../assets/css/app.css", __DIR__))

        role = fn name ->
          Regex.run(~r/--color-#{name}: (light-dark\([^;]*\));/, page) |> List.last()
        end

        assert [_, body] = Regex.run(~r/^body \{([^}]*)\}/m, css)
        assert body =~ "color: #{role.("text-primary")};"
        assert body =~ "background: #{role.("surface-base")};"
      end
    end
  end

  describe "athanor-scoped scaffold" do
    test "creates scaffold under the context's athanor", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_scaffold"}

      assert {:ok, result} = Scaffold.create(ctx_other, "other-tool", "r", "0.1.0")
      assert result.status == "created"

      base = ["entries", "local", "r", "other-tool", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx_other, base, "cyfr-manifest.json")
      assert Arca.Test.UnitFixtures.unit_exists?(ctx_other, base, "src/Cargo.toml")
      refute Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
    end

    test "the test context scaffolds under its own athanor", %{ctx: ctx} do
      assert ctx.athanor_id == Sanctum.TestContext.athanor_id()

      assert {:ok, _} = Scaffold.create(ctx, "flat-tool", "r", "0.1.0")

      base = ["entries", "local", "r", "flat-tool", "0.1.0"]

      assert Arca.Test.UnitFixtures.unit_exists?(ctx, base, "cyfr-manifest.json")
    end

    test "detects duplicate within an athanor", %{ctx: ctx} do
      ctx_other = %{ctx | athanor_id: "ath_dup"}

      assert {:ok, _} = Scaffold.create(ctx_other, "dup-check", "r", "0.1.0")
      assert {:error, {:conflict, msg}} = Scaffold.create(ctx_other, "dup-check", "r", "0.1.0")
      assert msg =~ "There are already files for r:local.dup-check:0.1.0"
    end
  end

  describe "the card pieces" do
    test "a new vanilla canvas and a new React one each hold them, drawing Prima.Card's kinds",
         %{ctx: ctx} do
      kinds = "export const KINDS = " <> Jason.encode!(Prima.Card.kinds()) <> "\n"

      for {template, path} <- [{"vanilla", "cards.js"}, {"react", "src/cards.js"}] do
        name = "cards-#{template}"
        opts = if template == "vanilla", do: [], else: [template: template]
        assert {:ok, _} = Scaffold.create(ctx, name, "t", "0.1.0", opts)

        pieces = Arca.Test.UnitFixtures.unit_file!(ctx, tincture_base(ctx, name), path)
        assert %{^path => ^pieces} = Scaffold.template_files(name, template)
        assert String.contains?(pieces, kinds), template
        refute String.contains?(pieces, "__KINDS__"), template

        for call <- [
              "cyfr.card(",
              "cyfr.show(",
              "export function fold(",
              "export function drawCard("
            ],
            do: assert(String.contains?(pieces, call), "#{template} #{call}")
      end

      # The template's own files are the vanilla one's pieces alone, and the
      # same text in both.
      assert Scaffold.template_files("cards-vanilla", "vanilla") == %{
               "cards.js" => Scaffold.template_files("cards-react", "react")["src/cards.js"]
             }
    end

    test "a React canvas's sources may import them, since its TypeScript takes JavaScript",
         %{ctx: ctx} do
      assert {:ok, _} = Scaffold.create(ctx, "cards-ts", "t", "0.1.0", template: "react")
      tsconfig = read_json(ctx, tincture_base(ctx, "cards-ts"), "tsconfig.json")
      assert tsconfig["compilerOptions"]["allowJs"] == true
    end
  end

  describe "every tincture template speaks the shipped SDK" do
    test "the app source calls the SDK as it ships", %{ctx: ctx} do
      for {template, file} <- [{nil, "app.js"}, {"vite", "src/main.js"}, {"react", "src/App.tsx"}] do
        name = "sdk-#{template || "vanilla"}"
        opts = if template, do: [template: template], else: []
        assert {:ok, _} = Scaffold.create(ctx, name, "t", "0.1.0", opts)

        source = Arca.Test.UnitFixtures.unit_file!(ctx, tincture_base(ctx, name), file)

        assert source =~ ~s{cyfr.invoke("r:local.my-reagent", "api#greet", }, file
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
