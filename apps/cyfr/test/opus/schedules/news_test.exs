# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.NewsTest do
  @moduledoc """
  What a schedule that wakes its thread does with its reagent's answer:
  news is recorded once for the thread, with the end of the run that found
  it, and no news, the same news again, another schedule's answer and a
  failed run record none.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Cyfr.Test.ScriptedWorker
  alias Opus.Schedules.{News, Scheduler}

  @watch "r:local.watch"
  @pinned "r:local.watch:1.0.0"

  describe "which function tells news" do
    test "one whose answer is a record with news as an optional text, plain or as a result's ok" do
      news = %{"name" => "news", "type" => %{"option" => "string"}}
      record = &%{"record" => %{"fields" => &1}}
      other = %{"name" => "count", "type" => "u32"}

      told = fn result ->
        News.told_by?([%{"name" => "api#look", "result" => result}], "api#look")
      end

      assert told.(record.([other, news]))
      assert told.(%{"result" => %{"ok" => record.([news]), "err" => "string"}})

      refute told.(record.([other]))
      refute told.(record.([%{news | "type" => "string"}]))
      refute told.(%{"result" => %{"ok" => "string", "err" => record.([news])}})
      refute told.(%{"option" => "string"})
      refute told.(nil)

      functions = [%{"name" => "api#look", "result" => record.([news])}]
      refute News.told_by?(functions, "api#other")
      refute News.told_by?(nil, "api#look")
    end

    test "the registry's own description of a reagent is read so", tags do
      %{ctx: ctx} = stage!(tags)
      {:ok, entry} = Compendium.inspect_entry(ctx, @pinned)
      assert News.told_by?(entry["functions"], "api#look")
    end
  end

  test "an answer says its news, nothing for null or a blank text, or its error's own sentence" do
    assert News.read(%{"news" => "red"}) == {:ok, "red"}
    assert News.read(%{"ok" => %{"news" => "red", "runs" => []}}) == {:ok, "red"}

    for nothing <- [%{"news" => nil}, %{"ok" => %{"news" => nil}}, %{"news" => " \n"}],
        do: assert(News.read(nothing) == {:ok, nil})

    assert {:ok, cut} = News.read(%{"news" => String.duplicate("é", 4_001)})
    assert cut == String.duplicate("é", 4_000)

    for error <- [
          "GitHub said no",
          %{"message" => "GitHub said no", "code" => 403},
          %{"refused" => "GitHub said no"},
          %{"refused" => %{"message" => "GitHub said no"}}
        ],
        do: assert(News.read(%{"err" => error}) == {:error, "GitHub said no"})

    assert News.read(%{"err" => nil}) == {:error, "the reagent answered an error"}
  end

  describe "a run of a schedule that wakes" do
    setup tags do
      stage!(tags)
    end

    test "records nothing without news, one record for news, none for the same again, one for other news",
         %{ctx: ctx} do
      row = schedule!(ctx)

      answers = [
        %{"news" => nil},
        %{"news" => "red on main"},
        %{"news" => "red on main"},
        %{"news" => nil},
        %{"news" => "red on main"},
        %{"news" => "green on main"}
      ]

      script!(Enum.map(answers, &{:output, %{"ok" => &1}}))
      :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.crew_deliveries())

      # Each run under a scheduler of its own, as after a restart.
      seen =
        for _answer <- answers do
          %{state: "completed"} = fire!(ctx, row)
          Enum.map(told(ctx), & &1["news"])
        end

      assert seen == [
               [],
               ["red on main"],
               ["red on main"],
               ["red on main"],
               ["red on main"],
               ["red on main", "green on main"]
             ]

      # Its delivery is woken after each end, to look.
      for _answer <- answers, do: assert_received(%Cyfr.Bus.CrewPending{})

      user = ctx.user_id
      id = row.id

      assert [
               %{
                 "schedule_id" => ^id,
                 "name" => "watch-main",
                 "once" => false,
                 "person_id" => ^user,
                 "maker" => "reviewer",
                 "thread_id" => "thread_work",
                 "beside" => "none",
                 "news" => "red on main"
               }
               | _
             ] = told(ctx)
    end

    test "whose reagent answers an error failed, said in its words, and tells nothing", %{
      ctx: ctx
    } do
      row = schedule!(ctx)
      script!([{:output, %{"err" => "GitHub said no"}}])

      assert %{state: "failed"} = fire!(ctx, row)
      assert told(ctx) == []

      assert {:ok, %{run_count: 0, error_count: 1, last_error: said}} =
               CronSchedule.get(actor(ctx), row.id)

      assert said =~ "GitHub said no"
    end

    test "deleted, or given another call, while the run went on tells nothing", %{ctx: ctx} do
      actor = actor(ctx)

      for {name, change} <- [
            {"deleted", &CronSchedule.soft_delete(actor, &1)},
            {"moved",
             &CronSchedule.update(actor, &1, %{input: call(%{"news" => "x"})}, by_person: true)},
            {"unwoken", &CronSchedule.update(actor, &1, %{wake: false}, by_person: true)}
          ] do
        row = schedule!(ctx, %{name: name})
        script!([{:probe, self()}, {:output, %{"ok" => %{"news" => "red"}}}])

        fire!(ctx, row, fn ->
          assert_receive {:scripted_probe, player, _execution}, 10_000
          {:ok, _} = change.(row.id)
          send(player, :continue)
        end)

        assert told(ctx) == [], name
        stop_supervised!(ScriptedWorker)
      end
    end

    # The run ended and its answer was kept; the server died before the
    # occurrence was ended.
    test "that ended as the server died is told by the next one, once", %{ctx: ctx} do
      row = schedule!(ctx)
      script!([{:output, %{"ok" => %{"news" => "red on main"}}}])
      %{execution_id: execution, id: id} = fire!(ctx, row)

      # As the crash left it: the run's row and answer kept, its occurrence
      # still open under a server that is gone, and nothing told.
      Arca.Repo.delete_all(Arca.Schemas.OutboxRecord)

      Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^row.id),
        set: [last_news: nil, run_count: 0]
      )

      Arca.Repo.update_all(from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^id),
        set: [state: "started", claimed_by: "gone", ended_at: nil]
      )

      for _restart <- 1..2 do
        start_supervised!(Scheduler)
        wait_until(fn -> occurrence(ctx, id).state == "uncertain" end, 15_000)
        stop_supervised!(Scheduler)
      end

      assert [%{"news" => "red on main"}] = told(ctx)
      assert occurrence(ctx, id).execution_id == execution
    end
  end

  test "any other schedule's error is still its answer, and its news wakes nobody", tags do
    %{ctx: ctx} = stage!(tags)
    row = schedule!(ctx, %{wake: false})

    script!([
      {:output, %{"err" => "GitHub said no"}},
      {:output, %{"ok" => %{"news" => "red on main"}}}
    ])

    assert %{state: "completed"} = fire!(ctx, row)
    assert %{state: "completed"} = fire!(ctx, row)
    assert told(ctx) == []
    assert {:ok, %{run_count: 2, error_count: 0}} = CronSchedule.get(actor(ctx), row.id)
  end

  # ---------------------------------------------------------------------------

  defp stage!(tags) do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:timeout]))
    Cyfr.Test.QuestionFixtures.isolate!()
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
    workers = ScriptedWorker.workers(@watch, Application.get_env(:cyfr, :locus_runtime_workers))
    Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, workers)
    {ctx, _person} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:watch),
        %{name: "watch", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:watch)
      )

    %{ctx: ctx}
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp call(args), do: Jason.encode!(%{"function" => "api#look", "args" => args})
  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @watch, script: items})

  defp schedule!(ctx, attrs \\ %{}) do
    {:ok, row} =
      CronSchedule.create(
        actor(ctx),
        Map.merge(
          %{
            user_id: ctx.user_id,
            name: "watch-main",
            cron_expression: Cyfr.Test.Cron.hourly_away(),
            reference: @pinned,
            resolved_reference: @pinned,
            input: call(%{}),
            wake: true,
            by_person: true,
            maker: "reviewer",
            thread_id: "thread_work",
            beside: CronSchedule.beside(nil),
            next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
            cap: 1_000
          },
          attrs
        )
      )

    row
  end

  # One run of the schedule under a scheduler started for it, `meanwhile`
  # called while it goes on; its occurrence once that ended.
  defp fire!(ctx, row, meanwhile \\ fn -> :ok end) do
    before = MapSet.new(occurrences(ctx, row), & &1.id)

    {1, _} =
      Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^row.id),
        set: [next_run_at: DateTime.add(DateTime.utc_now(), -5, :second)]
      )

    start_supervised!(Scheduler)
    meanwhile.()

    new = fn -> Enum.reject(occurrences(ctx, row), &(&1.id in before)) end
    wait_until(fn -> match?([%{state: s}] when s not in ~w(claimed started), new.()) end, 15_000)
    wait_until(fn -> :sys.get_state(Scheduler).tasks == %{} end)
    stop_supervised!(Scheduler)
    hd(new.())
  end

  defp occurrences(ctx, row) do
    {:ok, rows} = ScheduleOccurrences.list(actor(ctx), row.id, limit: 100)
    rows
  end

  defp occurrence(ctx, id) do
    {:ok, row} = ScheduleOccurrences.get(actor(ctx), id)
    row
  end

  # What was recorded for the thread to be woken with, oldest first.
  defp told(ctx) do
    from(r in Arca.Schemas.OutboxRecord,
      where: r.athanor_id == ^ctx.athanor_id and r.kind == "schedule_news",
      order_by: [asc: r.source_revision],
      select: r.snapshot
    )
    |> Arca.Repo.all()
    |> Enum.map(&Jason.decode!/1)
  end
end
