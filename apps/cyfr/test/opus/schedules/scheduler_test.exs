# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.SchedulerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait
  import Cyfr.Test.Cron, only: [hourly_away: 0, daily_away: 0]

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Arca.Schemas.CronSchedule, as: ScheduleRow
  alias Cyfr.Bus.ScheduleCompleted
  alias Opus.Schedules.{Cron, Scheduler}
  alias Cyfr.Test.ScriptedWorker
  alias Prima.Test.AuthorityFixtures
  alias Sanctum.Test.ConsentFixtures

  @reference "r:local.test"
  @profile_id "prof_test"
  # The call a schedule of the test reagent runs: its input (`Prima.Call`).
  @call %{"function" => "api#run", "args" => %{}}
  @crash_email "planted-email-3f1a@example.test"
  @crash_input "planted-input-9c2e"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:timeout]))

    test_path = Path.join(System.tmp_dir!(), "scheduler_#{System.unique_integer([:positive])}")
    keys = [cyfr: :cron_scheduler_enabled, cyfr: :locus_runtime_workers, arca: :test_storage]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:cyfr, :cron_scheduler_enabled, true)

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      ScriptedWorker.workers(@reference, prev[{:cyfr, :locus_runtime_workers}])
    )

    Application.put_env(:arca, :test_storage, {:local, test_path})
    # The schedules' creator: a person this server knows, whose schedules
    # stand (`Sanctum.Tenancy.channel_active?/2`).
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
    entry = consented!(ctx)
    {:ok, ctx: ctx, entry: entry}
  end

  # The scheduled reagent, registered, and the profile schedules name
  # with its head consent: the reagent's node under the fixture limits.
  defp consented!(ctx) do
    {:ok, entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "test",
          version: "1.0.0"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    granted!(ctx, entry)
    entry
  end

  # The profile's head consent, written again over whatever head it had:
  # the schedules' own profile, or another grant of the reagent by its id.
  defp granted!(ctx, entry, profile_id \\ @profile_id) do
    profile = %{
      id: profile_id,
      kind: :owner,
      source_ref: @reference,
      label: "default",
      status: :active
    }

    :ok =
      ConsentFixtures.seed_head!(ctx, profile, %{
        id: "consent-#{profile_id}",
        revision: 1,
        scope: :versionless,
        pinned_version: "",
        invoke_mode: :open_inert,
        shape_digest: "sha256:shape-#{profile_id}",
        commit_digest: "sha256:commit-#{profile_id}",
        resolved_policy:
          Jason.encode!(%{
            "canonical" => "jcs-1",
            "nodes" => %{
              @reference => %{
                "limits" => AuthorityFixtures.limits_map(),
                "edges" => %{"@ingress" => %{}}
              }
            }
          }),
        activation: %{@reference => entry.release_digest},
        vault_refs: []
      })
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @reference, script: items})

  # The scheduler under test, started after the rows it should find.
  defp scheduler!, do: start_supervised!(Scheduler)

  defp create_schedule(ctx, attrs \\ %{}) do
    {:ok, schedule} =
      CronSchedule.create(
        Sanctum.Context.actor(ctx),
        Map.merge(
          %{
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            name: "sched-#{System.unique_integer([:positive])}",
            cron_expression: hourly_away(),
            reference: "r:local.test:1.0.0",
            resolved_reference: "r:local.test:1.0.0",
            input: Jason.encode!(@call),
            profile_id: @profile_id,
            next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
            cap: 1_000
          },
          attrs
        )
      )

    schedule
  end

  # Due a few seconds ago: well within the missed bound, so the claim
  # fires it as an ordinary occurrence under either policy.
  defp due!(schedule, seconds_ago \\ 5) do
    past = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
        set: [next_run_at: past]
      )

    %{schedule | next_run_at: past}
  end

  # Not due for a day: no tick fires it until the case dues it again.
  defp park!(schedule) do
    later = DateTime.add(DateTime.utc_now(), 86_400, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
        set: [next_run_at: later]
      )

    %{schedule | next_run_at: later}
  end

  defp occurrences(ctx, schedule) do
    {:ok, rows} = ScheduleOccurrences.list(Sanctum.Context.actor(ctx), schedule.id, limit: 100)
    rows
  end

  # What the scheduler hands a claim of `schedule`.
  defp cadence(schedule) do
    {:ok, parsed} = Cron.parse(schedule.cron_expression)
    %{next_after: &Cron.next_run(parsed, &1), missed_bound_ms: Scheduler.missed_bound_ms()}
  end

  defp lose_ownership(loss) do
    value =
      if loss == :lost, do: :lost, else: {:held, 0}

    Arca.ControlPlane.record(instance(), value)
    on_exit(fn -> Arca.ControlPlane.record(instance(), :unclaimed) end)
    Cyfr.Test.Sandbox.stop_work_on_exit()
  end

  defp running_task do
    [pid] =
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Opus.Schedules.TaskSupervisor),
          is_pid(pid),
          do: pid

    pid
  end

  defp watch_outcomes do
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [[:cyfr, :schedules, :completed], [:cyfr, :schedules, :failed]],
      fn event, _measurements, _metadata, test -> send(test, {:schedule_outcome, event}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)

    # And the committed completion the bus carries, which must follow the
    # same gates.
    :ok = Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.schedule_completions())
  end

  # Every timer the scheduler armed while it worked through `fun` that is
  # still running, beside the ones its state holds.
  defp armed_while(scheduler, fun) do
    :erlang.trace_pattern({:erlang, :send_after, 4}, [{:_, [], [{:return_trace}]}], [])
    :erlang.trace(scheduler, true, [:call, {:tracer, self()}])

    on_exit(fn -> :erlang.trace_pattern({:erlang, :send_after, 4}, false, []) end)

    fun.()
    _ = :sys.get_state(scheduler)
    :erlang.trace(scheduler, false, [:call])
    refs = armed_refs(scheduler, [])
    live = Enum.filter(refs, &is_integer(Process.read_timer(&1)))
    state = :sys.get_state(scheduler)

    held = [
      state.standing_ref,
      state.recovery_ref | Enum.map(state.timers, fn {_, {ref, _, _}} -> ref end)
    ]

    {live, held}
  end

  defp armed_refs(scheduler, refs) do
    receive do
      {:trace, ^scheduler, :return_from, {:erlang, :send_after, 4}, ref} ->
        armed_refs(scheduler, [ref | refs])

      {:trace, ^scheduler, :call, {:erlang, :send_after, _args}} ->
        armed_refs(scheduler, refs)
    after
      50 -> refs
    end
  end

  # A CYFR still listed open whose file has already shut answers its reads
  # `{:error, :instance_closed}`: its gate, registered here as closing, is
  # what the scheduler lists, and Arca holds no pool for it.
  test "a CYFR that closes as its rows are read is armed nothing, and the scheduler goes on" do
    gone = closing_cyfr!()
    assert gone in Cyfr.Instances.open_instances()

    scheduler = scheduler!()
    _ = :sys.get_state(scheduler)

    send(scheduler, %Cyfr.Bus.InstanceEvent{kind: :opened, instance: gone})
    send(scheduler, :retry_load)
    assert %{timers: timers} = :sys.get_state(scheduler)
    refute Enum.any?(timers, fn {{cyfr, _id}, _timer} -> cyfr == gone.id end)
    assert Process.alive?(scheduler)
  end

  test "a timer, a fire, a recovery pass and a cast for a closed CYFR leave another CYFR's schedules armed",
       %{ctx: ctx} do
    schedule =
      create_schedule(ctx, %{next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second)})

    scheduler = scheduler!()
    wait_until(fn -> timer(scheduler, schedule.id) != nil end, 2_000)
    armed = timer(scheduler, schedule.id)

    gone = closing_cyfr!()
    id = "sched_closed"

    for message <- [{:fire, gone, id}, {:recheck, gone, id}, :recover_occurrences],
        do: send(scheduler, message)

    :ok = Scheduler.add(gone, id)
    :ok = Scheduler.update(gone, id)
    :ok = Scheduler.resume(gone, id)

    assert timer(scheduler, schedule.id) == armed
    assert Process.alive?(scheduler)
  end

  test "an old timer that fires behind the standing pass that replaced it leaves no timer the state does not hold",
       %{ctx: ctx} do
    script!([])

    schedule =
      create_schedule(ctx, %{next_run_at: DateTime.add(DateTime.utc_now(), 500, :millisecond)})

    scheduler = scheduler!()
    {old_timer, _armed_for, _cyfr} = timer(scheduler, schedule.id)
    :ok = :sys.suspend(scheduler)
    on_exit(fn -> if Process.alive?(scheduler), do: :sys.resume(scheduler) end)

    {:ok, _} =
      CronSchedule.update(Sanctum.Context.actor(ctx), schedule.id, %{
        next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    # The pass is queued first, the old timer's message behind it.
    send(scheduler, :standing_pass)
    wait_until(fn -> Process.read_timer(old_timer) == false end, 2_000)

    {live, held} = armed_while(scheduler, fn -> :ok = :sys.resume(scheduler) end)
    assert live -- held == []
  end

  test "a retry timer outlives a moved cursor, and a pause cancels it", %{ctx: ctx} do
    script!([])
    schedule = create_schedule(ctx, %{next_run_at: DateTime.add(DateTime.utc_now(), -1, :second)})
    lose_ownership(:lost)
    scheduler = scheduler!()

    wait_until(
      fn -> match?({_ref, :retry, _cyfr}, timer(scheduler, schedule.id)) end,
      2_000
    )

    {retry, :retry, _cyfr} = timer(scheduler, schedule.id)
    Arca.ControlPlane.record(instance(), :unclaimed)
    actor = Sanctum.Context.actor(ctx)

    {:ok, _} =
      CronSchedule.update(actor, schedule.id, %{
        next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    send(scheduler, :standing_pass)
    assert {^retry, :retry, _cyfr} = timer(scheduler, schedule.id)

    {:ok, _} = CronSchedule.update(actor, schedule.id, %{status: "paused"})
    send(scheduler, :standing_pass)
    refute timer(scheduler, schedule.id)
    assert Process.read_timer(retry) == false
  end

  test "a long recheck timer is replaced when a peer moves the row", %{ctx: ctx} do
    script!([])

    schedule =
      create_schedule(ctx, %{next_run_at: DateTime.add(DateTime.utc_now(), 7200, :second)})

    scheduler = scheduler!()
    {old, _armed_for, _cyfr} = timer(scheduler, schedule.id)
    next = DateTime.add(DateTime.utc_now(), 10_800, :second)
    {:ok, _} = CronSchedule.update(Sanctum.Context.actor(ctx), schedule.id, %{next_run_at: next})

    send(scheduler, :standing_pass)
    assert {new, armed_for, _cyfr} = timer(scheduler, schedule.id)
    assert DateTime.compare(armed_for, next) == :eq
    refute new == old
    assert Process.read_timer(old) == false
    assert is_integer(Process.read_timer(new))
  end

  test "a schedule a peer made due is armed again at the standing pass, its old timer cancelled",
       %{ctx: ctx} do
    script!([{:probe, self()}, %{"ran" => true}])
    schedule = create_schedule(ctx)
    scheduler = scheduler!()
    assert {old_timer, _armed_for, _cyfr} = timer(scheduler, schedule.id)

    {:ok, _} =
      CronSchedule.update(Sanctum.Context.actor(ctx), schedule.id, %{
        next_run_at: DateTime.add(DateTime.utc_now(), -1, :second)
      })

    send(scheduler, :standing_pass)
    assert_receive {:scripted_probe, worker, _id}, 10_000
    assert Process.read_timer(old_timer) == false
    send(worker, :continue)
  end

  test "a due schedule made after the scheduler started, with no cast to it, fires at the standing pass",
       %{ctx: ctx} do
    script!([{:probe, self()}, %{"ran" => true}])
    scheduler = scheduler!()
    _ = :sys.get_state(scheduler)
    schedule = due!(create_schedule(ctx))

    send(scheduler, :standing_pass)
    assert_receive {:scripted_probe, worker, _id}, 10_000
    send(worker, :continue)
    assert [_occurrence] = occurrences(ctx, schedule)
  end

  test "the standing pass drops the timer of a schedule paused or deleted with no cast to it",
       %{ctx: ctx} do
    paused = create_schedule(ctx)
    deleted = create_schedule(ctx)
    scheduler = scheduler!()
    timers = :sys.get_state(scheduler).timers
    assert Map.has_key?(timers, own(paused.id)) and Map.has_key?(timers, own(deleted.id))

    actor = Sanctum.Context.actor(ctx)
    {:ok, _} = CronSchedule.update(actor, paused.id, %{status: "paused"})
    {:ok, _} = CronSchedule.soft_delete(actor, deleted.id)

    send(scheduler, :standing_pass)
    timers = :sys.get_state(scheduler).timers
    refute Map.has_key?(timers, own(paused.id))
    refute Map.has_key?(timers, own(deleted.id))
  end

  for loss <- [:lost, :expired], event <- [:completion, :death] do
    @tag :ownership_loss
    test "a scheduled #{event} after ownership is #{loss} leaves the occurrence and counters unchanged",
         %{ctx: ctx} do
      script!([{:probe, self()}, %{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, execution_id}, 10_000
      _ = :sys.get_state(scheduler)
      task = running_task()
      ref = Process.monitor(task)
      watch_outcomes()

      if unquote(event) == :completion do
        true = :erlang.suspend_process(task)

        on_exit(fn ->
          if Process.alive?(task), do: :erlang.resume_process(task)
        end)

        send(worker, :continue)

        wait_until(fn ->
          match?(
            %{status: "completed"},
            Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), execution_id)
          )
        end)
      end

      before = {CronSchedule.get_for_daemon(instance(), schedule.id), occurrences(ctx, schedule)}
      lose_ownership(unquote(loss))

      if unquote(event) == :completion,
        do: :erlang.resume_process(task),
        else: Process.exit(task, :kill)

      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      state = :sys.get_state(scheduler)
      assert is_integer(Process.read_timer(state.recovery_ref))
      assert Map.has_key?(state.timers, own(schedule.id))

      assert {CronSchedule.get_for_daemon(instance(), schedule.id), occurrences(ctx, schedule)} ==
               before

      refute_received {:schedule_outcome, _}
      refute_received %ScheduleCompleted{}

      if unquote(event) == :completion do
        Arca.ControlPlane.record(instance(), :unclaimed)
        send(scheduler, :recover_occurrences)
        wait_until(fn -> match?([%{state: "uncertain"}], occurrences(ctx, schedule)) end)
        assert [%{execution_id: ^execution_id}] = ScriptedWorker.calls()
      end
    end
  end

  for loss <- [:lost, :expired] do
    @tag :ownership_loss
    test "a claimed occurrence starts no execution and is not failed after ownership is #{loss}",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      :ok = :sys.suspend(Opus.Schedules.TaskSupervisor)
      on_exit(fn -> :sys.resume(Opus.Schedules.TaskSupervisor) end)
      scheduler = scheduler!()
      wait_until(fn -> match?([%{state: "claimed"}], occurrences(ctx, schedule)) end)
      before = {CronSchedule.get_for_daemon(instance(), schedule.id), occurrences(ctx, schedule)}
      watch_outcomes()
      lose_ownership(unquote(loss))
      :ok = :sys.resume(Opus.Schedules.TaskSupervisor)
      wait_until(fn -> :sys.get_state(scheduler).tasks == %{} end)
      state = :sys.get_state(scheduler)
      assert is_integer(Process.read_timer(state.recovery_ref))
      assert Map.has_key?(state.timers, own(schedule.id))

      assert {CronSchedule.get_for_daemon(instance(), schedule.id), occurrences(ctx, schedule)} ==
               before

      assert ScriptedWorker.calls() == []
      refute_received {:schedule_outcome, _}

      Arca.ControlPlane.record(instance(), :unclaimed)
      send(scheduler, :recover_occurrences)
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      assert [_] = ScriptedWorker.calls()
    end
  end

  describe "the committed completion" do
    setup do
      :ok = Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.schedule_completions())
    end

    test "is published once per completed occurrence, naming its athanor, after both writes",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      scheduler!()

      assert_receive %ScheduleCompleted{} = completion, 15_000

      assert completion == %ScheduleCompleted{
               instance: instance(),
               kind: :completed,
               athanor_id: ctx.athanor_id
             }

      # Both writes were committed before it was said.
      assert [%{state: "completed", execution_id: execution_id}] = occurrences(ctx, schedule)

      assert {:ok, %{run_count: 1, last_execution_id: ^execution_id}} =
               CronSchedule.get_for_daemon(instance(), schedule.id)

      # The run's task has ended and the scheduler heard it: all it said is here.
      wait_until(fn -> :sys.get_state(Scheduler).tasks == %{} end)
      refute_received %ScheduleCompleted{}
    end

    test "is not published when recovery closed the occurrence first", %{ctx: ctx} do
      script!([{:probe, self()}, %{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      scheduler = scheduler!()
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000
      _ = :sys.get_state(scheduler)
      task = running_task()
      ref = Process.monitor(task)

      # The occurrence is closed by another closer while the run is in
      # flight: the run's own finish moves no row.
      [%{id: occurrence_id, state: "started", claimed_by: claimed_by, execution_id: execution_id}] =
        occurrences(ctx, schedule)

      assert {:ok, 1} =
               ScheduleOccurrences.finish(
                 Sanctum.Context.actor(ctx),
                 occurrence_id,
                 claimed_by,
                 execution_id,
                 "uncertain"
               )

      send(worker, :continue)
      assert_receive {:DOWN, ^ref, :process, ^task, _}, 10_000
      _ = :sys.get_state(scheduler)

      assert [%{state: "uncertain"}] = occurrences(ctx, schedule)
      refute_received %ScheduleCompleted{}
    end

    test "is not published when the slot is lost after the writes and before the publish", %{
      ctx: ctx
    } do
      script!([%{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))

      # The run's telemetry fires in its own task, after the close and the
      # run record committed and before the publish's recheck: the slot is
      # lost exactly there.
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:cyfr, :schedules, :completed],
        fn _event, _measurements, _metadata, _config ->
          Arca.ControlPlane.record(instance(), :lost)
        end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach(handler)
        Arca.ControlPlane.record(instance(), :unclaimed)
      end)

      Cyfr.Test.Sandbox.stop_work_on_exit()
      scheduler!()

      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)

      wait_until(fn ->
        match?({:ok, %{run_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      # The run's task has ended and the scheduler heard it: all it said is here.
      wait_until(fn -> :sys.get_state(Scheduler).tasks == %{} end)
      refute_received %ScheduleCompleted{}
    end
  end

  test "a due occurrence is one row, one execution, one background run on a worker service", %{
    ctx: ctx
  } do
    script!([{:probe, self()}, %{"ran" => true}])
    schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
    scheduler!()

    assert_receive {:scripted_probe, runner, running_id}, 10_000

    # The slot is held for the attempt by its slot holder, a process linked
    # to it.
    {:links, linked} = Process.info(Opus.Attempt.whereis(instance(), running_id), :links)
    held_for = Enum.map(linked, &inspect/1)

    assert Enum.any?(
             Prima.Slots.status(Opus.Slots).holders,
             &(&1.pid in held_for and &1.class == :background)
           )

    send(runner, :continue)
    wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)

    assert [%{state: "completed", execution_id: execution_id, attempts: 1}] =
             occurrences(ctx, schedule)

    assert running_id == execution_id
    assert [%{execution_id: ^execution_id}] = ScriptedWorker.calls()

    assert {:ok, %{retention_class: "schedule"}, _bytes} =
             Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), execution_id, "input")

    assert [%{id: ^execution_id, schedule_id: schedule_id, status: "completed"}] =
             Arca.Repo.all(Arca.Schemas.Execution)

    assert schedule_id == schedule.id

    assert %{state: "completed"} =
             Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), execution_id)

    # The cursor moved past the occurrence, and the row counts the run.
    wait_until(fn ->
      match?({:ok, %{run_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    {:ok, row} = CronSchedule.get_for_daemon(instance(), schedule.id)
    assert DateTime.compare(row.next_run_at, DateTime.utc_now()) == :gt
    assert row.last_execution_id == execution_id
  end

  describe "a schedule's call" do
    test "a fire's run is admitted with the call its schedule stores as its input", %{ctx: ctx} do
      script!([%{"ran" => true}])
      call = %{"function" => "api#run", "args" => %{"trap" => false}}

      schedule =
        due!(create_schedule(ctx, %{cron_expression: hourly_away(), input: Jason.encode!(call)}))

      scheduler!()
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      assert [%{execution_id: execution_id}] = occurrences(ctx, schedule)

      # The input the run was admitted with, kept as its payload, and the
      # input its runner was handed.
      assert {:ok, _row, bytes} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), execution_id, "input")

      assert Jason.decode!(bytes) == call
      assert [%{execution_id: ^execution_id, input: ^call}] = ScriptedWorker.calls()
    end

    @tag :capture_log
    test "a due schedule whose stored input is JSON but no call is skipped, saying its input does not read, and runs nothing",
         %{ctx: ctx} do
      script!([%{"ran" => true}])

      inputs = [
        ~s({"key":"value"}),
        ~s({"function":"api#run","args":{},"extra":true}),
        ~s({"function":"api#read_text","args":{}})
      ]

      schedules =
        for input <- inputs do
          schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))

          # Damaged on the row itself, past every write's check.
          {1, _} =
            Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
              set: [input: input]
            )

          schedule
        end

      scheduler!()

      wait_until(fn ->
        Enum.all?(schedules, fn schedule ->
          match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
        end)
      end)

      for schedule <- schedules do
        assert {:ok, row} = CronSchedule.get_for_daemon(instance(), schedule.id)

        assert {row.run_count, row.last_error, row.last_execution_id} ==
                 {0, "Last run did not start: The schedule's input does not read", nil}

        # Skipped before its claim: the cursor stays and no occurrence is made.
        assert DateTime.compare(row.next_run_at, schedule.next_run_at) == :eq
        assert occurrences(ctx, schedule) == []
      end

      assert ScriptedWorker.calls() == []
      assert [] = Arca.Repo.all(Arca.Schemas.Execution)
    end
  end

  describe "the schedule's announcements" do
    # A payload as a canvas reads it on `stream`: projected by its grant,
    # passed through JSON, and checked against the declared shape.
    defp read_as(name, payload) do
      {:ok, {_provider, stream}} = Sanctum.Catalog.lookup_stream(name)

      grant = %Prima.StreamGrant{
        topic: stream.topic,
        projection: stream.projection,
        subject: nil,
        deadline: DateTime.utc_now(),
        grant_id: "sgr_scheduler"
      }

      data =
        grant
        |> Prima.StreamGrant.project(Map.from_struct(payload))
        |> Jason.encode!()
        |> Jason.decode!()

      assert :ok = Prima.Canvas.Shape.check(stream.shape, data), inspect(data)
      assert Enum.sort(Map.keys(data)) == Enum.sort(stream.projection)
      data
    end

    test "a fire names its occurrence and due time, and its start and end announce the row as each left it",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedule_runs(actor))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.feed_runs(actor))
      script!([{:probe, self()}, %{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      id = schedule.id
      scheduler!()

      assert_receive {:scripted_probe, runner, execution_id}, 10_000
      assert_receive %Cyfr.Bus.ScheduleRun{kind: :fired, schedule_id: ^id} = fired, 10_000
      [occurrence] = occurrences(ctx, schedule)

      assert {fired.occurrence_id, fired.execution_id, fired.reason} ==
               {occurrence.id, execution_id, nil}

      assert DateTime.compare(fired.scheduled_for, schedule.next_run_at) == :eq

      assert %{"kind" => "fired", "scheduled_for" => due} =
               read_as("schedule_runs.changes", fired)

      {:ok, wired_due, 0} = DateTime.from_iso8601(due)
      assert DateTime.compare(wired_due, schedule.next_run_at) == :eq

      # The start: the cursor moved past the due time, and nothing ran yet.
      assert_receive %Cyfr.Bus.Schedules{kind: :changed, schedule_id: ^id, run_count: 0} =
                       started,
                     10_000

      assert DateTime.compare(started.next_run_at, schedule.next_run_at) == :gt
      assert %{"status" => "active", "run_count" => 0} = read_as("schedules.changes", started)

      send(runner, :continue)

      assert_receive %Cyfr.Bus.Schedules{kind: :changed, schedule_id: ^id, run_count: 1} =
                       ended,
                     10_000

      assert %DateTime{} = ended.last_run_at
      assert %{"run_count" => 1, "error_count" => 0} = read_as("schedules.changes", ended)
      refute_received %Cyfr.Bus.FeedRun{}
    end

    test "a schedule deleted while its occurrence runs announces removed once and nothing after",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))
      script!([{:probe, self()}, %{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      id = schedule.id
      scheduler!()

      assert_receive {:scripted_probe, runner, _execution_id}, 10_000
      assert_receive %Cyfr.Bus.Schedules{kind: :changed, schedule_id: ^id}, 10_000

      assert {:ok, %{deleted: true}} =
               Opus.Schedules.Provider.handle("schedule", ctx, %{
                 "action" => "delete",
                 "schedule_id" => id
               })

      assert_receive %Cyfr.Bus.Schedules{kind: :removed, schedule_id: ^id, status: "active"} =
                       removed,
                     10_000

      assert %{"kind" => "removed", "name" => name} = read_as("schedules.changes", removed)
      assert name == schedule.name

      send(runner, :continue)
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      # The run's task has ended and the scheduler heard it: all it said is here.
      wait_until(fn -> :sys.get_state(Scheduler).tasks == %{} end)
      refute_received %Cyfr.Bus.Schedules{schedule_id: ^id}
    end
  end

  describe "the fire's decision" do
    defp fire_decisions do
      Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == "schedule"))
    end

    test "a fire is one admitted decision with its row, its run's execution and one completion",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      scheduler!()

      wait_until(fn -> match?([%{completion: "succeeded"}], fire_decisions()) end)

      assert [decision] = fire_decisions()
      assert "call_" <> _ = decision.call_id
      assert decision.action == "fire"
      assert decision.plane == "external"
      assert decision.admission == "admitted"
      assert decision.athanor_id == ctx.athanor_id
      assert decision.user_id == ctx.user_id
      assert %DateTime{} = decision.completed_at

      assert [row] =
               Arca.Repo.all(
                 from(l in Arca.Schemas.McpLog, where: l.request_id == ^decision.request_id)
               )

      assert row.id == decision.call_id
      assert row.method == "cron/fire"
      assert row.status == "success"

      # The run the fire started names the decision it was admitted under.
      assert [%{state: "completed", execution_id: execution_id}] = occurrences(ctx, schedule)

      assert [%{id: ^execution_id, request_id: request_id}] =
               Arca.Repo.all(
                 from(e in Arca.Schemas.Execution, where: e.call_id == ^decision.call_id)
               )

      assert request_id == decision.request_id
    end

    test "a fire stands on the person's grant, and records that a schedule started it",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      # Its cadence's next time is half an hour away: only the fire this
      # case makes runs it.
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      scheduler!()

      wait_until(fn ->
        Enum.any?(occurrences(ctx, schedule), &(&1.state == "completed"))
      end)

      assert [%{origin: "schedule", schedule_id: schedule_id}] =
               Arca.Repo.all(Arca.Schemas.Execution)

      assert schedule_id == schedule.id
    end

    test "a fire whose admission fails is closed once, failed", %{ctx: ctx} do
      script!([%{"ran" => true}])

      schedule =
        due!(
          create_schedule(ctx, %{
            profile_id: "prof_unconsented",
            cron_expression: hourly_away()
          })
        )

      scheduler!()

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      wait_until(fn -> match?([%{completion: "failed"}], fire_decisions()) end)
      assert [%{completion_class: class, admission: "admitted"}] = fire_decisions()
      assert is_binary(class)
    end
  end

  describe "a failed fire on the schedule" do
    test "keeps its reason and its run, which the schedule's get answers, until a good run clears it",
         %{ctx: ctx} do
      script!([{:error, "the upstream closed the connection"}, %{"ran" => true}])
      failures = watch_failures()
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      pid = scheduler!()

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert [%{state: "failed", execution_id: run}] = occurrences(ctx, schedule)
      assert is_binary(run)
      assert_receive {^failures, %{execution_id: ^run}}, 10_000

      # Said from the run's own row, as it stores its end.
      assert %{status: "failed", error_message: message} =
               Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), run)

      said = "Last run failed: " <> Sanctum.Refusals.render(message)

      assert {:ok, %{last_error: ^said, last_execution_id: ^run}} =
               CronSchedule.get_for_daemon(instance(), schedule.id)

      assert {:ok, %{last_error: ^said, last_execution_id: ^run, error_count: 1}} =
               Opus.Schedules.Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => schedule.id
               })

      # The next fire runs well: the reason goes, and its run is the last.
      due!(schedule)
      send(pid, {:fire, instance(), schedule.id})

      wait_until(fn ->
        match?({:ok, %{run_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert [_failed, %{state: "completed", execution_id: good}] =
               Enum.sort_by(occurrences(ctx, schedule), & &1.scheduled_for, DateTime)

      assert {:ok, %{last_error: nil, last_execution_id: ^good, error_count: 1}} =
               CronSchedule.get_for_daemon(instance(), schedule.id)
    end

    test "that started no run keeps its reason and names no run, never an earlier one",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      failures = watch_failures()

      schedule =
        due!(
          create_schedule(ctx, %{profile_id: "prof_unconsented", cron_expression: hourly_away()})
        )

      # An earlier good run on record, which the failure must not name.
      {:ok, _} = CronSchedule.record_run(Sanctum.Context.actor(ctx), schedule.id, "exec_earlier")
      scheduler!()

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert [%{state: "failed", execution_id: nil}] = occurrences(ctx, schedule)
      assert_receive {^failures, %{reason: reason}}, 10_000
      said = "Last run did not start: " <> Sanctum.Refusals.render(reason)

      assert {:ok, %{last_error: ^said, last_execution_id: nil}} =
               CronSchedule.get_for_daemon(instance(), schedule.id)
    end

    test "whose grant its person revoked says so, naming the reagent, and the step a new grant still needs",
         %{ctx: ctx, entry: entry} do
      script!([%{"ran" => true}])
      failures = watch_failures()
      :ok = Arca.ProfileStorage.revoke_by_person(Sanctum.Context.actor(ctx), @profile_id)
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      pid = scheduler!()

      said =
        "Last run did not start: the grant this schedule runs on, for r:local.test, was " <>
          "revoked — grant it again, then choose that grant in this schedule's Edit on the " <>
          "Schedules page"

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert [%{state: "failed", execution_id: nil}] = occurrences(ctx, schedule)
      assert {:ok, %{last_error: ^said}} = CronSchedule.get_for_daemon(instance(), schedule.id)

      assert_receive {^failures,
                      %{
                        reason: %Prima.Refusal{
                          class: :consent_required,
                          reason: {:consent_required, %{cause: :revoked, ref: "r:local.test"}}
                        }
                      }},
                     10_000

      # Granted again, the reagent has a new grant the schedule does not
      # stand on: its next fire is refused the same, and its line still
      # names the step left.
      granted!(ctx, entry, "prof_again")
      due!(schedule)
      send(pid, {:fire, instance(), schedule.id})

      wait_until(fn ->
        match?({:ok, %{error_count: 2}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert [%{state: "failed", execution_id: nil}, %{state: "failed", execution_id: nil}] =
               occurrences(ctx, schedule)

      assert {:ok, %{last_error: ^said, run_count: 0}} =
               CronSchedule.get_for_daemon(instance(), schedule.id)
    end
  end

  # The scheduler's failure events, as `{ref, metadata}` messages to the case.
  defp watch_failures do
    ref = make_ref()
    id = {__MODULE__, ref}

    :telemetry.attach(
      id,
      [:cyfr, :schedules, :failed],
      fn _event, _measurements, metadata, {test, ref} -> send(test, {ref, metadata}) end,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach(id) end)
    ref
  end

  test "a boot that does not own the control plane claims no occurrence, and fires once it does",
       %{ctx: ctx} do
    # The row is written while this boot may write it; it then loses the
    # control plane before its scheduler starts.
    script!([%{"ran" => true}])
    schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
    Arca.ControlPlane.record(instance(), :lost)
    on_exit(fn -> Arca.ControlPlane.record(instance(), :unclaimed) end)
    pid = scheduler!()

    # The due timer fired on load and was deferred to the recheck.
    _ = :sys.get_state(pid)
    send(pid, {:fire, instance(), schedule.id})
    _ = :sys.get_state(pid)
    assert occurrences(ctx, schedule) == []
    assert ScriptedWorker.calls() == []

    Arca.ControlPlane.record(instance(), :unclaimed)
    send(pid, {:fire, instance(), schedule.id})
    wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
  end

  test "an admission that fails marks the occurrence failed without invoking anything", %{
    ctx: ctx
  } do
    script!([%{"ran" => true}])
    actor = Sanctum.Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedule_runs(actor))
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))
    # A profile no consent source holds: the root is refused before admission.
    schedule =
      due!(
        create_schedule(ctx, %{
          profile_id: "prof_unconsented",
          cron_expression: hourly_away()
        })
      )

    id = schedule.id
    scheduler!()

    wait_until(fn ->
      match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    assert [%{state: "failed", execution_id: nil, attempts: 0} = occurrence] =
             occurrences(ctx, schedule)

    # The live failure names the occurrence and its due time, and the
    # recorded error is announced with the row.
    assert_receive %Cyfr.Bus.ScheduleRun{kind: :failed, schedule_id: ^id} = failed, 10_000
    assert failed.occurrence_id == occurrence.id
    assert DateTime.compare(failed.scheduled_for, occurrence.scheduled_for) == :eq
    assert %{class: _, cause: _} = failed.reason
    assert_receive %Cyfr.Bus.Schedules{schedule_id: ^id, error_count: 1}, 10_000
    assert [] = Arca.Repo.all(Arca.Schemas.Execution)
    assert ScriptedWorker.calls() == []
  end

  test "a claimed occurrence nothing invoked runs once on recovery; a started one whose execution ended is uncertain",
       %{ctx: ctx} do
    script!([%{"ran" => true}])
    schedule = create_schedule(ctx)
    now = DateTime.utc_now()

    # Claimed by a scheduler that died before invoking.
    claimed =
      Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
        id: "occ_claimed",
        athanor_id: ctx.athanor_id,
        schedule_id: schedule.id,
        scheduled_for: DateTime.add(now, -120, :second),
        state: "claimed",
        claimed_by: "gone",
        claimed_at: now
      })

    # Started — a scheduled root is admitted only against its claimed
    # occurrence, which admission moves to `started` — and its execution
    # has since ended without the occurrence.
    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: "occ_started",
      athanor_id: ctx.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(now, -60, :second),
      state: "claimed",
      claimed_by: activation(),
      claimed_at: now
    })

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        instance(),
        %{
          id: "exec_lapsed",
          reference: "r:local.test:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          schedule_id: schedule.id,
          origin: :schedule
        },
        [occurrence_id: "occ_started"] ++ Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id)
      )

    {:ok, _} =
      Arca.Execution.record_end(
        Sanctum.Context.actor(ctx),
        "exec_lapsed",
        "failed",
        %{completed_at: now, duration_ms: 1, error_message: "swept"},
        attempt.attempt,
        Cyfr.Test.AttemptFixtures.stored()
      )

    scheduler!()

    wait_until(fn ->
      match?(
        {:ok, %{state: "completed"}},
        ScheduleOccurrences.get(Sanctum.Context.actor(ctx), claimed.id)
      )
    end)

    assert {:ok, %{state: "uncertain"}} =
             ScheduleOccurrences.get(Sanctum.Context.actor(ctx), "occ_started")

    assert {:ok, %{execution_id: execution_id}} =
             ScheduleOccurrences.get(Sanctum.Context.actor(ctx), claimed.id)

    assert [%{execution_id: ^execution_id}] = ScriptedWorker.calls()
    # The cursor is untouched: recovery re-runs a claim, it never claims anew.
    assert [_, _] = occurrences(ctx, schedule)

    # Both endings are on the schedule: the lapsed run's failure counted,
    # and the re-run, ending last, its last run with no failure left.
    wait_until(fn ->
      match?({:ok, %{run_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    assert {:ok,
            %{run_count: 1, error_count: 1, last_error: nil, last_execution_id: ^execution_id}} =
             CronSchedule.get_for_daemon(instance(), schedule.id)
  end

  # A declared restore ends every open run failed with its attempt lapsed,
  # never closed: the run never reported its end, and recovery says so.
  test "a run open at a declared restore is recovered uncertain, its end not known",
       %{ctx: ctx} do
    script!([])
    schedule = create_schedule(ctx, %{cron_expression: hourly_away()})
    actor = Sanctum.Context.actor(ctx)

    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: "occ_restored",
      athanor_id: ctx.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(DateTime.utc_now(), -60, :second),
      state: "claimed",
      claimed_by: activation(),
      claimed_at: DateTime.utc_now()
    })

    {:ok, _admitted} =
      Arca.Execution.admit(
        instance(),
        %{
          id: "exec_restored",
          reference: "r:local.test:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          schedule_id: schedule.id,
          origin: :schedule
        },
        [occurrence_id: "occ_restored"] ++ Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id)
      )

    {:ok, _restore_id} =
      Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance()), :none)

    assert {:ok, %{}} = Arca.SecurityTransitions.restore(instance(), slot: :none)

    assert %{status: "failed", error_message: "Ended by a declared restore"} =
             Arca.Execution.get_tenant(actor, "exec_restored")

    assert %{state: "lapsed"} = Arca.ExecutionAttempts.current(actor, "exec_restored")

    assert {:ok, %{state: "started", execution_id: "exec_restored"}} =
             ScheduleOccurrences.get(actor, "occ_restored")

    scheduler!()

    wait_until(fn ->
      match?({:ok, %{state: "uncertain"}}, ScheduleOccurrences.get(actor, "occ_restored"))
    end)

    wait_until(fn ->
      match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    assert {:ok,
            %{
              run_count: 0,
              error_count: 1,
              last_error:
                "Last run did not report its end, so whether it had its effect is not known.",
              last_execution_id: "exec_restored"
            }} = CronSchedule.get_for_daemon(instance(), schedule.id)
  end

  describe "a recovered run on the schedule" do
    test "one its row stores as failed is a failure, with the reason its row keeps and its run",
         %{ctx: ctx} do
      script!([])
      schedule = create_schedule(ctx, %{cron_expression: hourly_away()})
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = CronSchedule.record_run(actor, schedule.id, "exec_earlier")
      started_and_ended!(ctx, schedule, "exec_recovered", "The upstream closed the connection.")
      scheduler!()

      wait_until(fn ->
        match?({:ok, %{state: "uncertain"}}, ScheduleOccurrences.get(actor, "occ_recovered"))
      end)

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert {:ok,
              %{
                run_count: 1,
                error_count: 1,
                last_error: "Last run failed: The upstream closed the connection.",
                last_execution_id: "exec_recovered"
              }} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end

    test "one whose row is gone did not report its end, which is never called a failure",
         %{ctx: ctx} do
      script!([])
      schedule = create_schedule(ctx, %{cron_expression: hourly_away()})
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = CronSchedule.record_run(actor, schedule.id, "exec_earlier")

      Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
        id: "occ_gone",
        athanor_id: ctx.athanor_id,
        schedule_id: schedule.id,
        scheduled_for: DateTime.add(DateTime.utc_now(), -60, :second),
        state: "started",
        execution_id: "exec_gone",
        claimed_by: "gone",
        claimed_at: DateTime.utc_now()
      })

      scheduler!()

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert {:ok, %{state: "uncertain"}} = ScheduleOccurrences.get(actor, "occ_gone")

      assert {:ok,
              %{
                run_count: 1,
                error_count: 1,
                last_error:
                  "Last run did not report its end, so whether it had its effect is not known.",
                last_execution_id: "exec_gone"
              }} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end
  end

  describe "an occurrence's one ending" do
    test "a summary that cannot be written leaves the occurrence open, and the next pass ends both",
         %{ctx: ctx} do
      script!([])
      schedule = create_schedule(ctx, %{cron_expression: hourly_away()})
      actor = Sanctum.Context.actor(ctx)
      {:ok, before} = CronSchedule.record_run(actor, schedule.id, "exec_earlier")
      started_and_ended!(ctx, schedule, "exec_recovered", "The upstream closed the connection.")
      refusals = watch_summary_refusals()
      refuse_summaries!(schedule.id)
      pid = scheduler!()

      assert_receive {^refusals, %{schedule_id: refused}}, 10_000
      assert refused == schedule.id

      # Neither was written: the occurrence is still the gone member's,
      # open, and the schedule is as it stood.
      assert {:ok, %{state: "started", claimed_by: "gone"}} =
               ScheduleOccurrences.get(actor, "occ_recovered")

      assert {:ok, still} = CronSchedule.get_for_daemon(instance(), schedule.id)

      assert Map.take(still, [:run_count, :error_count, :last_error, :last_execution_id]) ==
               Map.take(before, [:run_count, :error_count, :last_error, :last_execution_id])

      allow_summaries!()
      send(pid, :recover_occurrences)

      wait_until(fn ->
        match?({:ok, %{state: "uncertain"}}, ScheduleOccurrences.get(actor, "occ_recovered"))
      end)

      assert {:ok,
              %{
                run_count: 1,
                error_count: 1,
                last_error: "Last run failed: The upstream closed the connection.",
                last_execution_id: "exec_recovered"
              }} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end

    test "a runner's death says the outcome its run's row already stores", %{ctx: ctx} do
      script!([:hang])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      pid = scheduler!()
      wait_until(fn -> map_size(:sys.get_state(pid).tasks) == 1 end)
      wait_until(fn -> match?([_], ScriptedWorker.calls()) end, 5_000)
      assert [%{state: "started", execution_id: run}] = occurrences(ctx, schedule)
      actor = Sanctum.Context.actor(ctx)
      execution = Arca.Execution.get_tenant(actor, run)

      {:ok, _} =
        Arca.Execution.record_end(
          actor,
          run,
          "failed",
          %{
            completed_at: DateTime.utc_now(),
            duration_ms: 1,
            error_message: "The upstream closed the connection."
          },
          execution.current_attempt,
          Cyfr.Test.AttemptFixtures.stored()
        )

      Process.exit(running_task(), :kill)

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert [%{state: "uncertain", execution_id: ^run}] = occurrences(ctx, schedule)

      assert {:ok,
              %{
                run_count: 0,
                error_count: 1,
                last_error: "Last run failed: The upstream closed the connection.",
                last_execution_id: ^run
              }} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end

    test "a recovered claim that cannot read its input says its run did not start",
         %{ctx: ctx} do
      script!([])
      schedule = create_schedule(ctx, %{cron_expression: hourly_away()})
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = CronSchedule.record_run(actor, schedule.id, "exec_earlier")
      {:ok, _} = CronSchedule.update(actor, schedule.id, %{input: "{"})

      Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
        id: "occ_bad_input",
        athanor_id: ctx.athanor_id,
        schedule_id: schedule.id,
        scheduled_for: DateTime.add(DateTime.utc_now(), -60, :second),
        state: "claimed",
        claimed_by: "gone",
        claimed_at: DateTime.utc_now()
      })

      scheduler!()

      wait_until(fn ->
        match?({:ok, %{state: "failed"}}, ScheduleOccurrences.get(actor, "occ_bad_input"))
      end)

      assert {:ok,
              %{
                run_count: 1,
                error_count: 1,
                last_error: "Last run did not start: The schedule's input does not read",
                last_execution_id: nil
              }} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end
  end

  # The summary refusals the scheduler raises, as `{ref, metadata}`.
  defp watch_summary_refusals do
    ref = make_ref()
    id = {__MODULE__, ref}

    :telemetry.attach(
      id,
      [:cyfr, :schedules, :scheduler, :record_error_failed],
      fn _event, _measurements, metadata, {test, ref} -> send(test, {ref, metadata}) end,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach(id) end)
    ref
  end

  # The case's own database refuses any write of a reason onto schedule
  # `id`'s row, until `allow_summaries!/0`, as a store that cannot take
  # the summary would. Both are statements in the case's sandbox, which
  # takes them back with it.
  defp refuse_summaries!(id) do
    Arca.Repo.query!("""
    CREATE TRIGGER refuse_summary BEFORE UPDATE ON cron_schedules
    WHEN NEW.id = '#{id}' AND NEW.last_error IS NOT NULL
    BEGIN SELECT RAISE(ABORT, 'summary refused'); END
    """)

    :ok
  end

  defp allow_summaries! do
    Arca.Repo.query!("DROP TRIGGER IF EXISTS refuse_summary")
    :ok
  end

  # A run of `schedule` admitted against its claimed occurrence
  # (`occ_recovered`), which admission moves to `started`, and ended failed
  # with `message` after its claimant is gone.
  defp started_and_ended!(ctx, schedule, execution_id, message) do
    now = DateTime.utc_now()

    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: "occ_recovered",
      athanor_id: ctx.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(now, -60, :second),
      state: "claimed",
      claimed_by: activation(),
      claimed_at: now
    })

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        instance(),
        %{
          id: execution_id,
          reference: "r:local.test:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          schedule_id: schedule.id,
          origin: :schedule
        },
        [occurrence_id: "occ_recovered"] ++ Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id)
      )

    {:ok, _} =
      Arca.Execution.record_end(
        Sanctum.Context.actor(ctx),
        execution_id,
        "failed",
        %{completed_at: now, duration_ms: 1, error_message: message},
        attempt.attempt,
        Cyfr.Test.AttemptFixtures.stored()
      )

    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.ScheduleOccurrence,
          where: o.id == "occ_recovered" and o.athanor_id == ^ctx.athanor_id
        ),
        set: [claimed_by: "gone"]
      )

    :ok
  end

  test "a claimed occurrence whose athanor no longer stands is not run on recovery, as the fire path would not",
       %{ctx: ctx} do
    script!([%{"ran" => true}])
    schedule = create_schedule(ctx)

    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: "occ_unstanding",
      athanor_id: ctx.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(DateTime.utc_now(), -120, :second),
      state: "claimed",
      claimed_by: "gone",
      claimed_at: DateTime.utc_now()
    })

    # The athanor stops standing with no announcement: recovery reads it.
    Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
      set: [status: "archived"]
    )

    log =
      capture_log(fn ->
        scheduler!()

        wait_until(fn ->
          match?(
            {:ok, %{state: "failed"}},
            ScheduleOccurrences.get(Sanctum.Context.actor(ctx), "occ_unstanding")
          )
        end)
      end)

    assert log =~ "no longer active"
    assert ScriptedWorker.calls() == []
    assert [] = Arca.Repo.all(Arca.Schemas.Execution)
    assert {:ok, %{error_count: 1}} = CronSchedule.get_for_daemon(instance(), schedule.id)
  end

  test "a due schedule whose creator names nobody, or was denied, is skipped and never run",
       %{ctx: ctx} do
    script!([])
    n = System.unique_integer([:positive])
    nobody = due!(create_schedule(ctx, %{user_id: "local|local|nobody-#{n}"}))
    minted_nobody = due!(create_schedule(ctx, %{user_id: "usr_nobody-#{n}"}))

    # A person who is not the athanor's: their denial archives their own
    # athanor, never this one, so the denial alone stops the schedule.
    {_ctx, denied} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    denied_one = due!(create_schedule(%{ctx | user_id: denied.id}))
    {:ok, _} = Sanctum.Tenancy.Users.deny(instance(), denied)

    log =
      capture_log(fn ->
        scheduler!()

        wait_until(fn ->
          Enum.all?([nobody, minted_nobody, denied_one], fn schedule ->
            match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
          end)
        end)
      end)

    assert log =~ "no longer active"
    assert ScriptedWorker.calls() == []
    assert [] = Arca.Repo.all(Arca.Schemas.Execution)
  end

  test "a due schedule whose run is skipped is looked at again at the recheck, never fired again at once",
       %{ctx: ctx} do
    script!([])
    schedule = due!(create_schedule(ctx))

    Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
      set: [status: "archived"]
    )

    capture_log(fn ->
      scheduler = scheduler!()

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert {timer, :retry, _cyfr} = timer(scheduler, schedule.id)
      assert Process.read_timer(timer) > 15_000
      assert {:ok, %{error_count: 1}} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end)
  end

  test "a live peer's freshly claimed occurrence is left where it is", %{ctx: ctx} do
    script!([%{"ran" => true}])
    schedule = create_schedule(ctx)

    # A peer holding a slot, and an occurrence it claimed a
    # moment ago. The slot is this case's own node name, so nothing else
    # in the suite writes the row it measures.
    peer_node = "peer-#{System.unique_integer([:positive])}@cell"
    peer_boot = peer_node <> "#boot_a"
    # The peer is another activation, not this BEAM's opening: its row is
    # taken as a holder outside the opening takes it, which records nothing
    # in the opening's cached standing, generation or slot.
    assert {:ok, _} = Arca.ControlPlane.take_row(peer_node, peer_boot, 60_000)

    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: "occ_peers",
      athanor_id: ctx.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(DateTime.utc_now(), -120, :second),
      state: "claimed",
      claimed_by: peer_boot,
      claimed_at: Arca.ServerMetaStorage.now!()
    })

    pid = scheduler!()
    # The boot recovery pass has run by the time the server answers.
    _ = :sys.get_state(pid)

    assert {:ok, %{state: "claimed", claimed_by: ^peer_boot}} =
             ScheduleOccurrences.get(Sanctum.Context.actor(ctx), "occ_peers")

    assert ScriptedWorker.calls() == []
  end

  test "forbid leaves a due occurrence unclaimed while another is open; allow takes it", %{
    ctx: ctx
  } do
    forbid = due!(create_schedule(ctx, %{concurrency: "forbid"}))
    allow = due!(create_schedule(ctx, %{concurrency: "allow"}))
    now = DateTime.utc_now()

    for schedule <- [forbid, allow] do
      Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
        id: "occ_open_#{schedule.id}",
        athanor_id: ctx.athanor_id,
        schedule_id: schedule.id,
        scheduled_for: DateTime.add(now, -3600, :second),
        state: "started",
        execution_id: "exec_elsewhere",
        attempts: 1,
        claimed_by: "other-node",
        claimed_at: now
      })
    end

    assert :overlapping = ScheduleOccurrences.claim(instance(), forbid, "node-a", cadence(forbid))
    assert [%{state: "started"}] = occurrences(ctx, forbid)
    {:ok, row} = CronSchedule.get_for_daemon(instance(), forbid.id)
    assert DateTime.compare(row.next_run_at, forbid.next_run_at) == :eq

    assert {:ok, %{state: "claimed"}} =
             ScheduleOccurrences.claim(instance(), allow, "node-a", cadence(allow))

    assert [_, _] = occurrences(ctx, allow)
  end

  test "a missed occurrence fires once under catch_up with a limit of 1, and not at all under skip",
       %{ctx: ctx} do
    script!([%{"ran" => true}])

    # An expression whose next time is half an hour away whenever the case
    # runs: no time of either cadence comes due while it does, so the
    # occurrences are the missed run's alone.
    once =
      due!(
        create_schedule(ctx, %{
          cron_expression: hourly_away(),
          missed_runs: "catch_up",
          catch_up_limit: 1
        }),
        7_200
      )

    skipped = due!(create_schedule(ctx, %{cron_expression: hourly_away()}), 7_200)
    skipped_id = skipped.id
    actor = Sanctum.Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))
    scheduler = scheduler!()

    # The first tick's run, and the cursor it moves, under the suite's load:
    # bounded as the other runs of this file are.
    wait_until(
      fn -> match?([%{state: "completed"}], occurrences(ctx, once)) end,
      30_000,
      "the missed run to complete under catch_up"
    )

    wait_until(
      fn ->
        {:ok, row} = CronSchedule.get_for_daemon(instance(), skipped.id)
        DateTime.compare(row.next_run_at, skipped.next_run_at) == :gt
      end,
      30_000,
      "the skipped schedule's cursor to move past its missed times"
    )

    for schedule <- [once, skipped], do: send(scheduler, {:fire, instance(), schedule.id})
    _ = :sys.get_state(scheduler)
    assert [%{scheduled_for: fired}] = occurrences(ctx, once)
    assert DateTime.compare(fired, once.next_run_at) == :eq
    assert [] = occurrences(ctx, skipped)
    assert [_] = ScriptedWorker.calls()

    # The skip ran nothing and moved the cursor, and the row it left is
    # announced.
    assert_receive %Cyfr.Bus.Schedules{schedule_id: ^skipped_id, run_count: 0} = moved, 10_000
    assert DateTime.compare(moved.next_run_at, skipped.next_run_at) == :gt
  end

  describe "missed runs" do
    # A schedule of `attrs` whose cursor is `missed` of its expression's
    # times behind: the oldest of them.
    defp missed!(ctx, missed, attrs) do
      schedule = create_schedule(ctx, Map.merge(%{cron_expression: hourly_away()}, attrs))
      {:ok, parsed} = Cron.parse(schedule.cron_expression)
      {:ok, last} = Cron.next_run(parsed, DateTime.add(DateTime.utc_now(), -3_600, :second))
      cursor = DateTime.add(last, -(missed - 1) * 3_600, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: cursor]
        )

      %{schedule | next_run_at: cursor}
    end

    defp row!(schedule) do
      {:ok, row} = CronSchedule.get_for_daemon(instance(), schedule.id)
      row
    end

    defp fired_times(ctx, schedule) do
      ctx |> occurrences(schedule) |> Enum.map(& &1.scheduled_for) |> Enum.sort(DateTime)
    end

    defp hours_after(time, n), do: DateTime.add(time, n * 3_600, :second)

    test "a downtime of 10 missed times under catch_up 3 fires exactly 3 over repeated ticks, then resumes after now",
         %{ctx: ctx} do
      script!(List.duplicate(%{"ran" => true}, 3))

      schedule =
        missed!(ctx, 10, %{concurrency: "allow", missed_runs: "catch_up", catch_up_limit: 3})

      scheduler = scheduler!()

      wait_until(fn ->
        match?([_, _, _], occurrences(ctx, schedule)) and row!(schedule).catch_up_left == 0
      end)

      for _tick <- 1..3 do
        send(scheduler, {:fire, instance(), schedule.id})
        _ = :sys.get_state(scheduler)
      end

      wait_until(fn -> Enum.all?(occurrences(ctx, schedule), &(&1.state == "completed")) end)

      assert fired_times(ctx, schedule) ==
               for(n <- 0..2, do: hours_after(schedule.next_run_at, n))

      assert length(ScriptedWorker.calls()) == 3

      row = row!(schedule)
      assert {row.catch_up_until, row.catch_up_left} == {nil, 0}
      assert DateTime.compare(row.next_run_at, DateTime.utc_now()) == :gt
    end

    test "a restart between the second and the third catch-up fire resumes from the row and fires the third once",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      schedule = missed!(ctx, 10, %{missed_runs: "catch_up", catch_up_limit: 3})

      # The member that fired the first two is gone: what it left is the
      # row's cursor and episode, and its two ended occurrences.
      for _ <- 1..2 do
        {:ok, occurrence} =
          ScheduleOccurrences.claim(instance(), row!(schedule), "boot-gone", cadence(schedule))

        {:ok, 1} = ScheduleOccurrences.finish(actor, occurrence.id, "boot-gone", nil, "completed")
      end

      assert %{catch_up_left: 1, catch_up_until: %DateTime{}} = row!(schedule)

      script!([%{"ran" => true}])
      scheduler = scheduler!()

      wait_until(fn ->
        length(occurrences(ctx, schedule)) == 3 and row!(schedule).catch_up_left == 0
      end)

      send(scheduler, {:fire, instance(), schedule.id})
      _ = :sys.get_state(scheduler)

      assert fired_times(ctx, schedule) ==
               for(n <- 0..2, do: hours_after(schedule.next_run_at, n))

      wait_until(fn -> length(ScriptedWorker.calls()) == 1 end)
      assert DateTime.compare(row!(schedule).next_run_at, DateTime.utc_now()) == :gt
    end

    test "a skip schedule whose timer fires within the jitter after its due time fires once, every time",
         %{ctx: ctx} do
      # The scheduler adds up to 30 s to a timer (`jitter_ms/1`); a fire
      # that late, or a little later still, is the ordinary occurrence.
      lateness = [1, 15, 29, 30, 33]
      script!(List.duplicate(%{"ran" => true}, length(lateness)))

      late =
        for seconds <- lateness,
            do: due!(create_schedule(ctx, %{cron_expression: hourly_away()}), seconds)

      # Past the bound it is a missed time, and skip skips it.
      missed = due!(create_schedule(ctx, %{cron_expression: hourly_away()}), 40)
      scheduler = scheduler!()

      wait_until(fn ->
        Enum.all?(late, &match?([%{state: "completed"}], occurrences(ctx, &1)))
      end)

      for schedule <- [missed | late], do: send(scheduler, {:fire, instance(), schedule.id})
      _ = :sys.get_state(scheduler)

      for schedule <- late do
        assert fired_times(ctx, schedule) == [schedule.next_run_at]
      end

      assert fired_times(ctx, missed) == []
      assert DateTime.compare(row!(missed).next_run_at, DateTime.utc_now()) == :gt
      assert length(ScriptedWorker.calls()) == length(lateness)
    end

    @tag timeout: 120_000
    test "a stop and restart across several due times under skip skips only the missed ones and fires the next ordinary one",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      # Every minute: the next ordinary time is within the bound or less
      # than half a minute ahead, so the case waits at most that long.
      schedule = create_schedule(ctx, %{cron_expression: "* * * * *"})
      stopped_at = DateTime.add(DateTime.utc_now(), -6 * 60, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: stopped_at]
        )

      started = DateTime.utc_now()
      _scheduler = scheduler!()

      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end, 45_000)

      assert [fired] = fired_times(ctx, schedule)
      bound = Scheduler.missed_bound_ms()
      assert DateTime.diff(fired, started, :millisecond) > -bound
      assert length(ScriptedWorker.calls()) == 1
    end

    test "a walk across both daylight-saving changes fires each UTC time once, and a cursor set back to a fired time fires nothing again",
         %{ctx: ctx} do
      # Expressions are UTC: the weeks around the American (8 March) and
      # European (29 March) changes are 24 hours apart day by day. The time
      # of day is twelve hours from now: once the walk has fired its 24 and
      # the episode has closed on the first time the bound does not call
      # missed, that time is still hours ahead, so the claims below hold
      # rather than fire today's time.
      {expression, time_of_day} = daily_away()

      schedule =
        create_schedule(ctx, %{
          cron_expression: expression,
          concurrency: "allow",
          missed_runs: "catch_up",
          catch_up_limit: Scheduler.max_catch_up()
        })

      first = DateTime.new!(~D[2026-03-06], time_of_day)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: first]
        )

      for _ <- 1..Scheduler.max_catch_up() do
        assert {:ok, _} =
                 ScheduleOccurrences.claim(
                   instance(),
                   row!(schedule),
                   "node-a",
                   cadence(schedule)
                 )
      end

      fired = fired_times(ctx, schedule)
      assert fired == for(n <- 0..23, do: DateTime.add(first, n * 86_400, :second))
      assert row!(schedule).catch_up_left == 0

      assert :held =
               ScheduleOccurrences.claim(instance(), row!(schedule), "node-a", cadence(schedule))

      # A clock set back can leave a cursor naming a time that fired; it
      # is moved past, and fires nothing.
      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: List.last(fired)]
        )

      assert :held =
               ScheduleOccurrences.claim(instance(), row!(schedule), "node-b", cadence(schedule))

      assert fired_times(ctx, schedule) == fired
      assert DateTime.compare(row!(schedule).next_run_at, List.last(fired)) == :gt
    end

    test "a forbid time held past the bound by an overrunning run is dropped under skip and fired within the limit under catch_up",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      bound = Scheduler.missed_bound_ms()

      held =
        for attrs <- [%{}, %{missed_runs: "catch_up", catch_up_limit: 1}] do
          schedule = create_schedule(ctx, Map.merge(%{concurrency: "forbid"}, attrs))

          # The run of the time before is still going.
          Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
            id: "occ_overrun_#{schedule.id}",
            athanor_id: ctx.athanor_id,
            schedule_id: schedule.id,
            scheduled_for: DateTime.add(DateTime.utc_now(), -3_600, :second),
            state: "claimed",
            claimed_by: "boot-overrun",
            claimed_at: Arca.ServerMetaStorage.now!()
          })

          # Due within the bound, the time waits behind the run under
          # either policy.
          due = due!(schedule)
          assert :overlapping = ScheduleOccurrences.claim(instance(), due, "node-a", cadence(due))
          due
        end

      # The run overran: by the time the scheduler looks again, the time
      # it held back is older than the bound.
      [skip, catch_up] =
        for schedule <- held do
          late = DateTime.add(Arca.ServerMetaStorage.now!(), -(bound + 5_000), :millisecond)

          {1, _} =
            Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
              set: [next_run_at: late]
            )

          %{schedule | next_run_at: late}
        end

      # Under skip it is dropped, though the run is still going.
      assert :skipped = ScheduleOccurrences.claim(instance(), skip, "node-a", cadence(skip))
      refute Enum.any?(fired_times(ctx, skip), &(DateTime.compare(&1, skip.next_run_at) == :eq))
      assert DateTime.compare(row!(skip).next_run_at, skip.next_run_at) == :gt

      # Under catch_up it still waits for the run, then fires once it ends.
      assert :overlapping =
               ScheduleOccurrences.claim(instance(), catch_up, "node-a", cadence(catch_up))

      {:ok, 1} =
        ScheduleOccurrences.finish(
          actor,
          "occ_overrun_#{catch_up.id}",
          "boot-overrun",
          nil,
          "completed"
        )

      assert {:ok, %{scheduled_for: fired}} =
               ScheduleOccurrences.claim(instance(), row!(catch_up), "node-a", cadence(catch_up))

      assert DateTime.compare(fired, catch_up.next_run_at) == :eq

      # The limit of 1 is spent: the episode closed on the first time not missed.
      row = row!(catch_up)
      assert {row.catch_up_until, row.catch_up_left} == {nil, 0}
      assert DateTime.compare(row.next_run_at, catch_up.next_run_at) == :gt
    end

    test "the catch-up ceiling is the table's: max_catch_up/0 is accepted and one more refused",
         %{ctx: ctx} do
      assert Scheduler.max_catch_up() == 24
      create_schedule(ctx, %{missed_runs: "catch_up", catch_up_limit: Scheduler.max_catch_up()})

      assert {:error, {:validation, %{catch_up_limit: [_ | _]}}} =
               CronSchedule.create(Sanctum.Context.actor(ctx), %{
                 user_id: ctx.user_id,
                 athanor_id: ctx.athanor_id,
                 name: "over-#{System.unique_integer([:positive])}",
                 cron_expression: "0 * * * *",
                 reference: "r:local.test:1.0.0",
                 resolved_reference: "r:local.test:1.0.0",
                 profile_id: @profile_id,
                 missed_runs: "catch_up",
                 catch_up_limit: Scheduler.max_catch_up() + 1,
                 cap: 1_000
               })
    end

    test "the missed bound is the larger of the jitter cap and the slot lease, with the delivery slack" do
      assert Scheduler.missed_bound_ms() == max(30_000, Cyfr.Instances.Lease.lease_ms()) + 5_000
    end
  end

  test "a runner that dies leaves a started occurrence uncertain", %{ctx: ctx} do
    script!([:hang])
    schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
    pid = scheduler!()

    wait_until(fn -> map_size(:sys.get_state(pid).tasks) == 1 end)
    wait_until(fn -> match?([_], ScriptedWorker.calls()) end, 5_000)
    assert [%{state: "started"}] = occurrences(ctx, schedule)

    # The hung runner is killed underneath the scheduler.
    [task_pid] =
      for {_, p, _, _} <- Supervisor.which_children(Opus.Schedules.TaskSupervisor),
          is_pid(p),
          do: p

    Process.exit(task_pid, :kill)

    wait_until(fn -> match?([%{state: "uncertain"}], occurrences(ctx, schedule)) end)
    assert [%{execution_id: run}] = occurrences(ctx, schedule)

    # Its outcome is not known: the schedule says so and names the run,
    # and never says it failed.
    wait_until(fn ->
      match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    assert {:ok,
            %{
              run_count: 0,
              error_count: 1,
              last_error:
                "Last run did not report its end, so whether it had its effect is not known.",
              last_execution_id: ^run
            }} = CronSchedule.get_for_daemon(instance(), schedule.id)
  end

  # The run's attempt hears its waiter die too, and lapses the row (status
  # failed, class uncertain), most often after the scheduler has read it
  # still open. Held until the lapse is written, the scheduler reads the
  # lapsed row, and says the same.
  test "a runner that dies and whose run lapsed first leaves the schedule's outcome unknown",
       %{ctx: ctx} do
    script!([:hang])
    schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
    pid = scheduler!()

    wait_until(fn -> map_size(:sys.get_state(pid).tasks) == 1 end)
    wait_until(fn -> match?([_], ScriptedWorker.calls()) end, 5_000)
    assert [%{state: "started", execution_id: run}] = occurrences(ctx, schedule)

    [task_pid] =
      for {_, p, _, _} <- Supervisor.which_children(Opus.Schedules.TaskSupervisor),
          is_pid(p),
          do: p

    :ok = :sys.suspend(pid)
    Process.exit(task_pid, :kill)

    wait_until(fn ->
      match?(
        %{status: "failed", error_class: "uncertain"},
        Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), run)
      )
    end)

    :ok = :sys.resume(pid)

    wait_until(fn -> match?([%{state: "uncertain"}], occurrences(ctx, schedule)) end)

    wait_until(fn ->
      match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    assert {:ok,
            %{
              run_count: 0,
              error_count: 1,
              last_error:
                "Last run did not report its end, so whether it had its effect is not known.",
              last_execution_id: ^run
            }} = CronSchedule.get_for_daemon(instance(), schedule.id)
  end

  # A worker service's report that memory ended a runner lapses its run and
  # records the cause on the attempt it lapses: the schedule keeps the
  # run's memory sentence and says its effect is not known, whether the
  # scheduler reads the row as the report's answer reaches it or only once
  # the lapse is written.
  for held? <- [false, true] do
    @held held?
    test "a run whose runner memory ended says so and that its effect is not known " <>
           "(#{if held?, do: "the lapse first", else: "the scheduler running"})",
         %{ctx: ctx} do
      script!([:hang])
      schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
      pid = scheduler!()

      wait_until(fn -> map_size(:sys.get_state(pid).tasks) == 1 end)
      wait_until(fn -> match?([_], ScriptedWorker.calls()) end, 5_000)
      assert [%{state: "started", execution_id: run}] = occurrences(ctx, schedule)
      actor = Sanctum.Context.actor(ctx)

      %{attempt: attempt, service_id: service, boot_id: boot, claimed_by: runner} =
        Arca.ExecutionAttempts.current(actor, run)

      assert is_binary(runner)
      if @held, do: :ok = :sys.suspend(pid)

      :ok =
        Opus.Host.runner_exited(
          %{service: service, boot: boot},
          runner,
          [Prima.Instance.Wire.encode(ctx.instance, attempt)],
          nil,
          :machine
        )

      wait_until(fn ->
        match?(%{status: "failed"}, Arca.Execution.get_tenant(actor, run))
      end)

      assert %{state: "lapsed", ended_by: "machine"} = Arca.ExecutionAttempts.current(actor, run)
      if @held, do: :ok = :sys.resume(pid)

      wait_until(fn ->
        match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
      end)

      assert {:ok,
              %{
                run_count: 0,
                error_count: 1,
                last_error:
                  "Last run stopped: the memory it shares with other work ran out. " <>
                    "Whether it had its effect is not known.",
                last_execution_id: ^run
              }} = CronSchedule.get_for_daemon(instance(), schedule.id)
    end
  end

  # A lapse is told by its attempt, never by its words: a run that fails
  # itself in the very words a lapse keeps closed its attempt, and failed.
  test "a run that fails in a lapse's words still failed", %{ctx: ctx} do
    words = "Execution terminated: runner stopped without cleanup"
    script!([{:error, words}])
    schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
    scheduler!()

    wait_until(fn ->
      match?({:ok, %{error_count: 1}}, CronSchedule.get_for_daemon(instance(), schedule.id))
    end)

    assert [%{state: "failed", execution_id: run}] = occurrences(ctx, schedule)

    assert %{status: "failed", error_message: ^words, error_class: "internal"} =
             Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), run)

    said = "Last run failed: " <> Sanctum.Refusals.render(words)

    assert {:ok, %{last_error: ^said, last_execution_id: ^run}} =
             CronSchedule.get_for_daemon(instance(), schedule.id)
  end

  # A run that crashes exits with its stacktrace, whose failing frame holds
  # the arguments `run/6` was called with: the schedule's context and input.
  test "a runner that crashes is logged by its frames' arity, never their arguments", %{
    ctx: ctx
  } do
    script!([:hang])
    schedule = due!(create_schedule(ctx, %{cron_expression: hourly_away()}))
    pid = scheduler!()

    wait_until(fn -> map_size(:sys.get_state(pid).tasks) == 1 end)
    wait_until(fn -> match?([_], ScriptedWorker.calls()) end, 5_000)

    [task_pid] =
      for {_, p, _, _} <- Supervisor.which_children(Opus.Schedules.TaskSupervisor),
          is_pid(p),
          do: p

    args = [schedule, %{id: "occ"}, %{email: @crash_email}, @reference, @crash_input, 1]
    frame = {Scheduler, :run, args, [file: ~c"lib/opus/schedules/scheduler.ex", line: 1]}

    log =
      capture_log(fn ->
        Process.exit(task_pid, {:function_clause, [frame]})
        wait_until(fn -> match?([%{state: "uncertain"}], occurrences(ctx, schedule)) end)
      end)

    refute log =~ @crash_email
    refute log =~ @crash_input
    assert log =~ "execution failed: {:function_clause, [{Opus.Schedules.Scheduler, :run, 6,"
  end

  describe "a CYFR's close" do
    # A row that holds no cursor, whose timer the scheduler derived from
    # the expression (`{:derived, time}`).
    defp uncursored!(ctx, attrs \\ %{}) do
      create_schedule(ctx, Map.merge(%{cron_expression: hourly_away(), next_run_at: nil}, attrs))
    end

    defp cursor(schedule) do
      {:ok, row} = CronSchedule.get_for_daemon(instance(), schedule.id)
      row.next_run_at
    end

    # The timer of `schedule` replaced by one that stands for `at`, derived
    # for the row's missing cursor, as one armed a while before `at` would,
    # and that fires in `fire_in_ms`.
    defp derived_at!(scheduler, schedule, at, fire_in_ms) do
      :sys.replace_state(scheduler, fn state ->
        {old, _armed_for, by} = state.timers[own(schedule.id)]
        Process.cancel_timer(old)
        ref = Process.send_after(scheduler, {:fire, by, schedule.id}, fire_in_ms)
        %{state | timers: Map.put(state.timers, own(schedule.id), {ref, {:derived, at}, by})}
      end)
    end

    # The suite's gate turned `gate_state` in its own state, as a close
    # leaves it (`:closing` first, `:closed` once it ends) while the
    # opening's file is still open, and turned back `:open` when the test
    # ends.
    defp gate!(gate_state) do
      {:ok, gate, _value} = Cyfr.Instances.Registry.lookup({:gate, instance().id})
      on_exit(fn -> :sys.replace_state(gate, &%{&1 | state: :open}) end)
      :sys.replace_state(gate, &%{&1 | state: gate_state})
      gate
    end

    test "a recurring schedule with no cursor has the time its timer stands for stored, and the wake time is it",
         %{ctx: ctx} do
      schedule = uncursored!(ctx)
      scheduler = scheduler!()

      assert {armed, {:derived, due}, _by} = timer(scheduler, schedule.id)
      assert cursor(schedule) == nil
      assert Scheduler.wake_at(instance()) == nil

      assert :ok = Scheduler.flush(instance())
      assert DateTime.compare(cursor(schedule), due) == :eq
      assert DateTime.compare(Scheduler.wake_at(instance()), due) == :eq

      # The timer is held to the stored cursor: the pass keeps it.
      send(scheduler, :standing_pass)
      assert {^armed, {:derived, ^due}, _by} = timer(scheduler, schedule.id)
      assert is_integer(Process.read_timer(armed))
    end

    test "the stored occurrence fires once at the next opening, never the one after its later now",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = uncursored!(ctx)
      scheduler = scheduler!()

      # Its timer was derived for a time just passed, its jitter still to run.
      due = DateTime.add(DateTime.utc_now(), -2, :second)
      derived_at!(scheduler, schedule, due, 3_600_000)

      assert :ok = Scheduler.flush(instance())
      assert :ok = Scheduler.close(instance())
      assert timer(scheduler, schedule.id) == nil

      # The opening at it arms from the rows.
      send(scheduler, %Cyfr.Bus.InstanceEvent{kind: :opened, instance: instance()})
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      assert [%{scheduled_for: fired}] = occurrences(ctx, schedule)
      assert DateTime.compare(fired, due) == :eq

      send(scheduler, :standing_pass)
      _ = :sys.get_state(scheduler)
      assert [_once] = occurrences(ctx, schedule)
      assert DateTime.compare(cursor(schedule), DateTime.utc_now()) == :gt
    end

    test "a one-shot that fired keeps no cursor, a paused row none either, and nothing is due",
         %{ctx: ctx} do
      fired = create_schedule(ctx, %{once: true, next_run_at: nil})
      paused = create_schedule(ctx, %{status: "paused"})
      scheduler!()

      assert :ok = Scheduler.flush(instance())
      assert cursor(fired) == nil
      assert Scheduler.wake_at(instance()) == nil
      assert {:ok, %{status: "paused"}} = CronSchedule.get_for_daemon(instance(), paused.id)
    end

    test "a schedule's stored cursor is its due occurrence, and the earliest is the wake time, overdue as it stands",
         %{ctx: ctx} do
      later = create_schedule(ctx)
      overdue = DateTime.add(DateTime.utc_now(), -7_200, :second)
      park!(later)
      earlier = create_schedule(ctx, %{next_run_at: overdue})

      assert :ok = Scheduler.flush(instance())
      assert DateTime.compare(cursor(earlier), overdue) == :eq
      assert DateTime.compare(Scheduler.wake_at(instance()), overdue) == :eq
    end

    test "after a flush with no close, the armed timer fires its occurrence once", %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = uncursored!(ctx)
      scheduler = scheduler!()

      due = DateTime.add(DateTime.utc_now(), -1, :second)
      derived_at!(scheduler, schedule, due, 3_600_000)
      assert :ok = Scheduler.flush(instance())

      # The close turned back: the timer this opening armed is still the
      # one it holds, and it fires.
      send(scheduler, :standing_pass)
      assert {armed, {:derived, ^due}, by} = timer(scheduler, schedule.id)
      assert is_integer(Process.read_timer(armed))
      send(scheduler, {:fire, by, schedule.id})

      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      assert [%{scheduled_for: fired}] = occurrences(ctx, schedule)
      assert DateTime.compare(fired, due) == :eq

      send(scheduler, :standing_pass)
      _ = :sys.get_state(scheduler)
      assert [_once] = occurrences(ctx, schedule)
    end

    test "a late timer of an ended opening fires nothing, and the live opening's fires",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = create_schedule(ctx)
      scheduler = scheduler!()
      # Its start's passes are done before the row is made due: the timer
      # they armed stays an hour away, and only the case's own messages fire.
      _ = :sys.get_state(scheduler)
      due!(schedule)

      ended = %{instance() | activation: Prima.Instance.new_activation()}
      send(scheduler, {:fire, ended, schedule.id})
      _ = :sys.get_state(scheduler)
      assert occurrences(ctx, schedule) == []

      # This opening's own timer, come after its close ended the gate and
      # before its file is closed.
      gate = gate!(:closed)
      send(scheduler, {:fire, instance(), schedule.id})
      _ = :sys.get_state(scheduler)
      assert occurrences(ctx, schedule) == []

      :sys.replace_state(gate, &%{&1 | state: :open})
      send(scheduler, {:fire, instance(), schedule.id})
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
    end

    test "a fire its closing gate refuses writes nothing and keeps its cursor, and fires once the gate opens again",
         %{ctx: ctx} do
      script!([%{"ran" => true}])
      schedule = create_schedule(ctx)
      scheduler = scheduler!()
      # Its start's passes are done before the row is made due (as above).
      _ = :sys.get_state(scheduler)
      due = due!(schedule).next_run_at
      gate = gate!(:closing)

      send(scheduler, {:fire, instance(), schedule.id})
      _ = :sys.get_state(scheduler)
      assert occurrences(ctx, schedule) == []
      assert DateTime.compare(cursor(schedule), due) == :eq
      assert ScriptedWorker.calls() == []
      assert {_ref, :retry, _by} = timer(scheduler, schedule.id)

      :sys.replace_state(gate, &%{&1 | state: :open})
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      assert [%{scheduled_for: fired}] = occurrences(ctx, schedule)
      assert DateTime.compare(fired, due) == :eq
    end

    test "a run in flight is named outstanding and holds a ticket, which its death returns",
         %{ctx: ctx} do
      script!([:hang])
      before = Cyfr.Instances.Gate.tickets(instance())
      schedule = due!(create_schedule(ctx))
      scheduler = scheduler!()

      wait_until(fn -> map_size(:sys.get_state(scheduler).tasks) == 1 end)
      # Killed only once it hangs in its worker: a run killed mid-query
      # would take its CYFR's lent connection with it.
      wait_until(fn -> match?([_], ScriptedWorker.calls()) end)
      assert [%{id: occurrence}] = occurrences(ctx, schedule)
      assert Scheduler.outstanding(instance()) == [{:schedule_run, schedule.id, occurrence}]
      # The scheduler's task holds one ticket and the attempt it started holds its own.
      assert Cyfr.Instances.Gate.tickets(instance()) == before + 2

      ended = %{instance() | activation: Prima.Instance.new_activation()}
      assert Scheduler.outstanding(ended) == []

      Process.exit(running_task(), :kill)
      wait_until(fn -> Cyfr.Instances.Gate.tickets(instance()) == before end)
      wait_until(fn -> Scheduler.outstanding(instance()) == [] end)
    end

    test "a finished run returns its ticket, and so does a fire that runs nothing", %{ctx: ctx} do
      script!([%{"ran" => true}])
      before = Cyfr.Instances.Gate.tickets(instance())
      schedule = due!(create_schedule(ctx))
      scheduler = scheduler!()

      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end)
      wait_until(fn -> Cyfr.Instances.Gate.tickets(instance()) == before end)

      # Not due: the fire reads the row, claims nothing and is done.
      park!(schedule)
      send(scheduler, {:fire, instance(), schedule.id})
      _ = :sys.get_state(scheduler)
      wait_until(fn -> Cyfr.Instances.Gate.tickets(instance()) == before end)
      assert Scheduler.outstanding(instance()) == []
    end

    test "with no scheduler running, a flush stores the expression's next time and nothing is outstanding",
         %{ctx: ctx} do
      schedule = uncursored!(ctx)
      refute Process.whereis(Scheduler)

      assert :ok = Scheduler.flush(instance())
      assert DateTime.compare(cursor(schedule), DateTime.utc_now()) == :gt
      assert Scheduler.outstanding(instance()) == []
      assert :ok = Scheduler.close(instance())
    end
  end

  test "the scheduler survives an unexpected message" do
    pid = scheduler!()

    assert capture_log(fn ->
             send(pid, :unexpected_test_message)
             :sys.get_state(pid)
           end) =~ "unexpected message"

    assert Process.alive?(pid)
  end

  defmodule Upstream do
    @moduledoc false
    # A loopback upstream that tells the test what it was sent.
    @behaviour Plug

    @impl true
    def init(test), do: test

    @impl true
    def call(conn, test) do
      send(test, {:upstream, %{path: conn.request_path, headers: conn.req_headers}})
      Plug.Conn.send_resp(conn, 200, "scheduled upstream")
    end
  end

  @attached_probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @attached_secret "sk-scheduled-e7-canary-41d9b0"

  describe "a scheduled attached request" do
    # The runner's test reagent, whose `test:probe/api@0.1.0#in-turn` makes
    # the fetch its call names and answers what the fetch answered, published as a
    # reagent of the person's own whose need `api_key` CYFR attaches by
    # header, its entry bound until
    # `until` under a consent that admits scheduled runs. Answers its
    # reference and the profile schedules name.
    defp attached_probe!(ctx, port, until) do
      walk = Sanctum.TestContext.via(ctx, :prism)
      name = "scheduled-probe-#{System.unique_integer([:positive])}"

      manifest = %{
        "name" => name,
        "version" => "1.0.0",
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:upstream.test",
            "reason" => "to call the upstream with your key",
            "fields" => ["KEY"],
            "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
            "hosts" => ["127.0.0.1"]
          }
        },
        "caps" => %{
          "egress" => %{
            "domains" => ["127.0.0.1"],
            "methods" => ["GET"],
            "schemes" => ["http"],
            "private_ips" => ["127.0.0.1"]
          }
        }
      }

      {:ok, _reagent} =
        Compendium.Registry.publish_bytes(
          walk,
          File.read!(@attached_probe),
          %{
            name: name,
            version: "1.0.0",
            manifest: Jason.encode!(manifest)
          },
          unit_files: probe_unit_files()
        )

      {:ok, entry} =
        Sanctum.TestContext.create_vault(walk, %{
          name: "#{name} key",
          kind: "api_key",
          provider_hint: "upstream.test",
          fields: %{"KEY" => @attached_secret},
          destination: %{"hosts" => ["127.0.0.1"], "scheme" => "http", "port" => port}
        })

      ref = "r:local." <> name

      decisions = %{
        ref: ref,
        bindings: [
          %{
            need: "api_key",
            entry_id: entry.id,
            lifetime: %{kind: "until", until: DateTime.to_iso8601(until)}
          }
        ]
      }

      {:ok, plan} = Sanctum.Consent.Plan.plan(walk, %{ref: ref})
      {:ok, preview} = Sanctum.Consent.Commit.preview(walk, decisions)

      {:ok, %{profile_id: profile_id}} =
        Sanctum.Consent.Commit.commit(walk, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: plan.expected_consent_revision
        })

      {ref <> ":1.0.0", profile_id}
    end

    # The probe's WIT folder, as its unit carries it beside the component:
    # registration derives its functions from the two together.
    defp probe_unit_files do
      root = Path.join(Path.dirname(@attached_probe), "wit")

      for path <- Enum.sort(Path.wildcard(Path.join(root, "**/*.wit"))),
          do: {["wit" | Path.split(Path.relative_to(path, root))], File.read!(path)}
    end

    # What the guest of `execution_id` answered as its runner closed it,
    # read once the suite's wire has recorded that call.
    defp scheduled_answer(execution_id) do
      Cyfr.Test.TwoServices.settled!()

      [%{args: %{"outcome" => %{"output" => output}}}] =
        Cyfr.Test.TwoServices.calls(:complete, execution_id)

      output
    end

    test "a scheduled attached request succeeds before expiry and is refused after it", %{
      ctx: ctx
    } do
      upstream =
        start_supervised!(
          {Bandit, plug: {Upstream, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
      Cyfr.Test.TwoServices.watch!()

      until = DateTime.utc_now() |> DateTime.add(600, :second) |> DateTime.truncate(:second)
      {reference, profile_id} = attached_probe!(ctx, port, until)

      # One fetch naming the need CYFR attaches the key for, read whole.
      call = %{
        "function" => "test:probe/api@0.1.0#in-turn",
        "args" => %{
          "ops" => [
            %{
              "fetch" => %{
                "method" => "get",
                "url" => "http://127.0.0.1:#{port}/scheduled",
                "headers" => [],
                "body" => "",
                "fill" => 0,
                "connection" => "api_key",
                "end" => true
              }
            }
          ]
        }
      }

      # Its cadence's next time is half an hour away: only the fires this
      # case makes run it.
      schedule =
        due!(
          create_schedule(ctx, %{
            cron_expression: hourly_away(),
            reference: reference,
            resolved_reference: reference,
            profile_id: profile_id,
            input: Jason.encode!(call)
          })
        )

      pid = scheduler!()

      # Before the instant: the fire runs the probe in a runner, and CYFR
      # attaches the key to its request.
      wait_until(fn -> match?([%{state: "completed"}], occurrences(ctx, schedule)) end, 30_000)
      assert [%{execution_id: first}] = occurrences(ctx, schedule)

      assert %{
               "results" => [%{"ok" => %{"fetched" => %{"status" => 200, "body" => body}}}],
               "millis" => millis
             } = scheduled_answer(first)

      assert is_integer(millis)

      assert Base.decode64!(body) == "scheduled upstream"
      assert_receive {:upstream, sent}, 5_000
      assert sent.path == "/scheduled" and {"x-api-key", @attached_secret} in sent.headers

      # Held across the binding's instant: no tick fires the schedule
      # meanwhile, so the one fire after it is the case's own. The instant
      # passes on the binding's row, which each use reads; the wall clock
      # passing it is waited out once, end to end, by
      # `Cyfr.AttachedFetchTest`.
      park!(schedule)
      ConsentFixtures.lapse_bindings!(ctx, profile_id)

      # After it: the next fire is admitted and its request refused before
      # any upstream request. The refusal is what the reagent's fetch
      # answered, so it is the reagent's result, and the run completes.
      _ = due!(schedule)
      send(pid, {:fire, instance(), schedule.id})

      wait_until(fn -> length(occurrences(ctx, schedule)) == 2 end, 30_000)

      wait_until(
        fn -> Enum.all?(occurrences(ctx, schedule), &(&1.state == "completed")) end,
        30_000
      )

      [%{execution_id: second}] =
        Enum.reject(occurrences(ctx, schedule), &(&1.execution_id == first))

      assert %{
               "results" => [
                 %{"err" => %{"refused" => %{"kind" => "grant_expired", "message" => message}}}
               ]
             } = scheduled_answer(second)

      assert message == Prima.Refusal.message(:grant_expired)
      refute_received {:upstream, _sent}
    end
  end

  # The open activation: the lease's owner every claimant names.
  defp activation do
    {:ok, activation} = Arca.ControlPlane.owner(instance())
    activation
  end

  # The suite's CYFR: the one every fixture's actor and context acts in.
  defp instance, do: Arca.Test.SuiteBoot.instance()

  # A CYFR whose gate is closing and whose file has shut: listed open
  # (`Cyfr.Instances.open_instances/0`), acting for nothing, and every read
  # of its file `{:error, :instance_closed}`. Its gate goes with the test.
  defp closing_cyfr! do
    gone = %Prima.Instance{id: "closed-#{System.unique_integer([:positive])}", activation: "gone"}
    test = self()

    gate =
      spawn_link(fn ->
        {:ok, _} =
          Registry.register(
            Cyfr.Instances.Registry,
            {:gate, gone.id},
            {gone.activation, :closing}
          )

        send(test, :listed)
        receive do: (:stop -> :ok)
      end)

    on_exit(fn -> send(gate, :stop) end)
    assert_receive :listed
    gone
  end

  # The key of the suite's CYFR's schedule `id` in the scheduler's timers.
  defp own(id), do: {Arca.Test.SuiteBoot.instance().id, id}

  # The scheduler's timer of the suite's CYFR's schedule `id`.
  defp timer(scheduler, id),
    do: :sys.get_state(scheduler).timers[{Arca.Test.SuiteBoot.instance().id, id}]
end
