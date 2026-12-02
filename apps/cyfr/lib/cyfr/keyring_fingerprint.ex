# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.KeyringFingerprint do
  @moduledoc """
  Which keyring this database was sealed with, checked at every boot.

  Compares key material rather than labels: two keyrings can name
  different keys with one label. A mismatch refuses boot before new rows can
  be sealed under a key different from the database's recorded primary.

  The fingerprint is of the PRIMARY only — `sha256("cyfr-keyring-fingerprint|"
  <> label <> "|" <> key)` — so a keyring that gains a decrypt-only
  secondary reads as a rotation in progress, not a fork. It is recorded on
  first boot and compared on every later one; a mismatch refuses the boot.

  Accepting a different keyring is deliberate and named: set
  `CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT` to the fingerprint this boot
  reports, for one boot. Accepting records the new keyring; it does not
  restore decryptability. Rows sealed under a label the new keyring does
  not carry stay unreadable, which is why a rotation keeps the old label
  among `keys`, re-seals every row under the new primary with CYFR
  stopped (`Cyfr.Release.rotate_cipher_keys/1`, which holds the database
  while it runs), and boots with the flag, before the old label is
  dropped.
  """

  require Logger

  @key "crypto_keyring_fingerprint"
  @accept_var "CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT"

  @type keyring :: %{primary: String.t(), keys: %{String.t() => binary()}}

  @doc "The fingerprint of a keyring's primary key."
  @spec compute(keyring()) :: String.t()
  def compute(%{primary: label, keys: keys}) when is_binary(label) and is_map(keys) do
    Prima.Digest.sha256_hex(
      "cyfr-keyring-fingerprint|" <> label <> "|" <> Map.fetch!(keys, label)
    )
  end

  @doc """
  Compare this opening's keyring with the one `instance`'s file recorded.

    * `:ok` — same primary as recorded.
    * `{:recorded, fp}` — first boot; the fingerprint is now on record.
    * `{:accepted, fp, previous}` — a different primary, accepted by the
      operator naming exactly this fingerprint.
    * `{:error, message}` — a different primary nobody accepted, or a
      store that cannot answer. The message is the boot refusal.
  """
  @spec verify(Prima.Instance.t(), keyring(), String.t() | nil) ::
          :ok
          | {:recorded, String.t()}
          | {:accepted, String.t(), String.t()}
          | {:error, String.t()}
  def verify(%Prima.Instance{} = instance, keyring, accept),
    do: verify(instance, keyring, accept, 2)

  defp verify(_instance, _keyring, _accept, 0),
    do:
      {:error,
       "[Cyfr] FATAL: the keyring fingerprint row changed underneath this boot twice; another boot is racing it"}

  defp verify(instance, keyring, accept, attempts) do
    fingerprint = compute(keyring)

    case Arca.ServerMetaStorage.get(instance, @key) do
      {:ok, ^fingerprint} ->
        :ok

      {:error, :not_found} ->
        case Arca.ServerMetaStorage.put_new(instance, @key, fingerprint) do
          {:ok, :recorded} -> {:recorded, fingerprint}
          {:error, :exists} -> verify(instance, keyring, accept, attempts - 1)
          {:error, reason} -> {:error, store_refusal(reason)}
        end

      {:ok, previous} ->
        if accept == fingerprint do
          case Arca.ServerMetaStorage.compare_and_put(instance, @key, previous, fingerprint) do
            :ok -> {:accepted, fingerprint, previous}
            {:error, :stale} -> verify(instance, keyring, accept, attempts - 1)
            {:error, reason} -> {:error, store_refusal(reason)}
          end
        else
          {:error, mismatch_refusal(fingerprint, previous, accept)}
        end

      {:error, reason} ->
        {:error, store_refusal(reason)}
    end
  end

  @doc "`verify/3`, raising the refusal and logging the rest."
  @spec verify!(Prima.Instance.t(), keyring(), String.t() | nil) :: :ok
  def verify!(%Prima.Instance{} = instance, keyring, accept) do
    case verify(instance, keyring, accept) do
      :ok ->
        :ok

      {:recorded, fingerprint} ->
        Logger.info("[Cyfr] Recorded the crypto keyring fingerprint (#{fingerprint}).")
        :ok

      {:accepted, fingerprint, previous} ->
        Logger.warning(
          "[Cyfr] Accepted a different crypto keyring (#{fingerprint}, previously #{previous}). " <>
            "Rows sealed under a label this keyring does not carry will not open. Unset " <>
            "#{@accept_var}; rows not yet re-sealed are re-sealed with CYFR stopped " <>
            "('cyfr down', then Cyfr.Release.rotate_cipher_keys/1), since the task holds " <>
            "the database while it runs."
        )

        :ok

      {:error, message} ->
        raise message
    end
  end

  defp mismatch_refusal(fingerprint, previous, accept) do
    accept_note =
      case accept do
        nil ->
          ""

        value when is_binary(value) ->
          " #{@accept_var} is set to \"#{value}\", which names neither."
      end

    "[Cyfr] FATAL: the crypto keyring is not the one this database was sealed with — " <>
      "recorded fingerprint #{previous}, this boot's #{fingerprint}.#{accept_note} " <>
      "Under a different key, rows sealed before would fail to open while new writes succeed. " <>
      "Restore the " <>
      "keyring, or — for a deliberate rotation that keeps the old label among its keys — " <>
      "re-seal every row with CYFR stopped ('cyfr down', then " <>
      "Cyfr.Release.rotate_cipher_keys/1, which holds the database while it runs) and set " <>
      "#{@accept_var}=#{fingerprint} for one boot. Accepting does not restore " <>
      "decryptability."
  end

  defp store_refusal(reason) do
    Logger.error("[Cyfr] the keyring fingerprint store answered: #{inspect(reason)}")

    "[Cyfr] FATAL: the keyring fingerprint could not be read or recorded; " <>
      "refusing to boot rather than seal rows under an unverified key."
  end
end
