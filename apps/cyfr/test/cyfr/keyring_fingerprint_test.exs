# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.KeyringFingerprintTest do
  use ExUnit.Case, async: false

  alias Cyfr.KeyringFingerprint

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, instance: Arca.Test.SuiteBoot.instance()}
  end

  defp keyring(label, seed),
    do: %{primary: label, keys: %{label => :crypto.hash(:sha256, seed)}}

  test "first boot records; the same primary passes; a different one refuses", %{
    instance: instance
  } do
    a = keyring("default", "a")
    b = keyring("default", "b")
    fp_a = KeyringFingerprint.compute(a)
    fp_b = KeyringFingerprint.compute(b)

    assert {:recorded, ^fp_a} = KeyringFingerprint.verify(instance, a, nil)
    assert :ok = KeyringFingerprint.verify(instance, a, nil)

    # Same label, different material — the fork the fingerprint exists for.
    assert {:error, message} = KeyringFingerprint.verify(instance, b, nil)
    assert message =~ "FATAL"
    assert message =~ fp_a
    assert message =~ fp_b
    assert message =~ "CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT=#{fp_b}"
    refute message =~ Base.encode64(:crypto.hash(:sha256, "b"))
  end

  test "a decrypt-only secondary is a rotation in progress, not a fork", %{instance: instance} do
    a = keyring("k1", "a")
    with_secondary = %{primary: "k1", keys: Map.put(a.keys, "k0", :crypto.hash(:sha256, "old"))}

    assert {:recorded, _} = KeyringFingerprint.verify(instance, a, nil)
    assert :ok = KeyringFingerprint.verify(instance, with_secondary, nil)
  end

  test "accepting names exactly the new fingerprint, once", %{instance: instance} do
    a = keyring("default", "a")
    b = keyring("default", "b")
    fp_a = KeyringFingerprint.compute(a)
    fp_b = KeyringFingerprint.compute(b)

    assert {:recorded, ^fp_a} = KeyringFingerprint.verify(instance, a, nil)

    assert {:error, message} = KeyringFingerprint.verify(instance, b, "not-a-fingerprint")
    assert message =~ "names neither"

    assert {:accepted, ^fp_b, ^fp_a} = KeyringFingerprint.verify(instance, b, fp_b)
    assert :ok = KeyringFingerprint.verify(instance, b, nil)
    assert {:error, _} = KeyringFingerprint.verify(instance, a, nil)
  end
end
