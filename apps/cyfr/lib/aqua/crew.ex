# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Crew do
  @moduledoc """
  The crew: the soul hands a job to a crew member, the member works it in
  a child thread of the room, and its answer comes back to the room as a
  reply row. A crew member is a file under `aqua/crew/` (every agent of
  the roster but the soul): who does a job, on a brain of its own, with
  what it is good at and what to avoid; how a job is done is a skill any
  of them reads. Every member is offered the soul's tools on every job:
  a member differs from another in its brain, model and options, a
  program's access among them, never in what CYFR lets a call do.

  ## The index

  `index/2` is the crew the soul is told of, in its prompt and by
  `crew.list`: each member whose brain is ready (`Aqua.Models.model_status/2`),
  by name, brain, what it is good at and what to avoid. A member whose
  brain is not installed or has no key bound, or whose brain is a
  program with no row of its name that stands as a brain's, is left
  out, and every way a job reaches a member holds it to the same
  readiness (`ready/2`): `crew.ask` is refused `{:crew_unready, member,
  reason}` before anything is written, and a request whose member became unready while it waited is answered
  `failed` with that reason when its delivery comes (an outage of the
  reads waits for the next drain instead).

  ## The hand-off

  `ask/2` is `crew.ask {member, task, title?, options?}`, called
  by a turn of the soul in a room (the gate's lineage names the thread and
  the turn): admitted by `Aqua.Runner.Admission.request/4`, it
  writes the request row (`sent_by` the soul, `addressee` the member,
  `pending`) and its `crew_request` outbox record in one transaction and
  answers the request's id. The job's `title`, when one is given, is kept
  in the request row's payload, where the job's activity reads it
  (`Aqua.Crew.Activity`). The soul's turn goes on. A job reaches a member
  in no other way: a person speaks to the soul, who hands the job over.

  ## Delivery

  This consumer (`"crew_delivery"`) works an athanor's pending
  `crew_request` and `crew_reply` records under its job claim
  (`Arca.JobClaims`, kind `crew_delivery`, keyed by the athanor id), as
  `Aqua.ScheduleNotes` works its own: it drains on a wake-up
  (`Cyfr.Bus.crew_deliveries/0`), at each opening, and on a tick that also
  reaches the work a dead member's claim left once its lease lapsed, so a
  record whose source committed and died before it broadcast is still
  delivered. Each of those drains runs under a ticket of its CYFR's
  opening (`Cyfr.Instances.Gate.held/2`): refused, while the CYFR closes
  or once it has, it writes nothing, and the next tick, wake-up or opening
  drains. Each delivery is a send through the thread's runner
  (`Aqua.Runner.send_message/5`) as the person the record names
  (`Sanctum.Tenancy.continuation/5`, from the record's person, athanor
  and origin), and carries the consumer's receipt into the acceptance's
  own transaction, so a record is receipted exactly when its row lands.

    * A request is delivered into the member's child thread under its
      room (`Aqua.Tape.crew_thread/3`, made on the first request), sent by
      whoever sent the request: it opens a turn whose reply address is
      the request, steers the member's turn when the steer rule admits it
      (`Aqua.Runner.steer?/2`), or waits as a turn of its own. The brain
      options it sets ride on the turn it opens. Delivered, the request
      is announced on its room again (`Cyfr.Bus.ThreadEvent` `:request`):
      a view of the room that read its crew threads when the request
      landed, before the member's thread was made, reads them again.
    * A reply lands on the request's room, sent by the member and
      addressed to the soul, whoever sent the request, and answers every
      request the record names. Where it opens or steers the soul's turn
      is the room's runner's to decide (`Aqua.Runner`).

  The same consumer delivers what a workspace thread sends
  (`Aqua.Providers.Workspace`):

    * An opening (`workspace_open`) starts the workspace thread's turn
      on the opening row its transaction wrote, as the person who asked.
    * A report (`workspace_report`) lands on the daily thread current
      when it is delivered (`Aqua.Day`), sent by the soul, with the files
      it carries copied from the workspace thread's posts into its own
      row first, under an id its record decides. Where a try copies is
      recorded before its first byte (`Arca.ConsumerReceipts.place/4`),
      so a delivery tried again first discards what an earlier try
      stored there, whatever day or thread that was, and the receipt
      clears it. It opens or waits as a turn of the soul on the daily
      thread, which tells the person.

  A record whose workspace thread is gone is receipted `refused` and
  delivers nothing; a delivery in flight when it goes lands nothing
  (`Arca.TurnStorage.accept_message/3`).

  And it tells Aqua what a thread's canvas sent but its changes of params
  alone, which Aqua reads with the card (`card_send`, written by
  `Arca.Cards.send/3`; `Prima.TinctureWire.told?/1`): once the thread's
  batch (`Arca.Cards.batch/2`) is quiet, five seconds after its newest
  act by the database's clock (the start option `:quiet`, in seconds), or
  at once when the batch holds an
  answer anywhere (`at_once?/1`) or is the rest of one told so, one
  message in the server's voice,
  sent as the person and under the origin of the session that sent,
  lists the acts it tells oldest first (`payload["card_send"]["acts"]`,
  each with its card's first row's id, key and title, the act, its
  values and the canvas that sent it) and is read by Aqua in
  `Aqua.Reader.canvas_sent/1`'s words. It is a post of
  the person's in all a turn may do (`Aqua.Runner`'s `:batch`): it opens
  Aqua's turn, steers theirs, or waits behind another. Its acceptance
  judges the batch again under the thread's lock: a batch not yet quiet
  answers the time left, and the consumer wakes itself then, under the
  opening it drained in, which a CYFR closed or opened again since
  refuses; a wake a newer drain replaced does nothing. A batch moved
  since it was read is read again. One message carries as many acts as
  fit in a message's bound, oldest first; the rest, and a send that
  joined while it was told, are the thread's next batch, recorded by the
  landing. The consumer reads the batch again once a message lands and
  wakes itself at once while it holds acts. An empty batch, and a thread
  archived or gone, are receipted by `Arca.Cards.close_record/4` under
  the thread's lock, which leaves the record pending for a thread opened
  again since.

  And it tells Aqua that a page sent, as a nudge that carries no card,
  key, sender or value: Aqua reads them with `card.read` and
  `threads.state`, each with its true writer. A page's put marked a send
  in an own thread or on the shelf leaves a `canvas_send` record in the
  person's athanor; a send in a shared thread marks each seat whose
  "Tell my Aqua when a card or the canvas changes" is on, which this consumer finds by its tick
  (`Sanctum.SharedThreads.marked_athanors/1`, then `marked/2` in the
  drain): no wake reaches another person's athanor at a send. Once
  the scope's sends pause, five seconds after its state head's `sent_at`
  (`Arca.FrameState.read/4`), one message in the server's voice, sent as
  the person and worded by `Aqua.Reader.nudged/1`, opens, steers or waits
  as a canvas's message does: a record's in its workspace thread, or the
  shelf's in the daily thread current when it is accepted, under the
  record's origin, its receipt in the acceptance; a seat's in the daily
  thread current when it is accepted, under `programmatic`, the marks
  taken in the acceptance under the shared thread's lock. The thread's
  title, which any member may set, rides in the row's payload and reaches
  a model inside the outside-content frame alone. The acceptance reads
  the quiet again (`Arca.TurnStorage.accept_message/3`'s `:nudge`); a
  retry finds the receipt written or the marks clear and lands nothing.
  An Aqua's own write is never a send, so it marks nothing and leaves no
  record.

  A refusal that may pass (`:busy`, `:held_elsewhere`, `:unavailable`,
  and any other but those below) leaves the record pending for the next
  drain, and the records after it for the same thread wait behind it. A
  refusal that cannot (`:archived`, `:thread_retired`,
  `:not_addressable`, a thread or request gone, a person no longer
  standing) receipts the record
  `refused`; for a request it writes a `failed` reply saying why on the
  room in that same transaction, when the room still takes one.

  `:crew_delivery_enabled` false leaves the consumer unstarted: under the
  test sandbox a tick would work another test's records, so the suite
  turns it off and drains by hand.
  """

  use GenServer

  require Logger
  require Prima.TestSeam

  alias Aqua.Runner
  alias Aqua.Runner.Admission
  alias Aqua.Tape
  alias Arca.JobClaims
  alias Cyfr.Bus.CrewPending
  alias Cyfr.Instances.Gate
  alias Sanctum.Context

  @consumer "crew_delivery"
  @kinds [
    "crew_request",
    "crew_reply",
    "workspace_open",
    "workspace_report",
    "card_send",
    "canvas_send"
  ]
  @lease_ms 30_000
  @tick_ms 30_000
  @quiet_seconds 5
  @max_task_bytes 32 * 1024
  @title_max 64
  @tag_max 32
  @tags_max 8

  # C0 and C1 controls and the Unicode line and paragraph separators: a
  # title is one line of plain text.
  @title_control ~r/[\x{0}-\x{1F}\x{7F}-\x{9F}\x{2028}\x{2029}]/u

  @undeliverable [
    # A request, opening or report whose asking work cannot be read
    # (`Aqua.Tape.reach/2`) is never sent unbound.
    :no_cause,
    :archived,
    :thread_retired,
    :not_addressable,
    :not_found,
    :not_member,
    :denied,
    :no_origin,
    :not_a_room,
    :empty,
    :message_too_long,
    :workspace_gone,
    :not_a_workspace,
    :not_a_post,
    :attachment_missing,
    :turn_exists,
    :request_ended,
    :opening_ended
  ]
  # The refusals of an opening that leave nobody to tell (the thread is
  # gone, or the person no longer stands there) or that are no refusal of
  # the work (it started already, or the person stopped it first).
  @untold [
    :workspace_gone,
    :not_found,
    :thread_not_found,
    :not_member,
    :denied,
    :archived,
    :no_origin,
    :turn_exists,
    :opening_ended
  ]

  # What a canvas's message is refused when its thread is archived, gone
  # before its runner was asked, or deleted inside its acceptance: final
  # for a `card_send` record alone, whose receipt is written under the
  # thread's lock (`Arca.Cards.close_record/4`).
  @thread_gone [:thread_archived, :not_found, :thread_not_found]

  @typedoc "What one drain of an athanor did."
  @type drained ::
          {:ok, %{String.t() => non_neg_integer()}}
          | :busy
          | {:stopped, term()}
          | {:error, term()}

  # ---------------------------------------------------------------------------
  # The hand-off
  # ---------------------------------------------------------------------------

  @doc """
  `crew.ask`: ask `args["member"]` to do `args["task"]` from the turn the
  lineage names (`args["thread_id"]`, `args["turn_id"]`), with
  `args["title"]` (what a canvas shows for the job: trimmed, 1 to
  `title_max/0` code points of plain text on one line, and none when
  absent or blank), `args["card"]` (the key of a card of the turn's
  thread the job is on: the request names it, and keeps its title and
  text as they read now, which the member reads after the job's words,
  `Aqua.Reader.carried/2`, within the bound its scrolls are held to,
  `within_bound/4`), `args["scrolls"]` (the scrolls the member is to
  follow, read now and kept in the request, `scrolls/3`) and
  `args["options"]` (the brain's options for the job, merged over the
  member's own) and `args["files"]` (true passes on every file of the
  message the calling turn opened on, read as the person behind the turn
  in the turn's own thread; the request keeps their references, and its
  delivery copies them, `deliver_request/5`). A member's access is its
  own, set by the person on its card: options that name it are refused
  before anything is written. Answers the request's id, and with
  `files` true how many files went with it; `{:error,
  :not_addressable}` when the calling turn is not the soul's in a room or
  the member is not of the crew.
  """
  @spec ask(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def ask(%Context{} = ctx, %{"member" => member, "task" => task} = args)
      when is_binary(member) and is_binary(task) do
    task = String.trim(task)

    with :ok <- task(task),
         {:ok, title} <- parse_title(args["title"], "crew.ask"),
         {:ok, scrolls} <- scrolls(ctx, args["scrolls"], "crew.ask"),
         {:ok, options} <- options(args["options"]),
         {:ok, files?} <- files_flag(Map.fetch(args, "files")),
         {:ok, turn} <- Tape.calling_turn(ctx, args),
         {:ok, thread} <- Tape.thread(ctx, turn.thread_id),
         {:ok, roster} <- Aqua.AgentConfig.roster(ctx),
         :ok <- Admission.request(thread, turn.agent, member, roster),
         :ok <- asker_ready(ctx, turn, roster, member),
         {:ok, card} <- job_card(ctx, thread.id, args["card"]),
         :ok <- within_bound(ctx.instance, scrolls, "crew.ask", card && card.as_read),
         {:ok, files} <- opening_files(ctx, turn, files?),
         {:ok, origin} <- Prima.Origin.from_wire(turn.origin),
         {:ok, %{message: row}} <-
           Tape.accept(ctx, thread.id, %{
             message: %{
               author: Prima.Author.agent(),
               sent_by: turn.agent,
               addressee: member,
               status: "pending",
               content: task,
               card_id: card && card.id,
               payload:
                 %{"from_turn" => turn.id}
                 |> titled(title)
                 |> with_card(card)
                 |> with_scrolls(scrolls)
                 |> with_files(files)
             },
             request: %{
               member: member,
               task: task,
               options: options,
               person_id: turn.requested_by,
               origin: origin
             }
           }) do
      {:ok,
       %{
         request: row.id,
         member: member,
         status: "pending",
         note: "The reply arrives on this thread as a message of its own; nothing waits for it."
       }
       |> counted(files)}
    end
  end

  def ask(_ctx, _args),
    do: {:error, {:invalid_argument, "crew.ask takes a 'member' and a 'task'"}}

  @doc "The most code points a job's title holds, as the stream's shape counts them."
  @spec title_max() :: pos_integer()
  def title_max, do: @title_max

  @doc "The most code points a workspace thread's tag holds."
  @spec tag_max() :: pos_integer()
  def tag_max, do: @tag_max

  @doc "The most tags a workspace thread carries."
  @spec tags_max() :: pos_integer()
  def tags_max, do: @tags_max

  @doc """
  `crew.list`: the crew index (`index/2`), the members the calling turn
  may hand a job to. A chain's call reads readiness as the person behind
  its turn, as `crew.ask` does and the soul's prompt index reads it; a call
  with no open turn behind it lists nobody (`:not_addressable`), and
  readiness that cannot be read is refused, never an empty list.
  """
  @spec list(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def list(%Context{} = ctx, args) do
    with {:ok, turn} <- Tape.calling_turn(ctx, args),
         {:ok, roster} <- Aqua.AgentConfig.roster(ctx),
         {:ok, person} <- asker(ctx, turn),
         {:ok, index} <- index(person, roster) do
      members =
        for member <- index do
          %{
            name: member["name"],
            brain: member["brain"],
            good_at: member["description"],
            avoid: member["avoid"]
          }
        end

      {:ok, %{members: members, count: length(members)}}
    end
  end

  @doc """
  The crew index of `roster`: every crew member whose brain reads ready
  (`Aqua.Models.model_status/2`), by name, as `%{"name", "brain",
  "description", "avoid"}` — the brain its reagent's or its program
  row's name, the model and the effort it runs at, what it is good at and
  what to avoid — in
  the roster's order. `ctx` reads the athanor's brains on its own
  plane (`Aqua.Models.installed/1`); a lookup it cannot read is
  `{:error, {:unavailable, _}}`, never an index with nobody in it.
  """
  @spec index(Context.t(), [map()]) :: {:ok, [map()]} | {:error, {:unavailable, String.t()}}
  def index(%Context{} = ctx, roster) when is_list(roster) do
    members = crew(roster)

    with {:ok, status} <- brain_status(ctx, members) do
      {:ok,
       for %{"name" => name} = member <- members, ready_brain?(status[name]) do
         %{
           "name" => name,
           "brain" => brain(member, status[name]),
           "description" => member["description"] || "",
           "avoid" => member["avoid"] || ""
         }
       end}
    end
  end

  @typedoc "How the athanor's brains stand (`brains/1`)."
  @type brains :: %{
          model_connected: boolean(),
          crew_ready: non_neg_integer(),
          crew_total: non_neg_integer()
        }

  @doc """
  How the athanor's brains stand: whether the soul's brain reads ready,
  the rule the chat's empty state applies, and how many of the roster's
  crew members read ready of all of them, by the readiness `index/2` and
  `ready/2` apply. A roster or a brain lookup that cannot be read is
  `{:error, {:unavailable, _}}`, never a count of nobody.
  """
  @spec brains(Context.t()) :: {:ok, brains()} | {:error, {:unavailable, String.t()}}
  def brains(%Context{} = ctx) do
    with {:ok, roster} <- Aqua.AgentConfig.roster(ctx),
         soul = Enum.filter(roster, &Prima.AgentRef.soul?(&1["name"])),
         members = crew(roster),
         {:ok, status} <- brain_status(ctx, soul ++ members) do
      {:ok,
       %{
         model_connected: Enum.any?(soul, &ready_brain?(status[&1["name"]])),
         crew_ready: Enum.count(members, &ready_brain?(status[&1["name"]])),
         crew_total: length(members)
       }}
    end
  end

  defp crew(roster), do: Enum.filter(roster, &Admission.member?(roster, &1["name"]))

  # Each agent's brain (`Aqua.Models.model_status/2`), once the athanor's
  # brains read: a lookup that cannot be read tells nobody's.
  defp brain_status(ctx, agents) do
    case Aqua.Models.installed(ctx) do
      {:ok, _brains} -> {:ok, Aqua.Models.model_status(ctx, agents)}
      {:error, _unread} -> {:error, {:unavailable, "The crew's readiness"}}
    end
  end

  # The one readiness rule: a brain is ready when its status reads
  # `{:ready, _}`, and anything else, no status at all included, is not.
  defp ready_brain?(status), do: match?({:ready, _}, status)

  @typedoc """
  Why a crew member cannot take a job, all of it its brain's: no brain
  named, its reagent not installed, no key bound, no model chosen on a
  key, for a brain that is a program its row gone, disabled or not a
  program a brain runs in, or the reads that would tell unavailable.
  """
  @type unready ::
          :no_brain
          | :not_installed
          | :no_key
          | :no_model
          | :program_missing
          | :program_disabled
          | :program_unfit
          | :unavailable

  @doc """
  Whether crew member `member` can take a job now: `:ok` when its brain
  reads ready (`Aqua.Models.model_status/2`), else `{:error,
  {:crew_unready, member, t:unready/0}}`, the refusal the person reads
  (`Prima.Refusal`); `:not_addressable` for a name that is no crew
  member. The one readiness rule a hand-off and a delivery both
  apply, and the index's.
  """
  @spec ready(Context.t(), String.t()) :: :ok | {:error, term()}
  def ready(%Context{} = ctx, member) when is_binary(member) do
    with {:ok, roster} <- Aqua.AgentConfig.roster(ctx), do: ready(ctx, roster, member)
  end

  defp asker_ready(ctx, turn, roster, member) do
    with {:ok, person} <- asker(ctx, turn), do: ready(person, roster, member)
  end

  # A chain's call runs on the guest plane, where the entry reads
  # readiness needs are not served: a member's readiness is read as the
  # person behind the calling turn, on their own plane, as the soul's
  # prompt index reads it (`Aqua.Loop.Turn`), and only decides whom an
  # ask reaches and whom a list names; nothing is written under that
  # context.
  defp asker(ctx, turn),
    do:
      Sanctum.Tenancy.continuation(
        ctx.instance,
        turn.requested_by,
        Context.athanor!(ctx),
        turn.origin,
        :assistant
      )

  defp ready(ctx, roster, member) do
    if Admission.member?(roster, member) do
      entry = Enum.find(roster, &(&1["name"] == member))
      status = Aqua.Models.model_status(ctx, [entry])[member]

      if ready_brain?(status),
        do: :ok,
        else: {:error, {:crew_unready, member, unready(status)}}
    else
      {:error, :not_addressable}
    end
  end

  @doc """
  Why a brain whose status (`Aqua.Models.model_status/2`) reads as it does
  takes no job, as the refusal names it (`t:unready/0`), or `:ready`.
  """
  @spec unready(Aqua.Models.status() | nil) :: unready() | :ready
  def unready({:ready, _}), do: :ready
  def unready(nil), do: :no_brain
  def unready({:missing, _}), do: :not_installed
  def unready({:needs_key, _}), do: :no_key
  def unready({:needs_model, _}), do: :no_model
  def unready({:program_missing, _}), do: :program_missing
  def unready({:program_disabled, _}), do: :program_disabled
  def unready({:program_unfit, _}), do: :program_unfit
  def unready({_unread, _}), do: :unavailable

  # A brain as a reader names it: its program's name, which its ready
  # status carries, or its reagent's name, then the model and the effort
  # the member runs it at, for a member is the three together.
  defp brain(%{"program" => program} = member, {:ready, name})
       when is_binary(program) and program != "",
       do: with_model(name, member)

  defp brain(%{"brain_ref" => ref} = member, _status) do
    reagent =
      case Prima.EntryRef.parse(ref || "") do
        {:ok, %{name: name}} -> name
        _ -> ref
      end

    with_model(reagent, member)
  end

  defp with_model(brain, member) do
    effort =
      case member["options"] do
        %{"effort" => effort} when is_binary(effort) and effort != "" -> "effort " <> effort
        _none -> nil
      end

    case Enum.reject([member["model"], effort], &(&1 in [nil, ""])) do
      [] -> brain
      said -> "#{brain} (#{Enum.join(said, ", ")})"
    end
  end

  defp task(""), do: {:error, {:invalid_argument, "crew.ask requires a non-empty 'task'"}}

  defp task(task) when byte_size(task) > @max_task_bytes,
    do: {:error, {:invalid_argument, "crew.ask takes a task of at most 32 KiB"}}

  defp task(_task), do: :ok

  @doc """
  A job's or a workspace thread's title as `operation` takes it: trimmed,
  1 to `title_max/0` code points of plain text on one line, and nil when
  absent or blank. The one rule both a hand-off and an opening hold a
  title to.
  """
  @spec parse_title(term(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def parse_title(nil, _operation), do: {:ok, nil}

  def parse_title(title, operation) when is_binary(title) do
    trimmed = if String.valid?(title), do: String.trim(title)

    cond do
      trimmed == "" ->
        {:ok, nil}

      is_nil(trimmed) or Regex.match?(@title_control, trimmed) ->
        {:error, {:invalid_argument, "#{operation} takes a 'title' of plain text on one line"}}

      length(String.codepoints(trimmed)) > @title_max ->
        {:error,
         {:invalid_argument, "#{operation} takes a 'title' of at most #{@title_max} characters"}}

      true ->
        {:ok, trimmed}
    end
  end

  def parse_title(_title, operation),
    do: {:error, {:invalid_argument, "#{operation} takes 'title' as text"}}

  @doc """
  The title a workspace thread the person opens with their own words
  starts with, one `parse_title/2` takes: the first line of the words
  that holds any, cut at the last space within `title_max/0` characters,
  counted as that rule counts them, or at that many where one word runs
  past it, for `workspace.open` on the person's road when they give no
  title. Aqua's first turn there names it like the person's others.
  """
  @spec title_from(String.t()) :: String.t()
  def title_from(words) do
    max = @title_max

    line =
      words
      |> String.split(["\r\n", "\n", "\r", "\u2028", "\u2029"])
      |> Enum.map(&plain/1)
      |> Enum.find("New work", &(&1 != ""))

    case String.codepoints(line) do
      points when length(points) <= max ->
        line

      points ->
        # `plain/1` leaves single spaces and none at either end, so the
        # last space within one more than the bound ends the last word
        # that fits.
        head = Enum.take(points, max + 1)

        case Enum.find_index(Enum.reverse(head), &(&1 == " ")) do
          nil -> points |> Enum.take(max) |> Enum.join()
          from_end -> head |> Enum.take(max - from_end) |> Enum.join()
        end
    end
  end

  # A line as a title holds it: what the title rule refuses a space, and
  # spaces run together.
  defp plain(line) do
    line
    |> String.replace(@title_control, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  @doc """
  A workspace thread's tags as `operation` takes them, measured as they
  are kept: each trimmed and written in lower case, 1 to `tag_max/0` code
  points of plain text on one line with no comma, a repeat dropped and
  their order kept, at most `tags_max/0` of them; nil when absent, which
  leaves a thread's tags as they are, and an empty list, which clears
  them. The one rule both Aqua's writes and the person's hold tags to;
  no declaration bounds them before it.
  """
  @spec parse_tags(term(), String.t()) :: {:ok, [String.t()] | nil} | {:error, term()}
  def parse_tags(nil, _operation), do: {:ok, nil}

  def parse_tags(tags, operation) when is_list(tags) do
    Enum.reduce_while(tags, {:ok, []}, fn tag, {:ok, acc} ->
      case parse_tag(tag, operation) do
        {:ok, tag} -> {:cont, {:ok, [tag | acc]}}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, parsed} -> kept_tags(parsed |> Enum.reverse() |> Enum.uniq(), operation)
      refused -> refused
    end
  end

  def parse_tags(_tags, operation),
    do: {:error, {:invalid_argument, "#{operation} takes 'tags' as a list of text"}}

  defp kept_tags(tags, operation) when length(tags) > @tags_max,
    do: {:error, {:invalid_argument, "#{operation} takes at most #{@tags_max} 'tags'"}}

  defp kept_tags(tags, _operation), do: {:ok, tags}

  defp parse_tag(tag, operation) when is_binary(tag) do
    # Measured as written, in lower case, which may hold more code points.
    trimmed = if String.valid?(tag), do: tag |> String.trim() |> String.downcase()

    cond do
      is_nil(trimmed) or trimmed == "" or Regex.match?(@title_control, trimmed) or
          String.contains?(trimmed, ",") ->
        {:error,
         {:invalid_argument,
          "#{operation} takes each tag as plain text on one line, not blank and with no comma"}}

      length(String.codepoints(trimmed)) > @tag_max ->
        {:error,
         {:invalid_argument, "#{operation} takes each tag of at most #{@tag_max} characters"}}

      true ->
        {:ok, trimmed}
    end
  end

  defp parse_tag(_tag, operation),
    do: {:error, {:invalid_argument, "#{operation} takes 'tags' as a list of text"}}

  defp titled(payload, nil), do: payload
  defp titled(payload, title), do: Map.put(payload, "title", title)

  # The card a job is on, by its key as the asking thread names it: its
  # first row's id, which the request names, and its title and text as
  # they read now, which the request keeps for the member to read.
  defp job_card(_ctx, _thread_id, nil), do: {:ok, nil}

  defp job_card(ctx, thread_id, key) when is_binary(key) do
    case Arca.Cards.read(Context.actor(ctx), thread_id, card: key, per_card: 0) do
      {:ok, %{cards: [%{card: card, key: named}]}} ->
        {:ok,
         %{
           id: card.id,
           as_read: %{
             "key" => named,
             "title" => card.fields["title"],
             "text" => card.fields["text"] || ""
           }
         }}

      {:error, :not_found} ->
        {:error, {:not_found, "card", key}}

      {:error, _unread} ->
        {:error, {:unavailable, "Cards"}}
    end
  end

  defp job_card(_ctx, _thread_id, _key),
    do: {:error, {:invalid_argument, "crew.ask takes 'card' as a card's key"}}

  defp with_card(payload, nil), do: payload
  defp with_card(payload, %{as_read: as_read}), do: Map.put(payload, "card_as_read", as_read)

  @doc """
  The scrolls a job hands over, as the row that hands it keeps them: each
  of `names` read by name under the caller's actor
  (`Aqua.Files.Packs.skill/2`), its body as written and its other files' names, in the order named. A
  name is given once, every scroll is one each harness carries
  (`Aqua.Files.Packs`), and the scrolls as a member reads them, each
  in its frame (`Aqua.Reader.scrolls/2`), hold no more bytes than one
  scroll's bound, so a job's post fits one line of the brain wire. A name
  this athanor has no scroll of, another athanor's included, refuses the
  whole call in a sentence naming it, before anything is written. None
  named is none.
  """
  @spec scrolls(Context.t(), term(), String.t()) ::
          {:ok, [%{String.t() => String.t() | [String.t()]}]} | {:error, term()}
  def scrolls(_ctx, nil, _operation), do: {:ok, []}

  def scrolls(%Context{} = ctx, names, operation) when is_list(names) do
    cond do
      not Enum.all?(names, &is_binary/1) ->
        {:error, {:invalid_argument, "#{operation} takes 'scrolls' as the names of scrolls"}}

      Enum.uniq(names) != names ->
        {:error, {:invalid_argument, "#{operation} names each scroll once"}}

      true ->
        with {:ok, scrolls} <- read_scrolls(ctx, names, operation),
             kept =
               for(s <- scrolls, do: %{"name" => s.name, "body" => s.body, "files" => s.files}),
             :ok <- within_bound(ctx.instance, kept, operation),
             do: {:ok, kept}
    end
  end

  def scrolls(_ctx, _names, operation),
    do: {:error, {:invalid_argument, "#{operation} takes 'scrolls' as a list of names"}}

  defp read_scrolls(ctx, names, operation) do
    names
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, kept} ->
      case Aqua.Files.Packs.skill(ctx, name) do
        {:ok, %{carried: true} = scroll} ->
          {:cont, {:ok, [scroll | kept]}}

        {:ok, _past_bound} ->
          {:halt,
           {:error,
            {:invalid_argument, "#{operation}: the scroll '#{name}' is too large for Aqua to use"}}}

        {:error, :not_found} ->
          {:halt,
           {:error,
            {:invalid_argument, "#{operation}: this athanor has no scroll named #{inspect(name)}"}}}

        # A bare name: the sentence names the full names it matches.
        {:error, {:invalid_argument, sentence}} ->
          {:halt, {:error, {:invalid_argument, "#{operation}: #{sentence}"}}}

        {:error, _unread} ->
          {:halt, {:error, {:unavailable, "Scrolls"}}}
      end
    end)
    |> then(fn
      {:ok, kept} -> {:ok, Enum.reverse(kept)}
      refused -> refused
    end)
  end

  @doc """
  Whether `scrolls`, and the card `card_as_read` when one is given, as a
  job's row keeps them, fit the bound one job carries as a member reads
  them (`Aqua.Reader.carried/2`): measured on what is rendered, each
  frame, delimiter and separator with it, the stand-in no shorter than
  the mark it becomes (`Aqua.Reader.deliver/3`). Past it, the refusal
  names `operation`, the bytes and the bound.
  """
  @spec within_bound(Prima.Instance.t(), [map()], String.t(), map() | nil) ::
          :ok | {:error, {:invalid_argument, String.t()}}
  def within_bound(%Prima.Instance{} = instance, scrolls, operation, card_as_read \\ nil) do
    carried = %{"scrolls" => scrolls, "card_as_read" => card_as_read}
    bytes = byte_size(Aqua.Reader.carried(carried, Aqua.Reader.token(instance)))

    most = Aqua.Files.Packs.max_bytes()
    named = if card_as_read, do: "the card and the scrolls", else: "the scrolls"

    if bytes <= most,
      do: :ok,
      else:
        {:error,
         {:invalid_argument,
          "#{operation}: #{named} named come to #{bytes} bytes as the member reads them, " <>
            "more than the #{most} one job carries"}}
  end

  defp with_scrolls(payload, []), do: payload
  defp with_scrolls(payload, scrolls), do: Map.put(payload, "scrolls", scrolls)

  # Absent is no files; a `files` that is present is true or false, and
  # anything else, null among them, is refused before a write.
  defp files_flag(:error), do: {:ok, false}
  defp files_flag({:ok, files}) when is_boolean(files), do: {:ok, files}

  defp files_flag(_files),
    do: {:error, {:invalid_argument, "crew.ask takes 'files' as true or false"}}

  # The files of the message the calling turn opened on, as references to
  # where they are stored: read as the person behind the turn, in the
  # turn's own thread. A message with none passes none. `nil` when the
  # ask asked for none, which keeps the request as it is without them.
  defp opening_files(_ctx, _turn, false), do: {:ok, nil}

  defp opening_files(ctx, %{message_id: id, thread_id: thread_id} = turn, true)
       when is_binary(id) do
    with {:ok, person} <- asker(ctx, turn) do
      case Tape.message(person, id) do
        {:ok, %{thread_id: ^thread_id} = row} ->
          {:ok,
           for(
             ref <- Aqua.Attachments.refs_of(row),
             do: %{"message_id" => row.id, "stored_name" => ref["stored_name"]}
           )}

        {:ok, _another_threads} ->
          {:ok, []}

        {:error, :not_found} ->
          {:ok, []}

        {:error, _} = refused ->
          refused
      end
    end
  end

  defp opening_files(_ctx, _turn, true), do: {:ok, []}

  defp with_files(payload, nil), do: payload
  defp with_files(payload, []), do: payload
  defp with_files(payload, files), do: Map.put(payload, "files", files)

  defp counted(answer, nil), do: answer
  defp counted(answer, files), do: Map.put(answer, :files, length(files))

  # A brain option is a named value of one of the kinds a brain declares
  # (`Prima.Model`); which names and values the member's brain takes is
  # checked when the job's turn opens (`Aqua.Loop.Turn`).
  defp options(nil), do: {:ok, %{}}

  defp options(%{"access" => _access}),
    do:
      {:error,
       {:invalid_argument,
        "crew.ask's options cannot name access: a crew member's access is set by the " <>
          "person, on the member's card on the Aqua page"}}

  defp options(%{} = options) do
    if Enum.all?(options, fn {name, value} ->
         is_binary(name) and name != "" and
           (is_binary(value) or is_integer(value) or is_boolean(value))
       end),
       do: {:ok, options},
       else:
         {:error,
          {:invalid_argument, "crew.ask takes 'options' as named strings, integers or booleans"}}
  end

  defp options(_options),
    do: {:error, {:invalid_argument, "crew.ask takes 'options' as an object"}}

  # ---------------------------------------------------------------------------
  # The consumer
  # ---------------------------------------------------------------------------

  @doc false
  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :crew_delivery_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @impl true
  def init(opts) do
    # Each opening drains as the first one does: this process lives across
    # them. Subscribed to the host's openings before the open ones are
    # read, so none is missed.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    Enum.each(Cyfr.Instances.open_instances(), &subscribe/1)
    send(self(), :drain_all)

    {:ok,
     %{
       tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
       quiet: Keyword.get(opts, :quiet, @quiet_seconds),
       wakes: %{}
     }}
  end

  @impl true
  def handle_info(
        %CrewPending{instance: %Prima.Instance{} = instance, athanor_id: athanor_id},
        state
      ) do
    {:noreply, drained(state, instance, athanor_id)}
  end

  # The wake a drain set for a thread's batch not yet quiet, or for one
  # still owed after a message landed: drained under the opening it was
  # set in, whose gate refuses a CYFR closed or opened again since. A
  # wake a newer drain replaced, whose message was already sent when it
  # was cancelled, is not the athanor's present one and does nothing.
  def handle_info(
        {:timeout, timer, {:batch_due, %Prima.Instance{} = instance, athanor_id}},
        state
      ) do
    key = {instance, athanor_id}

    case state.wakes do
      %{^key => ^timer} ->
        {:noreply, drained(%{state | wakes: Map.delete(state.wakes, key)}, instance, athanor_id)}

      _replaced ->
        {:noreply, state}
    end
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened, instance: instance}, state) do
    :ok = subscribe(instance)
    {:noreply, all_drained(state, instance)}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :closed, instance: instance}, state) do
    :ok = Cyfr.Bus.unsubscribe_global(instance, Cyfr.Bus.crew_deliveries())
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  def handle_info(:drain_all, state) do
    state = Enum.reduce(Cyfr.Instances.open_instances(), state, &all_drained(&2, &1))
    Process.send_after(self(), :drain_all, state.tick_ms)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp subscribe(instance), do: Cyfr.Bus.subscribe_global(instance, Cyfr.Bus.crew_deliveries())

  # One athanor drained under a ticket of its opening, and its wake set
  # when a batch there is due later.
  defp drained(state, instance, athanor_id) do
    case Gate.held(instance, fn -> drain(instance, athanor_id, state.quiet) end) do
      {:ok, {_drained, due}} -> wake(state, instance, athanor_id, due)
      {:error, _refused} -> state
    end
  end

  defp all_drained(state, instance) do
    case Gate.held(instance, fn -> drain_all(instance, state.quiet) end) do
      {:ok, dues} ->
        Enum.reduce(dues, state, fn {athanor_id, due}, state ->
          wake(state, instance, athanor_id, due)
        end)

      {:error, _refused} ->
        state
    end
  end

  # One wake an athanor of an opening, the one its newest drain asked
  # for: the batch's rows it read decide when it is due.
  defp wake(state, _instance, _athanor_id, nil), do: state

  defp wake(state, instance, athanor_id, due_ms) do
    key = {instance, athanor_id}
    with %{^key => earlier} <- state.wakes, do: Process.cancel_timer(earlier)
    timer = :erlang.start_timer(due_ms, self(), {:batch_due, instance, athanor_id})
    %{state | wakes: Map.put(state.wakes, key, timer)}
  end

  @doc """
  Drain every athanor of `instance`'s CYFR holding a crew record this
  consumer has not receipted. Answers each athanor's drain. Never raises.
  """
  @spec drain_all(Prima.Instance.t()) :: %{String.t() => drained()}
  def drain_all(%Prima.Instance{} = instance) do
    instance
    |> athanors()
    |> Map.new(&{&1, drain(instance, &1)})
  end

  defp drain_all(instance, quiet) do
    instance
    |> athanors()
    |> Enum.map(&{&1, instance |> drain(&1, quiet) |> elem(1)})
  end

  # The athanors holding a pending record, and those whose person holds a
  # marked seat in a shared thread: no wake reaches another person's
  # athanor at a send, so a tick finds a marked seat here.
  defp athanors(instance) do
    @kinds
    |> Enum.map(&Arca.Outbox.pending_athanors(instance, @consumer, &1))
    |> Enum.concat([Sanctum.SharedThreads.marked_athanors(instance)])
    |> Enum.flat_map(fn
      {:ok, athanors} ->
        athanors

      {:error, reason} ->
        Logger.warning("[Aqua.Crew] pending records not read: #{inspect(reason)}")
        []
    end)
    |> Enum.uniq()
  catch
    # A tick has no caller to answer to: a read that raises must not take
    # the consumer down, whose restart would tick again at once.
    kind, reason ->
      Logger.warning(
        "[Aqua.Crew] pending records not read: " <> Prima.LogFilter.format_exception(kind, reason)
      )

      []
  end

  @doc """
  Work the pending crew records of `instance`'s `athanor_id` under this consumer's claim on
  it: the requests, then the replies, each kind oldest first. Answers the
  count of each receipt outcome written; `:busy` when another holder has
  the claim; `{:stopped, reason}` when the claim was lost or a record
  could not be worked. A record a passing refusal left pending is
  counted under `"pending"`. The claim is given up when the drain ends.
  Never raises. The claim is `instance`'s activation's while it is the
  one that acts (`Arca.ControlPlane.owner?/2`), read at each drain; with
  that opening not acting the drain claims nothing and answers
  `{:error, :not_owner}`. A thread's canvas acts are told once five
  seconds have passed since the newest; a drain by hand sets no wake for
  a batch not yet quiet.
  """
  @spec drain(Prima.Instance.t(), String.t()) :: drained()
  def drain(%Prima.Instance{} = instance, athanor_id)
      when is_binary(athanor_id) and athanor_id != "",
      do: instance |> drain(athanor_id, @quiet_seconds) |> elem(0)

  # The drain, and when the athanor is due again: the milliseconds until
  # its earliest batch not yet quiet, 0 for a batch still owed after a
  # message landed, or nil.
  defp drain(instance, athanor_id, quiet) do
    lease_ms = @lease_ms
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    # Asked first without the claim, so a wake with nothing to do writes
    # nothing; asked again under it, where the answer counts.
    with {:ok, [_ | _]} <- pending(actor),
         {:ok, owner} <- owner(instance),
         {:ok, claim} <- JobClaims.claim(instance, @consumer, athanor_id, owner, lease_ms) do
      under_claim(actor, claim, %{lease_ms: lease_ms, quiet: quiet})
    else
      {:ok, []} -> {{:ok, %{}}, nil}
      {:busy, _claim} -> {:busy, nil}
      {:error, _} = refused -> {refused, nil}
    end
  catch
    kind, reason ->
      Logger.warning(
        "[Aqua.Crew] the crew records of #{athanor_id} were not drained: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )

      {{:error, :crashed}, nil}
  end

  defp owner(%Prima.Instance{activation: activation} = instance) do
    if Arca.ControlPlane.owner?(instance, activation),
      do: {:ok, activation},
      else: {:error, :not_owner}
  end

  # The athanor's pending records, each kind oldest first, then its
  # person's marked seats (`Sanctum.SharedThreads.marked/2`).
  defp pending(actor) do
    @kinds
    |> Enum.reduce_while({:ok, []}, fn kind, {:ok, acc} ->
      case Arca.Outbox.pending(actor, @consumer, kind) do
        {:ok, records} -> {:cont, {:ok, acc ++ records}}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, records} -> with {:ok, seats} <- marked(actor), do: {:ok, records ++ seats}
      refused -> refused
    end
  end

  defp marked(actor) do
    with {:ok, seats} <- Sanctum.SharedThreads.marked(actor.instance, actor.athanor_id),
         do: {:ok, Enum.map(seats, &%{kind: "seat", seat: &1})}
  end

  # The newest claim is given up at the end, whatever the drain did; a
  # drain that raised gives up the claim it took.
  defp under_claim(actor, claim, drain) do
    {answer, last, due} =
      try do
        worked(actor, claim, drain)
      catch
        kind, reason ->
          _ = JobClaims.release(actor.instance, claim)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    _ = JobClaims.release(actor.instance, last)
    {answer, due}
  end

  defp worked(actor, claim, drain) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(actor.instance),
         {:ok, records} <- pending(actor) do
      held =
        Map.merge(drain, %{
          instance: actor.instance,
          athanor_id: actor.athanor_id,
          claim: claim,
          slot: slot
        })

      worked(records, held)
    else
      {:error, :not_owner} -> {{:stopped, :not_owner}, claim, nil}
      {:error, _} = refused -> {refused, claim, nil}
    end
  end

  defp worked(records, held) do
    records
    |> Enum.reduce_while({%{}, MapSet.new(), held, nil}, fn record,
                                                            {counts, waiting, held, due} ->
      if MapSet.member?(waiting, lane(record)) do
        {:cont, {count(counts, "pending"), waiting, held, due}}
      else
        case work(record, held) do
          {:ok, outcome} ->
            renewed(counts, outcome, waiting, held, due)

          {:ok, outcome, again} ->
            renewed(counts, outcome, waiting, held, soonest(due, again))

          {:wait, reason} ->
            Logger.info("[Aqua.Crew] a #{record.kind} waits: #{inspect(reason)}")
            waiting = MapSet.put(waiting, lane(record))
            {:cont, {count(counts, "pending"), waiting, held, soonest(due, quiet_in(reason))}}

          {:stop, reason} ->
            {:halt, {{:stopped, reason}, waiting, held, due}}
        end
      end
    end)
    |> case do
      {%{} = counts, _waiting, held, due} -> {{:ok, counts}, held.claim, due}
      {stopped, _waiting, held, due} -> {stopped, held.claim, due}
    end
  end

  defp renewed(counts, outcome, waiting, held, due) do
    case JobClaims.renew(held.instance, held.claim, held.lease_ms) do
      {:ok, renewed} -> {:cont, {count(counts, outcome), waiting, %{held | claim: renewed}, due}}
      lost -> {:halt, {{:stopped, lost}, waiting, held, due}}
    end
  end

  defp quiet_in({:not_quiet, ms}), do: ms
  defp quiet_in(_reason), do: nil

  defp soonest(nil, due), do: due
  defp soonest(due, nil), do: due
  defp soonest(due, other), do: min(due, other)

  defp count(counts, outcome), do: Map.update(counts, outcome, 1, &(&1 + 1))

  # The records that must land in order: a room's requests to one member,
  # and the replies to one room.
  defp lane(%Prima.OutboxRecord{kind: "crew_request", snapshot: snapshot}),
    do: {:request, snapshot["room_thread_id"], snapshot["member"]}

  defp lane(%Prima.OutboxRecord{kind: "crew_reply", snapshot: snapshot}),
    do: {:reply, snapshot["asking_thread_id"]}

  # A workspace thread's openings in order, and every report to the daily
  # thread in order.
  defp lane(%Prima.OutboxRecord{kind: "workspace_open", snapshot: snapshot}),
    do: {:opening, snapshot["workspace_id"]}

  defp lane(%Prima.OutboxRecord{kind: "workspace_report"}), do: :report

  # A thread's canvas sends, in order.
  defp lane(%Prima.OutboxRecord{kind: "card_send", snapshot: snapshot}),
    do: {:card_send, snapshot["thread_id"]}

  # A page's sends of one scope, and a shared thread's of one seat.
  defp lane(%Prima.OutboxRecord{kind: "canvas_send", snapshot: snapshot}),
    do: {:canvas_send, snapshot["scope"]}

  defp lane(%{kind: "seat", seat: seat}), do: {:seat, seat.thread_id}

  # ---- one record ------------------------------------------------------------

  # `{:ok, outcome}` once its receipt is written, `{:wait, reason}` for a
  # refusal that may pass, or `{:stop, reason}`: the claim is lost.
  defp work(%Prima.OutboxRecord{kind: "crew_request", snapshot: snapshot} = record, held) do
    with {:ok, ctx} <- continuation(held.instance, record),
         {:ok, request} <- request_row(ctx, snapshot["request_id"]),
         :ok <- still_waiting(request) do
      # The member is held to readiness again: one that became unready
      # while the request waited answers it failed, before any child
      # thread or turn is made for it.
      with :ok <- ready(ctx, snapshot["member"]),
           {:ok, reach} <- Tape.reach(ctx, {:request, request}),
           {:ok, child} <- Tape.crew_thread(ctx, snapshot["room_thread_id"], snapshot["member"]) do
        deliver_request(ctx, record, request, child, reach, held)
      else
        {:error, reason} ->
          if undeliverable?(reason),
            do: failed(ctx, record, request, reason, held),
            else: {:wait, reason}
      end
    else
      {:error, reason} -> refused(record, reason, held)
    end
  end

  defp work(%Prima.OutboxRecord{kind: "crew_reply", snapshot: snapshot} = record, held) do
    [opening | _] = answers = snapshot["request_ids"]

    with {:ok, ctx} <- continuation(held.instance, record),
         {:ok, request} <- request_row(ctx, opening),
         {:ok, reach} <- Tape.reach(ctx, {:request, request}) do
      ctx
      |> Runner.send_message(snapshot["asking_thread_id"], reply_text(snapshot), reach,
        sent_by: snapshot["member"],
        reply: %{request: request, outcome: snapshot["outcome"], answers: answers},
        payload: reply_payload(ctx, record, answers),
        receipt: receipt(record, held, "applied")
      )
      |> delivered("applied", fn reason -> refused(record, reason, held) end)
    else
      {:error, reason} -> refused(record, reason, held)
    end
  end

  defp work(%Prima.OutboxRecord{kind: "workspace_open", snapshot: snapshot} = record, held) do
    with {:ok, ctx} <- continuation(held.instance, record),
         {:ok, opening} <- opening_row(ctx, snapshot),
         {:ok, reach} <- Tape.reach(ctx, {:opening, opening}) do
      ctx
      |> Runner.send_message(opening.thread_id, opening.content, reach,
        opening: opening,
        receipt: receipt(record, held, "applied")
      )
      |> delivered("applied", fn reason -> opening_refused(ctx, record, reason, held) end)
    else
      {:error, reason} -> refused(record, reason, held)
    end
  end

  defp work(%Prima.OutboxRecord{kind: "workspace_report"} = record, held) do
    with {:ok, ctx} <- continuation(held.instance, record),
         {:ok, daily} <- Aqua.Day.current(ctx),
         {:ok, reach} <- report_reach(ctx, record.snapshot) do
      report(ctx, daily, record, reach, held)
    else
      {:error, reason} -> refused(record, reason, held)
    end
  end

  defp work(%Prima.OutboxRecord{kind: "card_send", snapshot: snapshot} = record, held) do
    with {:ok, ctx} <- continuation(held.instance, record) do
      case Arca.Cards.batch(Sanctum.Context.actor(ctx), snapshot["thread_id"]) do
        {:ok, [_ | _] = batch} -> tell(ctx, record, batch, held)
        {:ok, []} -> closed(ctx, record, held)
        {:error, :not_found} -> closed(ctx, record, held)
        {:error, reason} -> {:wait, reason}
      end
    else
      {:error, reason} -> refused(record, reason, held)
    end
  end

  # A put marked a send in an own thread or on the shelf: once the
  # scope's sends pause, one message in the server's voice, sent as the
  # person under the record's origin, names the scope's state revision
  # the send read, in the workspace thread the scope is or, for the
  # shelf, the daily thread current when it is accepted. Its acceptance
  # reads the quiet again and writes the record's receipt; a workspace
  # thread deleted or archived first receipts it with nothing landed.
  defp work(%Prima.OutboxRecord{kind: "canvas_send", snapshot: snapshot} = record, held) do
    scope = snapshot["scope"]

    with {:ok, ctx} <- continuation(held.instance, record),
         :quiet <- quiet(Sanctum.Context.actor(ctx), :athanor, scope, held.quiet),
         {:ok, thread_id, standing} <- landing(ctx, scope),
         {:ok, reach} <- scope_reach(ctx, scope) do
      nudge = %{"scope" => scope, "revision" => snapshot["revision"]}

      ctx
      |> Runner.send_message(thread_id, Aqua.Reader.nudged(nudge), reach,
        nudge: %{scope: scope, quiet: held.quiet},
        standing: standing,
        payload: %{"nudge" => nudge},
        receipt: receipt(record, held, "applied")
      )
      |> case do
        {:ok, _accepted} -> {:ok, "applied"}
        {:error, :receipted} -> {:ok, "applied"}
        {:error, lost} when lost in [:taken, :lapsed] -> {:stop, lost}
        {:error, {:not_quiet, _ms} = not_quiet} -> {:wait, not_quiet}
        {:error, gone} when gone in @thread_gone -> refused(record, :workspace_gone, held)
        {:error, reason} -> refused(record, reason, held)
      end
    else
      {:not_quiet, _ms} = not_quiet -> {:wait, not_quiet}
      {:error, gone} when gone in @thread_gone -> refused(record, :workspace_gone, held)
      {:error, reason} -> refused(record, reason, held)
    end
  end

  # A shared thread's marked seat: once the thread's sends pause, one
  # message in the person's daily thread current when it is accepted, in
  # the server's voice, sent as the person under `programmatic`, naming
  # the thread and the marks. Its acceptance takes the marks under the
  # thread's lock and reads the quiet again; a seat that ended, or whose
  # marks a landing already took, lands nothing, and marks set again
  # since they were read are read again.
  defp work(%{kind: "seat", seat: seat}, held) do
    %{thread_id: thread_id} = seat

    # The seat is the athanor's owner's (`Sanctum.SharedThreads.marked/2`).
    with {:ok, %{owner_user_id: user_id}} <-
           Sanctum.Tenancy.Athanors.get(held.instance, held.athanor_id),
         {:ok, ctx} <-
           Sanctum.Tenancy.continuation(
             held.instance,
             user_id,
             held.athanor_id,
             "programmatic",
             :assistant
           ),
         :quiet <- quiet(Sanctum.Context.actor(ctx), {:seat, user_id}, thread_id, held.quiet),
         {:ok, thread} <- Sanctum.SharedThreads.get(held.instance, user_id, thread_id),
         {:ok, daily} <- Aqua.Day.current(ctx) do
      nudge = %{
        "thread" => thread_id,
        "seq" => seat.told_seq,
        "revision" => seat.told_revision
      }

      # The notice tells of the shared thread, and is beside it.
      reach = {:beside, %{"shared_thread_id" => thread_id, "title" => thread.name}}

      ctx
      |> Runner.send_message(daily.id, Aqua.Reader.nudged(nudge), reach,
        nudge: %{
          thread: thread_id,
          user_id: user_id,
          seq: seat.told_seq,
          revision: seat.told_revision,
          quiet: held.quiet
        },
        payload: %{"nudge" => thread_titled(nudge, thread.name)},
        claim: %{claim: held.claim, slot: held.slot}
      )
      |> case do
        {:ok, _accepted} -> {:ok, "applied"}
        {:error, lost} when lost in [:taken, :lapsed, :not_owner] -> {:stop, lost}
        {:error, {:not_quiet, _ms} = not_quiet} -> {:wait, not_quiet}
        {:error, :marks_moved} -> remarked(thread_id, held)
        {:error, reason} -> unmarked(reason)
      end
    else
      {:not_quiet, _ms} = not_quiet -> {:wait, not_quiet}
      {:error, reason} -> unmarked(reason)
    end
  end

  # The scope's sends paused: `:quiet` once `quiet` seconds passed since
  # the head's `sent_at`, else `{:not_quiet, milliseconds_left}`.
  defp quiet(actor, reader, scope, quiet) do
    case Arca.FrameState.read(actor, reader, scope, :head) do
      {:ok, %{sent_at: %DateTime{} = sent_at}} ->
        left =
          DateTime.diff(DateTime.add(sent_at, quiet, :second), DateTime.utc_now(), :millisecond)

        if left > 0, do: {:not_quiet, left}, else: :quiet

      {:ok, %{}} ->
        :quiet

      {:error, _} = refused ->
        refused
    end
  end

  # Where a page's send lands: the shelf's in the daily thread current
  # now, made if there is none; a workspace thread's in that thread,
  # which an archive refuses.
  defp landing(ctx, "daily:" <> _athanor) do
    with {:ok, daily} <- Aqua.Day.current(ctx), do: {:ok, daily.id, nil}
  end

  defp landing(_ctx, thread_id), do: {:ok, thread_id, true}

  defp thread_titled(nudge, title) when is_binary(title) and title != "",
    do: Map.put(nudge, "title", title)

  defp thread_titled(nudge, _title), do: nudge

  # Marks set again since they were read: the seat read again, and worked
  # with the marks it holds now; a seat no longer marked lands nothing.
  defp remarked(thread_id, held) do
    actor = Prima.Actor.in_athanor(held.instance, held.athanor_id)

    case marked(actor) do
      {:ok, seats} ->
        case Enum.find(seats, &(&1.seat.thread_id == thread_id)) do
          nil -> {:ok, "refused"}
          seat -> work(seat, held)
        end

      {:error, reason} ->
        {:wait, reason}
    end
  end

  # A seat that lands nothing has no receipt to write: one that ended or
  # whose marks are clear is done, and a refusal that may pass waits for
  # the next drain.
  defp unmarked(reason) do
    if reason in [:seat_gone, :unmarked] or undeliverable?(reason) do
      Logger.info("[Aqua.Crew] a marked seat lands nothing: #{inspect(reason)}")
      {:ok, "refused"}
    else
      {:wait, reason}
    end
  end

  # The report's files copied under its row on today's daily thread, an
  # earlier try's discarded first, then the row landed with its receipt;
  # a landing that fails leaves no copy.
  defp report(ctx, daily, %Prima.OutboxRecord{snapshot: snapshot} = record, reach, held) do
    id = report_id(record)

    with :ok <- place_copy(ctx, record, daily.id, id),
         {:ok, files} <-
           Aqua.Attachments.carried(ctx, snapshot["workspace_id"], snapshot["attachments"] || []),
         {:ok, refs} <- Aqua.Attachments.copy(ctx, daily.id, id, files) do
      ctx
      |> Runner.send_message(daily.id, report_text(snapshot), reach,
        id: id,
        sent_by: Prima.AgentRef.soul_name(),
        report: snapshot,
        kind: "report",
        workspace_id: snapshot["workspace_id"],
        attachments: refs,
        payload: report_payload(snapshot),
        receipt: receipt(record, held, "applied")
      )
      |> tap(&unlanded(&1, ctx, daily.id, id))
      |> delivered("applied", fn reason -> refused(record, reason, held) end)
    else
      {:error, reason} ->
        _ = Aqua.Attachments.discard(ctx, daily.id, id)
        refused(record, reason, held)
    end
  end

  # One message of a thread's batch: as many of its acts as fit in a
  # message's bound, oldest first, sent as the record's person in the
  # server's voice. Its acceptance judges the batch again under the
  # thread's lock; what it leaves is the thread's next batch, recorded by
  # the landing and due at once. It waits on no quiet when an answer is
  # anywhere in the batch, told in this message or a later one, or when
  # it is the rest of a batch told so.
  defp tell(ctx, %Prima.OutboxRecord{snapshot: snapshot} = record, batch, held) do
    {told, acts} = told(batch)
    at_once = snapshot["at_once"] == true or at_once?(Enum.map(batch, &canvas_act/1))

    case thread_reach(ctx, snapshot["thread_id"]) do
      {:ok, reach} -> tell(ctx, record, told, acts, at_once, reach, held)
      {:error, gone} when gone in @thread_gone -> closed(ctx, record, held)
      {:error, reason} -> refused(record, reason, held)
    end
  end

  defp tell(
         ctx,
         %Prima.OutboxRecord{snapshot: snapshot} = record,
         told,
         acts,
         at_once,
         reach,
         held
       ) do
    ctx
    |> Runner.send_message(snapshot["thread_id"], Aqua.Reader.canvas_sent(acts), reach,
      batch: %{
        rows: Enum.map(told, & &1.row.id),
        quiet: if(at_once, do: 0, else: held.quiet),
        person_id: ctx.user_id,
        origin: ctx.origin
      },
      standing: true,
      payload: %{"card_send" => %{"acts" => acts}},
      receipt: receipt(record, held, "applied")
    )
    |> case do
      {:ok, _accepted} -> {:ok, "applied", owed(ctx, snapshot["thread_id"])}
      {:error, :receipted} -> {:ok, "applied"}
      {:error, lost} when lost in [:taken, :lapsed] -> {:stop, lost}
      {:error, :batch_moved} -> work(record, held)
      {:error, {:not_quiet, _ms} = not_quiet} -> {:wait, not_quiet}
      {:error, gone} when gone in @thread_gone -> closed(ctx, record, held)
      {:error, reason} -> refused(record, reason, held)
    end
  end

  @doc """
  Whether a canvas's acts reach Aqua at once: an answer does, since the
  person waits on Aqua's next step; dismissals and changes alone wait
  for their batch to be quiet. `acts` are entries as a send takes them or
  as a message tells them, each with its `"act"`.
  """
  @spec at_once?([map()]) :: boolean()
  def at_once?(acts) when is_list(acts), do: Enum.any?(acts, &match?(%{"act" => "answer"}, &1))

  # What the thread owes once a message landed, read again: due at once
  # while its batch holds acts, the rest past a message's bound or a send
  # that joined while it was told, which its next drain delivers or wakes
  # for.
  defp owed(ctx, thread_id) do
    case Arca.Cards.batch(Sanctum.Context.actor(ctx), thread_id) do
      {:ok, [_ | _]} -> 0
      _none -> nil
    end
  end

  # The oldest acts of a batch whose message fits in a message's bound,
  # one always, each as Aqua reads it.
  defp told([first | rest]) do
    Enum.reduce_while(rest, {[first], [canvas_act(first)]}, fn told, {rows, acts} ->
      acts_more = acts ++ [canvas_act(told)]

      if byte_size(Aqua.Reader.canvas_sent(acts_more)) <= Admission.max_message_bytes(),
        do: {:cont, {rows ++ [told], acts_more}},
        else: {:halt, {rows, acts}}
    end)
  end

  # One act of a canvas's send as its message lists it: the card's first
  # row's id, its key and title as it reads now, the act and its values,
  # and the canvas that sent it, version included.
  defp canvas_act(%{row: row, card: card, key: key}) do
    act = Tape.payload(row)["card"]

    act
    |> Map.take(~w(act labels words set canvas))
    |> Map.merge(%{"card" => card.id, "key" => key, "title" => card.fields["title"]})
  end

  # A record with nothing to tell, or whose thread is archived or gone,
  # receipted under the thread's lock (`Arca.Cards.close_record/4`): a
  # thread opened again since keeps it pending, and its batch is read
  # again.
  defp closed(ctx, record, %{claim: claim, slot: slot} = held) do
    case Arca.Cards.close_record(Sanctum.Context.actor(ctx), record, claim, slot) do
      {:ok, outcome} -> {:ok, outcome}
      {:error, :receipted} -> {:ok, "refused"}
      {:error, :batch_waiting} -> work(record, held)
      {:error, lost} when lost in [:taken, :lapsed] -> {:stop, lost}
      {:error, reason} -> {:stop, reason}
    end
  end

  # The request delivered into the member's own thread, its files copied
  # under the delivered row first, as a report's are: an earlier try's
  # copies discarded at its recorded place, this try's place recorded
  # before its first byte, and a landing that fails leaves no copy. A copy
  # that cannot be made ends the request with the member's failed reply
  # saying why; one that may pass waits.
  defp deliver_request(ctx, record, request, child, reach, held) do
    id = request_copy_id(record)
    snapshot = record.snapshot
    files = request_files(request)

    with :ok <- place_copy(ctx, record, child.id, id),
         {:ok, files} <- ctx |> Aqua.Attachments.carried(request.thread_id, files) |> kept(),
         {:ok, refs} <- Aqua.Attachments.copy(ctx, child.id, id, files) do
      ctx
      |> Runner.send_message(child.id, request.content, reach,
        id: id,
        sent_by: request.sent_by,
        request: request,
        crew: %{options: snapshot["options"]},
        attachments: refs,
        payload: delivered_payload(request),
        receipt: receipt(record, held, "applied")
      )
      |> tap(&unlanded(&1, ctx, child.id, id))
      |> delivered("applied", fn reason -> failed(ctx, record, request, reason, held) end)
      |> tap(&announce_delivered(&1, ctx, request))
    else
      {:error, reason} ->
        _ = Aqua.Attachments.discard(ctx, child.id, id)

        if uncopyable?(reason),
          do: failed(ctx, record, request, reason, held),
          else: {:wait, reason}
    end
  end

  # The request delivered, told to its room again now that the member's
  # thread stands; a request answered failed instead is told by its reply.
  defp announce_delivered({:ok, "applied"}, ctx, request),
    do: Tape.announce(ctx, request.thread_id, :request, request)

  defp announce_delivered(_answer, _ctx, _request), do: :ok

  # A request's file that is gone, or whose thread went with it, is one
  # the member is not given: the person reads that it is no longer kept.
  defp kept({:error, :not_a_post}), do: {:error, :attachment_missing}
  defp kept(answer), do: answer

  # Where a request's files are stored: a person's request held its own,
  # under its id; Aqua's names the files of the message its turn answered
  # (`files`, `ask/2`), each under that message. Both are of the request's
  # thread, which the copy holds them to (`Aqua.Attachments.carried/3`).
  defp request_files(request) do
    payload = Tape.payload(request)
    own = for ref <- payload["attachments"] || [], do: carried_ref(request.id, ref)
    named = for ref <- payload["files"] || [], do: carried_ref(ref["message_id"], ref)
    own ++ named
  end

  defp carried_ref(message_id, ref),
    do: %{"message_id" => message_id, "stored_name" => ref["stored_name"]}

  # A copy that no retry makes: the athanor's storage is full, a file of
  # the request is gone, or the request's thread with it.
  defp uncopyable?(reason),
    do:
      reason in [:storage_full, :too_many_attachments, :attachment_too_large] or
        undeliverable?(reason)

  defp unlanded({:ok, _landed}, _ctx, _thread_id, _id), do: :ok
  defp unlanded(_refused, ctx, thread_id, id), do: Aqua.Attachments.discard(ctx, thread_id, id)

  # The opening a record names, which must still be its workspace
  # thread's: a thread gone is a record with nothing to deliver.
  defp opening_row(ctx, %{"opening_id" => id, "workspace_id" => workspace_id})
       when is_binary(id) do
    case Tape.message(ctx, id) do
      {:ok, %{kind: "opening", thread_id: ^workspace_id} = row} -> {:ok, row}
      {:ok, _other} -> {:error, :not_a_workspace}
      {:error, :not_found} -> {:error, :workspace_gone}
      {:error, _} = refused -> refused
    end
  end

  defp opening_row(_ctx, _snapshot), do: {:error, :not_a_workspace}

  # What an earlier try of this report stored goes before this try
  # copies: its place is recorded, and committed, before its first byte
  # (`Arca.ConsumerReceipts.place/4`), so a try that died leaves it
  # known, and its bytes are discarded there whatever became of the
  # thread that place was under. Then this try records its own place,
  # today's thread.
  defp place_copy(ctx, record, thread_id, id) do
    actor = Sanctum.Context.actor(ctx)
    source = Prima.OutboxRecord.source(record)

    with :ok <- discard_earlier(ctx, Arca.ConsumerReceipts.placed(actor, @consumer, source)),
         :ok <- Aqua.Attachments.discard(ctx, thread_id, id) do
      Arca.ConsumerReceipts.place(actor, @consumer, source, %{
        thread_id: thread_id,
        message_id: id
      })
    end
  end

  defp discard_earlier(ctx, {:ok, %{thread_id: thread_id, message_id: id}}),
    do: Aqua.Attachments.discard(ctx, thread_id, id)

  defp discard_earlier(_ctx, :none), do: :ok
  defp discard_earlier(_ctx, {:error, _} = refused), do: refused

  @doc false
  # The report's row id, decided by its record: every try of one delivery
  # stores its copies under the same id, so a later try finds and
  # discards an earlier one's on the same daily thread.
  @spec report_id(Prima.OutboxRecord.t()) :: String.t()
  def report_id(%Prima.OutboxRecord{} = record), do: record_id(record, "msg_rpt_")

  @doc false
  # The delivered request's row id, decided by its record as a report's
  # is: every try copies the request's files under the same id.
  @spec request_copy_id(Prima.OutboxRecord.t()) :: String.t()
  def request_copy_id(%Prima.OutboxRecord{} = record), do: record_id(record, "msg_req_")

  # The row id every try of one delivery writes: the record's digest.
  defp record_id(%Prima.OutboxRecord{} = record, prefix) do
    %{source_kind: kind, source_id: id, source_revision: revision} =
      Prima.OutboxRecord.source(record)

    digest =
      :crypto.hash(:sha256, Enum.join([record.kind, kind, id, revision], "\n"))
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 26)

    prefix <> digest
  end

  # What a report says: the summary the soul wrote in the workspace
  # thread; the server's `error` report says Aqua could not run there, and
  # why; a report with no summary says the thread is done.
  defp report_text(%{"outcome" => "error", "title" => title} = snapshot) do
    case String.trim(snapshot["summary"] || "") do
      "" -> "Aqua could not run the workspace thread \"#{title}\"."
      why -> "Aqua could not run the workspace thread \"#{title}\": #{why}"
    end
  end

  defp report_text(%{"summary" => summary} = snapshot) when is_binary(summary) do
    case String.trim(summary) do
      "" -> done(snapshot)
      text -> text
    end
  end

  defp report_text(snapshot), do: done(snapshot)

  defp done(%{"title" => title}), do: "The workspace thread \"#{title}\" is done."

  # What a report row names beside its text: the workspace thread and its
  # title, the outcome, the turn it came from, whose read threads a turn
  # reading it joins (`from_turn`), the read threads the record kept, and
  # whether its summary was cut.
  defp report_payload(snapshot) do
    %{
      "workspace" => snapshot["workspace_id"],
      "title" => snapshot["title"],
      "outcome" => snapshot["outcome"],
      "from_turn" => snapshot["turn_id"],
      "read_threads" => snapshot["read_threads"] || [],
      "truncated" => snapshot["truncated"] == true
    }
  end

  # A send's answer: landed with its receipt, a receipt already there, a
  # lost claim, a refusal that may pass, or one that cannot.
  defp delivered({:ok, _accepted}, outcome, _cannot), do: {:ok, outcome}
  defp delivered({:error, :receipted}, outcome, _cannot), do: {:ok, outcome}

  defp delivered({:error, lost}, _outcome, _cannot) when lost in [:taken, :lapsed],
    do: {:stop, lost}

  defp delivered({:error, reason}, _outcome, cannot) do
    if undeliverable?(reason), do: cannot.(reason), else: {:wait, reason}
  end

  # A request that cannot be delivered answers itself on its room: a
  # `failed` reply from the member saying why, with the `refused` receipt
  # in its transaction; a room that takes none any more leaves the
  # receipt alone, as does a request the person's stop of its room ended,
  # which nothing answers.
  defp failed(_ctx, record, _request, :request_ended, held),
    do: refused(record, :request_ended, held)

  defp failed(ctx, %Prima.OutboxRecord{} = record, request, reason, held) do
    case Tape.reach(ctx, {:request, request}) do
      {:ok, reach} -> failed(ctx, record, request, reason, reach, held)
      {:error, cannot} -> refused(record, cannot, held)
    end
  end

  defp failed(ctx, %Prima.OutboxRecord{snapshot: snapshot} = record, request, reason, reach, held) do
    member = snapshot["member"]

    ctx
    |> Runner.send_message(
      snapshot["room_thread_id"],
      "#{member} could not be reached: #{Aqua.Ops.render_refusal(reason)}",
      reach,
      sent_by: member,
      reply: %{request: request, outcome: "failed", answers: [request.id]},
      payload: %{"answers" => [request.id]},
      receipt: receipt(record, held, "refused")
    )
    |> delivered("refused", fn cannot -> refused(record, cannot, held) end)
  end

  # An opening whose delivery is refused for good: the daily thread is
  # told why its work could not start, by the server's `error` report
  # with the refused receipt in its transaction (`Aqua.Tape.refuse_opening/4`),
  # unless nobody is left to tell or the work was never refused
  # (`@untold`), when the receipt alone is written.
  defp opening_refused(ctx, %Prima.OutboxRecord{snapshot: snapshot} = record, reason, held) do
    if reason in @untold or not undeliverable?(reason) do
      refused(record, reason, held)
    else
      ctx
      |> Tape.refuse_opening(snapshot["workspace_id"], snapshot["opening_id"], %{
        receipt: receipt(record, held, "refused"),
        summary: "the work could not start (#{Aqua.Ops.render_refusal(reason)})",
        person_id: snapshot["person_id"],
        origin: snapshot["origin"]
      })
      |> case do
        {:ok, _thread} -> {:ok, "refused"}
        {:error, :receipted} -> {:ok, "refused"}
        {:error, lost} when lost in [:taken, :lapsed] -> {:stop, lost}
        {:error, untold} -> refused(record, untold, held)
      end
    end
  end

  # The receipt alone, under the claim and this member's slot.
  defp refused(
         %Prima.OutboxRecord{} = record,
         reason,
         %{instance: instance, claim: claim, slot: slot}
       ) do
    if undeliverable?(reason) do
      Logger.info(
        "[Aqua.Crew] the #{record.kind} of #{record.source_kind} #{record.source_id} is " <>
          "undeliverable: #{inspect(reason)}"
      )

      case Arca.ConsumerReceipts.record(
             Prima.Actor.in_athanor(instance, record.athanor_id),
             claim,
             slot,
             receipt_of(record, "refused")
           ) do
        :ok -> {:ok, "refused"}
        {:error, :receipted} -> {:ok, "refused"}
        lost when lost in [:taken, :lapsed] -> {:stop, lost}
        {:error, reason} -> {:stop, reason}
      end
    else
      {:wait, reason}
    end
  end

  defp undeliverable?(reason) when reason in @undeliverable, do: true
  defp undeliverable?({:limit_reached, _cap, _value}), do: true

  # An unready member cannot take the job until a person acts; the reads
  # that would tell are an outage that may pass.
  defp undeliverable?({:crew_unready, _member, reason}), do: reason != :unavailable
  defp undeliverable?(_reason), do: false

  defp continuation(
         %Prima.Instance{} = instance,
         %Prima.OutboxRecord{athanor_id: athanor_id, snapshot: snapshot}
       ),
       do:
         Sanctum.Tenancy.continuation(
           instance,
           snapshot["person_id"],
           athanor_id,
           snapshot["origin"],
           :assistant
         )

  # A request the person's stop of its room ended is delivered nowhere,
  # before its member's thread is made; the acceptance asks again under
  # its lock (`Arca.TurnStorage.accept_message/3`).
  defp still_waiting(%{status: "pending"}), do: :ok
  defp still_waiting(_request), do: {:error, :request_ended}

  # The request row a record names, which must still be a request.
  defp request_row(ctx, request_id) when is_binary(request_id) do
    case Tape.message(ctx, request_id) do
      {:ok, %{addressee: member, sent_by: sent_by} = row}
      when is_binary(member) and is_binary(sent_by) ->
        {:ok, row}

      {:ok, _not_a_request} ->
        {:error, :not_addressable}

      {:error, _} = refused ->
        refused
    end
  end

  defp request_row(_ctx, _request_id), do: {:error, :not_addressable}

  # A report's reach (`Aqua.Tape.reach/2`): its reporting turn's, or, for
  # the server's report of an opening refused before any turn, that
  # opening's.
  defp report_reach(ctx, %{"turn_id" => turn_id}) when is_binary(turn_id),
    do: Tape.reach(ctx, {:turn, turn_id})

  defp report_reach(ctx, %{"opening_id" => opening_id}) when is_binary(opening_id) do
    with {:ok, opening} <- Tape.message(ctx, opening_id), do: Tape.reach(ctx, {:opening, opening})
  end

  defp report_reach(_ctx, _snapshot), do: {:error, :no_cause}

  # A state notice's reach: a workspace thread's state tells of that
  # thread's work, beside the chat its work was asked beside; the shelf
  # tells of no chat.
  # A person's acts in a canvas: in a workspace thread's, beside the chat
  # its work was asked beside; in any other thread of theirs, their own
  # act outside any chat.
  defp thread_reach(ctx, thread_id) do
    case Arca.ThreadStorage.get(Sanctum.Context.actor(ctx), thread_id) do
      {:ok, %{kind: "workspace"}} -> Tape.reach(ctx, {:workspace, thread_id})
      {:ok, _own} -> {:ok, :no_chat}
      {:error, _} = unread -> unread
    end
  end

  defp scope_reach(_ctx, "daily:" <> _athanor), do: {:ok, :no_chat}

  defp scope_reach(ctx, workspace_id) when is_binary(workspace_id),
    do: Tape.reach(ctx, {:workspace, workspace_id})

  # The delivered row names the request it carries, which the child
  # turn's reply answers, and the soul's turn it came from, whose read
  # threads the member's turn reads with it; it carries the card and the
  # scrolls the request kept, which the member reads after the job
  # (`Aqua.Reader.carried/2`), never the card as it reads later; it
  # references the request's attachments, which stay stored under the
  # request's own row.
  defp delivered_payload(request) do
    payload = Tape.payload(request)

    from_turn =
      case payload do
        %{"from_turn" => turn_id} when is_binary(turn_id) -> %{"from_turn" => turn_id}
        _ -> %{}
      end

    from_turn
    |> Map.merge(%{"request_id" => request.id, "from_thread" => request.thread_id})
    |> Map.merge(Map.take(payload, ["card_as_read"]))
    |> with_scrolls(List.wrap(payload["scrolls"]))
  end

  defp reply_text(%{"text" => text, "member" => member}) do
    case String.trim(text || "") do
      "" -> "#{member} needs you."
      _ -> text
    end
  end

  # What a reply row names beside its text: the child turn it came from,
  # whose read threads a turn reading it joins, and the child thread to
  # open; the requests it answers; and whether its text was cut.
  defp reply_payload(ctx, %Prima.OutboxRecord{source_id: turn_id, snapshot: snapshot}, answers) do
    base = %{
      "from_turn" => turn_id,
      "answers" => answers,
      "truncated" => snapshot["truncated"] == true
    }

    case Tape.turn(ctx, turn_id) do
      {:ok, turn} -> Map.put(base, "from_thread", turn.thread_id)
      {:error, _} -> base
    end
  end

  defp receipt(record, %{claim: claim, slot: slot}, outcome),
    do: %{receipt: receipt_of(record, outcome), claim: claim, slot: slot}

  defp receipt_of(record, outcome) do
    record
    |> Prima.OutboxRecord.source()
    |> Map.merge(%{consumer: @consumer, outcome: outcome})
  end
end
