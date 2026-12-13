# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.Auth do
  @moduledoc """
  OCI Distribution authentication — push-token only.

  Uses opaque push tokens for the configured registry, either cyfr.run
  or a self-deployed instance. Credentials are scoped by user and namespace.
  Only a push carries one (`Compendium.OCI.Transport`): the registry serves
  every read without a token.

  Authentication flow:

  1. Client resolves the per-namespace push token from `CredentialStore`.
  2. Client emits `Authorization: Bearer <cyfr_pt_...>` on every push request.
  3. On 401 to a push, the stored token is removed and the push refuses
     `registry_token_missing`, naming the Registry page's sync; there is no
     automatic refresh.

  `Authorization: Basic base64(anyuser:token)` is also accepted server-side
  for Docker/OCI client compatibility; cyfr itself always uses Bearer.
  """

  require Logger

  alias Compendium.OCI.Errors
  alias Compendium.Registry.CredentialStore
  alias Sanctum.RegistryCredentials

  @doc """
  Build authorization headers for a push to an OCI registry.

  Returns bearer headers for the caller's push token, `[]` when the
  caller has none (an anonymous request), a `:registry_unavailable`
  refusal when the store cannot answer, or `{:corrupt,
  :registry_credential}` when the stored row does not open. Neither is
  sent anonymously: the 401 that would follow reads as a missing sign-in.
  """
  @spec auth_headers(String.t(), String.t(), String.t(), Sanctum.Context.t() | nil) ::
          {:ok, [{String.t(), String.t()}]}
          | {:error, Errors.t() | {:corrupt, :registry_credential}}
  def auth_headers(registry, _repository, namespace_slug, ctx \\ nil) do
    case fetch_credential(registry, namespace_slug, ctx) do
      {:ok, %{type: :push_token, token: token}} when is_binary(token) and token != "" ->
        {:ok, bearer(token)}

      :anonymous ->
        {:ok, []}

      # The decoder refuses a push token with no usable token; one that got
      # past it is still damaged, never a reason to go anonymous.
      {:ok, _unusable} ->
        {:error, credential_unreadable({:corrupt, :registry_credential}, namespace_slug)}

      {:error, reason} ->
        {:error, credential_unreadable(reason, namespace_slug)}
    end
  end

  @doc """
  The key of the credential `headers` carry: the SHA-256 of their
  authorization header, or `"anonymous"` when they carry none. It names a
  credential without holding it: a refused push compares the stored
  token's key with the one the refused request carried (`push_token_key/1`).
  """
  @spec credential_key([{String.t(), String.t()}]) :: String.t()
  def credential_key(headers) when is_list(headers) do
    case List.keyfind(headers, "authorization", 0) do
      {_, value} -> Prima.Digest.sha256_hex(value)
      nil -> "anonymous"
    end
  end

  @doc "The key a request carrying the push token `token` has (`credential_key/1`)."
  @spec push_token_key(String.t()) :: String.t()
  def push_token_key(token) when is_binary(token),
    do: credential_key(bearer(token))

  @doc """
  Fetch the per-namespace push-token credential for a user.

  `:anonymous` means the caller holds no credential here: no context, no
  signed-in person, or no token stored for the namespace. Credentials are
  never shared across users.

  A credential that cannot be read is not absent: `{:error, :unavailable}`
  when the store cannot answer and `{:error, {:corrupt,
  :registry_credential}}` when the stored row does not open. Either is logged, without the token, and the caller
  refuses rather than going anonymous.
  """
  @spec fetch_credential(String.t(), String.t(), Sanctum.Context.t() | nil) ::
          {:ok, RegistryCredentials.credential()}
          | :anonymous
          | {:error, :unavailable | {:corrupt, :registry_credential}}
  def fetch_credential(registry, namespace_slug, ctx)
      when is_binary(registry) and is_binary(namespace_slug) do
    case ctx do
      %Sanctum.Context{user_id: user_id} = ctx when is_binary(user_id) and user_id != "" ->
        case CredentialStore.get(ctx, registry, namespace_slug) do
          {:ok, cred} -> {:ok, cred}
          {:error, :not_found} -> :anonymous
          {:error, :corrupt} -> unreadable(namespace_slug, {:corrupt, :registry_credential})
          {:error, _unavailable} -> unreadable(namespace_slug, :unavailable)
        end

      _ ->
        :anonymous
    end
  end

  defp bearer(token), do: [{"authorization", "Bearer #{token}"}]

  defp unreadable(namespace_slug, reason) do
    Logger.warning(
      "[Compendium.OCI.Auth] push token for namespace #{inspect(namespace_slug)} " <>
        "unreadable (#{if reason == :unavailable, do: "unavailable", else: "corrupt"}) — " <>
        "request refused"
    )

    {:error, reason}
  end

  defp credential_unreadable(:unavailable, _namespace_slug) do
    %Errors{
      reason: :registry_unavailable,
      message: "Your registry credentials could not be read — retry shortly",
      registry: nil,
      status: nil,
      detail: %{credential_store: :unavailable}
    }
  end

  # A damaged row is not an outage: it answers as itself, the table's
  # corrupt row, whose sentence says to sign in to the registry again.
  defp credential_unreadable({:corrupt, :registry_credential} = corrupt, _namespace_slug),
    do: corrupt
end
