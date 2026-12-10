# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.RefusedWordsTest do
  @moduledoc """
  What a refused turn says: the action follows what opened the turn
  (`Aqua.Loop.Turn.again/1`).
  """

  use ExUnit.Case, async: true

  alias Aqua.Loop.Turn

  test "a refused turn's action follows what opened it" do
    person = %{agent: "aqua", origin: "interactive", sent_by: "person", request_id: nil}

    assert Turn.again(person) == :message

    # A page's call runs under the origin of the turn that put the page,
    # opened by the agent: the row has no action for it.
    assert Turn.again(%{person | sent_by: "aqua"}) == :none
    # A crew member's reply that opened Aqua's turn.
    assert Turn.again(%{person | sent_by: "planner"}) == :none
    # A schedule's line is sent as the person's, under the schedule's origin.
    assert Turn.again(%{person | origin: "schedule"}) == :none
    assert Turn.again(%{person | origin: "programmatic"}) == :none

    # A crew member's turn is asked for again, whoever opened it: its
    # thread takes no message, and a job reaches it only from Aqua.
    member = %{person | agent: "planner"}
    assert Turn.again(member) == :ask
    assert Turn.again(%{member | origin: "programmatic"}) == :ask
    assert Turn.again(%{member | sent_by: "aqua", request_id: "msg_req"}) == :ask
  end
end
