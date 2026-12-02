# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.KeyringRotationRunbookTest do
  @moduledoc """
  The rotation runbook as one flow, not two halves.

  The fingerprint and the re-seal are each tested alone — a mismatch refuses,
  and `reencrypt_all/3` moves rows onto the primary — but the order between
  them is the part an operator gets wrong, so this walks the two as one. It is not
  "write, rotate, restart": `reencrypt_all/3` seals onto the keyring's
  CURRENT primary, so running it before the primary moves does nothing at all.

  The real sequence, and what this walks: add the new key and point `primary`
  at it while KEEPING the old label among `keys` → the next boot refuses,
  because the recorded fingerprint is the old primary's → accept once by
  name → re-seal every row onto the new primary → drop the old label, and
  the rows are still readable.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.KeyringFingerprint
  alias Sanctum.Cipher
  alias Sanctum.Cipher.Rotation

  @old :crypto.hash(:sha256, "runbook-old")
  @new :crypto.hash(:sha256, "runbook-new")

  @athanor "ath_runbook"

  # The keyring is the one the suite's opening handed Sanctum
  # (`Sanctum.open/2`): each step hands it over again with another ring and
  # the opening's other values unchanged, as a restart under a new
  # configuration does, and the opening's own values are handed back when
  # the test ends, registered before the first change. An opening that
  # ended meanwhile is no one's to restore.
  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    instance = Arca.Test.SuiteBoot.instance()
    values = Sanctum.Values.fetch!(instance)

    on_exit(fn ->
      if match?({:ok, _}, Sanctum.Values.fetch(instance)),
        do: :ok = Sanctum.open(instance, values)
    end)

    {:ok, instance: instance, values: values}
  end

  defp put(%{instance: instance, values: values}, kr),
    do: :ok = Sanctum.open(instance, %{values | keyring: kr})

  defp only_old, do: %{primary: "old", keys: %{"old" => @old}}
  defp both, do: %{primary: "new", keys: %{"new" => @new, "old" => @old}}
  defp only_new, do: %{primary: "new", keys: %{"new" => @new}}

  # A sealed row whose AAD the rotation rebuilds from the row's own columns.
  defp seal_webhook!(instance, name, secret) do
    aad = Sanctum.CipherAAD.webhook_secret(@athanor, name)
    {:ok, ciphertext} = Cipher.encrypt(instance, secret, aad)

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.Webhook, [
        %{
          id: Ecto.UUID.generate(),
          name: name,
          slug: "wh_" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false),
          target_ref: "r:local.x:1.0.0",
          function: "api#run",
          secret_encrypted: ciphertext,
          signature_header: "x-cyfr-signature",
          args_template: "{}",
          enabled: true,
          profile_id: "prof_test",
          athanor_id: @athanor,
          inserted_at: now,
          updated_at: now
        }
      ])

    aad
  end

  test "the documented order works, and the order an operator guesses does not",
       %{instance: instance} = opening do
    # 1. Running under the old key: rows are sealed, the fingerprint recorded.
    put(opening, only_old())
    aad = seal_webhook!(instance, "runbook", "s3cret")
    assert {:recorded, old_fp} = KeyringFingerprint.verify(instance, only_old(), nil)

    # The guess: re-seal before moving the primary. `reencrypt_all/3` targets
    # the CURRENT primary, so there is nothing to move and nothing happens.
    assert {:ok, before} = Rotation.reencrypt_all(instance, :none, [])
    assert before.webhooks.rotated == 0

    # 2. Point `primary` at the new key, KEEPING the old label so the rows
    #    stay decryptable. The next boot refuses: the recorded fingerprint is
    #    the old primary's.
    put(opening, both())
    new_fp = KeyringFingerprint.compute(both())
    assert {:error, message} = KeyringFingerprint.verify(instance, both(), nil)
    assert message =~ "CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT=#{new_fp}"
    refute new_fp == old_fp

    # 3. Accept once, by name. Accepting RECORDS the new keyring; it does not
    #    make anything readable that was not already.
    assert {:accepted, ^new_fp, ^old_fp} = KeyringFingerprint.verify(instance, both(), new_fp)
    assert :ok = KeyringFingerprint.verify(instance, both(), nil)

    # 4. Now the re-seal has somewhere to move the rows to.
    assert {:ok, summary} = Rotation.reencrypt_all(instance, :none, [])
    assert summary.webhooks.rotated >= 1

    # 5. Drop the old label. The rows are still readable, which is the whole
    #    point of having done step 4 before this one.
    put(opening, only_new())
    assert :ok = KeyringFingerprint.verify(instance, only_new(), nil)

    [ciphertext] =
      Arca.Repo.all(
        from(w in "webhooks",
          where: w.athanor_id == ^@athanor and w.name == "runbook",
          select: w.secret_encrypted
        )
      )

    assert {:ok, "s3cret"} = Cipher.decrypt(instance, ciphertext, aad)
  end

  test "dropping the old label without re-sealing first loses the rows",
       %{instance: instance} = opening do
    put(opening, only_old())
    aad = seal_webhook!(instance, "skipped", "s3cret")
    assert {:recorded, _} = KeyringFingerprint.verify(instance, only_old(), nil)

    # Straight to the new keyring with no re-seal and no old label: the
    # fingerprint accepts, and the rows do not come back. Accepting a keyring
    # records it; it never restores decryptability.
    put(opening, only_new())
    only_new_fp = KeyringFingerprint.compute(only_new())

    assert {:accepted, ^only_new_fp, _old} =
             KeyringFingerprint.verify(instance, only_new(), only_new_fp)

    [ciphertext] =
      Arca.Repo.all(
        from(w in "webhooks",
          where: w.athanor_id == ^@athanor and w.name == "skipped",
          select: w.secret_encrypted
        )
      )

    assert {:error, _} = Cipher.decrypt(instance, ciphertext, aad)
  end
end
