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
    # `files!/1` raises when nothing matches, so the seed holds manifests.
    for path <- Prima.Test.SourceTree.files!(manifests) do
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

  test "the shipped canvas is 0.12.0 on the react template, the default layout's for both kinds of thread, and the publish check accepts it" do
    canvas = SeedBundle.local_unit!("t", "canvas")
    assert canvas.kind == "t"
    assert canvas.ref == "t:local.canvas"
    assert canvas.version == "0.12.0"
    assert Prima.Manifest.kind(canvas.manifest) == {:ok, "t"}

    # The seed ships its one version.
    dir = Path.join(@entries, canvas.rel)
    assert dir |> Path.dirname() |> File.ls!() == [canvas.version]

    # The default layout names it for the daily thread and for workspace
    # threads, with nothing placed over the daily thread's canvas.
    assert %Prima.Layout{daily: daily, workspace: workspace, postures: postures} =
             Prima.Layout.default()

    assert daily == canvas.ref
    assert workspace == canvas.ref
    assert postures == %{}

    assert Prima.Manifest.validate(canvas.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(canvas.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    # Its block is the manifest's `canvas`; no `desktop` names it.
    assert Map.has_key?(canvas.manifest["tincture"], "canvas")
    refute Map.has_key?(canvas.manifest["tincture"], "desktop")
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
             {"system.changes", nil},
             {"cards.changes", nil}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok

    # It draws the cards of the thread it is bound to by their standard
    # fields, so it lays out no params; it answers, dismisses and edits a
    # card's words and changes no params.
    assert declaration.desktop.acts == ~w(answer.words dismiss change.words)
    assert declaration.desktop.params == nil

    # It keeps each section's on and off in its preferences, and declares
    # the current look in its chrome, read as publish reads it.
    assert declaration.desktop.prefs == %{
             widgets: Map.new(~w(attention runs tinctures schedules), &{&1, %{}}),
             desktop: %{
               "hide_aqua_setup" => %{"type" => "boolean"},
               "hide_canvases" => %{"type" => "boolean"}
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

  # The picker shows a version's previews from public/media/
  # (Compendium.Tincture.media/2): the shipped canvas carries one, a vector
  # picture that draws itself, with no script, no embedded document and
  # nothing it loads.
  test "the shipped canvas carries its preview picture" do
    canvas = SeedBundle.local_unit!("t", "canvas")
    path = Path.join([@entries, canvas.rel, "public/media/preview-1.svg"])
    assert File.regular?(path), path
    svg = File.read!(path)
    assert byte_size(svg) < 100_000, path
    assert svg =~ ~r/\A<svg [^>]*viewBox="0 0 1600 900"/, path
    refute svg =~ ~r/<script|<foreignObject|<image|\son[a-z]+=|href="(?!#)|url\((?!#)/i, path
  end

  test "the shipped kanban is 1.2.0 on the react template, reads the thread's cards alone, moves them by their params' column, and the publish check accepts it" do
    kanban = SeedBundle.local_unit!("t", "kanban")
    assert kanban.ref == "t:local.kanban"
    assert kanban.version == "1.2.0"
    dir = Path.join(@entries, kanban.rel)
    assert dir |> Path.dirname() |> File.ls!() == [kanban.version]

    assert Prima.Manifest.validate(kanban.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(kanban.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert declaration.frame.capabilities == []

    react = Enum.find(Compendium.tincture_templates(), &(&1.name == "react"))
    assert kanban.manifest["tincture"]["entry"] == react.entry
    assert kanban.manifest["tincture"]["build"] == %{"tool" => react.build}
    assert Compendium.tincture_lockfile_required?(kanban.manifest)

    # The cards of the thread it is bound to, and nothing else: no action,
    # no feed, no preference and no chrome of its own.
    assert declaration.actions == []
    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [{"cards.changes", nil}]
    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert declaration.desktop.feeds == []
    assert declaration.desktop.prefs == %{widgets: %{}, desktop: %{}}
    assert declaration.desktop.chrome == nil

    # A move is a change of the card's params: its column, one of four.
    assert declaration.desktop.acts == ~w(answer.words dismiss change.words change.params)

    assert {:ok, declaration.desktop.params} ==
             Prima.Canvas.Shape.validate(%{
               "type" => "object",
               "fields" => %{
                 "column" => %{
                   "type" => "enum",
                   "values" => ~w(new next doing to_check),
                   "labels" => %{
                     "new" => "New",
                     "next" => "Next",
                     "doing" => "Doing",
                     "to_check" => "To check"
                   }
                 }
               }
             })

    refute Map.has_key?(kanban.manifest, "caps")
    refute Map.has_key?(kanban.manifest, "dependencies")
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    {built, sources} = Enum.split_with(files, &String.starts_with?(&1, "dist/"))

    assert Enum.sort(sources) ==
             ~w(cyfr-manifest.json index.html package-lock.json package.json
                public/media/preview-1.svg src/Kanban.tsx src/cyfr.d.ts src/index.css src/main.tsx
                src/model.ts tsconfig.json vite.config.ts)

    assert {[_js], [_css]} =
             built
             |> Enum.filter(&(&1 =~ ~r{\Adist/assets/index-[A-Za-z0-9_-]+\.(js|css)\z}))
             |> Enum.split_with(&String.ends_with?(&1, ".js"))

    assert length(built) == 5
    assert "dist/third-party-notices.json" in built
    assert "dist/media/preview-1.svg" in built

    # Its preview, as the canvas's: a vector picture that loads nothing.
    svg = File.read!(Path.join(dir, "public/media/preview-1.svg"))
    assert byte_size(svg) < 100_000
    assert svg =~ ~r/\A<svg [^>]*viewBox="0 0 1600 900"/
    refute svg =~ ~r/<script|<foreignObject|<image|\son[a-z]+=|href="(?!#)|url\((?!#)/i
  end

  test "the shipped overview is 1.3.0 on the react template, reads the thread's cards and how the CYFR stands, answers and dismisses cards alone, and the publish check accepts it" do
    overview = SeedBundle.local_unit!("t", "overview")
    assert overview.ref == "t:local.overview"
    assert overview.version == "1.3.0"
    dir = Path.join(@entries, overview.rel)
    assert dir |> Path.dirname() |> File.ls!() == [overview.version]

    assert Prima.Manifest.validate(overview.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(overview.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert declaration.frame.capabilities == []

    react = Enum.find(Compendium.tincture_templates(), &(&1.name == "react"))
    assert overview.manifest["tincture"]["entry"] == react.entry
    assert overview.manifest["tincture"]["build"] == %{"tool" => react.build}
    assert Compendium.tincture_lockfile_required?(overview.manifest)

    # The cards of the thread it is bound to and the status, whose crew
    # it reads: no action, feed, preference, params or chrome.
    assert declaration.actions == []

    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) ==
             [{"cards.changes", nil}, {"system.changes", nil}]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert declaration.desktop.feeds == []
    assert declaration.desktop.prefs == %{widgets: %{}, desktop: %{}}
    assert declaration.desktop.chrome == nil
    assert declaration.desktop.params == nil

    # A question answered in place and a note cleared: an answer and a
    # dismissal, nothing more.
    assert declaration.desktop.acts == ~w(answer.words dismiss)

    refute Map.has_key?(overview.manifest, "caps")
    refute Map.has_key?(overview.manifest, "dependencies")
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    {built, sources} = Enum.split_with(files, &String.starts_with?(&1, "dist/"))

    assert Enum.sort(sources) ==
             ~w(cyfr-manifest.json index.html package-lock.json package.json
                public/media/preview-1.svg src/Overview.tsx src/cyfr.d.ts src/index.css src/main.tsx
                src/model.ts tsconfig.json vite.config.ts)

    assert {[_js], [_css]} =
             built
             |> Enum.filter(&(&1 =~ ~r{\Adist/assets/index-[A-Za-z0-9_-]+\.(js|css)\z}))
             |> Enum.split_with(&String.ends_with?(&1, ".js"))

    assert length(built) == 5
    assert "dist/third-party-notices.json" in built
    assert "dist/media/preview-1.svg" in built

    # Its preview, as the canvas's: a vector picture that loads nothing.
    svg = File.read!(Path.join(dir, "public/media/preview-1.svg"))
    assert byte_size(svg) < 100_000
    assert svg =~ ~r/\A<svg [^>]*viewBox="0 0 1600 900"/
    refute svg =~ ~r/<script|<foreignObject|<image|\son[a-z]+=|href="(?!#)|url\((?!#)/i
  end

  test "the shipped village is 1.3.0 on the react template, reads the thread's cards and how the CYFR stands, answers, dismisses and changes the words of cards alone, and the publish check accepts it" do
    village = SeedBundle.local_unit!("t", "village")
    assert village.ref == "t:local.village"
    assert village.version == "1.3.0"
    dir = Path.join(@entries, village.rel)
    assert dir |> Path.dirname() |> File.ls!() == [village.version]

    assert Prima.Manifest.validate(village.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(village.manifest)
    assert Prima.Manifest.Tincture.canvas?(declaration)
    assert declaration.frame.capabilities == []

    react = Enum.find(Compendium.tincture_templates(), &(&1.name == "react"))
    assert village.manifest["tincture"]["entry"] == react.entry
    assert village.manifest["tincture"]["build"] == %{"tool" => react.build}
    assert Compendium.tincture_lockfile_required?(village.manifest)

    # The cards of the thread it is bound to and how the CYFR stands: no
    # action, feed, preference, params or chrome.
    assert declaration.actions == []

    assert Enum.map(declaration.streams, &{&1.name, &1.subject}) == [
             {"cards.changes", nil},
             {"system.changes", nil}
           ]

    assert Compendium.tincture_check_streams(declaration, Sanctum.Catalog.streams()) == :ok
    assert declaration.desktop.feeds == []
    assert declaration.desktop.prefs == %{widgets: %{}, desktop: %{}}
    assert declaration.desktop.chrome == nil
    assert declaration.desktop.params == nil

    # A question answered, an open card dismissed or its words changed in
    # the card a press opens: nothing more.
    assert declaration.desktop.acts == ~w(answer.words dismiss change.words)

    refute Map.has_key?(village.manifest, "caps")
    refute Map.has_key?(village.manifest, "dependencies")
    assert {:ok, %{size: _}} = Compendium.TinctureValidator.validate(dir)

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(dir, "**/*")),
          File.regular?(path),
          do: Path.relative_to(path, dir)

    {built, sources} = Enum.split_with(files, &String.starts_with?(&1, "dist/"))

    assert Enum.sort(sources) ==
             ~w(cyfr-manifest.json index.html package-lock.json package.json
                public/media/preview-1.svg src/Village.tsx src/cyfr.d.ts src/index.css src/main.tsx
                src/model.ts src/paint.ts tsconfig.json vite.config.ts)

    assert {[_js], [_css]} =
             built
             |> Enum.filter(&(&1 =~ ~r{\Adist/assets/index-[A-Za-z0-9_-]+\.(js|css)\z}))
             |> Enum.split_with(&String.ends_with?(&1, ".js"))

    assert length(built) == 5
    assert "dist/third-party-notices.json" in built
    assert "dist/media/preview-1.svg" in built

    # Its preview, as the canvas's: a vector picture that loads nothing.
    svg = File.read!(Path.join(dir, "public/media/preview-1.svg"))
    assert byte_size(svg) < 100_000
    assert svg =~ ~r/\A<svg [^>]*viewBox="0 0 1600 900"/
    refute svg =~ ~r/<script|<foreignObject|<image|\son[a-z]+=|href="(?!#)|url\((?!#)/i
  end

  test "the shipped vault declares only what a frame can complete, and passes the publish check" do
    vault = SeedBundle.local_unit!("t", "vault")
    assert vault.ref == "t:local.vault"

    assert Prima.Manifest.validate(vault.manifest, fn _ -> true end) == :ok
    assert {:ok, declaration} = Compendium.tincture_declaration(vault.manifest)

    # vault.status is its read; vault.create is the credential prompt's
    # write, which the shell honours only for a tincture that declares it.
    # Every other vault act needs an interactive session, which a frame
    # never is: those are CYFR's Vault page's.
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

    # The page reads names and standing, adds through CYFR's prompt,
    # changes and removes nothing, and sets every text as text.
    script = File.read!(Path.join(dir, "vault.js"))
    refute script =~ "innerHTML"
    assert script =~ "cyfr.credential("

    for act <- ~w(vault.list vault.delete vault.rotate vault.revoke vault.rename vault.rebind),
        do: refute(script =~ act, "the page calls #{act}")

    page = File.read!(Path.join(dir, "index.html"))
    refute page =~ ~r/https?:\/\//
    assert page =~ "Entries are changed and removed on CYFR's Vault page."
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

  # Aqua on a program once wrote a tincture with its program's own tools in
  # its own folder and called it built: the scroll, which every brain
  # reads, says what a built reagent or tincture is, assumes no folder of
  # the reader's, and restricts nothing.
  test "the artisan scroll says a reagent or tincture is only what CYFR's entry tool made, and built once inspect names it" do
    scroll =
      File.read!(
        Path.expand("../../../../seed/aqua/scrolls/cyfr/skills/artisan/SKILL.md", __DIR__)
      )

    assert scroll =~
             "A reagent or tincture exists only when CYFR's `entry(action: \"create\")` made " <>
               "it and CYFR's `source` wrote its files. A file written anywhere else, a " <>
               "program's own folder among them, is neither, and CYFR never reads it as one. " <>
               "Call one built or fixed only after `entry(action: \"inspect\")` names it."

    assert scroll =~
             "**Verify.** A tincture is not done until `entry(action: \"inspect\")` names it"
  end

  # Aqua says each of CYFR's words to the person with its one plain
  # sentence (`Prima.Glossary`): the soul a scroll's. A canvas is written
  # at the person's own ask, so the canvas scroll has Aqua say no sentence
  # after it.
  test "Aqua's soul carries the glossary's scroll sentence, and the canvas scroll none" do
    seed = Path.expand("../../../../seed/aqua", __DIR__)
    soul = File.read!(Path.join(seed, "aqua.md"))
    canvas = File.read!(Path.join(seed, "scrolls/cyfr/skills/canvas/SKILL.md"))

    assert soul =~
             "The first time you name a scroll to the person, say what it is\nin this sentence: " <>
               "\"#{Prima.Glossary.sentence(:scroll)}\""

    for word <- [:canvas, :tincture],
        do: refute(canvas =~ Prima.Glossary.sentence(word), "#{word}")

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
      assert {:ok, %Prima.EntryRef{kind: kind}} = Prima.EntryRef.parse(ref),
             "#{path}: #{ref}"

      assert kind in ["r", "t"], "#{path}: #{ref}"
    end

    kinds =
      refs |> Enum.map(fn {_path, ref} -> String.first(ref) end) |> Enum.uniq() |> Enum.sort()

    assert kinds == ["r", "t"]
  end

  # A run names its function and its arguments: the scrolls teach the
  # call as the tool takes it, and nothing teaches a setup form.
  test "the scrolls run a reagent by function and args, and open no setup form" do
    texts = aqua_texts()

    runs =
      for {path, text} <- texts,
          [call] <- Regex.scan(~r/execution\(action: "run",[^)]*\)/s, text),
          do: {path, call}

    assert length(runs) >= 4

    for {path, call} <- runs do
      assert call =~ "function: " and call =~ "args: ", "#{path}: #{call}"
      refute call =~ ~r/\b(input|type): /, "#{path}: #{call}"
    end

    for {path, text} <- texts, do: refute(text =~ "request_setup", path)

    # The soul is offered the entry tool, and the scrolls teach it.
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", texts["aqua.md"])

    assert Enum.filter(soul.tools, &String.starts_with?(&1, "entry.")) ==
             ~w(entry.create entry.inspect entry.list entry.pull entry.search)

    for action <- ~w(create inspect list pull search),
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
        do: assert(acquisition =~ "\"#{Prima.Glossary.sentence(word)}\"", "#{word}")

    [_, description] = Regex.run(~r/^description: "([^"]*)"$/m, builder)
    assert description =~ ~r/\breagent\b/
  end
end
