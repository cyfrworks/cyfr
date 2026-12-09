# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.HandsTest do
  # Each hand as its reagent's call, both ways: every virtual call builds
  # the call of the files 1.0.2 or http 2.0.4 function the case names, and
  # every such call is decided as the virtual actions it is (`canonical`),
  # a call no hand makes as none. What the model reads of an http body is
  # its text.
  use ExUnit.Case, async: true

  alias Aqua.Hands

  @files Hands.reagent_for("files")
  @http Hands.reagent_for("http")

  # `{tool, action, args}` (nil for a call only read back), the reagent,
  # its call, and the canonical operations the call is.
  @cases [
    {{"files", "read", %{"path" => "a.md", "start_line" => 1, "end_line" => 5}}, @files,
     {"api#read-lines", %{"path" => "a.md", "start-line" => 1, "end-line" => 5}}, ["files.read"]},
    {{"files", "read", %{"path" => "a.md"}}, @files, {"api#read-lines", %{"path" => "a.md"}},
     ["files.read"]},
    {{"files", "write", %{"path" => "a.md", "content" => "x"}}, @files,
     {"api#write-text", %{"path" => "a.md", "content" => "x"}}, ["files.write"]},
    {{"files", "edit",
      %{
        "path" => "a.md",
        "edits" => [%{"action" => "replace", "start" => 1, "end" => 1, "content" => "y"}]
      }}, @files,
     {"api#edit",
      %{
        "path" => "a.md",
        "edits" => [%{"action" => "replace", "start" => 1, "end" => 1, "content" => "y"}]
      }}, ["files.edit"]},
    {{"files", "search", %{"base_path" => "src", "pattern" => "*.md"}}, @files,
     {"api#search", %{"base-path" => "src", "pattern" => "*.md"}}, ["files.search"]},
    {{"files", "search", %{}}, @files, {"api#search", %{"base-path" => ".", "pattern" => "*"}},
     ["files.search"]},
    {{"files", "grep", %{"path" => "lib", "pattern" => "todo", "include" => "*.ex"}}, @files,
     {"api#grep", %{"path" => "lib", "pattern" => "todo", "include" => "*.ex"}}, ["files.grep"]},
    {{"files", "tree", %{"path" => "src", "depth" => 2}}, @files,
     {"api#tree", %{"path" => "src", "depth" => 2}}, ["files.tree"]},
    {{"files", "list", %{"path" => "src"}}, @files, {"api#list", %{"path" => "src"}},
     ["files.list"]},
    {{"files", "delete", %{"path" => "a.md"}}, @files, {"api#delete", %{"path" => "a.md"}},
     ["files.delete"]},
    {{"storage", "write", %{"key" => "k", "value" => %{"a" => 1}}}, @files,
     {"api#write-text", %{"path" => "data/storage/k.json", "content" => "{\n  \"a\": 1\n}"}},
     ["storage.write"]},
    {{"storage", "read", %{"key" => "k"}}, @files,
     {"api#read-lines", %{"path" => "data/storage/k.json"}}, ["storage.read"]},
    {{"storage", "list", %{"key" => ""}}, @files,
     {"api#tree", %{"path" => "data/storage", "depth" => 2}}, ["storage.list"]},
    {{"storage", "list", %{"key" => "notes"}}, @files,
     {"api#tree", %{"path" => "data/storage/notes", "depth" => 2}}, ["storage.list"]},
    {{"storage", "delete", %{"key" => "k"}}, @files,
     {"api#delete", %{"path" => "data/storage/k.json"}}, ["storage.delete"]},
    {{"http", "read", %{"url" => "https://example.com"}}, @http,
     {"api#read", %{"url" => "https://example.com"}}, ["http.read"]},
    {{"http", "links", %{"url" => "https://example.com", "max" => 10}}, @http,
     {"api#links", %{"url" => "https://example.com", "max" => 10}}, ["http.links"]},
    {{"http", "metadata", %{"url" => "https://example.com"}}, @http,
     {"api#metadata", %{"url" => "https://example.com"}}, ["http.metadata"]},
    {{"http", "head", %{"url" => "https://example.com"}}, @http,
     {"api#head", %{"url" => "https://example.com"}}, ["http.head"]},
    {{"http", "get", %{"url" => "https://example.com", "headers" => %{"Accept" => "text/html"}}},
     @http,
     {"api#fetch",
      %{
        "url" => "https://example.com",
        "method" => "get",
        "headers" => [["Accept", "text/html"]]
      }}, ["http.get"]},
    {{"http", "post", %{"url" => "https://example.com", "body" => "hello"}}, @http,
     {"api#fetch", %{"url" => "https://example.com", "method" => "post", "body" => "aGVsbG8="}},
     ["http.post"]},
    {{"http", "put", %{"url" => "https://example.com", "body" => "é"}}, @http,
     {"api#fetch", %{"url" => "https://example.com", "method" => "put", "body" => "w6k="}},
     ["http.put"]},
    {{"http", "patch", %{"url" => "https://example.com"}}, @http,
     {"api#fetch", %{"url" => "https://example.com", "method" => "patch"}}, ["http.patch"]},
    {{"http", "options", %{"url" => "https://example.com"}}, @http,
     {"api#fetch", %{"url" => "https://example.com", "method" => "options"}}, ["http.options"]},
    {{"http", "delete", %{"url" => "https://example.com"}}, @http,
     {"api#fetch", %{"url" => "https://example.com", "method" => "delete"}}, ["http.delete"]},
    # Read back only: what a call made outside the hands is decided as.
    {nil, @files, {"api#list", %{"path" => "data/storage/notes"}}, ["storage.list"]},
    {nil, @files, {"api#delete", %{"path" => "data/storage/k.json"}}, ["storage.delete"]},
    {nil, @files, {"api#write-text", %{"path" => "data/storage/k.json", "content" => "\"v\""}},
     ["storage.write"]},
    {nil, @files, {"api#edit", %{"path" => "data/storage/k.json", "edits" => []}}, []},
    {nil, @files, {"api#read-text", %{"path" => "a.md"}}, []},
    {nil, @files, {"api#append", %{"path" => "a.md", "content" => "eA=="}}, []},
    {nil, @http, {"api#fetch", %{"url" => "https://example.com"}}, ["http.get"]},
    # A body that is not text, and one that is not base64, no hand sends.
    {nil, @http, {"api#fetch", %{"url" => "https://x", "method" => "post", "body" => "/w=="}},
     []},
    {nil, @http, {"api#fetch", %{"url" => "https://x", "method" => "post", "body" => "%%"}}, []},
    {nil, @http, {"api#fetch", %{"url" => "https://x", "method" => "trace"}}, []},
    {nil, @http, {"read", %{"url" => "https://x"}}, []}
  ]

  test "every hand is its reagent's call, and every such call is decided as its hand" do
    for {hand, reagent, {function, args}, canonical} <- @cases do
      decided =
        case Hands.canonical(reagent, function, args) do
          {:ok, ops} -> Enum.map(ops, &"#{&1.tool}.#{&1.action}")
          {:error, _} -> []
        end

      assert decided == canonical, "#{function} #{inspect(args)}"

      with {tool, action, hand_args} <- hand do
        assert {:ok, %{reagent: ^reagent, call: call}} = Hands.child_call(tool, action, hand_args)
        assert call == %{"function" => function, "args" => args}, "#{tool}.#{action}"

        # And the call it is decided as builds the same call again.
        {:ok, [%{tool: ^tool, action: ^action, args: canonical_args} | _]} =
          Hands.canonical(reagent, function, args)

        assert Hands.child_call(tool, action, canonical_args) ==
                 {:ok, %{reagent: reagent, call: call}}
      end
    end
  end

  test "the reagents are the virtual tools' own, files for files and storage, http for http" do
    assert @files == "r:local.files"
    assert @http == "r:local.http"
    assert Hands.reagent_for("storage") == @files
  end

  test "references are judged at name level, and only a hand's reagent is a hand" do
    assert Hands.name_level("r:local.files:1.0.0") == "r:local.files"
    assert Hands.name_level("r:local.files") == "r:local.files"
    assert Hands.hand_reagent?("r:local.files:1.0.0")
    assert Hands.hand_reagent?("r:local.http")
    refute Hands.hand_reagent?("r:local.other")
    refute Hands.hand_reagent?("t:local.files")
    assert {:error, :not_virtual} = Hands.canonical("r:local.other", "api#read-lines", %{})

    # A string that is no reference names no hand.
    assert Hands.name_level("local.files") == nil
    refute Hands.hand_reagent?("local.files")
    refute Hands.hand_reagent?("reagent:local.files")
    assert {:error, :not_virtual} = Hands.canonical("local.files", "api#read-lines", %{})
  end

  test "a files call inside the storage boundary is the storage operation" do
    assert {:ok, %{tool: "storage", action: "delete", args: %{"key" => "k"}}} =
             Hands.canonical_files("delete", %{"path" => "data/storage/k.json"})

    assert {:ok, %{tool: "storage", action: "list", args: %{"key" => "notes"}}} =
             Hands.canonical_files("tree", %{"path" => "data/storage/notes"})

    assert {:ok, %{tool: "files", action: "delete"}} =
             Hands.canonical_files("delete", %{"path" => "a.md"})

    assert {:error, :not_a_storage_operation} =
             Hands.canonical_files("grep", %{"path" => "data/storage", "pattern" => "x"})
  end

  test "an entry's source is the source tool's, never the files reagent's" do
    assert {:ok, %{tool: "source", action: "write"}} =
             Hands.canonical_files("write", %{"path" => "entries/local/r/x/1.0.0/src/lib.rs"})

    assert {:ok, %{tool: "source", action: "list"}} =
             Hands.canonical_files("list", %{"path" => "entries"})
  end

  test "the model reads an http method's body as text, and a body that is not text as base64" do
    response = %{
      "status" => 200,
      "content-type" => "text/plain",
      "headers" => [],
      "truncated" => false
    }

    assert Hands.answer("http", "get", %{"ok" => Map.put(response, "body", "aGVsbG8=")}) ==
             %{"ok" => Map.put(response, "body", "hello")}

    assert Hands.answer("http", "post", %{"ok" => Map.put(response, "body", "/w==")}) ==
             %{"ok" => Map.merge(response, %{"body" => "/w==", "body-encoding" => "base64"})}

    # A failure, a page read and a files answer are the reagent's as they are.
    assert Hands.answer("http", "get", %{"err" => %{"status" => 404}}) ==
             %{"err" => %{"status" => 404}}

    page = %{"ok" => %{"url" => "u", "title" => "t", "content" => "c", "word-count" => 1}}
    assert Hands.answer("http", "read", page) == page

    assert Hands.answer("files", "read", %{"ok" => %{"body" => "aGVsbG8="}}) ==
             %{"ok" => %{"body" => "aGVsbG8="}}
  end

  describe "a thread's playground" do
    @mine Prima.UUID7.generate_id("thread")
    @theirs Prima.UUID7.generate_id("thread")

    # The path a files call's reagent call carries, made in `folder`.
    defp placed(action, args, folder) do
      {:ok, %{reagent: @files, call: %{"args" => call_args}}} =
        Hands.child_call("files", action, args, folder)

      call_args[if(action == "search", do: "base-path", else: "path")]
    end

    test "every files call under data/playground/ is made in the turn's own thread's folder" do
      page = "data/playground/#{@mine}/index.html"

      assert placed("write", %{"path" => "data/playground/index.html", "content" => "<p>"}, @mine) ==
               page

      assert placed("read", %{"path" => "data/playground/index.html"}, @mine) == page
      assert placed("delete", %{"path" => "data/playground/index.html"}, @mine) == page

      assert placed("edit", %{"path" => "data/playground/index.html", "edits" => []}, @mine) ==
               page

      assert placed("grep", %{"path" => "data/playground", "pattern" => "x"}, @mine) ==
               "data/playground/#{@mine}"

      for action <- ["list", "tree"],
          do:
            assert(
              placed(action, %{"path" => "data/playground"}, @mine) == "data/playground/#{@mine}"
            )

      assert placed("search", %{"base_path" => "data/playground", "pattern" => "*"}, @mine) ==
               "data/playground/#{@mine}"

      # The daily thread's is one folder, whichever day's.
      assert placed("write", %{"path" => "data/playground/index.html", "content" => ""}, "daily") ==
               "data/playground/daily/index.html"
    end

    test "a path naming another thread's folder, or read as storage reads it, stays in this one's" do
      # Another thread's id names a folder inside this thread's own.
      assert placed(
               "write",
               %{"path" => "data/playground/#{@theirs}/index.html", "content" => ""},
               @mine
             ) ==
               "data/playground/#{@mine}/#{@theirs}/index.html"

      assert placed("read", %{"path" => "data/playground/daily/index.html"}, @mine) ==
               "data/playground/#{@mine}/daily/index.html"

      # A path already in this thread's folder is not placed again.
      assert placed("read", %{"path" => "data/playground/#{@mine}/index.html"}, @mine) ==
               "data/playground/#{@mine}/index.html"

      # Storage drops empty segments, so these are the playground too.
      for path <- [
            "/data/playground/#{@theirs}/index.html",
            "data//playground/#{@theirs}/index.html",
            "data/playground//#{@theirs}/index.html"
          ],
          do:
            assert(
              placed("read", %{"path" => path}, @mine) ==
                "data/playground/#{@mine}/#{@theirs}/index.html",
              path
            )
    end

    test "a way out of the folder is left in the path, for storage to refuse" do
      # `..` stays inside this thread's folder's path, and storage refuses
      # any path that holds one, plain or encoded.
      for path <- [
            "data/playground/../playground/#{@theirs}/index.html",
            "data/playground/%2e%2e/playground/#{@theirs}/index.html"
          ] do
        placed = placed("write", %{"path" => path, "content" => ""}, @mine)
        assert String.starts_with?(placed, "data/playground/#{@mine}/")
        assert {:error, _traversal} = Prima.PathSafety.validate_relative_path(placed)
      end

      # A path that climbs into the playground from outside it is not under
      # it, and storage refuses it as it is.
      outside = "data/x/../playground/#{@theirs}/index.html"
      assert placed("write", %{"path" => outside, "content" => ""}, @mine) == outside
      assert {:error, _traversal} = Prima.PathSafety.validate_relative_path(outside)

      # Nothing on a guest's path decodes an escape, so an encoded slash
      # names a folder of that literal name beside the playground, never a
      # thread's.
      encoded = "data/playground%2F#{@theirs}/index.html"
      assert placed("write", %{"path" => encoded, "content" => ""}, @mine) == encoded
      assert ["data", "playground%2F" <> _, "index.html"] = String.split(encoded, "/")
    end

    test "with no thread a call under it is refused, and every other path is as given" do
      assert {:error, refusal} =
               Hands.child_call("files", "write", %{"path" => "data/playground/index.html"}, nil)

      assert refusal =~ "data/playground/ is a thread's own"
      assert {:ok, _} = Hands.child_call("files", "write", %{"path" => "data/notes.md"}, nil)

      for path <- ["data/notes.md", "data/playgrounds/index.html", "data/storage/k.json", "."],
          do: assert(placed("read", %{"path" => path}, @mine) == path)
    end

    test "a turn's folder is daily on the daily thread and the thread's id on any other" do
      assert Hands.playground_folder(%{kind: "daily", id: @mine}) == "daily"
      assert Hands.playground_folder(%{kind: "workspace", id: @mine}) == @mine
      assert Hands.playground_folder(%{kind: "crew", id: @theirs}) == @theirs
      assert Hands.playground_folder(%{kind: "workspace", id: "daily"}) == nil
      assert Hands.playground_folder(%{kind: "workspace", id: "../x"}) == nil
      assert Hands.playground_folder(nil) == nil
    end
  end

  test "request_setup.open builds no child call" do
    assert {:error, _} = Hands.child_call("request_setup", "open", %{})
  end
end

defmodule Aqua.HandsLaunchAccountsTest do
  # What a turn reads, once, of the accounts its launches may name: each
  # reagent whose own default profile binds named accounts, with the
  # names, never a vault entry, its id or a value.
  use ExUnit.Case, async: false

  alias Aqua.Hands
  alias Sanctum.Consent.{Commit, Plan}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "hands_accounts_#{System.unique_integer([:positive])}")

    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp app!(ctx, name, accounts) do
    manifest = %{
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:example.com",
          "reason" => "to call the example API",
          "fields" => ["KEY"],
          "hosts" => ["api.example.com"]
        }
      },
      "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    entry = fn label ->
      {:ok, view} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "#{name} #{label}",
          kind: "api_key",
          provider_hint: "example.com",
          fields: %{"KEY" => "secret-#{name}-#{label}"},
          destination: %{"hosts" => ["api.example.com"]},
          disclose: true
        })

      view
    end

    ref = "r:local." <> name

    bindings =
      [%{need: "api_key", entry_id: entry.("default").id}] ++
        Enum.map(accounts, &%{need: "api_key", name: &1, entry_id: entry.(&1).id})

    decisions = %{ref: ref, bindings: bindings}
    {:ok, plan} = Plan.plan(ctx, %{ref: ref})
    {:ok, preview} = Commit.preview(ctx, decisions)

    {:ok, _} =
      Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    ref
  end

  test "each reagent whose own profile binds named accounts, with the names, by reference", %{
    ctx: ctx
  } do
    mailer = app!(ctx, "hands-mailer", ["Work", "Personal"])
    db = app!(ctx, "hands-db", ["Supabase 2"])
    _plain = app!(ctx, "hands-plain", [])

    assert %{apps: apps, truncated?: false} = Hands.launch_accounts(ctx)
    assert apps == [{db, ["Supabase 2"]}, {mailer, ["Personal", "Work"]}]

    # The names alone: no entry, its id, or what it holds.
    {:ok, entries} = Sanctum.Vault.list(ctx)
    assert length(entries) >= 6
    text = inspect(apps)
    refute text =~ "secret-"

    for entry <- entries, do: refute(text =~ entry.id)

    # The request the turn sends says the same, the default as what
    # omitting the account takes.
    description =
      %{"execution.run" => "offered"}
      |> Aqua.Loop.Request.tool_definitions(accounts: Hands.launch_accounts(ctx))
      |> Enum.find(&(&1["name"] == "execution"))
      |> get_in(["parameters", "properties", "connection", "description"])

    assert description =~ ~s[#{db} ("Supabase 2")]
    assert description =~ ~s[#{mailer} ("Personal", "Work")]
    assert description =~ "omit `connection` for its default account"
    refute description =~ "hands-plain"
    for entry <- entries, do: refute(description =~ entry.id)
  end

  @tag :capture_log
  test "a read that fails keeps the declared description, never that no reagent binds an account",
       %{ctx: ctx} do
    _app = app!(ctx, "hands-unread", ["Work"])
    Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")

    assert Hands.launch_accounts(ctx) == nil

    description =
      %{"execution.run" => "offered"}
      |> Aqua.Loop.Request.tool_definitions(accounts: Hands.launch_accounts(ctx))
      |> Enum.find(&(&1["name"] == "execution"))
      |> get_in(["parameters", "properties", "connection", "description"])

    refute description =~ "No reagent binds a named account"
    refute description =~ "Reagents with named accounts"
    assert description =~ "a run started outside a chain asks its profile's own calls for it"
  end
end
