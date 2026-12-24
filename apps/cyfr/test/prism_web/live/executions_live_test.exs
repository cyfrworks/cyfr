# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ExecutionsLiveTest do
  @moduledoc """
  The Executions page names each run's function: a run that appears
  live, from its started event on the athanor's bus, shows the function
  its event carries (`Cyfr.Bus.Execution`), and its end keeps it.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.QuestionFixtures, as: Q

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    actor = Sanctum.Context.actor(%{Sanctum.TestContext.local(:prism) | athanor_id: athanor.id})
    %{conn: conn, actor: actor, user: user, athanor: athanor}
  end

  test "a run started live shows its function, and its end keeps it", %{
    conn: conn,
    actor: actor
  } do
    {view, _html} = mount_athanor(conn, "/executions")

    started =
      Cyfr.Bus.Execution.new(actor, :started,
        execution_id: "exec_live_function",
        request_id: "req_live_function",
        reference: "r:local.weather:1.2.0",
        function: "api#forecast"
      )

    # The page's own subscription delivers the event as this send does.
    send(view.pid, started)

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, ~s([data-test="execution-function"]), "api#forecast") end,
      2_000,
      "the started run's row"
    )

    ended =
      Cyfr.Bus.Execution.new(actor, :completed,
        execution_id: "exec_live_function",
        request_id: "req_live_function",
        reference: "r:local.weather:1.2.0",
        function: "api#forecast",
        duration_ms: 12
      )

    send(view.pid, ended)

    Prima.Test.Wait.wait_until(fn -> render(view) =~ "12ms" end, 2_000, "the run's end")
    # A duration is one word at a desk: its cell never breaks it.
    assert render(view) =~ ~r{<td class="hidden whitespace-nowrap[^"]*">\s*12ms\s*</td>}

    assert has_element?(view, ~s([data-test="execution-function"]), "api#forecast")
    refute render(view) =~ "All types"
  end

  # A run's detail names when it started and ended, each a time the
  # person's browser shows in their own zone to the second; neither is a
  # raw instant on the page, nor in a hover.
  test "a run's detail shows its start and end in the person's own zone", %{
    conn: conn,
    user: user,
    athanor: athanor
  } do
    Q.isolate!()

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    run = Q.run!(ctx, Q.reagent!(ctx))
    Q.end!(ctx, run, :withdrawn, "completed")

    {view, _html} = mount_athanor(conn, "/executions")
    render_click(view, "toggle_expand", %{"id" => run.execution_id})

    detail = ~s(#executions-page[phx-hook="LocalTimes"] dl)

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, detail <> " time[data-local][data-seconds]") end,
      2_000,
      "the run's detail"
    )

    times =
      view
      |> element(detail)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("time[data-local][data-seconds]")
      |> LazyHTML.attribute("datetime")

    # Its id and duration are read in its detail too, whatever columns a
    # narrow page leaves out of the table.
    assert has_element?(view, detail, run.execution_id)
    assert has_element?(view, detail, "1ms")
    assert [started, completed] = times
    assert {:ok, _at, 0} = DateTime.from_iso8601(started)
    assert {:ok, _at, 0} = DateTime.from_iso8601(completed)
    refute view |> element(detail) |> render() =~ ">#{started}<"
    refute render(view) =~ ~r/title="\d{4}-\d\d-\d\dT/
  end

  # A reagent's page, Schedules and Search link a run by its id: it is
  # shown above the list, in view wherever its row stands, also once 100
  # newer runs left it without one.
  test "a link to a run shows that run above the list", %{
    conn: conn,
    user: user,
    athanor: athanor
  } do
    Q.isolate!()

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    run = Q.run!(ctx, Q.reagent!(ctx))
    Q.end!(ctx, run, :withdrawn, "completed")

    {view, _html} = mount_athanor(conn, "/executions?id=#{run.execution_id}")

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, "#execution-focus dl", run.execution_id) end,
      2_000,
      "the linked run's detail"
    )

    assert has_element?(view, "#execution-focus h3", "completed")
    refute has_element?(view, "td[colspan] dl")

    # Its row gone from the list, the link still shows it.
    view |> element("#executions-filter") |> render_change(%{"status" => "failed"})
    refute has_element?(view, ~s(tr[phx-value-id="#{run.execution_id}"]))
    assert has_element?(view, "#execution-focus dl", run.execution_id)

    view |> element("#execution-focus button", "Close") |> render_click()
    refute has_element?(view, "#execution-focus")
  end

  # The owner commits the cancel before it answers `cancelled: true`
  # (`Opus.Record.cancel/2`), so the page says the run was cancelled, not
  # that a cancel was asked for.
  test "cancelling a running run says it was cancelled", %{
    conn: conn,
    user: user,
    athanor: athanor
  } do
    Q.isolate!()

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    run = Q.run!(ctx, Q.reagent!(ctx))

    {view, _html} = mount_athanor(conn, "/executions")

    html = render_click(view, "cancel", %{"id" => run.execution_id})

    assert html =~ "The run was cancelled."
    refute html =~ "Cancellation requested"
  end

  test "a run a schedule made names it, read with the list or arriving, and still once the " <>
         "schedule is removed; a run of another start names none",
       %{conn: conn, user: user, athanor: athanor, actor: actor} do
    ctx = owner_ctx(user, athanor)
    n = System.unique_integer([:positive])

    {:ok, schedule} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        set_by: "person",
        athanor_id: ctx.athanor_id,
        name: "Morning look",
        cron_expression: "0 9 * * *",
        reference: "r:local.looked-#{n}:1.0.0",
        resolved_reference: "r:local.looked-#{n}:1.0.0",
        cap: 10
      })

    made! = fn ->
      id = root!(ctx, "r:local.looked-#{n}:1.0.0", nil)

      {1, _} =
        Arca.Repo.update_all(from(e in Arca.Schemas.Execution, where: e.id == ^id),
          set: [schedule_id: schedule.id]
        )

      id
    end

    named = fn view, count ->
      Prima.Test.Wait.wait_until(
        fn ->
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query(~s([data-test="execution-schedule"]))
          |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) ==
            List.duplicate("by schedule Morning look", count)
        end,
        2_000,
        "#{count} runs of the schedule"
      )
    end

    made!.()
    root!(ctx, "r:local.own-#{n}:1.0.0", nil)
    {view, _html} = mount_athanor(conn, "/executions")
    named.(view, 1)

    # The page's own subscription delivers the start as the bridge builds it.
    arriving = made!.()

    send(
      view.pid,
      Cyfr.Bus.Execution.new(actor, :started,
        execution_id: arriving,
        reference: "r:local.looked-#{n}:1.0.0",
        function: "api#run",
        origin: :schedule
      )
    )

    named.(view, 2)

    {:ok, _removed} = Arca.CronSchedule.soft_delete(Sanctum.Context.actor(ctx), schedule.id)
    {later, _html} = mount_athanor(conn, "/executions")
    named.(later, 2)
  end

  # A visit's run is its owner's, in the owner's athanor (`Opus.Tincture`):
  # the owner's page names who visited; the visitor's own page, of their
  # own athanor, holds no row of it.
  test "the owner's row of a visit's run names the visitor, a run of their own names none, " <>
         "and the visitor's own page lists nothing of it",
       %{conn: conn, user: user, athanor: athanor} do
    visitor = test_user(%{name: "Vera Visitor"})
    n = System.unique_integer([:positive])
    ctx = owner_ctx(user, athanor)
    root!(ctx, "r:local.visited-#{n}:1.0.0", visitor.user_id)
    root!(ctx, "r:local.own-#{n}:1.0.0", nil)

    {view, _html} = mount_athanor(conn, "/executions")
    visitor_named = ~s([data-test="execution-visitor"])

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, visitor_named, "Vera Visitor") end,
      2_000,
      "the visit's row"
    )

    assert has_element?(view, "td", "r:local.own-#{n}:1.0.0")

    assert [_one] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(visitor_named)
             |> Enum.to_list()

    refute render(view) =~ visitor.user_id

    theirs = log_in_user(Phoenix.ConnTest.build_conn(), visitor)
    {visitors, _html} = mount_athanor(theirs, "/executions")

    Prima.Test.Wait.wait_until(
      fn -> not (render(visitors) =~ "Loading executions") end,
      2_000,
      "the visitor's page"
    )

    refute page_text(visitors) =~ "visited-#{n}"
    refute has_element?(visitors, visitor_named)
  end

  test "a visit's run that starts while the owner's page is open names its visitor as it arrives",
       %{conn: conn, actor: actor, user: user, athanor: athanor} do
    visitor = test_user(%{name: "Vera Arriving"})
    reference = "r:local.arriving-#{System.unique_integer([:positive])}:1.0.0"
    {view, _html} = mount_athanor(conn, "/executions")

    Prima.Test.Wait.wait_until(
      fn -> not (render(view) =~ "Loading executions") end,
      2_000,
      "the page's list"
    )

    id = root!(owner_ctx(user, athanor), reference, visitor.user_id)

    # The page's own subscription delivers the start as the bridge builds it.

    send(
      view.pid,
      Cyfr.Bus.Execution.new(actor, :started,
        execution_id: id,
        request_id: "req_arriving",
        reference: reference,
        function: "api#run",
        visitor_id: visitor.user_id
      )
    )

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, "td", reference) end,
      2_000,
      "the visit's row"
    )

    assert has_element?(view, ~s([data-test="execution-visitor"]), "Vera Arriving")
  end

  test "a load reads each distinct visitor's name once, however many rows they visited", %{
    conn: conn,
    user: user,
    athanor: athanor
  } do
    visitor = test_user(%{name: "Vera Returning"})
    ctx = owner_ctx(user, athanor)
    n = System.unique_integer([:positive])
    for run <- 1..2, do: root!(ctx, "r:local.returning-#{n}-#{run}:1.0.0", visitor.user_id)
    {view, _html} = mount_athanor(conn, "/executions")

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, ~s([data-test="execution-visitor"]), "Vera Returning") end,
      2_000,
      "the visits' rows"
    )

    handler = {__MODULE__, make_ref()}
    test = self()

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        &__MODULE__.visitor_read/4,
        {test, visitor.user_id}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    render_click(view, "refresh")
    :telemetry.detach(handler)

    assert_received :visitor_read
    refute_received :visitor_read
  end

  # Each read of a person's row that names `visitor`, told to `test`.
  def visitor_read(_event, _measurements, %{source: "users", params: params}, {test, visitor}) do
    if visitor in params, do: send(test, :visitor_read)
  end

  def visitor_read(_event, _measurements, _meta, _config), do: :ok

  # A run whose reagent answered its `result`'s error case completed all
  # the same; the person reads the error first, the technical end under it.
  test "a run that answered its error case says so before it says completed", %{
    conn: conn,
    user: user,
    athanor: athanor
  } do
    ctx = %{owner_ctx(user, athanor) | origin: :interactive}
    refused = completed_run!(ctx, %{"err" => %{"message" => "Incorrect API key provided"}})
    fine = completed_run!(ctx, %{"ok" => ["gpt"]})

    {view, _html} = mount_athanor(conn, "/executions")

    assert has_element?(
             view,
             ~s(tr[phx-value-id="#{refused}"] [data-test="execution-outcome"]),
             "Ended with an error"
           )

    assert has_element?(view, ~s(tr[phx-value-id="#{refused}"]), "completed")
    refute has_element?(view, ~s(tr[phx-value-id="#{fine}"] [data-test="execution-outcome"]))

    render_click(view, "toggle_expand", %{"id" => refused})

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, ~s([data-test="execution-err"]), "Incorrect API key provided") end,
      2_000,
      "the run's error first in its detail"
    )
  end

  # The run is kept as failed, in the class of its end, so the filter that
  # finds failed runs finds it: the row says which kind of end it was, in
  # the canvas's words.
  test "a run that stopped at a question, or was given what it could not use, says so, loaded " <>
         "and live, and is still found as failed",
       %{conn: conn, user: user, athanor: athanor} do
    ctx = %{owner_ctx(user, athanor) | origin: :interactive}
    stopped = started_run!(ctx)
    wrong = started_run!(ctx)
    broke = started_run!(ctx)
    fail!(stopped, "The run stopped at a question.", :confirmation_required)
    fail!(wrong, "args/url: the parameter is missing", :invalid_argument)
    fail!(broke, "The reagent broke.", :internal)

    {view, _html} = mount_athanor(conn, "/executions?status=failed")
    outcome = &~s(tr[phx-value-id="#{&1.id}"] [data-test="execution-outcome"])

    assert has_element?(view, outcome.(stopped), "Stopped at a question")
    assert has_element?(view, ~s(tr[phx-value-id="#{stopped.id}"]), "failed")
    assert has_element?(view, outcome.(wrong), "Bad input")
    assert has_element?(view, ~s(tr[phx-value-id="#{wrong.id}"]), "failed")
    assert has_element?(view, ~s(tr[phx-value-id="#{broke.id}"]), "failed")
    refute has_element?(view, outcome.(broke))

    live = started_run!(ctx)
    {view, _html} = mount_athanor(conn, "/executions")
    refute has_element?(view, outcome.(live))
    failed = fail!(live, "The run stopped at a question.", :confirmation_required)
    Opus.Telemetry.execute_exception(failed, failed.error)

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, outcome.(live), "Stopped at a question") end,
      2_000,
      "the stop on the row of a page already open"
    )

    live = started_run!(ctx)
    {view, _html} = mount_athanor(conn, "/executions?id=#{live.id}")
    failed = fail!(live, "args/url: the parameter is missing", :invalid_argument)
    Opus.Telemetry.execute_exception(failed, failed.error)

    Prima.Test.Wait.wait_until(
      fn ->
        has_element?(view, outcome.(live), "Bad input") and
          has_element?(view, "#execution-focus h3", ~r/ · Bad input\s*$/)
      end,
      2_000,
      "the end on the row and over the linked run's detail"
    )
  end

  test "a run older than a week says its day alone, on its row and its request's, and its " <>
         "detail the instant",
       %{conn: conn, user: user, athanor: athanor} do
    ctx = %{owner_ctx(user, athanor) | request_id: Prima.UUID7.request_id(), origin: :interactive}
    run = started_run!(ctx)
    fail!(run, "The reagent broke.", :internal)
    at = DateTime.add(DateTime.utc_now(), -30, :day)

    {1, _} =
      Arca.Repo.update_all(
        from(e in Arca.Schemas.Execution, where: e.id == ^run.id),
        set: [started_at: at]
      )

    {view, _html} = mount_athanor(conn, "/executions")
    stamp = ~s([datetime="#{DateTime.to_iso8601(at)}"])
    day = ~s( time[data-local="day"]) <> stamp
    assert has_element?(view, ~s(tr[phx-value-id="#{run.id}"]) <> day)
    assert has_element?(view, ~s(td[phx-value-id="#{ctx.request_id}"]) <> day)

    render_click(view, "toggle_expand", %{"id" => run.id})
    settled_render(view)
    assert has_element?(view, "td[colspan] dl time[data-seconds]" <> stamp)
  end

  test "a request and a run each open from a button, which says whether it is open", %{
    conn: conn,
    user: user,
    athanor: athanor
  } do
    ctx = %{owner_ctx(user, athanor) | origin: :interactive}
    run = started_run!(%{ctx | request_id: Prima.UUID7.request_id()})
    {view, _html} = mount_athanor(conn, "/executions")

    press = fn name, value ->
      button = ~s(td button[type="button"][phx-click="#{name}"][phx-value-id="#{value}"])
      state = fn open -> has_element?(view, button <> ~s([aria-expanded="#{open}"])) end
      was = state.(true)
      view |> element(button) |> render_click()
      {was, state.(true), state.(not was)}
    end

    assert press.("toggle_expand", run.id) == {false, true, true}
    settled_render(view)
    assert has_element?(view, "td[colspan] dl")

    assert press.("toggle_group", run.request_id) == {true, false, true}
    refute page_text(view) =~ "r:local.http:2.0.4"
  end

  defp started_run!(ctx) do
    record =
      Opus.Record.new(ctx, "r:local.http:2.0.4", %{"function" => "api#read", "args" => %{}},
        function: "api#read"
      )

    {:ok, record} = Opus.Record.write_started(ctx, record)
    record
  end

  defp fail!(record, sentence, class) do
    failed = Opus.Record.fail(record, sentence, class)
    :ok = Opus.Record.write_failed(failed, retention_class: "api")
    failed
  end

  # A run of a model reagent that completed with `answer`.
  defp completed_run!(ctx, answer) do
    record =
      Opus.Record.new(ctx, "r:local.openai:2.0.3", %{"function" => "api#models", "args" => %{}},
        function: "api#models"
      )

    {:ok, _} = Opus.Record.write_started(ctx, record)

    {:ok, _read_threads} =
      Opus.Record.write_completed(Opus.Record.complete(record, answer), retention_class: "api")

    record.id
  end

  defp owner_ctx(user, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.user_id,
      athanor_id: athanor.id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # A running root of `reference` in `ctx`'s athanor: a visit's when
  # `visitor_id` names its visitor, admitted with that person's use of a
  # share (`Cyfr.Test.Visit.use!/2`).
  defp root!(ctx, reference, visitor_id) do
    id = Prima.UUID7.execution_id()

    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Sanctum.Context.internal(ctx.instance,
          athanor_id: ctx.athanor_id,
          scope: :athanor,
          via: :system
        )
      )

    {:ok, _admitted} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: id,
          root_execution_id: id,
          reference: reference,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          origin: :interactive
        },
        [
          boot_id: "node@test",
          lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
          grant: grant,
          verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
        ] ++ if(visitor_id, do: [share_use: Cyfr.Test.Visit.use!(ctx, visitor_id)], else: [])
      )

    id
  end
end
