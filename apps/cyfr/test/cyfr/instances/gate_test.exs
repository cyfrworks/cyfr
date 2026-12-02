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

  test "an opening gate admits nothing until it opens, and then issues tickets",
       %{instance: instance} do
    assert Gate.state(instance) == :opening
    assert {:error, :closed} = Gate.admit(instance)
    assert :ok = Gate.open(instance)
    assert Gate.state(instance) == :open
    assert {:ok, ticket} = Gate.admit(instance)
    assert Gate.tickets(instance) == 1
    assert :ok = Gate.release(ticket)
    assert Gate.tickets(instance) == 0
  end

  test "another activation of the same CYFR is not this gate's", %{instance: instance} do
    :ok = Gate.open(instance)
    other = %Instance{instance | activation: Instance.new_activation()}
    assert {:error, :closed} = Gate.admit(other)
    assert Gate.state(other) == :closed
  end

  test "a holder's death returns its ticket", %{instance: instance} do
    :ok = Gate.open(instance)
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
    :ok = Gate.open(instance)
    :atomics.put(held, 1, 0)
    assert {:error, :closed} = Gate.admit(instance)
    assert Gate.tickets(instance) == 0
  end

  test "shut is final: nothing is admitted and nothing opens it again", %{instance: instance} do
    :ok = Gate.open(instance)
    assert :ok = Gate.shut(instance)
    assert Gate.state(instance) == :closed
    assert {:error, :closed} = Gate.admit(instance)
    assert {:error, :closed} = Gate.open(instance)
  end

  test "an admission its caller stopped waiting for leaves no ticket out",
       %{instance: instance, gate: gate} do
    :ok = Gate.open(instance)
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
    :ok = Gate.open(instance)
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
    :ok = Gate.open(instance)
    :ok = stop_supervised(Gate)
    assert {:error, :closed} = Gate.admit(instance)
    assert Gate.state(instance) == :closed
    assert Gate.tickets(instance) == 0
  end
end
