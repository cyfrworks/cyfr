# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Registry.Identity do
  @moduledoc """
  What this CYFR holds for the caller at the configured registry: the push
  tokens stored here, by namespace, read from
  `Compendium.Registry.CredentialStore` and keyed by the OCI host the
  tokens were minted for (`Compendium.RegistryHost.canonical_host/0`).

      %{
        name: String.t() | nil,
        push_tokens: [%{namespace: String.t(), label: String.t() | nil, issued_at: String.t() | nil}],
        damaged_credentials: [%{id: String.t(), status: :corrupt}]
      }

  `name` is the person's name at the registry as this CYFR recorded it
  (`users.namespace`, `Sanctum.Tenancy.Users`), nil until one is recorded.

  `push_tokens` is in the store's order, the personal namespace first and
  then publishers alphabetically; a token's secret is never in it. A
  stored row that cannot be opened is listed in `damaged_credentials` by
  its id, since nothing it held can be read.

  The registry is asked nothing. A token stored here may have been revoked
  there, and the registry's namespace read is public, so no read here can
  tell; a protected operation answers what the registry accepts when it is
  made. Nothing claims the caller is authenticated or names a role.

  A credential store that cannot be read is
  `{:error, {:unavailable, "Registry credentials"}}`, never an empty list,
  which would say this CYFR holds nothing; an account row that cannot be
  read is `{:error, {:unavailable, "Your account"}}`.

  Consumed by `Compendium.Provider.registry.whoami`. Not exposed via
  `Sanctum.Provider.session.whoami` — that action is local-user-only, so the
  auth sliver stays Compendium-free.
  """

  alias Compendium.Registry.CredentialStore

  @doc """
  The caller's name at the registry as recorded here, the push tokens this
  CYFR holds for them, by namespace, and the stored rows that do not open.
  """
  @spec identity(Sanctum.Context.t()) ::
          %{name: String.t() | nil, push_tokens: [map()], damaged_credentials: [map()]}
          | {:error, {:unavailable, String.t()}}
  def identity(%Sanctum.Context{user_id: user_id} = ctx)
      when is_binary(user_id) and user_id != "" do
    with {:ok, name} <- recorded_name(ctx),
         {:ok, entries} <- credentials(ctx) do
      {damaged, held} = Enum.split_with(entries, &match?(%{status: :corrupt}, &1))
      %{name: name, push_tokens: Enum.map(held, &held/1), damaged_credentials: damaged}
    end
  end

  def identity(%Sanctum.Context{}), do: %{name: nil, push_tokens: [], damaged_credentials: []}

  defp recorded_name(%Sanctum.Context{instance: instance, user_id: user_id}) do
    case Sanctum.Tenancy.Users.get(instance, user_id) do
      {:ok, user} -> {:ok, user.namespace}
      {:error, :not_found} -> {:ok, nil}
      {:error, _unreadable} -> {:error, {:unavailable, "Your account"}}
    end
  end

  defp credentials(ctx) do
    case CredentialStore.list_for_user(ctx, Compendium.RegistryHost.canonical_host()) do
      {:ok, entries} -> {:ok, entries}
      {:error, _unreadable} -> {:error, {:unavailable, "Registry credentials"}}
    end
  end

  defp held(credential) do
    %{
      namespace: credential[:namespace],
      label: credential[:label],
      issued_at: credential[:issued_at]
    }
  end
end
