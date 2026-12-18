# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive do
  @moduledoc """
  Settings: the window that holds every one of Prism's pages as an icon,
  over the canvas. On top a row that opens the search (the command palette,
  which finds threads and tinctures as well as pages) and, beside it on a
  device unlocked by its shell, the CYFR app and a box's screen, Lock, a
  top-level navigation to the shell's `/lock`: a form from an https CYFR
  to that plain-http loopback would carry `Origin: null`, which the shell
  refuses, and meet Chrome's insecure-form interstitial. Then the icons in
  their groups (`PrismWeb.Nav.sections/2`): the
  administrators' group for an administrator alone, the Developer one in
  `dev`. An icon opens its page in the same window, whose breadcrumb leads
  back here (`PrismWeb.Layouts`).

  It reads and changes nothing itself. Settings' own pages are the views
  under `PrismWeb.SettingsLive`.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Phoenix.LiveView.JS
  alias PrismWeb.{Nav, SystemLayer}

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
    <div id="settings" class="space-y-6">
      <div class="flex items-stretch gap-2">
        <button
          type="button"
          id="settings-search"
          phx-click={JS.push("toggle", target: "#command-palette")}
          class="flex min-w-0 flex-1 items-center gap-3 rounded-lg border border-gray-800 bg-gray-900 px-3 py-2 text-sm text-gray-400 hover:border-gray-700 hover:text-gray-200"
        >
          <.icon name="search" class="h-4 w-4" /> Search
          <%!-- The client marks a Mac on the page's root (platform.js). --%>
          <span class="ml-auto text-xs text-gray-500">
            <span class="[html[data-mac]_&]:hidden">Ctrl+Shift+K</span>
            <span class="hidden [html[data-mac]_&]:inline">⌘⇧K</span>
          </span>
        </button>
        <a
          :if={PrismWeb.DeviceUnlockController.shell?(@context)}
          href={PrismWeb.DeviceUnlockController.lock_url()}
          data-test="device-lock"
          class="flex shrink-0 items-center gap-2 rounded-lg border border-gray-800 bg-gray-900 px-3 py-2 text-sm text-gray-200 hover:border-gray-700 hover:text-white"
        >
          <.icon name="lock" class="h-4 w-4" /> Lock
        </a>
      </div>

      <section
        :for={{title, items} <- Nav.sections(assigns[:ui_mode], @context.platform_admin)}
        aria-label={title}
        class="space-y-2"
      >
        <h2 class="px-1 text-xs font-medium text-gray-400">{title}</h2>
        <ul class="grid grid-cols-[repeat(auto-fill,minmax(6rem,1fr))] gap-1">
          <li :for={item <- items}>
            <.link
              id={Nav.dom_id("settings-icon", item.key)}
              navigate={Nav.href(item, @athanor_route)}
              class="group flex flex-col items-center gap-2 rounded-xl p-3 text-center hover:bg-gray-900"
            >
              <span class="flex h-12 w-12 items-center justify-center rounded-xl bg-gray-800 text-gray-200 group-hover:bg-gray-700">
                <.icon name={item.icon} class="h-6 w-6" />
              </span>
              <span class="text-xs text-gray-200">{item.label}</span>
            </.link>
          </li>
        </ul>
      </section>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end
end
