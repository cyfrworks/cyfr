# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PeopleLive do
  @moduledoc """
  Settings' People page, the platform administrator's: who is here, who
  is invited, and whether anyone with this CYFR's link may join. Someone
  comes in because they were invited or because the switch is on; nobody
  asks at the door. Every change is an operation through the gate, asked
  first on the system layer where it changes who is let in.

  In order:

    * Until an administrator closes it, that they administer this CYFR,
      with the way to its Setup page (`users.prefs`' `admin_setup_closed`;
      told to each of them, since nothing records who was first).
    * **Invite someone** — a link for the person whose @name is typed, or
      for anyone with an empty name (`invitation.create` with no thread),
      shown once with its QR code and Copy link, Copy QR code and Save QR
      code, naming whom it is for and until when it works, and with a
      sentence when it opens only on this computer (`local_only`)
      (`PrismWeb.SettingsLive.InvitationLinks.made_link/1`).
    * **Invited** — every invitation not used yet (`invitation.list`), a
      chat's among them, by whom it is for, whose it is and until which
      day, with **Cancel** (`invitation.revoke`); and every allow whose
      person never came (`door.list`'s `waiting`), "Allowed, not joined
      yet", with **Cancel** (`door.remove`). A day is the reader's own,
      the year said only when it is not this one; the hour is the new
      link's card's alone.
    * **People here** (`door.list`'s `people`) — each by their name, an
      administrator said so, and the person reading told "you"; each
      other one's menu makes or unmakes an administrator
      (`door.mark_admin`, `door.clear_admin`, each confirmed afresh
      through the system layer in the door's words), removes them
      (`door.remove` of their own allow, only while the switch is off:
      while it is on, a person removed could come straight back) and
      blocks them (`door.deny`). The last administrator keeps the mark,
      and an administrator is never removed or blocked. A menu opened
      takes the focus on its first item, moves by the arrows, Home and
      End, and closes on Escape, the focus back on its button (the
      `Menu` hook); the blocked rows' alike.
    * **Blocked** (`door.list`'s `blocked`), always shown: **Block an
      @name** opens a field for the @name of someone who need not be here,
      blocked as every block is, asked first (`door.deny` by handle), which
      takes back the invitations open for that name; an @name nobody holds
      is said as the door says it and blocks nothing. Each blocked row's
      menu holds **Unblock** (`door.remove` of the deny) and, for a
      person of this CYFR, **Remove disk** (`programs.remove_disk`), which
      says what it removes: their disk,
      their files in /work, every program's folder and those programs'
      sign-ins, while their athanor is archived. It asks a fresh
      confirmation through the system layer, whose sheet says what goes,
      that it cannot be undone and what a snapshot brings back; it runs
      off the event, since its answer can take minutes, one at a time,
      and once confirmed the row says the removal is under way. Its
      answer is the operation's own sentence: done and still finishing as
      notices, a refusal as an error, and an answer that did not come as a
      warning, never as done and never as failed.
    * **The switch**, "Anyone with this CYFR's link can join"
      (`door.switch`), off by default: on, the app's link and the browser
      address alike let anyone join; off, only people with an invitation,
      whoever here made it, and everyone here stays.
    * **Installations of the CYFR app**, while there is one — every
      installation of a person who is in this CYFR now, whoever's
      (`pairing.installs`), read again as who is here changes, each by its
      person, its code and the path its connection takes now, in the words
      the person's own Devices use
      (`PrismWeb.SettingsLive.DevicesLive.path_words/1`).

  A list that could not be read says so, never that there is none. The
  page reads the door and the invitations again whenever who is here or
  invited changes (`Sanctum.Notify.people_changed/1`: an admission, an
  invitation made, used or taken back, the door's change), for every
  administrator who has it open.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1, read: 2, unread: 4]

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
     |> assign(:people, [])
     |> assign(:waiting, [])
     |> assign(:blocked, [])
     |> assign(:open, false)
     # The person whose menu is open, by their id.
     |> assign(:menu, nil)
     |> assign(:removing_disk, nil)
     |> assign(:invitations, [])
     # Each link made gives the invitation form new inputs, so the browser
     # keeps nothing typed into the last ones.
     |> assign(:invitation_form, 0)
     |> assign(:installs, {:ok, []})
     # The invitation just made, shown once
     # (`PrismWeb.SettingsLive.InvitationLinks.made/1`).
     |> assign(:new_invitation, nil)
     |> assign(:invitation_refusal, nil)
     # What is typed into the invitation form, which the form draws back
     # as its input's value: LiveView puts a changed input it had locked
     # back as the page drew it once the input has lost focus, so an
     # input drawn empty would take back text typed just before.
     |> assign(:invitation_typed, %{"name" => ""})
     # Whether Blocked's field for an @name is open, what is typed in it,
     # and a new field each time a name is blocked.
     |> assign(:blocking, false)
     |> assign(:block_typed, %{"name" => ""})
     |> assign(:block_form, 0)
     |> assign(:administers, false)
     # Each list that could not be read, by its name, with the sentence
     # the page says in its place: never shown as none.
     |> assign(:unread, %{})}
  end

  defp administers?(%{platform_admin: true, user_id: user_id} = ctx) when is_binary(user_id) do
    case Sanctum.Tenancy.Users.get(ctx.instance, user_id) do
      {:ok, user} -> Sanctum.Tenancy.Users.prefs(user)["admin_setup_closed"] != true
      _unread -> false
    end
  end

  defp administers?(_ctx), do: false

  @impl true
  def handle_event("administers_close", _params, %{assigns: %{context: ctx}} = socket) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"admin_setup_closed" => true}) do
      {:noreply, assign(socket, :administers, false)}
    else
      _unwritten -> {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
    end
  end

  # An invitation to this CYFR, naming no chat: for the @name typed, or
  # for anyone.
  def handle_event("invitation_create", params, socket) do
    args =
      params
      |> Map.take(["name"])
      |> Map.new(fn {key, value} -> {key, String.trim(to_string(value))} end)
      |> Map.reject(fn {_key, value} -> value == "" end)

    case call_tool(socket, "invitation.create", args) do
      {:ok, answer} ->
        {:noreply,
         socket
         |> assign(:new_invitation, InvitationLinks.made(answer))
         |> assign(:invitation_refusal, nil)
         |> assign(:invitation_typed, %{"name" => ""})
         |> update(:invitation_form, &(&1 + 1))
         |> load_invitations()}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:invitation_typed, Map.take(params, ["name"]))
         |> assign(
           :invitation_refusal,
           "Could not create the link: #{error_message(reason)}"
         )}
    end
  end

  # What is typed into the invitation form, read as it is typed: a refusal
  # of what it held before is no longer about it.
  def handle_event("invitation_form_changed", params, socket) do
    {:noreply,
     socket
     |> assign(:invitation_typed, Map.take(params, ["name"]))
     |> assign(:invitation_refusal, nil)}
  end

  def handle_event("ask_invitation_revoke", %{"id" => id}, socket),
    do: {:noreply, InvitationLinks.ask_revoke(socket, id)}

  # A cancelled invitation's link, shown since it was made, goes with it.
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

  # An allow whose person never came, cancelled: its entry removed while it
  # is still an allow.
  def handle_event("ask_cancel_waiting", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.waiting, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      entry ->
        {:noreply,
         SystemLayer.ask(socket, %{
           title: "Cancel #{entry_name(entry)}'s place here?",
           sentence:
             if(socket.assigns.open,
               do:
                 "They have not joined yet. While anyone with this CYFR's link may join, they " <>
                   "can still come in by it.",
               else: "They have not joined yet. Without it they come in only with an invitation."
             ),
           label: "Cancel their place",
           keep: true,
           event: "door_remove",
           params:
             with_shown(socket, %{
               "id" => id,
               "effect" => "allow",
               "act" => "cancel",
               "name" => entry_name(entry),
               "resolved" => "waiting"
             })
         })}
    end
  end

  def handle_event("menu", %{"id" => user_id}, socket),
    do: {:noreply, update(socket, :menu, &if(&1 == user_id, do: nil, else: user_id))}

  # Escape in an open menu (the `Menu` hook), which has put the focus back
  # on its button.
  def handle_event("menu_shut", _params, socket), do: {:noreply, assign(socket, :menu, nil)}

  # Removing someone takes their own allow away. `door.remove` is three
  # acts here, Remove, Unblock and Cancel their place, each asked in its own
  # words, which say what that act does and no other's.
  def handle_event("ask_remove_person", %{"id" => user_id}, socket) do
    case person(socket, user_id) do
      %{allow: allow} = person when is_binary(allow) ->
        {:noreply,
         socket
         |> assign(:menu, nil)
         |> SystemLayer.ask(%{
           title: "Remove #{shown(person)}?",
           sentence:
             "They are signed out everywhere: their sessions, API keys and apps here end, " <>
               "they leave their group chats and their private chats close. They come back " <>
               "only with an invitation, or while anyone may join, and their private chats " <>
               "open again then.",
           label: "Remove",
           event: "door_remove",
           params:
             with_shown(socket, %{
               "id" => allow,
               "effect" => "allow",
               "act" => "remove",
               "name" => shown(person),
               "resolved" => "here"
             })
         })}

      _none ->
        {:noreply, assign(socket, :menu, nil)}
    end
  end

  # Blocking someone here denies them by their id, which names nobody
  # else.
  def handle_event("ask_block", %{"id" => user_id}, socket) do
    case person(socket, user_id) do
      nil ->
        {:noreply, assign(socket, :menu, nil)}

      person ->
        {:noreply,
         socket
         |> assign(:menu, nil)
         |> SystemLayer.ask(
           Map.merge(PrismWeb.Ops.asked("door.deny", shown(person)), %{
             label: "Block",
             event: "door_block",
             params: %{"person" => user_id}
           })
         )}
    end
  end

  # Block an @name, of someone here or never here: the field opens, and
  # its Block asks as every block asks, for the name typed.
  def handle_event("block_open", _params, socket),
    do: {:noreply, update(socket, :blocking, &(not &1))}

  def handle_event("block_form_changed", params, socket),
    do: {:noreply, assign(socket, :block_typed, Map.take(params, ["name"]))}

  def handle_event("ask_block_name", %{"name" => typed}, socket) do
    case typed |> to_string() |> String.trim() |> String.trim_leading("@") do
      "" ->
        {:noreply, socket}

      name ->
        socket = assign(socket, :block_typed, %{"name" => typed})

        # The account the @name stands for now is what is asked about, and
        # what the yes blocks (`door.deny`'s `resolved`): one it names
        # another account by then is refused.
        case Sanctum.Handle.identifier(socket.assigns.context.instance, name) do
          {:ok, identifier} ->
            {:noreply,
             SystemLayer.ask(
               socket,
               Map.merge(PrismWeb.Ops.asked("door.deny", "@" <> name), %{
                 label: "Block",
                 event: "door_block_name",
                 params: %{"name" => name, "resolved" => identifier}
               })
             )}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, error_message(reason))}
        end
    end
  end

  # An @name nobody holds is said as the door says it, and blocks nothing;
  # a block written closes the field.
  def handle_event("door_block_name", %{"name" => name, "resolved" => identifier}, socket) do
    door_call(
      socket,
      "door.deny",
      %{"value" => "@" <> name, "resolved" => identifier},
      &blocked("@" <> name, &1),
      fn socket ->
        socket
        |> assign(blocking: false, block_typed: %{"name" => ""})
        |> update(:block_form, &(&1 + 1))
      end
    )
  end

  def handle_event("door_block", %{"person" => user_id}, socket) do
    name = named(socket, user_id)

    door_call(
      socket,
      "door.deny",
      %{"value" => user_id, "resolved" => user_id},
      &blocked(name, &1),
      & &1,
      &not_blocked(user_id, name, &1, &2)
    )
  end

  def handle_event("ask_unblock", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.blocked, &(&1.id == id)) do
      nil ->
        {:noreply, assign(socket, :menu, nil)}

      entry ->
        {:noreply,
         SystemLayer.ask(assign(socket, :menu, nil), %{
           title: "Unblock #{entry_name(entry)}?",
           sentence:
             "They can come in again with an invitation, or while anyone may join. Their " <>
               "private chats open again when they are back; somebody in a group gives them " <>
               "back its seat.",
           label: "Unblock",
           # Unblocking lets somebody in: no danger.
           safe: true,
           event: "door_remove",
           params: %{
             "id" => id,
             "effect" => "deny",
             "act" => "unblock",
             "name" => entry_name(entry)
           }
         })}
    end
  end

  # The press removes the entry its sheet was drawn for: that id while it
  # is still the effect the sheet showed (`Sanctum.Door.Store.remove/3`).
  def handle_event("door_remove", %{"id" => id, "effect" => effect} = params, socket),
    do:
      door_call(
        socket,
        "door.remove",
        Map.merge(%{"id" => id, "effect" => effect}, Map.take(params, ["resolved", "open"])),
        &removed(params["act"], params["name"], &1),
        & &1,
        &not_removed(params, &1, &2)
      )

  def handle_event("door_remove_disk", _params, %{assigns: %{removing_disk: {_, _, _}}} = socket),
    do: {:noreply, socket}

  def handle_event("door_remove_disk", %{"person" => person}, socket),
    do: {:noreply, socket |> assign(:menu, nil) |> remove_disk(person)}

  def handle_event("admin_mark", %{"id" => user_id}, socket),
    do: marking(assign(socket, :menu, nil), "mark_admin", user_id)

  def handle_event("admin_clear", %{"id" => user_id}, socket),
    do: marking(assign(socket, :menu, nil), "clear_admin", user_id)

  # The switch asks first, saying what each way does.
  def handle_event("ask_switch", _params, socket) do
    ask =
      if socket.assigns.open,
        do: %{
          title: "Only people with an invitation?",
          sentence:
            "From now on only people with an invitation can join. Everyone here stays, and " <>
              "anyone still joining by the link is stopped.",
          label: "Turn off"
        },
        else: %{
          title: "Let anyone with this CYFR's link join?",
          sentence: Sanctum.Catalog.words("door.switch").sentence,
          label: "Turn on"
        }

    {:noreply,
     SystemLayer.ask(
       socket,
       Map.merge(ask, %{
         event: "switch",
         params: %{
           "open" => to_string(not socket.assigns.open),
           "resolved" => if(socket.assigns.open, do: "on", else: "off")
         }
       })
     )}
  end

  def handle_event("switch", %{"open" => open, "resolved" => shown}, socket),
    do:
      door_call(
        socket,
        "door.switch",
        %{"open" => open == "true", "resolved" => shown},
        & &1.message
      )

  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:marking, action, person}, _tool, _args, socket),
    do: marking(socket, action, person)

  def system_layer_repeat({:remove_disk, person}, _tool, _args, socket),
    do: {:noreply, remove_disk(socket, person)}

  defp blocked_name(socket, person) do
    Enum.find_value(socket.assigns.blocked, fn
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
    unknown = Opus.Programs.unknown_removal(blocked_name(socket, person))

    {:noreply, socket |> assign(:removing_disk, nil) |> disk_removed(person, {:error, unknown})}
  end

  def handle_info(:load, socket),
    do:
      {:noreply,
       socket
       |> load_door()
       |> load_invitations()
       |> load_installs()
       |> assign(:administers, administers?(socket.assigns.context))
       |> assign(:loading, false)}

  # Someone came in, an invitation was made, used or taken back, or the
  # door changed: every administrator's open page reads the people, the
  # invitations and the installations again.
  def handle_info(%Cyfr.Bus.Notify{athanor_id: :platform, kind: :people_changed}, socket) do
    # Several changes in a moment make one reading: those already waiting
    # are taken with this one.
    :ok = taken_with(:people_changed)
    {:noreply, socket |> load_door() |> load_invitations() |> link_standing() |> load_installs()}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The page lists the invitations still to be used, and reads no others.
  defp load_invitations(socket), do: InvitationLinks.load(socket, %{"pending" => true})

  # The link just made goes once its invitation is no longer one still to
  # be used, used or cancelled anywhere, as a change of who is here or
  # invited says; a list that could not be read keeps it.
  defp link_standing(%{assigns: %{new_invitation: %{id: id}} = assigns} = socket) do
    if assigns.unread[:invitations] || Enum.any?(assigns.invitations, &(&1.id == id)),
      do: socket,
      else: assign(socket, :new_invitation, nil)
  end

  defp link_standing(socket), do: socket

  defp taken_with(kind) do
    receive do
      %Cyfr.Bus.Notify{athanor_id: :platform, kind: ^kind} -> taken_with(kind)
    after
      0 -> :ok
    end
  end

  # A change of the door: what it did said as `said` says it to a person
  # from the owner's answer, whose message keeps its counts for the
  # tools, then `done`; or its refusal, which says what was written when
  # some of it was. A block can take invitations with it, so both are
  # read again.
  defp door_call(socket, tool, args, said, done \\ & &1, refused \\ &refused/2) do
    case call_tool(socket, tool, args) do
      {:ok, %{message: _} = result} ->
        {:noreply,
         socket
         |> load_door()
         |> load_invitations()
         |> link_standing()
         |> load_installs()
         |> done.()
         |> put_flash(:info, said.(result))}

      # What changed since the question is said, and the page shows it as
      # it is now.
      {:error, reason} ->
        {:noreply,
         socket
         |> load_door()
         |> load_invitations()
         |> load_installs()
         |> then(&put_flash(&1, :error, refused.(&1, reason)))}
    end
  end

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
           %{"person" => person}
         ) do
      {:ok, %{message: message}, socket} ->
        {:noreply, socket |> load_door() |> put_flash(:info, message)}

      {:asked, socket} ->
        {:noreply, socket}

      # A person gone meanwhile is said so, never as a record not found.
      {:error, {:not_found, _what, _id}, socket} ->
        {:noreply,
         socket
         |> load_door()
         |> put_flash(:error, "The administrators did not change: that person is no longer here.")}

      {:error, reason, socket} ->
        {:noreply,
         put_flash(socket, :error, "The administrators did not change: #{error_message(reason)}")}
    end
  end

  # The door is the platform admin's; everyone else sees no section.
  defp load_door(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "door.list", %{}) do
      {:ok, door} ->
        socket
        |> read(:door)
        |> assign(people: door.people, waiting: door.waiting, blocked: door.blocked)
        |> assign(:open, door.open)

      unread ->
        socket
        |> unread(:door, "The people here", unread)
        |> assign(people: [], waiting: [], blocked: [])
    end
  end

  # A socket whose capability went since it read the door drops what it read.
  defp load_door(socket),
    do: socket |> read(:door) |> assign(people: [], waiting: [], blocked: [], open: false)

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

  defp person(socket, user_id), do: Enum.find(socket.assigns.people, &(&1.user_id == user_id))

  defp refused(_socket, reason), do: error_message(reason)

  # A Remove, a Cancel of a place or an Unblock refused for what another
  # administrator changed since its question, said of whom and what is so,
  # from the page read again, never by an entry's id: the switch where it
  # is no longer what the question showed, else what became of the person.
  defp not_removed(%{"act" => act, "name" => name, "id" => id} = params, socket, reason)
       when act in ["remove", "cancel", "unblock"] do
    shown = params["open"]

    cond do
      # A store that did not answer says so in its own words.
      not changed?(reason) ->
        error_message(reason)

      act == "remove" and blocked?(socket, name) ->
        "#{name} was blocked meanwhile, so they were not removed."

      act == "cancel" and blocked?(socket, name) ->
        "#{name} was blocked meanwhile, so their place was not cancelled."

      is_boolean(shown) and socket.assigns.open != shown ->
        now =
          if socket.assigns.open,
            do: "Anyone with this CYFR's link can join now",
            else: "Only people with an invitation can join now"

        "#{now}, so #{undone(act, name)}."

      act == "cancel" and here?(socket, id) ->
        "#{name} joined meanwhile, so their place was not cancelled."

      act == "cancel" and not Enum.any?(socket.assigns.waiting, &(&1.id == id)) ->
        "#{name}'s place was cancelled meanwhile."

      act == "remove" and admin?(socket, name) ->
        "#{name} is an administrator now, so they were not removed."

      act == "remove" and not here_by_name?(socket, name) ->
        "#{name} was removed meanwhile."

      act == "unblock" and not blocked?(socket, name) ->
        "#{name} is not blocked any more: someone unblocked them meanwhile."

      act == "unblock" ->
        "#{name} was blocked again meanwhile, so they were not unblocked."

      # Two changes in a row, or one this page does not tell apart: said
      # as a change, never by the entry the question was about.
      true ->
        "#{name} changed meanwhile, so #{undone(act, name)}. The page shows them as they " <>
          "are now."
    end
  end

  defp not_removed(_params, _socket, reason), do: error_message(reason)

  # A Block refused for what another administrator changed since its
  # question: the person made an administrator meanwhile, whom no block
  # reaches.
  defp not_blocked(user_id, name, socket, reason) do
    if changed?(reason) and
         Enum.any?(socket.assigns.people, &(&1.user_id == user_id and &1[:admin])),
       do: "#{name} is an administrator now, so they were not blocked.",
       else: error_message(reason)
  end

  # A refusal for what is so now, not for a store that did not answer.
  defp changed?(reason) do
    case reason do
      {class, _} when class in [:conflict, :invalid_argument] -> true
      {:not_found, _what, _id} -> true
      %{class: class} -> class in [:conflict, :not_found, :invalid_argument]
      _other -> false
    end
  end

  defp undone("cancel", name), do: "#{name}'s place was not cancelled"
  defp undone("unblock", name), do: "#{name} was not unblocked"
  defp undone(_remove, name), do: "#{name} was not removed"

  defp blocked?(socket, name), do: Enum.any?(socket.assigns.blocked, &(entry_name(&1) == name))

  defp admin?(socket, name),
    do: Enum.any?(socket.assigns.people, &(shown(&1) == name and &1[:admin]))

  defp here_by_name?(socket, name), do: Enum.any?(socket.assigns.people, &(shown(&1) == name))

  # Whether the person the allow `id` lets in is among the people here.
  defp here?(socket, id), do: Enum.any?(socket.assigns.people, &(&1[:allow] == id))

  # A removal's question carries what it showed beside the entry: whether
  # anyone could join (`door.remove`'s `open`), which the yes is refused
  # under when it changed.
  defp with_shown(socket, params), do: Map.put(params, "open", socket.assigns.open)

  defp named(socket, user_id) do
    case person(socket, user_id) do
      nil -> user_id
      person -> shown(person)
    end
  end

  # What the page says after a block, for a person: what happened to whom,
  # with a count only where there is more than one thing to count. A
  # block of an @name whose invitations could not be read is said in the
  # owner's words, which say so.
  defp blocked(_name, %{label: label, message: message} = result)
       when is_binary(label) and not is_map_key(result, :invitations_cancelled),
       do: message

  defp blocked(name, result) do
    "#{name} is blocked." <>
      case result[:invitations_cancelled] do
        1 -> " Their invitation is cancelled."
        n when is_integer(n) and n > 1 -> " Their #{n} invitations are cancelled."
        _none -> ""
      end
  end

  # What the page says after a removal of an entry, by the act it was
  # asked as: a deny's says whether its person may come in now, and an
  # answer it cannot say plainly is said in the owner's words.
  defp removed("remove", name, %{standing: standing}) when standing in ["denied", "not_allowed"],
    do: "#{name} is removed and signed out everywhere."

  defp removed("cancel", name, _result), do: "#{name}'s place here is cancelled."

  defp removed("unblock", name, %{standing: "admitted"} = result),
    do:
      "#{name} is unblocked." <>
        if(result[:restored],
          do:
            " Their private chats open again when they are back; somebody in a group gives " <>
              "them back its seat.",
          else: ""
        )

  defp removed("unblock", name, %{standing: "not_allowed"}),
    do: "#{name} is unblocked. They come in only with an invitation, or while anyone may join."

  defp removed(_act, _name, %{message: message}), do: message

  # A person here by their name, or their id while they have none.
  defp shown(%{name: name}) when is_binary(name), do: "@" <> name
  defp shown(%{user_id: user_id}), do: user_id

  # An installation's person, by the name they hold here or their id.
  defp install_person(%{name: name}) when is_binary(name), do: "@" <> name
  defp install_person(%{user_id: user_id}), do: user_id

  # An entry's name, as the door answers it, or, while no name is known,
  # the identifier itself.
  defp entry_name(%{name: name}), do: "@" <> name
  defp entry_name(%{value: value}), do: value

  # Whose an invitation is, as the reader reads it.
  defp issuer(%{issued_by: me}, me, _people), do: "By you"

  defp issuer(%{issued_by: by}, _me, people) do
    case Enum.find(people, &(&1.user_id == by)) do
      %{name: name} when is_binary(name) -> "By @" <> name
      _unnamed -> "By someone here"
    end
  end

  defp pending(invitations), do: Enum.filter(invitations, &(&1[:state] == "pending"))

  # The first letter of a name, drawn in its circle.
  defp initial(nil), do: "?"
  defp initial(name), do: name |> String.first() |> String.upcase()

  # One of a few colours, the same for a name each time.
  @tints ~w(bg-violet-700 bg-amber-700 bg-rose-700 bg-teal-700 bg-sky-700 bg-lime-700)
  defp tint(nil), do: "bg-gray-700"
  defp tint(name), do: Enum.at(@tints, :erlang.phash2(name, length(@tints)))

  attr :id, :string, required: true
  attr :value, :string, default: ""
  attr :label, :string, required: true

  # An @name's field: the @ and the input are one field, and the field,
  # not the text in it, takes the focus ring.
  defp name_field(assigns) do
    ~H"""
    <label class="flex min-w-0 flex-[1_1_12rem] items-center gap-2 rounded-lg border border-gray-700 bg-gray-800 px-3 focus-within:border-blue-500 focus-within:ring-2 focus-within:ring-blue-500/60">
      <span class="text-gray-400" aria-hidden="true">@</span>
      <input
        type="text"
        name="name"
        value={@value}
        id={@id}
        placeholder="ada"
        aria-label={@label}
        autocomplete="off"
        spellcheck="false"
        class="min-w-0 flex-1 border-0 bg-transparent py-2 text-sm text-text-primary outline-none focus:outline-none focus:ring-0 focus-visible:outline-none"
      />
    </label>
    """
  end

  attr :name, :string, default: nil

  defp avatar(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "flex h-9 w-9 shrink-0 items-center justify-center rounded-full text-sm font-semibold text-text-primary",
        tint(@name)
      ]}
    >
      {initial(@name)}
    </span>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="People"
      context={@context}
      loading={@loading}
      refused={not @context.platform_admin}
    >
      <p
        :if={@administers}
        id="administers"
        class="flex items-center gap-3 rounded-lg border border-border-default px-4 py-3 text-read text-text-primary"
      >
        <span class="min-w-0 flex-1">
          You administer this CYFR.
          <.link
            navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/settings/setup")}
            class="underline"
          >
            Set it up for the people you let in
          </.link>
        </span>
        <button
          type="button"
          id="administers-close"
          phx-click="administers_close"
          class="shrink-0 rounded px-2 py-1 text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
          aria-label="Do not show this again"
          title="Do not show this again"
        >
          ×
        </button>
      </p>
      <.card>
        <section id="invite-cyfr" data-test="invite-cyfr">
          <h3 class="text-sm font-medium text-gray-200 mb-3">Invite someone</h3>
          <form
            id="invitation-form"
            phx-change="invitation_form_changed"
            phx-submit="invitation_create"
            class="flex flex-wrap gap-2 items-stretch"
          >
            <.name_field
              id={"invitation-name-#{@invitation_form}"}
              value={@invitation_typed["name"]}
              label="Their @name"
            />
            <.button type="submit" data-test="invitation-create">
              Create link
            </.button>
          </form>
          <.field_refusal :if={@invitation_refusal} id="invitation-refusal" class="mt-2">
            {@invitation_refusal}
          </.field_refusal>
          <p
            :if={!@invitation_refusal}
            class="mt-2 text-note text-text-secondary"
            data-test="invitation-name-words"
          >
            With an @name, only that person can use the link. Leave it empty and the first
            person to open it gets in.
          </p>

          <%!-- The link just made, shown once, under the button that made it,
                  and brought into the page's view. --%>
          <InvitationLinks.made_link
            :if={@new_invitation}
            id={"invitation-new-#{@new_invitation.id}"}
            made={@new_invitation}
            class="mt-4 made"
          />
        </section>

        <section id="invited" data-test="invited" class="mt-6" phx-hook="LocalTimes">
          <h3 class="text-sm font-medium text-gray-200 mb-1">Invited</h3>
          <p
            :if={@unread[:invitations]}
            class="text-sm py-2"
            role="alert"
            data-test="invitations-unread"
          >
            {@unread[:invitations]}
          </p>
          <p
            :if={pending(@invitations) == [] and @waiting == [] and is_nil(@unread[:invitations])}
            class="text-sm text-gray-400 py-2"
            data-test="invited-none"
          >
            Nobody is invited now.
          </p>
          <ul class="divide-y divide-gray-800">
            <li
              :for={i <- pending(@invitations)}
              class="flex items-center gap-3 py-3"
              data-test="invited-row"
            >
              <.avatar name={i[:name]} />
              <div class="min-w-0 flex-1">
                <p class="truncate text-sm font-medium text-gray-100" data-test="invitation-name">
                  {if i[:name], do: "@" <> i.name, else: "Anyone with the link"}
                </p>
                <%!-- The line wraps rather than cut: when a link was made is what
                      tells two alike apart, so no title hides it. --%>
                <p class="text-xs text-gray-400 [overflow-wrap:anywhere]" data-test="invited-line">
                  {issuer(i, @context.user_id, @people)}{if i[:thread_title],
                    do: " · into " <> i.thread_title} · made
                  <.local_time at={i.made_at} clock data-test="invitation-made" /> · until
                  <.local_time at={i.expires_at} day />
                </p>
              </div>
              <.button
                variant="ghost"
                phx-click="ask_invitation_revoke"
                phx-value-id={i.id}
                data-test="invitation-revoke"
              >
                Cancel
              </.button>
            </li>
            <li :for={w <- @waiting} class="flex items-center gap-3 py-3" data-test="waiting-row">
              <.avatar name={w[:name]} />
              <div class="min-w-0 flex-1">
                <p class="truncate text-sm font-medium text-gray-100">{entry_name(w)}</p>
                <p class="text-xs text-gray-400">Can join, not joined yet</p>
              </div>
              <.button
                variant="ghost"
                phx-click="ask_cancel_waiting"
                phx-value-id={w.id}
                data-test="waiting-cancel"
              >
                Cancel
              </.button>
            </li>
          </ul>
        </section>

        <section id="people-here" data-test="people-here" class="mt-6" phx-hook="LocalTimes">
          <h3 class="text-sm font-medium text-gray-200 mb-1">People here</h3>
          <p :if={@unread[:door]} class="text-sm py-2" role="alert" data-test="door-unread">
            {@unread[:door]}
          </p>
          <ul class="divide-y divide-gray-800">
            <li
              :for={p <- @people}
              class="flex items-center gap-3 py-3"
              data-test="person"
              data-id={p.user_id}
            >
              <.avatar name={p[:name]} />
              <div class="min-w-0 flex-1">
                <p class="truncate text-sm font-medium text-gray-100">{shown(p)}</p>
                <p class="text-xs text-gray-400" data-test="person-standing">
                  <%= cond do %>
                    <% p.admin and p.user_id == @context.user_id -> %>
                      Administrator · you
                    <% p.admin -> %>
                      Administrator
                    <% p.user_id == @context.user_id -> %>
                      You
                    <% true -> %>
                      Joined <.local_time at={p.since} day />
                  <% end %>
                </p>
              </div>
              <div :if={p.user_id != @context.user_id} class="relative">
                <button
                  type="button"
                  phx-click="menu"
                  phx-value-id={p.user_id}
                  aria-label={"What to do about " <> shown(p)}
                  aria-expanded={to_string(@menu == p.user_id)}
                  aria-haspopup="menu"
                  aria-controls={"person-actions-" <> p.user_id}
                  data-test="person-menu"
                  class="rounded px-2 py-1 text-gray-400 hover:bg-gray-800 hover:text-text-primary"
                >
                  ⋯
                </button>
                <div
                  :if={@menu == p.user_id}
                  id={"person-actions-" <> p.user_id}
                  role="menu"
                  aria-label={"What to do about " <> shown(p)}
                  phx-hook="Menu"
                  class="absolute right-0 z-10 mt-1 flex w-56 flex-col rounded-lg border border-gray-700 bg-gray-900 py-1 shadow-lg"
                  data-test="person-actions"
                >
                  <button
                    :if={not p.admin}
                    type="button"
                    phx-click="admin_mark"
                    phx-value-id={p.user_id}
                    role="menuitem"
                    data-test="person-make-admin"
                    class="px-3 py-2 text-left text-sm text-gray-200 hover:bg-gray-800"
                  >
                    Make an administrator
                  </button>
                  <button
                    :if={p.admin}
                    type="button"
                    phx-click="admin_clear"
                    phx-value-id={p.user_id}
                    role="menuitem"
                    data-test="person-clear-admin"
                    class="px-3 py-2 text-left text-sm text-gray-200 hover:bg-gray-800"
                  >
                    No longer an administrator
                  </button>
                  <button
                    :if={not p.admin and not @open}
                    type="button"
                    phx-click="ask_remove_person"
                    phx-value-id={p.user_id}
                    role="menuitem"
                    data-test="person-remove"
                    class="px-3 py-2 text-left text-sm text-gray-200 hover:bg-gray-800"
                  >
                    Remove
                  </button>
                  <button
                    :if={not p.admin}
                    type="button"
                    phx-click="ask_block"
                    phx-value-id={p.user_id}
                    role="menuitem"
                    data-test="person-block"
                    class="px-3 py-2 text-left text-sm text-red-300 hover:bg-gray-800"
                  >
                    Block
                  </button>
                  <p
                    :if={not p.admin and @open}
                    role="none"
                    class="px-3 py-2 text-xs text-gray-400"
                    data-test="person-open-words"
                  >
                    While anyone with the link can join, someone removed could come straight
                    back: block them instead.
                  </p>
                </div>
              </div>
            </li>
          </ul>
        </section>

        <section id="blocked" data-test="blocked" class="mt-6" phx-hook="LocalTimes">
          <div class="mb-1 flex items-center gap-3">
            <h3 class="min-w-0 flex-1 text-sm font-medium text-gray-200">Blocked</h3>
            <.button
              variant="ghost"
              phx-click="block_open"
              aria-expanded={to_string(@blocking)}
              aria-controls="block-name-form"
              data-test="block-name-open"
            >
              Block an @name
            </.button>
          </div>
          <p class="text-xs text-gray-400" data-test="block-name-words">
            For someone who is not here: they can never come in, by any link.
          </p>
          <form
            :if={@blocking}
            id="block-name-form"
            phx-change="block_form_changed"
            phx-submit="ask_block_name"
            class="mt-2 flex flex-wrap gap-2 items-stretch"
          >
            <.name_field
              id={"block-name-#{@block_form}"}
              value={@block_typed["name"]}
              label="The @name to block"
            />
            <.button type="submit" variant="danger" data-test="block-name">
              Block
            </.button>
          </form>
          <ul class="divide-y divide-gray-800">
            <li
              :for={b <- @blocked}
              class="flex items-center gap-3 py-3"
              data-test="blocked-row"
              data-id={b.id}
            >
              <.avatar name={b[:name]} />
              <div class="min-w-0 flex-1">
                <p class="truncate text-sm font-medium text-gray-100">{entry_name(b)}</p>
                <p class="text-xs text-gray-400">
                  <%= if b[:person] && removing?(@removing_disk, b.person) do %>
                    <span data-test="door-removing-disk">Removing {entry_name(b)}'s disk…</span>
                  <% else %>
                    Blocked <.local_time at={b.created_at} day />
                  <% end %>
                </p>
              </div>
              <div class="relative">
                <button
                  type="button"
                  phx-click="menu"
                  phx-value-id={b.id}
                  aria-label={"What to do about " <> entry_name(b)}
                  aria-expanded={to_string(@menu == b.id)}
                  aria-haspopup="menu"
                  aria-controls={"blocked-actions-" <> b.id}
                  data-test="blocked-menu"
                  class="rounded px-2 py-1 text-gray-400 hover:bg-gray-800 hover:text-text-primary"
                >
                  ⋯
                </button>
                <div
                  :if={@menu == b.id}
                  id={"blocked-actions-" <> b.id}
                  role="menu"
                  aria-label={"What to do about " <> entry_name(b)}
                  phx-hook="Menu"
                  class="absolute right-0 z-10 mt-1 flex w-64 flex-col rounded-lg border border-gray-700 bg-gray-900 py-1 shadow-lg"
                  data-test="blocked-actions"
                >
                  <button
                    type="button"
                    phx-click="ask_unblock"
                    phx-value-id={b.id}
                    role="menuitem"
                    data-test="unblock"
                    class="px-3 py-2 text-left text-sm text-gray-200 hover:bg-gray-800"
                  >
                    Unblock
                  </button>
                  <button
                    :if={b[:person] && is_nil(@removing_disk)}
                    type="button"
                    phx-click="door_remove_disk"
                    phx-value-person={b.person}
                    role="menuitem"
                    data-test="door-remove-disk"
                    class="px-3 py-2 text-left hover:bg-gray-800"
                  >
                    <span class="block text-sm text-red-300">Remove disk</span>
                    <span class="block text-xs text-gray-400">
                      Their files and their programs' folders and sign-ins here, for good
                    </span>
                  </button>
                </div>
              </div>
            </li>
          </ul>
        </section>

        <section
          id="door-switch"
          data-test="door-switch"
          class="mt-6 flex items-center gap-4 border-t border-gray-800 pt-4"
        >
          <div class="min-w-0 flex-1">
            <p class="text-sm font-medium text-gray-100">Anyone with this CYFR's link can join</p>
            <p class="text-xs text-gray-400" data-test="door-switch-words">
              {if @open,
                do: "On: anyone with the link, in the app or a browser, can join.",
                else: "Off: only people with an invitation."}
            </p>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={to_string(@open)}
            aria-label="Anyone with this CYFR's link can join"
            phx-click="ask_switch"
            data-test="door-switch-toggle"
            class={[
              "relative inline-flex h-6 w-11 shrink-0 items-center rounded-full transition-colors",
              if(@open, do: "bg-blue-600", else: "bg-gray-700")
            ]}
          >
            <span class={[
              "inline-block h-5 w-5 rounded-full bg-white transition-transform",
              if(@open, do: "translate-x-5", else: "translate-x-0.5")
            ]} />
          </button>
        </section>
      </.card>

      <%!-- Shown while there is one: each person adds and removes their own
             under Devices. --%>
      <.card :if={@installs != {:ok, []}}>
        <section id="installs" data-test="installs">
          <h3 class="text-sm font-medium text-text-primary mb-1">Installations of the CYFR app</h3>
          <p class="text-xs text-gray-400 mb-2">
            Each person's CYFR app here, and how it connects now.
          </p>
          <%= case @installs do %>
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
