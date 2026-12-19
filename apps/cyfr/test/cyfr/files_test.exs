# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.FilesTest.Store do
  @moduledoc false
  # The Local adapter, with the read of a custody copy a publication
  # starts from answering `{:error, :eio}` while held: an acceptance
  # commits and its publication waits for the next sweep. And, while
  # armed, the store of a guest object named `last.txt` answers `{:error,
  # :eio}` (`:refuse`), kills its caller once its bytes landed (`:kill`),
  # or runs a function once they landed and answers `:ok` (`{:run, fun}`)
  # or `{:error, :eio}` (`{:run_and_refuse, fun}`): a move's store, between
  # its read and its publish. A function runs once in the process that
  # armed store reaches, since the write it makes may store a `last.txt`
  # of its own. A test arms it through `Prima.Test.Env` at `armed/0`.
  use Arca.Storage.TestDouble

  @held {__MODULE__, :held}
  @armed {__MODULE__, :armed}

  def hold, do: :persistent_term.put(@held, true)
  def release, do: :persistent_term.erase(@held)
  def armed, do: @armed

  def last_modified(actor, path), do: Arca.Adapters.Local.last_modified(actor, path)

  def get(actor, ["payloads", "receipts" | _] = path) do
    if :persistent_term.get(@held, false), do: {:error, :eio}, else: super(actor, path)
  end

  def get(actor, path), do: super(actor, path)

  def put(actor, ["objects", _generation, "data" | _] = key, content) do
    case List.last(key) == "last.txt" and :persistent_term.get(@armed, nil) do
      :refuse ->
        {:error, :eio}

      :kill ->
        :ok = super(actor, key, content)
        Process.exit(self(), :kill)

      {run, fun} when run in [:run, :run_and_refuse] ->
        :ok = super(actor, key, content)

        unless Process.put({__MODULE__, :ran}, true), do: fun.()

        if run == :run, do: :ok, else: {:error, :eio}

      _unarmed ->
        super(actor, key, content)
    end
  end

  def put(actor, path, content), do: super(actor, path, content)
end

defmodule Arca.FilesTest do
  @moduledoc """
  The athanor's files as a person sees them (`Arca.Files`): the folders
  are the layout's console tier, the server's own storage has no name,
  `data/` is open, the shaped folders take edits only inside a unit, and
  the read-only folders take none. Every operation takes the actor and
  refuses one with no athanor before touching storage. A copy another
  person sent lands in `data/` from the recipient's own custody, beside
  whatever the recipient keeps there.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Files

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  @shipped ["entries", "local", "r", "shelf", "1.0.0"]
  @notes_read "'notes/' is read here and written on its own page"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "files_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")

    prev_seed = Application.fetch_env!(:arca, :seed_path)
    # The suite's CYFR stores under this test's own root (the storage seam).
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Application.put_env(:arca, :seed_path, seed)

    Arca.Test.UnitFixtures.seed_entry!("r", "local", "shelf", "1.0.0",
      manifest: %{"version" => "1.0.0", "description" => "shipped"},
      wasm: @valid_wasm
    )

    crew = Path.join([seed, "aqua", "crew"])
    File.mkdir_p!(crew)
    File.write!(Path.join([seed, "aqua", "aqua.md"]), "---\ntitle: A\n---\n\nsoul\n")
    File.write!(Path.join(crew, "scribe.md"), "---\ntitle: Scribe\n---\n")

    on_exit(fn ->
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(base)
    end)

    ctx = Sanctum.TestContext.local()
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.ensure_roots(actor)
    {:ok, ctx: ctx, actor: actor}
  end

  # A store that cannot answer answers its error, never "may be deleted".
  test "the delete's own check answers a closed activation as an error", %{actor: actor} do
    closed = %{actor.instance | activation: Prima.Instance.new_activation()}
    refute Arca.Instance.open?(closed)
    closed = %{actor | instance: closed}

    assert Arca.Overlay.deletion(closed, ~w(aqua aqua.md)) == {:error, :instance_closed}
    assert Files.deletion(closed, "aqua/aqua.md") == {:error, {:unavailable, "Storage"}}
  end

  test "the folders are the layout's console tier, and the server's own storage has no name",
       %{actor: actor} do
    assert Files.folders() == [
             %{name: "data", tier: :open},
             %{name: "aqua", tier: :shaped},
             %{name: "entries", tier: :shaped},
             %{name: "threads", tier: :removable},
             %{name: "notes", tier: :read}
           ]

    assert {:ok, %{path: "", tier: nil, entries: entries}} = Files.list(actor, "")
    assert Enum.map(entries, & &1.name) == ~w(data aqua entries threads notes)
    assert Enum.all?(entries, &(&1.kind == :dir))

    for hidden <- ["payloads", "guest", "seed", "cache", "system", "secret"] do
      assert {:error, {:not_found, "Folder", ^hidden}} = Files.list(actor, hidden)
      assert {:error, {:not_found, "Folder", ^hidden}} = Files.read(actor, hidden <> "/x.txt")

      assert {:error, {:not_found, "Folder", ^hidden}} =
               Files.write(actor, hidden <> "/x.txt", "x")
    end
  end

  test "data/ is open: write, list with sizes, read, delete a file, delete a folder", %{
    actor: actor
  } do
    assert {:ok, %{written: "data/reports/q3.csv", size: 8}} =
             Files.write(actor, "data/reports/q3.csv", "a,b\n1,2\n")

    assert {:ok, %{written: "data/reports/logo.bin", size: 3}} =
             Files.write(actor, "data/reports/logo.bin", Base.encode64(<<0, 255, 1>>), "base64")

    assert {:ok,
            %{path: "data", tier: :open, entries: [%{name: "reports", kind: :dir, size: nil}]}} =
             Files.list(actor, "data")

    assert {:ok, %{path: "data/reports", entries: entries}} = Files.list(actor, "data/reports/")

    assert entries == [
             %{name: "logo.bin", kind: :file, size: 3, delete_refused: nil},
             %{name: "q3.csv", kind: :file, size: 8, delete_refused: nil}
           ]

    assert {:ok, %{content: "a,b\n1,2\n", encoding: "utf8", size: 8, path: "data/reports/q3.csv"}} =
             Files.read(actor, "data/reports/q3.csv")

    assert {:ok, %{content: encoded, encoding: "base64"}} =
             Files.read(actor, "data/reports/logo.bin")

    assert Base.decode64!(encoded) == <<0, 255, 1>>

    assert {:ok, %{deleted: "data/reports/q3.csv"}} = Files.delete(actor, "data/reports/q3.csv")

    assert {:error, {:not_found, "File", "data/reports/q3.csv"}} =
             Files.read(actor, "data/reports/q3.csv")

    assert {:error, {:not_found, "File", "data/reports/q3.csv"}} =
             Files.delete(actor, "data/reports/q3.csv")

    assert {:ok, %{deleted: "data/reports"}} = Files.delete(actor, "data/reports")
    assert {:ok, %{entries: []}} = Files.list(actor, "data")

    # The folder itself is a place, not a file.
    assert {:error, {:invalid_argument, msg}} = Files.write(actor, "data", "x")
    assert msg =~ "is a folder"
    assert {:error, {:invalid_argument, msg}} = Files.read(actor, "")
    assert msg =~ "inside a folder"
  end

  describe "a move" do
    test "lands a file in its new folder and not its old one, with the read threads it was " <>
           "written with",
         %{actor: actor} do
      :ok = Arca.put(actor, ["data", "inbox", "q3.csv"], "a,b\n", threads: ["thr_inbox"])

      assert Files.move(actor, "data/inbox/q3.csv", "data/reports/q3.csv") ==
               {:ok, %{moved: "data/inbox/q3.csv", to: "data/reports/q3.csv"}}

      assert Files.read(actor, "data/reports/q3.csv") ==
               {:ok,
                %{
                  path: "data/reports/q3.csv",
                  size: 4,
                  content: "a,b\n",
                  encoding: "utf8",
                  read_threads: ["thr_inbox"]
                }}

      assert Files.read(actor, "data/inbox/q3.csv") ==
               {:error, {:not_found, "File", "data/inbox/q3.csv"}}

      assert Files.list(actor, "data") ==
               {:ok,
                %{
                  path: "data",
                  tier: :open,
                  entries: [%{name: "reports", kind: :dir, size: nil, delete_refused: nil}],
                  truncated: false
                }}

      # A rename is a move within one folder.
      assert Files.move(actor, "data/reports/q3.csv", "data/reports/q4.csv") ==
               {:ok, %{moved: "data/reports/q3.csv", to: "data/reports/q4.csv"}}

      assert {:ok, %{entries: [%{name: "q4.csv", kind: :file, size: 4}]}} =
               Files.list(actor, "data/reports")
    end

    test "takes a folder with everything in it", %{actor: actor} do
      {:ok, _} = Files.write(actor, "data/a/one.txt", "1")
      {:ok, _} = Files.write(actor, "data/a/deep/two.txt", "22")

      assert Files.move(actor, "data/a", "data/b") ==
               {:ok, %{moved: "data/a", to: "data/b"}}

      assert {:ok, %{content: "1"}} = Files.read(actor, "data/b/one.txt")
      assert {:ok, %{content: "22"}} = Files.read(actor, "data/b/deep/two.txt")

      assert {:ok, %{entries: [%{name: "b", kind: :dir, size: nil}]}} =
               Files.list(actor, "data")
    end

    test "is refused onto anything that exists, into itself, or outside data/, " <>
           "with both places as they were",
         %{actor: actor} do
      {:ok, _} = Files.write(actor, "data/a.txt", "a")
      {:ok, _} = Files.write(actor, "data/b.txt", "b")
      {:ok, _} = Files.write(actor, "data/f/c.txt", "c")

      assert Files.move(actor, "data/a.txt", "data/b.txt") ==
               {:error, {:conflict, "'data/b.txt' already exists — choose another name"}}

      assert Files.move(actor, "data/a.txt", "data/f") ==
               {:error, {:conflict, "'data/f' already exists — choose another name"}}

      assert Files.move(actor, "data/a.txt", "data/b.txt/a.txt") ==
               {:error,
                {:conflict,
                 "'data/b.txt/a.txt' cannot go there: a file and a folder would share a name"}}

      assert Files.move(actor, "data/f", "data/f/g") ==
               {:error, {:invalid_argument, "'data/f' cannot move inside itself"}}

      assert Files.move(actor, "data/a.txt", "data/a.txt/") ==
               {:error, {:invalid_argument, "'data/a.txt' is already there"}}

      assert Files.move(actor, "data/none.txt", "data/some.txt") ==
               {:error, {:not_found, "File", "data/none.txt"}}

      for {from, to, outside} <- [
            {"data/a.txt", "notes/a.txt", "notes/a.txt"},
            {"data/a.txt", "entries/local/r/shelf/1.0.0/a.txt",
             "entries/local/r/shelf/1.0.0/a.txt"},
            {"threads/t/x.bin", "data/x.bin", "threads/t/x.bin"},
            {"entries/local/r/shelf/1.0.0", "data/shelf", "entries/local/r/shelf/1.0.0"}
          ] do
        assert Files.move(actor, from, to) ==
                 {:error,
                  {:invalid_argument,
                   "'#{outside}' is outside data/ — files and folders move and rename only within data/"}}
      end

      assert {:error, {:invalid_argument, _}} = Files.move(actor, "data/a.txt", "data/../a")

      assert {:ok, %{content: "a"}} = Files.read(actor, "data/a.txt")
      assert {:ok, %{content: "b"}} = Files.read(actor, "data/b.txt")
      assert {:ok, %{content: "c"}} = Files.read(actor, "data/f/c.txt")
      refute Arca.exists?(actor, ["data", "shelf"])

      tenantless = %{actor | athanor_id: nil}
      assert Files.move(tenantless, "data/a.txt", "data/z.txt") == {:error, :missing_tenant}
    end

    test "lands only what Write would accept: a file past Write's limit stays where it is",
         %{actor: actor} do
      big = :binary.copy(<<0>>, Files.max_write() + 1)
      :ok = Arca.put(actor, ["data", "big.bin"], big)

      assert Files.write(actor, "data/again.bin", Base.encode64(big), "base64") ==
               {:error, {:invalid_argument, "A write is at most #{Files.max_write()} bytes"}}

      assert Files.move(actor, "data/big.bin", "data/moved.bin") ==
               {:error, {:invalid_argument, "A write is at most #{Files.max_write()} bytes"}}

      assert Arca.exists?(actor, ["data", "big.bin"])
      refute Arca.exists?(actor, ["data", "moved.bin"])
    end

    test "from outside data/ is refused before anything is stored", %{actor: actor} do
      assert {:ok, %{content: soul}} = Files.read(actor, "aqua/aqua.md")

      assert Files.move(actor, "aqua/aqua.md", "data/aqua.md") ==
               {:error,
                {:invalid_argument,
                 "'aqua/aqua.md' is outside data/ — files and folders move and rename only within data/"}}

      assert generations(actor, "data/aqua.md") == []
      assert {:ok, %{content: ^soul}} = Files.read(actor, "aqua/aqua.md")
    end

    test "says so when the source is replaced between its read and its publish, losing nothing",
         %{actor: actor} do
      armed!()
      {:ok, _} = Files.write(actor, "data/last.txt", "first")

      arm!({:run, fn -> {:ok, _} = Files.write(actor, "data/last.txt", "second") end})

      assert Files.move(actor, "data/last.txt", "data/moved/last.txt") ==
               {:error,
                {:conflict,
                 "'data/last.txt' changed while it was moving — nothing moved; try again"}}

      assert {:ok, %{content: "second"}} = Files.read(actor, "data/last.txt")
      refute Arca.exists?(actor, ["data", "moved", "last.txt"])

      # A folder: a file added under it meanwhile is not left behind.
      {:ok, _} = Files.write(actor, "data/batch/a.txt", "a")
      {:ok, _} = Files.write(actor, "data/batch/last.txt", "l")

      arm!({:run, fn -> {:ok, _} = Files.write(actor, "data/batch/new.txt", "n") end})

      assert Files.move(actor, "data/batch", "data/moved") ==
               {:error,
                {:conflict, "'data/batch' changed while it was moving — nothing moved; try again"}}

      for {name, content} <- [{"a.txt", "a"}, {"last.txt", "l"}, {"new.txt", "n"}] do
        assert {:ok, %{content: ^content}} = Files.read(actor, "data/batch/" <> name)
      end

      refute Arca.exists?(actor, ["data", "moved", "a.txt"])
    end

    test "is refused when its destination appears meanwhile, and that writer's file stays",
         %{actor: actor} do
      armed!()
      {:ok, _} = Files.write(actor, "data/src/last.txt", "mine")

      arm!({:run, fn -> {:ok, _} = Files.write(actor, "data/dest/last.txt", "theirs") end})

      assert Files.move(actor, "data/src", "data/dest") ==
               {:error, {:conflict, "'data/dest' already exists — choose another name"}}

      assert {:ok, %{content: "theirs"}} = Files.read(actor, "data/dest/last.txt")
      assert {:ok, %{content: "mine"}} = Files.read(actor, "data/src/last.txt")

      # Any file under the destination, not only one the move lands on.
      {:ok, _} = Files.write(actor, "data/lone/last.txt", "lone")

      arm!({:run, fn -> {:ok, _} = Files.write(actor, "data/folder/unrelated.txt", "u") end})

      assert Files.move(actor, "data/lone", "data/folder") ==
               {:error, {:conflict, "'data/folder' already exists — choose another name"}}

      assert {:ok, %{content: "u"}} = Files.read(actor, "data/folder/unrelated.txt")
      refute Arca.exists?(actor, ["data", "folder", "last.txt"])
      assert {:ok, %{content: "lone"}} = Files.read(actor, "data/lone/last.txt")

      # A file written at the destination meanwhile, then a store that
      # fails: nothing of the move is published, and nothing is taken back
      # by path, so that writer's file stays.
      {:ok, _} = Files.write(actor, "data/two/a.txt", "a")
      {:ok, _} = Files.write(actor, "data/two/last.txt", "l")

      arm!(
        {:run_and_refuse, fn -> {:ok, _} = Files.write(actor, "data/there/a.txt", "theirs") end}
      )

      assert Files.move(actor, "data/two", "data/there") == {:error, {:unavailable, "Storage"}}
      assert {:ok, %{content: "theirs"}} = Files.read(actor, "data/there/a.txt")
      refute Arca.exists?(actor, ["data", "there", "last.txt"])
      assert {:ok, %{content: "a"}} = Files.read(actor, "data/two/a.txt")
      assert {:ok, %{content: "l"}} = Files.read(actor, "data/two/last.txt")
    end

    test "stopped by a failed store or its process's death leaves the source whole and the " <>
           "destination absent, and retention collects what it marked",
         %{actor: actor} do
      armed!()
      {:ok, _} = Files.write(actor, "data/batch/a.txt", "a")
      {:ok, _} = Files.write(actor, "data/batch/last.txt", "l")

      arm!(:refuse)
      assert Files.move(actor, "data/batch", "data/moved") == {:error, {:unavailable, "Storage"}}

      arm!(:kill)
      {pid, ref} = spawn_monitor(fn -> Files.move(actor, "data/batch", "data/gone") end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000

      for folder <- ~w(moved gone) do
        assert Files.list(actor, "data/" <> folder) ==
                 {:ok, %{path: "data/" <> folder, tier: :open, entries: [], truncated: false}}
      end

      assert {:ok, %{content: "a"}} = Files.read(actor, "data/batch/a.txt")
      assert {:ok, %{content: "l"}} = Files.read(actor, "data/batch/last.txt")

      # Their marks never publish; past the settling window of a write with
      # no attempt, retention collects them as any abandoned mark.
      marked =
        for folder <- ~w(moved gone), name <- ~w(a.txt last.txt), do: "data/#{folder}/#{name}"

      assert Enum.all?(marked, &(generations(actor, &1) != []))

      {4, _} =
        Arca.Repo.update_all(
          from(g in Arca.Schemas.ObjectGeneration,
            where: g.athanor_id == ^actor.athanor_id and g.path in ^marked
          ),
          set: [marked_at: DateTime.add(DateTime.utc_now(), -40, :day)]
        )

      assert {:ok, 4} =
               Arca.ObjectRevisions.collect(
                 actor,
                 DateTime.add(DateTime.utc_now(), -30, :day),
                 false
               )

      assert Enum.all?(marked, &(generations(actor, &1) == []))
      assert {:ok, %{content: "a"}} = Files.read(actor, "data/batch/a.txt")
    end

    test "never reaches another athanor's files", %{actor: actor} do
      other = person!("o", System.unique_integer([:positive]))
      {:ok, _} = Files.write(other.actor, "data/x.txt", "theirs")
      {:ok, _} = Files.write(actor, "data/y.txt", "mine")

      assert Files.move(actor, "data/x.txt", "data/z.txt") ==
               {:error, {:not_found, "File", "data/x.txt"}}

      assert Files.move(actor, "data/y.txt", "data/x.txt") ==
               {:ok, %{moved: "data/y.txt", to: "data/x.txt"}}

      assert {:ok, %{content: "mine"}} = Files.read(actor, "data/x.txt")
      assert {:ok, %{content: "theirs"}} = Files.read(other.actor, "data/x.txt")
      refute Arca.exists?(other.actor, ["data", "z.txt"])
      refute Arca.exists?(other.actor, ["data", "y.txt"])
    end
  end

  # The store double in place of the configured adapter for one test.
  defp armed!,
    do: Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Arca.FilesTest.Store)

  # How the double's next store of a `last.txt` behaves, run anew.
  defp arm!(how) do
    Process.delete({Arca.FilesTest.Store, :ran})
    Prima.Test.Env.put_persistent_term(Arca.FilesTest.Store.armed(), how)
  end

  defp generations(actor, path) do
    Arca.Repo.all(
      from(g in Arca.Schemas.ObjectGeneration,
        where: g.athanor_id == ^actor.athanor_id and g.path == ^path,
        select: g.generation
      )
    )
  end

  test "a path is checked before it is looked at", %{actor: actor} do
    assert {:error, {:invalid_argument, _}} = Files.read(actor, "data/../aqua/aqua.md")
    assert {:error, {:invalid_argument, _}} = Files.write(actor, "data/a\\b.txt", "x")
    assert {:error, {:invalid_argument, msg}} = Files.write(actor, "data/x.txt", "nope", "hex")
    assert msg =~ "encoding"
    assert {:error, {:invalid_argument, _}} = Files.write(actor, "data/x.txt", "@@@", "base64")

    assert {:error, {:invalid_argument, msg}} =
             Files.write(actor, "data/big.bin", String.duplicate("x", Files.max_write() + 1))

    assert msg =~ "at most"
  end

  test "notes/ is listed and read, never written or deleted", %{actor: actor} do
    assert {:ok, %{tier: :read, entries: []}} = Files.list(actor, "notes")
    note!(actor, "notes/plan.md", "the plan")

    assert {:error, {:invalid_argument, msg}} = Files.write(actor, "notes/plan.md", "x")
    assert msg =~ "read here"

    assert {:error, {:invalid_argument, msg}} = Files.delete(actor, "notes/plan.md")
    assert msg =~ "read here"
    assert {:ok, %{content: "the plan"}} = Files.read(actor, "notes/plan.md")
  end

  describe "threads/" do
    test "is listed and read; a file, a message's folder and a thread's folder are deleted",
         %{actor: actor} do
      thread_file!(actor, "threads/t1/m1/0-a.png", "png")
      thread_file!(actor, "threads/t1/m1/1-b.txt", "text")
      thread_file!(actor, "threads/t1/m2/0-c.txt", "c")
      thread_file!(actor, "threads/t2/m3/0-d.txt", "d")

      assert {:ok, %{tier: :removable, entries: threads}} = Files.list(actor, "threads")
      assert Enum.map(threads, & &1.name) == ["t1", "t2"]
      assert {:ok, %{content: "text"}} = Files.read(actor, "threads/t1/m1/1-b.txt")

      assert Files.delete(actor, "threads/t1/m1/0-a.png") ==
               {:ok, %{deleted: "threads/t1/m1/0-a.png"}}

      refute Arca.exists?(actor, ["threads", "t1", "m1", "0-a.png"])
      assert {:ok, %{entries: [%{name: "1-b.txt"}]}} = Files.list(actor, "threads/t1/m1")

      assert Files.delete(actor, "threads/t1/m1") == {:ok, %{deleted: "threads/t1/m1"}}
      assert {:ok, %{entries: [%{name: "m2"}]}} = Files.list(actor, "threads/t1")

      assert Files.delete(actor, "threads/t1") == {:ok, %{deleted: "threads/t1"}}
      assert {:ok, %{entries: [%{name: "t2"}]}} = Files.list(actor, "threads")
      refute Arca.exists?(actor, ["threads", "t1", "m2", "0-c.txt"])
      assert {:ok, %{content: "d"}} = Files.read(actor, "threads/t2/m3/0-d.txt")

      assert Files.delete(actor, "threads/t1") == {:error, {:not_found, "File", "threads/t1"}}
    end

    test "itself is not deleted, and nothing is written or moved into it", %{actor: actor} do
      thread_file!(actor, "threads/t1/m1/0-a.txt", "kept")
      {:ok, _} = Files.write(actor, "data/a.txt", "a")

      for folder <- ["threads", "threads/"] do
        assert {:error, {:invalid_argument, msg}} = Files.delete(actor, folder)
        assert msg =~ "is a folder"
      end

      for path <- ["threads/t1/m1/0-a.txt", "threads/t1/m1/new.txt"] do
        assert {:error, {:invalid_argument, msg}} = Files.write(actor, path, "x")
        assert msg =~ "written by the threads its files belong to"

        assert {:error, {:invalid_argument, _}} =
                 Files.update(actor, path, fn text -> {:ok, text <> "x"} end)
      end

      assert {:error, {:invalid_argument, msg}} =
               Files.move(actor, "data/a.txt", "threads/t1/a.txt")

      assert msg =~ "outside data/"

      assert {:error, {:invalid_argument, _}} =
               Files.move(actor, "threads/t1/m1/0-a.txt", "threads/t1/m1/1-a.txt")

      assert {:ok, %{content: "kept"}} = Files.read(actor, "threads/t1/m1/0-a.txt")
      refute Arca.exists?(actor, ["threads", "t1", "m1", "new.txt"])
      refute Arca.exists?(actor, ["threads", "t1", "a.txt"])
      assert {:ok, %{content: "a"}} = Files.read(actor, "data/a.txt")
    end

    test "never reaches another athanor's thread files", %{actor: actor} do
      other = person!("t", System.unique_integer([:positive]))
      thread_file!(other.actor, "threads/t1/m1/0-a.txt", "theirs")

      assert Files.delete(actor, "threads/t1/m1/0-a.txt") ==
               {:error, {:not_found, "File", "threads/t1/m1/0-a.txt"}}

      assert Files.delete(actor, "threads/t1") == {:error, {:not_found, "File", "threads/t1"}}
      assert {:ok, %{entries: []}} = Files.list(actor, "threads")
      assert {:ok, %{content: "theirs"}} = Files.read(other.actor, "threads/t1/m1/0-a.txt")
    end

    test "a path is checked before anything goes, and a missing one is not found", %{
      actor: actor
    } do
      thread_file!(actor, "threads/t1/m1/0-a.txt", "kept")
      {:ok, _} = Files.write(actor, "data/a.txt", "a")

      for path <- ["threads/../data/a.txt", "threads/t1/../../data", "threads/t1/m1/a\\b"] do
        assert {:error, {:invalid_argument, _}} = Files.delete(actor, path)
      end

      assert {:error, {:not_found, "File", "threads/t9"}} = Files.delete(actor, "threads/t9")

      # A name spelled like an in-flight write is storage's own; it is no
      # file of a thread, and refused without anything going.
      assert {:error, _refused} = Files.delete(actor, "threads/t1/m1/0-a.txt.tmp.1")

      assert {:ok, %{content: "kept"}} = Files.read(actor, "threads/t1/m1/0-a.txt")
      assert {:ok, %{content: "a"}} = Files.read(actor, "data/a.txt")
    end

    test "a thread's folder deleted before its thread, or after, ends the same: no rows, no " <>
           "bytes, nothing refused",
         %{actor: actor} do
      {:ok, first} = Arca.Test.Days.thread(actor)
      {:ok, second} = Arca.Test.Days.thread(actor)
      thread_file!(actor, "threads/#{first.id}/m1/0-a.txt", "a")
      thread_file!(actor, "threads/#{second.id}/m1/0-b.txt", "b")

      # Files first, then the thread.
      assert {:ok, _} = Files.delete(actor, "threads/#{first.id}")
      assert {:ok, _} = Arca.Test.Deletion.delete(actor, first.id)

      # The thread first, then Files: its folder went with it.
      assert {:ok, _} = Arca.Test.Deletion.delete(actor, second.id)
      expected = "threads/#{second.id}"
      assert {:error, {:not_found, "File", ^expected}} = Files.delete(actor, expected)

      # Retention's leg after a delete from Files finds nothing to reclaim.
      thread_file!(actor, "threads/t-orphan/m1/0-c.txt", "c")
      assert {:ok, _} = Files.delete(actor, "threads/t-orphan")
      assert {:ok, 0} = Arca.ThreadStorage.sweep_orphaned_blobs(actor)
      assert {:ok, %{entries: []}} = Files.list(actor, "threads")
    end

    test "a deleted thread's folder releases its bytes against the storage cap", %{actor: actor} do
      thread_file!(actor, "threads/t1/m1/0-a.bin", :binary.copy("a", 1_000))
      Arca.Usage.invalidate(actor)
      {:ok, before} = Arca.Usage.athanor_bytes(actor)

      # Room for 500 more bytes: the 1,000 the thread holds are what blocks a write of 800.
      Cyfr.Test.Settings.put("athanor_storage_bytes", before + 500)
      big = :binary.copy("b", 800)

      assert {:error, {:invalid_argument, msg}} = Files.write(actor, "data/b.bin", big)
      assert msg =~ "at its limit"

      assert {:ok, _} = Files.delete(actor, "threads/t1")
      assert {:ok, bytes} = Arca.Usage.athanor_bytes(actor)
      assert bytes == before - 1_000

      assert {:ok, %{size: 800}} = Files.write(actor, "data/b.bin", big)
    end
  end

  test "notes/ is served from the fenced documents: listed with sizes, read, and never written",
       %{actor: actor} do
    note!(actor, "notes/plan.md", "the plan")
    note!(actor, "notes/about-you.md", "me")
    # Neither a document outside the folder nor a stray object under the
    # storage root of the same name is a note.
    note!(actor, "notes-old/elsewhere.md", "not here")
    :ok = Arca.put(actor, ["notes", "stray.md"], "a file, not a note")

    assert {:ok, %{tier: :read, entries: entries, truncated: false}} = Files.list(actor, "notes")

    assert entries == [
             %{name: "about-you.md", kind: :file, size: 2, delete_refused: @notes_read},
             %{name: "plan.md", kind: :file, size: 8, delete_refused: @notes_read}
           ]

    assert {:ok, %{content: "the plan", encoding: "utf8", size: 8}} =
             Files.read(actor, "notes/plan.md")

    assert {:error, {:not_found, "File", "notes/stray.md"}} = Files.read(actor, "notes/stray.md")
    assert {:error, {:invalid_argument, msg}} = Files.list(actor, "notes/plan.md")
    assert msg =~ "is a file"
    assert {:error, {:invalid_argument, _}} = Files.write(actor, "notes/plan.md", "x")
    assert {:error, {:invalid_argument, _}} = Files.delete(actor, "notes/plan.md")
    assert {:ok, %{content: "the plan"}} = Files.read(actor, "notes/plan.md")
  end

  test "entries/ is shaped: edits land only inside a local unit, and a shipped unit is never deleted",
       %{actor: actor} do
    assert {:ok, %{tier: :shaped}} = Files.list(actor, "entries")

    assert {:ok, %{entries: [%{name: "1.0.0", kind: :dir}]}} =
             Files.list(actor, "entries/local/r/shelf")

    # Outside any unit: nothing lands, whatever the name.
    assert {:error, {:invalid_argument, msg}} = Files.write(actor, "entries/notes.txt", "x")
    assert msg =~ "outside any reagent or tincture"
    assert msg =~ "in the Compendium, under Settings"
    refute msg =~ "Mode"

    assert {:error, {:invalid_argument, _}} =
             Files.write(actor, "entries/local/r/shelf/README.md", "x")

    # Inside the shipped copy: an edit, and the unit is still the shipped one.
    assert {:ok, %{written: "entries/local/r/shelf/1.0.0/notes.txt"}} =
             Files.write(actor, "entries/local/r/shelf/1.0.0/notes.txt", "mine")

    assert Arca.Overlay.unit_status(actor, @shipped) == {:ok, :shipped}
    assert {:ok, true} = Arca.Overlay.edited?(actor, @shipped)

    # A file inside goes; the unit whole does not.
    assert {:ok, _} = Files.delete(actor, "entries/local/r/shelf/1.0.0/notes.txt")

    assert {:error, {:invalid_argument, msg}} =
             Files.delete(actor, "entries/local/r/shelf/1.0.0")

    assert msg =~ "comes with CYFR and cannot be deleted"

    assert {:error, {:invalid_argument, msg}} = Files.delete(actor, "entries/local/r")
    assert msg == "'entries/local/r' holds reagents and tinctures — remove them one at a time"

    # A pulled entry is fork-to-modify.
    assert {:error, {:invalid_argument, msg}} =
             Files.write(actor, "entries/acme/r/theirs/1.0.0/notes.txt", "x")

    assert msg =~ "fork into local/"

    # An entry is created by its own verbs, never laid by writes: a
    # write into one no committed row names is refused, and says so.
    assert {:error, :no_unit} =
             Files.write(
               actor,
               "entries/local/r/mine/0.1.0/reagent.wasm",
               Base.encode64(@valid_wasm),
               "base64"
             )

    assert Prima.Refusal.message(:no_unit) =~ "scaffold, pull, fork or publish"

    # The athanor's own unit: landed by its commit, written into, and
    # deleted whole.
    Arca.Test.UnitFixtures.lay_unit!(
      Sanctum.TestContext.local(),
      ["entries", "local", "r", "mine", "0.1.0"],
      [
        {"reagent.wasm", @valid_wasm},
        {"cyfr-manifest.json", ~s({"version":"0.1.0"})}
      ]
    )

    assert {:ok, _} =
             Files.write(
               actor,
               "entries/local/r/mine/0.1.0/cyfr-manifest.json",
               ~s({"version":"0.1.0","description":"mine"})
             )

    assert {:ok, %{entries: [%{name: "mine"}, %{name: "shelf"}]}} =
             Files.list(actor, "entries/local/r")

    assert {:ok, %{deleted: "entries/local/r/mine/0.1.0"}} =
             Files.delete(actor, "entries/local/r/mine/0.1.0")
  end

  test "an edit inside an entry keeps its row in step with the tree", %{
    ctx: ctx,
    actor: actor
  } do
    {:ok, _} = Compendium.Registry.register_from_arca(ctx, @shipped)
    {:ok, before} = Compendium.Registry.get(ctx, "shelf", "1.0.0", "local", "r")
    assert before.description == "shipped"

    manifest = ~s({"version":"1.0.0","description":"edited here"})

    assert {:ok, _} =
             Files.write(
               actor,
               "entries/local/r/shelf/1.0.0/cyfr-manifest.json",
               manifest
             )

    {:ok, row} = Compendium.Registry.get(ctx, "shelf", "1.0.0", "local", "r")
    assert row.description == "edited here"
  end

  test "an edit of a crew member is what the agent index answers next, with nothing delivered", %{
    ctx: ctx,
    actor: actor
  } do
    assert {:ok, _} =
             Files.write(actor, "aqua/crew/courier.md", "---\ntitle: Courier\n---\n")

    assert {:ok, rows} = Aqua.Files.Index.list(ctx)
    courier = Enum.find(rows, &(&1.name == "courier"))
    assert courier

    assert {:ok, _} =
             Files.write(
               actor,
               "aqua/crew/courier.md",
               "---\ntitle: Courier\ndisabled: true\n---\n"
             )

    assert {:ok, rows} = Aqua.Files.Index.list(ctx)
    assert %{disabled: true} = Enum.find(rows, &(&1.name == "courier"))
  end

  test "aqua/ is shaped: the soul, a crew member and a scroll are edited in place; nothing else lands",
       %{actor: actor} do
    assert {:ok, %{tier: :shaped, entries: entries}} = Files.list(actor, "aqua")
    assert Enum.map(entries, & &1.name) == ["crew", "aqua.md"]

    assert {:ok, %{content: "---\ntitle: Scribe\n---\n"}} =
             Files.read(actor, "aqua/crew/scribe.md")

    assert {:ok, _} = Files.write(actor, "aqua/crew/scribe.md", "---\ntitle: Ours\n---\n")

    assert {:ok, %{content: "---\ntitle: Ours\n---\n"}} =
             Files.read(actor, "aqua/crew/scribe.md")

    assert {:error, {:invalid_argument, msg}} = Files.write(actor, "aqua/crew/notes.txt", "x")
    assert msg =~ "is none of Aqua's files: Aqua's instructions are aqua/aqua.md"
    refute msg =~ ~r/\bunit\b|soul/

    assert {:error, {:invalid_argument, _}} =
             Files.write(actor, "aqua/crew/scribe.md/inner.txt", "x")

    assert {:error, {:invalid_argument, msg}} = Files.delete(actor, "aqua/crew/scribe.md")
    assert msg =~ "comes with CYFR and cannot be deleted"

    # The athanor's own crew member and scroll go by the same door.
    assert {:ok, _} = Files.write(actor, "aqua/crew/mine.md", "---\ntitle: Mine\n---\n")

    assert {:ok, _} =
             Files.write(
               actor,
               "aqua/scrolls/mine/skills/pdf/SKILL.md",
               "---\nname: pdf\n---\n\npdf\n"
             )

    assert {:ok, %{deleted: "aqua/crew/mine.md"}} = Files.delete(actor, "aqua/crew/mine.md")

    assert {:ok, %{deleted: "aqua/scrolls/mine/skills/pdf"}} =
             Files.delete(actor, "aqua/scrolls/mine/skills/pdf")
  end

  test "locate/2 names the bytes the download route streams, in any shown folder", %{
    actor: actor
  } do
    assert {:ok, ["data", "a", "b.txt"], :open} = Files.locate(actor, "data/a/b.txt")

    # A note is a document: its bytes are the staged ones it names, and a
    # note nothing holds has no bytes to stream.
    assert {:error, {:not_found, "File", "notes/plan.md"}} = Files.locate(actor, "notes/plan.md")
    staged = note!(actor, "notes/plan.md", "the plan")
    assert {:ok, ["staging", ^staged], :read} = Files.locate(actor, "notes/plan.md")

    assert {:error, {:not_found, "Folder", "payloads"}} =
             Files.locate(actor, "payloads/sha256/abc")

    assert {:error, {:invalid_argument, _}} = Files.locate(actor, "data")
    assert {:error, {:invalid_argument, _}} = Files.locate(actor, "data/../x")
  end

  test "an actor with no athanor is refused before anything is read or written", %{
    actor: actor
  } do
    :ok = Arca.put(actor, ["data", "kept.txt"], "kept")

    for tenantless <- [
          %{actor | athanor_id: nil},
          %{actor | athanor_id: ""},
          # A platform read crosses athanors, but a tree still has one.
          %{actor | athanor_id: nil, scope: :platform, system: true}
        ] do
      assert {:error, :missing_tenant} = Files.list(tenantless, "")
      assert {:error, :missing_tenant} = Files.list(tenantless, "data")
      assert {:error, :missing_tenant} = Files.read(tenantless, "data/kept.txt")
      assert {:error, :missing_tenant} = Files.write(tenantless, "data/new.txt", "x")
      assert {:error, :missing_tenant} = Files.update(tenantless, "data/kept.txt", &{:ok, &1})
      assert {:error, :missing_tenant} = Files.delete(tenantless, "data/kept.txt")
      assert {:error, :missing_tenant} = Files.locate(tenantless, "data/kept.txt")
    end

    assert {:ok, %{content: "kept"}} = Files.read(actor, "data/kept.txt")
    refute Arca.exists?(actor, ["data", "new.txt"])
  end

  test "a manifest the validator refuses is not written, and the bytes stay as they were", %{
    actor: actor
  } do
    manifest = "entries/local/r/mine/0.1.0/cyfr-manifest.json"
    good = ~s({"version":"0.1.0"})

    Arca.Test.UnitFixtures.lay_unit!(
      Sanctum.TestContext.local(),
      ["entries", "local", "r", "mine", "0.1.0"],
      [{"cyfr-manifest.json", ~s({"version":"0.1.0","description":"first"})}]
    )

    assert {:ok, _} = Files.write(actor, manifest, good)

    # A block validator's sentence, after the file's name.
    assert {:error, {:invalid_argument, message}} =
             Files.write(actor, manifest, ~s({"setup":{}}))

    assert message =~ "cyfr-manifest.json: setup is no manifest key; remove it"

    # The block that names a kind of its own, in the same words a register
    # answers (`Prima.Manifest.words/1`).
    assert {:error, {:invalid_argument, message}} =
             Files.write(actor, manifest, ~s({"tincture":{},"agent":{}}))

    assert message ==
             "cyfr-manifest.json: it declares both a tincture block and an agent block; " <>
               "keep the tincture block for a tincture, or the agent block for an agent"

    assert {:error, {:invalid_argument, message}} =
             Files.write(actor, manifest, ~s({"agent":{"tools":[]}}))

    assert message == "cyfr-manifest.json: agent has no key tools; its keys are brain and model"

    # A block that refuses in its own terms is worded, needs among them.
    assert {:error, {:invalid_argument, message}} =
             Files.write(actor, manifest, ~s({"needs":7}))

    assert message ==
             "cyfr-manifest.json: needs must be an object of need names, each to the need " <>
               "it declares"

    # A refusal with no sentence of its own names the file, never the
    # validator's term.
    assert {:error, {:invalid_argument, message}} =
             Files.write(actor, manifest, ~s({"caps":"nope"}))

    assert message ==
             "cyfr-manifest.json: caps must be an object of egress, storage, tools, limits"

    # A key the caps grammar does not hold is named, `flows` among them.
    assert {:error, {:invalid_argument, message}} =
             Files.write(
               actor,
               manifest,
               ~s({"caps":{"flows":[{"from":"filed","to":"a.example"}]}})
             )

    assert message ==
             "cyfr-manifest.json: caps has no key flows; its keys are egress, storage, tools, limits"

    # The storage-path predicate is the storage layer's own.
    assert {:error, {:invalid_argument, message}} =
             Files.write(
               actor,
               manifest,
               ~s({"caps":{"storage":{"paths":["aqua/"],"actions":["read"]}}})
             )

    assert message ==
             "cyfr-manifest.json: caps.storage.paths names \"aqua/\", which is no guest " <>
               "scope; name a path under a scope a reagent may reach, such as data/, or *"

    assert {:error,
            {:invalid_argument,
             "cyfr-manifest.json: it is a JSON list, not an object; a manifest is one JSON " <>
               "object of its keys, such as name and version"}} =
             Files.write(actor, manifest, "[1, 2]")

    # The same refusal through a serialized edit.
    assert {:error, {:invalid_argument, _}} =
             Files.update(actor, manifest, fn _ -> {:ok, ~s({"setup":{}})} end)

    assert {:ok, %{content: ^good}} = Files.read(actor, manifest)
  end

  test "a write under another publisher's entry names the fork path", %{actor: actor} do
    assert {:error, {:invalid_argument, message}} =
             Files.write(actor, "entries/acme/r/theirs/1.0.0/notes.txt", "x")

    assert message ==
             "'entries/acme/r/theirs/1.0.0/notes.txt': " <>
               Prima.EntryNamespace.message(:not_local_namespace, "acme")
  end

  test "accepted custody survives the sender deleting the file, without overwriting recipient bytes" do
    previous_adapter = Application.get_env(:arca, :test_storage_adapter)
    Application.put_env(:arca, :test_storage_adapter, Arca.FilesTest.Store)

    on_exit(fn ->
      Arca.FilesTest.Store.release()

      if previous_adapter,
        do: Application.put_env(:arca, :test_storage_adapter, previous_adapter),
        else: Application.delete_env(:arca, :test_storage_adapter)
    end)

    n = System.unique_integer([:positive])
    sender = person!("s", n)
    recipient = person!("r", n)
    # The two share a thread, which is what lets one offer the other a file.
    Arca.Test.Shares.thread!([sender.id, recipient.id])

    {:ok, _} = Files.write(sender.actor, "data/reports/q3.csv", "a,b\n1,2\n")

    assert {:ok, %{offer_id: offer_id}} =
             file(sender, %{
               "action" => "offer",
               "paths" => ["data/reports/q3.csv"],
               "to" => recipient.id
             })

    {:ok, _} = Files.write(sender.actor, "data/reports/q3.csv", "edited after offering")

    # The acceptance commits: the bytes are in the recipient's custody and
    # the receipt names them; publication waits for the sweep.
    Arca.FilesTest.Store.hold()

    assert {:ok, %{folder: folder, receipts: [%{status: "received", attempt_state: "chosen"}]}} =
             file(recipient, %{"action" => "accept", "offer_id" => offer_id})

    Arca.FilesTest.Store.release()
    assert folder == "data/inbox/#{sender.id}/#{offer_id}/"

    # The sender deletes the file they offered.
    assert {:ok, _} = Files.delete(sender.actor, "data/reports/q3.csv")
    assert {:error, :not_found} = Arca.get(sender.actor, ["data", "reports", "q3.csv"])

    # The recipient keeps a file of their own where the transfer would land.
    {:ok, _} = Files.write(recipient.actor, folder <> "q3.csv", "the recipient's own")

    sweeper = %{
      Prima.Actor.system(recipient.ctx.instance)
      | athanor_id: recipient.home.id,
        scope: :athanor
    }

    assert {:ok, 1} = Arca.Retention.FileReceipts.prune(sweeper, 7, false)

    # The recipient's bytes stand; the offered snapshot lands beside them.
    assert {:ok, %{content: "the recipient's own"}} =
             Files.read(recipient.actor, folder <> "q3.csv")

    assert {:ok, %{entries: entries}} =
             Files.list(recipient.actor, "data/inbox/#{sender.id}")

    assert Enum.map(entries, & &1.name) |> Enum.sort() == [offer_id, "#{offer_id}-2"]

    assert {:ok, %{content: "a,b\n1,2\n"}} =
             Files.read(recipient.actor, "data/inbox/#{sender.id}/#{offer_id}-2/q3.csv")

    assert {:ok, []} =
             Arca.Storage.list_prefix(recipient.actor, ["payloads", "receipts", offer_id])

    # The receipt is settled; the offer stands accepted in the sender's rows.
    assert {:ok, %{receipts: [], inbox: [%{offer_id: ^offer_id, status: "accepted"}]}} =
             file(recipient, %{"action" => "offers"})
  end

  # A person working in an athanor of their own, as a session's context.
  defp person!(label, n) do
    id = "usr_files#{label}#{n}"
    now = DateTime.utc_now()

    {:ok, _user} =
      Arca.Test.People.mint(Arca.Test.Actor.platform(), %{
        id: id,
        first_seen_at: now,
        last_seen_at: now,
        created_at: now,
        updated_at: now
      })

    home = athanor!("home-#{label}", n, id)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: id,
        namespace: "files#{label}#{n}",
        athanor_id: home.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    %{id: id, home: home, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  defp athanor!(label, n, owner) do
    {:ok, athanor} =
      Arca.Athanors.insert(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), %{
        name: "Files #{label} #{n}",
        slug: "files-#{label}-#{n}",
        owner_user_id: owner,
        created_by: "system"
      })

    athanor
  end

  defp file(who, args), do: Sanctum.Gate.call_external("file", who.ctx, args)

  # A document published straight through the store, as a note is kept:
  # staged bytes and their reference, with no claimant in this suite.
  # A post's file as the thread stores it: threads/<thread>/<message>/<name>.
  defp thread_file!(actor, path, bytes) do
    :ok = Arca.put(actor, String.split(path, "/"), bytes)
    path
  end

  defp note!(actor, key, bytes) do
    {:ok, staged} = Arca.Storage.stage(actor, "notes", bytes)

    change = %Arca.FencedPublication.Change{
      resource: {:document, actor.athanor_id, key},
      staged: staged
    }

    {:ok, 1} = Arca.FencedPublication.publish(actor.instance, change, 0, :none)
    staged
  end
end
