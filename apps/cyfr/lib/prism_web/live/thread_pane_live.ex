# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ThreadPaneLive do
  @moduledoc """
  One thread of the person's own Aqua on screen: the tape, the composer
  and the uploads — a window onto `Aqua.Runner` for one thread, under one
  focused context. Its host is Aqua's panel (`PrismWeb.AquaPanelLive`),
  which mounts one pane (`id: "aqua-panel-pane"`) focused on the person's
  own athanor.

  The pane is a nested LiveView with its own mailbox, authenticated
  session context and owner-checked athanor focus. Runner calls, row
  reads and attachment writes use that context, independently of the
  host's.

  The composer's Stop (`thread.stop`) stands only while it ends
  something: while a turn of the thread runs, waits or is queued and, on
  a workspace thread, while the stop would end anything in it or in a
  crew thread under it, a page's call included (`Aqua.stop_ends?/2`), so
  it stops a crew member's work there too. The line a stopped turn leaves says who stopped it; a turn
  the server took over when it restarted says only that it restarted.

  The host names the thread at mount and turns the pane to another with
  `{:switch_thread, id | nil}` — the athanor's reads (the row, the
  roster, the members, the models) are made once, the thread's (its
  rows, the runner's live state, the subscription) on every turn. What
  the host must know travels back as `{:pane, id, message}` to
  `socket.parent_pid`, first of all `{:ready, pid, thread_id}` once the
  pane is live, which is how the host learns where to send the switch.

  A send from a daily thread, of today or an earlier day, or from a pane
  on no thread names no thread and joins today's daily thread
  (`thread.send`); its files are written under today's first
  (`thread.today`). When the thread it joined is not the one shown, the
  pane turns to it and asks its host to show it, `{:open_thread, id}`.
  New work is a pane on no thread that the host turns to with
  `{:switch_thread, :new}`, or mounts with `new_work` in the session, and
  that reports itself `:new`: the box asks what is to be done, offers the
  crew member its Aqua runs on where there is one to choose, and takes
  words alone, and their send opens a workspace thread of its own on the
  person's road (`workspace.open` naming no daily thread, no post and no
  title, which the provider makes of their first line) and tagged with
  nothing, writing nothing on a daily thread; the pane
  turns to it and asks its host to show it. Nothing is made before the
  send, and a refused one leaves the words in the box. The box keeps its
  draft under `new` (`AquaChat`), which a send that opens lets go, and it
  carries the screen's zone, as a send does. While the assistant cannot
  answer (the page says why) nothing opens and Send cannot be pressed.
  While the pane shows a thread and is in sight the person has seen it:
  the read mark moves to the newest row when the thread opens and as each
  row lands (`Aqua.mark_read/3`, forward only). The host says whether the
  pane is in sight, `in_sight` in the session (a pane with no host is) and
  `{:in_sight, sight}` after: true, false while the host hides it, or
  `:behind` while it is drawn and the page is not before the person. Only
  in sight does the mark move, and to the newest row shown once the pane
  is so again.

  The pane's own yes or no (`PrismWeb.SystemLayer.Prompt.ask/2`) is sent
  to the view that renders the pane, never past it: `{:prompt, pid,
  prompt}`. That view places it in its own system layer, under its own
  context in the same athanor (`PrismWeb.SystemLayer.relay/4`), and the
  yes comes back as its act's event, for the thread it was asked of.

  Every line is named by who sent it (`sent_by`): a person as the console
  names them, the soul as Aqua, a crew member by its name. A schedule's
  fire is written in the server's voice and drawn as that schedule's,
  under its name, never as the person's line. A request to a crew member
  says who asked whom and how it stands: pending, then the outcome of the
  reply that resolved it, its own or another request's (`Arca.Schemas.Message`'s
  `resolved_by`), the same live and read again; the replies to it stand
  beneath it, and once its member's thread stands it opens that thread.
  A reply whose request is not on screen stands on its own. A room lists
  the threads of the crew members its roster holds (`Aqua.roster/1`): a
  member taken out of the crew keeps its thread, which the list leaves
  out. A member's thread names its member and leads back to its room; it
  has no composer, since the person speaks to Aqua, who hands the member
  its jobs, and offers only Stop while a turn runs, waits or is queued
  there and, while it stands, archiving (`thread.archive`), refused while
  work runs there. The pane
  opens none of them: it asks its host to open the thread, `{:open_thread,
  id}`. Any thread it shows is deleted from its menu (`thread.delete`), a
  room with its crew threads, once the person says yes to what the
  owner's read names goes (`thread.deletion`), and exactly that; the host
  leaves a thread the person's list announces removed.

  The pane is told the chat Aqua is asked about, when the person pressed
  "Ask Aqua about this chat" in one: the panel hands it `room`, that
  thread as `%{"shared_thread_id" => id, "title" => title}` or nil, and
  `paste_to`, the person's External threads in that shape, in the
  session and as `{:room, room, paste_to}` after. Every send beside a
  room carries it (`thread.send`'s `room`), bound into the turn it opens,
  and that turn's chat reads address that room alone
  (`Aqua.Tape.asked_beside/1`); nothing of the room is read into the
  send. Each line the person may say aloud offers to paste it onto a
  chat (`thread.aloud`): a line of a turn asked beside a chat names that
  chat, whichever room the panel shows now, with a way to choose
  another; a line of a turn asked beside none names no chat, and the
  person chooses among `paste_to` each time. Until the
  person dismisses it, a line says that what Aqua reads in a shared
  thread, other people's words included, goes to their model provider;
  dismissing it writes `users.prefs`' `aqua_reads_threads_seen`, so it is
  said once.

  A workspace thread's own report is its closing word, drawn as Aqua's
  post headed Report (or, for the server's, as CYFR's sentence that Aqua
  could not run it) with the files it names, from the posts that hold
  them. Nothing of a workspace thread is written on a daily thread any
  more; the pointer and each report earlier releases left there is a
  card: the post as it was written (a report's summary with its
  pictures, files and links), the workspace thread's state as it is now
  (`Aqua.workspace/2`, worded by `PrismWeb.DisplayHelpers.work_state/1`,
  never the outcome the report was written with), and Open, which asks
  the host to open that thread, `{:open_thread, id}`. A pointer's line
  names the thread's title as it is now where its Aqua renamed it since,
  and a report's label reads that title. The state and the title are read
  again when the person's list announces the thread (`Cyfr.Bus.ThreadListed`,
  on their `Cyfr.Bus.threads/2` topic); a thread the list says left takes
  its cards with it. A thread that cannot be found any more has no Open.

  The chat draws no card of a thread's: the cards live on its canvas,
  which alone acts on them. A stored post that holds a person's act on a
  card is drawn as what they did, from the act its payload holds and the
  card as it was read then (`card_as_read`); a canvas's message
  to Aqua, a post in the server's voice, is drawn from the acts its
  payload lists, labelled with the canvas.

  The pane reads a thread's newest posts only, `@window` of them, and has
  no way to earlier ones, which may exist and are shown nowhere here.

  A daily thread reads as one timeline. Each day is its own thread, stored
  as before; the pane draws the days before the one it shows above it, the
  oldest first, each under a divider that says its date, `@days` of them
  that hold a row at a time and no further back than `@timeline` rows, with
  a control for the days before those, each press of which reaches that
  much further and says when nothing earlier stands. A day deleted
  elsewhere leaves the timeline as the person's list announces it. The day shown is the pane's thread, read, followed and
  marked as any thread is. The newest day before it is followed too, so a
  turn still running there when the day turned goes on landing its rows
  where the person reads them, drawn again whole as each lands; older days
  stand as they were read.

  What a turn asks of the browser is its sender's alone, heard by each of
  their panes on the turn's thread: a page the assistant points at is
  offered as a link under that thread and no other (`<dom>-links`), until
  it is pressed or shut, and never followed, so
  the page the person is reading stays, a tincture's as a button, "Open
  ‹name›", whose one press opens it on the desktop, and a thread's
  (`ui.thread.show`) the same by its title, a chat's by its one name as
  the person's own seat reads it, and a page Settings names the
  same by that page's name, with the name a new form there is filled
  with ("Open Schedules with “…” filled in"); an address no page names is
  offered as it is. Every other intent is pushed
  as `aqua:intents` naming this pane. A turn moves the person's screen
  only to a thread they asked to go to, as below; every other move is
  their own press. The panel keeps a copy of
  the offers (`links` of the session it mounts a pane with), so a pane put
  away and mounted again offers what it offered, but for a thread's link
  whose thread is gone: one deleted while the pane stands leaves at once
  (`Cyfr.Bus.ThreadListed` `:removed`), and a pane mounted again offers
  none that leads nowhere. A thread Aqua's daily turn opened or asked
  again (`workspace.open`) is offered the same way, by that call itself.

  ## Going where the person asked

  A thread's link (`ui.thread.show`) is the one offer a turn's end may
  follow for the person, as their press on it would, and the pane decides
  it from what it knows. The turn was started by a message this pane sent
  (the announcement names the turn's message, and the pane keeps the ids
  of the messages it sent), so no other screen of the person's, no other
  person's, and no turn nobody asked from it (a schedule's, a nudge's, a
  crew member's, or `workspace.open`'s own offer, which names no message)
  is followed. The pane shows a daily thread. The turn ended completed:
  one in error or stopped follows nothing. Nothing was pressed, typed,
  pasted or dropped on the page since that send: the pane's hook says so
  once (`touched`, which carries nothing and can only hold the move back,
  so a page that never says it loses only its own protection). The last
  thread the turn linked and this pane offered is then asked of the host
  (`{:switch, id}`), which opens it as a press of the link lands, while
  the panel is open before the person, covered by no page and asking
  about no chat. In every other case the link stands under the reply.

  The panel's own header names Aqua and the thread, so the pane draws no
  name or thread label of its own, and its model override, soul or crew
  member and token counts sit in a menu (`<dom>-menu`), which its host
  opens: the panel's header through the panel's hook, which also closes
  it. Its status line appears only while it has something to
  say (still being prepared, no assistant, messages queued, a turn being
  asked).
  """

  use PrismWeb, :live_view

  require Logger

  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.{ThreadEvent, ThreadListed}
  alias CyfrWeb.TypedSecrets
  alias Phoenix.LiveView.JS
  alias Sanctum.Tenancy.Users

  @agent_author Prima.Author.agent()
  # The size in pixels a crew member's face is drawn at beside its lines.
  @face 28
  @system_author Prima.Author.system()
  # The `sent_by` of a person's line; any other names an agent.
  @person "person"

  # How many pages the assistant may leave pointed at under a thread at once.
  @max_links 5

  # The thread events that carry a row the pane draws, each with its files
  # as they stand when it arrives (`files_kept/2`).
  @row_events [:message, :request, :reply]

  # How many of a thread's newest rows the pane reads when it opens one.
  @window 500

  # A daily thread's timeline: how many earlier days one step back reads,
  # and the rows of earlier days after which it reads no further back.
  @days 7
  @timeline 300

  # The bytes of a value of a canvas's act the chat draws before it cuts.
  @cut 1024

  # The threads that hold crew threads.
  @rooms Threads.room_kinds()

  # The session, focused on the athanor the host names (`"athanor_id"`), is
  # established and kept current by the guard; a refused one never mounts.
  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, session, socket) do
    ctx = socket.assigns.context
    # Every DOM id here carries the pane's own.
    socket =
      socket
      |> assign(:dom, socket.id)
      |> beside(session)
      |> assign(:time_zone, text_or_nil((get_connect_params(socket) || %{})["time_zone"]))
      |> open(ctx, session)

    if connected?(socket), do: tell_host(socket, {:ready, self(), on(socket)})

    {:ok, socket, layout: false}
  end

  # What the panel hands the pane at its mount: the External thread it
  # picked (`room`), which each send carries, as it is when a room comes;
  # the chats a line may be pasted onto (`paste_to`); and whether the
  # pane is in sight (`in_sight`), which a pane with no host is.
  defp beside(socket, session) do
    room = session["room"]

    socket
    |> assign(:room, room)
    |> assign(:paste_to, List.wrap(session["paste_to"]))
    |> assign(:in_sight, Map.get(session, "in_sight", true))
    |> assign(:reads_notice?, not reads_notice_seen?(socket.assigns.context))
    |> assign(:after_delete, nil)
  end

  @reads_notice_seen "aqua_reads_threads_seen"

  # A person whose row cannot be read is told again rather than never.
  defp reads_notice_seen?(%{instance: instance, user_id: user_id}) when is_binary(user_id) do
    case Users.get(instance, user_id) do
      {:ok, user} -> Users.prefs(user)[@reads_notice_seen] == true
      _unread -> false
    end
  end

  defp reads_notice_seen?(_ctx), do: false

  defp keep_reads_notice_seen(%{instance: instance, user_id: user_id}) when is_binary(user_id) do
    with {:ok, user} <- Users.get(instance, user_id),
         {:ok, _user} <- Users.put_prefs(instance, user, %{@reads_notice_seen => true}) do
      :ok
    else
      {:error, _unkept} -> Logger.warning("[ThreadPaneLive] the reads notice was not kept")
    end
  end

  defp keep_reads_notice_seen(_ctx), do: :ok

  # Everything the pane knows of its athanor, from its own context: the
  # athanor row, the roster (the athanor's soul and crew), the members and
  # the models — read once, however many threads the pane is turned to.
  # The thread named at mount is opened last, the way any thread is.
  defp open(socket, ctx, session) do
    dom = socket.assigns.dom

    # Subscribe BEFORE reading the row: the fill may finish between the two,
    # and a page that read "not yet" without listening would sit on it until
    # someone reloaded.
    if connected?(socket), do: subscribe_athanor(ctx)

    athanor =
      case Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id) do
        {:ok, athanor} -> athanor
        _ -> nil
      end

    # The roster is what the athanor holds: none until Aqua's seed is made,
    # which another attempt's claim, the fill's among them, holds back. The
    # composer stays open while the athanor is prepared, and a send the seed
    # cannot yet admit is held (`deliver/2`) until the fill completes.
    preparing? = preparing?(athanor)
    roster = if connected?(socket), do: Aqua.roster(ctx), else: []

    socket =
      socket
      |> assign(:athanor, athanor)
      |> assign(:athanor_route, PrismWeb.Focus.route_of(ctx))
      |> assign(:thread, nil)
      |> assign(:members, member_labels(ctx))
      |> assign(:roster, roster)
      |> assign(:faces, %{})
      |> assign(:preparing?, preparing?)
      # The crew member the thread shown names, or the one chosen for new
      # work, by name; nil for the one Aqua runs on.
      |> assign(:member, nil)
      |> assign(:drafting, false)
      # Before the socket connects the model's status is not read, and is
      # pending: no status is made up from agents never asked for.
      |> assign(:agents, :unread)
      |> assign(:choice, [])
      |> assign(:model_ready, :pending)
      |> then(&if(connected?(socket), do: read_agents(&1), else: &1))
      |> assign(:own?, Users.own_athanor?(ctx.instance, ctx.user_id, ctx.athanor_id))
      |> assign(:links, leading(Map.get(session, "links", %{}), &linked(ctx, &1)))
      |> assign(:held_send, nil)
      # The ids of the messages this pane sent since the page was last
      # touched, and the thread a turn answering one of them linked to be
      # taken to ("Going where the person asked").
      |> assign(:sent, MapSet.new())
      |> assign(:going, nil)
      |> assign(:model_override, nil)
      |> assign(:models_by_provider, %{})
      |> assign(:models_loaded, false)
      # The last listing answered that the models could not be read.
      |> assign(:models_unread, false)
      # The number of the pane's latest ask of the catalogue: only its
      # answer and its deadline speak.
      |> assign(:asks, 0)
      |> assign(:day_before, nil)
      |> stream_configure(:messages, dom_id: &(dom <> "-m-" <> &1.id))
      |> stream(:messages, [])
      |> stream_configure(:answers, dom_id: &answer_id(dom, &1))
      |> stream(:answers, [])
      |> allow_upload(:attachments,
        accept: :any,
        max_entries: Aqua.attachment_limits().max_files,
        # 20 MB — sized with CyfrWeb.Endpoint's Plug.Parsers :length so a
        # base64-encoded attachment of this size fits through POST /mcp.
        max_file_size: Aqua.attachment_limits().max_file_bytes,
        auto_upload: true
      )

    socket = if connected?(socket), do: load_models(socket), else: socket

    if session["new_work"],
      do: draft(socket),
      else: open_thread(socket, thread_of(ctx, session["thread_id"]))
  end

  # What the pane is on, as it tells its host: a thread's id, `:new` for
  # new work not yet sent, or nil.
  defp on(%{assigns: %{drafting: true}}), do: :new
  defp on(%{assigns: %{thread: thread}}), do: thread && thread.id

  # New work, before it is sent: no thread, the box ready, and a send opens
  # a workspace thread of its own (`open_work/2`). Nothing is made until
  # then.
  defp draft(socket),
    do: socket |> open_thread(nil) |> assign(:drafting, true) |> offer_choice()

  # The athanor's own topic. `Sanctum.Provisioning` broadcasts
  # `:athanor_changed` when a fill completes, which is what clears the
  # preparing state without a reload. And the person's list of threads,
  # which says when a workspace thread a card names moved or left.
  defp subscribe_athanor(%Sanctum.Context{athanor_id: id} = ctx)
       when is_binary(id) and id != "" do
    actor = Sanctum.Context.actor(ctx)
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.agents(actor))
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.vault_changed(actor))
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
    Cyfr.Bus.subscribe_global(actor.instance, Cyfr.Bus.shares())

    if is_binary(ctx.user_id),
      do: Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, ctx.user_id))
  end

  defp subscribe_athanor(_ctx), do: :ok

  defp readiness_moved(%{assigns: %{preparing?: true}} = socket), do: {:noreply, socket}

  defp readiness_moved(socket), do: {:noreply, read_agents(socket)}

  defp preparing?(%{provisioned_at: nil}), do: true
  defp preparing?(_athanor), do: false

  # The thread a host names, under the pane's own context — so a thread
  # another athanor holds is nothing here — or the blank slate, where the
  # first message creates the row.
  defp thread_of(ctx, id) when is_binary(id) and id != "" do
    case Threads.get(Sanctum.Context.actor(ctx), id) do
      {:ok, thread} -> thread
      _ -> nil
    end
  end

  defp thread_of(_ctx, _none), do: nil

  # A thread a link may name: one of the athanor's, or a chat the person
  # sits in that neither they nor its people archived, read through their
  # own seat, titled with its one name; nil for any other.
  defp linked(ctx, "sth_" <> _ = id) do
    case PrismWeb.Ops.call_tool(ctx, "shared_thread.get", %{"thread" => id}) do
      {:ok, %{status: "active", archived_by_you: false, name: name}} -> %{title: name}
      _gone -> nil
    end
  end

  defp linked(ctx, id), do: thread_of(ctx, id)

  # A daily or a workspace thread: one the person archives.
  defp room?(%{kind: kind}), do: kind in ["daily", "workspace"]
  defp room?(_none), do: false

  # A crew member's thread, which the person reads and never writes in.
  defp crew?(%{kind: "crew"}), do: true
  defp crew?(_thread), do: false

  # Whether a workspace thread's Stop would end anything in it or in a
  # crew thread under it (`Aqua.stop_ends?/2`): a crew member's job, or a
  # page's call, runs on while no turn of the pane's own does. A thread of
  # another kind, or a read that fails, is none.
  defp stop_ends(ctx, %{kind: "workspace", id: id}), do: Aqua.stop_ends?(ctx, id) == true

  defp stop_ends(_ctx, _thread), do: false

  # Everything the pane knows of one thread — its rows, the runner's live
  # state and the subscription that keeps them current — replacing what it
  # knew of the last: the tape, the cards, the draft, its files among it,
  # and the turn's state are the thread's, never carried over, and so is a notice.
  defp open_thread(socket, thread) do
    socket =
      socket
      |> unsubscribe_thread()
      |> clear_flash()
      |> carry_after_delete()
      |> assign(:thread, thread)
      |> assign(:drafting, false)
      |> run_on(member_of(socket.assigns.context, thread))
      |> offer_choice()
      |> assign(:assistant, nil)
      |> assign(:input, "")
      |> drop_files()
      |> stream(:messages, [], reset: true)
      |> assign(:requests, %{})
      |> assign(:children, [])
      |> assign(:parent, nil)
      |> assign(:seen, thread && thread.read_seq)
      |> assign(:newest, nil)
      |> assign(:any_messages, false)
      |> assign(:cards, %{})
      |> assign(:works, %{})
      |> assign(:titles, %{})
      |> assign(:shares, nil)
      |> assign(:stop_ends, false)
      |> assign(:reach, %{days: @days, rows: @timeline})
      |> assign(:earlier_read, 0)
      |> assign(:day_ids, [])
      |> assign(:nothing_earlier, false)
      |> assign(:afresh, nil)
      |> assign(:answering, MapSet.new())
      |> assign(:day_drawn, false)
      |> assign(:earlier_days, false)
      |> follow_day_before(nil)
      |> reset_live()

    case {connected?(socket), thread} do
      {true, %{} = thread} ->
        follow_thread(socket.assigns.context.instance, thread)
        live = Aqua.thread_state(socket.assigns.context.instance, thread.id, thread.athanor_id)
        {socket, rows} = socket |> relatives(thread) |> draw_rows(thread)

        socket
        |> apply_live(live)
        |> to_newest()
        |> assign(:stop_ends, stop_ends(socket.assigns.context, thread))
        |> seen(rows |> Enum.map(& &1.seq) |> Enum.max(fn -> nil end))

      _ ->
        socket
    end
  end

  # The tape at its newest line, following it from there until the person
  # scrolls up (`ScrollBottom`, app.js): as a thread opens, as it comes
  # back into sight, and as the person sends.
  defp to_newest(socket),
    do: push_event(socket, "scroll:bottom", %{id: socket.assigns.dom <> "-thread"})

  # The thread's rows as the pane draws them, replacing what it drew.
  # Newest window only: unbounded, this read loaded every row of a
  # long-lived thread into every viewer's socket. The runner's own turn
  # assembly stays windowed separately. What the thread drew live is what
  # it draws opened again: the newest rows it draws (`drawn_kinds/0`),
  # however many of a turn's own rows stand between them. Its cards are
  # posts too, read with them.
  defp draw_rows(socket, thread) do
    ctx = socket.assigns.context

    rows =
      case Threads.latest_messages(Sanctum.Context.actor(ctx), thread.id, @window,
             kinds: drawn_kinds()
           ) do
        rows when is_list(rows) -> rows |> Enum.map(&files_kept(&1, ctx)) |> with_beside(ctx)
        {:error, _} -> []
      end

    rows = with_proposals(rows, ctx, thread.id)
    {shown, requests} = file_replies(rows, ctx)
    {before, more?, read} = days_before(ctx, thread, socket.assigns.reach)

    earlier =
      for {day, day_rows} <- before do
        day_rows = with_proposals(day_rows, ctx, day.id)
        {day_shown, _requests} = file_replies(day_rows, ctx)
        {day, day_rows, day_shown}
      end

    drawn =
      Enum.flat_map(earlier, fn {day, _rows, day_shown} -> [divider(day) | day_shown] end) ++
        if(thread.kind == "daily" and rows_drawn?(shown, earlier),
          do: [divider(thread) | shown],
          else: shown
        )

    every = Enum.flat_map(earlier, &elem(&1, 1)) ++ rows

    socket =
      socket
      |> hold_cards(every)
      |> wear_faces(every)
      |> assign(:titles, Enum.reduce(every, socket.assigns.titles, &card_titles(&2, ctx, &1)))
      |> assign(:shares, standing_shares(every, ctx))
      |> stream(:messages, drawn, reset: true)
      |> assign(:requests, requests)
      |> assign(:afresh, rows |> List.last() |> afresh_of(thread))
      |> assign(:any_messages, rows != [] or earlier != [])
      |> assign(:earlier_days, more?)
      |> assign(:earlier_read, read)
      |> assign(:day_ids, for({day, _rows, _shown} <- earlier, do: day.id))
      |> assign(:day_drawn, rows_drawn?(shown, earlier))
      |> follow_day_before(List.last(before))

    {socket, rows}
  end

  # The days before a daily thread, the oldest first, each with its rows,
  # as far back as `reach` goes: `days` days that hold a row the pane
  # draws, and none further back once `rows` rows are read. A day with no
  # such row is passed over and counts for nothing. Beside them, whether a
  # day stands before the last one read, and how many rows were read. Any
  # other thread has none.
  defp days_before(ctx, %{kind: "daily", day: %Date{} = day}, reach),
    do: walk_back(ctx, Sanctum.Context.actor(ctx), day, reach, [], 0)

  defp days_before(_ctx, _thread, _reach), do: {[], false, 0}

  defp walk_back(ctx, actor, from, reach, days, count) do
    with true <- length(days) < reach.days and count < reach.rows,
         {:ok, earlier} <- Threads.adjacent_day(actor, from, :before),
         rows when is_list(rows) <-
           Threads.latest_messages(actor, earlier.id, @window, kinds: drawn_kinds()) do
      case rows |> Enum.map(&files_kept(&1, ctx)) |> with_beside(ctx) do
        [] ->
          walk_back(ctx, actor, earlier.day, reach, days, count)

        rows ->
          walk_back(
            ctx,
            actor,
            earlier.day,
            reach,
            [{earlier, rows} | days],
            count + length(rows)
          )
      end
    else
      false -> {days, match?({:ok, _}, Threads.adjacent_day(actor, from, :before)), count}
      _none -> {days, false, count}
    end
  end

  # Whether the timeline holds a row, of the day shown or of one before it:
  # it then says the day shown too, with nothing posted there yet.
  defp rows_drawn?(shown, earlier), do: shown != [] or earlier != []

  # A day's divider in the timeline: a row of the stream that is no post.
  defp divider(%{id: id, day: %Date{} = day}),
    do: %{id: "day-" <> id, divider: Threads.day_title(day), day: day}

  # The newest day before the one shown is heard too (`day_before`, its
  # thread), and no other.
  defp follow_day_before(socket, day) do
    held = socket.assigns[:day_before]
    instance = socket.assigns.context.instance
    next = if day, do: elem(day, 0)

    cond do
      (held && held.id) == (next && next.id) ->
        socket

      true ->
        if held, do: unfollow_thread(instance, held)
        if next && connected?(socket), do: follow_thread(instance, next)
        assign(socket, :day_before, next)
    end
  end

  # The rows drawn again: each line's paste names the chats it may go to, an
  # offer's card whether its share stands, and the stream draws a row only when it is put.
  defp redraw_rows(%{assigns: %{thread: %{} = thread}} = socket) do
    if connected?(socket), do: socket |> draw_rows(thread) |> elem(0), else: socket
  end

  defp redraw_rows(socket), do: socket

  # The offers the thread's turns made (`proposal?/1`), read as such
  # (`proposed`), each from where the posts drawn begin, and drawn in its
  # place among them: an offer has its card while its row can be seen.
  defp with_proposals(rows, ctx, thread_id) do
    from = if length(rows) >= @window, do: rows |> Enum.map(& &1.seq) |> Enum.min(), else: 0

    case Threads.messages(Sanctum.Context.actor(ctx), thread_id,
           after_seq: from - 1,
           status: "proposed"
         ) do
      proposals when is_list(proposals) ->
        Enum.sort_by(rows ++ Enum.filter(proposals, &proposal?/1), & &1.seq)

      {:error, _} ->
        rows
    end
  end

  # A request is shown with the replies to it beneath it and the outcome
  # of the reply that resolved it, and kept by id so a reply heard later
  # files under it too; a reply whose request is not among the rows shown
  # stands on its own.
  defp file_replies(rows, ctx) do
    asked = for row <- rows, crew(row) == :request, into: MapSet.new(), do: row.id

    {nested, shown} =
      Enum.split_with(rows, &(crew(&1) == :reply and MapSet.member?(asked, &1.reply_to)))

    replies = Enum.group_by(nested, & &1.reply_to)
    by_id = Map.new(rows, &{&1.id, &1})

    shown =
      Enum.map(shown, fn row ->
        if crew(row) == :request,
          do:
            Map.merge(row, %{
              replies: Map.get(replies, row.id, []),
              outcome: resolved(row, by_id, ctx)
            }),
          else: row
      end)

    {shown, for(row <- shown, crew(row) == :request, into: %{}, do: {row.id, row})}
  end

  # A workspace thread's pointer and reports on this thread, kept by id so
  # a move of that thread draws them again, and each workspace thread they
  # name as it is now.
  defp hold_cards(socket, rows), do: Enum.reduce(rows, socket, &hold_card(&2, &1))

  defguardp is_card(kind, workspace_id)
            when kind in ["pointer", "report"] and is_binary(workspace_id)

  @doc """
  Whether a row is a workspace thread's pointer or report: a post drawn as
  its card (`line/1`), with the thread as it is now (`read_work/3`).
  """
  @spec card?(map()) :: boolean()
  def card?(%{kind: kind, workspace_id: id}) when is_card(kind, id), do: true
  def card?(_row), do: false

  defp hold_card(socket, %{kind: kind, workspace_id: id} = row) when is_card(kind, id) do
    socket = assign(socket, :cards, Map.put(socket.assigns.cards, row.id, row))
    if Map.has_key?(socket.assigns.works, id), do: socket, else: read_work(socket, id)
  end

  defp hold_card(socket, _row), do: socket

  # The outcome of the reply that resolved a request, read among the rows
  # shown or, past them, by its id; nil while it is pending, or when that
  # reply cannot be read.
  defp resolved(%{status: "answered", resolved_by: id}, rows, ctx) when is_binary(id) do
    case Map.fetch(rows, id) do
      {:ok, reply} ->
        reply.outcome

      :error ->
        case Threads.get_message(Sanctum.Context.actor(ctx), id) do
          {:ok, reply} -> reply.outcome
          {:error, _unread} -> nil
        end
    end
  end

  defp resolved(_request, _rows, _ctx), do: nil

  # The request `id` as the store holds its resolution: pending, or
  # answered by the reply it names as its resolver, with that reply's
  # outcome. An announcement names a request; the card takes what the
  # store holds, never the announcement's word. A request that cannot be
  # read answers nil, and the card keeps what it shows.
  defp stored_resolution(ctx, id) do
    actor = Sanctum.Context.actor(ctx)

    case Threads.get_message(actor, id) do
      {:ok, %{status: "answered", resolved_by: by} = request} when is_binary(by) ->
        %{status: "answered", resolved_by: by, outcome: resolved(request, %{}, ctx)}

      {:ok, %{status: status}} ->
        %{status: status, resolved_by: nil, outcome: nil}

      {:error, _unread} ->
        nil
    end
  end

  defp as_stored(request, ctx) do
    case stored_resolution(ctx, request.id) do
      %{} = held -> Map.merge(request, held)
      nil -> request
    end
  end

  defp read_work(socket, id),
    do: assign(socket, :works, read_work(socket.assigns.works, socket.assigns.context, id))

  @doc """
  `works` with the workspace thread `id` as it is now, read under `ctx`:
  one that cannot be found is gone, and one that cannot be read right now
  keeps what `works` held. The pane's cards and the panel's floating ones
  (`PrismWeb.AquaPanelLive`) both hold their threads by it.
  """
  @spec read_work(map(), Sanctum.Context.t(), String.t()) :: map()
  def read_work(works, ctx, id) do
    work =
      case Aqua.workspace(ctx, id) do
        {:ok, record} -> record
        {:error, :not_found} -> :gone
        {:error, _unread} -> Map.get(works, id, :gone)
      end

    Map.put(works, id, work)
  end

  # Each workspace thread `ids` names read again, and its cards drawn again
  # with it (the stream draws a row once, so each is put back).
  defp reread_works(socket, ids) do
    ids = Enum.filter(ids, &Map.has_key?(socket.assigns.works, &1))
    socket = Enum.reduce(ids, socket, &read_work(&2, &1))

    socket.assigns.cards
    |> Map.values()
    |> Enum.filter(&(&1.workspace_id in ids))
    |> Enum.reduce(socket, &stream_insert(&2, :messages, &1))
  end

  # A workspace thread that left the list takes its cards with it: its
  # pointer and reports were deleted with it.
  defp drop_work(socket, id) do
    {gone, kept} =
      Enum.split_with(socket.assigns.cards, fn {_id, row} -> row.workspace_id == id end)

    gone
    |> Enum.reduce(socket, fn {_id, row}, socket -> stream_delete(socket, :messages, row) end)
    |> assign(:cards, Map.new(kept))
    |> assign(:works, Map.delete(socket.assigns.works, id))
  end

  # A post's files as the pane draws them, each one whose bytes the person
  # deleted from Files marked removed (`Aqua.attachments_as_kept/2`), read
  # when the thread opens and when a row arrives. A post already drawn
  # changes at the next read.
  defp files_kept(row, ctx) do
    case Aqua.attachment_refs(row) do
      [] -> row
      _refs -> Map.put(row, :attachments, Aqua.attachments_as_kept(ctx, row))
    end
  end

  # A row's files: those `files_kept/2` read, else the stored refs.
  defp attachments(row),
    do: Map.get(row, :attachments) || Threads.payload(row)["attachments"] || []

  # A room's crew threads, or a crew thread's room.
  defp relatives(socket, %{kind: "crew", parent_id: room_id}),
    do: assign(socket, :parent, thread_of(socket.assigns.context, room_id))

  defp relatives(socket, _room), do: read_children(socket)

  # Read again on each crew row the room hears: a request or a reply names
  # a thread the room may not have listed yet.
  defp read_children(%{assigns: %{thread: %{kind: kind, id: id}}} = socket)
       when kind in @rooms do
    case Threads.children(Sanctum.Context.actor(socket.assigns.context), id) do
      children when is_list(children) -> assign(socket, :children, children)
      {:error, _} -> socket
    end
  end

  defp read_children(socket), do: socket

  # The faces of every crew member the pane names: the thread's own, those
  # of a room's crew threads, and those of the lines in `rows`, read together
  # once for the names there is no face of yet. A member taken out of the
  # crew keeps its lines, so it has a face too.
  defp wear_faces(%{assigns: %{faces: faces, context: ctx} = assigns} = socket, rows) do
    named =
      List.wrap(crew?(assigns.thread) && assigns.thread.agent) ++
        Enum.map(assigns.children, & &1.agent) ++ for(row <- rows, name = member(row), do: name)

    case Enum.uniq(for name <- named, is_binary(name), not is_map_key(faces, name), do: name) do
      [] -> socket
      missing -> assign(socket, :faces, Map.merge(faces, Aqua.faces(ctx, @face, missing)))
    end
  end

  # The faces shown, drawn anew once a crew member's file changed.
  defp redraw_faces(%{assigns: %{faces: faces, context: ctx}} = socket),
    do: assign(socket, :faces, Aqua.faces(ctx, @face, Map.keys(faces)))

  # The crew threads of the members the roster holds; a member taken out
  # of the crew keeps its thread, unlisted.
  defp standing(children, roster) do
    names = MapSet.new(roster, & &1["name"])
    Enum.filter(children, &MapSet.member?(names, &1.agent))
  end

  # The thread a request's member works it in: its newest under this room,
  # the one a delivery makes or finds standing.
  defp member_thread(children, %{addressee: member}),
    do: children |> Enum.filter(&(&1.agent == member)) |> List.last()

  # The pane shows the rows up to `seq` (`newest`), and while it is in
  # sight the person has seen them: the thread's read mark moves to the
  # newest, forward only, and a row at or behind the mark it holds moves
  # nothing. Out of sight the mark holds until the pane shows again.
  defp seen(%{assigns: %{thread: %{}, newest: newest}} = socket, seq) when is_integer(seq) do
    socket
    |> assign(:newest, if(is_integer(newest), do: max(newest, seq), else: seq))
    |> mark_seen()
  end

  defp seen(socket, _seq), do: socket

  defp mark_seen(
         %{assigns: %{in_sight: true, thread: %{id: id}, seen: mark, newest: seq}} = socket
       )
       when is_integer(seq) and (is_nil(mark) or seq > mark) do
    _ = Aqua.mark_read(socket.assigns.context, id, seq)
    assign(socket, :seen, seq)
  end

  defp mark_seen(socket), do: socket

  defp unsubscribe_thread(%{assigns: %{thread: %{id: _, athanor_id: _} = thread}} = socket) do
    unfollow_thread(socket.assigns.context.instance, thread)
    socket
  end

  defp unsubscribe_thread(socket), do: socket

  # A thread's broadcasts: the bus topic its athanor's actor names.
  defp follow_thread(instance, thread) do
    actor = Prima.Actor.in_athanor(instance, thread.athanor_id)
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, thread.id))
  end

  defp unfollow_thread(instance, thread) do
    actor = Prima.Actor.in_athanor(instance, thread.athanor_id)
    Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.thread(actor, thread.id))
  end

  defp reset_live(socket) do
    socket
    |> assign(:running, false)
    |> assign(:paused, false)
    |> assign(:queued, 0)
    # What the thread's program left running after an answer, by name.
    |> assign(:background, [])
    |> assign(:turn_user, nil)
    # Whether a post joined the running turn that its agent has yet to read.
    |> assign(:unread_post, false)
    |> assign(:live_turn_id, nil)
    |> hold(Aqua.stream_new())
    |> draw_answers(Aqua.stream_new())
    |> assign(:token_usage, %{input: 0, output: 0})
    |> assign(:announcement, "")
    # Whether the running turn wrote a reply: its end is announced as one
    # only then.
    |> assign(:turn_replied, false)
    |> assign(:cancel_requested, false)
    |> assign(:going, nil)
  end

  defp apply_live(socket, %{} = live) do
    socket
    |> assign(:running, live.running)
    |> assign(:paused, Map.get(live, :paused, false))
    |> assign(:queued, Map.get(live, :queued, 0))
    |> assign(:background, Map.get(live, :background, []))
    |> assign(:turn_user, live.turn_user)
    |> assign(:live_turn_id, if(live.running, do: live.turn_id))
    |> hold(live.partials)
    |> draw_answers(live.partials)
    |> assign(:token_usage, live.usage)
    |> assign(:assistant, live.agent || socket.assigns.assistant)
  end

  defp apply_live(socket, _), do: socket

  # The athanor's person by name, once at mount, the one way a person is
  # named on the console (`PrismWeb.People.label/2`) — the viewer as "You".
  defp member_labels(%{user_id: user_id} = ctx) when is_binary(user_id),
    do: %{user_id => PrismWeb.People.label(%{user_id: user_id}, ctx)}

  defp member_labels(_ctx), do: %{}

  # ---------------------------------------------------------------------------
  # Models (async, best-effort)
  # ---------------------------------------------------------------------------

  defp load_models(socket) do
    socket = update(socket, :asks, &(&1 + 1))

    case PrismWeb.ModelCatalog.load(socket.assigns.context, socket.assigns.asks) do
      :ok -> socket
      :unavailable -> assign(socket, :models_loaded, true)
    end
  end

  # ============================================================================
  # Events from this pane's own markup
  # ============================================================================

  @impl true
  def handle_event("update_input", %{"message" => value}, socket) do
    {:noreply, assign(socket, :input, value)}
  end

  def handle_event("submit", params, socket) do
    message = String.trim(params["message"] || "")
    has_uploads = socket.assigns.uploads.attachments.entries != []

    cond do
      message == "" and not has_uploads ->
        {:noreply, socket}

      socket.assigns.drafting and unanswered?(socket.assigns.model_ready) ->
        {:noreply, socket}

      socket.assigns.drafting ->
        open_work(socket, message)

      true ->
        case read_attachments(socket) do
          {:ok, files} ->
            send_message(socket, message, files)

          {:error, :attachments_unreadable} ->
            {:noreply,
             put_flash(socket, :error, "Could not read the attachments — try adding them again.")}
        end
    end
  end

  # Whom Aqua runs on, empty for its own crew member: new work's, kept here
  # till its send, or the thread's its form was drawn for, from its next
  # turn (`thread.runs_on`).
  def handle_event("choose_member", %{"thread" => id, "member" => name}, socket)
      when is_binary(name) do
    cond do
      id != shown_id(socket) ->
        {:noreply, socket}

      socket.assigns.drafting ->
        {:noreply, run_on(socket, if(name != "", do: name))}

      true ->
        args = %{"thread" => id, "member" => name}
        socket = run(socket, &PrismWeb.Ops.call_tool(&1, "thread.runs_on", args))
        {:noreply, follow_member(socket)}
    end
  end

  def handle_event("retry_send", _params, %{assigns: %{held_send: %{} = held}} = socket),
    do: deliver(socket, held)

  def handle_event("retry_send", _params, socket), do: {:noreply, socket}

  # The person asks for the model list again after it could not be read.
  def handle_event("read_models", _params, socket) do
    {:noreply,
     socket
     |> assign(:models_loaded, false)
     |> assign(:models_unread, false)
     |> load_models()}
  end

  def handle_event("discard_send", _params, %{assigns: %{held_send: %{} = held}} = socket) do
    {:noreply, socket |> discard_stored(held) |> assign(:held_send, nil) |> mirror(nil)}
  end

  def handle_event("discard_send", _params, socket), do: {:noreply, socket}

  # The held send the browser kept across a reload, offered back by the
  # pane's hook. It is trusted no further than a send over the wire: the
  # shape is checked and the thread must be this member's to read.
  def handle_event("restore_draft", params, socket) do
    case restored(socket, params) do
      {:ok, envelope} -> deliver(socket, envelope)
      :error -> {:noreply, mirror(socket, nil)}
    end
  end

  # The stop answers once everything it ends has ended, seconds for a
  # program, so it runs off the event and to its end: the press is seen at
  # once, and the pane goes on drawing what the thread announces.
  def handle_event(
        "stop",
        _params,
        %{assigns: %{thread: %{id: id}, cancel_requested: false}} = socket
      ) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    stop = fn -> PrismWeb.Ops.call_tool(ctx, "thread.stop", %{"thread" => id}) end

    {:noreply,
     socket
     |> assign(:cancel_requested, true)
     |> start_async(:stop, fn -> {tag, id, PrismWeb.Ops.run_to_end(ctx.instance, stop)} end,
       supervisor: Prism.TaskSupervisor
     )}
  end

  def handle_event("stop", _params, socket), do: {:noreply, socket}

  # The person's word to go on without the session its program did not
  # answer for: nothing is sent, and the thread's next turn starts anew.
  def handle_event(
        "start_afresh",
        _params,
        %{assigns: %{afresh: %{"afresh" => generation}}} = socket
      ) do
    args = %{"thread" => socket.assigns.thread.id, "generation" => generation}

    case PrismWeb.Ops.call_tool(socket.assigns.context, "thread.start_afresh", args) do
      {:ok, _afresh} ->
        {:noreply,
         socket
         |> assign(:afresh, nil)
         |> put_flash(:info, "Your next request will use this thread's posts.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not do that: #{error_message(reason)}")}
    end
  end

  def handle_event("start_afresh", _params, socket), do: {:noreply, socket}

  # The person's answer to a program's question, sent once: what they
  # chose, the form they filled, or Decline. What they typed in a form
  # comes as a typed secret does (`CyfrWeb.TypedSecrets`), opened here for
  # the reply alone.
  def handle_event("answer_question", %{"question" => row_id} = params, socket)
      when is_binary(row_id) do
    case TypedSecrets.open(socket, params, &answer_question(socket, row_id, params, &1)) do
      {:error, {:not_arrived, _field}} ->
        {:noreply, put_flash(socket, :error, TypedSecrets.not_arrived())}

      answered ->
        answered
    end
  end

  # A member's thread takes no line, so it offers no model for the next
  # one: a pick sent from it is dropped.
  def handle_event("select_model", _params, %{assigns: %{thread: %{kind: "crew"}}} = socket),
    do: {:noreply, socket}

  # Chosen for the thread its form was drawn for: one drawn for another, or
  # for none, is dropped as the menu's other acts are.
  def handle_event("select_model", %{"thread" => id, "model" => model}, socket) do
    if id == shown_id(socket),
      do: {:noreply, assign(socket, :model_override, if(model == "", do: nil, else: model))},
      else: {:noreply, socket}
  end

  def handle_event("select_model", _params, socket), do: {:noreply, socket}

  # A crew thread, or its room: the host opens it, as it opens any thread.
  def handle_event("open_thread", %{"id" => id}, socket) do
    tell_host(socket, {:open_thread, id})
    {:noreply, socket}
  end

  # The pane's yes or no on its host's layer: its act comes back as
  # `{:system_layer_ask, event, params}`, naming the thread it was asked of.
  # A crew member's thread archived is never picked up again, which its
  # owner says of it (`thread.archive`); one with work running is refused,
  # never stopped.
  def handle_event("ask_archive", _params, %{assigns: %{thread: %{id: id} = thread}} = socket) do
    case Sanctum.Catalog.describe(socket.assigns.context, "thread.archive", %{"thread" => id}) do
      {:ok, %{sentence: sentence}} ->
        {:noreply,
         ask(socket, %{
           title: "Archive #{thread.agent}'s thread?",
           sentence: sentence,
           label: "Archive",
           event: "archive",
           params: %{"thread" => id}
         })}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not archive it: #{error_message(reason)}")}
    end
  end

  # What a delete takes, and its sentence, are its owner's read of it now
  # (`Sanctum.Catalog.describe/3`): the question names the crew threads that
  # go with it, and the delete takes back exactly the ids the owner bound,
  # refused when they moved.
  def handle_event("ask_delete", %{"thread" => id}, %{assigns: %{thread: %{id: id}}} = socket) do
    case Sanctum.Catalog.describe(socket.assigns.context, "thread.delete", %{"thread" => id}) do
      {:ok, %{sentence: sentence, takes: %{"shown_threads" => threads} = takes}} ->
        {:noreply,
         ask(socket, %{
           title: "Delete this thread#{crew_threads(threads)}?",
           sentence: sentence,
           label: "Delete",
           event: "delete",
           params: Map.put(takes, "thread", id)
         })}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not delete it: #{error_message(reason)}")}
    end
  end

  def handle_event(event, _params, socket) when event in ["ask_archive", "ask_delete"],
    do: {:noreply, socket}

  # Archiving a daily or a workspace thread puts it behind the list's
  # Archived filter and changes nothing else; on a crew thread it retires
  # it. Neither while work runs there: the refusal says to stop it first.
  # The row read again says whether it took.
  def handle_event(
        "archive",
        %{"thread" => id},
        %{assigns: %{thread: %{id: id} = thread}} = socket
      ) do
    socket = run(socket, &PrismWeb.Ops.call_tool(&1, "thread.archive", %{"thread" => id}))
    {:noreply, assign(socket, :thread, thread_of(socket.assigns.context, id) || thread)}
  end

  def handle_event("archive", _params, socket), do: {:noreply, socket}

  # The person's delete of the thread shown, and with a room the crew
  # threads under it (`thread.delete`), of exactly what the menu's
  # question showed: the delete ends the work it named and is refused when
  # what it takes moved. The removal reaches every screen as the person's
  # list announces it, and each host leaves the thread there, this one
  # included. Work it could not confirm stopped is said in the owner's
  # words, and still said on the thread the host turns the pane to next.
  def handle_event(
        "delete",
        %{"thread" => id, "shown_threads" => _, "shown_readers" => _, "shown_working" => _} =
          params,
        %{assigns: %{thread: %{id: id}}} = socket
      ) do
    args = Map.take(params, ["thread", "shown_threads", "shown_readers", "shown_working"])

    case PrismWeb.Ops.call_tool(socket, "thread.delete", args) do
      {:ok, answer} ->
        case field(answer, :not_stopped) do
          [_ | _] = unconfirmed ->
            said = unconfirmed_sentence(unconfirmed)
            {:noreply, socket |> put_flash(:error, said) |> assign(:after_delete, said)}

          _all_stopped ->
            {:noreply, socket}
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not delete it: #{error_message(reason)}")}
    end
  end

  def handle_event("delete", _params, socket), do: {:noreply, socket}

  # Said once: the person's own row keeps that they have read it. A write
  # that fails leaves it to be said again at the next mount.
  # The days before those drawn.
  # Each press reaches `@days` days and `@timeline` rows past what is
  # drawn, so it brings earlier rows whenever a day before holds any; one
  # that brings none says so.
  def handle_event("earlier_days", _params, socket) do
    %{reach: reach, earlier_read: read} = socket.assigns

    socket =
      socket
      |> assign(:reach, %{days: reach.days + @days, rows: read + @timeline})
      |> redraw_rows()

    {:noreply, assign(socket, :nothing_earlier, socket.assigns.earlier_read == read)}
  end

  def handle_event("dismiss_reads_notice", _params, socket) do
    keep_reads_notice_seen(socket.assigns.context)
    {:noreply, assign(socket, :reads_notice?, false)}
  end

  # A line from this thread onto the chat the person chose among those the
  # panel offers (`paste_to`). The press asks, with the line and the chat as
  # their owner reads them (`thread.aloud`'s describe), and the yes pastes.
  # `Aqua.Aloud` decides what may be said, checks the seat and attributes
  # the copy. The paste's id is made from the line chosen, so every yes to
  # it is one paste: a second replays the first, lands nothing more, and
  # the owner's answer says the line was already there.
  def handle_event("ask_paste", %{"id" => msg_id, "thread" => thread, "to" => to}, socket) do
    args = %{
      "thread" => thread,
      "message_ids" => [msg_id],
      "target_thread" => to,
      "client_id" => "pst:" <> msg_id
    }

    case Sanctum.Catalog.describe(socket.assigns.context, "thread.aloud", args) do
      {:ok, %{details: %{"lines" => lines, "chat" => chat}}} ->
        {:noreply,
         ask(socket, %{
           title: "Paste to #{chat}?",
           sentence: Enum.map_join(lines, " ", &pasted_line/1),
           label: "Paste",
           event: "paste",
           params: %{"args" => args, "chat" => chat},
           safe: true
         })}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not paste: #{error_message(reason)}")}
    end
  end

  def handle_event("paste", %{"args" => args, "chat" => chat}, socket) do
    case call_tool(socket.assigns.context, "thread.aloud", args) do
      {:ok, answer} ->
        said = pasted(field(answer, :said_aloud), field(answer, :already_there), chat)
        {:noreply, put_flash(socket, :info, said)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not paste: #{error_message(reason)}")}
    end
  end

  # A share a turn offered opens the person's sharing sheet on the host's
  # layer, preset with the tincture and the chat, or everyone when the
  # offer names no chat, each read again from the row under the person's
  # own actor (`Aqua.offered_share/2`): one gone since opens nothing and
  # says so. Nothing is shared until the person confirms the sheet.
  def handle_event("open_share_sheet", %{"id" => id}, socket) do
    case Aqua.offered_share(socket.assigns.context, id) do
      {:ok, %{tincture: tincture, name: name, audience: audience}} ->
        prompt =
          PrismWeb.SystemLayer.Share.prompt(
            %{tincture: tincture, name: name},
            PrismWeb.SystemLayer.Share.threads(socket),
            audience
          )

        tell_host(socket, {:prompt, self(), prompt})
        {:noreply, socket}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, offer_gone(reason))}
    end
  end

  # A page the assistant pointed at, taken or left.
  def handle_event(taken, %{"to" => to}, socket) when taken in ["dismiss_link", "follow_link"],
    do: {:noreply, put_links(socket, Enum.reject(links_here(socket.assigns), &(&1.to == to)))}

  # The page was pressed, typed, pasted or dropped on, or left for a frame,
  # since this pane's latest send (the pane's hook, once each send): every
  # send before it is forgotten, so no turn answering one takes the person
  # anywhere. It carries nothing, and can only hold a move back.
  def handle_event("touched", _params, socket),
    do: {:noreply, assign(socket, sent: MapSet.new(), going: nil)}

  # An answer being written did not follow what the browser holds of it
  # (`WritingContent`).
  def handle_event("draw_answers", _params, socket),
    do: {:noreply, resend_answers(socket, socket.assigns.dom, socket.private.partials)}

  def handle_event("validate_upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :attachments, ref)}
  end

  # ============================================================================
  # The pane's mailbox: runner broadcasts, the layer's reports
  # ============================================================================

  @impl true
  def handle_info(
        %ThreadEvent{thread_id: id, kind: kind, data: data},
        %{assigns: %{thread: %{id: id}}} = socket
      ) do
    data = if kind in @row_events, do: files_kept(data, socket.assigns.context), else: data

    before = socket.private.partials
    {turn, partials} = streamed({socket.assigns.live_turn_id, before}, kind, data)

    {:noreply,
     socket
     |> assign(:live_turn_id, turn)
     |> hold(partials)
     |> move_answers(socket.assigns.dom, before, partials)
     |> handle_thread_event(kind, data)
     |> seen(landed(kind, data))}
  end

  # A row landed in the day before the one shown: a turn that began there
  # goes on, and the timeline is drawn again with it.
  def handle_info(
        %ThreadEvent{thread_id: id, kind: kind},
        %{assigns: %{day_before: %{id: id}}} = socket
      )
      when kind in @row_events,
      do: {:noreply, redraw_rows(socket)}

  def handle_info(%ThreadEvent{}, socket), do: {:noreply, socket}

  # The thread shown as the person's list announces it, read again: a
  # workspace thread's state and whether work remains in it on every
  # announcement, a daily thread when archived or taken out of the
  # archive by new work.
  def handle_info(
        %ThreadListed{kind: kind, id: id, archived: archived},
        %{assigns: %{thread: %{id: id, archived_at: at} = thread}} = socket
      )
      when kind == :workspace or (kind == :daily and archived != not is_nil(at)) do
    thread = thread_of(socket.assigns.context, id) || thread

    socket =
      socket
      |> assign(:thread, thread)
      |> assign(:stop_ends, stop_ends(socket.assigns.context, thread))
      |> follow_member()

    if kind == :workspace, do: {:noreply, reread_works(socket, [id])}, else: {:noreply, socket}
  end

  # A workspace thread a card names, as the person's list announces it:
  # moved, read again; gone, its cards with it.
  def handle_info(%ThreadListed{kind: :workspace, id: id}, socket),
    do: {:noreply, reread_works(socket, [id])}

  # The crew member's thread shown was deleted and its room stands: the
  # host opens the room, whichever host it is. A room deleted with it is
  # its host's to leave.
  def handle_info(
        %ThreadListed{kind: :removed, id: id},
        %{assigns: %{thread: %{id: id, kind: "crew", parent_id: room}}} = socket
      ) do
    if thread_of(socket.assigns.context, room), do: tell_host(socket, {:open_thread, room})
    {:noreply, socket}
  end

  def handle_info(%ThreadListed{kind: :removed, id: id}, socket) do
    socket = unlink(socket, id)

    cond do
      Map.has_key?(socket.assigns.works, id) -> {:noreply, drop_work(socket, id)}
      # A day of the timeline was deleted: the days that stand are drawn
      # again, and the newest of them is the one followed.
      id in socket.assigns.day_ids -> {:noreply, redraw_rows(socket)}
      true -> {:noreply, socket}
    end
  end

  def handle_info(%ThreadListed{}, socket), do: {:noreply, socket}

  # The host's layer reporting that the sheet this pane opened made its
  # share.
  def handle_info({:system_layer, "share-" <> _digest, :confirmed}, socket),
    do: {:noreply, PrismWeb.SystemLayer.Share.made(socket)}

  # And how a yes or no of the pane's ended: its yes reached the pane as
  # its act's event, so the report says nothing more.
  def handle_info({:system_layer, _id, _outcome}, socket), do: {:noreply, socket}

  # The yes of an ask of the pane's, as it named its act.
  def handle_info({:system_layer_ask, event, params}, socket),
    do: handle_event(event, params, socket)

  # The catalogue, for the focus it was read under.
  def handle_info({:list_models_result, tag, ask, result}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &models_loaded(&1, ask, result))

  # A deadline is its ask's: one of an earlier ask says nothing.
  def handle_info({:task_timeout, :models, ask}, socket) do
    if ask < socket.assigns.asks,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :models_loaded, true)}
  end

  # The host turned this pane to another thread — or to the blank slate.
  # The thread it is already on is left alone: a host that patched its
  # address to the thread this pane just created must not reset the tape.
  # `:new` turns it to new work not yet sent (`draft/1`).
  # The host took the person where a thread's link under this thread led,
  # as a press of it would: the link is taken, as a pressed one is.
  def handle_info({:followed, id}, socket) do
    links = Enum.reject(links_here(socket.assigns), &(linked_thread(&1.to) == id))
    {:noreply, put_links(socket, links)}
  end

  def handle_info({:switch_thread, id}, socket) do
    if id == on(socket) do
      {:noreply, socket}
    else
      # The model chosen was the thread's that is left.
      socket = assign(socket, :model_override, nil)

      case id do
        :new -> {:noreply, draft(socket)}
        id -> {:noreply, open_thread(socket, thread_of(socket.assigns.context, id))}
      end
    end
  end

  # The panel picked another External thread, or none, or the chats a line
  # may be pasted onto changed. A notice about the last room goes with it.
  # Each line's paste is drawn again from the chats `paste_to` names now;
  # the chat a line names is its turn's, whichever room comes.
  def handle_info({:room, room, paste_to}, socket) do
    same? = shared_id(room) == shared_id(socket.assigns.room)
    chats? = paste_to != socket.assigns.paste_to

    socket =
      socket
      |> assign(:room, room)
      |> assign(:paste_to, paste_to)

    socket = if same?, do: socket, else: clear_flash(socket)

    {:noreply, if(chats?, do: redraw_rows(socket), else: socket)}
  end

  # Whether the pane is in sight: its read mark moves only while it is, and
  # to the newest row shown once it is again. A pane its host hid shows its
  # newest row as it is drawn again; one only behind another page stays
  # where the person left it.
  def handle_info({:in_sight, sight}, socket) when sight in [true, false, :behind] do
    back? = sight != false and socket.assigns.in_sight == false
    socket = socket |> assign(:in_sight, sight) |> mark_seen()
    {:noreply, if(back?, do: to_newest(socket), else: socket)}
  end

  # What decides whether Aqua can answer changed: Aqua or its crew
  # (`Cyfr.Bus.AgentsChanged`), Aqua's crew member chosen among them; a
  # vault entry, a key added (`Cyfr.Bus.VaultEntryChanged`); an entry, a
  # brain installed (`Cyfr.Bus.Entries`); or a program row, a program
  # installed or turned on (`Cyfr.Bus.ProgramRows`). It is read again, one
  # read per notice, so the empty thread's "isn't set up yet" goes as soon
  # as it is. While the athanor is still being prepared there is nothing
  # to read yet; the fill's own notice reads it.
  def handle_info(%Cyfr.Bus.AgentsChanged{}, socket),
    do: socket |> redraw_faces() |> readiness_moved()

  def handle_info(%Cyfr.Bus.VaultEntryChanged{}, socket), do: readiness_moved(socket)
  def handle_info(%Cyfr.Bus.Entries{}, socket), do: readiness_moved(socket)
  def handle_info(%Cyfr.Bus.ProgramRows{}, socket), do: readiness_moved(socket)

  # A share made, taken back or moved to others: an offer's card says whether
  # one stands (`share_offer/1`), so where no offer is drawn nothing is read.
  def handle_info(%Cyfr.Bus.ShareChanged{kind: kind}, %{assigns: %{shares: shares}} = socket)
      when kind in [:created, :audience, :revoked] and is_list(shares),
      do: {:noreply, redraw_rows(socket)}

  def handle_info(%Cyfr.Bus.ShareChanged{}, socket), do: {:noreply, socket}

  # The athanor's row changed. When it was the fill completing, the reads
  # skipped at mount are made now and the pane stops saying "preparing".
  def handle_info(%Cyfr.Bus.Notify{kind: :athanor_changed}, socket) do
    ctx = socket.assigns.context

    case Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id) do
      {:ok, athanor} ->
        socket = assign(socket, :athanor, athanor)

        if socket.assigns.preparing? and not preparing?(athanor) do
          roster = Aqua.roster(ctx)

          socket =
            socket
            |> assign(:preparing?, false)
            |> assign(:roster, roster)
            |> read_agents()
            |> load_models()

          # The send held for the fill goes now, once; a refusal holds it
          # again for the person's own retry.
          case socket.assigns.held_send do
            %{} = held -> deliver(socket, held)
            nil -> {:noreply, socket}
          end
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # Only the pane's latest ask decides what it says: an answer of an
  # earlier one changes nothing.
  defp models_loaded(%{assigns: %{asks: asks}} = socket, ask, _result) when ask < asks,
    do: {:noreply, socket}

  defp models_loaded(socket, _ask, {:ok, result}) do
    %{models: models} = PrismWeb.ModelCatalog.parse(result)

    {:noreply,
     socket
     |> assign(:models_by_provider, models)
     |> assign(:models_loaded, true)
     |> assign(:models_unread, false)}
  end

  defp models_loaded(socket, _ask, {:error, _}),
    do: {:noreply, socket |> assign(:models_loaded, true) |> assign(:models_unread, true)}

  # ---------------------------------------------------------------------------
  # Runner events
  # ---------------------------------------------------------------------------

  # A step's text row replaces the answer that streamed for it.
  # A row a turn writes for itself lands as the thread reads it on open:
  # as its steps, never as a post.
  defp handle_thread_event(socket, :message, row) do
    socket
    |> answered_question(row)
    |> hold_card(row)
    |> wear_faces([row])
    |> then(&if(drawn?(row), do: upsert_message(&1, row), else: &1))
    |> assign(:afresh, afresh_of(row, nil))
    |> assign(:unread_post, unread_post?(row, socket.assigns))
    |> assign(:turn_replied, socket.assigns.turn_replied or replied?(row, socket))
  end

  # A request heard again once it is delivered keeps what a reply already
  # left it, and the room reads its crew threads again, the member's now
  # among them.
  defp handle_thread_event(socket, :request, row) do
    replies = get_in(socket.assigns.requests, [row.id, :replies]) || []

    request =
      row |> Map.merge(%{replies: replies, outcome: nil}) |> as_stored(socket.assigns.context)

    socket |> read_children() |> wear_faces([row]) |> put_request(request)
  end

  # A reply answers every request its payload names, as its write did, and
  # is shown beneath the one it replies to when that one is shown.
  defp handle_thread_event(socket, :reply, row) do
    requests = socket.assigns.requests
    answered = Enum.uniq([row.reply_to | List.wrap(Threads.payload(row)["answers"])])

    socket =
      for id <- answered, %{} = request <- [requests[id]], reduce: socket do
        acc -> put_request(acc, answered_by(request, row, acc.assigns.context))
      end

    socket =
      if Map.has_key?(requests, row.reply_to), do: socket, else: upsert_message(socket, row)

    socket |> read_children() |> wear_faces([row])
  end

  # A turn may start for a message queued earlier — the sender's draft of
  # a newer message stays where it is (`send_message/3` clears on send).
  defp handle_thread_event(socket, :turn_starting, user_id) do
    socket = assign(socket, :announcement, "Aqua is thinking.")

    socket
    |> assign(:going, nil)
    |> assign(:turn_replied, false)
    |> assign(:running, true)
    |> assign(:paused, false)
    |> assign(:turn_user, user_id)
    |> assign(:token_usage, %{input: 0, output: 0})
  end

  defp handle_thread_event(socket, :queued, n), do: assign(socket, :queued, n)
  defp handle_thread_event(socket, :background, on), do: assign(socket, :background, on)

  defp handle_thread_event(socket, :turn_started, _turn_id) do
    socket
    |> assign(:running, true)
    |> assign(:paused, false)
  end

  # The turn stopped on a call whose outcome is unknown, its one pause;
  # the sender it waits on stays named.
  defp handle_thread_event(socket, :turn_paused, _data) do
    socket
    |> assign(:announcement, "Aqua stopped: a tool's outcome is unknown.")
    |> assign(:running, false)
    |> assign(:paused, true)
  end

  defp handle_thread_event(socket, :turn_finished, data) do
    socket = go(socket, data)

    said =
      if socket.assigns.turn_replied, do: "Aqua replied.", else: "Aqua stopped without a reply."

    socket = assign(socket, :announcement, said)

    socket
    |> assign(:turn_replied, false)
    |> assign(:unread_post, false)
    |> assign(:running, false)
    |> assign(:paused, false)
    |> assign(:turn_user, nil)
    |> assign(:cancel_requested, false)
  end

  defp handle_thread_event(socket, :usage, usage), do: assign(socket, :token_usage, usage)

  # Client intents are the sender's alone: another member's browser must
  # not navigate because this one asked.
  defp handle_thread_event(socket, :intents, %{intents: intents, user_id: user_id} = data) do
    if user_id == socket.assigns.context.user_id,
      do: socket |> push_intents(intents) |> going(intents, data[:message_id]),
      else: socket
  end

  defp handle_thread_event(socket, :error, text), do: put_flash(socket, :error, text)
  defp handle_thread_event(socket, _kind, _data), do: socket

  @doc """
  The running turn's text as one event of its thread moves it: `{turn,
  partials}`, the turn whose text is held (nil for none) and that text
  (`Aqua.stream_new/0`'s shape). Streamed text and the list of calls belong
  to the running turn alone: an announcement, a delta or a list for any
  other turn, or while none is held, is not kept, nor a list under a fence
  no longer held (`Aqua.Loop.Stream`). A holder that holds no turn, such as
  one whose thread runs on another member, learns the running turn from
  the fence its loop announces. A row a step wrote replaces the text that
  streamed for it. The pane and the panel's floating lines
  (`PrismWeb.AquaPanelLive`) both hold the text by it.
  """
  @spec streamed({String.t() | nil, term()}, atom(), term()) :: {String.t() | nil, term()}
  def streamed({turn, partials}, :message, row), do: {turn, Aqua.stream_landed(partials, row)}
  def streamed({turn, _partials}, :turn_starting, _user_id), do: {turn, Aqua.stream_new()}
  def streamed({_turn, partials}, :turn_started, turn_id), do: {turn_id, partials}

  def streamed({_turn, _partials}, kind, _data) when kind in [:turn_paused, :turn_finished],
    do: {nil, Aqua.stream_new()}

  def streamed({nil, _partials}, :turn_fence, %{turn_id: turn_id, fence: fence}),
    do: {turn_id, Aqua.stream_advance(Aqua.stream_new(), fence)}

  def streamed({turn, partials}, :turn_fence, %{turn_id: turn, fence: fence}),
    do: {turn, Aqua.stream_advance(partials, fence)}

  def streamed({turn, partials}, :delta_abandoned, %{turn_id: turn} = marker),
    do: {turn, Aqua.stream_abandoned(partials, marker)}

  def streamed({turn, partials}, :delta, %{turn_id: turn} = delta),
    do: {turn, Aqua.stream_add(partials, delta)}

  def streamed({turn, partials}, :tool_activity, %{turn_id: turn} = update),
    do: {turn, Aqua.stream_put_activity(partials, update)}

  def streamed(held, _kind, _data), do: held

  # The running turn's text and calls as the pane holds them. The text is
  # private to the process, since every change of an assign draws the page
  # again: a piece of an answer is sent alone (`move_answers/4`).
  defp hold(socket, partials) do
    socket
    |> put_private(:partials, partials)
    |> assign(
      writing?: Aqua.stream_texts(partials) != [],
      calls: running_calls(partials)
    )
  end

  @doc """
  Draw every answer `partials` holds whole, in place of those drawn, in
  the stream `:answers` that `writing/1` shows, as a page joins or turns to
  the thread. The pane and the panel's floating lines
  (`PrismWeb.AquaPanelLive`) both draw by it.
  """
  @spec draw_answers(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def draw_answers(socket, partials),
    do: stream(socket, :answers, Aqua.stream_texts(partials), reset: true)

  @doc """
  Send every answer drawn under `dom` its whole text, as `partials` holds
  it, as a piece that begins at 0: when the browser asks (`draw_answers`)
  because a piece did not follow what it holds.
  """
  @spec resend_answers(Phoenix.LiveView.Socket.t(), String.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def resend_answers(socket, dom, partials),
    do: Enum.reduce(Aqua.stream_texts(partials), socket, &push_written(&2, dom, &1, 0))

  @doc """
  Move the answers drawn under `dom` as an event moved the text held from
  `before` to `partials` (`streamed/3`): one that began is drawn with its
  text, one that ended goes, and one that grew is sent what it grew by and
  nothing else, as `aqua:written`, `%{id:, at:, size:, text:}`: the element,
  the bytes it holds before `text` and after it.
  """
  @spec move_answers(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          map(),
          map()
        ) :: Phoenix.LiveView.Socket.t()
  def move_answers(socket, dom, before, partials) do
    drawn = Map.new(Aqua.stream_texts(before), &{&1.step_id, &1})
    texts = Aqua.stream_texts(partials)
    ended = Map.drop(drawn, Enum.map(texts, & &1.step_id))
    socket = Enum.reduce(Map.values(ended), socket, &stream_delete(&2, :answers, &1))

    Enum.reduce(texts, socket, fn %{step_id: step_id, text: text} = answer, socket ->
      size = byte_size(text)

      case drawn do
        %{^step_id => %{text: held}} when byte_size(held) == size ->
          socket

        %{^step_id => %{text: held}} ->
          push_written(socket, dom, answer, byte_size(held))

        _new ->
          stream_insert(socket, :answers, answer)
      end
    end)
  end

  defp push_written(socket, dom, %{text: text} = answer, at) do
    size = byte_size(text)

    push_event(socket, "aqua:written", %{
      id: written_id(dom, answer),
      at: at,
      size: size,
      text: binary_part(text, at, size - at)
    })
  end

  @doc "The id of an answer's row in the stream `:answers` drawn under `dom`."
  @spec answer_id(String.t(), %{step_id: String.t()}) :: String.t()
  def answer_id(dom, answer), do: dom <> "-answer-" <> answer.step_id

  defp written_id(dom, answer), do: dom <> "-streaming-" <> answer.step_id

  # The row an event landed on the tape, by its sequence.
  defp landed(kind, %{seq: seq}) when kind in @row_events, do: seq
  defp landed(_kind, _data), do: nil

  # A text row an agent wrote while a turn runs is the turn's reply.
  defp replied?(%{kind: "text", author: @agent_author}, %{assigns: %{running: true}}), do: true
  defp replied?(_row, _socket), do: false

  # A post that joins the running turn is read once the answer being written
  # is done, so it waits until the turn writes its next row.
  defp unread_post?(%{turn_id: turn} = row, %{live_turn_id: turn}) when is_binary(turn),
    do: role_of(row) == "user"

  defp unread_post?(_row, %{unread_post: waits}), do: waits

  # What the thread's last line offers its person of a session its program
  # did not answer for (`Aqua.Tape.end_line/2`), or nil: any later line takes the offer with
  # it, and so does a thread read since at another generation.
  defp afresh_of(%{kind: "system"} = row, thread) do
    case Threads.payload(row) do
      %{"afresh" => generation} = offer
      when thread == nil or thread.brain_generation == generation ->
        offer

      _no_offer ->
        nil
    end
  end

  defp afresh_of(_row, _thread), do: nil

  # What its person may do about it, said beside the button: first that a
  # post a new session is given again may have been worked on.
  defp afresh_words(thread, offer) do
    worked =
      if offer["taken"], do: "The earlier message may already have been worked on. ", else: ""

    retry =
      if crew?(thread), do: "Ask #{thread.agent} again to retry", else: "Send a message to retry"

    worked <> retry <> ", or start a new session with this thread's posts."
  end

  # The stream owns membership and ordering (stream_insert replaces an
  # existing dom id in place); only whether the thread holds a row, which
  # the empty state reads, is kept as an assign.
  defp upsert_message(socket, row) do
    [row] = with_beside([row], socket.assigns.context)

    # A day's first row comes under its divider, before it.
    first? = match?(%{kind: "daily"}, socket.assigns.thread) and not socket.assigns.day_drawn

    if(first?, do: stream_insert(socket, :messages, divider(socket.assigns.thread)), else: socket)
    |> update(:titles, &card_titles(&1, socket.assigns.context, row))
    |> update(:shares, &(standing_shares([row], socket.assigns.context) || &1))
    |> stream_insert(:messages, row)
    |> assign(:any_messages, true)
    |> assign(:day_drawn, true)
  end

  # Each line with the chat its turn's question was asked beside
  # (`Aqua.asked_beside/2`, read from the turn the store holds), where its
  # Paste goes first, or nil for a turn asked beside none.
  defp with_beside(rows, ctx) do
    ids = for %{kind: "text", turn_id: id} <- rows, is_binary(id), do: id
    beside = Aqua.asked_beside(ctx, ids)
    Enum.map(rows, &Map.put(&1, :beside, Map.get(beside, Map.get(&1, :turn_id))))
  end

  defp put_request(socket, request) do
    socket
    |> assign(:requests, Map.put(socket.assigns.requests, request.id, request))
    |> upsert_message(request)
  end

  # A request a reply names reads as the store holds its resolution: the
  # outcome of the reply the store names as its resolver, whichever reply
  # was announced; a reply to it stands beneath it.
  defp answered_by(request, reply, ctx) do
    request = as_stored(request, ctx)

    if request.id == reply.reply_to,
      do: %{request | replies: Enum.reject(request.replies, &(&1.id == reply.id)) ++ [reply]},
      else: request
  end

  # ---------------------------------------------------------------------------
  # Sending
  # ---------------------------------------------------------------------------

  # The id of the thread shown as a form carries it, empty for none.
  defp shown_id(%{assigns: %{thread: %{id: id}}}), do: id
  defp shown_id(_socket), do: ""

  # The message id is minted here so the attachment bytes can be written
  # under it — by this member's session, through `thread.attach` — before
  # the runner sees the message; the runner then only records the refs.
  defp send_message(socket, message, files) do
    ctx = socket.assigns.context
    message_id = Prima.UUID7.generate_id("msg")

    with {:ok, thread_id} <- destination(socket, files),
         {:ok, refs} <- attach(ctx, thread_id, message_id, files) do
      envelope = %{
        thread_id: thread_id,
        client_id: Prima.UUID7.generate_id("snd"),
        message_id: message_id,
        text: message,
        attachments: refs,
        model: socket.assigns.model_override,
        room: asked_beside(socket.assigns.room),
        time_zone: socket.assigns.time_zone
      }

      case offer(socket, envelope) do
        {:refused, socket} -> {:noreply, socket}
        {_taken, socket} -> {:noreply, socket |> drop_files() |> watching(message_id)}
      end
    else
      {:error, reason} -> {:noreply, refuse(socket, reason)}
    end
  end

  # New work sent: a workspace thread of its own, opened on the person's
  # own road (`workspace.open` naming no daily thread and no post), with
  # their words as its opening and its first line as its title until Aqua
  # names it like their others; no tag, since they named none. Nothing is
  # written on any daily thread. The pane then stands in it, and its host
  # shows it. Refused, the words stay in the box and the page says why.
  defp open_work(socket, message) do
    ctx = socket.assigns.context

    with {:ok, %{workspace: id}} <-
           PrismWeb.Ops.call_tool(
             ctx,
             "workspace.open",
             Map.reject(
               %{
                 "ask" => message,
                 "member" => socket.assigns.member,
                 "time_zone" => socket.assigns.time_zone
               },
               fn {_k, v} -> is_nil(v) end
             )
           ) do
      tell_host(socket, {:open_thread, id})

      {:noreply,
       socket
       |> push_event("aqua:sent", %{thread: "new"})
       |> open_thread(thread_of(ctx, id))}
    else
      {:error, reason} -> {:noreply, refuse_work(socket, reason)}
    end
  end

  # Why new work did not open, in a sentence the person reads. The ask is
  # bounded twice: by the gate in characters, before the provider runs,
  # and by the provider in bytes, which letters of more than one byte
  # reach first. Either is too long for new work; any other refusal is a
  # send's.
  defp refuse_work(socket, %Prima.Refusal{reason: {:invalid_argument, "Field 'ask' " <> _}}),
    do: too_long(socket)

  defp refuse_work(socket, :message_too_long), do: too_long(socket)

  defp refuse_work(socket, reason), do: refuse(socket, reason)

  defp too_long(socket),
    do: put_flash(socket, :error, "That is too long for new work: up to 32 KiB of text.")

  # Whether the assistant cannot answer, which the page says in place of
  # the box's invitation: new work then opens nothing, since its thread
  # could only fail.
  defp unanswered?(model_ready),
    do:
      model_ready in [:no_model, :no_key] or match?({:unseated, _}, model_ready) or
        match?({:program, _, _}, model_ready)

  # The box's draft key (`AquaChat`): its thread's, or new work's own, so
  # words typed there wait for the person's return until they are sent.
  defp draft_key(true, _thread), do: "new"
  defp draft_key(false, thread), do: thread && thread.id

  # One send, identified once: the envelope carries the message id, the
  # `client_id` and every argument, so a retry — the person's, the pane's
  # own when the fill completes, or one after a reload — offers the same
  # send and is accepted once. The athanor being prepared holds the send
  # with its attachments in place; any other refusal is final, and the
  # files this session stored under the message id are discarded
  # (`discard_stored/2`), since a refused send would otherwise leave blobs
  # that belong to no row.
  defp deliver(socket, envelope), do: {:noreply, socket |> offer(envelope) |> elem(1)}

  # What came of it: `:sent`, `:held` or `:refused`. The files in the box go
  # with the words only as the box's own send is taken (`send_message/3`).
  defp offer(socket, envelope) do
    ctx = socket.assigns.context

    case PrismWeb.Ops.call_tool(ctx, "thread.send", send_args(envelope)) do
      {:ok, answer} ->
        {:sent,
         socket
         |> assign(:held_send, nil)
         |> assign(:input, "")
         |> mirror(nil)
         |> to_newest()
         |> joined(answer[:thread])}

      {:error, :not_provisioned} ->
        {:held,
         socket
         |> assign(:held_send, envelope)
         |> assign(:input, "")
         |> mirror(envelope)}

      {:error, reason} ->
        {:refused,
         socket
         |> discard_stored(envelope)
         |> assign(:held_send, nil)
         |> mirror(nil)
         |> refuse(reason)}
    end
  end

  # Where a send goes: a crew member's or a workspace thread by its id. A
  # send from a daily thread, or from a pane on no thread, names none and
  # joins today's daily thread; its files are written under today's, the
  # thread the message joins, so one with files asks for it first.
  defp destination(%{assigns: %{thread: %{kind: kind, id: id}}}, _files) when kind != "daily",
    do: {:ok, id}

  defp destination(_socket, []), do: {:ok, nil}

  defp destination(socket, _files) do
    with {:ok, %{id: id}} <- PrismWeb.Ops.call_tool(socket, "thread.today", %{}), do: {:ok, id}
  end

  # The message's files go through the gate (`thread.attach`) under the
  # message id minted for this send, before the send names them.
  defp attach(_ctx, _thread_id, _message_id, []), do: {:ok, []}

  defp attach(ctx, thread_id, message_id, files) do
    args = %{
      "thread" => thread_id,
      "message_id" => message_id,
      "files" =>
        for file <- files do
          %{
            "filename" => file["filename"],
            "media_type" => file["media_type"] || Prima.MediaType.binary(),
            "data" => Base.encode64(file["bytes"] || "")
          }
        end
    }

    with {:ok, %{attachments: refs}} <- PrismWeb.Ops.call_tool(ctx, "thread.attach", args) do
      {:ok, refs}
    end
  end

  # The files a refused or given-up send leaves go through the gate
  # (`thread.discard`), which removes only what this person's own session
  # stored under the message and nothing of a sent one, whatever the
  # envelope (which a reload hands back from the browser) names. A send
  # with no files has nothing to discard.
  defp discard_stored(socket, %{attachments: []}), do: socket

  defp discard_stored(socket, envelope) do
    _ =
      PrismWeb.Ops.call_tool(socket.assigns.context, "thread.discard", %{
        "thread" => envelope.thread_id,
        "message_id" => envelope.message_id
      })

    socket
  end

  defp send_args(envelope) do
    %{
      "thread" => envelope.thread_id,
      "message" => envelope.text,
      "id" => envelope.message_id,
      "client_id" => envelope.client_id,
      "attachments" => envelope.attachments,
      "model" => envelope.model,
      "room" => envelope.room,
      "time_zone" => envelope.time_zone
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # The thread a send joined: today's daily thread, when the pane showed
  # another day or none, is shown now, here and by the host, and the draft
  # it was sent from goes (`aqua:sent`, the box's hook).
  defp joined(%{assigns: %{thread: %{id: id}}} = socket, id), do: socket

  defp joined(%{assigns: %{thread: from}} = socket, id) when is_binary(id) do
    tell_host(socket, {:open_thread, id})

    socket
    |> push_event("aqua:sent", %{thread: from && from.id})
    |> open_thread(thread_of(socket.assigns.context, id))
  end

  defp joined(socket, _none), do: socket

  # What the browser keeps of a held send, so a reload offers it back
  # (`restore_draft`) under the same identity; nil clears it.
  defp mirror(socket, envelope) do
    push_event(socket, "aqua:held_send", %{
      pane: pane_id(socket),
      envelope: envelope && Map.new(envelope, fn {k, v} -> {Atom.to_string(k), v} end)
    })
  end

  # A send that names no thread joins today's and carries no files.
  defp restored(
         socket,
         %{"client_id" => client_id, "message_id" => message_id, "text" => text} = params
       )
       when is_binary(client_id) and is_binary(message_id) and is_binary(text) do
    thread_id = params["thread_id"]
    attachments = params["attachments"] || []
    room = params["room"]

    with true <- is_list(attachments) and Enum.all?(attachments, &is_map/1),
         true <- is_nil(room) or is_map(room),
         true <- (is_nil(thread_id) and attachments == []) or readable?(socket, thread_id) do
      {:ok,
       %{
         thread_id: thread_id,
         client_id: client_id,
         message_id: message_id,
         text: text,
         attachments: attachments,
         model: text_or_nil(params["model"]),
         room: room,
         time_zone: text_or_nil(params["time_zone"])
       }}
    else
      _ -> :error
    end
  end

  defp restored(_socket, _params), do: :error

  defp text_or_nil(text), do: if(is_binary(text), do: text)

  defp readable?(socket, thread_id) when is_binary(thread_id),
    do: match?({:ok, _}, Threads.get(Sanctum.Context.actor(socket.assigns.context), thread_id))

  defp readable?(_socket, _thread_id), do: false

  defp refuse(socket, reason) do
    case reason do
      :busy ->
        put_flash(socket, :error, "Too many turns are already waiting — let one finish first.")

      :held_elsewhere ->
        put_flash(socket, :error, "Another server is running this thread — try again shortly.")

      :not_member ->
        put_flash(socket, :error, "This athanor is not yours.")

      :archived ->
        put_flash(socket, :error, "This athanor has been archived.")

      :thread_retired ->
        put_flash(socket, :error, "This crew member's thread is retired.")

      :not_addressable ->
        put_flash(
          socket,
          :error,
          "A crew member's thread can be read, not written in — ask Aqua in your own thread."
        )

      :storage_full ->
        put_flash(socket, :error, "This athanor's storage is full.")

      :storage_unverifiable ->
        put_flash(socket, :error, "Storage usage can't be verified right now — try again.")

      :message_too_long ->
        put_flash(socket, :error, "That message is too long — up to 32 KiB of text per line.")

      :context_too_long ->
        put_flash(
          socket,
          :error,
          "What the thread beside this shows is too long to read into one message — untick reading it and send again."
        )

      :too_many_attachments ->
        put_flash(socket, :error, "Too many attachments for one message.")

      :attachment_too_large ->
        put_flash(socket, :error, "An attachment is too large.")

      :storage_error ->
        put_flash(socket, :error, "Storing the attachments failed — nothing was sent.")

      other ->
        put_flash(socket, :error, "Could not send: #{error_message(other)}")
    end
  end

  # The shared thread beside this pane, which a send carries as the chat
  # its question is asked beside, or none.
  defp asked_beside(%{"shared_thread_id" => id} = room) when is_binary(id),
    do: Map.take(room, ["shared_thread_id", "title"])

  defp asked_beside(_room), do: nil

  # The shared thread a room names, or none.
  defp shared_id(%{"shared_thread_id" => id}), do: id
  defp shared_id(_none), do: nil

  # How a shared thread is named to the person: its title.
  defp label(%{"title" => title}) when is_binary(title), do: title
  defp label(_room), do: ""

  # A thread verb for the current member, through the tool surface.
  defp run(socket, fun) do
    case fun.(socket.assigns.context) do
      {:ok, _} -> socket
      {:error, reason} -> put_flash(socket, :error, "Could not do that: #{error_message(reason)}")
    end
  end

  defp drop_files(socket), do: PrismWeb.Uploads.drop(socket, :attachments)

  # The files waiting in the box, read and left there: a refused send keeps
  # them, as it keeps the words.
  defp read_attachments(socket) do
    files =
      consume_uploaded_entries(socket, :attachments, fn %{path: path}, entry ->
        # arca:bypass-ok=D — Plug-managed upload tmp file.
        {:postpone,
         %{
           "filename" => entry.client_name,
           "media_type" => entry.client_type,
           # arca:bypass-ok=D — Plug-managed upload tmp file.
           "bytes" => File.read!(path)
         }}
      end)

    {:ok, files}
  rescue
    e ->
      Logger.warning(
        "[ThreadPane] reading uploads failed: #{Prima.LogFilter.exception_message(e)}"
      )

      {:error, :attachments_unreadable}
  end

  defp offer_gone({:not_found, "Tincture", _reference}),
    do: "That tincture is no longer one of yours, so no sheet opened."

  defp offer_gone({:not_found, "Thread", _id}),
    do: "You are no longer in that chat, so no sheet opened."

  defp offer_gone({:not_found, "Offer", _id}), do: "That offer is gone, so no sheet opened."
  defp offer_gone(reason), do: "Could not open the sheet: #{error_message(reason)}"

  # A yes or no of the pane's, asked on its host's layer.
  defp ask(socket, ask) do
    {:ok, prompt} = PrismWeb.SystemLayer.Prompt.ask(ask, self())
    tell_host(socket, {:prompt, self(), prompt})
    socket
  end

  # A pane mounted on its own (a test's isolated mount) has no host to tell.
  defp tell_host(%{parent_pid: pid} = socket, message) when is_pid(pid),
    do: send(pid, {:pane, socket.id, message})

  defp tell_host(_socket, _message), do: :ok

  # Whether this athanor's Aqua can answer at all: a soul, and a model
  # with a key behind it. A fresh furnace has neither, and the pane's empty
  # state is where someone finds that out. A soul on a program the
  # athanor has no row of, or whose row is
  # disabled or no brain's, says which, as a turn on it is refused
  # (`Prima.Refusal`), naming whose brain it is: the crew member Aqua runs
  # on, whose card installs or opens it. Aqua whose crew member does not
  # stand, or that names none, says so in the sentence its card says and
  # its turn is refused with (`aqua.list`'s `member_refusal`), never as
  # a model to connect. A soul whose file the list refuses, one that
  # still names a brain of its own among them, says the sentence the
  # list refuses it with, which the Aqua page says too.
  # An agents list that could not be read is not a room with no model.
  # `member` is the crew member the thread, or new work, runs on in place of
  # Aqua's: whether it can answer is then that member's to say, in the
  # sentence a turn there is refused with. New work has no menu yet: its
  # own line says it (`render/1`).
  defp model_ready(_ctx, :unread, _member), do: :agents_unavailable
  defp model_ready(_ctx, _agents, :unread), do: :agents_unavailable
  defp model_ready(_ctx, {:refused, sentence}, _member), do: {:unseated, sentence}

  defp model_ready(ctx, %{soul: soul}, nil) do
    case Enum.find_value(soul, & &1["member_refusal"]) do
      sentence when is_binary(sentence) -> {:unseated, sentence}
      nil -> model_status_ready(ctx, soul)
    end
  end

  defp model_ready(ctx, %{crew: crew}, name) do
    member = named(crew, name)

    case member_state(ctx, member) do
      :ready ->
        :ready

      :unavailable ->
        :model_unavailable

      state ->
        {:unseated, Prima.Refusal.message({:thread_runs_on, member["title"], state})}
    end
  end

  defp member_state(_ctx, %{"disabled" => true}), do: :disabled

  defp member_state(ctx, %{"disabled" => false, "name" => name} = member),
    do: Aqua.unready(Aqua.model_status(ctx, [member])[name])

  defp member_state(_ctx, _not_in_the_crew), do: :missing

  # Aqua and its crew read again, and what they decide of the pane.
  defp read_agents(socket) do
    socket
    |> assign(:agents, agents(socket.assigns.context))
    |> run_on(socket.assigns.member)
    |> offer_choice()
  end

  # The crew's member of that name; one gone from it is its name alone.
  defp named(crew, name),
    do: Enum.find(crew, %{"name" => name, "title" => name}, &(&1["name"] == name))

  # The pane on the crew member `member`, nil for Aqua's own. A model chosen
  # for one member's sends is let go with it: another runs its own.
  defp run_on(%{assigns: %{member: from}} = socket, member) when member != from,
    do: socket |> assign(member: member, model_override: nil) |> run_on(member)

  defp run_on(%{assigns: %{agents: agents, context: ctx}} = socket, member) do
    if connected?(socket),
      do: assign(socket, member: member, model_ready: model_ready(ctx, agents, member)),
      else: assign(socket, :member, member)
  end

  # The thread shown, on the crew member it names now.
  defp follow_member(%{assigns: %{context: ctx, thread: thread}} = socket),
    do: socket |> run_on(member_of(ctx, thread)) |> offer_choice()

  defp member_of(ctx, %{kind: "workspace", id: id}) do
    case Aqua.thread_member(ctx, id) do
      {:ok, member} -> member
      {:error, _unread} -> :unread
    end
  end

  defp member_of(_ctx, _thread), do: nil

  # The crew members new work and a workspace thread may run on: those that
  # can take work now and whose program did not say it is signed out. A
  # daily thread runs on Aqua's own.
  defp offer_choice(%{assigns: %{agents: %{crew: crew}} = assigns} = socket) do
    offers? = assigns.drafting or match?(%{kind: "workspace"}, assigns.thread)
    ctx = assigns.context

    ready? =
      &(offers? and member_state(ctx, &1) == :ready and
          not Aqua.signed_out?(Aqua.known_program(ctx, &1)))

    assign(socket, :choice, Enum.filter(crew, ready?))
  end

  defp offer_choice(socket), do: assign(socket, :choice, [])

  # The crew member Aqua runs on where nothing else is chosen.
  defp default_member(%{soul: [%{"member" => name} | _], crew: crew}) when is_binary(name),
    do: Enum.find(crew, &(&1["name"] == name))

  defp default_member(_agents), do: nil

  # Whom the thread's Aqua runs on, for its menu; nil where nobody is known.
  defp runs_on(agents, nil) do
    with %{"title" => title} <- default_member(agents), do: title <> " (default)"
  end

  defp runs_on(%{crew: crew}, name), do: named(crew, name)["title"]

  defp runs_on(_unread, name), do: name

  defp model_status_ready(ctx, agents) do
    case Aqua.model_status(ctx, agents) do
      empty when map_size(empty) == 0 ->
        :no_model

      statuses ->
        case unready_model(Map.values(statuses)) do
          {:program, state} -> {:program, state, Enum.find_value(agents, & &1["member_title"])}
          ready -> ready
        end
    end
  end

  # The athanor's soul with its model, read through the `aqua` tool's list
  # with detail, as the Aqua page's agents panel reads it: the roster names
  # who can be addressed and carries no model, so a model's status read
  # from it would always be none. Each is put in the roster's string-keyed projection, its
  # brain or the name of its program, which `Aqua.model_status/2`
  # reads, the soul with its member and the sentence the list says while
  # that member does not stand. The crew's members that are disabled are
  # with it, since a thread may run on one. A list that refuses the soul's file is `{:refused, sentence}`,
  # in the sentence that says what to change; one that cannot be read is
  # `:unread`, never no agents.
  defp agents(ctx) do
    soul = Aqua.agent_soul_type()

    crew = Aqua.agent_crew_type()
    asked = %{"detail" => true, "include_disabled" => true}

    case PrismWeb.Ops.call_tool(ctx, "aqua.list", asked) do
      {:ok, %{guides: guides}} when is_list(guides) ->
        agents =
          for %{type: type} = guide when type in [soul, crew] <- guides do
            %{
              "name" => guide.name,
              "title" => guide.title,
              "type" => type,
              "disabled" => guide[:disabled] == true,
              "brain_ref" => guide[:brain_ref],
              "model" => guide[:model],
              "program" => guide[:program],
              "member" => guide[:member],
              "member_refusal" => guide[:member_refusal],
              "member_title" =>
                Enum.find_value(guides, &(&1.name == guide[:member] && &1[:title]))
            }
          end

        {souls, members} = Enum.split_with(agents, &(&1["type"] == soul))
        %{soul: Enum.reject(souls, & &1["disabled"]), crew: members}

      {:error, {:conflict, sentence}} when is_binary(sentence) ->
        {:refused, sentence}

      _unread ->
        :unread
    end
  end

  defp unready_model(statuses) do
    cond do
      Enum.any?(statuses, &match?({:ready, _}, &1)) -> :ready
      Enum.any?(statuses, &match?({:model_unavailable, _}, &1)) -> :model_unavailable
      Enum.any?(statuses, &match?({:needs_model, _}, &1)) -> :no_model
      program = Enum.find_value(statuses, &program_state/1) -> program
      true -> :no_key
    end
  end

  defp program_state({state, _program})
       when state in [:program_missing, :program_disabled, :program_unfit],
       do: {:program, state}

  defp program_state(_status), do: nil

  # What to call the athanor: the person's own is "your Aqua" — the one
  # their row names as theirs.
  defp athanor_label(%{} = athanor, ctx) do
    if PrismWeb.Athanors.own?(athanor, ctx),
      do: "your Aqua",
      else: PrismWeb.Athanors.label(athanor, ctx)
  end

  defp athanor_label(_none, _ctx), do: "this athanor"

  # What a message would address, and what to call it: the soul or crew member
  # the thread is on, or the roster's first — the athanor's soul — before
  # any turn has run.
  defp assistant_handle(%{"name" => name} = o, _athanor) when is_binary(name) and name != "",
    do: {name, agent_title(o)}

  # No roster entry at all: teach nothing rather than a handle that does
  # not resolve — the "no assistant" note in the header is the honest
  # sentence.
  defp assistant_handle(_, _athanor), do: nil

  defp current_assistant(nil, roster), do: List.first(roster)
  defp current_assistant(%{} = assistant, _roster), do: assistant

  defp assistant_label(%{"name" => name} = o) when is_binary(name), do: agent_title(o)
  defp assistant_label(%{} = o), do: o["title"]
  defp assistant_label(_), do: "your Aqua"

  # An agent by its title; a title that only repeats its name (the
  # runner's live state carries the name in both) reads as the name does
  # to a person, the soul as Aqua (`agent_name/1`).
  defp agent_title(%{"name" => name, "title" => title}) when is_binary(title) and title != name,
    do: title

  defp agent_title(%{"name" => name}), do: agent_name(name)

  # Every message addresses the agent, so the box's words name it: its
  # placeholder and its label, short enough for the box's one line at a
  # phone's width; a longer name is cut there (`placeholder:truncate`).
  # Its keys are said on the send control's title and label.
  # What the box says before a word is in it: new work asks what is to be
  # done; a thread asks its assistant.
  defp box_words(true, _assistant, _roster, _athanor), do: "What do you want done?"

  defp box_words(false, assistant, roster, athanor),
    do: composer_placeholder(assistant_handle(current_assistant(assistant, roster), athanor))

  defp composer_placeholder({_handle, label}), do: "Ask #{label}…"
  defp composer_placeholder(nil), do: "Say something…"

  @doc """
  The route a second device reads an attachment's bytes from: the stored
  file `filename` of message `message_id`, in the athanor `athanor_route`
  names.
  """
  @spec attachment_path(String.t() | nil, String.t(), String.t()) :: String.t()
  def attachment_path(athanor_route, message_id, filename) do
    PrismWeb.Focus.path(
      athanor_route,
      "/attachments/#{URI.encode(message_id, &URI.char_unreserved?/1)}/#{URI.encode(filename, &URI.char_unreserved?/1)}"
    )
  end

  # A send this pane made: its message is one of the pane's, and the page
  # is watched for a touch (`aqua:watch`, the pane's hook).
  defp watching(socket, message_id) do
    socket
    |> update(:sent, &MapSet.put(&1, message_id))
    |> push_event("aqua:watch", %{pane: pane_id(socket)})
  end

  # The thread a turn of this pane's own send linked on a daily thread, as
  # offered under it: the last one stands to be taken to.
  defp going(%{assigns: %{thread: %{kind: "daily"}, sent: sent}} = socket, intents, message_id)
       when is_binary(message_id) do
    offered = MapSet.new(links_here(socket.assigns), & &1.to)
    route = socket.assigns.athanor_route

    target =
      for %{thread: id, to: to} when is_binary(id) <- intents,
          MapSet.member?(offered, PrismWeb.Nav.href(to, route)),
          do: id

    if MapSet.member?(sent, message_id) and target != [],
      do: assign(socket, :going, List.last(target)),
      else: socket
  end

  defp going(socket, _intents, _message_id), do: socket

  # The turn ended completed, and the page was not touched since the send
  # it answers (a touch forgets every send before it): the thread it linked
  # is asked of the host, which takes the person there by the link's own
  # road; any other end takes no one anywhere.
  defp go(%{assigns: %{going: id}} = socket, %{status: "completed"}) when is_binary(id) do
    tell_host(socket, {:switch, id})
    assign(socket, :going, nil)
  end

  defp go(socket, _end), do: assign(socket, :going, nil)

  # Navigate intents are page paths (`/activities`); the athanor this pane
  # is on is added here, so the assistant never addresses another athanor's
  # pages. A navigate never moves the page the person is reading: it is
  # offered as a link line, theirs to take or leave. Every other intent is
  # pushed, naming this pane: the client acts only on `%{pane: <its
  # section id>}`.
  defp push_intents(socket, []), do: socket

  defp push_intents(socket, intents) do
    route = socket.assigns.athanor_route

    {navigates, rest} =
      intents
      |> Enum.filter(&shown?(&1, socket.assigns.context.platform_admin))
      |> Enum.map(fn
        %{kind: "navigate", to: to} = intent -> %{intent | to: PrismWeb.Nav.href(to, route)}
        intent -> intent
      end)
      |> Enum.filter(&served?/1)
      |> Enum.split_with(&(&1.kind == "navigate"))

    offered =
      for %{to: to} <- navigates, {:ok, opens} <- [opens(to, socket.assigns.context, route)] do
        %{to: to, opens: opens}
      end

    links = (Enum.reverse(offered) ++ links_here(socket.assigns)) |> Enum.uniq_by(& &1.to)
    socket = put_links(socket, Enum.take(links, @max_links))

    if rest == [],
      do: socket,
      else: push_event(socket, "aqua:intents", %{pane: pane_id(socket), intents: rest})
  end

  # A thread's links offered under any thread, as `links` holds them,
  # with those to a thread `found` no longer finds taken out.
  defp leading(links, found) do
    Map.new(links, fn {thread_id, pages} ->
      {thread_id,
       Enum.reject(pages, fn %{to: to} ->
         case linked_thread(to) do
           nil -> false
           id -> is_nil(found.(id))
         end
       end)}
    end)
  end

  # A deleted thread's links taken out from under every thread.
  defp unlink(socket, id) do
    links = leading(socket.assigns.links, &if(&1 == id, do: nil, else: :kept))

    if links == socket.assigns.links do
      socket
    else
      socket = assign(socket, :links, links)
      tell_host(socket, {:links, links})
      socket
    end
  end

  # The thread a link's address opens (`ui.thread.show`'s), or nil.
  defp linked_thread(to) do
    with %URI{query: query} when is_binary(query) <- URI.parse(to),
         %{"shell" => "threads", "ref" => id} <- URI.decode_query(query) do
      id
    else
      _other -> nil
    end
  end

  # The pages pointed at under the thread shown.
  defp links_here(%{links: links, thread: thread}),
    do: Map.get(links, thread && thread.id, [])

  defp put_links(%{assigns: %{thread: thread}} = socket, pages) do
    socket = update(socket, :links, &Map.put(&1, thread && thread.id, pages))
    tell_host(socket, {:links, socket.assigns.links})
    socket
  end

  defp pane_id(socket), do: socket.assigns.dom <> "-pane"

  # What a link's address opens, by its name: on the desktop's own address,
  # plain or under an athanor, a tincture a publisher and a name name
  # (`Aqua.Intents`' `ui.tincture.focus`) or a thread of the person's
  # (`ui.thread.show`); any other page by its own name (`PrismWeb.Nav`),
  # with the name of what a new form there is filled with. Nil for an
  # address no page names; an error for a thread not found, which no link
  # is offered to.
  defp opens(to, ctx, route) do
    with %URI{path: path, query: query} when is_binary(query) <- URI.parse(to),
         true <- Regex.match?(~r{\A(/a/[^/]+)?/?\z}, path || "") do
      case URI.decode_query(query) do
        %{"publisher" => publisher, "tincture_name" => name}
        when publisher != "" and name != "" ->
          {:ok, name}

        %{"shell" => "threads", "ref" => id} ->
          with %{} = thread <- linked(ctx, id) || :error, do: {:ok, room_name(thread)}

        _other ->
          {:ok, nil}
      end
    else
      _page -> {:ok, page_named(to, route)}
    end
  end

  defp page_named(to, route) do
    %URI{path: path, query: query} = URI.parse(to)
    path = if route, do: String.replace_prefix(path || "", "/a/" <> route, ""), else: path

    case PrismWeb.Nav.page(path || "") do
      %{key: key, label: label} -> label <> filled(key, query)
      nil -> nil
    end
  end

  # The name a page's new form is filled with from the address, said only
  # where the page fills it, by the page's own reading of the query as it
  # receives it (`PrismWeb.SchedulesLive.prefill/1`).
  defp filled("schedules", query) when is_binary(query) do
    case PrismWeb.SchedulesLive.prefill(Plug.Conn.Query.decode(query)) do
      %{"name" => name} -> if String.trim(name) == "", do: "", else: " with “#{name}” filled in"
      _none -> ""
    end
  rescue
    Plug.Conn.InvalidQueryError -> ""
  end

  defp filled(_page, _query), do: ""

  # A navigate lands on a page the console serves or nowhere: the link,
  # focused on this pane's athanor, must resolve in the router, and a
  # redirect stub is not a page. The engine checks a path's shape alone;
  # this is where it is mapped to a route.
  defp served?(%{kind: "navigate", to: href}) do
    if PrismWeb.Nav.page?(href) do
      true
    else
      Logger.warning("[ThreadPane] navigate dropped: #{inspect(href)} is not a page")
      false
    end
  end

  defp served?(_intent), do: true

  # A navigate to a page the person is not shown is dropped: `PrismWeb.Nav`
  # is the one owner of who is offered a page, and the assistant's intent
  # gets no wider view than the person's own Settings.
  defp shown?(%{kind: "navigate", to: to}, administrator?),
    do: PrismWeb.Nav.shown?(to, administrator?)

  defp shown?(_intent, _administrator?), do: true

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def handle_async(:stop, {:ok, {tag, id, answer}}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, stopped(&1, id, answer)})

  # Only the server stopping ends it (`PrismWeb.Ops.run_to_end/2`).
  def handle_async(:stop, {:exit, _reason}, socket), do: {:noreply, socket}

  # What the stop ended the thread has announced; the pane may show
  # another thread by now, whose own Stop this answer says nothing of.
  defp stopped(socket, id, answer) do
    socket =
      if match?(%{id: ^id}, socket.assigns.thread),
        do: assign(socket, :cancel_requested, false),
        else: socket

    run(socket, fn _ctx -> answer end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%!-- Focusable so a click anywhere in the pane makes it the one ⌘. halts.
          `min-h-0`: a column flex item no taller than its host, so a tall
          thread scrolls inside it and the composer stays in view. --%>
    <section
      id={@dom <> "-pane"}
      phx-hook="Thread"
      tabindex="-1"
      class="flex min-h-0 flex-1 min-w-0 flex-col focus:outline-none"
    >
      <.faces id={@dom <> "-faces"} faces={@faces} />
      <%!-- What stands above the thread comes and goes inside this one box:
            beside the thread it would have the browser take the thread out
            and put it back, which loses the person's place in it. --%>
      <div class="contents">
        <header
          :if={status?(assigns)}
          class="flex items-center justify-between gap-2 border-b border-border-default px-3 py-1"
        >
          <div class="flex items-center gap-2 min-w-0">
            <span :if={@preparing?} class="text-label text-status-warning">
              Still being prepared
            </span>
            <span :if={@roster == [] and not @preparing?} class="text-label text-status-warning">
              No assistant here
            </span>
            <span
              :if={@queued > 0}
              class="shrink-0 inline-flex items-center rounded-md bg-surface-overlay px-1.5 py-0.5 text-label text-text-secondary"
              title="Messages waiting for Aqua"
            >
              {@queued} queued
            </span>
          </div>
          <div class="flex items-center gap-1">
            <span
              :if={@running and asker?(@turn_user, @context)}
              class="text-label text-text-muted truncate max-w-[12rem]"
            >
              {label_for(@members, @turn_user, @context)} is asking…
            </span>
          </div>
        </header>

        <%!-- The thread's menu: the model override, whose it is in a crew
            member's own, else what Aqua runs on, and the thread's usage. Its host's toggle shows it, so its `hidden`
            is the browser's to keep; the panel's hook closes it, as each
            act of it is pressed (`data-menu-act`) or chosen
            (`data-menu-choice`) too, and an act names the thread it was
            drawn for. --%>
        <div
          id={@dom <> "-menu"}
          hidden
          phx-mounted={JS.ignore_attributes(["hidden"]) |> JS.dispatch("aqua:menu")}
          role="group"
          aria-label="This thread"
          tabindex="-1"
          class="aqua-panel-menu"
        >
          <div class="aqua-panel-menu-row">
            <span>Model</span>
            <%= cond do %>
              <% @models_loaded and @models_by_provider != %{} and not crew?(@thread) -> %>
                <.model_override
                  id={@dom <> "-model"}
                  thread={@thread && @thread.id}
                  label={model_label(@assistant, @token_usage, @running)}
                  models_by_provider={@models_by_provider}
                  model_override={@model_override}
                  class="min-w-0 max-w-[10rem] cursor-pointer truncate rounded-[7px] border border-border-default bg-surface-base px-1.5 py-0.5 font-mono text-label text-text-primary"
                />
              <% @models_loaded -> %>
                <span class="truncate font-mono">
                  {model_label(@assistant, @token_usage, @running)}
                </span>
              <% true -> %>
                <span class="waits">Reading the models…</span>
            <% end %>
          </div>
          <%!-- Not a menu row: a row's first child keeps its width, and the
              sentence must wrap so its button stays inside the menu. --%>
          <p :if={@models_unread} data-test="models-unread" class="px-1.5 py-1">
            The list of models cannot be read right now.
            <button type="button" phx-click="read_models" data-menu-act class="underline">
              Try again
            </button>
          </p>
          <div
            :if={crew?(@thread)}
            class="aqua-panel-menu-row"
            title="Aqua or the crew member this thread is on"
          >
            <span>Aqua or crew member</span>
            <span class="truncate">
              {if @roster == [],
                do: "No assistant here",
                else: assistant_label(current_assistant(@assistant, @roster))}
            </span>
          </div>
          <div
            :if={
              @thread != nil and not crew?(@thread) and @member != :unread and
                (runs_on(@agents, @member) || @choice != [])
            }
            id={@dom <> "-runs-on"}
            class="aqua-panel-menu-row"
            title="The crew member Aqua runs on in this thread"
          >
            <span>Runs on</span>
            <.member_choice
              :if={others(@choice, @agents, @member) != []}
              id={@dom <> "-member"}
              thread={@thread.id}
              choice={@choice}
              agents={@agents}
              member={@member}
            />
            <span :if={others(@choice, @agents, @member) == []} class="truncate">
              {runs_on(@agents, @member)}
            </span>
          </div>
          <div :if={@thread} class="aqua-panel-menu-row">
            <span
              :if={room?(@thread) and @thread.archived_at}
              title="New work here takes it out of the archive"
            >
              Archived
            </span>
            <button
              :if={room?(@thread) and is_nil(@thread.archived_at)}
              id={@dom <> "-archive"}
              type="button"
              phx-click="archive"
              phx-value-thread={@thread.id}
              data-menu-act
              title="Your list shows it under Archived; nothing else about it changes"
              class="rounded-md px-1.5 py-0.5 text-text-secondary hover:bg-surface-base hover:text-text-primary"
            >
              Archive
            </button>
            <button
              id={@dom <> "-delete"}
              type="button"
              phx-click="ask_delete"
              phx-value-thread={@thread.id}
              data-menu-act
              title="Its posts, attached files and turns are removed"
              class="rounded-md px-1.5 py-0.5 text-text-secondary hover:bg-surface-base hover:text-text-primary"
            >
              Delete
            </button>
          </div>
          <div class="aqua-panel-menu-row">
            <span>Tokens</span>
            <span class="font-mono">
              {tokens(@token_usage, @running)}
            </span>
          </div>
        </div>

        <%!-- The pane's own flash: a nested view's shows nowhere else. --%>
        <.flash
          :for={kind <- [:info, :error]}
          :if={Phoenix.Flash.get(@flash, kind)}
          id={"#{@dom}-flash-#{kind}"}
          kind={kind}
          message={Phoenix.Flash.get(@flash, kind)}
        />

        <%!-- What a screen reader hears: a coherent update — Aqua started, Aqua
            replied — never the stream, which would announce every word. --%>
        <div id={@dom <> "-announcer"} class="sr-only" aria-live="polite" aria-atomic="true">
          {@announcement}
        </div>

        <nav
          :if={(listed = standing(@children, @roster)) != []}
          id={@dom <> "-crew"}
          aria-label="Crew threads"
          class="flex flex-wrap items-center gap-1.5 border-b border-border-default px-4 py-1.5 text-label text-text-muted"
        >
          <span>Crew</span>
          <button
            :for={child <- listed}
            id={@dom <> "-crew-" <> child.id}
            type="button"
            phx-click="open_thread"
            phx-value-id={child.id}
            class={button_class("secondary", "sm")}
          >
            <.worn_face name={child.agent} class="-ml-1 h-6 w-6" />{child.agent}<span
              :if={child.retired_at}
              class="text-text-muted"
            > · archived</span>
          </button>
        </nav>

        <div
          :if={match?(%{kind: "crew"}, @thread)}
          id={@dom <> "-crew-thread"}
          class="flex items-center gap-2 border-b border-border-default px-4 py-1.5 text-label text-text-muted"
        >
          <.worn_face name={@thread.agent} class="-my-1 h-7 w-7" />
          <span class="shrink-0">{@thread.agent}'s thread</span>
          <button
            type="button"
            phx-click="open_thread"
            phx-value-id={@thread.parent_id}
            class="min-h-6 min-w-0 truncate text-text-primary underline hover:text-text-secondary"
          >
            Back to {room_name(@parent)}
          </button>
          <span :if={@thread.retired_at} class="ml-auto shrink-0">Archived</span>
          <button
            :if={is_nil(@thread.retired_at)}
            type="button"
            phx-click="ask_archive"
            class={["ml-auto shrink-0", button_class("ghost", "sm")]}
          >
            Archive
          </button>
        </div>
      </div>

      <div
        id={@dom <> "-thread"}
        data-thread={@thread && @thread.id}
        phx-hook="ScrollBottom"
        class="flex-1 space-y-4 overflow-y-auto px-[18px] py-5"
      >
        <div
          :if={not @any_messages and not @writing?}
          class="flex h-full flex-col items-center justify-center gap-2 text-center text-read text-text-secondary"
        >
          <span
            :if={match?(%{kind: "daily"}, @thread)}
            data-day={@thread.day}
            class="text-label font-semibold text-text-muted"
          >
            {Threads.day_title(@thread.day)}
          </span>
          <%= if @preparing? do %>
            <span>{athanor_label(@athanor, @context)} is still being prepared.</span>
            <span class="text-text-muted">Its agents and reagents are being installed.</span>
          <% else %>
            <%= cond do %>
              <% @model_ready == :pending -> %>
                <span class="waits" data-test="model-pending">Reading the model…</span>
              <% @drafting and is_binary(@member) and match?({:unseated, _}, @model_ready) -> %>
                <span data-test="model-unseated">
                  {runs_on(@agents, @member)} cannot take work now. Choose another crew member below.
                </span>
              <% match?({:unseated, _}, @model_ready) -> %>
                <span data-test="model-unseated">{elem(@model_ready, 1)}</span>
                <.link
                  navigate={PrismWeb.Focus.path(@athanor, "/aqua")}
                  data-test="model-connect"
                  class="text-text-primary underline hover:text-text-secondary"
                >
                  Open your Aqua page.
                </.link>
              <% @model_ready in [:no_model, :no_key] -> %>
                <span>{athanor_label(@athanor, @context)} has no model yet.</span>
                <.link
                  navigate={PrismWeb.Focus.path(@athanor, "/aqua#aqua-programs")}
                  data-test="model-connect"
                  class="text-text-primary underline hover:text-text-secondary"
                >
                  Connect one on your Aqua page.
                </.link>
              <% match?({:program, _, _}, @model_ready) -> %>
                <span data-test="model-program">
                  {Prima.Refusal.message(
                    {:crew_unready, elem(@model_ready, 2) || athanor_label(@athanor, @context),
                     elem(@model_ready, 1)}
                  )}
                </span>
              <% @model_ready == :agents_unavailable -> %>
                <%!-- Whether the room has agents, or a model, could not be
                     read: nothing is offered but to try again. --%>
                <span data-test="agents-unavailable">
                  Aqua and its crew members cannot be read right now — try again.
                </span>
              <% @model_ready == :model_unavailable -> %>
                <%!-- Whether the model is installed could not be read: nothing
                     is offered but to try again. --%>
                <span data-test="model-unavailable">
                  This model cannot be read right now — try again.
                </span>
              <% @drafting -> %>
                <span>Write what you want done. It gets a thread of its own.</span>
                <span class="text-text-muted">Files can be added once it is sent.</span>
              <% true -> %>
                <span>
                  Ask {assistant_label(current_assistant(@assistant, @roster))} anything.
                </span>
            <% end %>
          <% end %>
        </div>

        <p
          :if={@nothing_earlier and not @earlier_days}
          id={@dom <> "-nothing-earlier"}
          class="text-center text-note text-text-muted"
        >
          Nothing earlier.
        </p>
        <button
          :if={@earlier_days}
          id={@dom <> "-earlier-days"}
          type="button"
          phx-click="earlier_days"
          class={["mx-auto", button_class("ghost", "sm")]}
        >
          Earlier days
        </button>

        <%!-- A log to assistive tech, but not a live region: the announcer
              above speaks the coherent updates, not every streamed delta. --%>
        <div
          id={@dom <> "-messages"}
          phx-hook="LocalTimes"
          phx-update="stream"
          role="log"
          aria-live="off"
          class="space-y-4"
        >
          <div :for={{dom_id, msg} <- @streams.messages} id={dom_id}>
            <p
              :if={is_map_key(msg, :divider)}
              data-day={msg.day}
              class="flex items-center gap-3.5 pt-1 text-label font-semibold text-text-muted before:h-px before:flex-1 before:bg-border-default after:h-px after:flex-1 after:bg-border-default"
            >
              {msg.divider}
            </p>
            <.line
              :if={not is_map_key(msg, :divider)}
              dom={@dom}
              msg={msg}
              members={@members}
              context={@context}
              athanor_route={@athanor_route}
              children={@children}
              works={@works}
              titles={@titles}
              shares={@shares}
              paste_to={@paste_to}
              own?={@own?}
              answering={@answering}
            />
          </div>
        </div>

        <%!-- What runs now, each worded from the one table a kept step
              is worded by (`Aqua.Steps`), whose sentences tell of a thing
              done, so each says that it is running: never a tool's name,
              its arguments or what its harness said of it. --%>
        <ul :if={@calls != []} class="space-y-1" data-test="tool-activity">
          <li
            :for={{entry, at} <- Enum.with_index(@calls)}
            class="flex items-center gap-2 text-label font-semibold text-text-secondary"
          >
            <.brew id={"#{@dom}-brew-#{at}"} />
            <span>{entry.sentence}</span>
            <span class="text-text-muted">Running</span>
          </li>
        </ul>

        <%!-- Here only while something is written: an empty box at the
              thread's foot would keep the gap above it. --%>
        <.writing
          :if={@writing?}
          id={@dom <> "-writing"}
          dom={@dom}
          answers={@streams.answers}
          class="space-y-4"
        />

        <%!-- The turn's, with nothing of it written yet and no step of it
              up: the fizz, where its reply will stand. A step up says itself
              with its flask above, so the two are never shown together. --%>
        <div
          :if={@running and not @writing? and @calls == []}
          class="flex items-center gap-2 text-label font-semibold text-text-secondary"
        >
          <.fizz id={@dom <> "-fizz"} />
          <span>Thinking…</span>
        </div>

        <p
          :if={@unread_post}
          id={@dom <> "-unread-post"}
          class="text-label text-text-secondary"
        >
          Your last message is read next.
        </p>

        <p
          :if={@background != []}
          id={@dom <> "-background"}
          class="text-label text-text-secondary line-clamp-3 break-words"
        >
          Still running in the background: {Enum.join(@background, ", ")}
        </p>

        <div
          :if={@paused}
          id={@dom <> "-stopped"}
          class="flex items-center gap-2 text-label text-status-warning"
        >
          <.icon name="alert" class="h-5 w-5 shrink-0" />
          <span>Stopped: a tool's outcome is unknown.</span>
          <span :if={@turn_user == @context.user_id}>
            Your next message continues this turn with reads only.
          </span>
          <span :if={@turn_user != @context.user_id}>
            A message from you waits behind this turn.
          </span>
        </div>
      </div>

      <%!-- What stands over the box gives way after the thread, scrolling in
            its own place, so the box, its Attach, Send and Stop stay in
            sight at any height. --%>
      <div id={@dom <> "-over"} class="min-h-0 shrink overflow-y-auto">
        <div
          :if={@held_send}
          class="flex items-center gap-2 bg-warning-surface px-3 py-2 text-label text-status-warning"
        >
          <span class="truncate">
            Still being prepared — your message is held and goes when the athanor is ready.
          </span>
          <button
            type="button"
            phx-click="retry_send"
            class={["ml-auto border-current", button_class("secondary", "sm")]}
          >
            Retry
          </button>
          <button
            type="button"
            phx-click="discard_send"
            class="min-h-6 rounded-full px-2 py-0.5 text-text-secondary hover:text-text-primary"
          >
            Discard
          </button>
        </div>

        <div
          :if={@afresh && not @running}
          id={@dom <> "-afresh"}
          class="flex items-center gap-3 border-t border-border-default px-3 py-2 text-label text-text-secondary"
        >
          <span class="min-w-0">
            {afresh_words(@thread, @afresh)}
          </span>
          <button
            type="button"
            phx-click="start_afresh"
            class={["ml-auto shrink-0", button_class("secondary", "sm")]}
          >
            Start afresh
          </button>
        </div>

        <div
          :if={links_here(assigns) != []}
          id={@dom <> "-links"}
          class="flex flex-col gap-1 border-t border-border-default px-3 py-1.5 text-label text-text-muted"
        >
          <div
            :for={%{to: to, opens: opens} <- links_here(assigns)}
            class="flex min-w-0 items-center gap-2"
          >
            <.link
              :if={opens}
              navigate={to}
              phx-click={JS.push("follow_link", value: %{to: to})}
              data-opens={opens}
              class="truncate rounded-md bg-accent-primary px-2.5 text-note font-medium leading-7 text-on-accent hover:bg-accent-hover"
            >
              Open {opens}
            </.link>
            <span :if={!opens} class="shrink-0">Aqua points to</span>
            <.link
              :if={!opens}
              navigate={to}
              phx-click={JS.push("follow_link", value: %{to: to})}
              class="truncate leading-6 text-text-primary underline hover:text-text-secondary"
            >
              {to}
            </.link>
            <button
              type="button"
              phx-click="dismiss_link"
              phx-value-to={to}
              aria-label="Dismiss"
              class="ml-auto grid min-h-8 min-w-8 shrink-0 place-items-center rounded-full text-text-muted hover:text-text-primary"
            >
              <.icon name="close" class="h-4 w-4" />
            </button>
          </div>
        </div>

        <div
          :if={@reads_notice?}
          id={@dom <> "-reads-notice"}
          class="flex items-start gap-2 border-t border-border-default px-3 py-1.5 text-label text-text-secondary"
        >
          <p class="min-w-0 flex-1">
            Aqua reads your shared threads when you ask about them. What it reads there, other people's words included, goes to your model provider.
          </p>
          <button
            type="button"
            phx-click="dismiss_reads_notice"
            class="min-h-6 shrink-0 px-1 text-text-muted hover:text-text-primary"
          >
            Got it
          </button>
        </div>

        <p
          :if={asked_beside(@room) != nil and not crew?(@thread)}
          id={@dom <> "-read-room"}
          class="border-t border-border-default px-3 py-1.5 text-note text-text-secondary"
        >
          Only you see this. Aqua reads that chat when your question needs it.
        </p>
      </div>

      <div
        :if={crew?(@thread) and (@running or @paused or @queued > 0 or @background != [])}
        id={@dom <> "-crew-stop"}
        class="flex justify-end border-t border-border-default px-3 pt-2.5 pb-3"
      >
        <.stop_button cancel_requested={@cancel_requested} />
      </div>

      <div
        :if={@drafting and others(@choice, @agents, @member) != []}
        class="flex shrink-0 items-center gap-2 px-5 pt-3 text-label text-text-secondary"
      >
        <span>Runs on</span>
        <.member_choice
          id={@dom <> "-member"}
          thread=""
          choice={@choice}
          agents={@agents}
          member={@member}
        />
      </div>
      <form
        :if={not crew?(@thread)}
        id={@dom <> "-composer"}
        phx-submit="submit"
        phx-change="validate_upload"
        class="shrink-0 space-y-2 px-4 pt-3 pb-5"
      >
        <div :if={@uploads.attachments.entries != []} class="flex flex-wrap gap-1">
          <div
            :for={entry <- @uploads.attachments.entries}
            class="flex items-center gap-1 rounded-md bg-surface-overlay px-2 py-0.5 text-label"
          >
            <span class="text-text-secondary truncate max-w-[12rem]">{entry.client_name}</span>
            <span :if={entry.progress > 0 and entry.progress < 100} class="text-text-muted">
              {entry.progress}%
            </span>
            <.upload_refusal upload={@uploads.attachments} entry={entry} />
            <button
              type="button"
              phx-click="cancel_upload"
              phx-value-ref={entry.ref}
              class="grid min-h-8 min-w-8 place-items-center rounded-full text-text-muted hover:text-status-error"
              aria-label="Remove"
            >
              <.icon name="close" class="h-4 w-4" />
            </button>
          </div>
          <.upload_refusal upload={@uploads.attachments} />
        </div>

        <%!-- Stop stands over the box, as a chat's Insert does, so the box's
              own line is one in both: attach, the words and Send. --%>
        <div
          :if={@running or @paused or @queued > 0 or @background != [] or @stop_ends}
          id={@dom <> "-stop"}
          class="flex justify-end"
        >
          <.stop_button cancel_requested={@cancel_requested} />
        </div>
        <div class="flex items-end gap-1.5 rounded-2xl border border-border-control bg-surface-raised p-2 has-[textarea:focus-visible]:outline-3 has-[textarea:focus-visible]:outline-offset-2 has-[textarea:focus-visible]:outline-border-focus">
          <%!-- New work takes words alone: its thread, which files are
                written under, is made as they are sent. --%>
          <label
            :if={not @drafting}
            class="icon-button relative cursor-pointer has-focus-visible:outline-3 has-focus-visible:outline-border-focus"
            title="Attach files"
          >
            <%!-- Unseen, not hidden: the keyboard's way to the files. --%>
            <.icon name="clip" />
            <.live_file_input
              upload={@uploads.attachments}
              class="sr-only"
              aria-label="Attach files"
            />
          </label>
          <textarea
            id={@dom <> "-textarea"}
            phx-hook="AquaChat"
            data-author={@context.user_id}
            data-thread={draft_key(@drafting, @thread)}
            name="message"
            phx-change="update_input"
            rows="1"
            placeholder={box_words(@drafting, @assistant, @roster, @athanor)}
            aria-label={box_words(@drafting, @assistant, @roster, @athanor)}
            class="max-h-40 min-h-9 flex-1 resize-none self-center overflow-y-auto bg-transparent px-1 py-1.5 text-read text-text-primary placeholder-text-muted placeholder:truncate focus-visible:outline-none"
            disabled={@roster == [] and not @preparing?}
          >{@input}</textarea>
          <.button
            type="submit"
            size="sm"
            disabled={
              (@roster == [] and not @preparing?) or
                (@input == "" and @uploads.attachments.entries == []) or
                (@drafting and unanswered?(@model_ready))
            }
            title="Send (Enter). Shift+Enter makes a new line."
            aria-label="Send (Enter). Shift+Enter makes a new line."
          >
            Send <.icon name="send" class="h-[18px] w-[18px]" />
          </.button>
        </div>
      </form>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :msg, :map, required: true
  attr :answerable, :boolean, default: false
  attr :sending, :boolean, default: false

  @doc """
  A program's own question to the thread's person (a `question` row): the
  program's words where it gave some, and while it waits, its options
  exactly as the program gave them, in its order and words, its first
  allowing one the primary button, or its form's fields, with Decline
  where the program documents one and none of its options is a reject.
  Pressed only where the pane draws it (`answerable`). Once it ended, one
  line says how, and that what was rejected was not done. A value typed
  in a form is never drawn back.
  """
  def program_question(assigns) do
    payload = Threads.payload(assigns.msg)

    assigns =
      assigns
      |> assign(:q, payload)
      |> assign(:program, payload["program"] || "The program")
      |> assign(:waits?, assigns.msg.status == "pending")
      |> assign(:declines?, declines?(payload))
      |> assign(:primary, primary(payload["options"]))
      |> assign(:rejected?, assigns.msg.status == "answered" and rejected?(payload))

    ~H"""
    <div
      id={@id}
      class="flex flex-col gap-2 rounded-lg border border-border-default bg-surface-raised px-3 py-2.5"
      data-question={@msg.status}
    >
      <p class="text-label font-medium text-text-primary">{@program} asks</p>
      <%!-- The program's words as it wrote them: nothing of the template's own
            spacing in a box that keeps every space. --%>
      <p
        :if={@q["text"] not in [nil, ""]}
        class="whitespace-pre-wrap break-words text-read text-text-primary"
        phx-no-format
      >{@q["text"]}</p>
      <p
        :if={@q["about"]["detail"]}
        class="break-words font-mono text-label text-text-secondary"
      >
        {@q["about"]["detail"]}
      </p>
      <%= cond do %>
        <% not @waits? -> %>
          <p class="text-label text-text-secondary" data-test="question-ended">
            {if @rejected?,
              do: "You chose #{@q["said"]}, so it was not done.",
              else: question_ended(@msg.status, @program, @q["said"])}
          </p>
        <% @q["kind"] == "form" -> %>
          <form
            id={@id <> "-form"}
            phx-submit="answer_question"
            autocomplete="off"
            class="flex flex-col gap-2"
          >
            <input type="hidden" name="question" value={@msg.id} />
            <input type="hidden" name="asked" value={asked(@q["form"]["fields"])} />
            <%!-- What the person typed is in their browser alone, so no
                  later draw of the row reaches it. --%>
            <div id={@id <> "-fields"} phx-update="ignore" class="flex flex-col gap-2">
              <div
                :for={{field, own} <- form_fields(@q["form"]["fields"])}
                class="flex flex-col gap-1"
              >
                <.question_field field={field} own={own} id={@id} disabled={not @answerable} />
              </div>
            </div>
            <div class="flex flex-wrap gap-2">
              <.button type="submit" size="sm" disabled={not @answerable or @sending}>Send</.button>
              <button
                :if={@declines?}
                type="button"
                phx-click="answer_question"
                phx-value-question={@msg.id}
                phx-value-decline="true"
                disabled={not @answerable or @sending}
                class={button_class("secondary", "sm")}
              >
                Decline
              </button>
            </div>
          </form>
        <% true -> %>
          <div class="flex flex-wrap gap-2">
            <.button
              :for={option <- @q["options"] || []}
              variant={if(option["id"] == @primary, do: "primary", else: "secondary")}
              size="sm"
              phx-click="answer_question"
              phx-value-question={@msg.id}
              phx-value-choice={option["id"]}
              disabled={not @answerable or @sending}
              data-option={option["is"]}
            >
              {option["label"]}
            </.button>
            <button
              :if={@declines?}
              type="button"
              phx-click="answer_question"
              phx-value-question={@msg.id}
              phx-value-decline="true"
              disabled={not @answerable or @sending}
              class={button_class("secondary", "sm")}
            >
              Decline
            </button>
          </div>
      <% end %>
    </div>
    """
  end

  attr :field, :map, required: true
  attr :own, :map, default: nil
  attr :id, :string, required: true
  attr :disabled, :boolean, default: false

  # One field of a program's form, by its type, with the bounds its program
  # documents as the browser keeps them. Each control is named by the
  # field's place in the form, since its own name is its program's and may
  # hold anything. Every value a person types is a `secret_field/1`'s,
  # hidden as it is typed only where its program marks it secret; a pick
  # among what the row offers is a plain control.
  defp question_field(%{field: %{"type" => type}} = assigns) when type in ~w(enum enums) do
    ~H"""
    <fieldset class="flex flex-col gap-1">
      <legend class="text-label text-text-primary">{@field["title"]}</legend>
      <p :if={@field["description"]} class="text-note text-text-secondary">{@field["description"]}</p>
      <label :for={option <- @field["options"]} class="flex items-center gap-2 text-read">
        <input
          type={if @field["type"] == "enum", do: "radio", else: "checkbox"}
          name={"picked[#{@field["place"]}]" <> if(@field["type"] == "enums", do: "[]", else: "")}
          value={option["value"]}
          disabled={@disabled}
        />
        {option["label"]}
      </label>
      <.secret_field
        :if={@field["other"]}
        id={"#{@id}-field-#{@field["place"]}"}
        field={@field["place"]}
        as="text"
        placeholder="Or your own answer"
        aria-label={"Your own answer to #{@field["title"]}"}
        disabled={@disabled}
      />
      <.question_field :if={@own} field={@own} id={@id} disabled={@disabled} />
      <p :if={picks(@field)} class="text-note text-text-secondary">{picks(@field)}</p>
    </fieldset>
    """
  end

  defp question_field(%{field: %{"type" => "boolean"}} = assigns) do
    ~H"""
    <div class="flex flex-col gap-1">
      <label class="flex items-center gap-2 text-read">
        <input
          type="checkbox"
          name={"picked[#{@field["place"]}]"}
          value="true"
          disabled={@disabled}
        />
        {@field["title"]}
      </label>
      <p :if={@field["description"]} class="text-note text-text-secondary">
        {@field["description"]}
      </p>
    </div>
    """
  end

  defp question_field(assigns) do
    ~H"""
    <label class="flex flex-col gap-1 text-label text-text-primary">
      {@field["title"]}
      <span :if={@field["description"]} class="text-note text-text-secondary">
        {@field["description"]}
      </span>
      <.secret_field
        id={"#{@id}-field-#{@field["place"]}"}
        field={@field["place"]}
        as={typed_as(@field)}
        required={@field["required"] == true}
        min={@field["minimum"]}
        max={@field["maximum"]}
        step={step(@field)}
        disabled={@disabled}
      />
      <span :if={length_words(@field)} class="text-note text-text-secondary">
        {length_words(@field)}
      </span>
      <span :if={@field["format"] == "date-time"} class="text-note text-text-secondary">
        In this screen's time zone.
      </span>
    </label>
    """
  end

  # How many of an `enums` it takes, where its program says.
  defp picks(%{"type" => "enums", "min_items" => least, "max_items" => most})
       when is_integer(least) and is_integer(most),
       do: if(least == most, do: "Choose #{most}.", else: "Choose #{least} to #{most}.")

  defp picks(%{"type" => "enums", "max_items" => most}) when is_integer(most),
    do: "Choose up to #{most}."

  defp picks(%{"type" => "enums", "min_items" => least}) when is_integer(least),
    do: "Choose at least #{least}."

  defp picks(_field), do: nil

  # How long a text may be, where its program says, in characters as the
  # holder counts them: a browser's own box limit counts otherwise (an
  # emoji is two there), so the box sets none.
  defp length_words(%{"min_length" => least, "max_length" => most})
       when is_integer(least) and is_integer(most),
       do: if(least == most, do: "#{most} characters.", else: "#{least} to #{most} characters.")

  defp length_words(%{"max_length" => most}) when is_integer(most),
    do: "Up to #{most} characters."

  defp length_words(%{"min_length" => least}) when is_integer(least),
    do: "At least #{least} characters."

  defp length_words(_field), do: nil

  defp step(%{"type" => "integer"}), do: "1"
  defp step(%{"type" => "number"}), do: "any"
  defp step(_field), do: nil

  # A form's fields in the program's order, each pick with the program's
  # own field for a person's own words beside it where the field's name
  # pairs the two (`q1_other`, `q1_custom`, as programs on ACP name them);
  # any other field is drawn as the program gave it. Each carries its
  # place in the form (`asked/1`).
  defp form_fields(fields) do
    fields = for {field, at} <- Enum.with_index(fields), do: Map.put(field, "place", "#{at}")

    picks = for %{"type" => type, "name" => name} <- fields, type in ~w(enum enums), do: name

    own =
      for %{"type" => "string", "name" => name} = field <- fields,
          pick = own_words_of(name, picks),
          into: %{},
          do: {pick, field}

    paired = MapSet.new(Map.values(own), & &1["name"])

    for field <- fields,
        not MapSet.member?(paired, field["name"]),
        do: {field, own[field["name"]]}
  end

  defp own_words_of(name, picks) do
    Enum.find(picks, &(name in [&1 <> "_other", &1 <> "_custom"]))
  end

  # What a form asked, sent back with it: each field's name and type, in
  # the program's order, by which its answer is read (`question_args/2`).
  defp asked(fields), do: Jason.encode!(for field <- fields, do: [field["name"], read_as(field)])

  # A date and time is read as one: completed before it is sent.
  defp read_as(%{"type" => "string", "format" => "date-time"}), do: "date-time"
  defp read_as(%{"type" => type}), do: type

  defp typed_as(%{"secret" => true}), do: "password"
  defp typed_as(%{"type" => type}) when type in ~w(number integer), do: "number"
  defp typed_as(%{"format" => "email"}), do: "email"
  defp typed_as(%{"format" => "uri"}), do: "url"
  defp typed_as(%{"format" => "date"}), do: "date"
  defp typed_as(%{"format" => "date-time"}), do: "datetime-local"
  defp typed_as(_field), do: "text"

  # The one primary button: the program's first option that allows, in its
  # order; every other option is the secondary kind.
  defp primary(options) when is_list(options) do
    Enum.find_value(options, &(&1["is"] in ~w(allow_once allow_always) && &1["id"]))
  end

  defp primary(_none), do: nil

  # Whether the option picked rejects what was asked. A program may end its
  # turn there without a word (Antigravity does), so the card says it.
  defp rejected?(question),
    do: Enum.any?(question["options"] || [], &(&1["label"] == question["said"] and reject?(&1)))

  defp reject?(option), do: option["is"] in ~w(reject_once reject_always)

  # Decline is drawn only where the program documents one and none of its
  # own options already rejects.
  defp declines?(%{"decline" => true} = question),
    do: not Enum.any?(question["options"] || [], &reject?/1)

  defp declines?(_question), do: false

  # How a question that no longer waits ended, in one line.
  defp question_ended("answered", _program, said) when is_binary(said), do: "You chose #{said}."
  defp question_ended("submitted", _program, _said), do: "Sent."
  defp question_ended("declined", _program, _said), do: "You declined."
  defp question_ended("withdrawn", program, _said), do: "#{program} no longer needs an answer."
  defp question_ended("expired", _program, _said), do: "Not answered in time."

  defp question_ended("stopped", program, _said),
    do: "#{program} stopped before this was answered."

  defp question_ended(_ended, _program, _said), do: "The work ended before this was answered."

  attr :dom, :string, required: true
  attr :msg, :map, required: true
  attr :members, :map, required: true
  attr :context, :any, required: true
  attr :athanor_route, :string, default: nil
  attr :children, :list, default: []
  attr :works, :map, default: %{}
  attr :paste_to, :list, default: []
  attr :own?, :boolean, default: false
  attr :titles, :map, default: %{}
  attr :shares, :any, default: nil
  attr :answering, :any, default: nil

  @doc """
  A row as the pane draws it, the one rule for every row it draws
  (`drawn?/1`): a canvas's acts, a request to a crew member with the
  replies filed under it (`replies`, and the `outcome` of the one that
  resolved it), a reply, a pack or a share a turn offered, a workspace
  thread's pointer or report
  as its card with the thread as it is now (`works`), and any other row a
  line, with its paste onto the chats `paste_to` names. Every DOM id
  carries `dom`. The panel's floating lines (`PrismWeb.AquaPanelLive`) draw
  each row by it too, with no chat to paste onto.
  """
  def line(assigns) do
    ~H"""
    <%= cond do %>
      <% canvas_acts(@msg) != [] -> %>
        <.canvas_send
          id={@dom <> "-msg-" <> @msg.id}
          acts={canvas_acts(@msg)}
        />
      <% crew(@msg) == :request -> %>
        <.message_bubble
          id={@dom <> "-msg-" <> @msg.id}
          role={role_of(@msg)}
          content={@msg.content}
          author={"#{speaker(@msg, @members, @context)} asked #{@msg.addressee} · #{request_state(@msg)}"}
          member={member(@msg)}
          attachments={attachments(@msg)}
          attachment_href={&attachment_path(@athanor_route, @msg.id, &1["stored_name"])}
          athanor_route={@athanor_route}
          links={Threads.payload(@msg)["links"] || []}
        />
        <button
          :if={child = member_thread(@children, @msg)}
          id={@dom <> "-msg-" <> @msg.id <> "-open"}
          type="button"
          phx-click="open_thread"
          phx-value-id={child.id}
          class="min-h-6 px-1 text-label text-text-primary underline hover:text-text-secondary"
        >
          Open {@msg.addressee}'s thread
        </button>
        <.reply
          :for={reply <- @msg.replies}
          id={@dom <> "-reply-" <> reply.id}
          dom={@dom}
          reply={reply}
          athanor_route={@athanor_route}
        />
      <% crew(@msg) == :reply -> %>
        <.reply
          id={@dom <> "-reply-" <> @msg.id}
          dom={@dom}
          reply={@msg}
          athanor_route={@athanor_route}
        />
      <% share_offer?(@msg) -> %>
        <.share_offer
          id={@dom <> "-proposal-" <> @msg.id}
          msg={@msg}
          chats={@paste_to}
          shares={@shares || []}
        />
      <% pack_offer?(@msg) -> %>
        <.pack_offer
          id={@dom <> "-proposal-" <> @msg.id}
          msg={@msg}
          athanor_route={@athanor_route}
        />
      <% closing?(@msg) -> %>
        <.message_bubble
          id={@dom <> "-msg-" <> @msg.id}
          role={role_of(@msg)}
          content={@msg.content}
          author={closing_label(@msg)}
          at={@msg.inserted_at}
          aqua={aqua?(@msg)}
          member={member(@msg)}
          attachments={closing_files(@msg)}
          attachment_href={
            &attachment_path(@athanor_route, closing_post(@msg, &1), &1["stored_name"])
          }
          athanor_route={@athanor_route}
        />
      <% @msg.kind == "question" -> %>
        <.program_question
          id={@dom <> "-msg-" <> @msg.id}
          msg={@msg}
          answerable={@answering != nil}
          sending={@answering != nil and MapSet.member?(@answering, @msg.id)}
        />
      <% card?(@msg) -> %>
        <.work_card
          id={@dom <> "-msg-" <> @msg.id}
          msg={@msg}
          work={@works[@msg.workspace_id]}
          author={work_label(@msg, @works[@msg.workspace_id])}
          athanor_route={@athanor_route}
        />
      <% true -> %>
        <div class="group/aloud">
          <.message_bubble
            id={@dom <> "-msg-" <> @msg.id}
            role={role_of(@msg)}
            content={named(shown_content(@msg, @members, @context), @msg, @titles)}
            author={author_label(@msg, @members, @context)}
            at={@msg.inserted_at}
            aqua={aqua?(@msg)}
            member={member(@msg)}
            attachments={attachments(@msg)}
            attachment_href={&attachment_path(@athanor_route, @msg.id, &1["stored_name"])}
            athanor_route={@athanor_route}
            links={Threads.payload(@msg)["links"] || []}
          />
          <%!-- The server's line of a thread that waits on its person leads
                there (`Aqua.Nudge`). --%>
          <button
            :if={match?(%{kind: "system", workspace_id: id} when is_binary(id), @msg)}
            id={@dom <> "-msg-" <> @msg.id <> "-open"}
            type="button"
            phx-click="open_thread"
            phx-value-id={@msg.workspace_id}
            class="min-h-6 px-1 text-label text-text-primary underline hover:text-text-secondary"
          >
            Open
          </button>
          <%!-- A line you may paste onto one of your chats: yours,
              or your assistant's in your own athanor. It names
              the chat its question was asked beside, the others
              a press away; a line asked beside none names none,
              and every chat is a press away. --%>
          <div
            :if={@paste_to != [] and sayable?(@msg, @context, @own?)}
            class="flex items-start justify-end gap-1"
          >
            <button
              :if={chat = beside_chat(@msg, @paste_to)}
              type="button"
              phx-click="ask_paste"
              phx-value-id={@msg.id}
              phx-value-thread={@msg.thread_id}
              phx-value-to={shared_id(chat)}
              class={aloud_button_class()}
            >
              Paste to {label(chat)}
            </button>
            <details
              :if={other_chats(@msg, @paste_to) != []}
              phx-click-away={JS.remove_attribute("open")}
            >
              <summary
                aria-label={
                  if beside_chat(@msg, @paste_to),
                    do: "Paste to another chat",
                    else: "Paste to a chat"
                }
                class={["cursor-pointer list-none", aloud_button_class()]}
              >
                {if beside_chat(@msg, @paste_to), do: "▾", else: "Paste to…"}
              </summary>
              <div class="flex flex-col items-end">
                <button
                  :for={chat <- other_chats(@msg, @paste_to)}
                  type="button"
                  phx-click={
                    JS.remove_attribute("open", to: {:closest, "details"}) |> JS.push("ask_paste")
                  }
                  phx-value-id={@msg.id}
                  phx-value-thread={@msg.thread_id}
                  phx-value-to={shared_id(chat)}
                  class={aloud_button_class()}
                >
                  Paste to {label(chat)}
                </button>
              </div>
            </details>
          </div>
        </div>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :dom, :string, required: true
  attr :answers, :any, required: true, doc: "the stream `:answers`"
  attr :rest, :global

  @doc """
  The running turn's text as it is being written (`streamed/3`), a line
  for each step that streams, until the row its step writes replaces it.
  Each is drawn with the text it has then (`draw_answers/2`), and
  grows in the browser by the pieces it is sent (`move_answers/4`).
  """
  def writing(assigns) do
    ~H"""
    <div id={@id} phx-update="stream" {@rest}>
      <div :for={{row_id, answer} <- @answers} id={row_id}>
        <.message_bubble
          id={written_id(@dom, answer)}
          role="assistant"
          content={answer.text}
          growing
          author={agent_name(answer.role || Prima.AgentRef.soul_name())}
          aqua={is_nil(answer.role) or Prima.AgentRef.soul?(answer.role)}
          member={if answer.role && not Prima.AgentRef.soul?(answer.role), do: answer.role}
        />
      </div>
    </div>
    """
  end

  attr :cancel_requested, :boolean, required: true

  defp stop_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="stop"
      title="Stop this turn and what runs in the background; what waits behind it is dropped"
      class={button_class("danger", "sm")}
      disabled={@cancel_requested}
    >
      {if @cancel_requested, do: "Cancelling…", else: "Stop"}
    </button>
    """
  end

  attr :id, :string, required: true
  attr :thread, :string, required: true
  attr :label, :string, required: true
  attr :models_by_provider, :map, required: true
  attr :model_override, :any, required: true
  attr :class, :string, required: true

  # The thread's model for the next sends: the assistant's own, or one the
  # catalogue offers. A form, since a browser sends a field's change only
  # from one, naming the thread it was drawn for.
  defp model_override(assigns) do
    ~H"""
    <form id={@id} phx-change="select_model" class="contents">
      <input type="hidden" name="thread" value={@thread} />
      <select
        data-menu-choice
        name="model"
        class={@class}
        title="Override model"
        aria-label="Override model"
      >
        <option value="" selected={is_nil(@model_override)}>
          {@label}
        </option>
        <%= for {provider, models} <- @models_by_provider, models != [] do %>
          <optgroup label={provider}>
            <option :for={m <- models} value={m} selected={@model_override == m}>{m}</option>
          </optgroup>
        <% end %>
      </select>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :thread, :string, required: true
  attr :choice, :list, required: true
  attr :agents, :any, required: true
  attr :member, :any, required: true

  # Whom Aqua runs on in new work or in a workspace thread. The first line
  # is Aqua's own crew member, which leaves the thread on whichever that is;
  # new work on another does not offer it while it can take no work. The one chosen is
  # always a line, able or not. A form of its own, naming the thread it was
  # drawn for, as the model's is.
  defp member_choice(assigns) do
    default = default_member(assigns.agents)
    ready? = default != nil and Enum.any?(assigns.choice, &(&1["name"] == default["name"]))

    own =
      cond do
        ready? or (default != nil and (assigns.thread != "" or is_nil(assigns.member))) ->
          default["title"] <> " (default)"

        is_nil(assigns.member) ->
          "Choose a crew member"

        true ->
          nil
      end

    assigns =
      assign(assigns,
        own: own,
        others: others(assigns.choice, assigns.agents, assigns.member)
      )

    ~H"""
    <form id={@id} phx-change="choose_member" class="contents">
      <input type="hidden" name="thread" value={@thread} />
      <select
        data-menu-choice={@thread != ""}
        name="member"
        class="min-w-0 max-w-[12rem] cursor-pointer truncate rounded-[7px] border border-border-default bg-surface-base px-1.5 py-0.5 text-label text-text-primary"
        title="The crew member Aqua runs on"
        aria-label="The crew member Aqua runs on"
      >
        <option :if={@own} value="" selected={is_nil(@member)}>{@own}</option>
        <option :for={m <- @others} value={m["name"]} selected={@member == m["name"]}>
          {m["title"]}
        </option>
      </select>
    </form>
    """
  end

  # The lines of the choice beside Aqua's own: every member that can take
  # work, but for Aqua's own where it is not the one chosen by name.
  defp others(choice, %{crew: crew} = agents, member) do
    default = default_member(agents)["name"]
    chosen = if member && !Enum.any?(choice, &(&1["name"] == member)), do: [named(crew, member)]
    List.wrap(chosen) ++ Enum.reject(choice, &(&1["name"] == default and member != default))
  end

  defp others(_choice, _unread, _member), do: []

  # The model the turn ran when its usage names it (a program's), else the
  # assistant's own; while a turn runs and none is told, not known yet,
  # else the default.
  defp model_label(_assistant, %{models: [_ | _] = models}, _running),
    do: Enum.join(models, ", ")

  defp model_label(%{"model" => model}, _usage, _running) when is_binary(model), do: model
  defp model_label(_assistant, _usage, true), do: "not known yet"
  defp model_label(_assistant, _usage, _running), do: "default"

  # The turn's tokens as they were told: not known yet while a turn runs
  # and nothing is counted, unknown when the program could count none of
  # them, and a floor when it counted only some.
  defp tokens(%{input: 0, output: 0} = usage, true) when not is_map_key(usage, :models),
    do: "not known yet"

  defp tokens(%{input: 0, output: 0, models: []}, true), do: "not known yet"
  defp tokens(%{accounting: :unavailable}, _running), do: "unknown"

  defp tokens(%{accounting: :partial} = usage, _running),
    do: "at least #{usage.input} in · #{usage.output} out"

  defp tokens(usage, _running), do: "#{usage.input} in · #{usage.output} out"

  # The status line is drawn only while it says something.
  defp status?(assigns) do
    assigns.preparing? or assigns.roster == [] or assigns.queued > 0 or
      (assigns.running and asker?(assigns.turn_user, assigns.context))
  end

  attr :id, :string, required: true
  attr :msg, :map, required: true
  attr :athanor_route, :string, default: nil

  # A pack a turn offered from a GitHub repository: its name, its folder
  # and the repository at its ref, and one act, Read its sheet, the Aqua
  # page's Scrolls with this offer's sheet, which fetches the archive. No
  # address is shown: the sheet composes the one it fetches.
  defp pack_offer(assigns) do
    offer = proposal(assigns.msg)

    assigns =
      assigns
      |> assign(:offer, offer)
      |> assign(:folder, if(offer["folder"] == "", do: "its top", else: offer["folder"]))

    ~H"""
    <div
      id={@id}
      class="rounded-md border border-border-default bg-surface-base p-3 space-y-1 text-label"
    >
      <p id={@id <> "-offer"} class="text-text-secondary">
        {"Aqua offers the pack #{@offer["pack"]}, folder #{@folder}, " <>
          "from #{@offer["owner"]}/#{@offer["repo"]} at #{@offer["ref"]}"}
      </p>
      <div class="flex flex-wrap items-center justify-end gap-2">
        <.link
          id={@id <> "-sheet"}
          navigate={
            PrismWeb.Focus.path(
              @athanor_route,
              "/aqua?pack_offer=" <> @msg.id <> "#aqua-permissions"
            )
          }
          class={button_class("primary", "sm")}
        >
          Read its sheet
        </.link>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :msg, :map, required: true
  attr :chats, :list, required: true
  attr :shares, :list, required: true

  # A share of the person's tincture a turn offered for a chat, or for
  # everyone on this CYFR when it names none: the tincture by its name,
  # the chat by the name the person reads it under (`chats`, the person's
  # External threads), and one act, Open the sheet. The offer shares
  # nothing; the person's confirm on the sheet does. While such a share
  # stands (`shares`) the card says so and offers nothing.
  defp share_offer(assigns) do
    %{"share" => %{"tincture" => tincture} = offer} = proposal(assigns.msg)

    assigns =
      assigns
      |> assign(:tincture, tincture_name(tincture))
      |> assign(:chat, chat_name(assigns.chats, offer["thread"]))
      |> assign(:shared, {tincture, offer["thread"]} in assigns.shares)

    ~H"""
    <div
      id={@id}
      class="rounded-md border border-border-default bg-surface-base p-3 space-y-1 text-label"
    >
      <p id={@id <> "-offer"} class="text-text-secondary">
        {if @shared,
          do: "#{@tincture} is shared with #{@chat}",
          else: "Aqua offers to share #{@tincture} with #{@chat}"}
      </p>
      <div :if={not @shared} class="flex flex-wrap items-center justify-end gap-2">
        <button
          id={@id <> "-sheet"}
          type="button"
          phx-click="open_share_sheet"
          phx-value-id={@msg.id}
          class={button_class("primary", "sm")}
        >
          Open the sheet
        </button>
      </div>
    </div>
    """
  end

  @doc """
  The person's shares that stand, each its tincture and the chat it is with
  (nil for everyone), read once for all the offers of a share among `rows`;
  nil, with nothing read, where there is none.
  """
  @spec standing_shares([map()], Sanctum.Context.t()) :: [{String.t(), String.t() | nil}] | nil
  def standing_shares(rows, ctx) do
    if Enum.any?(rows, &share_offer?/1) do
      case PrismWeb.Ops.call_tool(ctx, "share.list", %{}) do
        {:ok, %{shares: shares}} ->
          for %{status: "active"} = share <- shares, do: {share.tincture, share.thread_id}

        {:error, _unread} ->
          []
      end
    end
  end

  defp tincture_name(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{name: name}} -> name
      {:error, _unread} -> reference
    end
  end

  defp chat_name(_chats, nil), do: "everyone on this CYFR"

  defp chat_name(chats, thread) do
    case Enum.find(chats, &(shared_id(&1) == thread)) do
      nil -> "a chat of yours"
      chat -> label(chat)
    end
  end

  attr :id, :string, required: true
  attr :role, :string, required: true
  attr :content, :string, required: true
  attr :growing, :boolean, default: false, doc: "whether pieces of its text are still to come"
  attr :author, :any, default: nil
  attr :at, :any, default: nil, doc: "when it was written; none for a line still being written"
  attr :aqua, :boolean, default: false, doc: "whether it is Aqua's own, which its face heads"
  attr :member, :string, default: nil, doc: "the crew member whose own it is, whose face heads it"
  attr :attachments, :list, default: []
  attr :attachment_href, :any, default: nil
  attr :athanor_route, :any, default: nil, doc: "whose Aqua page a sentence of CYFR's links to"
  attr :links, :list, default: []

  @doc """
  A post as the pane draws it, by its `role` and `author`: it draws what it
  holds, whoever wrote it, a picture in place, which opens large over the
  page, any other file a chip that downloads (`attachment_href`, a
  function of the file's ref), a file marked `"removed"` (deleted from
  Files) a line saying so, and a link a link, never fetched. Only the
  assistant's text is read as Markdown. A server's line and an agent's
  row of a turn that ended short of done (`"ended"`: a crew member's
  reply, a workspace thread's error report) are CYFR's sentence, and the
  words of a program or a model provider one carries
  (`Prima.Refusal.words/1`) follow it as text in an element of their own.
  Where that sentence names the Aqua page, the name is the link to it.
  """
  def message_bubble(assigns) do
    # The model's surrounding whitespace would inflate the bubble. Text that
    # still grows keeps it, since the next piece follows it.
    {display, words} =
      case if(assigns.growing, do: assigns.content, else: String.trim(assigns.content || "")) do
        said when assigns.role in ["system", "ended"] -> Prima.Refusal.words(said)
        said -> {said, nil}
      end

    {removed, kept} = Enum.split_with(assigns.attachments, &(&1["removed"] == true))

    {pictures, files} =
      kept
      |> Enum.with_index()
      |> Enum.split_with(fn {a, _} -> picture?(a, assigns.attachment_href) end)

    pictures = for {a, n} <- pictures, do: {a, "#{assigns.id}-picture-#{n}"}

    assigns =
      assign(assigns,
        display_content: display,
        words: words,
        pictures: pictures,
        files: Enum.map(files, &elem(&1, 0)),
        removed: removed,
        shown_links: shown_links(assigns.links)
      )

    ~H"""
    <div class={["flex flex-col gap-1.5", role_align(@role)]}>
      <p :if={@author} class="flex items-center gap-2 text-note font-semibold text-text-primary">
        <.aqua :if={@aqua} class="-my-1 h-7 w-7" />
        <.worn_face :if={@member} name={@member} class="-my-1 h-7 w-7" />
        <span>{@author}</span>
        <span :if={@at} class="text-label font-normal text-text-muted">
          <.local_time at={@at} clock />
        </span>
      </p>
      <div class={["break-words text-read", role_class(@role)]} data-role={@role}>
        <%= if @role == "assistant" do %>
          <div
            id={@id}
            phx-hook={if @growing, do: "WritingContent", else: "MarkdownContent"}
            phx-update="ignore"
            data-raw-content={@display_content}
            data-size={@growing && byte_size(@display_content)}
            class="prose max-w-[60ch]"
          >
          </div>
        <% else %>
          <span class="whitespace-pre-wrap"><.sentence
            text={@display_content}
            route={if @role in ["system", "ended"], do: @athanor_route}
          /></span>
          <span :if={@words} id={@id <> "-words"} class="block whitespace-pre-wrap">{@words}</span>
        <% end %>
        <div :if={@pictures != []} class="mt-2 flex flex-wrap gap-2">
          <%= for {a, large} <- @pictures do %>
            <button
              type="button"
              phx-click={open_large(large)}
              aria-label={"Open #{a["filename"]} large"}
              class="block min-h-6 rounded-lg hover:opacity-90"
            >
              <img
                src={@attachment_href.(a)}
                alt={a["filename"]}
                loading="lazy"
                class="max-h-48 max-w-full rounded-lg"
              />
            </button>
            <div id={large} class="hidden">
              <div
                role="dialog"
                aria-modal="true"
                aria-label={a["filename"]}
                phx-click={close_large(large)}
                class="fixed inset-0 z-50 flex flex-col items-center justify-center gap-2 bg-scrim/85 p-4"
              >
                <img
                  src={@attachment_href.(a)}
                  alt={a["filename"]}
                  class="max-h-[90%] max-w-full object-contain"
                />
                <%!-- Escape is bound here, where opening puts the focus:
                      LiveView reads a key binding from the key's own
                      target, never from an ancestor. --%>
                <button
                  id={"#{large}-close"}
                  type="button"
                  phx-keydown={close_large(large)}
                  phx-key="Escape"
                  class="btn min-h-11 rounded-full bg-surface-raised px-5 font-semibold text-text-primary"
                >
                  Close
                </button>
              </div>
            </div>
          <% end %>
        </div>
        <div :if={@files != []} class="mt-2 flex flex-wrap gap-2">
          <%= for a <- @files do %>
            <a
              :if={@attachment_href && a["stored_name"]}
              href={@attachment_href.(a)}
              download={a["filename"]}
              class={button_class("secondary")}
            >
              <.icon name="document" /> {a["filename"]}
            </a>
            <span
              :if={!(@attachment_href && a["stored_name"])}
              class="inline-flex min-h-11 items-center gap-2 rounded-lg border border-border-default bg-surface-raised px-3.5 text-note text-text-secondary"
            >
              <.icon name="document" /> {a["filename"]}
            </span>
          <% end %>
        </div>
        <div :if={@removed != []} class="mt-2 flex flex-wrap gap-2">
          <span
            :for={a <- @removed}
            data-removed
            class="inline-flex min-h-9 items-center rounded-lg bg-surface-base px-3 text-label text-text-secondary"
          >
            {a["filename"]} was removed
          </span>
        </div>
        <div :if={@shown_links != []} class="mt-1 flex flex-col items-start gap-0.5">
          <a
            :for={link <- @shown_links}
            href={link.url}
            target="_blank"
            rel="noopener noreferrer"
            class="inline-flex min-h-6 items-center text-label text-text-primary underline hover:text-text-secondary break-all"
          >
            {link.title}
          </a>
        </div>
      </div>
    </div>
    """
  end

  # The large view opens over the page with the focus on its Close, and
  # gives the focus back to the picture when it closes.
  defp open_large(large) do
    JS.push_focus()
    |> JS.remove_class("hidden", to: "##{large}")
    |> JS.focus(to: "##{large}-close")
  end

  defp close_large(large), do: JS.add_class("hidden", to: "##{large}") |> JS.pop_focus()

  # A file that is not stored, or of a type that is no picture, is a chip.
  defp picture?(a, href),
    do: href != nil and is_binary(a["stored_name"]) and Prism.Frames.picture?(a["media_type"])

  # A link is drawn only as an http or https address with a host: anything
  # else (`javascript:`, `data:`) is not a link a post may carry. Its title
  # is the author's, or the address itself.
  defp shown_links(links) when is_list(links) do
    for %{"url" => url} = link <- links,
        is_binary(url),
        %URI{scheme: scheme, host: host} <- [URI.parse(url)],
        scheme in ["http", "https"] and is_binary(host) and host != "" do
      title = link["title"]
      %{url: url, title: if(is_binary(title) and String.trim(title) != "", do: title, else: url)}
    end
  end

  defp shown_links(_), do: []

  attr :text, :string, required: true
  attr :route, :any, required: true

  # A line's text, its "Aqua page" the link to that page where `route`
  # names whose.
  defp sentence(assigns) do
    parts =
      if assigns.route,
        do: String.split(assigns.text, "Aqua page", parts: 2),
        else: [assigns.text]

    assigns = assign(assigns, before: hd(parts), rest: List.first(tl(parts)))

    ~H"""
    {@before}<.link
      :if={@rest}
      navigate={PrismWeb.Focus.path(@route, "/aqua")}
      data-test="aqua-page-link"
      class="inline-block min-h-6 text-text-primary underline hover:text-text-secondary"
    >Aqua page</.link>{@rest}
    """
  end

  attr :id, :string, required: true
  attr :dom, :string, required: true
  attr :reply, :map, required: true
  attr :athanor_route, :any, required: true

  # A crew member's reply, by its member and outcome. A reply cut short
  # says where the whole of it is: the member's thread. One that is not
  # done is CYFR's sentence of how the member's turn ended (`role_of/1`).
  defp reply(assigns) do
    assigns =
      assigns
      |> assign(:payload, Threads.payload(assigns.reply))
      |> assign(:role, role_of(assigns.reply))

    ~H"""
    <div id={@id}>
      <.message_bubble
        id={@dom <> "-msg-" <> @reply.id}
        role={@role}
        content={@reply.content}
        author={"#{agent_name(@reply.sent_by)} · #{outcome_words(@reply.outcome)}"}
        member={@reply.sent_by}
        attachments={attachments(@reply)}
        attachment_href={&attachment_path(@athanor_route, @reply.id, &1["stored_name"])}
        athanor_route={@athanor_route}
        links={@payload["links"] || []}
      />
      <button
        :if={@payload["truncated"] == true and is_binary(@payload["from_thread"])}
        type="button"
        phx-click="open_thread"
        phx-value-id={@payload["from_thread"]}
        class="min-h-6 px-1 text-label text-text-primary underline hover:text-text-secondary"
      >
        The whole answer is in {agent_name(@reply.sent_by)}'s thread
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :msg, :map, required: true
  attr :work, :any, required: true
  attr :author, :string, default: nil
  attr :athanor_route, :any, required: true

  # A workspace thread's pointer or report: the post as it was written, then
  # its thread's state as it is now, its title as it is now where its Aqua
  # renamed it since the post, and Open, or that it is gone.
  defp work_card(assigns) do
    payload = Threads.payload(assigns.msg)

    assigns =
      assigns
      |> assign(:payload, payload)
      |> assign(:retitled, retitled(assigns.msg, assigns.work, payload))

    ~H"""
    <div id={@id <> "-card"}>
      <.message_bubble
        id={@id}
        role={role_of(@msg)}
        content={@msg.content}
        author={@author}
        attachments={attachments(@msg)}
        attachment_href={&attachment_path(@athanor_route, @msg.id, &1["stored_name"])}
        athanor_route={@athanor_route}
        links={@payload["links"] || []}
      />
      <div class={["mt-0.5 flex items-center gap-2 px-1 text-label", role_align_row(role_of(@msg))]}>
        <%= case @work do %>
          <% %{id: id, state: state} -> %>
            <span :if={@retitled} id={@id <> "-title"} class="min-w-0 truncate text-text-secondary">
              {@retitled}
            </span>
            <%!-- A job still open says it is at work only while a turn runs
                  in it. --%>
            <span
              :if={state != "open" or @work.working}
              id={@id <> "-state"}
              data-state={state}
              class="text-text-secondary"
            >
              {work_state(state)}
            </span>
            <span :if={@work.unread > 0} class="text-text-muted">· {@work.unread} new</span>
            <button
              id={@id <> "-open"}
              type="button"
              phx-click="open_thread"
              phx-value-id={id}
              class="min-h-6 text-text-primary underline hover:text-text-secondary"
            >
              Open
            </button>
          <% _gone -> %>
            <span id={@id <> "-state"} class="text-text-muted">
              This workspace thread was deleted
            </span>
        <% end %>
      </div>
    </div>
    """
  end

  # An answer as a canvas's message shows it: the choices picked, then
  # the words.
  defp answered(labels, words) do
    picked = if labels in [nil, []], do: nil, else: "Chose " <> quoted(labels)
    Enum.join(Enum.reject([picked, words], &(&1 in [nil, ""])), "\n")
  end

  defp quoted(labels), do: Enum.map_join(labels, ", ", &"«#{&1}»")

  # The head of one act of a canvas's message, in the person's words.
  defp acted(%{"act" => "answer", "title" => title}), do: "You answered «#{title}»"
  defp acted(%{"act" => "dismiss", "title" => title}), do: "You dismissed «#{title}»"
  defp acted(%{"title" => title}), do: "You changed «#{title}»"

  attr :id, :string, required: true
  attr :acts, :list, required: true

  # A canvas's message to Aqua, in the server's voice, drawn from the acts
  # its payload lists, the data Aqua's words were made from: under the
  # canvas that sent them, each entry naming its own when they came from
  # more than one, each card with what was picked or set, each field by
  # itself, a `params` as submitted, a value past the cut cut with its
  # whole size told.
  defp canvas_send(assigns) do
    names = assigns.acts |> Enum.map(&canvas_name/1) |> Enum.uniq()

    assigns =
      assigns
      |> assign(:from, Enum.join(names, ", "))
      |> assign(:each?, length(names) > 1)

    ~H"""
    <div id={@id} class="flex flex-col items-start">
      <span class="mb-0.5 px-1 text-label text-text-muted">From {@from}</span>
      <div class={[
        "max-w-[85%] space-y-2 rounded-lg px-3 py-1.5 text-note break-words",
        role_class("server")
      ]}>
        <div
          :for={{act, n} <- Enum.with_index(@acts)}
          id={@id <> "-act-" <> Integer.to_string(n)}
          class="space-y-1"
        >
          <%!-- What the person did, by the card's title as they read it,
                never its key; the words as they wrote them, nothing of
                this template's own spacing in a line kept as written. --%>
          <p class="text-label text-status-info">
            {acted(act)}<span
              :if={@each?}
              id={@id <> "-act-" <> Integer.to_string(n) <> "-canvas"}
            > · {canvas_name(act)}</span>
          </p>
          <%= case act["act"] do %>
            <% "answer" -> %>
              <p class="whitespace-pre-wrap [overflow-wrap:anywhere]" phx-no-format>{answered(act["labels"], act["words"])}</p>
            <% "dismiss" -> %>
              <p>Dismissed</p>
            <% _change -> %>
              <div
                :for={{field, shown, size} <- set_shown(act["set"])}
                id={@id <> "-act-" <> Integer.to_string(n) <> "-" <> field}
              >
                <span class="text-label text-status-info">{field}</span>
                <pre class="whitespace-pre-wrap font-mono text-label [overflow-wrap:anywhere]">{shown}</pre>
                <span :if={size} class="text-label text-status-info">cut, {size} bytes in all</span>
              </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # The acts of a canvas's message to Aqua: a post in the server's voice
  # whose payload lists them.
  defp canvas_acts(%{kind: "text", author: @system_author} = msg) do
    case Threads.payload(msg)["card_send"] do
      %{"acts" => acts} when is_list(acts) -> Enum.filter(acts, &is_map/1)
      _none -> []
    end
  end

  defp canvas_acts(_msg), do: []

  # The canvas an act of a message came from, by name.
  defp canvas_name(act) do
    case Prima.EntryRef.parse(act["canvas"] || "") do
      {:ok, %{name: name}} -> name
      _unnamed -> "a canvas"
    end
  end

  # Each field a change set, by itself, as it reads: a `params` as JSON,
  # a cleared one or text said so; each cut at `@cut` bytes, with its whole
  # size when it was.
  defp set_shown(set) when is_map(set) do
    for field <- ~w(title text params), Map.has_key?(set, field) do
      set_to = set[field]

      value =
        cond do
          Prima.Card.cleared?(field, set_to) -> "cleared"
          field == "params" -> PrismWeb.DisplayHelpers.format_json(Jason.encode!(set_to))
          true -> to_string(set_to)
        end

      if byte_size(value) > @cut,
        do: {field, cut(value), byte_size(value)},
        else: {field, value, nil}
    end
  end

  defp set_shown(_set), do: []

  # The longest prefix within `@cut` bytes that ends where a character
  # does.
  defp cut(value) do
    value
    |> binary_part(0, @cut)
    |> String.chunk(:valid)
    |> Enum.take_while(&String.valid?/1)
    |> Enum.join()
  end

  # The line a stopped turn leaves, by who stopped it: the person looking
  # or another person. Recovery leaves its line only on a turn it takes
  # over and carries on (`Aqua.Runner.RecoveryTable`), so that line says
  # the restart happened, never that the turn stopped. A row that names
  # none is drawn in its own words.
  defp shown_content(%{kind: "turn_aborted"} = row, members, ctx) do
    case Threads.payload(row) do
      %{"stopped_by" => user_id} when is_binary(user_id) ->
        stopped_by(members, user_id, ctx)

      %{"restarted" => true} ->
        "CYFR restarted during this turn."

      _other ->
        row.content
    end
  end

  defp shown_content(row, _members, _ctx), do: shown_content(row)

  defp stopped_by(_members, user_id, %{user_id: user_id}), do: "You stopped this turn."

  defp stopped_by(members, user_id, ctx),
    do: "#{label_for(members, user_id, ctx)} stopped this turn."

  # The person's act on a card shows what they did; any other row its
  # text.
  defp shown_content(%{kind: "text", sent_by: "person"} = row) do
    case Threads.payload(row) do
      %{"card" => %{"act" => _} = act} = payload -> did(act, payload["card_as_read"] || %{})
      _ -> row.content
    end
  end

  defp shown_content(row), do: row.content

  @doc """
  The titles of the cards `row`'s line names by their keys, read into
  `titles` (`%{thread_id => %{seq => title}}`) when the line names one it
  does not hold: a line is drawn with each card's title in place of its
  key (`line/1`'s `titles`), which no canvas shows. A read that fails
  leaves the keys as written.
  """
  @spec card_titles(map(), Sanctum.Context.t(), map()) :: map()
  def card_titles(titles, ctx, %{thread_id: thread_id, content: content} = row)
      when is_binary(thread_id) and is_binary(content) do
    held = Map.get(titles, thread_id, %{})

    if agent_text?(row) and Enum.any?(Prima.Card.keys_in(content), &(not is_map_key(held, &1))) do
      case Aqua.card_titles(ctx, thread_id) do
        %{} = read -> Map.put(titles, thread_id, read)
        nil -> titles
      end
    else
      titles
    end
  end

  def card_titles(titles, _ctx, _row), do: titles

  defp agent_text?(row), do: row.kind == "text" and row.sent_by != @person

  # A line an agent wrote, each card it names by its key named by its
  # title; a key of no card read stays as written.
  defp named(content, %{thread_id: thread_id} = row, titles) when is_binary(content) do
    if agent_text?(row),
      do: Prima.Card.titled(content, Map.get(titles, thread_id, %{})),
      else: content
  end

  defp named(content, _row, _titles), do: content

  # The person's own act on a card, as their post reads: what they picked
  # or wrote, that they dismissed it, or what their change set.
  defp did(%{"act" => "answer"} = act, as_read) do
    picked = if act["labels"] in [nil, []], do: nil, else: "You chose " <> quoted(act["labels"])

    case Enum.reject([picked, act["words"]], &(&1 in [nil, ""])) do
      [] -> "You answered «#{as_read["title"]}»"
      said -> Enum.join(said, "\n")
    end
  end

  defp did(%{"act" => "dismiss"}, as_read), do: "You dismissed «#{as_read["title"]}»"

  defp did(%{"act" => "change"} = act, as_read) do
    set = act["set"] || %{}

    said =
      for field <- ~w(title text params), Map.has_key?(set, field) do
        case {field, set[field]} do
          {"title", title} -> "Title: " <> title
          {"text", ""} -> "Text cleared"
          {"text", text} -> "Text: " <> text
          {"params", _params} -> "Its params"
        end
      end

    Enum.join(["You changed «#{as_read["title"]}»" | said], "\n")
  end

  defp did(_act, _as_read), do: "You acted on a card"

  defp role_align_row("user"), do: "justify-end"
  defp role_align_row(_role), do: "justify-start"

  # What a row is on the tape, as `Aqua.Tape` announces it: a request to a
  # crew member, a reply to one, or neither.
  defp crew(%{reply_to: id}) when is_binary(id), do: :reply
  defp crew(row), do: if(Aqua.request?(row), do: :request)

  # How a request stands as a person reads it: pending, then the outcome
  # of the reply that resolved it; answered, when that reply cannot be
  # read; stopped, when the person's stop ended it (`expired`), as a
  # stopped workspace thread reads.
  defp request_state(%{outcome: outcome}) when is_binary(outcome), do: outcome_words(outcome)
  defp request_state(%{status: "answered"}), do: "answered"
  defp request_state(%{status: "expired"}), do: "stopped"
  defp request_state(_pending), do: "pending"

  # A crew job's outcome (`Prima.OutboxRecord.reply_outcomes/0`) as a
  # person reads it.
  defp outcome_words("uncertain"), do: "outcome unknown"
  defp outcome_words(outcome), do: outcome

  # The crew threads a delete takes with the thread, as the menu's Delete
  # names them in its question.
  defp crew_threads([_thread]), do: ""
  defp crew_threads([_thread, _crew]), do: " and its crew thread"
  defp crew_threads(threads), do: " and its #{length(threads) - 1} crew threads"

  # What a delete could not confirm stopped, under the owner's labels.
  defp unconfirmed_sentence(turns) do
    label = &Prima.Operation.label(Sanctum.Catalog.words("thread.delete"), &1)
    count = if length(turns) == 1, do: "1 turn", else: "#{length(turns)} turns"
    "#{label.("deleted")}. #{label.("not_stopped")}: #{count}; its work may still be running."
  end

  # A delete's word of work it could not confirm stopped outlives the one
  # turn to another thread that the delete itself causes, then goes.
  defp carry_after_delete(socket) do
    case socket.assigns.after_delete do
      nil -> socket
      said -> socket |> put_flash(:error, said) |> assign(:after_delete, nil)
    end
  end

  # A field of a tool's answer, which a call through the gate gives with
  # string keys and a direct one with atom keys.
  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  # A line as the owner of a paste describes it (`t:Sanctum.Catalog.line/0`).
  defp pasted_line({:file, name, _size}), do: name
  defp pasted_line(words), do: words

  # What a paste did, by the owner's counts (`thread.aloud`): lines said
  # now, lines a paste sent again found already there.
  defp pasted(_said, 0, chat), do: "Pasted onto #{chat} — attributed to you."
  defp pasted(0, 1, chat), do: "That line is already on #{chat}; nothing new was posted."
  defp pasted(0, _there, chat), do: "Those lines are already on #{chat}; nothing new was posted."

  defp pasted(said, there, chat),
    do:
      "Pasted #{said} onto #{chat} — attributed to you; #{there} " <>
        "#{if there == 1, do: "was", else: "were"} already there."

  # The room a crew thread works under, by its one name: its title (a
  # daily thread's is its day in words).
  defp room_name(%{title: title}) when is_binary(title), do: title
  defp room_name(_none), do: "its thread"

  # Who sent a line: a person as the console names them, an agent by
  # `agent_name/1`.
  defp speaker(%{sent_by: @person, author: author}, members, ctx),
    do: label_for(members, author, ctx)

  defp speaker(%{sent_by: agent}, _members, _ctx), do: agent_name(agent)

  defp aqua?(%{kind: "opening"} = msg), do: not asked_through?(msg) and souls?(msg)
  defp aqua?(msg), do: souls?(msg)

  @doc """
  The crew member a line is of, whose face heads it: the one that wrote
  it, or the one a request asks. Nil for anyone else's.
  """
  @spec member(map()) :: String.t() | nil
  def member(row) do
    cond do
      crew(row) == :request -> row.addressee
      row.author != @agent_author or row.sent_by == @person -> nil
      Prima.AgentRef.soul?(row.sent_by) -> nil
      true -> row.sent_by
    end
  end

  defp souls?(%{author: @agent_author, sent_by: name}), do: Prima.AgentRef.soul?(name)
  defp souls?(_msg), do: false

  defp agent_name(name) do
    if Prima.AgentRef.soul?(name), do: "Aqua", else: name
  end

  # The chat a line's question was asked beside, among those it may be
  # pasted onto, or nil.
  defp beside_chat(msg, paste_to) do
    case Map.get(msg, :beside) do
      id when is_binary(id) -> Enum.find(paste_to, &(shared_id(&1) == id))
      _none -> nil
    end
  end

  # Every other chat a line may be pasted onto.
  defp other_chats(msg, paste_to) do
    case beside_chat(msg, paste_to) do
      nil -> paste_to
      chat -> List.delete(paste_to, chat)
    end
  end

  # A line the person may say aloud: their own, or their assistant's in
  # their own athanor — the same rule `Aqua.Aloud` enforces, shown here so
  # the button is offered only where the verb would accept it. Whether this
  # is the person's own athanor is read once at mount (`:own?`).
  defp sayable?(%{kind: "text", author: author}, %{user_id: author}, _own?), do: true
  defp sayable?(%{kind: "text", author: @agent_author}, _ctx, own?), do: own?
  defp sayable?(_msg, _ctx, _own?), do: false

  # Hidden, and taking no press, until the line is hovered or reached by
  # keyboard or its list of chats is open; there is no hover to reach it by
  # on a narrow screen, so there it always shows.
  defp aloud_button_class do
    "md:not-group-hover/aloud:not-group-focus-within/aloud:not-group-has-[details[open]]/aloud:opacity-0 " <>
      "md:not-group-hover/aloud:not-group-focus-within/aloud:not-group-has-[details[open]]/aloud:pointer-events-none " <>
      "min-h-6 text-label text-text-muted hover:text-text-secondary px-1"
  end

  @doc """
  The one rule of what the pane draws, as a row lands and when the thread
  is opened: a post, a line of the server's to the thread's Aqua
  (`Aqua.Nudge`), which is drawn as the server's and is no post, the line
  a stopped turn leaves (`turn_aborted`), and a pack or a share a turn
  offered, drawn as a card under its turn. What else a turn writes
  for itself, its calls, their results and its compaction, is none.
  """
  @spec drawn?(map()) :: boolean()
  def drawn?(row), do: row.kind in drawn_kinds() or proposal?(row)

  # A model's call's result that offers a pack from a GitHub repository,
  # which holds `repo`, or a tincture's share, with a chat or with
  # everyone (`Aqua.Loop`). A page offers nothing: only a turn's own call
  # does.
  defp proposal?(row), do: proposal(row) != nil

  defp pack_offer?(row), do: match?(%{"repo" => _}, proposal(row))

  defp share_offer?(row), do: match?({:ok, _offer}, Aqua.share_offer(proposal(row)))

  defp proposal(%{kind: "tool_result"} = row) do
    proposal = Threads.payload(row)["proposal"]

    case {Aqua.share_offer(proposal), proposal} do
      {{:ok, _offer}, offer} ->
        offer

      {:error,
       %{"pack" => pack, "owner" => owner, "repo" => repo, "ref" => ref, "folder" => folder}}
      when is_binary(pack) and is_binary(owner) and is_binary(repo) and is_binary(ref) and
             is_binary(folder) ->
        proposal

      _none ->
        nil
    end
  end

  defp proposal(_row), do: nil

  # A question whose row moved is no longer being answered from here.
  defp answered_question(socket, %{kind: "question", id: id}),
    do: assign(socket, :answering, MapSet.delete(socket.assigns.answering, id))

  defp answered_question(socket, _row), do: socket

  defp answer_question(socket, row_id, params, typed) do
    case question_args(params, typed, socket.assigns.time_zone) do
      {:ok, answer} ->
        args = Map.merge(%{"thread" => socket.assigns.thread.id, "question" => row_id}, answer)
        socket = assign(socket, :answering, MapSet.put(socket.assigns.answering, row_id))

        case PrismWeb.Ops.call_tool(socket.assigns.context, "thread.reply", args) do
          {:ok, _replied} ->
            {:noreply, socket}

          {:error, reason} ->
            {:noreply,
             socket
             |> assign(:answering, MapSet.delete(socket.assigns.answering, row_id))
             |> put_flash(:error, error_message(reason))}
        end

      :error ->
        {:noreply, put_flash(socket, :error, "Choose or fill in an answer first.")}
    end
  end

  # An answer as the operation takes it, from what the question's buttons
  # and form sent: a choice, a decline, or the form's values by field, each
  # what was picked or `typed` at its place and read as its type says.
  defp question_args(%{"choice" => choice}, _typed, _zone)
       when is_binary(choice) and choice != "",
       do: {:ok, %{"choice" => choice}}

  defp question_args(%{"decline" => "true"}, _typed, _zone), do: {:ok, %{"decline" => true}}

  defp question_args(%{"asked" => asked} = params, typed, zone) when is_binary(asked) do
    picked = Map.get(params, "picked", %{})

    with {:ok, fields} when is_list(fields) <- Jason.decode(asked),
         form when form != %{} <- question_form(Enum.with_index(fields), picked, typed, zone) do
      {:ok, %{"form" => Jason.encode!(form)}}
    else
      _nothing_filled_or_no_form -> :error
    end
  end

  defp question_args(_params, _typed, _zone), do: :error

  defp question_form(fields, picked, typed, zone) do
    for {[name, type], at} <- fields,
        # Taken from a list, since a no is an answer and `for` drops a false.
        value <- [question_value(type, picked["#{at}"], blank(typed["#{at}"]), zone)],
        value != nil,
        into: %{},
        do: {name, value}
  end

  # A date and time as the box gives it, completed with its seconds and
  # this screen's own offset (`Cyfr.Day.stamp/2`); any other as its type
  # reads it.
  defp question_value("date-time", _picked, typed, zone) when is_binary(typed),
    do: Cyfr.Day.stamp(typed, zone)

  defp question_value("date-time", picked, typed, _zone),
    do: question_value("string", picked, typed)

  defp question_value(type, picked, typed, _zone), do: question_value(type, picked, typed)

  defp question_value("boolean", picked, _typed), do: picked == "true"
  # A picked option goes as it is, an empty value among them.
  defp question_value("enum", picked, typed), do: typed || picked

  defp question_value("enums", picked, typed) do
    case List.wrap(picked) ++ List.wrap(typed) do
      [] -> nil
      values -> values
    end
  end

  # A number that does not read goes as it was typed, for the program's
  # holder to refuse: never as a field left empty.
  defp question_value("number", _picked, typed) when is_binary(typed) do
    # A browser takes ".5" for a number, and `Float.parse/1` does not.
    case Float.parse(String.replace(typed, ~r/^(-?)\./, "\\g{1}0.")) do
      {number, ""} -> number
      _not_a_number -> typed
    end
  end

  defp question_value("integer", _picked, typed) when is_binary(typed) do
    case Integer.parse(typed) do
      {number, ""} -> number
      _not_a_number -> typed
    end
  end

  defp question_value("string", _picked, typed), do: typed
  defp question_value(_type, _picked, _typed), do: nil

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value

  defp drawn_kinds, do: Threads.post_kinds() ++ ["nudge", "turn_aborted", "question"]

  # The calls of the running turn that still run: one that ended is gone
  # from the strip at once, not at the turn's end.
  defp running_calls(partials),
    do: Enum.filter(Aqua.stream_activity(partials), &(&1.status == :running))

  defp role_of(%{kind: "error"}), do: "error"
  # The server's lines: a note, a nudge, and the line a stopped turn leaves.
  defp role_of(%{kind: kind}) when kind in ["system", "nudge", "turn_aborted"], do: "system"
  # A workspace thread's opening is its person's where they wrote it or
  # Aqua wrote down their ask; one Aqua opened of its own is Aqua's.
  defp role_of(%{kind: "opening", sent_by: @person}), do: "user"

  defp role_of(%{kind: "opening"} = msg),
    do: if(asked_through?(msg), do: "user", else: role_of(%{msg | kind: "text"}))

  defp role_of(%{author: @agent_author} = msg),
    do: if(ended?(msg), do: "ended", else: "assistant")

  # The server's report that a workspace thread could not run, its own
  # closing word: CYFR's sentence, drawn as text.
  defp role_of(%{kind: "report", author: @system_author}), do: "ended"

  # A post in the server's voice: a schedule's line, or a canvas's message,
  # never the person's.
  defp role_of(%{kind: "text", author: @system_author}), do: "server"

  defp role_of(_), do: "user"

  # An agent's row of a turn that ended short of done, a crew member's
  # reply that is not done or a workspace thread's error report: CYFR's
  # sentence and the words of the program it carries, drawn as text
  # (`message_bubble/1`'s "ended"), never as the agent's Markdown.
  defp ended?(%{reply_to: id, outcome: outcome}) when is_binary(id), do: outcome != "done"
  defp ended?(%{kind: "report"} = msg), do: Threads.payload(msg)["outcome"] == "error"
  defp ended?(_msg), do: false

  # The schedule whose fire a row is, by its name: a text row in the
  # server's voice that names it.
  defp fired_by(%{kind: "text", author: @system_author} = msg) do
    case Threads.payload(msg)["schedule"] do
      %{"name" => name} when is_binary(name) -> name
      _none -> nil
    end
  end

  defp fired_by(_msg), do: nil

  defp notice?(%{kind: "nudge"}), do: true
  defp notice?(msg), do: is_map(Threads.payload(msg)["nudge"])

  # A workspace thread's own report, its closing word, written in the
  # thread itself (`Arca.TurnStorage.report_workspace/4`): no Open, since
  # the person stands in it, and the files it names drawn from the posts
  # that hold them. A report on a daily thread, of an earlier release,
  # names its workspace thread and is a card (`card?/1`).
  defp closing?(%{kind: "report", workspace_id: nil}), do: true
  defp closing?(_msg), do: false

  defp closing_label(msg) do
    case Threads.payload(msg)["outcome"] do
      "error" -> "Aqua could not run this"
      _done -> "Report"
    end
  end

  defp closing_files(msg), do: Threads.payload(msg)["files"] || []

  # The post a file the report names is stored under: its own ref says.
  defp closing_post(msg, ref), do: ref["message_id"] || msg.id

  # A workspace thread's pointer, whose post is the title it was written
  # with, and its report, which names the thread by the title it has now,
  # or by the one it kept once the thread is gone.
  defp work_label(%{kind: "pointer"}, _work), do: "Workspace thread"
  defp work_label(%{kind: "report"}, %{title: title}), do: "Report · #{title}"
  defp work_label(%{kind: "report"} = msg, _gone), do: "Report · #{Threads.payload(msg)["title"]}"

  # The title a workspace thread has now, where it is not the one its
  # pointer was written with.
  defp retitled(%{kind: "pointer"}, %{title: title}, %{"title" => written})
       when title != written,
       do: title

  defp retitled(_msg, _work, _payload), do: nil

  # A schedule's line names its schedule; a nudge, a workspace thread's
  # (`kind: "nudge"`) or a canvas change's (a text row naming its
  # `nudge`), is CYFR's note to the person's Aqua, never anyone's words.
  defp author_label(%{author: @system_author} = msg, _members, _ctx) do
    cond do
      name = fired_by(msg) -> "Schedule · #{name}"
      notice?(msg) -> "CYFR's notice to Aqua"
      true -> nil
    end
  end

  defp author_label(%{kind: kind}, _members, _ctx) when kind in ["error", "system"],
    do: nil

  # A copy of an assistant's line is the person's, and says so.
  # An opening Aqua wrote down from a person's line names them first; one
  # Aqua opened of its own is Aqua's.
  defp author_label(%{kind: "opening", sent_by: agent} = msg, members, ctx)
       when agent != @person do
    case {asked_through?(msg), Threads.payload(msg)["asked_by"]} do
      {true, asker} when asker == ctx.user_id ->
        "You, through #{agent_name(agent)}"

      {true, asker} when is_binary(asker) ->
        "#{label_for(members, asker, ctx)}, through #{agent_name(agent)}"

      _own ->
        agent_name(agent)
    end
  end

  defp author_label(msg, members, ctx) do
    PrismWeb.People.credit(
      speaker(msg, members, ctx),
      Threads.payload(msg)["shared_agent"] == true
    )
  end

  # Whether an opening an agent wrote is a person's ask written down: its
  # envelope says the line it was written from was theirs
  # (`Aqua.Providers.Workspace`).
  defp asked_through?(msg), do: match?(%{"from" => %{"by" => "person"}}, Threads.payload(msg))

  # A member from the labels read at mount; anyone since gone by the same
  # rule.
  defp label_for(members, user_id, ctx) when is_binary(user_id) do
    Map.get(members, user_id) || PrismWeb.People.label(user_id, ctx)
  end

  defp label_for(_members, _user_id, _ctx), do: nil

  # Whether the running turn is for someone other than the person looking,
  # who is the one named.
  defp asker?(user_id, ctx), do: is_binary(user_id) and user_id != ctx.user_id

  defp role_align("user"), do: "items-end"
  defp role_align(_), do: "items-start"

  # The person's words stand in a bubble at the right; Aqua's are the page's
  # own text; anything else says on its ground what it is.
  defp role_class("user"), do: bubble_class()

  defp role_class("assistant"), do: "w-full text-text-primary"

  defp role_class("error"),
    do: "max-w-[92%] rounded-lg bg-error-surface px-4 py-2.5 text-status-error"

  defp role_class("server"),
    do: "max-w-[92%] rounded-lg bg-surface-base px-4 py-2.5 text-text-primary"

  defp role_class("system"),
    do: "max-w-[92%] rounded-lg bg-surface-base px-4 py-2.5 text-text-secondary"

  defp role_class(_), do: "max-w-[92%] rounded-lg bg-surface-base px-4 py-2.5 text-text-primary"
end
