# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaPanelLive do
  @moduledoc """
  The frame's left side: the strip, which is the one list of a person's
  threads and chats, and the one panel that holds the thread or chat
  picked, over the desktop and every page drawn over it.

  ## The strip

  On the desk the strip (`#aqua-strip`) stands at the screen's left edge
  whether or not the panel is open. Two tabs side by side head it, Aqua,
  with Aqua's face, and Chats (`door`), each with its rows' numbers summed
  (`doors/1`). The one chosen decides what is listed under them, one kind
  at a time: the tab of the thread on screen as it comes to be shown,
  whoever opened it, until the person presses a tab; the last pressed is
  kept as `users.prefs`' `panel_chats`.

  Aqua's threads are today's daily thread first, then every workspace
  thread not archived with no tag, then a heading for each tag in use, in
  alphabetical order, with every thread that carries it under it
  (`sections/1`), so a thread of two tags stands at both. A heading folds
  and opens (`fold`), open until the person folds it; folded, it sums the
  numbers of what is under it; and past seven rows it lists seven and a
  row for the rest (`more`). Both are the person's own, each kept as a key
  of its own in `users.prefs` (`heading_key/2`) until its tag goes out of
  use, so one that comes back begins open. No
  control here gives a tag: one given or taken anywhere is announced on
  the person's list, as a thread read is, and the list is read again.
  Chats' are every chat the person sits in and did
  not archive (`Sanctum.SharedThreads.listed/2`); each the latest activity
  first (`strip/1`), the time of the last post written in it, the person's
  own included, or its making before any. A row is a tile of two letters
  of the thread's name at most on a tint its id gives, square for a thread
  of the person's own and round for people, its name where the strip has
  room (`assets/css/aqua_panel.css`), and two numbers, neither drawn at
  none: one while a run is in progress there, and how many posts are
  unread there (`counted/1`). Its state in words is said to a screen
  reader, and under the pointer or the keyboard. The order, the counts and
  the rows are one read (`read_threads/1`). The list scrolls through all
  of them, the one on screen brought in sight (`AquaStrip`,
  `assets/js/aqua_panel/`), and at its very foot one row unfolds the rest
  there, the latest first: earlier days and archived threads, or archived
  chats, so many at a time with Show older at their end until the oldest is
  listed (`read_earlier/2`). What is there is counted on the tab whether it
  is unfolded or not, and the row that keeps it out of sight wears its
  numbers (`read_beneath/1`).

  Under the list New makes the tab's kind. Under Aqua it is new work
  (`new_work`, `drafting`): the panel on no thread, headed New work, with
  neither the thread's menu nor the hand's two sides, since there is no
  thread yet, and its pane's box ready; the send opens a workspace thread
  of its own (`PrismWeb.ThreadPaneLive`), which the panel then shows as
  any. Leaving it before the send leaves nothing. Under Chats it opens a card beside the strip
  (`people`, `starting`) with the people admitted to this CYFR
  (`shared_thread.people_here`), a click on whom finds or makes the pair
  of the two of them (`shared_thread.pair`) and picks it, and where that
  list is cut a field that finds any of them by name. "New group" turns
  the same list into one with ticks, which a search keeps, with a title
  and a line for the @name of someone not here yet: the handle is asked of
  the registry first, and one that is no @name makes nothing; then the
  thread is made (`shared_thread.create`) and each is added
  (`shared_thread.add`), off the view's process, saying who could not be.
  A name not on this CYFR gets the group's invitation by that add: its
  link and QR code are the chat's own box
  (`PrismWeb.SettingsLive.InvitationLinks.made_link/1`), shown as the
  group's chat opens, and again whenever it is opened while the panel
  lasts; a group made after the person left for another thread says so.

  At the strip's foot stand Tinctures, which opens the shell's door to
  them (`#shell-door`, `PrismWeb.ShellLive.Door`), and Settings. A person
  with no athanor of their own has the foot alone, and the door's button
  only while something is shared with them.

  ## In the hand

  A hand's screen shows one thing at a time (`showing`, `hand`): first the
  strip, across the screen; then the thread or chat pressed, on its
  messages, which is the panel open; or its canvas, which is the panel
  closed, the same thread on both. One head stands over either: the way
  back to the strip, the thread's name, the switch between the two and the
  button of its menu. The browser's Back and Escape are ways back too.
  Over the canvas the panel is that head alone, with the band under it,
  until the menu is asked for (`menu`): the thread's views are read then as
  for its messages, and of them only the menu, and what an act of it
  answers, is seen; the panel stays closed, so its lines float and nothing
  is read. What covers the rest covers it for the
  keyboard and a screen reader as well. Whatever opens a thread opens its
  messages, the page's address among them; a tincture opened shows the
  canvas it stands on.

  ## The panel

  Every row is a pick, and a pick opens the panel on it. The shell
  (`PrismWeb.ShellLive`) owns what the screen shows and tells the panel
  each subject it shows, `{:shown, subject}`: `daily`, a workspace
  thread's id or a shared thread's. A pick of a thread of the person's
  athanor turns the panel at once and asks the shell to show the canvas it
  lives in, `{:show_thread, subject}`: a workspace thread's own, the daily
  thread's for a daily thread, its room's for a crew member's thread. A
  pick of a chat reads it under the person's own seat
  (`shared_thread.get`) and asks the shell to show it; the panel turns to
  it when the shell answers. A thread the panel shows already that belongs
  to the thread shown stays: an earlier day on the daily thread's canvas,
  a crew member's thread in its room's.

  The panel (`#aqua-panel-sheet`) stands beside the strip and holds a
  thread or a chat and nothing else. Pinned (`pinned`, the person's
  choice, kept as `users.prefs`' `panel_overlay` and changed by the button
  in its header, `pin`), it has a place of its own and the desktop begins
  after it; otherwise it lies over the canvas, which stays where it is
  (`assets/css/aqua_panel.css`). In the hand it takes the screen. Ctrl+J
  (`toggle`, from the `AquaPanelKeys` hook) opens and closes it on the
  thread on screen, Escape from inside closes it, and a click elsewhere
  leaves it open. Its order among the desktop's layers is
  `PrismWeb.CanvasLive`'s.

  Under the head a band says what the thread says of itself, a chip for
  each thing, and takes no room with nothing to say. What it says today is
  Needs you, while a card on the canvas of the thread shown, a program's
  question or a permission card of its work waits on the person: a daily
  thread's, a workspace thread's, or its room's for a crew member's. A press shows that canvas (`waits`).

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
  person's in that shape, in the strip's order. It is told whether it is
  in sight, `{:in_sight, sight}`: not while the chat, the Steps tab, the
  hand's strip or a closed panel hides it, and only `:behind` until the
  page has said what screen it is, under a page of Prism's and in a
  browser's tab the person does not look at. So a thread is read when its
  messages are before the person, and at no other moment. The chat's read
  mark (`Sanctum.SharedThreads.mark_read/3`) moves to its newest line when
  the chat comes into sight and as lines land while it shows. A seat's end
  or a thread's close drops the thread from the rows, from the pane's
  choices and its room, and says why.

  Today's daily thread is made through the tool a headless client asks
  (`thread.today`). Only the person opening the panel on it makes it,
  here: Ctrl+J, a panel a reload finds open, the desktop opening it on no
  thread, the daily thread's canvas shown while it is open, "Ask Aqua
  about this chat", New under Aqua, and Today; loading the desktop makes
  nothing. Today's count is read without making the thread, today's date
  in the person's zone (`Aqua.today/1`, `Arca.ThreadStorage.day/2`), and
  kept current from their list's announcements; the pane moves the read
  mark while it shows a thread. The panel follows the person's day: at
  each announcement of a daily thread, and at each move of the daily
  cards, a move of the person's zone among them (`Aqua.Reading`), it reads
  again the date now in their stored zone, so today moves forwards past
  midnight and backwards after a change of zone; with none announced, it
  reads the date each 30 seconds, and a panel that finds it moved so, as
  at midnight, which writes nothing, tells every screen of the person's
  (`Aqua.tell_day/1`), so each canvas's heading and each panel turn to the
  new day together. Following it makes
  no thread. While the athanor's seeding has not finished the panel says
  so and offers to try it again (`athanor.provision`).

  The shell opens it, `{:open, tab, ref}`, for a canvas's settings: `ref`
  a pick, or nil for the thread on screen; `tab` `:list`, which shows the
  thread `ref` names alone, or with none the strip (the hook moves the
  focus into it), `:aqua`, Aqua asked about the chat `ref` names, or
  `:chat`, the chat itself, the strip's chats when none is picked. A `ref`
  naming none of the person's threads opens on the pick.

  Its pane may ask it to take the person to a thread their own message
  asked for (`{:switch, id}`, `PrismWeb.ThreadPaneLive`'s "Going where the
  person asked"), which it does only while it is open before them, no page
  covers it and it asks about no chat; otherwise the link stands. The page
  gives up the keyboard first (`aqua:taken`: whatever held the focus lets
  it go to the panel's sheet, where no key of the desktop's fires), the
  chat it takes them to is drawn with its box marked to take no focus as
  it mounts ("taken" in its session, that one mount alone), and the shell moves the
  page to the link's own address as a new entry (`{:take, id}`), from
  which the thread opens as the person's press of it would open it, Back
  then showing the thread they asked from.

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
  lines are counted on its row.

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
  offer, the chat's insert), are placed on the panel's own system layer
  (`PrismWeb.SystemLayer`, DOM id `system-layer-panel`), under the panel's
  context, each answer reaching the view that asked. That layer hears the
  facts of its own changes' records alone (`listen: :own`), so a sheet
  confirmed on any of the person's screens makes its share here; the
  page's own layer shows the person's other confirmations.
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

  # How many threads a heading lists before it asks (`sections/1`).
  @under 7

  # The thread's events after which its steps are read again.
  @step_events [:message, :tool_activity, :turn_started, :turn_paused, :turn_finished]

  # How often the person's day is read again with nothing announced.
  @day_ms 30_000

  # The newest lines of a chat one read floats, at most.
  @chat_tail 20

  # How many earlier and archived threads each press unfolds.
  @earlier_page 50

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
      # Whether the hand's canvas side holds the thread's views too, unseen,
      # for their menu, which its head opened (`menu`).
      |> assign(:menu, false)
      |> assign(:thread, nil)
      # New work on screen, before its send makes its thread.
      |> assign(:drafting, false)
      |> assign(:day, nil)
      |> assign(:today, nil)
      |> assign(:unread, 0)
      # The earlier days and archived threads the strip lists too, while
      # the person unfolds them, `%{rows, limit, more}`; nil folded.
      |> assign(:earlier, nil)
      # And those of both tabs that hold something to count, unfolded or not.
      |> assign(:beneath, [])
      |> assign(:pane, nil)
      # The offers the pane holds, by thread, handed to the next pane mounted.
      |> assign(:offers, %{})
      |> assign(daily_cards: false, today_asks: false)
      # Whether a turn runs in today's thread.
      |> assign(:cooking, false)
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
      |> assign(:afloat_shares, nil)
      |> put_private(:writing, {nil, Aqua.stream_new()})
      |> stream_configure(:answers, dom_id: &ThreadPaneLive.answer_id("aqua-panel-afloat", &1))
      |> stream(:answers, [])
      # The crew's faces, read as a crew member's line floats.
      |> assign(:faces, %{})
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
      # The chat Aqua took the person to, until its box is drawn: that one
      # box mounts without taking the keyboard ("taken" in its session).
      |> assign(:taken, nil)
      # What the page is to the person, as the root's hook says (`screen`):
      # whether their browser shows it at all, and whether it is the
      # hand's, nil until it has said; whether a page of Prism's covers the
      # desktop (the shell says, `{:covered, _}`), taken so until it has;
      # and what the hand shows, one at a time: the
      # strip ("list"), or the thread on screen ("thread"), its messages
      # while the panel is open and its canvas while it is closed. The desk
      # shows all three and reads neither.
      |> assign(:shown, false)
      |> assign(:hand, nil)
      |> assign(:covered, true)
      |> assign(:showing, "list")
      # The thread the browser's Back to the strip moves the address to,
      # until the shell shows it.
      |> assign(:back_at, nil)
      # Whether New's card, of people and a group to make, is open.
      |> assign(:starting, false)
      # The tab chosen, whose threads the strip lists: "aqua",
      # the person's own, or "chats", the ones they share with people. The
      # one the person pressed last (`users.prefs`' `panel_chats`) until a
      # thread is shown, which chooses its own.
      |> assign(:door, "aqua")
      # The tags whose heading the person folded, and those they list whole
      # past the first few (`heading_key/2`).
      |> assign(:folded, [])
      |> assign(:more, [])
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
      # The chat last marked read as it came before the person.
      |> assign(:chat_seen, nil)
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
        |> attach_hook(:see_chat, :after_render, &see_chat/1)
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
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, focused.user_id))
      Cyfr.Bus.subscribe_global(focused.instance, Cyfr.Bus.shared_threads(focused.user_id))
      Process.send_after(self(), :day, @day_ms)

      refocused
      |> assign(:phase, :ready)
      |> assign(:athanor, athanor)
      |> assign(choices(focused))
      |> assign(:kept, {:aqua_panel, token && Prima.Digest.sha256_hex(token)})
    else
      _ -> assign(socket, :phase, :none)
    end
  end

  # What the person chose of the panel: whether it is pinned, the tab they
  # pressed last, and the headings they folded or list whole. A row that
  # cannot be read leaves it pinned, at Aqua, every heading open.
  defp choices(%{instance: instance, user_id: user_id}) do
    prefs =
      case Sanctum.Tenancy.Users.get(instance, user_id) do
        {:ok, user} -> Sanctum.Tenancy.Users.prefs(user)
        _unread -> %{}
      end

    [
      pinned: prefs["panel_overlay"] != true,
      door: if(prefs["panel_chats"] == true, do: "chats", else: "aqua"),
      folded: chosen(prefs, :folded),
      more: chosen(prefs, :more)
    ]
  end

  defp chosen(prefs, which) do
    begins = heading_key(which, "")

    for {key, true} <- prefs,
        String.starts_with?(key, begins),
        do: String.replace_prefix(key, begins, "")
  end

  # What is chosen of one tag's heading is one key of the person's
  # preferences, written or taken away under their row's lock
  # (`Sanctum.Tenancy.Users.put_prefs/3`), so two windows that turn two
  # headings at once each keep the other's.
  defp heading_key(:folded, tag), do: "panel_folded:" <> tag
  defp heading_key(:more, tag), do: "panel_more:" <> tag

  # One of those choices kept with the person's preferences, nil taking
  # the key away.
  defp keep_choice(%{assigns: %{context: ctx}}, choice) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         do: Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, choice)
  end

  # The tab pressed, kept even where a thread had chosen it already; one
  # that cannot be kept is chosen all the same.
  defp choose(socket, door) do
    _kept = keep_choice(socket, %{"panel_chats" => door == "chats" || nil})
    assign(socket, :door, door)
  end

  # The tag's heading folded or opened (`:folded`), or listed whole or not
  # (`:more`), and kept so, which the person's other screens are told
  # (`Cyfr.Bus.LayoutPublished`'s `:prefs`). One that cannot be kept is
  # turned all the same, here alone.
  defp turn_heading(socket, which, tag) do
    turned = socket.assigns[which]
    turned? = tag not in turned

    with {:ok, _user} <- keep_choice(socket, %{heading_key(which, tag) => turned? || nil}) do
      actor = actor(socket)
      %{user_id: user_id} = socket.assigns.context
      payload = Cyfr.Bus.LayoutPublished.new(actor, user_id, :prefs)
      _told = Cyfr.Bus.broadcast(actor, Cyfr.Bus.layouts(actor, user_id), payload)
    end

    assign(socket, which, if(turned?, do: [tag | turned], else: List.delete(turned, tag)))
  end

  # What was chosen of a tag ends with it, here and in what is kept, as a
  # reading of the threads shows none carrying it: one this panel listed
  # before the reading (`was`), whichever window chose, or one it was told
  # of as it opened.
  defp end_choices(%{assigns: %{threads: threads, folded: folded, more: more}} = socket, was) do
    in_use = tags(works(threads))

    case Enum.uniq(tags(works(was)) ++ folded ++ more) -- in_use do
      [] ->
        socket

      ended ->
        _kept =
          keep_choice(
            socket,
            for(
              tag <- ended,
              which <- [:folded, :more],
              into: %{},
              do: {heading_key(which, tag), nil}
            )
          )

        assign(socket, folded: folded -- ended, more: more -- ended)
    end
  end

  # ============================================================================
  # What the session keeps: open or not
  # ============================================================================

  # The strip is read whether the panel is open or not; a panel the session
  # left open is opened again, and a closed one reads today's count.
  defp restore(%{assigns: %{phase: :ready, kept: key}} = socket) do
    socket = read_list(socket)

    case Arca.Cache.get(key) do
      {:ok, %{open: true}} -> open_on(socket, nil)
      _ -> read_closed(socket)
    end
  end

  defp restore(socket), do: socket

  defp read_closed(socket), do: read_waits(socket)

  defp remember(%{assigns: %{kept: key, open: open}} = socket) do
    Arca.Cache.put(key, %{open: open}, @kept_ttl_ms)
    socket
  end

  # ============================================================================
  # Today, and the thread shown
  # ============================================================================

  # Today's daily thread as it stands, made by nothing here: its date in
  # the person's stored zone, the thread of that date if there is one, and
  # how many of its posts the person has not seen, none without one. So
  # today moves past midnight, and either way with a change of zone. A
  # closed panel follows one it had not read before from its read mark
  # (`catch_up/2`). Unread, what was held stands.
  defp read_today(%{assigns: %{day: before, today: held}} = socket) do
    day = Aqua.today(socket.assigns.context)

    case Threads.day(actor(socket), day) do
      {:ok, today} ->
        socket = socket |> assign(:day, day) |> held_today(today)
        new? = before != nil and (held == nil or held.id != today.id)
        if new?, do: catch_up(socket, today), else: socket

      {:error, :not_found} ->
        socket
        |> assign(day: day, today: nil, unread: 0, cooking: false, today_asks: false)
        |> follow()

      {:error, _unread} ->
        socket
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

  # Its numbers, and whether a turn of its own waits on the person's answer,
  # as Aqua's list has them, found there by the name its day gives it: read
  # with the day, so a new day never keeps the wait of the one before.
  defp held_today(socket, today) do
    with {:ok, days} <-
           Aqua.threads(socket.assigns.context, kinds: [:daily], title: today.title),
         %{unread: unread, working: working, waits_on_you: asks?} <-
           Enum.find(days, &(&1.id == today.id)) do
      assign(socket, today: today, unread: unread, cooking: working, today_asks: asks?)
    else
      _unread -> assign(socket, :today, today)
    end
  end

  # The panel opens on what `ref` names in the person's athanor, reading
  # today's as it stands: a thread, reached as a press reaches it; with no
  # `ref`, or one naming no thread of theirs, on the thread on screen.
  # Whether a daily card waits is read when it opens.
  defp open_on(socket, ref) do
    socket = assign(socket, open: true, menu: false)

    case own_thread(socket, ref) do
      nil -> show_screen(socket)
      thread -> socket |> read_today() |> reach(thread)
    end
    |> read_waits()
  end

  # A row of the strip's pressed: the panel is open on it.
  defp from_strip(%{assigns: %{open: false}} = socket),
    do: socket |> assign(open: true, menu: false) |> read_today() |> remember()

  defp from_strip(socket), do: socket

  # The hand back at the strip, its first screen; the desk's is always
  # before the person, so there the focus goes to it.
  defp to_strip(socket),
    do:
      socket
      |> leave_start()
      |> assign(:showing, "list")
      |> put_away()
      |> push_event("aqua:strip", %{})

  # The views held for the menu alone, put away with it: the strip or the
  # desk comes before the person. An open panel keeps its own.
  defp put_away(%{assigns: %{open: true}} = socket), do: socket
  defp put_away(socket), do: assign(socket, menu: false, pane: nil)

  # The hand at the canvas of the thread on screen.
  defp to_canvas(socket) do
    socket
    |> leave_start()
    |> assign(open: false, showing: "thread", menu: false, pane: nil, pending: nil)
    |> head_chat()
    |> sink()
    |> remember()
  end

  # And back at its messages: the thread or chat it left, as it was.
  defp to_messages(%{assigns: %{external: %{id: id}, screen: id}} = socket),
    do: socket |> assign(open: true, menu: false, showing: "thread") |> read_waits()

  defp to_messages(%{assigns: %{thread: held, screen: screen}} = socket) do
    thread = held && own_thread(socket, held.id)

    if thread && lives_in(socket, thread) == screen,
      do: socket |> assign(open: true, menu: false) |> turn_own(thread) |> read_waits(),
      else: open_on(socket, nil)
  end

  # Whether the screen's layout shows the messages of the thread picked: in
  # the hand only while it is at them.
  defp messages?(%{open: open, hand: true, showing: showing}), do: open and showing == "thread"
  defp messages?(%{open: open}), do: open

  # Whether the panel is drawn: open, and in the hand at a canvas its head
  # alone, the same on both sides. And whether it holds the thread's views.
  defp drawn?(%{open: open, hand: hand, showing: showing}),
    do: open or (hand == true and showing == "thread")

  defp views?(%{open: open, menu: menu}), do: open or menu

  # Whether messages the layout shows are before the person, who then has
  # seen them: the page has said how it is laid out, their browser shows
  # it, and no page of Prism's covers it.
  defp before_person?(%{shown: shown, hand: hand, covered: covered}),
    do: shown and hand != nil and not covered

  # Whether a card of the daily canvas waits on the person, read through
  # a daily thread, since any one reads every day's cards: the one the
  # panel holds, today's or the one shown, or else the newest before
  # today; with none, or unread, what was held stands.
  defp read_waits(%{assigns: assigns} = socket) do
    daily =
      assigns.today || if(daily?(assigns.thread), do: assigns.thread) ||
        earlier_daily(socket)

    case daily && Aqua.cards_counts(socket.assigns.context, daily.id) do
      %{waiting: waiting} ->
        assign(socket, :daily_cards, waiting > 0)

      _unread ->
        socket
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
    |> reveal(thread.id)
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
  # thread and shows it. The strip's tab is the person's, or the screen's
  # as it moves (`{:shown, _}`).
  defp turn_own(socket, thread),
    do: socket |> drop_external() |> assign(:showing, "thread") |> show(thread)

  # What the red line says of where the person is, ended: dismissed,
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
    |> assign(:drafting, false)
    |> assign(:tab, "thread")
    |> assign(:steps, nil)
    |> read_threads()
    |> switch_pane(thread)
  end

  # After each render the panel follows one thread's events (`follows/1`):
  # open, a workspace thread's steps are read again on them; closed, its
  # new lines float (`afloat/3`). Another thread's stop being followed,
  # and nothing of it is being written here. What floats of it is taken
  # away by a render, so where a closed panel's thread changes this is
  # called before the render too.
  defp follow(%{assigns: %{phase: :ready, followed: before} = assigns} = socket) do
    actor = actor(socket)

    case follows(assigns) do
      ^before ->
        socket

      id ->
        if before, do: Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.thread(actor, before))
        if id, do: Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, id))
        socket |> assign(:followed, id) |> write_nothing()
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
        rows when is_list(rows) ->
          Enum.reduce(rows, float_faces(socket, rows), &afloat(&2, :message, &1))

        {:error, _unread} ->
          socket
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
    |> float_faces([row])
    |> update(:afloat_titles, &ThreadPaneLive.card_titles(&1, socket.assigns.context, row))
    |> update(
      :afloat_shares,
      &(ThreadPaneLive.standing_shares([row], socket.assigns.context) || &1)
    )
    |> stream_insert(:afloat, row)
  end

  # The faces of the crew members `rows` name, read together once for those
  # nothing floating has named yet.
  defp float_faces(%{assigns: %{faces: faces, context: ctx}} = socket, rows) do
    named = for row <- rows, name = ThreadPaneLive.member(row), do: name

    case Enum.uniq(named) -- Map.keys(faces) do
      [] -> socket
      missing -> assign(socket, :faces, Map.merge(faces, Aqua.faces(ctx, 28, missing)))
    end
  end

  # Closed, the panel floats only what arrives from then on.
  defp sink(socket) do
    socket
    |> assign(:faces, %{})
    |> stream(:afloat, [], reset: true)
    |> assign(:afloat_works, %{})
    |> assign(:afloat_titles, %{})
    |> assign(:afloat_shares, nil)
    |> write_nothing()
    |> assign(:afloat_chat, nil)
  end

  defp write_nothing(socket) do
    none = Aqua.stream_new()
    socket |> put_private(:writing, {nil, none}) |> ThreadPaneLive.draw_answers(none)
  end

  # A line posted to the chat on screen while the panel is closed floats
  # beside Aqua's, drawn as the chat draws it
  # (`PrismWeb.SharedThreadLive.line/1`) under its writer's name in it, and
  # marked with its chat. Its newest lines are read once, through the
  # person's own seat (`Sanctum.SharedThreads.tail/4`): a thread they no
  # longer sit in, one closed, or one they archived answers as a missing
  # one and nothing of it floats. The first line heard since the panel
  # closed, or since the screen turned to the chat, floats alone; each
  # later read floats what landed after the newest that floated. Nothing is
  # marked.
  defp float_chat(%{assigns: %{phase: :ready, open: false, screen: id}} = socket, id) do
    ctx = socket.assigns.context

    with {:ok, %{messages: rows}} <-
           Sanctum.SharedThreads.tail(ctx.instance, ctx.user_id, id, @chat_tail),
         {:ok, %{people: people}} <- call_tool(socket, "shared_thread.people", %{"thread" => id}) do
      put_chat(socket, id, rows, Map.new(people, &{&1.user_id, &1.name}))
    else
      {:error, _unread} -> socket
    end
  end

  defp float_chat(socket, _id), do: socket

  defp put_chat(socket, id, rows, names) do
    chat =
      case socket.assigns.afloat_chat do
        %{id: ^id} = chat -> chat
        _none -> %{id: id, seq: nil}
      end

    new = if chat.seq, do: Enum.filter(rows, &(&1.seq > chat.seq)), else: Enum.take(rows, -1)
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
  # closed panel only keeps where its next open lands.
  defp leave(socket, removed) do
    landing =
      case socket.assigns.thread do
        %{kind: "crew", parent_id: room} when room != removed -> own_thread(socket, room)
        _room -> nil
      end || socket.assigns.today

    if views?(socket.assigns), do: show(socket, landing), else: assign(socket, :thread, landing)
  end

  # What the strip lists, its rows' numbers and the tabs' sums with them
  # (`listed/2`, `beneath/2`): one read of all of it, at every announcement
  # of any of it, so no number of it moves without the others.
  defp read_list(socket) do
    socket = socket |> read_today() |> read_threads() |> read_beneath()

    case socket.assigns.earlier do
      %{limit: limit} -> read_earlier(socket, limit)
      nil -> socket
    end
  end

  defp reread_shown(%{assigns: %{thread: %{id: id}}} = socket, id) do
    case Threads.get(actor(socket), id) do
      {:ok, thread} -> assign(socket, :thread, thread)
      {:error, _unread} -> socket
    end
  end

  defp reread_shown(socket, _id), do: socket

  # Every workspace thread and chat of the person's not archived, the
  # latest activity first, each with its count of what is new: one read
  # under the panel's context. One that
  # fails is said and what was shown stands; one that succeeds leaves what
  # was said standing until the person dismisses it or turns to another
  # thread (`end_refusal/1`).
  defp read_threads(socket) do
    case Aqua.threads(socket.assigns.context, kinds: [:workspace, :shared], archived: false) do
      {:ok, threads} ->
        socket
        |> assign(:threads, threads)
        |> end_choices(socket.assigns.threads)
        |> keep_chats(chats(threads))
        |> relabel()

      {:error, reason} ->
        socket
        |> assign(:error, "Your threads could not be read: #{error_message(reason)}")
        |> keep_chats([])
    end
  end

  # Both in the order read, the latest activity first.
  defp works(threads), do: Enum.filter(threads || [], &(&1.kind == :workspace))
  defp chats(threads), do: Enum.filter(threads || [], &(&1.kind == :shared))

  # The earlier days and the archived threads, or the archived chats: what
  # the chosen tab's list leaves out, read while they are unfolded, the
  # latest `limit` of them and whether there are more. The store chooses
  # them after everything else, so more asked for reach the oldest. Unread,
  # what was shown stands.
  defp read_earlier(%{assigns: assigns} = socket, limit) do
    case left_out(assigns, limit) do
      {:ok, rows} ->
        {rows, more} =
          rows |> Enum.sort_by(& &1.last_activity, {:desc, DateTime}) |> Enum.split(limit)

        assign(socket, :earlier, %{rows: rows, limit: limit, more: more != []})

      {:error, _unread} ->
        assign(socket, :earlier, assigns.earlier || %{rows: [], limit: limit, more: false})
    end
  end

  defp left_out(%{door: "chats", context: ctx}, _limit),
    do: Aqua.threads(ctx, kinds: [:shared], archived: true)

  # Two more of the days than asked for: one says there are more, and
  # today's, which the list holds already, may be among them.
  defp left_out(%{context: ctx, today: today}, limit) do
    with {:ok, days} <- Aqua.threads(ctx, kinds: [:daily], archived: false, limit: limit + 2),
         {:ok, shelved} <-
           Aqua.threads(ctx, kinds: [:daily, :workspace], archived: true, limit: limit + 1),
         do: {:ok, Enum.reject(days, &(today && &1.id == today.id)) ++ shelved}
  end

  # The threads of both tabs' feet that hold something to count, every one
  # of them, so their numbers are whole however few are unfolded. Unread,
  # what was counted stands.
  defp read_beneath(%{assigns: %{context: ctx, today: today}} = socket) do
    counted = &Aqua.threads(ctx, [counted: true, limit: :none] ++ &1)

    with {:ok, days} <- counted.(kinds: [:daily], archived: false),
         {:ok, shelved} <- counted.(kinds: [:daily, :workspace, :shared], archived: true) do
      assign(socket, :beneath, Enum.reject(days ++ shelved, &(today && &1.id == today.id)))
    else
      {:error, _unread} -> socket
    end
  end

  # The row of the thread `id` listed: what is at the strip's foot unfolds as
  # far as it, where it is there. One of the other tab's, or of no row of
  # its own (today's, a crew member's), changes nothing.
  defp reveal(%{assigns: %{phase: :ready, door: door, today: today} = assigns} = socket, id) do
    own_tab? = shared?(id) == (door == "chats")
    rows = [%{id: "daily"}, %{id: today && today.id}] ++ listed(assigns, door)

    if own_tab? and not Enum.any?(rows ++ unfolded(assigns, door), &(&1.id == id)),
      do: unfold_to(socket, id, @earlier_page),
      else: socket
  end

  defp reveal(socket, _id), do: socket

  defp unfold_to(%{assigns: %{earlier: before}} = socket, id, limit) do
    %{assigns: %{earlier: %{rows: rows, more: more}}} = unfolded = read_earlier(socket, limit)

    cond do
      Enum.any?(rows, &(&1.id == id)) -> unfolded
      more -> unfold_to(socket, id, limit * 2)
      true -> assign(socket, :earlier, before)
    end
  end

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
  # thread shown. A pane the turn puts out of sight hears so before its
  # switch, which would read the thread it turns to.
  defp switch_pane(%{assigns: %{pane: pid} = assigns} = socket, thread) when is_pid(pid) do
    socket = if in_sight(assigns) == true, do: socket, else: tell_sight(socket)
    send(pid, {:switch_thread, if(thread == :new, do: :new, else: thread && thread.id)})
    socket
  end

  defp switch_pane(socket, _thread), do: socket

  # The pane turned to what the panel shows.
  defp switch_pane(socket),
    do: switch_pane(socket, if(socket.assigns.drafting, do: :new, else: socket.assigns.thread))

  # What the pane is on when it shows what the panel does: new work, or the
  # thread's id.
  defp pane_on(%{drafting: true}), do: :new
  defp pane_on(%{thread: thread}), do: thread && thread.id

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

  # The people New's card lists, as the door admits them now, narrowed to
  # the name typed there; a read that fails says so and keeps no earlier
  # list as if it were true.
  defp read_people(socket) do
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
        # The chat Aqua took the person to is drawn now, its box marked;
        # the mark is forgotten after, so the next mount of a chat, this one
        # opened by the person included, takes the keyboard as before.
        if socket.assigns.taken == id, do: send(self(), {:taken_drawn, id})

        socket
        |> assign(:external, picked_chat(thread))
        |> land(pending_tab(socket.assigns, "chat"))
        |> end_news()
        |> assign(:error, nil)
        |> show_today()

      {:error, sentence} ->
        socket |> assign(pending: nil, taken: nil) |> assign(:error, sentence)
    end
  end

  defp picked_chat(thread),
    do: %{id: thread.id, kind: thread.kind, title: thread.title, label: thread.name}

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

  # The tab a pick waiting on the shell asks for, else `default`.
  defp pending_tab(%{pending: {_id, to}}, _default), do: to
  defp pending_tab(_assigns, default), do: default

  # After each render: a chat come before the person is read. One already
  # there is read as its lines land (`mark_read/1`).
  defp see_chat(%{assigns: %{chat_seen: seen} = assigns} = socket) do
    case if(chat_in_sight?(assigns), do: assigns.external.id) do
      ^seen -> socket
      now -> socket |> assign(:chat_seen, now) |> mark_read()
    end
  end

  # The person has the chat in front of them: everything in it is read, and
  # its rows are read again as the mark's move is announced. A mark that
  # cannot move is left for the next showing.
  defp mark_read(%{assigns: %{external: %{id: id}, context: ctx} = assigns} = socket) do
    if chat_in_sight?(assigns),
      do: _ = Sanctum.SharedThreads.mark_read(ctx.instance, ctx.user_id, id)

    socket
  end

  defp mark_read(socket), do: socket

  defp chat_in_sight?(%{to: "chat", external: %{}} = assigns),
    do: messages?(assigns) and before_person?(assigns)

  defp chat_in_sight?(_assigns), do: false

  # Whether the pane is in sight: the panel open on a thread, its posts
  # tab, and on an External thread while Aqua is asked about it; `:behind`
  # while that is so and the page itself is not before the person.
  defp in_sight(%{tab: "thread", external: external, to: to} = assigns) do
    cond do
      not messages?(assigns) or (external != nil and to != "aqua") -> false
      before_person?(assigns) -> true
      true -> :behind
    end
  end

  defp in_sight(_assigns), do: false

  # The chat Aqua is asked about, which each send from the pane carries:
  # the chat picked, once "Ask Aqua about this chat" was pressed in it.
  defp room(%{external: %{} = chat, to: "aqua"}), do: room_of(chat)
  defp room(_assigns), do: nil

  defp room_of(%{id: id, label: label}), do: %{"shared_thread_id" => id, "title" => label}

  # Every External thread the pane can paste into, in the strip's order.
  defp paste_to(%{threads: threads}),
    do: for(chat <- chats(threads), do: room_of(%{id: chat.id, label: chat.title}))

  # After each render: the pane is told the room and its choices, and
  # whether it is in sight, whenever either changed since it was last told.
  defp tell_pane(%{assigns: %{pane: pid} = assigns} = socket) when is_pid(pid) do
    room = {room(assigns), paste_to(assigns)}

    socket =
      if assigns.told_room == room do
        socket
      else
        send(pid, {:room, elem(room, 0), elem(room, 1)})
        assign(socket, :told_room, room)
      end

    tell_sight(socket)
  end

  defp tell_pane(socket), do: socket

  defp tell_sight(%{assigns: %{pane: pid, told_sight: told} = assigns} = socket) do
    case in_sight(assigns) do
      ^told ->
        socket

      sight ->
        send(pid, {:in_sight, sight})
        assign(socket, :told_sight, sight)
    end
  end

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

  # New's card goes as the person turns elsewhere. A group being made there
  # is followed no more, wherever they are when it is made.
  defp leave_start(%{assigns: %{creating: creating}} = socket) do
    assign(socket,
      starting: false,
      creating: if(creating == :followed, do: :left, else: creating)
    )
  end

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
  def handle_event("close", _params, socket), do: {:noreply, to_canvas(socket)}

  def handle_event("toggle", params, socket),
    do: handle_event(if(messages?(socket.assigns), do: "close", else: "open"), params, socket)

  # The hand's way back to the strip, its head's or the browser's Back, and
  # its switch between the messages and the canvas of the thread on screen.
  # Back may move the address to another thread's (`at`), which the shell
  # then shows: the strip stays before the person through it.
  def handle_event("strip", params, %{assigns: %{screen: screen}} = socket) do
    at = params["at"]
    back = if is_binary(at) and at != screen, do: at
    {:noreply, socket |> assign(:back_at, back) |> to_strip()}
  end

  def handle_event("side", %{"side" => "messages"}, socket),
    do: {:noreply, socket |> to_messages() |> remember()}

  def handle_event("side", %{"side" => "canvas"}, socket), do: {:noreply, to_canvas(socket)}

  # The menu's button on the hand's canvas side, whose panel holds none of
  # the thread's views: they come as the messages' do, the same thread's or
  # chat's, and nothing of them is seen but the menu and what its acts
  # answer. The panel stays closed, so its lines float and nothing is read.
  def handle_event("menu", _params, %{assigns: %{phase: :ready, hand: true} = assigns} = socket)
      when not assigns.open and not assigns.menu and assigns.showing == "thread",
      do: {:noreply, socket |> to_messages() |> assign(open: false, menu: true)}

  def handle_event("menu", _params, socket), do: {:noreply, socket}

  # What waits on the person in the thread shown, pressed: its canvas, where
  # the card is, as a press on a thread reaches it, and in the hand, which
  # has one side before the person, that side.
  def handle_event("waits", _params, %{assigns: %{thread: %{} = thread}} = socket) do
    socket = reach(socket, thread)
    {:noreply, if(socket.assigns.hand, do: to_canvas(socket), else: socket)}
  end

  def handle_event("waits", _params, socket), do: {:noreply, socket}

  # What the page is to the person: whether their browser shows it, and
  # whether it is the hand's. The first word of that decides what the hand
  # begins with: the strip, or, where the page's address named a thread, its
  # messages. A desk made narrow keeps what it showed.
  def handle_event(
        "screen",
        %{"posture" => posture, "shown" => shown},
        %{assigns: %{phase: :ready, hand: was}} = socket
      )
      when posture in ["hand", "desk"] and is_boolean(shown) do
    socket = assign(socket, hand: posture == "hand", shown: shown)
    socket = if posture == "desk", do: put_away(socket), else: socket

    {:noreply,
     case {was, socket.assigns} do
       {nil, %{hand: true, screen: "daily"}} ->
         assign(socket, :showing, "list")

       {nil, %{hand: true}} ->
         socket |> open_on(nil) |> remember()

       {false, %{hand: true, open: open}} ->
         assign(socket, :showing, if(open, do: "thread", else: "list"))

       _as_it_was ->
         socket
     end}
  end

  def handle_event("screen", _params, socket), do: {:noreply, socket}

  # A tab at the strip's head, pressed: the strip turns to its threads,
  # Aqua's the person's own, Chats' the ones they share with people.
  def handle_event("door", %{"door" => door}, socket) when door in ["aqua", "chats"],
    do: {:noreply, socket |> leave_start() |> choose(door) |> assign(:earlier, nil)}

  # A tag's heading pressed, and the row under a long one.
  def handle_event("fold", %{"tag" => tag}, socket) when is_binary(tag),
    do: {:noreply, turn_heading(socket, :folded, tag)}

  # The row pressed gives the keyboard to the first thread it revealed, or
  # with the rest put away to the last that stays.
  def handle_event("more", %{"tag" => tag}, socket) when is_binary(tag) do
    under = for %{tags: tags} = work <- works(socket.assigns.threads), tag in tags, do: work.id
    at = if tag in socket.assigns.more, do: @under - 1, else: @under
    row = heading_id(tag) <> "-thread-" <> (Enum.at(under, at) || "")
    {:noreply, socket |> turn_heading(:more, tag) |> push_event("aqua:row", %{row: row})}
  end

  # New under Chats: a card beside the strip with the people on this CYFR,
  # where a press starts a chat and New group a group.
  def handle_event("people", _params, socket) do
    {:noreply,
     socket
     |> assign(starting: true, people_name: nil)
     |> read_people()
     |> push_event("aqua:people", %{})}
  end

  # The card put away: its close, Escape, or a press outside it.
  def handle_event("close_people", _params, %{assigns: %{starting: true}} = socket),
    do: {:noreply, socket |> leave_start() |> push_event("aqua:left", %{})}

  def handle_event("close_people", _params, socket), do: {:noreply, socket}

  # New under Aqua: new work, on no thread until its send opens one; the
  # canvas stays as it is till then.
  def handle_event("new_work", _params, socket) do
    {:noreply,
     socket
     |> from_strip()
     |> end_refusal()
     |> drop_external()
     |> end_news()
     |> leave_start()
     |> assign(thread: nil, drafting: true, showing: "thread", tab: "thread", steps: nil)
     |> switch_pane(:new)
     |> push_event("aqua:compose", %{})}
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
    do: {:noreply, land(socket, "chat")}

  def handle_event("to_chat", _params, socket), do: {:noreply, socket}

  # The panel pinned beside the strip, pushing the canvas right, or over
  # the canvas: kept with the person's preferences.
  def handle_event("pin", _params, %{assigns: %{pinned: pinned}} = socket) do
    case keep_choice(socket, %{"panel_overlay" => pinned || nil}) do
      {:ok, _user} -> {:noreply, assign(socket, :pinned, not pinned)}
      _unwritten -> {:noreply, assign(socket, :error, "Couldn't save that just now.")}
    end
  end

  # Today's daily thread, and the daily thread's canvas on screen: Today in
  # the header and the strip's first row.
  def handle_event("today", _params, socket),
    do: {:noreply, socket |> from_strip() |> end_refusal() |> ask_screen("daily") |> own_today()}

  # The thread's posts or, on a workspace thread, its steps.
  def handle_event(
        "tab",
        %{"tab" => "steps"},
        %{assigns: %{thread: %{kind: "workspace"}, external: nil}} = socket
      ),
      do: {:noreply, socket |> assign(:tab, "steps") |> read_steps()}

  def handle_event("tab", _params, socket), do: {:noreply, assign(socket, :tab, "thread")}

  # A workspace thread of the strip's, or the daily thread shown (its Needs
  # you), shown here and on screen.
  def handle_event("show_thread", %{"id" => id}, socket) do
    case own_thread(socket, id) do
      %{} = thread -> {:noreply, socket |> from_strip() |> end_refusal() |> reach(thread)}
      nil -> {:noreply, socket}
    end
  end

  # A chat of the strip's.
  def handle_event("open_shared", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, pick_external(socket, id, "chat")}

  # Click a person → the pair of the two of you, found or made, and picked.
  # The press names them by the ref this process drew for them, resolved
  # here to the id it holds; the tool decides reachability (anyone the door
  # admits to this CYFR).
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
         socket |> read_people() |> assign(:error, "That person is no longer listed here.")}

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

    {:noreply, socket |> assign(:people_name, name) |> read_people()}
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

  # As the pane's: a floating answer did not follow what the browser holds.
  def handle_event("draw_answers", _params, %{private: %{writing: {_turn, held}}} = socket),
    do: {:noreply, ThreadPaneLive.resend_answers(socket, "aqua-panel-afloat", held)}

  def handle_event("dismiss_notice", _params, socket),
    do: {:noreply, assign(socket, :notice, nil)}

  def handle_event("dismiss_error", _params, socket),
    do: {:noreply, socket |> end_refusal() |> assign(:late, [])}

  # The row at the list's foot: the tab's earlier days and archived ones,
  # listed under it, or folded again.
  def handle_event("earlier", _params, %{assigns: %{earlier: nil}} = socket),
    do: {:noreply, read_earlier(socket, @earlier_page)}

  def handle_event("earlier", _params, socket), do: {:noreply, assign(socket, :earlier, nil)}

  # The row at their end: as many again, the keyboard given to the first of
  # them, since the row itself goes with the oldest.
  def handle_event("older", _params, %{assigns: %{earlier: %{limit: limit}}} = socket) do
    socket = read_earlier(socket, limit + @earlier_page)

    case Enum.at(socket.assigns.earlier.rows, limit) do
      %{id: id} -> {:noreply, push_event(socket, "aqua:row", %{row: "aqua-strip-thread-" <> id})}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("older", _params, socket), do: {:noreply, socket}

  # One of those pressed: reached as any thread of the strip's is.
  def handle_event("earlier_thread", %{"id" => id}, socket) when is_binary(id) do
    case own_thread(socket, id) do
      %{} = thread -> {:noreply, socket |> from_strip() |> end_refusal() |> reach(thread)}
      nil -> {:noreply, if(shared?(id), do: pick_external(socket, id, "chat"), else: socket)}
    end
  end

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
  def handle_info({:pane, _pane, {:ready, pid, on}}, socket) do
    socket = assign(socket, pane: pid, told_room: nil, told_sight: nil)
    {:noreply, if(on != pane_on(socket.assigns), do: switch_pane(socket), else: socket)}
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

  # A grant the pane's turn needs, or a yes or no of the pane's: asked in
  # the panel's own layer, under the panel's context; the outcome goes
  # back to the pane.
  def handle_info({:pane, _pane, {:prompt, pid, prompt}}, socket) when is_pid(pid) do
    {:noreply, SystemLayer.relay(socket, pid, prompt, layer_id())}
  end

  def handle_info({:pane, _pane, {:links, links}}, socket),
    do: {:noreply, assign(socket, :offers, links)}

  # The pane's turn ended where the person asked to be taken
  # (`PrismWeb.ThreadPaneLive`'s "Going where the person asked"), while the
  # panel is open before the person, covered by no page and asking about
  # no chat, and the thread is still one of theirs or a chat: the page
  # gives up the keyboard (`aqua:taken`), so no box holds it after, and the
  # shell takes the link's own road, the page moved to its address as a new
  # entry, from which the thread opens as a press of it lands. Otherwise
  # nothing moves, and the link stands under the reply.
  def handle_info({:pane, _pane, {:switch, id}}, %{assigns: %{phase: :ready} = assigns} = socket)
      when is_binary(id) do
    if assigns.open and before_person?(assigns) and is_nil(assigns.external) and
         (shared?(id) or own_thread(socket, id) != nil) do
      if socket.parent_pid, do: send(socket.parent_pid, {:take, id})
      if is_pid(assigns.pane), do: send(assigns.pane, {:followed, id})

      {:noreply,
       socket
       |> assign(:taken, if(shared?(id), do: id))
       |> push_event("aqua:taken", %{})}
    else
      {:noreply, socket}
    end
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

  # The screen shows another subject: its kind's tab is chosen, whoever
  # opened it, so the strip lists it and marks it, unfolding the row at its
  # foot for one listed there (`reveal/2`), and an open panel turns to it unless the thread it shows belongs there; a closed one
  # opens on the External thread it picked, and on any other subject next.
  # A pick waiting on the shell goes when the shell shows another thread,
  # which is how it answers a pick it refuses. In the hand at the strip,
  # whatever is shown comes before the person, on its messages, but for what
  # their own Back to the strip moves the address to.
  def handle_info({:shown, id}, %{assigns: %{back_at: id}} = socket) when is_binary(id) do
    {:noreply, socket} = handle_info({:shown, id}, assign(socket, :back_at, nil))
    {:noreply, assign(socket, :showing, "list")}
  end

  def handle_info({:shown, subject}, socket) when is_binary(subject) do
    # What it shows already chooses nothing: a panel that reports in on the
    # daily thread keeps the tab the person chose.
    moved? = subject != socket.assigns.screen

    door =
      cond do
        not moved? -> socket.assigns.door
        shared?(subject) -> "chats"
        true -> "aqua"
      end

    socket =
      socket
      |> assign(screen: subject, door: door)
      |> then(&if(door == socket.assigns.door, do: &1, else: assign(&1, :earlier, nil)))
      |> reveal(subject)
      |> drop_other_pick(subject)
      |> left_chat(subject)
      |> follow()

    case socket.assigns do
      %{phase: :ready, open: open, menu: menu} = assigns when open or menu ->
        {:noreply, turn_to_screen(socket, assigns, subject)}

      %{phase: :ready, pending: {^subject, _to}} ->
        {:noreply, socket |> open_on(nil) |> remember()}

      %{phase: :ready, hand: true, showing: "list"} when moved? ->
        {:noreply, socket |> open_on(nil) |> remember()}

      %{external: %{id: ^subject}} ->
        {:noreply, socket}

      _closed ->
        {:noreply, socket |> drop_external() |> let_go(subject) |> head_chat()}
    end
  end

  # A page of Prism's over the desktop, and the panel with it, or none.
  def handle_info({:covered, covered}, socket) when is_boolean(covered),
    do: {:noreply, assign(socket, :covered, covered)}

  # A tincture opened in the hand: the canvas it stands on is shown.
  def handle_info(:canvas, %{assigns: %{phase: :ready, hand: true}} = socket),
    do: {:noreply, to_canvas(socket)}

  def handle_info(:canvas, socket), do: {:noreply, socket}

  # The desktop opens the panel for a canvas's settings: at the pick `ref`
  # names, on the tab `tab`.
  # The taken chat's box was drawn with its mark: forgotten now.
  def handle_info({:taken_drawn, id}, %{assigns: %{taken: id}} = socket),
    do: {:noreply, assign(socket, :taken, nil)}

  def handle_info({:taken_drawn, _id}, socket), do: {:noreply, socket}

  def handle_info({:open, tab, ref}, %{assigns: %{phase: :ready}} = socket)
      when tab in [:list, :aqua, :chat] and (is_binary(ref) or is_nil(ref)) do
    {:noreply, socket |> open_at(tab, ref) |> remember()}
  end

  def handle_info({:open, _tab, _ref}, socket), do: {:noreply, socket}

  # A program's question of the followed thread came or ended: whether
  # today waits on its person is read again, and the row floats as any.
  def handle_info(
        %ThreadEvent{thread_id: id, kind: :message, data: %{kind: "question"} = row},
        %{assigns: %{followed: id}} = socket
      ) do
    socket = read_waits(socket)
    {:noreply, if(socket.assigns.open, do: socket, else: afloat(socket, :message, row))}
  end

  # The followed thread moved. Closed, the panel floats its text being
  # written and its new rows. Open, a workspace thread's steps are read
  # again while the steps tab is open.
  def handle_info(
        %ThreadEvent{thread_id: id, kind: kind, data: data},
        %{assigns: %{followed: id, open: false}} = socket
      ) do
    {_turn, before} = socket.private.writing
    {_turn, now} = writing = ThreadPaneLive.streamed(socket.private.writing, kind, data)

    {:noreply,
     socket
     |> put_private(:writing, writing)
     |> ThreadPaneLive.move_answers("aqua-panel-afloat", before, now)
     |> afloat(kind, data)}
  end

  def handle_info(%ThreadEvent{thread_id: id, kind: kind}, %{assigns: %{followed: id}} = socket)
      when kind in @step_events,
      do: {:noreply, read_steps(socket)}

  def handle_info(%ThreadEvent{}, socket), do: {:noreply, socket}

  # A daily or a workspace thread moved, was named, was read or left, or a
  # turn there began or ended waiting on its person: the list is read
  # again, and the thread shown with it when it is that one.
  def handle_info(%ThreadListed{kind: kind, id: id}, %{assigns: %{phase: :ready}} = socket)
      when kind in [:daily, :workspace],
      do: {:noreply, socket |> read_list() |> reread_shown(id)}

  # A thread deleted: today's is made again by the next open, and the
  # thread shown, or the room of the crew member's thread shown, leaves
  # the panel (`leave/2`). It leaves the strip, whether or not it was the
  # one shown.
  def handle_info(%ThreadListed{kind: :removed, id: id}, socket) do
    socket =
      case socket.assigns do
        %{today: %{id: ^id}} ->
          assign(socket, today: nil, unread: 0, cooking: false, today_asks: false)

        _assigns ->
          socket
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
  # lines may float (`keep_chats/2`), and the archived ones that hold
  # something to count, or all of them unfolded. A line posted to the chat in sight is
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

  # A card of the daily thread moved, or the person's day may have, by a
  # move of their zone or at midnight (`Aqua.Day.tell/1`): whether one
  # waits is read again, and today's date,
  # so the panel says the day the canvas does, at once.
  def handle_info(%Cyfr.Bus.Cards{}, %{assigns: %{phase: :ready}} = socket),
    do: {:noreply, socket |> read_waits() |> turn_day()}

  def handle_info(%Cyfr.Bus.Cards{}, socket), do: {:noreply, socket}

  # The person changed their preferences on any of their screens: the
  # headings they folded or list whole are read again. The tab and the pin
  # are each screen's own until it opens again.
  def handle_info(
        %Cyfr.Bus.LayoutPublished{kind: :prefs},
        %{assigns: %{phase: :ready, context: context}} = socket
      ),
      do: {:noreply, assign(socket, Keyword.take(choices(context), [:folded, :more]))}

  def handle_info(%Cyfr.Bus.LayoutPublished{}, socket), do: {:noreply, socket}

  # Someone signed in, or was signed out, as a denial does: the people New's
  # card lists are read again while it is open.
  def handle_info(%Cyfr.Bus.Session{}, %{assigns: %{phase: :ready, starting: true}} = socket),
    do: {:noreply, read_people(socket)}

  def handle_info(%Cyfr.Bus.Session{}, socket), do: {:noreply, socket}

  # The day may have turned with nothing announced: one that did is told
  # to the person's other screens, whose canvases hold a picture of the
  # day before until told.
  def handle_info(:day, %{assigns: %{day: before}} = socket) do
    Process.send_after(self(), :day, @day_ms)
    socket = turn_day(socket)
    if before != nil and socket.assigns.day != before, do: Aqua.tell_day(socket.assigns.context)
    {:noreply, socket}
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

  # Closed, the panel holds no thread of another screen, whose messages its
  # next open does not show and the hand's head would name.
  defp let_go(%{assigns: %{thread: %{} = thread}} = socket, subject),
    do: if(lives_in(socket, thread) == subject, do: socket, else: assign(socket, :thread, nil))

  defp let_go(socket, _subject), do: socket

  # A chat come to the hand's canvas without its messages is read for the
  # head over it, which names it as the messages' does.
  defp head_chat(%{assigns: %{hand: true, showing: "thread", external: nil, screen: id}} = socket) do
    with true <- shared?(id), {:ok, thread} <- read_shared(socket, id) do
      socket |> assign(:external, picked_chat(thread)) |> assign(:to, "chat")
    else
      _unread -> socket
    end
  end

  defp head_chat(socket), do: socket

  defp turn_to_screen(socket, assigns, subject) do
    cond do
      shared?(subject) and match?(%{id: ^subject}, assigns.external) ->
        socket
        |> land(pending_tab(assigns, assigns.to))

      is_nil(assigns.external) and assigns.thread != nil and
          lives_in(socket, assigns.thread) == subject ->
        socket

      true ->
        show_screen(socket)
    end
  end

  # The panel opened at `ref` on `tab`: a thread of the person's athanor is
  # reached, an External one picked; a `ref` naming none opens on the pick,
  # open or not, where no `ref` leaves an open panel as it is. The threads
  # themselves are the strip.
  defp open_at(socket, :list, ref) do
    cond do
      own_thread(socket, ref) -> open_on(socket, ref)
      shared?(ref) -> socket |> assign(:error, nil) |> pick_external(ref, "chat")
      true -> to_strip(socket)
    end
  end

  defp open_at(%{assigns: %{open: open, external: external}} = socket, tab, ref) do
    cond do
      own_thread(socket, ref) ->
        open_on(socket, ref)

      shared?(ref) ->
        if(open, do: socket, else: open_on(socket, nil))
        |> pick_external(ref, to_string(tab))

      # With no chat picked, the chats.
      tab == :chat and is_nil(external) ->
        socket |> assign(:door, "chats") |> to_strip()

      true ->
        if(open and is_nil(ref), do: socket, else: open_on(socket, nil)) |> on_tab(tab)
    end
  end

  # Aqua asked about the chat picked: today's thread, found now.
  defp on_tab(%{assigns: %{external: %{}}} = socket, :aqua),
    do: socket |> assign(to: "aqua", showing: "thread", door: "aqua") |> show_today()

  defp on_tab(%{assigns: %{external: %{}}} = socket, :chat),
    do: assign(socket, to: "chat", showing: "thread")

  defp on_tab(socket, _tab), do: socket

  # The day turned, with nothing announced: what the strip lists is read
  # again, today's among it.
  defp turn_day(socket) do
    if Aqua.today(socket.assigns.context) == socket.assigns.day,
      do: socket,
      else: read_list(socket)
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(%{phase: :none} = assigns) do
    ~H"""
    <div id="aqua-panel-root">
      <nav id="aqua-strip" aria-label="CYFR" class="aqua-strip">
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
      |> assign(:strip, strip(assigns))
      |> assign(:sections, sections(assigns))
      |> assign(:on_row, on_row(assigns))
      |> assign(:earlier_strip, earlier_strip(assigns))
      |> assign(:foot, foot(assigns))
      |> assign(:room, room(assigns))
      |> assign(:paste_to, paste_to(assigns))
      |> assign(:in_sight, in_sight(assigns))

    ~H"""
    <div
      id="aqua-panel-root"
      phx-hook="AquaPanelKeys"
      data-showing={@showing}
      data-open={@open && "true"}
      data-pinned={@pinned && "true"}
    >
      <%!-- The strip's box is drawn from the first paint, so the room it
            takes (aqua_panel.css) stands before the panel connects and
            nothing beside it moves then; its icons come once connected. --%>
      <nav id="aqua-strip" aria-label="Your threads" phx-hook="AquaStrip" class="aqua-strip">
        <div
          :if={@phase == :ready}
          id="aqua-strip-doors"
          role="tablist"
          aria-label="Whose threads the strip lists"
          class="aqua-strip-doors"
        >
          <button
            id="aqua-panel-button"
            type="button"
            role="tab"
            aria-selected={to_string(@door == "aqua")}
            phx-click="door"
            phx-value-door="aqua"
            aria-label={Enum.join(@doors.aqua.words, ", ")}
            aria-keyshortcuts="Control+J"
            class="aqua-strip-row"
          >
            <span class="aqua-strip-icon" aria-hidden="true">
              <.aqua />
            </span>
            <.strip_name words={@doors.aqua.words} hint="today's thread and your work (Ctrl+J)" />
            <.counts of={@doors.aqua} />
          </button>
          <button
            id="aqua-strip-chats"
            type="button"
            role="tab"
            aria-selected={to_string(@door == "chats")}
            phx-click="door"
            phx-value-door="chats"
            aria-label={Enum.join(@doors.chats.words, ", ")}
            class="aqua-strip-row"
          >
            <span class="aqua-strip-icon" aria-hidden="true">
              <.icon name="chat" />
            </span>
            <.strip_name words={@doors.chats.words} hint="with people" />
            <.counts of={@doors.chats} />
          </button>
        </div>
        <ul
          :if={@phase == :ready}
          id="aqua-strip-threads"
          aria-label={if @door == "chats", do: "Chats", else: "Aqua's threads"}
          data-shown={@on_row}
        >
          <.strip_row :for={{icon, n} <- Enum.with_index(@strip)} icon={icon} first={n == 0} />
          <.strip_section :for={section <- @sections} section={section} />
          <%!-- What the list leaves out, at its very foot, unfolded there. --%>
          <li>
            <button
              id="aqua-strip-earlier"
              type="button"
              phx-click="earlier"
              tabindex="-1"
              aria-expanded={to_string(@earlier != nil)}
              aria-label={Enum.join(@foot.row.words, ", ")}
              class="aqua-strip-row aqua-strip-quiet"
            >
              <span class="aqua-strip-icon" aria-hidden="true"><.icon name="history" /></span>
              <.strip_name words={@foot.row.words} />
              <.counts of={@foot.row} />
            </button>
          </li>
          <.strip_row :for={icon <- @earlier_strip} icon={icon} />
          <li :if={@earlier != nil and @earlier_strip == []} class="aqua-strip-none">
            {if @door == "chats", do: "No archived chats.", else: "Nothing earlier yet."}
          </li>
          <li :if={@earlier != nil and @earlier.more}>
            <button
              id="aqua-strip-older"
              type="button"
              phx-click="older"
              tabindex="-1"
              aria-label={Enum.join(@foot.older.words, ", ")}
              class="aqua-strip-row aqua-strip-quiet"
            >
              <span class="aqua-strip-icon" aria-hidden="true"><.icon name="history" /></span>
              <.strip_name words={@foot.older.words} />
              <.counts of={@foot.older} />
            </button>
          </li>
        </ul>
        <%!-- New is of the tab's kind: new work, which its send gives a
              thread of its own, or the card of people to write to. --%>
        <button
          :if={@phase == :ready}
          id="aqua-strip-start"
          type="button"
          phx-click={start_event(@door, @starting)}
          aria-label={if @door == "chats", do: "New chat", else: "New workspace thread"}
          aria-expanded={@door == "chats" && to_string(@starting)}
          aria-current={(@door == "aqua" and @drafting and @open) && "true"}
          class="aqua-strip-row aqua-strip-start"
        >
          <span class="aqua-strip-icon" aria-hidden="true"><.icon name="plus" /></span>
          <.strip_name
            words={[
              if((@door == "chats" and @threads) && @strip == [], do: "Start a chat", else: "New")
            ]}
            hint={
              if @door == "chats",
                do: "chat with a person or a group",
                else: "a thread for one piece of work"
            }
          />
        </button>

        <div id="aqua-strip-foot" class="aqua-strip-foot">
          <.strip_links context={@context} hand={@hand} />
        </div>
      </nav>

      <%!-- New under Chats: who is on this CYFR, and a group of them. It
            closes by Escape (the root's hook), by its × and by a press
            outside it. --%>
      <section
        :if={@starting}
        id="aqua-strip-people"
        role="dialog"
        aria-label="New chat"
        phx-click-away="close_people"
        class="aqua-strip-people"
      >
        <header class="aqua-panel-head">
          <h2 class="min-w-0 flex-1 truncate text-heading font-bold">New chat</h2>
          <button
            id="aqua-strip-people-close"
            type="button"
            phx-click="close_people"
            aria-label="Close"
            title="Close (Esc)"
            class="icon-button"
          >
            <.icon name="close" />
          </button>
        </header>
        <div class="min-h-0 flex-1 overflow-y-auto px-4 pb-4">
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
        </div>
      </section>

      <%!-- What was refused, beside the strip. --%>
      <div
        :if={@error || @unadded != [] || @late != []}
        id="aqua-panel-error"
        role="alert"
        phx-click="dismiss_error"
        class="aqua-panel-error"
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

      <%!-- The thread or chat picked. Escape from inside (the hook's: the
            views inside keep their keys from this view's bindings) and the
            × hand focus back to Aqua's button. Not modal, and NOT closed by
            a click elsewhere: the page beside it stays live on purpose, so
            nothing traps focus here and nothing listens for a click
            outside. --%>
      <aside
        :if={drawn?(assigns)}
        id="aqua-panel-sheet"
        role="dialog"
        aria-label={sheet_label(@external, @to)}
        tabindex="-1"
        phx-hook="AquaPanel"
        data-side={if @open, do: "messages", else: "canvas"}
        data-to={if chat?(assigns), do: "chat", else: @to}
        data-subject={subject_id(assigns)}
        data-today={(@open and today?(@thread, @today)) && "true"}
        class="aqua-panel flex flex-col text-text-primary focus:outline-none"
      >
        <header class="aqua-panel-head">
          <.back />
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
              <%!-- The face the pane below draws for the member it names. --%>
              <.worn_face
                :if={is_nil(@external) and not @drafting and match?(%{kind: "crew"}, @thread)}
                name={@thread.agent}
                class="h-7 w-7"
              />
              <span
                id="aqua-panel-day-name"
                class="aqua-head-name min-w-0 flex-1 truncate text-heading font-bold"
                title={head_name(assigns)}
              >
                {head_name(assigns)}
              </span>
              <button
                :if={is_nil(@external) and not today?(@thread, @today)}
                id="aqua-panel-today"
                type="button"
                phx-click="today"
                class="aqua-desk min-h-8 shrink-0 rounded-full px-2.5 text-label font-semibold text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
              >
                Today
              </button>
          <% end %>
          <%!-- New work has no thread yet: no canvas of its own to turn
                to and nothing in a menu. --%>
          <.sides :if={not @drafting} at={if @open, do: "messages", else: "canvas"} />
          <%!-- The menu of what the panel shows, which the panel's hook
                opens and closes: the pane's, of the thread's model, soul or
                role and usage, or the chat's, of its people and what is done
                to it. --%>
          <% chat? = chat?(assigns) %>
          <button
            :if={chat? or not @drafting}
            id="aqua-panel-more"
            type="button"
            data-aqua-menu-toggle
            aria-controls={if chat?, do: "shared-more", else: "aqua-panel-pane-menu"}
            aria-expanded="false"
            phx-mounted={JS.ignore_attributes(["aria-expanded"])}
            aria-label={menu_label(chat?)}
            title={menu_label(chat?)}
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
            class="icon-button aqua-desk"
          >
            <.icon name="close" />
          </button>
        </header>

        <%!-- What the thread says of itself, a chip for each thing, under
              the head and over all else on both sides. It stands empty and
              takes no room while there is nothing, so a reader is told as
              something comes, once. On the hand's canvas side the card that
              waits is there already, and the chip leads nowhere, yet keeps the
              focus of the press that led there. --%>
        <div id="aqua-panel-band" role="status" class="aqua-panel-band">
          <button
            :if={waits?(assigns)}
            id="aqua-panel-waits"
            type="button"
            phx-click={@open && "waits"}
            aria-disabled={not @open && "true"}
            title={@open && "Show the canvas, where the card waits"}
            class="aqua-panel-needs"
          >
            Needs you
          </button>
        </div>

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

        <%!-- A chat, under the person's own seat; hidden, not unmounted,
              while Aqua is asked about it. --%>
        <div
          :if={@external && views?(assigns)}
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
                  "taken" => @taken == @external.id,
                  "entry" => @request_entry,
                  "peer" => @request_peer,
                  "invited" => @group_links[@external.id]
                },
                CyfrWeb.ContextGuard.view_session(@instance)
              )
          )}
        </div>

        <%!-- The thread, and over it in the same place a job's steps while
              they are chosen. The thread under them is laid out and not
              seen, so its menu opens there as it does over its posts. --%>
        <div
          :if={views?(assigns)}
          class={[
            "min-h-0 flex-1 grid-cols-[minmax(0,1fr)] grid-rows-[minmax(0,1fr)] *:col-start-1 *:row-start-1",
            if(@external != nil and @to == "chat", do: "hidden", else: "grid")
          ]}
        >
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

          <div class={["flex min-h-0 flex-col", @tab == "steps" && "aqua-panel-unseen"]}>
            {live_render(@socket, PrismWeb.ThreadPaneLive,
              id: "aqua-panel-pane",
              container: {:div, class: "flex min-h-0 flex-1 flex-col"},
              session:
                Map.merge(
                  %{
                    "athanor_id" => @athanor.id,
                    "thread_id" => @thread && @thread.id,
                    "new_work" => @drafting,
                    "room" => @room,
                    "paste_to" => @paste_to,
                    "in_sight" => @in_sight,
                    "links" => @offers,
                    "entry" => @request_entry,
                    "peer" => @request_peer
                  },
                  CyfrWeb.ContextGuard.view_session(@instance)
                )
            )}
          </div>
        </div>
      </aside>

      <%!-- Closed, the followed thread's new lines float over the page at
            the strip's foot (`AquaFloat`), each going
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
        <.faces id="aqua-panel-afloat-faces" faces={@faces} />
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
                dom="aqua-panel-afloat"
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
                shares={@afloat_shares}
              />
            <% end %>
          </div>
        </div>
        <ThreadPaneLive.writing
          id="aqua-panel-afloat-writing"
          dom="aqua-panel-afloat"
          answers={@streams.answers}
          data-afloat-writing
        />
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
  attr :hand, :boolean, default: nil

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
      navigate={PrismWeb.Nav.href(settings_page(@hand), PrismWeb.Focus.route_of(@context))}
      aria-label="Settings"
      class="aqua-strip-row"
    >
      <span class="aqua-strip-icon" aria-hidden="true"><.icon name="cog" /></span>
      <.strip_name words={["Settings"]} />
    </.link>
    """
  end

  # Where the strip opens Settings: at the desk its first page, which stands
  # beside the list there, so the window is not drawn again under a press
  # on its close; else the list, until the page has said what screen it is.
  defp settings_page(false), do: PrismWeb.Nav.first()
  defp settings_page(_hand), do: "/settings"

  # What a thread is known by: today's date on
  # ink, a chat's letters on a round tint and a thread's on a square one.
  attr :icon, :map, required: true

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
      {@icon.letters}<span :if={@icon.month}>{@icon.month}</span>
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

  # A tag's heading and the threads under it (`sections/1`). It wears the
  # mark of the thread on screen when none of that thread's rows is drawn.
  attr :section, :map, required: true

  defp strip_section(assigns) do
    ~H"""
    <li id={@section.id} class="aqua-strip-section">
      <button
        type="button"
        phx-click="fold"
        phx-value-tag={@section.tag}
        tabindex="-1"
        aria-expanded={to_string(not @section.folded)}
        aria-current={@section.holds && "true"}
        aria-label={Enum.join(@section.words, ", ")}
        class="aqua-strip-row aqua-strip-heading"
      >
        <.icon name="right" />
        <.strip_name words={@section.words} />
        <.counts :if={@section.folded} of={@section} />
      </button>
      <ul :if={not @section.folded} aria-label={@section.tag}>
        <.strip_row :for={icon <- @section.rows} icon={icon} under={@section.id <> "-"} />
        <li :if={@section.long}>
          <button
            type="button"
            phx-click="more"
            phx-value-tag={@section.tag}
            tabindex="-1"
            aria-label={
              Enum.join([@section.more_words <> " in " <> @section.tag | @section.rest.words], ", ")
            }
            class="aqua-strip-row aqua-strip-quiet"
          >
            <span class="aqua-strip-icon" aria-hidden="true"><.icon name="dots" /></span>
            <.strip_name words={[@section.more_words | @section.rest.words]} />
            <.counts of={@section.rest} />
          </button>
        </li>
      </ul>
    </li>
    """
  end

  # A thread's row of the strip: its tile, its name and its two numbers.
  attr :icon, :map, required: true
  attr :first, :boolean, default: false, doc: "where Tab enters the list"

  attr :under, :string,
    default: "aqua-strip-",
    doc: "what its id begins with, a heading's own under a heading"

  defp strip_row(assigns) do
    ~H"""
    <li id={@under <> "thread-" <> @icon.id}>
      <button
        type="button"
        phx-click={@icon.push}
        phx-value-id={@icon.id}
        tabindex={if !@first, do: "-1"}
        aria-current={@icon.shown && "true"}
        aria-label={Enum.join(@icon.words, ", ")}
        class="aqua-strip-row"
      >
        <.thread_mark icon={@icon} />
        <.strip_name words={@icon.words} />
        <.counts of={@icon} />
      </button>
    </li>
    """
  end

  # A row's or a tab's two numbers, how many things are being worked on
  # there and how many are unread there, each on the tint of what it
  # counts and neither drawn at none. The row's or the tab's words say them.
  attr :of, :map, required: true

  defp counts(assigns) do
    ~H"""
    <span
      :if={@of.working > 0 or @of.unread > 0}
      class="aqua-strip-counts"
      data-working={@of.working}
      data-unread={@of.unread}
      aria-hidden="true"
    >
      <span :if={@of.working > 0} class="aqua-strip-working">{capped(@of.working)}</span>
      <span :if={@of.unread > 0} class="aqua-strip-unread">{capped(@of.unread)}</span>
    </span>
    """
  end

  defp capped(n), do: if(n > 9, do: "9+", else: n)

  # The hand's way back to the strip, in the head of a thread and of its
  # canvas.
  defp back(assigns) do
    ~H"""
    <button
      type="button"
      data-test="to-strip"
      phx-click="strip"
      class="icon-button aqua-hand"
      aria-label="Back to your threads"
      title="Back to your threads"
    >
      <.icon name="back" />
    </button>
    """
  end

  # The hand's two sides of the thread on screen.
  attr :at, :string, required: true

  defp sides(assigns) do
    ~H"""
    <div class="aqua-hand shrink-0" data-test="sides">
      <.segmented
        name="What this screen shows of the thread"
        event="side"
        param="side"
        chosen={@at}
        options={[{"messages", "Messages"}, {"canvas", "Canvas"}]}
      />
    </div>
    """
  end

  # That a step is done, after the words that say what it was.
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
      class="icon-button aqua-panel-pin aqua-desk"
    >
      <.icon name="pin" />
    </button>
    """
  end

  # The strip's rows over any heading: the chosen tab's threads with no tag.
  defp strip(assigns),
    do:
      for(
        thread <- listed(assigns, assigns.door),
        thread[:tags] in [nil, []],
        do: thread_icon(thread, assigns)
      )

  # What a tab lists, as read, the latest activity first; Aqua's after
  # today's daily thread.
  defp listed(assigns, "chats"), do: chats(assigns.threads)
  defp listed(assigns, _aqua), do: [today_row(assigns) | works(assigns.threads)]

  # And what is unfolded at its foot, the chosen tab's alone.
  defp unfolded(%{earlier: %{rows: rows}, door: door}, door), do: rows
  defp unfolded(_assigns, _door), do: []

  # And what is there, unfolded or not, that holds something to count.
  defp beneath(assigns, "chats"), do: chats(assigns.beneath)
  defp beneath(assigns, _aqua), do: Enum.reject(assigns.beneath, &(&1.kind == :shared))

  # A heading for each tag a thread of Aqua's carries, over every thread
  # that carries it, the latest activity first as they were read. Folded it
  # draws none and sums them; long, it draws the first few until the person
  # asks for the rest, whose numbers stand on the row that asks.
  defp sections(%{door: "chats"}), do: []

  defp sections(%{threads: threads, folded: folded, more: more} = assigns) do
    works = works(threads)

    sections =
      for tag <- tags(works) do
        under = Enum.filter(works, &(tag in &1.tags))
        folded? = tag in folded
        {drawn, rest} = if tag in more, do: {under, []}, else: Enum.split(under, @under)

        Map.merge(summed(if(folded?, do: under, else: []), tag), %{
          id: heading_id(tag),
          tag: tag,
          folded: folded?,
          under: Enum.map(under, & &1.id),
          rows: if(folded?, do: [], else: Enum.map(drawn, &thread_icon(&1, assigns))),
          long: length(under) > @under,
          more_words: if(tag in more, do: "Show fewer", else: "Show more"),
          rest: summed(rest, nil)
        })
      end

    shown = on_row(assigns)
    drawn? = Enum.any?(sections, fn section -> Enum.any?(section.rows, &(&1.id == shown)) end)
    Enum.map(sections, &Map.put(&1, :holds, not drawn? and shown in &1.under))
  end

  # In hex, since a tag is any text and an id is not.
  defp heading_id(tag), do: "aqua-strip-tag-" <> Base.encode16(tag, case: :lower)

  # The tags in use, as a person looks for them: by their letters, whatever
  # accents those wear, which tell apart only two of the same letters.
  defp tags(works) do
    letters =
      &(&1 |> String.normalize(:nfd) |> String.replace(~r/\p{Mn}/u, "") |> String.downcase())

    works |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort_by(&{letters.(&1), &1})
  end

  # And those unfolded at its foot: the tab's earlier days and archived
  # ones, each reached as it is pressed, wherever it lives.
  defp earlier_strip(assigns) do
    for thread <- unfolded(assigns, assigns.door),
        do: %{thread_icon(thread, assigns) | push: "earlier_thread"}
  end

  # The foot's row and the one at the end of what it unfolds, each with the
  # numbers of what it keeps out of sight: all of it folded, then the older
  # than those unfolded.
  defp foot(%{door: door, earlier: earlier} = assigns) do
    beneath = beneath(assigns, door)
    drawn = Enum.map(unfolded(assigns, door), & &1.id)

    %{
      row: summed(if(earlier, do: [], else: beneath), earlier_words(door)),
      older: summed(Enum.reject(beneath, &(&1.id in drawn)), "Show older")
    }
  end

  # New's press: under Chats it opens the card, and puts an open one away.
  defp start_event("chats", true), do: "close_people"
  defp start_event("chats", false), do: "people"
  defp start_event(_aqua, _starting), do: "new_work"

  defp earlier_words("chats"), do: "Archived chats"
  defp earlier_words(_aqua), do: "Earlier and archived"

  # Today's thread as a list lists a thread, under the name it has there.
  defp today_row(assigns) do
    %{
      id: "daily",
      kind: :daily,
      title: "Today",
      day: assigns.day && assigns.day.day,
      date: assigns.day && Threads.day_title(assigns.day),
      state: nil,
      working: assigns.cooking,
      unread: assigns.unread,
      waits_on_you: assigns.daily_cards or assigns.today_asks,
      archived: false,
      with: nil
    }
  end

  # A thread as its row draws it. A daily thread wears its day, today's or
  # the one its title names (`Threads.day_title/1`); a chat the letters of
  # its title, without the people and the day that tell it from another of
  # that title.
  defp thread_icon(%{kind: kind} = thread, assigns) do
    {push, shape, letters} =
      case kind do
        :daily ->
          {"today", "day", thread[:day] || thread.title |> String.split() |> Enum.at(1)}

        :workspace ->
          {"show_thread", "own", initials(thread.title)}

        :shared ->
          {"open_shared", "people", initials(hd(String.split(thread.title, ", with ")))}
      end

    Map.merge(counted(thread), %{
      id: thread.id,
      push: push,
      shape: shape,
      letters: letters,
      month: other_month(thread, assigns),
      shown: thread.id == on_row(assigns),
      words: icon_words(thread)
    })
  end

  # An earlier day's month, which its title names (`Threads.day_title/1`),
  # where it is not the one the person is in.
  defp other_month(%{kind: :daily, title: title}, %{day: %Date{} = today}) do
    with [_weekday, _number, month, year] <- String.split(title),
         true <- "#{month} #{year}" != Calendar.strftime(today, "%b %Y"),
         do: month,
         else: (_this_month -> nil)
  end

  defp other_month(_thread, _assigns), do: nil

  # The row of the thread on screen: an earlier day's own while the panel
  # shows that day on the daily canvas, which is every day's.
  defp on_row(%{screen: "daily", open: true, thread: %{kind: "daily", id: id}, today: today})
       when is_nil(today) or id != today.id,
       do: id

  # New work on screen is New's row's, and no thread's.
  defp on_row(%{drafting: true, open: true}), do: nil
  defp on_row(%{screen: screen}), do: screen

  # What is counted on a row, and summed over its rows on a tab. Working:
  # one while work goes on in the thread or a crew member's under it, a turn
  # or what one left running, so a tab counts the threads at work. Unread: its posts the person
  # has not seen, a run that failed among them by the post it ends with, and
  # one at least while a question of it waits on them: the one number the
  # user ruled (#8687, #8694). Its words are true of it: "N unread" while a
  # post is unread, and "Needs you" while a question waits, a state said
  # after the number and never counted again, alone once all is read.
  defp counted(thread) do
    waiting = if(thread.waits_on_you, do: 1, else: 0)

    %{
      working: if(thread.working, do: 1, else: 0),
      unread: max(thread.unread, waiting),
      posts: thread.unread,
      waiting: waiting
    }
  end

  defp counted_words(%{working: working, unread: unread, posts: posts, waiting: waiting}),
    do: [
      working > 0 && "#{working} working",
      posts > 0 && "#{unread} unread",
      waiting > 0 && work_state("needs_you")
    ]

  # A row's name, today's with its date, made or not yet, and after it its
  # numbers in words and what else a person would open it for: what a screen
  # reader says, and the pointer shows.
  defp icon_words(%{title: name} = thread) do
    Enum.filter(
      [name, thread[:date] | counted_words(counted(thread))] ++
        [
          thread.state == "error" && thread.unread > 0 && "Failed",
          thread.archived && "Archived"
        ],
      & &1
    )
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
    <span id="aqua-panel-external-name" class="contents" title={@external.label}><span
      data-pair={@external.kind == "pair"}
      class={[
        "aqua-head-name min-w-0 flex-1 truncate text-heading font-bold",
        if(@tells == "", do: "leading-5", else: "leading-4")
      ]}
    >{@head}</span><span
      :if={@tells != ""}
      id="aqua-panel-external-tells"
      class="order-last line-clamp-2 basis-full break-words text-label text-text-secondary"
    >{@tells}</span></span>
    """
  end

  # Whether that is a chat: the one picked, shown as itself, or at the
  # hand's canvas side one on screen the panel has not read.
  defp chat?(%{external: %{}, to: to}), do: to == "chat"
  defp chat?(%{open: open, screen: screen}), do: not open and shared?(screen)

  # Whether a card on the canvas of the thread shown, or a turn of its
  # room, waits on the person: a job listed, or an earlier day or a job
  # archived, which the strip's foot counts (`read_beneath/1`) while it
  # waits.
  defp waits?(%{external: nil} = assigns) do
    case canvas_of(assigns) do
      "daily" -> assigns.daily_cards or day_asks?(assigns)
      id -> waits_in?((assigns.threads || []) ++ assigns.beneath, id)
    end
  end

  defp waits?(_assigns), do: false

  # Whether a turn of the day shown, or of its crew member's thread shown,
  # waits on the person: today's with no other day before them.
  defp day_asks?(%{today: today} = assigns) do
    case day_of(assigns.thread) do
      id when is_nil(id) or (today != nil and id == today.id) -> assigns.today_asks
      id -> waits_in?(assigns.beneath, id)
    end
  end

  defp day_of(%{kind: "daily", id: id}), do: id
  defp day_of(%{kind: "crew", parent_id: room}), do: room
  defp day_of(_thread), do: nil

  defp waits_in?(threads, id), do: Enum.any?(threads, &(&1.id == id and &1.waits_on_you))

  # The canvas the thread shown lives in, known before the shell shows it; a
  # crew member's, or none, is the one on screen.
  defp canvas_of(%{thread: %{kind: "daily"}}), do: "daily"
  defp canvas_of(%{thread: %{kind: "workspace", id: id}}), do: id
  defp canvas_of(%{screen: screen}), do: screen

  defp menu_label(true), do: "People and options for this chat"
  defp menu_label(false), do: "This thread's menu"

  # The chat or thread the panel shows, whose menu its head opens.
  # One a closed panel has read nothing of yet is named by nothing here.
  defp subject_id(%{external: %{id: id}, to: "chat"}), do: id
  defp subject_id(%{thread: %{id: id}}), do: id
  defp subject_id(_assigns), do: nil

  defp sheet_label(%{label: label}, "chat"), do: label
  defp sheet_label(_external, _to), do: "Your Aqua"

  # The two tabs, each its name and the numbers of the threads it lists
  # summed, those at its foot among them, unfolded or not.
  defp doors(assigns),
    do: %{aqua: door("Aqua", assigns, "aqua"), chats: door("Chats", assigns, "chats")}

  defp door(name, assigns, door),
    do: summed(listed(assigns, door) ++ beneath(assigns, door), name)

  # The threads' numbers, each thread once, and the words that say them
  # after `name`.
  defp summed(threads, name) do
    counts = Enum.map(threads, &counted/1)

    sums = %{
      working: Enum.sum_by(counts, & &1.working),
      unread: Enum.sum_by(counts, & &1.unread),
      posts: Enum.sum_by(counts, & &1.posts),
      waiting: Enum.sum_by(counts, & &1.waiting)
    }

    Map.put(sums, :words, Enum.filter([name | counted_words(sums)], & &1))
  end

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

  # What the panel's head calls the thread it shows: today's is Aqua's, as
  # it is while Aqua is asked about a chat, and any other goes by the name
  # its row of the strip has, an earlier day by its day, so what the menu
  # does is seen to be that day's. One a closed panel holds none of is named
  # from its row too.
  defp head_name(%{external: nil, drafting: true}), do: "New work"

  defp head_name(%{external: nil, thread: %{kind: kind} = thread}) when kind != "daily",
    do: thread_name(thread)

  defp head_name(%{external: nil, thread: nil, screen: screen} = assigns) when screen != "daily",
    do: Enum.find_value(assigns.threads || [], "Aqua", &(&1.id == screen && &1.title))

  defp head_name(%{external: nil, thread: %{title: title} = thread, today: today}),
    do: if(today?(thread, today), do: "Aqua", else: title)

  defp head_name(_assigns), do: "Aqua"

  # A crew member's thread by its member, any other by its title, its one
  # name (a daily thread's is its day in words).
  defp thread_name(%{kind: "crew", agent: agent}), do: "#{agent}'s thread"
  defp thread_name(%{title: title}), do: title

  @doc "The id of the panel's own system layer, beside the page's."
  @spec layer_id() :: String.t()
  def layer_id, do: @layer
end
