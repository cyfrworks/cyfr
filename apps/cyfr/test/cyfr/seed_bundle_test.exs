# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.SeedBundleTest do
  @moduledoc """
  What the seed ships: the entries under `seed/entries`, each tincture
  at its one version, and Aqua's soul and scrolls, which speak of
  reagents and tinctures by their references. Tests read the tree; they
  do not keep a list of their own.
  """

  use ExUnit.Case, async: true

  alias Cyfr.Test.SeedBundle

  @entries Path.expand("../../../../seed/entries", __DIR__)
  @aqua Path.expand("../../../../seed/aqua", __DIR__)

  test "no shipped manifest declares flows, and each passes the manifest validator" do
    manifests = Path.join(@entries, "local/*/*/*/cyfr-manifest.json")
    paths = Prima.Test.SourceTree.files!(manifests)
    assert paths != []

    for path <- paths do
      rel = Path.relative_to(Path.dirname(path), @entries)
      manifest = path |> File.read!() |> Jason.decode!()
      refute Map.has_key?(manifest["caps"] || %{}, "flows"), rel
      assert {rel, Prima.Manifest.validate(manifest, fn _ -> true end)} == {rel, :ok}
    end
  end

  test "local_unit! takes the newest shipped version of a named reagent, by its kind's letter" do
    files = SeedBundle.local_unit!("r", "files")
    assert files.kind == "r"
    assert files.ref == "r:local.files"
    assert files.rel == "local/r/files/#{files.version}"
    assert Prima.Manifest.kind(files.manifest) == {:ok, "r"}
    assert_raise RuntimeError, fn -> SeedBundle.local_unit!("t", "files") end
  end

  test "the shipped canvas is 0.7.0 on the react template, the default layout's, and the publish check accepts it" do
    canvas = SeedBundle.local_unit!("t", "canvas")
    assert canvas.kind == "t"
    assert canvas.ref == "t:local.canvas"
    assert canvas.version == "0.7.0"
    assert Prima.Manifest.kind(canvas.manifest) == {:ok, "t"}

    # The seed ships its one version.
    dir = Path.join(@entries, canvas.rel)
    assert dir |> Path.dirname() |> File.ls!() == [canvas.version]

    # The default layout's one canvas, with nothing placed over it.
    assert [%{id: "main", tincture: ref, postures: postures}] = Prima.Layout.default().canvases
    assert ref == canvas.ref
    assert postures == %{}

    assert Prima.Manifest.validate(canvas.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(canvas.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert declaration.frame.background == false
    assert declaration.frame.capabilities == []

    # The react template's page: the build's entry, built by Vite from the
    # lockfile it ships.
    react = Enum.find(Compendium.tincture_templates(), &(&1.name == "react"))
    assert canvas.manifest["tincture"]["entry"] == react.entry
    assert canvas.manifest["tincture"]["build"] == %{"tool" => react.build}
    assert Compendium.tincture_entry(canvas.manifest) == {:ok, "dist/index.html"}
    assert Compendium.tincture_lockfile_required?(canvas.manifest)

    # It reads the athanor's runs, schedules and schedule runs and how the
    # CYFR stands, names no feed, and declares nothing else: no action and
    # no connect origin.
    assert declaration.actions == []

    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [
             {"runs.changes", nil},
             {"schedules.changes", nil},
             {"schedule_runs.changes", nil},
             {"system.changes", nil}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) == :ok

    # It pauses and resumes a schedule, picked from the schedules it reads,
    # runs a failed run again, picked from the runs, keeps each section's on
    # and off in its preferences, and declares the current look in its
    # chrome, read as publish reads it.
    pick = %Prima.Manifest.Tincture.Pick{
      stream: "schedules.changes",
      field: "/schedule_id",
      arg: "schedule_id"
    }

    assert [
             %{id: "pause-schedule", operation: "schedule.pause", args: %{}, pick: ^pick},
             %{id: "resume-schedule", operation: "schedule.resume", args: %{}, pick: ^pick},
             %{id: "retry-run"}
           ] = declaration.desktop.controls

    assert retries?(declaration)

    assert declaration.desktop.prefs == %{
             widgets: Map.new(~w(attention runs tinctures schedules), &{&1, %{}}),
             desktop: %{
               "hide_aqua_setup" => %{"type" => "boolean"},
               "hide_desktops" => %{"type" => "boolean"}
             }
           }

    assert declaration.desktop.chrome == "chrome.css"

    assert {:ok, tokens} =
             Compendium.tincture_check_chrome(declaration, &File.read(Path.join(dir, &1)))

    assert tokens == %{
             "fonts" => [],
             "radius" => 12,
             "border" => 1,
             "edge" => 8,
             "title-height" => 34,
             "controls" => "right",
             "title-align" => "left",
             "glyphs" => "plain",
             "font" => "system"
           }

    for key <- ~w(actions connect),
        do: refute(Map.has_key?(canvas.manifest["tincture"], key), key)

    refute Map.has_key?(canvas.manifest, "caps")
    refute Map.has_key?(canvas.manifest, "dependencies")

    # The check a registry runs before it installs a tincture: the entry,
    # the declaration and its streams, the served types and the lockfile.
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    # Its sources with the lockfile beside its package manifest and its
    # preview picture, and the build's page, its assets, the notices of the
    # packages it bundles and the copy of public/ Vite makes: no build
    # debris.
    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    {built, sources} = Enum.split_with(files, &String.starts_with?(&1, "dist/"))

    assert Enum.sort(sources) ==
             ~w(chrome.css cyfr-manifest.json index.html package-lock.json package.json
                public/media/preview-1.svg src/Canvas.tsx src/cyfr.d.ts src/index.css src/main.tsx
                src/model.ts tsconfig.json vite.config.ts)

    assert {[_js], [_css]} =
             built
             |> Enum.filter(&(&1 =~ ~r{\Adist/assets/index-[A-Za-z0-9_-]+\.(js|css)\z}))
             |> Enum.split_with(&String.ends_with?(&1, ".js"))

    assert length(built) == 5
    assert "dist/index.html" in built
    assert "dist/third-party-notices.json" in built
    assert "dist/media/preview-1.svg" in built
  end

  # A desktop's Retry: `execution.retry`, picked from the runs it reads at
  # the run's id, as the guide spells it.
  defp retries?(declaration) do
    pick = %Prima.Manifest.Tincture.Pick{
      stream: "runs.changes",
      field: "/execution_id",
      arg: "execution_id"
    }

    match?(
      [%{id: "retry-run", label: "Retry", operation: "execution.retry", args: %{}, pick: ^pick}],
      Enum.filter(declaration.desktop.controls, &(&1.operation == "execution.retry"))
    )
  end

  # Each shipped desktop and its one version.
  @desktops [
    {"canvas", "0.7.0"},
    {"line", "0.4.0"},
    {"night", "0.4.0"},
    {"road", "0.4.0"},
    {"street", "0.4.0"},
    {"switchboard", "0.4.0"}
  ]

  # A shipped version is immutable, so a desktop changed ships as a new
  # version and the one before retires whole: each desktop ships its
  # newest alone.
  test "each shipped desktop ships its one version" do
    for {name, now} <- @desktops do
      unit = SeedBundle.local_unit!("t", name)
      assert unit.version == now, name
      assert Path.join(@entries, "local/t/#{name}") |> File.ls!() == [now], name
    end
  end

  # The picker shows a version's previews from public/media/
  # (Compendium.Tincture.media/2): each desktop's newest version carries
  # one, a vector picture that draws itself, with no script, no embedded
  # document and nothing it loads.
  test "each shipped desktop's newest version carries its preview picture" do
    for {name, now} <- @desktops do
      path = Path.join(@entries, "local/t/#{name}/#{now}/public/media/preview-1.svg")
      assert File.regular?(path), path
      svg = File.read!(path)
      assert byte_size(svg) < 100_000, path
      assert svg =~ ~r/\A<svg [^>]*viewBox="0 0 1600 900"/, path
      refute svg =~ ~r/<script|<foreignObject|<image|\son[a-z]+=|href="(?!#)|url\((?!#)/i, path
    end
  end

  test "the line desktop is 0.4.0 on the vanilla template, and the publish check accepts it" do
    line = SeedBundle.local_unit!("t", "line")
    assert line.ref == "t:local.line"
    assert line.version == "0.4.0"
    dir = Path.join(@entries, line.rel)

    assert Prima.Manifest.validate(line.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(line.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert Compendium.tincture_entry(line.manifest) == {:ok, "index.html"}
    refute Compendium.tincture_lockfile_required?(line.manifest)

    # What its widgets read, the feeds it names among them, all open at
    # once on the frame's one stream connection.
    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [
             {"attention.changes", nil},
             {"runs.changes", nil},
             {"schedules.changes", nil},
             {"schedule_runs.changes", nil},
             {"activity.changes", nil},
             {"threads.changes", nil},
             {"entries.changes", nil},
             {"vault.changes", nil},
             {"files.changes", nil},
             {"system.changes", nil},
             {"feed.results", "weather"},
             {"feed.results", "vpn"}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) == :ok

    assert Enum.map(declaration.desktop.controls, & &1.operation) ==
             ~w(schedule.pause schedule.resume execution.retry)

    assert retries?(declaration)

    # Every widget but the queue keeps where it stands and, per screen
    # size, whether it is on.
    assert Map.keys(declaration.desktop.prefs.widgets) |> Enum.sort() ==
             ~w(day queue schedules system threads tinctures today vault vpn weather)

    # Its chrome: both modes' colours, its own font shipped as WOFF2.
    assert {:ok, tokens} =
             Compendium.tincture_check_chrome(declaration, &File.read(Path.join(dir, &1)))

    assert %{"radius" => 10, "title-height" => 40, "controls" => "right", "glyphs" => "plain"} =
             tokens

    assert [_font] = tokens["fonts"]
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    assert Enum.sort(files) ==
             ~w(app.js chrome.css cyfr-manifest.json fonts/geist-latin.woff2 index.html
                public/media/preview-1.svg style.css)
  end

  test "the shipped night desktop is a vanilla page that reads what it declares and passes the publish check" do
    night = SeedBundle.local_unit!("t", "night")
    assert night.ref == "t:local.night"
    dir = Path.join(@entries, night.rel)

    assert Prima.Manifest.validate(night.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(night.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)

    # The vanilla template's page: index.html, no build and no lockfile.
    assert Compendium.tincture_entry(night.manifest) == {:ok, "index.html"}
    refute Compendium.tincture_lockfile_required?(night.manifest)

    # It reads what waits, the threads, runs, schedules, crew, entries,
    # vault, files and how CYFR stands, and two feeds by name; it pauses and
    # resumes the schedules it reads and runs a failed run again.
    assert night.version == "0.4.0"
    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) == :ok
    assert declaration.desktop.feeds == ["weather", "vpn"]

    assert declaration.desktop.data ==
             ~w(attention.changes threads.changes runs.changes schedules.changes activity.changes
                entries.changes vault.changes files.changes system.changes)

    assert Enum.map(declaration.desktop.controls, &{&1.id, &1.operation}) == [
             {"pause-schedule", "schedule.pause"},
             {"resume-schedule", "schedule.resume"},
             {"retry-run", "execution.retry"}
           ]

    assert retries?(declaration)

    # Each part of the street is a widget the person turns off or moves.
    assert declaration.desktop.prefs.widgets |> Map.keys() |> Enum.sort() ==
             Enum.sort(~w(threads board weather crew vpn vault cyfr tinctures files))

    assert {:ok, tokens} =
             Compendium.tincture_check_chrome(declaration, &File.read(Path.join(dir, &1)))

    assert tokens["font"] == "Tilt Neon"
    assert tokens["glyphs"] == "round"

    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: {Path.relative_to(path, dir), File.stat!(path).size}

    assert {:ok, _size} = Compendium.Tincture.check_version(night.manifest, files)

    assert files |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             ~w(chrome.css cyfr-manifest.json fonts/doto-latin.woff2 fonts/tilt-neon-latin.woff2
                index.html model.js public/media/preview-1.svg scene.js shelf.svg street.js
                styles.css)

    # Its page loads its own files alone and reads nothing but its streams.
    for name <- ~w(index.html model.js scene.js street.js styles.css) do
      source = File.read!(Path.join(dir, name))
      refute source =~ ~r{https?://(?!www\.w3\.org/2000/svg)}, name
      refute source =~ ~r/\b(fetch|XMLHttpRequest|WebSocket|localStorage)\b/, name
    end

    for key <- ~w(actions connect streams),
        do: refute(Map.has_key?(night.manifest["tincture"], key), key)

    refute Map.has_key?(night.manifest, "caps")
    refute Map.has_key?(night.manifest, "dependencies")
  end

  test "the road desktop is 0.4.0 on the vanilla template, and the publish check accepts it" do
    road = SeedBundle.local_unit!("t", "road")
    assert road.ref == "t:local.road"
    assert road.version == "0.4.0"
    dir = Path.join(@entries, road.rel)

    assert Prima.Manifest.validate(road.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(road.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert Compendium.tincture_entry(road.manifest) == {:ok, "index.html"}
    refute Compendium.tincture_lockfile_required?(road.manifest)

    # What its parts read, the two feeds among them, all open at once on the
    # frame's one stream connection.
    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [
             {"attention.changes", nil},
             {"schedules.changes", nil},
             {"schedule_runs.changes", nil},
             {"runs.changes", nil},
             {"threads.changes", nil},
             {"activity.changes", nil},
             {"entries.changes", nil},
             {"vault.changes", nil},
             {"files.changes", nil},
             {"system.changes", nil},
             {"feed.results", "weather"},
             {"feed.results", "vpn"}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) == :ok

    # It pauses and resumes a schedule, picked from the schedules it reads,
    # and runs a failed firing's run again, picked from the runs.
    pick = %Prima.Manifest.Tincture.Pick{
      stream: "schedules.changes",
      field: "/schedule_id",
      arg: "schedule_id"
    }

    assert [
             %{id: "pause-schedule", operation: "schedule.pause", args: %{}, pick: ^pick},
             %{id: "resume-schedule", operation: "schedule.resume", args: %{}, pick: ^pick},
             %{id: "retry-run"}
           ] = declaration.desktop.controls

    assert retries?(declaration)

    # Every part keeps whether it is on; the street's parts keep their
    # order, and the windmill its unit.
    assert Map.keys(declaration.desktop.prefs.widgets) |> Enum.sort() ==
             ~w(activity attention files schedules system threads tinctures vault vpn weather)

    # Its chrome: both modes' colours, the village's pixel face shipped as
    # WOFF2, its paving and tiles as textures.
    assert {:ok, tokens} =
             Compendium.tincture_check_chrome(declaration, &File.read(Path.join(dir, &1)))

    assert %{
             "radius" => 0,
             "glyphs" => "pixel",
             "font" => "Road Pixel",
             "texture-title" => "azulejo.svg",
             "texture-shelf" => "calcada.svg",
             "light" => %{},
             "dark" => %{}
           } = tokens

    assert [%{"src" => "road-pixel.woff2"}] = tokens["fonts"]
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    assert Enum.sort(files) ==
             ~w(art.js azulejo.svg boot.js calcada.svg chrome.css cyfr-manifest.json font.js
                index.html list.js model.js public/media/preview-1.svg road-pixel.woff2 scene.js)
  end

  test "the switchboard desktop is 0.4.0 on the vanilla template, reads what it declares and passes the publish check" do
    board = SeedBundle.local_unit!("t", "switchboard")
    assert board.ref == "t:local.switchboard"
    assert board.version == "0.4.0"
    dir = Path.join(@entries, board.rel)

    assert Prima.Manifest.validate(board.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(board.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)

    # The vanilla template's page: index.html, no build and no lockfile.
    assert Compendium.tincture_entry(board.manifest) == {:ok, "index.html"}
    refute Compendium.tincture_lockfile_required?(board.manifest)

    # What its parts read, the weather and VPN feeds by name among them,
    # all open at once on the frame's one stream connection.
    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [
             {"attention.changes", nil},
             {"threads.changes", nil},
             {"entries.changes", nil},
             {"runs.changes", nil},
             {"schedules.changes", nil},
             {"vault.changes", nil},
             {"activity.changes", nil},
             {"files.changes", nil},
             {"system.changes", nil},
             {"feed.results", "weather"},
             {"feed.results", "vpn"}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) == :ok

    # Its levers pause and resume a schedule, picked from the schedules it
    # reads, and its ticket printer runs a failed run again.
    assert Enum.map(declaration.desktop.controls, &{&1.id, &1.operation}) == [
             {"pause-schedule", "schedule.pause"},
             {"resume-schedule", "schedule.resume"},
             {"retry-run", "execution.retry"}
           ]

    assert retries?(declaration)

    # Each part is a widget the person pulls, fits or moves.
    assert declaration.desktop.prefs.widgets |> Map.keys() |> Enum.sort() ==
             ~w(calls crew files reagents runs schedules threads tinctures vault vpn weather)

    assert {:ok, tokens} =
             Compendium.tincture_check_chrome(declaration, &File.read(Path.join(dir, &1)))

    assert %{"font" => "Saira Semi Condensed", "glyphs" => "square", "radius" => 4} = tokens
    assert [_font] = tokens["fonts"]
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    assert Enum.sort(files) ==
             ~w(board.js chrome.css cords.js cyfr-manifest.json fonts/doto-800.woff2
                fonts/michroma-400.woff2 fonts/saira-semi-condensed-500.woff2
                fonts/saira-semi-condensed-600.woff2 fonts/saira-semi-condensed-700.woff2
                index.html main.js model.js plain.js public/media/preview-1.svg style.css)

    # Its page loads its own files alone and reads nothing but its streams.
    for name <- ~w(index.html board.js cords.js main.js model.js plain.js style.css) do
      source = File.read!(Path.join(dir, name))
      refute source =~ ~r{https?://(?!www\.w3\.org/2000/svg)}, name
      refute source =~ ~r/\b(fetch|XMLHttpRequest|WebSocket|localStorage)\b/, name
    end

    for key <- ~w(actions connect streams),
        do: refute(Map.has_key?(board.manifest["tincture"], key), key)

    refute Map.has_key?(board.manifest, "caps")
    refute Map.has_key?(board.manifest, "dependencies")
  end

  test "the street desktop is 0.4.0 on the vanilla template, and the publish check accepts it" do
    street = SeedBundle.local_unit!("t", "street")
    assert street.ref == "t:local.street"
    assert street.version == "0.4.0"
    dir = Path.join(@entries, street.rel)

    assert Prima.Manifest.validate(street.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(street.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert Compendium.tincture_entry(street.manifest) == {:ok, "index.html"}
    refute Compendium.tincture_lockfile_required?(street.manifest)

    # What the street's parts read, the two feeds among them, all open at
    # once on the frame's one stream connection.
    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [
             {"attention.changes", nil},
             {"threads.changes", nil},
             {"runs.changes", nil},
             {"schedules.changes", nil},
             {"activity.changes", nil},
             {"files.changes", nil},
             {"entries.changes", nil},
             {"vault.changes", nil},
             {"system.changes", nil},
             {"feed.results", "weather"},
             {"feed.results", "vpn"}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert Compendium.tincture_check_desktop(declaration, Sanctum.Catalog.streams()) == :ok

    assert Enum.map(declaration.desktop.controls, & &1.operation) ==
             ~w(schedule.pause schedule.resume execution.retry)

    assert retries?(declaration)

    # The parts a person turns off, and the hill's order.
    assert Map.keys(declaration.desktop.prefs.widgets) |> Enum.sort() ==
             ~w(castle crew ferry files houses lamps sky stops tinctures vault waiting)

    # Its chrome: both modes' colours, the pixel face it ships as WOFF2.
    assert {:ok, tokens} =
             Compendium.tincture_check_chrome(declaration, &File.read(Path.join(dir, &1)))

    assert %{"radius" => 0, "title-height" => 34, "controls" => "right", "glyphs" => "pixel"} =
             tokens

    assert [_font] = tokens["fonts"]

    # The fonts it ships carry their licence in the manifest, since a
    # licence file is no served type.
    assert street.manifest["description"] =~
             "Pixelify Sans and Silkscreen, ship under the SIL Open Font License 1.1"

    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    assert Enum.sort(files) ==
             ~w(app.js assets/pixelify.woff2 assets/silkscreen.woff2 chrome.css chrome/shelf.svg
                chrome/title.svg cyfr-manifest.json index.html public/media/icon.svg
                public/media/preview-1.svg style.css)
  end

  test "the shipped vault declares only what a frame can complete, and passes the publish check" do
    vault = SeedBundle.local_unit!("t", "vault")
    assert vault.ref == "t:local.vault"

    assert Prima.Manifest.validate(vault.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(vault.manifest)

    # vault.status is its read; vault.create is the credential prompt's
    # write, which the shell honours only for a tincture that declares it.
    # Every other vault act needs an interactive session, which a frame
    # never is: those are the console's vault page's.
    assert Enum.sort(declaration.actions) == ~w(vault.create vault.status)
    assert declaration.streams == []
    assert declaration.frame.capabilities == []
    refute Map.has_key?(vault.manifest["tincture"], "connect")
    refute Map.has_key?(vault.manifest, "caps")
    refute Map.has_key?(vault.manifest, "dependencies")

    for operation <- declaration.actions do
      [tool, action] = String.split(operation, ".")
      assert {:ok, {_provider, definition}} = Sanctum.Catalog.lookup(tool)
      assert Map.has_key?(Sanctum.Annotations.actions_of(definition), action), operation
    end

    dir = Path.join(@entries, vault.rel)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: {Path.relative_to(path, dir), File.stat!(path).size}

    assert {:ok, _size} = Compendium.Tincture.check_version(vault.manifest, files)

    # The page reads names and standing, adds through the shell's prompt,
    # changes and removes nothing, and sets every text as text.
    script = File.read!(Path.join(dir, "vault.js"))
    refute script =~ "innerHTML"
    assert script =~ "cyfr.credential("

    for act <- ~w(vault.list vault.delete vault.rotate vault.revoke vault.rename vault.rebind),
        do: refute(script =~ act, "the page calls #{act}")

    page = File.read!(Path.join(dir, "index.html"))
    refute page =~ ~r/https?:\/\//
    assert page =~ "Entries are changed and removed on the console's vault page."
  end

  test "the artisan scroll names a tincture with its plain sentence, and tells Aqua never to name a tool or an operation to them" do
    scroll =
      File.read!(
        Path.expand("../../../../seed/aqua/scrolls/cyfr/skills/artisan/SKILL.md", __DIR__)
      )

    [_, description] = Regex.run(~r/^description: "([^"]*)"$/m, scroll)

    assert description =~ ~r/\btincture\b/
    refute description =~ ~r/\bapps?\b/i

    assert scroll =~
             "- To the person it is a tincture. The first time you name one to them, say what " <>
               "it is in this sentence: \"#{Prima.Glossary.sentence(:tincture)}\" Never name a " <>
               "tool or an operation to them."

    assert scroll =~
             "**If scaffold fails**, tell the person why in plain words, such as a version " <>
               "that already exists or a name already taken, never as a tool's or an " <>
               "operation's name, and stop"
  end

  # Aqua says each of CYFR's words to the person with its one plain
  # sentence (`Prima.Glossary`): the soul a scroll's, the canvas scroll a
  # canvas's and a tincture's.
  test "Aqua's soul and the canvas scroll carry the glossary's sentences" do
    seed = Path.expand("../../../../seed/aqua", __DIR__)
    soul = File.read!(Path.join(seed, "aqua.md"))
    canvas = File.read!(Path.join(seed, "scrolls/cyfr/skills/canvas/SKILL.md"))

    assert soul =~
             "The first time you name a scroll to the person, say what it is\nin this sentence: " <>
               "\"#{Prima.Glossary.sentence(:scroll)}\""

    assert canvas =~
             "The first time you name a canvas to the person, say what it is in this\nsentence: " <>
               "\"#{Prima.Glossary.sentence(:canvas)}\" And what a tincture is: " <>
               "\"#{Prima.Glossary.sentence(:tincture)}\""

    refute canvas =~ ~r/\bapps?\b(?!\.js)/
  end

  # The seed's Aqua tree, prose and all: the soul, its rules and every
  # shipped scroll.
  defp aqua_texts do
    @aqua
    |> Path.join("**/*.md")
    |> Prima.Test.SourceTree.files!()
    |> Map.new(&{Path.relative_to(&1, @aqua), File.read!(&1)})
  end

  # A reference written in the prose: a kind's letter, a publisher, a name
  # and perhaps a version (`r:local.files`, `t:local.weather:0.1.0`).
  @reference ~r/\b[a-z]:[a-z0-9][a-z0-9-]*(?:\.[a-z0-9-]+)+(?::[0-9][0-9A-Za-z.+-]*[0-9A-Za-z])?/

  # The kinds and the reference forms the switch retired: a word, and a
  # reference by a long kind word or a retired letter.
  @retired_word ~r/\b(catalysts?|formulas?|components?|component_ref)\b/i
  @retired_reference ~r/\b(catalyst|formula|reagent|tincture|c|f):[a-z0-9][a-z0-9-]*\./

  test "Aqua's soul and scrolls speak of reagents and tinctures, never of the kinds before them" do
    texts = aqua_texts()
    assert Map.has_key?(texts, "aqua.md")
    assert map_size(texts) > 8

    for {path, text} <- texts do
      refute text =~ @retired_word, path
      refute text =~ @retired_reference, path
      refute text =~ ~r/"(type|input|operation|params)": /, path
    end

    # The check finds each retired form planted (its positive control),
    # and passes the drift test's list markers (`<!-- tincture:sdk -->`).
    assert "a catalyst, the Formula" =~ @retired_word
    assert "`c:local.x`" =~ @retired_reference
    assert "tincture:local.canvas" =~ @retired_reference
    refute "<!-- tincture:sdk -->" =~ @retired_reference
  end

  test "every reference the soul and scrolls write is a reagent's or a tincture's, and parses" do
    refs =
      for {path, text} <- aqua_texts(),
          [ref] <- Regex.scan(@reference, text),
          do: {path, ref}

    assert length(refs) > 20

    for {path, ref} <- refs do
      assert {:ok, %Prima.ComponentRef{kind: kind}} = Prima.ComponentRef.parse(ref),
             "#{path}: #{ref}"

      assert kind in ["r", "t"], "#{path}: #{ref}"
    end

    kinds =
      refs |> Enum.map(fn {_path, ref} -> String.first(ref) end) |> Enum.uniq() |> Enum.sort()

    assert kinds == ["r", "t"]
  end

  # A run names its function and its arguments, and a setup form its
  # entry: the scrolls teach the calls as the tools take them.
  test "the scrolls run a reagent by function and args, and open setup by entry_ref" do
    texts = aqua_texts()

    runs =
      for {path, text} <- texts,
          [call] <- Regex.scan(~r/execution\(action: "run",[^)]*\)/s, text),
          do: {path, call}

    setups =
      for {path, text} <- texts,
          [call] <- Regex.scan(~r/request_setup\([^)]*\)/, text),
          do: {path, call}

    assert length(runs) >= 4
    assert length(setups) >= 4

    for {path, call} <- runs do
      assert call =~ "function: " and call =~ "args: ", "#{path}: #{call}"
      refute call =~ ~r/\b(input|type): /, "#{path}: #{call}"
    end

    for {path, call} <- setups,
        do: assert(call =~ ~r/\Arequest_setup\(entry_ref: "/, "#{path}: #{call}")

    # The soul is offered the entry tool, and the scrolls teach it.
    {:ok, soul} = Compendium.AquaAgent.parse("aqua", texts["aqua.md"])

    assert Enum.filter(soul.tools, &String.starts_with?(&1, "entry.")) ==
             ~w(entry.create entry.inspect entry.list entry.pull entry.search entry.setup_plan)

    for action <- ~w(create inspect list pull search setup_plan),
        do:
          assert(
            Enum.any?(texts, fn {_path, text} -> text =~ ~s|entry(action: "#{action}"| end),
            action
          )
  end

  # The person meets a reagent, an entry and the Compendium first in what
  # Aqua says, each with its one plain sentence (`Prima.Glossary`).
  test "the builder and capability-acquisition scrolls carry the glossary's sentences" do
    texts = aqua_texts()
    builder = texts["scrolls/cyfr/skills/builder/SKILL.md"]
    acquisition = texts["scrolls/cyfr/skills/capability-acquisition/SKILL.md"]

    for scroll <- [builder, acquisition] do
      assert scroll =~
               "To the person it is a reagent. The first time you name one to them, say what " <>
                 "it is in this sentence: \"#{Prima.Glossary.sentence(:reagent)}\""
    end

    for word <- [:compendium, :entry, :reference],
        do: assert(acquisition =~ "\"#{Prima.Glossary.sentence(word)}\"", word)

    [_, description] = Regex.run(~r/^description: "([^"]*)"$/m, builder)
    assert description =~ ~r/\breagent\b/
  end
end
