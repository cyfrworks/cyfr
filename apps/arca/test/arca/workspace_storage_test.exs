# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.WorkspaceStorageTest do
  @moduledoc """
  A workspace thread's rows: opened in one transaction with its opening
  and its record, or none of them, writing nothing on a daily thread; its
  state moved by the write that moves it; and how its work ended, a row
  of its own.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()
    {:ok, daily} = Arca.Test.Days.thread(actor)
    {:ok, actor: actor, daily: daily}
  end

  defp open!(actor, daily, attrs \\ %{}) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, opening(actor, daily, attrs))

    workspace
  end

  defp opening(actor, daily, attrs) do
    Map.merge(
      %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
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
      },
      attrs
    )
  end

  defp records(actor, kind) do
    {:ok, records} = Arca.Outbox.pending(actor, "crew_delivery", kind)
    records
  end

  # Every report row of the athanor's workspace threads, oldest first.
  defp reports(actor), do: Arca.Test.Room.reports(actor)

  defp state(actor, id), do: elem(Threads.get(actor, id), 1).workspace_state

  # A running turn of `thread`, started under its athanor's standing.
  defp running!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: thread.agent || "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    start!(actor, turn)
  end

  # An accepted turn started under its athanor's standing: a running
  # turn, which alone reports its work.
  defp start!(actor, turn) do
    {:ok, started} =
      TurnStorage.start(actor, turn.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: turn.fence
      })

    started
  end

  # The turn an opening's delivery opens on it, accepted and never run.
  defp opening_turn!(actor, workspace, opening) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  defp finish!(actor, turn) do
    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "cancelled", %{
        fence: turn.fence,
        error: "stopped",
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1
      })
  end

  test "an opening commits its thread, opening and record together, or none of them, and " <>
         "writes nothing on the daily thread",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)
    id = workspace.id

    assert %{kind: "workspace", workspace_state: "open", opened_from: "msg_ask"} = workspace
    assert [%{kind: "opening", sent_by: "person"}] = Threads.messages(actor, workspace.id)
    assert Threads.messages(actor, daily.id) == []
    assert [%{source_kind: "thread", source_id: ^id}] = records(actor, "workspace_open")

    # A further ask writes nothing there either.
    {:ok, _again} =
      TurnStorage.open_workspace(actor, opening(actor, daily, %{workspace_id: workspace.id}))

    assert Threads.messages(actor, daily.id) == []

    # The person's own words, naming no post, name no daily thread at all.
    assert {:ok, %{workspace: %{id: own}}} =
             TurnStorage.open_workspace(actor, opening(actor, daily, %{daily_id: nil}))

    assert [%{kind: "opening"}] = Threads.messages(actor, own)

    # A refusal after the files were stored writes no row.
    refused =
      opening(actor, daily, %{
        files: fn _thread, _message -> {:error, :storage_full} end
      })

    assert {:error, :storage_full} = TurnStorage.open_workspace(actor, refused)
    assert [_, _] = Threads.list(actor, kind: "workspace")
    assert Threads.messages(actor, daily.id) == []
    assert [_, _, _] = records(actor, "workspace_open")

    # Only a daily thread opens one, and only an athanor's own.
    assert {:error, :not_a_daily_thread} =
             TurnStorage.open_workspace(actor, opening(actor, daily, %{daily_id: workspace.id}))

    other = Arca.Test.Actor.in_athanor("ath_other_#{System.unique_integer([:positive])}")

    assert {:error, :not_found} = TurnStorage.open_workspace(other, opening(other, daily, %{}))
  end

  test "a deletion takes with it a report an earlier release left on a daily thread",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)

    landed =
      Arca.Test.EarlierRows.append!(actor, daily.id, %{
        author: "aqua",
        sent_by: "aqua",
        kind: "report",
        workspace_id: workspace.id,
        content: "Done."
      })

    {:ok, _} = Arca.Test.Deletion.delete(actor, workspace.id)
    refute Enum.any?(Threads.messages(actor, daily.id), &(&1.id == landed.id))
  end

  test "the setting archives a thread an open turn has read all the same, and deleting it by hand waits on that turn's standing",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)
    reader = running!(actor, daily)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^reader.id),
        set: [read_threads: Arca.ThreadStorage.threads_text([workspace.id])]
      )

    # Finished, its opening stopped before it started: no work remains in it.
    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.Thread, where: c.id == ^workspace.id),
        set: [workspace_state: "done"]
      )

    {1, _} =
      Arca.Repo.update_all(
        from(m in Arca.Schemas.Message,
          where: m.thread_id == ^workspace.id and m.kind == "opening"
        ),
        set: [status: "expired"]
      )

    # The daily thread holds the open turn, so the workspace thread alone
    # is archived; that the turn read it keeps nothing.
    future = DateTime.add(DateTime.utc_now(), 3600, :second)
    assert {:ok, 1} = Threads.count_idle(actor, future)
    assert {:ok, 1} = Threads.archive_idle(actor, future)
    assert {:ok, %{archived_at: %DateTime{}}} = Threads.get(actor, workspace.id)
    assert {:ok, %{archived_at: nil}} = Threads.get(actor, daily.id)

    # Forgetting it would stop the open turn that read it, and stopping a
    # started turn passes on its stamp: a deletion that names none is
    # refused.
    assert {:error, :missing_grant} = Arca.Test.Deletion.delete(actor, workspace.id)

    # Once that turn has ended, a deletion by hand forgets the thread.
    {:ok, _} =
      TurnStorage.finish(actor, reader.id, "failed", %{
        fence: reader.fence,
        error: "stopped",
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1
      })

    assert {:ok, %{cancelled: []}} = Arca.Test.Deletion.delete(actor, workspace.id)
    assert {:error, :not_found} = Threads.get(actor, workspace.id)
  end

  # Every opening accepted reports once.
  test "a report ends its own turn's work, and the thread's only when nothing else it accepted remains to run",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)

    {:ok, _again} =
      TurnStorage.open_workspace(actor, opening(actor, daily, %{workspace_id: workspace.id}))

    [first, second] =
      for %{kind: "opening"} = row <- Threads.messages(actor, workspace.id), do: row

    one = start!(actor, opening_turn!(actor, workspace, first))

    {:ok, %{workspace: %{workspace_state: "open"}}} =
      TurnStorage.report_workspace(actor, one.id, "done", %{
        fence: one.fence,
        summary: "First done"
      })

    assert state(actor, workspace.id) == "open"

    # The first turn reports its own work once.
    assert {:error, :reported} =
             TurnStorage.report_workspace(actor, one.id, "done", %{
               fence: one.fence,
               summary: "again"
             })

    finish!(actor, one)
    two = start!(actor, opening_turn!(actor, workspace, second))

    {:ok, %{workspace: %{workspace_state: "done"}}} =
      TurnStorage.report_workspace(actor, two.id, "done", %{
        fence: two.fence,
        summary: "Second done"
      })

    assert ["First done", "Second done"] = for(report <- reports(actor), do: report.summary)

    assert state(actor, workspace.id) == "done"
  end

  test "a message naming a workspace thread is refused, nothing written, on any thread",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)

    for thread_id <- [daily.id, workspace.id] do
      before = Threads.messages(actor, thread_id)

      assert {:error, :not_addressable} =
               TurnStorage.accept_message(actor, thread_id, %{
                 message: %{
                   author: "aqua",
                   sent_by: "aqua",
                   kind: "report",
                   workspace_id: workspace.id,
                   content: "Done."
                 }
               })

      assert Threads.messages(actor, thread_id) == before
    end

    # The thread's own append names none: what it is handed is not kept.
    {:ok, row} =
      Threads.append(actor, daily.id, %{
        author: "aqua",
        sent_by: "aqua",
        content: "a line",
        workspace_id: workspace.id
      })

    assert row.workspace_id == nil
  end

  # ---------------------------------------------------------------------------
  # A workspace thread's canvas and title, named from a turn
  # ---------------------------------------------------------------------------

  # A turn of `agent` in `thread_id`, accepted and never run.
  defp turn!(actor, thread_id, agent \\ "aqua") do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread_id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "name it"},
        turn: %{agent: agent, requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  defp named(actor, id), do: Map.take(elem(Threads.get(actor, id), 1), [:title, :canvas])

  # A statement the adapter refuses with the threads' CHECK of each kind's
  # own fields, in its own savepoint so the case's transaction goes on:
  # each adapter raises its own error, naming the constraint.
  defp refused_by_check!(id, set \\ [canvas: "t:local.board"]) do
    answer =
      Arca.Repo.transaction(fn ->
        try do
          Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^id), set: set)
        rescue
          e -> Arca.Repo.rollback(Exception.message(e))
        end
      end)

    assert {:error, message} = answer, "#{id} took #{inspect(set)}"
    assert message =~ "threads_kind_whole"
  end

  test "a workspace thread takes a canvas, and a daily or a crew thread is refused one by the table's CHECK",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)
    assert named(actor, workspace.id) == %{title: "Moon report", canvas: nil}
    turn = turn!(actor, daily.id)

    assert {:ok, %{canvas: "t:local.board", title: "Moon report"}} =
             Threads.name_workspace(actor, turn.id, workspace.id, %{
               fence: turn.fence,
               canvas: "t:local.board"
             })

    assert named(actor, workspace.id) == %{title: "Moon report", canvas: "t:local.board"}

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")
    refused_by_check!(daily.id)
    refused_by_check!(crew.id)
    assert named(actor, daily.id).canvas == nil
    assert named(actor, crew.id).canvas == nil
  end

  test "a workspace thread carries tags, and a daily or a crew thread is refused them by the table's CHECK",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily, %{tags: ["moon", "report"]})
    assert {:ok, %{tags: ["moon", "report"]}} = Threads.get(actor, workspace.id)
    assert {:ok, %{tags: nil}} = Threads.get(actor, open!(actor, daily).id)

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    assert {:error, :not_a_workspace} =
             Threads.change_workspace(actor, daily.id, %{tags: ["moon"]})

    assert {:error, :not_a_workspace} =
             Threads.change_workspace(actor, crew.id, %{tags: ["moon"]})

    refused_by_check!(daily.id, tags: ["moon"])
    refused_by_check!(crew.id, tags: ["moon"])

    for id <- [daily.id, crew.id], do: assert({:ok, %{tags: nil}} = Threads.get(actor, id))
  end

  test "a turn names the workspace thread it runs in or one from its daily thread, under its fence, and nothing else",
       %{actor: actor, daily: daily} do
    moon = open!(actor, daily)
    sun = open!(actor, daily, %{title: "Sun report"})
    {:ok, crew} = Threads.crew_thread(actor, sun.id, "planner")
    attrs = %{canvas: "t:local.board", title: "Renamed"}

    name = fn turn, id ->
      Threads.name_workspace(actor, turn.id, id, Map.put(attrs, :fence, turn.fence))
    end

    assert {:error, :not_addressable} = name.(turn!(actor, moon.id), sun.id)
    assert {:error, :not_addressable} = name.(turn!(actor, crew.id, "planner"), sun.id)
    assert {:error, :not_a_workspace} = name.(turn!(actor, daily.id), daily.id)
    assert {:error, :not_found} = name.(turn!(actor, daily.id), "thread_absent")

    late = turn!(actor, sun.id)

    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^late.id), inc: [fence: 1])

    assert {:error, :superseded} = name.(late, sun.id)
    assert named(actor, sun.id) == %{title: "Sun report", canvas: nil}

    assert {:ok, %{title: "Renamed"}} = name.(turn!(actor, sun.id), sun.id)
    assert named(actor, sun.id) == %{title: "Renamed", canvas: "t:local.board"}
  end

  # ---------------------------------------------------------------------------
  # The five statuses: working, needs you, finished, stopped, error
  # ---------------------------------------------------------------------------

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}

  # A workspace thread whose opening's turn already ended, with nothing
  # said of its work, and a turn of Aqua running in it.
  defp at_work!(actor, daily) do
    workspace = open!(actor, daily)
    [opening] = Threads.messages(actor, workspace.id)
    finish!(actor, opening_turn!(actor, workspace, opening))
    {workspace, running!(actor, workspace)}
  end

  defp ended!(actor, turn, status, attrs \\ %{}) do
    TurnStorage.finish(
      actor,
      turn.id,
      status,
      Map.merge(
        %{fence: turn.fence, error: "the model could not be reached"},
        Map.merge(@grant, attrs)
      )
    )
  end

  defp stop!(actor, workspace),
    do: TurnStorage.stop_work(actor, workspace.id, Map.put(@grant, :error, "stopped"))

  # How the turn ended its room's work, on its own row.
  defp ended_as(actor, turn), do: elem(TurnStorage.get(actor, turn.id), 1).ended_as

  defp open_turns(actor, thread_id) do
    {:ok, turns} = TurnStorage.open_turns(actor, thread_id)
    turns
  end

  defp report_outcomes(actor), do: for(r <- reports(actor), do: r.outcome)

  test "Aqua reports its work done; failed and needs_you are no outcome: a thread waits on its person only through a card",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)

    for outcome <- ["failed", "needs_you"] do
      assert {:error, :illegal_transition} =
               TurnStorage.report_workspace(actor, turn.id, outcome, %{fence: turn.fence})
    end

    assert reports(actor) == []

    assert {:ok, %{workspace: %{workspace_state: "done"}, report: row}} =
             TurnStorage.report_workspace(actor, turn.id, "done", %{
               fence: turn.fence,
               summary: "The account is set up."
             })

    # The report is a row of the thread itself, the soul's, of no turn, and
    # nothing is left for a daily thread: no record, no row there.
    assert [%{outcome: "done", summary: "The account is set up."} = report] = reports(actor)
    assert %{thread_id: thread_id, author: "aqua", turn_id: turn_id} = report
    assert {thread_id, turn_id} == {workspace.id, turn.id}
    assert %{kind: "report", sent_by: "aqua", workspace_id: nil} = row
    assert Threads.messages(actor, daily.id) == []

    # The turn reported, read from its own row: it takes no second report.
    assert {:error, :reported} =
             TurnStorage.report_workspace(actor, turn.id, "done", %{fence: turn.fence})

    {:ok, _} = ended!(actor, turn, "completed")
    assert state(actor, workspace.id) == "done"
  end

  for {status, by, state, reported} <- [
        {"completed", nil, "open", nil},
        {"failed", nil, "error", "error"},
        {"uncertain", nil, "error", "error"},
        {"cancelled", :person, "stopped", nil},
        {"cancelled", :recovery, "error", "error"},
        {"cancelled", nil, "open", nil}
      ] do
    @status status
    @by by
    @state state
    @reported reported
    test "a workspace turn that ends #{status} (#{inspect(by)}) with no report leaves it #{state}",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      attrs = if @by, do: %{ended_by: @by}, else: %{}
      assert {:ok, _} = ended!(actor, turn, @status, attrs)

      assert state(actor, workspace.id) == @state

      case @reported do
        nil ->
          assert reports(actor) == []

        outcome ->
          assert [%{outcome: ^outcome, summary: summary, author: "system"}] = reports(actor)
          assert summary == "the model could not be reached"
      end
    end
  end

  # A turn's end is said once in the job: by the line its ender hands the
  # end, whatever its words, else by the server's report.
  for {kind, words} <- [
        {"system", "Aqua stopped at a question: Delete the logs? Its card went to your screens."},
        {"system", "The model refused its key: invalid x-api-key"},
        {"turn_aborted", "the turn was interrupted too many times"}
      ] do
    @kind kind
    @words words
    test "a failed turn whose end carries its own #{kind} line, worded otherwise than its " <>
           "error, has that line and no report row: #{words}",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)

      assert {:ok, %{line: %{kind: @kind, content: @words}, report: nil}} =
               ended!(actor, turn, "failed", %{
                 error: "This turn asks its person first.",
                 line: %{kind: @kind, content: @words}
               })

      assert state(actor, workspace.id) == "error"
      assert reports(actor) == []

      assert [{@kind, @words}] =
               for(
                 %{kind: k, content: c} <- Threads.messages(actor, workspace.id),
                 k in ["system", "turn_aborted"],
                 do: {k, c}
               )
    end
  end

  # A line the turn wrote while it went on says nothing of its end, so
  # an end that carries none is said by the server's report all the same.
  for {kind, words, payload} <- [
        {"turn_aborted", "the server restarted while the assistant was working",
         %{"restarted" => true}},
        {"system",
         "Planner runs on another program now, so it starts over from the thread's posts.", nil}
      ] do
    @kind kind
    @words words
    @payload payload
    test "a turn that wrote a #{kind} line while it went on, then failed with no line, " <>
           "gets the server's report: #{words}",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)

      {:ok, _} =
        TurnStorage.append_turn_row(actor, turn.id, %{
          fence: turn.fence,
          author: "system",
          sent_by: "system",
          kind: @kind,
          content: @words,
          payload: @payload
        })

      assert {:ok, %{line: nil, report: %{kind: "report"}}} = ended!(actor, turn, "failed")
      assert state(actor, workspace.id) == "error"
      assert [%{outcome: "error", summary: "the model could not be reached"}] = reports(actor)
    end
  end

  test "a failed turn that said nothing of its end gets the server's report row, once",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)
    assert {:ok, %{report: %{kind: "report"}}} = ended!(actor, turn, "failed")
    assert state(actor, workspace.id) == "error"
    assert [%{outcome: "error", summary: "the model could not be reached"}] = reports(actor)
  end

  test "a turn's end names who cancelled it on a cancel only, by a name storage knows",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)

    assert {:error, :illegal_transition} = ended!(actor, turn, "cancelled", %{ended_by: :bogus})
    assert {:error, :illegal_transition} = ended!(actor, turn, "failed", %{ended_by: :person})
    assert [_running] = open_turns(actor, workspace.id)
  end

  test "an error a later report answers: new work opens the thread, and its report is what it says",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)
    {:ok, _} = ended!(actor, turn, "failed")
    assert state(actor, workspace.id) == "error"

    again = running!(actor, workspace)
    assert state(actor, workspace.id) == "open"

    {:ok, _} = TurnStorage.report_workspace(actor, again.id, "done", %{fence: again.fence})
    {:ok, _} = ended!(actor, again, "completed")
    assert state(actor, workspace.id) == "done"
    assert report_outcomes(actor) == ["error", "done"]
  end

  test "Aqua's report before the person's post is cleared by it; after it, it is the last word",
       %{actor: actor, daily: daily} do
    # The report first, then the person's post: new work clears it.
    {first, turn} = at_work!(actor, daily)
    {:ok, _} = TurnStorage.report_workspace(actor, turn.id, "done", %{fence: turn.fence})
    {:ok, _} = ended!(actor, turn, "completed")
    assert state(actor, first.id) == "done"
    answer = running!(actor, first)
    assert state(actor, first.id) == "open"
    {:ok, _} = ended!(actor, answer, "completed")
    assert state(actor, first.id) == "open"

    # The person's post first, its turn queued behind Aqua's, then Aqua's
    # report: the thread works while the post's turn waits, and once that
    # ends with nothing said, the report is the last word.
    {:ok, other} = Arca.Test.Days.thread(actor)
    {second, turn} = at_work!(actor, other)

    {:ok, %{turn: post}} =
      TurnStorage.accept_message(actor, second.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "and also"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, _} = TurnStorage.report_workspace(actor, turn.id, "done", %{fence: turn.fence})
    {:ok, _} = ended!(actor, turn, "completed")
    assert state(actor, second.id) == "open"
    {:ok, _} = ended!(actor, post, "cancelled")
    assert state(actor, second.id) == "done"
  end

  test "a card that waits on its person makes the thread read needs you whatever work runs; one hidden in a dismissed group counts for nothing",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)
    assert state(actor, workspace.id) == "open"

    {:ok, [%{id: group}, _question]} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: [
          %{"as" => "g", "title" => "Trip"},
          %{"title" => "Which date?", "inside" => "g", "asks" => "words"}
        ]
      })

    assert [_] = open_turns(actor, workspace.id)
    assert state(actor, workspace.id) == "needs_you"

    {:ok, _} =
      Arca.Cards.send(actor, workspace.id, %{
        frame: workspace.id,
        canvas: "t:alice.board:1.0.0",
        acts: [%{"card" => group, "act" => "dismiss"}],
        person_id: actor.user_id,
        origin: :interactive,
        frame_credential: Arca.Test.Cards.frame!(actor, workspace.id, actor.user_id).id
      })

    assert state(actor, workspace.id) == "open"
    {:ok, _} = ended!(actor, turn, "completed")
    assert state(actor, workspace.id) == "open"
  end

  describe "the person's stop" do
    test "with Aqua running: its turn ends, the thread reads stopped, nothing is reported",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)

      assert {:ok, %{cancelled: [%{turn_id: id, thread_id: thread_id}]}} = stop!(actor, workspace)
      assert {id, thread_id} == {turn.id, workspace.id}
      assert {:ok, %{status: "cancelled"}} = TurnStorage.get(actor, turn.id)
      assert state(actor, workspace.id) == "stopped"
      assert open_turns(actor, workspace.id) == []
      assert reports(actor) == []
    end

    test "with a crew member running and Aqua idle: the member's turn ends with no reply",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      member = running!(actor, child)
      {:ok, _} = ended!(actor, turn, "completed")
      assert state(actor, workspace.id) == "open"

      assert {:ok, %{cancelled: [%{turn_id: id}]}} = stop!(actor, workspace)
      assert id == member.id
      assert state(actor, workspace.id) == "stopped"
      assert open_turns(actor, child.id) == []
      assert {:ok, []} = Arca.Outbox.pending(actor, "crew_delivery", "crew_reply")
      assert reports(actor) == []
    end

    test "with Aqua and a crew member running: all ends",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      member = running!(actor, child)

      assert {:ok, %{cancelled: cancelled}} = stop!(actor, workspace)
      assert Enum.sort(Enum.map(cancelled, & &1.turn_id)) == Enum.sort([turn.id, member.id])
      assert state(actor, workspace.id) == "stopped"
      assert reports(actor) == []
    end

    test "each turn it ends that had started leaves the line that names who stopped it; " <>
           "a queued one leaves none",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      member = running!(actor, child)

      {:ok, %{turn: %{status: "accepted"}}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "and also"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      assert {:ok, %{aborted: aborted}} = stop!(actor, workspace)

      lines = fn thread_id ->
        for %{kind: "turn_aborted"} = row <- Threads.messages(actor, thread_id),
            do: {row.turn_id, row.content, Threads.payload(row)["stopped_by"]}
      end

      assert lines.(workspace.id) == [{turn.id, "stopped", actor.user_id}]
      assert lines.(child.id) == [{member.id, "stopped", actor.user_id}]

      assert Enum.sort(Enum.map(aborted, &{&1.thread_id, &1.id})) ==
               Enum.sort(
                 for thread_id <- [workspace.id, child.id],
                     %{kind: "turn_aborted", id: id} <- Threads.messages(actor, thread_id),
                     do: {thread_id, id}
               )
    end

    test "whether work remains is what a stop would end: not at rest though it reads open, " <>
           "while a crew member works under it, never in a daily thread",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      assert TurnStorage.stop_ends?(actor, workspace.id)

      {:ok, _} = ended!(actor, turn, "completed")
      assert state(actor, workspace.id) == "open"
      refute TurnStorage.stop_ends?(actor, workspace.id)

      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      _member = running!(actor, child)
      assert TurnStorage.stop_ends?(actor, workspace.id)

      _daily_turn = running!(actor, daily)
      refute TurnStorage.stop_ends?(actor, daily.id)
    end

    test "the Stop is offered for every turn it ends, one that reported and a page's call " <>
           "alike; a page's call alone keeps no archive back",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily)
      [opening] = Threads.messages(actor, workspace.id)
      reported = start!(actor, opening_turn!(actor, workspace, opening))

      {:ok, _} =
        TurnStorage.report_workspace(actor, reported.id, "done", %{
          fence: reported.fence,
          summary: "done"
        })

      assert TurnStorage.stop_ends?(actor, workspace.id)
      assert {:ok, %{cancelled: [%{turn_id: id}]}} = stop!(actor, workspace)
      assert id == reported.id
      refute TurnStorage.stop_ends?(actor, workspace.id)

      {:ok, %{turn: %{id: page}}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: "aqua", sent_by: "aqua", kind: "page_call", content: "invoke"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      assert TurnStorage.stop_ends?(actor, workspace.id)
      assert {:ok, %{archived_at: %DateTime{}}} = Threads.archive(actor, workspace.id)
      assert {:ok, %{cancelled: [%{turn_id: ^page}]}} = stop!(actor, workspace)
      refute TurnStorage.stop_ends?(actor, workspace.id)
    end

    test "with an opening queued: it starts nothing after, and the thread reads stopped",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily)
      [opening] = Threads.messages(actor, workspace.id)
      assert state(actor, workspace.id) == "open"

      assert {:ok, %{cancelled: []}} = stop!(actor, workspace)
      assert state(actor, workspace.id) == "stopped"
      assert {:ok, %{status: "expired"}} = Threads.get_message(actor, opening.id)

      assert {:error, :opening_ended} =
               TurnStorage.accept_message(actor, workspace.id, %{
                 message: %{author: actor.user_id, sent_by: "person", content: opening.content},
                 opening_id: opening.id,
                 turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
               })

      assert open_turns(actor, workspace.id) == []
    end

    test "with an opening delivered before it: the opening's turn is stopped with the rest",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily)
      [opening] = Threads.messages(actor, workspace.id)
      turn = opening_turn!(actor, workspace, opening)

      assert {:ok, %{cancelled: [%{turn_id: id}]}} = stop!(actor, workspace)
      assert id == turn.id
      assert state(actor, workspace.id) == "stopped"
      assert open_turns(actor, workspace.id) == []
    end

    test "a stop that finds nothing to end changes nothing", %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      {:ok, _} = TurnStorage.report_workspace(actor, turn.id, "done", %{fence: turn.fence})
      {:ok, _} = ended!(actor, turn, "completed")
      assert state(actor, workspace.id) == "done"

      assert {:ok, %{cancelled: []}} = stop!(actor, workspace)
      assert state(actor, workspace.id) == "done"
    end

    test "the person's post after a stop is new work", %{actor: actor, daily: daily} do
      {workspace, _turn} = at_work!(actor, daily)
      {:ok, _} = stop!(actor, workspace)

      _again = running!(actor, workspace)
      assert state(actor, workspace.id) == "open"
    end

    test "only a workspace thread's work is stopped this way", %{actor: actor, daily: daily} do
      assert {:error, :not_a_workspace} = stop!(actor, daily)
    end
  end

  describe "a stop and a crew member's work, either way round" do
    # A request of the workspace thread to `member`, waiting for its answer.
    defp asked!(actor, workspace, member) do
      {:ok, %{message: row}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: member,
            status: "pending",
            content: "plan it"
          },
          request: %{
            member: member,
            task: "plan it",
            tools: nil,
            options: %{},
            person_id: actor.user_id,
            origin: :interactive
          }
        })

      row
    end

    defp deliver(actor, workspace, child, request) do
      TurnStorage.accept_message(actor, child.id, %{
        message: %{
          author: actor.user_id,
          sent_by: request.sent_by,
          addressee: child.agent,
          content: request.content,
          payload: %{"request_id" => request.id}
        },
        turn: %{agent: child.agent, requested_by: actor.user_id, origin: :interactive},
        reply_address: %{asking_thread_id: workspace.id, request_id: request.id}
      })
    end

    # The member's answer landing on its room, which wakes Aqua there.
    defp answer(actor, workspace, request) do
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: request.addressee,
          addressee: "aqua",
          reply_to: request.id,
          outcome: "done",
          content: "the plan"
        },
        answers: [request.id],
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })
    end

    test "a request delivered before the stop: its turn is stopped with the rest",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      request = asked!(actor, workspace, "planner")
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      {:ok, %{turn: member}} = deliver(actor, workspace, child, request)
      {:ok, _} = ended!(actor, turn, "completed")

      assert {:ok, %{cancelled: [%{turn_id: id}]}} = stop!(actor, workspace)
      assert id == member.id
      assert state(actor, workspace.id) == "stopped"
      assert {:ok, %{status: "expired"}} = Threads.get_message(actor, request.id)
    end

    test "a request delivered after the stop lands nothing", %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      request = asked!(actor, workspace, "planner")
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      {:ok, _} = ended!(actor, turn, "completed")
      assert state(actor, workspace.id) == "open"

      {:ok, _} = stop!(actor, workspace)
      assert state(actor, workspace.id) == "stopped"
      assert {:ok, %{status: "expired"}} = Threads.get_message(actor, request.id)
      assert {:error, :request_ended} = deliver(actor, workspace, child, request)
      assert open_turns(actor, child.id) == []
    end

    test "an answer that lands before the stop wakes Aqua, whose turn the stop ends",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      request = asked!(actor, workspace, "planner")
      {:ok, _} = ended!(actor, turn, "completed")
      assert {:ok, %{turn: %{id: woken}}} = answer(actor, workspace, request)

      assert {:ok, %{cancelled: [%{turn_id: ^woken}]}} = stop!(actor, workspace)
      assert state(actor, workspace.id) == "stopped"
    end

    test "an answer on its way when the stop lands is a row and wakes nothing",
         %{actor: actor, daily: daily} do
      {workspace, turn} = at_work!(actor, daily)
      request = asked!(actor, workspace, "planner")
      {:ok, _} = ended!(actor, turn, "completed")
      {:ok, _} = stop!(actor, workspace)

      assert {:ok, %{message: row, turn: nil}} = answer(actor, workspace, request)
      assert row.reply_to == request.id
      assert open_turns(actor, workspace.id) == []
      assert state(actor, workspace.id) == "stopped"
    end
  end

  test "an opening refused for good ends it and reports an error with no turn, once",
       %{actor: actor, daily: daily} do
    workspace = open!(actor, daily)
    [opening] = Threads.messages(actor, workspace.id)

    refuse = fn ->
      TurnStorage.refuse_opening(actor, workspace.id, opening.id, %{
        summary: "the work could not start (a limit was reached)"
      })
    end

    assert {:ok, %{workspace: %{workspace_state: "error"}, report: row}} = refuse.()
    assert {:ok, %{status: "error"}} = Threads.get_message(actor, opening.id)

    assert [%{outcome: "error", turn_id: nil, author: "system", thread_id: thread_id} = report] =
             reports(actor)

    assert thread_id == workspace.id
    assert report.summary == "the work could not start (a limit was reached)"
    assert row.thread_id == workspace.id
    assert Threads.messages(actor, daily.id) == []
    assert {:error, :opening_ended} = refuse.()
    assert length(reports(actor)) == 1

    assert {:error, :opening_ended} =
             TurnStorage.accept_message(actor, workspace.id, %{
               message: %{author: actor.user_id, sent_by: "person", content: opening.content},
               opening_id: opening.id,
               turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
             })
  end

  test "an opening refused after a report of earlier work since it was written ends on its own row alone",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)

    {:ok, _again} =
      TurnStorage.open_workspace(actor, opening(actor, daily, %{workspace_id: workspace.id}))

    opening =
      Enum.find(
        Threads.messages(actor, workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    {:ok, _} =
      TurnStorage.report_workspace(actor, turn.id, "done", %{fence: turn.fence, summary: "Done."})

    {:ok, _} = ended!(actor, turn, "completed")
    assert state(actor, workspace.id) == "open"

    assert {:ok, %{workspace: %{workspace_state: "done"}, report: nil}} =
             TurnStorage.refuse_opening(actor, workspace.id, opening.id, %{
               summary: "the work could not start"
             })

    assert {:ok, %{status: "error"}} = Threads.get_message(actor, opening.id)
    assert state(actor, workspace.id) == "done"
    assert report_outcomes(actor) == ["done"]
  end

  test "an opening refused after a newer post's report leaves that report the thread's word", %{
    actor: actor,
    daily: daily
  } do
    workspace = open!(actor, daily)
    [opening] = Threads.messages(actor, workspace.id)
    newer = running!(actor, workspace)

    assert {:ok, _} =
             TurnStorage.report_workspace(actor, newer.id, "done", %{
               fence: newer.fence,
               summary: "New work finished"
             })

    assert {:ok, _} = ended!(actor, newer, "completed")
    assert ended_as(actor, newer) == "done"

    assert {:ok, _} =
             TurnStorage.refuse_opening(actor, workspace.id, opening.id, %{
               summary: "old delivery refused"
             })

    assert state(actor, workspace.id) == "done"
  end

  test "an answer to a request the stop ended opens no turn after new work reopens the thread",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)
    request = asked!(actor, workspace, "planner")
    assert {:ok, _} = ended!(actor, turn, "completed")
    assert {:ok, _} = stop!(actor, workspace)
    assert {:ok, %{status: "expired"}} = Threads.get_message(actor, request.id)
    _newer = running!(actor, workspace)
    assert state(actor, workspace.id) == "open"
    assert {:ok, %{message: row, turn: nil}} = answer(actor, workspace, request)
    assert row.reply_to == request.id
  end

  test "an answer to a request the stop ended steers no turn running after new work reopens the thread",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)
    request = asked!(actor, workspace, "planner")
    assert {:ok, _} = ended!(actor, turn, "completed")
    assert {:ok, _} = stop!(actor, workspace)
    newer = running!(actor, workspace)

    assert {:ok, %{message: row, turn: nil}} =
             TurnStorage.accept_message(actor, workspace.id, %{
               message: %{
                 author: "aqua",
                 sent_by: "planner",
                 addressee: "aqua",
                 reply_to: request.id,
                 outcome: "done",
                 content: "the plan"
               },
               answers: [request.id],
               steer_turn_id: newer.id
             })

    assert {row.reply_to, row.turn_id} == {request.id, nil}
    refute TurnStorage.steer_pending?(actor, newer.id)
    assert {:ok, %{status: "expired"}} = Threads.get_message(actor, request.id)
  end

  test "an opening stamped ahead of the report written after it leaves that report the thread's word",
       %{actor: actor, daily: daily} do
    {workspace, turn} = at_work!(actor, daily)

    {:ok, _} =
      TurnStorage.open_workspace(actor, opening(actor, daily, %{workspace_id: workspace.id}))

    opening =
      Enum.find(
        Threads.messages(actor, workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    # The opening's writer's clock ahead of the database's.
    from(m in Arca.Schemas.Message,
      where: m.athanor_id == ^actor.athanor_id and m.id == ^opening.id
    )
    |> Arca.Repo.update_all(set: [inserted_at: DateTime.add(opening.inserted_at, 300, :second)])

    {:ok, _} =
      TurnStorage.report_workspace(actor, turn.id, "done", %{
        fence: turn.fence,
        summary: "Done after the opening."
      })

    {:ok, _} = ended!(actor, turn, "completed")
    assert ended_as(actor, turn) == "done"

    {:ok, _} =
      TurnStorage.refuse_opening(actor, workspace.id, opening.id, %{
        summary: "old opening refused"
      })

    assert state(actor, workspace.id) == "done"
    assert report_outcomes(actor) == ["done"]
  end

  test "an opening stamped behind the report written before it is refused with its error", %{
    actor: actor,
    daily: daily
  } do
    {workspace, turn} = at_work!(actor, daily)

    {:ok, _} =
      TurnStorage.report_workspace(actor, turn.id, "done", %{
        fence: turn.fence,
        summary: "Old work done."
      })

    {:ok, _} = ended!(actor, turn, "completed")

    {:ok, _} =
      TurnStorage.open_workspace(actor, opening(actor, daily, %{workspace_id: workspace.id}))

    opening =
      Enum.find(
        Threads.messages(actor, workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    # The opening's writer's clock behind the database's.
    from(m in Arca.Schemas.Message,
      where: m.athanor_id == ^actor.athanor_id and m.id == ^opening.id
    )
    |> Arca.Repo.update_all(set: [inserted_at: DateTime.add(opening.inserted_at, -300, :second)])

    assert state(actor, workspace.id) == "open"

    {:ok, _} =
      TurnStorage.refuse_opening(actor, workspace.id, opening.id, %{
        summary: "new work could not start"
      })

    assert state(actor, workspace.id) == "error"
    assert report_outcomes(actor) == ["done", "error"]
  end

  describe "an opening refused for good, by the thread's own order" do
    defp refuse(actor, workspace, opening) do
      TurnStorage.refuse_opening(actor, workspace.id, opening.id, %{
        summary: "the work could not start"
      })
    end

    defp asked_again!(actor, daily, workspace) do
      {:ok, _} =
        TurnStorage.open_workspace(actor, opening(actor, daily, %{workspace_id: workspace.id}))

      workspace.id
      |> then(&Threads.messages(actor, &1))
      |> Enum.filter(&(&1.kind == "opening" and is_nil(&1.turn_id) and is_nil(&1.status)))
      |> List.last()
    end

    test "of several openings, only the newest that is still the newest word speaks, in either order",
         %{actor: actor, daily: daily} do
      # The older refused first, then the newer.
      {first, turn} = at_work!(actor, daily)
      older = asked_again!(actor, daily, first)
      newer = asked_again!(actor, daily, first)
      {:ok, _} = ended!(actor, turn, "cancelled")

      {:ok, _} = refuse(actor, first, older)
      assert state(actor, first.id) == "open"
      assert reports(actor) == []
      {:ok, _} = refuse(actor, first, newer)
      assert state(actor, first.id) == "error"
      assert report_outcomes(actor) == ["error"]

      # The newer refused first, then the older: its refusal is past.
      {:ok, other} = Arca.Test.Days.thread(actor)
      {second, turn} = at_work!(actor, other)
      older = asked_again!(actor, other, second)
      newer = asked_again!(actor, other, second)
      {:ok, _} = ended!(actor, turn, "cancelled")

      {:ok, _} = refuse(actor, second, newer)
      {:ok, _} = refuse(actor, second, older)
      assert {:ok, %{status: "error"}} = Threads.get_message(actor, older.id)
      assert state(actor, second.id) == "error"
      assert report_outcomes(actor) == ["error", "error"]
    end

    test "a stop or an error written with no report since the opening is the thread's later word",
         %{actor: actor, daily: daily} do
      # The person's stop of the running turn, after the opening.
      {stopped, turn} = at_work!(actor, daily)
      waiting = asked_again!(actor, daily, stopped)
      {:ok, _} = ended!(actor, turn, "cancelled", %{ended_by: :person})
      assert ended_as(actor, turn) == "stopped"

      {:ok, _} = refuse(actor, stopped, waiting)
      assert state(actor, stopped.id) == "stopped"
      assert reports(actor) == []

      # An error whose turn's stored origin reads as none: its report is a
      # row of the thread itself, which needs nobody's identity, so it is
      # told all the same, and the refusal after it adds none.
      {:ok, other} = Arca.Test.Days.thread(actor)
      {failed, turn} = at_work!(actor, other)
      waiting = asked_again!(actor, other, failed)

      {1, _} =
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id)
        |> Arca.Repo.update_all(set: [origin: "hand-edited"])

      {:ok, _} = ended!(actor, turn, "cancelled", %{ended_by: :recovery})
      assert ended_as(actor, turn) == "error"
      assert [%{outcome: "error", thread_id: told}] = reports(actor)
      assert told == failed.id

      {:ok, _} = refuse(actor, failed, waiting)
      assert state(actor, failed.id) == "error"
      assert [%{thread_id: ^told}] = reports(actor)
    end

    test "a report or a person's post either side of the refusal: the later word stands",
         %{actor: actor, daily: daily} do
      # The refusal first, then the running turn's report: the report stands.
      {first, turn} = at_work!(actor, daily)
      waiting = asked_again!(actor, daily, first)
      {:ok, _} = refuse(actor, first, waiting)
      {:ok, _} = TurnStorage.report_workspace(actor, turn.id, "done", %{fence: turn.fence})
      {:ok, _} = ended!(actor, turn, "completed")
      assert state(actor, first.id) == "done"
      assert report_outcomes(actor) == ["error", "done"]

      # The refusal first, then the person's post: new work clears it.
      {:ok, other} = Arca.Test.Days.thread(actor)
      {second, turn} = at_work!(actor, other)
      waiting = asked_again!(actor, other, second)
      {:ok, _} = ended!(actor, turn, "cancelled")
      {:ok, _} = refuse(actor, second, waiting)
      assert state(actor, second.id) == "error"
      _post = running!(actor, second)
      assert state(actor, second.id) == "open"
    end
  end
end
