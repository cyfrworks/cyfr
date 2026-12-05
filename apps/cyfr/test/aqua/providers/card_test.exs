# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.CardTest do
  @moduledoc """
  A thread's cards on the wire (`Aqua.Providers.Card`): Aqua writes and
  reads them from its own turn, a job and a post stand on a card, the
  person's act reaches Aqua as their post at once, and a canvas's send
  is written together as rows that name it, told apart from the person's
  by the call's context. The crew's delivery consumer is off in the
  suite (`:crew_delivery_enabled`), so a case drains by hand.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Aqua.{Crew, Runner, Tape}
  alias Aqua.Providers.Card
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Test.{AthanorFixture, Instances, ScriptedWorker}

  @model "r:local.openai"
  @chat Aqua.ModelChat.functions().chat
  @canvas %{publisher: "alice", name: "board", version: "1.2.0"}

  setup_all do
    fixture =
      AthanorFixture.prepare!(
        reagents: ~w(openai files http),
        mode: :provision,
        person: :local,
        after_build: fn ctx ->
          member!(ctx, "planner")
          writes_cards!(ctx)
        end
      )

    {:ok, athanor_fixture: fixture}
  end

  setup %{athanor_fixture: fixture} do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()
    ctx = AthanorFixture.checkout!(fixture)
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, room} = Arca.Test.Days.thread(actor(ctx))
    {:ok, ctx: ctx, room: room}
  end

  # Aqua given its two tools of cards, as its page adds a tool, and its
  # consent given again for the shape that moved, as the person gives it.
  defp writes_cards!(ctx) do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "update",
        "name" => "aqua",
        "tools_add" => ["card.put", "card.read"]
      })

    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    ref = Prima.AgentRef.soul_ref()
    decisions = %{ref: ref, selections: []}
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  # A crew member on the scripted model, as the crew's own test makes one.
  defp member!(ctx, name) do
    :ok =
      Arca.put(
        actor(ctx),
        Compendium.AquaPath.crew_file(name),
        "---\ntitle: #{name}\ndescription: Plans.\navoid: Building.\n" <>
          "brain_ref: #{@model}\nmodel: claude-sonnet-5-5\n---\n"
      )

    {:ok, _} = Compendium.AgentIndex.sync(ctx)
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp rows(ctx, thread_id), do: Threads.messages(actor(ctx), thread_id)
  defp drain(ctx), do: Crew.drain(Instances.a(), ctx.athanor_id)

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp call(id, name, args),
    do: %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp await_status(ctx, turn_id, status) do
    wait_until(
      fn -> match?({:ok, %{status: ^status}}, Tape.turn(ctx, turn_id)) end,
      45_000,
      "turn #{turn_id} to be #{status}"
    )
  rescue
    error in ExUnit.AssertionError ->
      {:ok, turn} = Tape.turn(ctx, turn_id)
      flunk("#{error.message}; it is #{turn.status} (#{inspect(turn.error)})")
  end

  # The chat requests a turn's brain was sent, by the turn's agent.
  defp chats(ctx, agent) do
    Enum.filter(
      ScriptedWorker.calls(),
      &(&1.input["function"] == @chat and agent_of(ctx, &1) == agent)
    )
  end

  defp agent_of(ctx, %{execution_id: id}) do
    case Arca.Execution.get_tenant(actor(ctx), id) do
      %{root_execution_id: root} ->
        Arca.Repo.one(
          from(t in Arca.Schemas.Turn,
            where: t.athanor_id == ^ctx.athanor_id and t.root_execution_id == ^(root || id),
            select: t.agent
          )
        )

      _another_athanors ->
        nil
    end
  end

  defp request_of(%{input: %{"function" => @chat, "args" => %{"request" => request}}}),
    do: request

  # The words of every user message of a chat request, in order.
  defp said(chat) do
    for %{"role" => "user", "content" => blocks} <- request_of(chat)["messages"],
        %{"text" => text} <- blocks,
        do: text
  end

  # What each call of `turn_id` answered, decoded, in order.
  defp answers(ctx, thread_id, turn_id) do
    for %{kind: "tool_result", turn_id: ^turn_id, content: content} <- rows(ctx, thread_id),
        do: Jason.decode!(content)
  end

  # A turn of Aqua's on a person's post in `thread_id`, accepted and never
  # run.
  defp turn!(ctx, thread_id) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), thread_id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "go on"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    turn
  end

  defp stop!(ctx, turn) do
    {:ok, current} = Tape.turn(ctx, turn.id)
    {:ok, _} = Tape.finish(ctx, current, "cancelled", %{error: "stopped"})
  end

  # Aqua's cards in `thread`, put under a turn of its own that then ends.
  defp cards!(ctx, thread, entries) do
    turn = turn!(ctx, thread.id)
    {:ok, results} = Arca.Cards.put(actor(ctx), turn.id, %{fence: turn.fence, cards: entries})
    stop!(ctx, turn)
    results
  end

  # A running turn of `agent` in `thread` with its root, as the loop
  # starts one: Aqua's on the person's line, or a crew member's.
  defp running!(ctx, thread, agent \\ "aqua") do
    sent_by = if agent == "aqua", do: "person", else: "aqua"
    author = if agent == "aqua", do: ctx.user_id, else: "aqua"

    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: author, sent_by: sent_by, content: "plan the party"},
        turn: %{agent: agent, requested_by: ctx.user_id}
      })

    {:ok, %{execution: execution, attempt: attempt}} =
      Arca.Execution.admit(
        Instances.a(),
        %{
          id: "exec_card_#{System.unique_integer([:positive])}",
          reference: "agent:local.aqua",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          kind: "turn",
          turn_id: turn.id,
          origin: :interactive
        },
        reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(Instances.a(), &1)
      )

    {:ok, turn} =
      Tape.start_turn(ctx, turn, %{
        root_execution_id: execution.id,
        attempt: attempt.attempt,
        profile_id: "prof_x",
        consent_id: "consent_x",
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    turn
  end

  # A call of the turn's own root, with the lineage the gate stamps.
  defp in_turn(ctx, turn, args) do
    Card.handle(
      "card",
      Sanctum.Context.enter_guest(ctx),
      Map.merge(
        %{
          "thread_id" => turn.thread_id,
          "root_execution_id" => turn.root_execution_id,
          "parent_execution_id" => turn.root_execution_id
        },
        args
      )
    )
  end

  defp put(ctx, turn, entries), do: in_turn(ctx, turn, %{"action" => "put", "cards" => entries})
  defp read(ctx, turn, args \\ %{}), do: in_turn(ctx, turn, Map.put(args, "action", "read"))

  # The person's acts, or a canvas's under a frame's context, through the
  # gate, which casts them against the declaration first.
  defp act(ctx, acts),
    do: Sanctum.Gate.call_external("card", ctx, %{"action" => "act", "acts" => acts})

  defp framed(ctx, frame), do: %{ctx | frame_thread: frame, frame_ref: @canvas}

  # The person's dismissal of a card, their post in `thread`.
  defp dismiss!(ctx, thread, card_id) do
    {:ok, _} =
      TurnStorage.accept_message(actor(ctx), thread.id, %{
        message: %{
          author: ctx.user_id,
          sent_by: "person",
          content: "dismissed",
          client_id: "c-#{System.unique_integer([:positive])}"
        },
        card: %{"card" => card_id, "act" => "dismiss"}
      })
  end

  # The person's request to the planner in `room`, on the card `card_id`
  # when one is named.
  defp person_request!(ctx, room, task, card_id) do
    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor(ctx), room.id, %{
        message: %{
          author: ctx.user_id,
          sent_by: "person",
          addressee: "planner",
          status: "pending",
          content: task,
          card_id: card_id
        },
        request: %{
          member: "planner",
          task: task,
          options: %{},
          person_id: ctx.user_id,
          origin: :interactive
        }
      })

    row
  end

  # A card as the thread `thread_id` reads it by its key.
  defp card!(ctx, thread_id, key) do
    {:ok, %{cards: [entry]}} = Arca.Cards.read(actor(ctx), thread_id, card: key)
    entry
  end

  defp keys(ctx, thread_id) do
    {:ok, %{cards: entries}} = Arca.Cards.read(actor(ctx), thread_id)
    Enum.map(entries, & &1.key)
  end

  defp today!(ctx) do
    {:ok, today} = Aqua.Day.current(ctx)
    today
  end

  # The ids of the athanor's rows of `schema`, or of its messages that
  # hold `client_id`.
  defp ids_of(ctx, schema) do
    Arca.Repo.all(from(r in schema, where: r.athanor_id == ^ctx.athanor_id, select: r.id))
    |> Enum.sort()
  end

  defp ids_of(ctx, Arca.Schemas.Message, client_id) do
    Arca.Repo.all(
      from(m in Arca.Schemas.Message,
        where: m.athanor_id == ^ctx.athanor_id and m.client_id == ^client_id,
        select: m.id
      )
    )
  end

  # The person's answer to a question of `day`'s, accepted in that day's
  # thread under the client_id "c-yesterday", its turn ended: the entry
  # that sends it again and the receipt it answers.
  defp answered_on!(ctx, day) do
    [%{key: key, id: card_id}] =
      cards!(ctx, day, [%{"title" => "Which?", "asks" => "one", "choices" => ["A", "B"]}])

    %{card: %{question: question}} = card!(ctx, day.id, key)

    entry = %{
      "card" => card_id,
      "act" => "answer",
      "question" => question,
      "picked" => [1],
      "client_id" => "c-yesterday"
    }

    {:ok, %{message: first, turn: turn}} =
      TurnStorage.accept_message(actor(ctx), day.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "B", client_id: "c-yesterday"},
        card: entry,
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    stop!(ctx, turn)

    %{
      entry: entry,
      receipt: %{card: card_id, message: first.id, turn: turn.id, replayed: true}
    }
  end

  defp seq(key) do
    {:ok, {_day, seq}} = Prima.Card.parse_key(key)
    seq
  end

  # A workspace thread opened from `daily`, its opening's turn ended.
  defp workspace!(ctx, daily) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor(ctx), %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Party",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: ctx.user_id,
          content: "plan the party",
          payload: %{"ask" => "plan the party"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Party", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: ctx.user_id,
        origin: :interactive
      })

    [opening] = rows(ctx, workspace.id)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), workspace.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    stop!(ctx, turn)
    workspace
  end

  describe "Aqua's own" do
    test "a scripted turn of Aqua's puts a card and reads it back with its key",
         %{ctx: ctx, room: room} do
      script!([
        call("c1", "card", %{
          "action" => "put",
          "cards" => [%{"title" => "Book the hall", "text" => "Call by Friday", "kind" => "task"}]
        }),
        reply("Put it."),
        reply("Reading it.")
      ])

      {:ok, %{turn_id: first}} = Runner.send_message(ctx, room.id, "plan the party")
      await_status(ctx, first, "completed")

      assert [key] = keys(ctx, room.id)

      assert [%{"cards" => [%{"key" => ^key, "stands" => "open", "revision" => 1}]}] =
               answers(ctx, room.id, first)

      ScriptedWorker.script([
        call("c2", "card", %{"action" => "read", "card" => key}),
        reply("It is open.")
      ])

      {:ok, %{turn_id: second}} = Runner.send_message(ctx, room.id, "what is on it?")
      await_status(ctx, second, "completed")

      room_id = room.id

      assert [
               %{
                 "card" => %{
                   "key" => ^key,
                   "title" => "Book the hall",
                   "text" => "Call by Friday",
                   "kind" => "task",
                   "stands" => "open",
                   "revision" => 1,
                   "jobs" => [],
                   "files" => []
                 },
                 "read_threads" => [^room_id]
               }
             ] = answers(ctx, room.id, second)
    end

    test "one call makes a group of five by as names and changes another; a bad entry or a twice-used as writes nothing",
         %{ctx: ctx, room: room} do
      [%{key: old}] = cards!(ctx, room, [%{"title" => "Old one"}])
      turn = running!(ctx, room)

      inside =
        for n <- 1..5,
            do: %{
              "as" => "step-#{n}",
              "title" => "Step #{n}",
              "kind" => "task",
              "inside" => "party"
            }

      entries =
        [%{"as" => "party", "title" => "The party", "kind" => "group"}] ++
          inside ++ [%{"card" => old, "title" => "Old one, renamed"}]

      too_long = List.replace_at(entries, 3, %{"title" => String.duplicate("t", 121)})
      assert {:error, {:entry, 3, {:invalid_argument, _}}} = put(ctx, turn, too_long)
      assert keys(ctx, room.id) == [old]

      twice = List.replace_at(entries, 2, %{"as" => "step-1", "title" => "Again"})
      assert {:error, {:entry, 2, {:invalid_argument, _}}} = put(ctx, turn, twice)
      assert keys(ctx, room.id) == [old]

      assert {:ok, %{cards: made}} = put(ctx, turn, entries)
      assert [_group, _one, _two, _three, _four, _five, %{key: ^old, revision: 2}] = made
      new = made |> Enum.take(6) |> Enum.map(&seq(&1.key))
      assert new == Enum.to_list(hd(new)..(hd(new) + 5))
      assert Enum.all?(made, &(&1.stands == "open"))

      group = hd(made).key

      {:ok, %{card: %{tasks: %{done: 0, of: 5}, key: ^group}}} =
        read(ctx, turn, %{"card" => group})

      {:ok, %{card: %{inside: ^group}}} =
        read(ctx, turn, %{"card" => Enum.at(made, 1).key})
    end

    test "the list puts waiting cards first, 50 a page, with a cursor; closed lists the closed and the hidden",
         %{ctx: ctx, room: room} do
      plain = for n <- 1..53, do: %{"title" => "Card #{n}"}

      for chunk <- Enum.chunk_every(plain, 20), do: cards!(ctx, room, chunk)

      [%{key: asks}] =
        cards!(ctx, room, [
          %{"title" => "Which day?", "asks" => "one", "choices" => ["Sat", "Sun"]}
        ])

      [%{key: done}, %{key: group}, %{key: hidden}] =
        cards!(ctx, room, [
          %{"title" => "Done one", "mark" => "done"},
          %{"as" => "g", "title" => "Gone group", "kind" => "group"},
          %{"title" => "In the gone group", "inside" => "g"}
        ])

      %{card: %{id: group_id}} = card!(ctx, room.id, group)
      dismiss!(ctx, room, group_id)

      turn = running!(ctx, room)

      assert {:ok, %{cards: first, next: next}} = read(ctx, turn)
      assert length(first) == 50
      assert [%{key: ^asks, waits: true} | rest] = first
      refute Enum.any?(rest, & &1.waits)
      assert is_binary(next)
      refute Map.has_key?(hd(first), :text)

      assert {:ok, %{cards: second, next: nil}} = read(ctx, turn, %{"cursor" => next})
      listed = Enum.map(first ++ second, & &1.key)
      assert length(listed) == 54 and length(Enum.uniq(listed)) == 54
      refute Enum.any?([done, group, hidden], &(&1 in listed))

      assert {:ok, %{cards: closed, next: nil}} = read(ctx, turn, %{"closed" => true})

      assert Enum.sort(Enum.map(closed, & &1.key)) == Enum.sort([done, group, hidden])
      assert %{stands: "done", hidden: false} = Enum.find(closed, &(&1.key == done))
      assert %{stands: "dismissed"} = Enum.find(closed, &(&1.key == group))
      assert %{stands: "open", hidden: true} = Enum.find(closed, &(&1.key == hidden))

      assert {:error, {:invalid_argument, _}} = read(ctx, turn, %{"cursor" => "not-a-cursor"})

      assert {:error, {:invalid_argument, _}} =
               read(ctx, turn, %{"cursor" => next, "closed" => true})
    end

    test "a list names the threads of the cards on its page alone",
         %{ctx: ctx, room: yesterday} do
      [%{key: done}] = cards!(ctx, yesterday, [%{"title" => "Done then", "mark" => "done"}])
      today = today!(ctx)
      [%{key: open}] = cards!(ctx, today, [%{"title" => "Open now"}])
      turn = running!(ctx, today)
      today_id = today.id
      yesterday_id = yesterday.id

      assert {:ok, %{cards: [%{key: ^open}], read_threads: [^today_id]}} = read(ctx, turn)

      assert {:ok, %{cards: [%{key: key}], read_threads: [^yesterday_id]}} =
               read(ctx, turn, %{"closed" => true})

      assert key == Prima.Card.key(seq(done), yesterday.day)
    end

    test "Aqua moves an open card out of a dismissed group, and it is listed again",
         %{ctx: ctx, room: room} do
      [%{key: group}, %{key: inner}] =
        cards!(ctx, room, [
          %{"as" => "g", "title" => "A group", "kind" => "group"},
          %{"title" => "Inside it", "inside" => "g"}
        ])

      %{card: %{id: group_id}} = card!(ctx, room.id, group)
      dismiss!(ctx, room, group_id)

      turn = running!(ctx, room)
      assert {:ok, %{cards: []}} = read(ctx, turn)

      assert {:ok, %{cards: [%{key: ^inner, stands: "open"}]}} =
               put(ctx, turn, [%{"card" => inner, "inside" => ""}])

      assert {:ok, %{cards: [%{key: ^inner, waits: false}]}} = read(ctx, turn)
    end

    test "a crew member's turn, a page's call and a reagent's call are refused and write nothing",
         %{ctx: ctx, room: room} do
      entry = [%{"title" => "Not theirs"}]
      {:ok, crew} = Threads.crew_thread(actor(ctx), room.id, "planner")
      member = running!(ctx, crew, "planner")

      assert {:error, :cards_not_a_turn} = put(ctx, member, entry)
      assert {:error, :cards_not_a_turn} = read(ctx, member)

      soul = running!(ctx, room)
      page = %{"called_by_page" => true}
      reagent = %{"parent_execution_id" => "exec_a_reagents_own"}

      for marks <- [page, reagent] do
        assert {:error, :cards_not_a_turn} =
                 in_turn(ctx, soul, Map.merge(%{"action" => "put", "cards" => entry}, marks))

        assert {:error, :cards_not_a_turn} =
                 in_turn(ctx, soul, Map.merge(%{"action" => "read"}, marks))
      end

      forged = %{soul | root_execution_id: "exec_forged"}
      assert {:error, :cards_not_a_turn} = put(ctx, forged, entry)

      assert keys(ctx, room.id) == []

      assert %Prima.Refusal{class: :forbidden} = Prima.Refusal.classify(:cards_not_a_turn)
    end

    test "params read back, are replaced whole, cleared by the empty object, take a list and a fraction, and are listed",
         %{ctx: ctx, room: room} do
      turn = running!(ctx, room)
      params = %{"column" => "doing", "at" => [1, 2.5], "tags" => ["a", "b"]}

      assert {:ok, %{cards: [%{key: key}]}} =
               put(ctx, turn, [%{"title" => "With params", "params" => params}])

      assert {:ok, %{card: %{params: ^params}}} = read(ctx, turn, %{"card" => key})
      assert {:ok, %{cards: [%{key: ^key, params: ^params}]}} = read(ctx, turn)

      assert {:ok, _} = put(ctx, turn, [%{"card" => key, "params" => [3, 0.25]}])
      assert {:ok, %{card: %{params: [3, 0.25]}}} = read(ctx, turn, %{"card" => key})

      assert {:ok, _} = put(ctx, turn, [%{"card" => key, "params" => %{}}])
      assert {:ok, %{card: %{params: nil}}} = read(ctx, turn, %{"card" => key})
    end

    # A model's call reaches the provider only through the loop's binding,
    # which refuses a null anywhere in it: each clear is a value.
    test "Aqua's call stops a card asking, takes it out of its group and clears its params",
         %{ctx: ctx, room: room} do
      turn = running!(ctx, room)

      assert {:ok, %{cards: [_group, %{key: key}]}} =
               put(ctx, turn, [
                 %{"as" => "g", "title" => "Decisions", "kind" => "group"},
                 %{
                   "title" => "Which day?",
                   "inside" => "g",
                   "asks" => "one",
                   "choices" => ["Monday", "Tuesday"],
                   "params" => %{"column" => "doing"}
                 }
               ])

      clears = %{"card" => key, "asks" => "none", "inside" => "", "params" => %{}}

      assert {:ok, %{kind: :catalog, tool: "card", action: "put", args: args}} =
               Aqua.Loop.Binding.resolve("card.put", %{"cards" => [clears]})

      assert {:ok, %{cards: [%{key: ^key, stands: "open"}]}} = put(ctx, turn, args["cards"])

      assert {:ok, %{card: %{asks: nil, choices: nil, inside: nil, params: nil, waits: false}}} =
               read(ctx, turn, %{"card" => key})
    end

    # Every program's model reads the bounds of a card's choices before it
    # writes, in the argument's description: some drop a schema's bounds.
    test "card.put's choices say the bounds a card holds them to" do
      choices =
        Card.definition().input_schema["properties"]["cards"]["items"]["properties"]["choices"]

      assert choices["description"] =~
               "at most #{Prima.Card.choices_max()}, each at most #{Prima.Card.label_max()} " <>
                 "characters"
    end

    test "a page stops short of 200,000 rendered bytes, its cursor goes on from there, and one big card is a page",
         %{ctx: ctx, room: room} do
      # A value nested deep: some 1,800 bytes written plain, over a million
      # rendered pretty, each level indented past the one it is in.
      deep = Enum.reduce(1..900, "x", fn _level, inner -> [inner] end)
      [%{key: alone}] = cards!(ctx, room, [%{"title" => "Deep", "params" => deep}])

      wide = %{"notes" => String.duplicate("n", 4_000)}

      for chunk <- Enum.chunk_every(1..60, 20),
          do: cards!(ctx, room, for(n <- chunk, do: %{"title" => "Wide #{n}", "params" => wide}))

      turn = running!(ctx, room)

      assert {:ok, %{cards: [%{key: ^alone, params: ^deep}], next: next} = page} = read(ctx, turn)
      assert byte_size(Jason.encode!(page, pretty: true)) > 200_000
      assert {:ok, %{card: %{key: ^alone, params: ^deep}}} = read(ctx, turn, %{"card" => alone})

      assert {:ok, %{cards: wide_page, next: rest} = answer} =
               read(ctx, turn, %{"cursor" => next})

      assert length(wide_page) < 50 and is_binary(rest)
      assert byte_size(Jason.encode!(answer, pretty: true)) <= 200_000

      [last | _] = Enum.reverse(wide_page)
      assert {:ok, %{cards: [%{key: after_last} | _]}} = read(ctx, turn, %{"cursor" => rest})
      assert seq(after_last) == seq(last.key) + 1

      bigger =
        answer
        |> Map.update!(:cards, &(&1 ++ [%{hd(&1) | key: after_last}]))
        |> Jason.encode!(pretty: true)

      assert byte_size(bigger) > 200_000
    end
  end

  describe "jobs and files on a card" do
    test "crew.ask with a card hands the card's words after the job's, and the card shows the job's times",
         %{ctx: ctx, room: room} do
      [%{key: key}] = cards!(ctx, room, [%{"title" => "Book the hall", "text" => "By Friday"}])

      script!([
        call("c1", "crew", %{
          "action" => "ask",
          "member" => "planner",
          "task" => "call the hall",
          "card" => key
        }),
        reply("Asked."),
        reply("Called.")
      ])

      {:ok, %{turn_id: soul}} = Runner.send_message(ctx, room.id, "get the hall booked")
      await_status(ctx, soul, "completed")

      request = Enum.find(rows(ctx, room.id), &(&1.addressee == "planner"))
      %{card: %{id: card_id}} = card!(ctx, room.id, key)
      assert request.card_id == card_id

      assert %{
               "card_as_read" => %{
                 "key" => ^key,
                 "title" => "Book the hall",
                 "text" => "By Friday"
               }
             } =
               Tape.payload(request)

      assert %{jobs: [%{member: "planner", state: "asked", delivered_at: nil} = asked]} =
               card!(ctx, room.id, key)

      assert asked.asked_at == request.inserted_at

      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [child] = Enum.filter(Threads.children(actor(ctx), room.id), &(&1.agent == "planner"))
      copy = Enum.find(rows(ctx, child.id), &(Tape.payload(&1)["request_id"] == request.id))
      await_status(ctx, copy.turn_id, "completed")

      assert [chat] = chats(ctx, "planner")

      assert List.last(said(chat)) ==
               "[aqua]\ncall the hall\n\n[The card this job is on: #{key} «Book the hall»]\nBy Friday"

      assert %{jobs: [%{member: "planner", delivered_at: delivered_at}]} =
               card!(ctx, room.id, key)

      assert delivered_at == copy.inserted_at
    end

    test "a request joining a running turn shows its own delivery time, not that turn's start",
         %{ctx: ctx, room: room} do
      # A person's request steers the member's turn their earlier one
      # opened, as Aqua's own queue as turns of their own.
      [%{key: key, id: card_id}] = cards!(ctx, room, [%{"title" => "Second"}])
      script!([{:hold, self()}, reply("first"), reply("first, and also")])

      first = person_request!(ctx, room, "do the first", nil)
      assert {:ok, %{"applied" => 1}} = drain(ctx)
      assert_receive {:scripted_probe, runner, _execution}, 30_000

      also = person_request!(ctx, room, "and the second", card_id)
      assert {:ok, %{"applied" => 1}} = drain(ctx)

      [child] = Enum.filter(Threads.children(actor(ctx), room.id), &(&1.agent == "planner"))
      copies = Map.new(rows(ctx, child.id), &{Tape.payload(&1)["request_id"], &1})
      assert copies[also.id].turn_id == copies[first.id].turn_id
      {:ok, member_turn} = Tape.turn(ctx, copies[first.id].turn_id)

      soul = running!(ctx, room)
      assert {:ok, %{card: %{jobs: [job]}}} = read(ctx, soul, %{"card" => key})
      assert %{request: request, member: "planner", delivered_at: delivered_at} = job
      assert request == also.id
      assert delivered_at == copies[also.id].inserted_at
      assert DateTime.compare(delivered_at, member_turn.accepted_at) == :gt
      assert DateTime.compare(delivered_at, copies[first.id].inserted_at) == :gt

      send(runner, :continue)
      await_status(ctx, member_turn.id, "completed")
    end

    test "a job keeps the words it was handed after the person changes the card",
         %{ctx: ctx, room: room} do
      [%{key: key}] = cards!(ctx, room, [%{"title" => "Menu", "text" => "Pasta"}])
      soul = running!(ctx, room)

      {:ok, %{request: request_id}} =
        Crew.ask(Sanctum.Context.enter_guest(ctx), %{
          "member" => "planner",
          "task" => "cook it",
          "card" => key,
          "thread_id" => room.id,
          "root_execution_id" => soul.root_execution_id
        })

      %{card: %{id: card_id}} = card!(ctx, room.id, key)

      {:ok, _} =
        TurnStorage.accept_message(actor(ctx), room.id, %{
          message: %{
            author: ctx.user_id,
            sent_by: "person",
            content: "changed",
            client_id: "c-change"
          },
          card: %{"card" => card_id, "act" => "change", "set" => %{"text" => "Soup"}}
        })

      assert %{card: %{fields: %{"text" => "Soup"}}} = card!(ctx, room.id, key)

      script!([reply("Cooked.")])
      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [child] = Enum.filter(Threads.children(actor(ctx), room.id), &(&1.agent == "planner"))
      copy = Enum.find(rows(ctx, child.id), &(Tape.payload(&1)["request_id"] == request_id))
      await_status(ctx, copy.turn_id, "completed")

      assert [chat] = chats(ctx, "planner")
      assert List.last(said(chat)) =~ "«Menu»]\nPasta"
      refute List.last(said(chat)) =~ "Soup"
    end

    test "a crew.ask naming a card that is no card of the thread hands nothing",
         %{ctx: ctx, room: room} do
      soul = running!(ctx, room)

      assert {:error, {:not_found, "card", "C999"}} =
               Crew.ask(Sanctum.Context.enter_guest(ctx), %{
                 "member" => "planner",
                 "task" => "cook it",
                 "card" => "C999",
                 "thread_id" => room.id,
                 "root_execution_id" => soul.root_execution_id
               })

      refute Enum.any?(rows(ctx, room.id), &(&1.addressee == "planner"))
    end

    test "a post's files stand on the card it names; a crew member's, a page's or a reagent's names none",
         %{ctx: ctx, room: room} do
      [%{key: key}] = cards!(ctx, room, [%{"title" => "The poster"}])
      soul = running!(ctx, room)

      png = %{
        "filename" => "poster.png",
        "media_type" => "image/png",
        "data" => Base.encode64("PNG")
      }

      post = fn turn, card, marks ->
        Aqua.Providers.Thread.handle(
          "thread",
          Sanctum.Context.enter_guest(ctx),
          Map.merge(
            %{
              "action" => "post",
              "thread_id" => turn.thread_id,
              "root_execution_id" => turn.root_execution_id,
              "parent_execution_id" => turn.root_execution_id,
              "text" => "Here it is",
              "files" => [png],
              "card" => card
            },
            marks
          )
        )
      end

      assert {:ok, %{posted: posted}} = post.(soul, key, %{})

      assert %{files: [%{post: ^posted, name: "poster.png", media_type: "image/png"}]} =
               card!(ctx, room.id, key)

      assert {:error, {:not_found, "card", "C999"}} = post.(soul, "C999", %{})

      for marks <- [
            %{"called_by_page" => true},
            %{"parent_execution_id" => "exec_a_reagents_own"}
          ] do
        assert {:error, :cards_not_a_turn} = post.(soul, key, marks)
      end

      {:ok, crew} = Threads.crew_thread(actor(ctx), room.id, "planner")
      member = running!(ctx, crew, "planner")
      assert {:error, :cards_not_a_turn} = post.(member, key, %{})
      assert %{files: [_one]} = card!(ctx, room.id, key)
    end
  end

  describe "the person's acts, from no frame" do
    test "an answer writes their post and opens Aqua's turn, which reads the labels and the words",
         %{ctx: ctx, room: room} do
      [%{key: key, id: card_id}] =
        cards!(ctx, room, [
          %{"title" => "Where to?", "asks" => "many", "choices" => ["Paris", "Lima", "Rome"]}
        ])

      %{card: %{question: question}} = card!(ctx, room.id, key)
      script!([reply("Noted.")])

      assert {:ok, %{acts: [receipt]}} =
               act(ctx, [
                 %{
                   "card" => card_id,
                   "act" => "answer",
                   "question" => question,
                   "picked" => [0, 2],
                   "words" => "somewhere cheap",
                   "client_id" => "c-answer"
                 }
               ])

      today = today!(ctx)
      assert %{card: ^card_id, replayed: false, turn: turn} = receipt
      await_status(ctx, turn, "completed")

      named = "#{Date.to_iso8601(room.day)}/#{key}"
      post = Enum.find(rows(ctx, today.id), &(&1.id == receipt.message))
      assert %{sent_by: "person", author: author, card_id: ^card_id} = post
      assert author == ctx.user_id

      assert %{"card_as_read" => %{"key" => ^named, "title" => "Where to?"}} = Tape.payload(post)

      assert [chat] = chats(ctx, "aqua")

      assert List.last(said(chat)) ==
               "[The person acted on your card] Card #{named} «Where to?»: chose «Paris», " <>
                 "«Rome» and wrote «somewhere cheap»"

      assert %{card: %{stands: "open", waits: false, answer: %{picked: [0, 2]}}} =
               card!(ctx, room.id, key)
    end

    test "a press, as the chat pane sends it, answers the card", %{ctx: ctx, room: room} do
      [%{key: key, id: card_id}] =
        cards!(ctx, room, [%{"title" => "Which?", "asks" => "one", "choices" => ["A", "B"]}])

      %{card: %{question: question}} = card!(ctx, room.id, key)
      script!([reply("Noted.")])

      assert {:ok, %{acts: [%{turn: turn}]}} =
               act(ctx, [
                 %{
                   "card" => card_id,
                   "act" => "answer",
                   "question" => question,
                   "picked" => [1],
                   "client_id" => "c-press"
                 }
               ])

      await_status(ctx, turn, "completed")
      assert %{card: %{answer: %{labels: ["B"]}}} = card!(ctx, room.id, key)
    end

    test "a list runs in order; a refused second leaves the first, named by index, and a resend replays it",
         %{ctx: ctx, room: room} do
      [%{key: one, id: one_id}, %{key: two, id: two_id}] =
        cards!(ctx, room, [
          %{"title" => "One?", "asks" => "one", "choices" => ["Y", "N"]},
          %{"title" => "Two?", "asks" => "one", "choices" => ["Y", "N"]}
        ])

      %{card: %{question: q1}} = card!(ctx, room.id, one)
      %{card: %{question: q2}} = card!(ctx, room.id, two)
      script!([reply("Noted."), reply("Noted again."), reply("Noted once more.")])

      first = %{
        "card" => one_id,
        "act" => "answer",
        "question" => q1,
        "picked" => [0],
        "client_id" => "c-one"
      }

      stale = %{
        "card" => two_id,
        "act" => "answer",
        "question" => "not-the-question",
        "picked" => [1],
        "client_id" => "c-two"
      }

      assert {:error, {:entry, 1, {:conflict, _}}} = act(ctx, [first, stale])

      today = today!(ctx)
      assert [landed] = Enum.filter(rows(ctx, today.id), &(&1.client_id == "c-one"))
      refute Enum.any?(rows(ctx, today.id), &(&1.client_id == "c-two"))

      assert {:ok, %{acts: [again, second]}} =
               act(ctx, [first, %{stale | "question" => q2}])

      assert %{message: message, replayed: true} = again
      assert message == landed.id
      assert %{replayed: false} = second
      assert [_once] = Enum.filter(rows(ctx, today.id), &(&1.client_id == "c-one"))

      for turn <- Enum.uniq([landed.turn_id, second.turn]),
          do: await_status(ctx, turn, "completed")
    end

    test "a retry whose first landed in another day's thread answers it before today's thread is made, and writes, tells and opens nothing",
         %{ctx: ctx, room: room} do
      %{entry: entry, receipt: first} = answered_on!(ctx, room)
      threads = ids_of(ctx, Arca.Schemas.Thread)
      turns = ids_of(ctx, Arca.Schemas.Turn)
      :ok = Runner.subscribe(Instances.a(), room.id, ctx.athanor_id)

      assert {:ok, %{acts: [^first]}} = act(ctx, [entry])

      assert ids_of(ctx, Arca.Schemas.Thread) == threads
      assert ids_of(ctx, Arca.Schemas.Turn) == turns
      assert [_once] = ids_of(ctx, Arca.Schemas.Message, "c-yesterday")
      refute_receive %Cyfr.Bus.ThreadEvent{}, 500
    end

    test "a retry is answered its first receipt while execution is unavailable",
         %{ctx: ctx, room: room} do
      %{entry: entry, receipt: first} = answered_on!(ctx, room)
      Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, [])
      refute Opus.available?()

      assert {:ok, %{acts: [^first]}} = act(ctx, [entry])
      assert [_once] = ids_of(ctx, Arca.Schemas.Message, "c-yesterday")
    end

    test "a plain send under the client_id of an accepted act is refused, not answered the act's receipt",
         %{ctx: ctx, room: room} do
      workspace = workspace!(ctx, room)
      [%{id: card_id}] = cards!(ctx, workspace, [%{"title" => "Menu", "text" => "Pasta"}])
      script!([reply("Noted.")])

      soup = %{
        "card" => card_id,
        "act" => "change",
        "set" => %{"text" => "Soup"},
        "client_id" => "c-soup"
      }

      assert {:ok, %{acts: [%{turn: turn, replayed: false}]}} = act(ctx, [soup])
      await_status(ctx, turn, "completed")

      assert {:error, :client_id_reused} =
               Runner.send_message(ctx, workspace.id, "Soup", client_id: "c-soup")

      assert [_once] = ids_of(ctx, Arca.Schemas.Message, "c-soup")
    end

    test "a change stands at once and Aqua reads it; params read as their value; mark is refused",
         %{ctx: ctx, room: room} do
      workspace = workspace!(ctx, room)

      [%{key: key, id: card_id}] =
        cards!(ctx, workspace, [%{"title" => "Menu", "text" => "Pasta"}])

      script!([reply("Noted."), reply("Noted again.")])
      soup = %{"card" => card_id, "act" => "change", "set" => %{"text" => "Soup"}}
      before = rows(ctx, workspace.id)

      # Without its client_id, or with one of whitespace alone, which no
      # message keeps, no act of the person's is taken.
      assert {:error, {:entry, 0, {:invalid_argument, _}}} = act(ctx, [soup])

      assert {:error, {:entry, 0, {:invalid_argument, _}}} =
               act(ctx, [Map.put(soup, "client_id", " ")])

      assert rows(ctx, workspace.id) == before

      assert {:ok, %{acts: [%{message: message, turn: turn}]}} =
               act(ctx, [Map.put(soup, "client_id", "c-soup")])

      assert Enum.any?(rows(ctx, workspace.id), &(&1.id == message))

      assert %{card: %{fields: %{"text" => "Soup", "title" => "Menu"}}} =
               card!(ctx, workspace.id, key)

      await_status(ctx, turn, "completed")

      assert [chat] = chats(ctx, "aqua")

      assert List.last(said(chat)) ==
               "[The person acted on your card] Card #{key} «Menu»: changed it: set its text to «Soup»"

      assert {:ok, %{acts: [%{turn: second}]}} =
               act(ctx, [
                 %{
                   "card" => card_id,
                   "act" => "change",
                   "set" => %{"params" => %{"spicy" => true}},
                   "client_id" => "c-spicy"
                 }
               ])

      await_status(ctx, second, "completed")

      assert ScriptedWorker.calls()
             |> Enum.filter(&(&1.input["function"] == @chat))
             |> Enum.any?(
               &(List.last(said(&1)) ==
                   ~s([The person acted on your card] Card #{key} «Menu»: changed it: set its params to {"spicy":true}))
             )

      assert {:error, %Prima.Refusal{stage: :admission, class: :invalid_argument} = unknown} =
               act(ctx, [%{"card" => card_id, "act" => "change", "set" => %{"mark" => "done"}}])

      assert inspect(unknown.reason) =~ "mark"
      assert %{card: %{stands: "open", revision: 3}} = card!(ctx, workspace.id, key)
    end

    test "a standing key is refused card.act, a change and an answer alike",
         %{ctx: ctx, room: room} do
      [%{id: card_id}] = cards!(ctx, room, [%{"title" => "Menu"}])
      key = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}

      for entry <- [
            %{"card" => card_id, "act" => "change", "set" => %{"title" => "Mine"}},
            %{"card" => card_id, "act" => "dismiss"}
          ] do
        assert {:error,
                %Prima.Refusal{
                  stage: :admission,
                  reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
                }} = act(key, [entry])
      end

      assert [%{card: %{fields: %{"title" => "Menu"}, stands: "open"}}] =
               elem(Arca.Cards.read(actor(ctx), room.id), 1).cards
    end
  end

  describe "a canvas's send, under a frame's context" do
    test "rows in the server's voice naming the canvas, no turn; a press, an answer naming no question, another thread, :unbound refused",
         %{ctx: ctx, room: room} do
      workspace = workspace!(ctx, room)

      [%{key: menu, id: menu_id}, %{key: asks, id: asks_id}] =
        cards!(ctx, workspace, [
          %{"title" => "Menu"},
          %{"title" => "Which?", "asks" => "one", "choices" => ["A", "B"]}
        ])

      [%{id: other_id}] = cards!(ctx, room, [%{"title" => "Another thread's"}])
      %{card: %{question: question}} = card!(ctx, workspace.id, asks)
      canvas = framed(ctx, workspace.id)
      before = rows(ctx, workspace.id)

      # A press is no argument of an act: the gate refuses it before the
      # provider runs.
      press = %{"card" => asks_id, "act" => "answer", "press" => "#{asks_id}:#{question}:0"}

      assert {:error, %Prima.Refusal{class: :invalid_argument, stage: :admission} = refusal} =
               act(canvas, [%{"card" => menu_id, "act" => "dismiss"}, press])

      assert refusal.message == "Unknown field: acts[1].press"

      assert {:error, {:entry, 1, {:invalid_argument, _}}} =
               act(canvas, [
                 %{"card" => menu_id, "act" => "dismiss"},
                 %{"card" => asks_id, "act" => "answer", "words" => "A please"}
               ])

      assert {:error, {:entry, 1, {:not_found, "card", ^other_id}}} =
               act(canvas, [
                 %{"card" => menu_id, "act" => "dismiss"},
                 %{"card" => other_id, "act" => "dismiss"}
               ])

      assert {:error, :card_by_unbound_frame} =
               act(framed(ctx, :unbound), [%{"card" => menu_id, "act" => "dismiss"}])

      assert rows(ctx, workspace.id) == before

      assert {:ok,
              %{acts: [%{card: ^menu_id, message: changed}, %{card: ^asks_id, message: answered}]}} =
               act(canvas, [
                 %{"card" => menu_id, "act" => "change", "set" => %{"title" => "Dinner menu"}},
                 %{"card" => asks_id, "act" => "answer", "question" => question, "picked" => [0]}
               ])

      for id <- [changed, answered] do
        row = Enum.find(rows(ctx, workspace.id), &(&1.id == id))
        assert %{kind: "card", turn_id: nil} = row
        assert row.author == Prima.Author.system()
        assert Tape.payload(row)["card"]["canvas"] == "t:alice.board:1.2.0"
      end

      assert %{card: %{fields: %{"title" => "Dinner menu"}}} = card!(ctx, workspace.id, menu)
      assert %{card: %{waits: false, answer: %{labels: ["A"]}}} = card!(ctx, workspace.id, asks)
      assert {:ok, []} = TurnStorage.open_turns(actor(ctx), workspace.id)
      {:ok, pending} = Arca.Outbox.pending(actor(ctx), "crew_delivery", "card_send")
      assert [_one] = Enum.filter(pending, &(&1.source_id == workspace.id))
    end
  end

  describe "another thread's cards, from a daily thread's turn" do
    test "a daily turn reads a workspace thread's open cards, one card whole, and an archived " <>
           "one's, and its read threads hold the thread read",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)

      [%{key: menu}, %{key: asks}] =
        cards!(ctx, work, [
          %{"title" => "Menu"},
          %{"title" => "Which?", "asks" => "one", "choices" => ["A", "B"]}
        ])

      [_] = cards!(ctx, daily, [%{"title" => "The day's own"}])
      turn = running!(ctx, daily)
      work_id = work.id

      assert {:ok, %{cards: listed, canvas: canvas, read_threads: [^work_id]}} =
               read(ctx, turn, %{"thread" => work.id})

      assert Enum.map(listed, &{&1.key, &1.title}) == [{asks, "Which?"}, {menu, "Menu"}]
      assert is_binary(canvas)
      assert read_threads(ctx, turn) == [work.id]

      assert {:ok, %{card: %{key: ^asks, choices: ["A", "B"]}, read_threads: [^work_id]}} =
               read(ctx, turn, %{"thread" => work.id, "card" => asks})

      # The turn's own thread named reads as no thread named does.
      assert read(ctx, turn, %{"thread" => daily.id}) == read(ctx, turn)

      archived = workspace!(ctx, daily)
      [%{key: kept}] = cards!(ctx, archived, [%{"title" => "Kept"}])

      # Its work is done, so it may be archived.
      Arca.Schemas.Thread
      |> Arca.Repo.get!(archived.id)
      |> Ecto.Changeset.change(workspace_state: "done", workspace_outcome: "done")
      |> Arca.Repo.update!()

      assert {:ok, %{archived_at: %DateTime{}}} = Threads.archive(actor(ctx), archived.id)

      assert {:ok, %{cards: [%{key: ^kept}]}} = read(ctx, turn, %{"thread" => archived.id})
      assert read_threads(ctx, turn) == Enum.sort([work.id, archived.id])
      assert keys(ctx, work.id) == [menu, asks]
    end

    test "an empty workspace thread's page still records the thread read",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      turn = running!(ctx, daily)
      work_id = work.id

      assert {:ok, %{cards: [], next: nil, read_threads: [^work_id]}} =
               read(ctx, turn, %{"thread" => work.id})

      assert read_threads(ctx, turn) == [work.id]
    end

    test "a named list's second page, asked with its thread and the cursor, reads that thread " <>
           "under the same checks and joins it; the cursor alone reads the turn's own thread",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      titles = for n <- 1..53, do: "Work #{n}"

      for chunk <- Enum.chunk_every(titles, 20),
          do: cards!(ctx, work, Enum.map(chunk, &%{"title" => &1}))

      [_] = cards!(ctx, daily, [%{"title" => "The day's own"}])
      first = running!(ctx, daily)
      named = %{"thread" => work.id}

      assert {:ok, %{cards: page, next: next}} = read(ctx, first, named)
      assert length(page) == 50 and is_binary(next)

      # Another turn reading on from that cursor, the thread repeated.
      today = today!(ctx)
      second = running!(ctx, today)
      work_id = work.id

      assert {:ok, %{cards: rest, next: nil, read_threads: [^work_id]}} =
               read(ctx, second, Map.put(named, "cursor", next))

      assert Enum.map(page ++ rest, & &1.title) == titles
      assert read_threads(ctx, second) == [work.id]

      # The same checks on the second page: a workspace thread's turn may
      # not name it, cursor or none.
      elsewhere = running!(ctx, workspace!(ctx, daily))

      assert {:error, {:invalid_argument, _}} =
               read(ctx, elsewhere, Map.put(named, "cursor", next))

      # The cursor alone reads the turn's own thread, not the workspace
      # thread's cards.
      assert {:ok, %{cards: own}} = read(ctx, first, %{"cursor" => next})
      assert Enum.map(own, & &1.title) == ["The day's own"]
      assert read_threads(ctx, first) == [work.id]
      assert read_threads(ctx, elsewhere) == []

      # A cursor continues only the list it came from: a closed list's
      # next passed alone, its closed left out, is refused.
      done = workspace!(ctx, daily)

      for chunk <- Enum.chunk_every(1..51, 20),
          do: cards!(ctx, done, Enum.map(chunk, &%{"title" => "Done #{&1}", "mark" => "done"}))

      assert {:ok, %{next: closed_next}} =
               read(ctx, first, %{"thread" => done.id, "closed" => true})

      assert is_binary(closed_next)
      assert {:error, {:invalid_argument, _}} = read(ctx, first, %{"cursor" => closed_next})
    end

    test "a page's call naming a thread that is no string is refused at the gate, before " <>
           "any provider code runs; a string reaches the provider, which refuses the page",
         %{ctx: ctx} do
      auth = reading_cards()
      chain = Sanctum.Context.enter_guest(ctx)

      lineage =
        Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: auth, called_by_page: true})

      call = fn thread ->
        Sanctum.Gate.call_in_chain("card", chain, %{"action" => "read", "thread" => thread}, auth,
          lineage: lineage
        )
      end

      assert {:error, %Prima.Refusal{stage: :admission, reason: {:invalid_argument, _}}} =
               call.(17)

      assert {:error, refused} = call.("thread_somewhere")
      refute match?(%Prima.Refusal{stage: :admission}, refused)
      assert inspect(refused) =~ "cards_not_a_turn"
    end

    test "a workspace thread's turn naming another thread is refused, and naming itself reads " <>
           "as today",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      other = workspace!(ctx, daily)
      [%{key: key}] = cards!(ctx, other, [%{"title" => "Not yours to read"}])
      [%{key: own}] = cards!(ctx, work, [%{"title" => "Yours"}])
      turn = running!(ctx, work)

      for id <- [other.id, daily.id] do
        assert {:error, {:invalid_argument, said}} = read(ctx, turn, %{"thread" => id})
        assert said =~ "only from a daily thread, and only a workspace thread"

        assert {:error, {:invalid_argument, _}} =
                 read(ctx, turn, %{"thread" => id, "card" => key})
      end

      assert {:ok, %{cards: [%{key: ^own}]}} = read(ctx, turn, %{"thread" => work.id})
      assert read(ctx, turn, %{"thread" => work.id}) == read(ctx, turn)
      assert read_threads(ctx, turn) == []
    end

    test "a daily turn naming a daily thread, a crew thread, another athanor's thread or a " <>
           "missing one is not found, and joins nothing",
         %{ctx: ctx, room: yesterday} do
      today = today!(ctx)
      [_] = cards!(ctx, yesterday, [%{"title" => "Yesterday's"}])
      work = workspace!(ctx, yesterday)
      {:ok, crew} = Threads.crew_thread(actor(ctx), work.id, "planner")
      elsewhere = %{ctx | athanor_id: "ath_elsewhere"}
      {:ok, their_day} = Arca.Test.Days.thread(actor(elsewhere))
      theirs = workspace!(elsewhere, their_day)
      turn = running!(ctx, today)

      for id <- [yesterday.id, crew.id, their_day.id, theirs.id, "thread_nothing"] do
        assert {:error, {:not_found, "thread", ^id}} = read(ctx, turn, %{"thread" => id})

        assert {:error, {:not_found, "thread", ^id}} =
                 read(ctx, turn, %{"thread" => id, "closed" => true})
      end

      assert read_threads(ctx, turn) == []
    end

    test "a crew member's turn, a page's call and a reagent's call naming a thread are refused " <>
           "as without one",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      [_] = cards!(ctx, work, [%{"title" => "Not theirs"}])
      named = %{"thread" => work.id}
      {:ok, crew} = Threads.crew_thread(actor(ctx), daily.id, "planner")
      member = running!(ctx, crew, "planner")

      assert {:error, :cards_not_a_turn} = read(ctx, member, named)

      soul = running!(ctx, daily)

      for marks <- [
            %{"called_by_page" => true},
            %{"parent_execution_id" => "exec_a_reagents_own"}
          ] do
        assert {:error, :cards_not_a_turn} =
                 in_turn(ctx, soul, Map.merge(%{"action" => "read"}, Map.merge(named, marks)))
      end

      assert read_threads(ctx, member) == []
      assert read_threads(ctx, soul) == []
    end

    test "a thread deleted after the read's snapshot, before its join, is neither joined nor " <>
           "answered",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      [_] = cards!(ctx, work, [%{"title" => "Soon gone"}])
      turn = running!(ctx, daily)
      work_id = work.id

      on_snapshot!(fn -> {:ok, _} = Tape.delete_thread(ctx, work.id) end)

      assert {:error, {:not_found, "thread", ^work_id}} = read(ctx, turn, %{"thread" => work.id})
      assert_received :after_snapshot
      assert read_threads(ctx, turn) == []
      assert {:ok, %{status: "running"}} = Tape.turn(ctx, turn.id)
    end

    test "another thread the cards name, deleted after the read's snapshot, withholds the " <>
           "answer with a word to read again",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      [%{id: card_id}] = cards!(ctx, work, [%{"title" => "Named elsewhere"}])
      elsewhere = workspace!(ctx, daily)
      on_card!(ctx, elsewhere, card_id)
      turn = running!(ctx, daily)
      elsewhere_id = elsewhere.id

      assert {:ok, %{read_threads: named}} = read(ctx, turn, %{"thread" => work.id})
      assert Enum.sort(named) == Enum.sort([work.id, elsewhere.id])

      reader = running!(ctx, today!(ctx))
      on_snapshot!(fn -> {:ok, _} = Tape.delete_thread(ctx, elsewhere.id) end)

      assert {:error, {:conflict, said}} = read(ctx, reader, %{"thread" => work.id})
      assert_received :after_snapshot
      assert said =~ "Read them again"
      refute elsewhere_id in read_threads(ctx, reader)
    end

    test "a thread deleted after the read joined it stops the turn, and the read's result is " <>
           "never written",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      [_] = cards!(ctx, work, [%{"title" => "A secret plan"}])
      turn = running!(ctx, daily)
      step = read_step!(ctx, turn, work.id)

      assert {:ok, %{cards: [_]}} = read(ctx, turn, %{"thread" => work.id})
      assert {:ok, %{cancelled: [_ | _]}} = Tape.delete_thread(ctx, work.id)
      assert {:ok, %{status: "cancelled"}} = Tape.turn(ctx, turn.id)

      assert {:error, _} =
               Tape.close_step(ctx, turn, step, "ok", %{
                 result: %{content: "A secret plan", payload: %{}}
               })

      refute Enum.any?(rows(ctx, daily.id), &(&1.content == "A secret plan"))
    end

    test "a holder whose fence moved after its turn was read joins nothing and is refused as " <>
           "superseded; a turn that ended meanwhile is refused too",
         %{ctx: ctx, room: daily} do
      work = workspace!(ctx, daily)
      [_] = cards!(ctx, work, [%{"title" => "Fenced"}])
      turn = running!(ctx, daily)

      on_snapshot!(fn ->
        {1, _} =
          from(t in Arca.Schemas.Turn, where: t.id == ^turn.id)
          |> Arca.Repo.update_all(set: [fence: turn.fence + 1])
      end)

      assert {:error, {:conflict, "The turn's owner changed. Retry the operation."}} =
               read(ctx, turn, %{"thread" => work.id})

      assert_received :after_snapshot
      assert read_threads(ctx, turn) == []

      ended = running!(ctx, today!(ctx))
      on_snapshot!(fn -> stop!(ctx, ended) end)

      assert {:error, {:conflict, "The turn changed while this request was running. " <> _}} =
               read(ctx, ended, %{"thread" => work.id})

      assert read_threads(ctx, ended) == []
    end
  end

  # A chain authority granting `card.read` alone, as a turn's root holds
  # one.
  defp reading_cards do
    node = "r:local.card-reader"

    graph = %{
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
          "edges" => %{"@ingress" => %{"tools" => ["card.read"]}}
        }
      }
    }

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, auth} =
      Prima.Authority.root(
        %{
          profile_id: "prof-card-reader",
          consent_id: "consent-card-reader",
          source_ref: node,
          kind: :owner,
          invoke_mode: :open_inert,
          activation: %{node => "sha256:card-reader"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  # The turn's read threads as its row records them.
  defp read_threads(ctx, turn) do
    {:ok, %{read_threads: read}} = Tape.turn(ctx, turn.id)
    Enum.sort(Threads.threads_of(read))
  end

  # The person's post in `thread` on the card `card_id` of another
  # thread, its turn ended: a row that names the card from elsewhere.
  defp on_card!(ctx, thread, card_id) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "see it", card_id: card_id},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    stop!(ctx, turn)
  end

  # `fun`, run once in this process right after a list read's snapshot,
  # before the read is joined: at its read of the person's layout, the
  # first query outside a transaction after the cards' rows were read.
  defp on_snapshot!(fun) do
    id = {__MODULE__, make_ref()}
    Process.put(:after_snapshot, {:armed, fun})
    :ok = :telemetry.attach(id, [:arca, :repo, :query], &__MODULE__.after_snapshot/4, self())

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def after_snapshot(_event, _measurements, %{source: source}, me) when self() == me do
    case {Process.get(:after_snapshot), source} do
      {{:armed, fun}, "messages"} ->
        if Arca.Repo.in_transaction?(), do: Process.put(:after_snapshot, {:read, fun})

      {{:read, fun}, "fenced_documents"} ->
        unless Arca.Repo.in_transaction?() do
          Process.put(:after_snapshot, :done)
          fun.()
          send(me, :after_snapshot)
        end

      _other ->
        :ok
    end
  end

  def after_snapshot(_event, _measurements, _metadata, _me), do: :ok

  # A dispatched read step of `turn`'s, as the loop leaves one before the
  # read's result closes it.
  defp read_step!(ctx, turn, thread_id) do
    {:ok, model_step} = Tape.record_model_intent(ctx, turn, %{})
    arguments = %{"action" => "read", "thread" => thread_id}

    {:ok, %{asks: [%{step: step}]}} =
      Tape.commit_events(
        ctx,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "tool",
               tool: "card",
               action: "read",
               idempotency_key: "call:#{turn.id}:#{model_step.id}:r1",
               call: %{
                 kind: "tool_call",
                 content: "card",
                 payload: %{
                   "tool_call_id" => "r1",
                   "name" => "card",
                   "tool" => "card",
                   "action" => "read",
                   "arguments" => arguments,
                   "kind" => "read",
                   "step_id" => model_step.id
                 }
               }
             }}
          ],
          position: {:step, model_step.id}
        }
      )

    {:ok, step} = Tape.mark_dispatched(ctx, turn, step)
    step
  end

  # Versions of a canvas of `publisher`, each installed in the athanor: a
  # local one by its unit, which the registry derives its row from, and
  # another publisher's as a pull leaves it, its unit and its row of the
  # registry's source.
  defp canvas!(ctx, publisher, name, versions) do
    for version <- versions do
      manifest = %{
        "name" => name,
        "version" => version,
        "publisher" => publisher,
        "tincture" => %{"canvas" => %{}, "entry" => "index.html"}
      }

      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, name, version,
        manifest: manifest,
        files: [{"index.html", "<html><head></head><body>#{version}</body></html>"}]
      )

      if publisher != "local", do: pulled!(ctx, publisher, name, version, manifest)
    end

    Prima.EntryRef.build("t", publisher, name)
  end

  defp pulled!(ctx, publisher, name, version, manifest) do
    now = DateTime.utc_now()

    {:ok, _} =
      Arca.EntryStorage.put_entry(actor(ctx), %{
        id: "ent_#{publisher}_#{name}_#{version}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        kind: "t",
        description: "",
        tags: "[]",
        digest: "sha256:#{publisher}-#{name}-#{version}",
        release_digest: "sha256:release-#{publisher}-#{name}-#{version}",
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: publisher,
        publisher_id: publisher,
        source: Compendium.Source.oci(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })
  end

  # A canvas's versions document, as activation and restore write it.
  defp versions!(ctx, name, fields, publisher \\ "local") do
    key = Prima.EntryRef.canvas_key(publisher, name)

    {document, revision} =
      case Arca.CanvasVersions.get(actor(ctx), key) do
        {:ok, %{document: document, revision: revision}} -> {document, revision}
        {:error, :not_found} -> {Arca.CanvasVersions.empty(), 0}
      end

    {:ok, _} =
      Arca.CanvasVersions.publish(actor(ctx), key, Map.merge(document, fields), revision)
  end

  # The person's layout naming `keys`' canvases, written whole over the
  # revision read, as the setting writes it.
  defp layout!(ctx, keys) do
    {:ok, %{document: document, revision: revision}} = Compendium.layout(ctx, "desk")

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => Map.merge(Prima.Layout.to_json(document), keys),
        "revision" => revision
      })
  end

  # `workspace.canvas` from a turn of Aqua's own in the thread it names.
  defp name_canvas!(ctx, turn, canvas) do
    {:ok, %{canvas: ^canvas}} =
      Aqua.Providers.Workspace.handle(
        "workspace",
        Sanctum.Context.enter_guest(ctx),
        %{
          "action" => "canvas",
          "canvas" => canvas,
          "thread_id" => turn.thread_id,
          "root_execution_id" => turn.root_execution_id,
          "parent_execution_id" => turn.root_execution_id
        }
      )
  end

  defp named(ctx, turn) do
    {:ok, %{canvas: canvas}} = read(ctx, turn)
    canvas
  end

  describe "the canvas a list names" do
    test "in a workspace thread it is the canvas the row names, pinned to its working version, " <>
           "and after workspace.canvas the new one's",
         %{ctx: ctx, room: room} do
      board = canvas!(ctx, "local", "board", ["1.0.0", "1.1.0"])
      tracker = canvas!(ctx, "local", "tracker", ["2.0.0"])
      versions!(ctx, "board", %{allocated: "1.1.0", working: "1.0.0"})
      versions!(ctx, "tracker", %{allocated: "2.0.0", working: "2.0.0"})
      turn = running!(ctx, workspace!(ctx, room))

      name_canvas!(ctx, turn, board)
      assert named(ctx, turn) == "t:local.board:1.0.0"

      name_canvas!(ctx, turn, tracker)
      assert named(ctx, turn) == "t:local.tracker:2.0.0"
    end

    test "in a workspace thread whose row names none it is the layout's workspace, and after an " <>
           "edit of that key the new default",
         %{ctx: ctx, room: room} do
      board = canvas!(ctx, "local", "board", ["1.0.0"])
      tracker = canvas!(ctx, "local", "tracker", ["2.0.0"])
      versions!(ctx, "board", %{allocated: "1.0.0", working: "1.0.0"})
      versions!(ctx, "tracker", %{allocated: "2.0.0", working: "2.0.0"})
      layout!(ctx, %{"daily" => tracker, "workspace" => board})
      turn = running!(ctx, workspace!(ctx, room))

      assert named(ctx, turn) == "t:local.board:1.0.0"

      layout!(ctx, %{"workspace" => tracker})
      assert named(ctx, turn) == "t:local.tracker:2.0.0"
    end

    test "in a daily thread it is the layout's daily, and after an edit of that key the new one",
         %{ctx: ctx, room: room} do
      board = canvas!(ctx, "local", "board", ["1.0.0"])
      tracker = canvas!(ctx, "local", "tracker", ["2.0.0"])
      versions!(ctx, "board", %{allocated: "1.0.0", working: "1.0.0"})
      versions!(ctx, "tracker", %{allocated: "2.0.0", working: "2.0.0"})
      layout!(ctx, %{"daily" => board, "workspace" => tracker})
      turn = running!(ctx, room)

      assert named(ctx, turn) == "t:local.board:1.0.0"

      layout!(ctx, %{"daily" => tracker})
      assert named(ctx, turn) == "t:local.tracker:2.0.0"
    end

    test "a canvas with no working version is pinned to its newest installed version, which " <>
           "entry.inspect reads; one not installed is named with no version",
         %{ctx: ctx, room: room} do
      sketch = canvas!(ctx, "local", "sketch", ["1.0.0", "1.2.0"])
      layout!(ctx, %{"daily" => sketch, "workspace" => "t:local.nowhere"})

      assert named(ctx, running!(ctx, room)) == "t:local.sketch:1.2.0"

      assert {:ok, %{"manifest" => %{"version" => "1.2.0"}}} =
               Compendium.inspect_entry(ctx, "t:local.sketch:1.2.0")

      assert named(ctx, running!(ctx, workspace!(ctx, room))) == "t:local.nowhere"
    end

    test "with a newer version whose trial failed it names the working one, whose manifest " <>
           "entry.inspect reads, and after a restore the kept one",
         %{ctx: ctx, room: room} do
      board = canvas!(ctx, "local", "board", ["1.0.0", "1.1.0", "1.2.0"])

      versions!(ctx, "board", %{
        allocated: "1.2.0",
        working: "1.1.0",
        kept: "1.0.0",
        failed: %{version: "1.2.0", outcome: "not_ready", at: "2026-12-05T10:00:00Z"}
      })

      layout!(ctx, %{"daily" => board})
      turn = running!(ctx, room)

      assert named(ctx, turn) == "t:local.board:1.1.0"

      assert {:ok, %{"manifest" => %{"version" => "1.1.0"}}} =
               Compendium.inspect_entry(ctx, named(ctx, turn))

      # The document as `canvas.restore` leaves it: the kept version works,
      # and the one it replaced is kept.
      versions!(ctx, "board", %{working: "1.0.0", kept: "1.1.0"})
      assert named(ctx, turn) == "t:local.board:1.0.0"
    end

    test "a working version whose manifest is gone is named with no version, and no other",
         %{ctx: ctx, room: room} do
      board = canvas!(ctx, "local", "board", ["1.0.0", "1.1.0"])
      versions!(ctx, "board", %{allocated: "1.0.0", working: "1.0.0"})
      layout!(ctx, %{"daily" => board})
      turn = running!(ctx, room)

      assert named(ctx, turn) == "t:local.board:1.0.0"

      assert {:ok, %{status: "deleted"}} =
               Compendium.Providers.Entry.handle(ctx, %{
                 "action" => "delete",
                 "reference" => "t:local.board:1.0.0"
               })

      assert named(ctx, turn) == board
    end

    test "two publishers' canvases of one name are each pinned to their own working version",
         %{ctx: ctx, room: room} do
      ours = canvas!(ctx, "local", "board", ["1.0.0", "1.1.0"])
      versions!(ctx, "board", %{allocated: "1.1.0", working: "1.0.0"})
      theirs = canvas!(ctx, "acme", "board", ["3.0.0", "3.1.0"])
      versions!(ctx, "board", %{working: "3.0.0"}, "acme")

      layout!(ctx, %{"daily" => theirs})
      turn = running!(ctx, room)
      assert named(ctx, turn) == "t:acme.board:3.0.0"

      layout!(ctx, %{"daily" => ours})
      assert named(ctx, turn) == "t:local.board:1.0.0"
    end

    test "another publisher's canvas with no working version is pinned to its newest installed " <>
           "version, whatever a namesake's document holds",
         %{ctx: ctx, room: room} do
      canvas!(ctx, "local", "board", ["1.0.0"])
      versions!(ctx, "board", %{allocated: "1.0.0", working: "1.0.0"})
      theirs = canvas!(ctx, "acme", "board", ["3.0.0", "3.1.0"])
      layout!(ctx, %{"daily" => theirs})

      assert named(ctx, running!(ctx, room)) == "t:acme.board:3.1.0"
    end
  end
end
