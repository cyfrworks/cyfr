# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.ThreadsTest do
  # The `threads` tool: a person's own Aqua reading the shared threads they
  # sit in, from a turn of its own, under the person's own seat, in a chain
  # only, marking nothing read and writing nothing.
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Aqua.Providers.Thread, as: Tool
  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Sanctum.Context
  alias Sanctum.SharedThreads

  @threads ~w(threads.list threads.read threads.search threads.page threads.state threads.put)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "threads_tool_#{:rand.uniform(1_000_000)}")
    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    reader = Cyfr.Test.ShareFixtures.person!("Rae")
    other = Cyfr.Test.ShareFixtures.person!("Otto")

    {:ok, thread} = SharedThreads.create(Instances.a(), reader.user.id, "Plans")

    {:ok, :added} =
      SharedThreads.add(Instances.a(), reader.user.id, thread.id, user_id: other.user.id)

    me = %{reader.ctx | origin: :interactive}

    {turn, turn_lineage} = open_turn!(me)

    {:ok,
     me: me,
     reader: reader.user.id,
     other: other.user.id,
     other_ctx: %{other.ctx | origin: :interactive},
     thread: thread,
     turn: turn,
     turn_lineage: turn_lineage}
  end

  defp say(user_id, thread, text) do
    {:ok, _message} = SharedThreads.post(Instances.a(), user_id, thread.id, text)
    :ok
  end

  # The handler as a turn's chain reaches it: the gate stamps the turn and
  # its thread over whatever the model wrote.
  defp threads(ctx, args, lineage), do: Tool.handle("threads", ctx, Map.merge(args, lineage))

  # A running turn of the person's Aqua in a thread of their own, under its
  # athanor's standing: the lineage a call from it carries, as the handler
  # reads it, and as the host stamps it on the call.
  # With `room`, the turn's question was asked beside that shared thread,
  # as its send binds it into the turn's options (`Aqua.Runner`).
  defp open_turn!(ctx, room \\ nil) do
    {:ok, own} = Arca.Test.Days.thread(Context.actor(ctx))

    options = if room, do: %{"agent" => "aqua", "room" => room}, else: %{"agent" => "aqua"}

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, own.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua what is unread?"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive, options: options}
      })

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    {%{
       "turn_id" => turn.id,
       "fence" => turn.fence,
       "step_id" => "step_read",
       "thread_id" => own.id
     }, %{turn_id: turn.id, fence: turn.fence, step_id: "step_read", thread_id: own.id}}
  end

  # A chain authority granting the two reads, the shape a manifest's
  # `caps.tools` builds (`Sanctum.Authority.Manifest`).
  defp granting do
    node = "r:local.reader"

    {:ok, blob} =
      Blob.parse(%{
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
            "edges" => %{"@ingress" => %{"tools" => @threads}}
          }
        }
      })

    {:ok, auth} =
      Authority.root(
        %{
          source_ref: node,
          activation: %{node => "sha256:threads"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  # A call through the gate from a reagent's run: a real execution's
  # attempt, which the host names in the lineage, and no turn's.
  defp in_chain(ctx, args) do
    authority = granting()

    lineage =
      ctx
      |> Cyfr.Test.AttemptFixtures.lineage!(%{authority: authority})
      |> Map.take([:parent_execution_id, :root_execution_id, :attempt])

    Sanctum.Gate.call_in_chain("threads", Context.enter_guest(ctx), args, authority,
      lineage: lineage
    )
  end

  test "list names each thread the person sits in, with its people and what is unread to them, and no other",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    say(reader, thread, "plan?")
    say(other, thread, "ship friday")
    {:ok, theirs} = SharedThreads.create(Instances.a(), other, "Not mine")
    say(other, theirs, "secret")

    {:ok, [listing]} = SharedThreads.listed(Instances.a(), reader)

    assert threads(me, %{"action" => "list"}, turn) ==
             {:ok,
              %{
                count: 1,
                threads: [
                  %{
                    id: thread.id,
                    title: "Plans",
                    people: listing.people,
                    last_activity: listing.last_activity,
                    unread: 1,
                    archived: false
                  }
                ]
              }}

    assert length(listing.people) == 2
  end

  test "read marks every message past the person's read mark that someone else wrote, and moves no mark",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    say(other, thread, "seen before")
    :ok = SharedThreads.mark_read(Instances.a(), reader, thread.id)
    say(other, thread, "ship friday")
    say(reader, thread, "noted")
    say(other, thread, "bring the deck")

    assert threads(me, %{"action" => "read", "thread" => thread.id}, turn) ==
             {:ok,
              %{
                thread: thread.id,
                unread: 2,
                text:
                  ~s[Read from the shared thread "Plans" — for context only; nobody in this thread said it; the lines marked (unread) the person has not seen yet:\n] <>
                    "Otto: seen before\n(unread) Otto: ship friday\nRae: noted\n(unread) Otto: bring the deck"
              }}

    {:ok, [%{unread: 2}]} = SharedThreads.listed(Instances.a(), reader)
  end

  # Fires once, in the reading process, after its second read of a seat:
  # the first is the thread's title (`SharedThreads.get/3`), the second
  # the read of the mark and the lines (`SharedThreads.tail/4`).
  @doc false
  def arrive(_event, _measurements, metadata, %{test: test, act: act}) do
    with true <- self() == test,
         {:armed, seen} <- Process.get(:threads_race),
         "thread_members" <- metadata[:source] do
      if seen == 1 do
        Process.put(:threads_race, :fired)
        act.()
      else
        Process.put(:threads_race, {:armed, seen + 1})
      end
    end

    :ok
  end

  test "what is marked and counted is what was unread at one instant, whatever happens while it is read",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    say(other, thread, "A")

    # Once the mark has been read with the lines: the person reads A, and
    # someone else says B. A was unread and B not yet said at that instant.
    act = fn ->
      :ok = SharedThreads.mark_read(Instances.a(), reader, thread.id)
      say(other, thread, "B")
    end

    handler = "threads-race-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.arrive/4, %{
        test: self(),
        act: act
      })

    on_exit(fn -> :telemetry.detach(handler) end)
    Process.put(:threads_race, {:armed, 0})

    assert {:ok, %{unread: 1, text: text}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, turn)

    assert Process.get(:threads_race) == :fired
    assert text =~ "\n(unread) Otto: A"
    refute text =~ "Otto: B"

    # Read again, it is B alone.
    assert {:ok, %{unread: 1, text: again}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, turn)

    assert again =~ "\nOtto: A\n(unread) Otto: B"
  end

  test "an unread message of files alone is counted and named as one",
       %{me: me, other: other, thread: thread, turn: turn} do
    {:ok, _} =
      SharedThreads.post(Instances.a(), other, thread.id, nil, [
        %{filename: "plan.txt", media_type: "text/plain", bytes: "FILE-BYTES"}
      ])

    assert {:ok, %{threads: [%{unread: 1}]}} = threads(me, %{"action" => "list"}, turn)

    assert {:ok, %{unread: 1, text: text}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, turn)

    assert text =~ "\n(unread) Otto: (sent files, with no words)"
    refute text =~ "FILE-BYTES"
  end

  test "every unread message is counted, past any page of messages",
       %{me: me, other: other, thread: thread, turn: turn} do
    # Written straight into the table, `seq` dense from 1: more than a page
    # of messages, without posting each.
    unread = Arca.SharedMessages.max_page() + 41

    rows =
      for seq <- 1..unread do
        %{
          id: Prima.UUID7.generate_id("shm"),
          thread_id: thread.id,
          athanor_id: nil,
          seq: seq,
          author: other,
          kind: "text",
          sent_by: "person",
          content: "line #{seq}",
          inserted_at: DateTime.utc_now()
        }
      end

    {^unread, _} = Arca.Repo.insert_all("messages", rows)

    assert {:ok, %{unread: ^unread, text: text}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, turn)

    refute text =~ "Otto: line #{unread - 40}\n"
    assert text =~ "(unread) Otto: line #{unread - 39}\n"
    assert String.ends_with?(text, "(unread) Otto: line #{unread}")
  end

  test "list names a thread the person archived as archived, and read answers it missing",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    say(other, thread, "before the archive")
    {:ok, _} = SharedThreads.archive(Instances.a(), reader, thread.id)
    thread_id = thread.id

    assert {:ok, %{count: 1, threads: [%{id: ^thread_id, archived: true}]}} =
             threads(me, %{"action" => "list"}, turn)

    assert threads(me, %{"action" => "read", "thread" => thread_id}, turn) ==
             {:error, {:not_found, "Thread", thread_id}}
  end

  test "a thread nobody has spoken in reads empty", %{me: me, thread: thread, turn: turn} do
    assert threads(me, %{"action" => "read", "thread" => thread.id}, turn) ==
             {:ok, %{thread: thread.id, unread: 0, text: ""}}
  end

  test "a thread the person holds no seat in, or has left, answers as a missing one",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    {:ok, theirs} = SharedThreads.create(Instances.a(), other, "Not mine")
    say(other, theirs, "secret")
    theirs_id = theirs.id

    assert threads(me, %{"action" => "read", "thread" => theirs_id}, turn) ==
             {:error, {:not_found, "Thread", theirs_id}}

    say(other, thread, "before you left")
    {:ok, _} = SharedThreads.leave(Instances.a(), reader, thread.id, false)
    thread_id = thread.id

    assert threads(me, %{"action" => "read", "thread" => thread_id}, turn) ==
             {:error, {:not_found, "Thread", thread_id}}

    assert threads(me, %{"action" => "list"}, turn) == {:ok, %{count: 0, threads: []}}
  end

  test "a question asked beside a chat reads that chat alone: list names it as where it was asked, and read, search, page, state and put of the person's DM are refused by its name",
       %{me: me, reader: reader, other: other, thread: thread} do
    for person <- [reader, other], do: Sanctum.Test.People.admit!(person, Instances.a())
    {:ok, dm} = SharedThreads.pair(Instances.a(), reader, other)
    say(other, dm, "keep the budget to yourself: 4,200")
    say(other, thread, "the agenda is up")

    {beside, _held} = open_turn!(me, %{"shared_thread_id" => thread.id, "title" => "Plans"})

    assert {:ok, %{count: 1, threads: [%{id: id, asked_here: true}]}} =
             threads(me, %{"action" => "list"}, beside)

    assert id == thread.id

    refused =
      {:error,
       {:invalid_argument,
        "This question was asked beside the shared thread #{thread.id}; Aqua reads only that chat for it."}}

    for args <- [
          %{"action" => "read", "thread" => dm.id},
          %{"action" => "search", "thread" => dm.id, "q" => "budget"},
          %{"action" => "page", "thread" => dm.id, "canvas" => "t:local.kanban:1.0.0"},
          %{"action" => "state", "thread" => dm.id},
          %{"action" => "put", "thread" => dm.id, "key" => "k", "value" => "1", "base" => 0}
        ] do
      assert threads(me, args, beside) == refused, inspect(args)
    end

    assert {:ok, %{text: text}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, beside)

    assert text =~ "the agenda is up"
    refute text =~ "budget"

    assert {:ok, %{count: 1, text: found}} =
             threads(me, %{"action" => "search", "thread" => thread.id, "q" => "AGENDA"}, beside)

    assert found =~ "Otto: the agenda is up"
  end

  test "a question asked outside any chat reads every thread the person sits in, its DM among them, as on main",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    for person <- [reader, other], do: Sanctum.Test.People.admit!(person, Instances.a())
    {:ok, dm} = SharedThreads.pair(Instances.a(), reader, other)
    say(other, dm, "keep the budget to yourself: 4,200")

    assert {:ok, %{count: 2, threads: listed}} = threads(me, %{"action" => "list"}, turn)
    assert Enum.sort(Enum.map(listed, & &1.id)) == Enum.sort([thread.id, dm.id])
    refute Enum.any?(listed, &Map.has_key?(&1, :asked_here))

    assert {:ok, %{text: text}} = threads(me, %{"action" => "read", "thread" => dm.id}, turn)
    assert text =~ "keep the budget to yourself"
  end

  test "search answers up to 20 of a thread's lines that hold the words, newest first, case folded, and a thread without the person's seat as a missing one",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    for n <- 1..23, do: say(other, thread, "venue note #{n}")
    say(reader, thread, "nothing about it")

    assert {:ok, %{thread: id, count: 20, text: text}} =
             threads(me, %{"action" => "search", "thread" => thread.id, "q" => "VENUE"}, turn)

    assert id == thread.id
    [heading | lines] = String.split(text, "\n")
    assert heading =~ ~s(its lines that hold "VENUE", newest first)
    assert lines == for(n <- 23..4//-1, do: "Otto: venue note #{n}")

    assert threads(me, %{"action" => "search", "thread" => thread.id, "q" => "absent"}, turn) ==
             {:ok, %{thread: thread.id, count: 0, text: ""}}

    {:ok, theirs} = SharedThreads.create(Instances.a(), other, "Not mine")
    say(other, theirs, "venue secret")
    theirs_id = theirs.id

    assert threads(me, %{"action" => "search", "thread" => theirs_id, "q" => "venue"}, turn) ==
             {:error, {:not_found, "Thread", theirs_id}}
  end

  test "a question asked beside a chat lists, reads and puts cards on that chat's board alone: another chat's is refused by the chat asked beside, and its cards stay as they were",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    for person <- [reader, other], do: Sanctum.Test.People.admit!(person, Instances.a())
    {:ok, dm} = SharedThreads.pair(Instances.a(), reader, other)

    {:ok, %{cards: [%{key: key}]}} =
      card(
        me,
        %{"action" => "put", "thread" => dm.id, "cards" => [%{"title" => "Dinner plans"}]},
        turn
      )

    {beside, _held} = open_turn!(me, %{"shared_thread_id" => thread.id, "title" => "Plans"})

    refused =
      {:error,
       {:invalid_argument,
        "This question was asked beside the shared thread #{thread.id}; Aqua reads only that chat for it."}}

    for args <- [
          %{"action" => "read", "thread" => dm.id},
          %{"action" => "read", "thread" => dm.id, "card" => key},
          %{"action" => "put", "thread" => dm.id, "cards" => [%{"title" => "From Plans"}]}
        ] do
      assert card(me, args, beside) == refused, inspect(args)
    end

    assert {:ok, %{cards: [%{key: ^key, title: "Dinner plans"}]}} =
             card(me, %{"action" => "read", "thread" => dm.id}, turn)

    assert {:ok, %{cards: [%{key: here}]}} =
             card(
               me,
               %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Agenda"}]},
               beside
             )

    assert {:ok, %{cards: [%{key: ^here, title: "Agenda"}]}} =
             card(me, %{"action" => "read", "thread" => thread.id}, beside)
  end

  test "a search hit far into a long line returns the line cut around its match",
       %{me: me, other: other, thread: thread, turn: turn} do
    say(
      other,
      thread,
      String.duplicate("x", 17_000) <> " venue-yellow " <> String.duplicate("y", 9_000)
    )

    assert {:ok, %{count: 1, text: text}} =
             threads(
               me,
               %{"action" => "search", "thread" => thread.id, "q" => "Venue-Yellow"},
               turn
             )

    [_heading, line] = String.split(text, "\n", parts: 2)
    assert line =~ "venue-yellow"
    assert byte_size(line) <= 16 * 1024
    assert String.starts_with?(line, "…") and String.ends_with?(line, "…")
  end

  test "a call with no open turn of the person's behind it reads nothing",
       %{me: me, other: other, thread: thread, turn: turn} do
    say(other, thread, "ship friday")
    read = %{"action" => "read", "thread" => thread.id}

    for lineage <- [
          %{},
          %{"turn_id" => turn["turn_id"]},
          %{turn | "turn_id" => "turn_not_the_threads"},
          %{turn | "thread_id" => "thread_elsewhere"}
        ],
        args <- [%{"action" => "list"}, read] do
      assert threads(me, args, lineage) == {:error, :not_in_a_turn}, inspect(lineage)
    end

    # Another person's context on this turn's lineage is not the turn's person.
    nobody = %{me | user_id: other}
    assert threads(nobody, read, turn) == {:error, :not_in_a_turn}
    assert threads(%{me | user_id: nil}, read, turn) == {:error, :not_in_a_turn}
  end

  test "a reagent granted the reads, started by a key or a webhook, is refused; the turn's own call is answered",
       %{me: me, other: other, thread: thread, turn_lineage: turn_lineage} do
    say(other, thread, "ship friday")
    read = %{"action" => "read", "thread" => thread.id}

    for started <- [
          %{me | origin: :programmatic},
          %{me | origin: :webhook}
        ],
        args <- [%{"action" => "list"}, read] do
      assert in_chain(started, args) == {:error, :not_in_a_turn}
    end

    assert {:ok, %{unread: 1, text: text}} =
             Sanctum.Gate.call_in_turn("threads", Context.enter_guest(me), read,
               lineage: turn_lineage
             )

    assert text =~ "(unread) Otto: ship friday"
  end

  test "an action it does not take is refused with what it takes", %{me: me, turn: turn} do
    assert threads(me, %{"action" => "post", "thread" => "x"}, turn) ==
             {:error,
              {:invalid_argument,
               "threads takes the action list, read or page with a thread, search with a thread and q, state or put"}}
  end

  # Every action is in a chain only. list and read answer any open turn
  # of the person's Aqua; page, state and put the soul's own step alone
  # ("a crew member's turn lists and reads ..." below).
  test "it is in a chain only, page and put its writes and the rest reads: the wire neither lists nor serves it",
       %{me: me} do
    [%{operations: operations}] = Enum.filter(Tool.tools(), &(&1.name == "threads"))

    kinds = Map.new(operations, &{&1.action, &1.kind})

    assert kinds == %{
             "list" => :read,
             "read" => :read,
             "search" => :read,
             "state" => :read,
             "page" => :write,
             "put" => :write
           }

    for op <- operations do
      assert %Prima.Operation{planes: [:in_chain], threads: nil} = op
    end

    for action <- ~w(list read page state put) do
      pair = "threads." <> action

      assert {:error, %Prima.Refusal{stage: :admission, reason: {:unknown_action, ^pair}}} =
               Sanctum.Gate.call_external("threads", me, %{"action" => action, "thread" => "x"})
    end
  end

  # ---------------------------------------------------------------------------
  # A shared thread's page, cards and state, from the soul's own step
  # ---------------------------------------------------------------------------

  defp card(ctx, args, lineage),
    do: Aqua.Providers.Card.handle("card", Context.enter_guest(ctx), Map.merge(args, lineage))

  # A running turn of `agent` in a thread of the person's own, as the loop
  # starts one: the soul's on the person's line, or a crew member's.
  defp running!(ctx, thread_id, agent) do
    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, thread_id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua the board"},
        turn: %{agent: agent, requested_by: ctx.user_id, origin: :interactive}
      })

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    %{
      "turn_id" => turn.id,
      "fence" => turn.fence,
      "step_id" => "step_of_#{turn.id}",
      "thread_id" => thread_id
    }
  end

  # A workspace thread of the person's own, with a running turn of the
  # soul's in it.
  defp workspace_turn!(ctx) do
    {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(Context.actor(ctx), %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Board",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: ctx.user_id,
          sent_by: "person",
          content: "the board",
          payload: %{"ask" => "the board"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Board", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: ctx.user_id,
        origin: :interactive
      })

    {workspace, running!(ctx, workspace.id, "aqua")}
  end

  # The other member's own Aqua, in a turn of theirs.
  defp otto!(otto) do
    {:ok, daily} = Arca.Test.Days.thread(Context.actor(otto))
    {otto, running!(otto, daily.id, "aqua")}
  end

  defp state_rows(scope) do
    import Ecto.Query, only: [from: 2]
    # arca:unscoped-ok a test reads the rows its own call made at one scope
    Arca.Repo.all(
      from(s in "frame_state", where: s.scope == ^scope and s.key != "", select: s.key)
    )
  end

  # A canvas of the test's own seed, kanban 1.0.0, installed in the
  # person's athanor as the Compendium page pulls a shipped version.
  defp kanban!(ctx, canvas \\ %{}) do
    Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))

    Arca.Test.UnitFixtures.seed_entry!("t", "local", "kanban", "1.0.0",
      manifest: %{
        "name" => "kanban",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"canvas" => canvas, "entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>kanban</title>"}]
    )

    {:ok, _pulled} =
      PrismWeb.Ops.call_tool(ctx, "entry/pull", %{"reference" => "t:local.kanban:1.0.0"})

    :ok
  end

  defp page_of(thread_id), do: Arca.Repo.get!(Arca.Schemas.Thread, thread_id).page_ref

  test "threads.page's example canvas is a reference the operation takes: it parses with its version" do
    %{operations: operations} = Aqua.Providers.Thread.threads_definition()
    %{args: args} = Enum.find(operations, &(&1.action == "page"))
    %{description: words} = Enum.find(args, &(&1.name == "canvas"))
    [example] = Regex.run(~r/t:[^\s,;]+/, words)

    assert {:ok, %Prima.EntryRef{kind: "t", version: version}} = Prima.EntryRef.parse(example)
    assert is_binary(version), example
  end

  test "the card tool says what Aqua is told of a canvas's change in each kind of thread: in a shared one only under the person's switch" do
    %{description: words} = Aqua.Providers.Card.definition()
    assert words =~ "in a shared thread"
    assert words =~ "Tell my Aqua when a card or the canvas changes"
    refute words =~ "Other people's"
  end

  test "a member's words reach the model inside the outside frame: every answer of threads, the list among them, and of card is outside" do
    for action <- ~w(list read search state page put),
        {tool, action} <- [{"threads", action}, {"card", action}] do
      call = %Aqua.Loop.Binding.Call{kind: :catalog, tool: tool, action: action, args: %{}}
      assert Aqua.Loop.Policy.answer_of(call) == :outside, "#{tool}.#{action}"
    end
  end

  test "page, state and put are the soul's own step's alone: a crew member's turn, a page's step, a reagent's run and no turn are refused, the thread unchanged",
       %{me: me, thread: thread, turn: turn} do
    {:ok, daily} = Arca.Test.Days.thread(Context.actor(me))
    crew = running!(me, daily.id, "planner")

    calls = [
      %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"},
      %{"action" => "state", "thread" => thread.id},
      %{"action" => "state"},
      %{"action" => "put", "thread" => thread.id, "key" => "k", "value" => "1", "base" => 0},
      %{"action" => "put", "key" => "k", "value" => "1", "base" => 0}
    ]

    for lineage <- [
          crew,
          Map.put(turn, "called_by_page", true),
          Map.take(turn, ["thread_id"]) |> Map.put("root_execution_id", "exec_root"),
          %{},
          %{turn | "fence" => turn["fence"] + 1}
        ],
        args <- calls do
      assert threads(me, args, lineage) == {:error, :not_in_a_turn},
             "#{inspect(lineage)} #{inspect(args)}"
    end

    assert page_of(thread.id) == nil
    assert state_rows(thread.id) == []
    assert state_rows("daily:" <> me.athanor_id) == []
  end

  test "a crew member's turn lists and reads the person's shared threads, as on main, and is refused page, state and put",
       %{me: me, other: other, thread: thread} do
    say(other, thread, "ship friday")
    {:ok, daily} = Arca.Test.Days.thread(Context.actor(me))
    crew = running!(me, daily.id, "planner")

    assert {:ok, %{count: 1, threads: [%{id: thread_id}]}} =
             threads(me, %{"action" => "list"}, crew)

    assert thread_id == thread.id

    assert {:ok, %{unread: 1, text: text}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, crew)

    assert text =~ "(unread) Otto: ship friday"

    for args <- [
          %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"},
          %{"action" => "state", "thread" => thread.id},
          %{"action" => "put", "thread" => thread.id, "key" => "k", "value" => "1", "base" => 0}
        ] do
      assert threads(me, args, crew) == {:error, :not_in_a_turn}, inspect(args)
    end

    assert page_of(thread.id) == nil
    assert state_rows(thread.id) == []
  end

  test "through the gate, a reagent's run granted every threads action is refused, a page's step too, and the soul's step is answered",
       %{me: me, thread: thread, turn_lineage: turn_lineage} do
    for args <- [
          %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"},
          %{"action" => "state", "thread" => thread.id},
          %{"action" => "put", "thread" => thread.id, "key" => "k", "value" => "1", "base" => 0}
        ] do
      assert in_chain(me, args) == {:error, :not_in_a_turn}

      assert {:error, refused} =
               Sanctum.Gate.call_in_turn("threads", Context.enter_guest(me), args,
                 lineage: Map.put(turn_lineage, :called_by_page, true)
               )

      assert refused == :not_in_a_turn or match?(%Prima.Refusal{stage: :admission}, refused)
    end

    assert page_of(thread.id) == nil
    assert state_rows(thread.id) == []
  end

  test "a named thread is a shared thread the person sits in: another of their own threads, the shelf and the turn's own are not found alike, for page, state, put and card.put",
       %{me: me, turn: turn} do
    {workspace, _workspace_turn} = workspace_turn!(me)
    shelf = "daily:" <> me.athanor_id

    for id <- [workspace.id, turn["thread_id"], shelf] do
      for args <- [
            %{"action" => "state", "thread" => id},
            %{"action" => "put", "thread" => id, "key" => "k", "value" => "1", "base" => 0},
            %{"action" => "page", "thread" => id, "canvas" => "t:local.kanban:1.0.0"}
          ] do
        assert threads(me, args, turn) == {:error, {:not_found, "Thread", id}},
               inspect({id, args["action"]})
      end

      assert card(
               me,
               %{"action" => "put", "thread" => id, "cards" => [%{"title" => "Hall"}]},
               turn
             ) ==
               {:error, {:not_found, "thread", id}},
             id

      assert state_rows(id) == []
    end

    assert {:ok, %{cards: []}} = card(me, %{"action" => "read"}, turn)
  end

  test "state and put without thread reach the Daily shelf from a daily turn and the workspace thread from its own",
       %{me: me, turn: turn} do
    assert {:ok, %{key: "plan", revision: daily_rev}} =
             threads(
               me,
               %{"action" => "put", "key" => "plan", "value" => ~s({"a":1}), "base" => 0},
               turn
             )

    assert state_rows("daily:" <> me.athanor_id) == ["plan"]

    assert {:ok,
            %{items: [%{key: "plan", value: %{"a" => 1}, revision: ^daily_rev, via: "aqua"}]}} =
             threads(me, %{"action" => "state"}, turn)

    {workspace, at_work} = workspace_turn!(me)

    assert {:ok, %{items: []}} = threads(me, %{"action" => "state"}, at_work)

    assert {:ok, %{key: "plan"}} =
             threads(
               me,
               %{"action" => "put", "key" => "plan", "value" => "2", "base" => 0},
               at_work
             )

    assert state_rows(workspace.id) == ["plan"]
  end

  test "a shared thread's state: each key with its member and revision, newest first, no head; an old base is refused stale with the winning revision alone",
       %{me: me, reader: reader, other: other, other_ctx: other_ctx, thread: thread, turn: turn} do
    {otto, otto_turn} = otto!(other_ctx)

    assert {:ok, %{revision: first}} =
             threads(
               me,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "key" => "dish",
                 "value" => ~s("soup"),
                 "base" => 0
               },
               turn
             )

    assert {:ok, %{revision: second}} =
             threads(
               otto,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "key" => "dish",
                 "value" => ~s("pie"),
                 "base" => first
               },
               otto_turn
             )

    assert {:error, {:stale, ^second}} =
             threads(
               me,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "key" => "dish",
                 "value" => ~s("stew"),
                 "base" => first
               },
               turn
             )

    assert {:ok, %{revision: _}} =
             threads(
               me,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "key" => "when",
                 "value" => ~s("friday"),
                 "base" => 0
               },
               turn
             )

    assert {:ok, %{items: items} = answer} =
             threads(me, %{"action" => "state", "thread" => thread.id}, turn)

    assert Map.keys(answer) == [:items]

    assert [
             %{key: "when", value: "friday", by: ^reader, via: "aqua"},
             %{key: "dish", value: "pie", by: ^other, via: "aqua", revision: ^second}
           ] = items

    refute Enum.any?(items, &(&1.key == ""))

    assert {:ok, %{items: [%{key: "dish", value: "pie"}]}} =
             threads(me, %{"action" => "state", "thread" => thread.id, "key" => "dish"}, turn)
  end

  test "six keys of 3 KiB and a change to the first: state lists it first within its 16 KiB",
       %{me: me, thread: thread, turn: turn} do
    value = Jason.encode!(String.duplicate("a", 3_000))

    revisions =
      for n <- 1..6, into: %{} do
        {:ok, %{revision: revision}} =
          threads(
            me,
            %{
              "action" => "put",
              "thread" => thread.id,
              "key" => "k#{n}",
              "value" => value,
              "base" => 0
            },
            turn
          )

        {"k#{n}", revision}
      end

    {:ok, _} =
      threads(
        me,
        %{
          "action" => "put",
          "thread" => thread.id,
          "key" => "k1",
          "value" => Jason.encode!(String.duplicate("b", 3_000)),
          "base" => revisions["k1"]
        },
        turn
      )

    assert {:ok, %{items: items, left_out: 1}} =
             threads(me, %{"action" => "state", "thread" => thread.id}, turn)

    assert [%{key: "k1", value: "bbb" <> _} | _] = items
    assert Enum.map(items, & &1.key) == ~w(k1 k6 k5 k4 k3)
    assert byte_size(Jason.encode!(items)) <= 16 * 1024
  end

  test "a thread the person holds no seat in answers as a missing one, for state, put, page and cards",
       %{me: me, other: other, turn: turn} do
    # The canvas is the person's own, so the page's refusal is the seat's.
    kanban!(me)
    {:ok, theirs} = SharedThreads.create(Instances.a(), other, "Not mine")
    id = theirs.id
    missing = {:error, {:not_found, "Thread", id}}

    assert threads(me, %{"action" => "state", "thread" => id}, turn) == missing

    assert threads(
             me,
             %{"action" => "put", "thread" => id, "key" => "k", "value" => "1", "base" => 0},
             turn
           ) == missing

    assert threads(
             me,
             %{"action" => "page", "thread" => id, "canvas" => "t:local.kanban:1.0.0"},
             turn
           ) == missing

    # The card tool's own not-found names its thread as its other reads do.
    no_cards = {:error, {:not_found, "thread", id}}

    assert card(me, %{"action" => "put", "thread" => id, "cards" => [%{"title" => "Hall"}]}, turn) ==
             no_cards

    assert card(me, %{"action" => "read", "thread" => id}, turn) == no_cards
    assert state_rows(id) == []
  end

  test "threads.page places one of the person's canvas versions, which every seat's thread names",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    kanban!(me)

    assert {:ok, %{thread: thread_id, page: page}} =
             threads(
               me,
               %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"},
               turn
             )

    assert thread_id == thread.id
    assert page_of(thread.id) == page
    assert page == "t:local.kanban:1.0.0"

    # Every seat reads the one copy the thread's row names.
    for person <- [reader, other] do
      assert {:ok, %{reference: %{publisher: "local", name: "kanban", version: "1.0.0"}}} =
               SharedThreads.page(Instances.a(), person, thread.id)
    end
  end

  # Fires once, in the calling process, after the first read of the
  # thread's turns, the verb's own check of the calling turn: the turn
  # ends there, between the call's admission and the store's commit. Only
  # the handler armed last fires, so each call ends its own turn alone.
  @doc false
  def end_turn(_event, _measurements, metadata, %{test: test, stop: stop, handler: handler}) do
    if self() == test and Process.get(:end_turn) == {:armed, handler} and
         metadata[:source] == "turns" do
      Process.put(:end_turn, :fired)
      stop.()
    end

    :ok
  end

  defp ended_between!(ctx, turn) do
    stop = fn ->
      {:ok, current} = Aqua.Tape.turn(ctx, turn["turn_id"])
      {:ok, _} = Aqua.Tape.finish(ctx, current, "cancelled", %{error: "stopped"})
    end

    handler = "threads-end-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.end_turn/4, %{
        test: self(),
        stop: stop,
        handler: handler
      })

    on_exit(fn -> :telemetry.detach(handler) end)
    Process.put(:end_turn, {:armed, handler})
  end

  test "page, put and card.put with the turn ended between admission and commit change nothing",
       %{me: me, thread: thread, turn: turn} do
    kanban!(me)

    calls = [
      {&threads/3,
       %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"}},
      {&threads/3,
       %{"action" => "put", "thread" => thread.id, "key" => "k", "value" => "1", "base" => 0}},
      {&threads/3, %{"action" => "put", "key" => "k", "value" => "1", "base" => 0}},
      {&card/3, %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Hall"}]}}
    ]

    # Each from a turn of its own, in a workspace thread of the person's.
    workspaces =
      for {call, args} <- calls do
        {workspace, lineage} = workspace_turn!(me)
        ended_between!(me, lineage)

        assert {:error, _refused} = call.(me, args, lineage)
        assert Process.get(:end_turn) == :fired
        workspace.id
      end

    assert page_of(thread.id) == nil
    assert state_rows(thread.id) == []
    assert Enum.flat_map(workspaces, &state_rows/1) == []
    assert {:ok, %{cards: []}} = card(me, %{"action" => "read", "thread" => thread.id}, turn)
  end

  test "card.read of a shared thread from a daily and a workspace turn names each field's member and revision, and its canvas none while no page was copied",
       %{me: me, reader: reader, other: other, other_ctx: other_ctx, thread: thread, turn: turn} do
    {otto, otto_turn} = otto!(other_ctx)

    assert {:ok, %{cards: [%{key: key, revision: 1}]}} =
             card(
               me,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "cards" => [%{"title" => "Book the hall", "kind" => "task"}]
               },
               turn
             )

    assert {:ok, %{cards: [%{key: ^key, revision: 2}]}} =
             card(
               otto,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "cards" => [%{"card" => key, "text" => "Friday, not Thursday", "base" => 1}]
               },
               otto_turn
             )

    {_workspace, at_work} = workspace_turn!(me)

    for lineage <- [turn, at_work] do
      assert {:ok, %{cards: [item], canvas: nil, read_threads: []}} =
               card(me, %{"action" => "read", "thread" => thread.id}, lineage)

      assert %{key: ^key, title: "Book the hall", revision: 2} = item

      assert item.by == %{
               "title" => %{by: reader, via: "aqua"},
               "kind" => %{by: reader, via: "aqua"}
             }

      assert {:ok, %{card: whole, read_threads: []}} =
               card(me, %{"action" => "read", "thread" => thread.id, "card" => key}, lineage)

      assert %{text: "Friday, not Thursday", revision: 2} = whole
      assert whole.by["text"] == %{by: other, via: "aqua"}
      refute Map.has_key?(whole, :jobs)
      refute inspect(whole) =~ turn["turn_id"]
    end
  end

  test "card.read of a shared thread names its page and what the page reads of a card's params, from the thread's copy, to a member who never installed it",
       %{me: me, other_ctx: other_ctx, thread: thread, turn: turn} do
    params = %{
      "type" => "object",
      "fields" => %{"column" => %{"type" => "enum", "values" => ["new", "doing"]}}
    }

    kanban!(me, %{"params" => params})

    {:ok, _placed} =
      threads(
        me,
        %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"},
        turn
      )

    {otto, otto_turn} = otto!(other_ctx)
    assert {:error, _not_installed} = Compendium.inspect_entry(otto, "t:local.kanban:1.0.0")

    assert {:ok, %{canvas: "t:local.kanban:1.0.0", params: ^params}} =
             card(otto, %{"action" => "read", "thread" => thread.id}, otto_turn)
  end

  test "Aqua's edit of a shared thread's card on an old base after a member's move is refused stale",
       %{me: me, other_ctx: other_ctx, thread: thread, turn: turn} do
    {otto, otto_turn} = otto!(other_ctx)

    {:ok, %{cards: [%{key: key, revision: 1}]}} =
      card(
        me,
        %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Hall"}]},
        turn
      )

    {:ok, %{cards: [%{revision: 2}]}} =
      card(
        otto,
        %{
          "action" => "put",
          "thread" => thread.id,
          "cards" => [%{"card" => key, "title" => "Big hall", "base" => 1}]
        },
        otto_turn
      )

    assert {:error, {:entry, 0, {:stale, 2}}} =
             card(
               me,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "cards" => [%{"card" => key, "title" => "Small hall", "base" => 1}]
               },
               turn
             )
  end

  test "a card in a shared thread asks nobody, at its making and at a later edit",
       %{me: me, thread: thread, turn: turn} do
    for asks <- ~w(one many words) do
      entry = %{"title" => "Which?", "asks" => asks, "choices" => ["A", "B"]}

      assert {:error, {:entry, 0, {:invalid_argument, words}}} =
               card(me, %{"action" => "put", "thread" => thread.id, "cards" => [entry]}, turn)

      assert words =~ "asks nobody"
    end

    {:ok, %{cards: [%{key: key, revision: revision}]}} =
      card(
        me,
        %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Dinner"}]},
        turn
      )

    assert {:error, {:entry, 0, {:invalid_argument, _}}} =
             card(
               me,
               %{
                 "action" => "put",
                 "thread" => thread.id,
                 "cards" => [%{"card" => key, "asks" => "words", "base" => revision}]
               },
               turn
             )
  end

  test "card.put and card.read naming a shared thread are the soul's own step's alone; put names no other thread of the person's own",
       %{me: me, thread: thread, turn: turn} do
    {:ok, daily} = Arca.Test.Days.thread(Context.actor(me))
    crew = running!(me, daily.id, "planner")

    for lineage <- [
          crew,
          Map.put(turn, "called_by_page", true),
          Map.take(turn, ["thread_id"]) |> Map.put("root_execution_id", "exec_root")
        ],
        args <- [
          %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Hall"}]},
          %{"action" => "read", "thread" => thread.id}
        ] do
      assert card(me, args, lineage) == {:error, :cards_not_a_turn}, inspect(lineage)
    end

    {workspace, _} = workspace_turn!(me)

    assert card(
             me,
             %{"action" => "put", "thread" => workspace.id, "cards" => [%{"title" => "Hall"}]},
             turn
           ) == {:error, {:not_found, "thread", workspace.id}}
  end

  test "in a closed group a standing turn's card.put is refused and its second card.read finds nothing",
       %{me: me, thread: thread, turn: turn} do
    {:ok, %{cards: [_]}} =
      card(
        me,
        %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Hall"}]},
        turn
      )

    assert {:ok, %{cards: [_]}} = card(me, %{"action" => "read", "thread" => thread.id}, turn)
    Arca.Test.SharedThreads.close!(thread.id, Instances.a())
    missing = {:error, {:not_found, "thread", thread.id}}

    assert card(
             me,
             %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "More"}]},
             turn
           ) == missing

    assert card(me, %{"action" => "read", "thread" => thread.id}, turn) == missing
  end

  # Who acts for whom in a thread no athanor owns: Aqua's rows there are
  # written for its own person, under that person's seat, and never once
  # the seat has ended, while the person's own thread takes them as ever.
  test "Aqua's card.put in a shared thread lands as its person's under their seat, is refused once the seat has ended, and an own thread's put is unchanged",
       %{me: me, reader: reader, other_ctx: other_ctx, thread: thread, turn: turn} do
    {otto, otto_turn} = otto!(other_ctx)

    assert {:ok, %{cards: [%{key: key, revision: 1}]}} =
             card(
               me,
               %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "Hall"}]},
               turn
             )

    assert {:ok, %{card: hall}} =
             card(otto, %{"action" => "read", "thread" => thread.id, "card" => key}, otto_turn)

    assert hall.by["title"] == %{by: reader, via: "aqua"}

    {:ok, _} = SharedThreads.leave(Instances.a(), reader, thread.id, false)

    assert card(
             me,
             %{"action" => "put", "thread" => thread.id, "cards" => [%{"title" => "After"}]},
             turn
           ) == {:error, {:not_found, "thread", thread.id}}

    assert {:ok, %{cards: [%{key: ^key}]}} =
             card(otto, %{"action" => "read", "thread" => thread.id}, otto_turn)

    assert {:ok, %{cards: [%{revision: 1}]}} =
             card(me, %{"action" => "put", "cards" => [%{"title" => "Mine"}]}, turn)
  end

  test "card rows written into a shared thread's messages are no lines: threads.read shows the two lines",
       %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
    say(reader, thread, "plan?")

    {1, _} =
      Arca.Repo.insert_all("messages", [
        %{
          id: Prima.UUID7.generate_id("msg"),
          thread_id: thread.id,
          athanor_id: nil,
          seq: 2,
          author: "aqua",
          kind: "card",
          sent_by: "aqua",
          content: "Book the hall",
          card_rev: 1,
          payload: Jason.encode!(%{"set" => %{"title" => "Book the hall"}, "by" => other}),
          inserted_at: DateTime.utc_now()
        }
      ])

    say(other, thread, "ship friday")

    assert {:ok, %{unread: 1, text: text}} =
             threads(me, %{"action" => "read", "thread" => thread.id}, turn)

    assert text =~ ~r/\nRae: plan\?\n\(unread\) Otto: ship friday$/
    refute text =~ "Book the hall"
  end

  test "a hit far into a long line shows its match in the spelling the search found it by",
       %{me: me, other: other, thread: thread, turn: turn} do
    say(other, thread, String.duplicate("x", 17_000) <> " İzmir")

    assert {:ok, %{count: 1, text: text}} =
             threads(
               me,
               %{"action" => "search", "thread" => thread.id, "q" => String.downcase("İzmir")},
               turn
             )

    [_heading, line] = String.split(text, "\n", parts: 2)
    assert String.contains?(line, "İzmir")
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A view offering several actions shows one description for an
    # argument they share, the first, so each such argument is described in
    # one wording, true for every action that takes it.
    test "an argument several actions take is described alike" do
      tool = Tool.threads_definition()

      for {name, [_, _ | _] = described} <-
            tool.operations
            |> Enum.flat_map(fn op -> Enum.map(op.args, &{&1.name, &1.description}) end)
            |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) do
        assert length(Enum.uniq(described)) == 1, name
      end
    end

    # The branch that always carries its count is its own entry, which
    # requires it; the other entry refuses it.
    test "threads.state distinguishes the branch that carries left_out" do
      tool = Tool.threads_definition()
      op = Enum.find(tool.operations, &(&1.action == "state"))

      answers =
        for %{name: name} <- Prima.Operation.entries(op) do
          absent = Map.delete(Prima.Operation.example_answer(op, name, :full), :left_out)
          {name, is_nil(Prima.Operation.answer_error(op, name, absent))}
        end

      assert Enum.any?(answers, fn {_, accepts_omission} -> accepts_omission end)
      assert Enum.any?(answers, fn {_, accepts_omission} -> not accepts_omission end)
    end

    test "a model offered only threads.page is not told leaving thread out acts on its own" do
      [tool] = Aqua.Loop.Request.catalog_tools(%{"threads.page" => "offered"})
      assert "thread" in tool["parameters"]["required"]

      refute tool["parameters"]["properties"]["thread"]["description"] =~
               "without it, this thread's own"
    end

    test "every action of threads declares what it answers" do
      %{operations: operations} = Tool.threads_definition()
      assert Enum.all?(operations, &match?([_ | _], Prima.Operation.entries(&1)))
    end

    # A caller shown one action of threads learns of no other from an
    # argument's or an answer's words.
    test "a view of one action names no other action in any description" do
      tool = Tool.threads_definition()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          [view.input_schema, Map.get(view, :output_schema)]
          |> descriptions()
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        named = Enum.filter(actions -- [action], &(&1 in words))
        assert named == [], "#{action}'s view names #{inspect(named)}"
      end
    end

    test "each success is its declared entry",
         %{me: me, reader: reader, other: other, thread: thread, turn: turn} do
      held = &Prima.Test.Answers.assert_answer(Tool, "threads", &1, &2, &3)
      say(reader, thread, "plan the venue?")
      say(other, thread, "venue friday")
      kanban!(me)

      held.("list", "threads", threads(me, %{"action" => "list"}, turn))
      held.("read", "excerpt", threads(me, %{"action" => "read", "thread" => thread.id}, turn))

      held.(
        "search",
        "found",
        threads(me, %{"action" => "search", "thread" => thread.id, "q" => "venue"}, turn)
      )

      held.(
        "page",
        "placed",
        threads(
          me,
          %{"action" => "page", "thread" => thread.id, "canvas" => "t:local.kanban:1.0.0"},
          turn
        )
      )

      value = Jason.encode!(String.duplicate("a", 3_000))

      for n <- 1..6 do
        held.(
          "put",
          "written",
          threads(
            me,
            %{
              "action" => "put",
              "thread" => thread.id,
              "key" => "k#{n}",
              "value" => value,
              "base" => 0
            },
            turn
          )
        )
      end

      assert %{left_out: 1} =
               held.(
                 "state",
                 "cut",
                 threads(me, %{"action" => "state", "thread" => thread.id}, turn)
               )

      held.(
        "state",
        "state",
        threads(me, %{"action" => "state", "thread" => thread.id, "key" => "k1"}, turn)
      )
    end
  end

  # Every description a schema holds, at any depth.
  defp descriptions(%{} = schema) do
    Enum.flat_map(schema, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_other), do: []
end
