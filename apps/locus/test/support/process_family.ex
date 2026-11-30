# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Test.ProcessFamily do
  @moduledoc """
  A long-lived process's family through the direct launcher, for the
  tests that end one: `spawn_family!/1` spawns a leader that starts a
  child and names it, `running?/1` says whether an OS process still
  runs, `assert_gone/1` waits until none of some do, and `event_until/2`
  reads a process's events until one is awaited. `ps` is named by absolute path, so a test
  that moves this node's PATH still sees its processes. `no_env/0` and
  `without_cyfr/0` are the environments the suite's own commands run in.
  """

  import ExUnit.Assertions
  import Prima.Test.Wait

  alias Locus.DirectLauncher

  @doc """
  The `env` of a command that needs nothing of this node's environment:
  every inherited name unset. A command named without a path is found on
  this node's PATH before it starts.
  """
  @spec no_env() :: [{String.t(), nil}]
  def no_env, do: for({name, _value} <- System.get_env(), do: {name, nil})

  @doc """
  The `env` of a command that needs this node's environment, as a
  version manager's shim of a toolchain does, and none of CYFR's
  settings: every inherited `CYFR_*` name unset.
  """
  @spec without_cyfr() :: [{String.t(), nil}]
  def without_cyfr,
    do:
      for({name, _value} <- System.get_env(), String.starts_with?(name, "CYFR_"), do: {name, nil})

  # A process that has exited is gone even while its parent has yet to
  # reap it: a zombie holds no memory and runs nothing.
  @doc "Whether the OS process `os_pid` runs."
  @spec running?(non_neg_integer()) :: boolean()
  def running?(os_pid) do
    case System.cmd("/bin/ps", ["-o", "stat=", "-p", Integer.to_string(os_pid)],
           stderr_to_stdout: true,
           env: no_env()
         ) do
      {stat, 0} -> not String.starts_with?(String.trim(stat), "Z")
      {_none, _status} -> false
    end
  end

  @doc "Wait until none of `os_pids` runs, flunking if one still does."
  @spec assert_gone([non_neg_integer()]) :: :ok
  def assert_gone(os_pids) do
    for os_pid <- os_pids,
        do: wait_until(fn -> not running?(os_pid) end, 10_000, "process #{os_pid} to end")

    :ok
  end

  @doc """
  The events of the process `handle`, until `done` holds of one, which is
  answered.
  """
  @spec event_until(map(), (term() -> boolean())) :: term()
  def event_until(%{ref: ref} = handle, done) do
    receive do
      {DirectLauncher, ^ref, event} ->
        if done.(event), do: event, else: event_until(handle, done)
    after
      10_000 -> flunk("the process never sent the event awaited")
    end
  end

  @doc """
  A leader that starts a child, names it on its standard output and waits
  on it, held for the calling process; with `ignore_term`, both ignore the
  term signal, which a child inherits. Answers the process's handle, the
  leader's OS pid and the child's.
  """
  @spec spawn_family!(keyword()) :: {map(), non_neg_integer(), non_neg_integer()}
  def spawn_family!(opts \\ []) do
    trap = if Keyword.get(opts, :ignore_term, false), do: "trap '' TERM; ", else: ""

    spec = %{
      argv: ["/bin/sh", "-c", trap <> "sleep 300 & echo $!; wait"],
      env: %{},
      place: "pl-family-#{System.unique_integer([:positive])}",
      pool: "backends"
    }

    {:ok, handle} = DirectLauncher.spawn([], spec)
    {:stdout, line} = event_until(handle, &match?({:stdout, _bytes}, &1))
    {handle, handle.pid, line |> String.trim() |> String.to_integer()}
  end
end
