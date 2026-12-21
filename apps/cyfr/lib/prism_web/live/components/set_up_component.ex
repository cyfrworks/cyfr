# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SetUpComponent do
  @moduledoc """
  Set up: a window over its page that takes one program CYFR ships a
  driver for (`Opus.Programs.Definition.brains/0`) through three steps,
  install, sign in and check, each through the gate's `programs`
  operations on the person's external plane: `upgrade` installs the
  program, or updates one already there (`Opus.Brain.update/3`);
  `sign_in` starts the program's own login and answers its page
  (`Opus.Brain.sign_in/3`);
  `sign_in_code` hands the login the code the page showed, or none, and
  answers only once the program's own account answer says it signed in
  (`Opus.Brain.code/4`); a program whose login the person follows on its
  terminal (`:terminal`, `Opus.Programs.Definition.brains/0`) has one
  opened on it instead, of its own, which closing ends, and goes on once
  the page's ask of the program, after that end, reads it signed in; `test` sends the program one short message
  (`Opus.Brain.check/3`). Each call reads the row as it stands first and
  names it by its id and epoch, and runs off the page's process
  (`start_async/3`); a code's call is watched by the program's login,
  which ends when the window closes or the page goes.

  The page that shows it holds which program is open and what it knows
  of it (`facts/3`: whether its row stands, its account as the page last
  read it or a finished sign-in answered, the version and plan its program
  last named, its last check) and does what is the page's own, each on a
  message from the window: making the program's row, which the person
  confirms in the page's system layer (`{:set_up, :create, name}`, which
  the page answers with `create/2`); opening the
  program's own terminal, or one on its sign-in (`{:set_up, :terminal,
  name, :own | :sign_in}`), drawn here from the page's `terminal`, and
  giving it up (`{:set_up, :detach}`), after which the page asks the
  program whether it is signed in; asking the program again once a step moved it
  (`{:set_up, :moved, name}`); a check's end, which the page takes as its
  own check's (`{:set_up, :checked, name}`); a finished sign-in
  (`{:set_up, :signed_in, name}`); and closing (`{:set_up, :close}`). An install is the program's
  own and runs on when the window closes (`Opus.Brain.update/3`), so every
  page knows of it; the page is told why one was refused while the window
  is not on it, `{:set_up, :install_refused, name, sentence}`. Closing early decides
  nothing else: the page's row shows the next step as its button
  (`row_button/1`), and its state in the words every page gives it
  (`state_words/2`). "Use an API key instead" goes to the page's `keys`
  address, or to the key rows on the page itself when it names none.

  The sign-in's page is the person's alone: it is drawn only as the
  escaped address of a link the person opens, its host shown apart from
  it, and only a host of plain ASCII letters, digits, dots and hyphens. It
  is not put in a URL, a flash, an event's value, the page title or
  anything the page keeps, and it leaves the window's assigns once the
  sign-in ends, whichever way. The pasted
  code reaches this window as a token, opened once by the call that hands
  it to the login (`CyfrWeb.TypedSecrets`), and is never kept: one call
  per paste, its button held while it waits, and none repeated after a
  time-out.
  """

  use PrismWeb, :live_component

  alias CyfrWeb.TypedSecrets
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
  # waits on the person's confirmation. The sign-in also stands `{:waiting, page}`
  # while its login waits on the person, `page` the link, its host and the
  # way, `:finishing` while its code's call runs, and
  # `:code_refused` what stands under the code's field.
  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:program, nil)
     |> assign(:facts, %{})
     |> assign(:terminal, nil)
     |> assign(:keys, nil)
     |> fresh()}
  end

  defp fresh(socket) do
    socket
    # `:steps`, `:sign_in`, the terminal of its sign-in, or `:own`, the
    # program's own terminal.
    |> assign(:shown, :steps)
    # Whether that sign-in is still to be heard of: from its opening until
    # the program reads signed in.
    |> assign(:signing, false)
    |> assign(:install, nil)
    # When this window's own install was refused, to say the newer of its
    # refusal and the owner's word of a later install's failure.
    |> assign(:install_refused_at, nil)
    |> assign(:sign_in, nil)
    |> assign(:finishing, false)
    |> assign(:code_refused, nil)
    |> assign(:check, nil)
    # What step 1 showed since the window opened (`remember/1`).
    |> assign(:stood, [])
  end

  @impl true
  # The page made the row the window asked for: the install goes on.
  def update(%{created: name}, %{assigns: %{program: %{name: name}}} = socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, install(&1)})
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

  # Another program, or none: what the last one was doing goes with it,
  # its login among it (`cancel_async/2` ends the call it watches), but for
  # an install, which runs on and is drawn again where its program is. The
  # row's Sign in opens the window on its sign-in, started, and its Check
  # on its check. A program that reads signed in after the sign-in opened
  # on its terminal is checked, as after any sign-in.
  def update(%{program: program} = assigns, socket) do
    opened? = name(program) != name(socket.assigns.program)
    socket = if opened?, do: socket |> cancel_all() |> fresh(), else: socket
    before = socket.assigns.terminal
    socket = socket |> assign(Map.delete(assigns, :start)) |> held()
    signed? = socket.assigns.signing and signed_in?(socket.assigns)
    socket = returned(socket, before, signed?)

    step =
      case {opened?, assigns[:start]} do
        {true, :sign_in} -> &sign_in/1
        {true, :check} -> &check/1
        {true, :install} -> &install/1
        _none -> if signed?, do: &check/1
      end

    if program != nil and step do
      {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, step.(&1)})
      {:ok, remember(socket)}
    else
      {:ok, remember(socket)}
    end
  end

  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> held() |> remember()}

  # The window goes back to its steps once the program it was opened to sign
  # in reads `signed?`, and once the sign-in it shows was ended elsewhere,
  # by another one of the program's say; one the person closed here left
  # its terminal then.
  defp returned(%{assigns: %{shown: shown}} = socket, _before, true) do
    if shown != :steps, do: send(self(), {:set_up, :detach})
    assign(socket, shown: :steps, signing: false)
  end

  defp returned(
         %{assigns: %{shown: :sign_in, terminal: nil}} = socket,
         %{sign_in: true, closing: nil},
         false
       ),
       do: assign(socket, :shown, :steps)

  defp returned(socket, _before, false), do: socket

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

  defp cancel_all(socket) do
    Enum.reduce([:sign_in, :code, :check], socket, &cancel_async(&2, &1))
  end

  @impl true
  def handle_event("install", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      cond do
        view(socket.assigns).install_off? ->
          {:noreply, socket}

        socket.assigns.facts[:row] == :program_missing ->
          send(self(), {:set_up, :create, socket.assigns.program.name})
          {:noreply, pressed(socket, :install)}

        true ->
          {:noreply, install(socket)}
      end
    end)
  end

  def handle_event("sign_in", _params, socket),
    do: CyfrWeb.ContextGuard.guard(socket, &{:noreply, sign_in(&1)})

  # One call per paste: a code pressed while one waits is not sent.
  def handle_event(
        "finish",
        params,
        %{assigns: %{sign_in: {:waiting, page}, finishing: false}} = socket
      ) do
    if page.way == "link_code" and blank?(params) do
      {:noreply, socket}
    else
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, finish(&1, if(page.way == "link_code", do: params))}
      )
    end
  end

  def handle_event("finish", _params, socket), do: {:noreply, socket}

  def handle_event("check", _params, socket) do
    CyfrWeb.ContextGuard.guard(
      socket,
      &{:noreply, if(view(&1.assigns).checking?, do: &1, else: check(&1))}
    )
  end

  def handle_event("own_terminal", _params, socket),
    do: {:noreply, terminal(socket, :own)}

  def handle_event("steps", _params, socket) do
    send(self(), {:set_up, :detach})
    {:noreply, assign(socket, :shown, :steps)}
  end

  def handle_event("close", _params, socket) do
    send(self(), {:set_up, :close})
    {:noreply, socket |> cancel_all() |> fresh()}
  end

  # ————— the steps —————

  defp install(socket) do
    %{context: ctx, program: %{name: name}} = socket.assigns
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> pressed(:install)
    |> start_async({:install, {name, tag}}, fn ->
      {tag,
       with {:ok, args} <- shown(ctx, name) do
         PrismWeb.Ops.run_to_end(ctx.instance, fn ->
           PrismWeb.Ops.call_tool(ctx, "programs.upgrade", args)
         end)
       end}
    end)
  end

  defp sign_in(%{assigns: %{program: %{sign_in: :terminal}}} = socket),
    do: terminal(socket, :sign_in)

  defp sign_in(socket) do
    %{context: ctx, program: %{name: name}} = socket.assigns
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> cancel_async(:code)
    |> assign(sign_in: :running, finishing: false, code_refused: nil)
    |> start_async(:sign_in, fn ->
      {tag,
       with {:ok, args} <- shown(ctx, name) do
         PrismWeb.Ops.call_tool(ctx, "programs.sign_in", args)
       end}
    end)
  end

  defp terminal(socket, shown) do
    send(self(), {:set_up, :terminal, socket.assigns.program.name, shown})

    socket
    |> cancel_async(:code)
    |> assign(sign_in: nil, finishing: false, code_refused: nil)
    |> assign(shown: shown, signing: shown == :sign_in)
  end

  # A field left empty is sent empty (`CyfrWeb.TypedSecrets`).
  defp blank?(%{"typed_secret" => %{"code" => typed}}), do: typed == ""
  defp blank?(_no_code), do: true

  # The call that hands the login its code, or none for a login that
  # learns of the sign-in itself, is watched by the login: it ends when the
  # window cancels it or the page goes. The code is opened in the call's
  # own process (`CyfrWeb.TypedSecrets`) from `pasted`, the form's event,
  # and handed on from there: the window never holds it.
  defp finish(socket, pasted) do
    %{context: ctx, program: %{name: name}} = socket.assigns
    tag = CyfrWeb.ContextGuard.capture(ctx)
    page = TypedSecrets.page(socket)

    socket
    |> assign(finishing: true, code_refused: nil)
    |> start_async(:code, fn ->
      {tag,
       with {:ok, args} <- shown(ctx, name) do
         # A login that takes no code is sent none: the field is a string.
         if pasted,
           do: TypedSecrets.open(page, pasted, &send_code(ctx, args, String.trim(&1["code"]))),
           else: PrismWeb.Ops.call_tool(ctx, "programs.sign_in_code", args)
       end}
    end)
  end

  defp send_code(_ctx, _args, ""), do: {:error, :no_code}

  defp send_code(ctx, args, code),
    do: PrismWeb.Ops.call_tool(ctx, "programs.sign_in_code", Map.put(args, "code", code))

  defp check(socket) do
    %{context: ctx, program: %{name: name}} = socket.assigns
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> assign(:signing, false)
    |> pressed(:check)
    |> start_async(:check, fn ->
      {tag, PrismWeb.Ops.call_tool(ctx, "programs.test", %{"name" => name})}
    end)
  end

  # The program's row as it stands now, by the id and epoch every step
  # names it with; a row that does not stand is said as a step's refusal.
  defp shown(ctx, name) do
    case PrismWeb.Ops.call_tool(ctx, "programs.list", %{}) do
      {:ok, %{programs: programs}} ->
        case Enum.find(programs, &(&1[:name] == name)) do
          %{id: id, epoch: epoch} -> {:ok, %{"name" => name, "id" => id, "epoch" => epoch}}
          nil -> {:error, {:not_found, "#{name} is not on this CYFR yet: install it first."}}
        end

      {:error, reason} ->
        {:error, reason}
    end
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

  def handle_async(:sign_in, {:ok, {tag, result}}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, signing_in(&1, result)})

  def handle_async(:code, {:ok, {tag, result}}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, coded(&1, result)})

  def handle_async(:check, {:ok, {tag, result}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        unpress(socket, :check),
        tag,
        &{:noreply, answered(&1, result)}
      )

  # A call cancelled answered nothing: what cancelled it set the window
  # as it goes on (a new sign-in, its own terminal, a close). A check's
  # press otherwise lost ends at its bound (`pressed/2`).
  def handle_async(_step, {:exit, _reason}, socket), do: {:noreply, socket}

  defp unpress_of(%{assigns: %{program: %{name: name}}} = socket, name, step),
    do: unpress(socket, step)

  defp unpress_of(socket, _name, _step), do: socket

  # An install's end is the window's while it shows that program, and the
  # page's row's either way.
  defp installed(%{assigns: %{program: %{name: name}}} = socket, name, result) do
    case result do
      # A program that needs no sign-in is checked as soon as it is there,
      # by its owner (`Opus.Brain`), whether this window is open or not.
      {:ok, %{after: version}} ->
        moved(name)
        assign(socket, :install, {:done, version})

      {:error, reason} ->
        assign(socket,
          install: {:refused, error_message(reason)},
          install_refused_at: DateTime.utc_now()
        )
    end
  end

  defp installed(socket, name, {:ok, _installed}) do
    moved(name)
    socket
  end

  defp installed(socket, name, {:error, reason}) do
    send(self(), {:set_up, :install_refused, name, error_message(reason)})
    socket
  end

  defp signing_in(socket, {:ok, %{way: way, auth_link: link}}) do
    case drawn(link) do
      :error ->
        assign(socket, :sign_in, {:refused, "The sign-in named a page CYFR does not open."})

      {:ok, host} ->
        page = %{way: way, link: link, host: host}
        socket = assign(socket, :sign_in, {:waiting, page})

        # A login that learns of the sign-in itself is waited on at once,
        # its page shown while it waits.
        if way == "link_code", do: socket, else: finish(socket, nil)
    end
  end

  defp signing_in(socket, {:error, reason}),
    do: assign(socket, :sign_in, {:refused, error_message(reason)})

  # Ready is the account's answer alone; the plan is its label.
  defp coded(socket, {:ok, %{account: :signed_in} = signed}) do
    send(self(), {:set_up, :signed_in, socket.assigns.program.name})
    moved(socket.assigns.program.name)
    socket |> assign(sign_in: {:done, signed[:plan]}, finishing: false) |> check()
  end

  defp coded(socket, {:ok, _no_account}),
    do: ended(socket, "Its own account answer does not say it signed in.")

  # Nothing reached the login, so it still waits, and its page stays: a
  # paste of spaces alone is as none.
  defp coded(socket, {:error, :no_code}), do: assign(socket, :finishing, false)

  defp coded(socket, {:error, {:not_arrived, _code}}),
    do: assign(socket, finishing: false, code_refused: TypedSecrets.not_arrived())

  defp coded(socket, {:error, reason}), do: ended(socket, error_message(reason))

  # A check's end is the page's as its own check's is (`{:set_up, :checked,
  # name}`): it says nothing of the account, so nothing is asked again of a
  # program whose list came.
  defp answered(socket, {:ok, %{status: "ready"}}) do
    send(self(), {:set_up, :checked, socket.assigns.program.name})
    socket
  end

  # A check that failed is a refusal (`programs.test`), and it moved what
  # the store knows of the program as much as one that answered ready. Its
  # words stand until the owner knows of a later outcome.
  defp answered(socket, {:error, reason}) do
    send(self(), {:set_up, :checked, socket.assigns.program.name})
    known = get_in(socket.assigns.facts, [:checked, :at])
    assign(socket, :check, {:refused, error_message(reason), known})
  end

  # A sign-in that ended is said, and its page leaves the window.
  defp ended(socket, sentence),
    do: assign(socket, sign_in: {:refused, sentence}, finishing: false)

  defp moved(name), do: send(self(), {:set_up, :moved, name})

  # A page drawn only as an https link with a host, the host shown with
  # no control or direction character in it.
  # Only a host of plain letters, digits, dots and hyphens is drawn, so a
  # look-alike of another alphabet never reads as the vendor's.
  defp drawn(link) when is_binary(link) do
    case URI.parse(link) do
      %URI{scheme: "https", host: host} when is_binary(host) ->
        if host =~ ~r/\A[A-Za-z0-9.-]+\z/, do: {:ok, host}, else: :error

      _not_drawn ->
        :error
    end
  end

  defp drawn(_none), do: :error

  # ————— what each step reads —————

  # The install is done once the program answered here, or this window's
  # install, sign-in or check did: an ask the page runs after a step says
  # nothing yet, and never takes the install back.
  defp installed?(%{installing?: true}), do: false
  defp installed?(%{install: {:done, _version}}), do: true
  defp installed?(%{sign_in: {:done, _plan}}), do: true
  defp installed?(%{signing: true}), do: true
  defp installed?(%{facts: facts}), do: facts[:installed] == true

  defp version(%{install: {:done, version}}), do: version
  defp version(%{facts: facts}), do: facts[:version]

  defp install_said(%{install: {:refused, sentence}, install_refused_at: at, facts: facts}) do
    case facts[:install_failed_at] do
      %DateTime{} = failed when is_struct(at, DateTime) ->
        if DateTime.compare(failed, at) == :gt, do: facts[:install_failed], else: sentence

      _none ->
        sentence
    end
  end

  defp install_said(%{facts: facts}), do: facts[:install_failed]

  defp signed_in?(%{sign_in: {:done, _plan}}), do: true
  defp signed_in?(%{facts: facts}), do: facts[:account] == :signed_in

  defp plan(%{sign_in: {:done, plan}}) when is_binary(plan), do: plan
  defp plan(%{facts: facts}), do: facts[:plan]

  defp checked(%{check: {:refused, sentence, at}, facts: facts} = assigns) do
    if get_in(facts, [:checked, :at]) == at,
      do: {:refused, sentence},
      else: checked(%{assigns | check: nil})
  end

  defp checked(%{facts: %{checked: %{at: at, ready: true}}}), do: {:ready, at}

  defp checked(%{facts: %{checked: %{} = failed}}),
    do: {:answered_not, why_unanswered(%{checked: failed})}

  defp checked(_unchecked), do: nil

  # How the window's last check ended, said under its button; nothing while
  # a check is out.
  defp said_now(%{checking?: false, checked: {failed, sentence}})
       when failed in [:refused, :answered_not],
       do: sentence

  defp said_now(_out_or_answered), do: nil

  # When the window's last check was answered; nothing while a check is out.
  defp answered(%{checking?: false, checked: {:ready, at}}), do: at
  defp answered(_out_or_unanswered), do: nil

  # ————— a known program, on each page that lists it —————

  @doc """
  What the window reads of a program (`facts`), from how its row stands
  (`row`: `:ready`, `:program_missing`, or why it does not stand), what the
  page knows of it (`known`: its `account`, `nil` when an answer said
  neither, `:checking` or `:not_checked` when none did; its last
  `listing`, `version` and `checked`, and whether it is `installing` now)
  and why its terminal did not open.
  It is installed once it answered: an account answer, a version it
  named or a check it passed. Nothing known, as after a change of the
  row or a restore (`Opus.Brain.known/3`), and a failed check alone say
  nothing either way, so the window then offers the check beside the
  install.
  """
  @spec facts(atom() | nil, map() | nil, String.t() | nil) :: map()
  def facts(row, known, terminal_refused) do
    known = known || %{}
    account = known[:account]
    installing = known[:installing] == true

    %{
      row: row,
      installing: installing,
      install_failed: install_failed(known),
      install_failed_at: install_failed(known) && get_in(known, [:install, :at]),
      installed:
        row == :ready and not installing and known[:install] == nil and
          (account in [:signed_in, :signed_out] or known[:version] != nil or
             match?(%{ready: true}, known[:checked]) or
             (account == nil and not match?(%{ready: false}, known[:checked]))),
      account: account,
      version: known[:version],
      plan: get_in(known, [:listing, :plan]),
      checked: known[:checked],
      checking: known[:checking] == true,
      terminal_refused: terminal_refused
    }
  end

  @doc """
  How the row of `program` (a brain of `Opus.Programs.Definition.brains/0`
  with its row's `state`) stands, by what the page knows of each program
  (`known`, by name, each as `facts/3` takes it): a row that stands as its
  account, "installed" when the answer said neither; one that does not
  stands as why.
  """
  @spec state(map(), map()) :: String.t()
  def state(%{state: :ready, name: name}, known) do
    case known[name] do
      %{installing: true} -> "installing"
      %{checking: true} -> "checking"
      %{install: %{kind: :missing}} -> "not_installed"
      %{install: %{}} -> "install_failed"
      %{account: account} when account != nil -> to_string(account)
      _neither -> "installed"
    end
  end

  def state(%{state: state}, _known), do: to_string(state)

  # The states a program that last did not answer may stand in.
  @answers ["signed_in", "installed", "not_checked"]

  @doc """
  A program row's state in the words every page gives it, nil for a row
  that stands as none of these (turned off, unfit, unread): Ready only
  once the account answer said signed in, its plan a label; a program that
  last did not answer (`unanswered/1`) says Check failed instead, or No
  answer, beside the reason the window draws.
  """
  @spec state_words(map(), map()) :: String.t() | nil
  def state_words(program, known) do
    case {state(program, known), unanswered(known[program.name])} do
      {state, failed} when failed != nil and state in @answers -> unanswered_words(failed)
      {"signed_in", _check} -> ready(get_in(known, [program.name, :listing, :plan]))
      {"signed_out", _check} -> "Needs sign-in"
      {"installed", _check} when program.sign_in == :optional -> "No sign-in needed"
      {"installed", _check} -> "Installed"
      {"checking", _check} -> "Checking…"
      {"installing", _check} -> "Installing…"
      {"install_failed", _check} -> "Install failed"
      {"not_checked", _check} -> "Not checked"
      {state, _check} when state in ["program_missing", "not_installed"] -> "Not installed"
      _other -> nil
    end
  end

  defp unanswered_words(:check_failed), do: "Check failed"
  defp unanswered_words(:no_answer), do: "No answer"
  defp unanswered_words(nil), do: nil

  defp ready(plan) when is_binary(plan) and plan != "", do: "Ready · " <> plan
  defp ready(_none), do: "Ready"

  @doc "The colour of a program row's state (`state_words/2`)."
  @spec state_class(map(), map()) :: String.t()
  def state_class(program, known) do
    case {state(program, known), unanswered(known[program.name])} do
      {state, failed} when failed != nil and state in @answers ->
        "text-status-warning"

      {"signed_in", _check} ->
        "text-status-success"

      {state, _check}
      when state in ["signed_out", "install_failed", "program_disabled", "program_unfit"] ->
        "text-status-warning"

      {"model_unavailable", _check} ->
        "text-status-warning"

      _other ->
        "text-text-secondary"
    end
  end

  @doc """
  Whether a program last did not answer, by what is known of it (`known/4`
  of the Aqua page's roster), and how: `:check_failed` with its reason,
  `:no_answer` when none came, nil while it is asked again or installed,
  and for one that answered or is known signed out, which its account says.
  """
  @spec unanswered(map() | nil) :: :check_failed | :no_answer | nil
  def unanswered(%{checking: true}), do: nil
  def unanswered(%{installing: true}), do: nil
  def unanswered(%{install: %{}}), do: nil

  def unanswered(%{account: account, checked: %{ready: false} = checked})
      when account in [nil, :signed_in, :not_checked],
      do: if(checked[:reason], do: :check_failed, else: :no_answer)

  def unanswered(_answered), do: nil

  @doc """
  Why a program's last install failed, in the owner's words
  (`Opus.Brain.install_words/1`), nil while nothing says it failed: a
  program found missing with no install tried is Not installed, and its
  driver's words are no installer's.
  """
  @spec install_failed(map() | nil) :: String.t() | nil
  def install_failed(%{installing: true}), do: nil
  def install_failed(%{install: %{kind: :missing}}), do: nil
  def install_failed(%{install: %{reason: reason}}), do: reason
  def install_failed(_known), do: nil

  @doc """
  Why a program last did not answer (`unanswered/1`), in the words every
  page gives it: its own, else what the page `heard` of its last ask, if
  anything, else that no answer came.
  """
  @spec why_unanswered(map(), String.t() | nil) :: String.t()
  def why_unanswered(%{checked: checked}, heard \\ nil),
    do: checked[:reason] || heard || "It gave no answer."

  @doc """
  What a program's row showed since the page opened that it does not show
  `now`, kept for its room alone, so the row never grows shorter while a
  person is on the page: unseen, never read aloud, and decided on by
  nothing. `shown` is every sentence the row showed, in the order it first
  showed them (`PrismWeb.AquaLive` remembers them).
  """
  @spec room_of([String.t()], String.t() | nil) :: [String.t()]
  def room_of(shown, now), do: Enum.reject(shown, &(&1 == now))

  @doc "What a program asks of a person before it answers, on its row."
  @spec need(map()) :: String.t()
  def need(%{sign_in: :optional}), do: "free models, no sign-in needed"
  def need(_program), do: "your own plan"

  attr :program, :map, required: true
  attr :known, :map, required: true
  attr :disabled, :boolean, default: false

  @doc """
  A program row's one button, its next step, which opens the window
  through the page's `set_up` event: Set up on its steps, Sign in on its
  sign-in started, Check on its check, Install again on its install
  started, for a program whose last install failed, or Install, for one
  found missing with no install tried. A row whose last check was not
  answered, or of whose program nothing is known, offers Check: its
  answer says whether the program is there. A program with no sign-in step has its check
  left until a check answered, and a row that stands as none of these has
  none. `disabled` while the page works; while its check runs, the row
  keeps the button it stood with, disabled.
  """
  def row_button(assigns) do
    %{program: program, known: known} = assigns
    checking? = state(program, known) == "checking"

    # While a check runs, the row keeps the button it stood with, disabled,
    # so the row keeps its height until the answer comes.
    shown =
      if checking?, do: Map.update!(known, program.name, &%{&1 | checking: false}), else: known

    assigns =
      assigns
      |> assign(:next, next_step(program, shown))
      |> assign(:state, state(program, shown))
      |> assign(:disabled, assigns.disabled or checking?)

    ~H"""
    <button
      :if={@next}
      type="button"
      phx-click="set_up"
      phx-value-program={@program.name}
      phx-value-start={if @next != :set_up, do: @next}
      disabled={@disabled}
      data-test={@next |> to_string() |> String.replace("_", "-")}
      class={button_class("secondary", "sm")}
    >
      {next_words(@next, @state)}
    </button>
    """
  end

  defp next_step(program, known) do
    case {state(program, known), get_in(known, [program.name, :checked])} do
      {state, _checked} when state in ["install_failed", "not_installed"] -> :install
      {"not_checked", _checked} -> :check
      {state, %{ready: false}} when state in ["signed_in", "installed"] -> :check
      {"installed", %{ready: true}} when program.sign_in == :optional -> nil
      {"installed", _checked} when program.sign_in == :optional -> :check
      {"program_missing", _checked} -> :set_up
      {state, _checked} when state in ["signed_out", "installed"] -> :sign_in
      _none -> nil
    end
  end

  defp next_words(:install, "not_installed"), do: "Install"
  defp next_words(:install, _failed), do: "Install again"
  defp next_words(:check, _state), do: "Check"
  defp next_words(:set_up, _state), do: "Set up"
  defp next_words(:sign_in, _state), do: "Sign in"

  @doc """
  What the page opens a terminal of the program `name` with
  (`programs.open`), at a size the frame corrects when it attaches: its
  `:own`, the person's running one of the row when one runs, or its
  `:sign_in`, always one of its own, so what the window ends as it closes
  is that sign-in alone.
  """
  @spec terminal_args(String.t(), :own | :sign_in) :: map()
  def terminal_args(name, what) do
    args = %{"name" => name, "rows" => 24, "cols" => 80}

    case what do
      :own -> Map.put(args, "reuse", true)
      :sign_in -> Map.put(args, "terminal_args", [Opus.Programs.Definition.sign_in_word()])
    end
  end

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
      {:ok, _row, socket} ->
        send_update(__MODULE__, id: "set-up", created: name)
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
      |> assign(:installed?, installed?(assigns))
      |> assign(:version, version(assigns))
      |> assign(:signed_in?, signed_in?(assigns))
      |> assign(:plan, plan(assigns))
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
          (assigns.checking? or assigns.facts[:account] == :checking)
      )
      |> assign(:optional?, assigns.program.sign_in == :optional)
      |> checkable()
      |> assign(
        :own_terminal,
        match?(%{panel: "set-up", name: ^program_name}, assigns.terminal) and
          not closing?(assigns.terminal)
      )
      |> assign(:terminal_running?, terminal_running?(assigns.terminal, program_name))
      |> then(&assign(&1, :account_words, account_words(&1)))

    assigns
    |> assign(:install_shows, install_shows(assigns))
    # Whether Install can be pressed, for its button and for its event.
    |> assign(:install_off?, assigns.installed? or assigns.installing? or assigns.asked?)
  end

  # What step 1 shows below its title: which sentence says where the
  # program is, whether its row of the Install button stands, and the
  # install's last outcome.
  defp install_shows(assigns) do
    said = install_said(assigns)

    [if(assigns.installed?, do: :installed, else: :not_installed)] ++
      if(assigns.installed?, do: [], else: [:install]) ++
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
    <div id={@id}>
      <.modal
        id={@id <> "-window"}
        show
        size="wide"
        on_cancel={JS.push("close", target: @myself)}
      >
        <div :if={@shown == :steps} class="flex flex-col min-h-0" data-test="set-up">
          <div class="flex items-start justify-between gap-3 border-b border-border-default px-5 py-4">
            <div>
              <h3 class="text-read font-medium text-text-primary">Set up {@program.title}</h3>
              <p class="mt-1 text-label text-text-secondary">
                Three steps. You can close this and come back: the row keeps the next step as its button.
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
              <:state :if={@installing?}>Installing…</:state>
              <:state :if={@asked? and not @installed?}>Checking…</:state>
              <%!-- What step 1 showed since the window opened and shows no
                    more keeps its room, unseen and unread, so no answer
                    makes the window shorter. --%>
              <div class="grid">
                <p :if={@installed?} class="[grid-area:1/1] text-label text-text-secondary">
                  Installed on your CYFR with its vendor's own installer, in a folder of its own.
                </p>
                <p :if={not @installed?} class="[grid-area:1/1] text-label text-text-secondary">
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
              <div
                :if={@installed? and :install in @stood}
                aria-hidden="true"
                class="invisible mt-2 flex flex-wrap items-center gap-3"
                data-test="set-up-held"
              >
                <button type="button" disabled class={button_class("primary", "sm")}>Install</button>
                <span :if={Enum.any?(@stood, &match?({:said, _}, &1))} class="grid">
                  <.said :for={{:said, sentence} <- @stood} sentence={sentence} held />
                </span>
              </div>
              <div :if={not @installed?} class="mt-2 flex flex-wrap items-center gap-3">
                <button
                  type="button"
                  phx-click="install"
                  phx-target={@myself}
                  disabled={@install_off?}
                  data-test="set-up-install"
                  class={button_class("primary", "sm")}
                >
                  {if @installing?, do: "Installing…", else: "Install"}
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
                    sentence={install_said(assigns)}
                    held={@asked?}
                  />
                  <.said
                    :for={{:said, sentence} <- @stood}
                    :if={sentence != install_said(assigns)}
                    sentence={sentence}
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
              <:state :if={@signed_in?}>
                Signed in{if @plan, do: " · " <> @plan}
              </:state>
              <:state :if={match?({:waiting, %{way: "link_code"}}, @sign_in) and not @finishing}>
                Waiting for the code
              </:state>
              <:state :if={match?({:waiting, %{way: "link_code"}}, @sign_in) and @finishing}>
                Checking the code…
              </:state>
              <:state :if={match?({:waiting, %{way: way}} when way != "link_code", @sign_in)}>
                Waiting for the sign-in
              </:state>
              <:state :if={@installed? and @account_words}>{@account_words}</:state>
              <p :if={not @signed_in?} class="text-label text-text-secondary">
                You sign in on {@program.title}'s own page, so your password stays with them.{sign_in_words(
                  @sign_in
                )}
              </p>
              <div
                :if={@installed? and not @signed_in?}
                class="mt-2 flex flex-wrap items-center gap-3"
              >
                <%= case @sign_in do %>
                  <% {:waiting, page} -> %>
                    <.sign_in_page
                      page={page}
                      myself={@myself}
                      finishing={@finishing}
                      refused={@code_refused}
                    />
                  <% state -> %>
                    <button
                      type="button"
                      phx-click="sign_in"
                      phx-target={@myself}
                      disabled={state == :running}
                      data-test="set-up-sign-in"
                      class={button_class("primary", "sm")}
                    >
                      {if state == :running, do: "Opening the sign-in…", else: "Sign in"}
                    </button>
                    <.said :if={match?({:refused, _}, state)} sentence={elem(state, 1)} />
                <% end %>
              </div>
            </.step>

            <.step
              :if={@optional?}
              n={2}
              title="Sign in"
              done={@installed?}
              ready={@installed?}
              id="set-up-sign-in"
            >
              <:state :if={@installed?}>No sign-in needed</:state>
              <p class="text-label text-text-secondary">
                {@program.title}'s free models need no sign-in. To use a provider of your own, sign it in with Use its own terminal below.
              </p>
            </.step>

            <.step
              n={3}
              title="Check that it answers"
              done={match?({:ready, _}, @checked)}
              ready={@checkable?}
              id="set-up-check"
            >
              <:state :if={@checking?}>Checking…</:state>
              <p class="text-label text-text-secondary">
                CYFR sends {@program.title} one short message and waits for the reply.
              </p>
              <div :if={@checkable?} class="mt-2 flex flex-wrap items-center gap-3">
                <button
                  type="button"
                  phx-click="check"
                  phx-target={@myself}
                  disabled={@checking?}
                  data-test="set-up-check"
                  class={button_class("secondary", "sm")}
                >
                  {if @checked, do: "Check again", else: "Check"}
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
                    Answered <.ago at={@answered} />
                  </span>
                  <.said :if={@said_now} sentence={@said_now} />
                  <.said :for={room <- @rooms} sentence={room} held />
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
                disabled={not @installed?}
                data-test="set-up-terminal"
                class="min-h-8 text-text-primary underline hover:text-text-secondary disabled:text-text-muted disabled:no-underline"
              >
                Use its own terminal
              </button>
              ·
              <.link
                :if={@keys}
                navigate={@keys}
                data-test="set-up-key"
                class="min-h-8 text-text-primary underline hover:text-text-secondary"
              >
                Use an API key instead
              </.link>
              <button
                :if={!@keys}
                type="button"
                phx-click={JS.push("close", target: @myself) |> JS.focus_first(to: "#aqua-keys")}
                data-test="set-up-key"
                class="min-h-8 text-text-primary underline hover:text-text-secondary"
              >
                Use an API key instead
              </button>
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
                  {if match?({:ready, _}, @checked), do: "Done", else: "Close, finish later"}
                </span>
                <span aria-hidden="true" class="invisible [grid-area:1/1]">
                  {if match?({:ready, _}, @checked), do: "Close, finish later", else: "Done"}
                </span>
              </span>
            </button>
          </div>
        </div>

        <div :if={@shown != :steps} class="flex flex-col min-h-0" data-test="set-up-own-terminal">
          <div class="border-b border-border-default px-5 py-4">
            <h3 :if={@program.sign_in != :optional} class="text-read font-medium text-text-primary">
              Sign in to {@program.title}{if @shown == :own, do: ", in its own terminal"}
            </h3>
            <p :if={@shown == :sign_in} class="mt-1 text-label text-text-secondary">
              Sign in here. Close this when you are finished.
            </p>
            <p
              :if={@shown == :own and @program.sign_in != :optional}
              class="mt-1 text-label text-text-secondary"
            >
              The other way: {@program.title}'s own sign-in, running on your CYFR. Follow its steps with your plan.
            </p>
            <h3 :if={@program.sign_in == :optional} class="text-read font-medium text-text-primary">
              Its own terminal
            </h3>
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
            <span
              class={if @signed_in?, do: "text-status-success", else: "text-status-warning"}
              data-test="set-up-terminal-state"
            >
              {cond do
                @signed_in? -> "Signed in"
                @program.sign_in == :optional -> "No sign-in needed"
                @program.sign_in == :terminal -> @account_words
                true -> "Not signed in yet"
              end}
            </span>
            <div class="flex items-center gap-3">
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

  # The check is offered to a program installed and signed in where it
  # needs to be, while what this window's check answered is shown, and to
  # one whose row stands and is not known installed: its answer is what
  # then says. None is while it is installed, whatever is known.
  defp checkable(%{installing?: true} = assigns), do: assign(assigns, :checkable?, false)

  defp checkable(%{installed?: true} = assigns),
    do:
      assign(
        assigns,
        :checkable?,
        assigns.signed_in? or assigns.optional? or assigns.check != nil or
          assigns.facts[:checked] != nil
      )

  defp checkable(assigns), do: assign(assigns, :checkable?, assigns.facts[:row] == :ready)

  # A sign-in's terminal the person closed, until its login has ended.
  defp closing?(%{sign_in: true, closing: task}), do: is_reference(task)
  defp closing?(_terminal), do: false

  # Whether Set up's own terminal of the program runs now: shown in the
  # window and not ended, refused or closed.
  defp terminal_running?(%{panel: "set-up", name: name, ended: nil}, name), do: true
  defp terminal_running?(_terminal, _name), do: false

  # What the window says of the sign-in of a program signed in on a
  # terminal: that terminal is ended first once it is closed, and the
  # program is asked after it. Not signed in is the program's own answer
  # alone; one that gave none reads as its row does (`state_words/2`), its
  # Check again under it, and of one not asked nothing is said.
  defp account_words(%{program: %{sign_in: :terminal}, signed_in?: false} = assigns) do
    %{facts: facts} = assigns

    cond do
      closing?(assigns.terminal) or facts[:account] == :checking -> "Checking…"
      facts[:account] == :signed_out -> "Not signed in yet"
      true -> unanswered_words(unanswered(facts))
    end
  end

  defp account_words(_assigns), do: nil

  # What the sign-in asks of the person once its page is named.
  defp sign_in_words({:waiting, %{way: "link_code"}}), do: " It shows a code: paste it here."
  defp sign_in_words({:waiting, _link}), do: " Sign in there; CYFR waits for it."
  defp sign_in_words(_not_yet), do: nil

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

  attr :page, :map, required: true
  attr :myself, :any, required: true
  attr :finishing, :boolean, required: true
  attr :refused, :string, default: nil

  # The page as a link the person opens, its host apart from it; the paste
  # field, named code. The field is the
  # browser's alone (`phx-update="ignore"`): what was pasted stays in it
  # while its call runs, and the server never holds it to draw it again.
  defp sign_in_page(assigns) do
    ~H"""
    <div class="w-full space-y-3">
      <form
        :if={@page.way == "link_code"}
        id="set-up-code"
        phx-submit="finish"
        phx-target={@myself}
        phx-auto-recover="ignore"
        class="flex flex-wrap items-center gap-3"
      >
        <a
          href={@page.link}
          target="_blank"
          rel="noopener noreferrer"
          data-test="set-up-open"
          class={button_class("primary", "sm")}
        >
          Open {@page.host}
        </a>
        <.secret_field
          id="set-up-code-field"
          field="code"
          as="text"
          phx-update="ignore"
          aria-label="The code"
          placeholder="Paste the code"
          class="min-w-0 flex-1"
        />
        <button
          type="submit"
          disabled={@finishing}
          phx-disable-with="Checking the code…"
          data-test="set-up-finish"
          class={button_class("secondary", "sm")}
        >
          {if @finishing, do: "Checking the code…", else: "Finish"}
        </button>
        <.field_refusal :if={@refused} id="set-up-code-field-refusal" class="basis-full">
          {@refused}
        </.field_refusal>
      </form>
      <div :if={@page.way != "link_code"} class="flex flex-wrap items-center gap-3">
        <a
          href={@page.link}
          target="_blank"
          rel="noopener noreferrer"
          data-test="set-up-open"
          class={button_class("primary", "sm")}
        >
          Open {@page.host}
        </a>
        <span class="text-label text-text-secondary" data-test="set-up-waiting">
          This window goes on once you are signed in there.
        </span>
      </div>
    </div>
    """
  end

  attr :sentence, :string, required: true
  attr :held, :boolean, default: false

  defp said(%{held: true} = assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class="invisible [grid-area:1/1] text-label"
      data-test="set-up-held"
    >
      {@sentence}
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
      {@sentence}
    </span>
    """
  end
end
