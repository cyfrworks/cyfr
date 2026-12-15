# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.CardsTest do
  @moduledoc """
  The stream `cards.changes` (`Cyfr.Providers.Cards`): a thread's cards
  as the refresh answers them, read against the vector
  `tests/fixtures/cards_stream.json` and against each window, and the
  `reset` the bridge puts on a binding's topic after each write, after
  which the picture read again is right.
  """

  # The bus subscriptions and the telemetry the bridge handles are the
  # node's, and the rows are written through the shared sandbox.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Cards
  alias Arca.Schemas.{Message, Thread}
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Bus
  alias Cyfr.Providers.Cards, as: Provider
  alias Prima.Canvas.Shape
  alias Sanctum.Context

  @stream "cards.changes"
  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}
  @vector Path.expand("../../../../../tests/fixtures/cards_stream.json", __DIR__)
  @vector_day ~D[2026-12-05]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Sanctum.Test.Newcomers.directory!()
    %{ctx: ctx} = person!("me")
    {:ok, ctx: ctx, actor: Context.actor(ctx)}
  end

  # A person with their own athanor, and the context their session
  # establishes there.
  defp person!(label, instance \\ Arca.Test.SuiteBoot.instance()) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|cards-#{label}-#{n}",
        provider: "github",
        email: "cards-#{label}-#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: instance,
        user_id: user.id,
        email: user.email,
        provider: "passkey",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(instance, session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{user: user, athanor: athanor, ctx: ctx}
  end

  # ---------------------------------------------------------------------------
  # Writes, each as its owner makes it
  # ---------------------------------------------------------------------------

  defp day!(actor, date) do
    {:ok, day} = Threads.daily(actor, date)
    day
  end

  # A workspace thread whose opening's turn ended with nothing said of its
  # work.
  defp workspace!(actor, daily, title) do
    workspace = opened!(actor, daily, title)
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

  # A workspace thread opened from `daily`, its opening waiting for its turn.
  defp opened!(actor, daily, title) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: title,
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          sent_by: "person",
          content: title,
          payload: %{"ask" => title}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: title, payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    workspace
  end

  defp turn!(actor, thread, agent \\ "aqua") do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: agent, requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  # A turn accepted and started, as the loop starts one: Aqua writes a
  # shared thread's cards under its stamp.
  defp started!(actor, thread, agent \\ "aqua") do
    accepted = turn!(actor, thread, agent)

    {:ok, started} =
      TurnStorage.start(actor, accepted.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: accepted.fence
      })

    started
  end

  defp cancel!(actor, turn) do
    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "cancelled", Map.merge(@grant, %{fence: turn.fence}))
  end

  # Aqua's card rows, twenty a call, each call under a turn of its own.
  defp put!(actor, thread, entries) do
    entries
    |> Enum.chunk_every(20)
    |> Enum.flat_map(fn chunk ->
      turn = turn!(actor, thread)
      {:ok, results} = Cards.put(actor, turn.id, %{fence: turn.fence, cards: chunk})
      cancel!(actor, turn)
      results
    end)
  end

  # One act on a card, sent from the canvas of `thread`.
  defp act!(actor, thread, act) do
    {:ok, _} =
      Cards.send(actor, thread.id, %{
        frame: thread.id,
        canvas: "t:alice.board:1.0.0",
        acts: [act],
        person_id: actor.user_id,
        origin: :interactive,
        frame_credential: Arca.Test.Cards.frame!(actor, thread.id).id
      })

    :ok
  end

  # Aqua's request of `member` in `thread`, naming `card_id` or no card.
  defp request!(actor, thread, member, card_id, title) do
    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: member,
          status: "pending",
          content: title,
          card_id: card_id,
          payload: %{"title" => title}
        },
        request: %{
          member: member,
          task: title,
          options: %{},
          person_id: actor.user_id,
          origin: :interactive
        }
      })

    row.id
  end

  # The request delivered to its member's thread under `thread`.
  defp deliver!(actor, thread, request_id, member) do
    {:ok, crew} = Threads.crew_thread(actor, thread.id, member)

    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor, crew.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          content: "a job",
          payload: %{"request_id" => request_id}
        },
        reply_address: %{asking_thread_id: thread.id, request_id: request_id}
      })

    row.id
  end

  # The member's answer to the request, which ends it.
  defp answer!(actor, thread, request_id, member) do
    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: member, sent_by: member, content: "done", reply_to: request_id},
        answers: [request_id]
      })

    row.id
  end

  # Aqua's post naming `card_id`, carrying `files`.
  defp post!(actor, thread, card_id, files) do
    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          content: "files",
          card_id: card_id,
          payload: %{
            "attachments" =>
              Enum.map(files, fn {stored, name, size} ->
                %{
                  "stored_name" => stored,
                  "filename" => name,
                  "media_type" => "text/markdown",
                  "size" => size
                }
              end)
          }
        }
      })

    row.id
  end

  # A row's time, or every row of a card's, as a fixture states it.
  defp dated!(query, at), do: Arca.Repo.update_all(query, set: [inserted_at: at])
  defp row(id), do: from(m in Message, where: m.id == ^id)
  defp card_rows(id), do: from(m in Message, where: m.id == ^id or m.card_id == ^id)

  defp edits(id),
    do: from(m in Message, where: m.card_id == ^id and m.id != ^id and not is_nil(m.card_rev))

  # A thread's rows numbered so each card takes the seq its fixture gives
  # it (`{seq, id}`), every other row after them in its own order.
  defp numbered!(thread_id, cards) do
    ids = Enum.map(cards, &elem(&1, 1))

    others =
      from(m in Message,
        where: m.thread_id == ^thread_id and m.id not in ^ids,
        order_by: m.seq,
        select: m.id
      )
      |> Arca.Repo.all()

    for {id, n} <- Enum.with_index(ids ++ others, 1),
        do: Arca.Repo.update_all(row(id), set: [seq: 1_000_000 + n])

    for {seq, id} <- cards, do: Arca.Repo.update_all(row(id), set: [seq: seq])

    for {id, n} <- Enum.with_index(others, 1),
        do: Arca.Repo.update_all(row(id), set: [seq: 100_000 + n])

    :ok
  end

  defp active!(thread_id, at),
    do:
      Arca.Repo.update_all(from(t in Thread, where: t.id == ^thread_id),
        set: [last_message_at: at]
      )

  # ---------------------------------------------------------------------------
  # Reading the stream as a canvas does
  # ---------------------------------------------------------------------------

  # A refresh item or a live payload as a canvas reads it: projected by the
  # grant, passed through JSON and held to the declared shape.
  defp read_as(payload) do
    {:ok, {Provider, stream}} = Sanctum.Catalog.lookup_stream(@stream)

    grant = %Prima.StreamGrant{
      topic: stream.topic,
      projection: stream.projection,
      subject: "daily",
      deadline: DateTime.utc_now(),
      grant_id: "sgr_cards"
    }

    data = grant |> Prima.StreamGrant.project(payload) |> Jason.encode!() |> Jason.decode!()
    assert :ok = Shape.check(stream.shape, data), inspect(data)
    data
  end

  defp picture(ctx, subject) do
    {:ok, items} = Provider.picture(ctx, subject)
    Enum.map(items, &read_as/1)
  end

  # The bindings `subjects` listened to from the test's own process. The
  # bridge sends in the writing process, so a write's resets are in the
  # mailbox once it returns.
  defp listen(actor, subjects),
    do: for(s <- subjects, do: :ok = Bus.subscribe(actor, Bus.cards(actor, s)))

  # The bindings reset since the last call, each once, in the order first
  # reset: a step of several writes resets them once a write.
  defp resets, do: Enum.uniq(told())

  defp told do
    receive do
      %Bus.Cards{kind: :reset, id: subject} -> [subject | told()]
    after
      0 -> []
    end
  end

  # ---------------------------------------------------------------------------
  # The declaration
  # ---------------------------------------------------------------------------

  describe "the declaration" do
    test "is one thread-bound, canvas-readable stream on the cards topic, refreshed" do
      assert [stream] = Provider.streams()
      assert Prima.Provider.Stream.valid?(stream)
      assert stream.name == Prima.Manifest.Tincture.cards_stream()
      assert stream.name == @stream
      assert stream.topic == :cards
      assert stream.bind == :thread
      assert Bus.grantable?(stream.topic, true)

      assert {stream.key, stream.removal, stream.reread, stream.stale_after} ==
               {"id", nil, ["reset"], 900}

      assert {:ok, stream.shape} == Shape.validate(stream.shape)
      assert Enum.sort(Map.keys(stream.shape["fields"])) == Enum.sort(stream.projection)
      assert Enum.sort(stream.shape["required"]) == ~w(at id kind revision)
      assert stream.shape["fields"]["kind"]["values"] == ~w(card job file thread reset)
      assert {Provider, :picture} = stream.refresh
      assert {:ok, {Provider, ^stream}} = Sanctum.Catalog.lookup_stream(@stream)
    end
  end

  # ---------------------------------------------------------------------------
  # The vector
  # ---------------------------------------------------------------------------

  describe "the vector" do
    test "its pictures are what the provider answers for the same rows",
         %{ctx: ctx, actor: actor} do
      day = Date.utc_today()
      vector = vector(day)
      [stream] = Provider.streams()
      assert vector["stream"] == stream.name

      assert vector["envelope"] == %{
               "key" => stream.key,
               "reread" => stream.reread,
               "stale_after" => stream.stale_after
             }

      # The vector's two days are replaced in one pass: on the day after
      # the vector's, yesterday's card is named from the vector's own day.
      keys =
        for %{"kind" => "card"} = item <-
              vector(Date.add(@vector_day, 1))["bindings"]["daily"]["picture"],
            do: item["card_key"]

      assert (Date.to_iso8601(@vector_day) <> "/C3") in keys

      rows = vector_rows!(actor, vector, day)

      for {binding, subject} <- [{"workspace", rows.workspace.id}, {"daily", "daily"}] do
        expected = vector["bindings"][binding]
        items = picture(ctx, subject)

        # A card's item carries the card's stored revision, which a change
        # names as its base; any other item its own time as its revision.
        for item <- items do
          {:ok, at, 0} = DateTime.from_iso8601(item["at"])

          if item["kind"] == "card",
            do: assert(item["revision"] == Map.fetch!(rows.revisions, item["id"]), inspect(item)),
            else: assert(item["revision"] == Prima.Provider.Stream.revision(at), inspect(item))
        end

        named = Enum.map(items, &(&1 |> named(rows.names) |> Map.delete("revision")))

        got = Map.new(named, &{&1["id"], &1})
        want = Map.new(expected["picture"], &{&1["id"], Map.delete(&1, "revision")})

        # The items, and each item that differs with the fields that differ.
        extra = {Map.keys(got) -- Map.keys(want), Map.keys(want) -- Map.keys(got)}
        assert extra == {[], []}, "the #{binding} picture: #{inspect(extra)}"

        differ =
          for {id, item} <- want,
              got[id] != item,
              do:
                {id, Map.reject(got[id], fn {k, v} -> item[k] == v end),
                 Map.reject(item, fn {k, v} -> got[id][k] == v end)}

        assert differ == [], "the #{binding} picture: #{inspect(differ, limit: :infinity)}"

        assert drawn(named) == expected["cards"]
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The windows
  # ---------------------------------------------------------------------------

  # Today's daily thread and a workspace thread opened from it.
  defp threads!(actor) do
    today = day!(actor, Date.utc_today())
    {today, workspace!(actor, today, "Move the blog")}
  end

  # Each card's rows a second apart from `from`, in the order given.
  defp spaced!(cards, from) do
    for {card, i} <- Enum.with_index(cards),
        do: dated!(card_rows(card.id), DateTime.add(from, i, :second))

    :ok
  end

  defp an_hour_ago, do: DateTime.add(DateTime.utc_now(), -3600, :second)

  defp own(items, subject),
    do: Enum.find(items, &(&1["kind"] == "thread" and &1["id"] == subject))

  defp of_kind(items, kind), do: Enum.filter(items, &(&1["kind"] == kind))
  defp ids(items), do: items |> Enum.map(& &1["id"]) |> MapSet.new()

  defp card(items, id), do: Enum.find(items, &(&1["id"] == id))

  describe "each window of the first read" do
    test "230 visible open cards are handed as 200, the waiting ones among them, and open_more of 30",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)

      cards =
        put!(
          actor,
          ws,
          for(n <- 1..3, do: %{"title" => "Ask #{n}", "asks" => "words"}) ++
            for(n <- 4..230, do: %{"title" => "Note #{n}"})
        )

      # The waiting ones are the oldest; the newest 197 others fill the rest.
      spaced!(cards, an_hour_ago())
      items = picture(ctx, ws.id)
      sent = of_kind(items, "card")

      assert length(sent) == 200

      assert ids(sent) ==
               MapSet.new(Enum.take(cards, 3) ++ Enum.take(cards, -197), & &1.id)

      assert own(items, ws.id)["open_more"] == 30
    end

    test "a card with 30 jobs is handed 20 of them and jobs_more of 10", %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      [card] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      jobs = for n <- 1..30, do: request!(actor, ws, "Ada", card.id, "Page #{n}")

      for {job, i} <- Enum.with_index(jobs),
          do: dated!(row(job), DateTime.add(an_hour_ago(), i, :second))

      items = picture(ctx, ws.id)
      handed = of_kind(items, "job")

      assert ids(handed) == MapSet.new(Enum.take(jobs, -20))
      assert Enum.all?(handed, &(&1["card"] == card.id))
      assert Enum.find(items, &(&1["id"] == card.id))["jobs_more"] == 10
    end

    test "60 jobs that name no card are handed as 50 and jobs_more of 10", %{
      ctx: ctx,
      actor: actor
    } do
      {_today, ws} = threads!(actor)
      jobs = for n <- 1..60, do: request!(actor, ws, "Lin", nil, "Count #{n}")

      for {job, i} <- Enum.with_index(jobs),
          do: dated!(row(job), DateTime.add(an_hour_ago(), i, :second))

      items = picture(ctx, ws.id)
      handed = of_kind(items, "job")

      assert ids(handed) == MapSet.new(Enum.take(jobs, -50))
      assert Enum.all?(handed, &is_nil(&1["card"]))
      assert own(items, ws.id)["jobs_more"] == 10
    end

    test "the daily opening with 60 workspace threads is handed 50 summaries, those that need the person first, and threads_more of 10",
         %{ctx: ctx, actor: actor} do
      today = day!(actor, Date.utc_today())
      threads = for n <- 1..60, do: workspace!(actor, today, "Work #{n}")

      for {thread, i} <- Enum.with_index(threads),
          do: active!(thread.id, DateTime.add(an_hour_ago(), i, :second))

      # The five oldest need the person.
      needing = Enum.take(threads, 5)

      Arca.Repo.update_all(from(t in Thread, where: t.id in ^Enum.map(needing, & &1.id)),
        set: [workspace_state: "needs_you"]
      )

      items = picture(ctx, "daily")
      summaries = Enum.reject(of_kind(items, "thread"), &(&1["id"] == "daily"))

      assert ids(summaries) == MapSet.new(needing ++ Enum.take(threads, -45), & &1.id)
      assert own(items, "daily")["threads_more"] == 10
    end
  end

  describe "a write is told as a reset, and the picture read after it is right" do
    test "a 21st file on a card: the newest twenty, and files_more of 1", %{
      ctx: ctx,
      actor: actor
    } do
      {_today, ws} = threads!(actor)
      [task] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      posts = for n <- 1..20, do: post!(actor, ws, task.id, [{"f#{n}.md", "f#{n}.md", n}])

      for {post, i} <- Enum.with_index(posts),
          do: dated!(row(post), DateTime.add(an_hour_ago(), i, :second))

      listen(actor, [ws.id, "daily"])
      newest = post!(actor, ws, task.id, [{"f21.md", "f21.md", 21}])

      assert resets() == [ws.id, "daily"]
      items = picture(ctx, ws.id)
      files = of_kind(items, "file")
      assert length(files) == 20
      kept = for {post, n} <- Enum.with_index(posts, 1), n > 1, do: "#{post}/f#{n}.md"
      assert ids(files) == MapSet.new(["#{newest}/f21.md" | kept])
      assert card(items, task.id)["files_more"] == 1
    end

    test "a 201st open card: 200 and open_more of 1; closing one of 201: the one outside comes in",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      cards = put!(actor, ws, for(n <- 1..200, do: %{"title" => "Note #{n}"}))
      spaced!(cards, an_hour_ago())
      listen(actor, [ws.id, "daily"])

      [newest] = put!(actor, ws, [%{"title" => "Note 201"}])
      [oldest, second | _] = cards
      assert resets() == [ws.id, "daily"]
      items = picture(ctx, ws.id)
      sent = ids(of_kind(items, "card"))
      assert MapSet.size(sent) == 200
      assert MapSet.member?(sent, newest.id) and not MapSet.member?(sent, oldest.id)
      assert own(items, ws.id)["open_more"] == 1

      put!(actor, ws, [%{"card" => second.key, "mark" => "done"}])
      assert resets() == [ws.id, "daily"]
      items = picture(ctx, ws.id)
      assert card(items, oldest.id)["stands"] == "open"
      assert card(items, second.id)["stands"] == "done"
      assert own(items, ws.id)["open_more"] == 0
    end

    test "a canvas's change: the card and the thread's summary as changed; a retitle: the summary's new title",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      [task] = put!(actor, ws, [%{"title" => "Old words", "kind" => "task"}])
      listen(actor, [ws.id, "daily"])

      at = fn ->
        card(picture(ctx, "daily"), ws.id)["at"] |> DateTime.from_iso8601() |> elem(1)
      end

      before = at.()

      act!(actor, ws, %{
        "card" => task.id,
        "act" => "change",
        "set" => %{"title" => "New words"},
        "base" => 1
      })

      assert resets() == [ws.id, "daily"]
      assert %{"title" => "New words"} = card(picture(ctx, ws.id), task.id)
      # The canvas's row is the thread's newest activity.
      assert DateTime.after?(at.(), before)

      turn = turn!(actor, ws)
      {:ok, _} = Threads.name_workspace(actor, turn.id, ws.id, %{fence: turn.fence, title: "New"})
      assert Enum.take(resets(), -2) == [ws.id, "daily"]
      assert %{"title" => "New"} = card(picture(ctx, "daily"), ws.id)
      assert %{"title" => "New"} = own(picture(ctx, ws.id), ws.id)
    end

    test "a request written, delivered, answered and stopped: the job as it stands",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      [task] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      listen(actor, [ws.id, "daily"])
      status = fn job -> card(picture(ctx, ws.id), job)["status"] end

      job = request!(actor, ws, "Ada", task.id, "Write the pages")
      assert resets() == [ws.id, "daily"]
      assert status.(job) == "asked"

      deliver!(actor, ws, job, "Ada")
      assert resets() == [ws.id, "daily"]
      assert status.(job) == "at work"
      assert card(picture(ctx, "daily"), ws.id)["at_work"] == ["Ada"]

      answer!(actor, ws, job, "Ada")
      assert ws.id in resets()
      assert status.(job) == "done"

      stopped = request!(actor, ws, "Lin", nil, "Count the pages")
      _ = resets()
      {:ok, _} = TurnStorage.stop_work(actor, ws.id, Map.put(@grant, :error, "stopped"))
      assert ws.id in resets()
      assert status.(stopped) == "stopped"
    end

    test "a job whose member's turn is paused on an unknown outcome reads stopped, on the daily " <>
           "thread too, and at work again once the turn goes on",
         %{ctx: ctx, actor: actor} do
      {today, ws} = threads!(actor)

      for room <- [ws, today] do
        listen(actor, [ws.id, "daily"])
        binding = if room.id == today.id, do: "daily", else: room.id
        job = request!(actor, room, "Ada", nil, "Count the loaves")
        deliver!(actor, room, job, "Ada")
        {:ok, crew} = Threads.crew_thread(actor, room.id, "Ada")
        member = started!(actor, crew, "Ada")
        _ = resets()

        {:ok, step} =
          TurnStorage.put_step(actor, member.id, %{kind: "tool", fence: member.fence})

        {:ok, step} =
          TurnStorage.dispatch_step(actor, step.id, Map.put(@grant, :fence, member.fence))

        {:ok, _} =
          TurnStorage.pause_uncertain(
            actor,
            member.id,
            Map.merge(@grant, %{
              fence: member.fence,
              step_id: step.id,
              generation: step.generation
            })
          )

        assert binding in resets()
        assert %{"status" => "stopped", "ended_at" => nil} = card(picture(ctx, binding), job)
        assert own(picture(ctx, binding), binding)["at_work"] == []

        {:ok, _} = TurnStorage.resume(actor, member.id, Map.put(@grant, :fence, member.fence))
        assert binding in resets()
        assert card(picture(ctx, binding), job)["status"] == "at work"

        # A dead runner's turn, paused by the recovery, says so too.
        {:ok, %{status: "paused"}} = Arca.Test.Room.recovered(actor, member)
        assert binding in resets()
        assert card(picture(ctx, binding), job)["status"] == "stopped"
      end
    end

    test "a thread's state moving, its archive and its deletion: the daily picture as it stands",
         %{ctx: ctx, actor: actor} do
      {today, ws} = threads!(actor)
      _turn = turn!(actor, ws)
      other = workspace!(actor, today, "Other")
      listen(actor, [ws.id, "daily"])

      {:ok, _} = TurnStorage.stop_work(actor, ws.id, Map.put(@grant, :error, "stopped"))
      assert "daily" in resets()
      assert %{"status" => "stopped"} = card(picture(ctx, "daily"), ws.id)

      {:ok, _} = Threads.archive(actor, ws.id)
      assert "daily" in resets()
      refute card(picture(ctx, "daily"), ws.id)

      {:ok, _} = Arca.Test.Deletion.delete(actor, other.id, @grant)
      assert "daily" in resets()
      refute card(picture(ctx, "daily"), other.id)
    end
  end

  describe "a write that names no card is told as a reset, and the picture read after it is right" do
    test "the 51st workspace thread's plain post: its summary among the fifty",
         %{ctx: ctx, actor: actor} do
      today = day!(actor, Date.utc_today())
      [quiet | _] = threads = for n <- 1..51, do: workspace!(actor, today, "Work #{n}")

      for {thread, i} <- Enum.with_index(threads),
          do: active!(thread.id, DateTime.add(an_hour_ago(), i, :second))

      summaries = fn -> picture(ctx, "daily") |> of_kind("thread") |> ids() end
      refute MapSet.member?(summaries.(), quiet.id)
      listen(actor, ["daily"])

      {:ok, _} =
        Threads.append(actor, quiet.id, %{author: actor.user_id, sent_by: "person", content: "hi"})

      assert "daily" in resets()
      assert MapSet.member?(summaries.(), quiet.id)
    end

    test "a workspace thread opened: its summary", %{ctx: ctx, actor: actor} do
      today = day!(actor, Date.utc_today())
      listen(actor, ["daily"])

      ws = opened!(actor, today, "Fresh work")
      assert "daily" in resets()
      assert %{"title" => "Fresh work"} = card(picture(ctx, "daily"), ws.id)
    end

    test "an archived workspace thread taken out by its crew member's work: its summary",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      {:ok, crew} = Threads.crew_thread(actor, ws.id, "Ada")
      _turn = turn!(actor, ws)
      {:ok, _} = TurnStorage.stop_work(actor, ws.id, Map.put(@grant, :error, "stopped"))
      {:ok, _} = Threads.archive(actor, ws.id)
      refute card(picture(ctx, "daily"), ws.id)
      listen(actor, ["daily"])

      {:ok, _} =
        TurnStorage.accept_message(actor, crew.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go on"},
          turn: %{agent: "Ada", requested_by: actor.user_id, origin: :interactive}
        })

      assert "daily" in resets()
      assert card(picture(ctx, "daily"), ws.id)
    end

    test "a finished crew member's thread deleted: its room's job reads no delivered time",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      [task] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      job = request!(actor, ws, "Ada", task.id, "Write the pages")
      deliver!(actor, ws, job, "Ada")
      answer!(actor, ws, job, "Ada")
      assert %{"status" => "done", "delivered_at" => at} = card(picture(ctx, ws.id), job)
      assert is_binary(at)
      {:ok, crew} = Threads.crew_thread(actor, ws.id, "Ada")
      listen(actor, [ws.id])

      {:ok, _} = Arca.Test.Deletion.delete(actor, crew.id, @grant)
      assert ws.id in resets()
      assert %{"delivered_at" => nil} = card(picture(ctx, ws.id), job)
    end

    test "today's daily thread made: yesterday's card reads its dated key", %{
      ctx: ctx,
      actor: actor
    } do
      yesterday = day!(actor, Date.add(Date.utc_today(), -1))
      [old] = put!(actor, yesterday, [%{"title" => "Call the plumber"}])
      assert card(picture(ctx, "daily"), old.id)["card_key"] == old.key
      listen(actor, ["daily"])

      _today = day!(actor, Date.utc_today())
      assert "daily" in resets()

      assert card(picture(ctx, "daily"), old.id)["card_key"] ==
               Date.to_iso8601(yesterday.day) <> "/" <> old.key
    end
  end

  describe "a person's act stored as their post" do
    test "reads in the store's read and the stream's picture as the act it holds",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)

      [q, note] =
        put!(actor, ws, [
          %{"title" => "Ship it?", "asks" => "one", "choices" => ["Yes", "No"]},
          %{"title" => "Old note"}
        ])

      {:ok, %{cards: cards}} = Cards.read(actor, ws.id)
      %{card: %{question: question}, key: key} = Enum.find(cards, &(&1.card.id == q.id))
      %{key: note_key} = Enum.find(cards, &(&1.card.id == note.id))

      Arca.Test.Cards.person_act!(
        actor,
        ws,
        q.id,
        %{
          "act" => "answer",
          "question" => question,
          "picked" => [1],
          "labels" => ["No"],
          "words" => "not yet"
        },
        %{"key" => key, "title" => "Ship it?"},
        "Card #{key} «Ship it?»: chose «No» and wrote «not yet»"
      )

      Arca.Test.Cards.person_act!(
        actor,
        ws,
        note.id,
        %{"act" => "dismiss"},
        %{"key" => note_key, "title" => "Old note"},
        "Card #{note_key} «Old note»: dismissed it"
      )

      {:ok, %{cards: cards}} = Cards.read(actor, ws.id)
      read = Map.new(cards, &{&1.card.id, &1.card})
      assert %{waits: false, answer: %{labels: ["No"], words: "not yet"}} = read[q.id]
      assert %{stands: "dismissed"} = read[note.id]

      assert %{"waits" => false, "answer" => %{"picked" => ["No"], "words" => "not yet"}} =
               card(picture(ctx, ws.id), q.id)

      refute card(picture(ctx, ws.id), note.id)
    end
  end

  describe "a card's counts" do
    test "a group's counts cover a closed card that was not sent", %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)

      [group] = put!(actor, ws, [%{"title" => "Ship the site", "kind" => "group"}])

      tasks =
        put!(
          actor,
          ws,
          for(n <- 1..51, do: %{"title" => "Task #{n}", "kind" => "task", "inside" => group.key})
        )

      put!(actor, ws, for(task <- tasks, do: %{"card" => task.key, "mark" => "done"}))
      items = picture(ctx, ws.id)

      assert length(Enum.filter(of_kind(items, "card"), &(&1["stands"] == "done"))) == 50
      assert own(items, ws.id)["closed_more"] == 1
      assert %{"done" => 51, "of" => 51} = Enum.find(items, &(&1["id"] == group.id))
    end
  end

  describe "a hidden card" do
    test "is not sent; the dismissal that hid it is told as a reset, and after the deletion of its day it is sent again",
         %{ctx: ctx, actor: actor} do
      yesterday = day!(actor, Date.add(Date.utc_today(), -1))
      today = day!(actor, Date.utc_today())

      [group, task] =
        put!(actor, yesterday, [
          %{"as" => "g", "title" => "Errands", "kind" => "group"},
          %{"title" => "Pick up the parcel", "kind" => "task", "inside" => "g"}
        ])

      assert MapSet.subset?(MapSet.new([group.id, task.id]), ids(picture(ctx, "daily")))
      listen(actor, ["daily"])

      act!(actor, today, %{"card" => group.id, "act" => "dismiss"})
      assert "daily" in resets()
      sent = ids(of_kind(picture(ctx, "daily"), "card"))
      refute MapSet.member?(sent, group.id) or MapSet.member?(sent, task.id)

      {:ok, _} = Arca.Test.Deletion.delete(actor, today.id, @grant)
      assert "daily" in resets()
      sent = ids(of_kind(picture(ctx, "daily"), "card"))
      assert MapSet.member?(sent, group.id) and MapSet.member?(sent, task.id)
    end
  end

  describe "the daily opening" do
    test "is handed two days' open cards, a job handed from a daily thread with no card, and no card of a workspace thread",
         %{ctx: ctx, actor: actor} do
      yesterday = day!(actor, Date.add(Date.utc_today(), -1))
      {today, ws} = threads!(actor)
      [old] = put!(actor, yesterday, [%{"title" => "Call the plumber", "kind" => "task"}])
      [new] = put!(actor, today, [%{"title" => "Pay the rent", "kind" => "task"}])
      [work] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      daily_job = request!(actor, today, "Lin", nil, "Pick up the parcel")
      _work_job = request!(actor, ws, "Ada", work.id, "Write the pages")

      items = picture(ctx, "daily")

      assert ids(of_kind(items, "card")) == MapSet.new([old.id, new.id])
      assert [%{"id" => ^daily_job, "card" => nil}] = of_kind(items, "job")
      assert ws.id in Enum.map(of_kind(items, "thread"), & &1["id"])
    end

    test "is handed the cards closed today in the person's zone, and none closed before its midnight",
         %{ctx: ctx, actor: actor} do
      # Fourteen hours ahead of UTC, whose midnight is never the person's.
      :ok = Aqua.put_reading(ctx.instance, ctx.user_id, %{"time_zone" => "Etc/GMT-14"})
      local_today = DateTime.utc_now() |> DateTime.add(14, :hour) |> DateTime.to_date()
      midnight = local_today |> DateTime.new!(~T[00:00:00]) |> DateTime.add(-14, :hour)
      today = day!(actor, local_today)

      [after_midnight, before_midnight] =
        put!(actor, today, [
          %{"title" => "Paid the rent", "kind" => "task", "mark" => "done"},
          %{"title" => "Posted the letter", "kind" => "task", "mark" => "done"}
        ])

      dated!(card_rows(after_midnight.id), DateTime.add(midnight, 1, :second))
      dated!(card_rows(before_midnight.id), DateTime.add(midnight, -1, :second))

      assert picture(ctx, "daily") |> of_kind("card") |> ids() == MapSet.new([after_midnight.id])
    end

    test "names its cards from the thread the person's daily chat writes to today, whichever daily thread wrote last",
         %{ctx: ctx, actor: actor} do
      yesterday = day!(actor, Date.add(Date.utc_today(), -1))
      today = day!(actor, Date.utc_today())
      [new] = put!(actor, today, [%{"title" => "Pay the rent"}])
      [old] = put!(actor, yesterday, [%{"title" => "Call the plumber"}])
      # Yesterday's thread wrote last.
      active!(yesterday.id, DateTime.utc_now())
      active!(today.id, an_hour_ago())

      items = picture(ctx, "daily")
      assert card(items, new.id)["card_key"] == new.key
      assert card(items, old.id)["card_key"] == Date.to_iso8601(yesterday.day) <> "/" <> old.key
    end
  end

  describe "a workspace thread's own item and its summary" do
    test "agree on who is at work behind 21 ended jobs, and on the counts", %{
      ctx: ctx,
      actor: actor
    } do
      {_today, ws} = threads!(actor)
      [task] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      working = request!(actor, ws, "Ada", task.id, "Page one")
      deliver!(actor, ws, working, "Ada")

      ended =
        for n <- 1..21 do
          job = request!(actor, ws, "Lin", task.id, "Page #{n}")
          answer!(actor, ws, job, "Lin")
          job
        end

      for {job, i} <- Enum.with_index([working | ended]),
          do: dated!(row(job), DateTime.add(an_hour_ago(), i, :second))

      own = own(picture(ctx, ws.id), ws.id)
      summary = card(picture(ctx, "daily"), ws.id)
      assert own["at_work"] == ["Ada"]

      assert Map.take(own, ~w(at_work done of status title)) ==
               Map.take(summary, ~w(at_work done of status title))
    end
  end

  describe "a job" do
    test "with no title is sent with none, whatever its request's words", %{
      ctx: ctx,
      actor: actor
    } do
      {_today, ws} = threads!(actor)
      words = String.duplicate("a", 4_097)

      {:ok, %{message: %{id: job}}} =
        TurnStorage.accept_message(actor, ws.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "Ada",
            status: "pending",
            content: words
          },
          request: %{
            member: "Ada",
            task: words,
            options: %{},
            person_id: actor.user_id,
            origin: :interactive
          }
        })

      # `picture/2` holds every item to the declared shape.
      assert %{"title" => nil, "card" => nil} = card(picture(ctx, ws.id), job)
    end
  end

  describe "a shared thread's binding" do
    test "reads its cards through the seat for a member with nothing installed, with no job and no file; the daily binding reads none of them",
         %{ctx: ctx, actor: actor} do
      friend = person!("friend")
      friend_actor = Context.actor(friend.ctx)
      platform = Arca.Test.Actor.platform()

      {:ok, thread} =
        Arca.SharedThreads.create(platform, %{title: "Trip", created_by: friend.user.id})

      {:ok, _} = Arca.SharedThreadMembers.seat(platform, thread.id, actor.user_id, friend.user.id)

      today = day!(friend_actor, Date.utc_today())
      turn = started!(friend_actor, today)

      {:ok, [%{id: id}]} =
        Cards.put(platform, turn.id, %{
          fence: turn.fence,
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          cards: [%{"title" => "Tickets", "kind" => "task"}],
          thread: thread.id,
          athanor_id: friend_actor.athanor_id
        })

      cancel!(friend_actor, turn)

      items = picture(ctx, thread.id)
      assert Enum.sort(Enum.uniq(Enum.map(items, & &1["kind"]))) == ["card", "thread"]
      assert %{"title" => "Tickets", "card_key" => "C1"} = card(items, id)
      assert %{"title" => "Trip", "at_work" => [], "of" => 1} = own(items, thread.id)

      refute Enum.any?(picture(ctx, "daily"), &(&1["id"] == id))
      refute Enum.any?(picture(friend.ctx, "daily"), &(&1["id"] == id))

      stranger = person!("stranger")
      assert {:error, :not_found} = Provider.picture(stranger.ctx, thread.id)
    end

    test "names its thread by the one name the member reads: beside another chat of its title, " <>
           "its people and day",
         %{ctx: ctx, actor: actor} do
      friend = person!("friend")
      platform = Arca.Test.Actor.platform()

      [trip, _other] =
        for _ <- 1..2 do
          {:ok, thread} =
            Arca.SharedThreads.create(platform, %{title: "Trip", created_by: friend.user.id})

          {:ok, _} =
            Arca.SharedThreadMembers.seat(platform, thread.id, actor.user_id, friend.user.id)

          thread
        end

      {:ok, %{name: name}} =
        Sanctum.SharedThreads.get(Arca.Test.SuiteBoot.instance(), actor.user_id, trip.id)

      assert name =~ ~r/^Trip, /
      assert %{"title" => ^name} = own(picture(ctx, trip.id), trip.id)
    end
  end

  describe "a card's revision" do
    # A canvas sends a card's item revision back as a change's base, so an
    # item that carried anything but the stored revision would have every
    # change refused stale.
    test "an item carries the card's stored revision in an own thread, and a change naming it as base lands",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      [%{id: id}] = put!(actor, ws, [%{"title" => "Plan"}])
      item = card(picture(ctx, ws.id), id)

      assert {:ok, %{rows: [_]}} =
               Cards.send(actor, ws.id, %{
                 frame: ws.id,
                 canvas: "t:alice.board:1.2.0",
                 acts: [base_change(id, item["revision"], "Plan 2")],
                 person_id: actor.user_id,
                 origin: :interactive,
                 frame_credential: Arca.Test.Cards.frame!(actor, ws.id, actor.user_id).id
               })

      {:ok, %{cards: [%{card: stored}]}} = Cards.read(actor, ws.id)
      assert %Prima.Card{revision: 2, fields: %{"title" => "Plan 2"}} = stored
      assert item["revision"] == 1
      assert card(picture(ctx, ws.id), id)["revision"] == stored.revision
    end

    test "an item carries the card's stored revision in a shared thread, and a member's change naming it as base lands",
         %{ctx: ctx, actor: actor} do
      friend = person!("friend")
      friend_actor = Context.actor(friend.ctx)
      platform = Arca.Test.Actor.platform()

      {:ok, thread} =
        Arca.SharedThreads.create(platform, %{title: "Trip", created_by: friend.user.id})

      {:ok, _} = Arca.SharedThreadMembers.seat(platform, thread.id, actor.user_id, friend.user.id)
      turn = started!(friend_actor, day!(friend_actor, Date.utc_today()))

      {:ok, [%{id: id}]} =
        Cards.put(platform, turn.id, %{
          fence: turn.fence,
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          cards: [%{"title" => "Tickets"}],
          thread: thread.id,
          athanor_id: friend_actor.athanor_id
        })

      cancel!(friend_actor, turn)
      item = card(picture(ctx, thread.id), id)

      # A frame is minted only for the page its thread names.
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [
            page_ref: "t:alice.board:1.2.0",
            page_digest: "sha256:" <> String.duplicate("a", 64),
            page_by: friend.user.id
          ]
        )

      {:ok, credential} =
        Arca.FrameCredentials.mint(actor, %{
          user_id: actor.user_id,
          publisher: "alice",
          name: "board",
          version: "1.2.0",
          version_digest: "sha256:" <> String.duplicate("a", 64),
          frame_id: "frm_#{System.unique_integer([:positive])}",
          source_kind: "session",
          source_id: "c2Vzc2lvbi1oYXNo",
          deadline: DateTime.add(DateTime.utc_now(), 600, :second),
          thread: thread.id
        })

      assert {:ok, %{rows: [_]}} =
               Cards.send(platform, thread.id, %{
                 frame: thread.id,
                 canvas: "t:alice.board:1.2.0",
                 acts: [base_change(id, item["revision"], "Tickets booked")],
                 person_id: actor.user_id,
                 origin: :interactive,
                 frame_credential: credential.id
               })

      {:ok, %{cards: [%{card: stored}]}} = Cards.read(platform, thread.id, user: actor.user_id)
      assert %Prima.Card{revision: 2, fields: %{"title" => "Tickets booked"}} = stored
      assert item["revision"] == 1
      assert card(picture(ctx, thread.id), id)["revision"] == stored.revision
    end
  end

  defp base_change(id, base, title),
    do: %{"card" => id, "act" => "change", "set" => %{"title" => title}, "base" => base}

  describe "a card's params" do
    test "are handed whole, null for a card that has none, and the shape admits any value there",
         %{ctx: ctx, actor: actor} do
      {_today, ws} = threads!(actor)
      {:ok, {Provider, stream}} = Sanctum.Catalog.lookup_stream(@stream)
      values = [[1, "two", %{"three" => nil}], 0.75, %{"a" => %{"b" => [1.5, true]}}, "plain"]

      cards =
        put!(
          actor,
          ws,
          [%{"title" => "None"} | for(v <- values, do: %{"title" => "Some", "params" => v})]
        )

      items = picture(ctx, ws.id)

      for {card, want} <- Enum.zip(cards, [nil | values]),
          do: assert(Enum.find(items, &(&1["id"] == card.id))["params"] == want)

      for value <- values,
          do:
            assert(
              :ok =
                Shape.check(stream.shape, %{
                  "id" => "x",
                  "kind" => "card",
                  "revision" => 1,
                  "at" => "2026-12-05T10:00:00Z",
                  "params" => value
                })
            )
    end
  end

  defp drawn(items),
    do:
      items
      |> Enum.filter(&(&1["kind"] == "card"))
      |> Enum.sort_by(& &1["order"])
      |> Enum.map(& &1["id"])

  # The vector, its day `today`: the vector's day and the day before it
  # replaced in one pass, so neither replacement reads the other's.
  defp vector(today) do
    days = %{
      Date.to_iso8601(@vector_day) => Date.to_iso8601(today),
      Date.to_iso8601(Date.add(@vector_day, -1)) => Date.to_iso8601(Date.add(today, -1))
    }

    @vector
    |> File.read!()
    |> String.replace(Map.keys(days), &Map.fetch!(days, &1))
    |> Jason.decode!()
  end

  # An item as the vector names it: each id, question and file the rows
  # made replaced by the vector's, within a file's id and a key too.
  defp named(value, names) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, named(v, names)} end)

  defp named(value, names) when is_list(value), do: Enum.map(value, &named(&1, names))

  # A time, as the vector spells it: to the second, the instant the same.
  defp named(<<_::binary-size(19), ".", _::binary>> = value, names) do
    case DateTime.from_iso8601(value) do
      {:ok, at, 0} -> at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _other -> named_text(value, names)
    end
  end

  defp named(value, names) when is_binary(value), do: named_text(value, names)
  defp named(value, _names), do: value

  defp named_text(value, names) do
    Map.get_lazy(names, value, fn ->
      value
      |> String.split(~r{(/)}, include_captures: true)
      |> Enum.map_join(&Map.get(names, &1, &1))
    end)
  end

  # The vector's rows, written as their owners write them, then dated and
  # numbered as the vector states: one athanor holding the workspace
  # thread "Move the blog" and the daily threads of `day` and the day
  # before.
  defp vector_rows!(actor, vector, day) do
    t = fn iso ->
      {:ok, at, 0} = DateTime.from_iso8601(iso)
      at
    end

    [ws_own | ws_items] = vector["bindings"]["workspace"]["picture"]
    [daily_own | daily_items] = vector["bindings"]["daily"]["picture"]
    of_kind = fn items, kind -> Enum.filter(items, &(&1["kind"] == kind)) end
    w = Map.new(of_kind.(ws_items, "card"), &{&1["card_key"], &1})
    d = Map.new(of_kind.(daily_items, "card"), &{&1["card_key"], &1})
    yesterday_key = Date.to_iso8601(Date.add(day, -1)) <> "/C3"

    yesterday = day!(actor, Date.add(day, -1))
    today = day!(actor, day)
    ws = workspace!(actor, today, "Move the blog")

    # The workspace thread's seven cards, then the rows that change three.
    [c1, c2, c3 | _] =
      ws_cards =
      put!(actor, ws, [
        %{"as" => "g", "title" => w["C1"]["title"], "kind" => "group", "text" => w["C1"]["text"]},
        %{
          "as" => "w",
          "title" => w["C2"]["title"],
          "kind" => "task",
          "inside" => "g",
          "text" => w["C2"]["text"]
        },
        %{
          "title" => w["C3"]["title"],
          "kind" => "task",
          "inside" => "g",
          "after" => ["w"],
          "params" => w["C3"]["params"]
        },
        %{
          "title" => w["C4"]["title"],
          "kind" => "question",
          "text" => w["C4"]["text"],
          "asks" => "one",
          "choices" => w["C4"]["choices"]
        },
        %{
          "title" => w["C5"]["title"],
          "kind" => "question",
          "asks" => "many",
          "choices" => w["C5"]["choices"]
        },
        %{"title" => w["C6"]["title"], "kind" => "note", "text" => w["C6"]["text"]},
        %{"title" => w["C7"]["title"], "kind" => "habit", "params" => w["C7"]["params"]}
      ])

    put!(actor, ws, [
      %{"card" => c1.key, "params" => w["C1"]["params"]},
      %{"card" => c2.key, "params" => w["C2"]["params"]},
      %{"card" => c3.key, "mark" => "done"}
    ])

    [ada_v, lin_v] = of_kind.(ws_items, "job")
    ada = request!(actor, ws, "Ada", c2.id, ada_v["title"])
    ada_delivered = deliver!(actor, ws, ada, "Ada")
    lin = request!(actor, ws, "Lin", nil, lin_v["title"])
    lin_delivered = deliver!(actor, ws, lin, "Lin")
    lin_answered = answer!(actor, ws, lin, "Lin")

    posts =
      for f <- of_kind.(ws_items, "file"),
          do: {f, post!(actor, ws, c2.id, [{f["stored_name"], f["name"], f["size"]}])}

    for {card, n} <- Enum.with_index(ws_cards, 1) do
      dated!(card_rows(card.id), t.(w["C#{n}"]["made_at"]))
      dated!(edits(card.id), t.(w["C#{n}"]["at"]))
    end

    for {id, at} <- [
          {ada, ada_v["asked_at"]},
          {ada_delivered, ada_v["delivered_at"]},
          {lin, lin_v["asked_at"]},
          {lin_delivered, lin_v["delivered_at"]},
          {lin_answered, lin_v["ended_at"]}
        ],
        do: dated!(row(id), t.(at))

    Arca.Repo.update_all(row(lin), set: [resolved_at: t.(lin_v["ended_at"])])
    for {f, post} <- posts, do: dated!(row(post), t.(f["at"]))
    numbered!(ws.id, Enum.with_index(ws_cards, fn c, i -> {i + 1, c.id} end))
    active!(ws.id, t.(ws_own["at"]))

    # Today's two hundred cards; yesterday's open task, and the thirty
    # older cards of yesterday's that the window leaves out.
    notes = for n <- 5..200, do: %{"title" => d["C#{n}"]["title"], "kind" => "note"}

    [_d1, d2, d3, d4 | _notes] =
      today_cards =
      put!(actor, today, [
        %{
          "title" => d["C1"]["title"],
          "kind" => "question",
          "asks" => "one",
          "choices" => d["C1"]["choices"]
        },
        %{"as" => "e", "title" => d["C2"]["title"], "kind" => "group"},
        %{"as" => "p", "title" => d["C3"]["title"], "kind" => "task", "inside" => "e"},
        %{"title" => d["C4"]["title"], "kind" => "task", "inside" => "e", "after" => ["p"]}
        | notes
      ])

    put!(actor, today, [%{"card" => d4.key, "mark" => "done"}])

    # Rows that change the group and the task and leave their words as they were.
    put!(actor, today, [
      %{"card" => d2.key, "title" => d["C2"]["title"]},
      %{"card" => d3.key, "title" => d["C3"]["title"]}
    ])

    [parcel_v] = of_kind.(daily_items, "job")
    parcel = request!(actor, today, "Lin", d3.id, parcel_v["title"])
    parcel_delivered = deliver!(actor, today, parcel, "Lin")

    [plumber | older] =
      put!(actor, yesterday, [
        %{"title" => d[yesterday_key]["title"], "kind" => "task"}
        | for(n <- 1..30, do: %{"title" => "Older #{n}", "kind" => "note"})
      ])

    for {card, n} <- Enum.with_index(today_cards, 1) do
      dated!(card_rows(card.id), t.(d["C#{n}"]["made_at"]))
      dated!(edits(card.id), t.(d["C#{n}"]["at"]))
    end

    dated!(card_rows(plumber.id), t.(d[yesterday_key]["made_at"]))
    # The older cards, a minute apart from eight hours before the plumber's.
    first_older = DateTime.add(t.(d[yesterday_key]["made_at"]), -8, :hour)

    for {card, i} <- Enum.with_index(older),
        do: dated!(card_rows(card.id), DateTime.add(first_older, i * 60))

    dated!(row(parcel), t.(parcel_v["asked_at"]))
    dated!(row(parcel_delivered), t.(parcel_v["delivered_at"]))
    numbered!(today.id, Enum.with_index(today_cards, fn c, i -> {i + 1, c.id} end))
    numbered!(yesterday.id, Enum.with_index([plumber | older], fn c, i -> {i + 3, c.id} end))
    active!(today.id, t.(daily_own["at"]))
    active!(yesterday.id, t.(d[yesterday_key]["at"]))

    # The questions' identities digest the rows' own ids.
    {:ok, %{cards: ws_read}} = Cards.read(actor, ws.id, per_card: 0)
    {:ok, %{cards: today_read}} = Cards.read(actor, today.id, per_card: 0)

    questions =
      for {read, by_key} <- [{ws_read, w}, {today_read, d}],
          %{key: key, card: card} <- read,
          by_key[key]["question"],
          do: {card.question, by_key[key]["question"]}

    ids =
      Enum.zip(Enum.map(ws_cards, & &1.id), Enum.map(1..7, &w["C#{&1}"]["id"])) ++
        Enum.zip(Enum.map(today_cards, & &1.id), Enum.map(1..200, &d["C#{&1}"]["id"])) ++
        [
          {plumber.id, d[yesterday_key]["id"]},
          {ws.id, ws_own["id"]},
          {ada, ada_v["id"]},
          {lin, lin_v["id"]},
          {parcel, parcel_v["id"]}
        ] ++ for({f, post} <- posts, do: {post, f["post"]})

    # Each card's stored revision, which its item carries.
    revisions =
      for thread <- [ws, today, yesterday],
          {:ok, %{cards: read}} = Cards.read(actor, thread.id, per_card: 0),
          %{card: card} <- read,
          into: %{},
          do: {card.id, card.revision}

    %{workspace: ws, names: Map.new(ids ++ questions), revisions: revisions}
  end
end
