# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.InvitedRow do
  @moduledoc """
  The invited row an older add wrote into a shared thread for a person
  identifier (`Arca.SharedThreadMembers`' module doc): it seats nobody, its
  adder is shown it, and a denial withdraws it. Nothing in the product
  writes one now; a test that stands for the rows a CYFR still holds
  writes one here, as the older add did.
  """

  alias Arca.Schemas.SharedThreadMember

  @doc "Write the invited row for `identifier` into `thread_id`, added by `added_by`."
  @spec write(String.t(), String.t(), String.t()) :: {:ok, map()}
  def write(thread_id, identifier, added_by)
      when is_binary(thread_id) and is_binary(identifier) and is_binary(added_by) do
    row = %{
      id: Prima.UUID7.generate_id("stm"),
      thread_id: thread_id,
      person_identifier: identifier,
      status: "invited",
      added_by: added_by,
      created_at: DateTime.utc_now()
    }

    {1, _} = Arca.Repo.insert_all(SharedThreadMember, [row])
    Arca.Data.project({:ok, Arca.Repo.get!(SharedThreadMember, row.id)})
  end
end
