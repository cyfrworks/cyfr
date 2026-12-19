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
  reaches the page. Nor does one that is typed: the browser keeps the box,
  its save opens the headers in the call that makes the change
  (`CyfrWeb.TypedSecrets`), and the browser sends the form again once the
  change is confirmed. Remove is asked on the card first. A program's offer
  no form for its command: they link to its row on the Programs page
  (`/programs?name=`), where its settings are edited.

  `?name=` (the `ui.mcp_server.focus` intent) opens one row's Settings.
  The page hears `Cyfr.Bus.program_rows/1` and `Cyfr.Bus.connections/1`
  and reads its list again on each. After every read of the list the open
  row is checked against it: details at another revision are read again,
  and an Edit opened at another epoch is closed, saying the row changed.
  An answer read before what is shown is not applied.

  Each act on a row answers in that row, under it, until the next press:
  a refusal as one, what was done as a plain line (`row_answer/1`). A row
  added or saved is marked where it stands and says there how it connected,
  why a connect was refused, what the save opened and the owner's
  warnings; a Test whose connect is refused says why there. A notice is
  raised only where no row is left to answer in: a server removed, or an
  answer for a row no longer listed. An open form has one Cancel beside
  its solid button, and the header shows no button while Add is open.

  Each change calls off the page's process and runs to its end if the
  person leaves (`PrismWeb.Ops.run_to_end/2`); the page says what it is
  doing until the answer comes and takes no other change meanwhile.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias CyfrWeb.TypedSecrets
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
     # Whether the last read of either list failed.
     |> assign(:unread, false)
     |> assign(:loading, true)
     |> assign(:show_add, false)
     |> assign(:expanded_name, nil)
     |> assign(:detail, nil)
     # One form stands open at a time, each with its own state. Add's:
     # what was typed (`add_prefill`), the fields a press left empty, each
     # refused under itself (`missing`), and the refusal of the whole form
     # (`add_error`). An Edit's: `prefill` and `form_error`.
     |> assign(:add_prefill, %{})
     |> assign(:missing, [])
     |> assign(:add_error, nil)
     |> assign(:prefill, %{})
     |> assign(:form_error, nil)
     # The connection an open Edit replaces: %{name, epoch, config}, its
     # config as `connections.get` answered it.
     |> assign(:editing, nil)
     # What the last press answered in a row: `%{at: name, kind: :refused |
     # :said, lines: [words]}`, drawn under that row; and the row just
     # added or saved, marked where it stands. Both go at the next press.
     |> assign(:answer, nil)
     |> assign(:made, nil)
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
     |> pressed()
     |> assign(:show_add, !socket.assigns.show_add)
     |> add_cleared()
     |> edit_closed()}
  end

  # What is typed into Add is kept, and a field changed loses its refusal:
  # one left empty is no longer missing once it holds something, and the
  # form's own refusal goes.
  def handle_event("fill_add", params, socket) do
    typed = Map.take(params, ~w(name target))

    missing =
      Enum.reject(socket.assigns.missing, &(trimmed(typed, Atom.to_string(&1)) != ""))

    {:noreply,
     socket
     |> assign(:add_prefill, Map.merge(socket.assigns.add_prefill, typed))
     |> assign(:missing, missing)
     |> assign(:add_error, nil)}
  end

  # What is typed into an Edit is kept, all but its headers, which the
  # browser keeps and no change carries; and its refusal goes as a field
  # changes.
  def handle_event("fill_edit", params, %{assigns: %{editing: %{}}} = socket) do
    typed = Map.take(params, ~w(url console tool_patterns timeout_ms))

    {:noreply,
     socket
     |> assign(:prefill, Map.merge(socket.assigns.prefill, typed))
     |> assign(:form_error, nil)}
  end

  def handle_event("fill_edit", _params, socket), do: {:noreply, socket}

  # A URL makes a connection; anything else a program whose talk is mcp.
  def handle_event("add", params, socket) do
    socket = pressed(socket)
    name = trimmed(params, "name")
    target = trimmed(params, "target")
    socket = assign(socket, add_prefill: %{"name" => name, "target" => target}, add_error: nil)

    # An empty field is refused under itself, what was typed in the other kept.
    case for {field, ""} <- [name: name, target: target], do: field do
      [] ->
        {tool, config} = added(target)
        args = %{"name" => name, "config" => config}
        socket = assign(socket, :missing, [])
        {:noreply, call(socket, working({:create, name}), {:create, name}, tool, args)}

      missing ->
        {:noreply, assign(socket, :missing, missing)}
    end
  end

  def handle_event("toggle_expand", %{"name" => name}, socket) do
    socket = pressed(socket)

    if socket.assigns.expanded_name == name,
      do: {:noreply, socket |> assign(expanded_name: nil, detail: nil) |> edit_closed()},
      else: {:noreply, expand(socket, name)}
  end

  # A connection's whole definition: its address and its headers.
  def handle_event("edit", %{"name" => name}, socket) do
    socket = pressed(socket)

    case socket.assigns.detail do
      %{name: ^name, epoch: epoch} = detail ->
        config = Map.put(config(detail), "url", detail[:url] || config(detail)["url"])

        # An Edit opened closes Add: one form at a time.
        {:noreply,
         socket
         |> assign(:show_add, false)
         |> add_cleared()
         |> edit_closed()
         |> assign(:editing, %{name: name, id: detail[:id], epoch: epoch, config: config})
         |> assign(
           :prefill,
           Map.merge(reach_prefill(config), %{
             "url" => config["url"],
             "headers" =>
               Enum.map_join(Enum.sort(config["headers"] || %{}), "\n", fn {k, v} ->
                 "#{k}: #{v}"
               end)
           })
         )}

      _not_read ->
        {:noreply, row_refused(socket, name, "Open the row first, then edit it.")}
    end
  end

  # An Edit's own Cancel: its form closes, nothing sent.
  def handle_event("cancel_edit", _params, socket) do
    {:noreply, socket |> pressed() |> edit_closed()}
  end

  # Every member the form does not show is kept as it was read, and so is
  # a reach field left as shown; a header line left at [set] keeps its
  # stored value. Its tools are sent as a patch (`patch/3`): left as read,
  # left out; cleared, null, every tool. A header may hold a secret, so the
  # headers are opened (`CyfrWeb.TypedSecrets`), read and handed on in the
  # call's own process.
  def handle_event("save_connection", %{"url" => url} = params, socket) do
    socket = pressed(socket)
    %{name: name, epoch: epoch, config: read} = editing = socket.assigns.editing

    case reach(params, read) do
      {:ok, reach} ->
        page = TypedSecrets.page(socket)
        config = read |> Map.put("url", String.trim(url)) |> with_reach(reach)
        args = %{"name" => name, "id" => editing[:id], "epoch" => epoch}

        saved = fn ctx, tool, args, repeat ->
          opened =
            TypedSecrets.open(page, params, fn typed ->
              with {:ok, headers} <- headers(typed, read),
                   {:ok, change} <- change(config, read, headers),
                   do: call_tool(ctx, tool, Map.merge(args, change), repeat)
            end)

          with {:error, {:not_arrived, field}} <- opened,
               do: {:error, {:form, {field, TypedSecrets.not_arrived()}}}
        end

        working = working({:update, name})
        {:noreply, call(socket, working, {:update, name}, "connections.update", args, saved)}

      {:error, refusal} ->
        # A confirmation held for the form, which the browser sent again, is
        # let go.
        {_released, socket} = SystemLayer.release(socket, {:update, name}, :form_unreadable)
        {:noreply, assign(socket, :form_error, refusal)}
    end
  end

  def handle_event("toggle_enabled", %{"name" => name, "enabled" => enabled}, socket) do
    {action, working} =
      if enabled == "true",
        do: {"disable", "Disabling #{name}…"},
        else: {"enable", "Enabling #{name}…"}

    {:noreply,
     socket
     |> pressed()
     |> call(working, {:toggle, name}, Prima.OperationName.name("connections", action), %{
       "name" => name
     })}
  end

  def handle_event("test", %{"name" => name}, socket),
    do:
      {:noreply,
       socket
       |> pressed()
       |> call("Testing #{name}…", {:test, name}, "connections.test", %{"name" => name})}

  def handle_event("refresh", %{"name" => name}, socket),
    do:
      {:noreply,
       socket
       |> pressed()
       |> call("Refreshing #{name}…", {:refresh, name}, "connections.refresh", %{
         "name" => name
       })}

  # The ask and what follows are the owner's words (`connections.delete`'s
  # declaration and answer): the page writes none of its own. The card
  # carries the row it was drawn for, by its id, and its confirm removes
  # that row alone.
  def handle_event("ask_delete", %{"name" => name, "id" => id}, socket) do
    %{title: title, sentence: sentence} = Sanctum.Catalog.words("connections.delete")

    {:noreply,
     SystemLayer.ask(pressed(socket), %{
       title: "#{title} #{name}?",
       sentence: sentence,
       label: "Remove",
       event: "delete",
       params: %{"name" => name, "id" => id}
     })}
  end

  def handle_event("delete", %{"name" => name, "id" => id}, socket) do
    {:noreply,
     call(socket, working({:delete, name}), {:delete, name}, "connections.delete", %{
       "name" => name,
       "id" => id
     })}
  end

  @impl true
  def handle_info(:load, socket) do
    {rows, unread} = rows(socket)
    {:noreply, socket |> assign(rows: rows, unread: unread, loading: false) |> open_row()}
  end

  def handle_info({:focus, name}, socket) do
    if socket.assigns.expanded_name == name,
      do: {:noreply, socket},
      else: {:noreply, expand(socket, name)}
  end

  # A change elsewhere reads the list again, and the open row is checked
  # against it.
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

  # Only the node's shutdown stops a call (`run_to_end/2`), and an answer
  # is taken only through the guard, with the focus it was started under:
  # a stopped call carries none, so nothing is changed for it.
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
  # `dispatch` makes the call when its arguments are not all `args`: what it
  # adds to them stays in the call's own process.
  defp call(socket, working, answer, tool, args, dispatch \\ &call_tool/4) do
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
            result = dispatch.(ctx, tool, args, repeat)
            {rows, unread} = rows(ctx)
            {result, {rows, unread}, {expanded, expanded && detail(ctx, rows, expanded)}}
          end)

        {tag, {answer, tool, args}, outcome}
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp confirmed?({kind, _name}) when kind in [:create, :update, :delete], do: true
  defp confirmed?(_answer), do: false

  # An Edit is sent again by the browser once it is confirmed, which holds
  # its headers; the page repeats any other change itself.
  defp form_of({:update, _name}, %{"id" => id}), do: {:kept, form_id(%{id: id})}
  defp form_of(_answer, _args), do: nil

  # A row's Edit is a form of its own, so one row's change is never sent
  # from another's form.
  defp form_id(%{id: id}), do: "edit-connection-" <> id

  defp working({:create, name}), do: "Adding #{name}…"
  defp working({:update, name}), do: "Saving #{name}…"
  defp working({:delete, name}), do: "Removing #{name}…"

  defp called(socket, call, {:error, _crashed} = result), do: settle(socket, call, result)

  # What the call read applies only where it is not older than what is
  # shown: the list unless it holds a row at an earlier epoch than the
  # list shown, the details only while the row they were read for is the
  # open one and not at an earlier epoch than the details shown.
  defp called(socket, call, {result, {rows, unread}, {read_for, detail}}) do
    %{rows: shown, detail: shown_detail, expanded_name: open} = socket.assigns

    socket =
      if older?(rows, shown), do: socket, else: assign(socket, rows: rows, unread: unread)

    socket =
      if open == read_for and not older?(detail, shown_detail),
        do: assign(socket, :detail, detail),
        else: socket

    socket |> settle(call, result) |> open_row()
  end

  # An Edit whose headers were not sent on says why under them, and a
  # confirmation held for it is let go.
  defp settle(socket, {{_update, name} = answer, _tool, _args}, {:error, {:form, refusal}}) do
    {_released, socket} = SystemLayer.release(socket, answer, :form_unreadable)

    case refusal do
      :unchanged ->
        socket |> edit_closed() |> row_said(name, ["Nothing changed in '#{name}'."])

      {_field, words} ->
        edit_refused(socket, name, words, refusal)
    end
  end

  defp settle(socket, {answer, tool, args}, result) do
    if confirmed?(answer) do
      case SystemLayer.answer(socket, answer, tool, args, result, form: form_of(answer, args)) do
        {:ok, value, socket} -> answered(socket, answer, {:ok, value})
        {:error, reason, socket} -> answered(socket, answer, {:error, reason})
        {:asked, socket} -> assign(socket, form_error: nil, add_error: nil)
      end
    else
      answered(socket, answer, result)
    end
  end

  # An Add's form is closed; an Edit opened while it ran keeps its own.
  defp answered(socket, {:create, name}, {:ok, result}) do
    socket
    |> assign(:show_add, false)
    |> add_cleared()
    |> done(name, "added", result)
  end

  defp answered(socket, {:create, name}, {:error, reason}),
    do: add_refused(socket, name, "Failed to add: #{error_message(reason)}")

  defp answered(socket, {:update, name}, {:ok, result}) do
    socket
    |> edit_closed()
    |> done(name, "saved", result)
  end

  defp answered(socket, {:update, name}, {:error, reason}),
    do: edit_refused(socket, name, "Failed to save: #{error_message(reason)}")

  defp answered(socket, {:delete, _name}, {:ok, %{deleted: name}}) do
    socket
    |> edit_closed()
    |> assign(expanded_name: nil, detail: nil)
    |> put_flash(:info, "'#{name}' removed.")
  end

  defp answered(socket, {:delete, name}, {:error, reason}),
    do: row_refused(socket, name, "Failed to remove: #{error_message(reason)}")

  defp answered(socket, {:toggle, _name}, {:ok, _}), do: socket

  defp answered(socket, {:toggle, name}, {:error, reason}),
    do: row_refused(socket, name, "Failed: #{error_message(reason)}")

  defp answered(socket, {:test, name}, {:ok, result}),
    do: row_said(socket, name, ["Test #{name}: #{result[:status] || "unknown"}"])

  # A failed probe is the owner's refusal, in its own words.
  defp answered(socket, {:test, name}, {:error, reason}),
    do: row_refused(socket, name, "Test #{name}: #{error_message(reason)}")

  defp answered(socket, {:refresh, name}, {:ok, _}),
    do: row_said(socket, name, ["Refreshed #{name}."])

  defp answered(socket, {:refresh, name}, {:error, reason}),
    do: row_refused(socket, name, "Refresh failed: #{error_message(reason)}")

  # A form's refusal is said under that form while it stands: Add's under
  # Add, a save's under the Edit of the row it saved. Closed since, it is
  # said in the row, or in a notice where no such row is listed.
  defp add_refused(%{assigns: %{show_add: true}} = socket, _name, words),
    do: assign(socket, :add_error, words)

  defp add_refused(socket, name, words), do: row_refused(socket, name, words)

  defp edit_refused(socket, name, words, refusal \\ nil)

  defp edit_refused(%{assigns: %{editing: %{name: name}}} = socket, name, words, refusal),
    do: assign(socket, :form_error, refusal || refusal(words))

  defp edit_refused(socket, name, words, _refusal), do: row_refused(socket, name, words)

  # Add's own state let go, and an Edit's.
  defp add_cleared(socket), do: assign(socket, add_prefill: %{}, missing: [], add_error: nil)
  # An Edit closes with what it asked for and waits to be confirmed
  # (`PrismWeb.SystemLayer.form_closed/2`).
  defp edit_closed(%{assigns: %{editing: editing}} = socket) do
    socket = if editing, do: SystemLayer.form_closed(socket, form_id(editing)), else: socket
    assign(socket, editing: nil, form_error: nil, prefill: %{})
  end

  # A row added or saved is marked where it stands, and what its answer
  # says beyond that is said in the row: a connect refused, why; what the
  # save opened that the row held closed; the owner's warnings. A row
  # that connected with nothing more to say is marked and no more.
  defp done(socket, name, done, result) do
    warnings = if match?([_ | _], result[:warnings]), do: result.warnings, else: []
    socket = assign(socket, :made, name)

    case result do
      %{error: sentence} when is_binary(sentence) ->
        row_answer(
          socket,
          name,
          :refused,
          [with_widened("'#{name}' #{done} — #{sentence}", result) | warnings]
        )

      _connected ->
        line = with_widened("'#{name}' #{done} (#{result[:status] || "saved"}).", result)
        row_answer(socket, name, :said, [line | warnings])
    end
  end

  # A new press: what the last one answered in a row is no longer news.
  defp pressed(socket), do: assign(socket, answer: nil, made: nil)

  # What an act on a row answered is said in that row, where the press was
  # made: a refusal, or what was done. Of a row no longer listed it is a
  # notice, there being no row to say it in.
  defp row_refused(socket, name, words), do: row_answer(socket, name, :refused, [words])
  defp row_said(socket, name, lines), do: row_answer(socket, name, :said, lines)

  defp row_answer(socket, name, kind, lines) do
    if Enum.any?(socket.assigns.rows, &(&1[:name] == name)) do
      assign(socket, :answer, %{at: name, kind: kind, lines: lines})
    else
      put_flash(socket, if(kind == :refused, do: :error, else: :info), Enum.join(lines, " "))
    end
  end

  @doc """
  A save's line with what the save opened that its row held closed, as
  the owner answered it (an update's `widened`: every tool, every public
  host, no bound), said after it as a sentence of its own; the line as it
  is when it opened nothing. Used by this page's connection Edit and the
  Programs page's saves.
  """
  @spec with_widened(String.t(), map()) :: String.t()
  def with_widened(line, %{widened: [_ | _] = widened}) do
    line = String.trim_trailing(line)
    stop = if String.ends_with?(line, [".", "!", "?"]), do: "", else: "."
    line <> stop <> " Now: " <> Enum.join(widened, ", ") <> "."
  end

  def with_widened(line, _result), do: line

  # ————— reading —————

  # What the add form makes of what was typed: a connection at a URL, or
  # a program whose talk is mcp run from a command.
  defp added(target) do
    if String.match?(target, ~r{\Ahttps?://}i),
      do: {"connections.create", %{"url" => target}},
      else: {"programs.create", %{"talk" => "mcp", "command" => target}}
  end

  # Every connection and every program whose talk is mcp, by name, and
  # whether either list could not be read: the rows of a list that could
  # not be read are not shown, and the page says so.
  defp rows(socket_or_ctx) do
    {connections, connections_unread} =
      case call_tool(socket_or_ctx, "connections.list", %{}) do
        {:ok, %{connections: list}} -> {Enum.map(list, &Map.put(&1, :kind, :connection)), false}
        _unread -> {[], true}
      end

    {programs, programs_unread} =
      case call_tool(socket_or_ctx, "programs.list", %{}) do
        {:ok, %{programs: list}} ->
          {for(%{talk: "mcp"} = row <- list, do: Map.put(row, :kind, :program)), false}

        _unread ->
          {[], true}
      end

    {Enum.sort_by(connections ++ programs, & &1[:name]), connections_unread or programs_unread}
  end

  defp expand(socket, name) do
    socket
    |> assign(:expanded_name, name)
    |> edit_closed()
    |> assign(:detail, detail(socket, socket.assigns.rows, name))
  end

  # A row's details by its own kind's `get`; nil for a row not listed or
  # not read.
  defp detail(socket_or_ctx, rows, name) do
    tool =
      case Enum.find(rows, &(&1[:name] == name)) do
        %{kind: :connection} -> "connections.get"
        %{kind: :program} -> "programs.get"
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
    {rows, unread} = rows(socket)
    socket |> assign(rows: rows, unread: unread) |> open_row()
  end

  # The one check of the open row against the list shown, after every
  # read of the list: details read at another revision than the row's
  # listed one are read again, and an Edit opened at another epoch is
  # closed, saying the row changed, so nothing is saved over a change not
  # seen. A change to another row leaves both as they are. While the
  # page's own call runs, the Edit waits for its answer, which closes it;
  # a list that could not be read checks nothing.
  defp open_row(%{assigns: %{expanded_name: nil}} = socket), do: socket
  defp open_row(%{assigns: %{unread: true}} = socket), do: socket

  defp open_row(socket) do
    %{expanded_name: name, rows: rows, detail: detail} = socket.assigns
    listed = Enum.find(rows, &(&1[:name] == name))
    listed_epoch = listed[:epoch]

    socket =
      if revision(listed) == revision(detail),
        do: socket,
        else: assign(socket, :detail, detail(socket, rows, name))

    case socket.assigns do
      %{editing: %{name: ^name, epoch: epoch}, working: nil} when epoch != listed_epoch ->
        socket
        |> edit_closed()
        |> row_said(name, ["'#{name}' changed, so its Edit is closed."])

      _same_or_settling ->
        socket
    end
  end

  defp revision(nil), do: nil
  defp revision(row), do: {row[:id], row[:epoch]}

  # Whether a read holds a row at an earlier epoch than the same row (by
  # id) shown: every write raises a row's epoch.
  defp older?(read, shown) when is_list(read), do: Enum.any?(read, &older?(&1, shown))

  defp older?(%{id: id, epoch: epoch}, shown) when is_list(shown),
    do: Enum.any?(shown, &match?(%{id: ^id, epoch: later} when later > epoch, &1))

  defp older?(%{id: id, epoch: epoch}, %{id: id, epoch: shown}), do: epoch < shown
  defp older?(_read, _shown), do: false

  # What an Edit's save sends: the config, and the names of the headers
  # left at [set], each of which keeps its stored value.
  defp change(config, read, headers) do
    {kept, given} = Enum.split_with(headers, fn {_name, value} -> value == @kept end)

    if Map.put(config, "headers", Map.new(headers)) == read do
      {:error, {:form, :unchanged}}
    else
      config = config |> Map.put("headers", Map.new(given)) |> patch(read, ["tool_patterns"])
      {:ok, %{"config" => config, "keep_headers" => Enum.map(kept, &elem(&1, 0))}}
    end
  end

  # The headers an Edit's save holds, as `{name, value}`: the box's, or as
  # they were read where the submit carries no box.
  defp headers(%{"headers" => text}, _read), do: parse_headers(text)
  defp headers(_no_box, read), do: {:ok, Map.to_list(read["headers"] || %{})}

  # One `Name: value` per line; blank lines are skipped. A line that is
  # none is refused as the headers' own (`refused/2`), under that field,
  # and named by its number, never its content: a secret pasted without a
  # name may be all of it.
  defp parse_headers(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _number} -> String.trim(line) == "" end)
    |> Enum.reduce_while({:ok, []}, fn {line, number}, {:ok, headers} ->
      case line |> String.trim() |> String.split(":", parts: 2) do
        [name, value] when name != "" ->
          {:cont, {:ok, headers ++ [{String.trim(name), String.trim(value)}]}}

        _ ->
          words = "Each header line is Name: value, and line #{number} is not."
          {:halt, {:error, {:form, {"headers", words}}}}
      end
    end)
  end

  defp config(%{config: %{} = config}), do: config
  defp config(_detail), do: %{}

  defp trimmed(params, key), do: String.trim(params[key] || "")

  # ————— how an MCP server is reached —————

  @reach ~w(console tool_patterns timeout_ms)

  @doc """
  How an MCP server's tools are reached, from a form `reach_fields/1`
  drew for `read`, the stored config (`%{}` for a new one): `console`,
  true when it may be called from the command line; `tool_patterns`, the
  tool names or patterns it offers, one per line; `timeout_ms`, its
  request timeout. A field the submit does not carry, or left as
  `reach_prefill(read)` showed it, is `read`'s own, exactly (an empty
  filter stays empty, an absent one absent): a missing control never
  clears its setting. A changed one left empty is left out, which is the
  stored default: not callable, every tool, the default timeout. Used by this
  page's connection Edit and the Programs page's form for a program whose
  talk is mcp.
  """
  @spec reach(map(), map()) :: {:ok, map()} | {:error, {String.t(), String.t()}}
  def reach(params, read) do
    shown = reach_prefill(read)

    Enum.reduce_while(@reach, {:ok, %{}}, fn key, {:ok, reach} ->
      typed = lines(params[key])

      if not Map.has_key?(params, key) or typed == lines(shown[key]) do
        {:cont, {:ok, kept(reach, key, read)}}
      else
        case setting(key, typed) do
          {:ok, nil} -> {:cont, {:ok, reach}}
          {:ok, value} -> {:cont, {:ok, Map.put(reach, key, value)}}
          {:error, message} -> {:halt, {:error, {key, message}}}
        end
      end
    end)
  end

  @doc """
  A form's refusal as the form holds it: about one of the reach fields,
  `{field, words}`, drawn under that field (`reach_fields/1`); about no
  single field, the words, the form's own. A refusal the owner answered
  is about the field it names.
  """
  @spec refusal(String.t()) :: String.t() | {String.t(), String.t()}
  def refusal(words) do
    case Enum.find(@reach, &String.contains?(words, &1)) do
      nil -> words
      field -> {field, words}
    end
  end

  @doc "The words of a refusal about the reach field `field`, nil when it is about another."
  @spec refused(term(), String.t()) :: String.t() | nil
  def refused({field, words}, field), do: words
  def refused(_refusal, _field), do: nil

  @doc "The words of a refusal that is the form's own, nil when it stands under a field."
  @spec own_refusal(term()) :: String.t() | nil
  def own_refusal(words) when is_binary(words), do: words
  def own_refusal(_none_or_a_field), do: nil

  defp lines(text) do
    (text || "")
    |> String.split(~r/\R/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp kept(reach, key, read) do
    case Map.fetch(read, key) do
      {:ok, value} -> Map.put(reach, key, value)
      :error -> reach
    end
  end

  defp setting("console", typed), do: {:ok, if(typed == ["true"], do: true)}
  defp setting("tool_patterns", []), do: {:ok, nil}
  defp setting("tool_patterns", patterns), do: {:ok, patterns}
  defp setting("timeout_ms", []), do: {:ok, nil}

  defp setting("timeout_ms", typed) do
    case Integer.parse(Enum.join(typed)) do
      {ms, ""} when ms > 0 -> {:ok, ms}
      _other -> {:error, "Timeout is a whole number of milliseconds, or empty for the default."}
    end
  end

  @doc """
  An edit's config with each of `keys`, settings an update takes as a
  patch, as the update reads it against `read`, the config the edit was
  drawn from: one left as read is left out, so the update keeps what
  stands; one cleared is `nil`, the default the box said; one set is its
  value. Used by this page's connection Edit and the Programs page's.
  """
  @spec patch(map(), map(), [String.t()]) :: map()
  def patch(config, read, keys) do
    Enum.reduce(keys, config, fn key, config ->
      case {Map.get(config, key), Map.get(read, key)} do
        {same, same} -> Map.delete(config, key)
        {nil, _set} -> Map.put(config, key, nil)
        {_value, _read} -> config
      end
    end)
  end

  @doc "`config` with `reach/2`'s answer in place of its own reach."
  @spec with_reach(map(), map()) :: map()
  def with_reach(config, reach), do: config |> Map.drop(@reach) |> Map.merge(reach)

  @doc "A stored config's reach as `reach_fields/1` shows it."
  @spec reach_prefill(map()) :: map()
  def reach_prefill(config) do
    %{
      "console" => to_string(config["console"] == true),
      "tool_patterns" => Enum.join(config["tool_patterns"] || [], "\n"),
      "timeout_ms" => config["timeout_ms"] && Integer.to_string(config["timeout_ms"])
    }
  end

  attr :prefill, :map, required: true

  @doc """
  The form's fields for `reach/2`, a refusal about one of them under it
  (`refused`, as `refusal/1` holds it).
  """
  attr :refused, :any, default: nil

  def reach_fields(assigns) do
    ~H"""
    <div class="space-y-3" data-test="reach">
      <.tick_field
        label="Its tools may be called from the command line (cyfr call)"
        for="reach-console"
        refusal={refused(@refused, "console")}
      >
        <input type="hidden" name="console" value="false" />
        <input
          id="reach-console"
          type="checkbox"
          name="console"
          value="true"
          checked={@prefill["console"] == "true"}
          aria-describedby={refused(@refused, "console") && "reach-console-refusal"}
          class="mt-1 rounded border-border-default bg-surface-base"
        />
      </.tick_field>
      <.form_field
        label="Tools it offers (one name or pattern per line; empty, every tool)"
        for="reach-tool-patterns"
        refusal={refused(@refused, "tool_patterns")}
      >
        <textarea
          id="reach-tool-patterns"
          name="tool_patterns"
          rows="3"
          aria-describedby={
            if refused(@refused, "tool_patterns"),
              do: "reach-tool-patterns-refusal tool-patterns-rule",
              else: "tool-patterns-rule"
          }
          class="w-full rounded-lg bg-surface-base border border-border-default px-4 py-2 text-read text-text-primary placeholder:text-text-muted focus:border-border-focus focus:outline-none font-mono"
        >{@prefill["tool_patterns"]}</textarea>
        <p
          id="tool-patterns-rule"
          data-test="tool-patterns-rule"
          class="mt-1 text-note text-text-muted"
        >
          Each line is <code class="font-mono">*</code>, a tool's exact name, or a prefix that ends in <code class="font-mono">.*</code>, like <code class="font-mono">issues.*</code>. A
          <code class="font-mono">*</code> anywhere else is refused.
        </p>
      </.form_field>
      <.form_field
        label="Timeout (milliseconds; empty, the default)"
        for="reach-timeout"
        refusal={refused(@refused, "timeout_ms")}
      >
        <.input
          id="reach-timeout"
          name="timeout_ms"
          value={@prefill["timeout_ms"]}
          placeholder="30000"
          class="max-w-xs font-mono"
        />
      </.form_field>
    </div>
    """
  end

  # ————— the page —————

  @impl true
  def render(assigns) do
    ~H"""
    <div id="mcp-servers-page" class="space-y-6">
      <%!-- The page's one sentence stands under the header, not in it: it
           holds the way to where a server is switched on. --%>
      <.page_header title="MCP servers">
        <:actions>
          <%!-- One form at a time: with Add or a row's Edit open the header
               offers nothing, each having its own Cancel. --%>
          <.button :if={!@show_add and !@editing} phx-click="toggle_add" data-test="add-mcp-server">
            Add an MCP server
          </.button>
        </:actions>
      </.page_header>

      <p
        data-explain
        data-test="mcp-off-for-aqua"
        class="-mt-4 max-w-prose-line text-read text-text-secondary"
      >
        A server you add is off for Aqua until you switch it on, under <.link
          navigate={PrismWeb.Focus.path(@athanor_route, "/aqua/tools")}
          class="text-accent-primary hover:underline"
        >What Aqua may use</.link>, in Settings.
      </p>

      <p :if={@working} role="status" data-test="mcp-working" class="text-read text-text-secondary">
        {@working}
      </p>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />

      <.card :if={@show_add}>
        <form
          id="add-mcp-server"
          phx-change="fill_add"
          phx-submit="add"
          aria-describedby={@add_error && "mcp-add-refusal"}
          class="space-y-4"
          phx-mounted={Phoenix.LiveView.JS.focus_first()}
        >
          <.form_field
            label="Name"
            for="mcp-name"
            refusal={:name in @missing && "Give the server a name."}
          >
            <.input
              id="mcp-name"
              name="name"
              value={@add_prefill["name"]}
              placeholder="notion"
              class="max-w-xs font-mono"
            />
          </.form_field>
          <div>
            <.form_field
              label="URL or command"
              for="mcp-target"
              refusal={:target in @missing && "Give its address, or the command that runs it."}
            >
              <.input
                id="mcp-target"
                name="target"
                value={@add_prefill["target"]}
                placeholder="https://mcp.example.com/mcp, or npx -y @modelcontextprotocol/server-github"
                class="font-mono"
              />
            </.form_field>
            <p class="mt-1 max-w-prose-line text-note text-text-muted">
              An address that starts with <code>http://</code>
              or <code>https://</code>
              is a server elsewhere; its headers are set with Edit once it is added. Anything else is a command CYFR runs as a program, whose settings are on the Programs page.
            </p>
          </div>
          <.field_refusal :if={@add_error} id="mcp-add-refusal">{@add_error}</.field_refusal>
          <div class="flex flex-wrap items-center gap-2">
            <.button type="submit" busy={@working != nil} busy_label={@working}>Add</.button>
            <.button type="button" variant="ghost" phx-click="toggle_add" data-test="add-cancel">
              Cancel
            </.button>
          </div>
        </form>
      </.card>

      <.card>
        <div :if={@loading} class="py-8 text-center text-text-muted">Loading...</div>
        <p :if={!@loading && @unread} class="py-4 text-read text-text-secondary" data-test="unread">
          The MCP servers could not all be read. Try again shortly.
        </p>
        <div :if={!@loading && !@unread && @rows == []} class="py-8">
          <.empty_state message="No MCP servers yet" />
        </div>
        <div :if={!@loading && @rows != []}>
          <%!-- A table only while the page (its main, a size container)
               holds its four columns, never by the window's width: beside
               Aqua's docked panel a wide screen's page is narrow. Narrower,
               a row is a grid: its name and address over its state and
               tools, Settings beside them, and its Settings flow under it,
               so nothing scrolls sideways. --%>
          <table
            class="block w-full divide-y divide-border-default @2xl:table @2xl:min-w-full"
            id="mcp-servers"
          >
            <thead class="hidden @2xl:table-header-group">
              <tr>
                <th class="px-4 py-3 text-left text-note font-medium text-text-muted">MCP server</th>
                <th class="px-4 py-3 text-left text-note font-medium text-text-muted">State</th>
                <th class="px-4 py-3 text-left text-note font-medium text-text-muted">Tools</th>
                <th class="px-4 py-3"><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody class="block divide-y divide-border-default @2xl:table-row-group">
              <%= for row <- @rows do %>
                <tr
                  class={[
                    "grid grid-cols-[minmax(0,1fr)_auto] gap-x-3 py-2 @2xl:table-row @2xl:py-0",
                    made_class(@made == row[:name])
                  ]}
                  data-test="mcp-row"
                  data-name={row[:name]}
                  data-kind={row[:kind]}
                >
                  <td class="col-start-1 row-start-1 min-w-0 px-4 py-1 text-read @2xl:py-3">
                    <span class="font-medium text-text-primary break-words">{row[:name]}</span>
                    <span class="block text-note text-text-muted break-all" data-test="where">
                      {where(row)}
                    </span>
                  </td>
                  <td
                    class="col-start-1 row-start-2 inline-block px-4 py-1 text-read @2xl:table-cell @2xl:py-3"
                    data-test="status"
                  >
                    <.badge :if={row[:enabled] == false} color="gray">disabled</.badge>
                    <.badge :if={row[:enabled] != false} color={status_color(row[:status])}>
                      {row[:status] || "unknown"}
                    </.badge>
                  </td>
                  <td
                    class="col-start-1 row-start-3 px-4 pb-1 text-note text-text-secondary before:mr-1 before:text-text-muted before:content-['Tools'] @2xl:py-3 @2xl:text-read @2xl:before:content-none"
                    data-test="tool-count"
                  >
                    {row[:tool_count] || "—"}
                  </td>
                  <td class="col-start-2 row-span-3 row-start-1 self-center px-4 py-1 text-right @2xl:py-3">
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
                <%!-- What the last press on this row answered, under it. --%>
                <tr
                  :if={@answer && @answer.at == row[:name]}
                  class="block @2xl:table-row"
                  data-answer={row[:name]}
                >
                  <td colspan="4" class="block min-w-0 px-4 pb-3 @2xl:table-cell">
                    <.row_answer answer={@answer} />
                  </td>
                </tr>
                <tr
                  :if={@expanded_name == row[:name]}
                  class="block bg-surface-raised @2xl:table-row"
                  data-settings={row[:name]}
                >
                  <td colspan="4" class="block min-w-0 px-4 py-4 @2xl:table-cell">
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
      <div
        :for={warning <- (@detail && @detail[:warnings]) || []}
        class="text-read text-status-warning"
      >
        {warning}
      </div>
      <div :if={@detail && (@detail[:tools] || []) != []} class="space-y-2" data-test="tools">
        <h4 class="text-read font-medium text-text-secondary mb-2">
          Tools ({length(@detail[:tools] || [])})
        </h4>
        <div class="space-y-1">
          <div
            :for={tool <- @detail[:tools] || []}
            class="flex min-w-0 items-baseline gap-2 text-read px-2 py-1 rounded bg-surface-base/50"
          >
            <span class="max-w-full shrink-0 font-mono text-accent-primary wrap-anywhere">{tool[
              "name"
            ]}</span>
            <span class="text-text-muted text-note truncate">{tool["description"]}</span>
          </div>
        </div>
      </div>
      <p :if={@row[:kind] == :program} class="text-read text-text-secondary">
        A program CYFR runs from a command. Its command, folder, hosts and environment are set on the Programs page.
        <.link
          navigate={
            PrismWeb.Focus.path(@athanor_route, "/programs?name=" <> URI.encode_www_form(@row[:name]))
          }
          class="text-accent-primary hover:text-accent-primary"
          data-test="programs-link"
        >
          Open it on the Programs page
        </.link>
      </p>
      <form
        :if={@row[:kind] == :connection && @editing && @editing.name == @row[:name]}
        id={form_id(@editing)}
        phx-change="fill_edit"
        phx-submit="save_connection"
        aria-describedby={own_refusal(@form_error) && "mcp-edit-refusal"}
        class="space-y-4"
      >
        <p class="text-read text-text-secondary" data-test="editing">
          Replace the address and headers of <span class="font-mono">{@editing.name}</span>. A header shown as
          <code class="text-text-secondary">[set]</code>
          keeps its stored value unless you type a new one.
        </p>
        <.form_field label="Address" for="edit-connection-url">
          <.input
            id="edit-connection-url"
            name="url"
            required
            value={@prefill["url"]}
            class="font-mono"
          />
        </.form_field>
        <.form_field
          label="Headers (Name: value per line)"
          for="edit-connection-headers"
          refusal={refused(@form_error, "headers")}
        >
          <%!-- Another row's edit is another box, drawn afresh. --%>
          <div id={"edit-connection-headers-#{@editing.id}-#{@editing.epoch}"} phx-update="ignore">
            <.secret_field
              id="edit-connection-headers"
              field="headers"
              as="lines"
              shown={@prefill["headers"]}
              rows="4"
              class="font-mono"
            />
          </div>
          <p class="text-note text-text-muted mt-1">
            A value may be <code class="text-text-muted">vault:ENTRY</code>
            or <code class="text-text-muted">Bearer vault:ENTRY</code>, a single-field entry
            whose destination covers this address (create one on the Vault page).
          </p>
        </.form_field>
        <.reach_fields prefill={@prefill} refused={@form_error} />
        <.field_refusal :if={own_refusal(@form_error)} id="mcp-edit-refusal">
          {own_refusal(@form_error)}
        </.field_refusal>
        <div class="flex flex-wrap items-center gap-2">
          <.button type="submit" disabled={@working != nil}>Save</.button>
          <.button type="button" variant="ghost" phx-click="cancel_edit" data-test="edit-cancel">
            Cancel
          </.button>
        </div>
      </form>
      <div
        :if={@row[:kind] == :connection}
        class="flex flex-wrap gap-2 pt-2 border-t border-border-default"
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
          phx-value-id={@row[:id]}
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
