# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Deletion do
  @moduledoc """
  A thread's deletion as the person makes it: what it takes read first
  (`Arca.ThreadStorage.deletion/2`), then the deletion of exactly that
  (`Arca.ThreadStorage.delete/4`) and the erasure of its threads' files
  (`Arca.ThreadStorage.erase/2`). For a test whose subject is what a
  deletion leaves, not what it was shown.
  """

  @doc "Delete the thread `id` as `Arca.ThreadStorage.deletion/2` reads it now."
  @spec delete(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def delete(actor, id, attrs \\ %{}) do
    with {:ok, deletion} <- Arca.ThreadStorage.deletion(actor, id),
         {:ok, %{deleted: gone}} = deleted <-
           Arca.ThreadStorage.delete(actor, id, shown(deletion), attrs) do
      :ok = Arca.ThreadStorage.erase(actor, gone)
      deleted
    end
  end

  @doc "What a deletion read (`Arca.ThreadStorage.deletion/2`) shows, as the deletion takes it back."
  @spec shown(map()) :: Arca.ThreadStorage.shown()
  def shown(%{threads: threads, readers: readers, working: working}),
    do: %{
      threads: Enum.map(threads, & &1.id),
      readers: Enum.map(readers, & &1.id),
      working: Enum.map(working, & &1.id)
    }
end
