# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ProviderCredentialStorage do
  @moduledoc """
  Storage for OAuth provider client credentials.

  Persistence mechanics only — sealing and permission checks live in
  `Sanctum.ProviderCredentials`. One row per `(athanor_id, provider)`.

  Every read and delete takes the `Prima.Actor` first and matches it in
  its head, so the athanor comes from the caller and never from an
  argument. An actor whose athanor is nil or the empty string is refused
  before any query: `{:error, :no_athanor}`.
  """

  import Ecto.Query
  import Arca.QueryHelpers, only: [where_athanor: 2]

  alias Arca.Schemas.OauthProviderCredential

  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map()}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, provider)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(provider) do
    Arca.Repo.Errors.on_file(actor, "ProviderCredentialStorage.get", fn ->
      query =
        from(c in OauthProviderCredential, where: c.provider == ^provider, limit: 1)
        |> where_athanor(athanor_id)

      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _provider), do: {:error, :no_athanor}

  @doc """
  Store (or replace) the row of `attrs.provider` in `attrs.athanor_id` of
  `instance`'s file.

  `opts` may name the issuance the credentials are written under (`lock:`
  and `verify:`, `Arca.SecurityTransitions.Issuance.held/3`): the row is
  then written in that transaction, once the caller's standing rows are
  locked and its policy agrees, and a refusal writes nothing. Either way
  it is written only by a server that still owns its slot, and a stale
  one writes nothing (`{:error, :not_owner}`).
  """
  @spec put(Prima.Instance.t(), map(), keyword()) :: :ok | {:error, term()}
  def put(%Prima.Instance{} = instance, attrs, opts \\ []) when is_map(attrs) and is_list(opts) do
    Arca.Repo.Errors.on_file(instance, "ProviderCredentialStorage.put", fn ->
      case Arca.SecurityTransitions.Issuance.held(instance, opts, fn -> upsert(attrs) end) do
        {:ok, :written} -> :ok
        {:error, _reason} = refusal -> refusal
      end
    end)
    |> Arca.Data.project()
  end

  defp upsert(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    row = %{
      id: Prima.UUID7.generate_id("opc"),
      athanor_id: Map.fetch!(attrs, :athanor_id),
      provider: Map.fetch!(attrs, :provider),
      payload_ciphertext: Map.fetch!(attrs, :payload_ciphertext),
      created_by: attrs[:created_by],
      inserted_at: now,
      updated_at: now
    }

    # A set over a stored client is a new client: it takes a new id, so an
    # act decided over the one before it (`delete/3`) never takes it.
    Arca.Repo.insert_all(OauthProviderCredential, [row],
      on_conflict: {:replace, [:id, :payload_ciphertext, :created_by, :updated_at]},
      conflict_target: [:athanor_id, :provider]
    )

    {:ok, :written}
  end

  @doc """
  Delete the client `id` of `provider` in the actor's athanor, the one its
  caller was shown, in one statement: a client set over it since has
  another id and is not deleted (`{:error, :replaced}`); no client of the
  provider is `{:error, :not_found}`.
  """
  @spec delete(Prima.Actor.t(), String.t(), String.t()) ::
          :ok
          | {:error, :no_athanor | :not_found | :replaced | :database_error | :instance_closed}
  def delete(%Prima.Actor{athanor_id: athanor_id} = actor, provider, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(provider) and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "ProviderCredentialStorage.delete", fn ->
      of_provider =
        from(c in OauthProviderCredential, where: c.provider == ^provider)
        |> where_athanor(athanor_id)

      case Arca.Repo.delete_all(where(of_provider, [c], c.id == ^id)) do
        {0, _} ->
          if Arca.Repo.exists?(of_provider), do: {:error, :replaced}, else: {:error, :not_found}

        {_, _} ->
          :ok
      end
    end)
    |> Arca.Data.project()
  end

  def delete(%Prima.Actor{}, _provider, _id), do: {:error, :no_athanor}

  @doc """
  The athanor's rows, by provider name, each by its id (a set over a
  client gives it a new one) — never the ciphertext.
  """
  @spec list(Prima.Actor.t()) ::
          {:ok,
           [
             %{
               id: String.t(),
               provider: String.t(),
               created_by: String.t() | nil,
               updated_at: DateTime.t()
             }
           ]}
          | {:error, :no_athanor | :database_error | :instance_closed}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ProviderCredentialStorage.list", fn ->
      rows =
        from(c in OauthProviderCredential,
          order_by: [asc: c.provider],
          select: %{
            id: c.id,
            provider: c.provider,
            created_by: c.created_by,
            updated_at: c.updated_at
          }
        )
        |> where_athanor(athanor_id)
        |> Arca.Repo.all()

      {:ok, rows}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}), do: {:error, :no_athanor}
end
