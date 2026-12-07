# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ExecutionsLiveTest do
  @moduledoc """
  The Executions page names each run's function: a run that appears
  live, from its started event on the athanor's bus, shows the function
  its event carries (`Cyfr.Bus.Execution`), and its end keeps it.
  """

  use PrismWeb.ConnCase, async: false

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
        authenticated: true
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

    assert [started, completed] = times
    assert {:ok, _at, 0} = DateTime.from_iso8601(started)
    assert {:ok, _at, 0} = DateTime.from_iso8601(completed)
    refute view |> element(detail) |> render() =~ ">#{started}<"
    refute render(view) =~ ~r/title="\d{4}-\d\d-\d\dT/
  end
end
