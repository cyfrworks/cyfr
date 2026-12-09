# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive do
  @moduledoc """
  The athanor's Aqua, at `/a/<athanor>/aqua`: the soul and the crew it
  hands jobs to — the soul with its prompt, the capability allowlist the
  crew runs under too and the crew member whose brain it runs on, a crew
  member with a brain, what it is good at and what to avoid, and no
  prompt — the athanor's own
  (`Compendium.AquaTemplate` seeds the soul), edited by its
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
  of every file in the tree, the model catalogue, the grant it asked its
  system layer for — and loads one section per message, so a child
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
  (`PrismWeb.SystemLayer`); a key's opens its grant there, whose sheet
  takes the key in CYFR's own credential prompt, or asks only the grant
  for a brain that needs nothing else of the person. A grant for a brain
  ends in one `models` call (`Aqua.models/2`) whose answer the row shows,
  so a key the provider refuses reads as the provider says. Check again
  checks every installed program once (`mcp_servers.test`), and the
  panel says when the last check was. Which crew member Aqua runs on is a
  mark on that member's row, and each other member's row offers Run Aqua
  on it (`AgentsComponent`), which asks nothing. A source whose consent
  moved is consented again in the page's system layer. A notice is said
  beside the button that caused it.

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

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Aqua")
      |> assign(:active_nav, "aqua")
      |> assign(:loading, true)
      |> assign(:provenance, %{})
      |> assign(:stale_consents, {:ok, []})
      |> assign(:models_by_provider, %{})
      |> assign(:brain_refs, %{})
      # What a provider that listed no models said instead, by provider:
      # one that refused the key, and any other.
      |> assign(:model_refused, %{})
      |> assign(:model_errors, %{})
      # The page's asks, numbered: each ask, a catalogue's or a grant's
      # of one brain, carries its number and its answer comes back with
      # it; `answered_at` is the number of the ask whose answer the page
      # last applied for a provider, and only an answer to a later ask
      # replaces it.
      |> assign(:asks, 0)
      |> assign(:answered_at, %{})
      |> assign(:models_loaded, false)
      # The grant prompt this page asked its system layer for: its id and
      # the entry it grants, and the count prompt ids are numbered by.
      |> assign(:grant_prompt, nil)
      |> assign(:prompt_seq, 0)
      # Programs and keys: the brains the page offers, how the roster's
      # brains stand, the program brains, each one's listing once a press
      # asked for it, the programs waiting, in the order they run
      # (`enqueue/2`), the one task out, the program Set up is open on and
      # how it was opened, what each row last said beside its button, the
      # check of every program while it runs, and whether the page leads
      # to the administrator's own setup.
      |> assign(:canvases_asked, false)
      |> assign(:providers, nil)
      |> assign(:asking, %{})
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
      |> assign(:checking_all, false)
      |> assign(:admin_next, admin_next?(socket.assigns[:context]))

    # Subscribe before the load asks whether the athanor is ready: a fill
    # that finishes in between must still reach this page.
    if connected?(socket) and socket.assigns[:context] do
      actor = Sanctum.Context.actor(socket.assigns.context)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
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

  # `?canvases=1` opens the canvas settings.
  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, assign(socket, :canvases_asked, params["canvases"] == "1")}

  @grant_gone "That grant is no longer there: reload the page to see your grants as they stand."

  # The button pressed says what its grant is for: a source's own (the
  # banner's Grant again, Aqua's grant line) sends `source`, a brain's
  # (its setup step, its key) does not. An entry can be both, so the
  # ref alone cannot tell.
  #
  # The banner's Grant again names the grant its row compared: opened by
  # that grant's label, so a grant under a name of its own is given again,
  # never a second one beside it.
  @impl true
  def handle_event("open_consent", %{"ref" => ref, "profile" => profile_id} = params, socket)
      when is_binary(ref) and ref != "" and is_binary(profile_id) and profile_id != "" do
    case PrismWeb.Ops.call_tool(socket, "profile/list", %{"ref" => ref}) do
      {:ok, %{profiles: profiles}} ->
        case Enum.find(profiles, &(&1[:id] == profile_id)) do
          %{label: label} when is_binary(label) ->
            {:noreply, ask_grant(socket, ref, source?(params), label)}

          _gone ->
            {:noreply, put_flash(socket, :error, @grant_gone)}
        end

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Cannot ask for this grant: #{error_message(reason)}")}
    end
  end

  def handle_event("open_consent", %{"ref" => ref} = params, socket)
      when is_binary(ref) and ref != "" do
    {:noreply, ask_grant(socket, ref, source?(params))}
  end

  # A program's row button: Set up opens the window on its steps, Sign in
  # opens it on its sign-in, started.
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
  # off the page's process; each check is known with its time
  # (`Opus.Brain.check/3`), and a refusal is said on its row.
  def handle_event("check_all", _params, %{assigns: %{checking_all: false}} = socket) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    names = for %{state: :ready, name: name} <- socket.assigns.programs || [], do: name

    {:noreply,
     socket
     |> assign(:checking_all, true)
     |> start_async(:check_all, fn ->
       {tag,
        for name <- names do
          {name, PrismWeb.Ops.call_tool(ctx, "mcp_servers/test", %{"name" => name})}
        end}
     end)}
  end

  def handle_event("check_all", _params, socket), do: {:noreply, socket}

  # The grant for `ref`, asked in the page's system layer, whose sheet
  # binds the key; a walk that cannot be read is said instead, on the
  # key's row or, for a source, at the top. The prompt keeps whether it
  # consents a source or grants a brain.
  defp ask_grant(socket, ref, source?, label \\ nil) do
    seq = socket.assigns.prompt_seq + 1
    id = "grant-#{seq}"
    socket = assign(socket, :prompt_seq, seq)

    case SystemLayer.grant_prompt(socket, id, ref, if(label, do: [label: label], else: [])) do
      {:ok, prompt} ->
        SystemLayer.show(prompt)
        assign(socket, :grant_prompt, {id, ref, source?})

      {:error, reason} ->
        sentence = "Cannot ask for this grant: #{error_message(reason)}"

        if source?,
          do: put_flash(socket, :error, sentence),
          else: said(socket, provider_of(socket, ref), :error, sentence)
    end
  end

  # What a row says beside its button, by the row's name; nil names none.
  defp said(socket, nil, _kind, _sentence), do: socket

  defp said(socket, row, kind, sentence),
    do: update(socket, :said, &Map.put(&1, row, {kind, sentence}))

  @impl true
  def handle_async(:check_all, {:ok, {tag, results}}, socket) do
    socket = assign(socket, :checking_all, false)

    CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
      {:noreply,
       Enum.reduce(results, socket, fn
         {name, {:ok, %{status: "ready"}}}, acc ->
           update(acc, :said, &Map.delete(&1, name))

         {name, {:ok, %{error: sentence}}}, acc when is_binary(sentence) ->
           said(acc, name, :error, sentence)

         {name, {:error, reason}}, acc ->
           said(acc, name, :error, error_message(reason))
       end)}
    end)
  end

  def handle_async(:check_all, {:exit, _reason}, socket), do: {:noreply, socket}

  # ============================================================================
  # Loads and refreshes
  # ============================================================================

  # The grant this page asked for. Granted, the model got its key: the
  # kept catalogue predates the key, so it is dropped before the re-read —
  # a key bound here shows in the picker now, not when the entry lapses.
  # The same prompt binds a model's key and re-consents a source whose
  # closure moved, so what it says names what was consented. A refused
  # commit leaves the prompt open; anything else ended it.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_report(id, outcome, %{assigns: %{grant_prompt: {id, ref, source?}}} = socket) do
    case outcome do
      :confirmed ->
        {:noreply, socket |> assign(:grant_prompt, nil) |> granted(ref, source?)}

      {:refused, reason} when reason != :invalid_prompt ->
        {:noreply, socket}

      _ended ->
        {:noreply, assign(socket, :grant_prompt, nil)}
    end
  end

  def system_layer_report(_id, _outcome, _socket), do: :pass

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
  def handle_info({:set_up, :create, name}, socket), do: {:noreply, create(socket, name)}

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

  # The task out ended with no answer taken (it was lost, or answered
  # under another focus): what it was doing failed.
  def handle_info(
        {:DOWN, task, :process, _pid, _reason},
        %{assigns: %{out: %{task: task, doing: doing}}} = socket
      ),
      do: {:noreply, socket |> assign(:out, nil) |> lost(doing)}

  def handle_info(%Cyfr.Bus.Program{}, socket), do: {:noreply, socket}

  # A connected brain's answer to its one `models` call, for the focus it
  # was asked under.
  def handle_info({:setup_answer, tag, ref, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &answered(&1, ref, result))

  # A model reagent arrived (or did not): the agents section reads its
  # status again either way, and the picker's kept catalogue is dropped so
  # the new provider is offered.
  def handle_info({:brain_installed, tag, ref, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &installed(&1, ref, result))

  # The athanor's row changed. A fill completing mints the consents the
  # page reports on, so it is read again.
  def handle_info(%Cyfr.Bus.Notify{kind: :athanor_changed}, socket) do
    if connected?(socket) and not socket.assigns.loading, do: send(self(), :load)
    {:noreply, socket}
  end

  def handle_info({:refresh, section}, socket) when section in @sections do
    {:noreply, load_section(socket, section)}
  end

  # The catalogue, async, for the focus it was read under.
  def handle_info({:list_models_result, tag, ask, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &models_loaded(&1, ask, result))

  def handle_info({:task_timeout, :models}, socket) do
    {:noreply, assign(socket, :models_loaded, true)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # A brain's grant is answered by its one `models` call, which also fills
  # the picker for that brain (`answered/3`): the catalogue is not asked
  # again, which would ask the same brain a second time. A source was
  # consented.
  defp granted(socket, ref, source?) do
    PrismWeb.ModelCatalog.forget(
      socket.assigns.context.instance,
      socket.assigns.context.athanor_id
    )

    socket =
      if source?,
        do: consented(socket, short_ref(ref)),
        else: ask_models(socket, ref)

    socket
    |> load_section(:agents)
    |> load_section(:setup)
  end

  defp consented(socket, name),
    do: socket |> put_flash(:info, "#{name} consented.") |> load_models()

  # Connecting a brain makes one `models` call, run off the page's process,
  # and shows what the provider answered: a key that is bound is not yet a
  # key the provider takes.
  defp ask_models(socket, ref) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    lv = self()
    logger_metadata = Prima.LoggerContext.capture()

    Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
      Prima.LoggerContext.restore(logger_metadata)
      send(lv, {:setup_answer, tag, ref, Aqua.models(ctx, ref)})
    end)

    socket
    |> said(
      provider_of(socket, ref),
      :info,
      "Saved. Asking #{brain_name(ref)} whether it takes the key…"
    )
    |> asked()
    |> then(
      &update(&1, :asking, fn asking -> Map.put(asking, identity(ref), &1.assigns.asks) end)
    )
  end

  # The one answer stands for the brain it came from, found by its
  # identity, publisher kept and version aside, as the catalogue's answer
  # for it would: a models list replaces what the picker held for it, and
  # a refusal takes its models away and is kept as what the provider said,
  # since a key the provider refused offers none of them.
  defp answered(socket, ref, result) do
    provider = provider_of(socket, ref)
    {at, asking} = Map.pop(socket.assigns.asking, identity(ref))
    socket = assign(socket, :asking, asking)

    # An answer no ask of this page is waiting on was asked now.
    {at, socket} = if at, do: {at, socket}, else: {socket.assigns.asks + 1, asked(socket)}

    socket =
      case result do
        {:ok, ids} ->
          said(socket, provider, :info, "#{brain_name(ref)} answered with #{count(ids)}.")

        {_refused_or_error, sentence} ->
          said(socket, provider, :error, "#{brain_name(ref)} answered: #{sentence}")
      end

    {:noreply, picked(socket, provider, result, ref, at)}
  end

  # One more ask of this page.
  defp asked(socket), do: update(socket, :asks, &(&1 + 1))

  defp picked(socket, nil, _answer, _ref, _at), do: socket

  defp picked(socket, provider, answer, ref, at) do
    if at <= Map.get(socket.assigns.answered_at, provider, 0) do
      socket
    else
      {models, refused, errors} =
        case answer do
          {:ok, ids} ->
            {&Map.put(&1, provider, ids), &Map.delete(&1, provider), &Map.delete(&1, provider)}

          {:refused, sentence} ->
            {&Map.delete(&1, provider), &Map.put(&1, provider, sentence),
             &Map.delete(&1, provider)}

          {:error, sentence} ->
            {&Map.delete(&1, provider), &Map.delete(&1, provider),
             &Map.put(&1, provider, sentence)}
        end

      socket
      |> update(:models_by_provider, models)
      |> update(:model_refused, refused)
      |> update(:model_errors, errors)
      |> update(:answered_at, &Map.put(&1, provider, at))
      |> then(fn socket ->
        if match?({:ok, _}, answer),
          do: update(socket, :brain_refs, &Map.put(&1, provider, identity(ref))),
          else: socket
      end)
    end
  end

  # The picker's name for the brain `ref`: the provider the setup lists, or
  # the catalogue last named, for the same reagent. nil when neither
  # names it, and then the picker is left as it is.
  defp provider_of(socket, ref) do
    id = identity(ref)

    listed =
      case socket.assigns.providers do
        {:ok, providers} -> Enum.map(providers, &{&1.provider, &1.ref})
        _unread -> []
      end

    Enum.find_value(listed ++ Map.to_list(socket.assigns.brain_refs), fn {provider, named} ->
      if id != nil and identity(named) == id, do: provider
    end)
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

  defp brain_name(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name}} -> name
      _ -> ref
    end
  end

  # The administrator's own setup follows Aqua's until they have seen it
  # (`users.prefs`' `admin_setup_seen`, which Settings writes).
  defp admin_next?(%Sanctum.Context{platform_admin: true, user_id: user_id} = ctx)
       when is_binary(user_id) do
    case Sanctum.Tenancy.Users.get(ctx.instance, user_id) do
      {:ok, user} -> Sanctum.Tenancy.Users.prefs(user)["admin_setup_seen"] != true
      _unread -> false
    end
  end

  defp admin_next?(_ctx), do: false

  # Shape: %{"models" => %{provider => [ids]}, "refs" => %{...}}. The
  # catalogue asked at `ask` is applied provider by provider: one whose
  # held answer came from that ask or a later one keeps it, so of two
  # catalogues out at once, or a catalogue and a grant's answer, the one
  # asked last stands whichever arrives last.
  defp models_loaded(socket, ask, {:ok, result}) do
    parsed = PrismWeb.ModelCatalog.parse(result)
    at = socket.assigns.answered_at

    parts =
      [models_by_provider: parsed.models, brain_refs: parsed.refs] ++
        [model_errors: parsed.errors, model_refused: parsed.refused]

    named =
      Enum.flat_map(parts, fn {key, read} -> Map.keys(read) ++ Map.keys(socket.assigns[key]) end)

    later = for provider <- Enum.uniq(named), Map.get(at, provider, 0) >= ask, do: provider

    socket =
      Enum.reduce(parts, socket, fn {key, read}, socket ->
        held = Map.take(socket.assigns[key], later)
        assign(socket, key, read |> Map.drop(later) |> Map.merge(held))
      end)

    applied = Map.new(Enum.uniq(named) -- later, &{&1, ask})

    {:noreply,
     socket
     |> update(:answered_at, &Map.merge(&1, applied))
     |> assign(:models_loaded, true)}
  end

  defp models_loaded(socket, _ask, {:error, _reason}),
    do: {:noreply, assign(socket, :models_loaded, true)}

  defp installed(socket, ref, result) do
    said =
      case result do
        {:ok, _} ->
          PrismWeb.ModelCatalog.forget(
            socket.assigns.context.instance,
            socket.assigns.context.athanor_id
          )

          {:info, "Installed #{ref}."}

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

  # The person's own running terminal of the row of that name, so one kept
  # folder never runs two of the program at once from here; only when none
  # runs is one opened, through the gate like the Programs page's Open, at
  # a default size the frame corrects when it attaches. That call runs to
  # its end.
  defp open_terminal(socket, {:terminal, program} = item) do
    start(socket, item, fn ctx, _page, tag ->
      opened =
        running_terminal(ctx, program) ||
          run_to_end(ctx.instance, fn ->
            PrismWeb.Ops.call_tool(ctx, "mcp_servers/open", %{
              "name" => program,
              "rows" => 24,
              "cols" => 80
            })
          end)

      {:set_up_terminal, tag, opened}
    end)
  end

  # The person's own running terminal of the row named `program`, the
  # oldest, as the open that started it answers; nil when none runs or
  # the sessions cannot be read, and then one is opened.
  defp running_terminal(ctx, program) do
    case Opus.Programs.running(ctx) do
      {:ok, sessions} ->
        Enum.find_value(sessions, fn
          %{by: :person, name: ^program, session: session} -> {:ok, %{session: session}}
          _other -> nil
        end)

      {:error, _unread} ->
        nil
    end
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

  # The program's row made from its definition, as the Programs page's
  # form makes a brain's: the person confirms it in the page's system
  # layer, the page makes it again once confirmed (`system_layer_repeat/4`),
  # and Set up's install goes on once it stands.
  defp create(socket, name) do
    brain = Opus.Programs.Definition.brain(name)

    config = %{
      "transport" => "program",
      "command" => brain.command,
      "env" => %{},
      "mark" => "driven",
      "home" => "kept"
    }

    args = %{"name" => name, "config" => config}
    created(SystemLayer.call(socket, {:set_up_create, name}, "mcp_servers/create", args), name)
  end

  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:set_up_create, name} = tag, tool, args, socket),
    do: {:noreply, created(SystemLayer.call(socket, tag, tool, args), name)}

  # The row Set up added is asked for its list once its install ends
  # (`{:set_up, :moved, name}`), never as it first stands: its program is
  # not there yet.
  defp created({:ok, _row, socket}, name) do
    send_update(SetUpComponent, id: "set-up", created: name)

    socket
    |> update(:asked_on_load, &MapSet.put(&1, name))
    |> load_section(:setup)
  end

  defp created({:error, reason, socket}, _name) do
    send_update(SetUpComponent, id: "set-up", refused: {:install, error_message(reason)})
    socket
  end

  defp created({:asked, socket}, name) do
    send_update(SetUpComponent, id: "set-up", asked: name)
    socket
  end

  # Why a list did not come, said as that (signed out is said by
  # `listed/3` itself): the program's sentence, no room, packs not made ready
  # (the refusal's own sentence), or no answer.
  defp unlisted_words(_socket, packs, _title) when packs in [:packs_unready, :packs_moved],
    do: Prima.Refusal.message(packs)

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
      case PrismWeb.AquaLive.Section.call_aqua(socket.assigns.context, %{"action" => "status"}) do
        {:ok, %{files: files}} when is_list(files) ->
          Map.new(files, fn %{path: path, state: state} -> {path, state} end)

        _ ->
          %{}
      end

    socket
    |> assign(:provenance, provenance)
    |> assign(:stale_consents, Aqua.stale_consent_refs(socket.assigns.context))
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

  # The catalogue asked, under the number of its ask.
  defp load_models(socket) do
    socket = asked(socket)

    case PrismWeb.ModelCatalog.load(socket.assigns.context, socket.assigns.asks) do
      :ok -> socket
      :unavailable -> assign(socket, :models_loaded, true)
    end
  end

  # The sentence for a consent that leaves out part of what its source
  # asks for, named by its source: each of its own actions by the words it
  # is declared with and what leaving it out does (an action is refused
  # when called; the provider's Search is not asked of the model at all),
  # each reagent it runs on by its name, and how to add them: the
  # grant's sheet, opened again, opens them unticked and marked not in the
  # grant.
  defp consent_warning(%{ref: ref, state: :narrowed, gaps: gaps}) do
    name = source_name(ref)
    {search, actions} = Enum.split_with(gaps.actions, &(&1 == "native_search"))

    clauses =
      action_clause(actions) ++
        if(search == [], do: [], else: ["Search, so #{name} does not use it"]) ++
        part_clause(gaps.parts)

    {first, also} = {hd(clauses), tl(clauses)}

    "Your grant for #{name} leaves out #{first}." <>
      Enum.map_join(also, &" It also leaves out #{&1}.") <>
      " To allow #{them(actions, search, gaps.parts)}, press Grant again and tick the " <>
      "#{boxes(actions, search, gaps.parts)} marked not in your grant."
  end

  defp consent_warning(%{ref: ref, state: :stale}) do
    "What #{short_ref(ref)} uses changed since this athanor consented — a capability, the " <>
      "model it runs on or a reagent it calls — so it cannot run until you consent again."
  end

  defp action_clause([]), do: []

  defp action_clause([action]),
    do: ["one action it asks for (#{action_words(action)}), so a call to it is refused"]

  defp action_clause(actions) do
    shown = actions |> Enum.take(4) |> Enum.map_join(", ", &action_words/1)
    rest = if length(actions) > 4, do: " and #{length(actions) - 4} more", else: ""
    ["#{length(actions)} actions it asks for (#{shown}#{rest}), so a call to one is refused"]
  end

  defp part_clause([]), do: []

  defp part_clause([part]),
    do: [
      "part of what its reagent #{part_name(part)} asks for, so a call that needs it is " <>
        "refused"
    ]

  defp part_clause(parts),
    do: [
      "part of what its reagents #{Enum.map_join(parts, " and ", &part_name/1)} ask for, " <>
        "so a call that needs them is refused"
    ]

  # One thing left out, or several; one box to tick, or several: a
  # reagent's part is folders and actions, more than one box.
  defp them([_one], [], []), do: "it"
  defp them([], [_search], []), do: "it"
  defp them([], [], [_part]), do: "it"
  defp them(_actions, _search, _parts), do: "them"

  defp boxes([_one], [], []), do: "box"
  defp boxes([], [_search], []), do: "box"
  defp boxes(_actions, _search, _parts), do: "boxes"

  # An entry by its own name, the last of its ref's segments.
  defp part_name(ref) do
    case String.split(ref, ":") do
      [_type, name | _version] -> name |> String.split(".", parts: 2) |> List.last()
      _unread -> ref
    end
  end

  # What Aqua's grant leaves out of its list, from the page's one read of
  # its consent (`Aqua.stale_consent_refs/1`), for its switches to say.
  # Another source that could not be read leaves Aqua's own row as read.
  defp soul_left_out({:ok, rows}), do: soul_gaps(rows)
  defp soul_left_out({:error, _refused, rows}), do: soul_gaps(rows)
  defp soul_left_out(_unread), do: %{actions: [], hands: %{}}

  defp soul_gaps(rows) do
    case Enum.find(rows, &(&1.ref == Prima.AgentRef.soul_ref())) do
      %{gaps: %{actions: actions, hands: hands}} -> %{actions: actions, hands: hands}
      nil -> %{actions: [], hands: %{}}
    end
  end

  # Aqua by the name the page gives it; any other source by its own.
  defp source_name(ref) do
    if ref == Prima.AgentRef.soul_ref(), do: "Aqua", else: short_ref(ref)
  end

  defp action_words(name) do
    case String.split(name, ".", parts: 2) do
      [tool, action] -> Aqua.action_title(tool, action)
      [_undotted] -> name
    end
  end

  @doc """
  What the athanor's consent status says: one row per agent, or local
  entry that declares dependencies or tools, whose consent no longer
  answers or leaves out actions it asks for, each with its Grant again,
  which opens its grant, or —
  when the status could not be read — one line that says so and offers
  nothing to press, so an outage never reads as "all consents current".
  """
  attr :stale_consents, :any, required: true

  # A source that could not be read reads as the whole status unread, as
  # one always has; the rows read beside it reach Aqua's switches alone.
  def consent_status(%{stale_consents: {:error, refused, _read}} = assigns),
    do: consent_status(assign(assigns, :stale_consents, {:error, refused}))

  def consent_status(%{stale_consents: {:error, _refused}} = assigns) do
    ~H"""
    <div
      id="aqua-consent-status-unavailable"
      role="status"
      class="rounded border border-amber-800/60 bg-amber-950/30 px-3 py-2 text-xs text-amber-200"
    >
      <p>Consent status unavailable — try again shortly.</p>
    </div>
    """
  end

  def consent_status(%{stale_consents: {:ok, stale}} = assigns) do
    assigns = assign(assigns, :stale, stale)

    ~H"""
    <%!-- A capability, the model or a reagent a source calls moves the
          shape it was consented against, so recovery is per source; the
          grant opened again is the one the row compared. --%>
    <div
      :for={row <- @stale}
      id={"aqua-consent-drift-" <> row.ref}
      role="status"
      class="rounded border border-amber-800/60 bg-amber-950/30 px-3 py-2 text-xs text-amber-200 flex items-start justify-between gap-3"
    >
      <p>{consent_warning(row)}</p>
      <button
        type="button"
        phx-click="open_consent"
        phx-value-ref={row.ref}
        phx-value-profile={row.profile_id}
        phx-value-source="true"
        class="shrink-0 rounded bg-amber-700 hover:bg-amber-600 px-2 py-1 text-[11px] font-medium text-white"
      >
        Grant again
      </button>
    </div>
    """
  end

  @doc """
  Programs and keys: what Aqua and its crew think with. A row for each
  program brain CYFR ships (`Opus.Programs.Definition.brains/0`), its
  state as this page's own ask of it answered (`AgentsComponent.known/3`)
  and one button for its next step: Not installed, with Set up; Needs
  sign-in, with Sign in, which opens Set up on its sign-in; Ready, with
  the plan its account answer named, only once that answer said signed
  in; Checking while it is asked. Then a row for each key: no key, with
  Add key; its grant alone, with Grant; a saved key as its provider
  answered its `models` call (`brain_state/1`), with Change key for the
  person's own. What a row's button caused is said under that row. The
  heading says when the programs were last checked, with Check again.
  """
  attr :programs, :any, required: true
  attr :providers, :any, required: true
  attr :known, :map, required: true
  attr :listings, :map, required: true
  attr :said, :map, required: true
  attr :checking_all, :boolean, required: true
  attr :athanor, :any, required: true
  attr :asking, :any, required: true
  attr :model_errors, :map, required: true
  attr :model_refused, :map, required: true
  attr :models_loaded, :boolean, required: true
  attr :models_by_provider, :map, required: true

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
      |> assign(:rows, programs)
      |> assign(:installed, installed)
      |> assign(:checked, checked)

    ~H"""
    <section
      id="aqua-programs"
      class="rounded-lg border border-gray-800 bg-gray-900/60 lg:col-start-1 lg:row-start-2"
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
            disabled={@checking_all}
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
          data-state={program_state(program, @known)}
          class="px-4 py-3"
        >
          <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 sm:grid-cols-[9rem_minmax(0,1fr)_minmax(0,11rem)_auto]">
            <span class="text-sm font-medium text-gray-100">{program.title}</span>
            <span class="hidden truncate text-xs text-gray-400 sm:block">{need(program)}</span>
            <span
              class={[
                "order-last col-span-2 text-xs sm:order-none sm:col-span-1",
                state_class(program, @known)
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
            <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 sm:grid-cols-[9rem_minmax(0,1fr)_minmax(0,11rem)_auto]">
              <span class="text-sm font-medium text-gray-100">{key_title(key)}</span>
              <span class="hidden truncate text-xs text-gray-400 sm:block">{row_line(key)}</span>
              <span
                class={["order-last col-span-2 text-xs sm:order-none sm:col-span-1", key_class(key)]}
                data-test="key-state"
              >
                {key_words(key)}
              </span>
              <span class="justify-self-end">
                <.key_button key={key} athanor={@athanor} />
              </span>
            </div>
            <.row_said :if={said = @said[key.provider]} said={said} />
            <p
              :if={(brain_state(key) == :not_connected and key.need) && !key.shared}
              data-test="replace-key"
              class="mt-1 text-xs text-gray-400"
            >
              If the key is wrong,
              <.link
                navigate={PrismWeb.Focus.path(@athanor, "/vault")}
                class="text-indigo-300 hover:underline"
              >replace it in the Vault</.link>
              with its Rotate button.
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

  # A program row's one button: its next step. A program with no sign-in
  # step has its check left, until a check answered.
  defp program_button(assigns) do
    ~H"""
    <%= case program_state(@program, @known) do %>
      <% "installed" when @program.sign_in == :optional -> %>
        <button
          :if={not match?(%{ready: true}, get_in(@known, [@program.name, :checked]))}
          type="button"
          phx-click="set_up"
          phx-value-program={@program.name}
          phx-value-start="check"
          data-test="check"
          class="rounded border border-gray-700 hover:bg-gray-800 px-3 py-1 text-xs font-medium text-gray-100"
        >
          Check
        </button>
      <% state when state in ["program_missing", "not_checked"] -> %>
        <button
          type="button"
          phx-click="set_up"
          phx-value-program={@program.name}
          data-test="set-up"
          class="rounded border border-gray-700 hover:bg-gray-800 px-3 py-1 text-xs font-medium text-gray-100"
        >
          Set up
        </button>
      <% state when state in ["signed_out", "installed"] -> %>
        <button
          type="button"
          phx-click="set_up"
          phx-value-program={@program.name}
          phx-value-start="sign_in"
          data-test="sign-in"
          class="rounded bg-indigo-600 hover:bg-indigo-500 px-3 py-1 text-xs font-medium text-white"
        >
          Sign in
        </button>
      <% state when state in ["program_disabled", "program_unfit"] -> %>
        <.link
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
      <% _none -> %>
    <% end %>
    """
  end

  attr :key, :map, required: true
  attr :athanor, :any, required: true

  # A key row's one button: Add key, Grant, or Change key for the
  # person's own saved key; a damaged consent links the Compendium.
  defp key_button(assigns) do
    ~H"""
    <%= cond do %>
      <% @key.shared -> %>
      <% @key.state in [:needs_key, :needs_grant] -> %>
        <button
          type="button"
          phx-click="open_consent"
          phx-value-ref={@key.ref}
          data-test="add-key"
          class="rounded border border-gray-700 hover:bg-gray-800 px-3 py-1 text-xs font-medium text-gray-100"
        >
          {if @key.state == :needs_grant, do: "Grant", else: "Add key"}
        </button>
      <% @key.state == :ready and @key.need != nil -> %>
        <button
          type="button"
          phx-click="open_consent"
          phx-value-ref={@key.ref}
          data-test="change-key"
          class="rounded px-3 py-1 text-xs text-gray-300 hover:bg-gray-800"
        >
          Change key
        </button>
      <% @key.state == :consent_damaged -> %>
        <.link
          navigate={PrismWeb.Focus.path(@athanor, "/compendium")}
          data-test="consent-damaged"
          class="text-xs text-indigo-300 hover:underline"
        >
          Revoke it on the Compendium
        </.link>
      <% true -> %>
    <% end %>
    """
  end

  attr :said, :any, required: true

  # What a row's button caused, said under that row.
  defp row_said(assigns) do
    ~H"""
    <p
      role="status"
      data-test="row-said"
      class={[
        "mt-1 text-xs",
        if(elem(@said, 0) == :error, do: "text-amber-300", else: "text-gray-400")
      ]}
    >
      {elem(@said, 1)}
    </p>
    """
  end

  # A row's own notice, else why its program's list did not come.
  defp row_said(name, said, listings, known) do
    case {said[name], listings[name], get_in(known, [name, :account])} do
      {{_kind, _sentence} = notice, _listing, _account} -> notice
      {nil, {:error, sentence}, :not_checked} -> {:error, sentence}
      _none -> nil
    end
  end

  # A program row's state, by what this page's ask of it answered
  # (`AgentsComponent.known/3`): the account as the program said, nil
  # when it said neither, read "installed"; a row that does not stand by
  # why.
  defp program_state(%{state: :ready, name: name}, known) do
    case get_in(known, [name, :account]) do
      nil -> "installed"
      account -> to_string(account)
    end
  end

  defp program_state(%{state: state}, _known), do: to_string(state)

  defp need(%{sign_in: :optional}), do: "free models, no sign-in needed"
  defp need(_program), do: "your own plan"

  # Ready only once the account answer said signed in, its plan a label;
  # a program whose last check was not answered says that instead.
  defp state_words(program, known) do
    case {program_state(program, known), check_failed?(program, known)} do
      {state, true} when state in ["signed_in", "installed"] -> "Did not answer"
      {state, _check} -> program_words(state, program, known)
    end
  end

  defp program_words(state, program, known) do
    case state do
      "signed_in" ->
        case get_in(known, [program.name, :listing, :plan]) do
          plan when is_binary(plan) and plan != "" -> "Ready · " <> plan
          _none -> "Ready"
        end

      "signed_out" ->
        "Needs sign-in"

      "installed" when program.sign_in == :optional ->
        "No sign-in needed"

      "installed" ->
        "Installed"

      "checking" ->
        "Checking…"

      "not_checked" ->
        "Not checked"

      "program_missing" ->
        "Not installed"

      state when state in ["program_disabled", "program_unfit"] ->
        plan_line(String.to_existing_atom(state))

      _unread ->
        unready_line(:model_unavailable)
    end
  end

  defp check_failed?(program, known),
    do: match?(%{ready: false}, get_in(known, [program.name, :checked]))

  defp state_class(program, known) do
    case {program_state(program, known), check_failed?(program, known)} do
      {state, true} when state in ["signed_in", "installed"] ->
        "text-amber-300"

      {"signed_in", _check} ->
        "text-emerald-400"

      {state, _check} when state in ["signed_out", "program_disabled", "program_unfit"] ->
        "text-amber-300"

      {"model_unavailable", _check} ->
        "text-amber-300"

      _other ->
        "text-gray-400"
    end
  end

  defp key_title(%{provider: provider}), do: provider <> " key"

  defp key_words(%{state: :needs_key}), do: "No key"
  defp key_words(%{state: :needs_grant}), do: "Needs only your grant"
  defp key_words(%{state: :consent_damaged}), do: "Its consent is damaged"

  defp key_words(%{state: state}) when state in [:consent_unavailable, :model_unavailable],
    do: unready_line(state)

  defp key_words(key) do
    case brain_state(key) do
      :connected -> "Connected · " <> count(elem(key.answer, 1))
      :asking -> "Asking…"
      _other -> standing_line(key) || "Key saved"
    end
  end

  defp key_class(key) do
    cond do
      key.state != :ready -> "text-amber-300"
      brain_state(key) == :connected -> "text-emerald-400"
      down?(brain_state(key)) -> "text-amber-300"
      true -> "text-gray-400"
    end
  end

  defp plan_line(:program_disabled), do: "Turned off on the Programs page"

  defp plan_line(:program_unfit),
    do:
      "Not one Aqua can run on: a driven program with a kept folder whose command starts with its driver"

  defp shared_line(%{owner: owner, person_daily: cap}) when is_integer(cap),
    do: "#{owner}'s key, shared with you, up to #{cap} requests a day"

  defp shared_line(%{owner: owner}), do: "#{owner}'s key, shared with you"

  # A brain whose grant is all it asks says so; any other row says what
  # connecting it needs.
  defp row_line(%{shared: shared}) when is_map(shared), do: shared_line(shared)
  defp row_line(%{state: :needs_grant}), do: "needs only your grant"
  defp row_line(%{need: need}), do: need_line(need)

  defp need_line(nil), do: "needs nothing to connect"

  defp need_line(%{reason: reason}) when is_binary(reason), do: "a key: " <> reason
  defp need_line(%{qualifier: provider}) when is_binary(provider), do: "a key from " <> provider
  defp need_line(_need), do: "a key"

  defp unready_line(:consent_unavailable), do: "Its consent cannot be read right now — try again"
  defp unready_line(:model_unavailable), do: "It cannot be read right now — try again"

  # What the provider of a brain whose key is saved answered its `models`
  # call: its models, what it said instead (refusing the key, or for any
  # other reason), `:asking` while a grant here or the page's first
  # listing is out, and nil when the listing came back with nothing for
  # it.
  defp answer(%{state: :ready, ref: ref, provider: provider}, assigns) do
    cond do
      Map.has_key?(assigns.asking, identity(ref)) -> :asking
      ids = assigns.models_by_provider[provider] -> {:ok, ids}
      sentence = assigns.model_refused[provider] -> {:refused, sentence}
      sentence = assigns.model_errors[provider] -> {:error, sentence}
      not assigns.models_loaded -> :asking
      true -> nil
    end
  end

  defp answer(_brain, _assigns), do: nil

  # How a brain whose key is saved stands: a key bound is not a key the
  # provider takes, and only models to choose from say connected.
  defp brain_state(%{answer: {:ok, [_ | _]}}), do: :connected
  defp brain_state(%{answer: {:ok, []}}), do: :no_models
  defp brain_state(%{answer: {:refused, _sentence}}), do: :not_connected
  defp brain_state(%{answer: {:error, _sentence}}), do: :no_answer
  defp brain_state(%{answer: :asking}), do: :asking
  defp brain_state(_unasked), do: :unasked

  # The states no crew member can work on.
  defp down?(state), do: state in [:no_models, :not_connected, :no_answer]

  defp standing_line(brain) do
    case {brain_state(brain), brain} do
      {:no_models, _brain} -> "No models"
      {:not_connected, _brain} -> "Not connected"
      {:no_answer, _brain} -> "No answer"
      {:unasked, %{shared: shared}} when not is_nil(shared) -> "Not asked yet"
      {:unasked, %{need: nil}} -> "Granted"
      _saved -> nil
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

  defp source?(params), do: params["source"] == "true"

  # A local source, an agent or an entry of either kind, by its name.
  defp short_ref(ref) do
    case String.split(ref, ":local.", parts: 2) do
      [_kind, name] -> name
      _published -> ref
    end
  end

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

      <.consent_status stale_consents={@stale_consents} />

      <div class="grid grid-cols-1 gap-4 lg:grid-cols-[minmax(0,1.6fr)_minmax(0,1fr)] lg:grid-rows-[auto_auto_1fr] lg:items-start">
        <.programs_panel
          programs={@programs}
          providers={@providers}
          known={@known}
          listings={@listings}
          said={@said}
          checking_all={@checking_all}
          athanor={@athanor}
          asking={@asking}
          model_errors={@model_errors}
          model_refused={@model_refused}
          models_loaded={@models_loaded}
          models_by_provider={@models_by_provider}
        />

        <.live_component
          module={AgentsComponent}
          id="aqua-agents"
          context={@context}
          canvases_asked={@canvases_asked}
          left_out={soul_left_out(@stale_consents)}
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
          navigate={PrismWeb.Focus.path(@athanor, "/settings?setup=1")}
          class="text-indigo-300 hover:underline"
        >
          Next: set up this CYFR for the people you let in
        </.link>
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

      <%!-- A grant is asked here, the one place a consent is shown: a
            model's key, a reagent consented again. --%>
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

  # What Set up reads of its program from this page: whether its row
  # stands, whether it answered here (so it is installed: an account
  # answer, a version it named or a check, whatever ask runs now), its
  # account as this page's ask or a finished sign-in answered, the version
  # and plan it last named, its last check, and why its terminal did not
  # open.
  defp set_up_facts(assigns, name, known) do
    row = Enum.find_value(assigns.programs || [], &(&1.name == name && &1.state))
    account = get_in(known, [name, :account])
    version = get_in(known, [name, :version])
    checked = get_in(known, [name, :checked])

    %{
      row: row,
      installed:
        row == :ready and
          (account in [:signed_in, :signed_out, nil] or version != nil or checked != nil),
      account: account,
      version: version,
      plan: get_in(known, [name, :listing, :plan]),
      checked: checked,
      terminal_refused: assigns.terminal_refused
    }
  end
end
