# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.StoppedAtQuestionTest do
  @moduledoc """
  A scheduled run that stopped at a question is told with one cause on
  both streams: the schedule's run carries the class its run's row closed
  with.
  """
  use ExUnit.Case, async: false
  alias Cyfr.Test.ScriptedWorker
  alias Sanctum.Context

  test "a stop reaches runs and schedule runs with the class its row closed with", tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    Cyfr.Test.QuestionFixtures.isolate!()
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
    ref = "r:local.calendar"
    workers = ScriptedWorker.workers(ref, Application.get_env(:cyfr, :locus_runtime_workers))
    Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, workers)
    {ctx, _person} = Sanctum.TestContext.person!(Sanctum.TestContext.local())

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    manifest = %{"asks" => [%{"name" => "delete_table", "title" => "delete a table"}]}

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "calendar", version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    actor = Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedule_runs(actor))
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))

    ask = %{
      "ask_no" => 1,
      "action" => "delete_table",
      "summary" => "Drop the table users",
      "operation" => "DROP TABLE users"
    }

    start_supervised!({ScriptedWorker, ref: ref, script: [{:ask, ask}, %{"unexpected" => true}]})

    {:ok, %{id: id}} =
      Arca.CronSchedule.create(actor, %{
        user_id: ctx.user_id,
        set_by: "person",
        athanor_id: ctx.athanor_id,
        name: "stopped-at-question",
        cron_expression: Cyfr.Test.Cron.hourly_away(),
        reference: ref <> ":1.0.0",
        resolved_reference: ref <> ":1.0.0",
        input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
        next_run_at: DateTime.add(DateTime.utc_now(), -5, :second),
        cap: 1000
      })

    start_supervised!(Opus.Schedules.Scheduler)

    assert_receive %Cyfr.Bus.ScheduleRun{kind: :fired, schedule_id: ^id, execution_id: execution},
                   10_000

    assert_receive %Cyfr.Bus.Execution{kind: :failed, execution_id: ^execution, error: error},
                   10_000

    assert %{class: :confirmation_required, cause: :stopped_at_question} = error

    assert_receive %Cyfr.Bus.ScheduleRun{
                     kind: :failed,
                     schedule_id: ^id,
                     execution_id: ^execution,
                     reason: reason
                   },
                   10_000

    assert reason == error

    assert Arca.Repo.get!(Arca.Schemas.Execution, execution).error_class ==
             "confirmation_required"
  end
end
