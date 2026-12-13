# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.People do
  @moduledoc """
  How a person is named on the console, once.

  A person, by a row that holds their id (a shared thread's people,
  atom-keyed) or by their id alone, reads as the tenancy names them to
  anyone (`Sanctum.Tenancy.Users.public_name/2`), never by their id or
  their address. The person looking reads as "You", the way the console
  already names their own athanor. `looking` is the looking person's
  context, or the CYFR's instance where no one in particular is looking
  (a log column, a table of who did what): the person is read from that
  CYFR's file.
  """

  import PrismWeb.DisplayHelpers, only: [f: 2]

  alias Sanctum.Tenancy.Users

  @doc "The label for a member row or a user id, to the person `looking` names."
  @spec label(map() | String.t() | nil, Sanctum.Context.t() | Prima.Instance.t()) :: String.t()
  def label(%{} = member, looking), do: label(f(member, :user_id), looking)

  def label(user_id, looking) do
    if viewer?(user_id, looking),
      do: "You",
      else: Users.public_name(instance(looking), user_id)
  end

  @doc """
  The writer a line is drawn under: `label`, the person's, or for a copy
  of their assistant's line (`shared_agent`, `Aqua.Aloud`) "shared from
  Aqua by" them. Aqua's pane and the shared thread both draw it.
  """
  @spec credit(String.t(), boolean()) :: String.t()
  def credit(label, true) when is_binary(label), do: "shared from Aqua by #{label}"
  def credit(label, _shared_agent) when is_binary(label), do: label

  defp viewer?(id, %Sanctum.Context{user_id: user_id}) when is_binary(id), do: id == user_id
  defp viewer?(_id, _looking), do: false

  defp instance(%Sanctum.Context{instance: instance}), do: instance
  defp instance(%Prima.Instance{} = instance), do: instance
end
