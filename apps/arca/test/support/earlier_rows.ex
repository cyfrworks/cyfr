# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.EarlierRows do
  @moduledoc """
  Rows naming a workspace thread (`workspace_id`), as earlier releases
  wrote them on daily threads: a pointer, a report, a reminder's line.
  Nothing writes one any more (`Arca.TurnStorage.accept_message/3`
  refuses a message that names one, and `Arca.ThreadStorage`'s rows take
  none), but such rows stay on people's threads, and every reader of them
  is held to read them as it did: a fixture writes the row and then names
  the workspace thread on it, as the row stood when it was written.
  """

  import Ecto.Query, only: [from: 2]

  @doc "`row`, already written, naming the workspace thread `workspace_id`."
  @spec name!(map(), String.t()) :: map()
  def name!(%{id: id} = row, workspace_id) when is_binary(workspace_id) do
    {1, _} =
      Arca.Repo.update_all(from(m in Arca.Schemas.Message, where: m.id == ^id),
        set: [workspace_id: workspace_id]
      )

    Map.put(row, :workspace_id, workspace_id)
  end

  @doc """
  A row of `attrs` appended to `thread_id` (`Arca.ThreadStorage.append/3`),
  naming the workspace thread `attrs[:workspace_id]`.
  """
  @spec append!(Prima.Actor.t(), String.t(), map()) :: map()
  def append!(%Prima.Actor{} = actor, thread_id, attrs) do
    {workspace_id, attrs} = Map.pop(attrs, :workspace_id)
    {:ok, row} = Arca.ThreadStorage.append(actor, thread_id, attrs)
    name!(row, workspace_id)
  end
end
