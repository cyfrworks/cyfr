# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Step do
  @moduledoc """
  The named steps of the hosting operations, where a test can act between
  one change and the next: kill the process mid-operation, or pause it.

  The code calls `reached/1` at each step, after the step's change is
  durable and before the next begins. In a build compiled with the test
  permission (`Prima.TestSeam`) it runs the function the calling test set
  for that step (`Enterprise.Test.Hosting.step!/2`) with the step's name;
  every other build, a release among them, reads nothing and does nothing.

  Steps: `:create_row`, `:create_secrets`, `:create_file`, `:remove_row`,
  `:remove_closed`, `:remove_disks`, `:remove_places`, `:close_persisted`,
  and `:recover_row`, reached by recovery before each row it recovers.
  """

  require Prima.TestSeam

  @steps [
    :create_row,
    :create_secrets,
    :create_file,
    :remove_row,
    :remove_closed,
    :remove_disks,
    :remove_places,
    :close_persisted,
    :recover_row
  ]

  @type step ::
          :create_row
          | :create_secrets
          | :create_file
          | :remove_row
          | :remove_closed
          | :remove_disks
          | :remove_places
          | :close_persisted
          | :recover_row

  # The test's functions by step, a test-run key of no CYFR.
  @key {__MODULE__, :hook}

  @doc "The steps a test can set."
  @spec steps() :: [step()]
  def steps, do: @steps

  @doc """
  The key the test's functions are kept under, a map of step to function
  (`Enterprise.Test.Hosting.step!/2`).
  """
  @spec key() :: {module(), :hook}
  def key, do: @key

  @doc "The code has reached `step`: runs the test's function, if one is set."
  @spec reached(step()) :: :ok
  def reached(step) when step in @steps do
    hooks = Prima.TestSeam.value(%{}, fn -> :persistent_term.get(@key, %{}) end)

    case Map.get(hooks, step) do
      nil -> :ok
      fun when is_function(fun, 1) -> _ = fun.(step)
    end

    :ok
  end
end
