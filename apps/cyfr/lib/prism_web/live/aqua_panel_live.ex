# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaPanelLive do
  @moduledoc """
  The frame's left side: the strip, the two doors' lists and the one panel
  that holds the thread or chat picked, over the desktop and every page
  drawn over it.

  On the desk the strip (`#aqua-strip`) stands at the screen's left edge
  whether or not the panel is open. CYFR's mark and the person's @name
  head it. Its row holds today's daily thread
  first, then every workspace thread not archived and every chat, the
  latest activity first, in one order (`strip/1`): an icon of two letters
  of the thread's name at most on a tint its id gives, square for a
  thread of the person's own and round for people, with one mark
  (`PrismWeb.Sparkle.sparkle/1`) while any post in it is new or it waits
  on the person, and its name beside it where the strip has room
  (`assets/css/aqua_panel.css`). Its words say which, and how many, to a
  screen reader, and under the pointer or the keyboard. Its place is its last activity, the time of the last post written
  in it, the person's own included, or its making before any, and the
  order, the counts and the lists' rows are one read (`read_threads/1`). A
  press is that row's. The strip draws as many as fit (`AquaStrip`,
  `assets/js/aqua_panel/`). After them + offers new work with Aqua
  (`new_work`) and a new chat (`people`). At its foot stand Aqua's button,
  with Aqua's face, and Chats, each with the same mark and the words of
  all that stands behind it (`doors/1`), Tinctures, which opens the shell's door to them (`#shell-door`,
  `PrismWeb.ShellLive.Door`), and Settings. A person with no athanor of
  their own has the foot's last two alone, and the door's button only
  while something is shared with them. In the hand the foot
  is a bar along the screen's bottom and there is no row.

  ## The two doors

  Aqua's button opens Aqua's list and Chats opens Chats' (`door`); either
  pressed again while its list shows leaves it. The list
  (`#aqua-panel-list`) stands in the panel's place.

  Aqua's holds the person's own threads only: Today, today's daily thread,
  with its new posts and Needs you; and Work, every workspace thread of
  the person's not archived, the latest activity first, whatever their
  state and whatever they have read, from their list of threads read
  whole (`Aqua.threads/2`, the workspace and the shared ones not archived,
  which no window cuts): each by its title, its state
  (`PrismWeb.DisplayHelpers.work_state/1`) and how many posts are new. Its
  + shows today's thread with the box ready: a piece of work starts with
  what the person asks Aqua.

  Chats' holds the threads the person shares with people and did not
  archive (`Sanctum.SharedThreads.listed/2`): each by its one name, a
  pair's its other person's, marked DM, pairs first, each with its unread
  count. Under them People, the people admitted to this CYFR
  (`shared_thread.people_here`), a click on whom finds or makes the pair
  of the two of them (`shared_thread.pair`) and picks it, and where that
  list is cut a field that finds any of them by name; its + shows People
  alone (`starting`). "New group" turns the same list into one with ticks,
  which a search keeps, with a title and a line for the @name of someone
  not here yet: the handle is asked of the registry first, and one that is
  no @name makes nothing; then the thread is made (`shared_thread.create`)
  and each is added (`shared_thread.add`), off the view's process, saying
  who could not be. A name not on this CYFR gets the group's invitation by
  that add: its link and QR code are the chat's own box
  (`PrismWeb.SettingsLive.InvitationLinks.made_link/1`), shown as the
  group's chat opens, and again whenever it is opened while the panel
  lasts; a group made after the person left for another thread says so.

  Each list marks the thread the screen shows. Its search box narrows it
  to the door's threads whose label holds what is typed (`Aqua.threads/2`'s
  `title:`, matched over every thread of theirs, a pair by the other
  person's name): in Aqua's, earlier days and archived threads among them,
  each marked. The control at the list's foot, "Earlier days and archived" in
  Aqua's and "Archived chats" in Chats', shows every thread of the door
  unfiltered, those among them, each marked. A workspace thread's row there shows its tags: a press
  on one narrows the list to the threads that carry it (`tag:`), the tag
  shown beside the title typed with its way out, and the row's edit writes
  its whole list through the person's own action (`thread.tags`), saying a
  refusal under the box; an edit that takes the tag the list is narrowed
  to off the last thread carrying it widens the list again. A slow search
  holds the panel's own events until it answers; the pane and the chat
  take their own.

  The lists are kept current whether the panel is open or not: the
  workspace threads are read again when the person's list announces a
  workspace thread or a removal (`Cyfr.Bus.ThreadListed`), Needs you as
  the daily thread's cards move (`Cyfr.Bus.cards/2`'s `daily`), the chats
  on every change of the person's shared threads
  (`Cyfr.Bus.SharedThreadChanged`, their own read mark's moves included),
  and the people as someone signs in or is signed out
  (`Cyfr.Bus.Session`), never polled.

  ## The panel

  Every row is a pick, and a pick from a list opens the panel on it. The
  shell (`PrismWeb.ShellLive`) owns what the screen shows and tells the
  panel each subject it shows, `{:shown, subject}`: `daily`, a workspace
  thread's id or a shared thread's. A pick of a thread of the person's
  athanor turns the panel at once and asks the shell to show the canvas
  it lives in, `{:show_thread, subject}`: a workspace thread's own, the
  daily thread's for a daily thread, its room's for a crew member's
  thread. A pick of a chat reads it under the person's own seat
  (`shared_thread.get`) and asks the shell to show it; the panel turns to
  it when the shell answers. A thread the panel shows already that belongs
  to the thread shown stays: an earlier day on the daily thread's canvas,
  a crew member's thread in its room's. A thread Aqua's turn shows
  (`ui.thread.show`), which the pane hands on, is asked of the shell as it
  is named, and the panel follows the screen. A page the pane hands on to
  open (`{:open_page, href}`) is asked of the shell, which opens it over
  the canvas as it opens any page.

  The panel (`#aqua-panel-sheet`) stands beside the strip, in the list's
  place, with a way back to the list (`back`). Pinned (`pinned`, the
  person's choice, kept as `users.prefs`' `panel_overlay` and changed by
  the button in either header, `pin`), the panel has a place of its own
  while it shows a list, a thread or a chat, and the desktop begins after
  it; otherwise it lies over the canvas, which stays where it is
  (`assets/css/aqua_panel.css`). In the hand it takes the screen. Ctrl+J
  (`toggle`, from the `AquaPanelKeys` hook) opens and closes it on the
  thread on screen, Escape from inside closes it, and a click elsewhere
  leaves it open. Its order among the desktop's layers is
  `PrismWeb.CanvasLive`'s.

  On a thread of the person's athanor the panel is the thread, open as
  `PrismWeb.ThreadPaneLive`, which draws a daily thread as one timeline
  with the days before it; the header's Today returns from an earlier day
  or another thread. On a workspace thread it has two tabs, the thread's
  posts and its steps (`Aqua.steps/3`, worded by Aqua), read when the
  steps tab opens and again as the thread's events arrive while it is
  open.

  On a chat the panel is the chat, `PrismWeb.SharedThreadLive` under the
  person's own seat, which holds every sharing act as a plain click in
  CYFR's code. Aqua is not asked inside it. Its one button, "Ask Aqua
  about this chat" (`ask_aqua`), shows today's daily thread with the chat
  named over it and the box ready (`to` is then `"aqua"`, and the chat's
  view stays mounted, hidden, keeping its draft); "Back to the chat"
  returns (`to_chat`), and Today, or any pick, leaves the chat behind.

  The pane is told the chat Aqua is asked about and the chats it can paste
  into, `{:room, room, paste_to}`, at mount in its session and whenever
  either changes: `room` is `%{"shared_thread_id", "title"}` while Aqua is
  asked about a chat and nil otherwise, and `paste_to` every chat of the
  person's in that shape, in the list's order. It is told whether it is in
  sight, `{:in_sight, boolean}`: not while the chat, the Steps tab, a list
  or a closed panel hides it or has the person's eye. The chat's read mark
  (`Sanctum.SharedThreads.mark_read/3`) moves to its newest line when the
  chat comes into sight and as lines land while it shows. A seat's end or
  a thread's close drops the thread from the rows, from the pane's choices
  and its room, and says why.

  Today's daily thread is made through the tool a headless client asks
  (`thread.today`). Only the person opening the panel on it makes it,
  here: Ctrl+J, a panel a reload finds open, the desktop opening it on no
  thread, the daily thread's canvas shown while it is open, "Ask Aqua
  about this chat", + in Aqua's list, and Today; loading the desktop makes
  nothing. Today's count is read without making the thread, today's date
  in the person's zone (`Aqua.today/1`, `Arca.ThreadStorage.day/2`), and
  kept current from their list's announcements; the pane moves the read
  mark while it shows a thread. The panel follows the person's day: at
  each announcement of a daily thread, and at each move of the daily
  cards, a move of the person's zone among them (`Aqua.Reading`), it reads
  again the date now in their stored zone, so today moves forwards past
  midnight and backwards after a change of zone; with none announced, it
  reads the date each 30 seconds, as the canvas does. Following it makes
  no thread. While the athanor's seeding has not finished the panel says
  so and offers to try it again (`athanor.provision`).

  The shell opens it, `{:open, tab, ref}`, for a canvas's settings: `ref`
  a pick, or nil for the thread on screen; `tab` `:list`, which shows the
  thread `ref` names alone, or with none the list (the hook moves the
  focus into it), `:aqua`, Aqua asked about the chat `ref` names, or
  `:chat`, the chat itself, Chats' list when no chat is picked. A `ref`
  naming none of the person's threads opens on the pick.

  Closed, the panel follows the thread its next open shows, the workspace
  thread on screen or today's, and its new lines float over the page at
  the strip's foot (`AquaFloat`). Today's thread heard of from the
  person's list, the day's first line making it or the day turning to it,
  is read once, so the lines that made it float too. Each row is drawn by
  the pane's own rule (`PrismWeb.ThreadPaneLive.line/1`) and the text
  being written by its `writing/1`; the floating layer is inert, so the
  page under it takes every press, and it reads, sends and marks nothing:
  a line that only floated stays unread. With a chat on screen, today's
  lines float and the chat's beside them: each heard of on the person's
  shared threads' topic, as the chat hears it, read once through their own
  seat (`Sanctum.SharedThreads.tail/4`) and drawn by the chat's own rule
  (`PrismWeb.SharedThreadLive.line/1`), each marked with its chat, its
  links drawn and, the layer being inert, never pressed. Each reading of
  the chats tells the floating layer which chats may float, none when it
  fails; once the person no longer sits in a chat, or it is archived,
  every line of it is taken down there. The layer's hook destroyed, as a
  lost connection destroys it, takes every line with it. Another thread's
  lines are counted in its words, under its mark.

  Nested in the desktop, which stays while the person moves between the
  pages drawn over it, so the panel stays open across them; it remounts
  with the document. Whether it is open is kept per browser session
  (`Arca.Cache`, under a hash of the session token), so the panel a person
  left open is the panel they find after a reload, on the thread on
  screen. The panel establishes the session itself and narrows to the
  person's own athanor (`CyfrWeb.ContextGuard.refocus/2`). The dead render
  is the strip's box and Settings; the athanor, the lists and the kept
  state are read on the connected mount, once.

  The asks of both views, the pane's grants and yes-or-no, the chat's
  Remove, Archive and Leave, and the sharing sheet either opens (Aqua's
  offer, the chat's insert), are placed on the panel's own
  system layer (`PrismWeb.SystemLayer`, DOM id `system-layer-panel`),
  under the panel's context, each answer reaching the view that asked.
  That layer hears the facts of its own changes' records alone
  (`listen: :own`), so a sheet confirmed on any of the person's screens
  makes its share here; the page's own layer shows the person's other
  confirmations.
  """

  use PrismWeb, :live_view

  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.{ThreadEvent, ThreadListed}
  alias Phoenix.LiveView.JS
  alias PrismWeb.{SharedThreadLive, SystemLayer, ThreadPaneLive}
  alias PrismWeb.SettingsLive.InvitationLinks
  alias Sanctum.Tenancy.Athanors

  @kept_ttl_ms :timer.hours(24)
  @layer "system-layer-panel"

  # The thread's events after which its steps are read again.
  @step_events [:message, :tool_activity, :turn_started, :turn_paused, :turn_finished]

  # How often the person's day is read again with nothing announced.
  @day_ms 30_000

  # The newest lines of a chat one read floats, at most.
  @chat_tail 20

  on_mount({CyfrWeb.ContextGuard, :protected})

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount(PrismWeb.SystemLayer.Hook)

  @impl true
  def mount(_params, session, socket) do
    token = CyfrWeb.SessionCookie.token(session, socket.assigns.context.instance)

    socket =
      socket
      |> assign(:phase, :pending)
      # This CYFR's origins, against which a floating chat line's links
      # are told apart (`PrismWeb.SharedThreadLive.line/1`).
      |> assign(:addresses, Sanctum.addresses(socket.assigns.context.instance))
      |> assign(:athanor, nil)
      |> assign(:kept, nil)
      |> assign(:open, false)
      |> assign(:thread, nil)
      |> assign(:day, nil)
      |> assign(:today, nil)
      |> assign(:unread, 0)
      |> assign(:all, nil)
      |> assign(:pane, nil)
      |> assign(:daily_waits, false)
      |> assign(:screen, "daily")
      |> assign(:tab, "thread")
      |> assign(:steps, nil)
      |> assign(:followed, nil)
      # The followed thread's new lines while the panel is closed: each row
      # it draws, its workspace threads as they are now, and the running
      # turn's text being written (`ThreadPaneLive.streamed/3`).
      |> stream_configure(:afloat, dom_id: &("aqua-panel-afloat-line-" <> &1.id))
      |> stream(:afloat, [])
      |> assign(:afloat_works, %{})
      |> assign(:afloat_titles, %{})
      |> assign(:writing, {nil, Aqua.stream_new()})
      # The chat on screen whose new lines float, `%{id, seq}`: the newest
      # seq floated, nil until a line is heard after a close or a turn of
      # the screen to it.
      |> assign(:afloat_chat, nil)
      |> assign(:notice, nil)
      # The workspace threads and chats not archived, the latest activity
      # first, nil until a reading of them succeeds; the
      # people the door admits to this CYFR, `%{ref, user_id, name}`, each
      # id held here and only `ref` in the page (a press names a person by
      # it, `with_refs/2`); how many more it admits; and the
      # name typed to find one, nil for everyone.
      |> assign(:threads, nil)
      |> assign(:people, [])
      |> assign(:people_more, 0)
      |> assign(:people_unread, false)
      |> assign(:people_name, nil)
      # The External thread picked, `%{id, kind, label}`; the tab it shows,
      # "chat" or "aqua"; and a pick waiting on the shell, `{id, tab}`.
      |> assign(:external, nil)
      |> assign(:to, "aqua")
      |> assign(:pending, nil)
      # Whether the person is at the list or the pick: in the hand what the
      # sheet shows, on the desk whether the list stands over the canvas.
      |> assign(:showing, "thread")
      # Whether the list shows People alone, for the strip's +.
      |> assign(:starting, false)
      # The door whose list the list shows: "aqua", the person's own
      # threads, or "chats", the ones they share with people.
      |> assign(:door, "aqua")
      # Whether the panel keeps a place of its own beside the strip, which
      # pushes the canvas right, or lies over the canvas (`users.prefs`'
      # `panel_overlay`).
      |> assign(:pinned, true)
      # The group being put together, `%{title, handle, picked}`, or nil:
      # what is typed, so no redraw of the list empties it, and the people
      # ticked, each as `people` held them, so no search unticks one.
      |> assign(:group, nil)
      # The group being made, until its answer comes: `:followed` from
      # Start, `:left` for good once the person closes the panel or turns
      # to a thread (`leave_start/1`); nil while none is being made.
      |> assign(:creating, nil)
      |> assign(:error, nil)
      # What was refused of the groups the person had left, kept whatever
      # they open until they dismiss it.
      |> assign(:late, [])
      # The names a new group could not add, each with why, until each is
      # added there, the person leaves it or turns to another thread, or it
      # is dismissed.
      |> assign(:unadded, [])
      # The invitation each group made for a name not on this CYFR, by the
      # group's id, which its chat shows each time it opens.
      |> assign(:group_links, %{})
      # What the pane was last told, `{room, paste_to}` and in sight.
      |> assign(:told_room, nil)
      |> assign(:told_sight, nil)
      # The asks each chat placed on the layer, by the chat's process.
      |> assign(:chat_asks, %{})

    if connected?(socket) do
      # The desktop opens the panel for a canvas's settings.
      if pid = socket.parent_pid, do: send(pid, {:aqua_panel, self()})

      socket =
        socket
        |> own(token)
        |> restore()
        |> attach_hook(:tell_pane, :after_render, &tell_pane/1)
        |> attach_hook(:follow, :after_render, &follow/1)

      {:ok, socket, layout: false}
    else
      {:ok, socket, layout: false}
    end
  end

  # Your own athanor, focused. A person with no athanor of their own gets
  # nothing.
  defp own(socket, token) do
    ctx = socket.assigns.context

    with {:ok, %{status: "active"} = athanor} <- Athanors.get_by_owner(ctx.instance, ctx.user_id),
         {:ok, focused} <- Sanctum.Context.focus(ctx, athanor),
         {:ok, refocused} <- CyfrWeb.ContextGuard.refocus(socket, focused) do
      # The athanor's own notifications: its seeding ending, or a rename,
      # read again so the line saying it is still being set up goes. The
      # person's list of threads, which keeps the counts and the rows; the
      # daily thread's cards; and the person's shared threads.
      actor = Sanctum.Context.actor(focused)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, focused.user_id))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.cards(actor, "daily"))
      Cyfr.Bus.subscribe_global(focused.instance, Cyfr.Bus.shared_threads(focused.user_id))
      Process.send_after(self(), :day, @day_ms)

      refocused
      |> assign(:phase, :ready)
      |> assign(:athanor, athanor)
      |> assign(:pinned, pinned?(focused))
      |> assign(:kept, {:aqua_panel, token && Prima.Digest.sha256_hex(token)})
    else
      _ -> assign(socket, :phase, :none)
    end
  end

  # A row that cannot be read leaves the panel pinned.
  defp pinned?(%{instance: instance, user_id: user_id}) do
    case Sanctum.Tenancy.Users.get(instance, user_id) do
      {:ok, user} -> Sanctum.Tenancy.Users.prefs(user)["panel_overlay"] != true
      _unread -> true
    end
  end

  # ============================================================================
  # What the session keeps: open or not
  # ============================================================================

  # The list is read whether the panel is open or not; a panel the session
  # left open is opened again, and a closed one reads today's count and,
  # since the desk shows the list beside a closed panel, its people.
  defp restore(%{assigns: %{phase: :ready, kept: key}} = socket) do
    socket = read_threads(socket)

    case Arca.Cache.get(key) do
      {:ok, %{open: true}} -> open_on(socket, nil)
      _ -> read_closed(socket)
    end
  end

  defp restore(socket), do: socket

  defp read_closed(socket),
    do: socket |> count_today() |> read_waits() |> show_list(%{})

  defp remember(%{assigns: %{kept: key, open: open}} = socket) do
    Arca.Cache.put(key, %{open: open}, @kept_ttl_ms)
    socket
  end

  # ============================================================================
  # Today, and the thread shown
  # ============================================================================

  # Today's daily thread as it stands, made by nothing here: its date in
  # the person's zone, the thread of that date if there is one, and how
  # many of its posts the person has not seen, none without one. Unread,
  # what was held stands.
  defp count_today(socket) do
    day = Aqua.today(socket.assigns.context)

    case Threads.day(actor(socket), day) do
      {:ok, today} -> socket |> assign(:day, day) |> held_today(today)
      {:error, :not_found} -> assign(socket, day: day, today: nil, unread: 0)
      {:error, _unread} -> socket
    end
  end

  # Today's daily thread, made if none: the person opened the panel on it.
  # The day may have turned since it was last read, so it is read again
  # whenever the panel opens or returns to today.
  defp make_today(socket) do
    with {:ok, %{id: id}} <- call_tool(socket, "thread.today", %{}),
         {:ok, today} <- Threads.get(actor(socket), id) do
      socket |> assign(:day, today.day) |> held_today(today)
    else
      _unmade -> socket
    end
  end

  defp held_today(socket, today) do
    case Threads.unread(actor(socket), today) do
      {:ok, unread} -> assign(socket, today: today, unread: unread)
      {:error, _unread} -> assign(socket, :today, today)
    end
  end

  # The panel opens on what `ref` names in the person's athanor, reading
  # today's as it stands: a thread, reached as a press reaches it; with no
  # `ref`, or one naming no thread of theirs, on the thread on screen.
  # Whether a daily card waits is read when it opens.
  defp open_on(socket, ref) do
    socket = show_list(socket, %{open: true})

    case own_thread(socket, ref) do
      nil -> show_screen(socket)
      thread -> socket |> count_today() |> reach(thread)
    end
    |> read_waits()
  end

  # A pick from a list, which opens the panel on what is picked.
  defp from_list(%{assigns: %{showing: "list", open: false}} = socket),
    do: socket |> assign(:open, true) |> count_today() |> remember()

  defp from_list(socket), do: socket

  # The door of the thread or chat the panel holds, which a list left
  # without a pick gives back; the list's own with none held.
  defp held_door(%{open: true, external: %{}, to: "chat"}), do: "chats"
  defp held_door(%{open: true}), do: "aqua"
  defp held_door(%{door: door}), do: door

  defp door_button("chats"), do: "aqua-strip-chats"
  defp door_button(_aqua), do: "aqua-panel-button"

  # Whether a card of the daily thread waits on the person, read through
  # a daily thread, since any one reads every day's cards: the one the
  # panel holds, today's or the one shown, or else the newest before
  # today; with none, or unread, what was held stands.
  defp read_waits(%{assigns: assigns} = socket) do
    daily =
      assigns.today || if(daily?(assigns.thread), do: assigns.thread) ||
        earlier_daily(socket)

    case daily && Aqua.cards_counts(socket.assigns.context, daily.id) do
      %{waiting: waiting} -> assign(socket, :daily_waits, waiting > 0)
      _unread -> socket
    end
  end

  defp earlier_daily(socket) do
    case Threads.adjacent_day(actor(socket), Aqua.today(socket.assigns.context), :before) do
      {:ok, daily} -> daily
      _none -> nil
    end
  end

  # A thread of the person's reached: shown here, and the canvas of the
  # thread it lives in asked of the shell, on this screen alone: a
  # workspace thread's own, the daily thread's for a daily thread, its
  # room's for a crew member's thread.
  defp reach(socket, thread) do
    case lives_in(socket, thread) do
      nil -> turn_own(socket, thread)
      subject -> socket |> ask_screen(subject) |> turn_own(thread)
    end
  end

  defp ask_screen(socket, subject) do
    if socket.parent_pid, do: send(socket.parent_pid, {:show_thread, subject})
    socket
  end

  # The thread on screen `thread` lives in: `daily` or a workspace
  # thread's id; nil for one of neither.
  defp lives_in(_socket, %{kind: "daily"}), do: "daily"
  defp lives_in(_socket, %{kind: "workspace", id: id}), do: id

  defp lives_in(socket, %{kind: "crew", parent_id: room}) do
    case own_thread(socket, room) do
      %{kind: kind} = thread when kind in ["daily", "workspace"] -> lives_in(socket, thread)
      _none -> nil
    end
  end

  defp lives_in(_socket, _thread), do: nil

  # The thread on screen: today's for the daily thread, made if none; an
  # External thread's two tabs; a workspace thread's own, or today's when it
  # is no longer found.
  defp show_screen(%{assigns: %{screen: "daily"}} = socket), do: own_today(socket)

  defp show_screen(%{assigns: %{screen: id}} = socket) do
    cond do
      shared?(id) ->
        turn_external(socket, id)

      thread = own_thread(socket, id) ->
        turn_own(socket, thread)

      true ->
        own_today(socket)
    end
  end

  defp own_today(socket) do
    socket = make_today(socket)
    turn_own(socket, socket.assigns.today)
  end

  defp show_today(socket) do
    socket = make_today(socket)
    show(socket, socket.assigns.today)
  end

  # A thread of the person's athanor picked: the panel leaves any External
  # thread and shows it.
  defp turn_own(socket, thread),
    do: socket |> drop_external() |> assign(showing: "thread", door: "aqua") |> show(thread)

  # What the list's red line says of where the person is, ended: dismissed,
  # or they left the chat or turned to another thread.
  defp end_refusal(socket), do: socket |> assign(:error, nil) |> assign(:unadded, [])

  # The news of the thread left, ended as another is shown.
  defp end_news(%{assigns: %{notice: {:info, _left}}} = socket), do: assign(socket, :notice, nil)
  defp end_news(socket), do: socket

  defp show(socket, thread) do
    held = socket.assigns.thread

    if(held && thread && held.id != thread.id, do: end_news(socket), else: socket)
    |> leave_start()
    |> assign(:thread, thread)
    |> assign(:tab, "thread")
    |> assign(:steps, nil)
    |> read_threads()
    |> switch_pane(thread)
  end

  # After each render the panel follows one thread's events (`follows/1`):
  # open, a workspace thread's steps are read again on them; closed, its
  # new lines float (`afloat/3`). Another thread's stop being followed,
  # and nothing of it is being written here.
  defp follow(%{assigns: %{phase: :ready} = assigns} = socket) do
    id = follows(assigns)

    if id == assigns.followed do
      socket
    else
      actor = actor(socket)
      if old = assigns.followed, do: Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.thread(actor, old))
      if id, do: Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, id))
      socket |> assign(:followed, id) |> assign(:writing, {nil, Aqua.stream_new()})
    end
  end

  defp follow(socket), do: socket

  # The thread followed: open, the thread shown; closed, the thread the
  # next open shows (`show_screen/1`), the workspace thread on screen or
  # today's.
  defp follows(%{open: true, thread: thread}), do: thread && thread.id

  defp follows(%{screen: screen, today: today}) do
    if screen == "daily" or shared?(screen), do: today && today.id, else: screen
  end

  # Today's thread, heard of from the person's list while the panel is
  # closed on it: the list announces a row's thread before the row lands
  # (`Aqua.Tape.accept/3`), so the row that made the thread, or turned the
  # day to it, landed before the panel could hear it. The thread is
  # followed from here, then its rows past the person's read mark are read
  # once and float as they would have.
  defp catch_up(%{assigns: %{open: false} = assigns} = socket, %{id: id} = today) do
    if follows(assigns) == id and assigns.followed != id do
      socket = follow(socket)

      case Threads.messages(actor(socket), id, after_seq: today.read_seq) do
        rows when is_list(rows) -> Enum.reduce(rows, socket, &afloat(&2, :message, &1))
        {:error, _unread} -> socket
      end
    else
      socket
    end
  end

  defp catch_up(socket, _today), do: socket

  # A row of the followed thread arriving while the panel is closed floats,
  # drawn by the pane's own rule (`ThreadPaneLive.line/1`): a post it
  # draws, a request with nothing yet filed under it, and a reply on its
  # own. A card's workspace thread is read as it is now, the one read a
  # line costs; nothing here moves a read mark.
  defp afloat(socket, :message, row) do
    if ThreadPaneLive.drawn?(row), do: put_afloat(socket, row), else: socket
  end

  defp afloat(socket, kind, row) when kind in [:request, :reply], do: put_afloat(socket, row)
  defp afloat(socket, _kind, _data), do: socket

  defp put_afloat(socket, row) do
    row = if Aqua.request?(row), do: Map.merge(row, %{replies: [], outcome: nil}), else: row

    socket =
      if ThreadPaneLive.card?(row),
        do:
          update(
            socket,
            :afloat_works,
            &ThreadPaneLive.read_work(&1, socket.assigns.context, row.workspace_id)
          ),
        else: socket

    socket
    |> update(:afloat_titles, &ThreadPaneLive.card_titles(&1, socket.assigns.context, row))
    |> stream_insert(:afloat, row)
  end

  # Closed, the panel floats only what arrives from then on.
  defp sink(socket) do
    socket
    |> stream(:afloat, [], reset: true)
    |> assign(:afloat_works, %{})
    |> assign(:afloat_titles, %{})
    |> assign(:writing, {nil, Aqua.stream_new()})
    |> assign(:afloat_chat, nil)
  end

  # A line posted to the chat on screen while the panel is closed floats
  # beside Aqua's, drawn as the chat draws it
  # (`PrismWeb.SharedThreadLive.line/1`) under the name the person's list
  # knows its writer by, and marked with its chat. Its newest lines are
  # read once, through the person's own seat
  # (`Sanctum.SharedThreads.tail/4`): a thread they no longer sit in, one
  # closed, or one they archived answers as a missing one and nothing of
  # it floats. The
  # first line heard since the panel closed, or since the screen turned to
  # the chat, floats alone; each later read floats what landed after the
  # newest that floated. Nothing is marked.
  defp float_chat(%{assigns: %{phase: :ready, open: false, screen: id}} = socket, id) do
    ctx = socket.assigns.context

    case Sanctum.SharedThreads.tail(ctx.instance, ctx.user_id, id, @chat_tail) do
      {:ok, %{messages: rows}} -> put_chat(socket, id, rows)
      {:error, _unread} -> socket
    end
  end

  defp float_chat(socket, _id), do: socket

  defp put_chat(socket, id, rows) do
    chat =
      case socket.assigns.afloat_chat do
        %{id: ^id} = chat -> chat
        _none -> %{id: id, seq: nil}
      end

    new = if chat.seq, do: Enum.filter(rows, &(&1.seq > chat.seq)), else: Enum.take(rows, -1)
    names = Map.new(socket.assigns.people, &{&1.user_id, &1.name})
    user_id = socket.assigns.context.user_id

    lines =
      for msg <- new do
        %{
          id: "chat-" <> msg.id,
          chat: msg,
          name: SharedThreadLive.author(msg, names, user_id),
          thread_id: id
        }
      end

    seq = if new == [], do: chat.seq, else: List.last(new).seq

    lines
    |> Enum.reduce(socket, &stream_insert(&2, :afloat, &1))
    |> assign(:afloat_chat, %{chat | seq: seq})
  end

  # The chats whose lines may float now, at each reading of the External
  # rows: every open thread the person holds a seat in, the rule each
  # floating line was read by; none when the reading fails, until one
  # succeeds and a line is heard afresh. A closed panel tells its floating
  # layer, which takes down at once every line of any other chat
  # (`AquaFloat`), however many float and whatever the screen has shown
  # since; the server keeps no list of them. A chat no longer among them
  # floats nothing more until a line of it is heard afresh.
  defp keep_chats(socket, rows) do
    chats = Enum.map(rows, & &1.id)

    socket =
      case socket.assigns.afloat_chat do
        %{id: id} -> if id in chats, do: socket, else: assign(socket, :afloat_chat, nil)
        nil -> socket
      end

    if socket.assigns.open,
      do: socket,
      else: push_event(socket, "aqua:afloat_chats", %{chats: chats})
  end

  # The screen turned from the chat whose lines float: what floats of it
  # fades as it would, and a line of it heard after the screen comes back
  # floats alone, as after a close.
  defp left_chat(%{assigns: %{afloat_chat: %{id: id} = chat}} = socket, subject)
       when id != subject,
       do: assign(socket, :afloat_chat, %{chat | seq: nil})

  defp left_chat(socket, _subject), do: socket

  # The steps of the workspace thread shown, while the panel is open on
  # its steps tab; a closed panel reads none, and opens on the thread's
  # posts, its steps read again when the tab is pressed. A read that fails
  # keeps what was shown.
  defp read_steps(
         %{assigns: %{open: true, tab: "steps", thread: %{kind: "workspace", id: id}}} = socket
       ) do
    case Aqua.steps(socket.assigns.context, id) do
      {:ok, steps} -> assign(socket, :steps, steps)
      {:error, _unread} -> socket
    end
  end

  defp read_steps(socket), do: socket

  # The thread shown was deleted, `removed` itself or its room: a crew
  # member's thread whose room stands goes back to that room, and any
  # other to today's thread as the panel holds it, or to the blank slate
  # when today's is the one gone, where the next post makes it again. A
  # closed panel only keeps where its next open lands. An open one closes
  # the thread's menu, which its hook shows and hides, so the menu of the
  # thread that went does not stand over the one it lands on.
  defp leave(socket, removed) do
    landing =
      case socket.assigns.thread do
        %{kind: "crew", parent_id: room} when room != removed -> own_thread(socket, room)
        _room -> nil
      end || socket.assigns.today

    cond do
      not socket.assigns.open -> assign(socket, :thread, landing)
      landing -> socket |> close_menu() |> show(landing)
      true -> socket |> close_menu() |> show(nil)
    end
  end

  defp close_menu(socket), do: push_event(socket, "aqua:close_menu", %{})

  # Every workspace thread and chat of the person's not archived, the
  # latest activity first, each with its count of what is new: one read
  # under the panel's context, for the strip and the list alike. One that
  # fails is said and what was shown stands; one that succeeds leaves what
  # was said standing until the person dismisses it or turns to another
  # thread (`end_refusal/1`).
  defp read_threads(socket) do
    case Aqua.threads(socket.assigns.context, kinds: [:workspace, :shared], archived: false) do
      {:ok, threads} ->
        socket |> assign(:threads, threads) |> keep_chats(chats(threads)) |> relabel()

      {:error, reason} ->
        socket
        |> assign(:error, "Your threads could not be read: #{error_message(reason)}")
        |> keep_chats([])
    end
  end

  defp works(threads), do: Enum.filter(threads || [], &(&1.kind == :workspace))

  # The chats as the list orders them, pairs first, then by name.
  defp chats(threads) do
    for(%{kind: :shared} = chat <- threads || [], do: chat)
    |> Enum.sort_by(&{is_nil(&1.with), String.downcase(&1.title)})
  end

  # The search, open: the whole list, narrowed to the title typed and the
  # tag pressed, read again under the panel's context.
  defp read_all(%{assigns: %{all: %{}}} = socket), do: change_all(socket, %{})
  defp read_all(socket), do: socket

  defp read_list(socket), do: socket |> read_threads() |> read_all()

  # The search's state: the title typed, the tag pressed, the threads read,
  # the one thread whose tags are being edited with its refusal, and
  # whether the foot's control opened it (`every`), which an empty box
  # keeps open.
  defp show_all(socket, every),
    do:
      read_all(
        assign(socket, :all, %{
          title: nil,
          tag: nil,
          threads: [],
          editing: nil,
          refused: nil,
          every: every
        })
      )

  # The list changed by `changes` and read under the panel's context: the
  # filter and its rows are taken together once the read answers, and a
  # read that fails keeps the filter and the rows shown.
  defp change_all(socket, changes) do
    all = Map.merge(socket.assigns.all, changes)

    case Aqua.threads(socket.assigns.context, title: all.title, tag: all.tag) do
      {:ok, threads} -> assign(socket, :all, %{all | threads: threads})
      {:error, _unread} -> socket
    end
  end

  # The list read again after a tag edit: narrowed to a tag that no thread
  # it reads carries any longer, it is widened. A read that fails keeps it.
  defp widen_when_untagged(%{assigns: %{all: %{tag: tag}}} = socket) when is_binary(tag) do
    case change_all(socket, %{}) do
      %{assigns: %{all: %{threads: []}}} = read -> change_all(read, %{tag: nil})
      read -> read
    end
  end

  defp widen_when_untagged(socket), do: socket

  # The tags typed, one between each comma, a piece blank once trimmed
  # left out as the box's own (a doubled or a trailing comma); every other
  # piece goes as typed, for the action's rule to trim, lower and refuse.
  defp typed_tags(text), do: text |> String.split(",") |> Enum.reject(&(String.trim(&1) == ""))

  # What a typed title asks: nil for nothing but spaces.
  defp asked_title(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      _typed -> text
    end
  end

  defp asked_title(_text), do: nil

  # A thread of the person's own athanor, read under the panel's context:
  # an id another athanor holds names nothing here.
  defp own_thread(socket, id) when is_binary(id) and id != "" do
    case Threads.get(actor(socket), id) do
      {:ok, thread} -> thread
      {:error, _none} -> nil
    end
  end

  defp own_thread(_socket, _id), do: nil

  defp actor(socket), do: Sanctum.Context.actor(socket.assigns.context)

  # The pane is one, turned to a thread by message once it has reported
  # in; closed, the panel has no pane, and the next open mounts one on the
  # thread shown.
  defp switch_pane(%{assigns: %{pane: pid}} = socket, thread) when is_pid(pid) do
    send(pid, {:switch_thread, thread && thread.id})
    socket
  end

  defp switch_pane(socket, _thread), do: socket

  # ============================================================================
  # External threads
  # ============================================================================

  # A shared thread's id: what the shell shows for one.
  defp shared?(id), do: is_binary(id) and String.starts_with?(id, "sth_")

  # The chat picked takes its name from the threads just read, since it
  # depends on the others (two chats of one title), so the header and Paste
  # say what the list says. One the person archived stays open on screen
  # though the list leaves it out, and is read by itself.
  defp relabel(%{assigns: %{external: %{id: id} = picked, threads: threads}} = socket) do
    case Enum.find(threads, &(&1.id == id)) do
      %{title: label} -> assign(socket, :external, %{picked | label: label})
      nil -> reread(socket, id)
    end
  end

  defp relabel(socket), do: socket

  # Today's name, before its thread is made too: the title its making
  # writes (`Arca.ThreadStorage.day_title/1`).
  defp daily_name(%{title: title}, _day) when is_binary(title), do: title
  defp daily_name(_today, %Date{} = day), do: Threads.day_title(day)
  defp daily_name(_today, _day), do: nil

  # The list shown with `changes`: the one place its headings, People
  # among them, are made visible (the connect, an opening, Back in the
  # hand, the end of a search or of the foot's whole list) or what People shows
  # changes (a name typed, a press on a person no longer admitted, a
  # sign-in or a denial announced). The
  # people the door admits are read here, so the list shows them as they
  # are now; a read that fails says so and keeps no earlier list as if it
  # were true.
  defp show_list(socket, changes) do
    socket = assign(socket, changes)
    ctx = socket.assigns.context

    case Sanctum.SharedThreads.people_here(ctx.instance, ctx.user_id, socket.assigns.people_name) do
      {:ok, %{people: people, more: more}} ->
        socket
        |> assign(:people, with_refs(people, socket.assigns.people ++ picked(socket.assigns)))
        |> assign(:people_more, more)
        |> assign(:people_unread, false)

      {:error, _unread} ->
        socket |> assign(:people, []) |> assign(:people_more, 0) |> assign(:people_unread, true)
    end
  end

  # A person's ref in the page: random, drawn when they come into the list
  # and theirs while they stay or are ticked, since the list is read again
  # under a press on its way; it names no one outside this process and carries no time.
  defp with_refs(people, shown) do
    refs = Map.new(shown, &{&1.user_id, &1.ref})
    Enum.map(people, &Map.put(&1, :ref, refs[&1.user_id] || person_ref()))
  end

  defp person_ref, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp typed(%{assigns: %{group: %{} = group}} = socket, %{"title" => title, "handle" => handle}),
    do: assign(socket, :group, %{group | title: title, handle: handle})

  defp typed(socket, _params), do: socket

  defp picked(%{group: %{picked: picked}}), do: picked
  defp picked(_assigns), do: []

  # People as drawn: while a group is put together, whoever is ticked and
  # not in the list as searched stands above it.
  defp people_drawn(people, nil), do: people

  defp people_drawn(people, %{picked: picked}),
    do: Enum.reject(picked, &held?(people, &1)) ++ people

  defp held?(people, %{user_id: user_id}), do: Enum.any?(people, &(&1.user_id == user_id))

  # A shared thread read under the person's own seat, when it is asked:
  # one they do not sit in answers as a missing one.
  defp read_shared(socket, id) do
    case PrismWeb.Ops.call_tool(socket, "shared_thread.get", %{"thread" => id}) do
      {:ok, %{status: "active"} = thread} -> {:ok, thread}
      {:ok, _archived} -> {:error, "That thread has been archived."}
      {:error, reason} -> {:error, "That thread cannot be opened: #{error_message(reason)}"}
    end
  end

  # An External thread picked, on the tab `to`: read under the seat, then
  # asked of the shell, the panel opening on it when the shell shows it;
  # already on screen, the panel turns to it at once, opening if closed.
  defp pick_external(socket, id, to) do
    case read_shared(socket, id) do
      {:ok, _thread} ->
        socket =
          socket |> leave_start() |> assign(pending: {id, to}, unadded: [])

        cond do
          socket.assigns.screen != id -> ask_screen(socket, id)
          socket.assigns.open -> turn_external(socket, id)
          true -> socket |> open_on(nil) |> remember()
        end

      {:error, sentence} ->
        assign(socket, :error, sentence)
    end
  end

  # The panel turned to the External thread on screen: its chat, read again
  # under the person's seat, and, for Aqua asked about it, the pane on
  # today's daily thread, made if none.
  defp turn_external(socket, id) do
    case read_shared(socket, id) do
      {:ok, thread} ->
        socket
        |> assign(:external, %{
          id: thread.id,
          kind: thread.kind,
          title: thread.title,
          label: thread.name
        })
        |> land(pending_tab(socket.assigns, "chat"))
        |> end_news()
        |> assign(:error, nil)
        |> show_today()
        |> mark_read()

      {:error, sentence} ->
        socket |> assign(:pending, nil) |> assign(:error, sentence)
    end
  end

  # A chat's ask placed on the layer, its process watched once.
  defp hold_ask(socket, pid, prompt) do
    case SystemLayer.Prompt.id_of(prompt) do
      nil ->
        socket

      id ->
        asks = socket.assigns.chat_asks
        unless Map.has_key?(asks, pid), do: Process.monitor(pid)
        assign(socket, :chat_asks, Map.update(asks, pid, [id], &[id | &1]))
    end
  end

  defp drop_external(socket),
    do: socket |> assign(:external, nil) |> assign(:to, "aqua") |> assign(:pending, nil)

  defp drop_other_pick(%{assigns: %{pending: {subject, _to}}} = socket, subject), do: socket
  defp drop_other_pick(socket, _subject), do: assign(socket, :pending, nil)

  # An External thread shown on the tab `to`.
  defp land(socket, to),
    do: assign(socket, pending: nil, to: to, showing: "thread", door: door_of(to))

  defp door_of("chat"), do: "chats"
  defp door_of(_aqua), do: "aqua"

  # The list before the person: the door's the panel is at.
  defp list_threads(socket), do: show_list(socket, %{showing: "list", starting: false})

  # A door's list before the person, whole.
  defp list_door(socket, door),
    do: show_list(socket, %{showing: "list", starting: false, door: door, all: nil})

  # The tab a pick waiting on the shell asks for, else `default`.
  defp pending_tab(%{pending: {_id, to}}, _default), do: to
  defp pending_tab(_assigns, default), do: default

  # The person has the chat in front of them: everything in it is read. A
  # mark that cannot move is left for the next showing; the count stays as
  # the store last said.
  defp mark_read(%{assigns: %{external: %{id: id}} = assigns} = socket) do
    if chat_in_sight?(assigns) do
      ctx = socket.assigns.context

      case Sanctum.SharedThreads.mark_read(ctx.instance, ctx.user_id, id) do
        :ok -> update(socket, :threads, &read_row(&1, id))
        {:error, _not_marked} -> socket
      end
    else
      socket
    end
  end

  defp mark_read(socket), do: socket

  defp read_row(nil, _id), do: nil
  defp read_row(rows, id), do: Enum.map(rows, &if(&1.id == id, do: %{&1 | unread: 0}, else: &1))

  defp chat_in_sight?(%{open: true, showing: "thread", to: "chat", external: %{}}), do: true
  defp chat_in_sight?(_assigns), do: false

  # The pane shows: the panel open on a thread, its posts tab, and on an
  # External thread while Aqua is asked about it.
  defp in_sight?(%{open: true, showing: "thread", tab: "thread"} = assigns),
    do: is_nil(assigns.external) or assigns.to == "aqua"

  defp in_sight?(_assigns), do: false

  # The chat Aqua is asked about, which each send from the pane carries:
  # the chat picked, once "Ask Aqua about this chat" was pressed in it.
  defp room(%{external: %{} = chat, to: "aqua"}), do: room_of(chat)
  defp room(_assigns), do: nil

  defp room_of(%{id: id, label: label}), do: %{"shared_thread_id" => id, "title" => label}

  # Every External thread the pane can paste into, in the list's order.
  defp paste_to(%{threads: threads}),
    do: for(chat <- chats(threads), do: room_of(%{id: chat.id, label: chat.title}))

  # After each render: the pane is told the room and its choices, and
  # whether it is in sight, whenever either changed since it was last told.
  defp tell_pane(%{assigns: %{pane: pid} = assigns} = socket) when is_pid(pid) do
    room = {room(assigns), paste_to(assigns)}
    sight = in_sight?(assigns)

    socket =
      if assigns.told_room == room do
        socket
      else
        send(pid, {:room, elem(room, 0), elem(room, 1)})
        assign(socket, :told_room, room)
      end

    if assigns.told_sight == sight do
      socket
    else
      send(pid, {:in_sight, sight})
      assign(socket, :told_sight, sight)
    end
  end

  defp tell_pane(socket), do: socket

  # The External thread on screen moved: renamed, archived, or no longer
  # the person's.
  defp reread(socket, id) do
    case PrismWeb.Ops.call_tool(socket, "shared_thread.get", %{"thread" => id}) do
      {:ok, %{status: "active"} = thread} ->
        update(socket, :external, &%{&1 | title: thread.title, label: thread.name})

      {:ok, _archived} ->
        socket |> drop_external() |> assign(:error, "That thread has been archived.")

      {:error, {:unavailable, _what}} ->
        socket

      {:error, _gone} ->
        socket |> drop_external() |> assign(:error, "You are no longer in that thread.")
    end
  end

  # The person left where they pressed Start: the group being made is
  # followed no more, wherever they are when it is made.
  defp leave_start(%{assigns: %{creating: :followed}} = socket),
    do: assign(socket, :creating, :left)

  defp leave_start(socket), do: socket

  # The group and its people, off the event and run to its end: a thread
  # made, or a person added, stays made if the person leaves.
  defp create(%{assigns: %{group: group}} = socket) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> assign(:creating, :followed)
    |> assign(:error, nil)
    |> start_async(
      :create,
      fn -> {tag, run_to_end(ctx.instance, fn -> made(ctx, group) end)} end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp made(ctx, %{title: title, handle: typed, picked: picked}) do
    with {:ok, invited} <- account(ctx, String.trim(typed)),
         {:ok, %{id: id}} <- call_tool(ctx, "shared_thread.create", %{"title" => title}) do
      people = for person <- picked, do: {person.name, %{"user_id" => person.user_id}}

      answers =
        for {name, who} <- people ++ invited,
            do: {name, call_tool(ctx, "shared_thread.add", Map.put(who, "thread", id))}

      unadded = for {name, {:error, reason}} <- answers, do: {name, unadded_reason(reason)}

      # A name not on this CYFR is not added but invited: the add made the
      # group's invitation for it, whose link is to send them.
      link =
        Enum.find_value(answers, fn
          {_name, {:ok, %{state: "invited", issued: issued}}} -> InvitationLinks.made(issued)
          _added_or_refused -> nil
        end)

      {:ok, %{id: id, title: title, unadded: unadded, link: link}}
    end
  end

  # The account the handle typed names, none for a box left empty: asked
  # before anything is made, so what is no @name leaves no group. They are
  # added by the handle itself, as a chat's add takes it: a name nobody
  # holds yet gets the group's invitation, which says so beside its link;
  # an add refused after that is said, the group made.
  defp account(_ctx, ""), do: {:ok, []}

  defp account(ctx, typed) do
    handle = String.trim_leading(typed, "@")

    case Sanctum.Handle.identifier(ctx.instance, handle) do
      {:ok, _identifier} -> {:ok, [{handle, %{"handle" => handle}}]}
      {:error, :handle_not_found} -> {:ok, [{handle, %{"handle" => handle}}]}
      {:error, reason} -> {:error, reason}
    end
  end

  # The refusal of a person no longer admitted names their id, which the
  # page never shows.
  defp unadded_reason({:not_found, "Person", _user_id}), do: "no longer on this CYFR"
  defp unadded_reason(reason), do: error_message(reason)

  # A group made is turned to while it is followed; one the person left
  # only joins their list. A refusal is said either way.
  defp created(socket, creating, {:ok, %{id: id, title: title, unadded: unadded, link: link}}) do
    socket =
      socket
      |> assign(:group, nil)
      |> update(:group_links, &if(link, do: Map.put(&1, id, link), else: &1))
      |> read_threads()

    cond do
      creating == :followed -> socket |> pick_external(id, "chat") |> assign(:unadded, unadded)
      unadded == [] and link == nil -> socket
      true -> said_late(socket, "In #{title}: " <> left_behind(unadded, link))
    end
  end

  defp created(socket, creating, {:error, reason}) do
    sentence = "Could not start the group: #{error_message(reason)}"

    if creating == :followed,
      do: assign(socket, :error, sentence),
      else: said_late(socket, sentence)
  end

  defp said_late(socket, sentence), do: update(socket, :late, &(&1 ++ [sentence]))

  # What a group made after the person left says: who it could not add,
  # and the name it invited, whose link its chat shows when opened.
  defp left_behind(unadded, link) do
    [
      not_added(unadded),
      link &&
        "@#{link.name} is not on this CYFR yet: open the group to send them its link."
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # The names a new group could not add, each with why.
  defp not_added([]), do: nil

  defp not_added(unadded),
    do:
      "Not added: " <>
        Enum.map_join(unadded, "; ", fn {name, reason} -> "#{name} (#{reason})" end)

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("open", _params, socket) do
    {:noreply, socket |> open_on(nil) |> remember()}
  end

  # Closed, the panel lets go of a pick still waiting on the shell, which
  # would open it again.
  def handle_event("close", _params, socket) do
    {:noreply,
     socket
     |> leave_start()
     |> assign(:open, false)
     |> assign(:showing, "thread")
     |> assign(:pane, nil)
     |> assign(:pending, nil)
     |> sink()
     |> remember()}
  end

  def handle_event("toggle", params, %{assigns: %{open: true}} = socket),
    do: handle_event("close", params, socket)

  def handle_event("toggle", params, socket), do: handle_event("open", params, socket)

  # The list shown: in the hand in the sheet's place, where the pick took
  # it; on the desk over the canvas, by All.
  def handle_event("back", _params, socket), do: {:noreply, list_threads(socket)}

  # A door at the strip's foot: Aqua's shows the person's own threads,
  # Chats' the ones they share with people. Pressed again while its list
  # shows, it leaves the list.
  def handle_event("door", %{"door" => door}, socket) when door in ["aqua", "chats"] do
    case socket.assigns do
      %{showing: "list", door: ^door, starting: false} -> handle_event("leave_list", %{}, socket)
      _elsewhere -> {:noreply, list_door(socket, door)}
    end
  end

  # + in Chats: the list's People alone, where a press starts a chat and
  # New group a group.
  def handle_event("people", _params, socket) do
    {:noreply,
     socket
     |> show_list(%{all: nil, showing: "list", starting: true, door: "chats"})
     |> push_event("aqua:people", %{})}
  end

  # + in Aqua's list: a piece of work starts with what the person asks
  # Aqua, so today's thread is shown with its box ready.
  def handle_event("new_work", _params, socket) do
    socket = if socket.assigns.open, do: socket, else: open_on(socket, nil)

    {:noreply,
     socket
     |> end_refusal()
     |> ask_screen("daily")
     |> own_today()
     |> remember()
     |> push_event("aqua:compose", %{})}
  end

  # A list left without a pick: its door again or Escape. The panel shows
  # the thread or chat it held, or with none goes; the focus goes back to the
  # door, and a group being made is followed no more.
  def handle_event("leave_list", _params, socket) do
    {:noreply,
     socket
     |> leave_start()
     |> assign(showing: "thread", door: held_door(socket.assigns))
     |> mark_read()
     |> push_event("aqua:left", %{to: door_button(socket.assigns.door)})}
  end

  # In a chat, "Ask Aqua about this chat": today's thread with the chat
  # named and the box ready. Every send from there carries the chat
  # (`room/1`), which Aqua reads with the tools it has for shared threads.
  def handle_event("ask_aqua", _params, %{assigns: %{external: %{}}} = socket) do
    # Today's thread is found at the press: the chat may have stood open
    # since another day.
    {:noreply,
     socket
     |> assign(to: "aqua", showing: "thread", door: "aqua")
     |> show_today()
     |> push_event("aqua:compose", %{})}
  end

  def handle_event("ask_aqua", _params, socket), do: {:noreply, socket}

  # Back from Aqua to the chat it was asked about.
  def handle_event("to_chat", _params, %{assigns: %{external: %{}}} = socket),
    do: {:noreply, socket |> land("chat") |> mark_read()}

  def handle_event("to_chat", _params, socket), do: {:noreply, socket}

  # The panel pinned beside the strip, pushing the canvas right, or over
  # the canvas: kept with the person's preferences.
  def handle_event("pin", _params, %{assigns: %{context: ctx, pinned: pinned}} = socket) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"panel_overlay" => pinned || nil}) do
      {:noreply, assign(socket, :pinned, not pinned)}
    else
      _unwritten -> {:noreply, assign(socket, :error, "Couldn't save that just now.")}
    end
  end

  # Today's daily thread, and the daily thread's canvas on screen: Today in
  # the header, the strip's first icon and the Today row of Aqua's list. A
  # pick from the list opens the panel on it; from the strip a closed panel
  # makes no thread, and opens on today's next.
  def handle_event("today", _params, %{assigns: %{open: false, showing: "thread"}} = socket),
    do:
      {:noreply,
       socket
       |> end_refusal()
       |> leave_start()
       |> ask_screen("daily")
       |> drop_external()}

  def handle_event("today", _params, socket),
    do: {:noreply, socket |> from_list() |> end_refusal() |> ask_screen("daily") |> own_today()}

  # The thread's posts or, on a workspace thread, its steps.
  def handle_event(
        "tab",
        %{"tab" => "steps"},
        %{assigns: %{thread: %{kind: "workspace"}, external: nil}} = socket
      ),
      do: {:noreply, socket |> assign(:tab, "steps") |> read_steps()}

  def handle_event("tab", _params, socket), do: {:noreply, assign(socket, :tab, "thread")}

  # A workspace thread of the list, or the daily thread shown (its Needs
  # you), shown here and on screen.
  def handle_event("show_thread", %{"id" => id}, socket) do
    case own_thread(socket, id) do
      %{} = thread -> {:noreply, socket |> from_list() |> end_refusal() |> reach(thread)}
      nil -> {:noreply, socket}
    end
  end

  # An External row of the list, on its chat.
  def handle_event("open_shared", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, pick_external(socket, id, "chat")}

  # Click a person → the pair of the two of you, found or made, and picked.
  # The press names them by the ref this process drew for them, resolved here to the id it holds; the tool decides
  # reachability (anyone the door admits to this CYFR).
  def handle_event("open_dm", %{"ref" => ref}, socket) do
    with %{user_id: user_id} <- Enum.find(socket.assigns.people, &(&1.ref == ref)),
         {:ok, %{id: id}} <- call_tool(socket, "shared_thread.pair", %{"user" => user_id}) do
      {:noreply, socket |> read_threads() |> pick_external(id, "chat")}
    else
      nil ->
        {:noreply, assign(socket, :error, "That person is no longer listed here.")}

      # Drawn before their admission ended: the list is read again.
      {:error, {:shared_thread, :not_admitted}} ->
        {:noreply,
         socket |> show_list(%{}) |> assign(:error, "That person is no longer listed here.")}

      {:error, reason} ->
        {:noreply, assign(socket, :error, "Could not open a pair: #{error_message(reason)}")}
    end
  end

  # A name typed among People: the people whose name holds it, read now,
  # so a person past the cut list is found and pressed like any other.
  def handle_event("find_people", params, socket) do
    name =
      case String.trim(params["name"] || "") do
        "" -> nil
        text -> text
      end

    {:noreply, show_list(socket, %{people_name: name})}
  end

  # New group, or its Cancel, which lets go of what was ticked and typed; a
  # group being made is cancelled no more.
  def handle_event("toggle_group", _params, %{assigns: %{creating: creating}} = socket)
      when creating != nil,
      do: {:noreply, socket}

  def handle_event("toggle_group", _params, socket) do
    group = if is_nil(socket.assigns.group), do: %{title: "", handle: "", picked: []}
    {:noreply, assign(socket, :group, group)}
  end

  # A person ticked into the group, or unticked, by their ref as a press
  # on them is (`open_dm`).
  def handle_event("pick_person", %{"ref" => ref}, %{assigns: %{group: %{} = group}} = socket) do
    case Enum.find(group.picked ++ socket.assigns.people, &(&1.ref == ref)) do
      nil ->
        {:noreply, assign(socket, :error, "That person is no longer listed here.")}

      person ->
        picked =
          if held?(group.picked, person),
            do: Enum.reject(group.picked, &(&1.user_id == person.user_id)),
            else: group.picked ++ [person]

        {:noreply, assign(socket, :group, %{group | picked: picked})}
    end
  end

  def handle_event("pick_person", _params, socket), do: {:noreply, socket}

  def handle_event("group_typed", params, socket), do: {:noreply, typed(socket, params)}

  # Start: the registry is asked for a handle typed, so the group is made
  # off the panel's process (`create/1`): the browser gives up on an event
  # it waits on for 30 seconds.
  def handle_event("start_group", params, %{assigns: %{group: %{}, creating: nil}} = socket),
    do: {:noreply, socket |> typed(params) |> create()}

  def handle_event("start_group", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_notice", _params, socket),
    do: {:noreply, assign(socket, :notice, nil)}

  def handle_event("dismiss_error", _params, socket),
    do: {:noreply, socket |> end_refusal() |> assign(:late, [])}

  # The foot's control: every thread, unfiltered, or the list's headings
  # again.
  def handle_event("all_threads", _params, %{assigns: %{all: %{every: true}}} = socket),
    do: {:noreply, show_list(socket, %{all: nil})}

  def handle_event("all_threads", _params, socket), do: {:noreply, show_all(socket, true)}

  # A title typed narrows the whole list; an empty box shows the headings
  # again unless the foot's control or a tag holds the list open.
  def handle_event("search_threads", params, %{assigns: %{all: %{}}} = socket) do
    case {asked_title(params["title"]), socket.assigns.all} do
      {nil, %{every: false, tag: nil}} -> {:noreply, show_list(socket, %{all: nil})}
      {title, _all} -> {:noreply, change_all(socket, %{title: title})}
    end
  end

  def handle_event("search_threads", params, socket) do
    case asked_title(params["title"]) do
      nil -> {:noreply, socket}
      title -> {:noreply, socket |> show_all(false) |> change_all(%{title: title})}
    end
  end

  # A tag pressed narrows the list to the threads that carry it, and its
  # way out leaves the title typed.
  def handle_event("tag_threads", %{"tag" => tag}, %{assigns: %{all: %{}}} = socket)
      when is_binary(tag),
      do: {:noreply, change_all(socket, %{tag: tag, editing: nil, refused: nil})}

  def handle_event("untag_threads", _params, %{assigns: %{all: %{}}} = socket),
    do: {:noreply, change_all(socket, %{tag: nil})}

  def handle_event("edit_tags", %{"id" => id}, %{assigns: %{all: %{}}} = socket)
      when is_binary(id),
      do: {:noreply, assign(socket, :all, %{socket.assigns.all | editing: id, refused: nil})}

  def handle_event("cancel_tags", _params, %{assigns: %{all: %{}}} = socket),
    do: {:noreply, assign(socket, :all, %{socket.assigns.all | editing: nil, refused: nil})}

  # A thread's tags written by the person's own action (`thread.tags`),
  # the whole list as typed; the rule is the action's, and its refusal is
  # said under the box. The row shows the new list by the write's
  # announcement, which reads the list again as any change does. A list
  # narrowed to a tag that no thread carries any longer is widened again,
  # so the thread just edited stays in it.
  def handle_event(
        "save_tags",
        %{"thread" => id, "tags" => text},
        %{assigns: %{all: %{}}} = socket
      )
      when is_binary(id) and is_binary(text) do
    args = %{"thread" => id, "tags" => typed_tags(text)}

    case PrismWeb.Ops.call_tool(socket, "thread.tags", args) do
      {:ok, _tagged} ->
        socket = assign(socket, :all, %{socket.assigns.all | editing: nil, refused: nil})
        {:noreply, widen_when_untagged(socket)}

      {:error, reason} ->
        refused = PrismWeb.Ops.error_message(reason)
        {:noreply, assign(socket, :all, %{socket.assigns.all | refused: refused})}
    end
  end

  def handle_event(event, _params, socket)
      when event in ["tag_threads", "untag_threads", "edit_tags", "cancel_tags", "save_tags"],
      do: {:noreply, socket}

  # A thread found by the search picked, and the list gives way: one of
  # the athanor's is reached as any thread here is, and a shared one is
  # picked as an External row is.
  def handle_event("choose_thread", %{"id" => id}, %{assigns: %{all: %{}}} = socket)
      when is_binary(id) do
    socket = socket |> from_list() |> show_list(%{all: nil})

    case own_thread(socket, id) do
      %{} = thread -> {:noreply, socket |> end_refusal() |> reach(thread)}
      nil -> {:noreply, if(shared?(id), do: pick_external(socket, id, "chat"), else: socket)}
    end
  end

  def handle_event("choose_thread", _params, socket), do: {:noreply, socket}

  # A seeding that failed is tried again by the person; the line says how
  # it went.
  def handle_event("provision", _params, socket) do
    notice =
      case call_tool(socket, "athanor.provision", %{}) do
        {:ok, _} -> nil
        {:error, reason} -> {:error, "Still not set up: #{error_message(reason)}"}
      end

    {:noreply, socket |> reload_athanor() |> assign(:notice, notice)}
  end

  defp reload_athanor(socket) do
    case Athanors.get(socket.assigns.context.instance, socket.assigns.athanor.id) do
      {:ok, athanor} -> assign(socket, :athanor, athanor)
      _unread -> socket
    end
  end

  defp provisioning_note(athanor) do
    case Athanors.provisioning_failure(athanor) do
      nil ->
        nil

      %{step: step, detail: detail} ->
        detail =
          if String.length(detail) > 120, do: String.slice(detail, 0, 120) <> "…", else: detail

        "— last attempt failed at #{step}: #{detail}"
    end
  end

  @impl true
  def handle_async(:create, {:ok, {tag, made}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        assign(socket, :creating, nil),
        tag,
        &{:noreply, created(&1, socket.assigns.creating, made)}
      )

  # Only the server stopping ends it (`run_to_end/2`).
  def handle_async(:create, {:exit, _reason}, socket), do: {:noreply, socket}

  # ============================================================================
  # What the screen shows, what the shell asks, and what the views inside
  # tell the panel
  # ============================================================================

  # The pane is live: this is where a thread switch goes, and the room and
  # its sight are told it again.
  @impl true
  def handle_info({:pane, _pane, {:ready, pid, thread_id}}, socket) do
    socket = assign(socket, pane: pid, told_room: nil, told_sight: nil)
    current = socket.assigns.thread && socket.assigns.thread.id
    socket = if current != thread_id, do: switch_pane(socket, socket.assigns.thread), else: socket
    {:noreply, socket}
  end

  # The pane asked for a thread of the person's: a crew member's thread or
  # its room, one the assistant pointed at, the daily thread a send joined,
  # or a card's workspace thread. The panel turns to it, and the screen to
  # the thread it lives in.
  def handle_info({:pane, _pane, {:open_thread, thread_id}}, socket) do
    case own_thread(socket, thread_id) do
      %{} = thread -> {:noreply, reach(socket, thread)}
      nil -> {:noreply, socket}
    end
  end

  # A thread a turn of Aqua's showed (`ui.thread.show`): `daily`,
  # `previous` or a workspace thread's id, asked of the shell, which
  # decides it as it decides a press; the panel follows what it shows.
  def handle_info({:pane, _pane, {:show_thread, subject}}, socket) when is_binary(subject),
    do: {:noreply, ask_screen(socket, subject)}

  # A page Aqua's turn opened for the person (`{:open_page, href}`), asked
  # of the shell, which holds the page's address.
  def handle_info({:pane, _pane, {:open_page, href}}, socket) when is_binary(href) do
    if socket.parent_pid, do: send(socket.parent_pid, {:open_page, href})
    {:noreply, socket}
  end

  # A grant the pane's turn needs, or a yes or no of the pane's: asked in
  # the panel's own layer, under the panel's context; the outcome goes
  # back to the pane.
  def handle_info({:pane, _pane, {:prompt, pid, prompt}}, socket) when is_pid(pid) do
    {:noreply, SystemLayer.relay(socket, pid, prompt, layer_id())}
  end

  def handle_info({:pane, _pane, _message}, socket), do: {:noreply, socket}

  # The chat's yes or no (Remove, Archive, Leave): asked on the same layer,
  # the outcome going back to the chat. The chat's process is watched, so
  # an ask still open when the chat goes (another thread picked, the seat
  # ended, the thread archived) goes with it: its yes would reach no one.
  def handle_info({:prompt, pid, prompt}, socket) when is_pid(pid) do
    {:noreply, socket |> SystemLayer.relay(pid, prompt, layer_id()) |> hold_ask(pid, prompt)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{assigns: %{chat_asks: asks}} = socket)
      when is_map_key(asks, pid) do
    for id <- Map.fetch!(asks, pid), do: send_update(SystemLayer, id: layer_id(), withdraw: id)
    {:noreply, assign(socket, :chat_asks, Map.delete(asks, pid))}
  end

  # The person left the chat: the leave's own sentence, which names it, is
  # what they read, on the panel's notice, which both widths show, as news
  # and not an error, and the line a lost seat reads (`reread/2`) is not
  # left in its place.
  def handle_info({:left_chat, id, sentence}, socket) do
    socket =
      if match?(%{external: %{id: ^id}}, socket.assigns), do: drop_external(socket), else: socket

    {:noreply, socket |> end_refusal() |> assign(:notice, {:info, sentence})}
  end

  # The chat added someone: a refusal of that name there is answered.
  def handle_info({:person_added, id, name}, %{assigns: %{external: %{id: id}}} = socket),
    do: {:noreply, update(socket, :unadded, &List.keydelete(&1, name, 0))}

  # The screen shows another subject: the list marks it, and an open panel
  # turns to it unless the thread it shows belongs there; a closed one
  # opens on the External thread it picked, and on any other subject next.
  # A pick waiting on the shell goes when the shell shows another thread,
  # which is how it answers a pick it refuses.
  def handle_info({:shown, subject}, socket) when is_binary(subject) do
    socket =
      socket |> assign(:screen, subject) |> drop_other_pick(subject) |> left_chat(subject)

    case socket.assigns do
      %{phase: :ready, open: true} = assigns ->
        {:noreply, turn_to_screen(socket, assigns, subject)}

      %{phase: :ready, pending: {^subject, _to}} ->
        {:noreply, socket |> open_on(nil) |> remember()}

      %{external: %{id: ^subject}} ->
        {:noreply, socket}

      _closed ->
        {:noreply, drop_external(socket)}
    end
  end

  # The desktop opens the panel for a canvas's settings: at the pick `ref`
  # names, on the tab `tab`.
  def handle_info({:open, tab, ref}, %{assigns: %{phase: :ready}} = socket)
      when tab in [:list, :aqua, :chat] and (is_binary(ref) or is_nil(ref)) do
    {:noreply, socket |> open_at(tab, ref) |> remember()}
  end

  def handle_info({:open, _tab, _ref}, socket), do: {:noreply, socket}

  # The followed thread moved. Closed, the panel floats its text being
  # written and its new rows. Open, a workspace thread's steps are read
  # again while the steps tab is open.
  def handle_info(
        %ThreadEvent{thread_id: id, kind: kind, data: data},
        %{assigns: %{followed: id, open: false}} = socket
      ) do
    socket = update(socket, :writing, &ThreadPaneLive.streamed(&1, kind, data))
    {:noreply, afloat(socket, kind, data)}
  end

  def handle_info(%ThreadEvent{thread_id: id, kind: kind}, %{assigns: %{followed: id}} = socket)
      when kind in @step_events,
      do: {:noreply, read_steps(socket)}

  def handle_info(%ThreadEvent{}, socket), do: {:noreply, socket}

  # Today's count as the person's list announces it, a read mark moved
  # among the changes, with the day read again (`follow_day/3`).
  def handle_info(
        %ThreadListed{kind: :daily, id: id, unread: unread},
        %{assigns: %{phase: :ready}} = socket
      ),
      do: {:noreply, follow_day(socket, id, unread)}

  # A workspace thread moved, was read or left: the list is read again.
  def handle_info(%ThreadListed{kind: :workspace}, %{assigns: %{phase: :ready}} = socket),
    do: {:noreply, read_list(socket)}

  # A thread deleted: today's is made again by the next open, and the
  # thread shown, or the room of the crew member's thread shown, leaves
  # the panel (`leave/2`). It leaves the strip, the list and a search
  # alike, whether or not it was the one shown.
  def handle_info(%ThreadListed{kind: :removed, id: id}, socket) do
    socket =
      case socket.assigns do
        %{today: %{id: ^id}} -> socket |> assign(:today, nil) |> assign(:unread, 0)
        _assigns -> socket
      end

    socket =
      case socket.assigns do
        %{thread: %{id: ^id}} -> leave(socket, id)
        %{thread: %{parent_id: ^id}} -> leave(socket, id)
        _assigns -> socket
      end

    {:noreply, if(socket.assigns.phase == :ready, do: read_list(socket), else: socket)}
  end

  def handle_info(%ThreadListed{}, socket), do: {:noreply, socket}

  # Every change, the person's own mark moving included, reads the
  # External rows again, which tells the floating layer the chats whose
  # lines may float (`keep_chats/2`), and the foot's whole list again while it is
  # shown, where a chat the person archived is counted. A line posted to the chat in sight is
  # read as it lands, and one posted to the chat on screen while the panel
  # is closed floats (`float_chat/2`). Any other change of the chat picked
  # reads it again under the person's seat: renamed, archived, or no
  # longer theirs.
  def handle_info(%Cyfr.Bus.SharedThreadChanged{kind: kind, thread_id: id}, socket) do
    socket = read_list(socket)

    socket =
      case {kind, socket.assigns} do
        {:posted, %{external: %{id: ^id}}} -> socket |> mark_read() |> float_chat(id)
        {:posted, _assigns} -> float_chat(socket, id)
        {:changed, %{external: %{id: ^id}}} -> reread(socket, id)
        _other -> socket
      end

    {:noreply, socket}
  end

  # A card of the daily thread moved, or the person's zone did
  # (`Aqua.Reading`): whether one waits is read again, and today's date,
  # so the panel says the day the canvas does, at once.
  def handle_info(%Cyfr.Bus.Cards{}, %{assigns: %{phase: :ready}} = socket),
    do: {:noreply, socket |> read_waits() |> turn_day()}

  def handle_info(%Cyfr.Bus.Cards{}, socket), do: {:noreply, socket}

  # Someone signed in, or was signed out, as a denial does: who is on this
  # CYFR is read again while the list shows its headings, People among
  # them; a search or the foot's whole list in their place reads it as it closes.
  def handle_info(%Cyfr.Bus.Session{}, %{assigns: %{phase: :ready, all: nil}} = socket),
    do: {:noreply, show_list(socket, %{})}

  def handle_info(%Cyfr.Bus.Session{}, socket), do: {:noreply, socket}

  # The day may have turned with nothing announced.
  def handle_info(:day, socket) do
    Process.send_after(self(), :day, @day_ms)
    {:noreply, turn_day(socket)}
  end

  # The athanor moved: its seeding ended or it was renamed; read it again.
  def handle_info(
        %Cyfr.Bus.Notify{kind: :athanor_changed},
        %{assigns: %{phase: :ready}} = socket
      ),
      do: {:noreply, reload_athanor(socket)}

  def handle_info(%Cyfr.Bus.Notify{}, socket), do: {:noreply, socket}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp turn_to_screen(socket, assigns, subject) do
    cond do
      shared?(subject) and match?(%{id: ^subject}, assigns.external) ->
        socket
        |> land(pending_tab(assigns, assigns.to))
        |> mark_read()

      is_nil(assigns.external) and assigns.thread != nil and
          lives_in(socket, assigns.thread) == subject ->
        socket

      true ->
        show_screen(socket)
    end
  end

  # The panel opened at `ref` on `tab`: a thread of the person's athanor is
  # reached, an External one picked; a `ref` naming none opens on the pick,
  # open or not, where no `ref` leaves an open panel as it is.
  defp open_at(socket, tab, ref) do
    case own_thread(socket, ref) do
      %{} when tab == :list ->
        open_on(socket, ref)

      %{} ->
        socket |> open_on(ref) |> on_tab(tab)

      nil ->
        socket =
          if socket.assigns.open and (is_nil(ref) or shared?(ref)),
            do: socket,
            else: open_on(socket, nil)

        cond do
          not shared?(ref) ->
            on_tab(socket, tab)

          tab == :list ->
            socket |> assign(:error, nil) |> pick_external(ref, "chat") |> refused_in_sight()

          true ->
            pick_external(socket, ref, to_string(tab))
        end
    end
  end

  # A thread named and not opened is refused in the list, which the hand
  # shows alone.
  defp refused_in_sight(%{assigns: %{error: nil}} = socket), do: socket
  defp refused_in_sight(socket), do: list_threads(socket)

  defp on_tab(socket, :list), do: list_threads(socket)

  # Aqua asked about the chat picked: today's thread, found now.
  defp on_tab(%{assigns: %{external: %{}}} = socket, :aqua),
    do: socket |> assign(to: "aqua", showing: "thread", door: "aqua") |> show_today()

  defp on_tab(%{assigns: %{external: %{}}} = socket, :chat),
    do: socket |> assign(to: "chat", showing: "thread") |> mark_read()

  # With no chat picked, Chats' list.
  defp on_tab(socket, :chat), do: list_door(socket, "chats")
  defp on_tab(socket, :aqua), do: socket

  # The person's day, read again: the date now in their stored zone, and
  # the thread of that date. An announced daily thread of that date is
  # today's, with the count it carries; when the date moved and the
  # announced thread is another day's, today's is read as it stands. A
  # zone changed elsewhere, or midnight passed while the page stayed, moves
  # today either way. Nothing here makes a thread.
  # The day turned, as the clock or a moved zone reads it: today's thread
  # is read, and a closed panel follows it from its read mark, as it does
  # when the thread is announced first (`follow_day/3`), so whichever comes
  # first its lines float.
  defp turn_day(socket) do
    if Aqua.today(socket.assigns.context) == socket.assigns.day do
      socket
    else
      socket = count_today(socket)

      case socket.assigns.today do
        %{} = today -> catch_up(socket, today)
        nil -> socket
      end
    end
  end

  defp follow_day(socket, id, unread) do
    day = Aqua.today(socket.assigns.context)

    case socket.assigns do
      %{today: %{id: ^id}, day: ^day} ->
        assign(socket, :unread, unread || 0)

      %{day: held} ->
        case own_thread(socket, id) do
          %{kind: "daily", day: ^day} = thread ->
            socket |> assign(day: day, today: thread, unread: unread || 0) |> catch_up(thread)

          _another_day when held == day ->
            socket

          _another_day ->
            count_today(socket)
        end
    end
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(%{phase: :none} = assigns) do
    ~H"""
    <div id="aqua-panel-root">
      <nav id="aqua-strip" aria-label="CYFR" class="aqua-strip">
        <.brand name={@context.namespace} />
        <div id="aqua-strip-foot" class="aqua-strip-foot">
          <.strip_links context={@context} own={false} />
        </div>
      </nav>
    </div>
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign(:doors, doors(assigns))
      |> assign(:marked, marked_daily(assigns))
      |> assign(:strip, strip(assigns))
      |> assign(:works, works(assigns.threads))
      |> assign(:chats, chats(assigns.threads))
      |> assign(:today_row, today_row(assigns))
      |> assign(:room, room(assigns))
      |> assign(:paste_to, paste_to(assigns))
      |> assign(:in_sight, in_sight?(assigns))
      |> assign(:at, at_door(assigns))

    ~H"""
    <div
      id="aqua-panel-root"
      phx-hook="AquaPanelKeys"
      data-showing={@showing}
      data-door={@door}
      data-open={@at && "true"}
      data-pinned={@pinned && "true"}
    >
      <%!-- The strip's box is drawn from the first paint, so the room it
            takes (aqua_panel.css) stands before the panel connects and
            nothing beside it moves then; its icons come once connected. --%>
      <nav id="aqua-strip" aria-label="Your threads" phx-hook="AquaStrip" class="aqua-strip">
        <.brand name={@context.namespace} />
        <ul :if={@phase == :ready} id="aqua-strip-threads">
          <li
            :for={icon <- @strip}
            id={"aqua-strip-thread-" <> icon.id}
            data-waits={icon.waits && "true"}
            data-new={icon.unread > 0 && "true"}
          >
            <button
              type="button"
              phx-click={icon.push}
              phx-value-id={icon.id}
              tabindex={if icon.shape != "day", do: "-1"}
              aria-current={icon.shown && "true"}
              aria-label={Enum.join(icon.words, ", ")}
              class="aqua-strip-row"
            >
              <.thread_mark icon={icon} at="strip" />
              <.strip_name words={icon.words} />
            </button>
          </li>
        </ul>
        <%!-- New work or a new chat: the browser opens the two over the page
              at the press, and closes them at a press away, Escape or a
              choice. --%>
        <button
          :if={@phase == :ready}
          id="aqua-strip-start"
          type="button"
          popovertarget="aqua-strip-new"
          aria-label="New"
          class="aqua-strip-row aqua-strip-start"
        >
          <span class="aqua-strip-icon" aria-hidden="true"><.icon name="plus" /></span>
          <.strip_name words={["New"]} />
        </button>
        <div :if={@phase == :ready} id="aqua-strip-new" popover class="menu aqua-strip-new">
          <button
            type="button"
            id="aqua-strip-new-work"
            popovertarget="aqua-strip-new"
            popovertargetaction="hide"
            phx-click="new_work"
          >
            <.aqua /> New work with Aqua
          </button>
          <button
            type="button"
            id="aqua-strip-new-chat"
            popovertarget="aqua-strip-new"
            popovertargetaction="hide"
            phx-click="people"
          >
            <span class="grid w-7 place-items-center"><.icon name="chat" /></span> New chat
          </button>
        </div>

        <div id="aqua-strip-foot" class="aqua-strip-foot">
          <button
            :if={@phase == :ready}
            id="aqua-panel-button"
            type="button"
            phx-click="door"
            phx-value-door="aqua"
            aria-label={Enum.join(@doors.aqua, ", ")}
            aria-expanded={to_string(@at == "aqua")}
            aria-keyshortcuts="Control+J"
            class="aqua-strip-row"
          >
            <span class="aqua-strip-icon" aria-hidden="true">
              <.aqua class="-m-0.5 h-9 w-9 max-lg:m-0 max-lg:h-7 max-lg:w-7" />
              <.sparkle :if={tl(@doors.aqua) != []} id="aqua-panel-waits" />
            </span>
            <.strip_name words={@doors.aqua} hint="today's thread and your work (Ctrl+J)" />
          </button>
          <button
            :if={@phase == :ready}
            id="aqua-strip-chats"
            type="button"
            phx-click="door"
            phx-value-door="chats"
            aria-label={Enum.join(@doors.chats, ", ")}
            aria-expanded={to_string(@at == "chats")}
            class="aqua-strip-row"
          >
            <span class="aqua-strip-icon" aria-hidden="true">
              <.icon name="chat" />
              <.sparkle :if={tl(@doors.chats) != []} id="aqua-panel-chats-wait" />
            </span>
            <.strip_name words={@doors.chats} hint="with people" />
          </button>
          <.strip_links context={@context} />
        </div>
      </nav>

      <%!-- A door's list, in the panel's place beside the strip while
            `showing` is the list; its refusals alone otherwise
            (aqua_panel.css). Escape leaves it (the root's hook). --%>
      <nav
        id="aqua-panel-list"
        aria-label={door_name(@door)}
        tabindex="-1"
        class="aqua-panel-list flex flex-col text-text-primary focus:outline-none"
      >
        <header :if={@phase == :ready} class="aqua-panel-head">
          <h2 id="aqua-panel-list-title" class="min-w-0 flex-1 truncate text-heading font-bold">
            {door_name(@door)}
          </h2>
          <button
            id="aqua-panel-list-new"
            type="button"
            phx-click={if @door == "chats", do: "people", else: "new_work"}
            aria-label={if @door == "chats", do: "New chat", else: "New work with Aqua"}
            title={if @door == "chats", do: "New chat", else: "New work with Aqua"}
            class="icon-button"
          >
            <.icon name="plus" />
          </button>
          <.pin id="aqua-panel-list-pin" pinned={@pinned} />
          <button
            id="aqua-panel-list-close"
            type="button"
            phx-click={close_and_return()}
            aria-label="Close"
            title="Close (Esc)"
            class="icon-button"
          >
            <.icon name="close" />
          </button>
        </header>
        <form
          :if={@phase == :ready}
          id="aqua-panel-threads-search"
          phx-change="search_threads"
          phx-submit="search_threads"
          class="aqua-panel-find relative flex shrink-0 items-center gap-1.5 px-4 pt-4 pb-2"
        >
          <.icon
            name="search"
            class="pointer-events-none absolute left-7 h-5 w-5 text-text-muted"
          />
          <input
            id="aqua-panel-search"
            type="search"
            name="title"
            maxlength="100"
            value={@all && @all.title}
            placeholder={if @door == "chats", do: "Find a chat", else: "Find a thread"}
            aria-label={
              if @door == "chats", do: "Find a chat by its name", else: "Find a thread by its name"
            }
            autocomplete="off"
            phx-debounce="200"
            class="aqua-panel-field min-w-0 flex-1"
          />
          <%!-- The tag pressed, and its way out. --%>
          <button
            :if={@all && @all.tag}
            id="aqua-panel-threads-tag"
            type="button"
            phx-click="untag_threads"
            aria-label={"Clear " <> @all.tag}
            class="flex min-h-9 min-w-0 max-w-[45%] shrink-0 items-center gap-1 rounded-full bg-work-surface px-3 text-label font-semibold text-status-success"
          >
            <span class="min-w-0 truncate">{@all.tag}</span>
            <span aria-hidden="true">×</span>
          </button>
        </form>

        <div
          :if={@error || @unadded != [] || @late != []}
          id="aqua-panel-error"
          role="alert"
          phx-click="dismiss_error"
          class="flex shrink-0 cursor-pointer items-center justify-between bg-error-surface px-4 py-2 text-note text-status-error"
        >
          <span class="min-w-0 wrap-anywhere">
            {[@error, not_added(@unadded) | @late] |> Enum.reject(&is_nil/1) |> Enum.join(" ")}
          </span>
          <button
            type="button"
            aria-label="Dismiss"
            phx-click="dismiss_error"
            class="ml-3 grid min-h-8 min-w-8 shrink-0 place-items-center rounded-full"
          >
            <.icon name="close" class="h-4 w-4" />
          </button>
        </div>

        <div :if={@phase == :ready} class="min-h-0 flex-1 overflow-y-auto px-4 pb-4">
          <%!-- What the search found, or every thread of the door: Aqua's,
                the athanor's daily and workspace threads, an archived one
                marked; Chats', the shared threads the person sits in. --%>
          <section :if={@all} id="aqua-panel-threads" aria-label="Threads found">
            <p :if={found(@all, @door) == []} class="px-2.5 py-2 text-note text-text-muted">
              {if @door == "chats", do: "No chat found.", else: "No thread found."}
            </p>
            <ul>
              <li
                :for={listed <- found(@all, @door)}
                id={"aqua-panel-thread-" <> listed.id}
                data-kind={to_string(listed.kind)}
                data-archived={to_string(listed.archived)}
              >
                <.thread_row
                  thread={listed}
                  at="found"
                  push="choose_thread"
                  marked={listed_marked?(listed, @screen, @marked)}
                />
                <%!-- A workspace thread's tags, each pressed to narrow the
                      list to it, and the edit of them. --%>
                <div
                  :if={listed.kind == :workspace and @all.editing != listed.id}
                  class="flex flex-wrap items-center gap-1 px-2.5 pb-2"
                >
                  <button
                    :for={tag <- listed.tags}
                    type="button"
                    phx-click="tag_threads"
                    phx-value-tag={tag}
                    data-tag={tag}
                    aria-pressed={to_string(@all.tag == tag)}
                    class="min-h-7 max-w-full truncate rounded-full bg-surface-overlay px-2.5 text-label text-text-secondary hover:text-text-primary"
                  >
                    {tag}
                  </button>
                  <button
                    type="button"
                    phx-click="edit_tags"
                    phx-value-id={listed.id}
                    data-edit-tags
                    aria-label={"Edit the tags of " <> listed.title}
                    class="min-h-7 rounded-full px-1.5 text-label text-text-muted underline hover:text-text-primary"
                  >
                    {if listed.tags == [], do: "Add tags", else: "Edit"}
                  </button>
                </div>
                <form
                  :if={@all.editing == listed.id}
                  id={"aqua-panel-tags-" <> listed.id}
                  phx-submit="save_tags"
                  class="flex items-center gap-1 px-2.5 pb-2"
                >
                  <input type="hidden" name="thread" value={listed.id} />
                  <input
                    type="text"
                    name="tags"
                    value={Enum.join(listed.tags, ", ")}
                    aria-label={"The tags of " <> listed.title <> ", a comma between each"}
                    autocomplete="off"
                    phx-mounted={JS.focus()}
                    class="aqua-panel-field min-w-0 flex-1"
                  />
                  <.button type="submit" size="sm">Save</.button>
                  <.button type="button" variant="ghost" size="sm" phx-click="cancel_tags">
                    Cancel
                  </.button>
                </form>
                <p
                  :if={@all.editing == listed.id and @all.refused}
                  role="alert"
                  class="px-2.5 pb-1 text-note text-status-error"
                >
                  {@all.refused}
                </p>
              </li>
            </ul>
          </section>

          <%= if is_nil(@all) and @door == "aqua" do %>
            <section id="aqua-panel-daily" aria-label="Today">
              <.thread_row
                id="aqua-panel-daily-row"
                thread={@today_row}
                at="list"
                push="today"
                under={daily_name(@today, @day)}
                marked={@today != nil and @marked == @today.id}
              />
            </section>

            <%!-- Every workspace thread not archived, whatever its state; a
                  press shows it here and on screen. --%>
            <section id="aqua-panel-workspaces" aria-labelledby="aqua-panel-workspaces-heading">
              <p id="aqua-panel-workspaces-heading" class={heading_class()}>Work</p>
              <p :if={@threads && @works == []} class="px-2.5 py-1 text-note text-text-muted">
                Work you ask Aqua for appears here.
              </p>
              <ul :if={@works != []} id="aqua-panel-works" aria-label="Workspace threads">
                <li :for={work <- @works} id={"aqua-panel-work-" <> work.id} data-state={work.state}>
                  <.thread_row
                    thread={work}
                    at="list"
                    push="show_thread"
                    marked={@screen == work.id}
                  />
                </li>
              </ul>
            </section>
          <% end %>

          <%= if is_nil(@all) and @door == "chats" do %>
            <section :if={!@starting} id="aqua-panel-external" aria-label="Chats">
              <p :if={@threads && @chats == []} class="px-2.5 py-2 text-note text-text-muted">
                No chats yet.
              </p>
              <ul :if={@chats != []}>
                <li :for={row <- @chats} id={"shared-thread-" <> row.id}>
                  <.thread_row
                    thread={row}
                    at="list"
                    push="open_shared"
                    marked={@screen == row.id}
                  />
                </li>
              </ul>
            </section>

            <section
              id="aqua-panel-people"
              aria-labelledby="aqua-panel-people-heading"
              tabindex="-1"
              class="focus:outline-none"
            >
              <div class="flex items-center justify-between pr-2">
                <p id="aqua-panel-people-heading" class={heading_class()}>People</p>
                <button
                  :if={is_nil(@creating)}
                  type="button"
                  id="new-group-toggle"
                  phx-click="toggle_group"
                  class="min-h-9 rounded-full px-3 text-note font-semibold text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
                >
                  {if @group, do: "Cancel", else: "New group"}
                </button>
              </div>
              <%!-- Where the list is cut, and while a name is typed: everyone
                    past the cut is found by name. --%>
              <form
                :if={@people_more > 0 or @people_name}
                id="aqua-panel-people-find"
                phx-change="find_people"
                phx-submit="find_people"
                class="px-3 py-1"
              >
                <input
                  id="aqua-panel-people-name"
                  type="search"
                  name="name"
                  maxlength="200"
                  value={@people_name}
                  placeholder="Find a person by name"
                  aria-label="Find a person on this CYFR by name"
                  autocomplete="off"
                  phx-debounce="200"
                  class="aqua-panel-field w-full min-w-0"
                />
              </form>
              <ul>
                <li :for={person <- people_drawn(@people, @group)}>
                  <button
                    :if={is_nil(@group)}
                    type="button"
                    phx-click="open_dm"
                    phx-value-ref={person.ref}
                    class={row_class(false)}
                    title={"Message #{person.name}"}
                  >
                    <span
                      class={["aqua-strip-icon", tint(person.name)]}
                      data-shape="people"
                      aria-hidden="true"
                    >
                      {initials(person.name)}
                    </span>
                    <span class="truncate">{person.name}</span>
                  </button>
                  <button
                    :if={@group}
                    type="button"
                    role="checkbox"
                    aria-checked={to_string(held?(@group.picked, person))}
                    phx-click="pick_person"
                    phx-value-ref={person.ref}
                    class={row_class(held?(@group.picked, person))}
                  >
                    <span
                      aria-hidden="true"
                      class={[
                        "mx-2 grid h-5 w-5 shrink-0 place-items-center rounded-md border",
                        if(held?(@group.picked, person),
                          do: "border-accent-primary bg-accent-primary text-on-accent",
                          else: "border-border-control"
                        )
                      ]}
                    >
                      <.icon :if={held?(@group.picked, person)} name="check" class="h-4 w-4" />
                    </span>
                    <span class="truncate">{person.name}</span>
                  </button>
                </li>
              </ul>
              <p
                :if={@people_unread}
                id="aqua-panel-people-unread"
                class="px-2.5 py-1 text-note text-text-secondary"
              >
                Who is on this CYFR could not be read just now.
              </p>
              <p
                :if={@people == [] and not @people_unread and is_nil(@people_name)}
                id="aqua-panel-people-alone"
                class="px-2.5 py-1 text-note text-text-muted"
              >
                People who join this CYFR appear here.
              </p>
              <p
                :if={@people_name && @people == [] && !@people_unread}
                id="aqua-panel-people-none"
                class="px-2.5 py-1 text-note text-text-secondary"
              >
                No one here by that name.
              </p>
              <p
                :if={@people_more > 0}
                id="aqua-panel-people-more"
                class="px-2.5 py-1 text-note text-text-secondary"
              >
                {if @people_name,
                  do: "And #{@people_more} more by that name: type more of it.",
                  else: "And #{@people_more} more on this CYFR: type a name to find one."}
              </p>
              <%!-- The group's own fields stay in sight under a long list. --%>
              <form
                :if={@group}
                id="new-group"
                phx-change="group_typed"
                phx-submit="start_group"
                class="sticky bottom-0 -mx-4 space-y-3 border-t border-border-default bg-surface-raised px-4 py-4"
              >
                <label class="block text-note font-semibold text-text-primary">
                  <span class="block">Invite someone new</span>
                  <span class="mt-1 flex items-center gap-1">
                    <span aria-hidden="true">@</span>
                    <input
                      type="text"
                      name="handle"
                      value={@group.handle}
                      placeholder="Their @name"
                      autocomplete="off"
                      autocapitalize="none"
                      spellcheck="false"
                      class="aqua-panel-field min-w-0 flex-1"
                    />
                  </span>
                </label>
                <label class="block text-note font-semibold text-text-primary">
                  Title
                  <input
                    type="text"
                    name="title"
                    value={@group.title}
                    required
                    maxlength="200"
                    autocomplete="off"
                    class="aqua-panel-field mt-1 w-full"
                  />
                </label>
                <.button type="submit" busy={@creating != nil} busy_label="Starting…">Start</.button>
              </form>
            </section>
          <% end %>
        </div>

        <button
          :if={@phase == :ready}
          id="aqua-panel-all-threads"
          type="button"
          phx-click="all_threads"
          aria-expanded={to_string(match?(%{every: true}, @all))}
          aria-controls={@all && "aqua-panel-threads"}
          class="flex min-h-14 w-full shrink-0 items-center gap-3 border-t border-border-default px-6 text-left text-read font-semibold text-text-primary hover:bg-surface-overlay focus-visible:-outline-offset-3"
        >
          <.icon name="history" />
          {if @door == "chats", do: "Archived chats", else: "Earlier days and archived"}
        </button>
      </nav>

      <%!-- The thread or chat picked. Escape from inside (the hook's: the
            views inside keep their keys from this view's bindings) and the
            × hand focus back to Aqua's button. Not modal, and NOT closed by
            a click elsewhere: the page beside it stays live on purpose, so
            nothing traps focus here and nothing listens for a click
            outside. --%>
      <aside
        :if={@open}
        id="aqua-panel-sheet"
        role="dialog"
        aria-label={sheet_label(@external, @to)}
        tabindex="-1"
        phx-hook="AquaPanel"
        data-to={@to}
        class="aqua-panel flex flex-col text-text-primary focus:outline-none"
      >
        <header class="aqua-panel-head">
          <button
            id="aqua-panel-back"
            type="button"
            phx-click="back"
            class="icon-button"
            aria-label={"Back to " <> door_name(@door)}
            title={"Back to " <> door_name(@door)}
          >
            <.icon name="back" />
          </button>
          <%= cond do %>
            <% @external && @to == "chat" -> %>
              <.external_name external={@external} />
              <span
                :if={@external.kind == "pair"}
                class="shrink-0 text-label text-text-muted"
                title={dm_note()}
              >
                DM
              </span>
            <% true -> %>
              <span id="aqua-panel-day-name" class="min-w-0 flex-1 truncate text-heading font-bold">
                {if @external || daily?(@thread) || is_nil(@thread),
                  do: "Aqua",
                  else: thread_name(@thread)}
              </span>
              <%!-- A press shows the daily thread's canvas, where the card
                    waits, as a press on a thread reaches it. --%>
              <button
                :if={@daily_waits and daily?(@thread) and is_nil(@external)}
                id="aqua-panel-day-waits"
                type="button"
                phx-click="show_thread"
                phx-value-id={@thread.id}
                title="Show the daily thread's canvas, where the card waits"
                class="aqua-panel-needs"
              >
                <.waits class="h-4 w-4" /> Needs you
              </button>
              <button
                :if={is_nil(@external) and not today?(@thread, @today)}
                id="aqua-panel-today"
                type="button"
                phx-click="today"
                class="min-h-8 shrink-0 rounded-full px-2.5 text-label font-semibold text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
              >
                Today<span
                  :if={@daily_waits and not daily?(@thread)}
                  id="aqua-panel-today-waits"
                  class="text-magic"
                > · Needs you</span>
              </button>
          <% end %>
          <%!-- The thread's model, soul or role and usage: the pane's menu,
                which the panel's hook opens and closes; none while the
                steps or a chat hide the pane. --%>
          <button
            :if={if @external, do: @to == "aqua", else: @tab == "thread"}
            id="aqua-panel-more"
            type="button"
            data-aqua-menu-toggle
            aria-controls="aqua-panel-pane-menu"
            aria-expanded="false"
            phx-mounted={JS.ignore_attributes(["aria-expanded"])}
            aria-label="This thread's menu"
            title="This thread's menu"
            class="icon-button"
          >
            <.icon name="dots" />
          </button>
          <.pin id="aqua-panel-pin" pinned={@pinned} />
          <button
            id="aqua-panel-close"
            type="button"
            phx-click={close_and_return()}
            aria-label="Close"
            title="Close (Esc)"
            class="icon-button"
          >
            <.icon name="close" />
          </button>
        </header>

        <%!-- In a chat, the one way to Aqua: today's thread with this chat
              named. Asked there, which chat it is about and the way back. --%>
        <div :if={@external && @to == "chat"} class="aqua-panel-bar">
          <.button id="aqua-panel-ask-aqua" variant="secondary" size="sm" phx-click="ask_aqua">
            <.aqua class="-ml-1.5 h-6 w-6" /> Ask Aqua about this chat
          </.button>
        </div>
        <p :if={@external && @to == "aqua"} id="aqua-panel-about" class="aqua-panel-bar">
          <span class="min-w-0 flex-1 truncate" title={@external.label}>
            About {@external.label}
          </span>
          <button
            type="button"
            id="aqua-panel-to-chat"
            phx-click="to_chat"
            class="shrink-0 underline hover:text-text-primary"
          >
            Back to the chat
          </button>
        </p>

        <div
          :if={is_nil(@athanor.provisioned_at)}
          id="aqua-panel-provisioning"
          class="aqua-panel-bar text-status-warning"
        >
          <span class="min-w-0 flex-1 truncate">
            Aqua is still being set up <span :if={note = provisioning_note(@athanor)}>{note}</span>
          </span>
          <.button variant="secondary" size="sm" phx-click="provision">Retry</.button>
        </div>

        <%!-- A notice is news or an error, each in its own manner. --%>
        <p
          :if={@notice}
          id="aqua-panel-notice"
          role={if elem(@notice, 0) == :error, do: "alert", else: "status"}
          phx-click="dismiss_notice"
          class={[
            "aqua-panel-bar",
            elem(@notice, 0) == :error && "text-status-error"
          ]}
        >
          {elem(@notice, 1)}
        </p>

        <%!-- On a workspace thread, its posts and its steps are two tabs. --%>
        <nav
          :if={workspace?(@thread) and is_nil(@external)}
          id="aqua-panel-tabs"
          role="tablist"
          aria-label="This workspace thread"
          class="flex shrink-0 border-b border-border-default"
        >
          <button
            :for={{tab, words} <- [{"thread", "Thread"}, {"steps", "Steps"}]}
            id={"aqua-panel-tab-" <> tab}
            type="button"
            role="tab"
            aria-selected={to_string(@tab == tab)}
            phx-click="tab"
            phx-value-tab={tab}
            class={[
              "min-h-11 flex-1 border-b-2 px-3 text-note font-semibold",
              if(@tab == tab,
                do: "border-border-focus text-text-primary",
                else: "border-transparent text-text-secondary hover:text-text-primary"
              )
            ]}
          >
            {words}
          </button>
        </nav>

        <section
          :if={@tab == "steps" and workspace?(@thread) and is_nil(@external)}
          id="aqua-panel-steps"
          aria-label="Steps"
          class="min-h-0 flex-1 overflow-y-auto px-4 py-3"
        >
          <p
            :if={@steps in [nil, []]}
            id="aqua-panel-no-steps"
            class="text-note text-text-muted"
          >
            Nothing done yet.
          </p>
          <ol
            :if={@steps not in [nil, []]}
            id="aqua-panel-step-list"
            phx-hook="LocalTimes"
            class="space-y-1"
          >
            <li
              :for={step <- @steps}
              id={"aqua-panel-step-" <> step.id}
              data-status={step.status}
              class="flex min-h-9 items-center gap-2 text-note"
            >
              <span class="min-w-0 flex-1 truncate text-text-primary">{step.sentence}</span>
              <.brew :if={step.status == :running} id={"brew-step-" <> step.id} />
              <span :if={words = step_words(step.status)} class="shrink-0 text-text-secondary">
                {words}
              </span>
              <.done :if={is_nil(step_words(step.status))} />
              <span class="shrink-0 text-text-muted"><.local_time at={step.at} clock /></span>
            </li>
          </ol>
        </section>

        <%!-- A chat, under the person's own seat; hidden, not unmounted,
              while Aqua is asked about it. --%>
        <div
          :if={@external}
          id="aqua-panel-chat"
          class={["flex min-h-0 flex-1 flex-col", @to != "chat" && "hidden"]}
        >
          {live_render(@socket, PrismWeb.SharedThreadLive,
            id: "chat-thread-" <> @external.id,
            container: {:div, class: "flex min-h-0 flex-1 flex-col"},
            session:
              Map.merge(
                %{
                  "thread_id" => @external.id,
                  "entry" => @request_entry,
                  "peer" => @request_peer,
                  "invited" => @group_links[@external.id]
                },
                CyfrWeb.ContextGuard.view_session(@instance)
              )
          )}
        </div>

        <div class={[
          "flex min-h-0 flex-1 flex-col",
          (@tab == "steps" or (@external != nil and @to == "chat")) && "hidden"
        ]}>
          {live_render(@socket, PrismWeb.ThreadPaneLive,
            id: "aqua-panel-pane",
            container: {:div, class: "flex min-h-0 flex-1 flex-col"},
            session:
              Map.merge(
                %{
                  "athanor_id" => @athanor.id,
                  "thread_id" => @thread && @thread.id,
                  "room" => @room,
                  "paste_to" => @paste_to,
                  "in_sight" => @in_sight,
                  "entry" => @request_entry,
                  "peer" => @request_peer
                },
                CyfrWeb.ContextGuard.view_session(@instance)
              )
          )}
        </div>
      </aside>

      <%!-- Closed, the followed thread's new lines float over the page at
            the strip's foot, beside Aqua's button (`AquaFloat`), each going
            8 seconds after its last change, the text still being written
            staying. Inert: no press, drag, scroll, hover or focus lands in
            it, so the page under it takes them all, and a link in a line is
            pressed in the open panel. --%>
      <div
        :if={@phase == :ready and not @open}
        id="aqua-panel-afloat"
        phx-hook="AquaFloat"
        inert
        class="aqua-afloat"
      >
        <div id="aqua-panel-afloat-lines" phx-update="stream">
          <div
            :for={{dom_id, row} <- @streams.afloat}
            id={dom_id}
            data-afloat-line
            data-afloat-chat={chat_line?(row) && row.thread_id}
          >
            <%= if chat_line?(row) do %>
              <SharedThreadLive.line
                msg={row.chat}
                name={row.name}
                mine={SharedThreadLive.mine?(row.chat, @context.user_id)}
                thread_id={row.thread_id}
                addresses={@addresses}
              />
            <% else %>
              <ThreadPaneLive.line
                dom="aqua-panel-afloat"
                msg={row}
                members={%{}}
                context={@context}
                athanor_route={Athanors.route_slug(@athanor)}
                works={@afloat_works}
                titles={@afloat_titles}
              />
            <% end %>
          </div>
        </div>
        <div id="aqua-panel-afloat-writing" data-afloat-writing>
          <ThreadPaneLive.writing dom="aqua-panel-afloat" partials={elem(@writing, 1)} />
        </div>
      </div>

      <.live_component
        :if={@phase == :ready}
        module={SystemLayer}
        id={layer_id()}
        context={@context}
        listen={:own}
        athanor_route={Athanors.route_slug(@athanor)}
        athanor_name={@athanor.name}
      />
    </div>
    """
  end

  # What stands at the strip's foot for everyone: the door to the
  # tinctures (`#shell-door`, the shell's, which the browser opens at the
  # press) and Settings. A person with no athanor of their own (`own`
  # false) has the door's button only while something is shared with
  # them, which the door's root says (aqua_panel.css).
  attr :context, :any, required: true
  attr :own, :boolean, default: true

  defp strip_links(assigns) do
    ~H"""
    <button
      id="shell-door-button"
      type="button"
      popovertarget="shell-door"
      aria-label="Tinctures"
      data-shared-only={not @own}
      class="aqua-strip-row"
    >
      <span class="aqua-strip-icon" aria-hidden="true"><.icon name="flask" /></span>
      <.strip_name words={["Tinctures"]} />
    </button>
    <.link
      id="open-settings"
      navigate={PrismWeb.Nav.href("/settings", PrismWeb.Focus.route_of(@context))}
      aria-label="Settings"
      class="aqua-strip-row"
    >
      <span class="aqua-strip-icon" aria-hidden="true"><.icon name="cog" /></span>
      <.strip_name words={["Settings"]} />
    </.link>
    """
  end

  # The strip's head: CYFR's mark, and whose CYFR this is.
  attr :name, :string, default: nil

  defp brand(assigns) do
    ~H"""
    <div class="aqua-strip-brand">
      <.icon name="mark" class="h-7 w-7 shrink-0" />
      <span class="aqua-strip-brand-name">CYFR</span>
      <span :if={@name} class="aqua-strip-person" title={"@" <> @name}>@{@name}</span>
    </div>
    """
  end

  # What a thread is known by, in the strip and in a list: today's date on
  # ink, a chat's letters on a round tint and a thread's on a square one,
  # with the mark while it holds something for the person.
  attr :icon, :map, required: true
  attr :at, :string, required: true, doc: "where it stands, which its mark's id is made of"

  defp thread_mark(assigns) do
    ~H"""
    <span
      class={[
        "aqua-strip-icon",
        if(@icon.shape == "day", do: "bg-accent-primary text-on-accent", else: tint(@icon.id))
      ]}
      data-shape={@icon.shape}
      aria-hidden="true"
    >
      {@icon.letters}
      <.sparkle :if={tl(@icon.words) != []} id={"sparkle-#{@at}-#{@icon.id}"} />
    </span>
    """
  end

  # A row's name beside its icon where the strip has room; under the
  # pointer or the keyboard, the name where the strip shows the icon alone,
  # and what the row holds for the person, or with nothing held what it
  # opens (`hint`).
  attr :words, :list, required: true
  attr :hint, :string, default: nil

  defp strip_name(assigns) do
    [name | held] = assigns.words
    says = if held == [], do: assigns.hint, else: Enum.join(held, ", ")
    assigns = assign(assigns, name: name, says: says)

    ~H"""
    <span class="aqua-strip-name" aria-hidden="true">{@name}</span>
    <span class="aqua-strip-tip" data-says={@says && "true"} aria-hidden="true">
      <b>{@name}</b><span :if={@says}>{@says}</span>
    </span>
    """
  end

  # A thread's row in a list, the one way it is drawn wherever it is listed,
  # found by a search or not: its mark, its name, which wraps and is never
  # cut (two places of one title read apart only by its end), and what it
  # says of itself.
  attr :id, :string, default: nil
  attr :thread, :map, required: true

  attr :at, :string,
    required: true,
    doc: "the list it stands in, which its marks' ids are made of"

  attr :push, :string, required: true
  attr :under, :string, default: nil, doc: "a second line under its name"
  attr :marked, :boolean, default: false

  defp thread_row(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click={@push}
      phx-value-id={@thread.id}
      aria-current={@marked && "true"}
      class={row_class(@marked)}
    >
      <.thread_mark icon={thread_icon(@thread, nil)} at={@at} />
      <span class="min-w-0 flex-1" title={@thread.title}>
        <span class="block break-words">{@thread.title}</span>
        <span :if={@under} class="block text-label font-normal text-text-muted">{@under}</span>
      </span>
      <.state thread={@thread} at={@at} />
    </button>
    """
  end

  # What a row says of its thread, in words: the list is a phone's, which
  # has no pointer to show them under. Beside them the flask while Aqua
  # works there, and a check once it is done.
  attr :thread, :map, required: true
  attr :at, :string, required: true

  defp state(assigns) do
    assigns = assign(assigns, :said, said(assigns.thread))

    ~H"""
    <span
      :if={@said != []}
      data-test="row-state"
      data-unread={@thread.unread > 0 && @thread.unread}
      title={@thread.with && dm_note()}
      class={[
        "flex shrink-0 items-center gap-1.5 text-label font-semibold",
        if(@thread.waits_on_you, do: "text-magic", else: "text-text-secondary")
      ]}
    >
      <.brew :if={@thread.state == "open"} id={"brew-#{@at}-#{@thread.id}"} />
      {Enum.join(@said, ", ")}
      <.done :if={@thread.state == "done"} />
    </span>
    """
  end

  # That a piece of work is done, after the words that say what it was.
  defp done(assigns) do
    ~H"""
    <span class="shrink-0 text-status-success" data-test="done"><.icon name="check" /></span>
    """
  end

  # The panel in a place of its own, or over the canvas.
  attr :id, :string, required: true
  attr :pinned, :boolean, required: true

  defp pin(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="pin"
      aria-pressed={to_string(@pinned)}
      aria-label="Keep beside the canvas"
      title={
        if @pinned,
          do: "Beside the canvas: press to lay it over the canvas",
          else: "Over the canvas: press to keep it beside the canvas"
      }
      class="icon-button aqua-panel-pin"
    >
      <.icon name="pin" />
    </button>
    """
  end

  # The door the panel stands at while it shows anything, a list or a
  # thread or a chat, or nil while it shows nothing.
  defp at_door(%{showing: "list", door: door}), do: door
  defp at_door(%{open: true, door: door}), do: door
  defp at_door(_closed), do: nil

  defp door_name("chats"), do: "Chats"
  defp door_name(_aqua), do: "Aqua"

  # What a door's search found: Aqua's the person's own threads, Chats'
  # the shared ones.
  defp found(%{threads: threads}, "chats"), do: Enum.filter(threads, &(&1.kind == :shared))
  defp found(%{threads: threads}, _aqua), do: Enum.reject(threads, &(&1.kind == :shared))

  # The strip's icons: today's daily thread, then the threads as read, the
  # latest activity first.
  defp strip(assigns),
    do: [day_icon(assigns) | Enum.map(assigns.threads || [], &thread_icon(&1, assigns.screen))]

  defp day_icon(assigns) do
    %{thread_icon(today_row(assigns), nil) | shown: assigns.screen == "daily"}
  end

  # Today's thread as a list lists a thread, under the name it has there.
  defp today_row(assigns) do
    %{
      id: "daily",
      kind: :daily,
      title: "Today",
      day: assigns.day && assigns.day.day,
      state: nil,
      unread: assigns.unread,
      waits_on_you: assigns.daily_waits,
      archived: false,
      with: nil
    }
  end

  # A daily thread wears its day: today's, or the one its title names
  # (`Threads.day_title/1`).
  defp thread_icon(%{kind: :daily} = thread, _screen) do
    %{
      id: thread.id,
      push: "today",
      shape: "day",
      letters: thread[:day] || thread.title |> String.split() |> Enum.at(1),
      shown: false,
      unread: thread.unread,
      waits: thread.waits_on_you,
      words: icon_words(thread.title, thread.unread, thread.waits_on_you)
    }
  end

  # A chat's letters are its title's, without the people and the day that
  # tell it from another of that title.
  defp thread_icon(%{kind: kind} = thread, screen) do
    own? = kind == :workspace

    %{
      id: thread.id,
      push: if(own?, do: "show_thread", else: "open_shared"),
      shape: if(own?, do: "own", else: "people"),
      letters:
        initials(if own?, do: thread.title, else: hd(String.split(thread.title, ", with "))),
      shown: thread.id == screen,
      unread: thread.unread,
      waits: thread.waits_on_you,
      words: icon_words(thread.title, thread.unread, thread.waits_on_you)
    }
  end

  defp icon_words(name, unread, waits) do
    Enum.reject([name, unread > 0 && "#{unread} new", waits && work_state("needs_you")], &(!&1))
  end

  # The first letters of a name's first and last words.
  defp initials(name) do
    case String.split(name || "", ~r/[^\p{L}\p{N}]+/u, trim: true) do
      [] -> name |> to_string() |> String.trim() |> String.first()
      [word] -> first_letter(word)
      [word | rest] -> first_letter(word) <> first_letter(List.last(rest))
    end
  end

  defp first_letter(word), do: word |> String.first() |> String.upcase() |> String.first()

  defp close_and_return, do: JS.push("close") |> JS.focus(to: "#aqua-panel-button")

  defp heading_class, do: "px-2.5 pb-1 pt-5 text-label font-semibold text-text-muted"

  defp row_class(marked?),
    do: [
      "flex min-h-13 w-full min-w-0 items-center gap-3 rounded-lg px-1.5 py-1.5 text-left text-read font-medium text-text-primary hover:bg-surface-overlay",
      marked? && "bg-surface-overlay"
    ]

  # A floating line of a chat (`float_chat/2`), not of Aqua's thread.
  defp chat_line?(row), do: is_map_key(row, :chat)

  # The open chat's name in the header: the title cut on the header's
  # first line beside its tabs and controls, what tells it from another
  # chat of its title (people, day) on the next, across the header's whole
  # width (`Sanctum.SharedThreads.name_parts/2`), so the controls never
  # narrow the part that tells two apart. Its parts are the header's own
  # items (`contents`); its text is the name whole. The cut title grows
  # from no width, so it never wraps the controls off its line.
  attr :external, :map, required: true

  defp external_name(assigns) do
    {head, tells} =
      Sanctum.SharedThreads.name_parts(assigns.external.title, assigns.external.label)

    assigns = assign(assigns, head: head, tells: tells)

    ~H"""
    <span id="aqua-panel-external-name" class="contents" title={@external.label}><span class={[
      "min-w-0 flex-1 truncate text-heading font-bold",
      if(@tells == "", do: "leading-5", else: "leading-4")
    ]}>{@head}</span><span
      :if={@tells != ""}
      id="aqua-panel-external-tells"
      class="order-last line-clamp-2 basis-full break-words text-label text-text-secondary"
    >{@tells}</span></span>
    """
  end

  defp sheet_label(%{label: label}, "chat"), do: label
  defp sheet_label(_external, _to), do: "Your Aqua"

  # Each door's name and what stands behind it: how many of its threads
  # wait for the person, and how many lines are new to them. Aqua's are
  # today's and the workspace threads; Chats', every chat's.
  defp doors(%{threads: threads} = assigns) do
    today = %{unread: assigns.unread, waits_on_you: assigns.daily_waits}

    %{
      aqua: ["Aqua" | behind([today | works(threads)])],
      chats: ["Chats" | behind(chats(threads))]
    }
  end

  defp behind(threads) do
    need = Enum.count(threads, & &1.waits_on_you)
    new = Enum.sum_by(threads, & &1.unread)

    Enum.reject(
      [need == 1 && "1 needs you", need > 1 && "#{need} need you", new > 0 && "#{new} new"],
      &(!&1)
    )
  end

  # The daily thread the list marks: on the daily thread's canvas, the
  # daily thread the pane shows, else today's.
  defp marked_daily(%{screen: "daily", thread: %{kind: "daily", id: id}}), do: id
  defp marked_daily(%{screen: "daily", today: %{id: id}}), do: id
  defp marked_daily(_assigns), do: nil

  defp listed_marked?(%{kind: :daily, id: id}, _screen, marked), do: id == marked
  defp listed_marked?(%{id: id}, screen, _marked), do: id == screen

  defp daily?(thread), do: match?(%{kind: "daily"}, thread)
  defp workspace?(thread), do: match?(%{kind: "workspace"}, thread)

  # A step's state as a person reads it beside its sentence; a step done
  # says nothing more.
  defp step_words(:running), do: "Running"
  defp step_words(:failed), do: "Failed"
  defp step_words(:refused), do: "Refused"
  defp step_words(:skipped), do: "Skipped"
  defp step_words(_done), do: nil

  defp today?(%{id: id}, %{id: id}), do: true
  defp today?(_thread, _today), do: false

  # A pair is the two people's, and its messages are kept on the machine
  # this CYFR runs on, whose operator can read them (Legal's Privacy).
  defp dm_note, do: SharedThreadLive.dm_note()

  # A crew member's thread by its member, any other by its title, its one
  # name (a daily thread's is its day in words).
  defp thread_name(%{kind: "crew", agent: agent}), do: "#{agent}'s thread"
  defp thread_name(%{title: title}), do: title

  # What a list's row says of its thread: what it is, or how its work
  # stands, whether it is archived, and how much in it is new.
  defp said(thread) do
    kind =
      case thread do
        %{kind: :workspace, state: state} -> work_state(state)
        %{kind: :daily, waits_on_you: true} -> work_state("needs_you")
        %{kind: :shared, with: %{}} -> "DM"
        _none -> nil
      end

    Enum.filter(
      [kind, thread.archived && "Archived", thread.unread > 0 && "#{thread.unread} new"],
      & &1
    )
  end

  @doc "The id of the panel's own system layer, beside the page's."
  @spec layer_id() :: String.t()
  def layer_id, do: @layer
end
