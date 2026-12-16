# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PreferencesLive do
  @moduledoc """
  Settings' Preferences page: how Prism shows itself to the person, kept
  on their own row (`users.prefs`). Today that is the Mode, lite or dev,
  which decides which of Prism's pages Settings offers and nothing of what
  a person may do.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Preferences")
     |> assign(:active_nav, "preferences")
     |> assign(:mode, Prism.Mode.default(socket.assigns.context))
     |> load_prefs()}
  end

  @impl true
  def handle_event("set_mode", %{"mode" => mode}, socket) when mode in ["lite", "dev"] do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        # Show storage errors without closing the page.
        case Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"mode" => mode}) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:mode, mode)
             |> assign(:ui_mode, mode)
             |> put_flash(:info, "Mode saved.")}

          {:error, reason} ->
            Logger.warning("[PreferencesLive] could not save mode: #{inspect(reason)}")
            {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Could not save the preference.")}
    end
  end

  defp load_prefs(socket) do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        assign(socket, :mode, Prism.Mode.mode(Sanctum.Tenancy.Users.prefs(user)["mode"], ctx))

      _ ->
        socket
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page title="Preferences" context={@context}>
      <.card>
        <h3 class="text-sm font-medium text-gray-400 mb-4">Preferences</h3>
        <p id="mode-words" class="text-xs text-gray-500 mb-3">
          <span data-test="mode-lite">
            <strong>lite</strong> shows the pages for everyday work.
          </span>
          <span data-test="mode-dev">
            <strong>dev</strong>
            adds the Developer pages, for building and looking closer: Executions, where
            each run's failure says why, the Compendium, Builds, Reports and more.
          </span>
          What you may do is the same in both.
        </p>
        <div class="flex items-center gap-3">
          <span class="text-sm text-gray-300">Mode</span>
          <.button
            :for={m <- ["lite", "dev"]}
            variant={if @mode == m, do: "primary", else: "ghost"}
            phx-click="set_mode"
            phx-value-mode={m}
          >
            {m}
          </.button>
        </div>
      </.card>
    </.page>
    """
  end
end
