# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.InstancesTest do
  @moduledoc """
  The one file's owner: the opening the boot makes from the environment's
  description, its lease under the opening's activation, and what losing
  that lease does.

  The lease writes the process-wide standing record, so this file runs
  alone and puts back what it found; each case starts from erased.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 1]

  alias Arca.ControlPlane
  alias Cyfr.Instances
  alias Cyfr.Instances.{Gate, Lease}
  alias Prima.Instance

  @standing_key {Arca.ControlPlane, :standing}
  @generation_key {Arca.ControlPlane, :generation}
  @slot_key {Arca.ControlPlane, :slot}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Process.flag(:trap_exit, true)

    saved = for key <- keys(), do: {key, :persistent_term.get(key, :absent)}
    for key <- keys(), do: :persistent_term.erase(key)

    claim = Application.get_env(:arca, :control_plane_claim_enabled)
    Application.put_env(:arca, :control_plane_claim_enabled, true)

    on_exit(fn ->
      for {key, value} <- saved, do: restore(key, value)
      Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    :ok
  end

  defp keys, do: [@standing_key, @generation_key, @slot_key]
  defp restore(key, :absent), do: :persistent_term.erase(key)
  defp restore(key, value), do: :persistent_term.put(key, value)

  defp activation, do: %Instance{id: Instance.new_id(), activation: Instance.new_activation()}

  # A gate and a lease for `instance`, as an opening starts them, under the
  # test's supervisor; temporary, so a lease that exits is not restarted.
  defp open!(instance, opts \\ []) do
    start_supervised!(Supervisor.child_spec({Gate, {instance, []}}, id: {:gate, instance}))

    lease =
      start_supervised!(
        Supervisor.child_spec({Lease, {instance, [renew_ms: :timer.hours(1)] ++ opts}},
          id: {:lease, instance},
          restart: :temporary
        )
      )

    :ok = Gate.open(instance)
    lease
  end

  # One renew tick, sent and waited on: the lease's own timer is set
  # beyond every case here.
  defp tick(pid) do
    ref = Process.monitor(pid)
    send(pid, :renew)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> {:stopped, reason}
    after
      0 ->
        _ = :sys.get_state(pid)
        Process.demonitor(ref, [:flush])
        :running
    end
  catch
    :exit, _ -> {:stopped, :gone}
  end

  defp row!, do: Arca.Repo.one!(from(l in Arca.Schemas.Lease))

  defp expire! do
    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)
    {1, _} = Arca.Repo.update_all(from(l in Arca.Schemas.Lease), set: [lease_until: past])
    :ok
  end

  describe "the boot's opening" do
    test "opens exactly the environment's description, once" do
      description = Cyfr.RuntimeConfig.instance_description()
      assert Cyfr.Instances.Configured.boot() == [description]
      assert [%Instance{id: id}] = Instances.open_instances()
      assert id == description.id
      assert {:ok, %Instance{id: ^id}} = Instances.fetch(id)
    end

    test "a second caller in this BEAM joins the opening and gets its instance" do
      [open] = Instances.open_instances()
      assert {:ok, ^open} = Instances.open(Cyfr.RuntimeConfig.instance_description())
      assert Instances.open_instances() == [open]
    end

    test "another CYFR sharing the open one's database is refused before anything starts" do
      shared = %{Cyfr.RuntimeConfig.instance_description() | id: Instance.new_id()}
      assert {:error, {:shared, :database}} = Instances.open(shared)
    end
  end

  describe "the lease" do
    test "is taken under the opening's activation and released at its stop" do
      instance = activation()
      lease = open!(instance)

      assert %{owner: owner, generation: generation} = row!()
      assert owner == instance.activation
      assert ControlPlane.held?()

      :ok = stop_supervised({:lease, instance})
      refute Process.alive?(lease)
      assert DateTime.compare(row!().lease_until, Arca.ServerMetaStorage.now!()) != :gt
      assert row!().generation == generation
    end

    test "a renewal that finds the row taken ends the activation: its gate admits nothing" do
      first = activation()
      lease = open!(first)
      {:ok, _ticket} = Gate.admit(first)

      # Another holder took the row over: its fence moved under this one.
      {1, _} =
        Arca.Repo.update_all(from(l in Arca.Schemas.Lease),
          inc: [fence: 1, generation: 1],
          set: [owner: Instance.new_activation()]
        )

      assert {:stopped, {:lease_lost, _}} = tick(lease)
      assert Gate.state(first) == :closed
      assert {:error, :closed} = Gate.admit(first)
      refute ControlPlane.held?()
    end

    test "the next opening is another activation, which takes the row over once it lapsed" do
      first = activation()
      lease = open!(first)
      %{generation: generation, fence: fence} = row!()
      {:ok, ended_slot} = ControlPlane.member_slot()

      # The first opening's lease ran out without a renewal; its successor
      # takes the row over, one generation on.
      expire!()
      assert {:stopped, {:lease_lost, _}} = tick(lease)

      next = %Instance{first | activation: Instance.new_activation()}
      refute Instance.same?(first, next)
      _lease = open!(next)

      assert %{owner: owner, generation: taken, fence: taken_fence} = row!()
      assert owner == next.activation
      assert taken == generation + 1
      assert taken_fence > fence

      # A write made with the ended activation's slot is refused in its
      # own transaction.
      assert {:ok, :lost} =
               Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(ended_slot) end)
    end

    test "with the database out of reach, admission ends at the lease's known expiry" do
      instance = activation()
      _lease = open!(instance)
      assert {:ok, _ticket} = Gate.admit(instance)

      # What the opening believes runs out on its own countdown, whatever
      # the renewals answer.
      :ok = ControlPlane.record({:held, 0})
      refute ControlPlane.held?()
      assert {:error, :closed} = Gate.admit(instance)
    end

    test "an independent claimant of a held file is refused, and nothing is written" do
      holder = activation()
      _lease = open!(holder)

      # The holder's row stands beyond a lease of the claimant's own, so
      # the claimant does not wait it out.
      until = DateTime.add(Arca.ServerMetaStorage.now!(), 60_000, :millisecond)
      {1, _} = Arca.Repo.update_all(from(l in Arca.Schemas.Lease), set: [lease_until: until])
      before = row!()

      assert {:error, :held_elsewhere} =
               Lease.start_link({activation(), [renew_ms: :timer.hours(1)]})

      assert row!() == before
    end

    test "a server connected to another Erlang node refuses to start, before any take" do
      assert {:error, {%RuntimeError{message: message}, _stack}} =
               Lease.start_link({activation(), [nodes: fn -> [:other@host] end]})

      assert message =~ "never distributed"
      assert Arca.Repo.aggregate(from(l in Arca.Schemas.Lease), :count) == 0
    end
  end
end
