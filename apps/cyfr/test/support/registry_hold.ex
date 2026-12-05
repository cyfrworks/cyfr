# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.RegistryHold do
  @moduledoc """
  Hold the moment between a registered process's exit and its registry
  forgetting it. An Elixir `Registry` drops a stopped process's entry only
  when the partition linked to it handles the exit signal, after the
  process's monitors and last callers have seen it go; until then a lookup
  still lists the dead pid. With every partition suspended that moment
  lasts until `release/1`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Suspend every partition of `registry`, released at the test's exit if
  not sooner. Answers the partitions, for `release/1`.
  """
  @spec hold!(atom()) :: [pid()]
  def hold!(registry) when is_atom(registry) do
    partitions =
      for {_id, pid, :worker, _modules} <- Supervisor.which_children(registry),
          is_pid(pid),
          do: pid

    true = partitions != []
    on_exit(fn -> release(partitions) end)
    Enum.each(partitions, &:sys.suspend/1)
    partitions
  end

  @doc "Let the held partitions handle the exits they hold."
  @spec release([pid()]) :: :ok
  def release(partitions), do: Enum.each(partitions, &:sys.resume/1)
end
