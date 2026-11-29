# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CommandPaletteLiveComponent do
  @moduledoc """
  The command palette (⌘⇧K, the topbar's search icon, the drawer's
  Search… row) — fuzzy-search across the mode's pages and, in `dev`, recent
  activity, components and tinctures. A typed search also lists the
  person's threads whose title holds it (`Aqua.threads/2`'s `title:`,
  over every thread of theirs), each opened on the desktop by its key
  `threads` (`?shell=threads&ref=<id>`): a shared thread in the chat, one
  of the athanor in Aqua's panel.

  Stateless modal LiveComponent rendered from the app layout. The companion
  JS hook (`assets/js/hooks/command_palette.js`) listens for the keyboard
  shortcut and pushes `toggle` / `close` events here; the click triggers
  push the same events by target.

  All backing queries pass through tenant-scoped APIs — the `mcp_log`
  tool's `list` reads the request log under the user's `Sanctum.Context`,
  and Compendium / TinctureRegistry lookups use the same context. The
  palette never calls platform-scope variants. Action invocation goes
  through `Sanctum.Gate.call_external/4` with the user's context — same
  authz path as a normal page interaction.
  """

  use PrismWeb, :live_component

  require Logger

  @max_recent 8
  # The installed components a typed search shows at most, as the
  # component domain matches them.
  @max_matches 50

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:open, false)
     |> assign(:query, "")
     |> assign(:items, [])
     |> assign(:all_items, [])
     |> assign(:components?, false)
     |> assign(:components, [])
     |> assign(:threads, [])
     |> assign(:loading, false)}
  end

  @impl true
  def update(assigns, socket) do
    {:ok, assign(socket, assigns)}
  end

  @impl true
  def handle_event("toggle", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      if socket.assigns.open do
        {:noreply, close(socket)}
      else
        {:noreply, socket |> assign(:open, true) |> load_items()}
      end
    end)
  end

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  # The pages, requests and tinctures are loaded once, on open, and only
  # filtered while typing. Installed components are the component domain's
  # to match (`component.search` over the installed ones), so a search
  # finds one by its name however many are installed.
  def handle_event("search", %{"value" => query}, socket) when is_binary(query) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket |> assign(:query, query) |> find_components() |> find_threads() |> refilter()}
    end)
  end

  # Every target is a page path; `Nav.href/2` decides whether the focus
  # prefix goes on it. `@athanor_route` is already in assigns —
  # `Focus.route_of/1` re-read it from the DB on every pick.
  def handle_event("pick", %{"to" => path}, socket) when is_binary(path) do
    to = PrismWeb.Nav.href(path, socket.assigns.athanor_route)
    {:noreply, socket |> close() |> push_navigate(to: to)}
  end

  def handle_event("pick", _params, socket), do: {:noreply, close(socket)}

  # Enter in the search field opens the first result for what the field
  # holds, filtered again here since the debounced search may not have
  # reached the palette yet; with no result it opens nothing.
  def handle_event("pick_first", %{"value" => query}, socket) when is_binary(query) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      socket =
        socket |> assign(:query, query) |> find_components() |> find_threads() |> refilter()

      case socket.assigns.items do
        [%{to: to} | _] -> handle_event("pick", %{"to" => to}, socket)
        [] -> {:noreply, socket}
      end
    end)
  end

  defp close(socket) do
    socket
    |> assign(:open, false)
    |> assign(:query, "")
    |> assign(:items, [])
    |> assign(:all_items, [])
    |> assign(:components, [])
    |> assign(:threads, [])
  end

  # ============================================================================
  # Item assembly
  # ============================================================================

  # The mode's pages always; the developer's lookups — recent requests,
  # components — only where those pages exist to open. Before anything is
  # typed the components are the newest few.
  defp load_items(socket) do
    ctx = socket.assigns[:context]
    mode = Prism.Labels.mode(socket.assigns[:ui_mode])

    items =
      cond do
        is_nil(ctx) ->
          nav_items(mode)

        Prism.Labels.dev?(mode) ->
          nav_items(mode) ++
            context_actions(socket.assigns[:active_context]) ++
            recent_request_items(ctx) ++
            tincture_items(ctx)

        true ->
          nav_items(mode) ++ tincture_items(ctx)
      end

    socket
    |> assign(:all_items, items)
    |> assign(:components?, not is_nil(ctx) and Prism.Labels.dev?(mode))
    |> find_components()
    |> find_threads()
    |> refilter()
  end

  defp refilter(socket) do
    %{all_items: items, query: query, components: components, threads: threads} =
      socket.assigns

    assign(socket, :items, filter_items(items, query) ++ threads ++ components)
  end

  # The person's threads whose title holds what is typed, read under the
  # palette's context; nothing before anything is typed.
  defp find_threads(socket) do
    ctx = socket.assigns[:context]

    with %Sanctum.Context{} <- ctx,
         typed when typed != "" <- String.trim(socket.assigns.query),
         {:ok, threads} <- Aqua.threads(ctx, title: typed) do
      assign(socket, :threads, Enum.map(threads, &thread_item/1))
    else
      _none -> assign(socket, :threads, [])
    end
  end

  # A thread opens on the desktop by the shell's key `threads`.
  defp thread_item(thread) do
    %{
      kind: :thread,
      label: thread.title || "A shared thread",
      hint: if(thread.kind == :shared, do: "shared", else: to_string(thread.kind)),
      to: "/?" <> URI.encode_query(shell: "threads", ref: thread.id),
      icon: "document",
      keywords: String.downcase(thread.title || "")
    }
  end

  defp find_components(%{assigns: %{components?: false}} = socket),
    do: assign(socket, :components, [])

  defp find_components(socket) do
    ctx = socket.assigns.context

    case String.trim(socket.assigns.query) do
      "" ->
        assign(
          socket,
          :components,
          component_items(ctx, "component/list", %{"limit" => @max_recent})
        )

      typed ->
        assign(socket, :components, matching_components(ctx, typed))
    end
  end

  # The component domain matches a name or a description. Text shaped as a
  # reference, the label a component is shown by (`catalyst:local.http:0.1.0`)
  # or any start of one, asks it for the name part, narrowed to the kind
  # when one is named, and keeps the answers whose reference holds the text;
  # when none does, the text is searched as it was typed, so a name or a
  # description with a dot in it (`v1.2`) is still found.
  defp matching_components(ctx, typed) do
    with {type, name} <- reference_parts(typed),
         [_ | _] = found <- by_reference(ctx, typed, type, name) do
      found
    else
      _plain_or_none ->
        args = %{"query" => typed, "source" => "local", "limit" => @max_matches}
        component_items(ctx, "component/search", args)
    end
  end

  defp by_reference(ctx, typed, type, name) do
    args = %{"query" => name, "source" => "local", "limit" => @max_matches}
    args = if type, do: Map.put(args, "type", type), else: args
    needle = String.downcase(typed)

    ctx
    |> component_items("component/search", args)
    |> Enum.filter(&String.contains?(String.downcase(&1.label), needle))
  end

  # `{kind or nil, name part}` of text shaped as a reference: a kind before
  # a colon, or a publisher and a name joined by a dot; nil for plain text.
  defp reference_parts(typed) do
    {type, rest} =
      case String.split(typed, ":", parts: 2) do
        [kind, rest] -> {if(kind in Prima.ComponentRef.valid_types(), do: kind), rest}
        [rest] -> {nil, rest}
      end

    name =
      case rest |> String.split(":", parts: 2) |> hd() |> String.split(".", parts: 2) do
        [_publisher, name] -> name
        [only] -> if type, do: only
      end

    if name, do: {type, name}
  end

  defp nav_items(mode) do
    for item <- PrismWeb.Nav.items(mode), do: nav_item(item.label, item.path, item.icon)
  end

  defp nav_item(label, path, icon) do
    %{
      kind: :nav,
      label: label,
      hint: path,
      to: path,
      icon: icon,
      keywords: [label, path] |> Enum.join(" ") |> String.downcase()
    }
  end

  # Context-aware actions derived from the active focused resource.
  defp context_actions(%{focused_resource: {:request, id}}) do
    [
      %{
        kind: :action,
        label: "Open this request",
        hint: id,
        to: "/activities",
        icon: "play",
        keywords: "open request #{id}"
      }
    ]
  end

  defp context_actions(%{focused_resource: {:component, ref}}) do
    [
      %{
        kind: :action,
        label: "Open this component",
        hint: ref,
        to: "/components/#{URI.encode(ref)}",
        icon: "cube",
        keywords: "open component #{ref}"
      }
    ]
  end

  defp context_actions(%{focused_resource: {:tincture, id}}) do
    [
      %{
        kind: :action,
        label: "Open the desktop",
        hint: id,
        to: "/",
        icon: "palette",
        keywords: "open app #{id}"
      }
    ]
  end

  defp context_actions(_), do: []

  defp recent_request_items(ctx) do
    case call_tool(ctx, "mcp_log/list", %{"limit" => @max_recent}) do
      {:ok, %{logs: logs}} when is_list(logs) ->
        Enum.map(logs, fn log ->
          %{
            kind: :recent_request,
            label: "#{log[:tool] || "mcp"} / #{log[:action] || "?"}",
            hint: short(log[:id]),
            to: "/activities",
            icon: "play",
            keywords:
              ["request", log[:tool], log[:action], log[:id]]
              |> Enum.filter(& &1)
              |> Enum.join(" ")
              |> String.downcase()
          }
        end)

      _ ->
        []
    end
  end

  defp component_items(ctx, tool, args) do
    case call_tool(ctx, tool, args) do
      {:ok, %{components: list}} when is_list(list) ->
        Enum.map(list, fn comp ->
          ref = comp[:component_ref] || ""

          %{
            kind: :component,
            label: ref,
            hint: type_word(comp[:component_type]),
            to: "/components/#{URI.encode(ref)}",
            icon: "cube",
            keywords: ("component " <> ref) |> String.downcase()
          }
        end)

      _ ->
        []
    end
  end

  # A desktop opens the shell's chooser of desktops by its key; an app,
  # the tincture focused in the picker (`PrismWeb.DesktopLive`).
  defp tincture_path(t) do
    if Prism.Frames.canvas?(t),
      do: "/?shell=desktops",
      else:
        "/?publisher=#{URI.encode_www_form(t.publisher)}" <>
          "&tincture_name=#{URI.encode_www_form(t.name)}"
  end

  # An app is listed by its name; two of one name, from two publishers,
  # each by its publisher and name, so no two results read alike.
  defp tincture_items(ctx) do
    try do
      tinctures = Prism.TinctureRegistry.list_tinctures(ctx)
      shared = tinctures |> Enum.frequencies_by(& &1.name) |> Map.filter(fn {_, n} -> n > 1 end)

      Enum.map(tinctures, fn t ->
        %{
          kind: :tincture,
          label: if(Map.has_key?(shared, t.name), do: "#{t.publisher}.#{t.name}", else: t.name),
          hint: if(Prism.Frames.canvas?(t), do: "desktop", else: "app"),
          to: tincture_path(t),
          icon: "palette",
          keywords:
            ["app", t.publisher, t.name, t.title]
            |> Enum.filter(& &1)
            |> Enum.join(" ")
            |> String.downcase()
        }
      end)
    rescue
      # An empty palette and a broken palette look identical to the person
      # using it, so the exception at least reaches the log.
      exception ->
        Logger.warning(
          "[CommandPalette] entries could not be built: " <>
            Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
        )

        []
    end
  end

  # ============================================================================
  # Filter
  # ============================================================================

  defp filter_items(items, ""), do: items
  defp filter_items(items, nil), do: items

  # What is typed matched; a row whose shown name holds it comes before one
  # found only by its other words (an app's description), so the first
  # result, the one Enter opens, is the one the person named.
  defp filter_items(items, query) do
    needle = String.downcase(query)

    items
    |> Enum.filter(fn item -> String.contains?(item.keywords, needle) end)
    |> Enum.sort_by(fn item -> not String.contains?(String.downcase(item.label), needle) end)
  end

  # See `ExecutionsLive.short/1`: one truncation, in one unit.
  defp short(nil), do: ""
  defp short(s), do: truncate(s, 16)

  # A component's kind as the person reads it: an app is an app; another
  # kind keeps CYFR's own word for it.
  defp type_word("tincture"), do: "app"
  defp type_word(type) when is_binary(type), do: type
  defp type_word(_none), do: ""

  defp kind_label(:nav), do: "Page"
  defp kind_label(:action), do: "Action"
  defp kind_label(:recent_request), do: "Request"
  defp kind_label(:component), do: "Component"
  defp kind_label(:tincture), do: "App"
  defp kind_label(:thread), do: "Thread"

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="CommandPalette"
      data-open={if @open, do: "true", else: "false"}
    >
      <div
        :if={@open}
        class="fixed inset-0 z-[80] flex items-start justify-center bg-black/60 pt-[15vh] px-4"
      >
        <div
          class="w-full max-w-xl rounded-lg border border-gray-700 bg-gray-900 shadow-2xl"
          phx-click-away="close"
          phx-target={@myself}
        >
          <form
            class="border-b border-gray-800 px-4 py-3"
            phx-submit="pick_first"
            phx-target={@myself}
          >
            <input
              type="text"
              name="value"
              placeholder={
                if Prism.Labels.dev?(assigns[:ui_mode]),
                  do: "Search pages, components, requests…  (Esc to close)",
                  else: "Search pages, apps, threads…  (Esc to close)"
              }
              value={@query}
              phx-keyup="search"
              phx-target={@myself}
              phx-debounce="120"
              class="w-full bg-transparent text-sm text-white placeholder-gray-500 outline-none"
            />
          </form>

          <ul class="max-h-[50vh] overflow-y-auto py-1">
            <li :if={@items == []} class="px-4 py-6 text-center text-sm text-gray-500">
              No matches.
            </li>
            <%= for item <- @items do %>
              <li>
                <button
                  type="button"
                  class="flex w-full items-center gap-3 px-4 py-2 text-left text-sm text-gray-200 hover:bg-gray-800"
                  phx-click="pick"
                  phx-value-to={item.to}
                  phx-target={@myself}
                >
                  <.icon name={item.icon} class="h-4 w-4 text-gray-500" />
                  <span class="flex-1 truncate">{item.label}</span>
                  <span class="text-xs text-gray-500 truncate">{item.hint}</span>
                  <span class="rounded bg-gray-800 px-1.5 py-0.5 text-[10px] uppercase tracking-wider text-gray-500">
                    {kind_label(item.kind)}
                  </span>
                </button>
              </li>
            <% end %>
          </ul>

          <div class="flex items-center justify-between border-t border-gray-800 px-4 py-2 text-[11px] text-gray-500">
            <span>Enter opens the first</span>
            <span>⌘⇧K toggle</span>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
