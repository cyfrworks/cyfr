# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ProgramsLive do
  @moduledoc """
  The athanor's programs — the rows of the `programs` tool: a harness,
  Chrome, a CLI tool, an MCP server run from a command. Each is a program
  the backends service runs, one command and one environment, with how
  CYFR talks to it (`talk`), chosen when it is added and never changed:

    * `terminal` — the terminal every program has, and nothing more;
    * `mcp` — CYFR speaks MCP to it and offers its tools, named
      `<row>:<tool>`; its tag reads "MCP server";
    * `brain` — a brain runs it (`Opus.Brain`), such as a coding harness;
    * `browser` — Aqua's browser (`Opus.Browser`).

  A remote MCP server, reached at a URL, is a connection and is listed on
  the MCP servers page (`PrismWeb.McpServersLive`), never here; that page
  links a program whose talk is mcp back to its row here, where its
  settings are edited.

  A program's home is `scratch`, made for each process and scrubbed when
  it ends, or `kept`: the row's own folder, which survives its sessions
  and is removed with the row. A row may set a kept home's disk bound;
  no row sets a memory bound. A program's hosts are the public hosts it may
  reach, exact names resolved each time it starts, a name that shares an
  address with another admitting that other too; none named, every public
  host. The list says nothing of the private hosts a deployment lets its
  programs reach. The program forms set it, and an expanded program row
  changes it (`programs.update` with the row's config and the new list);
  both say what a brain with a kept folder no longer shares under a list.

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
  and that Close does not end the rest. Disable asks nothing: the owner
  ends what runs of the program and answers the sessions it ended, which
  the page names, and apart each that did not confirm its end in time.
  A closed terminal's line goes at once and its size at the next count.
  Until
  the first read answers it says nothing of them; a read that fails says the memory cannot be
  read, never that nothing of theirs uses it.

  **Add a program** lists each program brain CYFR ships
  (`Opus.Programs.Definition.brains/0`) that no row has the name of yet,
  each with **Set up**: the window that installs it and signs it in
  (`PrismWeb.SetUpComponent`, as on the Aqua page), its row made from its
  definition once the person confirms it. Run your own
  command opens the program form, how the program is used chosen there
  (its talk) and a kept folder's storage limit asked only for a kept
  folder. The list of what can be added opens above the programs, and
  stands in their place, with no button to open it, while there is none.
  A row's memory figure leads to Settings › Memory for an administrator,
  whose page it is. **Edit** in a program's Settings replaces its whole
  definition but its talk (`programs.update` at the epoch it was read at)
  in the program form; its folder is kept. A kept row offers
  **Reset folder**, which empties it under the same uid
  (`programs.reset_home`). A program's folder is its own and is never
  shared.

  Every program row offers **Open terminal**: its command runs on a
  terminal (`programs.open`), followed in its Settings' **Open** by the
  words the person types, a session
  the server owns for the person (`Opus.Programs.start/3`), and the page
  shows it at `?terminal=<session>` in a frame of CYFR's own
  (`PrismWeb.TerminalComponent`). The page attaches to the session when
  the frame's hook stands, and detaches when it shows another or goes:
  a reload or a second tab attaches to the same running screen, and
  leaving ends nothing. An expanded row lists its running sessions, each
  to show again or close, kept current from the person's own
  `Cyfr.Bus.programs/2` topic. Each one's address ends in `#terminal`, the
  element the frame stands in, so the browser moves to it, and the frame's
  heading carries the second the session started in its line's own words
  (`PrismWeb.TerminalComponent.opened/1`). No address starts, closes or changes
  anything: `?terminal=` only attaches to one of the person's own running
  sessions, and `&from=aqua` adds the way back to Tool Permissions on
  Aqua's page, which sent the person here to add a browser.

  Adding a program, every edit that changes its definition and removing
  one are each confirmed by the person (`program_definition`): the system
  layer shows the whole definition, and the change is made again once it is
  confirmed, by the page (`system_layer_repeat/4`) or, for the program
  form's, by the browser sending the form again. The browser keeps what is
  typed into the form's env: a key pasted there by mistake reaches neither
  the page's events nor its state, and is opened (`CyfrWeb.TypedSecrets`)
  by the call that saves, whose owner refuses it. A removal's confirmation says that
  its folder goes with it.

  An expanded row's details are read again after it is enabled or
  disabled, and when the list says it is disabled, so a disabled program
  reads as stopped there. The list's own status says `disabled` for a
  disabled row, which offers no Open; for a program CYFR is ready to call
  it says `running` while Memory in use now names that program on a
  machine, and `starts when used` otherwise, so the list and the panel say
  one thing from one read. Before the read answers, when it fails, and
  for what a service that has not answered runs, it is `starts when used`.
  A program whose talk is not mcp has no other status: it says `running` by the
  same rule and a dash otherwise. An expanded row's own line says the
  list's word, never what its details said when they were read, with the
  program's crashes as of that read. Below the medium width a row shows
  its name and kind, its state, its buttons, and on a third line who uses
  it and its memory, each named.

  A brain's row (`programs.list`'s `brain`, `Opus.Brain.brain_row?/1`)
  says its program's state in the words the Aqua page gives it
  (`PrismWeb.SetUpComponent.state_words/2`) from what is known of it
  (`Aqua.known_program/2`): Ready only once it said it is signed in, and
  Not known yet while nothing at all is known. Under its name stands the
  version it last named. Its button is
  its next step, which opens Set up on it. Used by names the crew members
  whose `"program"` is the row's name (the `aqua` tool's list) and the one
  Aqua runs on. A brain's program that is on, of which no status has said how
  it stands or whose last one did not answer, is asked as the page opens, one
  after another; so do its Refresh, an install's end and a terminal's in
  Set up ask it (`SetUpComponent.status/2`). No message is sent by any.
  Its Settings show
  its Version, `—` while nothing is known, and **Update**, or Not offered
  where its driver runs no updater of its vendor's; Update runs the
  program's own updater (`programs.upgrade` with the row's id and
  epoch as the page read them, so a row replaced or changed since runs
  nothing): the row says `Updating…` and offers nothing else until the
  answer, then one line, `Unchanged: still <version>`, `Updated from
  <before> to <after>`, `It ended well, and names no version CYFR reads`, or
  the refusal's own words. The line stays on that row until the page is opened again or the
  row's next Update answers; an answer that did not come claims no
  outcome, and the version shown stays the one known. After **Reset
  folder** nothing is known of the program.

  `?add=browser` and `?add=browser-apart` open the program form for Aqua's
  two browsers. `?name=` opens one row's Settings.

  A definition the catalog refuses says why in its form. Every other act
  on a row answers in that row, under it, until the next press
  (`PrismWeb.CoreComponents.row_answer/1`): a refusal as one, what was done
  as a plain line. A program added or saved is marked where it stands and
  says there its status, why a connect was refused, what the save opened
  and the owner's warnings. A notice is raised only where no row is left
  to answer in: a program removed, or an answer for a row no longer
  listed. An open form has one Cancel beside its solid button; the list of
  what can be added has its own Close, and the header shows no button
  while it is open.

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

  alias CyfrWeb.TypedSecrets
  alias PrismWeb.{McpServersLive, MemoryWords, SetUpComponent, SystemLayer, TerminalComponent}

  @mib 1_048_576

  # The fields the program form folds under Advanced: how its tools are
  # reached (`McpServersLive.reach_fields/1`).
  @advanced ~w(console tool_patterns timeout_ms)

  @placeholder_env "GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token"

  @forms ~w(add program)

  # The events that call off the page's process, one at a time, and so does
  # `add_program` (`free?/2`). While one runs, every control that sends one
  # is drawn disabled, so a press is never dropped unseen.
  @calls ~w(delete toggle_enabled test refresh restart reset_home upgrade set_hosts open set_up)

  # How CYFR talks to a program, as the program form offers it.
  @talks ~w(terminal mcp brain browser)

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe once, at mount — handle_params re-fires on every patch,
    # and PubSub's :duplicate registry would deliver every message twice.
    if connected?(socket) do
      ctx = socket.assigns[:context]
      actor = Sanctum.Context.actor(ctx)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.programs(actor, ctx.user_id))
      send(self(), :memory)
      SetUpComponent.returning(socket)
    end

    socket =
      socket
      |> assign(:page_title, "Programs")
      |> assign(:active_nav, "programs")
      |> assign(:servers, [])
      # Why the last `programs.list` was refused; nil once one answered.
      |> assign(:servers_unread, nil)
      |> assign(:show_add, nil)
      |> assign(:loading, true)
      |> assign(:expanded_name, nil)
      |> assign(:detail, nil)
      |> assign(:form_error, nil)
      # How many refusals have landed under Advanced (`refuse_form/2`).
      |> assign(:advanced_refused, 0)
      |> assign(:prefill, %{})
      # Which of Aqua's browsers the open form adds, prefilled with its
      # definition (`:person` or `:apart`); false for none.
      |> assign(:adding_browser, false)
      # The row whose definition an open form replaces: %{name, epoch,
      # config}, its config as `programs.get` answered it.
      |> assign(:editing, nil)
      # The person's running sessions (`Opus.Programs.running/1`), and
      # whether the last read of them was refused.
      |> assign(:running, [])
      |> assign(:running_unread, false)
      # What of the person's holds memory now, by machine, and the
      # endpoints that have not answered (`Opus.memory/2`); `:unread`
      # until the first read answers, `:unreadable` when the last failed.
      |> assign(:memory, :unread)
      # Whether a terminal this page opens adds the way back to Aqua.
      |> assign(:from_aqua, false)
      # What the page is doing until a call's answer comes; nil when idle.
      # `:calls` is the words of every call that runs, the newest first:
      # one, and an approved change's beside it.
      |> assign(:working, nil)
      |> assign(:calls, [])
      # The row an Update or a Reset folder runs on, `{:upgrade | :reset_home,
      # name}`, which offers nothing else meanwhile; nil when none runs.
      |> assign(:acting, nil)
      # What the last press answered in a row: `%{at: name, kind: :refused |
      # :said, lines: [words]}`, drawn under that row; and the row just
      # added or saved, marked where it stands. Both go at the next press.
      |> assign(:answer, nil)
      |> assign(:made, nil)
      # Each row's last Update line, by the row's id, until the page is
      # opened again.
      |> assign(:lines, %{})
      # The program brain Set up shows (`PrismWeb.SetUpComponent`), the
      # step it opens on, and why its own terminal did not open.
      |> assign(:set_up, nil)
      |> assign(:set_up_start, nil)
      |> assign(:terminal_refused, nil)
      # The row the last press of a terminal in Set up was drawn for.
      |> assign(:terminal_row, nil)
      # The programs asked how they stand, the first one out, each a press's
      # or the page's as it opened (`looked/3`).
      |> assign(:asks, [])
      # The terminal Set up opens, while it is opened: its program, whether
      # it is its own (`:own`) or its sign-in's (`:sign_in`), that kind
      # `{:unwanted, kind}` once the person gave it up as it opened, and
      # what is opened after it.
      |> assign(:opening, nil)
      # The asks, installs and updates of programs that are out, each by its
      # process and its monitor (`Aqua.watch_program/2`).
      |> assign(:watching, [])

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

    {:noreply, socket |> pressed() |> form_closed(show)}
  end

  # A form's own Cancel: an Edit closes; a new program's form closes back
  # to the list of what can be added. Nothing is sent.
  def handle_event("cancel_form", _params, socket) do
    show = if socket.assigns.editing, do: nil, else: "add"

    {:noreply, socket |> pressed() |> form_closed(show)}
  end

  # A program brain's Set up: the window on its steps, or on its sign-in
  # started.
  def handle_event("set_up", %{"program" => name} = params, socket) when is_binary(name) do
    case set_up_program(socket.assigns.servers, name) do
      nil ->
        {:noreply, socket}

      _program ->
        start = SetUpComponent.start(params)
        {:noreply, assign(socket, set_up: name, set_up_start: start, terminal_refused: nil)}
    end
  end

  # What the person has typed and chosen in the program form, kept so
  # every later render draws the form as they left it, all but its env,
  # which the browser keeps and no change carries. An edit's talk is the
  # stored row's, whatever the form sends.
  def handle_event("fill_program", params, socket) do
    fields = ~w(name command talk home disk_mib console tool_patterns timeout_ms)
    fields = if socket.assigns.editing, do: fields -- ["talk"], else: fields

    typed =
      params
      |> Map.take(fields)
      |> Map.put("hosts", host_list(params))

    # A field changed: the form's refusal is no longer about what it holds.
    {:noreply,
     socket
     |> assign(:prefill, Map.merge(socket.assigns.prefill, typed))
     |> assign(:form_error, nil)}
  end

  # The whole definition of an expanded row, in the program form.
  def handle_event("edit", %{"name" => name}, socket) do
    socket = pressed(socket)

    case socket.assigns.detail do
      %{name: ^name, epoch: epoch} = detail ->
        # What an edit sends holds no talk, so what it is compared with
        # holds none either.
        read = Map.delete(config(detail), "talk")
        prefill = edit_prefill(read, detail[:talk])

        {:noreply,
         socket
         |> form_closed("program")
         |> assign(:editing, %{name: name, id: detail[:id], epoch: epoch, config: read})
         |> assign(:prefill, Map.put(prefill, "name", name))}

      _not_read ->
        {:noreply, row_refused(socket, name, "Open the row first, then edit it.")}
    end
  end

  # A new program carries its talk; an edit carries none, since no update
  # writes it. What is wrong with any field but the env is said here, and
  # nothing is sent; the env is opened by the call that saves (`save/4`).
  def handle_event("add_program", params, socket) do
    %{editing: editing} = socket.assigns
    name = form_name(socket, params)

    with {:free, true} <- {:free, free?(socket, name)},
         {:filled, true} <- {:filled, name != "" and trimmed(params, "command") != ""},
         {:ok, program} <- program_config(params),
         {:ok, reach} <- reach(form_talk(socket, params), params, editing) do
      program = Map.put(program, "command", trimmed(params, "command"))

      config = fn env, typed ->
        program
        |> Map.put("env", env)
        |> edited(editing, Map.merge(params, typed))
        |> with_reach(reach)
        |> talk(editing, params)
      end

      {:noreply, socket |> pressed() |> save(name, params, config)}
    else
      {:free, false} ->
        {:noreply, socket}

      {:filled, false} ->
        {:noreply, socket |> pressed() |> not_sent(name, "Name and command are required.")}

      {:error, refusal} ->
        {:noreply, socket |> pressed() |> not_sent(name, refusal)}
    end
  end

  # A program's removal is confirmed first, on the card its owner draws
  # with what goes (`programs.delete`'s confirmation). The press carries
  # the row it was drawn for, by its id, and removes that row alone.
  def handle_event("delete", %{"name" => name, "id" => id}, socket) do
    args = %{"name" => name, "id" => id}

    {:noreply,
     socket
     |> pressed()
     |> call(working({:delete, name}), {:delete, name}, "programs.delete", args)}
  end

  # Enabling starts nothing here, but the details read after it may: a
  # `get` of an enabled row connects it, so the call runs off the page.
  def handle_event("toggle_enabled", %{"name" => name, "enabled" => enabled}, socket) do
    {action, working} =
      if enabled == "true",
        do: {"disable", "Disabling #{name}…"},
        else: {"enable", "Enabling #{name}…"}

    {:noreply,
     socket
     |> pressed()
     |> call(working, {:toggle, name}, Prima.OperationName.name("programs", action), %{
       "name" => name
     })}
  end

  def handle_event("test", %{"name" => name} = params, socket) do
    case SetUpComponent.drawn_row(params) do
      {id, epoch} ->
        args = %{"name" => name, "id" => id, "epoch" => epoch}

        {:noreply,
         socket
         |> pressed()
         |> call("Testing #{name}…", {:test, name}, "programs.test", args)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("refresh", %{"name" => name}, socket) do
    {:noreply,
     socket
     |> pressed()
     |> call("Refreshing #{name}…", {:refresh, name}, "programs.refresh", %{
       "name" => name
     })}
  end

  def handle_event("restart", %{"name" => name}, socket) do
    {:noreply,
     socket
     |> pressed()
     |> call("Restarting #{name}…", {:restart, name}, "programs.restart", %{
       "name" => name
     })}
  end

  def handle_event("toggle_expand", %{"name" => name}, socket) do
    socket = pressed(socket)

    if socket.assigns.expanded_name == name do
      {:noreply, socket |> row_closed() |> assign(:expanded_name, nil) |> assign(:detail, nil)}
    else
      {:noreply, socket |> row_closed() |> expand_server(name)}
    end
  end

  # The row's command on a terminal, followed by the words the person typed.
  def handle_event("open", %{"name" => name} = params, socket) do
    {:noreply, socket |> pressed() |> open_program(name, params)}
  end

  def handle_event("show_terminal", %{"session" => session}, socket),
    do: {:noreply, push_patch(socket, to: terminal_path(socket, session))}

  # The ask and what follows are the owner's words (`programs.reset_home`'s
  # declaration and answer): the page writes none of its own. The card
  # carries the row it was drawn for, by its id, and its confirm resets
  # that row's folder alone.
  def handle_event("ask_reset_home", %{"name" => name, "id" => id}, socket) do
    socket = pressed(socket)

    case Sanctum.Catalog.describe(socket.assigns.context, "programs.reset_home", %{"name" => name}) do
      {:ok, %{sentence: sentence}} ->
        {:noreply,
         SystemLayer.ask(socket, %{
           title: PrismWeb.Ops.asked("programs.reset_home", name).title,
           sentence: sentence,
           label: "Reset",
           event: "reset_home",
           params: %{"name" => name, "id" => id}
         })}

      {:error, reason} ->
        {:noreply,
         row_refused(socket, name, "Failed to reset the folder: #{error_message(reason)}")}
    end
  end

  def handle_event("reset_home", %{"name" => name, "id" => id}, socket) do
    {:noreply,
     socket
     |> assign(:acting, {:reset_home, name})
     |> call("Resetting the folder…", {:reset_home, name}, "programs.reset_home", %{
       "name" => name,
       "id" => id
     })}
  end

  # The program's own updater, for the row as the page read it: its id and
  # epoch go with the press, and a row replaced or changed since runs
  # nothing.
  # Refresh: the program asked how it stands.
  def handle_event("ask_program", %{"program" => name}, socket) when is_binary(name),
    do: {:noreply, looked(socket, name, :press)}

  def handle_event("upgrade", %{"name" => name, "id" => id, "epoch" => epoch}, socket) do
    case Integer.parse(epoch) do
      {epoch, ""} ->
        args = %{"name" => name, "id" => id, "epoch" => epoch}

        {:noreply,
         socket
         |> pressed()
         |> assign(:acting, {:upgrade, name})
         |> call("Updating #{name}…", {:upgrade, id}, "programs.upgrade", args)}

      _unread ->
        {:noreply, socket}
    end
  end

  # A program's network list changes with the rest of its config as it is
  # stored, at the epoch and the row it was read at. The hosts go as a
  # patch: a list typed, or null for a box cleared, every public host; the
  # other patch settings are left out, so they keep what stands. A submit
  # without the box, or with the box as it was drawn, writes nothing.
  def handle_event("set_hosts", %{"name" => name} = params, socket) do
    socket = pressed(socket)
    detail = socket.assigns.detail
    read = config(detail)

    if not Map.has_key?(params, "hosts") or host_list(params) == read["hosts"] do
      {:noreply, row_said(socket, name, ["Nothing changed in '#{name}'."])}
    else
      config =
        read
        |> Map.drop(["hosts", "talk", "tool_patterns", "home_max_bytes"])
        |> Map.put("hosts", host_list(params))

      args = %{
        "name" => name,
        "id" => detail[:id],
        "epoch" => detail[:epoch],
        "config" => config
      }

      {:noreply,
       call(socket, working({:set_hosts, name}), {:set_hosts, name}, "programs.update", args)}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Paint the frame first — refresh_servers probes every server.
    if connected?(socket) do
      send(self(), :load)

      # `?name=` opens a row's Settings, as the MCP servers page's link to a
      # program does. Deferred behind `:load` for the same reason as the
      # list itself.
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
    socket = socket |> refresh_servers() |> assign(:loading, false)
    unsaid = Enum.filter(socket.assigns.servers, &unsaid?/1)
    {:noreply, Enum.reduce(unsaid, socket, &looked(&2, &1.name, :load))}
  end

  def handle_info({:focus, name}, socket) do
    if socket.assigns.expanded_name == name,
      do: {:noreply, socket},
      else: {:noreply, socket |> row_closed() |> expand_server(name)}
  end

  def handle_info({:add_browser, chrome}, socket),
    do: {:noreply, prefill_browser(socket, chrome)}

  # The person's running sessions moved, here or on another surface. They may
  # have changed a program's account on a terminal of it they left, or that
  # ended: the program is asked how it stands, once a page.
  def handle_info(%Cyfr.Bus.Program{account: true, name: name}, socket),
    do: {:noreply, socket |> load_running() |> looked(name, :press)}

  def handle_info(%Cyfr.Bus.Program{}, socket), do: {:noreply, load_running(socket)}

  # What holds memory is read again as often as CYFR asks for it.
  def handle_info(:memory, socket) do
    Process.send_after(self(), :memory, Prima.LocusPool.poll_ms())
    # An ask or an install that ended without its word here is read with it.
    over? = Enum.any?(socket.assigns.watching, fn {pid, _monitor} -> not Process.alive?(pid) end)
    socket = if over?, do: refresh_servers(socket), else: socket

    case Opus.memory(socket.assigns.context, :mine) do
      {:ok, %{machines: machines, unanswered: unanswered}} ->
        {:noreply, assign(socket, :memory, %{machines: machines, unanswered: unanswered})}

      {:error, _unread} ->
        {:noreply, assign(socket, :memory, :unreadable)}
    end
  end

  # A row expanded here and disabled elsewhere has its details read again:
  # a disabled row's `get` starts nothing, so it is read in place.
  def handle_info(%Cyfr.Bus.ProgramRows{}, socket) do
    socket = socket |> refresh_servers() |> looks_moved()
    name = socket.assigns.expanded_name

    case Enum.find(socket.assigns.servers, &(&1[:name] == name)) do
      %{enabled: false} -> {:noreply, expand_server(socket, name)}
      _other -> {:noreply, socket}
    end
  end

  # What Set up asks of the page (`PrismWeb.SetUpComponent`): the
  # program's row made, which the person confirms; the program asked how it
  # stands, by a press or once an install moved it; its own terminal opened
  # in the window, or given up; the window closed, its terminal given up
  # with it. An install runs on when the window closes: the program's row
  # says that it runs, and why it was refused.
  def handle_info({:set_up, :create, name}, socket),
    do: {:noreply, socket |> SetUpComponent.create(name) |> created()}

  def handle_info({:set_up, :ask, name}, socket), do: {:noreply, looked(socket, name, :press)}

  def handle_info({:set_up, :moved, name}, socket),
    do: {:noreply, socket |> refresh_servers() |> look_moved(name)}

  # What the window's install or update did, which the row keeps.
  def handle_info({:set_up, :did, name, words}, socket),
    do: {:noreply, row_said(socket, name, [words])}

  def handle_info({:set_up, :install_refused, name, sentence}, socket),
    do: {:noreply, row_refused(socket, name, sentence)}

  # An ask, an install or an update is over, here or on another screen.
  def handle_info({:DOWN, monitor, :process, pid, _reason} = down, socket) do
    if {pid, monitor} in socket.assigns.watching do
      {:noreply, socket |> refresh_servers() |> looks_moved(true)}
    else
      unexpected(down, socket)
    end
  end

  def handle_info({:set_up, :terminal, name, what, shown}, socket) do
    socket = assign(socket, terminal_refused: nil, terminal_row: shown)
    {:noreply, set_up_terminal(socket, name, what)}
  end

  def handle_info({:set_up, :returned, session}, socket),
    do: {:noreply, SetUpComponent.shown_again(socket, session)}

  def handle_info({:set_up, :detach}, socket),
    do: {:noreply, socket |> terminal_unwanted() |> set_up_detached()}

  def handle_info({:set_up, :close}, socket) do
    {:noreply,
     socket
     |> assign(set_up: nil, set_up_start: nil, terminal_refused: nil)
     |> terminal_unwanted()
     |> set_up_detached()}
  end

  def handle_info(msg, socket), do: unexpected(msg, socket)

  defp unexpected(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  @impl true
  def handle_async({:call, working}, {:ok, {tag, call, outcome}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        ended(socket, working),
        tag,
        &{:noreply, called(&1, call, outcome)}
      )

  # Only the node's shutdown stops a call (`run_to_end/2`), and an answer
  # is taken only through the guard, with the focus it was started under:
  # a stopped call carries none, so nothing is changed for it.
  def handle_async({:call, _working}, {:exit, _reason}, socket), do: {:noreply, socket}

  # The program answered, or did not: what is known of it now is its
  # owner's (`Aqua.known_program/2`), and the next that waits is asked.
  def handle_async({:look, {name, tag}}, _answer, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        socket |> unasked(name) |> next_look(),
        tag,
        &{:noreply, refresh_servers(&1)}
      )

  # ————— a row's call —————

  # The call `working` names has ended: what the page says is what still
  # runs, if anything does.
  defp ended(socket, working) do
    calls = List.delete(socket.assigns.calls, working)
    acting = if calls != [], do: socket.assigns.acting
    assign(socket, calls: calls, working: List.first(calls), acting: acting)
  end

  # The call, off the event and run to its end, then the list read again,
  # and the row it names read again when it is the one expanded. A change
  # a program's definition confirms carries the ask the page holds for it
  # (`PrismWeb.SystemLayer.repeating/2`), and its answer is the layer's to
  # settle (`settle/3`). `dispatch` makes the call when its arguments are
  # not all `args`: what it adds to them stays in the call's own process.
  # An approved change goes beside a call that still runs, each named by its
  # words, so neither's answer takes the other's place: an approved change
  # whose answer never came would leave its card waiting for it.
  defp call(socket, working, answer, tool, args, dispatch \\ &call_tool/4) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    expand = expanded_after(answer)
    repeat = if confirmed?(answer), do: SystemLayer.repeating(socket, answer), else: []

    socket
    |> assign(working: working, calls: [working | List.delete(socket.assigns.calls, working)])
    |> start_async(
      {:call, working},
      fn ->
        outcome =
          run_to_end(ctx.instance, fn ->
            result = dispatch.(ctx, tool, args, repeat)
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

  # The form the browser sends again once the change is confirmed, or none
  # for a change the page repeats itself. It is kept as the person has it
  # when its confirmation ends: it is a whole definition, and the env no
  # more than a line of it.
  defp form_of({:create, _name}, _args), do: {:kept, form_id(nil)}
  defp form_of({:update, _name}, %{"id" => id}), do: {:kept, form_id(%{id: id})}
  defp form_of(_answer, _args), do: nil

  # A row's Edit is a form of its own, so one row's change is never sent
  # from another's form; a new program's stands alone.
  defp form_id(%{id: id}), do: "edit-program-" <> id
  defp form_id(nil), do: "add-program"

  # The program form closes, `show` in its place, and with it what it asked
  # for and waits to be confirmed (`PrismWeb.SystemLayer.form_closed/2`).
  defp form_closed(socket, show) do
    socket
    |> SystemLayer.form_closed(form_id(socket.assigns.editing))
    |> assign(show_add: show, form_error: nil, prefill: %{}, adding_browser: false, editing: nil)
  end

  # A row's Settings close, and an Edit that stands in them.
  defp row_closed(%{assigns: %{editing: %{}}} = socket), do: form_closed(socket, nil)
  defp row_closed(socket), do: socket

  # An Edit is drawn in its row: one whose row the list no longer holds, or
  # whose list could not be read, closes. While a call runs it waits for the
  # answer, which may be its own.
  defp edit_listed(%{assigns: %{editing: %{id: id}, working: nil}} = socket) do
    if Enum.any?(socket.assigns.servers, &(&1[:id] == id)),
      do: socket,
      else: form_closed(socket, nil)
  end

  defp edit_listed(socket), do: socket

  # A save answered closes its own form; another that stands by now is the
  # person's.
  defp saved(%{assigns: %{editing: editing}} = socket, {kind, name}) do
    if {kind, editing[:name]} in [{:update, name}, {:create, nil}],
      do: form_closed(socket, nil),
      else: socket
  end

  # A save that asks after its form was closed has no form to be sent again
  # from.
  defp form_kept(socket, {:kept, form}) do
    %{show_add: show, editing: editing} = socket.assigns

    if show == "program" and form_id(editing) == form,
      do: socket,
      else: SystemLayer.form_closed(socket, form)
  end

  defp form_kept(socket, nil), do: socket

  # What the page says while a change's call runs.
  defp working({:create, name}), do: "Adding #{name}…"
  defp working({:open, name}), do: "Opening #{name}…"
  defp working({:update, name}), do: "Saving #{name}…"
  defp working({:set_hosts, name}), do: "Saving #{name}'s hosts…"
  defp working({:delete, name}), do: "Removing #{name}…"

  # The person confirmed a change the page asked for: it is made again,
  # once, naming the confirmation.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:set_up_create, name} = tag, tool, args, socket),
    do:
      {:noreply,
       socket |> assign(:set_up, name) |> SetUpComponent.create(tag, tool, args) |> created()}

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
    socket = put_servers(socket, servers)

    # The row it read, only while that is still the one open: another's
    # Settings, and an Edit in them, stay as the person has them.
    socket =
      if is_map(detail) and expanded_after(answer) == socket.assigns.expanded_name,
        do: expanded(socket, socket.assigns.expanded_name, detail),
        else: socket

    socket |> settle(call, result) |> edit_listed()
  end

  # A change that may need confirming is the system layer's to settle: it
  # shows the confirmation the change asked for, and the page answers
  # once it was made or refused. What the program form saves is sent again
  # by the browser, which holds the env: the page holds no change to repeat.
  # A form whose env was not sent on says why under it.
  defp settle(socket, {{kind, name} = answer, _tool, _args}, {:error, {:form, refusal}}) do
    {_released, socket} = SystemLayer.release(socket, answer, :form_unreadable)

    case refusal do
      :unchanged -> unchanged(socket, name)
      {_field, words} -> form_refused(socket, kind, name, words, refusal)
    end
  end

  defp settle(socket, {answer, tool, args}, result) do
    if confirmed?(answer) do
      form = form_of(answer, args)

      case SystemLayer.answer(socket, answer, tool, args, result, form: form) do
        {:ok, value, socket} -> answered(socket, answer, {:ok, value})
        {:error, reason, socket} -> answered(socket, answer, {:error, reason})
        {:asked, socket} -> socket |> assign(:form_error, nil) |> form_kept(form)
      end
    else
      answered(socket, answer, result)
    end
  end

  defp answered(socket, {:test, name}, {:ok, result}),
    do: row_said(socket, name, ["Test #{name}: #{result[:status] || "unknown"}"])

  # A failed probe is the owner's refusal, in its own words.
  defp answered(socket, {:test, name}, {:error, reason}),
    do: row_refused(socket, name, "Test #{name}: #{error_message(reason)}")

  defp answered(socket, {:refresh, name}, {:ok, _}),
    do: row_said(socket, name, ["Refreshed #{name}."])

  defp answered(socket, {:refresh, name}, {:error, reason}),
    do: row_refused(socket, name, "Refresh failed: #{error_message(reason)}")

  # A restart moved the epoch whatever followed: one whose program is not
  # ready says so, with the owner's reason.
  defp answered(socket, {:restart, name}, {:ok, %{error: reason, epoch: epoch}})
       when is_binary(reason),
       do:
         row_refused(
           socket,
           name,
           "Restarted #{name} at epoch #{epoch}, but it is not ready: #{reason}"
         )

  defp answered(socket, {:restart, name}, {:ok, result}),
    do: row_said(socket, name, ["Restarted #{name}: #{result[:status] || "unknown"}"])

  defp answered(socket, {:restart, name}, {:error, reason}),
    do: row_refused(socket, name, "Restart failed: #{error_message(reason)}")

  # A folder reset answers in the row whose Reset folder was pressed,
  # which the call carries, whatever row is open by then.
  # The row is named as the person knows it, never by its id.
  defp answered(socket, {:reset_home, name}, {:ok, %{emptied: _whose}}),
    do: row_said(socket, name, ["Reset #{name}'s folder."])

  defp answered(socket, {:reset_home, name}, {:error, reason}),
    do: row_refused(socket, name, "Reset failed: #{error_message(reason)}")

  # An Update's one line, on its own row.
  defp answered(socket, {:upgrade, id}, {:ok, %{change: _change} = did}) do
    update_line(socket, id, SetUpComponent.did_words(socket.assigns.context, did))
  end

  defp answered(socket, {:upgrade, id}, {:error, reason}),
    do: update_line(socket, id, error_message(reason))

  defp answered(socket, {:set_hosts, name}, {:ok, result}),
    do:
      socket
      |> assign(:made, name)
      |> row_said(name, [
        McpServersLive.with_widened(
          "The program's hosts are saved; its next start resolves them.",
          result
        )
      ])

  defp answered(socket, {:set_hosts, name}, {:error, reason}),
    do: row_refused(socket, name, "Saving the hosts failed: #{error_message(reason)}")

  # A disable says what it ended, as the owner answered it, and names each
  # session that did not confirm its end; a toggle that changed nothing,
  # or ended nothing, says nothing more.
  defp answered(socket, {:toggle, name}, {:ok, %{unconfirmed: [_ | _] = unconfirmed} = result}),
    do:
      row_said(socket, name, [
        "Disabled #{name}: it ended #{ended_words(result[:ended] || [])}; " <>
          "#{ended_words(unconfirmed)} did not answer in time, so not confirmed ended: " <>
          Enum.map_join(unconfirmed, ", ", & &1.session) <> "."
      ])

  defp answered(socket, {:toggle, name}, {:ok, %{ended: [_ | _] = ended}}),
    do: row_said(socket, name, ["Disabled #{name}: it ended #{ended_words(ended)}."])

  defp answered(socket, {:toggle, _name}, {:ok, _}), do: socket

  defp answered(socket, {:delete, name}, {:ok, _}) do
    expanded_name =
      if socket.assigns.expanded_name == name, do: nil, else: socket.assigns.expanded_name

    socket
    |> assign(:expanded_name, expanded_name)
    |> assign(:detail, if(expanded_name == nil, do: nil, else: socket.assigns.detail))
    |> put_flash(:info, "'#{name}' removed.")
  end

  defp answered(socket, {:delete, name}, {:error, reason}),
    do: row_refused(socket, name, "Failed to remove: #{error_message(reason)}")

  defp answered(socket, {:toggle, name}, {:error, reason}),
    do: row_refused(socket, name, "Failed: #{error_message(reason)}")

  defp answered(socket, {:update, name}, {:ok, result}) do
    socket |> saved({:update, name}) |> done(name, "saved", result)
  end

  defp answered(socket, {:update, name}, {:error, reason}),
    do: form_refused(socket, :update, name, "Failed to save: #{error_message(reason)}")

  defp answered(socket, {:create, name}, {:ok, result}) do
    socket |> saved({:create, name}) |> done(name, "added", result)
  end

  defp answered(socket, {:open, _name}, {:ok, %{session: session}}),
    do: push_patch(socket, to: terminal_path(socket, session))

  defp answered(socket, {:set_up_terminal, name}, result),
    do: set_up_answered(socket, name, result)

  defp answered(socket, {:open, name}, {:error, :words_unread}),
    do: row_refused(socket, name, "The words after the command do not read.")

  defp answered(socket, {:open, name}, {:error, {:not_arrived, field}}) do
    answer = %{at: name, kind: :refused, field: field, lines: [TypedSecrets.not_arrived()]}
    assign(socket, :answer, answer)
  end

  defp answered(socket, {:open, name}, {:error, reason}),
    do: row_refused(socket, name, "Failed to open #{name}: #{error_message(reason)}")

  defp answered(socket, {:create, name}, {:error, reason}),
    do: form_refused(socket, :create, name, "Failed to add: #{error_message(reason)}")

  defp answered(socket, _adding, {:error, reason}),
    do: assign(socket, :form_error, "Failed to add: #{error_message(reason)}")

  # A form's refusal is said under it while it stands: a save's under the
  # Edit of the row it saved, an add's under the form that adds. Closed
  # since, or another row's by now, it is said in the row, or in a notice
  # where no such row is listed.
  defp form_refused(socket, kind, name, words, refusal \\ nil)

  defp form_refused(
         %{assigns: %{editing: %{name: name}}} = socket,
         :update,
         name,
         words,
         refusal
       ),
       do: refuse_form(socket, refusal || McpServersLive.refusal(words))

  # The browser's form has none of the reach fields: its refusal is its own.
  defp form_refused(
         %{assigns: %{editing: nil, show_add: "program"}} = socket,
         :create,
         _name,
         words,
         refusal
       ) do
    if socket.assigns.adding_browser,
      do: assign(socket, :form_error, words),
      else: refuse_form(socket, refusal || McpServersLive.refusal(words))
  end

  defp form_refused(socket, _kind, name, words, _refusal), do: row_refused(socket, name, words)

  # The program form's refusal: the form's own (its words), or one about
  # a field, `{field, words}`, drawn under that field. One about a field
  # Advanced holds is counted, so the fold it opens is a new one each time
  # (`advanced_id/1`): a fold the person closed since the last refusal
  # opens again for this one.
  defp refuse_form(socket, {field, _words} = refusal) when field in @advanced do
    socket
    |> assign(:form_error, refusal)
    |> update(:advanced_refused, &(&1 + 1))
  end

  defp refuse_form(socket, refusal), do: assign(socket, :form_error, refusal)

  defp advanced_id(0), do: "program-advanced"
  defp advanced_id(refused), do: "program-advanced-#{refused}"

  defp advanced_refused?({field, _words}), do: field in @advanced
  defp advanced_refused?(_none_or_the_forms_own), do: false

  defp update_line(socket, id, line),
    do: assign(socket, :lines, Map.put(socket.assigns.lines, id, line))

  # ————— defining a row —————

  # A new row, or the whole definition of the row the form edits; a
  # definition the form leaves as it was read is not written at all. A
  # secret can be typed into the env, whatever it is for, so it is opened
  # (`CyfrWeb.TypedSecrets`), read and handed on in the call's own process;
  # `config` makes the definition of the env read and of what the form's
  # boxes held.
  defp save(socket, name, params, config) do
    %{editing: editing} = socket.assigns
    page = TypedSecrets.page(socket)

    saved = fn ctx, tool, args, repeat ->
      opened =
        TypedSecrets.open(page, params, fn typed ->
          with {:ok, env} <- parse_env(typed["env"] || "") do
            case {config.(env, typed), editing} do
              {read, %{config: read}} ->
                {:error, {:form, :unchanged}}

              {config, editing} ->
                config = if editing, do: patched(config, editing), else: config
                call_tool(ctx, tool, Map.put(args, "config", config), repeat)
            end
          end
        end)

      with {:error, {:not_arrived, field}} <- opened,
           do: {:error, {:form, {field, TypedSecrets.not_arrived()}}}
    end

    case editing do
      nil ->
        args = %{"name" => name}
        call(socket, working({:create, name}), {:create, name}, "programs.create", args, saved)

      %{epoch: epoch} ->
        args = %{"name" => name, "id" => editing[:id], "epoch" => epoch}
        call(socket, working({:update, name}), {:update, name}, "programs.update", args, saved)
    end
  end

  # The change the program form saves, as it stands.
  defp saving(socket, name), do: {if(socket.assigns.editing, do: :update, else: :create), name}

  # Whether the form is saved now: a press waits for the call that runs, but
  # a form whose confirmation the page holds goes beside it, since the
  # browser sends an approved form once. Never beside its own save.
  defp free?(%{assigns: %{working: nil}}, _name), do: true

  defp free?(%{assigns: %{calls: calls}} = socket, name) do
    change = saving(socket, name)
    SystemLayer.repeating(socket, change) != [] and working(change) not in calls
  end

  # The form is refused before anything is sent. A confirmation held for it,
  # whose form the browser sent again, is let go.
  defp not_sent(socket, name, refusal) do
    {_released, socket} = SystemLayer.release(socket, saving(socket, name), :form_unreadable)
    refuse_form(socket, refusal)
  end

  defp unchanged(socket, name) do
    socket |> saved({:update, name}) |> row_said(name, ["Nothing changed in '#{name}'."])
  end

  defp ended_words([]), do: "no session"
  defp ended_words([_one]), do: "one session"
  defp ended_words(ended), do: "#{length(ended)} sessions"

  # An edit's definition: the one it read, with each member whose control
  # the submit carried and the person changed. A control the submit does
  # not carry leaves its member as read, never cleared; one emptied is
  # cleared. Every member the form does not show (for a program whose talk
  # is not mcp, the timeout, the tool patterns and console reach) is kept
  # as read, and its talk is never sent again. A new program's is the
  # form's whole.
  @controls %{
    "command" => "command",
    "env" => "env",
    "home" => "home",
    "home_max_bytes" => "disk_mib",
    "hosts" => "hosts"
  }

  defp edited(program, nil, _params), do: program

  defp edited(program, %{config: read}, params) do
    Enum.reduce(@controls, read, fn {member, control}, config ->
      value = Map.get(program, member)

      if Map.has_key?(params, control) and value != Map.get(read, member),
        do: Map.put(config, member, value),
        else: config
    end)
  end

  # An edit sends the settings an update takes as a patch against what it
  # read (`McpServersLive.patch/3`): one left as read is left out, one
  # cleared is null, the default its box names.
  defp patched(config, %{config: read}),
    do: McpServersLive.patch(config, read, ~w(hosts tool_patterns home_max_bytes))

  # An edit keeps the row's name: an update names the row it replaces.
  defp form_name(%{assigns: %{editing: %{name: name}}}, _params), do: name
  defp form_name(_socket, params), do: trimmed(params, "name")

  # What the program form holds for an edit: the row's settings, and its
  # talk, which it shows and does not send.
  defp edit_prefill(config, talk) do
    config
    |> McpServersLive.reach_prefill()
    |> Map.merge(%{
      "command" => config["command"],
      "env" => Enum.map_join(Enum.sort(config["env"] || %{}), "\n", fn {k, v} -> "#{k}=#{v}" end),
      "talk" => talk,
      "home" => config["home"],
      "disk_mib" => mib_text(config["home_max_bytes"]),
      "hosts" => config["hosts"]
    })
  end

  # The talk the form's program has: an edit's as it was read, a new one's
  # as chosen, mcp unless one of the four.
  defp form_talk(%{assigns: %{editing: %{}, prefill: prefill}}, _params), do: prefill["talk"]

  defp form_talk(_socket, params),
    do: if(params["talk"] in @talks, do: params["talk"], else: "mcp")

  # How a program whose talk is mcp is reached (`McpServersLive.reach/2`,
  # against the config an edit read), which the form offers for it alone;
  # nil for another talk, whose stored reach an edit keeps.
  defp reach("mcp", params, %{config: read}), do: McpServersLive.reach(params, read)
  defp reach("mcp", params, nil), do: McpServersLive.reach(params, %{})
  defp reach(_talk, _params, _editing), do: {:ok, nil}

  defp with_reach(config, nil), do: config
  defp with_reach(config, reach), do: McpServersLive.with_reach(config, reach)

  # A new program's talk, one of the four, mcp unless chosen; an edit's
  # config carries none.
  defp talk(config, nil, params),
    do: Map.put(config, "talk", if(params["talk"] in @talks, do: params["talk"], else: "mcp"))

  defp talk(config, _editing, _params), do: config

  # A bound as its field shows it: whole MiB, or its exact bytes, so a
  # save leaves it as it was.
  defp mib_text(bytes) when is_integer(bytes) and rem(bytes, @mib) == 0,
    do: Integer.to_string(div(bytes, @mib))

  defp mib_text(bytes) when is_integer(bytes), do: "#{bytes} bytes"
  defp mib_text(_bytes), do: nil

  # The program form's settings but its env: the home, a kept home's disk
  # bound in MiB and the hosts. Only what is set is sent.
  defp program_config(params) do
    with {:ok, disk} <- mib(params, "disk_mib", "Storage limit") do
      home = if params["home"] == "kept", do: "kept", else: "scratch"

      {:ok,
       %{"home" => home}
       |> put_present("home_max_bytes", if(home == "kept", do: disk))
       |> put_present("hosts", host_list(params))}
    end
  end

  # What a list of hosts takes from the one program whose sessions
  # share with the person's others, a brain with a kept folder.
  defp hosts_apart(assigns) do
    ~H"""
    <p
      :if={@talk == "brain" and @home == "kept"}
      class="mt-1 max-w-prose-line text-note text-text-muted"
      data-test="hosts-apart"
    >
      With hosts listed, its sessions share no local servers or temporary files with each other or with your other programs.
    </p>
    """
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
            {:error,
             {key, "#{what} is a whole number of MiB, or of bytes followed by \"bytes\"."}}
        end
    end
  end

  # A row added or saved is marked where it stands, and what its answer
  # says beyond that is said in the row: its status, why it is not ready,
  # what the save opened that the row held closed (a save's `widened`),
  # and the owner's warnings.
  defp done(socket, name, done, result) do
    warnings = if match?([_ | _], result[:warnings]), do: result.warnings, else: []
    widened = if done == "saved", do: result, else: %{}
    socket = assign(socket, :made, name)

    case result do
      %{error: sentence} when is_binary(sentence) ->
        line = McpServersLive.with_widened("'#{name}' #{done} — #{sentence}", widened)
        row_answer(socket, name, :refused, [line | warnings])

      _ready ->
        line =
          McpServersLive.with_widened(
            "'#{name}' #{done} (#{result[:status] || "saved"}).",
            widened
          )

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
    if Enum.any?(socket.assigns.servers, &(&1[:name] == name)) do
      assign(socket, :answer, %{at: name, kind: kind, lines: lines})
    else
      put_flash(socket, if(kind == :refused, do: :error, else: :info), Enum.join(lines, " "))
    end
  end

  # One `NAME=value` per line; blank lines are skipped. A line that does not
  # read, or that its owner does not take (`Definition.setting_refusal/2`), is
  # named by its number, never its content: a secret pasted without a name
  # may be all of it, and one that ends in `=` reads as a name.
  defp parse_env(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _number} -> String.trim(line) == "" end)
    |> Enum.reduce_while({:ok, %{}}, fn {line, number}, {:ok, env} ->
      case line |> String.trim() |> String.split("=", parts: 2) do
        [name, value] when name != "" ->
          {name, value} = {String.trim(name), String.trim(value)}

          case Opus.Programs.Definition.setting_refusal(name, value) do
            nil -> {:cont, {:ok, Map.put(env, name, value)}}
            why -> {:halt, env_refused("Line #{number} #{why}.")}
          end

        _ ->
          {:halt, env_refused("Each env line is NAME=value, and line #{number} is not.")}
      end
    end)
  end

  defp env_refused(words), do: {:error, {:form, {"env", words}}}

  # ————— Aqua's browsers —————

  # The program form, prefilled with the definition of Aqua's browser
  # `chrome`, the person's or the second (`Opus.Programs.Definition.browser/0`):
  # the driver's command, its talk browser, in a kept folder of its bound, under that
  # browser's name. Adding it asks the
  # person to confirm the program, as any program's addition does; a
  # command changed here is not the browser.
  defp prefill_browser(socket, chrome) do
    browser = Opus.Programs.Definition.browser()

    socket
    |> form_closed("program")
    |> assign(:adding_browser, chrome)
    |> assign(:prefill, %{
      "talk" => browser["talk"],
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
  #
  # The words that follow the command may be a password, so they are
  # opened (`CyfrWeb.TypedSecrets`) in the call's own process and handed
  # on from there: the page never holds them.
  defp open_program(socket, name, params) do
    page = TypedSecrets.page(socket)
    args = %{"name" => name, "rows" => 24, "cols" => 80}

    # The row the press was drawn for, its button's or its form's: another by
    # then is refused.
    args =
      case SetUpComponent.drawn_row(params["drawn"] || params) do
        {id, epoch} -> Map.merge(args, %{"id" => id, "epoch" => epoch})
        nil -> args
      end

    opened = fn ctx, tool, args, repeat ->
      TypedSecrets.open(page, params, fn typed ->
        case words(typed["terminal_args"] || "") do
          {:ok, words} -> call_tool(ctx, tool, Map.put(args, "terminal_args", words), repeat)
          :error -> {:error, :words_unread}
        end
      end)
    end

    call(socket, working({:open, name}), {:open, name}, "programs.open", args, opened)
  end

  # The words a person typed after the command, split as a shell splits
  # them, quotes kept together.
  defp words(text) do
    {:ok, OptionParser.split(text)}
  rescue
    _unbalanced -> :error
  end

  # The address of a terminal shown, whose end brings the browser to its frame:
  # it stands above the list, out of sight of a row further down.
  defp terminal_path(socket, session) do
    query =
      if socket.assigns.from_aqua,
        do: %{"terminal" => session, "from" => "aqua"},
        else: %{"terminal" => session}

    PrismWeb.Focus.path(
      socket.assigns.athanor_route,
      "/programs?" <> URI.encode_query(query) <> "#terminal"
    )
  end

  # The frame for `session`: the one shown before is detached, and this
  # one is attached once its hook stands (`terminal_ready`).
  defp show_terminal(%{assigns: %{terminal: %{session: session}}} = socket, session), do: socket

  defp show_terminal(socket, session) do
    # Only Aqua's Tool Permissions sends a person here, to add a browser.
    back =
      if socket.assigns.from_aqua,
        do: PrismWeb.Nav.href(PrismWeb.Nav.address("aqua_tools"), socket.assigns.athanor_route)

    # The frame's label only: a read that fails names it "program".
    sessions =
      case Opus.Programs.running(socket.assigns.context) do
        {:ok, running} -> running
        {:error, _unanswered} -> []
      end

    {name, opened_at} =
      Enum.find_value(sessions, {"program", nil}, fn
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
  # program it was of is asked by its own notice (`Cyfr.Bus.Program`).
  @impl PrismWeb.TerminalComponent
  def terminal_ended(socket, %{panel: "set-up"} = terminal),
    do: socket |> SetUpComponent.terminal_left(terminal) |> load_running()

  def terminal_ended(socket, _ended), do: load_running(socket)

  # The program asked how it stands (`SetUpComponent.status/2`), off the
  # page's process, one at a time: a press before what the page asks as it
  # opens, and one that is asked or waits not again. While a press's is out
  # or waits its row and its window read Checking….
  defp looked(socket, name, by) do
    asks = socket.assigns.asks
    {out, waiting} = Enum.split(asks, 1)

    cond do
      by == :load and List.keymember?(asks, name, 0) ->
        socket

      asks == [] ->
        socket |> assign(:asks, [{name, by}]) |> next_look() |> marked()

      List.keymember?(out, name, 0) ->
        socket |> assign(:asks, [{name, :again} | waiting]) |> marked()

      true ->
        waiting = List.keydelete(waiting, name, 0)
        waiting = if by == :press, do: [{name, by} | waiting], else: waiting ++ [{name, by}]
        socket |> assign(:asks, out ++ waiting) |> marked()
    end
  end

  # Whether a brain's program that is on is asked as the page opens: no
  # status has said how it stands since something changed it, or the last
  # one did not answer (`Opus.Brain.known/3`).
  defp unsaid?(%{brain: %{known: %{unsaid: true}}, enabled: enabled}), do: enabled != false
  defp unsaid?(_server), do: false

  # The ask out ended. One pressed for again meanwhile is served by it,
  # answered or not, unless the account may have changed since it was asked.
  defp unasked(%{assigns: %{asks: [{name, by} | waiting]}} = socket, name) do
    known = Aqua.known_program(socket.assigns.context, %{"program" => name})
    again = if by == :again and :account in known.old, do: [{name, :press}], else: []
    assign(socket, :asks, again ++ waiting)
  end

  defp unasked(socket, name), do: update(socket, :asks, &List.keydelete(&1, name, 0))

  # The first that waits is asked, once none is out.
  defp next_look(%{assigns: %{asks: [{name, _by} | _waiting]}} = socket) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    start_async(
      socket,
      {:look, {name, tag}},
      fn ->
        run_to_end(ctx.instance, fn ->
          answer = SetUpComponent.status(ctx, name)

          if SetUpComponent.unnamed?(ctx, name),
            do: Aqua.program_listing(ctx, %{"program" => name})

          answer
        end)
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp next_look(socket), do: socket

  # Each program that something changed since a status last said how it
  # stands, an update or a turn's news of its account: asked once, whichever
  # word of it came first. One that did not answer is asked at a press, and
  # one of which nothing was ever said, a row still to be installed, only
  # once an install of it is `over?`, however it ended.
  defp looks_moved(socket, over? \\ false) do
    names = for %{brain: %{}, name: name} <- socket.assigns.servers, do: name
    Enum.reduce(names, socket, &look_moved(&2, &1, over?))
  end

  defp look_moved(socket, name, over? \\ false) do
    server = Enum.find(socket.assigns.servers, &(&1[:name] == name))

    if server && unsaid?(server) &&
         match?(%{unanswered: nil, program: p} when over? or p != nil, server.brain.known) &&
         not List.keymember?(socket.assigns.asks, name, 0),
       do: looked(socket, name, :press),
       else: socket
  end

  defp marked(socket), do: update(socket, :servers, &being_asked(&1, socket.assigns.asks))

  # The list, each program with whether it is said to be asked: a press's
  # ask, and any of one nothing is known of.
  defp being_asked(servers, asks) do
    Enum.map(servers, fn
      %{name: name, brain: %{known: known} = brain} = server ->
        nothing? = known.program == nil and known.unanswered == nil
        by = with {_name, by} <- List.keyfind(asks, name, 0), do: by
        asking? = by in [:press, :again] or (nothing? and (by != nil or known.asking))
        %{server | brain: %{brain | known: %{known | asking: asking?}}}

      server ->
        server
    end)
  end

  # Set up's own terminal of the program: the owner attaches the person's
  # running one or starts one (`programs.open`'s `reuse`), so one kept
  # folder never runs two of it from Set up, whichever screen asked; its
  # sign-in's is always one of its own (`SetUpComponent.open_terminal/4`).
  # One is opened at a time: what is asked while one opens is opened after
  # it, but for the program's own asked for again, which that one is.
  defp set_up_terminal(socket, name, what) do
    if opening?(socket) do
      {opened, how, _next} = socket.assigns.opening

      if {opened, opened_as(how), what} == {name, :own, :own},
        do: assign(socket, :opening, {name, :own, nil}),
        else: assign(socket, :opening, {opened, {:unwanted, opened_as(how)}, {name, what}})
    else
      shown = socket.assigns.terminal_row

      socket
      |> assign(:opening, {name, what, nil})
      |> call(
        working({:open, name}),
        {:set_up_terminal, name},
        "programs.open",
        %{},
        fn ctx, _tool, _args, _repeat -> SetUpComponent.open_terminal(ctx, name, what, shown) end
      )
    end
  end

  defp opened_as({:unwanted, what}), do: what
  defp opened_as(what), do: what

  # Whether that open is still out: an answer of a focus the person left
  # never comes.
  defp opening?(%{assigns: %{opening: {name, _how, _next}, calls: calls}}),
    do: working({:open, name}) in calls

  defp opening?(_socket), do: false

  # The person gave up the terminal still to open, which is not shown
  # (`set_up_answered/3`). A sign-in is its owner's to end, whether this page
  # stays or goes (`Opus.Programs.end_sign_in/2`).
  defp terminal_unwanted(%{assigns: %{opening: {name, how, _next}}} = socket) do
    if how == :sign_in, do: :ok = Opus.Programs.end_sign_in(socket.assigns.context, name)
    assign(socket, :opening, {name, {:unwanted, opened_as(how)}, nil})
  end

  defp terminal_unwanted(socket), do: socket

  # The open Set up asked for answered: shown in the window, or said there
  # why it did not open. One the person gave up as it opened never becomes the
  # page's terminal, and is ended.
  defp set_up_answered(%{assigns: %{opening: {name, how, next}}} = socket, name, result) do
    socket = assign(socket, :opening, nil)

    socket =
      case {how, result} do
        {{:unwanted, _what}, result} ->
          SetUpComponent.unshown(socket, result)

        {what, {:ok, %{session: session}}} ->
          TerminalComponent.show(socket, SetUpComponent.shown_terminal(name, what, session))

        {_what, {:error, reason}} ->
          assign(socket, :terminal_refused, error_message(reason))
      end

    case next do
      {after_it, what} -> set_up_terminal(socket, after_it, what)
      nil -> socket
    end
  end

  defp set_up_answered(socket, _name, _result), do: socket

  # Set up's terminal given up. Its sign-in's is ended. From its own the page detaches,
  # which ends nothing.
  defp set_up_detached(
         %{assigns: %{terminal: %{panel: "set-up", sign_in: true, ended: nil}}} = socket
       ),
       do: TerminalComponent.close(socket)

  defp set_up_detached(%{assigns: %{terminal: %{panel: "set-up"}}} = socket),
    do: TerminalComponent.detach(socket)

  defp set_up_detached(socket), do: socket

  @impl PrismWeb.TerminalComponent
  def terminal_dismissed(socket),
    do: push_patch(socket, to: PrismWeb.Focus.path(socket.assigns.athanor_route, "/programs"))

  # Running sessions that cannot be read are said to be so, never listed
  # as none.
  defp load_running(socket) do
    if connected?(socket) do
      case Opus.Programs.running(socket.assigns.context) do
        {:ok, running} -> assign(socket, running: running, running_unread: false)
        {:error, _unanswered} -> assign(socket, running: [], running_unread: true)
      end
    else
      socket
    end
  end

  # ————— reading —————

  defp expand_server(socket, name), do: expanded(socket, name, detail(socket, name))

  defp detail(socket_or_ctx, name) do
    case call_tool(socket_or_ctx, "programs.get", %{"name" => name}) do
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

  defp refresh_servers(socket), do: socket |> put_servers(servers(socket)) |> edit_listed()

  # A refused list is not an empty one: the page says it could not be
  # read, with the owner's reason, and lists nothing.
  defp put_servers(socket, {servers, unread}),
    do:
      socket
      |> assign(servers: being_asked(servers, socket.assigns.asks), servers_unread: unread)
      |> watch_programs()

  # Each ask, install and update out of a listed brain's program, whoever began
  # it, watched to its end.
  defp watch_programs(%{assigns: %{watching: watched}} = socket) do
    for {_pid, monitor} <- watched, do: Process.demonitor(monitor, [:flush])

    watching =
      for %{brain: %{}, name: name} <- socket.assigns.servers,
          {_what, watch} <- Aqua.watch_program(socket.assigns.context, %{"program" => name}),
          do: watch

    assign(socket, :watching, watching)
  end

  defp servers(socket_or_ctx) do
    case call_tool(socket_or_ctx, "programs.list", %{}) do
      {:ok, %{programs: list}} -> {with_brains(context(socket_or_ctx), list), nil}
      {:error, reason} -> {[], error_message(reason)}
    end
  end

  defp context(%Sanctum.Context{} = ctx), do: ctx
  defp context(socket), do: socket.assigns.context

  # Each brain's row in `list` (`programs.list`'s `brain`) with
  # `:brain`: its id and epoch as listed, which its Update carries, what is
  # known of its program (`Aqua.known_program/2`, which asks it nothing),
  # its crew and which of them Aqua runs on.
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
          known: known,
          crew: names,
          runs_on: if(runs_on in names, do: runs_on)
        })

      server ->
        Map.delete(server, :brain)
    end)
  end

  # The enabled crew members' names by the program each names, as the
  # `aqua` tool lists them, and the member Aqua runs on; none when they
  # cannot be read.
  defp crew(ctx) do
    case call_tool(ctx, "aqua.list", %{"detail" => true}) do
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
      |> assign(:placeholder_env, @placeholder_env)
      |> assign(
        :set_up_program,
        assigns.set_up && set_up_program(assigns.servers, assigns.set_up)
      )
      |> assign(:set_up_facts, assigns.set_up && set_up_facts(assigns, assigns.set_up))

    ~H"""
    <div id="programs-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header
        title="Programs"
        explain="What your crew members run and the terminals you open: each program installed on this CYFR, signed in and running."
      >
        <:actions>
          <%!-- With no program the list of what can be added is the page
               itself (`choosing?/1`), so nothing opens or closes it. --%>
          <%!-- Open, the list has its own Close; and with a row's Edit
               open the header offers nothing: one form at a time. --%>
          <.button
            :if={!none?(assigns) and !adding?(assigns) and !@editing}
            phx-click="toggle_add"
            phx-value-form="add"
            data-test="add-a-program"
          >
            Add a program
          </.button>
        </:actions>
      </.page_header>

      <p
        :if={@working}
        role="status"
        data-test="programs-working"
        class="waits text-read text-text-secondary"
      >
        {@working}
      </p>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />

      <%!-- Show's address ends in this id, so the browser moves to the
           terminal it shows, once it is drawn when it was not there yet. Set
           up's own terminal is drawn in its window. --%>
      <div
        :if={@terminal && @terminal[:panel] != "set-up"}
        id="terminal"
        class="scroll-mt-4"
        phx-mounted={Phoenix.LiveView.JS.dispatch("phx:to-section")}
      >
        <TerminalComponent.frame terminal={@terminal} />
      </div>

      <%!-- What can be added, above the list: opened by Add a program, and
           standing by itself while there is no program yet. Opened by a
           press, its first control takes focus, which brings it into view,
           as Set up's "Use an API key instead" brings #aqua-keys; opened for
           Aqua's browser, the browser's form's. --%>
      <section
        :if={choosing?(assigns)}
        id="add-a-program"
        phx-mounted={
          cond do
            @adding_browser -> Phoenix.LiveView.JS.focus_first(to: "#add-program")
            @show_add -> Phoenix.LiveView.JS.focus_first()
            true -> nil
          end
        }
      >
        <.part
          title="Add a program"
          explain="CYFR knows how these run. Set up installs and signs in; it asks you to confirm once."
        >
          <:actions>
            <%!-- Standing in an empty list's place there is nothing to close. --%>
            <.button
              :if={!none?(assigns)}
              variant="ghost"
              size="sm"
              phx-click="toggle_add"
              phx-value-form="add"
              data-test="add-close"
            >
              Close
            </.button>
          </:actions>
          <div class="divide-y divide-border-default border-t border-border-default">
            <div
              :for={brain <- unlisted(@servers)}
              class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 py-3 @xl:grid-cols-[12rem_minmax(0,1fr)_auto]"
              data-test="known-program"
              data-name={brain.name}
            >
              <span class="text-read font-medium text-text-primary">{brain.title}</span>
              <span class="order-last col-span-2 text-note text-text-secondary @xl:order-none @xl:col-span-1">
                {SetUpComponent.terminal_only(brain) || SetUpComponent.need(brain)}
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
            <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 py-3 @xl:grid-cols-[12rem_minmax(0,1fr)_auto]">
              <span class="text-read font-medium text-text-primary">Run your own command</span>
              <span class="order-last col-span-2 text-note text-text-secondary @xl:order-none @xl:col-span-1">
                a program CYFR does not know: you give its command and what it may reach
              </span>
              <%!-- Open, the form has its own Cancel. --%>
              <.button
                :if={@show_add != "program"}
                variant="secondary"
                size="sm"
                phx-click="toggle_add"
                phx-value-form="program"
                data-test="own-program"
              >
                Set up
              </.button>
            </div>
            <div :if={@show_add == "program"} class="py-4">
              <.program_form
                prefill={@prefill}
                editing={nil}
                adding_browser={@adding_browser}
                form_error={@form_error}
                advanced_refused={@advanced_refused}
                working={@working}
                placeholder_env={@placeholder_env}
              />
            </div>
          </div>
        </.part>
      </section>

      <.card :if={!none?(assigns) or @running_unread}>
        <.live_loading :if={@loading} />
        <p
          :if={!@loading && @servers_unread}
          class="py-8 text-read text-status-error"
          data-test="programs-unread"
        >
          Programs could not be read: {@servers_unread}
        </p>
        <p :if={@running_unread} class="py-2 text-read text-status-error" data-test="running-unread">
          Your running sessions could not be read.
        </p>
        <div :if={!@loading && @servers != []}>
          <table
            class="block w-full divide-y divide-border-default @4xl:table @4xl:min-w-full"
            id="programs"
          >
            <%!-- A table only while the page (its main, a size container)
                 holds its five columns, never by the window's width: beside
                 Aqua's docked panel a wide screen's page is narrow. Narrower,
                 a row is a grid: its name over its state, its buttons beside
                 them, who uses it and its memory under both, and its
                 Settings flow under it, so nothing scrolls sideways. --%>
            <thead class="hidden @4xl:table-header-group">
              <tr>
                <th class="px-4 py-3 text-left text-note font-medium text-text-muted">Program</th>
                <th class="hidden px-4 py-3 text-left text-note font-medium text-text-muted @4xl:table-cell">
                  Used by
                </th>
                <th class="px-4 py-3 text-left text-note font-medium text-text-muted">State</th>
                <th class="hidden px-4 py-3 text-left text-note font-medium text-text-muted @4xl:table-cell">
                  Memory
                </th>
                <th class="px-4 py-3"><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody class="block divide-y divide-border-default @4xl:table-row-group">
              <%= for server <- @servers do %>
                <tr
                  class={[
                    "grid grid-cols-[minmax(0,1fr)_auto] gap-x-3 py-2 @4xl:table-row @4xl:py-0",
                    made_class(@made == server[:name])
                  ]}
                  data-test="program-row"
                  data-name={server[:name]}
                >
                  <td class="col-start-1 row-start-1 px-4 py-1 text-read @4xl:py-3">
                    <span class="font-medium text-text-primary break-words" data-test="program-name">
                      {title(server)}
                    </span>
                    <span
                      :if={!server[:brain]}
                      class="block text-note text-text-muted"
                      data-test="talk"
                    >
                      {kind(server)}
                    </span>
                    <span
                      :if={
                        version = server[:brain] && SetUpComponent.version_words(server[:brain].known)
                      }
                      class="block text-note text-text-muted"
                      data-test="program-row-version"
                    >
                      {version}
                    </span>
                  </td>
                  <%!-- Stacked, who uses it and its memory are the row's third
                        line, each named, since no header stands above them. --%>
                  <%!-- A program used by nobody, since it runs in its own
                        terminal alone, says so with no label before it. --%>
                  <td
                    class={[
                      "col-start-1 row-start-3 px-4 pb-2 text-note text-text-secondary @4xl:py-3 @4xl:text-read",
                      !terminal_only?(server) &&
                        "before:mr-1 before:text-text-muted before:content-['Used_by'] @4xl:before:content-none"
                    ]}
                    data-test="used-by"
                  >
                    {used_by(server)}
                  </td>
                  <%!-- A brain's program by what is known of it, in the
                        words every page gives it; any other row, and a
                        brain's turned off, by the list's own word. A
                        program whose talk is not mcp has no MCP client,
                        so it says only that it runs, while it does, or
                        that it is disabled. --%>
                  <td
                    class="col-start-1 row-start-2 px-4 py-1 text-read @4xl:py-3 @4xl:whitespace-nowrap"
                    data-test="status"
                  >
                    <span
                      :if={program = brain_program(server)}
                      class={SetUpComponent.state_class(program, known(server))}
                      data-test="state"
                    >
                      <.timed words={SetUpComponent.state_words(program, known(server))} />
                    </span>
                    <.badge :if={server[:enabled] == false} color="gray">disabled</.badge>
                    <.badge
                      :if={
                        !brain_program(server) and server[:enabled] != false and
                          status_word(server, @memory, @running)
                      }
                      color={status_color(status_word(server, @memory, @running))}
                    >
                      {status_word(server, @memory, @running)}
                    </.badge>
                    <span
                      :if={
                        !brain_program(server) and server[:enabled] != false and
                          !status_word(server, @memory, @running)
                      }
                      class="text-note text-text-secondary"
                    >
                      —
                    </span>
                  </td>
                  <td
                    class="col-start-2 row-start-3 px-4 pb-2 text-right text-note text-text-secondary whitespace-nowrap before:mr-1 before:text-text-muted before:content-['Memory'] @4xl:py-3 @4xl:text-left @4xl:text-read @4xl:before:content-none"
                    data-test="memory-used"
                  >
                    <%!-- Settings › Memory is the administrators' page. --%>
                    <.link
                      :if={@context.platform_admin}
                      navigate={PrismWeb.Focus.path(@athanor_route, "/settings/memory")}
                      class="underline decoration-border-default underline-offset-2 hover:text-text-primary"
                      data-test="memory-link"
                    >
                      {memory_of(@memory, server[:name])}
                    </.link>
                    <span :if={!@context.platform_admin}>{memory_of(@memory, server[:name])}</span>
                  </td>
                  <td class="col-start-2 row-span-2 row-start-1 self-center px-4 py-1 @4xl:py-3">
                    <div class="flex flex-col items-end gap-1 whitespace-nowrap @4xl:flex-row @4xl:flex-wrap @4xl:items-center @4xl:justify-end @4xl:gap-2">
                      <SetUpComponent.row_button
                        :if={program = brain_program(server)}
                        program={program}
                        known={known(server)}
                        disabled={@working != nil}
                      >
                        <:terminal :let={variant}>
                          <.open_terminal
                            server={server}
                            variant={variant}
                            disabled={@working != nil}
                          />
                        </:terminal>
                      </SetUpComponent.row_button>
                      <.open_terminal
                        :if={!brain_program(server)}
                        server={server}
                        disabled={@working != nil}
                      />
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
                <%!-- Why its program's last install failed or it last did not
                      answer, or what one that cannot be run needs, while no
                      press on the row answered since. --%>
                <tr
                  :if={trouble_beside(server, @answer)}
                  class="block @4xl:table-row"
                  data-trouble={server[:name]}
                >
                  <td colspan="5" class="block min-w-0 px-4 pb-3 @4xl:table-cell">
                    <p role="status" class="text-note text-status-warning wrap-anywhere">
                      {trouble(server)}
                    </p>
                  </td>
                </tr>
                <%!-- What the last press on this row answered, under it. --%>
                <tr
                  :if={@answer && @answer.at == server[:name] && !@answer[:field]}
                  class="block @4xl:table-row"
                  data-answer={server[:name]}
                >
                  <td colspan="5" class="block min-w-0 px-4 pb-3 @4xl:table-cell">
                    <.row_answer answer={@answer} />
                  </td>
                </tr>
                <tr
                  :if={@expanded_name == server[:name]}
                  class="block bg-surface-raised @4xl:table-row"
                  data-settings={server[:name]}
                >
                  <td colspan="5" class="block px-4 py-4 @4xl:table-cell">
                    <.row_settings
                      server={server}
                      detail={@detail}
                      memory={@memory}
                      running={@running}
                      terminal={@terminal}
                      working={@working}
                      acting={@acting}
                      lines={@lines}
                      answer={@answer}
                    />
                    <.card :if={@editing && @editing.name == server[:name]} class="mt-4">
                      <.program_form
                        :if={@show_add == "program"}
                        prefill={@prefill}
                        editing={@editing}
                        adding_browser={@adding_browser}
                        form_error={@form_error}
                        advanced_refused={@advanced_refused}
                        working={@working}
                        placeholder_env={@placeholder_env}
                      />
                    </.card>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </.card>

      <.memory_panel
        memory={@memory}
        servers={@servers}
        running={@running}
        shown={shown_session(@terminal)}
        working={@working != nil}
        everyone={
          if @context.platform_admin,
            do: PrismWeb.Focus.path(@athanor_route, "/settings/memory")
        }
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

  # No program yet, the list read: what can be added is then the page.
  defp none?(assigns),
    do: !assigns.loading and !assigns.servers_unread and assigns.servers == []

  # Whether the list of what can be added was opened by a press: the
  # header's button is then not drawn, the list having its own Close.
  defp adding?(assigns), do: assigns.show_add in ~w(add program) and !assigns.editing

  # Whether what can be added is drawn: opened by its button, or standing
  # in the place of an empty list. An edit's form is its row's.
  defp choosing?(assigns),
    do: !assigns.editing and (assigns.show_add in ~w(add program) or none?(assigns))

  attr :server, :map, required: true
  attr :variant, :string, default: "ghost"
  attr :disabled, :boolean, required: true

  # A row's own terminal. A program whose install failed, or found missing, is
  # not there: its row offers its install alone. Aqua's browser runs for Aqua
  # alone and has none.
  defp open_terminal(assigns) do
    ~H"""
    <.button
      :if={@server[:enabled] != false and @server[:talk] != "browser" and !not_there?(@server)}
      variant={@variant}
      size="sm"
      phx-click="open"
      phx-value-name={@server[:name]}
      phx-value-id={@server[:id]}
      phx-value-epoch={@server[:epoch]}
      disabled={@disabled}
      data-test="row-terminal"
    >
      Open terminal
    </.button>
    """
  end

  # What Set up reads of its program from this page (`SetUpComponent.facts/3`):
  # its row as the list read it, a brain's that stands, none, or one that
  # stands otherwise; what is known of its program; why its terminal did
  # not open.
  # The program the window of the row `name` sets up: the one its row's driver
  # runs, whatever the row is called, or the one CYFR adds under that name.
  defp set_up_program(servers, name) do
    case Enum.find(servers, &(&1[:name] == name)) do
      %{brain: %{known: %{shipped: %{} = shipped}}} -> %{shipped | name: name}
      _no_brains_row -> Opus.Programs.Definition.brain(name)
    end
  end

  defp set_up_facts(assigns, name) do
    server = Enum.find(assigns.servers, &(&1[:name] == name))

    row =
      cond do
        server == nil -> :program_missing
        server[:enabled] == false -> :program_disabled
        server[:brain] == nil -> :program_unfit
        true -> :ready
      end

    known = server && server[:brain] && server[:brain].known

    # Asked once the sign-in the person closed as it opened has ended.
    ending? = match?({^name, {:unwanted, :sign_in}, _next}, assigns.opening)
    known = if known && ending?, do: %{known | asking: true}, else: known
    SetUpComponent.facts(row, known, assigns.terminal_refused)
  end

  # The program brains CYFR ships that no row has the name of yet.
  defp unlisted(servers) do
    names = MapSet.new(servers, & &1[:name])
    Enum.reject(Opus.Programs.Definition.brains(), &MapSet.member?(names, &1.name))
  end

  # A brain's row that is on, as the program `SetUpComponent` words, or nil.
  # What CYFR ships of the driver the row runs, never of the row's name.
  defp brain_program(%{brain: %{known: %{shipped: %{} = shipped}}, enabled: enabled, name: name})
       when enabled != false,
       do: Map.merge(shipped, %{name: name, state: :ready})

  defp brain_program(_server), do: nil

  defp known(%{name: name, brain: %{known: known}}), do: %{name => known}

  defp trouble_beside(%{name: name}, %{at: name}), do: nil
  defp trouble_beside(server, _answered_elsewhere), do: trouble(server)

  defp trouble(%{brain: %{known: known}}), do: SetUpComponent.trouble(known)
  defp trouble(_server), do: nil

  defp not_there?(%{brain: %{known: %{install: %{}}}}), do: true
  defp not_there?(%{brain: %{known: %{program: :missing}}}), do: true
  defp not_there?(_server), do: false

  defp title(server) do
    case server[:brain] && server[:brain].known.shipped do
      %{} = shipped -> SetUpComponent.named(%{shipped | name: server[:name]})
      _none -> server[:name]
    end
  end

  # A brain's crew members and the one Aqua runs on; any other row is used
  # by no crew member.
  defp terminal_only?(server),
    do: match?(%{brain: %{known: %{shipped: %{works?: false}}}}, server)

  defp used_by(%{brain: %{known: %{shipped: %{works?: false} = shipped}}}),
    do: SetUpComponent.terminal_only(shipped)

  defp used_by(%{brain: %{crew: []}}), do: "no crew member yet"

  defp used_by(%{brain: %{crew: crew, runs_on: runs_on}}),
    do:
      Enum.join(crew, ", ") <>
        if(runs_on, do: " · " <> runs_on <> " is your assistant, Aqua", else: "")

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
  attr :answer, :map, default: nil

  # A row's Settings: what the row's details say, its fields and the
  # changes it offers.
  defp row_settings(assigns) do
    ~H"""
    <div class="space-y-4">
      <div
        :if={@server[:brain]}
        class="flex flex-wrap items-center gap-3 text-note"
        data-test="program-version"
      >
        <span class="text-text-muted">Version</span>
        <span class="text-text-secondary" data-test="version">{@server[:brain].version || "—"}</span>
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
        class="text-read text-status-warning"
      >
        {warning}
      </div>
      <dl
        class="grid grid-cols-2 gap-x-6 gap-y-1 text-note @2xl:grid-cols-4"
        data-test="program-settings"
      >
        <dt class="text-text-muted">Storage limit</dt>
        <dd class="text-text-secondary">
          {if @server[:home] == "kept",
            do: limit(config(@detail)["home_max_bytes"]),
            else: "scratch folder"}
        </dd>
        <dt class="text-text-muted">Folder</dt>
        <dd class="text-text-secondary" data-test="program-folder">
          {if @server[:home] == "kept",
            do: "its own, kept between runs and removed with the program; no other program shares it",
            else: "a fresh one each run"}
        </dd>
        <dt class="text-text-muted">Hosts</dt>
        <dd class="font-mono text-text-secondary wrap-anywhere" data-test="program-hosts">
          {hosts_shown(config(@detail)["hosts"])}
        </dd>
      </dl>
      <form
        :if={@detail && !acting?(@acting, @server)}
        id={"hosts-" <> @server[:name]}
        phx-submit="set_hosts"
        class="flex flex-wrap items-end gap-2"
      >
        <input type="hidden" name="name" value={@server[:name]} />
        <.form_field label="Hosts" for={"hosts-input-" <> @server[:name]} class="grow">
          <.input
            id={"hosts-input-" <> @server[:name]}
            name="hosts"
            value={hosts_typed(config(@detail)["hosts"])}
            placeholder="every public host"
            class="font-mono"
          />
        </.form_field>
        <.button type="submit" variant="secondary" disabled={@working != nil}>Save hosts</.button>
      </form>
      <.hosts_apart talk={@server[:talk]} home={@server[:home]} />
      <div :if={@detail && programs(@detail) != []} class="space-y-2">
        <h4 class="text-read font-medium text-text-secondary mb-2">Programs</h4>
        <div
          :for={program <- programs(@detail)}
          class="flex flex-wrap items-baseline gap-2 text-read px-2 py-1 rounded bg-surface-base/50"
          data-test="program-status"
        >
          <span class="font-mono font-semibold text-text-primary">{program["name"]}</span>
          <%!-- The list's own word, from the list's read: what
                 the row's details said of it when they were
                 read may no longer hold. --%>
          <.badge
            :if={@server[:enabled] != false and status_word(@server, @memory, @running)}
            color={status_color(status_word(@server, @memory, @running))}
          >
            {status_word(@server, @memory, @running)}
          </.badge>
          <span class="text-text-muted text-note">
            {crashes(program["restarts"] || 0)}
          </span>
          <span :if={program["home_bytes"]} class="text-text-muted text-note">
            · folder {bytes(program["home_bytes"], "")}
          </span>
          <span :if={program["over_cap"]} class="text-note text-status-error">
            over its storage limit: reset its folder to run it again
          </span>
          <span :if={program["error"]} class="text-note text-status-error truncate">
            {program["error"]}
          </span>
        </div>
      </div>
      <div :if={@detail && (@detail[:tools] || []) != []} class="space-y-2">
        <h4 class="text-read font-medium text-text-secondary mb-2">
          Discovered Tools ({length(@detail[:tools] || [])})
        </h4>
        <div class="space-y-1">
          <div
            :for={tool <- @detail[:tools] || []}
            class="flex min-w-0 items-baseline gap-2 text-read px-2 py-1 rounded bg-surface-base/50"
          >
            <span class="max-w-full shrink-0 font-mono font-semibold text-text-primary wrap-anywhere">{tool[
              "name"
            ]}</span>
            <span class="text-text-muted text-note truncate">{tool["description"]}</span>
          </div>
        </div>
      </div>
      <.terminal_actions
        :if={!acting?(@acting, @server)}
        server={@server}
        running={sessions(@running, @server[:name])}
        shown={shown_session(@terminal)}
        working={@working != nil}
        answer={@answer}
      />
      <.home_actions
        :if={!acting?(@acting, @server)}
        server={@server}
        working={@working != nil}
      />
      <div
        :if={!acting?(@acting, @server)}
        class="flex flex-wrap gap-2 pt-2 border-t border-border-default"
      >
        <.button
          variant="ghost"
          phx-click="toggle_enabled"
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
          :if={@server[:talk] == "mcp"}
          variant="ghost"
          phx-click="test"
          disabled={@working != nil}
          phx-value-name={@server[:name]}
          phx-value-id={@server[:id]}
          phx-value-epoch={@server[:epoch]}
        >
          Test
        </.button>
        <.button
          :if={@server[:talk] == "mcp"}
          variant="ghost"
          phx-click="refresh"
          disabled={@working != nil}
          phx-value-name={@server[:name]}
        >
          Refresh
        </.button>
        <.button
          :if={@server[:talk] == "mcp"}
          variant="ghost"
          phx-click="restart"
          disabled={@working != nil}
          phx-value-name={@server[:name]}
        >
          Restart
        </.button>
        <.button
          variant="ghost"
          phx-click="delete"
          phx-value-name={@server[:name]}
          phx-value-id={@server[:id]}
          disabled={@working != nil}
          data-test="remove-program"
        >
          Remove
        </.button>
      </div>
    </div>
    """
  end

  attr :prefill, :map, required: true
  attr :editing, :any, required: true
  attr :adding_browser, :any, required: true
  attr :form_error, :any, required: true
  attr :advanced_refused, :integer, required: true
  attr :working, :any, required: true
  attr :placeholder_env, :string, required: true

  # The program form: Aqua's browser, said in a person's words with its
  # definition carried, never typed; a program of the person's own; or a
  # row's whole definition replaced.
  defp program_form(%{adding_browser: chrome, editing: nil} = assigns)
       when chrome in [:person, :apart] do
    ~H"""
    <form
      id="add-program"
      phx-submit="add_program"
      aria-describedby={@form_error && "program-refusal"}
      class="space-y-4"
    >
      <p
        :if={@adding_browser == :person}
        class="text-read text-text-secondary"
        data-test="add-browser"
      >
        Add Aqua's browser: a Chrome that is yours alone, which Aqua uses with a
        window for each thread while your browser setting under Tool Permissions on Aqua's page, in Settings, is on. It
        keeps its profile, and the sites you sign in to, in its own folder. Adding it
        asks you to confirm the program.
      </p>
      <p
        :if={@adding_browser == :apart}
        class="text-read text-text-secondary"
        data-test="add-browser-apart"
      >
        Add Aqua's second browser: a Chrome with none of your sign-ins, which Aqua
        uses for work you ask it to keep apart, while your browser setting on the Aqua
        page is on. It keeps its own profile in its own folder, and shares no cookie
        or storage with your Chrome. Adding it asks you to confirm the program.
      </p>
      <input
        :for={field <- ~w(name command talk home disk_mib)}
        type="hidden"
        name={field}
        value={@prefill[field]}
      />
      <.field_refusal :if={@form_error} id="program-refusal">{@form_error}</.field_refusal>
      <div class="flex flex-wrap items-center gap-2">
        <.button type="submit" busy={@working != nil} busy_label={@working}>
          {if @adding_browser == :person, do: "Add Aqua's browser", else: "Add the second browser"}
        </.button>
        <.button type="button" variant="ghost" phx-click="cancel_form" data-test="form-cancel">
          Cancel
        </.button>
      </div>
    </form>
    """
  end

  defp program_form(assigns) do
    ~H"""
    <form
      id={form_id(@editing)}
      phx-change="fill_program"
      phx-submit="add_program"
      aria-describedby={McpServersLive.own_refusal(@form_error) && "program-refusal"}
      class="space-y-4"
    >
      <p :if={@editing} class="text-read text-text-secondary" data-test="editing">
        Replace the whole definition of <span class="font-mono">{@editing.name}</span>.
        Its folder is kept.
      </p>
      <p :if={!@editing} class="max-w-prose-line text-note text-text-secondary" data-test="own-intro">
        A command CYFR runs for you under a user of its own, such as an <code>npx</code>
        package. The command fetches or runs the program.
      </p>
      <.form_field label="Name" for="program-name">
        <.input
          id="program-name"
          name="name"
          required
          value={@prefill["name"]}
          disabled={@editing != nil}
          placeholder="github"
          class="max-w-xs font-mono"
        />
      </.form_field>
      <.form_field label="Command" for="program-command">
        <.input
          id="program-command"
          name="command"
          required
          value={@prefill["command"]}
          placeholder="npx -y @modelcontextprotocol/server-github"
          class="font-mono"
        />
      </.form_field>
      <.form_field label="How it is used" for="program-talk">
        <%!-- Chosen when the program is added; an edit shows it and never
             sends it, since no update writes it. --%>
        <select
          id="program-talk"
          name="talk"
          data-test="talk"
          disabled={@editing != nil}
          class={select_class()}
        >
          <option value="mcp" selected={@prefill["talk"] in [nil, "mcp"]}>
            Tools for Aqua (an MCP server), named &lt;name&gt;:&lt;tool&gt;
          </option>
          <option value="terminal" selected={@prefill["talk"] == "terminal"}>
            A terminal you open
          </option>
          <option value="brain" selected={@prefill["talk"] == "brain"}>
            An assistant a crew member runs, such as a coding harness
          </option>
          <option value="browser" selected={@prefill["talk"] == "browser"}>
            Aqua's browser
          </option>
        </select>
        <p
          :if={@prefill["talk"] != "brain"}
          class="mt-1 max-w-prose-line text-note text-text-muted"
          data-test="own-network"
        >
          It has a local network of its own: Aqua and your other programs cannot reach what it serves on localhost.
        </p>
      </.form_field>
      <.program_fields
        prefill={@prefill}
        refused={@form_error}
        box={if @editing, do: "#{@editing.id}-#{@editing.epoch}", else: "new"}
      />
      <%!-- What few change, folded; drawn open where the program has any of
           it. A fold keeps the state the person left it in, so each refusal
           under one of its fields draws a new fold, open, in its place. --%>
      <.details_fold
        :if={@prefill["talk"] in [nil, "mcp"]}
        id={advanced_id(@advanced_refused)}
        summary="Advanced"
        open={advanced_refused?(@form_error) or reach_set?(@prefill)}
      >
        <McpServersLive.reach_fields prefill={@prefill} refused={@form_error} />
      </.details_fold>
      <.field_refusal :if={McpServersLive.own_refusal(@form_error)} id="program-refusal">
        {McpServersLive.own_refusal(@form_error)}
      </.field_refusal>
      <div class="flex flex-wrap items-center gap-2">
        <.button type="submit" busy={@working != nil} busy_label={@working}>
          {if @editing, do: "Save program", else: "Add program"}
        </.button>
        <.button type="button" variant="ghost" phx-click="cancel_form" data-test="form-cancel">
          Cancel
        </.button>
      </div>
    </form>
    """
  end

  attr :prefill, :map, required: true
  attr :refused, :any, default: nil
  attr :box, :string, required: true, doc: "which row's env the box holds, or a new one's"

  # A program's settings beside its name, command and talk; a refusal
  # about one of them (`refused`, as `refuse_form/2` holds it) under it.
  defp program_fields(assigns) do
    ~H"""
    <div class="grid gap-3 @2xl:grid-cols-2">
      <.form_field label="Folder" for="program-home">
        <select id="program-home" name="home" class={select_class()}>
          <option value="kept" selected={@prefill["home"] == "kept"}>
            Its own folder, kept between runs and removed with it
          </option>
          <option value="scratch" selected={@prefill["home"] != "kept"}>
            A fresh folder each run
          </option>
        </select>
      </.form_field>
      <%!-- A limit is a kept folder's alone, so it is asked only for one. --%>
      <.form_field
        :if={@prefill["home"] == "kept"}
        label="Storage limit (MiB)"
        for="program-disk"
        hint="Left empty, the folder has no limit of its own."
        refusal={McpServersLive.refused(@refused, "disk_mib")}
      >
        <.input
          id="program-disk"
          name="disk_mib"
          value={@prefill["disk_mib"]}
          placeholder="such as 2048"
          class="max-w-xs font-mono"
        />
      </.form_field>
    </div>
    <div>
      <.form_field label="Hosts" for="program-hosts">
        <.input
          id="program-hosts"
          name="hosts"
          value={hosts_typed(@prefill["hosts"])}
          placeholder="every public host"
          class="font-mono"
        />
      </.form_field>
      <p class="mt-1 max-w-prose-line text-note text-text-muted" data-test="hosts-help">
        List public hosts by name, separated by commas, or leave this blank to allow all public hosts.
      </p>
      <.hosts_apart talk={@prefill["talk"]} home={@prefill["home"]} />
    </div>
    <div>
      <.form_field
        label="Settings it is given (NAME=value per line)"
        for="program-env"
        refusal={McpServersLive.refused(@refused, "env")}
      >
        <%!-- Another row's edit is another box, drawn afresh. --%>
        <div id={"program-env-" <> @box} phx-update="ignore">
          <.secret_field
            id="program-env"
            field="env"
            as="lines"
            shown={@prefill["env"]}
            rows="3"
            placeholder="GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token"
            class="font-mono"
          />
        </div>
      </.form_field>
      <p class="mt-1 max-w-prose-line text-note text-text-muted">
        A value is <code>vault:NAME</code>, a key in the Vault that holds one value and that
        reagents may read. Only NODE_ENV, LOG_LEVEL, TZ, LANG, LC_ALL, NO_COLOR and DEBUG may
        hold a value written here.
      </p>
    </div>
    """
  end

  # A select and a text area drawn as `input/1` draws a field.
  defp select_class,
    do:
      "w-full rounded-lg border border-border-control bg-surface-raised px-3.5 py-2 text-read text-text-primary"

  # Whether the program has any of what Advanced holds.
  defp reach_set?(prefill) do
    prefill["console"] == "true" or (prefill["tool_patterns"] || "") != "" or
      (prefill["timeout_ms"] || "") != ""
  end

  attr :server, :map, required: true
  attr :running, :list, required: true
  attr :shown, :string, default: nil
  attr :working, :boolean, default: false
  attr :answer, :map, default: nil

  # A program's terminal: Open with the words to follow its command, and
  # each of the person's running sessions of it, to show again or close.
  # One Aqua started is listed and closed here, never shown: its screen is
  # its turn's alone. A disabled program opens nothing, and says so.
  defp terminal_actions(assigns) do
    ~H"""
    <div class="space-y-2 pt-2 border-t border-border-default" data-test="terminal-actions">
      <p
        :if={@server[:enabled] == false}
        class="text-read text-text-secondary"
        data-test="open-disabled"
      >
        This program is disabled. Enable it to open a terminal.
      </p>
      <form
        :if={@server[:enabled] != false}
        id={"open-" <> @server[:name]}
        phx-submit="open"
        class="flex flex-wrap items-end gap-2"
      >
        <input type="hidden" name="name" value={@server[:name]} />
        <input type="hidden" name="drawn[id]" value={@server[:id]} />
        <input type="hidden" name="drawn[epoch]" value={@server[:epoch]} />
        <.form_field
          label="Words after its command"
          for={"terminal-args-" <> @server[:name]}
          refusal={words_refusal(@answer, @server[:name])}
          class="grow"
        >
          <.secret_field
            id={"terminal-args-" <> @server[:name]}
            field="terminal_args"
            as="text"
            placeholder="none, or such as login"
            class="font-mono"
          />
        </.form_field>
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

  defp words_refusal(%{at: name, field: "terminal_args", lines: lines}, name),
    do: Enum.join(lines, " ")

  defp words_refusal(_answer, _name), do: nil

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
      class="flex flex-wrap items-center gap-x-3 gap-y-1 text-note text-text-secondary"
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
  attr :everyone, :string, default: nil

  # What of the person's holds memory now, on each machine, each named
  # holder with the Disable its row has and a line for each of its
  # sessions; a run and a build have no control here. Everyone else's use
  # is one sum. Whose use it shows is said in every state, with the way
  # to everyone's (`everyone`, the path of Settings › Memory) for an
  # administrator.
  defp memory_panel(assigns) do
    ~H"""
    <div data-test="memory">
      <.part
        title="Memory in use now"
        explain="Your own use, on each machine. “Others” is everyone else's, as one sum."
      >
        <section class="space-y-3">
          <p :if={@everyone} class="text-note text-text-secondary" data-test="memory-everyone">
            Everyone's use, person by person, is in <.link
              navigate={@everyone}
              class="text-text-primary underline hover:text-text-secondary"
            >Settings › Memory</.link>.
          </p>
          <p :if={@memory == :unreadable} class="text-read text-text-secondary">
            Memory in use cannot be read right now.
          </p>
          <p
            :if={
              is_map(@memory) and @memory.unanswered == [] and
                Enum.all?(@memory.machines, &(&1.holders == []))
            }
            class="text-read text-text-secondary"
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
              class="text-note text-text-muted uppercase"
            >
              {MemoryWords.heading(@memory, machine.machine)}
            </h4>
            <div
              class="flex flex-wrap items-center gap-3 text-read text-text-secondary"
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
                class="flex flex-wrap items-center gap-3 text-read text-text-secondary"
                data-test="memory-holder"
              >
                <span class="min-w-40">{line.label}</span>
                <span>{line.size}</span>
                <.button
                  :for={server <- disabling(@servers, line.name)}
                  variant="ghost"
                  phx-click="toggle_enabled"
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
                class="text-note text-text-secondary"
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
              class="flex flex-wrap items-center gap-3 text-read text-text-secondary"
              data-test="memory-others"
            >
              <span class="min-w-40">Others</span>
              <span>{MemoryWords.others(machine)}</span>
            </div>
          </div>
          <p
            :if={is_map(@memory) and MemoryWords.stale(@memory)}
            class="text-note text-text-muted"
            data-test="memory-unanswered"
          >
            <.timed words={MemoryWords.stale(@memory)} />
          </p>
        </section>
      </.part>
    </div>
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
    <span class="mt-1 block text-note" data-test="update">
      <span
        :if={@acting == {:upgrade, @name}}
        class="waits text-text-secondary"
        data-test="updating"
      >
        Updating…
      </span>
      <.button
        :if={!acting?(@acting, %{name: @name}) and SetUpComponent.offers?(@brain.known, :update)}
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
        :if={
          @brain.known.program == :available and not @brain.known.unsaid and
            not SetUpComponent.offers?(@brain.known, :update)
        }
        class="text-text-muted"
        data-test="update-not-offered"
      >
        Update not offered
      </span>
      <span
        :if={@line && !acting?(@acting, %{name: @name})}
        class="block text-text-secondary"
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
      class="flex flex-wrap items-end gap-3 pt-2 border-t border-border-default"
      data-test="home-actions"
    >
      <.button
        variant="ghost"
        phx-click="ask_reset_home"
        disabled={@working}
        phx-value-name={@server[:name]}
        phx-value-id={@server[:id]}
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

  # The expanded row's settings, as `programs.get` answers them.
  defp config(%{config: %{} = config}), do: config
  defp config(_detail), do: %{}

  # A storage limit as it is kept, exactly: whole MiB, or its bytes, as
  # the form shows it (`mib_text/1`).
  defp limit(n) when is_integer(n) and rem(n, @mib) == 0, do: "#{div(n, @mib)} MiB"
  defp limit(n) when is_integer(n), do: "#{n} bytes"
  defp limit(_none), do: "none of its own"

  defp bytes(nil, fallback), do: fallback
  defp bytes(n, _fallback) when is_integer(n) and n >= @mib, do: "#{div(n, @mib)} MiB"
  defp bytes(n, _fallback) when is_integer(n), do: "#{n} bytes"
  defp bytes(_n, fallback), do: fallback

  # A row's tag for its talk.
  defp kind(%{talk: "mcp"}), do: "MCP server"
  defp kind(%{talk: talk}), do: talk

  # A program CYFR is ready to call starts at its next call. One whose talk is
  # not mcp has no other status: it says that it runs, and nothing (nil)
  # otherwise.
  defp status_word(%{talk: talk, name: name}, memory, running) when talk != "mcp" do
    if runs?(name, memory, running), do: "running"
  end

  defp status_word(%{status: "ready", name: name}, memory, running) do
    if runs?(name, memory, running), do: "running", else: "starts when used"
  end

  defp status_word(server, _memory, _running), do: server[:status] || "unknown"

  # Whether a program runs: a terminal of it by the person's sessions, which
  # are told at once, and what it runs by itself by the memory read, which
  # names a terminal some seconds after its end.
  defp runs?(name, memory, running),
    do: sessions(running, name) != [] or holds_memory?(memory, name)

  defp holds_memory?(%{machines: machines}, name),
    do:
      Enum.any?(machines, fn machine ->
        Enum.any?(machine.holders, &(&1.name == name and &1.kind != :terminal))
      end)

  defp holds_memory?(_unread_or_unreadable, _name), do: false

  defp status_color(status) when status in ["ready", "connected", "running"], do: "green"
  defp status_color(status) when status in ["error", "crashed", "failed"], do: "red"

  defp status_color(status)
       when status in ["disconnected", "connecting", "starting", "idle", "stopped"],
       do: "yellow"

  defp status_color("starts when used"), do: "green"

  defp status_color(_), do: "gray"
end
