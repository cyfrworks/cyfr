# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ProgramsLive do
  @moduledoc """
  The athanor's programs and tool servers — the rows of the `mcp_servers`
  tool, which keeps its name (the page says Programs). A row is one of two
  kinds:

    * `http` — a tool server elsewhere, reached at its URL;
    * `program` — a program the backends service runs, one command and
      one environment, marked `mcp` (CYFR speaks MCP to it and offers its
      tools, named `<row>:<tool>`) or `driven` (a person or a brain runs
      it, such as a coding harness).

  A program's home is `scratch`, made for each process and scrubbed when
  it ends, or `kept`: the row's own folder, which survives its sessions
  and is removed with the row. A row may set a kept home's disk bound;
  no row sets a memory bound. A program's hosts are its network list: the
  only hosts it reaches beside the deployment's private hosts, exact names
  resolved each time it starts, which the program forms set and an
  expanded program row changes (`mcp_servers.update` with the row's config and the
  new list); none named, every public host.

  A row says the program, who uses it, its state and its memory, with
  its next step's button where it has one, **Open terminal** and
  **Settings**, which opens its panel: what its details say, its fields
  and the changes it offers. Each row's memory is what the read below
  names of it, on every machine together.

  **Memory in use now**, below the list, is what of the person's holds
  memory on each machine (`Opus.memory/2`, `:mine`), read at mount and
  again every poll (`Prima.LocusPool.poll_ms/0`): each program by its name with
  the Disable its row has and a line for each of its sessions, oldest
  first, with the second it started, Show and Close; a run and a build by
  kind with no control, everyone else's use as one sum, and how fresh the
  count is (`PrismWeb.MemoryWords`); programs by name, then the kinds, so
  a line never moves when a size changes. CYFR counts a program's
  terminals in the athanor as one size, never each session, and the
  sessions listed are this person's own: so no session's line carries a
  size, and the program's line says which part of it its terminals are,
  and that Close does not end the rest. Disable asks first, in the
  browser, whenever anything of the program runs as far as the page
  knows: the read names it as holding memory, or a session of it is
  listed. Its question covers the whole program and counts nothing, and
  speaks of terminals only where one of the program is listed or counted.
  A closed terminal's line goes at once and its size at the next count.
  Until
  the first read answers it says nothing of them; a read that fails says the memory cannot be
  read, never that nothing of theirs uses it.

  **Add a program** lists each program brain CYFR ships
  (`Opus.Programs.Definition.brains/0`) that no row has the name of yet,
  each with **Set up**: the window that installs it, signs it in and checks
  that it answers (`PrismWeb.SetUpComponent`, as on the Aqua page), its
  row made from its definition once the person confirms it. Under
  Something else, a program of the person's own opens the program form,
  its mark chosen, and an MCP server opens the server form (its config as
  JSON). **Edit** in a program's Settings replaces its whole definition
  (`mcp_servers.update` at the epoch it was read at) in the program form;
  its folder is kept. **Edit** on a tool server elsewhere opens its
  address and its headers, one `Name: value` per line: a header whose
  stored value is a literal shows as `[set]`, which `mcp_servers.get`
  answers in its place, and a line left at `[set]` keeps that value
  (`keep_headers`), so no stored value reaches the page. A kept row offers
  **Reset folder**, which empties it under the same uid
  (`mcp_servers.reset_home`). A program's folder is its own and is never
  shared.

  Every program row offers **Open terminal**: its command runs on a
  terminal (`mcp_servers.open`), followed in its Settings' **Open** by the
  words the person types, a session
  the server owns for the person (`Opus.Programs.start/3`), and the page
  shows it at `?terminal=<session>` in a frame of CYFR's own
  (`PrismWeb.TerminalComponent`). The page attaches to the session when
  the frame's hook stands, and detaches when it shows another or goes:
  a reload or a second tab attaches to the same running screen, and
  leaving ends nothing. An expanded row lists its running sessions, each
  to show again or close, kept current from the person's own
  `Cyfr.Bus.programs/2` topic. Show's address ends in `#terminal`, the
  element the frame stands in, so the browser moves to it, and the frame's
  heading carries the second the session started in its line's own words
  (`PrismWeb.TerminalComponent.opened/1`). No address starts, closes or changes
  anything: `?terminal=` only attaches to one of the person's own running
  sessions, and `&from=aqua` adds the way back to the Aqua page's "What
  Aqua may use", which sent the person here to add a browser.

  Adding a program, every edit that changes its definition and removing
  one are each confirmed by the person (`program_definition`): the system
  layer shows the whole definition, and the page repeats the change once
  it is confirmed (`system_layer_repeat/4`). A removal's confirmation says that
  its folder goes with it and which grants that use it will ask again.

  An expanded row's details are read again after it is enabled or
  disabled, and when the list says it is disabled, so a disabled program
  reads as stopped there. The list's own status says `disabled` for a
  disabled row, which offers no Open; for a program CYFR is ready to call
  it says `running` while Memory in use now names that program on a
  machine, and `starts when used` otherwise, so the list and the panel say
  one thing from one read. Before the read answers, when it fails, and
  for what a service that has not answered runs, it is `starts when used`.
  A program a person drives has no other status: it says `running` by the
  same rule and a dash otherwise. An expanded row's own line says the
  list's word, never what its details said when they were read, with the
  program's crashes as of that read. Below the medium width a row shows
  its name and kind, its state, its buttons, and on a third line who uses
  it and its memory, each named.

  A brain's row (`mcp_servers.list`'s `brain`, `Opus.Brain.brain_row?/1`)
  says its program's state in the words the Aqua page gives it
  (`PrismWeb.SetUpComponent.state_words/2`) from what is known of it
  (`Aqua.known_program/2`), never asking it: Ready only once its account
  answer said signed in, and Not checked while nothing at all is known,
  since the page claims no install it has not heard of. Its button is
  its next step, which opens Set up on it. Used by names the crew members
  whose `"program"` is the row's name (the `aqua` tool's list) and the one
  Aqua runs on. Opening the page asks no program anything, and a step of
  Set up, or its terminal's end, reads the list again. Its Settings show
  its Version, `—` while nothing is known, and **Update**, which runs the
  program's own updater (`mcp_servers.upgrade` with the row's id and
  epoch as the page read them, so a row replaced or changed since runs
  nothing): the row says `Updating…` and offers nothing else until the
  answer, then one line, `Already the newest: <version>`, `Updated from
  <before> to <after>`, or the refusal's own words, the updater's among
  them. The line stays on that row until the page is opened again or the
  row's next Update answers; an answer that did not come claims no
  outcome, and the version shown stays the one known. After **Reset
  folder** nothing is known of the program.

  `?add=browser` and `?add=browser-apart` open the program form for Aqua's
  two browsers. `?name=` (the `ui.mcp_server.focus` intent) opens one
  row's Settings.

  A definition the catalog refuses says why in its form. A server saved
  whose connect is refused, and a Test whose connect is refused, say why
  in the flash, and a definition saved with warnings shows them.

  Adding, replacing or removing a row, and a row's Enable, Disable, Test,
  Refresh, Restart, hosts, Update and Reset folder, call off the page's process
  (`call/5`): a connect waits up to a
  minute, and the browser gives up on an event it waits on for 30
  seconds. The page says what it is doing until the answer comes, takes
  no other of these meanwhile, and the call runs to its end if the person
  leaves (`PrismWeb.Ops.run_to_end/2`), holding a ticket of its CYFR's
  opening throughout: a CYFR that is closing refuses it before anything
  runs, and the page says so. A program's Close waits off the
  page's process too, until its place is back or the close is unanswered.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  @behaviour PrismWeb.TerminalComponent
  on_mount PrismWeb.TerminalComponent

  alias PrismWeb.{MemoryWords, SetUpComponent, SystemLayer, TerminalComponent}

  @mib 1_048_576

  @placeholder_config Jason.encode!(
                        %{
                          "url" => "https://mcp.example.com/mcp",
                          "headers" => %{"Authorization" => "Bearer vault:my-connection"}
                        },
                        pretty: true
                      )

  @placeholder_env "GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token"

  @forms ~w(add config program)

  # The events that call off the page's process, one at a time. While one
  # runs, every control that sends one is drawn disabled, so a press is
  # never dropped unseen.
  @calls ~w(add_server add_program save_server delete toggle_enabled test refresh restart reset_home upgrade set_hosts open set_up)

  # What a tool server's Edit shows for a header whose stored value is a
  # literal: `mcp_servers.get` never answers it, and saving the line as it
  # stands keeps the stored value (`keep_headers`).
  @kept "[set]"

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe once, at mount — handle_params re-fires on every patch,
    # and PubSub's :duplicate registry would deliver every message twice.
    if connected?(socket) do
      ctx = socket.assigns[:context]
      actor = Sanctum.Context.actor(ctx)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.mcp_servers(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.programs(actor, ctx.user_id))
      send(self(), :memory)
    end

    socket =
      socket
      |> assign(:page_title, "Programs")
      |> assign(:active_nav, "programs")
      |> assign(:servers, [])
      |> assign(:show_add, nil)
      |> assign(:loading, true)
      |> assign(:expanded_name, nil)
      |> assign(:detail, nil)
      |> assign(:form_error, nil)
      |> assign(:prefill, %{})
      # Which of Aqua's browsers the open form adds, prefilled with its
      # definition (`:person` or `:apart`); false for none.
      |> assign(:adding_browser, false)
      # The row whose definition an open form replaces: %{name, epoch,
      # config}, its config as `mcp_servers.get` answered it.
      |> assign(:editing, nil)
      # The person's running sessions (`Opus.Programs.running/1`).
      |> assign(:running, [])
      # What of the person's holds memory now, by machine, and the
      # endpoints that have not answered (`Opus.memory/2`); `:unread`
      # until the first read answers, `:unreadable` when the last failed.
      |> assign(:memory, :unread)
      # Whether a terminal this page opens adds the way back to Aqua.
      |> assign(:from_aqua, false)
      # What the page is doing until a call's answer comes; nil when idle.
      |> assign(:working, nil)
      # The row an Update or a Reset folder runs on, `{:upgrade | :reset_home,
      # name}`, which offers nothing else meanwhile; nil when none runs.
      |> assign(:acting, nil)
      # Each row's last Update line, by the row's id, until the page is
      # opened again.
      |> assign(:lines, %{})
      # The program brain Set up shows (`PrismWeb.SetUpComponent`), the
      # step it opens on, and why its own terminal did not open.
      |> assign(:set_up, nil)
      |> assign(:set_up_start, nil)
      |> assign(:terminal_refused, nil)

    {:ok, socket}
  end

  @impl true
  def handle_event(event, _params, %{assigns: %{working: working}} = socket)
      when event in @calls and is_binary(working),
      do: {:noreply, socket}

  # Add a program opens its list and closes with what it opened; a form
  # under it opens there, and closes back to the list.
  def handle_event("toggle_add", %{"form" => form}, socket) when form in @forms do
    show =
      cond do
        form == "add" and socket.assigns.show_add in @forms and !socket.assigns.editing -> nil
        socket.assigns.show_add == form -> "add"
        true -> form
      end

    {:noreply,
     socket
     |> assign(:show_add, show)
     |> assign(:form_error, nil)
     |> assign(:prefill, %{})
     |> assign(:adding_browser, false)
     |> assign(:editing, nil)}
  end

  # A program brain's Set up: the window on its steps, or on its sign-in
  # started, or its check.
  def handle_event("set_up", %{"program" => name} = params, socket) when is_binary(name) do
    case Opus.Programs.Definition.brain(name) do
      nil ->
        {:noreply, socket}

      _brain ->
        start =
          case params["start"] do
            "sign_in" -> :sign_in
            "check" -> :check
            _none -> nil
          end

        {:noreply, assign(socket, set_up: name, set_up_start: start, terminal_refused: nil)}
    end
  end

  # What the person has typed and chosen in the program form, kept so
  # every later render draws the form as they left it.
  def handle_event("fill_program", params, socket) do
    typed =
      params
      |> Map.take(~w(name command mark home disk_mib env))
      |> Map.put("hosts", host_list(params))

    {:noreply, assign(socket, :prefill, Map.merge(socket.assigns.prefill, typed))}
  end

  # The whole definition of an expanded row, in the form that holds it:
  # the program form for a program, the server form for a tool server.
  def handle_event("edit", %{"name" => name}, socket) do
    case socket.assigns.detail do
      %{name: ^name, epoch: epoch} = detail ->
        read = definition(detail)
        {form, prefill} = edit_prefill(read)

        {:noreply,
         socket
         |> assign(:show_add, form)
         |> assign(:form_error, nil)
         |> assign(:adding_browser, false)
         |> assign(:editing, %{name: name, epoch: epoch, config: read})
         |> assign(:prefill, Map.put(prefill, "name", name))}

      _not_read ->
        {:noreply, put_flash(socket, :error, "Open the row first, then edit it.")}
    end
  end

  # A tool server's whole definition: its address and its headers, one
  # `Name: value` per line, a line left at [set] keeping its stored value.
  # Every member the form does not show is kept as it was read.
  def handle_event("save_server", %{"url" => url, "headers" => text}, socket) do
    %{name: name, config: read} = socket.assigns.editing

    case parse_headers(text) do
      {:ok, headers} ->
        {kept, given} = Enum.split_with(headers, fn {_name, value} -> value == @kept end)

        config =
          read
          |> Map.merge(%{"url" => String.trim(url), "headers" => Map.new(given)})

        if Map.put(config, "headers", Map.new(headers)) == read,
          do: {:noreply, unchanged(socket, name)},
          else: {:noreply, update_server(socket, name, config, Enum.map(kept, &elem(&1, 0)))}

      {:error, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  def handle_event("add_server", %{"config" => config_json} = params, socket) do
    name = form_name(socket, params)

    with {:name, true} <- {:name, name != ""},
         {:json, {:ok, %{} = config}} <- {:json, Jason.decode(config_json)} do
      save(socket, name, config)
    else
      {:name, _} ->
        {:noreply, assign(socket, :form_error, "Name is required.")}

      {:json, {:error, %Jason.DecodeError{} = err}} ->
        {:noreply, assign(socket, :form_error, "Invalid JSON: #{Exception.message(err)}")}

      {:json, _} ->
        {:noreply, assign(socket, :form_error, "Config must be a JSON object.")}
    end
  end

  def handle_event("add_program", params, socket) do
    name = form_name(socket, params)

    with {:filled, true} <- {:filled, name != "" and trimmed(params, "command") != ""},
         {:ok, program} <- program_config(params) do
      config =
        socket.assigns.editing
        |> edited_base()
        |> Map.merge(program)
        |> Map.merge(%{"transport" => "program", "command" => trimmed(params, "command")})

      save(socket, name, config)
    else
      {:filled, false} ->
        {:noreply, assign(socket, :form_error, "Name and command are required.")}

      {:error, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  # A program's removal is confirmed first (its folder goes with it); a
  # tool server's is asked on the card.
  def handle_event("ask_delete", %{"name" => name}, socket) do
    {:noreply,
     SystemLayer.ask(socket, %{
       title: "Delete the tool server #{name}?",
       sentence: delete_sentence(socket.assigns.detail),
       label: "Delete tool server",
       event: "delete",
       params: %{"name" => name}
     })}
  end

  def handle_event("delete", %{"name" => name}, socket) do
    args = %{"name" => name}

    {:noreply,
     call(socket, working({:delete, name}), {:delete, name}, "mcp_servers/delete", args)}
  end

  # A disable that ends what runs in it is asked first; any other toggle
  # is made at once.
  def handle_event("ask_toggle_enabled", %{"name" => name, "enabled" => "true"} = params, socket) do
    case disable_question(socket.assigns.memory, socket.assigns.running, name) do
      nil ->
        handle_event("toggle_enabled", params, socket)

      sentence ->
        {:noreply,
         SystemLayer.ask(socket, %{
           title: "Disable #{name}?",
           sentence: sentence,
           label: "Disable",
           event: "toggle_enabled",
           params: %{"name" => name, "enabled" => "true"}
         })}
    end
  end

  def handle_event("ask_toggle_enabled", params, socket),
    do: handle_event("toggle_enabled", params, socket)

  # Enabling starts nothing here, but the details read after it may: a
  # `get` of an enabled row connects it, so the call runs off the page.
  def handle_event("toggle_enabled", %{"name" => name, "enabled" => enabled}, socket) do
    {action, working} =
      if enabled == "true",
        do: {"disable", "Disabling #{name}…"},
        else: {"enable", "Enabling #{name}…"}

    {:noreply, call(socket, working, {:toggle, name}, "mcp_servers/#{action}", %{"name" => name})}
  end

  def handle_event("test", %{"name" => name}, socket),
    do:
      {:noreply,
       call(socket, "Testing #{name}…", {:test, name}, "mcp_servers/test", %{"name" => name})}

  def handle_event("refresh", %{"name" => name}, socket) do
    {:noreply,
     call(socket, "Refreshing #{name}…", {:refresh, name}, "mcp_servers/refresh", %{
       "name" => name
     })}
  end

  def handle_event("restart", %{"name" => name}, socket) do
    {:noreply,
     call(socket, "Restarting #{name}…", {:restart, name}, "mcp_servers/restart", %{
       "name" => name
     })}
  end

  def handle_event("toggle_expand", %{"name" => name}, socket) do
    if socket.assigns.expanded_name == name do
      {:noreply, socket |> assign(:expanded_name, nil) |> assign(:detail, nil)}
    else
      {:noreply, expand_server(socket, name)}
    end
  end

  # The row's command on a terminal, followed by the words the person typed.
  def handle_event("open", %{"name" => name} = params, socket) do
    case words(params["terminal_args"] || "") do
      {:ok, args} -> {:noreply, open_program(socket, name, args)}
      :error -> {:noreply, put_flash(socket, :error, "The words after the command do not read.")}
    end
  end

  def handle_event("show_terminal", %{"session" => session}, socket),
    do: {:noreply, push_patch(socket, to: terminal_path(socket, session) <> "#terminal")}

  def handle_event("ask_reset_home", %{"name" => name}, socket) do
    {:noreply,
     SystemLayer.ask(socket, %{
       title: "Empty #{name}'s folder?",
       sentence: "Its sign-in and everything it kept there are removed.",
       label: "Empty folder",
       event: "reset_home",
       params: %{"name" => name}
     })}
  end

  def handle_event("reset_home", %{"name" => name}, socket) do
    {:noreply,
     socket
     |> assign(:acting, {:reset_home, name})
     |> call("Emptying the folder…", :reset_home, "mcp_servers/reset_home", %{"name" => name})}
  end

  # The program's own updater, for the row as the page read it: its id and
  # epoch go with the press, and a row replaced or changed since runs
  # nothing.
  def handle_event("upgrade", %{"name" => name, "id" => id, "epoch" => epoch}, socket) do
    case Integer.parse(epoch) do
      {epoch, ""} ->
        args = %{"name" => name, "id" => id, "epoch" => epoch}

        {:noreply,
         socket
         |> assign(:acting, {:upgrade, name})
         |> call("Updating #{name}…", {:upgrade, id}, "mcp_servers/upgrade", args)}

      _unread ->
        {:noreply, socket}
    end
  end

  # A program's network list changes with the rest of its config as it is
  # stored, since an update replaces the config whole, at the epoch the
  # row was read at.
  def handle_event("set_hosts", %{"name" => name} = params, socket) do
    detail = socket.assigns.detail

    config =
      detail
      |> config()
      |> Map.delete("hosts")
      |> put_present("hosts", host_list(params))

    args = %{"name" => name, "epoch" => detail && detail[:epoch], "config" => config}

    {:noreply,
     call(socket, working({:set_hosts, name}), {:set_hosts, name}, "mcp_servers/update", args)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Paint the frame first — refresh_servers probes every server.
    if connected?(socket) do
      send(self(), :load)

      # `ui.mcp_server.focus` navigates here with `?name=`, the agent's half
      # of the act a person performs by clicking the row. Deferred behind
      # `:load` for the same reason as the list itself.
      case params["name"] do
        name when is_binary(name) and name != "" -> send(self(), {:focus, name})
        _ -> :ok
      end

      case params do
        %{"add" => "browser"} ->
          send(self(), {:add_browser, :person})

        %{"add" => "browser-apart"} ->
          send(self(), {:add_browser, :apart})

        _ ->
          :ok
      end
    end

    socket = assign(socket, :from_aqua, params["from"] == "aqua")

    socket =
      case params do
        %{"terminal" => session} when session != "" ->
          show_terminal(socket, session)

        _none ->
          TerminalComponent.detach(socket)
      end

    {:noreply, socket |> load_running()}
  end

  @impl true
  def handle_info(:load, socket) do
    {:noreply, socket |> refresh_servers() |> assign(:loading, false)}
  end

  def handle_info({:focus, name}, socket) do
    if socket.assigns.expanded_name == name,
      do: {:noreply, socket},
      else: {:noreply, expand_server(socket, name)}
  end

  def handle_info({:add_browser, chrome}, socket),
    do: {:noreply, prefill_browser(socket, chrome)}

  # The person's running sessions moved, here or on another surface.
  def handle_info(%Cyfr.Bus.Program{}, socket), do: {:noreply, load_running(socket)}

  # What holds memory is read again as often as CYFR asks for it.
  def handle_info(:memory, socket) do
    Process.send_after(self(), :memory, Prima.LocusPool.poll_ms())

    case Opus.memory(socket.assigns.context, :mine) do
      {:ok, %{machines: machines, unanswered: unanswered}} ->
        {:noreply, assign(socket, :memory, %{machines: machines, unanswered: unanswered})}

      {:error, _unread} ->
        {:noreply, assign(socket, :memory, :unreadable)}
    end
  end

  # A row expanded here and disabled elsewhere has its details read again:
  # a disabled row's `get` starts nothing, so it is read in place.
  def handle_info(%Cyfr.Bus.McpServers{}, socket) do
    socket = refresh_servers(socket)
    name = socket.assigns.expanded_name

    case Enum.find(socket.assigns.servers, &(&1[:name] == name)) do
      %{enabled: false} -> {:noreply, expand_server(socket, name)}
      _other -> {:noreply, socket}
    end
  end

  # What Set up asks of the page (`PrismWeb.SetUpComponent`): the
  # program's row made, which the person confirms; the list read again
  # once a step moved the program or its sign-in finished; its own
  # terminal opened in the window, or given up; the window closed, its
  # terminal given up with it.
  def handle_info({:set_up, :create, name}, socket),
    do: {:noreply, socket |> SetUpComponent.create(name) |> created()}

  def handle_info({:set_up, moved, _name}, socket) when moved in [:moved, :signed_in],
    do: {:noreply, refresh_servers(socket)}

  def handle_info({:set_up, :terminal, name}, socket),
    do: {:noreply, socket |> assign(:terminal_refused, nil) |> set_up_terminal(name)}

  def handle_info({:set_up, :detach}, socket), do: {:noreply, set_up_detached(socket)}

  def handle_info({:set_up, :close}, socket) do
    {:noreply,
     socket
     |> assign(set_up: nil, set_up_start: nil, terminal_refused: nil)
     |> set_up_detached()}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  @impl true
  def handle_async(:call, {:ok, {tag, call, outcome}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        assign(socket, working: nil, acting: nil),
        tag,
        &{:noreply, called(&1, call, outcome)}
      )

  # Only the node's shutdown stops a call (`run_to_end/2`).
  def handle_async(:call, {:exit, _reason}, socket), do: {:noreply, socket}

  # ————— a row's call —————

  # The call, off the event and run to its end, then the list read again,
  # and the row it names read again when it is the one expanded. A change
  # a program's definition confirms carries the ask the page holds for it
  # (`PrismWeb.SystemLayer.repeating/2`), and its answer is the layer's to
  # settle (`settle/3`).
  defp call(socket, working, answer, tool, args) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    expand = expanded_after(answer)
    repeat = if confirmed?(answer), do: SystemLayer.repeating(socket, answer), else: []

    socket
    |> assign(:working, working)
    |> start_async(
      :call,
      fn ->
        outcome =
          run_to_end(ctx.instance, fn ->
            result = call_tool(ctx, tool, args, repeat)
            {result, servers(ctx), expand && detail(ctx, expand)}
          end)

        {tag, {answer, tool, args}, outcome}
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  # The changes a program's definition may need confirmed.
  defp confirmed?({kind, _name}) when kind in [:create, :update, :set_hosts, :delete], do: true
  defp confirmed?(_answer), do: false

  # What the page says while a change's call runs.
  defp working({:create, name}), do: "Adding #{name}…"
  defp working({:open, name}), do: "Opening #{name}…"
  defp working({:update, name}), do: "Saving #{name}…"
  defp working({:set_hosts, name}), do: "Saving #{name}'s hosts…"
  defp working({:delete, name}), do: "Removing #{name}…"

  # The person confirmed a change the page asked for: it is made again,
  # once, naming the confirmation.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:set_up_create, _name} = tag, tool, args, socket),
    do: {:noreply, socket |> SetUpComponent.create(tag, tool, args) |> created()}

  def system_layer_repeat(answer, tool, args, socket),
    do: {:noreply, call(socket, working(answer), answer, tool, args)}

  # The row Set up added stands: the list shows it.
  defp created({:made, socket}), do: refresh_servers(socket)
  defp created({:not_made, socket}), do: socket

  defp expanded_after({kind, name}) when kind in [:restart, :set_hosts, :toggle, :update],
    do: name

  defp expanded_after(_answer), do: nil

  defp called(socket, call, {:error, _crashed} = result), do: settle(socket, call, result)

  defp called(socket, {answer, _tool, _args} = call, {result, servers, detail}) do
    socket = assign(socket, :servers, servers)

    socket =
      case expanded_after(answer) do
        name when is_binary(name) and is_map(detail) -> expanded(socket, name, detail)
        _none -> socket
      end

    settle(socket, call, result)
  end

  # A change that may need confirming is the system layer's to settle: it
  # shows the confirmation the change asked for, and the page answers
  # once it was made or refused.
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

  defp answered(socket, {:restart, name}, {:ok, result}),
    do: put_flash(socket, :info, "Restarted #{name}: #{result[:status] || "unknown"}")

  defp answered(socket, {:restart, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Restart failed: #{error_message(reason)}")

  defp answered(socket, :reset_home, {:ok, _}),
    do: put_flash(socket, :info, "The folder is empty again.")

  defp answered(socket, :reset_home, {:error, reason}),
    do: put_flash(socket, :error, "Reset failed: #{error_message(reason)}")

  # An Update's one line, on its own row.
  defp answered(socket, {:upgrade, id}, {:ok, %{before: nil, after: later}}),
    do: update_line(socket, id, "Installed #{later}")

  defp answered(socket, {:upgrade, id}, {:ok, %{before: same, after: same}}),
    do: update_line(socket, id, "Already the newest: #{same}")

  defp answered(socket, {:upgrade, id}, {:ok, %{before: before, after: later}}),
    do: update_line(socket, id, "Updated from #{before} to #{later}")

  defp answered(socket, {:upgrade, id}, {:error, reason}),
    do: update_line(socket, id, error_message(reason))

  defp answered(socket, {:set_hosts, _name}, {:ok, _}),
    do: put_flash(socket, :info, "The program's hosts are saved; its next start resolves them.")

  defp answered(socket, {:set_hosts, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Saving the hosts failed: #{error_message(reason)}")

  defp answered(socket, {:toggle, _name}, {:ok, _}), do: socket

  defp answered(socket, {:delete, name}, {:ok, _}) do
    expanded_name =
      if socket.assigns.expanded_name == name, do: nil, else: socket.assigns.expanded_name

    socket
    |> assign(:expanded_name, expanded_name)
    |> assign(:detail, if(expanded_name == nil, do: nil, else: socket.assigns.detail))
    |> put_flash(:info, "'#{name}' removed.")
  end

  defp answered(socket, {:delete, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Failed to remove: #{error_message(reason)}")

  defp answered(socket, {:toggle, _name}, {:error, reason}),
    do: put_flash(socket, :error, "Failed: #{error_message(reason)}")

  defp answered(socket, {:update, name}, {:ok, result}) do
    socket
    |> assign(:show_add, nil)
    |> assign(:form_error, nil)
    |> assign(:prefill, %{})
    |> assign(:editing, nil)
    |> saved_flash(name, result)
    |> warnings_flash(result)
  end

  defp answered(socket, {:update, _name}, {:error, reason}),
    do: assign(socket, :form_error, "Failed to save: #{error_message(reason)}")

  defp answered(socket, {:create, name}, {:ok, result}) do
    socket
    |> assign(:show_add, nil)
    |> assign(:form_error, nil)
    |> assign(:prefill, %{})
    |> added_flash(name, result)
    |> warnings_flash(result)
  end

  defp answered(socket, {:open, _name}, {:ok, %{session: session}}),
    do: push_patch(socket, to: terminal_path(socket, session))

  defp answered(socket, {:set_up_terminal, name}, result), do: set_up_opened(socket, name, result)

  defp answered(socket, {:open, name}, {:error, reason}),
    do: put_flash(socket, :error, "Failed to open #{name}: #{error_message(reason)}")

  defp answered(socket, _adding, {:error, reason}),
    do: assign(socket, :form_error, "Failed to add: #{error_message(reason)}")

  defp update_line(socket, id, line),
    do: assign(socket, :lines, Map.put(socket.assigns.lines, id, line))

  # ————— defining a row —————

  # A new row, or the whole definition of the row the form edits; a
  # definition the form leaves as it was read is not written at all.
  defp save(%{assigns: %{editing: %{name: name, config: config}}} = socket, name, config),
    do: {:noreply, unchanged(socket, name)}

  defp save(%{assigns: %{editing: %{name: name, epoch: epoch}}} = socket, name, config) do
    args = %{"name" => name, "epoch" => epoch, "config" => config}

    {:noreply,
     call(socket, working({:update, name}), {:update, name}, "mcp_servers/update", args)}
  end

  defp save(socket, name, config) do
    args = %{"name" => name, "config" => config}

    {:noreply,
     call(socket, working({:create, name}), {:create, name}, "mcp_servers/create", args)}
  end

  defp unchanged(socket, name) do
    socket
    |> assign(:show_add, nil)
    |> assign(:editing, nil)
    |> assign(:prefill, %{})
    |> put_flash(:info, "Nothing changed in '#{name}'.")
  end

  defp update_server(socket, name, config, kept) do
    %{epoch: epoch} = socket.assigns.editing
    args = %{"name" => name, "epoch" => epoch, "config" => config, "keep_headers" => kept}
    call(socket, working({:update, name}), {:update, name}, "mcp_servers/update", args)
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

  # What an edit keeps of the definition it replaces: every member the
  # program form does not show (the timeout, the tool patterns, console
  # reach), exactly as read. The members it shows are its own, a blank one
  # clearing its member.
  @shown ~w(command env mark home home_max_bytes hosts)

  defp edited_base(%{config: config}), do: Map.drop(config, @shown)
  defp edited_base(nil), do: %{}

  # An edit keeps the row's name: an update names the row it replaces.
  defp form_name(%{assigns: %{editing: %{name: name}}}, _params), do: name
  defp form_name(_socket, params), do: trimmed(params, "name")

  # A row's whole definition as an update takes it: its config, and a tool
  # server's address, which the row holds beside it.
  defp definition(%{transport: "http", url: url} = detail),
    do: Map.put(config(detail), "url", url)

  defp definition(detail), do: config(detail)

  # The form an edit opens and what it holds: a tool server's own form,
  # or the program form.
  defp edit_prefill(%{"transport" => "http"} = config) do
    {"server",
     %{
       "url" => config["url"],
       "headers" =>
         Enum.map_join(Enum.sort(config["headers"] || %{}), "\n", fn {k, v} -> "#{k}: #{v}" end)
     }}
  end

  defp edit_prefill(config) do
    {"program",
     %{
       "command" => config["command"],
       "env" =>
         Enum.map_join(Enum.sort(config["env"] || %{}), "\n", fn {k, v} -> "#{k}=#{v}" end),
       "mark" => config["mark"],
       "home" => config["home"],
       "disk_mib" => mib_text(config["home_max_bytes"]),
       "hosts" => config["hosts"]
     }}
  end

  # A bound as its field shows it: whole MiB, or its exact bytes, so a
  # save leaves it as it was.
  defp mib_text(bytes) when is_integer(bytes) and rem(bytes, @mib) == 0,
    do: Integer.to_string(div(bytes, @mib))

  defp mib_text(bytes) when is_integer(bytes), do: "#{bytes} bytes"
  defp mib_text(_bytes), do: nil

  # The program form's settings: the mark, the env, the home, a kept
  # home's disk bound in MiB and the hosts. Only what is set is sent.
  defp program_config(params) do
    with {:ok, env} <- parse_env(params["env"] || ""),
         {:ok, disk} <- mib(params, "disk_mib", "Disk") do
      home = if params["home"] == "kept", do: "kept", else: "scratch"

      mark = if params["mark"] == "driven", do: "driven", else: "mcp"

      {:ok,
       %{"env" => env, "home" => home, "mark" => mark}
       |> put_present("home_max_bytes", if(home == "kept", do: disk))
       |> put_present("hosts", host_list(params))}
    end
  end

  # A stored network list as the page shows it. A list the keeper would not
  # take is answered as its stored text, which is shown as unreadable and
  # never as every public host, and the form starts empty so it can be
  # saved again.
  defp hosts_shown(nil), do: "every public host"
  defp hosts_shown(hosts) when is_list(hosts), do: Enum.join(hosts, ", ")
  defp hosts_shown(_unreadable), do: "a stored list that does not read: save the hosts again"

  defp hosts_typed(hosts) when is_list(hosts), do: Enum.join(hosts, ", ")
  defp hosts_typed(_none_or_unreadable), do: ""

  # The hosts a form names, split on commas and white space; none, no list.
  defp host_list(params) do
    case String.split(params["hosts"] || "", [",", " ", "\n", "\t", "\r"], trim: true) do
      [] -> nil
      hosts -> hosts
    end
  end

  defp mib(params, key, what) do
    case trimmed(params, key) do
      "" ->
        {:ok, nil}

      text ->
        case Integer.parse(text) do
          {n, ""} when n > 0 ->
            {:ok, n * @mib}

          {n, " bytes"} when n > 0 ->
            {:ok, n}

          _ ->
            {:error, "#{what} bound is a whole number of MiB, or of bytes followed by \"bytes\"."}
        end
    end
  end

  defp added_flash(socket, name, %{error: sentence}) when is_binary(sentence),
    do: put_flash(socket, :error, "'#{name}' added — #{sentence}")

  defp added_flash(socket, name, result),
    do: put_flash(socket, :info, "'#{name}' added (#{result[:status] || "saved"}).")

  defp saved_flash(socket, name, %{error: sentence}) when is_binary(sentence),
    do: put_flash(socket, :error, "'#{name}' saved — #{sentence}")

  defp saved_flash(socket, name, result),
    do: put_flash(socket, :info, "'#{name}' saved (#{result[:status] || "saved"}).")

  defp warnings_flash(socket, %{warnings: [_ | _] = warnings}),
    do: put_flash(socket, :warning, Enum.join(warnings, " "))

  defp warnings_flash(socket, _result), do: socket

  # One `NAME=value` per line; blank lines are skipped.
  defp parse_env(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, %{}}, fn line, {:ok, env} ->
      case String.split(line, "=", parts: 2) do
        [name, value] when name != "" ->
          {:cont, {:ok, Map.put(env, String.trim(name), String.trim(value))}}

        _ ->
          {:halt, {:error, "Each env line is NAME=value — #{inspect(line)} is not."}}
      end
    end)
  end

  # ————— Aqua's browsers —————

  # The program form, prefilled with the definition of Aqua's browser
  # `chrome`, the person's or the second (`Opus.Programs.Definition.browser/0`):
  # the driver's command, driven, in a kept folder of its bound, under that
  # browser's name. Adding it asks the
  # person to confirm the program, as any program's addition does; a
  # command changed here is not the browser.
  defp prefill_browser(socket, chrome) do
    browser = Opus.Programs.Definition.browser()

    socket
    |> assign(:show_add, "program")
    |> assign(:form_error, nil)
    |> assign(:editing, nil)
    |> assign(:adding_browser, chrome)
    |> assign(:prefill, %{
      "mark" => browser["mark"],
      "home" => browser["home"],
      "name" => Opus.Programs.Definition.browser_name(chrome),
      "command" => browser["command"],
      "disk_mib" => Integer.to_string(div(browser["home_max_bytes"], @mib))
    })
  end

  # ————— terminals —————

  # Who started a running session, in the list's words; a person's own
  # names nobody.
  defp starter(:aqua), do: ", started by Aqua"
  defp starter(:browser), do: ", Aqua's browser"
  defp starter(_person), do: ""

  # The row's terminal, started through the gate as the person's act; its
  # answer shows it (`answered/3`).
  defp open_program(socket, name, args) do
    params = %{"name" => name, "terminal_args" => args, "rows" => 24, "cols" => 80}
    call(socket, working({:open, name}), {:open, name}, "mcp_servers/open", params)
  end

  # The words a person typed after the command, split as a shell splits
  # them, quotes kept together.
  defp words(text) do
    {:ok, OptionParser.split(text)}
  rescue
    _unbalanced -> :error
  end

  defp terminal_path(socket, session) do
    query =
      if socket.assigns.from_aqua,
        do: %{"terminal" => session, "from" => "aqua"},
        else: %{"terminal" => session}

    PrismWeb.Focus.path(socket.assigns.athanor_route, "/programs?" <> URI.encode_query(query))
  end

  # The frame for `session`: the one shown before is detached, and this
  # one is attached once its hook stands (`terminal_ready`).
  defp show_terminal(%{assigns: %{terminal: %{session: session}}} = socket, session), do: socket

  defp show_terminal(socket, session) do
    # Only Aqua's "What Aqua may use" sends a person here, to add a browser.
    back =
      if socket.assigns.from_aqua,
        do: PrismWeb.Focus.path(socket.assigns.athanor_route, "/aqua#aqua-may-use")

    {name, opened_at} =
      Enum.find_value(running(socket), {"program", nil}, fn
        %{session: ^session, name: name, started_at: at} -> {name, at}
        _other -> nil
      end)

    TerminalComponent.show(socket, %{
      session: session,
      name: name,
      opened_at: opened_at,
      back: back
    })
  end

  # An ending, the shown session's or another's, moves what runs; the
  # person may have signed in on Set up's terminal, so the list is read
  # again once it ends.
  @impl PrismWeb.TerminalComponent
  def terminal_ended(socket, %{panel: "set-up"}),
    do: socket |> load_running() |> refresh_servers()

  def terminal_ended(socket, _ended), do: load_running(socket)

  # Set up's own terminal of the program: the person's running one, so one
  # kept folder never runs two of it from here, or one opened through the
  # gate as Open opens it, a row's call of the page's.
  defp set_up_terminal(socket, name) do
    case Enum.find(socket.assigns.running, &match?(%{by: :person, name: ^name}, &1)) do
      %{session: session} ->
        set_up_opened(socket, name, {:ok, %{session: session}})

      nil ->
        args = %{"name" => name, "rows" => 24, "cols" => 80}
        call(socket, working({:open, name}), {:set_up_terminal, name}, "mcp_servers/open", args)
    end
  end

  # Shown in the window while it is open on that program; one that did not
  # open says why there.
  defp set_up_opened(%{assigns: %{set_up: name}} = socket, name, {:ok, %{session: session}}),
    do:
      TerminalComponent.show(socket, %{session: session, name: name, panel: "set-up", back: nil})

  defp set_up_opened(%{assigns: %{set_up: name}} = socket, name, {:error, reason}),
    do: assign(socket, :terminal_refused, error_message(reason))

  defp set_up_opened(socket, _name, _result), do: socket

  defp set_up_detached(%{assigns: %{terminal: %{panel: "set-up"}}} = socket),
    do: TerminalComponent.detach(socket)

  defp set_up_detached(socket), do: socket

  @impl PrismWeb.TerminalComponent
  def terminal_dismissed(socket),
    do: push_patch(socket, to: PrismWeb.Focus.path(socket.assigns.athanor_route, "/programs"))

  defp load_running(socket) do
    if connected?(socket), do: assign(socket, :running, running(socket)), else: socket
  end

  defp running(socket) do
    case Opus.Programs.running(socket.assigns.context) do
      {:ok, running} -> running
      {:error, _unanswered} -> []
    end
  end

  # ————— reading —————

  defp expand_server(socket, name), do: expanded(socket, name, detail(socket, name))

  defp detail(socket_or_ctx, name) do
    case call_tool(socket_or_ctx, "mcp_servers/get", %{"name" => name}) do
      {:ok, result} -> result
      {:error, _} -> nil
    end
  end

  defp expanded(socket, name, detail) do
    servers =
      if detail do
        Enum.map(socket.assigns.servers, fn s ->
          if s[:name] == name do
            s
            |> Map.put(:status, detail[:status])
            |> Map.put(:tool_count, length(detail[:tools] || []))
          else
            s
          end
        end)
      else
        socket.assigns.servers
      end

    socket
    |> assign(:servers, servers)
    |> assign(:expanded_name, name)
    |> assign(:detail, detail)
  end

  defp refresh_servers(socket), do: assign(socket, :servers, servers(socket))

  defp servers(socket_or_ctx) do
    case call_tool(socket_or_ctx, "mcp_servers/list", %{}) do
      {:ok, %{servers: list}} -> with_brains(context(socket_or_ctx), list)
      _ -> []
    end
  end

  defp context(%Sanctum.Context{} = ctx), do: ctx
  defp context(socket), do: socket.assigns.context

  # Each brain's row in `list` (`mcp_servers.list`'s `brain`) with
  # `:brain`: its id and epoch as listed, which its Update carries, what is
  # known of its program (`Aqua.known_program/2`, which asks it nothing),
  # its crew and which of them Aqua runs on. Nothing known of it at all is
  # not checked: the page claims no install it has not heard of.
  defp with_brains(ctx, list) do
    {crew, runs_on} =
      if Enum.any?(list, & &1[:brain]), do: crew(ctx), else: {%{}, nil}

    Enum.map(list, fn
      %{brain: true, id: id, epoch: epoch, name: name} = server ->
        known = Aqua.known_program(ctx, %{"program" => name})
        names = Map.get(crew, name, [])

        Map.put(server, :brain, %{
          id: id,
          epoch: epoch,
          version: known.version,
          known: %{known | account: account(known)},
          crew: names,
          runs_on: if(runs_on in names, do: runs_on)
        })

      server ->
        Map.delete(server, :brain)
    end)
  end

  defp account(%{account: nil, version: nil, checked: nil}), do: :not_checked
  defp account(%{account: account}), do: account

  # The enabled crew members' names by the program each names, as the
  # `aqua` tool lists them, and the member Aqua runs on; none when they
  # cannot be read.
  defp crew(ctx) do
    case call_tool(ctx, "aqua", %{"action" => "list", "detail" => true}) do
      {:ok, %{guides: guides}} when is_list(guides) ->
        # Aqua itself runs on its member's program, said as that member's.
        crew =
          guides
          |> Enum.filter(&(is_binary(&1[:program]) and &1.name != Prima.AgentRef.soul_name()))
          |> Enum.sort_by(& &1.name)
          |> Enum.group_by(& &1[:program], & &1.name)

        {crew, Enum.find_value(guides, &(is_binary(&1[:member]) && &1[:member]))}

      _unread ->
        {%{}, nil}
    end
  end

  # ————— small helpers —————

  defp trimmed(params, key), do: String.trim(params[key] || "")

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # ————— the page —————

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:placeholder_config, @placeholder_config)
      |> assign(:placeholder_env, @placeholder_env)
      |> assign(:set_up_program, assigns.set_up && Opus.Programs.Definition.brain(assigns.set_up))
      |> assign(:set_up_facts, assigns.set_up && set_up_facts(assigns, assigns.set_up))

    ~H"""
    <div id="programs-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="Programs">
        <:actions>
          <.button phx-click="toggle_add" phx-value-form="add" data-test="add-a-program">
            {if @show_add in ~w(add program config) and !@editing,
              do: "Close",
              else: "Add a program"}
          </.button>
        </:actions>
      </.page_header>

      <p :if={@working} role="status" data-test="programs-working" class="text-sm text-gray-300">
        {@working}
      </p>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />

      <%!-- Show's address ends in this id, so the browser moves to the
           terminal it shows. Set up's own terminal is drawn in its window. --%>
      <div :if={@terminal && @terminal[:panel] != "set-up"} id="terminal" class="scroll-mt-4">
        <TerminalComponent.frame terminal={@terminal} />
      </div>

      <.card>
        <div :if={@loading} class="py-8 text-center text-gray-500">Loading...</div>
        <div :if={!@loading && @servers == []} class="py-8">
          <.empty_state message="No programs or external MCP servers yet" />
        </div>
        <div :if={!@loading && @servers != []} class="overflow-x-auto">
          <table class="block w-full divide-y divide-gray-800 md:table md:min-w-full" id="programs">
            <%!-- Below the medium width a row is a grid: its name over its
                 state, its buttons beside them, who uses it and its memory
                 under both. --%>
            <thead class="hidden md:table-header-group">
              <tr>
                <th class="px-4 py-3 text-left text-xs font-medium text-gray-500">Program</th>
                <th class="hidden px-4 py-3 text-left text-xs font-medium text-gray-500 md:table-cell">
                  Used by
                </th>
                <th class="px-4 py-3 text-left text-xs font-medium text-gray-500">State</th>
                <th class="hidden px-4 py-3 text-left text-xs font-medium text-gray-500 md:table-cell">
                  Memory
                </th>
                <th class="px-4 py-3"><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody class="block divide-y divide-gray-800 md:table-row-group">
              <%= for server <- @servers do %>
                <tr
                  class="grid grid-cols-[minmax(0,1fr)_auto] gap-x-3 py-2 md:table-row md:py-0"
                  data-test="program-row"
                  data-name={server[:name]}
                >
                  <td class="col-start-1 row-start-1 px-4 py-1 text-sm md:py-3">
                    <span class="font-medium text-gray-100 break-words" data-test="program-name">
                      {title(server)}
                    </span>
                    <span
                      :if={!server[:brain]}
                      class="block text-xs text-gray-500"
                      data-test="transport"
                    >
                      {kind(server)}
                    </span>
                  </td>
                  <%!-- Stacked, who uses it and its memory are the row's third
                        line, each named, since no header stands above them. --%>
                  <td
                    class="col-start-1 row-start-3 px-4 pb-2 text-xs text-gray-400 before:mr-1 before:text-gray-500 before:content-['Used_by'] md:py-3 md:text-sm md:before:content-none"
                    data-test="used-by"
                  >
                    {used_by(server)}
                  </td>
                  <%!-- A brain's program by what is known of it, in the
                        words every page gives it; any other row, and a
                        brain's turned off, by the list's own word. A
                        driven program has no MCP client, so it says only
                        that it runs, while it does, or that it is
                        disabled. --%>
                  <td
                    class="col-start-1 row-start-2 px-4 py-1 text-sm md:py-3 md:whitespace-nowrap"
                    data-test="status"
                  >
                    <span
                      :if={program = brain_program(server)}
                      class={SetUpComponent.state_class(program, known(server))}
                      data-test="state"
                    >
                      {SetUpComponent.state_words(program, known(server))}
                    </span>
                    <.badge :if={server[:enabled] == false} color="gray">disabled</.badge>
                    <.badge
                      :if={
                        !brain_program(server) and server[:enabled] != false and
                          status_word(server, @memory)
                      }
                      color={status_color(status_word(server, @memory))}
                    >
                      {status_word(server, @memory)}
                    </.badge>
                    <span
                      :if={
                        !brain_program(server) and server[:enabled] != false and
                          !status_word(server, @memory)
                      }
                      class="text-xs text-gray-400"
                    >
                      —
                    </span>
                  </td>
                  <td
                    class="col-start-2 row-start-3 px-4 pb-2 text-right text-xs text-gray-400 whitespace-nowrap before:mr-1 before:text-gray-500 before:content-['Memory'] md:py-3 md:text-left md:text-sm md:before:content-none"
                    data-test="memory-used"
                  >
                    {memory_of(@memory, server[:name])}
                  </td>
                  <td class="col-start-2 row-span-2 row-start-1 self-center px-4 py-1 md:py-3">
                    <div class="flex flex-col items-end gap-1 whitespace-nowrap md:flex-row md:flex-wrap md:items-center md:justify-end md:gap-2">
                      <SetUpComponent.row_button
                        :if={program = brain_program(server)}
                        program={program}
                        known={known(server)}
                        disabled={@working != nil}
                      />
                      <.button
                        :if={server[:transport] == "program" and server[:enabled] != false}
                        variant="ghost"
                        size="sm"
                        phx-click="open"
                        phx-value-name={server[:name]}
                        disabled={@working != nil}
                        data-test="row-terminal"
                      >
                        Open terminal
                      </.button>
                      <.button
                        variant="ghost"
                        size="sm"
                        phx-click="toggle_expand"
                        phx-value-name={server[:name]}
                        aria-expanded={to_string(@expanded_name == server[:name])}
                        data-test="settings"
                      >
                        Settings
                      </.button>
                    </div>
                  </td>
                </tr>
                <tr
                  :if={@expanded_name == server[:name]}
                  class="block bg-gray-900/60 md:table-row"
                  data-settings={server[:name]}
                >
                  <td colspan="5" class="block px-4 py-4 md:table-cell">
                    <.row_settings
                      server={server}
                      detail={@detail}
                      memory={@memory}
                      running={@running}
                      terminal={@terminal}
                      working={@working}
                      acting={@acting}
                      lines={@lines}
                    />
                    <.card :if={@editing && @editing.name == server[:name]} class="mt-4">
                      <.program_form
                        :if={@show_add == "program"}
                        prefill={@prefill}
                        editing={@editing}
                        adding_browser={@adding_browser}
                        form_error={@form_error}
                        working={@working}
                        placeholder_env={@placeholder_env}
                      />
                      <.edit_server_form
                        :if={@show_add == "server"}
                        prefill={@prefill}
                        editing={@editing}
                        form_error={@form_error}
                        working={@working}
                      />
                    </.card>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </.card>

      <.card :if={@show_add in ~w(add program config) and !@editing}>
        <%!-- Opened, its first control takes focus, which scrolls it into
             view below a long list, as Set up's "Use an API key instead"
             brings #aqua-keys. --%>
        <section
          id="add-a-program"
          class="space-y-3"
          phx-mounted={Phoenix.LiveView.JS.focus_first()}
        >
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
            <h3 class="text-sm font-medium text-gray-100">Add a program</h3>
            <p class="text-xs text-gray-400">
              CYFR knows how these run. Set up installs, signs in and checks; it asks you to confirm once.
            </p>
          </div>
          <div class="divide-y divide-gray-800 border-t border-gray-800">
            <div
              :for={brain <- unlisted(@servers)}
              class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 py-3 sm:grid-cols-[12rem_minmax(0,1fr)_auto]"
              data-test="known-program"
              data-name={brain.name}
            >
              <span class="text-sm font-medium text-gray-100">{brain.title}</span>
              <span class="order-last col-span-2 text-xs text-gray-400 sm:order-none sm:col-span-1">
                {SetUpComponent.need(brain)}
              </span>
              <.button
                variant="secondary"
                size="sm"
                phx-click="set_up"
                phx-value-program={brain.name}
                disabled={@working != nil}
                data-test="set-up"
              >
                Set up
              </.button>
            </div>
            <p class="pt-3 pb-1 text-xs text-gray-500">Something else</p>
            <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 py-3 sm:grid-cols-[12rem_minmax(0,1fr)_auto]">
              <span class="text-sm font-medium text-gray-100">A program of your own</span>
              <span class="order-last col-span-2 text-xs text-gray-400 sm:order-none sm:col-span-1">
                you give its command, folder, hosts and environment
              </span>
              <.button
                variant="secondary"
                size="sm"
                phx-click="toggle_add"
                phx-value-form="program"
                aria-expanded={to_string(@show_add == "program")}
                data-test="own-program"
              >
                {if @show_add == "program", do: "Cancel", else: "Set up"}
              </.button>
            </div>
            <div :if={@show_add == "program"} class="py-4">
              <.program_form
                prefill={@prefill}
                editing={nil}
                adding_browser={@adding_browser}
                form_error={@form_error}
                working={@working}
                placeholder_env={@placeholder_env}
              />
            </div>
            <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 py-3 sm:grid-cols-[12rem_minmax(0,1fr)_auto]">
              <span class="text-sm font-medium text-gray-100">An MCP server</span>
              <span class="order-last col-span-2 text-xs text-gray-400 sm:order-none sm:col-span-1">
                you give its address or command; Aqua gets its tools
              </span>
              <.button
                variant="secondary"
                size="sm"
                phx-click="toggle_add"
                phx-value-form="config"
                aria-expanded={to_string(@show_add == "config")}
                data-test="mcp-server"
              >
                {if @show_add == "config", do: "Cancel", else: "Add"}
              </.button>
            </div>
            <div :if={@show_add == "config"} class="py-4">
              <.server_form
                prefill={@prefill}
                form_error={@form_error}
                working={@working}
                placeholder_config={@placeholder_config}
              />
            </div>
          </div>
        </section>
      </.card>

      <.memory_panel
        memory={@memory}
        servers={@servers}
        running={@running}
        shown={shown_session(@terminal)}
        working={@working != nil}
      />

      <.live_component
        module={SetUpComponent}
        id="set-up"
        context={@context}
        program={@set_up_program}
        start={@set_up_start}
        facts={@set_up_facts}
        terminal={@terminal}
        keys={PrismWeb.Focus.path(@athanor_route, "/aqua#aqua-keys")}
      />
    </div>
    """
  end

  # What Set up reads of its program from this page (`SetUpComponent.facts/3`):
  # its row as the list read it, a brain's that stands, none, or one that
  # stands otherwise; what is known of its program; why its terminal did
  # not open.
  defp set_up_facts(assigns, name) do
    server = Enum.find(assigns.servers, &(&1[:name] == name))

    row =
      cond do
        server == nil -> :program_missing
        server[:enabled] == false -> :program_disabled
        server[:brain] == nil -> :program_unfit
        true -> :ready
      end

    SetUpComponent.facts(
      row,
      server && server[:brain] && server[:brain].known,
      assigns.terminal_refused
    )
  end

  # The program brains CYFR ships that no row has the name of yet.
  defp unlisted(servers) do
    names = MapSet.new(servers, & &1[:name])
    Enum.reject(Opus.Programs.Definition.brains(), &MapSet.member?(names, &1.name))
  end

  # A brain's row that is on, as the program `SetUpComponent` words, or nil.
  defp brain_program(%{brain: %{}, enabled: enabled, name: name}) when enabled != false do
    case Opus.Programs.Definition.brain(name) do
      nil -> nil
      brain -> Map.put(brain, :state, :ready)
    end
  end

  defp brain_program(_server), do: nil

  defp known(%{name: name, brain: %{known: known}}), do: %{name => known}

  defp title(server) do
    case server[:brain] && Opus.Programs.Definition.brain(server[:name]) do
      %{title: title} -> title
      _none -> server[:name]
    end
  end

  # A brain's crew members and the one Aqua runs on; any other row is used
  # by no crew member.
  defp used_by(%{brain: %{crew: []}}), do: "no crew member yet"

  defp used_by(%{brain: %{crew: crew, runs_on: runs_on}}),
    do: Enum.join(crew, ", ") <> if(runs_on, do: " · Aqua runs on " <> runs_on, else: "")

  defp used_by(_server), do: "—"

  # What the memory read names of the row, on every machine together.
  defp memory_of(%{machines: machines}, name) do
    case for(machine <- machines, %{name: ^name, bytes: bytes} <- machine.holders, do: bytes) do
      [] -> "—"
      sizes -> MemoryWords.size(Enum.sum(sizes))
    end
  end

  defp memory_of(_unread_or_unreadable, _name), do: "—"

  attr :server, :map, required: true
  attr :detail, :any, required: true
  attr :memory, :any, required: true
  attr :running, :list, required: true
  attr :terminal, :any, required: true
  attr :working, :any, required: true
  attr :acting, :any, required: true
  attr :lines, :map, required: true

  # A row's Settings: what the row's details say, its fields and the
  # changes it offers.
  defp row_settings(assigns) do
    ~H"""
    <div class="space-y-4">
      <div
        :if={@server[:brain]}
        class="flex flex-wrap items-center gap-3 text-xs"
        data-test="program-version"
      >
        <span class="text-gray-500">Version</span>
        <span class="text-gray-300" data-test="version">{@server[:brain].version || "—"}</span>
        <.update_control
          name={@server[:name]}
          brain={@server[:brain]}
          acting={@acting}
          working={@working != nil}
          line={@lines[@server[:brain].id]}
        />
      </div>
      <div
        :for={warning <- (@detail && @detail[:warnings]) || []}
        class="text-sm text-yellow-300"
      >
        {warning}
      </div>
      <dl
        :if={@server[:transport] == "program"}
        class="grid grid-cols-2 gap-x-6 gap-y-1 text-xs md:grid-cols-4"
        data-test="program-settings"
      >
        <dt class="text-gray-500">Disk bound</dt>
        <dd class="text-gray-300">
          {if @server[:home] == "kept",
            do: bytes(config(@detail)["home_max_bytes"], "the folders' volume"),
            else: "scratch folder"}
        </dd>
        <dt class="text-gray-500">Folder</dt>
        <dd class="text-gray-300" data-test="program-folder">
          {if @server[:home] == "kept",
            do: "its own, kept between runs and removed with the program; no other program shares it",
            else: "a fresh one each run"}
        </dd>
        <dt class="text-gray-500">Hosts</dt>
        <dd class="font-mono text-gray-300" data-test="program-hosts">
          {hosts_shown(config(@detail)["hosts"])}
        </dd>
      </dl>
      <form
        :if={@detail && @server[:transport] == "program" && !acting?(@acting, @server)}
        id={"hosts-" <> @server[:name]}
        phx-submit="set_hosts"
        class="flex flex-wrap items-end gap-2"
      >
        <input type="hidden" name="name" value={@server[:name]} />
        <div class="grow">
          <label class="block text-xs text-gray-500 uppercase mb-1">Hosts</label>
          <.input
            name="hosts"
            value={hosts_typed(config(@detail)["hosts"])}
            placeholder="every public host"
            class="font-mono"
          />
        </div>
        <.button type="submit" variant="secondary" disabled={@working != nil}>Save hosts</.button>
      </form>
      <div :if={@detail && programs(@detail) != []} class="space-y-2">
        <h4 class="text-sm font-medium text-gray-400 mb-2">Programs</h4>
        <div
          :for={program <- programs(@detail)}
          class="flex flex-wrap items-baseline gap-2 text-sm px-2 py-1 rounded bg-gray-800/50"
          data-test="program-status"
        >
          <span class="font-mono text-blue-400">{program["name"]}</span>
          <%!-- The list's own word, from the list's read: what
                 the row's details said of it when they were
                 read may no longer hold. --%>
          <.badge
            :if={@server[:enabled] != false and status_word(@server, @memory)}
            color={status_color(status_word(@server, @memory))}
          >
            {status_word(@server, @memory)}
          </.badge>
          <span class="text-gray-500 text-xs">
            {crashes(program["restarts"] || 0)}
          </span>
          <span :if={program["home_bytes"]} class="text-gray-500 text-xs">
            · folder {bytes(program["home_bytes"], "")}
          </span>
          <span :if={program["over_cap"]} class="text-xs text-red-400">
            over its disk bound: reset its folder to run it again
          </span>
          <span :if={program["error"]} class="text-xs text-red-400 truncate">
            {program["error"]}
          </span>
        </div>
      </div>
      <div :if={@detail && (@detail[:tools] || []) != []} class="space-y-2">
        <h4 class="text-sm font-medium text-gray-400 mb-2">
          Discovered Tools ({length(@detail[:tools] || [])})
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
      <.terminal_actions
        :if={@server[:transport] == "program" && !acting?(@acting, @server)}
        server={@server}
        running={sessions(@running, @server[:name])}
        shown={shown_session(@terminal)}
        working={@working != nil}
      />
      <.home_actions
        :if={!acting?(@acting, @server)}
        server={@server}
        working={@working != nil}
      />
      <div
        :if={!acting?(@acting, @server)}
        class="flex flex-wrap gap-2 pt-2 border-t border-gray-800"
      >
        <.button
          variant="ghost"
          phx-click="ask_toggle_enabled"
          phx-value-name={@server[:name]}
          disabled={@working != nil}
          phx-value-enabled={to_string(@server[:enabled])}
          data-test="toggle-enabled"
        >
          {if @server[:enabled] == true, do: "Disable", else: "Enable"}
        </.button>
        <.button
          :if={@detail}
          variant="ghost"
          phx-click="edit"
          phx-value-name={@server[:name]}
          data-test="edit"
        >
          Edit
        </.button>
        <.button
          :if={@server[:mark] != "driven"}
          variant="ghost"
          phx-click="test"
          disabled={@working != nil}
          phx-value-name={@server[:name]}
        >
          Test
        </.button>
        <.button
          :if={@server[:mark] != "driven"}
          variant="ghost"
          phx-click="refresh"
          disabled={@working != nil}
          phx-value-name={@server[:name]}
        >
          Refresh
        </.button>
        <.button
          :if={@server[:mark] == "mcp"}
          variant="ghost"
          phx-click="restart"
          disabled={@working != nil}
          phx-value-name={@server[:name]}
        >
          Restart
        </.button>
        <.button
          :if={@server[:transport] == "program"}
          variant="ghost"
          phx-click="delete"
          phx-value-name={@server[:name]}
          disabled={@working != nil}
          data-test="remove-program"
        >
          Remove
        </.button>
        <.button
          :if={@server[:transport] != "program"}
          variant="ghost"
          phx-click="ask_delete"
          phx-value-name={@server[:name]}
          disabled={@working != nil}
          data-test="delete-server"
        >
          Delete
        </.button>
      </div>
    </div>
    """
  end

  attr :prefill, :map, required: true
  attr :editing, :any, required: true
  attr :adding_browser, :any, required: true
  attr :form_error, :any, required: true
  attr :working, :any, required: true
  attr :placeholder_env, :string, required: true

  # The program form: a program of the person's own, Aqua's browser, or a
  # row's whole definition replaced.
  defp program_form(assigns) do
    ~H"""
    <form
      id="add-program"
      phx-change="fill_program"
      phx-submit="add_program"
      class="space-y-4"
    >
      <p :if={@editing} class="text-sm text-gray-300" data-test="editing">
        Replace the whole definition of <span class="font-mono">{@editing.name}</span>.
        Its folder is kept.
      </p>
      <p
        :if={@adding_browser == :person}
        class="text-sm text-gray-300"
        data-test="add-browser"
      >
        Add Aqua's browser: a Chrome that is yours alone, which Aqua uses with a
        window for each thread while your browser setting on the Aqua page is on. It
        keeps its profile, and the sites you sign in to, in its own folder. Adding it
        asks you to confirm the program.
      </p>
      <p
        :if={@adding_browser == :apart}
        class="text-sm text-gray-300"
        data-test="add-browser-apart"
      >
        Add Aqua's second browser: a Chrome with none of your sign-ins, which Aqua
        uses for work you ask it to keep apart, while your browser setting on the Aqua
        page is on. It keeps its own profile in its own folder, and shares no cookie
        or storage with your Chrome. Adding it asks you to confirm the program.
      </p>
      <p :if={!@editing && !@adding_browser} class="text-xs text-gray-500">
        A program the backends service runs under a user of its own, such as an
        <code class="text-gray-400">npx</code>
        package. Its command fetches or runs it; CYFR ships none.
      </p>
      <div>
        <label class="block text-xs text-gray-500 uppercase mb-1">Name</label>
        <.input
          name="name"
          required
          value={@prefill["name"]}
          disabled={@editing != nil}
          placeholder="github"
          class="max-w-xs font-mono"
        />
      </div>
      <div>
        <label class="block text-xs text-gray-500 uppercase mb-1">Command</label>
        <.input
          name="command"
          required
          value={@prefill["command"]}
          placeholder="npx -y @modelcontextprotocol/server-github"
          class="font-mono"
        />
      </div>
      <div>
        <label class="block text-xs text-gray-500 uppercase mb-1">How it is spoken to</label>
        <select
          name="mark"
          data-test="mark"
          class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white"
        >
          <option value="mcp" selected={@prefill["mark"] != "driven"}>
            MCP: CYFR offers its tools, named &lt;name&gt;:&lt;tool&gt;
          </option>
          <option value="driven" selected={@prefill["mark"] == "driven"}>
            driven: a person or a crew member runs it, such as a coding harness
          </option>
        </select>
      </div>
      <.program_fields prefill={@prefill} />
      <div :if={@form_error} class="text-sm text-red-400">{@form_error}</div>
      <.button type="submit" disabled={@working != nil}>
        {if @editing, do: "Save program", else: "Add program"}
      </.button>
    </form>
    """
  end

  attr :prefill, :map, required: true
  attr :editing, :map, required: true
  attr :form_error, :any, required: true
  attr :working, :any, required: true

  # A tool server's whole definition, replaced.
  defp edit_server_form(assigns) do
    ~H"""
    <form id="edit-server" phx-submit="save_server" class="space-y-4">
      <p class="text-sm text-gray-300" data-test="editing">
        Replace the whole definition of <span class="font-mono">{@editing.name}</span>, a
        tool server elsewhere. A header shown as <code class="text-gray-400">[set]</code>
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
          whose destination covers this address.
        </p>
      </div>
      <div :if={@form_error} class="text-sm text-red-400">{@form_error}</div>
      <.button type="submit" disabled={@working != nil}>Save</.button>
    </form>
    """
  end

  attr :prefill, :map, required: true
  attr :form_error, :any, required: true
  attr :working, :any, required: true
  attr :placeholder_config, :string, required: true

  # An MCP server, by its config.
  defp server_form(assigns) do
    ~H"""
    <form id="add-config" phx-submit="add_server" class="space-y-4">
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
        <label class="block text-xs text-gray-500 uppercase mb-1">
          Config (mcp.json format)
        </label>
        <textarea
          name="config"
          rows="6"
          required
          placeholder={@placeholder_config}
          class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500 font-mono"
        >{@prefill["config"]}</textarea>
        <p class="text-xs text-gray-600 mt-1">
          A header value may be <code class="text-gray-500">vault:ENTRY</code>
          or <code class="text-gray-500">Bearer vault:ENTRY</code>, a single-field entry
          whose destination covers this server's URL (create one on the Vault page). A program's config is <code class="text-gray-500">{"{\"transport\": \"program\", \"mark\": \"mcp\" | \"driven\", \"command\": ..., \"env\": {...}, \"home\": ..., ...}"}</code>: one command and one environment, so a bundle of servers is a row each.
        </p>
      </div>
      <div :if={@form_error} class="text-sm text-red-400">{@form_error}</div>
      <.button type="submit" disabled={@working != nil}>Add server</.button>
    </form>
    """
  end

  # A tool server elsewhere is deleted on the card's question, which
  # names the grants that stand on it and will ask again
  # (`mcp_servers.get`'s `grants`), as a program's confirmation does.
  defp delete_sentence(%{grants: grants}) when is_list(grants),
    do: SystemLayer.grants_asking_again(grants)

  defp delete_sentence(_detail), do: "It is removed from this athanor."

  attr :prefill, :map, required: true

  # A program's settings beside its name, command and mark.
  defp program_fields(assigns) do
    ~H"""
    <div class="grid gap-3 md:grid-cols-2">
      <div>
        <label class="block text-xs text-gray-500 uppercase mb-1">Folder</label>
        <select
          name="home"
          class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white"
        >
          <option value="kept" selected={@prefill["home"] == "kept"}>
            kept: its own folder, kept between runs and removed with it
          </option>
          <option value="scratch" selected={@prefill["home"] != "kept"}>
            scratch: a fresh folder each run
          </option>
        </select>
      </div>
      <div>
        <label class="block text-xs text-gray-500 uppercase mb-1">Disk bound (MiB, kept)</label>
        <.input
          name="disk_mib"
          value={@prefill["disk_mib"]}
          placeholder="the folders' volume"
          class="font-mono"
        />
      </div>
    </div>
    <div>
      <label class="block text-xs text-gray-500 uppercase mb-1">Hosts</label>
      <.input
        name="hosts"
        value={hosts_typed(@prefill["hosts"])}
        placeholder="every public host"
        class="font-mono"
      />
      <p class="text-xs text-gray-600 mt-1" data-test="hosts-help">
        The only hosts the program reaches, beside the deployment's private hosts: exact names
        such as <code class="text-gray-500">api.anthropic.com</code>, separated by commas, with
        no wildcard, scheme or port, resolved each time it starts. Left empty, it reaches every
        public host. A name that shares an address with another, as names behind one CDN or
        front end do, admits that other too.
      </p>
    </div>
    <div>
      <label class="block text-xs text-gray-500 uppercase mb-1">Env (NAME=value per line)</label>
      <textarea
        name="env"
        rows="3"
        placeholder="GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token"
        class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500 font-mono"
      >{@prefill["env"]}</textarea>
      <p class="text-xs text-gray-600 mt-1">
        A value is <code class="text-gray-500">vault:ENTRY</code>, a single-field
        disclosed entry on the Vault page; only NODE_ENV, LOG_LEVEL, TZ, LANG,
        LC_ALL, NO_COLOR and DEBUG may hold a literal. A command never names a vault entry.
      </p>
    </div>
    """
  end

  attr :server, :map, required: true
  attr :running, :list, required: true
  attr :shown, :string, default: nil
  attr :working, :boolean, default: false

  # A program's terminal: Open with the words to follow its command, and
  # each of the person's running sessions of it, to show again or close.
  # One Aqua started is listed and closed here, never shown: its screen is
  # its turn's alone. A disabled program opens nothing, and says so.
  defp terminal_actions(assigns) do
    ~H"""
    <div class="space-y-2 pt-2 border-t border-gray-800" data-test="terminal-actions">
      <p :if={@server[:enabled] == false} class="text-sm text-gray-300" data-test="open-disabled">
        This program is disabled. Enable it to open a terminal.
      </p>
      <form
        :if={@server[:enabled] != false}
        id={"open-" <> @server[:name]}
        phx-submit="open"
        class="flex flex-wrap items-end gap-2"
      >
        <input type="hidden" name="name" value={@server[:name]} />
        <div class="grow">
          <label class="block text-xs text-gray-500 uppercase mb-1">
            Words after its command
          </label>
          <.input
            name="terminal_args"
            value=""
            placeholder="none, or such as login"
            class="font-mono"
          />
        </div>
        <.button type="submit" variant="ghost" disabled={@working} data-test="open-terminal">
          Open
        </.button>
      </form>
      <.session_line
        :for={session <- @running}
        session={session}
        shown={@shown}
        test="running"
      />
    </div>
    """
  end

  attr :session, :map, required: true
  attr :shown, :string, default: nil
  attr :test, :string, required: true

  # One running session on a line of its own: the second it started, which
  # tells it from another of its program, who started it, and its Show and
  # Close. It carries no size: CYFR measures none for a session. The one in
  # the frame says so and offers no Show; one Aqua started is never shown.
  defp session_line(assigns) do
    ~H"""
    <div
      class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-gray-400"
      data-test={@test <> "-session"}
    >
      <span class="tabular-nums">
        Terminal
        <TerminalComponent.opened at={@session.started_at} />{session_words(
          @session,
          @shown
        )}
      </span>
      <span class="flex items-center gap-1">
        <.button
          :if={@session.by == :person and @session.session != @shown}
          variant="ghost"
          size="sm"
          phx-click="show_terminal"
          phx-value-session={@session.session}
          data-test={@test <> "-show"}
        >
          Show
        </.button>
        <.button
          variant="ghost"
          size="sm"
          phx-click="terminal_close"
          phx-value-session={@session.session}
          data-test={@test <> "-close"}
        >
          Close
        </.button>
      </span>
    </div>
    """
  end

  # The read's machines and silent endpoints, or `:unread` before the first
  # read answers, or `:unreadable` after one failed.
  attr :memory, :any, required: true
  attr :servers, :list, required: true
  attr :running, :list, required: true
  attr :shown, :string, default: nil
  attr :working, :boolean, default: false

  # What of the person's holds memory now, on each machine, each named
  # holder with the Disable its row has and a line for each of its
  # sessions; a run and a build have no control here. Everyone else's use
  # is one sum.
  defp memory_panel(assigns) do
    ~H"""
    <.card>
      <section data-test="memory" class="space-y-3">
        <h3 class="text-sm font-medium text-gray-400">Memory in use now</h3>
        <p :if={@memory == :unreadable} class="text-sm text-gray-300">
          Memory in use cannot be read right now.
        </p>
        <p
          :if={
            is_map(@memory) and @memory.unanswered == [] and
              Enum.all?(@memory.machines, &(&1.holders == []))
          }
          class="text-sm text-gray-300"
        >
          Nothing of yours uses memory now.
        </p>
        <div
          :for={machine <- if(is_map(@memory), do: @memory.machines, else: [])}
          class="space-y-2"
          data-test="memory-machine"
        >
          <h4
            :if={MemoryWords.heading(@memory, machine.machine)}
            class="text-xs text-gray-500 uppercase"
          >
            {MemoryWords.heading(@memory, machine.machine)}
          </h4>
          <div
            class="flex flex-wrap items-center gap-3 text-sm text-gray-300"
            data-test="memory-in-use"
          >
            <span class="min-w-40">In use:</span>
            <span>{MemoryWords.in_use(machine)}</span>
          </div>
          <div
            :for={line <- MemoryWords.holders(machine.holders)}
            class="space-y-1"
          >
            <div
              class="flex flex-wrap items-center gap-3 text-sm text-gray-300"
              data-test="memory-holder"
            >
              <span class="min-w-40">{line.label}</span>
              <span>{line.size}</span>
              <.button
                :for={server <- disabling(@servers, line.name)}
                variant="ghost"
                phx-click="ask_toggle_enabled"
                phx-value-name={server[:name]}
                phx-value-enabled="true"
                disabled={@working}
                data-test="memory-disable"
              >
                Disable
              </.button>
            </div>
            <p
              :for={words <- terminal_words(machine.holders, line)}
              class="text-xs text-gray-400"
              data-test="memory-terminals"
            >
              {words}
            </p>
            <.session_line
              :for={session <- sessions(@running, line)}
              session={session}
              shown={@shown}
              test="memory"
            />
          </div>
          <div
            :if={MemoryWords.others(machine)}
            class="flex flex-wrap items-center gap-3 text-sm text-gray-300"
            data-test="memory-others"
          >
            <span class="min-w-40">Others</span>
            <span>{MemoryWords.others(machine)}</span>
          </div>
        </div>
        <p
          :if={is_map(@memory) and MemoryWords.stale(@memory)}
          class="text-xs text-gray-500"
          data-test="memory-unanswered"
        >
          <.timed words={MemoryWords.stale(@memory)} />
        </p>
      </section>
    </.card>
    """
  end

  # The row a named holder is, while it is enabled; a holder of no name,
  # or of a row gone or disabled, has none.
  defp disabling(_servers, nil), do: []

  defp disabling(servers, name),
    do: Enum.filter(servers, &(&1[:name] == name and &1[:enabled] == true))

  # What a session's line says after when it opened.
  defp session_words(session, shown) do
    [
      starter(session.by),
      if(session.kept, do: ", kept"),
      if(session.session == shown, do: ", shown above")
    ]
    |> Enum.join()
  end

  # A program's running sessions, oldest first (`Opus.Programs.running/1`'s
  # order), so a session's line keeps its place.
  # The sessions of a row's name. Under the memory panel's rows, a named
  # holder's alone: the person's computer, a row of its own kind, takes
  # none, nor does a row of no name.
  defp sessions(_running, %{kind: :computer}), do: []
  defp sessions(running, %{name: name}), do: sessions(running, name)
  defp sessions(_running, nil), do: []
  defp sessions(running, name), do: Enum.filter(running, &(&1.name == name))

  # The session the frame shows, while it runs.
  defp shown_session(%{session: session, ended: nil}), do: session
  defp shown_session(_none_or_ended), do: nil

  # What Disable asks on the card whenever anything of the program
  # runs as far as the page knows: the read names it as holding memory, or
  # a session of it is listed. It covers the whole program and counts
  # nothing, so what starts while it is up is inside what it says; it
  # speaks of terminals only where one of the program is listed or
  # counted. Nil, and so no question, when nothing runs.
  defp disable_question(memory, running, name) do
    cond do
      sessions(running, name) != [] or counts_terminal?(memory, name) ->
        "Everything running in it ends now, and work in its terminals is lost."

      holds_memory?(memory, name) ->
        "Everything running in it ends now."

      true ->
        nil
    end
  end

  defp counts_terminal?(%{machines: machines}, name),
    do:
      Enum.any?(machines, fn m ->
        Enum.any?(m.holders, &match?(%{name: ^name, kind: :terminal}, &1))
      end)

  defp counts_terminal?(_unread_or_unreadable, _name), do: false

  # What a person reads of a program's terminals, from the read alone: it
  # counts them in the athanor as one size, apart from what the program
  # holds by itself (the holders of one name, kind `:terminal` and the
  # row's own). No size is said of anything the read gives none for: not
  # of a session, nor of the sessions this page lists.
  defp terminal_words(_holders, %{kind: :computer}), do: []

  defp terminal_words(holders, %{name: name}) do
    terminals = for %{name: ^name, kind: :terminal, bytes: bytes} <- holders, do: bytes
    rest = Enum.find(holders, &(&1.name == name and &1.kind not in [:terminal, :computer]))

    case {terminals, rest} do
      {[], _rest} ->
        []

      {_terminals, nil} ->
        ["All of that is its terminals. CYFR does not measure each one."]

      {sizes, rest} ->
        [
          "Its terminals use #{MemoryWords.size(Enum.sum(sizes))} of that. CYFR does not " <>
            "measure each one. The rest is the #{MemoryWords.kind(rest.kind)} itself, which " <>
            "Close does not end."
        ]
    end
  end

  attr :name, :string, required: true
  attr :brain, :map, required: true
  attr :acting, :any, default: nil
  attr :working, :boolean, default: false
  attr :line, :string, default: nil

  # A brain's row's Update, carrying the row's id and epoch as the page
  # read them; `Updating…` alone while it runs, then its one line.
  defp update_control(assigns) do
    ~H"""
    <span class="mt-1 block text-xs" data-test="update">
      <span :if={@acting == {:upgrade, @name}} class="text-gray-300" data-test="updating">
        Updating…
      </span>
      <.button
        :if={!acting?(@acting, %{name: @name})}
        variant="ghost"
        size="sm"
        phx-click="upgrade"
        disabled={@working}
        phx-value-name={@name}
        phx-value-id={@brain.id}
        phx-value-epoch={@brain.epoch}
        data-test="update-program"
      >
        Update
      </.button>
      <span
        :if={@line && !acting?(@acting, %{name: @name})}
        class="block text-gray-400"
        data-test="update-line"
      >
        {@line}
      </span>
    </span>
    """
  end

  # Whether an Update or a Reset folder runs on the row, which then offers
  # nothing else.
  defp acting?({_action, name}, %{name: name}), do: true
  defp acting?(_acting, _server), do: false

  attr :server, :map, required: true
  attr :working, :boolean, default: false

  # Reset for a kept row, in its own folder.
  defp home_actions(assigns) do
    ~H"""
    <div
      :if={@server[:home] == "kept"}
      class="flex flex-wrap items-end gap-3 pt-2 border-t border-gray-800"
      data-test="home-actions"
    >
      <.button
        variant="ghost"
        phx-click="ask_reset_home"
        disabled={@working}
        phx-value-name={@server[:name]}
        data-test="reset-folder"
      >
        Reset folder
      </.button>
    </div>
    """
  end

  defp programs(detail), do: detail[:programs] || []

  defp crashes(1), do: "1 crash"
  defp crashes(n), do: "#{n} crashes"

  # The expanded row's settings, as `mcp_servers.get` answers them.
  defp config(%{config: %{} = config}), do: config
  defp config(_detail), do: %{}

  defp bytes(nil, fallback), do: fallback
  defp bytes(n, _fallback) when is_integer(n) and n >= @mib, do: "#{div(n, @mib)} MiB"
  defp bytes(n, _fallback) when is_integer(n), do: "#{n} bytes"
  defp bytes(_n, fallback), do: fallback

  defp kind(%{transport: "program", mark: mark}), do: "#{mark} program"
  defp kind(_server), do: "http"

  # A program CYFR is ready to call starts at its next call. The list says
  # it runs only while the panel's own read names it as holding memory, so
  # the two never disagree; a read not in, failed or silent of it names
  # nothing. A program a person drives has no other status: it says that
  # it runs by the same rule, and nothing (nil) otherwise.
  defp status_word(%{transport: "program", mark: "driven", name: name}, memory) do
    if holds_memory?(memory, name), do: "running"
  end

  defp status_word(%{transport: "program", status: "ready", name: name}, memory) do
    if holds_memory?(memory, name), do: "running", else: "starts when used"
  end

  defp status_word(server, _memory), do: server[:status] || "unknown"

  defp holds_memory?(%{machines: machines}, name),
    do: Enum.any?(machines, fn machine -> Enum.any?(machine.holders, &(&1.name == name)) end)

  defp holds_memory?(_unread_or_unreadable, _name), do: false

  defp status_color(status) when status in ["ready", "connected", "running"], do: "green"
  defp status_color(status) when status in ["error", "crashed", "failed"], do: "red"

  defp status_color(status)
       when status in ["disconnected", "connecting", "starting", "idle", "stopped"],
       do: "yellow"

  defp status_color("starts when used"), do: "green"

  defp status_color(_), do: "gray"
end
