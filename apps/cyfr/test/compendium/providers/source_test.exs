# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.SourceTest do
  @moduledoc """
  The `source` tool: an agent's `files(path: "entries/…")` call routes
  here, host-side, and reads and edits a local entry version's own
  source — never its version directory whole or what a build writes
  (a reagent's `reagent.wasm` and `wit/`, a tincture's `dist/`), at any
  spelling of their paths — and nothing the layout's one
  grammar (`Compendium.EntryPath.parse/1`) does not read as a local
  entry version. What that grammar refuses, every door refuses and the
  launch rule counts as no entry; a pulled entry is fork-to-modify at
  every door.
  """
  use ExUnit.Case, async: false

  alias Aqua.Hands
  alias Compendium.Providers.Source
  alias Opus.GuestStorage
  alias Prima.Authority.Blob.Edge

  @dir "entries/local/r/widget/0.1.0"
  @manifest_segments String.split(@dir, "/") ++ ["cyfr-manifest.json"]
  @actions ["tree", "read", "grep", "write", "edit", "delete"]
  @mutations ["write", "edit", "delete"]
  @guest_mutations [:write, :append, :delete]

  # A pulled entry: another publisher's version, which no door edits.
  @pulled "entries/acme/r/thing/1.0.0"

  # Files under `entries/` the layout's grammar does not read as an
  # entry's version, each for one reason.
  @off_grammar [
    # no version directory
    "entries/local/r/widget/src/lib.rs",
    "entries/local/r/notes.txt",
    # a version that is not semver
    "entries/local/r/widget/latest/src/lib.rs",
    # a letter no kind has, a kind's long word, a capital, or the letter
    # kept for scrolls
    "entries/local/x/widget/0.1.0/src/lib.rs",
    "entries/local/reagent/widget/0.1.0/src/lib.rs",
    "entries/local/R/widget/0.1.0/src/lib.rs",
    "entries/local/s/widget/0.1.0/src/lib.rs",
    # a publisher or a name the reference grammar refuses
    "entries/Local/r/widget/0.1.0/src/lib.rs",
    "entries/local/r/Widget/0.1.0/src/lib.rs",
    "entries/local/r/wid_get/0.1.0/src/lib.rs"
  ]

  # One call of `action` at `path`, carrying what every action needs.
  defp mutation(action, path) do
    %{
      "action" => action,
      "path" => path,
      "content" => "{}",
      "pattern" => "x",
      "edits" => [%{"action" => "replace", "start" => 1, "end" => 1, "content" => "{}"}]
    }
  end

  # A guest's `op` at `path`, granted every write under `entries/`; the
  # hold runs the store call, which a refused write never reaches.
  defp guest(ctx, op, path) do
    scope = %{
      ctx: ctx,
      edge: %Edge{storage: %{paths: ["entries/"], actions: ["write", "append", "delete"]}},
      limits: Prima.Limits.defaults(),
      quota: nil,
      hold: fn %{io: io} ->
        case io.() do
          :ok -> {:ok, {:confirmed, :ok}}
          {:error, _} = refused -> {:ok, {:failed, refused}}
        end
      end
    }

    GuestStorage.run(scope, op, %{"path" => path, "content" => Base.encode64("{}")})
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "source_tool_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    # The edits a test starts write under the base path: they stop before
    # it moves back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Sanctum.TestContext.local()
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    segs = String.split(@dir, "/")

    Arca.Test.UnitFixtures.lay_unit!(ctx, segs, [
      {"cyfr-manifest.json", ~s({"name":"widget"})},
      {"src/lib.rs", "fn one() {}\nfn two() {}\nfn three() {}"}
    ])

    {:ok, ctx: ctx}
  end

  describe "routing" do
    test "a files call on an entry path is canonicalised to the host-side source tool" do
      assert {:ok, %{tool: "source", action: "read"}} =
               Hands.canonical_files("read", %{"path" => "#{@dir}/src/lib.rs"})

      assert {:ok, %{tool: "source", action: "write"}} =
               Hands.canonical_files("write", %{"path" => "#{@dir}/src/lib.rs"})
    end

    test "a files call on data/ is still the files reagent" do
      assert {:ok, %{tool: "files"}} =
               Hands.canonical_files("read", %{"path" => "data/notes.txt"})
    end

    test "data/storage/ still goes to the storage hand" do
      assert {:ok, %{tool: "storage"}} =
               Hands.canonical_files("read", %{"path" => "data/storage/thing.json"})
    end
  end

  describe "scope" do
    test "another publisher's entry is not yours to read or edit", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      Arca.Test.UnitFixtures.lay_unit!(ctx, String.split(@pulled, "/"), [
        {"cyfr-manifest.json", ~s({"name":"theirs"})},
        {"src/lib.rs", "fn theirs() {}"}
      ])

      calls =
        for(path <- ["#{@pulled}/src/lib.rs", @pulled], action <- @actions, do: {action, path}) ++
          [{"tree", Path.dirname(@pulled)}]

      for {action, path} <- calls do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "'acme' is another publisher's entry"
      end

      assert {:ok, "fn theirs() {}"} =
               Arca.get(actor, String.split(@pulled, "/") ++ ["src", "lib.rs"])
    end

    test "a path the layout's grammar does not read as an entry version refuses in words",
         %{ctx: ctx} do
      for path <- @off_grammar, action <- @actions do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "'#{path}' is not an entry version's own source"
      end

      # Nothing landed in the entry the refused spellings resemble.
      assert {:ok, %{files: files}} =
               Source.handle("source", ctx, %{"action" => "tree", "path" => @dir})

      assert Enum.sort(files) == ["cyfr-manifest.json", "src/lib.rs"]
    end

    test "above a version directory, only tree reads an entry's name directory",
         %{ctx: ctx} do
      name_dir = Path.dirname(@dir)

      assert {:ok, %{files: files}} =
               Source.handle("source", ctx, %{"action" => "tree", "path" => name_dir})

      assert Enum.sort(files) == ["0.1.0/cyfr-manifest.json", "0.1.0/src/lib.rs"]

      for action <- @actions -- ["tree"] do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, name_dir)),
               "#{action} #{name_dir} was not refused"

        assert msg =~ "not an entry version's own source"
      end

      for path <- [
            "entries",
            "entries/local",
            "entries/local/r",
            "entries/local/x/widget",
            "entries/local/r/Widget"
          ],
          action <- @actions do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "not an entry version's own source"
      end
    end

    test "a call without a path names what it needs", %{ctx: ctx} do
      for args <- [%{"action" => "read"}, %{"action" => "write", "path" => 7}] do
        assert {:error, {:invalid_argument, "source needs a path"}} =
                 Source.handle("source", ctx, args)
      end
    end

    test "the compiled artifact is written by a build, not by hand, at any spelling",
         %{ctx: ctx} do
      for name <- ["reagent.wasm", "REAGENT.WASM", "Reagent.Wasm"], action <- @actions do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, "#{@dir}/#{name}")),
               "#{action} #{name} was not refused"

        assert msg =~ "written by a build"
      end
    end

    test "a reagent's wit/ is the WIT a build compiled against: read here, written by a build",
         %{ctx: ctx} do
      for wit <- ["wit", "WIT", "Wit"], action <- @mutations do
        path = "#{@dir}/#{wit}/world.wit"

        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "edit src/wit/ and compile"
      end

      # The crate's own WIT is its source.
      assert {:ok, _} =
               Source.handle("source", ctx, mutation("write", "#{@dir}/src/wit/world.wit"))
    end

    test "a tincture's dist/ is a build's output, at any spelling", %{ctx: ctx} do
      for dist <- ["dist", "DIST", "Dist"], action <- @actions do
        path = "entries/local/t/panel/0.1.0/#{dist}/index.html"

        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "build's output"
      end
    end

    test "the version directory itself is never written, edited or deleted", %{ctx: ctx} do
      for path <- [@dir, @dir <> "/", "/" <> @dir, String.replace(@dir, "/", "//")],
          action <- ["write", "edit", "delete"] do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "created and deleted whole"
      end

      assert {:ok, %{files: [_ | _]}} =
               Source.handle("source", ctx, %{"action" => "tree", "path" => @dir})

      assert {:ok, _} = Arca.get(Sanctum.Context.actor(ctx), @manifest_segments)
    end

    test "the manifest is written and edited at its own spelling, validated as the Files page's save is",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      path = "#{@dir}/cyfr-manifest.json"
      valid = ~s({"name":"widget","description":"greets"})

      assert {:ok, _} =
               Source.handle("source", ctx, %{
                 "action" => "write",
                 "path" => path,
                 "content" => valid
               })

      assert {:ok, ^valid} = Arca.get(actor, @manifest_segments)

      assert {:ok, _} =
               Source.handle("source", ctx, %{
                 "action" => "edit",
                 "path" => path,
                 "edits" => [
                   %{
                     "action" => "replace",
                     "start" => 1,
                     "end" => 1,
                     "content" => ~s({"name":"widget","description":"waves"})
                   }
                 ]
               })

      edited = ~s({"name":"widget","description":"waves"})
      assert {:ok, ^edited} = Arca.get(actor, @manifest_segments)

      for content <- ["not json", ~s({"name":"widget","bogus":1})] do
        assert {:error, {:invalid_argument, "cyfr-manifest.json: " <> _}} =
                 Source.handle("source", ctx, %{
                   "action" => "write",
                   "path" => path,
                   "content" => content
                 })
      end

      assert {:error, {:invalid_argument, "cyfr-manifest.json: " <> _}} =
               Source.handle(
                 "source",
                 ctx,
                 mutation("edit", path)
                 |> Map.put("edits", [
                   %{"action" => "replace", "start" => 1, "end" => 1, "content" => "[]"}
                 ])
               )

      assert {:ok, ^edited} = Arca.get(actor, @manifest_segments)

      assert {:ok, %{content: ^edited}} =
               Source.handle("source", ctx, %{"action" => "read", "path" => path})

      assert {:ok, %{files: files}} =
               Source.handle("source", ctx, %{"action" => "tree", "path" => @dir})

      assert "cyfr-manifest.json" in files
    end

    test "another spelling of the manifest's name is refused, so nothing lands on it unvalidated",
         %{ctx: ctx} do
      spellings = [
        "#{@dir}/CYFR-MANIFEST.JSON",
        "#{@dir}/Cyfr-Manifest.Json",
        # Fullwidth letters: the same name after compatibility normalisation.
        "#{@dir}/ｃｙｆｒ-ｍａｎｉｆｅｓｔ.ｊｓｏｎ"
      ]

      for path <- spellings, action <- ["write", "edit", "delete"] do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"

        assert msg =~ "write it as cyfr-manifest.json"
      end

      assert {:ok, ~s({"name":"widget"})} =
               Arca.get(Sanctum.Context.actor(ctx), @manifest_segments)
    end

    test "a dot or encoded segment refuses before any name is compared", %{ctx: ctx} do
      for path <- [
            "#{@dir}/./cyfr-manifest.json",
            "#{@dir}/src/../cyfr-manifest.json",
            "#{@dir}/src/%2e%2e/cyfr-manifest.json",
            "#{@dir}/.",
            "#{@dir}/src\\..\\cyfr-manifest.json"
          ],
          action <- @actions do
        assert {:error, {:invalid_argument, _msg}} =
                 Source.handle("source", ctx, mutation(action, path)),
               "#{action} #{path} was not refused"
      end

      assert {:ok, ~s({"name":"widget"})} =
               Arca.get(Sanctum.Context.actor(ctx), @manifest_segments)
    end

    test "a path outside an entry version refuses in words", %{ctx: ctx} do
      assert {:error, {:invalid_argument, msg}} =
               Source.handle("source", ctx, %{"action" => "read", "path" => "data/x.txt"})

      assert msg =~ "not an entry version's own source"
    end
  end

  describe "actions" do
    test "read, tree and grep answer over the unit's source", %{ctx: ctx} do
      assert {:ok, %{content: "fn one() {}" <> _}} =
               Source.handle("source", ctx, %{
                 "action" => "read",
                 "path" => "#{@dir}/src/lib.rs"
               })

      assert {:ok, %{files: files}} =
               Source.handle("source", ctx, %{"action" => "tree", "path" => @dir})

      assert "src/lib.rs" in files
      assert "cyfr-manifest.json" in files

      assert {:ok, %{matches: [%{file: "src/lib.rs", line: 2}]}} =
               Source.handle("source", ctx, %{
                 "action" => "grep",
                 "path" => @dir,
                 "pattern" => "fn two",
                 "include" => ".rs"
               })
    end

    test "write and edit change the source", %{ctx: ctx} do
      assert {:ok, _} =
               Source.handle("source", ctx, %{
                 "action" => "write",
                 "path" => "#{@dir}/src/new.rs",
                 "content" => "fn added() {}"
               })

      assert {:ok, %{content: "fn added() {}"}} =
               Source.handle("source", ctx, %{
                 "action" => "read",
                 "path" => "#{@dir}/src/new.rs"
               })

      assert {:ok, _} =
               Source.handle("source", ctx, %{
                 "action" => "edit",
                 "path" => "#{@dir}/src/lib.rs",
                 "edits" => [
                   %{"action" => "replace", "start" => 2, "end" => 2, "content" => "fn TWO() {}"}
                 ]
               })

      assert {:ok, %{content: content}} =
               Source.handle("source", ctx, %{
                 "action" => "read",
                 "path" => "#{@dir}/src/lib.rs"
               })

      assert content == "fn one() {}\nfn TWO() {}\nfn three() {}"
    end

    # An omitted argument never widens a change: a replace or an insert
    # that names no content is refused, and the file stays as it was,
    # never cut to an empty line.
    test "a replace or an insert with no content is refused and changes nothing", %{ctx: ctx} do
      for edit <- [
            %{"action" => "replace", "start" => 2, "end" => 2},
            %{"action" => "insert", "start" => 2}
          ] do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, %{
                   "action" => "edit",
                   "path" => "#{@dir}/src/lib.rs",
                   "edits" => [edit]
                 })

        assert msg =~ "takes start, end and content"
      end

      assert {:ok, %{content: "fn one() {}\nfn two() {}\nfn three() {}"}} =
               Source.handle("source", ctx, %{"action" => "read", "path" => "#{@dir}/src/lib.rs"})
    end

    test "an edit past the end of the file says so", %{ctx: ctx} do
      assert {:error, {:invalid_argument, msg}} =
               Source.handle("source", ctx, %{
                 "action" => "edit",
                 "path" => "#{@dir}/src/lib.rs",
                 "edits" => [%{"action" => "delete", "start" => 9, "end" => 12}]
               })

      assert msg =~ "past the end"
    end

    test "edit works on text; a binary file is written whole", %{ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          String.split(@dir, "/") ++ ["media", "icon.png"],
          <<137, 0, 1, 2>>
        )

      assert {:error, {:invalid_argument, msg}} =
               Source.handle("source", ctx, %{
                 "action" => "edit",
                 "path" => "#{@dir}/media/icon.png",
                 "edits" => [%{"action" => "delete", "start" => 1, "end" => 1}]
               })

      assert msg =~ "not text"
    end

    test "edits of one file serialize: none is lost to a concurrent one", %{ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          String.split(@dir, "/") ++ ["src", "log.txt"],
          "start"
        )

      # An edit is applied to the bytes it read and written only while they
      # are still there, and read again when another edit landed in between
      # (`Arca.Overlay.update/3`, up to five attempts, then a conflict to
      # ask again). Each attempt an editor loses is to another editor's
      # landed write, so two editors started together both land however
      # they interleave. Each attempt's bookkeeping also queues on the
      # sandbox's one shared connection, which drops a checkout that waits
      # past its queue target, so more editors on a loaded machine would be
      # answered unavailable rather than prove anything more.
      editors = 1..2

      editors
      |> Enum.map(fn i ->
        Task.async(fn ->
          Source.handle("source", ctx, %{
            "action" => "edit",
            "path" => "#{@dir}/src/log.txt",
            "edits" => [%{"action" => "insert", "start" => 2, "content" => "line #{i}"}]
          })
        end)
      end)
      |> Enum.each(&assert({:ok, _} = Task.await(&1, 10_000)))

      assert {:ok, %{content: content}} =
               Source.handle("source", ctx, %{
                 "action" => "read",
                 "path" => "#{@dir}/src/log.txt"
               })

      # Every edit is there once, below the line they all inserted under.
      assert ["start" | lines] = String.split(content, "\n")
      assert Enum.sort(lines) == Enum.map(editors, &"line #{&1}")
    end

    test "source is the agent's: the wire does not serve it", %{ctx: ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:unknown_action, "source.read"}}} =
               Sanctum.Gate.call_external("source", ctx, %{
                 "action" => "read",
                 "path" => "#{@dir}/src/lib.rs"
               })
    end
  end

  # The other doors an entry path reaches: the athanor's files and a
  # guest's storage.
  describe "one grammar at every door" do
    test "a path the grammar reads as a local version is written at every door",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      assert {:ok, _} =
               Source.handle("source", ctx, mutation("write", "#{@dir}/src/by_source.rs"))

      assert {:ok, _} = Arca.Files.write(actor, "#{@dir}/src/by_files.rs", "{}")
      assert {:ok, %{"written" => true}} = guest(ctx, :write, "#{@dir}/src/by_guest.rs")
    end

    test "a spelling with empty segments lands in the unit", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      file = String.split(@dir, "/") ++ ["src", "lib.rs"]

      for path <- [
            "entries//local/r/widget/0.1.0/src/lib.rs",
            "/entries/local/r/widget/0.1.0/src/lib.rs"
          ] do
        content = "fn written_at(#{inspect(path)}) {}"

        assert {:ok, _} =
                 Source.handle("source", ctx, %{
                   "action" => "write",
                   "path" => path,
                   "content" => content
                 })

        assert {:ok, ^content} = Arca.get(actor, file), "#{path} did not land in widget"
      end
    end

    test "a path the grammar refuses is refused at every door",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      for path <- @off_grammar do
        for action <- @mutations do
          assert {:error, {:invalid_argument, msg}} =
                   Source.handle("source", ctx, mutation(action, path))

          assert msg =~ "not an entry version's own source"
        end

        assert {:error, {:invalid_argument, msg}} = Arca.Files.write(actor, path, "{}")
        assert msg =~ "'#{path}' is outside any entry"

        for op <- @guest_mutations do
          assert {:error, {:guest_error, "storage_path_denied", msg}} = guest(ctx, op, path),
                 "a guest's #{op} of #{path} was not refused"

          assert msg =~ "must land inside a version directory"
        end
      end

      assert {:ok, %{files: files}} =
               Source.handle("source", ctx, %{"action" => "tree", "path" => @dir})

      assert Enum.sort(files) == ["cyfr-manifest.json", "src/lib.rs"]
    end

    test "a pulled entry is fork-to-modify at every door", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      file = "#{@pulled}/src/lib.rs"

      Arca.Test.UnitFixtures.lay_unit!(ctx, String.split(@pulled, "/"), [
        {"cyfr-manifest.json", ~s({"name":"theirs"})},
        {"src/lib.rs", "fn theirs() {}"}
      ])

      fork = Prima.EntryNamespace.message(:not_local_namespace, "acme")

      for action <- @mutations do
        assert {:error, {:invalid_argument, msg}} =
                 Source.handle("source", ctx, mutation(action, file))

        assert msg =~ "another publisher"
      end

      assert {:error, {:invalid_argument, msg}} = Arca.Files.write(actor, file, "{}")
      assert msg == "'#{file}': " <> fork

      for op <- @guest_mutations do
        assert {:error, {:guest_error, "storage_path_denied", ^fork}} = guest(ctx, op, file)
      end

      assert {:ok, "fn theirs() {}"} = Arca.get(actor, String.split(file, "/"))
    end
  end

  Code.require_file("../../integration/runtime/support/nested_execution_helper.exs", __DIR__)
  alias Cyfr.Test.NestedExecution, as: Probe

  # A person's own local reagent, with a schedule, a feed and a webhook on
  # it: what a delete of its manifest is measured against.
  describe "a person's entry" do
    setup do
      {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      ctx = %{ctx | origin: :interactive, athanor_id: Sanctum.Test.People.athanor!(user).id}
      Sanctum.TestContext.ready!(ctx.athanor_id)
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.ensure_roots(actor)
      name = "manifest-#{System.unique_integer([:positive])}"
      unit = Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", name, "0.1.0")

      {:ok,
       ctx: ctx,
       actor: actor,
       name: name,
       ref: "r:local.#{name}:0.1.0",
       unit: unit,
       path: Enum.join(unit ++ ["cyfr-manifest.json"], "/")}
    end

    test "a holder of source.delete deletes the manifest as the Files page's delete does", m do
      assert {:ok, _} = registered(m)
      bytes = Arca.Test.UnitFixtures.unit_file!(m.ctx, m.unit, "cyfr-manifest.json")
      :ok = Probe.publish_probe!(m.ctx, allowed_tools: ["source.delete"])
      check = registrations(m)
      assert %{schedule: "active", feed: "active", hook: true} = check.()

      run = Probe.steps([%{"call" => Probe.tool("source", "delete", %{"path" => m.path})}])

      assert {:ok, [%{"ok" => deleted}], %{status: :completed}} =
               Probe.run_probe(m.ctx, run, execution_id: Prima.UUID7.execution_id())

      assert Jason.decode!(deleted)["deleted"] == m.path
      assert {:error, :not_found} = registered(m)

      assert {:ok, _} =
               Source.handle("source", m.ctx, %{
                 "action" => "write",
                 "path" => m.path,
                 "content" => bytes
               })

      assert {:ok, _} = registered(m)
      # A last version that went takes none of its registrations with it:
      # with the manifest back, each stands as its person left it.
      assert %{schedule: "active", feed: "active", hook: true} = check.()
    end

    # Every sentence of the two scrolls this change reworded, as Aqua
    # reads it.
    for {skill, sentences} <- [
          {"builder",
           [
             "`cyfr-manifest.json` is written like any other file of the entry",
             "- Write what a manifest needs (dependencies, reach, keys)\n",
             "Read and write it with `source`; its next run asks its person for what is new."
           ]},
          {"artisan",
           [
             "`cyfr-manifest.json` is written like any other file of the entry",
             "6. Add to `cyfr-manifest.json` with `source` what the tincture uses"
           ]}
        ] do
      @skill skill
      @sentences sentences
      test "the shipped #{skill} scroll tells Aqua to change the manifest with source", m do
        :ok = Sanctum.TestContext.shipped!(m.ctx.athanor_id)

        assert {:ok, %{content: words}} =
                 Aqua.Providers.Aqua.handle("aqua", m.ctx, %{
                   "action" => "skill_get",
                   "name" => "cyfr:" <> @skill
                 })

        refute words =~ "on the Files page"
        refute words =~ "for the person to add"
        for sentence <- @sentences, do: assert(words =~ sentence, sentence)
      end
    end
  end

  defp registered(m), do: Compendium.Registry.get(m.ctx, m.name, "0.1.0", "local", "r")

  defp registrations(m) do
    {:ok, schedule} =
      Arca.CronSchedule.create(m.actor, %{
        user_id: m.ctx.user_id,
        athanor_id: m.ctx.athanor_id,
        name: "manifest-nightly",
        cron_expression: "0 3 * * *",
        reference: "r:local." <> m.name,
        resolved_reference: m.ref,
        next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        cap: 0
      })

    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => m.name,
        "label" => "Manifest feed",
        "reference" => "r:local." <> m.name,
        "function" => "api#run",
        "args" => %{},
        "interval_minutes" => 60,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    {:ok, feed} =
      Arca.CronSchedule.create_feed(m.actor, %{
        binding: binding,
        resolved_reference: m.ref,
        cap: 1000
      })

    {:ok, _} =
      Sanctum.TestContext.create_webhook(m.ctx, %{
        name: "manifest-hook",
        replay_protection: "none",
        target_ref: m.ref,
        function: "api#run"
      })

    fn ->
      {:ok, cron} = Arca.CronSchedule.get(m.actor, schedule.id)
      {:ok, hooks} = Arca.WebhookStorage.list_webhooks(m.actor)

      feed_status =
        case Arca.CronSchedule.get_feed(m.actor, feed.id) do
          {:ok, row} -> row.status
          {:error, :not_found} -> :not_found
        end

      %{
        schedule: cron.status,
        feed: feed_status,
        hook: Enum.any?(hooks, &(&1.name == "manifest-hook"))
      }
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of source declares what it answers" do
      [tool] = Source.tools()
      assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
    end

    # A caller shown one action of source learns of no other from the
    # words of its arguments and answers. Field names are no description,
    # and the tool's own description is not one of them.
    test "a view of one action names no other action in any description" do
      [tool] = Source.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        words = described(Prima.Operation.restrict(tool, [action]))
        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end

      # The answers' words are among those read: a word only an answer of
      # tree says.
      assert "sorted" in described(Prima.Operation.restrict(tool, ["tree"]))
    end

    test "each success is its declared entry", %{ctx: ctx} do
      call = fn action, args ->
        Source.handle("source", ctx, Map.put(args, "action", action))
      end

      held = &Prima.Test.Answers.assert_answer(Source, "source", &1, &2, &3)
      file = "#{@dir}/src/lib.rs"

      held.("tree", "listing", call.("tree", %{"path" => @dir}))
      held.("read", "file", call.("read", %{"path" => file}))

      assert %{count: 1} =
               held.("grep", "matches", call.("grep", %{"path" => @dir, "pattern" => "fn two"}))

      held.(
        "write",
        "written",
        call.("write", %{"path" => "#{@dir}/src/new.rs", "content" => "x"})
      )

      held.(
        "edit",
        "edited",
        call.("edit", %{
          "path" => file,
          "edits" => [
            %{"action" => "replace", "start" => 1, "end" => 1, "content" => "fn a() {}"}
          ]
        })
      )

      held.("delete", "deleted", call.("delete", %{"path" => "#{@dir}/src/new.rs"}))
    end
  end

  defp described(view) do
    [view.input_schema, Map.get(view, :output_schema)]
    |> descriptions()
    |> Enum.join(" ")
    |> String.downcase()
    |> String.split(~r/[^a-z_]+/)
  end

  defp descriptions(%{} = schema) do
    Enum.flat_map(schema, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
