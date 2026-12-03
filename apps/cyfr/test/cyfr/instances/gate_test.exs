# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.GateTest do
  use ExUnit.Case, async: true

  alias Cyfr.Instances.Gate
  alias Prima.Instance

  setup do
    held = :atomics.new(1, [])
    :atomics.put(held, 1, 1)
    instance = %Instance{id: Instance.new_id(), activation: Instance.new_activation()}
    gate = start_supervised!({Gate, {instance, held?: fn -> :atomics.get(held, 1) == 1 end}})
    %{instance: instance, gate: gate, held: held}
  end

  test "a gate is open from its start and issues tickets", %{instance: instance} do
    assert Gate.state(instance) == :open
    assert {:ok, ticket} = Gate.admit(instance)
    assert Gate.tickets(instance) == 1
    assert :ok = Gate.release(ticket)
    assert Gate.tickets(instance) == 0
  end

  describe "held/2" do
    test "runs its work under a ticket, returned when the work returns or raises",
         %{instance: instance} do
      assert {:ok, 1} = Gate.held(instance, fn -> Gate.tickets(instance) end)
      assert Gate.tickets(instance) == 0

      assert_raise RuntimeError, fn -> Gate.held(instance, fn -> raise "the work failed" end) end
      assert Gate.tickets(instance) == 0
    end

    test "a closing gate runs nothing and answers :closing; another activation's, :closed",
         %{instance: %Instance{} = instance} do
      test = self()
      assert {:ok, 0} = Gate.begin_close(instance)
      assert {:error, :closing} = Gate.held(instance, fn -> send(test, :ran) end)

      other = %Instance{instance | activation: Instance.new_activation()}
      assert {:error, :closed} = Gate.held(other, fn -> send(test, :ran) end)
      refute_received :ran
      assert Gate.tickets(instance) == 0
    end
  end

  test "another activation of the same CYFR is not this gate's",
       %{instance: %Instance{} = instance} do
    other = %Instance{instance | activation: Instance.new_activation()}
    assert {:error, :closed} = Gate.admit(other)
    assert Gate.state(other) == :closed
  end

  test "a holder's death returns its ticket", %{instance: instance} do
    test = self()

    holder =
      spawn(fn ->
        send(test, {:admitted, Gate.admit(instance)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:admitted, {:ok, _ticket}}
    assert Gate.tickets(instance) == 1
    ref = Process.monitor(holder)
    send(holder, :stop)
    assert_receive {:DOWN, ^ref, :process, ^holder, _reason}
    assert Gate.tickets(instance) == 0
  end

  test "a lease past its known expiry admits nothing", %{instance: instance, held: held} do
    :atomics.put(held, 1, 0)
    assert {:error, :closed} = Gate.admit(instance)
    assert Gate.tickets(instance) == 0
  end

  test "shut is final: nothing is admitted after it", %{instance: instance} do
    assert :ok = Gate.shut(instance)
    assert Gate.state(instance) == :closed
    assert {:error, :closed} = Gate.admit(instance)
    assert :ok = Gate.shut(instance)
    assert Gate.state(instance) == :closed
  end

  test "an admission its caller stopped waiting for leaves no ticket out",
       %{instance: instance, gate: gate} do
    test = self()
    :ok = :sys.suspend(gate)

    # The caller lives on, so its death cannot return a ticket the gate
    # issues once it hears the admission.
    holder =
      spawn_link(fn ->
        send(test, {:admitted, Gate.admit(instance)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:admitted, {:error, :closed}}, 10_000
    :ok = :sys.resume(gate)
    assert Gate.tickets(instance) == 0
    send(holder, :stop)
  end

  test "shut answers once the gate has shut, and not before", %{instance: instance, gate: gate} do
    :ok = :sys.suspend(gate)
    shutting = Task.async(fn -> Gate.shut(instance) end)

    # Past a call's default wait (5 s): the gate has not heard the shut.
    assert Task.yield(shutting, 6_000) == nil
    assert Gate.state(instance) == :open

    :ok = :sys.resume(gate)
    assert Task.await(shutting) == :ok
    assert Gate.state(instance) == :closed
    assert {:error, :closed} = Gate.admit(instance)
  end

  test "a gate that is gone admits nothing", %{instance: instance} do
    :ok = stop_supervised(Gate)
    assert {:error, :closed} = Gate.admit(instance)
    assert Gate.state(instance) == :closed
    assert Gate.tickets(instance) == 0
  end

  describe "stop/1" do
    test "a stopped gate stays closing: reopen/1 is refused, a close's earlier turn included",
         %{instance: instance} do
      assert :ok = Gate.stop([instance])
      assert Gate.state(instance) == :closing
      assert {:error, :closing} = Gate.reopen(instance)
      assert Gate.state(instance) == :closing
      assert {:error, :closing} = Gate.admit(instance)

      closed_first = %Instance{id: Instance.new_id(), activation: Instance.new_activation()}
      start_supervised!(Supervisor.child_spec({Gate, {closed_first, []}}, id: :closed_first))
      assert {:ok, 0} = Gate.begin_close(closed_first)
      assert :ok = Gate.stop([closed_first])
      assert {:error, :closing} = Gate.reopen(closed_first)
      assert Gate.state(closed_first) == :closing
    end

    test "passes over a gate that has ended and still stops the others",
         %{instance: %Instance{} = instance} do
      :ok = stop_supervised(Gate)

      live = %Instance{id: Instance.new_id(), activation: Instance.new_activation()}
      start_supervised!(Supervisor.child_spec({Gate, {live, []}}, id: :live))
      ended_activation = %Instance{live | activation: Instance.new_activation()}

      assert :ok = Gate.stop([instance, ended_activation, live])
      assert Gate.state(live) == :closing
      assert {:error, :closing} = Gate.reopen(live)
    end
  end
end
