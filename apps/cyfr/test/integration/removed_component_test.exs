# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.RemovedComponentTest do
  @moduledoc """
  A component that stops registering without its person uninstalling it
  (here its version's folder deleted, as the Files page deletes one)
  leaves its schedules, feeds and webhooks as their person left them
  (`Compendium.Registry`), and each is held here
  where the person meets it: a signed delivery to a webhook, and a real
  fire of a schedule and of a feed. While the version each names is not
  registered, it is refused as the entry not found and runs nothing; a
  webhook aimed at the name runs the newest version; a schedule and a feed
  stay on the version they were pinned to, which a new version does not
  move: a schedule made by name moves when its person re-resolves it, and a
  feed when it is bound again.
  """

  use CyfrWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Compendium.Registry
  alias Cyfr.Test.Guests
  alias Opus.Schedules.{Provider, Scheduler}
  alias Sanctum.{Context, TestContext}

  @moduletag :capture_log

  setup do
    Arca.Cache.init()
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
    Cyfr.Test.Sandbox.stop_work_on_exit()
    n = System.unique_integer([:positive])
    {ctx, _user} = person("own-#{n}")
    {other, _} = person("other-#{n}")
    refute other.athanor_id == ctx.athanor_id
    name = "return-#{n}"
    ref = "r:local.#{name}"
    publish(ctx, name, "1.0.0")

    tag = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(tag) end)

    :ok =
      :telemetry.attach(
        tag,
        [:cyfr, :emissary, :webhook, :invoke, :stop],
        fn _event, _measured, meta, test -> send(test, {:delivered, meta}) end,
        self()
      )

    {:ok,
     ctx: ctx, other: other, actor: Context.actor(ctx), name: name, ref: ref, pin: ref <> ":1.0.0"}
  end

  test "a signed delivery is refused naming the entry while it is gone, and runs what " <>
         "registers under its name or its pinned version later",
       m do
    named = hook(m, m.ref, "follow", "4/1m")
    pinned = hook(m, m.pin, "fixed", "3/1m")
    {:ok, before} = Arca.WebhookStorage.list_webhooks(m.actor)
    assert length(before) == 2

    remove(m, "1.0.0")
    # Another person's component of the same name is theirs alone.
    publish(m.other, m.name, "1.0.0")
    assert {:ok, ^before} = Arca.WebhookStorage.list_webhooks(m.actor)
    delivery(m, named, {:missing, m.ref})
    delivery(m, pinned, {:missing, m.pin})

    publish(m.ctx, m.name, "2.0.0")
    delivery(m, named, {:ran, "2.0.0"})
    delivery(m, pinned, {:missing, m.pin})

    remove(m, "2.0.0")
    publish(m.ctx, m.name, "1.0.0")
    delivery(m, named, {:ran, "1.0.0"})
    delivery(m, pinned, {:ran, "1.0.0"})

    # The webhook's own secret and limit hold throughout.
    assert post_hook(m, %{named | secret: "wrong"}).status == 401
    assert post_hook(m, named).status == 429
    assert post_hook(m, pinned).status == 429
    assert {:ok, ^before} = Arca.WebhookStorage.list_webhooks(m.actor)
  end

  test "a schedule's and a feed's fires stay on their pinned version: a new version runs " <>
         "nothing until the schedule is re-resolved, and the feed runs when its version is back",
       m do
    {:ok, schedule} = schedule(m, m.ref, 1)
    {:ok, feed} = feed(m, 1)
    sid = schedule.id
    fid = feed.id
    :ok = Cyfr.Bus.subscribe(m.actor, Cyfr.Bus.schedules(m.actor))
    :ok = Cyfr.Bus.subscribe(m.actor, Cyfr.Bus.feeds(m.actor))

    later = DateTime.add(DateTime.utc_now(), 7200, :second)

    {1, _} =
      Arca.Repo.update_all(from(q in Arca.Schemas.CronSchedule, where: q.id == ^fid),
        set: [next_run_at: later]
      )

    {:ok, held_feed} = CronSchedule.get_feed(m.actor, fid)
    {:ok, held_schedule} = CronSchedule.get(m.actor, sid)
    pid = start_supervised!(Scheduler)
    :sys.get_state(pid)

    remove(m, "1.0.0")
    publish(m.other, m.name, "1.0.0")
    assert {:ok, ^held_schedule} = CronSchedule.get(m.actor, sid)
    assert {:ok, ^held_feed} = CronSchedule.get_feed(m.actor, fid)
    # Both still count against their ceilings.
    assert {:error, :schedule_cap} = schedule(m, m.ref, 1)
    assert {:error, :feed_cap} = feed(m, 1)
    refute_received %Cyfr.Bus.Schedules{}

    fire(m, pid, [sid, fid], 20)

    for id <- [sid, fid] do
      assert {:ok, [%{state: "failed", execution_id: nil}]} =
               ScheduleOccurrences.list(m.actor, id, limit: 10)

      {:ok, row} = CronSchedule.get_for_daemon(m.ctx.instance, id)
      assert row.error_count == 1
      assert row.last_error =~ "Entry not found: #{m.pin}"
    end

    assert_receive %Cyfr.Bus.Schedules{kind: :changed, schedule_id: ^sid, error_count: 1}
    refute_received %Cyfr.Bus.Schedules{kind: :removed}
    refute_received %Cyfr.Bus.FeedPublished{}

    # A new version: both fire on the pinned one, and run nothing.
    publish(m.ctx, m.name, "2.0.0")
    fire(m, pid, [sid, fid], 15)

    states =
      for id <- [sid, fid] do
        {:ok, row} = CronSchedule.get_for_daemon(m.ctx.instance, id)
        {row.kind, row.status, row.run_count, row.error_count}
      end

    assert states == [{"schedule", "active", 0, 2}, {"feed", "active", 0, 2}]

    # The schedule, made by name, moves when its person re-resolves it.
    assert {:ok, %{resolved_reference: moved}} =
             Provider.handle("schedule", m.ctx, %{"action" => "re_resolve", "schedule_id" => sid})

    assert moved == m.ref <> ":2.0.0"
    fire(m, pid, [sid, fid], 10)
    assert {:ok, %{run_count: 1, last_error: nil}} = CronSchedule.get(m.actor, sid)
    assert {:ok, %{error_count: 3, feed_result: nil}} = CronSchedule.get_feed(m.actor, fid)
    assert_receive %Cyfr.Bus.Schedules{kind: :changed, schedule_id: ^sid, run_count: 1}

    # The feed's version back: it runs, with nothing done to it.
    publish(m.ctx, m.name, "1.0.0")
    fire(m, pid, [fid], 5)
    assert_receive %Cyfr.Bus.FeedPublished{}, 5_000
    assert {:ok, %{feed_result: result, status: "active"}} = CronSchedule.get_feed(m.actor, fid)
    assert %{"ran" => true} = Jason.decode!(result)
    refute_received %Cyfr.Bus.Schedules{kind: :removed}
  end

  # A person with their own athanor, ready.
  defp person(id) do
    {ctx, person} = TestContext.person!(TestContext.local(:api), %{id: id})
    home = Sanctum.Test.People.athanor!(person)
    TestContext.ready!(home.id)
    {%{ctx | athanor_id: home.id}, person}
  end

  defp publish(ctx, name, version) do
    assert {:ok, _} =
             Registry.publish_bytes(ctx, Guests.wasm(:reagent), %{name: name, version: version},
               unit_files: Guests.unit_files(:reagent)
             )
  end

  # The version's folder deleted from the person's files: the registry
  # stops registering it.
  defp remove(m, version) do
    unit = Compendium.EntryPath.version_dir("r", "local", m.name, version)
    :ok = Arca.delete_tree(m.actor, unit)
    assert {:error, :not_found} = Registry.get(m.ctx, m.name, version, "local", "r")
  end

  defp hook(m, target, name, limit) do
    {:ok, hook} =
      TestContext.create_webhook(m.ctx, %{
        name: name,
        replay_protection: "none",
        target_ref: target,
        function: "api#run",
        rate_limit: limit
      })

    hook
  end

  defp post_hook(m, hook) do
    body = ~s({"action":"run"})
    sig = :crypto.mac(:hmac, :sha256, hook.secret, body) |> Base.encode16(case: :lower)

    m.conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-cyfr-signature", "sha256=" <> sig)
    |> post("/hooks/" <> hook.slug, body)
  end

  # One signed delivery, accepted, and how it ended: its decision, its
  # call's record and its runs.
  defp delivery(m, hook, outcome) do
    conn = post_hook(m, hook)
    assert %{"status" => "accepted", "request_id" => rid} = json_response(conn, 200)
    assert_receive {:delivered, %{request_id: ^rid} = meta}, 10_000
    assert meta.athanor_id == m.ctx.athanor_id

    [decision] =
      Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^rid))

    [call] = Arca.Repo.all(from(r in Arca.Schemas.CallLog, where: r.request_id == ^rid))

    runs =
      Arca.Repo.all(from(r in Arca.Schemas.Execution, where: r.call_id == ^decision.call_id))

    assert decision.athanor_id == m.ctx.athanor_id
    assert decision.user_id == "webhook:" <> hook.slug

    case outcome do
      {:missing, ref} ->
        assert {meta.status, meta.error} == {:error, "execution_failed"}
        assert decision.completion == "failed"
        assert call.error == "Entry not found: #{ref}"
        assert runs == []

      {:ran, version} ->
        assert {decision.completion, call.error, meta.status} == {"succeeded", nil, :ok}
        assert [%{status: "completed", reference: ran, athanor_id: athanor}] = runs
        assert athanor == m.ctx.athanor_id
        assert ran == m.ref <> ":" <> version
    end
  end

  defp schedule(m, ref, cap) do
    CronSchedule.create(m.actor, %{
      user_id: m.ctx.user_id,
      set_by: "person",
      athanor_id: m.ctx.athanor_id,
      name: "schedule-#{System.unique_integer([:positive])}",
      cron_expression: Cyfr.Test.Cron.hourly_away(),
      reference: ref,
      resolved_reference: m.pin,
      next_run_at: DateTime.add(DateTime.utc_now(), 7200, :second),
      input: ~s({"function":"api#run","args":{}}),
      cap: cap
    })
  end

  defp feed(m, cap) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => "daily-#{System.unique_integer([:positive])}",
        "label" => "Daily",
        "reference" => m.ref,
        "function" => "api#run",
        "args" => %{},
        "interval_minutes" => 60,
        "result_shape" => %{"type" => "json"},
        "actions" => [%{"name" => "refresh", "kind" => "refresh", "label" => "Refresh"}]
      })

    CronSchedule.create_feed(m.actor, %{binding: binding, resolved_reference: m.pin, cap: cap})
  end

  # Each of `ids` made due `ago` seconds back and fired, until each has
  # ended an occurrence of that time and the scheduler holds no run.
  defp fire(m, pid, ids, ago) do
    time = DateTime.add(DateTime.utc_now(), -ago, :second)

    for id <- ids do
      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
          set: [next_run_at: time]
        )

      send(pid, {:fire, m.ctx.instance, id})
    end

    wait_until(
      fn ->
        Enum.all?(ids, fn id ->
          {:ok, rows} = ScheduleOccurrences.list(m.actor, id, limit: 10)

          Enum.any?(
            rows,
            &(&1.state in ["completed", "failed"] and
                DateTime.compare(&1.scheduled_for, time) == :eq)
          )
        end)
      end,
      15_000,
      "each fire ended"
    )

    wait_until(fn -> :sys.get_state(pid).tasks == %{} end)
  end
end
