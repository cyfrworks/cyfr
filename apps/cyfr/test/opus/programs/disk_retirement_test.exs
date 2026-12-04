# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.DiskRetirementTest do
  @moduledoc """
  The operator's retirement of a ledger entry's disk
  (`Opus.Programs.retire_disk/1`), against a scripted backends service
  (`Cyfr.Test.ScriptedBackends`): every disk the host's ledger names for
  a CYFR is retired under no opening and reading no archive, and its
  entry is forgotten only once the service answers it removed; another
  CYFR's entries stay.
  """
  use ExUnit.Case, async: false

  alias Cyfr.HostState
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Prima.Instance.Wire

  @root :crypto.strong_rand_bytes(32)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    fake = Scripted.start(self(), @root)
    opts = [url: fake.url, root: @root, tick_ms: 3_600_000]
    opts = if tags[:disk_wait_ms], do: [{:disk_wait_ms, tags[:disk_wait_ms]} | opts], else: opts
    controller = Scripted.supervise_controller(opts)
    assert_receive {:control, "hello", _hello, %{boot: "-"}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000

    # A, a CYFR no opening holds, and B, another.
    a = Prima.Instance.new_id()
    b = Prima.Instance.new_id()
    host_state = :sys.get_state(controller).host_state
    %{fake: fake, controller: controller, host_state: host_state, a: a, b: b}
  end

  # Until the controller has nothing in flight, beside it or queued: a
  # removal it sent, the service told the test before answering it.
  defp await_idle(controller) do
    Prima.Test.Wait.wait_until(fn ->
      state = :sys.get_state(controller)

      state.inflight == nil and state.beside == %{} and :queue.is_empty(state.urgent) and
        :queue.is_empty(state.queue)
    end)
  end

  test "retires every disk the ledger names for a CYFR no opening holds, and none of another's",
       %{controller: controller, host_state: host_state, a: a, b: b} do
    # The second names a person whose row no file holds any more: the
    # ledger needs none.
    mine = for local <- ~w(ath_kept ath_person_gone), do: Wire.encode(a, local)
    theirs = Wire.encode(b, "ath_kept")
    for athanor <- [theirs | mine], do: :ok = HostState.record_athanor(host_state, athanor)

    {:ok, listed} = HostState.athanors(host_state, a)

    for athanor <- listed do
      assert Opus.Programs.retire_disk(athanor) == :ok
      assert_receive {:control, "remove_disk", %{"athanor" => ^athanor} = sent, _fields}, 2_000
      assert Map.keys(sent) == ~w(athanor type version)
    end

    assert Enum.sort(listed) == Enum.sort(mine)
    assert HostState.athanors(host_state, a) == {:ok, []}
    assert HostState.athanors(host_state, b) == {:ok, [theirs]}
    await_idle(controller)
    refute_received {:control, "remove_disk", %{"athanor" => ^theirs}, _fields}
  end

  test "keeps the entry of a disk still being removed, and forgets it once it is removed",
       %{fake: fake, host_state: host_state, a: a} do
    athanor = Wire.encode(a, "ath_slow")
    :ok = HostState.record_athanor(host_state, athanor)

    Scripted.set(fake, :disk, "removing")
    assert Opus.Programs.retire_disk(athanor) == {:error, :removing}
    assert HostState.athanors(host_state, a) == {:ok, [athanor]}

    Scripted.set(fake, :disk, "removed")
    assert Opus.Programs.retire_disk(athanor) == :ok
    assert HostState.athanors(host_state, a) == {:ok, []}
  end

  test "forgets nothing when the service refuses or cannot be reached",
       %{fake: fake, host_state: host_state, a: a} do
    athanor = Wire.encode(a, "ath_refused")
    :ok = HostState.record_athanor(host_state, athanor)

    Scripted.refuse_once(fake, "remove_disk", "conflict")
    assert Opus.Programs.retire_disk(athanor) == {:error, :conflict}
    Scripted.refuse_once(fake, "remove_disk", "unavailable")
    assert {:error, _unknown} = Opus.Programs.retire_disk(athanor)
    Scripted.down(fake)
    assert {:error, _unknown} = Opus.Programs.retire_disk(athanor)

    assert HostState.athanors(host_state, a) == {:ok, [athanor]}
  end

  @tag disk_wait_ms: 300
  test "forgets nothing when no answer comes within the wait",
       %{fake: fake, host_state: host_state, a: a} do
    athanor = Wire.encode(a, "ath_silent")
    :ok = HostState.record_athanor(host_state, athanor)
    Scripted.hold(fake, "remove_disk", 3_000)

    assert {:error, _unknown} = Opus.Programs.retire_disk(athanor)
    assert HostState.athanors(host_state, a) == {:ok, [athanor]}
  end

  test "is refused for an id that names no CYFR's athanor", %{controller: controller} do
    assert Opus.Programs.retire_disk("ath_bare") == {:error, :not_an_athanor}
    await_idle(controller)
    refute_received {:control, "remove_disk", _sent, _fields}
  end
end
