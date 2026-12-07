# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.People do
  @moduledoc """
  How a person is named on the console, once.

  A person row (a shared thread's people, atom-keyed) reads as its display
  name, else its email, else as the `users` row names them
  (`Sanctum.Tenancy.Users.display_name/1`), never by their id; a bare user
  id reads the same way from the `users` row. The person looking reads as "You", the way the
  console already names their own athanor. `looking` is the looking
  person's context, or the CYFR's instance where no one in particular is
  looking (a log column, a table of who did what): the person is read from
  that CYFR's file.
  """

  import PrismWeb.DisplayHelpers, only: [f: 2]

  alias Sanctum.Tenancy.Users

  @doc "The label for a member row or a user id, to the person `looking` names."
  @spec label(map() | String.t() | nil, Sanctum.Context.t() | Prima.Instance.t()) :: String.t()
  def label(%{} = member, looking) do
    id = f(member, :user_id)

    if viewer?(id, looking) do
      "You"
    else
      case first_present([f(member, :display_name), f(member, :email)]) do
        nil -> fallback(instance(looking), id)
        name -> name
      end
    end
  end

  def label(user_id, looking) when is_binary(user_id) do
    case Users.get(instance(looking), user_id) do
      {:ok, user} ->
        label(%{user_id: user.id, display_name: user.display_name, email: user.email}, looking)

      _ ->
        label(%{user_id: user_id}, looking)
    end
  end

  def label(nil, looking), do: Users.display_name(instance(looking), nil)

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

  # Nothing on the row to call the person by: the name the tenancy gives
  # them, which is never their id.
  @spec fallback(Prima.Instance.t(), term()) :: String.t()
  defp fallback(instance, id) when is_binary(id), do: Users.display_name(instance, id)
  defp fallback(instance, _id), do: Users.display_name(instance, nil)

  # The first non-empty string, matched rather than tested for truth, so
  # the type of what comes back is the type of what was found.
  @spec first_present([term()]) :: String.t() | nil
  defp first_present([value | _rest]) when is_binary(value) and value != "", do: value
  defp first_present([_other | rest]), do: first_present(rest)
  defp first_present([]), do: nil
end
