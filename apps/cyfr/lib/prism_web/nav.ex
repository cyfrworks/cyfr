# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Nav do
  @moduledoc """
  Prism's pages of an athanor, once: what Settings' window of icons
  (`PrismWeb.SettingsLive`), its breadcrumb (`PrismWeb.Layouts`), the
  command palette and a canvas's `settings` offer, in which UI mode and to
  whom. Each opens in that window over the person's desktop; the desktop
  itself (`desktop_path/0`, the athanor's own address) is no page of the
  list and is shown in every UI mode (`shown?/3`).

  `lite` is the pages for everyday work; `dev` adds the Developer ones. The
  section `:administrators` is this CYFR's, offered to its administrators
  alone, and each of its pages refuses anyone else at its address too. An
  item of no section has no icon: Settings itself, and Aqua, which the top
  bar holds. Keys are the pages' `active_nav` values; the DOM id a surface
  renders is `<prefix>-<key>` with underscores as hyphens. Every page lives
  under `/a/<athanor>`, and `href/2` is the one place a path becomes a
  link. `page?/1` is where a link the assistant proposes is checked against
  what the router serves. An item's `words`, where it has them, are what
  else a search finds it by: what the page does, beside its name.
  """

  @type item :: %{
          optional(:words) => [String.t()],
          key: String.t(),
          label: String.t(),
          path: String.t(),
          icon: String.t(),
          section: atom() | nil,
          modes: [String.t()]
        }

  @both ~w(lite dev)
  @dev ~w(dev)

  # The desktop, the athanor's own address under `/a/<athanor>`.
  @desktop_path "/"

  # In the order Settings shows them.
  @items [
    %{
      key: "aqua",
      label: "Aqua",
      path: "/aqua",
      icon: "user",
      section: nil,
      modes: @both
    },
    %{
      key: "settings",
      label: "Settings",
      path: "/settings",
      icon: "cog",
      section: nil,
      modes: @both
    },
    %{
      key: "account",
      label: "Account",
      path: "/settings/account",
      icon: "user",
      section: :you,
      modes: @both
    },
    %{
      key: "devices",
      label: "Devices",
      path: "/settings/devices",
      icon: "device",
      section: :you,
      modes: @both
    },
    %{
      key: "preferences",
      label: "Preferences",
      path: "/settings/preferences",
      icon: "palette",
      section: :you,
      modes: @both
    },
    %{
      key: "files",
      label: "Files",
      path: "/files",
      icon: "folder",
      section: :you,
      modes: @both
    },
    %{
      key: "schedules",
      label: "Schedules",
      path: "/schedules",
      icon: "clock",
      section: :you,
      modes: @both
    },
    %{
      key: "vault",
      label: "Vault",
      path: "/vault",
      icon: "key",
      section: :connections,
      modes: @both
    },
    %{
      key: "api_keys",
      label: "API Keys",
      path: "/api-keys",
      icon: "lock",
      section: :connections,
      modes: @both
    },
    %{
      key: "webhooks",
      label: "Webhooks",
      path: "/webhooks",
      icon: "link",
      section: :connections,
      modes: @both
    },
    %{
      key: "programs",
      label: "Programs",
      path: "/programs",
      icon: "terminal",
      section: :connections,
      modes: @both
    },
    %{
      key: "mcp_servers",
      label: "MCP servers",
      path: "/mcp-servers",
      icon: "globe",
      section: :connections,
      modes: @both
    },
    %{
      key: "people",
      label: "People",
      path: "/settings/people",
      icon: "users",
      section: :administrators,
      modes: @both,
      words: ~w(block)
    },
    %{
      key: "platform",
      label: "Platform",
      path: "/settings/platform",
      icon: "sliders",
      section: :administrators,
      modes: @both
    },
    %{
      key: "memory",
      label: "Memory",
      path: "/settings/memory",
      icon: "chip",
      section: :administrators,
      modes: @both
    },
    %{
      key: "setup",
      label: "Setup",
      path: "/settings/setup",
      icon: "clipboard",
      section: :administrators,
      modes: @both
    },
    %{
      key: "activities",
      label: "Activities",
      path: "/activities",
      icon: "play",
      section: :developer,
      modes: @dev
    },
    %{
      key: "executions",
      label: "Executions",
      path: "/executions",
      icon: "cube",
      section: :developer,
      modes: @dev
    },
    %{
      key: "enforcements",
      label: "Enforcements",
      path: "/enforcements",
      icon: "shield",
      section: :developer,
      modes: @dev
    },
    %{
      key: "compendium",
      label: "Compendium",
      path: "/compendium",
      icon: "grid",
      section: :developer,
      modes: @dev
    },
    %{
      key: "builds",
      label: "Builds",
      path: "/builds",
      icon: "wrench",
      section: :developer,
      modes: @dev
    },
    %{
      key: "registry",
      label: "Registry",
      path: "/registry",
      icon: "box",
      section: :developer,
      modes: @dev
    },
    %{
      key: "reports",
      label: "Reports",
      path: "/reports",
      icon: "flag",
      section: :developer,
      modes: @dev
    },
    %{
      key: "system",
      label: "System",
      path: "/settings/system",
      icon: "cog",
      section: :about,
      modes: @both
    },
    %{
      key: "tips",
      label: "Tips",
      path: "/tips",
      icon: "bulb",
      section: :about,
      modes: @both
    },
    %{
      key: "legal",
      label: "Legal",
      path: "/legal",
      icon: "document",
      section: :about,
      modes: @both
    }
  ]

  @sections [
    you: "You",
    connections: "Connections",
    administrators: "This CYFR",
    developer: "Developer",
    about: "About"
  ]

  @doc "The pages `mode` offers, with the administrators' own for an administrator."
  @spec items(String.t(), boolean()) :: [item()]
  def items(mode, administrator? \\ false) do
    mode = Prism.Mode.mode(mode)

    for item <- @items,
        mode in item.modes,
        administrator? or item.section != :administrators,
        do: item
  end

  @doc "Settings' groups of icons, `[{title, [item]}]`, the empty ones dropped."
  @spec sections(String.t(), boolean()) :: [{String.t(), [item()]}]
  def sections(mode, administrator?) do
    items = items(mode, administrator?)

    for {section, title} <- @sections,
        group = Enum.filter(items, &(&1.section == section)),
        group != [],
        do: {title, group}
  end

  @doc "The page whose `active_nav` is `key`, whatever the mode, or nil."
  @spec item(String.t() | nil) :: item() | nil
  def item(key), do: Enum.find(@items, &(&1.key == key))

  @doc "The DOM id a surface gives a page's link: `settings-icon-api-keys`."
  @spec dom_id(String.t(), String.t()) :: String.t()
  def dom_id(prefix, key), do: prefix <> "-" <> String.replace(key, "_", "-")

  @doc """
  The link for a page — an item, or a bare page path (query string
  allowed), focused on `athanor_route` (`PrismWeb.Focus.path/2`).
  """
  @spec href(item() | String.t(), String.t() | nil) :: String.t()
  def href(%{path: path}, athanor_route), do: href(path, athanor_route)
  def href(path, athanor_route) when is_binary(path), do: PrismWeb.Focus.path(athanor_route, path)

  @doc """
  Whether `mode` shows the page at `path` (a query or a fragment allowed) to the
  person: one of its items, an administrators' one for an administrator
  alone, or a record under one, or the desktop, shown in every UI mode.
  """
  @spec shown?(String.t(), String.t(), boolean()) :: boolean()
  def shown?(path, mode, administrator? \\ false) when is_binary(path) do
    base = path |> String.split(["?", "#"], parts: 2) |> hd()

    base == @desktop_path or page_of(base) in items(mode, administrator?)
  end

  # The item a path is, or is a record under: the longest of those that
  # hold it, so a page of Settings' own is that page and never Settings.
  defp page_of(path) do
    @items
    |> Enum.filter(&(path == &1.path or String.starts_with?(path, &1.path <> "/")))
    |> Enum.max_by(&byte_size(&1.path), fn -> nil end)
  end

  @doc """
  Whether the console serves `href` as a page: a GET route the router
  declares, resolved with its parameters — a record's own page counts —
  and not a redirect stub, which only forwards to another address. The
  query string and the fragment are ignored. This is where a navigate the assistant proposes
  is mapped to a route; the engine checks a path's shape and never reads
  the router.
  """
  @spec page?(String.t()) :: boolean()
  def page?(href) when is_binary(href) do
    path = href |> String.split(["?", "#"], parts: 2) |> hd()

    case Phoenix.Router.route_info(CyfrWeb.Router, "GET", path, "") do
      %{phoenix_live_view: live} when is_tuple(live) -> not redirect_stub?(elem(live, 0))
      %{} -> true
      :error -> false
    end
  end

  # A LiveView named `…RedirectLive` only forwards to another address: a
  # navigate to it would land the browser somewhere the assistant did not
  # name, so the page it forwards to is the target, never the stub.
  defp redirect_stub?(live) when is_atom(live),
    do: live |> Atom.to_string() |> String.ends_with?("RedirectLive")
end
