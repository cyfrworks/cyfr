# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.CipherTest do
  use ExUnit.Case, async: false

  alias Sanctum.Cipher

  @k1 :crypto.strong_rand_bytes(32)
  @k2 :crypto.strong_rand_bytes(32)

  setup do
    put_keyring(%{primary: "k1", keys: %{"k1" => @k1}})
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # The keyring is the one the suite's opening handed Sanctum: a test's
  # keyring is handed over again, the suite's restored when it exits.
  defp put_keyring(kr), do: Sanctum.TestContext.change_values!(&%{&1 | keyring: kr})

  defp aad(over \\ %{}) do
    Map.merge(%{purpose: :vault_entry, athanor: "ath_a", name: "ve_1", sub: "github"}, over)
  end

  describe "a versioned envelope" do
    test "round-trips and emits a labeled envelope" do
      {:ok, ct} = Cipher.encrypt(instance(), "sk-secret", aad())

      assert <<0x04, 2, "k1", _iv::binary-size(12), _tag::binary-size(16), _rest::binary>> = ct
      assert {:ok, "k1"} = Cipher.label(ct)
      assert {:ok, {4, "k1"}} = Cipher.envelope(ct)
      assert {:ok, "sk-secret"} = Cipher.decrypt(instance(), ct, aad())
    end

    test "random IV — same plaintext/AAD yields distinct ciphertext, both decrypt" do
      {:ok, c1} = Cipher.encrypt(instance(), "x", aad())
      {:ok, c2} = Cipher.encrypt(instance(), "x", aad())
      assert c1 != c2
      assert {:ok, "x"} = Cipher.decrypt(instance(), c1, aad())
      assert {:ok, "x"} = Cipher.decrypt(instance(), c2, aad())
    end

    test "round-trips empty plaintext" do
      {:ok, ct} = Cipher.encrypt(instance(), "", aad())
      assert {:ok, ""} = Cipher.decrypt(instance(), ct, aad())
    end
  end

  describe "an input that is no envelope" do
    test "garbage and short inputs fail closed" do
      assert {:error, {:decrypt, :unknown_version}} =
               Cipher.decrypt(instance(), <<0x99, 1, 2, 3>>, aad())

      assert {:error, {:decrypt, :truncated}} =
               Cipher.decrypt(instance(), <<0x04, 5, "ab">>, aad())

      assert {:error, {:decrypt, :invalid_input}} = Cipher.decrypt(instance(), :not_binary, aad())
    end
  end

  describe "the athanor binding" do
    setup do
      {:ok, ct} = Cipher.encrypt(instance(), "payload", aad())
      %{ct: ct}
    end

    test "same AAD decrypts", %{ct: ct} do
      assert {:ok, "payload"} = Cipher.decrypt(instance(), ct, aad())
    end

    for {field, val} <- [athanor: "ath_b", name: "ve_other", sub: "google"] do
      test "mismatched #{field} fails closed", %{ct: ct} do
        assert {:error, {:decrypt, :aad_or_key_mismatch}} =
                 Cipher.decrypt(instance(), ct, aad(%{unquote(field) => unquote(val)}))
      end
    end

    test "a row copied to another athanor cannot be opened there", %{ct: ct} do
      assert {:error, {:decrypt, :aad_or_key_mismatch}} =
               Cipher.decrypt(instance(), ct, aad(%{athanor: "ath_b"}))

      # ...and the owning athanor still can.
      assert {:ok, "payload"} = Cipher.decrypt(instance(), ct, aad())
    end

    test "a different purpose cannot decrypt (distinct derived key + AAD)", %{ct: ct} do
      assert {:error, {:decrypt, :aad_or_key_mismatch}} =
               Cipher.decrypt(instance(), ct, aad(%{purpose: :webhook_secret}))
    end

    test "tampering the plaintext envelope header is detected" do
      {:ok, ct} = Cipher.encrypt(instance(), "payload", aad())
      <<v, llen, rest::binary>> = ct
      # Flip the version byte — bound into the AAD, so the tag check fails.
      assert {:error, {:decrypt, :unknown_version}} =
               Cipher.decrypt(instance(), <<0x07, llen, rest::binary>>, aad())

      assert byte_size(<<v>>) == 1
    end
  end

  describe "the user binding" do
    test "absent :user and explicit empty :user are the same AAD" do
      {:ok, ct} = Cipher.encrypt(instance(), "payload", aad())

      assert {:ok, "payload"} = Cipher.decrypt(instance(), ct, aad(%{user: ""}))
    end

    test "a mismatched user frame fails closed" do
      {:ok, ct} = Cipher.encrypt(instance(), "payload", aad(%{user: ""}))

      assert {:error, {:decrypt, :aad_or_key_mismatch}} =
               Cipher.decrypt(instance(), ct, aad(%{user: "alice"}))
    end
  end

  describe "envelope/1" do
    test "rejects malformed headers" do
      assert :error = Cipher.envelope(<<>>)
      assert :error = Cipher.envelope(<<0x07, 2, "k1">>)
      assert :error = Cipher.envelope(<<0x04, 0>>)
      assert :error = Cipher.envelope(<<0x04, 9, "k1">>)
    end
  end

  describe "keyring rotation" do
    test "old-label rows still decrypt after primary moves; new writes use new primary" do
      {:ok, old} = Cipher.encrypt(instance(), "under-k1", aad())

      put_keyring(%{primary: "k2", keys: %{"k1" => @k1, "k2" => @k2}})

      assert {:ok, "under-k1"} = Cipher.decrypt(instance(), old, aad())
      {:ok, fresh} = Cipher.encrypt(instance(), "under-k2", aad())
      assert {:ok, "k2"} = Cipher.label(fresh)
      assert {:ok, "under-k2"} = Cipher.decrypt(instance(), fresh, aad())
    end

    test "retiring a key fails closed with a distinct, actionable error" do
      {:ok, old} = Cipher.encrypt(instance(), "under-k1", aad())
      put_keyring(%{primary: "k2", keys: %{"k2" => @k2}})

      assert {:error, {:decrypt, {:unknown_key_label, "k1"}}} =
               Cipher.decrypt(instance(), old, aad())
    end

    test "primary_label/1 reflects the configured primary" do
      assert Cipher.primary_label(instance()) == "k1"
      put_keyring(%{primary: "k2", keys: %{"k1" => @k1, "k2" => @k2}})
      assert Cipher.primary_label(instance()) == "k2"
    end
  end
end
