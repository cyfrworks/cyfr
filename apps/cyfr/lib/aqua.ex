# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua do
  @moduledoc """
  The agent-orchestration domain: threads, turns, and the action
  plane an agent speaks through.

  - `Aqua.Runner` — one process per thread; every send is admitted
    and accepted through it, and it owns the turns' lifecycle. A
    thread's cards are runs of their rows.
  - `Aqua.Loop` — one turn, run by the process that holds its slot: the
    model rounds, the dispatch, and each call decided (`Aqua.Loop.Turn`,
    `Aqua.Loop.Binding`, `Aqua.Loop.Request`, `Aqua.Loop.Planner`,
    `Aqua.Loop.Policy`).
  - `Aqua.Crew` — the crew index, the soul's hand-off to a crew member,
    worked in a child thread of the room, and the delivery of requests
    and replies.
  - `Aqua.Tape` — the one persistence port of the runner and the loop.
  - `Aqua.Launch` — the one dispatcher of a launch, run as a person.
  - `Aqua.Prompt` — the one composer of the system prompt, from the
    resolved agent and the turn's pinned authority.
  - `Aqua.Hands` — the pseudo-tools that run on the bundled reagents, and
    the console intents (`Aqua.Intents`).
  - `Aqua.AgentConfig` — the soul's and the crew's definitions;
    `Aqua.Roster` — who is on its threads.
  - `Aqua.Files.Path`, `Aqua.Files.Agent`, `Aqua.Files.Template`,
    `Aqua.Files.Index`, `Aqua.Files.Packs` — Aqua's files: the `aqua/`
    tree, its soul, crew and packs, the agent index projected from it, and
    the `aqua` tool that reads and writes them (`Aqua.Providers.Aqua`).
    `Aqua.Files.Seed` makes an athanor's copy of what ships at its first
    read; a program session mounts the packs through `Opus.Packs`.
  - `Aqua.Avatar` — the crew's avatars, put together from the parts of a
    set, which are files of a pack.
  - `Aqua.Models` — what a model can do, the model listing, an agent's
    brain options, whether each agent's brain is ready and what is known
    of its program.
  - `Aqua.ScheduleNotes` — a schedule's outcome kept as a note when the
    schedule asked for it; `Aqua.ScheduleTurns` — a schedule's line for
    Aqua, each fire a turn of the daily thread current when it fires.
  - `Aqua.Day` — the person's day, and the daily thread that holds it.
  - `Aqua.Providers.Workspace` — workspace threads, opened from a daily
    thread for one piece of work, which the soul works in turns of their
    own, reporting back to it; `Aqua.Steps` — what Aqua did in a thread, one
    sentence a step.
  - `Aqua.Aloud` — the one deliberate copy: your own lines, said into a
    shared thread you sit in.
  - `Aqua.Notes` — what somebody chose to keep out of a thread: the
    athanor's pinned page and its filed pile, surviving the tape.
  - `Aqua.RoomExcerpt` — a shared thread's lines, read for the person's
    Aqua by its tool (`threads.read`, `threads.search`) as quoted material.
  - `Aqua.Attachments` — chat attachment refs and blobs.
  - `Aqua.Ops` — the single seam onto the gate's dispatch
    (`Aqua.ToolSeamTest` keeps it the only one).

  This is domain, not console: it drives `PrismWeb`'s chat through PubSub
  broadcasts and rows, and never names the console back (pinned by
  `Cyfr.Boundaries`).

  The functions below are the domain's door for callers outside it.
  """

  use Boundary,
    deps: [Compendium, Opus, Cyfr, Sanctum, Arca],
    exports: [
      Files.Index,
      Files.Packs,
      Files.Path,
      Supervisor,
      Text
    ],
    check: [aliases: true]

  alias Aqua.{Attachments, Models, Notes}
  alias Sanctum.Context

  @doc """
  Aqua's modules that hold work for a CYFR between its requests or have
  a time that work falls due (`Prima.InstanceParticipant`): the thread
  runners and the nudge of quiet workspace threads.
  """
  @spec participants() :: [module()]
  def participants, do: [Aqua.Runner, Aqua.Nudge]

  @doc "The model listing the console's pickers show. See `Aqua.Models.catalogue/1`."
  @spec models(Context.t()) :: {:ok, map()} | {:error, :forbidden | :unavailable}
  defdelegate models(ctx), to: Models, as: :catalogue

  @doc "One brain asked for its models on the person's demand. See `Aqua.Models.models/2`."
  @spec models(Context.t(), String.t()) ::
          {:ok, [String.t()]} | {:refused, String.t()} | {:error, String.t()}
  defdelegate models(ctx, ref), to: Models

  @doc "Every brain the athanor can connect. See `Aqua.Models.providers/1`."
  @spec providers(Context.t()) :: {:ok, [Models.provider()]} | {:error, :forbidden | :unavailable}
  defdelegate providers(ctx), to: Models

  @doc "A key as CYFR's shipped definition declares it. See `Aqua.Models.shipped_key/2`."
  @spec shipped_key(Context.t(), String.t()) :: {:ok, Models.shipped_key()} | :not_shipped
  defdelegate shipped_key(ctx, provider), to: Models

  @doc "Whether each agent's brain is ready, by name. See `Aqua.Models.model_status/2`."
  @spec model_status(Context.t() | nil, [map()]) :: %{String.t() => {atom(), String.t()}}
  defdelegate model_status(ctx, agents), to: Models

  @doc "Why a brain of that status takes no job, or `:ready`. See `Aqua.Crew.unready/1`."
  @spec unready(Models.status() | nil) :: Aqua.Crew.unready() | :ready
  defdelegate unready(status), to: Aqua.Crew

  @doc "The options an agent's brain declares. See `Aqua.Models.brain_options/2`."
  @spec brain_options(Context.t(), map()) :: {:ok, [map()]} | {:error, term()}
  defdelegate brain_options(ctx, agent), to: Models

  @doc """
  The models, each with its efforts, and the access choices a program
  brain's program lists, by asking it. See `Aqua.Models.program_listing/2`.
  """
  @spec program_listing(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  defdelegate program_listing(ctx, agent), to: Models

  @doc "What is known of an agent's program, never asking it. See `Aqua.Models.known_program/2`."
  @spec known_program(Context.t(), map()) :: Aqua.Models.known()
  defdelegate known_program(ctx, agent), to: Models

  @doc "The model a check of a program asks. See `Aqua.Models.selected_model/3`."
  @spec selected_model(Context.t(), String.t(), String.t() | nil) :: String.t() | nil
  defdelegate selected_model(ctx, program, member \\ nil), to: Models

  @doc "Whether anyone on a program is on a model they chose. See `Aqua.Models.model_named?/2`."
  @spec model_named?(Context.t(), String.t()) :: boolean()
  defdelegate model_named?(ctx, program), to: Models

  @doc "Whether a program's last check asked this model. See `Aqua.Models.checked_for?/2`."
  @spec checked_for?(Models.known(), String.t() | nil) :: boolean()
  defdelegate checked_for?(known, model), to: Models

  @doc "Whether a program said it is signed out. See `Aqua.Models.signed_out?/1`."
  @spec signed_out?(Aqua.Models.known() | nil) :: boolean()
  defdelegate signed_out?(known), to: Models

  @doc "What is known of a program nobody has asked."
  @spec nothing_known() :: Aqua.Models.known()
  defdelegate nothing_known(), to: Models

  @doc "Watch the status, the check and the install of an agent's program that are out. See `Aqua.Models.watch_program/2`."
  @spec watch_program(Context.t(), map()) :: %{
          optional(:status | :check | :update) => {pid(), reference()}
        }
  defdelegate watch_program(ctx, agent), to: Models

  @doc """
  The words a person reads for the permission `action` of `tool`: those
  its operation is declared with (`Prima.Operation`), as the system layer
  names a change, and for a virtual tool, which declares its family's
  title alone, that title and the action. Never the `tool.action` name.
  """
  @spec action_title(String.t(), String.t()) :: String.t()
  def action_title(tool, action) do
    with nil <- declared_words(tool, action),
         %{title: title} <- Sanctum.VirtualTools.table()[tool] do
      "#{title}: #{action}"
    else
      words when is_binary(words) -> words
      _undeclared -> "Another action"
    end
  end

  @doc """
  The words a person reads for the tool family `tool`: the title its
  operations are declared with (`Prima.Operation`), or a virtual tool's
  family title; its name while it declares none.
  """
  @spec tool_title(String.t()) :: String.t()
  def tool_title(tool) do
    with {:ok, %{title: title}} <- Sanctum.Catalog.get_tool(tool) do
      title
    else
      _untitled ->
        case Sanctum.VirtualTools.table()[tool] do
          %{title: title} -> title
          _undeclared -> tool
        end
    end
  end

  @doc """
  Whether a turn is offered `tool.action`, which is what the Aqua page
  lists for Aqua: an action a running chain reaches
  (`Sanctum.Catalog.chain_reachable?/2`), or `execution.run`, the launch
  the loop hands to `Aqua.Launch` to run outside the chain. The loop
  launches `execution.run_stream` too when a soul's own file names it, but
  it is not offered.
  """
  @spec turn_reachable?(String.t(), String.t()) :: boolean()
  def turn_reachable?("execution", "run"), do: true
  def turn_reachable?(tool, action), do: Sanctum.Catalog.chain_reachable?(tool, action)

  defp declared_words(tool, action) do
    case Sanctum.Catalog.operations() do
      %{^tool => {_module, %{operations: operations}}} ->
        Enum.find_value(operations, &(&1.action == action && &1.description))

      _not_in_the_table ->
        nil
    end
  end

  @doc """
  What the person's MCP servers named `servers` offer now, and why each
  outside entry of `tools`, the soul's list, is not handed, as a turn
  would say: the Aqua page's one read of them. See
  `Aqua.Loop.Turn.offerings/3`.
  """
  @spec offerings(Context.t(), [String.t()], [String.t()]) :: Aqua.Loop.Turn.offerings()
  defdelegate offerings(ctx, tools, servers), to: Aqua.Loop.Turn

  @doc "The storage path of one message attachment's blob (`Aqua.Attachments.blob_path/3`)."
  @spec attachment_blob_path(String.t(), String.t(), Attachments.ref()) ::
          {:ok, [String.t()]} | :error
  defdelegate attachment_blob_path(thread_id, message_id, ref), to: Attachments, as: :blob_path

  @doc "Whether a row is a request to a crew member (`Aqua.Tape.request?/1`)."
  @spec request?(Aqua.Tape.row()) :: boolean()
  defdelegate request?(row), to: Aqua.Tape

  @doc "The crew member a thread names for its Aqua, or nil (`Aqua.Tape.thread_member/2`)."
  @spec thread_member(Context.t(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  defdelegate thread_member(ctx, thread_id), to: Aqua.Tape

  @doc """
  A message row's attachment refs, each whose bytes the person deleted
  marked removed (`Aqua.Attachments.as_kept/2`).
  """
  @spec attachments_as_kept(Sanctum.Context.t(), Aqua.Tape.row()) :: [Attachments.ref()]
  defdelegate attachments_as_kept(ctx, message), to: Attachments, as: :as_kept

  @doc "The attachment refs a message row carries (`Aqua.Attachments.refs_of/1`)."
  @spec attachment_refs(Aqua.Tape.row()) :: [Attachments.ref()]
  defdelegate attachment_refs(message), to: Attachments, as: :refs_of

  @doc "An attachment name with its control characters removed (`Aqua.Attachments.strip_controls/1`)."
  @spec strip_attachment_name(String.t()) :: String.t()
  defdelegate strip_attachment_name(name), to: Attachments, as: :strip_controls

  @doc "The per-message attachment bounds (`Aqua.Attachments.limits/0`)."
  @spec attachment_limits() :: %{max_files: pos_integer(), max_file_bytes: pos_integer()}
  defdelegate attachment_limits(), to: Attachments, as: :limits

  @doc "The virtual tools with each action's kind (`Aqua.Hands.list_for_panel/0`)."
  @spec virtual_tool_catalog() :: [{String.t(), [{String.t(), atom()}]}]
  defdelegate virtual_tool_catalog(), to: Aqua.Hands, as: :list_for_panel

  @doc "The most bytes the athanor's pinned page holds (`Aqua.Notes.pin_max_bytes/0`)."
  @spec pin_max_bytes() :: pos_integer()
  defdelegate pin_max_bytes(), to: Notes

  @doc "The sentence for what a notes write answered, or nil (`Aqua.Notes.describe/1`)."
  @spec describe_note_result(term()) :: String.t() | nil
  defdelegate describe_note_result(result), to: Notes, as: :describe

  @doc "The athanor's pinned page (`Aqua.Notes.pinned_page/1`)."
  @spec pinned_note_page(Context.t()) :: {:ok, String.t()} | {:error, :not_found}
  defdelegate pinned_note_page(ctx), to: Notes, as: :pinned_page

  @doc "Who is on the athanor's threads, the soul first (`Aqua.Roster.roster/1`)."
  @spec roster(Context.t()) :: [map()]
  defdelegate roster(ctx), to: Aqua.Roster

  @doc "A thread's runner state as viewers see it (`Aqua.Runner.joined/3`)."
  @spec thread_state(Prima.Instance.t(), String.t(), String.t()) :: map() | {:error, term()}
  defdelegate thread_state(instance, thread_id, athanor_id), to: Aqua.Runner, as: :joined

  @doc """
  Keep the person's browser's report of their time zone and language, a
  map that may hold `"time_zone"` and `"locale"`, as theirs, in one write
  of what reads and differs (`Aqua.Reading.put/3`).
  """
  @spec put_reading(Prima.Instance.t(), String.t(), map()) :: :ok | {:error, term()}
  defdelegate put_reading(instance, user_id, report), to: Aqua.Reading, as: :put

  @doc """
  The date now in the person's own time zone (`Aqua.Day.today/1`): which
  daily thread is today's. A read, which makes no thread.
  """
  @spec today(Context.t()) :: Date.t()
  defdelegate today(ctx), to: Aqua.Day

  @doc """
  Tell every screen of the person that their day may have moved
  (`Aqua.Day.tell/1`): what a screen that saw the date move with nothing
  written, as at midnight, says to the others.
  """
  @spec tell_day(Context.t()) :: :ok
  defdelegate tell_day(ctx), to: Aqua.Day, as: :tell

  @doc """
  Move the person's read mark of `thread_id` to `seq`, forward only, while a
  view shows it, and announce the thread again to their list with its
  count (`Aqua.ThreadList`).
  """
  @spec mark_read(Context.t(), String.t(), non_neg_integer()) :: :ok | {:error, term()}
  defdelegate mark_read(ctx, thread_id, seq), to: Aqua.ThreadList

  @doc """
  The person's list of threads, the latest activity first: their
  athanor's daily and workspace threads, archived ones marked, and the
  shared threads they sit in, each with a workspace thread's tags and
  state and a pair's other person (`with`); `title:` narrows it to the
  threads whose title holds that text, a pair by the other person's
  name, folded as a search folds it, and `tag:` to the workspace threads
  that carry that tag, each over every thread of theirs
  (`Aqua.ThreadList.threads/2`).
  """
  @spec threads(Context.t(), keyword()) :: {:ok, [Aqua.ThreadList.entry()]} | {:error, term()}
  defdelegate threads(ctx, opts), to: Aqua.ThreadList

  @doc """
  Every workspace thread not archived, the latest activity first, each
  with its title and the canvas that draws it: the threads a screen moves
  between beside the daily thread, read whole
  (`Aqua.ThreadList.workspace_threads/1`).
  """
  @spec workspace_threads(Context.t()) ::
          {:ok, [Aqua.ThreadList.shown()]} | {:error, term()}
  defdelegate workspace_threads(ctx), to: Aqua.ThreadList

  @doc """
  The workspace thread a screen is asked to show by its id, as
  `workspace_threads/1` lists it, archived or not (`archived`), or
  `{:error, :not_found}` for another athanor's or CYFR's, another kind's,
  or none (`Aqua.ThreadList.workspace_thread/2`).
  """
  @spec workspace_thread(Context.t(), String.t()) ::
          {:ok, Aqua.ThreadList.shown()} | {:error, :not_found | term()}
  defdelegate workspace_thread(ctx, thread_id), to: Aqua.ThreadList

  @doc """
  The canvas that draws the daily thread (`:daily`) or the thread
  `thread_id`: the layout's `daily` for a daily thread, a workspace
  thread's own, else the layout's `workspace`; for a shared thread its
  page, as `Sanctum.SharedThreads.page/3` answers it
  (`Aqua.ThreadList.canvas/2`).
  """
  @spec thread_canvas(Context.t(), :daily | String.t()) ::
          {:ok, Prima.Layout.ref() | Sanctum.SharedThreads.page()}
          | {:error, :not_found | term()}
  defdelegate thread_canvas(ctx, thread), to: Aqua.ThreadList, as: :canvas

  @doc """
  One workspace thread as a view reads it
  (`Aqua.Providers.Workspace.record/2`).
  """
  @spec workspace(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate workspace(ctx, thread_id), to: Aqua.Providers.Workspace, as: :record

  @doc """
  How many cards a list of `thread_id`'s would show, every day's for a
  daily thread, and how many of them wait on the person
  (`Aqua.Providers.Card.counts/2`); nil when they cannot be read.
  """
  @spec cards_counts(Context.t(), String.t()) :: Aqua.Prompt.cards() | nil
  defdelegate cards_counts(ctx, thread_id), to: Aqua.Providers.Card, as: :counts

  @doc """
  The title of each card of `thread_id`'s own, by the `seq` its key names
  (`Prima.Card.key/1`): what a screen names a card by where a line names
  it by its key. nil when the cards cannot be read.
  """
  @spec card_titles(Context.t(), String.t()) :: %{pos_integer() => String.t()} | nil
  defdelegate card_titles(ctx, thread_id), to: Aqua.Providers.Card, as: :titles

  @doc "What a person reads while their browser setting is off. See `Aqua.Providers.Browser.turned_off/0`."
  @spec browser_turned_off() :: String.t()
  defdelegate browser_turned_off(), to: Aqua.Providers.Browser, as: :turned_off

  @doc """
  A thread's steps across its turns, newest first, each a sentence of
  what Aqua did (`Aqua.Steps.steps/3`).
  """
  @spec steps(Context.t(), String.t(), keyword()) ::
          {:ok, [Aqua.Steps.step()]} | {:error, term()}
  defdelegate steps(ctx, thread_id, opts \\ []), to: Aqua.Steps

  @doc "Whether a workspace thread's Stop would end anything (`Aqua.Tape.stop_ends?/2`)."
  @spec stop_ends?(Context.t(), String.t()) :: boolean() | {:error, term()}
  defdelegate stop_ends?(ctx, thread_id), to: Aqua.Tape

  @doc "An empty stream of a running turn's answers (`Aqua.Loop.Stream.new/0`)."
  @spec stream_new() :: Aqua.Loop.Stream.t()
  defdelegate stream_new(), to: Aqua.Loop.Stream, as: :new

  @doc "A stream once a step's text row landed in place of its answer (`Aqua.Loop.Stream.landed/2`)."
  @spec stream_landed(Aqua.Loop.Stream.t(), Aqua.Tape.row()) :: Aqua.Loop.Stream.t()
  defdelegate stream_landed(stream, row), to: Aqua.Loop.Stream, as: :landed

  @doc "A stream moved to a newer turn fence (`Aqua.Loop.Stream.advance/2`)."
  @spec stream_advance(Aqua.Loop.Stream.t(), pos_integer()) :: Aqua.Loop.Stream.t()
  defdelegate stream_advance(stream, fence), to: Aqua.Loop.Stream, as: :advance

  @doc "A stream with an abandoned answer's entry dropped (`Aqua.Loop.Stream.abandoned/2`)."
  @spec stream_abandoned(Aqua.Loop.Stream.t(), map()) :: Aqua.Loop.Stream.t()
  defdelegate stream_abandoned(stream, marker), to: Aqua.Loop.Stream, as: :abandoned

  @doc "A stream with one delta applied (`Aqua.Loop.Stream.add/2`)."
  @spec stream_add(Aqua.Loop.Stream.t(), map()) :: Aqua.Loop.Stream.t()
  defdelegate stream_add(stream, delta), to: Aqua.Loop.Stream, as: :add

  @doc "The streamed answers a viewer shows (`Aqua.Loop.Stream.texts/1`)."
  @spec stream_texts(Aqua.Loop.Stream.t()) ::
          [%{step_id: String.t(), role: String.t() | nil, text: String.t()}]
  defdelegate stream_texts(stream), to: Aqua.Loop.Stream, as: :texts

  @doc "A stream with the loop's list of calls kept (`Aqua.Loop.Stream.put_activity/2`)."
  @spec stream_put_activity(Aqua.Loop.Stream.t(), map()) :: Aqua.Loop.Stream.t()
  defdelegate stream_put_activity(stream, update), to: Aqua.Loop.Stream, as: :put_activity

  @doc "The running turn's calls a viewer shows (`Aqua.Loop.Stream.activity/1`)."
  @spec stream_activity(Aqua.Loop.Stream.t()) :: [Aqua.Loop.Stream.activity_entry()]
  defdelegate stream_activity(stream), to: Aqua.Loop.Stream, as: :activity

  @doc """
  The shared thread each of `turn_ids`' questions was asked beside, by
  turn id, for the turns of the person's athanor that have one
  (`Aqua.Tape.asked_beside/1`): where a line's Paste goes by default.
  """
  @spec asked_beside(Context.t(), [String.t()]) :: %{String.t() => String.t()}
  def asked_beside(%Context{} = ctx, turn_ids) when is_list(turn_ids) do
    for id <- Enum.uniq(turn_ids),
        is_binary(id),
        {:ok, turn} <- [Aqua.Tape.turn(ctx, id)],
        %{"shared_thread_id" => beside} <- [Aqua.Tape.asked_beside(turn)],
        into: %{},
        do: {id, beside}
  end

  # ---------------------------------------------------------------------------
  # Aqua's files, as the console reads them
  # ---------------------------------------------------------------------------

  @doc """
  The boot's re-sync of every filled athanor's Aqua against the release
  (`Aqua.Files.Seed.sync/1`), which the seed offer runs.
  """
  @spec sync_seeds(Prima.Instance.t()) :: :ok
  defdelegate sync_seeds(instance), to: Aqua.Files.Seed, as: :sync

  @doc "A pack as the archive it would be brought in by (`Aqua.Files.Packs.download/2`)."
  @spec download_pack(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate download_pack(ctx, pack), to: Aqua.Files.Packs, as: :download

  @doc "The type the soul carries (`Aqua.Files.Agent.soul_type/0`)."
  @spec agent_soul_type() :: String.t()
  defdelegate agent_soul_type(), to: Aqua.Files.Agent, as: :soul_type

  @doc "The type a crew member carries (`Aqua.Files.Agent.crew_type/0`)."
  @spec agent_crew_type() :: String.t()
  defdelegate agent_crew_type(), to: Aqua.Files.Agent, as: :crew_type

  @doc "The storage path of an agent's file (`Aqua.Files.Path.agent_file/1`)."
  @spec agent_file_path(String.t()) :: [String.t()]
  defdelegate agent_file_path(name), to: Aqua.Files.Path, as: :agent_file

  @doc """
  A `tools` list against the grammar the `aqua` tool's write applies
  (`Aqua.Files.Agent.check_tools/1`): what the Aqua page may offer to
  put on the list.
  """
  @spec agent_tools_check(term()) :: :ok | {:error, Aqua.Files.Agent.tools_error()}
  defdelegate agent_tools_check(tools), to: Aqua.Files.Agent, as: :check_tools

  @doc """
  One scroll of any pack, switched on or off, as the Scrolls page shows it
  (`Aqua.Files.Packs.view_scroll/3`).
  """
  @spec scroll_view(Context.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate scroll_view(ctx, pack, folder), to: Aqua.Files.Packs, as: :view_scroll

  @doc "Switch a pack on or off (`Aqua.Files.Packs.switch/3`)."
  @spec switch_pack(Context.t(), String.t(), boolean()) :: :ok | {:error, term()}
  defdelegate switch_pack(ctx, pack, on?), to: Aqua.Files.Packs, as: :switch

  @doc "Copy a scroll into a pack of the person's own (`Aqua.Files.Packs.copy/3`)."
  @spec copy_scroll(Context.t(), String.t(), String.t()) :: :ok | {:error, term()}
  defdelegate copy_scroll(ctx, name, to), to: Aqua.Files.Packs, as: :copy

  @doc """
  Bring a pack in, or take an update of a brought one, as the sheet showed
  it (`Aqua.Files.Packs.bring_in/4`).
  """
  @spec bring_in_pack(Context.t(), binary(), String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate bring_in_pack(ctx, archive, filename, params), to: Aqua.Files.Packs, as: :bring_in

  @doc """
  Crew members' avatars at a size, by name, each an image's address, or at
  several sizes from one reading (`Aqua.Avatar.faces/3`).
  """
  @spec faces(Context.t(), pos_integer() | [pos_integer()], [String.t()]) :: map()
  defdelegate faces(ctx, sizes, names), to: Aqua.Avatar

  @doc "What a crew member's avatar is chosen from (`Aqua.Avatar.wardrobe/3`)."
  @spec wardrobe(Context.t(), String.t(), map() | nil) :: {:ok, map()} | {:error, term()}
  defdelegate wardrobe(ctx, name, avatar), to: Aqua.Avatar

  @doc "Add an avatar part of the person's own from a file (`Aqua.Avatar.add/5`)."
  @spec add_avatar_part(Context.t(), String.t(), String.t(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate add_avatar_part(ctx, set, slot, filename, bytes), to: Aqua.Avatar, as: :add

  @doc "The most bytes an avatar part holds (`Aqua.Avatar.Drawing.max_bytes/0`)."
  @spec avatar_part_bound() :: pos_integer()
  defdelegate avatar_part_bound(), to: Aqua.Avatar.Drawing, as: :max_bytes

  @doc "Every pack the athanor holds, switched on or off (`Aqua.Files.Packs.list/1`)."
  @spec packs(Context.t()) :: {:ok, [map()]} | {:error, term()}
  defdelegate packs(ctx), to: Aqua.Files.Packs, as: :list

  @doc "The sheet an archive's pack is brought in after (`Aqua.Files.Packs.sheet/4`)."
  @spec pack_sheet(Context.t(), binary(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  defdelegate pack_sheet(ctx, archive, filename, opts), to: Aqua.Files.Packs, as: :sheet

  @doc """
  The sheet of the pack an Aqua's offer names, by the offer's row, its
  archive fetched from GitHub (`Aqua.Files.Packs.offered_sheet/3`): the
  sheet, the archive's bytes and the root Bring in passes with them.
  """
  @spec offered_pack_sheet(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def offered_pack_sheet(ctx, id),
    do: Aqua.Files.Packs.offered_sheet(ctx, id, &Aqua.Files.Packs.fetch/2)

  @doc """
  The share an Aqua's offer names (`aqua.share_offer`), by the offer's
  row, which the loop marked `proposed`, read under the person's own
  actor: the tincture's reference (`t:<publisher>.<name>`) and `name`,
  and its `audience`, `{:thread, id}` for the shared thread the offer
  names or `:everyone` when it names none, the sheet's preset
  (`PrismWeb.SystemLayer.Share.prompt/3`). Each is read again, the
  tincture among the person's own (`Compendium.inspect_entry/2`, the read
  the offer made) and a thread by the person's seat
  (`Sanctum.SharedThreads.get/3`). It shares nothing: the person's own
  sheet does, on their confirm. A row that holds no share offer is
  `{:not_found, "Offer", id}`, a tincture gone since `{:not_found,
  "Tincture", reference}` and a seat gone `{:not_found, "Thread", id}`.
  """
  @spec offered_share(Context.t(), String.t()) ::
          {:ok,
           %{tincture: String.t(), name: String.t(), audience: :everyone | {:thread, String.t()}}}
          | {:error, term()}
  def offered_share(%Context{} = ctx, id) when is_binary(id) do
    with {:ok, %{"tincture" => reference} = offer} <- offer_on_row(ctx, id),
         {:ok, name} <- own_tincture(ctx, reference),
         {:ok, audience} <- audience(ctx, offer) do
      {:ok, %{tincture: reference, name: name, audience: audience}}
    end
  end

  @doc """
  The share offer a proposal holds, in the one shape the loop writes for
  `aqua.share_offer` and nothing beside it: `%{"share" => %{"tincture" =>
  reference}}`, a share with everyone on this CYFR, or with `"thread"`
  beside the tincture, a share with that chat. Any other proposal holds
  none: the one reading of an offer's shape, the thread pane's and
  `offered_share/2`'s alike.
  """
  @spec share_offer(term()) :: {:ok, %{required(String.t()) => String.t()}} | :error
  def share_offer(%{"share" => %{"tincture" => reference, "thread" => thread} = offer} = proposal)
      when is_binary(reference) and is_binary(thread) and map_size(offer) == 2 and
             map_size(proposal) == 1,
      do: {:ok, offer}

  def share_offer(%{"share" => %{"tincture" => reference} = offer} = proposal)
      when is_binary(reference) and map_size(offer) == 1 and map_size(proposal) == 1,
      do: {:ok, offer}

  def share_offer(_proposal), do: :error

  # The offer on a model's result row the loop marked `proposed`
  # (`share_offer/1`).
  defp offer_on_row(ctx, id) do
    case Arca.ThreadStorage.get_message(Context.actor(ctx), id) do
      {:ok, %{kind: "tool_result", status: "proposed"} = row} ->
        case share_offer(Arca.ThreadStorage.payload(row)["proposal"]) do
          {:ok, offer} -> {:ok, offer}
          :error -> offer_not_found(id)
        end

      {:ok, _not_proposed} ->
        offer_not_found(id)

      {:error, reason} when reason in [:not_found, :no_athanor] ->
        offer_not_found(id)

      {:error, _reason} = failed ->
        failed
    end
  end

  defp offer_not_found(id), do: {:error, {:not_found, "Offer", id}}

  # The tincture, by its reference with no version, still one of the
  # person's own: its name.
  defp own_tincture(ctx, reference) do
    with {:ok, %Prima.EntryRef{kind: "t", version: nil, name: name}} <-
           Prima.EntryRef.parse(reference),
         {:ok, _tincture} <- Compendium.inspect_entry(ctx, reference) do
      {:ok, name}
    else
      {:error, :projection_unavailable} -> {:error, {:unavailable, "Tinctures"}}
      _not_own -> {:error, {:not_found, "Tincture", reference}}
    end
  end

  defp audience(ctx, %{"thread" => thread}) do
    case Sanctum.SharedThreads.get(ctx.instance, ctx.user_id, thread) do
      {:ok, _thread} -> {:ok, {:thread, thread}}
      {:error, {:not_found, _what, _id}} -> {:error, {:not_found, "Thread", thread}}
      {:error, _reason} = unread -> unread
    end
  end

  defp audience(_ctx, _everyone), do: {:ok, :everyone}

  @doc """
  One scroll by its full name, `<pack>:<scroll>`, read under the caller's
  actor (`Aqua.Files.Packs.skill/2`): the one read of a scroll by its
  name. A bare name is refused with a sentence naming the full names that
  match it.
  """
  @spec skill(Context.t(), term()) :: {:ok, Aqua.Files.Packs.scroll()} | {:error, term()}
  defdelegate skill(ctx, name), to: Aqua.Files.Packs

  @doc """
  A scroll's bound (`Aqua.Files.Packs`): the most bytes its manifest
  holds and the most characters its description holds.
  """
  @spec skill_bound() :: %{bytes: pos_integer(), description: pos_integer()}
  def skill_bound,
    do: %{bytes: Aqua.Files.Packs.max_bytes(), description: Aqua.Files.Packs.max_description()}

  @doc "The name of a person's first pack of their own, `mine` (`Aqua.Files.Packs.mine/0`)."
  @spec first_pack() :: String.t()
  defdelegate first_pack(), to: Aqua.Files.Packs, as: :mine

  @doc """
  The most bytes an archive a pack is brought in by may hold
  (`Aqua.Files.PackArchive.max_input/0`).
  """
  @spec pack_archive_bound() :: pos_integer()
  defdelegate pack_archive_bound(), to: Aqua.Files.PackArchive, as: :max_input

  @doc "The storage path of a pack's folder (`Aqua.Files.Path.pack_dir/1`)."
  @spec pack_dir(String.t()) :: [String.t()]
  defdelegate pack_dir(pack), to: Aqua.Files.Path
end
