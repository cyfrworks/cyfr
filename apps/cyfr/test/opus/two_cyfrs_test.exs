# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), holding the
  same local ids, what Opus holds for one is reached through that one
  alone: an attempt, a run, a brain and a browser of the same ids are each
  CYFR's own, a lapse or a stop in one leaves the other's running, an ask
  or a thread's announcement in one never waits on the other's, a close's
  quiesce of one stops its program holders and none of the other's, the slot
  diagnostic shows a CYFR its own holders and counts, and the scheduler
  keeps each CYFR's timers, runs in flight, sightings and recovery apart,
  and lets no ended opening change a timer.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.Cron, only: [hourly_away: 0]

  alias Arca.CronSchedule
  alias Cyfr.Test.Instances
  alias Opus.Schedules.Scheduler

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} = context do
    Arca.Cache.init()

    # Registered before the owners, so it runs once `checkout!/1`'s stop of
    # the test's work has run: no run a scheduler started is left.
    if context[:runs_checked],
      do: on_exit(fn -> assert Task.Supervisor.children(Opus.Schedules.TaskSupervisor) == [] end)

    _owners = Instances.checkout!()
    {:ok, a: Instances.a(), b: b}
  end

  # A process holding `value` under `id` in `registry`, as a run's own
  # process holds its entry, until the test ends.
  defp registered!(registry, id, value) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, _owner} = Registry.register(registry, id, value)
        send(test, {:registered, self()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:registered, ^pid}, 5_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp execution_id, do: "exe_two_cyfrs_#{System.unique_integer([:positive])}"

  # The athanors differ: the replay window's cache key names the athanor
  # and not the CYFR (`Arca.Cache.Keys.exec_events/2`).
  test "a run of the same id in each CYFR streams through a buffer and a numbering of its own",
       %{a: a, b: b} do
    id = execution_id()
    by_a = %{instance: a, athanor_id: "ath_two_cyfrs_events_a"}
    by_b = %{instance: b, athanor_id: "ath_two_cyfrs_events_b"}

    assert {:ok, "0.1"} = Opus.Events.push(id, %{"from" => "a"}, by_a, origin: "host")
    assert {:ok, "0.1"} = Opus.Events.push(id, %{"from" => "b"}, by_b, origin: "host")

    assert [%{sequence: "0.1", data: %{"from" => "a"}}] =
             Opus.Events.since(a, id, {0, 0}, by_a.athanor_id)

    assert [%{sequence: "0.1", data: %{"from" => "b"}}] =
             Opus.Events.since(b, id, {0, 0}, by_b.athanor_id)
  end

  # Two CYFRs hold the same local ids; each `{key, value}` is registered
  # under its CYFR's key (`Opus.Attempt.registry_key/2`) by a process of its
  # own. On a key without the CYFR the second registration is refused.
  defp twins!(registry, local, value_a, value_b, %{a: a, b: b}) do
    {registered!(registry, Opus.Attempt.registry_key(a, local), value_a),
     registered!(registry, Opus.Attempt.registry_key(b, local), value_b)}
  end

  test "an attempt of one id in each CYFR is found in its own and in no other",
       %{a: a, b: b} = cyfrs do
    id = execution_id()

    {in_a, in_b} =
      twins!(Opus.Attempt.Registry, id, {a, "att_two_cyfrs"}, {b, "att_two_cyfrs"}, cyfrs)

    assert Opus.Attempt.whereis(a, id) == in_a
    assert Opus.Attempt.whereis(b, id) == in_b
  end

  test "a lapse of an attempt in one CYFR leaves the other's attempt of the same ids, on the same service and boot, running",
       %{a: a, b: b} do
    id = execution_id()
    attempt = "att_two_cyfrs_lapse"
    test = self()

    # An attempt told to stop says so and stops.
    attempt! = fn instance, side ->
      key = Opus.Attempt.registry_key(instance, id)

      spawn(fn ->
        {:ok, _owner} = Registry.register(Opus.Attempt.Registry, key, {instance, attempt})
        send(test, {:registered, self()})

        receive do
          {:"$gen_call", from, {:stop_unclosed, ^attempt, _holder}} ->
            send(test, {:stopped, side})
            GenServer.reply(from, :ok)
        end
      end)
    end

    for {instance, side} <- [{a, :a}, {b, :b}] do
      pid = attempt!.(instance, side)
      assert_receive {:registered, ^pid}, 5_000
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    holder = %{service_id: "wrk_two_cyfrs", boot_id: "boot_two_cyfrs"}
    assert :ok = Opus.Attempt.stop_unclosed(a, attempt, holder)

    assert_received {:stopped, :a}
    refute_received {:stopped, :b}
  end

  test "a stop for one CYFR leaves the other's run of the same id running",
       %{a: a, b: b} = cyfrs do
    id = execution_id()
    {in_a, in_b} = twins!(Opus.Registry, id, {a, :running}, {b, :running}, cyfrs)

    assert :ok = Opus.Dispatch.stop(b, id)
    # Ordered behind any exit signal the stop sent this process.
    refute Process.alive?(in_b)
    assert Process.alive?(in_a)
  end

  test "a thread's brain and a person's browser of the same ids are each CYFR's own",
       %{a: a, b: b} = cyfrs do
    {brain_a, brain_b} = twins!(Opus.Brain.Registry, {"ath_twin", "thr_twin"}, a, b, cyfrs)
    assert Opus.Brain.whereis(a, "ath_twin", "thr_twin") == brain_a
    assert Opus.Brain.whereis(b, "ath_twin", "thr_twin") == brain_b

    browser = {"ath_twin", "usr_twin", :person}
    {browser_a, browser_b} = twins!(Opus.Browser.Registry, browser, a, b, cyfrs)

    assert [{^browser_a, ^a}] =
             Registry.lookup(Opus.Browser.Registry, Opus.Attempt.registry_key(a, browser))

    assert [{^browser_b, ^b}] =
             Registry.lookup(Opus.Browser.Registry, Opus.Attempt.registry_key(b, browser))
  end

  # A holder's stand-in, registered in `registry` under `key` with `value`
  # as the holder's process is, and stopped as a holder is.
  defp stand_in!(registry, key, value) do
    {:ok, pid} = Agent.start(fn -> {:ok, _owner} = Registry.register(registry, key, value) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  test "an operator's close's quiesce of one opening stops its brains, browsers, terminals, " <>
         "program clients and connections, and the other CYFR's and an ended opening's of " <>
         "the same ids run on",
       %{a: a, b: b} do
    ended = %{a | activation: Prima.Instance.new_activation()}
    person = {"ath_twin", "usr_twin"}

    stand_ins = fn instance, tag ->
      [
        stand_in!(
          Opus.Brain.Registry,
          Opus.Attempt.registry_key(instance, {"ath_twin", "thr_" <> tag}),
          instance
        ),
        stand_in!(
          Opus.Browser.Registry,
          Opus.Attempt.registry_key(instance, {"ath_twin", "usr_" <> tag, :person}),
          instance
        ),
        stand_in!(
          Opus.Programs.Registry,
          {:terminal, "trm_#{instance.id}_#{tag}"},
          {instance, person}
        ),
        stand_in!(
          Opus.ToolServers.ServerRegistry,
          Opus.ToolServers.Server.key(instance, "srv_" <> tag, "ath_twin"),
          {instance.activation, "digest"}
        ),
        stand_in!(
          Opus.Programs.Mcp.Registry,
          Opus.Programs.Mcp.key(instance, "prg_" <> tag, "ath_twin"),
          {instance.activation, "digest"}
        )
      ]
    end

    in_a = stand_ins.(a, "twin")
    # An ended opening of A holds other local ids: the live one's are taken.
    in_ended = stand_ins.(ended, "ended")
    in_b = stand_ins.(b, "twin")

    for participant <- [
          Opus.Programs,
          Opus.Browser,
          Opus.Programs.Terminal,
          Opus.Programs.Mcp,
          Opus.ToolServers.ServerSupervisor
        ],
        do: assert(participant.quiesce(a) == :ok)

    # Each quiesce answers once what it stopped has ended.
    refute Enum.any?(in_a, &Process.alive?/1)
    assert Enum.all?(in_ended ++ in_b, &Process.alive?/1)
  end

  test "the slot diagnostic shows a CYFR its own holders, athanors and counts, never the other's",
       %{a: a, b: b} do
    athanor = "ath_two_cyfrs_slots_#{System.unique_integer([:positive])}"
    test = self()

    status = fn instance ->
      ctx = Sanctum.TestContext.platform(instance: instance)
      {:ok, status} = Opus.Provider.handle("execution", ctx, %{"action" => "status"})
      status
    end

    before = %{a: status.(a), b: status.(b)}

    for {instance, count} <- [{a, 2}, {b, 1}], _ <- 1..count do
      key = Opus.Attempt.slot_key(instance, athanor)

      pid =
        spawn(fn ->
          {:ok, _ref} = Prima.Slots.acquire(Opus.Slots, key, :root, wait_ms: 1_000)
          send(test, {:holding, self()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:holding, ^pid}, 5_000
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    for {instance, side, count} <- [{a, :a, 2}, {b, :b, 1}] do
      was = before[side]
      now = status.(instance)

      assert now.keys[athanor] == count
      assert Enum.count(now.holders, &(&1.key == athanor)) == count
      # Nothing it shows is keyed by another CYFR: every key is an athanor.
      assert Enum.all?(Map.keys(now.keys), &is_binary/1)
      assert Enum.all?(now.holders, &is_binary(&1.key))

      # Its counts grew by its own holders alone, and the cap is the machine's.
      assert now.active - was.active == count
      assert now.root_active - was.root_active == count
      assert was.available - now.available == count
      assert now.max == was.max and now.key_max == was.key_max
      assert now.active == length(now.holders)
    end
  end

  # One CYFR's announcement of a thread takes a lock its own: the other's
  # thread of the same id never waits on it.
  test "a thread's announcement in one CYFR takes a lock the other's thread of the same id does not",
       %{a: a, b: b} do
    thread = "thr_two_cyfrs_#{System.unique_integer([:positive])}"
    :erlang.trace_pattern({:global, :trans, 3}, true, [])
    on_exit(fn -> :erlang.trace_pattern({:global, :trans, 3}, false, []) end)

    [in_a, in_b] =
      for instance <- [a, b] do
        actor = Sanctum.Context.actor(%{Sanctum.TestContext.local() | instance: instance})

        caller =
          spawn(fn ->
            receive do
              :go -> Cyfr.Providers.Threads.changed(actor, thread)
            end
          end)

        :erlang.trace(caller, true, [:call, {:tracer, self()}])
        send(caller, :go)

        assert_receive {:trace, ^caller, :call,
                        {:global, :trans, [{lock, ^caller}, _fun, _nodes]}},
                       5_000

        lock
      end

    assert in_a != in_b
  end

  # A's attempt holds its ask mid-admission; B's attempt of the same ids
  # asks the same ask meanwhile and reaches its own admission.
  test "an ask admitted in one CYFR never waits on the other's attempt of the same ids",
       %{a: a, b: b} do
    execution = execution_id()
    attempt = "att_two_cyfrs_ask"
    test = self()

    attempt! = fn instance, side ->
      key = Opus.Attempt.registry_key(instance, execution)
      run = %{attempt: attempt, ctx: %{Sanctum.TestContext.local() | instance: instance}}

      spawn(fn ->
        {:ok, _owner} = Registry.register(Opus.Attempt.Registry, key, {instance, attempt})
        send(test, {:registered, self()})
        answer_asks(test, side, run)
      end)
    end

    for {instance, side} <- [{a, :a}, {b, :b}] do
      pid = attempt!.(instance, side)
      assert_receive {:registered, ^pid}, 5_000
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    request = %{action: "delete_table", summary: "Drop users", operation: "DROP TABLE users"}

    ask = fn instance ->
      Opus.Host.Question.ask(
        %{instance: instance, execution_id: execution, nonce: "n_two_cyfrs"},
        1,
        request
      )
    end

    asking_a = Task.async(fn -> ask.(a) end)
    assert_receive {:admitting, :a, held}, 5_000

    asking_b = Task.async(fn -> ask.(b) end)
    assert_receive {:admitting, :b, from_b}, 5_000
    GenServer.reply(from_b, {:error, :lost})
    assert {:error, :lost} = Task.await(asking_b)

    GenServer.reply(held, {:error, :lost})
    assert {:error, :lost} = Task.await(asking_a)
  end

  # The attempt's side of an ask: its admission, bound and decided in the
  # attempt's own process, held for the test to answer.
  defp answer_asks(test, side, run) do
    receive do
      {:"$gen_call", from, {:call, _caller, {:line, 1, {:question_ask, _digest}, %{}}}} ->
        send(test, {:admitting, side, from})
        answer_asks(test, side, run)
    end
  end

  describe "the scheduler" do
    setup %{a: a, b: b} do
      Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)

      # Both openings act here, so a pass walks each of them.
      assert {:ok, _activation} = Arca.ControlPlane.owner(a)
      assert {:ok, _activation} = Arca.ControlPlane.owner(b)

      # The same schedule, its person and athanor in each CYFR's file.
      schedule = "sched_two_cyfrs_#{System.unique_integer([:positive])}"

      for instance <- [a, b] do
        Arca.Instance.bind(instance, fn ->
          {ctx, _person} =
            Sanctum.TestContext.person!(%{Sanctum.TestContext.local() | instance: instance})

          {:ok, _row} =
            CronSchedule.create(Sanctum.Context.actor(ctx), %{
              id: schedule,
              user_id: ctx.user_id,
              set_by: "person",
              athanor_id: ctx.athanor_id,
              name: "two-cyfrs-" <> schedule,
              cron_expression: hourly_away(),
              reference: "r:local.test:1.0.0",
              resolved_reference: "r:local.test:1.0.0",
              input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
              next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
              cap: 1_000
            })
        end)
      end

      # Its start's passes (`handle_continue/2`) are done before a case
      # writes a row they would otherwise read.
      scheduler = start_supervised!(Scheduler)
      _ = :sys.get_state(scheduler)
      {:ok, schedule: schedule, scheduler: scheduler}
    end

    defp timer(scheduler, instance, schedule),
      do: :sys.get_state(scheduler).timers[{instance.id, schedule}]

    test "a standing pass over one CYFR keeps the other's timer of the same schedule, and drops only its own",
         %{a: a, b: b, schedule: schedule, scheduler: scheduler} do
      assert {in_a, _armed_for, ^a} = timer(scheduler, a, schedule)
      assert {in_b, _armed_for, ^b} = timer(scheduler, b, schedule)
      assert in_a != in_b

      send(scheduler, :standing_pass)
      assert {^in_a, _armed_for, ^a} = timer(scheduler, a, schedule)
      assert {^in_b, _armed_for, ^b} = timer(scheduler, b, schedule)

      # A's row gone: A's pass drops A's timer, and B's stays armed.
      Arca.Instance.bind(a, fn ->
        Arca.Repo.query!("DELETE FROM cron_schedules WHERE id = ?", [schedule])
      end)

      send(scheduler, :standing_pass)
      assert timer(scheduler, a, schedule) == nil
      assert {^in_b, _armed_for, ^b} = timer(scheduler, b, schedule)
      assert is_integer(Process.read_timer(in_b))
    end

    test "a timer an ended opening armed fires nothing, and leaves the CYFR's current timer armed",
         %{a: a, schedule: schedule, scheduler: scheduler} do
      assert {current, armed_for, ^a} = timer(scheduler, a, schedule)

      # The message a timer of A's previous opening sends when it fires.
      ended = %{a | activation: Prima.Instance.new_activation()}
      refute Cyfr.Instances.live?(ended)
      send(scheduler, {:fire, ended, schedule})
      send(scheduler, {:recheck, ended, schedule})

      assert {^current, ^armed_for, ^a} = timer(scheduler, a, schedule)
      assert is_integer(Process.read_timer(current))

      assert [] =
               Arca.Instance.bind(a, fn ->
                 Arca.Repo.query!(
                   "SELECT id FROM schedule_occurrences WHERE schedule_id = ?",
                   [schedule]
                 ).rows
               end)
    end

    # Each CYFR's occurrences table renamed in the test's transaction: a
    # recovery pass that reads a CYFR's file fails there and asks again
    # for that CYFR.
    @tag capture_log: true
    test "a recovery one CYFR asks for reads its own file and nothing of the other's",
         %{a: a, b: b, scheduler: scheduler} do
      for instance <- [a, b] do
        Arca.Instance.bind(instance, fn ->
          Arca.Repo.query!(
            "ALTER TABLE schedule_occurrences RENAME TO schedule_occurrences_unread"
          )
        end)
      end

      :sys.replace_state(scheduler, &%{&1 | recovery_for: MapSet.new([a.id])})
      send(scheduler, :recover_occurrences)
      %{recovery_for: asked} = :sys.get_state(scheduler)

      assert MapSet.member?(asked, a.id), "A's pass read A's file"
      refute MapSet.member?(asked, b.id), "A's pass read B's file"
    end

    # Each CYFR's schedules table renamed in the test's transaction: a
    # load that reads a CYFR's file fails there and keeps it for the retry.
    @tag capture_log: true
    test "a load retry for one CYFR's failed read reads nothing of the other's",
         %{a: a, b: b, scheduler: scheduler} do
      for instance <- [a, b] do
        Arca.Instance.bind(instance, fn ->
          Arca.Repo.query!("ALTER TABLE cron_schedules RENAME TO cron_schedules_unread")
        end)
      end

      :sys.replace_state(scheduler, &%{&1 | load_failed: [a]})
      send(scheduler, :retry_load)
      %{load_failed: failed} = :sys.get_state(scheduler)

      assert Enum.any?(failed, &Prima.Instance.same?(&1, a)), "A's retry read A's file"
      refute Enum.any?(failed, &Prima.Instance.same?(&1, b)), "A's retry read B's file"
    end

    # A's previous opening started a run of the schedule; A opened again
    # (its live opening armed the timer), and the run's task ends now.
    test "a run of an ended opening that ends after the reopen leaves the live opening's timer armed",
         %{a: a, schedule: schedule, scheduler: scheduler} do
      assert {current, armed_for, ^a} = timer(scheduler, a, schedule)

      ended = %{a | activation: Prima.Instance.new_activation()}
      refute Cyfr.Instances.live?(ended)

      ref = make_ref()

      task = %{
        schedule_id: schedule,
        occurrence_id: "occ_two_cyfrs_ended",
        feed?: false,
        ctx: %{Sanctum.TestContext.local() | instance: ended},
        generation: {ended, {:ok, 1}}
      }

      :sys.replace_state(scheduler, &%{&1 | tasks: Map.put(&1.tasks, ref, task)})
      send(scheduler, {:DOWN, ref, :process, self(), :normal})

      assert {^current, ^armed_for, ^a} = timer(scheduler, a, schedule)
      assert is_integer(Process.read_timer(current))
    end

    # A writer's cast naming A's previous opening, answered after the reopen.
    test "a cast naming an ended opening leaves the live opening's timer armed",
         %{a: a, schedule: schedule, scheduler: scheduler} do
      assert {current, armed_for, ^a} = timer(scheduler, a, schedule)
      ended = %{a | activation: Prima.Instance.new_activation()}

      for cast <- [&Scheduler.update/2, &Scheduler.remove/2, &Scheduler.pause/2] do
        :ok = cast.(ended, schedule)
        assert {^current, ^armed_for, ^a} = timer(scheduler, a, schedule)
      end

      assert is_integer(Process.read_timer(current))
    end

    # An occurrence of `schedule` in `instance`'s file, claimed by an
    # opening long gone and never invoked: a recovery pass re-runs it.
    defp abandoned!(instance, schedule) do
      occurrence = "occ_two_cyfrs_#{System.unique_integer([:positive])}"

      Arca.Instance.bind(instance, fn ->
        {:ok, row} = CronSchedule.get_for_daemon(instance, schedule)

        Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
          id: occurrence,
          athanor_id: row.athanor_id,
          schedule_id: schedule,
          scheduled_for: DateTime.add(DateTime.utc_now(), -120, :second),
          state: "claimed",
          claimed_by: "gone",
          claimed_at: Arca.ServerMetaStorage.now!()
        })
      end)

      occurrence
    end

    # B's scheduler holds a run in flight of occurrence X; A's own X was
    # claimed by an opening long gone and never invoked.
    @tag capture_log: true
    test "a run in flight of the other CYFR's occurrence leaves this CYFR's of the same id to its pass",
         %{a: a, b: b, schedule: schedule, scheduler: scheduler} do
      occurrence = abandoned!(a, schedule)

      in_b = %{
        schedule_id: schedule,
        occurrence_id: occurrence,
        feed?: false,
        ctx: %{Sanctum.TestContext.local() | instance: b},
        generation: {b, {:ok, 1}}
      }

      :sys.replace_state(scheduler, fn state ->
        %{state | tasks: Map.put(state.tasks, make_ref(), in_b), recovery_for: MapSet.new([a.id])}
      end)

      send(scheduler, :recover_occurrences)
      _ = :sys.get_state(scheduler)

      {:ok, activation} = Arca.ControlPlane.owner(a)

      assert %{claimed_by: ^activation} =
               Arca.Instance.bind(a, fn ->
                 Arca.Repo.get!(Arca.Schemas.ScheduleOccurrence, occurrence)
               end)
    end

    # The re-run of A's abandoned occurrence is held as it fires, inside its
    # own process, and never let go: it is still running when the case ends.
    @tag capture_log: true
    @tag :runs_checked
    test "a re-run still running as its case ends is stopped before the CYFRs' owners go",
         %{a: a, schedule: schedule, scheduler: scheduler} do
      occurrence = abandoned!(a, schedule)
      test = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :schedules, :fired],
          fn _event, _measurements, metadata, _config ->
            if metadata.occurrence_id == occurrence do
              send(test, {:held, self()})
              receive do: (:never -> :ok)
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      :sys.replace_state(scheduler, &%{&1 | recovery_for: MapSet.new([a.id])})
      send(scheduler, :recover_occurrences)

      assert_receive {:held, run}, 10_000
      assert run in Task.Supervisor.children(Opus.Schedules.TaskSupervisor)
    end

    # B's started occurrence X was first seen lapsed long ago; A's X of the
    # same id lapses now, its claimant A's live opening, whose lease row it
    # holds.
    @tag capture_log: true
    test "the other CYFR's sighting of an occurrence leaves this CYFR's of the same id its own grace",
         %{a: a, b: b, schedule: schedule, scheduler: scheduler} do
      occurrence = "occ_two_cyfrs_#{System.unique_integer([:positive])}"
      :ok = Cyfr.Test.Lease.keep!(a)
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      {:ok, _slot} = Arca.ControlPlane.take(a, "node-two-cyfrs", 60_000)
      :ok = Arca.ControlPlane.declare_open(a)
      {:ok, activation} = Arca.ControlPlane.owner(a)

      Arca.Instance.bind(a, fn ->
        {:ok, row} = CronSchedule.get_for_daemon(a, schedule)

        Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
          id: occurrence,
          athanor_id: row.athanor_id,
          schedule_id: schedule,
          scheduled_for: DateTime.add(DateTime.utc_now(), -3_600, :second),
          state: "started",
          execution_id: "exec_two_cyfrs_gone_#{System.unique_integer([:positive])}",
          attempts: 1,
          claimed_by: activation,
          claimed_at: DateTime.add(Arca.ServerMetaStorage.now!(), -61_000, :millisecond)
        })
      end)

      long_ago = System.monotonic_time(:millisecond) - 61_000

      :sys.replace_state(scheduler, fn state ->
        %{
          state
          | lapsed_seen: Map.put(state.lapsed_seen, {b.id, occurrence}, long_ago),
            recovery_for: MapSet.new([a.id])
        }
      end)

      send(scheduler, :recover_occurrences)
      %{lapsed_seen: seen} = :sys.get_state(scheduler)

      assert seen[{b.id, occurrence}] == long_ago
      assert seen[{a.id, occurrence}] > long_ago

      assert %{state: "started"} =
               Arca.Instance.bind(a, fn ->
                 Arca.Repo.get!(Arca.Schemas.ScheduleOccurrence, occurrence)
               end)
    end

    test "a close of one CYFR cancels its opening's timers and drops its sightings, and leaves the other's of the same ids",
         %{a: a, b: b, schedule: schedule, scheduler: scheduler} do
      occurrence = "occ_two_cyfrs_#{System.unique_integer([:positive])}"
      seen_at = System.monotonic_time(:millisecond)

      :sys.replace_state(scheduler, fn state ->
        seen = %{{a.id, occurrence} => seen_at, {b.id, occurrence} => seen_at}
        %{state | lapsed_seen: Map.merge(state.lapsed_seen, seen)}
      end)

      assert {in_a, _armed_for, ^a} = timer(scheduler, a, schedule)
      assert {in_b, armed_for_b, ^b} = timer(scheduler, b, schedule)

      # A close naming an ended opening of A touches nothing of A's live one.
      ended = %{a | activation: Prima.Instance.new_activation()}
      assert :ok = Scheduler.close(ended)
      assert {^in_a, _armed_for, ^a} = timer(scheduler, a, schedule)
      assert is_integer(Process.read_timer(in_a))
      assert :sys.get_state(scheduler).lapsed_seen[{a.id, occurrence}] == seen_at

      assert :ok = Scheduler.close(a)
      assert timer(scheduler, a, schedule) == nil
      assert Process.read_timer(in_a) == false

      assert {^in_b, ^armed_for_b, ^b} = timer(scheduler, b, schedule)
      assert is_integer(Process.read_timer(in_b))

      %{lapsed_seen: seen} = :sys.get_state(scheduler)
      refute Map.has_key?(seen, {a.id, occurrence})
      assert seen[{b.id, occurrence}] == seen_at
    end

    test "a flush stores one CYFR's cursors alone, and each CYFR's wake time is its own",
         %{a: a, b: b, schedule: schedule} do
      cursor_of = fn instance ->
        Arca.Instance.bind(instance, fn ->
          Arca.Repo.query!("SELECT next_run_at FROM cron_schedules WHERE id = ?", [schedule]).rows
        end)
      end

      for instance <- [a, b] do
        Arca.Instance.bind(instance, fn ->
          Arca.Repo.query!("UPDATE cron_schedules SET next_run_at = NULL WHERE id = ?", [schedule])
        end)
      end

      assert Scheduler.wake_at(a) == nil
      assert Scheduler.wake_at(b) == nil

      assert :ok = Scheduler.flush(a)
      assert [[stored]] = cursor_of.(a)
      assert stored != nil
      assert cursor_of.(b) == [[nil]]

      assert %DateTime{} = wake = Scheduler.wake_at(a)
      assert DateTime.compare(wake, DateTime.utc_now()) == :gt
      assert Scheduler.wake_at(b) == nil

      assert Scheduler.outstanding(a) == []
      assert Scheduler.outstanding(b) == []
    end
  end
end
