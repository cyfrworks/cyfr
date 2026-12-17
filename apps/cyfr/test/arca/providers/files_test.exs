# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Providers.FilesTest.Store do
  @moduledoc false
  # The Local adapter, with the process that reaches an armed point
  # killed there: `:probe` (the read of the custody copy a publication
  # starts from, after the acceptance committed and its completer claimed
  # the receipt and chose a path), `:create` (the store of a guest object's
  # generation under `data/`, killed once its bytes landed and before it
  # answers) and `:release` (the delete of a custody copy). A probe may
  # instead `:fail`, answering `{:error, :eio}`.
  use Arca.Storage.TestDouble

  @points {__MODULE__, :points}

  def arm(points) when is_map(points), do: :persistent_term.put(@points, points)
  def reset, do: :persistent_term.erase(@points)

  def last_modified(actor, path), do: Arca.Adapters.Local.last_modified(actor, path)

  def get(actor, ["payloads", "receipts" | _] = path) do
    case point(:probe) do
      :kill -> die()
      :fail -> {:error, :eio}
      nil -> super(actor, path)
    end
  end

  def get(actor, path), do: super(actor, path)

  def put(actor, ["objects", _generation, "data", "inbox" | _] = key, content) do
    result = super(actor, key, content)
    if point(:create) == :kill, do: die(), else: result
  end

  def put(actor, path, content), do: super(actor, path, content)

  def delete(actor, ["payloads", "receipts" | _] = path) do
    if point(:release) == :kill, do: die(), else: super(actor, path)
  end

  def delete(actor, path), do: super(actor, path)

  defp point(kind), do: @points |> :persistent_term.get(%{}) |> Map.get(kind)

  defp die do
    Process.exit(self(), :kill)

    receive do
    after
      :infinity -> :ok
    end
  end
end

defmodule Arca.Providers.FilesTest do
  @moduledoc """
  The `file` tool is `Arca.Files` on the wire: the same folders, the same
  refusals, reads behind `storage_read` and changes behind
  `storage_write`, external-plane only, and a handler given the caller's
  actor alone. Its offer actions are `Arca.FileOffers` on the wire: what
  the handlers add over the store (the count, the sender, the owner, the
  default folder, the answers' shapes and the refusals' words), and a
  transfer finished once whatever point a crash leaves it at.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Catalog
  alias Arca.Providers.Files, as: Tool
  alias Arca.Providers.FilesTest.Store
  alias Arca.Schemas.{FileOffer, FileReceipt}

  @events for kind <- ~w(offered accepted declined withdrawn expired)a,
              do: [:cyfr, :arca, :file_offer, kind]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "file_tool_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  test "a read answers a guest object's recorded read threads, and none for a file that records none",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    {:ok, {_module, %{operations: operations}}} = Sanctum.Catalog.lookup("file")
    read = Enum.find(operations, &(&1.action == "read"))

    :ok = Arca.put(actor, ["data", "region.txt"], "eu-west", threads: ["thr_b", "thr_a"])

    assert {:ok, answer} =
             Tool.handle("file", actor, %{"action" => "read", "path" => "data/region.txt"})

    assert answer.read_threads == ["thr_a", "thr_b"]
    assert Prima.Operation.read_threads(read, actor, {:ok, answer}) == ["thr_a", "thr_b"]

    :ok = Arca.put(actor, ["data", "bare.txt"], "mine")

    assert {:ok, bare} =
             Tool.handle("file", actor, %{"action" => "read", "path" => "data/bare.txt"})

    assert bare.read_threads == []
    assert Prima.Operation.read_threads(read, actor, {:ok, bare}) == []

    :ok = Arca.ensure_roots(actor)
    :ok = Arca.put(actor, ["threads", "t1", "note.txt"], "kept")

    assert {:ok, unrecorded} =
             Tool.handle("file", actor, %{"action" => "read", "path" => "threads/t1/note.txt"})

    refute Map.has_key?(unrecorded, :read_threads)
    assert Prima.Operation.read_threads(read, actor, {:ok, unrecorded}) == []
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  test "the answers of file's actions name no other action" do
    [tool] = Tool.tools()
    assert tool.output_schema
    actions = Enum.map(tool.operations, & &1.action)

    for action <- actions do
      view = Prima.Operation.restrict(tool, [action])

      # A folder's tier `read` is the store's word for what the folder
      # allows, not the action: that one enum value is set aside.
      schema =
        if action == "list",
          do:
            update_in(
              view.output_schema,
              ["properties", "tier", "enum"],
              &List.delete(&1, "read")
            ),
          else: view.output_schema

      words =
        schema
        |> Jason.encode!()
        |> String.downcase()
        |> String.split(~r/[^a-z_]+/)

      assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
    end
  end

  # An offer's and a receipt's status are their store's vocabularies
  # (`Arca.Schemas.FileOffer`, `Arca.Schemas.FileReceipt`), and an offer or
  # an acceptance carries at least one file.
  test "the offer actions' statuses carry their vocabularies, and their files at least one" do
    [tool] = Tool.tools()
    op = &Enum.find(tool.operations, fn op -> op.action == &1 end)
    full = &Prima.Operation.example_answer(op.(&1), &2, :full)

    for {action, entry, path} <- [
          {"decline", "declined", [:status]},
          {"withdraw", "withdrawn", [:status]},
          {"accept", "acceptance", [:receipts, Access.at(0), :status]},
          {"offers", "offers", [:inbox, Access.at(0), :status]},
          {"offers", "offers", [:receipts, Access.at(0), :status]}
        ] do
      wrong = put_in(full.(action, entry), path, "__unknown__")
      refute Prima.Operation.answer_error(op.(action), entry, wrong) == nil, action
    end

    for {action, entry, field} <- [
          {"offer", "offer", :files},
          {"accept", "acceptance", :receipts}
        ] do
      empty = Map.put(full.(action, entry), field, [])
      refute Prima.Operation.answer_error(op.(action), entry, empty) == nil, action
    end
  end

  test "each success of a file's own actions is its declared entry", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    held = &Prima.Test.Answers.assert_answer(Tool, "file", &1, &2, &3)
    call = fn action, args -> Tool.handle("file", actor, Map.put(args, "action", action)) end

    held.("write", "written", call.("write", %{"path" => "data/a.txt", "content" => "alpha"}))
    held.("list", "folder", call.("list", %{"path" => "data"}))
    held.("list", "folder", call.("list", %{}))
    held.("read", "guest_object", call.("read", %{"path" => "data/a.txt"}))

    :ok = Arca.ensure_roots(actor)
    :ok = Arca.put(actor, ["threads", "t1", "note.txt"], "kept")
    held.("read", "file", call.("read", %{"path" => "threads/t1/note.txt"}))

    held.("move", "moved", call.("move", %{"path" => "data/a.txt", "to" => "data/b.txt"}))
    held.("delete", "deleted", call.("delete", %{"path" => "data/b.txt"}))
  end

  test "the annotations: reads behind storage_read, changes behind storage_write, no chain" do
    actions = Tool.definition().annotations.actions

    assert actions["list"] == %{
             kind: :read,
             planes: [:external],
             permission: :storage_read,
             auth: :required
           }

    assert actions["read"] == %{
             kind: :read,
             planes: [:external],
             permission: :storage_read,
             auth: :required
           }

    assert actions["write"] == %{
             kind: :write,
             planes: [:external],
             permission: :storage_write,
             auth: :required
           }

    assert actions["delete"] == %{
             kind: :destructive,
             auth: :required,
             planes: [:external],
             permission: :storage_write
           }

    # A move names no resource.
    assert actions["move"] == %{
             kind: :write,
             planes: [:external],
             permission: :storage_write,
             auth: :required
           }

    resources = Map.new(Tool.definition().operations, &{&1.action, &1.resource})
    assert resources["move"] == nil

    assert :ok = Catalog.audit_action_kinds([Tool])
    assert "file" in Enum.map(Catalog.list_tools(), & &1.name)
  end

  test "the offer actions: all but a withdrawal are interactive, and none is a chain's" do
    actions = Tool.definition().annotations.actions
    write = %{kind: :write, planes: [:external], permission: :storage_write, auth: :required}

    assert actions["offer"] == Map.put(write, :consent, :interactive)
    assert actions["accept"] == Map.put(write, :consent, :interactive)
    assert actions["decline"] == Map.put(write, :consent, :interactive)
    assert actions["withdraw"] == write

    assert actions["offers"] == %{
             kind: :read,
             planes: [:external],
             permission: :storage_read,
             consent: :interactive,
             auth: :required
           }

    # `paths` is a list, which no resource declaration names; the four
    # path actions keep theirs.
    resources = Map.new(Tool.definition().operations, &{&1.action, &1.resource})
    assert resources["offer"] == nil
    assert resources["read"] == {"path", :storage_path}

    schema = Tool.definition().input_schema
    assert %{"type" => "array", "minItems" => 1, "maxItems" => 10} = schema["properties"]["paths"]
  end

  test "the catalog serves the tree in the console's words", %{ctx: ctx} do
    assert {:ok, %{entries: folders}} =
             Sanctum.Gate.call_external("file", ctx, %{"action" => "list"})

    assert Enum.map(folders, & &1.name) == ~w(data aqua entries threads notes)

    assert {:ok, %{written: "data/hello.txt", size: 5}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "write",
               "path" => "data/hello.txt",
               "content" => "hello"
             })

    assert {:ok, %{content: "hello", encoding: "utf8"}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "read",
               "path" => "data/hello.txt"
             })

    assert {:ok, %{entries: [%{name: "hello.txt", kind: :file, size: 5}]}} =
             Sanctum.Gate.call_external("file", ctx, %{"action" => "list", "path" => "data"})

    assert {:ok, %{moved: "data/hello.txt", to: "data/greetings/hello.txt"}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "move",
               "path" => "data/hello.txt",
               "to" => "data/greetings/hello.txt"
             })

    assert {:error, {:not_found, "File", "data/hello.txt"}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "read",
               "path" => "data/hello.txt"
             })

    assert {:ok, %{moved: "data/greetings/hello.txt", to: "data/hello.txt"}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "move",
               "path" => "data/greetings/hello.txt",
               "to" => "data/hello.txt"
             })

    assert {:ok, %{deleted: "data/hello.txt"}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "delete",
               "path" => "data/hello.txt"
             })

    assert {:error, {:not_found, "File", "data/hello.txt"}} =
             Sanctum.Gate.call_external("file", ctx, %{
               "action" => "read",
               "path" => "data/hello.txt"
             })

    assert {:error, {:not_found, "Folder", "payloads"}} =
             Sanctum.Gate.call_external("file", ctx, %{"action" => "list", "path" => "payloads"})
  end

  # The listing reads the delete's own check: an entry it marks refused
  # is one the delete refuses in those words, and one it does not deletes.
  test "a listing carries the delete's own refusal, and the delete answers it", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.ensure_roots(actor)
    :ok = Aqua.Files.Seed.ensure(ctx)
    :ok = Arca.put(actor, ["data", "own.txt"], "mine")

    list = fn path ->
      {:ok, %{entries: entries}} =
        Sanctum.Gate.call_external("file", ctx, %{"action" => "list", "path" => path})

      Map.new(entries, &{&1.name, &1.delete_refused})
    end

    delete = &Sanctum.Gate.call_external("file", ctx, %{"action" => "delete", "path" => &1})

    shipped = "'aqua/aqua.md' ships with the server and cannot be deleted"
    assert %{"aqua.md" => ^shipped} = list.("aqua")
    assert {:error, {:invalid_argument, ^shipped}} = delete.("aqua/aqua.md")

    assert list.("data") == %{"own.txt" => nil}
    assert {:ok, %{deleted: "data/own.txt"}} = delete.("data/own.txt")
  end

  test "a missing argument and an unknown action answer in words", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)

    assert {:error, {:invalid_argument, "Missing required argument: path"}} =
             Tool.handle("file", actor, %{"action" => "read"})

    assert {:error, {:invalid_argument, "write needs path and content"}} =
             Tool.handle("file", actor, %{"action" => "write", "path" => "data/x"})

    assert {:error, {:invalid_argument, "offer needs paths and to"}} =
             Tool.handle("file", actor, %{"action" => "offer", "paths" => ["data/x"]})

    for action <- ~w(accept decline withdraw) do
      assert {:error, {:invalid_argument, "Missing required argument: offer_id"}} =
               Tool.handle("file", actor, %{"action" => action})
    end

    assert {:error, {:invalid_argument, "move needs path and to"}} =
             Tool.handle("file", actor, %{"action" => "move", "path" => "data/x"})

    assert {:error, {:unknown_action, "file.rename"}} =
             Tool.handle("file", actor, %{"action" => "rename"})

    assert {:error, :action_missing} = Tool.handle("file", actor, %{})
  end

  test "the handler is declared for the actor, and a context is not one", %{ctx: ctx} do
    assert Tool.context_kind() == :actor
    assert Prima.Provider.context_kind(Tool) == :actor
    assert Tool.service() == "arca"

    assert_raise FunctionClauseError, fn ->
      Tool.handle("file", ctx, %{"action" => "list"})
    end
  end

  test "an actor with no athanor is refused at the door", %{ctx: ctx} do
    tenantless = %{Sanctum.Context.actor(ctx) | athanor_id: nil}
    assert {:error, :missing_tenant} = Tool.handle("file", tenantless, %{"action" => "list"})

    assert {:error, :missing_tenant} =
             Tool.handle("file", tenantless, %{"action" => "read", "path" => "data/x"})

    for args <- [
          %{"action" => "offer", "paths" => ["data/x"], "to" => "usr_other"},
          %{"action" => "offers"},
          %{"action" => "accept", "offer_id" => "ofr_x"},
          %{"action" => "decline", "offer_id" => "ofr_x"},
          %{"action" => "withdraw", "offer_id" => "ofr_x"}
        ] do
      assert {:error, :missing_tenant} = Tool.handle("file", tenantless, args)
    end
  end

  test "a key with storage_read reads and cannot write", %{ctx: ctx} do
    reader = %{
      ctx
      | auth_method: :api_key,
        permissions: MapSet.new([:storage_read])
    }

    assert {:ok, %{entries: _}} =
             Sanctum.Gate.call_external("file", reader, %{"action" => "list"})

    assert {:error, _refused} =
             Sanctum.Gate.call_external("file", reader, %{
               "action" => "write",
               "path" => "data/x.txt",
               "content" => "x"
             })

    refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "x.txt"])

    :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "kept.txt"], "k")

    assert {:error, _refused} =
             Sanctum.Gate.call_external("file", reader, %{
               "action" => "move",
               "path" => "data/kept.txt",
               "to" => "data/gone.txt"
             })

    assert Arca.exists?(Sanctum.Context.actor(ctx), ["data", "kept.txt"])
    refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "gone.txt"])
  end

  test "a key deletes under threads/ as under data/: storage_write deletes, storage_read does not",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["threads", "t1", "m1", "0-a.txt"], "a")
    :ok = Arca.put(actor, ["threads", "t1", "m2", "0-b.txt"], "b")

    reader = %{ctx | auth_method: :api_key, permissions: MapSet.new([:storage_read])}

    assert {:ok, %{entries: [%{name: "t1"}]}} =
             Sanctum.Gate.call_external("file", reader, %{"action" => "list", "path" => "threads"})

    assert {:error, _refused} =
             Sanctum.Gate.call_external("file", reader, %{
               "action" => "delete",
               "path" => "threads/t1/m1/0-a.txt"
             })

    assert Arca.exists?(actor, ["threads", "t1", "m1", "0-a.txt"])

    writer = %{ctx | auth_method: :api_key, permissions: MapSet.new([:storage_write])}

    assert {:ok, %{deleted: "threads/t1/m1/0-a.txt"}} =
             Sanctum.Gate.call_external("file", writer, %{
               "action" => "delete",
               "path" => "threads/t1/m1/0-a.txt"
             })

    assert {:ok, %{deleted: "threads/t1"}} =
             Sanctum.Gate.call_external("file", writer, %{
               "action" => "delete",
               "path" => "threads/t1"
             })

    refute Arca.exists?(actor, ["threads", "t1", "m2", "0-b.txt"])

    # Writing stays the threads' own, for a key as for anyone.
    assert {:error, _refused} =
             Sanctum.Gate.call_external("file", writer, %{
               "action" => "write",
               "path" => "threads/t1/m1/new.txt",
               "content" => "x"
             })

    refute Arca.exists?(actor, ["threads", "t1", "m1", "new.txt"])
  end

  test "a chain reaches no delete under threads/, whatever its authority grants", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["threads", "t1", "m1", "0-a.txt"], "a")

    guest =
      Sanctum.Context.enter_guest(%{
        ctx
        | origin: :programmatic,
          permissions: MapSet.new([:*]),
          authenticated: true
      })

    assert {:error, refused} =
             Sanctum.Gate.call_in_chain(
               "file",
               guest,
               %{"action" => "delete", "path" => "threads/t1/m1/0-a.txt"},
               granting_authority(["file.delete"]),
               lineage: Cyfr.Test.AttemptFixtures.lineage!(guest)
             )

    # Refused at admission, by the plane: the action is external-only.
    assert %Prima.Refusal{stage: :admission, message: message} = refused
    assert message == "Tool action 'file.delete' is not reachable from a running chain"
    assert Arca.exists?(actor, ["threads", "t1", "m1", "0-a.txt"])
  end

  # An owner authority whose ingress edge names `tools`, under the platform
  # ceiling: everything a chain could be granted.
  defp granting_authority(tools) do
    node = "r:local.files-test"

    graph = %{
      "canonical" => "jcs-1",
      "nodes" => %{
        node => %{
          "limits" => %{
            "timeout" => "1m",
            "max_memory_bytes" => 67_108_864,
            "max_request_size" => 1_048_576,
            "max_response_size" => 5_242_880,
            "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
            "max_concurrent_tasks" => 10
          },
          "edges" => %{"@ingress" => %{"tools" => tools}}
        }
      }
    }

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, auth} =
      Prima.Authority.root(
        %{source_ref: node, activation: %{node => "sha256:files"}},
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  # ---------------------------------------------------------------------------
  # Sending a copy
  # ---------------------------------------------------------------------------

  describe "sending a copy" do
    setup do
      Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Store)

      n = System.unique_integer([:positive])
      sender = person!("s", n)
      recipient = person!("r", n)
      stranger = person!("x", n)
      Arca.Test.Shares.thread!([sender.id, recipient.id])

      on_exit(fn -> Store.reset() end)

      {:ok, sender: sender, recipient: recipient, stranger: stranger}
    end

    test "acceptance publishes the offered snapshot once across a crash and retry",
         %{sender: sender, recipient: recipient} do
      # The four points between the acceptance's commit and `completed`:
      # before the create, after it landed and before `published`, after
      # `published` and before `completed`, after `completed` and before
      # the custody copy's release.
      for point <- [:probe, :create, :published, :release] do
        name = "#{point}.txt"
        offered = "offered #{point} bytes"
        source!(sender, name, offered)

        assert {:ok, %{offer_id: offer_id}} =
                 call(sender, %{
                   "action" => "offer",
                   "paths" => ["data/docs/#{name}"],
                   "to" => recipient.id
                 })

        # Later edits do not follow the offer: the copy is the snapshot.
        :ok = Arca.put(sender.actor, ["data", "docs", name], "edited after offering")

        accept = fn ->
          Tool.handle("file", recipient.actor, %{"action" => "accept", "offer_id" => offer_id})
        end

        killed_at!(if(point == :published, do: :create, else: point), accept)
        inbox = ["data", "inbox", sender.id]

        # What the kill left: the receipt names the next step.
        case point do
          :probe ->
            assert [%{status: "received", attempt_state: "chosen", ever_issued: false}] =
                     receipt_rows(offer_id)

          create when create in [:create, :published] ->
            assert [%{status: "received", attempt_state: "issued", ever_issued: true}] =
                     receipt_rows(offer_id)

            # The create's bytes are stored at their generation and never
            # settled, so nothing reads them.
            assert {:error, :not_found} = Arca.get(recipient.actor, inbox ++ [offer_id, name])

          :release ->
            assert [%{status: "completed"}] = receipt_rows(offer_id)
            assert {:ok, [_copy]} = custody(recipient, offer_id)
        end

        # No storage call separates `published` from `completed`, so the
        # row and the path are left as a kill between the two would leave
        # them: the create settled, the receipt published.
        if point == :published do
          :ok = Arca.put(recipient.actor, inbox ++ [offer_id, name], offered)
          set_receipts!(offer_id, status: "published")
        end

        # The killed completer's lease runs out; the sweep takes over.
        set_receipts!(offer_id, completing_until: DateTime.add(DateTime.utc_now(), -60, :second))
        assert {:ok, 1} = Arca.Retention.FileReceipts.prune(sweeper(recipient), 7, false)

        assert {:ok, folders} = Arca.list(recipient.actor, inbox)
        assert offer_id in folders
        refute "#{offer_id}-2" in folders
        assert {:ok, [^name]} = Arca.list(recipient.actor, inbox ++ [offer_id])
        assert {:ok, ^offered} = Arca.get(recipient.actor, inbox ++ [offer_id, name])

        assert [%{status: "completed"}] = receipt_rows(offer_id)
        assert {:ok, []} = custody(recipient, offer_id)

        assert {:ok, []} =
                 Arca.Storage.list_prefix(sender.actor, ["payloads", "offers", offer_id])

        # A retried acceptance is refused: the transfer has one outcome.
        assert {:error, {:conflict, message}} =
                 Tool.handle("file", recipient.actor, %{
                   "action" => "accept",
                   "offer_id" => offer_id
                 })

        assert message =~ "was accepted"
        assert {:ok, [^name]} = Arca.list(recipient.actor, inbox ++ [offer_id])
      end

      assert {:ok, %{receipts: [], inbox: inbox}} = call(recipient, %{"action" => "offers"})
      assert length(inbox) == 4
      assert Enum.all?(inbox, &(&1.status == "accepted" and &1.sender == sender.id))
    end

    test "an offer and its acceptance answer in the operation's shapes, the store announcing once",
         %{sender: sender, recipient: recipient} do
      test_pid = self()
      handler = "file-tool-offers-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(
          handler,
          @events,
          fn event, _measurements, metadata, _config ->
            send(test_pid, {:offer_event, event, metadata.offer_id})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      source!(sender, "a.txt", "alpha")
      source!(sender, "b.txt", "beta-bytes")

      assert {:ok, %{offer_id: offer_id, recipient: to, expires_at: %DateTime{}, files: files}} =
               call(sender, %{
                 "action" => "offer",
                 "paths" => ["data/docs/a.txt", "data/docs/b.txt"],
                 "to" => recipient.id
               })

      assert to == recipient.id

      assert Enum.sort_by(files, & &1.filename) == [
               %{filename: "a.txt", size: 5},
               %{filename: "b.txt", size: 10}
             ]

      assert {:ok, %{inbox: inbox, outbox: [], receipts: []}} =
               call(recipient, %{"action" => "offers"})

      assert Enum.sort_by(inbox, & &1.filename) == [
               %{
                 offer_id: offer_id,
                 status: "offered",
                 filename: "a.txt",
                 size: 5,
                 expires_at: hd(inbox).expires_at,
                 sender: sender.id,
                 folder: "data/inbox/#{sender.id}"
               },
               %{
                 offer_id: offer_id,
                 status: "offered",
                 filename: "b.txt",
                 size: 10,
                 expires_at: hd(inbox).expires_at,
                 sender: sender.id,
                 folder: "data/inbox/#{sender.id}"
               }
             ]

      assert {:ok, %{inbox: [], outbox: outbox}} = call(sender, %{"action" => "offers"})
      assert Enum.all?(outbox, &(&1.recipient == recipient.id and &1.status == "offered"))
      refute Enum.any?(outbox, &Map.has_key?(&1, :sender))
      refute Enum.any?(outbox, &Map.has_key?(&1, :folder))

      assert {:ok, %{offer_id: ^offer_id, folder: folder, receipts: receipts}} =
               call(recipient, %{"action" => "accept", "offer_id" => offer_id})

      assert folder == "data/inbox/#{sender.id}/#{offer_id}/"

      assert Enum.sort_by(receipts, & &1.filename) == [
               %{
                 offer_id: offer_id,
                 filename: "a.txt",
                 size: 5,
                 status: "completed",
                 attempt_state: "issued",
                 delivery: "landed"
               },
               %{
                 offer_id: offer_id,
                 filename: "b.txt",
                 size: 10,
                 status: "completed",
                 attempt_state: "issued",
                 delivery: "landed"
               }
             ]

      assert {:ok, %{content: "beta-bytes"}} =
               Arca.Files.read(recipient.actor, folder <> "b.txt")

      # One announcement per file per transition, the store's; the
      # handlers add none.
      for kind <- [:offered, :accepted], _file <- 1..2 do
        assert_receive {:offer_event, [:cyfr, :arca, :file_offer, ^kind], ^offer_id}
      end

      refute_received {:offer_event, _event, _offer_id}
    end

    test "each success of an offer's actions is its declared entry, and its receipts read their least answers",
         %{sender: sender, recipient: recipient} do
      held = &Prima.Test.Answers.assert_answer(Tool, "file", &1, &2, &3)
      [tool] = Tool.tools()

      least =
        &Prima.Operation.example_answer(
          Enum.find(tool.operations, fn op -> op.action == &1 end),
          &2,
          :least
        )

      source!(sender, "a.txt", "alpha")

      %{offer_id: offer_id} =
        held.("offer", "offer", offer(sender, ["data/docs/a.txt"], recipient.id))

      assert {:ok, %{details: %{"files" => [_]}, kept: %{offer_id: ^offer_id}}} =
               Tool.described_offer(sender.actor, %{}, %{
                 least.("offer", "offer")
                 | offer_id: offer_id
               })

      assert %{inbox: [_]} = held.("offers", "offers", call(recipient, %{"action" => "offers"}))

      held.(
        "accept",
        "acceptance",
        call(recipient, %{"action" => "accept", "offer_id" => offer_id})
      )

      assert {:ok, %{details: %{"folder" => _, "files" => [_]}, kept: %{offer_id: ^offer_id}}} =
               Tool.described_accept(
                 recipient.actor,
                 %{},
                 %{least.("accept", "acceptance") | offer_id: offer_id}
               )

      %{offer_id: declined} =
        held.("offer", "offer", offer(sender, ["data/docs/a.txt"], recipient.id))

      held.(
        "decline",
        "declined",
        call(recipient, %{"action" => "decline", "offer_id" => declined})
      )

      assert {:ok, %{kept: %{offer_id: ^declined}}} =
               Tool.described_decline(
                 recipient.actor,
                 %{},
                 %{least.("decline", "declined") | offer_id: declined}
               )

      %{offer_id: withdrawn} =
        held.("offer", "offer", offer(sender, ["data/docs/a.txt"], recipient.id))

      held.(
        "withdraw",
        "withdrawn",
        call(sender, %{"action" => "withdraw", "offer_id" => withdrawn})
      )
    end

    test "the handler refuses more than ten files, none, and an offer to oneself, before the store",
         %{sender: sender, recipient: recipient} do
      source!(sender, "a.txt", "alpha")
      eleven = for i <- 1..11, do: "data/docs/f#{i}.txt"

      assert {:error, {:invalid_argument, "An offer carries at most 10 files"}} =
               Tool.handle("file", sender.actor, %{
                 "action" => "offer",
                 "paths" => eleven,
                 "to" => recipient.id
               })

      assert {:error, {:invalid_argument, "An offer names at least one file under data/"}} =
               Tool.handle("file", sender.actor, %{
                 "action" => "offer",
                 "paths" => [],
                 "to" => recipient.id
               })

      assert {:error,
              {:invalid_argument,
               "An offer goes to another person; to copy a file within your own athanor, write it"}} =
               Tool.handle("file", sender.actor, %{
                 "action" => "offer",
                 "paths" => ["data/docs/a.txt"],
                 "to" => sender.id
               })

      # The gate refuses the count from the declaration as well.
      for paths <- [eleven, []] do
        assert {:error, %Prima.Refusal{stage: :admission}} =
                 call(sender, %{"action" => "offer", "paths" => paths, "to" => recipient.id})
      end

      assert {:ok, %{outbox: []}} = call(sender, %{"action" => "offers"})
      assert {:ok, []} = Arca.Storage.list_prefix(sender.actor, ["payloads", "offers"])
    end

    test "an offer from an athanor archived since is refused as archived, nothing of it standing",
         %{sender: sender, recipient: recipient} do
      source!(sender, "a.txt", "alpha")

      Sanctum.TestContext.archive!(sender.home.id)

      assert {:error, :archived} =
               Tool.handle("file", sender.actor, %{
                 "action" => "offer",
                 "paths" => ["data/docs/a.txt"],
                 "to" => recipient.id
               })

      assert Prima.Refusal.message(:archived) == "This athanor is archived — nothing runs in it"
      assert {:ok, []} = Arca.Storage.list_prefix(sender.actor, ["payloads", "offers"])
    end

    test "refusals name the caller's own path, folder or offer",
         %{sender: sender, recipient: recipient, stranger: stranger} do
      source!(sender, "a.txt", "alpha")

      assert {:error, {:invalid_argument, message}} =
               offer(sender, ["data/docs/a.txt"], stranger.id)

      assert message =~ "You share no thread with #{stranger.id}"

      # An id no person row holds is no person, whatever seats name it: no
      # seat takes it, so the row is written as damage.
      nobody = "usr_f0nobody#{System.unique_integer([:positive])}"
      thread = Arca.Test.Shares.thread!([sender.id])

      {1, _} =
        Arca.Repo.insert_all(Arca.Schemas.SharedThreadMember, [
          %{
            id: Prima.UUID7.generate_id("stm"),
            thread_id: thread.id,
            user_id: nobody,
            status: "active",
            added_by: sender.id,
            created_at: DateTime.utc_now()
          }
        ])

      assert {:error, {:invalid_argument, message}} =
               offer(sender, ["data/docs/a.txt"], nobody)

      assert message == "#{nobody} is no person of this CYFR"

      for outside <- ["notes/n.md", "entries/local/r/x/0.1.0/x.wasm"] do
        assert {:error, {:invalid_argument, message}} = offer(sender, [outside], recipient.id)

        assert message ==
                 "'#{outside}' is not a file under data/ — only files under data/ are offered"
      end

      assert {:error, {:not_found, "File", "data/docs/gone.txt"}} =
               offer(sender, ["data/docs/a.txt", "data/docs/gone.txt"], recipient.id)

      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      # Into entries/: refused, the offer still open.
      assert {:error, {:invalid_argument, message}} =
               call(recipient, %{
                 "action" => "accept",
                 "offer_id" => offer_id,
                 "folder" => "entries/local"
               })

      assert message =~ "'entries/local' is not a folder under data/"

      # The sender declines nothing: withdrawing is theirs. The recipient
      # withdraws nothing: declining is theirs.
      assert {:error, {:invalid_argument, message}} =
               call(sender, %{"action" => "decline", "offer_id" => offer_id})

      assert message =~ "withdraw it instead"

      assert {:error, {:invalid_argument, message}} =
               call(recipient, %{"action" => "withdraw", "offer_id" => offer_id})

      assert message =~ "decline it instead"

      # Another person's offer is not found, whoever asks.
      for action <- ~w(accept decline withdraw) do
        assert {:error, {:not_found, "Offer", ^offer_id}} =
                 call(stranger, %{"action" => action, "offer_id" => offer_id})
      end

      assert [%{status: "offered"}] = offer_rows(offer_id)

      # Expired: refused.
      set_offers!(offer_id, expires_at: DateTime.add(DateTime.utc_now(), -60, :second))

      assert {:error, {:conflict, message}} =
               call(recipient, %{"action" => "accept", "offer_id" => offer_id})

      assert message == "Offer #{offer_id} has expired"

      # Accepted: withdrawing and declining are refused, the copy stands.
      assert {:ok, %{offer_id: second}} = offer(sender, ["data/docs/a.txt"], recipient.id)
      assert {:ok, _} = call(recipient, %{"action" => "accept", "offer_id" => second})

      assert {:error, {:conflict, message}} =
               call(sender, %{"action" => "withdraw", "offer_id" => second})

      assert message =~ "was accepted"

      assert {:error, {:conflict, _}} =
               call(recipient, %{"action" => "decline", "offer_id" => second})

      assert {:ok, "alpha"} =
               Arca.get(recipient.actor, ["data", "inbox", sender.id, second, "a.txt"])

      # Declined and withdrawn: each said once.
      assert {:ok, %{offer_id: third}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      assert {:ok, %{offer_id: ^third, status: "declined"}} =
               call(recipient, %{"action" => "decline", "offer_id" => third})

      assert {:error, {:conflict, message}} =
               call(recipient, %{"action" => "accept", "offer_id" => third})

      assert message =~ "was declined"

      assert {:ok, %{offer_id: fourth}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      assert {:ok, %{offer_id: ^fourth, status: "withdrawn"}} =
               call(sender, %{"action" => "withdraw", "offer_id" => fourth})

      assert {:error, {:conflict, message}} =
               call(recipient, %{"action" => "accept", "offer_id" => fourth})

      assert message =~ "was withdrawn by its sender"
    end

    test "an acceptance past the recipient's cap is refused: nothing written, the offer open",
         %{sender: sender, recipient: recipient} do
      Cyfr.Test.Settings.put("athanor_storage_bytes", 200)
      source!(sender, "a.txt", :binary.copy("a", 40))
      :ok = Arca.put(recipient.actor, ["data", "full.bin"], :binary.copy("f", 150), cap: :exempt)

      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      # 150 used, and acceptance holds 2 × 40 until the copy lands.
      assert {:error, {:invalid_argument, message}} =
               call(recipient, %{"action" => "accept", "offer_id" => offer_id})

      assert message =~ "at its limit (200 bytes)"
      assert message =~ "twice their size"

      assert [%{status: "offered"}] = offer_rows(offer_id)
      assert receipt_rows(offer_id) == []
      assert {:ok, []} = custody(recipient, offer_id)
      assert {:ok, ["full.bin"]} = Arca.list(recipient.actor, ["data"])
    end

    test "a publication the cap refuses waits as a receipt, then lands once space frees",
         %{sender: sender, recipient: recipient} do
      Cyfr.Test.Settings.put("athanor_storage_bytes", 200)
      source!(sender, "a.txt", :binary.copy("a", 40))
      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      # The acceptance commits; its publication cannot start yet.
      Store.arm(%{probe: :fail})

      assert {:ok, %{folder: folder, receipts: [%{status: "received", attempt_state: "chosen"}]}} =
               call(recipient, %{"action" => "accept", "offer_id" => offer_id})

      assert folder == "data/inbox/#{sender.id}/#{offer_id}/"
      Store.reset()

      # The recipient fills the space the publication needs.
      :ok = Arca.put(recipient.actor, ["data", "full.bin"], :binary.copy("f", 150), cap: :exempt)

      assert {:ok, 0} = Arca.Retention.FileReceipts.prune(sweeper(recipient), 7, false)

      assert {:ok,
              %{
                receipts: [
                  %{
                    offer_id: ^offer_id,
                    filename: "a.txt",
                    size: 40,
                    status: "received",
                    attempt_state: "chosen"
                  }
                ]
              }} = call(recipient, %{"action" => "offers"})

      :ok = Arca.delete(recipient.actor, ["data", "full.bin"])

      assert {:ok, 1} = Arca.Retention.FileReceipts.prune(sweeper(recipient), 7, false)
      assert {:ok, %{receipts: []}} = call(recipient, %{"action" => "offers"})

      assert {:ok, %{content: content}} = Arca.Files.read(recipient.actor, folder <> "a.txt")
      assert content == :binary.copy("a", 40)
    end

    test "an acceptance's receipt names the folder its files landed in, read from the delivery " <>
           "when the folder first chosen was taken meanwhile",
         %{sender: sender, recipient: recipient} do
      source!(sender, "a.txt", "alpha")
      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)
      args = %{"offer_id" => offer_id, "folder" => "data/inbox"}

      # The acceptance commits; its publication waits.
      Store.arm(%{probe: :fail})

      assert {:ok, %{receipts: [%{status: "received"}]} = accepted} =
               call(recipient, Map.put(args, "action", "accept"))

      Store.reset()

      # The folder the publication chose is taken before it lands, so its
      # bytes land in the next one.
      [receipt] = receipt_rows(offer_id)
      :ok = Arca.put(recipient.actor, ["data", "inbox", offer_id, "a.txt"], "mine")

      assert {:ok, %{status: "completed", attempt_path: landed}} =
               Arca.FileOffers.complete(recipient.actor, receipt.id)

      assert landed == "data/inbox/#{offer_id}-2/a.txt"
      assert {:ok, "alpha"} = Arca.get(recipient.actor, String.split(landed, "/"))

      chosen = "data/inbox/#{offer_id}-2/"

      assert {:ok, %{details: %{"folder" => ^chosen}}} =
               Catalog.receipt(recipient.ctx, "file.accept", args, accepted)
    end

    test "an acceptance into an athanor not the caller's own is refused before anything is read",
         %{sender: sender, recipient: recipient} do
      source!(sender, "a.txt", "alpha")
      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      # The recipient's context focused on the sender's own athanor.
      elsewhere = %{recipient.actor | athanor_id: sender.home.id}

      # The owner comes first: an offer that does not exist answers the same.
      for id <- [offer_id, "ofr_none"], folder <- [nil, "data/in"] do
        args = %{"action" => "accept", "offer_id" => id}
        args = if folder, do: Map.put(args, "folder", folder), else: args
        assert {:error, :not_member} = Tool.handle("file", elsewhere, args)
      end

      assert [%{status: "offered"}] = offer_rows(offer_id)
      assert receipt_rows(offer_id) == []
      assert {:ok, []} = custody(%{actor: elsewhere}, offer_id)
      assert {:ok, []} = custody(recipient, offer_id)
    end

    test "a key reaches no offer, inbox, acceptance or decline; a sender's key withdraws", %{
      sender: sender,
      recipient: recipient
    } do
      source!(sender, "a.txt", "alpha")
      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      key = fn who ->
        %{
          who.ctx
          | auth_method: :api_key,
            permissions: MapSet.new([:storage_read, :storage_write])
        }
      end

      # An inbox is read and decided by person across athanors, so it is a
      # session's, as an offer and an acceptance are.
      for {who, args} <- [
            {sender,
             %{"action" => "offer", "paths" => ["data/docs/a.txt"], "to" => recipient.id}},
            {recipient, %{"action" => "offers"}},
            {recipient, %{"action" => "accept", "offer_id" => offer_id}},
            {recipient, %{"action" => "decline", "offer_id" => offer_id}}
          ] do
        assert {:error,
                %Prima.Refusal{
                  stage: :admission,
                  reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
                }} = Sanctum.Gate.call_external("file", key.(who), args),
               "file.#{args["action"]} answered a key"
      end

      assert [%{status: "offered"}] = offer_rows(offer_id)
      assert receipt_rows(offer_id) == []
      assert {:ok, %{outbox: [%{status: "offered"}]}} = call(sender, %{"action" => "offers"})

      # A withdrawal is the sender's own row in the sender's athanor.
      assert {:ok, %{status: "withdrawn"}} =
               Sanctum.Gate.call_external("file", key.(sender), %{
                 "action" => "withdraw",
                 "offer_id" => offer_id
               })
    end

    test "offers lists the caller's own receipts, never another person's",
         %{sender: sender, recipient: recipient} do
      # Another person, in a session of theirs whose context names the
      # recipient's athanor.
      other = person!("m", System.unique_integer([:positive]))
      ctx = %{other.ctx | athanor_id: recipient.home.id}
      other = %{other | ctx: ctx, actor: Sanctum.Context.actor(ctx)}

      source!(sender, "secret-name.txt", "for the recipient alone")

      assert {:ok, %{offer_id: offer_id}} =
               offer(sender, ["data/docs/secret-name.txt"], recipient.id)

      # The acceptance commits and its publication waits: a receipt
      # `received` in the recipient's athanor.
      Store.arm(%{probe: :fail})

      assert {:ok, %{receipts: [%{status: "received"}]}} =
               call(recipient, %{"action" => "accept", "offer_id" => offer_id})

      Store.reset()

      assert {:ok, %{receipts: [%{offer_id: ^offer_id, filename: "secret-name.txt"}]}} =
               call(recipient, %{"action" => "offers"})

      assert {:ok, %{inbox: [], outbox: [], receipts: []}} = call(other, %{"action" => "offers"})
    end

    test "the default folder is the sender's namespace when it is one path segment, " <>
           "and the inbox names it before acceptance",
         %{sender: sender, recipient: recipient} do
      named = person!("n", System.unique_integer([:positive]))
      Arca.Test.Shares.thread!([named.id, recipient.id])
      user!(named.id, "alice-#{System.unique_integer([:positive])}")
      {:ok, %{namespace: namespace}} = Arca.Users.get(Arca.Test.Actor.platform(), named.id)

      odd = person!("o", System.unique_integer([:positive]))
      Arca.Test.Shares.thread!([odd.id, recipient.id])
      user!(odd.id, "has/slash-#{System.unique_integer([:positive])}")

      for {who, slug} <- [{named, namespace}, {odd, odd.id}, {sender, sender.id}] do
        source!(who, "a.txt", "from #{who.id}")

        assert {:ok, %{offer_id: offer_id}} = offer(who, ["data/docs/a.txt"], recipient.id)

        # The inbox names the folder an acceptance without one lands in.
        assert {:ok, %{inbox: inbox}} = call(recipient, %{"action" => "offers"})
        assert [%{folder: named_folder}] = Enum.filter(inbox, &(&1.offer_id == offer_id))
        assert named_folder == "data/inbox/#{slug}"

        assert {:ok, %{folder: folder}} =
                 call(recipient, %{"action" => "accept", "offer_id" => offer_id})

        assert folder == "data/inbox/#{slug}/#{offer_id}/"
        assert folder == named_folder <> "/" <> offer_id <> "/"
      end

      # A folder the recipient names is the destination.
      source!(sender, "b.txt", "beta")
      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/b.txt"], recipient.id)

      assert {:ok, %{folder: folder}} =
               call(recipient, %{
                 "action" => "accept",
                 "offer_id" => offer_id,
                 "folder" => "data/from-sender"
               })

      assert folder == "data/from-sender/#{offer_id}/"
      assert {:ok, "beta"} = Arca.get(recipient.actor, ["data", "from-sender", offer_id, "b.txt"])
    end

    test "offers lists the caller's receipts still landing and those that failed, with their status",
         %{sender: sender, recipient: recipient} do
      source!(sender, "a.txt", "alpha")
      source!(sender, "b.txt", "beta")
      assert {:ok, %{offer_id: waiting}} = offer(sender, ["data/docs/a.txt"], recipient.id)
      assert {:ok, %{offer_id: lost}} = offer(sender, ["data/docs/b.txt"], recipient.id)

      # Both acceptances commit, and neither publication can start.
      Store.arm(%{probe: :fail})

      for offer_id <- [waiting, lost] do
        assert {:ok, %{receipts: [%{status: "received"}]}} =
                 call(recipient, %{"action" => "accept", "offer_id" => offer_id})
      end

      # One was received past `file_receipt_days` and no write was ever
      # sent for it: the sweep fails it.
      set_receipts!(lost, inserted_at: DateTime.add(DateTime.utc_now(), -10 * 86_400, :second))

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Arca.Retention.FileReceipts.prune(sweeper(recipient), 7, false)
      end)

      Store.reset()

      assert {:ok, %{receipts: receipts}} = call(recipient, %{"action" => "offers"})

      assert Enum.sort_by(receipts, & &1.filename) == [
               %{
                 offer_id: waiting,
                 filename: "a.txt",
                 size: 5,
                 status: "received",
                 attempt_state: "chosen",
                 delivery: "landing"
               },
               %{
                 offer_id: lost,
                 filename: "b.txt",
                 size: 4,
                 status: "failed",
                 attempt_state: "chosen",
                 delivery: "failed"
               }
             ]

      # A receipt that has landed is listed no longer; a failed one stays.
      assert {:ok, 1} = Arca.Retention.FileReceipts.prune(sweeper(recipient), 7, false)

      assert {:ok, %{receipts: [%{offer_id: ^lost, status: "failed"}]}} =
               call(recipient, %{"action" => "offers"})
    end

    test "the sender's snapshot outlives the staging sweep", %{
      sender: sender,
      recipient: recipient
    } do
      source!(sender, "a.txt", "kept past the reservation window")
      assert {:ok, %{offer_id: offer_id}} = offer(sender, ["data/docs/a.txt"], recipient.id)

      snapshot = ["payloads", "offers", offer_id, "a.txt"]
      full = Arca.Adapters.Local.build_path(sender.actor, snapshot)
      :ok = File.touch!(full, System.os_time(:second) - 16 * 60)

      sweeper = sweeper(sender)
      assert {:ok, _} = Arca.Retention.FencedStaging.prune(sweeper, 1, false)
      assert {:ok, _} = Arca.Retention.FileOffers.prune(sweeper, 7, false)
      assert {:ok, "kept past the reservation window"} = Arca.get(sender.actor, snapshot)

      assert {:ok, %{receipts: [%{status: "completed"}]}} =
               call(recipient, %{"action" => "accept", "offer_id" => offer_id})
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A person of this CYFR, their row written, working in an athanor of
  # their own, as a session's context.
  defp person!(label, n) do
    id = "usr_f0#{label}#{n}"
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
        namespace: "f0#{label}#{n}",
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
      Arca.Athanors.insert(Arca.Test.Actor.platform(), %{
        name: "F0 #{label} #{n}",
        slug: "f0-#{label}-#{n}",
        owner_user_id: owner,
        created_by: "system"
      })

    athanor
  end

  # The person `id` given `namespace`.
  defp user!(id, namespace) do
    {1, _} =
      Arca.Repo.update_all(Ecto.Query.from(u in Arca.Schemas.User, where: u.id == ^id),
        set: [namespace: namespace]
      )

    :ok
  end

  defp call(who, args), do: Sanctum.Gate.call_external("file", who.ctx, args)

  defp offer(who, paths, to),
    do: call(who, %{"action" => "offer", "paths" => paths, "to" => to})

  defp source!(who, name, content), do: :ok = Arca.put(who.actor, ["data", "docs", name], content)

  # The retention sweep's actor for the athanor: the server's own, narrowed.
  defp sweeper(who), do: %{Arca.Test.Actor.platform() | athanor_id: who.home.id, scope: :athanor}

  # Run `fun` in a process of its own, killed at the double's `point`.
  defp killed_at!(point, fun) do
    Store.arm(%{point => :kill})
    {pid, ref} = spawn_monitor(fun)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
    Store.reset()
    assert reason == :killed, "the acceptance ended #{inspect(reason)} before #{point}"
  end

  defp custody(who, offer_id),
    do: Arca.Storage.list_prefix(who.actor, ["payloads", "receipts", offer_id])

  defp offer_rows(offer_id),
    do: Arca.Repo.all(from(o in FileOffer, where: o.offer_id == ^offer_id))

  defp receipt_rows(offer_id),
    do: Arca.Repo.all(from(r in FileReceipt, where: r.offer_id == ^offer_id))

  defp set_offers!(offer_id, set) do
    {_, _} = Arca.Repo.update_all(from(o in FileOffer, where: o.offer_id == ^offer_id), set: set)
    :ok
  end

  defp set_receipts!(offer_id, set) do
    {_, _} =
      Arca.Repo.update_all(from(r in FileReceipt, where: r.offer_id == ^offer_id), set: set)

    :ok
  end
end

defmodule Arca.Providers.FilesRaceTest do
  @moduledoc """
  `file.accept` racing `file.withdraw` on one offer of several files, each
  on a real connection of its own outside the sandbox: whichever reaches
  the offer's rows first decides it, and the other is refused naming how
  the offer ended. A third connection holds the write lock until both
  sides are waiting for it.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Providers.Files, as: Tool
  alias Arca.Schemas.{Athanor, FileOffer, FileReceipt, Thread}
  alias Ecto.Adapters.SQL.Sandbox

  # Listed out of filename order, so the rows' order in the table is not
  # the order an index on the filename returns them in.
  @files ~w(c.txt a.txt b.txt)

  setup do
    no_claimant!()

    base = Path.join(System.tmp_dir!(), "file_race_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    n = System.unique_integer([:positive])

    {sender, recipient, shared} =
      unboxed(fn ->
        sender = person!("s", n)
        recipient = person!("r", n)
        {sender, recipient, Arca.Test.Shares.thread!([sender.id, recipient.id])}
      end)

    on_exit(fn ->
      unboxed(fn ->
        ids = [sender.actor.athanor_id, recipient.actor.athanor_id]

        for id <- ids do
          {:ok, _} = Arca.Test.TenantTables.delete_all_for(Arca.Test.Actor.in_athanor(id))
        end

        Arca.Repo.delete_all(from(a in Athanor, where: a.id in ^ids))
        Arca.Repo.delete_all(from(t in Thread, where: t.id == ^shared.id))

        people = [sender.id, recipient.id]
        Arca.Repo.delete_all(from(u in Arca.Schemas.User, where: u.id in ^people))
      end)

      File.rm_rf!(base)
    end)

    {:ok, sender: sender, recipient: recipient}
  end

  # An acceptance is fenced by this member's slot. No claimant runs in a
  # test, so none is held and none is asked for; the switch is restored
  # after the case.
  defp no_claimant! do
    claim = Application.get_env(:arca, :control_plane_claim_enabled)
    Application.put_env(:arca, :control_plane_claim_enabled, false)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)
  end

  test "an acceptance and a withdrawal racing on real connections: one wins, the other is refused",
       %{sender: sender, recipient: recipient} do
    for first <- [:withdraw, :accept] do
      offer_id = offered!(sender, recipient)
      {winner, results} = race!(first, sender, recipient, offer_id)

      statuses = unboxed(fn -> offer_statuses(offer_id) end)
      receipts = unboxed(fn -> receipt_count(offer_id) end)
      custody = unboxed(fn -> custody(recipient, offer_id) end)
      inbox = ["data", "inbox", sender.id, offer_id]

      case winner do
        :accept ->
          assert {:ok, %{offer_id: ^offer_id, receipts: [_, _, _]}} = results.accept

          assert results.withdraw ==
                   {:error,
                    {:conflict, "Offer #{offer_id} was accepted — the copy is the recipient's"}}

          assert statuses == ["accepted"]
          assert receipts == length(@files)

          for name <- @files do
            assert {:ok, "#{name} bytes"} ==
                     unboxed(fn -> Arca.get(recipient.actor, inbox ++ [name]) end)
          end

        :withdraw ->
          assert results.withdraw == {:ok, %{offer_id: offer_id, status: "withdrawn"}}

          assert results.accept ==
                   {:error, {:conflict, "Offer #{offer_id} was withdrawn by its sender"}}

          assert statuses == ["withdrawn"]
          assert receipts == 0
          assert custody == []
          refute unboxed(fn -> Arca.exists?(recipient.actor, inbox) end)
      end
    end
  end

  # The write lock held on a third connection; each side started and seen
  # waiting for it, `first` first; then the lock let go.
  defp race!(first, sender, recipient, offer_id) do
    test = self()
    holder = Task.async(fn -> unboxed(fn -> hold(test) end) end)
    assert_receive {:holding, holding}, 10_000

    sides = if first == :withdraw, do: [:withdraw, :accept], else: [:accept, :withdraw]

    tasks =
      for side <- sides do
        task = Task.async(fn -> unboxed(fn -> decide(side, sender, recipient, offer_id) end) end)

        await_waiting!(side, task, recipient, offer_id)
        {side, task}
      end

    send(holding, :go)
    assert {:ok, :held} = Task.await(holder, 20_000)

    results = Map.new(tasks, fn {side, task} -> {side, Task.await(task, 20_000)} end)

    winner =
      case results do
        %{accept: {:ok, _}, withdraw: {:error, _}} -> :accept
        %{accept: {:error, _}, withdraw: {:ok, _}} -> :withdraw
        other -> flunk("not one winner: #{inspect(other)}")
      end

    {winner, results}
  end

  defp decide(:accept, _sender, recipient, offer_id),
    do: Tool.handle("file", recipient.actor, %{"action" => "accept", "offer_id" => offer_id})

  defp decide(:withdraw, sender, _recipient, offer_id),
    do: Tool.handle("file", sender.actor, %{"action" => "withdraw", "offer_id" => offer_id})

  # The write lock, which a transaction takes as it starts.
  defp hold(test) do
    Arca.Repo.transaction(fn ->
      send(test, {:holding, self()})

      receive do
        :go -> :held
      end
    end)
  end

  # A side is waiting for the write lock: the acceptance has written its
  # custody copies, the last step before its transaction. The side has
  # decided nothing while the lock is held.
  defp await_waiting!(side, task, recipient, offer_id) do
    if side == :accept, do: await_custody!(recipient, offer_id)

    refute Task.yield(task, 300), "#{side} decided while the write lock was held"
  end

  defp await_custody!(recipient, offer_id, tries \\ 250) do
    keys = unboxed(fn -> custody(recipient, offer_id) end)

    cond do
      length(keys) == length(@files) ->
        :ok

      tries == 0 ->
        flunk("the acceptance wrote #{length(keys)} custody copies of #{length(@files)}")

      true ->
        # sleep-ok: poll interval of await_custody!'s bounded wait (250 tries) for every custody
        # copy
        Process.sleep(20)
        await_custody!(recipient, offer_id, tries - 1)
    end
  end

  defp offered!(sender, recipient) do
    unboxed(fn ->
      for name <- @files,
          do: :ok = Arca.put(sender.actor, ["data", "docs", name], "#{name} bytes")

      {:ok, %{offer_id: offer_id}} =
        Tool.handle("file", sender.actor, %{
          "action" => "offer",
          "paths" => Enum.map(@files, &"data/docs/#{&1}"),
          "to" => recipient.id
        })

      offer_id
    end)
  end

  defp offer_statuses(offer_id) do
    from(o in FileOffer, where: o.offer_id == ^offer_id, select: o.status)
    |> Arca.Repo.all()
    |> Enum.uniq()
  end

  defp receipt_count(offer_id),
    do: Arca.Repo.aggregate(from(r in FileReceipt, where: r.offer_id == ^offer_id), :count)

  # Every custody copy of the offer in the recipient's tree.
  defp custody(recipient, offer_id) do
    {:ok, keys} = Arca.Storage.list_prefix(recipient.actor, ["payloads", "receipts", offer_id])
    keys
  end

  defp person!(label, n) do
    id = "usr_fr#{label}#{n}"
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

    %{
      id: id,
      actor: %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        athanor_id: home.id,
        user_id: id,
        scope: :athanor,
        authenticated: true
      }
    }
  end

  defp athanor!(label, n, owner) do
    {:ok, athanor} =
      Arca.Athanors.insert(Arca.Test.Actor.platform(), %{
        name: "Race #{label} #{n}",
        slug: "file-race-#{label}-#{n}",
        owner_user_id: owner,
        created_by: "system"
      })

    athanor
  end

  # Bound to the suite's CYFR, so it also serves an on_exit callback,
  # which runs in a process of its own.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end
end
