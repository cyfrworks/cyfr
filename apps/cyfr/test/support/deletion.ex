# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Deletion do
  @moduledoc """
  A thread's deletion as the person makes it through Aqua: what it takes
  read first (`Aqua.Tape.deletion/2`), then the deletion of exactly that
  (`Aqua.Tape.delete_thread/3`), its runtime stopped and its threads
  told after, as `thread.delete` does. For a test whose subject is what
  a deletion leaves, not what it was shown.
  """

  @doc "Delete the thread `id` as `Aqua.Tape.deletion/2` reads it now."
  @spec delete_thread(Sanctum.Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_thread(ctx, id) do
    with {:ok, deletion} <- Aqua.Tape.deletion(ctx, id),
         {:ok, %{cancelled: cancelled}} = deleted <-
           Aqua.Tape.delete_thread(ctx, id, Arca.Test.Deletion.shown(deletion)) do
      _ = Aqua.Runner.stop_cancelled(ctx.instance, cancelled)
      :ok = Aqua.Tape.ended(ctx, cancelled)
      deleted
    end
  end
end
