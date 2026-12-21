# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Nav do
  @moduledoc """
  Prism's pages of an athanor, once: what Settings' sidebar
  (`PrismWeb.Layouts`), the list a phone shows first
  (`PrismWeb.SettingsLive`), the search and a canvas's `settings` offer,
  and to whom. Each opens in Settings' window over the person's desktop;
  the desktop itself (`desktop_path/0`, the athanor's own address) is no
  page of the list (`shown?/2`).

  Everybody is offered every page but the section `:administrators`, which
  is this CYFR's, offered to its administrators alone, and each of its
  pages refuses anyone else at its address too. An item of no section is
  in no group: Settings itself. Keys are the pages' `active_nav` values;
  the DOM id a surface renders is `<prefix>-<key>` with underscores as
  hyphens. Every page lives under `/a/<athanor>`, and `href/2` is the one
  place a path becomes a link. `page?/1` is where a link the assistant
  proposes is checked against what the router serves.

  The search finds a page by its name and its `words`, what a person
  would type for what the page does, and a setting on a page by its own
  name and words (`settings`), opened at its place on the page.
  """

  @type item :: %{
          optional(:words) => [String.t()],
          optional(:settings) => [setting()],
          key: String.t(),
          label: String.t(),
          path: String.t(),
          icon: String.t(),
          section: atom() | nil
        }

  @typedoc """
  A setting a page holds: its name, where on the page it stands (a
  fragment or a query, after the page's path), what else it is found by,
  and, for one that is led to by name, its key, one of no page's
  (`address/2`).
  """
  @type setting :: %{
          optional(:key) => String.t(),
          label: String.t(),
          at: String.t(),
          words: [String.t()]
        }

  # The desktop, the athanor's own address under `/a/<athanor>`.
  @desktop_path "/"

  # In the order Settings shows them.
  @items [
    %{
      key: "aqua",
      label: "Aqua",
      path: "/aqua",
      icon: "aqua",
      section: :you,
      words: ~w(assistant model provider brain crew),
      settings: [
        %{label: "Keys for Aqua", at: "#aqua-keys", words: ~w(key api provider)},
        %{label: "Programs for Aqua", at: "#aqua-programs", words: ~w(program harness install)},
        %{
          key: "aqua_tools",
          label: "Tool Permissions",
          at: "#aqua-permissions",
          words: ~w(tools permissions allow approval mcp scrolls browser)
        }
      ]
    },
    %{
      key: "settings",
      label: "Settings",
      path: "/settings",
      icon: "cog",
      section: nil
    },
    %{
      key: "account",
      label: "Account",
      path: "/settings/account",
      icon: "user",
      section: :you,
      words: ["name", "@name", "sign out", "email", "profile"]
    },
    %{
      key: "devices",
      label: "Devices",
      path: "/settings/devices",
      icon: "device",
      section: :you,
      words: ["passkey", "sign out", "phone", "browser", "computer", "pin"]
    },
    %{
      key: "preferences",
      label: "Preferences",
      path: "/settings/preferences",
      icon: "brush",
      section: :you,
      words: ~w(look display),
      settings: [
        %{label: "Appearance", at: "#appearance", words: ~w(theme light dark colour color mode)},
        %{label: "Dock", at: "#dock", words: ~w(auto-hide hide show)},
        %{label: "Canvases", at: "#canvases", words: ~w(canvas desktop home)}
      ]
    },
    %{
      key: "files",
      label: "Files",
      path: "/files",
      icon: "folder",
      section: :you,
      words: ~w(folder upload document storage)
    },
    %{
      key: "schedules",
      label: "Schedules",
      path: "/schedules",
      icon: "clock",
      section: :you,
      words: ~w(timer cron repeat daily recurring)
    },
    %{
      key: "vault",
      label: "Vault",
      path: "/vault",
      icon: "key",
      section: :connections,
      words: ~w(key keys secret password token credential)
    },
    %{
      key: "api_keys",
      label: "API Keys",
      path: "/api-keys",
      icon: "lock",
      section: :connections,
      words: ~w(key keys token access)
    },
    %{
      key: "webhooks",
      label: "Webhooks",
      path: "/webhooks",
      icon: "link",
      section: :connections,
      words: ~w(hook address url callback)
    },
    %{
      key: "programs",
      label: "Programs",
      path: "/programs",
      icon: "terminal",
      section: :connections,
      words: ~w(install harness terminal command)
    },
    %{
      key: "mcp_servers",
      label: "MCP servers",
      path: "/mcp-servers",
      icon: "plug",
      section: :connections,
      words: ~w(tool tools connector server)
    },
    %{
      key: "people",
      label: "People",
      path: "/settings/people",
      icon: "users",
      section: :administrators,
      words: ~w(block invite administrator member join),
      settings: [
        %{label: "Invite someone", at: "#invite-cyfr", words: ~w(invitation link add)},
        %{label: "Who may join", at: "#door-switch", words: ~w(open closed anyone)},
        %{label: "Blocked", at: "#blocked", words: ~w(block ban)}
      ]
    },
    %{
      key: "platform",
      label: "Platform",
      path: "/settings/platform",
      icon: "sliders",
      section: :administrators,
      words: ~w(limit limits quota),
      settings: [
        %{
          label: "People and chats",
          at: "#settings-people",
          words:
            ~w(people chat join max_athanors mint_per_hour max_pairs_per_person max_shared_threads_per_person max_people_per_thread)
        },
        %{
          label: "Each person's space",
          at: "#settings-spaces",
          words:
            ~w(storage schedules feeds servers athanor_storage_bytes max_schedules_per_athanor max_feeds_per_athanor max_external_servers_per_athanor)
        },
        %{
          label: "Signing in and devices",
          at: "#settings-sign_in",
          words:
            ~w(session idle timeout certificate clock confirmation session_ttl_hours identity_freshness_seconds device_cert_seconds clock_skew_seconds confirmation_seconds)
        },
        %{
          label: "Aqua and programs",
          at: "#settings-programs",
          words: ~w(browser silent idle browser_idle_ms program_silence_ms)
        },
        %{
          label: "Tinctures and webhooks",
          at: "#settings-tinctures",
          words:
            ~w(tincture webhook requests asset_credential_window_s frame_credential_deadline_s frame_invocation_max frame_invocation_window_ms webhook_max_skew_seconds webhook_idempotency_ttl_seconds)
        },
        %{
          label: "Records kept",
          at: "#settings-records",
          words: ~w(retention days history decision_retention_days memory_retention_days)
        },
        %{
          label: "Advanced",
          at: "#settings-advanced",
          words:
            ~w(streams readiness mcp_subscription_max_concurrent mcp_subscription_max_ms opus_events_max_concurrent opus_events_max_ms health_ready_cache_ms device_label)
        },
        %{label: "Decisions about the host", at: "#host-decisions", words: ~w(decision refused)}
      ]
    },
    %{
      key: "memory",
      label: "Memory",
      path: "/settings/memory",
      icon: "book",
      section: :administrators,
      words: ~w(ram usage)
    },
    %{
      key: "setup",
      label: "Setup",
      path: "/settings/setup",
      icon: "clipboard",
      section: :administrators,
      words: ~w(address domain invitation email)
    },
    %{
      key: "activities",
      label: "Activities",
      path: "/activities",
      icon: "play",
      section: :developer
    },
    %{
      key: "executions",
      label: "Executions",
      path: "/executions",
      icon: "cube",
      section: :developer
    },
    %{
      key: "enforcements",
      label: "Enforcements",
      path: "/enforcements",
      icon: "shield",
      section: :developer
    },
    %{
      key: "compendium",
      label: "Compendium",
      path: "/compendium",
      icon: "shelf",
      section: :developer
    },
    %{
      key: "builds",
      label: "Builds",
      path: "/builds",
      icon: "wrench",
      section: :developer
    },
    %{
      key: "registry",
      label: "Registry",
      path: "/registry",
      icon: "box",
      section: :developer
    },
    %{
      key: "reports",
      label: "Reports",
      path: "/reports",
      icon: "flag",
      section: :developer
    },
    %{
      key: "system",
      label: "System",
      path: "/settings/system",
      icon: "cog",
      section: :about,
      words: ~w(version update about health)
    },
    %{
      key: "tips",
      label: "Tips",
      path: "/tips",
      icon: "bulb",
      section: :about,
      words: ~w(help guide how walkthrough tour)
    },
    %{
      key: "legal",
      label: "Legal",
      path: "/legal",
      icon: "document",
      section: :about,
      words: ~w(terms privacy license licence)
    }
  ]

  @sections [
    you: "You",
    connections: "Connections",
    administrators: "This CYFR",
    developer: "Developer",
    about: "About"
  ]

  @doc "Every page, with the administrators' own for an administrator."
  @spec items(boolean()) :: [item()]
  def items(administrator? \\ false) do
    for item <- @items,
        administrator? or item.section != :administrators,
        do: item
  end

  @doc "Settings' groups of pages, `[{title, [item]}]`, the empty ones dropped."
  @spec sections(boolean()) :: [{String.t(), [item()]}]
  def sections(administrator?) do
    items = items(administrator?)

    for {section, title} <- @sections,
        group = Enum.filter(items, &(&1.section == section)),
        group != [],
        do: {title, group}
  end

  @doc "The first page of the list, the one Settings opens on where it shows a page beside the list."
  @spec first() :: item()
  def first, do: hd(for item <- @items, item.section, do: item)

  @doc "The page whose `active_nav` is `key`, or nil."
  @spec item(String.t() | nil) :: item() | nil
  def item(key), do: Enum.find(@items, &(&1.key == key))

  @doc """
  The path of what `key` names, a page or a part of one, for a person shown
  it, or nil: what a canvas's `settings` opens by, and every link to such a
  part.
  """
  @spec address(String.t(), boolean()) :: String.t() | nil
  def address(key, administrator? \\ false) do
    Enum.find_value(items(administrator?), fn item ->
      if item.key == key,
        do: item.path,
        else: Enum.find_value(item[:settings] || [], &(&1[:key] == key && item.path <> &1.at))
    end)
  end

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
  Whether the page at `path` (a query or a fragment allowed) is shown to
  the person: one of the items, an administrators' one for an
  administrator alone, or a record under one, or the desktop.
  """
  @spec shown?(String.t(), boolean()) :: boolean()
  def shown?(path, administrator? \\ false) when is_binary(path) do
    base = path |> String.split(["?", "#"], parts: 2) |> hd()

    base == @desktop_path or page_of(base) in items(administrator?)
  end

  @doc """
  The page `path` is, or is a record under (a query or a fragment
  allowed), or nil: what a link to it is called by the page's own name.
  """
  @spec page(String.t()) :: item() | nil
  def page(path) when is_binary(path),
    do: path |> String.split(["?", "#"], parts: 2) |> hd() |> page_of()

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
