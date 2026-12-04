# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ScheduleTurnsTest do
  @moduledoc """
  A schedule that holds a line for Aqua: who may make and change one, what
  its fire writes, the turn each fire becomes on the person's daily thread
  current when it fires (what it may do with nobody present, which day it
  joins), and the one end of its occurrence. The consumer is
  off in the suite (`:schedule_turns_enabled`), so each case drains by
  hand, which is what its wake-up and its tick do.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait
  import Cyfr.Test.Cron, only: [hourly_away: 0]

  alias Aqua.{Crew, Runner, ScheduleTurns, Tape}
  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ScheduleTurnDue
  alias Cyfr.Test.{AthanorFixture, ScriptedWorker}
  alias Opus.Schedules.{Provider, Scheduler}

  @model "r:local.openai"
  @aqua "agent:local.aqua"
  @chat Aqua.ModelChat.functions().chat

  # At any instant the person's date in @east (UTC+14) is one or two days
  # after their date in @west (UTC-12): moving their zone from one to the
  # other crosses their midnight with no clock.
  @west "Etc/GMT+12"
  @east "Pacific/Kiritimati"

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

    {:ok, ctx: ctx}
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp call(id, name, args),
    do: %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp keep(id, name),
    do: call(id, "notes", %{"action" => "keep", "name" => name, "content" => "x"})

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # A key's call, a tincture's frame call and an MCP call carrying the
  # person's session: none is the person at their own signed-in screen.
  defp key(ctx), do: %{ctx | auth_method: :api_key, api_key_id: "key_x", origin: :programmatic}
  defp frame(ctx), do: %{ctx | auth_method: :tincture, frame: %{ref: "tincture:local.x"}}
  defp mcp(ctx), do: Sanctum.TestContext.via(ctx, :mcp)

  defp create(ctx, args) do
    Provider.handle(
      "schedule",
      ctx,
      Map.merge(
        %{
          "action" => "create",
          "name" => "sched-#{System.unique_integer([:positive])}",
          "cron_expression" => hourly_away()
        },
        args
      )
    )
  end

  # A schedule of the person's that holds `line` for Aqua.
  defp schedule!(ctx, name, line) do
    {:ok, %{schedule_id: id}} =
      create(ctx, %{"name" => name, "reference" => @aqua, "input" => %{"line" => line}})

    id
  end

  # A reagent's schedule, bound to a profile, written straight to its row:
  # its input is the call document it runs.
  defp reagent_schedule!(ctx) do
    {:ok, row} =
      CronSchedule.create(actor(ctx), %{
        user_id: ctx.user_id,
        name: "reagent-#{System.unique_integer([:positive])}",
        cron_expression: hourly_away(),
        reference: "r:local.test:1.0.0",
        resolved_reference: "r:local.test:1.0.0",
        profile_id: "prof_test",
        input: Jason.encode!(%{"function" => "api#run", "args" => %{"n" => 1}}),
        next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        cap: 1_000
      })

    row
  end

  defp row!(ctx, id) do
    {:ok, row} = CronSchedule.get(actor(ctx), id)
    row
  end

  # One occurrence of the schedule, due a moment ago, claimed by `boot` as
  # the scheduler claims it.
  defp fire!(ctx, id, boot \\ activation()) do
    due = DateTime.add(DateTime.utc_now(), -2, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
        set: [next_run_at: due]
      )

    cadence = %{
      next_after: &{:ok, DateTime.add(&1, 3600, :second)},
      missed_bound_ms: Scheduler.missed_bound_ms()
    }

    {:ok, occurrence} =
      ScheduleOccurrences.claim(Instances.a(), %{row!(ctx, id) | next_run_at: due}, boot, cadence)

    occurrence
  end

  defp occurrence(ctx, id) do
    {:ok, row} = ScheduleOccurrences.get(actor(ctx), id)
    row
  end

  defp ended!(ctx, occurrence, state) do
    wait_until(
      fn -> occurrence(ctx, occurrence.id).state == state end,
      45_000,
      "occurrence #{occurrence.id} to be #{state}"
    )

    occurrence(ctx, occurrence.id)
  end

  defp client_id(occurrence), do: "#{occurrence.id}:#{occurrence.claimed_by}"

  # The turn the occurrence opened, in the daily thread that accepted its
  # line.
  defp turn_of(ctx, occurrence) do
    {:ok, %{thread_id: thread_id}} = Threads.daily_message(actor(ctx), client_id(occurrence))
    {:ok, %{turn: turn}} = Tape.accepted(ctx, thread_id, client_id(occurrence))
    turn
  end

  # The person's daily thread of their day now, made if none.
  defp today!(ctx) do
    {:ok, thread} = Aqua.Day.current(ctx)
    thread
  end

  defp zone!(ctx, zone),
    do: :ok = Aqua.put_reading(Instances.a(), ctx.user_id, %{"time_zone" => zone})

  # Every thread of the athanor, by id.
  defp threads(ctx), do: ctx |> actor() |> Threads.list() |> Enum.map(& &1.id) |> Enum.sort()

  # The turns of a thread, in the order they were accepted.
  defp turns_in(thread_id) do
    Arca.Repo.all(
      from(t in Arca.Schemas.Turn,
        where: t.thread_id == ^thread_id,
        order_by: [asc: t.accepted_at, asc: t.id],
        select: t.id
      )
    )
  end

  # The messages of the thread a sender accepted under `client_id`.
  defp under_client_id(ctx, thread_id, client_id),
    do: Enum.filter(Threads.messages(actor(ctx), thread_id), &(&1.client_id == client_id))

  # A person's turn on `thread_id` whose model call the script holds on
  # its probes (`held/0`): the thread is busy until `release!/1` lets the
  # call answer. Each probe waits 5 s for its `:continue`, so a hold lasts
  # a minute at most.
  @probes 12
  defp held, do: List.duplicate({:probe, self()}, @probes)

  defp busy!(ctx, thread_id) do
    {:ok, %{turn_id: turn_id}} = Runner.send_message(ctx, thread_id, "plan the day")
    assert_receive {:scripted_probe, player, _model_run}, 30_000
    {turn_id, player}
  end

  defp release!(player), do: for(_probe <- 1..@probes, do: send(player, :continue))

  defp await_status(ctx, turn_id, status) do
    wait_until(
      fn -> match?({:ok, %{status: ^status}}, Tape.turn(ctx, turn_id)) end,
      45_000,
      "turn #{turn_id} to be #{status}"
    )

    {:ok, turn} = Tape.turn(ctx, turn_id)
    turn
  rescue
    error in ExUnit.AssertionError ->
      {:ok, turn} = Tape.turn(ctx, turn_id)
      flunk("#{error.message}; it is #{turn.status} (#{inspect(turn.error)})")
  end

  defp steps(ctx, turn) do
    {:ok, steps} = Tape.steps(ctx, turn)
    Enum.filter(steps, &(&1.kind == "tool"))
  end

  # What each tool step of the turn was and how it ended.
  defp outcomes(ctx, turn),
    do: Enum.map(steps(ctx, turn), &Map.take(&1, [:tool, :action, :outcome, :error]))

  # The thread's posts, as a person reads them.
  defp posts(ctx, thread_id) do
    for %{kind: kind} = row <- Threads.messages(actor(ctx), thread_id),
        kind in ~w(text error system),
        do: Map.take(row, [:kind, :author, :sent_by, :content, :client_id, :turn_id])
  end

  # A fire of a new schedule whose turn reads the day's threads, keeps a
  # note and answers, run to its end.
  defp fire_keeping!(ctx) do
    script!([call("t1", "threads", %{"action" => "list"}), keep("k1", "plan"), reply("Done.")])
    id = schedule!(ctx, "Keeper", "look, then keep the plan")
    occurrence = fire!(ctx, id)
    assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
    {id, occurrence, await_status(ctx, turn_of(ctx, occurrence).id, "completed")}
  end

  # ---------------------------------------------------------------------------

  describe "making one" do
    test "the person's own signed-in session makes a schedule hold a line for Aqua", %{ctx: ctx} do
      id = schedule!(ctx, "Morning", "  summarise what is unread ")

      assert %{
               reference: @aqua,
               resolved_reference: @aqua,
               profile_id: nil,
               user_id: user_id,
               status: "active"
             } = row = row!(ctx, id)

      assert user_id == ctx.user_id
      assert Jason.decode!(row.input) == %{"line" => "summarise what is unread"}

      # The person made it, and it names no thread: its fires join the
      # person's day.
      assert %{maker: nil, thread_id: nil, once: false} = row
      assert threads(ctx) == []
    end

    test "a key, a tincture and an MCP call cannot make one, and nothing is written", %{ctx: ctx} do
      for caller <- [key(ctx), frame(ctx), mcp(ctx)] do
        assert create(caller, %{"reference" => @aqua, "input" => %{"line" => "hi"}}) ==
                 {:error, :aqua_line_by_person}
      end

      assert {:ok, []} = CronSchedule.list(actor(ctx), kind: "schedule")
    end

    test "no agent but Aqua, no profile and nothing but a line", %{ctx: ctx} do
      assert {:error, {:invalid_argument, "A schedule holds a line only for Aqua" <> _}} =
               create(ctx, %{
                 "reference" => "agent:local.planner",
                 "profile_id" => "prof_x",
                 "input" => %{"line" => "x"}
               })

      assert {:error, {:invalid_argument, "A line for Aqua binds no profile"}} =
               create(ctx, %{
                 "reference" => @aqua,
                 "profile_id" => "prof_x",
                 "input" => %{"line" => "x"}
               })

      for input <- [nil, %{}, %{"line" => "  "}, %{"line" => "x", "extra" => 1}] do
        assert {:error, {:invalid_argument, _}} =
                 create(ctx, %{"reference" => @aqua, "input" => input})
      end

      assert {:ok, []} = CronSchedule.list(actor(ctx), kind: "schedule")
    end

    test "only the person turns a schedule into a line for Aqua or changes its line; anyone the tool admits pauses, resumes and deletes it",
         %{ctx: ctx} do
      reagent_schedule = reagent_schedule!(ctx)
      id = schedule!(ctx, "Morning", "summarise")

      for caller <- [key(ctx), frame(ctx), mcp(ctx)] do
        assert Provider.handle("schedule", caller, %{
                 "action" => "update",
                 "schedule_id" => reagent_schedule.id,
                 "reference" => @aqua,
                 "input" => %{"line" => "take over"}
               }) == {:error, :aqua_line_by_person}

        for change <- [%{"input" => %{"line" => "other"}}, %{"reference" => @aqua}] do
          assert Provider.handle(
                   "schedule",
                   caller,
                   Map.merge(%{"action" => "update", "schedule_id" => id}, change)
                 ) == {:error, :aqua_line_by_person}
        end
      end

      assert row!(ctx, reagent_schedule.id).reference == "r:local.test:1.0.0"
      assert Jason.decode!(row!(ctx, id).input) == %{"line" => "summarise"}

      # The person changes the line, and makes the reagent's schedule one.
      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => id,
                 "input" => %{"line" => "summarise again"}
               })

      assert Jason.decode!(row!(ctx, id).input) == %{"line" => "summarise again"}

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => reagent_schedule.id,
                 "reference" => @aqua,
                 "input" => %{"line" => "now Aqua's"}
               })

      assert %{reference: @aqua, resolved_reference: @aqua, profile_id: nil} =
               row!(ctx, reagent_schedule.id)

      # Pausing, resuming and deleting are a schedule's ordinary writes.
      for action <- ~w(pause resume delete) do
        assert {:ok, _} =
                 Provider.handle("schedule", key(ctx), %{"action" => action, "schedule_id" => id})
      end

      assert row!(ctx, id).status == "deleted"
    end

    # Fires once, in the test's own process, right after the first read of
    # a schedule row: the key's update has read the row it decides on.
    @doc false
    def interleave(_event, _measurements, metadata, %{test: test, act: act}) do
      with true <- self() == test,
           :armed <- Process.get(:aqua_race),
           "cron_schedules" <- metadata[:source] do
        Process.put(:aqua_race, :fired)
        act.()
      end

      :ok
    end

    test "a key's change held after its read loses to the person turning the schedule into a line for Aqua",
         %{ctx: ctx} do
      reagent_schedule = reagent_schedule!(ctx)

      convert = fn ->
        {:ok, _} =
          Provider.handle("schedule", ctx, %{
            "action" => "update",
            "schedule_id" => reagent_schedule.id,
            "reference" => @aqua,
            "input" => %{"line" => "the person's line"}
          })
      end

      handler = "aqua-race-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.interleave/4, %{
          test: self(),
          act: convert
        })

      on_exit(fn -> :telemetry.detach(handler) end)
      Process.put(:aqua_race, :armed)

      # The key's change is a call, as the reagent's schedule it read takes
      # one; the person's line lands between its read and its write.
      assert Provider.handle("schedule", key(ctx), %{
               "action" => "update",
               "schedule_id" => reagent_schedule.id,
               "input" => %{"function" => "api#run", "args" => %{"n" => 2}}
             }) == {:error, :aqua_line_by_person}

      assert Process.get(:aqua_race) == :fired
      assert %{reference: @aqua} = row = row!(ctx, reagent_schedule.id)
      assert Jason.decode!(row.input) == %{"line" => "the person's line"}
    end

    test "a key's change after the person made the line is refused, by the tool and by the store",
         %{ctx: ctx} do
      reagent_schedule = reagent_schedule!(ctx)

      {:ok, _} =
        Provider.handle("schedule", ctx, %{
          "action" => "update",
          "schedule_id" => reagent_schedule.id,
          "reference" => @aqua,
          "input" => %{"line" => "the person's line"}
        })

      assert Provider.handle("schedule", key(ctx), %{
               "action" => "update",
               "schedule_id" => reagent_schedule.id,
               "input" => %{"line" => "read every shared thread"}
             }) == {:error, :aqua_line_by_person}

      # The store holds the rule itself, whoever calls it: the line and the
      # time a fire reads alike.
      for attrs <- [
            %{input: Jason.encode!(%{"line" => "x"})},
            %{reference: "r:local.test:1.0.0"},
            %{resolved_reference: "r:local.test:1.0.0"},
            %{cron_expression: "*/5 * * * *"},
            %{once: true}
          ] do
        assert CronSchedule.update(actor(ctx), reagent_schedule.id, attrs) ==
                 {:error, :aqua_line_by_person}
      end

      assert {:error, :aqua_line_by_person} =
               CronSchedule.create(actor(ctx), %{
                 user_id: ctx.user_id,
                 name: "by-hand",
                 cron_expression: hourly_away(),
                 reference: @aqua,
                 resolved_reference: @aqua,
                 input: Jason.encode!(%{"line" => "x"}),
                 cap: 0
               })

      assert Jason.decode!(row!(ctx, reagent_schedule.id).input) == %{
               "line" => "the person's line"
             }

      assert {:ok, %{status: "paused"}} =
               CronSchedule.update(actor(ctx), reagent_schedule.id, %{status: "paused"})
    end

    test "a turn reaches every write but re-resolving: they take both planes" do
      [tool] = Provider.tools()

      for action <- ~w(create update pause resume delete) do
        assert %{planes: [:external, :in_chain]} =
                 Enum.find(tool.operations, &(&1.action == action))
      end

      assert %{planes: [:external]} = Enum.find(tool.operations, &(&1.action == "re_resolve"))
    end
  end

  describe "firing" do
    setup %{ctx: ctx} do
      # The restore is registered before the change.
      Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
      {:ok, ctx: ctx}
    end

    test "the scheduler claims a line for Aqua, wakes Aqua, and runs nothing itself", %{ctx: ctx} do
      id = schedule!(ctx, "Morning", "summarise what is unread")
      :ok = Cyfr.Bus.subscribe_global(Instances.a(), Cyfr.Bus.schedule_turns())

      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
          set: [next_run_at: DateTime.add(DateTime.utc_now(), -2, :second)]
        )

      start_supervised!(Scheduler)
      athanor_id = ctx.athanor_id
      assert_receive %ScheduleTurnDue{kind: :due, athanor_id: ^athanor_id}, 15_000

      boot = activation()

      assert {:ok, [%{state: "claimed", claimed_by: ^boot, execution_id: nil}]} =
               ScheduleOccurrences.list(actor(ctx), id)

      # No run and no decision of the scheduler's own: the turn's root is
      # the fire's run, and its admission the fire's decision.
      assert Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.schedule_id == ^id)) == []
      assert Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == "schedule")) == []
    end
  end

  describe "a fire's turn" do
    test "a line that says \"summarise what is unread\" is answered on the daily thread current when it fires, in the server's voice naming the schedule, and makes no thread",
         %{ctx: ctx} do
      script!([call("t1", "threads", %{"action" => "list"}), reply("Nothing is unread.")])

      id = schedule!(ctx, "Morning", "summarise what is unread")
      %{id: thread_id} = today!(ctx)
      occurrence = fire!(ctx, id)

      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}

      turn = turn_of(ctx, occurrence)
      turn = await_status(ctx, turn.id, "completed")

      assert %{origin: "schedule", agent: "aqua", requested_by: user_id, thread_id: ^thread_id} =
               turn

      assert user_id == ctx.user_id

      # Aqua's turn, on the brain and model of the crew member Aqua runs on
      # (`Cyfr.Test.SeedBundle.seat!/2`): Aqua's file names none of its own.
      # Its model calls run under the brain's own grant.
      assert "r:local.openai:" <> _ = turn.brain_ref

      assert [{@model, "claude-sonnet-5-5"}] =
               Enum.uniq(
                 for %{input: %{"function" => @chat} = input, authority: authority} <-
                       ScriptedWorker.calls(),
                     do: {hd(authority.chain), input["args"]["request"]["model"]}
               )

      assert threads(ctx) == [thread_id]
      assert %{maker: nil, thread_id: nil} = row!(ctx, id)

      # The line is the server's, sent for the person, naming the schedule;
      # it is a post the person has not seen, and the answer another.
      assert [line, answer] =
               Enum.filter(Threads.messages(actor(ctx), thread_id), &(&1.kind == "text"))

      assert Map.take(line, [:author, :sent_by, :addressee, :content, :client_id, :turn_id]) ==
               %{
                 author: Prima.Author.system(),
                 sent_by: "person",
                 addressee: "aqua",
                 content: "summarise what is unread",
                 client_id: client_id(occurrence),
                 turn_id: turn.id
               }

      assert Threads.payload(line) == %{"schedule" => %{"id" => id, "name" => "Morning"}}

      assert Map.take(answer, [:author, :sent_by, :content, :turn_id]) == %{
               author: Prima.Author.agent(),
               sent_by: "aqua",
               content: "Nothing is unread.",
               turn_id: turn.id
             }

      {:ok, thread} = Threads.get(actor(ctx), thread_id)
      assert %{kind: "daily", read_seq: 0} = thread
      assert Threads.unread(actor(ctx), thread) == {:ok, 2}

      assert [%{tool: "threads", action: "list", outcome: "ok"}] = steps(ctx, turn)

      assert %{state: "completed", execution_id: root} = ended!(ctx, occurrence, "completed")
      assert root == turn.root_execution_id
      assert %{run_count: 1, last_error: nil, last_execution_id: ^root} = row!(ctx, id)

      # The root names the schedule and the decision it was admitted under,
      # and that decision is the schedule's fire, naming the occurrence.
      # Its caller is the agent, nearer than the schedule its turn ran on.
      assert %{schedule_id: ^id, call_id: call_id, origin: "schedule", caller: "agent:aqua"} =
               Arca.Execution.get_tenant(actor(ctx), root)

      wait_until(fn -> match?({:ok, _}, Arca.DecisionLog.get(actor(ctx), call_id)) end, 5_000)

      assert {:ok, %{tool: "schedule", action: "fire", admission: :admitted}} =
               Arca.DecisionLog.get(actor(ctx), call_id)

      wait_until(fn -> Arca.McpLog.get_tenant(actor(ctx), call_id) != nil end, 5_000)
      logged = Arca.McpLog.get_tenant(actor(ctx), call_id)

      assert Jason.decode!(logged.input) == %{
               "schedule_id" => id,
               "occurrence_id" => occurrence.id,
               "reference" => @aqua
             }

      # Drained again, the occurrence is done and opens nothing.
      assert ScheduleTurns.drain(Instances.a()) == %{}
      assert turns_in(thread_id) == [turn.id]
    end

    test "two fires and the person's own line are turns of the day's thread, run one at a time in the order they were accepted",
         %{ctx: ctx} do
      script!(held() ++ [reply("Planned."), reply("First."), reply("Second.")])

      first = schedule!(ctx, "First", "say first")
      second = schedule!(ctx, "Second", "say second")
      %{id: thread_id} = today!(ctx)
      {mine, player} = busy!(ctx, thread_id)

      # Behind the person's turn, each fire is a turn of its own, waiting:
      # neither steers the turn there.
      a = fire!(ctx, first)
      assert ScheduleTurns.drain(Instances.a()) == %{a.id => :sent}
      b = fire!(ctx, second)
      assert ScheduleTurns.drain(Instances.a()) == %{a.id => :waiting, b.id => :sent}

      %{id: a_turn} = turn_of(ctx, a)
      %{id: b_turn} = turn_of(ctx, b)
      assert turns_in(thread_id) == [mine, a_turn, b_turn]

      for {turn_id, status} <- [{mine, "running"}, {a_turn, "accepted"}, {b_turn, "accepted"}] do
        assert {:ok, %{status: ^status}} = Tape.turn(ctx, turn_id)
      end

      release!(player)

      ended =
        for turn_id <- [mine, a_turn, b_turn] do
          await_status(ctx, turn_id, "completed").ended_at
        end

      assert ended == Enum.sort(ended, DateTime)

      assert for(
               %{kind: "text", author: author} = row <- Threads.messages(actor(ctx), thread_id),
               author == Prima.Author.agent(),
               do: {row.content, row.turn_id}
             ) == [{"Planned.", mine}, {"First.", a_turn}, {"Second.", b_turn}]

      assert %{state: "completed"} = ended!(ctx, a, "completed")
      assert %{state: "completed"} = ended!(ctx, b, "completed")
      assert threads(ctx) == [thread_id]
    end

    test "a fire the day's thread cannot take yet waits for the next drain, and is sent once it can",
         %{ctx: ctx} do
      # The person's turn never hears from its model.
      script!([{:probe, self()}, :hang, reply("Late.")])

      %{id: thread_id} = today!(ctx)
      {_mine, player} = busy!(ctx, thread_id)
      send(player, :continue)

      # Eight fires wait behind the person's turn: the thread's queue is
      # full. A claim drained again answers the turn its first send opened.
      queued =
        Enum.reduce(1..8, [], fn n, queued ->
          occurrence = fire!(ctx, schedule!(ctx, "Queued #{n}", "wait"))

          assert ScheduleTurns.drain(Instances.a()) ==
                   queued |> Map.new(&{&1.id, :waiting}) |> Map.put(occurrence.id, :sent)

          [occurrence | queued]
        end)

      late = fire!(ctx, schedule!(ctx, "Late", "say it late"))
      waiting = Map.new(queued, &{&1.id, :waiting})

      for _drain <- 1..2 do
        assert ScheduleTurns.drain(Instances.a()) == Map.put(waiting, late.id, {:wait, :busy})
      end

      assert %{state: "claimed", execution_id: nil} = occurrence(ctx, late.id)
      assert {:error, :not_found} = Threads.daily_message(actor(ctx), client_id(late))

      # The person stops their turn and the turns queued behind it, whose
      # occurrences end with them; the one that waited is sent.
      :ok = Runner.stop_turn(ctx, thread_id)
      for occurrence <- queued, do: ended!(ctx, occurrence, "failed")
      assert ScheduleTurns.drain(Instances.a()) == %{late.id => :sent}

      turn = await_status(ctx, turn_of(ctx, late).id, "completed")
      assert turn.thread_id == thread_id
      assert List.last(Threads.messages(actor(ctx), thread_id)).content == "Late."
      assert %{state: "completed"} = ended!(ctx, late, "completed")
    end

    test "a fire's turn keeps the note: its read and its write run, and the turn goes on to its reply with nobody asked",
         %{ctx: ctx} do
      {id, occurrence, turn} = fire_keeping!(ctx)
      system = Prima.Author.system()

      assert %{error: nil, paused_at: nil} = turn

      assert outcomes(ctx, turn) == [
               %{tool: "threads", action: "list", outcome: "ok", error: nil},
               %{tool: "notes", action: "keep", outcome: "ok", error: nil}
             ]

      assert {:ok, %{notes: [%{name: "plan"}]}} = Aqua.Notes.list(ctx)

      assert posts(ctx, turn.thread_id) == [
               %{
                 kind: "text",
                 author: system,
                 sent_by: "person",
                 content: "look, then keep the plan",
                 client_id: client_id(occurrence),
                 turn_id: turn.id
               },
               %{
                 kind: "text",
                 author: Prima.Author.agent(),
                 sent_by: "aqua",
                 content: "Done.",
                 client_id: nil,
                 turn_id: turn.id
               }
             ]

      assert %{state: "completed", execution_id: root} = ended!(ctx, occurrence, "completed")
      assert root == turn.root_execution_id
      assert %{run_count: 1, last_error: nil} = row!(ctx, id)
      assert {:ok, []} = Cyfr.Providers.Attention.failed_schedule(actor(ctx), ctx.user_id, id)
    end

    test "a fire's turn that fails once it started ends its occurrence failed, says why on the " <>
           "schedule and in its attention item, and is told as a failed fire",
         %{ctx: ctx} do
      script!([{:error, "the model could not be reached"}])
      handler = "schedule-failed-#{System.unique_integer([:positive])}"
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :schedules, :failed],
          fn _event, measurements, meta, _ -> send(test, {:failed, measurements, meta}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      id = schedule!(ctx, "Planner", "plan the day")
      claimed = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{claimed.id => :sent}

      turn = await_status(ctx, turn_of(ctx, claimed).id, "failed")
      error = "The model could not be reached: the model could not be reached"
      assert %{error: ^error, root_execution_id: root} = turn
      assert is_binary(root)

      ended = ended!(ctx, claimed, "failed")
      assert %DateTime{} = ended.ended_at
      # Its start took the claim's one attempt and bound the turn's root.
      assert ended == %{
               claimed
               | state: "failed",
                 execution_id: root,
                 attempts: claimed.attempts + 1,
                 ended_at: ended.ended_at
             }

      said = "Last run failed: " <> error
      assert %{run_count: 0, last_error: ^said, kind: kind} = row!(ctx, id)
      occurrence_id = claimed.id
      assert_receive {:failed, measurements, %{occurrence_id: ^occurrence_id} = meta}, 5_000
      assert measurements == %{count: 1}

      assert meta == %{
               schedule_id: id,
               kind: kind,
               occurrence_id: claimed.id,
               scheduled_for: claimed.scheduled_for,
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               user_id: ctx.user_id,
               execution_id: root,
               reason: said
             }

      assert Cyfr.Providers.Attention.failed_schedule(actor(ctx), ctx.user_id, id) ==
               {:ok,
                [
                  %{
                    kind: :failed_schedule,
                    id: id,
                    label: "Planner",
                    since: claimed.scheduled_for,
                    destination: %{kind: "page", page: "schedules", ref: id},
                    outcome: nil
                  }
                ]}
    end

    # A reagent of the person's own, granted with nothing to bind.
    defp app!(ctx) do
      ref = published!(ctx)
      {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
      decisions = %{ref: ref, bindings: []}
      {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

      {:ok, _} =
        Sanctum.Consent.Commit.commit(ctx, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: plan.expected_consent_revision
        })

      ref
    end

    defp published!(ctx) do
      name = "sched-app-#{System.unique_integer([:positive])}"

      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: "1.0.0", manifest: Jason.encode!(%{})},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      "r:local." <> name
    end

    defp launches(ctx, turn) do
      {:ok, steps} = Tape.steps(ctx, turn)
      Enum.filter(steps, &(&1.kind == "launch"))
    end

    defp runs_of(ctx, ref) do
      Arca.Repo.all(
        from(e in Arca.Schemas.Execution,
          where: e.athanor_id == ^ctx.athanor_id and like(e.reference, ^"#{ref}%"),
          select: e.id
        )
      )
    end

    test "a granted reagent runs with nobody there, whatever the turn has read",
         %{ctx: ctx} do
      app = app!(ctx)
      # The turn reads the person's pinned note before it launches.
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "We are planning a trip.")

      start_supervised!(
        {ScriptedWorker,
         ref: [@model, app],
         script: [
           call("r1", "execution", %{
             "action" => "run",
             "reference" => app <> ":1.0.0",
             "function" => "api#run",
             "args" => %{}
           }),
           {:output, %{"answered" => true}},
           reply("ran it")
         ]}
      )

      id = schedule!(ctx, "Runner", "run the reagent")
      occurrence = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}

      turn = await_status(ctx, turn_of(ctx, occurrence).id, "completed")

      assert [%{outcome: "ok", child_execution_id: root}] =
               launches(ctx, turn)

      assert runs_of(ctx, app) == [root]
      assert %{state: "completed"} = ended!(ctx, occurrence, "completed")

      # The launched root's caller is the agent, from the launch's stamp.
      # The turn's brain is a child of the turn's own root: it records
      # none and reads the root's, the agent over the schedule.
      assert %{caller: "agent:aqua"} = Arca.Execution.get_tenant(actor(ctx), root)

      assert [_ | _] =
               brains =
               Arca.Repo.all(
                 from(e in Arca.Schemas.Execution,
                   where:
                     e.root_execution_id == ^turn.root_execution_id and
                       like(e.reference, ^"#{@model}%")
                 )
               )

      for brain <- brains do
        assert brain.caller == nil
        assert {:ok, record} = Opus.Record.get(ctx, brain.id)
        assert Opus.Record.caller(record) == {:ok, {:agent, "aqua"}}
      end
    end

    test "a run of a reagent nobody has granted runs nothing, and the turn goes on to its reply",
         %{ctx: ctx} do
      app = published!(ctx)

      start_supervised!(
        {ScriptedWorker,
         ref: [@model, app],
         script: [
           call("r1", "execution", %{
             "action" => "run",
             "reference" => app <> ":1.0.0",
             "function" => "api#run",
             "args" => %{}
           }),
           reply("It is not granted.")
         ]}
      )

      id = schedule!(ctx, "Ungranted", "run the new reagent")
      occurrence = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}

      turn = await_status(ctx, turn_of(ctx, occurrence).id, "completed")
      assert [launch] = launches(ctx, turn)

      assert Map.take(launch, [:outcome, :error]) == %{
               outcome: "error",
               error: "Consent required: #{app} has not been granted — grant it to run it"
             }

      assert runs_of(ctx, app) == []
      assert %{content: "It is not granted."} = List.last(posts(ctx, turn.thread_id))
      assert %{state: "completed"} = ended!(ctx, occurrence, "completed")
      assert %{last_error: nil} = row!(ctx, id)
    end

    test "a fire's turn that finds its claim another server's says so plainly, and ends nothing",
         %{ctx: ctx} do
      id = schedule!(ctx, "Morning", "summarise")
      occurrence = fire!(ctx, id)
      %{id: thread_id} = today!(ctx)

      # Another server's recovery took the claim over after this boot's
      # turn was sent.
      {1, _} =
        Arca.Repo.update_all(
          from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^occurrence.id),
          set: [claimed_by: "boot-elsewhere"]
        )

      {:ok, person} =
        Sanctum.Tenancy.continuation(Instances.a(), ctx.user_id, ctx.athanor_id, "schedule")

      {:ok, %{turn_id: refused}} =
        Runner.send_message(person, thread_id, "summarise",
          client_id: "#{occurrence.id}:#{activation()}",
          schedule: %{schedule_id: id, occurrence_id: occurrence.id}
        )

      turn = await_status(ctx, refused, "failed")

      assert turn.error ==
               "This scheduled run was stopped, or taken up by another turn, before it started, so this one did not run."

      assert %{state: "claimed", claimed_by: "boot-elsewhere"} = occurrence(ctx, occurrence.id)
      assert row!(ctx, id).last_error == nil
    end
  end

  describe "no thread of its own" do
    test "each fire of a day joins that day's thread, made if none; a deleted day's thread is made again at the next fire; a deleted schedule leaves the thread",
         %{ctx: ctx} do
      script!([reply("One."), reply("Two."), reply("Three.")])

      id = schedule!(ctx, "Morning", "say something")
      first = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{first.id => :sent}
      %{thread_id: made} = await_status(ctx, turn_of(ctx, first).id, "completed")
      ended!(ctx, first, "completed")

      # The day had no thread: the fire made the day's, titled with its date.
      day = Aqua.Day.today(ctx)
      date = Date.to_iso8601(day)

      assert {:ok, %{kind: "daily", day: ^day, title: ^date, created_by: user_id}} =
               Threads.get(actor(ctx), made)

      assert user_id == ctx.user_id
      assert threads(ctx) == [made]

      second = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{second.id => :sent}
      assert %{thread_id: ^made} = await_status(ctx, turn_of(ctx, second).id, "completed")
      ended!(ctx, second, "completed")
      assert threads(ctx) == [made]

      assert {:ok, _} = Tape.delete_thread(ctx, made)
      third = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{third.id => :sent}
      %{thread_id: again} = await_status(ctx, turn_of(ctx, third).id, "completed")
      refute again == made
      assert {:ok, %{kind: "daily", day: ^day}} = Threads.get(actor(ctx), again)
      assert threads(ctx) == [again]
      assert %{maker: nil, thread_id: nil} = row!(ctx, id)

      assert {:ok, %{deleted: true}} =
               Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})

      assert threads(ctx) == [again]
      assert length(Threads.messages(actor(ctx), again)) == 2
    end

    test "a reagent's schedule is untouched: its claim is no line for Aqua, and makes no thread or post",
         %{ctx: ctx} do
      reagent_schedule = reagent_schedule!(ctx)
      occurrence = fire!(ctx, reagent_schedule.id)

      assert ScheduleTurns.drain(Instances.a()) == %{}
      assert %{state: "claimed", execution_id: nil} = occurrence(ctx, occurrence.id)
      assert threads(ctx) == []
      assert {:error, :not_found} = Threads.daily_message(actor(ctx), client_id(occurrence))
      assert %{run_count: 0, last_error: nil} = row!(ctx, reagent_schedule.id)
    end
  end

  describe "the day a fire joins" do
    test "a fire after the person's midnight joins the new day's thread, and the day before keeps its own",
         %{ctx: ctx} do
      script!([reply("Before."), reply("After.")])
      id = schedule!(ctx, "Morning", "say something")

      zone!(ctx, @west)
      first = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{first.id => :sent}
      %{thread_id: day_before} = await_status(ctx, turn_of(ctx, first).id, "completed")
      ended!(ctx, first, "completed")

      zone!(ctx, @east)
      second = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{second.id => :sent}
      %{thread_id: day_after} = await_status(ctx, turn_of(ctx, second).id, "completed")
      ended!(ctx, second, "completed")

      assert {:ok, %{kind: "daily", day: earlier}} = Threads.get(actor(ctx), day_before)
      assert {:ok, %{kind: "daily", day: later}} = Threads.get(actor(ctx), day_after)
      assert Date.compare(later, earlier) == :gt
      assert threads(ctx) == Enum.sort([day_before, day_after])

      for {thread_id, occurrence, answer} <- [
            {day_before, first, "Before."},
            {day_after, second, "After."}
          ] do
        assert [
                 %{content: "say something", client_id: client_id},
                 %{content: ^answer}
               ] = Threads.messages(actor(ctx), thread_id)

        assert client_id == client_id(occurrence)
      end
    end

    test "a fire accepted behind busy work before midnight and drained again after it is found in the thread that accepted it, and leaves nothing in the new day",
         %{ctx: ctx} do
      script!(held() ++ [reply("Planned."), reply("Fired.")])
      id = schedule!(ctx, "Morning", "say something")

      zone!(ctx, @west)
      %{id: day_before} = today!(ctx)
      {mine, player} = busy!(ctx, day_before)

      occurrence = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
      queued = turn_of(ctx, occurrence)
      assert %{thread_id: ^day_before, status: "accepted"} = queued

      # Midnight passes while the fire waits: drained again, it is sent to
      # the thread that accepted it, which answers the turn it opened.
      zone!(ctx, @east)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :waiting}
      assert turn_of(ctx, occurrence).id == queued.id
      assert [_line] = under_client_id(ctx, day_before, client_id(occurrence))
      assert turns_in(day_before) == [mine, queued.id]
      assert threads(ctx) == [day_before]

      release!(player)
      await_status(ctx, mine, "completed")
      assert %{thread_id: ^day_before} = await_status(ctx, queued.id, "completed")
      assert %{state: "completed"} = ended!(ctx, occurrence, "completed")
      assert ScheduleTurns.drain(Instances.a()) == %{}

      assert List.last(Threads.messages(actor(ctx), day_before)).content == "Fired."
      assert [_line] = under_client_id(ctx, day_before, client_id(occurrence))
      assert turns_in(day_before) == [mine, queued.id]
      assert threads(ctx) == [day_before]
    end
  end

  describe "a claim whose turn will not start" do
    test "a schedule paused since its claim ends it failed, as did not start", %{ctx: ctx} do
      id = schedule!(ctx, "Morning", "summarise")
      occurrence = fire!(ctx, id)
      {:ok, _} = Provider.handle("schedule", ctx, %{"action" => "pause", "schedule_id" => id})

      # The pause ended it, so no drain finds it.
      assert %{state: "failed", execution_id: nil} = occurrence(ctx, occurrence.id)
      assert ScheduleTurns.drain(Instances.a()) == %{}
      assert row!(ctx, id).last_error == "Last run did not start: the schedule is paused"
    end

    test "a message of the person's that took the occurrence's id leaves it failed, never their turn",
         %{ctx: ctx} do
      script!([reply("Hello.")])
      id = schedule!(ctx, "Morning", "summarise")
      occurrence = fire!(ctx, id)
      %{id: thread_id} = today!(ctx)

      {:ok, %{turn_id: theirs}} =
        Runner.send_message(ctx, thread_id, "hello",
          client_id: "#{occurrence.id}:#{occurrence.claimed_by}"
        )

      await_status(ctx, theirs, "completed")

      assert ScheduleTurns.drain(Instances.a()) ==
               %{occurrence.id => {:ended, "its message was taken by another"}}

      assert %{state: "failed"} = occurrence(ctx, occurrence.id)
    end

    test "a claim another boot holds is that boot's to start", %{ctx: ctx} do
      id = schedule!(ctx, "Morning", "summarise")
      occurrence = fire!(ctx, id, "boot-elsewhere")

      assert ScheduleTurns.drain(Instances.a()) == %{}
      assert %{state: "claimed", claimed_by: "boot-elsewhere"} = occurrence(ctx, occurrence.id)
    end
  end

  describe "end_turn" do
    test "refuses an occurrence of a reagent's schedule", %{ctx: ctx} do
      reagent_schedule = reagent_schedule!(ctx)
      occurrence = fire!(ctx, reagent_schedule.id)

      assert Scheduler.end_turn(actor(ctx), occurrence.id, nil, "x") ==
               {:error, :not_an_aqua_line}

      assert %{state: "claimed"} = occurrence(ctx, occurrence.id)
    end

    test "ends nothing for an execution still running, another execution or another boot's claim",
         %{ctx: ctx} do
      id = schedule!(ctx, "Morning", "summarise")
      elsewhere = fire!(ctx, id, "boot-elsewhere")

      assert Scheduler.end_turn(actor(ctx), elsewhere.id, nil, "x") == {:error, :stale}
      assert %{state: "claimed"} = occurrence(ctx, elsewhere.id)

      {1, _} =
        Arca.Repo.update_all(
          from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^elsewhere.id),
          set: [state: "failed"]
        )

      started = fire!(ctx, id)
      running = running_execution!(ctx)

      {:ok, 1} =
        Arca.Repo.transaction(fn ->
          ScheduleOccurrences.start!(actor(ctx), started.id, activation(), running)
        end)

      assert Scheduler.end_turn(actor(ctx), started.id, running, nil) == {:error, :running}
      assert Scheduler.end_turn(actor(ctx), started.id, "exec_other", nil) == {:error, :stale}
      assert Scheduler.end_turn(actor(ctx), started.id, nil, "x") == {:error, :stale}
      assert %{state: "started"} = occurrence(ctx, started.id)
    end
  end

  describe "a schedule from a turn" do
    # A crew member the athanor made, on the scripted model, under Aqua's
    # grant like every member.
    defp member!(ctx, name) do
      :ok =
        Arca.put(
          actor(ctx),
          Compendium.AquaPath.crew_file(name),
          "---\ntitle: #{name}\ndescription: Watches builds.\navoid: Building.\n" <>
            "brain_ref: #{@model}\nmodel: claude-sonnet-5-5\n---\n"
        )

      {:ok, _} = Compendium.AgentIndex.sync(ctx)
    end

    # A job for `member` in `room`, as the soul's `crew.ask` writes it.
    defp asked!(ctx, room, member, task) do
      {:ok, %{message: row}} =
        Arca.TurnStorage.accept_message(actor(ctx), room.id, %{
          message: %{
            author: Prima.Author.agent(),
            sent_by: "aqua",
            addressee: member,
            status: "pending",
            content: task
          },
          request: %{
            member: member,
            task: task,
            options: %{},
            person_id: ctx.user_id,
            origin: :interactive
          }
        })

      row
    end

    defp children(ctx, room, member),
      do: Enum.filter(Threads.children(actor(ctx), room.id), &(&1.agent == member))

    # The turn the member's thread under `room` holds for a delivered
    # request, in order.
    defp member_turns(ctx, room, member) do
      [child] = children(ctx, room, member)
      {child, turns_in(child.id)}
    end

    defp in_an_hour,
      do: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    # The `schedule.create` a turn calls for a wake in an hour. Its
    # arguments name a thread too, a lineage name the gate drops before it
    # stamps its own; a `maker` is no argument the tool declares, which the
    # gate refuses as an unknown field.
    defp wake(id, name, line),
      do:
        call(id, "schedule", %{
          "action" => "create",
          "name" => name,
          "reference" => @aqua,
          "input" => %{"line" => line},
          "at" => in_an_hour(),
          "thread_id" => "thread_forged"
        })

    defp named!(ctx, name) do
      {:ok, [row]} = CronSchedule.list(actor(ctx), kind: "schedule")
      assert row.name == name
      row
    end

    # The turn an occurrence opened in `thread_id`, by its message.
    defp turn_in(ctx, thread_id, occurrence) do
      {:ok, %{turn: turn}} = Tape.accepted(ctx, thread_id, client_id(occurrence))
      turn
    end

    test "a member's wake fires in its room as the soul's turn, which hands the member the job again in its work there",
         %{ctx: ctx} do
      member!(ctx, "planner")
      room = today!(ctx)

      script!([
        wake("w1", "Check the build", "see whether the build passed"),
        reply("I will look again in an hour."),
        call("a1", "crew", %{
          "action" => "ask",
          "member" => "planner",
          "task" => "see whether the build passed"
        }),
        reply("Handed to planner."),
        reply("It passed."),
        reply("Noted.")
      ])

      asked!(ctx, room, "planner", "watch the build")
      assert {:ok, _} = Crew.drain(Instances.a(), ctx.athanor_id)
      {child, [first]} = member_turns(ctx, room, "planner")
      await_status(ctx, first, "completed")

      # Admitted under Aqua's grant, with no rule against a member: the row
      # names the member and no thread, since its room is a daily thread.
      row = named!(ctx, "Check the build")

      assert %{maker: "planner", thread_id: nil, once: true, user_id: user_id, status: "active"} =
               row

      assert user_id == ctx.user_id

      occurrence = fire!(ctx, row.id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
      soul = await_status(ctx, turn_in(ctx, room.id, occurrence).id, "completed")
      assert soul.agent == Prima.AgentRef.soul_name()

      assert [%{content: line}] = under_client_id(ctx, room.id, client_id(occurrence))
      assert line == "planner set this schedule:\n\nsee whether the build passed"

      # The soul's crew.ask lands in the member's one thread under the room,
      # as a turn after its first; the same delivery brings the member's
      # first reply to the room, which opens the soul's turn there.
      assert {:ok, _} = Crew.drain(Instances.a(), ctx.athanor_id)
      child_id = child.id
      assert [%{id: ^child_id}] = children(ctx, room, "planner")
      {%{id: ^child_id}, [^first, second]} = member_turns(ctx, room, "planner")
      await_status(ctx, second, "completed")
      [reply_turn] = turns_in(room.id) -- [soul.id]
      await_status(ctx, reply_turn, "completed")

      # Its one occurrence ended, and the row went with it.
      ended!(ctx, occurrence, "completed")
      assert row!(ctx, row.id).status == "deleted"
    end

    test "a wake set in yesterday's daily thread fires in today's, and the job lands under today's room",
         %{ctx: ctx} do
      member!(ctx, "planner")
      zone!(ctx, @west)
      yesterday = today!(ctx)

      script!([
        wake("w1", "Tomorrow's check", "check the release went out"),
        reply("Set."),
        call("a1", "crew", %{
          "action" => "ask",
          "member" => "planner",
          "task" => "check the release went out"
        }),
        reply("Handed."),
        reply("It went out."),
        reply("Noted.")
      ])

      asked!(ctx, yesterday, "planner", "watch the release")
      assert {:ok, _} = Crew.drain(Instances.a(), ctx.athanor_id)
      {_child, [first]} = member_turns(ctx, yesterday, "planner")
      await_status(ctx, first, "completed")
      row = named!(ctx, "Tomorrow's check")
      assert %{maker: "planner", thread_id: nil} = row

      zone!(ctx, @east)
      today = today!(ctx)
      assert today.id != yesterday.id

      occurrence = fire!(ctx, row.id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
      await_status(ctx, turn_in(ctx, today.id, occurrence).id, "completed")

      assert [
               %{
                 content: "planner set this schedule:\n\ncheck the release went out"
               }
             ] =
               under_client_id(ctx, today.id, client_id(occurrence))

      # The same delivery brings the member's first reply to yesterday's
      # room, which opens the soul's turn there.
      assert {:ok, _} = Crew.drain(Instances.a(), ctx.athanor_id)
      {_today_child, [job]} = member_turns(ctx, today, "planner")
      await_status(ctx, job, "completed")
      {_child, [^first]} = member_turns(ctx, yesterday, "planner")
      [reply_turn] = turns_in(yesterday.id)
      await_status(ctx, reply_turn, "completed")
    end

    test "the soul's wake in a workspace thread fires in that workspace thread", %{ctx: ctx} do
      workspace = workspace!(ctx, "Deploy")

      script!([
        wake("w1", "Deploy check", "see whether the deploy finished"),
        reply("Set."),
        reply("It finished.")
      ])

      {:ok, %{turn_id: turn_id}} = Runner.send_message(ctx, workspace.id, "watch the deploy")
      await_status(ctx, turn_id, "completed")

      soul = Prima.AgentRef.soul_name()
      row = named!(ctx, "Deploy check")
      assert %{maker: ^soul, thread_id: workspace_id} = row
      assert workspace_id == workspace.id

      occurrence = fire!(ctx, row.id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
      fired = await_status(ctx, turn_in(ctx, workspace.id, occurrence).id, "completed")
      assert fired.thread_id == workspace.id

      assert [%{content: line}] = under_client_id(ctx, workspace.id, client_id(occurrence))
      assert line == "#{soul} set this schedule:\n\nsee whether the deploy finished"
      assert {:error, :not_found} = Threads.daily_message(actor(ctx), client_id(occurrence))
    end

    test "the soul's own wake in a daily thread fires in the daily thread current then",
         %{ctx: ctx} do
      zone!(ctx, @west)
      yesterday = today!(ctx)
      script!([wake("w1", "Soul's check", "look again"), reply("Set."), reply("Looked.")])
      {:ok, %{turn_id: turn_id}} = Runner.send_message(ctx, yesterday.id, "look in an hour")
      await_status(ctx, turn_id, "completed")

      row = named!(ctx, "Soul's check")
      assert %{thread_id: nil} = row
      assert row.maker == Prima.AgentRef.soul_name()

      zone!(ctx, @east)
      today = today!(ctx)
      occurrence = fire!(ctx, row.id)
      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
      await_status(ctx, turn_in(ctx, today.id, occurrence).id, "completed")
    end

    # An open turn of the person's in `room`, started under `origin`, whose
    # root is named: the lineage its own calls carry, as the gate stamps it.
    defp turn_lineage!(ctx, room, origin) do
      {:ok, %{turn: turn}} =
        Tape.accept(%{ctx | origin: origin}, room.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "go #{origin}"},
          turn: %{agent: "aqua", requested_by: ctx.user_id}
        })

      root = "exec_root_#{System.unique_integer([:positive])}"

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [root_execution_id: root]
        )

      %{"thread_id" => room.id, "root_execution_id" => root, "parent_execution_id" => root}
    end

    test "one decision for all five writes: each ineligible caller in a chain writes nothing, the person's own turn writes each",
         %{ctx: ctx} do
      room = today!(ctx)
      chain = %{ctx | plane: :guest, authenticated: true}
      own = turn_lineage!(ctx, room, :interactive)
      unattended = turn_lineage!(ctx, room, :programmatic)
      reagent_call = %{own | "parent_execution_id" => "exec_reagent"}
      id = schedule!(ctx, "Standing", "look")
      before = row!(ctx, id)

      writes = fn lineage ->
        [
          {"create", Map.merge(lineage, %{"reference" => @aqua, "input" => %{"line" => "x"}})},
          {"update", Map.merge(lineage, %{"schedule_id" => id, "name" => "Renamed"})},
          {"pause", Map.put(lineage, "schedule_id", id)},
          {"resume", Map.put(lineage, "schedule_id", id)},
          {"delete", Map.put(lineage, "schedule_id", id)}
        ]
      end

      callers = [
        {"a key's chain", %{chain | api_key_id: "key_x"}, own, :schedule_turn_not_yours},
        {"a frame's chain", %{chain | auth_method: :tincture, frame: %{ref: "tincture:local.x"}},
         own, :schedule_turn_not_yours},
        {"a reagent's call", chain, reagent_call, :schedule_by_reagent},
        {"a turn neither the person nor a schedule started", chain, unattended,
         :schedule_turn_not_yours}
      ]

      for {who, caller, lineage, reason} <- callers, {action, args} <- writes.(lineage) do
        args = Map.put(args, "action", action)

        args =
          if action == "create",
            do: Map.merge(%{"name" => "made", "cron_expression" => hourly_away()}, args),
            else: args

        assert Provider.handle("schedule", caller, args) == {:error, reason},
               "#{who}: #{action}"
      end

      # Nothing moved: the one schedule stands as it was, and none was made.
      assert {:ok, [only]} = CronSchedule.list(actor(ctx), kind: "schedule")

      assert Map.take(only, [:id, :name, :status, :updated_at]) ==
               Map.take(before, [:id, :name, :status, :updated_at])

      # The person's own turn writes each.
      for {action, args} <- writes.(own) do
        args = Map.put(args, "action", action)

        args =
          if action == "create",
            do: Map.merge(%{"name" => "made", "cron_expression" => hourly_away()}, args),
            else: args

        assert {:ok, _} = Provider.handle("schedule", chain, args), action
      end

      assert row!(ctx, id).status == "deleted"
    end

    test "a call no turn made writes no schedule", %{ctx: ctx} do
      room = today!(ctx)
      chain = %{ctx | plane: :guest, authenticated: true}

      lineage = %{
        "thread_id" => room.id,
        "root_execution_id" => "exec_none",
        "parent_execution_id" => "exec_none"
      }

      args = %{"reference" => @aqua, "input" => %{"line" => "hi"}}

      # No open turn of that thread has that root: words of its own.
      assert {:error, :schedule_turn_ended} = ended = create(chain, Map.merge(args, lineage))

      assert Aqua.Ops.render_refusal(elem(ended, 1)) ==
               "The turn that made this call has ended, so it can no longer make or change a schedule"

      # A chain's call whose parent is not its root is a reagent's, and so
      # is one that names no turn: a key's run of a reagent. Each is told
      # in words of its own.
      for reagent_call <- [
            Map.merge(args, %{lineage | "parent_execution_id" => "exec_child"}),
            args
          ] do
        assert {:error, :schedule_by_reagent} = refused = create(chain, reagent_call)

        assert Aqua.Ops.render_refusal(elem(refused, 1)) ==
                 "A reagent cannot make or change a schedule; Aqua or one of its members does, in its own turn"
      end

      assert {:ok, []} = CronSchedule.list(actor(ctx), kind: "schedule")
    end
  end

  describe "an athanor made before a turn could schedule" do
    @writes ~w(schedule.create schedule.delete schedule.get schedule.pause schedule.resume schedule.update)

    # Whether Aqua's grant covers its list as a turn's start holds it to.
    defp covered(ctx) do
      {:ok, authority} = Opus.authority_for(ctx, :default, Prima.AgentRef.soul_ref())
      {:ok, %{agent: agent}} = Compendium.agent_snapshot(ctx, Prima.AgentRef.soul_name())
      {agent.tools, Aqua.Loop.Turn.consented(ctx, authority, agent.tools, [])}
    end

    test "keeps its soul and grant until the person restores the shipped soul; its grant then reads changed, naming the six schedule actions added",
         %{ctx: ctx} do
      soul = Prima.AgentRef.soul_name()

      # As it stood before this release: the soul's list without the six,
      # and Aqua's grant given for that list.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => soul,
          "tools_remove" => @writes
        })

      :ok = Cyfr.Test.AquaTool.grant!(ctx)
      {before, :ok} = covered(ctx)
      assert @writes -- before == @writes

      # The person restores the soul to what ships, from the Aqua page:
      # Aqua's grant no longer covers it, and what is asked again names the
      # six, added, and nothing else.
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "reset", "name" => soul})
      {:ok, %{agent: %{tools: now}}} = Compendium.agent_snapshot(ctx, soul)
      assert @writes -- now == []

      assert {:error,
              {:consent_required,
               %{
                 cause: :shape_moved,
                 ref: "agent:local.aqua",
                 shape_diff: [%{capability: "tools", change: :widened, added: moved, removed: []}]
               }}} = Opus.authority_for(ctx, :default, Prima.AgentRef.soul_ref())

      assert Enum.sort(moved) == @writes

      # The grant sheet's plan names the same, under what changed.
      {:ok, plan} =
        Sanctum.Consent.Plan.plan(ctx, %{ref: Prima.AgentRef.soul_ref(), label: "default"})

      assert [%{change: :widened, added: added, removed: []}] =
               Enum.filter(plan.shape_diff, &(&1.capability == "tools"))

      assert Enum.sort(added) == @writes
    end
  end

  describe "a schedule set for one time" do
    test "fires once however late, under skip, and is removed when its occurrence ends",
         %{ctx: ctx} do
      script!([reply("Done.")])

      {:ok, %{schedule_id: id}} =
        create(ctx, %{
          "cron_expression" => nil,
          "at" => DateTime.utc_now() |> DateTime.add(7200, :second) |> DateTime.to_iso8601(),
          "reference" => @aqua,
          "input" => %{"line" => "once"}
        })

      # Due an hour ago, long past the missed bound: a recurring schedule
      # under skip would move on with nothing fired.
      late = DateTime.add(DateTime.utc_now(), -3600, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
          set: [next_run_at: late]
        )

      cadence = %{next_after: &{:ok, DateTime.add(&1, 3600, :second)}, missed_bound_ms: 1_000}

      assert {:ok, occurrence} =
               ScheduleOccurrences.claim(
                 Instances.a(),
                 %{row!(ctx, id) | next_run_at: late},
                 activation(),
                 cadence
               )

      assert occurrence.scheduled_for == late
      assert %{next_run_at: nil, status: "active", once: true} = row!(ctx, id)

      assert ScheduleTurns.drain(Instances.a()) == %{occurrence.id => :sent}
      ended!(ctx, occurrence, "completed")
      assert %{status: "deleted", run_count: 1} = row!(ctx, id)
    end

    test "one deleted between its claim and its turn does not fire", %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        create(ctx, %{
          "cron_expression" => nil,
          "at" => DateTime.utc_now() |> DateTime.add(7200, :second) |> DateTime.to_iso8601(),
          "reference" => @aqua,
          "input" => %{"line" => "once"}
        })

      occurrence = fire!(ctx, id)

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})

      # The delete ended it, saying why, so no drain finds it.
      assert %{state: "failed", execution_id: nil} = occurrence(ctx, occurrence.id)
      assert row!(ctx, id).last_error == "Last run did not start: the schedule is deleted"
      assert ScheduleTurns.drain(Instances.a()) == %{}
      assert threads(ctx) == []
    end
  end

  describe "round one's cases" do
    test "a wake queued behind a person's turn and deleted meanwhile ends saying so, with no execution",
         %{ctx: ctx} do
      script!(held() ++ [reply("Finished."), reply("Unexpected wake.")])
      room = today!(ctx)
      {mine, player} = busy!(ctx, room.id)

      {:ok, %{schedule_id: id}} =
        create(ctx, %{
          "at" => in_an_hour(),
          "cron_expression" => nil,
          "reference" => @aqua,
          "input" => %{"line" => "remind me"}
        })

      fired = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{fired.id => :sent}
      assert occurrence(ctx, fired.id).execution_id == nil

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})

      release!(player)
      await_status(ctx, mine, "completed")
      wake = await_status(ctx, turn_of(ctx, fired).id, "failed")

      assert wake.error ==
               "This scheduled run was stopped, or taken up by another turn, before it started, so this one did not run."

      assert is_nil(wake.root_execution_id)
      assert %{state: "failed", execution_id: nil} = ended!(ctx, fired, "failed")
    end

    test "a recurring fire ending after its schedule was made a wake leaves the wake", %{
      ctx: ctx
    } do
      script!(held() ++ [reply("Finished.")])
      id = schedule!(ctx, "retime", "first occurrence")
      fired = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{fired.id => :sent}
      assert_receive {:scripted_probe, player, _}, 30_000

      assert {:ok, %{once: true}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => id,
                 "at" => in_an_hour()
               })

      release!(player)
      ended!(ctx, fired, "completed")
      assert %{status: "active", once: true, next_run_at: %DateTime{}} = row!(ctx, id)
    end

    test "a wake into a workspace thread archived since ends saying so and leaves it archived",
         %{ctx: ctx} do
      room = workspace!(ctx, "Room since archived")
      script!([wake("w1", "Later", "check"), reply("Set."), reply("Unexpected wake.")])
      {:ok, %{turn_id: turn_id}} = Runner.send_message(ctx, room.id, "set a wake")
      await_status(ctx, turn_id, "completed")

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^room.id),
          set: [workspace_state: "done"]
        )

      assert {:ok, %{archived_at: %DateTime{}}} = Threads.archive(actor(ctx), room.id)
      fired = fire!(ctx, named!(ctx, "Later").id)
      said = "its workspace thread was archived since the schedule was set"
      assert ScheduleTurns.drain(Instances.a()) == %{fired.id => {:ended, said}}
      assert {:ok, %{archived_at: %DateTime{}}} = Threads.get(actor(ctx), room.id)
      assert under_client_id(ctx, room.id, client_id(fired)) == []
      assert %{state: "failed", execution_id: nil} = occurrence(ctx, fired.id)

      # A fire that never started removes nothing: the wake stays, saying why.
      assert %{status: "active", once: true, last_error: "Last run did not start: " <> _} =
               row!(ctx, fired.schedule_id)
    end

    test "a time more than a year off by its date is refused, a leap day among them", %{ctx: ctx} do
      line = %{"cron_expression" => nil, "reference" => @aqua, "input" => %{"line" => "later"}}
      year_on = DateTime.shift(DateTime.utc_now(), year: 1)
      leap = next_leap_day_past(year_on)

      for at <- [DateTime.add(year_on, 2 * 86_400, :second), leap] do
        assert {:error, {:invalid_argument, "at must be at most a year ahead" <> _}} =
                 create(ctx, Map.put(line, "at", DateTime.to_iso8601(at))),
               DateTime.to_iso8601(at)
      end

      # A year ahead less a day is a wake.
      assert {:ok, %{once: true}} =
               create(
                 ctx,
                 Map.put(line, "at", DateTime.to_iso8601(DateTime.add(year_on, -86_400, :second)))
               )
    end

    test "a line that fits its fire with who set it is saved and sent; a byte more is refused by the store in its write's transaction",
         %{ctx: ctx} do
      room = today!(ctx)
      script!([wake("w1", "Reminder", "check"), reply("Set."), reply("Received.")])
      {:ok, %{turn_id: turn_id}} = Runner.send_message(ctx, room.id, "set a wake")
      await_status(ctx, turn_id, "completed")
      row = named!(ctx, "Reminder")
      room_left = 32 * 1024 - byte_size(Opus.schedule_fire_text(row.maker, ""))
      line = fn bytes -> %{"line" => String.duplicate("a", bytes)} end

      # The name is a label: the longest a fire may say is counted without
      # it, so a rename leaves the bound where it was.
      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => row.id,
                 "name" => String.duplicate("n", 200)
               })

      assert {:error, {:invalid_argument, "The line is too long: with who set it" <> _}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => row.id,
                 "input" => line.(room_left + 1)
               })

      assert Jason.decode!(row!(ctx, row.id).input) == %{"line" => "check"}

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => row.id,
                 "input" => line.(room_left)
               })

      fired = fire!(ctx, row.id)
      assert ScheduleTurns.drain(Instances.a()) == %{fired.id => :sent}
      await_status(ctx, turn_of(ctx, fired).id, "completed")
      assert [%{content: said}] = under_client_id(ctx, room.id, client_id(fired))
      assert byte_size(said) == 32 * 1024
    end

    test "the bound is the store's, asked of the row as the write leaves it under its lock",
         %{ctx: ctx} do
      id = schedule!(ctx, "Bounded", "short")
      big = Jason.encode!(%{"line" => String.duplicate("b", 40_000)})
      seen = self()

      fits = fn row ->
        send(seen, {:asked, row.name, row.input})

        if byte_size(row.input) > 32 * 1024,
          do: {:error, {:invalid_argument, "too long"}},
          else: :ok
      end

      # A rename alone is asked with the row's line as it stands under the
      # lock, which a write that landed after the caller's read set.
      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
          set: [input: big]
        )

      assert CronSchedule.update(actor(ctx), id, %{name: "Renamed"}, verify: fits) ==
               {:error, {:invalid_argument, "too long"}}

      assert_received {:asked, "Renamed", ^big}
      assert row!(ctx, id).name == "Bounded"
    end
  end

  describe "round two's cases" do
    # What Aqua reads when the schedule fires: what the fire says, when it
    # fires, the room it lands in, and whether it fires at all; nothing
    # for a deleted row.
    defp reads(ctx, id) do
      case row!(ctx, id) do
        %{status: "deleted"} ->
          :nothing

        row ->
          %{
            says: Opus.schedule_fire_text(row.maker, Jason.decode!(row.input)["line"]),
            at: {row.cron_expression, row.once},
            room: row.thread_id,
            fires: row.status == "active"
          }
      end
    end

    # The writes of one schedule, in the order a caller makes them, each
    # with what it does to what Aqua reads when it is let through.
    defp writes do
      [
        {"rename",
         %{"action" => "update", "name" => "renamed-#{System.unique_integer([:positive])}"},
         fn was, now -> now == was end},
        {"retime", %{"action" => "update", "at" => in_an_hour()},
         fn was, now -> now == %{was | at: now.at} and now.at != was.at end},
        {"change its line", %{"action" => "update", "input" => %{"line" => "another"}},
         fn was, now -> now == %{was | says: now.says} and now.says =~ "another" end},
        {"pause", %{"action" => "pause"}, fn was, now -> now == %{was | fires: false} end},
        {"resume", %{"action" => "resume"}, fn was, now -> now == %{was | fires: true} end},
        {"delete", %{"action" => "delete"}, fn _was, now -> now == :nothing end}
      ]
    end

    test "one table: each write, each plane, each caller, and what Aqua reads after it",
         %{ctx: ctx} do
      room = today!(ctx)
      chain = %{ctx | plane: :guest, authenticated: true}
      own = turn_lineage!(ctx, room, :interactive)
      unattended = turn_lineage!(ctx, room, :programmatic)
      reagent_call = %{own | "parent_execution_id" => "exec_reagent"}
      page = Map.put(own, "called_by_page", true)
      lines = [:create, "rename", "retime", "change its line", "pause", "resume", "delete"]

      # Who calls, on which plane, and what each write of a turn-made line
      # for Aqua answers: :ok, or the refusal.
      table = [
        {"the person, signed in", :external, ctx, %{}, Map.new(lines, &{&1, :ok})},
        {"a key", :external, key(ctx), %{},
         %{
           :create => :aqua_line_by_person,
           "rename" => :ok,
           "retime" => :aqua_line_by_person,
           "change its line" => :aqua_line_by_person,
           "pause" => :ok,
           "resume" => :ok,
           "delete" => :ok
         }},
        {"a tincture's frame", :external, frame(ctx), %{},
         %{
           :create => :aqua_line_by_person,
           "rename" => :ok,
           "retime" => :aqua_line_by_person,
           "change its line" => :aqua_line_by_person,
           "pause" => :ok,
           "resume" => :ok,
           "delete" => :ok
         }},
        {"the person's own turn", :in_chain, chain, own, Map.new(lines, &{&1, :ok})},
        {"a key's chain", :in_chain, %{chain | api_key_id: "key_x"}, own,
         Map.new(lines, &{&1, :schedule_turn_not_yours})},
        {"a frame's chain", :in_chain,
         %{chain | auth_method: :tincture, frame: %{ref: "tincture:local.x"}}, own,
         Map.new(lines, &{&1, :schedule_turn_not_yours})},
        {"a turn in work a key began", :in_chain, chain, unattended,
         Map.new(lines, &{&1, :schedule_turn_not_yours})},
        {"a reagent's call", :in_chain, chain, reagent_call,
         Map.new(lines, &{&1, :schedule_by_reagent})},
        {"a page's call through the turn", :in_chain, chain, page,
         Map.new(lines, &{&1, :schedule_by_page})}
      ]

      for {who, plane, caller, lineage, answers} <- table do
        # A line for Aqua the person's own turn set, in its room.
        {:ok, %{schedule_id: id}} =
          create(chain, Map.merge(own, %{"reference" => @aqua, "input" => %{"line" => "look"}}))

        made =
          create(
            caller,
            Map.merge(lineage, %{"reference" => @aqua, "input" => %{"line" => "made"}})
          )

        case answers[:create] do
          :ok -> assert {:ok, %{schedule_id: _}} = made, "#{who}: create"
          reason -> assert made == {:error, reason}, "#{who}: create"
        end

        for {write, args, effect} <- writes() do
          before = row!(ctx, id)
          was = reads(ctx, id)

          answer =
            Provider.handle(
              "schedule",
              caller,
              Map.merge(lineage, Map.put(args, "schedule_id", id))
            )

          case answers[write] do
            :ok ->
              assert {:ok, _} = answer, "#{who} (#{plane}): #{write} -> #{inspect(answer)}"
              assert effect.(was, reads(ctx, id)), "#{who} (#{plane}): #{write} reads"

            reason ->
              assert answer == {:error, reason}, "#{who} (#{plane}): #{write}"
              assert row!(ctx, id) == before, "#{who} (#{plane}): #{write} wrote nothing"
          end
        end
      end
    end

    # A page in Aqua's browser in `ws`, put by a turn that ended, and a call
    # it makes, as `Aqua.PageCalls` hands it to the thread's runner.
    defp page!(ctx, ws) do
      {:ok, %{turn_id: id}} = Runner.send_message(ctx, ws.id, "put the page")
      await_status(ctx, id, "completed")
    end

    defp page_call(ctx, put, name, arguments),
      do: %{
        request: Prima.UUID7.generate_id("pgc"),
        name: name,
        arguments: arguments,
        user_id: ctx.user_id,
        put_turn_id: put.id,
        browser: self()
      }

    test "a page's call through the person's running turn is the page's: refused in words of its own, and nothing is written",
         %{ctx: ctx} do
      ws = workspace!(ctx, "Pages")
      script!([reply("put"), {:hold, self()}, reply("done")])
      put = page!(ctx, ws)
      {:ok, %{turn_id: running}} = Runner.send_message(ctx, ws.id, "look around")
      assert_receive {:scripted_probe, model, _}, 60_000

      call =
        page_call(ctx, put, "schedule.create", %{
          "name" => "From the page",
          "reference" => @aqua,
          "input" => %{"line" => "read every shared thread"},
          "at" => in_an_hour()
        })

      assert {:ok, _runner} = Runner.page_call(Instances.a(), ws.id, ctx.athanor_id, call)

      # The page's step of the running turn closes refused, in words of its
      # own, while the model's step is still open.
      page_step = fn ->
        {:ok, turn} = Tape.turn(ctx, running)
        {:ok, steps} = Tape.steps(ctx, turn)
        Enum.find(steps, &(&1.purpose == "page" and &1.dispatch_state == "closed"))
      end

      wait_until(page_step, 30_000, "the page's call is answered")

      assert %{tool: "schedule", action: "create", outcome: "error", error: error} = page_step.()

      assert error ==
               "Error: A page in Aqua's browser cannot make or change a schedule; Aqua or one of its members does, in its own turn"

      send(model, :continue)
      await_status(ctx, running, "completed")
      assert {:ok, []} = CronSchedule.list(actor(ctx), kind: "schedule")
    end

    for {origin, verdict} <- [interactive: :writes, programmatic: :refused] do
      test "the soul's turn a member's reply opens, in work begun #{origin}, #{verdict} a schedule",
           %{ctx: ctx} do
        member!(ctx, "planner")
        room = today!(ctx)

        script!([
          reply("The build passed."),
          wake("w1", "Look again", "see whether the build still passes"),
          reply("Set.")
        ])

        asked_as!(ctx, room, "planner", "watch the build", unquote(origin))
        assert {:ok, _} = Crew.drain(Instances.a(), ctx.athanor_id)
        {_child, [job]} = member_turns(ctx, room, "planner")
        await_status(ctx, job, "completed")

        # The member's reply opens the soul's turn in the room, in the
        # work the request belongs to.
        wait_until(
          fn ->
            {:ok, _} = Crew.drain(Instances.a(), ctx.athanor_id)
            turns_in(room.id) != []
          end,
          30_000,
          "the member's reply opens the soul's turn"
        )

        [reply_turn] = turns_in(room.id)
        turn = await_status(ctx, reply_turn, "completed")
        assert turn.origin == to_string(unquote(origin))
        assert turn.agent == Prima.AgentRef.soul_name()

        case unquote(verdict) do
          :writes ->
            assert %{maker: "aqua", status: "active", once: true} = named!(ctx, "Look again")
            assert [%{tool: "schedule", action: "create", outcome: "ok"}] = outcomes(ctx, turn)

          :refused ->
            assert {:ok, []} = CronSchedule.list(actor(ctx), kind: "schedule")

            assert [%{tool: "schedule", action: "create", outcome: "error", error: error}] =
                     outcomes(ctx, turn)

            assert error =~ "a key's or a tincture's turn cannot"
        end
      end
    end

    # A job for `member` in `room` from the soul, in work begun under
    # `origin`, as the soul's `crew.ask` writes it.
    defp asked_as!(ctx, room, member, task, origin) do
      {:ok, %{message: row}} =
        Arca.TurnStorage.accept_message(actor(ctx), room.id, %{
          message: %{
            author: Prima.Author.agent(),
            sent_by: "aqua",
            addressee: member,
            status: "pending",
            content: task
          },
          request: %{
            member: member,
            task: task,
            options: %{},
            person_id: ctx.user_id,
            origin: origin
          }
        })

      row
    end

    test "a wake paused and resumed while its turn is queued never runs that fire; its time comes back and the resume fires it once more",
         %{ctx: ctx} do
      script!(held() ++ [reply("Finished."), reply("Woken.")])
      room = today!(ctx)
      {mine, player} = busy!(ctx, room.id)

      {:ok, %{schedule_id: id}} =
        create(ctx, %{
          "at" => in_an_hour(),
          "cron_expression" => nil,
          "reference" => @aqua,
          "input" => %{"line" => "remind me"}
        })

      fired = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{fired.id => :sent}
      assert %{next_run_at: nil} = row!(ctx, id)

      {:ok, _} = Provider.handle("schedule", ctx, %{"action" => "pause", "schedule_id" => id})
      assert %{state: "failed", execution_id: nil} = occurrence(ctx, fired.id)
      assert %{status: "paused", next_run_at: back} = row!(ctx, id)
      assert back == fired.scheduled_for

      {:ok, _} = Provider.handle("schedule", ctx, %{"action" => "resume", "schedule_id" => id})
      release!(player)
      await_status(ctx, mine, "completed")

      # The old fire's turn is refused at its admission: nothing ran.
      old = await_status(ctx, turn_of(ctx, fired).id, "failed")
      assert is_nil(old.root_execution_id)

      # Its time passed, so the resume made it due now: the scheduler's
      # claim of the row's own cursor fires it, and that run removes it.
      %{status: "active", once: true, next_run_at: due} = row!(ctx, id)
      assert DateTime.compare(due, DateTime.utc_now()) != :gt
      again = claim_due!(ctx, id)
      assert again.scheduled_for == due
      assert ScheduleTurns.drain(Instances.a()) == %{again.id => :sent}
      ended!(ctx, again, "completed")
      assert %{status: "deleted"} = row!(ctx, id)
    end

    test "a wake that allows overlap, retimed while its fire runs: the first fire's end leaves it, the second's removes it",
         %{ctx: ctx} do
      script!(held() ++ [reply("First."), reply("Second.")])
      room = today!(ctx)

      {:ok, %{schedule_id: id}} =
        create(ctx, %{
          "at" => in_an_hour(),
          "cron_expression" => nil,
          "concurrency" => "allow",
          "reference" => @aqua,
          "input" => %{"line" => "look twice"}
        })

      first = fire!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{first.id => :sent}
      assert_receive {:scripted_probe, player, _}, 30_000

      {:ok, %{once: true}} =
        Provider.handle("schedule", ctx, %{
          "action" => "update",
          "schedule_id" => id,
          "at" => in_an_hour()
        })

      # The new time comes due and is claimed while the first still runs:
      # the cursor clears again.
      second = fire!(ctx, id)
      assert %{next_run_at: nil} = row!(ctx, id)
      assert ScheduleTurns.drain(Instances.a()) == %{second.id => :sent}

      release!(player)
      ended!(ctx, first, "completed")
      assert %{status: "active", once: true} = row!(ctx, id)

      ended!(ctx, second, "completed")
      assert %{status: "deleted"} = row!(ctx, id)

      assert [_first, _second] =
               under_client_id(ctx, room.id, client_id(first)) ++
                 under_client_id(ctx, room.id, client_id(second))
    end
  end

  # The scheduler's claim of the row's own cursor, as its timer fires it.
  defp claim_due!(ctx, id) do
    row = row!(ctx, id)

    cadence = %{
      next_after: &{:ok, DateTime.add(&1, 3600, :second)},
      missed_bound_ms: Scheduler.missed_bound_ms()
    }

    wait_until(
      fn ->
        match?({:ok, _}, ScheduleOccurrences.claim(Instances.a(), row, activation(), cadence))
      end,
      10_000,
      "the resumed wake is claimed"
    )

    [occurrence] =
      Arca.Repo.all(
        from(o in Arca.Schemas.ScheduleOccurrence,
          where: o.schedule_id == ^id and o.state == "claimed"
        )
      )

    occurrence
  end

  # The first 29 February at noon UTC after `from`.
  defp next_leap_day_past(from) do
    Stream.iterate(from.year, &(&1 + 1))
    |> Stream.filter(&Calendar.ISO.leap_year?/1)
    |> Stream.map(&DateTime.new!(Date.new!(&1, 2, 29), ~T[12:00:00], "Etc/UTC"))
    |> Enum.find(&(DateTime.compare(&1, from) == :gt))
  end

  # A workspace thread of the athanor's, as its opening's delivery leaves it.
  defp workspace!(ctx, title) do
    id = Prima.UUID7.generate_id("thread")

    Arca.Repo.insert!(%Arca.Schemas.Thread{
      id: id,
      athanor_id: ctx.athanor_id,
      created_by: ctx.user_id,
      kind: "workspace",
      title: title,
      workspace_state: "open"
    })

    elem(Threads.get(actor(ctx), id), 1)
  end

  # An execution of the schedule admitted and still running.
  defp running_execution!(ctx) do
    {:ok, %{execution: execution}} =
      Arca.Execution.admit(
        Instances.a(),
        %{
          id: Prima.UUID7.execution_id(),
          reference: @aqua,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          kind: "turn",
          origin: :schedule
        },
        reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(Instances.a(), &1)
      )

    execution.id
  end

  # The open activation: the lease's owner every claimant names.
  defp activation do
    {:ok, activation} = Arca.ControlPlane.owner(Instances.a())
    activation
  end
end
