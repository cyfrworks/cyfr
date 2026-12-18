# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive do
  @moduledoc """
  Settings' own address. Settings' window (`PrismWeb.Layouts`) holds the
  list of every page at its left and the open page at its right; this
  address names no page, so it draws nothing of its own. On a screen too
  narrow for both, a phone, the window shows the list here, and a press of
  one opens that page. Where both fit, the window's hook opens the first
  page of the list in place of an empty one.

  It reads and changes nothing itself. Settings' own pages are the views
  under `PrismWeb.SettingsLive`.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.SystemLayer

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Settings")
     |> assign(:active_nav, "settings")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="settings">
      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end
end
