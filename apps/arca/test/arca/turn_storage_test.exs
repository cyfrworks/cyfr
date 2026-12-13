# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.TurnStorageTest do
  @moduledoc """
  The turn store owns persistence and the transactional guards, not
  policy: its vocabulary is `Prima.TurnState`'s, it keeps no recovery cap
  of its own, and the limit a turn is held to is the one its row stores,
  written from the caller's policy when the turn starts.
  """

  use ExUnit.Case, async: false

  alias Arca.Schemas.Turn
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}

  describe "the vocabulary and the policy" do
    test "every transaction takes the write lock through the locking helper" do
      source = File.read!(Path.expand("../../lib/arca/turn_storage.ex", __DIR__))

      refute source =~ "Arca.Repo.transaction(",
             "a turn transition opens its transaction with Arca.Repo.locking_transaction/2"
    end
  end

  describe "the stored limit" do
    setup tags do
      Arca.Test.Sandbox.setup!(tags)
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      {:ok, thread} = Arca.Test.Days.thread(actor)
      {:ok, actor: actor, thread: thread}
    end

    test "an accepted turn stores none; its start stores the caller's",
         %{actor: actor, thread: thread} do
      turn = accept!(actor, thread)
      assert turn.recovery_limit == nil

      {:ok, started} =
        TurnStorage.start(actor, turn.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence,
          recovery_limit: 5
        })

      assert started.recovery_limit == 5
    end
  end

  describe "the runner" do
    setup tags do
      Arca.Test.Sandbox.setup!(tags)
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      {:ok, thread} = Arca.Test.Days.thread(actor)
      {:ok, actor: actor, thread: thread}
    end

    test "an accepted turn runs under the slot its transaction verified", %{
      actor: actor,
      thread: thread
    } do
      slot = Arca.Test.Lease.hold!()
      assert accept!(actor, thread).runner_id == slot.owner
    end

    test "under a slot a successor took, nothing is accepted and no turn names the ended " <>
           "opening as its runner",
         %{actor: actor, thread: thread} do
      slot = Arca.Test.Lease.hold!()
      before = length(Threads.messages(actor, thread.id))
      :ok = Arca.Test.Lease.take_over!(slot)

      assert {:error, :not_owner} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{author: actor.user_id, sent_by: "person", content: "@aqua go"},
                 turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
               })

      assert length(Threads.messages(actor, thread.id)) == before
      assert {:ok, []} = TurnStorage.open_turns(actor, thread.id)
    end
  end

  describe "the origin" do
    setup tags do
      Arca.Test.Sandbox.setup!(tags)
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      {:ok, thread} = Arca.Test.Days.thread(actor)
      {:ok, actor: actor, thread: thread}
    end

    test "an accepted turn keeps the origin it was admitted under, read back as a restart reads it",
         %{actor: actor, thread: thread} do
      assert {:ok, %{turn: turn}} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{
                   author: actor.user_id,
                   sent_by: "person",
                   content: "@aqua go",
                   client_id: "cli_origin"
                 },
                 turn: %{agent: "aqua", requested_by: actor.user_id, origin: :programmatic}
               })

      assert turn.origin == "programmatic"
      assert Arca.Repo.get!(Turn, turn.id).origin == "programmatic"

      assert {:ok, %{turn: %{origin: "programmatic"}}} =
               TurnStorage.accepted(actor, thread.id, "cli_origin")
    end

    test "a turn naming none is refused with nothing written; one outside the enum is refused",
         %{actor: actor, thread: thread} do
      before = length(Threads.messages(actor, thread.id))

      for named <- [%{}, %{origin: nil}] do
        assert {:error, :no_origin} =
                 TurnStorage.accept_message(actor, thread.id, %{
                   message: %{author: actor.user_id, sent_by: "person", content: "@aqua go"},
                   turn: Map.merge(%{agent: "aqua", requested_by: actor.user_id}, named)
                 })
      end

      # The message and the turn are one acceptance: neither was written.
      assert length(Threads.messages(actor, thread.id)) == before
      assert {:ok, []} = TurnStorage.open_turns(actor, thread.id)

      assert {:error, {:invalid, %{origin: _}}} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{author: actor.user_id, sent_by: "person", content: "@aqua go"},
                 turn: %{agent: "aqua", requested_by: actor.user_id, origin: "batch"}
               })
    end
  end

  describe "a workspace thread's lines and its pause" do
    setup tags do
      Arca.Test.Sandbox.setup!(tags)
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      {:ok, daily} = Arca.Test.Days.thread(actor)
      {:ok, actor: actor, daily: daily}
    end

    test "an opening Aqua wrote is Aqua's line, never the person's: a post of the turn it " <>
           "opens, which is sent by the person who asked",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      {:ok, unread} = Threads.unread(actor, %{id: workspace.id, read_seq: 0})

      assert [%{kind: "opening", author: "aqua", sent_by: "aqua"} = opening] =
               Threads.messages(actor, workspace.id)

      # Aqua's line is new to the person, as every line they did not write.
      assert unread == 1
      assert TurnStorage.post?(opening, "aqua")

      turn = opening_turn!(actor, workspace, opening)
      assert %{sent_by: "person", requested_by: requested_by, agent: "aqua"} = turn
      assert requested_by == actor.user_id
    end

    test "an opening the person wrote in their own session stays theirs",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: actor.user_id, sent_by: "person"})
      [%{author: author, sent_by: "person"}] = Threads.messages(actor, workspace.id)
      assert author == actor.user_id
      assert {:ok, 0} = Threads.unread(actor, %{id: workspace.id, read_seq: 0})
    end

    test "a turn paused on an unknown outcome leaves the thread stopped, not at work, with " <>
           "what waits behind it; its resume sets it to work, and the stop still ends it all",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      assert state(actor, workspace) == "open"

      paused = pause!(actor, turn)
      assert state(actor, workspace) == "stopped"

      # A post the person's word does not answer waits behind the pause.
      {:ok, %{turn: queued}} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: "system", sent_by: "system", content: "the hour's line"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :schedule}
        })

      assert %{status: "accepted"} = queued
      assert state(actor, workspace) == "stopped"

      {:ok, _} = TurnStorage.resume(actor, paused.id, Map.put(@grant, :fence, paused.fence))
      assert state(actor, workspace) == "open"

      paused = pause!(actor, paused)
      assert state(actor, workspace) == "stopped"

      assert {:ok, %{cancelled: cancelled}} =
               TurnStorage.stop_work(actor, workspace.id, Map.put(@grant, :error, "stopped"))

      assert Enum.sort(Enum.map(cancelled, & &1.turn_id)) == Enum.sort([paused.id, queued.id])

      assert %{workspace_state: "stopped", workspace_outcome: "stopped"} =
               thread(actor, workspace)
    end

    test "a paused turn that recovery ends records its error: the pause's stopped is no end",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      paused = pause!(actor, start!(actor, opening_turn!(actor, workspace, opening)))
      assert state(actor, workspace) == "stopped"

      {:ok, _} =
        TurnStorage.finish(
          actor,
          paused.id,
          "cancelled",
          Map.merge(@grant, %{fence: paused.fence, ended_by: :recovery, error: "lost"})
        )

      assert %{workspace_state: "error", workspace_outcome: "error"} = thread(actor, workspace)
    end

    test "a turn that starts while a crew member is paused sets the thread to work, and its " <>
           "report lands",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      pause!(actor, start!(actor, crew_turn!(actor, workspace)))
      assert state(actor, workspace) == "open"

      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "completed", Map.put(@grant, :fence, turn.fence))

      assert state(actor, workspace) == "stopped"

      next = start!(actor, person_turn!(actor, workspace, "finish my report"))
      assert state(actor, workspace) == "open"

      assert {:ok, _} =
               TurnStorage.report_workspace(actor, next.id, "done", %{
                 fence: next.fence,
                 summary: "done"
               })
    end

    test "a crew member's turn that starts after its room paused sets the room to work",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      queued = crew_turn!(actor, workspace)
      pause!(actor, turn)
      assert state(actor, workspace) == "stopped"

      start!(actor, queued)
      assert state(actor, workspace) == "open"
    end

    test "a crew member stopped while its room's turn is paused leaves the room at work, and " <>
           "recovery's end of the paused turn records its error",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      member = start!(actor, crew_turn!(actor, workspace))
      paused = pause!(actor, turn)
      {:ok, %{cancelled: [_]}} = stop!(actor, member.thread_id)
      assert TurnStorage.at_work?(actor, workspace.id)
      assert {:error, :working} = Threads.archive(actor, workspace.id)

      {:ok, _} =
        TurnStorage.finish(
          actor,
          paused.id,
          "cancelled",
          Map.merge(@grant, %{fence: paused.fence, ended_by: :recovery, error: "lost"})
        )

      refute TurnStorage.at_work?(actor, workspace.id)
      assert %{workspace_state: "error", workspace_outcome: "error"} = thread(actor, workspace)
      assert {:ok, [_]} = Arca.Outbox.pending(actor, "crew_delivery", "workspace_report")
    end

    test "a crew member stopped between the person's steer and the paused turn's resume " <>
           "leaves the resumed turn at work, and its report lands",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      member = start!(actor, crew_turn!(actor, workspace))
      paused = pause!(actor, turn)

      {:ok, _} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "continue"},
          steer_turn_id: turn.id
        })

      {:ok, %{cancelled: [_]}} = stop!(actor, member.thread_id)

      assert %{workspace_state: "stopped", workspace_outcome: "stopped"} =
               thread(actor, workspace)

      {:ok, %{status: "running"}} =
        TurnStorage.resume(actor, turn.id, Map.put(@grant, :fence, paused.fence))

      assert state(actor, workspace) == "open"

      assert {:ok, _} =
               TurnStorage.report_workspace(actor, turn.id, "done", %{
                 fence: turn.fence,
                 summary: "finished"
               })
    end

    test "a further opening Aqua wrote before a report, delivered after it, clears no report " <>
           "as the person's post",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      further = open_again!(actor, daily, workspace)
      assert %{author: "aqua", sent_by: "aqua"} = further

      {:ok, _} =
        TurnStorage.report_workspace(actor, turn.id, "done", %{
          fence: turn.fence,
          summary: "finished"
        })

      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "completed", Map.put(@grant, :fence, turn.fence))

      assert %{workspace_state: "open", workspace_outcome: "done"} = thread(actor, workspace)

      next = start!(actor, opening_turn!(actor, workspace, further))
      assert %{workspace_state: "open", workspace_outcome: "done"} = thread(actor, workspace)

      {:ok, _} =
        TurnStorage.finish(actor, next.id, "completed", Map.put(@grant, :fence, next.fence))

      refute TurnStorage.at_work?(actor, workspace.id)
      assert %{workspace_state: "done", workspace_outcome: "done"} = thread(actor, workspace)
    end

    test "a turn a restart sets down on an unacknowledged unknown outcome leaves the thread " <>
           "stopped",
         %{actor: actor, daily: daily} do
      workspace = open!(actor, daily, %{author: Prima.Author.agent(), sent_by: "aqua"})
      [opening] = Threads.messages(actor, workspace.id)
      turn = start!(actor, opening_turn!(actor, workspace, opening))
      step = dispatched!(actor, turn)

      {:ok, _} =
        TurnStorage.mark_step_uncertain(actor, step.id, "lost", %{
          fence: turn.fence,
          generation: 0
        })

      assert TurnStorage.unacknowledged_episode?(actor, turn.id)

      {:ok, %{status: "paused"}} =
        TurnStorage.pause_recovered(actor, turn.id, Map.put(@grant, :fence, turn.fence))

      assert state(actor, workspace) == "stopped"
    end
  end

  # A further opening of `workspace`, written by Aqua from its daily turn:
  # its opening row.
  defp open_again!(actor, daily, workspace) do
    {:ok, %{opening: opening}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        workspace_id: workspace.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: Prima.Author.agent(),
          sent_by: "aqua",
          content: "and the tides",
          payload: %{"ask" => "and the tides", "asked_by" => actor.user_id}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    opening
  end

  defp person_turn!(actor, workspace, words) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: words},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  # Aqua's request of a crew member in `workspace`, delivered into the
  # member's thread as the crew's consumer delivers it: the turn it opens.
  defp crew_turn!(actor, workspace) do
    {:ok, %{message: request}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: "planner",
          status: "pending",
          content: "plan it"
        },
        request: %{
          member: "planner",
          task: "plan it",
          tools: nil,
          options: %{},
          person_id: actor.user_id,
          origin: :interactive
        }
      })

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, crew.id, %{
        message: %{
          author: "aqua",
          sent_by: request.sent_by,
          addressee: crew.agent,
          content: request.content,
          payload: %{"request_id" => request.id}
        },
        turn: %{agent: crew.agent, requested_by: actor.user_id, origin: :interactive},
        reply_address: %{asking_thread_id: workspace.id, request_id: request.id}
      })

    turn
  end

  defp stop!(actor, thread_id),
    do: TurnStorage.stop_work(actor, thread_id, Map.put(@grant, :error, "stopped"))

  defp open!(actor, daily, writer) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
        opening:
          Map.merge(writer, %{
            id: Prima.UUID7.generate_id("msg"),
            content: "write the moon report",
            payload: %{"ask" => "write the moon report", "asked_by" => actor.user_id}
          }),
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    workspace
  end

  # The opening's delivery, as the crew's consumer sends it: as the person
  # who asked (`Aqua.Runner.Admission`).
  defp opening_turn!(actor, workspace, opening) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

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

  # A call of the turn dispatched: its step.
  defp dispatched!(actor, turn) do
    {:ok, step} =
      TurnStorage.put_step(actor, turn.id, %{
        kind: "model",
        purpose: "chat",
        idempotency_key: "model:" <> Prima.UUID7.generate_id("k"),
        fence: turn.fence
      })

    {:ok, _} = TurnStorage.dispatch_step(actor, step.id, Map.put(@grant, :fence, turn.fence))
    step
  end

  # A call of the turn dispatched and its outcome lost: the turn paused.
  defp pause!(actor, turn) do
    step = dispatched!(actor, turn)

    {:ok, %{turn: paused}} =
      TurnStorage.pause_uncertain(
        actor,
        turn.id,
        Map.merge(@grant, %{fence: turn.fence, step_id: step.id, generation: 0})
      )

    assert paused.status == "paused"
    paused
  end

  defp thread(actor, workspace), do: elem(Threads.get(actor, workspace.id), 1)
  defp state(actor, workspace), do: thread(actor, workspace).workspace_state

  defp accept!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end
end
