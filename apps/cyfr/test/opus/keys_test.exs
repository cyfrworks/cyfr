# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.KeysTest do
  @moduledoc """
  The worker root is the configured `:locus_runtime_root` when one is set, and 32
  random bytes of this boot's own otherwise; every key CYFR issues derives
  from it. Keys are issued under the control plane's generation, `1` for a
  boot that claims none, and under no generation when the control plane
  cannot answer one.
  """

  use ExUnit.Case, async: false

  alias Opus.Keys
  alias Prima.WorkerAuth

  setup do
    # What the suite's opening cached (its generation among it) is put back
    # when the test ends.
    :ok = Cyfr.Test.Lease.keep!()
    previous = Keys.root()
    configured = Application.get_env(:cyfr, :locus_runtime_root)

    on_exit(fn ->
      Application.put_env(:cyfr, :locus_runtime_root, previous)
      Keys.mint()

      if configured,
        do: Application.put_env(:cyfr, :locus_runtime_root, configured),
        else: Application.delete_env(:cyfr, :locus_runtime_root)
    end)

    :ok
  end

  test "a configured worker key is the root every key derives from" do
    root = :crypto.strong_rand_bytes(32)
    Application.put_env(:cyfr, :locus_runtime_root, root)

    # Keys are compared into booleans first: a failure prints whether two
    # matched, never a key.
    minted? = Keys.mint() == root
    kept? = Keys.root() == root
    assign_derived? = Keys.assign_key() == WorkerAuth.assign_key(root)
    worker_derived? = Keys.locus_runtime_key("wrk_1") == WorkerAuth.worker_key(root, "wrk_1")

    assert minted?
    assert kept?
    assert assign_derived?
    assert worker_derived?
  end

  test "the generation is the claim's, 1 without a claim, and refused when it is unknown" do
    instance = Arca.Test.SuiteBoot.instance()
    claim = Application.fetch_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      case claim do
        {:ok, value} -> Application.put_env(:arca, :control_plane_claim_enabled, value)
        :error -> Application.delete_env(:arca, :control_plane_claim_enabled)
      end
    end)

    :ok = Arca.ControlPlane.record_generation(instance, 7)
    assert {:ok, 7} = Keys.generation(instance)

    :ok = Arca.ControlPlane.record_generation(instance, :none)
    assert {:ok, 1} = Keys.generation(instance)

    # A BEAM that claims the control plane and has recorded no
    # generation cannot say which it holds.
    :ok = Arca.ControlPlane.forget_generation(instance)
    Application.put_env(:arca, :control_plane_claim_enabled, true)
    assert {:error, :unavailable} = Keys.generation(instance)
  end

  test "the generation is read from the opening's cached standing, at no query" do
    # Every assignment issued and every host call verified reads this, so
    # it must stay a cached read. `Arca.ControlPlane` answers it from the
    # opening's cached row; nothing on this path may put a query behind it.
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Arca.ControlPlane.record_generation(instance, :none)

    assert {:ok, 1} =
             Arca.Test.QueryCounter.assert_queries(0, fn -> Keys.generation(instance) end)

    :ok = Arca.ControlPlane.record_generation(instance, 9)

    assert {:ok, 9} =
             Arca.Test.QueryCounter.assert_queries(0, fn -> Keys.generation(instance) end)
  end

  # Two openings of one CYFR, an attempt's six fields equal: the ids the
  # worker is sent are equal too, its keys are not, and a header made
  # under the ended opening's keys verifies under its root alone.
  test "an opening's attempt keys are its own, and name its CYFR's ids as the worker is sent them" do
    instance = Arca.Test.SuiteBoot.instance()
    ended = %{instance | activation: Prima.Instance.new_activation()}

    attempt = %{
      athanor_id: "ath_keys",
      execution_id: "exec_keys",
      attempt: "att_keys",
      fence: 1,
      generation: 1,
      service: "wrk_keys"
    }

    {:ok, current} = Keys.attempt_keys(instance, attempt)
    {:ok, before} = Keys.attempt_keys(ended, attempt)

    assert current.attempt == before.attempt

    assert Map.take(current.attempt, [:athanor_id, :execution_id, :attempt]) == %{
             athanor_id: Prima.Instance.Wire.encode(instance, "ath_keys"),
             execution_id: Prima.Instance.Wire.encode(instance, "exec_keys"),
             attempt: Prima.Instance.Wire.encode(instance, "att_keys")
           }

    # Keys are compared into a boolean first: a failure prints whether
    # two matched, never a key.
    same_call? = current.call == before.call
    same_seal? = current.seal == before.seal
    {:ok, seal} = Keys.attempt_seal_key(instance, attempt)
    seal_rederived? = seal == current.seal

    refute same_call?
    refute same_seal?
    assert seal_rederived?

    now = System.system_time(:millisecond)
    standing = %{generation: 1, member: ended.activation}

    fields =
      Map.merge(before.attempt, %{
        boot: "boot_keys",
        runner: "runner_keys",
        member: ended.activation,
        ts: now,
        nonce: "nonce_keys"
      })

    {:ok, header} = WorkerAuth.host_call_header(before.call, fields, "{}")

    assert {:ok, _fields, _hash} =
             WorkerAuth.verify_host_call_header(Keys.opening_root(ended), header, now, standing)

    assert {:error, :bad_mac} =
             WorkerAuth.verify_host_call_header(
               Keys.opening_root(instance),
               header,
               now,
               standing
             )
  end

  test "an opening's member is its activation" do
    instance = Arca.Test.SuiteBoot.instance()
    assert Keys.member(instance) == instance.activation
    assert {:ok, %{member: member}} = Keys.standing(instance)
    assert member == instance.activation
  end

  test "without one, each boot mints a root of its own" do
    Application.delete_env(:cyfr, :locus_runtime_root)

    first = Keys.mint()
    second = Keys.mint()

    same? = first == second
    kept? = Keys.root() == second

    assert {byte_size(first), byte_size(second)} == {32, 32}
    refute same?
    assert kept?
  end
end
