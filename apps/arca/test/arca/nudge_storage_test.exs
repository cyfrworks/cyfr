# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.NudgeStorageTest do
  @moduledoc """
  The nudge of a workspace thread whose work is in flight and silent, at
  its owner: decided afresh under the thread's lock from the rows and the
  database's clock, each write placed before and after the one it races. Quiet periods are made by moving the
  rows' stamps back, never by waiting.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{Execution, Message, Question, Thread, Turn, TurnStep}
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}
  @quiet 15 * 60
  @most 3

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, claim} =
      Arca.JobClaims.claim(
        Arca.Test.SuiteBoot.instance(),
        "aqua_nudge",
        actor.athanor_id,
        "boot_test",
        60_000
      )

    {:ok, slot} = Arca.ControlPlane.member_slot(Arca.Test.SuiteBoot.instance())
    {:ok, actor: actor, daily: daily, held: %{claim: claim, slot: slot}}
  end

  # ---- fixtures ------------------------------------------------------------

  defp open!(actor, daily) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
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
      })

    workspace
  end

  # A workspace thread whose opening's turn ended with nothing said of its
  # work: it reads `open` with nothing in flight.
  defp at_rest!(actor, daily) do
    workspace = open!(actor, daily)
    [opening] = Threads.messages(actor, workspace.id)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    cancel!(actor, turn)
    workspace
  end

  # A thread at rest whose Aqua asked a crew member and has not heard
  # back: its silence is what a nudge is for, with no turn open there.
  defp waiting!(actor, daily) do
    workspace = at_rest!(actor, daily)
    asked!(actor, workspace)
    workspace
  end

  # Aqua's request of a crew member, still waiting for its answer.
  defp asked!(actor, workspace) do
    {:ok, %{message: request}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: "reviewer",
          status: "pending",
          content: "check the dates"
        }
      })

    request
  end

  # A turn of Aqua's accepted on a person's post in `thread`, started.
  defp running!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: thread.agent || "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    start!(actor, turn)
  end

  # An accepted turn started under its athanor's standing, as the loop
  # starts one.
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

  defp cancel!(actor, turn) do
    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "cancelled", Map.merge(@grant, %{fence: turn.fence}))
  end

  # A turn's loop ends it, its answer given.
  defp completed!(actor, turn) do
    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "completed", Map.merge(@grant, %{fence: turn.fence}))
  end

  # A model step of `turn`, as a round opens one: it carries what the turn
  # has read by then.
  defp model_step!(actor, turn, key) do
    {:ok, step} =
      TurnStorage.put_step(actor, turn.id, %{
        kind: "model",
        purpose: "chat",
        idempotency_key: "model:#{key}",
        fence: turn.fence
      })

    step
  end

  # A tool call of `turn`, run and closed.
  defp tool_step!(actor, turn, key) do
    {:ok, step} =
      TurnStorage.put_step(actor, turn.id, %{
        kind: "tool",
        tool: "files",
        action: "read",
        idempotency_key: "tool:#{key}",
        fence: turn.fence
      })

    now = DateTime.utc_now()

    from(s in TurnStep, where: s.id == ^step.id)
    |> Arca.Repo.update_all(
      set: [dispatch_state: "closed", outcome: "ok", started_at: now, ended_at: now]
    )
  end

  # The model's answer, which closes its step.
  defp answered!(actor, turn, step) do
    {:ok, _} =
      TurnStorage.commit_events(
        actor,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:text, %{text: "Still waiting on the build."}},
            {:usage,
             %{"models" => [%{"model" => "m", "counts" => %{}}], "accounting" => "complete"}},
            {:stop, "end_turn"}
          ],
          position: {:step, step.id}
        }
      )
  end

  # Aqua's card that asks the person, and its report that its own work is
  # done: the thread reads `needs_you` while the card waits, whatever else
  # remains to run.
  defp needs_you!(actor, turn) do
    {:ok, [_]} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: [%{"title" => "Which date?", "asks" => "words"}]
      })

    {:ok, _} =
      TurnStorage.report_workspace(actor, turn.id, "done", %{
        fence: turn.fence,
        summary: "Asked which date."
      })
  end

  # The person's answer in a workspace thread: their canvas dismisses each
  # card that waits on them, which ends the wait on them, and their post
  # there is new work.
  defp answer!(actor, workspace) do
    dismissed!(actor, workspace)

    {:ok, _} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "The first."}
      })
  end

  defp dismissed!(actor, workspace) do
    waiting =
      from(m in Message,
        where: m.athanor_id == ^actor.athanor_id and m.thread_id == ^workspace.id,
        where: m.kind == "card" and is_nil(m.card_id) and m.status == "pending",
        select: m.id
      )
      |> Arca.Repo.all()

    for id <- waiting do
      {:ok, _} =
        Arca.Cards.send(actor, workspace.id, %{
          frame: workspace.id,
          canvas: "t:alice.board:1.0.0",
          acts: [%{"card" => id, "act" => "dismiss"}],
          person_id: actor.user_id,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(actor, workspace.id, actor.user_id).id
        })
    end
  end

  defp stop!(actor, workspace),
    do: TurnStorage.stop_work(actor, workspace.id, Map.put(@grant, :error, "stopped"))

  # Everything the athanor's rows say happened, moved back past the quiet
  # period, in the order it happened: the period passes without a wait.
  defp aged!(actor) do
    for {schema, fields} <- [
          {Message, [:inserted_at, :resolved_at]},
          {Turn, [:accepted_at, :ended_at]},
          {TurnStep, [:started_at, :ended_at]},
          {Question, [:opened_at, :decided_at, :deadline]}
        ],
        [key] = schema.__schema__(:primary_key),
        field <- fields,
        %{^field => %DateTime{} = at} = row <-
          Arca.Repo.all(from(r in schema, where: r.athanor_id == ^actor.athanor_id)) do
      earlier = DateTime.add(at, -(@quiet + 60), :second)

      from(r in schema, where: field(r, ^key) == ^Map.fetch!(row, key))
      |> Arca.Repo.update_all(set: [{field, earlier}])
    end

    :ok
  end

  # `turn`'s program asks its person, as its attendant's batch commits it.
  defp program_asks!(actor, turn),
    do: from_program!(actor, turn, 1, {:question, program_question(turn)})

  # The program took its person's reply.
  defp program_answered!(actor, turn, _asked),
    do:
      from_program!(actor, turn, 2, {:replied, %{question: "q1", status: "answered", said: "A"}})

  defp from_program!(actor, turn, seq, event) do
    scope = %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}}

    {:ok, %{rows: [row]}} =
      TurnStorage.commit_events(actor, scope, %{
        events: [event],
        position:
          {:session,
           %{
             generation: 0,
             row_id: "prg_q",
             epoch: 1,
             boot: "boot-1",
             seq: seq,
             hello: seq == 1,
             silence_ms: 60_000
           }}
      })

    row
  end

  defp program_question(turn) do
    %{
      question: "q1",
      kind: "choice",
      text: "Which one?",
      decline: false,
      options: [%{"id" => "a", "label" => "A", "is" => "other"}],
      gen: 0,
      boot: "boot-1",
      work: turn.id,
      program: "Claude Code",
      wait_ms: 24 * 60 * 60 * 1_000
    }
  end

  # A permission card of `turn`'s step.
  defp card_of_step!(actor, turn),
    do: permission!(actor, %{turn_id: turn.id, step_id: "stp_1"})

  # A permission card of a run `turn` started.
  defp card_of_run!(actor, turn) do
    id = Prima.UUID7.generate_id("exec")

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        actor.instance,
        %{
          id: id,
          root_execution_id: id,
          reference: "r:acme.tables:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          origin: :interactive
        },
        boot_id: "node@test",
        lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    from(e in Execution, where: e.id == ^id) |> Arca.Repo.update_all(set: [turn_id: turn.id])

    permission!(actor, %{
      execution_id: id,
      attempt_id: attempt.attempt,
      root_execution_id: id,
      ask_no: 1,
      release_digest: Prima.Digest.sha256("release")
    })
  end

  defp permission!(actor, asked_by) do
    {:ok, row} =
      Arca.Questions.admit(
        actor,
        Map.merge(
          %{
            ref: "q_#{System.unique_integer([:positive])}",
            request_digest: String.duplicate("a", 64),
            reagent_ref: "r:acme.tables:1.0.0",
            user_id: actor.user_id,
            line: "tool notes.keep",
            title: "tool",
            summary: "Aqua asks to call notes.keep",
            operation: "notes.keep",
            masked: false,
            caller: "person",
            deadline: DateTime.add(DateTime.utc_now(), 24 * 60 * 60, :second),
            state: "open"
          },
          asked_by
        )
      )

    row
  end

  defp allowed!(actor, _turn, card) do
    {:ok, _} = Arca.Questions.answer(actor, card.ref, "allowed", nil, verify: fn -> :ok end)
  end

  # A card's deadline comes with no answer: the database's clock reads past
  # it.
  defp run_out!(_actor, card) do
    from(q in Question, where: q.ref == ^card.ref)
    |> Arca.Repo.update_all(set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)])
  end

  # The run that asked by `card` ends, which closes the card.
  defp run_ended!(actor, card) do
    {:ok, [_]} =
      Arca.Repo.transaction(fn -> Arca.Questions.close_run!(actor, card.execution_id) end)
  end

  # `turn` calls `aqua.wait` until `until`, and its handler waits.
  defp waits_until!(actor, turn, until) do
    {:ok, step} =
      TurnStorage.put_step(actor, turn.id, %{
        kind: "tool",
        purpose: "chat",
        tool: "aqua",
        action: "wait",
        idempotency_key: "call:wait",
        fence: turn.fence,
        call: %{
          kind: "tool_call",
          content: "aqua.wait",
          payload: %{
            "tool" => "aqua",
            "action" => "wait",
            "arguments" => %{"until" => DateTime.to_iso8601(until)}
          }
        }
      })

    {:ok, _} = TurnStorage.dispatch_step(actor, step.id, Map.put(@grant, :fence, turn.fence))
    step
  end

  # The nudge as the tick sends it, bound to the work the thread's view
  # names as it is sent, unless `extra` binds it to other work.
  defp nudge(actor, workspace, held, extra \\ %{}) do
    TurnStorage.nudge(
      actor,
      workspace.id,
      Map.merge(
        %{
          message: %{content: "Say where it stands."},
          turn: %{
            agent: "aqua",
            requested_by: actor.user_id,
            origin: :interactive,
            options: %{"agent" => "aqua"}
          },
          work: bound(actor, workspace),
          quiet: @quiet,
          most: @most
        },
        Map.merge(held, extra)
      )
    )
  end

  defp bound(actor, workspace) do
    {:ok, %{work: work}} = TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)
    work && work.id
  end

  # A further opening of the workspace thread from the daily thread, under
  # the schedule's narrower origin, not yet delivered.
  defp further_opening!(actor, daily, workspace) do
    TurnStorage.open_workspace(actor, %{
      daily_id: daily.id,
      workspace_id: workspace.id,
      title: "Moon report",
      opened_from: "msg_again",
      opening: %{
        id: Prima.UUID7.generate_id("msg"),
        author: actor.user_id,
        sent_by: "person",
        content: "do the next task",
        payload: %{"ask" => "do the next task"}
      },
      files: fn _thread, _message -> {:ok, []} end,
      person_id: actor.user_id,
      origin: :schedule
    })
  end

  # The further opening, landed and waiting for its own turn.
  defp waiting_opening!(actor, daily, workspace) do
    {:ok, _} = further_opening!(actor, daily, workspace)

    %{turn_id: nil, status: nil} =
      Enum.find(
        Threads.messages(actor, workspace.id),
        &(&1.kind == "opening" and &1.content == "do the next task")
      )
  end

  defp persons(content),
    do: %{author: Arca.Test.Actor.local().user_id, sent_by: "person", content: content}

  defp thread(actor, id), do: elem(Threads.get(actor, id), 1)

  defp nudges(actor, thread_id),
    do: Enum.filter(Threads.messages(actor, thread_id), &(&1.kind == "nudge"))

  # ---- the nudge -----------------------------------------------------------

  describe "the nudge" do
    test "a workspace thread whose crew member was asked and went silent gets one, which opens a turn of its Aqua with none open there; the row is the server's, no post, and reopens nothing",
         %{actor: actor, daily: daily, held: held} do
      workspace = waiting!(actor, daily)
      before = thread(actor, workspace.id)
      {:ok, unread} = Threads.unread(actor, before)

      # Fresh activity: not quiet, nothing written.
      assert {:error, :not_quiet} = nudge(actor, workspace, held)
      assert nudges(actor, workspace.id) == []

      :ok = aged!(actor)

      assert {:ok, %{joined: false, turn: turn, message: row}} = nudge(actor, workspace, held)

      assert %{kind: "nudge", sent_by: "system", author: "system", turn_id: turn_id} = row
      assert turn_id == turn.id
      assert %{status: "accepted", sent_by: "system", agent: "aqua", origin: "interactive"} = turn
      refute Threads.post?(row)

      after_it = thread(actor, workspace.id)
      assert after_it.workspace_state == "open"
      assert Threads.unread(actor, after_it) == {:ok, unread}

      # Its turn is the thread's work, and no second nudge comes while it
      # is unanswered, however quiet the thread is.
      :ok = aged!(actor)
      assert {:error, :unanswered} = nudge(actor, workspace, held)
      assert length(nudges(actor, workspace.id)) == 1
    end

    test "a finished answer never reported done, with nothing in flight, is never nudged, however long it is quiet",
         %{actor: actor, daily: daily, held: held} do
      # Aqua answered and its turn ended, no report and no task card. The
      # thread reads `open`, which says nothing of work in flight.
      answered = at_rest!(actor, daily)
      turn = running!(actor, answered)
      answered!(actor, turn, model_step!(actor, turn, "answer"))
      completed!(actor, turn)

      # Reported done with a task card still open, which reads `open` too.
      carded = at_rest!(actor, daily)
      turn = running!(actor, carded)

      {:ok, [_]} =
        Arca.Cards.put(actor, turn.id, %{
          fence: turn.fence,
          cards: [%{"title" => "Book the stay", "kind" => "task"}]
        })

      {:ok, _} =
        TurnStorage.report_workspace(actor, turn.id, "done", %{
          fence: turn.fence,
          summary: "Set up."
        })

      completed!(actor, turn)

      for workspace <- [answered, carded], _period <- 1..4 do
        :ok = aged!(actor)

        assert {:ok, %{state: "open", due?: false, work: nil}} =
                 TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

        assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)
        assert nudges(actor, workspace.id) == []
        assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)
      end
    end

    test "a turn open and silent is nudged, Aqua's own or a crew member's; one paused on its person is not",
         %{actor: actor, daily: daily, held: held} do
      own = at_rest!(actor, daily)
      turn = running!(actor, own)
      :ok = aged!(actor)
      assert {:ok, %{joined: true, message: %{turn_id: joined}}} = nudge(actor, own, held)
      assert joined == turn.id

      crews = at_rest!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, crews.id, "planner")
      member = running!(actor, child)
      :ok = aged!(actor)
      assert {:ok, %{joined: false, turn: opened}} = nudge(actor, crews, held)
      assert opened.thread_id == crews.id

      # The member's call has an unknown outcome, which its person settles.
      cancel!(actor, start!(actor, opened))
      call = model_step!(actor, member, "c1")
      {:ok, _} = TurnStorage.dispatch_step(actor, call.id, Map.put(@grant, :fence, member.fence))

      {:ok, _} =
        TurnStorage.pause_uncertain(
          actor,
          member.id,
          Map.merge(@grant, %{fence: member.fence, step_id: call.id, generation: 0})
        )

      :ok = aged!(actor)
      assert {:error, :nothing_in_flight} = nudge(actor, crews, held)
    end

    # What a turn may ask its person, and their answer to it.
    @asks [
      program: {:program_asks!, :program_answered!},
      card_of_a_step: {:card_of_step!, :allowed!},
      card_of_a_run: {:card_of_run!, :allowed!}
    ]

    for {what, {ask, answer}} <- @asks do
      test "a turn waiting on its person's answer (#{what}) is not nudged, however long; from the answer the silence is measured again",
           %{actor: actor, daily: daily, held: held} do
        workspace = at_rest!(actor, daily)
        turn = running!(actor, workspace)
        asked = unquote(ask)(actor, turn)

        for _period <- 1..3 do
          :ok = aged!(actor)

          assert {:ok, %{due?: false, work: nil}} =
                   TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

          assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)
        end

        unquote(answer)(actor, turn, asked)
        assert {:error, :not_quiet} = nudge(actor, workspace, held)
        :ok = aged!(actor)
        assert {:ok, %{joined: true}} = nudge(actor, workspace, held)
      end

      test "a crew member's turn waiting on its person (#{what}), with Aqua holding none, opens no turn; another member's silence does",
           %{actor: actor, daily: daily, held: held} do
        workspace = at_rest!(actor, daily)
        # Aqua asked the reviewer, whose turn on it now asks the person.
        asked!(actor, workspace)
        {:ok, child} = Threads.crew_thread(actor, workspace.id, "reviewer")
        unquote(ask)(actor, running!(actor, child))
        :ok = aged!(actor)
        assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)
        assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)

        # The planner's turn is free to run, and silent.
        {:ok, other} = Threads.crew_thread(actor, workspace.id, "planner")
        running!(actor, other)
        :ok = aged!(actor)
        assert {:ok, %{joined: false}} = nudge(actor, workspace, held)
      end
    end

    test "a permission card's wait that ends with no answer ends as an answered one does: the silence is measured from there",
         %{actor: actor, daily: daily, held: held} do
      for {what, card, ended} <- [
            {"a step's, at its deadline", &card_of_step!/2, [&run_out!/2]},
            {"a run's, at its deadline", &card_of_run!/2, [&run_out!/2]},
            {"a run's, left as its run ends", &card_of_run!/2, [&run_out!/2, &run_ended!/2]},
            {"a run's, ended with its run", &card_of_run!/2, [&run_ended!/2]}
          ],
          {whose, member} <- [{"Aqua's turn", nil}, {"a crew member's turn", "reviewer"}] do
        workspace = at_rest!(actor, daily)

        thread =
          if member do
            asked!(actor, workspace)
            {:ok, child} = Threads.crew_thread(actor, workspace.id, member)
            child
          else
            workspace
          end

        asked = card.(actor, running!(actor, thread))
        :ok = aged!(actor)
        assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)

        for ends <- ended, do: ends.(actor, asked)
        assert {what, whose, nudge(actor, workspace, held)} == {what, whose, {:error, :not_quiet}}

        :ok = aged!(actor)
        joined? = is_nil(member)
        assert {:ok, %{joined: ^joined?}} = nudge(actor, workspace, held)
      end
    end

    test "a card of the turn that carried the nudge whose wait ends with no answer earns no other",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      turn = running!(actor, workspace)
      :ok = aged!(actor)
      assert {:ok, %{joined: true}} = nudge(actor, workspace, held)
      {:ok, _} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})
      answered!(actor, turn, model_step!(actor, turn, "answer"))

      run_out!(actor, card_of_run!(actor, turn))
      :ok = aged!(actor)
      assert {:error, :answered} = nudge(actor, workspace, held)
    end

    test "a turn that waits until a time it named is not silent before that time, Aqua's own or a crew member's; from it the silence is measured",
         %{actor: actor, daily: daily, held: held} do
      for member <- [nil, "reviewer"] do
        workspace = at_rest!(actor, daily)

        thread =
          if member do
            asked!(actor, workspace)
            {:ok, child} = Threads.crew_thread(actor, workspace.id, member)
            child
          else
            workspace
          end

        turn = running!(actor, thread)
        step = waits_until!(actor, turn, DateTime.add(DateTime.utc_now(), 3_600, :second))

        for _period <- 1..3 do
          :ok = aged!(actor)
          assert {:error, :not_quiet} = nudge(actor, workspace, held)
        end

        # Its time has come and the turn says nothing: silent once the
        # quiet period has passed from there.
        due!(step, 60)
        assert {:error, :not_quiet} = nudge(actor, workspace, held)
        due!(step, @quiet + 60)
        joined? = is_nil(member)
        assert {:ok, %{joined: ^joined?}} = nudge(actor, workspace, held)
      end
    end

    test "a wait whose turn ended holds nothing: other work gone silent is nudged",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      turn = running!(actor, workspace)
      waits_until!(actor, turn, DateTime.add(DateTime.utc_now(), 3_600, :second))
      cancel!(actor, turn)
      asked!(actor, workspace)
      :ok = aged!(actor)
      assert {:ok, %{joined: false}} = nudge(actor, workspace, held)
    end

    # The time a wait's step named, moved to `ago` seconds past.
    defp due!(step, ago) do
      until = DateTime.utc_now() |> DateTime.add(-ago, :second) |> DateTime.to_iso8601()

      from(m in Message, where: m.id == ^step.message_id)
      |> Arca.Repo.update_all(
        set: [payload: Jason.encode!(%{"arguments" => %{"until" => until}})]
      )
    end

    test "the person's answer to a question of the turn that carried the nudge starts a new stretch",
         %{actor: actor, daily: daily, held: held} do
      for {ask, answer} <- [
            {&program_asks!/2, &program_answered!/3},
            {&card_of_run!/2, &allowed!/3}
          ] do
        workspace = at_rest!(actor, daily)
        turn = running!(actor, workspace)
        :ok = aged!(actor)
        assert {:ok, %{joined: true}} = nudge(actor, workspace, held)
        {:ok, _} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})
        answered!(actor, turn, model_step!(actor, turn, "answer"))
        :ok = aged!(actor)
        assert {:error, :answered} = nudge(actor, workspace, held)

        asked = ask.(actor, turn)
        :ok = aged!(actor)
        assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)
        answer.(actor, turn, asked)
        :ok = aged!(actor)
        assert {:ok, %{joined: true}} = nudge(actor, workspace, held)
      end
    end

    test "a nudge is answered by the model round that carried it, not by one that opened before it",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      turn = running!(actor, workspace)

      # A round opens before the nudge lands, and its answer comes after.
      before = model_step!(actor, turn, "before")
      :ok = aged!(actor)
      assert {:ok, %{joined: true, turn: nil, message: row}} = nudge(actor, workspace, held)
      assert row.turn_id == turn.id

      answered!(actor, turn, before)
      :ok = aged!(actor)
      assert {:error, :unanswered} = nudge(actor, workspace, held)

      # A round whose drain ran before the row landed opens its step after
      # it: its request does not carry the row, so it answers nothing.
      raced = model_step!(actor, turn, "raced")
      assert thread_row(row).resolved_by == nil
      answered!(actor, turn, raced)
      :ok = aged!(actor)
      assert {:error, :unanswered} = nudge(actor, workspace, held)

      # The next round drains it and carries it; until that round's answer
      # lands it is still being answered.
      {:ok, drained} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})
      assert Enum.map(drained, & &1.id) == [row.id]
      carrying = model_step!(actor, turn, "carrying")
      assert thread_row(row).resolved_by == carrying.id
      :ok = aged!(actor)
      assert {:error, :unanswered} = nudge(actor, workspace, held)

      answered!(actor, turn, carrying)
      :ok = aged!(actor)
      assert {:error, :answered} = nudge(actor, workspace, held)
      assert nudges(actor, workspace.id) |> Enum.map(& &1.id) == [row.id]
    end

    test "a quiet stretch is nudged once: nothing the turn that carried the nudge does, its tool calls and its end included, earns another",
         %{actor: actor, daily: daily, held: held} do
      # The turn the nudge opened, and one at work it joined.
      for joined <- [false, true] do
        workspace = waiting!(actor, daily)
        working = if joined, do: running!(actor, workspace)
        :ok = aged!(actor)
        assert {:ok, %{joined: ^joined, turn: opened}} = nudge(actor, workspace, held)
        turn = working || start!(actor, opened)
        {:ok, _} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})

        for key <- ["tool", "done"] do
          answered!(actor, turn, model_step!(actor, turn, key))
          tool_step!(actor, turn, key)
          :ok = aged!(actor)
          assert {:error, :answered} = nudge(actor, workspace, held)
        end

        cancel!(actor, turn)

        for _period <- 1..3 do
          :ok = aged!(actor)

          assert {:ok, %{state: "open", due?: false, work: nil}} =
                   TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

          assert {:error, :answered} = nudge(actor, workspace, held)
        end

        assert length(nudges(actor, workspace.id)) == 1
      end
    end

    test "a person's post, into the turn that carried the nudge too, another turn and a crew member's turn each start a new stretch",
         %{actor: actor, daily: daily, held: held} do
      stretches = [
        post: fn workspace, _turn ->
          {:ok, _} = Threads.append(actor, workspace.id, persons("any news?"))
        end,
        post_into_it: fn workspace, turn ->
          {:ok, %{turn: %{id: into}}} =
            TurnStorage.accept_message(actor, workspace.id, %{
              message: persons("any news?"),
              steer_turn_id: turn.id
            })

          assert into == turn.id
        end,
        crew_turn: fn workspace, _turn ->
          {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
          cancel!(actor, running!(actor, child))
        end
      ]

      for {what, act} <- stretches do
        workspace = waiting!(actor, daily)
        :ok = aged!(actor)
        {:ok, %{turn: opened}} = nudge(actor, workspace, held)
        turn = start!(actor, opened)
        answered!(actor, turn, model_step!(actor, turn, "answer"))
        :ok = aged!(actor)
        assert {:error, :answered} = nudge(actor, workspace, held)

        act.(workspace, turn)
        assert {:error, :not_quiet} = nudge(actor, workspace, held), "#{what} is activity"
        :ok = aged!(actor)
        assert {:ok, _} = nudge(actor, workspace, held), "#{what} starts a stretch"
      end

      other = waiting!(actor, daily)
      :ok = aged!(actor)
      {:ok, %{turn: opened}} = nudge(actor, other, held)
      cancel!(actor, start!(actor, opened))
      cancel!(actor, running!(actor, other))
      :ok = aged!(actor)
      assert {:ok, _} = nudge(actor, other, held)
    end

    test "a thread is nudged no more than the most since a person last posted there, whatever work each nudge starts",
         %{actor: actor, daily: daily, held: held} do
      workspace = waiting!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")

      # Each nudge's turn asks a crew member, whose own turn is a new
      # stretch.
      asked = fn ->
        :ok = aged!(actor)

        with {:ok, %{turn: opened}} <- nudge(actor, workspace, held) do
          cancel!(actor, start!(actor, opened))
          cancel!(actor, running!(actor, child))
          :nudged
        end
      end

      assert for(_ <- 1..@most, do: asked.()) == List.duplicate(:nudged, @most)
      assert {:error, :nudges_spent} = asked.()

      # A turn opened on a line the server writes as the person's: a
      # schedule's, or a page's notice, which keeps the person's origin.
      written = fn origin ->
        {:ok, %{turn: turn}} =
          TurnStorage.accept_message(actor, workspace.id, %{
            message: %{persons("the server's words") | author: "system"},
            turn: %{agent: "aqua", requested_by: actor.user_id, origin: origin}
          })

        start!(actor, turn)
      end

      for origin <- [:schedule, :interactive] do
        cancel!(actor, written.(origin))
        assert {:error, :nudges_spent} = asked.(), "#{origin} is no post of theirs"
      end

      assert length(nudges(actor, workspace.id)) == @most

      # Their act on a card, from the thread's canvas, and their post are.
      asking = written.(:schedule)

      {:ok, [_]} =
        Arca.Cards.put(actor, asking.id, %{
          fence: asking.fence,
          cards: [%{"title" => "Which date?", "asks" => "words"}]
        })

      cancel!(actor, asking)

      for posts <- [
            fn -> dismissed!(actor, workspace) end,
            fn -> {:ok, _} = Threads.append(actor, workspace.id, persons("go on")) end
          ] do
        posts.()
        assert for(_ <- 1..@most, do: asked.()) == List.duplicate(:nudged, @most)
        assert {:error, :nudges_spent} = asked.()
      end

      assert {:ok, %{due?: false}} =
               TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

      # A thread no person has posted in is counted from its start.
      from(m in Message,
        where: m.thread_id == ^workspace.id,
        where: m.sent_by == "person" or not is_nil(m.card_id)
      )
      |> Arca.Repo.update_all(set: [sent_by: "aqua", author: "assistant"])

      assert {:error, :nudges_spent} = asked.()
    end

    test "a nudge whose turn ended unanswered is retired: a stop refuses the nudge, and the stopped one never blocks the next",
         %{actor: actor, daily: daily, held: held} do
      workspace = waiting!(actor, daily)
      :ok = aged!(actor)
      {:ok, %{turn: stopped}} = nudge(actor, workspace, held)

      assert {:ok, %{cancelled: [_]}} = stop!(actor, workspace)
      :ok = aged!(actor)
      assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)

      # New work there asks a crew member again, and goes quiet.
      posted = running!(actor, workspace)
      asked!(actor, workspace)
      cancel!(actor, posted)
      assert thread(actor, workspace.id).workspace_state == "open"
      :ok = aged!(actor)

      assert {:ok, %{turn: turn}} = nudge(actor, workspace, held)
      assert turn.id != stopped.id
      assert {:ok, %{status: "cancelled"}} = TurnStorage.get(actor, stopped.id)
    end

    test "the thread's activity, its crew threads' included, keeps it from quiet; a page's rows, a read mark and a nudge are none",
         %{actor: actor, daily: daily, held: held} do
      workspace = waiting!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")

      activity = [
        post: fn ->
          {:ok, _} =
            Threads.append(actor, workspace.id, %{
              author: "aqua",
              sent_by: "aqua",
              content: "Waiting on the build."
            })
        end,
        crew_post: fn ->
          {:ok, _} =
            Threads.append(actor, child.id, %{
              author: "aqua",
              sent_by: "planner",
              content: "on it"
            })
        end,
        crew_turn: fn -> cancel!(actor, running!(actor, child)) end
      ]

      for {what, act} <- activity do
        :ok = aged!(actor)
        act.()
        assert {:error, :not_quiet} = nudge(actor, workspace, held), "#{what} is activity"
      end

      :ok = aged!(actor)

      {:ok, _} =
        Threads.append(actor, workspace.id, %{
          author: "aqua",
          sent_by: "aqua",
          kind: "page_call",
          content: "{}"
        })

      {:ok, _} = Threads.mark_read(actor, workspace.id, 1_000)
      assert {:ok, _} = nudge(actor, workspace, held)
    end

    test "a page's call in a crew thread under it, and the turn it opens there, are no activity, as they are no work of the thread's",
         %{actor: actor, daily: daily, held: held} do
      workspace = waiting!(actor, daily)
      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")
      :ok = aged!(actor)
      assert {:ok, %{due?: true}} = TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

      {:ok, %{turn: page}} =
        TurnStorage.accept_message(actor, child.id, %{
          message: %{author: "system", sent_by: "system", kind: "page_call", content: "{}"},
          turn: %{agent: "planner", requested_by: actor.user_id, origin: :interactive}
        })

      assert page.status == "accepted"
      assert {:ok, %{workspace_state: "open"}} = Threads.get(actor, workspace.id)
      assert {:ok, %{due?: true}} = TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)
      assert {:ok, _} = nudge(actor, workspace, held)
    end

    test "a delivery to a program brain and the driver's receipt of it are no activity of the thread's",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      turn = running!(actor, Arca.Repo.get!(Arca.Schemas.Thread, workspace.id))
      {:ok, turn} = TurnStorage.pin_program(actor, turn.id, "prg_brain", %{fence: turn.fence})

      {:ok, _start} =
        TurnStorage.put_step(actor, turn.id, %{
          purpose: "brain",
          tool: "program",
          action: "start",
          idempotency_key: TurnStorage.admission_key(turn.id),
          dispatch_state: "dispatched",
          fence: turn.fence
        })

      :ok = aged!(actor)
      {:ok, [post]} = TurnStorage.brain_posts(actor, turn.id)

      {:ok, %{step: step}} =
        TurnStorage.carry(actor, turn.id, %{
          fence: turn.fence,
          deliver: "post",
          row_id: post.id,
          generation: 0,
          silence_ms: 60_000
        })

      {:ok, _} =
        TurnStorage.commit_events(
          actor,
          %{thread: workspace.id, agent: "aqua", turn: %{id: turn.id, fence: turn.fence}},
          %{
            events: [{:took, step.id}],
            position:
              {:session,
               %{
                 generation: 0,
                 boot: "boot-1",
                 seq: 1,
                 hello: true,
                 row_id: "prg_brain",
                 epoch: 1,
                 silence_ms: 60_000,
                 busy: true
               }}
          }
        )

      assert {:ok, _} = nudge(actor, workspace, held)
    end

    test "a step starting is activity; a wait is the person's, not the thread's quiet",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      turn = running!(actor, workspace)
      needs_you!(actor, turn)
      # The report is the turn's last word; its loop then ends it, and the
      # thread only waits on its person.
      cancel!(actor, turn)
      :ok = aged!(actor)
      assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)

      answer!(actor, workspace)
      turn = running!(actor, workspace)
      :ok = aged!(actor)
      step = model_step!(actor, turn, "k2")
      {:ok, _} = TurnStorage.dispatch_step(actor, step.id, Map.put(@grant, :fence, turn.fence))
      assert {:error, :not_quiet} = nudge(actor, workspace, held)
    end

    test "a card that waits on its person while work remains reads needs you and is nudged when quiet; one that only waits is never nudged",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      turn = running!(actor, workspace)

      {:ok, [_]} =
        Arca.Cards.put(actor, turn.id, %{
          fence: turn.fence,
          cards: [%{"title" => "Which date?", "asks" => "words"}]
        })

      assert %{workspace_state: "needs_you"} = thread(actor, workspace.id)

      :ok = aged!(actor)
      assert {:ok, %{due?: true}} = TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)
      assert {:ok, %{joined: true, message: %{turn_id: joined}}} = nudge(actor, workspace, held)
      assert joined == turn.id

      # Nothing left to run: it only waits on its person, which the list
      # and the thread itself say, and nothing nudges it.
      cancel!(actor, turn)
      :ok = aged!(actor)
      assert %{workspace_state: "needs_you"} = thread(actor, workspace.id)
      assert {:ok, %{due?: false}} = TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)
      assert {:error, :nothing_in_flight} = nudge(actor, workspace, held)

      # A request still out to a crew member is work: a nudge opens a turn
      # for it, and that turn's line stands as it starts.
      asked!(actor, workspace)
      :ok = aged!(actor)
      assert {:ok, %{joined: false, turn: opened}} = nudge(actor, workspace, held)
      assert {:ok, true} = TurnStorage.line_stands(actor, opened)
    end

    test "a nudge joins only Aqua's turn that holds the thread; a turn queued and not started leaves it to the next tick",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)

      {:ok, %{turn: queued}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "and this"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      idle = waiting!(actor, daily)
      :ok = aged!(actor)
      assert {:error, :busy} = nudge(actor, workspace, held)

      # Joining alone, as a member that does not hold the thread asks: with
      # nothing to join it opens nothing.
      assert {:error, :nothing_to_join} = nudge(actor, idle, held, %{join_only: true})
      assert nudges(actor, idle.id) == []

      start!(actor, queued)
      :ok = aged!(actor)
      assert {:ok, %{joined: true}} = nudge(actor, workspace, held, %{join_only: true})
    end

    test "a turn queued behind the one that holds the thread never keeps the nudge from it",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      active = running!(actor, workspace)

      {:ok, %{turn: queued}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "next task"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :schedule}
        })

      assert queued.status == "accepted"
      assert thread(actor, workspace.id).active_turn_id == active.id
      :ok = aged!(actor)

      assert {:ok, %{joined: true, message: %{turn_id: joined}}} =
               nudge(actor, workspace, held, %{join_only: true})

      assert joined == active.id
    end

    test "an opening not yet delivered never keeps the nudge from the turn that holds the thread",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      active = running!(actor, workspace)
      assert {:ok, _} = further_opening!(actor, daily, workspace)
      :ok = aged!(actor)

      assert {:ok, %{due?: true, work: %{id: work}}} =
               TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

      assert work == active.id
      assert thread(actor, workspace.id).active_turn_id == active.id
      assert {:ok, %{joined: true, message: %{turn_id: ^work}}} = nudge(actor, workspace, held)
    end

    test "an opening still waiting for its own turn stays out of what the turn a nudge joined reads",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      active = running!(actor, workspace)
      assert active.origin == "interactive"
      opening = waiting_opening!(actor, daily, workspace)
      :ok = aged!(actor)

      assert {:ok, %{joined: true, message: nudged}} = nudge(actor, workspace, held)

      assert {:ok, [%{id: drained}]} =
               TurnStorage.drain_steer(actor, active.id, %{fence: active.fence})

      assert drained == nudged.id
      assert {:ok, rows} = TurnStorage.projection(actor, active.id)
      assert nudged.id in Enum.map(rows, & &1.id)
      refute opening.id in Enum.map(rows, & &1.id)
    end

    test "an opening still waiting for its own turn stays out of what a turn a person's post steered reads",
         %{actor: actor, daily: daily} do
      workspace = at_rest!(actor, daily)
      active = running!(actor, workspace)
      opening = waiting_opening!(actor, daily, workspace)

      {:ok, %{message: post}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "and also this"},
          steer_turn_id: active.id
        })

      assert {:ok, [%{id: drained}]} =
               TurnStorage.drain_steer(actor, active.id, %{fence: active.fence})

      assert drained == post.id
      assert {:ok, rows} = TurnStorage.projection(actor, active.id)
      refute opening.id in Enum.map(rows, & &1.id)
    end

    test "the acceptance binds a nudge's turn only to the work the thread's lock finds",
         %{actor: actor, daily: daily, held: held} do
      # A narrower opening lands after the tick read the work, written by a
      # member whose clock is behind: it is the work now, and no nudge opens
      # a turn beside it under the older turn's authority.
      workspace = waiting!(actor, daily)
      :ok = aged!(actor)

      assert {:ok, %{work: %{id: read, origin: "interactive"}}} =
               TurnStorage.nudge_view(actor, workspace.id, @quiet, @most)

      assert {:ok, _} = further_opening!(actor, daily, workspace)
      :ok = aged!(actor)
      assert {:error, :busy} = nudge(actor, workspace, held, %{work: read})
      assert nudges(actor, workspace.id) == []

      # Another turn of the thread's ran and ended after the read: the
      # nudge bound to the older work lands nothing, and one bound to the
      # work as it stands lands.
      moved = waiting!(actor, daily)
      :ok = aged!(actor)
      {:ok, %{work: %{id: before}}} = TurnStorage.nudge_view(actor, moved.id, @quiet, @most)
      cancel!(actor, running!(actor, moved))
      :ok = aged!(actor)
      assert {:error, :work_moved} = nudge(actor, moved, held, %{work: before})
      assert nudges(actor, moved.id) == []
      assert {:ok, %{joined: false}} = nudge(actor, moved, held)
    end

    test "a paused turn is paused on an uncertain step: it waits for its person, whom a timer never stands in for, and a nudge never joins it",
         %{actor: actor, daily: daily, held: held} do
      held_back = at_rest!(actor, daily)
      other = running!(actor, held_back)
      call = model_step!(actor, other, "c1")
      {:ok, _} = TurnStorage.dispatch_step(actor, call.id, Map.put(@grant, :fence, other.fence))

      {:ok, _} =
        TurnStorage.pause_uncertain(
          actor,
          other.id,
          Map.merge(@grant, %{fence: other.fence, step_id: call.id, generation: 0})
        )

      :ok = aged!(actor)
      assert {:error, :nothing_in_flight} = nudge(actor, held_back, held)
      assert nudges(actor, held_back.id) == []
    end

    test "a claim lost lands nothing", %{actor: actor, daily: daily, held: held} do
      workspace = waiting!(actor, daily)
      :ok = aged!(actor)

      # Its lease ran out: still this holder's row, and nobody's to act on.
      from(c in Arca.Schemas.JobClaim,
        where: c.kind == "aqua_nudge" and c.key == ^actor.athanor_id
      )
      |> Arca.Repo.update_all(set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)])

      assert {:error, :lapsed} = nudge(actor, workspace, held)

      # A peer took it over.
      {:ok, _taken} =
        Arca.JobClaims.claim(
          Arca.Test.SuiteBoot.instance(),
          "aqua_nudge",
          actor.athanor_id,
          "boot_other",
          60_000
        )

      assert {:error, :taken} = nudge(actor, workspace, held)
      assert nudges(actor, workspace.id) == []
      assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)
    end

    test "a stop and a person's post, before and after the nudge's acceptance",
         %{actor: actor, daily: daily, held: held} do
      # Before: the stop's state refuses it; the post is activity.
      stopped = waiting!(actor, daily)

      {:ok, _} =
        TurnStorage.accept_message(actor, stopped.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "hold on"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      {:ok, _} = stop!(actor, stopped)
      :ok = aged!(actor)
      assert {:error, :nothing_in_flight} = nudge(actor, stopped, held)

      posted = waiting!(actor, daily)
      :ok = aged!(actor)

      {:ok, _} =
        Threads.append(actor, posted.id, %{
          author: actor.user_id,
          sent_by: "person",
          content: "any news?"
        })

      assert {:error, :not_quiet} = nudge(actor, posted, held)

      # After: the stop cancels the nudge's turn, and a post queues behind it.
      later = waiting!(actor, daily)
      :ok = aged!(actor)
      {:ok, %{turn: turn}} = nudge(actor, later, held)

      {:ok, %{turn: behind}} =
        TurnStorage.accept_message(actor, later.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "any news?"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      assert behind.id != turn.id
      assert {:ok, %{cancelled: cancelled}} = stop!(actor, later)
      assert Enum.sort(Enum.map(cancelled, & &1.turn_id)) == Enum.sort([turn.id, behind.id])
      assert thread(actor, later.id).workspace_state == "stopped"
    end

    test "a nudge's turn asks, as it starts, whether work is still in flight without it",
         %{actor: actor, daily: daily, held: held} do
      workspace = at_rest!(actor, daily)
      request = asked!(actor, workspace)
      :ok = aged!(actor)
      {:ok, %{turn: turn}} = nudge(actor, workspace, held)
      assert {:ok, true} = TurnStorage.line_stands(actor, turn)

      # The crew member answers while the nudge's turn waits to start:
      # nothing is left to check on.
      {:ok, _} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{
            author: "aqua",
            sent_by: "reviewer",
            addressee: "aqua",
            reply_to: request.id,
            content: "The dates hold."
          },
          answers: [request.id]
        })

      assert {:ok, false} = TurnStorage.line_stands(actor, turn)
      assert {:ok, true} = TurnStorage.line_stands(actor, running!(actor, daily))
    end
  end

  defp thread_row(row), do: Arca.Repo.get!(Message, row.id)

  # ---- the archive ---------------------------------------------------------

  describe "an archived thread" do
    defp archive!(id) do
      from(c in Thread, where: c.id == ^id)
      |> Arca.Repo.update_all(set: [archived_at: DateTime.utc_now()])
    end

    test "is neither a candidate nor nudged, and a nudge's turn that starts late does not stand",
         %{actor: actor, daily: daily, held: held} do
      archived = waiting!(actor, daily)
      kept = waiting!(actor, daily)
      :ok = aged!(actor)
      {:ok, %{turn: turn}} = nudge(actor, kept, held)

      archive!(archived.id)
      archive!(kept.id)

      assert {:error, :thread_archived} = nudge(actor, archived, held)
      assert nudges(actor, archived.id) == []
      assert {:ok, false} = TurnStorage.line_stands(actor, turn)

      {:ok, rows} =
        TurnStorage.nudge_candidates(Arca.Test.SuiteBoot.instance(), {actor.athanor_id, ""}, 100)

      refute Enum.any?(rows, &(&1.id in [archived.id, kept.id]))

      assert {:ok, %{due?: false}} = TurnStorage.nudge_view(actor, archived.id, @quiet, @most)

      assert thread(actor, archived.id).archived_at
    end
  end

  # ---- the reads -----------------------------------------------------------

  test "the candidates are the CYFR's working and waiting workspace threads, a page at a time; " <>
         "one in error is none",
       %{actor: actor, daily: daily} do
    ids = for _ <- 1..3, do: at_rest!(actor, daily).id
    done = open!(actor, daily)
    broken = open!(actor, daily)

    from(c in Thread, where: c.id == ^done.id)
    |> Arca.Repo.update_all(set: [workspace_state: "done"])

    from(c in Thread, where: c.id == ^broken.id)
    |> Arca.Repo.update_all(set: [workspace_state: "error"])

    mine = fn rows -> for %{athanor_id: a, id: id} <- rows, a == actor.athanor_id, do: id end

    {:ok, first} =
      TurnStorage.nudge_candidates(Arca.Test.SuiteBoot.instance(), {actor.athanor_id, ""}, 2)

    last = List.last(first)

    {:ok, rest} =
      TurnStorage.nudge_candidates(Arca.Test.SuiteBoot.instance(), {last.athanor_id, last.id}, 2)

    assert Enum.sort(mine.(first) ++ mine.(rest)) == Enum.sort(ids)
    refute done.id in mine.(first ++ rest)
    refute broken.id in mine.(first ++ rest)
  end
end
