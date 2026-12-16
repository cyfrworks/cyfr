# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive do
  @moduledoc """
  The athanor's Aqua, at `/a/<athanor>/aqua`: the soul and the crew it
  hands jobs to — the soul with its prompt, the capability allowlist the
  crew runs under too and the crew member whose brain it runs on, a crew
  member with a brain, what it is good at and what to avoid, and no
  prompt — the athanor's own
  (`Aqua.Files.Template` seeds the soul), edited by its
  person through the `aqua` tool — beside the page the soul reads first
  (`about-you`, pinned through the `notes` tool), the notes kept here, and the scrolls it can
  read on demand. Every write from this page goes through the tool Aqua
  calls in a thread, so one gate answers for both.

  The page shows the tree of the athanor in focus and nothing else: a
  person's own athanor page edits their own tree. The soul reads only the
  tree it lives in.

  Four sections, each a `Phoenix.LiveComponent` that owns its reads and
  its writes (`PrismWeb.AquaLive.Section` states the contract): the roster
  (`AgentsComponent`), whose soul's card holds what Aqua may use with the
  scrolls (`ScrollsComponent`) as one of its groups, the pinned page and
  the notes (`NotesComponent`), and the shipped files
  (`RestoreComponent`). The page holds what they share — the provenance
  of every file in the tree and the model catalogue — and loads one
  section per message, so a child
  LiveView's mount (the topbar, the panel) is answered between them
  rather than after them all.

  This is also where a person sets Aqua up. Programs and keys, beside
  the crew: a row for each program brain CYFR ships
  (`Opus.Programs.Definition.brains/0`), then each installed model
  reagent of Aqua's fixed brain list (`Aqua.providers/1`), a key someone
  shared with the person first, each with its state and one button for
  its next step. A program's button opens Set up
  (`PrismWeb.SetUpComponent`), the window that installs it, signs it in
  and checks that it answers, the program's row made first where none
  stands, which the person confirms in the page's system layer
  (`PrismWeb.SystemLayer`); a key's Add key or Change key leads to the
  Vault page at `?need=<the brain's reference>`, whose form reads the
  need the brain declares, where the key is made or replaced. A key's row
  says what was shown, never that the key works: a provider may list its
  models to any key (OpenRouter does), so a listing reads as the number of
  models listed. A saved key no listing in this view answered reads Not
  listed yet: the page's listing runs nothing for it, and its List its
  models asks its brain for its models once, as Aqua (`Aqua.models/2`), so
  its line asks the person on their ordinary card. Its models stand as the
  row's answer here, as the page's listing would set them; a press that
  lists nothing reads its
  answer's own sentence, as the provider or the host gave it (the
  person's no in the host's words), with the press again, never the
  catalogue's refused row. A row the catalogue read refused or
  unanswered says what its provider said beside its own words.
  Check again checks
  every installed program once (`programs.test`), off the page and
  watched as a key's press is, and the panel says
  when the last check was: a check that failed says the program's or the
  host's sentence on its row, and a run lost before it answered says no
  answer on each. Which crew member Aqua runs on is a mark on
  that member's row, and each other member's row offers Run Aqua on it
  (`AgentsComponent`), which asks nothing. A notice is said beside the
  button that caused it.

  ## What the page knows of a program

  A program's account is said as this page's own ask was answered
  (`Aqua.program_listing/2`), and from nothing else: signed in or signed
  out as the program said, installed when its answer said neither, Not
  checked when the ask was refused or lost, with a Try again, and
  Checking… while an ask of it runs or before one answered; an answer
  stands while a further ask waits (`AgentsComponent.known/3`). The names a
  program last listed (`Aqua.known_program/2`) name a stored choice.

  A program is asked for its list once for each program whose row stands
  when the page loads, and by a press: an editor's opening, another
  program chosen in one, its Try again, a step of Set up that moved it,
  and its own terminal's end. One thing is out at a time, one program to
  an ask. A press goes ahead of every load ask not yet started, after the
  presses before it, so a person waits for at most the one thing out, and
  an answer to the ask out serves a press of the same program that waits
  for it; the page asks nothing while a program's terminal runs. An ask
  that failed, or whose task was lost, says so and changes nothing it
  knows.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  @behaviour PrismWeb.TerminalComponent
  on_mount PrismWeb.TerminalComponent

  alias PrismWeb.AquaLive.{
    AgentsComponent,
    NotesComponent,
    RestoreComponent,
    ScrollsComponent
  }

  alias PrismWeb.{SetUpComponent, SystemLayer, TerminalComponent}

  # Each section reloads on its own message, so a write refreshes what it
  # changed and nothing else: a note kept here does not re-read the
  # roster, a crew member renamed does not re-index the scrolls.
  @sections [:agents, :about, :notes, :skills, :setup]

  # What a listing or a check that gave no answer reads: the catalogue's,
  # a press's, or Check again's.
  @no_answer "No answer"

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Aqua")
      |> assign(:active_nav, "aqua")
      |> assign(:loading, true)
      |> assign(:provenance, %{})
      |> assign(:models_by_provider, %{})
      |> assign(:brain_refs, %{})
      # What a provider that listed no models said instead, by provider:
      # one that refused the key, and any other.
      |> assign(:model_refused, %{})
      |> assign(:model_errors, %{})
      # The number of the page's latest ask of the catalogue: only its
      # answer and its deadline speak.
      |> assign(:asks, 0)
      |> assign(:models_loaded, false)
      # The last listing answered that the models could not be read.
      |> assign(:models_unread, false)
      # A key's List its models, by provider: `{:asking, monitor, ask}`
      # (the page's ask it is, `asked/1`) while
      # its run is out, `{:failed, sentence}` once it listed nothing.
      |> assign(:key_asks, %{})
      # Programs and keys: the brains the page offers, how the roster's
      # brains stand, the program brains, each one's listing once a press
      # asked for it, the programs waiting, in the order they run
      # (`enqueue/2`), the one task out, the program Set up is open on and
      # how it was opened, what each row last said beside its button, the
      # check of every program while it runs, and whether the page leads
      # to the administrator's own setup.
      |> assign(:canvases_asked, false)
      |> assign(:pack_offer, nil)
      |> assign(:providers, nil)
      |> assign(:agents_read, nil)
      |> assign(:programs, nil)
      |> assign(:listings, %{})
      # Each program's account as this page's last ask of it answered,
      # `:checking` while that ask runs (`AgentsComponent.known/3`).
      |> assign(:accounts, %{})
      # The programs this page's load asked, each once.
      |> assign(:asked_on_load, MapSet.new())
      |> assign(:waiting, [])
      |> assign(:out, nil)
      |> assign(:set_up, nil)
      |> assign(:set_up_start, nil)
      |> assign(:terminal_refused, nil)
      |> assign(:said, %{})
      # Check again's run while it is out: its monitor.
      |> assign(:checking_all, nil)
      |> assign(:admin_next, admin_next?(socket.assigns[:context]))

    # Subscribe before the load asks whether the athanor is ready: a fill
    # that finishes in between must still reach this page.
    if connected?(socket) and socket.assigns[:context] do
      actor = Sanctum.Context.actor(socket.assigns.context)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.vault_changed(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.packs(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.connections(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
      user_id = socket.assigns.context.user_id

      if is_binary(user_id) and user_id != "",
        do: Cyfr.Bus.subscribe(actor, Cyfr.Bus.programs(actor, user_id))

      # Paint first, load after: five tool reads and a registry walk stand
      # between the mount and the roster, and the frame shows its spinner
      # while they run.
      send(self(), :load)
    end

    {:ok, socket}
  end

  # `?canvases=1` opens the canvas settings. `?pack_offer=<row>`, an
  # Aqua's offer's Read its sheet, opens the Scrolls group on that offer's
  # sheet: handed to the group once the page has loaded, or now when it
  # already has.
  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign(:canvases_asked, params["canvases"] == "1")
      |> assign(:pack_offer, pack_offer(params["pack_offer"]))

    {:noreply, if(socket.assigns.loading, do: socket, else: offer_pack(socket))}
  end

  defp pack_offer(id) when is_binary(id) and id != "", do: id
  defp pack_offer(_none), do: nil

  # A program's row button: Set up opens the window on its steps, Sign in
  # opens it on its sign-in, started.
  @impl true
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

  # Check again: every installed program checked once, one after another,
  # off the page's process and watched, as a key's press is (`watched/2`);
  # each check is known with its time (`Opus.Brain.check/3`), and a
  # refusal is said on its row.
  def handle_event("check_all", _params, %{assigns: %{checking_all: nil}} = socket) do
    names = checked_programs(socket.assigns)

    checks = fn ctx, tag ->
      {:check_all, tag,
       for name <- names do
         {name, PrismWeb.Ops.call_tool(ctx, "programs.test", %{"name" => name})}
       end}
    end

    case watched(socket, checks) do
      {:ok, monitor} -> {:noreply, assign(socket, :checking_all, monitor)}
      {:error, _refused} -> {:noreply, unchecked(socket)}
    end
  end

  def handle_event("check_all", _params, socket), do: {:noreply, socket}

  def handle_event("admin_next_close", _params, %{assigns: %{context: ctx}} = socket) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"admin_setup_closed" => true}) do
      {:noreply, assign(socket, :admin_next, false)}
    else
      _unwritten -> {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
    end
  end

  # The person asks for the model list again after it could not be read.
  def handle_event("read_models", _params, socket) do
    {:noreply,
     socket
     |> assign(:models_loaded, false)
     |> assign(:models_unread, false)
     |> load_models()}
  end

  # List its models: the key's brain asked for its models once, as Aqua,
  # on this press alone (`Aqua.models/2`), its line asking the person on
  # their card when no answer of theirs covers it yet. One key is asked at
  # a time.
  def handle_event("list_models", %{"provider" => provider}, socket) when is_binary(provider) do
    case listable(socket.assigns, provider) do
      %{ref: ref} -> {:noreply, list_models(socket, provider, ref)}
      nil -> {:noreply, socket}
    end
  end

  # What a row says beside its button, by the row's name.
  defp said(socket, row, kind, sentence),
    do: update(socket, :said, &Map.put(&1, row, {kind, sentence}))

  # The programs Check again checks: each installed.
  defp checked_programs(assigns),
    do: for(%{state: :ready, name: name} <- assigns.programs || [], do: name)

  # Check again's run gave no answer: each row it checks says so.
  defp unchecked(socket),
    do: Enum.reduce(checked_programs(socket.assigns), socket, &said(&2, &1, :error, @no_answer))

  defp checked(socket, {name, {:ok, %{status: "ready"}}}),
    do: update(socket, :said, &Map.delete(&1, name))

  defp checked(socket, {name, {:ok, %{error: sentence}}}) when is_binary(sentence),
    do: said(socket, name, :error, sentence)

  defp checked(socket, {name, {:error, reason}}),
    do: said(socket, name, :error, error_message(reason))

  # ============================================================================
  # Loads and refreshes
  # ============================================================================

  @impl true
  # Everything the load needs is queued from this one message: the
  # provenance is read here, each section's read is the `send_update/3`
  # message its section serves, and `:loaded` is queued last. Queued at
  # once, so a render asked for after this message is served is behind
  # them all — the settled page — while each read is still its own message,
  # so a child LiveView's mount (the topbar, the panel) is answered between
  # them rather than after them all.
  def handle_info(:load, socket) do
    socket = load_provenance(socket)
    load_agents(socket)
    load_notes(socket)
    load_skills(socket)
    socket = offer_pack(socket)
    send(self(), {:refresh, :setup})
    send(self(), :loaded)
    {:noreply, load_models(socket)}
  end

  def handle_info(:loaded, socket), do: {:noreply, assign(socket, :loading, false)}

  # The roster read how its brains stand: the setup is open while the
  # soul's is not connected, and names the crew members whose is not.
  def handle_info({:agents_read, read}, socket),
    do: {:noreply, socket |> assign(:agents_read, read) |> ask_standing()}

  # A press in an editor asks these programs for their lists.
  def handle_info({:ask_programs, names}, socket),
    do: {:noreply, ask(socket, Enum.map(names, &{:ask, &1, :press}))}

  # What Set up asks of the page (`PrismWeb.SetUpComponent`): the
  # program's row made, which the person confirms; the program asked again
  # once a step moved it; a finished sign-in, which is this page's answer
  # of its account; its own terminal opened, or given up; the window
  # closed, its terminal given up with it and what waited on it asked.
  def handle_info({:set_up, :create, name}, socket),
    do: {:noreply, socket |> SetUpComponent.create(name) |> created(name)}

  def handle_info({:set_up, :moved, name}, socket) do
    {:noreply,
     socket
     |> update(:said, &Map.delete(&1, name))
     |> load_section(:setup)
     |> ask([{:ask, name, :press}])}
  end

  def handle_info({:set_up, :signed_in, name}, socket),
    do: {:noreply, update(socket, :accounts, &Map.put(&1, name, :signed_in))}

  def handle_info({:set_up, :terminal, name}, socket),
    do: {:noreply, socket |> assign(:terminal_refused, nil) |> ask([{:terminal, name}])}

  def handle_info({:set_up, :detach}, socket),
    do: {:noreply, socket |> set_up_detached() |> next()}

  def handle_info({:set_up, :close}, socket) do
    {:noreply,
     socket
     |> assign(set_up: nil, set_up_start: nil, terminal_refused: nil)
     |> update(:waiting, &Enum.reject(&1, fn item -> match?({:terminal, _name}, item) end))
     |> set_up_detached()
     |> next()}
  end

  # What the one task out answered, taken only under the focus it was
  # asked under.
  def handle_info({:program_listing, tag, results}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, all_listed(&1, results)})

  def handle_info({:set_up_terminal, tag, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, terminal_opened(&1, result)})

  # What Check again's run answered, taken only under the focus it was
  # asked under; it is no longer out either way.
  def handle_info({:check_all, tag, results}, socket) do
    Process.demonitor(socket.assigns.checking_all, [:flush])
    socket = assign(socket, :checking_all, nil)

    CyfrWeb.ContextGuard.deliver(
      socket,
      tag,
      &{:noreply, Enum.reduce(results, &1, fn result, acc -> checked(acc, result) end)}
    )
  end

  # Check again's run lost before it answered: Checking… ends, and each
  # row it checks says no answer.
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{assigns: %{checking_all: monitor}} = socket
      ),
      do: {:noreply, socket |> assign(:checking_all, nil) |> unchecked()}

  # The task out ended with no answer taken (it was lost, or answered
  # under another focus): what it was doing failed.
  def handle_info(
        {:DOWN, task, :process, _pid, _reason},
        %{assigns: %{out: %{task: task, doing: doing}}} = socket
      ),
      do: {:noreply, socket |> assign(:out, nil) |> lost(doing)}

  # What a key's List its models answered stands as its row's answer on
  # this page, unless a later ask was made since. The kept catalogue is
  # dropped again, so a catalogue read while its card was open does not
  # outlive an always given there.
  def handle_info({:list_models, tag, provider, ref, ask, answer}, socket) do
    socket = asked_out(socket)

    CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
      ctx = socket.assigns.context
      PrismWeb.ModelCatalog.forget(ctx.instance, ctx.athanor_id)
      {:noreply, key_listed(socket, provider, ref, ask, answer)}
    end)
  end

  # A key's List its models lost before it answered: every key's press is
  # offered again, and its row reads as a listing that gave no answer,
  # unless a later ask was made since: a loss is its ask's, as an answer
  # is, and one of an earlier ask ends its own Asking and nothing else.
  def handle_info({:DOWN, monitor, :process, _pid, _reason} = down, socket) do
    case Enum.find(socket.assigns.key_asks, &match?({_provider, {:asking, ^monitor, _ask}}, &1)) do
      {provider, {:asking, _monitor, ask}} when ask < socket.assigns.asks ->
        {:noreply, update(socket, :key_asks, &Map.delete(&1, provider))}

      {provider, _asking} ->
        {:noreply, update(socket, :key_asks, &Map.put(&1, provider, {:failed, @no_answer}))}

      nil ->
        unexpected(down, socket)
    end
  end

  def handle_info(%Cyfr.Bus.Program{}, socket), do: {:noreply, socket}

  # A model reagent arrived (or did not): the agents section reads its
  # status again either way, and the picker's kept catalogue is dropped so
  # the new provider is offered.
  def handle_info({:brain_installed, tag, ref, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &installed(&1, ref, result))

  # The athanor's row changed. A fill completing changes what the page
  # reads, so it is read again.
  def handle_info(%Cyfr.Bus.Notify{kind: :athanor_changed}, socket) do
    if connected?(socket) and not socket.assigns.loading, do: send(self(), :load)
    {:noreply, socket}
  end

  # A vault entry changed, here or in another view: a key's row and each
  # member on a key read their key again, so neither keeps a copy that
  # went stale.
  def handle_info(%Cyfr.Bus.VaultEntryChanged{}, socket) do
    if socket.assigns.loading do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:providers, Aqua.providers(socket.assigns.context))
       |> load_section(:agents)}
    end
  end

  # A pack of scrolls changed, a scroll Aqua wrote among them: the Scrolls
  # group hears it (`ScrollsComponent`). Packs are no part of `aqua.status`,
  # so nothing else is read again.
  def handle_info(%Cyfr.Bus.PacksChanged{}, socket) do
    unless socket.assigns.loading,
      do: send_update(ScrollsComponent, id: "aqua-scrolls-section", heard: true)

    {:noreply, socket}
  end

  # A connection or a program row changed, one added or removed among
  # them: the servers' groups of what Aqua may use read the rows again,
  # one read per notice, so a removed server's group says it is no longer
  # here without a reload.
  def handle_info(%Cyfr.Bus.Connections{}, socket), do: servers_moved(socket)
  def handle_info(%Cyfr.Bus.ProgramRows{}, socket), do: servers_moved(socket)

  def handle_info({:refresh, section}, socket) when section in @sections do
    {:noreply, load_section(socket, section)}
  end

  # The catalogue, async, for the focus it was read under.
  def handle_info({:list_models_result, tag, ask, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &models_loaded(&1, ask, result))

  # A deadline is its ask's: one of an earlier ask says nothing.
  def handle_info({:task_timeout, :models, ask}, socket) do
    if ask < socket.assigns.asks,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :models_loaded, true)}
  end

  def handle_info(msg, socket), do: unexpected(msg, socket)

  defp servers_moved(socket) do
    unless socket.assigns.loading,
      do: send_update(AgentsComponent, id: "aqua-agents", servers_moved: true)

    {:noreply, socket}
  end

  defp unexpected(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # One more ask of this page.
  defp asked(socket), do: update(socket, :asks, &(&1 + 1))

  # The key a List its models names: a saved key no answer has listed
  # yet, or one its last press listed nothing for.
  defp listable(assigns, provider) do
    with [] <- asking(assigns),
         {:ok, keys} <- assigns.providers,
         %{} = key <- Enum.find(keys, &(&1.provider == provider)),
         true <- listable?(Map.put(key, :answer, answer(key, assigns))) do
      key
    else
      _none -> nil
    end
  end

  # The press's run, off the page's process and watched (`watched/2`):
  # its loss ends Asking on its row. It is one of the page's asks,
  # numbered as a listing is (`asked/1`), so only the latest ask speaks.
  # The kept catalogue is dropped as it starts, so no catalogue read
  # before an answer given on its card outlives the press.
  defp list_models(socket, provider, ref) do
    socket = asked(socket)
    ask = socket.assigns.asks
    ctx = socket.assigns.context
    PrismWeb.ModelCatalog.forget(ctx.instance, ctx.athanor_id)

    listing = fn ctx, tag -> {:list_models, tag, provider, ref, ask, Aqua.models(ctx, ref)} end

    case watched(socket, listing) do
      {:ok, monitor} -> put_key_ask(socket, provider, {:asking, monitor, ask})
      {:error, _refused} -> put_key_ask(socket, provider, {:failed, @no_answer})
    end
  end

  # `work` off the page's process, given the page's context and its focus
  # captured: ended with the page (`while_shown/2`), the message it makes
  # sent to the page, and watched, so its loss is the page's to say by the
  # monitor this answers.
  defp watched(socket, work) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    page = self()

    case Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
           send(page, while_shown(page, fn -> work.(ctx, tag) end))
         end) do
      {:ok, task} -> {:ok, Process.monitor(task)}
      {:error, _refused} = refused -> refused
    end
  end

  defp put_key_ask(socket, provider, ask),
    do: update(socket, :key_asks, &Map.put(&1, provider, ask))

  # The key whose List its models is out, and the page once it is back.
  defp asking(assigns),
    do: for({provider, {:asking, _monitor, _ask}} <- assigns.key_asks, do: provider)

  defp asked_out(socket) do
    for {_provider, {:asking, monitor, _ask}} <- socket.assigns.key_asks,
        do: Process.demonitor(monitor, [:flush])

    update(
      socket,
      :key_asks,
      &Map.reject(&1, fn {_provider, ask} -> match?({:asking, _monitor, _ask}, ask) end)
    )
  end

  defp listable?(key),
    do: key.state == :ready and key.need != nil and brain_state(key) in [:unasked, :failed]

  # An answer of an earlier ask changes nothing: its row reads what the
  # page's latest listing says of the key.
  defp key_listed(%{assigns: %{asks: asks}} = socket, _provider, _ref, ask, _answer)
       when ask < asks,
       do: socket

  # A press's models, applied as the page's listing applies the
  # catalogue's (`put_listing/2`): with the brain they name, over every other
  # provider's.
  defp key_listed(socket, provider, ref, _ask, {:ok, ids}) do
    one =
      PrismWeb.ModelCatalog.parse(%{"models" => %{provider => ids}, "refs" => %{provider => ref}})

    held = socket.assigns

    put_listing(socket, %{
      models: Map.merge(held.models_by_provider, one.models),
      refs: Map.merge(held.brain_refs, one.refs),
      errors: Map.delete(held.model_errors, provider),
      refused: Map.delete(held.model_refused, provider)
    })
  end

  # A press that listed nothing: its row reads the answer's own sentence,
  # the provider's or the host's, the person's no among them.
  defp key_listed(socket, provider, _ref, _ask, {_failed, sentence}),
    do: put_key_ask(socket, provider, {:failed, sentence})

  # A listing on the page: the catalogue's whole (`models_loaded/3`), or a
  # key's press over the rest (`key_listed/5`).
  defp put_listing(socket, parsed) do
    socket
    |> assign(:models_by_provider, parsed.models)
    |> assign(:brain_refs, parsed.refs)
    |> assign(:model_errors, parsed.errors)
    |> assign(:model_refused, parsed.refused)
  end

  # An entry's identity: its reference without a version.
  defp identity(ref) when is_binary(ref) do
    case Prima.EntryRef.to_name_ref(ref) do
      {:ok, name_ref} -> name_ref
      {:error, _} -> nil
    end
  end

  defp identity(_none), do: nil

  defp count([_one]), do: "one model"
  defp count(ids), do: "#{length(ids)} models"

  # The administrator's own setup follows Aqua's until they close the link
  # here (`users.prefs`' `admin_setup_closed`), not from the first look.
  defp admin_next?(%Sanctum.Context{platform_admin: true, user_id: user_id} = ctx)
       when is_binary(user_id) do
    case Sanctum.Tenancy.Users.get(ctx.instance, user_id) do
      {:ok, user} -> Sanctum.Tenancy.Users.prefs(user)["admin_setup_closed"] != true
      _unread -> false
    end
  end

  defp admin_next?(_ctx), do: false

  # Shape: %{"models" => %{provider => [ids]}, "refs" => %{...}}. Only
  # the page's latest ask decides what it says: an answer of an earlier
  # one changes nothing.
  defp models_loaded(%{assigns: %{asks: asks}} = socket, ask, _result) when ask < asks,
    do: {:noreply, socket}

  defp models_loaded(socket, _ask, {:ok, result}) do
    {:noreply,
     socket
     |> put_listing(PrismWeb.ModelCatalog.parse(result))
     |> assign(:models_loaded, true)
     |> assign(:models_unread, false)}
  end

  defp models_loaded(socket, _ask, {:error, _reason}),
    do: {:noreply, socket |> assign(:models_loaded, true) |> assign(:models_unread, true)}

  defp installed(socket, ref, result) do
    said =
      case result do
        {:ok, pulled} ->
          PrismWeb.ModelCatalog.forget(
            socket.assigns.context.instance,
            socket.assigns.context.athanor_id
          )

          {:pulled, PrismWeb.PullReceipt.read(pulled)}

        {:error, reason} ->
          {:error, "Could not install #{ref}: #{error_message(reason)}"}
      end

    # The section that owns the button hears which install ended, so an
    # unrelated reload cannot re-enable it mid-download, and says it there.
    send_update(AgentsComponent, id: "aqua-agents", installed: ref, said: said)
    send(self(), {:refresh, :agents})
    send(self(), {:refresh, :setup})
    {:noreply, load_models(socket)}
  end

  # A section's own reload. The roster and the scrolls both read their
  # provenance from one `status` call, so each re-reads it first — a
  # revert changes what the card may offer.
  defp load_section(socket, :agents), do: socket |> load_provenance() |> load_agents()
  defp load_section(socket, :skills), do: socket |> load_provenance() |> load_skills()
  defp load_section(socket, section) when section in [:about, :notes], do: load_notes(socket)

  defp load_section(socket, :setup) do
    ctx = socket.assigns.context

    socket
    |> assign(:providers, Aqua.providers(ctx))
    |> assign(:programs, program_brains(ctx))
    |> ask_standing()
  end

  # The program brains CYFR ships (`Opus.Programs.Definition.brains/0`),
  # each with how the row of its name stands, as a crew member on it
  # reads it (`Aqua.model_status/2`).
  defp program_brains(ctx) do
    brains = Opus.Programs.Definition.brains()
    status = Aqua.model_status(ctx, Enum.map(brains, &%{"name" => &1.name, "program" => &1.name}))

    for brain <- brains do
      {state, _name} = Map.get(status, brain.name, {:model_unavailable, brain.name})
      Map.put(brain, :state, state)
    end
  end

  # The programs whose row stands, shipped or named by a member: all that
  # anything is known of.
  defp standing(programs, read) do
    shipped = for %{state: :ready, name: name} <- programs || [], do: name
    Enum.uniq(shipped ++ ((read || %{})[:listable] || []))
  end

  # Each program whose row stands, asked once for its list when the page
  # first learns it stands, so the page says signed in or out as the
  # program answers now rather than as a turn last left it.
  defp ask_standing(socket) do
    %{programs: programs, agents_read: read, asked_on_load: asked} = socket.assigns

    case Enum.reject(standing(programs, read), &MapSet.member?(asked, &1)) do
      [] ->
        socket

      names ->
        socket
        |> assign(:asked_on_load, MapSet.union(asked, MapSet.new(names)))
        |> ask(Enum.map(names, &{:ask, &1, :load}))
    end
  end

  # ============================================================================
  # One thing at a time
  # ============================================================================

  # What waits is a program's own terminal, opened for Set up
  # (`{:terminal, name}`), or one program's ask, a press's
  # (`{:ask, name, :press}`) or the load's (`{:ask, name, :load}`). An ask
  # authorizes nothing until it answered, so asking takes the last answer
  # away.
  defp ask(socket, items) do
    names = for {:ask, name, _by} <- items, do: name

    socket
    |> update(:listings, &Map.merge(&1, Map.new(names, fn name -> {name, :asking} end)))
    |> update(:waiting, &Enum.reduce(items, &1, fn item, waiting -> enqueue(waiting, item) end))
    |> next()
  end

  # A press goes after the presses before it and ahead of every load ask
  # not yet started, so a person waits for at most the one task out; a
  # load ask goes last. A program waits to be asked once: a press's ask
  # takes the place of its load ask.
  defp enqueue(waiting, {:ask, name, :load} = item) do
    if Enum.any?(waiting, &match?({:ask, ^name, _by}, &1)), do: waiting, else: waiting ++ [item]
  end

  defp enqueue(waiting, item) do
    {presses, loads} =
      waiting
      |> List.delete(load_of(item))
      |> Enum.split_while(&(not match?({:ask, _name, :load}, &1)))

    if item in presses, do: presses ++ loads, else: presses ++ [item | loads]
  end

  defp load_of({:ask, name, :press}), do: {:ask, name, :load}
  defp load_of(_terminal), do: nil

  # What runs next once nothing is out: a terminal Set up asked for before
  # any ask, and no ask while a terminal runs, so one kept folder never
  # runs two of its program at once from here; then the first ask, one
  # program to a task.
  defp next(%{assigns: %{out: nil, waiting: waiting, terminal: terminal}} = socket) do
    case Enum.find(waiting, &match?({:terminal, _name}, &1)) do
      {:terminal, _name} = item ->
        socket |> update(:waiting, &List.delete(&1, item)) |> open_terminal(item)

      nil ->
        case waiting do
          [{:ask, name, _by} = item | _rest] ->
            if match?(%{ended: nil}, terminal),
              do: socket,
              else: socket |> update(:waiting, &List.delete(&1, item)) |> start_listing(name)

          [] ->
            socket
        end
    end
  end

  defp next(socket), do: socket

  defp start_listing(socket, name) do
    socket
    |> update(:accounts, &Map.put(&1, name, :checking))
    |> start({:ask, [name]}, fn ctx, page, tag ->
      results = while_shown(page, fn -> %{name => listing(ctx, name)} end)
      {:program_listing, tag, results}
    end)
  end

  # The person's own running terminal of the program, or one started when
  # none runs: the owner decides which (`programs.open`'s `reuse`), so one
  # kept folder never runs two of the program at once from Set up, and
  # sessions that cannot be read refuse the open. Through the gate like
  # the Programs page's Open, at a default size the frame corrects when it
  # attaches. That call runs to its end.
  defp open_terminal(socket, {:terminal, program} = item) do
    start(socket, item, fn ctx, _page, tag ->
      opened =
        run_to_end(ctx.instance, fn ->
          PrismWeb.Ops.call_tool(ctx, "programs.open", %{
            "name" => program,
            "rows" => 24,
            "cols" => 80,
            "reuse" => true
          })
        end)

      {:set_up_terminal, tag, opened}
    end)
  end

  # The one task out, off the page's process and watched, so a lost one
  # ends what it was doing. It starts a program's holder and can outlive
  # the page, so it holds a ticket of the CYFR's opening, taken before
  # this socket's ends (`Cyfr.HeldTask`); a closing CYFR refuses it, and
  # what it was to do is refused with nothing started.
  defp start(socket, doing, work) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    page = self()

    case Cyfr.HeldTask.start_child(Prism.TaskSupervisor, ctx.instance, fn ->
           send(page, work.(ctx, page, tag))
         end) do
      {:ok, task} -> assign(socket, :out, %{task: Process.monitor(task), doing: doing})
      {:error, reason} -> refused(socket, doing, reason)
    end
  end

  defp refused(socket, {:ask, names}, reason) do
    names
    |> Enum.reduce(socket, fn name, acc -> listed(acc, name, {:error, reason}) end)
    |> next()
  end

  defp refused(socket, {:terminal, _program}, reason),
    do: socket |> assign(:terminal_refused, error_message(reason)) |> next()

  # `fun`, ended with a page that goes as a link would end it: a page that
  # stops normally lets it finish, so no query is cut short there. The
  # link is the watcher's alone: the task's loss is the page's to say, and
  # never takes the page along.
  defp while_shown(page, fun) do
    watcher =
      spawn_link(fn ->
        watched = Process.monitor(page)

        receive do
          {:DOWN, ^watched, :process, ^page, :normal} -> :ok
          {:DOWN, ^watched, :process, ^page, _gone} -> exit(:shutdown)
        end
      end)

    result = fun.()
    Process.unlink(watcher)
    Process.exit(watcher, :kill)
    result
  end

  # One program's listing; one that raised or exited did not answer.
  defp listing(ctx, name) do
    Aqua.program_listing(ctx, %{"program" => name})
  rescue
    _raised -> {:error, :lost}
  catch
    :exit, _reason -> {:error, :lost}
  end

  defp answered(%{assigns: %{out: %{task: task}}} = socket) do
    Process.demonitor(task, [:flush])
    assign(socket, :out, nil)
  end

  defp answered(socket), do: socket

  defp all_listed(socket, results) do
    results
    |> Enum.reduce(answered(socket), fn {name, result}, acc -> listed(acc, name, result) end)
    |> next()
  end

  # An answer is the program's as it is now, so it serves the ask of the
  # same program that waits for it, a press's or the load's, which is not
  # asked again: one listing where a choice made while it was out once
  # waited for a second.
  defp listed(socket, name, result) do
    answer =
      case result do
        {:ok, %{models: _models} = listing} ->
          {:ok, listing}

        # Its driver read it signed out: the row offers its Sign in.
        {:error, {:signed_out, sentence}} ->
          {:signed_out, sentence}

        {:error, reason} ->
          {:error, unlisted_words(socket, reason, AgentsComponent.program_title(name))}
      end

    socket
    |> update(:accounts, &Map.put(&1, name, account(answer)))
    |> update(:waiting, &Enum.reject(&1, fn item -> match?({:ask, ^name, _by}, item) end))
    |> update(:listings, &Map.put(&1, name, answer))
  end

  # What an answer says of the account: signed in or out as the program
  # said, nil when it said neither, and not checked when no answer came.
  defp account({:ok, %{account: account}}), do: account
  defp account({:signed_out, _sentence}), do: :signed_out
  defp account({:error, _unlisted}), do: :not_checked

  defp lost(socket, {:ask, names}) do
    names
    |> Enum.reduce(socket, fn name, acc -> listed(acc, name, {:error, :lost}) end)
    |> next()
  end

  defp lost(socket, {:terminal, _program}),
    do: socket |> assign(:terminal_refused, "Its terminal did not open. Try again.") |> next()

  # Set up's terminal, shown in its window; one that did not open says
  # why there.
  defp terminal_opened(%{assigns: %{out: %{doing: {:terminal, program}}}} = socket, result) do
    socket = answered(socket)

    case result do
      {:ok, %{session: session}} ->
        shown = %{session: session, name: program, panel: "set-up", back: nil}
        socket |> TerminalComponent.show(shown) |> next()

      {:error, reason} ->
        socket |> assign(:terminal_refused, error_message(reason)) |> next()
    end
  end

  defp terminal_opened(socket, _result), do: socket

  # Set up's terminal given up: the page detaches, which ends nothing.
  defp set_up_detached(%{assigns: %{terminal: %{panel: "set-up"}}} = socket),
    do: TerminalComponent.detach(socket)

  defp set_up_detached(socket), do: socket

  # The program's row made, once the person confirms it
  # (`SetUpComponent.create/2`), made again once confirmed.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:set_up_create, name} = tag, tool, args, socket),
    do: {:noreply, socket |> SetUpComponent.create(tag, tool, args) |> created(name)}

  # The row Set up added is asked for its list once its install ends
  # (`{:set_up, :moved, name}`), never as it first stands: its program is
  # not there yet.
  defp created({:made, socket}, name) do
    socket
    |> update(:asked_on_load, &MapSet.put(&1, name))
    |> load_section(:setup)
  end

  defp created({:not_made, socket}, _name), do: socket

  # Why a list did not come, said as that (signed out is said by
  # `listed/3` itself): the program's sentence, no room, packs not made ready
  # or a driver on another brain wire (the refusal's own sentence), or no
  # answer.
  defp unlisted_words(_socket, reason, _title)
       when reason in [:packs_unready, :packs_moved, :old_driver, :new_driver],
       do: Prima.Refusal.message(reason)

  defp unlisted_words(_socket, {:refused, sentence}, _title) when is_binary(sentence),
    do: sentence

  defp unlisted_words(_socket, :closing, _title), do: Prima.Refusal.message(:closing)

  # No room: what holds the memory, the person's own programs by name.
  defp unlisted_words(socket, {:refused, {:capacity, held}, _boot}, title),
    do: no_room(socket, title, held)

  defp unlisted_words(socket, {:refused, :capacity, _boot}, title),
    do: no_room(socket, title, nil)

  defp unlisted_words(_socket, _unanswered, title),
    do: "#{title} did not answer, so its list of models is not shown."

  defp no_room(socket, title, held) do
    actor = Sanctum.Context.actor(socket.assigns.context)
    Prima.Refusal.message(Opus.Programs.full(actor, title, held))
  end

  # The person may have signed in on Set up's terminal: its program is
  # asked once it ends, and what waited on it then.
  @impl PrismWeb.TerminalComponent
  def terminal_ended(socket, %{panel: "set-up", name: name}),
    do: ask(socket, [{:ask, name, :press}])

  def terminal_ended(socket, %{}), do: next(socket)
  def terminal_ended(socket, nil), do: socket

  @impl PrismWeb.TerminalComponent
  def terminal_dismissed(socket), do: socket |> TerminalComponent.detach() |> next()

  # Every unit's provenance, keyed by its path in the tree: shipped and
  # unedited, shipped but edited here, or the athanor's own. What a card
  # may offer — delete, revert, nothing — is read from this, never guessed
  # from a name.
  defp load_provenance(socket) do
    provenance =
      case PrismWeb.AquaLive.Section.call_aqua(socket.assigns.context, "status", %{}) do
        {:ok, %{files: files}} when is_list(files) ->
          Map.new(files, fn %{path: path, state: state} -> {path, state} end)

        _ ->
          %{}
      end

    assign(socket, :provenance, provenance)
  end

  # Each section reads itself when told, with the provenance as it is now.
  defp load_agents(socket) do
    send_update(AgentsComponent,
      id: "aqua-agents",
      provenance: socket.assigns.provenance,
      load: true
    )

    socket
  end

  defp load_notes(socket) do
    send_update(NotesComponent, id: "aqua-notes-section", load: true)
    socket
  end

  defp load_skills(socket) do
    send_update(ScrollsComponent,
      id: "aqua-scrolls-section",
      provenance: socket.assigns.provenance,
      load: true
    )

    socket
  end

  # The offer the address named, handed to the Scrolls group once: a
  # later read of the group opens no sheet again.
  defp offer_pack(%{assigns: %{pack_offer: id}} = socket) when is_binary(id) do
    if connected?(socket),
      do: send_update(ScrollsComponent, id: "aqua-scrolls-section", pack_offer: id)

    assign(socket, :pack_offer, nil)
  end

  defp offer_pack(socket), do: socket

  # The catalogue asked, under the number of its ask.
  defp load_models(socket) do
    socket = asked(socket)

    case PrismWeb.ModelCatalog.load(socket.assigns.context, socket.assigns.asks) do
      :ok -> socket
      :unavailable -> assign(socket, :models_loaded, true)
    end
  end

  @doc """
  Programs and keys: what Aqua and its crew think with. A row for each
  program brain CYFR ships (`Opus.Programs.Definition.brains/0`), its
  state as this page's own ask of it answered (`AgentsComponent.known/3`)
  and one button for its next step: Not installed, with Set up; Needs
  sign-in, with Sign in, which opens Set up on its sign-in; Ready, with
  the plan its account answer named, only once that answer said signed
  in; Checking while it is asked. Then a row for each key: no key, with
  Add key; a saved key as its provider answered its `models` call
  (`brain_state/1`), with Change key for the person's own, each leading
  to the Vault page, or, never asked or its last press answering no list, with List
  its models, its row reading that answer's own sentence. A row its
  provider refused or left unanswered says what it said under its words.
  What a row's button caused is said under that row. The
  heading says when the programs were last checked, with Check again.
  """
  attr :programs, :any, required: true
  attr :providers, :any, required: true
  attr :known, :map, required: true
  attr :listings, :map, required: true
  attr :said, :map, required: true
  attr :checking_all, :any, required: true
  attr :athanor, :any, required: true
  attr :model_errors, :map, required: true
  attr :model_refused, :map, required: true
  attr :models_loaded, :boolean, required: true
  attr :models_unread, :boolean, required: true
  attr :models_by_provider, :map, required: true
  attr :key_asks, :map, default: %{}

  def programs_panel(assigns) do
    keys =
      case assigns.providers do
        {:ok, providers} -> Enum.map(providers, &Map.put(&1, :answer, answer(&1, assigns)))
        _unread -> []
      end

    programs = assigns.programs || []
    installed = for %{state: :ready, name: name} <- programs, do: name

    checked =
      installed
      |> Enum.map(&get_in(assigns.known, [&1, :checked, :at]))
      |> Enum.filter(&match?(%DateTime{}, &1))
      |> Enum.max(DateTime, fn -> nil end)

    assigns =
      assigns
      |> assign(:keys, keys)
      |> assign(:pressing, asking(assigns) != [])
      |> assign(:rows, programs)
      |> assign(:installed, installed)
      |> assign(:checked, checked)

    ~H"""
    <section
      id="aqua-programs"
      class="@container rounded-lg border border-gray-800 bg-gray-900/60 @2xl:col-start-1 @2xl:row-start-2"
    >
      <div class="flex flex-wrap items-baseline gap-x-4 gap-y-1 border-b border-gray-800 px-4 py-3">
        <h3 class="text-sm font-medium text-gray-100">Programs and keys</h3>
        <p class="text-xs text-gray-400">What Aqua and its crew think with. One is enough.</p>
        <p
          :if={@installed != []}
          class="ml-auto flex items-baseline gap-1 text-xs text-gray-500"
          data-test="checked"
        >
          <span :if={@checked}>Checked <.ago at={@checked} /> ·</span>
          <button
            type="button"
            phx-click="check_all"
            disabled={@checking_all != nil}
            data-test="check-all"
            class="text-indigo-300 hover:underline disabled:text-gray-500 disabled:no-underline"
          >
            {if @checking_all, do: "Checking…", else: "Check again"}
          </button>
        </p>
      </div>

      <p
        :if={match?({:error, _}, @providers)}
        data-test="keys-unavailable"
        class="px-4 py-2 text-xs text-amber-300"
      >
        The keys this CYFR can connect cannot be read right now — try again.
      </p>

      <div class="divide-y divide-gray-800/70">
        <div
          :for={program <- @rows}
          id={"aqua-program-" <> program.name}
          data-state={SetUpComponent.state(program, @known)}
          class="px-4 py-3"
        >
          <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 @lg:grid-cols-[9rem_minmax(0,1fr)_minmax(0,11rem)_auto]">
            <span class="text-sm font-medium text-gray-100">{program.title}</span>
            <span class="hidden text-xs text-gray-400 @lg:block">
              {SetUpComponent.need(program)}
            </span>
            <span
              class={[
                "order-last col-span-2 text-xs @lg:order-none @lg:col-span-1",
                SetUpComponent.state_class(program, @known)
              ]}
              data-test="program-state"
            >
              {state_words(program, @known)}
            </span>
            <span class="justify-self-end">
              <.program_button program={program} known={@known} athanor={@athanor} />
            </span>
          </div>
          <.row_said
            :if={said = row_said(program.name, @said, @listings, @known)}
            said={said}
          />
        </div>

        <div id="aqua-keys" class="divide-y divide-gray-800/70">
          <p
            :if={@models_unread and @keys != []}
            data-test="models-unread"
            class="px-4 py-2 text-xs text-amber-300"
          >
            The models these keys list cannot be read right now.
            <button type="button" phx-click="read_models" class="text-indigo-300 hover:underline">
              Try again
            </button>
          </p>
          <p :if={@providers == {:ok, []}} data-test="no-keys" class="px-4 py-3 text-xs text-gray-400">
            No key here yet ·
            <.link
              navigate={PrismWeb.Focus.path(@athanor, "/compendium")}
              class="text-indigo-300 hover:underline"
            >
              Add a model from the Compendium
            </.link>
          </p>
          <div
            :for={key <- @keys}
            id={"aqua-key-" <> key.provider}
            data-state={key.state}
            class="px-4 py-3"
          >
            <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 @lg:grid-cols-[9rem_minmax(0,1fr)_minmax(0,11rem)_auto]">
              <span class="text-sm font-medium text-gray-100">{key_title(key)}</span>
              <span
                data-test="key-need"
                class="order-last col-span-2 text-xs text-gray-400 wrap-anywhere @lg:order-none @lg:col-span-1"
              >
                {row_line(key)}
              </span>
              <span
                class={[
                  "order-last col-span-2 min-w-0 text-xs wrap-anywhere @lg:order-none @lg:col-span-1",
                  key_class(key)
                ]}
                data-test="key-state"
              >
                {key_words(key)}
              </span>
              <span class="self-start justify-self-end">
                <.key_button key={key} athanor={@athanor} pressing={@pressing} />
              </span>
            </div>
            <.row_said :if={said = @said[key.provider]} said={said} />
            <p
              :if={sentence = provider_said(key)}
              data-test="key-answer"
              class="mt-1 text-xs text-amber-300 wrap-anywhere"
            >
              {sentence}
            </p>
            <p
              :if={(brain_state(key) == :not_connected and key.need) && !key.shared}
              data-test="replace-key"
              class="mt-1 text-xs text-gray-400"
            >
              If the key is wrong,
              <.link
                navigate={PrismWeb.Focus.path(@athanor, "/vault")}
                class="text-indigo-300 hover:underline"
              >replace it in the Vault</.link> with its Rotate button.
            </p>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :program, :map, required: true
  attr :known, :map, required: true
  attr :athanor, :any, required: true

  # A program row's one button: its next step (`SetUpComponent.row_button/1`),
  # or the way to the Programs page for a row turned off or unfit there.
  defp program_button(assigns) do
    ~H"""
    <.link
      :if={SetUpComponent.state(@program, @known) in ["program_disabled", "program_unfit"]}
      navigate={
        PrismWeb.Focus.path(
          @athanor,
          "/programs?" <> URI.encode_query(%{"name" => @program.name})
        )
      }
      data-test="open-program"
      class="text-xs text-indigo-300 hover:underline"
    >
      Open in Programs
    </.link>
    <SetUpComponent.row_button program={@program} known={@known} />
    """
  end

  attr :key, :map, required: true
  attr :pressing, :boolean, default: false
  attr :athanor, :any, required: true

  # A key row's buttons: List its models where a press may ask it, shown
  # disabled while another key's is out, and the way to the Vault page,
  # Add key, or Change key for the person's own saved key.
  defp key_button(assigns) do
    ~H"""
    <button
      :if={listable?(@key)}
      type="button"
      disabled={@pressing}
      phx-click="list_models"
      phx-value-provider={@key.provider}
      data-test="list-models"
      class="rounded border border-gray-700 hover:bg-gray-800 px-3 py-1 text-xs font-medium text-gray-100"
    >
      List its models
    </button>
    <%= cond do %>
      <% @key.shared -> %>
      <% @key.state == :needs_key -> %>
        <.link
          navigate={vault_path(@athanor, @key)}
          data-test="add-key"
          class="rounded border border-gray-700 hover:bg-gray-800 px-3 py-1 text-xs font-medium text-gray-100"
        >
          Add key
        </.link>
      <% @key.state == :ready and @key.need != nil -> %>
        <.link
          navigate={vault_path(@athanor, @key)}
          data-test="change-key"
          class="rounded px-3 py-1 text-xs text-gray-300 hover:bg-gray-800"
        >
          Change key
        </.link>
      <% true -> %>
    <% end %>
    """
  end

  # The Vault page's form for a key's brain: it reads the need the brain
  # declares from its reference, as plain hints.
  defp vault_path(athanor, key),
    do: PrismWeb.Focus.path(athanor, "/vault?" <> URI.encode_query(%{"need" => key.ref}))

  attr :said, :any, required: true

  # What a row's button caused, said under that row.
  defp row_said(assigns) do
    ~H"""
    <p
      role="status"
      data-test="row-said"
      class={[
        "mt-1 text-xs wrap-anywhere",
        if(elem(@said, 0) == :error, do: "text-amber-300", else: "text-gray-400")
      ]}
    >
      {elem(@said, 1)}
    </p>
    """
  end

  # A row's own notice, else why its program's list did not come, or what
  # the program said as it answered signed out.
  defp row_said(name, said, listings, known) do
    case {said[name], listings[name], get_in(known, [name, :account])} do
      {{_kind, _sentence} = notice, _listing, _account} -> notice
      {nil, {:error, sentence}, :not_checked} -> {:error, sentence}
      {nil, {:signed_out, sentence}, :signed_out} -> {:error, sentence}
      _none -> nil
    end
  end

  # A program row's state in the words every page gives it
  # (`SetUpComponent.state_words/2`), and a row turned off, unfit or
  # unread by why.
  defp state_words(program, known) do
    case SetUpComponent.state(program, known) do
      state when state in ["program_disabled", "program_unfit"] ->
        plan_line(String.to_existing_atom(state))

      _standing ->
        SetUpComponent.state_words(program, known) || unready_line(:model_unavailable)
    end
  end

  defp key_title(%{provider: provider}), do: provider <> " key"

  defp key_words(%{state: :needs_key}), do: "No key"
  defp key_words(%{state: :model_unavailable}), do: unready_line(:model_unavailable)

  defp key_words(key) do
    case brain_state(key) do
      :listed -> count(elem(key.answer, 1)) <> " listed"
      :asking -> "Asking…"
      :unread -> "Not read"
      :failed -> elem(key.answer, 1)
      _other -> standing_line(key)
    end
  end

  defp key_class(key) do
    cond do
      key.state != :ready -> "text-amber-300"
      brain_state(key) == :listed -> "text-gray-300"
      down?(brain_state(key)) -> "text-amber-300"
      true -> "text-gray-400"
    end
  end

  defp plan_line(:program_disabled), do: "Turned off on the Programs page"

  defp plan_line(:program_unfit),
    do:
      "Not one Aqua can run on: a program whose talk is brain, with a kept folder and a command that starts with its driver"

  defp shared_line(%{owner: owner, person_daily: cap}) when is_integer(cap),
    do: "#{owner}'s key, shared with you, up to #{cap} requests a day"

  defp shared_line(%{owner: owner}), do: "#{owner}'s key, shared with you"

  # A shared key says whose it is; any other row says what connecting it
  # needs.
  defp row_line(%{shared: shared}) when is_map(shared), do: shared_line(shared)
  defp row_line(%{need: need}), do: need_line(need)

  defp need_line(nil), do: "needs nothing to connect"

  defp need_line(%{reason: reason}) when is_binary(reason), do: "a key: " <> reason
  defp need_line(%{qualifier: provider}) when is_binary(provider), do: "a key from " <> provider
  defp need_line(_need), do: "a key"

  defp unready_line(:model_unavailable), do: "It cannot be read right now — try again"

  # What the provider of a brain whose key is saved answered its `models`
  # call: its models, what it said instead (refusing the key, or for any
  # other reason), `:unread` when the last listing as a whole could not
  # be read, `:asking` while the page's first listing is out, and nil
  # when the listing came back with nothing for it.
  defp answer(%{state: :ready, provider: provider}, assigns) do
    cond do
      ids = assigns.models_by_provider[provider] -> {:ok, ids}
      sentence = assigns.model_refused[provider] -> {:refused, sentence}
      sentence = assigns.model_errors[provider] -> {:error, sentence}
      assigns.models_unread -> :unread
      not assigns.models_loaded -> :asking
      asked = assigns.key_asks[provider] -> pressed(asked)
      true -> nil
    end
  end

  defp answer(_brain, _assigns), do: nil

  # A key's press as its row reads it.
  defp pressed({:asking, _monitor, _ask}), do: :asking
  defp pressed(failed), do: failed

  # How a brain whose key is saved stands: a key bound is not a key the
  # provider takes, and a listing is what the provider showed, not a
  # verdict on the key (OpenRouter lists its models to any key).
  defp brain_state(%{answer: {:ok, [_ | _]}}), do: :listed
  defp brain_state(%{answer: {:ok, []}}), do: :no_models
  defp brain_state(%{answer: {:refused, _sentence}}), do: :not_connected
  defp brain_state(%{answer: {:error, _sentence}}), do: :no_answer
  defp brain_state(%{answer: :asking}), do: :asking
  defp brain_state(%{answer: :unread}), do: :unread
  defp brain_state(%{answer: {:failed, _class}}), do: :failed
  defp brain_state(_unasked), do: :unasked

  # The states no crew member can work on.
  defp down?(state), do: state in [:no_models, :not_connected, :no_answer, :failed]

  # What the provider of a row the catalogue read refused or unanswered
  # said, as it gave it.
  defp provider_said(%{answer: {kind, sentence}}) when kind in [:refused, :error],
    do: sentence

  defp provider_said(_key), do: nil

  defp standing_line(brain) do
    case {brain_state(brain), brain} do
      {:no_models, _brain} -> "No models"
      {:not_connected, _brain} -> "Not connected"
      {:no_answer, _brain} -> @no_answer
      {:unasked, %{need: nil}} -> "Ready"
      {:unasked, _brain} -> "Not listed yet"
    end
  end

  # Why each crew member on a key cannot work, in its key row's words, by
  # the member's name: none for a member on a program, or whose key reads
  # up.
  defp crew_down(read, providers, assigns) do
    keys =
      case providers do
        {:ok, keys} -> Enum.map(keys, &Map.put(&1, :answer, answer(&1, assigns)))
        _unread -> []
      end

    for %{name: name, agent: agent} <- (read || %{})[:members] || [],
        down = down_line(agent, keys),
        into: %{},
        do: {name, down}
  end

  defp down_line(%{"brain_ref" => ref}, keys) when is_binary(ref) do
    with %{provider: provider} = key <- Enum.find(keys, &(identity(&1.ref) == identity(ref))),
         true <- key.state == :ready do
      case brain_state(key) do
        :not_connected -> "#{provider} is not connected."
        :no_models -> "#{provider} answered with no models."
        :no_answer -> "#{provider} gave no answer."
        _up -> nil
      end
    else
      _none -> nil
    end
  end

  defp down_line(_agent, _keys), do: nil

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    standing = standing(assigns.programs, assigns.agents_read)
    known = AgentsComponent.known(assigns.context, standing, assigns.accounts)
    program = assigns.set_up && Opus.Programs.Definition.brain(assigns.set_up)

    # `rendered` has the roster render, and so read what is known, whenever
    # the page does.
    assigns =
      assigns
      |> assign(:standing, standing)
      |> assign(:known, known)
      |> assign(:rendered, make_ref())
      |> assign(:down, crew_down(assigns.agents_read, assigns.providers, assigns))
      |> assign(:set_up_program, program)
      |> assign(:set_up_facts, program && set_up_facts(assigns, program.name, known))

    ~H"""
    <div class="space-y-6">
      <.live_loading :if={@loading} message="Loading Aqua…" />

      <%!-- Two columns while the page (its main, a size container) holds
            them, never by the window's width: beside Aqua's docked panel a
            wide screen's page is narrow. Each section is a size container
            too, and its rows follow its own width. --%>
      <div class="grid grid-cols-1 gap-4 @2xl:grid-cols-[minmax(0,1.6fr)_minmax(0,1fr)] @2xl:grid-rows-[auto_auto_1fr] @2xl:items-start">
        <.programs_panel
          programs={@programs}
          providers={@providers}
          known={@known}
          listings={@listings}
          said={@said}
          checking_all={@checking_all}
          athanor={@athanor}
          model_errors={@model_errors}
          model_refused={@model_refused}
          models_loaded={@models_loaded}
          models_unread={@models_unread}
          models_by_provider={@models_by_provider}
          key_asks={@key_asks}
        />

        <.live_component
          module={AgentsComponent}
          id="aqua-agents"
          context={@context}
          canvases_asked={@canvases_asked}
          athanor={@athanor}
          provenance={@provenance}
          models_by_provider={@models_by_provider}
          brain_refs={@brain_refs}
          standing={@standing}
          rendered={@rendered}
          program_listings={@listings}
          program_accounts={@accounts}
          providers={@providers}
          down={@down}
        />
      </div>

      <p :if={@admin_next} data-test="admin-next" class="text-xs">
        <.link
          navigate={PrismWeb.Focus.path(@athanor, "/settings/setup")}
          class="text-indigo-300 hover:underline"
        >
          Next: set up this CYFR for the people you let in
        </.link>
        <button
          type="button"
          phx-click="admin_next_close"
          aria-label="Close: do not show this again"
          title="Do not show this again"
          data-test="admin-next-close"
          class="ml-2 rounded px-2 py-1 text-gray-400 hover:bg-gray-800 hover:text-gray-200"
        >
          ×
        </button>
      </p>

      <.live_component module={NotesComponent} id="aqua-notes-section" context={@context} />

      <.live_component
        module={RestoreComponent}
        id="aqua-restore-section"
        context={@context}
        loaded={not @loading}
      />

      <.live_component
        module={SetUpComponent}
        id="set-up"
        context={@context}
        program={@set_up_program}
        start={@set_up_start}
        facts={@set_up_facts}
        terminal={@terminal}
      />

      <.live_component
        module={SystemLayer}
        id={SystemLayer.layer_id()}
        context={@context}
        athanor_route={@athanor_route}
        athanor_name={@athanor && @athanor.name}
      />
    </div>
    """
  end

  # What Set up reads of its program from this page (`SetUpComponent.facts/3`):
  # its row as the page read it, what this page's ask of it answered and
  # why its terminal did not open.
  defp set_up_facts(assigns, name, known) do
    row = Enum.find_value(assigns.programs || [], &(&1.name == name && &1.state))
    SetUpComponent.facts(row, known[name], assigns.terminal_refused)
  end
end
