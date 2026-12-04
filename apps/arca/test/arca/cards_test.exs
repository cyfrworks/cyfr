# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CardsTest do
  @moduledoc """
  A thread's cards at their owner (`Arca.Cards`): Aqua's rows under its
  turn's fence, the person's act inside a message's acceptance, a
  canvas's send and its batch, the record that has Aqua told and the
  message that tells it, reading across days, and a thread's deletion
  with its cards. Two writes "at once" are two processes started
  together on the store's one writer: each must end, in some order.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Cards
  alias Arca.Schemas.{Message, Thread}
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}
  @canvas "t:alice.board:1.2.0"
  @consumer "crew_delivery"

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()

    {:ok, claim} =
      Arca.JobClaims.claim(
        Arca.Test.SuiteBoot.instance(),
        @consumer,
        actor.athanor_id,
        "boot_test",
        60_000
      )

    {:ok, slot} = Arca.ControlPlane.member_slot(Arca.Test.SuiteBoot.instance())
    {:ok, actor: actor, held: %{claim: claim, slot: slot}}
  end

  # ---- fixtures ------------------------------------------------------------

  defp day!(actor) do
    {:ok, daily} = Arca.Test.Days.thread(actor)
    daily
  end

  # A workspace thread whose opening's turn ended with nothing said of its
  # work.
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

  # A turn of Aqua's accepted on a person's post in `thread`, open.
  defp turn!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  defp cancel!(actor, turn) do
    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "cancelled", Map.merge(@grant, %{fence: turn.fence}))
  end

  defp put(actor, turn, entries),
    do: Cards.put(actor, turn.id, %{fence: turn.fence, cards: entries})

  # Aqua's rows under a turn of its own in `thread`, which then ends.
  defp aqua(actor, thread, entries) do
    turn = turn!(actor, thread)
    answer = put(actor, turn, entries)
    cancel!(actor, turn)
    answer
  end

  defp aqua!(actor, thread, entries) do
    {:ok, results} = aqua(actor, thread, entries)
    results
  end

  # The person's act on a card, their post in `thread`.
  defp act(actor, thread, act, client_id \\ nil) do
    TurnStorage.accept_message(actor, thread.id, %{
      message: %{
        author: actor.user_id,
        sent_by: "person",
        content: "an act",
        client_id: client_id || "c-#{System.unique_integer([:positive])}"
      },
      card: act
    })
  end

  defp canvas(actor, thread, acts, frame \\ nil) do
    Cards.send(actor, thread.id, %{
      frame: frame || thread.id,
      canvas: @canvas,
      acts: acts,
      person_id: actor.user_id,
      origin: :interactive
    })
  end

  defp card(actor, thread, id) do
    {:ok, %{cards: cards}} = Cards.read(actor, thread.id)
    Enum.find_value(cards, fn %{card: card} -> card.id == id && card end)
  end

  defp first(id), do: Arca.Repo.get!(Message, id)

  defp state(actor, thread), do: elem(Threads.get(actor, thread.id), 1).workspace_state

  defp on_day(key, %{day: %Date{} = day}), do: "#{Date.to_iso8601(day)}/#{key}"

  defp rows(thread_id),
    do:
      Arca.Repo.all(from(m in Message, where: m.thread_id == ^thread_id, order_by: [asc: m.seq]))

  defp records(actor) do
    {:ok, records} = Arca.Outbox.pending(actor, @consumer, "card_send")
    records
  end

  defp receipt(record, outcome),
    do: Map.merge(Prima.OutboxRecord.source(record), %{consumer: @consumer, outcome: outcome})

  defp outcome(actor, record),
    do: Arca.ConsumerReceipts.outcome(actor, @consumer, Prima.OutboxRecord.source(record))

  # A canvas's act rows `ids` moved back past the quiet period.
  defp quiet!(ids) do
    past = DateTime.add(DateTime.utc_now(), -10, :second)
    Arca.Repo.update_all(from(m in Message, where: m.id in ^ids), set: [inserted_at: past])
  end

  # The message that tells `ids` of `thread`'s batch, as the crew's
  # delivery sends it: the person's, in the server's voice, carrying the
  # record's receipt.
  defp tell(actor, thread, ids, record, held, attrs \\ %{}) do
    TurnStorage.accept_message(
      actor,
      thread.id,
      Map.merge(
        %{
          message: %{
            author: Prima.Author.system(),
            sent_by: "person",
            content: "The canvas did this."
          },
          standing: true,
          batch: %{rows: ids, quiet: 5, person_id: actor.user_id, origin: :interactive},
          receipt: %{receipt: receipt(record, "applied"), claim: held.claim, slot: held.slot}
        },
        attrs
      )
    )
  end

  defp both(one, two) do
    tasks = [Task.async(one), Task.async(two)]
    List.to_tuple(Task.await_many(tasks, 30_000))
  end

  # ---- revisions and locks -------------------------------------------------

  describe "two writes at once" do
    test "to one card get two revisions and fold in that order", %{actor: actor} do
      day = day!(actor)
      turn = turn!(actor, day)
      {:ok, [%{id: id, key: key, revision: 1}]} = put(actor, turn, [%{"title" => "Plan"}])

      {{:ok, [one]}, {:ok, [two]}} =
        both(
          fn -> put(actor, turn, [%{"card" => key, "text" => "one"}]) end,
          fn -> put(actor, turn, [%{"card" => key, "text" => "two"}]) end
        )

      assert Enum.sort([one.revision, two.revision]) == [2, 3]
      later = if one.revision == 3, do: "one", else: "two"
      assert %{revision: 3, fields: %{"text" => ^later}} = card(actor, day, id)
    end

    test "a fenced put and a stop of the same thread both end: neither waits on the other",
         %{actor: actor} do
      workspace = workspace!(actor)
      turn = turn!(actor, workspace)

      {put, stop} =
        both(
          fn -> put(actor, turn, [%{"title" => "Plan"}]) end,
          fn ->
            TurnStorage.stop_work(actor, workspace.id, Map.put(@grant, :error, "stopped"))
          end
        )

      assert {:ok, _} = stop
      assert match?({:ok, [_]}, put) or put in [{:error, :not_open}, {:error, :superseded}]
      assert state(actor, workspace) == "stopped"
    end

    test "two calls that would each write half of a loop: one lands and the other is refused",
         %{actor: actor} do
      day = day!(actor)
      turn = turn!(actor, day)

      {:ok, [%{key: a, id: a_id}, %{key: b, id: b_id}]} =
        put(actor, turn, [%{"title" => "A"}, %{"title" => "B"}])

      answers =
        both(
          fn -> put(actor, turn, [%{"card" => a, "inside" => b}]) end,
          fn -> put(actor, turn, [%{"card" => b, "inside" => a}]) end
        )
        |> Tuple.to_list()

      assert [{:error, {:entry, 0, {"inside", :loop}}}, {:ok, [_]}] = Enum.sort(answers)

      inside = [card(actor, day, a_id).fields["inside"], card(actor, day, b_id).fields["inside"]]
      assert Enum.sort(inside, :desc) |> tl() == [nil]
    end
  end

  # ---- Aqua's put ----------------------------------------------------------

  describe "Aqua's put" do
    test "every entry lands or none does, a refusal naming the entry; `as` names a card of the call",
         %{actor: actor} do
      day = day!(actor)
      turn = turn!(actor, day)

      assert {:ok, [%{key: group, stands: "open"}, %{key: task}]} =
               put(actor, turn, [
                 %{"as" => "g", "title" => "Trip", "kind" => "group"},
                 %{"title" => "Book", "kind" => "task", "inside" => "g"}
               ])

      assert {:ok, %{cards: cards}} = Cards.read(actor, day.id)
      by_key = Map.new(cards, &{&1.key, &1.card})
      assert by_key[task].fields["inside"] == by_key[group].id
      assert %{done: 0, of: 1} = by_key[group]

      before = length(rows(day.id))

      assert {:error, {:entry, 1, {"title", :required}}} =
               put(actor, turn, [%{"title" => "Fine"}, %{"text" => "no title"}])

      assert {:error, {:entry, 1, {"as", :duplicate}}} =
               put(actor, turn, [%{"as" => "x", "title" => "1"}, %{"as" => "x", "title" => "2"}])

      assert {:error, {:entry, 0, {"as", :invalid}}} =
               put(actor, turn, [%{"as" => "C1", "title" => "reads as a key"}])

      assert {:error, {:entry, 0, :not_found}} =
               put(actor, turn, [%{"card" => "C999", "text" => "x"}])

      assert {:error, {:entry, 0, {"inside", :not_found}}} =
               put(actor, turn, [%{"title" => "x", "inside" => "nobody"}])

      assert {:error, {:entry, 0, {"choices", :required}}} =
               put(actor, turn, [%{"card" => task, "asks" => "one"}])

      assert length(rows(day.id)) == before
    end

    test "a card of another thread, a dismissed card and a card put inside one are refused",
         %{actor: actor} do
      day = day!(actor)
      workspace = workspace!(actor)
      [%{key: theirs}] = aqua!(actor, workspace, [%{"title" => "Theirs"}])
      [%{id: group, key: g}] = aqua!(actor, day, [%{"title" => "Group"}])
      {:ok, _} = act(actor, day, %{"card" => group, "act" => "dismiss"})

      turn = turn!(actor, day)
      # A workspace thread's key names nothing from the daily thread.
      assert {:error, {:entry, 0, :not_found}} =
               put(actor, turn, [%{"card" => theirs, "text" => "x"}])

      assert {:error, {:entry, 0, :dismissed}} = put(actor, turn, [%{"card" => g, "text" => "x"}])

      assert {:error, {:entry, 0, {"inside", :dismissed}}} =
               put(actor, turn, [%{"title" => "x", "inside" => g}])
    end

    test "no number refuses a card: a thread with 250 open cards takes another", %{actor: actor} do
      day = day!(actor)
      turn = turn!(actor, day)
      many = for n <- 1..250, do: %{"title" => "Card #{n}"}
      assert {:ok, results} = put(actor, turn, many)
      assert length(results) == 250

      assert {:ok, [%{revision: 1, stands: "open"}]} =
               put(actor, turn, [%{"title" => "One more"}])

      assert {:ok, %{cards: cards}} = Cards.read(actor, day.id)
      assert length(cards) == 251
    end

    test "a card row's text holds the title and text it sets, which search finds", %{actor: actor} do
      day = day!(actor)
      aqua!(actor, day, [%{"title" => "Zanzibar ferry", "text" => "check the tides"}])

      assert {:ok, %{posts: [%{message: %{kind: "card"}}]}} = Threads.search(actor, "zanzibar")
      assert {:ok, %{posts: [%{message: %{kind: "card"}}]}} = Threads.search(actor, "tides")
    end
  end

  # ---- the question and the person's acts ---------------------------------

  describe "an answer" do
    test "§3.3's worked case: one prepared before Tuesday's deletion is refused as changed after it",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)

      [%{id: id, key: key}] =
        aqua!(actor, monday, [%{"title" => "Which?", "asks" => "one", "choices" => ["a", "b"]}])

      aqua!(actor, tuesday, [%{"card" => on_day(key, monday), "text" => "Tuesday's words"}])
      aqua!(actor, wednesday, [%{"card" => on_day(key, monday), "choices" => ["c", "d"]}])

      seen = card(actor, wednesday, id)
      press = Prima.Card.press(id, seen.question, 0)

      {:ok, _} = Threads.delete(actor, tuesday.id, @grant)

      after_it = card(actor, wednesday, id)
      refute Map.has_key?(after_it.fields, "text")
      refute after_it.question == seen.question

      before = length(rows(wednesday.id))

      assert {:error, {:card, :changed}} =
               act(actor, wednesday, %{"card" => id, "act" => "answer", "press" => press})

      assert length(rows(wednesday.id)) == before

      # The question as it now reads takes it.
      press = Prima.Card.press(id, after_it.question, 1)

      assert {:ok, %{message: %{card_id: ^id, card_rev: 4}}} =
               act(actor, wednesday, %{"card" => id, "act" => "answer", "press" => press})

      assert %{answer: %{labels: ["d"], picked: [1]}} = card(actor, wednesday, id)
      assert %{status: "answered"} = first(id)
    end

    test "a second is refused; a retry answers the first receipt from another day's thread; the same id as a dismissal is refused",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)
      [%{id: id}] = aqua!(actor, monday, [%{"title" => "Why?", "asks" => "words"}])
      %{question: question} = card(actor, tuesday, id)
      answer = %{"card" => id, "act" => "answer", "question" => question, "words" => "because"}

      assert {:ok, %{message: landed}} = act(actor, tuesday, answer, "c-1")
      assert %{status: "answered"} = first(id)

      assert {:error, {:card, :answered}} =
               act(actor, tuesday, %{answer | "words" => "again"}, "c-2")

      before = length(rows(wednesday.id))
      assert {:ok, %{message: first_one, replayed: true}} = act(actor, wednesday, answer, "c-1")
      assert first_one.id == landed.id
      assert first_one.thread_id == tuesday.id
      assert length(rows(wednesday.id)) == before

      assert {:error, :client_id_reused} =
               act(actor, wednesday, %{"card" => id, "act" => "dismiss"}, "c-1")
    end

    test "its shape is held to what the card asks", %{actor: actor} do
      day = day!(actor)

      [%{id: one}, %{id: words}, %{id: note}] =
        aqua!(actor, day, [
          %{"title" => "One", "asks" => "one", "choices" => ["a", "b"]},
          %{"title" => "Words", "asks" => "words"},
          %{"title" => "Note"}
        ])

      q = fn id -> card(actor, day, id).question end

      answer = fn id, more ->
        Map.merge(%{"card" => id, "act" => "answer", "question" => q.(id)}, more)
      end

      assert {:error, {:card, :too_many_picks}} =
               act(actor, day, answer.(one, %{"picked" => [0, 1]}))

      assert {:error, {:card, :invalid_pick}} = act(actor, day, answer.(one, %{"picked" => [2]}))

      assert {:error, {:card, :picks_on_words}} =
               act(actor, day, answer.(words, %{"picked" => [0]}))

      assert {:error, {:card, :empty_answer}} =
               act(actor, day, answer.(words, %{"words" => "  "}))

      assert {:error, {:card, :not_asked}} = act(actor, day, answer.(note, %{"words" => "x"}))

      assert {:error, {:card, :invalid_press}} =
               act(actor, day, %{
                 "card" => one,
                 "act" => "answer",
                 "press" => Prima.Card.press(words, q.(words), 0)
               })

      assert {:ok, _} = act(actor, day, answer.(one, %{"picked" => [1], "words" => "and why"}))
      assert %{answer: %{picked: [1], labels: ["b"], words: "and why"}} = card(actor, day, one)
    end
  end

  describe "a person's change" do
    test "stands at once with the card's next revision, and one to an answered question has it wait again",
         %{actor: actor} do
      workspace = workspace!(actor)
      [%{id: id}] = aqua!(actor, workspace, [%{"title" => "Which date?", "asks" => "words"}])
      assert state(actor, workspace) == "needs_you"
      %{question: q} = card(actor, workspace, id)

      {:ok, _} =
        act(actor, workspace, %{
          "card" => id,
          "act" => "answer",
          "question" => q,
          "words" => "Friday"
        })

      assert %{status: "answered"} = first(id)
      refute state(actor, workspace) == "needs_you"

      change = %{"card" => id, "act" => "change", "set" => %{"title" => "Which day?"}}

      assert {:ok, %{message: %{card_rev: 3, kind: "text", content: "Which day?"}}} =
               act(actor, workspace, change, "c-change")

      assert %{fields: %{"title" => "Which day?"}, answer: nil, waits: true} =
               card(actor, workspace, id)

      assert %{status: "pending"} = first(id)
      assert state(actor, workspace) == "needs_you"

      # A retry with the same fields answers the first; other fields are refused.
      assert {:ok, %{replayed: true}} = act(actor, workspace, change, "c-change")

      assert {:error, :client_id_reused} =
               act(actor, workspace, put_in(change, ["set", "title"], "Other"), "c-change")

      assert %{revision: 3} = card(actor, workspace, id)
    end

    test "to a dismissed, a hidden or a closed card is refused and writes nothing", %{
      actor: actor
    } do
      day = day!(actor)

      [%{id: group}, %{id: inside}, %{id: closed}, %{id: dismissed}, %{id: free}] =
        aqua!(actor, day, [
          %{"as" => "g", "title" => "Group"},
          %{"title" => "Inside", "inside" => "g"},
          %{"title" => "Closed", "mark" => "done"},
          %{"title" => "Gone"},
          %{"title" => "Free"}
        ])

      {:ok, _} = act(actor, day, %{"card" => group, "act" => "dismiss"})
      {:ok, _} = act(actor, day, %{"card" => dismissed, "act" => "dismiss"})
      before = length(rows(day.id))
      change = fn id -> %{"card" => id, "act" => "change", "set" => %{"text" => "x"}} end

      assert {:error, {:card, :dismissed}} = act(actor, day, change.(dismissed))
      assert {:error, {:card, :hidden}} = act(actor, day, change.(inside))
      assert {:error, {:card, :not_open}} = act(actor, day, change.(closed))

      assert {:error, {:card, {"kind", :unknown}}} =
               act(actor, day, %{change.(free) | "set" => %{"kind" => "task"}})

      assert length(rows(day.id)) == before
    end

    test "two changes at once, the person's and Aqua's, get two revisions and the later value stands whole",
         %{actor: actor} do
      day = day!(actor)
      turn = turn!(actor, day)

      {:ok, [%{id: id, key: key}]} =
        put(actor, turn, [%{"title" => "Map", "params" => %{"zoom" => 1}}])

      {mine, aquas} =
        both(
          fn ->
            act(actor, day, %{
              "card" => id,
              "act" => "change",
              "set" => %{"params" => %{"zoom" => 2, "pin" => "home"}}
            })
          end,
          fn -> put(actor, turn, [%{"card" => key, "params" => %{"zoom" => 3}}]) end
        )

      assert {:ok, %{message: %{card_rev: mine_rev}}} = mine
      assert {:ok, [%{revision: aqua_rev}]} = aquas
      assert Enum.sort([mine_rev, aqua_rev]) == [2, 3]

      later = if mine_rev == 3, do: %{"zoom" => 2, "pin" => "home"}, else: %{"zoom" => 3}
      assert %{fields: %{"params" => ^later}} = card(actor, day, id)
    end

    test "a deletion keeps the bound: Wednesday's value stands alone once Tuesday goes",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)
      big = String.duplicate("x", 4_000)

      [%{id: id, key: key}] =
        aqua!(actor, monday, [%{"title" => "Map", "params" => %{"a" => big}}])

      aqua!(actor, tuesday, [%{"card" => on_day(key, monday), "params" => nil}])
      aqua!(actor, wednesday, [%{"card" => on_day(key, monday), "params" => %{"b" => big}}])

      {:ok, _} = Threads.delete(actor, tuesday.id, @grant)
      assert %{fields: %{"params" => %{"b" => ^big}}} = card(actor, wednesday, id)
    end
  end

  # ---- settling and deletion ----------------------------------------------

  describe "deleting a day" do
    test "§3.1's first worked case: the note is a note again, and a turn that read Tuesday has what it kept of it cleared",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)
      [%{id: id, key: key}] = aqua!(actor, monday, [%{"title" => "C5"}])

      aqua!(actor, tuesday, [
        %{"card" => on_day(key, monday), "asks" => "one", "choices" => ["a", "b"]}
      ])

      assert %{status: "pending"} = first(id)

      # Wednesday's turn reads the card and records every thread that holds
      # a row of it.
      turn = turn!(actor, wednesday)
      {:ok, %{threads: threads}} = Cards.read(actor, wednesday.id, card: on_day(key, monday))
      assert tuesday.id in threads and monday.id in threads

      {:ok, %{read_threads: read}} =
        TurnStorage.join_read(actor, turn.id, %{
          fence: turn.fence,
          read: threads,
          also: fn _row -> %{names: [], copies: [], from: [], cites: nil} end
        })

      assert tuesday.id in read
      generation = Arca.Repo.get!(Thread, wednesday.id).brain_generation

      {:ok, _} = Threads.delete(actor, tuesday.id, @grant)

      assert %{waits: false, fields: fields} = card(actor, wednesday, id)
      refute Map.has_key?(fields, "asks")
      assert %{status: nil} = first(id)
      assert %{status: "cancelled"} = Arca.Repo.get!(Arca.Schemas.Turn, turn.id)
      assert Arca.Repo.get!(Thread, wednesday.id).brain_generation == generation + 1
    end

    test "§3.1's second worked case: a question in a group dismissed on Tuesday is hidden; deleting Tuesday, or moving it out, makes it wait again",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)

      [%{id: group}, %{id: q, key: q_key}] =
        aqua!(actor, monday, [
          %{"as" => "g", "title" => "Group"},
          %{"title" => "Q", "inside" => "g", "asks" => "words"}
        ])

      assert %{status: "pending"} = first(q)
      {:ok, _} = act(actor, tuesday, %{"card" => group, "act" => "dismiss"})
      assert %{hidden: true, waits: true} = card(actor, tuesday, q)
      assert %{status: nil} = first(q)
      assert %{status: nil, resolved_by: by} = first(group)
      assert is_binary(by)

      {:ok, _} = Threads.delete(actor, tuesday.id, @grant)
      assert %{hidden: false} = card(actor, monday, q)
      assert %{status: "pending"} = first(q)

      # Dismissed again from another day, then moved out by Aqua.
      wednesday = day!(actor)
      {:ok, _} = act(actor, wednesday, %{"card" => group, "act" => "dismiss"})
      assert %{status: nil} = first(q)
      [_] = aqua!(actor, wednesday, [%{"card" => on_day(q_key, monday), "inside" => nil}])
      assert %{hidden: false} = card(actor, monday, q)
      assert %{status: "pending"} = first(q)
    end

    test "the day that held the only answer leaves the card waiting; the day that made a card takes its rows elsewhere and the link of a request there",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      [%{id: q, key: q_key}] = aqua!(actor, monday, [%{"title" => "Q", "asks" => "words"}])
      %{question: question} = card(actor, tuesday, q)

      {:ok, _} =
        act(actor, tuesday, %{
          "card" => q,
          "act" => "answer",
          "question" => question,
          "words" => "w"
        })

      assert %{status: "answered"} = first(q)
      {:ok, _} = Threads.delete(actor, tuesday.id, @grant)
      assert %{status: "pending"} = first(q)

      wednesday = day!(actor)
      aqua!(actor, wednesday, [%{"card" => on_day(q_key, monday), "text" => "more"}])

      {:ok, %{message: request}} =
        TurnStorage.accept_message(actor, wednesday.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "reviewer",
            status: "pending",
            content: "check it",
            card_id: q
          }
        })

      assert {:ok, %{cards: [%{jobs: [%{id: job, member: "reviewer", state: "asked"}]}]}} =
               Cards.read(actor, wednesday.id, card: on_day(q_key, monday))

      assert job == request.id

      {:ok, _} = Threads.delete(actor, monday.id, @grant)

      assert Enum.filter(rows(wednesday.id), &(&1.kind == "card")) == []

      assert %{card_id: nil, card_rev: nil, content: "check it"} =
               Arca.Repo.get!(Message, request.id)

      assert {:ok, %{cards: []}} = Cards.read(actor, wednesday.id)
    end
  end

  # ---- a canvas's send -----------------------------------------------------

  describe "a canvas's send" do
    test "every act or none: three changes write three rows in the server's voice, of no turn, each naming the canvas",
         %{actor: actor} do
      workspace = workspace!(actor)

      [%{id: a}, %{id: b}, %{id: c}] =
        aqua!(actor, workspace, [%{"title" => "A"}, %{"title" => "B"}, %{"title" => "C"}])

      change = fn id, title ->
        %{"card" => id, "act" => "change", "set" => %{"title" => title}}
      end

      assert {:ok, %{rows: written, recorded: true}} =
               canvas(actor, workspace, [change.(a, "A2"), change.(b, "B2"), change.(c, "C2")])

      for row <- written do
        assert %{kind: "card", author: "system", sent_by: "system", turn_id: nil, card_rev: 2} =
                 row

        assert %{"card" => %{"canvas" => @canvas, "act" => "change"}} = Threads.payload(row)
      end

      assert Enum.map([a, b, c], &card(actor, workspace, &1).fields["title"]) == ~w(A2 B2 C2)
      assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)

      # The second entry's card closed: nothing is written, and the entry is named.
      [_] = aqua!(actor, workspace, [%{"card" => "C#{first(b).seq}", "mark" => "done"}])
      before = length(rows(workspace.id))

      assert {:error, {:entry, 1, :not_open}} =
               canvas(actor, workspace, [change.(a, "A3"), change.(b, "B3"), change.(c, "C3")])

      assert {:error, {:entry, 1, :named_twice}} =
               canvas(actor, workspace, [change.(a, "A3"), change.(a, "A4")])

      # A card of another thread than the frame's, and a frame bound to none.
      day = day!(actor)
      [%{id: other}] = aqua!(actor, day, [%{"title" => "Daily"}])
      assert {:error, {:entry, 0, :not_found}} = canvas(actor, workspace, [change.(other, "x")])
      assert {:error, :frame_mismatch} = canvas(actor, workspace, [change.(a, "x")], day.id)
      assert {:error, :frame_mismatch} = canvas(actor, workspace, [change.(a, "x")], "daily")
      assert {:error, :unbound} = canvas(actor, workspace, [change.(a, "x")], :unbound)
      assert length(rows(workspace.id)) == before

      # A pinned reference the grammar refuses writes nothing either.
      assert {:error, {:entry, 0, {"canvas", :invalid}}} =
               Cards.send(actor, workspace.id, %{
                 frame: workspace.id,
                 canvas: "not a reference",
                 acts: [change.(a, "x")],
                 person_id: actor.user_id,
                 origin: :interactive
               })
    end

    test "the daily binding admits a card of any daily thread, landing in the one named", %{
      actor: actor
    } do
      monday = day!(actor)
      today = day!(actor)
      [%{id: id}] = aqua!(actor, monday, [%{"title" => "Old"}])

      assert {:ok, %{rows: [row]}} =
               canvas(actor, today, [%{"card" => id, "act" => "dismiss"}], "daily")

      assert row.thread_id == today.id
      assert %{stands: "dismissed", dismissal: %{canvas: @canvas}} = card(actor, today, id)
    end

    test "an answer it sends clears the wait before Aqua is told, and opens no turn", %{
      actor: actor
    } do
      workspace = workspace!(actor)

      [%{id: id}] =
        aqua!(actor, workspace, [%{"title" => "Pick", "asks" => "one", "choices" => ["a", "b"]}])

      assert state(actor, workspace) == "needs_you"
      press = Prima.Card.press(id, card(actor, workspace, id).question, 0)

      assert {:error, {:entry, 0, :invalid_press}} =
               canvas(actor, workspace, [
                 %{
                   "card" => id,
                   "act" => "answer",
                   "question" => card(actor, workspace, id).question,
                   "picked" => [0]
                 }
               ])

      assert {:ok, _} =
               canvas(actor, workspace, [%{"card" => id, "act" => "answer", "press" => press}])

      assert %{answer: %{labels: ["a"], canvas: @canvas}} = card(actor, workspace, id)
      assert %{status: "answered"} = first(id)
      refute state(actor, workspace) == "needs_you"
      assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)
    end

    test "one record a batch: the first send writes it, a second none, and after its receipt the next writes one",
         %{actor: actor, held: held} do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Note"}])
      change = fn t -> [%{"card" => id, "act" => "change", "set" => %{"text" => t}}] end

      assert {:ok, %{recorded: true}} = canvas(actor, day, change.("1"))
      assert [%{source_kind: "thread", source_id: source} = record] = records(actor)
      assert source == day.id

      assert %{"thread_id" => ^source, "person_id" => _, "origin" => "interactive"} =
               record.snapshot

      assert {:ok, %{recorded: false}} = canvas(actor, day, change.("2"))
      assert [^record] = records(actor)

      :ok = Arca.ConsumerReceipts.record(actor, held.claim, held.slot, receipt(record, "applied"))
      assert records(actor) == []
      assert {:ok, %{recorded: true}} = canvas(actor, day, change.("3"))
      assert [_] = records(actor)
    end
  end

  # ---- the batch and its message -------------------------------------------

  describe "a batch" do
    setup %{actor: actor} do
      workspace = workspace!(actor)
      cards = aqua!(actor, workspace, [%{"title" => "A"}, %{"title" => "B"}, %{"title" => "C"}])

      ids =
        for %{id: id} <- cards do
          {:ok, %{rows: [row]}} =
            canvas(actor, workspace, [
              %{"card" => id, "act" => "change", "set" => %{"text" => "x"}}
            ])

          row.id
        end

      [record] = records(actor)
      {:ok, workspace: workspace, ids: ids, record: record}
    end

    test "is the thread's untold canvas rows by seq, each with its card and key",
         %{actor: actor, workspace: workspace, ids: ids} do
      assert {:ok, told} = Cards.batch(actor, workspace.id)
      assert Enum.map(told, & &1.row.id) == ids
      assert Enum.map(told, & &1.key) == Enum.map(told, &"C#{first(&1.card.id).seq}")
      assert {:error, :not_found} = Cards.batch(actor, "thread_nowhere")
    end

    test "a message lands when the rows are the oldest and the newest is quiet, names itself on them and writes its receipt",
         %{actor: actor, workspace: workspace, ids: ids, record: record, held: held} do
      assert {:error, {:not_quiet, left}} = tell(actor, workspace, ids, record, held)
      assert left > 0 and left <= 5_000
      quiet!(ids)

      assert {:ok, %{message: message}} = tell(actor, workspace, ids, record, held)

      assert Enum.map(ids, &Arca.Repo.get!(Message, &1).carried_by) ==
               List.duplicate(message.id, 3)

      assert {:ok, "applied"} = outcome(actor, record)
      assert records(actor) == []
      assert {:ok, []} = Cards.batch(actor, workspace.id)
    end

    test "naming the oldest two of three lands with its receipt and records a second record for the third",
         %{actor: actor, workspace: workspace, ids: [one, two, three], record: record, held: held} do
      quiet!([one, two, three])
      assert {:ok, %{message: message}} = tell(actor, workspace, [one, two], record, held)

      assert Enum.map([one, two, three], &Arca.Repo.get!(Message, &1).carried_by) ==
               [message.id, message.id, nil]

      assert {:ok, "applied"} = outcome(actor, record)
      assert [%{source_id: source} = second] = records(actor)
      assert source == workspace.id
      refute second.source_revision == record.source_revision
      assert {:ok, [%{row: %{id: ^three}}]} = Cards.batch(actor, workspace.id)
    end

    test "naming a row since gone, or rows that are not the oldest, lands nothing",
         %{actor: actor, workspace: workspace, ids: [one, two, three], record: record, held: held} do
      quiet!([one, two, three])
      before = length(rows(workspace.id))
      assert {:error, :batch_moved} = tell(actor, workspace, [two, three], record, held)
      assert {:error, :batch_moved} = tell(actor, workspace, ["msg_gone", one], record, held)
      assert {:error, :batch_moved} = tell(actor, workspace, [], record, held)
      assert length(rows(workspace.id)) == before
      assert :none = outcome(actor, record)
    end

    test "under a claim that lapsed it lands nothing: no message, no mark, no receipt and no second record",
         %{actor: actor, workspace: workspace, ids: [one, two, three], record: record, held: held} do
      quiet!([one, two, three])

      from(c in Arca.Schemas.JobClaim, where: c.kind == @consumer and c.key == ^actor.athanor_id)
      |> Arca.Repo.update_all(set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)])

      before = length(rows(workspace.id))
      assert {:error, :lapsed} = tell(actor, workspace, [one, two], record, held)
      assert length(rows(workspace.id)) == before

      assert Enum.map([one, two, three], &Arca.Repo.get!(Message, &1).carried_by) == [
               nil,
               nil,
               nil
             ]

      assert :none = outcome(actor, record)
      assert [^record] = records(actor)
    end
  end

  describe "the cross-day case" do
    test "Monday deleted before delivery: the batch is Tuesday's row alone", %{
      actor: actor,
      held: held
    } do
      monday = day!(actor)
      tuesday = day!(actor)
      [%{id: c1}] = aqua!(actor, monday, [%{"title" => "C1"}])
      [%{id: c2}] = aqua!(actor, tuesday, [%{"title" => "C2"}])
      change = fn id -> [%{"card" => id, "act" => "change", "set" => %{"text" => "x"}}] end

      {:ok, %{rows: [r1]}} = canvas(actor, tuesday, change.(c1), "daily")
      {:ok, %{rows: [r2]}} = canvas(actor, tuesday, change.(c2), "daily")
      [record] = records(actor)
      quiet!([r1.id, r2.id])

      {:ok, _} = Threads.delete(actor, monday.id, @grant)
      assert {:ok, [%{row: %{id: only}}]} = Cards.batch(actor, tuesday.id)
      assert only == r2.id

      assert {:error, :batch_moved} = tell(actor, tuesday, [r1.id, r2.id], record, held)
      assert {:ok, %{message: _}} = tell(actor, tuesday, [r2.id], record, held)
      assert {:ok, "applied"} = outcome(actor, record)
    end

    test "with every act's card gone the batch is empty, and Arca receipts the record under the lock",
         %{actor: actor, held: held} do
      monday = day!(actor)
      tuesday = day!(actor)
      [%{id: c1}] = aqua!(actor, monday, [%{"title" => "C1"}])

      {:ok, _} =
        canvas(
          actor,
          tuesday,
          [%{"card" => c1, "act" => "change", "set" => %{"text" => "x"}}],
          "daily"
        )

      [record] = records(actor)
      {:ok, _} = Threads.delete(actor, monday.id, @grant)
      before = length(rows(tuesday.id))

      assert {:ok, []} = Cards.batch(actor, tuesday.id)
      assert {:ok, "applied"} = Cards.close_record(actor, record, held.claim, held.slot)
      assert {:ok, "applied"} = outcome(actor, record)
      assert length(rows(tuesday.id)) == before
    end

    test "a send that commits before the empty batch's receipt is found by its read, and the record stays",
         %{actor: actor, held: held} do
      monday = day!(actor)
      tuesday = day!(actor)
      [%{id: c1}] = aqua!(actor, monday, [%{"title" => "C1"}])
      [%{id: c2}] = aqua!(actor, tuesday, [%{"title" => "C2"}])
      change = fn id -> [%{"card" => id, "act" => "change", "set" => %{"text" => "x"}}] end

      {:ok, %{recorded: true}} = canvas(actor, tuesday, change.(c1), "daily")
      [record] = records(actor)
      {:ok, _} = Threads.delete(actor, monday.id, @grant)
      {:ok, %{recorded: false}} = canvas(actor, tuesday, change.(c2), "daily")

      assert {:error, :batch_waiting} = Cards.close_record(actor, record, held.claim, held.slot)
      assert :none = outcome(actor, record)
      assert [^record] = records(actor)
    end
  end

  describe "a thread that no longer takes one" do
    setup %{actor: actor} do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Note"}])

      {:ok, %{rows: [row]}} =
        canvas(actor, day, [%{"card" => id, "act" => "change", "set" => %{"text" => "x"}}])

      quiet!([row.id])
      [record] = records(actor)
      {:ok, day: day, row: row, record: record}
    end

    test "archived: the message is refused and writes nothing; the refused receipt is written",
         %{actor: actor, day: day, row: row, record: record, held: held} do
      {:ok, _} = Threads.archive(actor, day.id)
      before = length(rows(day.id))
      assert {:error, :thread_archived} = tell(actor, day, [row.id], record, held)
      assert length(rows(day.id)) == before
      assert {:ok, [_]} = Cards.batch(actor, day.id)

      assert {:ok, "refused"} = Cards.close_record(actor, record, held.claim, held.slot)
      assert {:ok, "refused"} = outcome(actor, record)
    end

    test "deleted since it was read: the message makes no row, and the refused receipt is written",
         %{actor: actor, day: day, row: row, record: record, held: held} do
      {:ok, _} = Threads.delete(actor, day.id, @grant)
      assert {:error, :thread_not_found} = tell(actor, day, [row.id], record, held)
      assert Arca.Repo.aggregate(from(m in Message, where: m.thread_id == ^day.id), :count) == 0
      assert {:ok, "refused"} = Cards.close_record(actor, record, held.claim, held.slot)
    end

    test "opened again since: nothing is written and the record stays pending",
         %{actor: actor, day: day, record: record, held: held} do
      {:ok, _} = Threads.archive(actor, day.id)
      cancel!(actor, turn!(actor, day))
      refute elem(Threads.get(actor, day.id), 1).archived_at

      assert {:error, :batch_waiting} = Cards.close_record(actor, record, held.claim, held.slot)
      assert :none = outcome(actor, record)
      assert [^record] = records(actor)
    end
  end

  # ---- reading -------------------------------------------------------------

  describe "reading" do
    test "a card answers its jobs and its files, the newest first, at most as many as asked with a count of the rest",
         %{actor: actor} do
      day = day!(actor)
      [%{id: id, key: key}] = aqua!(actor, day, [%{"title" => "Report"}])

      for n <- 1..3 do
        {:ok, _} =
          TurnStorage.accept_message(actor, day.id, %{
            message: %{
              author: "aqua",
              sent_by: "aqua",
              content: "file #{n}",
              card_id: id,
              payload: %{
                "attachments" => [
                  %{
                    "filename" => "f#{n}.txt",
                    "stored_name" => "s#{n}",
                    "media_type" => "text/plain",
                    "size" => n
                  }
                ]
              }
            }
          })
      end

      assert {:ok, %{cards: [entry]}} = Cards.read(actor, day.id, card: key, per_card: 2)
      assert %{key: ^key, files: [%{name: "f3.txt"}, %{name: "f2.txt"}], files_more: 1} = entry
      assert %{jobs: [], jobs_more: 0} = entry
      assert {:error, :not_found} = Cards.read(actor, day.id, card: "C999")
    end

    test "a card of another athanor is not found", %{actor: actor} do
      day = day!(actor)
      [%{id: id, key: key}] = aqua!(actor, day, [%{"title" => "Mine"}])

      Arca.Test.Actor.athanor!("ath_cards_other")
      other = Arca.Test.Actor.local(athanor_id: "ath_cards_other")
      {:ok, theirs} = Arca.Test.Days.thread(other)

      assert {:error, :not_found} = Cards.read(other, day.id)
      assert {:ok, %{cards: []}} = Cards.read(other, theirs.id)
      assert {:error, :not_found} = Cards.batch(other, day.id)

      assert {:error, {:card, :not_found}} =
               act(other, theirs, %{"card" => id, "act" => "dismiss"})

      turn = turn!(other, theirs)

      assert {:error, {:entry, 0, :not_found}} =
               put(other, turn, [%{"card" => key, "text" => "x"}])

      assert {:error, {:entry, 0, :not_found}} =
               canvas(other, theirs, [%{"card" => id, "act" => "dismiss"}])
    end
  end

  describe "the announcement" do
    test "each committed change is told once, with the thread and the cards; a refusal tells nothing",
         %{actor: actor} do
      ref = make_ref()
      me = self()
      handler = "cards-test-#{inspect(ref)}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :arca, :card, :changed],
          fn _event, measurements, metadata, _ -> send(me, {ref, measurements, metadata}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Told"}])

      assert_receive {^ref, %{count: 1},
                      %{thread_id: thread_id, cards: [^id], instance: instance}}

      assert thread_id == day.id
      assert instance == actor.instance

      {:ok, _} = act(actor, day, %{"card" => id, "act" => "dismiss"})
      assert_receive {^ref, %{count: 1}, %{cards: [^id]}}

      {:error, _} = act(actor, day, %{"card" => id, "act" => "dismiss"})
      refute_receive {^ref, _, _}
    end
  end
end
