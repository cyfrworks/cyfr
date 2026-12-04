# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.RemovalTest do
  @moduledoc """
  The operator's removal of one CYFR (`Enterprise.Hosting.Operator.remove/1`,
  `Enterprise.Hosting.Operations`), with A and B hosted side by side and a
  scripted backends service (`Cyfr.Test.ScriptedBackends`): every disk A's
  ledger names is retired and none of B's, then A's places and row go
  while B serves on; a removal asked while A's stored wake time is due is
  refused and accepted once that opening has finished; a close that
  answers `:busy` leaves A open and its row `open`; a removal stopped part
  way is finished by recovery.
  """
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.HostState
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Enterprise.Hosting.{Index, Layout, Operations, Operator}
  alias Enterprise.Test.{Hosted, Hosting}
  alias Prima.Instance.Wire

  @root :crypto.strong_rand_bytes(32)

  setup do
    %{host_state: host_state} = hosting = Hosting.start!()
    fake = Scripted.start(self(), @root)

    _controller =
      Scripted.supervise_controller(
        url: fake.url,
        root: @root,
        tick_ms: 3_600_000,
        host_state: host_state
      )

    assert_receive {:control, "hello", _hello, %{boot: "-"}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000

    a = Hosted.closed!("a")
    b = Hosted.closed!("b")

    # The same local athanors in both ledgers; A's second names a person
    # whose row A's file does not hold.
    locals = ~w(ath_kept ath_person_gone)

    for cyfr <- [a, b],
        local <- locals,
        do: :ok = HostState.record_athanor(host_state, Wire.encode(cyfr.id, local))

    Map.merge(hosting, %{fake: fake, a: a, b: b, locals: locals})
  end

  defp ledger(host_state, cyfr) do
    {:ok, athanors} = HostState.athanors(host_state, cyfr.id)
    Enum.sort(athanors)
  end

  defp folder(cyfr), do: Layout.places(cyfr.id).folder

  # A stand-in for a close that left outbox work: A opened and closed with
  # a stored wake time of now.
  defp closed_due!(cyfr) do
    :ok = Operator.open(cyfr.id)

    persist = fn %{state: :closing} ->
      {:ok, _row} = Index.transition(cyfr.id, :closing, wake_at: DateTime.utc_now())
      :ok
    end

    assert {:ok, _wake_at} = Cyfr.Instances.close(cyfr.id, :operator, persist)

    wait_until(
      fn -> match?({:ok, %{state: :closed}}, Index.fetch(cyfr.id)) end,
      5_000,
      "A closed"
    )
  end

  defp serves!(cyfr) do
    :ok = Operator.open(cyfr.id)
    assert {:ok, instance} = Cyfr.Instances.fetch(cyfr.id)
    assert {:ok, _state} = Sanctum.Newcomer.setup_state(instance)
  end

  test "retires every disk A's ledger names and none of B's, then A's places and row go",
       %{host_state: host_state, a: a, b: b, locals: locals} do
    :ok = Operator.open(a.id)
    :ok = Operator.open(b.id)
    b_ledger = ledger(host_state, b)

    assert Operator.remove(a.id) == :ok

    for local <- locals do
      athanor = Wire.encode(a.id, local)
      assert_received {:control, "remove_disk", %{"athanor" => ^athanor}, _fields}
    end

    refute_received {:control, "remove_disk", %{"athanor" => _b_or_more}, _fields}
    assert ledger(host_state, a) == []
    refute File.exists?(Path.join([host_state, "controller", "athanors", a.id]))
    assert ledger(host_state, b) == b_ledger

    assert Index.fetch(a.id) == :error
    assert Cyfr.Instances.fetch(a.id) == :error
    refute File.exists?(folder(a))
    assert Index.by_host("a.hosting.test") == :error

    assert {:ok, %{state: :open}} = Index.fetch(b.id)
    serves!(b)
  end

  test "a disk not yet removed leaves A removing, and asking again finishes it",
       %{fake: fake, host_state: host_state, a: a} do
    Scripted.set(fake, :disk, "removing")
    assert {:error, {:disks, [:removing]}} = Operator.remove(a.id)
    assert {:ok, %{state: :removing}} = Index.fetch(a.id)
    assert length(ledger(host_state, a)) == 2
    assert File.exists?(folder(a))

    Scripted.set(fake, :disk, "removed")
    assert Operator.remove(a.id) == :ok
    assert Index.fetch(a.id) == :error
    refute File.exists?(folder(a))
  end

  test "is refused while A's stored wake time is due, and accepted once that opening has finished",
       %{host_state: host_state, a: a, b: b} do
    closed_due!(a)

    assert Operator.remove(a.id) == {:error, :pending_work}
    assert {:ok, %{state: :closed, operation: nil, wake_at: %DateTime{}}} = Index.fetch(a.id)
    assert length(ledger(host_state, a)) == 2
    refute_received {:control, "remove_disk", _sent, _fields}

    # The due opening (the Waker's, or the operator's) finishes the work.
    :ok = Operator.open(a.id)
    assert Operator.remove(a.id) == :ok
    assert Index.fetch(a.id) == :error
    serves!(b)
  end

  test "a close that leaves work turns A closed with a wake of now, and removes nothing",
       %{host_state: host_state, a: a} do
    :ok = Operator.open(a.id)
    {:ok, instance} = Cyfr.Instances.fetch(a.id)
    athanor = "ath_outbox"

    record =
      Prima.OutboxRecord.schedule_outcome(%{
        occurrence: %{
          id: "occ_removal",
          athanor_id: athanor,
          scheduled_for: ~U[2026-10-16 12:00:00.000000Z],
          execution_id: "exec_removal",
          note_revision_read: nil
        },
        schedule: %{
          id: "sched_removal",
          profile_id: "prof_removal",
          updated_at: ~U[2026-10-16 12:00:01.000001Z]
        },
        consent_revision: 3,
        keep: {true, "nightly"},
        output: %{"rows" => 1}
      })

    :ok =
      Arca.Instance.bind(instance, fn ->
        Arca.Outbox.put!(Prima.Actor.in_athanor(instance, athanor), record)
      end)

    assert Operator.remove(a.id) == {:error, :pending_work}
    assert {:ok, %{state: :closed, operation: nil, wake_at: wake_at}} = Index.fetch(a.id)
    assert DateTime.compare(wake_at, DateTime.utc_now()) != :gt
    assert length(ledger(host_state, a)) == 2
    assert File.exists?(folder(a))
  end

  # The 30 s are the operator's close's own wait, waited out whole.
  @tag timeout: 120_000
  test "a close that answers :busy leaves A open and serving and its row open",
       %{host_state: host_state, a: a, b: b} do
    :ok = Operator.open(a.id)
    {:ok, instance} = Cyfr.Instances.fetch(a.id)
    test = self()

    holder =
      spawn(fn ->
        send(test, {:holding, Cyfr.Instances.Gate.admit(instance)})
        receive do: (:let_go -> :ok)
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive {:holding, {:ok, _ticket}}, 5_000

    assert Operator.remove(a.id) == {:error, :busy}
    assert {:ok, %{state: :open, operation: nil, wake_at: nil}} = Index.fetch(a.id)
    assert {:ok, ^instance} = Cyfr.Instances.fetch(a.id)
    assert Cyfr.Instances.Gate.state(instance) == :open
    assert length(ledger(host_state, a)) == 2
    refute_received {:control, "remove_disk", _sent, _fields}
    serves!(a)
    serves!(b)
  end

  test "a removal running as the hosting tree restarts ends with it, and the start's " <>
         "recovery finishes it",
       %{host_state: host_state, a: a, b: b} do
    :ok = Operator.open(a.id)
    test = self()

    Hosting.step!(:remove_disks, fn _step ->
      send(test, {:held, self()})
      receive do: (:go -> :ok)
    end)

    remover = Task.async(fn -> Operator.remove(a.id) end)
    assert_receive {:held, command}, 30_000
    Hosting.step!(:remove_disks, fn _step -> :ok end)

    :ok = Hosting.restart!()
    outlived? = Process.alive?(command)
    # A command that outlived the tree goes on from where it was held.
    send(command, :go)
    answer = Task.await(remover, 30_000)
    # Recovery holds each row's command claim while it recovers it, so B
    # takes a command once recovery has given B back: once B is recovered.
    wait_until(
      fn -> Index.fetch(a.id) == :error and Index.recovered?(b.id) end,
      30_000,
      "the removal finished and B recovered"
    )

    assert {outlived?, answer} == {false, {:error, :ended}}
    assert ledger(host_state, a) == []
    refute File.exists?(folder(a))
    serves!(b)
  end

  describe "a removal stopped part way" do
    for step <- [:remove_row, :remove_closed, :remove_disks, :remove_places] do
      test "at #{step} is finished by recovery, and recovered again changes nothing",
           %{host_state: host_state, a: a, b: b} do
        :ok = Operator.open(a.id)
        Hosting.step!(unquote(step), fn _step -> Process.exit(self(), :kill) end)
        assert Operator.remove(a.id) == {:error, :ended}
        Hosting.step!(unquote(step), fn _step -> :ok end)

        assert {:ok, %{state: :removing} = row} = Index.fetch(a.id)
        assert Operations.recover(row) == :ok
        assert Index.fetch(a.id) == :error
        assert ledger(host_state, a) == []
        refute File.exists?(folder(a))
        assert Operations.recover(row) == :ok
        serves!(b)
      end
    end
  end
end
