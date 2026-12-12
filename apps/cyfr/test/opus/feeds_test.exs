# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.FeedsTest do
  @moduledoc """
  A feed's engine: a feed fires through the scheduler as a schedule does,
  from its first occurrence on, under a seq it claims at fire. Its result
  is the run's output as the run answered it, nothing unwrapped, kept only
  when it is JSON, within its bound and shape, claimed after the result it
  replaces, and written by a member that still owns its slot; a refused
  result is named by its reason and path, never by its content. A feed's
  writes are held to its athanor, and a feed announces no schedule
  completion and no schedule update. A fire publishes an accepted result
  on the athanor's feeds topic once its accept committed, and a refused,
  stale or fenced-off result publishes nothing. A press of a picked action
  runs with the value it was pressed with, and is refused without one.

  The fires run through the real scheduler path with the scripted worker
  service the scheduler's own suite uses: everything but the reagent is
  real.
  """

  # Starts the scheduler, takes a slot through `Arca.ControlPlane` (the
  # suite's CYFR's cached standing) and switches the claimant on for the
  # ownership cases; each restores what it changed.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Arca.Schemas.CronSchedule, as: ScheduleRow
  alias Arca.Test.SuiteBoot
  alias Opus.Feeds
  alias Opus.Schedules.{Provider, Scheduler}
  alias Cyfr.Bus.{FeedPublished, ScheduleCompleted}
  alias Cyfr.Test.ScriptedWorker

  @reference "r:local.markets"
  @pinned "r:local.markets:1.0.0"
  # The shape of the bound function's result.
  @price %{
    "type" => "object",
    "fields" => %{"price" => %{"type" => "number"}},
    "required" => ["price"]
  }
  @vectors_path Path.expand("../../../../tests/fixtures/feed.json", __DIR__)
  @external_resource @vectors_path

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    test_path = Path.join(System.tmp_dir!(), "feeds_#{System.unique_integer([:positive])}")
    keys = [cyfr: :cron_scheduler_enabled, cyfr: :locus_runtime_workers, arca: :test_storage]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:cyfr, :cron_scheduler_enabled, true)

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      ScriptedWorker.workers(@reference, prev[{:cyfr, :locus_runtime_workers}])
    )

    Application.put_env(:arca, :test_storage, {:local, test_path})
    {ctx, _person} = Sanctum.TestContext.person!(Sanctum.TestContext.local())

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    published!(ctx)
    {:ok, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  describe "a fire" do
    test "runs through the scheduler at once, claims its seq, and keeps an accepted result",
         %{ctx: ctx, actor: actor} do
      script!([%{"price" => 42.5}, %{"price" => 42.5}])
      watch_outcomes(actor)
      scheduler!()

      binding = feed_binding("btc")
      {:ok, feed} = bind(actor, binding)
      Scheduler.add(SuiteBoot.instance(), feed.id)

      # A schedule beside it fires as every schedule does: its completion
      # and its schedule updates are announced.
      schedule = create_schedule(ctx, "btc")
      Scheduler.add(SuiteBoot.instance(), schedule.id)

      wait_until(fn -> match?([%{state: "completed"}], occurrences(actor, feed.id)) end)
      wait_until(fn -> match?([%{state: "completed"}], occurrences(actor, schedule.id)) end)

      assert {:ok, %{feed_fire_seq: 1, feed_result_seq: 1, run_count: 1} = row} =
               CronSchedule.get_feed(actor, feed.id)

      # The result is the run's output, as the run answered it.
      assert {:ok, %{"price" => 42.5}} == Prima.Json.decode(row.feed_result)
      assert %DateTime{} = row.feed_result_at
      # The claim moved the cursor along the feed's cron.
      assert DateTime.compare(row.next_run_at, feed.next_run_at) == :gt

      assert {:ok, %{binding_id: id, feed_result_seq: 1, result: %{"price" => 42.5}}} =
               listed(ctx, feed.id)

      assert id == feed.id

      # The run is the binding's call, its function and arguments, under its
      # pinned version, as a scheduled fire.
      assert Enum.any?(ScriptedWorker.calls(), &(&1.input == Prima.Feed.input(binding)))
      [%{execution_id: execution_id}] = occurrences(actor, feed.id)

      assert [%{schedule_id: schedule_id, caller: caller}] =
               Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.id == ^execution_id))

      assert schedule_id == feed.id
      # A feed is a row of the schedules' table, and its run names it as
      # a schedule's names that schedule.
      assert caller == "schedule:" <> feed.id
      [%{execution_id: scheduled}] = occurrences(actor, schedule.id)

      assert Arca.Repo.get!(Arca.Schemas.Execution, scheduled).caller ==
               "schedule:" <> schedule.id

      # The schedule's completion is the athanor's one: a feed's fire
      # announces none.
      assert_receive %ScheduleCompleted{athanor_id: completed}, 10_000
      assert completed == actor.athanor_id
      assert_receive %Cyfr.Bus.Schedules{schedule_id: updated}, 10_000
      assert updated == schedule.id
      assert_receive {:schedule_outcome, [:cyfr, :schedules, :completed], %{schedule_id: _}}

      # Both runs' tasks have ended and the scheduler heard them: all they said is here.
      wait_until(fn -> :sys.get_state(Scheduler).tasks == %{} end)
      refute_received %ScheduleCompleted{}
      refute_received %Cyfr.Bus.Schedules{schedule_id: ^id}
    end

    test "a refused result is recorded as the occurrence's error, never by its content",
         %{actor: actor} do
      script!([%{"price" => "a secret quote"}])
      watch_outcomes(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))

      # The failure is logged, then announced, after the occurrence's end
      # committed: the capture holds until the announcement.
      {reason, log} =
        with_log(fn ->
          scheduler!()
          wait_until(fn -> match?([%{state: "failed"}], occurrences(actor, feed.id)) end)

          assert_receive {:schedule_outcome, [:cyfr, :schedules, :failed], %{reason: reason}},
                         10_000

          reason
        end)

      assert {:ok,
              %{
                feed_fire_seq: 1,
                feed_result_seq: 0,
                feed_result: nil,
                run_count: 0,
                error_count: 1
              }} = CronSchedule.get_feed(actor, feed.id)

      # The run itself completed: the refusal is the feed's.
      [%{execution_id: execution_id}] = occurrences(actor, feed.id)

      assert [%{status: "completed"}] =
               Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.id == ^execution_id))

      assert {:invalid_argument, sentence} = reason
      assert sentence =~ ~s(type at "/price")
      refute inspect(reason) =~ "a secret quote"

      assert log =~ ~s(type at "/price")
      refute log =~ "a secret quote"
    end

    test "a failed run fails its occurrence, as any run's failure does, and writes no result",
         %{actor: actor} do
      # A run that fails has no result for the feed's acceptance to see: the
      # run's failure is the occurrence's.
      script!([{:error, "slow down"}])
      watch_outcomes(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))

      capture_log(fn ->
        scheduler!()
        wait_until(fn -> match?([%{state: "failed"}], occurrences(actor, feed.id)) end)

        wait_until(fn ->
          match?({:ok, %{error_count: 1}}, CronSchedule.get_feed(actor, feed.id))
        end)
      end)

      assert {:ok, %{feed_fire_seq: 1, feed_result_seq: 0, feed_result: nil, run_count: 0}} =
               CronSchedule.get_feed(actor, feed.id)

      [%{execution_id: execution_id}] = occurrences(actor, feed.id)

      assert [%{status: "failed"}] =
               Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.id == ^execution_id))

      assert_receive {:schedule_outcome, [:cyfr, :schedules, :failed], %{reason: reason}}, 10_000
      refute match?({:invalid_argument, "feed result refused" <> _}, reason)
    end

    test "of a reagent whose last version stopped registering fails naming the version, and fires well once it is back",
         %{ctx: ctx, actor: actor} do
      script!([%{"price" => 7.0}])
      watch_outcomes(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))

      # Its version's folder deleted, as the Files page deletes one: the
      # reagent stops registering, and nothing of its person's goes with it.
      unit = Compendium.EntryPath.version_dir("r", "local", "markets", "1.0.0")
      :ok = Arca.delete_tree(Sanctum.Context.actor(ctx), unit)
      assert {:error, :not_found} = Compendium.Registry.get(ctx, "markets", "1.0.0", "local", "r")
      assert {:ok, %{status: "active"}} = CronSchedule.get_feed(actor, feed.id)

      scheduler = scheduler!()

      capture_log(fn ->
        wait_until(fn -> match?([%{state: "failed"}], occurrences(actor, feed.id)) end)
      end)

      assert_receive {:schedule_outcome, [:cyfr, :schedules, :failed], %{reason: reason}},
                     10_000

      assert Sanctum.Refusals.render(reason) == "Entry not found: #{@pinned}"
      assert {:ok, %{status: "active", feed_result: nil}} = CronSchedule.get_feed(actor, feed.id)

      # The same version registered again: the next fire runs it, with
      # nothing done to the feed.
      published!(ctx)
      due = DateTime.add(DateTime.utc_now(), -5, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^feed.id),
          set: [next_run_at: due]
        )

      send(scheduler, {:fire, SuiteBoot.instance(), feed.id})

      wait_until(fn ->
        match?({:ok, %{feed_result_seq: seq}} when seq > 0, CronSchedule.get_feed(actor, feed.id))
      end)

      assert {:ok, %{status: "active"} = row} = CronSchedule.get_feed(actor, feed.id)
      assert {:ok, %{"price" => 7.0}} == Prima.Json.decode(row.feed_result)
    end

    test "an earlier-started result never replaces a later one", %{ctx: ctx, actor: actor} do
      script!([{:probe, self()}, %{"price" => 1.0}])
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()

      # The fire has claimed its seq and its run is in flight.
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      assert {:ok, %{feed_fire_seq: 1, feed_result_seq: 0}} =
               CronSchedule.get_feed(actor, feed.id)

      # A refresh starts after it, claims the next seq and finishes first.
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      assert {:ok, 2} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert {:ok, %{"revision" => 2}} = Feeds.accept(ctx, feed.id, 2, answer(2.0), slot)

      task = running_task()
      ref = Process.monitor(task)
      send(worker, :continue)
      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      _ = :sys.get_state(scheduler)

      # The fire's result was stale: its occurrence completed and its run
      # is recorded, and the refresh's result stands.
      assert [%{state: "completed"}] = occurrences(actor, feed.id)

      assert {:ok, %{feed_result_seq: 2, run_count: 1, error_count: 0} = row} =
               CronSchedule.get_feed(actor, feed.id)

      assert {:ok, %{"price" => 2.0}} == Prima.Json.decode(row.feed_result)
    end

    test "an older fire's invalid result is stale, so its occurrence completes and records no error",
         %{ctx: ctx, actor: actor} do
      script!([{:probe, self()}, %{"price" => "not a number"}])
      watch_outcomes(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      # A refresh claims the next seq and is accepted while the fire runs.
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      assert {:ok, 2} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert {:ok, %{"revision" => 2}} = Feeds.accept(ctx, feed.id, 2, answer(2.0), slot)

      task = running_task()
      ref = Process.monitor(task)
      send(worker, :continue)
      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      _ = :sys.get_state(scheduler)

      # The fire's output would be refused for its shape, but its seq is
      # stale first: the occurrence completes, the run is recorded, no
      # error is.
      assert [%{state: "completed"}] = occurrences(actor, feed.id)

      assert {:ok, %{feed_result_seq: 2, run_count: 1, error_count: 0} = row} =
               CronSchedule.get_feed(actor, feed.id)

      assert {:ok, %{"price" => 2.0}} == Prima.Json.decode(row.feed_result)
      assert_received {:schedule_outcome, [:cyfr, :schedules, :completed], _}
      refute_received {:schedule_outcome, [:cyfr, :schedules, :failed], _}
    end

    test "a fire whose member lost its slot during the run writes nothing for its invalid result",
         %{actor: actor} do
      slot = claimant!()
      script!([{:probe, self()}, %{"price" => "not a number"}])
      watch_outcomes(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000
      assert {:ok, %{feed_fire_seq: 1}} = CronSchedule.get_feed(actor, feed.id)

      # A successor takes the slot over while the run is in flight; this
      # member still believes it holds it, so only the acceptance's own
      # check stands between it and the row.
      take_over!(slot)

      task = running_task()
      ref = Process.monitor(task)

      log =
        capture_log(fn ->
          send(worker, :continue)
          assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
          _ = :sys.get_state(scheduler)
        end)

      # The output would be refused for its shape, but the slot is checked
      # first: nothing is written, and the occurrence is left to recovery.
      assert log =~ "no longer holds the lease"
      assert [%{state: "started"}] = occurrences(actor, feed.id)

      assert {:ok, %{feed_result_seq: 0, feed_result: nil, run_count: 0, error_count: 0}} =
               CronSchedule.get_feed(actor, feed.id)

      refute_received {:schedule_outcome, _, _}
    end

    test "a member that lost its slot claims no feed's occurrence: it defers, writing nothing",
         %{actor: actor} do
      slot = claimant!()
      script!([%{"price" => 1.0}])
      watch_outcomes(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))

      # A successor takes the slot over before the first fire; this
      # member's cached standing still says it holds it, so the scheduler
      # fires, and only the claim's own check stands between it and the row.
      take_over!(slot)
      assert Arca.ControlPlane.held?(SuiteBoot.instance())

      scheduler = scheduler!()

      # The fire was answered `:not_owner` and deferred, as a lost
      # generation defers: the occurrence is looked at again later, its
      # timer a recheck a tick or more away rather than the fire it was
      # loaded with, and the deferral's own pass, a tick away, fires before
      # the one the scheduler's start asked for two ticks away.
      wait_until(fn ->
        case timer(scheduler, feed.id) do
          {timer, _armed_for, _cyfr} -> (Process.read_timer(timer) || 0) > 15_000
          nil -> false
        end
      end)

      state = :sys.get_state(scheduler)
      assert Process.read_timer(state.recovery_ref) <= 30_000

      assert occurrences(actor, feed.id) == []
      assert {:ok, row} = CronSchedule.get_for_daemon(SuiteBoot.instance(), feed.id)
      assert DateTime.compare(row.next_run_at, feed.next_run_at) == :eq
      assert %{feed_fire_seq: 0, run_count: 0, error_count: 0} = row
      assert ScriptedWorker.calls() == []
      refute_received {:schedule_outcome, _, _}
    end

    test "a feed created and removed before its first claim leaves no occurrence and no run",
         %{actor: actor} do
      script!([%{"price" => 1.0}])
      {:ok, feed} = bind(actor, feed_binding("btc"))
      assert {:ok, _} = CronSchedule.remove_feed(actor, feed.id)

      scheduler = scheduler!()
      Scheduler.remove(SuiteBoot.instance(), feed.id)
      Scheduler.add(SuiteBoot.instance(), feed.id)
      # A timer armed before the removal fires into a removed row.
      send(scheduler, {:fire, SuiteBoot.instance(), feed.id})
      _ = :sys.get_state(scheduler)

      assert occurrences(actor, feed.id) == []

      assert [] =
               Arca.Repo.all(
                 from(o in Arca.Schemas.ScheduleOccurrence, where: o.schedule_id == ^feed.id)
               )

      assert ScriptedWorker.calls() == []
      assert [] = Arca.Repo.all(Arca.Schemas.Execution)

      assert {:ok, %{feed_fire_seq: 0}} =
               CronSchedule.get_for_daemon(SuiteBoot.instance(), feed.id)
    end
  end

  describe "a fire's publication" do
    test "broadcast only after commit: the event is seen once the row holds the result", %{
      actor: actor
    } do
      script!([%{"price" => 42.5}])
      {:ok, feed} = bind(actor, feed_binding("btc"))
      test = self()

      # A subscriber that reads the row the moment it hears the event.
      spawn_link(fn ->
        :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.feeds(actor))
        send(test, :watching)

        receive do
          %FeedPublished{} = published ->
            {:ok, row} = CronSchedule.get_feed(actor, published.binding)
            send(test, {:heard, published, row})
        end
      end)

      assert_receive :watching
      scheduler!()

      assert_receive {:heard, published, row}, 10_000
      assert published.binding == feed.id
      assert %FeedPublished{feed: "btc", revision: 1, result: %{"price" => 42.5}} = published
      assert %{feed_result_seq: 1} = row
      assert {:ok, %{"price" => 42.5}} == Prima.Json.decode(row.feed_result)

      assert published.at ==
               DateTime.to_iso8601(DateTime.shift_zone!(row.feed_result_at, "Etc/UTC"))

      # The display part of the binding, never its arguments.
      assert published.actions == [%{"name" => "refresh", "label" => "Refresh"}]
      refute inspect(published) =~ "BTC"
    end

    test "a refused result publishes nothing", %{actor: actor} do
      script!([%{"price" => "not a number"}])
      watch_feeds(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))

      capture_log(fn ->
        scheduler!()
        wait_until(fn -> match?([%{state: "failed"}], occurrences(actor, feed.id)) end)
      end)

      # A publish is sent before the occurrence ends, so none was.
      refute_received %FeedPublished{}
    end

    test "a stale result publishes nothing", %{ctx: ctx, actor: actor} do
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_feeds(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      # A later claim's result is accepted while the fire runs; accepting
      # alone publishes nothing, the press or fire that accepted does.
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, 2} = CronSchedule.claim_feed_seq(actor, feed.id)
      {:ok, _envelope} = Feeds.accept(ctx, feed.id, 2, answer(2.0), slot)

      task = running_task()
      ref = Process.monitor(task)
      send(worker, :continue)
      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      _ = :sys.get_state(scheduler)

      assert [%{state: "completed"}] = occurrences(actor, feed.id)
      refute_received %FeedPublished{}
    end

    test "a stale member's accepted-looking result publishes nothing", %{actor: actor} do
      slot = claimant!()
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_feeds(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      # Taken over while the run is in flight: the result is valid, and
      # only the acceptance's own fence refuses it.
      take_over!(slot)
      task = running_task()
      ref = Process.monitor(task)

      capture_log(fn ->
        send(worker, :continue)
        assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
        _ = :sys.get_state(scheduler)
      end)

      assert {:ok, %{feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, feed.id)

      refute_received %FeedPublished{}
    end
  end

  describe "a fire's other ends" do
    test "an accept answered :not_found, the feed removed during the run, completes and records no error",
         %{actor: actor} do
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_outcomes(actor)
      watch_feeds(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      assert {:ok, _removed} = CronSchedule.remove_feed(actor, feed.id)

      task = running_task()
      ref = Process.monitor(task)
      send(worker, :continue)
      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      _ = :sys.get_state(scheduler)

      assert [%{state: "completed"}] = occurrences(actor, feed.id)

      assert {:ok, %{status: "deleted", feed_result_seq: 0, feed_result: nil, error_count: 0}} =
               CronSchedule.get_for_daemon(SuiteBoot.instance(), feed.id)

      assert_received {:schedule_outcome, [:cyfr, :schedules, :completed], %{schedule_id: id}}
      assert id == feed.id
      refute_received {:schedule_outcome, [:cyfr, :schedules, :failed], _}
      refute_received %FeedPublished{}
    end

    test "an accept the store refuses otherwise (:unclaimed) fails the occurrence and records it",
         %{actor: actor} do
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_outcomes(actor)
      watch_feeds(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      # The claimed seq no longer reads as claimed when the run answers.
      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^feed.id),
          set: [feed_fire_seq: 0]
        )

      task = running_task()
      ref = Process.monitor(task)

      capture_log(fn ->
        send(worker, :continue)
        assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
        _ = :sys.get_state(scheduler)
      end)

      assert [%{state: "failed"}] = occurrences(actor, feed.id)

      assert {:ok, %{feed_result_seq: 0, feed_result: nil, run_count: 0, error_count: 1}} =
               CronSchedule.get_feed(actor, feed.id)

      assert_received {:schedule_outcome, [:cyfr, :schedules, :failed], %{reason: :unclaimed}}
      refute_received %FeedPublished{}
    end

    test "a seq claim refused :not_found, the feed removed after its occurrence was claimed, fails it",
         %{actor: actor} do
      script!([%{"price" => 1.0}])
      watch_outcomes(actor)
      watch_feeds(actor)
      {:ok, feed} = bind(actor, feed_binding("btc"))

      # Loaded with its first occurrence an hour away, so the scheduler
      # starts idle.
      later = DateTime.add(DateTime.utc_now(), 3_600, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^feed.id),
          set: [next_run_at: later]
        )

      scheduler = scheduler!()
      _ = :sys.get_state(scheduler)

      # The run's task cannot start while the task supervisor is held: the
      # fire claims its occurrence and waits there, and the feed is removed
      # before its task claims a seq.
      tasks = Process.whereis(Opus.Schedules.TaskSupervisor)
      :ok = :sys.suspend(tasks)
      on_exit(fn -> if Process.alive?(tasks), do: :sys.resume(tasks) end)

      due = DateTime.add(DateTime.utc_now(), -5, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^feed.id),
          set: [next_run_at: due]
        )

      send(scheduler, {:fire, SuiteBoot.instance(), feed.id})
      wait_until(fn -> match?([%{state: "claimed"}], occurrences(actor, feed.id)) end)
      assert {:ok, _removed} = CronSchedule.remove_feed(actor, feed.id)

      capture_log(fn ->
        :ok = :sys.resume(tasks)
        wait_until(fn -> match?([%{state: "failed"}], occurrences(actor, feed.id)) end)

        wait_until(fn ->
          match?(
            {:ok, %{error_count: 1}},
            CronSchedule.get_for_daemon(SuiteBoot.instance(), feed.id)
          )
        end)
      end)

      assert [%{state: "failed", execution_id: nil}] = occurrences(actor, feed.id)

      assert {:ok, %{status: "deleted", feed_fire_seq: 0, run_count: 0, error_count: 1}} =
               CronSchedule.get_for_daemon(SuiteBoot.instance(), feed.id)

      assert ScriptedWorker.calls() == []

      # Announced after the end committed, so it may still be on its way.
      assert_receive {:schedule_outcome, [:cyfr, :schedules, :failed], %{reason: :not_found}},
                     10_000

      refute_received %FeedPublished{}
    end
  end

  describe "accept/5" do
    test "an accepted result answers the envelope of the row it wrote, never the arguments", %{
      ctx: ctx,
      actor: actor
    } do
      binding = feed_binding("btc")
      {:ok, feed} = bind(actor, binding)
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, seq} = CronSchedule.claim_feed_seq(actor, feed.id)

      assert {:ok, envelope} = Feeds.accept(ctx, feed.id, seq, answer(5), slot)
      {:ok, row} = CronSchedule.get_feed(actor, feed.id)

      assert envelope ==
               Prima.Feed.envelope(
                 feed.id,
                 binding,
                 row.feed_result_seq,
                 row.feed_result_at,
                 %{"price" => 5}
               )

      assert envelope |> Map.keys() |> Enum.sort() ==
               ~w(actions at binding feed label result revision)

      refute inspect(envelope) =~ "BTC"
    end

    test "a result outside its shape changes nothing", %{ctx: ctx, actor: actor} do
      {:ok, feed} = bind(actor, feed_binding("btc"))
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, seq} = CronSchedule.claim_feed_seq(actor, feed.id)
      # The bound is the result's.
      pad = String.duplicate("x", Prima.Feed.result_max_bytes())
      oversized = %{"price" => 1, "pad" => pad}

      # A binary is a JSON string result, never text to decode, and a
      # number a number: each is held to the shape as it is.
      for {output, refusal} <- [
            {%{"price" => "high"}, %{path: "/price", reason: "type"}},
            {%{"price" => 1, "extra" => true}, %{path: "/extra", reason: "unknown_field"}},
            {%{}, %{path: "/price", reason: "required"}},
            {"not json", %{path: "", reason: "type"}},
            {42, %{path: "", reason: "type"}},
            {answer({1, 2}), %{path: "", reason: "json"}},
            {oversized, %{path: "", reason: "size"}}
          ] do
        assert {:error, {:refused, ^refusal}} = Feeds.accept(ctx, feed.id, seq, output, slot)
      end

      assert {:ok, %{feed_result_seq: 0, feed_result: nil, feed_result_at: nil}} =
               CronSchedule.get_feed(actor, feed.id)

      # A seq nobody claimed is refused as it is, and writes nothing.
      assert {:error, :unclaimed} = Feeds.accept(ctx, feed.id, seq + 1, answer(1), slot)

      # The result is the output as the run answered it.
      assert {:ok, %{"revision" => ^seq, "result" => %{"price" => 3}}} =
               Feeds.accept(ctx, feed.id, seq, answer(3), slot)

      assert {:ok, %{result: %{"price" => 3}, feed_result_seq: ^seq}} = listed(ctx, feed.id)
      assert {:error, :stale} = Feeds.accept(ctx, feed.id, seq, answer(4), slot)
    end

    test "a result is kept as answered: one shaped like an envelope is held to the shape",
         %{ctx: ctx, actor: actor} do
      {:ok, feed} = bind(actor, feed_binding("btc"))
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, seq} = CronSchedule.claim_feed_seq(actor, feed.id)

      # Nothing unwraps a result: an object of `status` and `data` is a
      # result like any other, refused by the shape alone, whatever its
      # status.
      for output <- [
            %{"status" => 503, "data" => %{"price" => 1}},
            %{"status" => 200, "data" => %{"price" => 1}}
          ] do
        assert {:error, {:refused, %{path: "/data", reason: "unknown_field"}}} =
                 Feeds.accept(ctx, feed.id, seq, output, slot),
               "#{inspect(output)} was not refused by its shape"
      end

      assert {:ok, %{feed_result_seq: 0, feed_result: nil, feed_result_at: nil}} =
               CronSchedule.get_feed(actor, feed.id)

      # Under a shape that takes any JSON, the same object is the result,
      # kept whole.
      kept = %{"status" => 503, "data" => %{"price" => 1}}
      {:ok, whole} = bind(actor, feed_binding("whole", %{"type" => "json"}))
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, whole.id)
      assert {:ok, %{"result" => ^kept}} = Feeds.accept(ctx, whole.id, 1, kept, slot)
      assert {:ok, %{result: ^kept}} = listed(ctx, whole.id)
    end

    test "a stale member writes no result", %{ctx: ctx, actor: actor} do
      # The slot the claim was made under, which the acceptance is fenced by.
      slot = claimant!()
      {:ok, feed} = bind(actor, feed_binding("btc"))
      {:ok, seq} = CronSchedule.claim_feed_seq(actor, feed.id)

      take_over!(slot)

      assert {:error, :not_owner} = Feeds.accept(ctx, feed.id, seq, answer(1), slot)

      assert {:ok, %{feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, feed.id)
    end

    test "the slot is checked first: a stale member's invalid result is :not_owner", %{
      ctx: ctx,
      actor: actor
    } do
      slot = claimant!()
      {:ok, feed} = bind(actor, feed_binding("btc"))
      {:ok, seq} = CronSchedule.claim_feed_seq(actor, feed.id)
      take_over!(slot)

      for output <- invalid_outputs() do
        assert {:error, :not_owner} = Feeds.accept(ctx, feed.id, seq, output, slot),
               "#{inspect(output)} was not answered :not_owner"
      end

      assert {:ok, %{feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, feed.id)
    end

    test "the seq is checked before the result: an older invalid result is :stale", %{
      ctx: ctx,
      actor: actor
    } do
      {:ok, feed} = bind(actor, feed_binding("btc"))
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, feed.id)
      {:ok, 2} = CronSchedule.claim_feed_seq(actor, feed.id)
      {:ok, _envelope} = Feeds.accept(ctx, feed.id, 2, answer(2), slot)

      for output <- invalid_outputs(), seq <- [1, 2] do
        assert {:error, :stale} = Feeds.accept(ctx, feed.id, seq, output, slot),
               "#{inspect(output)} at seq #{seq} was not answered :stale"
      end

      # And an unclaimed seq is answered as one, whatever it carries.
      assert {:error, :unclaimed} = Feeds.accept(ctx, feed.id, 3, "not json", slot)

      assert {:ok, %{result: %{"price" => 2}, feed_result_seq: 2}} = listed(ctx, feed.id)
    end
  end

  describe "the cap" do
    test "the schedule cap counts schedules only", %{ctx: ctx, actor: actor} do
      Cyfr.Test.Settings.put("max_schedules_per_athanor", 3)
      for i <- 1..2, do: {:ok, _} = bind(actor, feed_binding("feed-#{i}"), 2)

      for i <- 1..3 do
        assert {:ok, _} = Provider.handle("schedule", ctx, schedule_args("cap-#{i}"))
      end

      assert {:error, "Schedule limit reached (3 per athanor)"} =
               Provider.handle("schedule", ctx, schedule_args("cap-4"))

      # And the feeds' bound counts feeds only, beside three schedules.
      assert {:error, :feed_cap} = bind(actor, feed_binding("feed-3"), 2)
      assert {:ok, 3} = Arca.Test.CronSlots.occupied(actor, "schedule")
      assert {:ok, 2} = Arca.Test.CronSlots.occupied(actor, "feed")
    end
  end

  describe "a member that lost its slot after admission" do
    setup do
      {:ok, slot: claimant!()}
    end

    test "create refuses a member that lost its slot after admission", %{actor: actor, slot: slot} do
      take_over!(slot)
      assert Arca.ControlPlane.held?(SuiteBoot.instance())

      assert {:error, :not_owner} = bind(actor, feed_binding("btc"))
      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    test "a seq claim refuses a member that lost its slot after admission", %{
      actor: actor,
      slot: slot
    } do
      {:ok, feed} = bind(actor, feed_binding("btc"))
      take_over!(slot)

      assert {:error, :not_owner} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert {:ok, %{feed_fire_seq: 0}} = CronSchedule.get_feed(actor, feed.id)
    end

    test "removal refuses a member that lost its slot after admission", %{
      actor: actor,
      slot: slot
    } do
      {:ok, feed} = bind(actor, feed_binding("btc"))
      take_over!(slot)

      assert {:error, :not_owner} = CronSchedule.remove_feed(actor, feed.id)
      assert {:ok, %{status: "active"}} = CronSchedule.get_feed(actor, feed.id)
    end
  end

  describe "another athanor" do
    test "another athanor's actor reads, claims, accepts and removes nothing by a feed id", %{
      ctx: ctx,
      actor: actor
    } do
      {:ok, feed} = bind(actor, feed_binding("btc"))
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, feed.id)

      foreign_ctx = %{ctx | athanor_id: "ath_other", user_id: "local|local|stranger"}
      foreign = Sanctum.Context.actor(foreign_ctx)

      assert {:ok, []} = Feeds.list(foreign_ctx)
      assert {:error, :not_found} = listed(foreign_ctx, feed.id)
      assert {:error, :not_found} = CronSchedule.claim_feed_seq(foreign, feed.id)
      assert {:error, :not_found} = Feeds.accept(foreign_ctx, feed.id, 1, answer(1), slot)

      assert {:error, :not_found} =
               CronSchedule.accept_feed_result(foreign, feed.id, 1, ~s({"price":1}), slot)

      assert {:error, :not_found} = CronSchedule.remove_feed(foreign, feed.id)

      assert {:ok, %{status: "active", feed_fire_seq: 1, feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, feed.id)
    end
  end

  describe "the outputs of tests/fixtures/feed.json" do
    test "every row answers as it states, its output given as the run's result", %{
      ctx: ctx,
      actor: actor
    } do
      %{"bindings" => %{"valid" => bindings}, "outputs" => %{"binding" => index, "rows" => rows}} =
        @vectors_path |> File.read!() |> Jason.decode!()

      # The section holds what it is said to: an accepted result and a
      # refused one.
      assert Enum.any?(rows, &Map.has_key?(&1, "accepted"))
      assert Enum.any?(rows, &Map.has_key?(&1, "refused"))

      {:ok, binding} = Prima.Feed.Binding.validate(Enum.at(bindings, index)["binding"])
      {:ok, feed} = bind(actor, binding)
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())

      for %{"why" => why, "output" => output} = row <- rows do
        {:ok, seq} = CronSchedule.claim_feed_seq(actor, feed.id)
        {:ok, before} = CronSchedule.get_feed(actor, feed.id)
        answer = Feeds.accept(ctx, feed.id, seq, output, slot)

        case row do
          %{"accepted" => data} ->
            assert match?({:ok, %{"revision" => ^seq}}, answer), "#{why}: #{inspect(answer)}"

            assert {:ok, %{feed_result: text, feed_result_seq: ^seq}} =
                     CronSchedule.get_feed(actor, feed.id)

            assert Prima.Json.decode(text) == {:ok, data}, why

          %{"refused" => refused} ->
            assert answer == {:error, {:refused, vector_refusal(refused)}}, why
            assert {:ok, after_refusal} = CronSchedule.get_feed(actor, feed.id)

            assert Map.take(after_refusal, [:feed_result, :feed_result_seq, :feed_result_at]) ==
                     Map.take(before, [:feed_result, :feed_result_seq, :feed_result_at]),
                   why
        end
      end
    end
  end

  describe "the picked inputs of tests/fixtures/feed.json" do
    test "a press with the row's picked value runs its input; without it, it runs nothing", %{
      ctx: ctx,
      actor: actor
    } do
      %{"bindings" => %{"valid" => bindings}, "inputs" => inputs} =
        @vectors_path |> File.read!() |> Jason.decode!()

      picked = for %{"pick" => _} = row <- inputs, do: row
      assert picked != []
      prism = Sanctum.TestContext.via(ctx, :prism)
      script!(for _ <- picked, do: %{})

      for {%{"why" => why, "binding" => index, "action" => at, "pick" => value} = row, n} <-
            Enum.with_index(picked) do
        {:ok, binding} = Prima.Feed.Binding.validate(Enum.at(bindings, index)["binding"])
        {:ok, feed} = bind(actor, %{binding | name: "picked-#{n}"})
        %Prima.Feed.Action{name: name, pick: arg} = Enum.at(binding.actions, at)
        before = length(ScriptedWorker.calls())

        assert Feeds.press(prism, feed.id, name, nil) ==
                 {:error, {:invalid_argument, "action #{name} takes a pick, which fills #{arg}"}},
               why

        assert length(ScriptedWorker.calls()) == before, why
        assert {:ok, %{status: "completed"}} = Feeds.press(prism, feed.id, name, value), why
        assert List.last(ScriptedWorker.calls()).input == row["input"], why
      end
    end
  end

  describe "the reads" do
    test "list/1 and get/2 answer each live feed by name with its binding and result", %{
      ctx: ctx,
      actor: actor
    } do
      eth = feed_binding("eth")
      {:ok, second} = bind(actor, eth)
      {:ok, first} = bind(actor, feed_binding("btc"))
      {:ok, removed} = bind(actor, feed_binding("gone"))
      {:ok, _} = CronSchedule.remove_feed(actor, removed.id)
      {:ok, slot} = Arca.ControlPlane.member_slot(SuiteBoot.instance())
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, second.id)
      {:ok, _envelope} = Feeds.accept(ctx, second.id, 1, answer(7), slot)

      assert {:ok,
              [
                %{binding_id: btc_id, feed_result_seq: 0, feed_result_at: nil, result: nil},
                %{
                  binding_id: eth_id,
                  binding: ^eth,
                  feed_result_seq: 1,
                  feed_result_at: %DateTime{},
                  result: %{"price" => 7}
                }
              ]} = Feeds.list(ctx)

      assert {btc_id, eth_id} == {first.id, second.id}
      assert {:ok, %{binding: ^eth}} = listed(ctx, second.id)
      assert {:error, :not_found} = listed(ctx, removed.id)
    end

    test "a row whose stored binding no longer reads is left out, named by its id only", %{
      ctx: ctx,
      actor: actor
    } do
      {:ok, kept} = bind(actor, feed_binding("btc"))
      {:ok, broken} = bind(actor, feed_binding("eth"))
      {:ok, not_json} = bind(actor, feed_binding("sol"))

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^broken.id),
          set: [feed_spec: ~s({"name":"eth","secret":"do-not-log"})]
        )

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^not_json.id),
          set: [feed_spec: "{"]
        )

      log =
        capture_log(fn ->
          assert {:ok, [%{binding_id: id}]} = Feeds.list(ctx)
          assert id == kept.id
          assert {:error, :not_found} = listed(ctx, broken.id)
        end)

      # Each line names the row and where its binding fails, never its text.
      assert log =~
               ~s|feed #{broken.id} has a stored binding that does not read (unknown_key at "/secret")|

      assert log =~ ~s|feed #{not_json.id} has a stored binding that does not read (json at "")|
      refute log =~ "do-not-log"
    end
  end

  # ---- helpers -----------------------------------------------------------------

  # The caller's athanor's live feed `binding_id`, as `Feeds.list/1` answers it.
  defp listed(ctx, binding_id) do
    with {:ok, feeds} <- Feeds.list(ctx) do
      case Enum.find(feeds, &(&1.binding_id == binding_id)) do
        nil -> {:error, :not_found}
        feed -> {:ok, feed}
      end
    end
  end

  # The markets reagent, registered: a feed runs it at once, on its
  # manifest.
  defp published!(ctx) do
    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "markets",
          version: "1.0.0"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )
  end

  defp feed_binding(name, result_shape \\ @price) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => @reference,
        "function" => "api#quote",
        "args" => %{"symbol" => String.upcase(name)},
        # The longest interval a feed takes: its mark comes once an hour
        # (`clear_of_mark!/0`).
        "interval_minutes" => 60,
        "result_shape" => result_shape,
        "actions" => [%{"name" => "refresh", "label" => "Refresh", "kind" => "refresh"}]
      })

    binding
  end

  # A run's answer of `price`: the result a scripted run completes with.
  defp answer(price), do: %{"price" => price}

  defp vector_refusal(%{"path" => path, "reason" => reason}), do: %{path: path, reason: reason}

  # Outputs each refused for its own bytes when slot and seq hold: past
  # the bound, outside the shape, a string or an object shaped like an
  # envelope among them.
  defp invalid_outputs do
    pad = String.duplicate("x", Prima.Feed.result_max_bytes())

    [
      "not json",
      %{"status" => 503, "data" => %{"price" => 1}},
      %{"price" => 1, "pad" => pad},
      %{"price" => "high"}
    ]
  end

  defp bind(actor, binding, cap \\ 1_000) do
    clear_of_mark!()

    CronSchedule.create_feed(actor, %{
      binding: binding,
      resolved_reference: @pinned,
      cap: cap
    })
  end

  defp create_schedule(ctx, name) do
    {:ok, schedule} =
      CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        name: name,
        cron_expression: Cyfr.Test.Cron.hourly_away(),
        reference: @pinned,
        resolved_reference: @pinned,
        # A reagent's schedule holds its call as its input.
        input: ~s({"function":"api#quote","args":{}}),
        next_run_at: DateTime.add(DateTime.utc_now(), -5, :second),
        cap: 1_000
      })

    schedule
  end

  # A feed's times are on the clock's grid, an hour apart for the test
  # feed, and the scheduler runs on the real clock: a feed bound just
  # before the hour is due again at the hour, and a case reading its one
  # occurrence meets two. A bind within `@mark_clear_ms` of the hour waits
  # it out. That is the longest span from a bind to a case's last
  # assertion, read from the case's own bounds: "runs through the
  # scheduler at once", two `wait_until` of 2 s, two `assert_receive` of
  # 10 s, one of 100 ms and one more `wait_until`, 26.1 s.
  @mark_ms 3_600_000
  @mark_clear_ms 26_200

  defp clear_of_mark! do
    left = @mark_ms - rem(System.os_time(:millisecond), @mark_ms)
    # sleep-ok: the scheduler's clock is the real one; the mark is waited out, not polled.
    if left < @mark_clear_ms, do: Process.sleep(left + 100)
    :ok
  end

  defp schedule_args(name) do
    %{
      "action" => "create",
      "name" => name,
      "cron_expression" => "0 * * * *",
      "reference" => @pinned,
      "input" => %{"function" => "api#quote", "args" => %{}}
    }
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @reference, script: items})

  defp scheduler!, do: start_supervised!(Scheduler)

  defp occurrences(actor, schedule_id) do
    {:ok, rows} = ScheduleOccurrences.list(actor, schedule_id)
    rows
  end

  defp running_task do
    [pid] =
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Opus.Schedules.TaskSupervisor),
          is_pid(pid),
          do: pid

    pid
  end

  # The outcomes the scheduler emits, with their metadata, the committed
  # completions on the global topic, and the athanor's schedule updates.
  defp watch_outcomes(actor) do
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [[:cyfr, :schedules, :completed], [:cyfr, :schedules, :failed]],
      fn event, _measurements, metadata, test ->
        send(test, {:schedule_outcome, event, metadata})
      end,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)
    :ok = Cyfr.Bus.subscribe_global(SuiteBoot.instance(), Cyfr.Bus.schedule_completions())
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))
  end

  # The athanor's feeds topic, heard by the case itself.
  defp watch_feeds(actor), do: :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.feeds(actor))

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none, which would leave a
  # write's live check nothing to check.
  defp claimant! do
    instance = SuiteBoot.instance()
    :ok = Cyfr.Test.Lease.keep!(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-feeds-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance)
    slot
  end

  # A successor takes the slot over after this member read it: this member
  # still believes it holds it, so only a write's own live check stands
  # between it and the row.
  defp take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [owner: node <> "#boot_b", generation: generation + 1]
      )

    :ok
  end

  # The scheduler's timer of the suite's CYFR's schedule `id`.
  defp timer(scheduler, id),
    do: :sys.get_state(scheduler).timers[{Arca.Test.SuiteBoot.instance().id, id}]
end

defmodule Opus.FeedsRaceTest do
  @moduledoc """
  Binds racing for an athanor's last feed slots, on connections of their
  own: inside the sandbox one shared connection would serialize them.
  SQLite's one write lock admits one transaction at a time, so they race
  as concurrent processes. The case works in an athanor of its own, whose
  rows it deletes when it ends.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.CronSchedule
  alias Ecto.Adapters.SQL.Sandbox

  @binds 16
  @cap 10

  setup do
    athanor = "ath_feeds_race_#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(
          from(s in Arca.Schemas.CronSchedule, where: s.athanor_id == ^athanor)
        )

        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor))
      end)
    end)

    {:ok, actor: Arca.Test.Actor.local(athanor_id: athanor)}
  end

  test "concurrent binds stop at the cap", %{actor: actor} do
    cap = @cap

    bind = fn name ->
      Task.async(fn ->
        unboxed(fn ->
          CronSchedule.create_feed(actor, %{
            binding: feed_binding(name),
            resolved_reference: "r:local.markets:1.0.0",
            cap: cap
          })
        end)
      end)
    end

    answers = for(i <- 1..@binds, do: bind.("race-#{i}")) |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.count(answers, &match?({:ok, _}, &1)) == cap
    assert Enum.count(answers, &(&1 == {:error, :feed_cap})) == @binds - cap
    assert {:ok, ^cap} = unboxed(fn -> Arca.Test.CronSlots.occupied(actor, "feed") end)
  end

  defp feed_binding(name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    binding
  end

  # Bound to the suite's CYFR, so the repo's calls, and the sandbox's own,
  # reach its pool from any process.
  defp unboxed(fun),
    do:
      Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn ->
        Sandbox.unboxed_run(Arca.Repo, fun)
      end)
end
