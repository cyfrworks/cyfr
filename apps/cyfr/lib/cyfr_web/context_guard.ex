# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.ContextGuard do
  @moduledoc """
  The one guard a retained console context passes before it is acted on.

  A console socket, a nested view, a component, a task a page started and
  an open stream all hold a `Sanctum.Context` that was established once
  and then kept. Its authority is only as current as its `validated_at`.
  This module is where every such holder asks for a current one: a
  context validated within the freshness bound (`Sanctum.Caller.fresh?/1`)
  is used as it is, and any other is revalidated from the store
  (`Sanctum.Caller.revalidate_session/1`) before the work runs. A standing
  announcement — sessions revoked, this session invalidated, the focused
  athanor archived — revalidates at once, whatever
  the context's age. Announcements are the prompt path; the bound is the
  backstop for one that never arrives.

  The surfaces:

    * `on_mount(:instance, …)` — every LiveView, public ones too: a
      LiveView's signed session names the CYFR it was rendered for
      (`"view_instance"`, `view_session/1`), and a mount at any other CYFR
      is refused before anything is read. The endpoint's secret is the
      server's and not a CYFR's, so the signature alone cannot tell them
      apart. A connected view joins `CyfrWeb.LiveInstances` under its
      opening. `:protected` runs the same check first.
    * `on_mount(:protected, …)` — routed and nested LiveViews. It
      establishes the cookie's session at the entry the page came in by
      (`entry/1`; a nested view takes the one its parent hands it),
      subscribes to the standing
      announcements, and only then revalidates, so a revocation between
      establishing and subscribing is still read. It attaches hooks that
      run the rule before every `handle_event`, `handle_info` and (for a
      root view) `handle_params`.
    * `guard/2` — a LiveComponent's `handle_event` and `update`, which no
      view hook sees.
    * `check/1` — a bare context: the catalog adapter, a task, a
      per-request read.
    * `refocus/2` — a view that moves its focus to another athanor.
    * `capture/1` and `deliver/3` — a task's result, delivered only to the
      tenant and focus it was computed for.
    * `watch/2`, `standing/2` and `unwatch/1` — a long-lived stream.

  Refusals: a session that no longer stands (`:unauthenticated`,
  `:not_standing`) sends the person to sign in, told why when a
  retirement's announcement named this page's session
  (`Cyfr.Bus.Session.reasons/0`: denied, a device removed, signed out), and
  told only that the sign-in ended otherwise (another of the person's
  sessions named, or none, as when the page finds it gone first), a focus that no longer
  stands (`:not_member`) sends them to the root, and a store that cannot
  answer (`:unavailable`) halts the action with "try again shortly" —
  never a success and never a sign-out. A remote person whose identity
  could not be confirmed fresh (`:identity_stale`) is paused the same
  way: the action halts with the refusal's own sentence and the person
  stays signed in on the page. A mount, which has no page to stay on,
  shows the sentence where it lands, and the session stands. A page's own
  message that arrives during such a pause is held back and handed to the
  page, in order, once a revalidation succeeds (`page_message/2`).

  A session is good only at the address it was made at
  (`Sanctum.Caller.establish/3`): every cookie this module reads is read
  with the entry of its request, so a cookie from the other address
  signs in nobody.

  A context this module establishes — a mounted console's, and a
  per-request read's (`authenticate/2`) — is a person acting on an
  interactive surface: it carries the origin `interactive`
  (`Prima.Origin`), which revalidation and refocusing keep. The console
  decides it; nothing a request carries names another.
  """

  import Phoenix.Component, only: [assign: 3, assign_new: 3]

  require Prima.TestSeam

  alias Cyfr.Bus.{AthanorArchived, CallerInvalidated, Session}
  alias Phoenix.LiveView
  alias Phoenix.LiveView.Socket
  alias Sanctum.{Caller, Context}

  require Logger

  # The Plug session key the sign-in writes the Sanctum session token under.
  @session_key :sanctum_session_token

  # The key a LiveView's signed session names the CYFR it was rendered for
  # under. Never `"instance"`: on a connected mount LiveView merges the
  # cookie's session with the signed one, the signed one's keys winning,
  # and the cookie's `"instance"` is the CYFR that issued its sign-in
  # (`CyfrWeb.SessionCookie`), which a signed key of that name would
  # replace.
  @view_instance "view_instance"

  # Every holder's forced recheck — a component that found its context
  # refused, a stream's periodic tick — is this one message.
  @recheck {__MODULE__, :recheck}

  # A deadline-bounded stream revalidates at least this often, whether or
  # not an announcement reached it.
  @stream_recheck_ms :timer.seconds(30)

  # How many of a page's own messages the guard holds back while its
  # context cannot be confirmed (`page_message/2`); past it the page ends
  # and its client joins it again, as a reconnect does.
  @held_bound 128

  @unavailable "Your session could not be checked just now. Try again shortly."
  @focus_lost "That athanor is no longer open to you."
  @identity_stale Prima.Refusal.message(:identity_stale)
  @identity_gone Prima.Refusal.message(:identity_gone)

  @typedoc "Why a retained context was refused."
  @type refusal :: Caller.revalidation_refusal()

  @typedoc """
  What a deferred result was computed under: the tenant, and when that
  context was last validated.
  """
  @type tag :: {String.t() | nil, DateTime.t() | nil}

  @typedoc """
  A stream's standing watch (`watch/2`): the context it holds and the
  recheck's cadence and timer.
  """
  @type watch :: %{
          context: Context.t(),
          every: pos_integer(),
          timer: reference()
        }

  @doc "The Plug session key holding the Sanctum session token."
  @spec session_key() :: atom()
  def session_key, do: @session_key

  @doc "The message that makes a holder revalidate now, whatever its context's age."
  @spec recheck_message() :: {module(), :recheck}
  def recheck_message, do: @recheck

  # ---------------------------------------------------------------------------
  # LiveViews
  # ---------------------------------------------------------------------------

  @doc """
  The signed session's part that names the CYFR a LiveView is rendered
  for: a live session's `session:` (`{CyfrWeb.ContextGuard, :view_session,
  []}`, called with the request) and every nested view's session
  (`view_session/1` with the parent's instance) carry it, and
  `on_mount/4` compares it with the CYFR the mount is at.
  """
  @spec view_session(Plug.Conn.t() | Prima.Instance.t()) :: %{String.t() => String.t()}
  def view_session(%Plug.Conn{} = conn), do: view_session(CyfrWeb.Ingress.instance!(conn))
  def view_session(%Prima.Instance{id: id}), do: %{@view_instance => id}

  @doc """
  `on_mount` for every LiveView. `:instance` refuses a view whose signed
  session names another CYFR than the one it mounts at (`view_session/1`)
  and registers a connected one in `CyfrWeb.LiveInstances`; `:protected`,
  for every protected LiveView, routed or nested, does the same first.

  A nested view names the page's athanor in its session as `"athanor_id"`
  and is established focused on it. The connected mount subscribes to the
  standing announcements before it revalidates, and the context it
  assigns is the revalidated one.
  """
  def on_mount(:instance, _params, session, socket) do
    socket = mounted_instance(socket, session)

    case admit_view(socket, session) do
      :ok -> {:cont, socket}
      :refused -> {:halt, refuse_view(socket)}
    end
  end

  def on_mount(:protected, _params, session, socket) do
    socket = mounted_instance(socket, session)

    case admit_view(socket, session) do
      :ok -> protected_mount(socket, session)
      :refused -> {:halt, refuse_view(socket)}
    end
  end

  # A view rendered for another CYFR: compared by the CYFR's id, never its
  # activation, so a page open across a restart rejoins. Connected, it
  # joins the live registry under the opening it serves.
  defp admit_view(socket, %{@view_instance => id}) do
    case socket.assigns.instance do
      %Prima.Instance{id: ^id} = instance ->
        if LiveView.connected?(socket),
          do: :ok = CyfrWeb.LiveInstances.register(:view, instance)

        :ok

      _another ->
        :refused
    end
  end

  defp admit_view(_socket, _session), do: :refused

  # This CYFR's root renders the page afresh, with a session of its own.
  defp refuse_view(socket) do
    Logger.info("[CyfrWeb.ContextGuard] refused a view rendered for another CYFR")
    LiveView.redirect(socket, to: "/")
  end

  defp protected_mount(socket, session) do
    instance = socket.assigns.instance
    token = CyfrWeb.SessionCookie.token(session, instance)

    # A view acts at its listener's entry (`mounted_entry/2`).
    socket =
      socket
      |> assign(:request_entry, mounted_entry(socket, session))
      |> assign(:request_peer, mounted_peer(socket, session))

    # The mount slides the session when it is due, on Sanctum's own task
    # pool (`Sanctum.Caller.establish/3`), never on this process.
    case Caller.establish(instance, token,
           focus: session["athanor_id"],
           entry: socket.assigns.request_entry,
           peer: socket.assigns.request_peer
         ) do
      {:ok, ctx} ->
        case admit(socket, ctx) do
          {:ok, socket} -> {:cont, attach(socket)}
          {:error, reason} -> {:halt, refuse_mount(socket, reason)}
        end

      {:error, refusal} ->
        {:halt, refuse_mount(socket, refusal)}
    end
  end

  # A mount that cannot stand has no page to stay on. A paused identity
  # keeps its session: the person is told why on the page they land on,
  # and nothing signs them out.
  defp refuse_mount(socket, :identity_stale) do
    socket
    |> LiveView.put_flash(:error, @identity_stale)
    |> LiveView.redirect(to: mount_refusal(:identity_stale))
  end

  # An account gone signs its person out for good, told why.
  defp refuse_mount(socket, :identity_gone) do
    socket
    |> LiveView.put_flash(:error, @identity_gone)
    |> LiveView.redirect(to: mount_refusal(:identity_gone))
  end

  defp refuse_mount(socket, refusal), do: LiveView.redirect(socket, to: mount_refusal(refusal))

  defp admit(socket, ctx) do
    if LiveView.connected?(socket) do
      Prima.LoggerContext.set_request_id(socket.id)
      subscribe(ctx)

      with {:ok, fresh} <- Caller.revalidate_session(ctx),
           do: {:ok, put_context(socket, fresh)}
    else
      {:ok, put_context(socket, ctx)}
    end
  end

  defp attach(socket) do
    socket =
      socket
      |> LiveView.attach_hook(__MODULE__, :handle_event, &on_event/3)
      |> LiveView.attach_hook(__MODULE__, :handle_info, &on_info/2)

    # Only a view mounted at the router has params of its own; LiveView
    # refuses the hook on any other (a nested view, an isolated mount).
    if routed?(socket),
      do: LiveView.attach_hook(socket, __MODULE__, :handle_params, &on_params/3),
      else: socket
  end

  # The console's admission path: a person on an interactive surface.
  defp interactive(%Context{} = ctx), do: %{ctx | origin: :interactive}

  defp routed?(%Socket{parent_pid: parent, router: router}),
    do: is_nil(parent) and not is_nil(router)

  defp on_event(_event, _params, socket), do: proceed(socket)
  defp on_params(_params, _uri, socket), do: proceed(socket)

  # Announcements about this caller revalidate now; announcements about
  # anyone else are consumed here, as the gate's own traffic.
  defp on_info(%Session{kind: :revoked, user_id: user_id} = notice, socket) do
    case socket.assigns[:context] do
      %Context{user_id: ^user_id} = ctx -> settle(socket, :halt, why(notice, ctx))
      _ -> {:halt, socket}
    end
  end

  defp on_info(%CallerInvalidated{session_key: key}, socket) do
    if caller?(socket, &(&1.session_token_hash == key)),
      do: settle(socket, :halt),
      else: {:halt, socket}
  end

  defp on_info(%AthanorArchived{athanor_id: athanor_id}, socket) do
    if caller?(socket, &(&1.athanor_id == athanor_id)),
      do: settle(socket, :halt),
      else: {:halt, socket}
  end

  defp on_info(%Session{kind: :created}, socket), do: {:halt, socket}
  defp on_info(@recheck, socket), do: settle(socket, :halt)

  defp on_info({__MODULE__, :say, sentence}, socket),
    do: {:halt, LiveView.put_flash(socket, :error, sentence)}

  defp on_info(message, socket), do: page_message(message, socket)

  # A page's own message runs only under a confirmed context, and one the
  # freshness rule refuses with the page still standing (a pause:
  # `:identity_stale`, `:unavailable`) is held back, not lost: a task's
  # end or answer has no second copy. Once one is held, every later one
  # joins it in order; after a revalidation succeeds they are handed
  # back one at a time, each sent to the page again as itself
  # (`release/1`), and each runs the rule again when it comes back.
  # Nothing held runs while the context is unconfirmed, and what is held
  # goes with the socket.
  defp page_message(message, socket) do
    case held(socket) do
      {[], _out} ->
        case proceed(socket) do
          {:cont, socket} -> {:cont, socket}
          {:halt, socket} -> {:halt, hold(socket, [message])}
        end

      {[^message | rest], true} ->
        case proceed(socket) do
          {:cont, socket} -> {:cont, socket |> put_held({rest, false}) |> release()}
          {:halt, socket} -> {:halt, put_held(socket, {[message | rest], false})}
        end

      {queue, out} ->
        socket = hold(socket, queue ++ [message], out)
        if out, do: {:halt, socket}, else: settle(socket, :halt)
    end
  end

  defp held(socket), do: Map.get(socket.private, :context_guard_held, {[], false})
  defp put_held(socket, held), do: LiveView.put_private(socket, :context_guard_held, held)

  defp hold(socket, queue, out \\ false) do
    if length(queue) > @held_bound, do: exit({:shutdown, :held_back})
    put_held(socket, {queue, out})
  end

  # The first message held, handed back once nothing else of the queue is.
  defp release(socket) do
    case held(socket) do
      {[next | _] = queue, false} ->
        send(self(), next)
        put_held(socket, {queue, true})

      _none_or_out ->
        socket
    end
  end

  # A retirement's reason belongs to the sessions it names: a page whose
  # own session is among them is told it; any other that finds its session
  # gone, which expired or ended unannounced, says only that it ended.
  defp why(%Session{reason: reason, session_keys: keys}, %Context{session_token_hash: key}),
    do: if(is_binary(key) and key in keys, do: reason, else: :ended)

  defp caller?(socket, fun) do
    case socket.assigns[:context] do
      %Context{} = ctx -> fun.(ctx)
      _ -> false
    end
  end

  # The freshness rule: a fresh context goes on as it is.
  defp proceed(socket) do
    case socket.assigns[:context] do
      %Context{} = ctx -> if Caller.fresh?(ctx), do: {:cont, socket}, else: settle(socket, :cont)
      _ -> {:cont, socket}
    end
  end

  # Revalidate now. `continue` is what a success does with the message;
  # `why` is what a retirement's announcement said ended sessions, nil
  # when none did.
  defp settle(socket, continue, why \\ nil) do
    case socket.assigns[:context] do
      %Context{} = ctx ->
        case Caller.revalidate_session(ctx) do
          {:ok, fresh} -> {continue, socket |> put_context(fresh) |> release()}
          {:error, reason} -> {:halt, refuse(socket, reason, why)}
        end

      _ ->
        {continue, socket}
    end
  end

  # The session itself went: the person is told why on the sign-in page,
  # by the retirement the announcement named for this page's session, or,
  # with no such announcement (it expired, or the revalidation came
  # first), only that it ended. Only a page whose own session went says
  # it, so no one is told anything of another's.
  defp refuse(socket, reason, why) when reason in [:unauthenticated, :not_standing] do
    socket
    |> LiveView.put_flash(:error, Prima.Refusal.message({:session_ended, why || :ended}))
    |> LiveView.redirect(to: refusal_path(reason))
  end

  defp refuse(socket, reason, _why), do: refuse(socket, reason)

  defp refuse(socket, :unavailable), do: LiveView.put_flash(socket, :error, @unavailable)

  # A paused identity is no sign-out: the person stays on the page, told
  # why, and acts again once their identity is confirmed fresh.
  defp refuse(socket, :identity_stale), do: LiveView.put_flash(socket, :error, @identity_stale)

  defp refuse(socket, :not_member) do
    socket
    |> LiveView.put_flash(:error, @focus_lost)
    |> LiveView.redirect(to: refusal_path(:not_member))
  end

  defp refuse(socket, :identity_gone) do
    socket
    |> LiveView.put_flash(:error, @identity_gone)
    |> LiveView.redirect(to: refusal_path(:identity_gone))
  end

  @doc """
  Put a context the page narrowed to another athanor on the socket.

  `focused` has already passed the focus authorization
  (`Sanctum.Context.focus/2`). On a connected socket a move to another
  athanor is revalidated before it is assigned, since the context it was
  derived from may be older than the bound.
  """
  @spec refocus(Socket.t(), Context.t()) :: {:ok, Socket.t()} | {:error, refusal()}
  def refocus(%Socket{} = socket, %Context{} = focused) do
    moved? = focus_of(socket.assigns[:context]) != focus_of(focused)

    if LiveView.connected?(socket) and moved? do
      with {:ok, fresh} <- Caller.revalidate_session(focused),
           do: {:ok, put_context(socket, fresh)}
    else
      {:ok, put_context(socket, focused)}
    end
  end

  defp focus_of(%Context{athanor_id: athanor_id}), do: athanor_id
  defp focus_of(_), do: nil

  # Every context a socket holds is the console's, so it carries the
  # console's origin whichever path put it there: a mount, a refocus or
  # a revalidation.
  defp put_context(socket, %Context{} = ctx) do
    ctx = interactive(ctx)
    Prima.LoggerContext.set_from_context(ctx)

    socket
    |> assign(:context, ctx)
    |> recheck_at_deadline(ctx)
  end

  # A session that ends at a deadline unless its device slides it (a
  # protected device's unlock, `Sanctum.DeviceUnlock`) is rechecked at
  # that instant, so a mounted page never outlives it unasked: the recheck
  # reads the slid deadline and arms the next, or refuses an ended one.
  defp recheck_at_deadline(socket, %Context{credential_deadline: %DateTime{} = deadline}) do
    if LiveView.connected?(socket) do
      case socket.assigns[:context_deadline] do
        {^deadline, _timer} ->
          socket

        held ->
          if held, do: Process.cancel_timer(elem(held, 1))
          wait = max(DateTime.diff(deadline, DateTime.utc_now(), :millisecond), 0) + 1

          assign(
            socket,
            :context_deadline,
            {deadline, Process.send_after(self(), @recheck, wait)}
          )
      end
    else
      socket
    end
  end

  defp recheck_at_deadline(socket, %Context{}), do: socket

  # ---------------------------------------------------------------------------
  # Components
  # ---------------------------------------------------------------------------

  @doc """
  Run a LiveComponent callback on a current context.

  A component's `handle_event` and `update` run without the view's hooks,
  so each one that acts on `assigns.context` runs inside this, as every
  `deliver/3` does: a context still fresh goes on unread, and a stale one
  is read once more, so the callback gets the socket with a current
  context, or it does not run. A refused context is handed to the view,
  which redirects (`recheck_message/0`); a store that cannot answer says
  so, and a component's sentence is handed to its view to show, as a
  component's own flash is shown only with a redirect. Refused, the
  answer is `{:noreply, socket}` — an `update` reshapes it.
  """
  @spec guard(Socket.t(), (Socket.t() -> result)) :: result | {:noreply, Socket.t()}
        when result: term()
  def guard(%Socket{} = socket, fun) when is_function(fun, 1) do
    case socket.assigns[:context] do
      %Context{} = ctx ->
        case check(ctx) do
          {:ok, ^ctx} ->
            fun.(socket)

          {:ok, fresh} ->
            fun.(assign(socket, :context, fresh))

          {:error, :unavailable} ->
            {:noreply, say(socket, @unavailable)}

          {:error, :identity_stale} ->
            {:noreply, say(socket, @identity_stale)}

          {:error, _refused} ->
            send(self(), @recheck)
            {:noreply, socket}
        end

      _ ->
        fun.(socket)
    end
  end

  # LiveView shows a component's flash only when the component also
  # redirects, so a component's refusal is handed to its view, on the same
  # process, whose hook shows it (`on_info/2`).
  defp say(%Socket{assigns: %{myself: %Phoenix.LiveComponent.CID{}}} = socket, sentence) do
    send(self(), {__MODULE__, :say, sentence})
    socket
  end

  defp say(socket, sentence), do: LiveView.put_flash(socket, :error, sentence)

  # ---------------------------------------------------------------------------
  # Bare contexts
  # ---------------------------------------------------------------------------

  # A view's CYFR, assigned as `:instance`: the one its request or its
  # socket's connect was admitted for (`CyfrWeb.Ingress.instance/1`). A
  # nested view's dead render carries no connect info, and takes its
  # parent's, which was rendered in the same request.
  defp mounted_instance(%Socket{} = socket, session) do
    case CyfrWeb.Ingress.instance(socket) || untagged_instance(socket, session) do
      %Prima.Instance{} = instance ->
        assign(socket, :instance, instance)

      nil ->
        assign_new(socket, :instance, &unadmitted!/0)
    end
  end

  @spec unadmitted!() :: no_return()
  defp unadmitted!, do: raise(ArgumentError, "no CYFR was admitted for this view")

  # `Phoenix.LiveViewTest` joins a nested view with no connect info at all,
  # where every transport carries the CYFR its connect was admitted for: a
  # test build reads such a child as at the open CYFR that issued the
  # session the test client hands it (`CyfrWeb.SessionCookie`). A release
  # never reads this.
  defp untagged_instance(%Socket{parent_pid: parent} = socket, session) when is_pid(parent) do
    if LiveView.connected?(socket) and LiveView.get_connect_info(socket, :x_headers) == nil do
      Prima.TestSeam.value(nil, fn -> issuer(session) end)
    end
  end

  defp untagged_instance(%Socket{}, _session), do: nil

  defp issuer(%{"instance" => id}) when is_binary(id) do
    case Cyfr.Instances.fetch(id) do
      {:ok, instance} -> instance
      :error -> nil
    end
  end

  defp issuer(_session), do: nil

  # A root view's entry is its listener's tag. A nested view is handed its
  # parent's in the session the server signs for it (`"entry"`, from the
  # parent's `:request_entry`): its static render runs inside its parent's
  # request and reads no connect info, so it takes that one; connected, it
  # runs on a transport of its own, whose tag is its entry, and a child
  # whose transport is at another entry than its parent's has none, and is
  # refused.
  defp mounted_entry(%Socket{parent_pid: nil} = socket, _session), do: entry(socket)

  defp mounted_entry(%Socket{} = socket, %{"entry" => signed})
       when signed in [:loopback, :proxy, :tunnel] do
    cond do
      not LiveView.connected?(socket) -> signed
      transport_entry(socket, signed) == signed -> signed
      true -> nil
    end
  end

  defp mounted_entry(%Socket{}, _session), do: nil

  # A view's tunnel peer, as its entry is read: a root view's from its
  # transport, a nested view's from its parent's session (`"peer"`), and
  # once connected also its own transport's, which must be the parent's.
  defp mounted_peer(%Socket{parent_pid: nil} = socket, _session), do: peer(socket)

  defp mounted_peer(%Socket{} = socket, %{"peer" => signed})
       when is_binary(signed) or is_nil(signed) do
    cond do
      not LiveView.connected?(socket) ->
        signed

      LiveView.get_connect_info(socket, :x_headers) == nil ->
        Prima.TestSeam.value(nil, fn -> signed end)

      peer(socket) == signed ->
        signed

      true ->
        nil
    end
  end

  defp mounted_peer(%Socket{}, _session), do: nil

  # `Phoenix.LiveViewTest` joins a nested view with no connect info at all,
  # where every transport carries its listener's tag: a test build reads
  # such a child as at its parent's entry. A release never reads this.
  defp transport_entry(socket, signed) do
    case entry(socket) do
      nil -> Prima.TestSeam.value(nil, fn -> untagged_child(socket, signed) end)
      tagged -> tagged
    end
  end

  defp untagged_child(socket, signed),
    do: if(LiveView.get_connect_info(socket, :x_headers) == nil, do: signed)

  @doc """
  The listener a root LiveView's request came in by (`Sanctum.ClientIp`),
  read from its connect info's `x-cyfr-ingress` header: the static
  render's request and the live socket both carry the listener's own tag.
  A nested view's entry is its parent's, which the parent hands it in its
  session as `"entry"`, and once connected also its own transport's
  (`on_mount/4`).
  """
  @spec entry(Socket.t()) :: Sanctum.entry() | nil
  def entry(%Socket{} = socket),
    do:
      Sanctum.ClientIp.ingress_from_connect_info(%{
        x_headers: LiveView.get_connect_info(socket, :x_headers)
      })

  @doc """
  The tunnel peer a root LiveView's request came through
  (`Sanctum.ClientIp.peer_from_connect_info/1`), read from its connect
  info as its entry is, or `nil` off the tunnel entry.
  """
  @spec peer(Socket.t()) :: Sanctum.ClientIp.peer() | nil
  def peer(%Socket{} = socket),
    do:
      Sanctum.ClientIp.peer_from_connect_info(%{
        x_headers: LiveView.get_connect_info(socket, :x_headers)
      })

  @doc """
  The freshness rule for a context with no socket around it: `{:ok, ctx}`
  as it is while fresh, else the revalidated context or its refusal.
  """
  @spec check(Context.t()) :: {:ok, Context.t()} | {:error, refusal()}
  def check(%Context{} = ctx) do
    if Caller.fresh?(ctx), do: {:ok, ctx}, else: Caller.revalidate_session(ctx)
  end

  @doc """
  Establish the session behind the request's browser cookie for a
  per-request read, at the entry the request came in by
  (`Sanctum.ClientIp.ingress/1`), focused on `athanor_id` when one is
  given, and hold it to the freshness rule. Answers the context or
  `Sanctum.Caller`'s refusal.
  """
  @spec authenticate(Plug.Conn.t(), String.t() | nil) ::
          {:ok, Context.t()} | {:error, Caller.refusal()}
  def authenticate(%Plug.Conn{} = conn, athanor_id \\ nil) do
    instance = CyfrWeb.Ingress.instance!(conn)
    token = CyfrWeb.SessionCookie.token(conn, instance)

    with {:ok, ctx} <-
           Caller.establish(instance, token,
             focus: athanor_id,
             entry: Sanctum.ClientIp.ingress(conn),
             peer: Sanctum.ClientIp.peer(conn)
           ),
         {:ok, ctx} <- check(interactive(ctx)) do
      Prima.LoggerContext.set_from_context(ctx)
      {:ok, ctx}
    end
  end

  # ---------------------------------------------------------------------------
  # Deferred results
  # ---------------------------------------------------------------------------

  @doc """
  What a task started now is computed under: the tenant, and when that
  context was validated. The task sends it back with its result, for
  `deliver/3`.
  """
  @spec capture(Socket.t() | Context.t()) :: tag()
  def capture(%Socket{assigns: assigns}), do: capture(Map.get(assigns, :context))

  def capture(%Context{} = ctx), do: {ctx.athanor_id, ctx.validated_at}
  def capture(_none), do: {nil, nil}

  @doc """
  Deliver a deferred result to the socket only if its context stands
  (`guard/2`) and the result was computed for the tenant and focus the
  socket works in now; otherwise it is dropped and the callback answers
  `{:noreply, socket}`, or the guard's refusal. An async answer, to a view
  or a component, passes none of the view's hooks, and this is where its
  standing is checked. A message has passed the view's hook: a context
  still fresh here is not read again; one gone stale since the hook is
  read once more, and a delivery whose standing cannot then be confirmed
  is dropped, as an event arriving at that instant is refused.
  """
  @spec deliver(Socket.t(), tag(), (Socket.t() -> result)) :: result | {:noreply, Socket.t()}
        when result: term()
  def deliver(%Socket{} = socket, {athanor_id, _validated_at}, fun)
      when is_function(fun, 1) do
    guard(socket, fn socket ->
      case socket.assigns[:context] do
        %Context{athanor_id: ^athanor_id} -> fun.(socket)
        _ -> discard(socket)
      end
    end)
  end

  defp discard(socket) do
    Logger.debug("[CyfrWeb.ContextGuard] dropped a result computed under another focus")
    {:noreply, socket}
  end

  # ---------------------------------------------------------------------------
  # Streams
  # ---------------------------------------------------------------------------

  @doc """
  Watch `ctx`'s standing for a stream opened by the calling process:
  subscribe to the standing announcements and arm the periodic recheck,
  every thirty seconds unless `every:` (milliseconds) says otherwise.
  Every stream that watches must `unwatch/1` the watch it holds last
  when it ends.
  """
  @spec watch(Context.t(), keyword()) :: watch()
  def watch(%Context{} = ctx, opts \\ []) do
    every = Keyword.get(opts, :every, @stream_recheck_ms)
    :ok = Cyfr.Bus.subscribe_standing(ctx.instance)
    %{context: ctx, every: every, timer: arm(every)}
  end

  @doc """
  Whether `message` is one `standing/2` reads, for a stream whose
  `receive` takes nothing else it does not own.
  """
  defguard standing_message(message)
           when is_struct(message, Session) or is_struct(message, CallerInvalidated) or
                  is_struct(message, AthanorArchived) or
                  message == @recheck

  @doc """
  What a message a watching stream received means for it:

    * `{:ok, watch}` — a standing announcement or the recheck, and the
      context still stands (revalidated when it was about this caller);
    * `{:refused, reason}` — the stream ends with its refusal;
    * `:ignore` — not a standing message at all.
  """
  @spec standing(term(), watch()) :: {:ok, watch()} | {:refused, refusal()} | :ignore
  # The recheck is the timer's own message, so the timer is spent; the next
  # one is armed only for a context that still stands, and a refused stream
  # ends with no recheck left behind.
  def standing(@recheck, watch) do
    with {:ok, watch} <- revalidate(watch), do: {:ok, %{watch | timer: arm(watch.every)}}
  end

  def standing(%Session{kind: :revoked, user_id: user_id}, %{context: ctx} = watch),
    do: if(ctx.user_id == user_id, do: revalidate(watch), else: {:ok, watch})

  def standing(%CallerInvalidated{session_key: key}, %{context: ctx} = watch),
    do: if(ctx.session_token_hash == key, do: revalidate(watch), else: {:ok, watch})

  def standing(%AthanorArchived{athanor_id: athanor_id}, %{context: ctx} = watch),
    do: if(ctx.athanor_id == athanor_id, do: revalidate(watch), else: {:ok, watch})

  def standing(%Session{kind: :created}, watch), do: {:ok, watch}
  def standing(_message, _watch), do: :ignore

  @doc "End a watch: unsubscribe, disarm, and drop a recheck already queued."
  @spec unwatch(watch()) :: :ok
  def unwatch(%{context: ctx, timer: timer}) do
    Process.cancel_timer(timer)
    :ok = Cyfr.Bus.unsubscribe_standing(ctx.instance)

    receive do
      @recheck -> :ok
    after
      0 -> :ok
    end
  end

  defp revalidate(%{context: ctx} = watch) do
    case Caller.revalidate_session(ctx) do
      {:ok, fresh} -> {:ok, %{watch | context: fresh}}
      {:error, reason} -> {:refused, reason}
    end
  end

  defp arm(every), do: Process.send_after(self(), @recheck, every)

  # ---------------------------------------------------------------------------
  # Announcements and refusals
  # ---------------------------------------------------------------------------

  # Every announcement that can end a context's standing
  # (`Cyfr.Bus.subscribe_standing/1`). The archive and invalidation topics
  # are the CYFR's, so a move to another athanor needs no new
  # subscription; each holder filters for its own caller.
  defp subscribe(%Context{instance: instance}), do: Cyfr.Bus.subscribe_standing(instance)

  defp refusal_path(:not_member), do: "/"
  defp refusal_path(_session_refused), do: "/login"

  # A mount that cannot establish: back through the door, told why when
  # the reason is theirs to know. A nested view's page focus refused is
  # the focus lost.
  defp mount_refusal(:unavailable), do: "/login?error=unavailable"
  defp mount_refusal(:identity_stale), do: "/login"
  defp mount_refusal(:no_athanor), do: "/login?error=no_athanor"
  defp mount_refusal(reason) when reason in [:not_member, :archived, :not_found], do: "/"
  defp mount_refusal(_refused), do: "/login"
end
