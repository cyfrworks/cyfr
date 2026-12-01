# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Executor do
  @moduledoc """
  Which launcher a backend's spawn goes through (`executor/0`): the
  client of cyfr-locus (`Locus.Keeper`) where cyfr-locus started this
  node. The suites run a backend on a machine without cyfr-locus through
  a launcher of their own, compiled from the test support alone and named
  by the test build's application environment (`direct_launcher/0`): no
  release and no development node compiles it, and a node that holds no
  cyfr-locus channel there spawns nothing.
  """

  @doc """
  The launcher the test build runs long-lived processes through when no
  cyfr-locus channel was inherited, or `nil`.

  It isolates and bounds nothing, so it is named by the application
  environment of the test build alone (`apps/locus/mix.exs`) and compiled
  from its test support: every other build compiles no such module, so a
  name that reaches this key from anywhere else resolves to nothing.
  """
  @spec direct_launcher() :: module() | nil
  def direct_launcher do
    case Application.get_env(:locus, :direct_launcher) do
      launcher when is_atom(launcher) and not is_nil(launcher) ->
        if Code.ensure_loaded?(launcher), do: launcher

      _ ->
        nil
    end
  end

  @doc """
  The `Locus.Launcher` a long-lived process is launched with: the keeper's
  client when it is running, the test build's direct launcher otherwise
  where it has one, and `{:error, :no_keeper}` everywhere else. A release
  never runs a long-lived process outside cyfr-locus.
  """
  @spec executor() :: {:ok, module()} | {:error, :no_keeper}
  def executor do
    cond do
      Locus.Keeper.running?() -> {:ok, Locus.Keeper}
      launcher = direct_launcher() -> {:ok, launcher}
      true -> {:error, :no_keeper}
    end
  end
end
