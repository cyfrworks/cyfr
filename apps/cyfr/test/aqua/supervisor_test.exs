# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.SupervisorTest do
  @moduledoc """
  The recovery of the threads holding an open turn runs at each opening of
  the CYFR, not once at the server's start: the runner group keeps a
  process that recovers the opening acting at its start and every opening
  announced after, each activation once its scan has run.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Cyfr.Bus.InstanceEvent

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  test "the runner group keeps the recovery as a process of its own" do
    {:ok, {_flags, children}} = Aqua.Supervisor.init(thread_recovery: true, status_watch: true)

    %{start: {Supervisor, :start_link, [group, _opts]}} =
      Enum.find(children, &(&1.id == Aqua.RunnerTree))

    recovery =
      group
      |> Enum.map(&Supervisor.child_spec(&1, []))
      |> Enum.find(&(&1.id == Aqua.RunnerRecovery))

    # A process that lives as long as the group, restarted whenever it
    # stops: a child spec's restart is permanent unless it says otherwise.
    assert %{start: {Aqua.RunnerRecovery, :start_link, _}} = recovery
    assert Map.get(recovery, :restart, :permanent) == :permanent
  end

  test "the acting opening is recovered at the start, and each new opening once its scan runs" do
    test = self()
    open = Instances.a()
    assert Arca.ControlPlane.owner?(open, open.activation)

    # The real recovery, reported: the opening it was asked for and what
    # it answered, a scan that ran (`:ok`) or one whose opening did not
    # act (`:not_owner`).
    recover = fn instance ->
      answer = Aqua.Runner.recover_all(instance)
      send(test, {:recovered, instance, answer})
      answer
    end

    recovery = start_supervised!({Aqua.RunnerRecovery, name: nil, recover: recover})
    assert_receive {:recovered, ^open, :ok}, 5_000
    settled!(recovery)

    # The opening already recovered, announced again: nothing more.
    announce!(:opened, open)
    # The announcement reached the recovery from this process, and a scan it
    # started reports here before the recovery hears it end.
    settled!(recovery)
    refute_received {:recovered, _instance, _again}

    # An opening announced while it does not act (still waiting for its
    # lease, or ended at once): its scan does not run, and nothing is
    # recorded, so its next announcement scans again.
    waiting = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    announce!(:opened, waiting)
    assert_receive {:recovered, ^waiting, :not_owner}, 5_000
    settled!(recovery)

    announce!(:opened, waiting)
    assert_receive {:recovered, ^waiting, :not_owner}, 5_000
  end

  defp announce!(kind, instance),
    do: :ok = Cyfr.Bus.broadcast_host(Cyfr.Bus.instances(), InstanceEvent.new(kind, instance))

  # The recovery has heard its scan's answer.
  defp settled!(recovery),
    do: Prima.Test.Wait.wait_until(fn -> :sys.get_state(recovery).running == %{} end, 5_000)
end
