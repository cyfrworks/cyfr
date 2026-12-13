# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Deletion do
  @moduledoc """
  A thread's deletion as the person makes it through Aqua: what it takes
  read first (`Aqua.Tape.deletion/2`), then the deletion of exactly that
  (`Aqua.Tape.delete_thread/3`), its runtime stopped, its threads told
  and its files erased after, as `thread.delete` does. For a test whose subject is what
  a deletion leaves, not what it was shown.
  """

  @doc "Delete the thread `id` as `Aqua.Tape.deletion/2` reads it now."
  @spec delete_thread(Sanctum.Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_thread(ctx, id) do
    with {:ok, deletion} <- Aqua.Tape.deletion(ctx, id),
         {:ok, %{deleted: gone, cancelled: cancelled}} = deleted <-
           Aqua.Tape.delete_thread(ctx, id, Arca.Test.Deletion.shown(deletion)) do
      _ = Aqua.Runner.stop_cancelled(ctx.instance, cancelled)
      :ok = Aqua.Tape.ended(ctx, cancelled)
      :ok = Arca.ThreadStorage.erase(Sanctum.Context.actor(ctx), gone)
      deleted
    end
  end

  @doc """
  What a deletion read showed (`Aqua.Tape.deletion/2`), as `thread.delete`
  takes it back: `shown_threads`, `shown_readers` and `shown_working`.
  """
  @spec args(map()) :: map()
  def args(%{threads: threads, readers: readers, working: working}),
    do: %{
      "shown_threads" => Enum.map(threads, & &1.id),
      "shown_readers" => Enum.map(readers, & &1.id),
      "shown_working" => Enum.map(working, & &1.id)
    }
end
