# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SharedThreadLive do
  @moduledoc """
  A shared thread, opened on the chat tab of Aqua's panel
  (`PrismWeb.AquaPanelLive`), beside the External thread's Aqua tab, as a
  nested LiveView of its own: what its people said, with their
  names, files and times in the reader's own zone
  (`PrismWeb.CoreComponents.local_time/1`), a composer that posts words
  and files, and a header with the thread's people and invitations.

  Nothing runs in a shared thread: there is no agent to pick, no grant
  and no follow — being in the thread is the follow. Every control goes
  through the gate's `shared_thread` tool (`PrismWeb.Ops.call_tool/3`),
  the read included, under the person's
  own seat: any of a thread's people renames it, adds someone by name,
  removes someone else (once the person says yes on the panel's layer to
  the owner's sentence, `shared_thread.remove`'s words, as the
  pane beside it asks: `{:prompt, pid, prompt}` to the view that renders
  it), withdraws an invitation, makes an invitation link to
  this CYFR naming the thread (`invitation.create`), offering an optional
  name and saying when the link opens only on this computer
  (`local_only`), or a private one for someone using the CYFR app: the
  pane shows this CYFR's link to send them first (`Sanctum.Link.link/1`)
  and takes back the request their app shows, whose code and check the
  pane shows as it is typed (`PrismWeb.CoreComponents.request_check/1`)
  for the person inviting to compare with the app's screen, and the
  invitation link admits that app alone; a request refused stays in its
  field beside the refusal; on a CYFR with no private address, which can
  have no link, the form says it has none and offers no app's request.
  It leaves it, asked on the panel's layer too with what the owner reads
  a leave takes (`Sanctum.SharedThreads.leave_effect/3`: whether it closes
  the thread, which windows close), and says what the leave did; a chat
  mounted with no host asks nothing. Archive, asked there too, takes the thread out of
  the person's own list alone: it goes on for the others and no one is
  told, and Bring back, which shows in its place while it is archived,
  returns it. A pair is a thread of two that gains and loses no one, so
  its only control is Archive: it has no leave. The composer's words,
  "Write to" the thread, are its box's label too.

  Under the title, one switch, "Tell my Aqua when a card or the canvas changes", the
  person's own (`shared_thread.tell_aqua`), drawn from their own entry
  among the people: on, any member's change to the thread's state, the
  person's own among them, reaches their Aqua. It stays out of `line/1`,
  which the panel's floating lines draw too.

  A line's links are drawn as links, whoever wrote the line (`line/1`):
  a visit of this CYFR as a live navigation to it, a web address in a new
  tab; every other word stays text. Insert, beside attach, lists the
  person's own tinctures, canvases left out
  (`Prism.TinctureRegistry.list_tinctures/2`), and choosing one opens the
  sharing sheet on the panel's layer, preset with that tincture and this
  thread, as the chat's asks open there; it writes nothing into the box,
  and only the person's confirm on the sheet shares.

  The box carries Aqua's box's hook (`AquaChat`): Enter sends, Shift+Enter
  breaks the line, and what the box holds is kept in the browser as the
  person's draft for this thread (`data-author`, `data-thread`), and
  the files waiting in the page, so closing the panel loses neither. Attach, Insert, the box and Send stay in the
  panel however many files wait: the waiting files and the insert's list
  scroll above them.

  The pane listens on the person's own `Cyfr.Bus.shared_threads/1`: a
  message posted reads the messages after the last one shown; any other
  change reads the thread and its people again, and a thread the person
  no longer sits in, or that was archived, says so — the panel around it
  moves on (`PrismWeb.AquaPanelLive`). The message list opens at
  its newest post and follows new posts while the person is reading the
  end. Sending a post brings its sender back to the end.
  A file opens through
  `/shared/:thread/attachments/:message_id/:filename`
  (`PrismWeb.SharedAttachmentController`), which checks the seat again.
  """

  use PrismWeb, :live_view

  require Logger

  alias Prism.Frames
  alias PrismWeb.People
  alias PrismWeb.SystemLayer.Share

  # One page of messages, as the tool reads them.
  @page 500

  # The session's own, kept current by the guard; a shared thread is no
  # athanor's, so none is named here.
  on_mount {CyfrWeb.ContextGuard, :protected}
  on_mount PrismWeb.SystemLayer.Hook

  @impl true
  def mount(_params, session, socket) do
    thread_id = session["thread_id"]
    ctx = socket.assigns.context

    if connected?(socket),
      do: Cyfr.Bus.subscribe_global(ctx.instance, Cyfr.Bus.shared_threads(ctx.user_id))

    limits = Sanctum.SharedThreads.limits()

    socket =
      socket
      |> assign(:thread_id, thread_id)
      |> assign(:thread, nil)
      |> assign(:gone, nil)
      |> assign(:people, [])
      |> assign(:names, %{})
      |> assign(:last_seq, 0)
      |> assign(:input, "")
      # The refusal of a post standing as the pane's error, which the next
      # post that goes through takes away (`sent/1`).
      |> assign(:post_refused, nil)
      # The insert's list of the person's own tinctures while it is open,
      # read when it opens.
      |> assign(:inserts, nil)
      |> assign(:renaming?, false)
      # Someone being added by name, until the answer comes.
      |> assign(:adding?, false)
      # The invitation just made: its link, whether that address opens only
      # on this computer, and the code of the CYFR app it admits, if any.
      |> assign(:invite_made, nil)
      |> assign(:inviting?, false)
      # What is typed into the invite form, which the form draws back as
      # its inputs' values, as Settings' invitation form does (its
      # `:invitation_typed`); the request's code and check show beside it.
      |> assign(:invite_typed, %{"name" => "", "request" => ""})
      |> assign(:may_invite?, false)
      |> assign(:server_link, nil)
      |> assign(:linkable?, true)
      # This CYFR's origins, against which a line's links are told apart.
      |> assign(:addresses, Sanctum.addresses(ctx.instance))
      |> stream_configure(:messages, dom_id: &("shared-m-" <> &1.id))
      |> stream(:messages, [])
      |> allow_upload(:files,
        accept: :any,
        max_entries: 10,
        max_file_size: limits.max_file_bytes,
        auto_upload: true
      )

    socket = if connected?(socket), do: socket |> load_thread() |> load_messages(), else: socket

    {:ok, socket, layout: false}
  end

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("update_input", %{"content" => content}, socket),
    do: {:noreply, assign(socket, :input, content)}

  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :files, ref)}

  def handle_event("post", params, socket) do
    content = String.trim(params["content"] || "")

    case files(socket) do
      {:ok, []} when content == "" ->
        {:noreply, socket}

      {:ok, []} ->
        post(socket, "shared_thread.post", %{"content" => content})

      {:ok, files} ->
        args = %{"files" => files}
        args = if content == "", do: args, else: Map.put(args, "content", content)
        post(socket, "shared_thread.attach", args)

      {:error, sentence} ->
        {:noreply, post_refused(socket, sentence)}
    end
  end

  # A name is asked of the registry, so the person is added off the
  # pane's process (`add/2`): the browser gives up on an event it waits on
  # for 30 seconds.
  def handle_event("add", _params, %{assigns: %{adding?: true}} = socket),
    do: {:noreply, socket}

  # An add asks first, on the panel's layer, with what it gives: the
  # person added reads the whole chat, its earlier messages too, since a
  # seat reads every line (`Arca.SharedMessages`), can open the tinctures
  # shared with it, and may remove anyone, its maker too. The ask
  # overlays the chat, read whole at any width by keyboard and by touch.
  def handle_event("add", %{"person" => person}, socket) do
    case person_name(person) do
      {:ok, name} ->
        {:noreply,
         ask(socket, %{
           title: "Add #{name} to this chat?",
           sentence:
             "Someone you add reads the whole chat, its earlier messages too, and can open " <>
               "the tinctures shared with it. Everyone in a chat is equal: each may add and " <>
               "remove people, the one who made it too.",
           label: "Add to chat",
           event: "add_confirmed",
           params: %{"person" => name}
         })}

      {:error, sentence} ->
        {:noreply, put_flash(socket, :error, sentence)}
    end
  end

  def handle_event("add_confirmed", _params, %{assigns: %{adding?: true}} = socket),
    do: {:noreply, socket}

  def handle_event("add_confirmed", %{"person" => person}, socket) do
    case person_name(person) do
      {:ok, name} -> {:noreply, add(socket, name)}
      {:error, sentence} -> {:noreply, put_flash(socket, :error, sentence)}
    end
  end

  # A removal is asked in its owner's words (`shared_thread.remove`'s),
  # naming the person by their one name, and acts on that person alone.
  def handle_event("ask_remove", %{"user-id" => user_id}, socket) do
    case Enum.find(socket.assigns.people, &(&1[:user_id] == user_id)) do
      %{name: name} ->
        %{title: title, sentence: sentence} = Sanctum.Catalog.words("shared_thread.remove")

        {:noreply,
         ask(socket, %{
           title: "#{title} #{name}?",
           sentence: sentence,
           label: "Remove from thread",
           event: "remove",
           params: %{"user-id" => user_id}
         })}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("remove", %{"user-id" => user_id}, socket) do
    tool(socket, "shared_thread.remove", %{"user_id" => user_id}, fn socket, removed ->
      socket |> load_people() |> put_flash(:info, "#{answered(removed, :person)} was removed.")
    end)
  end

  def handle_event("withdraw", %{"identifier" => identifier}, socket) do
    tool(socket, "shared_thread.withdraw", %{"identifier" => identifier}, fn socket, _gone ->
      socket
      |> load_people()
      |> put_flash(
        :info,
        "Invitation withdrawn. Whoever runs this CYFR still decides whether they may sign in."
      )
    end)
  end

  # This CYFR's link carries its pre-shared key: it is shown only to a
  # person who may invite to this thread, by the rule the invitation's
  # issue would refuse them with.
  def handle_event("toggle_invite", _params, socket) do
    may_invite? =
      Sanctum.Invitations.issuable(socket.assigns.context, socket.assigns.thread_id) == :ok

    {:noreply,
     socket
     |> update(:inviting?, &(not &1))
     # The form opens and closes empty, so no check stands for a request
     # no longer in it.
     |> assign(:invite_typed, %{"name" => "", "request" => ""})
     |> assign(:may_invite?, may_invite?)
     |> assign(
       :server_link,
       if(may_invite?, do: Sanctum.Link.link(socket.assigns.context.instance))
     )
     # The link reaches a CYFR at its private address, so one with none, a
     # hosting machine's, has no link and never will.
     |> assign(:linkable?, Sanctum.private_address(socket.assigns.context.instance) != nil)}
  end

  # With the request the newcomer's CYFR app shows, the invitation is a
  # private one, bound to that installation and sent as this CYFR's link.
  def handle_event("invite_link", params, socket) do
    args =
      params
      |> Map.take(["name", "request"])
      |> Map.new(fn {key, value} -> {key, String.trim(to_string(value))} end)
      |> Map.reject(fn {_key, value} -> value == "" end)
      |> Map.put("thread_id", socket.assigns.thread_id)

    case call_tool(socket, "invitation.create", args) do
      {:ok, %{invitation_url: link, invitation: invitation} = answer} ->
        {:noreply,
         socket
         |> assign(:invite_made, %{
           link: link,
           local: Map.get(answer, :local_only, false),
           app: invitation[:app_code]
         })
         |> assign(:invite_typed, %{"name" => "", "request" => ""})
         |> assign(:inviting?, false)}

      # The refused request stays in its field beside the refusal.
      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:invite_typed, Map.take(params, ["name", "request"]))
         |> put_flash(:error, "No link was made: #{error_message(reason)}")}
    end
  end

  # What is typed into the invite form, read as it is typed.
  def handle_event("invite_form_changed", params, socket),
    do: {:noreply, assign(socket, :invite_typed, Map.take(params, ["name", "request"]))}

  # Said as the switch is turned on, for everyone to read: in the header it
  # would take its line from the messages, few on a phone. Changes close
  # together wake Aqua once.
  @tells_aqua "Changes here now wake your Aqua; moving a card does not. Each time is a turn on your model."

  # The person's own switch, turned to the other side of what this view
  # last read of it.
  def handle_event("tell_aqua", _params, socket) do
    on = not tell_aqua?(socket.assigns)

    tool(socket, "shared_thread.tell_aqua", %{"on" => on}, fn socket, _set ->
      socket = socket |> load_people() |> clear_flash(:info)
      if on, do: put_flash(socket, :info, @tells_aqua), else: socket
    end)
  end

  # A tincture chosen from the insert's list: found among the person's
  # own, it opens the sharing sheet preset with it and this thread.
  # Anything else opens nothing.
  def handle_event("insert", %{"tincture" => reference}, socket) when is_binary(reference) do
    socket = assign(socket, :inserts, nil)

    case own_tincture(socket, reference) do
      {:ok, name} -> {:noreply, share_sheet(socket, reference, name)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("insert", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_insert", _params, %{assigns: %{inserts: nil}} = socket) do
    inserts =
      for tincture <- Prism.TinctureRegistry.list_tinctures(socket.assigns.context),
          not Frames.canvas?(tincture),
          do: %{reference: Frames.ref_of(tincture), name: tincture.name}

    {:noreply, assign(socket, :inserts, Enum.sort_by(inserts, & &1.name))}
  end

  def handle_event("toggle_insert", _params, socket),
    do: {:noreply, assign(socket, :inserts, nil)}

  def handle_event("toggle_rename", _params, socket),
    do: {:noreply, update(socket, :renaming?, &(not &1))}

  def handle_event("rename", %{"title" => title}, socket) do
    tool(socket, "shared_thread.rename", %{"title" => title}, fn socket, _renamed ->
      socket |> assign(:renaming?, false) |> load_thread()
    end)
  end

  def handle_event("ask_archive", _params, socket) do
    {:noreply,
     ask(socket, %{
       title: "Archive this thread for you?",
       sentence:
         "It leaves your list and goes on for the others, who are not told. Bring it back from All threads, where it is marked Archived.",
       label: "Archive thread",
       event: "archive"
     })}
  end

  # What a leave takes is the owner's read (`Sanctum.SharedThreads.leave_effect/3`):
  # whether the person is its last seat, so leaving closes it, and how
  # many of their open windows of it close. The leave takes back what it
  # showed and is refused when that moved.
  def handle_event("ask_leave", _params, %{assigns: %{context: ctx, thread_id: id}} = socket) do
    case Sanctum.SharedThreads.leave_effect(ctx.instance, ctx.user_id, id) do
      {:ok, %{last: last, windows: windows}} ->
        {:noreply,
         ask(socket, %{
           title: "Leave this thread?",
           sentence: leave_sentence(last, windows),
           label: "Leave thread",
           event: "leave",
           params: %{"last" => last}
         })}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("archive", _params, socket) do
    tool(socket, "shared_thread.archive", %{}, fn socket, thread ->
      assign(socket, :thread, thread)
    end)
  end

  def handle_event("unarchive", _params, socket) do
    tool(socket, "shared_thread.unarchive", %{}, fn socket, thread ->
      assign(socket, :thread, thread)
    end)
  end

  # The leave's own sentence goes to the panel that holds the chat too
  # (`{:left_chat, thread, sentence}`): this view goes with the chat, and
  # its flash with it.
  def handle_event("leave", %{"last" => last}, socket) when is_boolean(last) do
    tool(socket, "shared_thread.leave", %{"last" => last}, fn socket, left ->
      sentence =
        left_sentence(
          title(socket.assigns.thread),
          answered(left, :ended),
          answered(left, :visits_revoked)
        )

      if pid = socket.parent_pid,
        do: send(pid, {:left_chat, socket.assigns.thread_id, sentence})

      put_flash(socket, :info, sentence)
    end)
  end

  # ============================================================================
  # The person's shared threads changed
  # ============================================================================

  @impl true
  def handle_info(
        %Cyfr.Bus.SharedThreadChanged{kind: :posted, thread_id: id},
        %{assigns: %{thread_id: id}} = socket
      ),
      do: {:noreply, load_messages(socket)}

  def handle_info(
        %Cyfr.Bus.SharedThreadChanged{kind: :changed, thread_id: id},
        %{assigns: %{thread_id: id}} = socket
      ),
      do: {:noreply, load_thread(socket)}

  # Another thread changed: this one's name may depend on it (two of one
  # title are told apart by their people and day), so it is read again.
  def handle_info(
        %Cyfr.Bus.SharedThreadChanged{kind: :changed},
        %{assigns: %{thread: %{}}} = socket
      ),
      do: {:noreply, reread_name(socket)}

  def handle_info(%Cyfr.Bus.SharedThreadChanged{}, socket), do: {:noreply, socket}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # ============================================================================
  # Reads, each through the tool under the person's seat
  # ============================================================================

  # The thread and its people. One the person no longer sits in answers as
  # a missing one; an archived one is shown as such, with nothing to post.
  defp load_thread(socket) do
    case call(socket, "shared_thread.get", %{}) do
      {:ok, %{status: "active"} = thread} ->
        socket |> assign(:thread, thread) |> assign(:gone, nil) |> load_people()

      {:ok, thread} ->
        socket |> assign(:thread, thread) |> assign(:gone, "This thread has been archived.")

      {:error, {:unavailable, _what}} ->
        put_flash(socket, :error, "This thread cannot be read just now. Try again shortly.")

      {:error, _missing} ->
        socket |> assign(:thread, nil) |> assign(:gone, "You are no longer in this thread.")
    end
  end

  # The thread held may be a write's answer, which carries no name
  # (an archive's, `shared_thread`'s declared `thread` entry): the name read
  # is put, not merely replaced.
  defp reread_name(socket) do
    case call(socket, "shared_thread.get", %{}) do
      {:ok, %{name: name}} -> update(socket, :thread, &Map.put(&1, :name, name))
      {:error, _unread} -> socket
    end
  end

  defp load_people(socket) do
    case call(socket, "shared_thread.people", %{}) do
      {:ok, %{people: people}} ->
        names =
          Enum.reduce(people, socket.assigns.names, fn
            %{user_id: id, name: name}, names -> Map.put(names, id, name)
            _invited, names -> names
          end)

        socket |> assign(:people, people) |> assign(:names, names)

      {:error, _reason} ->
        socket
    end
  end

  # Every message after the last one shown, page by page.
  defp load_messages(%{assigns: %{gone: gone}} = socket) when is_binary(gone), do: socket

  defp load_messages(socket) do
    args = %{"after_seq" => socket.assigns.last_seq, "limit" => @page}

    case call(socket, "shared_thread.messages", args) do
      {:ok, %{messages: []}} ->
        socket

      {:ok, %{messages: messages}} ->
        socket =
          socket
          |> name_authors(messages)
          |> stream(:messages, messages)
          |> assign(:last_seq, List.last(messages).seq)

        if length(messages) >= @page,
          do: load_messages(socket),
          else: socket

      {:error, reason} ->
        Logger.warning("[SharedThreadLive] messages unread: #{inspect(reason)}")
        socket
    end
  end

  # A name for each author, once: people who left are still named.
  defp name_authors(socket, messages) do
    ctx = socket.assigns.context

    names =
      Enum.reduce(messages, socket.assigns.names, fn %{author: author}, names ->
        Map.put_new_lazy(names, author, fn -> People.label(author, ctx) end)
      end)

    assign(socket, :names, names)
  end

  defp call(socket, tool, args),
    do: call_tool(socket, tool, Map.put(args, "thread", socket.assigns.thread_id))

  # A yes or no of the chat's, asked on the layer of the panel that holds
  # it, as the pane beside it asks: its yes comes back to this view as
  # `{:system_layer_ask, event, params}`, through its hook. A chat mounted
  # with no host (a test's isolated mount) asks nothing.
  defp ask(%{parent_pid: pid} = socket, ask) when is_pid(pid) do
    {:ok, prompt} = PrismWeb.SystemLayer.Prompt.ask(ask, self())
    send(pid, {:prompt, self(), prompt})
    socket
  end

  defp ask(socket, _ask), do: socket

  # The sharing sheet, asked on the same layer as the chat's yes or no.
  defp share_sheet(%{parent_pid: pid} = socket, reference, name) when is_pid(pid) do
    prompt =
      Share.prompt(
        %{tincture: reference, name: name},
        Share.threads(socket),
        {:thread, socket.assigns.thread_id}
      )

    send(pid, {:prompt, self(), prompt})
    socket
  end

  defp share_sheet(socket, _reference, _name), do: socket

  # A tincture of the person's own, by its reference with no version, read
  # in the person's own registry: its name, or `:error`.
  defp own_tincture(socket, reference) do
    with {:ok, %Prima.EntryRef{kind: "t", version: nil, name: name}} <-
           Prima.EntryRef.parse(reference),
         {:ok, _entry} <- call_tool(socket, "entry.inspect", %{"reference" => reference}) do
      {:ok, name}
    else
      _not_own -> :error
    end
  end

  @impl true
  def handle_async(:add, {:ok, {tag, result}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        assign(socket, :adding?, false),
        tag,
        &{:noreply, added(&1, result)}
      )

  # Only the node's shutdown stops it (`run_to_end/2`).
  def handle_async(:add, {:exit, _reason}, socket), do: {:noreply, socket}

  # The add, off the event and run to its end: a person added stays added
  # if the pane goes.
  defp add(socket, name) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    args = %{"handle" => name, "thread" => socket.assigns.thread_id}

    socket
    |> assign(:adding?, true)
    |> start_async(
      :add,
      fn ->
        {tag,
         {name, run_to_end(ctx.instance, fn -> call_tool(ctx, "shared_thread.add", args) end)}}
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  # The panel that holds the chat hears who was added (`{:person_added,
  # thread, name}`), and drops its refusal of them.
  defp added(socket, {name, {:ok, _added}}) do
    if pid = socket.parent_pid,
      do: send(pid, {:person_added, socket.assigns.thread_id, name})

    socket
    |> load_people()
    |> put_flash(
      :info,
      "Added. If they have never signed in here, their seat waits for their first sign-in."
    )
  end

  defp added(socket, {_name, {:error, reason}}),
    do: put_flash(socket, :error, error_message(reason))

  # A control's call, and what the pane does when it answers.
  defp leave_sentence(true, windows),
    do:
      "You are the last person in it: leaving closes it. Your messages stay in it." <>
        windows_closing(windows)

  defp leave_sentence(false, windows),
    do: "Your messages stay in it for the people who remain." <> windows_closing(windows)

  defp windows_closing(0), do: ""
  defp windows_closing(1), do: " The window of it you have open closes."
  defp windows_closing(n), do: " The #{n} windows of it you have open close."

  defp left_sentence(chat, true, revoked),
    do: "You left #{chat}, and it closed." <> closed(revoked)

  defp left_sentence(chat, _ended, revoked), do: "You left #{chat}." <> closed(revoked)

  defp closed(1), do: " 1 open window of it closed."
  defp closed(n) when is_integer(n) and n > 1, do: " #{n} open windows of it closed."
  defp closed(_none), do: ""

  # A field of a tool's answer, with atom keys from a direct handler and
  # string keys through the wire.
  defp answered(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp tool(socket, tool, args, done) do
    case call(socket, tool, args) do
      {:ok, result} -> {:noreply, done.(socket, result)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  # A post, and what its answer does: a refusal stands as the pane's error
  # until dismissed or until a later post goes through, which takes away
  # that refusal and no error about another act.
  defp post(socket, tool, args) do
    case call(socket, tool, args) do
      {:ok, _message} -> {:noreply, sent(socket)}
      {:error, reason} -> {:noreply, post_refused(socket, error_message(reason))}
    end
  end

  defp post_refused(socket, sentence),
    do: socket |> assign(:post_refused, sentence) |> put_flash(:error, sentence)

  defp sent(socket) do
    refused = socket.assigns.post_refused

    socket =
      if refused != nil and Phoenix.Flash.get(socket.assigns.flash, :error) == refused,
        do: clear_flash(socket, :error),
        else: socket

    socket
    |> assign(:post_refused, nil)
    |> assign(:input, "")
    |> drop_files()
    |> load_messages()
    |> push_event("scroll:bottom", %{id: "shared-messages"})
  end

  # The files waiting in the box, read and left there: a refused post keeps
  # them, as it keeps the words, and `sent/1` lets go of both.
  defp files(socket) do
    files =
      consume_uploaded_entries(socket, :files, fn %{path: path}, entry ->
        # arca:bypass-ok=D — Plug-managed upload tmp file.
        bytes = File.read!(path)

        {:postpone,
         %{
           "filename" => entry.client_name,
           "media_type" => entry.client_type,
           "data" => Base.encode64(bytes)
         }}
      end)

    {:ok, files}
  rescue
    e ->
      Logger.warning(
        "[SharedThreadLive] reading uploads failed: #{Prima.LogFilter.exception_message(e)}"
      )

      {:error, "The files could not be read — nothing was sent."}
  end

  defp drop_files(socket),
    do:
      Enum.reduce(
        socket.assigns.uploads.files.entries,
        socket,
        &cancel_upload(&2, :files, &1.ref)
      )

  defp person_name(person) do
    name = person |> String.trim() |> String.trim_leading("@")

    if Prima.EntryRef.valid_personal_slug?(name),
      do: {:ok, name},
      else:
        {:error,
         "A name is lowercase letters and digits joined by single hyphens, at most 39 characters."}
  end

  # ============================================================================
  # Render
  # ============================================================================

  # The reader's own switch, as their entry among the people carries it.
  defp tell_aqua?(%{people: people, context: %{user_id: user_id}}),
    do: match?(%{tell_aqua: true}, Enum.find(people, &match?(%{user_id: ^user_id}, &1)))

  @doc """
  What a pair is, said wherever one is opened, in words a keyboard and a
  phone read as well as a pointer's hover.
  """
  @spec dm_note() :: String.t()
  def dm_note, do: "Direct message. Whoever runs the machine this CYFR runs on can read it."

  @doc """
  The title a shared thread is shown under, its header, its composer and
  the canvas alike: its one name, as `Sanctum.SharedThreads.get/3` reads
  it (`name`).
  """
  @spec title(map()) :: String.t()
  def title(%{name: name}) when is_binary(name), do: name
  def title(_thread), do: "Thread"

  # Whether the name says more than the title: another chat has that title.
  defp shares_title?(%{title: title, name: name}),
    do: match?({_head, <<_, _::binary>>}, Sanctum.SharedThreads.name_parts(title, name))

  defp shares_title?(_thread), do: false

  defp pair?(%{kind: "pair"}), do: true
  defp pair?(_thread), do: false

  defp attachment_path(thread_id, message_id, %{"stored_name" => stored}),
    do: "/shared/#{thread_id}/attachments/#{message_id}/#{URI.encode(stored)}"

  @doc """
  Who wrote `msg`, as the person `user_id` reads it: "You" for their own
  line, else the name `names` holds for its author.
  """
  @spec author(%{author: String.t()}, %{String.t() => String.t()}, String.t()) :: String.t()
  def author(%{author: user_id}, _names, user_id), do: "You"
  def author(%{author: author}, names, _user_id), do: Map.get(names, author, "Someone")

  attr :msg, :map, required: true
  attr :name, :string, required: true
  attr :thread_id, :string, required: true
  attr :addresses, :list, required: true

  @doc """
  A line of the chat as it draws it: who wrote it (`name`, credited as
  `PrismWeb.People.credit/2` credits a copy of their assistant's line),
  when, in the reader's zone once the hook around it has written it (the
  chat's `LocalTimes`, the floating layer's `AquaFloat`), its words and
  its files. The panel's floating lines (`PrismWeb.AquaPanelLive`) draw a
  chat's line by it too.

  Its words' links (`Prima.Links.of/1`), whoever wrote them, are each
  told apart against this CYFR's origins, `addresses`
  (`Prima.Links.kind/2`): a visit of a share is a live navigation to
  `/visit/<share>` at the reader's own address, a web address opens in a
  new tab with no opener and no referrer, and any other address of this
  CYFR stays text, as every other word does, escaped.
  """
  def line(assigns) do
    ~H"""
    <p class="text-xs text-gray-500">
      <span class="font-medium text-gray-300">{People.credit(@name, @msg.shared_agent)}</span>
      <.local_time at={DateTime.to_iso8601(@msg.inserted_at)} />
    </p>
    <p
      :if={@msg.content != ""}
      class="whitespace-pre-wrap text-gray-200"
      phx-no-format
    ><%= for part <- words(@msg.content, @addresses) do %><%= case part do %><% {:visit, text, path} -> %><.link navigate={path} class="text-blue-300 underline hover:text-blue-200" data-link="visit">{text}</.link><% {:web, text} -> %><a href={text} target="_blank" rel="noopener noreferrer" class="text-blue-300 underline hover:text-blue-200" data-link="web">{text}</a><% {:text, text} -> %>{text}<% end %><% end %></p>
    <ul :if={@msg.attachments != []} class="mt-1 flex flex-wrap gap-1">
      <li :for={ref <- @msg.attachments}>
        <a
          href={attachment_path(@thread_id, @msg.id, ref)}
          class="rounded bg-gray-800 px-2 py-0.5 text-xs text-blue-300 hover:text-blue-200"
        >
          {ref["filename"]}
        </a>
      </li>
    </ul>
    """
  end

  # A line's words in order, each link drawn at the place
  # `Prima.Links.places/1` found it and as `Prima.Links.kind/2` reads it: a
  # visit with its path, a web address, or text, as is every other word.
  # The places count UTF-16 code units, so the line is cut in that form.
  defp words(text, addresses) do
    units = :unicode.characters_to_binary(text, :utf8, :utf16)

    {parts, from} =
      Enum.reduce(Prima.Links.places(text), {[], 0}, fn place, {parts, from} ->
        before = {:text, cut(units, from, place.start)}
        {[link_part(place.url, addresses), before | parts], place.end}
      end)

    Enum.reverse([{:text, cut(units, from, div(byte_size(units), 2))} | parts])
  end

  # The text between two places of a UTF-16 text, as UTF-8.
  defp cut(units, from, to),
    do: :unicode.characters_to_binary(binary_part(units, from * 2, (to - from) * 2), :utf16)

  defp link_part(link, addresses) do
    case Prima.Links.kind(link, addresses) do
      {:visit, share} -> {:visit, link, "/visit/" <> share}
      :web -> {:web, link}
      :none -> {:text, link}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="shared-thread" phx-hook="LocalTimes" class="flex h-full min-h-0 flex-1 flex-col">
      <header
        id="shared-header"
        class="space-y-2 border-b border-gray-800 px-4 py-2"
        aria-label="Thread"
      >
        <%!-- The title keeps at least 8rem: beside the docked panel the
              actions wrap onto a line of their own below it. It is one
              line at every width, so the header keeps its height; a name
              that shares its title is cut at its start, its end being what
              tells it apart. --%>
        <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
          <h2
            id="shared-title"
            title={@thread && title(@thread)}
            class={[
              "min-w-32 flex-1 truncate text-left text-sm font-medium text-gray-200",
              shares_title?(@thread) && "[direction:rtl]"
            ]}
          >
            <bdi dir="ltr">{if @thread, do: title(@thread), else: "Thread"}</bdi>
          </h2>
          <div :if={@thread != nil and is_nil(@gone)} class="flex flex-wrap items-center gap-1">
            <button
              :if={not pair?(@thread)}
              type="button"
              id="shared-rename"
              phx-click="toggle_rename"
              class="rounded px-2 py-1 text-xs text-gray-400 hover:bg-gray-800 hover:text-gray-200"
            >
              Rename
            </button>
            <button
              :if={not pair?(@thread)}
              type="button"
              id="shared-invite"
              phx-click="toggle_invite"
              class="rounded px-2 py-1 text-xs text-gray-400 hover:bg-gray-800 hover:text-gray-200"
            >
              Invitation link
            </button>
            <button
              :if={not @thread.archived_by_you}
              type="button"
              id="shared-archive"
              phx-click="ask_archive"
              class="rounded px-2 py-1 text-xs text-gray-400 hover:bg-gray-800 hover:text-gray-200"
            >
              Archive
            </button>
            <button
              :if={@thread.archived_by_you}
              type="button"
              id="shared-unarchive"
              phx-click="unarchive"
              class="rounded px-2 py-1 text-xs text-gray-400 hover:bg-gray-800 hover:text-gray-200"
            >
              Bring back
            </button>
            <button
              :if={not pair?(@thread)}
              type="button"
              id="shared-leave"
              phx-click="ask_leave"
              class="rounded px-2 py-1 text-xs text-gray-400 hover:bg-gray-800 hover:text-red-300"
            >
              Leave
            </button>
          </div>
        </div>

        <%!-- One line at every width, not wrapping, its words whole within
      a phone's 288 pixels and the docked panel's at 1024: the chat below
      follows its newest post through a narrowing only while this header's
      height holds, so nothing more is drawn here on point, focus or tap;
      the rest of what it means is the switch's described-by text, and what
      it costs is said as it is turned on. --%>
        <button
          :if={@thread != nil and is_nil(@gone)}
          type="button"
          id="shared-tell-aqua"
          role="switch"
          aria-checked={to_string(tell_aqua?(assigns))}
          aria-describedby="shared-tell-aqua-note"
          phx-click="tell_aqua"
          class={[
            "max-w-full truncate whitespace-nowrap rounded px-1.5 py-0.5 text-[11px]",
            if(tell_aqua?(assigns),
              do: "bg-blue-600 text-white",
              else: "border border-gray-700 text-gray-400 hover:bg-gray-800"
            )
          ]}
        >
          Tell my Aqua when a card or the canvas changes
        </button>
        <p
          :if={@thread != nil and is_nil(@gone)}
          id="shared-tell-aqua-note"
          class="sr-only"
        >
          Aqua gets CYFR's note that it changed, never anyone's words.
        </p>

        <form
          :if={@renaming? and @thread != nil and is_nil(@gone)}
          id="shared-rename-form"
          phx-submit="rename"
          class="flex gap-2"
        >
          <input
            type="text"
            name="title"
            value={@thread.title}
            required
            maxlength="200"
            aria-label="Title"
            class="flex-1 rounded border border-gray-700 bg-gray-950 px-2 py-1 text-xs text-white"
          />
          <button type="submit" class="rounded bg-blue-600 px-2 py-1 text-xs text-white">
            Save
          </button>
        </form>

        <form
          :if={@inviting? and @thread != nil and is_nil(@gone)}
          id="shared-invite-form"
          phx-change="invite_form_changed"
          phx-submit="invite_link"
          class="flex flex-wrap gap-2"
        >
          <%!-- The form follows the width it is given: beside the docked
              panel its fields and its button wrap onto lines of their
              own. --%>
          <input
            type="text"
            name="name"
            value={@invite_typed["name"]}
            maxlength="39"
            placeholder="Their @name (optional)"
            aria-label="Their @name (optional)"
            class="min-w-0 flex-[1_1_10rem] rounded border border-gray-700 bg-gray-950 px-2 py-1 text-xs text-white"
          />
          <input
            :if={@linkable?}
            type="text"
            name="request"
            value={@invite_typed["request"]}
            placeholder="Their CYFR app's request (optional)"
            aria-label="Their CYFR app's request (optional)"
            class="min-w-0 flex-[1_1_10rem] rounded border border-gray-700 bg-gray-950 px-2 py-1 text-xs text-white"
          />
          <button type="submit" class="rounded bg-blue-600 px-2 py-1 text-xs text-white">
            Make the link
          </button>
        </form>
        <.request_check
          :if={@inviting? and @thread != nil and is_nil(@gone)}
          id="shared-invite-check"
          request={@invite_typed["request"]}
          class="text-xs text-gray-300"
        />
        <p
          :if={@inviting? and @may_invite? and @thread != nil and is_nil(@gone) and not @linkable?}
          id="shared-invite-no-link"
          class="text-xs text-gray-400"
        >
          {no_link_words()}
        </p>
        <p
          :if={@inviting? and @may_invite? and @thread != nil and is_nil(@gone) and @linkable?}
          id="shared-invite-private"
          class="text-xs text-gray-400"
        >
          For someone who will use the CYFR app rather than a browser: send them this CYFR's
          link first<span :if={@server_link}>, <span
            id="shared-invite-server-link"
            class="select-all break-all text-gray-200"
          >{@server_link}</span></span>. Their app shows a request; paste it above, and the
          link you make admits that app alone.<span :if={!@server_link}> This CYFR's link is not connected yet.</span>
        </p>

        <p :if={@invite_made} id="shared-invite-link" class="text-xs text-gray-400">
          Give this link to the person you invite; it admits one person, once, for seven days,
          and Settings lists it until then, where you can revoke it:
          <span class="select-all break-all text-gray-200">{@invite_made.link}</span><span :if={
            @invite_made.app
          }>. They paste it into their app's <strong>Connect</strong>.</span>
        </p>
        <p
          :if={@invite_made && @invite_made.local}
          id="shared-invite-local"
          class="text-xs text-yellow-400"
        >
          This address opens only on this computer. To invite someone on another computer, make
          CYFR reachable there first with <code>cyfr access</code>.
        </p>

        <ul :if={@people != []} id="shared-people" class="flex flex-wrap gap-1" aria-label="People">
          <li
            :for={person <- @people}
            class="flex items-center gap-1 rounded bg-gray-800/70 px-2 py-0.5 text-xs text-gray-300"
          >
            <%= if person.status == "invited" do %>
              <span class="truncate max-w-[14rem]">{person[:name] || person.identifier}</span>
              <span class="text-gray-500">not on this CYFR yet, invited</span>
              <button
                :if={not pair?(@thread)}
                type="button"
                phx-click="withdraw"
                phx-value-identifier={person.identifier}
                class="text-gray-500 hover:text-red-300"
              >
                Withdraw
              </button>
            <% else %>
              <span class="truncate max-w-[14rem]">
                {if person.user_id == @context.user_id, do: "You", else: person.name}
              </span>
              <button
                :if={not pair?(@thread) and person.user_id != @context.user_id}
                type="button"
                phx-click="ask_remove"
                phx-value-user-id={person.user_id}
                class="text-gray-500 hover:text-red-300"
              >
                Remove
              </button>
            <% end %>
          </li>
        </ul>

        <form
          :if={@thread != nil and is_nil(@gone) and not pair?(@thread)}
          id="shared-add"
          phx-submit="add"
          class="flex gap-2"
        >
          <input
            type="text"
            name="person"
            placeholder="Add someone by @name"
            aria-label="Add someone by @name"
            class="flex-1 rounded border border-gray-700 bg-gray-950 px-2 py-1 text-xs text-white placeholder-gray-500"
          />
          <button
            type="submit"
            disabled={@adding?}
            class="rounded bg-gray-700 px-2 py-1 text-xs text-gray-100 disabled:opacity-50"
          >
            {if @adding?, do: "Adding…", else: "Add"}
          </button>
        </form>

        <%!-- The chat is nested in the panel, whose page draws no flash of
           the chat's own: its messages are drawn here. --%>
        <.flash
          :for={kind <- [:info, :error]}
          :if={Phoenix.Flash.get(@flash, kind)}
          id={"shared-flash-#{kind}"}
          kind={kind}
          message={Phoenix.Flash.get(@flash, kind)}
        />
      </header>

      <p :if={@gone} id="shared-gone" class="px-4 py-3 text-sm text-gray-400">{@gone}</p>

      <div
        id="shared-messages"
        phx-hook="ScrollBottom"
        phx-update="stream"
        class="flex-1 space-y-3 overflow-y-auto px-4 py-3"
        aria-live="polite"
      >
        <div :for={{dom_id, msg} <- @streams.messages} id={dom_id} class="text-sm">
          <.line
            msg={msg}
            name={author(msg, @names, @context.user_id)}
            thread_id={@thread_id}
            addresses={@addresses}
          />
        </div>
      </div>

      <form
        :if={@thread != nil and is_nil(@gone)}
        id="shared-composer"
        phx-submit="post"
        phx-change="validate"
        class="flex min-h-0 flex-col gap-2 border-t border-gray-800 p-3"
      >
        <p
          :if={@thread.kind == "pair"}
          id="shared-pair-note"
          class="text-[11px] leading-tight text-gray-500"
        >
          {dm_note()}
        </p>
        <%!-- The waiting files and the insert's list scroll; attach, Insert,
             the box and Send below them never leave the panel. It is drawn
             empty too: put in front of them it would have the browser make
             them anew, and the key pressed next, Escape on the list, would
             reach nothing. --%>
        <div
          id="shared-composer-above"
          class={[
            "min-h-0 space-y-2 overflow-y-auto",
            (@uploads.files.entries == [] and is_nil(@inserts)) && "hidden"
          ]}
        >
          <div :if={@uploads.files.entries != []} class="flex flex-wrap gap-1">
            <div
              :for={entry <- @uploads.files.entries}
              class="flex items-center gap-1 rounded bg-gray-800 px-2 py-0.5 text-xs"
            >
              <span class="max-w-[12rem] truncate text-gray-300">{entry.client_name}</span>
              <.upload_refusal upload={@uploads.files} entry={entry} />
              <button
                type="button"
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                class="inline-flex min-h-6 min-w-6 items-center justify-center text-gray-500 hover:text-red-400"
                aria-label="Remove"
              >
                ×
              </button>
            </div>
            <.upload_refusal upload={@uploads.files} />
          </div>
          <ul
            :if={@inserts}
            id="shared-insert-list"
            class="max-h-40 overflow-y-auto rounded-md border border-gray-700 bg-gray-900 py-1 text-sm"
          >
            <li :for={tincture <- @inserts}>
              <button
                type="button"
                phx-click="insert"
                phx-value-tincture={tincture.reference}
                class="w-full px-3 py-1 text-left text-gray-200 hover:bg-gray-800"
              >
                {tincture.name}
              </button>
            </li>
            <li :if={@inserts == []} class="px-3 py-1 text-gray-500">
              No tinctures of yours to share.
            </li>
          </ul>
        </div>
        <div class="flex shrink-0 items-end gap-2">
          <label
            class="relative cursor-pointer rounded-md border border-gray-700 bg-gray-800 px-2 py-2 text-sm text-gray-400 hover:bg-gray-700 has-focus-visible:border-blue-500"
            title="Attach files"
          >
            <%!-- Unseen, not hidden: the keyboard's way to the files. --%>
            <span aria-hidden="true">📎</span>
            <.live_file_input
              upload={@uploads.files}
              class="sr-only"
              aria-label="Attach files"
            />
          </label>
          <button
            type="button"
            id="shared-insert"
            phx-click="toggle_insert"
            aria-expanded={to_string(@inserts != nil)}
            title="Share a tincture in this chat"
            class="rounded-md border border-gray-700 bg-gray-800 px-2 py-2 text-sm text-gray-400 hover:bg-gray-700"
          >
            Insert
          </button>
          <textarea
            id="shared-input"
            name="content"
            phx-hook="AquaChat"
            data-author={@context.user_id}
            data-thread={@thread_id}
            phx-change="update_input"
            rows="1"
            placeholder="Message"
            aria-label={"Write to " <> title(@thread)}
            aria-describedby={@thread.kind == "pair" && "shared-pair-note"}
            class="max-h-40 flex-1 resize-none overflow-y-auto rounded-md border border-gray-700 bg-gray-950 px-3 py-1.5 text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:outline-none"
          >{@input}</textarea>
          <button
            type="submit"
            title="Send (Enter). Shift+Enter makes a new line."
            aria-label="Send (Enter). Shift+Enter makes a new line."
            class="rounded-md bg-blue-600 px-4 py-2 text-sm font-medium text-white hover:bg-blue-500"
          >
            Send
          </button>
        </div>
      </form>
    </div>
    """
  end
end
