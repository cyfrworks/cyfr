# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LoginLive do
  @moduledoc """
  The sign-in page, and the return every request this CYFR mints comes
  back to.

  **Sign in with your account**, or **Create your account**: this CYFR
  mints a sign-in request bound to this browser, by its session's forgery
  token (`Sanctum.SignIn.request/4`), and the page sends the browser to the
  account pages with it (`account:hop`, the system layer's hop), at the
  sign page or the new-account page. Minting
  is bounded per address, one bound for the whole server whichever CYFR
  the page is at, before anything else is read; an
  opening that does not hold the lease mints nothing.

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
  shows its short code with the way on: approve it in Your devices, in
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
  stands, as `session_caller/4` reads it, to CYFR with that sentence as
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
  (`session_caller/1`); a session ended meanwhile records nothing and
  goes to the sign-in.

  A CYFR with no person yet offers nothing but the way to set up. A
  browser whose session stands (`session_caller/4`, read at mount) is told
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

  alias PrismWeb.Ops

  # Requests per address: the page is reached over the LiveView socket,
  # which passes no rate-limit plug, so this is its per-address bound, one
  # for the whole server whichever CYFR the page is at, before any
  # directory is read.
  @starts 30
  @window_ms 60_000
  @ticket_ttl_ms 60_000
  @not_owner "This server is not accepting sign-ins right now. Try again in a moment."
  @lost "This browser no longer holds the sign-in you began here, or a newer one replaced " <>
          "it, so nobody was signed in. Begin again below."
  @unavailable "The server could not sign you in just now. Try again."
  @rate_limited "Too many sign-ins from here. Try again in a minute."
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
    bindings = bindings(session, instance)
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
     |> assign(:signed_in, match?({:ok, _}, session_caller(instance, bindings, entry, peer)))
     # `connect_info` is readable only here, so the address a request is
     # charged to is captured at mount and carried.
     |> assign(:client_ip, PrismWeb.AuthHelpers.socket_client_ip(socket))
     # The browser and system the session it signs in records.
     |> assign(:user_agent, if(connected?(socket), do: get_connect_info(socket, :user_agent)))
     |> assign(:page_title, "Sign in")
     |> assign(:set_up, set_up?(instance))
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

  # Every binding this browser's session cookie holds. The session is
  # held by its row key (`Sanctum.Session.token_hash/1`), never its token,
  # since a socket's assigns print in its crash reports; a cookie another
  # CYFR issued holds none here (`CyfrWeb.SessionCookie.token/2`).
  defp bindings(session, instance) do
    token = CyfrWeb.SessionCookie.token(session, instance)

    [{:browser, session["_csrf_token"]}] ++
      if(is_binary(token) and token != "",
        do: [{:session, Sanctum.Session.token_hash(token)}],
        else: []
      )
  end

  @impl true
  def handle_event("sign_in", _params, socket), do: {:noreply, hop(socket, :sign)}
  def handle_event("create", _params, socket), do: {:noreply, hop(socket, {:new, nil})}

  # Only what the page holds is used; the event's parameters are not read.
  # The terms' version shown is recorded for the person whose session
  # still stands, and the way on is their Registry page.
  def handle_event("registered_seen", _params, %{assigns: %{registered: %{} = done}} = socket) do
    %{instance: instance, bindings: bindings, entry: entry, peer: peer} = socket.assigns

    case session_caller(instance, bindings, entry, peer) do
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

      Prima.RateLimiter.check({:sign_in, socket.assigns.client_ip}, @starts, @window_ms) != :ok ->
        {:error, @rate_limited}

      true ->
        case Sanctum.SignIn.request(
               socket.assigns.instance,
               :sign_in,
               {:browser, socket.assigns.browser_binding},
               page: page,
               entry: socket.assigns.entry
             ) do
          {:ok, %{url: url}} -> {:ok, url}
          {:error, reason} -> {:error, sentence(reason)}
        end
    end
  end

  defp answered(socket, {:ok, %{purpose: :sign_in, session_token: token}}) do
    ticket =
      mint_ticket(
        socket.assigns.instance,
        token,
        socket.assigns.browser_binding,
        socket.assigns.entry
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
        if match?({:ok, _}, session_caller(instance, bindings, entry, peer)),
          do: {:error, :signed_in_already},
          else: refused

      # A confirmation's answer that changed nothing (`answer/4` refuses
      # only a `:confirm` request held here `:not_pending`), come back to
      # a browser whose session still stands: the person is signed in and
      # was not signing in, so they go to CYFR with the sentence.
      {:error, :not_pending} = refused ->
        if match?({:ok, _}, session_caller(instance, bindings, entry, peer)),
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
    with {:ok, ctx} <- session_caller(instance, bindings, entry, peer),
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

  # The caller a registry signature completes under: the session its
  # request was bound to, read from the store when the answer arrives, as
  # a holder of a session's row key reads it (`Sanctum.Session.load_by_hash/3`),
  # then established at this page's entry, through the console's door
  # (`Prima.Via`), and held to the person's standing as a session is.
  defp session_caller(instance, bindings, entry, peer) do
    with {:session, hash} <- List.keyfind(bindings, :session, 0, {:error, :unauthenticated}),
         {:ok, stored} <- stored_session(instance, hash),
         {:ok, ctx} <-
           Sanctum.Caller.establish_context(stored, entry: entry, peer: peer, via: :screen) do
      Sanctum.Caller.revalidate_session(ctx)
    end
  end

  defp stored_session(instance, hash) do
    case Sanctum.Session.load_by_hash(instance, hash, :screen) do
      {:ok, ctx} -> {:ok, ctx}
      {:error, :invalid_session} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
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
      "This browser's passkey is not on your account yet: it waits for approval. Approve " <>
        "its code in Your devices, in the CYFR app or on your CYFR box's screen. With " <>
        "neither, press Sign in with your account and add a passkey with your recovery code."

  defp sentence(:too_many_waiting),
    do:
      "Too many browsers already ask to add a passkey to this account. Each is forgotten " <>
        "five minutes after it was asked: try again then."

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
  defp mint_ticket(instance, token, browser_binding, entry) do
    ticket = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    Arca.Cache.put(
      PrismWeb.PasskeyController.ticket_key(instance, ticket),
      %{session_token: token, browser_binding: browser_binding, entry: entry},
      @ticket_ttl_ms
    )

    ticket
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
      class="min-h-screen flex items-center justify-center bg-gray-950"
      data-account-directory={Sanctum.directory_url()}
    >
      <div class="max-w-md w-full space-y-8">
        <div class="text-center">
          <p class="text-sm text-indigo-300/70 uppercase tracking-[0.3em] mb-4">
            Dear Alchemist&hellip;
          </p>
          <h1 class="text-3xl md:text-4xl font-extrabold tracking-tight text-indigo-200/80 leading-tight">
            Welcome to <span class="text-indigo-300">CYFR</span>,<br /> your secure personal foundry.
          </h1>
        </div>

        <div class="flex items-start gap-3">
          <img
            src={~p"/images/logo.jpg"}
            alt="Aqua"
            class="h-10 w-10 rounded-full shrink-0 mt-1 ring-2 ring-indigo-400/30"
          />
          <div class="flex-1 min-w-0">
            <div class="text-[10px] text-indigo-300/60 tracking-wider mb-1.5">Aqua</div>
            <div class="relative bg-gray-900 rounded-lg rounded-tl-none px-4 py-3">
              <div class="absolute -left-2 top-3 w-0 h-0 border-t-[6px] border-t-transparent border-b-[6px] border-b-transparent border-r-[8px] border-r-gray-900">
              </div>
              <p class="text-sm text-gray-300 leading-relaxed">
                <span class="font-semibold text-white">Aqua</span>, your trusted assistant,
                is at your service&mdash;ready to forge your brilliance into reality.
              </p>
            </div>
          </div>
        </div>

        <%!-- The system layer's hop to the account pages, and the return
              that hands this page the answer in the fragment. --%>
        <div id="account-return" phx-hook="SystemLayer" data-account="return" hidden></div>

        <div class="bg-gray-900 rounded-lg shadow-xl p-8 space-y-4">
          <%!-- A refusal is said whether or not the CYFR has a person yet. --%>
          <div
            :if={@error && !@checking && !@confirmed && !@registered}
            role="alert"
            data-test="sign-in-error"
            class="rounded-lg bg-red-900/50 border border-red-800 px-4 py-3 text-sm text-red-300"
          >
            {@error}
            <.link :if={@signed_in_already} navigate={~p"/"} class="underline">Go to CYFR</.link>
          </div>

          <%!-- Not drawn while an answer is checked: a first person's
                sign-in comes back here, and its check's line and outcome
                stand alone. --%>
          <div :if={!@set_up and !@checking} data-test="not-set-up" class="space-y-3">
            <h2 class="text-lg font-medium text-white text-center">This CYFR is not set up yet</h2>
            <p class="text-sm text-gray-300 leading-relaxed">
              Its first person sets it up, and administers it, by opening its setup link, or
              by pressing Open CYFR in the CYFR app that set it up.
            </p>
            <p data-test="setup-link-where" class="text-sm text-gray-300 leading-relaxed">
              At the computer CYFR runs on, <code class="text-gray-100">cyfr up</code>
              prints its setup link for a browser; a hosted CYFR's comes from its host.
            </p>
            <p data-test="setup-over-ssh" class="text-sm text-gray-300 leading-relaxed">
              Over SSH, <code class="text-gray-100">cyfr up</code>
              prints a link for the CYFR app alone: open that one in the app. For a browser,
              <code class="text-gray-100">cyfr access browser</code>
              lists the ways; run it again with the one you pick, such as <code class="text-gray-100">cyfr access browser tailnet</code>, and it prints the
              setup link for your browser.
            </p>
          </div>

          <p
            :if={@checking}
            role="status"
            data-test="answer-checking"
            class="text-sm text-gray-300 text-center"
          >
            Checking what you signed. You will see the answer when it comes.
          </p>

          <div :if={@registered} data-test="registered" class="space-y-4">
            <p
              role={if @registered.failed?, do: "alert", else: "status"}
              data-test="registry-done"
              class={["text-sm", if(@registered.failed?, do: "text-red-300", else: "text-gray-200")]}
            >
              <.said_line id="registry-done" line={@registered.message} />
            </p>
            <dl :if={@registered.record} data-test="dns-record" class="space-y-3 text-sm">
              <div
                :for={
                  {label, text} <- [
                    {"Name", @registered.record.name},
                    {"Value", @registered.record.value}
                  ]
                }
                class="space-y-1"
              >
                <dt class="text-xs text-gray-400">{label}</dt>
                <dd class="flex items-center gap-2">
                  <code class="min-w-0 flex-1 break-all rounded bg-gray-800 px-2 py-2 text-xs text-gray-100">{text}</code>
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
              class="rounded-lg bg-gray-800 border border-gray-700 px-4 py-3 text-sm text-gray-200"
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
              class="block w-full text-center px-4 py-3 bg-indigo-900/60 hover:bg-indigo-900 text-white rounded-lg border border-indigo-700 transition-colors cursor-pointer"
            >
              Continue
            </button>
          </div>

          <div :if={@confirmed} role="status" data-test="confirmed" class="space-y-2 text-center">
            <h2 class="text-lg font-medium text-white">Confirmed</h2>
            <p class="text-sm text-gray-300">
              This tab closes by itself. If it stays open, close it: the page that asked goes on.
            </p>
          </div>

          <div
            :if={@signed_in and @set_up and !@checking and !@confirmed and !@registered}
            role="status"
            data-test="signed-in"
            class="space-y-4 text-center"
          >
            <p class="text-sm text-gray-200">This browser is signed in to this CYFR.</p>
            <.link
              navigate={~p"/"}
              class="block w-full px-4 py-3 bg-indigo-900/60 hover:bg-indigo-900 text-white rounded-lg border border-indigo-700 transition-colors"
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
              class="rounded-lg bg-gray-800 border border-gray-700 px-4 py-3 text-sm text-gray-200"
            >
              {@notice}
            </p>

            <div
              :if={@waiting}
              role="status"
              data-test="passkey-waiting"
              class="rounded-lg border border-indigo-700 px-4 py-3 text-sm text-gray-300 space-y-2"
            >
              <p class="font-medium text-white">Approve this browser's passkey</p>
              <p>
                In the CYFR app or on your CYFR box's screen, open Your devices, check that it
                shows the code
                <span class="font-mono text-white" data-test="passkey-code">{@waiting}</span>
                and approve it. Then sign in below with your passkey. If nobody approves it
                within five minutes it is forgotten, and nothing is added.
              </p>
            </div>

            <h2 class="text-lg font-medium text-white text-center">Sign in to continue</h2>

            <button
              type="button"
              phx-click="sign_in"
              data-test="sign-in"
              class="flex items-center justify-center gap-3 w-full px-4 py-3 bg-indigo-900/60 hover:bg-indigo-900 text-white rounded-lg border border-indigo-700 transition-colors cursor-pointer"
            >
              Sign in with your account
            </button>
            <button
              type="button"
              phx-click="create"
              data-test="create-account"
              class="w-full px-4 py-3 bg-gray-800 hover:bg-gray-700 text-white rounded-lg border border-gray-700 transition-colors cursor-pointer"
            >
              Create your account
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
