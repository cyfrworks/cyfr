# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Mount do
  @moduledoc """
  What stands on a program row, read for the programs controller.

  A program row with a kept home (`mcp_servers`, `home: "kept"`) has one
  folder, its own: the home's id is the row's id, made at its first
  session and retired with the row. The box that holds the home (the
  backends service) keeps what the program keeps there, under a uid of
  the home's own that it draws when it first makes the home, and no CYFR
  process can read it.

  `orphaned_homes/2` names the homes a box holds that no kept row holds
  any more.
  """

  @typedoc "A kept home's id: its program row's id."
  @type home_id :: String.t()

  @doc """
  Which of the kept homes `home_ids` (a box's) no program row keeps any
  more: its row deleted, or no longer a program with a kept home. The positive
  evidence the programs controller retires a home on; a home whose kept
  row stands is not named, its athanor archived or not, since an archive
  can be undone. `{:error, :unavailable}` when
  the store cannot answer, so the sweep retires nothing and asks again
  later.
  """
  @spec orphaned_homes(Prima.Instance.t(), [home_id()]) ::
          {:ok, [home_id()]} | {:error, :unavailable}
  def orphaned_homes(instance, home_ids) when is_list(home_ids) do
    case Arca.McpServerStorage.standing(instance, home_ids) do
      {:ok, kept} ->
        {:ok, Enum.reject(home_ids, &(&1 in kept))}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end
end
