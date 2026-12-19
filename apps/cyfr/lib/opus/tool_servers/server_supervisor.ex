# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.ServerSupervisor do
  @moduledoc """
  DynamicSupervisor for the connections' processes: one
  `Opus.ToolServers.Server` per `connections` row in use (a program
  whose `talk` is `mcp` has its own, `Opus.Programs.Mcp`). Servers are started
  on-demand when `tools/list` is called or a tool is invoked — no
  eager startup loading — and are never restarted by this supervisor: one
  that stops is started again by its next use, so no server's failures
  spend the restart intensity every other server's life depends on. An
  operator's close of an opening stops that opening's servers as it
  quiesces (`quiesce/1`), and its committed close stops any left
  (`close/1`).
  """

  use Prima.InstanceParticipant

  @doc """
  Start a connection's process if not already running, restarting it
  when its stored configuration has changed.

  Registers each server under its opening and its configuration digest
  (`registration/1`). A changed URL, header template, epoch or timeout,
  or a later opening of its CYFR, replaces the process before the next
  call.

  Returns `{:ok, pid}` if started, already running, or restarted. A
  start that meets a process another start of the name put up meanwhile,
  serving another configuration, is refused (`{:error,
  :configuration_moved}`): its caller read a revision that process does
  not serve, and is never handed it.
  """
  def ensure_started(config) do
    value = registration(config)

    case Registry.lookup(Opus.ToolServers.ServerRegistry, key(config)) do
      # The registry drops a stopped process's entry only when its partition
      # handles the exit, after the stopper and every monitor already saw it
      # go; until then the lookup still lists the dead process, which is
      # started again as if absent (registering over a dead entry replaces
      # it). Answering it instead hands the caller a process that answers
      # nothing: a `:noproc` exit, or `:not_running` once the entry is gone.
      [{pid, ^value}] ->
        if Process.alive?(pid), do: {:ok, pid}, else: start_child(config)

      [{pid, _another}] ->
        # Config changed since this process booted, or it serves an
        # earlier opening of the CYFR: replace it. In-flight calls to the
        # old process fail once.
        DynamicSupervisor.terminate_child(__MODULE__, pid)
        start_child(config)

      [] ->
        start_child(config)
    end
  end

  defp start_child(config) do
    case DynamicSupervisor.start_child(
           __MODULE__,
           {Opus.ToolServers.Server, config}
         ) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> standing(pid, config)
      {:error, reason} -> {:error, reason}
    end
  end

  # The process registered under the name when this start tried to: the
  # caller's own only when it serves the caller's configuration.
  defp standing(pid, config) do
    value = registration(config)

    case Registry.lookup(Opus.ToolServers.ServerRegistry, key(config)) do
      [{^pid, ^value}] -> {:ok, pid}
      _another_configuration -> {:error, :configuration_moved}
    end
  end

  @doc """
  Digest over the config a server process serves — the row it serves, its
  epoch, the raw header TEMPLATES (names and vault references, never
  resolved values), url and timeout.
  Every write to a row raises its epoch, so any change to the row, or a
  row deleted and recreated under the same name, changes the digest. It is a SHA-256 of those fields, so two unequal
  configurations are never taken for one. It is the process's identity,
  not the consent's (`Sanctum.ToolServerDigest`), which leaves out the
  epoch and the timeout a process is replaced for. It names no CYFR and
  no opening: the CYFR is the process's registry key
  (`Opus.ToolServers.Server.key/3`) and the opening its registration
  (`registration/1`).
  """
  def config_digest(config) do
    fields =
      {config[:id], config[:epoch], config[:url], config[:headers] || %{}, config[:timeout_ms]}

    :crypto.hash(:sha256, :erlang.term_to_binary(fields, [:deterministic]))
  end

  @doc """
  A server process's registry value: the activation of the opening it
  serves, beside `config_digest/1`. A start or a lookup under another
  activation of the CYFR, a later opening, never meets an earlier
  opening's process.
  """
  @spec registration(keyword() | map()) :: {String.t(), binary()}
  def registration(config),
    do: {Opus.ToolServers.Server.instance!(config).activation, config_digest(config)}

  defp key(config) do
    Opus.ToolServers.Server.key(
      Opus.ToolServers.Server.instance!(config),
      config[:name],
      Opus.ToolServers.Server.athanor_id!(config)
    )
  end

  @doc """
  Every connection's process of `instance`'s CYFR, whichever opening
  of it started the process, which its reconciler pass walks, as `{name,
  athanor_id, pid}`.
  """
  @spec live(Prima.Instance.t()) :: [{String.t(), String.t(), pid()}]
  def live(%Prima.Instance{id: id}) do
    Registry.select(Opus.ToolServers.ServerRegistry, [
      {{{id, :"$1", :"$2"}, :"$3", :_}, [], [{{:"$1", :"$2", :"$3"}}]}
    ])
  end

  @doc """
  Stop every connection's process serving `athanor_id` of `instance`'s
  CYFR, whichever opening of it started the process.
  """
  @spec stop_athanor(Prima.Instance.t(), String.t()) :: :ok
  def stop_athanor(%Prima.Instance{id: id}, athanor_id) when is_binary(athanor_id) do
    Opus.ToolServers.ServerRegistry
    |> Registry.select([{{{id, :_, athanor_id}, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(&DynamicSupervisor.terminate_child(__MODULE__, &1))
  end

  @doc """
  At an operator's close of `instance`'s opening, stop every connection's
  process that opening started, side by side
  (`Opus.Programs.stop_holders/2`), and answer once each has ended; the
  next use after the opening starts it again. Another opening's of the
  CYFR, and another CYFR's, run on.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance), do: Opus.Programs.stop_holders(of_opening(instance))

  @doc """
  The close of `instance`'s opening: every connection's process that
  opening started (its registration's activation, `registration/1`) is
  stopped; another opening's of the CYFR, and another CYFR's, run on.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{} = instance) do
    instance
    |> of_opening()
    |> Enum.each(&DynamicSupervisor.terminate_child(__MODULE__, &1))
  end

  # None once the registry has stopped, as the server stops.
  defp of_opening(%Prima.Instance{id: id, activation: activation}) do
    if Process.whereis(Opus.ToolServers.ServerRegistry) do
      Registry.select(Opus.ToolServers.ServerRegistry, [
        {{{id, :_, :_}, :"$1", {activation, :_}}, [], [:"$1"]}
      ])
    else
      []
    end
  end

  @doc """
  Stop `instance`'s connection process `name` of `athanor_id`.
  """
  @spec stop(Prima.Instance.t(), String.t(), String.t()) :: :ok | {:error, :not_found}
  def stop(instance, name, athanor_id) do
    case Registry.lookup(
           Opus.ToolServers.ServerRegistry,
           Opus.ToolServers.Server.key(instance, name, athanor_id)
         ) do
      [{pid, _}] ->
        DynamicSupervisor.terminate_child(__MODULE__, pid)

      [] ->
        :ok
    end
  end
end
