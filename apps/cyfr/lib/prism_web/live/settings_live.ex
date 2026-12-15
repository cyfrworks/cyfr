# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive do
  @moduledoc """
  Settings: the person's name and identifier, the keys on their account
  and their sessions here, their lite/dev preference, and, for a platform
  admin, the door, the invitations to this CYFR and the platform settings.

  Every change is an operation through the gate.

    * **Your name** — the identity card (`PrismWeb.IdentityCard`): the
      person's name and their account's identifier. A person with no name
      recorded here types the name their account holds, which is recorded
      once cyfr.run says it is theirs (`session.name`). The account itself,
      its keys and its recovery code, are the account pages'.
    * **Keys on your account** — every key of the person's account, as
      its log lists them (`session.list`): a passkey by its maker and when
      it was added ("Apple Passwords passkey, added 8 Nov 2026, 09:00
      GMT+8"), a device by the name its terminal or box gave here, and under each
      key the person's sessions here that it signed, by browser and
      system, when signed in and last seen, each with one **Sign out**
      that ends that session alone (`session.end`), the session this page
      stands on included, which then leaves the page. A sign-out is a
      session's, never a key's: removing a key is the account pages', and
      the card links there.
    * **API Keys** — a link to API Keys, where the person's own programs
      and scripts get a key to call CYFR as them.
    * **Decisions about the host** — for the platform administrator, the
      gate's decisions no athanor holds (`decision.list_global`), each
      opened whole (`decision.get_global`).
    * **Invitation links** — the invitations `invitation.list` answers
      the person (every one to the platform administrator, a person's own
      to anyone else), a thread's among them, each by the name it offers,
      the CYFR app a private one admits (`app_code`), the thread it
      names, its state and expiry, and, while pending,
      revoked (`invitation.revoke`). The administrator also makes one
      naming no thread (`invitation.create` with no `thread_id`),
      offering an optional name and, for someone who uses the CYFR app,
      this CYFR's link to send them first, with a copy control
      (`Sanctum.Link.link/1`), and the request their app shows, whose
      code and check the form shows as it is typed
      (`PrismWeb.CoreComponents.request_check/1`, as a shared thread's
      invite form does) for the administrator to compare with the app's
      screen: the link is shown once with a copy control, naming whom it
      is for and the installation it admits, and with a sentence when it
      opens only on this computer (`local_only`), until that invitation is
      revoked. A CYFR with no private address, a hosting machine's, can
      have no link: its form says so and offers no app's request.
    * **Server allowlist** — for the platform administrator: each entry,
      with **Remove** on all but an administrator's own allow, which the
      door never removes; an allow or a deny by name, a deny asked to be
      confirmed only once the door reads its value as an entry
      (`Sanctum.Door.entry/3`) and its name names an account, else refused
      at once in the door's words. A deny and a removal are asked in the
      door's own words (`PrismWeb.Ops.asked/2`), and each change shows the
      door's answer as it gives it: what it did, or its refusal, which
      says what was written when some of it was.
    * **Installations of the CYFR app** — for the platform administrator,
      every installation on this CYFR's device list, whoever's
      (`pairing.installs`), each by its person, its code and the path its
      connection takes now, in the words the person's own Devices use
      (`PrismWeb.SystemLayer.Pairing.path_words/1`). A read that fails
      says so, never that there is none.
    * **Memory use** — for the platform administrator, who used what memory
      (`Opus.memory/2`, `:everyone`): each machine's numbers, with how much
      of its use the holders' rows account for where they account for
      less, and what holds it now, in order of person,
      kind and name, then each UTC day's use by person, kind and name, as
      its average over the time measured, its most at once and that time,
      its processor time, and how often it was ended for memory (`PrismWeb.MemoryWords.used/1`,
      `ended/1`), the newest seven days first and seven more at a time,
      never a thread or content; a narrow window stacks each day's row.
      It is read again every poll
      (`Prima.LocusPool.poll_ms/0`) and before more days are shown, so a
      mark taken away shows nothing more. The endpoints that have not
      answered are said under the machines in one sentence, each as the
      service it is, never as a machine; a read that
      fails says memory use cannot be read, never that nothing reported.
    * **Where each person's programs run** — for the platform administrator,
      above the invitations, one of four sentences from the same read
      (`Opus.Memory`'s `programs_wall`): a small computer of their own, as
      the programs' machine's keeper decided at its start; a space of
      their own because it lacks what that needs, or because a first one
      does not fit its memory; or, while that machine has not answered
      within the record's bound, that CYFR has not heard from it and
      takes the programs to run in a space of their own. With no programs
      service there is no section.
    * **Remove disk** — in the allowlist, for a platform administrator, on
      each deny that names a person of this CYFR (`door.list`'s `person`):
      the removal of that person's disk, their files in /work, every
      program's folder and those programs' sign-ins, while their athanor
      is archived (`programs.remove_disk`). It asks a fresh
      confirmation through the system layer, whose sheet says what goes,
      that it cannot be undone and what a snapshot brings back; it runs
      off the event, since its answer can take minutes, one at a time, and
      once confirmed the row says the removal is under way. Its answer is the operation's
      own sentence: done and still finishing as notices, a refusal as an
      error, and an answer that did not come as a warning, never as done
      and never as failed.
    * **Administrators** — in the allowlist, for a platform administrator:
      the people carrying the mark, another person made an administrator
      (`door.mark_admin`) and a mark taken away (`door.clear_admin`), never
      the last one, each asking a fresh confirmation through the system
      layer in the door's words, and the page asks nothing of its own.
    * **Setting up this CYFR** — at `?setup=1`, where Aqua's setup sends
      an administrator who has not seen it, a guided order over controls
      that exist, for a person whose row carries the mark when it opens
      (never the session's remembered capability); opening it writes
      `admin_setup_seen` in their `users.prefs`. Its first step lists the
      person's own keys the store would share, the newest first
      (`vault.list`, `share.list`), and opens the system layer's sharing
      sheet for one at the setup's preset (`PrismWeb.SystemLayer.Share`);
      the others link to the invitations, the allowlist and the
      administrators, say how people come in by what this CYFR has now (a
      browser address, its link connected) and what `cyfr access` and
      `cyfr backup` do. It
      is closed and opened again from the page.

  The refusals each change can meet are shown as the refusal's own
  sentence. A list that could not be read (the allowlist, its requests,
  the invitations, the platform settings, the host's decisions) says so
  with the refusal's sentence, never that there is none. Every time is shown in the one form a person reads a time, in
  their own zone (`time[data-local]`, which the page's `LocalTimes` hook
  rewrites), but the memory record's, which keeps UTC days.

  The identity card's controls carry its own `data-test` names, and this
  page's `keys`, `keys-scope`, `keys-account`, `key` (with `data-kid`),
  `session` (with `data-id`), `session-end`; `invite-cyfr`, `invitation-create`, `invitation-new`,
  `invitation-local`, `invitation-link`, `invitation-copy`, `invitation-for`, `invitation-app`,
  `invitation-check`, `invitation-check-value`, `invitation-name`, `invitation-bound`,
  `invitation-server-link`, `invitation-server-link-copy` and `invitation-revoke`;
  `door-remove`;
  `installs`, `installs-none`, `installs-unread`, `install-person`, `install-code` and
  `install-path` (with `data-path`);
  `setup`, `setup-open`, `setup-close`, `setup-key`, `setup-key-share`, `setup-no-key`,
  `setup-not-own`, `setup-unread` and `setup-reach-how`.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  alias Phoenix.LiveView.JS
  alias PrismWeb.{IdentityCard, MemoryWords, SystemLayer}
  alias PrismWeb.SystemLayer.Share

  # How many of the record's days the memory table shows at once, and adds each time.
  @memory_days 7

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.requests(actor))
    end

    if connected?(socket) and socket.assigns.context.platform_admin do
      Cyfr.Bus.subscribe_global(socket.assigns.context.instance, Cyfr.Bus.platform_notify())
      Cyfr.Bus.subscribe_global(socket.assigns.context.instance, Cyfr.Bus.settings_changed())
      send(self(), :memory)
    end

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:active_nav, "settings")
      |> assign(:system_status, nil)
      |> assign(:log_stats, %{total: 0, errors: 0, avg_duration_ms: 0, error_rate: 0.0})
      |> assign(:door_entries, [])
      |> assign(:door_requests, [])
      |> assign(:admins, [])
      |> assign(:admin_identifiers, MapSet.new())
      |> assign(:door_value, "")
      |> assign(:door_note, "")
      |> assign(:removing_disk, nil)
      |> assign(:invitations, [])
      # Each link made gives the invitation form new inputs, so the browser
      # keeps nothing typed into the last ones.
      |> assign(:invitation_form, 0)
      |> assign(:installs, {:ok, []})
      # The invitation just made, shown once: its id, link, whether it
      # opens only on this computer, the name it offers and the
      # installation it is bound to.
      |> assign(:new_invitation, nil)
      # What is typed into the invitation form, which the form draws back
      # as its inputs' values: LiveView puts a changed input it had locked
      # back as the page drew it once the input has lost focus, so an
      # input drawn empty would take back text typed just before. The
      # request's code and check show beside it (`request_check/1`).
      |> assign(:invitation_typed, %{"name" => "", "request" => ""})
      |> assign(:server_link, Sanctum.Link.link(socket.assigns.context.instance))
      # The link reaches a CYFR at its private address, so one with none, a
      # hosting machine's, has no link and never will.
      |> assign(:linkable?, Sanctum.private_address(socket.assigns.context.instance) != nil)
      |> assign(:platform_settings, [])
      |> assign(:host_decisions, [])
      # Each list that could not be read, by its name, with the sentence
      # the page says in its place: never shown as none.
      |> assign(:unread, %{})
      |> assign(:host_decision, nil)
      # Who used what memory (`Opus.memory/2`, `:everyone`): `:unread`
      # until the first read answers, `:unreadable` when the last failed;
      # and how many of its days the table shows.
      |> assign(:memory, :unread)
      |> assign(:memory_shown, @memory_days)
      |> assign(:settings_revision, nil)
      |> assign(:mode, Prism.Mode.default(socket.assigns.context))
      |> assign(:loading, true)
      |> assign(:identifier, nil)
      |> assign(:name, socket.assigns.context.namespace)
      |> assign(:name_error, nil)
      |> assign(:keys, nil)
      |> assign(:account_page, nil)
      |> assign(:keys_error, nil)
      |> assign(:setup, false)
      |> assign(:setup_keys, {:listed, []})

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :setup, params["setup"] == "1" and setup_open?(socket))

    # Paint first — the system-status load probes the registry.
    if connected?(socket), do: send(self(), :load)
    {:noreply, socket}
  end

  # Opening the administrator's setup once is what Aqua's setup stops
  # offering it on (`users.prefs`' `admin_setup_seen`).
  defp setup_open?(socket) do
    case setup_standing(socket) do
      {:ok, user} ->
        if connected?(socket), do: setup_seen(socket.assigns.context.instance, user)
        true

      :none ->
        false
    end
  end

  # Whether the person may use the administrator's setup: they carry the
  # mark as their row reads now (`Sanctum.Tenancy.revalidate/1`), never by
  # the session's remembered capability. Asked when it opens and again at
  # each of its acts, so a mark taken away while it is open closes it.
  defp setup_standing(%{assigns: %{context: %Sanctum.Context{user_id: user_id} = ctx}})
       when is_binary(user_id) do
    with {:ok, %Sanctum.Context{platform_admin: true}} <- Sanctum.Tenancy.revalidate(ctx),
         {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, user_id) do
      {:ok, user}
    else
      _not_an_administrator -> :none
    end
  end

  defp setup_standing(_socket), do: :none

  defp setup_still_open(%{assigns: %{setup: true}} = socket),
    do: assign(socket, :setup, match?({:ok, _user}, setup_standing(socket)))

  defp setup_still_open(socket), do: socket

  defp setup_seen(instance, user) do
    case Sanctum.Tenancy.Users.put_prefs(instance, user, %{"admin_setup_seen" => true}) do
      {:ok, _user} ->
        :ok

      {:error, reason} ->
        Logger.warning("[SettingsLive] admin_setup_seen was not written: #{inspect(reason)}")
    end
  end

  @impl true
  def handle_event("setup_share", %{"id" => id}, %{assigns: %{setup: true}} = socket) do
    socket = setup_still_open(socket)

    case {socket.assigns.setup, Enum.find(listed(socket.assigns.setup_keys), &(&1.id == id))} do
      {false, _key} ->
        {:noreply,
         put_flash(socket, :error, "You no longer administer this CYFR, so nothing was done.")}

      {true, %{shared: false} = key} ->
        SystemLayer.show(SystemLayer.layer_id(), Share.prompt(key, Share.threads(socket), :setup))
        {:noreply, socket}

      {true, _shared_or_unlisted} ->
        {:noreply, socket}
    end
  end

  def handle_event("setup_share", _params, socket), do: {:noreply, socket}

  def handle_event("door_form_changed", params, socket) do
    {:noreply,
     socket
     |> assign(:door_value, Map.get(params, "value", socket.assigns.door_value))
     |> assign(:door_note, Map.get(params, "note", socket.assigns.door_note))}
  end

  # The entry rides in `door`, never `value`: for a click LiveView sends
  # the element's own `value` under that key, a button's being empty, so
  # an entry carried there would reach CYFR as nothing.
  #
  # An allow and a deny are each asked only once the door reads the value
  # as an entry, as the change itself reads it (`Sanctum.Door.entry/3`): a
  # value of no kind the change takes, or a name that names no account, is
  # refused at once in the door's words, before anything is asked. The
  # name is resolved once, here, and the press carries what it resolved,
  # so the change acts on the account it asked about.
  def handle_event(event, %{"door" => value} = params, socket)
      when event in ["door_allow", "door_deny"] do
    effect = String.replace_prefix(event, "door_", "")

    case Sanctum.Door.entry(socket.assigns.context.instance, value, effect) do
      {:ok, _kind, resolved, _label} ->
        {:noreply,
         SystemLayer.ask(
           socket,
           Map.merge(PrismWeb.Ops.asked(Prima.OperationName.name("door", effect), value), %{
             label: String.capitalize(effect),
             event: "door_change",
             params: %{
               "effect" => effect,
               "door" => value,
               "note" => params["note"],
               "resolved" => resolved
             }
           })
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not change the allowlist: #{error_message(reason)}")}
    end
  end

  def handle_event(
        "door_change",
        %{"effect" => effect, "door" => value, "note" => note, "resolved" => resolved},
        socket
      )
      when effect in ["allow", "deny"],
      do:
        door_call(socket, Prima.OperationName.name("door", effect), %{
          "value" => value,
          "note" => note,
          "resolved" => resolved
        })

  def handle_event("ask_door_remove", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.door_entries, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      entry ->
        {:noreply,
         SystemLayer.ask(
           socket,
           Map.merge(PrismWeb.Ops.asked("door.remove", entry_name(entry)), %{
             label: "Remove",
             event: "door_remove",
             params: %{"id" => id, "effect" => entry.effect}
           })
         )}
    end
  end

  # The press removes the entry its sheet was drawn for: that id while it
  # is still the effect the sheet showed (`Sanctum.Door.Store.remove/3`).
  def handle_event("door_remove", %{"id" => id, "effect" => effect}, socket) do
    door_call(socket, "door.remove", %{"id" => id, "effect" => effect})
  end

  def handle_event("door_remove_disk", _params, %{assigns: %{removing_disk: {_, _, _}}} = socket),
    do: {:noreply, socket}

  def handle_event("door_remove_disk", %{"person" => person}, socket),
    do: {:noreply, remove_disk(socket, person)}

  # More days are shown only from a read that answers now: the
  # administrator's standing is read again with it.
  def handle_event("memory_more", _params, socket) do
    socket = read_memory(socket)

    if is_map(socket.assigns.memory),
      do: {:noreply, update(socket, :memory_shown, &(&1 + @memory_days))},
      else: {:noreply, socket}
  end

  def handle_event("admin_mark", %{"person" => person}, socket),
    do: marking(socket, "mark_admin", String.trim(person))

  def handle_event("admin_clear", %{"id" => user_id}, socket),
    do: marking(socket, "clear_admin", user_id)

  def handle_event("door_resolve", %{"id" => id, "decision" => decision}, socket) do
    door_call(socket, "door.resolve", %{"id" => id, "decision" => decision})
  end

  # The name the person's account holds, recorded once cyfr.run says so.
  def handle_event("identity_name", %{"name" => name}, socket) when is_binary(name) do
    case call_tool(socket, "session.name", %{"name" => name}) do
      {:ok, %{name: recorded}} ->
        {:noreply, socket |> assign(:name, recorded) |> assign(:name_error, nil)}

      {:error, reason} ->
        {:noreply, assign(socket, :name_error, error_message(reason))}
    end
  end

  # An invitation to this CYFR, naming no thread: the administrator's. With
  # the request the newcomer's CYFR app shows, it is a private invitation,
  # bound to that installation and sent as this CYFR's link.
  def handle_event("invitation_create", params, socket) do
    args =
      params
      |> Map.take(["name", "request"])
      |> Map.new(fn {key, value} -> {key, String.trim(to_string(value))} end)
      |> Map.reject(fn {_key, value} -> value == "" end)

    case call_tool(socket, "invitation.create", args) do
      {:ok, %{invitation_url: link, invitation: invitation} = answer} ->
        {:noreply,
         socket
         |> assign(:new_invitation, %{
           id: invitation.id,
           link: link,
           local: Map.get(answer, :local_only, false),
           name: invitation[:name],
           app: request_code(args["request"])
         })
         |> assign(:invitation_typed, %{"name" => "", "request" => ""})
         |> update(:invitation_form, &(&1 + 1))
         |> assign(:server_link, Sanctum.Link.link(socket.assigns.context.instance))
         |> load_invitations()}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:invitation_typed, Map.take(params, ["name", "request"]))
         |> put_flash(:error, "Could not create the link: #{error_message(reason)}")}
    end
  end

  # What is typed into the invitation form, read as it is typed.
  def handle_event("invitation_form_changed", params, socket),
    do: {:noreply, assign(socket, :invitation_typed, Map.take(params, ["name", "request"]))}

  # A revoked invitation's link, shown since it was made, goes with it.
  def handle_event("ask_invitation_revoke", %{"id" => id}, socket) do
    named =
      case Enum.find(socket.assigns.invitations, &(&1.id == id)) do
        %{name: name} when is_binary(name) -> "for " <> name
        invitation -> "into " <> invitation_place(invitation)
      end

    {:noreply,
     SystemLayer.ask(
       socket,
       Map.merge(PrismWeb.Ops.asked("invitation.revoke", named), %{
         label: "Revoke link",
         event: "invitation_revoke",
         params: %{"id" => id}
       })
     )}
  end

  def handle_event("invitation_revoke", %{"id" => id}, socket) do
    case call_tool(socket, "invitation.revoke", %{"invitation_id" => id}) do
      {:ok, %{message: message}} ->
        {:noreply,
         socket
         |> update(:new_invitation, &if(match?(%{id: ^id}, &1), do: nil, else: &1))
         |> load_invitations()
         |> put_flash(:info, message)}

      # The owner's sentence alone (a link used meanwhile says so), and the
      # list read again, so a link that is no longer pending offers no Revoke.
      {:error, reason} ->
        {:noreply, socket |> load_invitations() |> put_flash(:error, error_message(reason))}
    end
  end

  def handle_event("host_decision", %{"id" => call_id}, socket) do
    case call_tool(socket, "decision.get_global", %{"call_id" => call_id}) do
      {:ok, %{decision: decision}} -> {:noreply, assign(socket, :host_decision, decision)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("host_decision_close", _params, socket),
    do: {:noreply, assign(socket, :host_decision, nil)}

  # A change is made against the store revision the card was drawn at,
  # which its form carries, so an administrator who saved since is not
  # overwritten: the write is refused in the owner's words and the card
  # lists again.
  def handle_event("setting_save", %{"key" => key, "value" => value} = params, socket) do
    args = %{"key" => key, "value" => value, "revision" => drawn(params)}
    setting_call(socket, "settings.set", args, "#{key} saved.")
  end

  def handle_event("setting_reset", %{"key" => key} = params, socket) do
    args = %{"key" => key, "revision" => drawn(params)}
    setting_call(socket, "settings.reset", args, "#{key} reset to its default.")
  end

  # ---- keys on your account ----------------------------------------------------

  # One session of the person's own, signed out at once; the one this page
  # stands on included, after which the page's guard lets it go.
  def handle_event("session_end", %{"id" => id}, socket) do
    case call_tool(socket, "session.end", %{"session_id" => id}) do
      {:ok, _ended} ->
        {:noreply, socket |> load_keys() |> put_flash(:info, "Signed out.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Sign out: #{error_message(reason)}")}
    end
  end

  def handle_event("set_mode", %{"mode" => mode}, socket) when mode in ["lite", "dev"] do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        # Show storage errors without closing the settings page.
        case Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"mode" => mode}) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:mode, mode)
             |> assign(:ui_mode, mode)
             |> put_flash(:info, "Mode saved.")}

          {:error, reason} ->
            Logger.warning("[SettingsLive] could not save mode: #{inspect(reason)}")
            {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Could not save the preference.")}
    end
  end

  # A share the setup's sheet made: the setup's keys are read again.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_report("share-" <> _entry_id, :confirmed, socket),
    do:
      {:noreply, socket |> setup_still_open() |> load_setup_keys() |> put_flash(:info, "Shared.")}

  def system_layer_report("share-" <> _entry_id, _outcome, socket), do: {:noreply, socket}
  def system_layer_report(_prompt_id, _outcome, _socket), do: :pass

  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:marking, action, person}, _tool, _args, socket),
    do: marking(socket, action, person)

  def system_layer_repeat({:remove_disk, person}, _tool, _args, socket),
    do: {:noreply, remove_disk(socket, person)}

  defp denied_name(socket, person) do
    Enum.find_value(socket.assigns.door_entries, fn
      %{person: ^person, name: name} -> "@" <> name
      _entry -> nil
    end)
  end

  # A removal's answer, delivered under the focus its call was made in.
  @impl true
  def handle_info({:disk_removal, tag, person, result}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        let_row_go(socket),
        tag,
        &{:noreply, disk_removed(&1, person, result)}
      )

  # A removal's call that ended before its answer reached the page leaves
  # the outcome unknown: the row is let go, and the page and its open
  # sheet are answered as the operation answers an unknown outcome. A
  # message, unlike an async answer, has passed the view's hook.
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{assigns: %{removing_disk: {person, _confirmed?, monitor}}} = socket
      ) do
    unknown = Opus.Programs.unknown_removal(denied_name(socket, person))

    {:noreply, socket |> assign(:removing_disk, nil) |> disk_removed(person, {:error, unknown})}
  end

  def handle_info(:load, socket) do
    {:noreply,
     socket
     |> load_system_status()
     |> load_log_stats()
     |> load_door()
     |> load_invitations()
     |> load_installs()
     |> load_settings()
     |> load_host_decisions()
     |> load_prefs()
     |> load_identifier()
     |> load_keys()
     |> load_setup_keys()
     |> assign(:loading, false)}
  end

  def handle_info(%Cyfr.Bus.Request{}, socket) do
    {:noreply, load_log_stats(socket)}
  end

  def handle_info(%Cyfr.Bus.Notify{athanor_id: :platform, kind: kind}, socket)
      when kind in [:allowlist_request, :allowlist_changed] do
    {:noreply, load_door(socket)}
  end

  def handle_info(%Cyfr.Bus.SettingsChanged{kind: :changed}, socket) do
    {:noreply, load_settings(socket)}
  end

  # Who used what is read again as often as CYFR asks for it.
  def handle_info(:memory, socket) do
    Process.send_after(self(), :memory, Prima.LocusPool.poll_ms())
    {:noreply, read_memory(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp load_system_status(socket) do
    case call_tool(socket, "system.status", %{}) do
      {:ok, status} -> assign(socket, :system_status, status)
      {:error, _} -> assign(socket, :system_status, %{})
    end
  end

  defp load_log_stats(socket) do
    case call_tool(socket, "call_log.stats", %{}) do
      {:ok, stats} ->
        assign(socket, :log_stats, %{
          total: stats[:total] || 0,
          errors: stats[:errors] || 0,
          avg_duration_ms: stats[:avg_duration_ms] || 0,
          error_rate: stats[:error_rate] || 0.0
        })

      _ ->
        socket
    end
  end

  # A change of the door, answered as its owner says it: what it did, or
  # its refusal, which says what was written when some of it was.
  defp door_call(socket, tool, args) do
    case call_tool(socket, tool, args) do
      {:ok, answer} ->
        {:noreply,
         socket
         |> assign(:door_value, "")
         |> assign(:door_note, "")
         |> load_door()
         |> put_flash(:info, door_said(answer, args))}

      {:error, reason} ->
        {:noreply, socket |> load_door() |> put_flash(:error, error_message(reason))}
    end
  end

  # A resolved request answers its entry or that it was dropped, and no
  # sentence of its own: the page says which of the two was pressed.
  defp door_said(%{message: message}, _args), do: message
  defp door_said(_resolved, %{"decision" => "allow"}), do: "Allowed. They can sign in now."
  defp door_said(_resolved, _rejected), do: "Request rejected. They still cannot sign in."

  # The removal of a person's disk, off the event: its answer can take
  # minutes, and one runs at a time. It carries the ask the page holds for
  # it, so a confirmed one is its repeat, and its answer is the layer's to
  # settle. The row says the disk is being removed only for that repeat:
  # the first call asks for the confirmation and sends nothing. Its answer
  # comes back as a message, and the page watches the call's process, so
  # one that ends unanswered lets the row go.
  defp remove_disk(socket, person) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    repeat = SystemLayer.repeating(socket, {:remove_disk, person})
    args = %{"person" => person}
    page = self()
    logger_metadata = Prima.LoggerContext.capture()

    {:ok, task} =
      Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
        Prima.LoggerContext.restore(logger_metadata)

        result =
          PrismWeb.Ops.run_to_end(ctx.instance, fn ->
            call_tool(ctx, "programs.remove_disk", args, repeat)
          end)

        send(page, {:disk_removal, tag, person, result})
      end)

    assign(socket, :removing_disk, {person, repeat != [], Process.monitor(task)})
  end

  defp let_row_go(%{assigns: %{removing_disk: {_person, _confirmed?, monitor}}} = socket) do
    Process.demonitor(monitor, [:flush])
    assign(socket, :removing_disk, nil)
  end

  defp let_row_go(socket), do: socket

  defp removing?({person, true, _monitor}, person), do: true
  defp removing?(_removing, _person), do: false

  # Done and still finishing are notices, an answer that did not come a
  # warning, never done and never failed, and any other refusal an error.
  defp disk_removed(socket, person, result) do
    tool = "programs.remove_disk"

    case SystemLayer.answer(socket, {:remove_disk, person}, tool, %{"person" => person}, result) do
      {:ok, %{message: message}, socket} ->
        socket |> load_door() |> put_flash(:info, message)

      {:asked, socket} ->
        socket

      {:error, reason, socket} ->
        refusal = Prima.Refusal.classify(reason)
        kind = if refusal.class == :uncertain, do: :warning, else: :error
        put_flash(socket, kind, refusal.message)
    end
  end

  # Making or unmaking an administrator needs the administrator's fresh
  # confirmation: asked for through the system layer, and repeated from
  # `system_layer_repeat/4` once confirmed.
  defp marking(socket, action, person) do
    case SystemLayer.call(
           socket,
           {:marking, action, person},
           Prima.OperationName.name("door", action),
           %{
             "person" => person
           }
         ) do
      {:ok, %{message: message}, socket} ->
        {:noreply, socket |> load_door() |> put_flash(:info, message)}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply,
         put_flash(socket, :error, "The administrators did not change: #{error_message(reason)}")}
    end
  end

  # The record as the administrator reads it now. A read that fails, a
  # person who no longer administers among them, keeps nothing of it.
  defp read_memory(socket) do
    case Opus.memory(socket.assigns.context, :everyone) do
      {:ok, %{machines: _, unanswered: _, days: _} = read} -> assign(socket, :memory, read)
      {:error, _not_read} -> assign(socket, :memory, :unreadable)
    end
  end

  # Where each person's programs run, in a person's words: the wall the
  # programs' machine's keeper decided at its start (`Opus.Memory`'s
  # `programs_wall`), and, until that machine has answered within the
  # record's bound, spaces, never the wall. Each line is its parts, a
  # command `{:code, text}`.
  defp wall_words(:given),
    do: [["Each person's programs run in a small computer of their own on this machine."]]

  defp wall_words(:lacking),
    do: [
      [
        "Each person's programs run in a space of their own on this machine, not in a small " <>
          "computer of their own."
      ],
      [
        "On a machine that can run virtual machines, ",
        {:code, "cyfr update"},
        " turns that on, and says first what it removes. If it has and this still shows, the ",
        {:code, "locus"},
        " log says why where it starts."
      ]
    ]

  defp wall_words(:no_room),
    do: [
      [
        "Each person's programs run in a space of their own on this machine, not in a small " <>
          "computer of their own: the machine has too little memory for one beside CYFR."
      ]
    ]

  defp wall_words(:unknown),
    do: [
      [
        "CYFR has not heard from this machine yet. Until it has, take each person's programs " <>
          "to run in a space of their own here, not in a small computer of their own."
      ]
    ]

  attr :part, :any, required: true

  defp wall_part(%{part: {:code, text}} = assigns) do
    assigns = assign(assigns, :text, text)
    ~H"<code>{@text}</code>"
  end

  defp wall_part(assigns), do: ~H"{@part}"

  # A machine's numbers: what is in use of what work may use, how much of
  # it the rows below account for, and what is kept ready for the next
  # run beside it. "In use" is what the machine charges its work, which
  # can exceed what the rows read for reasons the record does not carry
  # (a start's allowance, a reading gone stale, a spare runner of no
  # person's), so the page says how much the rows account for and never
  # why. Rows that account for all of it, or none (the line below says
  # so), or more (the services are asked a moment apart) add nothing.
  defp machine_use(%{used: used, work: work, floor: floor, holders: holders}) do
    listed = Enum.sum_by(holders, & &1.bytes)

    IO.iodata_to_binary([
      "In use: #{MemoryWords.in_use(%{used: used, work: work})}",
      if(holders != [] and used > listed,
        do: ", of which the work listed below uses #{MemoryWords.size(listed)} now",
        else: []
      ),
      if(floor > 0,
        do: "; #{MemoryWords.size(floor)} more is kept ready for the next run",
        else: []
      ),
      "."
    ])
  end

  defp person_name(%{name: name}) when is_binary(name), do: "@" <> name
  defp person_name(%{athanor: athanor}), do: athanor

  # The newest `shown` days of the record, every row of each.
  defp shown_days(days, shown) do
    kept = days |> Enum.map(& &1.day) |> Enum.uniq() |> Enum.take(shown) |> MapSet.new()
    Enum.filter(days, &MapSet.member?(kept, &1.day))
  end

  defp more_days?(days, shown), do: days |> Enum.map(& &1.day) |> Enum.uniq() |> length() > shown

  defp more_days_words, do: "Show #{@memory_days} more days"

  # The door is the platform admin's; everyone else sees no section.
  defp load_door(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    {entries, admins, socket} =
      case call_tool(socket, "door.list", %{}) do
        {:ok, %{entries: entries, admins: admins}} ->
          {Enum.reject(entries, &(&1.status == "requested")), admins, read(socket, :door)}

        unread ->
          {[], [], unread(socket, :door, "The allowlist", unread)}
      end

    {requests, socket} =
      case call_tool(socket, "door.requests", %{}) do
        {:ok, %{requests: requests}} -> {requests, read(socket, :door_requests)}
        unread -> {[], unread(socket, :door_requests, "The sign-in requests", unread)}
      end

    socket
    |> assign(:door_entries, entries)
    |> assign(:door_requests, requests)
    |> assign(:admins, admins)
    |> assign(:admin_identifiers, administrators(socket.assigns.context.instance, admins))
  end

  # A socket whose capability went since it read the door drops what it read.
  defp load_door(socket),
    do:
      socket
      |> read(:door)
      |> read(:door_requests)
      |> assign(
        door_entries: [],
        door_requests: [],
        admins: [],
        admin_identifiers: MapSet.new()
      )

  # A list read: whatever it failed with before is gone.
  defp read(socket, list), do: update(socket, :unread, &Map.delete(&1, list))

  # A list that could not be read, said in its place with the refusal's
  # own sentence (`answer` is the call's whole answer).
  defp unread(socket, list, what, answer) do
    reason =
      case answer do
        {:error, reason} -> reason
        other -> {:unexpected_shape, other}
      end

    update(
      socket,
      :unread,
      &Map.put(&1, list, "#{what} could not be read: #{error_message(reason)}")
    )
  end

  # The account identifiers the administrators sign in with. The door never
  # removes the allow of one (`Sanctum.Door.Store.remove/3`), so the page
  # offers no Remove on it.
  defp administrators(instance, admins) do
    for %{user_id: user_id} <- admins,
        {:ok, identifier} <- [Sanctum.Tenancy.Users.identifier(instance, user_id)],
        into: MapSet.new(),
        do: identifier
  end

  defp removable?(%{effect: "allow", kind: "identifier", value: value}, administrators),
    do: not MapSet.member?(administrators, value)

  defp removable?(_entry, _administrators), do: true

  # The invitations the person may see, newest first: every one to the
  # administrator, their own to anyone else, a thread's among them.
  defp load_invitations(socket) do
    case call_tool(socket, "invitation.list", %{}) do
      {:ok, %{invitations: invitations}} ->
        socket |> read(:invitations) |> assign(:invitations, invitations)

      unread ->
        socket
        |> unread(:invitations, "The invitations", unread)
        |> assign(:invitations, [])
    end
  end

  # Every installation on the device list with its path: the platform
  # administrator's; a read that fails is told, never shown as none.
  defp load_installs(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    installs =
      case call_tool(socket, "pairing.installs", %{}) do
        {:ok, %{installs: installs}} -> {:ok, installs}
        _unread -> :unread
      end

    assign(socket, :installs, installs)
  end

  defp load_installs(socket), do: assign(socket, :installs, {:ok, []})

  # An installation's person, by the name they hold here or their id.
  defp install_person(%{name: name}) when is_binary(name), do: "@" <> name
  defp install_person(%{user_id: user_id}), do: user_id

  # Where an invitation seats its newcomer: the thread's title to a viewer
  # seated there, a thread for anyone else, or this CYFR alone.
  defp invitation_place(%{thread_title: title}), do: title
  defp invitation_place(%{thread_id: _id}), do: "a thread"
  defp invitation_place(_none), do: "this CYFR"

  # An entry's name, as the door answers it, everyone for `*`, or, while
  # no name is known, the identifier itself.
  defp entry_name(%{kind: "wildcard"}), do: "everyone"
  defp entry_name(%{name: name}), do: "@" <> name
  defp entry_name(%{value: value}), do: value

  # Who asked for a request: the person refused at sign-in themselves, or
  # the member who invited them.
  defp asked_by(%{requested_by: by, value: by}), do: "themselves, at sign-in"
  defp asked_by(%{requested_by: nil}), do: "-"
  defp asked_by(%{asked_by_name: name}), do: "@" <> name
  defp asked_by(%{requested_by: by}), do: by

  # The revision the card was drawn at, as its form sent it; none sent is
  # none named, which the owner refuses.
  defp drawn(%{"revision" => revision}) when is_binary(revision) do
    case Integer.parse(revision) do
      {number, ""} -> number
      _not_a_revision -> revision
    end
  end

  defp drawn(_params), do: nil

  defp setting_call(socket, tool, args, ok_message) do
    args = if is_nil(args["revision"]), do: Map.delete(args, "revision"), else: args

    case call_tool(socket, tool, args) do
      {:ok, _} ->
        {:noreply, socket |> load_settings() |> put_flash(:info, ok_message)}

      {:error, reason} ->
        {:noreply,
         socket |> load_settings() |> put_flash(:error, "Settings: #{error_message(reason)}")}
    end
  end

  # The platform settings are the operator's, like the door.
  # The setup's first step: the person's own keys the store would share,
  # the newest first, each saying whether it is shared with everyone
  # already, as `{:listed, keys}`; `:not_own` outside the person's own
  # athanor, where keys are not shared, and `:unread` when they could not
  # be read.
  defp load_setup_keys(%{assigns: %{setup: true, context: ctx}} = socket) do
    with true <- PrismWeb.Athanors.own?(%{id: ctx.athanor_id}, ctx),
         {:ok, entries} <- fetch_list(socket, "vault.list", :entries),
         {:ok, shares} <- fetch_list(socket, "share.list", :shares) do
      everyone =
        for %{status: "active", audience: "everyone", entry_id: id} <- shares,
            into: MapSet.new(),
            do: id

      keys =
        entries
        |> Enum.filter(&Share.shareable?/1)
        |> Enum.sort_by(& &1.created_at, {:desc, DateTime})
        |> Enum.map(&%{id: &1.id, name: &1.name, shared: MapSet.member?(everyone, &1.id)})

      assign(socket, :setup_keys, {:listed, keys})
    else
      false ->
        assign(socket, :setup_keys, :not_own)

      {:error, message} ->
        Logger.warning("[SettingsLive] the setup's keys were not read: #{message}")
        assign(socket, :setup_keys, :unread)
    end
  end

  defp load_setup_keys(socket), do: socket

  defp listed({:listed, keys}), do: keys
  defp listed(_not_listed), do: []

  defp load_settings(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "settings.list", %{}) do
      {:ok, %{settings: settings} = listing} ->
        socket
        |> read(:settings)
        |> assign(:platform_settings, settings)
        |> assign(:settings_revision, listing.revision)

      # Nothing read now is current: no revision is kept to show or to save
      # against.
      unread ->
        socket
        |> unread(:settings, "The platform settings", unread)
        |> assign(platform_settings: [], settings_revision: nil)
    end
  end

  defp load_settings(socket), do: socket |> read(:settings) |> assign(:platform_settings, [])

  # The host's own decisions, the newest first: the administrator's.
  defp load_host_decisions(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "decision.list_global", %{"limit" => 20}) do
      {:ok, %{decisions: decisions}} ->
        socket |> read(:decisions) |> assign(:host_decisions, decisions)

      unread ->
        socket
        |> unread(:decisions, "The decisions about the host", unread)
        |> assign(:host_decisions, [])
    end
  end

  defp load_host_decisions(socket),
    do: socket |> read(:decisions) |> assign(:host_decisions, [])

  defp decision_outcome(%{"admission" => "refused"} = d),
    do: "refused: " <> (d["reason"] || d["refusal_class"] || "no reason recorded")

  defp decision_outcome(%{"completion" => completion}) when is_binary(completion), do: completion
  defp decision_outcome(_admitted), do: "admitted"

  defp setting_text(nil), do: "none"
  defp setting_text(value) when is_binary(value), do: value
  defp setting_text(value), do: to_string(value)

  defp input_text(nil), do: ""
  defp input_text(value), do: setting_text(value)

  defp source_color("environment"), do: "yellow"
  defp source_color("administrator"), do: "blue"
  defp source_color(_default), do: "gray"

  defp load_prefs(socket) do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      {:ok, user} ->
        assign(socket, :mode, Prism.Mode.mode(Sanctum.Tenancy.Users.prefs(user)["mode"], ctx))

      _ ->
        socket
    end
  end

  # ---- identity --------------------------------------------------------------

  # The account's identifier, as this CYFR's row for the person names it.
  defp load_identifier(socket) do
    case Sanctum.Tenancy.Users.identifier(
           socket.assigns.context.instance,
           socket.assigns.context.user_id
         ) do
      {:ok, identifier} -> assign(socket, :identifier, identifier)
      {:error, _unread} -> assign(socket, :identifier, nil)
    end
  end

  # ---- keys on your account ----------------------------------------------------

  defp load_keys(socket) do
    case call_tool(socket, "session.list", %{}) do
      {:ok, %{keys: keys, account_page: page}} ->
        assign(socket, keys: keys, account_page: page, keys_error: nil)

      {:error, reason} ->
        assign(socket, keys: nil, keys_error: error_message(reason))
    end
  end

  # A key as the card reads it: a passkey by its maker, a device by the
  # name it gave here.
  defp key_title(%{kind: "passkey", maker: maker}) when is_binary(maker), do: "#{maker} passkey"
  defp key_title(%{kind: "passkey"}), do: "Passkey"
  defp key_title(%{name: name}) when is_binary(name), do: name
  defp key_title(_key), do: "Device"

  defp session_title(%{browser: browser, system: system})
       when is_binary(browser) and is_binary(system),
       do: "#{browser} on #{system}"

  defp session_title(%{browser: browser}) when is_binary(browser), do: browser
  defp session_title(%{system: system}) when is_binary(system), do: system
  defp session_title(_session), do: "A session"

  # How this page's session signed in, in words: every console session
  # is an account's sign-in, a passkey's or a device's approval, in a
  # browser or in the CYFR app (`Sanctum.Session`).
  defp signed_in_with(:session), do: "your account"
  defp signed_in_with(:device), do: "a device of your account"
  defp signed_in_with(:api_key), do: "an API key"
  defp signed_in_with(_other), do: "-"

  defp services_map(nil), do: %{}
  defp services_map(services) when is_map(services), do: services
  defp services_map(_), do: %{}

  defp service_dot("ok"), do: "bg-green-400"
  defp service_dot("error"), do: "bg-red-400"
  defp service_dot("degraded"), do: "bg-yellow-400"
  defp service_dot(_), do: "bg-gray-400"

  defp format_uptime(nil), do: "-"

  defp format_uptime(seconds) when is_number(seconds) do
    cond do
      seconds >= 86400 ->
        days = div(trunc(seconds), 86400)
        hours = div(rem(trunc(seconds), 86400), 3600)
        "#{days}d #{hours}h"

      seconds >= 3600 ->
        hours = div(trunc(seconds), 3600)
        mins = div(rem(trunc(seconds), 3600), 60)
        "#{hours}h #{mins}m"

      seconds >= 60 ->
        mins = div(trunc(seconds), 60)
        secs = rem(trunc(seconds), 60)
        "#{mins}m #{secs}s"

      true ->
        "#{trunc(seconds)}s"
    end
  end

  defp format_uptime(_), do: "-"

  @impl true
  def render(assigns) do
    services = services_map(f(assigns.system_status, :services))
    mcp = f(assigns.system_status, :mcp) || %{}

    assigns =
      assigns
      |> assign(:services, services)
      |> assign(:mcp, mcp)

    ~H"""
    <div id="settings" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="Settings">
        <:actions>
          <.link
            href={~p"/auth/logout"}
            method="post"
            class="inline-flex items-center gap-2 rounded-lg px-4 py-2 text-sm font-medium bg-gray-700 text-gray-200 hover:bg-gray-600 transition-colors"
          >
            <.icon name="logout" class="h-4 w-4" /> Sign Out
          </.link>
        </:actions>
      </.page_header>

      <div :if={@loading} class="text-center text-gray-500 py-12">Loading...</div>

      <div :if={!@loading} class="space-y-6">
        <.setup_panel
          :if={@setup}
          instance={@context.instance}
          keys={@setup_keys}
          athanor_route={assigns[:athanor_route]}
        />

        <p :if={@context.platform_admin and not @setup} class="text-sm">
          <.link
            patch={PrismWeb.Focus.path(assigns[:athanor_route], "/settings?setup=1")}
            data-test="setup-open"
            class="text-blue-400 hover:underline"
          >
            Set up this CYFR for the people you let in
          </.link>
        </p>

        <.card>
          <IdentityCard.card name={@name} identifier={@identifier} error={@name_error} />
        </.card>

        <.keys_card keys={@keys} error={@keys_error} account={@account_page} />

        <%!-- System Status --%>
        <.card>
          <h3 class="text-sm font-medium text-gray-400 mb-4">System Status</h3>
          <%!-- Two to a row at every width: the page opens in a window narrower
                than the screen, and a version such as 0.6.0-alpha.19 is shown
                whole on one line. --%>
          <div class="grid grid-cols-2 gap-4">
            <div>
              <dt class="text-xs text-gray-500 uppercase">Version</dt>
              <dd data-test="version" class="text-sm text-white mt-1 font-mono whitespace-nowrap">
                {f(@system_status, :version) || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Uptime</dt>
              <dd class="text-2xl font-bold text-white mt-1">
                {format_uptime(f(@system_status, :uptime_seconds))}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">MCP Protocol</dt>
              <dd class="text-sm text-white mt-1 font-mono">
                {f(@mcp, :protocol_version) || "-"}
              </dd>
              <dd class="text-xs text-gray-500 mt-0.5">
                {f(@mcp, :tools_count) || 0} tools, {f(@mcp, :resources_count) ||
                  0} resources
              </dd>
            </div>
          </div>
        </.card>

        <%!-- Services --%>
        <.card :if={@services != %{}}>
          <h3 class="text-sm font-medium text-gray-400 mb-4">Services</h3>
          <div class="flex flex-wrap gap-x-4 gap-y-2">
            <%= for {name, status} <- Enum.sort(@services) do %>
              <span class="flex items-center gap-1.5">
                <span class={["h-2 w-2 rounded-full", service_dot(to_string(status))]} />
                <span class="text-sm text-gray-300">{name}</span>
              </span>
            <% end %>
          </div>
        </.card>

        <%!-- The person's own athanor's requests in the last hour --%>
        <.card>
          <section id="request-stats">
            <h3 class="text-sm font-medium text-gray-400 mb-1">Your requests, last hour</h3>
            <p class="text-xs text-gray-500 mb-4">
              The calls made in your own athanor in the last hour, by you, your tinctures, schedules
              and API keys, and how many failed. Each call, a failed one with its reason, is on
              <.link
                navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/activities")}
                class="underline"
                data-test="activities-link"
              >Activities</.link> (dev mode). Nobody's athanor but yours is counted here.
            </p>
            <div class="grid grid-cols-3 gap-4">
              <div>
                <dt class="text-xs text-gray-500 uppercase">Requests</dt>
                <dd class="text-2xl font-bold text-white mt-1">{@log_stats.total}</dd>
              </div>
              <div>
                <dt class="text-xs text-gray-500 uppercase">Failed</dt>
                <dd class={"text-2xl font-bold mt-1 #{if @log_stats.error_rate > 0, do: "text-red-400", else: "text-green-400"}"}>
                  {@log_stats.error_rate}%
                </dd>
              </div>
              <div>
                <dt class="text-xs text-gray-500 uppercase">Average time</dt>
                <dd class="text-2xl font-bold text-white mt-1">{@log_stats.avg_duration_ms}ms</dd>
              </div>
            </div>
          </section>
        </.card>

        <%!-- The door: who may sign in (platform admins) --%>
        <.card :if={@context.platform_admin}>
          <section id="allowlist">
            <h3 class="text-sm font-medium text-gray-400 mb-1">Server allowlist</h3>
            <p class="text-xs text-gray-500 mb-4">
              Who may sign in here. An account signs in when <code>*</code>
              or an allow names it, and a deny wins over both. Setting CYFR up and redeeming
              an invitation allow the account they admit. Allow or deny someone by their name
              (<code>@name</code>): the entry keeps the identifier that name stands for now.
              A deny stays until it is removed and ejects the person: their sessions and API
              keys here end, and their athanor is archived.
            </p>

            <p
              :if={@unread[:door_requests]}
              class="text-sm mb-4"
              role="alert"
              data-test="door-requests-unread"
            >
              {@unread[:door_requests]}
            </p>
            <div :if={@door_requests != []} class="mb-4">
              <h4 class="text-xs text-gray-500 uppercase mb-2">Requests</h4>
              <%!-- The name and the actions first, the long identifier last and left out on a phone. --%>
              <.table id="door-requests" rows={@door_requests}>
                <:col :let={r} label="Name">
                  <span data-test="door-request-name">{entry_name(r)}</span>
                </:col>
                <:col :let={r} label="Actions">
                  <div class="flex gap-2">
                    <.button
                      variant="ghost"
                      phx-click="door_resolve"
                      phx-value-id={r.id}
                      phx-value-decision="allow"
                    >
                      Allow
                    </.button>
                    <.button
                      variant="ghost"
                      phx-click="door_resolve"
                      phx-value-id={r.id}
                      phx-value-decision="reject"
                    >
                      Reject
                    </.button>
                  </div>
                </:col>
                <:col :let={r} label="Asked by">{asked_by(r)}</:col>
                <:col :let={r} label="Identifier">{r.value}</:col>
              </.table>
            </div>

            <p :if={@unread[:door]} class="text-sm py-4" role="alert" data-test="door-unread">
              {@unread[:door]}
            </p>
            <div :if={@door_entries == [] and is_nil(@unread[:door])} class="py-4">
              <.empty_state message="No entries: no account signs in here but by an invitation" />
            </div>
            <%!-- The name, its effect and the actions first, the long entry last and left out on a phone. --%>
            <.table :if={@door_entries != []} id="door-entries" rows={@door_entries}>
              <:col :let={e} label="Name">
                <span class="inline-block min-w-32" data-test="door-entry-name">{entry_name(e)}</span>
              </:col>
              <:col :let={e} label="Effect">
                <.badge color={if e.effect == "allow", do: "green", else: "red"}>{e.effect}</.badge>
              </:col>
              <:col :let={e} label="Actions">
                <.button
                  :if={removable?(e, @admin_identifiers)}
                  variant="ghost"
                  phx-click="ask_door_remove"
                  phx-value-id={e.id}
                  data-test="door-remove"
                >
                  Remove
                </.button>
                <.button
                  :if={e[:person] && is_nil(@removing_disk)}
                  variant="ghost"
                  phx-click="door_remove_disk"
                  phx-value-person={e.person}
                  data-test="door-remove-disk"
                >
                  Remove disk
                </.button>
                <span
                  :if={e[:person] && removing?(@removing_disk, e.person)}
                  class="text-sm text-gray-400"
                  data-test="door-removing-disk"
                >
                  Removing {entry_name(e)}'s disk…
                </span>
              </:col>
              <:col :let={e} label="Kind"><span class="whitespace-nowrap">{e.kind}</span></:col>
              <:col :let={e} label="Note">
                <span class="inline-block min-w-16">{e.note || "-"}</span>
              </:col>
              <:col :let={e} label="Entry">{e.value}</:col>
            </.table>

            <div id="admins" class="mt-6">
              <h4 class="text-xs text-gray-500 uppercase mb-2">Administrators</h4>
              <p class="text-xs text-gray-500 mb-2">
                The people who can change this allowlist, invite people and change the settings here.
                Making someone an administrator allows their account too. The last
                administrator always keeps the mark. Each change asks you to confirm.
              </p>
              <%!-- The administrators come with the allowlist's read: one
                   that failed is said here too, never an empty roster. --%>
              <p
                :if={@unread[:door]}
                class="text-sm text-amber-300"
                role="alert"
                data-test="admins-unread"
              >
                The administrators could not be read with it; this list shows again once the
                allowlist answers.
              </p>
              <ul class="divide-y divide-gray-800 text-sm">
                <li
                  :for={admin <- @admins}
                  class="flex items-center justify-between py-1"
                  data-test="admin"
                  data-id={admin.user_id}
                >
                  <span>{admin.shown}</span>
                  <.button
                    :if={length(@admins) > 1}
                    variant="ghost"
                    phx-click="admin_clear"
                    phx-value-id={admin.user_id}
                  >
                    Take the mark away
                  </.button>
                </li>
              </ul>
              <form id="admin-form" phx-submit="admin_mark" class="flex gap-2 items-end mt-2">
                <div class="flex-1">
                  <.input
                    name="person"
                    value=""
                    required
                    id="admin-person"
                    placeholder="@name of a person here"
                  />
                </div>
                <.button type="submit" variant="ghost">Make an administrator</.button>
              </form>
            </div>

            <form id="door-entry-form" phx-change="door_form_changed" class="mt-4 space-y-2">
              <div class="flex gap-2 items-end">
                <div class="flex-1">
                  <.input
                    name="value"
                    value={@door_value}
                    required
                    placeholder="@name, or * for everyone"
                  />
                </div>
                <div class="flex-1">
                  <.input name="note" value={@door_note} placeholder="note (optional)" />
                </div>
                <.button
                  type="button"
                  phx-click="door_allow"
                  phx-value-door={@door_value}
                  phx-value-note={@door_note}
                >
                  Allow
                </.button>
                <.button
                  type="button"
                  variant="ghost"
                  phx-click="door_deny"
                  phx-value-door={@door_value}
                  phx-value-note={@door_note}
                >
                  Deny
                </.button>
              </div>
            </form>
          </section>
        </.card>

        <%!-- Where each person's programs run, as the keeper found it (platform admins) --%>
        <.card :if={is_map(@memory) and @memory.programs_wall != nil}>
          <section id="programs-wall" data-test="programs-wall">
            <h3 class="text-sm font-medium text-gray-400 mb-1">Where each person's programs run</h3>
            <p :for={line <- wall_words(@memory.programs_wall)} class="text-sm text-gray-300">
              <.wall_part :for={part <- line} part={part} />
            </p>
          </section>
        </.card>

        <%!-- Invitation links: every one to the administrator, a person's own to anyone else --%>
        <.card :if={@context.platform_admin or @invitations != [] or @unread[:invitations]}>
          <section id="invite-cyfr" data-test="invite-cyfr">
            <h3 class="text-sm font-medium text-gray-400 mb-1">Invitation links</h3>
            <p :if={@context.platform_admin} class="text-xs text-gray-500 mb-4">
              A link makes someone new a person here, with their own athanor. Someone who
              already has a CYFR name signs in with it from the same link. It works once and
              expires after seven days. To bring someone into a thread, invite them from the
              thread; every link, a thread's too, is listed here.
            </p>
            <p
              :if={@context.platform_admin and is_nil(Sanctum.browser_address(@context.instance))}
              class="text-xs text-yellow-400 mb-4"
              data-test="invitation-form-local"
            >
              A browser opens a link made here only on this computer while this CYFR has no
              browser address: <code>cyfr access browser</code> gives it one.
            </p>
            <p :if={!@context.platform_admin} class="text-xs text-gray-500 mb-4">
              The links you made to bring someone into a thread. Each works once and expires
              after seven days.
            </p>

            <p
              :if={@unread[:invitations]}
              class="text-sm mb-4"
              role="alert"
              data-test="invitations-unread"
            >
              {@unread[:invitations]}
            </p>
            <.table :if={@invitations != []} id="invitation-rows" rows={@invitations}>
              <:col :let={i} label="Their name">
                <span data-test="invitation-name">{i[:name] || "-"}</span>
                <span
                  :if={i[:app_code]}
                  class="block text-xs text-gray-400"
                  data-test="invitation-bound"
                >
                  For CYFR app {i[:app_code]} alone
                </span>
              </:col>
              <:col :let={i} label="Into">{invitation_place(i)}</:col>
              <:col :let={i} label="State">
                <.badge color={if i[:state] == "pending", do: "green", else: "yellow"}>
                  {i[:state]}
                </.badge>
              </:col>
              <:col :let={i} label="Expires"><.local_time at={i[:expires_at]} /></:col>
              <:col :let={i} label="Actions">
                <.button
                  :if={i[:state] == "pending"}
                  variant="ghost"
                  phx-click="ask_invitation_revoke"
                  phx-value-id={i[:id]}
                  data-test="invitation-revoke"
                >
                  Revoke
                </.button>
              </:col>
            </.table>

            <form
              :if={@context.platform_admin}
              id="invitation-form"
              phx-change="invitation_form_changed"
              phx-submit="invitation_create"
              class="mt-4 flex gap-2 items-end"
            >
              <label class="flex-1 text-xs text-gray-500">
                Their name (optional)
                <.input
                  name="name"
                  value={@invitation_typed["name"]}
                  id={"invitation-name-#{@invitation_form}"}
                  placeholder="filled in on their new account page"
                />
              </label>
              <label :if={@linkable?} class="flex-1 text-xs text-gray-500">
                Their CYFR app's request (optional)
                <.input
                  name="request"
                  value={@invitation_typed["request"]}
                  id={"invitation-request-#{@invitation_form}"}
                  placeholder="cyfr-join/1/…"
                />
              </label>
              <.button type="submit" data-test="invitation-create">
                Create an invitation link
              </.button>
            </form>

            <%!-- The link just made, shown once: under the button that made it,
                  and brought to the top of the page's view, since this
                  CYFR's own link, with a Copy of its own, is below: its
                  margin is the window's height, so it never rests at the foot,
                  under the restore checklist. --%>
            <div
              :if={@new_invitation}
              id={"invitation-new-#{@new_invitation.id}"}
              data-test="invitation-new"
              role="status"
              phx-mounted={JS.dispatch("phx:reveal")}
              class="mt-4 space-y-2 scroll-mt-2 scroll-mb-[100dvh] rounded-lg border border-blue-800 p-3"
            >
              <p class="text-xs text-gray-400" data-test="invitation-for">
                Send this link to {if @new_invitation.name,
                  do: @new_invitation.name,
                  else: "the person you invite"}. It is shown only now.
              </p>
              <p :if={@new_invitation.app} class="text-xs text-gray-400" data-test="invitation-app">
                It admits their CYFR app {@new_invitation.app.code} alone, whose check is {@new_invitation.app.check}:
                they paste it into their app's <strong>Connect</strong>.
              </p>
              <p
                :if={@new_invitation.local}
                class="text-xs text-yellow-400"
                data-test="invitation-local"
              >
                This address opens only on this computer. To invite someone on another computer,
                make CYFR reachable there first with <code>cyfr access</code>.
              </p>
              <div class="flex gap-2 items-center">
                <code
                  data-test="invitation-link"
                  class="flex-1 text-xs text-gray-200 bg-gray-800 rounded px-2 py-2 break-all"
                >
                  {@new_invitation.link}
                </code>
                <.button
                  variant="ghost"
                  data-test="invitation-copy"
                  phx-click={JS.dispatch("phx:clipboard", detail: %{text: @new_invitation.link})}
                >
                  Copy
                </.button>
              </div>
            </div>

            <p
              :if={@context.platform_admin}
              class="mt-2 text-xs text-gray-500"
              data-test="invitation-name-words"
            >
              The name only fills in their new account page, and they may change it. It does not tie the link to them.
            </p>
            <.request_check
              :if={@context.platform_admin}
              request={@invitation_typed["request"]}
              class="mt-2 text-xs text-gray-300"
            />
            <p
              :if={@context.platform_admin and not @linkable?}
              class="mt-2 text-xs text-gray-500"
              data-test="invitation-no-link"
            >
              {no_link_words()}
            </p>
            <div
              :if={@context.platform_admin and @linkable?}
              class="mt-2 space-y-1 text-xs text-gray-500"
              data-test="invitation-private"
            >
              <p>
                For someone who will use the CYFR app rather than a browser: send them this
                CYFR's link first. Their app shows a request; paste it above, and the invitation
                link you get admits that app alone.
              </p>
              <div :if={@server_link} class="flex gap-2 items-center">
                <code
                  data-test="invitation-server-link"
                  class="flex-1 text-gray-200 bg-gray-800 rounded px-2 py-2 break-all"
                >
                  {@server_link}
                </code>
                <.button
                  variant="ghost"
                  data-test="invitation-server-link-copy"
                  phx-click={JS.dispatch("phx:clipboard", detail: %{text: @server_link})}
                >
                  Copy
                </.button>
              </div>
              <p :if={!@server_link} data-test="invitation-server-link-none">
                This CYFR's link is not connected yet.
              </p>
            </div>
          </section>
        </.card>

        <%!-- Every installation on the device list (platform admins) --%>
        <.card :if={@context.platform_admin}>
          <section id="installs" data-test="installs">
            <h3 class="text-sm font-medium text-white mb-1">Installations of the CYFR app</h3>
            <p class="text-xs text-gray-400 mb-2">
              Every installation on this CYFR's device list, whoever's, and how it is connected
              through the link now. Each person allows and removes their own in Your devices.
            </p>
            <%= case @installs do %>
              <% {:ok, []} -> %>
                <p class="text-sm text-gray-300" data-test="installs-none">
                  No installation is on the device list.
                </p>
              <% {:ok, installs} -> %>
                <.table id="install-rows" rows={installs}>
                  <:col :let={i} label="Person">
                    <span data-test="install-person">{install_person(i)}</span>
                  </:col>
                  <:col :let={i} label="Installation">
                    <span class="font-mono" data-test="install-code">CYFR app {i[:code]}</span>
                  </:col>
                  <:col :let={i} label="Link">
                    <span data-test="install-path" data-path={i[:path] || "none"}>
                      {PrismWeb.SystemLayer.Pairing.path_words(i[:path])}
                    </span>
                  </:col>
                </.table>
              <% :unread -> %>
                <p class="text-sm" role="alert" data-test="installs-unread">
                  The installations could not be read just now. Open Settings again shortly.
                </p>
            <% end %>
          </section>
        </.card>

        <%!-- The platform settings (platform admins) --%>
        <.card :if={@context.platform_admin and (@platform_settings != [] or @unread[:settings])}>
          <h3 class="text-sm font-medium text-gray-400 mb-1">Platform settings</h3>
          <p :if={@unread[:settings]} class="text-sm mb-4" role="alert" data-test="settings-unread">
            {@unread[:settings]}
          </p>
          <p class="text-xs text-gray-500 mb-1">
            A change reaches new and refreshed work at once, not work already in flight.
          </p>
          <p :if={@settings_revision} class="text-xs text-gray-500 mb-4" id="settings-revision">
            Store revision {@settings_revision}
          </p>
          <.table :if={@platform_settings != []} id="platform-settings" rows={@platform_settings}>
            <:col :let={s} label="Setting">
              <span class="inline-block min-w-56 font-mono">{s.key}</span>
              <span :if={s[:doc]} class="block text-xs text-gray-400" data-test="setting-doc">
                {s[:doc]}
              </span>
              <span :if={s.variable} class="block text-xs text-gray-500">{s.variable}</span>
            </:col>
            <:col :let={s} label="Value">
              <span class="inline-block min-w-16">{setting_text(s.value)}</span>
            </:col>
            <:col :let={s} label="Default">
              <span class="inline-block min-w-16">{setting_text(s.default)}</span>
            </:col>
            <:col :let={s} label="Source">
              <.badge color={source_color(s.source)}>{s.source}</.badge>
            </:col>
            <:col :let={s} label="Change">
              <span :if={s.source == "environment"} class="text-xs text-gray-500">
                set in this server's environment
              </span>
              <form
                :if={s.source != "environment"}
                id={"setting-" <> s.key}
                phx-submit="setting_save"
                class="flex flex-wrap gap-2 items-end"
              >
                <input type="hidden" name="key" value={s.key} />
                <input type="hidden" name="revision" value={@settings_revision} />
                <div class="w-28 grow"><.input name="value" value={input_text(s.value)} /></div>
                <.button type="submit" variant="ghost">Save</.button>
                <.button
                  :if={s.source == "administrator"}
                  type="button"
                  variant="ghost"
                  phx-click="setting_reset"
                  phx-value-key={s.key}
                  phx-value-revision={@settings_revision}
                >
                  Reset
                </.button>
              </form>
            </:col>
          </.table>
        </.card>

        <%!-- Where API keys are made --%>
        <.card>
          <p class="text-xs text-gray-500" data-test="api-keys-link">
            Your own programs and scripts call CYFR as you with an API key: <.link
              navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/api-keys")}
              class="underline"
            >
              API Keys
            </.link>.
          </p>
        </.card>

        <%!-- The host's own decisions, and closing an account (platform admins) --%>
        <.card :if={@context.platform_admin}>
          <section id="host-decisions">
            <h3 class="text-sm font-medium text-gray-400 mb-1">Decisions about the host</h3>
            <p class="text-xs text-gray-500 mb-4">
              What the gate admitted or refused outside every athanor: setup and the other
              calls no athanor holds. Each person's own athanor keeps its own, which only they
              read.
            </p>
            <p
              :if={@unread[:decisions]}
              class="text-sm py-2"
              role="alert"
              data-test="decisions-unread"
            >
              {@unread[:decisions]}
            </p>
            <div :if={@host_decisions == [] and is_nil(@unread[:decisions])} class="py-2">
              <.empty_state message="No decisions about the host yet" />
            </div>
            <.table :if={@host_decisions != []} id="host-decision-rows" rows={@host_decisions}>
              <:col :let={d} label="When"><.local_time at={d["inserted_at"] || ""} /></:col>
              <:col :let={d} label="Call">{d["tool"]}{if d["action"], do: "." <> d["action"]}</:col>
              <:col :let={d} label="Outcome">{decision_outcome(d)}</:col>
              <:col :let={d} label="Actions">
                <.button variant="ghost" phx-click="host_decision" phx-value-id={d["call_id"]}>
                  Open
                </.button>
              </:col>
            </.table>
            <div :if={@host_decision} id="host-decision" class="mt-4 space-y-1">
              <dl class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs">
                <%= for {field, value} <- Enum.sort(@host_decision), not is_nil(value) do %>
                  <dt class="text-gray-500">{field}</dt>
                  <dd class="text-gray-200 break-all">{to_string(value)}</dd>
                <% end %>
              </dl>
              <.button variant="ghost" phx-click="host_decision_close">Close</.button>
            </div>
          </section>
        </.card>

        <%!-- Who used what memory (platform admins) --%>
        <.card :if={@context.platform_admin}>
          <section id="memory-use" data-test="memory-use">
            <h3 class="text-sm font-medium text-gray-400 mb-1">Memory use</h3>
            <p class="text-xs text-gray-500 mb-4">
              Who used memory on this CYFR: each person's runs, builds and programs, by
              name and UTC day. No thread or content is kept.
            </p>
            <p :if={@memory == :unreadable} class="text-sm text-gray-300">
              Memory use cannot be read right now.
            </p>
            <div
              :if={is_map(@memory) and @memory.machines == [] and @memory.unanswered == []}
              class="py-2"
            >
              <.empty_state message="Nothing has reported its memory yet" />
            </div>
            <div
              :for={machine <- if(is_map(@memory), do: @memory.machines, else: [])}
              class="space-y-2 mb-4"
              data-test="memory-machine"
            >
              <h4
                :if={MemoryWords.heading(@memory, machine.machine)}
                class="text-xs text-gray-500 uppercase"
              >
                {MemoryWords.heading(@memory, machine.machine)}
              </h4>
              <p class="text-sm text-gray-300" data-test="memory-in-use">{machine_use(machine)}</p>
              <p :if={machine.holders == []} class="text-sm text-gray-300">
                {if MemoryWords.heading(@memory, machine.machine),
                  do: "No person's work uses memory on it now.",
                  else: "No person's work uses memory now."}
              </p>
              <.table
                :if={machine.holders != []}
                id={"memory-holders-" <> machine.machine}
                rows={MemoryWords.rows(machine.holders)}
              >
                <:col :let={h} label="Person">{person_name(h.person)}</:col>
                <:col :let={h} label="What">{MemoryWords.kind(h.kind)}</:col>
                <:col :let={h} label="Name">{h.name || "—"}</:col>
                <:col :let={h} label="Uses">{MemoryWords.size(h.bytes)}</:col>
              </.table>
              <p class="text-xs text-gray-500">{MemoryWords.counted(machine)}</p>
            </div>
            <p
              :if={is_map(@memory) and MemoryWords.silent(@memory.unanswered)}
              class="text-xs text-gray-500 mb-4"
              data-test="memory-unanswered"
            >
              <.timed words={MemoryWords.silent(@memory.unanswered)} />
            </p>
            <%!-- The shared table (`CoreComponents.table/1`): four columns
                 while the page holds them, every cell's words wrapping inside
                 the card; narrower, each row stacks its cells under their
                 labels. Nothing scrolls sideways. --%>
            <div :if={is_map(@memory) and @memory.days != []} id="memory-days">
              <.table id="memory-day-rows" rows={shown_days(@memory.days, @memory_shown)}>
                <:col :let={d} label="Day (UTC)">
                  <span class="whitespace-nowrap">{Date.to_iso8601(d.day)}</span>
                </:col>
                <:col :let={d} label="Person">{person_name(d.person)}</:col>
                <:col :let={d} label="What">
                  <span :if={d.name} class="block">{d.name}</span>
                  <span class={["block", d.name && "text-xs text-gray-500"]}>
                    {MemoryWords.kind(d.kind)}
                  </span>
                </:col>
                <:col :let={d} label="Used">
                  <span
                    :for={{line, at} <- Enum.with_index(MemoryWords.used(d))}
                    class={["block", at > 0 && "text-xs text-gray-500"]}
                  >
                    {line}
                  </span>
                  <span :if={MemoryWords.ended(d.ended) != []} class="block text-xs text-amber-400">
                    Ended for memory: {Enum.join(MemoryWords.ended(d.ended), "; ")}
                  </span>
                </:col>
              </.table>
            </div>
            <.button
              :if={is_map(@memory) and more_days?(@memory.days, @memory_shown)}
              variant="ghost"
              phx-click="memory_more"
              data-test="memory-more"
            >
              {more_days_words()}
            </.button>
          </section>
        </.card>

        <%!-- Preferences --%>
        <.card>
          <h3 class="text-sm font-medium text-gray-400 mb-4">Preferences</h3>
          <p id="mode-words" class="text-xs text-gray-500 mb-3">
            <span data-test="mode-lite">
              <strong>lite</strong>
              shows the pages for everyday work: Aqua, Files, Vault, Schedules, Webhooks,
              API Keys, Programs, MCP servers, Settings, Tips and Legal.
            </span>
            <span data-test="mode-dev">
              <strong>dev</strong>
              adds a side menu with the pages for building and looking closer: Executions, where
              each run's failure says why, the Compendium, Builds, Reports and more.
            </span>
            What you may do is the same in both.
          </p>
          <div class="flex items-center gap-3">
            <span class="text-sm text-gray-300">Mode</span>
            <.button
              :for={m <- ["lite", "dev"]}
              variant={if @mode == m, do: "primary", else: "ghost"}
              phx-click="set_mode"
              phx-value-mode={m}
            >
              {m}
            </.button>
          </div>
        </.card>

        <%!-- User Profile --%>
        <.card>
          <h3 class="text-sm font-medium text-gray-400 mb-4">User Profile</h3>
          <dl class="grid grid-cols-2 gap-4">
            <div>
              <dt class="text-xs text-gray-500 uppercase">Namespace</dt>
              <dd class="text-sm text-white mt-1">
                {assigns[:personal_namespace_slug] || "(not claimed)"}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Email</dt>
              <dd class="text-sm text-white mt-1">{@context.email || "-"}</dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Provider</dt>
              <dd class="text-sm text-white mt-1">{@context.provider}</dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Signed in with</dt>
              <dd class="text-sm text-white mt-1" data-test="auth-method">
                {signed_in_with(@context.auth_method)}
              </dd>
            </div>
            <div class="col-span-2">
              <dt class="text-xs text-gray-500 uppercase">User ID</dt>
              <dd class="text-xs text-gray-400 mt-1 font-mono break-all">{@context.user_id}</dd>
            </div>
          </dl>
        </.card>
      </div>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end

  attr :instance, Prima.Instance, required: true
  attr :keys, :any, required: true
  attr :athanor_route, :any, default: nil

  # The administrator's setup: a guided order over controls that exist,
  # each step saying what it does and opening its control. How this CYFR
  # is reached says how people come in by what it has now (a browser
  # address, the link connected), shows its addresses and changes none of
  # them.
  defp setup_panel(assigns) do
    assigns =
      assign(assigns,
        browser_kind: Sanctum.browser(assigns.instance),
        private_address: Sanctum.private_address(assigns.instance),
        browser_address: Sanctum.browser_address(assigns.instance),
        server_link: Sanctum.Link.link(assigns.instance)
      )

    ~H"""
    <.card>
      <section id="setup" data-test="setup" class="space-y-4">
        <div class="flex items-start justify-between gap-4">
          <div>
            <h3 class="text-sm font-medium text-white">Set up this CYFR for the people you let in</h3>
            <p class="text-xs text-gray-400 mt-1">
              Each step opens a control this CYFR already has. Close this whenever you like;
              Settings offers it again.
            </p>
          </div>
          <.link
            patch={PrismWeb.Focus.path(@athanor_route, "/settings")}
            data-test="setup-close"
            class="text-sm text-gray-400 hover:text-white"
          >
            Close
          </.link>
        </div>

        <ol class="space-y-4 text-sm list-decimal list-inside">
          <li data-test="setup-share">
            <span class="font-medium">Share a key with everyone.</span>
            <p class="text-xs text-gray-400 mt-1">
              A key you share with everyone is what each new person's Aqua uses when it fits,
              so they can start without a key of their own. They never see it. The sheet opens
              with a daily cap per person filled in; change it before you confirm.
            </p>
            <ul :if={listed(@keys) != []} class="mt-2 space-y-1">
              <li :for={key <- listed(@keys)} class="flex items-center gap-3" data-test="setup-key">
                <span>{key.name}</span>
                <span :if={key.shared} class="text-xs text-gray-400">Shared with everyone</span>
                <.button
                  :if={!key.shared}
                  variant="ghost"
                  phx-click="setup_share"
                  phx-value-id={key.id}
                  data-test="setup-key-share"
                >
                  Share with everyone
                </.button>
              </li>
            </ul>
            <p
              :if={@keys == {:listed, []}}
              class="text-xs text-gray-400 mt-2"
              data-test="setup-no-key"
            >
              You have no key that can be shared.
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/aqua#aqua-keys")}
                class="text-blue-400 hover:underline"
              >
                Connect one on your Aqua page.
              </.link>
            </p>
            <p :if={@keys == :not_own} class="text-xs text-gray-400 mt-2" data-test="setup-not-own">
              Keys are shared from your own athanor. Open Settings there to share one.
            </p>
            <p :if={@keys == :unread} class="text-xs text-gray-400 mt-2" data-test="setup-unread">
              Your keys could not be read just now. Open this again shortly.
            </p>
          </li>

          <li data-test="setup-let-in">
            <span class="font-medium">Let people in.</span>
            <p class="text-xs text-gray-400 mt-1">
              Make an <a href="#invite-cyfr" class="text-blue-400 hover:underline">invitation link</a>
              and send it: it lets one new person in, once. The
              <a href="#allowlist" class="text-blue-400 hover:underline">allowlist</a>
              decides who may sign in at all: allow an account, or * for anyone with a CYFR
              account; a deny keeps one out.
            </p>
          </li>

          <li data-test="setup-reach">
            <span class="font-medium">How this CYFR is reached.</span>
            <p class="text-xs text-gray-400 mt-1" data-test="setup-reach-how">
              <%= cond do %>
                <% is_nil(@private_address) -> %>
                  People come in from a browser at its browser address, where an invitation
                  link opens.
                <% @browser_address && @server_link -> %>
                  People come in from a browser at its browser address, where an invitation
                  link opens, and with the CYFR app by this CYFR's link.
                <% @browser_address -> %>
                  People come in from a browser at its browser address, where an invitation
                  link opens. This CYFR's link, the CYFR app's way in, is not connected.
                <% @server_link -> %>
                  People come in with the CYFR app by this CYFR's link: their app shows a
                  request, which you paste into the <a
                    href="#invite-cyfr"
                    class="text-blue-400 hover:underline"
                  >invitation form</a>, and the link it makes admits that app alone.
                  A browser needs a browser address: <code>cyfr access browser</code> gives it one.
                <% true -> %>
                  No one on another computer can come in yet: this CYFR has no browser address,
                  and its link is not connected. A browser needs a browser address:
                  <code>cyfr access browser</code> gives it one.
              <% end %>
              <span :if={@private_address}>
                On the machine that runs CYFR, the CYFR app's Ways in, or <code>cyfr access</code>,
                changes how it is reached.
              </span>
            </p>
            <dl class="mt-2 space-y-1 text-xs" data-test="setup-reach-now">
              <div class="flex gap-2">
                <dt class="text-gray-500">Kind</dt>
                <dd class="text-white" data-test="setup-reach-kind">{@browser_kind}</dd>
              </div>
              <div :if={@private_address} class="flex gap-2">
                <dt class="text-gray-500">On the machine that runs it</dt>
                <dd class="text-white font-mono break-all" data-test="setup-reach-private">
                  {@private_address}
                </dd>
              </div>
              <div class="flex gap-2">
                <dt class="text-gray-500">Browser address</dt>
                <dd class="text-white font-mono break-all" data-test="setup-reach-browser">
                  {@browser_address || "None"}
                </dd>
              </div>
            </dl>
          </li>

          <li data-test="setup-administrators">
            <span class="font-medium">What only administrators can do.</span>
            <p class="text-xs text-gray-400 mt-1">
              Administrators change the allowlist, invite people and change this CYFR's
              settings. <a href="#admins" class="text-blue-400 hover:underline">Make a second
              administrator</a>
              so this CYFR is never left without one.
              <span :if={is_nil(@private_address)} data-test="setup-backup-hosted">
                Your CYFR is hosted, so its host keeps the copies: ask them how often one is made,
                and how to have one put back.
              </span>
              <span :if={@private_address} data-test="setup-backup-machine">
                To keep a copy, run <code>cyfr backup</code>
                on the machine that runs CYFR: it takes a snapshot of the
                database, the files stored on that machine, the keyring and the configuration, which
                <code>cyfr restore</code>
                puts back. A running CYFR stops for the snapshot and starts again afterwards.
                Files kept in S3 storage are not in it, and a
                snapshot holds the keyring, so keep it as safe as CYFR itself.
              </span>
            </p>
          </li>
        </ol>
      </section>
    </.card>
    """
  end

  attr :keys, :list, default: nil
  attr :error, :string, default: nil
  attr :account, :string, default: nil

  # Every key of the person's account, with their sessions here under each.
  defp keys_card(assigns) do
    ~H"""
    <.card>
      <section data-test="keys" class="space-y-3">
        <h3 class="text-sm font-medium text-gray-400">Keys on your account</h3>
        <p class="text-xs text-gray-500" data-test="keys-scope">
          Every key that can sign in as you, and where each is signed in at this CYFR.
          Signing a session out ends it here alone.
          <span :if={@account}>
            To remove a key, use <a href={@account} class="underline" data-test="keys-account">your account page</a>.
          </span>
        </p>

        <p :if={@error} role="alert" class="text-sm">{@error}</p>

        <ul class="divide-y divide-gray-800 text-sm">
          <li :for={key <- @keys || []} class="py-2 space-y-1" data-test="key" data-kid={key.kid}>
            <p>
              <span class="font-medium">{key_title(key)}, added <.local_time at={key.added_at} /></span>
              <span class="text-gray-400 font-mono">{key.code}</span>
            </p>
            <p :if={key.sessions == []} class="text-xs text-gray-500">No sessions here</p>
            <ul class="space-y-1">
              <li
                :for={session <- key.sessions}
                class="flex items-center justify-between gap-2 text-xs text-gray-400"
                data-test="session"
                data-id={session.session_id}
              >
                <span>
                  <span class="text-gray-200">{session_title(session)}</span>
                  <span :if={session.current} class="text-gray-200">(this session)</span>
                  · signed in <.local_time at={session.signed_in_at} /> · last seen
                  <.ago at={session.last_seen_at} />
                </span>
                <.button
                  variant="ghost"
                  phx-click="session_end"
                  phx-value-id={session.session_id}
                  data-test="session-end"
                >
                  Sign out
                </.button>
              </li>
            </ul>
          </li>
        </ul>
      </section>
    </.card>
    """
  end
end
