# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.NewsTest do
  @moduledoc """
  What a schedule that wakes its thread does with its reagent's answer:
  news waits on the schedule from the end of the run that found it, whoever
  writes that end, and no news, the news last told, another schedule's
  answer and a failed run leave none.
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

    test "leaves what differs from the last text told waiting, and wakes its sender for that alone",
         %{ctx: ctx} do
      row = schedule!(ctx)
      :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.schedule_turns())

      looks = [
        {nil, {nil, nil}},
        {"red on main", {"red on main", nil}},
        {"red on main", {nil, "red on main"}},
        {nil, {nil, "red on main"}},
        {"green on main", {"green on main", "red on main"}}
      ]

      script!(for {news, _left} <- looks, do: {:output, %{"ok" => %{"news" => news}}})

      # Each run under a scheduler of its own, as after a restart.
      for {_news, {waiting, _told} = left} <- looks do
        %{state: "completed"} = fire!(ctx, row)
        assert news(ctx, row) == left

        if waiting do
          assert_received %Cyfr.Bus.ScheduleTurnDue{}
          tell!(ctx, row, waiting)
        end

        refute_received %Cyfr.Bus.ScheduleTurnDue{}
      end
    end

    test "whose reagent answers an error failed, said in its words, and tells nothing", %{
      ctx: ctx
    } do
      row = schedule!(ctx)
      script!([{:output, %{"err" => "GitHub said no"}}])

      assert %{state: "failed"} = fire!(ctx, row)
      assert news(ctx, row) == {nil, nil}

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

        assert news(ctx, row) == {nil, nil}, name
        stop_supervised!(ScriptedWorker)
      end
    end

    # The run ended and its answer was kept; the server died before the
    # occurrence was ended, and the next one ends it.
    test "ends alike, and is said to have, when its server died before writing the end",
         %{ctx: ctx} do
      hear_ends!()

      for {name, answer, state, change} <- [
            {"news", %{"ok" => %{"news" => "red on main"}}, "completed", nil},
            {"quiet", %{"ok" => %{"news" => nil}}, "completed", nil},
            {"error", %{"err" => "GitHub said no"}, "failed", nil},
            {"moved", %{"ok" => %{"news" => "red on main"}}, "completed", call(%{"n" => 1})}
          ] do
        row = schedule!(ctx, %{name: name})
        script!([{:probe, self()}, {:output, answer}])

        occurrence =
          fire!(ctx, row, fn ->
            assert_receive {:scripted_probe, player, _execution}, 10_000

            if change,
              do:
                {:ok, _} =
                  CronSchedule.update(actor(ctx), row.id, %{input: change}, by_person: true)

            send(player, :continue)
          end)

        assert occurrence.state == state
        said = {String.to_existing_atom(state), occurrence.id, occurrence.execution_id}
        assert ends_said() == [said]
        ended = summary(ctx, row)
        crashed!(row, occurrence)

        for _restart <- 1..2 do
          start_supervised!(Scheduler)
          wait_until(fn -> occurrence(ctx, occurrence.id).state != "started" end, 15_000)
          stop_supervised!(Scheduler)
        end

        assert {name, occurrence(ctx, occurrence.id).state} == {name, state}
        assert {name, summary(ctx, row)} == {name, ended}
        # Said as the end it stands in for was, and by one restart alone.
        assert {name, ends_said()} == {name, [said]}
        stop_supervised!(ScriptedWorker)
      end
    end

    test "waits for the next recovery while its answer cannot be read, and is unknown once it is gone",
         %{ctx: ctx} do
      row = schedule!(ctx)
      script!([{:output, %{"ok" => %{"news" => "red on main"}}}])
      occurrence = fire!(ctx, row)
      crashed!(row, occurrence)
      Process.register(self(), __MODULE__.Offline)
      Prima.Test.Env.put_app_env(:arca, :execution_payload_store, __MODULE__.Offline)

      start_supervised!(Scheduler)
      assert_receive :answer_asked, 15_000
      :sys.get_state(Scheduler)
      stop_supervised!(Scheduler)
      assert %{state: "started"} = occurrence(ctx, occurrence.id)
      assert %{run_count: 0} = summary(ctx, row)

      # Reached again.
      Process.unregister(__MODULE__.Offline)
      start_supervised!(Scheduler)
      wait_until(fn -> occurrence(ctx, occurrence.id).state == "completed" end, 15_000)
      stop_supervised!(Scheduler)
      assert news(ctx, row) == {"red on main", nil}

      crashed!(row, occurrence)
      {:ok, _held} = Arca.ExecutionPayloads.release(actor(ctx), [occurrence.execution_id])
      start_supervised!(Scheduler)
      wait_until(fn -> occurrence(ctx, occurrence.id).state == "uncertain" end, 15_000)
      stop_supervised!(Scheduler)
      assert news(ctx, row) == {nil, nil}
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
    assert news(ctx, row) == {nil, nil}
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

  # What `:completed` and `:failed` said of runs' ends since last asked.
  defp ends_said do
    receive do
      {:end_said, said} -> [said | ends_said()]
    after
      0 -> []
    end
  end

  defp hear_ends! do
    id = {__MODULE__, make_ref()}
    events = for end_said <- [:completed, :failed], do: [:cyfr, :schedules, end_said]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.heard/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def heard([_, _, said], _measured, meta, test),
    do: send(test, {:end_said, {said, meta.occurrence_id, meta.execution_id}})

  # What waits to be told, and what was told last.
  defp news(ctx, row) do
    {:ok, now} = CronSchedule.get(actor(ctx), row.id)
    {now.news, now.last_news}
  end

  # As the acceptance of the message that tells `text` holds it.
  defp tell!(ctx, row, text) do
    {:ok, :ok} =
      Arca.Repo.transaction(fn ->
        CronSchedule.told!(actor(ctx), %{schedule_id: row.id, text: text})
      end)
  end

  defp summary(ctx, row) do
    {:ok, now} = CronSchedule.get(actor(ctx), row.id)
    Map.take(now, [:run_count, :error_count, :last_error, :last_execution_id, :news])
  end

  # As a crash before the end's transaction left both rows: the run's row
  # and its answer kept, its occurrence open under a server that is gone.
  defp crashed!(row, occurrence) do
    {1, _} =
      Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^row.id),
        set: [
          news: nil,
          last_news: nil,
          run_count: 0,
          error_count: 0,
          last_error: nil,
          last_execution_id: nil
        ]
      )

    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^occurrence.id),
        set: [state: "started", claimed_by: "gone", ended_at: nil]
      )
  end

  # The payload store, not reached while a case holds this name, which hears
  # of each read.
  defmodule Offline do
    @behaviour Arca.ExecutionPayloads.Store

    alias Arca.ExecutionPayloads.Store.Overlay

    @impl true
    defdelegate put(actor, segments, bytes), to: Overlay

    @impl true
    def get(actor, segments) do
      if test = Process.whereis(__MODULE__) do
        send(test, :answer_asked)
        {:error, :offline}
      else
        Overlay.get(actor, segments)
      end
    end

    @impl true
    defdelegate delete(actor, segments), to: Overlay
  end
end
