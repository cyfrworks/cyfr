# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.StreamsTest do
  @moduledoc """
  The assistant's two canvas streams. `threads.changes` is one person's
  list of threads, on that person's own topic: their athanor's daily and
  workspace threads and the active shared threads they sit in, first as
  the refresh reads them and then each change, each with how many of its
  posts are unread to the person. `activity.changes` is the
  athanor's crew at work: every member's open job first, then each start
  and end. Every refresh item and live payload is checked as a canvas
  reads it: projected, passed through JSON and held to the declared
  shape, and none carries a message, a task's text, a person's id or an
  address.
  """

  # The telemetry bridge, which announces a shared thread's change, is
  # attached for the whole node; the cases subscribe to topics of the
  # athanors they made and assert on what those carry. Every announcement,
  # the bridge's included, is published by the process that made the
  # change, so a refute after that call returns needs no wait.
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Aqua.Crew.Activity
  alias Aqua.Providers.Thread, as: Provider
  alias Aqua.{Tape, ThreadList}
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.{CrewActivity, SharedThreadChanged, ThreadListed}
  alias Cyfr.Test.ShareFixtures
  alias Prima.Canvas.Shape
  alias Sanctum.SharedThreads

  @task "TASK-TEXT-5e0b"
  @said "SAID-IN-ROOM-91c2"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "aqua_streams_#{System.unique_integer([:positive])}")
    # The restore is registered before the change.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    {:ok, ada: ShareFixtures.person!("Ada"), bob: ShareFixtures.person!("Bob")}
  end

  describe "the declarations" do
    test "the provider declares the two streams, each shaped and refreshed", %{ada: ada} do
      assert Enum.map(Provider.streams(), & &1.name) == ["threads.changes", "activity.changes"]

      for stream <- Provider.streams() do
        assert Prima.Provider.Stream.valid?(stream), stream.name
        assert stream.deadline_bound == 86_400
        assert stream.filter == nil
        assert {:ok, stream.shape} == Shape.validate(stream.shape)
        assert Enum.sort(Map.keys(stream.shape["fields"])) == Enum.sort(stream.projection)
        assert Enum.sort(stream.shape["required"]) == Enum.sort(stream.projection)
        {module, function} = stream.refresh
        assert Code.ensure_loaded?(module) and function_exported?(module, function, 2)
        assert {:ok, {Provider, ^stream}} = Sanctum.Catalog.lookup_stream(stream.name)
      end

      [threads, activity] = Provider.streams()

      assert {threads.topic, threads.bind} == {:threads, :holder}
      assert threads.refresh == {ThreadList, :listed}

      assert threads.projection ==
               ~w(kind id title tags people last_activity waits_on_you unread archived revision at)

      assert {threads.key, threads.removal, threads.reread, threads.stale_after} ==
               {"id", "removed", [], 900}

      assert threads.shape["fields"]["kind"]["values"] ==
               ["daily", "workspace", "shared", "removed"]

      assert Prima.Provider.Stream.admits?(threads, ada.user.id)
      refute Prima.Provider.Stream.admits?(threads, nil)

      # A removal carries its kind and id alone.
      for field <- ~w(title tags people last_activity waits_on_you unread archived),
          do: assert(threads.shape["fields"][field]["nullable"], field)

      assert threads.shape["fields"]["unread"] == %{"type" => "integer", "nullable" => true}

      assert {activity.topic, activity.subject, activity.bind} == {:crew_activity, nil, nil}
      assert activity.refresh == {Activity, :open}
      assert activity.projection == ~w(kind id member asked_by title since status revision at)

      # A job leaves the open list as it ends.
      assert {activity.key, activity.removal, activity.reread, activity.stale_after} ==
               {"id", "ended", [], 900}

      assert activity.shape["fields"]["title"] == %{
               "type" => "string",
               "max" => 64,
               "nullable" => true
             }

      assert activity.shape["fields"]["kind"]["values"] == ["started", "ended"]
      assert activity.shape["fields"]["status"]["values"] == Prima.TurnState.statuses()
    end
  end

  describe "a person's own threads" do
    test "today's thread, a post in it and its delete each reach the person's list", %{
      ada: ada
    } do
      listen(ada)

      {:ok, %{id: id, day: day}} = call(ada.ctx, %{"action" => "today"})
      title = Calendar.strftime(day, "%a %-d %b %Y")

      assert %{
               "kind" => "daily",
               "id" => ^id,
               "title" => ^title,
               "people" => ["Ada"],
               "waits_on_you" => false,
               "unread" => 0,
               "last_activity" => made
             } = heard(ada, id)

      # The person's own line moves the thread and is no post unread to them.
      {:ok, _} = say(ada, id, "Ship the plan\n" <> @said)
      assert %{"title" => ^title, "unread" => 0, "last_activity" => moved} = said = heard(ada, id)
      assert later_or_same?(moved, made)
      refute inspect(said) =~ @said

      {:ok, %{deleted: [_]}} = delete!(ada.ctx, id)
      assert_receive %ThreadListed{kind: :removed, id: ^id} = removed

      assert read_as(removed) == %{
               "kind" => "removed",
               "id" => id,
               "title" => nil,
               "tags" => nil,
               "people" => nil,
               "last_activity" => nil,
               "waits_on_you" => nil,
               "unread" => nil,
               "archived" => nil
             }

      # A later announcement reads the thread gone and says nothing.
      assert :ok = ThreadList.changed(ada.ctx, id)
      refute_received %ThreadListed{}
    end

    test "what the person did not send is unread until their mark moves past it, told to them alone",
         %{ada: ada, bob: bob} do
      {:ok, room} = Arca.Test.Days.thread(ada.actor)
      id = room.id
      listen(ada)
      listen(bob)

      {:ok, %{message: reply}} = post(ada, id, Prima.Author.agent(), "aqua", "Here is the plan.")
      assert %{"kind" => "daily", "unread" => 1} = heard(ada, id)

      # A schedule's line is written in the server's voice for the person.
      {:ok, %{message: line}} = post(ada, id, Prima.Author.system(), "person", "Morning summary")
      assert %{"unread" => 2} = heard(ada, id)

      assert :ok = Aqua.mark_read(ada.ctx, id, reply.seq)
      assert %{"unread" => 1} = heard(ada, id)

      # A mark that would move back stands, and is told as it stands.
      assert :ok = Aqua.mark_read(ada.ctx, id, 0)
      assert %{"unread" => 1} = heard(ada, id)

      assert :ok = Aqua.mark_read(ada.ctx, id, line.seq)
      assert %{"unread" => 0} = read = heard(ada, id)

      text = inspect(read)
      for secret <- [@said, ada.user.id, ada.user.email], do: refute(text =~ secret)

      bobs_athanor = bob.athanor.id
      refute_receive %ThreadListed{athanor_id: ^bobs_athanor}, 200

      # Another person's mark moves nothing of hers.
      assert {:error, :not_found} = Aqua.mark_read(bob.ctx, id, line.seq)
      refute_received %ThreadListed{}
    end

    test "a workspace thread waits on its person once a card of it asks them, stopped or " <>
           "not, and no longer once its canvas dismisses the card",
         %{ada: ada} do
      work = workspace!(ada.actor, "Book the trip")
      id = work.id
      shown = %{"kind" => "workspace", "title" => "Book the trip"}
      listen(ada)

      turn = asked!(ada, work)
      assert heard(ada, id) == listed_as(ada, id, shown)

      # Told as its turn starts, and again as its card asks.
      started = started!(ada.ctx, turn)
      assert heard(ada, id) == listed_as(ada, id, shown)
      asks!(ada, started, "Which account?")
      assert {:ok, %{workspace_state: "needs_you"}} = Threads.get(ada.actor, id)

      assert heard(ada, id) == listed_as(ada, id, Map.put(shown, "waits_on_you", true))

      # A stop ends the work, and the card still waits.
      {:ok, %{cancelled: [_asked]}} = Tape.stop_work(ada.ctx, id)
      assert {:ok, %{workspace_state: "needs_you"}} = Threads.get(ada.actor, id)
      assert heard(ada, id) == listed_as(ada, id, Map.put(shown, "waits_on_you", true))

      [card] = for %{kind: "card", card_id: nil} = row <- Threads.messages(ada.actor, id), do: row

      {:ok, _} =
        Tape.send_cards(ada.ctx, id, %{
          frame: id,
          canvas: Prima.EntryRef.build("t", "local", "canvas", "0.11.0"),
          acts: [%{"card" => card.id, "act" => "dismiss"}],
          person_id: ada.user.id,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(ada.actor, id).id
        })

      refute match?({:ok, %{workspace_state: "needs_you"}}, Threads.get(ada.actor, id))
      assert heard(ada, id) == listed_as(ada, id, shown)
    end

    test "a canvas's dismissal of the card a workspace thread waits on tells the list it waits " <>
           "no longer",
         %{ada: ada} do
      work = workspace!(ada.actor, "Book the trip")
      id = work.id
      shown = %{"kind" => "workspace", "title" => "Book the trip"}
      listen(ada)

      turn = asked!(ada, work)
      assert heard(ada, id) == listed_as(ada, id, shown)
      # Told as its turn starts, and again as its card asks.
      started = started!(ada.ctx, turn)
      assert heard(ada, id) == listed_as(ada, id, shown)
      asks!(ada, started, "Which account?")
      assert heard(ada, id) == listed_as(ada, id, Map.put(shown, "waits_on_you", true))

      [card] = for %{kind: "card", card_id: nil} = row <- Threads.messages(ada.actor, id), do: row

      {:ok, _} =
        Tape.send_cards(ada.ctx, id, %{
          frame: id,
          canvas: Prima.EntryRef.build("t", "local", "canvas", "0.11.0"),
          acts: [%{"card" => card.id, "act" => "dismiss"}],
          person_id: ada.user.id,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(ada.actor, id).id
        })

      refute match?({:ok, %{workspace_state: "needs_you"}}, Threads.get(ada.actor, id))
      assert heard(ada, id) == listed_as(ada, id, shown)
    end

    test "a workspace thread's tags reach the list once a change of them commits, its tags in " <>
           "their order, and a daily thread carries none",
         %{ada: ada} do
      work = workspace!(ada.actor, "Book the trip")
      id = work.id
      listen(ada)

      assert {:ok, _} =
               call(ada.ctx, %{"action" => "tags", "thread" => id, "tags" => ["trip", "Budget"]})

      assert heard(ada, id) ==
               listed_as(ada, id, %{
                 "kind" => "workspace",
                 "title" => "Book the trip",
                 "tags" => ["trip", "budget"]
               })

      refute_receive %ThreadListed{id: ^id}, 300

      {:ok, %{id: today}} = call(ada.ctx, %{"action" => "today"})
      assert %{"kind" => "daily", "tags" => []} = heard(ada, today)
    end

    test "a crew member's child thread is never on the list", %{ada: ada} do
      {:ok, room} = Arca.Test.Days.thread(ada.actor)
      {:ok, child} = Threads.crew_thread(ada.actor, room.id, "planner")
      listen(ada)

      {:ok, _} = job!(ada, child, "planner")
      assert :ok = ThreadList.changed(ada.ctx, child.id)

      child_id = child.id
      refute_received %ThreadListed{id: ^child_id}
    end
  end

  describe "a shared thread" do
    test "made, joined, posted in, left and archived moves each of its people's own lists",
         %{ada: ada, bob: bob} do
      listen(ada)
      listen(bob)

      {:ok, thread} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")

      assert %{
               "kind" => "shared",
               "title" => "Trip",
               "tags" => [],
               "people" => ["Ada"],
               "waits_on_you" => false
             } =
               heard(ada, thread.id)

      bobs_athanor = bob.athanor.id
      refute_receive %ThreadListed{athanor_id: ^bobs_athanor}, 200

      {:ok, :added} =
        SharedThreads.add(Instances.a(), ada.user.id, thread.id, user_id: bob.user.id)

      assert %{"people" => ["Ada", "Bob"], "last_activity" => joined} = heard(ada, thread.id)
      assert %{"kind" => "shared", "people" => ["Ada", "Bob"]} = heard(bob, thread.id)

      {:ok, _} = SharedThreads.post(Instances.a(), bob.user.id, thread.id, @said)
      assert %{"last_activity" => posted} = said = heard(ada, thread.id)
      assert later_or_same?(posted, joined)
      assert %{"last_activity" => ^posted} = heard(bob, thread.id)
      refute inspect(said) =~ @said

      {:ok, _} = SharedThreads.leave(Instances.a(), bob.user.id, thread.id, false)
      assert %{"kind" => "removed", "id" => id, "title" => nil} = heard(bob, thread.id)
      assert id == thread.id
      assert %{"kind" => "shared", "people" => ["Ada"]} = heard(ada, thread.id)

      # Ada's own archive keeps it in her list, behind its Archived filter.
      {:ok, _} = SharedThreads.archive(Instances.a(), ada.user.id, thread.id)
      assert %{"kind" => "shared", "archived" => true} = heard(ada, thread.id)
      refute_received %ThreadListed{}
    end

    test "another's post is unread to a person until their own read mark moves, told to them alone",
         %{ada: ada, bob: bob} do
      {:ok, thread} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")

      {:ok, :added} =
        SharedThreads.add(Instances.a(), ada.user.id, thread.id, user_id: bob.user.id)

      thread_id = thread.id
      listen(ada)
      listen(bob)

      for person <- [ada, bob],
          do: :ok = Cyfr.Bus.subscribe_global(Instances.a(), changes(person))

      {:ok, _} = SharedThreads.post(Instances.a(), bob.user.id, thread.id, @said)
      assert %{"unread" => 1} = heard(ada, thread_id)
      assert %{"unread" => 0} = heard(bob, thread_id)

      {:ok, _} = SharedThreads.post(Instances.a(), bob.user.id, thread.id, @said)
      assert %{"unread" => 2} = heard(ada, thread_id)
      assert %{"unread" => 0} = heard(bob, thread_id)
      flush_changes()

      assert :ok = SharedThreads.mark_read(Instances.a(), ada.user.id, thread_id)

      ada_id = ada.user.id
      assert_receive %SharedThreadChanged{kind: :read, user_id: ^ada_id, thread_id: ^thread_id}
      read = heard(ada, thread_id)

      assert %{"kind" => "shared", "id" => ^thread_id, "title" => "Trip", "unread" => 0} = read

      text = inspect(read)

      for secret <- [@said, ada.user.id, bob.user.id, ada.user.email, bob.user.email],
          do: refute(text =~ secret)

      bobs_athanor = bob.athanor.id
      refute_receive %ThreadListed{athanor_id: ^bobs_athanor}, 200
      refute_receive %SharedThreadChanged{}, 100

      # A mark that stood announces nothing.
      assert :ok = SharedThreads.mark_read(Instances.a(), ada.user.id, thread_id)
      refute_received %ThreadListed{}
      refute_received %SharedThreadChanged{}
    end
  end

  # The canvas wire's vectors (tests/fixtures/tincture_wire.json), whose
  # `stream_events` hold this stream's events as a canvas reads them.
  @wire Path.expand("../../../../tests/fixtures/tincture_wire.json", __DIR__)

  describe "the wire's thread events" do
    test "are a shared thread's, a daily thread's and a workspace thread's payloads, read back whole as a canvas reads them",
         %{ada: ada} do
      vectors = @wire |> File.read!() |> Jason.decode!()
      events = for %{"event" => event} <- vectors["stream_events"]["threads.changes"], do: event

      assert [
               %{"kind" => "shared", "unread" => shared, "tags" => []},
               %{"kind" => "daily", "unread" => daily, "tags" => []},
               %{"kind" => "workspace", "tags" => [_ | _]}
             ] = events

      assert is_integer(shared) and shared > 0
      assert is_integer(daily) and daily >= 0

      # A shared thread's `archived` is what a person's own listing of one
      # they sit in and have not archived answers, never the vector's own.
      {:ok, %{id: made}} = SharedThreads.create(Instances.a(), ada.user.id, "Listed")
      {:ok, rows} = SharedThreads.listed(Instances.a(), ada.user.id)
      %{archived: listed} = Enum.find(rows, &(&1.id == made))

      archived = fn %{"kind" => kind} = event ->
        if kind == "shared", do: listed, else: event["archived"]
      end

      actor = Prima.Actor.in_athanor(Instances.a(), ada.athanor.id)

      for event <- events do
        {:ok, last_activity, 0} = DateTime.from_iso8601(event["last_activity"])
        {:ok, at, 0} = DateTime.from_iso8601(event["at"])

        payload =
          ThreadListed.new(actor, String.to_existing_atom(event["kind"]),
            id: event["id"],
            title: event["title"],
            tags: event["tags"],
            people: event["people"],
            last_activity: last_activity,
            unread: event["unread"],
            waits_on_you: event["waits_on_you"],
            archived: archived.(event),
            revision: event["revision"],
            at: at
          )

        assert projected(payload) == event
      end
    end
  end

  describe "one person's list" do
    test "a second person never hears another's list", %{ada: ada, bob: bob} do
      listen(bob)

      {:ok, %{id: own}} = call(ada.ctx, %{"action" => "today"})
      {:ok, _} = say(ada, own, "hello")
      {:ok, alone} = SharedThreads.create(Instances.a(), ada.user.id, "Alone")
      {:ok, _} = SharedThreads.post(Instances.a(), ada.user.id, alone.id, "hi")
      {:ok, %{deleted: [_]}} = delete!(ada.ctx, own)

      refute_receive %ThreadListed{}, 300

      assert {:ok, []} = ThreadList.listed(bob.ctx, bob.user.id)
    end
  end

  describe "the threads' refresh" do
    test "is the athanor's daily and workspace threads and the active shared ones, the latest " <>
           "first, and only a workspace thread whose work needs its person waits on them",
         %{ada: ada, bob: bob} do
      carol = ShareFixtures.person!("Carol")

      {:ok, _} =
        Arca.Users.update(Prima.Actor.system(Instances.a()), carol.user.id, %{
          display_name: nil,
          namespace: "carol-#{System.unique_integer([:positive])}"
        })

      {:ok, %{id: plans, title: plans_title}} = Arca.Test.Days.thread(ada.actor)

      work = workspace!(ada.actor, "Book the trip", ["travel", "budget"])
      waiting = waiting!(ada, "Pick a hotel")
      done = reported!(ada, "Find flights", "done")
      {:ok, child} = Threads.crew_thread(ada.actor, plans, "planner")

      {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")
      {:ok, :added} = SharedThreads.add(Instances.a(), ada.user.id, trip.id, user_id: bob.user.id)

      {:ok, :added} =
        SharedThreads.add(Instances.a(), ada.user.id, trip.id, user_id: carol.user.id)

      {:ok, _} = SharedThreads.post(Instances.a(), bob.user.id, trip.id, @said)

      {:ok, old} = SharedThreads.create(Instances.a(), ada.user.id, "Old")
      Arca.Test.SharedThreads.close!(old.id, Instances.a())

      {:ok, %{id: bobs}} = call(bob.ctx, %{"action" => "today"})

      assert {:ok, items} = ThreadList.listed(ada.ctx, ada.user.id)
      wired = Enum.map(items, &read_as/1)

      ids = Enum.map(wired, & &1["id"])
      assert ids == [trip.id, done.id, waiting.id, work.id, plans]
      refute child.id in ids
      refute old.id in ids
      refute bobs in ids

      [shared | own] = wired

      assert %{"kind" => "shared", "title" => "Trip", "tags" => [], "waits_on_you" => false} =
               shared

      assert ["Ada", "Bob", "@" <> _handle] = shared["people"]

      # A job that reported holds its report, its closing word, unread.
      assert own == [
               listed_as(ada, done.id, %{
                 "kind" => "workspace",
                 "title" => "Find flights",
                 "unread" => 1
               }),
               listed_as(ada, waiting.id, %{
                 "kind" => "workspace",
                 "title" => "Pick a hotel",
                 "waits_on_you" => true,
                 "unread" => 1
               }),
               listed_as(ada, work.id, %{
                 "kind" => "workspace",
                 "title" => "Book the trip",
                 "tags" => ["travel", "budget"]
               }),
               listed_as(ada, plans, %{"kind" => "daily", "title" => plans_title})
             ]

      times = Enum.map(wired, &elem(DateTime.from_iso8601(&1["last_activity"]), 1))
      assert times == Enum.sort(times, {:desc, DateTime})

      text = inspect(items)

      for secret <-
            [@said, ada.user.email, bob.user.email, carol.user.email] ++
              Enum.map([ada, bob, carol], & &1.user.id) do
        refute text =~ secret
      end

      assert {:error, :no_athanor} = ThreadList.listed(%{ada.ctx | athanor_id: nil}, ada.user.id)
    end

    test "is two windows, the latest 200 threads not archived and the latest 200 archived, each " <>
           "saying which it is",
         %{ada: ada} do
      now = DateTime.utc_now()

      # Every archived thread is newer than every other: one window of 200
      # would hold archived threads alone.
      rows = fn n, archived, minutes_back ->
        for i <- 1..n do
          at = DateTime.add(now, -(minutes_back + i) * 60, :second)

          %{
            id: Prima.UUID7.generate_id("thread"),
            athanor_id: ada.actor.athanor_id,
            kind: "workspace",
            workspace_state: "done",
            title: "#{if archived, do: "Archived", else: "Active"} #{i}",
            created_by: Prima.Author.system(),
            last_message_at: at,
            archived_at: if(archived, do: now),
            inserted_at: at,
            updated_at: at
          }
        end
      end

      archived = rows.(201, true, 0)
      active = rows.(201, false, 1_000)
      {201, _} = Arca.Repo.insert_all(Arca.Schemas.Thread, archived)
      {201, _} = Arca.Repo.insert_all(Arca.Schemas.Thread, active)

      assert {:ok, items} = ThreadList.listed(ada.ctx, ada.user.id)
      wired = Enum.map(items, &read_as/1)
      listed = MapSet.new(wired, & &1["id"])

      newest = fn rows -> rows |> Enum.take(200) |> MapSet.new(& &1.id) end
      assert listed == MapSet.union(newest.(archived), newest.(active))

      by_id = Map.new(wired, &{&1["id"], &1["archived"]})
      assert Enum.all?(Enum.take(archived, 200), &(by_id[&1.id] == true))
      assert Enum.all?(Enum.take(active, 200), &(by_id[&1.id] == false))

      # The oldest of each is past its window: search finds it, not the list.
      refute List.last(archived).id in listed
      refute List.last(active).id in listed

      times = Enum.map(wired, &elem(DateTime.from_iso8601(&1["last_activity"]), 1))
      assert times == Enum.sort(times, {:desc, DateTime})
    end
  end

  describe "the crew's activity" do
    setup %{ada: ada} do
      {:ok, room} = Arca.Test.Days.thread(ada.actor)
      {:ok, planner} = Threads.crew_thread(ada.actor, room.id, "planner")
      {:ok, scout} = Threads.crew_thread(ada.actor, room.id, "scout")
      actor = Sanctum.Context.actor(ada.ctx)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.crew_activity(actor))
      {:ok, room: room, planner: planner, scout: scout}
    end

    test "a job accepted, started and finished is announced as it moves", %{
      ada: ada,
      planner: planner
    } do
      {:ok, %{turn: turn}} = job!(ada, planner, "planner")

      assert_receive %CrewActivity{kind: :started} = accepted

      assert %{
               "kind" => "started",
               "member" => "planner",
               "asked_by" => "Ada",
               "status" => "accepted",
               "since" => since
             } = read_as(accepted)

      assert {:ok, _, 0} = DateTime.from_iso8601(since)

      running = started!(ada.ctx, turn)
      assert_receive %CrewActivity{kind: :started} = started
      assert %{"status" => "running", "since" => ^since} = read_as(started)

      {:ok, _} = Tape.finish(ada.ctx, running, "failed", %{error: "it broke"})
      assert_receive %CrewActivity{kind: :ended} = ended

      assert %{"kind" => "ended", "member" => "planner", "status" => "failed", "since" => ^since} =
               read_as(ended)

      for payload <- [accepted, started, ended] do
        text = inspect(payload)
        refute text =~ @task
        refute text =~ ada.user.id
        refute text =~ ada.user.email
      end
    end

    test "the soul's turn is no job, and who asked reads as the console names them", %{
      ada: ada,
      room: room,
      planner: planner,
      scout: scout
    } do
      {:ok, %{turn: %{agent: "aqua"}}} =
        Tape.accept(ada.ctx, room.id, %{
          message: %{author: ada.user.id, sent_by: "person", content: @task},
          turn: %{agent: "aqua", requested_by: ada.user.id}
        })

      refute_received %CrewActivity{}

      {:ok, _} = job!(ada, scout, "scout", "aqua")
      assert_receive %CrewActivity{member: "scout"} = by_soul
      assert %{"asked_by" => "Aqua"} = read_as(by_soul)

      {:ok, _} = job!(ada, planner, "planner", "scout")
      assert_receive %CrewActivity{member: "planner"} = by_member
      assert %{"asked_by" => "scout"} = read_as(by_member)
    end

    test "a person's stop and a room's deletion end the jobs they cancelled; an archive " <>
           "after the stop ends nothing",
         %{
           ada: ada,
           room: room,
           planner: planner,
           scout: scout
         } do
      {:ok, _} = job!(ada, planner, "planner")
      {:ok, _} = job!(ada, scout, "scout")
      assert_receive %CrewActivity{kind: :started, member: "planner"}
      assert_receive %CrewActivity{kind: :started, member: "scout"}

      {:ok, _} = Tape.stop_work(ada.ctx, planner.id)
      assert_receive %CrewActivity{kind: :ended, member: "planner"} = stopped
      assert %{"status" => "cancelled", "asked_by" => "Ada"} = read_as(stopped)
      {:ok, %{retired: true}} = call(ada.ctx, %{"action" => "archive", "thread" => planner.id})

      {:ok, %{deleted: _}} = delete!(ada.ctx, room.id)
      assert_receive %CrewActivity{kind: :ended, member: "scout"} = deleted
      assert %{"status" => "cancelled"} = read_as(deleted)
      refute_received %CrewActivity{}
    end

    test "a job a request opened carries the request's title as it moves, and a job no request opened carries none",
         %{ada: ada, room: room, planner: planner, scout: scout} do
      {:ok, %{turn: turn}} = requested_job!(ada, room, planner, "planner", "Risks")
      assert_receive %CrewActivity{kind: :started} = accepted
      assert %{"title" => "Risks", "status" => "accepted"} = read_as(accepted)
      assert {:ok, [listed]} = Activity.open(ada.ctx, nil)
      assert %{"title" => "Risks"} = read_as(listed)

      running = started!(ada.ctx, turn)
      assert_receive %CrewActivity{kind: :started} = started
      assert %{"title" => "Risks", "status" => "running"} = read_as(started)

      {:ok, _} = Tape.finish(ada.ctx, running, "failed", %{error: "it broke"})
      assert_receive %CrewActivity{kind: :ended} = ended
      assert %{"title" => "Risks", "status" => "failed"} = read_as(ended)

      {:ok, _} = requested_job!(ada, room, scout, "scout", "Scout it")
      assert_receive %CrewActivity{kind: :started, member: "scout"}
      {:ok, _} = Tape.stop_work(ada.ctx, scout.id)
      assert_receive %CrewActivity{kind: :ended, member: "scout"} = stopped
      assert %{"title" => "Scout it", "status" => "cancelled"} = read_as(stopped)

      {:ok, _} = job!(ada, planner, "planner")
      assert_receive %CrewActivity{kind: :started, member: "planner"} = untitled
      assert %{"title" => nil} = read_as(untitled)
    end

    test "the documented activity key preserves simultaneous jobs", %{ada: ada, planner: planner} do
      {:ok, other_room} = Arca.Test.Days.thread(ada.actor)
      {:ok, other_planner} = Threads.crew_thread(ada.actor, other_room.id, "planner")
      {:ok, %{turn: first}} = job!(ada, planner, "planner")
      {:ok, %{turn: second}} = job!(ada, other_planner, "planner")

      assert {:ok, items} = Activity.open(ada.ctx, nil)
      jobs = items |> Enum.map(&read_as/1) |> Enum.filter(&(&1["member"] == "planner"))
      assert length(jobs) == 2

      # The catalog keys a crew job by its `id`, which the stream carries,
      # so one member's two jobs at once stay two.
      {:ok, %{streams: catalog}} = Compendium.Canvas.catalog(ada.ctx)
      assert %{key: "id"} = Enum.find(catalog, &(&1.name == "activity.changes"))
      assert map_size(Map.new(jobs, &{&1["id"], &1})) == 2
      assert Enum.sort(Enum.map(jobs, & &1["id"])) == Enum.sort([first.id, second.id])

      live =
        for _ <- 1..2 do
          assert_receive %CrewActivity{kind: :started} = started
          read_as(started)["id"]
        end

      assert Enum.sort(live) == Enum.sort([first.id, second.id])
    end

    test "the refresh is every open job, oldest first, and no job once it ended", %{
      ada: ada,
      room: room,
      planner: planner,
      scout: scout
    } do
      {:ok, %{turn: first}} = job!(ada, planner, "planner")
      {:ok, %{turn: _second}} = job!(ada, scout, "scout", "aqua")

      {:ok, _soul} =
        Tape.accept(ada.ctx, room.id, %{
          message: %{author: ada.user.id, sent_by: "person", content: "hi"},
          turn: %{agent: "aqua", requested_by: ada.user.id}
        })

      assert {:ok, items} = Activity.open(ada.ctx, nil)
      wired = Enum.map(items, &read_as/1)

      assert [
               %{"kind" => "started", "member" => "planner", "asked_by" => "Ada"},
               %{"kind" => "started", "member" => "scout", "asked_by" => "Aqua"}
             ] = wired

      assert Enum.all?(wired, &(&1["status"] == "accepted"))
      refute inspect(items) =~ @task

      {:ok, _} = Tape.finish(ada.ctx, first, "cancelled")
      assert {:ok, [%CrewActivity{member: "scout"}]} = Activity.open(ada.ctx, nil)

      assert {:ok, []} = Activity.open(foreign(ada.ctx), nil)
      assert {:error, :no_athanor} = Activity.open(%{ada.ctx | athanor_id: nil}, nil)
    end
  end

  # ---------------------------------------------------------------------------

  defp call(ctx, args), do: Provider.handle("thread", ctx, args)

  # The person's delete of what the owner read it takes (`thread.deletion`).
  defp delete!(ctx, id) do
    {:ok, read} = call(ctx, %{"action" => "deletion", "thread" => id})
    call(ctx, Map.merge(%{"action" => "delete", "thread" => id}, Cyfr.Test.Deletion.args(read)))
  end

  defp listen(person) do
    actor = Sanctum.Context.actor(person.ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, person.user.id))
  end

  defp changes(person), do: Cyfr.Bus.shared_threads(person.user.id)

  # The shared-thread changes already heard: a case asserts on the ones
  # its next act makes.
  defp flush_changes do
    receive do
      %SharedThreadChanged{} -> flush_changes()
    after
      0 -> :ok
    end
  end

  # A line into a thread of the person's, opening no turn, as `author`
  # writes it for `sent_by`.
  defp post(person, thread_id, author, sent_by, text) do
    Tape.accept(person.ctx, thread_id, %{
      message: %{author: author, sent_by: sent_by, content: text}
    })
  end

  # A workspace thread of the athanor, as Aqua opens one for a piece of
  # work, its last activity after every thread made before it.
  defp workspace!(actor, title, tags \\ nil) do
    %Arca.Schemas.Thread{}
    |> Arca.Schemas.Thread.changeset(%{
      id: Prima.UUID7.generate_id("thread"),
      athanor_id: actor.athanor_id,
      kind: "workspace",
      workspace_state: "open",
      title: title,
      tags: tags,
      created_by: Prima.Author.system()
    })
    |> Arca.Repo.insert!()
  end

  # The soul's turn in a workspace thread, opened by the person's post
  # there, accepted and never run.
  defp asked!(person, thread) do
    {:ok, %{turn: turn}} =
      Tape.accept(person.ctx, thread.id, %{
        message: %{author: person.user.id, sent_by: "person", content: @task},
        turn: %{agent: "aqua", requested_by: person.user.id}
      })

    turn
  end

  # Aqua's card that asks the person, put by its running turn's own call.
  # Answers the turn.
  defp asks!(person, started, title) do
    {:ok, %{cards: [_]}} =
      Aqua.Providers.Card.handle("card", Sanctum.Context.enter_guest(person.ctx), %{
        "action" => "put",
        "cards" => [%{"title" => title, "asks" => "words"}],
        "thread_id" => started.thread_id,
        "turn_id" => started.id,
        "fence" => started.fence
      })

    started
  end

  # A workspace thread whose card waits on its person, its work done.
  defp waiting!(person, title) do
    work = workspace!(person.actor, title)
    turn = asks!(person, started!(person.ctx, asked!(person, work)), title)

    {:ok, %{workspace_state: "needs_you"}} =
      Tape.report_workspace(person.ctx, turn, "done", %{summary: title})

    work
  end

  # A workspace thread whose work its soul's turn reported as `outcome`,
  # the turn still open as a report leaves it.
  defp reported!(person, title, outcome) do
    work = workspace!(person.actor, title)
    turn = started!(person.ctx, asked!(person, work))

    {:ok, %{workspace_state: ^outcome}} =
      Tape.report_workspace(person.ctx, turn, outcome, %{summary: title})

    work
  end

  # A thread of the person's athanor as their list carries it to a canvas:
  # `fields` over a thread that waits on no one, every post seen, not
  # archived, carrying no tags, its last activity as its row stores it.
  defp listed_as(person, id, fields) do
    {:ok, thread} = Threads.get(person.actor, id)

    Map.merge(
      %{
        "id" => id,
        "tags" => [],
        "people" => [person.user.display_name],
        "last_activity" => DateTime.to_iso8601(thread.last_message_at || thread.inserted_at),
        "waits_on_you" => false,
        "unread" => 0,
        "archived" => false
      },
      fields
    )
  end

  # A person's line into their own thread, opening no turn.
  defp say(person, thread_id, text) do
    Tape.accept(person.ctx, thread_id, %{
      message: %{author: person.user.id, sent_by: "person", content: text}
    })
  end

  # A job for `member` in its child thread, sent by `sent_by`: the person
  # or an agent.
  defp job!(person, thread, member, sent_by \\ "person") do
    author = if sent_by == "person", do: person.user.id, else: Prima.Author.agent()

    Tape.accept(person.ctx, thread.id, %{
      message: %{author: author, sent_by: sent_by, content: @task},
      turn: %{agent: member, requested_by: person.user.id}
    })
  end

  # A job for `member` in its child thread opened by the soul's request in
  # `room`, its title kept on the request as `crew.ask` keeps it.
  defp requested_job!(person, room, thread, member, title) do
    {:ok, %{message: request}} =
      Tape.accept(person.ctx, room.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          addressee: member,
          status: "pending",
          content: @task,
          payload: %{"title" => title}
        }
      })

    Tape.accept(person.ctx, thread.id, %{
      message: %{author: Prima.Author.agent(), sent_by: "aqua", content: @task},
      turn: %{agent: member, requested_by: person.user.id},
      reply_address: %{asking_thread_id: room.id, request_id: request.id}
    })
  end

  # What every announcement of thread `id` the write delivered on
  # `person`'s own list says, as a canvas reads it: each must say the same.
  # A write that moves a workspace thread's state is told by its writer
  # and from its commit (`[:cyfr, :arca, :thread, :moved]`), each as the
  # thread reads when it is sent, and both are delivered before the write
  # returns.
  defp heard(person, id) do
    athanor_id = person.athanor.id
    assert_receive %ThreadListed{athanor_id: ^athanor_id, id: ^id} = payload
    said = Enum.uniq(Enum.map([payload | delivered(athanor_id, id)], &read_as/1))
    assert [one] = said, "the announcements of #{id} differ: #{inspect(said)}"
    one
  end

  defp delivered(athanor_id, id) do
    receive do
      %ThreadListed{athanor_id: ^athanor_id, id: ^id} = later ->
        [later | delivered(athanor_id, id)]
    after
      0 -> []
    end
  end

  # A refresh item or a live payload as a canvas reads it on the stream
  # its topic feeds, with its delivery fields set aside.
  defp read_as(payload) do
    data = projected(payload)
    # The delivery fields, its revision its time in microseconds, set aside.
    {:ok, at, 0} = DateTime.from_iso8601(data["at"])
    assert data["revision"] == DateTime.to_unix(at, :microsecond)
    Map.drop(data, ~w(revision at))
  end

  # The payload whole as a canvas reads it: projected by the grant, passed
  # through JSON, and held to the declared shape.
  defp projected(%module{} = payload) do
    name = if module == ThreadListed, do: "threads.changes", else: "activity.changes"
    {:ok, {Provider, stream}} = Sanctum.Catalog.lookup_stream(name)

    grant = %Prima.StreamGrant{
      topic: stream.topic,
      projection: stream.projection,
      subject: nil,
      deadline: DateTime.utc_now(),
      grant_id: "sgr_aqua_streams"
    }

    data = grant |> Prima.StreamGrant.project(payload) |> Jason.encode!() |> Jason.decode!()
    assert :ok = Shape.check(stream.shape, data), inspect(data)
    assert Enum.sort(Map.keys(data)) == Enum.sort(stream.projection)
    data
  end

  defp later_or_same?(later, earlier) do
    {:ok, later, 0} = DateTime.from_iso8601(later)
    {:ok, earlier, 0} = DateTime.from_iso8601(earlier)
    DateTime.compare(later, earlier) != :lt
  end

  defp foreign(ctx),
    do: %{ctx | athanor_id: "ath_streams_foreign", user_id: "usr_streams_stranger"}

  # A turn started as the loop starts it, under its athanor's standing.
  defp started!(ctx, turn) do
    {:ok, started} =
      Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    started
  end
end
