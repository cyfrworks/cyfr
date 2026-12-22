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
  (`about-you`, pinned through the `notes` tool) and the notes kept here. Every write from this page goes through the tool Aqua
  calls in a thread, so one gate answers for both.

  The page shows the tree of the athanor in focus and nothing else: a
  person's own athanor page edits their own tree. The soul reads only the
  tree it lives in.

  Three sections, each a `Phoenix.LiveComponent` that owns its reads and
  its writes (`PrismWeb.AquaLive.Section` states the contract): the roster
  (`AgentsComponent`), the pinned page and the notes (`NotesComponent`),
  and the shipped files (`RestoreComponent`), which stand with the
  soul's Edit prompt under Advanced, folded at the foot of the page. The page holds what they
  share — the provenance of every file in the tree and the model
  catalogue — and loads one section per message, so a child
  LiveView's mount (the shell, the panel) is answered between them
  rather than after them all.

  What Aqua and its crew may use, the scrolls among it, is Tool
  Permissions (`#aqua-permissions`: `ToolsComponent`, with
  `ScrollsComponent` as one of its groups). It is folded, with one line
  that says how it stands, and is drawn and read once it is first opened:
  by its button, by an address that names it, or by an Aqua's offer of a
  pack (`?pack_offer=<row>`), whose sheet its Scrolls group opens on.

  The page is one column. Its header says what Aqua is in one sentence
  and how it stands in one pill, read once for the whole page
  (`AgentsComponent.aqua_state/4`): Ready, Not set up, or, for an Aqua
  that is set up and may not answer now, why (Checking…, Check failed,
  Needs sign-in), its program's or provider's words standing in the row of
  what it runs on. Until Aqua is set up the set-up stands
  under it as three steps, each with an anchor that does not move:
  connect a program or a key (`#aqua-step-connect`), choose what Aqua
  runs on (`#aqua-step-runs-on`) and ask Aqua (`#aqua-step-ask`). A step
  that waits on the one before is named and holds nothing. The first
  step's rows carry quiet buttons, a list of ways having no one next
  press, a program's Sign in apart; the second step's Run Aqua on is the
  one solid button: one press that puts Aqua on a crew member of the
  program or key chosen, made for the person and named for it where the
  crew holds none on that model (`AgentsComponent`'s `run_aqua_on`). Once
  something is connected the first step folds to what is connected, with
  Connect another. Set up, the steps are gone, and the one solid button of
  a ready Aqua, or of one being checked, is Ask Aqua, which opens Aqua's
  panel by the panel's own open and leaves Settings by its own close. Under
  them stand what Aqua runs on
  (`#aqua-runs-on`), the crew (`#aqua-crew`), the programs and keys
  folded, what Aqua remembers (`#aqua-remembers`), Tool Permissions
  (`#aqua-permissions`) and Advanced (`#aqua-advanced`), each in
  every state: what a person could reach before any set-up they still
  can. The list of programs and keys always has its opener, and an
  address that names it (`#aqua-programs`, `#aqua-keys`) opens it, as one
  that names Tool Permissions opens that (the `AquaPage` hook).

  ## What the page's state is read from, and what it hears of each

  The pill, the steps and the row of what Aqua runs on are read from
  five things, and the page hears each owner's notice of a change and
  reads again (`readiness_moved/2`), so a page left open follows a change
  made on another:

    * Aqua's file and its crew's, the member Aqua names among them:
      `Cyfr.Bus.AgentsChanged`.
    * The athanor's program rows: `Cyfr.Bus.ProgramRows`.
    * The Vault's entries, which connect a key: `Cyfr.Bus.VaultEntryChanged`.
    * A key shared with the person: `Cyfr.Bus.ShareChanged`.
    * The installed brains: `Cyfr.Bus.Entries`.

  Two more it reads have no notice, and the page asks them itself: how a
  program stands, as the program answers a status, at this page's load, at a
  press, once an install of it ended and once the person leaves a terminal
  of it or that one ends, and the models a key lists, as the catalogue answers this page's
  ask.

  Programs and keys: a row for each program brain CYFR ships
  (`Opus.Programs.Definition.brains/0`), then each installed model
  reagent of Aqua's fixed brain list (`Aqua.providers/1`), a key someone
  shared with the person first, each with its state and the buttons of
  `SetUpComponent.row_button/1`. A program's button opens Set up
  (`PrismWeb.SetUpComponent`), the window that installs it, signs it in
  and checks that it answers, the program's row made first where none
  stands, which the person confirms in the page's system layer
  (`PrismWeb.SystemLayer`); a key's Add key or Change key leads to the
  Vault page at `?need=<the brain's reference>`, whose form reads the
  need the brain declares, where the key is made or replaced. For a key
  CYFR ships the definition of (`Aqua.shipped_key/2`: the openai key and
  the openrouter key, while the athanor's copy of the brain is byte for
  byte what ships) Add key opens one field under the row instead: the
  entry's name, field and hosts are that definition's, asked again at the
  press, the field says where the key goes, the entry is built as the
  Vault's form builds it (`PrismWeb.VaultKey.create_args/1`) and confirmed
  in the page's layer, the browser keeps the value and the page holds
  none, and storing it grants Aqua nothing. A key's row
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
  Check, on a program's row or beside a member's state, sends that one
  program one message (`programs.test`), off the page and watched as a key's
  press is, and no press sends more. Refresh, there too, asks a program how
  it stands and sends it none. A program
  being checked or asked says Checking… wherever its state stands,
  and no other does. A check that failed, or gave no answer, is said
  there too, with its reason and its time, and a check lost before its
  program was asked says no answer on its row. Which crew member Aqua runs on is said
  in its own row, whose Change offers each other member Aqua can be put on
  (`AgentsComponent`), which asks nothing. A notice is said beside the
  button that caused it.

  ## What the page knows of a program

  How a program stands, whether it is there, its version and its account, is
  what its last status answered, whichever page asked
  (`Aqua.known_program/2`), in the words every page gives it
  (`PrismWeb.SetUpComponent.state_words/2`): this page keeps no answer of its
  own. It says Checking… only while the program is asked by a press, or
  where nothing is known of it; an answer stands while a further ask waits
  (`AgentsComponent.known/4`). A status that did not answer reads No
  answer, with its reason and Refresh, and what was known stands; a check
  that failed reads Check failed, with Check. A program known nothing of and not asked reads Not checked.

  Each program whose row stands is asked how it stands once when the page
  loads, and by a press: Refresh, a step of Set up that moved it, and
  its own terminal's end; and it is asked for its list by an editor's
  opening, another program chosen in one and its Try again, and by nothing
  else. One thing is out at a time, one program to
  an ask. A press goes ahead of every load ask not yet started, after the
  presses before it, so a person waits for at most the one thing out, and
  an answer to the ask out serves a press of the same ask that waits
  for it; the page asks nothing while a program's terminal runs, and then
  says Checking… of none. An ask ends within its bound, answered or not,
  and it and a check are the program's, not the page's (`Opus.Brain`): a
  page that goes ends its wait and not the question, so what was learnt
  stands at the next visit, which waits for a check still out and starts
  none (`watch_programs/1`).

  An install is the program's too, on whichever page or screen it began:
  while it runs the program says Installing…, the page asks it nothing, and
  once it is over the page asks it and says what it answered.

  A page may lose the word that ends a wait. Once the bound of an ask and
  of a check (`Opus.check_bound_ms/0`) has passed since a wait began, it looks whether what it waits
  for is over (`{:look, watch}`), and again as long after while it is
  not: of a check, an install or a status that is over it reads what is
  known of the program, and of a list the one the program last gave, asking
  again only where it gave none. A key's List its models that is over reads No answer,
  its press offered again: what it listed is kept nowhere, and a run of it
  may ask the person, so only their press starts one.

  A failed check asked the program's own default model. Once the program
  has listed its models the failure is that model's: the program's row says
  it, step 2 offers the others, and only a crew member on that model, Aqua's
  among them, stands by it.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  @behaviour PrismWeb.TerminalComponent
  on_mount PrismWeb.TerminalComponent

  alias CyfrWeb.TypedSecrets

  alias PrismWeb.AquaLive.{
    AgentsComponent,
    NotesComponent,
    RestoreComponent,
    ScrollsComponent,
    ToolsComponent
  }

  alias PrismWeb.{SetUpComponent, SystemLayer, TerminalComponent}

  # Each section reloads on its own message, so a write refreshes what it
  # changed and nothing else: a note kept here does not re-read the
  # roster.
  @sections [:agents, :about, :notes, :setup, :tools, :skills]

  # What a listing or a check that gave no answer reads: the catalogue's,
  # a press's, or Check's.
  @no_answer "No answer"

  # What step 2's model reads where the person has to choose one.
  @choose "Choose a model"

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      # What each program's row showed since the page opened, by program
      # (`remember_rows/1`): its room is kept while the page stands.
      |> assign(:row_room, %{})
      |> attach_hook(:row_room, :after_render, &remember_rows/1)
      |> assign(:page_title, "Aqua")
      |> assign(:active_nav, "aqua")
      |> assign(:loading, true)
      |> assign(:provenance, %{})
      # Tool Permissions: nil until first opened, when it is drawn and
      # reads itself, then whether it is open. And the pack offer the
      # address named, until its group has it.
      |> assign(:permissions, nil)
      |> assign(:pack_offer, nil)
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
      # A key's List its models, by provider: `{:asking, run, ask}` (its run's
      # process and monitor, and the page's ask it is, `asked/1`) while
      # its run is out, `{:failed, sentence}` once it listed nothing.
      |> assign(:key_asks, %{})
      # Programs and keys: the brains the page offers, how the roster's
      # brains stand, the program brains, each one's listing once a press
      # asked for it, the programs waiting, in the order they run
      # (`enqueue/2`), the one task out, the program Set up is open on and
      # how it was opened, what each row last said beside its button, the
      # check of every program while it runs, and whether the page leads
      # to the administrator's own setup.
      |> assign(:providers, nil)
      |> assign(:agents_read, nil)
      # What a press of Edit prompt caused, said beside it.
      |> assign(:prompt_said, nil)
      # The list of programs and keys opened by Connect another, once
      # something is connected; what step 2's form holds, as its last
      # change sent it; and why its press was refused, under its field.
      |> assign(:connect_open, false)
      # The keys CYFR ships the definition of, by provider, as the last
      # read of the setup found them (`Aqua.shipped_key/2`): what a row's
      # Add key opens its one field for, and where it says the key goes.
      # The key whose field is open, and why each key's last press was
      # refused, under its field. A key's value is held nowhere here.
      |> assign(:shipped_keys, %{})
      |> assign(:key_open, nil)
      |> assign(:key_said, %{})
      |> assign(:run_on, %{})
      |> assign(:run_on_said, nil)
      |> assign(:programs, nil)
      |> assign(:listings, %{})
      # The programs this page's load asked, each once.
      |> assign(:asked_on_load, MapSet.new())
      |> assign(:waiting, [])
      |> assign(:out, nil)
      |> assign(:set_up, nil)
      |> assign(:set_up_start, nil)
      |> assign(:terminal_refused, nil)
      # The row the last press of a terminal in Set up was drawn for.
      |> assign(:terminal_row, nil)
      |> assign(:said, %{})
      # The programs being checked, each with what its check's end is seen
      # by, a process and its monitor: this page's own run, with when it
      # began, or a check it found out (`:watch`).
      |> assign(:checking, %{})
      # The programs being installed or updated, each with that install's
      # own process and its monitor, and what last made the page read all
      # this again.
      |> assign(:installs, %{})
      |> assign(:moved, nil)

    # Subscribe before the load asks whether the athanor is ready: a fill
    # that finishes in between must still reach this page.
    if connected?(socket) and socket.assigns[:context] do
      actor = Sanctum.Context.actor(socket.assigns.context)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
      # Everything how Aqua stands is read from, each by its owner's own
      # notice (`readiness_moved/2`): the Vault's entries and the shares
      # of them, the program rows, the installed brains, and Aqua's file
      # and its crew's.
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.vault_changed(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.agents(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
      # What Tool Permissions shows besides: the packs of scrolls and the
      # MCP servers.
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.packs(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.connections(actor))
      Cyfr.Bus.subscribe_global(actor.instance, Cyfr.Bus.shares())
      user_id = socket.assigns.context.user_id

      if is_binary(user_id) and user_id != "",
        do: Cyfr.Bus.subscribe(actor, Cyfr.Bus.programs(actor, user_id))

      SetUpComponent.returning(socket)

      # Paint first, load after: five tool reads and a registry walk stand
      # between the mount and the roster, and the frame shows its spinner
      # while they run.
      send(self(), :load)
    end

    {:ok, socket}
  end

  # `?pack_offer=<row>`, an Aqua's offer's Read its sheet, opens Tool
  # Permissions, whose Scrolls group takes the offer once the page has
  # loaded, or now when it already has.
  @impl true
  def handle_params(params, _uri, socket) do
    case params["pack_offer"] do
      id when is_binary(id) and id != "" ->
        socket = assign(socket, :pack_offer, id)

        if socket.assigns.loading,
          do: {:noreply, assign(socket, :permissions, true)},
          else: {:noreply, socket |> open_permissions() |> offer_pack()}

      _none ->
        {:noreply, socket}
    end
  end

  # A program's row button: Set up opens the window on its steps, Sign in
  # opens it on its sign-in, started.
  @impl true
  def handle_event("set_up", %{"program" => name} = params, socket) when is_binary(name) do
    case Opus.Programs.Definition.brain(name) do
      nil ->
        {:noreply, socket}

      _brain ->
        start = SetUpComponent.start(params)
        {:noreply, assign(socket, set_up: name, set_up_start: start, terminal_refused: nil)}
    end
  end

  # Connect another opens the list of programs and keys, and closes it.
  def handle_event("connect_more", _params, socket),
    do: {:noreply, update(socket, :connect_open, &(not &1))}

  # An address that names the list (`#aqua-programs`, `#aqua-keys`), which
  # only the browser reads (the `AquaPage` hook), opens it.
  def handle_event("connect_open", _params, socket),
    do: {:noreply, socket |> assign(:connect_open, true) |> say_drawn()}

  # Tool Permissions opened and folded by its button, and opened by an
  # address that names it (`#aqua-permissions`, the `AquaPage` hook).
  def handle_event("permissions", _params, %{assigns: %{permissions: true}} = socket),
    do: {:noreply, assign(socket, :permissions, false)}

  def handle_event("permissions", _params, socket), do: {:noreply, open_permissions(socket)}

  def handle_event("permissions_open", _params, socket),
    do: {:noreply, socket |> open_permissions() |> say_drawn()}

  # Step 2's form changed: what it holds is kept, another program or key
  # taking its own first model, and what its last press was refused with
  # goes.
  def handle_event("run_on_draft", params, socket) do
    held = if params["_target"] == ["brain"], do: ~w(brain), else: ~w(brain model)
    draft = Map.take(params, held)
    {:noreply, socket |> assign(:run_on, draft) |> assign(:run_on_said, nil)}
  end

  # Run Aqua on it: the roster's write (`AgentsComponent`), which answers
  # with `{:run_on_said, refusal}`.
  def handle_event("run_aqua_on", %{"brain" => brain} = params, socket) when is_binary(brain) do
    send_update(AgentsComponent,
      id: "aqua-agents",
      asked: {"run_aqua_on", Map.take(params, ~w(brain model))}
    )

    {:noreply, assign(socket, :run_on_said, nil)}
  end

  # A key's Add key, for a key CYFR ships the definition of: its one field
  # opened under its row, and closed again.
  def handle_event("open_key", %{"provider" => provider}, socket) when is_binary(provider) do
    key_open = socket.assigns.key_open
    open = if key_open == provider, do: nil, else: provider
    # The field that stood open goes, and what it asked for with it.
    socket = if key_open, do: SystemLayer.form_closed(socket, key_form(key_open)), else: socket

    {:noreply, socket |> assign(:key_open, open) |> update(:key_said, &Map.delete(&1, provider))}
  end

  # The field changed, as the browser says (the `AquaPage` hook, which
  # sends no value): what its last press was refused with goes.
  def handle_event("key_touched", %{"provider" => provider}, socket) when is_binary(provider),
    do: {:noreply, update(socket, :key_said, &Map.delete(&1, provider))}

  # A key pasted in its one field. Its name, the field it is stored under
  # and the hosts it may be sent to are CYFR's own shipped definition of
  # that key, asked again at this press (`Aqua.shipped_key/2`) and never
  # taken from the page or from what was sent; the arguments are the ones
  # the Vault's form builds (`PrismWeb.VaultKey.create_args/1`), and the
  # person confirms the entry in the page's layer as they do there. The
  # event carries a token for the value, opened as it is handed over
  # (`CyfrWeb.TypedSecrets`): the browser keeps the field and sends it
  # again once the confirmation is given, and nothing here holds it. Storing a key grants Aqua nothing. A definition that is no longer
  # CYFR's own at the press leads to the Vault's form, where the person
  # names where the key goes.
  def handle_event("paste_key", %{"provider" => provider} = params, socket)
      when is_binary(provider) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      tag = {:paste_key, provider}

      case Aqua.shipped_key(socket.assigns.context, provider) do
        :not_shipped ->
          {_released, socket} = SystemLayer.release(socket, tag, :form_unreadable)

          {:noreply,
           push_navigate(socket,
             to:
               PrismWeb.Focus.path(
                 socket.assigns.athanor,
                 "/vault?" <> URI.encode_query(%{"need" => key_ref(socket, provider)})
               )
           )}

        {:ok, key} ->
          opened =
            TypedSecrets.open(socket, params, &save_key(socket, tag, provider, key, &1["key"]))

          with {:error, {:not_arrived, _key}} <- opened,
               do: {:noreply, key_refused(socket, tag, provider, TypedSecrets.not_arrived())}
      end
    end)
  end

  # Check of the one program named, off the page's process and watched, as a
  # key's press is (`watched/2`): one message to it, and to no other, on the
  # model the member pressed is on, and of the row the button was drawn for.
  # One whose Check could not be pressed (`AgentsComponent.check_off?/3`) is not
  # checked. How it ended is known with its time (`Opus.Brain.check/3`).
  def handle_event(
        "check_program",
        %{"program" => name} = params,
        %{assigns: assigns} = socket
      ) do
    {standing, _asks, known} = rows_known(assigns)
    off? = AgentsComponent.check_off?(known, Map.keys(assigns.installs), name)
    member = if is_binary(params["member"]), do: params["member"]

    shown = SetUpComponent.drawn_row(params)
    # One replaced, changed or gone since is refused in a sentence.
    moved? = name not in standing or known[name].shown != shown
    press? = shown != nil and (moved? or not off?)
    {:noreply, if(press?, do: check_program(socket, name, shown, member), else: socket)}
  end

  # Refresh: the program asked how it stands.
  def handle_event("ask_program", %{"program" => name}, socket) when is_binary(name),
    do: {:noreply, ask(socket, [{:ask, name, :press}])}

  # Refresh in step 2: the list its program did not give, asked again.
  def handle_event("list_program", %{"program" => name}, socket) when is_binary(name),
    do: {:noreply, ask(socket, [{:list, name}])}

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

  defp check_program(socket, name, shown, member) do
    check = fn ctx, tag ->
      {:checked, tag, name, SetUpComponent.checked_on(ctx, name, shown, member)}
    end

    since = DateTime.utc_now()
    socket = update(socket, :said, &Map.delete(&1, name))

    case watched(socket, check) do
      {:ok, run} ->
        look_at(run)
        update(socket, :checking, &Map.put(&1, name, {:run, run, since}))

      {:error, _refused} ->
        said(socket, name, :error, @no_answer)
    end
  end

  # A check or an install still out that this page does not wait on, one
  # left with an earlier page, with Set up's window or with a lost run, or
  # begun on another screen, is watched to its end, whose outcome is then
  # known (`Aqua.watch_program/2`). It starts none.
  defp watch_programs(%{assigns: assigns} = socket) do
    for name <- standing(assigns.programs, assigns.agents_read),
        {what, watch} <- Aqua.watch_program(assigns.context, %{"program" => name}),
        reduce: socket do
      socket -> watching(socket, what, name, watch)
    end
  end

  defp watching(%{assigns: %{checking: out}} = socket, :check, name, watch)
       when not is_map_key(out, name) do
    look_at(watch)
    assign(socket, :checking, Map.put(out, name, {:watch, watch}))
  end

  # A status another page asked is read as it ends: its owner's notice.
  defp watching(socket, :status, _name, {_pid, monitor}) do
    Process.demonitor(monitor, [:flush])
    socket
  end

  # What waits to ask a program being installed goes: its end asks it.
  defp watching(%{assigns: %{installs: out}} = socket, :update, name, watch)
       when not is_map_key(out, name) do
    {mine, waiting} = Enum.split_with(socket.assigns.waiting, &(asked_of(&1) == name))

    look_at(watch)

    socket =
      socket
      |> assign(installs: Map.put(out, name, watch), waiting: waiting)
      |> update(:said, &Map.delete(&1, name))

    if {:list, name} in mine, do: update(socket, :listings, &Map.delete(&1, name)), else: socket
  end

  # Waited on already.
  defp watching(socket, _what, _name, {_pid, monitor}) do
    Process.demonitor(monitor, [:flush])
    socket
  end

  # An install is over, however it ended: its program is asked how it
  # stands, and how one that
  # did not end well ended is the owner's (`Opus.Brain`).
  defp install_over(socket, name) do
    socket
    |> update(:installs, &Map.delete(&1, name))
    |> update(:said, &Map.delete(&1, name))
    |> update(:asked_on_load, &MapSet.put(&1, name))
    |> load_section(:setup)
    |> ask_unsaid(name)
  end

  # A program that something changed since a status last said how it stands,
  # an update or a turn's news of its account: asked once, whichever word of
  # it came first. One that did not answer is asked at a press, and one of
  # which nothing was ever said, a row still to be installed, not here.
  defp ask_moved(socket, name),
    do: if(known(socket, name).program, do: ask_unsaid(socket, name), else: socket)

  defp ask_unsaid(socket, name) do
    if match?(%{unsaid: true, unanswered: nil}, known(socket, name)) and
         not is_map_key(asks(socket.assigns), name),
       do: ask(socket, [{:ask, name, :press}]),
       else: socket
  end

  # The check of `name` answered: it is out no more.
  defp check_over(socket, name) do
    {run, checking} = Map.pop(socket.assigns.checking, name)
    with {:run, {_pid, monitor}, _since} <- run, do: Process.demonitor(monitor, [:flush])
    assign(socket, :checking, checking)
  end

  # The checks of `over`, no longer waited on here. One of a lost run still
  # out is watched in its place; one that ended since the run began is known.
  defp checks_over(socket, over) do
    socket = socket |> update(:checking, &Map.drop(&1, Map.keys(over))) |> watch_programs()

    for {name, check} <- over, not is_map_key(socket.assigns.checking, name), reduce: socket do
      socket ->
        if check_known?(check, known(socket, name).checked),
          do: list_unlisted(socket, name),
          else: said(socket, name, :error, @no_answer)
    end
  end

  defp check_known?({:watch, _watch}, _checked), do: true
  defp check_known?({:run, _run, since}, %{at: at}), do: DateTime.compare(at, since) != :lt
  defp check_known?({:run, _run, _since}, nil), do: false

  # The look at `watch`, a wait that begins now (`{:look, watch}`), once the
  # bound of an ask and of a check has passed.
  defp look_at(watch),
    do: Process.send_after(self(), {:look, watch}, Opus.check_bound_ms())

  # What the page waits for, each a process with its monitor.
  defp awaited(%{out: out, checking: checking, installs: installs, key_asks: keys}) do
    checks = for {_name, check} <- checking, do: elem(check, 1)
    runs = for {_provider, {:asking, run, _ask}} <- keys, do: run
    Enum.uniq(if(out, do: [out.task], else: []) ++ checks ++ runs ++ Map.values(installs))
  end

  # The key `pasted`, open here alone, handed to the vault under what CYFR
  # ships of it.
  defp save_key(socket, tag, provider, key, pasted) do
    if String.trim(pasted || "") == "" do
      {:noreply, key_refused(socket, tag, provider, "Paste the key first.")}
    else
      args = key |> Map.put(:value, pasted) |> PrismWeb.VaultKey.create_args()

      case SystemLayer.call(socket, tag, "vault.create", args, form: key_form(provider)) do
        {:ok, _stored, socket} ->
          {:noreply,
           socket
           |> assign(:key_open, nil)
           |> update(:key_said, &Map.delete(&1, provider))
           |> load_section(:setup)}

        {:asked, socket} ->
          {:noreply, update(socket, :key_said, &Map.delete(&1, provider))}

        {:error, reason, socket} ->
          {:noreply,
           update(
             socket,
             :key_said,
             &Map.put(&1, provider, "Not saved: #{error_message(reason)}")
           )}
      end
    end
  end

  # A paste that reads no key dispatches nothing: the confirmation held for
  # it is let go, and why is said under the field.
  defp key_refused(socket, tag, provider, sentence) do
    {outcome, socket} = SystemLayer.release(socket, tag, :form_unreadable)

    sentence =
      if outcome == :cancel_failed,
        do: sentence <> " The approval could not be withdrawn; it ends when it expires.",
        else: sentence

    update(socket, :key_said, &Map.put(&1, provider, sentence))
  end

  defp key_form(provider), do: "aqua-key-form-" <> provider

  # The reference of the brain `provider` names, as the setup read it.
  defp key_ref(socket, provider) do
    case socket.assigns.providers do
      {:ok, keys} -> Enum.find_value(keys, provider, &(&1.provider == provider && &1.ref))
      _unread -> provider
    end
  end

  # The keys of the setup's read that CYFR ships the definition of.
  defp shipped_keys(ctx, {:ok, keys}) do
    for %{provider: provider, state: :needs_key} <- keys,
        {:ok, key} <- [Aqua.shipped_key(ctx, provider)],
        into: %{},
        do: {provider, key}
  end

  defp shipped_keys(_ctx, _unread), do: %{}

  # What a row says beside its button, by the row's name.
  defp said(socket, row, kind, sentence),
    do: update(socket, :said, &Map.put(&1, row, {kind, sentence}))

  # How a check ended is known of its program (`Aqua.known_program/2`), and
  # every place that says it reads that, one that got no answer among them.
  # A press refused before any check of it began is said on the program's row.
  defp checked(socket, _name, _check, {:ok, _ready}), do: socket
  defp checked(socket, _name, _check, {:error, {:timeout, _no_answer}}), do: socket

  defp checked(socket, name, check, {:error, reason}) do
    cond do
      check && check_known?(check, known(socket, name).checked) ->
        socket

      Enum.any?(socket.assigns.programs || [], &(&1.name == name)) ->
        said(socket, name, :error, error_message(reason))

      # A program of a member's own has no row here to say it on.
      true ->
        put_flash(socket, :error, error_message(reason))
    end
  end

  # ============================================================================
  # Loads and refreshes
  # ============================================================================

  @impl true
  # Everything the load needs is queued from this one message: the
  # provenance is read here, each section's read is the `send_update/3`
  # message its section serves, and `:loaded` is queued last. Queued at
  # once, so a render asked for after this message is served is behind
  # them all — the settled page — while each read is still its own message,
  # so a child LiveView's mount (the shell, the panel) is answered between
  # them rather than after them all.
  def handle_info(:load, socket) do
    socket = load_provenance(socket)
    load_agents(socket)
    load_notes(socket)
    if socket.assigns.permissions != nil, do: load_permissions(socket)
    socket = offer_pack(socket)
    send(self(), {:refresh, :setup})
    send(self(), :loaded)
    {:noreply, load_models(socket)}
  end

  def handle_info(:loaded, socket), do: {:noreply, assign(socket, :loading, false)}

  def handle_info(:reads_out, socket) do
    send(self(), :drawn)
    {:noreply, socket}
  end

  def handle_info(:drawn, socket), do: {:noreply, push_event(socket, "part_drawn", %{})}

  # The roster read how its brains stand: the setup is open while the
  # soul's is not connected, and names the crew members whose is not.
  def handle_info({:prompt_said, said}, socket),
    do: {:noreply, assign(socket, :prompt_said, said)}

  def handle_info({:run_on_said, said}, socket),
    do: {:noreply, socket |> assign(:run_on_said, said) |> assign(:connect_open, false)}

  def handle_info({:agents_read, read}, socket),
    do: {:noreply, socket |> assign(:agents_read, read) |> watch_programs() |> ask_standing()}

  # A press in an editor asks these programs for their lists, and one last
  # known signed out how it stands first, which no list says.
  def handle_info({:ask_programs, names}, socket) do
    items =
      Enum.flat_map(names, fn name ->
        if known(socket, name).account == :signed_out,
          do: [{:ask, name, :press}, {:list, name}],
          else: [{:list, name}]
      end)

    {:noreply, ask(socket, items)}
  end

  # A press on a member's line, or in Set up, asks the program how it stands.
  def handle_info({:ask_program, name}, socket),
    do: {:noreply, ask(socket, [{:ask, name, :press}])}

  # What Set up asks of the page (`PrismWeb.SetUpComponent`): the
  # program's row made, which the person confirms; the program asked how it
  # stands, by a press or once an install moved it; what a step that answered
  # left known read again; its own terminal opened, or given up; the window
  # closed, its terminal given up with it and what waited on it asked.
  def handle_info({:set_up, :create, name}, socket),
    do: {:noreply, socket |> SetUpComponent.create(name) |> created(name)}

  def handle_info({:set_up, :ask, name}, socket), do: handle_info({:ask_program, name}, socket)

  def handle_info({:set_up, :moved, name}, socket),
    do: {:noreply, socket |> learnt(name) |> ask_moved(name)}

  def handle_info({:set_up, :learnt, name}, socket), do: {:noreply, learnt(socket, name)}

  # What the window's install or update did, which the row keeps.
  def handle_info({:set_up, :did, name, words}, socket),
    do: {:noreply, said(socket, name, :ok, words)}

  def handle_info({:set_up, :install_refused, name, sentence}, socket),
    do: {:noreply, said(socket, name, :error, sentence)}

  def handle_info({:set_up, :terminal, name, what, shown}, socket) do
    socket = assign(socket, terminal_refused: nil, terminal_row: shown)
    {:noreply, ask(socket, [{:terminal, name, what}])}
  end

  def handle_info({:set_up, :returned, session}, socket),
    do: {:noreply, SetUpComponent.shown_again(socket, session)}

  def handle_info({:set_up, :detach}, socket),
    do: {:noreply, socket |> terminal_unwanted() |> set_up_detached() |> next()}

  def handle_info({:set_up, :close}, socket) do
    {:noreply,
     socket
     |> assign(set_up: nil, set_up_start: nil, terminal_refused: nil)
     |> terminal_unwanted()
     |> set_up_detached()
     |> next()
     |> watch_programs()}
  end

  # What the one task out answered, taken only under the focus it was
  # asked under.
  def handle_info({:program_listing, tag, name, result}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        socket,
        tag,
        &{:noreply, &1 |> answered() |> listed(name, result) |> next()}
      )

  def handle_info({:program_status, tag, name}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, &1 |> answered() |> told(name)})

  def handle_info({:set_up_terminal, tag, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, terminal_opened(&1, result)})

  # What one check of this page's run answered, taken only under the focus
  # it was asked under; it is no longer out either way.
  def handle_info({:checked, tag, name, answer}, %{assigns: %{checking: checking}} = socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        check_over(socket, name),
        tag,
        &{:noreply, &1 |> checked(name, checking[name], answer) |> list_unlisted(name)}
      )

  # An ask ended and its word never came here (`{:look, watch}`): how the
  # program stands is known, and the list it last gave is its answer; one
  # that gave none is asked again, an answer still on its way to another page
  # serving this one.
  def handle_info(
        {:DOWN, task, :process, _pid, :unheard},
        %{assigns: %{out: %{task: {_task, task}, doing: {:list, name}}}} = socket
      ) do
    socket = answered(socket)

    case known(socket, name).listing do
      nil -> {:noreply, ask(socket, [{:list, name}])}
      listing -> {:noreply, socket |> listed(name, {:ok, listing}) |> next()}
    end
  end

  # The task out ended with no answer taken (it was lost, or answered
  # under another focus): what it was doing failed.
  def handle_info(
        {:DOWN, task, :process, _pid, _reason},
        %{assigns: %{out: %{task: {_task, task}, doing: doing}}} = socket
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

  # A check or an install out is over. One this page watched is known, as
  # every place that says it reads. This page's own run lost leaves the check
  # it was at, which is watched to its end, and says no answer for one it had
  # not begun.
  def handle_info({:DOWN, monitor, :process, _pid, _reason} = down, socket) do
    %{checking: checking, installs: installs} = socket.assigns
    installed = Enum.find(installs, &match?({_name, {_pid, ^monitor}}, &1))
    over = Map.filter(checking, fn {_name, check} -> match?({_pid, ^monitor}, elem(check, 1)) end)

    cond do
      installed -> {:noreply, install_over(socket, elem(installed, 0))}
      over != %{} -> {:noreply, checks_over(socket, over)}
      true -> key_lost(down, socket)
    end
  end

  # A wait whose bound passed: one still out is looked at again, and one
  # that ended without its word here has the word sent again, behind any
  # answer that is here unread.
  def handle_info({:look, {pid, monitor} = watch}, socket) do
    cond do
      watch not in awaited(socket.assigns) -> :ok
      Process.alive?(pid) -> look_at(watch)
      true -> send(self(), {:DOWN, monitor, :process, pid, :unheard})
    end

    {:noreply, socket}
  end

  # The person may have changed a program's account on a terminal of it they
  # left, or that ended, wherever it was shown: the program is asked how it
  # stands, once a page.
  def handle_info(%Cyfr.Bus.Program{account: true, name: name}, socket),
    do: {:noreply, ask(socket, [{:ask, name, :press}])}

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
  # What the page's state is read from changed, on this page or another,
  # as its owner's notice says: the page reads it again, one read per
  # notice, so a page left open never goes on reading what no longer
  # stands. Aqua's file or a crew member's (`AgentsChanged`), and a
  # program's row (`ProgramRows`), move what is connected and how Aqua
  # stands. A vault entry (`VaultEntryChanged`), a share of one offered
  # to this person or taken back (`ShareChanged`) and an installed brain
  # (`Entries`) move the keys too, so the catalogue of their models is
  # asked again.
  def handle_info(%Cyfr.Bus.AgentsChanged{}, socket), do: readiness_moved(socket, :rows)

  def handle_info(%Cyfr.Bus.ProgramRows{}, socket),
    do: socket |> servers_moved() |> asked_moved() |> readiness_moved(:rows)

  def handle_info(%Cyfr.Bus.VaultEntryChanged{}, socket), do: readiness_moved(socket, :keys)
  def handle_info(%Cyfr.Bus.ShareChanged{}, socket), do: readiness_moved(socket, :keys)
  def handle_info(%Cyfr.Bus.Entries{}, socket), do: readiness_moved(socket, :keys)

  # A connection changed, one added or removed among them: the servers'
  # groups of Tool Permissions read the rows again, one read per notice,
  # so a removed server's group says it is no longer here.
  def handle_info(%Cyfr.Bus.Connections{}, socket), do: {:noreply, servers_moved(socket)}

  # A pack of scrolls changed, a scroll or an avatar's part Aqua wrote
  # among them: the Scrolls group hears it (`ScrollsComponent`), and the
  # crew, whose faces wear parts of packs. Packs are no part of
  # `aqua.status`, so nothing else is read again.
  def handle_info(%Cyfr.Bus.PacksChanged{}, socket) do
    send_update(AgentsComponent, id: "aqua-agents", packs_changed: true)

    if permissions_read?(socket),
      do: send_update(ScrollsComponent, id: "aqua-scrolls-section", heard: true)

    {:noreply, socket}
  end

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

  # Tells the browser the part its address named stands, for it to scroll
  # there once, both the part and the page being drawn by then. `:reads_out`
  # is behind every read the page and the part have queued, and `:drawn`
  # behind what those reads told the page (`{:agents_read, read}`, which
  # draws the steps): the address may be heard before the first read ran.
  defp say_drawn(socket) do
    send(self(), :reads_out)
    socket
  end

  defp servers_moved(socket) do
    if permissions_read?(socket),
      do: send_update(ToolsComponent, id: "aqua-tools", servers_moved: true)

    socket
  end

  # Whether Tool Permissions has read itself: opened, and the page's load,
  # which reads it too, over.
  defp permissions_read?(%{assigns: %{permissions: permissions, loading: loading}}),
    do: permissions != nil and not loading

  # Opened first, the part is drawn and reads itself, which asks each MCP
  # server what it offers: a visit that never opens it asks none. Folded,
  # it stays drawn, so what was opened or typed in it stays.
  defp open_permissions(%{assigns: %{permissions: nil}} = socket),
    do: socket |> assign(:permissions, true) |> load_provenance() |> load_permissions()

  defp open_permissions(socket), do: assign(socket, :permissions, true)

  # The offer the address named, handed to the Scrolls group once: a
  # later read of the group opens no sheet again.
  defp offer_pack(%{assigns: %{pack_offer: id}} = socket) when is_binary(id) do
    if connected?(socket),
      do: send_update(ScrollsComponent, id: "aqua-scrolls-section", pack_offer: id)

    assign(socket, :pack_offer, nil)
  end

  defp offer_pack(socket), do: socket

  # While the page is still loading its load reads everything anyway.
  defp readiness_moved(%{assigns: %{loading: true}} = socket, _what), do: {:noreply, socket}

  # What is known of a program is read as the page renders, so it renders.
  defp readiness_moved(socket, what) do
    socket =
      socket |> assign(:moved, make_ref()) |> load_section(:setup) |> load_section(:agents)

    {:noreply, if(what == :keys, do: load_models(socket), else: socket)}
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
      {:ok, run} ->
        look_at(run)
        put_key_ask(socket, provider, {:asking, run, ask})

      {:error, _refused} ->
        put_key_ask(socket, provider, {:failed, @no_answer})
    end
  end

  # `work` off the page's process, given the page's context and its focus
  # captured: ended with the page (`while_shown/2`), the message it makes
  # sent to the page, and watched, so its loss is the page's to say by the
  # monitor this answers beside the process.
  defp watched(socket, work) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    page = self()

    case Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
           send(page, while_shown(page, fn -> work.(ctx, tag) end))
         end) do
      {:ok, task} -> {:ok, {task, Process.monitor(task)}}
      {:error, _refused} = refused -> refused
    end
  end

  defp put_key_ask(socket, provider, ask),
    do: update(socket, :key_asks, &Map.put(&1, provider, ask))

  # The key whose List its models is out, and the page once it is back.
  defp asking(assigns),
    do: for({provider, {:asking, _run, _ask}} <- assigns.key_asks, do: provider)

  # A key's List its models lost before it answered: every key's press is
  # offered again, and its row reads as a listing that gave no answer,
  # unless a later ask was made since: a loss is its ask's, as an answer
  # is, and one of an earlier ask ends its own Asking and nothing else.
  defp key_lost({:DOWN, monitor, :process, _pid, _reason} = down, socket) do
    mine? = &match?({_provider, {:asking, {_pid, ^monitor}, _ask}}, &1)

    case Enum.find(socket.assigns.key_asks, mine?) do
      {provider, {:asking, _run, ask}} when ask < socket.assigns.asks ->
        {:noreply, update(socket, :key_asks, &Map.delete(&1, provider))}

      {provider, _asking} ->
        {:noreply, update(socket, :key_asks, &Map.put(&1, provider, {:failed, @no_answer}))}

      nil ->
        unexpected(down, socket)
    end
  end

  defp asked_out(socket) do
    for {_provider, {:asking, {_pid, monitor}, _ask}} <- socket.assigns.key_asks,
        do: Process.demonitor(monitor, [:flush])

    update(
      socket,
      :key_asks,
      &Map.reject(&1, fn {_provider, ask} -> match?({:asking, _run, _ask}, ask) end)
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

  # A section's own reload. The roster reads its provenance from one
  # `status` call, re-read first — a revert changes what the card may
  # offer.
  defp load_section(socket, :agents), do: socket |> load_provenance() |> load_agents()
  defp load_section(socket, section) when section in [:about, :notes], do: load_notes(socket)

  # Tool Permissions' two, read once it was opened: the scrolls' provenance
  # is re-read first, since a revert changes what a scroll may offer.
  defp load_section(%{assigns: %{permissions: nil}} = socket, section)
       when section in [:tools, :skills],
       do: socket

  defp load_section(socket, :tools), do: socket |> load_provenance() |> load_tools()
  defp load_section(socket, :skills), do: socket |> load_provenance() |> load_skills()

  defp load_section(socket, :setup) do
    ctx = socket.assigns.context

    providers = Aqua.providers(ctx)

    socket
    |> assign(:providers, providers)
    |> assign(:shipped_keys, shipped_keys(ctx, providers))
    |> assign(:programs, program_brains(ctx))
    |> watch_programs()
    |> ask_standing()
  end

  # The program brains CYFR ships that Aqua and crew may run on
  # (`Opus.Programs.Definition.brains/0`), each with how the row of its name
  # stands, as a crew member on it reads it (`Aqua.model_status/2`): a row of
  # that name on another driver is not this program.
  defp program_brains(ctx) do
    brains = Enum.filter(Opus.Programs.Definition.brains(), & &1.works?)
    status = Aqua.model_status(ctx, Enum.map(brains, &%{"name" => &1.name, "program" => &1.name}))

    for brain <- brains do
      {state, _name} = Map.get(status, brain.name, {:model_unavailable, brain.name})

      # One that runs only in its own terminal is another program here too.
      other? =
        state in [:ready, :program_left_out] and
          Aqua.known_program(ctx, %{"program" => brain.name}).shipped != brain

      Map.put(brain, :state, if(other?, do: :another_program, else: state))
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
  # program answers now rather than as a turn last left it. One being
  # installed is asked once that is over.
  defp ask_standing(socket) do
    %{programs: programs, agents_read: read, asked_on_load: asked, installs: out} = socket.assigns
    asked? = &(MapSet.member?(asked, &1) or is_map_key(out, &1))

    case Enum.reject(standing(programs, read), asked?) do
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

  # What waits is a program's terminal, opened for Set up, its own or its
  # sign-in's (`{:terminal, name, :own | :sign_in}`, that kind
  # `{:unwanted, kind}` once the person gave it up while it opened), a
  # program's status, a press's
  # (`{:ask, name, :press}`) or the load's (`{:ask, name, :load}`), or its
  # list, a press's alone (`{:list, name}`). A list authorizes nothing until
  # it answered, so asking for it takes the last one away.
  defp ask(%{assigns: %{installs: installs}} = socket, items) do
    # Nor is one asked for its list that is not there (`Opus.Brain`).
    items =
      Enum.reject(items, fn item ->
        name = elem(item, 1)

        is_map_key(installs, name) or
          (match?({:list, _name}, item) and
             match?(%{install: %{}}, known(socket, name)))
      end)

    names = for {:list, name} <- items, do: name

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
  defp load_of(_other), do: nil

  # The program a waiting ask or list is of.
  defp asked_of({:ask, name, _by}), do: name
  defp asked_of({:list, name}), do: name
  defp asked_of(_terminal), do: nil

  # What runs next once nothing is out: a terminal Set up asked for before
  # any ask, and no ask while a terminal runs, so one kept folder never
  # runs two of its program at once from here; then the first ask, one
  # program to a task.
  defp next(%{assigns: %{out: nil, waiting: waiting, terminal: terminal}} = socket) do
    case Enum.find(waiting, &match?({:terminal, _name, _what}, &1)) do
      {:terminal, _name, _what} = item ->
        socket |> update(:waiting, &List.delete(&1, item)) |> open_terminal(item)

      nil ->
        case waiting do
          [item | _rest] ->
            if match?(%{ended: nil}, terminal),
              do: socket,
              else: socket |> update(:waiting, &List.delete(&1, item)) |> start_ask(item)

          [] ->
            socket
        end
    end
  end

  defp next(socket), do: socket

  defp start_ask(socket, {:list, name} = item) do
    start(socket, item, fn ctx, page, tag ->
      {:program_listing, tag, name, while_shown(page, fn -> listing(ctx, name) end)}
    end)
  end

  # What it answered, or that it did not, is known as it comes.
  defp start_ask(socket, {:ask, name, _by} = item) do
    start(socket, item, fn ctx, page, tag ->
      _known = while_shown(page, fn -> SetUpComponent.status(ctx, name) end)
      {:program_status, tag, name}
    end)
  end

  # The person's own running terminal of the program, or one started when
  # none runs: the owner decides which (`programs.open`'s `reuse`), so one
  # kept folder never runs two of the program at once from Set up, and
  # sessions that cannot be read refuse the open. Through the gate like
  # the Programs page's Open, at a default size the frame corrects when it
  # attaches. Its sign-in's is always one of its own
  # (`SetUpComponent.open_terminal/4`). That call runs to its end.
  defp open_terminal(socket, {:terminal, program, what} = item) do
    shown = socket.assigns.terminal_row

    start(socket, item, fn ctx, _page, tag ->
      open = fn -> SetUpComponent.open_terminal(ctx, program, what, shown) end
      {:set_up_terminal, tag, run_to_end(ctx.instance, open)}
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
      {:ok, task} ->
        watch = {task, Process.monitor(task)}
        look_at(watch)
        assign(socket, :out, %{task: watch, doing: doing})

      {:error, reason} ->
        refused(socket, doing, reason)
    end
  end

  defp refused(socket, {:list, name}, reason),
    do: socket |> listed(name, {:error, reason}) |> next()

  defp refused(socket, {:ask, name, _by}, reason),
    do: socket |> said(name, :error, error_message(reason)) |> next()

  defp refused(socket, {:terminal, _program, _what}, reason),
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

  defp answered(%{assigns: %{out: %{task: {_pid, task}}}} = socket) do
    Process.demonitor(task, [:flush])
    assign(socket, :out, nil)
  end

  defp answered(socket), do: socket

  # A status ended: what is known of the program is read again, and it serves
  # an ask of the same program that waited for it, answered or not, unless the
  # account may have changed since it was asked. The list this page holds is
  # of the account it was read under, so one answered after that is asked for
  # again, once.
  defp told(socket, name) do
    known = known(socket, name)
    served? = :account not in known.old

    socket
    |> update(
      :waiting,
      &Enum.reject(&1, fn item -> served? and match?({:ask, ^name, _by}, item) end)
    )
    |> assign(:moved, make_ref())
    |> then(&if(known.unanswered == nil, do: relisted(&1, name, known), else: &1))
    |> list_unlisted(name)
    |> next()
  end

  # What this page's last ask for the list answered, a list or none, is of
  # the account it was asked under. One of before is asked again, but of a
  # program signed out, which would refuse it; one refused for want of a
  # sign-in the program now says it has is dropped; and a list another page
  # read since is taken.
  defp relisted(socket, name, %{old: old, listing: listing, account: account}) do
    held = socket.assigns.listings[name]

    cond do
      held == nil or (:listing in old and account == :signed_out) ->
        socket

      :listing in old ->
        ask(socket, [{:list, name}])

      match?({:signed_out, _sentence}, held) and account in [:signed_in, :key, :not_needed] ->
        update(socket, :listings, &Map.delete(&1, name))

      match?({:ok, _last}, held) and listing != nil ->
        update(socket, :listings, &Map.put(&1, name, {:ok, listing}))

      true ->
        socket
    end
  end

  # Each program that stands, asked where something changed it.
  defp asked_moved(%{assigns: %{programs: programs, agents_read: read}} = socket),
    do: programs |> standing(read) |> Enum.reduce(socket, &ask_moved(&2, &1))

  # Until Aqua is set up the page offers a program's models, and only a list
  # of this view authorizes one: a program that can be run is asked for its
  # list once it said how it stands. So is one that never listed whose check
  # failed, since whether a member is on another model than that default its
  # list says, or whose models are in use (`SetUpComponent.unnamed?/2`).
  defp list_unlisted(%{assigns: %{agents_read: read} = assigns} = socket, name) do
    {standing, _asks, known} = rows_known(assigns)

    with true <- name in standing and not is_map_key(assigns.listings, name),
         %{listing: listing, checked: checked} <- known[name],
         true <- connected?(assigns.programs, known, name),
         down = crew_down(read, assigns.providers, assigns),
         true <-
           (listing == nil and match?(%{ready: false}, checked)) or
             SetUpComponent.unnamed?(assigns.context, name) or
             not set_up?(AgentsComponent.aqua_state(read, known, assigns.providers, down)) do
      ask(socket, [{:list, name}])
    else
      _set_up_or_listed -> socket
    end
  end

  # What a step left known of the program is read again.
  defp learnt(socket, name),
    do:
      socket
      |> update(:said, &Map.delete(&1, name))
      |> load_section(:setup)
      |> list_unlisted(name)

  # An answer is the program's as it is now, so it serves a press that waits
  # for the same program's list, which is not asked again.
  defp listed(socket, name, result) do
    answer =
      case result do
        {:ok, %{models: _models} = listing} ->
          {:ok, listing}

        # It said it needs a sign-in: the row offers its Sign in.
        {:error, {:signed_out, sentence}} ->
          {:signed_out, sentence}

        {:error, reason} ->
          {:error, unlisted_words(socket, reason, AgentsComponent.program_title(name))}
      end

    socket
    |> update(:waiting, &List.delete(&1, {:list, name}))
    |> update(:listings, &Map.put(&1, name, answer))
  end

  defp known(socket, name), do: Aqua.known_program(socket.assigns.context, %{"program" => name})

  defp lost(socket, {:list, name}),
    do: socket |> listed(name, {:error, :lost}) |> next()

  defp lost(socket, {:ask, name, _by}), do: told(socket, name)

  defp lost(socket, {:terminal, _program, _what}),
    do: socket |> assign(:terminal_refused, "Its terminal did not open. Try again.") |> next()

  # The person gave up the terminal still to open: one not begun is not
  # opened, and one being opened is not shown (`terminal_opened/2`). A
  # sign-in being opened is its owner's to end, whether this page stays or
  # goes (`Opus.Programs.end_sign_in/2`).
  defp terminal_unwanted(socket) do
    socket =
      update(
        socket,
        :waiting,
        &Enum.reject(&1, fn item -> match?({:terminal, _name, _what}, item) end)
      )

    case socket.assigns.out do
      %{doing: {:terminal, name, what}} = out when what in [:own, :sign_in] ->
        if what == :sign_in, do: :ok = Opus.Programs.end_sign_in(socket.assigns.context, name)
        assign(socket, :out, %{out | doing: {:terminal, name, {:unwanted, what}}})

      _another ->
        socket
    end
  end

  # A terminal the person gave up as it opened never becomes the page's: it
  # is ended, unless it is the program's own and they asked for that again
  # meanwhile.
  defp terminal_opened(
         %{assigns: %{out: %{doing: {:terminal, name, {:unwanted, what}}} = out}} = socket,
         result
       ) do
    again = {:terminal, name, :own}

    if what == :own and again in socket.assigns.waiting do
      socket
      |> update(:waiting, &List.delete(&1, again))
      |> assign(:out, %{out | doing: again})
      |> terminal_opened(result)
    else
      socket |> answered() |> SetUpComponent.unshown(result) |> next()
    end
  end

  # Set up's terminal, shown in its window; one that did not open says
  # why there.
  defp terminal_opened(
         %{assigns: %{out: %{doing: {:terminal, program, what}}}} = socket,
         result
       ) do
    socket = answered(socket)

    case result do
      {:ok, %{session: session}} ->
        shown = SetUpComponent.shown_terminal(program, what, session)
        socket |> TerminalComponent.show(shown) |> next()

      {:error, reason} ->
        socket |> assign(:terminal_refused, error_message(reason)) |> next()
    end
  end

  defp terminal_opened(socket, _result), do: socket

  # Set up's terminal given up. Its sign-in's is ended. From its own the page detaches,
  # which ends nothing.
  defp set_up_detached(
         %{assigns: %{terminal: %{panel: "set-up", sign_in: true, ended: nil}}} = socket
       ),
       do: TerminalComponent.close(socket)

  defp set_up_detached(%{assigns: %{terminal: %{panel: "set-up"}}} = socket),
    do: TerminalComponent.detach(socket)

  defp set_up_detached(socket), do: socket

  # The program's row made, once the person confirms it
  # (`SetUpComponent.create/2`), made again once confirmed.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:set_up_create, name} = tag, tool, args, socket),
    do:
      {:noreply,
       socket |> assign(:set_up, name) |> SetUpComponent.create(tag, tool, args) |> created(name)}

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

  defp unlisted_words(_socket, :not_installed, title),
    do: "#{title} is not installed. Install it first."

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

  # What waited on the terminal in Set up is asked once it ends; its program
  # is asked by its own notice (`Cyfr.Bus.Program`).
  @impl PrismWeb.TerminalComponent
  def terminal_ended(socket, %{panel: "set-up"} = terminal),
    do: socket |> SetUpComponent.terminal_left(terminal) |> next()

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

  defp load_permissions(socket), do: socket |> load_tools() |> load_skills()

  defp load_tools(socket) do
    send_update(ToolsComponent,
      id: "aqua-tools",
      provenance: socket.assigns.provenance,
      load: true
    )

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

  @doc """
  Programs and keys: what Aqua and its crew think with. A row for each
  program brain CYFR ships (`Opus.Programs.Definition.brains/0`), its
  state as this page's own ask of it answered (`AgentsComponent.known/4`)
  and its buttons (`SetUpComponent.row_button/1`): Not installed, with
  Set up; Needs sign-in, with Sign in, which opens Set up on its sign-in;
  Ready, with the plan its account answer named, only once that answer said
  signed in; Checking while it is asked. Then a row for each key: no key, with
  Add key, which opens the key's one field (`key_field/1`) for a key CYFR
  ships the definition of and leads to the Vault page for any other; a saved key as its provider answered its `models` call
  (`brain_state/1`), with Change key for the person's own, each leading
  to the Vault page, or, never asked or its last press answering no list, with List
  its models, its row reading that answer's own sentence. A row its
  provider refused or left unanswered says what it said under its words.
  What a row's button caused is said under that row.
  """
  attr :programs, :any, required: true
  attr :providers, :any, required: true
  attr :known, :map, required: true
  attr :listings, :map, required: true
  attr :said, :map, required: true
  attr :checking, :map, required: true
  attr :athanor, :any, required: true
  attr :model_errors, :map, required: true
  attr :model_refused, :map, required: true
  attr :models_loaded, :boolean, required: true
  attr :models_unread, :boolean, required: true
  attr :models_by_provider, :map, required: true
  attr :key_asks, :map, default: %{}
  attr :shipped_keys, :map, default: %{}
  attr :key_open, :any, default: nil
  attr :key_said, :map, default: %{}
  attr :room, :map, default: %{}

  def programs_panel(assigns) do
    keys =
      case assigns.providers do
        {:ok, providers} -> Enum.map(providers, &Map.put(&1, :answer, answer(&1, assigns)))
        _unread -> []
      end

    assigns =
      assigns
      |> assign(:keys, keys)
      |> assign(:pressing, asking(assigns) != [])
      |> assign(:rows, assigns.programs || [])

    ~H"""
    <div id="aqua-programs" phx-hook="LocalTimes" class="@container">
      <p
        :if={match?({:error, _}, @providers)}
        data-test="keys-unavailable"
        class="py-2 text-note text-status-warning"
      >
        The keys this CYFR can connect cannot be read right now — try again.
      </p>

      <div class="divide-y divide-border-default">
        <div
          :for={program <- @rows}
          id={"aqua-program-" <> program.name}
          data-state={SetUpComponent.state(program, @known)}
          class="py-3"
        >
          <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 @lg:grid-cols-[9rem_minmax(0,1fr)_minmax(0,11rem)_auto]">
            <span class="text-read font-medium text-text-primary">{program.title}</span>
            <span
              data-test="program-need"
              class="order-last col-span-2 text-note text-text-secondary @lg:order-none @lg:col-span-1"
            >
              {SetUpComponent.need(program)}
              <span
                :if={v = SetUpComponent.version_words(@known[program.name])}
                data-test="program-version"
              >
                · {v}
              </span>
            </span>
            <span
              class={[
                "order-last col-span-2 text-note @lg:order-none @lg:col-span-1",
                SetUpComponent.state_class(program, @known)
              ]}
              data-test="program-state"
            >
              <.timed words={state_words(program, @known)} />
            </span>
            <%!-- A button's height whether or not the row has one now: a
                  row whose check passed offers none, and keeps its height. --%>
            <span class="flex min-h-10 flex-wrap justify-end gap-2 justify-self-end">
              <.program_button program={program} known={@known} athanor={@athanor} />
            </span>
          </div>
          <.row_said
            said={row_said(program.name, @said, @known)}
            shown={@room[program.name] || []}
          />
        </div>

        <SetUpComponent.not_offered />

        <div id="aqua-keys" class="divide-y divide-border-default">
          <p
            :if={@models_unread and @keys != []}
            data-test="models-unread"
            class="py-2 text-note text-status-warning"
          >
            The models these keys list cannot be read right now.
            <button
              type="button"
              phx-click="read_models"
              class="text-text-primary underline hover:text-text-secondary"
            >
              Try again
            </button>
          </p>
          <p
            :if={@providers == {:ok, []}}
            data-test="no-keys"
            class="py-3 text-note text-text-secondary"
          >
            No key here yet ·
            <.link
              navigate={PrismWeb.Focus.path(@athanor, "/compendium")}
              class="text-text-primary underline hover:text-text-secondary"
            >
              Add a model from the Compendium
            </.link>
          </p>
          <div
            :for={key <- @keys}
            id={"aqua-key-" <> key.provider}
            data-state={key.state}
            class="py-3"
          >
            <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 @lg:grid-cols-[9rem_minmax(0,1fr)_minmax(0,11rem)_auto]">
              <span class="text-read font-medium text-text-primary">{key_title(key)}</span>
              <span
                data-test="key-need"
                class="order-last col-span-2 text-note text-text-secondary wrap-anywhere @lg:order-none @lg:col-span-1"
              >
                {row_line(key)}
              </span>
              <span
                class={[
                  "order-last col-span-2 min-w-0 text-note wrap-anywhere @lg:order-none @lg:col-span-1",
                  key_class(key)
                ]}
                data-test="key-state"
              >
                {key_words(key)}
              </span>
              <span class="flex items-center gap-2 self-start justify-self-end">
                <.key_button
                  key={key}
                  athanor={@athanor}
                  pressing={@pressing}
                  shipped={is_map_key(@shipped_keys, key.provider)}
                  open={@key_open == key.provider}
                />
              </span>
            </div>
            <.key_field
              :if={@key_open == key.provider and is_map_key(@shipped_keys, key.provider)}
              key={key}
              shipped={@shipped_keys[key.provider]}
              refusal={@key_said[key.provider]}
            />
            <.row_said :if={said = @said[key.provider]} said={said} />
            <p
              :if={sentence = provider_said(key)}
              data-test="key-answer"
              class="mt-1 text-note text-status-warning wrap-anywhere"
            >
              {sentence}
            </p>
            <p
              :if={(brain_state(key) == :not_connected and key.need) && !key.shared}
              data-test="replace-key"
              class="mt-1 text-note text-text-secondary"
            >
              If the key is wrong,
              <.link
                navigate={PrismWeb.Focus.path(@athanor, "/vault")}
                class="text-text-primary underline hover:text-text-secondary"
              >replace it in the Vault</.link> with its Rotate button.
            </p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :program, :map, required: true
  attr :known, :map, required: true
  attr :athanor, :any, required: true

  # A program row's buttons (`SetUpComponent.row_button/1`),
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
      class="text-note text-text-primary underline hover:text-text-secondary"
    >
      Open in Programs
    </.link>
    <SetUpComponent.row_button program={@program} known={@known} />
    """
  end

  attr :key, :map, required: true
  attr :pressing, :boolean, default: false
  attr :athanor, :any, required: true
  attr :shipped, :boolean, default: false
  attr :open, :boolean, default: false

  # A key row's buttons: List its models where a press may ask it, shown
  # disabled while another key's is out, and the way to the Vault page,
  # Add key, or Change key for the person's own saved key.
  defp key_button(assigns) do
    ~H"""
    <.button
      :if={listable?(@key)}
      variant="secondary"
      size="sm"
      disabled={@pressing}
      phx-click="list_models"
      phx-value-provider={@key.provider}
      data-test="list-models"
    >
      List its models
    </.button>
    <%= cond do %>
      <% @key.shared -> %>
      <% @key.state == :needs_key and @shipped -> %>
        <.button
          variant="secondary"
          size="sm"
          phx-click="open_key"
          phx-value-provider={@key.provider}
          aria-expanded={to_string(@open)}
          aria-controls={key_form(@key.provider)}
          data-test="paste-key"
        >
          {if @open, do: "Close", else: "Add key"}
        </.button>
      <% @key.state == :needs_key -> %>
        <.link
          navigate={vault_path(@athanor, @key)}
          data-test="add-key"
          class={button_class("secondary", "sm")}
        >
          Add key
        </.link>
      <% @key.state == :ready and @key.need != nil -> %>
        <.link
          navigate={vault_path(@athanor, @key)}
          data-test="change-key"
          class={button_class("ghost", "sm")}
        >
          Change key
        </.link>
      <% true -> %>
    <% end %>
    """
  end

  attr :key, :map, required: true
  attr :shipped, :map, required: true
  attr :refusal, :any, default: nil

  # The one field a key CYFR ships the definition of is pasted in: under it,
  # where the key goes, from that definition. The browser keeps what is
  # typed (`phx-update="ignore"`), so the form can be sent again once the
  # entry is confirmed and the page never draws the value. A change of the
  # field tells the page so, with no value (the `AquaPage` hook), and its
  # refusal goes then and not before: an empty press keeps its refusal.
  defp key_field(assigns) do
    assigns = assign(assigns, :input, "aqua-key-input-" <> assigns.key.provider)

    ~H"""
    <form
      id={key_form(@key.provider)}
      phx-submit="paste_key"
      data-test="key-form"
      class="mt-3 max-w-sm space-y-3"
    >
      <input type="hidden" name="provider" value={@key.provider} />
      <.form_field label={key_title(@key)} for={@input} refusal={@refusal}>
        <div id={@input <> "-kept"} phx-update="ignore">
          <.secret_field
            id={@input}
            field="key"
            aria-describedby={@input <> "-goes"}
            data-key-provider={@key.provider}
          />
        </div>
      </.form_field>
      <p id={@input <> "-goes"} data-test="key-goes" class="text-note text-text-secondary">
        Goes only to {Enum.join(@shipped.hosts, ", ")}.
      </p>
      <.button type="submit" variant="secondary" size="sm" data-test="save-key">Save key</.button>
    </form>
    """
  end

  # The Vault page's form for a key's brain: it reads the need the brain
  # declares from its reference, as plain hints.
  defp vault_path(athanor, key),
    do: PrismWeb.Focus.path(athanor, "/vault?" <> URI.encode_query(%{"need" => key.ref}))

  attr :said, :any, required: true
  attr :shown, :list, default: []

  # What a row's button caused, said under that row. What the row showed
  # since the page opened keeps its room in the same cell, unseen and
  # unread (`SetUpComponent.room_of/2`), so the row never grows shorter
  # while a person is on the page.
  defp row_said(assigns) do
    line = words_of(assigns.said)
    assigns = assign(assigns, line: line, rooms: SetUpComponent.room_of(assigns.shown, line))

    ~H"""
    <div :if={@said || @rooms != []} class="mt-1 grid">
      <p
        :if={@said}
        role="status"
        data-test="row-said"
        class={[
          "[grid-area:1/1] text-note wrap-anywhere",
          if(elem(@said, 0) == :ok, do: "text-text-secondary", else: "text-status-warning")
        ]}
      >
        <SetUpComponent.said_words line={@line} />
      </p>
      <p
        :for={room <- @rooms}
        aria-hidden="true"
        data-test="row-held"
        class="invisible [grid-area:1/1] text-note wrap-anywhere"
      >
        <SetUpComponent.said_words line={room} />
      </p>
    </div>
    """
  end

  # What a row says, as `SetUpComponent.said_words/1` takes it.
  defp words_of({_kind, line}), do: line
  defp words_of(nil), do: nil

  # What each program's row shows, remembered after each render for as long
  # as the page stands (`SetUpComponent.room_of/2`), read as the row drew it.
  defp remember_rows(%{assigns: %{programs: [_ | _] = programs} = assigns} = socket) do
    {_standing, _asks, known} = rows_known(assigns)

    room =
      Enum.reduce(programs, assigns.row_room, fn %{name: name}, room ->
        case words_of(row_said(name, assigns.said, known)) do
          nil -> room
          line -> Map.update(room, name, [line], &[line | SetUpComponent.room_of(&1, line)])
        end
      end)

    if room == assigns.row_room, do: socket, else: assign(socket, :row_room, room)
  end

  defp remember_rows(socket), do: socket

  # The programs whose row stands, which of them this page asks, and what is
  # known of each, as the page reads them for a render.
  defp rows_known(assigns) do
    standing = standing(assigns.programs, assigns.agents_read)
    asks = asks(assigns)
    checking = Map.keys(assigns.checking)
    {standing, asks, AgentsComponent.known(assigns.context, standing, asks, checking)}
  end

  # Why its program's last install failed, the owner's word; else, but while
  # its program is being asked or checked, the row's own notice; else what
  # its row says on every page (`SetUpComponent.trouble/1`).
  defp row_said(name, said, known) do
    known = known[name]

    said = if not AgentsComponent.checking?(%{name => known}, name), do: said[name]
    trouble = SetUpComponent.trouble(known)

    cond do
      SetUpComponent.install_failed(known) -> {:error, trouble}
      said -> said
      trouble -> {:error, trouble}
      true -> nil
    end
  end

  # A program row's state in the words every page gives it
  # (`SetUpComponent.state_words/2`), and a row turned off, unfit,
  # another program's or unread by why.
  defp state_words(program, known) do
    case SetUpComponent.state(program, known) do
      state when state in ["program_disabled", "program_unfit", "another_program"] ->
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
      key.state != :ready -> "text-status-warning"
      brain_state(key) == :listed -> "text-text-primary"
      down?(brain_state(key)) -> "text-status-warning"
      true -> "text-text-secondary"
    end
  end

  defp plan_line(:program_disabled), do: "Turned off on the Programs page"

  defp plan_line(:another_program), do: "Its row on the Programs page runs another program"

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
  defp pressed({:asking, _run, _ask}), do: :asking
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

  # The states of Aqua's member (`AgentsComponent.aqua_state/4`) that read
  # Ready: its program said it is signed in, has a key or needs neither, or
  # has no way to say, or its key is saved.
  @ready [:ready, :key_saved, :no_key_needed, :key_configured, :no_sign_in, :cannot_tell]

  # An Aqua that is set up and does not answer now, each with the pill's
  # words; any other state is one not set up.
  @waits %{
    checking: "Checking…",
    installing: "Installing…",
    install_failed: "Install failed",
    not_installed: "Not installed",
    blocked: "Cannot run",
    outdated: "Needs an update",
    unread_version: "Cannot tell its version",
    not_checked: "Not checked",
    check_failed: "Check failed",
    no_answer: "No answer",
    signed_out: "Needs sign-in",
    down: "Not ready"
  }

  @doc """
  How Aqua of `ctx`'s athanor stands, as the pill of its page would read it
  now: `:answers` (Ready), `:check_failed`, whose turns are asked all the
  same, `:waits`, set up and not answering, or `:unset`.
  It is read from what is known of the crew, the keys and the programs: no
  program is asked and no brain is run. A crew that cannot be read is
  `:waits`, since nothing says it is not set up.
  """
  @spec stands(Sanctum.Context.t()) :: :answers | :check_failed | :waits | :unset
  def stands(ctx) do
    case AgentsComponent.read(ctx) do
      nil ->
        :waits

      read ->
        providers = Aqua.providers(ctx)
        known = AgentsComponent.known(ctx, read.listable, %{}, [])
        down = crew_down(read, providers, listing(PrismWeb.ModelCatalog.kept(ctx)))
        state = AgentsComponent.aqua_state(read, known, providers, down)

        cond do
          state in @ready -> :answers
          state == :check_failed -> :check_failed
          set_up?(state) -> :waits
          true -> :unset
        end
    end
  end

  # What the page's `answer/2` reads of a listing, of one kept.
  defp listing(parsed) do
    %{
      models_by_provider: parsed.models,
      model_refused: parsed.refused,
      model_errors: parsed.errors,
      models_unread: false,
      models_loaded: true,
      key_asks: %{}
    }
  end

  defp pill(state) when state in @ready, do: "Ready"
  defp pill(state), do: Map.get(@waits, state, "Not set up")

  # Every word the pill can say (`pill/1`).
  @pill_words Enum.uniq(["Ready", "Not set up" | Map.values(@waits)])

  defp set_up?(state), do: state in @ready or is_map_key(@waits, state)

  # A program a member can be put on now: it is there, says nothing against a
  # turn, and did not last fail to answer, or failed its check alone, which
  # asks its default model, and is not known to list no other. While it is asked, it stands
  # as it did before, so step 2 keeps its place through the ask.
  defp connected?(programs, known, name) do
    shipped = Enum.find(programs || [], &(&1.name == name))
    known = Map.merge(known[name], %{asking: false, checking: false})

    (shipped == nil or shipped.state == :ready) and not known.installing and
      known.install == nil and known.program == :available and
      known.account in [:signed_in, :key, :not_needed, :unknown] and
      case SetUpComponent.failure(known) do
        nil -> true
        {:ask, _reason} -> false
        {:check, _reason} -> not match?(%{models: []}, known.listing)
      end
  end

  # What Aqua can be put on in step 2, as the crew's form offers them
  # (`AgentsComponent.brains/4`), less a program whose next step is still
  # its own: of one that cannot tell its sign-in, until it listed a model.
  defp connected(assigns, known) do
    assigns.models_by_provider
    |> AgentsComponent.brains(
      assigns.brain_refs,
      AgentsComponent.runnable(assigns.standing, known),
      assigns.providers
    )
    |> Enum.filter(fn
      %{value: "program:" <> name} ->
        connected?(assigns.programs, known, name) and
          (not cannot_tell?(assigns.programs, known, name) or
             listed?(assigns.listings, known, name))

      _key ->
        true
    end)
  end

  # Whether the program needs a sign-in and has no way to say it has one.
  defp cannot_tell?(programs, known, name) do
    shipped = Enum.find(programs || [], &(&1.name == name))
    known[name].account == :unknown and shipped != nil and shipped.sign_in != :optional
  end

  # Whether the program listed a model, and did not say it needs a sign-in
  # to when this page last asked.
  defp listed?(listings, known, name),
    do: known[name].listing != nil and not match?({:signed_out, _sentence}, listings[name])

  # The models step 2 offers for what is chosen: a key's, as its provider
  # listed them; a program's own default first, then what its list names
  # (`run_on_listing/4`). Where the default did not answer the person chooses:
  # which of the others it is, its driver may not say (OpenCode's names none).
  defp run_on_models(%{kind: :key, models: models}, _listing, _known), do: models

  defp run_on_models(%{value: "program:" <> name}, listing, known) do
    first = if SetUpComponent.failure(known[name]), do: @choose, else: "Its default model"
    listed = if listing, do: listing.models, else: []
    [{"", first} | Enum.map(listed, &{&1.id, Map.get(&1, :name) || &1.id})]
  end

  # The list of the program chosen in step 2: this view's, or the one it gave
  # last; one of before its account may last have changed only while the
  # program is `asked`, step 2 closed.
  defp run_on_listing(%{value: "program:" <> name}, listings, known, asked) do
    %{old: old, listing: last} = known[name]

    cond do
      asked == nil and :listing in old -> nil
      match?({:ok, _listing}, listings[name]) -> elem(listings[name], 1)
      true -> last
    end
  end

  defp run_on_listing(_key_or_none, _listings, _known, _asked), do: nil

  # The program chosen in step 2 whose list was asked for and did not come,
  # and which offers no other (`run_on_listing/4`).
  defp run_on_unread(%{value: "program:" <> name}, nil, nil, listings) do
    if match?({kind, _it} when kind in [:ok, :error], listings[name]), do: name
  end

  defp run_on_unread(_chosen, _listing, _asked, _listings), do: nil

  # Why the default model of the program chosen in step 2 is not offered.
  defp default_down(%{value: "program:" <> name}, known) do
    if failure = SetUpComponent.failure(known[name]), do: SetUpComponent.why(failure)
  end

  defp default_down(_key_or_none, _known), do: nil

  @impl true
  def render(assigns) do
    {standing, asks, known} = rows_known(assigns)
    program = assigns.set_up && Opus.Programs.Definition.brain(assigns.set_up)
    down = crew_down(assigns.agents_read, assigns.providers, assigns)
    read = assigns.agents_read
    state = AgentsComponent.aqua_state(read, known, assigns.providers, down)
    assigns = assign(assigns, standing: standing, program_asks: asks)
    brains = connected(assigns, known)

    asked =
      for {name, known} <- known, known.checking or known.asking, do: name

    answered =
      Enum.reject(brains, &(&1.value in Enum.map(asked, fn name -> "program:" <> name end)))

    chosen =
      Enum.find(brains, List.first(brains), &(&1.value == assigns.run_on["brain"]))

    # `rendered` has the roster render, and so read what is known, whenever
    # the page does.
    assigns =
      assigns
      |> assign(:known, known)
      |> assign(:rendered, make_ref())
      |> assign(:down, down)
      |> assign(:set_up_program, program)
      |> assign(:set_up_facts, program && set_up_facts(assigns, program.name, known))
      |> assign(:read, read != nil)
      |> assign(:ready, state in @ready)
      |> assign(:aqua_state, state)
      |> assign(:pill_words, @pill_words)
      |> assign(:set?, set_up?(state))
      |> assign(:names, connected_names(answered, state in @ready && aqua_on(read)))
      # The first step names what step 2 offers, a program being checked
      # among them, so the line keeps its size while the check runs and
      # step 2 says it is checked.
      |> assign(:step_names, connected_names(brains, nil))
      |> assign(:asked, asked)
      |> assign(:heard, heard(assigns))
      |> assign(:brains, brains)
      |> assign(:chosen, chosen)
      # Step 2 waits on every ask of its program, a load's too, whose list
      # then follows.
      |> assign(
        :chosen_asked,
        chosen &&
          program_asked(chosen, asked ++ Map.keys(asks) ++ listing_asked(assigns.listings))
      )
      |> then(
        &assign(&1, :listing, run_on_listing(chosen, assigns.listings, known, &1.chosen_asked))
      )
      |> then(&assign(&1, :models, chosen && run_on_models(chosen, &1.listing, known)))
      |> then(
        &assign(
          &1,
          :models_missed,
          run_on_unread(chosen, &1.listing, &1.chosen_asked, assigns.listings)
        )
      )
      |> assign(:default_down, default_down(chosen, known))

    ~H"""
    <div id="aqua-page" phx-hook="AquaPage" class="space-y-6">
      <.page_header
        title="Aqua"
        explain={
          if @set?,
            do: "Aqua is this CYFR's assistant.",
            else: "Aqua is this CYFR's assistant. It needs one program or key to run on."
        }
      >
        <:actions>
          <%!-- Every word the pill can say keeps its room in one cell,
                unseen and unread, so its width is the widest word's and
                the header lays out the same whatever Aqua's state. On a
                phone it stands on a line of its own, the buttons together
                under it. --%>
          <span :if={@read} class="basis-full sm:basis-auto">
            <span
              data-test="aqua-pill-cell"
              class={[
                "inline-grid justify-items-center rounded-full px-3 py-1 text-label font-medium",
                if(@ready,
                  do: "bg-status-success/15 text-status-success",
                  else: "bg-surface-overlay text-text-secondary"
                )
              ]}
            >
              <span
                id="aqua-pill"
                data-test="aqua-state"
                data-state={
                  cond do
                    @ready -> "ready"
                    @aqua_state == :checking -> "checking"
                    @aqua_state == :check_failed -> "check-failed"
                    @set? -> "waits"
                    true -> "not-set-up"
                  end
                }
                class="[grid-area:1/1]"
              >
                {pill(@aqua_state)}
              </span>
              <span
                :for={word <- @pill_words}
                :if={word != pill(@aqua_state)}
                aria-hidden="true"
                data-test="aqua-state-held"
                class="invisible [grid-area:1/1]"
              >
                {word}
              </span>
            </span>
          </span>
          <PrismWeb.SystemLayer.Walkthrough.starts
            id="aqua-walkthrough"
            walk="aqua"
            variant="ghost"
            size="sm"
          />
          <%!-- The panel's own open, and Settings' own close: the two
                presses a person would make, in one. Once Aqua is set up it
                stands in every state, so no state moves the header, disabled
                while Aqua cannot answer. A failed check is no such state: a
                turn is asked of the program whatever its check said. --%>
          <.button
            :if={@set?}
            id="aqua-ask"
            disabled={not (@ready or @aqua_state in [:checking, :check_failed])}
            phx-click={
              Phoenix.LiveView.JS.push("open", target: "#aqua-panel-root")
              |> Phoenix.LiveView.JS.push("show_canvas", target: "#shell-page")
            }
          >
            Ask Aqua
          </.button>
        </:actions>
      </.page_header>

      <.live_loading :if={@loading} message="Loading Aqua…" />

      <%!-- Set-up, shown until Aqua is set up: the next step's button is
            the one solid button. --%>
      <ol :if={@read and not @set?} id="aqua-steps" class="space-y-3">
        <.step
          id="aqua-step-connect"
          n={1}
          title="Connect a program or a key"
          explain={(@brains == [] or @connect_open) && "One is enough."}
          done={@brains != []}
        >
          <.connected_line
            names={@step_names}
            checking={@asked}
            open={@connect_open}
            always={@brains != []}
          />
          <div hidden={@brains != [] and not @connect_open} data-test="connect-list">
            <.programs_panel
              programs={@programs}
              providers={@providers}
              known={@known}
              listings={@listings}
              said={@said}
              checking={@checking}
              athanor={@athanor}
              model_errors={@model_errors}
              model_refused={@model_refused}
              models_loaded={@models_loaded}
              models_unread={@models_unread}
              models_by_provider={@models_by_provider}
              key_asks={@key_asks}
              shipped_keys={@shipped_keys}
              key_open={@key_open}
              key_said={@key_said}
              room={@row_room}
            />
          </div>
        </.step>

        <.step
          id="aqua-step-runs-on"
          n={2}
          title="Choose what Aqua runs on"
          waits={@brains == []}
        >
          <form
            :if={@chosen}
            id="aqua-run-on"
            phx-change="run_on_draft"
            phx-submit="run_aqua_on"
            class="max-w-sm space-y-4"
          >
            <.form_field :if={length(@brains) > 1} label="Program or key" for="aqua-run-on-brain">
              <select id="aqua-run-on-brain" name="brain" class={["w-full", field_class()]}>
                <option
                  :for={brain <- @brains}
                  value={brain.value}
                  selected={brain.value == @chosen.value}
                >
                  {brain.title}
                </option>
              </select>
            </.form_field>
            <SetUpComponent.not_offered :if={length(@brains) > 1} />
            <input :if={length(@brains) == 1} type="hidden" name="brain" value={@chosen.value} />
            <.form_field label="Model" for="aqua-run-on-model" refusal={@run_on_said}>
              <select
                id="aqua-run-on-model"
                name="model"
                aria-describedby="aqua-run-on-model-refusal"
                required={@default_down != nil}
                disabled={@chosen_asked != nil}
                class={["w-full disabled:cursor-not-allowed", field_class()]}
              >
                <option
                  :for={{id, name} <- @models}
                  value={id}
                  selected={id == (@run_on["model"] || elem(hd(@models), 0))}
                >
                  {name}
                </option>
              </select>
            </.form_field>
            <%!-- Closed while the program chosen is checked or its list
                  asked, a load's ask too, as the crew's forms close what waits on a list; what the form says of it, Checking… or
                  why its default model did not answer, stands in the same
                  foot (`AgentsComponent.form_foot/1`), under the controls. --%>
            <AgentsComponent.form_foot>
              <.button type="submit" id="aqua-run-on-press" disabled={@chosen_asked != nil}>
                Run Aqua on {@chosen.title}
              </.button>
              <:line :if={@chosen_asked}>
                <p
                  data-test="run-on-checking"
                  class="min-w-0 truncate text-label text-text-secondary"
                >
                  Checking…
                </p>
              </:line>
              <:said :if={!@chosen_asked && @default_down}>
                <p data-test="default-down" class="min-w-0 text-label wrap-anywhere">
                  <span class="text-status-warning">{@default_down}</span>
                  <span class="text-text-secondary">
                    That was its default model. Choose another, which may still answer.
                  </span>
                </p>
              </:said>
              <:said :if={@models_missed}>
                <p
                  data-test="models-missed"
                  class="flex min-w-0 flex-wrap items-center gap-x-2 text-label"
                >
                  <span class="text-status-warning">Its models could not be read.</span>
                  <button
                    type="button"
                    phx-click="list_program"
                    phx-value-program={@models_missed}
                    data-test="list-program"
                    class="text-text-primary underline hover:text-text-secondary"
                  >
                    Refresh
                  </button>
                </p>
              </:said>
            </AgentsComponent.form_foot>
          </form>
        </.step>

        <.step id="aqua-step-ask" n={3} title="Ask Aqua" waits={true} />
      </ol>

      <%!-- What stands in every state: what Aqua runs on, the crew, the
            programs and keys once Aqua is set up, what Aqua remembers and
            Tool Permissions. --%>
      <div id="aqua-rest" class="space-y-6">
        <.live_component
          module={AgentsComponent}
          id="aqua-agents"
          context={@context}
          athanor={@athanor}
          provenance={@provenance}
          models_by_provider={@models_by_provider}
          brain_refs={@brain_refs}
          standing={@standing}
          rendered={@rendered}
          program_listings={@listings}
          program_asks={@program_asks}
          providers={@providers}
          down={@down}
          heard={@heard}
          checking={Map.keys(@checking)}
          installs={Map.keys(@installs)}
        />

        <%!-- Once Aqua is set up the programs and keys stand folded under
              the crew that runs on them. --%>
        <section
          :if={@set?}
          id="aqua-connections"
          aria-label="Programs and keys"
          class="rounded-lg border border-border-default bg-surface-raised p-5"
        >
          <h3 class="text-heading font-semibold text-text-primary">Programs and keys</h3>
          <div class="mt-3">
            <.connected_line names={@names} checking={@asked} open={@connect_open} always />
          </div>
          <div hidden={not @connect_open} data-test="connect-list" class="mt-3">
            <.programs_panel
              programs={@programs}
              providers={@providers}
              known={@known}
              listings={@listings}
              said={@said}
              checking={@checking}
              athanor={@athanor}
              model_errors={@model_errors}
              model_refused={@model_refused}
              models_loaded={@models_loaded}
              models_unread={@models_unread}
              models_by_provider={@models_by_provider}
              key_asks={@key_asks}
              shipped_keys={@shipped_keys}
              key_open={@key_open}
              key_said={@key_said}
              room={@row_room}
            />
          </div>
        </section>

        <div id="aqua-remembers">
          <.live_component module={NotesComponent} id="aqua-notes-section" context={@context} />
        </div>

        <section
          id="aqua-permissions"
          aria-label="Tool Permissions"
          class="scroll-mt-6 @3xl:scroll-mt-16 rounded-lg border border-border-default bg-surface-raised p-5"
        >
          <div class="flex items-center justify-between gap-3">
            <div class="min-w-0">
              <h3 class="text-heading font-semibold text-text-primary">Tool Permissions</h3>
              <p data-test="permissions-stand" class="mt-1 text-note text-text-secondary">
                {if @permissions,
                  do: "Offered to Aqua and every crew member.",
                  else: permissions_stand(@agents_read)}
              </p>
            </div>
            <.button
              variant="secondary"
              size="sm"
              class="shrink-0"
              phx-click="permissions"
              aria-expanded={to_string(@permissions == true)}
              aria-label={
                if @permissions, do: "Close Tool Permissions", else: "Open Tool Permissions"
              }
              data-test="permissions-press"
            >
              {if @permissions, do: "Close", else: "Open"}
            </.button>
          </div>
          <div :if={@permissions != nil} hidden={not @permissions} class="mt-4">
            <.live_component
              module={ToolsComponent}
              id="aqua-tools"
              context={@context}
              athanor={@athanor}
              provenance={@provenance}
            />
          </div>
        </section>
      </div>

      <%!-- Folded at the foot of the page: the soul's prompt, whose editor
            the roster holds, and the shipped files. --%>
      <details
        id="aqua-advanced"
        phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}
        class="rounded-lg border border-border-default bg-surface-raised"
      >
        <summary class="cursor-pointer px-4 py-3 text-note font-medium text-text-primary">
          Advanced
        </summary>
        <div class="space-y-4 border-t border-border-default px-4 py-3">
          <button
            :if={@agents_read && @agents_read.soul}
            type="button"
            phx-click="editor_edit_prompt"
            phx-target="#aqua-agents"
            phx-value-name={@agents_read.soul}
            class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
          >
            Edit prompt
          </button>
          <div id="aqua-prompt-said"><PrismWeb.AquaLive.Section.notice said={@prompt_said} /></div>

          <.live_component
            module={RestoreComponent}
            id="aqua-restore-section"
            context={@context}
            loaded={not @loading}
          />
        </div>
      </details>

      <.live_component
        module={SetUpComponent}
        id="set-up"
        context={@context}
        program={@set_up_program}
        start={@set_up_start}
        facts={@set_up_facts}
        row_shown={(@set_up_program && @row_room[@set_up_program.name]) || []}
        terminal={@terminal}
        keys={PrismWeb.Focus.path(@athanor_route, "/aqua#aqua-keys")}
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

  # How Tool Permissions stands while it is folded, in one line: the tools
  # mode of Aqua's file as the roster read it.
  defp permissions_stand(%{aqua: %{"tools_mode" => "manual"}}),
    do: "Manual: Aqua asks first."

  defp permissions_stand(%{aqua: %{}}),
    do: "Automatic: Aqua uses what is switched on without asking."

  defp permissions_stand(_unread), do: "What Aqua and its crew may use."

  attr :id, :string, required: true
  attr :n, :integer, required: true
  attr :title, :string, required: true
  attr :explain, :any, default: nil
  attr :done, :boolean, default: false
  attr :waits, :boolean, default: false
  slot :inner_block

  # One step of the set-up: its number and name, at most one line under
  # them, and what it holds once it is its turn. A step that waits on the
  # one before is named and holds nothing.
  defp step(assigns) do
    ~H"""
    <li
      id={@id}
      data-step={
        cond do
          @waits -> "waits"
          @done -> "done"
          true -> "open"
        end
      }
      class="rounded-lg border border-border-default bg-surface-raised p-5"
    >
      <div class="flex items-baseline gap-3">
        <span
          aria-hidden="true"
          class="flex h-6 w-6 shrink-0 items-center justify-center self-center rounded-full bg-surface-overlay text-label font-semibold text-text-secondary"
        >
          {@n}
        </span>
        <div class="min-w-0">
          <h3 class={[
            "text-heading font-semibold",
            if(@waits, do: "text-text-muted", else: "text-text-primary")
          ]}>
            <span class="sr-only">Step {@n}: </span>{@title}
          </h3>
          <p :if={@explain} data-explain class="mt-1 max-w-prose-line text-note text-text-secondary">
            {@explain}
          </p>
        </div>
      </div>
      <div :if={not @waits and @inner_block != []} class="mt-4">
        {render_slot(@inner_block)}
      </div>
    </li>
    """
  end

  attr :names, :string, required: true
  attr :checking, :list, default: []
  attr :open, :boolean, required: true
  attr :always, :boolean, default: false

  # What is connected, in one line, with the opener of the list of
  # programs and keys. In the first step it stands once something there can
  # be chosen, the list standing open until then; once Aqua is set up it
  # stands `always`, so the list has its opener whatever is connected, and
  # with nothing to name it says what is being checked. On a phone the
  # opener stands on a line of its own under the words, whatever they say.
  defp connected_line(assigns) do
    ~H"""
    <div
      :if={@always or @names}
      data-test="connected"
      class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2"
    >
      <p :if={@names} class="min-w-0 basis-full text-read text-text-secondary sm:basis-auto">
        <b class="font-semibold text-text-primary">{@names}</b> connected
      </p>
      <p :if={!@names} class="min-w-0 basis-full text-read text-text-secondary sm:basis-auto">
        {if @checking == [],
          do: "Nothing here is ready to run on right now.",
          else: checking_words(@checking)}
      </p>
      <.button
        variant="ghost"
        size="sm"
        phx-click="connect_more"
        aria-expanded={to_string(@open)}
        data-test="connect-more"
      >
        {cond do
          @open -> "Close"
          !@names -> "Show programs and keys"
          true -> "Connect another"
        end}
      </.button>
    </div>
    """
  end

  # What is connected, by name, nil for nothing: what step 2 offers, and
  # with a ready Aqua what it runs on.
  defp connected_names(brains, aqua_on) do
    names = Enum.map(brains, &if(&1.kind == :key, do: &1.title <> " key", else: &1.title))

    case Enum.uniq(List.wrap(aqua_on || nil) ++ names) do
      [] -> nil
      names -> listed_names(names)
    end
  end

  defp listed_names([one]), do: one

  defp listed_names(many),
    do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  # The programs whose list this page is asking for.
  defp listing_asked(listings), do: for({name, :asking} <- listings, do: name)

  # The program `chosen` names, while it is being checked or asked.
  defp program_asked(%{value: "program:" <> name}, asked), do: if(name in asked, do: name)
  defp program_asked(_key, _asked), do: nil

  defp checking_words([one]), do: AgentsComponent.program_title(one) <> " is being checked."

  defp checking_words(many),
    do: listed_names(Enum.map(many, &AgentsComponent.program_title/1)) <> " are being checked."

  # What this page's own asks heard of each program beyond what is known of
  # it: why no list came, or why a check was refused.
  defp heard(assigns) do
    for {name, {:error, sentence}} <- Map.merge(assigns.listings, assigns.said),
        into: %{},
        do: {name, sentence}
  end

  # The program or key Aqua runs on, as the line names one.
  defp aqua_on(%{holder: %{"program" => program}}) when is_binary(program) and program != "",
    do: AgentsComponent.program_title(program)

  defp aqua_on(%{holder: %{"brain_ref" => ref}}) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name}} -> name <> " key"
      _unread -> nil
    end
  end

  defp aqua_on(_none), do: nil

  # The programs whose status this page asks, out or waiting, each a press's
  # or the load's; those that wait while a terminal holds the asks up are not
  # being asked.
  defp asks(%{out: out, waiting: waiting, terminal: terminal}) do
    waiting = if match?(%{ended: nil}, terminal), do: [], else: waiting
    for {:ask, name, by} <- waiting ++ List.wrap(out && out.doing), into: %{}, do: {name, by}
  end

  # What Set up reads of its program from this page (`SetUpComponent.facts/3`):
  # its row as the page read it, what is known of it and why its terminal did
  # not open. A sign-in closed as it opened is asked
  # of once it has ended.
  defp set_up_facts(assigns, name, known) do
    row = Enum.find_value(assigns.programs || [], &(&1.name == name && &1.state))

    known =
      if match?(%{doing: {:terminal, ^name, {:unwanted, :sign_in}}}, assigns.out),
        do: %{(known[name] || Aqua.nothing_known()) | asking: true},
        else: known[name]

    SetUpComponent.facts(row, known, assigns.terminal_refused)
  end
end
