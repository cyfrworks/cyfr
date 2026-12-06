# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.Schedules do
  @moduledoc """
  A schedule row of the athanor as a committed write left it, on
  `Cyfr.Bus.schedules/1`: `changed` after a create, an edit, a pause, a
  resume, a cursor move, an occurrence's start and its run's end;
  `removed` once, after its delete, carrying the row as it was. A feed's
  row is never announced here. Distinct from `Cyfr.Bus.ScheduleRun`,
  which carries firings.

  A publisher builds the payload from the stored row (`row_fields/1`) and
  reads and broadcasts it under the schedule's one lock (`serialized/3`),
  so the announcements of one schedule leave in the order of their reads
  and none carries an older row after a newer one. The lock is its CYFR's
  schedule's: another CYFR's schedule of the same id never waits on it.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:changed, :removed]
  @fields [
    :schedule_id,
    :name,
    :reference,
    :cron_expression,
    :status,
    :next_run_at,
    :last_run_at,
    :run_count,
    :error_count
  ]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind, :revision, :at | @fields]

  @type kind :: :changed | :removed

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          revision: non_neg_integer(),
          at: DateTime.t(),
          schedule_id: String.t() | nil,
          name: String.t() | nil,
          reference: String.t() | nil,
          cron_expression: String.t() | nil,
          status: String.t() | nil,
          next_run_at: DateTime.t() | nil,
          last_run_at: DateTime.t() | nil,
          run_count: non_neg_integer() | nil,
          error_count: non_neg_integer() | nil
        }

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor. A kind outside `kinds/0` or a field
  this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields \\ %{}) do
    Payload.build(__MODULE__, [:revision, :at | @fields], Payload.stamped(fields), %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end

  @doc """
  The fields of a stored schedule row (`Arca.CronSchedule`): its id and
  the columns above, `next_run_at` as `next_run_at/1` shows it, never its
  input, metadata, profile, pinned reference, maker or feed columns.
  """
  @spec row_fields(map()) :: keyword()
  def row_fields(%{id: id} = row) do
    [schedule_id: id] ++
      Enum.map(@fields -- [:schedule_id], fn
        :next_run_at -> {:next_run_at, next_run_at(row)}
        field -> {field, Map.fetch!(row, field)}
      end)
  end

  @doc """
  A stored schedule row's next run, as this payload and the `schedule`
  tool's answer both show it: none while the schedule is paused, since it
  runs at no time then. The stored cursor is where a resume starts from,
  never a run that will happen.
  """
  @spec next_run_at(map()) :: DateTime.t() | nil
  def next_run_at(%{status: "paused"}), do: nil
  def next_run_at(%{next_run_at: at}), do: at

  @doc """
  `fun` run under the lock every publisher of `instance`'s schedule
  `schedule_id` reads its row and broadcasts under. The lock is that
  CYFR's: another CYFR's schedule of the same id never waits on it.
  """
  @spec serialized(Prima.Instance.t(), String.t(), (-> term())) :: term()
  def serialized(%Prima.Instance{id: instance_id}, schedule_id, fun)
      when is_binary(schedule_id) and is_function(fun, 0),
      do: :global.trans({{__MODULE__, instance_id, schedule_id}, self()}, fun, [node()])
end
