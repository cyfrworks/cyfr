# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Brain do
  @moduledoc """
  The holder of a program used as a brain: one session of a brain's
  driver (`apps/locus/keeper/cmd/cyfr-claude-code`, `cmd/cyfr-codex`) for
  one thread, held by the attendant of each turn that works with it
  (`Aqua.Harness.Program`) and by the thread's runner between two (below,
  "Waiting"). A thread keeps one native
  session (`brain_session`) whichever agent its turns address, so one
  holder runs per thread. The driver runs beside the harness in its
  program row's box and speaks the harness's own protocol to it; this
  process speaks the brain wire (`Opus.Brain.Wire`) to the driver over a
  `run` session (`Opus.Programs.Session`), and holds nothing else of the
  harness's.

  ## One attendant

  The process that opens the session (`open/2`) is its one attached
  process, the attendant: it alone writes (`write/3`), it is handed what
  the driver says, and its exit ends the session. A later `open/2` for
  the same thread, another agent's work among them, for work that proves
  itself, ends this one first (`:replaced`), so a take-over never shares
  a session with the work it took over and no two driver processes run
  one native session: its next start resumes the native session in a new
  process.

  A take-over is decided by the holder it would end: that holder reads
  the opener's binding as it handles the request and ends only when the
  binding proves, so a stale open never ends its successor. The new holder
  reads the binding again before it opens the driver's session and after,
  so a binding that went stale while the opener waited opens nothing.

  ## Reading

  The driver's lines are read in order, each read past the last line the
  attendant said it took. Each batch is decoded whole and handed to the
  attendant as `{Opus.Brain, ref, {:lines, boot, lines}}`, `boot` the
  driver process's (its `hello`'s) and each line `{seq, event}`, its
  number in the session and the event it reads as; the next is read only
  once the attendant has said, by `read_on/3`, the last line whose effects
  it committed. A line at or before that one is never handed again, and
  the first line of a session is its driver's `hello`. Every line is the
  program's word: the harness runs under the driver's uid and can write as
  it does, so a line that does not read, one past a bound, a `hello` of
  another wire version, or a line lost unread ends the session.

  ## Writing

  One command is written at a time, after the driver's `hello`: the next
  only once the driver has answered the last (`started` or `gone`,
  `accepted` or `refused`, and for a `post` also `later`, which leaves the
  post the attendant's to write again). A `later` that answers anything
  but the post written last ends the session, as a line that does not
  read does. Whether a command reaches the driver is decided
  once, as it is about to be written, by the binding it is written under
  (below). A write the service did not answer may have reached the driver,
  and is never written again: the session ends `:interrupted`, and the
  next start resumes the native session, whose transcript says what it
  holds (`started.held`).

  The harness runs with the configuration its `start` names, unchanged:
  the member's model and options, its access among them, which the driver
  translates into the harness's own settings (`brain_wire.json`). A turn
  goes on only with a process started with the same, so that is the turn's
  configuration.
  It is the caller's word to the driver and grants nothing: every call the
  harness asks for is still decided by CYFR's gate.

  ## The binding to admitted work

  Each write names the work it is written for (`t:binding/0`): the turn,
  its person, its origin, its fence, the step that admitted the program's
  start, the program row and its epoch and the thread's session generation.
  As the command is about to be written, once the attendant's own veto
  (`admits?`) has said nothing against it, it is read again from the
  store:

    * the person stands, and is the turn's;
    * the turn is the thread's and agent's, of that origin, at that fence,
      and running; a paused turn may be written only a `post` or an
      `answer` (the narrow proof below);
    * the step is that turn's `program.start`, dispatched or closed as it
      ran, with no refusal and no Stop, and the call it was recorded for
      (its `tool_call` row) starts this row at this epoch: the loop
      dispatches a step only after deciding it, so the dispatched step is
      the proof;
    * the row is the holder's, a program whose talk is `brain` with a kept folder,
      enabled and at that epoch;
    * the thread is at that session generation.

  The veto is the attendant's and only ever withdraws: the stored step is
  the proof.

  A `start` names the binding's generation; a `work` and a `post` name the
  binding's turn as their work; an `answer` answers an ask the driver
  showed for the binding's turn and that has not been answered.

  A paused turn's proof is narrow: it delivers a `post` or an `answer` of
  its own work and nothing else, so a paused turn never starts the harness
  or sets its tools. A turn the store reads as anything but running or
  paused writes nothing.

  ## Waiting

  A program whose turn is over stays open for its thread's next. Its
  attendant lets it go to its keeper, the thread's runner (`rest/2`), once
  nothing is owed either way and the program said its turn is over (`idle`,
  `end_turn`): from then the session has no attendant and no binding, so
  nothing can be written to it. The keeper is told each time what it goes on
  with moves, and asks what that is (`standing/3`): what the driver says the
  program left running, and whether it began something by itself. The driver
  holds whole what the program begins and says so once (`woke`), so nothing of
  it is read before a turn has it. A keeper that is gone ends the program,
  since nothing would show it or stop it.

    * **At rest**, with nothing running, it waits two minutes, counted from
      its own word that its turn is over or from when what ran ended. It costs
      nobody a place: the service is told that it waits, and ends it, before
      any other start waits or is refused, when its place or its memory is
      needed (`Prima.LocusBackends`, "A program that waits"). The person's
      terminal or a sign-in on its row, an update, its row's change, its
      session's forgetting, its person's standing lost and CYFR's close each
      end it at once (`end_waiting/1`).
    * **At work in the background**, with something running or begun by
      itself, it is a program at work: its place is its own, an update waits
      for it, and a sign-in only keeps it from another turn. It ends four
      hours after its last word, and its keeper is told of every end of it,
      which the thread then says.

  An `open/2` of the thread for a turn that proves itself ends the wait and
  goes on with that process (`:went_on`) where it may still be used, for a
  person's message and for what the program began alike (`goes_on?/3`): the
  same row and epoch, agent, its brain and session generation, the same
  configuration, no tool the start did not have, the packs it loaded and the
  version its row's program is known at, and no sign-in or update since. One
  that is at rest is started anew for any other change of its start too: a
  briefing that reads otherwise, a tool that is gone. One that may not be used
  ends first, as every take-over ends the one before it (`:changed`), and
  another opens: nothing of an open process is changed. A turn of what the
  program began by itself (`own?`) goes on with that process alone and opens
  none. Each write after that is proved as any is, and the turn's end starts a
  whole wait again. An end as a turn goes on is that turn's
  (`Aqua.Harness.Program`).

  ## Paths no turn admits

  A `models`, a `status`, a `forget` or an `update` is never a delivery:
  `write/3` refuses each with nothing written, so no turn and no binding
  reaches one. Each runs in a process of its own under the holders' supervisor, which holds
  the row's owner, opens a new process of the driver, writes the one
  command after its `hello`, reads the one answer and ends; it starts no
  harness session and writes nothing else. It reads as a held session
  is read and watches its caller as an attendant is watched, and any
  other call of it waits for its end. A `hello` of another wire version
  answers any of them as it ends a held session, `{:error, :old_driver}`
  or `{:error, :new_driver}`, with nothing written.

    * **Cleanup** (`forget/2`) runs for the `brain_cleanup` consumer
      (`Opus.Brain.Cleanup`), for the session one `brain_forget` record
      names (`Prima.OutboxRecord.brain_forget/1`). The record is read
      again from the store, still owed to that consumer, and only what the
      stored record names is acted on, so a caller can hasten an owed
      removal and ask for no other. It runs under the record's thread,
      the key a holder of that session runs under: a holder there on the
      record's row whose session generation is the record's or older is
      ended first (`:forgotten`), so the box closes the driver's process
      that ran the session before the one that forgets it opens, and the
      backends service starts the forgetting driver under the thread's key
      only once nothing of that process is left; one of a
      later generation is a successor, one on another row holds nothing
      of that row's folder, and the removal waits for either, staying
      owed until that holder ends. A thread that holds the record's
      session again, under a later generation, is a successor too, and
      its session is never removed. The cleanup's own holder decides it,
      reading the record and the thread again once it owns the key and
      before anything opens, and a successor's open under the key waits
      for that holder to end. The answer is `forgot` for that record's id
      and session, or not a removal.
    * **Discovery** (`models/2`) runs only for a person at a screen, an
      interactive caller of the row's athanor (`Opus.Programs.caller/1`),
      for a brain's row of that athanor: the models, each with the efforts
      it takes, and the access choices the harness's driver lists. A turn's
      caller is a stranger to it.
    * **Status** (`status/3`) runs, as discovery does, for a brain's row of
      that athanor read by id at the epoch the caller showed: how its program
      stands, its version and its account, each by the program's own
      documented way. The driver writes nothing for it, sends no message and
      leaves no process; what a program writes in its own home when it is
      asked is its own. It is the one ask of the account.
    * **Update** (`update/3`) runs, as discovery does, only for a person
      at a screen and for a brain's row of that athanor, read by id at the
      epoch the caller showed: the program's own updater, run by its
      driver in the row's folder (the wire's `update`). Its answer is the
      versions before and after and what it did, or the driver's refusal. A
      program missing from the folder is installed so (no version before).
      It runs alone in the row's folder: the box opens it beside no other
      session of the row, and none beside it (`Opus.Programs.Box`,
      "Sessions").

  A discovery, a status or an update once begun is the row's, not its
  caller's, and a row has one of each at a time: its holder runs on to its
  answer or its deadline though whoever asked is gone, keeps what it learnt
  itself (below), and gives the answer to every caller that asks the same of
  the row meanwhile. So a page that closes loses no answer, and one that
  comes back watches the status or the update still out (`watch/3`), which
  starts none, and reads how it ended. An update tells the athanor's readers
  of its programs as it begins (`Cyfr.Bus.ProgramRows`), so a page open
  elsewhere watches it too, and it tells its end, as a status does. A
  discovery or a status asked while the backends service does not answer, as
  while it starts beside the CYFR, asks the service again until its
  deadline. One asked while an update of the row is out is refused, and an
  update waits for the discovery and the status out to end. A turn, a terminal or a sign-in that
  holds the row refuses an update (`:program_in_use`), and an update out
  refuses theirs (`:program_updating`).

  A forgetting transaction answers the sessions it owed
  (`t:Arca.ThreadStorage.forgotten/0`), and its caller closes their holders
  at once (`forgotten/3`), which also wakes the consumer.

  ## What is known of a program

  What a status answered is known whole (`standing`): how the program
  stands (`program`), its `version`, its `account` with the `plan` or the
  `connections` it names, and what its driver does with it by a documented
  way (`offers`). Only a status says what its account is. Any other answer
  that is news of a part of it, each by a typed member and never a word of a
  reason, changes that part, and each page then knows that no status has
  answered since, and asks one (`unsaid`): how a
  `refused` command found the program, with its version, the end of an
  update, whatever it did, and a start or a turn that ran of a program said
  signed out, whose account is then not known. A request that itself needs a
  sign-in says nothing here: another of the program's models may need none.
  A `started`'s version is kept beside what stands.

  A status that did not answer, or whose program did not say its account, is
  known with its time and the driver's words, or none where no answer came
  (`unanswered`): it changes nothing else known, and stands until a status
  answers. A program is so from when a sign-in of it ends
  (`Opus.Programs.Terminal`), which may have changed the account, until it
  is asked (`forget_account/1`). So does the person's leaving of the
  program's own terminal, and its end. A status out then may have read the account
  before that end: its holder drops that answer and asks once more, within
  its deadline, so whoever waits on it is given one from after it.

  When its own sign-in last ended well, by its exit status, is known apart
  (`sign_in_finished`), for a program that has no way to say its account: it
  says nothing of the account itself. It stands until another sign-in
  begins (`forget_finished/1`) or the program answers that it needs one.

  A listing that answered is known for the names a person reads, with the
  model the program takes when a start names none (`default`, nil where its
  driver named none).

  A status and a listing are each of the account they were asked under. `old`
  names those of before it may last have changed: `:account` until a status
  asked since has ended, answered or not, and `:listing` until a list asked
  since has. A list out at that moment is dropped and asked once more, as a
  status is, and one asked since that gave no list forgets the one of before.

  An install that failed is known with its time and the driver's sentence
  (`install`), until an install ends well or a status finds the program
  there. A discovery of a program whose install failed, or that a status
  found missing, is refused (`:not_installed`) and asks nothing.

  This module is the one writer of all three, in `Arca.Cache` by the
  athanor, the row and its epoch, for a day, the last report winning; a part
  of how a program stands is changed in one step (`Arca.Cache.update/3`), so
  two that learn at one instant each keep theirs. A
  restart of CYFR forgets them, and then nothing is known; so does a reset
  of the row's folder, at every epoch (`forget_known/3`). All three are
  the program's word and grant nothing. `known/3` reads them and asks no
  program.

  ## Its end

  It ends, telling the attendant `{Opus.Brain, ref, {:ended, reason}}`
  once, when it is told (`close/1`: `:closed` once the box has confirmed
  the close, `:unanswered` when it did not, and neither before it
  answered), when a later open replaces
  it (`:replaced`), when its session is forgotten (`forgotten/3` or a
  cleanup of its thread, `:forgotten`), on a line lost unread
  (`:dropped`), on a line that does
  not read or past a bound (`:unreadable`, `:too_large`), on a `hello` of
  an older wire version than this CYFR's (`:old_driver`) or a newer one
  (`:new_driver`), on its row's
  change (`:row_changed`, `Opus.Programs.end_mounts/3` or the box telling
  it to stand down), when the driver's process ends (`:exited`, or
  `{:exited, why}` when its last line, an `ending`, said why: one of
  `Opus.Brain.Wire.endings/0` as an atom, the driver's own finding), when
  memory ended the driver's process (`{:ended_by, cause}`, the service's
  `:cap`, `:machine` or `:either`, `Opus.Programs.Session`), when
  the service it ran on started again (`:restarted`: a read refused for a
  stale boot, or the box syncing the owner again under another boot; a
  sync under the same boot leaves the session going on under the new
  grant), when the service could
  not be read for a minute (`:unavailable`), and after a write whose
  answer did not come (`:interrupted`). Its attendant's exit
  ends it too, and so does an operator's close of its opening
  (`quiesce/1`), which tells the attendant nothing: it hears the holder's
  exit. However it ends, killed included, the box closes its process's
  lifetime (`Opus.Programs.box_open/4`), and on its way out it asks so
  itself.

  A holder of one command ends the same ways, on its caller's exit but
  for one that is the row's, and at the command's deadline, from when its caller asked: a minute, or
  for an update the driver's own bound on it, twelve minutes. Ending
  there ends the driver, and its updater's process group with it; what
  the updater had done by then stands. The
  deadline is the whole command's: the box's hold, the session's open
  (once more after a stale boot) and the write are each given what is
  left of it and no more, so the way out begins by then, whatever was
  out. A cleanup's two reads of the store come first, inside it: the pool
  gives each 15 seconds. The holder hears none of its ends while one of
  those calls is out, and then at once. On its way out it closes the
  lifetime it minted, whatever that one's open answered, releases the
  owner it asked to hold, whether or not that was answered, and only then
  answers its caller: `lost` when no answer of the
  driver's came. A close the box could not confirm stays owed, and the
  caller is answered all the same. The way out waits at most the box's
  close and release (`Opus.Programs.Box.close_timeout_ms/0`,
  `Opus.Programs.Box.release_timeout_ms/0`), and its caller that much and
  a margin past the deadline.

  ## Its lifetimes

  Each process of the driver is a lifetime of its own
  (`Opus.Programs.lifetime/2`) of the service's boot, minted before it is
  opened (once more, under a new grant, when that boot is over) and kept
  in memory alone: one admitted start opens several over a turn's
  recovery, and a restart of CYFR leaves nobody who could close one, so
  what it left is the box's reconcile's. A holder runs one process, and
  its handle is that process's lifetime, so a close of a holder that has
  died asks for that lifetime's place.
  """

  use GenServer, restart: :temporary

  import Opus.Attempt, only: [registry_key: 2]

  alias Opus.Brain.Wire
  alias Opus.Programs
  alias Opus.Programs.Session

  require Logger

  # How long a program at rest waits for its thread's next turn, and how long
  # one with something running goes on after its last word (moduledoc,
  # "Waiting").
  @wait_ms :timer.minutes(2)
  @running_ms :timer.hours(4)
  # The commands that are the row's, not their caller's (moduledoc).
  @rows ~w(models status update)
  @registry Opus.Brain.Registry
  @holders Opus.Brain.Holders
  @open_ms 60_000
  @answer_margin_ms 5_000
  @write_ms 30_000
  @recv_wait_ms 20_000
  @read_retries 60
  @read_retry_ms 1_000
  @hold_retry_ms 1_000
  # How long what is known of a program is kept (moduledoc).
  @known_ms :timer.hours(24)
  # A cleanup's, a discovery's or a status's deadline, from when its caller
  # asked: all of it, the hold, the open, the write and the wait for the
  # answer. How long its caller may wait is `ask_bound_ms/0`, and a driver's
  # own bound on a status (`Wire.status_wait_ms/0`) is inside it.
  @once_ms 60_000
  # An update's: the driver's bounds on the version read before it, the
  # updater and the version read after it (the wire's), so the driver's own
  # refusal at its bound comes before this one.
  @update_ms Wire.version_wait_ms() + Wire.update_wait_ms() + Wire.version_wait_ms()
  # The refusals of a session route that say the session is not on the
  # service any more.
  @gone [:unknown_session, :stale_boot, :epoch_ahead, :unknown_owner, :lapsed]
  # A driver's `ending`, by the atom its end names (`{:exited, why}`): the
  # wire's fixed list, so no line makes an atom.
  @endings Map.new(Wire.endings(), &{&1, String.to_atom(&1)})
  # The wire's words of a status and an update, by the atoms they are known
  # by.
  @accounts Map.new(Wire.accounts(), &{&1, String.to_atom(&1)})
  @programs Map.new(Wire.programs(), &{&1, String.to_atom(&1)})
  @offers Map.new(Wire.offers(), &{&1, String.to_atom(&1)})
  @changes Map.new(Wire.changes(), &{&1, String.to_atom(&1)})
  # What is known of a program no status of which is.
  @no_standing %{
    program: nil,
    version: nil,
    account: nil,
    plan: nil,
    connections: [],
    offers: nil,
    unanswered: nil,
    sign_in_finished: nil,
    # The holder's own: when its account may last have changed (`login`), when
    # that was as the last status that ended was asked (`asked`) and as the
    # last list was (`listed`), and whether something changed how it stands
    # since a status last answered.
    login: nil,
    asked: nil,
    listed: nil,
    moved: false
  }
  # What a send's failure says of its line: these may follow its writing.
  @uncertain [:backends_unavailable]

  @typedoc """
  The work a write is made for, as the attendant holds it: the turn's
  context (its athanor and person), the thread the session is kept for,
  the agent whose work it is, the turn, its origin as the row stores it
  and the fence its runner holds, the step that admitted the program's
  start, the program row and the epoch the start showed, the thread's
  session generation, and `admits?`, the attendant's own veto, which can
  only withdraw what the stored decision allows; with the brain its agent
  names, and whether the turn is of what the program began by itself, where it
  opens (`open/2`).
  """
  @type binding :: %{
          required(:ctx) => Sanctum.Context.t(),
          required(:thread_id) => String.t(),
          required(:agent) => String.t(),
          required(:turn_id) => String.t(),
          required(:origin) => String.t(),
          required(:fence) => non_neg_integer(),
          required(:step) => String.t(),
          required(:row_id) => String.t(),
          required(:epoch) => pos_integer(),
          required(:generation) => non_neg_integer(),
          required(:admits?) => (-> boolean()),
          optional(:brain) => String.t() | nil,
          optional(:own?) => boolean()
        }

  @typedoc "What a held session's messages carry and its close names (moduledoc, \"Its lifetimes\")."
  @type handle :: Programs.Box.lifetime()

  @typedoc "A held session: its holder and its handle."
  @type brain :: {pid(), handle()}

  @typedoc """
  What a program that waits goes on with (moduledoc, "Waiting"): what runs, by
  the driver's words, and the mark of what it began by itself, nil for nothing.
  """
  @type standing_on :: %{on: [String.t()], woke: reference() | nil}

  @typedoc """
  What a program lists: its models, each with the efforts it takes, its
  access choices, and the model it takes when a start names none, nil
  when its driver named none.
  """
  @type listing :: %{
          models: [%{id: String.t(), name: String.t(), efforts: [String.t()]}],
          access: [%{id: String.t(), name: String.t()}],
          default: String.t() | nil
        }

  @typedoc """
  How a program stands, as its last status answered it
  (`Opus.Brain.Wire.programs/0`, `accounts/0` and `offers/0`, as atoms): nil
  for what none has said, and `unanswered` while the last one did not answer.
  """
  @type standing :: %{
          program: :missing | :blocked | :outdated | :available | :unknown | nil,
          version: String.t() | nil,
          account: :signed_in | :key | :signed_out | :not_needed | :unknown | nil,
          plan: String.t() | nil,
          connections: [String.t()],
          offers: [:install | :update] | nil,
          unanswered: %{at: DateTime.t(), reason: String.t() | nil} | nil
        }

  @typedoc "What is known of a program (moduledoc, \"What is known of a program\")."
  @type known :: %{
          program: :missing | :blocked | :outdated | :available | :unknown | nil,
          version: String.t() | nil,
          account: :signed_in | :key | :signed_out | :not_needed | :unknown | nil,
          plan: String.t() | nil,
          connections: [String.t()],
          offers: [:install | :update] | nil,
          unanswered: %{at: DateTime.t(), reason: String.t() | nil} | nil,
          sign_in_finished: DateTime.t() | nil,
          asking: boolean(),
          unsaid: boolean(),
          shown: {String.t(), pos_integer()} | nil,
          old: [:account | :listing],
          listing: listing() | nil,
          installing: boolean(),
          install: %{at: DateTime.t(), reason: String.t()} | nil
        }

  @doc """
  The most milliseconds of a program's own silence a job runs before it
  ends (`instance`'s `program_silence_ms` platform setting).
  """
  @spec silence_ms(Prima.Instance.t()) :: pos_integer()
  def silence_ms(%Prima.Instance{} = instance) do
    case Arca.PlatformSettings.effective(instance, "program_silence_ms") do
      {:ok, value} when is_integer(value) and value > 0 -> value
    end
  end

  @doc "The most milliseconds of silence a program with something running goes on for."
  @spec running_ms() :: pos_integer()
  def running_ms, do: @running_ms

  @doc "The media types a post's file block may carry to a program, every kind's (`Opus.Brain.Wire`)."
  @spec media_types() :: [String.t()]
  def media_types, do: Wire.media_types() |> Map.values() |> List.flatten()

  @doc "The most bytes one line to a program's driver may hold, a command's whole line."
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: Wire.max_line_bytes()

  @doc """
  A program's own words as CYFR passes them on, in a refusal or a turn's
  error, to the person's page and the logs: another party's words
  (`Prima.Sanitizer.foreign/2`), held to the wire's detail bound
  (`Opus.Brain.Wire.max_detail_bytes/0`).
  """
  @spec detail(String.t()) :: String.t()
  def detail(text) when is_binary(text) do
    Prima.Sanitizer.foreign(text, Wire.max_detail_bytes())
  end

  @doc "Whether `name` is as long as the wire holds a tool's name to (`Opus.Brain.Wire`)."
  @spec tool_name?(term()) :: boolean()
  def tool_name?(name), do: Wire.tool_name?(name)

  @doc "The bytes `tools` take of their line (`Opus.Brain.Wire.tools_bytes/1`)."
  @spec tools_bytes([map()]) :: non_neg_integer()
  def tools_bytes(tools), do: Wire.tools_bytes(tools)

  @doc "The most bytes a line's tools may take, and the most tools it may name."
  @spec max_tools() :: %{bytes: pos_integer(), count: pos_integer()}
  def max_tools, do: %{bytes: Wire.max_tools_bytes(), count: Wire.max_list()}

  @doc "Whether the service programs run on was greeted, or `word` once it is (`Opus.Programs.greeting/1`)."
  @spec greeting(term()) :: :ok | {:later, pos_integer()}
  defdelegate greeting(word), to: Programs

  @doc """
  Open the session of `binding`'s thread on its program row, for the
  calling process, which becomes its attendant: a new process of the
  row's driver, once `binding` is read again and proves a running turn
  (moduledoc). A holder of the same thread, whichever agent's work it
  carried, is ended first (`:replaced`), by that holder, once it has read
  `binding` and found it proves; the new holder reads it again before it
  opens the driver's session and after. Answers the held session, whose
  first line is the driver's `hello`; `{:error, {:not_admitted, reason}}`
  for a binding that does not prove, or the refusal of the owner's hold or
  the session's open. A refusal for room is `{:error, {:no_room, held,
  names}}`: what holds the memory as the keeper gave it, and the names of
  the binding's person's own rows among its subjects, read under that
  person's scope (`Opus.Programs.held_names/2`); or `held` nil and no
  names for a refusal that carries none.

  `start` is the `start` command the attendant would write, or nil. A program
  of the thread that waits and was started with the same goes on:
  `{:went_on, brain, on}`, a session whose next command is the binding's
  `work`, with what it has running (moduledoc, "Waiting").

  A turn of what the program began by itself (`own?`) goes on with that one
  alone: `{:error, :gone}` where none waits, and `{:error, :changed}` where it
  may be used no more.
  """
  @spec open(binding(), Wire.message() | nil) ::
          {:ok, brain()} | {:went_on, brain(), [String.t()]} | {:error, term()}
  def open(binding, start \\ nil)

  def open(%{ctx: %Sanctum.Context{athanor_id: athanor_id, instance: instance}} = binding, start)
      when is_binary(athanor_id) do
    key = {athanor_id, binding.thread_id}

    with :ok <- replace(instance, key, binding, start) do
      case DynamicSupervisor.start_child(@holders, {__MODULE__, {instance, key, self()}}) do
        {:ok, pid} ->
          pid
          |> call({:open, self(), binding}, @open_ms + @answer_margin_ms)
          |> roomless(binding)

        {:error, {:already_started, _pid}} ->
          {:error, :busy}

        {:error, _reason} ->
          {:error, :unavailable}
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp roomless({:error, {:refused, {:capacity, held}, _boot}}, binding),
    do: {:error, {:no_room, held, Programs.held_names(Sanctum.Context.actor(binding.ctx), held)}}

  defp roomless({:error, {:refused, :capacity, _boot}}, _binding),
    do: {:error, {:no_room, nil, %{}}}

  defp roomless({:error, :capacity}, _binding), do: {:error, {:no_room, nil, %{}}}
  defp roomless(answer, _binding), do: answer

  @doc """
  Write `command` (a brain wire command: `start`, `work`, `post` or
  `answer`) under `binding`, read again from the store just before it is
  written (moduledoc). Answers `:ok` once the service took it, or
  `{:error, reason}` with nothing written: `:not_a_delivery` (a `models`,
  a `status`, a `forget` or an `update`, which no binding writes), `:busy` (before the `hello`, or
  while the last command's answer is outstanding), `:not_attached`,
  `:unreadable`, `:running` (a `start` while a harness runs),
  `:not_started`, `:not_this_work`, `:not_this_generation` (a `start`
  naming another generation than the binding's), `{:not_admitted,
  reason}`, `:ended` (the service held no such session), `:not_written`
  (the service refused it) or `:unavailable` (the holder ended before it
  took the write); or `{:error, :uncertain}`, a write that may have
  reached the driver, its answer lost among them: the holder's reply that
  did not come, the holder's death while it wrote and a service that
  answers the session ended, which can follow the writing; or
  `{:error, {:ended_by, cause}}`, a write the service answered with the
  session ended for memory (`:cap`, `:machine` or `:either`), which may
  have reached the driver too.
  """
  @spec write(brain(), binding(), Wire.message()) :: :ok | {:error, term()}
  def write({pid, ref}, binding, %{} = command) when is_map(ref) do
    GenServer.call(pid, {:write, ref, binding, command}, @write_ms + @answer_margin_ms)
  catch
    # Only a holder that had ended before it took the write surely wrote
    # nothing: one that takes a write answers it before it stops.
    :exit, {gone, _call} when gone in [:noproc, :normal] -> {:error, :unavailable}
    :exit, _timeout_or_death -> {:error, :uncertain}
  end

  @doc """
  The attendant committed the effects of the session's lines through
  `seq` of the driver process `boot`: the next lines are read past it. A
  `boot` that is not the running driver's says nothing.
  """
  @spec read_on(brain(), String.t(), non_neg_integer()) :: :ok
  def read_on({pid, ref}, boot, seq) when is_binary(boot) and is_integer(seq) and seq >= 0,
    do: GenServer.cast(pid, {:read_on, ref, self(), boot, seq})

  @doc """
  End the session: its driver's process is closed, then the attendant is
  told `:closed` or `:unanswered` as this answers. `:ok` means that the
  place is back; `{:error, :unanswered}` that the service has not said
  so, the box then owing the close. A holder that ended before it was
  asked is answered for the lifetime its handle is (moduledoc, "Its
  lifetimes").
  """
  @spec close(brain()) :: :ok | {:error, :unanswered}
  def close({pid, ref}) when is_map(ref) do
    GenServer.call(pid, {:close, ref}, Programs.Box.close_timeout_ms() + @answer_margin_ms)
  catch
    :exit, {:timeout, _} -> {:error, :unanswered}
    :exit, _ended -> Programs.box_close(ref)
  end

  @doc """
  The attendant's turn is over and nothing is owed either way: the session is
  let go of to `keeper`, the thread's runner, and its program waits for the
  thread's next turn (moduledoc, "Waiting"). `{:error, :not_idle}` for a
  session whose program did not say that its turn is over, that is not to be
  kept, or that has no keeper, and another error for one whose service did not
  answer: each is the attendant's to close still.
  """
  @spec rest(brain(), pid() | nil) :: :ok | {:error, term()}
  def rest({pid, ref}, keeper) when is_map(ref),
    do: call(pid, {:rest, ref, keeper}, @write_ms + @answer_margin_ms)

  @doc """
  The thread's program that waits under the calling process, its keeper, and
  what it goes on with now; `:none` where none does.
  """
  @spec standing(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, brain(), standing_on()} | :none | {:error, :unavailable}
  def standing(%Prima.Instance{} = instance, athanor_id, thread_id) do
    case whereis(instance, athanor_id, thread_id) do
      nil -> :none
      pid -> GenServer.call(pid, :standing, @answer_margin_ms)
    end
  catch
    :exit, {:timeout, _} -> {:error, :unavailable}
    :exit, _ended -> :none
  end

  @doc """
  End every program of the row `owner` holds that is at rest (moduledoc,
  "Waiting"): at once, without waiting for it. One at work, for its turn or in
  the background, goes on and is not kept after it.
  """
  @spec end_waiting(owner()) :: :ok
  def end_waiting(owner), do: Enum.each(of_row(owner, :_), &GenServer.cast(&1, :end_waiting))

  # The threads' holders on the row `owner` holds, of those that are `at`:
  # `:work` or `:rest`.
  defp of_row(%{instance: %{id: id}, athanor_id: athanor_id, server_id: row_id}, at),
    do:
      Registry.select(@registry, [
        {{{:row, id, athanor_id, row_id, :"$1"}, :_, at}, [], [:"$1"]}
      ])

  @doc """
  At an operator's close of the opening `instance` (`Opus.Programs`'s
  `quiesce/1`), stop every brain holder of that opening
  side by side (`Opus.Programs.stop_holders/2`): each closes its driver's
  process and releases its owner as it ends, so its ticket goes back, and
  its attendant hears it gone. The thread's native session stays, and its
  next start after the opening resumes it. Another opening's of the CYFR,
  and another CYFR's, run on.
  """
  @spec quiesce(Prima.Instance.t()) :: :ok
  def quiesce(%Prima.Instance{id: id} = instance) do
    @registry
    |> Registry.select([{{{id, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.flat_map(fn {pid, held} ->
      if Prima.Instance.same?(held, instance), do: [pid], else: []
    end)
    |> Programs.stop_holders()
  end

  @doc """
  The held session of `instance`'s thread, if one runs: a holder of
  another opening of the same CYFR is none, and another CYFR's of the
  same athanor and thread is under another key.
  """
  @spec whereis(Prima.Instance.t(), String.t(), String.t()) :: pid() | nil
  def whereis(%Prima.Instance{} = instance, athanor_id, thread_id) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, registry_key(instance, {athanor_id, thread_id})) do
        [{pid, %Prima.Instance{} = registered}] ->
          # A registry names a holder for a moment after its end.
          if Prima.Instance.same?(registered, instance) and Process.alive?(pid), do: pid

        _none_or_another ->
          nil
      end
    end
  end

  @doc """
  Close at once the holders of sessions a forgetting transaction of
  `instance`'s owed their removal (`t:Arca.ThreadStorage.forgotten/0`):
  each holder of the thread whose session generation is that one or older
  ends, its attendant told `:forgotten`, and one of a later generation
  runs on. Then the consumer is told the athanor owes removals
  (`Opus.Brain.Cleanup.wake/2`). Called after the transaction commits.
  """
  @spec forgotten(Prima.Instance.t(), String.t(), [Arca.ThreadStorage.forgotten()]) :: :ok
  def forgotten(%Prima.Instance{} = instance, athanor_id, forgotten)
      when is_binary(athanor_id) and is_list(forgotten) do
    Enum.each(forgotten, fn %{thread_id: thread_id, generation: generation} ->
      case whereis(instance, athanor_id, thread_id) do
        nil ->
          :ok

        pid ->
          call(
            pid,
            {:forgotten, generation, nil},
            Programs.Box.close_timeout_ms() + @answer_margin_ms
          )
      end
    end)

    if forgotten != [], do: Opus.Brain.Cleanup.wake(instance, athanor_id)
    :ok
  end

  @doc """
  Remove from its row's folder the native session one `brain_forget`
  record of `instance` names, for the `brain_cleanup` consumer
  (moduledoc, "Paths no turn admits"). Answers `:forgot` once the
  driver answered `forgot` for the record's id and session;
  `{:left, why, reason}` where the removal is over and is not to be asked
  again, `why` one of `Opus.Brain.Wire.refusals/0`: the program has no
  documented one, its own passed over the session, or it may have been done
  and was not confirmed; and otherwise
  what stands in the way:
  `{:error, :not_owed}` (no such record is owed to the consumer),
  `{:error, :successor}` (the thread holds that session again),
  `{:error, :row_gone}`, `{:error, :not_a_brain_row}`,
  `{:error, :no_driver}` (the row's command names no driver),
  `{:error, :disabled}`, `{:error, :busy}` (a successor's holder, or
  another cleanup, runs under the key), `{:error, {:refused, reason}}`
  (the driver refused it), or the refusal of the owner's hold, the
  session's open or the line's write, and `{:error, :lost}` for an answer
  that did not come.
  """
  @spec forget(Prima.Instance.t(), Prima.OutboxRecord.t()) ::
          :forgot | {:left, String.t(), String.t()} | {:error, term()}
  def forget(
        %Prima.Instance{} = instance,
        %Prima.OutboxRecord{kind: "brain_forget", athanor_id: athanor_id} = record
      )
      when is_binary(athanor_id) and athanor_id != "" do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    with {:ok, owed} <- owed(actor, record),
         {:ok, row} <- forget_row(actor, owed["row_id"]),
         key = {athanor_id, owed["thread_id"]},
         :ok <- retire(instance, key, owed["generation"], owed["row_id"]),
         {:ok, pid} <- holder(instance, key) do
      id = forget_id(record)
      session = owed["session"]

      case ask_once(pid, &{:forget, owner(instance, athanor_id, row), record, &1}) do
        {:ok, %{"t" => "forgot", "id" => ^id, "session" => ^session}} ->
          :forgot

        {:ok, %{"t" => "refused", "why" => why, "reason" => reason}} ->
          {:left, why, detail(reason)}

        {:ok, %{"t" => "refused", "reason" => reason}} ->
          {:error, {:refused, detail(reason)}}

        {:ok, _another_answer} ->
          {:error, :unreadable}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  What is known of the program of the row `row_id` at `epoch` in the
  context's athanor (moduledoc, "What is known of a program"), and whether
  its status is being asked (`asking`), or it is being installed now: an
  update is out and no version is known. `unsaid` is whether a page that
  shows it is to ask: no status has answered since
  something changed how it stands, or the last did not answer, and nothing
  that would is out. It asks nothing: nil where nothing is known.
  """
  @spec known(Sanctum.Context.t(), String.t(), pos_integer()) :: known()
  def known(%Sanctum.Context{} = ctx, row_id, epoch) do
    actor = Sanctum.Context.actor(ctx)
    out? = &is_pid(whereis(ctx.instance, ctx.athanor_id, &1))
    standing = Map.merge(@no_standing, recalled(actor, row_id, epoch, :standing) || %{})
    listing = recalled(actor, row_id, epoch, :listing)
    {asking, updating} = {out?.(asking(row_id, epoch)), out?.(updating(row_id, epoch))}
    install = recalled(actor, row_id, epoch, :install)
    unsaid = standing.offers == nil or standing.moved or standing.unanswered != nil

    old = [
      account: standing.asked != standing.login,
      listing: standing.listed != standing.login
    ]

    standing
    |> Map.drop([:login, :asked, :listed, :moved])
    |> Map.merge(%{
      asking: asking,
      unsaid: unsaid and install == nil and not asking and not updating,
      shown: {row_id, epoch},
      old: for({what, true} <- old, do: what),
      listing: listing && Map.delete(listing, :login),
      installing: standing.version == nil and updating,
      install: install
    })
  end

  @doc "What is known of a program of which nothing is (`known/3`)."
  @spec nothing_known() :: known()
  def nothing_known,
    do:
      @no_standing
      |> Map.drop([:login, :asked, :listed, :moved])
      |> Map.merge(%{
        asking: false,
        unsaid: true,
        shown: nil,
        old: [],
        listing: nil,
        installing: false,
        install: nil
      })

  @doc """
  Forget what is known of the program of the row `row_id` in `instance`'s
  athanor `athanor_id`, how it stands and its listing, at every epoch
  (moduledoc, "What is known of a program"): the row's folder was reset, and
  they went with it (`Opus.Programs.home/4`).
  """
  @spec forget_known(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def forget_known(%Prima.Instance{} = instance, athanor_id, row_id) do
    instance
    |> Prima.Actor.in_athanor(athanor_id)
    |> Arca.Cache.Keys.match_brain_known(row_id)
    |> Arca.Cache.delete_match()
  end

  @typedoc "The row a program's holder holds, at the epoch it was started under."
  @type owner :: %{
          required(:instance) => Prima.Instance.t(),
          required(:athanor_id) => String.t(),
          required(:server_id) => String.t(),
          required(:epoch) => pos_integer(),
          optional(atom()) => term()
        }

  @doc """
  Forget whether the program of the row `owner` holds is signed in, at the
  owner's epoch: the person left a terminal of it, its sign-in's or its own,
  or that one ended (`Opus.Programs.Terminal`), and may have changed it
  there. A program of the row started before is not kept for another turn
  (`end_waiting/1`). Its status is known as not answered from then until one
  asked since answers (moduledoc, "What is known of a program"): a program that cannot
  be asked after it is never read as it stood before. `finished` is when that
  terminal's own sign-in ended well, nil where it did not or was none.
  """
  @spec forget_account(owner(), DateTime.t() | nil) :: :ok
  def forget_account(owner, finished \\ nil) do
    # A status that read the account before is not kept (`keep_status/3`).
    forgotten = %{
      account: nil,
      plan: nil,
      connections: [],
      unanswered: %{at: DateTime.utc_now(), reason: nil},
      login: make_ref()
    }

    stands(
      owner,
      if(finished, do: Map.put(forgotten, :sign_in_finished, finished), else: forgotten)
    )

    end_waiting(owner)
  end

  @doc """
  Forget when the own sign-in of the program of the row `owner` holds last
  ended well: another began, or the program said it needs one (moduledoc,
  "What is known of a program").
  """
  @spec forget_finished(owner()) :: :ok
  def forget_finished(owner) do
    if known_of(owner, :standing)[:sign_in_finished] do
      stands(owner, %{sign_in_finished: nil})
      changed(owner)
    end

    :ok
  end

  @doc """
  The models and access choices the driver of the brain's row
  `row_id` lists, for a person at a screen (moduledoc, "Paths no turn
  admits"): `{:ok, %{models: [%{id, name, efforts}], access:
  [%{id, name}], default: default}}`, each model with the efforts it takes
  and each access choice named in the driver's words, `default` the model
  the program takes when a start names none, nil when the driver named none.
  It says nothing of the account (`status/3`).
  `{:error, {:signed_out, text}}` when the program itself answered that it
  needs a sign-in to list them, `text` the refusal's sentence;
  `{:error, :not_interactive}` for any other caller, a turn's among them;
  `:not_standing` or `:unavailable` as `Opus.Programs.caller/1` answers;
  `{:error, :row_not_found}`, `:not_a_brain_row`, `:no_driver` or
  `:disabled` for the row; `{:error, :installing}` while it is being
  installed and `{:error, :not_installed}` while it is known not to be
  there, each asking nothing; `{:error, {:refused, reason}}` when the driver
  did not list them; or the refusal of the owner's hold, the session's
  open or the line's write, and `{:error, :lost}` for an answer that did
  not come.

  A row is asked for its list once at a time, and the question ends
  within `ask_bound_ms/0`, whoever still waits for it (moduledoc, "Paths no
  turn admits").
  """
  @spec models(Sanctum.Context.t(), String.t()) ::
          {:ok, listing()} | {:error, {:signed_out, String.t()}} | {:error, term()}
  def models(%Sanctum.Context{athanor_id: athanor_id} = ctx, row_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(row_id) do
    instance = ctx.instance
    id = command_id("mdl_")

    with :ok <- interactive(ctx),
         {:ok, row} <-
           read(
             Arca.ProgramStorage.get_by_id(Sanctum.Context.actor(ctx), row_id),
             :row_not_found
           ),
         :ok <- brain_row(row),
         :ok <- not_installing(instance, athanor_id, row),
         :ok <- installed(instance, athanor_id, row),
         {:ok, pid} <- shared_holder(instance, {athanor_id, listing(row)}) do
      command = %{"t" => "models", "id" => id}
      ask = fn -> ask_once(pid, &{:once, owner(instance, athanor_id, row), command, &1}) end

      # The answer's id is the holder's own command's (`answer/2`), which
      # another caller may have asked.
      case gone_after(pid, ask) do
        {:ok, %{"t" => "models"} = answer} ->
          {:ok, listed(answer)}

        {:ok, %{"t" => "refused", "reason" => text, "account" => "signed_out"}} ->
          {:error, {:signed_out, detail(text)}}

        {:ok, %{"t" => "refused", "reason" => reason}} ->
          {:error, {:refused, detail(reason)}}

        {:ok, _another_answer} ->
          {:error, :unreadable}

        {:error, reason} ->
          {:error, reason}
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  How the program of the brain's row `row_id`, as it stood at `epoch`,
  stands (`t:standing/0`), asked of it now by its own documented ways, for a
  person at a screen (moduledoc, "Paths no turn admits"). It sends no
  message, so it spends nothing. `account` is nil where the program is not
  available, or did not say (`unanswered`).
  `{:error, {:refused, reason}}` when its driver did not answer it,
  `reason` its words; `{:error, :installing}` while it is being installed;
  the rest as `update/3`. It ends within `ask_bound_ms/0`, and how it
  ended is known of the program (moduledoc, "What is known of a program").
  A row has one status at a time: one asked while another runs is given that
  one's answer.
  """
  @spec status(Sanctum.Context.t(), String.t(), pos_integer()) ::
          {:ok, standing()} | {:error, term()}
  def status(%Sanctum.Context{athanor_id: athanor_id} = ctx, row_id, epoch)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(row_id) and
             is_integer(epoch) do
    with :ok <- interactive(ctx),
         {:ok, row} <- brain_row_at(ctx, row_id, epoch),
         :ok <- not_installing(ctx.instance, athanor_id, row) do
      command = %{"t" => "status", "id" => command_id("sts_")}

      case asked(ctx.instance, athanor_id, row, command) do
        {:ok, %{"t" => "status"} = answer} -> {:ok, standing(answer)}
        {:ok, %{"t" => "refused", "reason" => reason}} -> {:error, {:refused, detail(reason)}}
        {:ok, _another_answer} -> {:error, :unreadable}
        {:error, reason} -> {:error, reason}
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # The answer of the row's status holder, this one's or the one out. One
  # that had its answer and was on its way out took no more callers, so its
  # end is waited for and the row's next one asked.
  defp asked(instance, athanor_id, row, command, again? \\ true) do
    with {:ok, pid} <- shared_holder(instance, {athanor_id, asking(row.id, row.epoch)}) do
      until = System.monotonic_time(:millisecond) + @once_ms
      once = {:once, owner(instance, athanor_id, row), command, until}

      gone_after(pid, fn ->
        try do
          GenServer.call(pid, once, bound(@once_ms))
        catch
          :exit, {left, _call} when again? and left in [:normal, :noproc] -> :left
          :exit, _ -> {:error, :unavailable}
        end
      end)
      |> case do
        :left -> asked(instance, athanor_id, row, command, false)
        answer -> answer
      end
    end
  end

  # What a `status` names, as it is known. An available program that names no
  # account did not say it.
  defp standing(%{"program" => program} = answer) do
    unsaid? = program == "available" and not is_map_key(answer, "account")

    %{
      program: Map.fetch!(@programs, program),
      version: Wire.program_version(answer["version"]),
      account: @accounts[answer["account"]],
      plan: answer["plan"],
      connections: answer["connections"] || [],
      offers: Enum.map(answer["offers"], &Map.fetch!(@offers, &1)),
      unanswered: if(unsaid?, do: %{at: DateTime.utc_now(), reason: nil})
    }
  end

  @doc """
  Whether `row`, a program row, is a row a brain runs in, enabled or not:
  one whose `talk` is `brain`, with a kept folder, whose command starts
  with a driver CYFR ships. Only such a row is discovered,
  updated or started as a brain.
  """
  @spec brain_row?(map()) :: boolean()
  def brain_row?(row), do: brain_kind(row) == :ok

  @doc """
  Update the program of the brain's row `row_id`, as it stood at `epoch`,
  with its own updater, or install it with its vendor's installer when it
  is missing, for a person at a screen (moduledoc, "Paths no turn
  admits"): `{:ok, %{change: change, before: before, after: after}}`, what
  it did (`Opus.Brain.Wire.changes/0`, as an atom) and the versions the
  driver read before and after it: the same twice when `:unchanged`, no
  `before` when `:installed`, and no `after` when `:unknown`, an updater
  that ended well and left no version to read; `{:error, {:refused,
  reason}}` when the driver did not update or install it, `reason` its own
  sentence; `{:error, :not_interactive}` for any other caller;
  `:not_standing` or `:unavailable` as `Opus.Programs.caller/1` answers;
  `{:error, :row_not_found}`, `:row_changed` (the row is at another
  epoch), `:not_a_brain_row`, `:no_driver` or `:disabled` for the row; or
  the refusal of the owner's hold, the session's open or the line's
  write, and `{:error, :lost}` for an answer that did not come by the
  deadline, the driver's own bound on the updater with the way out and a
  margin. One asked while another of the row runs is given that one's
  answer.
  """
  @spec update(Sanctum.Context.t(), String.t(), pos_integer()) ::
          {:ok, %{change: atom(), before: String.t() | nil, after: String.t() | nil}}
          | {:error, term()}
  def update(%Sanctum.Context{athanor_id: athanor_id, instance: instance} = ctx, row_id, epoch)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(row_id) and
             is_integer(epoch) do
    id = command_id("upd_")

    with :ok <- interactive(ctx),
         {:ok, row} <- brain_row_at(ctx, row_id, epoch),
         {:ok, pid} <- shared_holder(instance, {athanor_id, updating(row_id, epoch)}) do
      command = %{"t" => "update", "id" => id}
      owner = owner(instance, athanor_id, row)
      once = &{:once, owner, command, &1}

      case gone_after(pid, fn -> ask_once(pid, once, @update_ms) end) do
        {:ok, %{"t" => "updated", "change" => change} = updated} ->
          {:ok,
           %{
             change: Map.fetch!(@changes, change),
             before: Wire.program_version(updated["before"]),
             after: Wire.program_version(updated["after"])
           }}

        {:ok, %{"t" => "refused", "reason" => reason}} ->
          {:error, {:refused, detail(reason)}}

        {:ok, _another_answer} ->
          {:error, :unreadable}

        {:error, reason} ->
          {:error, reason}
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  The most a status or a discovery takes, from its ask to its answer: its
  deadline, the holder's way out and a margin.
  """
  @spec ask_bound_ms() :: pos_integer()
  def ask_bound_ms, do: bound(@once_ms)

  @doc """
  Watch what is out of the row `row_id` at `epoch`, its status
  (`status/3`) and its update (`update/3`), whoever asked: for each that is,
  its holder with a monitor of the calling process, whose `:DOWN` comes once it is over
  and how it ended is known (`known/3`). It starts none.
  """
  @spec watch(Sanctum.Context.t(), String.t(), pos_integer()) :: %{
          optional(:status | :update) => {pid(), reference()}
        }
  def watch(%Sanctum.Context{} = ctx, row_id, epoch) do
    for {what, key} <- [status: asking(row_id, epoch), update: updating(row_id, epoch)],
        pid = whereis(ctx.instance, ctx.athanor_id, key),
        into: %{},
        do: {what, {pid, Process.monitor(pid)}}
  end

  # A row's status holder, one per row at its epoch, keyed apart from every
  # thread.
  defp asking(row_id, epoch), do: "status:#{row_id}:#{epoch}"

  # A row's update holder, one per row at its epoch.
  defp updating(row_id, epoch), do: "update:#{row_id}:#{epoch}"

  # A program being installed or updated is asked nothing: its folder is the
  # updater's until it ends (moduledoc).
  defp not_installing(instance, athanor_id, %{id: row_id, epoch: epoch}) do
    if whereis(instance, athanor_id, updating(row_id, epoch)),
      do: {:error, :installing},
      else: :ok
  end

  # A program known not to be in its folder is asked for no list
  # (moduledoc); a status asks whether it still is not.
  defp installed(instance, athanor_id, %{id: row_id, epoch: epoch}) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    if recalled(actor, row_id, epoch, :install) != nil or
         match?(%{program: :missing}, recalled(actor, row_id, epoch, :standing)),
       do: {:error, :not_installed},
       else: :ok
  end

  # A row's listing holder, one per row at its epoch.
  defp listing(row), do: "models:#{row.id}:#{row.epoch}"

  # The list a `models` answer names.
  defp listed(%{"models" => models, "access" => access} = answer) do
    %{
      models: Enum.map(models, &%{id: &1["id"], name: &1["name"], efforts: &1["efforts"]}),
      access: Enum.map(access, &%{id: &1["id"], name: &1["name"]}),
      default: answer["default"]
    }
  end

  # `ask`'s answer of the holder `pid`, given once the holder is gone: it
  # answers on its way out, so its key is free for the row's next ask
  # when its caller reads the answer.
  defp gone_after(pid, ask) do
    monitor = Process.monitor(pid)
    answer = ask.()

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> answer
    after
      way_out() + @answer_margin_ms ->
        Process.demonitor(monitor, [:flush])
        answer
    end
  end

  defp command_id(prefix),
    do: prefix <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # The brain's row, enabled, as it stands at `epoch`, read for the person
  # at the screen.
  defp brain_row_at(ctx, row_id, epoch) do
    with {:ok, row} <-
           read(
             Arca.ProgramStorage.get_by_id(Sanctum.Context.actor(ctx), row_id),
             :row_not_found
           ),
         :ok <- if(row.epoch == epoch, do: :ok, else: {:error, :row_changed}),
         :ok <- brain_row(row),
         do: {:ok, row}
  end

  # The holder's way out: its process's close and the owner's release.
  defp way_out, do: Programs.Box.close_timeout_ms() + Programs.Box.release_timeout_ms()

  # A holder of the key is ended, and gone, before a new one starts. It
  # ends only once it has read `binding` itself and found it proves, so
  # the check and the ending are one step of that holder's: a request it
  # refuses leaves it running. A holder that ended while asked is gone
  # all the same.
  defp replace(instance, {athanor_id, thread_id}, binding, start) do
    case whereis(instance, athanor_id, thread_id) do
      nil ->
        if own?(binding), do: {:error, :gone}, else: :ok

      pid ->
        monitor = Process.monitor(pid)
        wait = Programs.Box.close_timeout_ms() + @answer_margin_ms

        case call(pid, {:replace, self(), binding, start && opening(start)}, wait) do
          {:error, {:not_admitted, _reason}} = refused ->
            Process.demonitor(monitor, [:flush])
            refused

          {:went_on, _brain, _on} = went_on ->
            Process.demonitor(monitor, [:flush])
            went_on

          ended ->
            why = if ended == :changed, do: :changed, else: :gone

            receive do
              {:DOWN, ^monitor, :process, ^pid, _reason} ->
                if own?(binding), do: {:error, why}, else: :ok
            after
              wait -> {:error, :busy}
            end
        end
    end
  end

  defp own?(binding), do: binding[:own?] == true

  # What a program was started with, by its `start`, but for what names the
  # session it goes on with.
  defp opening(start),
    do: %{
      config: start["config"],
      system: Prima.Digest.sha256_hex(start["system"] || ""),
      tools: Enum.map(start["tools"] || [], &:erlang.phash2/1)
    }

  # The one command asked of its holder: its deadline goes with it, and
  # the wait is that deadline, the way out's own bound (`disconnect/1`)
  # and a margin, since the holder answers on its way out.
  defp ask_once(pid, message, deadline_ms \\ @once_ms) do
    until = System.monotonic_time(:millisecond) + deadline_ms
    call(pid, message.(until), bound(deadline_ms))
  end

  defp bound(deadline_ms), do: deadline_ms + way_out() + @answer_margin_ms

  defp call(pid, message, timeout) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :unavailable}
    :exit, _ -> {:error, :unavailable}
  end

  # ===========================================================================
  # Cleanup and discovery
  # ===========================================================================

  # The record as the store holds it, still owed to the consumer: what it
  # names is read there, never from the caller's copy.
  defp owed(actor, record) do
    source = Prima.OutboxRecord.source(record)

    case Arca.Outbox.pending(actor, Opus.Brain.Cleanup.consumer(), "brain_forget") do
      {:ok, pending} ->
        case Enum.find(pending, &(Prima.OutboxRecord.source(&1) == source)) do
          %Prima.OutboxRecord{snapshot: %{} = owed} -> snapshot(owed)
          nil -> {:error, :not_owed}
        end

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp snapshot(
         %{
           "thread_id" => thread_id,
           "row_id" => row_id,
           "session" => session,
           "generation" => generation
         } = owed
       )
       when is_binary(thread_id) and is_binary(row_id) and is_binary(session) and
              is_integer(generation),
       do: {:ok, owed}

  defp snapshot(_unreadable), do: {:error, :not_owed}

  # A thread that holds the record's session again holds a successor's:
  # it is never removed.
  defp no_successor(actor, %{"thread_id" => thread_id, "session" => session}) do
    case Arca.ThreadStorage.get(actor, thread_id) do
      {:ok, %{brain_session: ^session}} -> {:error, :successor}
      {:ok, _another_or_none} -> :ok
      {:error, :not_found} -> :ok
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp forget_row(actor, row_id) do
    case Arca.ProgramStorage.get_by_id(actor, row_id) do
      {:ok, row} -> with :ok <- brain_row(row), do: {:ok, row}
      {:error, :not_found} -> {:error, :row_gone}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # A brain's row, enabled.
  defp brain_row(row) do
    with :ok <- brain_kind(row), do: if(row.enabled == true, do: :ok, else: {:error, :disabled})
  end

  # A row a brain runs in: talked to as a brain, with a kept folder, whose
  # command starts with a driver. A row whose command is the bare harness
  # runs no driver, so nothing would answer the wire.
  defp brain_kind(row) do
    cond do
      Map.get(row, :talk) != "brain" or row.home != "kept" ->
        {:error, :not_a_brain_row}

      Arca.ProgramStorage.driver(row) == nil ->
        {:error, :no_driver}

      true ->
        :ok
    end
  end

  # A person at a screen of the context's athanor; anything else, a
  # turn's call among them, is no caller here.
  defp interactive(ctx) do
    case Programs.caller(ctx) do
      {:ok, {athanor_id, _user_id}} when athanor_id == ctx.athanor_id -> :ok
      {:ok, _stranger_or_another} -> {:error, :not_interactive}
      {:error, reason} -> {:error, reason}
    end
  end

  # The row's owner as the box holds it, of the CYFR whose row it is.
  defp owner(instance, athanor_id, row),
    do: %{instance: instance, athanor_id: athanor_id, server_id: row.id, epoch: row.epoch}

  # The id the record's `forget` names: derived from the record's source,
  # so every try of one record names the same.
  defp forget_id(record) do
    %{source_id: source_id, source_revision: revision} = Prima.OutboxRecord.source(record)

    digest =
      Prima.Digest.sha256_hex(IO.iodata_to_binary([record.athanor_id, 0, source_id, 0, revision]))

    "obx_" <> binary_part(digest, 0, 40)
  end

  # A holder of the record's thread on the record's row whose
  # session is the record's generation or older is ended, and gone, before
  # the cleanup's own process starts there; one of a later generation is a
  # successor's, and one on another row holds no session of that row's
  # folder (an attendant starting over there after its brain found the
  # session gone), and the cleanup waits for either.
  defp retire(instance, {athanor_id, thread_id}, generation, row_id) do
    case whereis(instance, athanor_id, thread_id) do
      nil ->
        :ok

      pid ->
        monitor = Process.monitor(pid)
        wait = Programs.Box.close_timeout_ms() + @answer_margin_ms

        case call(pid, {:forgotten, generation, row_id}, wait) do
          {:error, :successor} ->
            Process.demonitor(monitor, [:flush])
            {:error, :busy}

          _ended_or_gone ->
            receive do
              {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
            after
              wait -> {:error, :busy}
            end
        end
    end
  end

  defp holder(instance, key) do
    case DynamicSupervisor.start_child(@holders, {__MODULE__, {instance, key, self()}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, _pid}} -> {:error, :busy}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  # The key's holder, or the one already out for it, whose answer is every
  # caller's.
  defp shared_holder(instance, key) do
    case DynamicSupervisor.start_child(@holders, {__MODULE__, {instance, key, self()}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  # The driver's first line is its hello (`apply_event/3`): the command is
  # written then, once, and the line after it is the answer. Anything else
  # of the driver's ends it unanswered.
  defp exchanged(%{once: %{command: command}} = state, seq, %{"t" => "hello"}) do
    with {:ok, line} <- encode(command),
         :ok <- send_once(state, line) do
      send(state.reader, {:go, seq})
      {:noreply, %{state | after: seq}}
    else
      {:error, reason} -> {:stop, :normal, answering(state, {:error, reason})}
    end
  end

  # A one command's driver that ends says why first: its end answers it.
  defp exchanged(state, seq, %{"t" => "ending"}) do
    send(state.reader, {:go, seq})
    {:noreply, %{state | after: seq}}
  end

  # A status is kept as it answers, unless the account may have changed since
  # it was asked (`forget_account/1`): that answer may be of before it, so it
  # is dropped and the program asked once more (moduledoc). So is a list.
  defp exchanged(
         %{once: %{command: %{"t" => "status", "id" => id}, login: login} = once} = state,
         _seq,
         %{"t" => "status", "id" => id} = event
       ) do
    if keep_status(state.owner, event, login),
      do: {:stop, :normal, answering(%{state | once: %{once | kept: true}}, {:ok, event})},
      else: asked_again(state)
  end

  defp exchanged(%{once: %{command: %{"t" => "models"} = command} = once} = state, seq, event) do
    if login(state.owner) == once.login or match?({:error, _}, answer(event, command)),
      do: learnt(state, seq, event),
      else: asked_again(state)
  end

  defp exchanged(state, seq, event), do: learnt(state, seq, event)

  defp learnt(%{once: %{command: command}} = state, _seq, event) do
    result = answer(event, command)
    with {:ok, answered} <- result, do: learn(state.owner, answered)
    {:stop, :normal, answering(state, result)}
  end

  # The driver's process that answered is closed before the next opens.
  defp asked_again(%{once: once} = state) do
    Process.exit(state.reader, :kill)
    _ = Programs.box_close(state.lifetime)
    command = Map.update!(once.command, "id", &command_id(binary_part(&1, 0, 4)))
    once = %{once | command: command, login: login(state.owner)}
    state = %{state | reader: nil, session: nil, boot: nil, after: 0, applied: 0, once: once}

    case fresh(state) do
      {:ok, opened} -> {:noreply, read_from(opened, 0)}
      {:error, reason, left} -> {:stop, :normal, answering(left, {:error, reason})}
    end
  end

  defp answering(state, answer), do: %{state | once: %{state.once | answer: answer}}

  defp answer(%{"t" => t, "id" => id} = event, %{"id" => id})
       when t in ~w(forgot models status updated refused),
       do: {:ok, event}

  defp answer(_event, _command), do: {:error, :unreadable}

  defp send_once(state, line) do
    %{grant: grant, session: session} = state

    case cut(state, fn -> Session.send(grant, session, [line], @write_ms) end) do
      {:ok, :running} -> :ok
      {:ok, :ended} -> {:error, :lost}
      {:ok, {:ended_by, _cause}} -> {:error, :lost}
      {:error, :deadline} -> {:error, :lost}
      {:error, {:refused, code, _boot}} when code in @gone -> {:error, :lost}
      {:error, reason} -> if uncertain?(reason), do: {:error, :lost}, else: {:error, :not_written}
    end
  end

  # ===========================================================================
  # What is known
  # ===========================================================================

  # What an event says of how the program stands beside a status's whole
  # answer (moduledoc): that its account is not as a status last said, how a
  # refused command found it, and the version a start named. Any other
  # changes nothing.
  defp learn(owner, event) do
    contradicts(owner, event)

    case event do
      %{"t" => "refused", "program" => program} ->
        stands(owner, found(program, event["version"]))

      %{"t" => "started", "version" => version} ->
        if version = Wire.program_version(version),
          do: stands(owner, %{program: :available, version: version})

      _neither ->
        :ok
    end

    :ok
  end

  # A start or a turn that ran of a program said signed out: that stands no
  # more, and each page asks. One request's own need of a sign-in is that
  # request's alone (moduledoc), but for a sign-in that ended well before it.
  defp contradicts(owner, %{"account" => "signed_out"}), do: forget_finished(owner)
  defp contradicts(owner, %{"t" => "started"}), do: signed_out_no_more(owner)

  defp contradicts(owner, %{"t" => "idle", "stop" => "end_turn"}),
    do: signed_out_no_more(owner)

  defp contradicts(_owner, _event), do: :ok

  defp signed_out_no_more(owner) do
    if match?(%{account: :signed_out}, known_of(owner, :standing)) do
      stands(owner, fn
        %{account: :signed_out} -> %{account: nil, moved: true}
        _said_since -> %{}
      end)

      changed(owner)
    end

    :ok
  end

  # How a refused command found the program, and its version. A program that
  # is not there has no account either.
  defp found("missing", _version),
    do: %{Map.drop(@no_standing, [:login, :asked, :listed]) | program: :missing, moved: true}

  defp found(program, version),
    do: %{
      program: Map.fetch!(@programs, program),
      version: Wire.program_version(version),
      moved: true
    }

  # What the holder's one command learnt, kept at its end (`terminate/2`), so
  # nothing is lost with a caller that left. A row that changed meanwhile
  # says nothing of its program.
  defp ended_once(%{once: %{row_changed: true}}), do: :ok
  defp ended_once(%{once: %{kept: true}}), do: :ok

  defp ended_once(%{once: %{answer: {:error, refused}}})
       when refused in [:installing, :not_installed],
       do: :ok

  # A status that ended, answered or not, is the one ask a change of the
  # account calls for, unless it was asked before that change.
  defp ended_once(%{owner: owner, once: %{command: %{"t" => "status"}} = once}) do
    unanswered = %{at: DateTime.utc_now(), reason: failed_words(once.answer)}

    stands(owner, fn %{login: login} ->
      if login == once.login,
        do: %{unanswered: unanswered, asked: login},
        else: %{unanswered: unanswered}
    end)
  end

  # A list is of the account it was made under. One that gave no list leaves
  # the last one of that same account, and none of before.
  defp ended_once(%{owner: owner, once: %{command: %{"t" => "models"}, login: login} = once}) do
    case {once.answer, known_of(owner, :listing)} do
      {{:ok, %{"t" => "models"} = answer}, _last} ->
        remember(owner, :listing, Map.put(listed(answer), :login, login))

      {_unlisted, %{} = last} when last.login != login ->
        owner |> known_key(:listing) |> Arca.Cache.invalidate()

      _none_or_its_own ->
        :ok
    end

    stands(owner, %{listed: login})
  end

  defp ended_once(%{owner: owner, once: once}), do: keep(owner, once.command, once.answer)

  # The program is there, whatever version it then named. How it stands is its
  # next status's to say, its account as it was.
  defp keep(owner, %{"t" => "update"}, {:ok, %{"t" => "updated"} = updated}) do
    version = Wire.program_version(updated["after"])

    stands(owner, %{
      program: if(version, do: :available, else: :unknown),
      version: version,
      moved: true,
      unanswered: nil
    })

    install_over(owner)
    :ok
  end

  # An installer that failed left no program (`learn/2`): every page that
  # shows it reads why, until an install ends well.
  defp keep(
         owner,
         %{"t" => "update"},
         {:ok, %{"t" => "refused", "reason" => reason, "program" => "missing"}}
       ),
       do: remember(owner, :install, %{at: DateTime.utc_now(), reason: detail(reason)})

  defp keep(owner, %{"t" => "update"}, {:ok, %{"t" => "refused", "program" => _there}}),
    do: install_over(owner)

  # An update whose answer did not come may have changed the program.
  defp keep(owner, %{"t" => "update"}, _unanswered), do: stands(owner, %{moved: true})

  defp keep(_owner, _command, _answer), do: :ok

  # Whether the status `answer`, asked as the account last changed at `login`,
  # is kept: not once it may have changed again.
  defp keep_status(owner, answer, login) do
    standing = standing(answer)

    stands(owner, fn
      %{login: ^login} = known ->
        finished = if standing.account != :signed_out, do: known.sign_in_finished
        Map.merge(standing, %{moved: false, asked: login, sign_in_finished: finished})

      _signed_in_since ->
        %{}
    end)

    kept? = login(owner) == login
    if kept? and standing.program != :missing, do: install_over(owner)
    kept?
  end

  defp login(owner), do: (known_of(owner, :standing) || @no_standing)[:login]

  # Each page that shows the athanor's programs reads them again.
  defp changed(owner) do
    actor = Prima.Actor.in_athanor(owner.instance, owner.athanor_id)
    rows = Cyfr.Bus.ProgramRows.new(actor, :changed)
    Cyfr.Bus.broadcast(actor, Cyfr.Bus.program_rows(actor), rows)
  end

  defp failed_words({:ok, %{"t" => "refused", "reason" => reason}}), do: detail(reason)

  defp failed_words({:error, reason})
       when reason in [:packs_unready, :packs_moved, :old_driver, :new_driver, :closing],
       do: Prima.Refusal.message(reason)

  defp failed_words(_no_answer), do: nil

  # An install that failed before is over: the program is in its folder.
  defp install_over(owner) do
    if known_of(owner, :install) do
      owner |> known_key(:install) |> Arca.Cache.invalidate()
      changed(owner)
    end

    :ok
  end

  # What is known of how the program stands, `part` of it as said now, or as
  # it says of what is known then, in one step.
  defp stands(owner, part) when is_map(part), do: stands(owner, fn _known -> part end)

  defp stands(owner, part) when is_function(part, 1) do
    _ =
      owner
      |> known_key(:standing)
      |> Arca.Cache.update(@known_ms, fn kept ->
        known = Map.merge(@no_standing, kept || %{})
        Map.merge(known, part.(known))
      end)

    :ok
  end

  defp known_of(owner, what) do
    actor = Prima.Actor.in_athanor(owner.instance, owner.athanor_id)
    recalled(actor, owner.server_id, owner.epoch, what)
  end

  defp remember(owner, what, value) do
    _ = owner |> known_key(what) |> Arca.Cache.put(value, @known_ms)
    :ok
  end

  defp known_key(owner, what) do
    actor = Prima.Actor.in_athanor(owner.instance, owner.athanor_id)
    Arca.Cache.Keys.brain_known(actor, owner.server_id, owner.epoch, what)
  end

  defp recalled(actor, row_id, epoch, what) do
    case Arca.Cache.get(Arca.Cache.Keys.brain_known(actor, row_id, epoch, what)) do
      {:ok, value} -> value
      :miss -> nil
    end
  end

  # ===========================================================================
  # The binding
  # ===========================================================================

  # Whether `binding` proves work a command of type `t` may be written
  # for, read from the store now (moduledoc), with the turn as read. The attendant's veto is
  # asked first, so every read of the store follows whatever it waited
  # on. Every read is scoped to the binding's athanor, so a turn, step,
  # call, thread or row of another athanor is not found.
  defp admitted(binding, t, opts \\ []) do
    actor = Sanctum.Context.actor(binding.ctx)
    user_id = binding.ctx.user_id

    with :ok <- veto(binding.admits?),
         :ok <- person(binding.ctx.instance, binding.ctx.athanor_id, user_id),
         {:ok, turn} <- read(Arca.TurnStorage.get(actor, binding.turn_id), :turn_not_found),
         :ok <- turn(turn, binding, user_id),
         :ok <- proof(turn.status, t, Keyword.get(opts, :running_only, false)),
         {:ok, step} <- read(Arca.TurnStorage.step(actor, binding.step), :step_not_found),
         :ok <- start_step(step, turn),
         :ok <- start_call(actor, step, turn, binding),
         {:ok, row} <-
           read(Arca.ProgramStorage.get_by_id(actor, binding.row_id), :row_not_found),
         :ok <- row(row, binding),
         {:ok, thread} <-
           read(Arca.ThreadStorage.get(actor, binding.thread_id), :thread_not_found),
         :ok <- generation(thread, binding) do
      {:ok, turn}
    else
      {:error, reason} -> {:error, {:not_admitted, reason}}
    end
  end

  defp person(instance, athanor_id, user_id) when is_binary(athanor_id) and is_binary(user_id) do
    case Programs.stands(instance, athanor_id, user_id) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :not_standing}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp person(_instance, _athanor_id, _user_id), do: {:error, :not_standing}

  defp read({:ok, found}, _not_found), do: {:ok, found}
  defp read({:error, :not_found}, not_found), do: {:error, not_found}
  defp read({:error, _unanswered}, _not_found), do: {:error, :unavailable}

  defp turn(turn, binding, user_id) do
    cond do
      turn.thread_id != binding.thread_id or turn.agent != binding.agent -> {:error, :wrong_turn}
      turn.requested_by != user_id -> {:error, :wrong_person}
      turn.origin != binding.origin -> {:error, :wrong_origin}
      turn.fence != binding.fence -> {:error, :superseded}
      true -> :ok
    end
  end

  # A running turn proves any delivery; a paused one only a post or an
  # answer of its own work, and none when the caller asks for a running
  # turn's proof alone.
  defp proof("running", _t, _running_only), do: :ok
  defp proof("paused", t, false) when t in ["post", "answer"], do: :ok
  defp proof("paused", _t, _running_only), do: {:error, :paused}
  defp proof(_over_or_accepted, _t, _running_only), do: {:error, :not_running}

  # The step that admitted the start: the turn's own `program.start`,
  # dispatched or closed as it ran, not denied, skipped or cancelled, and
  # not asked to stop (a Stop or a supersede marks it so).
  defp start_step(step, turn) do
    cond do
      step.turn_id != turn.id -> {:error, :wrong_step}
      step.tool != "program" or step.action != "start" -> {:error, :wrong_step}
      step.dispatch_state not in ["dispatched", "closed"] -> {:error, :not_decided}
      step.outcome not in [nil, "ok"] -> {:error, :not_allowed}
      step.cancel_requested_at != nil -> {:error, :stopped}
      true -> :ok
    end
  end

  defp row(row, binding) do
    cond do
      row.talk != "brain" or row.home != "kept" ->
        {:error, :not_a_brain_row}

      row.enabled != true ->
        {:error, :disabled}

      row.epoch != binding.epoch ->
        {:error, :row_changed}

      true ->
        :ok
    end
  end

  # The call the step was recorded for, from its `tool_call` row: the
  # turn's own `program.start` of this row at this epoch.
  defp start_call(_actor, %{message_id: nil}, _turn, _binding), do: {:error, :wrong_step}

  defp start_call(actor, step, turn, binding) do
    with {:ok, message} <-
           read(Arca.ThreadStorage.get_message(actor, step.message_id), :wrong_step) do
      payload = Arca.ThreadStorage.payload(message)
      args = payload["arguments"]

      cond do
        message.kind != "tool_call" or message.turn_id != turn.id ->
          {:error, :wrong_step}

        payload["tool"] != "program" or payload["action"] != "start" or not is_map(args) ->
          {:error, :wrong_step}

        args["program"] != binding.row_id or args["epoch"] != binding.epoch ->
          {:error, :not_this_program}

        true ->
          :ok
      end
    end
  end

  defp generation(%{brain_generation: generation}, %{generation: generation}), do: :ok
  defp generation(_thread, _binding), do: {:error, :generation_moved}

  # The attendant's veto: it may withdraw, never prove.
  defp veto(admits?) when is_function(admits?, 0) do
    if admits?.() == true, do: :ok, else: {:error, :vetoed}
  end

  # ===========================================================================
  # The holder
  # ===========================================================================

  # A holder is registered under its CYFR, athanor and thread, beside the
  # opening whose it is (`whereis/3`), and acts in that opening alone.
  #
  # It is owned and bounded from its first moment: it watches `starter`,
  # the process that asked for it, and arms its claim deadline as it
  # begins, before anything can wait on it. A starter that dies at any
  # point before its claim (an open, a one command, a sign-in, a forget),
  # its request to start still queued included, ends it, and so does a
  # claim not made within `@open_ms`; either way the key is free again.
  # The claim hands the watching to what it opened (`claimed/1`).
  @doc false
  def start_link({%Prima.Instance{} = instance, {_athanor_id, _thread_id} = key, starter})
      when is_pid(starter),
      do:
        GenServer.start_link(__MODULE__, {instance, key, starter},
          name: {:via, Registry, {@registry, registry_key(instance, key), instance}}
        )

  @impl true
  def init({instance, {athanor_id, thread_id}, starter}) do
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :unclaimed, @open_ms)

    {:ok,
     %{
       instance: instance,
       athanor_id: athanor_id,
       thread_id: thread_id,
       agent: nil,
       brain: nil,
       ref: nil,
       lifetime: nil,
       attendant: nil,
       owner: nil,
       grant: nil,
       session: nil,
       reader: nil,
       boot: nil,
       after: 0,
       applied: 0,
       handed: nil,
       outstanding: nil,
       harness: :none,
       asks: %{},
       questions: %{},
       generation: nil,
       hold_asked: false,
       until: nil,
       once: nil,
       ending: nil,
       # What the program was started with (`opening/1`), the packs it loaded
       # and the version it said; since when it is idle; whether it may wait
       # after its turn (`end_waiting/1`); the watch of its attendant and that
       # attendant's person; and the timer of its wait, nil while it does not
       # wait.
       opening: nil,
       packs: nil,
       version: nil,
       idle: nil,
       stays?: true,
       watch: nil,
       user_id: nil,
       wait: nil,
       # What it has running by its driver's last word, the mark of what it
       # began by itself that no turn has, and its keeper with its watch while
       # it waits.
       on: [],
       woke: nil,
       keeper: nil,
       starter: Process.monitor(starter)
     }}
  end

  # The claim takes over from the start's watch: from here what was opened
  # watches its own caller.
  defp claimed(%{starter: nil} = state), do: state

  defp claimed(%{starter: monitor} = state) do
    Process.demonitor(monitor, [:flush])
    %{state | starter: nil}
  end

  @impl true
  # A discovery, a status or an update asked of a row that is out already:
  # the answer is this caller's too.
  def handle_call(
        {:once, owner, %{"t" => t}, _until},
        from,
        %{owner: owner, once: %{command: %{"t" => t}} = once} = state
      )
      when t in @rows,
      do: {:noreply, %{state | once: Map.update(once, :joined, [from], &[from | &1])}}

  # What a program that waits goes on with, for its keeper (`standing/3`).
  def handle_call(:standing, {pid, _tag}, %{keeper: {pid, _watch}} = state),
    do: {:reply, {:ok, {self(), state.ref}, Map.take(state, [:on, :woke])}, state}

  def handle_call(:standing, _from, state), do: {:reply, :none, state}

  # A call that comes while the holder's one command is out waits for the
  # holder's end, which its caller sees: so a successor's open never ends
  # a cleanup that owns the key.
  def handle_call(_request, _from, %{once: %{}} = state), do: {:noreply, state}

  # The binding is read before the driver's session opens and again after
  # it, so one that went stale while the opener or the open waited opens
  # nothing. A take-over asked meanwhile waits in this holder's mailbox.
  def handle_call({:open, attendant, binding}, _from, %{attendant: nil} = state) do
    state = claimed(state)

    owner = %{
      instance: state.instance,
      athanor_id: state.athanor_id,
      server_id: binding.row_id,
      epoch: binding.epoch
    }

    state = %{
      state
      | owner: owner,
        generation: binding.generation,
        agent: binding.agent,
        brain: binding[:brain]
    }

    {:ok, _} = Registry.register(@registry, row_key(owner), :work)

    with {:ok, _turn} <- admitted(binding, "start", running_only: true),
         {:ok, connected} <- connect(state) do
      case admitted(binding, "start", running_only: true) do
        {:ok, _turn} ->
          {:reply, {:ok, {self(), connected.ref}}, attended(connected, attendant, binding)}

        {:error, reason} ->
          {:stop, :normal, {:error, reason}, connected}
      end
    else
      {:error, reason} -> {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call({:open, _attendant, _binding}, _from, state),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:write, ref, binding, command}, {pid, _tag}, %{ref: ref} = state) do
    cond do
      pid != state.attendant -> {:reply, {:error, :not_attached}, state}
      state.boot == nil or state.outstanding != nil -> {:reply, {:error, :busy}, state}
      true -> deliver(state, binding, command)
    end
  end

  def handle_call({:write, _ref, _binding, _command}, _from, state),
    do: {:reply, {:error, :not_attached}, state}

  def handle_call({:close, ref}, _from, %{ref: ref} = state) do
    closed = disconnect(state)
    state = ended(state, if(closed == :ok, do: :closed, else: :unanswered))
    left = %{state | reader: nil, grant: nil, hold_asked: false, session: nil, lifetime: nil}
    {:stop, :normal, closed, left}
  end

  def handle_call({:close, _ref}, _from, state), do: {:reply, {:error, :unanswered}, state}

  # A take-over ends this holder only for a binding that proves now, read
  # here, so nothing proves between the check and the end. One whose program
  # waits and may still be used goes on with the turn.
  def handle_call({:replace, opener, binding, opening}, _from, state) do
    case admitted(binding, "start", running_only: true) do
      {:ok, _turn} ->
        cond do
          state.wait == nil -> {:stop, :normal, :replaced, ended(state, :replaced)}
          goes_on?(state, binding, opening) -> went_on(state, opener, binding)
          true -> {:stop, :normal, :changed, ended(state, :changed)}
        end

      {:error, _reason} = refused ->
        {:reply, refused, state}
    end
  end

  def handle_call({:rest, ref, keeper}, {pid, _tag}, %{ref: ref, attendant: pid} = state) do
    if idle?(state) and keeper != nil do
      case waits(state, keeper) do
        {:ok, state} -> {:reply, :ok, state}
        {:ended, why, state} -> {:stop, :normal, {:error, :ended}, ended(state, why)}
      end
    else
      {:reply, {:error, :not_idle}, state}
    end
  end

  def handle_call({:rest, _ref, _keeper}, _from, state),
    do: {:reply, {:error, :not_attached}, state}

  # A session forgotten at `generation`, in the folder of `row_id` (nil
  # for any): this holder ends if the session it holds is of that
  # generation or older (one not yet started is) and runs on that row (or
  # on none yet), and runs on otherwise. One whose program is at rest holds no
  # work for the forgetting to wait on, and ends.
  def handle_call({:forgotten, generation, row_id}, _from, state) do
    if resting?(state) or
         ((state.generation == nil or state.generation <= generation) and
            (row_id == nil or state.owner == nil or state.owner.server_id == row_id)),
       do: {:stop, :normal, :ok, ended(state, :forgotten)},
       else: {:reply, {:error, :successor}, state}
  end

  # A cleanup's `forget`, decided by the holder that owns the record's
  # key, before anything opens: the record is read again from the store,
  # still owed, and the thread again for a successor that holds its
  # session. A successor's open under the key waits for this holder to end
  # (`replace/2`), so none opens between this decision and the write; one
  # that opened, kept the session and ended before the key was taken is in
  # the thread read here.
  def handle_call({:forget, owner, record, until}, from, %{attendant: nil, owner: nil} = state) do
    actor = Prima.Actor.in_athanor(state.instance, state.athanor_id)

    with {:ok, owed} <- owed(actor, record),
         :ok <- no_successor(actor, owed) do
      command = %{"t" => "forget", "id" => forget_id(record), "session" => owed["session"]}
      handle_call({:once, owner, command, until}, from, state)
    else
      {:error, reason} -> {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call({:forget, _owner, _record, _until}, _from, state),
    do: {:reply, {:error, :busy}, state}

  # A cleanup's or a discovery's one command, in a holder no attendant
  # opened: the owner held, a new process of the driver opened and read
  # (`exchanged/3`), and the caller left waiting and watched until the
  # holder ends, which answers it (`terminate/2`).
  def handle_call({:once, owner, command, until}, from, %{attendant: nil, owner: nil} = state),
    do: open_once(state, owner, command, until, from)

  def handle_call({:once, _owner, _command, _until}, _from, state),
    do: {:reply, {:error, :busy}, state}

  defp open_once(state, owner, command, until, {caller, _} = from) do
    # One that is the row's outlives its caller (moduledoc).
    if command["t"] not in @rows, do: Process.monitor(caller)

    once = %{
      from: from,
      command: command,
      answer: {:error, :lost},
      kept: false,
      login: login(owner)
    }

    state = %{claimed(state) | owner: owner, until: until, once: once}
    Process.send_after(self(), :once_over, left(state, @update_ms))

    case begun(state, command) do
      :ok ->
        # Each refusal stops with the state that holds what was taken, so the
        # way out (`terminate/2`) closes the lifetime a failed open was given
        # and gives back its owner before the caller is answered.
        with {:ok, held} <- hold(state),
             {:ok, opened} <- fresh(held) do
          {:noreply, read_from(opened, 0)}
        else
          {:error, reason, left} -> {:stop, :normal, answering(left, {:error, reason})}
        end

      {:error, reason} ->
        {:stop, :normal, answering(state, {:error, reason})}
    end
  end

  # What a command that is the row's does as it begins, inside its own
  # holder, so no two holders of a row decide it apart. A discovery or a
  # status is refused while an update of the row is out, and an update waits
  # for those out to end first; what else holds the row the box refuses it
  # beside (`Opus.Programs.Box`, "Sessions"). An update tells the athanor's
  # readers of its programs as it begins (`Cyfr.Bus.ProgramRows`).
  defp begun(%{owner: owner} = state, %{"t" => "models"}) do
    with :ok <- not_installing(state.instance, state.athanor_id, row_of(owner)),
         do: installed(state.instance, state.athanor_id, row_of(owner))
  end

  defp begun(%{owner: owner} = state, %{"t" => "status"}),
    do: not_installing(state.instance, state.athanor_id, row_of(owner))

  defp begun(%{owner: owner} = state, %{"t" => "update"}) do
    row = row_of(owner)
    changed(owner)

    for key <- [asking(row.id, row.epoch), listing(row)],
        pid = whereis(state.instance, state.athanor_id, key),
        do: ended_by(pid, left(state, @update_ms))

    # An updater runs alone in the row's folder.
    waiting = of_row(owner, :rest)
    end_waiting(owner)
    Enum.each(waiting, &ended_by(&1, left(state, @update_ms)))
    :ok
  end

  defp begun(_state, _command), do: :ok

  defp row_of(owner), do: %{id: owner.server_id, epoch: owner.epoch}

  # Waits for `pid` to end, `wait` milliseconds at most.
  defp ended_by(pid, wait) do
    monitor = Process.monitor(pid)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      wait -> Process.demonitor(monitor, [:flush])
    end
  end

  @impl true
  def handle_cast(
        {:read_on, ref, pid, boot, seq},
        %{ref: ref, attendant: pid, boot: boot} = state
      )
      when is_integer(state.handed) do
    after_seq = min(max(seq, state.after), state.handed)
    send(state.reader, {:go, after_seq})
    {:noreply, %{state | after: after_seq, handed: nil}}
  end

  def handle_cast({:read_on, _ref, _pid, _boot, _seq}, state), do: {:noreply, state}

  # A row of another CYFR is none of this holder's, whatever its ids.
  def handle_cast(
        {:row_ended, instance, athanor_id, row_id},
        %{owner: %{server_id: row_id}} = state
      )
      when athanor_id == state.athanor_id do
    if Prima.Instance.same?(instance, state.instance),
      do: {:stop, :normal, ended(state, :row_changed)},
      else: {:noreply, state}
  end

  def handle_cast({:row_ended, _instance, _athanor_id, _row_id}, state), do: {:noreply, state}

  def handle_cast(:end_waiting, state) do
    if resting?(state),
      do: {:stop, :normal, ended(state, :changed)},
      else: {:noreply, %{state | stays?: false}}
  end

  @impl true
  def handle_info({:read, reader, answer}, %{reader: reader} = state), do: lines(state, answer)
  def handle_info({:read, _stale_reader, _answer}, state), do: {:noreply, state}

  def handle_info({:read_failed, reader, reason}, %{reader: reader} = state) do
    reason =
      case reason do
        {:refused, :stale_boot, _boot} -> :restarted
        {:refused, code, _boot} when code in @gone -> exited(state)
        _unanswered -> :unavailable
      end

    {:stop, :normal, ended(state, reason)}
  end

  def handle_info({:read_failed, _stale_reader, _reason}, state), do: {:noreply, state}

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, %{attendant: pid} = state),
    do: {:stop, :normal, %{state | attendant: nil}}

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, %{once: %{from: {pid, _}}} = state),
    do: {:stop, :normal, state}

  def handle_info(:once_over, %{once: %{}} = state), do: {:stop, :normal, state}

  # Nothing came for a program that waits in its time, or nothing from one
  # with something running.
  def handle_info({:timeout, wait, :waited}, %{wait: wait} = state),
    do: {:stop, :normal, ended(state, :outlasted)}

  def handle_info({:timeout, _woken, :waited}, state), do: {:noreply, state}

  # Its person's standing may have moved, heard only while it waits: a turn
  # reads it at each write.
  def handle_info(%struct{}, state)
      when struct in [Cyfr.Bus.Session, Cyfr.Bus.AthanorArchived, Cyfr.Bus.CallerInvalidated] do
    if state.wait != nil and
         Programs.stands(state.instance, state.athanor_id, state.user_id) == {:ok, false},
       do: {:stop, :normal, ended(state, :not_standing)},
       else: {:noreply, state}
  end

  # Its keeper gone, which shows what it goes on with and stops it.
  def handle_info({:DOWN, watch, :process, _pid, _reason}, %{keeper: {_keeper, watch}} = state),
    do: {:stop, :normal, %{state | keeper: nil}}

  # Its starter gone, or its claim not made in time, before it was claimed.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{starter: monitor} = state),
    do: {:stop, :normal, state}

  def handle_info(:unclaimed, %{starter: monitor} = state) when is_reference(monitor),
    do: {:stop, :normal, state}

  def handle_info(:unclaimed, state), do: {:noreply, state}

  # A sync of the owner is sent to its holders whatever moved, the
  # athanor's ceiling alone included, so it says nothing of the one
  # command's session: whether that still runs is the reader's to find.
  def handle_info({Opus.Programs, :owner, _grant}, %{once: %{}} = state), do: {:noreply, state}

  def handle_info({Opus.Programs, :stand_down, _key}, state),
    do: {:stop, :normal, ended(state, :row_changed)}

  # A new grant means the box synced the owner again. Under the boot the
  # session was held under, the service kept it, the athanor's ceiling
  # alone having moved, say: it goes on under the new grant, its reader
  # too. Under another, the service the session ran on started again.
  def handle_info({Opus.Programs, :owner, %{boot: boot} = grant}, %{grant: %{boot: boot}} = state) do
    if state.reader, do: send(state.reader, {:grant, grant})
    {:noreply, %{state | grant: grant}}
  end

  def handle_info({Opus.Programs, :owner, _grant}, state),
    do: {:stop, :normal, ended(state, :restarted)}

  def handle_info({:EXIT, reader, _reason}, %{reader: reader} = state),
    do: {:stop, :normal, ended(state, :unavailable)}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  # An update that began tells its end too, and a status its own.
  defp told?(%{once: %{command: %{"t" => t}, answer: answer}, owner: owner})
       when t in ["update", "status"] and owner != nil,
       do: answer != {:error, :installing}

  defp told?(_state), do: false

  # The fast path: the box closes what a holder leaves however it ends.
  @impl true
  def terminate(reason, state) do
    if state.once && reason != :shutdown, do: ended_once(state)
    if told?(state), do: changed(state.owner)

    disconnect(state)
    if state.once, do: GenServer.reply(state.once.from, state.once.answer)

    for from <- (state.once || %{})[:joined] || [],
        do: GenServer.reply(from, state.once.answer)

    :ok
  end

  # What the person posts and what the program says pass through here, in
  # its state, its messages and its replies, beside the grant's key: no
  # status, debug log or crash report prints a byte of any, each binary
  # showing its size alone.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, value} when key in [:state, :message, :reason, :log] -> {key, scrub(value)}
      other -> other
    end)
  end

  defp scrub(binary) when is_binary(binary), do: "#{byte_size(binary)} bytes"
  defp scrub(%module{} = struct), do: {module, struct |> Map.from_struct() |> scrub()}
  defp scrub(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, scrub(value)} end)
  defp scrub([head | tail]), do: [scrub(head) | scrub(tail)]

  defp scrub(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> scrub() |> List.to_tuple()

  defp scrub(other), do: other

  # ---------------------------------------------------------------------------
  # The session

  # The owner is held for this process and a new process of the driver is
  # opened under the thread's key, so every holder speaks to a driver that
  # has heard nothing: another holder's still running is waited out by the
  # service, never attached to.
  defp connect(state) do
    with {:ok, state} <- hold(state),
         {:ok, state} <- fresh(state) do
      {:ok, read_from(%{state | ref: state.lifetime}, 0)}
    else
      {:error, reason, _left} -> {:error, reason}
    end
  end

  # The hold is the holder's own call, which registers it as it is asked,
  # whatever is answered, and takes what is left as its wait. A refusal
  # answers with the state that says whether it was asked.
  defp hold(%{grant: nil} = state) do
    case left(state, Programs.Box.hold_timeout_ms()) do
      0 ->
        {:error, :deadline, state}

      wait ->
        asked = %{state | hold_asked: true}

        case Programs.hold(state.owner, wait) do
          {:ok, grant} -> {:ok, %{asked | grant: grant}}
          {:error, reason} -> held_again(asked, reason)
        end
    end
  end

  defp hold(state), do: {:ok, state}

  # A service that does not answer, as one that starts beside the CYFR, is
  # asked again each second for what is left of a discovery's or a status's
  # deadline: nobody else asks for them again. Any other refusal stands.
  defp held_again(%{once: %{command: %{"t" => t}}} = state, :backends_unavailable = reason)
       when t in ["models", "status"] do
    if left(state, @hold_retry_ms + 1) > @hold_retry_ms do
      Process.sleep(@hold_retry_ms)
      hold(state)
    else
      {:error, reason, state}
    end
  end

  defp held_again(state, reason), do: {:error, reason, state}

  # A new process: its lifetime, minted here before the open is sent, and
  # once more under a grant of the boot that runs when the
  # service has left the one it was minted for. A refusal answers with the
  # state that names the lifetime minted.
  defp fresh(state, again? \\ true) do
    deadline = System.system_time(:millisecond) + left(state, @open_ms)

    named = %{
      program: Programs.Definition.program_name(),
      home_id: state.owner.server_id,
      key: key(state),
      mode: :run
    }

    lifetime = Programs.lifetime(state.grant, named)
    minted = %{state | lifetime: lifetime}
    # An updater writes the folder every other session of the row runs from.
    alone = match?(%{once: %{command: %{"t" => "update"}}}, state)
    params = %{argv: Programs.Words.new([]), alone: alone}
    holder = self()

    case cut(state, fn -> Programs.box_open(lifetime, holder, params, deadline) end) do
      {:ok, %{session: session, packs: packs}} ->
        {:ok, %{minted | session: session, packs: packs}}

      {:error, {:refused, :stale_boot, _boot}} when again? ->
        with {:ok, held} <- hold(%{minted | grant: nil}), do: fresh(held, false)

      {:error, reason} ->
        {:error, reason, minted}
    end
  end

  # What is left of the one command's deadline, `bound` at most; a held
  # session has none.
  defp left(%{until: nil}, bound), do: bound

  defp left(%{until: until}, bound),
    do: min(bound, max(until - System.monotonic_time(:millisecond), 0))

  # A call of the one command's that cannot be handed that bound: an open
  # waits a margin past its deadline (`Opus.Programs.box_open/4`), and a
  # write's HTTP timeouts bound neither the name's resolution nor the
  # whole answer. It runs beside the holder and is
  # given up at the deadline; one past it is not made.
  defp cut(%{until: nil}, call), do: call.()

  defp cut(state, call) do
    case left(state, @update_ms) do
      0 ->
        {:error, :deadline}

      wait ->
        task = Task.async(call)

        case Task.yield(task, wait) || Task.shutdown(task, :brutal_kill) do
          {:ok, answer} -> answer
          {:exit, reason} -> exit(reason)
          nil -> {:error, :deadline}
        end
    end
  end

  # The service's key of the thread's session.
  defp key(state) do
    digest = Prima.Digest.sha256_hex(state.thread_id)
    "brain-" <> binary_part(digest, 0, 40)
  end

  # What the close of its process's lifetime answered; with none held,
  # nothing was confirmed.
  defp disconnect(state) do
    if state.reader, do: Process.exit(state.reader, :kill)

    closed =
      if state.lifetime,
        do: Programs.box_close(state.lifetime),
        else: {:error, :unanswered}

    if state.hold_asked, do: Programs.release(state.owner)
    closed
  end

  defp read_from(state, after_seq) do
    holder = self()
    grant = state.grant
    session = state.session
    reader = spawn_link(fn -> reader(holder, grant, session, after_seq, 0) end)
    %{state | reader: reader}
  end

  # The reader waits for the holder's word to read on, under the grant the
  # holder holds now.
  defp await_go(holder, grant, session) do
    receive do
      {:grant, grant} -> await_go(holder, grant, session)
      {:go, after_seq} -> reader(holder, grant, session, after_seq, 0)
    end
  end

  # The reader: one read at a time, each past the last line the attendant
  # took, so a lost answer is read again by the same `after`, and the next
  # only once the holder says. A service that does not answer is asked
  # again each second for a minute.
  defp reader(holder, grant, session, after_seq, failures) do
    case Session.recv(grant, session, after_seq, @recv_wait_ms) do
      {:ok, answer} ->
        send(holder, {:read, self(), answer})
        await_go(holder, grant, session)

      {:error, {:refused, _code, _boot} = refused} ->
        send(holder, {:read_failed, self(), refused})

      {:error, reason} when failures >= @read_retries ->
        send(holder, {:read_failed, self(), reason})

      {:error, _unanswered} ->
        Process.sleep(@read_retry_ms)
        reader(holder, grant, session, after_seq, failures + 1)
    end
  end

  # ---------------------------------------------------------------------------
  # Lines

  # A driver's `ending` is its last line: what it writes after one is
  # read past and acted on in nothing, until its process ends.
  defp lines(%{ending: why} = state, %{lines: [_ | _] = lines}) when why != nil do
    last = List.last(lines).seq
    send(state.reader, {:go, last})
    {:noreply, %{state | after: last}}
  end

  defp lines(state, %{dropped: dropped}) when dropped > 0,
    do: {:stop, :normal, ended(state, :dropped)}

  defp lines(state, %{lines: [], running: false, ended_by: cause}) when cause != nil,
    do: {:stop, :normal, ended(state, {:ended_by, cause})}

  defp lines(state, %{lines: [], running: false}),
    do: {:stop, :normal, ended(state, exited(state))}

  # Nothing came within the wait: read on from the same place.
  defp lines(state, %{lines: []}) do
    send(state.reader, {:go, state.after})
    {:noreply, state}
  end

  # A holder of one command takes a line at a time, and reads the rest
  # again past it: what follows the answer decides nothing.
  defp lines(%{once: %{}} = state, %{lines: [line | _rest]}) do
    case decode([line], state, []) do
      {:ok, [{seq, event}], state} -> exchanged(state, seq, event)
      {:error, :too_large, state} -> {:stop, :normal, answering(state, {:error, :unreadable})}
      {:error, reason, state} -> {:stop, :normal, answering(state, {:error, reason})}
    end
  end

  # A program that waits is read on by this holder: what it says is what it
  # has running and that it began something.
  defp lines(%{wait: wait} = state, %{lines: lines}) when wait != nil do
    with {:ok, events, read} <- decode(lines, state, []),
         last = elem(List.last(events), 0),
         {:ok, stood} <- stood(read, state) do
      send(stood.reader, {:go, last})
      {:noreply, %{stood | after: last}}
    else
      {:error, reason, read} -> {:stop, :normal, ended(read, reason)}
      {:ended, why, read} -> {:stop, :normal, ended(read, why)}
      {:over, read} -> {:stop, :normal, read}
    end
  end

  defp lines(state, %{lines: lines}) do
    case decode(lines, state, []) do
      {:ok, events, state} ->
        last = elem(List.last(events), 0)
        send(state.attendant, {__MODULE__, state.ref, {:lines, state.boot, events}})
        {:noreply, %{state | handed: last}}

      {:error, reason, state} ->
        {:stop, :normal, ended(state, reason)}
    end
  end

  defp decode([], state, events), do: {:ok, Enum.reverse(events), state}

  defp decode([%{seq: seq, text: text} | rest], state, events) do
    with {:ok, event} <- Wire.decode(text),
         {:ok, applied} <- apply_event(state, seq, event) do
      # Nothing after an `ending` is read: the batch ends there.
      if event["t"] == "ending",
        do: {:ok, Enum.reverse([{seq, event} | events]), applied},
        else: decode(rest, applied, [{seq, event} | events])
    else
      {:error, reason} when reason in [:too_large, :old_driver, :new_driver] ->
        {:error, reason, state}

      {:error, _unreadable_or_unknown} ->
        {:error, :unreadable, state}
    end
  end

  # What the holder keeps of an event, once: the driver's boot from its
  # hello, which is the session's first line and its only one; the
  # answer to the command it waits on, a `later` answering only a post
  # (else the line does not read); what it says of the account
  # (`learn/2`), which of a one command is its answer's alone
  # (`exchanged/3`); and the asks it may answer. A line
  # read again after the attendant asked for it again changes nothing.
  defp apply_event(state, seq, _event) when seq <= state.applied, do: {:ok, state}

  # The one place the wire's version is decided, for a held session and a
  # one command alike: a driver on an older wire than this CYFR's is a
  # runtime image left on an older release (`:old_driver`), one on a newer
  # wire runs beside an older CYFR (`:new_driver`).
  defp apply_event(%{boot: nil} = state, seq, %{"t" => "hello", "v" => v, "boot" => boot}) do
    cond do
      v == Wire.version() -> {:ok, %{state | boot: boot, applied: seq}}
      v < Wire.version() -> {:error, :old_driver}
      true -> {:error, :new_driver}
    end
  end

  defp apply_event(%{boot: nil}, _seq, _not_hello), do: {:error, :unreadable}
  defp apply_event(_state, _seq, %{"t" => "hello"}), do: {:error, :unreadable}

  # While a program waits its driver writes nothing of the program's own but
  # what it used.
  defp apply_event(%{wait: wait}, _seq, %{"t" => t})
       when wait != nil and t not in ["background", "woke", "usage", "ending"],
       do: {:error, :unreadable}

  defp apply_event(state, seq, event) do
    state = %{state | idle: idle_since(state, seq, event)}

    with {:ok, answered} <- answered(state, event) do
      if state.once == nil, do: learn(state.owner, event)
      {:ok, %{answered | applied: seq}}
    end
  end

  defp answered(%{outstanding: {"start", _}} = state, %{"t" => "started"} = started),
    do:
      {:ok,
       %{
         state
         | outstanding: nil,
           harness: :started,
           version: Wire.program_version(started["version"])
       }}

  defp answered(%{outstanding: {"start", _}} = state, %{"t" => "gone"}),
    do: {:ok, %{state | outstanding: nil, harness: :none}}

  defp answered(%{outstanding: {_t, id}} = state, %{"t" => t, "id" => id})
       when t in ["accepted", "refused"],
       do: {:ok, %{state | outstanding: nil}}

  defp answered(%{outstanding: {"post", id}} = state, %{"t" => "later", "id" => id}),
    do: {:ok, %{state | outstanding: nil}}

  defp answered(_state, %{"t" => "later"}), do: {:error, :unreadable}

  # The driver's last line says why it ends, which its end names.
  defp answered(state, %{"t" => "ending", "why" => why}),
    do: {:ok, %{state | ending: Map.fetch!(@endings, why)}}

  defp answered(state, %{"t" => "ask", "ask" => ask} = event),
    do: {:ok, %{state | asks: Map.put(state.asks, ask, Map.get(event, "work"))}}

  # A question the program asked its person waits here, with what a reply
  # to it may say, until one is written, the program withdraws it, or its
  # work's native turn ends. One for no work could never be answered, since
  # a reply is its work's alone: it ends the session, and with it the
  # question, rather than wait.
  defp answered(_state, %{"t" => "question"} = event) when not is_map_key(event, "work"),
    do: {:error, :unreadable}

  defp answered(state, %{"t" => "question", "question" => question} = event),
    do: {:ok, %{state | questions: Map.put(state.questions, question, asked(event))}}

  defp answered(state, %{"t" => "unasked", "question" => question}),
    do: {:ok, %{state | questions: Map.delete(state.questions, question)}}

  defp answered(state, %{"t" => "idle"} = idle) do
    work = Map.get(idle, "work")

    {:ok,
     %{state | questions: Map.reject(state.questions, fn {_q, asked} -> asked.work == work end)}}
  end

  defp answered(state, %{"t" => "background", "on" => on}),
    do: {:ok, told(%{state | on: on})}

  defp answered(state, %{"t" => "woke"}), do: {:ok, told(%{state | woke: make_ref()})}

  defp answered(state, _event), do: {:ok, state}

  # ---------------------------------------------------------------------------
  # Waiting

  # Its keeper is told that what it goes on with moved (`standing/3`).
  defp told(state, word \\ :moved) do
    with {keeper, _watch} <- state.keeper,
         do: send(keeper, {__MODULE__, {self(), state.ref}, word})

    state
  end

  # Since when the program is idle, and by which line: from its own word that
  # its turn is over, until anything of a work follows it. What it used and
  # began and has running after that word is of none.
  defp idle_since(_state, seq, %{"t" => "idle", "stop" => "end_turn"}),
    do: {seq, System.monotonic_time(:millisecond)}

  defp idle_since(state, _seq, %{"t" => "usage"} = used) when not is_map_key(used, "work"),
    do: state.idle

  defp idle_since(state, _seq, event), do: if(Wire.native?(event), do: nil, else: state.idle)

  # Whether nothing is owed either way, the program said its turn is over, which
  # its attendant took, and it is as its row stands still (`end_waiting/1`).
  defp idle?(%{idle: {seq, _since}} = state) do
    state.stays? and seq <= state.after and state.harness == :started and
      state.outstanding == nil and state.asks == %{} and state.questions == %{} and
      state.ending == nil
  end

  defp idle?(_state), do: false

  # What the program said since that word is its holder's, which has it: the turn
  # that is over takes none of it, and the reading goes on past it.
  defp taken_over(%{handed: nil} = state), do: state

  defp taken_over(%{handed: last} = state) do
    send(state.reader, {:go, last})
    %{state | after: last, handed: nil}
  end

  # It is its attendant's no longer: at rest, with what is left of its time
  # from the program's own word, or at work in the background.
  defp waits(state, keeper) do
    with {:ok, state} <- if(running?(state), do: {:ok, state}, else: rests(state, true)) do
      Process.demonitor(state.watch, [:flush])
      :ok = Cyfr.Bus.subscribe_standing(state.instance)

      {:ok,
       %{state | attendant: nil, watch: nil, keeper: {keeper, Process.monitor(keeper)}}
       |> taken_over()
       |> timed(if(running?(state), do: @running_ms, else: rest_left(state.idle)))}
    end
  end

  # What a program that waits is after its driver's word: each word of one with
  # something running gives it its time again, and one that has nothing running
  # any more is at rest from now, or over where it is not to be kept. The
  # service is told only where that changed.
  defp stood(state, before) do
    case {running?(before), running?(state)} do
      {false, false} ->
        {:ok, state}

      {true, false} when not state.stays? ->
        {:over, state}

      {true, false} ->
        with {:ok, state} <- rests(state, true), do: {:ok, timed(state, @wait_ms)}

      {false, true} ->
        with {:ok, state} <- rests(state, false), do: {:ok, timed(state, @running_ms)}

      {true, true} ->
        {:ok, timed(state, @running_ms)}
    end
  end

  defp running?(state), do: state.on != [] or state.woke != nil
  defp resting?(state), do: state.wait != nil and not running?(state)

  defp rest_left({_seq, since}),
    do: max(since + @wait_ms - System.monotonic_time(:millisecond), 0)

  defp timed(state, left) do
    if state.wait, do: :erlang.cancel_timer(state.wait)
    %{state | wait: :erlang.start_timer(left, self(), :waited)}
  end

  # The service and the row's other holders are told whether it is at rest.
  defp rests(state, rests?) do
    case written_to(state, [], rests?) do
      :ok ->
        Registry.update_value(@registry, row_key(state.owner), fn _ ->
          if rests?, do: :rest, else: :work
        end)

        {:ok, state}

      {:ended, why, _answer} ->
        {:ended, why, state}
    end
  end

  defp row_key(owner),
    do: {:row, owner.instance.id, owner.athanor_id, owner.server_id, self()}

  # Its next write tells the service that it is at work (`written_to/3`). What
  # it began by itself and what it has running are the turn's to tell of now.
  defp went_on(state, opener, binding) do
    :erlang.cancel_timer(state.wait)
    Registry.update_value(@registry, row_key(state.owner), fn _ -> :work end)
    :ok = Cyfr.Bus.unsubscribe_standing(state.instance)
    {_keeper, watch} = told(state, :taken).keeper
    Process.demonitor(watch, [:flush])
    state = %{state | wait: nil, idle: nil, woke: nil, keeper: nil}
    {:reply, {:went_on, {self(), state.ref}, state.on}, attended(state, opener, binding)}
  end

  defp attended(state, attendant, binding),
    do: %{
      state
      | attendant: attendant,
        watch: Process.monitor(attendant),
        user_id: binding.ctx.user_id
    }

  # Whether the program that waits may be used by the turn of `binding`,
  # admitted, whose start would be `opening` (moduledoc, "Waiting"). What does
  # not read is not the same.
  defp goes_on?(state, binding, opening) do
    state.stays? and this_place(state, binding) == :ok and binding[:brain] == state.brain and
      binding.generation == state.generation and as_started?(state, opening) and packs?(state) and
      state.version == known_of(state.owner, :standing)[:version]
  end

  defp as_started?(_state, nil), do: false

  defp as_started?(%{opening: before} = state, opening) do
    if running?(state),
      do: opening.config == before.config and opening.tools -- before.tools == [],
      else: opening == before
  end

  defp packs?(%{packs: nil}), do: true

  defp packs?(%{packs: packs, instance: instance, athanor_id: athanor_id}) do
    ctx =
      Sanctum.Context.internal(instance, via: :system, athanor_id: athanor_id, scope: :athanor)

    Opus.Packs.impl!().digest(ctx, athanor_id) == {:ok, packs}
  end

  # ---------------------------------------------------------------------------
  # Writing

  # No path no turn admits is a delivery: nothing a binding proves writes
  # one.
  defp deliver(state, _binding, %{"t" => t})
       when t in ["models", "status", "forget", "update"],
       do: {:reply, {:error, :not_a_delivery}, state}

  defp deliver(state, binding, %{"t" => t} = command) when is_binary(t) do
    with :ok <- this_place(state, binding),
         :ok <- in_turn(state, binding, command),
         {:ok, _turn} <- admitted(binding, t),
         {:ok, line} <- encode(command) do
      send_line(state, command, line)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp deliver(state, _binding, _command), do: {:reply, {:error, :unreadable}, state}

  # A binding is of this holder's CYFR, athanor, thread and row, and of
  # the agent whose work opened it.
  defp this_place(state, binding) do
    if Prima.Instance.same?(binding.ctx.instance, state.instance) and
         binding.ctx.athanor_id == state.athanor_id and binding.thread_id == state.thread_id and
         binding.agent == state.agent and binding.row_id == state.owner.server_id and
         binding.epoch == state.owner.epoch,
       do: :ok,
       else: {:error, {:not_admitted, :wrong_place}}
  end

  defp encode(command) do
    case Wire.encode(command) do
      {:ok, line} -> {:ok, line}
      {:error, _refusal} -> {:error, :unreadable}
    end
  end

  # A command fits what the session holds now: a start only while no
  # harness runs and of the binding's session generation, every delivery
  # once one does, a work and a post of the binding's turn, an answer to an
  # ask shown for it and not yet answered.
  defp in_turn(%{harness: harness}, _binding, %{"t" => "start"}) when harness != :none,
    do: {:error, :running}

  defp in_turn(_state, binding, %{"t" => "start", "gen" => gen}),
    do: if(gen == binding.generation, do: :ok, else: {:error, :not_this_generation})

  defp in_turn(%{harness: harness}, _binding, _delivery) when harness != :started,
    do: {:error, :not_started}

  defp in_turn(_state, binding, %{"t" => t, "work" => work}) when t in ["work", "post"],
    do: if(work == binding.turn_id, do: :ok, else: {:error, :not_this_work})

  defp in_turn(state, binding, %{"t" => "answer", "ask" => ask}) do
    case state.asks do
      %{^ask => work} when work == binding.turn_id -> :ok
      _not_shown_answered_or_another_work -> {:error, :not_this_work}
    end
  end

  defp in_turn(state, binding, %{"t" => "reply", "question" => question} = reply) do
    case state.questions do
      %{^question => %{work: work} = asked} when work == binding.turn_id ->
        cond do
          replies?(asked, reply) -> :ok
          reply["outcome"] == "submitted" -> {:error, :unfit}
          true -> {:error, :not_offered}
        end

      _not_shown_replied_or_another_work ->
        {:error, :not_this_work}
    end
  end

  defp in_turn(_state, _binding, _not_a_delivery), do: {:error, :unreadable}

  # What a question allows a reply to say: one of its options, a form that
  # fits its fields, or a decline where its program documents one.
  defp asked(event) do
    %{
      work: Map.get(event, "work"),
      options: Enum.map(Map.get(event, "options", []), & &1["id"]),
      fields: Map.new(get_in(event, ["form", "fields"]) || [], &{&1["name"], &1}),
      decline: event["decline"] == true
    }
  end

  defp replies?(asked, %{"outcome" => "chosen", "choice" => choice}), do: choice in asked.options
  defp replies?(asked, %{"outcome" => "declined"}), do: asked.decline

  defp replies?(%{fields: fields}, %{"outcome" => "submitted", "form" => form})
       when fields != %{},
       do:
         Enum.all?(form, fn {name, value} -> value?(fields[name], value) end) and
           Enum.all?(fields, fn {name, field} ->
             field["required"] != true or is_map_key(form, name)
           end)

  defp replies?(_asked, _reply), do: false

  # A form's value as its field takes it, within the limits its program
  # documents: a string of its length and format, a number or an integer
  # from its least to its most, a boolean, one of its options (or the
  # person's words where it takes them), or a list of its options for an
  # `enums`, as many as it allows. This is the one place a reply's values
  # are checked.
  defp value?(nil, _value), do: false

  defp value?(%{"type" => "string"} = field, value) when is_binary(value),
    do:
      within?(field, "min_length", "max_length", length(String.codepoints(value))) and
        Wire.format?(field["format"], value)

  defp value?(%{"type" => "number"} = field, value) when is_number(value),
    do: within?(field, "minimum", "maximum", value)

  defp value?(%{"type" => "integer"} = field, value) when is_integer(value),
    do: within?(field, "minimum", "maximum", value)

  defp value?(%{"type" => "boolean"}, value), do: is_boolean(value)

  defp value?(%{"type" => "enum"} = field, value),
    do: is_binary(value) and (field["other"] == true or value in option_values(field))

  defp value?(%{"type" => "enums"} = field, values),
    do:
      is_list(values) and values != [] and
        within?(field, "min_items", "max_items", length(values)) and
        Enum.all?(
          values,
          &(is_binary(&1) and (field["other"] == true or &1 in option_values(field)))
        )

  defp value?(_field, _value), do: false

  defp within?(field, least, most, n),
    do: (field[least] == nil or n >= field[least]) and (field[most] == nil or n <= field[most])

  defp option_values(field), do: Enum.map(field["options"] || [], & &1["value"])

  defp send_line(state, command, line) do
    case written_to(state, [line], false) do
      :ok -> {:reply, :ok, written(state, command)}
      {:ended, why, answer} -> {:stop, :normal, {:error, answer}, ended(state, why)}
    end
  end

  # `lines` written to the session, whose program is at rest after them where
  # `rests?` says so and at work otherwise (`Prima.LocusBackends`, "A program
  # that waits"). `{:ended, why, answer}` for a session that ends with it, as
  # its end is told and as the writer is.
  defp written_to(state, lines, rests?) do
    case Session.send(state.grant, state.session, lines, @write_ms, rests?) do
      {:ok, :running} ->
        :ok

      # The service answers ended too for a write that failed part way.
      {:ok, :ended} ->
        {:ended, :interrupted, :uncertain}

      # Memory ended the process, the write among what it may have taken:
      # the writer is told the cause itself, since it hears this answer
      # before the end its holder tells.
      {:ok, {:ended_by, _cause} = ended_by} ->
        {:ended, ended_by, ended_by}

      {:error, {:refused, :stale_boot, _boot}} ->
        {:ended, :restarted, :ended}

      {:error, {:refused, code, _boot}} when code in @gone ->
        {:ended, exited(state), :ended}

      {:error, reason} ->
        if uncertain?(reason),
          do: {:ended, :interrupted, :uncertain},
          else: {:ended, exited(state), :not_written}
    end
  end

  # A send whose answer did not arrive, did not read, or says the service
  # failed inside, may follow its writing.
  defp uncertain?(reason) when reason in @uncertain, do: true
  defp uncertain?({:unreadable, _error}), do: true
  defp uncertain?({:refused, :internal, _boot}), do: true
  defp uncertain?(_refused_before_writing), do: false

  defp written(state, %{"t" => "start"} = command),
    do: %{
      state
      | outstanding: {"start", nil},
        harness: :starting,
        generation: command["gen"],
        opening: opening(command)
    }

  defp written(state, %{"t" => "answer", "id" => id, "ask" => ask}),
    do: %{state | outstanding: {"answer", id}, asks: Map.delete(state.asks, ask)}

  # A reply is written once: its question leaves at the write, so no
  # second is ever written for it, whatever came of the first.
  defp written(state, %{"t" => "reply", "id" => id, "question" => question}),
    do: %{state | outstanding: {"reply", id}, questions: Map.delete(state.questions, question)}

  # A work or a post takes what the program began by itself.
  defp written(state, %{"t" => t, "id" => id}),
    do: %{state | outstanding: {t, id}, woke: nil}

  # The driver's process ended: why, when its `ending` said.
  defp exited(%{ending: nil}), do: :exited
  defp exited(%{ending: why}), do: {:exited, why}

  # The attendant is told once how the session ended, and so is the keeper,
  # whichever has it now.
  defp ended(%{keeper: {_keeper, watch}} = state, reason) do
    Process.demonitor(watch, [:flush])
    ended(%{told(state, {:ended, reason}) | keeper: nil}, reason)
  end

  defp ended(%{attendant: pid} = state, reason) when is_pid(pid) do
    send(pid, {__MODULE__, state.ref, {:ended, reason}})
    %{state | attendant: nil}
  end

  defp ended(%{once: %{} = once} = state, :row_changed),
    do: %{state | once: Map.put(once, :row_changed, true)}

  defp ended(%{wait: wait} = state, reason)
       when wait != nil and
              reason not in [:changed, :forgotten, :row_changed, :closed, :outlasted] do
    Logger.info("[Opus.Brain] a program that waited for its next turn ended: #{inspect(reason)}")
    state
  end

  defp ended(state, _reason), do: state
end
