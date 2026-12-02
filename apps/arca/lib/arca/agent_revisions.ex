# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.AgentRevisions do
  @moduledoc """
  The `agent_revisions` rows: every agent file the athanor's index has
  seen, by the digest of its bytes. Content-addressed and immutable — a
  revision is written once and read back verified, so what a turn pinned
  is retrievable as it was, whatever the tree holds now.

  Both functions take the `Prima.Actor` first and match it in the head, so
  the athanor a revision is kept and read under comes from the caller; an
  actor whose athanor is nil or the empty string is
  `{:error, :no_athanor}` before any query.
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.AgentRevision

  @doc """
  Keep `bytes` as a revision of the athanor's, answering its digest. A
  revision already kept is left as it is.
  """
  @spec put(Prima.Actor.t(), binary()) :: {:ok, String.t()} | {:error, term()}
  def put(%Prima.Actor{athanor_id: athanor_id} = actor, bytes)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(bytes) do
    digest = Prima.Digest.sha256(bytes)

    Arca.Repo.Errors.on_file(actor, "Arca.AgentRevisions.put", fn ->
      row = %{
        id: Prima.UUID7.generate_id("agr"),
        athanor_id: athanor_id,
        digest: digest,
        bytes: bytes,
        inserted_at: DateTime.utc_now()
      }

      {_count, _} =
        Arca.Repo.insert_all(AgentRevision, [row],
          on_conflict: :nothing,
          conflict_target: [:athanor_id, :digest]
        )

      {:ok, digest}
    end)
    |> Arca.Data.project()
  end

  def put(%Prima.Actor{}, _bytes), do: {:error, :no_athanor}

  @doc """
  The bytes kept under `digest` for the athanor, verified against it:
  `{:error, :not_found}` for a digest never kept, `{:error, :corrupt}`
  for bytes that no longer hash to it.
  """
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, binary()} | {:error, :no_athanor | :not_found | :corrupt | term()}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, digest)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(digest) do
    Arca.Repo.Errors.on_file(actor, "Arca.AgentRevisions.get", fn ->
      case Arca.Repo.one(
             from(r in AgentRevision, where: r.athanor_id == ^athanor_id and r.digest == ^digest)
           ) do
        nil -> {:error, :not_found}
        %AgentRevision{bytes: bytes} -> verify(bytes, digest)
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _digest), do: {:error, :no_athanor}

  defp verify(bytes, digest) do
    if Prima.Digest.sha256(bytes) == digest, do: {:ok, bytes}, else: {:error, :corrupt}
  end
end
