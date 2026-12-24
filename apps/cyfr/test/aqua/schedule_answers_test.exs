# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ScheduleAnswersTest do
  @moduledoc """
  What a run of a schedule an agent set came to, handed to Aqua: the turn
  it starts, in which thread and in whose words, when it waits, and
  what the person reads where it can reach nobody. The sender is off
  in the suite (`:schedule_turns_enabled`), so each case drains by hand,
  which is what its wake-up, its tick and a restart do.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Aqua.{Runner, ScheduleTurns, Tape}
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
    assert drain() == [:sent]
    assert drain() == []

    assert_receive {:scripted_probe, player, run}, 30_000
    read = read_by(ctx, run)
    assert read =~ ~s([The schedule \\"watch\\" \(#{watch}\) answered.)
    assert read =~ "reviewer"
    assert read =~ ~r/outside answer⟧\\nred on main\\n⟦/
    send(player, :continue)

    assert [%{content: "red on main", author: "system", turn_id: id}, _reply] =
             posts!(ctx, room, 2)

    {:ok, turn} = Tape.turn(ctx, id)
    assert %{agent: "aqua", origin: "schedule"} = turn
    assert turn.requested_by == ctx.user_id
  end

  test "of a schedule made in no workspace thread wakes the person's daily thread", %{ctx: ctx} do
    script!([reply("Seen.")])
    watch = watch!(ctx, %{name: "daily", thread_id: nil})
    found!(ctx, watch, "red on main")
    assert drain() == [:sent]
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
    :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.schedule_turns())

    found!(ctx, watch, "red on main")
    assert drain() == [{:wait, :busy}]
    found!(ctx, watch, "green on main")
    assert drain() == [{:wait, :busy}]
    refute_received %Cyfr.Bus.ScheduleTurnDue{}

    # The turn's end wakes the sender, whose drain finds the thread free.
    for _probe <- 1..@probes, do: send(player, :continue)
    assert_receive %Cyfr.Bus.ScheduleTurnDue{}, 30_000
    assert drain() == [:sent]

    assert ["plan the day", "Planned.", "green on main", "Seen."] =
             ctx |> posts!(room, 4) |> Enum.map(& &1.content)
  end

  # Whatever brings the thread to rest: here the person's Stop, in the
  # daily thread, which has no other signal.
  test "is told once the person stops the turn it waited for", %{ctx: ctx} do
    {:ok, %{id: today}} = Aqua.Day.current(ctx)
    watch = watch!(ctx, %{name: "daily", thread_id: nil})
    script!([{:hold, self()}, reply("Seen.")])
    {:ok, _sent} = Runner.send_message(ctx, today, "plan the day", :no_chat, [])
    assert_receive {:scripted_probe, _player, _run}, 30_000
    :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.schedule_turns())

    found!(ctx, watch, "red on main")
    assert drain() == [{:wait, :busy}]
    refute_received %Cyfr.Bus.ScheduleTurnDue{}
    assert :ok = Runner.stop_turn(ctx, today)
    assert_receive %Cyfr.Bus.ScheduleTurnDue{}, 5_000
    assert drain() == [:sent]
    posts!(ctx, today, 3)
  end

  test "is what differs from the last handed: red and then green again after a green sends nothing",
       %{ctx: ctx, room: room, watch: watch} do
    script!([reply("Seen.")])
    found!(ctx, watch, "green on main")
    assert drain() == [:sent]
    posts!(ctx, room, 2)

    found!(ctx, watch, "red on main")
    found!(ctx, watch, "green on main")
    assert drain() == []
    assert [%{content: "green on main"}, _reply] = posts(ctx, room)
  end

  test "of a schedule deleted, quieted or given another call reaches nobody, though it was on its way",
       %{ctx: ctx, room: room} do
    by = [by_person: true]
    other = Jason.encode!(%{"function" => "api#run", "args" => %{"branch" => "dev"}})

    for {name, change} <- [
          {"deleted", &CronSchedule.soft_delete(actor(ctx), &1)},
          {"quiet", &CronSchedule.update(actor(ctx), &1, %{quiet: true}, by)},
          {"moved", &CronSchedule.update(actor(ctx), &1, %{input: other}, by)}
        ] do
      watch = watch!(ctx, %{name: name, thread_id: room})
      found!(ctx, watch, "red on main")
      assert during_send(ctx, room, fn -> {:ok, _} = change.(watch) end) == [:moved]
      assert drain() == []
      assert %{last_error: nil, error_count: 0} = row!(ctx, watch)
    end

    assert posts(ctx, room) == []
  end

  test "gives way to a newer one that came while it was on its way", %{
    ctx: ctx,
    room: room,
    watch: watch
  } do
    script!([reply("Seen.")])
    found!(ctx, watch, "red on main")

    assert during_send(ctx, room, fn -> found!(ctx, watch, "green on main") end) == [:moved]

    assert drain() == [:sent]
    assert [%{content: "green on main"}, _reply] = posts!(ctx, room, 2)
  end

  test "a paused schedule had waiting is still handed over", %{ctx: ctx, room: room, watch: watch} do
    script!([reply("Seen.")])
    found!(ctx, watch, "red on main")
    {:ok, _} = CronSchedule.update(actor(ctx), watch, %{status: "paused"})
    assert drain() == [:sent]
    assert [%{content: "red on main"}, _reply] = posts!(ctx, room, 2)
  end

  test "that cannot reach its archived thread is said on its schedule and where a failed one shows, until one does",
       %{ctx: ctx, room: room, watch: watch} do
    said =
      "Aqua was not told how its last run ended: " <>
        "its workspace thread was archived since the schedule was set"

    archived!(room, DateTime.utc_now())
    found!(ctx, watch, "red on main")
    assert drain() == [{:ended, said}]
    assert posts(ctx, room) == []
    assert %{status: "active", error_count: 0} = row!(ctx, watch)
    assert refused(ctx, watch) == said
    assert [%{label: "watch"}] = attention(ctx, watch)

    # A run that answers nothing deals with nothing.
    found!(ctx, watch, nil)
    assert drain() == []
    assert refused(ctx, watch) == said
    assert [_item] = attention(ctx, watch)

    script!([reply("Seen.")])
    archived!(room, nil)
    found!(ctx, watch, "red on main")
    assert drain() == [:sent]
    assert [%{content: "red on main"}, _reply] = posts!(ctx, room, 2)
    assert refused(ctx, watch) == nil
    assert attention(ctx, watch) == []
  end

  test "is refused only once that is written, and is said once", %{
    ctx: ctx,
    room: room,
    watch: watch
  } do
    archived!(room, DateTime.utc_now())
    found!(ctx, watch, "red on main")

    Arca.Repo.query!("""
    CREATE TRIGGER refuse_end BEFORE UPDATE ON schedule_occurrences
    WHEN NEW.handover = 'refused'
    BEGIN SELECT RAISE(ABORT, 'refused'); END
    """)

    :ok = Cyfr.Bus.subscribe(actor(ctx), Cyfr.Bus.notify(actor(ctx)))
    assert [{:wait, _unwritten}] = drain()
    Arca.Repo.query!("DROP TRIGGER refuse_end")
    assert refused(ctx, watch) == nil
    refute_received %Cyfr.Bus.Notify{kind: :schedule_failed}

    assert [{:ended, _reason}] = drain()
    assert drain() == []
    assert refused(ctx, watch) =~ "archived"
    assert_received %Cyfr.Bus.Notify{kind: :schedule_failed}
    refute_received %Cyfr.Bus.Notify{kind: :schedule_failed}
  end

  test "that is an error, or none at all, says so, and one too long is cut and says that", %{
    ctx: ctx,
    room: room,
    watch: watch
  } do
    long = String.duplicate("é", 4_000)

    ends = [
      {%{"err" => %{"message" => "GitHub said no"}}, "GitHub said no", "answered an error."},
      {{:failed, "Last run failed: it timed out."}, "Last run failed: it timed out.",
       "ran and gave no answer."},
      {%{"ok" => %{"branch" => "main"}}, ~s({\n  "branch": "main"\n}), "answered."},
      {long, long, "answered."},
      {long <> "é", long <> "\n\n[Cut here: the answer is longer.", "answered."}
    ]

    for {{ended, text, how}, n} <- Enum.with_index(ends, 1) do
      script!([{:probe, self()}, reply("Seen.")])
      found!(ctx, watch, ended)
      assert drain() == [:sent]
      assert_receive {:scripted_probe, player, run}, 30_000
      assert read_by(ctx, run) =~ ~s[(#{watch}) #{how}]
      send(player, :continue)
      %{content: said} = ctx |> posts!(room, 2 * n) |> Enum.at(-2)
      assert String.starts_with?(said, text)

      assert said == text or
               said =~
                 "in the run #{row!(ctx, watch).last_execution_id}, on their Executions page.]"

      stop_supervised!(ScriptedWorker)
    end
  end

  test "keeps its schedule of one time until it is handed over, or for its person to see where it was not",
       %{ctx: ctx, room: room} do
    script!([reply("Seen.")])
    once = watch!(ctx, %{name: "once", thread_id: room, once: true})
    found!(ctx, once, "red on main")
    assert %{status: "active"} = row!(ctx, once)
    assert drain() == [:sent]
    assert %{status: "deleted"} = row!(ctx, once)
    posts!(ctx, room, 2)

    archived!(room, DateTime.utc_now())
    lost = watch!(ctx, %{name: "lost", thread_id: room, once: true})
    found!(ctx, lost, "red on main")
    assert [{:ended, said}] = drain()
    assert %{status: "active"} = row!(ctx, lost)
    assert refused(ctx, lost) == said
    assert [%{label: "lost"}] = attention(ctx, lost)
    {:ok, _} = CronSchedule.soft_delete(actor(ctx), lost)
    assert attention(ctx, lost) == []
  end

  test "read again from another thread is still the schedule's, and from outside, as why a run failed is",
       %{ctx: ctx, room: room, watch: watch} do
    call = fn tool, id, args ->
      %{"type" => "tool_call", "id" => id, "name" => tool, "arguments" => args}
    end

    read = &call.("thread", &1, &2)
    schedule = &call.("schedule", &1, &2)

    failing = watch!(ctx, %{name: "failing", thread_id: room})
    {:ok, _} = CronSchedule.record_error(actor(ctx), failing, "Last run failed: cedar", nil)

    calls = %{
      "content" => [
        read.("e1", %{"action" => "events", "thread" => room}),
        read.("s1", %{"action" => "search", "q" => "cedar"}),
        read.("s2", %{"action" => "search", "q" => "the day"}),
        schedule.("g1", %{"action" => "get", "schedule_id" => failing}),
        schedule.("l1", %{"action" => "list"}),
        schedule.("g2", %{"action" => "get", "schedule_id" => watch})
      ],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

    script!([reply("Planned."), reply("Seen."), calls, {:probe, self()}, reply("Read.")])
    {:ok, _sent} = Runner.send_message(ctx, room, "plan the day", :no_chat, [])
    posts!(ctx, room, 2)
    found!(ctx, watch, "cedar reached the queue")
    assert drain() == [:sent]
    posts!(ctx, room, 4)

    elsewhere = workspace!(ctx)
    {:ok, _sent} = Runner.send_message(ctx, elsewhere, "What came?", :no_chat, [])
    assert_receive {:scripted_probe, player, run}, 30_000
    asked = ctx |> read_by(run) |> Jason.decode!()
    send(player, :continue)
    posts!(ctx, elsewhere, 2)

    answers =
      for %{"content" => blocks} <- asked["args"]["request"]["messages"],
          %{"tool-result" => %{"tool-call-id" => id, "content" => answer}} <- blocks,
          into: %{},
          do: {id, answer}

    for id <- ["e1", "s1"] do
      assert answers[id] =~ "cedar reached the queue"
      assert answers[id] =~ ~s("the schedule \\"watch\\"")
      assert answers[id] =~ ~r/\A⟦\S+ outside thread⟧\n/
    end

    for id <- ["g1", "l1"],
        do: assert(answers[id] =~ ~r/\A⟦\S+ outside schedule⟧\n.*Last run failed: cedar/s)

    # A search whose posts are the person's own, and a schedule that has not
    # failed, read as CYFR's answer.
    assert answers["s2"] =~ "plan the day"
    assert answers["g2"] =~ watch
    for id <- ["s2", "g2"], do: refute(answers[id] =~ "⟧")
  end

  test "quoted in a workspace's opening is the schedule's there too, and from outside", %{
    ctx: ctx
  } do
    {:ok, %{id: today}} = Aqua.Day.current(ctx)
    watch = watch!(ctx, %{name: "weather", thread_id: nil})

    events = fn thread ->
      %{
        "content" => [
          %{
            "type" => "tool_call",
            "id" => "e1",
            "name" => "thread",
            "arguments" => %{"action" => "events", "thread" => thread}
          }
        ],
        "stop_reason" => "tool_call",
        "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
      }
    end

    script!([reply("Seen.")])
    found!(ctx, watch, "oak trees in bloom")
    assert drain() == [:sent]
    [answer, replied] = posts!(ctx, today, 2)
    stop_supervised!(ScriptedWorker)

    # The same opening, quoting the answer or Aqua's own words on it.
    for {quoted, text, outside?} <- [
          {answer, "oak trees in bloom", true},
          {replied, "Seen.", false}
        ] do
      {:ok, %{workspace: opened}} =
        Aqua.Providers.Workspace.handle("workspace", ctx, %{
          "action" => "open",
          "thread" => today,
          "refs" => [quoted.id],
          "title" => "Garden",
          "ask" => "Review this"
        })

      script!([events.(opened), {:probe, self()}, reply("Read.")])
      elsewhere = workspace!(ctx)
      {:ok, _sent} = Runner.send_message(ctx, elsewhere, "What was asked?", :no_chat, [])
      assert_receive {:scripted_probe, player, run}, 30_000
      asked = ctx |> read_by(run) |> Jason.decode!()
      send(player, :continue)
      posts!(ctx, elsewhere, 2)
      stop_supervised!(ScriptedWorker)

      assert [answer] =
               for(
                 %{"content" => blocks} <- asked["args"]["request"]["messages"],
                 %{"tool-result" => %{"content" => answer}} <- blocks,
                 do: answer
               )

      assert answer =~ text
      assert answer =~ ~r/\A⟦\S+ outside thread⟧\n/ == outside?
      assert answer =~ ~s("outside": true) == outside?
      assert answer =~ ~s(by the schedule \\"weather\\"]) == outside?
      refute answer =~ "by the server]"
    end
  end

  test "of the version the schedule ran before reaches nobody once it runs another", %{
    ctx: ctx,
    room: room
  } do
    publish = fn version ->
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "watch", version: version},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )
    end

    publish.("1.0.0")
    first = %{reference: "r:local.watch", resolved_reference: "r:local.watch:1.0.0"}
    watch = watch!(ctx, Map.merge(first, %{name: "moved", thread_id: room}))
    found!(ctx, watch, "from version one")
    publish.("2.0.0")

    assert {:ok, %{resolved_reference: "r:local.watch:2.0.0"}} =
             Opus.Schedules.Provider.handle("schedule", ctx, %{
               "action" => "re_resolve",
               "schedule_id" => watch
             })

    assert drain() == []
    assert posts(ctx, room) == []
  end

  test "is what the schedule was set for: the turn it started deletes it", %{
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
    assert drain() == [:sent]

    assert [_answer, %{content: "It passed, so I ended the watch."}] = posts!(ctx, room, 2)
    assert %{status: "deleted"} = row!(ctx, watch)
  end

  # ---------------------------------------------------------------------------

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  # What became of each end a drain found waiting.
  defp drain, do: Instances.a() |> ScheduleTurns.drain() |> Map.values()

  # What shows of the schedule where a failed one does.
  defp attention(ctx, id) do
    {:ok, items} = Cyfr.Providers.Attention.schedule(actor(ctx), ctx.user_id, id)
    items
  end

  # A drain whose send reached the thread's runner and waits there while
  # `meanwhile` is called.
  defp during_send(ctx, room, meanwhile) do
    {:ok, runner} = Runner.ensure(ctx.instance, room, ctx.athanor_id)
    :ok = :sys.suspend(runner)
    task = Task.async(&drain/0)

    wait_until(fn ->
      {:messages, calls} = Process.info(runner, :messages)
      Enum.any?(calls, &match?({:"$gen_call", _from, {:send, _, _, _}}, &1))
    end)

    meanwhile.()
    :ok = :sys.resume(runner)
    Task.await(task, 30_000)
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  # Why the schedule says its last run's end reached nobody.
  defp refused(ctx, id) do
    {:ok, %{refused: said}} =
      Opus.Schedules.Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

    said
  end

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
            input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
            set_by: "agent:aqua",
            maker: "reviewer",
            by_person: true,
            beside: CronSchedule.beside(nil),
            next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
            cap: 1_000
          },
          attrs
        )
      )

    row.id
  end

  # A run of the schedule that answered `answer`, or gave none
  # (`{:failed, sentence}`), as its end leaves both.
  defp found!(ctx, id, answer) do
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
    row = row!(ctx, id)
    {:ok, occurrence} = ScheduleOccurrences.claim(Instances.a(), row, activation, cadence)
    run = Prima.UUID7.generate_id("exec")

    Arca.Repo.insert!(%Arca.Schemas.Execution{
      id: run,
      root_execution_id: run,
      reference: row.resolved_reference,
      function: "api#run",
      input_hash: row.input |> Jason.decode!() |> Arca.Execution.hash_input(),
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      started_at: due,
      completed_at: due,
      status: "completed"
    })

    Arca.Repo.update_all(
      from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^occurrence.id),
      set: [state: "completed", execution_id: run, ended_at: DateTime.utc_now()]
    )

    came_to =
      case answer do
        {:failed, _said} ->
          answer

        answer ->
          bytes = Jason.encode!(answer)
          {:ok, _} = Arca.ExecutionPayloads.put(actor(ctx), run, "result", bytes, "schedule")
          :answer
      end

    {:ok, _row} =
      Arca.Repo.transaction(fn ->
        unless Opus.Schedules.Answer.none?(answer),
          do: ScheduleOccurrences.awaits!(actor(ctx), %{occurrence | execution_id: run}, came_to)

        {:ok, row} = CronSchedule.record_run(actor(ctx), id, run)
        row
      end)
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
