# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Outcome do
  @moduledoc """
  How an execution attempt ended, as its runner reports it to CYFR: a
  `:completed` outcome through `c:Prima.HostAPI.complete/2`, a `:failed`
  or `:refused` one through `c:Prima.HostAPI.fail/2`.

  A completed outcome carries the guest's `output` exactly as the runner
  received it. CYFR masks it, checks it against the node's response size,
  stages it and closes the row. A failed outcome carries the `error`
  message the row records. A failed outcome is `abandoned` when the runner
  stopped the guest's component call before it returned (a timeout, a
  lost lease or a cancel): the call's native work may still be running,
  and CYFR counts the kill against the athanor, unless the run waited at a
  question. A refused outcome carries the `error` too: the runner refused
  the call itself, its function or an argument, and nothing of the reagent
  ran. An outcome names the attempt it closes, and CYFR refuses one whose
  attempt is not the calling attempt.

  Every outcome carries the attempt's `uncertain` posts, what its runner
  cannot know the effect of (`Prima.HostAPI.uncertain_ops/0`), which CYFR
  records in the close's own terminal write.

  It crosses as `Prima.HostAPI.read_outcome/2` reads it: each status with
  its own members and no other.
  """

  @enforce_keys [:execution_id, :attempt, :fence, :status, :uncertain]
  defstruct [
    :execution_id,
    :attempt,
    :fence,
    :status,
    :output,
    :error,
    :uncertain,
    abandoned: false
  ]

  @typedoc """
  A post whose effect its runner cannot know: its operation and the key
  CYFR knows it by (`Prima.HostAPI.uncertain_ops/0`).
  """
  @type post :: %{op: String.t(), key: String.t()}

  @type t :: %__MODULE__{
          execution_id: String.t(),
          attempt: String.t(),
          fence: pos_integer(),
          status: :completed | :failed | :refused,
          output: term(),
          error: String.t() | nil,
          abandoned: boolean(),
          uncertain: [post()]
        }
end
