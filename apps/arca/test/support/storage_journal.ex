# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.StorageJournal do
  @moduledoc """
  A unit's commits as a test observes them: the journal rows
  `Arca.StorageUnits.stamped_commit/6` writes, oldest first, in the actor's
  athanor. A unit with no row is `{:error, :not_found}`; a retired unit
  keeps its journal. And an attempt's write intents (`intents/2`), which
  no production path reads by attempt.
  """

  import Ecto.Query

  alias Arca.Schemas.{StorageCommit, StorageUnit, StorageWriteIntent}

  @doc "The write intents of `attempt` in the actor's athanor, on its CYFR's file, oldest first."
  @spec intents(Prima.Actor.t(), String.t()) :: [map()]
  def intents(%Prima.Actor{athanor_id: athanor} = actor, attempt)
      when is_binary(athanor) and athanor != "" and is_binary(attempt) do
    Arca.Repo.Errors.on_file(actor, "Arca.Test.StorageJournal.intents", fn ->
      Arca.Repo.all(
        from(i in StorageWriteIntent,
          where: i.athanor_id == ^athanor and i.attempt == ^attempt,
          order_by: [asc: i.inserted_at, asc: i.id]
        )
      )
    end)
    |> Arca.Data.project()
  end

  @spec journal(Prima.Actor.t(), String.t(), String.t()) :: {:ok, [map()]} | {:error, :not_found}
  def journal(%Prima.Actor{athanor_id: athanor}, root, unit_key)
      when is_binary(athanor) and athanor != "" and is_binary(root) and is_binary(unit_key) do
    unit =
      Arca.Repo.one(
        from(u in StorageUnit,
          where: u.athanor_id == ^athanor and u.root == ^root and u.unit_key == ^unit_key
        )
      )

    case unit do
      nil ->
        {:error, :not_found}

      %StorageUnit{id: id} ->
        from(c in StorageCommit,
          where: c.athanor_id == ^athanor and c.storage_unit_id == ^id,
          order_by: [asc: c.committed_at, asc: c.id]
        )
        |> Arca.Repo.all()
        |> then(&{:ok, &1})
        |> Arca.Data.project()
    end
  end
end
