# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CardAnnouncementsTest do
  @moduledoc """
  What a thread's cards stream hears (`[:cyfr, :arca, :card, :changed]`,
  `Arca.Cards.note/2`): one announcement a thread, after the commit of
  every write of a row its picture is read from — a card's rows, a
  request written, delivered, answered or stopped, any post, a workspace
  thread's state moving, a thread's deletion — naming its writer's CYFR,
  athanor and thread and nothing else, and nothing for a write refused or
  rolled back.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Cards
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}
  @canvas "t:alice.board:1.2.0"

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()

    ref = make_ref()
    me = self()
    handler = "card-announcements-#{inspect(ref)}"
    athanor_id = actor.athanor_id

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :arca, :card, :changed],
        fn
          _event, measurements, %{athanor_id: ^athanor_id} = metadata, _ ->
            send(me, {ref, measurements, metadata})

          _event, _measurements, _metadata, _ ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, actor: actor, ref: ref}
  end

  # ---- fixtures ------------------------------------------------------------

  defp day!(actor) do
    {:ok, daily} = Arca.Test.Days.thread(actor)
    daily
  end

  # A workspace thread whose opening's turn ended with nothing said of its
  # work: it reads `open`.
  defp workspace!(actor) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: day!(actor).id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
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

  defp turn!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  defp cancel!(actor, turn, attrs \\ %{}) do
    {:ok, _} =
      TurnStorage.finish(
        actor,
        turn.id,
        "cancelled",
        Map.merge(@grant, Map.put(attrs, :fence, turn.fence))
      )
  end

  defp aqua!(actor, thread, entries) do
    turn = turn!(actor, thread)
    {:ok, results} = Cards.put(actor, turn.id, %{fence: turn.fence, cards: entries})
    cancel!(actor, turn)
    results
  end

  defp act(actor, thread, act, attrs \\ %{}) do
    TurnStorage.accept_message(
      actor,
      thread.id,
      Map.merge(
        %{
          message: %{
            author: actor.user_id,
            sent_by: "person",
            content: "an act",
            client_id: "c-#{System.unique_integer([:positive])}"
          },
          card: act
        },
        attrs
      )
    )
  end

  defp canvas(actor, thread, acts) do
    Cards.send(actor, thread.id, %{
      frame: thread.id,
      canvas: @canvas,
      acts: acts,
      person_id: actor.user_id,
      origin: :interactive
    })
  end

  defp request(actor, room, member, task, attrs \\ %{}) do
    TurnStorage.accept_message(
      actor,
      room.id,
      Map.merge(
        %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: member,
            status: "pending",
            content: task
          },
          request: %{
            member: member,
            task: task,
            options: %{},
            person_id: actor.user_id,
            origin: :interactive
          }
        },
        attrs
      )
    )
  end

  defp request!(actor, room, member, task) do
    {:ok, %{message: row}} = request(actor, room, member, task)
    row
  end

  # The request carried into its member's thread, opening its turn there.
  defp delivered(actor, room, child, request) do
    TurnStorage.accept_message(actor, child.id, %{
      message: %{
        author: actor.user_id,
        sent_by: request.sent_by,
        addressee: child.agent,
        content: request.content,
        payload: %{"request_id" => request.id}
      },
      turn: %{agent: child.agent, requested_by: actor.user_id, origin: :interactive},
      reply_address: %{asking_thread_id: room.id, request_id: request.id}
    })
  end

  # A claim of the athanor's crew delivery whose lease has lapsed: a
  # message carrying it is judged last and rolled back.
  defp lapsed_claim!(actor) do
    instance = Arca.Test.SuiteBoot.instance()

    {:ok, claim} =
      Arca.JobClaims.claim(instance, "crew_delivery", actor.athanor_id, "boot_test", 60_000)

    from(c in Arca.Schemas.JobClaim,
      where: c.kind == "crew_delivery" and c.key == ^actor.athanor_id
    )
    |> Arca.Repo.update_all(set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)])

    {:ok, slot} = Arca.ControlPlane.member_slot(instance)
    %{claim: claim, slot: slot}
  end

  # What was announced so far, dropped.
  defp flush(ref) do
    receive do
      {^ref, _measurements, _metadata} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp told(actor, thread),
    do: %{instance: actor.instance, athanor_id: actor.athanor_id, thread_id: thread.id}

  # The one announcement since the last flush, whole, and no other.
  defp assert_told(ref, actor, thread) do
    assert_received {^ref, %{count: 1}, metadata}
    assert metadata == told(actor, thread)
    refute_received {^ref, _, _}
  end

  # ---- card rows -----------------------------------------------------------

  describe "a card's rows" do
    test "a put, and a person's answer, change and dismissal, each announce their thread",
         %{actor: actor, ref: ref} do
      day = day!(actor)
      turn = turn!(actor, day)
      flush(ref)

      {:ok, [%{id: id}, %{id: q}]} =
        Cards.put(actor, turn.id, %{
          fence: turn.fence,
          cards: [%{"title" => "Note"}, %{"title" => "Why?", "asks" => "words"}]
        })

      assert_told(ref, actor, day)
      cancel!(actor, turn)
      flush(ref)

      {:ok, %{cards: cards}} = Cards.read(actor, day.id)
      question = Enum.find_value(cards, &(&1.card.id == q && &1.card.question))

      {:ok, _} =
        act(actor, day, %{"card" => q, "act" => "answer", "question" => question, "words" => "w"})

      assert_told(ref, actor, day)

      {:ok, _} = act(actor, day, %{"card" => id, "act" => "change", "set" => %{"text" => "x"}})
      assert_told(ref, actor, day)

      {:ok, _} = act(actor, day, %{"card" => id, "act" => "dismiss"})
      assert_told(ref, actor, day)
    end

    test "a canvas's send announces its thread", %{actor: actor, ref: ref} do
      day = day!(actor)
      [%{id: one}, %{id: two}] = aqua!(actor, day, [%{"title" => "One"}, %{"title" => "Two"}])
      flush(ref)

      {:ok, _} = canvas(actor, day, [%{"card" => one, "act" => "dismiss"}])
      assert_told(ref, actor, day)

      {:ok, _} =
        canvas(actor, day, [
          %{"card" => two, "act" => "change", "set" => %{"text" => "x"}}
        ])

      assert_told(ref, actor, day)
    end

    test "a dismissal that moves its workspace thread's state announces it once",
         %{actor: actor, ref: ref} do
      workspace = workspace!(actor)
      [%{id: q}] = aqua!(actor, workspace, [%{"title" => "Why?", "asks" => "words"}])
      assert {:ok, %{workspace_state: "needs_you"}} = Threads.get(actor, workspace.id)
      flush(ref)

      {:ok, _} = act(actor, workspace, %{"card" => q, "act" => "dismiss"})
      assert {:ok, %{workspace_state: "open"}} = Threads.get(actor, workspace.id)
      assert_told(ref, actor, workspace)
    end
  end

  # ---- jobs ----------------------------------------------------------------

  describe "a request" do
    test "written: on its room", %{actor: actor, ref: ref} do
      day = day!(actor)
      flush(ref)

      _request = request!(actor, day, "planner", "plan it")
      assert_told(ref, actor, day)
    end

    test "delivered into its member's thread: on the room that asked",
         %{actor: actor, ref: ref} do
      day = day!(actor)
      request = request!(actor, day, "planner", "plan it")
      {:ok, child} = Threads.crew_thread(actor, day.id, "planner")
      flush(ref)

      {:ok, _} = delivered(actor, day, child, request)
      assert_told(ref, actor, day)
    end

    test "answered: on its room", %{actor: actor, ref: ref} do
      day = day!(actor)
      first = request!(actor, day, "planner", "one")
      second = request!(actor, day, "planner", "two")
      other = request!(actor, day, "builder", "three")
      flush(ref)

      {:ok, _} =
        TurnStorage.accept_message(actor, day.id, %{
          message: %{
            author: "aqua",
            sent_by: "planner",
            addressee: "aqua",
            reply_to: first.id,
            outcome: "done",
            content: "both"
          },
          answers: [first.id, second.id, other.id]
        })

      assert_told(ref, actor, day)
    end

    test "stopped with its workspace thread: on it",
         %{actor: actor, ref: ref} do
      workspace = workspace!(actor)
      _request = request!(actor, workspace, "planner", "plan it")
      flush(ref)

      {:ok, _} = TurnStorage.stop_work(actor, workspace.id, Map.put(@grant, :error, "stopped"))
      assert {:ok, %{workspace_state: "stopped"}} = Threads.get(actor, workspace.id)
      assert_told(ref, actor, workspace)
    end

    test "stopped with its member's thread: on the room that asked",
         %{actor: actor, ref: ref} do
      day = day!(actor)
      request = request!(actor, day, "planner", "plan it")
      {:ok, child} = Threads.crew_thread(actor, day.id, "planner")
      {:ok, _} = delivered(actor, day, child, request)
      flush(ref)

      {:ok, _} = TurnStorage.stop_work(actor, child.id, Map.put(@grant, :error, "stopped"))
      assert {:ok, %{status: "expired"}} = Threads.get_message(actor, request.id)
      assert_told(ref, actor, day)
    end
  end

  # ---- posts, state, deletion ----------------------------------------------

  test "a post, naming a card or none: on its thread", %{actor: actor, ref: ref} do
    day = day!(actor)
    [%{id: id}] = aqua!(actor, day, [%{"title" => "Report"}])
    flush(ref)

    {:ok, %{message: _post}} =
      TurnStorage.accept_message(actor, day.id, %{
        message: %{author: "aqua", sent_by: "aqua", content: "a file", card_id: id}
      })

    assert_told(ref, actor, day)

    {:ok, _plain} =
      Threads.append(actor, day.id, %{author: "aqua", sent_by: "aqua", content: "hi"})

    assert_told(ref, actor, day)
  end

  test "a turn's end that moves its workspace thread's state: on it",
       %{actor: actor, ref: ref} do
    workspace = workspace!(actor)
    turn = turn!(actor, workspace)
    flush(ref)

    cancel!(actor, turn, %{ended_by: :person})
    assert {:ok, %{workspace_state: "stopped"}} = Threads.get(actor, workspace.id)
    assert_told(ref, actor, workspace)
  end

  test "a deleted workspace thread and a deleted daily thread: each on itself",
       %{actor: actor, ref: ref} do
    workspace = workspace!(actor)
    _job = request!(actor, workspace, "planner", "plan it")
    day = day!(actor)
    [%{id: _}] = aqua!(actor, day, [%{"title" => "Note"}])
    flush(ref)

    {:ok, _} = Threads.delete(actor, workspace.id, @grant)
    assert_told(ref, actor, workspace)

    {:ok, _} = Threads.delete(actor, day.id, @grant)
    assert_told(ref, actor, day)
  end

  # ---- refusals ------------------------------------------------------------

  describe "nothing is told" do
    test "for a message rolled back after its request and its act were noted",
         %{actor: actor, ref: ref} do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Note"}])
      flush(ref)

      claim = lapsed_claim!(actor)
      assert {:error, :lapsed} = request(actor, day, "planner", "plan it", %{claim: claim})

      assert {:error, :lapsed} =
               act(actor, day, %{"card" => id, "act" => "dismiss"}, %{claim: claim})

      refute_received {^ref, _, _}
    end

    test "for a put rolled back with the transaction it ran inside, " <>
           "and once for one that committed, after its commit",
         %{actor: actor, ref: ref} do
      day = day!(actor)
      turn = turn!(actor, day)
      flush(ref)

      assert {:ok, :kept} =
               Arca.Repo.locking_transaction(fn ->
                 {:ok, [_]} =
                   Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => "Kept"}]})

                 refute_received {^ref, _, _}
                 :kept
               end)

      assert_told(ref, actor, day)

      assert {:error, :undone} =
               Arca.Repo.locking_transaction(fn ->
                 {:ok, [_]} =
                   Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => "Gone"}]})

                 Arca.Repo.rollback(:undone)
               end)

      assert {:ok, %{cards: [%{card: %{fields: %{"title" => "Kept"}}}]}} =
               Cards.read(actor, day.id)

      refute_received {^ref, _, _}
    end
  end

  describe "two athanors' writes in one transaction" do
    test "each reach their own athanor's thread alone", %{actor: actor} do
      other = Arca.Test.Actor.local(athanor_id: "ath_other")
      Arca.Test.Actor.athanor!("ath_other")
      mine = day!(actor)
      theirs = day!(other)
      turn = turn!(actor, mine)

      ref = make_ref()
      me = self()
      handler = "card-announcements-both-#{inspect(ref)}"
      athanors = [actor.athanor_id, other.athanor_id]

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :arca, :card, :changed],
          fn _event, _measurements, %{athanor_id: athanor_id} = metadata, _ ->
            if athanor_id in athanors, do: send(me, {ref, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, :written} =
        Arca.Repo.locking_transaction(fn ->
          {:ok, [_]} =
            Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => "Mine"}]})

          _request = request!(other, theirs, "planner", "theirs")
          :written
        end)

      told =
        for _ <- 1..2 do
          assert_received {^ref, metadata}
          metadata
        end

      refute_received {^ref, _}

      assert Enum.sort_by(told, & &1.athanor_id) ==
               Enum.sort_by([told(actor, mine), told(other, theirs)], & &1.athanor_id)
    end
  end
end
