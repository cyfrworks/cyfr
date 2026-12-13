# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProviderCredentials do
  @moduledoc """
  OAuth provider client credentials — the operator's OAuth app
  (client id/secret at Google, GitHub, ...), one sealed blob per
  `(athanor, provider)`.

  Stores deployment-level credentials, which cannot be delegated to reagents:

  - **Management** is caller-gated on tenant scope plus the class the write
    deserves. `put/4` and `delete/2` are **interactive** (`Consent.Authz`),
    like every `vault.*` mutation: this is the athanor's OAuth app identity,
    and a key that could rewrite it could point the next consent screen at
    another app. `list/1` is a read and keeps `:vault_read`.
  - **Use** (`fetch_for_oauth/3`) takes an explicit athanor id and no
    caller context at all — it is reachable only from the host's OAuth
    exchange/refresh plane, never through a caller's permission set, and
    every read emits telemetry. A provider with no stored credentials is
    refused `{:oauth_client_required, provider}`, a setup the person
    does on the Vault page; there is no fallback source.
  """

  alias Sanctum.CipherAAD
  alias Sanctum.Context

  @doc """
  Store (or replace) a provider's client credentials for the caller's
  athanor: a sensitive change (`credential_entry`), decided here.

  The confirmation is consumed at once, and the write follows in its own
  transaction. From a paired device, that transaction holds the device's
  client and certificate (`Sanctum.Issuance.device_hold/1`), so a
  revocation that commits after the confirmation writes nothing and
  answers one of the standing refusals (`{:error, :not_standing}` for a
  revoked client).

  `client_secret` may be nil — public OAuth clients have no secret. A
  secret that is empty or white space alone is no secret, and is refused
  as one left out is (`secret_needed/0`), so it never replaces a stored
  one.
  """
  @spec put(Context.t(), String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def put(%Context{} = ctx, provider, client_id, client_secret) do
    with {:ok, :interactive} <- Sanctum.Consent.Authz.authorize_interactive(ctx),
         :ok <- validate_provider(provider),
         :ok <- validate_client_id(client_id),
         :ok <- validate_secret(client_secret),
         {:ok, hold} <- Sanctum.Issuance.device_hold(ctx),
         {:ok, change} <- set_change(ctx, provider, client_id, client_secret),
         :ok <- Sanctum.Consent.Authz.confirm(ctx, :credential_entry, change) do
      athanor_id = athanor!(ctx)
      payload = Jason.encode!(%{"client_id" => client_id, "client_secret" => client_secret})

      {:ok, ciphertext} =
        Sanctum.Cipher.encrypt(
          ctx.instance,
          payload,
          CipherAAD.provider_credential(athanor_id, provider)
        )

      Arca.ProviderCredentialStorage.put(
        ctx.instance,
        %{
          athanor_id: athanor_id,
          provider: provider,
          payload_ciphertext: ciphertext,
          created_by: ctx.user_id
        },
        hold
      )
    end
  end

  @doc """
  The refusal of a sign-in app's set that names no secret, or an empty
  one, in a person's words: the owner's (`put/4`) and the operation's
  for one left out (`Sanctum.Providers.OAuth`).
  """
  @spec secret_needed() :: String.t()
  def secret_needed,
    do:
      "A sign-in app needs its secret, or the choice that it is a public client, " <>
        "which has none."

  @doc """
  The change `put/4` confirms (`:credential_entry`): the provider's
  client as named, with what it does to its secret as the person reads it
  before the passkey (`stored`), told from what the provider holds now: a
  stored secret, a stored public client, or nothing.
  """
  @spec set_change(Context.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def set_change(%Context{} = ctx, provider, client_id, client_secret) do
    with {:ok, stored} <- stored(ctx, provider) do
      {:ok,
       %{
         operation: "oauth.set_client",
         arguments: %{provider: provider, client_id: client_id, client_secret: client_secret},
         resource: provider,
         details: secret_details(stored, client_secret)
       }}
    end
  end

  @doc """
  Delete the client `id` of `provider` in the caller's athanor, the one
  the caller was shown (`list/1` names each by its id): one set over it
  since is not deleted (`{:error, :replaced}`).
  """
  @spec delete(Context.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete(%Context{} = ctx, provider, id) do
    with {:ok, :interactive} <- Sanctum.Consent.Authz.authorize_interactive(ctx),
         :ok <- validate_provider(provider) do
      Arca.ProviderCredentialStorage.delete(actor!(ctx), provider, id)
    end
  end

  @doc """
  What deleting the client `id` of `provider` would take now, read from
  the stored row: the provider and the app's client id, never its
  secret, or `:unreadable` for a stored copy that does not unseal, which
  `delete/3` removes all the same. One set over it since is
  `{:error, :replaced}`, none `{:error, :not_found}`, as `delete/3`
  refuses them. A tincture's request is described with it before its
  person is asked, so it names nothing the request did not: the
  provider, and whether its client is still the one named.
  """
  @spec removal(Context.t(), String.t(), String.t()) ::
          {:ok, %{provider: String.t(), client_id: String.t() | :unreadable}}
          | {:error, term()}
  def removal(%Context{} = ctx, provider, id) when is_binary(id) do
    with :ok <- validate_provider(provider),
         {:ok, row} <- Arca.ProviderCredentialStorage.get(actor!(ctx), provider),
         :ok <- same_client(row, id) do
      case unseal(ctx.instance, row) do
        {:ok, %{"client_id" => client_id}} -> {:ok, %{provider: provider, client_id: client_id}}
        {:error, _unsealed} -> {:ok, %{provider: provider, client_id: :unreadable}}
      end
    end
  end

  defp same_client(%{id: id}, id), do: :ok
  defp same_client(_row, _id), do: {:error, :replaced}

  @doc """
  The providers the caller's athanor has client credentials for — names,
  who stored them and when; never the secret.
  """
  @spec list(Context.t()) :: {:ok, [map()]} | {:error, term()}
  def list(%Context{} = ctx) do
    with :ok <- Context.require_permission(ctx, :vault_read) do
      Arca.ProviderCredentialStorage.list(actor!(ctx))
    end
  end

  @doc """
  System-plane read for token exchange and refresh.

  Deliberately takes an athanor id instead of a `Context` — no caller
  permission set can reach the client secret through this function, and the
  executing reagent's context never touches it.

  Returns `{:ok, %{"client_id" => ..., "client_secret" => ... | nil}}`, or
  `{:error, {:oauth_client_required, provider}}` when none is stored.
  """
  @spec fetch_for_oauth(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def fetch_for_oauth(instance, athanor_id, provider) do
    with :ok <- validate_provider(provider) do
      case Arca.ProviderCredentialStorage.get(
             Prima.Actor.in_athanor(instance, athanor_id),
             provider
           ) do
        {:ok, row} ->
          emit_fetch(provider)
          unseal(instance, row)

        {:error, :not_found} ->
          {:error, {:oauth_client_required, provider}}

        {:error, reason} ->
          {:error, "failed to read OAuth provider credentials: #{Prima.Refusal.message(reason)}"}
      end
    end
  end

  # ============================================================================
  # Internal
  # ============================================================================

  # What the provider holds now, for the card to say what a set does to
  # its secret: a client with a secret (`:secret`), a public client
  # (`:public`), a stored copy that does not unseal (`:unreadable`), which
  # the set replaces, or none (`:none`). The secret is unsealed here and
  # never leaves.
  defp stored(ctx, provider) do
    case Arca.ProviderCredentialStorage.get(actor!(ctx), provider) do
      {:ok, row} ->
        case unseal(ctx.instance, row) do
          {:ok, %{"client_secret" => secret}} when is_binary(secret) -> {:ok, :secret}
          {:ok, _public} -> {:ok, :public}
          {:error, _unsealed} -> {:ok, :unreadable}
        end

      {:error, :not_found} ->
        {:ok, :none}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The key names no secret, which the preview refuses.
  defp secret_details(:secret, nil),
    do: %{"stored" => "the stored one is removed: a public client has none"}

  defp secret_details(:secret, _secret),
    do: %{"stored" => "replaces the stored one, and is kept sealed"}

  defp secret_details(:public, nil), do: %{"stored" => "none: a public client"}

  defp secret_details(:public, _secret),
    do: %{"stored" => "a new one, kept sealed: the client stored had none"}

  defp secret_details(:unreadable, nil),
    do: %{"stored" => "the stored one cannot be read, and is replaced: a public client has none"}

  defp secret_details(:unreadable, _secret),
    do: %{"stored" => "the stored one cannot be read, and is replaced"}

  defp secret_details(:none, nil), do: %{"stored" => "none: a public client"}
  defp secret_details(:none, _secret), do: %{"stored" => "kept sealed"}

  defp validate_secret(nil), do: :ok

  defp validate_secret(secret) when is_binary(secret) do
    if String.trim(secret) == "", do: {:error, secret_needed()}, else: :ok
  end

  defp validate_secret(_other), do: {:error, secret_needed()}

  # The athanor every management path keys on, behind the tenant chokepoint.
  defp athanor!(%Context{} = ctx), do: Context.athanor!(ctx)

  # The actor the credential rows are read and written under. `athanor!/1`
  # raises `Sanctum.UnauthorizedError` for an unresolved tenant, so only a
  # resolved context reaches Arca.
  defp actor!(%Context{} = ctx) do
    _ = athanor!(ctx)
    Context.actor(ctx)
  end

  defp unseal(instance, row) do
    aad = CipherAAD.provider_credential(row.athanor_id, row.provider)

    with {:ok, payload} <- Sanctum.Cipher.decrypt(instance, row.payload_ciphertext, aad),
         {:ok, %{"client_id" => _} = creds} <- Jason.decode(payload) do
      {:ok, Map.take(creds, ["client_id", "client_secret"])}
    else
      _ ->
        # Fail closed: an undecryptable or malformed blob is corruption or
        # tampering, never something to fall through past. Only a card
        # says it cannot be read (`stored/2`, `removal/3`), so a person can
        # replace or remove it; nothing is read from it.
        {:error, "stored OAuth provider credentials for '#{row.provider}' failed to unseal"}
    end
  end

  defp emit_fetch(provider) do
    :telemetry.execute(
      [:cyfr, :sanctum, :provider_credentials, :fetch],
      %{system_time: System.system_time()},
      %{provider: provider}
    )
  end

  defp validate_provider(provider) when is_binary(provider) do
    if String.trim(provider) == "" do
      {:error, "provider name must be a non-empty string"}
    else
      :ok
    end
  end

  defp validate_provider(_), do: {:error, "provider name must be a non-empty string"}

  defp validate_client_id(client_id) when is_binary(client_id) and client_id != "", do: :ok
  defp validate_client_id(_), do: {:error, "client_id must be a non-empty string"}
end
