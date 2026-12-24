# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayerScheduleAnswerTest.Host do
  @moduledoc false
  # A page mounted through the context guard with the page's listening
  # layer, as the shell mounts it.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} listen />
    """
  end
end

defmodule PrismWeb.SystemLayerScheduleAnswerTest.Unreadable do
  @moduledoc false
  # The payload store, which cannot read the one run a case names just now.
  @behaviour Arca.ExecutionPayloads.Store

  alias Arca.ExecutionPayloads.Store.Overlay

  @impl true
  defdelegate put(actor, segments, bytes), to: Overlay

  @impl true
  def get(actor, [_, run, _] = segments) do
    if :persistent_term.get(__MODULE__, nil) == run,
      do: {:error, :eio},
      else: Overlay.get(actor, segments)
  end

  @impl true
  defdelegate delete(actor, segments), to: Overlay
end

defmodule PrismWeb.SystemLayerScheduleAnswerTest do
  @moduledoc """
  What a run of a schedule a person set answered, as the system layer draws
  it: on each of their screens and nobody else's, one card a schedule with
  the newest answer, whole and as plain text; taken by its Close, on every
  screen at once, as opening its schedule does.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Opus.Schedules.Scheduler
  alias PrismWeb.SystemLayer.Prompt
  alias PrismWeb.SystemLayerScheduleAnswerTest.Host
  alias Sanctum.Context

  @answer ~s([data-test="schedule-answer-text"])
  @said ~s([data-test="schedule-answer"] p)
  @close ~s([data-test="prompt-dismiss"])
  @open ~s([data-test="answer-schedule"])

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    on_exit(&Cyfr.Test.Sandbox.end_views/0)
    %{conn: conn, athanor: athanor, ctx: ctx}
  end

  test "is drawn on each of its person's screens, and closed on one is gone from all", setup do
    %{ctx: ctx} = setup
    [first, second] = for _ <- 1..2, do: screen!(setup)
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")

    # One opened while it waits reads it at once.
    screens = [first, second, screen!(setup)]

    for view <- screens do
      shows!(view, row, "red on main")
      assert has_element?(view, "#system-layer-title", ~r/^\s*Checks\s*$/)
      assert has_element?(view, @said, ~r/Answered\s+\d{4}-\d\d-\d\d/)
    end

    first |> element(@close) |> render_click()
    for view <- screens, do: gone!(view)
    assert waiting(ctx) == []

    # The same answer again is nothing new.
    answered!(ctx, row, "red on main")
    assert waiting(ctx) == []
    assert open(screen!(setup)) == nil
  end

  test "gives its place to a newer one, and is not told again once taken", setup do
    %{ctx: ctx} = setup
    screens = for _ <- 1..2, do: screen!(setup)
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")
    for view <- screens, do: shows!(view, row, "red on main")
    answered!(ctx, row, "green on main")

    for view <- screens do
      shows!(view, row, "green on main")
      refute render(view) =~ "red on main"
    end

    # An answer that is what was last taken leaves none.
    screens |> hd() |> element(@close) |> render_click()
    for view <- screens, do: gone!(view)
    answered!(ctx, row, "red on main")
    for view <- screens, do: shows!(view, row, "red on main")
    answered!(ctx, row, "green on main")
    for view <- screens, do: gone!(view)
  end

  test "is ended by its two buttons alone: Escape leaves it", setup do
    %{ctx: ctx} = setup
    view = screen!(setup)
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")
    shows!(view, row, "red on main")
    press = %{"id" => Prompt.schedule_answer_id(row.id)}
    view |> with_target("#system-layer") |> render_click("escape", press)
    shows!(view, row, "red on main")
    assert [%{text: "red on main"}] = waiting(ctx)

    # The same press on a page's own yes or no, which nothing waits on, ends it.
    view |> element(@close) |> render_click()
    words = %{title: "Delete it?", sentence: nil, label: "Delete", event: "delete"}
    {:ok, ask} = Prompt.ask(words, view.pid)
    Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer, id: "system-layer", prompt: ask)
    assert open(view) == ask.id
    view |> with_target("#system-layer") |> render_click("escape", %{"id" => ask.id})
    assert open(view) == nil
  end

  test "a Close the store cannot keep takes the card off this page, says so, and the next page " <>
         "draws it",
       setup do
    %{ctx: ctx, conn: conn} = setup
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")
    {view, _html} = mount_athanor(conn, "/executions")
    shows!(view, row, "red on main")
    :ok = Cyfr.Test.StoreRefusal.refuse_update!("schedule_occurrences", [{"handover", "handed"}])

    ExUnit.CaptureLog.capture_log(fn -> view |> element(@close) |> render_click() end)
    assert open(view) == nil
    assert has_element?(view, "#flash-error", "Not done:")
    assert [%{text: "red on main"}] = waiting(ctx)
    shows!(screen!(setup), row, "red on main")
  end

  test "Close on an answer a newer one just replaced takes neither unread", setup do
    %{ctx: ctx} = setup
    view = screen!(setup)
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")
    shows!(view, row, "red on main")

    # The newer one is written, and no screen has heard of it yet.
    ended!(ctx, row, {:failed, "It timed out."})
    view |> element(@close) |> render_click()
    shows!(view, row, "It timed out.")
    assert [%{text: "It timed out."}] = waiting(ctx)

    # Or the card holds it already, and the press was made on the older one.
    pressed = view |> element(@close) |> render() |> LazyHTML.from_fragment()
    [old] = LazyHTML.attribute(pressed, "phx-value-ref")
    answered!(ctx, row, "green on main")
    shows!(view, row, "green on main")
    press = %{"id" => Prompt.schedule_answer_id(row.id), "ref" => old}
    view |> with_target("#system-layer") |> render_click("dismiss", press)
    shows!(view, row, "green on main")
    assert [%{text: "green on main"}] = waiting(ctx)
  end

  test "is drawn anew in place as its schedule's name moves", setup do
    %{ctx: ctx} = setup
    view = screen!(setup)
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")
    shows!(view, row, "red on main")

    {:ok, now} = CronSchedule.get(Context.actor(ctx), row.id)
    rename = %{"definition" => CronSchedule.definition(now), "name" => "Main's checks"}
    args = Map.merge(rename, %{"action" => "update", "schedule_id" => row.id})
    assert {:ok, _} = Opus.Schedules.Provider.handle("schedule", ctx, args)

    wait_until(
      fn -> has_element?(view, "#system-layer-title", "Main's checks") end,
      5_000,
      "the card under the schedule's new name"
    )

    shows!(view, row, "red on main")
  end

  test "that cannot be read just now holds none of the others up, and is drawn once it can",
       setup do
    %{ctx: ctx} = setup
    [lost, read] = for name <- ["Lost", "Read"], do: schedule!(ctx, name)
    answered!(ctx, lost, "red on main")
    answered!(ctx, read, "green on release")
    {:ok, [%{execution_id: run}]} = ScheduleOccurrences.list(Context.actor(ctx), lost.id)
    Prima.Test.Env.put_app_env(:arca, :execution_payload_store, __MODULE__.Unreadable)
    Prima.Test.Env.put_persistent_term(__MODULE__.Unreadable, run)

    unread = "The answer cannot be read just now."
    assert [%{ended: "unread", text: ^unread}, %{text: "green on release"}] = waiting(ctx)
    view = screen!(setup)
    shows!(view, read, "green on release")
    view |> element(@close, "Close") |> render_click()
    gone!(view)
    assert [%{ended: "unread"}] = waiting(ctx)

    Prima.Test.Env.erase_persistent_term(__MODULE__.Unreadable)
    shows!(screen!(setup), lost, "red on main")
  end

  test "is drawn as plain text, whole, any other value as its JSON, and says an error or none",
       setup do
    %{ctx: ctx} = setup
    view = screen!(setup)
    long = String.duplicate("line of the log\n", 1_000) <> "the last line"

    for {answer, how, text} <- [
          {"<script>alert(1)</script> **bold**", "Answered\\s+\\d",
           "<script>alert(1)</script> **bold**"},
          {long, "Answered\\s+\\d", long},
          {%{"ok" => %{"branch" => "main", "failed" => 2}}, "Answered\\s+\\d",
           ~s({\n  "branch": "main",\n  "failed": 2\n})},
          {%{"err" => %{"message" => "No such repository"}}, "Answered with an error\\s+\\d",
           "No such repository"},
          # Told by when it was due: it may never have started.
          {{:failed, "Last run did not start: it was removed."},
           "Gave no answer, due\\s+2026-03-03 10:00 UTC",
           "Last run did not start: it was removed."}
        ] do
      row = schedule!(ctx, "Checks #{System.unique_integer([:positive])}")

      case answer do
        {:failed, _said} ->
          ended!(ctx, row, answer)
          told!(ctx, row, :failed)

        answer ->
          answered!(ctx, row, answer)
      end

      shows!(view, row, text)
      assert has_element?(view, @said, ~r/^\s*#{how}/)
      refute has_element?(view, @answer <> " *")
      view |> element(@close) |> render_click()
      gone!(view)
    end
  end

  test "is shown to nobody else of the same CYFR, and an agent's, an app's or a quiet schedule's to nobody",
       setup do
    %{ctx: ctx} = setup
    view = screen!(setup)
    theirs = schedule!(ctx, "Theirs", %{user_id: "usr_somebody_else"})
    agents = schedule!(ctx, "Agent's", %{set_by: "agent:aqua", by_person: true})
    app = schedule!(ctx, "App's", %{set_by: "tincture:local.x"})
    quiet = schedule!(ctx, "Quiet", %{quiet: true})
    for row <- [theirs, agents, app, quiet], do: answered!(ctx, row, "red on main")
    assert [%{text: "red on main"}] = waiting(%{ctx | user_id: "usr_somebody_else"})
    assert waiting(ctx) == []

    # The person's own is the only one either screen draws.
    mine = schedule!(ctx, "Mine")
    answered!(ctx, mine, "green on main")

    for view <- [view, screen!(setup)] do
      shows!(view, mine, "green on main")
      refute render(view) =~ "more prompt"
    end
  end

  test "goes with what the schedule runs, with its answers and with the schedule", setup do
    %{ctx: ctx} = setup
    view = screen!(setup)

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "test", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    for args <- [
          %{"action" => "update", "quiet" => true},
          %{"action" => "update", "input" => %{"function" => "api#run", "args" => %{"n" => 1}}},
          %{"action" => "delete"},
          :uninstall
        ] do
      row = schedule!(ctx, "Checks #{System.unique_integer([:positive])}")
      answered!(ctx, row, "red on main")
      shows!(view, row, "red on main")
      let_go!(ctx, row, args)
      gone!(view)
    end
  end

  # An uninstall of what the schedule runs, or an act on the schedule.
  defp let_go!(ctx, row, :uninstall) do
    entry = %{name: "test", kind: "r", publisher: "local", version: "1.0.0"}

    assert {:ok, %{taken: [_]}} =
             Compendium.Cascade.take(ctx, entry, %{registrations: [row.id]})
  end

  defp let_go!(ctx, row, args) do
    {:ok, now} = CronSchedule.get(Context.actor(ctx), row.id)

    args =
      if args["action"] == "update",
        do: Map.put(args, "definition", CronSchedule.definition(now)),
        else: args

    args = Map.put(args, "schedule_id", row.id)
    assert {:ok, _} = Opus.Schedules.Provider.handle("schedule", ctx, args)
  end

  test "opens its schedule on its page, and is gone from every screen", setup do
    %{ctx: ctx, conn: conn} = setup
    other = screen!(setup)
    row = schedule!(ctx, "Checks")
    answered!(ctx, row, "red on main")
    {view, _html} = mount_athanor(conn, "/executions")
    for view <- [view, other], do: shows!(view, row, "red on main")
    view |> element(@open, "Open the schedule") |> render_click()
    {path, _flash} = assert_redirect(view)
    assert String.ends_with?(path, "/schedules?id=" <> row.id)
    gone!(other)
    assert waiting(ctx) == []
  end

  # ---------------------------------------------------------------------------

  defp screen!(%{conn: conn, athanor: athanor}) do
    {:ok, view, _html} =
      live_isolated(conn, Host, session: view_session(%{"athanor_id" => athanor.id}))

    view
  end

  defp open(view) do
    case Regex.run(~r/data-prompt-id="([^"]+)"/, render(view)) do
      [_, id] -> id
      nil -> nil
    end
  end

  defp shows!(view, row, text) do
    id = Prompt.schedule_answer_id(row.id)

    wait_until(
      fn -> open(view) == id and said(view) == text end,
      2_000,
      "the card of #{row.name}"
    )
  end

  defp gone!(view), do: wait_until(fn -> open(view) == nil end, 2_000, "the card gone")

  defp said(view) do
    view |> element(@answer) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
  end

  defp waiting(ctx) do
    {:ok, %{answers: answers}} =
      Opus.Schedules.Provider.handle("schedule", ctx, %{"action" => "answers"})

    answers
  end

  defp schedule!(ctx, name, attrs \\ %{}) do
    {:ok, row} =
      CronSchedule.create(
        Context.actor(ctx),
        Map.merge(
          %{
            user_id: ctx.user_id,
            set_by: "person",
            name: name,
            cron_expression: Cyfr.Test.Cron.hourly_away(),
            reference: "r:local.test:1.0.0",
            resolved_reference: "r:local.test:1.0.0",
            input: ~s({"function":"api#run","args":{}}),
            next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
            cap: 1_000
          },
          attrs
        )
      )

    row
  end

  # A run of the schedule that answered `answer`, ended as the scheduler
  # ends one.
  defp answered!(ctx, row, answer) do
    {:ok, activation} = Arca.ControlPlane.owner(ctx.instance)
    {run, occurrence} = ran!(ctx, row, %{state: "started", claimed_by: activation})

    {:ok, _} =
      Arca.ExecutionPayloads.put(
        Context.actor(ctx),
        run,
        "result",
        Jason.encode!(answer),
        "schedule"
      )

    assert {:ok, 1} = Scheduler.complete(ctx.instance, occurrence, run, true)
  end

  # A run that gave none, as its end leaves it, told to nobody yet.
  defp ended!(ctx, row, {:failed, _said} = came_to) do
    due = ~U[2026-03-03 10:00:00.000000Z]

    {_run, occurrence} =
      ran!(ctx, row, %{state: "failed", scheduled_for: due, ended_at: DateTime.utc_now()})

    {:ok, :ok} =
      Arca.Repo.transaction(fn ->
        ScheduleOccurrences.awaits!(Context.actor(ctx), occurrence, came_to)
      end)
  end

  defp told!(ctx, row, how) do
    :telemetry.execute([:cyfr, :schedules, how], %{count: 1}, %{
      instance: ctx.instance,
      schedule_id: row.id,
      kind: "schedule",
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id,
      scheduled_for: DateTime.utc_now(),
      reason: "ended"
    })
  end

  defp ran!(ctx, row, fields) do
    {:ok, now} = CronSchedule.get(Context.actor(ctx), row.id)
    run = Prima.UUID7.generate_id("exec")

    Arca.Repo.insert!(%Arca.Schemas.Execution{
      id: run,
      root_execution_id: run,
      reference: now.resolved_reference,
      function: "api#run",
      input_hash: now.input |> Jason.decode!() |> Arca.Execution.hash_input(),
      user_id: row.user_id,
      athanor_id: ctx.athanor_id,
      started_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: "completed"
    })

    occurrence =
      Arca.Repo.insert!(
        struct!(
          %Arca.Schemas.ScheduleOccurrence{
            id: Prima.UUID7.generate_id("occ"),
            athanor_id: ctx.athanor_id,
            schedule_id: row.id,
            scheduled_for: DateTime.utc_now(),
            claimed_at: DateTime.utc_now(),
            execution_id: run
          },
          fields
        )
      )

    {run, occurrence}
  end
end
