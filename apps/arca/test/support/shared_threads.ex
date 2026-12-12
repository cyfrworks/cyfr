# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.SharedThreads do
  @moduledoc """
  A test's closed shared thread, closed through the store's own close
  (`Arca.SharedThreads.closed!/1`) under the thread's lock, as the last
  leave and a denial close one: for a test that needs a thread closed
  for everyone in it, whose people stay seated. No person's act closes a
  thread that others still sit in.
  """

  @doc """
  Close the thread `thread_id` of `instance`'s CYFR (the suite's own by
  default) for everyone in it, and answer the owners of the frames and
  visits the close revoked, `{user_id, id}` each.
  """
  @spec close!(String.t(), Prima.Instance.t()) :: [{String.t(), String.t()}]
  def close!(thread_id, instance \\ Arca.Test.SuiteBoot.instance()) when is_binary(thread_id) do
    {:ok, revoked} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.transaction(fn ->
          %Arca.Schemas.Thread{} = Arca.SharedThreads.lock!(thread_id)
          Arca.SharedThreads.closed!(thread_id)
        end)
      end)

    revoked
  end
end
