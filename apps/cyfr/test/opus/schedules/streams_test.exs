# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.StreamsTest do
  @moduledoc """
  The schedules' two canvas streams: `schedules.changes` is every live
  schedule first and then each row a committed write left, and
  `schedule_runs.changes` is the newest occurrences of schedules first and
  then each fire and failure. A feed's row and a feed's run reach neither.
  Every refresh item and live payload is checked as a canvas reads it:
  projected, passed through JSON and held to the declared shape.
  """

  # Takes a slot through `Arca.ControlPlane`, the suite's CYFR's cached
  # standing, for the ownership cases, and restores it.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Bus.{FeedRun, ScheduleRun, Schedules}
  alias Opus.Schedules.{Changes, Provider}
  alias Prima.Canvas.Shape
  alias Sanctum.Context

  @private_input "PRIVATE-INPUT-7d1c"
  @private_note "PRIVATE-NOTE-41aa"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_sched_streams_#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)
    prev_storage = Application.get_env(:arca, :test_storage)

    on_exit(fn ->
      if prev_storage,
        do: Application.put_env(:arca, :test_storage, prev_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    on_exit(fn -> File.rm_rf!(test_dir) end)
    Application.put_env(:arca, :test_storage, {:local, test_dir})

    ctx = Sanctum.TestContext.local()

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "test",
          version: "1.0.0"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    # An announcement is made by the write's own call, in its process,
    # before the call returns: the scheduler runs in no case here.
    actor = Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))
    {:ok, ctx: ctx, actor: actor}
  end

  describe "the declarations" do
    test "the provider declares exactly the two streams, each shaped, subjectless and refreshed" do
      assert Enum.map(Provider.streams(), & &1.name) == [
               "schedules.changes",
               "schedule_runs.changes"
             ]

      for stream <- Provider.streams() do
        assert Prima.Provider.Stream.valid?(stream), stream.name
        assert {stream.subject, stream.filter, stream.bind} == {nil, nil, nil}
        assert stream.deadline_bound == 86_400
        assert {:ok, stream.shape} == Shape.validate(stream.shape)
        assert Enum.sort(Map.keys(stream.shape["fields"])) == Enum.sort(stream.projection)
        assert Enum.sort(stream.shape["required"]) == Enum.sort(stream.projection)
        {module, function} = stream.refresh
        assert function_exported?(module, function, 2)
        assert {:ok, {Provider, ^stream}} = Sanctum.Catalog.lookup_stream(stream.name)
      end

      [schedules, runs] = Provider.streams()
      assert {schedules.topic, runs.topic} == {:schedules, :schedule_runs}

      assert schedules.projection ==
               ~w(kind schedule_id name reference cron_expression status next_run_at last_run_at run_count error_count revision at)

      assert {schedules.key, schedules.removal, schedules.reread, schedules.stale_after} ==
               {"schedule_id", "removed", [], 900}

      assert schedules.shape["fields"]["kind"]["values"] == ["changed", "removed"]

      assert runs.projection ==
               ~w(kind schedule_id occurrence_id execution_id scheduled_for reason revision at)

      assert {runs.key, runs.removal, runs.reread, runs.stale_after} ==
               {"occurrence_id", nil, [], 900}

      assert runs.shape["fields"]["kind"]["values"] == ["fired", "failed"]

      # A reason is a class and its cause, every cause listed with what it says.
      reason = runs.shape["fields"]["reason"]
      assert Map.keys(reason["fields"]) |> Enum.sort() == ["cause", "class"]
      assert Enum.sort(reason["required"]) == ["cause", "class"]

      assert reason["fields"]["cause"]["labels"] ==
               Map.new(ScheduleRun.causes(), fn {c, s} -> {Atom.to_string(c), s} end)
    end
  end

  describe "a write's announcement" do
    test "create, update, pause, resume and re-resolve each announce the row as it committed",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        call(ctx, Map.put(create_args("nightly"), "input", private_call()))

      assert %{"kind" => "changed", "name" => "nightly", "status" => "active", "run_count" => 0} =
               heard(id)

      {:ok, row} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id)

      {:ok, _} =
        call(ctx, %{
          "action" => "update",
          "schedule_id" => id,
          "name" => "nightlier",
          "definition" => Arca.CronSchedule.definition(row)
        })

      assert %{"name" => "nightlier"} = heard(id)

      {:ok, _} = call(ctx, %{"action" => "pause", "schedule_id" => id})
      # A paused schedule shows no next run, as the tool's answer says it.
      assert %{"status" => "paused", "next_run_at" => nil} = heard(id)

      {:ok, _} = call(ctx, %{"action" => "resume", "schedule_id" => id})
      assert %{"status" => "active", "next_run_at" => next} = heard(id)
      assert {:ok, _, 0} = DateTime.from_iso8601(next)

      {:ok, _} = call(ctx, %{"action" => "re_resolve", "schedule_id" => id})
      assert %{"name" => "nightlier", "reference" => "r:local.test:1.0.0"} = heard(id)
      refute_received %Schedules{}
    end

    test "a delete announces removed once, with the row as it was, and nothing after it",
         %{ctx: ctx, actor: actor} do
      {:ok, %{schedule_id: id}} = call(ctx, create_args("to-go"))
      heard(id)
      {:ok, _} = call(ctx, %{"action" => "pause", "schedule_id" => id})
      heard(id)

      {:ok, %{deleted: true}} = call(ctx, %{"action" => "delete", "schedule_id" => id})

      assert_receive %Schedules{kind: :removed, schedule_id: ^id} = removed
      assert %{"kind" => "removed", "status" => "paused", "name" => "to-go"} = read_as(removed)

      # A later announcement of the row, a run's end for one, reads it
      # deleted and says nothing.
      assert :ok = Changes.changed(actor, id)
      refute_received %Schedules{}
    end

    test "a write the store or the tool refuses announces nothing", %{ctx: ctx} do
      {:ok, %{schedule_id: id}} = call(ctx, create_args("kept"))
      heard(id)

      assert {:error, _} =
               call(ctx, Map.put(create_args("kept"), "cron_expression", "* * * * * *"))

      assert {:error, _} =
               call(ctx, %{"action" => "update", "schedule_id" => id, "cron_expression" => "nope"})

      assert {:error, _} = call(ctx, %{"action" => "pause", "schedule_id" => "sch_nobody"})

      Cyfr.Test.Settings.put("max_schedules_per_athanor", 1)
      assert {:error, "Schedule limit reached (1 per athanor)"} = call(ctx, create_args("over"))

      refute_received %Schedules{}
    end

    test "a feed's row is never announced", %{ctx: ctx, actor: actor} do
      {:ok, feed} = feed!(ctx, "btc")
      assert :ok = Changes.changed(actor, feed.id)
      refute_received %Schedules{}
    end

    test "no payload carries the row's input, metadata, pinned reference or maker",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        call(
          ctx,
          create_args("private")
          |> Map.put("input", private_call())
          |> Map.put("metadata", %{"note" => @private_note})
        )

      assert_receive %Schedules{schedule_id: ^id} = payload
      {:ok, [item]} = Provider.live_schedules(ctx, nil)

      for heard <- [payload, item] do
        text = inspect(heard)
        refute text =~ @private_input
        refute text =~ @private_note
        refute text =~ ctx.user_id
      end
    end
  end

  describe "the schedules' refresh" do
    test "is every live schedule, paused ones included, past any default bound, and no feed",
         %{ctx: ctx, actor: actor} do
      Cyfr.Test.Settings.put("max_schedules_per_athanor", 0)
      rows = for n <- 1..55, do: stored!(actor, "bulk-#{n}")

      paused = hd(rows)
      {:ok, _} = Arca.CronSchedule.update(actor, paused.id, %{status: "paused"})
      gone = List.last(rows)
      {:ok, _} = Arca.CronSchedule.soft_delete(actor, gone.id)
      {:ok, feed} = feed!(ctx, "eth")

      assert {:ok, items} = Provider.live_schedules(ctx, nil)
      wired = Enum.map(items, &read_as/1)

      assert length(wired) == 54
      assert Enum.all?(wired, &(&1["kind"] == "changed"))
      ids = Enum.map(wired, & &1["schedule_id"])
      assert paused.id in ids
      refute gone.id in ids
      refute feed.id in ids

      assert %{"status" => "paused", "next_run_at" => nil} =
               Enum.find(wired, &(&1["schedule_id"] == paused.id))

      assert {:error, :no_athanor} = Provider.live_schedules(%{ctx | athanor_id: nil}, nil)
      assert {:ok, []} = Provider.live_schedules(foreign(ctx), nil)
    end
  end

  describe "the schedule runs' refresh" do
    test "is the 20 newest occurrences of schedules, oldest first, a failed or uncertain one as failed",
         %{ctx: ctx, actor: actor} do
      schedule = stored!(actor, "runs")
      {:ok, feed} = feed!(ctx, "sol")

      states = ~w(claimed started completed failed uncertain)

      made =
        for n <- 1..25 do
          occurrence!(actor, schedule.id, minutes_ago(n), Enum.at(states, rem(n, 5)))
        end

      for n <- 1..3, do: occurrence!(actor, feed.id, DateTime.add(minutes_ago(0), n, :second))

      assert {:ok, items} = Provider.recent_runs(ctx, nil)
      wired = Enum.map(items, &read_as/1)

      newest_20 = made |> Enum.take(20) |> Enum.reverse()
      assert Enum.map(wired, & &1["occurrence_id"]) == Enum.map(newest_20, & &1.id)

      for {item, row} <- Enum.zip(wired, newest_20) do
        expected = if row.state in ["failed", "uncertain"], do: "failed", else: "fired"
        assert item["kind"] == expected, row.state
        assert item["schedule_id"] == schedule.id
        assert item["reason"] == nil
        assert item["execution_id"] == nil
        {:ok, due, 0} = DateTime.from_iso8601(item["scheduled_for"])
        assert DateTime.compare(due, row.scheduled_for) == :eq
      end

      assert {:error, :no_athanor} = Provider.recent_runs(%{ctx | athanor_id: nil}, nil)
    end

    test "a live fire and failure fit the shape the refresh is held to", %{actor: actor} do
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedule_runs(actor))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.feed_runs(actor))
      due = ~U[2026-10-27 09:00:00.000000Z]

      :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
        instance: actor.instance,
        athanor_id: actor.athanor_id,
        schedule_id: "sch_live",
        kind: "schedule",
        occurrence_id: "occ_live",
        scheduled_for: due,
        execution_id: "exec_live"
      })

      :telemetry.execute([:cyfr, :schedules, :failed], %{}, %{
        instance: actor.instance,
        athanor_id: actor.athanor_id,
        schedule_id: "sch_live",
        kind: "schedule",
        reason: :damaged_reference
      })

      assert_receive %ScheduleRun{kind: :fired} = fired
      assert_receive %ScheduleRun{kind: :failed} = failed

      assert %{"scheduled_for" => "2026-10-27T09:00:00.000000Z", "occurrence_id" => "occ_live"} =
               read_as(fired)

      assert %{"occurrence_id" => nil, "scheduled_for" => nil, "reason" => reason} =
               read_as(failed)

      # A class and its cause, never the reason's sentence.
      assert Map.keys(reason) |> Enum.sort() == ["cause", "class"]
      assert reason["cause"] in Enum.map(ScheduleRun.causes(), &Atom.to_string(elem(&1, 0)))

      refute_received %FeedRun{}
    end
  end

  describe "writes that race a delete" do
    test "of two deletes that both found the live row, one removes and announces it, the other is not found",
         %{ctx: ctx, actor: actor} do
      row = stored!(actor, "raced-delete")
      delete = %{"action" => "delete", "schedule_id" => row.id}
      {late, worker} = held_after_first_read(fn -> call(ctx, delete) end)

      assert {:ok, %{deleted: true}} = call(ctx, delete)
      assert_receive %Schedules{kind: :removed, schedule_id: id}
      assert id == row.id

      send(worker, :continue)
      assert {:error, {:not_found, "Schedule", _}} = Task.await(late, 10_000)
      refute_received %Schedules{}
    end

    test "a pause that found the live row before a delete changes nothing and announces nothing after removed",
         %{ctx: ctx, actor: actor} do
      row = stored!(actor, "raced-pause")

      {late, worker} =
        held_after_first_read(fn ->
          call(ctx, %{"action" => "pause", "schedule_id" => row.id})
        end)

      assert {:ok, %{deleted: true}} = call(ctx, %{"action" => "delete", "schedule_id" => row.id})
      assert_receive %Schedules{kind: :removed}

      send(worker, :continue)
      assert {:error, {:not_found, "Schedule", _}} = Task.await(late, 10_000)
      assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, row.id)
      refute_received %Schedules{}
    end

    test "a cascade that listed the live row before a delete announces no second removal",
         %{ctx: ctx, actor: actor} do
      row = stored!(actor, "raced-cascade", "r:local.review:1.0.0")

      {late, worker} =
        held_after_first_read(fn ->
          Compendium.Cascade.name_removed(
            ctx,
            %{
              name: "review",
              kind: "r",
              publisher: "local"
            },
            [row.id]
          )
        end)

      assert {:ok, %{deleted: true}} = call(ctx, %{"action" => "delete", "schedule_id" => row.id})
      assert_receive %Schedules{kind: :removed}

      send(worker, :continue)
      assert [] = Task.await(late, 10_000)
      assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, row.id)
      refute_received %Schedules{}
    end

    for via <- [:tool, :cascade] do
      test "a removal by the #{via} carries the status the row held when its delete locked it",
           %{ctx: ctx, actor: actor} do
        row = stored!(actor, "raced-status-#{unquote(via)}", "r:local.review:1.0.0")

        {deleting, worker} =
          held_after_first_read(fn ->
            case unquote(via) do
              :tool ->
                call(ctx, %{"action" => "delete", "schedule_id" => row.id})

              :cascade ->
                Compendium.Cascade.name_removed(
                  ctx,
                  %{
                    name: "review",
                    kind: "r",
                    publisher: "local"
                  },
                  [row.id]
                )
            end
          end)

        # Paused after the delete's first read and before its write.
        assert {:ok, %{status: "paused"}} =
                 call(ctx, %{"action" => "pause", "schedule_id" => row.id})

        assert_receive %Schedules{kind: :changed, status: "paused"}

        send(worker, :continue)
        Task.await(deleting, 10_000)
        assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, row.id)
        assert_receive %Schedules{kind: :removed} = removed, 1_000
        assert removed.status == "paused"
      end
    end
  end

  describe "a member that lost its slot" do
    setup do
      instance = Arca.Test.SuiteBoot.instance()
      :ok = Cyfr.Test.Lease.keep!(instance)
      claim = Application.get_env(:arca, :control_plane_claim_enabled)

      on_exit(fn ->
        if is_nil(claim),
          do: Application.delete_env(:arca, :control_plane_claim_enabled),
          else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
      end)

      Application.put_env(:arca, :control_plane_claim_enabled, true)
      node = "node-streams-#{System.unique_integer([:positive])}"
      {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
      :ok = Arca.ControlPlane.declare_open(instance)
      {:ok, slot: slot}
    end

    test "is refused the runs' refresh, :not_owner, and its refused writes announce nothing",
         %{ctx: ctx, actor: actor, slot: slot} do
      schedule = stored!(actor, "fenced")
      occurrence!(actor, schedule.id, minutes_ago(1), "completed")
      assert {:ok, [_]} = Provider.recent_runs(ctx, nil)

      {1, _} =
        Arca.Repo.update_all(
          from(l in Arca.Schemas.Lease, where: l.node == ^slot.node),
          set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1]
        )

      assert {:error, :not_owner} = Provider.recent_runs(ctx, nil)

      for action <- [
            %{"action" => "pause", "schedule_id" => schedule.id},
            %{"action" => "delete", "schedule_id" => schedule.id}
          ] do
        assert {:error, :not_owner} = call(ctx, action)
      end

      assert {:error, :not_owner} = call(ctx, create_args("fenced-again"))
      refute_received %Schedules{}
    end

    test "a write that committed before the slot was taken over is not announced after it",
         %{ctx: ctx, actor: actor, slot: slot} do
      row = stored!(actor, "fenced-announcement")
      parent = self()

      # The schedule's publication lock is held, so the pause commits and
      # then waits on it to announce.
      holder =
        Task.async(fn ->
          Schedules.serialized(actor.instance, row.id, fn ->
            send(parent, :publication_locked)

            receive do
              :release -> :ok
            after
              10_000 -> raise "the publication lock was never released"
            end
          end)
        end)

      assert_receive :publication_locked
      paused = Task.async(fn -> call(ctx, %{"action" => "pause", "schedule_id" => row.id}) end)

      wait_until(
        fn -> match?({:ok, %{status: "paused"}}, Arca.CronSchedule.get(actor, row.id)) end,
        5_000,
        "the pause to commit"
      )

      {1, _} =
        Arca.Repo.update_all(
          from(l in Arca.Schemas.Lease, where: l.node == ^slot.node),
          set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1]
        )

      # The cached standing still says this member holds its slot.
      assert Arca.ControlPlane.held?(actor.instance)

      send(holder.pid, :release)
      Task.await(holder, 10_000)
      assert {:ok, %{status: "paused"}} = Task.await(paused, 10_000)
      refute_received %Schedules{}
    end
  end

  # ---------------------------------------------------------------------------

  defp call(ctx, args), do: Provider.handle("schedule", ctx, args)

  # `fun` run in a task held right after its first read of a schedule row,
  # with the process to release it (`:continue`).
  defp held_after_first_read(fun) do
    parent = self()
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if Process.get(:hold_first_schedule_read) && String.starts_with?(meta.query, "SELECT") &&
               String.contains?(meta.query, "cron_schedules") do
            Process.delete(:hold_first_schedule_read)
            send(parent, {:schedule_read, self()})

            receive do
              :continue -> :ok
            after
              10_000 -> raise "the held read was never released"
            end
          end
        end,
        nil
      )

    task =
      Task.async(fn ->
        Process.put(:hold_first_schedule_read, true)
        fun.()
      end)

    assert_receive {:schedule_read, worker}, 5_000
    {task, worker}
  end

  defp create_args(name) do
    %{
      "action" => "create",
      "name" => name,
      "cron_expression" => "0 * * * *",
      "reference" => "r:local.test:1.0.0",
      "input" => %{"function" => "api#run", "args" => %{}}
    }
  end

  # A reagent's call whose arguments carry the private marker: the
  # schedule's input, which no stream may carry.
  defp private_call,
    do: %{"function" => "api#run", "args" => %{"secret" => @private_input}}

  # The next announcement of `id`, as a canvas reads it.
  defp heard(id) do
    assert_receive %Schedules{kind: :changed, schedule_id: ^id} = payload
    read_as(payload)
  end

  # A refresh item or a live payload as a canvas reads it on the stream
  # its topic feeds: projected by the grant, passed through JSON, and
  # held to the declared shape.
  defp read_as(%module{} = payload) do
    name = if module == Schedules, do: "schedules.changes", else: "schedule_runs.changes"
    {:ok, {Provider, stream}} = Sanctum.Catalog.lookup_stream(name)

    grant = %Prima.StreamGrant{
      topic: stream.topic,
      projection: stream.projection,
      subject: nil,
      deadline: DateTime.utc_now(),
      grant_id: "sgr_streams"
    }

    data = grant |> Prima.StreamGrant.project(payload) |> Jason.encode!() |> Jason.decode!()
    assert :ok = Shape.check(stream.shape, data), inspect(data)
    assert Enum.sort(Map.keys(data)) == Enum.sort(stream.projection)
    data
  end

  defp stored!(actor, name, reference \\ "r:local.test:1.0.0") do
    {:ok, row} =
      Arca.CronSchedule.create(actor, %{
        user_id: actor.user_id,
        athanor_id: actor.athanor_id,
        name: name,
        cron_expression: "0 * * * *",
        reference: reference,
        resolved_reference: reference,
        input: Jason.encode!(%{"secret" => @private_input}),
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    row
  end

  defp occurrence!(actor, schedule_id, at, state \\ "completed") do
    %Arca.Schemas.ScheduleOccurrence{}
    |> Arca.Schemas.ScheduleOccurrence.changeset(%{
      id: "occ_" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0"),
      athanor_id: actor.athanor_id,
      schedule_id: schedule_id,
      scheduled_for: at,
      state: state,
      claimed_at: at
    })
    |> Arca.Repo.insert!()
  end

  defp minutes_ago(n), do: DateTime.add(~U[2026-10-27 12:00:00.000000Z], -n * 60, :second)

  defp foreign(ctx),
    do: %{ctx | athanor_id: "ath_streams_foreign", user_id: "local|local|streams-stranger"}

  defp feed!(ctx, name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    Arca.CronSchedule.create_feed(Context.actor(ctx), %{
      binding: binding,
      resolved_reference: "r:local.markets:1.0.0",
      cap: 1_000
    })
  end
end
