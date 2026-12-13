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

  @doc """
  `user_id` leaves the thread `thread_id` as a person's leave does: told
  first whether they are its last seat (`Arca.SharedThreadMembers.leaving/3`),
  then leaving with what they were told (`Arca.SharedThreadMembers.leave/4`).
  For a test whose subject is what a leave leaves, not what it was shown.
  """
  @spec leave(Prima.Actor.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def leave(actor, thread_id, user_id) do
    with {:ok, %{last: last}} <- Arca.SharedThreadMembers.leaving(actor, thread_id, user_id),
         do: Arca.SharedThreadMembers.leave(actor, thread_id, user_id, last)
  end
end
