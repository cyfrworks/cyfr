# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Commands do
  @moduledoc """
  The hosting tree's work in flight: a task supervisor in the tree, after
  the index and before the start's recovery
  (`Enterprise.Hosting.Supervisor`), holding the operator's commands
  (`Enterprise.Hosting.Operator`, through `run/2`) and the Waker's
  openings (`Enterprise.Hosting.Waker`). Each is the tree's: it runs in a
  task this supervisor owns and ends with it, so a stop or restart of the
  tree ends every command and every opening of the Waker in flight. Only
  `run/2` takes a command claim; a Waker's opening takes the CYFR's open
  claim (`Enterprise.Hosting.Opener`). Commands and the
  start's recovery (`Enterprise.Hosting.Recovery`) exclude each other by
  the CYFR's command claim, a row at a time: recovery takes a row's claim
  before it finishes or undoes what an ended command left, and leaves a
  row whose claim a running command holds to that command.

  `run/2` runs one command on one CYFR, holding that CYFR's command claim
  (`Enterprise.Hosting.Index.claim_command/1`) for as long as it runs: a
  second command on the same CYFR is refused `:command_under_way` rather
  than queued, since it is most often a retry of the first, whose answer
  is still to come, and the caller asks again once that one has answered.
  The caller waits for the answer; a command that ended before answering
  (its tree restarted, or the tree not running) answers `:ended`, never a
  link.
  """

  @doc false
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts),
    do: Supervisor.child_spec({Task.Supervisor, name: __MODULE__}, id: __MODULE__)

  @doc """
  Run `command` on the CYFR `id` in the hosting tree, holding its command
  claim, and answer its answer: `{:error, :command_under_way}` while
  another command runs on `id`, `{:error, :ended}` when it ended before
  answering.
  """
  @spec run(Prima.Instance.id(), (-> answer)) ::
          answer | {:error, :command_under_way | :ended}
        when answer: term()
  def run(id, command) when is_binary(id) and is_function(command, 0) do
    task =
      Task.Supervisor.async_nolink(__MODULE__, fn ->
        with :ok <- Enterprise.Hosting.Index.claim_command(id), do: command.()
      end)

    case Task.yield(task, :infinity) do
      {:ok, answer} -> answer
      {:exit, _reason} -> {:error, :ended}
    end
  catch
    # No tree is running to own the command.
    :exit, _no_tree -> {:error, :ended}
  end
end
