# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ScheduleChanges do
  @moduledoc """
  The schedules' publisher: a schedule row as a committed write left it, on
  the athanor's schedules topic (`Cyfr.Bus.Schedules`), and the last answer
  an app's schedule stands at, on the app's (`Cyfr.Bus.ScheduleAnswer`).

  `changed/2` follows every write that moves what the row shows (a create,
  an edit, a pause, a resume, a re-resolve, a cursor move, a run or an
  error recorded, an occurrence's start and its run's end) and reads the
  row again rather than trusting what the write answered, which was read
  before its commit. A row of kind `feed`, a deleted row and a row that
  no longer reads announce nothing.

  `removed/2` follows the one delete whose write removed the live row
  (`Arca.CronSchedule.soft_delete/2` answers any other `:not_found`), a
  person's of the schedule or an uninstall's of what it runs, with the row
  as it was. It says too that nothing of it waits for its person any more,
  so a failing schedule or an answer of a deleted one leaves their screens.

  An app is told as its run ends (`answered/4`), and that nothing stands
  after an edit (`waits/2`) or a delete let go of it.

  All run under the schedule's lock (`Cyfr.Bus.Schedules.serialized/3`), so
  once `removed` has left, a later `changed` reads the deleted row and
  announces nothing. Under the lock the row is read only while this
  member holds its slot (`Arca.CronSchedule.get_held/2`): a member that
  lost it announces nothing, whatever it wrote before.
  """

  require Logger

  alias Cyfr.Bus.{ScheduleAnswer, Schedules}

  @doc "The row `schedule_id` as it reads now, announced as `changed`."
  @spec changed(Prima.Actor.t(), String.t()) :: :ok
  def changed(%Prima.Actor{} = actor, schedule_id) when is_binary(schedule_id) do
    Schedules.serialized(actor.instance, schedule_id, fn ->
      case Arca.CronSchedule.get_held(actor, schedule_id) do
        {:ok, %{kind: "schedule", status: status} = row} when status != "deleted" ->
          broadcast(actor, payload(actor, :changed, row))

        {:ok, _feed_or_deleted} ->
          :ok

        {:error, :not_owner} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Cyfr.ScheduleChanges] schedule #{schedule_id} not announced: " <>
              "its row did not read (#{inspect(reason)})"
          )
      end
    end)
  end

  @doc """
  The schedule a committed delete removed, announced as `removed` with the
  row as it was: `row`, the row the delete's own locked read found
  (`Arca.CronSchedule.soft_delete/2`), never an earlier read.
  """
  @spec removed(Prima.Actor.t(), map()) :: :ok
  def removed(%Prima.Actor{} = actor, %{id: id, kind: "schedule"} = row) do
    Schedules.serialized(actor.instance, id, fn ->
      case Arca.CronSchedule.get_held(actor, id) do
        {:ok, _held} ->
          broadcast(actor, payload(actor, :removed, row))
          let_go(actor, row)
          moved(actor, row, :withdrawn)

        {:error, reason} ->
          Logger.warning(
            "[Cyfr.ScheduleChanges] removal of #{id} not announced: #{inspect(reason)}"
          )
      end
    end)
  end

  def removed(%Prima.Actor{}, %{kind: _feed}), do: :ok

  @doc """
  Say that what the schedule `row` has for whoever set it may have moved,
  after a write that dealt with it: for its person its failing or an answer,
  which `Cyfr.TelemetryBridge` reads afresh and tells them, and for an app
  the answer it reads.
  """
  @spec waits(Prima.Actor.t(), map()) :: :ok
  def waits(%Prima.Actor{} = actor, %{kind: "schedule"} = row) do
    Schedules.serialized(actor.instance, row.id, fn -> let_go(actor, row) end)
    moved(actor, row, :changed)
  end

  @doc """
  Hand the app that asked for the schedule `row` what its run of the
  occurrence `occurrence_id` came to, once its end committed: nothing when
  that end left nothing for it, or a later one has taken its place. `read`
  gives the fields of the end's answer (`Cyfr.Bus.ScheduleAnswer`) before
  the lock is taken, for it may be long, and they are told under it only if
  that end still stands.
  """
  @spec answered(Prima.Actor.t(), map(), String.t(), (map() -> map())) :: :ok
  def answered(%Prima.Actor{} = actor, row, occurrence_id, read) do
    with {:ok, [%{id: ^occurrence_id} = ended]} <- stands(actor, row) do
      answer = ScheduleAnswer.new(actor, :answered, read.(ended))

      Schedules.serialized(actor.instance, row.id, fn ->
        with {:ok, [%{id: ^occurrence_id}]} <- stands(actor, row),
             do: tell(actor, row, answer)
      end)
    end
    |> logged(row)
  end

  # Under the schedule's lock: tell the app that asked for `row` that nothing
  # of it stands any more, when nothing does. What a schedule of one time
  # answered stands after the schedule is gone.
  defp let_go(actor, %{set_by: "tincture:" <> _app} = row) do
    with {:ok, []} <- stands(actor, row) do
      tell(actor, row, ScheduleAnswer.new(actor, :removed, schedule_id: row.id))
    end
    |> logged(row)
  end

  defp let_go(_actor, _no_apps), do: :ok

  # On the topic of the app's publisher and name in the row's athanor.
  defp tell(actor, %{set_by: "tincture:" <> app}, answer) do
    with {:ok, %{namespace: publisher, name: name}} <-
           Prima.EntryRef.normalize_flexible("t:" <> app) do
      scope = Arca.FrameState.tincture_scope(actor, publisher, name)
      Cyfr.Bus.broadcast(actor, Cyfr.Bus.schedule_answers(actor, scope), answer)
    end
  end

  defp stands(actor, row),
    do: Arca.ScheduleOccurrences.of_app(actor, row.set_by, schedule_id: row.id)

  defp logged({:error, reason}, row) do
    Logger.warning(
      "[Cyfr.ScheduleChanges] an answer of schedule #{row.id} not told to its app: " <>
        inspect(reason)
    )
  end

  defp logged(_told_or_another_stands, _row), do: :ok

  @doc "The payload a stored schedule row reads as (`Cyfr.Bus.Schedules.row_fields/1`)."
  @spec payload(Prima.Actor.t(), Schedules.kind(), map()) :: Schedules.t()
  def payload(%Prima.Actor{} = actor, kind, row),
    do: Schedules.new(actor, kind, Schedules.row_fields(row))

  defp moved(actor, %{id: id, kind: kind, user_id: user_id}, fact) do
    :telemetry.execute([:cyfr, :schedules, :waits], %{count: 1}, %{
      instance: actor.instance,
      athanor_id: actor.athanor_id,
      user_id: user_id,
      schedule_id: id,
      kind: kind,
      fact: fact
    })
  end

  defp broadcast(actor, payload) do
    case Cyfr.Bus.broadcast(actor, Cyfr.Bus.schedules(actor), payload) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Cyfr.ScheduleChanges] schedule #{payload.schedule_id} not announced: " <>
            inspect(reason)
        )
    end
  end
end
