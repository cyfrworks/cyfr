# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), what Opus holds
  for one is reached through that one alone: an attempt and a run answer
  only the CYFR they run in, and one CYFR's pass over its schedules keeps
  the other's timers.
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

  test "an attempt is found in the CYFR it runs in and in no other", %{a: a, b: b} do
    id = execution_id()
    pid = registered!(Opus.Attempt.Registry, id, {a, "att_two_cyfrs"})

    assert Opus.Attempt.whereis(a, id) == pid
    assert Opus.Attempt.whereis(b, id) == nil
  end

  test "a stop for one CYFR leaves a run of the same id in another running", %{a: a, b: b} do
    id = execution_id()
    pid = registered!(Opus.Registry, id, {a, :running})

    assert :ok = Opus.Dispatch.stop(b, id)
    # Ordered behind any exit signal the stop sent this process.
    assert Process.alive?(pid)

    assert :ok = Opus.Dispatch.stop(a, id)
    refute Process.alive?(pid)
  end

  test "a standing pass over one CYFR keeps the other CYFR's schedule timers", %{a: a, b: b} do
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)

    # Both openings act here, so the pass walks each of them.
    assert {:ok, _activation} = Arca.ControlPlane.owner(a)
    assert {:ok, _activation} = Arca.ControlPlane.owner(b)

    # The test process is bound to neither CYFR: the person is made in A.
    {ctx, _person} =
      Arca.Instance.bind(a, fn -> Sanctum.TestContext.person!(Sanctum.TestContext.local()) end)

    {:ok, schedule} =
      CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        name: "two-cyfrs-#{System.unique_integer([:positive])}",
        cron_expression: hourly_away(),
        reference: "r:local.test:1.0.0",
        resolved_reference: "r:local.test:1.0.0",
        input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
        profile_id: "prof_test",
        next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        cap: 1_000
      })

    scheduler = start_supervised!(Scheduler)
    a_id = a.id
    assert {timer, _armed_for, ^a_id} = :sys.get_state(scheduler).timers[schedule.id]

    # B has no such row: its pass drops none of A's timers, and A's own
    # pass keeps the timer its row is armed for.
    send(scheduler, :standing_pass)
    assert {^timer, _armed_for, ^a_id} = :sys.get_state(scheduler).timers[schedule.id]
  end
end
