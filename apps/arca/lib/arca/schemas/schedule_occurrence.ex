# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.ScheduleOccurrence do
  @moduledoc """
  One occurrence of a schedule (`Arca.ScheduleOccurrences`): the time it
  was due for, the node that claimed it, the run that started it, a
  reagent's execution (`execution_id`) or the turn an Aqua line's fire
  started (`turn_id`), and how it ended. `state` is `claimed` (taken, not
  yet started), `started` (its run was admitted), then `completed`,
  `failed` or `uncertain`. `note_revision_read` is the revision of the
  schedule's note as the run first read it, 0 for no note, and nil while
  the run has read none. `once` says it was claimed as a one-time
  schedule's one fire. Owned by the athanor through its schedule.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "schedule_occurrences" do
    field :athanor_id, :string
    field :schedule_id, :string
    field :scheduled_for, :utc_datetime_usec
    field :once, :boolean, default: false
    field :state, :string
    field :execution_id, :string
    field :turn_id, :string
    field :attempts, :integer, default: 0
    field :claimed_by, :string
    field :claimed_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :note_revision_read, :integer
  end

  @fields [
    :id,
    :athanor_id,
    :schedule_id,
    :scheduled_for,
    :once,
    :state,
    :execution_id,
    :turn_id,
    :attempts,
    :claimed_by,
    :claimed_at,
    :ended_at,
    :note_revision_read
  ]

  def changeset(row, attrs) do
    row
    |> cast(attrs, @fields)
    |> validate_required([:id, :athanor_id, :schedule_id, :scheduled_for, :state, :claimed_at])
    |> unique_constraint([:schedule_id, :scheduled_for])
  end
end
