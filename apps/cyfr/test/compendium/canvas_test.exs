# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.CanvasTest do
  @moduledoc """
  A person's canvases as entries (`Compendium.Canvas`). A write holds
  its files and declaration to their rules and builds a React canvas
  before anything is allocated, allocates one patch above every version
  allocated, installed or shipped, then creates that version whole in one
  commit and registers it, never replacing one; two writes from one read
  get distinct versions or one conflict. A refused file, a missing builds
  service, a refused, failed or timed-out build and a cancelled write
  allocate nothing. An activation spends
  the trial's validation credential first, whatever the outcome, re-checks
  the tincture's grant for `ready`, and publishes the versions document at
  the revision it read: two activations over one revision publish one, a
  member that lost its slot activates nothing, and `ready` for the version
  already working changes nothing; only `ready` activates, and a failure
  is recorded as `not_ready` or `died`. A restore makes the kept version the
  working one under today's grant. The catalog is what a canvas may read,
  derived from the stream table.

  Racing writers are held after they read the versions document, observed
  through the repository's query telemetry, and released together: both
  have read one revision before either publishes. The
  builds service is `Cyfr.Test.ScriptedBuilder`, and a build is held
  through its script while the test looks at what is allocated.
  """

  # Writes platform settings, the control plane's standing record and the
  # storage paths, each restored when the case ends; holds racing writers
  # through a telemetry handler of its own.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.CanvasVersions
  alias Arca.Schemas.{FrameCredential, Lease, StorageCommit, StorageUnit}
  alias Compendium.Canvas
  alias Compendium.EntryPath
  alias Cyfr.Test.ScriptedBuilder
  alias Sanctum.Context
  alias Sanctum.Test.ConsentFixtures
  alias Sanctum.TinctureAuth

  @name "markets"
  @reference "t:local.markets"
  @key Prima.EntryRef.canvas_key("local", "markets")
  # Another publisher's canvas of the same name.
  @shared "t:alice.markets"
  @page ~S|<!DOCTYPE html><html><head><link rel="stylesheet" href="style.css"></head><body><ul id="runs"></ul><script src="app.js"></script></body></html>|
  @files %{
    "index.html" => @page,
    "app.js" => ~S|cyfr.stream("runs.changes", null, () => {}).finally(() => cyfr.ready())|,
    "style.css" => "body { margin: 0 }"
  }

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()

    base = Path.join(System.tmp_dir!(), "canvas_#{System.unique_integer([:positive])}")
    prev_seed = Application.fetch_env!(:arca, :seed_path)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Application.put_env(:arca, :seed_path, Path.join(base, "seed"))
    File.mkdir_p!(Path.join([base, "seed", "entries"]))

    on_exit(fn ->
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(base)
    end)

    settings!()
    {:ok, ctx: person_ctx!()}
  end

  # ---------------------------------------------------------------------------
  # canvas.write
  # ---------------------------------------------------------------------------

  describe "write" do
    test "writes the canvas block of the parts it is given, its chrome among the files",
         %{ctx: ctx} do
      block = %{
        "data" => ["runs.changes"],
        "feeds" => ["btc"],
        "prefs" => %{"canvas" => %{"fields" => %{"compact" => %{"type" => "boolean"}}}},
        "chrome" => "chrome.css"
      }

      files = Map.put(@files, "chrome.css", ":root { --chrome-radius: 8px; }")

      assert {:ok, %{version: "0.1.0"}} =
               Canvas.write(ctx, Map.merge(write_args(files: files), block))

      {manifest, written} = Map.pop!(version_files!(ctx, "0.1.0"), "cyfr-manifest.json")
      assert written == held(files)
      assert Jason.decode!(manifest)["tincture"]["canvas"] == block
    end

    test "writes the playground's window into the canvas block as given; one out of its " <>
           "bounds is refused",
         %{ctx: ctx} do
      rect = %{"x" => 6000, "y" => 500, "w" => 3500, "h" => 6000}

      assert {:ok, %{version: "0.1.0"}} =
               Canvas.write(ctx, write_args(data: ["runs.changes"], playground: rect))

      {manifest, _files} = Map.pop!(version_files!(ctx, "0.1.0"), "cyfr-manifest.json")

      assert Jason.decode!(manifest)["tincture"]["canvas"] == %{
               "data" => ["runs.changes"],
               "playground" => rect
             }

      assert {:error, {:invalid_argument, sentence}} =
               Canvas.write(ctx, write_args(playground: %{rect | "w" => 10_001}))

      assert sentence =~ "tincture.canvas.playground"
    end

    test "writes a vanilla version whole in one commit and registers it, and activates nothing",
         %{ctx: ctx} do
      data = ["runs.changes"]

      assert {:ok, %{canvas: @name, version: "0.1.0", reference: reference}} =
               Canvas.write(ctx, write_args(data: data))

      assert reference == "t:local.markets:0.1.0"

      # Exactly the files, the template's own files, the card pieces, and
      # the manifest, which is a vanilla canvas's declaration, made by the
      # write; one commit created the version.
      {manifest, files} = Map.pop!(version_files!(ctx, "0.1.0"), "cyfr-manifest.json")
      assert files == held(@files)
      assert Map.keys(held(@files)) -- Map.keys(@files) == ["cards.js"]

      assert Jason.decode!(manifest) == %{
               "name" => @name,
               "version" => "0.1.0",
               "tincture" => %{
                 "entry" => "index.html",
                 "canvas" => %{"data" => data}
               }
             }

      assert commits!(ctx, "0.1.0") == [nil]

      # Registered and released.
      assert {:ok, %{"release_digest" => "sha256:" <> _}} =
               Compendium.inspect_entry(ctx, reference)

      # Allocated, and nothing working: a browser validates it first.
      assert %{document: %{allocated: "0.1.0", working: nil, kept: nil}, revision: 1} =
               versions!(ctx)

      # The next write is the next version; the first is left as it was.
      second = Map.put(@files, "app.js", "// two")
      assert {:ok, %{version: "0.1.1"}} = Canvas.write(ctx, write_args(files: second))
      assert Map.delete(version_files!(ctx, "0.1.0"), "cyfr-manifest.json") == held(@files)
      assert Map.delete(version_files!(ctx, "0.1.1"), "cyfr-manifest.json") == held(second)
      assert commits!(ctx, "0.1.0") == [nil]
      assert %{document: %{allocated: "0.1.1", working: nil}, revision: 2} = versions!(ctx)
    end

    test "allocates one patch above every version allocated, installed or shipped", %{ctx: ctx} do
      Arca.Test.UnitFixtures.seed_entry!("t", "local", @name, "0.4.2",
        manifest: canvas_manifest("0.4.2"),
        files: [{"index.html", "<html><head></head><body>shipped</body></html>"}]
      )

      assert {:ok, %{version: "0.4.3"}} = Canvas.write(ctx, write_args())

      # An allocation the document records, past every version there is.
      %{document: document, revision: revision} = versions!(ctx)

      {:ok, _} =
        CanvasVersions.publish(actor(ctx), @key, %{document | allocated: "0.9.0"}, revision)

      assert {:ok, %{version: "0.9.1"}} = Canvas.write(ctx, write_args())

      # An installed version past the document's allocation.
      %{document: document, revision: revision} = versions!(ctx)
      {:ok, _} = CanvasVersions.publish(actor(ctx), @key, %{document | allocated: nil}, revision)
      assert {:ok, %{version: "0.9.2"}} = Canvas.write(ctx, write_args())
    end

    test "a refused write allocates nothing, and each refusal names its path or its bound",
         %{ctx: ctx} do
      four_byte = "𝄞"
      assert byte_size(four_byte) == 4
      big = String.duplicate(four_byte, div(Canvas.max_bytes(), 4) + 1)
      assert String.length(big) < Canvas.max_bytes()

      too_many =
        Map.merge(
          @files,
          Map.new(1..(Canvas.max_files() - map_size(@files) + 1), &{"part-#{&1}.js", ""})
        )

      refused = [
        {write_args(name: "Markets"), "name"},
        {write_args(name: "../markets"), "name"},
        {write_args(name: ""), "name"},
        {write_args(name: nil), "name"},
        {write_args(template: nil), "template"},
        {write_args(template: "vite"), "template"},
        {write_args(template: "Vanilla"), "template"},
        {write_args(files: nil), "files"},
        {write_args(files: "index.html"), "files"},
        {write_args(files: [@page]), "files"},
        {write_args(files: %{}), "index.html"},
        {write_args(files: Map.delete(@files, "index.html")), "index.html"},
        {write_args(files: too_many), "#{Canvas.max_files()}"},
        {write_args(files: Map.put(@files, "big.js", big)), "#{Canvas.max_bytes()}"},
        {write_args(files: Map.put(@files, "app.js", <<0xFF, 0xFE>>)), "app.js"},
        {write_args(files: Map.put(@files, "app.js", 7)), "app.js"},
        {write_args(files: Map.put(@files, :extra, "x")), "not a relative path"},
        {write_args(files: Map.put(@files, "notes.md", "x")), "notes.md"},
        {write_args(files: Map.put(@files, "LICENSE", "x")), "LICENSE"},
        {write_args(files: Map.put(@files, "cyfr-manifest.json", "{}")), "manifest"},
        {write_args(files: Map.put(@files, "data/cyfr-manifest.json", "{}")), "manifest"},
        {write_args(data: "runs.changes"), "tincture.canvas.data"},
        {write_args(data: [7]), "tincture.canvas.data"},
        {write_args(data: ["vault.entries"]), "vault.entries"},
        {write_args(data: ["mcp_servers.changes"]), "mcp_servers.changes"},
        {write_args(feeds: ["BTC"]), "tincture.canvas.feeds"},
        {write_args(
           prefs: %{"widgets" => %{"w" => %{"fields" => %{"on" => %{"type" => "boolean"}}}}}
         ), "every widget carries already"},
        {write_args(chrome: "chrome.css"), "tincture.canvas.chrome chrome.css is not among"},
        {write_args(
           files: Map.put(@files, "chrome.css", ":root { color: red; }"),
           chrome: "chrome.css"
         ), "tincture.canvas.chrome chrome.css line 1"}
      ]

      unsafe =
        for path <-
              ["../app.js", "/app.js", "a//b.js", "./app.js", "lib/../app.js"] ++
                ["a\\b.js", "%2e%2e/app.js", "lib/", "", "app\0.js"],
            do: {write_args(files: Map.put(@files, path, "x")), "not a safe relative path"}

      for {args, named} <- refused ++ unsafe do
        assert {:error, {:invalid_argument, sentence}} = Canvas.write(ctx, args),
               inspect(Map.delete(args, "files"))

        if named,
          do: assert(sentence =~ named, "#{inspect(sentence)} does not name #{inspect(named)}")
      end

      assert {:error, {:invalid_argument, sentence}} =
               Canvas.write(ctx, write_args(data: ["mcp_servers.changes"]))

      assert sentence =~ "mcp_servers.changes, which a canvas cannot read"

      assert {:error, {:invalid_argument, _}} =
               Canvas.write(ctx, Map.delete(write_args(), "files"))

      assert {:error, {:invalid_argument, _}} =
               Canvas.write(ctx, Map.delete(write_args(), "template"))

      assert {:error, :not_found} = CanvasVersions.get(actor(ctx), @key)
      assert {:error, {:not_found, "Canvas", @reference}} = Canvas.versions(ctx, @reference)
      refute version_exists?(ctx, "0.1.0")

      # At both bounds at once, the files are written; the bounds are the
      # tool's own, apart from the athanor's storage cap.
      filler = Map.new(1..(Canvas.max_files() - map_size(@files) - 1), &{"part-#{&1}.js", ""})
      used = @files |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()

      exact =
        @files
        |> Map.merge(filler)
        |> Map.put("big.js", String.duplicate("a", Canvas.max_bytes() - used))

      assert map_size(exact) == Canvas.max_files()
      assert exact |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum() == Canvas.max_bytes()
      assert {:ok, %{version: "0.1.0"}} = Canvas.write(ctx, write_args(files: exact))
      assert Map.delete(version_files!(ctx, "0.1.0"), "cyfr-manifest.json") == held(exact)
    end

    test "a name installed as a tincture that is no canvas is a conflict, and allocates nothing",
         %{ctx: ctx} do
      install!(ctx, "notes", "1.0.0", %{
        "entry" => "index.html",
        "frame" => %{"size" => %{"preferred" => %{"w" => 400, "h" => 640}}}
      })

      assert {:error, {:conflict, sentence}} = Canvas.write(ctx, write_args(name: "notes"))
      assert sentence =~ "t:local.notes"

      assert {:error, :not_found} =
               CanvasVersions.get(actor(ctx), Prima.EntryRef.canvas_key("local", "notes"))

      assert {:error, {:not_found, "Canvas", "t:local.notes"}} =
               Canvas.versions(ctx, "t:local.notes")
    end

    test "a react write with no builds service is refused unavailable and allocates nothing, " <>
           "and a vanilla write needs none",
         %{ctx: ctx} do
      ScriptedBuilder.configure!(nil, nil)
      refute Cyfr.RuntimeConfig.builds_enabled?()

      assert {:error, %Prima.Refusal{class: :unavailable, message: message}} =
               Canvas.write(ctx, write_args(template: "react", files: react_page()))

      assert message =~ "no builds service is configured"
      assert message =~ "CYFR_LOCUS_BUILDS_KEY"
      assert {:error, :not_found} = CanvasVersions.get(actor(ctx), @key)
      refute version_exists?(ctx, "0.1.0")

      assert {:ok, %{version: "0.1.0"}} = Canvas.write(ctx, write_args())
    end

    test "two synchronized writes from one newest version get distinct versions or one conflict, " <>
           "and no version's bytes are replaced",
         %{ctx: ctx} do
      {:ok, %{version: "0.1.0"}} =
        Canvas.write(ctx, write_args(files: Map.put(@files, "app.js", "// first")))

      %{revision: read} = versions!(ctx)
      hold_after_read!()

      answers =
        race([
          fn -> Canvas.write(ctx, write_args(files: Map.put(@files, "app.js", "// left"))) end,
          fn -> Canvas.write(ctx, write_args(files: Map.put(@files, "app.js", "// right"))) end
        ])

      versions = for {:ok, %{version: version}} <- answers, do: version
      conflicts = for {:error, {:conflict, _}} <- answers, do: :conflict

      assert {length(versions), length(conflicts)} in [{2, 0}, {1, 1}]
      assert Enum.uniq(versions) == versions

      # Both read one revision, so one publishes and the other is refused.
      assert versions == ["0.1.1"]
      assert %{document: %{allocated: "0.1.1"}, revision: revision} = versions!(ctx)
      assert revision == read + 1

      # The winner's bytes are the version's; the loser wrote nothing; the
      # first version is as it was.
      {:ok, written} = Arca.get(actor(ctx), version_dir("0.1.1") ++ ["app.js"])
      assert written in ["// left", "// right"]
      assert {:ok, "// first"} = Arca.get(actor(ctx), version_dir("0.1.0") ++ ["app.js"])
      assert commits!(ctx, "0.1.1") == [nil]

      {:ok, dirs} =
        Arca.list_typed(actor(ctx), EntryPath.name_dir("t", "local", @name))

      assert Enum.sort(for {version, :dir} <- dirs, do: version) == ["0.1.0", "0.1.1"]
    end
  end

  describe "write, react" do
    setup do
      ScriptedBuilder.start!()
      :ok
    end

    test "builds the scaffold's sources before anything is allocated, then commits them whole " <>
           "with the template's files and the build",
         %{ctx: ctx} do
      sources =
        Map.merge(react_scaffold!(ctx), %{
          "src/format.ts" => "export const label = (reference: string) => reference;\n",
          "src/Badge.jsx" => "export default function Badge({kind}) { return <b>{kind}</b> }\n",
          "src/cyfr.d.ts" => "declare const cyfr: { ready(): void };\n",
          "public/data.json" => "{}"
        })

      data = ["runs.changes", "schedules.changes"]

      built = %{
        "index.html" =>
          ~S|<!DOCTYPE html><html><head><script type="module" src="./assets/index-a1.js"></script></head><body><div id="root"></div></body></html>|,
        "assets/index-a1.js" => "console.log(1)",
        "assets/index-a1.css" => "body{margin:0}",
        "third-party-notices.json" => "[]"
      }

      test = self()
      ScriptedBuilder.script([{:stream, [{:hold, test}, {:result, page_build(built)}]}])

      writer =
        Task.async(fn ->
          Canvas.write(ctx, write_args(template: "react", files: sources, data: data))
        end)

      # While the build runs, nothing is allocated and nothing written.
      assert_receive {:scripted_builder, :holding, handler}, 15_000
      assert {:error, :not_found} = CanvasVersions.get(actor(ctx), @key)
      refute version_exists?(ctx, "0.1.0")
      send(handler, :continue)

      assert {:ok, %{version: "0.1.0", reference: reference}} = Task.await(writer, 30_000)

      # The builder was sent the files and the React template's own files,
      # the card pieces among them, and nothing else.
      template = Compendium.Scaffold.template_files(@name, "react")

      assert Enum.sort(Map.keys(template)) ==
               ~w(package-lock.json package.json src/cards.js tsconfig.json vite.config.ts)

      assert [request] = ScriptedBuilder.requests()
      assert request.sources == Map.merge(sources, template)
      assert {request.language, request.target_type} == {:javascript, :tincture}
      assert request.athanor_id == Prima.Instance.Wire.encode(ctx.instance, ctx.athanor_id)

      # One commit: the files, the template's files, the build under dist/
      # and the manifest.
      {manifest, files} = Map.pop!(version_files!(ctx, "0.1.0"), "cyfr-manifest.json")

      assert files ==
               sources
               |> Map.merge(template)
               |> Map.merge(Map.new(built, fn {path, bytes} -> {"dist/" <> path, bytes} end))

      assert Jason.decode!(manifest)["tincture"] == %{
               "entry" => "dist/index.html",
               "build" => %{"tool" => "vite"},
               "canvas" => %{"data" => data}
             }

      assert commits!(ctx, "0.1.0") == [nil]

      assert {:ok, %{"release_digest" => "sha256:" <> _}} =
               Compendium.inspect_entry(ctx, reference)

      assert %{document: %{allocated: "0.1.0", working: nil, kept: nil}, revision: 1} =
               versions!(ctx)
    end

    test "the build's sources are their own rule: accepted under src/ and public/ of a react " <>
           "canvas only, and no served type",
         %{ctx: ctx} do
      assert Canvas.build_source_extensions() == ~w(.ts .tsx .jsx .json .css)

      for extension <- ~w(.ts .tsx .jsx),
          do: refute(Map.has_key?(Compendium.tincture_served_types(), extension), extension)

      refused = [
        {"vanilla", Map.put(@files, "app.ts", "x"), "app.ts"},
        {"vanilla", Map.put(@files, "src/App.tsx", "x"), "src/App.tsx"},
        {"vanilla", Map.put(@files, "widget.jsx", "x"), "widget.jsx"},
        {"react", Map.put(react_page(), "main.tsx", "x"), "main.tsx"},
        {"react", Map.put(react_page(), "app.js", "x"), "app.js"},
        {"react", Map.put(react_page(), "lib/util.ts", "x"), "lib/util.ts"},
        {"react", Map.put(react_page(), "src", "x"), "src"},
        {"react", Map.put(react_page(), "src/notes.md", "x"), "src/notes.md"},
        {"react", Map.put(react_page(), "dist/index.js", "x"), "dist/index.js"}
      ]

      template_files =
        [{"vanilla", Map.put(@files, "cards.js", "x"), "vanilla template"}] ++
          for path <- ~w(package.json package-lock.json tsconfig.json vite.config.ts src/cards.js),
              do: {"react", Map.put(react_page(), path, "{}"), "react template"}

      for {template, files, named} <- refused ++ template_files do
        assert {:error, {:invalid_argument, sentence}} =
                 Canvas.write(ctx, write_args(template: template, files: files)),
               "#{template} #{inspect(Map.keys(files))}"

        assert sentence =~ named
      end

      assert ScriptedBuilder.requests() == []
      assert {:error, :not_found} = CanvasVersions.get(actor(ctx), @key)
    end

    test "a path beneath a file the template adds is refused before anything is allocated",
         %{ctx: ctx} do
      assert {:ok, %{version: "0.1.0"}} = Canvas.write(ctx, write_args())
      before = versions!(ctx)

      for {template, files, own} <- [
            {"vanilla", Map.put(@files, "cards.js/extra.js", "export {}"), "cards.js"},
            {"react", Map.put(react_page(), "src/cards.js/extra.ts", "export {}"), "src/cards.js"}
          ] do
        assert {:error, {:invalid_argument, sentence}} =
                 Canvas.write(ctx, write_args(template: template, files: files))

        assert sentence =~ "is beneath #{own}, the #{template} template's own", template
        assert versions!(ctx) == before, template
      end

      assert ScriptedBuilder.requests() == []
      refute version_exists?(ctx, "0.1.1")
    end

    @tag :capture_log
    test "a refused, failed or timed-out build, or one that publish refuses, allocates and " <>
           "publishes nothing",
         %{ctx: ctx} do
      log = ["output: src/App.tsx(3,1): error TS2304: Cannot find name 'x'."]

      cases = [
        {{:refuse, {:failed, {:status, 2}}, log},
         &assert(&1 == {:error, "Compilation failed (exit 2): " <> hd(log)})},
        {{:refuse, {:timeout, 270_000}, log},
         &assert(&1 == {:error, {:timeout, "Compilation timed out after 270000 ms"}})},
        {{:refuse, {:capacity, 2}},
         &assert(&1 == {:error, "Build capacity is full (2 concurrent) — retry shortly"})},
        {{:stream, [{:refusal, {:failed, {:status, 1}}, log}]},
         &assert({:error, "Compilation failed (exit 1): " <> _} = &1)},
        {{:stream, [{:result, page_build(%{"assets/a.js" => "x"})}]},
         fn answer ->
           assert {:error, {:invalid_argument, sentence}} = answer
           assert sentence =~ "dist/index.html"
         end},
        {{:stream,
          [{:result, page_build(%{"index.html" => "<html></html>", "notes.md" => "x"})}]},
         fn answer ->
           assert {:error, {:invalid_argument, sentence}} = answer
           assert sentence =~ "dist/notes.md"
         end}
      ]

      for {answer, expected} <- cases do
        ScriptedBuilder.script([answer])
        expected.(Canvas.write(ctx, write_args(template: "react", files: react_page())))
        assert {:error, :not_found} = CanvasVersions.get(actor(ctx), @key)
        refute version_exists?(ctx, "0.1.0")
      end

      assert length(ScriptedBuilder.requests()) == length(cases)
    end

    test "a write cancelled while its build runs allocates and publishes nothing", %{ctx: ctx} do
      test = self()
      ScriptedBuilder.script([{:stream, [{:hold, test}]}])

      writer =
        spawn(fn -> Canvas.write(ctx, write_args(template: "react", files: react_page())) end)

      ref = Process.monitor(writer)
      assert_receive {:scripted_builder, :holding, _handler}, 15_000
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^writer, :killed}, 5_000

      # The request went with its caller: the builder saw the connection
      # close, and nothing of the version was allocated or written.
      assert_receive {:scripted_builder, :disconnected}, 15_000
      assert {:error, :not_found} = CanvasVersions.get(actor(ctx), @key)
      refute version_exists?(ctx, "0.1.0")
    end

    test "a name installed as a tincture that is no canvas is refused before any build",
         %{ctx: ctx} do
      install!(ctx, "notes", "1.0.0", %{
        "entry" => "index.html",
        "frame" => %{"size" => %{"preferred" => %{"w" => 400, "h" => 640}}}
      })

      assert {:error, {:conflict, _}} =
               Canvas.write(
                 ctx,
                 write_args(name: "notes", template: "react", files: react_page())
               )

      assert ScriptedBuilder.requests() == []
    end
  end

  # ---------------------------------------------------------------------------
  # canvas.activate
  # ---------------------------------------------------------------------------

  describe "activate" do
    test "activation consumes its validation credential once", %{ctx: ctx} do
      v1 = write!(ctx)
      trial = trial!(ctx, v1)

      assert {:ok, %{activated: true, version: ^v1, document: document, revision: revision}} =
               activate(ctx, v1, trial.frame)

      assert document == %{CanvasVersions.empty() | allocated: v1, working: v1}
      assert %{document: ^document, revision: ^revision} = versions!(ctx)
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, trial.id)

      assert {:error, %Prima.Refusal{class: :forbidden, reason: :not_validated, message: message}} =
               activate(ctx, v1, trial.frame)

      assert String.ends_with?(message, "(not_validated)")
      assert %{revision: ^revision} = versions!(ctx)

      # Every outcome spends it: a failed trial records its failure once.
      v2 = write!(ctx)

      for outcome <- ["not_ready", "died"] do
        failed = trial!(ctx, v2)

        assert {:ok, %{activated: false, document: %{failed: failure} = document}} =
                 activate(ctx, v2, failed.frame, outcome)

        assert %{version: ^v2, outcome: ^outcome, at: at} = failure
        assert {:ok, at_time, 0} = DateTime.from_iso8601(at)
        assert at == DateTime.to_iso8601(DateTime.truncate(at_time, :second))
        assert %{working: ^v1, kept: nil} = document

        assert {:error, %Prima.Refusal{reason: :not_validated}} =
                 activate(ctx, v2, failed.frame, outcome)
      end

      # A credential minted for one version activates no other, and is
      # left unspent.
      other = trial!(ctx, v1)

      assert {:error, %Prima.Refusal{class: :forbidden, reason: :not_validated}} =
               activate(ctx, v2, other.frame)

      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, other.id)

      # A version that is no installed canvas version is not found, and
      # spends nothing.
      assert {:error, {:not_found, "Canvas version", "t:local.markets:9.9.9"}} =
               activate(ctx, "9.9.9", other.frame)

      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, other.id)
    end

    test "ready for the version already working publishes nothing, and kept keeps its value",
         %{ctx: ctx} do
      v1 = write!(ctx)
      {:ok, _} = activate(ctx, v1, trial!(ctx, v1).frame)
      v2 = write!(ctx)
      {:ok, _} = activate(ctx, v2, trial!(ctx, v2).frame)

      %{document: before, revision: revision} = versions!(ctx)
      assert %{working: ^v2, kept: ^v1} = before

      again = trial!(ctx, v2)

      assert {:ok, %{activated: true, document: ^before, revision: ^revision}} =
               activate(ctx, v2, again.frame)

      assert %{document: ^before, revision: ^revision} = versions!(ctx)
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, again.id)
    end

    test "ready for a version older than the working one answers conflict and changes nothing",
         %{ctx: ctx} do
      # Versions whose string order is not their version order.
      {:ok, 1} =
        CanvasVersions.publish(
          actor(ctx),
          @key,
          %{CanvasVersions.empty() | allocated: "0.1.8"},
          0
        )

      older = write!(ctx)
      newer = write!(ctx)
      assert {older, newer} == {"0.1.9", "0.1.10"}
      assert older > newer

      {:ok, _} = activate(ctx, newer, trial!(ctx, newer).frame)
      {:ok, before} = CanvasVersions.get(actor(ctx), @key)
      assert %{working: ^newer, kept: nil} = before.document

      late = trial!(ctx, older)

      assert {:error, {:conflict, sentence}} = activate(ctx, older, late.frame)

      assert sentence ==
               "a newer version of canvas t:local.markets is working (0.1.10), so 0.1.9 is not " <>
                 "activated"

      # Spent and checked, and the document is as it was, byte for byte.
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, late.id)
      assert {:ok, ^before} = CanvasVersions.get(actor(ctx), @key)

      # A failed trial of the older version is still recorded.
      failed = trial!(ctx, older)

      assert {:ok, %{activated: false, document: %{working: ^newer, kept: nil, failed: failure}}} =
               activate(ctx, older, failed.frame, "not_ready")

      assert %{version: ^older, outcome: "not_ready"} = failure
    end

    test "two activations over one revision publish one", %{ctx: ctx} do
      v1 = write!(ctx)
      v2 = write!(ctx)
      t1 = trial!(ctx, v1)
      t2 = trial!(ctx, v2)
      %{revision: read} = versions!(ctx)
      hold_after_read!()

      answers =
        race([
          fn -> activate(ctx, v1, t1.frame) end,
          fn -> activate(ctx, v2, t2.frame) end
        ])

      assert [{:ok, %{version: winner}}] = for({:ok, _} = ok <- answers, do: ok)
      assert [{:error, {:conflict, _}}] = for({:error, _} = refused <- answers, do: refused)

      # The winner is working; the loser is neither working nor kept.
      assert %{document: %{working: ^winner, kept: nil}, revision: revision} = versions!(ctx)
      assert revision == read + 1

      # Both spent their credentials: a refused publication is no trial
      # to report twice.
      for trial <- [t1, t2],
          do:
            assert(%FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, trial.id))
    end

    test "a member that lost its slot activates nothing", %{ctx: ctx} do
      slot = claimant!()
      v1 = write!(ctx)
      %{document: before, revision: revision} = versions!(ctx)

      # Lost before the credential is spent: nothing is spent or published.
      lost_early = trial!(ctx, v1)
      take_over!(slot, 1)

      assert {:error, :not_owner} = activate(ctx, v1, lost_early.frame)
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, lost_early.id)
      assert %{document: ^before, revision: ^revision} = versions!(ctx)

      # Lost after the document is read: the credential is spent, and the
      # publication is refused. The successor's lease ran out first, since
      # one server holds the database.
      {1, _} =
        Arca.Repo.update_all(Lease,
          set: [lease_until: DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)]
        )

      slot = claimant!()
      lost_late = trial!(ctx, v1)
      hold_after_read!()

      task = Task.async(fn -> paused(fn -> activate(ctx, v1, lost_late.frame) end) end)
      assert_receive {:read_versions, reader}, 15_000
      take_over!(slot, 1)
      send(reader, :go)

      assert {:error, :not_owner} = Task.await(task, 30_000)
      assert %{document: ^before, revision: ^revision} = versions!(ctx)
    end

    test "activation re-checks the grant though validation ran under it", %{ctx: ctx} do
      v1 = write!(ctx)
      owner_profile!(ctx, :active)
      assert {:ok, 1} = Compendium.tincture_grant_revision(ctx, "#{@reference}:#{v1}")
      trial = trial!(ctx, v1)

      # The owner profile waits for the person again: nothing activates.
      owner_profile!(ctx, :needs_consent)
      assert {:error, :ungranted} = Compendium.tincture_grant_revision(ctx, "#{@reference}:#{v1}")

      %{revision: revision} = versions!(ctx)
      assert {:error, :consent_required} = activate(ctx, v1, trial.frame)
      assert %{document: %{working: nil}, revision: ^revision} = versions!(ctx)

      # The credential was spent first, so a second report needs a trial.
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, trial.id)

      # A failed trial records its failure whatever the grant.
      failed = trial!(ctx, v1, 1)
      assert {:ok, %{activated: false}} = activate(ctx, v1, failed.frame, "not_ready")

      owner_profile!(ctx, :active)
      assert {:ok, %{activated: true}} = activate(ctx, v1, trial!(ctx, v1).frame)
    end

    test "activation names a frame id, never a bearer, in its arguments, its audit record and " <>
           "its refusals",
         %{ctx: ctx} do
      v1 = write!(ctx)
      trial = trial!(ctx, v1)

      [tool] = Compendium.Providers.Canvas.tools()
      activate = Enum.find(tool.operations, &(&1.action == "activate"))
      assert Enum.map(activate.args, & &1.name) == ~w(canvas version frame outcome)

      args = %{
        "canvas" => @reference,
        "version" => v1,
        "frame" => trial.frame,
        "outcome" => "ready"
      }

      gate = Sanctum.TestContext.via(ctx, :prism)

      assert {:ok, _} =
               Sanctum.Gate.call_external("canvas", gate, Map.put(args, "action", "activate"))

      assert {:error, %Prima.Refusal{class: :forbidden} = refusal} =
               Sanctum.Gate.call_external("canvas", gate, Map.put(args, "action", "activate"))

      refute refusal.message =~ trial.bearer
      refute refusal.message =~ trial.frame

      rows =
        Arca.Repo.all(
          from(l in Arca.Schemas.McpLog,
            where:
              l.athanor_id == ^ctx.athanor_id and l.tool == "canvas" and l.action == "activate"
          )
        )

      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.input =~ trial.frame))

      decisions =
        Arca.Repo.all(
          from(d in Arca.Schemas.DecisionLog,
            where: d.athanor_id == ^ctx.athanor_id and d.tool == "canvas"
          )
        )

      for row <- rows ++ decisions,
          value <- Map.values(Map.from_struct(row)),
          is_binary(value),
          do: refute(value =~ trial.bearer)

      # A bearer where the frame id goes is refused without an echo, and
      # spends nothing.
      unspent = trial!(ctx, v1)

      for refused <- [
            activate(ctx, v1, unspent.bearer),
            activate(ctx, v1, unspent.frame <> "/" <> unspent.bearer)
          ] do
        assert {:error, reason} = refused
        refute inspect(reason) =~ unspent.bearer
      end

      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, unspent.id)
    end

    test "a bearer in a plain-string argument reaches no request-log row, whole or embedded",
         %{ctx: ctx} do
      v1 = write!(ctx)
      trial = trial!(ctx, v1)
      gate = Sanctum.TestContext.via(ctx, :prism)

      args = %{
        "action" => "activate",
        "canvas" => @reference,
        "version" => v1,
        "outcome" => "ready"
      }

      # Each is refused as no frame id, after admission: the row is written.
      for frame <- [trial.bearer, "trial " <> trial.bearer <> " ended"] do
        assert {:error, {:invalid_argument, sentence}} =
                 Sanctum.Gate.call_external("canvas", gate, Map.put(args, "frame", frame))

        refute sentence =~ trial.bearer
      end

      rows =
        Arca.Repo.all(
          from(l in Arca.Schemas.McpLog,
            where:
              l.athanor_id == ^ctx.athanor_id and l.tool == "canvas" and l.action == "activate"
          )
        )

      assert length(rows) == 2

      assert rows |> Enum.map(&Jason.decode!(&1.input)["frame"]) |> Enum.sort() ==
               ["[REDACTED]", "trial [REDACTED] ended"]

      assert Enum.all?(rows, &(Jason.decode!(&1.input)["canvas"] == @reference))

      for row <- rows,
          value <- Map.values(Map.from_struct(row)),
          is_binary(value),
          fragment <- String.split(trial.bearer, "."),
          do: refute(value =~ fragment)

      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, trial.id)
    end

    test "the refusals of the credential's spend are the operation's", %{ctx: ctx} do
      v1 = write!(ctx)
      trial = trial!(ctx, v1)

      {:ok, framed} =
        Sanctum.Caller.establish(
          Arca.Test.SuiteBoot.instance(),
          {:frame_credential, trial.bearer},
          entry: :loopback
        )

      assert {:error, %Prima.Refusal{class: :forbidden, reason: :not_primary, message: message}} =
               activate(framed, v1, trial.frame)

      assert String.ends_with?(message, "(not_primary)")
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, trial.id)

      for {args, sentence} <- [
            {%{"version" => "1.0"}, "a canvas version is a version as the registry spells one"},
            {%{"version" => "1.0.0+"},
             "a canvas version is a version as the registry spells one"},
            {%{"outcome" => "maybe"}, "the outcome is one of ready, not_ready, died"},
            {%{"canvas" => @name}, "a canvas is named by its tincture's reference"},
            {%{"canvas" => "#{@reference}:#{v1}"},
             "a canvas is named by its tincture's reference"},
            {%{"canvas" => "t:LOCAL.markets"}, "a canvas is named by its tincture's reference"}
          ] do
        assert {:error, {:invalid_argument, said}} =
                 Canvas.activate(
                   ctx,
                   Map.merge(
                     %{
                       "canvas" => @reference,
                       "version" => v1,
                       "frame" => trial.frame,
                       "outcome" => "ready"
                     },
                     args
                   )
                 )

        assert said =~ sentence
      end

      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, trial.id)
    end
  end

  # ---------------------------------------------------------------------------
  # canvas.restore
  # ---------------------------------------------------------------------------

  describe "restore" do
    test "a kept version whose grant moved answers consent_required", %{ctx: ctx} do
      owner_profile!(ctx, :active)
      v1 = write!(ctx)
      {:ok, _} = activate(ctx, v1, trial!(ctx, v1, 1).frame)
      v2 = write!(ctx)
      {:ok, _} = activate(ctx, v2, trial!(ctx, v2, 1).frame)
      %{document: before, revision: revision} = versions!(ctx)
      assert %{working: ^v2, kept: ^v1} = before

      # The grant the kept version was kept under is not today's.
      owner_profile!(ctx, :needs_consent)
      assert {:error, :consent_required} = Canvas.restore(ctx, @reference)
      assert %{document: ^before, revision: ^revision} = versions!(ctx)

      owner_profile!(ctx, :active)
      assert {:ok, %{document: restored, revision: published}} = Canvas.restore(ctx, @reference)
      assert %{working: ^v1, kept: ^v2} = restored
      assert published == revision + 1
      assert %{document: ^restored} = versions!(ctx)

      # Restoring again is the way forward to the version it replaced.
      assert {:ok, %{document: %{working: ^v2, kept: ^v1}}} = Canvas.restore(ctx, @reference)
    end

    test "a canvas with no kept version is not found", %{ctx: ctx} do
      assert {:error, {:not_found, "Kept version of canvas", @reference}} =
               Canvas.restore(ctx, @reference)

      v1 = write!(ctx)

      assert {:error, {:not_found, "Kept version of canvas", @reference}} =
               Canvas.restore(ctx, @reference)

      {:ok, _} = activate(ctx, v1, trial!(ctx, v1).frame)

      assert {:error, {:not_found, "Kept version of canvas", @reference}} =
               Canvas.restore(ctx, @reference)

      assert %{document: %{working: ^v1, kept: nil}} = versions!(ctx)

      assert {:error, {:invalid_argument, _}} = Canvas.restore(ctx, "../markets")
    end

    test "a kept version no longer installed is not found, whether or not its grant waits, " <>
           "and the document stays",
         %{ctx: ctx} do
      owner_profile!(ctx, :active)
      v1 = write!(ctx)
      {:ok, _} = activate(ctx, v1, trial!(ctx, v1, 1).frame)
      v2 = write!(ctx)
      {:ok, _} = activate(ctx, v2, trial!(ctx, v2, 1).frame)
      {:ok, :deleted} = Compendium.Registry.delete(ctx, @name, v1, "local", "t")

      %{document: before, revision: revision} = versions!(ctx)
      assert %{working: ^v2, kept: ^v1} = before

      for status <- [:active, :needs_consent] do
        owner_profile!(ctx, status)

        assert {:error, {:not_found, "Canvas version", "t:local.markets:" <> ^v1}} =
                 Canvas.restore(ctx, @reference)

        assert %{document: ^before, revision: ^revision} = versions!(ctx)
      end
    end

    test "a restore racing an activation is one conflict", %{ctx: ctx} do
      v1 = write!(ctx)
      {:ok, _} = activate(ctx, v1, trial!(ctx, v1).frame)
      v2 = write!(ctx)
      {:ok, _} = activate(ctx, v2, trial!(ctx, v2).frame)
      v3 = write!(ctx)
      t3 = trial!(ctx, v3)
      %{revision: read} = versions!(ctx)
      hold_after_read!()

      answers =
        race([
          fn -> activate(ctx, v3, t3.frame) end,
          fn -> Canvas.restore(ctx, @reference) end
        ])

      assert [{:ok, _}] = for({:ok, _} = ok <- answers, do: ok)
      assert [{:error, {:conflict, _}}] = for({:error, _} = refused <- answers, do: refused)

      assert %{document: document, revision: revision} = versions!(ctx)
      assert revision == read + 1

      assert {document.working, document.kept} in [{v3, v2}, {v1, v2}]
    end
  end

  # ---------------------------------------------------------------------------
  # A canvas of any publisher
  # ---------------------------------------------------------------------------

  describe "a canvas of another publisher" do
    test "keeps a document of its own: its activation and restore leave the person's own " <>
           "canvas of the same name as it was, and a write still writes the person's own",
         %{ctx: ctx} do
      v1 = write!(ctx)
      {:ok, _} = activate(ctx, v1, trial!(ctx, v1).frame)
      own = versions!(ctx)

      shared!(ctx, "1.0.0")
      shared!(ctx, "1.1.0")
      owner_profile!(ctx, :active, @shared)

      assert {:ok, %{canvas: @shared, activated: true}} =
               activate_of(ctx, @shared, "1.0.0", trial_of!(ctx, @shared, "1.0.0").frame)

      assert {:ok, %{document: %{working: "1.1.0", kept: "1.0.0"}}} =
               activate_of(ctx, @shared, "1.1.0", trial_of!(ctx, @shared, "1.1.0").frame)

      assert versions!(ctx) == own

      assert {:ok, %{canvas: @shared, document: %{working: "1.0.0", kept: "1.1.0"}}} =
               Canvas.restore(ctx, @shared)

      assert {:ok, %{canvas: @shared, document: %{working: "1.0.0", kept: "1.1.0"}}} =
               Canvas.versions(ctx, @shared)

      assert versions!(ctx) == own

      # A bare name, and a reference that names a version, name no canvas.
      for named <- [@name, "#{@shared}:1.0.0"] do
        assert {:error, {:invalid_argument, _}} = Canvas.versions(ctx, named)
        assert {:error, {:invalid_argument, _}} = Canvas.restore(ctx, named)
      end

      # A write writes the person's own, and allocates in its document alone.
      assert {:ok, %{canvas: @name, reference: "t:local.markets:" <> v2}} =
               Canvas.write(ctx, write_args([]))

      assert %{document: %{allocated: ^v2, working: ^v1}} = versions!(ctx)

      assert {:ok, %{document: %{allocated: nil, working: "1.0.0"}}} =
               Canvas.versions(ctx, @shared)
    end

    test "a validation credential is spent only by its own canvas's activation", %{ctx: ctx} do
      install!(ctx, @name, "1.0.0", canvas_manifest("1.0.0")["tincture"])

      # One name, one version and equal digests: only the publisher tells
      # the two trials apart.
      assert {:ok, %{"digest" => artifact, "release_digest" => digest}} =
               Compendium.inspect_entry(ctx, "#{@reference}:1.0.0")

      shared!(ctx, "1.0.0", artifact)
      owner_profile!(ctx, :active)
      owner_profile!(ctx, :active, @shared)

      assert {:ok, %{"release_digest" => ^digest}} =
               Compendium.inspect_entry(ctx, "#{@shared}:1.0.0")

      theirs = trial_of!(ctx, @shared, "1.0.0")

      assert {:error, %Prima.Refusal{class: :forbidden, reason: :not_validated}} =
               activate(ctx, "1.0.0", theirs.frame)

      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, theirs.id)
      assert %{document: %{working: nil}, revision: 0} = versions!(ctx)

      assert {:ok, %{activated: true}} = activate_of(ctx, @shared, "1.0.0", theirs.frame)
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, theirs.id)
      assert %{document: %{working: nil}, revision: 0} = versions!(ctx)
    end
  end

  describe "the registry's versions" do
    test "a pre-release activates over its release's predecessor, its release over it, and an " <>
           "older ready after that is the conflict",
         %{ctx: ctx} do
      for version <- ["1.0.0", "1.1.0-rc.1", "1.1.0"],
          do: shared!(ctx, version)

      owner_profile!(ctx, :active, @shared)

      for version <- ["1.0.0", "1.1.0-rc.1", "1.1.0"] do
        assert {:ok, %{activated: true, document: %{working: ^version}}} =
                 activate_of(ctx, @shared, version, trial_of!(ctx, @shared, version).frame)
      end

      {:ok, before} = Canvas.versions(ctx, @shared)
      assert %{working: "1.1.0", kept: "1.1.0-rc.1"} = before.document

      assert {:error, {:conflict, _}} =
               activate_of(ctx, @shared, "1.0.0", trial_of!(ctx, @shared, "1.0.0").frame)

      assert {:ok, ^before} = Canvas.versions(ctx, @shared)
    end

    test "a build of the working version's precedence is never activated over it, in either order",
         %{ctx: ctx} do
      for {working, candidate} <- [{"1.1.0+a", "1.1.0+b"}, {"2.1.0+b", "2.1.0+a"}] do
        for version <- [working, candidate],
            do: shared!(ctx, version)

        owner_profile!(ctx, :active, @shared)

        {:ok, _} = activate_of(ctx, @shared, working, trial_of!(ctx, @shared, working).frame)
        {:ok, before} = Canvas.versions(ctx, @shared)
        assert before.document.working == working

        refute Prism.CanvasValidation.needed?(before.document, candidate)

        late = trial_of!(ctx, @shared, candidate)

        assert {:ok, %{activated: false, document: document, revision: revision}} =
                 activate_of(ctx, @shared, candidate, late.frame)

        assert {document, revision} == {before.document, before.revision}
        assert {:ok, ^before} = Canvas.versions(ctx, @shared)
        assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, late.id)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # canvas.versions and canvas.catalog
  # ---------------------------------------------------------------------------

  describe "versions" do
    test "answers the document and its revision, the empty one for a canvas installed without " <>
           "one, and not_found for a name with no installed canvas",
         %{ctx: ctx} do
      install!(ctx, "weather", "1.0.0", %{"canvas" => %{}, "entry" => "index.html"})

      assert {:ok, %{canvas: "t:local.weather", document: document, revision: 0}} =
               Canvas.versions(ctx, "t:local.weather")

      assert document == CanvasVersions.empty()

      assert Compendium.canvas_versions(ctx, "t:local.weather") ==
               Canvas.versions(ctx, "t:local.weather")

      install!(ctx, "notes", "1.0.0", %{"entry" => "index.html"})

      assert {:error, {:not_found, "Canvas", "t:local.notes"}} =
               Canvas.versions(ctx, "t:local.notes")

      assert {:error, {:not_found, "Canvas", "t:local.absent"}} =
               Canvas.versions(ctx, "t:local.absent")

      assert {:error, {:invalid_argument, _}} = Canvas.versions(ctx, "No Such")

      v1 = write!(ctx)

      assert {:ok, %{canvas: @reference, document: %{allocated: ^v1}, revision: 1}} =
               Compendium.canvas_versions(ctx, @reference)
    end
  end

  describe "catalog" do
    test "every stream a canvas may read says what it reads, in one line", %{ctx: ctx} do
      assert {:ok, %{streams: [_ | _] = streams}} = Canvas.catalog(ctx)

      for %{name: name} <- streams do
        assert {:ok, %Prima.Provider.Stream{reads: reads}} =
                 Prima.Provider.fetch_stream(Sanctum.Catalog.streams(), name)

        assert is_binary(reads) and String.trim(reads) != "", name
        refute String.contains?(reads, ["\n", "\r"]), name
      end
    end

    test "is every stream that declares a shape, by name, and no value",
         %{ctx: ctx} do
      shaped =
        for %Prima.Provider.Stream{shape: shape} = stream <- Sanctum.Catalog.streams(),
            shape != nil do
          %{
            name: stream.name,
            subject: stream.subject,
            shape: shape,
            filter: stream.filter,
            refresh: stream.refresh != nil,
            key: stream.key,
            removal: stream.removal,
            reread: stream.reread,
            stale_after: stream.stale_after
          }
        end

      assert {:ok, %{streams: streams} = catalog} = Canvas.catalog(ctx)
      assert Map.keys(catalog) == [:streams]
      assert streams == Enum.sort_by(shaped, & &1.name)

      # A canvas reads exactly its crew's activity, what waits for its
      # person, by their own id, the cards of the thread its frame draws,
      # the athanor's entries, a feed's results,
      # by the feed's name, the athanor's recent files and waiting offers,
      # its runs, its schedules and its schedules' runs, how its CYFR
      # stands, its person's own list of threads, by their own id, and the
      # athanor's vault entries; every other stream declares no shape.
      assert [
               %{
                 name: "activity.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => activity_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "attention.changes",
                 subject: ~S"\Ausr_[A-Za-z0-9_-]{1,128}\z",
                 shape: %{"type" => "object", "fields" => attention_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "cards.changes",
                 subject: ~S"\A[A-Za-z0-9_-]{1,128}\z",
                 shape: %{"type" => "object", "fields" => card_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "entries.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => entry_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "feed.results",
                 subject: ~S"\A[a-z0-9][a-z0-9-]{0,47}\z",
                 shape: %{"type" => "object", "fields" => feed_fields},
                 filter: "feed",
                 refresh: true
               },
               %{
                 name: "files.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => file_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "runs.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => run_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "schedule_runs.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => schedule_run_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "schedules.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => schedule_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "system.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => system_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "threads.changes",
                 subject: ~S"\Ausr_[A-Za-z0-9_-]{1,128}\z",
                 shape: %{"type" => "object", "fields" => thread_fields},
                 filter: nil,
                 refresh: true
               },
               %{
                 name: "vault.changes",
                 subject: nil,
                 shape: %{"type" => "object", "fields" => vault_fields},
                 filter: nil,
                 refresh: true
               }
             ] = streams

      assert Enum.sort(Map.keys(entry_fields)) ==
               ~w(at grant_current icon kind name ref revision update_available version)

      assert Enum.sort(Map.keys(vault_fields)) == ~w(at kind name revision status type)

      assert Enum.sort(Map.keys(file_fields)) == ~w(at changed_at from id kind name revision type)

      assert Enum.sort(Map.keys(system_fields)) ==
               ~w(at crew_ready crew_total health kind model_connected revision storage_cap storage_used update_available version)

      assert Enum.sort(Map.keys(activity_fields)) ==
               ~w(asked_by at id kind member revision since status title)

      assert Enum.sort(Map.keys(thread_fields)) ==
               ~w(archived at id kind last_activity people revision tags title unread waits_on_you)

      assert Enum.sort(Map.keys(schedule_fields)) ==
               ~w(at cron_expression error_count kind last_run_at name next_run_at reference revision run_count schedule_id status)

      assert Enum.sort(Map.keys(schedule_run_fields)) ==
               ~w(at execution_id kind occurrence_id reason revision schedule_id scheduled_for)

      assert Enum.sort(Map.keys(feed_fields)) ==
               ~w(actions at binding feed label result revision)

      assert Enum.sort(Map.keys(card_fields)) ==
               ~w(after answer asked_at asks at at_work card card_key card_kind choices closed_at closed_more delivered_at done ended_at files_more id inside jobs_more kind made_at mark media_type member name of open_more order params post question revision size stands status stored_name text threads_more title waits)

      assert Enum.sort(Map.keys(attention_fields)) ==
               ~w(at destination id kind label outcome revision since)

      assert Enum.sort(Map.keys(run_fields)) ==
               ~w(at duration_ms ended_at error execution_id function kind origin parent_execution_id reference retryable revision started_at)

      assert length(Sanctum.Catalog.streams()) > length(streams)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp actor(ctx), do: Context.actor(ctx)

  defp version_dir(version), do: EntryPath.version_dir("t", "local", @name, version)

  defp write_args(overrides \\ []) do
    Map.merge(
      %{"name" => @name, "template" => "vanilla", "files" => @files},
      Map.new(overrides, fn {key, value} -> {Atom.to_string(key), value} end)
    )
  end

  # The smallest files a react canvas is written with: its page and its
  # entry source.
  defp react_page do
    %{
      "index.html" =>
        ~S|<html><body><div id="root"></div><script type="module" src="/src/main.tsx"></script></body></html>|,
      "src/main.tsx" => "document.getElementById(\"root\")!.textContent = \"hi\";\n"
    }
  end

  # The React scaffold's page and sources, as `entry.create` writes
  # them, read back from the tincture it scaffolds.
  defp react_scaffold!(ctx) do
    {:ok, _} =
      Compendium.Scaffold.create(ctx, "scaffolded", "t", "0.1.0", template: "react")

    base = EntryPath.version_dir("t", "local", "scaffolded", "0.1.0")

    for path <- ~w(index.html src/main.tsx src/App.tsx src/index.css), into: %{} do
      {:ok, bytes} = Arca.get(actor(ctx), base ++ String.split(path, "/"))
      {path, bytes}
    end
  end

  defp page_build(outputs),
    do: %{language: :javascript, target_type: :tincture, outputs: outputs, diagnostics: []}

  # The files a vanilla version written with `files` holds: those and the
  # template's own, the card pieces.
  defp held(files), do: Map.merge(files, Compendium.Scaffold.template_files(@name, "vanilla"))

  # A version's files, by relative path.
  defp version_files!(ctx, version) do
    {:ok, pairs} = Arca.read_subtree(actor(ctx), version_dir(version))
    Map.new(pairs, fn {segments, bytes} -> {Enum.join(segments, "/"), bytes} end)
  end

  defp version_exists?(ctx, version),
    do: Arca.exists?(actor(ctx), version_dir(version) ++ ["cyfr-manifest.json"])

  # The commits of a version's unit, each by the revision it replaced: one
  # create is `[nil]`.
  defp commits!(ctx, version) do
    [unit] =
      for unit <- Arca.Repo.all(from(u in StorageUnit, where: u.athanor_id == ^ctx.athanor_id)),
          String.ends_with?(unit.unit_key, "/#{@name}/#{version}"),
          do: unit

    Arca.Repo.all(
      from(c in StorageCommit, where: c.storage_unit_id == ^unit.id, select: c.prior_revision)
    )
  end

  # A canvas version as a write leaves it, granted as the person would
  # grant it, at revision 1 (`owner_profile!/2`): the next patch allocated
  # in its versions document, then its page installed and registered.
  defp write!(ctx) do
    {document, revision} =
      case CanvasVersions.get(actor(ctx), @key) do
        {:ok, %{document: document, revision: revision}} -> {document, revision}
        {:error, :not_found} -> {CanvasVersions.empty(), 0}
      end

    version =
      case document.allocated && Version.parse!(document.allocated) do
        nil -> "0.1.0"
        %Version{} = v -> "#{v.major}.#{v.minor}.#{v.patch + 1}"
      end

    {:ok, _} =
      CanvasVersions.publish(actor(ctx), @key, %{document | allocated: version}, revision)

    install!(ctx, @name, version, canvas_manifest(version)["tincture"])
    owner_profile!(ctx, :active)
    version
  end

  defp canvas_manifest(version) do
    %{
      "name" => @name,
      "version" => version,
      "tincture" => %{
        "entry" => "index.html",
        "canvas" => %{}
      }
    }
  end

  # A tincture version laid in the athanor's tree and registered, with
  # `tincture` as its manifest's block.
  defp install!(ctx, name, version, tincture) do
    files =
      if Map.has_key?(tincture, "canvas"),
        do: [{"index.html", "<html><head></head><body>installed</body></html>"}],
        else: [{"index.html", "<html></html>"}]

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, version,
      manifest: %{
        "name" => name,
        "version" => version,
        "tincture" => tincture
      },
      files: files
    )

    {:ok, _} =
      Compendium.Registry.register_from_arca(
        ctx,
        EntryPath.version_dir("t", "local", name, version)
      )
  end

  # A version of another publisher's canvas, installed as a pull leaves
  # it: its files in the athanor's tree and its registry row, of the
  # artifact digest `artifact` when one is given, which the root's
  # projection is told it holds.
  defp shared!(ctx, version, artifact \\ nil) do
    {:ok, %Prima.EntryRef{namespace: publisher, name: name}} = Prima.EntryRef.parse(@shared)
    manifest = canvas_manifest(version)

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, name, version,
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>shared</body></html>"}]
    )

    digest = artifact || "sha256:" <> Prima.Digest.sha256_hex(publisher <> name <> version)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: publisher,
        publisher_id: "local|#{publisher}|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor(ctx), "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor(ctx), "entries", token, fn -> :acknowledged end)

    :ok
  end

  defp versions!(ctx) do
    {:ok, %{document: document, revision: revision}} = Canvas.versions(ctx, @reference)
    %{document: document, revision: revision}
  end

  defp activate(ctx, version, frame, outcome \\ "ready"),
    do: activate_of(ctx, @reference, version, frame, outcome)

  defp activate_of(ctx, reference, version, frame, outcome \\ "ready") do
    Canvas.activate(ctx, %{
      "canvas" => reference,
      "version" => version,
      "frame" => frame,
      "outcome" => outcome
    })
  end

  # A glass's trial of `version`: a hidden frame's validation credential,
  # minted for the version's release digest under the grant revision a
  # frame opens under.
  defp trial!(ctx, version, revision \\ nil), do: trial_of!(ctx, @reference, version, revision)

  defp trial_of!(ctx, reference, version, revision \\ nil) do
    {:ok, %Prima.EntryRef{namespace: publisher, name: name}} = Prima.EntryRef.parse(reference)

    {:ok, %{"release_digest" => digest}} =
      Compendium.inspect_entry(ctx, "#{reference}:#{version}")

    revision =
      revision ||
        case Compendium.tincture_grant_revision(ctx, "#{reference}:#{version}") do
          {:ok, revision} -> revision
        end

    frame = "frm_#{System.unique_integer([:positive])}_trial"

    {:ok, %{credential: bearer, id: id}} =
      TinctureAuth.mint_validation_credential(
        ctx,
        %{publisher: publisher, name: name, version: version},
        digest,
        revision,
        frame
      )

    %{frame: frame, bearer: bearer, id: id}
  end

  # The canvas's one owner profile, active or waiting for the person.
  defp owner_profile!(ctx, status, reference \\ @reference) do
    policy = ConsentFixtures.empty_policy(reference)
    id = binary_part(Prima.Digest.sha256_hex(reference), 0, 12)

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{
          id: "prof_" <> id,
          kind: :owner,
          source_ref: reference,
          label: "owner",
          status: status
        },
        %{
          id: "cons_" <> id,
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: :live,
          commit_digest: "sha256:commit",
          blob_digest: Prima.Digest.sha256(policy),
          resolved_policy: policy,
          activation: %{reference => "sha256:act"}
        }
      )
  end

  # ---- racing on one read ----------------------------------------------------

  # Every process that runs under `paused/1` stops once, right after its
  # read of the canvas's versions document, and says so; it goes on when
  # it is told to. The read is observed, never waited out.
  defp hold_after_read! do
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(id, [:arca, :repo, :query], &__MODULE__.held_read/4, %{
        test: self(),
        key: CanvasVersions.key(@key)
      })

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def held_read(_event, _measurements, %{source: "fenced_documents", params: params}, config) do
    if Process.get(:hold_after_read) == true and config.key in params and
         not Arca.Repo.in_transaction?() do
      Process.put(:hold_after_read, false)
      send(config.test, {:read_versions, self()})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end
  end

  def held_read(_event, _measurements, _metadata, _config), do: :ok

  defp paused(fun) do
    Process.put(:hold_after_read, true)
    fun.()
  end

  # Start each of `funs` held after its read, wait until every one has
  # read, then let them all go at once.
  defp race(funs) do
    tasks = Enum.map(funs, fn fun -> Task.async(fn -> paused(fun) end) end)

    readers =
      for _ <- tasks do
        assert_receive {:read_versions, reader}, 15_000
        reader
      end

    Enum.each(readers, &send(&1, :go))
    Task.await_many(tasks, 30_000)
  end

  # ---- the person, the settings and the slot -------------------------------

  # The person, signed in to their own athanor, where the canvas is theirs.
  defp person_ctx! do
    {local, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    athanor_id = Sanctum.Test.People.athanor!(user).id
    {:ok, session} = Sanctum.TestContext.create_session(%{local | athanor_id: athanor_id})

    {:ok, established} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor_id,
        entry: :loopback
      )

    %{established | client_ip: "127.0.0.1"}
  end

  defp settings! do
    previous = Arca.PlatformSettings.installed()

    on_exit(fn ->
      if previous,
        do: Arca.PlatformSettings.install_defaults!(previous),
        else: Arca.PlatformSettings.uninstall()
    end)

    Arca.PlatformSettings.install_defaults!(
      Map.merge(previous || %{}, %{
        "asset_credential_window_s" => %{default: 3_600, stale: :serve},
        "frame_credential_deadline_s" => %{default: 900, stale: :serve}
      })
    )
  end

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none, which would leave
  # the live checks nothing to check.
  defp claimant! do
    instance = Arca.Test.SuiteBoot.instance()
    Cyfr.Test.Lease.keep!(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-canvas-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    slot
  end

  # A successor takes the slot over; this member still believes it holds
  # it, so only the writes' own live checks stand between it and a write.
  defp take_over!(slot, rows) do
    {^rows, _} =
      Arca.Repo.update_all(Lease,
        set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1]
      )

    assert Arca.ControlPlane.held?(Arca.Test.SuiteBoot.instance())
  end
end
