# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Layouts do
  @moduledoc """
  Layout components for Prism.

  Two root skeletons and the app layout. `root` is the bare document the
  sign-in pages and the console's other pages render in. `desktop` is the
  `:athanor` session's: the person's desktop (`PrismWeb.ShellLive`) as a
  LiveView of its own, filling the screen, beside the
  page's LiveView, which a move between the session's pages replaces while
  the desktop and its frames stay as they are.

  The app layout is the page's layer over the desktop: the command palette,
  the flash, and the page. It draws no bar: what opens things stands on
  the strip at the screen's left (`PrismWeb.AquaPanelLive`). A page of
  Settings stands in Settings' one window, which covers all of Prism, the
  strip included, under a bar of its own, which holds the close. The window
  holds the list of every page at its left (`settings_list/1`, the pages
  of `PrismWeb.Nav` in their groups, the search on top) and the open page
  at its right, kept to a readable width, so a person moves from page to
  page without going back. Where the two do not fit beside each other,
  on a phone, the window shows one of them: the list at `/settings`
  (`PrismWeb.SettingsLive`) and the page at a page's address, with a way
  back to the list in the bar. Where they do fit, `/settings` has no page
  of its own and opens the first of the list. While the window is open
  nothing under it takes the pointer or the keyboard, and Escape closes
  it (the `SettingsWindow` hook, `js/hooks/settings_window.js`); a close
  returns to the desktop (`PrismWeb.DesktopLive`).
  Only the command palette and the prompts stand above it. A page that
  draws nothing over the desktop (`overlay: false`, the desktop's own
  addresses, a workspace thread's among them, and the forwards to them)
  has no overlay. The layer
  takes no pointer where it draws nothing, so the desktop under it stays
  live. The page holds no frame: it is given no frame's port and no
  bridge hook, which only the desktop's frames carry (`PrismWeb.CanvasLive`).
  """

  use PrismWeb, :html

  alias Phoenix.LiveView.JS
  alias PrismWeb.Nav

  embed_templates "layouts/*"

  @doc """
  The request as the desktop is rendered from it: without the page's route,
  its parameters and its live session, whose mount hooks are the page's.
  The desktop is no route's (`PrismWeb.ShellLive` mounts its own hooks),
  so its first render runs what its connected mount runs, and nothing the
  page's address names.
  """
  @spec desktop_conn(Plug.Conn.t()) :: Plug.Conn.t()
  def desktop_conn(%Plug.Conn{} = conn) do
    %{conn | params: %{}, path_params: %{}}
    |> Plug.Conn.put_private(:phoenix_live_view, nil)
  end

  @doc """
  The list of Settings' pages, in their groups, the search on top and,
  beside it on a device unlocked by its shell (the CYFR app and a box's
  screen), Lock: a top-level navigation to the shell's `/lock`, since a
  form from an https CYFR to that plain-http loopback would carry `Origin:
  null`, which the shell refuses, and meet Chrome's insecure-form
  interstitial. The open page is marked; the first of the list is named for the window's
  hook, which opens it where Settings' own address would show an empty
  page beside the list.
  """
  attr :here, :map, default: nil
  attr :athanor_route, :string, default: nil
  attr :administrator?, :boolean, default: false
  attr :lock?, :boolean, default: false, doc: "whether this device has a Lock to offer"

  def settings_list(assigns) do
    ~H"""
    <nav
      id="settings-list"
      aria-label="Settings"
      data-first={Nav.dom_id("settings-icon", Nav.first().key)}
      class="settings-list min-h-0 flex-col border-border-default bg-surface-base @3xl:border-r"
    >
      <div id="settings-list-head" class="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-3 p-3">
        <h2 class="hidden min-h-9 flex-1 items-center px-2.5 text-heading font-bold @3xl:flex">
          Settings
        </h2>
        <button
          type="button"
          id="settings-search"
          phx-click={JS.push("toggle", target: "#command-palette")}
          class="flex min-h-11 min-w-0 flex-1 items-center gap-2 rounded-lg border border-border-control bg-surface-raised px-3 text-read text-text-secondary hover:border-text-muted @3xl:order-last @3xl:basis-full"
        >
          <.icon name="search" class="h-[18px] w-[18px] shrink-0" /> Search
          <%!-- The client marks a Mac on the page's root (platform.js). --%>
          <span class="ml-auto text-label text-text-muted">
            <span class="[html[data-mac]_&]:hidden">Ctrl+Shift+K</span>
            <span class="hidden [html[data-mac]_&]:inline">⌘⇧K</span>
          </span>
        </button>
        <a
          :if={@lock?}
          href={PrismWeb.DeviceUnlockController.lock_url()}
          data-test="device-lock"
          class="flex min-h-9 shrink-0 items-center gap-2 rounded-full px-3 text-note font-semibold text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
        >
          <.icon name="lock" class="h-[18px] w-[18px]" /> Lock
        </a>
      </div>
      <div class="min-h-0 flex-1 overflow-y-auto px-3 pb-4">
        <section
          :for={{title, items} <- Nav.sections(@administrator?)}
          aria-label={title}
          class="mt-4 first:mt-0"
        >
          <h2 class="px-3 pb-1 text-label font-semibold text-text-muted">{title}</h2>
          <ul>
            <li :for={item <- items}>
              <.link
                id={Nav.dom_id("settings-icon", item.key)}
                navigate={Nav.href(item, @athanor_route)}
                aria-current={@here && @here.key == item.key && "page"}
                class={[
                  "flex min-h-11 items-center gap-3 rounded-lg px-3 text-note text-text-primary hover:bg-surface-overlay @3xl:min-h-9",
                  if(@here && @here.key == item.key,
                    do: "bg-surface-overlay font-bold",
                    else: "font-medium"
                  )
                ]}
              >
                <.aqua :if={item.icon == "aqua"} class="-m-1 h-[26px] w-[26px]" />
                <.icon
                  :if={item.icon != "aqua"}
                  name={item.icon}
                  class="h-[18px] w-[18px] shrink-0 text-text-secondary"
                />
                <span class="truncate">{item.label}</span>
              </.link>
            </li>
          </ul>
        </section>
      </div>
    </nav>
    """
  end

  @doc "The document's head, one for both root skeletons."
  attr :page_title, :string, default: nil

  def document_head(assigns) do
    ~H"""
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1" />
      <meta name="csrf-token" content={get_csrf_token()} />
      <.live_title default="CYFR">
        {@page_title}
      </.live_title>
      <link rel="icon" type="image/jpeg" href={~p"/images/logo.jpg"} />
      <link rel="apple-touch-icon" href={~p"/images/logo.jpg"} />
      <link rel="manifest" href="/manifest.webmanifest" />
      <%!-- The ground of the mode the page shows: the system's by these two,
            and the person's own choice once the desktop's hook has it
            (`shell_page.js`), which a browser's bar and the CYFR app's rail
            beside the page then show with it. --%>
      <meta name="theme-color" media="(prefers-color-scheme: light)" content="#f6f6f3" />
      <meta name="theme-color" media="(prefers-color-scheme: dark)" content="#1d1e1c" />
      <meta property="og:image" content={~p"/images/logo.jpg"} />
      <link phx-track-static rel="stylesheet" href={~p"/assets/app.css"} />
      <script defer phx-track-static type="text/javascript" src={~p"/assets/app.js"}>
      </script>
    </head>
    """
  end
end
