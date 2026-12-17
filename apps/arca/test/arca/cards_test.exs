# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CardsTest do
  @moduledoc """
  A thread's cards at their owner (`Arca.Cards`): Aqua's rows under its
  turn's fence, the person's act inside a message's acceptance, a
  canvas's send and its batch, the record that has Aqua told and the
  message that tells it, reading across days, and a thread's deletion
  with its cards. Two writes "at once" race on connections of their own,
  outside the sandbox and in an athanor of the case's own, released
  together once both are ready: the database's one write lock decides
  their order, and each must end.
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

    # A case racing on connections of its own writes nothing in the
    # sandbox: a sandbox write holds the one write lock until the case
    # ends, and every racer would wait behind it.
    if tags[:own_connections] do
      :ok
    else
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      {:ok, claim} = claim(actor.athanor_id, @consumer)
      {:ok, slot} = Arca.ControlPlane.member_slot(Arca.Test.SuiteBoot.instance())
      {:ok, actor: actor, held: %{claim: claim, slot: slot}}
    end
  end

  defp claim(key, kind),
    do: Arca.JobClaims.claim(Arca.Test.SuiteBoot.instance(), kind, key, "boot_test", 60_000)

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
          sent_by: "person",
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

  # An accepted turn started under its athanor's standing, as the loop
  # starts one.
  defp started!(actor, thread) do
    turn = turn!(actor, thread)

    {:ok, started} =
      TurnStorage.start(actor, turn.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: turn.fence
      })

    started
  end

  # The athanor's standing moved: a transition raised its generation.
  defp moved!(athanor_id) do
    {1, _} =
      Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id),
        inc: [security_generation: 1]
      )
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

  # One act on a card, sent alone from the canvas of `thread`: the row it
  # writes, or the refusal of its one entry.
  defp act(actor, thread, act) do
    case canvas(actor, thread, [act]) do
      {:ok, %{rows: [row]}} -> {:ok, row}
      {:error, {:entry, 0, reason}} -> {:error, reason}
      refused -> refused
    end
  end

  # A request of Aqua's to the planner in `thread`.
  defp ask(actor, thread, task, attrs \\ []) do
    TurnStorage.accept_message(actor, thread.id, %{
      message:
        Map.merge(
          %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "planner",
            status: "pending",
            content: task
          },
          Map.new(attrs)
        )
    })
  end

  # A send from a live frame of the actor's person bound to `frame`, the
  # thread's own binding unless named.
  defp canvas(actor, thread, acts, frame \\ nil) do
    binding = frame || thread.id

    Cards.send(actor, thread.id, %{
      frame: binding,
      canvas: @canvas,
      acts: acts,
      person_id: actor.user_id,
      origin: :interactive,
      frame_credential: if(is_binary(binding), do: own_frame!(actor, binding).id)
    })
  end

  # A send from the frame `frame`, a credential row, bound to `binding`.
  defp own_send(actor, thread, frame, acts, binding \\ nil) do
    Cards.send(actor, thread.id, %{
      frame: binding || thread.id,
      canvas: @canvas,
      acts: acts,
      person_id: actor.user_id,
      origin: :interactive,
      frame_credential: frame.id
    })
  end

  defp own_frame!(actor, binding), do: Arca.Test.Cards.frame!(actor, binding)

  # The workspace thread's own canvas named, by a turn that then ends.
  defp name!(actor, workspace, canvas) do
    turn = turn!(actor, workspace)

    {:ok, _} =
      Threads.name_workspace(actor, turn.id, workspace.id, %{fence: turn.fence, canvas: canvas})

    cancel!(actor, turn)
  end

  defp card(actor, thread, id) do
    {:ok, %{cards: cards}} = Cards.read(actor, thread.id)
    Enum.find_value(cards, fn %{card: card} -> card.id == id && card end)
  end

  # The revision a page reads of a card, which its change names as its
  # base: 1 for a card the thread does not reach.
  defp rev(actor, thread, id) do
    case card(actor, thread, id) do
      %Prima.Card{revision: revision} -> revision
      nil -> 1
    end
  end

  defp first(id), do: Arca.Repo.get!(Message, id)

  defp state(actor, thread), do: elem(Threads.get(actor, thread.id), 1).workspace_state

  # Whether a card of `thread` waits on its person, as its state rule and
  # the idle archive read it.
  defp waits?(actor, thread) do
    {:ok, waits} =
      Arca.Repo.read_transaction(fn ->
        TurnStorage.card_waits?(actor, Arca.Repo.get!(Thread, thread.id))
      end)

    waits
  end

  defp on_day(key, %{day: %Date{} = day}), do: "#{Date.to_iso8601(day)}/#{key}"

  defp rows(thread_id),
    do:
      Arca.Repo.all(from(m in Message, where: m.thread_id == ^thread_id, order_by: [asc: m.seq]))

  # The `card_send` records of `thread` the delivery has not receipted.
  defp records(actor, thread) do
    {:ok, records} = Arca.Outbox.pending(actor, @consumer, "card_send")
    Enum.filter(records, &(&1.source_id == thread.id))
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

  # Two writes released together, each on a connection of its own from
  # the pool: neither starts before both are ready.
  defp race(one, two) do
    parent = self()

    tasks =
      for fun <- [one, two] do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> unboxed(fun)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    List.to_tuple(Task.await_many(tasks, 30_000))
  end

  # The suite's pool, bound for `fun`'s length, outside the sandbox.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fun) end)
  end

  # An athanor no other case names, committed, whose rows go with it when
  # the case ends.
  defp unboxed_athanor! do
    athanor_id = "ath_cards_race_#{System.unique_integer([:positive])}"
    actor = Arca.Test.Actor.local(athanor_id: athanor_id)

    on_exit(fn ->
      unboxed(fn ->
        {:ok, _} = Arca.Test.TenantTables.delete_all_for(actor)
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id))
      end)
    end)

    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor_id) end)
    actor
  end

  @doc false
  # Telemetry's hook of the snapshot case: once the reading process has
  # read its first message rows, `between` runs before it reads on.
  def between(_event, _measurements, %{source: "messages"}, %{reader: reader, between: between}) do
    if self() == reader and is_nil(Process.get(:cards_between)) do
      Process.put(:cards_between, true)
      between.()
    end

    :ok
  end

  def between(_event, _measurements, _metadata, _config), do: :ok

  # ---- revisions and locks -------------------------------------------------

  describe "two writes at once" do
    @tag :own_connections
    test "to one card get two revisions and fold in that order" do
      actor = unboxed_athanor!()

      {day, turn, id, key} =
        unboxed(fn ->
          day = day!(actor)
          turn = turn!(actor, day)
          {:ok, [%{id: id, key: key, revision: 1}]} = put(actor, turn, [%{"title" => "Plan"}])
          {day, turn, id, key}
        end)

      {{:ok, [one]}, {:ok, [two]}} =
        race(
          fn -> put(actor, turn, [%{"card" => key, "text" => "one"}]) end,
          fn -> put(actor, turn, [%{"card" => key, "text" => "two"}]) end
        )

      assert Enum.sort([one.revision, two.revision]) == [2, 3]
      later = if one.revision == 3, do: "one", else: "two"
      assert %{revision: 3, fields: %{"text" => ^later}} = unboxed(fn -> card(actor, day, id) end)
    end

    @tag :own_connections
    test "a fenced put and a stop of the same thread both end: neither waits on the other" do
      actor = unboxed_athanor!()

      {workspace, turn} =
        unboxed(fn ->
          workspace = workspace!(actor)
          {workspace, turn!(actor, workspace)}
        end)

      {put, stop} =
        race(
          fn -> put(actor, turn, [%{"title" => "Plan"}]) end,
          fn ->
            TurnStorage.stop_work(actor, workspace.id, Map.put(@grant, :error, "stopped"))
          end
        )

      assert {:ok, _} = stop
      assert match?({:ok, [_]}, put) or put in [{:error, :not_open}, {:error, :superseded}]
      assert unboxed(fn -> state(actor, workspace) end) == "stopped"
    end

    @tag :own_connections
    test "two calls that would each write half of a loop: one lands and the other is refused" do
      actor = unboxed_athanor!()

      {day, turn, [%{key: a, id: a_id}, %{key: b, id: b_id}]} =
        unboxed(fn ->
          day = day!(actor)
          turn = turn!(actor, day)
          {:ok, made} = put(actor, turn, [%{"title" => "A"}, %{"title" => "B"}])
          {day, turn, made}
        end)

      answers =
        race(
          fn -> put(actor, turn, [%{"card" => a, "inside" => b}]) end,
          fn -> put(actor, turn, [%{"card" => b, "inside" => a}]) end
        )
        |> Tuple.to_list()

      assert [{:error, {:entry, 0, {"inside", :loop}}}, {:ok, [_]}] = Enum.sort(answers)

      inside =
        unboxed(fn ->
          [card(actor, day, a_id).fields["inside"], card(actor, day, b_id).fields["inside"]]
        end)

      assert Enum.sort(inside, :desc) |> tl() == [nil]
    end

    @tag :own_connections
    test "a canvas's change on the revision it read and Aqua's put of params at once: the act lands first or is stale" do
      actor = unboxed_athanor!()

      {day, turn, id, key} =
        unboxed(fn ->
          day = day!(actor)
          turn = turn!(actor, day)

          {:ok, [%{id: id, key: key}]} =
            put(actor, turn, [%{"title" => "Map", "params" => %{"zoom" => 1}}])

          {day, turn, id, key}
        end)

      {mine, aquas} =
        race(
          fn ->
            act(actor, day, %{
              "card" => id,
              "act" => "change",
              "set" => %{"params" => %{"zoom" => 2, "pin" => "home"}},
              "base" => 1
            })
          end,
          fn -> put(actor, turn, [%{"card" => key, "params" => %{"zoom" => 3}}]) end
        )

      # The act names the revision its page read: it lands before Aqua's
      # put, or after it is refused stale with the revision Aqua's put
      # left; Aqua's put lands either way and its value stands.
      case mine do
        {:ok, %{card_rev: 2}} -> assert {:ok, [%{revision: 3}]} = aquas
        {:error, {:stale, 2}} -> assert {:ok, [%{revision: 2}]} = aquas
      end

      assert unboxed(fn -> card(actor, day, id) end).fields["params"] == %{"zoom" => 3}
    end
  end

  describe "a deletion's read" do
    # What a deletion takes is read before the person is asked: on a
    # snapshot, so it answers while another process holds the database's
    # one write lock.
    @tag :own_connections
    test "answers while another process holds the write lock" do
      actor = unboxed_athanor!()
      day = unboxed(fn -> day!(actor) end)
      parent = self()

      holder =
        Task.async(fn ->
          unboxed(fn ->
            Arca.Repo.locking_transaction(fn ->
              send(parent, :held)

              receive do
                :release -> :ok
              end
            end)
          end)
        end)

      assert_receive :held, 5_000
      reader = Task.async(fn -> unboxed(fn -> Threads.deletion(actor, day.id) end) end)
      held = Task.yield(reader, 5_000)
      send(holder.pid, :release)
      assert {:ok, :ok} = Task.await(holder, 30_000)
      # An answer already in ends the reader; one still waiting is stopped.
      if is_nil(held), do: Task.shutdown(reader)

      assert {:ok, {:ok, %{threads: [%{id: id}]}}} = held
      assert id == day.id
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

      for tens <- Enum.chunk_every(1..250, 20) do
        assert {:ok, results} = put(actor, turn, for(n <- tens, do: %{"title" => "Card #{n}"}))
        assert length(results) == length(tens)
      end

      assert {:ok, [%{revision: 1, stands: "open"}]} =
               put(actor, turn, [%{"title" => "One more"}])

      assert {:ok, %{cards: cards}} = Cards.read(actor, day.id)
      assert Enum.count(cards, &(&1.card.thread_id == day.id and &1.card.stands == "open")) == 251
    end

    test "a put under a fence the turn no longer holds is refused and writes nothing",
         %{actor: actor} do
      day = day!(actor)
      turn = turn!(actor, day)
      before = length(rows(day.id))

      assert {:error, :superseded} =
               Cards.put(actor, turn.id, %{fence: turn.fence + 1, cards: [%{"title" => "Late"}]})

      assert length(rows(day.id)) == before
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
        aqua!(actor, monday, [
          %{
            "title" => "Which?",
            "text" => "Monday's words",
            "asks" => "one",
            "choices" => ["a", "b"]
          }
        ])

      aqua!(actor, tuesday, [%{"card" => on_day(key, monday), "text" => "Tuesday's words"}])
      aqua!(actor, wednesday, [%{"card" => on_day(key, monday), "choices" => ["c", "d"]}])

      seen = card(actor, wednesday, id)

      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)

      assert seen.fields["text"] == "Tuesday's words"
      after_it = card(actor, wednesday, id)
      assert after_it.fields["text"] == "Monday's words"
      assert after_it.fields["choices"] == ["c", "d"]
      refute after_it.question == seen.question

      before = length(rows(wednesday.id))

      answer = fn question, picked ->
        %{"card" => id, "act" => "answer", "question" => question, "picked" => [picked]}
      end

      assert {:error, :changed} = act(actor, wednesday, answer.(seen.question, 0))

      assert length(rows(wednesday.id)) == before

      # The question as it now reads takes it.
      assert {:ok, %{card_id: ^id, card_rev: 4}} =
               act(actor, wednesday, answer.(after_it.question, 1))

      assert %{answer: %{labels: ["d"], picked: [1]}} = card(actor, wednesday, id)
      assert %{status: "answered"} = first(id)
    end

    test "a second is refused, from another day's thread too", %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)
      [%{id: id}] = aqua!(actor, monday, [%{"title" => "Why?", "asks" => "words"}])
      %{question: question} = card(actor, tuesday, id)
      answer = %{"card" => id, "act" => "answer", "question" => question, "words" => "because"}

      assert {:ok, %{card_id: ^id}} = act(actor, tuesday, answer)
      assert %{status: "answered"} = first(id)
      before = length(rows(wednesday.id))

      assert {:error, :answered} = act(actor, tuesday, %{answer | "words" => "again"})
      assert {:error, :answered} = act(actor, wednesday, answer)
      assert length(rows(wednesday.id)) == before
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

      assert {:error, :too_many_picks} =
               act(actor, day, answer.(one, %{"picked" => [0, 1]}))

      assert {:error, :invalid_pick} = act(actor, day, answer.(one, %{"picked" => [2]}))

      assert {:error, :picks_on_words} =
               act(actor, day, answer.(words, %{"picked" => [0]}))

      assert {:error, :empty_answer} =
               act(actor, day, answer.(words, %{"words" => "  "}))

      assert {:error, :not_asked} = act(actor, day, answer.(note, %{"words" => "x"}))

      # An answer names its question; a press is no key of it.
      assert {:error, :invalid_act} =
               act(actor, day, %{"card" => one, "act" => "answer", "picked" => [0]})

      assert {:error, :invalid_act} =
               act(actor, day, answer.(one, %{"picked" => [0], "press" => "#{one}:#{q.(one)}:0"}))

      # Words are at most 4,096 code points.
      assert {:error, {"words", :too_long}} =
               act(actor, day, answer.(words, %{"words" => String.duplicate("é", 4_097)}))

      # Counted in code points, not graphemes: 2,049 letters with a
      # combining acute are 2,049 graphemes and 4,098 code points.
      assert {:error, {"words", :too_long}} =
               act(actor, day, answer.(words, %{"words" => String.duplicate("e\u0301", 2_049)}))

      assert {:ok, _} =
               act(actor, day, answer.(words, %{"words" => String.duplicate("é", 4_096)}))

      assert {:ok, _} = act(actor, day, answer.(one, %{"picked" => [1], "words" => "and why"}))
      assert %{answer: %{picked: [1], labels: ["b"], words: "and why"}} = card(actor, day, one)
    end

    test "its checks run in §3.3's order: the card before an unknown key, the question before a pick",
         %{actor: actor} do
      day = day!(actor)

      [%{id: closed}, %{id: open}] =
        aqua!(actor, day, [
          %{"title" => "Closed", "asks" => "one", "choices" => ["a", "b"], "mark" => "done"},
          %{"title" => "Open", "asks" => "one", "choices" => ["a", "b"]}
        ])

      assert {:error, :not_open} =
               act(actor, day, %{"card" => closed, "act" => "dismiss", "colour" => "red"})

      assert {:error, :not_open} =
               act(actor, day, %{"card" => closed, "act" => "wave"})

      assert {:error, :changed} =
               act(actor, day, %{
                 "card" => open,
                 "act" => "answer",
                 "question" => "q:not-this-one",
                 "picked" => ["first"]
               })

      assert {:error, :invalid_pick} =
               act(actor, day, %{
                 "card" => open,
                 "act" => "answer",
                 "question" => card(actor, day, open).question,
                 "picked" => ["first"]
               })
    end
  end

  describe "a canvas's change" do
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

      change = %{
        "card" => id,
        "act" => "change",
        "set" => %{"title" => "Which day?"},
        "base" => 2
      }

      assert {:ok, %{card_rev: 3, kind: "card", content: "Which day?"}} =
               act(actor, workspace, change)

      assert %{fields: %{"title" => "Which day?"}, answer: nil, waits: true} =
               card(actor, workspace, id)

      assert %{status: "pending"} = first(id)
      assert state(actor, workspace) == "needs_you"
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

      change = fn id ->
        %{"card" => id, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}
      end

      assert {:error, :dismissed} = act(actor, day, change.(dismissed))
      assert {:error, :hidden} = act(actor, day, change.(inside))
      assert {:error, :not_open} = act(actor, day, change.(closed))

      assert {:error, {"kind", :unknown}} =
               act(actor, day, %{change.(free) | "set" => %{"kind" => "task"}})

      assert length(rows(day.id)) == before
    end

    test "a deletion keeps the bound: Wednesday's value stands alone once Tuesday goes",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)
      big = String.duplicate("x", 4_000)

      [%{id: id, key: key}] =
        aqua!(actor, monday, [%{"title" => "Map", "params" => %{"a" => big}}])

      aqua!(actor, tuesday, [%{"card" => on_day(key, monday), "params" => %{}}])
      aqua!(actor, wednesday, [%{"card" => on_day(key, monday), "params" => %{"b" => big}}])

      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)
      assert card(actor, wednesday, id).fields["params"] == %{"b" => big}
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

      {:ok, %{cards: [%{threads: threads}]}} =
        Cards.read(actor, wednesday.id, card: on_day(key, monday))

      assert tuesday.id in threads and monday.id in threads

      {:ok, %{read_threads: read}} =
        TurnStorage.join_read(actor, turn.id, %{
          fence: turn.fence,
          read: threads,
          also: fn _row -> %{names: [], copies: [], from: [], cites: nil} end
        })

      assert tuesday.id in read
      generation = Arca.Repo.get!(Thread, wednesday.id).brain_generation

      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)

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

      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)
      assert %{hidden: false} = card(actor, monday, q)
      assert %{status: "pending"} = first(q)

      # Dismissed again from another day, then moved out by Aqua.
      wednesday = day!(actor)
      {:ok, _} = act(actor, wednesday, %{"card" => group, "act" => "dismiss"})
      assert %{status: nil} = first(q)
      [_] = aqua!(actor, wednesday, [%{"card" => on_day(q_key, monday), "inside" => ""}])
      assert %{hidden: false} = card(actor, monday, q)
      assert %{status: "pending"} = first(q)
    end

    test "a card moved out of a dismissed group by inside has the cards inside it wait again",
         %{actor: actor} do
      day = day!(actor)

      [%{id: group}, %{key: p_key}, %{id: q}] =
        aqua!(actor, day, [
          %{"as" => "g", "title" => "Group"},
          %{"as" => "p", "title" => "Part", "inside" => "g"},
          %{"title" => "Q", "inside" => "p", "asks" => "words"}
        ])

      {:ok, _} = act(actor, day, %{"card" => group, "act" => "dismiss"})
      assert %{status: nil} = first(q)

      [_] = aqua!(actor, day, [%{"card" => p_key, "inside" => ""}])
      assert %{hidden: false, waits: true} = card(actor, day, q)
      assert %{status: "pending"} = first(q)
    end

    test "a card the deletion closes again is settled closed: its first row and its thread read as its fold",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      [%{id: q, key: q_key}] = aqua!(actor, monday, [%{"title" => "Q", "asks" => "words"}])
      [_] = aqua!(actor, monday, [%{"card" => q_key, "mark" => "done"}])
      assert %{status: nil, resolved_by: done_by} = first(q)
      assert is_binary(done_by)
      refute waits?(actor, monday)

      # Tuesday opens it again, and it waits.
      [_] = aqua!(actor, tuesday, [%{"card" => on_day(q_key, monday), "mark" => "open"}])
      assert %{status: "pending", resolved_by: nil} = first(q)
      assert waits?(actor, monday)

      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)

      assert %{stands: "done", waits: false, closed_by: ^done_by, closed_at: closed_at} =
               card(actor, monday, q)

      assert %{status: nil, resolved_by: ^done_by, resolved_at: ^closed_at} = first(q)
      refute waits?(actor, monday)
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
      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)
      assert %{status: "pending"} = first(q)

      wednesday = day!(actor)
      aqua!(actor, wednesday, [%{"card" => on_day(q_key, monday), "text" => "more"}])

      # A person's act stored as their post keeps its words and loses its
      # link, as a post on the card does.
      changed =
        Arca.Test.Cards.person_act!(
          actor,
          wednesday,
          q,
          %{"act" => "change", "set" => %{"text" => "mine"}},
          %{"key" => on_day(q_key, monday), "title" => "Q"},
          "mine"
        )

      assert %{card_id: ^q, card_rev: 3} = changed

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

      {:ok, _} = Arca.Test.Deletion.delete(actor, monday.id, @grant)

      assert Enum.filter(rows(wednesday.id), &(&1.kind == "card")) == []

      assert %{card_id: nil, card_rev: nil, content: "check it"} =
               Arca.Repo.get!(Message, request.id)

      assert %{card_id: nil, card_rev: nil, kind: "text"} = Arca.Repo.get!(Message, changed.id)

      assert {:ok, %{cards: cards}} = Cards.read(actor, wednesday.id)
      refute Enum.any?(cards, &(&1.card.id == q))
    end
  end

  # ---- a canvas's send -----------------------------------------------------

  describe "a canvas's send" do
    # The provider names the frame's credential; every end of an own
    # thread's frame (its canvas named anew, the person's layout
    # published) revokes it, so it is read live at the act's commit, as a
    # shared thread's act reads it.
    test "in an own thread needs its frame's credential live at commit: a canvas named anew " <>
           "and a layout published each revoke it, and nothing lands",
         %{actor: actor} do
      workspace = workspace!(actor)
      [%{id: id}] = aqua!(actor, workspace, [%{"title" => "Plan"}])
      named = own_frame!(actor, workspace.id)
      name!(actor, workspace, "t:bob.kanban")
      before = length(rows(workspace.id))

      assert {:error, :revoked} =
               own_send(actor, workspace, named, [change(id, %{"text" => "x"}, 1)])

      assert length(rows(workspace.id)) == before

      # A person whose id a layout names.
      person = %{actor | user_id: "usr_cards_layout"}
      day = day!(person)
      [%{id: daily_card}] = aqua!(person, day, [%{"title" => "Today"}])
      drawn = own_frame!(person, "daily")

      {:ok, _} =
        Arca.Layouts.publish(
          person,
          person.user_id,
          %Prima.Layout{Prima.Layout.default() | daily: "t:bob.day", workspace: "t:bob.work"},
          0
        )

      before = length(rows(day.id))

      assert {:error, :revoked} =
               own_send(person, day, drawn, [change(daily_card, %{"text" => "x"}, 1)], "daily")

      assert length(rows(day.id)) == before
    end

    test "every act or none: three changes write three rows in the server's voice, of no turn, each naming the canvas",
         %{actor: actor} do
      workspace = workspace!(actor)

      [%{id: a}, %{id: b}, %{id: c}] =
        aqua!(actor, workspace, [%{"title" => "A"}, %{"title" => "B"}, %{"title" => "C"}])

      change = fn id, title ->
        %{
          "card" => id,
          "act" => "change",
          "set" => %{"title" => title},
          "base" => rev(actor, workspace, id)
        }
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

      # A list of no act, and an entry that carries a client's id.
      assert {:error, :no_acts} = canvas(actor, workspace, [])

      assert {:error, {:entry, 0, :invalid_act}} =
               canvas(actor, workspace, [Map.put(change.(a, "x"), "client_id", "c-9")])

      assert length(rows(workspace.id)) == before

      # A pinned reference the grammar refuses writes nothing either.
      assert {:error, {:entry, 0, {"canvas", :invalid}}} =
               Cards.send(actor, workspace.id, %{
                 frame: workspace.id,
                 canvas: "not a reference",
                 acts: [change.(a, "x")],
                 person_id: actor.user_id,
                 origin: :interactive,
                 frame_credential: own_frame!(actor, workspace.id).id
               })
    end

    test "its acts are judged as its earlier acts leave the cards: a dismissal hides the cards inside",
         %{actor: actor} do
      workspace = workspace!(actor)

      [%{id: group}, %{id: inner}] =
        aqua!(actor, workspace, [
          %{"as" => "g", "title" => "Group"},
          %{"title" => "Inner", "inside" => "g"}
        ])

      before = length(rows(workspace.id))

      assert {:error, {:entry, 1, :hidden}} =
               canvas(actor, workspace, [
                 %{"card" => group, "act" => "dismiss"},
                 %{"card" => inner, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}
               ])

      assert length(rows(workspace.id)) == before
    end

    test "its acts see the relations as the fold stands them: one a deletion left on a loop stays absent",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      wednesday = day!(actor)

      [%{id: b, key: b_key}, %{id: a, key: a_key}, %{id: c}] =
        aqua!(actor, monday, [
          %{"as" => "b", "title" => "B"},
          %{"as" => "a", "title" => "A", "inside" => "b"},
          %{"title" => "C", "inside" => "a"}
        ])

      [_] = aqua!(actor, tuesday, [%{"card" => on_day(a_key, monday), "inside" => ""}])

      [_] =
        aqua!(actor, wednesday, [
          %{"card" => on_day(b_key, monday), "inside" => on_day(a_key, monday)}
        ])

      # Without Tuesday, A inside B and B inside A lie on a loop and read as
      # absent; C stays inside A.
      {:ok, _} = Arca.Test.Deletion.delete(actor, tuesday.id, @grant)
      refute Map.has_key?(card(actor, wednesday, a).fields, "inside")
      refute Map.has_key?(card(actor, wednesday, b).fields, "inside")
      assert %{fields: %{"inside" => ^a}} = card(actor, wednesday, c)

      assert {:ok, %{rows: [_, _, _]}} =
               canvas(
                 actor,
                 wednesday,
                 [
                   %{"card" => a, "act" => "change", "set" => %{"title" => "A2"}, "base" => 1},
                   %{"card" => b, "act" => "dismiss"},
                   %{"card" => c, "act" => "change", "set" => %{"title" => "C2"}, "base" => 1}
                 ],
                 "daily"
               )

      assert %{stands: "dismissed"} = card(actor, wednesday, b)

      assert %{hidden: false, fields: %{"title" => "C2", "inside" => ^a}} =
               card(actor, wednesday, c)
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
      question = card(actor, workspace, id).question

      # A canvas answers in the person's shape; a press is no key of it.
      assert {:error, {:entry, 0, :invalid_act}} =
               canvas(actor, workspace, [
                 %{"card" => id, "act" => "answer", "press" => "#{id}:#{question}:0"}
               ])

      assert {:ok, _} =
               canvas(actor, workspace, [
                 %{
                   "card" => id,
                   "act" => "answer",
                   "question" => question,
                   "picked" => [0],
                   "words" => "today"
                 }
               ])

      assert %{answer: %{labels: ["a"], words: "today", canvas: @canvas}} =
               card(actor, workspace, id)

      assert %{status: "answered"} = first(id)
      refute state(actor, workspace) == "needs_you"
      assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)
    end

    test "one record a batch: the first send writes it, a second none, and after its receipt the next writes one",
         %{actor: actor, held: held} do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Note"}])

      change = fn t ->
        [
          %{
            "card" => id,
            "act" => "change",
            "set" => %{"text" => t},
            "base" => rev(actor, day, id)
          }
        ]
      end

      # A first send refused records nothing.
      assert {:error, {:entry, 1, :named_twice}} =
               canvas(actor, day, change.("0") ++ change.("0"))

      assert records(actor, day) == []

      assert {:ok, %{recorded: true}} = canvas(actor, day, change.("1"))
      assert [%{source_kind: "thread", source_id: source} = record] = records(actor, day)
      assert source == day.id

      assert %{"thread_id" => ^source, "person_id" => _, "origin" => "interactive"} =
               record.snapshot

      assert {:ok, %{recorded: false}} = canvas(actor, day, change.("2"))
      assert [^record] = records(actor, day)

      :ok = Arca.ConsumerReceipts.record(actor, held.claim, held.slot, receipt(record, "applied"))
      assert records(actor, day) == []
      assert {:ok, %{recorded: true}} = canvas(actor, day, change.("3"))
      assert [_] = records(actor, day)
    end

    test "a send of params changes alone writes its rows and no record, opens no turn, and no batch ever holds them",
         %{actor: actor, held: held} do
      workspace = workspace!(actor)
      [%{id: a}, %{id: b}] = aqua!(actor, workspace, [%{"title" => "A"}, %{"title" => "B"}])

      move = fn id, column ->
        %{
          "card" => id,
          "act" => "change",
          "set" => %{"params" => %{"column" => column}},
          "base" => rev(actor, workspace, id)
        }
      end

      assert {:ok, %{rows: [moved_a, moved_b], recorded: false}} =
               canvas(actor, workspace, [move.(a, "doing"), move.(b, "next")])

      assert records(actor, workspace) == []
      assert {:ok, []} = Cards.batch(actor, workspace.id)
      assert {:ok, []} = TurnStorage.open_turns(actor, workspace.id)

      assert %{fields: %{"params" => %{"column" => "doing"}}, params_by: %{canvas: @canvas}} =
               card(actor, workspace, a)

      # A send holding another act is told, its batch that act alone: the
      # move beside it and the moves before stay out, nor hold its quiet.
      assert {:ok, %{rows: [titled, moved_again], recorded: true}} =
               canvas(actor, workspace, [
                 %{"card" => a, "act" => "change", "set" => %{"title" => "A2"}, "base" => 2},
                 move.(b, "doing")
               ])

      [record] = records(actor, workspace)
      assert {:ok, [%{row: %{id: told}}]} = Cards.batch(actor, workspace.id)
      assert told == titled.id

      quiet!([titled.id])
      assert {:ok, %{message: message}} = tell(actor, workspace, [titled.id], record, held)

      assert Enum.map([titled, moved_a, moved_b, moved_again], &first(&1.id).carried_by) ==
               [message.id, nil, nil, nil]

      assert records(actor, workspace) == []
      assert {:ok, []} = Cards.batch(actor, workspace.id)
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
              %{"card" => id, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}
            ])

          row.id
        end

      [record] = records(actor, workspace)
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
         %{
           actor: actor,
           workspace: workspace,
           ids: [one, two, three] = ids,
           record: record,
           held: held
         } do
      assert {:error, {:not_quiet, left}} = tell(actor, workspace, ids, record, held)
      assert left > 0 and left <= 5_000

      # The rows it names are old; the batch's newest is not.
      quiet!([one, two])
      assert {:error, {:not_quiet, left}} = tell(actor, workspace, [one, two], record, held)
      assert left > 0 and left <= 5_000
      quiet!([three])

      assert {:ok, %{message: message}} = tell(actor, workspace, ids, record, held)

      assert Enum.map(ids, &Arca.Repo.get!(Message, &1).carried_by) ==
               List.duplicate(message.id, 3)

      assert {:ok, "applied"} = outcome(actor, record)
      assert records(actor, workspace) == []
      assert {:ok, []} = Cards.batch(actor, workspace.id)
    end

    test "it lands only with the receipt of its thread's record, under the delivery's claim on the athanor",
         %{actor: actor, workspace: workspace, ids: ids, record: record, held: held} do
      quiet!(ids)
      before = length(rows(workspace.id))

      assert {:error, :receipt_required} =
               tell(actor, workspace, ids, record, held, %{receipt: nil})

      # A receipt for a record that is not the thread's pending one.
      other = %{record | source_revision: "2000-01-01T00:00:00Z"}
      assert {:error, :receipt_required} = tell(actor, workspace, ids, other, held)

      # A live claim for other work: another athanor's delivery, another job.
      {:ok, theirs} = claim("ath_cards_other", @consumer)
      assert {:error, :not_owner} = tell(actor, workspace, ids, record, %{held | claim: theirs})
      {:ok, nudging} = claim(actor.athanor_id, "aqua_nudge")
      assert {:error, :not_owner} = tell(actor, workspace, ids, record, %{held | claim: nudging})

      assert length(rows(workspace.id)) == before
      assert Enum.map(ids, &Arca.Repo.get!(Message, &1).carried_by) == [nil, nil, nil]
      assert :none = outcome(actor, record)
      assert [^record] = records(actor, workspace)
    end

    test "a receipt whose outcome is not applied lands nothing",
         %{actor: actor, workspace: workspace, ids: ids, record: record, held: held} do
      quiet!(ids)
      before = length(rows(workspace.id))
      refused = %{receipt: receipt(record, "refused"), claim: held.claim, slot: held.slot}

      assert {:error, :receipt_required} =
               tell(actor, workspace, ids, record, held, %{receipt: refused})

      assert length(rows(workspace.id)) == before
      assert Enum.map(ids, &Arca.Repo.get!(Message, &1).carried_by) == [nil, nil, nil]
      assert :none = outcome(actor, record)
      assert [^record] = records(actor, workspace)
    end

    test "a receipt without the slot its writer verifies lands nothing",
         %{actor: actor, workspace: workspace, ids: ids, record: record, held: held} do
      quiet!(ids)
      before = length(rows(workspace.id))
      slotless = %{receipt: receipt(record, "applied"), claim: held.claim}

      assert {:error, :receipt_required} =
               tell(actor, workspace, ids, record, held, %{receipt: slotless})

      assert length(rows(workspace.id)) == before
      assert Enum.map(ids, &Arca.Repo.get!(Message, &1).carried_by) == [nil, nil, nil]
      assert :none = outcome(actor, record)
      assert [^record] = records(actor, workspace)
    end

    test "naming the oldest two of three lands with its receipt and records a second record for the third",
         %{actor: actor, workspace: workspace, ids: [one, two, three], record: record, held: held} do
      quiet!([one, two, three])
      assert {:ok, %{message: message}} = tell(actor, workspace, [one, two], record, held)

      assert Enum.map([one, two, three], &Arca.Repo.get!(Message, &1).carried_by) ==
               [message.id, message.id, nil]

      assert {:ok, "applied"} = outcome(actor, record)
      assert [%{source_id: source} = second] = records(actor, workspace)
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
      assert [^record] = records(actor, workspace)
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

      change = fn id ->
        [%{"card" => id, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}]
      end

      {:ok, %{rows: [r1]}} = canvas(actor, tuesday, change.(c1), "daily")
      {:ok, %{rows: [r2]}} = canvas(actor, tuesday, change.(c2), "daily")
      [record] = records(actor, tuesday)
      quiet!([r1.id, r2.id])

      {:ok, _} = Arca.Test.Deletion.delete(actor, monday.id, @grant)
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
          [%{"card" => c1, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}],
          "daily"
        )

      [record] = records(actor, tuesday)
      {:ok, _} = Arca.Test.Deletion.delete(actor, monday.id, @grant)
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

      change = fn id ->
        [%{"card" => id, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}]
      end

      {:ok, %{recorded: true}} = canvas(actor, tuesday, change.(c1), "daily")
      [record] = records(actor, tuesday)
      {:ok, _} = Arca.Test.Deletion.delete(actor, monday.id, @grant)
      {:ok, %{recorded: false}} = canvas(actor, tuesday, change.(c2), "daily")

      assert {:error, :batch_waiting} = Cards.close_record(actor, record, held.claim, held.slot)
      assert :none = outcome(actor, record)
      assert [^record] = records(actor, tuesday)
    end
  end

  describe "a thread that no longer takes one" do
    setup %{actor: actor} do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Note"}])

      {:ok, %{rows: [row]}} =
        canvas(actor, day, [
          %{"card" => id, "act" => "change", "set" => %{"text" => "x"}, "base" => 1}
        ])

      quiet!([row.id])
      [record] = records(actor, day)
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
      {:ok, _} = Arca.Test.Deletion.delete(actor, day.id, @grant)
      assert {:error, :thread_not_found} = tell(actor, day, [row.id], record, held)
      assert Arca.Repo.aggregate(from(m in Message, where: m.thread_id == ^day.id), :count) == 0
      assert {:ok, "refused"} = Cards.close_record(actor, record, held.claim, held.slot)
      assert {:ok, "refused"} = outcome(actor, record)
    end

    test "a close under a claim that lapsed, or a live claim for other work, writes nothing",
         %{actor: actor, day: day, record: record, held: held} do
      {:ok, _} = Arca.Test.Deletion.delete(actor, day.id, @grant)

      {:ok, theirs} = claim("ath_cards_other", @consumer)
      assert {:error, :not_owner} = Cards.close_record(actor, record, theirs, held.slot)
      {:ok, nudging} = claim(actor.athanor_id, "aqua_nudge")
      assert {:error, :not_owner} = Cards.close_record(actor, record, nudging, held.slot)

      from(c in Arca.Schemas.JobClaim, where: c.kind == @consumer and c.key == ^actor.athanor_id)
      |> Arca.Repo.update_all(set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)])

      assert {:error, :lapsed} = Cards.close_record(actor, record, held.claim, held.slot)
      assert :none = outcome(actor, record)
      assert [^record] = records(actor, day)
    end

    test "opened again since: nothing is written and the record stays pending",
         %{actor: actor, day: day, record: record, held: held} do
      {:ok, _} = Threads.archive(actor, day.id)
      cancel!(actor, turn!(actor, day))
      refute elem(Threads.get(actor, day.id), 1).archived_at

      assert {:error, :batch_waiting} = Cards.close_record(actor, record, held.claim, held.slot)
      assert :none = outcome(actor, record)
      assert [^record] = records(actor, day)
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

      # Newest by time across a month's end: the 1st of February is newer
      # than the 31st of January.
      for {name, at} <- [
            {"f1.txt", ~U[2026-01-15 12:00:00.000000Z]},
            {"f2.txt", ~U[2026-01-31 23:59:59.000000Z]},
            {"f3.txt", ~U[2026-02-01 00:00:01.000000Z]}
          ] do
        content = "file " <> String.at(name, 1)

        from(m in Message, where: m.card_id == ^id and m.content == ^content)
        |> Arca.Repo.update_all(set: [inserted_at: at])
      end

      assert {:ok, %{cards: [%{files: [%{name: "f3.txt"}], files_more: 2}]}} =
               Cards.read(actor, day.id, card: key, per_card: 1)
    end

    test "the jobs that name no card: the newest 50, newest first, with the count of the rest, " <>
           "each standing as a card's job does",
         %{actor: actor} do
      workspace = workspace!(actor)
      [%{id: card_id, key: key}] = aqua!(actor, workspace, [%{"title" => "Report"}])
      start = ~U[2026-03-01 09:00:00.000000Z]

      ids =
        for n <- 1..60 do
          {:ok, %{message: row}} = ask(actor, workspace, "task #{n}")

          from(m in Message, where: m.id == ^row.id)
          |> Arca.Repo.update_all(set: [inserted_at: DateTime.add(start, n, :second)])

          row.id
        end

      {:ok, %{message: on_card}} = ask(actor, workspace, "on the card", card_id: card_id)
      newest = ids |> Enum.reverse() |> Enum.take(50)

      assert {:ok, %{jobs: jobs, jobs_more: 10, cards: [%{jobs: [%{id: on_card_id}]}]}} =
               Cards.read(actor, workspace.id)

      assert Enum.map(jobs, & &1.id) == newest
      assert on_card_id == on_card.id
      assert Enum.all?(jobs, &(&1.state == "asked" and &1.thread_id == workspace.id))

      assert {:ok, %{jobs: [%{id: a}, %{id: b}], jobs_more: 58}} =
               Cards.read(actor, workspace.id, jobs: 2)

      assert [a, b] == Enum.take(newest, 2)
      assert {:ok, %{jobs: [], jobs_more: 0}} = Cards.read(actor, workspace.id, card: key)

      # How each stands, by the one rule a card's jobs are read by.
      [answered, stopped, at_work | _] = newest

      {:ok, _} =
        TurnStorage.accept_message(actor, workspace.id, %{
          message: %{
            author: "aqua",
            sent_by: "planner",
            addressee: "aqua",
            reply_to: answered,
            outcome: "done",
            content: "done"
          },
          answers: [answered]
        })

      from(m in Message, where: m.id == ^stopped)
      |> Arca.Repo.update_all(set: [status: "expired", resolved_at: DateTime.utc_now()])

      {:ok, child} = Threads.crew_thread(actor, workspace.id, "planner")

      {:ok, _} =
        TurnStorage.accept_message(actor, child.id, %{
          message: %{
            author: actor.user_id,
            sent_by: "aqua",
            addressee: "planner",
            content: "carried",
            payload: %{"request_id" => at_work}
          }
        })

      assert {:ok, %{jobs: [one, two, three | _]}} = Cards.read(actor, workspace.id)

      assert [
               %{id: ^answered, state: "done", ended_at: %DateTime{}},
               %{id: ^stopped, state: "stopped"},
               %{id: ^at_work, state: "at work", delivered_at: %DateTime{}}
             ] = [one, two, three]
    end

    test "a line the person sent Aqua is no job, whether it names a card or none", %{actor: actor} do
      workspace = workspace!(actor)
      [%{id: card_id}] = aqua!(actor, workspace, [%{"title" => "Report"}])

      for card <- [nil, card_id] do
        {:ok, _} =
          TurnStorage.accept_message(actor, workspace.id, %{
            message: %{
              author: actor.user_id,
              sent_by: "person",
              addressee: "aqua",
              content: "plan the offsite",
              card_id: card
            }
          })
      end

      {:ok, %{message: asked}} = ask(actor, workspace, "review the plan", card_id: card_id)

      assert {:ok, %{jobs: [], jobs_more: 0, cards: [%{jobs: [%{id: id}], jobs_more: 0}]}} =
               Cards.read(actor, workspace.id)

      assert id == asked.id
    end

    test "a daily thread's jobs that name no card are those of every day, its title each, " <>
           "and no workspace thread's",
         %{actor: actor} do
      monday = day!(actor)
      tuesday = day!(actor)
      workspace = workspace!(actor)
      {:ok, %{message: titled}} = ask(actor, monday, "plan it", payload: %{"title" => "Plan"})
      {:ok, %{message: untitled}} = ask(actor, tuesday, "check it")
      {:ok, _} = ask(actor, workspace, "elsewhere")

      assert {:ok, %{jobs: jobs, jobs_more: 0}} = Cards.read(actor, tuesday.id)

      assert jobs |> Enum.map(&{&1.id, &1.title, &1.member, &1.text}) |> Enum.sort() ==
               Enum.sort([
                 {titled.id, "Plan", "planner", "plan it"},
                 {untitled.id, nil, "planner", "check it"}
               ])

      assert {:ok, %{jobs: [%{id: id, title: nil}], jobs_more: 0}} =
               Cards.read(actor, workspace.id)

      refute id in [titled.id, untitled.id]
    end

    @tag :own_connections
    test "reads one snapshot: a day deleted between its reads is seen whole or not at all" do
      actor = unboxed_athanor!()

      {monday, tuesday, id} =
        unboxed(fn ->
          monday = day!(actor)
          tuesday = day!(actor)
          [%{id: id}] = aqua!(actor, monday, [%{"title" => "Monday's"}])
          {monday, tuesday, id}
        end)

      # Once the read has read its first rows, Monday's deletion commits on
      # a connection of its own before the read goes on.
      delete = fn ->
        {:ok, _} =
          Task.async(fn ->
            unboxed(fn -> Arca.Test.Deletion.delete(actor, monday.id, @grant) end)
          end)
          |> Task.await(15_000)
      end

      handler = "cards-snapshot-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.between/4, %{
          reader: self(),
          between: delete
        })

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, %{cards: [%{card: %{id: ^id}, key: key}]}} =
               unboxed(fn -> Cards.read(actor, tuesday.id) end)

      :telemetry.detach(handler)
      assert String.starts_with?(key, Date.to_iso8601(monday.day) <> "/")
      assert {:ok, %{cards: []}} = unboxed(fn -> Cards.read(actor, tuesday.id) end)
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

      assert {:error, :not_found} =
               act(other, theirs, %{"card" => id, "act" => "dismiss"})

      turn = turn!(other, theirs)

      assert {:error, {:entry, 0, :not_found}} =
               put(other, turn, [%{"card" => key, "text" => "x"}])

      assert {:error, {:entry, 0, :not_found}} =
               canvas(other, theirs, [%{"card" => id, "act" => "dismiss"}])

      # A post or a request of theirs names no card of this athanor.
      post = %{author: "aqua", sent_by: "aqua", content: "on yours", card_id: id}
      assert {:error, {:card, :not_found}} = Threads.append(other, theirs.id, post)

      assert {:error, {:card, :not_found}} =
               TurnStorage.accept_message(other, theirs.id, %{message: post})
    end

    test "a revision is never the caller's: a post on a card is written with none", %{
      actor: actor
    } do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Mine"}])
      post = %{author: "aqua", sent_by: "aqua", content: "on it", card_id: id, card_rev: 2}

      assert {:ok, appended} = Threads.append(actor, day.id, post)

      assert {:ok, %{message: accepted}} =
               TurnStorage.accept_message(actor, day.id, %{message: post})

      for row <- [appended, accepted] do
        assert %{card_id: ^id, card_rev: nil} = Arca.Repo.get!(Message, row.id)
      end

      assert %{revision: 1} = card(actor, day, id)
    end

    test "a card row has one writer: no other entry writes one, and a link names a card's first row alone",
         %{actor: actor} do
      day = day!(actor)
      [%{id: id, key: key}] = aqua!(actor, day, [%{"title" => "Mine"}])
      [_] = aqua!(actor, day, [%{"card" => key, "text" => "changed"}])

      {:ok, plain} =
        Threads.append(actor, day.id, %{author: "aqua", sent_by: "aqua", content: "p"})

      turn = turn!(actor, day)
      before = length(rows(day.id))
      forged = %{author: "aqua", sent_by: "aqua", kind: "card", content: "forged"}

      assert {:error, {:invalid, %{card_rev: [_]}}} = Threads.append(actor, day.id, forged)

      assert {:error, {:invalid, %{card_rev: [_]}}} =
               TurnStorage.accept_message(actor, day.id, %{message: forged})

      assert {:error, {:invalid, %{card_rev: [_]}}} =
               TurnStorage.append_turn_row(actor, turn.id, Map.put(forged, :fence, turn.fence))

      # A change of the card, and a row of another kind, are no first rows.
      %{id: change} = Enum.find(rows(day.id), &(&1.card_id == id and &1.kind == "card"))

      for target <- [change, plain.id] do
        post = %{author: "aqua", sent_by: "aqua", content: "on it", card_id: target}
        assert {:error, {:card, :not_found}} = Threads.append(actor, day.id, post)

        assert {:error, {:card, :not_found}} =
                 TurnStorage.accept_message(actor, day.id, %{message: post})
      end

      assert length(rows(day.id)) == before
    end
  end

  # ---- a shared thread ------------------------------------------------------

  describe "a shared thread's cards" do
    setup %{actor: actor} do
      if :ets.whereis(Prima.RateLimiter.table_name()) == :undefined,
        do: start_supervised!(Prima.RateLimiter)

      # The frame's invocation rate is the host's setting; Arca's own
      # suite runs with none installed, so this case installs the two
      # keys an act reads, and restores the empty installation after.
      if is_nil(Arca.PlatformSettings.installed()) do
        on_exit(&Arca.PlatformSettings.uninstall/0)

        Arca.PlatformSettings.install_defaults!(%{
          "frame_invocation_max" => %{default: 120, stale: :serve},
          "frame_invocation_window_ms" => %{default: 60_000, stale: :serve}
        })
      end

      Arca.Test.Actor.athanor!("ath_a")
      mine = Arca.Test.Actor.owner_id()
      actor = %{actor | user_id: mine}
      theirs = owner_of("ath_a")
      other = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: theirs)

      {:ok, thread} =
        Arca.SharedThreads.create(Arca.Test.Actor.platform(), %{title: "Plans", created_by: mine})

      {:ok, _} =
        Arca.SharedThreadMembers.seat(
          Arca.Test.Actor.platform(),
          thread.id,
          Arca.Test.People.admit!(theirs),
          mine
        )

      {:ok, actor: actor, other: other, thread: thread, mine: mine, theirs: theirs}
    end

    # The standing a page's placement holds Aqua's turn to
    # (`Arca.SharedThreads.set_page/5`), checked at the put's commit.
    test "Aqua's put there needs its turn started and standing at commit: a turn only " <>
           "accepted, and a started one whose athanor's standing moved under the same fence, " <>
           "write nothing",
         %{actor: actor, thread: thread} do
      accepted = turn!(actor, day!(actor))

      assert {:error, :missing_grant} =
               shared_put(actor, accepted, thread, [%{"title" => "Trip"}])

      cancel!(actor, accepted)

      started = started!(actor, day!(actor))
      assert {:ok, [_]} = shared_put(actor, started, thread, [%{"title" => "Trip"}])
      moved!(actor.athanor_id)

      assert {:error, :not_standing} =
               shared_put(actor, started, thread, [%{"title" => "Boat"}])

      assert Arca.Repo.aggregate(
               from(m in Message, where: m.thread_id == ^thread.id and m.kind == "card"),
               :count
             ) == 1
    end

    test "a member's act lands for every member, its row of no athanor naming that member",
         %{actor: actor, other: other, thread: thread, mine: mine} do
      [%{id: id}] = shared_aqua!(other, thread, [%{"title" => "Trip"}])

      assert {:ok, %{rows: [row], recorded: false}} =
               shared_act(actor, thread, [change(id, %{"text" => "Saturday"}, 1)])

      assert %{athanor_id: nil, kind: "card", author: "system", card_rev: 2, turn_id: nil} =
               first(row.id)

      assert %{"card" => %{"act" => "change", "canvas" => @canvas, "by" => ^mine}} =
               Threads.payload(first(row.id))

      for reader <- [actor, other] do
        assert %{revision: 2, fields: %{"text" => "Saturday"}} = shared_card(reader, thread, id)
      end
    end

    test "Aqua's and an act's rows land through the thread's one insert, each naming its member; an own thread is refused",
         %{actor: actor, other: other, thread: thread, theirs: theirs} do
      turn = started!(other, day!(other))

      assert {:ok, [%{id: id, key: "C1", revision: 1}]} =
               shared_put(other, turn, thread, [%{"title" => "Trip"}])

      assert %{athanor_id: nil, thread_id: thread_id, turn_id: nil} = first(id)
      assert thread_id == thread.id
      assert %{"by" => ^theirs, "set" => %{"title" => "Trip"}} = Threads.payload(first(id))

      # An own thread is no shared thread: its one insert refuses it, and
      # a put naming it lands nowhere.
      day = day!(actor)
      own_turn = started!(actor, day)
      before = length(rows(day.id))

      assert {:ok, {:error, :not_found}} =
               Arca.Repo.locking_transaction(fn ->
                 Arca.SharedMessages.insert!(
                   day.id,
                   %{kind: "card", author: "aqua", sent_by: "aqua", card_rev: 1, content: "x"},
                   DateTime.utc_now()
                 )
               end)

      assert {:error, :thread_not_found} =
               shared_put(actor, own_turn, day, [%{"title" => "Mine"}])

      assert length(rows(day.id)) == before
    end

    test "each field names who set it, by an act or by an Aqua, and no turn or execution id",
         %{actor: actor, other: other, thread: thread, mine: mine, theirs: theirs} do
      [%{id: id, key: key}] = shared_aqua!(actor, thread, [%{"title" => "Trip"}])
      [_] = shared_aqua!(other, thread, [%{"card" => key, "text" => "By train", "base" => 1}])

      {:ok, _} =
        shared_act(actor, thread, [change(id, %{"params" => %{"column" => "next"}}, 2)])

      card = shared_card(other, thread, id)

      assert %{
               "title" => %{by: ^mine, kind: :aqua},
               "text" => %{by: ^theirs, kind: :aqua},
               "params" => %{by: ^mine, kind: :person}
             } = card.field_by

      for row <- rows(thread.id), do: assert(%{turn_id: nil, execution_id: nil} = row)
    end

    test "a change names its base: none is refused, an old one stale with the current revision",
         %{actor: actor, other: other, thread: thread} do
      [%{id: id, key: key}] = shared_aqua!(actor, thread, [%{"title" => "Trip"}])
      before = length(rows(thread.id))

      assert {:error, {:entry, 0, :invalid_act}} =
               shared_act(actor, thread, [
                 %{"card" => id, "act" => "change", "set" => %{"text" => "x"}}
               ])

      # Two screens opened the card at revision 1; the first saves, and
      # the second, its picture at revision 2 by then, saves on 1.
      {:ok, _} = shared_act(actor, thread, [change(id, %{"text" => "first"}, 1)])

      assert {:error, {:entry, 0, {:stale, 2}}} =
               shared_act(other, thread, [change(id, %{"text" => "second"}, 1)])

      # Aqua's edit names its base too.
      assert {:error, {:entry, 0, {:stale, 2}}} =
               shared_aqua(other, thread, [%{"card" => key, "text" => "third", "base" => 1}])

      assert {:error, {:entry, 0, {"base", :invalid}}} =
               shared_aqua(other, thread, [%{"card" => key, "text" => "third"}])

      assert length(rows(thread.id)) == before + 1
      assert %{revision: 2, fields: %{"text" => "first"}} = shared_card(other, thread, id)
    end

    test "in an own thread a change on an old base is stale too", %{actor: actor} do
      day = day!(actor)
      [%{id: id}] = aqua!(actor, day, [%{"title" => "Note"}])

      {:ok, _} = act(actor, day, change(id, %{"text" => "first"}, 1))
      assert {:error, {:stale, 2}} = act(actor, day, change(id, %{"text" => "second"}, 1))
      assert {:error, :invalid_act} = act(actor, day, Map.delete(change(id, %{}, 2), "base"))
      assert %{revision: 2, fields: %{"text" => "first"}} = card(actor, day, id)
    end

    test "every end of the frame's right refuses its act by the revoked credential, writing nothing",
         %{actor: actor, other: other, thread: thread, mine: mine, theirs: theirs} do
      [%{id: id}] = shared_aqua!(actor, thread, [%{"title" => "Trip"}])
      platform = Arca.Test.Actor.platform()

      # A page replaced and a denial each revoke the frame's credential
      # and leave the seat standing.
      for _end <- [:page_replaced, :denied] do
        credential = credential!(actor, thread)
        {:ok, _} = Arca.FrameCredentials.revoke(actor, credential.id)

        assert {:error, :revoked} =
                 shared_act(actor, thread, [change(id, %{"text" => "x"}, 1)], credential)
      end

      # A person who left and sat again with the same page still holds a
      # credential that left's end revoked.
      credential = credential!(other, thread)
      {:ok, _} = Arca.Test.SharedThreads.leave(platform, thread.id, theirs)
      {:ok, _} = Arca.FrameCredentials.revoke(other, credential.id)

      {:ok, _} =
        Arca.SharedThreadMembers.seat(platform, thread.id, Arca.Test.People.admit!(theirs), mine)

      assert {:error, :revoked} =
               shared_act(other, thread, [change(id, %{"text" => "x"}, 1)], credential)

      # Another thread's, another person's and an unknown credential are
      # no credential of this act.
      {:ok, elsewhere} =
        Arca.SharedThreads.create(platform, %{title: "Elsewhere", created_by: mine})

      for credential <- [credential!(actor, elsewhere), %{id: "frc_none"}] do
        assert {:error, :revoked} =
                 shared_act(actor, thread, [change(id, %{"text" => "x"}, 1)], credential)
      end

      assert {:error, :revoked} =
               shared_act(
                 other,
                 thread,
                 [change(id, %{"text" => "x"}, 1)],
                 credential!(actor, thread)
               )

      # A removal and a close refuse it.
      credential = credential!(other, thread)
      {:ok, _} = Arca.SharedThreadMembers.remove(platform, thread.id, theirs, mine)

      assert {:error, :thread_not_found} =
               shared_act(other, thread, [change(id, %{"text" => "x"}, 1)], credential)

      credential = credential!(actor, thread)
      Arca.Test.SharedThreads.close!(thread.id)

      assert {:error, :archived} =
               shared_act(actor, thread, [change(id, %{"text" => "x"}, 1)], credential)

      assert [_] = rows(thread.id)
      assert {:error, :not_found} = shared_read(actor, thread)
    end

    test "a batch takes one request of the seat's allowance an act: one past what is left is " <>
           "refused whole, writing nothing, and one at it lands and spends it",
         %{actor: actor, thread: thread, mine: mine} do
      ids = for title <- ~w(A B C), do: hd(shared_aqua!(actor, thread, [%{"title" => title}])).id
      instance = actor.instance
      {:ok, max} = Arca.PlatformSettings.effective(instance, "frame_invocation_max")
      {:ok, window} = Arca.PlatformSettings.effective(instance, "frame_invocation_window_ms")

      # Two requests left.
      for _ <- 1..(max - 2)//1,
          do: Prima.RateLimiter.check({:frame_seat, instance.id, thread.id, mine}, max, window)

      before = length(rows(thread.id))
      three = for id <- ids, do: change(id, %{"text" => "x"}, 1)
      assert {:error, {:rate_limited, _seconds}} = shared_act(actor, thread, three)
      assert length(rows(thread.id)) == before

      assert {:ok, %{rows: [_, _]}} = shared_act(actor, thread, Enum.take(three, 2))

      assert {:error, {:rate_limited, _seconds}} =
               shared_act(actor, thread, [List.last(three)])
    end

    test "two frames of one seat share one allowance there, and an own thread charges none",
         %{actor: actor, thread: thread, mine: mine} do
      [%{id: id}] = shared_aqua!(actor, thread, [%{"title" => "Trip"}])
      instance = actor.instance
      {:ok, max} = Arca.PlatformSettings.effective(instance, "frame_invocation_max")
      {:ok, window} = Arca.PlatformSettings.effective(instance, "frame_invocation_window_ms")

      for _ <- 2..max//1,
          do: Prima.RateLimiter.check({:frame_seat, instance.id, thread.id, mine}, max, window)

      one = credential!(actor, thread)
      two = credential!(actor, thread)
      assert {:ok, _} = shared_act(actor, thread, [change(id, %{"text" => "x"}, 1)], one)

      assert {:error, {:rate_limited, _seconds}} =
               shared_act(actor, thread, [change(id, %{"text" => "y"}, 2)], two)

      day = day!(actor)
      [%{id: own}] = aqua!(actor, day, [%{"title" => "Mine"}])

      for _ <- 1..max,
          do: Prima.RateLimiter.check({:frame_seat, instance.id, day.id, mine}, max, window)

      assert {:ok, _} = act(actor, day, change(own, %{"text" => "x"}, 1))
    end

    test "a told act marks every seat whose switch is on, whoever acted, and stamps the state's send, recording nothing; params alone mark nothing",
         %{actor: actor, other: other, thread: thread, mine: mine, theirs: theirs} do
      [%{id: id}] = shared_aqua!(actor, thread, [%{"title" => "Trip"}])
      switch!(thread, mine, true)

      {:ok, _} = shared_act(actor, thread, [change(id, %{"params" => %{"column" => "next"}}, 1)])
      assert marks(thread) == %{mine => {nil, nil}, theirs => {nil, nil}}
      assert is_nil(sent_at(thread))

      # The sender's own act, their switch on and the other's off, marks
      # the sender's seat alone.
      newest = Enum.max(Enum.map(rows(thread.id), & &1.seq))
      {:ok, _} = shared_act(actor, thread, [change(id, %{"title" => "Trip!"}, 2)])
      assert marks(thread) == %{mine => {newest, 0}, theirs => {nil, nil}}
      assert %DateTime{} = sent_at(thread)

      # Another member's act marks every seat whose switch is on: the
      # first sender's, and not the actor's own, whose switch is off.
      unmark!(thread)
      newest = Enum.max(Enum.map(rows(thread.id), & &1.seq))
      {:ok, _} = shared_act(other, thread, [change(id, %{"title" => "Trip!!"}, 3)])
      assert marks(thread) == %{mine => {newest, 0}, theirs => {nil, nil}}
      assert records(actor, %{id: thread.id}) == []
      assert records(other, %{id: thread.id}) == []
    end

    test "an Aqua's card put marks no seat and stamps no send, every switch on",
         %{actor: actor, other: other, thread: thread, mine: mine, theirs: theirs} do
      switch!(thread, mine, true)
      switch!(thread, theirs, true)

      # One member's Aqua makes a card and the other's edits it: an Aqua's
      # own write tells nobody's Aqua.
      [%{key: key}] = shared_aqua!(other, thread, [%{"title" => "Trip"}])
      [_] = shared_aqua!(actor, thread, [%{"card" => key, "text" => "By train", "base" => 1}])

      assert marks(thread) == %{mine => {nil, nil}, theirs => {nil, nil}}
      assert is_nil(sent_at(thread))
    end

    test "Aqua's put with its turn ended between admission and commit changes nothing",
         %{actor: actor, thread: thread} do
      turn = turn!(actor, day!(actor))
      cancel!(actor, turn)
      assert {:error, _ended} = shared_put(actor, turn, thread, [%{"title" => "Late"}])
      assert rows(thread.id) == []
    end

    test "a read is through the seat and the thread open: no jobs, no files, its own thread alone",
         %{actor: actor, thread: thread} do
      [%{id: id}] = shared_aqua!(actor, thread, [%{"title" => "Trip"}])

      assert {:ok, %{cards: [entry], jobs: [], jobs_more: 0, thread: %{id: thread_id}}} =
               shared_read(actor, thread)

      assert thread_id == thread.id
      assert %{key: "C1", jobs: [], files: [], threads: [^thread_id], card: %{id: ^id}} = entry

      stranger = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: owner_of("ath_b"))
      Arca.Test.Actor.athanor!("ath_b")
      assert {:error, :not_found} = shared_read(stranger, thread)

      # An athanor's own side answers the thread as one it may not see.
      assert {:error, :not_found} = Cards.read(actor, thread.id)

      Arca.Test.SharedThreads.close!(thread.id)
      assert {:error, :not_found} = shared_read(actor, thread)
    end

    test "the daily binding reads none of a shared thread's cards", %{
      actor: actor,
      thread: thread
    } do
      day = day!(actor)
      [_] = shared_aqua!(actor, thread, [%{"title" => "Shared"}])
      [%{id: own}] = aqua!(actor, day, [%{"title" => "Own"}])
      assert {:ok, %{cards: [%{card: %{id: ^own}}]}} = Cards.read(actor, day.id)
    end

    test "a write there is announced with its thread and no athanor", %{
      actor: actor,
      thread: thread
    } do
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
      [%{id: id}] = shared_aqua!(actor, thread, [%{"title" => "Told"}])
      told = %{instance: actor.instance, athanor_id: nil, thread_id: thread.id}
      assert_received {^ref, %{count: 1}, ^told}

      {:ok, _} = shared_act(actor, thread, [change(id, %{"text" => "x"}, 1)])
      assert_received {^ref, %{count: 1}, ^told}
    end
  end

  defp owner_of(athanor_id) do
    {:ok, row} = Arca.Athanors.get(Arca.Test.Actor.platform(), athanor_id)
    row.owner_user_id
  end

  defp change(id, set, base), do: %{"card" => id, "act" => "change", "set" => set, "base" => base}

  # A shared thread's side is the platform's, naming the person or the
  # athanor whose turn writes.
  defp platform, do: Arca.Test.Actor.platform()

  # Under the turn's standing: its fence and its stamp's check (the
  # identity domain's rule, as the gate's check spells it).
  defp shared_put(actor, turn, thread, entries) do
    Cards.put(platform(), turn.id, %{
      fence: turn.fence,
      grant: :stored,
      verify: &Arca.Test.Actor.verify/1,
      cards: entries,
      thread: thread.id,
      athanor_id: actor.athanor_id
    })
  end

  defp shared_aqua(actor, thread, entries) do
    turn = started!(actor, day!(actor))
    answer = shared_put(actor, turn, thread, entries)
    cancel!(actor, turn)
    answer
  end

  defp shared_aqua!(actor, thread, entries) do
    {:ok, results} = shared_aqua(actor, thread, entries)
    results
  end

  # A frame credential of the actor's person, bound to `thread`, of the
  # page the thread names: one is named first where it names none, since
  # a shared thread's frame is minted only for its page.
  defp credential!(actor, thread) do
    digest = paged!(thread.id)

    {:ok, row} =
      Arca.FrameCredentials.mint(actor, %{
        user_id: actor.user_id,
        publisher: "alice",
        name: "board",
        version: "1.2.0",
        version_digest: digest,
        frame_id: "frm_#{System.unique_integer([:positive])}",
        source_kind: "session",
        source_id: "c2Vzc2lvbi1oYXNo",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second),
        thread: thread.id
      })

    row
  end

  defp paged!(thread_id) do
    case Arca.Repo.one!(
           from(t in Arca.Schemas.Thread, where: t.id == ^thread_id, select: t.page_digest)
         ) do
      nil ->
        digest = "sha256:" <> String.duplicate("a", 64)

        {1, _} =
          Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread_id),
            set: [page_ref: "t:alice.board:1.2.0", page_digest: digest, page_by: "someone"]
          )

        digest

      digest ->
        digest
    end
  end

  defp shared_act(actor, thread, acts, credential \\ nil) do
    credential = credential || credential!(actor, thread)

    Cards.send(platform(), thread.id, %{
      frame: thread.id,
      canvas: @canvas,
      acts: acts,
      person_id: actor.user_id,
      origin: :interactive,
      frame_credential: credential.id
    })
  end

  defp shared_read(actor, thread), do: Cards.read(platform(), thread.id, user: actor.user_id)

  defp shared_card(actor, thread, id) do
    {:ok, %{cards: cards}} = shared_read(actor, thread)
    Enum.find_value(cards, fn %{card: card} -> card.id == id && card end)
  end

  defp switch!(thread, user_id, on) do
    {1, _} =
      from(m in Arca.Schemas.SharedThreadMember,
        where: m.thread_id == ^thread.id and m.user_id == ^user_id
      )
      |> Arca.Repo.update_all(set: [tell_aqua: on])
  end

  # Every seat's marks cleared, as the crew's nudge takes them.
  defp unmark!(thread) do
    from(m in Arca.Schemas.SharedThreadMember, where: m.thread_id == ^thread.id)
    |> Arca.Repo.update_all(set: [told_seq: nil, told_revision: nil])
  end

  defp marks(thread) do
    from(m in Arca.Schemas.SharedThreadMember,
      where: m.thread_id == ^thread.id and m.status == "active",
      select: {m.user_id, {m.told_seq, m.told_revision}}
    )
    |> Arca.Repo.all()
    |> Map.new()
  end

  defp sent_at(thread) do
    Arca.Repo.one(
      from(f in Arca.Schemas.FrameState,
        where: f.scope == ^thread.id and f.key == "",
        select: f.sent_at
      )
    )
  end

  # What the thread's writes announced so far, dropped.
  defp drained(ref, thread_id) do
    receive do
      {^ref, _measurements, %{thread_id: ^thread_id}} -> drained(ref, thread_id)
    after
      0 -> :ok
    end
  end

  describe "the announcement" do
    test "each committed change is told once, with its CYFR, athanor and thread; a refusal tells nothing",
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

      told = %{instance: actor.instance, athanor_id: actor.athanor_id, thread_id: day.id}

      assert_received {^ref, %{count: 1}, ^told}
      thread_id = day.id
      drained(ref, thread_id)

      {:ok, _} = act(actor, day, %{"card" => id, "act" => "dismiss"})
      assert_received {^ref, %{count: 1}, ^told}
      refute_received {^ref, _, %{thread_id: ^thread_id}}

      {:error, _} = act(actor, day, %{"card" => id, "act" => "dismiss"})
      {:error, :no_acts} = canvas(actor, day, [])
      refute_received {^ref, _, %{thread_id: ^thread_id}}
    end
  end
end
