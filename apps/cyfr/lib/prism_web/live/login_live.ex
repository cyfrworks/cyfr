# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LoginLive do
  @moduledoc """
  The sign-in page, and the return every request this CYFR mints comes
  back to.

  **Sign in with your @name**, or **Get your @name**: this CYFR
  mints a sign-in request bound to this browser, by its session's forgery
  token (`Sanctum.SignIn.request/4`), and the page sends the browser to the
  account pages with it (`account:hop`, the system layer's hop), at the
  sign page or the new-account page. Minting is bounded per address by
  the one bound on sign-ins begun from an address, for the whole server
  whichever CYFR the page is at (`Sanctum.SignIn.request/4`'s `:source`),
  in which a device's hello at the browser address counts too; an opening
  that does not hold the lease mints nothing.

  **The return.** The account pages send the browser back to `/login`
  with the answer in the fragment, which never reaches a server. The
  system layer's script on this page (`data-account="return"`) reads the
  fragment, clears it from the address and hands it here
  (`account_answer`), and the page answers it under every binding this
  browser's session cookie holds: its forgery token, and its session when
  it has one (`Sanctum.SignIn.answer/4`). A sign-in hands a one-time
  ticket bound to this browser to `GET /auth/passkey/complete/:ticket`,
  which sets the session's cookie (`PrismWeb.PasskeyController`). A new
  passkey, which the account pages answer for a browser holding none of
  the account's, is held for a device of the account to add, and the page
  shows its short code with the way on: approve it in Settings, under Devices, in
  the CYFR app or on the box, then sign in with it. The page says the same
  for any account, so it tells nobody who has one here. A sign-in with
  that passkey before a device adds it is refused saying so, with both
  ways on: approval, or the recovery code. A confirmation or a registry
  signature, answered in the tab the system layer opened, sends the
  browser back where its request named; one that named nowhere says it is
  done and closes its tab (`account:close`), since the page that asked
  goes on by itself. A confirmation's answer that changed nothing, its
  request no longer waiting (a tab left over after the request was
  answered, cancelled or ended), sends a browser whose session still
  stands, as `PrismWeb.AuthHelpers.session_caller/4` reads it, to CYFR with that sentence as
  its notice; a browser whose session ended is told it here, on the
  sign-in page.
  A registry signature is completed here first, under the session it was
  bound to (`Compendium.complete_registry/2`): the signed request sent to
  the registry and what its success does done, as the `registry` tool
  completes a terminal's. What came of it, or why nothing did, stays on
  this page until the person goes on from it (Continue), which leads to
  the Registry page: a claim's DNS record is shown nowhere else, so it is
  drawn with a Copy for its name and for its value. The answer is checked, and a registry signature sent, off the
  event, in one call that outlives the page (`check/2`): the account's
  directory is read for the answer, a registry request has no total
  deadline, and the browser gives up on an event it waits on for 30
  seconds. The page answers the event at once and says it is checking.

  **The registry's terms.** A person accepts them once, when their
  account is made at the account pages; a later version asks nobody to
  accept again, and using the registry is accepting it. After a registry
  signature completes, the registry's current version
  (`registry.legal_version`: `policy_version`, `updated_at`) is held to
  the version this person was last shown, their own preference
  `registry_terms_seen` (`Sanctum.Tenancy.Users.put_prefs/3`). A version
  they were not shown is said in this tab, beside what the act did, with
  the date it changed and the way to read it, and is recorded only when
  the person goes on from it (Continue): a tab closed before that records
  nothing, and the next act says it again. With no version recorded yet,
  the current one is recorded and nothing is said, since the person
  accepted it when they made their account.

  The answer is the account service's word, read as untrusted data after
  the act is done: `policy_version` is 1 to 64 characters of letters,
  digits, `.`, `_` and `-`, starting with a letter or digit, and
  `updated_at` an RFC 3339 time in UTC. Any other answer, or none, is
  unreadable: nothing is said or recorded, and nothing in the read can
  change what the act did. The read runs in a task of its own bounded
  at 3 seconds; one that fails in any way or answers late says and records
  nothing, and the act's success shows. Continue records only for the
  person whose session still stands, checked again as an answer is
  (`PrismWeb.AuthHelpers.session_caller/4`); a session ended meanwhile records nothing and
  goes to the sign-in.

  Where only an invitation lets a newcomer in (the switch is off), the
  page says so beside **Get your @name**, before anyone makes an @name
  for a CYFR that would refuse it.

  A CYFR with no person yet offers nothing but the way to set up. A
  browser whose session stands (`PrismWeb.AuthHelpers.session_caller/4`, read at mount) is told
  it is signed in, with the way on to CYFR, and offered no sign-in.

  **The directory it names.** The page's root carries this CYFR's
  directory URL whole, base path included (`data-account-directory`,
  `Sanctum.directory_url/0`), once, to anyone. A signed-out visitor could
  already learn the account service's origin by pressing sign in; its
  path is published here alone. It is the address of a service every
  device of this CYFR's people must reach, and one a person approving a
  custom account service is shown whole, so it is not a secret, and a
  device's enrolment needs it whole. A client that holds only this
  CYFR's address (the CYFR app) reads it from here to know which account
  service it will be sent to before any sign-in starts, and may rely on
  it naming the directory this CYFR's sign-ins go to now
  (`tests/fixtures/login_directory.json`).
  """

  use PrismWeb, :live_view

  require Logger

  alias PrismWeb.{AuthHelpers, Ops}

  @ticket_ttl_ms 60_000
  @not_owner "This server is not accepting sign-ins right now. Try again in a moment."
  @lost "This browser holds no such sign-in, so nobody was signed in. Start again below."
  @unavailable "The server could not sign you in just now. Try again."
  @signed_in_already "This browser is signed in already, from another tab."
  # A terms version the account service names: the module doc's rule.
  # How long the act's success waits for the terms' read before it shows
  # without a notice.
  @terms_read_ms 3_000
  @terms_version ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  @impl true
  def mount(params, session, socket) do
    # The CYFR the route admitted: read here, where `connect_info` is
    # readable, and carried for the page's events and tasks.
    instance = CyfrWeb.Ingress.instance!(socket)
    bindings = AuthHelpers.bindings(session, instance)
    entry = CyfrWeb.ContextGuard.entry(socket)
    peer = CyfrWeb.ContextGuard.peer(socket)

    {:ok,
     socket
     |> assign(:instance, instance)
     # The browser that starts a sign-in is the only one allowed to finish
     # it: the session's CSRF token is the handle this origin already has
     # on that browser, and a person's session the one their requests for
     # a confirmation are bound to.
     |> assign(:bindings, bindings)
     |> assign(:browser_binding, session["_csrf_token"])
     # The listener this page came in by: a request is minted, and its
     # answer taken, at that entry's address alone.
     |> assign(:entry, entry)
     |> assign(:peer, peer)
     # A browser whose session stands is told so in place of the sign-in,
     # with the way on; an answer handed here is still taken under it.
     |> assign(
       :signed_in,
       match?({:ok, _}, AuthHelpers.session_caller(instance, bindings, entry, peer))
     )
     # `connect_info` is readable only here, so the address a request is
     # charged to is captured at mount and carried.
     |> assign(:client_ip, AuthHelpers.socket_client_ip(socket))
     # The browser and system the session it signs in records.
     |> assign(:user_agent, if(connected?(socket), do: get_connect_info(socket, :user_agent)))
     |> assign(:page_title, "Sign in")
     |> assign(:set_up, set_up?(instance))
     # Whether only an invitation lets a newcomer in, said before anyone
     # gets an @name for a CYFR that would refuse them.
     |> assign(:invitation_only, Sanctum.Door.invitation_only?(instance))
     # True while an answer handed here is checked, and a registry
     # signature it carries sent.
     |> assign(:checking, false)
     # The short code of a new passkey this browser offered, while it
     # waits for a device of the account to add it.
     |> assign(:waiting, nil)
     |> assign(:confirmed, false)
     |> assign(:signed_in_already, false)
     |> assign(:notice, notice_from_params(params))
     # What came of a registry signature, shown here until the person goes
     # on from it (`registered/2`).
     |> assign(:registered, nil)
     |> assign(:error, error_from_params(params)), layout: false}
  end

  @impl true
  def handle_event("sign_in", _params, socket), do: {:noreply, hop(socket, :sign)}
  def handle_event("create", _params, socket), do: {:noreply, hop(socket, {:new, nil})}

  # Only what the page holds is used; the event's parameters are not read.
  # The terms' version shown is recorded for the person whose session
  # still stands, and the way on is their Registry page.
  def handle_event("registered_seen", _params, %{assigns: %{registered: %{} = done}} = socket) do
    %{instance: instance, bindings: bindings, entry: entry, peer: peer} = socket.assigns

    case AuthHelpers.session_caller(instance, bindings, entry, peer) do
      {:ok, ctx} ->
        with %{user_id: user_id, version: version} when user_id == ctx.user_id <- done.terms,
             do: record_seen(instance, user_id, version)

        {:noreply, redirect(socket, to: done.back || registry_page(ctx))}

      _ended ->
        {:noreply, redirect(socket, to: ~p"/login")}
    end
  end

  def handle_event("registered_seen", _params, socket), do: {:noreply, socket}

  def handle_event("account_answer", _params, %{assigns: %{checking: true}} = socket),
    do: {:noreply, socket}

  def handle_event("account_answer", %{"answer" => answer}, socket)
      when is_binary(answer) and answer != "",
      do: {:noreply, socket |> assign(:checking, true) |> check(answer)}

  def handle_event("account_answer", _params, socket), do: {:noreply, socket}

  defp hop(socket, page) do
    case minted(socket, page) do
      {:ok, url} -> push_event(socket, "account:hop", %{url: url})
      {:error, message} -> assign(socket, :error, message)
    end
  end

  defp minted(socket, page) do
    cond do
      not Arca.ControlPlane.held?(socket.assigns.instance) ->
        {:error, @not_owner}

      not is_binary(socket.assigns.browser_binding) ->
        {:error, @lost}

      true ->
        case Sanctum.SignIn.request(
               socket.assigns.instance,
               :sign_in,
               {:browser, socket.assigns.browser_binding},
               page: page,
               entry: socket.assigns.entry,
               source: socket.assigns.client_ip
             ) do
          {:ok, %{url: url}} -> {:ok, url}
          {:error, reason} -> {:error, sentence(reason)}
        end
    end
  end

  defp answered(socket, {:ok, %{purpose: :sign_in, session_token: token} = done}) do
    ticket =
      mint_ticket(
        socket.assigns.instance,
        token,
        socket.assigns.browser_binding,
        socket.assigns.entry,
        landing(socket.assigns.instance, done.user.id, done[:invited_to])
      )

    redirect(socket, to: ~p"/auth/passkey/complete/#{ticket}")
  end

  defp answered(socket, {:ok, %{purpose: :sign_in, waiting: code}}),
    do: socket |> assign(:waiting, code) |> assign(:error, nil)

  defp answered(socket, {:ok, %{back: back}}) when is_binary(back),
    do: redirect(socket, to: back)

  defp answered(socket, {:ok, %{purpose: :confirm}}),
    do: socket |> assign(:confirmed, true) |> push_event("account:close", %{})

  defp answered(socket, {:ok, _done}), do: redirect(socket, to: ~p"/")

  defp answered(socket, {:changed_nothing, reason}),
    do: socket |> put_flash(:info, sentence(reason)) |> redirect(to: ~p"/")

  defp answered(socket, {:error, :signed_in_already}),
    do: socket |> assign(:signed_in_already, true) |> assign(:error, @signed_in_already)

  defp answered(socket, {:error, reason}), do: assign(socket, :error, sentence(reason))

  # The way on for a person who came back from a registry signature.
  defp registry_page(ctx) do
    case PrismWeb.Focus.route_of(ctx) do
      nil -> ~p"/"
      route -> PrismWeb.Focus.path(route, "/registry")
    end
  end

  @impl true
  def handle_async(:answer, {:ok, {:registered, done}}, socket),
    do: {:noreply, assign(socket, checking: false, registered: done)}

  def handle_async(:answer, {:ok, outcome}, socket),
    do: {:noreply, socket |> assign(:checking, false) |> answered(outcome)}

  # Only the server stopping ends it (`run_to_end/2`).
  def handle_async(:answer, {:exit, reason}, socket) do
    Logger.warning("[LoginLive] an answer's check exited: " <> Prima.LoggerContext.shape(reason))
    {:noreply, socket |> assign(:checking, false) |> assign(:error, @unavailable)}
  end

  # The answer, checked off the event against the request it answers,
  # under the bindings the page read from this browser's cookie at mount,
  # and what its purpose does done (`Sanctum.SignIn.answer/4`). It acts as
  # no session: the request it answers, taken from the store when the
  # check begins, is bound to this browser and names whose answer it must
  # be. A registry signature it carries is completed in the same call
  # (`registered/2`), under the session the request was bound to. It runs
  # to its end whether or not the page is still there (`run_to_end/2`):
  # the request is spent when the check begins, so everything it asked
  # for is done here or not at all. Stopped in flight, a mint the registry
  # made would be a live token this CYFR never stored, which the registry
  # reaps only after a year idle. Only the page's own steps wait for the
  # page: the sign-in's one-time ticket and the redirect, which only a
  # browser still there can use.
  defp check(socket, answer) do
    %{instance: instance, bindings: bindings, user_agent: user_agent} = socket.assigns
    %{entry: entry, peer: peer} = socket.assigns

    start_async(
      socket,
      :answer,
      fn ->
        run_to_end(instance, fn ->
          checked(instance, answer, bindings, user_agent, entry, peer)
        end)
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp checked(instance, answer, bindings, user_agent, entry, peer) do
    case Sanctum.SignIn.answer(instance, answer, bindings,
           user_agent: user_agent,
           entry: entry,
           peer: peer
         ) do
      {:ok, %{purpose: :registry} = outcome} ->
        done = registered(instance, bindings, entry, peer, outcome)
        {:registered, Map.put(done, :back, outcome.back)}

      # A sign-in begun in a tab whose binding another tab's sign-in
      # replaced: this browser holds a session now, which is said.
      {:error, :answer_refused} = refused ->
        if match?({:ok, _}, AuthHelpers.session_caller(instance, bindings, entry, peer)),
          do: {:error, :signed_in_already},
          else: refused

      # A confirmation's answer that changed nothing (`answer/4` refuses
      # only a `:confirm` request held here `:not_pending`), come back to
      # a browser whose session still stands: the person is signed in and
      # was not signing in, so they go to CYFR with the sentence.
      {:error, :not_pending} = refused ->
        if match?({:ok, _}, AuthHelpers.session_caller(instance, bindings, entry, peer)),
          do: {:changed_nothing, :not_pending},
          else: refused

      outcome ->
        outcome
    end
  end

  # What came of a registry signature: `message`, `failed?` when nothing
  # did, the DNS `record` a claim answered, and the `terms` notice, which
  # comes only with a completed act.
  defp registered(instance, bindings, entry, peer, outcome) do
    with {:ok, ctx} <- AuthHelpers.session_caller(instance, bindings, entry, peer),
         {:ok, result} <- Compendium.complete_registry(ctx, outcome) do
      record = record(outcome.registry_request, result)

      %{
        message: done(outcome.registry_request, result, record),
        failed?: false,
        record: record,
        terms: terms_notice(ctx)
      }
    else
      {:error, reason} ->
        %{
          message: "That did not go through: " <> Ops.error_message(reason),
          failed?: true,
          record: nil,
          terms: nil
        }
    end
  end

  # The account service's current terms held to the version this person
  # was last shown (the module doc): `%{user_id, version, changed_on,
  # read}` when it is one they were not shown, or nil. The act is done by
  # now, so this answers only "show this" or "show nothing": the read runs
  # in its own task, which reads and decides and writes nothing, and a
  # task that raises, throws, exits or outlives `@terms_read_ms` shows and
  # records nothing. Only a decision that arrived inside the bound is
  # acted on here: a silent first record is written by this process.
  defp terms_notice(ctx) do
    # Not linked to this process or the page: the task's end reaches here
    # only as its monitor's message. Past the bound it is killed, and the
    # shutdown takes its reply and monitor message from the mailbox, so a
    # late answer is dropped, never read as anything else.
    task = Task.Supervisor.async_nolink(Prism.TaskSupervisor, fn -> read_terms(ctx) end)

    case Task.yield(task, @terms_read_ms) do
      {:ok, {:show, notice}} ->
        notice

      {:ok, {:record, user_id, version}} ->
        record_seen(ctx.instance, user_id, version)
        nil

      {:ok, :nothing} ->
        nil

      {:exit, _reason} ->
        nil

      nil ->
        Task.shutdown(task, :brutal_kill)
        nil
    end
  end

  # What the terms call for: `{:show, notice}`, `{:record, user_id,
  # version}` for a person with no version recorded, or `:nothing`.
  defp read_terms(ctx) do
    with {:ok, answer} <- Ops.call_tool(ctx, "registry.legal_version", %{}),
         {:ok, version, changed} <- terms(answer),
         {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      case Sanctum.Tenancy.Users.prefs(user)["registry_terms_seen"] do
        ^version -> :nothing
        nil -> {:record, user.id, version}
        _older -> {:show, notice(ctx, version, changed)}
      end
    else
      _unread -> :nothing
    end
  end

  defp terms(%{"policy_version" => version, "updated_at" => at})
       when is_binary(version) and is_binary(at) do
    with true <- Regex.match?(@terms_version, version),
         {:ok, changed, 0} <- DateTime.from_iso8601(at) do
      {:ok, version, changed}
    else
      _unreadable -> :unreadable
    end
  end

  defp terms(_answer), do: :unreadable

  defp notice(ctx, version, changed) do
    %{
      user_id: ctx.user_id,
      version: version,
      changed_on: Calendar.strftime(changed, "%-d %B %Y"),
      read: if(route = PrismWeb.Focus.route_of(ctx), do: PrismWeb.Focus.path(route, "/legal"))
    }
  end

  # The person's own record of the version they were shown; one not
  # written is said again at their next act.
  defp record_seen(instance, user_id, version) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(instance, user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(instance, user, %{"registry_terms_seen" => version}) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "[LoginLive] the account service's terms version shown was not recorded: " <>
            Prima.LoggerContext.shape(reason)
        )
    end
  end

  defp field(result, key) when is_map(result),
    do: Map.get(result, key, Map.get(result, Atom.to_string(key)))

  defp field(_result, _key), do: nil

  # The DNS record a claim answered, or nil: nothing here or at the
  # registry lists it afterwards, and the same claim made again answers
  # the same one.
  defp record(%{operation: "publisher.claim"}, %{"txt_record_key" => name, "txt_value" => value})
       when is_binary(name) and is_binary(value),
       do: %{name: name, value: value}

  defp record(_request, _result), do: nil

  # What a completed registry request did, in the person's words.
  # A token is stored for the personal namespace and for each membership
  # the registry named; it may name neither, and then none is stored.
  defp done(%{operation: "tokens.mint"}, result, _record) do
    personal = if field(result, :personal_namespace), do: 1, else: 0

    case personal + length(field(result, :memberships) || []) do
      0 -> "The registry named no namespace of yours, so no push token was stored."
      1 -> "You have a new push token."
      n -> "You have #{n} new push tokens."
    end
  end

  defp done(%{operation: "appeal.file"}, _result, _record),
    do: "Your appeal is filed. Moderators review every appeal."

  defp done(%{operation: "publisher.claim", body: %{"slug" => slug}}, _result, nil),
    do: "Your claim of #{slug} is filed."

  defp done(%{operation: "publisher.claim", body: %{"slug" => slug}}, _result, _record),
    do:
      "To prove #{slug} is yours, add this TXT record to its DNS. Then verify the domain on " <>
        "the Registry page."

  defp done(%{operation: "publisher.verify", body: %{"slug" => slug}}, _result, _record),
    do: "#{slug} is verified."

  # What each refusal reads as. A refusal of the answer itself says only
  # that this browser holds no sign-in to finish.
  defp sentence(:answer_refused), do: @lost

  # Said only to the browser holding that passkey (`Sanctum.SignIn`).
  defp sentence(:passkey_waiting),
    do:
      "This browser's passkey waits for approval. Approve its code in the CYFR app or on your " <>
        "CYFR box's screen, in Settings, under Devices. With neither, press Sign in with your " <>
        "@name and use your recovery code there."

  defp sentence(:too_many_waiting),
    do: "Too many passkeys already wait for this account. Try again in five minutes."

  defp sentence({:door, _reason}), do: Sanctum.Door.refusal_message()
  defp sentence(:unavailable), do: @unavailable

  defp sentence(reason) do
    if Prima.Refusal.reason?(reason) do
      Prima.Refusal.message(reason)
    else
      Logger.info("[LoginLive] a sign-in was refused: " <> Prima.LoggerContext.shape(reason))
      @unavailable
    end
  end

  # A one-time ticket bound to this browser and to the entry the page came
  # in by, which sets the session's cookie (`PrismWeb.PasskeyController`).
  # Without the binding the ticket would be a bearer credential for a
  # whole session. Its key names this CYFR, so the ticket is found at no
  # other's address.
  defp mint_ticket(instance, token, browser_binding, entry, to) do
    ticket = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    Arca.Cache.put(
      PrismWeb.PasskeyController.ticket_key(instance, ticket),
      %{session_token: token, browser_binding: browser_binding, entry: entry, to: to},
      @ticket_ttl_ms
    )

    ticket
  end

  @doc """
  Where a sign-in by an invitation lands, a browser's here or a device's
  (`PrismWeb.DeviceUnlockController`): the chat `thread_id` the invitation
  named, open before the person `user_id`, where they sit in it; else CYFR
  (`nil`). It is this CYFR's page, never a link's text or the app's, and
  `CyfrWeb.SafeRedirect.post_login/2` holds it to one of `/a/`.
  """
  @spec landing(Prima.Instance.t(), String.t(), String.t() | nil) :: String.t() | nil
  def landing(_instance, _user_id, nil), do: nil

  def landing(instance, user_id, thread_id) do
    with {:ok, _seated} <- Sanctum.SharedThreads.get(instance, user_id, thread_id),
         {:ok, athanor} <- Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id) do
      PrismWeb.DesktopLive.chat_path(Sanctum.Tenancy.Athanors.route_slug(athanor), thread_id)
    else
      _elsewhere -> nil
    end
  end

  # Whether anyone is here yet: a CYFR with no person is set up by its
  # first person, through the setup link. A store that cannot answer shows
  # the sign-in, which answers for itself.
  defp set_up?(instance) do
    case Sanctum.Tenancy.Users.list_by_id(instance, limit: 1) do
      {:ok, []} -> false
      _people_or_unanswered -> true
    end
  end

  # Map an auth redirect (`/login?error=<code>`) to a user-facing banner.
  defp error_from_params(%{"error" => "no_athanor"}),
    do:
      "You're signed in, but you have no athanor here yet. If you were just " <>
        "let in, sign in again; otherwise ask the operator."

  defp error_from_params(%{"error" => "unavailable"}),
    do: "The server could not read your account just now. Try again in a moment."

  defp error_from_params(_), do: nil

  defp notice_from_params(%{"error" => "signed_out"}), do: "You signed out."
  defp notice_from_params(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <.flash_group flash={@flash} />
    <div
      class="min-h-screen flex items-center justify-center bg-surface-base px-4 py-8"
      data-account-directory={Sanctum.directory_url()}
    >
      <div class="max-w-md w-full space-y-8">
        <div class="text-center space-y-3">
          <img
            src={~p"/images/logo.jpg"}
            alt="Aqua"
            class="h-14 w-14 rounded-full mx-auto ring-2 ring-border-focus"
          />
          <p class="text-note text-text-primary underline tracking-[0.3em] mb-4">
            Dear Alchemist&hellip;
          </p>
          <h1 class="text-title md:text-4xl font-extrabold tracking-tight text-text-primary underline leading-tight">
            Welcome to <span class="text-text-primary underline">CYFR</span>,<br /> your secure personal foundry.
          </h1>
        </div>

        <%!-- The system layer's hop to the account pages, and the return
              that hands this page the answer in the fragment. --%>
        <div id="account-return" phx-hook="SystemLayer" data-account="return" hidden></div>

        <div class="bg-surface-raised rounded-lg shadow-xl p-8 space-y-4">
          <%!-- A refusal is said whether or not the CYFR has a person yet. --%>
          <div
            :if={@error && !@checking && !@confirmed && !@registered}
            role="alert"
            data-test="sign-in-error"
            class="rounded-lg bg-error-surface border border-status-error px-4 py-3 text-note text-status-error"
          >
            {@error}
            <.link :if={@signed_in_already} navigate={~p"/"} class="underline">Go to CYFR</.link>
          </div>

          <%!-- Not drawn while an answer is checked: a first person's
                sign-in comes back here, and its check's line and outcome
                stand alone. --%>
          <div :if={!@set_up and !@checking} data-test="not-set-up" class="space-y-3">
            <h2 class="text-heading font-medium text-text-primary text-center">
              This CYFR is not set up yet
            </h2>
            <p class="text-note text-text-secondary leading-relaxed">
              Open its setup link, or press Open CYFR in the CYFR app that set it up. Whoever does
              becomes its administrator.
            </p>
            <p data-test="setup-link-where" class="text-note text-text-secondary leading-relaxed">
              On the computer CYFR runs on, <code class="text-text-primary">cyfr up</code>
              prints the link; a hosted CYFR's comes from its host.
            </p>
            <p data-test="setup-over-ssh" class="text-note text-text-secondary leading-relaxed">
              Over SSH, <code class="text-text-primary">cyfr up</code>
              prints a link for the CYFR app alone. For a browser,
              <code class="text-text-primary">cyfr access</code>
              asks which way you want, starts it and prints the link.
            </p>
          </div>

          <p
            :if={@checking}
            role="status"
            data-test="answer-checking"
            class="text-note text-text-secondary text-center"
          >
            Checking what you signed.
          </p>

          <div :if={@registered} data-test="registered" class="space-y-4">
            <p
              role={if @registered.failed?, do: "alert", else: "status"}
              data-test="registry-done"
              class={["text-note", if(@registered.failed?, do: "text-status-error", else: "text-text-primary")]}
            >
              <.said_line id="registry-done" line={@registered.message} />
            </p>
            <dl :if={@registered.record} data-test="dns-record" class="space-y-3 text-note">
              <div
                :for={
                  {label, text} <- [
                    {"Name", @registered.record.name},
                    {"Value", @registered.record.value}
                  ]
                }
                class="space-y-1"
              >
                <dt class="text-label text-text-secondary">{label}</dt>
                <dd class="flex items-center gap-2">
                  <code class="min-w-0 flex-1 break-all rounded-md bg-surface-overlay px-2 py-2 text-label text-text-primary">{text}</code>
                  <.button
                    variant="ghost"
                    aria-label={"Copy the " <> String.downcase(label)}
                    phx-click={Phoenix.LiveView.JS.dispatch("phx:clipboard", detail: %{text: text})}
                  >
                    Copy
                  </.button>
                </dd>
              </div>
            </dl>
            <p
              :if={terms = @registered.terms}
              role="status"
              data-test="terms-notice"
              class="rounded-lg bg-surface-overlay border border-border-control px-4 py-3 text-note text-text-primary"
            >
              The account service's terms changed on {terms.changed_on}. They are now version {terms.version}, and using the account service means you accept them.
              <a :if={terms.read} href={terms.read} data-test="terms-read" class="underline">
                Read the terms
              </a>
            </p>
            <button
              type="button"
              phx-click="registered_seen"
              data-test="registered-continue"
              class="block w-full text-center px-4 py-3 bg-surface-overlay hover:bg-surface-overlay text-white rounded-full border border-border-focus transition-colors cursor-pointer"
            >
              Continue
            </button>
          </div>

          <div :if={@confirmed} role="status" data-test="confirmed" class="space-y-2 text-center">
            <h2 class="text-heading font-medium text-text-primary">Confirmed</h2>
            <p class="text-note text-text-secondary">
              This tab closes by itself. If it stays open, close it.
            </p>
          </div>

          <div
            :if={@signed_in and @set_up and !@checking and !@confirmed and !@registered}
            role="status"
            data-test="signed-in"
            class="space-y-4 text-center"
          >
            <p class="text-note text-text-primary">You are signed in.</p>
            <.link
              navigate={~p"/"}
              class="block w-full px-4 py-3 bg-surface-overlay hover:bg-surface-overlay text-white rounded-lg border border-border-focus transition-colors"
            >
              Go to CYFR
            </.link>
          </div>

          <div
            :if={!@signed_in and @set_up and !@checking and !@confirmed and !@registered}
            class="space-y-4"
          >
            <p
              :if={@notice}
              role="status"
              data-test="sign-in-notice"
              class="rounded-lg bg-surface-overlay border border-border-control px-4 py-3 text-note text-text-primary"
            >
              {@notice}
            </p>

            <div
              :if={@waiting}
              role="status"
              data-test="passkey-waiting"
              class="rounded-lg border border-border-focus px-4 py-3 text-note text-text-secondary space-y-2"
            >
              <p class="font-medium text-text-primary">Approve this browser's passkey</p>
              <p>
                In the CYFR app or on your CYFR box's screen, open Settings, Devices, and approve the code
                <span class="font-mono text-text-primary" data-test="passkey-code">{@waiting}</span>
                within five minutes. Then sign in below. With neither, sign in below with your
                recovery code.
              </p>
            </div>

            <button
              type="button"
              phx-click="sign_in"
              data-test="sign-in"
              class="flex items-center justify-center gap-3 w-full px-4 py-3 bg-surface-overlay hover:bg-surface-overlay text-white rounded-full border border-border-focus transition-colors cursor-pointer"
            >
              Sign in with your @name
            </button>
            <p
              :if={@invitation_only}
              data-test="invitation-only"
              class="text-note text-text-secondary text-center"
            >
              Only people with an invitation can join this CYFR.
            </p>
            <button
              type="button"
              phx-click="create"
              data-test="create-account"
              class="w-full px-4 py-3 bg-surface-overlay hover:bg-surface-overlay text-text-primary rounded-full border border-border-control transition-colors cursor-pointer"
            >
              Get your @name
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
