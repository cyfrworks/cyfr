# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ArchiveWatch do
  @moduledoc """
  Stops an archived athanor's running work.

  Archiving is the identity domain's act: it flips the status, revokes the
  athanor's standing credentials and drops every member's cached caller
  before it returns, because those are authorization properties. What is
  still *running* is this domain's, and the identity domain has no
  business naming it — so the archive announces
  (`Cyfr.Bus.athanor_archived_global/0`) and this watch reacts.

  Best effort: the status gates already refuse new work, so a run this
  fails to reach ends on its own lease. What it must not do is take the
  archive down with it, which is why it runs in its own process rather
  than on the archiving caller's.

  Started when `config :cyfr, :execution_archive_watch_enabled` is true
  (the default). Queries from a permanent process poison the test sandbox
  — the lent connection outlives its owning test — the same reason the
  stale-execution sweeper is gated; test config turns it off and the
  reaction is exercised directly.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger
  require Prima.TestSeam

  # The most running executions one archive cancels: an athanor with more
  # than this has a bigger problem than the archive.
  @cancel_limit 500

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :execution_archive_watch_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      :ignore
    end
  end

  # One watch for the BEAM: it hears the openings on the host's topic
  # first, so a CYFR opened while it subscribes is not missed, then
  # subscribes to each open CYFR's archive topic, and to each one opened
  # later; a closed CYFR's is dropped.
  @impl true
  def init(_opts) do
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    Enum.each(Cyfr.Instances.open_instances(), &watch/1)
    {:ok, %{}}
  end

  @impl true
  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened, instance: instance}, state) do
    watch(instance)
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :closed, instance: instance}, state) do
    :ok = Cyfr.Bus.unsubscribe_global(instance, Cyfr.Bus.athanor_archived_global())
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  # The archive's CYFR is the message's; an opening that no longer acts
  # for it cancels nothing (the rows are its successor's), and nor does
  # one whose gate refuses the cancel a ticket while the CYFR closes: its
  # runs end on their own lease, or by the sweep's retired scan
  # (`Opus.Sweeper`) at its next opening.
  def handle_info(
        %Cyfr.Bus.AthanorArchived{instance: %Prima.Instance{} = instance, athanor_id: athanor_id},
        state
      )
      when is_binary(athanor_id) and athanor_id != "" do
    if match?({:ok, _activation}, Arca.ControlPlane.owner(instance)),
      do: Cyfr.Instances.Gate.held(instance, fn -> cancel_running(instance, athanor_id) end)

    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp watch(instance),
    do: :ok = Cyfr.Bus.subscribe_global(instance, Cyfr.Bus.athanor_archived_global())

  defp cancel_running(instance, athanor_id) do
    if Opus.available?() do
      ctx =
        Sanctum.Context.internal(instance, via: :system, athanor_id: athanor_id, scope: :athanor)

      case Opus.Record.list(ctx, status: :running, limit: @cancel_limit) do
        {:ok, running} ->
          Enum.each(running, fn %{id: id} -> Opus.cancel(ctx, id) end)

        {:error, reason} ->
          Logger.warning(
            "[Opus.ArchiveWatch] #{athanor_id}: running executions not listed " <>
              "(#{inspect(reason)}); they end on their own lease"
          )
      end
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[Opus.ArchiveWatch] cancel on archive failed (#{Prima.LogFilter.exception_message(e)})"
      )

      :ok
  catch
    # A store that answers by exiting — an ownership refusal under the
    # suite's sandbox is one — must not take the watch down with it: the
    # status gates already refuse new work and the runs end on their own
    # lease.
    kind, reason ->
      Logger.warning(
        "[Opus.ArchiveWatch] cancel on archive #{kind}: #{Prima.LogFilter.inspect_reason(reason)}"
      )

      :ok
  end
end
