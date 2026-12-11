# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.McpServersLive do
  @moduledoc """
  The athanor's MCP servers: every connection, a remote MCP server reached
  at its URL (`connections.list`), and every program whose talk is mcp
  (`programs.list`), one list by name, each with its state and its tools.

  Its one add form takes a name and a URL or a command. A URL
  (`http://` or `https://`) makes a connection (`connections.create`);
  anything else makes a program whose talk is mcp (`programs.create`).
  Either is confirmed by the person in the page's system layer, as any
  definition is, and the page repeats it once confirmed
  (`system_layer_repeat/4`).

  A row's Settings read it (`connections.get` or `programs.get`) and show
  its tools. A connection's offer Edit, Enable or Disable, Test, Refresh
  and Remove. **Edit** opens its address and its headers, one
  `Name: value` per line: a header whose stored value is a literal shows
  as `[set]`, which `connections.get` answers in its place, and a line
  left at `[set]` keeps that value (`keep_headers`), so no stored value
  reaches the page. Remove is asked on the card first. A program's offer
  no form for its command: they link to its row on the Programs page
  (`/programs?name=`), where its settings are edited.

  `?name=` (the `ui.mcp_server.focus` intent) opens one row's Settings.
  The page hears `Cyfr.Bus.program_rows/1` and `Cyfr.Bus.connections/1`
  and reads its list again on each.

  A row added or saved whose connect is refused, and a Test whose connect
  is refused, say why in the flash.

  Each change calls off the page's process and runs to its end if the
  person leaves (`PrismWeb.Ops.run_to_end/2`); the page says what it is
  doing until the answer comes and takes no other change meanwhile.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.SystemLayer

  # The events that call off the page's process, one at a time. While one
  # runs, every control that sends one is drawn disabled.
  @calls ~w(add save_connection delete toggle_enabled test refresh)

  # What a connection's Edit shows for a header whose stored value is a
  # literal: `connections.get` never answers it, and saving the line as it
  # stands keeps the stored value (`keep_headers`).
  @kept "[set]"

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe once, at mount: handle_params re-fires on every patch.
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.connections(actor))
    end

    {:ok,
     socket
     |> assign(:page_title, "MCP servers")
     |> assign(:active_nav, "mcp_servers")
     |> assign(:rows, [])
     |> assign(:loading, true)
     |> assign(:show_add, false)
     |> assign(:expanded_name, nil)
     |> assign(:detail, nil)
     |> assign(:form_error, nil)
     |> assign(:prefill, %{})
     # The connection an open Edit replaces: %{name, epoch, config}, its
     # config as `connections.get` answered it.
     |> assign(:editing, nil)
     # What the page is doing until a call's answer comes; nil when idle.
     |> assign(:working, nil)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if connected?(socket) do
      send(self(), :load)

      case params["name"] do
        name when is_binary(name) and name != "" -> send(self(), {:focus, name})
        _none -> :ok
      end
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event(event, _params, %{assigns: %{working: working}} = socket)
      when event in @calls and is_binary(working),
      do: {:noreply, socket}

  def handle_event("toggle_add", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_add, !socket.assigns.show_add)
     |> assign(:form_error, nil)
     |> assign(:editing, nil)}
  end

  # A URL makes a connection; anything else a program whose talk is mcp.
  def handle_event("add", params, socket) do
    name = trimmed(params, "name")
    target = trimmed(params, "target")

    if name == "" or target == "" do
      {:noreply, assign(socket, :form_error, "Name and a URL or a command are required.")}
    else
      {tool, config} = added(target)
      args = %{"name" => name, "config" => config}
      {:noreply, call(socket, working({:create, name}), {:create, name}, tool, args)}
    end
  end

  def handle_event("toggle_expand", %{"name" => name}, socket) do
    if socket.assigns.expanded_name == name,
      do: {:noreply, assign(socket, expanded_name: nil, detail: nil, editing: nil)},
      else: {:noreply, expand(socket, name)}
  end

  # A connection's whole definition: its address and its headers.
  def handle_event("edit", %{"name" => name}, socket) do
    case socket.assigns.detail do
      %{name: ^name, epoch: epoch} = detail ->
        config = Map.put(config(detail), "url", detail[:url] || config(detail)["url"])

        {:noreply,
         socket
         |> assign(:form_error, nil)
         |> assign(:editing, %{name: name, epoch: epoch, config: config})
         |> assign(:prefill, %{
           "url" => config["url"],
           "headers" =>
             Enum.map_join(Enum.sort(config["headers"] || %{}), "\n", fn {k, v} ->
               "#{k}: #{v}"
             end)
         })}

      _not_read ->
        {:noreply, put_flash(socket, :error, "Open the row first, then edit it.")}
    end
  end

  # Every member the form does not show is kept as it was read; a header
  # line left at [set] keeps its stored value.
  def handle_event("save_connection", %{"url" => url, "headers" => text}, socket) do
    %{name: name, epoch: epoch, config: read} = socket.assigns.editing

    case parse_headers(text) do
      {:ok, headers} ->
        {kept, given} = Enum.split_with(headers, fn {_name, value} -> value == @kept end)
        config = Map.merge(read, %{"url" => String.trim(url), "headers" => Map.new(given)})

        if Map.put(config, "headers", Map.new(headers)) == read do
          {:noreply,
           socket
           |> assign(:editing, nil)
           |> put_flash(:info, "Nothing changed in '#{name}'.")}
        else
          args = %{
            "name" => name,
            "epoch" => epoch,
            "config" => config,
            "keep_headers" => Enum.map(kept, &elem(&1, 0))
          }

          {:noreply,
           call(socket, working({:update, name}), {:update, name}, "connections/update", args)}
        end

      {:error, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  def handle_event("toggle_enabled", %{"name" => name, "enabled" => enabled}, socket) do
    {action, working} =
      if enabled == "true",
        do: {"disable", "Disabling #{name}…"},
        else: {"enable", "Enabling #{name}…"}

    {:noreply, call(socket, working, {:toggle, name}, "connections/#{action}", %{"name" => name})}
  end

  def handle_event("test", %{"name" => name}, socket),
    do:
      {:noreply,
       call(socket, "Testing #{name}…", {:test, name}, "connections/test", %{"name" => name})}

  def handle_event("refresh", %{"name" => name}, socket),
    do:
      {:noreply,
       call(socket, "Refreshing #{name}…", {:refresh, name}, "connections/refresh", %{
         "name" => name
       })}

  def handle_event("ask_delete", %{"name" => name}, socket) do
    {:noreply,
     SystemLayer.ask(socket, %{
       title: "Remove the MCP server #{name}?",
       sentence: "It is removed from this athanor.",
       label: "Remove",
       event: "delete",
       params: %{"name" => name}
     })}
  end

  def handle_event("delete", %{"name" => name}, socket) do
    {:noreply,
     call(socket, working({:delete, name}), {:delete, name}, "connections/delete", %{
       "name" => name
     })}
  end

  @impl true
  def handle_info(:load, socket),
    do: {:noreply, socket |> assign(:rows, rows(socket)) |> assign(:loading, false)}

  def handle_info({:focus, name}, socket) do
    if socket.assigns.expanded_name == name,
      do: {:noreply, socket},
      else: {:noreply, expand(socket, name)}
  end

  # A row expanded here and disabled elsewhere has its details read again.
  def handle_info(%Cyfr.Bus.ProgramRows{}, socket), do: {:noreply, moved(socket)}
  def handle_info(%Cyfr.Bus.Connections{}, socket), do: {:noreply, moved(socket)}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  @impl true
  def handle_async(:call, {:ok, {tag, call, outcome}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        assign(socket, :working, nil),
        tag,
        &{:noreply, called(&1, call, outcome)}
      )

  # Only the node's shutdown stops a call (`run_to_end/2`).
  def handle_async(:call, {:exit, _reason}, socket), do: {:noreply, socket}

  # The person confirmed a change the page asked for: it is made again,
  # once, naming the confirmation.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat(answer, tool, args, socket),
    do: {:noreply, call(socket, working(answer), answer, tool, args)}

  # ————— a row's call —————

  # The call, off the event and run to its end, then the list read again,
  # and the expanded row read again. A definition's change carries the ask
  # the page holds for it, and its answer is the layer's to settle.
  defp call(socket, working, answer, tool, args) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    expanded = socket.assigns.expanded_name
    repeat = if confirmed?(answer), do: SystemLayer.repeating(socket, answer), else: []

    socket
    |> assign(:working, working)
    |> start_async(
      :call,
      fn ->
        outcome =
          run_to_end(ctx.instance, fn ->
            result = call_tool(ctx, tool, args, repeat)
            rows = rows(ctx)
            {result, rows, expanded && detail(ctx, rows, expanded)}
          end)

        {tag, {answer, tool, args}, outcome}
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp confirmed?({kind, _name}) when kind in [:create, :update, :delete], do: true
  defp confirmed?(_answer), do: false

  defp working({:create, name}), do: "Adding #{name}…"
  defp working({:update, name}), do: "Saving #{name}…"
  defp working({:delete, name}), do: "Removing #{name}…"

  defp called(socket, call, {:error, _crashed} = result), do: settle(socket, call, result)

  defp called(socket, call, {result, rows, detail}) do
    socket
    |> assign(:rows, rows)
    |> assign(:detail, if(socket.assigns.expanded_name, do: detail))
    |> settle(call, result)
  end

  defp settle(socket, {answer, tool, args}, result) do
    if confirmed?(answer) do
      case SystemLayer.answer(socket, answer, tool, args, result) do
        {:ok, value, socket} -> answered(socket, answer, {:ok, value})
        {:error, reason, socket} -> answered(socket, answer, {:error, reason})
        {:asked, socket} -> assign(socket, :form_error, nil)
      end
    else
      answered(socket, answer, result)
    end
  end

  defp answered(socket, {:create, name}, {:ok, result}) do
    socket
    |> assign(show_add: false, form_error: nil, prefill: %{})
    |> done_flash(name, "added", result)
    |> warnings_flash(result)
  end

  defp answered(socket, {:create, _name}, {:error, reason}),
    do: assign(socket, :form_error, "Failed to add: #{error_message(reason)}")

  defp answered(socket, {:update, name}, {:ok, result}) do
    socket
    |> assign(editing: nil, form_error: nil, prefill: %{})
    |> done_flash(name, "saved", result)
    |> warnings_flash(result)
  end

  defp answered(socket, {:update, _name}, {:error, reason}),
    do: assign(socket, :form_error, "Failed to save: #{error_message(reason)}")

  defp answered(socket, {:delete, name}, {:ok, _}) do
    socket
    |> assign(expanded_name: nil, detail: nil, editing: nil)
    |> put_flash(:info, "'#{name}' removed.")
  end

  defp answered(socket, {:delete, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Failed to remove: #{error_message(reason)}")

  defp answered(socket, {:toggle, _name}, {:ok, _}), do: socket

  defp answered(socket, {:toggle, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Failed: #{error_message(reason)}")

  defp answered(socket, {:test, name}, {:ok, %{error: sentence}}) when is_binary(sentence),
    do: put_flash(socket, :error, "Test #{name}: #{sentence}")

  defp answered(socket, {:test, name}, {:ok, result}),
    do: put_flash(socket, :info, "Test #{name}: #{result[:status] || "unknown"}")

  defp answered(socket, {:test, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Test failed: #{error_message(reason)}")

  defp answered(socket, {:refresh, name}, {:ok, _}),
    do: put_flash(socket, :info, "Refreshed #{name}.")

  defp answered(socket, {:refresh, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Refresh failed: #{error_message(reason)}")

  # A row saved whose connect was refused says why.
  defp done_flash(socket, name, done, %{error: sentence}) when is_binary(sentence),
    do: put_flash(socket, :error, "'#{name}' #{done} — #{sentence}")

  defp done_flash(socket, name, done, result),
    do: put_flash(socket, :info, "'#{name}' #{done} (#{result[:status] || "saved"}).")

  defp warnings_flash(socket, %{warnings: [_ | _] = warnings}),
    do: put_flash(socket, :warning, Enum.join(warnings, " "))

  defp warnings_flash(socket, _result), do: socket

  # ————— reading —————

  # What the add form makes of what was typed: a connection at a URL, or
  # a program whose talk is mcp run from a command.
  defp added("http://" <> _ = url), do: {"connections/create", %{"url" => url}}
  defp added("https://" <> _ = url), do: {"connections/create", %{"url" => url}}
  defp added(command), do: {"programs/create", %{"talk" => "mcp", "command" => command}}

  # Every connection and every program whose talk is mcp, by name; a list
  # that cannot be read lists none of its rows.
  defp rows(socket_or_ctx) do
    connections =
      case call_tool(socket_or_ctx, "connections/list", %{}) do
        {:ok, %{connections: list}} -> Enum.map(list, &Map.put(&1, :kind, :connection))
        _unread -> []
      end

    programs =
      case call_tool(socket_or_ctx, "programs/list", %{}) do
        {:ok, %{programs: list}} ->
          for %{talk: "mcp"} = row <- list, do: Map.put(row, :kind, :program)

        _unread ->
          []
      end

    Enum.sort_by(connections ++ programs, & &1[:name])
  end

  defp expand(socket, name) do
    socket
    |> assign(expanded_name: name, editing: nil, form_error: nil)
    |> assign(:detail, detail(socket, socket.assigns.rows, name))
  end

  # A row's details by its own kind's `get`; nil for a row not listed or
  # not read.
  defp detail(socket_or_ctx, rows, name) do
    tool =
      case Enum.find(rows, &(&1[:name] == name)) do
        %{kind: :connection} -> "connections/get"
        %{kind: :program} -> "programs/get"
        nil -> nil
      end

    with tool when is_binary(tool) <- tool,
         {:ok, detail} <- call_tool(socket_or_ctx, tool, %{"name" => name}) do
      detail
    else
      _unread -> nil
    end
  end

  defp moved(socket) do
    socket = assign(socket, :rows, rows(socket))
    name = socket.assigns.expanded_name

    case Enum.find(socket.assigns.rows, &(&1[:name] == name)) do
      %{enabled: false} -> expand(socket, name)
      _other -> socket
    end
  end

  # One `Name: value` per line; blank lines are skipped.
  defp parse_headers(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, headers} ->
      case String.split(line, ":", parts: 2) do
        [name, value] when name != "" ->
          {:cont, {:ok, headers ++ [{String.trim(name), String.trim(value)}]}}

        _ ->
          {:halt, {:error, "Each header line is Name: value — #{inspect(line)} is not."}}
      end
    end)
  end

  defp config(%{config: %{} = config}), do: config
  defp config(_detail), do: %{}

  defp trimmed(params, key), do: String.trim(params[key] || "")

  # ————— the page —————

  @impl true
  def render(assigns) do
    ~H"""
    <div id="mcp-servers-page" class="space-y-6">
      <.page_header title="MCP servers">
        <:actions>
          <.button phx-click="toggle_add" data-test="add-mcp-server">
            {if @show_add, do: "Close", else: "Add an MCP server"}
          </.button>
        </:actions>
      </.page_header>

      <p :if={@working} role="status" data-test="mcp-working" class="text-sm text-gray-300">
        {@working}
      </p>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />

      <.card :if={@show_add}>
        <form
          id="add-mcp-server"
          phx-submit="add"
          class="space-y-4"
          phx-mounted={Phoenix.LiveView.JS.focus_first()}
        >
          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">Name</label>
            <.input
              name="name"
              required
              value={@prefill["name"]}
              placeholder="notion"
              class="max-w-xs font-mono"
            />
          </div>
          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">URL or command</label>
            <.input
              name="target"
              required
              value={@prefill["target"]}
              placeholder="https://mcp.example.com/mcp, or npx -y @modelcontextprotocol/server-github"
              class="font-mono"
            />
            <p class="text-xs text-gray-600 mt-1">
              An address that starts with <code class="text-gray-500">http://</code>
              or <code class="text-gray-500">https://</code>
              is a server elsewhere; its headers are set with Edit once it is added. Anything else is a command CYFR runs as a program, whose settings are on the Programs page.
            </p>
          </div>
          <div :if={@form_error && !@editing} class="text-sm text-red-400">{@form_error}</div>
          <.button type="submit" disabled={@working != nil}>Add</.button>
        </form>
      </.card>

      <.card>
        <div :if={@loading} class="py-8 text-center text-gray-500">Loading...</div>
        <div :if={!@loading && @rows == []} class="py-8">
          <.empty_state message="No MCP servers yet" />
        </div>
        <div :if={!@loading && @rows != []} class="overflow-x-auto">
          <table class="min-w-full divide-y divide-gray-800" id="mcp-servers">
            <thead>
              <tr>
                <th class="px-4 py-3 text-left text-xs font-medium text-gray-500">MCP server</th>
                <th class="px-4 py-3 text-left text-xs font-medium text-gray-500">State</th>
                <th class="px-4 py-3 text-left text-xs font-medium text-gray-500">Tools</th>
                <th class="px-4 py-3"><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody class="divide-y divide-gray-800">
              <%= for row <- @rows do %>
                <tr data-test="mcp-row" data-name={row[:name]} data-kind={row[:kind]}>
                  <td class="px-4 py-3 text-sm">
                    <span class="font-medium text-gray-100 break-words">{row[:name]}</span>
                    <span class="block text-xs text-gray-500 break-all" data-test="where">
                      {where(row)}
                    </span>
                  </td>
                  <td class="px-4 py-3 text-sm" data-test="status">
                    <.badge :if={row[:enabled] == false} color="gray">disabled</.badge>
                    <.badge :if={row[:enabled] != false} color={status_color(row[:status])}>
                      {row[:status] || "unknown"}
                    </.badge>
                  </td>
                  <td class="px-4 py-3 text-sm text-gray-400" data-test="tool-count">
                    {row[:tool_count] || "—"}
                  </td>
                  <td class="px-4 py-3 text-right">
                    <.button
                      variant="ghost"
                      size="sm"
                      phx-click="toggle_expand"
                      phx-value-name={row[:name]}
                      aria-expanded={to_string(@expanded_name == row[:name])}
                      data-test="settings"
                    >
                      Settings
                    </.button>
                  </td>
                </tr>
                <tr
                  :if={@expanded_name == row[:name]}
                  class="bg-gray-900/60"
                  data-settings={row[:name]}
                >
                  <td colspan="4" class="px-4 py-4">
                    <.row_settings
                      row={row}
                      detail={@detail}
                      editing={@editing}
                      prefill={@prefill}
                      form_error={@form_error}
                      working={@working}
                      athanor_route={@athanor_route}
                    />
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </.card>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :detail, :any, required: true
  attr :editing, :any, required: true
  attr :prefill, :map, required: true
  attr :form_error, :any, required: true
  attr :working, :any, required: true
  attr :athanor_route, :any, required: true

  # A row's Settings: its tools, and a connection's changes or a program's
  # way to its row on the Programs page.
  defp row_settings(assigns) do
    ~H"""
    <div class="space-y-4">
      <div :for={warning <- (@detail && @detail[:warnings]) || []} class="text-sm text-yellow-300">
        {warning}
      </div>
      <div :if={@detail && (@detail[:tools] || []) != []} class="space-y-2" data-test="tools">
        <h4 class="text-sm font-medium text-gray-400 mb-2">
          Tools ({length(@detail[:tools] || [])})
        </h4>
        <div class="space-y-1">
          <div
            :for={tool <- @detail[:tools] || []}
            class="flex items-baseline gap-2 text-sm px-2 py-1 rounded bg-gray-800/50"
          >
            <span class="font-mono text-blue-400">{tool["name"]}</span>
            <span class="text-gray-500 text-xs truncate">{tool["description"]}</span>
          </div>
        </div>
      </div>
      <p :if={@row[:kind] == :program} class="text-sm text-gray-300">
        A program CYFR runs from a command. Its command, folder, hosts and environment are set on the Programs page.
        <.link
          navigate={
            PrismWeb.Focus.path(@athanor_route, "/programs?name=" <> URI.encode_www_form(@row[:name]))
          }
          class="text-blue-400 hover:text-blue-300"
          data-test="programs-link"
        >
          Open it on the Programs page
        </.link>
      </p>
      <form
        :if={@row[:kind] == :connection && @editing && @editing.name == @row[:name]}
        id="edit-connection"
        phx-submit="save_connection"
        class="space-y-4"
      >
        <p class="text-sm text-gray-300" data-test="editing">
          Replace the address and headers of <span class="font-mono">{@editing.name}</span>. A header shown as
          <code class="text-gray-400">[set]</code>
          keeps its stored value unless you type a new one.
        </p>
        <div>
          <label class="block text-xs text-gray-500 uppercase mb-1">Address</label>
          <.input name="url" required value={@prefill["url"]} class="font-mono" />
        </div>
        <div>
          <label class="block text-xs text-gray-500 uppercase mb-1">
            Headers (Name: value per line)
          </label>
          <textarea
            name="headers"
            rows="4"
            class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500 font-mono"
          >{@prefill["headers"]}</textarea>
          <p class="text-xs text-gray-600 mt-1">
            A value may be <code class="text-gray-500">vault:ENTRY</code>
            or <code class="text-gray-500">Bearer vault:ENTRY</code>, a single-field entry
            whose destination covers this address (create one on the Vault page).
          </p>
        </div>
        <div :if={@form_error} class="text-sm text-red-400">{@form_error}</div>
        <.button type="submit" disabled={@working != nil}>Save</.button>
      </form>
      <div
        :if={@row[:kind] == :connection}
        class="flex flex-wrap gap-2 pt-2 border-t border-gray-800"
      >
        <.button
          variant="ghost"
          phx-click="toggle_enabled"
          phx-value-name={@row[:name]}
          phx-value-enabled={to_string(@row[:enabled])}
          disabled={@working != nil}
          data-test="toggle-enabled"
        >
          {if @row[:enabled] == true, do: "Disable", else: "Enable"}
        </.button>
        <.button
          :if={@detail}
          variant="ghost"
          phx-click="edit"
          phx-value-name={@row[:name]}
          data-test="edit"
        >
          Edit
        </.button>
        <.button
          variant="ghost"
          phx-click="test"
          phx-value-name={@row[:name]}
          disabled={@working != nil}
        >
          Test
        </.button>
        <.button
          variant="ghost"
          phx-click="refresh"
          phx-value-name={@row[:name]}
          disabled={@working != nil}
        >
          Refresh
        </.button>
        <.button
          variant="ghost"
          phx-click="ask_delete"
          phx-value-name={@row[:name]}
          disabled={@working != nil}
          data-test="remove-connection"
        >
          Remove
        </.button>
      </div>
    </div>
    """
  end

  # Where a row is reached: a connection's address, or that a program runs
  # from a command.
  defp where(%{kind: :connection} = row), do: row[:url]
  defp where(%{kind: :program}), do: "a program CYFR runs"

  defp status_color(status) when status in ["ready", "connected", "running"], do: "green"
  defp status_color(status) when status in ["error", "crashed", "failed"], do: "red"

  defp status_color(status)
       when status in ["disconnected", "connecting", "starting", "idle", "stopped"],
       do: "yellow"

  defp status_color(_), do: "gray"
end
