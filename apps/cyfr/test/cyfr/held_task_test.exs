# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.HeldTaskTest do
  @moduledoc """
  A task of an opening's work that outlives its starter (`Cyfr.HeldTask`):
  its starter is answered only once the task holds a ticket of the
  opening's gate, the ticket goes back on every way the task ends, and a
  closing gate refuses it, the task running nothing and its starter told
  `:closing`.
  """
  use ExUnit.Case, async: true

  import Prima.Test.Wait

  alias Cyfr.HeldTask
  alias Cyfr.Instances.Gate
  alias Prima.Instance

  setup do
    instance = %Instance{id: Instance.new_id(), activation: Instance.new_activation()}
    start_supervised!({Gate, {instance, held?: fn -> true end}})
    tasks = start_supervised!(Task.Supervisor)
    %{instance: instance, tasks: tasks}
  end

  # A task that tells the test it runs, then waits for its end.
  defp waiting(test) do
    fn ->
      send(test, {:running, self()})

      receive do
        :finish -> :ok
        :raise -> raise "the task's own failure"
      end
    end
  end

  test "the starter is answered once the task holds its ticket, which its finish returns",
       %{instance: instance, tasks: tasks} do
    assert {:ok, pid} = HeldTask.start_child(tasks, instance, waiting(self()))
    # No wait: the ticket was issued before the answer.
    assert Gate.tickets(instance) == 1
    assert_receive {:running, ^pid}

    send(pid, :finish)
    wait_until(fn -> Gate.tickets(instance) == 0 end, 5_000, "the finished task's ticket")
  end

  @tag :capture_log
  test "a task that fails or is killed returns its ticket", %{instance: instance, tasks: tasks} do
    {:ok, failing} = HeldTask.start_child(tasks, instance, waiting(self()))
    {:ok, killed} = HeldTask.start_child(tasks, instance, waiting(self()))
    assert Gate.tickets(instance) == 2

    send(failing, :raise)
    wait_until(fn -> Gate.tickets(instance) == 1 end, 5_000, "the failed task's ticket")

    Process.exit(killed, :kill)
    wait_until(fn -> Gate.tickets(instance) == 0 end, 5_000, "the killed task's ticket")
  end

  test "a closing gate refuses the task: it runs nothing and its starter hears :closing",
       %{instance: instance, tasks: tasks} do
    assert {:ok, 0} = Gate.begin_close(instance)

    assert {:error, :closing} = HeldTask.start_child(tasks, instance, waiting(self()))
    # The task chose its refusal before it answered it.
    refute_received {:running, _pid}
    assert Gate.tickets(instance) == 0
  end
end
