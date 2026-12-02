# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Lapse do
  @moduledoc """
  Ends a running execution whose attempt stopped without closing it.

  A lapse closes the attempt `lapsed` with outcome `uncertain`, fenced on
  the attempt and the lease that was seen, so a renewal that landed since
  matches nothing; fails the row with an `execution.lapsed` event and
  settles its open descendants in the same transaction
  (`Arca.Execution.mark_failed_if_running/3`); then fires the failure
  telemetry, publishes the event, and stops the descendants
  (`Opus.Dispatch.settled/2`).

  Four things find such an attempt: the sweeper, by its lapsed lease
  (`Opus.Sweeper`); a worker service's report that a runner
  exited, by the attempts it was started with
  (`Opus.Host.runner_exited/2`); the worker watch, by the boot
  it stopped hearing from or saw replaced
  (`Opus.WorkerWatch`); and an attempt whose waiter exited, by
  its own id (`Opus.Attempt`).

  A lapse says "Execution terminated: runner stopped without cleanup", but
  one of a report whose runner the kernel ended for memory says that, by
  the limit that ended it (`ended_for_memory/1`).

  Each entry takes the CYFR whose file holds the rows. An opening that
  does not act for that CYFR (`Arca.ControlPlane.owner/1`) lapses nothing:
  the rows are the holder's to settle.
  """

  require Logger

  alias Opus.{Dispatch, Events, Telemetry}

  @message "Execution terminated: runner stopped without cleanup"

  @doc """
  Lapse the execution of `record` in `instance` — the row's map with its
  current attempt's `attempt` and `lease_until` beside it
  (`Arca.Execution.list_stale_running/3`). Answers whether it lapsed.
  """
  @spec lapse(Prima.Instance.t(), map()) :: boolean()
  def lapse(%Prima.Instance{} = instance, record), do: lapse(instance, record, nil)

  # Its callers are timers (`Opus.Sweeper`): it lapses only while an
  # opening of `instance` acts, never for one that holds the lease before
  # its checks pass.
  defp lapse(instance, record, memory) do
    match?({:ok, _activation}, Arca.ControlPlane.owner(instance)) and
      lapse_owned(instance, record, memory)
  end

  @doc """
  What a run says whose runner the kernel ended for memory, by the limit
  that ended it (`t:Prima.HostAPI.memory_end/0`): `Prima.Refusal`'s
  sentence for `{:memory, "The run", cause}`.
  """
  @spec ended_for_memory(:cap | :machine | :either) :: String.t()
  def ended_for_memory(cause) when cause in [:cap, :machine, :either],
    do: Prima.Refusal.message({:memory, "The run", cause})

  # A lapse's words, by the memory limit that ended its runner where a
  # report named one.
  defp message(nil), do: @message
  defp message(memory), do: ended_for_memory(memory)

  defp lapse_owned(instance, record, memory) do
    now = DateTime.utc_now()
    duration_ms = DateTime.diff(now, record.started_at, :millisecond)
    message = message(memory)

    case fail_row(instance, record, memory, now, duration_ms) do
      {:ok, {0, _event_seq, _closed_questions, _settled}} ->
        false

      {:ok, {_count, event_seq, closed_questions, settled}} ->
        lapsed(
          instance,
          record,
          message,
          {event_seq, closed_questions, settled},
          now,
          duration_ms
        )

        true

      :error ->
        false
    end
  end

  # A lapse retires work: it needs the attempt's stored stamp, never a
  # grant that still stands (`Cyfr.Boundaries.system_responsibilities/0`).
  # A failure here commits nothing, and the lapse did not happen.
  defp fail_row(instance, record, memory, now, duration_ms) do
    failed =
      Arca.Execution.mark_failed_if_running(
        instance,
        record.id,
        %{
          completed_at: now,
          duration_ms: duration_ms,
          error_message: message(memory),
          error_class: "uncertain"
        },
        attempt: record.attempt,
        lease_until: record.lease_until,
        ended_by: memory,
        grant: stamp(record),
        verify: &Sanctum.ExecutionStanding.stamp_only/1
      )

    {:ok, failed}
  rescue
    exception ->
      Logger.error(
        "[Opus.Lapse] #{record.id} could not be lapsed: #{Prima.LogFilter.exception_message(exception)}"
      )

      :error
  catch
    :exit, reason ->
      Logger.error(
        "[Opus.Lapse] #{record.id} could not be lapsed: #{Prima.LogFilter.inspect_reason(reason)}"
      )

      :error
  end

  # The row is failed: the lapse stands done whatever follows. Its
  # telemetry, its event and its descendants' stop each run whatever the
  # one before it did, so a publication that cannot be made never leaves a
  # descendant running.
  defp lapsed(instance, record, message, {event_seq, closed_questions, settled}, now, duration_ms) do
    Logger.info("[Opus.Lapse] #{record.id} lapsed after #{duration_ms}ms")

    after_commit(record, "questions", fn ->
      Opus.Record.questions_ended(instance, record.athanor_id, closed_questions)
    end)

    after_commit(record, "telemetry", fn ->
      Telemetry.row_failed(instance, record, %{
        error: message,
        error_class: :uncertain,
        ended_at: now,
        duration_ms: duration_ms
      })
    end)

    after_commit(record, "event", fn ->
      owner = Prima.Actor.in_athanor(instance, record.athanor_id)

      Events.publish(record.id, owner, "execution.lapsed", event_seq, %{
        "status" => "failed",
        "error" => message
      })
    end)

    after_commit(record, "descendants' stop", fn -> Dispatch.settled(instance, settled) end)
  end

  defp after_commit(record, what, fun) do
    fun.()
  rescue
    exception ->
      Logger.error(
        "[Opus.Lapse] #{record.id} lapsed, but its #{what} failed: " <>
          Prima.LogFilter.exception_message(exception)
      )
  catch
    :exit, reason ->
      Logger.error(
        "[Opus.Lapse] #{record.id} lapsed, but its #{what} failed: " <>
          Prima.LogFilter.inspect_reason(reason)
      )
  end

  # The stamp the lapsing attempt carries, as the scan read it. Both
  # columns are required of every attempt row; a row without a valid
  # stamp is damaged, and its lapse fails (logged above) rather than
  # writing under another stamp.
  defp stamp(%{athanor_id: athanor_id, athanor_generation: generation}) do
    {:ok, grant} = Prima.ExecutionGrant.new(athanor_id, generation)
    grant
  end

  @doc """
  Lapse each of `instance`'s `attempts` that was dispatched to the worker
  service `service_id` (nil for one the control plane holds itself) on its boot
  `boot_id`, is claimed by `runner` when one is given, and still owns its
  running execution, saying that it ran out of memory where `memory`, a
  report's, names the limit that ended its runner
  (`ended_for_memory/1`), and recording that limit on the attempt it
  lapses (`Arca.ExecutionAttempts`' `ended_by`). `{:error, :unavailable}`
  when the store cannot list them.
  """
  @spec dispatched(
          Prima.Instance.t(),
          String.t() | nil,
          String.t(),
          String.t() | nil,
          [String.t()],
          Prima.HostAPI.memory_end()
        ) :: :ok | {:error, :unavailable}
  def dispatched(
        %Prima.Instance{} = instance,
        service_id,
        boot_id,
        runner,
        attempts,
        memory \\ nil
      )
      when is_binary(boot_id) and is_list(attempts) do
    case listed(instance, service_id, boot_id, runner, attempts, memory) do
      {:ok, _lapsed} -> :ok
      {:error, :unavailable} = unavailable -> unavailable
    end
  end

  @doc """
  Lapse each of `instance`'s `attempts` that was dispatched to the worker
  service `service_id` on its boot `boot_id`, whichever runner claimed it, and
  still owns its running execution: what a boot that is gone means for
  them (`Opus.WorkerWatch`). Answers the records it lapsed, each
  as `Arca.Execution.list_running_dispatched/4` lists it, so the caller can
  stop the attempt process open for each; `{:error, :unavailable}` when the
  store cannot list them.
  """
  @spec boot(Prima.Instance.t(), String.t(), String.t(), [String.t()]) ::
          {:ok, [map()]} | {:error, :unavailable}
  def boot(%Prima.Instance{} = instance, service_id, boot_id, attempts)
      when is_binary(service_id) and is_binary(boot_id) and is_list(attempts) do
    listed(instance, service_id, boot_id, nil, attempts, nil)
  end

  defp listed(_instance, _service_id, _boot_id, _runner, [], _memory), do: {:ok, []}

  defp listed(instance, service_id, boot_id, runner, attempts, memory) do
    case Arca.Execution.list_running_dispatched(instance, attempts, service_id, boot_id, runner) do
      records when is_list(records) ->
        {:ok, Enum.filter(records, &lapse(instance, &1, memory))}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  catch
    :exit, reason ->
      Logger.error(
        "[Opus.Lapse] attempts of #{boot_id} not listed: #{Prima.LogFilter.inspect_reason(reason)}"
      )

      {:error, :unavailable}
  end
end
