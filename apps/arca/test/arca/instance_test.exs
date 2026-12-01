# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.InstanceTest do
  # One `Arca.Instance` runs in a BEAM, registered under its module's name,
  # and `Arca.ControlPlane.owner/0` reads the one open: synchronous.
  use ExUnit.Case, async: false

  alias Arca.Instance.Target

  defp opening do
    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    target = %Target{database: "/var/lib/cyfr/cyfr.db", storage: {:local, "/var/lib/cyfr"}}
    {instance, target}
  end

  setup do
    # Each case starts its own opening.
    refute Process.whereis(Arca.Instance), "an Arca.Instance already runs"
    :ok
  end

  test "owner/0 answers none before any opening" do
    assert Arca.Instance.current() == :none
    assert Arca.ControlPlane.owner() == :none
  end

  test "owner/0 answers the activation of the open instance, and none once it has stopped" do
    {instance, target} = opening()
    pid = start_supervised!({Arca.Instance, {instance, target}})

    assert Arca.Instance.current() == {:ok, instance, target}
    assert Arca.ControlPlane.owner() == {:ok, instance.activation}

    :ok = stop_supervised!(Arca.Instance)
    refute Process.alive?(pid)

    assert Arca.Instance.current() == :none
    assert Arca.ControlPlane.owner() == :none
  end

  test "a supervisor killed outright leaves no owner behind" do
    {instance, target} = opening()
    {:ok, pid} = Arca.Instance.start_link({instance, target})
    Process.unlink(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert Arca.ControlPlane.owner() == :none
  end

  test "the next opening's activation is the owner, never the last one's" do
    {first, target} = opening()
    start_supervised!({Arca.Instance, {first, target}})
    :ok = stop_supervised!(Arca.Instance)

    second = %Prima.Instance{first | activation: Prima.Instance.new_activation()}
    start_supervised!({Arca.Instance, {second, target}})

    assert Arca.ControlPlane.owner() == {:ok, second.activation}
    refute second.activation == first.activation
  end
end
