# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.TurnStateTest do
  @moduledoc """
  The durable turn's vocabulary is one definition: the status sets
  partition every status into open and terminal, and the step, outcome,
  opening and recovery sets are exact.
  """
  use ExUnit.Case, async: true

  alias Prima.TurnState

  test "every status is open or terminal, never both" do
    assert Enum.sort(TurnState.open_statuses() ++ TurnState.terminal_statuses()) ==
             Enum.sort(TurnState.statuses())

    assert MapSet.disjoint?(
             MapSet.new(TurnState.open_statuses()),
             MapSet.new(TurnState.terminal_statuses())
           )

    for status <- TurnState.statuses() do
      assert TurnState.open?(status) != TurnState.terminal?(status)
    end

    refute TurnState.open?("unknown")
    refute TurnState.terminal?(nil)
  end

  test "the sets are exact" do
    assert TurnState.statuses() ==
             ["accepted", "running", "paused", "completed", "failed", "cancelled", "uncertain"]

    assert TurnState.open_statuses() == ["accepted", "running", "paused"]
    assert TurnState.terminal_statuses() == ["completed", "failed", "cancelled", "uncertain"]
    assert TurnState.step_kinds() == ["model", "tool", "ui", "launch", "input"]

    assert TurnState.outcomes() ==
             ["ok", "error", "denied", "skipped", "cancelled", "uncertain"]

    assert TurnState.opening_states() == ["proposed", "dispatched"]
    assert TurnState.recoveries() == ["replay_safe"]
  end

  test "a replay-safe recovery is the one Prima.TurnStep replays" do
    for recovery <- TurnState.recoveries() do
      assert Prima.TurnStep.unresolved(%{kind: "tool", recovery: recovery}) == :replay
    end
  end
end
