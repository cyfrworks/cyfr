# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.CardsTest do
  @moduledoc """
  The stream `cards.changes` (`Cyfr.Providers.Cards`): a thread's cards,
  first as the refresh answers them and then as the bridge sends each
  write's change on its binding's topic, read against the vector
  `tests/fixtures/cards_stream.json` and against each window and each
  write the stream sends for.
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
        authenticated: true
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(instance, session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback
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
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: title,
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          content: title,
          payload: %{"ask" => title}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: title, payload: %{}},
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

  # The person's act on a card, their post in `thread`.
  defp act!(actor, thread, act) do
    {:ok, _} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: actor.user_id,
          sent_by: "person",
          content: "an act",
          client_id: "c-#{System.unique_integer([:positive])}"
        },
        card: act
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

  # One process a binding's topic, which hands on what it hears tagged
  # with the binding. The bridge sends in the writing process, so what a
  # write sent is in each listener's mailbox ahead of any later message
  # from the test.
  defp listen(actor, subject) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok = Bus.subscribe(actor, Bus.cards(actor, subject))
        send(test, {:listening, self()})
        hand_on(test, subject)
      end)

    assert_receive {:listening, ^pid}
    pid
  end

  defp hand_on(test, subject) do
    receive do
      %Bus.Cards{} = payload ->
        send(test, {:heard, subject, payload})
        hand_on(test, subject)

      {:flush, ref} ->
        send(test, {:flushed, ref})
        hand_on(test, subject)
    end
  end

  # What each binding heard since the last call, in the order sent.
  defp heard(listeners) do
    for pid <- listeners do
      ref = make_ref()
      send(pid, {:flush, ref})
      assert_receive {:flushed, ^ref}
    end

    collect([])
  end

  defp collect(acc) do
    receive do
      {:heard, subject, payload} -> collect([{subject, payload} | acc])
    after
      0 -> Enum.reverse(acc)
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
               {"id", "removed", ["reset"], 900}

      assert {:ok, stream.shape} == Shape.validate(stream.shape)
      assert Enum.sort(Map.keys(stream.shape["fields"])) == Enum.sort(stream.projection)
      assert Enum.sort(stream.shape["required"]) == ~w(at id kind revision)
      assert stream.shape["fields"]["kind"]["values"] == ~w(card job file thread removed reset)
      assert {Provider, :picture} = stream.refresh
      assert {:ok, {Provider, ^stream}} = Sanctum.Catalog.lookup_stream(@stream)
    end
  end

  # ---------------------------------------------------------------------------
  # The vector
  # ---------------------------------------------------------------------------

  describe "the vector" do
    test "its pictures and changes are what the provider answers for the same rows",
         %{ctx: ctx, actor: actor} do
      day = Date.utc_today()
      vector = vector(day)
      [stream] = Provider.streams()
      assert vector["stream"] == stream.name

      assert vector["envelope"] == %{
               "key" => stream.key,
               "removal" => stream.removal,
               "reread" => stream.reread,
               "stale_after" => stream.stale_after
             }

      rows = vector_rows!(actor, vector, day)
      ws = rows.workspace

      for {binding, subject} <- [{"workspace", ws.id}, {"daily", "daily"}] do
        expected = vector["bindings"][binding]
        items = picture(ctx, subject)

        # A picture's item carries its own time, and that time is its revision.
        for item <- items do
          {:ok, at, 0} = DateTime.from_iso8601(item["at"])
          assert item["revision"] == Prima.Provider.Stream.revision(at), inspect(item)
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

      [answer, file, dismissal, retitle] = vector["bindings"]["workspace"]["changes"]
      [summary_answer, summary_retitle, reset] = vector["bindings"]["daily"]["changes"]

      threads = [ws, rows.today]

      told =
        written!(actor, threads, answer, fn ->
          act!(actor, ws, %{"card" => rows.c4, "act" => "answer", "press" => rows.fly})
        end)

      first = sent(told, rows, %{"workspace" => answer, "daily" => summary_answer})

      told = written!(actor, threads, file, fn -> post!(actor, ws, rows.c2, [rows.newest]) end)
      [newest] = for {_, %{kind: :file, post: post}} <- told, do: post
      rows = %{rows | names: Map.put(rows.names, newest, rows.newest_post)}
      second = sent(told, rows, %{"workspace" => file})

      told =
        written!(actor, threads, dismissal, fn ->
          act!(actor, ws, %{"card" => rows.c7, "act" => "dismiss"})
        end)

      third = sent(told, rows, %{"workspace" => dismissal})

      turn = turn!(actor, ws)

      told =
        written!(actor, threads, retitle, fn ->
          {:ok, _} =
            Threads.name_workspace(actor, turn.id, ws.id, %{
              fence: turn.fence,
              title: "Move the blog to Fly"
            })
        end)

      fourth = sent(told, rows, %{"workspace" => retitle, "daily" => summary_retitle})
      cancel!(actor, turn)

      told =
        written!(actor, threads, reset, fn ->
          {:ok, _} = Threads.delete(actor, rows.today.id, @grant)
        end)

      fifth = sent(told, rows, %{"daily" => reset})

      # Revisions rise in publication order across both bindings.
      for [earlier, later] <-
            Enum.chunk_every([first, second, third, fourth, fifth], 2, 1, :discard),
          do: assert(Enum.max(earlier) < Enum.min(later))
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

  # What one binding heard, as a canvas reads it: `{kind, id}` in order.
  defp told(heard, subject),
    do: for({^subject, payload} <- heard, do: read_as(payload))

  defp kinds(items), do: Enum.map(items, &{&1["kind"], &1["id"]})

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

  describe "an item leaving a window" do
    test "a 201st open card sends the card, removed for the one displaced and open_more of 1; closing one of 201 sends the one outside",
         %{actor: actor} do
      {_today, ws} = threads!(actor)
      cards = put!(actor, ws, for(n <- 1..200, do: %{"title" => "Note #{n}"}))
      spaced!(cards, an_hour_ago())
      listeners = [listen(actor, ws.id)]
      _ = heard(listeners)

      [newest] = put!(actor, ws, [%{"title" => "Note 201"}])
      [oldest | _] = cards
      told = told(heard(listeners), ws.id)

      assert {"card", newest.id} in kinds(told)
      assert {"removed", oldest.id} in kinds(told)
      assert own(told, ws.id)["open_more"] == 1

      # Closing one inside the window lets the one outside back in.
      [_, second | _] = cards
      put!(actor, ws, [%{"card" => second.key, "mark" => "done"}])
      told = told(heard(listeners), ws.id)

      assert {"card", oldest.id} in kinds(told)
      assert Enum.find(told, &(&1["id"] == second.id))["stands"] == "done"
      assert own(told, ws.id)["open_more"] == 0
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
    test "is not sent; the dismissal that hid it sends removed for it, and the deletion of its day sends reset, after which it is sent again",
         %{ctx: ctx, actor: actor} do
      yesterday = day!(actor, Date.add(Date.utc_today(), -1))
      today = day!(actor, Date.utc_today())

      [group, task] =
        put!(actor, yesterday, [
          %{"as" => "g", "title" => "Errands", "kind" => "group"},
          %{"title" => "Pick up the parcel", "kind" => "task", "inside" => "g"}
        ])

      assert MapSet.subset?(
               MapSet.new([group.id, task.id]),
               ids(picture(ctx, "daily"))
             )

      listeners = [listen(actor, "daily")]
      _ = heard(listeners)

      act!(actor, today, %{"card" => group.id, "act" => "dismiss"})
      told = told(heard(listeners), "daily")

      assert {"removed", group.id} in kinds(told)
      assert {"removed", task.id} in kinds(told)
      sent = ids(of_kind(picture(ctx, "daily"), "card"))
      refute MapSet.member?(sent, group.id) or MapSet.member?(sent, task.id)

      {:ok, _} = Threads.delete(actor, today.id, @grant)
      assert [{"reset", "daily"}] = kinds(told(heard(listeners), "daily"))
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
  end

  describe "each write" do
    test "a card row sends the card, each card whose counts moved, its own item, and to the daily binding the thread's summary",
         %{actor: actor} do
      {_today, ws} = threads!(actor)
      [group] = put!(actor, ws, [%{"title" => "Ship the site", "kind" => "group"}])
      listeners = [listen(actor, ws.id), listen(actor, "daily")]
      _ = heard(listeners)

      [task] = put!(actor, ws, [%{"title" => "Write", "kind" => "task", "inside" => group.key}])
      heard = heard(listeners)
      told = told(heard, ws.id)

      assert {"card", task.id} in kinds(told)
      assert %{"done" => 0, "of" => 1} = Enum.find(told, &(&1["id"] == group.id))
      assert own(told, ws.id)["of"] == 1
      assert [%{"id" => id, "of" => 1}] = told(heard, "daily")
      assert id == ws.id
    end

    test "a person's change sends the card and the thread's summary", %{actor: actor} do
      {_today, ws} = threads!(actor)
      [card] = put!(actor, ws, [%{"title" => "Old words", "kind" => "task"}])
      listeners = [listen(actor, ws.id), listen(actor, "daily")]
      _ = heard(listeners)

      act!(actor, ws, %{"card" => card.id, "act" => "change", "set" => %{"title" => "New words"}})
      heard = heard(listeners)

      assert [{"card", card.id}, {"thread", ws.id}] == kinds(told(heard, ws.id))
      assert Enum.find(told(heard, ws.id), &(&1["id"] == card.id))["title"] == "New words"
      assert [{"thread", ws.id}] == kinds(told(heard, "daily"))
    end

    test "a request written, delivered, answered and stopped each sends the job", %{actor: actor} do
      {_today, ws} = threads!(actor)
      [card] = put!(actor, ws, [%{"title" => "Write the pages", "kind" => "task"}])
      listeners = [listen(actor, ws.id), listen(actor, "daily")]
      _ = heard(listeners)

      job = request!(actor, ws, "Ada", card.id, "Write the pages")
      assert %{"status" => "asked"} = Enum.find(told(heard(listeners), ws.id), &(&1["id"] == job))

      deliver!(actor, ws, job, "Ada")

      assert %{"status" => "at work"} =
               Enum.find(told(heard(listeners), ws.id), &(&1["id"] == job))

      answer!(actor, ws, job, "Ada")
      assert %{"status" => "done"} = Enum.find(told(heard(listeners), ws.id), &(&1["id"] == job))

      stopped = request!(actor, ws, "Lin", nil, "Count the pages")
      _ = heard(listeners)
      {:ok, _} = TurnStorage.stop_work(actor, ws.id, Map.put(@grant, :error, "stopped"))
      told = told(heard(listeners), ws.id)

      assert %{"status" => "stopped"} = Enum.find(told, &(&1["id"] == stopped))
    end

    test "a thread's state moving sends its summary; its archive and its deletion send removed for it",
         %{actor: actor} do
      {_today, ws} = threads!(actor)
      # A turn at work, which the person stops.
      _turn = turn!(actor, ws)
      listeners = [listen(actor, ws.id), listen(actor, "daily")]
      _ = heard(listeners)

      {:ok, _} = TurnStorage.stop_work(actor, ws.id, Map.put(@grant, :error, "stopped"))
      heard = heard(listeners)
      assert [%{"id" => id, "status" => "stopped"}] = told(heard, "daily")
      assert id == ws.id

      {:ok, _} = Threads.archive(actor, ws.id)
      assert [{"removed", ws.id}] == kinds(told(heard(listeners), "daily"))

      other = workspace!(actor, day!(actor, Date.utc_today()), "Other")
      _ = heard(listeners)
      {:ok, _} = Threads.delete(actor, other.id, @grant)
      assert [{"removed", other.id}] == kinds(told(heard(listeners), "daily"))
    end
  end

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

  # The vector, its day `today`.
  defp vector(today) do
    @vector
    |> File.read!()
    |> String.replace(
      Date.to_iso8601(Date.add(@vector_day, -1)),
      Date.to_iso8601(Date.add(today, -1))
    )
    |> String.replace(Date.to_iso8601(@vector_day), Date.to_iso8601(today))
    |> Jason.decode!()
  end

  # What a write of the vector's `change` sends, read as the bridge reads
  # it but with the rows it wrote in `threads` dated at the change's time
  # first: each card event the write told, and the summary of a thread
  # named, in order, read by the provider (`Provider.changes/2`) into the
  # payloads its bindings would hear.
  defp written!(actor, threads, change, write) do
    marks = Map.new(threads, &{&1.id, max_seq(&1.id)})
    ref = make_ref()
    handler = {__MODULE__, ref}

    :ok =
      :telemetry.attach_many(
        handler,
        [[:cyfr, :arca, :card, :changed], [:cyfr, :arca, :thread, :named]],
        &__MODULE__.forward/4,
        {self(), ref}
      )

    try do
      write.()
    after
      :telemetry.detach(handler)
    end

    {:ok, at, 0} = DateTime.from_iso8601(hd(change["items"])["at"])

    for {thread_id, mark} <- marks,
        do: dated!(from(m in Message, where: m.thread_id == ^thread_id and m.seq > ^mark), at)

    for announced <- announcements(ref),
        {:ok, sends} = Provider.changes(actor, announced),
        {subject, items} <- sends,
        item <- items,
        do: {subject, Cyfr.Bus.Cards.new(actor, item.kind, Map.delete(item, :kind))}
  end

  @doc false
  def forward([:cyfr, :arca, :thread, :named], _measurements, %{thread_id: id}, {test, ref}),
    do: send(test, {ref, %{thread_id: id, summary: true}})

  def forward(_card_changed, _measurements, metadata, {test, ref}),
    do: send(test, {ref, metadata})

  defp announcements(ref) do
    receive do
      {^ref, announced} -> [announced | announcements(ref)]
    after
      0 -> []
    end
  end

  defp max_seq(thread_id),
    do:
      Arca.Repo.one(from(m in Message, where: m.thread_id == ^thread_id, select: max(m.seq))) || 0

  # What one write sent on each binding, against the vector's change: the
  # same items in the same order once named as the vector names them, any
  # field the vector's item lacks null, revisions rising, and an item sent
  # on two bindings under one revision. Answers the write's revisions.
  defp sent(heard, rows, expected) do
    by_binding =
      Enum.group_by(heard, fn {subject, _} ->
        if subject == "daily", do: "daily", else: "workspace"
      end)

    assert Enum.sort(Map.keys(by_binding)) == Enum.sort(Map.keys(expected))

    for {binding, %{"items" => items}} <- expected do
      got = for {_, payload} <- by_binding[binding], do: payload |> read_as() |> named(rows.names)
      revisions = Enum.map(got, & &1["revision"])
      assert revisions == Enum.sort(Enum.uniq(revisions)), "#{binding}: #{inspect(revisions)}"

      assert Enum.map(got, &{&1["kind"], &1["id"]}) == Enum.map(items, &{&1["kind"], &1["id"]}),
             binding

      for {item, want} <- Enum.zip(got, items) do
        want = timeless(want)
        assert Map.take(timeless(item), Map.keys(want)) == want, binding

        assert item
               |> Map.drop(Map.keys(want) ++ ~w(revision at answer))
               |> Map.values()
               |> Enum.all?(&is_nil/1)
      end
    end

    shared =
      heard
      |> Enum.group_by(fn {_, p} -> {p.kind, p.id} end, fn {_, p} -> p.revision end)
      |> Map.values()

    assert Enum.all?(shared, &(length(Enum.uniq(&1)) == 1))
    for {_, payload} <- heard, do: payload.revision
  end

  defp timeless(item) do
    item
    |> Map.drop(~w(revision at))
    |> Map.update("answer", nil, &(&1 && Map.delete(&1, "at")))
    |> then(&if(Map.has_key?(item, "answer"), do: &1, else: Map.delete(&1, "answer")))
  end

  # An item as the vector names it: each id, question and file the rows
  # made replaced by the vector's, within a press value and a key too.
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
      |> String.split(~r{([/:])}, include_captures: true)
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
    [c1, c2, c3, c4, _c5, _c6, c7] =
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

    c4_question = Enum.find_value(ws_read, &(&1.key == "C4" && &1.card.question))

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

    [newest | _] = Enum.at(vector["bindings"]["workspace"]["changes"], 1)["items"]

    %{
      workspace: ws,
      today: today,
      c2: c2.id,
      c4: c4.id,
      c7: c7.id,
      fly: Prima.Card.press(c4.id, c4_question, 1),
      newest: {newest["stored_name"], newest["name"], newest["size"]},
      newest_post: newest["post"],
      names: Map.new(ids ++ questions)
    }
  end
end
