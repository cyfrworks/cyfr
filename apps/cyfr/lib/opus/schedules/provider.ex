# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.Provider do
  @moduledoc """
  The `schedule` tool: creating, listing, updating, pausing, resuming and
  deleting an athanor's recurring runs of a reagent's function
  (`Arca.CronSchedule`), and telling the scheduler
  (`Opus.Schedules.Scheduler`) what changed. A schedule's `concurrency`
  — `forbid` (the default) or `allow` — says whether a due occurrence may
  run while another of the same schedule is still open. Its `missed_runs`
  — `skip` (the default) or `catch_up` with a `catch_up_limit` of 1 to
  `Opus.Schedules.Scheduler.max_catch_up/0` — says what becomes of the due
  times the CYFR missed (`Opus.Schedules.Scheduler`).

  One contract for every caller (`ARCHITECTURE.md` §1.2). An `update` names
  the `definition` it read (`get` and `list` answer it), and is refused when
  that moved since (`Arca.CronSchedule.update/4`, under the row's lock) or
  when it names none; what it does not name it does not write. A `pause`, a
  `resume` and a `delete` are held to a definition the same way where they
  name one. A `create` is described by its own preflight
  (`described_create/2`), so a request that names no time, or a function its
  reagent does not have, is refused before anyone is asked. A `list` answers
  whether `more` remain and the `next_offset` to ask for, and `order:
  next_run` lists the active schedules that will run, soonest of all first. An
  `update`, a `pause`, a `resume` and a `delete` have one description
  (`described_live/2`): the live schedule they name, what it runs once they
  are done, and its id and definition bound into the call, so a card takes the
  schedule it shows, as it shows it, or nothing. A `delete` answers the id and
  the name it took.

  Every action reads rows of kind `schedule` only: a feed shares the
  table (`Opus.Feeds`), but its id or name is `not_found` here, `list`
  omits it, and the schedules' cap counts schedules alone. Every write
  that commits announces the row (`Cyfr.ScheduleChanges`): `changed`
  after a create, an update, a pause, a resume or a re-resolve, and
  `removed` after a delete.

  The streams (`streams/0`) are canvas-readable, each declaring a shape,
  taking no subject, and carrying the delivery contract
  (`Compendium.Canvas.catalog/1`):

    * `schedules.changes` rides the athanor's schedules topic. Its
      refresh is every live schedule of the athanor, paused ones
      included, as `changed` (`live_schedules/2`). An item is a
      schedule, which leaves as `removed`.
    * `schedule_runs.changes` rides the athanor's schedule runs topic. Its
      refresh is the athanor's 20 newest occurrences of schedules
      (`recent_runs/2`). An item is an occurrence, which never leaves; a
      schedule that failed before it claimed any occurrence is told with
      no `occurrence_id`, a change that names no item.

  Neither carries a schedule's input, pinned reference, maker or feed columns.

  A third is an app's and no canvas's, so it declares no shape:

    * `schedule_answers.changes` rides the topic of the app the frame is
      bound to (`bind: :frame`), which the gate supplies and refuses to a
      visit and a shared thread's frame. Its refresh is the last answer of
      each schedule the app asked for (`app_answers/2`), as `answered`. A
      newer one follows as its run ends (`Cyfr.ScheduleChanges.answered/4`),
      and `removed` once an edit or a delete let go of it.

  ## A reagent's call

  A schedule of a reagent runs one function of it: its input is the
  run's call document (`Prima.Call`), `{"function": name, "args": {…}}`,
  exactly those two members, its function a canonical name. It is
  required when a schedule of a reagent is made, or a line for Aqua is
  turned into one, and an update that names an input names a call; any
  other input is `invalid_argument` and nothing is written. So is a
  function the version it would run does not have, as its entry lists
  them (`Compendium.inspect_entry/2`), at a create, a new input, a new
  reference and a re-resolve; the arguments are the run's to check. Each
  fire runs the call as it is stored (`Opus.Schedules.Scheduler`).

  A fire carries no key, so a key narrowed to named tools creates,
  updates, resumes and re-resolves only a schedule of a reagent it names
  (`Sanctum.ApiKey.admit_tool/2`), whatever the update changes, and so no
  line for Aqua; it lists, pauses and deletes any.

  ## Whose schedule it is

  A schedule keeps who set it (`set_by`), written at create from the call
  itself and never an argument, by the function that says who started a run
  (`Opus.Record.starter/2`): Aqua, when a turn made it or asked for it, the
  person signed in, on a page or a paired device, the app whose request the
  person approved, or the API key. The schedule is the caller of its runs,
  and each answer comes back to it: it passes each end on to who set it
  (`Opus.Schedules.Scheduler`), unless it is
  `quiet`. An end for Aqua starts a turn as a line for Aqua
  does, so what such a schedule runs, its time and `quiet` are its person's
  alone to change, as a line's are. An end for an app is the app's to read, on
  `schedule_answers.changes`, and nothing waits for it. What an app asks to
  change, pause, resume or end is one it set: another's is not found, as one
  that is not there. An end for the
  person is a card of the system layer's: `answers` reads what waits for
  them and `close_answer` takes one, both the person's own
  (`consent: :interactive`), so no key, frame or running chain reads or
  closes what a person is shown.

  ## A line for Aqua

  A schedule may hold a line for Aqua instead of a reagent's call: reference
  `agent:local.aqua` (`Arca.CronSchedule.aqua_line/0`) and input
  `{"line": text}`, since each fire is a turn of Aqua
  as the schedule's person, with nobody present (`Aqua.ScheduleTurns`).
  What Aqua reads when one fires is its line, its time and its room
  (`thread_id`, set at create and never changed). Only that person makes
  one, turns a schedule into one or out of one, or changes its line or its
  time (`cron_expression`, `at`): in their own signed-in session
  (`aqua_writer/1`), or through a turn of theirs, the soul's or a crew
  member's alike, named by the call's turn lineage (`writer/2`). A key's call, a
  tincture's and any other caller is refused `:schedule_turns_by_person`, and
  the store holds the same rule in its write's transaction
  (`Arca.CronSchedule.update/4`). Its name is a label, by which the fire's
  line and its runs' ends read: renaming, pausing, resuming and deleting one are a schedule's
  ordinary writes, as for any schedule (a key narrowed to named tools
  neither renames nor resumes one). No other agent is a schedule's
  reference, and an Aqua line has no version to re-resolve.

  ## From a turn

  `create`, `update`, `pause`, `resume` and `delete` take the in-chain
  plane as well; `re_resolve` stays external. A chain's call is a turn's
  own or nothing: the open turn the gate's turn lineage names, in the
  caller's athanor, at the lineage's fence, asked for by its person
  (`Arca.TurnStorage.own_turn/3`). A call a page in Aqua's browser made
  through the turn (the gate's `called_by_page` mark, stamped from the
  step's purpose, `Aqua.Loop`) is the page's, not the turn's, and is
  refused `:schedule_by_page`; a reagent's call, one carrying a run's
  lineage or none, `:schedule_by_reagent`; and one naming a turn no
  longer open `:schedule_turn_ended`.

  A turn's own call writes only when the turn is the person's: it runs
  under a sign-in with no key and no frame, and belongs to work the person
  began or a schedule of theirs began, which its row's origin records
  (`interactive` or `schedule`), or `:schedule_turn_not_yours`. That
  covers the soul's turn and a crew member's alike, by decision: a
  member's job turn and the soul's turn a member's reply opens carry the
  origin of the work they belong to (`Aqua.Crew` carries the asking turn's
  origin onto the job and its reply), so a reply inside the person's own
  work writes as the person's turn does, and one inside work a key or an
  app began (`programmatic`, `webhook`) writes nothing.
  A schedule a turn makes records the turn's agent as its `maker` and,
  when the turn works under a workspace thread, that thread as its
  `thread_id`, where its fires land (`Aqua.ScheduleTurns`); both come from
  the lineage and the turn's row, never the arguments. It keeps the chat
  the turn was asked beside too (`beside`).

  A turn's `create` of a reagent's schedule makes none itself: it opens
  the person's Schedules form (`Aqua.Loop`), and what the form then
  creates names that turn (`asked_by_turn`) and is made for its agent,
  thread and chat. Only the person signed in names one, and only a turn of
  theirs that they or a schedule began.

  ## One time

  `at` in place of `cron_expression` sets a schedule for one time, at
  least a minute and at most a year ahead, rounded up to the minute: the
  row holds the cron expression naming that minute in UTC and `once`. It
  fires once, however late (`Arca.ScheduleOccurrences.claim/3`), and is
  removed when that occurrence's run ends, unless the schedule was given
  another time since (`Arca.CronSchedule.record_run/3`), or that end waits to be
  handed over or reached nobody: the handing over, or the edit that drops it,
  removes it then, and such an edit answers the receipt a delete does. An update naming
  neither keeps a once schedule's cursor and a `cron_expression` makes it
  recurring. A pause ends a fire claimed and not yet started and puts its
  time back (`Arca.CronSchedule.update/4`), and a resume fires a once
  schedule whose time has passed at once.

  The cap is the platform setting `max_schedules_per_athanor` (0 is no
  ceiling), read at each create and handed to `Arca.CronSchedule.create/2`,
  which counts the athanor's non-deleted schedules, a paused one included,
  and inserts in one transaction under the database's write lock.
  """

  # The one kind of row this tool reads and writes.
  @kind "schedule"

  # A schedule's line for Aqua, and the longest line a person may send.
  @aqua_line Arca.CronSchedule.aqua_line()
  @max_line_bytes 32 * 1024

  # A reagent's schedule's input, as a refusal says it must be.
  @call_input "A reagent's schedule takes its call as its input: " <>
                "{\"function\": name, \"args\": {…}}, its function a canonical name"

  @input_description "For a reagent, the call each fire runs: " <>
                       "{\"function\": name, \"args\": {…}}, the function by its canonical " <>
                       "name (e.g. 'api#fetch') and its arguments; for a line for Aqua " <>
                       "(reference agent:local.aqua), {\"line\": text} (create/update)"

  @quiet_description "true keeps what its runs answer with the runs. By default each answer, " <>
                       "error or failed run reaches whoever set the schedule, one message each: " <>
                       "Aqua as a turn in the thread it was set from or your daily thread, you as " <>
                       "a card; one an API key set reaches nobody, so read its runs; an empty " <>
                       "answer, or the same as the last one, sends nothing " <>
                       "(create/update)"

  @definition_description "The schedule's definition as read: get or list it first and send the " <>
                            "definition it answers. An update needs one; a pause, resume or delete " <>
                            "may name one. The act is refused as changed when the schedule it names " <>
                            "is another, or anything an update writes moved since: its name, time, " <>
                            "reference, input, quiet, chat, overlapping runs or missed-run policy; " <>
                            "a fire or a pause does not move it"

  # What a person reads of a schedule's arguments on a card.
  @schedule_labels [
    {"name", "Name"},
    {"cron_expression", "Time (cron, UTC)"},
    {"time", "Time"},
    {"at", "Once at"},
    {"reference", "Runs"},
    {"input", "Input"},
    {"quiet", "Keeps its answers to itself"},
    {"asked_by_turn", "Asked by turn"},
    {"concurrency", "Overlapping runs"},
    {"missed_runs", "Missed runs"},
    {"catch_up_limit", "Catch up at most"}
  ]

  # What a person reads of the live schedule a card names: which one, what
  # it runs, and what the call names it by.
  @live_labels [{"schedule", "Schedule"}, {"name", "Schedule"}, {"runs", "Runs"}]
  @live_codes [{"schedule_id", "Id"}, {"definition", "Definition"}]

  @behaviour Prima.Provider

  @impl true
  def service, do: "opus"

  alias Cyfr.Bus.{ScheduleAnswer, ScheduleRun}
  alias Cyfr.ScheduleChanges
  alias Opus.Schedules.Answer
  alias Prima.Canvas.Shape
  alias Prima.Question.Caller
  alias Sanctum.{Context, Refusals}

  # The newest occurrences a `schedule_runs.changes` subscriber is handed
  # first.
  @recent_runs 20

  # A day: the longest a grant on either stream lives.
  @deadline_bound 86_400

  # Fifteen minutes: how long a picture of either stream stands before it
  # is read again. Each change is announced, so a read only mends one the
  # bus lost.
  @stale_after 900

  require Logger

  @impl true
  def tools do
    alias Prima.{Arg, Operation}

    [
      Operation.tool(
        [
          Operation.new(
            "schedule",
            "create",
            "Create schedule",
            [
              Arg.new("name", :string,
                required: true,
                description:
                  "Human-readable schedule name, unique within the athanor (create/update)"
              ),
              Arg.new("cron_expression", :string,
                description:
                  "Cron expression, read in UTC, e.g. '*/5 * * * *' (create/update): a cron_expression or an at. Minimum 1-minute interval. A time of day a person names is in their own time zone: write it in UTC."
              ),
              Arg.new("at", :string,
                description:
                  "Instead of cron_expression, the one time it fires, ISO 8601 with its offset, e.g. '2026-11-26T09:00:00+01:00' (create/update): at least a minute and at most a year ahead, rounded up to the minute. It fires once, however late, and is then removed."
              ),
              Arg.new("reference", :string,
                required: true,
                description:
                  "The reagent's reference (e.g. 'r:local.http'), or agent:local.aqua for a line for Aqua (create/update)"
              ),
              Arg.new("input", {:map, Arg.new(nil, :json)},
                required: true,
                description: @input_description
              ),
              Arg.new("quiet", :boolean, description: @quiet_description),
              Arg.new("asked_by_turn", :string,
                description:
                  "create, signed in: the turn of yours that asked for this schedule, whose thread and agent it is set for"
              ),
              Arg.new("concurrency", :string,
                description:
                  "Whether a due occurrence runs while another of this schedule is still open (default forbid)",
                enum: ["forbid", "allow"]
              ),
              Arg.new("missed_runs", :string,
                description:
                  "What becomes of due times the server missed (create/update): skip them (default), or catch_up on up to catch_up_limit of them, oldest first",
                enum: ["skip", "catch_up"]
              ),
              Arg.new("catch_up_limit", :integer,
                nullable: true,
                description:
                  "How many missed times one catch-up fires, 1 to #{Opus.Schedules.Scheduler.max_catch_up()} (create/update; required with catch_up, refused with skip; null is no limit)"
              )
            ],
            kind: :write,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [schedule_answer()],
            describe: {__MODULE__, :described_create},
            words: %{
              title: "Create the schedule",
              sentence:
                "It runs at the time listed, again and again or once, until it is paused or deleted.",
              labels: @schedule_labels
            }
          ),
          Operation.new(
            "schedule",
            "list",
            "List schedule",
            [
              Arg.new("limit", :integer,
                description: "Maximum results to return (list), at least 1 and at most 1000",
                default: 25,
                min: 1
              ),
              Arg.new("offset", :integer,
                description:
                  "How many schedules to pass over before the first one listed (list); a list that has more answers more: true and the next_offset to ask for",
                default: 0,
                min: 0
              ),
              Arg.new("order", :string,
                description:
                  "made (default): newest made first; next_run: the active schedules that will run, soonest first (list)",
                enum: ["made", "next_run"]
              )
            ],
            kind: :read,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [page_answer()]
          ),
          Operation.new(
            "schedule",
            "get",
            "Get schedule",
            [
              Arg.new("schedule_id", :string,
                required: true,
                description: "Schedule ID or name (get/update/pause/resume/delete)"
              )
            ],
            kind: :read,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [schedule_answer()]
          ),
          Operation.new(
            "schedule",
            "update",
            "Update schedule",
            [
              Arg.new("schedule_id", :string,
                required: true,
                description: "Schedule ID or name (get/update/pause/resume/delete)"
              ),
              Arg.new("name", :string,
                description:
                  "Human-readable schedule name, unique within the athanor (create/update)"
              ),
              Arg.new("cron_expression", :string,
                description:
                  "Cron expression, read in UTC, e.g. '*/5 * * * *' (create/update): a cron_expression or an at. Minimum 1-minute interval. A time of day a person names is in their own time zone: write it in UTC."
              ),
              Arg.new("at", :string,
                description:
                  "Instead of cron_expression, the one time it fires, ISO 8601 with its offset, e.g. '2026-11-26T09:00:00+01:00' (create/update): at least a minute and at most a year ahead, rounded up to the minute. It fires once, however late, and is then removed."
              ),
              Arg.new("reference", :string,
                description:
                  "The reagent's reference to run, or agent:local.aqua for a line for Aqua"
              ),
              Arg.new("input", {:map, Arg.new(nil, :json)}, description: @input_description),
              Arg.new("quiet", :boolean, description: @quiet_description),
              Arg.new("concurrency", :string,
                description:
                  "Whether a due occurrence runs while another of this schedule is still open (default forbid)",
                enum: ["forbid", "allow"]
              ),
              Arg.new("missed_runs", :string,
                description:
                  "What becomes of due times the server missed (create/update): skip them (default), or catch_up on up to catch_up_limit of them, oldest first",
                enum: ["skip", "catch_up"]
              ),
              Arg.new("catch_up_limit", :integer,
                nullable: true,
                description:
                  "How many missed times one catch-up fires, 1 to #{Opus.Schedules.Scheduler.max_catch_up()} (create/update; required with catch_up, refused with skip; null is no limit)"
              ),
              Arg.new("definition", :string, description: @definition_description)
            ],
            kind: :write,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [schedule_answer(), receipt_answer()],
            describe: {__MODULE__, :described_live},
            words: %{
              title: "Change the schedule",
              sentence: "What is not listed stays as it is.",
              labels:
                [{"schedule", "Schedule"} | @schedule_labels] ++
                  [{"runs", "Will run"} | @live_codes]
            }
          ),
          Operation.new(
            "schedule",
            "pause",
            "Pause schedule",
            [
              Arg.new("schedule_id", :string,
                required: true,
                description: "Schedule ID or name (get/update/pause/resume/delete)"
              ),
              Arg.new("definition", :string, description: @definition_description)
            ],
            kind: :write,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [schedule_answer()],
            describe: {__MODULE__, :described_live},
            words: %{
              title: "Pause the schedule",
              sentence: "It does not run until it is resumed.",
              labels: @live_labels ++ @live_codes
            }
          ),
          Operation.new(
            "schedule",
            "resume",
            "Resume schedule",
            [
              Arg.new("schedule_id", :string,
                required: true,
                description: "Schedule ID or name (get/update/pause/resume/delete)"
              ),
              Arg.new("definition", :string, description: @definition_description)
            ],
            kind: :write,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [schedule_answer()],
            describe: {__MODULE__, :described_live},
            words: %{
              title: "Resume the schedule",
              sentence: "It runs at its time again.",
              labels: @live_labels ++ @live_codes
            }
          ),
          Operation.new(
            "schedule",
            "delete",
            "Delete schedule",
            [
              Arg.new("schedule_id", :string,
                required: true,
                description: "Schedule ID or name (get/update/pause/resume/delete)"
              ),
              Arg.new("definition", :string, description: @definition_description)
            ],
            kind: :destructive,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [receipt_answer()],
            describe: {__MODULE__, :described_live},
            destroys: "schedule_id",
            words: %{
              title: "Delete the schedule",
              sentence: nil,
              labels: @live_labels ++ @live_codes
            }
          ),
          Operation.new(
            "schedule",
            "re_resolve",
            "Re resolve schedule",
            [
              Arg.new("schedule_id", :string,
                required: true,
                description: "Schedule ID or name (get/update/pause/resume/delete)"
              )
            ],
            kind: :write,
            planes: [:external],
            permission: :execute,
            answers: [schedule_answer(), receipt_answer()]
          ),
          Operation.new(
            "schedule",
            "answers",
            "List what your schedules' runs answered you",
            [
              Arg.new("schedule_id", :string,
                description: "answers: one schedule's id, to read what waits of it alone"
              )
            ],
            kind: :read,
            planes: [:external],
            consent: :interactive,
            answers: [answers_answer()]
          ),
          Operation.new(
            "schedule",
            "close_answer",
            "Close what a schedule's run answered you",
            [
              Arg.new("answer_id", :string,
                required: true,
                description: "close_answer: the answer's id, as answers lists it"
              )
            ],
            kind: :write,
            planes: [:external],
            consent: :interactive,
            answers: [
              Arg.new(
                "closed",
                {:record, [Arg.new("answer_id", :string, required: true)]},
                description: "The answer closed"
              )
            ]
          )
        ],
        description:
          "Manage the athanor's schedules: a run of a reagent's function, or a line for Aqua, at a cron time or once",
        title: "Cron Schedule"
      )
    ]
  end

  # What schedule's actions answer: the schedule as `format_schedule/1`
  # builds it, a page of them, and a delete's receipt. No word of an
  # entry names an action: a view of the tool shows these to a caller
  # shown only some of its actions.
  defp schedule_answer,
    do:
      Prima.Arg.new("schedule", {:record, schedule_fields()},
        description: "The schedule as it stands"
      )

  defp page_answer do
    Prima.Arg.new(
      "page",
      {:record,
       [
         Prima.Arg.new("schedules", {:array, Prima.Arg.new(nil, {:record, schedule_fields()})},
           required: true
         ),
         Prima.Arg.new("more", :boolean, required: true),
         Prima.Arg.new("next_offset", :integer,
           required: true,
           nullable: true,
           description: "The offset of the next page, null when no more remain"
         )
       ]},
      description: "A page of schedules"
    )
  end

  # A waiting answer: how it ended, with the answer or the error's value,
  # and its words, `text`.
  defp answers_answer do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end

    Prima.Arg.new(
      "waiting",
      {:record,
       [
         Prima.Arg.new(
           "answers",
           {:array,
            Prima.Arg.new(
              nil,
              {:record,
               [
                 text.("answer_id", []),
                 text.("schedule_id", []),
                 text.("name", []),
                 text.("due_at", description: "ISO 8601: when the run was due"),
                 text.("ran_at", description: "ISO 8601: when it ended"),
                 text.("ended",
                   enum: ["answer", "error", "failed", "gone", "unread"],
                   description:
                     "answer and error: what it answered; failed: it gave no answer; gone: " <>
                       "the answer is no longer kept; unread: it cannot be read just now"
                 ),
                 text.("text",
                   outside: true,
                   description:
                     "What it came to in words: a text answer as it is, any other as its JSON"
                 )
               ]}
            )},
           required: true
         )
       ]},
      description: "What waits for you"
    )
  end

  defp receipt_answer do
    Prima.Arg.new(
      "receipt",
      {:record,
       [
         Prima.Arg.new("deleted", :boolean, required: true),
         Prima.Arg.new("schedule_id", :string, required: true),
         Prima.Arg.new("name", :string, required: true)
       ]},
      description: "The schedule removed"
    )
  end

  defp schedule_fields do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end

    [
      text.("schedule_id", []),
      text.("name", []),
      text.("cron_expression", []),
      Prima.Arg.new("once", :boolean, required: true),
      Prima.Arg.new("quiet", :boolean, required: true),
      text.("set_by",
        description:
          "Who set it: agent:<name>, person, tincture:<publisher>.<name> or key:<id>. " <>
            "What its runs answer is theirs"
      ),
      text.("maker", nullable: true, description: "The agent whose turn made it or asked for it"),
      text.("thread_id", nullable: true),
      text.("reference", []),
      text.("resolved_reference", []),
      text.("definition", description: "The schedule's definition as read"),
      # The caller's own, null when the stored value cannot be read.
      Prima.Arg.new("input", :json, required: true, nullable: true),
      text.("status", enum: Arca.CronSchedule.statuses() -- ["deleted"]),
      text.("concurrency", enum: ["forbid", "allow"]),
      text.("missed_runs", enum: ["skip", "catch_up"]),
      Prima.Arg.new("catch_up_limit", :integer, required: true, nullable: true),
      text.("next_run_at", nullable: true, description: "ISO 8601"),
      text.("last_run_at", nullable: true, description: "ISO 8601"),
      text.("last_execution_id", nullable: true),
      Prima.Arg.new("run_count", :integer, required: true),
      Prima.Arg.new("error_count", :integer, required: true),
      text.("last_error",
        nullable: true,
        outside: true,
        description: "What the last run that failed said"
      ),
      text.("refused",
        nullable: true,
        description:
          "Why what its last run came to reached nobody, until a later one does or its person deals with it"
      ),
      text.("created_at", description: "ISO 8601"),
      text.("updated_at", description: "ISO 8601")
    ]
  end

  # Create
  @impl true
  def handle(
        "schedule",
        %Context{} = ctx,
        %{"action" => "create", "reference" => @aqua_line} = args
      ) do
    with {:ok, writer} <- writer(ctx, args),
         :ok <- person(writer),
         {:ok, %{timing: timing, missed: missed, input: input_json}} <- preflight(args),
         :ok <- fire_fits(%{reference: @aqua_line, maker: writer.maker, input: input_json}) do
      attrs = %{
        user_id: ctx.user_id,
        set_by: writer.set_by,
        maker: writer.maker,
        thread_id: writer.room,
        beside: writer.beside,
        name: args["name"],
        reference: @aqua_line,
        resolved_reference: @aqua_line,
        input: input_json,
        concurrency: args["concurrency"] || "forbid"
      }

      insert(ctx, writer, attrs |> Map.merge(timing) |> Map.merge(missed))
    end
  end

  def handle("schedule", %Context{} = ctx, %{"action" => "create"} = args) do
    with {:ok, writer} <- writer(ctx, args),
         {:ok, %{timing: timing, missed: missed, input: input_json}} <- preflight(args),
         {:ok, %{reference: reference, resolved_reference: resolved_reference}} <-
           reagent(ctx, args) do
      attrs = %{
        user_id: ctx.user_id,
        set_by: writer.set_by,
        maker: writer.maker,
        thread_id: writer.room,
        beside: writer.beside,
        quiet: args["quiet"] == true,
        name: args["name"],
        reference: reference,
        resolved_reference: resolved_reference,
        input: input_json,
        concurrency: args["concurrency"] || "forbid"
      }

      insert(ctx, writer, attrs |> Map.merge(timing) |> Map.merge(missed))
    end
  end

  # List
  # One past the page is read, so the answer says whether more remain and
  # where the next page starts: a page is never passed off as the whole.
  def handle("schedule", %Context{} = ctx, %{"action" => "list"} = args) do
    limit = min(args["limit"] || 25, 1000)
    offset = args["offset"] || 0
    order = if args["order"] == "next_run", do: :next_run, else: :made

    case Arca.CronSchedule.list(Sanctum.Context.actor(ctx),
           limit: limit + 1,
           offset: offset,
           kind: @kind,
           order: order
         ) do
      {:ok, rows} ->
        more = length(rows) > limit

        with {:ok, schedules} <- formatted(ctx, Enum.take(rows, limit)) do
          {:ok, %{schedules: schedules, more: more, next_offset: if(more, do: offset + limit)}}
        end

      {:error, reason} ->
        {:error, format_store_error(reason)}
    end
  end

  # Get
  def handle("schedule", %Context{} = ctx, %{"action" => "get", "schedule_id" => id}) do
    case schedule(ctx, id) do
      {:ok, schedule} -> with {:ok, [read]} <- formatted(ctx, [schedule]), do: {:ok, read}
      {:error, reason} -> {:error, format_store_error(reason, id)}
    end
  end

  # Update
  # A definition given is compared first, so a caller who read an older
  # schedule hears that, never a refusal about what the schedule has
  # become; the store's comparison in its write's transaction decides.
  def handle("schedule", %Context{} = ctx, %{"action" => "update", "schedule_id" => id} = args) do
    with {:ok, writer} <- writer(ctx, args),
         {:ok, schedule} <- found(ctx, id),
         :ok <- Arca.CronSchedule.as_read(schedule, args["definition"]),
         {:ok, change} <- change(ctx, writer, schedule, args) do
      case Arca.CronSchedule.update(Sanctum.Context.actor(ctx), schedule.id, change,
             by_person: writer.person?,
             definition: args["definition"],
             verify: &fire_fits/1
           ) do
        {:ok, updated} -> edited(ctx, updated)
        {:error, :conflict} -> name_taken(change.name)
        {:error, reason} -> store_refusal(reason, id)
      end
    end
  end

  # Pause
  def handle("schedule", %Context{} = ctx, %{"action" => "pause", "schedule_id" => id} = args) do
    with {:ok, _writer} <- writer(ctx, args),
         {:ok, schedule} <- found(ctx, id) do
      case Arca.CronSchedule.update(
             Sanctum.Context.actor(ctx),
             schedule.id,
             %{status: "paused"},
             read(args)
           ) do
        {:ok, updated} ->
          Opus.Schedules.Scheduler.pause(ctx.instance, updated.id)
          ScheduleChanges.changed(Sanctum.Context.actor(ctx), updated.id)
          read_back(ctx, updated)

        {:error, reason} ->
          store_refusal(reason, id)
      end
    end
  end

  # Resume
  def handle("schedule", %Context{} = ctx, %{"action" => "resume", "schedule_id" => id} = args) do
    with {:ok, _writer} <- writer(ctx, args),
         {:ok, schedule} <- found(ctx, id),
         :ok <- key_admits(ctx, schedule.reference),
         do: resumed(ctx, schedule, args)
  end

  # Delete
  def handle("schedule", %Context{} = ctx, %{"action" => "delete", "schedule_id" => id} = args) do
    with {:ok, _writer} <- writer(ctx, args),
         {:ok, schedule} <- found(ctx, id) do
      as_read = fn row ->
        if read = args["definition"], do: Arca.CronSchedule.as_read(row, read), else: :ok
      end

      case Arca.CronSchedule.soft_delete(Sanctum.Context.actor(ctx), schedule.id, verify: as_read) do
        {:ok, deleted} ->
          Opus.Schedules.Scheduler.remove(ctx.instance, schedule.id)
          ScheduleChanges.removed(Sanctum.Context.actor(ctx), deleted)
          # The row as the deleting write found it under its lock.
          {:ok, %{deleted: true, schedule_id: deleted.id, name: deleted.name}}

        {:error, reason} ->
          store_refusal(reason, id)
      end
    end
  end

  # Re-resolve — bump resolved_reference to latest version without recreating the schedule
  def handle("schedule", %Context{} = ctx, %{"action" => "re_resolve", "schedule_id" => id}) do
    case schedule(ctx, id) do
      {:error, reason} ->
        {:error, format_store_error(reason, id)}

      {:ok, %{reference: @aqua_line}} ->
        {:error, {:invalid_argument, "A line for Aqua has no version to re-resolve"}}

      {:ok, schedule} ->
        with :ok <- key_admits(ctx, schedule.reference) do
          case Compendium.resolve(ctx, schedule.reference) do
            {:ok, pinned, _metadata} ->
              re_resolve_to(ctx, schedule, pinned, id)

            {:error, reason} ->
              {:error, "Failed to re-resolve '#{schedule.reference}': #{Refusals.render(reason)}"}
          end
        end
    end
  end

  def handle("schedule", %Context{} = ctx, %{"action" => "answers"} = args) do
    actor = Sanctum.Context.actor(ctx)
    opts = Enum.map(Map.take(args, ["schedule_id"]), fn {_key, id} -> {:schedule_id, id} end)

    case Arca.ScheduleOccurrences.waiting_for_person(actor, ctx.user_id, opts) do
      {:ok, rows} -> {:ok, %{answers: Enum.map(rows, &answer(actor, &1))}}
      {:error, reason} when reason in [:not_owner, :no_athanor] -> {:error, reason}
      {:error, _unread} -> {:error, format_store_error(:database_error)}
    end
  end

  def handle("schedule", %Context{} = ctx, %{"action" => "close_answer", "answer_id" => id}) do
    case Opus.Schedules.Scheduler.take(Sanctum.Context.actor(ctx), ctx.user_id, id) do
      :ok -> {:ok, %{answer_id: id}}
      {:error, :not_found} -> {:error, {:not_found, "Answer", id}}
      {:error, reason} -> store_refusal(reason, id)
    end
  end

  # The card says it in words alone, by when it was due where no run answered.
  defp answer(actor, row) do
    actor
    |> Answer.item(row)
    |> Map.delete(:value)
    |> Map.merge(%{answer_id: row.id, due_at: DateTime.to_iso8601(row.scheduled_for)})
  end

  @doc """
  The streams a canvas reads, `schedules.changes` and
  `schedule_runs.changes`, each with its shape and refresh, and the one an
  app reads, `schedule_answers.changes` (the moduledoc's).
  """
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "schedules.changes",
        topic: :schedules,
        projection: [
          "kind",
          "schedule_id",
          "name",
          "reference",
          "cron_expression",
          "status",
          "next_run_at",
          "last_run_at",
          "run_count",
          "error_count" | Prima.Provider.Stream.delivery_fields()
        ],
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(schedules_shape()),
        reads:
          "reads your schedules: each one's name, what it runs and when, how it stands, and " <>
            "how many times it ran and failed",
        refresh: {__MODULE__, :live_schedules},
        key: "schedule_id",
        removal: "removed",
        stale_after: @stale_after
      },
      %Prima.Provider.Stream{
        name: "schedule_runs.changes",
        topic: :schedule_runs,
        projection: [
          "kind",
          "schedule_id",
          "occurrence_id",
          "execution_id",
          "scheduled_for",
          "reason" | Prima.Provider.Stream.delivery_fields()
        ],
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(schedule_runs_shape()),
        reads:
          "reads your schedules' recent occurrences: when each was due, whether it was started " <>
            "or is reported failed, and why when a reason is known",
        refresh: {__MODULE__, :recent_runs},
        key: "occurrence_id",
        stale_after: @stale_after
      },
      %Prima.Provider.Stream{
        name: "schedule_answers.changes",
        topic: :schedule_answers,
        projection: ["kind", "schedule_id", "name", "ran_at", "ended", "value", "text"],
        subject: ~S"\A[A-Za-z0-9_:-]{1,160}\z",
        bind: :frame,
        deadline_bound: @deadline_bound,
        reads: "reads what the schedules this app asked you for answered",
        refresh: {__MODULE__, :app_answers}
      }
    ]
  end

  @doc """
  The refresh of `schedule_answers.changes`: the last answer of each
  schedule the app of the caller's frame asked for, oldest first
  (`Arca.ScheduleOccurrences.of_app/3`). The app is the frame's own, read
  from its credential as the scope the gate supplies is.
  """
  @spec app_answers(Context.t(), String.t()) ::
          {:ok, [ScheduleAnswer.t()]} | {:error, term()}
  def app_answers(%Context{frame: %{}} = ctx, _scope) do
    actor = Sanctum.Context.actor(ctx)
    app = ctx |> Opus.Record.starter([]) |> Caller.encode()

    with {:ok, rows} <- Arca.ScheduleOccurrences.of_app(actor, app),
         do: {:ok, Enum.map(rows, &ScheduleAnswer.new(actor, :answered, Answer.item(actor, &1)))}
  end

  @doc """
  The refresh of `schedules.changes`: every live schedule of the caller's
  athanor, paused ones included, newest first, each as `changed`. The
  schedules' cap bounds how many there are, so no other bound applies.
  The subject is none.
  """
  @spec live_schedules(Context.t(), nil) :: {:ok, [Cyfr.Bus.Schedules.t()]} | {:error, term()}
  def live_schedules(%Context{athanor_id: athanor_id} = ctx, _subject)
      when is_binary(athanor_id) and athanor_id != "" do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, rows} <- Arca.CronSchedule.list(actor, kind: @kind, limit: :infinity) do
      {:ok, Enum.map(rows, &ScheduleChanges.payload(actor, :changed, &1))}
    end
  end

  def live_schedules(%Context{}, _subject), do: {:error, :no_athanor}

  @doc """
  The refresh of `schedule_runs.changes`: the caller's athanor's
  #{@recent_runs} newest occurrences of schedules
  (`Arca.ScheduleOccurrences.recent/2`), oldest first. A `failed` or
  `uncertain` occurrence reads as `failed` and any other as `fired`. An
  occurrence keeps no reason, so its `reason` is nil. The subject is
  none.
  """
  @spec recent_runs(Context.t(), nil) :: {:ok, [ScheduleRun.t()]} | {:error, term()}
  def recent_runs(%Context{} = ctx, _subject) do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, occurrences} <- Arca.ScheduleOccurrences.recent(actor, limit: @recent_runs) do
      {:ok, occurrences |> Enum.reverse() |> Enum.map(&run_change(actor, &1))}
    end
  end

  defp run_change(actor, occurrence) do
    ScheduleRun.new(actor, run_kind(occurrence.state),
      schedule_id: occurrence.schedule_id,
      occurrence_id: occurrence.id,
      execution_id: occurrence.execution_id,
      scheduled_for: occurrence.scheduled_for,
      reason: nil
    )
  end

  defp run_kind(state) when state in ["failed", "uncertain"], do: :failed
  defp run_kind(_state), do: :fired

  defp schedules_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "kind" => %{"type" => "enum", "values" => ["changed", "removed"]},
        "schedule_id" => %{"type" => "string"},
        "name" => %{"type" => "string"},
        "reference" => %{"type" => "string"},
        "cron_expression" => %{"type" => "string"},
        "status" => %{"type" => "enum", "values" => Arca.CronSchedule.statuses() -- ["deleted"]},
        "next_run_at" => %{"type" => "time", "nullable" => true},
        "last_run_at" => %{"type" => "time", "nullable" => true},
        "run_count" => %{"type" => "integer"},
        "error_count" => %{"type" => "integer"}
      },
      "required" => [
        "kind",
        "schedule_id",
        "name",
        "reference",
        "cron_expression",
        "status",
        "next_run_at",
        "last_run_at",
        "run_count",
        "error_count"
      ]
    })
  end

  defp schedule_runs_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "kind" => %{"type" => "enum", "values" => ["fired", "failed"]},
        "schedule_id" => %{"type" => "string"},
        "occurrence_id" => %{"type" => "string", "nullable" => true},
        "execution_id" => %{"type" => "string", "nullable" => true},
        "scheduled_for" => %{"type" => "time", "nullable" => true},
        "reason" => %{
          "type" => "object",
          "nullable" => true,
          "fields" => %{
            "class" => %{
              "type" => "enum",
              "values" => Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)
            },
            "cause" => cause_shape(ScheduleRun.causes())
          },
          "required" => ["class", "cause"]
        }
      },
      "required" => [
        "kind",
        "schedule_id",
        "occurrence_id",
        "execution_id",
        "scheduled_for",
        "reason"
      ]
    })
  end

  # A cause's enum lists every cause with its readable sentence, so the
  # catalog a canvas reads names what each one says.
  defp cause_shape(causes) do
    %{
      "type" => "enum",
      "values" => Enum.map(causes, fn {cause, _sentence} -> Atom.to_string(cause) end),
      "labels" => Map.new(causes, fn {cause, sentence} -> {Atom.to_string(cause), sentence} end)
    }
  end

  # Declared in the normalized form the stream table keeps
  # (`Prima.Provider.Stream.valid?/1`).
  defp normalized(shape) do
    {:ok, normalized} = Shape.validate(shape)
    normalized
  end

  @doc """
  What a `create` takes before a person approves it (`Prima.Operation`'s
  `describe`): the handler's own checks of what it is asked, the same
  functions in the same order (`preflight/1`, then the reagent a reagent's
  schedule runs), so a call that names no time, a time that is no time, a
  name no schedule may have, an input its target cannot run, a missed-run
  policy out of its range or a reagent that is not there is refused before
  anyone is asked. What only the act decides stays the act's: who calls
  (the writer, and a line's person), and what the store holds when the
  row is inserted (the schedules' cap and a live schedule's name, counted
  in the insert's transaction). The call's own arguments say what it runs;
  one time is shown, and bound, as the minute it runs at (`timed/2`).
  """
  @spec described_create(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_create(%Context{} = ctx, args) do
    with {:ok, _checked} <- preflight(args),
         {:ok, _target} <- reagent(ctx, args),
         do: {:ok, timed(%{details: %{}, takes: %{}}, args)}
  end

  @spec described_create(Context.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def described_create(%Context{} = ctx, _args, %{schedule_id: id}), do: made(ctx, id)

  @doc """
  What an `update`, a `pause`, a `resume` or a `delete` takes, read from
  the live schedule its `schedule_id` names, by id or name: the schedule's
  name; what it runs once the call is done, what the call leaves as it is
  included (`runs/2`); and its id and `definition` bound into the call, so
  the act takes the schedule the person was shown, as they were shown it,
  or nothing. A change is held to every check its write makes that needs
  no transaction (`change/4`); the other three change nothing of what it
  runs. What the act took is read again by the schedule's id each time,
  deleted or not: its name.
  """
  @spec described_live(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_live(%Context{} = ctx, %{"schedule_id" => id} = args) when is_binary(id) do
    with {:ok, row} <- found(ctx, id),
         read = args["definition"] || Arca.CronSchedule.definition(row),
         :ok <- Arca.CronSchedule.as_read(row, read),
         {:ok, writer} <- writer(ctx, args),
         {:ok, change} <- change(ctx, writer, row, args) do
      {:ok,
       timed(
         %{
           details: %{"schedule" => row.name, "runs" => runs(row, change)},
           takes: %{"schedule_id" => row.id, "definition" => read}
         },
         args
       )}
    end
  end

  @spec described_live(Context.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def described_live(%Context{} = ctx, _args, %{schedule_id: id}), do: made(ctx, id)

  # What `row` runs once `change` is made to it, a line each: the reagent,
  # at the version it stays at unless the change names one again; its
  # input, a reagent's function and arguments or a line for Aqua, as
  # stored; and when.
  defp runs(row, change) do
    left = Map.merge(row, change)
    [change[:reference] || row.resolved_reference, left.input, runs_at(left)]
  end

  # A once schedule whose time passed while it was paused runs as it is
  # resumed (`resumed_cursor/1`); one with no time ahead has started.
  defp runs_at(%{once: false, cron_expression: cron}), do: "#{cron} (cron, UTC)"
  defp runs_at(%{next_run_at: nil}), do: "once, already started"

  defp runs_at(%{next_run_at: at} = left) do
    if left[:status] == "paused" and DateTime.compare(at, DateTime.utc_now()) != :gt,
      do: "once, as soon as it is resumed",
      else: Calendar.strftime(at, "once, %Y-%m-%d %H:%M UTC")
  end

  # One time asked for, as the minute it runs at: on the card in words, and
  # in the call in the caller's place, so both say the row's time.
  defp timed(described, %{"at" => at}) when is_binary(at) do
    {:ok, asked} = parse_at(at)
    minute = round_up_to_minute(asked)

    described
    |> put_in([:details, "time"], runs_at(%{once: true, next_run_at: minute}))
    |> put_in([:takes, "at"], minute |> DateTime.truncate(:second) |> DateTime.to_iso8601())
  end

  defp timed(described, _args), do: described

  defp found(ctx, id) do
    with {:error, reason} <- schedule(ctx, id), do: {:error, format_store_error(reason, id)}
  end

  # The schedule a write made or took, by its id, as it stands.
  defp made(ctx, id) do
    case Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id) do
      {:ok, %{kind: @kind} = row} ->
        {:ok, %{details: %{"schedule" => row.name}, kept: %{schedule_id: row.id}}}

      {:ok, _feed} ->
        {:error, format_store_error(:not_found, id)}

      {:error, reason} ->
        {:error, format_store_error(reason, id)}
    end
  end

  # Helpers

  # What a create must name before it is asked or run, the same for its
  # describe and its handler: a name the store takes, a time
  # (`timing/2`), a missed-run policy, and an input its target runs, a
  # line for Aqua or a reagent's call document.
  defp preflight(args) do
    with :ok <- validate_required(args, ["name", "reference"]),
         :ok <- name_allowed(args["name"]),
         {:ok, timing} <- timing(args, nil),
         {:ok, missed} <- missed_runs(args, %{missed_runs: "skip", catch_up_limit: nil}),
         :ok <- no_quiet_line(args["reference"], args["quiet"]),
         {:ok, input} <- target_input(args) do
      {:ok, %{timing: timing, missed: missed, input: input}}
    end
  end

  defp name_allowed(nil), do: :ok

  defp name_allowed(name) do
    with {:error, {:validation, %{name: said}} = reason} <- Arca.CronSchedule.name_allowed(name),
         do: of("name", {:error, format_store_error(reason)}, Enum.join(said, ", "))
  end

  # The version a reagent's schedule runs, resolved as the create binds
  # it: one the caller's key may run, that is there and has the function
  # called; a line for Aqua runs none.
  defp reagent(_ctx, %{"reference" => @aqua_line}), do: {:ok, %{}}

  defp reagent(ctx, args) do
    with :ok <- key_admits(ctx, args["reference"]),
         {:ok, reference, resolved} <-
           resolve_for_schedule(ctx, args["reference"], "create schedule"),
         :ok <- named(verify_call(ctx, resolved, args["input"])),
         do: {:ok, %{reference: reference, resolved_reference: resolved}}
  end

  # A line for Aqua is a turn each time it runs, which is its answer.
  defp no_quiet_line(@aqua_line, true),
    do:
      of(
        "quiet",
        {:error,
         {:invalid_argument,
          "A line for Aqua asks Aqua each time; quiet is for a reagent's answers"}}
      )

  defp no_quiet_line(_reference, _quiet), do: :ok

  # A schedule runs its reagent with no key at all, so every write that
  # sets what one runs, or sets it going again, asks here what a run
  # started now would be asked (`Opus.run_root/4`): a key narrowed to named
  # tools schedules no other. A line for Aqua names no reagent, so no such
  # key sets one going.
  defp key_admits(ctx, reference), do: Sanctum.ApiKey.admit_tool(ctx, {:reagent, reference})

  defp target_input(%{"reference" => @aqua_line} = args), do: aqua_input(args)

  defp target_input(args) do
    with :ok <- no_other_agent(args["reference"]), do: call_input(args["input"])
  end

  # A schedule by id or name: a feed's id or name, or one a feed shares
  # with no schedule, is not found here, and nor is one a tincture asks
  # about that it did not set.
  defp schedule(ctx, id_or_name) do
    with {:ok, row} <-
           Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), id_or_name,
             kind: @kind
           ) do
      if asked_by_another?(ctx, row), do: {:error, :not_found}, else: {:ok, row}
    end
  end

  # The person's call made for a tincture's frame (`frame_ref`), of a
  # schedule another set. A reagent's call in a run the tincture started is
  # the reagent's, held to its own manifest.
  defp asked_by_another?(%Context{plane: :guest}, _row), do: false
  defp asked_by_another?(%Context{frame_ref: nil}, _row), do: false
  defp asked_by_another?(ctx, row), do: row.set_by != set_by(ctx)

  defp validate_required(args, keys) do
    missing = Enum.filter(keys, fn k -> !args[k] || args[k] == "" end)

    case missing do
      [] ->
        :ok

      keys ->
        {:error, {:invalid_argument, "Missing required arguments: #{Enum.join(keys, ", ")}"}}
    end
  end

  defp validate_cron(expr),
    do: with({:error, _} = refused <- cron_read(expr), do: of("cron_expression", refused))

  defp cron_read(expr) do
    case Opus.Schedules.Cron.parse(expr) do
      {:ok, _} ->
        case Opus.Schedules.Cron.min_interval_seconds(expr) do
          {:ok, interval} when interval < 60 ->
            {:error,
             {:invalid_argument,
              "Minimum interval is 1 minute. Expression '#{expr}' runs every #{interval}s."}}

          {:ok, _} ->
            :ok

          {:error, reason} ->
            {:error, {:invalid_argument, "Invalid cron expression: #{reason}"}}
        end

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid cron expression: #{reason}"}}
    end
  end

  # The policy the write leaves the schedule with, as the two columns:
  # what the arguments name, over what `current` holds. A `catch_up` names
  # a limit of 1 to the scheduler's ceiling, and NULL or 0 is refused; a
  # `skip` names none, and switching to it drops the stored limit. The
  # policy is one the declaration's enum admits or the row's CHECK holds.
  defp missed_runs(args, current)
       when not is_map_key(args, "missed_runs") and not is_map_key(args, "catch_up_limit"),
       do: {:ok, Map.take(current, [:missed_runs, :catch_up_limit])}

  defp missed_runs(args, current) do
    policy = Map.get(args, "missed_runs") || current.missed_runs

    limit =
      cond do
        Map.has_key?(args, "catch_up_limit") -> args["catch_up_limit"]
        policy == current.missed_runs -> current.catch_up_limit
        true -> nil
      end

    max = Opus.Schedules.Scheduler.max_catch_up()

    case {policy, limit} do
      {"skip", nil} ->
        {:ok, %{missed_runs: "skip", catch_up_limit: nil}}

      {"skip", _limit} ->
        of(
          "catch_up_limit",
          {:error, {:invalid_argument, "catch_up_limit applies only to missed_runs catch_up"}}
        )

      {"catch_up", limit} when is_integer(limit) and limit >= 1 and limit <= max ->
        {:ok, %{missed_runs: "catch_up", catch_up_limit: limit}}

      {"catch_up", _limit} ->
        of(
          "catch_up_limit",
          {:error,
           {:invalid_argument, "missed_runs catch_up needs a catch_up_limit of 1 to #{max}"}},
          max
        )
    end
  end

  # The cap is read at the write and counted in the insert's own
  # transaction. A cap the store cannot answer refuses: the setting refuses
  # a stale value, and no fallback number stands in for it.
  defp insert(ctx, writer, attrs) do
    with {:ok, cap} <- schedule_cap(ctx.instance) do
      case Arca.CronSchedule.create(
             Sanctum.Context.actor(ctx),
             Map.merge(attrs, %{cap: cap, by_person: writer.person?})
           ) do
        {:ok, schedule} ->
          Opus.Schedules.Scheduler.add(ctx.instance, schedule.id)
          ScheduleChanges.changed(Sanctum.Context.actor(ctx), schedule.id)
          read_back(ctx, schedule)

        {:error, :schedule_cap} ->
          {:error, "Schedule limit reached (#{cap} per athanor)"}

        {:error, :conflict} ->
          name_taken(attrs.name)

        {:error, reason} ->
          store_refusal(reason, nil)
      end
    end
  end

  defp name_taken(name),
    do: of("name", {:error, {:conflict, "a live schedule is named #{name}"}})

  defp schedule_cap(instance) do
    case Arca.PlatformSettings.effective(instance, "max_schedules_per_athanor") do
      {:ok, cap} when is_integer(cap) and cap >= 0 -> {:ok, cap}
      {:error, :unavailable} -> {:error, format_store_error(:database_error)}
    end
  end

  defp compute_next_run(cron_expression) do
    case Opus.Schedules.Cron.parse(cron_expression) do
      {:ok, parsed} -> Opus.Schedules.Cron.next_run(parsed, DateTime.utc_now())
      error -> error
    end
  end

  # The schedules as the tool answers them, each with why the end of its
  # last run reached nobody, which its occurrence keeps.
  defp formatted(ctx, rows) do
    case Arca.ScheduleOccurrences.refusals(Sanctum.Context.actor(ctx), Enum.map(rows, & &1.id)) do
      {:ok, refusals} -> {:ok, Enum.map(rows, &format_schedule(&1, refusals[&1.id]))}
      {:error, reason} -> {:error, format_store_error(reason)}
    end
  end

  # A write's own answer: it committed, so a refusal's words that cannot be
  # read just now are left out rather than answered as the write's refusal.
  defp read_back(ctx, row) do
    case formatted(ctx, [row]) do
      {:ok, [read]} -> {:ok, read}
      {:error, _unread} -> {:ok, format_schedule(row, nil)}
    end
  end

  defp format_schedule(schedule, refused) do
    %{
      schedule_id: schedule.id,
      name: schedule.name,
      cron_expression: schedule.cron_expression,
      once: schedule.once,
      quiet: schedule.quiet,
      set_by: schedule.set_by,
      maker: schedule.maker,
      thread_id: schedule.thread_id,
      reference: schedule.reference,
      resolved_reference: schedule.resolved_reference,
      definition: Arca.CronSchedule.definition(schedule),
      input: decode_stored(schedule.input, nil, "input"),
      status: schedule.status,
      concurrency: schedule.concurrency,
      missed_runs: schedule.missed_runs,
      catch_up_limit: schedule.catch_up_limit,
      next_run_at:
        schedule |> Cyfr.Bus.Schedules.next_run_at() |> then(&(&1 && DateTime.to_iso8601(&1))),
      last_run_at: schedule.last_run_at && DateTime.to_iso8601(schedule.last_run_at),
      last_execution_id: schedule.last_execution_id,
      run_count: schedule.run_count,
      error_count: schedule.error_count,
      last_error: schedule.last_error,
      refused: refused,
      created_at: DateTime.to_iso8601(schedule.created_at),
      updated_at: DateTime.to_iso8601(schedule.updated_at)
    }
  end

  # Display plane: a corrupt stored column renders as null (logged); the
  # scheduler's EXECUTION read of the same columns stays fail-closed
  # (`Opus.Schedules.Scheduler` skips the run).
  # The line names the column and its size, never its bytes.
  defp decode_stored(json, default, field) do
    case Prima.Json.decode_stored(json, default) do
      {:ok, value} ->
        value

      {:error, :invalid_json} ->
        Logger.warning(
          "[Opus.Schedules.Provider] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end

  # The storage layer answers typed reasons; this seam names them in the
  # refusal vocabulary (`Prima.Refusal`). A write's refusal: a member that
  # lost its slot is answered as itself, as a feed's write is. A create's
  # `:not_found` is its athanor's missing row, which names no schedule.
  defp store_refusal(reason, _id)
       when reason in [:not_owner, :no_athanor, :schedule_turns_by_person, :schedule_changed],
       do: {:error, reason}

  # The store's own refusal of what a fire would say (`fire_fits/1`, asked
  # in its write's transaction) is answered as the tool's.
  defp store_refusal({:invalid_argument, _said} = refused, _id),
    do: of("input.line", {:error, refused})

  defp store_refusal(reason, id), do: {:error, format_store_error(reason, id)}

  # A refusal of one argument. The caller reads the sentence and the class
  # it read before; the refusal's reason names the argument, by its name
  # in the declaration (a member of `input` as `input.<member>`), and
  # `detail`, what of it the owner holds as data: the store's words on a
  # name, the most runs a catch-up takes. A page says such a refusal at
  # that argument's field, never by reading the sentence.
  @spec of(String.t(), {:error, term()}, term()) :: {:error, Prima.Refusal.t()}
  defp of(argument, {:error, reason}, detail \\ nil) do
    {:error, %{Refusals.classify(reason) | reason: {:schedule_argument, argument, detail}}}
  end

  defp format_store_error(reason, id \\ nil)
  defp format_store_error(:not_found, nil), do: :not_found
  defp format_store_error(:not_found, id), do: {:not_found, "Schedule", id}
  defp format_store_error(:database_error, _), do: {:unavailable, "Storage"}

  defp format_store_error({:validation, errors}, _) when is_map(errors) do
    {:invalid_argument,
     Enum.map_join(errors, "; ", fn {field, msgs} -> "#{field}: #{Enum.join(msgs, ", ")}" end)}
  end

  defp resolve_for_schedule(ctx, reference, label) do
    case Compendium.resolve(ctx, reference) do
      {:ok, pinned, %{was_resolved: true}} ->
        {:ok, reference, pinned}

      {:ok, pinned, _metadata} ->
        {:ok, pinned, pinned}

      {:error, reason} ->
        of(
          "reference",
          {:error,
           "Cannot #{label}: failed to resolve '#{reference}'. #{Refusals.render(reason)}"}
        )
    end
  end

  # Apply the reagent existence check when rebinding a schedule to a
  # resolved version. Its refusal answers as itself; only the store's
  # write is rendered as a storage error.
  defp re_resolve_to(ctx, schedule, pinned, id) do
    with {:ok, call} <- stored_call(schedule),
         :ok <- unnamed(verify_call(ctx, pinned, call)) do
      case Arca.CronSchedule.update(
             Sanctum.Context.actor(ctx),
             schedule.id,
             %{resolved_reference: pinned},
             by_person: by_person?(ctx)
           ) do
        {:ok, updated} ->
          edited(ctx, updated)

        {:error, reason} ->
          store_refusal(reason, id)
      end
    end
  end

  # What follows a committed edit, and its answer: the schedule
  # as it stands, or the receipt of one of one time that the edit left with
  # nothing more to do, which its write removed (`Arca.CronSchedule.update/4`).
  defp edited(ctx, %{status: "deleted"} = over) do
    Opus.Schedules.Scheduler.remove(ctx.instance, over.id)
    ScheduleChanges.removed(Sanctum.Context.actor(ctx), over)
    {:ok, %{deleted: true, schedule_id: over.id, name: over.name}}
  end

  defp edited(ctx, updated) do
    actor = Sanctum.Context.actor(ctx)
    Opus.Schedules.Scheduler.update(ctx.instance, updated.id)
    ScheduleChanges.changed(actor, updated.id)
    ScheduleChanges.waits(actor, updated)
    read_back(ctx, updated)
  end

  # That the reagent is there and has the function the call names. A
  # reagent the registry does not hold is a sentence to act on; any other
  # refusal of its inspection (its stored manifest damaged, the store
  # unavailable) answers as itself, never as a missing reagent.
  defp verify_call(ctx, resolved_reference, %{"function" => function}) do
    case Compendium.inspect_entry(ctx, resolved_reference) do
      {:ok, entry} ->
        if Enum.any?(entry["functions"] || [], &(&1["name"] == function)),
          do: :ok,
          else:
            {:refused, "input.function",
             {:error, {:invalid_argument, "#{resolved_reference} has no function #{function}"}}}

      {:error, {:not_found, _}} ->
        {:refused, "reference",
         {:error,
          "Reagent '#{resolved_reference}' not found in the Compendium. Build or pull it first."}}

      {:error, _} = refused ->
        refused
    end
  end

  # `verify_call/3`'s answer for a write that named the reagent and its
  # call, whose refusal names the argument at fault; and for a re-resolve,
  # which names neither.
  defp named({:refused, argument, refused}), do: of(argument, refused)
  defp named(answer), do: answer

  defp unnamed({:refused, _argument, refused}), do: refused
  defp unnamed(answer), do: answer

  # The call a reagent's schedule holds, as its last write stored it; one
  # that no longer reads is refused as an input that is no call, since
  # nothing it says can be looked up or run.
  defp stored_call(%{input: input}) do
    case Prima.Call.decode(input || "") do
      {:ok, call} -> {:ok, call}
      {:error, _unread} -> {:error, {:invalid_argument, @call_input}}
    end
  end

  @doc """
  The workspace thread a schedule asked for by the turn `turn_id` is made
  for (`asked_by_turn`), nil for the daily thread current when it fires;
  refused as the create that names the turn is.
  """
  @spec asked_in(Context.t(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def asked_in(%Context{} = ctx, turn_id) when is_binary(turn_id),
    do: with({:ok, _turn, room} <- asked_by(ctx, turn_id), do: {:ok, room})

  # ---- a line for Aqua ---------------------------------------------------------

  # Who calls a write, decided once for all five writes: `person?`,
  # whether the caller is the schedule's person, which only that person's
  # writes to what an Aqua line's fire reads need; `set_by`, who sets a
  # schedule made by it (`set_by/2`); `maker`, the agent whose turn calls,
  # if one does; and `room`, the workspace thread that turn works
  # under, none for a daily thread. A call outside any chain is the
  # session's, a person's or a key's. A call in a
  # chain is a turn's own, and that turn is the person's, or the write is
  # refused whatever it writes: a page's call through the turn
  # `:schedule_by_page`, a reagent's call `:schedule_by_reagent`, a
  # turn under a key or a frame, or in work neither the person nor a
  # schedule began, `:schedule_turn_not_yours` (the moduledoc's "From a
  # turn" says why a crew member's turn and a member's reply are the
  # person's when that work is).
  defp writer(%Context{plane: :guest} = ctx, args) do
    with {:ok, turn, room} <- own_turn(ctx, args) do
      if turn_writer?(ctx, turn),
        do: {:ok, Map.put(set_for(ctx, turn, room), :person?, true)},
        else: {:error, :schedule_turn_not_yours}
    end
  end

  # A schedule a turn asked its person for on the Schedules form: the
  # person makes it, for the thread and the agent of that turn of theirs.
  defp writer(%Context{} = ctx, %{"asked_by_turn" => turn_id}) when is_binary(turn_id) do
    with {:ok, turn, room} <- asked_by(ctx, turn_id),
         do: {:ok, Map.put(set_for(ctx, turn, room), :person?, true)}
  end

  defp writer(%Context{} = ctx, _args),
    do:
      {:ok,
       %{
         person?: aqua_writer(ctx) == :ok,
         set_by: set_by(ctx),
         maker: nil,
         room: nil,
         beside: Arca.CronSchedule.beside(nil)
       }}

  # The person's turn that asked for a schedule, and the room it works
  # under.
  defp asked_by(ctx, turn_id) do
    actor = Sanctum.Context.actor(ctx)

    with :ok <- aqua_writer(ctx),
         {:ok, turn} <- Arca.TurnStorage.get(actor, turn_id),
         true <- turn.requested_by == ctx.user_id and begun_by_person?(turn),
         {:ok, thread} <- Arca.ThreadStorage.get(actor, turn.thread_id),
         {:ok, room} <- room(actor, thread) do
      {:ok, turn, room}
    else
      {:error, :schedule_turns_by_person} = refused ->
        refused

      {:error, reason} when reason != :not_found ->
        {:error, format_store_error(:database_error)}

      _gone_or_not_theirs ->
        of(
          "asked_by_turn",
          {:error,
           {:invalid_argument, "The turn that asked for this schedule is gone; ask for it again"}}
        )
    end
  end

  # What a schedule keeps of the turn it was made or asked for in: its
  # agent, the thread it works under and the chat it was asked beside.
  defp set_for(ctx, turn, room),
    do: %{
      set_by: set_by(ctx, turn_id: turn.id),
      maker: turn.agent,
      room: room,
      beside: Arca.CronSchedule.beside(Arca.TurnStorage.asked_beside(turn))
    }

  # Who sets a schedule, as a run it started would record it. A paired
  # device is its person's own hand, and so is any other call that names no
  # turn, app or key.
  defp set_by(ctx, opts \\ []) do
    case Opus.Record.starter(ctx, opts) do
      {kind, _id} = starter when kind in [:agent, :tincture, :key] -> Caller.encode(starter)
      _hand -> Caller.encode(:person)
    end
  end

  defp person(%{person?: true}), do: :ok
  defp person(_writer), do: {:error, :schedule_turns_by_person}

  # The person's own signed-in session: a browser's or a paired device's,
  # never an API key or a tincture's frame credential, and never under an
  # origin that is no person's own act.
  defp aqua_writer(%Context{auth_method: method, api_key_id: nil, frame: nil, origin: origin})
       when method in [:session, :device] and origin in [nil, :interactive],
       do: :ok

  defp aqua_writer(_ctx), do: {:error, :schedule_turns_by_person}

  # A turn of the person's: a sign-in's chain with no key and no frame,
  # in work the person or a schedule's fire began (whose turn, and the
  # member it hands the job to, set the next wake), as its row's origin
  # records it. A crew member's job turn and the soul's turn its reply
  # opens carry the origin of the work they belong to (`Aqua.Crew`).
  defp turn_writer?(
         %Context{authenticated: true, auth_method: :session, api_key_id: nil, frame: nil},
         turn
       ),
       do: begun_by_person?(turn)

  defp turn_writer?(_ctx, _turn), do: false

  defp begun_by_person?(turn), do: turn.origin in ["interactive", "schedule"]

  # The open turn a chain's call is the own call of, by the store's one
  # rule (`Arca.TurnStorage.own_turn/3`), and the room it works under: a
  # page's call through the turn is refused `:schedule_by_page`, a
  # reagent's, whether a turn started it or a key's run did,
  # `:schedule_by_reagent`, and one naming no open turn
  # `:schedule_turn_ended`.
  defp own_turn(%Context{athanor_id: athanor_id, user_id: user_id} = ctx, args)
       when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and user_id != "" do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, turn} <- Arca.TurnStorage.own_turn(actor, user_id, args),
         {:ok, thread} <- Arca.ThreadStorage.get(actor, turn.thread_id),
         {:ok, room} <- room(actor, thread) do
      {:ok, turn, room}
    else
      {:error, :by_page} -> {:error, :schedule_by_page}
      {:error, :by_reagent} -> {:error, :schedule_by_reagent}
      {:error, reason} when reason in [:not_open, :not_found] -> {:error, :schedule_turn_ended}
      {:error, _unread} -> {:error, format_store_error(:database_error)}
    end
  end

  defp own_turn(_ctx, _args), do: {:error, :schedule_by_reagent}

  # The room a turn works in: a workspace thread is its own, a member's
  # thread works under its parent, and a daily thread is none, which a
  # fire reads as the daily thread current when it fires.
  defp room(_actor, %{kind: "workspace", id: id}), do: {:ok, id}

  defp room(actor, %{kind: "crew", parent_id: parent_id}) when is_binary(parent_id) do
    with {:ok, parent} <- Arca.ThreadStorage.get(actor, parent_id), do: room(actor, parent)
  end

  defp room(_actor, _daily), do: {:ok, nil}

  # What the store is told of a write that names no turn's call: whether
  # it is the person's own signed-in session, decided from the context
  # alone. The store decides against the row it locks whether that is
  # needed (`Arca.CronSchedule.update/4`).
  defp by_person?(ctx), do: aqua_writer(ctx) == :ok

  # When a write leaves the schedule firing: a cron expression, or `at`,
  # one time, as the cron expression naming that minute in UTC with
  # `once`. An update naming neither keeps the schedule's time and its
  # cursor, recurring or once.
  defp timing(%{"cron_expression" => cron, "at" => at}, _current)
       when is_binary(cron) and is_binary(at),
       do: {:error, {:invalid_argument, "A schedule names a cron_expression or an at, not both"}}

  defp timing(%{"at" => at}, _current) when is_binary(at),
    do: with({:error, _} = refused <- once_at(at), do: of("at", refused))

  defp timing(%{"cron_expression" => cron}, _current) when is_binary(cron) do
    with :ok <- validate_cron(cron),
         do: {:ok, %{cron_expression: cron, once: false, next_run_at: next_run(cron)}}
  end

  defp timing(_args, nil),
    do: {:error, {:invalid_argument, "Missing required arguments: cron_expression or at"}}

  defp timing(_args, _current), do: {:ok, %{}}

  # An update's timing as it changes the schedule: one that names the
  # time the schedule already has moves no cursor, so a run already due, a
  # catch-up among them, still runs. A recurring time is its cron
  # expression; one time is its minute, since its expression names no year.
  defp moved_timing(%{once: false, cron_expression: cron}, %{once: false, cron_expression: cron}),
    do: %{}

  defp moved_timing(%{once: true, next_run_at: at}, %{once: true, next_run_at: at}), do: %{}

  defp moved_timing(timing, _schedule), do: timing

  # One time: at least a minute ahead as any fire is, rounded up to the
  # minute, and at most a year ahead by the date itself, so the cron
  # expression naming that minute, which names no year, next matches it.
  defp once_at(at) do
    with {:ok, asked} <- parse_at(at) do
      now = DateTime.utc_now()
      time = round_up_to_minute(asked)

      cond do
        DateTime.diff(asked, now, :second) < 60 ->
          {:error, {:invalid_argument, "at must be at least a minute ahead"}}

        DateTime.compare(time, DateTime.shift(now, year: 1)) == :gt ->
          {:error,
           {:invalid_argument,
            "at must be at most a year ahead: a schedule names no year, so a later wake is a recurring schedule"}}

        true ->
          cron = "#{time.minute} #{time.hour} #{time.day} #{time.month} *"
          {:ok, %{cron_expression: cron, once: true, next_run_at: time}}
      end
    end
  end

  defp parse_at(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} ->
        {:ok, DateTime.shift_zone!(time, "Etc/UTC")}

      {:error, _} ->
        {:error,
         {:invalid_argument, "at is an ISO 8601 time with its offset, e.g. 2026-11-26T09:00:00Z"}}
    end
  end

  defp round_up_to_minute(time) do
    floor = %{time | second: 0, microsecond: {0, 6}}
    if DateTime.compare(floor, time) == :lt, do: DateTime.add(floor, 60, :second), else: floor
  end

  # No cap check here: the cap counts every non-deleted schedule, so a
  # paused schedule still occupies its slot and resume never mints one.
  defp resumed(ctx, schedule, args) do
    case Arca.CronSchedule.update(
           Sanctum.Context.actor(ctx),
           schedule.id,
           Map.put(resumed_cursor(schedule), :status, "active"),
           read(args)
         ) do
      {:ok, updated} ->
        Opus.Schedules.Scheduler.resume(ctx.instance, updated.id)
        ScheduleChanges.changed(Sanctum.Context.actor(ctx), updated.id)
        read_back(ctx, updated)

      {:error, reason} ->
        store_refusal(reason, args["schedule_id"])
    end
  end

  # The definition a caller read, which the store compares under the row's
  # lock; a pause or a resume that names none is made as the row stands.
  defp read(%{"definition" => read}) when is_binary(read), do: [definition: read]
  defp read(_args), do: []

  # Where a resumed schedule's cursor goes: a recurring one's to its next
  # time; a once one's stays where it was while that is ahead, and one
  # whose time passed while it was paused, or whose fire the pause ended
  # (`Arca.CronSchedule.update/4` put that fire's time back), is due now,
  # a time no occurrence of it holds. A once one with no cursor fired
  # already, and its run's end removes it.
  defp resumed_cursor(%{once: true, next_run_at: %DateTime{} = at}) do
    now = DateTime.utc_now()
    if DateTime.compare(at, now) == :gt, do: %{}, else: %{next_run_at: now}
  end

  defp resumed_cursor(%{once: true}), do: %{}
  defp resumed_cursor(schedule), do: %{next_run_at: next_run(schedule.cron_expression)}

  @doc """
  What a fire of a schedule's line for Aqua says (`Opus.schedule_fire_text/2`):
  the line, opened with "`maker` set this schedule:" when a turn's agent
  made it. The schedule's name is a label and no part of it. Every write
  bounds this whole text at the longest message a fire may send
  (`fire_fits/1`), so a saved line always fits its fire.
  """
  @spec fire_text(String.t() | nil, String.t()) :: String.t()
  def fire_text(maker, line) when is_binary(maker) and is_binary(line),
    do: "#{maker} set this schedule:\n\n#{line}"

  def fire_text(nil, line) when is_binary(line), do: line

  # A row's fire, with who set it, is no longer than a message a fire may
  # send; a reagent's row fires no line. The store asks it of the row as
  # an update leaves it, in its transaction (`Arca.CronSchedule.update/4`),
  # and a create of the row it makes.
  defp fire_fits(%{reference: @aqua_line} = row) do
    line =
      case Jason.decode(row.input || "") do
        {:ok, %{"line" => line}} when is_binary(line) -> line
        _unread -> ""
      end

    if byte_size(fire_text(row.maker, line)) > @max_line_bytes,
      do:
        {:error,
         {:invalid_argument,
          "The line is too long: with who set it, a fire's message holds at most 32 KiB"}},
      else: :ok
  end

  defp fire_fits(_reagent), do: :ok

  # A reagent's schedule's input: its call document, exactly the function
  # and its args, written as the run reads it (`Prima.Call`).
  defp call_input(%{"function" => function, "args" => args} = input) when map_size(input) == 2 do
    case Prima.Call.new(function, args) do
      {:ok, call} ->
        case Prima.Call.encode(call) do
          {:ok, text} -> {:ok, text}
          {:error, :unencodable} -> of("input.args", {:error, {:invalid_argument, @call_input}})
        end

      # The sentences are the run's own for the same call (`Opus.Provider.call/2`).
      {:error, part} ->
        of("input.#{part}", Opus.Provider.call(function, args))
    end
  end

  defp call_input(_input), do: of("input", {:error, {:invalid_argument, @call_input}})

  # The line is the input's one field: a non-empty text a person could send.
  defp aqua_input(%{"input" => %{"line" => line} = input})
       when is_binary(line) and map_size(input) == 1 do
    line = String.trim(line)

    cond do
      line == "" ->
        of("input.line", {:error, {:invalid_argument, "A line for Aqua must say something"}})

      byte_size(line) > @max_line_bytes ->
        of("input.line", {:error, {:invalid_argument, "The line is too long"}})

      true ->
        {:ok, safe_encode(%{"line" => line})}
    end
  end

  defp aqua_input(_args),
    do:
      of("input", {:error, {:invalid_argument, "A line for Aqua is the input {\"line\": text}"}})

  # Aqua is the one agent a schedule holds a line for.
  defp no_other_agent(reference) do
    if Prima.AgentRef.agent_ref?(reference),
      do:
        of(
          "reference",
          {:error, {:invalid_argument, "A schedule holds a line only for Aqua (#{@aqua_line})"}}
        ),
      else: :ok
  end

  # What an update writes of the schedule it names, held to every check
  # that needs no transaction, the same for its describe and its handler:
  # what it does not name is not there.
  defp change(ctx, writer, schedule, args) do
    with :ok <- name_allowed(args["name"]),
         {:ok, timing} <- timing(args, schedule),
         {:ok, missed} <- missed_runs(args, schedule),
         :ok <- no_quiet_line(args["reference"] || schedule.reference, args["quiet"]),
         {:ok, line} <- aqua_update(writer, schedule, args) do
      named = for key <- [:name, :concurrency], said = args["#{key}"], into: %{}, do: {key, said}
      change = missed |> Map.merge(moved_timing(timing, schedule)) |> Map.merge(named)
      target_update(ctx, writer, schedule, args, change, repeated_line(line, schedule))
    end
  end

  # What an update does to the schedule's target: a reagent's
  # (`:reagent`), or an Aqua line's. An update that touches what starts a
  # turn of an Aqua line or of an agent's schedule (the reference, the input,
  # `quiet` or the time), or makes a schedule start one, is the person's;
  # one that leaves a line names the call the reagent runs.
  defp aqua_update(writer, schedule, args) do
    aqua? = schedule.reference == @aqua_line
    to_aqua? = args["reference"] == @aqua_line
    leaving? = aqua? and Map.has_key?(args, "reference") and not to_aqua?
    turns? = aqua? or to_aqua? or Arca.CronSchedule.agents?(schedule)

    touches? =
      Map.has_key?(args, "reference") or Map.has_key?(args, "input") or
        Map.has_key?(args, "quiet") or is_binary(args["cron_expression"]) or
        is_binary(args["at"])

    cond do
      turns? and touches? and not writer.person? ->
        {:error, :schedule_turns_by_person}

      not aqua? and not to_aqua? ->
        with :ok <- no_other_agent(args["reference"]), do: {:ok, :reagent}

      leaving? and not is_map_key(args, "input") ->
        {:error, {:invalid_argument, @call_input}}

      leaving? ->
        {:ok, :reagent}

      true ->
        line_update(writer, args, aqua?)
    end
  end

  # An Aqua line kept or made: the line when the update names one, which
  # making one requires, asked beside the writing turn's chat.
  defp line_update(writer, args, aqua?) do
    pinned =
      if aqua?,
        do: %{},
        else: %{reference: @aqua_line, resolved_reference: @aqua_line, quiet: false}

    if Map.has_key?(args, "input") or not aqua? do
      with {:ok, input_json} <- aqua_input(args),
           do: {:ok, {:aqua, Map.merge(pinned, %{input: input_json, beside: writer.beside})}}
    else
      {:ok, {:aqua, pinned}}
    end
  end

  # What an update writes of a line it keeps: its input only when that
  # is another line, and its chat only when the writer names another
  # one. A line sent again, as a rename's form sends it, and a write from
  # a session, which names no chat, leave the chat it was made beside.
  defp repeated_line({:aqua, attrs}, %{reference: @aqua_line} = schedule) do
    attrs =
      attrs
      |> Map.reject(fn {key, value} -> key == :input and value == schedule.input end)
      |> Map.reject(fn {key, value} ->
        key == :beside and (value == schedule.beside or value == Arca.CronSchedule.beside(nil))
      end)

    {:aqua, attrs}
  end

  defp repeated_line(line, _schedule), do: line

  # The reference and input an update writes, as its target is a
  # reagent's (re-resolved as at create, and its input a call) or an Aqua
  # line's.
  defp target_update(ctx, _writer, _schedule, _args, update_attrs, {:aqua, attrs}) do
    with :ok <- key_admits(ctx, @aqua_line), do: {:ok, Map.merge(update_attrs, attrs)}
  end

  defp target_update(ctx, writer, schedule, args, update_attrs, :reagent) do
    update_attrs = update_attrs |> quieted(args) |> asked_beside(writer, schedule, args)

    with :ok <- key_admits(ctx, args["reference"] || schedule.reference),
         {:ok, update_attrs} <- maybe_resolve_reference(ctx, args, update_attrs),
         {:ok, update_attrs} <- maybe_call_input(args, update_attrs),
         :ok <- maybe_verify_call(ctx, schedule, args, update_attrs),
         do: {:ok, update_attrs}
  end

  defp quieted(update_attrs, %{"quiet" => quiet?}) when is_boolean(quiet?),
    do: Map.put(update_attrs, :quiet, quiet?)

  defp quieted(update_attrs, _args), do: update_attrs

  # A turn that changes what a schedule runs, or whether it is quiet, is
  # the chat its turns are then asked beside, as a line's is
  # (`repeated_line/2`); a session names no chat and leaves it.
  defp asked_beside(update_attrs, %{beside: beside}, schedule, args) do
    changes? = Enum.any?(["reference", "input", "quiet"], &is_map_key(args, &1))

    if changes? and beside not in [schedule.beside, Arca.CronSchedule.beside(nil)],
      do: Map.put(update_attrs, :beside, beside),
      else: update_attrs
  end

  # The call is looked up only when the update names the reagent or the
  # input: any other change leaves what the schedule runs.
  defp maybe_verify_call(ctx, schedule, args, update_attrs) do
    if is_binary(args["reference"]) or is_map_key(args, "input") do
      left = Map.merge(Map.take(schedule, [:resolved_reference, :input]), update_attrs)

      with {:ok, call} <- stored_call(left),
           do: named(verify_call(ctx, left.resolved_reference, call))
    else
      :ok
    end
  end

  defp maybe_call_input(%{"input" => input}, update_attrs) do
    with {:ok, input_json} <- call_input(input),
         do: {:ok, Map.put(update_attrs, :input, input_json)}
  end

  defp maybe_call_input(_args, update_attrs), do: {:ok, update_attrs}

  defp next_run(cron) do
    case compute_next_run(cron) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  defp maybe_resolve_reference(ctx, %{"reference" => reference}, update_attrs)
       when is_binary(reference) do
    with {:ok, ref, resolved} <- resolve_for_schedule(ctx, reference, "update schedule reference") do
      {:ok, update_attrs |> Map.put(:reference, ref) |> Map.put(:resolved_reference, resolved)}
    end
  end

  defp maybe_resolve_reference(_ctx, _args, update_attrs), do: {:ok, update_attrs}

  defp safe_encode(value), do: Prima.Json.safe_encode(value)
end
