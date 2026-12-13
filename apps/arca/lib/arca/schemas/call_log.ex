# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.CallLog do
  @moduledoc """
  One call log row. The facade is `Arca.CallLog`.

  Each row is one recorded call: what was called, the door it came in by,
  its sanitized input and output, and how it ended.

  ## Schema

  Every row is the projection of one admission decision
  (`Arca.DecisionLog`), written in the same transaction as the decision:
  its start when the call is decided, its completion when the admitted
  work ends.

  - `id` (PK) - This call: the decision's call id (`call_<uuid7>`).
  - `request_id` - The ingress request every call in one chain shares. Group by
    this to see a reagent's whole run: the `execution.run` that started it and
    each tool it reached from inside the sandbox.
  - `user_id` - User who made the request
  - `timestamp` - When the request was received
  - `tool` - Tool name (e.g., "execution", "storage")
  - `action` - Action within tool (e.g., "run", "get")
  - `via` - The door the call came in by (`Prima.Via.doors/0`), required
  - `status` - pending/success/error
  - `duration_ms` - Request duration in milliseconds
  - `routed_to` - Service that handled the request
  - `input` - JSON-encoded request input
  - `output` - JSON-encoded response output
  - `error` - Error message if failed
  - `refusal_class` - A refused call's class (`Prima.Refusal.classes/0`)
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  # The call log status vocabulary, in one place like its sibling stores.
  @statuses ~w(pending success error)

  @doc "Every status a log row can carry."
  def statuses, do: @statuses

  @primary_key {:id, :string, autogenerate: false}
  @timestamps_opts []

  schema "call_logs" do
    field :request_id, :string
    field :user_id, :string
    field :athanor_id, :string
    field :timestamp, :utc_datetime_usec
    field :tool, :string
    field :action, :string
    field :via, :string
    field :status, :string, default: "pending"
    field :duration_ms, :integer
    field :routed_to, :string
    field :input, :string
    field :output, :string
    field :error, :string
    field :refusal_class, :string
  end

  @required_fields [:id, :user_id, :athanor_id, :timestamp, :via, :status]
  @optional_fields [
    :request_id,
    :tool,
    :action,
    :duration_ms,
    :routed_to,
    :input,
    :output,
    :error,
    :refusal_class
  ]

  @doc """
  Creates a changeset for inserting a new call log entry.
  """
  def create_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:via, Enum.map(Prima.Via.doors(), &Prima.Via.to_wire/1))
  end
end
