# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.AnswerTest do
  @moduledoc """
  What the end of a schedule's run leaves waiting for whoever set the
  schedule: its answer, an error or why it gave none, whoever writes that
  end, and nothing for an empty answer, a repeat, or a schedule changed or
  deleted meanwhile.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Cyfr.Test.ScriptedWorker
  alias Opus.Schedules.{Answer, Scheduler}

  @watch "r:local.watch"
  @pinned "r:local.watch:1.0.0"

  test "no answer is null, a blank text or a result's ok of either; anything else is one" do
    for nothing <- [nil, "", " \n", %{"ok" => nil}, %{"ok" => " "}],
        do: assert(Answer.none?(nothing), inspect(nothing))

    for answer <- ["red", 0, false, [], %{}, %{"ok" => []}, %{"err" => nil}, %{"news" => nil}],
        do: refute(Answer.none?(answer), inspect(answer))
  end

  test "an answer reads as its text, anything else as its JSON, an error as its own sentence" do
    assert Answer.text({:answer, "red\non main"}) == "red\non main"
    assert Answer.text({:answer, %{"count" => 2}}) == ~s({\n  "count": 2\n})

    for error <- [
          "GitHub said no",
          %{"message" => "GitHub said no", "code" => 403},
          %{"refused" => "GitHub said no"},
          %{"refused" => %{"message" => "GitHub said no"}}
        ],
        do: assert(Answer.text({:error_answer, error}) == "GitHub said no")

    for none <- [nil, "  \n", %{"refused" => " "}],
        do: assert(Answer.text({:error_answer, none}) == "It gave no reason.")

    assert Answer.text({:error_answer, %{"message" => "", "code" => 403}}) =~ "403"
  end

  describe "a run's end" do
    setup tags do
      stage!(tags)
    end

    test "leaves what was not last handed over, for whoever set the schedule alone", %{ctx: ctx} do
      runs = [
        {nil, nil},
        {"red", {:answer, "red"}},
        {"red", nil},
        {%{"ok" => nil}, nil},
        {%{"ok" => %{"branch" => "main"}}, {:answer, %{"branch" => "main"}}},
        {%{"err" => "GitHub said no"}, {:error_answer, "GitHub said no"}},
        {%{"err" => "GitHub said no"}, nil},
        {"red", {:answer, "red"}}
      ]

      for for_whom <- [:person, :agent] do
        row = schedule!(ctx, for_whom, %{name: "#{for_whom}"})
        script!(for {answer, _left} <- runs, do: {:output, answer})

        # Each run under a scheduler of its own, as after a restart.
        for {answer, left} <- runs do
          # An error is an answer: the run completed.
          assert %{state: "completed"} = fire!(ctx, row)
          assert {answer, waits(ctx, row)} == {answer, left && {for_whom, left}}
          if left, do: hand!(ctx, row)
        end

        assert %{run_count: 8, error_count: 0, last_error: nil} = summary(ctx, row)
        stop_supervised!(ScriptedWorker)
      end
    end

    test "wakes Aqua's sender for an agent's alone", %{ctx: ctx} do
      :ok = Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.schedule_turns())
      script!([{:output, "red"}, {:output, "red"}])
      fire!(ctx, schedule!(ctx, :person, %{name: "mine"}))
      refute_received %Cyfr.Bus.ScheduleTurnDue{}
      fire!(ctx, schedule!(ctx, :agent, %{name: "its"}))
      assert_received %Cyfr.Bus.ScheduleTurnDue{}
    end

    test "that gave no answer leaves the sentence its schedule keeps", %{ctx: ctx} do
      for for_whom <- [:person, :agent] do
        ran = schedule!(ctx, for_whom, %{name: "ran-#{for_whom}"})
        script!([{:error, "the upstream closed the connection"}])
        assert %{state: "failed", execution_id: run} = fire!(ctx, ran)
        assert is_binary(run)
        %{last_error: said} = summary(ctx, ran)
        assert said =~ "Last run failed: "
        assert waits(ctx, ran) == {for_whom, {:failed, said}}
        stop_supervised!(ScriptedWorker)

        absent = %{reference: "r:local.absent:1.0.0", resolved_reference: "r:local.absent:1.0.0"}
        never = schedule!(ctx, for_whom, Map.put(absent, :name, "never-#{for_whom}"))
        assert %{state: "failed", execution_id: nil} = fire!(ctx, never)
        %{last_error: said} = summary(ctx, never)
        assert said =~ "Last run did not start: "
        assert waits(ctx, never) == {for_whom, {:failed, said}}
      end
    end

    test "leaves nothing of a schedule deleted, quieted or given another call while it ran",
         %{ctx: ctx} do
      actor = actor(ctx)

      for {name, change} <- [
            {"deleted", &CronSchedule.soft_delete(actor, &1)},
            {"moved", &CronSchedule.update(actor, &1, %{input: call(%{"n" => 1})})},
            {"quieted", &CronSchedule.update(actor, &1, %{quiet: true})}
          ] do
        row = schedule!(ctx, :person, %{name: name})
        script!([{:probe, self()}, {:output, "red"}])

        fire!(ctx, row, fn ->
          assert_receive {:scripted_probe, player, _execution}, 10_000
          {:ok, _} = change.(row.id)
          send(player, :continue)
        end)

        assert waits(ctx, row) == nil, name
        stop_supervised!(ScriptedWorker)
      end
    end

    test "of a fire that never started is not told of the call the schedule was given meanwhile",
         %{ctx: ctx} do
      absent = %{reference: "r:local.absent:1.0.0", resolved_reference: "r:local.absent:1.0.0"}
      row = schedule!(ctx, :person, absent)
      test = self()
      id = {__MODULE__, make_ref()}

      hold = fn _event, _measured, %{schedule_id: fired}, _config ->
        if fired == row.id do
          send(test, {:fired, self()})
          receive do: (:go_on -> :ok)
        end
      end

      :ok = :telemetry.attach(id, [:cyfr, :schedules, :fired], hold, nil)
      on_exit(fn -> :telemetry.detach(id) end)

      assert %{state: "failed", execution_id: nil} =
               fire!(ctx, row, fn ->
                 assert_receive {:fired, run}, 10_000
                 now = %{reference: @pinned, resolved_reference: @pinned}
                 {:ok, _} = CronSchedule.update(actor(ctx), row.id, now)
                 send(run, :go_on)
               end)

      assert waits(ctx, row) == nil
      assert %{error_count: 1, last_error: "Last run did not start: " <> _} = summary(ctx, row)
    end

    # Two runs overlap, and the first to finish is the last to be written.
    test "written after that of a run that finished later takes no place of its, and is counted",
         %{ctx: ctx} do
      red = {:person, {:answer, "red"}}
      green = {:person, {:answer, "green"}}

      for {later, handed?, left} <- [
            {{:output, "green"}, false, green},
            {{:output, "green"}, true, nil},
            # One that said nothing has no place to lose.
            {{:output, nil}, false, red}
          ] do
        row = schedule!(ctx, :person, %{name: "allow-#{handed?}-#{inspect(left)}"})
        script!([{:output, "red"}, later])
        first = fire!(ctx, row)
        last = fire!(ctx, row)
        if handed?, do: hand!(ctx, row)
        left_open!(first)

        {1, _} =
          Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^row.id),
            set: [run_count: 1]
          )

        start_supervised!(Scheduler)
        wait_until(fn -> occurrence(ctx, first.id).state == "completed" end, 15_000)
        stop_supervised!(Scheduler)
        assert waits(ctx, row) == left
        assert %{run_count: 2, last_execution_id: run} = summary(ctx, row)
        assert run == last.execution_id
        stop_supervised!(ScriptedWorker)
      end
    end

    test "gives way to a run that says the same once its own answer is no longer kept",
         %{ctx: ctx} do
      row = schedule!(ctx, :person)
      script!(List.duplicate({:output, "red"}, 4))
      first = fire!(ctx, row)
      fire!(ctx, row)
      assert [{:person, %{id: id}}] = waiting(ctx, row)
      assert id == first.id

      {:ok, []} = Arca.ExecutionPayloads.release(actor(ctx), [first.execution_id])
      assert waits(ctx, row) == {:person, :gone}
      again = fire!(ctx, row)
      assert waits(ctx, row) == {:person, {:answer, "red"}}

      # Handed over, it is told no more, kept or not.
      hand!(ctx, row)
      {:ok, []} = Arca.ExecutionPayloads.release(actor(ctx), [again.execution_id])
      fire!(ctx, row)
      assert waits(ctx, row) == nil
    end

    # The run ended and its answer was kept; the server died before the
    # occurrence was ended, and the next one ends it.
    test "is alike, and is said to have come, when its server died before writing it",
         %{ctx: ctx} do
      hear_ends!()

      for {name, answer, left, change} <- [
            {"answer", "red", {:answer, "red"}, nil},
            {"nothing", %{"ok" => nil}, nil, nil},
            {"error", %{"err" => "GitHub said no"}, {:error_answer, "GitHub said no"}, nil},
            {"moved", "red", nil, call(%{"n" => 1})}
          ] do
        row = schedule!(ctx, :person, %{name: name})
        script!([{:probe, self()}, {:output, answer}])

        occurrence =
          fire!(ctx, row, fn ->
            assert_receive {:scripted_probe, player, _execution}, 10_000
            if change, do: {:ok, _} = CronSchedule.update(actor(ctx), row.id, %{input: change})
            send(player, :continue)
          end)

        said = {:completed, occurrence.id, occurrence.execution_id}
        left = left && {:person, left}
        assert {name, occurrence.state, waits(ctx, row)} == {name, "completed", left}
        assert ends_said() == [said]
        ended = summary(ctx, row)
        crashed!(row, occurrence)
        assert waits(ctx, row) == nil

        for _restart <- 1..2 do
          start_supervised!(Scheduler)
          wait_until(fn -> occurrence(ctx, occurrence.id).state != "started" end, 15_000)
          stop_supervised!(Scheduler)
        end

        assert {name, occurrence(ctx, occurrence.id).state} == {name, "completed"}
        assert {name, waits(ctx, row), summary(ctx, row)} == {name, left, ended}
        # Said as the end it stands in for was, and by one restart alone.
        assert {name, ends_said()} == {name, [said]}
        stop_supervised!(ScriptedWorker)
      end
    end

    test "waits for the next recovery while its answer cannot be read, and leaves none once it is gone",
         %{ctx: ctx} do
      row = schedule!(ctx, :person)
      script!([{:output, "red"}])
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
      assert waits(ctx, row) == {:person, {:answer, "red"}}

      crashed!(row, occurrence)
      {:ok, _held} = Arca.ExecutionPayloads.release(actor(ctx), [occurrence.execution_id])
      start_supervised!(Scheduler)
      wait_until(fn -> occurrence(ctx, occurrence.id).state == "completed" end, 15_000)
      stop_supervised!(Scheduler)
      assert waits(ctx, row) == nil
    end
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
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "watch", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    %{ctx: ctx}
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp call(args), do: Jason.encode!(%{"function" => "api#run", "args" => args})
  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @watch, script: items})

  # A schedule the person set, or one an agent's turn did.
  defp schedule!(ctx, for_whom, attrs \\ %{}) do
    set_by =
      case for_whom do
        :person ->
          %{set_by: "person"}

        :agent ->
          %{
            set_by: "agent:aqua",
            maker: "reviewer",
            by_person: true,
            thread_id: "thread_work",
            beside: CronSchedule.beside(nil)
          }
      end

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
            next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
            cap: 1_000
          },
          Map.merge(set_by, attrs)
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

  # Whom the schedule's end waits for, and what it came to.
  defp waits(ctx, row) do
    case waiting(ctx, row) do
      [] ->
        nil

      [{for_whom, ended}] ->
        {:ok, came_to} = Answer.of(actor(ctx), ended)
        {for_whom, came_to}
    end
  end

  defp waiting(ctx, row) do
    {:ok, persons} =
      ScheduleOccurrences.waiting_for_person(actor(ctx), ctx.user_id, schedule_id: row.id)

    {:ok, agents} = ScheduleOccurrences.waiting_for_agents(ctx.instance)

    for(
      {for_whom, rows} <- [person: persons, agent: agents],
      ended <- rows,
      do: {for_whom, ended}
    )
    |> Enum.filter(fn {_for_whom, ended} -> ended.schedule_id == row.id end)
  end

  # As whoever it waits for takes it.
  defp hand!(ctx, row) do
    [{_for_whom, ended}] = waiting(ctx, row)

    {:ok, :ok} =
      Arca.Repo.transaction(fn -> ScheduleOccurrences.handed!(actor(ctx), ended.id) end)
  end

  defp summary(ctx, row) do
    {:ok, now} = CronSchedule.get(actor(ctx), row.id)
    Map.take(now, [:run_count, :error_count, :last_error, :last_execution_id])
  end

  # As a crash before the end's transaction left both rows: the run's row
  # and its answer kept, its occurrence open under a server that is gone.
  defp crashed!(row, occurrence) do
    {1, _} =
      Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^row.id),
        set: [
          run_count: 0,
          error_count: 0,
          last_error: nil,
          last_execution_id: nil
        ]
      )

    left_open!(occurrence)
  end

  defp left_open!(occurrence) do
    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^occurrence.id),
        set: [
          state: "started",
          claimed_by: "gone",
          ended_at: nil,
          handover: nil,
          answer_digest: nil,
          said: nil
        ]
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
