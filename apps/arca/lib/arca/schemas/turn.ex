# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Turn do
  @moduledoc """
  A turn: accepted work in a thread and its state. Owned by the athanor; written by the runner for now and by
  the loop that will own the turn.

  `fence` is the turn's: every runner-owned write names it, and a host
  transition that takes the turn from its holder raises it, so a runner
  that lost the turn writes nothing afterwards. Which turn may run at all
  is the thread's claim (`threads.active_turn_id`), not a process.

  `sent_by` records who opened the turn, `"person"` or an agent name.
  `Aqua.Runner` decides who can steer. The person Aqua opened an
  interactive crew job for can steer it even when Aqua is its sender.
  `asking_thread_id` and `request_id` give a crew job's reply address.
  The turn's terminal write records its reply for that address.

  A turn of a workspace thread's room records how it ended its room's
  work on its own row (`ended_as`, `endings/0`): `done` as its report
  said, `stopped` by the person's act, `error` when Aqua could not run
  it, at the room's position then (`ended_seq`, the workspace thread's
  highest `seq` at that write), and the order the room recorded it in
  (`ended_order`, one more than the highest of the room's turns, read
  under the store's one write lock, so no two of a room tie). All three
  are null on a turn that ended nothing (`Arca.TurnStorage`'s "Workspace
  threads").
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  @endings ~w(done stopped error)

  @doc "How a turn ended its room's work, the `turns_ended_as_known` check's."
  @spec endings() :: [String.t()]
  def endings, do: @endings

  schema "turns" do
    field :athanor_id, :string
    field :thread_id, :string
    field :agent, :string
    field :requested_by, :string
    field :sent_by, :string
    field :asking_thread_id, :string
    field :request_id, :string
    field :status, :string
    field :error, :string
    field :accepted_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :message_id, :string
    field :runner_id, :string
    field :fence, :integer
    field :recovery_attempts, :integer, default: 0
    field :recovery_limit, :integer
    # The athanor's security generation the turn was admitted at, written
    # when it starts; nil while it is only accepted (`Arca.TurnStorage`'s
    # "The turn's standing").
    field :athanor_generation, :integer
    field :agent_revision_digest, :string
    field :agent_capability_digest, :string
    field :model, :string
    field :brain_ref, :string
    field :program, :string
    field :options, :string
    field :window_upto_seq, :integer
    field :paused_at, :utc_datetime_usec
    field :ended_as, :string
    field :ended_seq, :integer
    field :ended_order, :integer
    # How the turn was started (`Prima.Origin`'s wire spelling), written
    # when it is accepted.
    field :origin, :string
    field :read_threads, :string, default: "[]"
  end
end
