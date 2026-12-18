# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Telemetry do
  @moduledoc """
  The lifecycle telemetry of an execution — its start, its completion and
  its failure — and the events its guest pushes to a stream.

  The lifecycle events are audit-bearing — `Arca.AuditHandler` and
  `Cyfr.TelemetryBridge` consume them (`Cyfr.Telemetry.Catalog`) — and are
  distinct from the execution's persistent record (`Opus.Record`).
  `[:cyfr, :opus, :emit]` is for operator metrics. The events a running
  reagent's requests, storage, child and tool calls produce are its
  runner's, which the control plane emits as its worker service reports
  them (`Opus.Host.RunnerEvents`).

  ## Events

  - `[:cyfr, :opus, :execute, :start]` - an execution begins
  - `[:cyfr, :opus, :execute, :stop]` - an execution completes
  - `[:cyfr, :opus, :execute, :exception]` - an execution fails, or its row
    is failed from outside: a descendant by its parent's end, a lapsed row
    by the sweeper; or a caller cancelled it (`status: :cancelled`)
  - `[:cyfr, :opus, :emit]` - a guest's event is pushed to an execution's stream

  ## Measurements

  | Event | Measurements |
  |-------|-------------|
  | `:start` | `%{system_time: integer}` |
  | `:stop` | `%{duration: integer}` |
  | `:exception` | `%{duration: integer}`; `system_time` too for a row failed from outside |

  `duration` is in native units (nanoseconds).

  ## Metadata

  Every lifecycle event carries:
  - `execution_id` - Unique execution identifier (exec_<uuid7>)
  - `reference` - The run's reference, a reagent's (`r:`)
  - `function` - The function the run calls (`Prima.Call`)
  - `user_id` - User who initiated the execution
  - `athanor_id` - The athanor the execution runs in
  - `started_at` - When the row was admitted (UTC)
  - `ended_at` - When the row ended (UTC; stop/exception only)
  - `outcome` - :success or :failure (stop/exception only)
  - `origin` - Who started a root (`Prima.Origin`); nil for a child and a visit
  - `retryable` - Whether `execution.retry` runs it again
    (`Opus.Record.retriable/1`); true only on a failure
  """

  alias Opus.Record

  @doc """
  Emit `[:cyfr, :opus, :execute, :start]` when an execution's row is
  admitted, before any reagent code runs.

  Measurements: `system_time`. Metadata: `execution_id`, `request_id`,
  `reference`, `function`, `user_id`, `athanor_id`, `started_at`,
  `origin`, `visitor_id` (the person a visit's root runs for, nil for a
  run that is no visit) and `retryable: false`.
  """
  @spec execute_start(Record.t()) :: :ok
  def execute_start(%Record{} = record) do
    :telemetry.execute(
      [:cyfr, :opus, :execute, :start],
      %{system_time: System.system_time()},
      %{
        instance: record.instance,
        execution_id: record.id,
        request_id: record.request_id,
        reference: record.reference,
        function: record.function,
        user_id: record.user_id,
        athanor_id: record.athanor_id,
        started_at: record.started_at,
        origin: Record.origin(record),
        visitor_id: record.visitor_id,
        retryable: false
      }
    )
  end

  @doc """
  Emit `[:cyfr, :opus, :execute, :stop]` for a record marked completed.

  Measurements: `duration`. Metadata: that of `execute_start/1`, plus
  `parent_execution_id` (nil for a root), `outcome: :success`, `ended_at`,
  `duration_ms` and `answered`, the case its answer held, `"ok"` or
  `"err"` (`Opus.Record.answered/1`).
  """
  @spec execute_stop(Record.t()) :: :ok
  def execute_stop(%Record{} = record) do
    :telemetry.execute(
      [:cyfr, :opus, :execute, :stop],
      %{duration: native_duration(record)},
      %{
        instance: record.instance,
        execution_id: record.id,
        request_id: record.request_id,
        reference: record.reference,
        function: record.function,
        user_id: record.user_id,
        athanor_id: record.athanor_id,
        # nil for a root; a chain's children name their parent, so a tray
        # counts a piece of work once.
        parent_execution_id: record.parent_execution_id,
        outcome: :success,
        started_at: record.started_at,
        ended_at: record.completed_at,
        duration_ms: record.duration_ms,
        origin: Record.origin(record),
        retryable: false,
        answered: Atom.to_string(Record.answered(record))
      }
    )
  end

  @doc """
  Emit `[:cyfr, :opus, :execute, :exception]` for a record marked failed.

  Measurements: `duration`. Metadata: that of `execute_start/1`, plus
  `parent_execution_id` (nil for a root), `outcome: :failure`, `error`
  (`reason` itself when a string, else its rendered sentence),
  `error_class` (the class the record keeps it under, `Opus.Record.fail/3`),
  `ended_at`, `duration_ms`, and `retryable` as retry's rule reads the
  failed record (`Opus.Record.retryable?/1`), after the write that closed
  its attempt.
  """
  @spec execute_exception(Record.t(), term()) :: :ok
  def execute_exception(%Record{} = record, reason) do
    :telemetry.execute(
      [:cyfr, :opus, :execute, :exception],
      %{duration: native_duration(record)},
      %{
        instance: record.instance,
        execution_id: record.id,
        request_id: record.request_id,
        reference: record.reference,
        function: record.function,
        user_id: record.user_id,
        athanor_id: record.athanor_id,
        # nil for a root; a chain's children name their parent, so a tray
        # counts a piece of work once.
        parent_execution_id: record.parent_execution_id,
        outcome: :failure,
        error: format_error(reason),
        error_class: record.error_class,
        started_at: record.started_at,
        ended_at: record.completed_at,
        duration_ms: record.duration_ms,
        origin: Record.origin(record),
        retryable: Record.retryable?(record)
      }
    )
  end

  @doc """
  Emit `[:cyfr, :opus, :execute, :exception]` for a record a caller
  cancelled, after the cancel's write: the record's `execution_id`,
  `request_id`, `reference`, `function`, `athanor_id`,
  `parent_execution_id`, `started_at`, `ended_at` and `duration_ms`, with
  `user_id` the person the cancel ran as (`cancelled_by`, the server's own
  work names `"system"`), `error: "cancelled"` of class `:cancelled` and
  `status: :cancelled`, so the bridge announces a cancel and not a failure.
  """
  @spec execute_cancelled(Record.t(), String.t() | nil) :: :ok
  def execute_cancelled(%Record{} = record, cancelled_by) do
    :telemetry.execute(
      [:cyfr, :opus, :execute, :exception],
      %{duration: native_duration(record), system_time: System.system_time()},
      %{
        instance: record.instance,
        execution_id: record.id,
        request_id: record.request_id,
        reference: record.reference,
        function: record.function,
        user_id: cancelled_by,
        athanor_id: record.athanor_id,
        parent_execution_id: record.parent_execution_id,
        error: "cancelled",
        error_class: :cancelled,
        status: :cancelled,
        started_at: record.started_at,
        ended_at: record.completed_at,
        duration_ms: record.duration_ms,
        origin: Record.origin(record),
        retryable: false
      }
    )
  end

  @doc """
  Emit `[:cyfr, :opus, :execute, :exception]` for an execution row failed
  from outside its runner — a descendant its parent's end settled, or a
  lapsed row the sweeper retired — after the write that failed it.

  `instance` is the CYFR whose file holds `row`, the stored execution
  (`Arca.Execution`, or the sweeper's scan of it). `failure` is what the write stored: its `error`, `error_class`,
  `ended_at` and `duration_ms`. Measurements: `duration` and
  `system_time`. Metadata: `execution_id`, `request_id`, `reference` and
  `function` (the stored ones, `function` nil when the scan read none),
  `instance`, `user_id`, `athanor_id`, `parent_execution_id` (nil for a root),
  `outcome: :failure`, `started_at` and the failure's fields.
  """
  @spec row_failed(Prima.Instance.t(), map(), %{
          error: String.t(),
          error_class: Prima.Refusal.class(),
          ended_at: DateTime.t(),
          duration_ms: non_neg_integer()
        }) :: :ok
  def row_failed(%Prima.Instance{} = instance, row, %{duration_ms: duration_ms} = failure) do
    :telemetry.execute(
      [:cyfr, :opus, :execute, :exception],
      %{duration: duration_ms * 1_000_000, system_time: System.system_time()},
      %{
        execution_id: row.id,
        request_id: row.request_id,
        reference: row.reference,
        function: Map.get(row, :function),
        instance: instance,
        user_id: row.user_id,
        athanor_id: row.athanor_id,
        # nil for a root; a chain's children name their parent, so a tray
        # counts a piece of work once.
        parent_execution_id: row.parent_execution_id,
        outcome: :failure,
        error: failure.error,
        error_class: failure.error_class,
        started_at: row.started_at,
        ended_at: failure.ended_at,
        duration_ms: duration_ms,
        origin: Record.origin(row),
        # A row failed from outside its runner is a settled descendant or
        # a lapse, uncertain: retry's rule runs neither again.
        retryable: false
      }
    )
  end

  @doc """
  Emit `[:cyfr, :opus, :emit]` when a guest's event is pushed to the stream
  of `execution_id` under `sequence`.

  Measurements: `system_time`, `sequence`. Metadata: `execution_id`.
  """
  @spec emit(String.t(), String.t()) :: :ok
  def emit(execution_id, sequence) do
    :telemetry.execute(
      [:cyfr, :opus, :emit],
      %{system_time: System.system_time(), sequence: sequence},
      %{execution_id: execution_id}
    )
  end

  defp native_duration(%Record{duration_ms: duration_ms}), do: duration_ms * 1_000_000

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: Sanctum.Refusals.render(reason)
end
