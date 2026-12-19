# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ThreadListTest do
  @moduledoc """
  One person's list of threads as a view reads it (`Aqua.threads/2`): their
  athanor's daily and workspace threads, an archived one marked, and the
  active shared threads they sit in, each with a workspace thread's state;
  and a title found as `thread.search` folds text, over every thread of
  theirs before any limit, never another athanor's, a pair by the other
  person's name. The threads a screen moves between
  (`Aqua.workspace_threads/1`), read whole, a named one looked up archived
  or not (`Aqua.workspace_thread/2`), and the canvas that draws each
  (`Aqua.thread_canvas/2`).
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.Instances

  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Test.ShareFixtures
  alias Sanctum.SharedThreads

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "thread_list_#{System.unique_integer([:positive])}")
    # The restore is registered before the change.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    {:ok, ada: ShareFixtures.person!("Ada"), bob: ShareFixtures.person!("Bob")}
  end

  # Workspace threads of `actor`'s athanor as the store writes them, the
  # first `minutes_back` minutes before now and each next one a minute
  # older, in `state`, archived when `archived`.
  defp workspaces!(actor, titles, minutes_back, state \\ "done", archived \\ false, tags \\ nil) do
    now = DateTime.utc_now()

    rows =
      for {title, i} <- Enum.with_index(titles) do
        at = DateTime.add(now, -(minutes_back + i) * 60, :second)

        %{
          id: Prima.UUID7.generate_id("thread"),
          athanor_id: actor.athanor_id,
          kind: "workspace",
          workspace_state: state,
          title: title,
          created_by: Prima.Author.system(),
          last_message_at: at,
          archived_at: if(archived, do: now),
          tags: tags,
          inserted_at: at,
          updated_at: at
        }
      end

    {_count, _} = Arca.Repo.insert_all(Arca.Schemas.Thread, rows)
    rows
  end

  defp ids(threads), do: Enum.map(threads, & &1.id)

  # A card Aqua puts on a turn of `workspace`, which waits on the person,
  # the work reported done and the turn over. The turn starts under its
  # athanor's standing, as the loop starts one, so its end stands on it.
  defp asks!(person, workspace) do
    {:ok, %{turn: accepted}} =
      Arca.TurnStorage.accept_message(person.actor, workspace.id, %{
        message: %{author: person.user.id, sent_by: "person", content: "Book the trip"},
        turn: %{agent: "aqua", requested_by: person.user.id, origin: :interactive}
      })

    {:ok, grant} = Sanctum.ExecutionStanding.capture(person.ctx)

    {:ok, turn} =
      Aqua.Tape.start_turn(person.ctx, accepted, %{
        grant: grant,
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    {:ok, [_]} =
      Arca.Cards.put(person.actor, turn.id, %{
        fence: turn.fence,
        cards: [%{"title" => "Which account?", "asks" => "words"}]
      })

    {:ok, _} =
      Arca.TurnStorage.report_workspace(person.actor, turn.id, "done", %{
        fence: turn.fence,
        summary: "Asked which account."
      })

    {:ok, current} = Aqua.Tape.turn(person.ctx, turn.id)
    {:ok, _} = Aqua.Tape.finish(person.ctx, current, "completed")
    :ok
  end

  test "lists the athanor's daily and workspace threads, archived ones marked, and the shared " <>
         "threads the person sits in, each a workspace thread's state",
       %{ada: ada, bob: bob} do
    {:ok, daily} = Arca.Test.Days.thread(ada.actor)
    [going] = workspaces!(ada.actor, ["Going"], 3, "open")
    [waiting] = workspaces!(ada.actor, ["Waiting"], 4, "open")
    :ok = asks!(ada, waiting)
    [shelved] = workspaces!(ada.actor, ["Shelved"], 5, "done", true)
    {:ok, child} = Threads.crew_thread(ada.actor, daily.id, "planner")

    {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")
    {:ok, :added} = SharedThreads.add(Instances.a(), ada.user.id, trip.id, user_id: bob.user.id)
    {:ok, old} = SharedThreads.create(Instances.a(), ada.user.id, "Old")
    Arca.Test.SharedThreads.close!(old.id, Instances.a())
    {:ok, bobs} = Arca.Test.Days.thread(bob.actor)

    assert {:ok, listed} = Aqua.threads(ada.ctx, title: nil)
    by_id = Map.new(listed, &{&1.id, &1})

    assert Enum.sort(Map.keys(by_id)) ==
             Enum.sort([daily.id, going.id, waiting.id, shelved.id, trip.id])

    refute child.id in Map.keys(by_id)
    refute old.id in Map.keys(by_id)
    refute bobs.id in Map.keys(by_id)

    title = Calendar.strftime(daily.day, "%a %-d %b %Y")

    assert %{kind: :daily, title: ^title, state: nil, archived: false, unread: 0} =
             by_id[daily.id]

    assert by_id[going.id] == %{
             id: going.id,
             kind: :workspace,
             title: "Going",
             tags: [],
             state: "open",
             working: false,
             last_activity: going.last_message_at,
             waits_on_you: false,
             unread: 0,
             archived: false,
             with: nil
           }

    assert %{state: "needs_you", waits_on_you: true, archived: false} = by_id[waiting.id]
    assert %{state: "done", archived: true} = by_id[shelved.id]

    assert %{kind: :shared, title: "Trip", tags: [], state: nil, waits_on_you: false} =
             by_id[trip.id]

    assert %{tags: []} = by_id[daily.id]

    for entry <- listed do
      assert Enum.sort(Map.keys(entry)) ==
               Enum.sort(
                 ~w(id kind title tags state working last_activity waits_on_you unread archived with)a
               )
    end

    times = Enum.map(listed, & &1.last_activity)
    assert times == Enum.sort(times, {:desc, DateTime})

    # The stream's refresh is the same list.
    assert {:ok, refreshed} = Aqua.ThreadList.listed(ada.ctx, ada.user.id)
    assert ids(refreshed) == ids(listed)
  end

  test "a shared thread the person archived is listed archived, as their own archived thread " <>
         "is, and left out of the list of those not archived; the others list it as ever",
       %{ada: ada, bob: bob} do
    {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")
    {:ok, :added} = SharedThreads.add(Instances.a(), ada.user.id, trip.id, user_id: bob.user.id)
    {:ok, _} = SharedThreads.archive(Instances.a(), ada.user.id, trip.id)

    assert {:ok, listed} = Aqua.threads(ada.ctx, title: nil)
    assert %{kind: :shared, archived: true} = Enum.find(listed, &(&1.id == trip.id))

    assert {:ok, open} = Aqua.threads(ada.ctx, archived: false)
    refute Enum.any?(open, &(&1.id == trip.id))

    assert {:ok, refreshed} = Aqua.ThreadList.listed(ada.ctx, ada.user.id)
    assert %{kind: :shared, archived: true} = Enum.find(refreshed, &(&1.id == trip.id))

    assert {:ok, bobs} = Aqua.threads(bob.ctx, title: nil)
    assert %{archived: false} = Enum.find(bobs, &(&1.id == trip.id))
  end

  test "a pair is found by the other person's name, its title and its entry naming them; " <>
         "a thread with people names no one",
       %{ada: ada, bob: bob} do
    {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")
    {:ok, :added} = SharedThreads.add(Instances.a(), ada.user.id, trip.id, user_id: bob.user.id)

    for person <- [ada.user.id, bob.user.id],
        do: Sanctum.Test.People.admit!(person, Instances.a())

    {:ok, pair} = SharedThreads.pair(Instances.a(), ada.user.id, bob.user.id)
    bob_id = bob.user.id

    assert {:ok, [found]} = Aqua.threads(ada.ctx, title: "oB")
    assert %{kind: :shared, title: "Bob", with: %{user_id: ^bob_id, name: "Bob"}} = found
    assert found.id == pair.id

    assert {:ok, listed} = Aqua.threads(ada.ctx, title: nil)
    assert %{with: nil} = Enum.find(listed, &(&1.id == trip.id))
    assert %{with: %{user_id: ^bob_id}} = Enum.find(listed, &(&1.id == pair.id))

    # Ada's own name is no part of the pair as she reads it.
    assert {:ok, []} = Aqua.threads(ada.ctx, title: "Ada")
  end

  test "a title asked for is read to its first 100 characters, the rest dropped",
       %{ada: ada} do
    long = String.duplicate("a", 100)
    [thread] = workspaces!(ada.actor, [long], 1)

    assert {:ok, [%{id: id}]} = Aqua.threads(ada.ctx, title: long <> String.duplicate("z", 900))
    assert id == thread.id
  end

  test "the unarchived workspace threads are asked for as such, before the window",
       %{ada: ada} do
    [older] = workspaces!(ada.actor, ["Older work"], 10_000)
    # 200 daily threads, each newer than it.
    _newer = for _n <- 1..200, do: {:ok, _} = Arca.Test.Days.thread(ada.actor)

    assert {:ok, [%{id: id, kind: :workspace, archived: false}]} =
             Aqua.threads(ada.ctx, kinds: [:workspace], archived: false)

    assert id == older.id

    # With the shared ones, one read in one order, the latest first.
    {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")

    assert {:ok, [%{kind: :shared} = shared, %{kind: :workspace} = own]} =
             Aqua.threads(ada.ctx, kinds: [:workspace, :shared], archived: false)

    assert {shared.id, own.id} == {trip.id, older.id}
  end

  test "the archived ones alone are asked for, the latest as many as asked, reaching past the window; a chat the person archived is one",
       %{ada: ada} do
    _working = workspaces!(ada.actor, for(n <- 1..3, do: "Work #{n}"), 0)
    [old] = workspaces!(ada.actor, ["Oldest"], 10_000, "done", true)
    _newer = workspaces!(ada.actor, for(n <- 1..205, do: "Archived #{n}"), 10, "done", true)
    {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")
    {:ok, _open} = SharedThreads.create(Instances.a(), ada.user.id, "Open")
    {:ok, _} = SharedThreads.archive(Instances.a(), ada.user.id, trip.id)

    asked = &Aqua.threads(ada.ctx, kinds: [:daily, :workspace], archived: true, limit: &1)
    assert {:ok, few} = asked.(5)
    assert length(few) == 5 and Enum.all?(few, & &1.archived)
    assert {:ok, all} = asked.(1_000)
    assert length(all) == 206 and List.last(all).id == old.id

    assert {:ok, [%{id: id, archived: true}]} =
             Aqua.threads(ada.ctx, kinds: [:shared], archived: true)

    assert id == trip.id
  end

  # A turn of `agent`'s in `thread`, accepted and not started.
  defp accepted!(person, thread, agent \\ "aqua") do
    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(person.actor, thread.id, %{
        message: %{author: person.user.id, sent_by: "person", content: "Book the trip"},
        turn: %{agent: agent, requested_by: person.user.id, origin: :interactive}
      })

    turn
  end

  defp started!(person, turn) do
    {:ok, grant} = Sanctum.ExecutionStanding.capture(person.ctx)

    {:ok, turn} =
      Aqua.Tape.start_turn(person.ctx, turn, %{
        grant: grant,
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    turn
  end

  # Whether the person's list says `thread` is at work, and how often it
  # announced the thread since it was last asked: a view reads again at
  # each.
  defp working?(person, thread) do
    {:ok, listed} = Aqua.threads(person.ctx, title: nil)
    Enum.find(listed, &(&1.id == thread.id)).working
  end

  defp told?(%{id: id}) do
    receive do
      %Cyfr.Bus.ThreadListed{id: ^id} -> true
    after
      0 -> false
    end
  end

  defp untold(thread), do: if(told?(thread), do: untold(thread), else: :ok)

  describe "a thread is at work only while a turn is running in it" do
    setup %{ada: ada} do
      [trip] = workspaces!(ada.actor, ["Trip"], 3, "open")
      :ok = Cyfr.Bus.subscribe(ada.actor, Cyfr.Bus.threads(ada.actor, ada.user.id))
      {:ok, trip: trip}
    end

    test "from its start, which the list is told, and not before", %{ada: ada, trip: trip} do
      turn = accepted!(ada, trip)
      refute working?(ada, trip)
      untold(trip)
      started!(ada, turn)
      assert told?(trip)
      assert working?(ada, trip)
    end

    test "not while it is set down until the person answers, and again once it is taken up, " <>
           "each told, a job's as today's, which no state of its own tells",
         %{ada: ada, trip: trip} do
      {:ok, today} = Threads.daily(ada.actor, Aqua.today(ada.ctx))

      for thread <- [trip, today] do
        turn = started!(ada, accepted!(ada, thread))
        {:ok, step} = Aqua.Tape.record_model_intent(ada.ctx, turn, %{})
        {:ok, _} = Aqua.Tape.mark_dispatched(ada.ctx, turn, step)
        untold(thread)

        {:ok, %{turn: paused}} =
          Aqua.Tape.pause_uncertain(ada.ctx, turn, %{step_id: step.id, generation: 0})

        assert told?(thread)
        refute working?(ada, thread)

        {:ok, _} =
          Aqua.Tape.accept(ada.ctx, thread.id, %{
            message: %{author: ada.user.id, sent_by: "person", content: "continue"},
            steer_turn_id: paused.id
          })

        untold(thread)
        {:ok, _} = Aqua.Tape.resume(ada.ctx, paused)
        assert told?(thread)
        assert working?(ada, thread)
      end
    end

    test "until its end, though Aqua leaves the job open", %{ada: ada, trip: trip} do
      turn = started!(ada, accepted!(ada, trip))
      untold(trip)
      {:ok, _} = Aqua.Tape.finish(ada.ctx, turn, "completed")
      assert told?(trip)
      assert {:ok, %{workspace_state: "open"}} = Threads.get(ada.actor, trip.id)
      refute working?(ada, trip)
    end

    # The turn's row says it is running, and no process will ever end it:
    # the opening that ran it is gone.
    test "never by a turn that died with the opening that ran it, until this one takes it over",
         %{ada: ada, trip: trip} do
      turn = started!(ada, accepted!(ada, trip))
      assert working?(ada, trip)

      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Turn, where: t.id == ^turn.id and t.status == "running"),
          set: [runner_id: Prima.UUID7.generate_id("act")]
        )

      refute working?(ada, trip)
      assert {:ok, []} = Threads.running(ada.actor)

      # This opening takes it over, which the list is told.
      {:ok, left} = Arca.TurnStorage.get(ada.actor, turn.id)
      untold(trip)
      {:ok, _taken} = Aqua.Tape.bump_recovery(ada.ctx, left)
      assert told?(trip)
      assert working?(ada, trip)
    end

    test "again once taken up, though the opening that set it down is gone", %{
      ada: ada,
      trip: trip
    } do
      turn = started!(ada, accepted!(ada, trip))
      {:ok, step} = Aqua.Tape.record_model_intent(ada.ctx, turn, %{})
      {:ok, _} = Aqua.Tape.mark_dispatched(ada.ctx, turn, step)

      {:ok, %{turn: paused}} =
        Aqua.Tape.pause_uncertain(ada.ctx, turn, %{step_id: step.id, generation: 0})

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [runner_id: Prima.UUID7.generate_id("act")]
        )

      {:ok, _} =
        Aqua.Tape.accept(ada.ctx, trip.id, %{
          message: %{author: ada.user.id, sent_by: "person", content: "continue"},
          steer_turn_id: paused.id
        })

      {:ok, _} = Aqua.Tape.resume(ada.ctx, paused)
      assert working?(ada, trip)
    end

    test "a crew member's under it counts for it, and nobody else's athanor is read", %{
      ada: ada,
      bob: bob,
      trip: trip
    } do
      {:ok, crew} = Threads.crew_thread(ada.actor, trip.id, "planner")
      turn = started!(ada, accepted!(ada, crew, "planner"))
      assert working?(ada, trip)
      assert Threads.running(ada.actor) == {:ok, [trip.id]}
      assert Threads.running(bob.actor) == {:ok, []}
      {:ok, _} = Aqua.Tape.finish(ada.ctx, turn, "completed")
      refute working?(ada, trip)
    end
  end

  test "those that hold something to count are asked for alone, past the window: a post unread or work waiting, never an open job with nothing running, the person's own words nor a turn's own rows",
       %{ada: ada, bob: bob} do
    post = fn thread, seq, fields ->
      at = DateTime.utc_now()

      row =
        Map.merge(
          %{
            id: Prima.UUID7.generate_id("msg"),
            thread_id: thread.id,
            athanor_id: thread.athanor_id,
            seq: seq,
            kind: "text",
            author: "aqua",
            sent_by: "agent",
            content: "Done.",
            inserted_at: at
          },
          fields
        )

      {1, _} = Arca.Repo.insert_all(Arca.Schemas.Message, [row])
    end

    _newer = workspaces!(ada.actor, for(n <- 1..205, do: "Quiet #{n}"), 10, "done", true)

    [unread, read, own, steps] =
      workspaces!(ada.actor, ~w(Unread Read Own Steps), 10_000, "done", true)

    [open] = workspaces!(ada.actor, ["Open"], 10_100, "open", true)
    [waits] = workspaces!(ada.actor, ["Waits"], 10_200, "needs_you", true)
    [theirs] = workspaces!(bob.actor, ["Theirs"], 5, "done", true)
    for thread <- [unread, read, theirs], do: post.(thread, 1, %{})
    {:ok, _} = Threads.mark_read(ada.actor, read.id, 1)
    post.(own, 1, %{author: ada.user.id, sent_by: "person"})
    post.(steps, 1, %{kind: "tool_call"})

    {:ok, trip} = SharedThreads.create(Instances.a(), ada.user.id, "Trip")
    {:ok, _} = SharedThreads.archive(Instances.a(), ada.user.id, trip.id)

    asked = fn ->
      {:ok, threads} =
        Aqua.threads(ada.ctx,
          kinds: [:daily, :workspace, :shared],
          archived: true,
          counted: true,
          limit: :none
        )

      ids(threads)
    end

    # A job Aqua has not closed, with nothing running in it, holds nothing.
    refute open.id in asked.()
    assert asked.() == ids([unread, waits])

    {:ok, _} = SharedThreads.add(Instances.a(), ada.user.id, trip.id, user_id: bob.user.id)
    {:ok, _} = SharedThreads.post(Instances.a(), bob.user.id, trip.id, "one")
    assert Enum.sort(asked.()) == Enum.sort(ids([trip, unread, waits]))
  end

  test "a title is found as a search folds text, in no post's body, past the list's window, " <>
         "a shared thread's too, and another athanor's never",
       %{ada: ada, bob: bob} do
    [moon] = workspaces!(ada.actor, ["Moon Report"], 1_000)
    [shelved] = workspaces!(ada.actor, ["Old moon notes"], 2_000, "done", true)
    _newer = workspaces!(ada.actor, for(n <- 1..200, do: "Newer #{n}"), 0)
    {:ok, daily} = Arca.Test.Days.thread(ada.actor)

    {:ok, _} =
      Threads.append(ada.actor, moon.id, %{
        author: "aqua",
        sent_by: "aqua",
        content: "nothing about it"
      })

    # The post moved its activity; it is put back, older than the window.
    Arca.Schemas.Thread
    |> Arca.Repo.get!(moon.id)
    |> Ecto.Changeset.change(last_message_at: moon.last_message_at)
    |> Arca.Repo.update!()

    {:ok, sky} = SharedThreads.create(Instances.a(), ada.user.id, "Sky and MOON")
    {:ok, _bobs_sky} = SharedThreads.create(Instances.a(), bob.user.id, "Moon for Bob")
    [_bobs] = workspaces!(bob.actor, ["Moon Report"], 0)

    # No post's body holds the title, and the moon is past the window.
    assert {:ok, %{posts: []}} = Threads.search(ada.actor, "moon")
    {:ok, everything} = Aqua.threads(ada.ctx, title: nil)
    refute moon.id in ids(everything)

    assert {:ok, found} = Aqua.threads(ada.ctx, title: "mOOn")
    assert Enum.sort(ids(found)) == Enum.sort([moon.id, shelved.id, sky.id])
    assert %{archived: true} = Enum.find(found, &(&1.id == shelved.id))

    assert {:ok, [%{id: daily_id, kind: :daily}]} =
             Aqua.threads(ada.ctx, title: Calendar.strftime(daily.day, "%a %-d %b"))

    assert daily_id == daily.id

    # No character of the text is a pattern.
    assert {:ok, []} = Aqua.threads(ada.ctx, title: "m%n")
  end

  test "a tag is found whole, past the list's window, an archived thread among them, and " <>
         "another athanor's never; a shared thread carries none",
       %{ada: ada, bob: bob} do
    [moon] = workspaces!(ada.actor, ["Moon report"], 1_000, "done", false, ["space", "moon"])
    [shelved] = workspaces!(ada.actor, ["Old notes"], 2_000, "done", true, ["moon"])
    [_part] = workspaces!(ada.actor, ["Honeymoon"], 3_000, "done", false, ["honeymoon", "moons"])

    [signs] =
      workspaces!(ada.actor, ["Signs"], 4_000, "done", false, ["50%", "a_b", "back\\slash"])

    _newer = workspaces!(ada.actor, for(n <- 1..200, do: "Newer #{n}"), 0)
    {:ok, _sky} = SharedThreads.create(Instances.a(), ada.user.id, "moon")
    [_bobs] = workspaces!(bob.actor, ["Moon report"], 0, "done", false, ["moon"])

    {:ok, everything} = Aqua.threads(ada.ctx, title: nil)
    refute moon.id in ids(everything)

    assert {:ok, found} = Aqua.threads(ada.ctx, tag: "moon")
    assert Enum.sort(ids(found)) == Enum.sort([moon.id, shelved.id])
    assert %{tags: ["space", "moon"], archived: false} = Enum.find(found, &(&1.id == moon.id))
    assert %{tags: ["moon"], archived: true} = Enum.find(found, &(&1.id == shelved.id))

    # The first tag and the last, in any case, each whole; a character that
    # is a pattern elsewhere is itself here.
    for {tag, id} <- [
          {"SPACE", moon.id},
          {"50%", signs.id},
          {"a_b", signs.id},
          {"back\\slash", signs.id}
        ] do
      assert {:ok, [%{id: ^id}]} = Aqua.threads(ada.ctx, tag: tag), tag
    end

    # A part of a tag, two tags, a pattern, nothing, a NUL or text past any
    # tag's length is no tag.
    for text <- [
          "moo",
          "oon",
          "space,moon",
          "m%",
          "5%",
          "moo_",
          "a%b",
          "axb",
          "back",
          "",
          <<0>>,
          String.duplicate("m", 50_100)
        ],
        do:
          assert({:ok, []} = Aqua.threads(ada.ctx, tag: text), inspect(String.slice(text, 0, 12)))
  end

  test "a search by tag reads no shared thread, which carries none", %{ada: ada} do
    [moon] = workspaces!(ada.actor, ["Moon report"], 1, "done", false, ["moon"])
    {:ok, _trip} = SharedThreads.create(Instances.a(), ada.user.id, "moon")
    handler = "thread-list-#{System.unique_integer([:positive])}"
    parent = self()

    # The tables this process's own queries read.
    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measure, meta, _config ->
          if self() == parent, do: send(parent, {:read, meta[:source]})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, [%{id: id}]} = Aqua.threads(ada.ctx, tag: "moon")
    assert id == moon.id

    read = collect_reads([])
    assert "threads" in read
    refute Enum.any?(read, &(is_binary(&1) and String.starts_with?(&1, "shared_"))), inspect(read)
  end

  defp collect_reads(acc) do
    receive do
      {:read, source} -> collect_reads([source | acc])
    after
      0 -> acc
    end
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

  defp canvas!(thread_id, canvas) do
    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Thread, where: t.id == ^thread_id),
        set: [canvas: canvas]
      )
  end

  describe "the threads a screen moves between" do
    test "are every workspace thread not archived, the latest activity first, none left out past " <>
           "the store's 200, each with the canvas that draws it",
         %{ada: ada, bob: bob} do
      layout!(ada.ctx, %{"daily" => "t:local.sun", "workspace" => "t:local.moon"})
      {:ok, daily} = Arca.Test.Days.thread(ada.actor)
      {:ok, _child} = Threads.crew_thread(ada.actor, daily.id, "planner")
      listed = workspaces!(ada.actor, Enum.map(1..201, &"Work #{&1}"), 1)
      _shelved = workspaces!(ada.actor, ["Shelved"], 300, "done", true)
      _bobs = workspaces!(bob.actor, ["Bob's"], 0)
      [first | _] = listed
      canvas!(first.id, "t:local.board")

      assert {:ok, shown} = Aqua.workspace_threads(ada.ctx)
      assert ids(shown) == ids(listed)

      assert hd(shown) == %{
               id: first.id,
               title: "Work 1",
               canvas: "t:local.board",
               archived: false
             }

      assert %{title: "Work 201", canvas: "t:local.moon"} = List.last(shown)
      assert Enum.count(shown, &(&1.canvas == "t:local.moon")) == 200
    end

    test "a named one is looked up by its id, archived or not; another athanor's, a daily thread " <>
           "or none is not found",
         %{ada: ada, bob: bob} do
      layout!(ada.ctx, %{"daily" => "t:local.sun", "workspace" => "t:local.moon"})
      {:ok, daily} = Arca.Test.Days.thread(ada.actor)
      [open] = workspaces!(ada.actor, ["Open"], 1)
      [shelved] = workspaces!(ada.actor, ["Shelved"], 2, "done", true)
      [bobs] = workspaces!(bob.actor, ["Bob's"], 1)
      [bobs_shelved] = workspaces!(bob.actor, ["Bob's shelved"], 2, "done", true)

      assert Aqua.workspace_thread(ada.ctx, open.id) ==
               {:ok, %{id: open.id, title: "Open", canvas: "t:local.moon", archived: false}}

      assert Aqua.workspace_thread(ada.ctx, shelved.id) ==
               {:ok, %{id: shelved.id, title: "Shelved", canvas: "t:local.moon", archived: true}}

      for id <- [bobs.id, bobs_shelved.id, daily.id, "thr_none"] do
        assert {:error, :not_found} = Aqua.workspace_thread(ada.ctx, id)
      end
    end
  end

  describe "the canvas that draws a thread" do
    test "is the layout's daily for the daily thread, and a workspace thread's own, else the " <>
           "layout's workspace, archived or not; another kind's, athanor's or none is not found",
         %{ada: ada, bob: bob} do
      layout!(ada.ctx, %{"daily" => "t:local.sun", "workspace" => "t:local.moon"})
      {:ok, daily} = Arca.Test.Days.thread(ada.actor)
      {:ok, child} = Threads.crew_thread(ada.actor, daily.id, "planner")
      [plain, own] = workspaces!(ada.actor, ["Plain", "Own"], 1)
      [shelved] = workspaces!(ada.actor, ["Shelved"], 3, "done", true)
      [bobs] = workspaces!(bob.actor, ["Bob's"], 1)
      canvas!(own.id, "t:acme.board")
      canvas!(shelved.id, "t:local.board")

      assert Aqua.thread_canvas(ada.ctx, :daily) == {:ok, "t:local.sun"}
      assert Aqua.thread_canvas(ada.ctx, daily.id) == {:ok, "t:local.sun"}
      assert Aqua.thread_canvas(ada.ctx, plain.id) == {:ok, "t:local.moon"}
      assert Aqua.thread_canvas(ada.ctx, own.id) == {:ok, "t:acme.board"}
      assert Aqua.thread_canvas(ada.ctx, shelved.id) == {:ok, "t:local.board"}

      for id <- [child.id, bobs.id, "thr_none"] do
        assert {:error, :not_found} = Aqua.thread_canvas(ada.ctx, id)
      end
    end

    test "is a shared thread's page for every seat, whatever they installed; none before a placement, and the thread's not-found to anyone not seated",
         %{ada: ada, bob: bob} do
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, thread} = SharedThreads.create(instance, ada.ctx.user_id, "Board")
      id = thread.id

      assert {:error, {:not_found, "Thread", ^id}} = Aqua.thread_canvas(bob.ctx, id)
      {:ok, :added} = SharedThreads.add(instance, ada.ctx.user_id, id, user_id: bob.ctx.user_id)
      assert {:error, {:not_found, "Page", ^id}} = Aqua.thread_canvas(bob.ctx, id)

      digest = "sha256:" <> String.duplicate("c", 64)
      :ok = Arca.put(ada.actor, ["data", "board", "index.html"], "<p>board</p>")
      # A started turn of the placer's: a page is placed in an Aqua's turn.
      {:ok, day} = Arca.Test.Days.thread(ada.actor)

      {:ok, %{turn: accepted}} =
        Arca.TurnStorage.accept_message(ada.actor, day.id, %{
          message: %{author: ada.actor.user_id, sent_by: "person", content: "place the board"},
          turn: %{agent: "aqua", requested_by: ada.actor.user_id, origin: :interactive}
        })

      {:ok, turn} =
        Arca.TurnStorage.start(ada.actor, accepted.id, %{
          grant: Arca.Test.Actor.grant(ada.actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: accepted.fence
        })

      {:ok, %{placed: true}} =
        Arca.SharedThreads.set_page(
          Prima.Actor.system(instance),
          id,
          ada.ctx.user_id,
          %{
            reference: "t:acme.board:1.0.0",
            digest: digest,
            manifest: %{"tincture" => %{"canvas" => %{}, "entry" => "index.html"}},
            source: ada.actor,
            segments: ["data", "board"]
          },
          %{
            actor: ada.actor,
            id: turn.id,
            attrs: %{fence: turn.fence},
            verify: &Arca.Test.Actor.admits/1
          }
        )

      for who <- [ada, bob] do
        assert {:ok,
                %{
                  reference: %{publisher: "acme", name: "board", version: "1.0.0"},
                  version_digest: ^digest,
                  segments: ["shared", ^id, "page", _, "files"]
                }} = Aqua.thread_canvas(who.ctx, id)
      end
    end
  end
end

defmodule Aqua.ThreadListMarksTwoCyfrsTest do
  @moduledoc """
  The crew's reads of marked seats (`Sanctum.SharedThreads.marked_athanors/1`
  and `marked/2`, decisions.md §20) answer the marks of their own CYFR
  alone: a marked seat of another CYFR, its athanor of the same id among
  them, is not answered.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    Arca.Cache.init()
    :ok
  end

  # A person owning the athanor `athanor` in `instance`'s CYFR, seated in a
  # thread there with both toggles on, and a send's marks on their seat.
  defp marked!(instance, athanor) do
    user = Prima.UUID7.generate_id(Prima.PersonId.prefix())
    Arca.Test.Actor.ensure_athanor_row(athanor, owner_user_id: user, instance: instance)
    system = Prima.Actor.system(instance)
    {:ok, thread} = Arca.SharedThreads.create(system, %{title: "Board", created_by: user})

    {:ok, _} = Arca.SharedThreadMembers.tell_aqua(system, thread.id, user, true)

    {:ok, :ok} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.locking_transaction(fn ->
          Arca.SharedThreads.lock!(thread.id)
          Arca.SharedThreadMembers.mark!(thread.id, %{seq: 1, revision: 2})
        end)
      end)

    thread.id
  end

  test "each CYFR's crew is answered its own marked athanors and seats, never another's" do
    a = Instances.a()
    b = Instances.b()
    n = System.unique_integer([:positive])
    only_a = "ath_marks_a_#{n}"
    only_b = "ath_marks_b_#{n}"
    a_thread = marked!(a, only_a)
    b_thread = marked!(b, only_b)

    assert {:ok, in_a} = Sanctum.SharedThreads.marked_athanors(a)
    assert only_a in in_a
    refute only_b in in_a

    assert {:ok, in_b} = Sanctum.SharedThreads.marked_athanors(b)
    assert only_b in in_b
    refute only_a in in_b

    assert {:ok, [%{thread_id: ^a_thread, told_seq: 1, told_revision: 2}]} =
             Sanctum.SharedThreads.marked(a, only_a)

    assert {:ok, []} = Sanctum.SharedThreads.marked(a, only_b)
    assert {:ok, [%{thread_id: ^b_thread}]} = Sanctum.SharedThreads.marked(b, only_b)
    assert {:ok, []} = Sanctum.SharedThreads.marked(b, only_a)
  end
end
