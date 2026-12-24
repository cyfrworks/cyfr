# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store whose write of a shared thread's file named late.txt fails, as
# a store that cannot be reached answers, while the writing process (the
# test's own, which calls the handler directly) holds the outage; every
# other write goes through.
defmodule Aqua.Providers.ThreadTest.SharedWriteOutage do
  @moduledoc false
  use Arca.Storage.TestDouble

  def put(actor, path, content) do
    if List.last(path) == "0-late.txt" and Process.get(__MODULE__, false),
      do: {:error, :timeout},
      else: Arca.Adapters.Local.put(actor, path, content)
  end
end

defmodule Aqua.Providers.ThreadTest do
  # Chat on the wire. The gates are the interesting part: what a client may
  # do, and — more to the point — what a running agent and a standing
  # credential may not.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.Instances

  require Ecto.Query

  alias Arca.ThreadStorage, as: Threads
  alias Aqua.Providers.Thread, as: Tool
  alias Sanctum.Visibility

  setup do
    Cyfr.Test.Sandbox.setup!()

    ctx = Sanctum.TestContext.local(:prism)
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    {:ok, ctx: ctx, thread: thread}
  end

  # The handler, called directly, past the gate that holds a send and a
  # paste to their required client id: one here that names none is given
  # its own, as every caller through the gate gives one (the refusal of
  # one with none is held through the gate, in "one send, one identity"
  # and "a paste carries the caller's own client id").
  defp call(ctx, %{"action" => action} = args) when action in ["send", "aloud"],
    do:
      Tool.handle(
        "thread",
        ctx,
        Map.put_new(args, "client_id", "#{action}-#{System.unique_integer([:positive])}")
      )

  defp call(ctx, args), do: Tool.handle("thread", ctx, args)

  # A call through the gate, which casts the arguments against the
  # declaration before any handler runs: a refusal there is the gate's.
  defp admission(ctx, tool, args) do
    case Sanctum.Gate.call_external(tool, ctx, args) do
      {:error, %Prima.Refusal{stage: :admission, reason: reason}} -> {:refused, reason}
      other -> other
    end
  end

  defp attach(ctx, thread, message_id, bytes) do
    call(ctx, %{
      "action" => "attach",
      "thread" => thread.id,
      "message_id" => message_id,
      "files" => [
        %{"filename" => "note.txt", "media_type" => "text/plain", "data" => Base.encode64(bytes)}
      ]
    })
  end

  defp discard(ctx, thread, message_id),
    do: call(ctx, %{"action" => "discard", "thread" => thread.id, "message_id" => message_id})

  describe "turns" do
    test "no one suspends or recovers a turn: the tool is unknown, alike to every caller, and offered to no one",
         %{ctx: ctx, thread: thread} do
      admin = %{ctx | platform_admin: true}
      key = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}
      guest = guest(ctx)
      lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)

      unknown = %Prima.Refusal{
        stage: :admission,
        class: :not_found,
        reason: {:unknown_tool, "turn"},
        message: "Unknown tool: turn"
      }

      for action <- ["suspend", "recover"] do
        args = %{"action" => action, "thread" => thread.id, "turn" => "trn_named"}

        for caller <- [ctx, admin, key] do
          assert Sanctum.Gate.call_external("turn", caller, args) == {:error, unknown}
        end

        assert Sanctum.Gate.call_in_chain("turn", guest, args, chain_authority(),
                 lineage: lineage
               ) == {:error, unknown}
      end

      assert Enum.map(Tool.tools(), & &1.name) == ["thread", "crew", "threads"]
      refute Enum.any?(Sanctum.Catalog.tool_actions(), &String.starts_with?(&1, "turn."))

      for caller <- [ctx, admin, key] do
        shown = Visibility.filter_for_context(Sanctum.Catalog.list_tools(), caller)
        refute Enum.any?(shown, &(&1.name == "turn"))
      end

      in_chain = Sanctum.Catalog.in_chain_view(Sanctum.Catalog.list_tools())
      refute Enum.any?(in_chain, &(&1.name == "turn"))
    end
  end

  # A guest of the person's athanor inside a running chain, holding every
  # permission, so nothing but the tool's absence can refuse its call.
  defp guest(ctx) do
    Sanctum.Context.enter_guest(%Sanctum.Context{
      instance: ctx.instance,
      via: :screen,
      origin: :programmatic,
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      scope: :athanor,
      permissions: MapSet.new([:*]),
      authenticated: true
    })
  end

  # A chain's grant whose one edge names an action the guest may reach,
  # so the authority admits the call up to the tool's lookup.
  defp chain_authority do
    node = "r:local.turns"

    {:ok, blob} =
      Prima.Authority.Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 100, "window" => "1m"},
              "max_concurrent_tasks" => 10
            },
            "edges" => %{"@ingress" => %{"tools" => ["crew.list"]}}
          }
        }
      })

    {:ok, authority} =
      Prima.Authority.root(
        %{
          source_ref: node,
          activation: %{node => "sha256:turns"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  describe "gates" do
    # The surface gate is the `consent: :interactive` declaration on every
    # action, so it is asserted through the REGISTRY — the handler no
    # longer carries a gate of its own, and calling it directly would prove
    # nothing about what a credential can reach.
    test "an API key cannot drive somebody's chat — a star key included", %{
      ctx: ctx,
      thread: thread
    } do
      # `authorize_interactive/1` admits a signed-in session or a paired
      # device and nothing else. The plane gate says nothing about this
      # axis: a `*` key is on the external plane and would sail through it.
      star = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              }} =
               Sanctum.Gate.call_external("thread", star, %{
                 "action" => "events",
                 "thread" => thread.id
               })

      scoped = %{ctx | auth_method: :api_key}

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              }} =
               Sanctum.Gate.call_external("thread", scoped, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "hi"
               })
    end

    test "a surface that would be refused is not shown the tool", %{ctx: ctx} do
      # Discovery reads the same annotation dispatch enforces: an API key
      # is not offered a door it cannot open.
      star = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}

      shown = Visibility.filter_for_context(Sanctum.Catalog.list_tools(), star)
      refute Enum.any?(shown, &(&1.name == "thread"))

      shown_session = Visibility.filter_for_context(Sanctum.Catalog.list_tools(), ctx)
      assert Enum.any?(shown_session, &(&1.name == "thread"))
    end

    test "a running agent cannot reach it, whatever its allowlist says", %{
      ctx: ctx,
      thread: thread
    } do
      # Structural, not policy: `tool_policy` is editable markdown, so a
      # rule that lived there could be granted away. The guest plane is
      # stamped one-way and refused at the registry door.
      guest = Sanctum.Context.enter_guest(ctx)

      assert {:error, %Prima.Refusal{stage: :admission, reason: {:guest_plane_call, "thread"}}} =
               Sanctum.Gate.call_external("thread", guest, %{
                 "action" => "events",
                 "thread" => thread.id
               })
    end

    test "every action but post, search and events is external-plane only and interactive-only; " <>
           "post is a chain's alone, and the two reads are the person's and a chain's" do
      actions = Tool.definition().annotations.actions

      assert map_size(actions) == 18
      assert %{planes: [:external], consent: :interactive, kind: :write} = actions["reply"]

      for {name, spec} <- Map.drop(actions, ["post", "search", "events"]) do
        assert spec.planes == [:external], "#{name} is reachable in-chain"
        assert spec.consent == :interactive, "#{name} is reachable by a standing credential"
      end

      assert %{planes: [:in_chain], kind: :write} = post = actions["post"]
      refute Map.has_key?(post, :consent)

      for read <- ["search", "events"] do
        assert %{planes: [:external, :in_chain], kind: :read, consent: :interactive} =
                 actions[read]
      end
    end

    test "the message schema declares its advisory bound; the runner's byte check governs", %{
      ctx: ctx,
      thread: thread
    } do
      assert get_in(action_schema(Tool.definition(), "send"), [
               "properties",
               "message",
               "maxLength"
             ]) ==
               32_768

      # Graphemes slip a schema that bytes do not: the runner's check is
      # the SSOT and the tool renders it as a typed refusal.
      long = String.duplicate("é", 20_000)

      assert {:error, :message_too_long} =
               call(ctx, %{"action" => "send", "thread" => thread.id, "message" => long})

      assert Prima.Refusal.message(:message_too_long) =~ "32 KiB"
    end
  end

  describe "who a send addresses" do
    test "a send names no agent: its declaration has none, and the gate refuses one", %{
      ctx: ctx,
      thread: thread
    } do
      refute Map.has_key?(action_schema(Tool.definition(), "send")["properties"], "agent")

      assert {:refused, {:invalid_argument, _}} =
               admission(ctx, "thread", %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "plan it",
                 "agent" => "planner"
               })

      assert Threads.messages(Sanctum.Context.actor(ctx), thread.id) == []
    end
  end

  describe "shape" do
    test "events replays messages by seq, not execution events", %{ctx: ctx, thread: thread} do
      {:ok, a} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: ctx.user_id,
          sent_by: "person",
          kind: "text",
          content: "one"
        })

      {:ok, _b} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: "aqua",
          sent_by: "aqua",
          kind: "text",
          content: "two"
        })

      assert {:ok, %{messages: msgs, cursor: cursor}} =
               call(ctx, %{"action" => "events", "thread" => thread.id})

      assert Enum.map(msgs, & &1.content) == ["one", "two"]

      assert Enum.map(msgs, &Map.take(&1, [:sent_by, :reply_to, :outcome, :workspace])) == [
               %{sent_by: "person", reply_to: nil, outcome: nil, workspace: nil},
               %{sent_by: "aqua", reply_to: nil, outcome: nil, workspace: nil}
             ]

      assert cursor == List.last(msgs).seq

      # A reconnect replays from where it left off.
      assert {:ok, %{messages: [%{content: "two"}]}} =
               call(ctx, %{
                 "action" => "events",
                 "thread" => thread.id,
                 "after_seq" => a.seq
               })
    end

    test "an empty thread has no cursor to resume from", %{ctx: ctx, thread: thread} do
      assert {:ok, %{messages: [], cursor: nil}} =
               call(ctx, %{"action" => "events", "thread" => thread.id})
    end

    test "refusals are the typed vocabulary, not sentences", %{ctx: ctx, thread: thread} do
      # A send that names no line: the declaration lets a press go without
      # one, and the handler refuses every other send that says nothing.
      assert {:error, {:invalid_argument, _}} =
               admission(ctx, "thread", %{
                 "action" => "send",
                 "thread" => thread.id,
                 "client_id" => "says-nothing"
               })

      assert {:refused, {:unknown_action, "thread.dance"}} =
               admission(ctx, "thread", %{"action" => "dance", "thread" => thread.id})

      assert {:refused, {:invalid_argument, _}} =
               admission(ctx, "thread", %{"action" => "events"})
    end

    test "another athanor's thread is not found", %{ctx: ctx, thread: thread} do
      elsewhere = %{ctx | athanor_id: "ath_elsewhere"}

      # Typed at the boundary: the runner's bare atom would render as a
      # generic "the tool call failed" on every surface.
      assert {:error, {:not_found, "thread", _}} =
               call(elsewhere, %{"action" => "events", "thread" => thread.id})
    end

    test "a headless client finds today's thread and lists threads — the id needs no console",
         %{ctx: ctx} do
      before = Aqua.Day.today(ctx)

      assert {:ok, %{id: id, kind: "daily", day: day, title: title, parent_id: nil}} =
               call(ctx, %{"action" => "today"})

      assert day in [before, Aqua.Day.today(ctx)]
      assert title == Calendar.strftime(day, "%a %-d %b %Y")

      # Asked again on the same day, the same thread.
      assert {:ok, %{id: again, day: again_day}} = call(ctx, %{"action" => "today"})
      if again_day == day, do: assert(again == id)

      assert {:ok, %{threads: rows}} = call(ctx, %{"action" => "list"})
      assert Enum.count(rows, &(&1.id == id)) == 1
    end

    test "no thread is created on demand: create is no action of the tool", %{ctx: ctx} do
      before = Threads.list(Sanctum.Context.actor(ctx))

      assert {:refused, {:unknown_action, "thread.create"}} =
               admission(ctx, "thread", %{"action" => "create", "title" => "Plans"})

      assert Threads.list(Sanctum.Context.actor(ctx)) == before
    end
  end

  describe "aloud on the wire" do
    setup %{ctx: ctx} do
      test_path = Path.join(System.tmp_dir!(), "thread_tool_aloud_#{:rand.uniform(1_000_000)}")
      original = Application.get_env(:arca, :test_storage)
      Application.put_env(:arca, :test_storage, {:local, test_path})

      on_exit(fn ->
        File.rm_rf!(test_path)

        if original,
          do: Application.put_env(:arca, :test_storage, original),
          else: Application.delete_env(:arca, :test_storage)
      end)

      # A person of their own (`Sanctum.TestContext.person!/1`), working in
      # their own athanor, since aloud checks the source is theirs too, and
      # in a shared thread with someone else.
      {ctx, user} = Sanctum.TestContext.person!(ctx)
      ctx = %{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id}

      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
      {:ok, shared} = Sanctum.SharedThreads.create(Instances.a(), ctx.user_id, "Trip")
      {:ok, ctx: ctx, thread: thread, shared: shared}
    end

    test "the ids are checked in shape and in number before anything is read", %{
      ctx: ctx,
      thread: thread,
      shared: shared
    } do
      base = %{"action" => "aloud", "thread" => thread.id, "target_thread" => shared.id}

      # The gate casts each element: a non-string one is refused before
      # anything is read.
      assert {:refused, {:invalid_argument, _}} =
               admission(ctx, "thread", Map.put(base, "message_ids", [1]))

      too_many = Enum.map(1..51, &"msg_#{&1}")
      assert {:error, {:invalid_argument, _}} = call(ctx, Map.put(base, "message_ids", too_many))
    end

    test "the target is a shared thread, named alone", %{ctx: ctx, thread: thread} do
      # The declaration takes the shared thread and nothing else: no
      # target athanor, and no call without the thread.
      assert {:refused, {:invalid_argument, _}} =
               admission(ctx, "thread", %{
                 "action" => "aloud",
                 "thread" => thread.id,
                 "message_ids" => ["msg_x"]
               })
    end

    test "your own line reaches the shared thread; someone else's is refused", %{
      ctx: ctx,
      thread: thread,
      shared: shared
    } do
      {:ok, mine} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: ctx.user_id,
          sent_by: "person",
          kind: "text",
          content: "hi"
        })

      {:ok, other} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: "local|idp|someone-else",
          sent_by: "person",
          kind: "text",
          content: "not yours"
        })

      shared_id = shared.id

      assert {:ok, %{said_aloud: 1, target_thread: ^shared_id}} =
               call(ctx, %{
                 "action" => "aloud",
                 "thread" => thread.id,
                 "message_ids" => [mine.id],
                 "target_thread" => shared.id
               })

      assert {:ok, [%{content: "hi", author: author}]} =
               Sanctum.SharedThreads.messages(Instances.a(), ctx.user_id, shared.id)

      assert author == ctx.user_id

      assert {:error, {:invalid_argument, msg}} =
               call(ctx, %{
                 "action" => "aloud",
                 "thread" => thread.id,
                 "message_ids" => [other.id],
                 "target_thread" => shared.id
               })

      assert msg =~ "your own lines"
    end

    test "a paste's private words reach the person's card alone: the owner describes the " <>
           "lines to them, and the answer, a refusal and the receipt carry none of the words",
         %{ctx: ctx, thread: thread, shared: shared} do
      secret = "the surprise party is at Pell's on Friday"

      {:ok, mine} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: ctx.user_id,
          sent_by: "person",
          kind: "text",
          content: secret
        })

      args = %{"thread" => thread.id, "message_ids" => [mine.id], "target_thread" => shared.id}
      name = Sanctum.Tenancy.Users.public_name(Instances.a(), ctx.user_id)

      # The person's card: the line, by its author, and the chat.
      assert {:ok, %{details: %{"lines" => [line], "chat" => chat}, takes: %{}}} =
               Sanctum.Catalog.describe(ctx, "thread.aloud", args)

      assert chat =~ "Trip"

      assert line == {:said, name, secret}

      # A selection with an id that is no line of the thread is refused
      # before anything is said, in words that hold none of the lines.
      mixed = Map.put(args, "message_ids", [mine.id, "msg_gone"])
      assert {:error, described} = Sanctum.Catalog.describe(ctx, "thread.aloud", mixed)
      assert {:error, refused} = call(ctx, Map.put(mixed, "action", "aloud"))

      for refusal <- [described, refused],
          do: refute(inspect(refusal) =~ "surprise")

      assert {:ok, []} = Sanctum.SharedThreads.messages(Instances.a(), ctx.user_id, shared.id)

      # What a tincture learns of the paste: the answer and the receipt.
      paste = Map.merge(args, %{"action" => "aloud", "client_id" => "pst_private"})
      assert {:ok, answer} = call(ctx, paste)
      assert {:ok, receipt} = Sanctum.Catalog.receipt(ctx, "thread.aloud", args, answer)
      assert receipt.details == %{"pasted" => "1 line"}

      # The same paste again lands nothing: the answer and the receipt say
      # the line was already there, and still none of its words.
      assert {:ok, again} = call(ctx, paste)
      assert %{said_aloud: 0, already_there: 1} = again
      assert {:ok, receipt_again} = Sanctum.Catalog.receipt(ctx, "thread.aloud", args, again)
      assert receipt_again.details == %{"pasted" => "0 lines", "already there" => "1 line"}

      for said <- [answer, receipt, again, receipt_again],
          do: refute(inspect(said) =~ "surprise")
    end

    test "everything a paste can refuse is refused before its first line: a line over the " <>
           "bound and a missing file each post nothing, and say nothing was said",
         %{ctx: ctx, thread: thread, shared: shared} do
      first = mine!(ctx, thread, "first", %{})
      long = mine!(ctx, thread, String.duplicate("x", 32_769), %{})

      gone =
        mine!(ctx, thread, "second", %{
          "attachments" => [
            %{
              "filename" => "gone.txt",
              "media_type" => "text/plain",
              "size" => 4,
              "stored_name" => "0-gone.txt"
            }
          ]
        })

      for second <- [long, gone], _again <- 1..2 do
        assert {:error, {:invalid_argument, refused}} =
                 call(ctx, pasting(thread, shared, [first, second], "pst_#{second}"))

        assert refused =~ "nothing was said aloud"
        refute refused =~ "posted:"
      end

      assert {:ok, []} = Sanctum.SharedThreads.messages(Instances.a(), ctx.user_id, shared.id)
    end

    test "one paste, one identity: a line refused partway answers what landed and only that, " <>
           "and the same paste sent again replays it and posts the rest once",
         %{ctx: ctx, thread: thread, shared: shared} do
      first = mine!(ctx, thread, "first", %{})
      message_id = Prima.UUID7.generate_id("msg")
      file = %{"filename" => "late.txt", "media_type" => "text/plain", "bytes" => "late"}
      {:ok, refs} = Aqua.Attachments.store(ctx, thread.id, message_id, [file])
      second = mine!(ctx, thread, "second", %{"attachments" => refs}, message_id)
      paste = pasting(thread, shared, [first, second], "pst_once")

      Process.put(__MODULE__.SharedWriteOutage, true)

      partly =
        Prima.Test.Env.with_app_env(
          :arca,
          :test_storage_adapter,
          __MODULE__.SharedWriteOutage,
          fn ->
            call(ctx, paste)
          end
        )

      Process.delete(__MODULE__.SharedWriteOutage)

      assert {:error, {:conflict, said}} = partly
      assert said =~ "posted: 1"
      refute said =~ "nothing was said"
      assert said(ctx, shared) == ["first"]

      assert {:ok, %{said_aloud: 1, already_there: 1}} = call(ctx, paste)
      assert {:ok, %{said_aloud: 0, already_there: 2}} = call(ctx, paste)
      assert said(ctx, shared) == ["first", "second"]

      # A new paste of the same lines is a paste of its own.
      assert {:ok, %{said_aloud: 2}} =
               call(ctx, pasting(thread, shared, [first, second], "pst_twice"))

      assert said(ctx, shared) == ["first", "second", "first", "second"]
    end

    test "a paste sent again answers its lines as already there and none as landed, and the " <>
           "chat holds one copy",
         %{ctx: ctx, thread: thread, shared: shared} do
      first = mine!(ctx, thread, "first", %{})
      paste = pasting(thread, shared, [first], "pst_again")

      assert {:ok, %{said_aloud: 1, already_there: 0}} = call(ctx, paste)
      assert {:ok, %{said_aloud: 0, already_there: 1}} = call(ctx, paste)
      assert said(ctx, shared) == ["first"]
    end

    test "a paste of two lines of which one was pasted before answers one landed and one " <>
           "already there",
         %{ctx: ctx, thread: thread, shared: shared} do
      first = mine!(ctx, thread, "first", %{})
      second = mine!(ctx, thread, "second", %{})

      assert {:ok, %{said_aloud: 1, already_there: 0}} =
               call(ctx, pasting(thread, shared, [first], "pst_mix"))

      assert {:ok, %{said_aloud: 1, already_there: 1}} =
               call(ctx, pasting(thread, shared, [first, second], "pst_mix"))

      assert said(ctx, shared) == ["first", "second"]
    end

    test "a paste carries the caller's own client id: none or an empty one is refused at the gate",
         %{ctx: ctx, thread: thread, shared: shared} do
      first = mine!(ctx, thread, "first", %{})
      paste = pasting(thread, shared, [first], "pst_gate")

      for args <- [Map.delete(paste, "client_id"), Map.put(paste, "client_id", "")] do
        assert {:refused, {:invalid_argument, refused}} = admission(ctx, "thread", args)
        assert refused =~ "client_id"
      end

      assert {:ok, []} = Sanctum.SharedThreads.messages(Instances.a(), ctx.user_id, shared.id)
    end

    test "a shared thread the caller does not sit in is a missing one", %{
      ctx: ctx,
      thread: thread
    } do
      someone = Cyfr.Test.ShareFixtures.person!("Someone").user.id
      {:ok, theirs} = Sanctum.SharedThreads.create(Instances.a(), someone, "Theirs")

      {:ok, mine} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: ctx.user_id,
          sent_by: "person",
          kind: "text",
          content: "hi"
        })

      theirs_id = theirs.id

      assert {:error, {:not_found, "Thread", ^theirs_id}} =
               call(ctx, %{
                 "action" => "aloud",
                 "thread" => thread.id,
                 "message_ids" => [mine.id],
                 "target_thread" => theirs.id
               })

      assert {:ok, []} = Sanctum.SharedThreads.messages(Instances.a(), someone, theirs.id)
    end

    test "a source in an athanor not the caller's own is refused in plain words", %{
      ctx: ctx,
      thread: thread,
      shared: shared
    } do
      other = Cyfr.Test.ShareFixtures.person!("Other").athanor

      assert {:error, {:invalid_argument, msg}} =
               call(%{ctx | athanor_id: other.id}, %{
                 "action" => "aloud",
                 "thread" => thread.id,
                 "message_ids" => ["msg_x"],
                 "target_thread" => shared.id
               })

      assert msg == "aloud reads only threads of your own athanor"
      refute msg =~ "member"
      assert {:ok, []} = Sanctum.SharedThreads.messages(Instances.a(), ctx.user_id, shared.id)
    end

    # Two people seated in one chat each paste under the same paste id: the
    # identity is each author's own, so both lines land, once each.
    test "two seated people pasting under equal paste ids each post their line once" do
      alice = Cyfr.Test.ShareFixtures.person!("Alice").ctx
      bob = Cyfr.Test.ShareFixtures.person!("Bob").ctx
      {:ok, chat} = Sanctum.SharedThreads.create(alice.instance, alice.user_id, "Study")

      {:ok, :added} =
        Sanctum.SharedThreads.add(alice.instance, alice.user_id, chat.id, user_id: bob.user_id)

      for {who, text} <- [{alice, "Alice line"}, {bob, "Bob line"}] do
        args = own_paste(who, chat, text, "one")

        assert {:ok, %{said_aloud: 1, already_there: 0}} =
                 Sanctum.Gate.call_external("thread", who, args)

        assert {:ok, %{said_aloud: 0, already_there: 1}} =
                 Sanctum.Gate.call_external("thread", who, args)
      end

      {:ok, rows} = Sanctum.SharedThreads.messages(alice.instance, alice.user_id, chat.id)
      assert Enum.map(rows, & &1.content) == ["Alice line", "Bob line"]
    end

    # A paste id used once is that paste's: another approved selection under
    # it is refused as the id's other use, and nothing is said to have landed.
    test "a paste id used for one paste refuses another selection, claiming nothing" do
      alice = Cyfr.Test.ShareFixtures.person!("Alice").ctx
      {:ok, chat} = Sanctum.SharedThreads.create(alice.instance, alice.user_id, "Study")
      first = own_paste(alice, chat, "first", "one")
      second = own_paste(alice, chat, "second", "one")

      assert {:ok, %{said_aloud: 1}} = Sanctum.Gate.call_external("thread", alice, first)
      assert {:error, refused} = Sanctum.Gate.call_external("thread", alice, second)
      assert Sanctum.Refusals.render(refused) =~ "used for another paste"

      {:ok, rows} = Sanctum.SharedThreads.messages(alice.instance, alice.user_id, chat.id)
      assert Enum.map(rows, & &1.content) == ["first"]
    end

    # What describe shows for approval is what the act would post: a line
    # the act refuses is refused before the question, not after it.
    test "a line too long to post is refused before the approval question" do
      alice = Cyfr.Test.ShareFixtures.person!("Alice").ctx
      {:ok, chat} = Sanctum.SharedThreads.create(alice.instance, alice.user_id, "Study")
      args = own_paste(alice, chat, String.duplicate("x", 32_769), "one")

      assert {:error, _refused} =
               Compendium.desktop_request(alice, "thread.aloud", Map.delete(args, "action"))
    end
  end

  describe "the send envelope and the thread's own verbs" do
    setup %{ctx: ctx} do
      # Every send starts a turn, which the sender's own filled athanor
      # admits: the sender is a person of their own, working there. Each
      # send here is Aqua's turn, and the turns it starts stop with the
      # test.
      {ctx, user} = Sanctum.TestContext.person!(ctx)
      ctx = %{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id}
      Sanctum.TestContext.ready!(ctx.athanor_id)
      Cyfr.Test.Sandbox.stop_work_on_exit()
      # Today's daily thread, which a send naming it joins as named.
      {:ok, thread} = Aqua.Day.current(ctx)
      {:ok, ctx: ctx, thread: thread}
    end

    # This athanor's Aqua, seeded as the send is admitted, runs on no crew
    # member yet: the send is Aqua's turn all the same, and the turn says
    # why it cannot answer.
    test "a send in an athanor with no assistant opens Aqua's turn, which says why", %{
      ctx: ctx,
      thread: thread
    } do
      assert {:ok, %{admitted: :turn, turn_id: turn_id}} =
               call(ctx, %{"action" => "send", "message" => "anyone there?"})

      Prima.Test.Wait.wait_until(
        fn -> match?({:ok, %{status: "failed"}}, Aqua.Tape.turn(ctx, turn_id)) end,
        30_000,
        "the turn to fail"
      )

      {:ok, %{error: said}} = Aqua.Tape.turn(ctx, turn_id)

      assert [^said] =
               for(
                 %{kind: "system", turn_id: ^turn_id, content: line} <-
                   Threads.messages(Sanctum.Context.actor(ctx), thread.id),
                 do: line
               )

      # Here neither the tree nor Aqua's grant was made: the start meets
      # the grant first.
      assert said ==
               "Aqua isn't set up yet. On your Aqua page, connect a program or a key, then choose " <>
                 "the default crew member."
    end

    test "a send naming no thread joins today's daily thread and answers its id", %{
      ctx: ctx,
      thread: thread
    } do
      assert {:ok, %{accepted: true, message_id: id, thread: landed}} =
               call(ctx, %{"action" => "send", "message" => "good morning"})

      assert landed == thread.id
      assert {:ok, %{thread_id: ^landed}} = Threads.get_message(Sanctum.Context.actor(ctx), id)
      assert [%{id: ^landed}] = Threads.list(Sanctum.Context.actor(ctx), kind: "daily")
    end

    test "a send naming a past daily thread joins today's, and the past day keeps what it held",
         %{ctx: ctx, thread: thread} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, past} = Arca.Test.Days.thread(actor)

      {:ok, kept} =
        Threads.append(actor, past.id, %{author: ctx.user_id, sent_by: "person", content: "then"})

      assert {:ok, %{accepted: true, message_id: id, thread: landed}} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => past.id,
                 "message" => "now"
               })

      assert landed == thread.id
      assert {:ok, %{thread_id: ^landed}} = Threads.get_message(actor, id)
      assert Enum.map(Threads.messages(actor, past.id), & &1.id) == [kept.id]
      assert {:ok, %{day: day}} = Threads.get(actor, past.id)
      assert day == past.day
    end

    test "a send whose files were attached before the day turned is refused and leaves nothing",
         %{ctx: ctx, thread: thread} do
      # The person's own session, which remembers what it stored.
      mine = %{ctx | session_token_hash: :crypto.hash(:sha256, "mine")}
      actor = Sanctum.Context.actor(ctx)
      {:ok, past} = Arca.Test.Days.thread(actor)
      message_id = Prima.UUID7.generate_id("msg")
      {:ok, %{attachments: [ref]}} = attach(mine, past, message_id, "past bytes")
      {:ok, blob} = Aqua.attachment_blob_path(past.id, message_id, ref)
      assert {:ok, "past bytes"} = Arca.get(actor, blob)
      threads = Threads.list(actor)
      turns = Arca.TurnStorage.open_turns(actor, thread.id)

      assert {:error,
              {:conflict,
               "The day has turned since these files were attached. Attach them again and send."}} =
               call(mine, %{
                 "action" => "send",
                 "thread" => past.id,
                 "message" => "with a file",
                 "id" => message_id,
                 "attachments" => [ref]
               })

      # No row, no new day's thread, no turn, and none of the bytes the
      # send's own session stored under the message.
      assert {:error, :not_found} = Threads.get_message(actor, message_id)
      assert Threads.list(actor) == threads
      assert Threads.messages(actor, past.id) == []
      assert Threads.messages(actor, thread.id) == []
      assert Arca.TurnStorage.open_turns(actor, thread.id) == turns

      refute Arca.exists?(actor, blob)
    end

    test "a send with files that names no thread is refused and leaves nothing", %{
      ctx: ctx,
      thread: thread
    } do
      actor = Sanctum.Context.actor(ctx)
      message_id = Prima.UUID7.generate_id("msg")
      {:ok, %{attachments: [ref]}} = attach(ctx, thread, message_id, "today's bytes")
      threads = Threads.list(actor)

      assert {:error,
              {:invalid_argument, "A send with files names the thread they were attached to."}} =
               call(ctx, %{
                 "action" => "send",
                 "message" => "with a file",
                 "id" => message_id,
                 "attachments" => [ref]
               })

      assert {:error, :not_found} = Threads.get_message(actor, message_id)
      assert Threads.list(actor) == threads
      assert Threads.messages(actor, thread.id) == []
    end

    test "a send whose files were attached to today's thread joins it with them", %{
      ctx: ctx,
      thread: thread
    } do
      actor = Sanctum.Context.actor(ctx)
      message_id = Prima.UUID7.generate_id("msg")
      {:ok, %{attachments: [ref]}} = attach(ctx, thread, message_id, "today's bytes")

      assert {:ok, %{accepted: true, thread: landed}} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "with a file",
                 "id" => message_id,
                 "attachments" => [ref]
               })

      assert landed == thread.id
      {:ok, row} = Threads.get_message(actor, message_id)

      assert [%{"data" => data}] =
               Aqua.Attachments.load(ctx, landed, Aqua.Attachments.attachments_of([row]))

      assert Base.decode64!(data) == "today's bytes"
    end

    test "a send naming a crew member's thread is refused there, never taken by today's", %{
      ctx: ctx,
      thread: thread
    } do
      actor = Sanctum.Context.actor(ctx)
      {:ok, crew} = Threads.crew_thread(actor, thread.id, "planner")

      # A crew member's thread admits no line of the person's; today's
      # thread would take one that missed it.
      assert {:error, :not_addressable} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => crew.id,
                 "message" => "hello"
               })

      assert Threads.messages(actor, thread.id) == []
      assert [%{id: only}] = Threads.list(actor, kind: "daily")
      assert only == thread.id
    end

    test "a send naming another athanor's thread is not found, and makes no thread", %{
      ctx: ctx,
      thread: thread
    } do
      n = System.unique_integer([:positive])
      {other, user} = Sanctum.TestContext.person!(%{ctx | user_id: "local|idp|stranger-#{n}"})
      other = %{other | athanor_id: Sanctum.Test.People.athanor!(user).id}

      assert {:error, {:not_found, "thread", id}} =
               call(other, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "hello"
               })

      assert id == thread.id
      assert Threads.list(Sanctum.Context.actor(other)) == []
      assert Threads.messages(Sanctum.Context.actor(ctx), thread.id) == []
    end

    test "get answers the thread with its live state", %{ctx: ctx, thread: thread} do
      assert {:ok, %{id: id, running: false, queued: 0}} =
               call(ctx, %{"action" => "get", "thread" => thread.id})

      assert id == thread.id

      assert {:error, {:not_found, "thread", "thread_nothing"}} =
               call(ctx, %{"action" => "get", "thread" => "thread_nothing"})
    end

    test "files attach under a pre-minted id, and the send names them", %{
      ctx: ctx,
      thread: thread
    } do
      message_id = Prima.UUID7.generate_id("msg")

      assert {:ok, %{message_id: ^message_id, attachments: [ref]}} =
               call(ctx, %{
                 "action" => "attach",
                 "thread" => thread.id,
                 "message_id" => message_id,
                 "files" => [
                   %{
                     "filename" => "note.txt",
                     "media_type" => "text/plain",
                     "data" => Base.encode64("hi")
                   }
                 ]
               })

      assert {:error, {:invalid_argument, _}} =
               call(ctx, %{
                 "action" => "attach",
                 "thread" => thread.id,
                 "message_id" => message_id,
                 "files" => [%{"filename" => "x", "media_type" => "text/plain", "data" => "%%%"}]
               })

      assert {:ok, %{accepted: true, message_id: ^message_id, replayed: false}} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "here is a file",
                 "id" => message_id,
                 "attachments" => [ref],
                 "client_id" => "c-1"
               })

      {:ok, row} = Threads.get_message(Sanctum.Context.actor(ctx), message_id)
      assert Threads.payload(row)["attachments"] == [ref]

      assert {:ok, %{messages: messages, cursor: cursor}} =
               call(ctx, %{"action" => "events", "thread" => thread.id})

      assert Enum.any?(messages, &(&1.id == message_id))
      assert is_integer(cursor)
    end

    test "discard removes only what the caller's own session attached under an unsent message",
         %{ctx: ctx, thread: thread} do
      mine = %{ctx | session_token_hash: :crypto.hash(:sha256, "mine")}
      theirs = %{ctx | session_token_hash: :crypto.hash(:sha256, "theirs")}
      message_id = Prima.UUID7.generate_id("msg")
      {:ok, %{attachments: [ref]}} = attach(mine, thread, message_id, "mine")
      {:ok, blob} = Aqua.attachment_blob_path(thread.id, message_id, ref)

      assert {:ok, %{discarded: []}} = discard(theirs, thread, message_id)
      assert {:ok, "mine"} = Arca.get(Sanctum.Context.actor(ctx), blob)

      assert {:ok, %{discarded: [name]}} = discard(mine, thread, message_id)
      assert name == ref["stored_name"]
      refute Arca.exists?(Sanctum.Context.actor(ctx), blob)
      assert {:ok, %{discarded: []}} = discard(mine, thread, message_id)
    end

    test "a sent message's files stay: discard refuses them and attach writes over none",
         %{ctx: ctx, thread: thread} do
      mine = %{ctx | session_token_hash: :crypto.hash(:sha256, "mine")}
      theirs = %{ctx | session_token_hash: :crypto.hash(:sha256, "theirs")}
      message_id = Prima.UUID7.generate_id("msg")
      {:ok, %{attachments: [ref]}} = attach(mine, thread, message_id, "sent bytes")
      {:ok, blob} = Aqua.attachment_blob_path(thread.id, message_id, ref)

      assert {:ok, %{accepted: true}} =
               call(mine, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "with a file",
                 "id" => message_id,
                 "attachments" => [ref],
                 "client_id" => "c-sent"
               })

      for who <- [mine, theirs] do
        assert {:error, {:conflict, _}} = discard(who, thread, message_id)
        assert {:error, {:conflict, _}} = attach(who, thread, message_id, "over")
      end

      assert {:ok, "sent bytes"} = Arca.get(Sanctum.Context.actor(ctx), blob)
    end

    test "attach writes over no file under an unsent message, the storing session's own included; discarded, the name is free again",
         %{ctx: ctx, thread: thread} do
      mine = %{ctx | session_token_hash: :crypto.hash(:sha256, "mine")}
      theirs = %{ctx | session_token_hash: :crypto.hash(:sha256, "theirs")}
      message_id = Prima.UUID7.generate_id("msg")
      {:ok, %{attachments: [ref]}} = attach(mine, thread, message_id, "first")
      {:ok, blob} = Aqua.attachment_blob_path(thread.id, message_id, ref)

      for who <- [theirs, mine] do
        assert {:error, {:conflict, sentence}} = attach(who, thread, message_id, "over")
        assert {:ok, "first"} = Arca.get(Sanctum.Context.actor(ctx), blob)

        # The answer says what is there and how to replace it, and blames no
        # other session: the storing session's own retry gets it too.
        assert sentence =~ "already under that message"
        assert sentence =~ "thread.discard"
        refute String.downcase(sentence) =~ "another session"
      end

      assert {:ok, %{discarded: [_]}} = discard(mine, thread, message_id)
      assert {:ok, %{attachments: [_]}} = attach(mine, thread, message_id, "again")
      assert {:ok, "again"} = Arca.get(Sanctum.Context.actor(ctx), blob)
    end

    test "a shared thread beside the thread is read for the send and never stored", %{
      ctx: ctx,
      thread: thread
    } do
      {:ok, beside} = Sanctum.SharedThreads.create(Instances.a(), ctx.user_id, "Beside")
      {:ok, _} = Sanctum.SharedThreads.post(Instances.a(), ctx.user_id, beside.id, "shared talk")

      assert {:ok, %{accepted: true, message_id: id}} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "about the shared thread",
                 "room" => %{"shared_thread_id" => beside.id, "title" => "Beside"}
               })

      {:ok, row} = Threads.get_message(Sanctum.Context.actor(ctx), id)
      assert row.content == "about the shared thread"
      refute inspect(Threads.payload(row)) =~ "shared talk"

      # A shared thread the sender does not sit in leaves the send as it is.
      assert {:ok, %{accepted: true}} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "still sent",
                 "room" => %{"shared_thread_id" => "sth_elsewhere"}
               })
    end

    test "the room a send names is a shared thread, by its id", %{ctx: ctx, thread: thread} do
      assert {:refused, {:invalid_argument, _}} =
               admission(ctx, "thread", %{
                 "action" => "send",
                 "thread" => thread.id,
                 "message" => "hello",
                 "room" => %{"title" => "no id"}
               })
    end

    test "a send names no choice: Aqua asks with a card", %{ctx: ctx, thread: thread} do
      assert {:refused, {:invalid_argument, "Unknown field: choice"}} =
               admission(ctx, "thread", %{
                 "action" => "send",
                 "thread" => thread.id,
                 "choice" => %{"row" => "msg_any", "index" => 0}
               })

      assert Threads.messages(Sanctum.Context.actor(ctx), thread.id) == []
    end

    test "a send carrying files and no message is accepted; with neither it is refused",
         %{ctx: ctx, thread: thread} do
      mid = Prima.UUID7.generate_id("msg")
      assert {:ok, %{attachments: refs}} = attach(ctx, thread, mid, "notes")

      assert {:ok, %{accepted: true, message_id: ^mid}} =
               call(ctx, %{
                 "action" => "send",
                 "thread" => thread.id,
                 "id" => mid,
                 "attachments" => refs
               })

      for args <- [%{}, %{"message" => "  "}, %{"attachments" => []}] do
        assert call(ctx, Map.merge(%{"action" => "send", "thread" => thread.id}, args)) ==
                 {:error, {:invalid_argument, "A send says a line or carries files."}}
      end
    end

    test "a line retried across midnight answers its first receipt and writes once",
         %{ctx: ctx, thread: thread} do
      assert {:ok, %{message_id: id, thread: landed, replayed: false}} =
               line(ctx, "hello", "snd_plain")

      assert landed == thread.id
      aged!(ctx, thread, 1)

      assert {:ok, %{message_id: ^id, thread: ^landed, replayed: true}} =
               line(ctx, "hello", "snd_plain")

      assert [%{id: ^id}] = under(ctx, "snd_plain")
    end

    test "one send, one identity: a send with no client id is refused at the gate, a retry " <>
           "under its id answers the same message, and a new id is a second message",
         %{ctx: ctx, thread: thread} do
      send = %{"action" => "send", "thread" => thread.id, "message" => "once"}

      assert {:refused, {:invalid_argument, missing}} = admission(ctx, "thread", send)
      assert missing =~ "client_id"

      assert {:refused, {:invalid_argument, empty}} =
               admission(ctx, "thread", Map.put(send, "client_id", ""))

      assert empty =~ "client_id"
      assert under_thread(ctx, thread.id) == []

      with_id = Map.put(send, "client_id", "snd_once")

      assert {:ok, %{message_id: id, replayed: false}} =
               Sanctum.Gate.call_external("thread", ctx, with_id)

      assert {:ok, %{message_id: ^id, replayed: true}} =
               Sanctum.Gate.call_external("thread", ctx, with_id)

      assert {:ok, %{message_id: second, replayed: false}} =
               Sanctum.Gate.call_external("thread", ctx, Map.put(send, "client_id", "snd_twice"))

      assert second != id
      assert length(under_thread(ctx, thread.id)) == 2
    end

    # An id of white space names no send: refused at the gate for a send
    # and a paste, so no retry under it makes a second message.
    test "a client id of white space is refused for a send and for a paste",
         %{ctx: ctx, thread: thread} do
      send = %{
        "action" => "send",
        "thread" => thread.id,
        "message" => "hello",
        "client_id" => "  "
      }

      assert {:refused, {:invalid_argument, blank}} = admission(ctx, "thread", send)
      assert blank =~ "client_id"

      paste = %{
        "action" => "aloud",
        "thread" => thread.id,
        "message_ids" => ["msg_x"],
        "target_thread" => "thread_x",
        "client_id" => " \t"
      }

      assert {:refused, {:invalid_argument, blank}} = admission(ctx, "thread", paste)
      assert blank =~ "client_id"
      assert under_thread(ctx, thread.id) == []
    end

    test "archiving a crew member's thread never ends its work: refused while it runs, " <>
           "retired once it ended",
         %{ctx: ctx, thread: room} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, planner} = Threads.crew_thread(actor, room.id, "planner")

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, planner.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "planner", requested_by: actor.user_id, origin: :interactive}
        })

      assert {:error, {:conflict, working}} =
               call(ctx, %{"action" => "archive", "thread" => planner.id})

      assert working =~ "Stop its work first"
      assert {:ok, %{status: "accepted"}} = Arca.TurnStorage.get(actor, turn.id)
      assert {:ok, %{retired_at: nil}} = Threads.get(actor, planner.id)

      {:ok, _} = Aqua.Tape.stop_work(ctx, planner.id)

      assert {:ok, %{retired: true}} = call(ctx, %{"action" => "archive", "thread" => planner.id})
      assert {:ok, %{retired_at: %DateTime{}}} = Threads.get(actor, planner.id)
    end

    test "a line under a new client id after midnight lands in today's thread",
         %{ctx: ctx, thread: thread} do
      assert {:ok, %{thread: first}} = line(ctx, "hello", "snd_one")
      assert first == thread.id
      aged!(ctx, thread, 1)
      assert {:ok, %{thread: second, replayed: false}} = line(ctx, "hello again", "snd_two")
      assert {:ok, %{id: ^second, day: day}} = Aqua.Day.current(ctx)
      assert second != first and day == Aqua.Day.today(ctx)
    end

    test "delete removes the thread whole", %{ctx: ctx, thread: thread} do
      {:ok, _} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: ctx.user_id,
          sent_by: "person",
          content: "bye"
        })

      thread_id = thread.id

      assert {:ok, %{threads: [%{id: ^thread_id}], readers: [], working: []}} =
               call(ctx, %{"action" => "deletion", "thread" => thread.id})

      assert {:ok, %{deleted: [^thread_id], readers: [], stopped: []}} =
               call(ctx, deleting(thread.id, [thread.id], []))

      assert {:error, {:not_found, "thread", _}} =
               call(ctx, %{"action" => "get", "thread" => thread.id})

      assert {:error, {:not_found, "thread", _}} =
               call(ctx, deleting(thread.id, [thread.id], []))
    end

    test "a delete takes back what its read named: a crew thread made since refuses it, and " <>
           "the work it named running ends with it",
         %{ctx: ctx, thread: room} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, planner} = Threads.crew_thread(actor, room.id, "planner")

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, planner.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "planner", requested_by: actor.user_id, origin: :interactive}
        })

      turn_id = turn.id
      planner_id = planner.id

      assert {:ok,
              %{threads: threads, readers: [], working: [%{id: ^turn_id, thread: ^planner_id}]}} =
               call(ctx, %{"action" => "deletion", "thread" => room.id})

      assert Enum.map(threads, & &1.name) == [room.title, "planner's thread"]
      shown = Enum.map(threads, & &1.id)

      # Another screen's work makes a crew thread before the press.
      {:ok, builder} = Threads.crew_thread(actor, room.id, "builder")

      assert {:error, {:conflict, moved}} = call(ctx, deleting(room.id, shown, [], [turn_id]))
      assert moved =~ "changed since it was shown"
      assert {:ok, %{id: _}} = Threads.get(actor, builder.id)
      assert {:ok, %{status: "accepted"}} = Arca.TurnStorage.get(actor, turn.id)

      assert {:ok, %{deleted: deleted, stopped: [^turn_id]}} =
               call(ctx, deleting(room.id, shown ++ [builder.id], [], [turn_id]))

      assert Enum.sort(deleted) == Enum.sort([room.id, planner.id, builder.id])
    end

    test "a delete whose card showed no work running is refused once work starts, ending nothing",
         %{ctx: ctx, thread: room} do
      actor = Sanctum.Context.actor(ctx)

      assert {:ok, %{working: [], readers: [], threads: [shown]}} =
               Sanctum.Gate.call_external("thread", ctx, %{
                 "action" => "deletion",
                 "thread" => room.id
               })

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, room.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "new work"},
          turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
        })

      assert {:error, refused} =
               Sanctum.Gate.call_external("thread", ctx, deleting(room.id, [shown.id], []))

      assert Sanctum.Refusals.render(refused) =~ "changed since it was shown"
      assert {:ok, %{status: "accepted"}} = Arca.TurnStorage.get(actor, turn.id)
      assert {:ok, %{id: _}} = Threads.get(actor, room.id)
    end

    # The card named the work it saw by its turns: another turn since, in
    # place of the one named or beside it, refuses the press as moved and
    # ends nothing; the named turn alone ending since is no refusal.
    for movement <- [:replaced, :added, :ended] do
      test "a delete whose card named running work, the work #{movement} since, " <>
             "#{if movement == :ended, do: "deletes", else: "is refused as moved"}",
           %{ctx: ctx, thread: room} do
        # Read at run time: each case's movement is one atom, known when
        # it compiles.
        movement = Function.identity(unquote(movement))
        named = accepted!(ctx, room, "old")

        {:ok, %{takes: takes}} =
          Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => room.id})

        if movement != :added,
          do:
            {:ok, _} =
              Aqua.Tape.finish(ctx, named, "cancelled", %{ended_by: :person, error: "stopped"})

        unseen = if movement != :ended, do: accepted!(ctx, room, "new")
        args = Map.merge(%{"action" => "delete", "thread" => room.id}, takes)

        case unseen do
          nil ->
            assert {:ok, %{deleted: [_]}} = Sanctum.Gate.call_external("thread", ctx, args)

          unseen ->
            assert {:error, refused} = Sanctum.Gate.call_external("thread", ctx, args)
            assert Sanctum.Refusals.render(refused) =~ "changed since it was shown"
            assert {:ok, %{status: "accepted"}} = Aqua.Tape.turn(ctx, unseen.id)
        end
      end
    end

    test "a reader's running turn the delete ends is named on the card and in the answer",
         %{ctx: ctx, thread: reader} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, target} = Threads.daily(actor, Date.add(reader.day, -1))

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(ctx, reader.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "working"},
          turn: %{agent: "aqua", requested_by: ctx.user_id, model: "scripted-small"}
        })

      {:ok, turn} =
        Aqua.Tape.start_turn(ctx, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      {:ok, _} = Aqua.Tape.join_read(ctx, turn, [target.id], [])

      assert {:ok, %{details: %{"work" => work}, takes: takes, sentence: sentence}} =
               Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => target.id})

      assert work == "Running in #{reader.title}, and it stops"

      assert sentence ==
               "Work running in #{reader.title} stops, and it cannot be brought back."

      turn_id = turn.id

      assert takes == %{
               "shown_threads" => [target.id],
               "shown_readers" => [reader.id],
               "shown_working" => [turn_id]
             }

      assert {:ok, %{stopped: [^turn_id], readers: [_]}} =
               call(ctx, Map.merge(%{"action" => "delete", "thread" => target.id}, takes))

      assert {:ok, %{status: "cancelled"}} = Aqua.Tape.turn(ctx, turn_id)
    end

    # A copy is what a program was not shown to have removed: whatever its
    # driver, whether the thread holds its session now or let go of it, and
    # until the removal is confirmed or the folder it lies in is emptied.
    test "the card and the receipt name every program whose copy of the thread is not known to be gone",
         %{ctx: ctx, thread: thread} do
      actor = Sanctum.Context.actor(ctx)
      claude = program_row!(ctx, "my-harness", Opus.Programs.Definition.brain("claude-code"))
      opencode = program_row!(ctx, "opencode", Opus.Programs.Definition.brain("opencode"))
      codex = program_row!(ctx, "codex", Opus.Programs.Definition.brain("openai-codex"))
      assert sentence(ctx, thread) == "It cannot be brought back."

      # One program: its session held now, then let go of by Start afresh with
      # its removal owed (its row disabled, say, so it is not asked), then
      # refused.
      one =
        "It cannot be brought back. OpenCode may keep copies. Reset folder in Programs clears " <>
          "its local files."

      worked_on!(thread, opencode)
      assert sentence(ctx, thread) == one
      assert :ok = Aqua.Tape.start_afresh(ctx, thread.id, 0)
      assert sentence(ctx, thread) == one
      settled!(actor, thread, 0, "refused")
      assert sentence(ctx, thread) == one

      # A thread that moved on to another program: both.
      worked_on!(thread, claude)

      both =
        "It cannot be brought back. Claude Code and OpenCode may keep copies. Reset folder in " <>
          "Programs clears their local files."

      assert sentence(ctx, thread) == both

      # A removal confirmed names its program no more.
      assert :ok = Aqua.Tape.start_afresh(ctx, thread.id, 1)
      settled!(actor, thread, 1, "applied")
      assert sentence(ctx, thread) == one

      # The delete of a thread says after it what the card said before.
      worked_on!(thread, codex)

      {:ok, %{takes: takes}} =
        Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => thread.id})

      args = Map.merge(%{"action" => "delete", "thread" => thread.id}, takes)
      assert {:ok, %{copies: copies} = went} = call(ctx, args)
      assert Enum.sort(copies) == ["OpenAI Codex", "OpenCode"]

      assert {:ok, %{details: %{"copies" => said}}} =
               Aqua.Providers.Thread.described_delete(ctx, args, went)

      assert said =~ ~r/^(OpenAI Codex and OpenCode|OpenCode and OpenAI Codex) may keep copies\./
    end

    test "a delete no program worked in says nothing of copies", %{ctx: ctx, thread: thread} do
      {:ok, %{takes: takes}} =
        Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => thread.id})

      args = Map.merge(%{"action" => "delete", "thread" => thread.id}, takes)
      assert {:ok, %{copies: []} = went} = call(ctx, args)
      assert {:ok, %{details: details}} = Aqua.Providers.Thread.described_delete(ctx, args, went)
      refute Map.has_key?(details, "copies")
    end

    test "the card names a program that only read the thread too", %{ctx: ctx, thread: reader} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, target} = Threads.daily(actor, Date.add(reader.day, -1))

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(ctx, reader.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "working"},
          turn: %{agent: "aqua", requested_by: ctx.user_id, model: "scripted-small"}
        })

      {:ok, turn} =
        Aqua.Tape.start_turn(ctx, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      {:ok, _} = Aqua.Tape.join_read(ctx, turn, [target.id], [])
      worked_on!(reader, program_row!(ctx, "mine", Opus.Programs.Definition.brain("claude-code")))

      assert sentence(ctx, target) ==
               "Work running in #{reader.title} stops, and it cannot be brought back. Claude Code " <>
                 "may keep copies. Reset folder in Programs clears its local files."
    end

    defp program_row!(ctx, name, %{command: command}) do
      {:ok, row} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          talk: "brain",
          home: "kept",
          command: command,
          env: %{}
        })

      row
    end

    defp worked_on!(thread, row) do
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [
            brain_session: "sess_#{row.name}",
            brain_progress: Jason.encode!(%{"row" => row.id})
          ]
        )
    end

    # The removal of the thread's session at `generation`, ended `outcome`.
    defp settled!(actor, thread, generation, outcome) do
      {:ok, _} =
        Arca.Repo.transaction(fn ->
          Arca.ConsumerReceipts.put!(actor, %{
            source_kind: "thread",
            source_id: thread.id,
            source_revision: Integer.to_string(generation),
            consumer: Opus.Brain.Cleanup.consumer(),
            outcome: outcome
          })
        end)
    end

    defp sentence(ctx, thread) do
      {:ok, %{sentence: sentence}} =
        Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => thread.id})

      sentence
    end

    # The walk's card named the deleted room's own crew thread and another
    # room's crew thread that read it alike, "helper-two's thread" (S71):
    # a crew thread outside the rooms that go is named with its room, so a
    # person reads that work in another place stops.
    test "a delete names a reader's crew thread with its room, apart from the room's own",
         %{ctx: ctx, thread: room} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, _owned} = Threads.crew_thread(actor, room.id, "helper-two")
      {:ok, other} = Threads.daily(actor, Date.add(room.day, -1))
      {:ok, reader} = Threads.crew_thread(actor, other.id, "helper-two")

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(ctx, reader.id, %{
          message: %{author: ctx.user_id, sent_by: "aqua", content: "Write facts"},
          turn: %{agent: "helper-two", requested_by: ctx.user_id, model: "scripted-small"}
        })

      {:ok, turn} =
        Aqua.Tape.start_turn(ctx, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      {:ok, _} = Aqua.Tape.join_read(ctx, turn, [room.id], [])

      assert {:ok, %{details: details}} =
               Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => room.id})

      outside = "helper-two's thread in #{other.title}"
      assert details["goes"] == [room.title, "helper-two's thread"]
      assert details["forgets"] == [outside]
      assert details["work"] == "Running in #{outside}, and it stops"

      assert {:ok, %{readers: [%{id: reader_id, name: ^outside}]}} =
               call(ctx, %{"action" => "deletion", "thread" => room.id})

      assert reader_id == reader.id
    end

    # The card named its readers: a thread that read the one deleted since,
    # its turn already over so no work moved, refuses the press as moved
    # all the same, and nothing of the reader is forgotten.
    test "a delete whose card named no reader, a reader joined since, is refused as moved",
         %{ctx: ctx, thread: reader} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, target} = Threads.daily(actor, Date.add(reader.day, -1))

      assert {:ok, %{takes: takes}} =
               Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => target.id})

      assert %{"shown_readers" => [], "shown_working" => []} = takes

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(ctx, reader.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "reading"},
          turn: %{agent: "aqua", requested_by: ctx.user_id, model: "scripted-small"}
        })

      {:ok, turn} =
        Aqua.Tape.start_turn(ctx, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      {:ok, _} = Aqua.Tape.join_read(ctx, turn, [target.id], [])
      {:ok, _} = Aqua.Tape.finish(ctx, turn, "cancelled", %{ended_by: :person, error: "stopped"})

      assert {:error, refused} =
               Sanctum.Gate.call_external(
                 "thread",
                 ctx,
                 Map.merge(%{"action" => "delete", "thread" => target.id}, takes)
               )

      assert Sanctum.Refusals.render(refused) =~ "changed since it was shown"
      assert {:ok, %{id: _}} = Threads.get(actor, target.id)

      assert {:ok, %{takes: %{"shown_readers" => [reader_id]}}} =
               Sanctum.Catalog.describe(ctx, "thread.delete", %{"thread" => target.id})

      assert reader_id == reader.id
    end

    # Deletion chooses the turns it stops before its transaction, and asks
    # again under it: a turn made in a crew thread in between, on each of
    # its three rounds, leaves the thread whole and the caller a refusal of
    # its own, never the turn queue's. Each such turn has ended before the
    # lock (an open one would be work the card did not name, refused as
    # moved). The turn is committed from the repo's query telemetry, which
    # runs in the deleting task just after the selection.
    test "a deletion that turns keep starting under refuses as the thread in use, the thread whole",
         %{ctx: ctx, thread: room} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, child} = Threads.crew_thread(actor, room.id, "planner")

      turn! = fn ->
        {:ok, %{turn: turn}} =
          Arca.TurnStorage.accept_message(actor, child.id, %{
            message: %{author: actor.user_id, sent_by: "person", content: "go"},
            turn: %{agent: "planner", requested_by: actor.user_id, origin: :interactive}
          })

        turn
      end

      first = turn!.()
      test = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, _config ->
            # The selection of the turns a deletion stops, outside its
            # transaction, in the deleting task this case's call awaits
            # alone; the turn's own queries never start another.
            if test in Process.get(:"$callers", []) and not Process.get(:committing, false) and
                 not Arca.Repo.in_transaction?() and metadata[:source] == "turns" and
                 String.starts_with?(metadata[:query], ~s(SELECT t0."id" FROM "turns")) do
              Process.put(:committing, true)

              try do
                started = turn!.()

                {:ok, _} =
                  Aqua.Tape.finish(ctx, started, "cancelled", %{
                    ended_by: :person,
                    error: "stopped"
                  })

                send(test, {:started, started.id})
              after
                Process.put(:committing, false)
              end
            end
          end,
          nil
        )

      result =
        try do
          call(ctx, deleting(room.id, [room.id, child.id], [], [first.id]))
        after
          :telemetry.detach(handler)
        end

      started =
        for _round <- 1..3 do
          assert_received {:started, turn_id}
          turn_id
        end

      refute_received {:started, _}

      assert {:error, :thread_in_use} = result

      assert Sanctum.Refusals.render(:thread_in_use) ==
               "This thread is in use — try deleting it again in a moment"

      refute Sanctum.Refusals.render(:thread_in_use) == Sanctum.Refusals.render(:busy)

      assert {:ok, %{id: room_id, kind: "daily"}} = Threads.get(actor, room.id)
      assert room_id == room.id
      assert {:ok, %{id: child_id, kind: "crew"}} = Threads.get(actor, child.id)
      assert child_id == child.id

      turns =
        Ecto.Query.from(t in Arca.Schemas.Turn,
          where: t.thread_id == ^child.id,
          select: {t.id, t.status}
        )
        |> Arca.Repo.all()
        |> Map.new()

      assert Map.keys(turns) |> Enum.sort() == Enum.sort([first.id | started])
      assert Map.fetch!(turns, first.id) == first.status
    end
  end

  # One action's own declaration, as `Prima.Operation.cast/2` applies it;
  # the tool's discovery schema merges every action into one flat object.
  # The day turns `days` back for `thread`: what was today is that many
  # days ago, and the next send of today makes today's thread anew.
  defp aged!(ctx, thread, days) do
    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
        set: [day: Date.add(Aqua.Day.today(ctx), -days)]
      )

    thread
  end

  # A paste of a line of `who`'s own, made in their daily thread, onto
  # `chat` under the paste id `client_id`.
  defp own_paste(who, chat, text, client_id) do
    actor = Sanctum.Context.actor(who)
    {:ok, room} = Arca.Test.Days.thread(actor)

    {:ok, row} =
      Threads.append(actor, room.id, %{
        author: who.user_id,
        sent_by: "person",
        kind: "text",
        content: text
      })

    %{
      "action" => "aloud",
      "thread" => room.id,
      "message_ids" => [row.id],
      "target_thread" => chat.id,
      "client_id" => client_id
    }
  end

  # Aqua's turn on the person's line in `room`, accepted and not started.
  defp accepted!(ctx, room, text) do
    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, room.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id, model: "scripted-small"}
      })

    turn
  end

  defp deleting(id, threads, readers, working \\ []),
    do: %{
      "action" => "delete",
      "thread" => id,
      "shown_threads" => threads,
      "shown_readers" => readers,
      "shown_working" => working
    }

  # A line of the person's own in `thread`, under `id` when given.
  defp mine!(ctx, thread, content, payload, id \\ nil) do
    row =
      %{author: ctx.user_id, sent_by: "person", kind: "text", content: content, payload: payload}

    {:ok, row} =
      Threads.append(
        Sanctum.Context.actor(ctx),
        thread.id,
        if(id, do: Map.put(row, :id, id), else: row)
      )

    row.id
  end

  defp pasting(thread, shared, ids, client_id),
    do: %{
      "action" => "aloud",
      "thread" => thread.id,
      "message_ids" => ids,
      "target_thread" => shared.id,
      "client_id" => client_id
    }

  defp said(ctx, shared) do
    {:ok, rows} = Sanctum.SharedThreads.messages(Instances.a(), ctx.user_id, shared.id)
    Enum.map(rows, & &1.content)
  end

  defp line(ctx, text, client_id),
    do: call(ctx, %{"action" => "send", "message" => text, "client_id" => client_id})

  defp under_thread(ctx, thread_id),
    do:
      Arca.Repo.all(
        Ecto.Query.from(m in Arca.Schemas.Message,
          where: m.athanor_id == ^ctx.athanor_id and m.thread_id == ^thread_id,
          where: m.sent_by == "person"
        )
      )

  defp under(ctx, client_id),
    do:
      Arca.Repo.all(
        Ecto.Query.from(m in Arca.Schemas.Message,
          where: m.athanor_id == ^ctx.athanor_id and m.client_id == ^client_id
        )
      )

  defp action_schema(tool, action) do
    case Enum.find(tool.operations, &(&1.action == action)) do
      nil ->
        flunk("missing schema for #{tool.name}.#{action}")

      operation ->
        operation.args
        |> Prima.Arg.schema()
        |> put_in(["properties", "action"], %{"type" => "string", "const" => action})
        |> Map.update!("required", &["action" | &1])
    end
  end

  describe "post" do
    # A running turn of `agent` in `thread` under its athanor's standing,
    # as the loop starts one: Aqua's, by default, opened by the person's
    # line; a crew member's opened by Aqua's request.
    defp running!(ctx, thread, agent \\ "aqua") do
      alias Aqua.Tape

      sent_by = if agent == "aqua", do: "person", else: "aqua"
      author = if agent == "aqua", do: ctx.user_id, else: "aqua"

      {:ok, %{turn: turn}} =
        Tape.accept(ctx, thread.id, %{
          message: %{author: author, sent_by: sent_by, content: "draw the moon"},
          turn: %{agent: agent, requested_by: ctx.user_id}
        })

      {:ok, turn} =
        Tape.start_turn(ctx, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      turn
    end

    # The lineage the gate stamps on a call the turn makes.
    defp lineage(turn),
      do: %{
        "turn_id" => turn.id,
        "fence" => turn.fence,
        "step_id" => "step_of_#{turn.id}",
        "thread_id" => turn.thread_id
      }

    defp post(ctx, turn, args) do
      call(
        Sanctum.Context.enter_guest(ctx),
        lineage(turn) |> Map.put("action", "post") |> Map.merge(args)
      )
    end

    @png %{
      "filename" => "moon.png",
      "media_type" => "image/png",
      "data" => Base.encode64("PNG-moon")
    }

    test "a turn posts text, files and links into its own thread, its files under the post's own row",
         %{ctx: ctx, thread: thread} do
      turn = running!(ctx, thread)

      assert {:ok, %{posted: id, thread: posted_in, files: 1}} =
               post(ctx, turn, %{
                 "text" => "The moon tonight.",
                 "files" => [@png],
                 "links" => [%{"url" => "https://moon.example/tonight", "title" => " Tonight "}]
               })

      assert posted_in == thread.id

      {:ok, row} = Threads.get_message(Sanctum.Context.actor(ctx), id)
      assert %{author: "aqua", sent_by: "aqua", kind: "text", content: "The moon tonight."} = row
      assert row.turn_id == turn.id

      assert %{
               "post" => true,
               "attachments" => [%{"filename" => "moon.png"} = ref],
               "links" => [%{"url" => "https://moon.example/tonight", "title" => "Tonight"}]
             } = Threads.payload(row)

      assert [%{"data" => data}] =
               Aqua.Attachments.load(ctx, thread.id, [%{message_id: id, ref: ref}])

      assert Base.decode64!(data) == "PNG-moon"
    end

    test "a holder a takeover replaced posts nothing and leaves none of its files",
         %{ctx: ctx, thread: thread} do
      turn = running!(ctx, thread)
      before = Threads.messages(Sanctum.Context.actor(ctx), thread.id)

      # The holder's call names the fence it was made under, which a
      # takeover has since moved past.
      stale = %{
        "fence" => turn.fence - 1,
        "text" => "late",
        "files" => [@png]
      }

      assert {:error, {:conflict, _}} = post(ctx, turn, stale)
      assert Threads.messages(Sanctum.Context.actor(ctx), thread.id) == before

      {:ok, entries} = Arca.list_typed(Sanctum.Context.actor(ctx), ["threads", thread.id])

      assert for({_name, :dir} = entry <- entries, do: entry)
             |> Enum.all?(&empty_dir?(ctx, thread, &1))
    end

    test "nothing posts outside a turn, and a post holds text, files or links, and only http links",
         %{ctx: ctx, thread: thread} do
      turn = running!(ctx, thread)

      assert {:error, :not_in_a_turn} =
               call(ctx, %{"action" => "post", "text" => "from outside"})

      assert {:error, :not_in_a_turn} =
               post(ctx, %{turn | id: "turn_forged"}, %{"text" => "forged"})

      assert {:error, {:invalid_argument, _}} = post(ctx, turn, %{"text" => "  "})

      assert {:error, {:invalid_argument, _}} =
               post(ctx, turn, %{"links" => [%{"url" => "javascript:alert(1)"}]})

      assert {:error, {:invalid_argument, _}} =
               post(ctx, turn, %{
                 "links" => for(n <- 1..21, do: %{"url" => "https://x.example/#{n}"})
               })

      assert {:error, :message_too_long} =
               post(ctx, turn, %{"text" => String.duplicate("a", 33_000)})
    end
  end

  describe "a workspace thread's tags" do
    defp tags(ctx, id), do: elem(Threads.get(Sanctum.Context.actor(ctx), id), 1).tags

    defp tag(ctx, id, tags),
      do: call(ctx, %{"action" => "tags", "thread" => id, "tags" => tags})

    test "the person writes a workspace thread's whole list, through the gate, an archived " <>
           "one's too, and an empty list clears it",
         %{ctx: ctx} do
      moon = workspace!(ctx, "Moon report")

      assert {:ok, _} =
               Sanctum.Gate.call_external("thread", ctx, %{
                 "action" => "tags",
                 "thread" => moon.id,
                 "tags" => ["Moon", " report ", "moon"]
               })

      assert tags(ctx, moon.id) == ["moon", "report"]

      # Measured as kept: 32 letters with a space either side, and nine
      # with one repeat, pass the declaration and are written as kept.
      for {given, kept} <- [
            {[" " <> String.duplicate("X", 32) <> " "], [String.duplicate("x", 32)]},
            {~w(a b c d e f g h A), ~w(a b c d e f g h)}
          ] do
        assert {:ok, _} =
                 Sanctum.Gate.call_external("thread", ctx, %{
                   "action" => "tags",
                   "thread" => moon.id,
                   "tags" => given
                 })

        assert tags(ctx, moon.id) == kept
      end

      # Its work is done, so it may be archived: a turn of it reports Done
      # and ends.
      done = running!(ctx, moon)
      {:ok, _} = Aqua.Tape.report_workspace(ctx, done, "done", %{summary: "Done."})
      {:ok, current} = Aqua.Tape.turn(ctx, done.id)
      {:ok, _} = Aqua.Tape.finish(ctx, current, "completed")

      {:ok, %{archived: true}} = call(ctx, %{"action" => "archive", "thread" => moon.id})

      assert {:ok, %{id: id, tags: ["notes"], archived_at: %DateTime{}}} =
               tag(ctx, moon.id, ["notes"])

      assert id == moon.id
      assert tags(ctx, moon.id) == ["notes"]

      assert {:ok, %{tags: []}} = tag(ctx, moon.id, [])
      assert tags(ctx, moon.id) == nil
    end

    test "a daily thread, a crew member's thread and another athanor's are refused or not " <>
           "found, and tags out of their rule are refused, each writing nothing",
         %{ctx: ctx, thread: daily} do
      moon = workspace!(ctx, "Moon report")
      {:ok, _} = tag(ctx, moon.id, ["moon"])
      {:ok, crew} = Threads.crew_thread(Sanctum.Context.actor(ctx), moon.id, "planner")

      assert {:error, {:invalid_argument, _}} = tag(ctx, daily.id, ["day"])
      assert {:error, {:invalid_argument, _}} = tag(ctx, crew.id, ["crew"])

      elsewhere = %{ctx | athanor_id: "ath_elsewhere"}
      assert {:error, {:not_found, "thread", _}} = tag(elsewhere, moon.id, ["theirs"])

      for refused <- [
            ["a, b"],
            ["two\nlines"],
            [String.duplicate("m", 33)],
            ["  "],
            Enum.map(1..9, &"t#{&1}")
          ],
          do: assert({:error, {:invalid_argument, _}} = tag(ctx, moon.id, refused))

      # The gate refuses a list left out.
      assert {:refused, {:invalid_argument, _}} =
               admission(ctx, "thread", %{"action" => "tags", "thread" => moon.id})

      assert tags(ctx, moon.id) == ["moon"]
      assert tags(ctx, daily.id) == nil
      assert tags(ctx, crew.id) == nil
    end

    test "a turn of Aqua's, a page's call through it and a reagent's call are on a plane the " <>
           "action does not name, and an API key is no person",
         %{ctx: ctx} do
      moon = workspace!(ctx, "Moon report")
      args = %{"action" => "tags", "thread" => moon.id, "tags" => ["theirs"]}

      for marks <- [
            %{},
            %{"called_by_page" => true},
            %{"parent_execution_id" => "exe_reagent"}
          ] do
        assert {:error, %Prima.Refusal{stage: :admission, reason: {:guest_plane_call, "thread"}}} =
                 Sanctum.Gate.call_external(
                   "thread",
                   Sanctum.Context.enter_guest(ctx),
                   Map.merge(args, marks)
                 )
      end

      star = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              }} = Sanctum.Gate.call_external("thread", star, args)

      assert tags(ctx, moon.id) == nil
    end
  end

  describe "recall" do
    # A workspace thread of the context's athanor, as `workspace.open`
    # leaves its row.
    defp workspace!(ctx, title) do
      %Arca.Schemas.Thread{}
      |> Arca.Schemas.Thread.changeset(%{
        id: Prima.UUID7.generate_id("thread"),
        athanor_id: ctx.athanor_id,
        kind: "workspace",
        workspace_state: "open",
        title: title,
        created_by: ctx.user_id
      })
      |> Arca.Repo.insert!()
      |> Map.from_struct()
    end

    # A row of `thread`'s; one naming a workspace thread is one an earlier
    # release wrote (`Arca.Test.EarlierRows`).
    defp say!(ctx, thread, content, attrs \\ %{}) do
      attrs = Map.merge(%{author: ctx.user_id, sent_by: "person", content: content}, attrs)

      case attrs do
        %{workspace_id: _named} ->
          Arca.Test.EarlierRows.append!(Sanctum.Context.actor(ctx), thread.id, attrs)

        _own ->
          {:ok, row} = Threads.append(Sanctum.Context.actor(ctx), thread.id, attrs)
          row
      end
    end

    defp search(ctx, args), do: call(ctx, Map.put(args, "action", "search"))

    # A turn's call, with the lineage the gate stamps.
    defp in_turn(ctx, turn, args),
      do: call(Sanctum.Context.enter_guest(ctx), Map.merge(lineage(turn), args))

    defp read_threads(ctx, turn) do
      {:ok, %{read_threads: read}} = Aqua.Tape.turn(ctx, turn.id)
      Arca.ThreadStorage.threads_of(read)
    end

    test "a search finds posts of the daily and workspace threads, newest first, each a pointer",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "NVDA technical analysis")
      old = say!(ctx, daily, "Look at Nvidia's CHART for me")
      _other = say!(ctx, daily, "Remind me to call the plumber")
      rsi = say!(ctx, work, "RSI is 71 on the daily chart", %{author: "aqua", sent_by: "aqua"})

      assert {:ok, %{results: [first, second], count: 2, next: nil} = answer} =
               search(ctx, %{"q" => "  ChaRT  "})

      # The person's own read at the door joins no turn and names nothing.
      refute Map.has_key?(answer, :read_threads)

      assert %{message: id, kind: "workspace", title: "NVDA technical analysis", by: "aqua"} =
               first

      assert id == rsi.id and first.thread == work.id and first.seq == rsi.seq
      refute Map.has_key?(first, :day)
      assert %{message: id, kind: "daily", day: day, by: "person", seq: seq} = second
      assert id == old.id and day == daily.day and seq == old.seq
      assert second.snippet == "Look at Nvidia's CHART for me"
    end

    test "a query is held to its bytes and is no pattern: % and _ are literal, and case folds " <>
           "beyond ASCII",
         %{ctx: ctx, thread: daily} do
      say!(ctx, daily, "Été à SÃO JORGE")
      say!(ctx, daily, "100% done")
      say!(ctx, daily, "a_b and anything else")

      assert {:ok, %{count: 1}} = search(ctx, %{"q" => "été à são"})
      assert {:ok, %{count: 1}} = search(ctx, %{"q" => "%"})
      assert {:ok, %{count: 1}} = search(ctx, %{"q" => "_"})
      assert {:ok, %{count: 0}} = search(ctx, %{"q" => "a%b"})

      assert {:error, {:invalid_argument, _}} = search(ctx, %{"q" => "   "})
      assert {:error, {:invalid_argument, _}} = search(ctx, %{"q" => String.duplicate("é", 101)})
      assert {:ok, %{count: 0}} = search(ctx, %{"q" => String.duplicate("a", 200)})
    end

    test "a snippet is whole characters around the match, on one line, within its bytes",
         %{ctx: ctx, thread: daily} do
      lead = String.duplicate("ñandú ", 60)
      say!(ctx, daily, lead <> "\nthe NEEDLE is here\n" <> String.duplicate("文字 ", 80))

      assert {:ok, %{results: [%{snippet: snippet}]}} = search(ctx, %{"q" => "needle"})
      assert byte_size(snippet) <= 240 and String.valid?(snippet)
      assert snippet =~ "the NEEDLE is here"
      assert String.starts_with?(snippet, "…") and String.ends_with?(snippet, "…")
      refute snippet =~ "\n"
    end

    test "twenty posts at most a page, and the next page goes on with no post twice or missed",
         %{ctx: ctx, thread: daily} do
      ids = for n <- 1..25, do: say!(ctx, daily, "entry #{n} of the log").id

      assert {:ok, %{results: page, count: 20, next: next}} = search(ctx, %{"q" => "LOG"})
      assert {:ok, %{results: rest, count: 5}} = search(ctx, %{"q" => "log", "before" => next})
      assert {:ok, %{count: 5}} = search(ctx, %{"q" => "log", "limit" => 5})

      assert Enum.map(page ++ rest, & &1.message) == Enum.reverse(ids)

      assert {:error, {:invalid_argument, _}} =
               search(ctx, %{"q" => "log", "before" => "msg_not_here"})
    end

    test "equal-time posts are ordered by their ids' bytes", %{ctx: ctx, thread: daily} do
      a = say!(ctx, daily, "tie search", %{id: "msg_a"})
      b = say!(ctx, daily, "tie search", %{id: "msg_B"})
      at = ~U[2026-01-01 01:02:03.123456Z]

      {2, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(m in Arca.Schemas.Message, where: m.id in ^[a.id, b.id]),
          set: [inserted_at: at]
        )

      assert {:ok, %{results: first, next: cursor}} =
               search(ctx, %{"q" => "tie search", "limit" => 1})

      assert {:ok, %{results: second}} = search(ctx, %{"q" => "tie search", "before" => cursor})

      # By their bytes, newest first: "msg_a" after "msg_B".
      assert Enum.map(first ++ second, & &1.message) == Enum.sort([a.id, b.id], :desc)
    end

    test "a crew member's thread and another athanor's are neither searched nor read",
         %{ctx: ctx, thread: daily} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, crew} = Threads.crew_thread(actor, daily.id, "coder")
      say!(ctx, crew, "the crew's secret plan", %{author: "coder", sent_by: "coder"})

      other = %{ctx | athanor_id: "ath_elsewhere"}
      {:ok, theirs} = Arca.Test.Days.thread(Sanctum.Context.actor(other))
      say!(other, theirs, "their secret plan")

      assert {:ok, %{count: 0}} = search(ctx, %{"q" => "secret plan"})

      turn = running!(ctx, daily)

      for id <- [crew.id, theirs.id] do
        assert {:error, {:not_found, "thread", ^id}} =
                 in_turn(ctx, turn, %{"action" => "events", "thread" => id})
      end

      assert read_threads(ctx, turn) == []
    end

    # The person speaks to Aqua alone, and a member still reads the room it
    # works under, as every turn reads a room (#593).
    test "a member's turn in its own thread searches and reads the room it works under",
         %{ctx: ctx, thread: daily} do
      said = say!(ctx, daily, "the room's lantern plan")
      {:ok, crew} = Threads.crew_thread(Sanctum.Context.actor(ctx), daily.id, "coder")
      turn = running!(ctx, crew, "coder")

      assert {:ok, %{results: [found]}} =
               in_turn(ctx, turn, %{"action" => "search", "q" => "lantern plan"})

      assert {found.message, found.thread} == {said.id, daily.id}

      assert {:ok, %{messages: read}} =
               in_turn(ctx, turn, %{"action" => "events", "thread" => daily.id})

      assert Enum.any?(read, &(&1.id == said.id and &1.content =~ "the room's lantern plan"))
      assert daily.id in read_threads(ctx, turn)
    end

    test "a turn reads a daily or workspace thread's posts, fifty at most, after a seq",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "A long one")
      for n <- 1..60, do: say!(ctx, work, "step #{n}")
      turn = running!(ctx, daily)

      assert {:ok, %{messages: page, cursor: cursor}} =
               in_turn(ctx, turn, %{"action" => "events", "thread" => work.id, "limit" => 500})

      name = Sanctum.Tenancy.Users.public_name(Instances.a(), ctx.user_id)
      assert length(page) == 50 and hd(page).content == "#{name}: step 1"

      assert {:ok, %{messages: rest}} =
               in_turn(ctx, turn, %{
                 "action" => "events",
                 "thread" => work.id,
                 "after_seq" => cursor
               })

      assert Enum.map(rest, & &1.content) == for(n <- 51..60, do: "#{name}: step #{n}")

      # The person's own read keeps its bound of 500 rows.
      assert {:ok, %{messages: all}} = call(ctx, %{"action" => "events", "thread" => work.id})
      assert length(all) == 60
    end

    test "in a turn a read is worded and named, with the thread's open turns: a post of a " <>
           "turn that ended untaken says so, and the person's replay stays raw",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Plans")
      ended = running!(ctx, work)
      {:ok, _} = Aqua.Tape.finish(ctx, ended, "cancelled")
      {:ok, refused} = Aqua.Tape.message(ctx, ended.message_id)
      open = running!(ctx, work)
      {:ok, waiting} = Aqua.Tape.message(ctx, open.message_id)

      reply =
        say!(ctx, work, "It could not run.", %{
          author: "aqua",
          sent_by: "builder",
          reply_to: refused.id,
          outcome: "failed"
        })

      name = Sanctum.Tenancy.Users.public_name(Instances.a(), ctx.user_id)
      args = %{"action" => "events", "thread" => work.id}

      assert {:ok, %{messages: read}} = in_turn(ctx, running!(ctx, daily), args)

      assert Enum.map(read, & &1.content) == [
               "[#{name} posted this and it was not taken: its turn ended before any model " <>
                 "read it. Act on it only if they ask again]\n#{refused.content}",
               "#{name}: #{waiting.content}",
               "[builder replied to request #{refused.id}: failed]\nIt could not run."
             ]

      assert %{sent_by: "builder", reply_to: to, outcome: "failed"} = List.last(read)
      assert to == refused.id

      assert {:ok, %{messages: raw}} = call(ctx, args)
      assert Enum.map(raw, & &1.content) == [refused.content, waiting.content, reply.content]
    end

    test "a reread past the last post records the thread it asked to read",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Short")
      last = say!(ctx, work, "the only post")
      turn = running!(ctx, daily)

      assert {:ok, %{messages: [], read_threads: joined}} =
               in_turn(ctx, turn, %{
                 "action" => "events",
                 "thread" => work.id,
                 "after_seq" => last.seq
               })

      assert joined == [work.id]
      assert read_threads(ctx, turn) == [work.id]
    end

    test "a withheld report records none of what it carries, and an empty page never " <>
           "carries its sequence",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Surviving")
      gone = workspace!(ctx, "Source")
      searcher = running!(ctx, daily)
      rereader = running!(ctx, workspace!(ctx, "Elsewhere"))
      {:ok, opened} = Aqua.Tape.message(ctx, searcher.message_id)

      _report =
        say!(ctx, daily, "fares rise on Monday", %{
          author: "aqua",
          sent_by: "aqua",
          kind: "report",
          workspace_id: work.id,
          payload: %{"read_threads" => [gone.id]}
        })

      assert {:ok, _} = Cyfr.Test.Deletion.delete_thread(ctx, gone.id)

      assert {:ok, %{results: [], read_threads: []}} =
               in_turn(ctx, searcher, %{"action" => "search", "q" => "fares rise"})

      assert read_threads(ctx, searcher) == []

      assert {:ok, %{messages: [], cursor: cursor, read_threads: joined}} =
               in_turn(ctx, rereader, %{
                 "action" => "events",
                 "thread" => daily.id,
                 "after_seq" => opened.seq
               })

      assert cursor == nil
      assert joined == [daily.id]
      assert read_threads(ctx, rereader) == [daily.id]
    end

    test "a reread's cursor is the last post it answered: it reads past what it withholds, " <>
           "and records nothing past its page",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Paged")
      gone = workspace!(ctx, "Source")
      beyond = workspace!(ctx, "Beyond the page")

      withheld = fn n ->
        say!(ctx, work, "withheld #{n}", %{
          author: "aqua",
          sent_by: "aqua",
          kind: "report",
          workspace_id: work.id,
          payload: %{"read_threads" => [gone.id]}
        })
      end

      first = say!(ctx, work, "first")
      for n <- 1..60, do: withheld.(n)
      second = say!(ctx, work, "second")
      withheld.(61)

      third =
        say!(ctx, work, "third", %{
          author: "aqua",
          sent_by: "aqua",
          kind: "pointer",
          workspace_id: beyond.id
        })

      withheld.(62)
      assert {:ok, _} = Cyfr.Test.Deletion.delete_thread(ctx, gone.id)
      reader = running!(ctx, daily)
      args = %{"action" => "events", "thread" => work.id, "limit" => 2}

      assert {:ok, %{messages: page, cursor: cursor, read_threads: joined}} =
               in_turn(ctx, reader, args)

      assert Enum.map(page, & &1.id) == [first.id, second.id]
      assert cursor == second.seq
      assert joined == [work.id]
      assert read_threads(ctx, reader) == [work.id]

      assert {:ok, %{messages: [last], cursor: cursor}} =
               in_turn(ctx, reader, Map.put(args, "after_seq", cursor))

      assert last.id == third.id and cursor == third.seq

      assert {:ok, %{messages: [], cursor: nil}} =
               in_turn(ctx, reader, Map.put(args, "after_seq", cursor))
    end

    test "a search goes on past the matches it withholds and never answers one as where to go on",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Matched")
      gone = workspace!(ctx, "Source")
      visible = for n <- 1..2, do: say!(ctx, daily, "needle visible #{n}")

      for n <- 1..21 do
        say!(ctx, work, "needle withheld #{n}", %{
          author: "aqua",
          sent_by: "aqua",
          kind: "report",
          workspace_id: work.id,
          payload: %{"read_threads" => [gone.id]}
        })
      end

      assert {:ok, _} = Cyfr.Test.Deletion.delete_thread(ctx, gone.id)
      reader = running!(ctx, workspace!(ctx, "Searching"))
      args = %{"action" => "search", "q" => "needle", "limit" => 1}

      assert {:ok, %{results: [newer], count: 1, next: next}} = in_turn(ctx, reader, args)
      assert newer.message == List.last(visible).id
      assert next == newer.message

      assert {:ok, %{results: [older], next: next}} =
               in_turn(ctx, reader, Map.put(args, "before", next))

      assert older.message == hd(visible).id

      assert {:ok, %{results: [], next: nil}} =
               in_turn(ctx, reader, Map.put(args, "before", next))

      assert {:ok, %{results: [], next: nil}} =
               in_turn(ctx, reader, %{"action" => "search", "q" => "needle withheld"})
    end

    test "a reread words the reader's own speech, request and post by who said each",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Own words")
      own = %{author: "aqua", sent_by: "aqua"}
      say!(ctx, work, "I will check.", own)

      asked =
        say!(ctx, work, "build it", Map.merge(own, %{addressee: "builder", status: "pending"}))

      say!(ctx, work, "the chart", Map.put(own, :payload, %{"post" => true}))

      assert {:ok, %{messages: read}} =
               in_turn(ctx, running!(ctx, daily), %{"action" => "events", "thread" => work.id})

      assert Enum.map(read, & &1.content) == [
               "[aqua]\nI will check.",
               "[aqua asked builder (request #{asked.id}, pending)]\nbuild it",
               "[aqua]\nthe chart"
             ]
    end

    test "a turn's search and read join every thread they carry and their posts carry into " <>
           "the turn, before they answer",
         %{ctx: ctx, thread: daily} do
      work = workspace!(ctx, "Fares")
      news = workspace!(ctx, "News")
      feed = workspace!(ctx, "Feed")

      # A turn of the workspace thread read the news thread, and wrote a
      # post there.
      writer = running!(ctx, work)
      {:ok, _} = Aqua.Tape.record_model_intent(ctx, writer, %{threads: [news.id]})

      say!(ctx, work, "fares rise on Monday", %{
        author: "aqua",
        sent_by: "aqua",
        turn_id: writer.id
      })

      # The daily thread's report of it keeps what the reporting turn read.
      say!(ctx, daily, "Fares: fares rise on Monday", %{
        author: "aqua",
        sent_by: "aqua",
        kind: "report",
        workspace_id: work.id,
        payload: %{"read_threads" => [feed.id]}
      })

      reader = running!(ctx, daily)

      assert {:ok, %{results: [_report, _post], read_threads: carried}} =
               in_turn(ctx, reader, %{"action" => "search", "q" => "fares rise"})

      expected = Enum.sort([daily.id, feed.id, news.id, work.id])
      assert carried == expected
      assert read_threads(ctx, reader) == expected

      # A read of the workspace thread joins it and its writer's read threads.
      other = running!(ctx, workspace!(ctx, "Elsewhere"))

      assert {:ok, %{messages: read, read_threads: joined}} =
               in_turn(ctx, other, %{"action" => "events", "thread" => work.id})

      assert "[aqua]\nfares rise on Monday" in Enum.map(read, & &1.content)
      assert joined == Enum.sort([news.id, work.id])
      assert read_threads(ctx, other) == joined
    end

    test "a holder a takeover replaced, a forged lineage and a chain with no turn read nothing",
         %{ctx: ctx, thread: daily} do
      say!(ctx, daily, "a private plan")
      turn = running!(ctx, daily)

      stale = %{"fence" => turn.fence - 1, "action" => "search", "q" => "private"}

      assert {:error, {:conflict, _}} = in_turn(ctx, turn, stale)

      assert {:error, :not_in_a_turn} =
               in_turn(ctx, %{turn | id: "turn_forged"}, %{
                 "action" => "search",
                 "q" => "private"
               })

      assert {:error, :not_in_a_turn} =
               call(Sanctum.Context.enter_guest(ctx), %{"action" => "search", "q" => "private"})

      assert {:error, :not_in_a_turn} =
               call(Sanctum.Context.enter_guest(ctx), %{
                 "action" => "events",
                 "thread" => daily.id
               })

      assert read_threads(ctx, turn) == []
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "today always names the daily thread's date" do
      refute is_nil(Prima.Operation.example_answer(operation("today"), "thread", :least).day)
    end

    defp held(action, entry, result),
      do: Prima.Test.Answers.assert_answer(Tool, "thread", action, entry, result)

    defp operation(action), do: Enum.find(Tool.definition().operations, &(&1.action == action))

    # Every description a schema carries, at any depth: never a property's
    # name, which is no description.
    defp descriptions(%{} = schema) do
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)
    end

    defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
    defp descriptions(_value), do: []

    # A person of their own, working in their own filled athanor, whose
    # sends start turns that stop with the test.
    defp person_ctx(ctx) do
      {ctx, user} = Sanctum.TestContext.person!(ctx)
      ctx = %{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id}
      Sanctum.TestContext.ready!(ctx.athanor_id)
      Cyfr.Test.Sandbox.stop_work_on_exit()
      ctx
    end

    # A caller shown one action of thread learns of no other from the
    # words of its answers.
    test "a view of one action names no other action in an answer's description" do
      tool = Tool.definition()
      actions = Enum.map(tool.operations, & &1.action)

      named =
        for action <- actions,
            view = Prima.Operation.restrict(tool, [action]),
            words =
              [Map.get(view, :output_schema)]
              |> descriptions()
              |> Enum.join(" ")
              |> String.downcase()
              |> String.split(~r/[^a-z_]+/),
            others = Enum.filter(actions -- [action], &(&1 in words)),
            others != [],
            into: %{},
            do: {action, others}

      assert named == %{}
    end

    test "the person's own actions answer their entries", %{ctx: ctx} do
      ctx = person_ctx(ctx)
      actor = Sanctum.Context.actor(ctx)

      today = held("today", "thread", call(ctx, %{"action" => "today"}))
      held("list", "threads", call(ctx, %{"action" => "list"}))
      held("get", "thread", call(ctx, %{"action" => "get", "thread" => today.id}))

      message_id = Prima.UUID7.generate_id("msg")

      %{attachments: [ref]} =
        held("attach", "attached", attach(ctx, today, message_id, "bytes"))

      held(
        "send",
        "accepted",
        call(ctx, %{
          "action" => "send",
          "thread" => today.id,
          "message" => "with a file",
          "id" => message_id,
          "attachments" => [ref]
        })
      )

      unsent = Prima.UUID7.generate_id("msg")
      {:ok, _} = attach(ctx, today, unsent, "unsent")
      held("discard", "discarded", discard(ctx, today, unsent))

      events = call(ctx, %{"action" => "events", "thread" => today.id})
      held("events", "messages", events)
      results = call(ctx, %{"action" => "search", "q" => "with a file"})
      held("search", "results", results)

      assert {[], []} ==
               {Prima.Operation.read_threads(
                  operation("events"),
                  Sanctum.Context.actor(ctx),
                  events
                ),
                Prima.Operation.read_threads(
                  operation("search"),
                  Sanctum.Context.actor(ctx),
                  results
                )}

      held("search", "results", call(ctx, %{"action" => "search", "q" => "with a file"}))

      moon = workspace!(ctx, "Moon report")
      say!(ctx, moon, "the moon tonight")
      held("search", "results", call(ctx, %{"action" => "search", "q" => "moon tonight"}))

      held(
        "tags",
        "thread",
        call(ctx, %{"action" => "tags", "thread" => moon.id, "tags" => ["moon"]})
      )

      held("archive", "archived", call(ctx, %{"action" => "archive", "thread" => moon.id}))

      {:ok, past} = Arca.Test.Days.thread(actor)
      say!(ctx, past, "bye")

      %{threads: threads, readers: readers, working: working} =
        held("deletion", "deletion", call(ctx, %{"action" => "deletion", "thread" => past.id}))

      held(
        "delete",
        "deleted",
        call(
          ctx,
          deleting(
            past.id,
            Enum.map(threads, & &1.id),
            Enum.map(readers, & &1.id),
            Enum.map(working, & &1.id)
          )
        )
      )
    end

    test "a stop answers that it stopped", %{ctx: ctx} do
      ctx = person_ctx(ctx)
      {:ok, today} = Aqua.Day.current(ctx)
      held("stop", "stopped", call(ctx, %{"action" => "stop", "thread" => today.id}))
    end

    test "a thread is started afresh by a person alone, at the session it was offered for, " <>
           "with no work open",
         %{ctx: ctx} do
      person = person_ctx(ctx)
      {:ok, thread} = Aqua.Day.current(person)

      worked_on!(
        thread,
        program_row!(person, "mine", Opus.Programs.Definition.brain("openai-codex"))
      )

      args = %{"action" => "start_afresh", "thread" => thread.id, "generation" => 0}

      key = %{person | auth_method: :api_key}

      assert {:error, %Prima.Refusal{stage: :admission}} =
               Sanctum.Gate.call_external("thread", key, args)

      assert call(person, %{args | "generation" => 1}) ==
               {:error,
                {:conflict, "This thread has gone on since, so there is nothing to start afresh."}}

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(person, thread.id, %{
          message: %{author: person.user_id, sent_by: "person", content: "working"},
          turn: %{agent: "aqua", requested_by: person.user_id, model: "scripted-small"}
        })

      # The work stands paused, so it is open until the stop and no loop
      # runs it: a loop the stop kills mid-query would take this test's one
      # shared connection with it.
      {:ok, turn} =
        Aqua.Tape.start_turn(person, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(person.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      {:ok, %{status: "paused"}} = Aqua.Tape.pause_recovered(person, turn, "Paused.")

      assert call(person, args) ==
               {:error,
                {:conflict, "Work is running in this thread. Stop it first, then start afresh."}}

      {:ok, _} = call(person, %{"action" => "stop", "thread" => turn.thread_id})
      held("start_afresh", "afresh", call(person, args))
      assert {:ok, %{session: nil, generation: 1}} = Aqua.Tape.brain(person, thread.id)
    end

    # A program's question is its person's to answer: a key, a turn or a
    # schedule calls nothing here, and what a form carries is kept by no
    # record of the call.
    test "a program's question is answered by its person alone, and no record keeps a form's " <>
           "values",
         %{ctx: ctx} do
      person = person_ctx(ctx)
      {:ok, thread} = Aqua.Day.current(person)

      args = %{
        "action" => "reply",
        "thread" => thread.id,
        "question" => "msg_none",
        "choice" => "a"
      }

      assert {:error, %Prima.Refusal{stage: :admission}} =
               Sanctum.Gate.call_external("thread", %{person | auth_method: :api_key}, args)

      assert call(person, args) == {:error, {:not_found, "question", "msg_none"}}

      assert call(person, Map.merge(args, %{"decline" => true})) ==
               {:error,
                {:invalid_argument, "An answer is one choice, a form's values, or a decline."}}

      form = Jason.encode!(%{"token" => "tok-secret-4f2"})
      logged = Sanctum.Catalog.logged_input("thread", Map.merge(args, %{"form" => form}))
      refute inspect(logged) =~ "tok-secret-4f2"
      assert logged["form"] == %{"not_kept_bytes" => byte_size(form)}
    end

    test "a crew member's thread, archived, answers it retired", %{ctx: ctx, thread: room} do
      {:ok, planner} = Threads.crew_thread(Sanctum.Context.actor(ctx), room.id, "planner")
      held("archive", "retired", call(ctx, %{"action" => "archive", "thread" => planner.id}))
    end

    test "a paste aloud answers its lines", %{ctx: ctx} do
      test_path = Path.join(System.tmp_dir!(), "thread_tool_answers_#{:rand.uniform(1_000_000)}")
      on_exit(fn -> File.rm_rf!(test_path) end)
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

      {ctx, user} = Sanctum.TestContext.person!(ctx)
      ctx = %{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id}
      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
      {:ok, shared} = Sanctum.SharedThreads.create(Instances.a(), ctx.user_id, "Trip")
      mine = mine!(ctx, thread, "hi", nil)

      held("aloud", "pasted", call(ctx, pasting(thread, shared, [mine], "pst_answers")))
    end

    test "a turn's post, read and search answer their entries, naming the threads they carry",
         %{ctx: ctx, thread: daily} do
      actor = Sanctum.Context.actor(ctx)
      work = workspace!(ctx, "Fares")
      say!(ctx, work, "fares rise on Monday")
      turn = running!(ctx, daily)

      held("post", "posted", post(ctx, turn, %{"text" => "The moon tonight."}))

      read = in_turn(ctx, turn, %{"action" => "events", "thread" => work.id})
      %{read_threads: joined} = held("events", "turn_messages", read)
      assert joined != []
      assert Prima.Operation.read_threads(operation("events"), actor, read) == joined

      found = in_turn(ctx, turn, %{"action" => "search", "q" => "fares rise"})
      %{read_threads: carried} = held("search", "turn_results", found)
      assert carried != []
      assert Prima.Operation.read_threads(operation("search"), actor, found) == carried
    end

    # A receipt reads only what its entry requires: handed the least
    # answer, the card says what was done.
    # Each card shows the counts its least answer gives, and keeps them.
    test "the receipts of a paste and a delete read their least answers", %{ctx: ctx} do
      paste = Prima.Operation.example_answer(operation("aloud"), "pasted", :least)
      delete = Prima.Operation.example_answer(operation("delete"), "deleted", :least)
      assert %{said_aloud: 1, already_there: 1} = paste
      assert %{deleted: [_], readers: [], stopped: [], not_stopped: []} = delete

      assert {:ok,
              %{
                details: %{"pasted" => "1 line", "already there" => "1 line"},
                kept: %{said_aloud: 1}
              }} = Tool.described_aloud(ctx, %{}, paste)

      assert {:ok,
              %{
                details: %{
                  "deleted" => "1 thread",
                  "readers" => "0 threads",
                  "stopped" => "0 turns"
                },
                kept: %{deleted: [_], readers: [], stopped: [], not_stopped: []}
              }} = Tool.described_delete(ctx, %{}, delete)
    end
  end

  defp empty_dir?(ctx, thread, {name, :dir}) do
    case Arca.list_typed(Sanctum.Context.actor(ctx), ["threads", thread.id, name]) do
      {:ok, []} -> true
      {:error, :not_found} -> true
      _ -> false
    end
  end
end
