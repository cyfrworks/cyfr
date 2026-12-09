# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.TurnState do
  @moduledoc """
  The durable turn's vocabulary: the statuses a turn carries, which of
  them still own work and which are over, the kinds a turn step has, the
  states a step is recorded in, the recovery a call may be reviewed
  with and the outcomes a step closes with. A `paused` turn is one whose
  call's outcome is unknown, waiting on its person.

  Every set is a list of the strings the rows store, so a query can bind
  it and a guard can test membership. Persistence and its transitions
  read these sets; they are defined nowhere else.
  """

  @statuses ["accepted", "running", "paused", "completed", "failed", "cancelled", "uncertain"]
  @open ["accepted", "running", "paused"]
  @terminal ["completed", "failed", "cancelled", "uncertain"]
  @step_kinds ["model", "tool", "ui", "launch", "input"]
  @outcomes ["ok", "error", "denied", "skipped", "cancelled", "uncertain"]
  @opening_states ["proposed", "dispatched"]
  @recoveries ["replay_safe"]

  @typedoc "A turn's status as its row stores it."
  @type status :: String.t()

  @typedoc "A turn's terminal status: one of `terminal_statuses/0`."
  @type terminal :: String.t()

  @doc "Every status a turn can carry."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "The statuses of a turn that still owns work."
  @spec open_statuses() :: [status()]
  def open_statuses, do: @open

  @doc "The statuses of a turn that is over."
  @spec terminal_statuses() :: [terminal()]
  def terminal_statuses, do: @terminal

  @doc "Every kind a turn step can have."
  @spec step_kinds() :: [String.t()]
  def step_kinds, do: @step_kinds

  @doc "Every outcome a turn step can close with."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc "The states a step may be recorded in: proposed, or already dispatched."
  @spec opening_states() :: [String.t()]
  def opening_states, do: @opening_states

  @doc """
  The recoveries a call's step may carry besides none: `replay_safe`, a
  call reviewed safe to dispatch again (`Prima.TurnStep.unresolved/1`).
  """
  @spec recoveries() :: [String.t()]
  def recoveries, do: @recoveries

  @doc "Whether `status` is one a turn that still owns work carries."
  @spec open?(term()) :: boolean()
  def open?(status), do: status in @open

  @doc "Whether `status` is one a turn that is over carries."
  @spec terminal?(term()) :: boolean()
  def terminal?(status), do: status in @terminal
end
