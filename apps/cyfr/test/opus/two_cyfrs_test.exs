# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), holding the
  same local ids, what Opus holds for one is reached through that one
  alone: an attempt, a run, a brain and a browser of the same ids are each
  CYFR's own, a lapse or a stop in one leaves the other's running, an ask
  in one never waits on the other's, the slot diagnostic shows a CYFR its
  own holders, and the scheduler keeps each CYFR's timers and recovery
  apart.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.Cron, only: [hourly_away: 0]

  alias Arca.CronSchedule
  alias Cyfr.Test.Instances
  alias Opus.Schedules.Scheduler

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    Arca.Cache.init()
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

  # The CYFR sorted first fails its read (its attempts table renamed in
  # the test's transaction): the report still reaches the one after it.
  test "a runner's exit reaches every acting CYFR when one of them cannot read its attempts",
       %{a: a, b: b} do
    [failing, after_it] = Enum.sort_by([a, b], & &1.id)
    attempt = "att_two_cyfrs_exit_#{System.unique_integer([:positive])}"
    test = self()

    stopper =
      spawn(fn ->
        {:ok, _owner} =
          Registry.register(
            Opus.Attempt.Registry,
            Opus.Attempt.registry_key(after_it, execution_id()),
            {after_it, attempt}
          )

        send(test, {:registered, self()})

        receive do
          {:"$gen_call", from, {:stop_unclosed, ^attempt, _holder}} ->
            # Told before the reply: the report returns on the reply, and the
            # test reads its mailbox at once.
            send(test, {:stopped, attempt})
            GenServer.reply(from, :ok)
        end
      end)

    assert_receive {:registered, ^stopper}, 5_000
    on_exit(fn -> Process.exit(stopper, :kill) end)

    Arca.Instance.bind(failing, fn ->
      Arca.Repo.query!("ALTER TABLE execution_attempts RENAME TO execution_attempts_unread")
    end)

    report = %{service: "wrk_two_cyfrs", boot: "boot_two_cyfrs"}

    assert {:error, :unavailable} =
             Opus.Host.runner_exited(report, "run_two_cyfrs", [attempt], nil, nil)

    assert_received {:stopped, ^attempt}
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

  test "the slot diagnostic shows a CYFR its own holders and athanors, never the other's",
       %{a: a, b: b} do
    athanor = "ath_two_cyfrs_slots_#{System.unique_integer([:positive])}"
    test = self()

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

    for {instance, count} <- [{a, 2}, {b, 1}] do
      ctx = Sanctum.TestContext.platform(instance: instance)
      {:ok, status} = Opus.Provider.handle("execution", ctx, %{"action" => "status"})

      assert status.keys[athanor] == count
      assert Enum.count(status.holders, &(&1.key == athanor)) == count
      # Nothing it shows is keyed by another CYFR: every key is an athanor.
      assert Enum.all?(Map.keys(status.keys), &is_binary/1)
      assert Enum.all?(status.holders, &(is_binary(&1.key) or is_nil(&1.key)))
    end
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

  # The attempt's side of an ask: its run, read before the admission, and
  # the admission itself, held for the test to answer.
  defp answer_asks(test, side, run) do
    receive do
      {:"$gen_call", from, {:call, _caller, {:question, nil}}} ->
        GenServer.reply(from, {:ok, run})
        answer_asks(test, side, run)

      {:"$gen_call", from, {:call, _caller, {:question, %{}}}} ->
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
              athanor_id: ctx.athanor_id,
              name: "two-cyfrs-" <> schedule,
              cron_expression: hourly_away(),
              reference: "r:local.test:1.0.0",
              resolved_reference: "r:local.test:1.0.0",
              input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
              profile_id: "prof_test",
              next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
              cap: 1_000
            })
        end)
      end

      scheduler = start_supervised!(Scheduler)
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
  end
end
