# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.SupervisorTest do
  @moduledoc """
  The recovery of the threads holding an open turn runs at each opening of
  the CYFR, not once at the server's start: the runner group keeps a
  process that recovers the opening open at its start and every opening
  announced after, each activation once.
  """

  use ExUnit.Case, async: false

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

  test "the open opening is recovered at the start, and each new opening once" do
    test = self()
    {:ok, open} = Arca.ControlPlane.owner()

    start_supervised!(
      {Aqua.RunnerRecovery, name: nil, recover: fn -> send(test, {:recovered, self()}) end}
    )

    assert_receive {:recovered, _first}, 5_000

    # The opening already recovered, announced again: nothing more.
    instance = %Prima.Instance{id: Prima.Instance.new_id(), activation: open}
    :ok = Cyfr.Bus.broadcast_global(Cyfr.Bus.instances(), InstanceEvent.new(:opened, instance))
    refute_receive {:recovered, _again}, 200

    # A new opening, as one that follows a lost lease: recovered once.
    next = %{instance | activation: Prima.Instance.new_activation()}
    :ok = Cyfr.Bus.broadcast_global(Cyfr.Bus.instances(), InstanceEvent.new(:closed, instance))
    :ok = Cyfr.Bus.broadcast_global(Cyfr.Bus.instances(), InstanceEvent.new(:opened, next))
    assert_receive {:recovered, _second}, 5_000
    refute_receive {:recovered, _third}, 200
  end
end
