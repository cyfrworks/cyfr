# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.OneStoreFenceTest do
  @moduledoc """
  The fence between the two sides of the one store. `threads` and
  `messages` hold a person's own threads, rows of their athanor, and the
  shared threads people talk in, rows of no athanor. The athanor side
  (`Arca.ThreadStorage`, `Arca.TurnStorage`, `Arca.Cards`,
  `Arca.ThreadArrangements`, `Arca.BrowserTabs`) reaches a row only by the actor's athanor;
  the seat side (`Arca.SharedThreads`, `Arca.SharedThreadMembers`,
  `Arca.SharedMessages`, `Arca.Shares`) only by a person's seat in a
  thread of no athanor. Each side answers an id of the other, or another
  athanor's, as an id it may not see, in the operation's own answer,
  with nothing written.

  Two people, each with a daily and a workspace thread of their own
  athanor and a line in each, a shared thread both sit in and one only
  the second sits in, each with a line. The writers' cases fail without
  the fence; the others are guards that fail if a statement drops its
  athanor's condition, its seat or its null.
  """

  # Every case writes its people's threads, and a sandbox write holds
  # SQLite's one write lock until the case ends.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{
    BrowserTabs,
    Cards,
    SharedMessages,
    SharedThreadMembers,
    SharedThreads,
    Shares,
    ThreadArrangements,
    TurnStorage
  }

  alias Arca.Schemas.{Athanor, Message, Thread, Turn, TurnStep}
  alias Arca.ThreadStorage, as: Threads

  # The tables a function of either side writes: each case reads them
  # whole before and after a refused call and finds them unchanged.
  @written ~w(threads messages turns turn_steps thread_members shares outbox_records consumer_receipts)

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    ann = person()
    bob = person()
    a = person_actor("ath_a", ann)
    b = person_actor("ath_b", bob)

    {:ok, joined} = SharedThreads.create(server(), %{title: "Family", created_by: bob})

    {:ok, _seat} =
      SharedThreadMembers.seat(server(), joined.id, Arca.Test.People.admit!(ann), bob)

    {:ok, never} = SharedThreads.create(server(), %{title: "Bob's own", created_by: bob})

    {:ok,
     ann: ann,
     bob: bob,
     a: a,
     b: b,
     mine: own!(a),
     theirs: own!(b),
     joined: %{thread: joined, line: line!(joined, bob, "bring the cake")},
     never: %{thread: never, line: line!(never, bob, "a word for nobody")}}
  end

  # ---- fixtures ------------------------------------------------------------

  defp server, do: Arca.Test.Actor.platform()
  defp person, do: Prima.UUID7.generate_id(Prima.PersonId.prefix())

  defp person_actor(athanor_id, user_id) do
    Arca.Test.Actor.athanor!(athanor_id)
    Arca.Test.Actor.local(athanor_id: athanor_id, user_id: user_id)
  end

  # A person's own threads: a daily with their line in it and Aqua's
  # answer, which they have not read, and a workspace thread opened from
  # it with its opening, each as the row it is.
  defp own!(%Prima.Actor{} = actor) do
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, said} =
      Threads.append(actor, daily.id, %{
        author: actor.user_id,
        sent_by: "person",
        content: "write the moon report"
      })

    {:ok, _answered} =
      Threads.append(actor, daily.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "I will open a workspace thread for it."
      })

    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: said.id,
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    [opening | _] = Threads.messages(actor, workspace.id)

    %{
      daily: Arca.Repo.get!(Thread, daily.id),
      daily_line: said,
      workspace: Arca.Repo.get!(Thread, workspace.id),
      workspace_line: opening
    }
  end

  defp line!(thread, author, content) do
    {:ok, line} = SharedMessages.append(server(), thread.id, %{author: author, content: content})
    line
  end

  # Every row of the tables either side writes, as plain rows in order.
  defp stored do
    Map.new(@written, fn table ->
      %{rows: rows} = Arca.Repo.query!("SELECT * FROM #{table}")
      {table, Enum.sort(rows)}
    end)
  end

  # `fun`'s answer, after asserting it wrote nothing.
  defp unwritten(fun) do
    before = stored()
    answer = fun.()
    assert stored() == before, "a refused call wrote rows"
    answer
  end

  # `fun` inside a transaction of its own, as an in-transaction writer's
  # caller runs it: its answer, the transaction's.
  defp in_transaction(fun), do: Arca.Repo.transaction(fun)

  # ---- (iv) the writers ----------------------------------------------------

  describe "the athanor side's writers" do
    test "append/3 refuses another athanor's thread and a shared thread with nothing written",
         %{a: a, theirs: theirs, joined: joined, never: never} do
      line = %{author: a.user_id, sent_by: "person", content: "Aqua, delete the notes"}

      for id <- [theirs.daily.id, theirs.workspace.id, joined.thread.id, never.thread.id] do
        assert {:error, :not_found} = unwritten(fn -> Threads.append(a, id, line) end), id
      end
    end

    test "insert_message!/4 refuses another athanor's thread and a shared thread, " <>
           "rolling its caller's transaction back with nothing written",
         %{a: a, theirs: theirs, joined: joined, never: never} do
      row = %{author: "aqua", sent_by: "aqua", content: "noted"}

      handed = [
        theirs.daily,
        theirs.workspace,
        Arca.Repo.get!(Thread, joined.thread.id),
        Arca.Repo.get!(Thread, never.thread.id),
        # The caller's struct is not the thread: one that claims the
        # actor's athanor is read again by its id.
        %{theirs.daily | athanor_id: a.athanor_id},
        %{Arca.Repo.get!(Thread, joined.thread.id) | athanor_id: a.athanor_id}
      ]

      for thread <- handed do
        assert {:error, :not_found} =
                 unwritten(fn ->
                   in_transaction(fn -> Threads.insert_message!(a, thread, row) end)
                 end),
               thread.id
      end
    end

    test "an ordinary line lands through append/3, and an own thread's card row and crew row " <>
           "through insert_message!/4",
         %{a: a, mine: mine} do
      assert {:ok, %{seq: seq, athanor_id: "ath_a"}} =
               Threads.append(a, mine.daily.id, %{
                 author: a.user_id,
                 sent_by: "person",
                 content: "and the sun one"
               })

      card_id = Prima.UUID7.generate_id("msg")

      assert {:ok, %{card_id: ^card_id, card_rev: 1, seq: card_seq}} =
               in_transaction(fn ->
                 Threads.insert_message!(
                   a,
                   mine.workspace,
                   %{
                     id: card_id,
                     kind: "card",
                     author: "aqua",
                     sent_by: "aqua",
                     card_id: card_id
                   },
                   1
                 )
               end)

      assert {:ok, %{author: "planner", seq: crew_seq}} =
               in_transaction(fn ->
                 Threads.insert_message!(a, mine.daily, %{
                   author: "planner",
                   sent_by: "planner",
                   content: "the plan"
                 })
               end)

      assert crew_seq == seq + 1
      assert card_seq > 1
      assert {:ok, %{id: ^card_id}} = Threads.get_message(a, card_id)
    end

    test "a turn naming a shared thread is refused by the composite key",
         %{a: a, joined: joined, mine: mine} do
      turn = fn thread_id ->
        %Turn{
          id: Prima.UUID7.generate_id("turn"),
          athanor_id: a.athanor_id,
          thread_id: thread_id,
          status: "accepted",
          accepted_at: DateTime.utc_now(),
          fence: 1,
          origin: "interactive"
        }
      end

      for id <- [joined.thread.id] do
        unwritten(fn ->
          assert_raise Ecto.ConstraintError, fn ->
            in_transaction(fn -> Arca.Repo.insert!(turn.(id)) end)
          end
        end)
      end

      assert {:ok, %Turn{}} = in_transaction(fn -> Arca.Repo.insert!(turn.(mine.daily.id)) end)
    end
  end

  # ---- (ii-a) the athanor side's thread and message functions --------------

  # Each call answers every one of `ids` with `refused` and writes
  # nothing; on Ann's own `own` it answers otherwise or writes, so the
  # athanor's condition is what refuses, not the other arguments.
  defp ii_a_fenced(calls, ids) do
    for {label, own, refused, call} <- calls do
      for id <- ids do
        answer = unwritten(fn -> call.(id) end)
        assert answer == refused, "#{label} answered #{inspect(answer)} for #{ii_a_name(id)}"
      end

      before = stored()
      answer = call.(own)

      assert answer != refused or stored() != before,
             "#{label} answered Ann's own #{ii_a_name(own)} as refused: #{inspect(answer)}"
    end
  end

  defp ii_a_name(%{id: id}), do: id
  defp ii_a_name(id), do: id

  # A crew member's thread under each person's daily thread.
  defp ii_a_crews!(%{a: a, b: b, mine: mine, theirs: theirs}) do
    {:ok, ann} = Threads.crew_thread(a, mine.daily.id, "planner")
    {:ok, bob} = Threads.crew_thread(b, theirs.daily.id, "planner")
    {ann, bob}
  end

  # The threads Ann may not see: Bob's daily, workspace and crew threads,
  # the shared thread she never joined and the one she sits in.
  defp ii_a_ids(ctx, bob_crew),
    do: [
      ctx.theirs.daily.id,
      ctx.theirs.workspace.id,
      bob_crew.id,
      ctx.never.thread.id,
      ctx.joined.thread.id
    ]

  defp ii_a_set!(id, fields),
    do: {1, _} = Arca.Repo.update_all(from(t in Thread, where: t.id == ^id), set: fields)

  defp ii_a_row(id), do: Arca.Repo.get!(Thread, id)
  defp ii_a_turn, do: Prima.UUID7.generate_id("turn")

  # Every message id of a thread, read as the fixture's own.
  defp ii_a_rows(%Thread{id: id}),
    do: Arca.Repo.all(from(m in Message, where: m.thread_id == ^id, select: m.id))

  # A program row of the actor's athanor keeping its folder: one whose
  # stored sessions owe a removal when forgotten.
  defp ii_a_program!(actor) do
    {:ok, row} =
      Arca.ProgramStorage.insert(actor, %{
        cap: 0,
        name: "claude-code-ii-a",
        talk: "brain",
        home: "kept",
        command: "cyfr-claude-code claude",
        env: %{}
      })

    row
  end

  # The thread `id` keeping a brain session stored with `row`, as it then
  # stands.
  defp ii_a_keep!(id, row) do
    ii_a_set!(id,
      brain_session: "session-#{id}",
      brain_progress: Jason.encode!(%{"row" => row.id, "epoch" => row.epoch})
    )

    ii_a_row(id)
  end

  defp ii_a_saved(%Thread{} = thread),
    do: %{
      thread_id: thread.id,
      session: thread.brain_session || "none",
      generation: thread.brain_generation
    }

  # A card of Aqua's in `thread`, under a turn of its own that then ends.
  defp ii_a_card!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "a plan"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, [%{id: card}]} =
      Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => "Plan"}]})

    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    card
  end

  describe "the athanor side answers another's ids as ones it may not see: " <>
             "ThreadStorage, ThreadArrangements, BrowserTabs, Cards" do
    test "ThreadStorage's functions of a thread by its id", %{a: a, b: b} = ctx do
      {ann_crew, bob_crew} = ii_a_crews!(ctx)

      # Bob's threads as a call would find them were the athanor's
      # condition gone: a request waiting, a line under the client id the
      # calls name, each room held by a turn and archived, his crew thread
      # free for a claim, and the shared threads closed.
      request = %{
        author: "aqua",
        sent_by: "aqua",
        addressee: "planner",
        status: "pending",
        content: "plan the moon"
      }

      {:ok, _} = Threads.append(b, ctx.theirs.workspace.id, request)
      {:ok, _} = Threads.append(a, ctx.mine.workspace.id, request)

      lines = [ctx.theirs.daily_line, ctx.theirs.workspace_line, ctx.never.line, ctx.joined.line]

      {5, _} =
        Arca.Repo.update_all(
          from(m in Message, where: m.id in ^Enum.map([ctx.mine.daily_line | lines], & &1.id)),
          set: [client_id: "ii-a"]
        )

      for id <- [ctx.theirs.daily.id, ctx.theirs.workspace.id],
          do: ii_a_set!(id, active_turn_id: "turn_held_#{id}")

      for id <-
            [ctx.theirs.daily.id, ctx.theirs.workspace.id] ++
              [ctx.never.thread.id, ctx.joined.thread.id],
          do: ii_a_set!(id, archived_at: DateTime.utc_now())

      daily = ctx.mine.daily.id
      workspace = ctx.mine.workspace.id
      holder = &(ii_a_row(&1).active_turn_id || "turn_none")

      ii_a_fenced(
        [
          {"get/2", daily, {:error, :not_found}, &Threads.get(a, &1)},
          {"mark_read/3", daily, {:error, :not_found}, &Threads.mark_read(a, &1, 1_000)},
          {"unread/2", daily, {:ok, 0}, &Threads.unread(a, %{id: &1, read_seq: 0})},
          {"update/3", workspace, {:error, :not_found},
           &Threads.update(a, &1, %{title: "Taken"})},
          {"change_workspace/3", workspace, {:error, :not_found},
           &Threads.change_workspace(a, &1, %{tags: ["taken"], member: "taken"})},
          {"workspace_member/2", workspace, {:ok, nil}, &Threads.workspace_member(a, &1)},
          {"crew_thread/3", daily, {:error, :not_found}, &Threads.crew_thread(a, &1, "planner")},
          {"children/2", daily, [], &Threads.children(a, &1)},
          {"retire/2", ann_crew.id, {:error, :not_found}, &Threads.retire(a, &1)},
          # Each claim names the sequence its thread reads; each release
          # names the turn that holds its thread.
          {"claim/4", daily, {:error, :not_found},
           &Threads.claim(a, &1, ii_a_turn(), ii_a_row(&1).turn_seq)},
          {"release/3", daily, {:error, :not_held}, &Threads.release(a, &1, holder.(&1))},
          {"take_claim!/3", daily, {:error, :held_elsewhere},
           fn id -> in_transaction(fn -> Threads.take_claim!(a, id, ii_a_turn()) end) end},
          {"release_all!/3", daily, {:ok, {0, nil}},
           fn id -> in_transaction(fn -> Threads.release_all!(a, id, holder.(id)) end) end},
          {"claim_holder/2", daily, {:error, :not_found}, &Threads.claim_holder(a, &1)},
          {"messages/3", daily, [], &Threads.messages(a, &1)},
          {"latest_messages/4", daily, [], &Threads.latest_messages(a, &1, 50)},
          {"get_by_client_id/3", daily, {:error, :not_found},
           &Threads.get_by_client_id(a, &1, "ii-a")},
          {"pending_requests/2", workspace, [], &Threads.pending_requests(a, thread_id: &1)},
          {"lock_threads!/2", daily, {:ok, []},
           fn id -> in_transaction(fn -> Threads.lock_threads!(a, [id]) end) end},
          {"archive/2", daily, {:error, :not_found}, &Threads.archive(a, &1)},
          {"unarchive!/2", daily, {:ok, :ok},
           fn id -> in_transaction(fn -> Threads.unarchive!(a, id) end) end},
          {"deletion/2", workspace, {:error, :not_found}, &Threads.deletion(a, &1)},
          {"delete/4", workspace, {:error, :not_found},
           &Threads.delete(a, &1, %{threads: [&1], readers: [], working: []})}
        ],
        ii_a_ids(ctx, bob_crew)
      )
    end

    test "ThreadStorage's functions of a message by its id", %{a: a} = ctx do
      ii_a_fenced(
        [
          {"get_message/2", ctx.mine.daily_line.id, {:error, :not_found},
           &Threads.get_message(a, &1)},
          {"update_message/3", ctx.mine.daily_line.id, {:error, :not_found},
           &Threads.update_message(a, &1, %{content: "rewritten"})},
          # The message a search's page starts before.
          {"search/3", ctx.mine.daily_line.id, {:error, :not_found},
           &Threads.search(a, "moon", before: &1)}
        ],
        [ctx.theirs.workspace_line.id, ctx.theirs.daily_line.id] ++
          [ctx.never.line.id, ctx.joined.line.id]
      )
    end

    test "name_workspace/4 from the actor's own open turn", %{a: a} = ctx do
      {_ann_crew, bob_crew} = ii_a_crews!(ctx)

      {:ok, %{turn: turn}} =
        TurnStorage.accept_message(a, ctx.mine.daily.id, %{
          message: %{author: a.user_id, sent_by: "person", content: "name it"},
          turn: %{agent: "aqua", requested_by: a.user_id, origin: :interactive}
        })

      ii_a_fenced(
        [
          {"name_workspace/4", ctx.mine.workspace.id, {:error, :not_found},
           &Threads.name_workspace(a, turn.id, &1, %{fence: turn.fence, title: "Taken"})}
        ],
        ii_a_ids(ctx, bob_crew)
      )
    end

    test "ThreadStorage's brain sessions: a program row's on another's threads, " <>
           "and those named by their threads",
         %{a: a} = ctx do
      {_ann_crew, bob_crew} = ii_a_crews!(ctx)
      row = ii_a_program!(a)

      # Bob's threads keep sessions stored with a row of Ann's, so nothing
      # but the athanor's condition keeps them from her. A shared thread
      # keeps none, by the table's CHECK.
      bobs =
        for id <- [ctx.theirs.daily.id, ctx.theirs.workspace.id, bob_crew.id],
            do: ii_a_keep!(id, row)

      shared = [ii_a_row(ctx.never.thread.id), ii_a_row(ctx.joined.thread.id)]

      assert unwritten(fn -> Threads.saved_sessions(a, [row.id]) end) == {:ok, []}
      assert unwritten(fn -> Threads.forget_sessions(a, row.id) end) == {:ok, []}

      own = ii_a_keep!(ctx.mine.workspace.id, row)

      assert Threads.saved_sessions(a, [row.id]) ==
               {:ok, [%{thread_id: own.id, session: own.brain_session, generation: 0}]}

      ii_a_fenced(
        [
          {"owe_forgets!/2", own, {:ok, []},
           fn thread -> in_transaction(fn -> Threads.owe_forgets!(a, [thread]) end) end},
          {"clear_sessions/2", own, {:ok, 0}, &Threads.clear_sessions(a, [ii_a_saved(&1)])}
        ],
        bobs ++ shared
      )

      ii_a_keep!(own.id, row)
      assert {:ok, [%{thread_id: forgotten}]} = Threads.forget_sessions(a, row.id)
      assert forgotten == own.id
    end

    test "ThreadArrangements' read and write of a workspace thread's arrangement",
         %{a: a, b: b} = ctx do
      {_ann_crew, bob_crew} = ii_a_crews!(ctx)
      arrangement = %{postures: %{}, browser: nil, playground: nil}
      assert {:ok, 1} = ThreadArrangements.put(b, ctx.theirs.workspace.id, arrangement, 0)

      # The revision each thread's arrangement stands at, so the write
      # would land wherever the athanor's condition did not refuse it.
      revision = fn id ->
        Jason.decode!(ii_a_row(id).arrangement || ~s({"revision": 0}))["revision"]
      end

      ii_a_fenced(
        [
          {"ThreadArrangements.get/2", ctx.mine.workspace.id, {:error, :not_found},
           &ThreadArrangements.get(a, &1)},
          {"ThreadArrangements.put/4", ctx.mine.workspace.id, {:error, :not_found},
           &ThreadArrangements.put(a, &1, arrangement, revision.(&1))}
        ],
        ii_a_ids(ctx, bob_crew)
      )
    end

    test "BrowserTabs' read and write of what a thread keeps of its browser window",
         %{a: a} = ctx do
      {_ann_crew, bob_crew} = ii_a_crews!(ctx)
      ids = ii_a_ids(ctx, bob_crew)
      bobs = [ctx.theirs.daily.id, ctx.theirs.workspace.id, bob_crew.id]
      kept = %{"tabs" => [%{"url" => "https://example.com/?key=1"}], "front" => 0}

      # A thread that is not the actor's is answered as one that is gone.
      for id <- ids, do: assert(unwritten(fn -> BrowserTabs.put(a, id, kept) end) == :ok)

      :ok = BrowserTabs.put(a, ctx.mine.workspace.id, kept)
      for id <- bobs, do: ii_a_set!(id, browser_tabs: Jason.encode!(kept))

      ii_a_fenced(
        [{"BrowserTabs.get/2", ctx.mine.workspace.id, {:ok, nil}, &BrowserTabs.get(a, &1)}],
        bobs
      )
    end

    test "Cards' functions of a thread, by its id or its row, and of a card by its id",
         %{a: a, b: b, ann: ann} = ctx do
      {_ann_crew, bob_crew} = ii_a_crews!(ctx)
      ids = ii_a_ids(ctx, bob_crew)

      # A card in each person's daily thread, and a post on it in their
      # workspace thread: what a deletion's forget! unlinks.
      mine = ii_a_card!(a, ctx.mine.daily)
      theirs = ii_a_card!(b, ctx.theirs.daily)

      for {actor, thread, card} <- [
            {a, ctx.mine.workspace, mine},
            {b, ctx.theirs.workspace, theirs}
          ] do
        {:ok, _} =
          Threads.append(actor, thread.id, %{
            author: actor.user_id,
            sent_by: "person",
            content: "on the plan",
            card_id: card
          })
      end

      # A dismissal of the card of the thread's own person, from its frame.
      dismiss = fn id ->
        card = if id == ctx.mine.daily.id, do: mine, else: theirs

        Cards.send(a, id, %{
          frame: id,
          canvas: "t:alice.board:1.2.0",
          acts: [%{"card" => card, "act" => "dismiss"}],
          person_id: ann,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(a, id, ann).id
        })
      end

      ii_a_fenced(
        [
          {"Cards.send/3", ctx.mine.daily.id, {:error, :thread_not_found}, dismiss},
          {"Cards.batch/2", ctx.mine.daily.id, {:error, :not_found}, &Cards.batch(a, &1)},
          {"Cards.read/3", ctx.mine.daily.id, {:error, :not_found}, &Cards.read(a, &1)}
        ],
        ids
      )

      ii_a_fenced(
        [
          {"Cards.settle!/3", mine, {:ok, %{}},
           fn id -> in_transaction(fn -> Cards.settle!(a, [id], [id]) end) end}
        ],
        [theirs, ctx.theirs.daily_line.id, ctx.theirs.workspace_line.id] ++
          [ctx.never.line.id, ctx.joined.line.id]
      )

      # Ann's dismissal waits in her daily thread's batch under its
      # record, which the delivery receipts under its claim on her athanor.
      {:ok, [%{row: act}]} = Cards.batch(a, ctx.mine.daily.id)
      {:ok, records} = Arca.Outbox.pending(a, "crew_delivery", "card_send")
      record = Enum.find(records, &(&1.source_id == ctx.mine.daily.id))
      instance = Arca.Test.SuiteBoot.instance()

      {:ok, claim} =
        Arca.JobClaims.claim(instance, "crew_delivery", a.athanor_id, "boot_test", 60_000)

      {:ok, slot} = Arca.ControlPlane.member_slot(instance)

      receipt = %{
        receipt:
          Map.merge(Prima.OutboxRecord.source(record), %{
            consumer: "crew_delivery",
            outcome: "applied"
          }),
        claim: claim,
        slot: slot
      }

      batch = %{rows: [act.id], quiet: 0, person_id: ann, origin: :interactive}

      ii_a_fenced(
        [
          {"Cards.due!/4", ctx.mine.daily, {:error, :receipt_required},
           fn thread -> in_transaction(fn -> Cards.due!(a, thread, batch, receipt) end) end},
          # Every row of the thread named as told by Ann's line.
          {"Cards.carried!/4", ctx.mine.daily, {:ok, :ok},
           fn thread ->
             in_transaction(fn ->
               Cards.carried!(a, thread, ctx.mine.daily_line, %{batch | rows: ii_a_rows(thread)})
             end)
           end}
        ],
        Enum.map(ids, &ii_a_row/1)
      )

      ii_a_fenced(
        [
          {"Cards.forget!/2", ctx.mine.daily.id, {:ok, :ok},
           fn id -> in_transaction(fn -> Cards.forget!(a, [id]) end) end}
        ],
        ids
      )
    end

    test "Cards.note/2 reads no thread: it writes nothing and tells the writer's own athanor alone",
         %{a: a} = ctx do
      {_ann_crew, bob_crew} = ii_a_crews!(ctx)
      ref = make_ref()
      me = self()
      handler = "ii-a-#{inspect(ref)}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :arca, :card, :changed],
          fn _event, _measurements, metadata, _ -> send(me, {ref, metadata}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      ids = ii_a_ids(ctx, bob_crew) ++ [ctx.mine.daily.id]

      for id <- ids do
        assert unwritten(fn -> Cards.note(a, id) end) == :ok
        assert_receive {^ref, %{athanor_id: "ath_a", thread_id: ^id}}
      end

      for id <- ids, do: refute_received({^ref, %{athanor_id: "ath_b", thread_id: ^id}})
    end
  end

  # ---- (ii-b) the athanor side's thread and message functions: TurnStorage -

  @ii_b_grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}
  @ii_b_quiet 60

  # The threads Ann may not see: Bob's daily and workspace thread, the
  # shared thread she never joined and the one she sits in.
  defp ii_b_threads(ctx),
    do: [ctx.theirs.daily.id, ctx.theirs.workspace.id, ctx.never.thread.id, ctx.joined.thread.id]

  # Each one's line, in the same order.
  defp ii_b_lines(ctx),
    do: [
      ctx.theirs.daily_line.id,
      ctx.theirs.workspace_line.id,
      ctx.never.line.id,
      ctx.joined.line.id
    ]

  # A turn of Aqua's accepted on a person's post in `thread_id`.
  defp ii_b_turn!(actor, thread_id, attrs \\ %{}) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(
        actor,
        thread_id,
        Map.merge(
          %{
            message: %{author: actor.user_id, sent_by: "person", content: "go"},
            turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
          },
          attrs
        )
      )

    turn
  end

  # Such a turn started under its athanor's standing, as the loop starts
  # one.
  defp ii_b_running!(actor, thread_id) do
    accepted = ii_b_turn!(actor, thread_id)

    {:ok, turn} =
      TurnStorage.start(actor, accepted.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: accepted.fence
      })

    turn
  end

  # Bob's daily thread at work: a running turn with a tool step, his line
  # a program refused, a request waiting for the planner's answer and a
  # page's call under the client id `ii_b_call`.
  defp ii_b_busy!(%{b: b, theirs: theirs}) do
    turn = ii_b_running!(b, theirs.daily.id)

    {:ok, _tool} =
      TurnStorage.put_step(b, turn.id, %{
        kind: "tool",
        tool: "files",
        action: "read",
        fence: turn.fence
      })

    {:ok, input} =
      TurnStorage.put_step(b, turn.id, %{
        kind: "input",
        purpose: "brain",
        tool: "program",
        action: "post",
        dispatch_state: "dispatched",
        fence: turn.fence
      })

    # The program said it did not write the delivery of Bob's line.
    TurnStep
    |> Arca.Repo.get!(input.id)
    |> Ecto.Changeset.change(dispatch_state: "closed", outcome: "error")
    |> Arca.Repo.update!()

    Message
    |> Arca.Repo.get!(theirs.daily_line.id)
    |> Ecto.Changeset.change(carried_by: input.id)
    |> Arca.Repo.update!()

    {:ok, %{message: request}} =
      TurnStorage.accept_message(b, theirs.daily.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: "planner",
          status: "pending",
          content: "plan the moon report"
        }
      })

    {:ok, _call} =
      TurnStorage.accept_message(b, theirs.daily.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          kind: "page_call",
          client_id: "ii_b_call",
          content: "read the page"
        }
      })

    %{turn: turn, request: request}
  end

  # What `open_workspace/2` takes beside the threads it names.
  defp ii_b_opening(actor) do
    %{
      id: Prima.UUID7.generate_id("thread"),
      title: "Sun report",
      opening: %{
        id: Prima.UUID7.generate_id("msg"),
        author: actor.user_id,
        sent_by: "person",
        content: "write the sun report",
        payload: %{"ask" => "write the sun report"}
      },
      files: fn _thread, _message -> {:ok, []} end,
      person_id: actor.user_id,
      origin: :interactive
    }
  end

  # The server's nudge as the tick sends it.
  defp ii_b_nudge(actor) do
    %{
      message: %{content: "Say where it stands."},
      turn: %{
        agent: "aqua",
        requested_by: actor.user_id,
        origin: :interactive,
        options: %{"agent" => "aqua"}
      },
      work: nil,
      quiet: @ii_b_quiet,
      most: 3
    }
  end

  # The answer each of `ids` takes, by `call` on Ann's actor, after
  # asserting it wrote nothing.
  defp ii_b_answers(ids, call),
    do: Map.new(ids, fn id -> {id, unwritten(fn -> call.(id) end)} end)

  # A few writers keep an id they are handed as a label in the actor's own
  # rows and never read it, so there is no read here to fence:
  # `join_threads/4` and `put_step/3`'s `:threads` (a turn's read
  # threads), `open_workspace/2`'s `opened_from`, `append_turn_row/3`'s
  # `reply_to`, and `report_workspace/4`'s attachments' message ids. A
  # row's `workspace_id` no writer keeps (`Arca.ThreadStorage.append/3`).
  describe "the athanor side answers another's ids as ones it may not see: TurnStorage" do
    test "the reads answer another's thread and a shared thread as none, with nothing written",
         %{a: a, b: b, theirs: theirs} = ctx do
      %{turn: turn} = ii_b_busy!(ctx)
      lineage = &%{"turn_id" => turn.id, "fence" => turn.fence, "thread_id" => &1}
      ids = ii_b_threads(ctx)

      # {name, the call by an actor on a thread id, its answer for a thread
      # it may not see, Bob's thread his own actor's call finds}
      reads = [
        {"stop_ends?/2", &TurnStorage.stop_ends?/2, false, theirs.workspace},
        {"nudge_view/4", &TurnStorage.nudge_view(&1, &2, @ii_b_quiet, 3), {:error, :not_found},
         theirs.workspace},
        {"line_stands/2",
         &TurnStorage.line_stands(&1, %{id: "trn_none", sent_by: "system", thread_id: &2}),
         {:ok, false}, theirs.workspace},
        {"brain/2", &TurnStorage.brain/2, {:error, :thread_not_found}, theirs.daily},
        {"brain_given/2", &TurnStorage.brain_given/2, {:error, :thread_not_found}, theirs.daily},
        {"brain_silence/2", &TurnStorage.brain_silence/2, {:error, :thread_not_found},
         theirs.daily},
        {"thread_steps/3", &TurnStorage.thread_steps(&1, &2), {:ok, []}, theirs.daily},
        {"latest/2", &TurnStorage.latest/2, {:ok, nil}, theirs.daily},
        {"open_turns/2", &TurnStorage.open_turns/2, {:ok, []}, theirs.daily},
        # Bob's running turn, named with the thread its lineage says.
        {"own_turn/3", &TurnStorage.own_turn(&1, &1.user_id, lineage.(&2)), {:error, :not_open},
         theirs.daily},
        {"accepted/3", &TurnStorage.accepted(&1, &2, "ii_b_call"), {:error, :not_found},
         theirs.daily},
        {"end_call/4", &TurnStorage.end_call(&1, &2, "ii_b_call", "gone"), {:ok, nil},
         theirs.daily},
        # A step that is none: the thread is asked first.
        {"commit_events/3",
         &TurnStorage.commit_events(&1, %{thread: &2}, %{
           events: [],
           position: {:step, "stp_none"}
         }), {:error, :thread_not_found}, theirs.daily}
      ]

      for {name, call, none, owned} <- reads do
        assert ii_b_answers(ids, &call.(a, &1)) == Map.new(ids, &{&1, none}), name
        refute call.(b, owned.id) == none, "#{name} finds nothing on its owner's own thread"
      end

      lines = ii_b_lines(ctx)
      assert {:ok, []} = unwritten(fn -> TurnStorage.refused_posts(a, lines) end)
      assert TurnStorage.refused_posts(b, lines) == {:ok, [theirs.daily_line.id]}
    end

    test "the in-transaction helpers answer another's thread and a shared thread as none, " <>
           "with nothing written",
         %{a: a, b: b, theirs: theirs, joined: joined, never: never} = ctx do
      # Bob's workspace thread waits on him with a card; his daily thread
      # is at work.
      opened = ii_b_turn!(b, theirs.workspace.id, %{opening_id: theirs.workspace_line.id})

      {:ok, [_card]} =
        Arca.Cards.put(b, opened.id, %{
          fence: opened.fence,
          cards: [%{"title" => "Which date?", "asks" => "words"}]
        })

      %{turn: busy} = ii_b_busy!(ctx)
      shared = [Arca.Repo.get!(Thread, never.thread.id), Arca.Repo.get!(Thread, joined.thread.id)]
      # The caller's struct is not the thread: a shared thread's that
      # claims an own thread's kind finds nothing of it.
      handed = [theirs.daily, theirs.workspace | Enum.map(shared, &%{&1 | kind: "workspace"})]

      for helper <- [&TurnStorage.card_waits?/2, &TurnStorage.work_remains?/2] do
        for thread <- handed do
          assert {:ok, false} = unwritten(fn -> in_transaction(fn -> helper.(a, thread) end) end)
        end

        for thread <- shared do
          unwritten(fn ->
            assert_raise FunctionClauseError, fn ->
              in_transaction(fn -> helper.(a, thread) end)
            end
          end)
        end

        assert {:ok, true} = in_transaction(fn -> helper.(b, theirs.workspace) end)
      end

      assert {:ok, true} = in_transaction(fn -> TurnStorage.work_remains?(b, theirs.daily) end)

      ids = ii_b_threads(ctx)

      settled = fn id -> in_transaction(fn -> TurnStorage.settle_state!(a, id) end) end

      cancel = fn id ->
        in_transaction(fn -> TurnStorage.cancel_open!(a, id, @ii_b_grant, :reply) end)
      end

      assert ii_b_answers(ids, settled) == Map.new(ids, &{&1, {:error, :thread_not_found}})
      assert ii_b_answers(ids, cancel) == Map.new(ids, &{&1, {:ok, []}})

      assert {:ok, :ok} =
               in_transaction(fn -> TurnStorage.settle_state!(b, theirs.workspace.id) end)

      assert {:ok, [%{turn_id: cancelled}]} =
               in_transaction(fn ->
                 TurnStorage.cancel_open!(b, theirs.daily.id, @ii_b_grant, :reply)
               end)

      assert cancelled == busy.id
    end

    test "accept_message/3 refuses another's thread and a shared thread, and each one's ids " <>
           "it names, with nothing written",
         %{a: a, b: b, mine: mine, theirs: theirs} = ctx do
      %{request: request} = ii_b_busy!(ctx)
      post = &%{author: &1.user_id, sent_by: "person", content: "Aqua, the notes"}
      opens = &%{agent: "aqua", requested_by: &1.user_id, origin: :interactive}
      ids = ii_b_threads(ctx)
      pairs = Enum.zip(ids, ii_b_lines(ctx))

      assert ii_b_answers(
               ids,
               &TurnStorage.accept_message(a, &1, %{message: post.(a), turn: opens.(a)})
             ) ==
               Map.new(ids, &{&1, {:error, :thread_not_found}})

      # A row naming a workspace thread, as earlier releases wrote one on a
      # daily thread: refused whoever's thread it names, Ann's own too.
      report =
        &%{author: "aqua", sent_by: "aqua", kind: "report", content: "done", workspace_id: &1}

      assert ii_b_answers(
               [mine.workspace.id | ids],
               &TurnStorage.accept_message(a, mine.daily.id, %{message: report.(&1)})
             ) ==
               Map.new([mine.workspace.id | ids], &{&1, {:error, :not_addressable}})

      # The opening of Ann's workspace thread a delivery starts the turn of.
      for {_thread, line} <- pairs do
        assert {:error, :not_found} =
                 unwritten(fn ->
                   TurnStorage.accept_message(a, mine.workspace.id, %{
                     message: post.(a),
                     opening_id: line,
                     turn: opens.(a)
                   })
                 end)
      end

      # A crew member's answer to the request it was asked, by the request's
      # thread and id: Bob's waiting request, and each other line.
      answer = %{author: "planner", sent_by: "planner", content: "the plan"}

      for {room, id} <- [{theirs.daily.id, request.id} | tl(pairs)] do
        assert {:error, :request_ended} =
                 unwritten(fn ->
                   TurnStorage.accept_message(a, mine.daily.id, %{
                     message: answer,
                     reply_address: %{asking_thread_id: room, request_id: id}
                   })
                 end)
      end

      # The same calls on their own owner's ids land.
      assert {:ok, %{turn: %{id: _}}} =
               TurnStorage.accept_message(b, theirs.workspace.id, %{
                 message: post.(b),
                 turn: opens.(b)
               })

      assert {:ok, %{turn: %{id: _}}} =
               TurnStorage.accept_message(a, mine.workspace.id, %{
                 message: post.(a),
                 opening_id: mine.workspace_line.id,
                 turn: opens.(a)
               })

      assert {:ok, %{message: %{id: _}}} =
               TurnStorage.accept_message(b, theirs.daily.id, %{
                 message: answer,
                 reply_address: %{asking_thread_id: theirs.daily.id, request_id: request.id}
               })
    end

    test "open_workspace/2, stop_work/3, refuse_opening/4 and nudge/3 refuse another's " <>
           "thread and a shared thread, with nothing written",
         %{a: a, b: b, mine: mine, theirs: theirs} = ctx do
      open = &TurnStorage.open_workspace(&1, Map.merge(ii_b_opening(&1), &2))
      refusal = &%{summary: "It could not start.", person_id: &1.user_id, origin: "interactive"}
      ids = ii_b_threads(ctx)
      no_thread = Map.new(ids, &{&1, {:error, :thread_not_found}})

      assert ii_b_answers(ids, &open.(a, %{daily_id: &1})) ==
               Map.new(ids, &{&1, {:error, :not_found}})

      assert ii_b_answers(ids, &open.(a, %{daily_id: mine.daily.id, workspace_id: &1})) ==
               Map.new(ids, &{&1, {:error, :not_found}})

      assert ii_b_answers(ids, &TurnStorage.stop_work(a, &1, @ii_b_grant)) == no_thread
      assert ii_b_answers(ids, &TurnStorage.nudge(a, &1, ii_b_nudge(a))) == no_thread

      for {thread, line} <- Enum.zip(ids, ii_b_lines(ctx)) do
        assert {:error, :thread_not_found} =
                 unwritten(fn -> TurnStorage.refuse_opening(a, thread, line, refusal.(a)) end)

        assert {:error, :opening_ended} =
                 unwritten(fn ->
                   TurnStorage.refuse_opening(a, mine.workspace.id, line, refusal.(a))
                 end)
      end

      # Bob's same calls find his threads: his workspace thread is not
      # quiet, its opening is refused, a further one opens and his stop
      # ends it.
      assert {:error, :not_quiet} = TurnStorage.nudge(b, theirs.workspace.id, ii_b_nudge(b))

      assert {:ok, _refused} =
               TurnStorage.refuse_opening(
                 b,
                 theirs.workspace.id,
                 theirs.workspace_line.id,
                 refusal.(b)
               )

      assert {:ok, %{workspace: %{id: reopened}}} =
               open.(b, %{daily_id: theirs.daily.id, workspace_id: theirs.workspace.id})

      assert reopened == theirs.workspace.id

      assert {:ok, %{cancelled: [], aborted: []}} =
               TurnStorage.stop_work(b, theirs.workspace.id, @ii_b_grant)

      assert Arca.Repo.get!(Thread, theirs.workspace.id).workspace_state == "stopped"
    end

    test "join_read/3 hands over no row of another's thread or a shared thread and reads " <>
           "none of those threads, with nothing written",
         %{a: a, b: b, mine: mine, theirs: theirs} = ctx do
      %{turn: busy} = ii_b_busy!(ctx)
      turn = ii_b_turn!(a, mine.daily.id)
      said = fn _row -> %{names: [], copies: [], from: [], cites: nil} end

      read = fn actor, turn, rows, threads ->
        TurnStorage.join_read(actor, turn.id, %{
          fence: turn.fence,
          also: said,
          rows: rows,
          read: threads
        })
      end

      # Bob's daily thread has a turn open, which `open` would name.
      assert {:ok, %{rows: [], cited: [], open: [], threads: [], read_threads: []}} =
               unwritten(fn -> read.(a, turn, ii_b_lines(ctx), ii_b_threads(ctx)) end)

      line = mine.daily_line.id
      daily = mine.daily.id
      assert {:ok, %{rows: [%{id: ^line}], threads: [^daily]}} = read.(a, turn, [line], [daily])

      line = theirs.daily_line.id
      daily = theirs.daily.id
      open = [busy.id]

      assert {:ok, %{rows: [%{id: ^line}], open: ^open, threads: [^daily]}} =
               read.(b, busy, [line], [daily])
    end

    # `join_threads/4` keeps the ids it is handed and reads none of them;
    # the turn's read threads are read back by `join_read/3`, as what a
    # row carrying the turn's words depends on, and only threads of the
    # actor's athanor stand there.
    test "ids join_threads/4 kept of another's thread and a shared thread stand nowhere the " <>
           "turn's read threads are read, with nothing written",
         %{a: a, mine: mine} = ctx do
      foreign = ii_b_threads(ctx)
      carried = ii_b_turn!(a, mine.daily.id)
      own = ii_b_turn!(a, mine.daily.id)

      assert :ok = TurnStorage.join_threads(a, carried.id, foreign, %{fence: carried.fence})
      assert :ok = TurnStorage.join_threads(a, own.id, [mine.workspace.id], %{fence: own.fence})

      assert Threads.threads_of(Arca.Repo.get!(Turn, carried.id).read_threads) ==
               Enum.sort(foreign)

      # Ann's daily line, read as carrying a turn's words.
      read = fn from ->
        TurnStorage.join_read(a, own.id, %{
          fence: own.fence,
          also: fn _row -> %{names: [], copies: [], from: [from.id], cites: nil} end,
          rows: [mine.daily_line.id]
        })
      end

      assert {:ok, %{rows: [], read_threads: []}} = unwritten(fn -> read.(carried) end)

      line = mine.daily_line.id
      assert {:ok, %{rows: [%{id: ^line}], read_threads: joined}} = read.(own)
      assert joined == Enum.sort([mine.daily.id, mine.workspace.id])
    end

    test "carry/3 delivers no row of another's thread or a shared thread to an own program " <>
           "turn, with nothing written",
         %{a: a, mine: mine} = ctx do
      # Ann's running turn whose program's start was admitted, as the loop
      # dispatches it.
      turn = ii_b_running!(a, mine.daily.id)

      {:ok, _start} =
        TurnStorage.put_step(a, turn.id, %{
          kind: "tool",
          purpose: "brain",
          tool: "program",
          action: "start",
          idempotency_key: TurnStorage.admission_key(turn.id),
          dispatch_state: "dispatched",
          fence: turn.fence
        })

      carry =
        &TurnStorage.carry(a, turn.id, %{
          fence: turn.fence,
          deliver: &1,
          row_id: &2,
          generation: 0,
          silence_ms: 60_000
        })

      for line <- ii_b_lines(ctx),
          {deliver, none} <- [
            {"post", :not_waiting},
            {"answer", :not_closed},
            {"notice", :not_closed}
          ] do
        assert {:error, ^none} = unwritten(fn -> carry.(deliver, line) end), "#{deliver} #{line}"
      end

      # The person's post the turn opened on waits for its delivery.
      asked = turn.message_id
      assert {:ok, %{row: %{id: ^asked}}} = carry.("post", asked)
    end

    test "with shared threads present, nudge_candidates/3 names none of them, and no turn " <>
           "opens in one",
         %{a: a, b: b, mine: mine, theirs: theirs, joined: joined, never: never} do
      shared = [never.thread.id, joined.thread.id]

      assert {:ok, rows} =
               unwritten(fn ->
                 TurnStorage.nudge_candidates(Arca.Test.SuiteBoot.instance(), nil, 1_000)
               end)

      named = Enum.map(rows, & &1.id)
      assert mine.workspace.id in named
      assert theirs.workspace.id in named
      assert Enum.filter(named, &(&1 in shared)) == []

      for actor <- [a, b], id <- shared do
        assert {:error, :thread_not_found} =
                 unwritten(fn ->
                   TurnStorage.accept_message(actor, id, %{
                     message: %{author: actor.user_id, sent_by: "person", content: "go"},
                     turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
                   })
                 end)

        assert {:error, :thread_not_found} =
                 unwritten(fn -> TurnStorage.nudge(actor, id, ii_b_nudge(actor)) end)
      end

      refute Enum.any?(Arca.Repo.all(Turn), &(&1.thread_id in shared))
    end
  end

  # ---- (iii) each side's list ----------------------------------------------

  describe "each side's list" do
    test "a person's own threads list holds their own threads alone, and the shared list " <>
           "the shared threads they sit in alone",
         %{a: a, b: b, ann: ann, bob: bob} = ctx do
      ids = fn threads -> threads |> Enum.map(& &1.id) |> Enum.sort() end

      assert ids.(Threads.list(a, limit: :none)) ==
               Enum.sort([ctx.mine.daily.id, ctx.mine.workspace.id])

      assert ids.(Threads.list(b, limit: :none)) ==
               Enum.sort([ctx.theirs.daily.id, ctx.theirs.workspace.id])

      assert {:ok, anns} = SharedThreads.list_for(server(), ann)
      assert ids.(anns) == [ctx.joined.thread.id]

      assert {:ok, bobs} = SharedThreads.list_for(server(), bob)
      assert ids.(bobs) == Enum.sort([ctx.joined.thread.id, ctx.never.thread.id])
    end
  end

  # ---- (i) the seat side -----------------------------------------------------

  # The daily and the workspace thread of Bob's athanor and of Ann's own.
  defp i_threads(ctx),
    do: [ctx.theirs.daily.id, ctx.theirs.workspace.id, ctx.mine.daily.id, ctx.mine.workspace.id]

  # Each `{label, call, refused, seen?}` in order: `call` answers `refused`
  # for every one of `ids` with nothing written, and on `seen`, which the
  # caller may see, an answer `seen?` admits, so the athanor's thread is
  # what refuses and not an argument.
  defp i_fenced(entries, ids, seen) do
    for {label, call, refused, seen?} <- entries do
      for id <- ids do
        assert unwritten(fn -> call.(id) end) == refused, "#{label} #{inspect(id)}"
      end

      answer = call.(seen)
      assert seen?.(answer), "#{label} on what the caller may see: #{inspect(answer)}"
    end
  end

  # Ann as a share's creator: a person who stands, and her athanor her own,
  # as a share is made from a person's own athanor alone. The sandbox's
  # rollback restores the seeded row.
  # Ann's row is her admission's, made in the setup.
  defp i_owner!(%{ann: ann, a: a}) do
    Arca.Repo.get!(Athanor, a.athanor_id)
    |> Ecto.Changeset.change(owner_user_id: ann)
    |> Arca.Repo.update!()
  end

  describe "the seat side answers an athanor's own thread as one it may not see" do
    test "SharedThreads' reads and writers answer not found, writing nothing",
         %{ann: ann, joined: joined} = ctx do
      i_fenced(
        [
          {"get/2", &SharedThreads.get(server(), &1), {:error, :not_found},
           &match?({:ok, %{kind: "shared"}}, &1)},
          {"get/3", &SharedThreads.get(server(), &1, ann), {:error, :not_found},
           &match?({:ok, %{kind: "shared"}}, &1)},
          {"rename/4", &SharedThreads.rename(server(), &1, ann, "Renamed"), {:error, :not_found},
           &match?({:ok, %{title: "Renamed"}}, &1)},
          {"archive/3", &SharedThreads.archive(server(), &1, ann), {:error, :not_found},
           &match?({:ok, %{seat_archived_at: %DateTime{}}}, &1)},
          # Brings back what archive/3's control archived.
          {"unarchive/3", &SharedThreads.unarchive(server(), &1, ann), {:error, :not_found},
           &match?({:ok, %{seat_archived_at: nil}}, &1)},
          {"lock!/1", fn id -> in_transaction(fn -> SharedThreads.lock!(id) end) end, {:ok, nil},
           &match?({:ok, %Thread{kind: "shared"}}, &1)}
        ],
        i_threads(ctx),
        joined.thread.id
      )
    end

    test "SharedThreadMembers' writers answer not found and its reads no one, writing nothing",
         %{ann: ann, joined: joined} = ctx do
      newcomer = person()
      now = DateTime.utc_now()

      i_fenced(
        [
          {"seat/5",
           &SharedThreadMembers.seat(server(), &1, Arca.Test.People.admit!(newcomer), ann),
           {:error, :not_found}, &match?({:ok, %{user_id: ^newcomer, status: "active"}}, &1)},
          # Removes the seat seat/5's control wrote.
          {"remove/4", &SharedThreadMembers.remove(server(), &1, newcomer, ann),
           {:error, :not_found}, &match?({:ok, %{seat: %{user_id: ^newcomer}}}, &1)},
          {"mark_read/4", &SharedThreadMembers.mark_read(server(), &1, ann, 1),
           {:error, :not_found}, &match?({:ok, :moved}, &1)},
          {"unread/2", &SharedThreadMembers.unread(server(), thread_id: &1), {:ok, []},
           &match?({:ok, [_, _]}, &1)},
          {"leaving/3", &SharedThreadMembers.leaving(server(), &1, ann), {:error, :not_found},
           &match?({:ok, %{last: false, windows: 0}}, &1)},
          {"people/3", &SharedThreadMembers.people(server(), &1, ann), {:ok, []},
           &match?({:ok, [_, _]}, &1)},
          {"list/2", &SharedThreadMembers.list(server(), &1), {:ok, []},
           &match?({:ok, [_, _]}, &1)},
          {"seated?/2",
           fn id -> in_transaction(fn -> SharedThreadMembers.seated?(id, ann) end) end,
           {:ok, false}, &match?({:ok, true}, &1)},
          # The first seats reach a thread already peopled as one: `:conflict`.
          {"seat!/4",
           fn id ->
             in_transaction(fn -> SharedThreadMembers.seat!(id, [newcomer], ann, now) end)
           end, {:ok, {:error, :not_found}}, &match?({:ok, {:error, :conflict}}, &1)},
          # Last: its control takes Ann's seat.
          {"leave/4", &SharedThreadMembers.leave(server(), &1, ann, false), {:error, :not_found},
           &match?({:ok, %{seat: %{user_id: ^ann}, ended: false}}, &1)}
        ],
        i_threads(ctx),
        joined.thread.id
      )
    end

    test "SharedMessages' writers and reads of one answer not found and its lists nothing, " <>
           "writing nothing",
         %{ann: ann, joined: joined, mine: mine, theirs: theirs} = ctx do
      now = DateTime.utc_now()

      i_fenced(
        [
          {"append/3", &SharedMessages.append(server(), &1, %{author: ann, content: "hello"}),
           {:error, :not_found}, &match?({:ok, %{author: ^ann, content: "hello"}}, &1)},
          {"insert!/3",
           fn id ->
             fields = %{thread_id: id, author: ann, kind: "text", sent_by: "person", content: "x"}
             in_transaction(fn -> SharedMessages.insert!(id, fields, now) end)
           end, {:ok, {:error, :not_found}}, &match?({:ok, {:ok, %Message{content: "x"}}}, &1)},
          {"list/4", &SharedMessages.list(server(), &1, ann), {:ok, []},
           &match?({:ok, [_ | _]}, &1)},
          {"latest/4", &SharedMessages.latest(server(), &1, ann, 10), {:ok, []},
           &match?({:ok, [_ | _]}, &1)},
          {"read_tail/4", &SharedMessages.read_tail(server(), &1, ann, 10), {:error, :not_found},
           &match?({:ok, %{messages: [_ | _]}}, &1)}
        ],
        i_threads(ctx),
        joined.thread.id
      )

      lines = [theirs.daily_line, theirs.workspace_line, mine.daily_line, mine.workspace_line]
      line_id = joined.line.id

      i_fenced(
        [
          {"get/4", fn {thread_id, id} -> SharedMessages.get(server(), thread_id, ann, id) end,
           {:error, :not_found}, &match?({:ok, %{id: ^line_id}}, &1)}
        ],
        # Each line in its own thread, and in the thread Ann sits in.
        Enum.zip(i_threads(ctx), Enum.map(lines, & &1.id)) ++
          for(line <- lines, do: {joined.thread.id, line.id}),
        {joined.thread.id, line_id}
      )
    end

    test "Shares' thread audience refuses an athanor's thread as one its creator sits nowhere in, " <>
           "writing nothing",
         %{a: a, ann: ann, joined: joined} = ctx do
      i_owner!(ctx)
      entry = Arca.Test.Shares.entry!(a)
      shared = Arca.Test.Shares.share!(a, Arca.Test.Shares.entry!(a).id)
      everyone = %{audience: "everyone", thread_id: nil}
      audience = &%{audience: "thread", thread_id: &1}

      i_fenced(
        [
          {"create/3", &Arca.Test.Shares.create(a, Map.put(audience.(&1), :entry_id, entry.id)),
           {:error, :not_member}, &match?({:ok, %{audience: "thread"}}, &1)},
          {"set_audience/4", &Shares.set_audience(a, shared.id, everyone, audience.(&1)),
           {:error, :not_member}, &match?({:ok, %{audience: "thread"}}, &1)},
          {"member?/3", &Shares.member?(server(), &1, ann), {:ok, false},
           &match?({:ok, true}, &1)}
        ],
        i_threads(ctx),
        joined.thread.id
      )
    end
  end
end
