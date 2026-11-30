# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ExecutionsLiveTest do
  @moduledoc """
  The Executions page names each run's function: a run that appears
  live, from its started event on the athanor's bus, shows the function
  its event carries (`Cyfr.Bus.Execution`), and its end keeps it.
  """

  use PrismWeb.ConnCase, async: false

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    actor = Sanctum.Context.actor(%{Sanctum.TestContext.local(:prism) | athanor_id: athanor.id})
    %{conn: conn, actor: actor}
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
end
