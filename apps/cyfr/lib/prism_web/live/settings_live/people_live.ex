# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PeopleLive do
  @moduledoc """
  Settings' People page, the platform administrator's: who may come in,
  who administers, and how newcomers are let in. Every change is an
  operation through the gate.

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
      (`PrismWeb.SettingsLive.DevicesLive.path_words/1`). A read that fails
      says so, never that there is none.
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
    * **Invitation links** — every invitation `invitation.list` answers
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
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1, read: 2, unread: 4]

  alias Phoenix.LiveView.JS
  alias PrismWeb.SettingsLive.InvitationLinks
  alias PrismWeb.SystemLayer

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) and socket.assigns.context.platform_admin do
      Cyfr.Bus.subscribe_global(socket.assigns.context.instance, Cyfr.Bus.platform_notify())
      send(self(), :load)
    end

    {:ok,
     socket
     |> assign(:page_title, "People")
     |> assign(:active_nav, "people")
     |> assign(:loading, true)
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
     # Each list that could not be read, by its name, with the sentence
     # the page says in its place: never shown as none.
     |> assign(:unread, %{})}
  end

  @impl true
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

  def handle_event("admin_mark", %{"person" => person}, socket),
    do: marking(socket, "mark_admin", String.trim(person))

  def handle_event("admin_clear", %{"id" => user_id}, socket),
    do: marking(socket, "clear_admin", user_id)

  def handle_event("door_resolve", %{"id" => id, "decision" => decision}, socket) do
    door_call(socket, "door.resolve", %{"id" => id, "decision" => decision})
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
         |> InvitationLinks.load()}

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

  def handle_event("ask_invitation_revoke", %{"id" => id}, socket),
    do: {:noreply, InvitationLinks.ask_revoke(socket, id)}

  # A revoked invitation's link, shown since it was made, goes with it.
  def handle_event("invitation_revoke", %{"id" => id}, socket) do
    case InvitationLinks.revoke(socket, id) do
      {:ok, message, socket} ->
        {:noreply,
         socket
         |> update(:new_invitation, &if(match?(%{id: ^id}, &1), do: nil, else: &1))
         |> put_flash(:info, message)}

      {:error, message, socket} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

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

  def handle_info(:load, socket),
    do:
      {:noreply,
       socket
       |> load_door()
       |> InvitationLinks.load()
       |> load_installs()
       |> assign(:loading, false)}

  def handle_info(%Cyfr.Bus.Notify{athanor_id: :platform, kind: kind}, socket)
      when kind in [:allowlist_request, :allowlist_changed] do
    {:noreply, load_door(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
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
  defp door_said(_resolved, %{"decision" => "allow"}), do: "Request allowed."
  defp door_said(_resolved, _rejected), do: "Request rejected."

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

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="People"
      context={@context}
      loading={@loading}
      refused={not @context.platform_admin}
    >
      <.card>
        <section id="invite-cyfr" data-test="invite-cyfr">
          <h3 class="text-sm font-medium text-gray-400 mb-1">Invitation links</h3>
          <p class="text-xs text-gray-500 mb-4">
            A link makes someone new a person here, with their own athanor. Someone who
            already has an @name signs in with it from the same link. It works once and
            expires after seven days. To bring someone into a thread, invite them from the
            thread; every link, a thread's too, is listed here.
          </p>
          <p
            :if={is_nil(Sanctum.browser_address(@context.instance))}
            class="text-xs text-yellow-400 mb-4"
            data-test="invitation-form-local"
          >
            A browser opens a link made here only on this computer while this CYFR has no
            browser address: <code>cyfr access</code> gives it one.
          </p>
          <InvitationLinks.links invitations={@invitations} unread={@unread[:invitations]} />

          <form
            id="invitation-form"
            phx-change="invitation_form_changed"
            phx-submit="invitation_create"
            class="mt-4 flex flex-wrap gap-2 items-end"
          >
            <label class="min-w-48 flex-1 text-xs text-gray-500">
              Their @name (optional)
              <.input
                name="name"
                value={@invitation_typed["name"]}
                id={"invitation-name-#{@invitation_form}"}
                placeholder="filled in when they get theirs"
              />
            </label>
            <label :if={@linkable?} class="min-w-48 flex-1 text-xs text-gray-500">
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
            class="mt-2 text-xs text-gray-500"
            data-test="invitation-name-words"
          >
            The @name is filled in for them when they get theirs, and they may change it. It does not tie the link to them.
          </p>
          <.request_check
            request={@invitation_typed["request"]}
            class="mt-2 text-xs text-gray-300"
          />
          <p
            :if={not @linkable?}
            class="mt-2 text-xs text-gray-500"
            data-test="invitation-no-link"
          >
            {no_link_words()}
          </p>
          <div
            :if={@linkable?}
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

      <.card>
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

      <.card>
        <section id="installs" data-test="installs">
          <h3 class="text-sm font-medium text-white mb-1">Installations of the CYFR app</h3>
          <p class="text-xs text-gray-400 mb-2">
            Every installation on this CYFR's device list, whoever's, and how it is connected
            through the link now. Each person allows and removes their own in Settings, under Devices.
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
                    {PrismWeb.SettingsLive.DevicesLive.path_words(i[:path])}
                  </span>
                </:col>
              </.table>
            <% :unread -> %>
              <p class="text-sm" role="alert" data-test="installs-unread">
                The installations could not be read just now. Open this page again shortly.
              </p>
          <% end %>
        </section>
      </.card>
    </.page>
    """
  end
end
