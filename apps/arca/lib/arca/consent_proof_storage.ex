# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ConsentProofStorage do
  @moduledoc """
  Persistence mechanics for single-use consent proofs. Take is
  delete-keyed: the delete count decides the winner between concurrent
  consumers, an atomic take in one statement (no RETURNING, no read
  before the delete).
  """

  import Ecto.Query

  alias Arca.Schemas.ConsentProof

  @spec insert(Prima.Instance.t(), map()) :: :ok | {:error, term()}
  # arca:unscoped-ok the attrs are built by Sanctum.Consent.Proof.DB, athanor included and digest-bound.
  def insert(%Prima.Instance{} = instance, attrs) when is_map(attrs) do
    Arca.Repo.Errors.on_file(instance, "Arca.ConsentProofStorage.insert", fn ->
      case Arca.Repo.insert(struct(ConsentProof, attrs)) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Read-then-delete by token hash. Exactly one concurrent caller sees
  `{:ok, row}` — everyone else gets `:not_found`, including the loser
  who read the row an instant before the winner's delete landed. A closed
  CYFR answers `:not_found` too rather than `:instance_closed`, as
  `Arca.Health.check/1` keeps its answer.
  """
  @spec take(Prima.Instance.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  # arca:unscoped-ok proofs are token-keyed and single-use; the hash is the
  # whole address, and the row names its own athanor.
  def take(%Prima.Instance{} = instance, token_hash) when is_binary(token_hash) do
    # Deliberate default: an outage reads as an unusable proof (:not_found) —
    # fail closed, a proof the store cannot confirm consumed never grants.
    Arca.Repo.Errors.on_file(
      instance,
      "Arca.ConsentProofStorage.take",
      {:error, :not_found},
      fn ->
        case Arca.Repo.get(ConsentProof, token_hash) do
          nil ->
            {:error, :not_found}

          row ->
            case Arca.Repo.delete_all(from(p in ConsentProof, where: p.token_hash == ^token_hash)) do
              {1, _} -> {:ok, row}
              {0, _} -> {:error, :not_found}
            end
        end
      end
    )
    |> Arca.Data.project()
  end

  @spec purge_expired(Prima.Instance.t(), DateTime.t()) :: non_neg_integer()
  def purge_expired(%Prima.Instance{} = instance, now) do
    # Deliberate default: housekeeping — a sweep the store missed is retried
    # on the next cadence, and expired proofs stay refused by their timestamp.
    # arca:unscoped-ok proofs are keyed by token hash, not tenant; the sweep
    # reclaims expired rows server-wide.
    Arca.Repo.Errors.on_file(instance, "Arca.ConsentProofStorage.purge_expired", 0, fn ->
      {count, _} = Arca.Repo.delete_all(from(p in ConsentProof, where: p.expires_at <= ^now))
      count
    end)
    |> Arca.Data.project()
  end
end
