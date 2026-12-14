# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersScheduleTest do
  @moduledoc """
  The schedules page reads a completed write's answer by what its entry
  requires: handed the least answer `schedule`'s declaration allows
  (`Cyfr.Test.LeastAnswers`), it still shows the act done.
  """

  use PrismWeb.ConnCase, async: false

  setup %{conn: conn} do
    {view, _html} = mount_athanor(log_in_user(conn, test_user()), "/schedules")
    {:ok, view: view}
  end

  test "a delete answered its least receipt says what went, by the name it answered",
       %{view: view} do
    [tool] = Opus.Schedules.Provider.tools()
    delete = Enum.find(tool.operations, &(&1.action == "delete"))
    %{name: name} = Prima.Operation.example_answer(delete, "receipt", :least)

    Cyfr.Test.LeastAnswers.serve(Opus.Schedules.Provider, fn ->
      render_click(view, "delete", %{"schedule_id" => "sched_least"})
    end)

    assert :sys.get_state(view.pid).socket.assigns.flash["info"] == "Deleted the schedule #{name}"
  end
end
