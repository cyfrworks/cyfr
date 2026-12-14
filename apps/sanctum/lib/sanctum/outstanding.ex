# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Outstanding do
  @moduledoc """
  The work Sanctum runs for an opening of a CYFR past its caller's ticket,
  reported to that opening's close (`outstanding/1`).

  Sanctum takes no ticket of an opening: it never names the host, and its
  work runs under its caller's. Some of it outlives that caller's work, in
  a process of its own that writes to the CYFR's file: a provisioning
  claim's keeper, which renews the claim and, once its attempt is killed,
  stops what the attempt started and gives the claim back; an OAuth
  refresh, which runs on when its caller stops waiting; a session's
  upkeep, started and not awaited; and the give-back of a dead holder's
  budget charge. Each is reported here by the process that starts it, as
  `{kind, pid}`, until it ends.

  The starter reports the process before its own work ends, so while it
  holds its caller's ticket: from the start to the end of the reported
  process, a close of its opening sees one or the other. A give-back of a
  dead holder's charge is the exception: its holder is gone, and its
  ticket with it, before the give-back starts. A charge that give-back
  misses is reclaimed by the sweep (`Sanctum.Authority.sweep_charges/1`).
  """

  use GenServer
  use Prima.InstanceParticipant

  @table __MODULE__

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Report `pid` as `kind` work of `instance`'s opening until it ends, and
  answer once it is reported. Where this server is not running (an
  offline command, which serves no close) nothing is reported.
  """
  @spec report(Prima.Instance.t(), atom(), pid()) :: :ok
  def report(%Prima.Instance{} = instance, kind, pid) when is_atom(kind) and is_pid(pid) do
    GenServer.call(__MODULE__, {:report, instance, kind, pid})
  catch
    :exit, _not_running -> :ok
  end

  @doc """
  The work of `instance`'s opening still running, each as `{kind, pid}`:
  never another CYFR's or another activation's.
  """
  @impl Prima.InstanceParticipant
  @spec outstanding(Prima.Instance.t()) :: [{atom(), pid()}]
  def outstanding(%Prima.Instance{id: id, activation: activation}) do
    for {^id, ^activation, kind, pid} <- :ets.lookup(@table, id), do: {kind, pid}
  rescue
    # The table goes with this server: none is running, and nothing is.
    ArgumentError -> []
  end

  @impl GenServer
  def init(nil) do
    :ets.new(@table, [:duplicate_bag, :protected, :named_table, read_concurrency: true])
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call(
        {:report, %Prima.Instance{id: id, activation: activation}, kind, pid},
        _from,
        monitors
      ) do
    entry = {id, activation, kind, pid}
    :ets.insert(@table, entry)
    {:reply, :ok, Map.put(monitors, Process.monitor(pid), entry)}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, monitors) do
    {entry, monitors} = Map.pop(monitors, ref)
    if entry, do: :ets.delete_object(@table, entry)
    {:noreply, monitors}
  end

  def handle_info(msg, monitors) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, monitors}
  end
end
