# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.LocusRole do
  @moduledoc """
  A Locus role's process for the core's tests: the test build of
  `cyfr-locus role NAME`, a child process of this VM held in a Port by its
  helper's own process (`Cyfr.Test.RuntimeService` for the runtime,
  `Cyfr.Test.LocusService` for builds), which calls these functions and
  keeps what they answer as its state.

  `start/4` boots the role: its environment built from nothing but its
  settings and the port it is given, `"0"` for a port of the system's
  choosing, and read until its ready line names its address. The binary is
  Locus's test build, which `scripts/locus-bins.sh pair` names and refuses
  when it is missing or not the checkout's. Its standard input is the test
  build's keeper channel: when this VM ends, the role, and every process it
  started, ends with it. `read/2` takes what the role wrote: every line is
  kept among its last and logged here at its level, so a test's captured
  log holds the role's lines. `ended/2` is an end nobody asked for, logged
  as an error with the last lines, after which `port/1` refuses naming it.
  `stop/1` ends the role by its exact pid, and `restart/1` ends it and
  boots another on the port the first took, with the settings it holds.
  """

  require Logger

  @root Path.expand("../../../..", __DIR__)

  # Bounds: an asked end awaited, a boot's ready line read.
  @end_ms 10_000
  @boot_ms 30_000
  # The role's lines kept to say why it ended.
  @kept_lines 40

  @typedoc "A role's process as its helper holds it."
  @type t :: %{
          name: String.t(),
          args: (String.t() -> [String.t()]),
          os: port() | nil,
          os_pid: pos_integer(),
          port: pos_integer() | nil,
          settings: %{String.t() => String.t()},
          lines: :queue.queue(String.t()),
          partial: String.t(),
          ended: String.t() | nil
        }

  @doc "How long an asked end is awaited."
  @spec end_ms() :: pos_integer()
  def end_ms, do: @end_ms

  @doc "How long a boot's ready line is awaited."
  @spec boot_ms() :: pos_integer()
  def boot_ms, do: @boot_ms

  @doc """
  Boot role `name` with `settings` on `port`, its arguments after its name
  `args` of the runner's path, once its ready line names its address; the
  lines it logs before it are logged as it logs them.
  """
  @spec start(String.t(), (String.t() -> [String.t()]), map(), String.t()) ::
          {:ok, t()} | {:error, String.t()}
  def start(name, args, settings, port) do
    [runner, role] = bins!()
    port_name = "LOCUS_" <> String.upcase(name) <> "_PORT"
    # Every inherited variable is unset: the role refuses any LOCUS_ name it
    # does not read, and the control plane's own.
    env =
      Enum.map(System.get_env(), fn {name, _value} -> {String.to_charlist(name), false} end) ++
        Enum.map(Map.put(settings, port_name, port), fn {name, value} ->
          {String.to_charlist(name), String.to_charlist(value)}
        end)

    os =
      Port.open({:spawn_executable, role}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 65_536},
        args: ["role", name | args.(runner)],
        env: env
      ])

    {:os_pid, os_pid} = Port.info(os, :os_pid)

    state = %{
      name: name,
      args: args,
      os: os,
      os_pid: os_pid,
      port: nil,
      settings: settings,
      lines: :queue.new(),
      partial: "",
      ended: nil
    }

    ready(state, System.monotonic_time(:millisecond) + @boot_ms)
  end

  @doc "The role's port, or why it ended."
  @spec port(t()) :: {:ok, pos_integer()} | {:error, String.t()}
  def port(%{ended: nil, port: port}), do: {:ok, port}
  def port(%{ended: ended}), do: {:error, ended}

  @doc "The role's last lines, each once it has been logged here."
  @spec lines(t()) :: [String.t()]
  def lines(state), do: :queue.to_list(state.lines)

  @doc "What the role wrote, read: `{:eol, line}` or `{:noeol, chunk}`."
  @spec read(t(), {:eol | :noeol, binary()}) :: t()
  def read(state, {:noeol, chunk}), do: %{state | partial: state.partial <> chunk}

  def read(state, {:eol, chunk}) do
    line = state.partial <> chunk
    state = %{state | partial: "", lines: keep(state.lines, line)}
    ready = "[Locus] " <> state.name <> " ready on 127.0.0.1:"

    if state.port == nil and String.starts_with?(line, ready) do
      %{state | port: String.to_integer(String.replace_prefix(line, ready, ""))}
    else
      log(line)
      state
    end
  end

  @doc "The role's end that nobody asked for, with its exit code: logged, and every later call refused."
  @spec ended(t(), integer()) :: t()
  def ended(state, code) do
    why =
      "the #{state.name} role ended unasked (exit #{code}); its last lines:\n" <>
        Enum.join(:queue.to_list(state.lines), "\n")

    Logger.error(why)
    %{state | ended: why, os: nil}
  end

  @doc """
  The role ended and another booted on its port with the settings held.
  """
  @spec restart(t()) :: {:ok, t()} | {:error, String.t()}
  def restart(state) do
    :ok = stop(state)
    start(state.name, state.args, state.settings, Integer.to_string(state.port))
  end

  @doc """
  The role's process ended, and its end read. An end already waiting is
  read first, and then nothing is signalled: its pid was reaped, and may by
  now be another process's. Only a child this process has not seen end is
  signalled. Run in the process that opened the role's Port.
  """
  @spec stop(t()) :: :ok
  def stop(%{os: nil}), do: :ok

  def stop(%{os: os, os_pid: os_pid, name: name}) do
    receive do
      {^os, {:exit_status, _code}} -> :ok
    after
      0 ->
        {_, 0} =
          System.cmd("kill", ["-KILL", Integer.to_string(os_pid)],
            env: bare_env(),
            stderr_to_stdout: true
          )

        receive do
          {^os, {:exit_status, _code}} -> :ok
        after
          @end_ms -> raise "the #{name} role, pid #{os_pid}, did not end within #{@end_ms} ms"
        end
    end
  end

  defp ready(%{os: os} = state, deadline) do
    receive do
      {^os, {:data, data}} ->
        state = read(state, data)
        if state.port, do: {:ok, state}, else: ready(state, deadline)

      {^os, {:exit_status, code}} ->
        {:error,
         "the #{state.name} role ended at its boot (exit #{code}): " <>
           Enum.join(:queue.to_list(state.lines), "\n")}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        {:error, "the #{state.name} role printed no ready line within #{@boot_ms} ms"}
    end
  end

  defp keep(lines, line) do
    lines = :queue.in(line, lines)
    if :queue.len(lines) > @kept_lines, do: :queue.drop(lines), else: lines
  end

  # A JSON line at its level; anything else (a refused boot, a stack) as
  # an error.
  defp log(line) do
    case Jason.decode(line) do
      {:ok, %{"level" => level, "message" => message}} when is_binary(message) ->
        Logger.log(level(level), "[Locus] " <> message)

      _ ->
        Logger.error("[Locus] " <> line)
    end
  end

  defp level(name) when name in ~w(emergency alert critical error warning notice info debug),
    do: String.to_existing_atom(name)

  defp level(_name), do: :error

  # This VM's environment unset but for keep: a command run here reads
  # nothing else of it.
  defp bare_env(keep \\ []),
    do: for({name, _value} <- System.get_env(), name not in keep, do: {name, nil})

  # The runner's path, then the role's, refused where either is missing or
  # stale.
  defp bins! do
    case System.cmd(Path.join(@root, "scripts/locus-bins.sh"), ["pair"],
           env: bare_env(~w(PATH CARGO_TARGET_DIR LOCUS_BINS_DIR)),
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.split(out, "\n", trim: true)
      {out, _status} -> raise "Locus's test binaries are not the checkout's: #{out}"
    end
  end
end
