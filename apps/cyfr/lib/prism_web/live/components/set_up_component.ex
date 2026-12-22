# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SetUpComponent do
  @moduledoc """
  Set up: a window over its page that takes one program CYFR ships a
  driver for (`Opus.Programs.Definition.brains/0`) through three steps,
  install, sign in and check, each through the gate's `programs`
  operations on the person's external plane: `upgrade` installs the
  program, or updates one already there (`Opus.Brain.update/3`);
  `sign_in` opens the program's own login on a terminal, a session of its
  own that Close ends, and the step goes on once the page's ask of the
  program, after that end, reads it signed in; `test` sends the program one
  short message (`Opus.Brain.check/3`), at a press of Check and nothing else. Each call reads the row as it stands first and
  names it by its id and epoch, and runs off the page's process
  (`start_async/3`).

  The page that shows it holds which program is open and what it knows
  of it (`facts/3`: whether its row stands, how its program stands, its
  version and its account as its last status answered them, its last check) and does what is the page's own, each on a
  message from the window: making the program's row, which the person
  confirms in the page's system layer (`{:set_up, :create, name}`, which
  the page answers with `create/2`); opening the
  program's own terminal, or one on its sign-in (`{:set_up, :terminal,
  name, :own | :sign_in}`), drawn here from the page's `terminal`, and
  giving it up (`{:set_up, :detach}`), after which the page asks the
  program how it stands, a sign-in's once it ended; asking it so
  (`status/2`), at a press of the window's Refresh (`{:set_up, :ask,
  name}`) and once an install moved it (`{:set_up, :moved, name}`); reading
  again what a step that answered left known (`{:set_up, :learnt, name}`);
  and closing (`{:set_up, :close}`). An install is the program's
  own and runs on when the window closes (`Opus.Brain.update/3`), so every
  page knows of it; the page is told why one was refused while the window
  is not on it, `{:set_up, :install_refused, name, sentence}`. Closing early decides
  nothing else: the page's row shows the next step as its button
  (`row_button/1`), and its state in the words every page gives it
  (`state_words/2`). "Use an API key instead" goes to `keys`, the address of
  the key rows on Aqua's page.

  A sign-in is the program's and the person's: the window draws its terminal
  and reads nothing of it, names no page and takes no code.
  """

  use PrismWeb, :live_component

  alias Phoenix.LiveView.JS
  alias PrismWeb.TerminalComponent

  # A step's state: nil before it ran, `:running`, `{:done, detail}` or
  # `{:refused, sentence}`. An install and a check are the program's
  # (`Opus.Brain`), so whether one runs and how it ended are read from what
  # the page knows of it (`facts`): this window holds only that it was
  # pressed (`{:pressed, ref}`), until the owner is seen to hold it, its call
  # ends or the bound of its answer passes (`Opus.check_bound_ms/0`), and the refusal its
  # call answered, words the owner does not keep (a check's with the outcome
  # known when it came). An install also stands `:asked` while its row
  # waits on the person's confirmation.
  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:program, nil)
     |> assign(:facts, %{})
     |> assign(:terminal, nil)
     |> fresh()}
  end

  defp fresh(socket) do
    socket
    # `:steps`, `:sign_in`, the terminal of its sign-in, or `:own`, the
    # program's own terminal.
    |> assign(:shown, :steps)
    |> assign(:install, nil)
    # When this window's own install was refused, to say the newer of its
    # refusal and the owner's word of a later install's failure.
    |> assign(:install_refused_at, nil)
    |> assign(:check, nil)
    # What step 1 showed since the window opened (`remember/1`).
    |> assign(:stood, [])
  end

  @impl true
  # The page made the row the window asked for: the install goes on, of it.
  def update(%{created: name, shown: shown}, %{assigns: %{program: %{name: name}}} = socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, install(&1, shown)})
    {:ok, socket}
  end

  def update(%{created: _other}, socket), do: {:ok, socket}

  def update(%{refused: {:install, sentence}}, socket),
    do:
      {:ok, assign(socket, install: {:refused, sentence}, install_refused_at: DateTime.utc_now())}

  # The row's add waits on the person's confirmation: Install pressed
  # again draws its card again, put away or not, or asks afresh once it
  # ran out (`PrismWeb.SystemLayer.call/5`).
  def update(%{asked: name}, %{assigns: %{program: %{name: name}}} = socket),
    do: {:ok, assign(socket, :install, :asked)}

  def update(%{asked: _other}, socket), do: {:ok, socket}

  # A press's bound passed: what it asked is read from the owner alone.
  def update(%{looked: ref}, socket) do
    socket =
      Enum.reduce([:install, :check], socket, fn step, socket ->
        if socket.assigns[step] == {:pressed, ref}, do: assign(socket, step, nil), else: socket
      end)

    {:ok, socket}
  end

  # Another program, or none: what the last one was doing goes with it, but
  # for an install, which runs on and is drawn again where its program is. The
  # row's Sign in opens the window on its sign-in, started, its Check on its
  # check, and its Install or Update on that.
  def update(%{program: program} = assigns, socket) do
    opened? = name(program) != name(socket.assigns.program)
    socket = if opened?, do: socket |> cancel_async(:check) |> fresh(), else: socket
    before = socket.assigns.terminal
    socket = socket |> assign(Map.delete(assigns, :start)) |> held()
    socket = returned(socket, before)

    if program != nil and opened? and assigns[:start] != nil do
      {:noreply, socket} =
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, started(&1, assigns.start)})

      {:ok, remember(socket)}
    else
      {:ok, remember(socket)}
    end
  end

  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> held() |> remember()}

  # The window goes back to its steps once the login it shows has ended and
  # the program reads signed in, or it ended well and the program cannot
  # tell, and once the terminal it showed is shown no more: the person put an
  # ended one's screen away, or a sign-in was ended elsewhere. One they closed
  # here left its terminal then.
  defp returned(%{assigns: %{shown: :steps}} = socket, _before), do: socket

  defp returned(%{assigns: %{shown: shown, terminal: terminal, facts: facts}} = socket, before) do
    sign_in? = shown == :sign_in
    over? = match?(%{panel: "set-up", sign_in: true, ended: ended} when ended != nil, terminal)

    cond do
      sign_in? and over? and facts[:asking] != true and
          (said_signed_in?(facts) or sign_in_finished(facts) != nil) ->
        send(self(), {:set_up, :detach})
        assign(socket, :shown, :steps)

      terminal == nil and match?(%{panel: "set-up", sign_in: ^sign_in?, closing: nil}, before) ->
        assign(socket, :shown, :steps)

      true ->
        socket
    end
  end

  # A press the owner is seen to hold is the owner's from then.
  defp held(%{assigns: %{facts: facts}} = socket) do
    socket
    |> then(&if(facts[:installing], do: unpress(&1, :install), else: &1))
    |> then(&if(facts[:checking], do: unpress(&1, :check), else: &1))
  end

  defp unpress(socket, step) do
    if match?({:pressed, _ref}, socket.assigns[step]), do: assign(socket, step, nil), else: socket
  end

  defp pressed(socket, step) do
    ref = make_ref()
    send_update_after(__MODULE__, [id: socket.assigns.id, looked: ref], Opus.check_bound_ms())
    assign(socket, step, {:pressed, ref})
  end

  defp name(%{name: name}), do: name
  defp name(_none), do: nil

  @doc """
  The program of a row by its title, and by the row's name beside it where
  the person named the row otherwise than CYFR does.
  """
  @spec named(%{:name => String.t(), :title => String.t(), optional(any()) => any()}) ::
          String.t()
  def named(%{name: name, title: title}) do
    if Opus.Programs.Definition.brain(name), do: title, else: "#{title} (#{name})"
  end

  @impl true
  # Install, Sign in and its own terminal act on the row their button was drawn
  # for, though the window has been drawn again since (`drawn_row/1`).
  def handle_event("install", params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      cond do
        view(socket.assigns).install_off? ->
          {:noreply, socket}

        socket.assigns.facts[:row] == :program_missing ->
          send(self(), {:set_up, :create, socket.assigns.program.name})
          {:noreply, pressed(socket, :install)}

        true ->
          {:noreply, install(socket, drawn_row(params))}
      end
    end)
  end

  def handle_event("sign_in", params, socket) do
    CyfrWeb.ContextGuard.guard(
      socket,
      &{:noreply, terminal(&1, :sign_in, drawn_row(params))}
    )
  end

  def handle_event("check", params, socket) do
    shown = drawn_row(params)

    CyfrWeb.ContextGuard.guard(
      socket,
      &{:noreply, if(shown == nil or view(&1.assigns).checking?, do: &1, else: check(&1, shown))}
    )
  end

  # The program asked again how it stands, by the page: no message is sent.
  def handle_event("ask", _params, socket) do
    send(self(), {:set_up, :ask, socket.assigns.program.name})
    {:noreply, socket}
  end

  def handle_event("own_terminal", params, socket),
    do: {:noreply, terminal(socket, :own, drawn_row(params))}

  def handle_event("steps", _params, socket) do
    send(self(), {:set_up, :detach})
    {:noreply, assign(socket, :shown, :steps)}
  end

  def handle_event("close", _params, socket) do
    send(self(), {:set_up, :close})
    {:noreply, socket |> cancel_async(:check) |> fresh()}
  end

  # ————— the steps —————

  # The press is of the row the window was drawn for (`facts/3`), of the one
  # the pressed row was (`start/1`), or of the one just made: another by then
  # is refused.
  defp install(socket, shown) do
    %{context: ctx, program: %{name: name}, facts: facts} = socket.assigns
    args = shown_args(name, shown || facts[:shown])
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> pressed(:install)
    |> start_async({:install, {name, tag}}, fn ->
      {tag,
       with {:ok, args} <- args do
         PrismWeb.Ops.run_to_end(ctx.instance, fn ->
           PrismWeb.Ops.call_tool(ctx, "programs.upgrade", args)
         end)
       end}
    end)
  end

  # The step the pressed row started the window on (`start/1`), or the
  # sign-in that runs and is shown already (`shown_again/2`).
  defp started(socket, :signing_in), do: assign(socket, :shown, :sign_in)
  defp started(socket, {:sign_in, row}), do: terminal(socket, :sign_in, row)
  defp started(socket, {:check, row}), do: check(socket, row || socket.assigns.facts[:shown])
  defp started(socket, {step, row}) when step in [:install, :update], do: install(socket, row)

  defp terminal(socket, what, row) do
    %{program: %{name: name}, facts: facts} = socket.assigns
    send(self(), {:set_up, :terminal, name, what, row || facts[:shown]})
    assign(socket, :shown, what)
  end

  defp check(socket, shown) do
    %{context: ctx, program: %{name: name}} = socket.assigns
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> pressed(:check)
    |> start_async(:check, fn -> {tag, checked_on(ctx, name, shown)} end)
  end

  @doc """
  The one check either page asks of the program of the row named `name`, the
  one the press was drawn for (`shown`, its id and epoch) and none made since
  under its name: a message, on the model of the crew member `member` pressed, or of
  whoever the program works for (`Aqua.selected_model/3`), off the page's process.
  """
  @spec checked_on(
          Sanctum.Context.t(),
          String.t(),
          {String.t(), pos_integer()} | nil,
          String.t() | nil
        ) :: {:ok, map()} | {:error, term()}
  def checked_on(ctx, name, shown, member \\ nil) do
    with {:ok, args} <- shown_args(name, shown) do
      model = Aqua.selected_model(ctx, name, member)
      args = if model in [nil, ""], do: args, else: Map.put(args, "model", model)
      PrismWeb.Ops.call_tool(ctx, "programs.test", args)
    end
  end

  @doc """
  How the program of the row named `name` stands, asked of it now
  (`programs.status`): the one ask either page makes of it, off the page's
  process. What it answered, or that it did not, is known of the program
  (`Aqua.known_program/2`), which is what each page reads.
  """
  @spec status(Sanctum.Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def status(ctx, name) do
    with {:ok, %{programs: programs}} <- PrismWeb.Ops.call_tool(ctx, "programs.list", %{}),
         row = Enum.find(programs, &(&1[:name] == name)),
         {:ok, args} <- shown_args(name, row && {row.id, row.epoch}),
         do: PrismWeb.Ops.call_tool(ctx, "programs.status", args)
  end

  @doc """
  Whether somebody runs on a model of the program named `name` whose name is
  not known, its list never read: each page asks for that list once the
  program said it can be used, so a model is called by its name on every
  visit and not by its id on the first.
  """
  @spec unnamed?(Sanctum.Context.t(), String.t()) :: boolean()
  def unnamed?(ctx, name) do
    known = Aqua.known_program(ctx, %{"program" => name})

    match?(%{listing: nil, program: :available}, known) and known.account != :signed_out and
      Aqua.model_named?(ctx, name)
  end

  # The program's row by the id and epoch a step names it with; one that does
  # not stand is said as a step's refusal.
  defp shown_args(name, {id, epoch}), do: {:ok, %{"name" => name, "id" => id, "epoch" => epoch}}

  defp shown_args(name, nil) do
    title = with %{title: title} <- Opus.Programs.Definition.brain(name), do: title
    {:error, {:conflict, "#{title || name} is not installed yet. Install it first."}}
  end

  # Each answer is taken in the focus its step was started in, or dropped.
  # A call's end ends its press whichever way, the answer dropped or not:
  # how it ended is the owner's to say.
  @impl true
  def handle_async({:install, {name, _tag}}, {:ok, {tag, result}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        unpress_of(socket, name, :install),
        tag,
        &{:noreply, installed(&1, name, result)}
      )

  def handle_async({:install, {name, tag}}, {:exit, _reason}, socket),
    do: CyfrWeb.ContextGuard.deliver(unpress_of(socket, name, :install), tag, &{:noreply, &1})

  def handle_async(:check, {:ok, {tag, result}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        unpress(socket, :check),
        tag,
        &{:noreply, answered(&1, result)}
      )

  # A check's call cancelled answered nothing: its window closed. A press
  # otherwise lost ends at its bound (`pressed/2`).
  def handle_async(_step, {:exit, _reason}, socket), do: {:noreply, socket}

  defp unpress_of(%{assigns: %{program: %{name: name}}} = socket, name, step),
    do: unpress(socket, step)

  defp unpress_of(socket, _name, _step), do: socket

  # An install's end is the window's while it shows that program, and the
  # page's row's either way.
  defp installed(%{assigns: %{program: %{name: name}}} = socket, name, result) do
    case result do
      {:ok, did} ->
        moved(name)
        words = did_words(socket.assigns.context, did)
        send(self(), {:set_up, :did, name, words})
        assign(socket, :install, {:done, words})

      {:error, reason} ->
        assign(socket,
          install: {:refused, error_message(reason)},
          install_refused_at: DateTime.utc_now()
        )
    end
  end

  defp installed(socket, name, {:ok, did}) do
    moved(name)
    send(self(), {:set_up, :did, name, did_words(socket.assigns.context, did)})
    socket
  end

  defp installed(socket, name, {:error, reason}) do
    send(self(), {:set_up, :install_refused, name, error_message(reason)})
    socket
  end

  # How a check ended is known of its program: the page reads it again.
  defp answered(socket, {:ok, %{status: "ready"}}) do
    learnt(socket.assigns.program.name)
    socket
  end

  # Its words stand until the owner knows of a later outcome.
  defp answered(socket, {:error, reason}) do
    learnt(socket.assigns.program.name)
    known = get_in(socket.assigns.facts, [:checked, :at])
    assign(socket, :check, {:refused, error_message(reason), known})
  end

  defp moved(name), do: send(self(), {:set_up, :moved, name})
  defp learnt(name), do: send(self(), {:set_up, :learnt, name})

  # ————— what each step reads —————

  # The install is done once the program is there and can be run, as its last
  # status or its update left it.
  defp installed?(%{installing?: true}), do: false
  defp installed?(%{facts: facts}), do: facts[:installed] == true

  defp install_said(%{install: {:refused, sentence}, install_refused_at: at, facts: facts}) do
    case facts[:install_failed_at] do
      %DateTime{} = failed when is_struct(at, DateTime) ->
        if DateTime.compare(failed, at) == :gt, do: facts[:install_failed], else: sentence

      _none ->
        sentence
    end
  end

  defp install_said(%{facts: facts}), do: facts[:install_failed]

  @blocked "Reset its folder on the Programs page, then install it again."

  # The accounts a turn may be sent on, as far as the program says.
  @runs [:signed_in, :key, :not_needed]

  defp said_signed_in?(facts),
    do: facts[:account] in @runs and not match?({:ask, _reason}, failure(facts))

  # When the own sign-in of a program that cannot tell its account last ended
  # well, while its status answers.
  defp sign_in_finished(%{account: :unknown} = facts),
    do: if(not match?({:ask, _reason}, failure(facts)), do: facts[:sign_in_finished])

  defp sign_in_finished(_said_or_unasked), do: nil

  # A press's refusal is said as such until a later check, but for the
  # check's own words, which are known and said as the row says them. A row
  # made since under the name has none known, and the refusal stands.
  defp checked(%{check: {:refused, sentence, at}, facts: facts} = assigns) do
    case facts[:checked] do
      nil -> {:refused, sentence}
      %{at: ^at, reason: reason} when reason != sentence -> {:refused, sentence}
      _known_so_or_later -> checked(%{assigns | check: nil})
    end
  end

  defp checked(%{facts: %{checked: %{at: at, ready: true}}}), do: {:ready, at}

  defp checked(%{facts: %{checked: %{at: _at}} = facts}), do: {:answered_not, check_line(facts)}

  defp checked(_unchecked), do: nil

  # How the window's last check ended, said under its button; nothing while
  # a check is out.
  defp said_now(%{checking?: false, checked: {:refused, sentence}}), do: sentence
  defp said_now(%{checking?: false, checked: {:answered_not, line}}), do: line
  defp said_now(_out_or_answered), do: nil

  # When the window's last check was answered; nothing while a check is out.
  defp answered(%{checking?: false, checked: {:ready, at}}), do: at
  defp answered(_out_or_unanswered), do: nil

  # ————— a known program, on each page that lists it —————

  @doc """
  What the window reads of a program (`facts`), from how its row stands
  (`row`: `:ready`, `:program_missing`, or why it does not stand), what the
  page knows of it (`known`, `Aqua.known_program/2`'s, `asking` while this
  page waits on its status) and why its terminal did not open. It is
  installed once a status found it there, or an install named its version;
  nothing known says neither.
  """
  @spec facts(atom() | nil, map() | nil, String.t() | nil) :: map()
  def facts(row, known, terminal_refused) do
    known = known || Aqua.nothing_known()

    Map.merge(known, %{
      row: row,
      install_failed: install_failed(known),
      install_failed_at: install_failed(known) && known.install.at,
      installed:
        row == :ready and not known.installing and known.install == nil and
          (known.program in [:available, :unknown] or
             (known.program == nil and known.version != nil)),
      terminal_refused: terminal_refused
    })
  end

  @doc """
  How the row of `program` (a brain of `Opus.Programs.Definition.brains/0`
  with its row's `state`) stands, by what the page knows of each program
  (`known`, by name, each as `facts/3` takes it): what runs of it now, a
  failed install, what its last status said, or `not_checked` where none
  has; and a row that does not stand, why.
  """
  @spec state(map(), map()) :: String.t()
  def state(%{state: :ready, name: name}, known) do
    case known[name] || Aqua.nothing_known() do
      %{installing: true} -> "installing"
      %{checking: true} -> "checking"
      %{asking: true} -> "checking"
      %{install: %{}} -> "install_failed"
      %{program: :missing} -> "not_installed"
      %{program: :blocked} -> "blocked"
      %{program: :outdated} -> "outdated"
      %{program: :unknown} -> "unread_version"
      %{account: nil} -> "not_checked"
      %{account: account} -> to_string(account)
    end
  end

  def state(%{state: state}, _known), do: to_string(state)

  # A status that did not answer, which Refresh asks again for nothing.
  @no_answer "No answer"

  # The states a failure is said in place of (`failure/1`).
  @failing ~w(not_checked signed_in key signed_out not_needed unknown)

  @doc """
  A program row's state in the words every page gives it, nil for a row
  that stands as none of these (turned off, unfit, unread): Ready only
  once the program said signed in, its plan a label; Cannot tell where it has
  no way to say, or when its own sign-in last ended well, a sentence with its
  time (`PrismWeb.CoreComponents.timed/1` draws either); and one whose last
  status did not answer says No answer instead. A check that failed is no word
  of the account: it is said under the row, with its time (`trouble/1`).
  """
  @spec state_words(map(), map()) :: String.t() | {String.t(), DateTime.t(), String.t()} | nil
  def state_words(program, known) do
    known_of = known[program.name]

    case {state(program, known), failure(known_of)} do
      {state, {:ask, _reason}} when state in @failing -> @no_answer
      {"signed_in", _any} -> labelled("Ready", known_of.plan)
      {"key", _any} -> labelled("Key configured", Enum.join(known_of.connections, ", "))
      {"signed_out", _any} -> "Needs sign-in"
      {"not_needed", _any} -> "No sign-in needed"
      {"unknown", _any} when program.sign_in == :optional -> "No sign-in needed"
      {"unknown", _any} -> cannot_tell(known_of)
      {"checking", _any} -> "Checking…"
      {"installing", _any} -> "Installing…"
      {"install_failed", _any} -> "Install failed"
      {"not_checked", _any} -> "Not checked"
      {"blocked", _any} -> "Cannot run"
      {"outdated", _any} -> "Needs an update"
      {"unread_version", _any} -> "Cannot tell its version"
      {state, _any} when state in ["program_missing", "not_installed"] -> "Not installed"
      _other -> nil
    end
  end

  defp cannot_tell(known) do
    case sign_in_finished(known) do
      nil -> "Cannot tell"
      at -> {"Sign-in finished at ", at, ""}
    end
  end

  defp labelled(word, label) when label in [nil, ""], do: word
  defp labelled(word, label), do: word <> " · " <> label

  @doc "The colour of a program row's state (`state_words/2`)."
  @spec state_class(map(), map()) :: String.t()
  def state_class(program, known) do
    case {state(program, known), failure(known[program.name])} do
      {state, {:ask, _reason}} when state in @failing ->
        "text-status-warning"

      {state, _any} when state in ["signed_in", "key"] ->
        "text-status-success"

      {state, _any}
      when state in ~w(signed_out install_failed blocked outdated program_disabled) or
             state in ~w(program_unfit model_unavailable) ->
        "text-status-warning"

      _other ->
        "text-text-secondary"
    end
  end

  @doc """
  What a program last did not answer, by what is known of it: `{:ask,
  reason}` its status, which a press asks again and spends nothing, else
  `{:check, reason}` its last check, a message; `reason` nil where no
  answer came. Nil while it is asked again, checked or installed, of one not
  there, of one known signed out, which its account says, and of a check made
  before the account may last have changed (`t:Opus.Brain.known/0`, `old`).
  """
  @spec failure(map() | nil) :: {:ask | :check, String.t() | nil} | nil
  def failure(nil), do: nil

  def failure(%{asking: asking, checking: checking, installing: installing, install: install})
      when asking or checking or installing or install != nil,
      do: nil

  def failure(%{unanswered: %{reason: reason}}), do: {:ask, reason}

  def failure(%{program: program, account: account})
      when program in [:missing, :blocked, :outdated, :unknown] or account == :signed_out,
      do: nil

  def failure(%{checked: %{ready: false, reason: reason}} = known),
    do: if(:checked not in (known[:old] || []), do: {:check, reason})

  def failure(_answered), do: nil

  # When a program's last check failed, for its row to say with the check's
  # words under it (`trouble/1`), whatever its account is since; nil where the
  # row says anything else there.
  defp check_failed_at(%{checked: %{ready: false, at: at}} = known) do
    said? =
      known.asking or known.checking or known.installing or known.install != nil or
        known.unanswered != nil or known.program in [:missing, :blocked, :outdated, :unknown]

    if not said?, do: at
  end

  defp check_failed_at(_none_or_ready), do: nil

  @doc """
  Why a program last did not answer (`failure/1`), in the words every page
  gives it: its own, else that no answer came.
  """
  @spec why({:ask | :check, String.t() | nil}) :: String.t()
  def why({_what, reason}), do: reason || "It gave no answer."

  @doc """
  Why a program's last install failed, in the driver's sentence, nil while
  nothing says it failed.
  """
  @spec install_failed(map() | nil) :: String.t() | nil
  def install_failed(%{installing: true}), do: nil
  def install_failed(%{install: %{reason: reason}}), do: reason
  def install_failed(_known), do: nil

  @doc """
  What a program's row says under it, on each page: why its last install
  failed, why it last did not answer (`failure/1`), what its last check failed
  with, and when, or what one that is there and cannot be run, or that CYFR
  cannot update, needs; nil for any other. `said_words/1` draws it.
  """
  @spec trouble(map() | nil) :: line() | nil
  def trouble(known) do
    cond do
      failed = install_failed(known) -> failed
      match?({:ask, _reason}, failure(known)) -> why(failure(known))
      check_failed_at(known) -> check_line(known)
      match?(%{program: :blocked, installing: false, asking: false}, known) -> @blocked
      match?(%{installing: false, asking: false}, known) -> own_command(known)
      true -> nil
    end
  end

  # What a failed check said, when, and of which model: one read later is
  # never taken for the model chosen since.
  defp check_line(%{checked: %{reason: reason, at: at}} = known),
    do: {why({:check, reason}), at, checked_model(known)}

  # The model a program's last check asked, by the name its list gives it,
  # and its default by that name too where the list says which it is.
  defp checked_model(%{checked: checked, listing: listing}) do
    asked = checked[:model]
    id = if asked in [nil, ""], do: listing[:default], else: asked
    named = Enum.find(listing[:models] || [], &(&1.id == id))

    cond do
      named != nil -> named.name
      asked in [nil, ""] -> "Default model"
      true -> asked
    end
  end

  # A program CYFR runs with more of its vendor's needs an update for want of
  # either, and the version it names may be current.
  defp beside(%{shipped: %{title: title, beside: beside}}) when is_binary(beside),
    do: "CYFR needs #{title}'s #{beside} too. Update fetches both."

  defp beside(_alone), do: nil

  # A program that needs an update and is offered none runs by a command of
  # the person's own, which CYFR updates nothing of: what to change.
  defp own_command(%{program: :outdated, shipped: %{command: command}} = known) do
    if not offers?(known, :update),
      do: "In Programs, change the command to #{command}, then choose Update."
  end

  defp own_command(_known), do: nil

  @doc """
  What a program's row showed since the page opened that it does not show
  `now`, kept for its room alone, so the row never grows shorter while a
  person is on the page: unseen, never read aloud, and decided on by
  nothing. `shown` is everything the row showed, which the page remembers.
  """
  @spec room_of([line()], line() | nil) :: [line()]
  def room_of(shown, now), do: Enum.reject(shown, &(words(&1) == words(now)))

  defp words({sentence, _failed_at, _model}), do: sentence
  defp words(sentence), do: sentence

  @typedoc """
  What is said of a program: a sentence, or one a failed check gave, when it
  failed and the model it asked.
  """
  @type line :: String.t() | {String.t(), DateTime.t(), String.t()}

  @doc "Why a program Aqua and crew cannot run on is offered to neither, or nil."
  @spec terminal_only(map() | nil) :: String.t() | nil
  def terminal_only(%{works?: false, title: title}),
    do: "#{title} is available only in its own terminal on the Programs page."

  def terminal_only(_runs_or_unshipped), do: nil

  @doc """
  Said wherever a program is chosen for Aqua or a crew member: each one CYFR
  ships that is not among the choices, and where it is instead.
  """
  def not_offered(assigns) do
    ~H"""
    <div
      :for={
        said <-
          Opus.Programs.Definition.brains() |> Enum.map(&terminal_only/1) |> Enum.reject(&is_nil/1)
      }
      class="py-2 text-note text-text-secondary"
      data-test="not-offered"
    >
      {said}
    </div>
    """
  end

  @doc "What a program asks of a person before it answers, on its row."
  @spec need(map()) :: String.t()
  def need(%{sign_in: :optional}), do: "free models, no sign-in needed"
  def need(_program), do: "your own plan"

  @doc "The version a program last named, as its row shows it, or nil."
  @spec version_words(map() | nil) :: String.t() | nil
  def version_words(%{version: version}) when is_binary(version), do: "Version " <> version
  def version_words(_unread), do: nil

  attr :program, :map, required: true
  attr :known, :map, required: true
  attr :disabled, :boolean, default: false
  slot :terminal

  @doc """
  A program row's buttons: its next step as its last status offers it
  (`next_step/2`), and beside it the free way in, Sign in, of any program
  that is there and not known to be signed in or to need none, whatever a
  check of it said. Where Sign in would stand first with nothing offered before
  it, the page's own way to the program's `terminal` does, drawn as the next
  step (its argument, a button's variant). Set up, Install, Update, Sign in and Check open the window through
  the page's `set_up` event, each but the first on that step started, of the
  row this one was drawn for (`start/1`). Check alone sends the program a
  message, one, and stands where nothing else is left to do. Refresh, of one
  that did not say how it stands, asks it (`ask_program`) and spends nothing.
  A program that cannot be run has none: its row says what to do.
  `disabled` while the page works; while it is asked or checked, the row
  keeps the button it stood with, disabled.
  """
  def row_button(assigns) do
    %{program: program, known: known} = assigns
    checking? = state(program, known) == "checking"

    # While it is asked, the row keeps the button it stood with, disabled,
    # so the row keeps its height until the answer comes.
    shown =
      if checking?,
        do: Map.update!(known, program.name, &%{&1 | checking: false, asking: false}),
        else: known

    assigns =
      assigns
      |> assign(:row, known[program.name] && known[program.name][:shown])
      |> assign(:next, next_step(program, shown))
      |> assign(:state, state(program, shown))
      |> assign(:disabled, assigns.disabled or checking?)
      |> then(&assign(&1, :sign_in?, &1.next != :sign_in and may_sign_in?(program, shown)))
      |> then(&assign(&1, :terminal_next?, &1.sign_in? and &1.next == nil))

    ~H"""
    <button
      :if={@next}
      type="button"
      phx-click={if @next == :ask, do: "ask_program", else: "set_up"}
      phx-value-program={@program.name}
      phx-value-start={if @next not in [:set_up, :ask], do: @next}
      phx-value-id={@row && elem(@row, 0)}
      phx-value-epoch={@row && elem(@row, 1)}
      disabled={@disabled}
      data-test={@next |> to_string() |> String.replace("_", "-")}
      class={button_class("secondary", "sm")}
    >
      {next_words(@next, @state)}
    </button>
    {if @terminal_next?, do: render_slot(@terminal, "secondary")}
    <button
      :if={@sign_in?}
      type="button"
      phx-click="set_up"
      phx-value-program={@program.name}
      phx-value-start="sign_in"
      phx-value-id={@row && elem(@row, 0)}
      phx-value-epoch={@row && elem(@row, 1)}
      disabled={@disabled}
      data-test="sign-in"
      class={button_class("ghost", "sm")}
    >
      {next_words(:sign_in, @state)}
    </button>
    {if not @terminal_next?, do: render_slot(@terminal, "ghost")}
    """
  end

  # A program that is there and whose account is not known to do.
  defp may_sign_in?(program, known) do
    state(program, known) in ~w(key signed_out unknown not_checked) and
      match?(%{program: :available}, known[program.name])
  end

  # The one decision of what a program's next step is, which its row on each
  # page and the window's steps read: only what its last status offers
  # (`offers?/2`), or Refresh where none said.
  defp next_step(program, known) do
    known_of = known[program.name]
    offered = fn step -> if offers?(known_of, step), do: step end
    finished? = sign_in_finished(known_of) != nil

    case {state(program, known), failure(known_of)} do
      {state, {what, _reason}} when state in @failing -> what
      {"program_missing", _any} -> :set_up
      {"install_failed", _any} -> :install
      {"not_installed", _any} -> offered.(:install)
      {"outdated", _any} -> offered.(:update)
      {state, _any} when state in ["not_checked", "unread_version"] -> :ask
      {"signed_out", _any} -> :sign_in
      {"unknown", _none} when program.sign_in != :optional and not finished? -> :sign_in
      {state, _none} when state in @failing -> offered.(:check)
      _none -> nil
    end
  end

  @doc """
  Whether the program's driver does `step` with it as it stood at its last
  status (`t:Opus.Brain.known/0`): nothing is offered before one answered.
  """
  @spec offers?(map() | nil, :install | :update | :check) :: boolean()
  def offers?(%{offers: offers}, step) when is_list(offers), do: step in offers
  def offers?(_unsaid, _step), do: false

  @doc """
  The step a press of a program's row starts the window on (`row_button/1`,
  its event's `params`) and the row it was drawn for, by its id and epoch, or
  nil for one that starts none.
  """
  @spec start(map()) ::
          {:install | :update | :sign_in | :check, {String.t(), pos_integer()} | nil} | nil
  def start(%{"start" => step} = params) when step in ~w(install update sign_in check),
    do: {String.to_existing_atom(step), drawn_row(params)}

  def start(_none), do: nil

  @doc "The row a press was drawn for, as its event's `params` name it, or nil."
  @spec drawn_row(map()) :: {String.t(), pos_integer()} | nil
  def drawn_row(%{"id" => id, "epoch" => epoch}) when is_binary(id) and is_binary(epoch) do
    with {epoch, ""} when epoch > 0 <- Integer.parse(epoch), do: {id, epoch}, else: (_ -> nil)
  end

  def drawn_row(_unnamed), do: nil

  @doc """
  What an update or an install did (`programs.upgrade`), in the words the
  window and the Programs page give it: the versions before and after, and
  whether it changed anything. One that left the version as it was says what
  else it fetched, where CYFR runs the program with more of its vendor's.
  """
  @spec did_words(Sanctum.Context.t(), map()) :: String.t()
  def did_words(ctx, %{change: change} = did) do
    case to_string(change) do
      "installed" -> "Installed #{did.after}"
      "unchanged" -> "Update complete. Version #{did.after}#{fetched_too(ctx, did.name)}."
      "changed" -> "Updated from #{did.before} to #{did.after}"
      "unknown" -> "It ended well, and names no version CYFR reads."
    end
  end

  defp fetched_too(ctx, name) do
    case Aqua.known_program(ctx, %{"program" => name}).shipped do
      %{beside: beside} when is_binary(beside) -> ", with its #{beside}"
      _alone -> ""
    end
  end

  defp next_words(:install, "install_failed"), do: "Install again"
  defp next_words(:install, _missing), do: "Install"
  defp next_words(:update, _state), do: "Update"
  defp next_words(:check, _state), do: "Check"
  defp next_words(:ask, _state), do: "Refresh"
  defp next_words(:set_up, _state), do: "Set up"
  defp next_words(:sign_in, _state), do: "Sign in"

  @doc """
  A terminal of the program `name`, opened as the page's person (off the
  page's process), at a size the frame corrects when it attaches: its `:own`
  (`programs.open`), the person's running one of the row when one runs, or
  its `:sign_in` (`programs.sign_in`), always one of its own. `shown` is the
  row's id and epoch as the pressed window was drawn (`facts/3`): another row
  of the name is refused.
  """
  @spec open_terminal(
          Sanctum.Context.t(),
          String.t(),
          :own | :sign_in,
          {String.t(), pos_integer()} | nil
        ) :: {:ok, map()} | {:error, term()}
  def open_terminal(ctx, name, what, shown) do
    with {:ok, args} <- shown_args(name, shown) do
      case what do
        :own ->
          PrismWeb.Ops.call_tool(ctx, "programs.open", Map.put(args, "reuse", true))

        :sign_in ->
          PrismWeb.Ops.call_tool(ctx, "programs.sign_in", args)
      end
    end
  end

  @doc """
  The page as `open_terminal/4` answered a terminal the person gave up as it
  opened: one it started is ended, and one that ran before runs on.
  """
  @spec unshown(Phoenix.LiveView.Socket.t(), {:ok, map()} | {:error, term()}) ::
          Phoenix.LiveView.Socket.t()
  def unshown(socket, {:ok, %{session: session, attached: false}}),
    do: TerminalComponent.close(socket, session)

  def unshown(socket, _attached_or_refused), do: socket

  @doc """
  Asked as a page mounts: one the browser mounts again because its
  connection dropped names the sign-in its window was showing
  (`assets/js/join_params.js`), and is told it (`{:set_up, :returned, session}`,
  answered with `shown_again/2`). A page that shows none names none.
  """
  @spec returning(Phoenix.LiveView.Socket.t()) :: :ok
  def returning(socket) do
    case get_connect_params(socket) do
      %{"_signing_in" => session} when is_binary(session) ->
        send(self(), {:set_up, :returned, session})

      _none ->
        :ok
    end

    :ok
  end

  @doc """
  The page that returned (`returning/1`), its window open again on the
  sign-in `session` it was showing: a sign-in outlives its page, and the
  person may be at the vendor's page for a code to write there. The browser's
  word only picks among the sign-ins its person has running here, each with
  the row it is of; any other session shows nothing.
  """
  @spec shown_again(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def shown_again(%{assigns: %{context: ctx, set_up: nil, terminal: nil}} = socket, session) do
    shown? = &(&1.session == session and &1[:sign_in] == true and &1[:opening] != true)

    with {:ok, running} <- Opus.Programs.running(ctx),
         %{name: name} <- Enum.find(running, shown?) do
      socket
      |> assign(set_up: name, set_up_start: :signing_in)
      |> TerminalComponent.show(shown_terminal(name, :sign_in, session))
    else
      _none_or_unread -> socket
    end
  end

  def shown_again(socket, _session), do: socket

  @doc "That terminal's `session` as the page shows it (`TerminalComponent.show/2`)."
  @spec shown_terminal(String.t(), :own | :sign_in, String.t()) :: map()
  def shown_terminal(name, what, session),
    do: %{session: session, name: name, panel: "set-up", back: nil, sign_in: what == :sign_in}

  @doc """
  The page as Set up's `terminal` ended: a sign-in's that was closed, here
  or elsewhere, is shown no more, and one that ended of itself stays to be
  read.
  """
  @spec terminal_left(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def terminal_left(socket, %{sign_in: true, ended: ended}) when ended in [:closed, :unanswered],
    do: TerminalComponent.detach(socket)

  def terminal_left(socket, _terminal), do: socket

  @doc """
  The page's half of the install: the row of the program brain `name`
  made from its definition, a brain's, in a kept folder, which the person
  confirms in the page's system layer (`PrismWeb.SystemLayer.call/4`
  under `{:set_up_create, name}`, made again by `create/4` from the
  page's `system_layer_repeat/4`). The window is told the row was
  `created`, and its install goes on, or that it was `asked` or
  `refused`. `{:made, socket}` once the row stands, else `{:not_made,
  socket}`.
  """
  @spec create(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:made | :not_made, Phoenix.LiveView.Socket.t()}
  def create(socket, name) do
    args = %{"name" => name, "config" => Opus.Programs.Definition.brain_config(name)}
    create(socket, {:set_up_create, name}, "programs.create", args)
  end

  @spec create(Phoenix.LiveView.Socket.t(), {:set_up_create, String.t()}, String.t(), map()) ::
          {:made | :not_made, Phoenix.LiveView.Socket.t()}
  def create(socket, {:set_up_create, name} = tag, tool, args) do
    case PrismWeb.SystemLayer.call(socket, tag, tool, args) do
      {:ok, %{id: id, epoch: epoch}, socket} ->
        send_update(__MODULE__, id: "set-up", created: name, shown: {id, epoch})
        {:made, socket}

      {:error, reason, socket} ->
        send_update(__MODULE__, id: "set-up", refused: {:install, error_message(reason)})
        {:not_made, socket}

      {:asked, socket} ->
        send_update(__MODULE__, id: "set-up", asked: name)
        {:not_made, socket}
    end
  end

  # ————— render —————

  # What the window draws from its assigns, read for a render and for
  # what the window remembers it showed (`remember/1`).
  defp view(assigns) do
    program_name = assigns.program.name

    # An install or a check is out while the owner holds it, wherever it
    # began, or while this window's press waits to see it held.
    assigns =
      assigns
      |> assign(
        :installing?,
        assigns.facts[:installing] == true or match?({:pressed, _ref}, assigns.install)
      )
      |> assign(
        :checking?,
        assigns.facts[:checking] == true or match?({:pressed, _ref}, assigns.check)
      )

    assigns =
      assigns
      |> assign(:row, assigns.facts[:shown])
      |> assign(:installed?, installed?(assigns))
      |> assign(:version, assigns.facts[:version])
      |> assign(:did, with({:done, words} <- assigns.install, do: words, else: (_ -> nil)))
      # The free way on from a program that did not say how it stands.
      |> assign(:asks_again?, match?({:ask, _}, failure(assigns.facts)))
      |> assign(:signed_in?, said_signed_in?(assigns.facts))
      |> then(&assign(&1, :account_done, account_done(&1)))
      |> assign(:checked, checked(assigns))
      |> then(&assign(&1, :said_now, said_now(&1)))
      |> then(&assign(&1, :answered, answered(&1)))
      |> then(&assign(&1, :rooms, room_of(&1[:row_shown] || [], &1.said_now)))
      # While the program is asked or checked, whether it is there is what
      # the answer says: an Install that stood stands disabled until it
      # comes, and the install's last outcome is not said.
      |> assign(
        :asked?,
        assigns.install != :asked and not assigns.installing? and
          (assigns.checking? or assigns.facts[:asking] == true)
      )
      |> assign(:optional?, assigns.program.sign_in == :optional)
      |> assign(
        :unchecked?,
        assigns.facts[:program] == :available and not offers?(assigns.facts, :check)
      )
      |> then(&assign(&1, :check_words, check_words(&1)))
      |> checkable()
      |> assign(
        :own_terminal,
        match?(%{panel: "set-up", name: ^program_name}, assigns.terminal) and
          not closing?(assigns.terminal)
      )
      |> assign(:terminal_running?, terminal_running?(assigns.terminal, program_name))
      |> then(&assign(&1, :opening?, not &1.own_terminal and &1.facts[:terminal_refused] == nil))
      |> then(&assign(&1, :account_words, account_words(&1)))
      |> assign(:outdated?, assigns.facts[:program] == :outdated)
      # Step 1's button, as the row's (`next_step/2`): a program with no row,
      # or whose install failed, is installed, and any other as its status
      # offers. While an ask is out, the one that stood stands, disabled.
      |> then(&assign(&1, :first, first_step(&1)))

    assigns
    |> assign(:install_shows, install_shows(assigns))
    # Whether that button can be pressed, for the button and for its event.
    |> assign(
      :install_off?,
      assigns.first not in [:install, :update] or assigns.installing? or assigns.asked?
    )
  end

  # What step 3 does, once the program is there and says whether it can.
  # One just installed or updated is asked that next.
  defp check_words(%{install: {:done, _words}, asked?: true}), do: nil

  defp check_words(%{unchecked?: true, program: %{title: title}}),
    do: "Check is unavailable for #{title}."

  defp check_words(%{installed?: true, program: %{title: title}}),
    do: "CYFR sends #{title} one short message and waits for the reply."

  defp check_words(_not_there), do: nil

  # Nothing is left to do here: it answered, or it is ready and cannot be asked.
  defp finished?(%{checked: {:ready, _at}}), do: true

  defp finished?(%{unchecked?: true, facts: facts}),
    do: said_signed_in?(facts) or sign_in_finished(facts) != nil

  defp finished?(_steps_left), do: false

  defp first_step(%{installed?: true}), do: nil

  defp first_step(%{facts: facts} = assigns) do
    cond do
      assigns.installing? and facts[:program] == :outdated -> :update
      assigns.installing? -> :install
      facts[:row] == :program_missing or facts[:install_failed] != nil -> :install
      offers?(facts, :install) -> :install
      facts[:program] == :outdated and offers?(facts, :update) -> :update
      facts[:program] == :blocked -> :blocked
      facts[:program] in [:missing, :outdated] -> nil
      true -> :ask
    end
  end

  # What step 1 shows below its title: which sentence says where the
  # program is, whether its row of the Install button stands, and the
  # install's last outcome.
  defp install_shows(assigns) do
    said = install_said(assigns)

    [if(assigns.installed?, do: :installed, else: :not_installed)] ++
      if(assigns.first in [:install, :update], do: [:install], else: []) ++
      if(said, do: [{:said, said}], else: [])
  end

  # What step 1 showed since the window opened on its program, kept for
  # its room alone as `room_of/2` keeps a row's: a step of the window may
  # grow while it stands, never grow shorter.
  defp remember(%{assigns: %{program: %{}} = assigns} = socket) do
    stood = Enum.uniq(assigns.stood ++ view(assigns).install_shows)
    if stood == assigns.stood, do: socket, else: assign(socket, :stood, stood)
  end

  defp remember(socket), do: socket

  @impl true
  def render(%{program: nil} = assigns), do: ~H"<div id={@id}></div>"

  def render(assigns) do
    assigns = view(assigns)

    ~H"""
    <div
      id={@id}
      phx-hook="LocalTimes"
      data-signing-in={
        @shown == :sign_in and @own_terminal and @terminal_running? and @terminal.session
      }
    >
      <.modal
        id={@id <> "-window"}
        show
        size="wide"
        on_cancel={JS.push("close", target: @myself)}
      >
        <div :if={@shown == :steps} class="flex flex-col min-h-0" data-test="set-up">
          <div class="flex items-start justify-between gap-3 border-b border-border-default px-5 py-4">
            <div>
              <h3 class="text-read font-medium text-text-primary">Set up {named(@program)}</h3>
              <p class="mt-1 text-label text-text-secondary">
                You can close this and come back.
              </p>
            </div>
            <button
              type="button"
              phx-click="close"
              phx-target={@myself}
              aria-label="Close"
              class="icon-button"
            ><.icon name="close" /></button>
          </div>

          <div class="overflow-y-auto divide-y divide-border-default">
            <.step n={1} title="Install" done={@installed?} id="set-up-install">
              <:state :if={@installed? and @version}>{@version}</:state>
              <:state :if={@installing?}>
                {if @first == :update, do: "Updating…", else: "Installing…"}
              </:state>
              <:state :if={@asked? and not @installed?}>Checking…</:state>
              <%!-- What step 1 showed since the window opened and shows no
                    more keeps its room, unseen and unread, so no answer
                    makes the window shorter. --%>
              <div class="grid">
                <p :if={@installed?} class="[grid-area:1/1] text-label text-text-secondary">
                  Installed on your CYFR with its vendor's own installer, in a folder of its own.
                </p>
                <p
                  :if={@outdated? and not @installed?}
                  class="[grid-area:1/1] text-label text-text-secondary"
                  data-test="set-up-outdated"
                >
                  {own_command(@facts) || beside(@facts) ||
                    "Version #{@version} needs an update before CYFR can use it."}
                </p>
                <p
                  :if={not @installed? and not @outdated?}
                  class="[grid-area:1/1] text-label text-text-secondary"
                >
                  CYFR installs {@program.title} with its vendor's own installer, in a folder of its own.
                </p>
                <p
                  :if={@installed? and :not_installed in @stood}
                  aria-hidden="true"
                  class="invisible [grid-area:1/1] text-label"
                  data-test="set-up-held"
                >
                  CYFR installs {@program.title} with its vendor's own installer, in a folder of its own.
                </p>
                <p
                  :if={not @installed? and :installed in @stood}
                  aria-hidden="true"
                  class="invisible [grid-area:1/1] text-label"
                  data-test="set-up-held"
                >
                  Installed on your CYFR with its vendor's own installer, in a folder of its own.
                </p>
              </div>
              <%!-- What the press did stands in the room its button had. --%>
              <div class="grid">
                <div
                  :if={@installed? and :install in @stood}
                  aria-hidden="true"
                  class="invisible [grid-area:1/1] mt-2 flex flex-wrap items-center gap-3"
                  data-test="set-up-held"
                >
                  <button type="button" disabled class={button_class("primary", "sm")}>Install</button>
                  <span :if={Enum.any?(@stood, &match?({:said, _}, &1))} class="grid">
                    <.said :for={{:said, sentence} <- @stood} line={sentence} held />
                  </span>
                </div>
                <p
                  :if={@did}
                  class="[grid-area:1/1] text-label text-text-secondary"
                  data-test="set-up-did"
                >
                  {@did}
                </p>
              </div>
              <.said
                :if={@installed? and match?({:refused, _}, @install)}
                line={elem(@install, 1)}
              />
              <p
                :if={@first == :blocked}
                class="text-label text-status-warning"
                data-test="set-up-blocked"
              >
                {trouble(@facts)}
              </p>
              <div :if={@first == :ask} class="mt-2 flex flex-wrap items-center gap-3">
                <.refresh myself={@myself} off={@asked?} />
                <.said :if={@asks_again? and @optional?} line={why(failure(@facts))} />
              </div>
              <div
                :if={@first in [:install, :update]}
                class="mt-2 flex flex-wrap items-center gap-3"
              >
                <button
                  type="button"
                  phx-click="install"
                  phx-target={@myself}
                  phx-value-id={@row && elem(@row, 0)}
                  phx-value-epoch={@row && elem(@row, 1)}
                  disabled={@install_off?}
                  data-test="set-up-install"
                  class={button_class("primary", "sm")}
                >
                  {cond do
                    @installing? and @first == :update -> "Updating…"
                    @installing? -> "Installing…"
                    @first == :update -> "Update"
                    true -> "Install"
                  end}
                </button>
                <span
                  :if={@install == :asked}
                  class="text-label text-text-secondary"
                  data-test="set-up-asked"
                >
                  Waiting for you to confirm it.
                </span>
                <%!-- The newest outcome: this window's own press's refusal,
                      which the owner may not keep, or the owner's word of
                      a later install's failure, another screen's too; its
                      room alone while the program is asked. What else the
                      row showed keeps its room in the same cell. --%>
                <span
                  :if={install_said(assigns) || Enum.any?(@stood, &match?({:said, _}, &1))}
                  class="grid"
                >
                  <.said
                    :if={install_said(assigns)}
                    line={install_said(assigns)}
                    held={@asked?}
                  />
                  <.said
                    :for={{:said, sentence} <- @stood}
                    :if={sentence != install_said(assigns)}
                    line={sentence}
                    held
                  />
                </span>
              </div>
            </.step>

            <.step
              :if={not @optional?}
              n={2}
              title="Sign in with your own plan"
              done={@signed_in?}
              ready={@installed?}
              id="set-up-sign-in"
            >
              <:state :if={@signed_in?}>{@account_done}</:state>
              <:state :if={@installed? and @account_words}><.timed words={@account_words} /></:state>
              <p :if={not @signed_in? and not @asks_again?} class="text-label text-text-secondary">
                You sign in on {@program.title}'s own page, so your password stays with them.
              </p>
              <div
                :if={@installed? and not @signed_in?}
                class="mt-2 flex flex-wrap items-center gap-3"
              >
                <.refresh :if={@asks_again?} myself={@myself} />
                <.said :if={@asks_again?} line={why(failure(@facts))} />
                <.sign_in_button
                  :if={not @asks_again?}
                  myself={@myself}
                  row={@row}
                  variant={if sign_in_finished(@facts), do: "secondary", else: "primary"}
                />
              </div>
            </.step>

            <.step
              :if={@optional?}
              n={2}
              title="Sign in"
              done={@installed? and not @asks_again?}
              ready={@installed?}
              id="set-up-sign-in"
            >
              <:state :if={@installed?}>
                {@account_words || @account_done || "No sign-in needed"}
              </:state>
              <p class="text-label text-text-secondary">
                {@program.title}'s free models need no sign-in; sign in to use a provider of your own.
              </p>
              <div :if={@installed?} class="mt-2 flex flex-wrap items-center gap-3">
                <.refresh :if={@asks_again?} myself={@myself} />
                <.said :if={@asks_again?} line={why(failure(@facts))} />
                <.sign_in_button
                  :if={not @asks_again?}
                  myself={@myself}
                  row={@row}
                  variant="secondary"
                />
              </div>
            </.step>

            <.step
              n={3}
              title="Check that it answers"
              done={match?({:ready, _}, @checked)}
              ready={@checkable?}
              id="set-up-check"
            >
              <:state :if={@checking?}>Checking…</:state>
              <p
                :if={@check_words}
                class="text-label text-text-secondary"
                data-test="set-up-check-words"
              >
                {@check_words}
              </p>
              <div
                :if={@checkable? or @said_now != nil}
                class="mt-2 flex flex-wrap items-center gap-3"
              >
                <button
                  :if={@checkable?}
                  type="button"
                  phx-click="check"
                  phx-target={@myself}
                  phx-value-id={@facts[:shown] && elem(@facts.shown, 0)}
                  phx-value-epoch={@facts[:shown] && elem(@facts.shown, 1)}
                  disabled={@checking?}
                  data-test="set-up-check"
                  class={button_class("secondary", "sm")}
                >
                  Check
                </button>
                <%!-- How the last check ended, answered or not; nothing while
                      a check is out. What the program's row showed keeps
                      its room, in one cell, so nothing in the window moves
                      as an answer comes or goes. --%>
                <span :if={@said_now || @answered || @rooms != []} class="grid">
                  <span
                    :if={@answered}
                    role="status"
                    class="[grid-area:1/1] text-label text-status-success"
                    data-test="set-up-answered"
                  >
                    Answered <.ago at={@answered} /> ({checked_model(@facts)})
                  </span>
                  <.said :if={@said_now} line={@said_now} />
                  <.said :for={room <- @rooms} line={room} held />
                </span>
              </div>
            </.step>
          </div>

          <div class="flex flex-wrap items-center justify-between gap-3 border-t border-border-default px-5 py-3 text-label">
            <p class="text-text-secondary">
              Other ways:
              <button
                type="button"
                phx-click="own_terminal"
                phx-target={@myself}
                phx-value-id={@row && elem(@row, 0)}
                phx-value-epoch={@row && elem(@row, 1)}
                disabled={not @installed?}
                data-test="set-up-terminal"
                class="min-h-8 text-text-primary underline hover:text-text-secondary disabled:text-text-muted disabled:no-underline"
              >
                Use its own terminal
              </button>
              ·
              <.link
                navigate={@keys}
                data-test="set-up-key"
                class="min-h-8 text-text-primary underline hover:text-text-secondary"
              >
                Use an API key instead
              </.link>
            </p>
            <button
              type="button"
              phx-click="close"
              phx-target={@myself}
              data-test="set-up-close"
              class={button_class("secondary", "sm")}
            >
              <%!-- Both its words keep their room in one cell, so an answer
                    leaves the button its width. --%>
              <span class="grid justify-items-center">
                <span class="[grid-area:1/1]">
                  {if finished?(assigns), do: "Done", else: "Close, finish later"}
                </span>
                <span aria-hidden="true" class="invisible [grid-area:1/1]">
                  {if finished?(assigns), do: "Close, finish later", else: "Done"}
                </span>
              </span>
            </button>
          </div>
        </div>

        <div :if={@shown != :steps} class="flex flex-col min-h-0" data-test="set-up-own-terminal">
          <div class="border-b border-border-default px-5 py-4">
            <h3 class="text-read font-medium text-text-primary">
              {cond do
                @shown == :sign_in -> "Sign in to #{named(@program)}"
                @program.sign_in == :optional -> "Its own terminal"
                true -> "Sign in to #{named(@program)}, in its own terminal"
              end}
            </h3>
            <p
              :if={@shown == :sign_in and (@terminal_running? or @opening?)}
              class="mt-1 text-label text-text-secondary"
            >
              Sign in here. Close this when you are finished.
            </p>
            <p
              :if={@shown == :own and @program.sign_in != :optional}
              class="mt-1 text-label text-text-secondary"
            >
              The other way: {@program.title}'s own sign-in, running on your CYFR. Follow its steps with your plan.
            </p>
          </div>
          <div class="min-h-0 overflow-y-auto px-5 py-4">
            <TerminalComponent.frame :if={@own_terminal} terminal={@terminal} />
            <p
              :if={not @own_terminal}
              class="text-label text-text-secondary"
              data-test="set-up-opening"
            >
              {@facts[:terminal_refused] || "Opening its terminal…"}
            </p>
          </div>
          <div class="flex flex-wrap items-center justify-between gap-3 border-t border-border-default px-5 py-3 text-label">
            <%!-- As step 2 and the row say it. --%>
            <span
              class={
                cond do
                  @signed_in? -> "text-status-success"
                  is_tuple(@account_words) -> "text-text-secondary"
                  @account_words -> "text-status-warning"
                  true -> "text-text-secondary"
                end
              }
              data-test="set-up-terminal-state"
            >
              <.timed words={
                @account_words || @account_done || if(@optional?, do: "No sign-in needed")
              } />
            </span>
            <div class="flex flex-wrap items-center gap-3">
              <button
                :if={@shown == :sign_in}
                type="button"
                phx-click="steps"
                phx-target={@myself}
                data-test="set-up-sign-in-close"
                class={button_class("secondary", "sm")}
              >
                Close
              </button>
              <button
                :if={@shown == :own}
                type="button"
                phx-click="steps"
                phx-target={@myself}
                class="text-text-secondary hover:underline"
              >
                Back to the steps
              </button>
              <button
                :if={@shown == :own}
                type="button"
                phx-click="close"
                phx-target={@myself}
                data-test="set-up-terminal-close"
                class={button_class("secondary", "sm")}
              >
                {if @terminal_running?,
                  do: "Close; its terminal keeps running, under Programs",
                  else: "Close"}
              </button>
            </div>
          </div>
        </div>
      </.modal>
    </div>
    """
  end

  # The check is offered to a program that is there and signed in, or that
  # needs no sign-in or cannot tell, where its driver has one, and while what
  # the last one answered is shown; never beside Refresh, the free next step.
  defp checkable(%{facts: facts} = assigns) do
    signed? = assigns.signed_in? or assigns.optional? or facts[:account] == :unknown
    shown? = assigns.check != nil or facts[:checked] != nil

    assign(
      assigns,
      :checkable?,
      assigns.installed? and not assigns.installing? and not assigns.asks_again? and
        (offers?(facts, :check) or assigns.checking?) and (signed? or shown?)
    )
  end

  # A sign-in's terminal the person closed, until its login has ended.
  defp closing?(%{sign_in: true, closing: task}), do: is_reference(task)
  defp closing?(_terminal), do: false

  # Whether Set up's own terminal of the program runs now: shown in the
  # window and not ended, refused or closed.
  defp terminal_running?(%{panel: "set-up", name: name, ended: nil}, name), do: true
  defp terminal_running?(_terminal, _name), do: false

  # What the window says of a program that is signed in, in one label.
  defp account_done(%{signed_in?: true, facts: facts}), do: done_words(facts)

  defp account_done(_unsaid), do: nil

  defp done_words(%{account: :not_needed}), do: "No sign-in needed"

  defp done_words(%{account: :key} = said),
    do: labelled("Key configured", Enum.join(said[:connections] || [], ", "))

  defp done_words(said), do: labelled("Signed in", said[:plan])

  # What the window says of the sign-in of a program not known signed in:
  # its terminal is ended first once
  # it is closed, and the program is asked after it. Not signed in is the
  # program's own answer alone, and one with no way to say cannot tell, or
  # says when its sign-in last ended well; one
  # that did not answer reads as its row does (`state_words/2`), and of one
  # not asked nothing is said.
  defp account_words(%{signed_in?: false, facts: facts} = assigns) do
    cond do
      closing?(assigns.terminal) or facts[:asking] == true -> "Checking…"
      match?({:ask, _}, failure(facts)) -> @no_answer
      facts[:account] == :signed_out -> "Not signed in yet"
      facts[:account] == :unknown and not assigns.optional? -> cannot_tell(facts)
      true -> nil
    end
  end

  defp account_words(_signed_in), do: nil

  attr :n, :integer, required: true
  attr :title, :string, required: true
  attr :done, :boolean, default: false
  attr :ready, :boolean, default: true
  attr :id, :string, required: true
  slot :state
  slot :inner_block, required: true

  defp step(assigns) do
    ~H"""
    <section id={@id} data-done={to_string(@done)} class="flex gap-4 px-5 py-4">
      <span class={[
        "flex h-7 w-7 shrink-0 items-center justify-center rounded-full text-label font-semibold",
        cond do
          @done -> "bg-work-surface text-status-success"
          @ready -> "bg-accent-primary text-on-accent"
          true -> "bg-surface-overlay text-text-secondary"
        end
      ]}>
        {if @done, do: "✓", else: @n}
      </span>
      <div class="min-w-0 flex-1">
        <div class="flex flex-wrap items-baseline justify-between gap-x-3">
          <h4 class={[
            "text-note font-medium",
            if(@ready or @done, do: "text-text-primary", else: "text-text-muted")
          ]}>
            {@title}
          </h4>
          <span :for={state <- @state} class="text-label text-text-secondary" data-test="set-up-state">
            {render_slot(state)}
          </span>
        </div>
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  attr :myself, :any, required: true
  attr :row, :any, required: true
  attr :variant, :string, required: true

  # The program's own login, opened on a terminal in this window.
  defp sign_in_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="sign_in"
      phx-target={@myself}
      phx-value-id={@row && elem(@row, 0)}
      phx-value-epoch={@row && elem(@row, 1)}
      data-test="set-up-sign-in"
      class={button_class(@variant, "sm")}
    >
      Sign in
    </button>
    """
  end

  attr :myself, :any, required: true
  attr :off, :boolean, default: false

  # The program asked again how it stands, by the page: it spends nothing.
  defp refresh(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="ask"
      phx-target={@myself}
      disabled={@off}
      data-test="set-up-refresh"
      class={button_class("secondary", "sm")}
    >
      Refresh
    </button>
    """
  end

  attr :line, :any, required: true
  attr :held, :boolean, default: false

  defp said(%{held: true} = assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class="invisible [grid-area:1/1] text-label"
      data-test="set-up-held"
    >
      <.said_words line={@line} />
    </span>
    """
  end

  defp said(assigns) do
    ~H"""
    <span
      role="status"
      class="[grid-area:1/1] text-label text-status-warning"
      data-test="set-up-said"
    >
      <.said_words line={@line} />
    </span>
    """
  end

  attr :line, :any, required: true

  @doc """
  What each page's row and the window say of a program (`t:line/0`), with when
  the check failed and the model it asked.
  """
  def said_words(%{line: {sentence, at, model}} = assigns) do
    assigns = assign(assigns, sentence: sentence, at: at, model: model)
    ~H|<span>Check failed <.ago at={@at} /> ({@model}): </span>{@sentence}|
  end

  def said_words(assigns), do: ~H"{@line}"
end
