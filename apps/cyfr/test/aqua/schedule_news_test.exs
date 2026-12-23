# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ScheduleNewsTest do
  @moduledoc """
  What a schedule's reagent found, once its run's end has recorded it: the
  turn it wakes, in which thread and in whose words, when it waits, and
  what the person reads where it can be told nobody. The consumer is off
  in the suite (`:crew_delivery_enabled`), so each case drains by hand,
  which is what its wake-up, its tick and a restart do.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Aqua.{Crew, Runner, Tape}
  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Test.{AthanorFixture, Instances, ScriptedWorker}
  alias Opus.Schedules.Scheduler

  @model "r:local.openai"
  @probes 12

  setup_all do
    fixture =
      AthanorFixture.prepare!(
        reagents: ~w(openai files http),
        mode: :provision,
        person: :local
      )

    {:ok, athanor_fixture: fixture}
  end

  setup %{athanor_fixture: fixture} do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()
    ctx = AthanorFixture.checkout!(fixture)
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])
    room = workspace!(ctx)
    {:ok, ctx: ctx, room: room, watch: watch!(ctx, %{thread_id: room})}
  end

  test "opens one turn of Aqua's in the thread it was set in, for its person, read as text from outside",
       %{ctx: ctx, room: room, watch: watch} do
    script!([{:probe, self()}, reply("I will look.")])
    found!(ctx, watch, "red on main")

    # Its wake, its tick and a restart each drain; one turn is opened.
    assert drain(ctx) == {:ok, %{"applied" => 1}}
    assert drain(ctx) == {:ok, %{}}

    assert_receive {:scripted_probe, player, run}, 30_000
    read = read_by(ctx, run)
    assert read =~ ~s([The schedule \\"watch\\" \(#{watch}\) found news.)
    assert read =~ "reviewer set this schedule:"
    assert read =~ ~r/outside news⟧\\nred on main\\n⟦/
    send(player, :continue)

    assert [%{content: "red on main", author: "system", turn_id: id}, _reply] =
             posts!(ctx, room, 2)

    {:ok, turn} = Tape.turn(ctx, id)
    assert %{agent: "aqua", origin: "schedule"} = turn
    assert turn.requested_by == ctx.user_id
  end

  test "of a schedule made in no workspace thread wakes the person's daily thread", %{ctx: ctx} do
    script!([reply("Seen.")])
    found!(ctx, watch!(ctx, %{name: "daily", thread_id: nil}), "red on main")
    assert drain(ctx) == {:ok, %{"applied" => 1}}
    {:ok, today} = Aqua.Day.current(ctx)
    assert [%{content: "red on main"}, %{content: "Seen."}] = posts!(ctx, today.id, 2)
  end

  test "waits while a turn runs, and the newest alone is told as it ends", %{
    ctx: ctx,
    room: room,
    watch: watch
  } do
    script!(List.duplicate({:probe, self()}, @probes) ++ [reply("Planned."), reply("Seen.")])
    {:ok, _sent} = Runner.send_message(ctx, room, "plan the day", :no_chat, [])
    assert_receive {:scripted_probe, player, _run}, 30_000
    :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.crew_deliveries())

    found!(ctx, watch, "red on main")
    assert drain(ctx) == {:ok, %{"pending" => 1}}
    found!(ctx, watch, "green on main")
    assert drain(ctx) == {:ok, %{"superseded" => 1, "pending" => 1}}
    refute_received %Cyfr.Bus.CrewPending{}

    # The turn's end wakes the consumer, whose drain finds the thread free.
    for _probe <- 1..@probes, do: send(player, :continue)
    athanor = ctx.athanor_id
    assert_receive %Cyfr.Bus.CrewPending{athanor_id: ^athanor}, 30_000
    assert drain(ctx) == {:ok, %{"applied" => 1}}

    assert ["plan the day", "Planned.", "green on main", "Seen."] =
             ctx |> posts!(room, 4) |> Enum.map(& &1.content)
  end

  test "of a schedule deleted since, or that no longer wakes, is told nobody", %{
    ctx: ctx,
    room: room,
    watch: watch
  } do
    quiet = watch!(ctx, %{name: "quiet", thread_id: room})
    found!(ctx, watch, "red on main")
    found!(ctx, quiet, "red on main")
    {:ok, _} = CronSchedule.soft_delete(actor(ctx), watch)
    {:ok, _} = CronSchedule.update(actor(ctx), quiet, %{wake: false}, by_person: true)

    assert drain(ctx) == {:ok, %{"refused" => 2}}
    assert drain(ctx) == {:ok, %{}}
    assert posts(ctx, room) == []
    assert %{last_error: nil} = row!(ctx, quiet)
  end

  test "a paused schedule had found is still told", %{ctx: ctx, room: room, watch: watch} do
    script!([reply("Seen.")])
    found!(ctx, watch, "red on main")
    {:ok, _} = CronSchedule.update(actor(ctx), watch, %{status: "paused"})
    assert drain(ctx) == {:ok, %{"applied" => 1}}
    assert [%{content: "red on main"}, _reply] = posts!(ctx, room, 2)
  end

  test "for an archived thread is said on its schedule, and told once the thread is open again",
       %{
         ctx: ctx,
         room: room,
         watch: watch
       } do
    archived!(room, DateTime.utc_now())
    found!(ctx, watch, "red on main")
    assert drain(ctx) == {:ok, %{"refused" => 1}}
    assert posts(ctx, room) == []

    assert %{status: "active", last_error: said} = row!(ctx, watch)

    assert said ==
             "Its news was told nobody: its workspace thread was archived since the schedule was set"

    script!([reply("Seen.")])
    archived!(room, nil)
    found!(ctx, watch, "red on main")
    assert drain(ctx) == {:ok, %{"applied" => 1}}
    assert [%{content: "red on main"}, _reply] = posts!(ctx, room, 2)
  end

  test "has what it waited for: the turn it woke deletes its schedule", %{
    ctx: ctx,
    room: room,
    watch: watch
  } do
    delete = %{
      "content" => [
        %{
          "type" => "tool_call",
          "id" => "d1",
          "name" => "schedule",
          "arguments" => %{"action" => "delete", "schedule_id" => watch}
        }
      ],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

    script!([delete, reply("It passed, so I ended the watch.")])
    found!(ctx, watch, "green on main")
    assert drain(ctx) == {:ok, %{"applied" => 1}}

    assert [_news, %{content: "It passed, so I ended the watch."}] = posts!(ctx, room, 2)
    assert %{status: "deleted"} = row!(ctx, watch)
  end

  # ---------------------------------------------------------------------------

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp drain(ctx), do: Crew.drain(Instances.a(), ctx.athanor_id)
  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp row!(ctx, id) do
    {:ok, row} = CronSchedule.get(actor(ctx), id)
    row
  end

  defp watch!(ctx, attrs) do
    {:ok, pinned, _} = Compendium.resolve(ctx, "r:local.files")

    {:ok, row} =
      CronSchedule.create(
        actor(ctx),
        Map.merge(
          %{
            user_id: ctx.user_id,
            name: "watch",
            cron_expression: Cyfr.Test.Cron.hourly_away(),
            reference: pinned,
            resolved_reference: pinned,
            input: Jason.encode!(%{"function" => "api#look", "args" => %{}}),
            wake: true,
            by_person: true,
            maker: "reviewer",
            beside: CronSchedule.beside(nil),
            next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
            cap: 1_000
          },
          attrs
        )
      )

    row.id
  end

  # A run of the schedule that found `news`, as its end leaves it: the
  # occurrence completed, and the news held and recorded with it.
  defp found!(ctx, id, news) do
    due = DateTime.add(DateTime.utc_now(), -2, :second)

    cadence = %{
      next_after: &{:ok, DateTime.add(&1, 3600, :second)},
      missed_bound_ms: Scheduler.missed_bound_ms()
    }

    {1, _} =
      Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
        set: [next_run_at: due]
      )

    {:ok, activation} = Arca.ControlPlane.owner(Instances.a())

    {:ok, occurrence} =
      ScheduleOccurrences.claim(
        Instances.a(),
        %{row!(ctx, id) | next_run_at: due},
        activation,
        cadence
      )

    Arca.Repo.update_all(
      from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^occurrence.id),
      set: [state: "completed", ended_at: DateTime.utc_now()]
    )

    assert CronSchedule.tell_news!(actor(ctx), id, news)

    :ok =
      Arca.Outbox.put!(
        actor(ctx),
        Prima.OutboxRecord.schedule_news(%{
          occurrence: occurrence,
          schedule: row!(ctx, id),
          news: news
        })
      )
  end

  defp workspace!(ctx) do
    id = Prima.UUID7.generate_id("thread")

    Arca.Repo.insert!(%Arca.Schemas.Thread{
      id: id,
      athanor_id: ctx.athanor_id,
      created_by: ctx.user_id,
      kind: "workspace",
      title: "Release",
      workspace_state: "open"
    })

    id
  end

  defp archived!(thread_id, at) do
    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread_id),
        set: [archived_at: at]
      )
  end

  # What the model's run was handed, as JSON.
  defp read_by(ctx, run) do
    {:ok, _row, bytes} = Arca.ExecutionPayloads.get(actor(ctx), run, "input")
    bytes
  end

  defp posts(ctx, thread_id),
    do: for(%{kind: "text"} = row <- Threads.messages(actor(ctx), thread_id), do: row)

  # The thread's posts once it has `count` and its last turn has ended.
  defp posts!(ctx, thread_id, count) do
    wait_until(
      fn ->
        rows = posts(ctx, thread_id)

        length(rows) == count and
          match?({:ok, %{status: "completed"}}, Tape.turn(ctx, List.last(rows).turn_id))
      end,
      45_000,
      "#{count} posts in #{thread_id}"
    )

    posts(ctx, thread_id)
  end
end
