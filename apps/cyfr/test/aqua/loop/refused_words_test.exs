# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.RefusedWordsTest do
  @moduledoc """
  What a refused turn says: the action follows what opened the turn
  (`Aqua.Loop.Turn.again/1`), and a refusal for the brain's grant it
  pinned reads as its row's sentence (`Prima.Refusal`).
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

  # A turn refused for the brain's grant it pinned, given again or taken
  # back since, reads as its row's sentence with what starts it again where
  # it is read; that no reason a turn's record answers ends a turn as its
  # atom is the runner's proof (`Aqua.RunnerTest`), which ends turns
  # through the loop's end.
  test "a turn refused for its brain's pinned grant reads as a sentence in every ending" do
    for then <- [:message, :ask, :none] do
      text = Aqua.Loop.turn_words({:consent_moved, "Aqua", then})
      assert String.ends_with?(text, "."), "#{inspect(then)} reads as #{inspect(text)}"
      refute text =~ "consent_moved"
    end
  end
end
