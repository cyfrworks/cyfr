# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Cipher do
  @moduledoc """
  At-rest encryption of tenant-scoped credential blobs (secrets, OAuth token
  bundles, webhook HMAC secrets, registry push tokens): versioned, AAD-bound,
  keyring-rotatable AES-256-GCM.

  The keyring is the CYFR's own, handed to Sanctum by its owner at its
  opening (`Sanctum.open/2`); nothing derives one. Every seal and open
  names the CYFR it is for, by its instance or an actor of it, and uses
  that CYFR's keyring and no other: a row of one CYFR copied into
  another's file opens under neither key.

  ## Envelope (big-endian)

      version(1) | key_label_len(1) | key_label(L) | iv(12) | tag(16) | ct

  The version byte is `0x04`; any other first byte fails closed. Minimum
  31 bytes (empty ciphertext, 1-byte label).

  ## Tenant binding (AAD)

  `aad_ctx` carries `:purpose` plus the caller's canonical tenant key fields —
  the owning `athanor` id, the logical row `name`, an optional `sub`
  discriminator (e.g. the OAuth provider), and a `user` frame, empty on vault
  entries until per-user credentials exist, so enabling them later re-keys
  nothing. This tuple is bound as AES-GCM additional authenticated data using
  length-prefixed framing (collision-safe — `("a","bc")` cannot frame-collide
  with `("ab","c")`). The version byte and key label are bound too, so the
  otherwise-plaintext envelope header is tamper-evident. A row copied to
  another athanor fails to decrypt.
  """
  @type aad_ctx :: %{required(:purpose) => atom(), optional(atom()) => term()}

  @version 0x04
  @iv_size 12
  @tag_size 16
  @key_len 32
  @default_iterations 100_000

  @typedoc "The CYFR a seal or an open is for: its instance, or an actor of it."
  @type subject :: Prima.Instance.t() | Prima.Actor.t()

  @spec encrypt(subject(), binary(), aad_ctx()) :: {:ok, binary()}
  def encrypt(subject, plaintext, %{purpose: purpose} = ctx) when is_binary(plaintext) do
    instance = instance(subject)
    keyring = keyring!(instance)
    label = keyring.primary
    master = Map.fetch!(keyring.keys, label)
    key = derive_key(instance, label, purpose, master)
    iv = :crypto.strong_rand_bytes(@iv_size)
    aad = build_aad(@version, label, ctx)

    {ct, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, aad, @tag_size, true)

    {:ok,
     <<@version::8, byte_size(label)::8, label::binary, iv::binary, tag::binary, ct::binary>>}
  end

  @spec decrypt(subject(), binary(), aad_ctx()) :: {:ok, binary()} | {:error, term()}
  def decrypt(subject, <<version::8, llen::8, rest::binary>>, %{purpose: purpose} = ctx)
      when version == @version and
             byte_size(rest) >= llen + @iv_size + @tag_size do
    <<label::binary-size(^llen), iv::binary-size(@iv_size), tag::binary-size(@tag_size),
      ct::binary>> = rest

    instance = instance(subject)

    case Map.fetch(keyring!(instance).keys, label) do
      :error ->
        {:error, {:decrypt, {:unknown_key_label, label}}}

      {:ok, master} ->
        key = derive_key(instance, label, purpose, master)
        aad = build_aad(version, label, ctx)

        case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ct, aad, tag, false) do
          plaintext when is_binary(plaintext) -> {:ok, plaintext}
          :error -> {:error, {:decrypt, :aad_or_key_mismatch}}
        end
    end
  end

  def decrypt(_subject, <<version::8, _::binary>>, _ctx) when version == @version,
    do: {:error, {:decrypt, :truncated}}

  def decrypt(_subject, bin, _ctx) when is_binary(bin), do: {:error, {:decrypt, :unknown_version}}
  def decrypt(_subject, _, _ctx), do: {:error, {:decrypt, :invalid_input}}

  @doc """
  Extract the key label from an envelope without decrypting.

  Returns `:error` for anything that is not a well-formed envelope (fail
  closed — the rotation tool treats that as a row to surface, never silently
  skip).
  """
  @spec label(binary()) :: {:ok, binary()} | :error
  def label(bin) do
    case envelope(bin) do
      {:ok, {_version, lbl}} -> {:ok, lbl}
      :error -> :error
    end
  end

  @doc """
  Parse the envelope header without decrypting: `{:ok, {version, key_label}}`.

  Single source of truth for the header layout. `Sanctum.Cipher.Rotation`
  uses it to decide whether a row is already on the primary key.
  """
  @spec envelope(binary()) :: {:ok, {4, binary()}} | :error
  def envelope(<<version::8, llen::8, rest::binary>>)
      when version == @version and byte_size(rest) >= llen and llen > 0 do
    <<lbl::binary-size(^llen), _::binary>> = rest
    {:ok, {version, lbl}}
  end

  def envelope(_), do: :error

  @doc "The current primary key label (the label new writes use)."
  @spec primary_label(Prima.Instance.t()) :: binary()
  def primary_label(%Prima.Instance{} = instance), do: keyring!(instance).primary

  @doc """
  This CYFR's installation key, `{public, private}`: the Ed25519 key it
  signs its own device certificates with and verifies them by
  (`Sanctum.DeviceCerts`), and nothing else. It is held in the keyring:
  its 32-byte seed is derived from the primary key under the frame
  `installation`, as every purpose's key is (`derive_key/3`), so every
  opening of the CYFR holds the same key, and nothing is stored. A keyring
  whose primary changes signs and verifies under a new key from then on:
  a certificate signed before no longer verifies, and its device renews
  through its channel by the key its paired client stores.
  """
  @spec installation_key(Prima.Instance.t()) :: {binary(), binary()}
  def installation_key(%Prima.Instance{} = instance) do
    keyring = keyring!(instance)
    label = keyring.primary
    seed = derive_key(instance, label, :installation, Map.fetch!(keyring.keys, label))
    :crypto.generate_key(:eddsa, :ed25519, seed)
  end

  @doc """
  The keyring of `instance`, as its opening handed it over
  (`Sanctum.open/2`). Raises, naming the CYFR's id alone, when it handed
  none over or its opening ended: a sealed row must never be touched with
  a guessed key, so an absent keyring is a crash and never a default.
  """
  @spec keyring!(Prima.Instance.t()) :: map()
  def keyring!(%Prima.Instance{} = instance), do: Sanctum.Values.fetch!(instance).keyring

  # ============================================================================
  # Internal
  # ============================================================================

  defp instance(%Prima.Instance{} = instance), do: instance
  defp instance(%Prima.Actor{instance: %Prima.Instance{} = instance}), do: instance

  # Length-prefixed framing of the full identifying tuple. Absent fields frame
  # as "" so the AAD is well-defined and identical across encrypt/decrypt for
  # a given purpose. Version + key label are bound so the plaintext header
  # cannot be tampered with undetected.
  defp build_aad(@version, label, %{purpose: purpose} = ctx) do
    IO.iodata_to_binary([
      "cyfrv4",
      <<@version::8>>,
      frame(label),
      frame(Atom.to_string(purpose)),
      frame(field(ctx, :athanor)),
      frame(field(ctx, :name)),
      frame(field(ctx, :sub)),
      frame(field(ctx, :user))
    ])
  end

  defp frame(s) when is_binary(s), do: <<byte_size(s)::32, s::binary>>

  defp field(ctx, key) do
    case Map.get(ctx, key) do
      nil -> ""
      v when is_binary(v) -> v
      v -> to_string(v)
    end
  end

  # Per-(label, purpose) key of one CYFR's activation, memoized
  # (`Sanctum.Values.derived/4`): an activation's keyring is fixed for its
  # life (a rotation is a new opening), so the memo is safe and avoids
  # re-running PBKDF2 on every operation, and it goes with the activation.
  defp derive_key(instance, label, purpose, master) do
    Sanctum.Values.derived(instance, label, purpose, fn ->
        # The derivation info string is part of every encrypted blob's key contract.
        # Changing it requires re-encryption of all affected blobs.
        #
        # Key labels are bound through AAD, not key derivation. Duplicate master
        # material under different labels is rejected at boot.
        info = "cyfr-cipher-v1|" <> Atom.to_string(purpose)

        # The fixed iteration count is part of key derivation. Changing it requires
        # re-encrypting existing blobs.
        :crypto.pbkdf2_hmac(:sha256, master, info, @default_iterations, @key_len)
    end)
  end
end
