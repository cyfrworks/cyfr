# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CommandPaletteLiveComponent do
  @moduledoc """
  The command palette (⌘⇧K, the topbar's search icon, Settings'
  Search row) — fuzzy-search across the mode's pages and, in `dev`, recent
  activity, entries and tinctures. A typed search also lists the
  person's threads whose title holds it (`Aqua.threads/2`'s `title:`,
  over every thread of theirs), each opened on the desktop by its key
  `threads` (`?shell=threads&ref=<id>`): a shared thread in the chat, one
  of the athanor in Aqua's panel.

  Stateless modal LiveComponent rendered from the app layout. The companion
  JS hook (`assets/js/hooks/command_palette.js`) listens for the keyboard
  shortcut and pushes `toggle` / `close` events here; the click triggers
  push the same events by target.

  All backing queries pass through tenant-scoped APIs — the `call_log`
  tool's `list` reads the call log under the user's `Sanctum.Context`,
  and Compendium / TinctureRegistry lookups use the same context. The
  palette never calls platform-scope variants. Action invocation goes
  through `Sanctum.Gate.call_external/4` with the user's context — same
  authz path as a normal page interaction.
  """

  use PrismWeb, :live_component

  require Logger

  @max_recent 8
  # The installed entries a typed search shows at most, as the
  # Compendium matches them.
  @max_matches 50

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:open, false)
     |> assign(:query, "")
     |> assign(:items, [])
     |> assign(:all_items, [])
     |> assign(:entries?, false)
     |> assign(:entries, [])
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
  # filtered while typing. Installed entries are the Compendium's to
  # match (`entry.search` over the installed ones), so a search
  # finds one by its name however many are installed. The field's search is
  # debounced, so the key that closes the palette sends one after the
  # close: it is dropped, and the palette opens empty.
  def handle_event("search", _params, %{assigns: %{open: false}} = socket),
    do: {:noreply, socket}

  def handle_event("search", %{"value" => query}, socket) when is_binary(query) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket |> assign(:query, query) |> find_entries() |> find_threads() |> refilter()}
    end)
  end

  # `canvas` is the canvas the desktop shows, asked of the desktop as a
  # page's close asks it (`PrismWeb.ShellLive`'s `show_canvas`), through
  # the palette's hook, so the page lands on that thread's address.
  def handle_event("pick", %{"to" => "canvas"}, socket),
    do: {:noreply, socket |> close() |> push_event("show_canvas", %{})}

  # `door` is the door to every tincture the person may open, the
  # desktop's own (`PrismWeb.ShellLive.Door`), which its hook shows.
  def handle_event("pick", %{"to" => "door"}, socket),
    do: {:noreply, socket |> close() |> push_event("show_door", %{})}

  # Every other target is a page path; `Nav.href/2` decides whether the focus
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
        socket |> assign(:query, query) |> find_entries() |> find_threads() |> refilter()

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
    |> assign(:entries, [])
    |> assign(:threads, [])
  end

  # ============================================================================
  # Item assembly
  # ============================================================================

  # The mode's pages always; the developer's lookups — recent requests,
  # entries — only where those pages exist to open. Before anything is
  # typed the entries are the newest few.
  defp load_items(socket) do
    ctx = socket.assigns[:context]
    mode = Prism.Mode.mode(socket.assigns[:ui_mode])

    items =
      cond do
        is_nil(ctx) ->
          nav_items(mode, false)

        Prism.Mode.dev?(mode) ->
          nav_items(mode, ctx.platform_admin) ++
            [door_item()] ++
            context_actions(socket.assigns[:active_context]) ++
            recent_request_items(ctx) ++
            tincture_items(ctx)

        true ->
          nav_items(mode, ctx.platform_admin) ++ [door_item()] ++ tincture_items(ctx)
      end

    socket
    |> assign(:all_items, items)
    |> assign(:entries?, not is_nil(ctx) and Prism.Mode.dev?(mode))
    |> find_entries()
    |> find_threads()
    |> refilter()
  end

  defp refilter(socket) do
    %{all_items: items, query: query, entries: entries, threads: threads} =
      socket.assigns

    assign(socket, :items, filter_items(items, query) ++ threads ++ entries)
  end

  # The person's threads whose name holds what is typed, read under the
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

  # A thread by its one name (`Aqua.threads/2`'s title), opened on the
  # desktop by the shell's key `threads`.
  defp thread_item(thread) do
    %{
      kind: :thread,
      label: thread.title,
      hint: thread_word(thread),
      to: "/?" <> URI.encode_query(shell: "threads", ref: thread.id),
      icon: "document",
      keywords: String.downcase(thread.title)
    }
  end

  defp thread_word(%{kind: :shared, with: %{}}), do: "DM"
  defp thread_word(%{kind: :shared}), do: "group"
  defp thread_word(%{kind: kind}), do: to_string(kind)

  defp find_entries(%{assigns: %{entries?: false}} = socket),
    do: assign(socket, :entries, [])

  defp find_entries(socket) do
    ctx = socket.assigns.context

    case String.trim(socket.assigns.query) do
      "" ->
        assign(socket, :entries, entry_items(ctx, "entry.list", %{"limit" => @max_recent}))

      typed ->
        assign(socket, :entries, matching_entries(ctx, typed))
    end
  end

  # The Compendium matches a name or a description. Text that reads as a
  # reference in Prima's one grammar (`Prima.EntryRef.parse/1`), whole
  # (`r:stripe.com.widget:1.0.0`), without its version, or with its version
  # still being typed (`r:local.http:0.1`), is answered by the entry's own
  # read, however many entries share its name, and by a search for its
  # name, narrowed to the kind, that keeps the answers whose reference holds
  # the text, so a name cut short (`r:local.ht`) still finds. When neither
  # finds one, the text is searched as it was typed, so a name or a
  # description with a dot in it (`v1.2`) is still found.
  defp matching_entries(ctx, typed) do
    with {:ok, ref, version} <- typed_reference(typed),
         [_ | _] = found <-
           Enum.uniq_by(
             read_entry(ctx, ref, version) ++ by_reference(ctx, typed, ref.kind, ref.name),
             & &1.to
           ) do
      found
    else
      _plain_or_none ->
        args = %{"query" => typed, "source" => "local", "limit" => @max_matches}
        entry_items(ctx, "entry.search", args)
    end
  end

  # The entry reference typed, and as much of its version as is typed: the
  # whole text as Prima reads it, or the text before its last colon as
  # Prima reads it at a name only, and the version begun after it.
  defp typed_reference(typed) do
    read =
      case Prima.EntryRef.parse(typed) do
        {:ok, ref} ->
          {:ok, ref, ref.version || ""}

        {:error, _unread} ->
          with [_, before, version] <- Regex.run(~r/\A(.*):([^:]*)\z/s, typed),
               {:ok, %Prima.EntryRef{version: nil} = ref} <- Prima.EntryRef.parse(before),
               do: {:ok, ref, version}
      end

    with {:ok, ref, _version} <- read,
         true <- ref.kind in Prima.EntryRef.kinds(),
         do: read
  end

  # The entry the reference names, the newest of its name when it names no
  # version, while its version begins with the version typed.
  defp read_entry(ctx, ref, version) do
    case call_tool(ctx, "entry.inspect", %{"reference" => Prima.EntryRef.to_string(ref)}) do
      {:ok, %{"entry_ref" => entry_ref, "kind" => kind, "version" => found}}
      when is_binary(found) ->
        if String.starts_with?(found, version), do: [entry_item(entry_ref, kind)], else: []

      _not_held ->
        []
    end
  end

  defp by_reference(ctx, typed, kind, name) do
    args = %{"query" => name, "kind" => kind, "source" => "local", "limit" => @max_matches}
    needle = String.downcase(typed)

    ctx
    |> entry_items("entry.search", args)
    |> Enum.filter(&String.contains?(String.downcase(&1.label), needle))
  end

  defp nav_items(mode, administrator?) do
    for item <- PrismWeb.Nav.items(mode, administrator?),
        do: nav_item(item.label, item.path, item.icon, Map.get(item, :words, []))
  end

  # A page is found by its name, its path and what it does (`PrismWeb.Nav`'s
  # `words`).
  defp nav_item(label, path, icon, words) do
    %{
      kind: :nav,
      label: label,
      hint: path,
      to: path,
      icon: icon,
      keywords: [label, path | words] |> Enum.join(" ") |> String.downcase()
    }
  end

  # Context-aware actions derived from the active focused resource.
  defp context_actions(%{focused_resource: {:request, id}}) do
    [
      %{
        kind: :action,
        label: "Open this request",
        hint: id,
        to: request_path(id),
        icon: "play",
        keywords: "open request #{id}"
      }
    ]
  end

  defp context_actions(%{focused_resource: {:entry, ref}}) do
    [
      %{
        kind: :action,
        label: "Open this entry",
        hint: ref,
        to: "/compendium/#{URI.encode(ref)}",
        icon: "cube",
        keywords: "open entry #{ref}"
      }
    ]
  end

  defp context_actions(%{focused_resource: {:tincture, id}}) do
    [
      %{
        kind: :action,
        label: "Open the canvas",
        hint: id,
        to: "canvas",
        icon: "palette",
        keywords: "open tincture #{id}"
      }
    ]
  end

  defp context_actions(_), do: []

  defp door_item do
    %{
      kind: :action,
      label: "Tinctures",
      hint: "everything you can open",
      to: "door",
      icon: "cube",
      keywords: "tinctures apps open door shared"
    }
  end

  # The Activities page opened at the request a row belongs to; a row that
  # names none opens the list.
  defp request_path(id) when is_binary(id), do: "/activities?" <> URI.encode_query(id: id)
  defp request_path(_none), do: "/activities"

  defp recent_request_items(ctx) do
    case call_tool(ctx, "call_log.list", %{"limit" => @max_recent}) do
      {:ok, %{logs: logs}} when is_list(logs) ->
        Enum.map(logs, fn log ->
          %{
            kind: :recent_request,
            label: "#{log[:tool] || log[:via] || "?"} / #{log[:action] || "?"}",
            hint: short(log[:id]),
            to: request_path(log[:request_id]),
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

  defp entry_items(ctx, tool, args) do
    case call_tool(ctx, tool, args) do
      {:ok, %{entries: list}} when is_list(list) ->
        Enum.map(list, &entry_item(&1[:entry_ref] || "", &1[:kind]))

      _ ->
        []
    end
  end

  defp entry_item(ref, kind) do
    %{
      kind: :entry,
      label: ref,
      hint: kind_word(kind),
      to: "/compendium/#{URI.encode(ref)}",
      icon: "cube",
      keywords: ("entry " <> kind_word(kind) <> " " <> ref) |> String.downcase()
    }
  end

  defp kind_word("r"), do: "reagent"
  defp kind_word("t"), do: "tincture"
  defp kind_word(_other), do: ""

  # A canvas opens Aqua's page at the canvas settings, where it is picked
  # for the daily thread or as the default for workspace threads; another
  # tincture, the tincture focused in the picker (`PrismWeb.DesktopLive`).
  defp tincture_path(t) do
    if Prism.Frames.canvas?(t),
      do: "/aqua?canvases=1",
      else:
        "/?publisher=#{URI.encode_www_form(t.publisher)}" <>
          "&tincture_name=#{URI.encode_www_form(t.name)}"
  end

  # A tincture is listed by its name; two of one name, from two publishers,
  # each by its publisher and name, so no two results read alike.
  defp tincture_items(ctx) do
    try do
      tinctures = Prism.TinctureRegistry.list_tinctures(ctx)
      shared = tinctures |> Enum.frequencies_by(& &1.name) |> Map.filter(fn {_, n} -> n > 1 end)

      Enum.map(tinctures, fn t ->
        %{
          kind: :tincture,
          label: if(Map.has_key?(shared, t.name), do: "#{t.publisher}.#{t.name}", else: t.name),
          hint: if(Prism.Frames.canvas?(t), do: "canvas", else: "tincture"),
          to: tincture_path(t),
          icon: "palette",
          keywords:
            ["tincture", t.publisher, t.name, t.title]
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
  # found only by its other words (a tincture's description), so the first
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

  defp kind_label(:nav), do: "Page"
  defp kind_label(:action), do: "Action"
  defp kind_label(:recent_request), do: "Request"
  defp kind_label(:entry), do: "Entry"
  defp kind_label(:tincture), do: "Tincture"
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
                if Prism.Mode.dev?(assigns[:ui_mode]),
                  do: "Search pages, entries, requests…  (Esc to close)",
                  else: "Search pages, tinctures, threads…  (Esc to close)"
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
                  <%!-- A thread's name wraps whole: what tells two threads apart ends it. --%>
                  <span
                    :if={item.kind == :thread}
                    class="min-w-0 flex-1 break-words"
                    title={item.label}
                  >
                    {item.label}
                  </span>
                  <span :if={item.kind != :thread} class="flex-1 truncate">{item.label}</span>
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
            <span>
              <span class="[html[data-mac]_&]:hidden">Ctrl+Shift+K</span><span class="hidden [html[data-mac]_&]:inline">⌘⇧K</span>
              toggle
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
