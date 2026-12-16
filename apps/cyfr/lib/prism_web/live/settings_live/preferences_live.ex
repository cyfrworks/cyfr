# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PreferencesLive do
  @moduledoc """
  Settings' Preferences page: how Prism shows itself to the person, kept
  on their own row (`users.prefs`): the Mode, lite or dev, which decides
  which of Prism's pages Settings offers and nothing of what a person may
  do; and whether the dock hides by itself (`dock_autohide`, true or
  absent). The dock is the desktop's, on this screen and each other one of
  the person's, so a change is announced to them as it is kept
  (`Cyfr.Bus.LayoutPublished`'s `:dock`).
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
     |> assign(:dock_autohide, false)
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

  def handle_event("set_dock", %{"hide" => hide}, socket) when hide in ["true", "false"] do
    ctx = socket.assigns.context
    on = hide == "true"

    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"dock_autohide" => on || nil}) do
      announce_dock(ctx)
      {:noreply, assign(socket, :dock_autohide, on)}
    else
      _unwritten -> {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
    end
  end

  # One that does not go out leaves the choice kept; a desktop reads it as
  # it next opens.
  defp announce_dock(ctx) do
    actor = Sanctum.Context.actor(ctx)
    payload = Cyfr.Bus.LayoutPublished.new(actor, ctx.user_id, :dock)

    with {:error, reason} <-
           Cyfr.Bus.broadcast(actor, Cyfr.Bus.layouts(actor, ctx.user_id), payload) do
      Logger.warning("[PreferencesLive] the dock's change was not announced: #{inspect(reason)}")
    end
  end

  defp load_prefs(socket) do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        prefs = Sanctum.Tenancy.Users.prefs(user)

        assign(socket,
          mode: Prism.Mode.mode(prefs["mode"], ctx),
          dock_autohide: prefs["dock_autohide"] == true
        )

      _ ->
        socket
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page title="Preferences" context={@context}>
      <.card>
        <h3 class="text-sm font-medium text-gray-400 mb-4">Mode</h3>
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

      <.card>
        <h3 class="text-sm font-medium text-gray-400 mb-4">Dock</h3>
        <p class="text-xs text-gray-500 mb-3">
          The dock holds the tinctures you have open, at the foot of the screen. One that hides
          comes back while the pointer is at the bottom edge; on a phone, swipe up from there.
          It always hides while a tincture fills the screen.
        </p>
        <div class="flex items-center gap-3" role="group" aria-label="Dock">
          <.button
            :for={{hide, words} <- [{false, "Always show"}, {true, "Hide by itself"}]}
            variant={if @dock_autohide == hide, do: "primary", else: "ghost"}
            aria-pressed={to_string(@dock_autohide == hide)}
            phx-click="set_dock"
            phx-value-hide={to_string(hide)}
          >
            {words}
          </.button>
        </div>
      </.card>
    </.page>
    """
  end
end
