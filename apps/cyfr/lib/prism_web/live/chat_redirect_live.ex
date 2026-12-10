# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ChatRedirectLive do
  @moduledoc """
  `/chat`, the retired chat page's address, forwards to the person's
  desktop (`PrismWeb.DesktopLive`), where the threads they share with
  people are rows of the list beside the screen (`PrismWeb.AquaPanelLive`).
  Its query is dropped: a thread is picked from the list, never from this
  address.
  """

  use PrismWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    case socket.assigns[:athanor_route] do
      nil ->
        {:ok, redirect(socket, to: "/login?error=no_athanor")}

      route ->
        {:ok,
         socket |> assign(:overlay, false) |> push_navigate(to: PrismWeb.DesktopLive.path(route))}
    end
  end

  @impl true
  def render(assigns), do: ~H""
end
