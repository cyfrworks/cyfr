# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ProfileSelect do
  @moduledoc """
  The grant a run stands on, picked from a reagent's own: the one select
  the Webhooks and Schedules forms draw, so a person never types a
  profile's id.

  The grants offered are the reagent's active profiles in the person's
  athanor, read through `profile.list` as the person (`PrismWeb.Ops`) when
  the reagent is named. A reference that names no reagent, or one never
  granted, offers none, and one that does not read offers none too.
  """

  use Phoenix.Component

  @doc "The reagent's active profiles, as `profile.list` lists them; none for no reference."
  @spec offered(Phoenix.LiveView.Socket.t(), String.t() | nil) :: [map()]
  def offered(socket, ref) when is_binary(ref) and ref != "" do
    case PrismWeb.Ops.call_tool(socket, "profile/list", %{"ref" => ref}) do
      {:ok, %{profiles: profiles}} -> Enum.filter(profiles, &(&1[:status] == :active))
      _unread -> []
    end
  end

  def offered(_socket, _ref), do: []

  attr :profiles, :list, required: true
  attr :selected, :string, default: ""
  attr :rest, :global

  @doc "The select named `profile_id`, one option per profile, by its label and id."
  def profile_select(assigns) do
    ~H"""
    <select
      name="profile_id"
      required
      class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white"
      {@rest}
    >
      <option value="">
        {if @profiles == [], do: "No grant to choose", else: "Choose a grant"}
      </option>
      <option :for={profile <- @profiles} value={profile.id} selected={profile.id == @selected}>
        {option(profile)}
      </option>
    </select>
    """
  end

  defp option(%{label: label, id: id}) when is_binary(label) and label != "",
    do: "#{label} (#{id})"

  defp option(%{id: id}), do: id
end
