# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.OneStoreFenceTest do
  @moduledoc """
  The fence between the two sides of the one store. `threads` and
  `messages` hold a person's own threads, rows of their athanor, and the
  shared threads people talk in, rows of no athanor. The athanor side
  (`Arca.ThreadStorage`, `Arca.TurnStorage`, `Arca.Cards`,
  `Arca.ThreadArrangements`) reaches a row only by the actor's athanor;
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

  alias Arca.{SharedMessages, SharedThreadMembers, SharedThreads, TurnStorage}
  alias Arca.Schemas.{Thread, Turn}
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
    {:ok, _seat} = SharedThreadMembers.seat(server(), joined.id, ann, bob)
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

  # A person's own threads: a daily with their line in it, and a workspace
  # thread opened from it with its opening, each as the row it is.
  defp own!(%Prima.Actor{} = actor) do
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, said} =
      Threads.append(actor, daily.id, %{
        author: actor.user_id,
        sent_by: "person",
        content: "write the moon report"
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
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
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
end
