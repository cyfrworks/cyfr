# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.GuestStorageTest.UnreadableUsageAdapter do
  @moduledoc false
  use Arca.Storage.TestDouble

  def usage(_ctx, _path), do: {:error, :unreadable}
end

defmodule Opus.GuestStorageTest do
  @moduledoc """
  What a guest's storage operation may reach is decided on CYFR: the
  athanor it runs in, the actions and paths its consent edge grants, the
  guest scopes of the athanor's tree (`data/` and `entries/`) and never
  the host's, the unit grammar and publisher of an entry write, path
  safety, the node's size limits and the room one host answer carries
  back, the public quota and the per-scope file ceiling. A write runs only
  through the attempt's hold, and a refused hold writes nothing. Every
  refusal is a typed error for the guest, never a raise.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Opus.GuestStorage
  alias Opus.GuestStorageTest.UnreadableUsageAdapter

  @every_action ["read", "write", "append", "list", "delete", "exists"]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()

    # The public-quota counters are keyed by athanor and scope; each test
    # gets a fresh storage root under the same athanor id. The counters a
    # case sets are cleared when it ends too: the suite's other cases write
    # under the same athanor, and a seeded ceiling would refuse their writes.
    on_exit(fn -> Arca.Cache.delete_match(Arca.Cache.Keys.match_every(:scope_usage)) end)
    Arca.Cache.delete_match(Arca.Cache.Keys.match_every(:scope_usage))

    test_dir =
      Path.join(System.tmp_dir!(), "guest_storage_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_dir})

    on_exit(fn ->
      File.rm_rf!(test_dir)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    {:ok, ctx: Sanctum.TestContext.local(), test_dir: test_dir}
  end

  defp edge(paths, actions \\ @every_action),
    do: %Edge{storage: %{paths: paths, actions: actions}}

  # One operation under an edge, held unless `:hold` says otherwise.
  defp run(ctx, edge, %{"action" => action} = request, opts \\ []) do
    scope = %{
      ctx: ctx,
      edge: edge,
      limits: Keyword.get_lazy(opts, :limits, fn -> Prima.Limits.defaults() end),
      quota: Keyword.get(opts, :quota),
      hold: Keyword.get(opts, :hold, &held(ctx, &1))
    }

    GuestStorage.run(scope, String.to_existing_atom(action), Map.delete(request, "action"))
  end

  # A hold that stands from the intent to its settlement, as an attempt's
  # does for a run that read no thread: a guest object's write is marked,
  # stored at its generation's key and settled, and a read answers the
  # settled object; any other store call runs and its answer decides.
  defp held(ctx, %{op: :read, path: path}) do
    case Arca.ObjectRevisions.read(Sanctum.Context.actor(ctx), path) do
      {:ok, bytes, _threads} -> {:ok, {:read, {:ok, bytes}}}
      {:error, _} = error -> {:ok, {:read, error}}
    end
  end

  defp held(ctx, %{op: op, path: [_ | _] = path, io: io} = write)
       when op in [:put, :append, :delete] and is_function(io, 1) do
    {:ok, marked} =
      Arca.Repo.transaction(fn ->
        Arca.ObjectRevisions.mark!(Sanctum.Context.actor(ctx), path, op, %{
          bytes: Map.get(write, :bytes) || 0,
          threads: []
        })
      end)

    with {:ok, mark} <- marked,
         :ok <- io.(mark) do
      {:ok, settled} =
        Arca.Repo.transaction(fn ->
          Arca.ObjectRevisions.settle!(Sanctum.Context.actor(ctx), mark, [])
        end)

      Arca.Usage.account(Sanctum.Context.actor(ctx), path, :settled, :ok)

      case settled do
        settled when settled in [:settled, :superseded] -> {:ok, {:confirmed, :ok}}
        :dead -> {:ok, {:failed, {:error, :dead}}}
        :base_moved -> {:ok, {:failed, {:error, :precondition_failed}}}
      end
    else
      {:refused, reason} -> {:ok, {:failed, {:error, reason}}}
      {:error, _reason} = refused -> {:ok, {:failed, refused}}
    end
  end

  defp held(_ctx, %{op: op, path: [_ | _], io: io}) when op in [:put, :append, :delete] do
    case io.() do
      :ok -> {:ok, {:confirmed, :ok}}
      {:error, _reason} = refused -> {:ok, {:failed, refused}}
    end
  end

  defp write(path, text),
    do: %{"action" => "write", "path" => path, "content" => Base.encode64(text)}

  defp refused(result) do
    assert {:error, {:guest_error, type, message}} = result
    {type, message}
  end

  # Every usage read of the store answers an error from here to the test's
  # end; the restore is registered before the adapter changes.
  defp unreadable_store_usage! do
    original = Application.get_env(:arca, :test_storage_adapter)

    on_exit(fn ->
      if original,
        do: Application.put_env(:arca, :test_storage_adapter, original),
        else: Application.delete_env(:arca, :test_storage_adapter)
    end)

    Application.put_env(:arca, :test_storage_adapter, UnreadableUsageAdapter)
  end

  # As `unreadable_store_usage!/0`, and no cached counter of the scope
  # answers in the store's place.
  defp unreadable_usage!(ctx, scope) do
    unreadable_store_usage!()

    actor = Sanctum.Context.actor(ctx)
    assert :miss = Arca.Cache.get(Arca.Cache.Keys.scope_usage_files(actor, scope))
    assert :miss = Arca.Cache.get(Arca.Cache.Keys.scope_usage_bytes(actor, scope))
    assert {:error, :unreadable} = Arca.Usage.scope_usage(actor, scope)
  end

  # An unreadable usage is the typed `storage_unavailable`, which reads on
  # the worker wire as `unavailable`, never as quota exhaustion.
  defp assert_unavailable(
         result,
         sentence \\ "Storage usage could not be read — nothing was written."
       ) do
    assert {"storage_unavailable", message} = refused(result)
    assert message == sentence

    assert %Prima.Refusal{class: :unavailable} =
             Prima.Refusal.classify({:guest_error, "storage_unavailable", message})
  end

  describe "operations" do
    test "read answers base64 content; a missing file is not_found", %{ctx: ctx} do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "test.txt"], "hello world")

      assert {:ok, answer} =
               run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/test.txt"})

      assert answer == %{
               "path" => "data/test.txt",
               "content" => Base.encode64("hello world"),
               "size" => 11,
               "encoding" => "base64"
             }

      assert {"not_found", message} =
               refused(
                 run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/missing.txt"})
               )

      assert message =~ "not found"
    end

    test "write stores the decoded content", %{ctx: ctx} do
      assert {:ok, %{"path" => "data/test.txt", "written" => true, "size" => 11}} =
               run(ctx, edge(["data/"]), write("data/test.txt", "hello world"))

      assert {:ok, "hello world"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "test.txt"])
    end

    test "write and append refuse invalid base64 and missing content", %{ctx: ctx} do
      for action <- ["write", "append"] do
        assert {"invalid_base64", message} =
                 refused(
                   run(ctx, edge(["data/"]), %{
                     "action" => action,
                     "path" => "data/test.txt",
                     "content" => "not-valid-base64!!!"
                   })
                 )

        assert message =~ "Invalid base64"

        assert {"invalid_request", message} =
                 refused(
                   run(ctx, edge(["data/"]), %{"action" => action, "path" => "data/test.txt"})
                 )

        assert message =~ "content"
      end

      refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "test.txt"])
    end

    test "append adds to a file, creating it when absent", %{ctx: ctx} do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "log.txt"], "line1\n")

      assert {:ok, %{"appended" => true, "size" => 6}} =
               run(ctx, edge(["data/"]), %{
                 "action" => "append",
                 "path" => "data/log.txt",
                 "content" => Base.encode64("line2\n")
               })

      assert {:ok, "line1\nline2\n"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "log.txt"])

      assert {:ok, %{"appended" => true}} =
               run(ctx, edge(["data/"]), %{
                 "action" => "append",
                 "path" => "data/new-log.txt",
                 "content" => Base.encode64("first line\n")
               })
    end

    test "list marks directories with a trailing slash", %{ctx: ctx} do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "file.txt"], "content")
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "subdir", "nested.txt"], "nested")

      assert {:ok, %{"path" => "data", "files" => files}} =
               run(ctx, edge(["data/"]), %{"action" => "list", "path" => "data"})

      assert Enum.sort(files) == ["file.txt", "subdir/"]
    end

    test "delete removes a file and answers whether one was there; exists answers whether one is",
         %{ctx: ctx} do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "to-delete.txt"], "content")

      assert {:ok, %{"exists" => true}} =
               run(ctx, edge(["data/"]), %{"action" => "exists", "path" => "data/to-delete.txt"})

      assert {:ok, %{"path" => "data/to-delete.txt", "deleted" => true}} =
               run(ctx, edge(["data/"]), %{"action" => "delete", "path" => "data/to-delete.txt"})

      assert {:error, :not_found} =
               Arca.get(Sanctum.Context.actor(ctx), ["data", "to-delete.txt"])

      assert {:ok, %{"exists" => false}} =
               run(ctx, edge(["data/"]), %{"action" => "exists", "path" => "data/to-delete.txt"})

      # cyfr:host's storage.delete answers whether there was a file.
      assert {:ok, %{"path" => "data/to-delete.txt", "deleted" => false}} =
               run(ctx, edge(["data/"]), %{"action" => "delete", "path" => "data/to-delete.txt"})
    end

    test "content that is not a string is an invalid request", %{ctx: ctx} do
      assert {"invalid_request", _} =
               refused(
                 run(ctx, edge(["data/"]), %{
                   "action" => "write",
                   "path" => "data/a.txt",
                   "content" => 42
                 })
               )
    end
  end

  describe "the bare root" do
    test "lists the guest scopes, never the athanor's tree, even under '*'", %{ctx: ctx} do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["aqua", "agent.json"], "{}")

      assert {:ok, %{"path" => "", "files" => files}} =
               run(ctx, edge(["*"]), %{"action" => "list", "path" => ""})

      assert Enum.sort(files) == ["data/", "entries/"]

      assert {:ok, %{"exists" => true}} =
               run(ctx, edge(["*"]), %{"action" => "exists", "path" => ""})
    end

    test "a mutation of the bare root or a bare scope is refused, even under '*'", %{ctx: ctx} do
      for request <- [
            %{"action" => "write", "content" => Base.encode64("x")},
            %{"action" => "append", "content" => Base.encode64("x")},
            %{"action" => "delete"}
          ],
          path <- ["", "data", "entries"] do
        assert {"storage_path_denied", _} =
                 refused(run(ctx, edge(["*"]), Map.put(request, "path", path)))
      end
    end
  end

  describe "the consent edge" do
    test "an action the edge does not name is denied; actions match case-insensitively", %{
      ctx: ctx
    } do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "test.txt"], "content")

      assert {"action_denied", "Storage action 'write' is not allowed by policy."} =
               refused(
                 run(
                   ctx,
                   edge(["data/"], ["read", "list", "exists"]),
                   write("data/test.txt", "new")
                 )
               )

      assert {"action_denied", _} =
               refused(
                 run(ctx, edge(["data/"], ["read"]), %{
                   "action" => "delete",
                   "path" => "data/test.txt"
                 })
               )

      assert {:ok, _} =
               run(ctx, edge(["data/"], ["READ"]), %{
                 "action" => "read",
                 "path" => "data/test.txt"
               })

      assert {:ok, "content"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "test.txt"])
    end

    test "a nil edge, a nil storage group and empty lists deny everything", %{ctx: ctx} do
      for edge <- [nil, %Edge{}, edge([], []), edge([], @every_action)] do
        assert {type, _} =
                 refused(run(ctx, edge, %{"action" => "read", "path" => "data/test.txt"}))

        assert type in ["action_denied", "storage_path_denied"]
      end

      assert {"storage_path_denied", message} =
               refused(
                 run(ctx, edge([], ["read"]), %{"action" => "read", "path" => "data/test.txt"})
               )

      assert message =~ "not allowed by policy"
    end

    test "an entry without a trailing slash is that exact path", %{ctx: ctx} do
      exact = edge(["data/notes/todo.md"])
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "notes", "todo.md"], "t")

      assert {:ok, _} = run(ctx, exact, %{"action" => "read", "path" => "data/notes/todo.md"})

      for path <- ["data/notes/todo.md.bak", "data/notes/", "data/notes/other.md"] do
        assert {"storage_path_denied", _} =
                 refused(run(ctx, exact, %{"action" => "read", "path" => path}))
      end
    end

    test "a trailing slash is a prefix, and a directory is named with or without it", %{ctx: ctx} do
      prefix = edge(["data/notes/"])
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "notes", "deep", "todo.md"], "t")

      assert {:ok, _} =
               run(ctx, prefix, %{"action" => "read", "path" => "data/notes/deep/todo.md"})

      assert {:ok, _} = run(ctx, prefix, %{"action" => "list", "path" => "data/notes"})

      for path <- ["data/notes-private/todo.md", "data/other/todo.md", "data"] do
        assert {"storage_path_denied", _} =
                 refused(run(ctx, prefix, %{"action" => "read", "path" => path}))
      end
    end

    test "several prefixes each allow their own scope", %{ctx: ctx} do
      grants = edge(["data/", "entries/test/"], ["read"])
      unit = ["entries", "test", "r", "pkg", "0.1.0", "output.json"]

      Arca.Test.UnitFixtures.lay_unit!(ctx, ["entries", "test", "r", "pkg", "0.1.0"], [
        {"cyfr-manifest.json", "{}"},
        {"output.json", "{}"}
      ])

      assert {:ok, _} =
               run(ctx, grants, %{"action" => "read", "path" => Enum.join(unit, "/")})
    end
  end

  describe "paths" do
    test "traversal and absolute paths are refused for every action", %{ctx: ctx} do
      for request <- [
            %{"action" => "read", "path" => "data/../secrets/key.json"},
            %{"action" => "read", "path" => "/etc/passwd"},
            %{
              "action" => "write",
              "path" => "data/../../evil.txt",
              "content" => Base.encode64("bad")
            },
            %{"action" => "delete", "path" => "data/../secrets/key.json"},
            %{"action" => "list", "path" => "data/a/../../c"}
          ] do
        assert {"storage_path_denied", _} = refused(run(ctx, edge(["*"]), request))
      end

      assert {"storage_path_denied", message} =
               refused(
                 run(ctx, edge(["data/"]), %{
                   "action" => "read",
                   "path" => "data/../secrets/key.json"
                 })
               )

      assert message =~ "Path traversal"
    end

    test "a path outside the guest scopes is refused", %{ctx: ctx} do
      for path <- [
            "secrets/key.json",
            "agent/file.txt",
            "artifacts/build.wasm",
            "reagents/local/x/0.1.0/reagent.wasm",
            "*"
          ] do
        assert {"storage_path_denied", message} =
                 refused(run(ctx, edge(["*"]), %{"action" => "read", "path" => path}))

        assert message == "Path must start with 'data/' or 'entries/'. Got: '#{path}'"
      end
    end

    test "the host's roots are invisible to a guest, however wide its grant", %{ctx: ctx} do
      # Refused as host roots of the athanor's tree, not as unknown ones.
      assert "aqua" in Arca.Storage.tenant_roots()
      assert "threads" in Arca.Storage.tenant_roots()
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["aqua", "agent.json"], "{}")

      :ok =
        Arca.put(Sanctum.Context.actor(ctx), ["threads", "thread_1", "msg_1.txt"], "host bytes")

      for path <- ["aqua/agent.json", "aqua", "threads/thread_1/msg_1.txt", "threads"],
          request <- [
            %{"action" => "read"},
            %{"action" => "list"},
            %{"action" => "delete"},
            write(path, "guest bytes")
          ] do
        assert {"storage_path_denied", _} =
                 refused(run(ctx, edge(["*"]), Map.put(request, "path", path)))
      end

      assert {:ok, "host bytes"} =
               Arca.get(Sanctum.Context.actor(ctx), ["threads", "thread_1", "msg_1.txt"])
    end

    test "a grant that parses is a path this boundary honors, and the reverse", %{ctx: ctx} do
      for path <- [
            "data",
            "data/",
            "data/notes.txt",
            "entries",
            "entries/local/r/x/0.1.0/reagent.wasm",
            "reagents/local/x/0.1.0/reagent.wasm",
            "aqua/agent.json",
            "threads/thread_1",
            "guest/notes.txt",
            "secrets/key.json"
          ] do
        manifest = %{"caps" => %{"storage" => %{"paths" => [path]}}}

        parses? =
          Prima.Manifest.Caps.validate(manifest, &Arca.Storage.valid_guest_path?/1) == :ok

        honored? =
          not match?(
            {:error, {:guest_error, "storage_path_denied", "Path must start with" <> _}},
            run(ctx, edge(["*"]), %{"action" => "exists", "path" => path})
          )

        assert parses? == honored?,
               "manifest and boundary disagree on #{inspect(path)}: " <>
                 "parses?=#{parses?} honored?=#{honored?}"
      end

      # `"*"` is grant grammar and never a request path; `""` is the scope
      # listing and never a grant.
      assert :ok =
               Prima.Manifest.Caps.validate(
                 %{"caps" => %{"storage" => %{"paths" => ["*"]}}},
                 &Arca.Storage.valid_guest_path?/1
               )

      assert {"storage_path_denied", _} =
               refused(run(ctx, edge(["*"]), %{"action" => "exists", "path" => "*"}))

      assert {:ok, _} = run(ctx, edge(["*"]), %{"action" => "exists", "path" => ""})
    end
  end

  describe "entry writes" do
    setup %{test_dir: test_dir} do
      seed = Path.join(test_dir, "seed_fixture")
      bundle = Path.join([seed, "entries", "local", "r", "bundled", "1.0.0"])
      File.mkdir_p!(bundle)
      File.write!(Path.join(bundle, "cyfr-manifest.json"), "{}")
      File.write!(Path.join(bundle, "config.json"), ~s({"seeded":true}))

      prev_seed = Application.get_env(:arca, :seed_path)
      Application.put_env(:arca, :seed_path, seed)

      on_exit(fn ->
        if prev_seed,
          do: Application.put_env(:arca, :seed_path, prev_seed),
          else: Application.delete_env(:arca, :seed_path)
      end)

      :ok
    end

    test "a guest reads a shipped bundle file the athanor holds", %{ctx: ctx} do
      :ok =
        Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), [
          "entries",
          "local",
          "r",
          "bundled",
          "1.0.0"
        ])

      grants = edge(["entries/"], ["read", "list"])

      assert {:ok, %{"content" => content}} =
               run(ctx, grants, %{
                 "action" => "read",
                 "path" => "entries/local/r/bundled/1.0.0/config.json"
               })

      assert Base.decode64!(content) == ~s({"seeded":true})

      assert {:ok, %{"files" => ["1.0.0/"]}} =
               run(ctx, grants, %{"action" => "list", "path" => "entries/local/r/bundled"})
    end

    test "a guest write into a shipped copy lands as an edit", %{ctx: ctx} do
      unit = ["entries", "local", "r", "bundled", "1.0.0"]
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)

      assert {:ok, %{"written" => true}} =
               run(
                 ctx,
                 edge(["entries/"]),
                 write("entries/local/r/bundled/1.0.0/config.json", ~s({"seeded":false}))
               )

      assert {:ok, ~s({"seeded":false})} =
               Arca.get(Sanctum.Context.actor(ctx), unit ++ ["config.json"])

      assert Arca.exists?(Sanctum.Context.actor(ctx), unit ++ ["cyfr-manifest.json"])

      assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), unit) == {:ok, :shipped}
      assert {:ok, true} = Arca.Overlay.edited?(Sanctum.Context.actor(ctx), unit)
    end

    test "a mutation above the unit grammar is refused; data/ at the same depth is not", %{
      ctx: ctx
    } do
      grants = edge(["data/", "entries/"])

      assert {"storage_path_denied", message} =
               refused(run(ctx, grants, write("entries/junk.txt", "junk")))

      assert message ==
               "Entry writes must land inside a version directory " <>
                 "(entries/{publisher}/{kind}/{name}/{version}/...). Got: 'entries/junk.txt'"

      assert {:ok, %{"written" => true}} = run(ctx, grants, write("data/junk.txt", "fine"))
    end

    test "a write under a pulled publisher is refused; under local/ an entry the athanor " <>
           "made is written into, and one it has not made is not laid by writes",
         %{ctx: ctx} do
      grants = edge(["data/", "entries/"])

      pulled = write("entries/moonmoon69/r/x/1.0.0/reagent.wasm", "evil")
      assert {"storage_path_denied", message} = refused(run(ctx, grants, pulled))
      assert message =~ "fork into local/"

      # An entry is created by its own verbs, never laid by writes.
      into_mine = write("entries/local/r/mine/0.1.0/output.json", ~s({"ok":true}))
      assert {"storage_path_denied", message} = refused(run(ctx, grants, into_mine))
      assert message =~ "scaffold, pull, fork or publish"

      Arca.Test.UnitFixtures.lay_unit!(ctx, ["entries", "local", "r", "mine", "0.1.0"], [
        {"cyfr-manifest.json", "{}"}
      ])

      assert {:ok, %{"written" => true}} = run(ctx, grants, into_mine)
    end
  end

  describe "size limits" do
    defp small_limits, do: %Prima.Limits{max_request_size: 16, max_response_size: 16}

    test "a write past max_request_size is refused on its decoded size", %{ctx: ctx} do
      # 24 decoded bytes are 32 base64 characters.
      assert {"request_too_large", message} =
               refused(
                 run(ctx, edge(["data/"]), write("data/big.txt", String.duplicate("x", 24)),
                   limits: small_limits()
                 )
               )

      assert message =~ "24 bytes"
      refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "big.txt"])

      assert {:ok, %{"written" => true}} =
               run(ctx, edge(["data/"]), write("data/small.txt", "tiny"), limits: small_limits())

      # 16 decoded bytes are at the limit, not past it.
      assert {:ok, %{"written" => true}} =
               run(ctx, edge(["data/"]), write("data/exact.txt", String.duplicate("y", 16)),
                 limits: small_limits()
               )
    end

    test "a read at max_response_size is answered whole and one byte past it is refused; a " <>
           "listing past it is refused",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.put(actor, ["data", "at.txt"], String.duplicate("y", 16))
      :ok = Arca.put(actor, ["data", "up.txt"], String.duplicate("y", 17))

      assert {:ok, %{"size" => 16, "content" => content}} =
               run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/at.txt"},
                 limits: small_limits()
               )

      assert Base.decode64!(content) == String.duplicate("y", 16)

      assert {"response_too_large", "Storage read (17 bytes) exceeds limit (16 bytes)"} =
               refused(
                 run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/up.txt"},
                   limits: small_limits()
                 )
               )

      for name <- ["a-long-file-name.txt", "another-long-name.txt"],
          do: :ok = Arca.put(actor, ["data", "listed", name], "x")

      assert {"response_too_large", _} =
               refused(
                 run(ctx, edge(["data/"]), %{"action" => "list", "path" => "data/listed"},
                   limits: small_limits()
                 )
               )
    end

    test "a read whose answer one host answer carries is answered whole, and one byte more is " <>
           "refused, whatever max_response_size allows",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      n = largest_whole_read("data/at.bin")
      refute whole_read?("data/up.bin", n + 1)
      limits = %{Prima.Limits.defaults() | max_response_size: n + 1}

      :ok = Arca.put(actor, ["data", "at.bin"], :binary.copy("y", n))
      :ok = Arca.put(actor, ["data", "up.bin"], :binary.copy("y", n + 1))

      assert {:ok, %{"size" => ^n} = answer} =
               run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/at.bin"},
                 limits: limits
               )

      assert Base.decode64!(answer["content"]) == :binary.copy("y", n)
      assert sealed_answer_bytes(answer) <= max_answer_bytes()

      assert {"response_too_large", message} =
               refused(
                 run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/up.bin"},
                   limits: limits
                 )
               )

      assert message == "Storage read (#{n + 1} bytes) exceeds what one answer carries back"
    end
  end

  # The bound every host answer has on its way back to the runner: CYFR's
  # and the relay frame's.
  defp max_answer_bytes,
    do: min(Prima.HostAPI.max_answer_bytes(), Prima.RunnerRelay.max_answer_body_bytes())

  # What `answer` takes on the wire: answered as the host call answers it,
  # then sealed.
  defp sealed_answer_bytes(answer),
    do: Prima.WorkerAuth.sealed_bytes(byte_size(Jason.encode!(Prima.WorkerWire.ok(answer))))

  # Whether the answer to a read of `n` bytes at `path` seals within
  # `max_answer_bytes/0`.
  defp whole_read?(path, n) do
    answer = %{
      "path" => path,
      "content" => Base.encode64(:binary.copy("y", n)),
      "size" => n,
      "encoding" => "base64"
    }

    sealed_answer_bytes(answer) <= max_answer_bytes()
  end

  # The longest file at `path` a read answers whole.
  defp largest_whole_read(path), do: largest(0, max_answer_bytes(), &whole_read?(path, &1))

  # The largest n in lo..hi that `fits?` holds for, given it holds at lo
  # and, past the first n it fails for, holds for no larger one.
  defp largest(lo, hi, _fits?) when lo >= hi, do: lo

  defp largest(lo, hi, fits?) do
    mid = div(lo + hi + 1, 2)
    if fits?.(mid), do: largest(mid, hi, fits?), else: largest(lo, mid - 1, fits?)
  end

  describe "the public quota" do
    defp quota_write(ctx, path, bytes, quota, grants \\ ["data/"]) do
      run(ctx, edge(grants), write(path, String.duplicate("z", bytes)), quota: quota)
    end

    test "usage is recursive, so a nested write cannot evade the byte quota", %{ctx: ctx} do
      quota = %{max_bytes: 100, max_files: 50}
      assert {:ok, %{"written" => true}} = quota_write(ctx, "data/nested/deep/a.txt", 60, quota)

      assert {"storage_quota_exceeded", message} =
               refused(quota_write(ctx, "data/b.txt", 60, quota))

      assert message =~ "storage quota"
    end

    test "the file quota counts nested files too", %{ctx: ctx} do
      quota = %{max_bytes: 1_000_000, max_files: 2}

      assert {:ok, _} = quota_write(ctx, "data/one/a.txt", 4, quota)
      assert {:ok, _} = quota_write(ctx, "data/two/b.txt", 4, quota)

      assert {"storage_quota_exceeded", message} =
               refused(quota_write(ctx, "data/three/c.txt", 4, quota))

      assert message =~ "file quota"
    end

    test "every settled write drops the cached usage, and the next read loads it from the rows",
         %{ctx: ctx} do
      quota = %{max_bytes: 1_000_000, max_files: 10}
      actor = Sanctum.Context.actor(ctx)
      assert {:ok, _} = quota_write(ctx, "data/a.txt", 4, quota)

      bytes_key = Arca.Cache.Keys.scope_usage_bytes(actor, "data")
      files_key = Arca.Cache.Keys.scope_usage_files(actor, "data")
      assert :miss = Arca.Cache.get(bytes_key)
      assert :miss = Arca.Cache.get(files_key)
      assert {:ok, %{files: 1, bytes: 4}} = Arca.Usage.scope_usage(actor, "data")

      assert {:ok, _} = quota_write(ctx, "data/b.txt", 6, quota)
      assert :miss = Arca.Cache.get(bytes_key)
      assert {:ok, %{files: 2, bytes: 10}} = Arca.Usage.scope_usage(actor, "data")
      assert {:ok, 10} = Arca.Cache.get(bytes_key)
      assert {:ok, 2} = Arca.Cache.get(files_key)

      assert {:ok, %{"deleted" => true}} =
               run(ctx, edge(["data/"]), %{"action" => "delete", "path" => "data/b.txt"})

      assert :miss = Arca.Cache.get(bytes_key)
      assert :miss = Arca.Cache.get(files_key)
    end

    test "admission charges the visible delta: an append its suffix, a replacement its bytes less the file it replaces",
         %{ctx: ctx} do
      quota = %{max_bytes: 100, max_files: 50}
      actor = Sanctum.Context.actor(ctx)
      assert {:ok, %{"written" => true}} = quota_write(ctx, "data/f.txt", 60, quota)

      append = %{"action" => "append", "path" => "data/f.txt", "content" => Base.encode64("z")}
      assert {:ok, %{"appended" => true}} = run(ctx, edge(["data/"]), append, quota: quota)
      assert {:ok, %{files: 1, bytes: 61}} = Arca.Usage.scope_usage(actor, "data")

      assert {:ok, %{"written" => true}} = quota_write(ctx, "data/f.txt", 50, quota)
      assert {:ok, %{files: 1, bytes: 50}} = Arca.Usage.scope_usage(actor, "data")

      # The retired generations are the home's to keep for retention, and
      # the quota counts none of them.
      assert {:ok, %{generations: 3, bytes: 171}} = Arca.ObjectRevisions.physical(actor)
    end

    test "a file at the file quota is replaced and extended; only a new file is refused",
         %{ctx: ctx} do
      quota = %{max_bytes: 1_000_000, max_files: 1}
      assert {:ok, _} = quota_write(ctx, "data/only.txt", 4, quota)
      assert {:ok, %{"written" => true}} = quota_write(ctx, "data/only.txt", 6, quota)

      append = %{"action" => "append", "path" => "data/only.txt", "content" => Base.encode64("+")}
      assert {:ok, %{"appended" => true}} = run(ctx, edge(["data/"]), append, quota: quota)

      assert {"storage_quota_exceeded", message} =
               refused(quota_write(ctx, "data/another.txt", 1, quota))

      assert message =~ "file quota"
    end

    test "the incoming size is the decoded content, and entries/ counts too", %{ctx: ctx} do
      assert {:ok, _} = quota_write(ctx, "data/exact.txt", 90, %{max_bytes: 100, max_files: 50})

      grants = ["data/", "entries/"]
      unit = "entries/local/r/pkg/0.1.0/"

      # The entry the guest writes into exists first; what it holds is
      # counted already, and the quota leaves room for one write of 60.
      Arca.Test.UnitFixtures.lay_unit!(ctx, ["entries", "local", "r", "pkg", "0.1.0"], [
        {"cyfr-manifest.json", "{}"}
      ])

      {:ok, %{bytes: held}} = Arca.usage(Sanctum.Context.actor(ctx), ["entries"])
      quota = %{max_bytes: held + 100, max_files: 50}

      assert {:ok, _} = quota_write(ctx, unit <> "a.txt", 60, quota, grants)

      assert {"storage_quota_exceeded", _} =
               refused(quota_write(ctx, unit <> "b.txt", 60, quota, grants))
    end

    # A walked scope, whose usage the store answers; `data/` is counted
    # from its rows.
    @tag :capture_log
    test "an unreadable usage refuses the public write as storage_unavailable, and nothing is written",
         %{ctx: ctx} do
      unreadable_usage!(ctx, "entries")
      unit = "entries/local/r/pkg/0.1.0/"

      assert_unavailable(
        quota_write(ctx, unit <> "a.txt", 10, %{max_bytes: 100, max_files: 50}, ["entries/"])
      )

      refute Arca.exists?(Sanctum.Context.actor(ctx), String.split(unit <> "a.txt", "/"))
    end

    test "a public profile's scope carries the configured quota; any other carries none", %{
      ctx: ctx
    } do
      hold = &held(ctx, &1)
      public = %{Authority.zero() | profile_kind: :public}

      assert %{quota: quota} =
               GuestStorage.scope(ctx, public, Prima.Limits.defaults(), hold)

      assert quota == Application.fetch_env!(:cyfr, :public_storage_quota)

      assert %{quota: nil, edge: nil} =
               GuestStorage.scope(ctx, Authority.zero(), Prima.Limits.defaults(), hold)
    end
  end

  test "a scope at the file ceiling refuses one more guest write", %{ctx: ctx} do
    Arca.Cache.put(
      Arca.Cache.Keys.scope_usage_files(Sanctum.Context.actor(ctx), "data"),
      100_000,
      60_000
    )

    Arca.Cache.put(
      Arca.Cache.Keys.scope_usage_bytes(Sanctum.Context.actor(ctx), "data"),
      1_000,
      60_000
    )

    assert {"storage_quota_exceeded", message} =
             refused(run(ctx, edge(["data/"]), write("data/one-more.txt", "x")))

    assert message =~ "file ceiling"
  end

  test "a scope at the file ceiling still replaces and extends a file it holds", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "held.txt"], "x")
    Arca.Cache.put(Arca.Cache.Keys.scope_usage_files(actor, "data"), 100_000, 60_000)
    Arca.Cache.put(Arca.Cache.Keys.scope_usage_bytes(actor, "data"), 1_000, 60_000)

    assert {:ok, %{"written" => true}} =
             run(ctx, edge(["data/"]), write("data/held.txt", "replaced"))

    Arca.Cache.put(Arca.Cache.Keys.scope_usage_files(actor, "data"), 100_000, 60_000)
    Arca.Cache.put(Arca.Cache.Keys.scope_usage_bytes(actor, "data"), 1_000, 60_000)
    append = %{"action" => "append", "path" => "data/held.txt", "content" => Base.encode64("+")}
    assert {:ok, %{"appended" => true}} = run(ctx, edge(["data/"]), append)
    assert {:ok, "replaced+"} = Arca.get(actor, ["data", "held.txt"])
  end

  @tag :capture_log
  test "an unreadable file count refuses the scope write as storage_unavailable, and nothing is written",
       %{ctx: ctx} do
    unreadable_usage!(ctx, "entries")
    path = "entries/local/r/pkg/0.1.0/unread.txt"

    assert_unavailable(run(ctx, edge(["entries/"]), write(path, "x")))
    refute Arca.exists?(Sanctum.Context.actor(ctx), String.split(path, "/"))
  end

  describe "the athanor's byte cap" do
    setup %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      Arca.Cache.invalidate(Arca.Cache.Keys.athanor_usage(actor))
      {:ok, actor: actor}
    end

    test "a write past the cap is refused as storage_quota_exceeded, and nothing is written",
         %{ctx: ctx, actor: actor} do
      Cyfr.Test.Settings.put("athanor_storage_bytes", 5)

      assert {"storage_quota_exceeded", message} =
               refused(run(ctx, edge(["data/"]), write("data/big.txt", "too many bytes")))

      assert message == "Athanor storage quota reached (5 bytes)"
      refute Arca.exists?(actor, ["data", "big.txt"])
    end

    @tag :capture_log
    test "an unreadable athanor usage refuses the write as storage_unavailable, and nothing is written",
         %{ctx: ctx, actor: actor} do
      Cyfr.Test.Settings.put("athanor_storage_bytes", 1_000_000)

      # The scope's counters answer, so the only usage read from the store is
      # the athanor's total, which the store's own cap check makes.
      Arca.Cache.put(Arca.Cache.Keys.scope_usage_files(actor, "data"), 0, 60_000)
      Arca.Cache.put(Arca.Cache.Keys.scope_usage_bytes(actor, "data"), 0, 60_000)
      unreadable_store_usage!()

      assert :miss = Arca.Cache.get(Arca.Cache.Keys.athanor_usage(actor))
      assert {:error, :unreadable} = Arca.Usage.athanor_bytes(actor)

      assert_unavailable(
        run(ctx, edge(["data/"]), write("data/athanor.txt", "x")),
        "Athanor storage usage could not be read — nothing was written."
      )

      refute Arca.exists?(actor, ["data", "athanor.txt"])
    end
  end

  describe "the attempt's hold" do
    test "a refused hold writes, appends, deletes and reads nothing; a listing and a check need none",
         %{ctx: ctx} do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "kept.txt"], "kept")
      test = self()

      lost = fn _write ->
        send(test, :held)
        {:error, :lost}
      end

      for request <- [
            write("data/late.txt", "late"),
            write("data/kept.txt", "overwritten"),
            %{
              "action" => "append",
              "path" => "data/kept.txt",
              "content" => Base.encode64("more")
            },
            %{"action" => "delete", "path" => "data/kept.txt"}
          ] do
        assert {:error, :lost} = run(ctx, edge(["data/"]), request, hold: lost)
        assert_received :held
      end

      assert {:error, :unavailable} =
               run(ctx, edge(["data/"]), write("data/late.txt", "late"),
                 hold: fn _ -> {:error, :unavailable} end
               )

      refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "late.txt"])
      assert {:ok, "kept"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "kept.txt"])

      # A guest object's read is answered through the hold, which joins its
      # read threads into the run before its bytes are handed over.
      assert {:error, :lost} =
               run(ctx, edge(["data/"]), %{"action" => "read", "path" => "data/kept.txt"},
                 hold: lost
               )

      assert_received :held

      for request <- [
            %{"action" => "list", "path" => "data"},
            %{"action" => "exists", "path" => "data/kept.txt"}
          ] do
        assert {:ok, _} = run(ctx, edge(["data/"]), request, hold: lost)
      end

      refute_received :held
    end

    test "the hold is handed the operation, the physical path, the size and the store call", %{
      ctx: ctx
    } do
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "log.txt"], "a")
      test = self()

      hold = fn write ->
        send(test, {:write, Map.delete(write, :io)})
        # Nothing moved before the hold ran the store call.
        assert {:ok, "a"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "log.txt"])
        held(ctx, write)
      end

      append = %{"action" => "append", "path" => "data/log.txt", "content" => Base.encode64("bc")}

      assert {:ok, %{"written" => true}} =
               run(ctx, edge(["data/"]), write("data/new.txt", "xyz"), hold: hold)

      assert_received {:write, %{op: :put, path: ["data", "new.txt"], bytes: 3}}

      assert {:ok, %{"appended" => true, "size" => 2}} =
               run(ctx, edge(["data/"]), append, hold: hold)

      assert_received {:write, %{op: :append, path: ["data", "log.txt"], bytes: 2}}

      Arca.put(Sanctum.Context.actor(ctx), ["data", "log.txt"], "a")

      assert {:ok, %{"deleted" => true}} =
               run(ctx, edge(["data/"]), %{"action" => "delete", "path" => "data/log.txt"},
                 hold: fn write ->
                   send(test, {:write, Map.delete(write, :io)})
                   held(ctx, write)
                 end
               )

      assert_received {:write, %{op: :delete, path: ["data", "log.txt"]}}
    end

    @tag :capture_log
    test "an uncertain write is answered nothing, never written, never lost and never refused",
         %{ctx: ctx} do
      requests = [
        write("data/u.txt", "x"),
        %{"action" => "append", "path" => "data/u.txt", "content" => Base.encode64("x")},
        %{"action" => "delete", "path" => "data/u.txt"}
      ]

      for reason <- [:hold_lost, :unknown_outcome, :io_crashed, :unconfirmed],
          request <- requests do
        log =
          capture_log(fn ->
            assert {:error, :unanswered} ==
                     run(ctx, edge(["data/"]), request,
                       hold: fn _write -> {:ok, {:uncertain, reason}} end
                     )
          end)

        # A race the intent's row records is not logged; a store that
        # could not say what it did is.
        assert log =~ "is uncertain: #{reason}" == reason in [:unknown_outcome, :io_crashed]
      end
    end

    @tag :capture_log
    test "a store that wrote nothing is the refusal of its reason, a delete of no file its answer",
         %{ctx: ctx} do
      failed = fn reason -> fn _write -> {:ok, {:failed, {:error, reason}}} end end
      append = %{"action" => "append", "path" => "data/f.txt", "content" => Base.encode64("x")}
      delete = %{"action" => "delete", "path" => "data/f.txt"}

      assert {"storage_conflict", conflict} =
               refused(run(ctx, edge(["data/"]), append, hold: failed.(:precondition_failed)))

      assert conflict =~ "appended nothing"

      assert {"storage_quota_exceeded", _} =
               refused(
                 run(ctx, edge(["data/"]), append,
                   hold: failed.({:limit_reached, :athanor_storage_bytes, 10})
                 )
               )

      assert {"storage_unavailable", _} =
               refused(run(ctx, edge(["data/"]), append, hold: failed.(:storage_unverifiable)))

      # A delete of a file that is not there answers that there was none
      # (cyfr:host's storage.delete answers whether there was a file).
      assert {:ok, %{"path" => "data/f.txt", "deleted" => false}} =
               run(ctx, edge(["data/"]), delete, hold: failed.(:not_found))

      # A backend's words stay in the log: the guest is told the verb.
      assert {"storage_error", "Failed to write file"} =
               refused(
                 run(ctx, edge(["data/"]), write("data/f.txt", "x"),
                   hold: failed.({:s3_error, 500})
                 )
               )

      assert {"storage_error", "Failed to delete file"} =
               refused(run(ctx, edge(["data/"]), delete, hold: failed.(:eacces)))
    end

    test "a refusal is decided before the hold is asked", %{ctx: ctx} do
      test = self()

      hold = fn write ->
        send(test, :held)
        held(ctx, write)
      end

      assert {"storage_path_denied", _} =
               refused(run(ctx, edge(["data/"]), write("aqua/x.txt", "x"), hold: hold))

      refute_received :held
    end
  end

  describe "the boundary" do
    test "a context without an athanor, or with a malformed one, is a typed refusal", %{ctx: _ctx} do
      for athanor <- [nil, "x/../y"] do
        ctx =
          Sanctum.Context.build(
            instance: Arca.Test.SuiteBoot.instance(),
            user_id: "u",
            athanor_id: athanor,
            authenticated: true
          )

        assert {"storage_path_denied", _} =
                 refused(run(ctx, edge(["*"]), write("data/a.txt", "x")))
      end
    end

    @tag :capture_log
    test "a raise below the boundary is a generic storage_error", %{ctx: ctx} do
      # A quota without its keys raises below the checks.
      assert {"storage_error", "Internal storage error."} =
               refused(run(ctx, edge(["data/"]), write("data/a.txt", "x"), quota: %{}))
    end
  end
end
