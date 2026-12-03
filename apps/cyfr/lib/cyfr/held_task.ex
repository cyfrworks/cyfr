# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.HeldTask do
  @moduledoc """
  A supervised task of an opening's work that writes and can outlive the
  process that starts it, holding a ticket of the opening's gate
  (`Cyfr.Instances.Gate`) for its whole life.

  The task takes its ticket itself, as its first step, and runs `fun`
  under it (`Cyfr.Instances.Gate.held/2`); its starter waits for that
  admission before it answers. So the starter's own ticket
  (a request's, a socket's) is still out when the task's is issued, and no
  close counts the opening's tickets between the two. A refused admission
  runs nothing: the task ends at once and its starter is answered the
  refusal, `{:error, :closing}` while the opening closes.
  """

  alias Cyfr.Instances.Gate

  @doc """
  Start `fun` under `supervisor` as a task of `instance`'s opening, and
  answer once the task holds its ticket (`{:ok, pid}`) or was refused it,
  `fun` never running: `{:error, :closing}` while the opening closes, and
  `{:error, :control_plane_lost}` once it has ended or no longer acts, as
  every admission of an opening that does not act answers. A task that
  ends before it answers is `{:error, :unavailable}`; a supervisor's
  refusal is its own.
  """
  @spec start_child(Supervisor.supervisor(), Prima.Instance.t(), (-> term())) ::
          {:ok, pid()} | {:error, :closing | :control_plane_lost | :unavailable | term()}
  def start_child(supervisor, %Prima.Instance{} = instance, fun) when is_function(fun, 0) do
    starter = self()
    tag = make_ref()

    started =
      Task.Supervisor.start_child(supervisor, fn ->
        admitted = fn ->
          send(starter, {tag, :admitted})
          fun.()
        end

        case Gate.held(instance, admitted) do
          {:ok, _result} -> :ok
          {:error, _refusal} = refused -> send(starter, {tag, refused})
        end
      end)

    case started do
      {:ok, pid} -> admitted(pid, tag)
      {:error, _reason} = refused -> refused
    end
  end

  defp admitted(pid, tag) do
    monitor = Process.monitor(pid)

    receive do
      {^tag, :admitted} ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid}

      {^tag, {:error, :closing} = closing} ->
        Process.demonitor(monitor, [:flush])
        closing

      {^tag, {:error, :closed}} ->
        Process.demonitor(monitor, [:flush])
        {:error, :control_plane_lost}

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        {:error, :unavailable}
    end
  end
end
