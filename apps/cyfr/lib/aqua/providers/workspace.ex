# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.Workspace do
  @moduledoc """
  The `workspace` tool: workspace threads, the second tier of the
  person's threads. A daily thread is where the person talks to Aqua; a
  workspace thread is one Aqua opens for one piece of work, which the soul
  works in turns of that thread. Nothing of it is written on a daily
  thread: the person finds it in their list, and the daily thread's Aqua
  reads how it stands when asked (`list`, and `thread.events` and
  `card.read` naming it).

    * `open` opens one, or sends a further ask to one, from a daily
      thread: in one transaction the thread, its opening (the envelope:
      the ask, who asked, the post that asked, the daily thread's posts
      it refers to, the files it carries, copied into it, the scrolls it
      names, read as they are now (`Aqua.Crew.scrolls/3`), whether its
      browser work is kept apart, the crew member a new thread's Aqua runs
      on where one is named (`Aqua.Tape.thread_member/2`), its title), a new thread carrying those of
      the call's tags (`Aqua.Crew.parse_tags/2`) that a workspace thread of
      the person's, not archived, carries already (the others are left out
      and the answer's note names them: a tag nobody asked for would stand
      as a heading over one thread), and the `workspace_open` record
      whose delivery starts the soul's turn there
      (`Arca.TurnStorage.open_workspace/2`, `Aqua.Crew`). It answers the
      thread's id at once, with its title, its tags, its state and the canvas that
      draws it (`Aqua.ThreadList.canvas/2`): the person's default for a
      new thread, and for a further ask the one its Aqua named, if it named
      one; nil when that read fails, since the thread is open whatever it
      answers. The calling turn goes on, as `crew.ask`'s does. A thread asked again is new work there, whatever its state, and keeps its title and its tags.
      It moves nobody's screen: the thread stands in the person's list,
      and on Aqua's road the daily turn's person is offered a link to it
      under the daily thread (`ui.thread.show`'s, `Aqua.Intents`), a
      broadcast to their panes there that nothing keeps.
    * `report` is the soul's there: from a turn of the workspace thread
      it reports, under that turn's fence, `done` (with what worked and
      what did not in its summary), naming files of the thread's posts,
      which the thread becomes once nothing else it accepted remains to
      run and no card of it waits on its person, and reads done only
      while no task card of it stands open: its answer names the ones
      that do, for the turn to go on with. The report is a row of the
      thread itself, its closing word, where the person reads it with
      the files it names (`Arca.TurnStorage.report_workspace/4`); nothing
      of it reaches a daily thread. The host makes the other moves, and
      alone says a thread is `stopped` or in `error`
      (`Arca.TurnStorage`'s "Workspace threads").
    * `canvas` names a workspace thread's canvas, its title, its tags, the
      crew member its Aqua runs on from its next turn
      (`Aqua.Crew.parse_member/4`; the person's own road is
      `thread.runs_on`) or any of them, in one write under the calling turn's fence
      (`Arca.ThreadStorage.name_workspace/4`): the canvas an installed
      tincture whose manifest carries the canvas block, named without a
      version, whose grant the person is asked for when the thread is
      shown; the title held to the open's rule (`Aqua.Crew.parse_title/2`),
      a title left out left as it is and a blank one refused; the
      tags held to their rule, left out left as they are and an
      empty list clearing them. A
      thread whose row names no canvas draws the person's default for
      workspace threads. It answers the thread, its title, its tags and
      its canvas.
    * `list` answers the records a view reads (`records/1`).

  ## Who calls

  `open` takes two callers, told apart by the plane the call is on, never
  by what its arguments say. In a chain (the guest plane) it is a turn of
  the soul in a daily thread, found from the lineage the gate stamps
  (`Aqua.Tape.calling_turn/2`): its person asked, its turn's opening
  message is the post that asked (the envelope's `from` says `"by"
  "person"` where that line is a person's, so the opening is their ask
  written down; from a schedule's fire or another line it is the soul's
  own), and the refs and files are that daily
  thread's posts. A turn of any other agent, of a crew member or of any
  other kind of thread is refused `:not_addressable`. Outside a chain it
  is the person's own interactive session (`consent: :interactive`),
  naming posts or files of a daily thread of their athanor, the newest
  post of which asked, and that daily thread, or none and no daily
  thread: an opening with no posts is the person's own words, written
  for this thread alone (New in Aqua's panel, `PrismWeb.ThreadPaneLive`),
  and its envelope names no asking post. A new thread the person opens with no title is
  titled by the first line of their ask (`Aqua.Crew.title_from/1`).
  The person's opening keeps the zone of the screen it
  was written on (`time_zone`), as their line does; an unknown zone is
  none, and Aqua's road names none, its asking line keeping its own. `report` is a chain's only, from a turn of the workspace
  thread it reports. `canvas` is a chain's only, the soul's own turn
  under its person (`Arca.TurnStorage.own_turn/3`): from a daily thread
  for a workspace thread it names, or from a workspace thread for itself;
  a crew member's turn, a page's call through a turn and a reagent's call
  are refused. `list` is the person's or any turn's.

  Every row read or written is the caller's athanor's: a thread, a post or
  a file of another athanor is not found.
  """

  @behaviour Prima.Provider

  alias Aqua.Tape
  alias Sanctum.Context

  # The most daily-thread posts an opening refers to.
  @refs_max 20
  @ask_max 32 * 1024
  # What Aqua reports of its work; `stopped` and `error` are the host's. A
  # thread waits on its person through a card or a turn that asks.
  @outcomes ~w(done)

  @impl true
  def service, do: "aqua"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    alias Prima.{Arg, Operation}

    file =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("message_id", :string, required: true),
           Arg.new("stored_name", :string, required: true)
         ]}
      )

    # `open` and `list` are the person's and a turn's; `report` is a
    # chain's only. Each answer is ids, states and the titles Aqua wrote,
    # the athanor's own.
    Operation.tool(
      [
        Operation.new(
          "workspace",
          "open",
          "Open workspace thread",
          [
            Arg.new("title", :string,
              description:
                "open: a short title for a new workspace thread, plain text on one line of at most #{Aqua.Crew.title_max()} characters; the person's own open may leave it out, and the first line of the ask names it",
              max: Aqua.Crew.title_max()
            ),
            tags_arg(
              "open: a new workspace thread's tags. A tag groups it with the person's other threads that carry it: give one they already use, and leave this out where none fits, since a tag none of them carries is not given. At most #{Aqua.Crew.tags_max()} of at most #{Aqua.Crew.tag_max()} characters each, on one line with no comma"
            ),
            Arg.new("ask", :string,
              required: true,
              description: "open: what the person asked, in their words (at most 32 KiB)",
              max: @ask_max
            ),
            Arg.new("workspace", :string,
              description:
                "open: an existing workspace thread to send this ask to, in place of a title"
            ),
            Arg.new("thread", :string,
              description:
                "open: the daily thread whose posts or files the person's own opening names, needed only with refs or attachments; a turn opens from its own"
            ),
            Arg.new("refs", {:array, Arg.new(nil, :string)},
              description:
                "open: up to #{@refs_max} ids of that daily thread's posts the work refers to, read as they are when the work starts; the person's own opening may name none, its ask then their words for this thread alone"
            ),
            Arg.new("attachments", {:array, file},
              description:
                "open: files of that daily thread's posts to carry into the workspace thread, each {message_id, stored_name}"
            ),
            Arg.new("scrolls", {:array, Arg.new(nil, :string)},
              description:
                "open: the full names of this athanor's scrolls the work is to follow, each its pack and its name like 'mine:research', handed over with the ask and read after it"
            ),
            Arg.new("apart", :boolean,
              description: "open: keep this work's browser apart from the person's other work"
            ),
            Arg.new("member", :string,
              description:
                "open: the crew member, by name, a new workspace thread's Aqua runs on; left out, the one Aqua runs on everywhere else"
            ),
            Arg.new("time_zone", :string,
              description:
                "open, the person's own: the time zone of the screen the ask was written on, such as Asia/Singapore, which the times it names are read in"
            )
          ],
          answers: [opened_answer()],
          kind: :write,
          planes: [:external, :in_chain],
          consent: :interactive
        ),
        Operation.new(
          "workspace",
          "report",
          "Report workspace thread",
          [
            Arg.new("outcome", :string,
              required: true,
              description: "report: done, the work is finished",
              enum: @outcomes
            ),
            Arg.new("summary", :string,
              required: true,
              description:
                "report: what worked and what did not, shown in this workspace thread as its closing word (at most 32 KiB)",
              max: @ask_max
            ),
            Arg.new("attachments", {:array, file},
              description:
                "report: files of this workspace thread's posts the report names, each {message_id, stored_name}"
            )
          ],
          answers: [reported_answer()],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new(
          "workspace",
          "canvas",
          "Name workspace thread's canvas",
          [
            Arg.new("workspace", :string,
              description:
                "canvas: the workspace thread to change, from a daily thread; a workspace thread's turn changes its own and names none"
            ),
            Arg.new("canvas", :string,
              description:
                "canvas: the canvas the thread is shown on, an installed tincture whose manifest carries the canvas block, named without a version like 't:local.canvas'"
            ),
            Arg.new("title", :string,
              description:
                "canvas: the thread's new title, plain text on one line of at most #{Aqua.Crew.title_max()} characters; left out, the title stays",
              max: Aqua.Crew.title_max()
            ),
            tags_arg(
              "canvas: the thread's tags, its whole new list, at most #{Aqua.Crew.tags_max()} of at most #{Aqua.Crew.tag_max()} characters each, on one line with no comma; left out, the tags stay, and an empty list clears them. Give a new tag, one no other thread of the person's carries, only when they ask for one in their own words"
            ),
            Arg.new("member", :string,
              description:
                "canvas: the crew member, by name, the thread's Aqua runs on from its next turn, an empty name for the one Aqua runs on everywhere else; left out, it stays. Change it only when the person asks"
            )
          ],
          answers: [named_answer()],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new("workspace", "list", "List workspace threads", [],
          answers: [workspaces_answer()],
          kind: :read,
          planes: [:external, :in_chain],
          consent: :interactive,
          recovery: :replay_safe
        )
      ],
      description:
        "Workspace threads: open one for a piece of real work from the daily thread, or send a further ask to one already open; the work goes on there, and nothing of it comes back to the daily thread by itself. report, from a turn of a workspace thread, says it is done, with what worked and what did not, shown in that thread as its closing word. canvas names the canvas a workspace thread is shown on, its title, its tags, the crew member its Aqua runs on or any of them: from a daily thread for the workspace thread it names, or from a workspace thread for itself. list names the workspace threads not archived, each with its tags, its state and how many of its posts the person has not seen.",
      title: "Workspace threads"
    )
  end

  # What workspace's actions answer, as their handlers build it below. No
  # word of an entry names an action: a view of the tool shows these to a
  # caller shown only some of its actions.
  defp text(name, opts \\ []), do: Prima.Arg.new(name, :string, [required: true] ++ opts)

  defp tags_field,
    do: Prima.Arg.new("tags", {:array, Prima.Arg.new(nil, :string)}, required: true)

  defp drawn_field(description),
    do: text("canvas", nullable: true, description: description)

  defp opened_answer do
    Prima.Arg.new(
      "opened",
      {:record,
       [
         text("workspace", description: "The workspace thread's id"),
         text("title"),
         tags_field(),
         text("state"),
         drawn_field("What draws the thread, null when that could not be read"),
         text("note")
       ]},
      description: "The workspace thread the ask went to"
    )
  end

  defp reported_answer do
    Prima.Arg.new(
      "reported",
      {:record, [text("workspace"), text("state"), text("note")]},
      description: "The workspace thread done"
    )
  end

  defp named_answer do
    Prima.Arg.new(
      "named",
      {:record,
       [
         text("workspace"),
         text("title"),
         tags_field(),
         drawn_field("Its own, null for the person's default"),
         text("member",
           nullable: true,
           description: "The crew member its Aqua runs on, null for the one it runs on elsewhere"
         )
       ]},
      description: "The workspace thread as now named"
    )
  end

  defp workspaces_answer do
    workspace =
      Prima.Arg.new(
        nil,
        {:record,
         [
           text("workspace"),
           text("title"),
           tags_field(),
           text("state"),
           text("opened_at", description: "ISO 8601"),
           text("last_activity", description: "ISO 8601"),
           Prima.Arg.new("unread", :integer, required: true),
           Prima.Arg.new("waits_on_you", :boolean, required: true)
         ]}
      )

    Prima.Arg.new(
      "workspaces",
      {:record,
       [
         Prima.Arg.new("workspaces", {:array, workspace}, required: true),
         Prima.Arg.new("count", :integer, required: true)
       ]},
      description: "The workspace threads not archived"
    )
  end

  # A workspace thread's tags, as an action takes them, bounded by their
  # rule alone (`Aqua.Crew.parse_tags/2`), which measures them as kept.
  defp tags_arg(description) do
    alias Prima.Arg

    Arg.new("tags", {:array, Arg.new(nil, :string)}, description: description)
  end

  @impl true
  def handle("workspace", %Context{} = ctx, %{"action" => "open"} = args), do: open(ctx, args)
  def handle("workspace", %Context{} = ctx, %{"action" => "report"} = args), do: report(ctx, args)
  def handle("workspace", %Context{} = ctx, %{"action" => "canvas"} = args), do: name(ctx, args)

  def handle("workspace", %Context{} = ctx, %{"action" => "list"} = args) do
    with :ok <- lister(ctx, args), {:ok, records} <- records(ctx) do
      {:ok, %{workspaces: Enum.map(records, &wire/1), count: length(records)}}
    end
  end

  def handle("workspace", _ctx, _args),
    do: {:error, {:invalid_argument, "workspace takes the action open, report, canvas or list"}}

  # ---------------------------------------------------------------------------
  # Opening
  # ---------------------------------------------------------------------------

  defp open(ctx, args) do
    with {:ok, ask} <- ask(args["ask"]),
         {:ok, title} <- Aqua.Crew.parse_title(args["title"], "workspace.open"),
         {:ok, tags} <- Aqua.Crew.parse_tags(args["tags"], "workspace.open"),
         {:ok, apart} <- apart(args["apart"]),
         {:ok, scrolls} <- Aqua.Crew.scrolls(ctx, args["scrolls"], "workspace.open"),
         {:ok, from} <- opener(ctx, args),
         {:ok, member} <- member(ctx, from, args),
         title = titled(title, args["workspace"], from, ask),
         {:ok, refs} <- refs(ctx, from, args["refs"]),
         {:ok, files} <- files(ctx, from.daily, args["attachments"]),
         {:ok, target} <- target(ctx, args["workspace"], title, tags, from) do
      opening_id = Prima.UUID7.generate_id("msg")
      workspace_id = target[:id] || target.workspace_id
      title = target.title

      attrs =
        target
        |> Map.merge(%{
          daily_id: from.daily && from.daily.id,
          turn: from.turn && Map.take(from.turn, [:id, :fence]),
          opening: %{
            id: opening_id,
            author: from.author,
            sent_by: from.sent_by,
            content: ask,
            payload:
              %{
                "ask" => ask,
                "asked_by" => from.person,
                "from" => from_of(from),
                "refs" => refs,
                "apart" => apart,
                "title" => title
              }
              |> scrolled(scrolls)
              |> held_by(member)
              |> zoned(from.zone)
          },
          files: fn thread_id, message_id -> stored(ctx, thread_id, message_id, files) end,
          person_id: from.person,
          origin: from.origin
        })

      case Tape.open_workspace(ctx, attrs) do
        {:ok, %{workspace: workspace}} ->
          :ok = offer(ctx, from, workspace.id)

          {:ok,
           %{
             workspace: workspace.id,
             title: workspace.title,
             tags: workspace.tags || [],
             state: workspace.workspace_state,
             canvas: drawn(ctx, workspace.id),
             note: opened_note(from) <> left_out(target)
           }}

        {:error, reason} ->
          _ = Aqua.Attachments.discard(ctx, workspace_id, opening_id)
          {:error, refusal(reason)}
      end
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # Of `tags`, those a workspace thread of the person's carries, one not
  # archived, each matched whole as the strip's headings match it.
  defp carried(ctx, tags) do
    Enum.reduce_while(tags, {:ok, []}, fn tag, {:ok, carried} ->
      case Arca.ThreadStorage.list(Context.actor(ctx),
             kind: "workspace",
             archived: false,
             tag: tag,
             limit: 1
           ) do
        [] -> {:cont, {:ok, carried}}
        [_carrier] -> {:cont, {:ok, carried ++ [tag]}}
        {:error, _} = unread -> {:halt, unread}
      end
    end)
  end

  # A thread Aqua's daily turn opened or asked again, offered to the
  # person whose turn it is as a link under the daily thread
  # (`ui.thread.show`'s, `Aqua.Intents`): the daily turn's own act shown
  # to whoever asked, never a row. It is a broadcast on the daily
  # thread's topic, which the person's panes there take and nobody
  # else's (`PrismWeb.ThreadPaneLive`); with no pane open, nothing is kept.
  # The person's own road needs none: their pane stands in the thread.
  defp offer(ctx, %{turn: %{} = turn, daily: daily}, workspace_id) do
    {:ok, link} = Aqua.Intents.validate(%{"kind" => "ui.thread.show", "thread" => workspace_id})
    Tape.announce(ctx, daily.id, :intents, %{intents: [link], user_id: turn.requested_by})
  end

  defp offer(_ctx, _from, _workspace_id), do: :ok

  # What the answer tells the turn that opened: where the work goes on,
  # and that nothing of it comes back by itself.
  defp opened_note(%{turn: %{}}),
    do:
      "The work goes on in its own workspace thread, and the person has a link to it under " <>
        "your reply. Nothing of it comes back here by itself: when the person asks how it " <>
        "stands, look with workspace.list, or read it with thread.events and card.read naming it."

  defp opened_note(_from), do: "The work goes on in its own workspace thread."

  # What the answer says of the tags an open left out, if any.
  defp left_out(%{left_out: [_ | _] = tags}) do
    " Tags left out, since no thread carries them: #{Enum.map_join(tags, ", ", &inspect/1)}. " <>
      "Give a new tag with workspace.canvas only when the person asks for one."
  end

  defp left_out(_target), do: ""

  # The canvas that draws the thread an open committed.
  defp drawn(ctx, workspace_id) do
    case Aqua.ThreadList.canvas(ctx, workspace_id) do
      {:ok, canvas} -> canvas
      {:error, _unread} -> nil
    end
  end

  # The scrolls the ask names, kept in its opening as they were read
  # (`Aqua.Crew.scrolls/3`), which the work reads after the ask
  # (`Aqua.Reader`).
  defp scrolled(payload, []), do: payload
  defp scrolled(payload, scrolls), do: Map.put(payload, "scrolls", scrolls)

  # The crew member the thread's Aqua runs on, kept in its opening
  # (`Aqua.Tape.thread_member/2`).
  defp held_by(payload, nil), do: payload
  defp held_by(payload, member), do: Map.put(payload, "member", member)

  # The zone of the screen the person wrote the ask on, kept as a line of
  # theirs keeps it (`Aqua.Runner.send_message/5`), which the reader tells
  # the work where it is not the one its turn was told (`Aqua.Reader`).
  defp zoned(payload, nil), do: payload
  defp zoned(payload, zone), do: Map.put(payload, "time_zone", zone)

  # Who opens, from the plane the call is on: a turn of the soul in a
  # daily thread, or the person's own session, naming a daily thread only
  # where they name posts or files of it. The opener writes the opening
  # (`author`, `sent_by`), so a line the soul wrote reads as the soul's;
  # `person` is who asked, whose the work is.
  defp opener(%Context{plane: :guest} = ctx, args) do
    with {:ok, turn} <- Tape.held_turn(ctx, args),
         true <- Prima.AgentRef.soul?(turn.agent) or {:error, :not_addressable},
         {:ok, %{kind: "daily"} = daily} <- thread(ctx, turn.thread_id),
         {:ok, origin} <- Prima.Origin.from_wire(turn.origin) do
      {:ok,
       %{
         turn: turn,
         daily: daily,
         person: turn.requested_by,
         origin: origin,
         asked: turn.message_id,
         author: Prima.Author.agent(),
         sent_by: turn.agent,
         zone: nil,
         by_person: person_line?(ctx, turn.message_id)
       }}
    else
      {:ok, _not_daily} -> {:error, :not_addressable}
      {:error, :no_origin} -> {:error, :no_origin}
      {:error, _} = refused -> refused
    end
  end

  defp opener(%Context{user_id: user_id} = ctx, args) when is_binary(user_id) do
    with :ok <- Aqua.Runner.Admission.standing(ctx, ctx.athanor_id),
         {:ok, daily} <- named_daily(ctx, args) do
      {:ok,
       %{
         turn: nil,
         daily: daily,
         person: user_id,
         origin: ctx.origin,
         asked: newest(args["refs"]),
         author: user_id,
         sent_by: Aqua.Runner.Admission.person(),
         zone: if(Aqua.Day.zone?(args["time_zone"]), do: args["time_zone"])
       }}
    end
  end

  defp opener(%Context{}, _args), do: {:error, :thread_required}

  # The daily thread the person's own opening names, needed only where
  # it names posts or files of one: an opening of their own words alone
  # names none, and nothing is written on any daily thread.
  defp named_daily(ctx, %{"thread" => thread_id}) when is_binary(thread_id) do
    case thread(ctx, thread_id) do
      {:ok, %{kind: "daily"} = daily} -> {:ok, daily}
      {:ok, _not_daily} -> {:error, :not_a_daily_thread}
      {:error, _} = refused -> refused
    end
  end

  defp named_daily(_ctx, args) do
    if posts?(args["refs"]) or posts?(args["attachments"]),
      do: {:error, :thread_required},
      else: {:ok, nil}
  end

  defp posts?([_ | _]), do: true
  defp posts?(_none), do: false

  # The person's own new thread with no title takes its title from their
  # words (`Aqua.Crew.title_from/1`); Aqua's road names one.
  defp titled(nil, nil, %{turn: nil}, ask), do: Aqua.Crew.title_from(ask)
  defp titled(title, _workspace, _from, _ask), do: title

  # The post that asked, the newest the person names; none for words
  # written for the thread itself. `refs/3` holds the list to its shape.
  defp newest([_ | _] = ids), do: List.last(ids)
  defp newest(_none), do: nil

  # Where the opening was asked: the daily thread and message, and the
  # turn that opened it, whose chat asked beside the workspace thread's
  # turn is bound to (`Aqua.Crew`).
  defp from_of(%{daily: daily, asked: asked, turn: turn} = opener) do
    from = if daily, do: %{"thread" => daily.id}, else: %{}
    from = if asked, do: Map.put(from, "message", asked), else: from
    from = if opener[:by_person], do: Map.put(from, "by", "person"), else: from
    if turn, do: Map.put(from, "turn", turn.id), else: from
  end

  # Whether the line a turn opened on is a person's: an opening the soul
  # writes from it is that person's ask, written down (`"by"`); from a
  # schedule's fire, a webhook's or any other line it is the soul's own.
  defp person_line?(ctx, message_id) when is_binary(message_id) do
    match?({:ok, %{sent_by: "person"}}, Tape.message(ctx, message_id))
  end

  defp person_line?(_ctx, _message_id), do: false

  # A new thread, by its title, with those of its tags already carried, or
  # an existing workspace thread of the athanor, by its id, whose title and
  # tags stay.
  defp target(_ctx, nil, nil, _tags, _from),
    do: {:error, {:invalid_argument, "workspace.open takes a 'title' or a 'workspace'"}}

  defp target(ctx, nil, title, tags, from) do
    with {:ok, carried} <- carried(ctx, tags || []) do
      {:ok,
       %{
         id: Prima.UUID7.generate_id("thread"),
         title: title,
         tags: carried,
         left_out: (tags || []) -- carried,
         opened_from: from.asked
       }}
    end
  end

  defp target(ctx, workspace_id, _title, _tags, _from) when is_binary(workspace_id) do
    case thread(ctx, workspace_id) do
      {:ok, %{kind: "workspace"} = workspace} ->
        {:ok, %{workspace_id: workspace.id, title: workspace.title}}

      {:ok, _other} ->
        {:error, :not_a_workspace}

      {:error, _} = refused ->
        refused
    end
  end

  defp thread(ctx, id) do
    case Tape.thread(ctx, id) do
      {:ok, thread} -> {:ok, thread}
      {:error, :not_found} -> {:error, {:not_found, "thread", id}}
      {:error, _} = refused -> refused
    end
  end

  defp ask(ask) when is_binary(ask) do
    case String.trim(ask) do
      "" -> {:error, {:invalid_argument, "workspace.open requires a non-empty 'ask'"}}
      text when byte_size(text) > @ask_max -> {:error, :message_too_long}
      text -> {:ok, text}
    end
  end

  defp ask(_ask), do: {:error, {:invalid_argument, "workspace.open requires a non-empty 'ask'"}}

  defp apart(nil), do: {:ok, false}
  defp apart(apart) when is_boolean(apart), do: {:ok, apart}

  defp apart(_apart),
    do: {:error, {:invalid_argument, "workspace.open takes 'apart' as true or false"}}

  # The crew member a new thread's Aqua runs on (`Aqua.Crew.parse_member/4`).
  # A further ask chooses none: its thread's own is changed as its canvas is.
  defp member(_ctx, _from, %{"member" => member, "workspace" => workspace})
       when is_binary(member) and is_binary(workspace),
       do:
         {:error,
          {:invalid_argument,
           "workspace.open takes 'member' for a new thread only: workspace.canvas changes it on an open one"}}

  defp member(ctx, from, %{"member" => member}) when is_binary(member),
    do: Aqua.Crew.parse_member(ctx, from.turn, member, "workspace.open")

  defp member(_ctx, _from, _args), do: {:ok, nil}

  # The posts an opening refers to: ids of the daily thread's own posts,
  # each once, at most `@refs_max`.
  defp refs(_ctx, _from, nil), do: {:ok, []}
  defp refs(_ctx, _from, []), do: {:ok, []}

  defp refs(_ctx, _from, ids) when is_list(ids) and length(ids) > @refs_max,
    do: {:error, {:invalid_argument, "workspace.open takes at most #{@refs_max} refs"}}

  defp refs(ctx, %{daily: %{id: daily_id}}, ids) when is_list(ids) do
    ids = Enum.uniq(ids)

    Enum.reduce_while(ids, {:ok, ids}, fn id, ok ->
      case is_binary(id) && Tape.message(ctx, id) do
        {:ok, %{thread_id: ^daily_id}} -> {:cont, ok}
        {:error, :database_error} = refused -> {:halt, refused}
        _not_its -> {:halt, {:error, {:not_found, "post", to_string(id)}}}
      end
    end)
  end

  defp refs(_ctx, _from, _ids),
    do: {:error, {:invalid_argument, "workspace.open takes 'refs' as post ids"}}

  # The files an opening carries, read from the daily thread's posts now
  # and stored under the opening inside its transaction.
  defp files(_ctx, _daily, nil), do: {:ok, []}
  defp files(_ctx, _daily, []), do: {:ok, []}

  defp files(ctx, %{id: thread_id}, files) when is_list(files) do
    case Aqua.Attachments.carried(ctx, thread_id, files) do
      {:ok, loaded} -> {:ok, loaded}
      {:error, :not_a_post} -> {:error, {:invalid_argument, attachment_words()}}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp files(_ctx, _daily, _files),
    do: {:error, {:invalid_argument, attachment_words()}}

  defp attachment_words,
    do: "workspace.open carries files of the daily thread's posts, each {message_id, stored_name}"

  # Called again when the opening's transaction is retried: what an
  # earlier try stored under the opening goes first.
  defp stored(ctx, thread_id, message_id, files) do
    with :ok <- Aqua.Attachments.discard(ctx, thread_id, message_id),
         do: Aqua.Attachments.copy(ctx, thread_id, message_id, files)
  end

  # ---------------------------------------------------------------------------
  # Reporting
  # ---------------------------------------------------------------------------

  defp report(%Context{plane: :guest} = ctx, %{"outcome" => outcome} = args)
       when outcome in @outcomes do
    with {:ok, summary} <- summary(args["summary"]),
         {:ok, turn} <- Tape.held_turn(ctx, args),
         {:ok, attachments} <- reported_files(ctx, turn.thread_id, args["attachments"]),
         {:ok, thread} <-
           Tape.report_workspace(ctx, turn, outcome, %{summary: summary, attachments: attachments}) do
      {:ok,
       %{
         workspace: thread.id,
         state: thread.workspace_state,
         note:
           "The summary stands in this thread as its closing word: end your turn with " <>
             "nothing more, or a few words, never the summary again." <> open_tasks(ctx, thread)
       }}
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp report(%Context{plane: :guest}, _args),
    do: {:error, {:invalid_argument, "workspace.report takes an 'outcome' of done"}}

  defp report(%Context{}, _args), do: {:error, :not_in_a_turn}

  # What the report leaves open, said for the turn to go on with if it
  # can: a job reported with a task card still open reads open until none
  # is (`Arca.TurnStorage`'s state rule, `Prima.Card.open_task?/1`). It
  # names the cards and no tool: what closes one is the turn's to know.
  defp open_tasks(ctx, %{workspace_state: "open"} = thread) do
    case Arca.Cards.read(Context.actor(ctx), thread.id, per_card: 0) do
      {:ok, %{cards: entries}} ->
        case for(
               %{card: %{thread_id: thread_id} = card, key: key} <- entries,
               thread_id == thread.id and Prima.Card.open_task?(card),
               do: named(key, card.fields["title"])
             ) do
          [] -> ""
          open -> " The job stays open while these task cards are open: #{Enum.join(open, ", ")}."
        end

      {:error, _unread} ->
        ""
    end
  end

  defp open_tasks(_ctx, _thread), do: ""

  defp named(key, title) when is_binary(title) and title != "", do: "#{key} «#{title}»"
  defp named(key, _untitled), do: key

  defp summary(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, {:invalid_argument, "workspace.report requires a non-empty 'summary'"}}
      text when byte_size(text) > @ask_max -> {:error, :message_too_long}
      text -> {:ok, text}
    end
  end

  defp summary(_text),
    do: {:error, {:invalid_argument, "workspace.report requires a non-empty 'summary'"}}

  # A report carries files of its own thread's posts, named now and
  # copied when it is delivered; each must be one now.
  defp reported_files(_ctx, _thread_id, nil), do: {:ok, []}

  defp reported_files(ctx, thread_id, files)
       when is_list(files) and length(files) <= 10 do
    named =
      for %{"message_id" => id, "stored_name" => name} <- files,
          do: %{"message_id" => id, "stored_name" => name}

    with true <- length(named) == length(files) or {:error, :not_a_post},
         named = Enum.uniq(named),
         {:ok, _readable} <- Aqua.Attachments.carried(ctx, thread_id, named) do
      {:ok, Enum.map(named, &named_ref(ctx, &1))}
    else
      {:error, :not_a_post} ->
        {:error,
         {:invalid_argument,
          "workspace.report carries files of this workspace thread's posts, each {message_id, stored_name}"}}

      {:error, _} = refused ->
        refused
    end
  end

  defp reported_files(_ctx, _thread_id, _files),
    do: {:error, {:invalid_argument, "workspace.report carries at most 10 files"}}

  # A file the report names, as its post keeps it, with the post that holds
  # it, which the thread draws it from (`PrismWeb.ThreadPaneLive`); the
  # post was read just now (`Aqua.Attachments.carried/3`).
  defp named_ref(ctx, %{"message_id" => id, "stored_name" => name} = file) do
    with {:ok, post} <- Tape.message(ctx, id),
         %{} = ref <- Enum.find(Aqua.Attachments.refs_of(post), &(&1["stored_name"] == name)) do
      Map.put(ref, "message_id", id)
    else
      _unread -> file
    end
  end

  # ---------------------------------------------------------------------------
  # Naming a thread's canvas and title
  # ---------------------------------------------------------------------------

  # A chain's only: the soul's own turn, a page's call through it and a
  # reagent's call refused before any argument is read, in a daily thread
  # for a workspace thread it names or in a workspace thread for itself,
  # which the store holds under the turn's fence
  # (`Arca.ThreadStorage.name_workspace/4`).
  defp name(%Context{plane: :guest} = ctx, args) do
    with {:ok, turn} <- namer(ctx, args),
         {:ok, named} <- naming(ctx, turn, args),
         {:ok, workspace_id} <- named_thread(turn, args["workspace"]),
         {:ok, thread} <-
           Arca.ThreadStorage.name_workspace(
             Context.actor(ctx),
             turn.id,
             workspace_id,
             Map.put(named, :fence, turn.fence)
           ),
         {:ok, member} <- Tape.thread_member(ctx, thread.id) do
      {:ok,
       %{
         workspace: thread.id,
         title: thread.title,
         tags: thread.tags || [],
         canvas: thread.canvas,
         member: member
       }}
    else
      {:error, :not_found} ->
        {:error, {:not_found, "thread", to_string(args["workspace"])}}

      {:error, :not_addressable} ->
        {:error,
         {:invalid_argument,
          "workspace.canvas is the assistant's own call, from a daily thread for a workspace thread it names, or from a workspace thread for itself"}}

      {:error, reason} ->
        {:error, refusal(reason)}
    end
  end

  defp name(%Context{}, _args), do: {:error, :not_in_a_turn}

  # What the call writes: a title only when its key holds one, since the
  # parser answers nil for a blank title as for none, a canvas only when
  # named, tags only when given, an empty list among them, and a crew
  # member only when given, an empty name among them. A title
  # supplied blank is refused, never read as left out.
  defp naming(ctx, turn, args) do
    with {:ok, title} <- named_title(args),
         {:ok, tags} <- named_tags(args["tags"]),
         {:ok, canvas} <- named_canvas(ctx, args["canvas"]),
         {:ok, member} <- named_member(ctx, turn, args["member"]) do
      case title |> Map.merge(tags) |> Map.merge(canvas) |> Map.merge(member) do
        named when map_size(named) == 0 ->
          {:error,
           {:invalid_argument,
            "workspace.canvas takes a 'canvas', a 'title', 'tags', a 'member' or any of them"}}

        named ->
          {:ok, named}
      end
    end
  end

  defp named_title(%{"title" => title}) do
    case Aqua.Crew.parse_title(title, "workspace.canvas") do
      {:ok, nil} ->
        {:error, {:invalid_argument, "workspace.canvas takes a 'title' that is not blank"}}

      {:ok, title} ->
        {:ok, %{title: title}}

      {:error, _} = refused ->
        refused
    end
  end

  defp named_title(_args), do: {:ok, %{}}

  defp named_tags(tags) do
    case Aqua.Crew.parse_tags(tags, "workspace.canvas") do
      {:ok, nil} -> {:ok, %{}}
      {:ok, tags} -> {:ok, %{tags: tags}}
      {:error, _} = refused -> refused
    end
  end

  defp named_member(ctx, turn, member) when is_binary(member) do
    with {:ok, member} <- Aqua.Crew.parse_member(ctx, turn, member, "workspace.canvas"),
         do: {:ok, %{member: member}}
  end

  defp named_member(_ctx, _turn, _none), do: {:ok, %{}}

  # A versionless tincture reference in its one spelling, installed in
  # the athanor, whose manifest carries the canvas block. Whether the
  # person granted it is asked on the sheet when the thread is shown.
  defp named_canvas(_ctx, nil), do: {:ok, %{}}

  defp named_canvas(ctx, ref) when is_binary(ref) do
    with :ok <- versionless(ref),
         {:ok, %{"manifest" => manifest}} <- installed(ctx, ref),
         {:ok, manifest} <- Prima.Manifest.decode_strict(manifest),
         {:ok, declaration} <- Compendium.tincture_declaration(manifest),
         true <- Prima.Manifest.Tincture.canvas?(declaration) or :no_canvas do
      {:ok, %{canvas: ref}}
    else
      {:error, {:invalid_argument, _}} = refused ->
        refused

      {:error, {:unavailable, _}} = refused ->
        refused

      _no_canvas ->
        {:error,
         {:invalid_argument,
          "workspace.canvas names a canvas: #{ref} carries no canvas block in its manifest"}}
    end
  end

  defp named_canvas(_ctx, _ref), do: {:error, {:invalid_argument, canvas_words(nil)}}

  defp versionless(ref) do
    case Prima.EntryRef.normalize_flexible(ref) do
      {:ok, %Prima.EntryRef{kind: "t", version: nil} = parsed} ->
        if Prima.EntryRef.to_string(parsed) == ref,
          do: :ok,
          else: {:error, {:invalid_argument, canvas_words(Prima.EntryRef.to_string(parsed))}}

      _other ->
        {:error, {:invalid_argument, canvas_words(nil)}}
    end
  end

  defp canvas_words(nil),
    do:
      "workspace.canvas takes a 'canvas' that names a tincture without a version, like 't:local.canvas'"

  defp canvas_words(spelt), do: "workspace.canvas takes the 'canvas' spelt #{spelt}"

  defp installed(ctx, ref) do
    case Compendium.inspect_entry(ctx, ref) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, {:not_found, _}} ->
        {:error,
         {:invalid_argument,
          "workspace.canvas names an installed canvas: #{ref} is not installed"}}

      {:error, _unread} ->
        {:error, {:unavailable, "Compendium"}}
    end
  end

  # The soul's own turn under the person: a page's call through it and a
  # reagent's call are refused by the gate's marks, a crew member's turn
  # by its agent, and a holder a takeover replaced by its attempt.
  defp namer(%Context{user_id: user_id} = ctx, args) when is_binary(user_id) do
    with {:ok, _own} <- Arca.TurnStorage.own_turn(Context.actor(ctx), user_id, args),
         {:ok, turn} <- Tape.held_turn(ctx, args),
         true <- Prima.AgentRef.soul?(turn.agent) or {:error, :not_addressable} do
      {:ok, turn}
    else
      {:error, reason} when reason in [:by_page, :by_reagent, :not_open] ->
        {:error, :not_addressable}

      {:error, _} = refused ->
        refused
    end
  end

  defp namer(%Context{}, _args), do: {:error, :not_addressable}

  # The thread named: the one the argument names, which from a workspace
  # thread's turn is its own, and with none the turn's own thread, which
  # the store holds to a workspace thread.
  defp named_thread(_turn, workspace) when is_binary(workspace), do: {:ok, workspace}
  defp named_thread(turn, nil), do: {:ok, turn.thread_id}

  defp named_thread(_turn, _workspace),
    do: {:error, {:invalid_argument, "workspace.canvas takes 'workspace' as a thread's id"}}

  # ---------------------------------------------------------------------------
  # The records a view reads
  # ---------------------------------------------------------------------------

  @typedoc "A workspace thread as a view reads it."
  @type entry :: %{
          id: String.t(),
          title: String.t(),
          tags: [String.t()],
          state: String.t(),
          working: boolean(),
          opened_at: DateTime.t(),
          last_activity: DateTime.t(),
          unread: non_neg_integer(),
          waits_on_you: boolean()
        }

  @doc """
  The person's workspace threads not archived, the latest activity first,
  whatever their state and whatever the person has read: one stays
  listed until it is archived, and one archived is found in their list
  of threads (`Aqua.threads/2`). `working` is whether a turn is running
  there now (`Arca.ThreadStorage.running/1`). `waits_on_you` is whether it needs the
  person, as its state says (`needs_you`).
  """
  @spec records(Context.t()) :: {:ok, [entry()]} | {:error, term()}
  def records(%Context{} = ctx) do
    actor = Context.actor(ctx)

    with {:ok, running} <- Arca.ThreadStorage.running(actor),
         threads when is_list(threads) <-
           Arca.ThreadStorage.list(actor, kind: "workspace", archived: false) do
      threads
      |> Enum.reduce_while({:ok, []}, fn thread, {:ok, acc} ->
        case record_of(actor, thread, running) do
          {:ok, record} -> {:cont, {:ok, [record | acc]}}
          {:error, _} = refused -> {:halt, refused}
        end
      end)
      |> case do
        {:ok, records} -> {:ok, Enum.sort_by(records, & &1.last_activity, {:desc, DateTime})}
        refused -> refused
      end
    else
      {:error, _} -> {:error, {:unavailable, "Storage"}}
    end
  end

  @doc """
  One workspace thread of the caller's athanor as a view reads it, listed
  or not.
  """
  @spec record(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def record(%Context{} = ctx, thread_id) when is_binary(thread_id) do
    actor = Context.actor(ctx)

    with {:ok, %{kind: "workspace"} = thread} <- Arca.ThreadStorage.get(actor, thread_id),
         {:ok, running} <- Arca.ThreadStorage.running(actor) do
      record_of(actor, thread, running)
    else
      {:ok, _other} -> {:error, :not_found}
      {:error, _} = refused -> refused
    end
  end

  # It needs the person while a card of it or a turn's question waits on
  # them, which its state says (`needs_you`).
  defp record_of(actor, thread, running) do
    with {:ok, unread} <- Arca.ThreadStorage.unread(actor, thread) do
      {:ok,
       %{
         id: thread.id,
         title: thread.title,
         tags: thread.tags || [],
         state: thread.workspace_state,
         opened_at: thread.inserted_at,
         last_activity: thread.last_message_at || thread.inserted_at,
         unread: unread,
         working: thread.id in running,
         waits_on_you: thread.workspace_state == "needs_you"
       }}
    end
  end

  # The person, or a turn of the athanor: a chain with no turn behind it
  # (a key's, a webhook's, a schedule's reagent) lists nothing.
  defp lister(%Context{plane: :guest} = ctx, args) do
    case Tape.calling_turn(ctx, args) do
      {:ok, _turn} -> :ok
      {:error, :not_addressable} -> {:error, :not_in_a_turn}
      {:error, _} = refused -> refused
    end
  end

  defp lister(%Context{}, _args), do: :ok

  defp wire(record) do
    %{
      workspace: record.id,
      title: record.title,
      tags: record.tags,
      state: record.state,
      opened_at: record.opened_at,
      last_activity: record.last_activity,
      unread: record.unread,
      waits_on_you: record.waits_on_you
    }
  end

  # ---------------------------------------------------------------------------
  # Refusals
  # ---------------------------------------------------------------------------

  defp refusal(:not_addressable),
    do:
      {:invalid_argument,
       "a workspace thread is opened from a turn of the assistant in a daily thread, or by the person"}

  defp refusal(:not_a_workspace),
    do:
      {:invalid_argument,
       "workspace.report reports the workspace thread its turn runs in, and workspace.open and workspace.canvas name a workspace thread"}

  defp refusal(:not_a_daily_thread),
    do: {:invalid_argument, "workspace.open names a daily thread in 'thread'"}

  defp refusal(:thread_required),
    do:
      {:invalid_argument, "workspace.open names the daily thread its refs and attachments are of"}

  defp refusal(:reported),
    do: {:conflict, "this turn has reported its work already"}

  defp refusal(:superseded), do: {:conflict, "The turn's owner changed. Retry the operation."}

  defp refusal(:not_open),
    do: {:conflict, "The turn changed while this request was running. Retry the operation."}

  defp refusal(:database_error), do: {:unavailable, "Storage"}
  defp refusal(:not_found), do: {:not_found, "thread", ""}
  defp refusal(other), do: other
end
