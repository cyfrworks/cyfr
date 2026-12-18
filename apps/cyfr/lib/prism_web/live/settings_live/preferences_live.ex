# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PreferencesLive do
  @moduledoc """
  Settings' Preferences page: how Prism shows itself to the person, kept
  on their own row (`users.prefs`): light or dark, or as their system has
  it (`appearance`, `light` or `dark`, absent for the system's; read by
  `Prism.Appearance.choice/1`), and whether the dock hides by itself
  (`dock_autohide`, true or absent). Both are the desktop's to show, on
  this screen and each other one of the person's, so a change is
  announced to them as it is kept (`Cyfr.Bus.LayoutPublished`'s `:prefs`).
  The choice made shows itself, on the page and around it, and nothing
  else says it was kept. The page hears that announcement too, and shows
  what is stored then: a choice made on another of the person's screens
  is the one this page marks.


  After them stand the person's two canvas settings, the canvas of the
  daily thread and the default for workspace threads, kept in their
  layout and read and written by their own component
  (`PrismWeb.SettingsLive.CanvasesComponent`).
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  alias PrismWeb.SettingsLive.CanvasesComponent

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Preferences")
     |> assign(:active_nav, "preferences")
     |> assign(:appearance, nil)
     |> assign(:dock_autohide, false)
     |> load_prefs()
     |> hear()}
  end

  defp hear(socket) do
    ctx = socket.assigns.context

    if connected?(socket) and is_binary(ctx.user_id) do
      actor = Sanctum.Context.actor(ctx)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, ctx.user_id))
    end

    socket
  end

  # The person's preferences changed, here or on another of their screens.
  @impl true
  def handle_info(%Cyfr.Bus.LayoutPublished{user_id: user_id, kind: :prefs}, socket) do
    if user_id == socket.assigns.context.user_id,
      do: CyfrWeb.ContextGuard.guard(socket, &{:noreply, load_prefs(&1)}),
      else: {:noreply, socket}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def handle_event("set_appearance", %{"appearance" => choice}, socket)
      when choice in ["system", "light", "dark"] do
    kept = if choice == "system", do: nil, else: choice

    case keep(socket, %{"appearance" => kept}) do
      :ok -> {:noreply, assign(socket, :appearance, kept)}
      :error -> {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
    end
  end

  def handle_event("set_dock", %{"hide" => hide}, socket) when hide in ["true", "false"] do
    on = hide == "true"

    case keep(socket, %{"dock_autohide" => on || nil}) do
      :ok -> {:noreply, assign(socket, :dock_autohide, on)}
      :error -> {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
    end
  end

  # A preference kept on the person's row, and announced to their screens.
  defp keep(socket, patch) do
    ctx = socket.assigns.context

    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <- Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, patch) do
      announce(ctx)
      :ok
    else
      _unwritten -> :error
    end
  end

  # One that does not go out leaves the choice kept; a desktop reads it as
  # it next opens.
  defp announce(ctx) do
    actor = Sanctum.Context.actor(ctx)
    payload = Cyfr.Bus.LayoutPublished.new(actor, ctx.user_id, :prefs)

    with {:error, reason} <-
           Cyfr.Bus.broadcast(actor, Cyfr.Bus.layouts(actor, ctx.user_id), payload) do
      Logger.warning("[PreferencesLive] the change was not announced: #{inspect(reason)}")
    end
  end

  defp load_prefs(socket) do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        prefs = Sanctum.Tenancy.Users.prefs(user)

        assign(socket,
          appearance: Prism.Appearance.choice(prefs),
          dock_autohide: prefs["dock_autohide"] == true
        )

      _ ->
        socket
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="Preferences"
      explain="How CYFR looks and behaves for you, on every screen you use it on."
      context={@context}
    >
      <.part
        id="appearance"
        title="Appearance"
        explain="Light or dark. System follows what this device is set to."
      >
        <.segmented
          name="Appearance"
          event="set_appearance"
          param="appearance"
          chosen={@appearance || "system"}
          options={[{"system", "System"}, {"light", "Light"}, {"dark", "Dark"}]}
        />
      </.part>

      <.part
        id="dock"
        title="Dock"
        explain="The dock holds your open tinctures at the foot of the screen. Hidden, it comes back at the bottom edge."
      >
        <.segmented
          name="Dock"
          event="set_dock"
          param="hide"
          chosen={to_string(@dock_autohide)}
          options={[{"false", "Always show"}, {"true", "Auto-hide"}]}
        />
      </.part>

      <.part
        id="canvases"
        title="Canvases"
        explain="The canvas each thread opens on. Aqua changes either when you ask it."
      >
        <.live_component module={CanvasesComponent} id="canvases-settings" context={@context} />
      </.part>
    </.page>
    """
  end
end
