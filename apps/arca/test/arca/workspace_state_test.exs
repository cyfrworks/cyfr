# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.WorkspaceStateTest do
  @moduledoc """
  A workspace thread's state is read from its room's turns and rows by
  one rule (`Arca.TurnStorage`'s "Workspace threads"), never set beside
  them: a turn paused at an unknown outcome reads Stopped with work
  queued behind it, a crew turn that can run reads Working, and Done,
  Stopped and Error are each turn's own record. The reviewers'
  reproductions of the defect, then the table cell by cell.
  """

  use ExUnit.Case, async: false

  import Arca.Test.Room

  alias Arca.TurnStorage

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    # The athanor's own person, whose answers its cards wait for.
    actor = %{Arca.Test.Actor.local() | user_id: Arca.Test.Actor.owner_id()}
    {:ok, daily} = Arca.Test.Days.thread(actor)
    {workspace, turn} = open!(actor, daily)
    {:ok, actor: actor, daily: daily, w: workspace, t: turn}
  end

  describe "a pause reads Stopped, whatever waits behind it" do
    test "an opening Aqua wrote queues behind the pause and the room reads Stopped; the " <>
           "person's steer leaves it Stopped until the resume",
         %{actor: a, daily: d, w: w, t: t} do
      p = pause!(a, t)
      q = opening_turn!(a, w, open_again!(a, d, w))
      assert state(a, w) == "stopped"
      assert {:error, {:held_elsewhere, _}} = start(a, q)

      steer!(a, t)
      assert state(a, w) == "stopped"

      {:ok, _} = TurnStorage.resume(a, t.id, grant(p))
      assert state(a, w) == "open"

      {:ok, %{cancelled: stopped}} = stop(a, w.id)
      assert Enum.sort(Enum.map(stopped, & &1.turn_id)) == Enum.sort([t.id, q.id])
      assert state(a, w) == "stopped"
    end

    test "the person's stop of a paused room expires its queued opening; a later opening " <>
           "can start and report",
         %{actor: a, daily: d, w: w, t: t} do
      pause!(a, t)
      f = open_again!(a, d, w)
      {:ok, _} = stop(a, w.id)
      refute TurnStorage.stop_ends?(a, w.id)
      assert state(a, w) == "stopped"

      assert {:error, :opening_ended} =
               TurnStorage.accept_message(a, w.id, %{
                 message: %{author: a.user_id, sent_by: "person", content: f.content},
                 opening_id: f.id,
                 turn: %{agent: "aqua", requested_by: a.user_id, origin: :interactive}
               })

      next = start!(a, opening_turn!(a, w, open_again!(a, d, w)))
      assert state(a, w) == "open"
      assert {:ok, _} = report(a, next)
      assert state(a, w) == "done"
    end

    test "two crew threads across start, pause, stop and recovery", %{actor: a, w: w, t: t} do
      {_, c1} = ask!(a, w)
      c1 = start!(a, c1)
      {_, c2} = ask!(a, w, "editor")
      pause!(a, c1)
      assert state(a, w) == "open"

      {:ok, p} = recovered(a, t)
      # The editor's turn is queued in a thread no pause holds: it can run.
      assert state(a, w) == "open"

      c2 = start!(a, c2)
      assert state(a, w) == "open"
      {:ok, _} = stop(a, c1.thread_id)
      assert state(a, w) == "open"
      {:ok, _} = stop(a, c2.thread_id)
      assert state(a, w) == "stopped"

      steer!(a, p)
      {:ok, _} = TurnStorage.resume(a, t.id, grant(p))
      assert state(a, w) == "open"
      assert {:ok, _} = report(a, p)
      assert state(a, w) == "done"
    end

    test "a crew member stopped before its parent's pause leaves the recovery's error and " <>
           "its report",
         %{actor: a, w: w, t: t} do
      {_, c} = ask!(a, w)
      c = start!(a, c)
      {:ok, _} = stop(a, c.thread_id)
      assert state(a, w) == "open"
      pause!(a, t)
      assert state(a, w) == "stopped"

      {:ok, _} = finish(a, t, "cancelled", %{ended_by: :recovery, error: "lost"})
      assert state(a, w) == "error"
      assert [%{summary: "lost", outcome: "error"}] = reports(a)
    end

    test "the paused parent beside a second crew member is still waiting on its person",
         %{actor: a, w: w, t: t} do
      {_, c1} = ask!(a, w)
      c1 = start!(a, c1)
      {_, c2} = ask!(a, w, "editor")
      pause!(a, t)
      pause!(a, c1)
      # The editor's turn is queued in a thread no pause holds: it can run.
      assert state(a, w) == "open"

      c2 = start!(a, c2)
      assert state(a, w) == "open"
      assert TurnStorage.unacknowledged_episode?(a, t.id)
      {:ok, _} = stop(a, c2.thread_id)
      assert state(a, w) == "stopped"
      assert TurnStorage.unacknowledged_episode?(a, t.id)

      {:ok, %{cancelled: stopped}} = stop(a, w.id)
      assert Enum.sort(Enum.map(stopped, & &1.turn_id)) == Enum.sort([t.id, c1.id])
      refute TurnStorage.stop_ends?(a, w.id)
    end
  end

  describe "a report is admitted by its turn's own row alone" do
    test "a paused turn's report is refused whatever crew turn starts", %{actor: a, w: w, t: t} do
      {_, c} = ask!(a, w)
      p = pause!(a, t)
      assert {:error, :not_running} = report(a, p)
      start!(a, c)
      assert {:error, :not_running} = report(a, p)
      assert reports(a) == []
    end

    test "a queued turn's report is refused: it is not running", %{actor: a, w: w} do
      q = person_turn!(a, w)
      assert %{status: "accepted"} = turn(a, q)
      assert {:error, :not_running} = report(a, q)
      assert reports(a) == []
    end

    test "a crew pause hides neither the running turn's report nor its second report's " <>
           "refusal",
         %{actor: a, w: w, t: t} do
      {_, c} = ask!(a, w)
      pause!(a, start!(a, c))
      assert {:ok, _} = report(a, t)
      assert state(a, w) == "stopped"
      assert {:error, :reported} = report(a, t)
      assert [_one] = reports(a)
    end

    test "the person's steer after a report keeps the running parent at work beside a " <>
           "paused crew member, and its next report is admitted",
         %{actor: a, w: w, t: t} do
      {_, c} = ask!(a, w)
      pause!(a, start!(a, c))
      assert {:ok, _} = report(a, t)
      assert state(a, w) == "stopped"

      steer!(a, t)
      assert {:error, :steer_pending} = finish(a, t, "completed")
      assert {:ok, [%{status: "running"}]} = TurnStorage.open_turns(a, w.id)
      assert state(a, w) == "open"
      assert {:ok, _} = report(a, t)
      assert [_, _] = reports(a)
    end
  end

  describe "an ending is read from the rows that record it" do
    test "a report Aqua made stays Done once retention prunes its record",
         %{actor: a, w: w, t: t} do
      {:ok, _} = report(a, t)
      finish!(a, t)

      Arca.Repo.delete_all(Arca.Schemas.OutboxRecord)
      {_, c} = ask!(a, w)
      c = start!(a, c)
      assert state(a, w) == "open"
      finish!(a, c)
      assert state(a, w) == "open"
      [request] = requests(a, w)
      answer!(a, w, request)
      assert state(a, w) == "done"
    end

    test "the person's stop of a queued turn reads Stopped once nothing else runs",
         %{actor: a, w: w, t: t} do
      q = person_turn!(a, w)
      {:ok, %{cancelled: cancelled}} = stop(a, w.id)
      assert Enum.sort(Enum.map(cancelled, & &1.turn_id)) == Enum.sort([t.id, q.id])
      assert %{ended_as: "stopped"} = turn(a, q)
      assert state(a, w) == "stopped"
    end

    test "a page's call is no new work: an ending before it still reads", %{actor: a, w: w, t: t} do
      {:ok, _} = report(a, t)
      finish!(a, t)
      assert state(a, w) == "done"

      {:ok, %{turn: call}} =
        TurnStorage.accept_message(a, w.id, %{
          message: %{
            author: a.user_id,
            sent_by: "person",
            kind: "page_call",
            content: "refresh"
          },
          turn: %{agent: "aqua", requested_by: a.user_id, origin: :interactive}
        })

      assert state(a, w) == "done"
      finish!(a, start!(a, call))
      assert state(a, w) == "done"
    end

    test "a page's call is known by what it is, not by who wrote it: one the person wrote " <>
           "before a further opening is refused leaves that refusal's Error and its report",
         %{actor: a, daily: d, w: w, t: t} do
      finish!(a, t)
      f = open_again!(a, d, w)
      finish!(a, start!(a, page_call!(a, w, "person")))

      {:ok, _} =
        TurnStorage.refuse_opening(a, w.id, f.id, %{
          summary: "cannot start"
        })

      assert state(a, w) == "error"
      assert [%{outcome: "error", turn_id: nil, author: "system", thread_id: id}] = reports(a)
      assert id == w.id
    end
  end

  describe "at one position the room's ending recorded last decides" do
    test "two asks queued: the first fails, the second reports Done at the same position, " <>
           "and the room reads Done, as the last report says",
         %{actor: a, daily: d, w: w, t: t} do
      q = opening_turn!(a, w, open_again!(a, d, w))
      {:ok, _} = finish(a, t, "failed", %{error: "cannot start"})
      next = start!(a, q)
      {:ok, _} = report(a, next)
      finish!(a, next)

      assert turn(a, t).ended_seq == turn(a, next).ended_seq

      assert [%{outcome: "error"}, %{outcome: "done"}] = reports(a)

      assert state(a, w) == "done"
      assert turn(a, t).ended_order < turn(a, next).ended_order
    end

    test "an opening the person's stop expires after an error at its position reads Stopped",
         %{actor: a, daily: d, w: w, t: t} do
      opening = open_again!(a, d, w)
      {:ok, _} = finish(a, t, "failed", %{error: "cannot start"})
      assert turn(a, t).ended_seq == opening.seq
      assert state(a, w) == "open"

      {:ok, _} = stop(a, w.id)
      assert state(a, w) == "stopped"
    end

    test "an opening the person's stop expires after a Done at its position reads Stopped: " <>
           "the stop is recorded last",
         %{actor: a, daily: d, w: w, t: t} do
      opening = open_again!(a, d, w)
      {:ok, _} = report(a, t)
      finish!(a, t)
      assert turn(a, t).ended_seq == opening.seq

      {:ok, _} = stop(a, w.id)
      assert [%{outcome: "done"}] = reports(a)
      assert state(a, w) == "stopped"
    end
  end

  describe "the reach reads the room's newest work, as the rule defines it" do
    test "a page's call after the newest turn leaves that turn the workspace thread's cause",
         %{actor: a, w: w, t: t} do
      finish!(a, t)
      next = start!(a, person_turn!(a, w))
      {:ok, _} = report(a, next)
      finish!(a, next)
      assert TurnStorage.workspace_cause(a, w.id) == {:ok, {:turn, next.id}}

      finish!(a, start!(a, page_call!(a, w, "aqua")))
      assert state(a, w) == "done"
      assert TurnStorage.workspace_cause(a, w.id) == {:ok, {:turn, next.id}}
    end

    test "a further opening refused after the newest turn is the cause its wait reads",
         %{actor: a, daily: d, w: w, t: t} do
      finish!(a, t)
      f = open_again!(a, d, w)

      {:ok, _} =
        TurnStorage.refuse_opening(a, w.id, f.id, %{
          summary: "cannot start"
        })

      assert {:ok, %{state: "error"}} = TurnStorage.nudge_view(a, w.id, 1, 3)

      assert {:ok, {:opening, %{id: id}}} = TurnStorage.workspace_cause(a, w.id)
      assert id == f.id
    end
  end

  describe "every writer of a row the rule reads settles the room" do
    test "deleting a stopped crew member's thread reads the Done left beside it",
         %{actor: a, w: w, t: t} do
      {request, c} = ask!(a, w)
      c = start!(a, c)
      finish!(a, t)
      next = start!(a, person_turn!(a, w))
      {:ok, _} = report(a, next)
      finish!(a, next)
      # The member's answer lands after the Done, so its stop is newer.
      answer!(a, w, request)
      {:ok, _} = stop(a, c.thread_id)
      assert state(a, w) == "stopped"

      {:ok, _} = Arca.Test.Deletion.delete(a, c.thread_id, grant(c))
      assert state(a, w) == "done"
    end

    test "deleting a stopped crew member's thread with nothing else ended reads Working; " <>
           "nothing can run, so the Stop and the archive find no work",
         %{actor: a, w: w, t: t} do
      {_, c} = ask!(a, w)
      c = start!(a, c)
      finish!(a, t)
      next = start!(a, person_turn!(a, w))
      {:ok, _} = stop(a, c.thread_id)
      finish!(a, next)
      assert state(a, w) == "stopped"

      {:ok, _} = Arca.Test.Deletion.delete(a, c.thread_id, grant(c))

      assert {state(a, w), TurnStorage.stop_ends?(a, w.id), archived(a, w)} ==
               {"open", false, :archived}
    end

    test "a person's line appended to a finished room is new work and reads Working; no turn " <>
           "of it can run, so the Stop and the archive find no work",
         %{actor: a, w: w, t: t} do
      {:ok, _} = report(a, t)
      finish!(a, t)
      assert state(a, w) == "done"

      {:ok, _} =
        Arca.ThreadStorage.append(a, w.id, %{
          author: a.user_id,
          sent_by: "person",
          content: "again"
        })

      assert {state(a, w), TurnStorage.stop_ends?(a, w.id), archived(a, w)} ==
               {"open", false, :archived}
    end
  end

  describe "work goes on while a turn of the room can run, whatever it reported" do
    test "a running turn that reported Done reads Done, and both the Stop's reading and the " <>
           "archive say work goes on",
         %{actor: a, w: w, t: t} do
      {:ok, _} = report(a, t)
      assert state(a, w) == "done"
      assert TurnStorage.stop_ends?(a, w.id) == true
      assert archived(a, w) == {:error, :working}

      finish!(a, t)
      assert {TurnStorage.stop_ends?(a, w.id), archived(a, w)} == {false, :archived}
    end
  end

  describe "a report reads Done only while no task card of the room is open" do
    test "reported with a task open, the room reads Working; the card that closes the last, " <>
           "while the reporting turn still runs, reads Done with no second report",
         %{actor: a, w: w, t: t} do
      {:ok, [%{key: book}, %{key: plan}, _done, _note]} =
        Arca.Cards.put(a, t.id, %{
          fence: t.fence,
          cards: [
            %{"title" => "Book the stay", "kind" => "task"},
            %{"title" => "Plan the basics", "kind" => "task"},
            %{"title" => "Pick dates", "kind" => "task", "mark" => "done"},
            %{"title" => "What we know", "kind" => "note"}
          ]
        })

      {:ok, _} = report(a, t)
      assert {state(a, w), rule(a, w)} == {"open", "open"}

      {:ok, _} = close!(a, t, book, "done")
      assert {state(a, w), rule(a, w)} == {"open", "open"}

      {:ok, _} = close!(a, t, plan, "dropped")
      assert {state(a, w), rule(a, w)} == {"done", "done"}

      finish!(a, t)
      assert {state(a, w), rule(a, w)} == {"done", "done"}
    end

    test "after the reporting turn ended, the person's dismissal of the last open task on the " <>
           "canvas reads Done at once",
         %{actor: a, w: w, t: t} do
      {:ok, [%{id: book}]} =
        Arca.Cards.put(a, t.id, %{
          fence: t.fence,
          cards: [%{"title" => "Book the stay", "kind" => "task"}]
        })

      {:ok, _} = report(a, t)
      finish!(a, t)
      assert {state(a, w), rule(a, w)} == {"open", "open"}

      {:ok, _} =
        Arca.Cards.send(a, w.id, %{
          frame: w.id,
          canvas: "t:alice.board:1.0.0",
          acts: [%{"card" => book, "act" => "dismiss"}],
          person_id: a.user_id,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(a, w.id, a.user_id).id
        })

      assert {state(a, w), rule(a, w)} == {"done", "done"}
    end
  end

  describe "every writer of a row the rule reads settles the room, a recovery too" do
    test "a paused turn taken over runs again and reads Working", %{actor: a, w: w, t: t} do
      p = pause!(a, t)
      assert state(a, w) == "stopped"
      {:ok, _} = TurnStorage.takeover(a, t.id, grant(p))
      assert state(a, w) == "open"
    end

    test "a refused opening's status written in place reads Error", %{
      actor: a,
      daily: d,
      w: w,
      t: t
    } do
      finish!(a, t)
      f = open_again!(a, d, w)
      assert state(a, w) == "open"
      {:ok, _} = Arca.ThreadStorage.update_message(a, f.id, %{status: "error"})
      assert state(a, w) == "error"
    end

    test "a declared restore ends a paused turn as every ending is recorded: the room reads " <>
           "Error, as its report says, and the nudge reads the same",
         %{actor: a, w: w, t: t} do
      pause!(a, t)
      assert state(a, w) == "stopped"

      {:ok, change} = restore!(a)
      assert t.id in change.uncertain_turn_ids
      assert {turn(a, t).status, turn(a, t).ended_as} == {"uncertain", "error"}
      assert {state(a, w), rule(a, w)} == {"error", "error"}
      assert [%{outcome: "error"}] = reports(a)
      {:ok, view} = TurnStorage.nudge_view(a, w.id, 1, 3)
      assert view.state == "error"
    end

    test "a declared restore ends a paused turn that had reported: the room still reads Done",
         %{actor: a, w: w, t: t} do
      {:ok, _} = report(a, t)
      pause!(a, t)
      assert state(a, w) == "stopped"

      {:ok, _} = restore!(a)
      assert {state(a, w), rule(a, w)} == {"done", "done"}
      assert [%{outcome: "done"}] = reports(a)
      {:ok, view} = TurnStorage.nudge_view(a, w.id, 1, 3)
      assert view.state == "done"
    end

    test "a declared restore ends a crew member's job as every ending is recorded: its answer " <>
           "says why, and no request is left waiting",
         %{actor: a, w: w, t: t} do
      {request, c} = ask!(a, w)
      c = start!(a, c)
      finish!(a, t)

      {:ok, change} = restore!(a)
      assert c.id in change.uncertain_turn_ids

      assert {:ok, [%{snapshot: reply}]} = Arca.Outbox.pending(a, "crew_delivery", "crew_reply")
      assert reply["request_ids"] == [request.id]
      assert reply["outcome"] == "uncertain"
      assert reply["text"] == "Ended when this CYFR was restored from a backup."
    end

    test "a row a turn appends that asks a crew member waits for its answer: the room reads " <>
           "Working",
         %{actor: a, w: w, t: t} do
      {:ok, _} = report(a, t)
      assert state(a, w) == "done"

      {:ok, _} =
        TurnStorage.append_turn_row(a, t.id, %{
          author: "aqua",
          addressee: "planner",
          content: "plan",
          status: "pending",
          fence: t.fence
        })

      assert {state(a, w), rule(a, w)} == {"open", "open"}
    end

    test "a paused crew member's thread renamed leaves its request waiting on no pause: the " <>
           "room reads Working",
         %{actor: a, w: w, t: t} do
      {_, c} = ask!(a, w)
      pause!(a, start!(a, c))
      finish!(a, t)
      assert state(a, w) == "stopped"

      {:ok, _} = Arca.ThreadStorage.update(a, c.thread_id, %{agent: "editor"})
      assert {state(a, w), rule(a, w)} == {"open", "open"}
    end
  end

  describe "a program's question waits on its person" do
    # A program asks its person something in `turn`'s work, as its
    # attendant's batch commits it.
    defp question!(a, turn, question \\ "q1") do
      scope = %{
        thread: turn.thread_id,
        agent: turn.agent,
        turn: %{id: turn.id, fence: turn.fence}
      }

      asked = %{
        question: question,
        kind: "choice",
        text: "Which one?",
        decline: false,
        options: [%{"id" => "a", "label" => "A", "is" => "other"}],
        gen: 0,
        boot: "boot-1",
        work: turn.id,
        program: "Claude Code",
        wait_ms: 60_000
      }

      position =
        {:session,
         %{
           generation: 0,
           row_id: "prg_q",
           epoch: 1,
           boot: "boot-1",
           seq: 1,
           hello: true,
           silence_ms: 60_000
         }}

      {:ok, %{rows: [row]}} =
        TurnStorage.commit_events(a, scope, %{events: [{:question, asked}], position: position})

      row
    end

    test "in the room's own thread or a crew member's, the room reads Needs you until it ends " <>
           "with its work",
         %{actor: a, w: w, t: t} do
      assert state(a, w) == "open"
      asked = question!(a, t)
      assert asked.status == "pending"
      assert {state(a, w), rule(a, w)} == {"needs_you", "needs_you"}
      finish!(a, t)
      assert {state(a, w), rule(a, w)} != {"needs_you", "needs_you"}

      assert {:ok, %{row: %{status: "ended"}}} =
               TurnStorage.question(a, w.id, asked.id)

      {_, c} = ask!(a, w)
      c = start!(a, c)
      asked = question!(a, c, "q2")
      assert {state(a, w), rule(a, w)} == {"needs_you", "needs_you"}
      # The room's open request names its member as waiting on its person.
      assert TurnStorage.members_asking(a, w.id) == {:ok, [c.agent]}

      # The program withdraws it: the room goes back to its work.
      scope = %{thread: c.thread_id, agent: c.agent, turn: %{id: c.id, fence: c.fence}}

      position =
        {:session,
         %{generation: 0, row_id: "prg_q", epoch: 1, boot: "boot-1", seq: 2, silence_ms: 60_000}}

      {:ok, %{rows: [withdrawn]}} =
        TurnStorage.commit_events(a, scope, %{events: [{:unasked, "q2"}], position: position})

      assert {withdrawn.id, withdrawn.status} == {asked.id, "withdrawn"}
      assert {state(a, w), rule(a, w)} == {"open", "open"}
      assert TurnStorage.members_asking(a, w.id) == {:ok, []}
    end

    test "ends by the process that asked it: an id another process asked again is its own",
         %{actor: a, t: t} do
      first = question!(a, t)

      position = fn boot, seq, hello ->
        {:session,
         %{
           generation: 0,
           row_id: "prg_q",
           epoch: 1,
           boot: boot,
           seq: seq,
           hello: hello,
           silence_ms: 60_000
         }}
      end

      scope = %{thread: t.thread_id, agent: t.agent, turn: %{id: t.id, fence: t.fence}}

      again = %{
        question: "q1",
        kind: "choice",
        text: "Which one?",
        decline: false,
        options: [%{"id" => "a", "label" => "A", "is" => "other"}],
        gen: 0,
        boot: "boot-2",
        work: t.id,
        program: "Claude Code",
        wait_ms: 60_000
      }

      {:ok, %{rows: [second]}} =
        TurnStorage.commit_events(a, scope, %{
          events: [{:question, again}],
          position: position.("boot-2", 1, true)
        })

      {:ok, %{rows: [moved]}} =
        TurnStorage.commit_events(a, scope, %{
          events: [{:unasked, "q1"}],
          position: position.("boot-2", 2, false)
        })

      assert moved.id == second.id
      assert {:ok, %{row: %{status: "pending"}}} = TurnStorage.question(a, t.thread_id, first.id)

      assert {:ok, %{row: %{status: "withdrawn"}}} =
               TurnStorage.question(a, t.thread_id, second.id)
    end

    test "is read by its own athanor alone, even by its id",
         %{actor: a, w: w, t: t} do
      asked = question!(a, t)
      assert {:ok, %{row: %{id: id}}} = TurnStorage.question(a, w.id, asked.id)
      assert id == asked.id
      Arca.Test.Actor.athanor!("ath_another")
      another = Arca.Test.Actor.in_athanor("ath_another")
      assert TurnStorage.question(another, w.id, asked.id) == {:error, :not_found}
    end

    test "a pause on a call whose outcome is unknown stops it, naming the row it moved",
         %{actor: a, t: t} do
      asked = question!(a, t)
      assert {:ok, %{ended_questions: [%{id: id, status: "stopped"}]}} = pause(a, t)
      assert id == asked.id
    end
  end

  # A declared restore of the server, marked by the platform first.
  defp restore!(a) do
    {:ok, _} = Arca.SecurityTransitions.mark_restore(Arca.Test.Actor.platform(), :none)
    Arca.SecurityTransitions.restore(a.instance, slot: :none)
  end

  # The state the one rule reads now, under the room's lock, never the
  # stored copy.
  defp rule(a, w) do
    {:ok, read} =
      Arca.Repo.locking_transaction(fn ->
        TurnStorage.state!(
          a,
          Arca.Repo.get_by!(Arca.Schemas.Thread, id: w.id, athanor_id: a.athanor_id)
        )
      end)

    read
  end

  describe "a permission card waits on its person" do
    @moved [:cyfr, :arca, :thread, :moved]

    for {what, card} <- [{"a step's", :card_of_step!}, {"a run's", :card_of_run!}] do
      test "in the room's own thread or a crew member's (#{what}), the room reads Needs you " <>
             "until it is answered",
           %{actor: a, w: w, t: t} do
        for member <- [nil, "planner"] do
          turn = if member, do: start!(a, elem(ask!(a, w, member), 1)), else: t
          asking = if member, do: [member], else: []

          card = unquote(card)(a, turn)
          assert {state(a, w), rule(a, w)} == {"needs_you", "needs_you"}
          assert thread(a, w).asks
          assert TurnStorage.members_asking(a, w.id) == {:ok, asking}

          allowed!(a, card)
          assert {state(a, w), rule(a, w)} == {"open", "open"}
          refute thread(a, w).asks
          assert TurnStorage.members_asking(a, w.id) == {:ok, []}
        end
      end
    end

    test "the room reads what it would without it once its run ends, once a lasting answer " <>
           "covers it, and past its deadline",
         %{actor: a, w: w, t: t} do
      run_ended!(a, card_of_run!(a, t))
      assert {state(a, w), rule(a, w)} == {"open", "open"}

      # Two wait, and an answer that lasts closes both.
      for step <- ["stp_1", "stp_2"], do: card_of_step!(a, t, %{step_id: step})
      assert state(a, w) == "needs_you"

      {:ok, %{covered: [_, _]}} =
        Arca.Questions.put_standing(
          a,
          %{
            publisher: "acme",
            kind: "r",
            name: "tables",
            line: "tool notes.keep",
            declaration_digest: String.duplicate("b", 64),
            caller: "person",
            effect: "allow",
            until: nil
          },
          verify: fn -> :ok end
        )

      assert {state(a, w), rule(a, w)} == {"open", "open"}

      # A crew member's runs out, and its turn stops on it.
      {_, c} = ask!(a, w)
      c = start!(a, c)
      run_out!(a, card_of_step!(a, c))
      # On the clock alone: nothing was written since.
      assert {state(a, w), rule(a, w)} == {"open", "open"}
      refute thread(a, w).asks
      {:ok, _} = finish(a, c, "failed", %{error: "asked"})
      assert state(a, w) == "open"
    end

    test "the room reads its report once the turn whose card waited ends",
         %{actor: a, w: w, t: t} do
      card_of_step!(a, t)
      assert state(a, w) == "needs_you"
      {:ok, _} = report(a, t)
      finish!(a, t)
      assert {state(a, w), rule(a, w)} == {"done", "done"}
    end

    test "one left for its person, which nothing waits on, never makes the room read it",
         %{actor: a, w: w, t: t} do
      card_of_step!(a, t, %{state: "left"})
      assert {state(a, w), rule(a, w)} == {"open", "open"}
      refute thread(a, w).asks
    end

    test "a page's call's turn waits on it as any other, whose thread reads Needs you",
         %{actor: a, w: w, t: t} do
      finish!(a, t)
      before = state(a, w)

      call = start!(a, page_call!(a, w, "aqua"))
      card = card_of_step!(a, call)
      assert {state(a, w), rule(a, w)} == {"needs_you", "needs_you"}

      allowed!(a, card)
      assert state(a, w) == before
    end

    test "one addressed to somebody else is no wait of the thread's person",
         %{actor: a, w: w, t: t} do
      card_of_step!(a, t, %{user_id: "local|local|somebody-else"})
      assert {state(a, w), rule(a, w)} == {"open", "open"}
      refute thread(a, w).asks
    end

    test "one deleted with its run while it waits leaves the thread reading nothing of it",
         %{actor: a, w: w, t: t} do
      card = card_of_run!(a, t)
      assert state(a, w) == "needs_you"

      {:ok, 1} =
        Arca.Execution.delete_ids(a.instance, [card.execution_id], athanor_id: a.athanor_id)

      assert {state(a, w), rule(a, w)} == {"open", "open"}
    end

    test "one in a daily thread is that day's alone, and its list holds it while it waits",
         %{actor: a, daily: d} do
      {:ok, earlier} = Arca.ThreadStorage.daily(a, Date.add(d.day, -1))
      turn = start!(a, person_turn!(a, earlier))

      counted = fn ->
        for %{id: id, asks: true} <- Arca.ThreadStorage.list(a, kind: "daily", counted: true),
            do: id
      end

      assert counted.() == []
      card = card_of_step!(a, turn)
      assert counted.() == [earlier.id]
      assert {:ok, %{asks: false}} = Arca.ThreadStorage.get(a, d.id)

      allowed!(a, card)
      assert counted.() == []
    end

    test "one of an earlier day's turn that runs no more, its CYFR started again, keeps that " <>
           "day in the list of what waits",
         %{actor: a, daily: d} do
      import Ecto.Query, only: [from: 2]
      {:ok, earlier} = Arca.ThreadStorage.daily(a, Date.add(d.day, -1))
      turn = start!(a, person_turn!(a, earlier))
      card = card_of_step!(a, turn)
      # An ended opening of the file held it and none has taken it over, and
      # nothing there is unread.
      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [runner_id: "an-ended-opening"]
        )

      {:ok, running} = Arca.ThreadStorage.running(a)
      refute earlier.id in running
      listed = fn -> Arca.ThreadStorage.list(a, kind: "daily", counted: true) end
      assert [%{id: id, asks: true}] = listed.()
      assert id == earlier.id

      allowed!(a, card)
      assert listed.() == []
    end

    for {how, set_down} <- [
          {"paused on a call whose outcome is unknown", :pause},
          {"set down paused after its runner died", :recovered}
        ] do
      test "its turn #{how} ends it as the turn's end does: withdrawn before its deadline, " <>
             "left past it, and no lasting answer written or removed",
           %{actor: a, daily: d, w: w, t: t} do
        handler = {__MODULE__, make_ref()}
        :ok = :telemetry.attach(handler, @moved, &__MODULE__.told/4, self())
        on_exit(fn -> :telemetry.detach(handler) end)
        today = start!(a, person_turn!(a, d))

        # An answer the person gave another line before stands through it.
        {:ok, _} =
          Arca.Questions.put_standing(
            a,
            %{
              publisher: "acme",
              kind: "r",
              name: "tables",
              line: "tool http.get",
              declaration_digest: String.duplicate("b", 64),
              caller: "person",
              effect: "allow",
              until: nil
            },
            verify: fn -> :ok end
          )

        standing = fn -> Arca.Questions.standing(a, a.user_id, "acme", "r", "tables") end
        assert {:ok, [_]} = before = standing.()

        for {turn, room} <- [{t, w}, {today, d}] do
          id = room.id
          open = card_of_step!(a, turn)
          late = card_of_step!(a, turn, %{step_id: "stp_2"})
          run_out!(a, late)
          assert thread(a, room).asks
          assert_received {:told, ^id}

          assert {:ok, paused} = unquote(set_down)(a, turn)
          closed = Map.new(paused.closed_questions, &{&1.ref, &1.state})
          assert closed == %{open.ref => "ended", late.ref => "left"}
          assert_received {:told, ^id}
          refute thread(a, room).asks

          assert {:ok, %{state: "ended"}} = Arca.Questions.get(a, open.ref)
          assert {:ok, %{state: "left"}} = Arca.Questions.get(a, late.ref)

          for answer <- ["allowed", "denied"],
              do:
                assert(
                  Arca.Questions.answer(a, open.ref, answer, nil, verify: fn -> :ok end) ==
                    {:error, :closed}
                )
        end

        assert {state(a, w), rule(a, w)} == {"stopped", "stopped"}
        assert standing.() == before
      end
    end

    test "the person's list is told as the wait begins and as it ends, of a daily thread's too",
         %{actor: a, daily: d, w: w, t: t} do
      handler = {__MODULE__, make_ref()}
      :ok = :telemetry.attach(handler, @moved, &__MODULE__.told/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)
      today = start!(a, person_turn!(a, d))
      crew = start!(a, elem(ask!(a, d), 1))

      for {turn, room} <- [{t, w}, {today, d}, {crew, d}] do
        id = room.id
        card = card_of_step!(a, turn)
        assert_received {:told, ^id}
        assert thread(a, room).asks

        allowed!(a, card)
        assert_received {:told, ^id}
        refute thread(a, room).asks

        # Ended with its turn, which moves no daily thread's state.
        card_of_step!(a, turn, %{step_id: "stp_2"})
        assert_received {:told, ^id}
        finish!(a, turn)
        assert_received {:told, ^id}
        refute thread(a, room).asks
      end
    end
  end

  @doc false
  def told(_event, _measurements, %{thread_id: id}, test), do: send(test, {:told, id})

  defp archived(a, w) do
    case Arca.ThreadStorage.archive(a, w.id) do
      {:ok, %{archived_at: %DateTime{}}} -> :archived
      other -> other
    end
  end

  # The table: the parent turn P's class by the crew member C's, each cell
  # read after the writes that reach it, then the same cell with a card
  # that waits, which reads Needs you whatever else holds. C's writes come
  # first, so an ending of P's is never older than C's; C stopped and an
  # ending of P's written with no line of the thread between them stand at
  # one position, where the workspace thread's own turn's ending decides:
  # P reported or done beside C stopped reads Finished, as P's report says.
  @table %{
    none: %{none: "open", running: "open", paused: "stopped", stopped: "open", plain: "open"},
    running: %{none: "open", running: "open", paused: "open", stopped: "open", plain: "open"},
    behind_pause: %{
      none: "stopped",
      running: "open",
      paused: "stopped",
      stopped: "stopped",
      plain: "stopped"
    },
    reported: %{none: "done", running: "open", paused: "stopped", stopped: "done", plain: "done"},
    paused: %{
      none: "stopped",
      running: "open",
      paused: "stopped",
      stopped: "stopped",
      plain: "stopped"
    },
    done: %{none: "done", running: "open", paused: "stopped", stopped: "done", plain: "done"},
    error: %{none: "error", running: "open", paused: "stopped", stopped: "error", plain: "error"},
    stopped: %{
      none: "stopped",
      running: "open",
      paused: "stopped",
      stopped: "stopped",
      plain: "stopped"
    },
    plain: %{none: "open", running: "open", paused: "stopped", stopped: "stopped", plain: "open"}
  }

  describe "the table" do
    for {parent, row} <- @table, {crew, expected} <- row, card <- [false, true] do
      @tag parent: parent,
           crew: crew,
           card: card,
           expected: if(card, do: "needs_you", else: expected)
      test "P #{parent}, C #{crew}#{if card, do: ", a card waiting"}", %{
        actor: a,
        w: w,
        t: t,
        parent: parent,
        crew: crew,
        card: card,
        expected: expected
      } do
        if card, do: card!(a, t)
        crew!(a, w, crew)
        parent!(a, w, t, parent)
        assert state(a, w) == expected
      end
    end
  end

  # C's class, written before P's.
  defp crew!(_a, _w, :none), do: :ok
  defp crew!(a, w, :running), do: start!(a, elem(ask!(a, w), 1))
  defp crew!(a, w, :paused), do: pause!(a, start!(a, elem(ask!(a, w), 1)))

  defp crew!(a, w, :stopped) do
    c = start!(a, elem(ask!(a, w), 1))
    {:ok, _} = stop(a, c.thread_id)
  end

  defp crew!(a, w, :plain) do
    {request, c} = ask!(a, w)
    finish!(a, start!(a, c))
    answer!(a, w, request)
  end

  # P's class, from P running.
  defp parent!(a, w, t, :none) do
    finish!(a, t)
    post!(a, w)
  end

  defp parent!(_a, _w, _t, :running), do: :ok

  defp parent!(a, w, t, :behind_pause) do
    pause!(a, t)
    person_turn!(a, w)
  end

  defp parent!(a, _w, t, :reported), do: {:ok, _} = report(a, t)
  defp parent!(a, _w, t, :paused), do: pause!(a, t)

  defp parent!(a, _w, t, :done) do
    {:ok, _} = report(a, t)
    finish!(a, t)
  end

  defp parent!(a, _w, t, :error), do: {:ok, _} = finish(a, t, "failed", %{error: "boom"})

  defp parent!(a, _w, t, :stopped),
    do: {:ok, _} = finish(a, t, "cancelled", %{ended_by: :person, error: "stopped"})

  defp parent!(a, _w, t, :plain), do: finish!(a, t)

  # A page's call in `w`, written under `sender`, and the turn it opens.
  defp page_call!(a, w, sender) do
    {:ok, %{turn: call}} =
      TurnStorage.accept_message(a, w.id, %{
        message: %{
          author: if(sender == "person", do: a.user_id, else: Prima.Author.agent()),
          sent_by: sender,
          kind: "page_call",
          content: "refresh"
        },
        turn: %{agent: "aqua", requested_by: a.user_id, origin: :interactive}
      })

    call
  end

  # Aqua's card that asks the person, put while P runs.
  defp card!(a, t) do
    {:ok, [_]} =
      Arca.Cards.put(a, t.id, %{
        fence: t.fence,
        cards: [%{"title" => "Which date?", "asks" => "words"}]
      })
  end

  # A card's mark set by the turn that holds it.
  defp close!(a, t, key, mark),
    do: Arca.Cards.put(a, t.id, %{fence: t.fence, cards: [%{"card" => key, "mark" => mark}]})

  defp requests(a, w) do
    import Ecto.Query, only: [from: 2]

    Arca.Repo.all(
      from(m in Arca.Schemas.Message,
        where: m.athanor_id == ^a.athanor_id and m.thread_id == ^w.id,
        where: not is_nil(m.addressee) and m.status == "pending"
      )
    )
  end
end
