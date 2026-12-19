# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Attempt do
  @moduledoc """
  One process per open execution attempt, holding what CYFR keeps of a
  run between its admission and its terminal write. The attempt's runner
  reaches it only through host calls (`Opus.Host`), which verify
  the call before they reach here.

  `Opus.Admission` opens it once the run's row is admitted,
  registered under the execution's id (with the attempt id as its value)
  in `Opus.Attempt.Registry` and supervised by
  `Opus.Attempt.Supervisor`. The process that opens it is its waiter
  (`Opus.Dispatch`, which waits for its answer) until it hands the attempt
  to the runner that claimed it (`hand_over/1`), as a reagent's child run
  in its parent's runner is handed over. It holds:

  - the close state (`Opus.Close`): the admitted row, the
    admission context and the node's limits, which only this process
    closes the run with;
  - the claim: the runner that attached (`attach/2`) and the nonces its
    calls have presented;
  - the masking set: every field value and OAuth access token it
    dispenses, and every value CYFR attached to a request of its guest's
    (`{:attached, value}`), so a value handed over or attached once masks
    every later event, output and failure message;
  - the numbers of its guarded calls, each bound to its call, told once its
    line is answered, and spent at
    the decision that admits the call's effect (`call/4`);
  - the run's emitter (`Opus.Emit`): its stream, the root whose
    emit budget it draws on, the authority its events are attributed by,
    and the text it holds back;
  - the context a guest's calls run in (the admission context on the guest
    plane), the node's reference, the need its edge was reached through
    and its limits;
  - what its guest's children and catalog tools are decided under
    (`Opus.Host.Children`): the run's authority, its root, the
    declared needs and activation digest the resolver gave its reagent;
  - what its assignment is signed from, so a child admitted under a key
    its runner minted is handed to that runner again (`admitted/3`);
  - the worker service the run is dispatched to (its
    `t:Prima.WorkerAPI.endpoint/0` and boot id) and the digest of the
    reagent its runner runs;
  - what the run holds while it is open: its execution slot
    (`take_slot/3`), and, for a child, the invoke-budget slot its
    waiter charged (taken over from the waiter) and its charge row.

  Its calls are serialized, so a token is either in the masking set before
  the run closes or is never dispensed, and a close waits for an emit in
  flight. A close sends the emitter's held text, masked, then runs
  `Opus.Close` in this process with the full set, gives back what
  the run held, tells the waiter the result, answers the runner and stops.

  ## The execution slot

  `Prima.Slots.acquire/4` blocks its caller for as long as the run is
  queued, so the attempt does not call it: a slot holder, a process linked
  to the attempt, waits for the slot and then holds it for the attempt,
  and the attempt answers `take_slot/3` when the holder reports. While its
  run is queued the attempt therefore hears everything it hears at any
  other time: its waiter's exit, a row that ended (`stop_ended/2`,
  `stop_unclosed/3`), its owner check and its supervisor's stop. Whatever
  stops the attempt ends the holder, and `Prima.Slots` takes a dead process
  out of its queue or takes its slot back, whichever it had, so the slot
  goes back once on every path and a run that leaves its wait never takes
  one.

  A slot is waited for, and a granted one kept, only by a run that is
  still live. The attempt reads its row before it waits, so a row that
  ended before the attempt was registered is seen, and again when the
  holder reports the grant, where one whose row ended while it waited
  stops: `take_slot/3` answers `:ok` only for a run whose start may
  follow. A row that ends after that answer is told to the attempt by
  whoever ended it (`stop_ended/2`), and the claim its runner's attach
  needs (`Arca.ExecutionAttempts.claim/4`) is refused by the row itself.

  ## Stopping

  A run whose runner was not started is closed failed (`refuse/2`), as is
  one whose runner ended before it took it (`stop_unclosed/3`); one
  whose runner attached is never refused, since the start it answers for
  happened.

  It stops without closing the run, sending nothing it held and giving
  back what the run held, when a call finds the attempt no longer holds its
  row (another attempt took it over, it was cancelled or it lapsed), when
  its row was ended before a runner attached (`stop_ended/2`), when
  its row lapsed (`stop_unclosed/3`), and when its waiter exits. A
  waiter that exits kills the run: the attempt asks its worker service to
  kill the runner (`c:Prima.WorkerAPI.kill/1`), unless the run is still
  waiting for its slot and so has none, counts a kill of a runner
  that had attached against the athanor (`note_unreaped/3`), and lapses
  its row (`Opus.Lapse`). A waiter whose attempt stops without closing
  closes the run lost (`Opus.Close.lost/1`), which writes nothing
  over a row the attempt no longer holds. An attempt handed to its runner
  has no waiter: it is registered under its execution's id in
  `Opus.Registry` as dispatched to its worker service, its own end of an
  ended row kills its run through that worker service, and the worker
  service's report of its runner's end (`stop_unclosed/3`) stops it. That report names every attempt the
  worker service assigned the runner, a child cancelled inside it
  included, so it is the one signal that stops an attempt whose runner
  attached.

  A runner that ended on its own is the one stop the attempt closes the
  run for: the worker service reports that runner's exit
  (`stop_unclosed/3` naming it), nothing of the run is running any more,
  and no caller asked for a kill (`stop_ended/2`), so the attempt closes
  the run lost itself and tells its waiter the result. The waiter then
  neither kills a runner the worker service already reported ended nor
  counts that kill against the athanor: a crash, a memory kill or a
  deadline the worker service enforced costs the tenant no unreaped kill
  it did not earn. A run whose row another's write ended is not closed by
  the attempt: it answered its waiter when it heard of that end, and its
  own kill was counted then.

  A stop by its supervisor runs to the end: a waiter already gone is
  reacted to as above, whether or not its exit was handled yet, and what
  the run held goes back. An attempt killed outright takes its slot holder
  with it, so its execution slot or its place in the queue goes back
  through the slots' monitor, its invoke-budget slot through its guard's,
  and its charge row through the reservation sweep.

  ## A row another's write ended

  A run's row is ended under its attempt by a cancel, a lapse or its
  parent's end, which settles it in its own transaction
  (`Arca.Execution.settle_descendants!/2`). The attempt owns what follows
  for itself: whoever ended the row tells it (`stop_ended/2`), and its own
  check reads its row each second and acts at the second reading that
  finds it ended, so a closer that died after its commit leaves nothing
  held. The second reading leaves a living closer its usual time to tell
  the attempt; it is a delay, not an order, and a waiter the check answers
  first finds its run, and an Aqua worker its turn, already ended. One
  path decides, however the attempt hears. An attempt no runner attached
  to stops and gives back what the run held, its place in the queue or
  its slot among it; its
  waiter answers the row and kills a runner its start may have reached,
  once that start has answered. One whose runner attached asks its worker
  service to kill what runs the run (`c:Prima.WorkerAPI.kill/1`), once,
  and counts a kill that found a runner against the athanor
  (`note_unreaped/3`); it gives back its invoke-budget slot and charge
  row; and it answers its waiter, if it has one, as the row stands
  (`Opus.Close.lost/1`, which writes nothing over an ended row), so the
  waiter neither writes nor kills. It stops at once when its worker
  service holds nothing of the run (a child admitted for a runner that
  never learned of it), and otherwise at the report of that runner's end
  (`stop_unclosed/3`), since its execution slot counts work the runner may
  still be doing. A kill its worker service did not answer is asked again
  at the next check.

  ## An opening that no longer acts

  An attempt acts for the opening its admission verified, `:activation`
  (`Opus.Admission` reads it once and the admission's transaction checks
  it), and writes only while that opening acts
  (`Arca.ControlPlane.owner?/1`): an attempt
  outlives nothing of its opening, a reopening included. Once it does not
  act, the attempt stops without closing its run and gives back what the
  run held: at its next call, before any close would write, and within a
  second on its own. It
  unseals nothing, dispenses nothing and lapses nothing, and its waiter's
  lost close writes nothing (`Opus.Close.lost/1`); the rows are
  the holder's to settle.

  ## The grant

  An attempt holds the grant its run was admitted under
  (`Prima.ExecutionGrant`), which its row stores. Every effect a call asks
  for is admitted only while that grant stands
  (`Sanctum.ExecutionStanding.verify/2`), checked in the same transaction
  as the row's hold. The effects that write no row are checked in a
  read transaction that takes no write lock
  (`Arca.Repo.read_transaction/1`): a storage read, list or exists and a
  storage operation's checks, an artifact fetch, `take_rate` — the
  checkpoint of every HTTP request and stream the guest opens, whatever
  its rate — a question's or a line's check (`{:question, nil}`,
  `{:line, ...}`), whose question `Sanctum.Questions` records in a
  transaction of its own, a number's spend, and the masking of a value
  attached to a request (`{:attached, value}`). Every other effect is
  checked in a locking transaction (`Arca.Repo.locking_transaction/2`):
  attach, a keyed child's re-handed fields (`admitted/3`), `complete`,
  `push_deltas`, `oauth_token`, a secret's disclosure, storage writes,
  appends and deletes, denials, children and catalog tools. A
  call under a grant that no longer stands (its athanor was archived,
  whether or not anyone heard) is `lost` and stops the attempt without
  closing its run; one whose standing cannot be read is `unavailable` and
  does nothing. `fail` retires the run and needs only its hold. The
  emitter's held text is published at a close only while the grant still
  stands, and dropped otherwise.

  ## What it shows

  Its status (`:sys.get_status/1`) and a crash report of it show the
  attempt's identity and claim, never the masking set, the emitter's held
  text or what its last call carried.
  """

  use Prima.InstanceParticipant
  use GenServer, restart: :temporary

  require Logger

  alias Prima.Authority
  alias Prima.Delta
  alias Opus.{Close, Emit, Host, Lapse, StepSpans}
  alias Prima.Outcome
  alias Prima.SecretMasker
  alias Prima.Slots
  alias Sanctum.Context

  @registry __MODULE__.Registry
  @supervisor __MODULE__.Supervisor
  @slots Opus.Slots

  # A provider name is guest input that reaches a telemetry tag and a log
  # line; a real one is a short identifier.
  @provider_max 128

  # How long a presented nonce is remembered: twice the window a host call's
  # timestamp must fall within, so a replay inside that window is refused.
  @nonce_ttl_ms 60_000

  @owner_check_ms 1_000
  # A root's asks a minute in this BEAM, shared by every run under it.
  @asks_per_window 60
  @ask_window_ms 60_000

  @redacted "[REDACTED]"
  @untaken "the execution worker's runner ended before it took the run, so nothing ran"

  @derive {Inspect,
           only: [
             :execution_id,
             :attempt,
             :fence,
             :entry_ref,
             :claimed_by,
             :service_id,
             :boot_id
           ]}
  @enforce_keys [
    :execution_id,
    :attempt,
    :fence,
    :ctx,
    :authority,
    :entry_ref,
    :limits,
    :emit,
    :close,
    :owner,
    :waiter
  ]
  defstruct @enforce_keys ++
              [
                :need,
                # The person's own entry the run names, or nil
                # (`t:Prima.HostAPI.connection/0`).
                :connection,
                :root_execution_id,
                :call_id,
                :activation_digest,
                :claimed_by,
                :worker,
                :service_id,
                :boot_id,
                :deadline,
                :digest,
                :slot,
                :charge,
                :assignment,
                :grant,
                :run_deadline,
                :release_digest,
                # The opening it was started under, the one it acts for.
                :activation,
                declared_needs: [],
                held_invoke: nil,
                runner_killed: false,
                ended_seen: false,
                disclosed: false,
                # Whether its guest reached for a child or a catalog tool.
                reached: false,
                dispensed: [],
                attached: [],
                numbers: %{},
                nonces: %{}
              ]

  @typedoc "A verified host call (`Prima.HostAPI.caller/0`)."
  @type caller :: Prima.HostAPI.caller()

  @typedoc "An operation a runner calls on its attempt once it has attached."
  @type op ::
          :chain
          | {:chain, :reach}
          | {:complete, Outcome.t()}
          | {:fail, Outcome.t()}
          | {:push_deltas, [Delta.t()]}
          | {:oauth_token, pos_integer(), call(), Host.Question.credential()}
          | {:take_rate, String.t()}
          | {:attached, String.t()}
          | {:question, nil}
          | {:line, pos_integer(), call(), Host.Question.line_request()}
          | {:spend, pos_integer(), call()}
          | {:secret, pos_integer(), call(), Host.Question.credential(), String.t()}
          | {:guarded, pos_integer(), call(), Host.Storage.op()}
          | Host.Storage.op()

  @typedoc """
  A guarded call as its number binds it: its operation and the digest of
  its request's stable members (`Opus.Host.call_digest/2`).
  """
  @type call :: {atom(), String.t()}

  @typedoc """
  What a run's guest's children, catalog tools and attached requests are
  decided under: the context its guest's calls run in, the run's
  authority, whether a credential was disclosed to it (a field or a token
  dispensed to it; once true it stays true, and
  `Prima.Authority.credential_holder?/1` reads it), its
  reagent's reference, its root, the admission decision
  its row was started under (`call_id`, the parent call of every call its
  guest makes; nil when none was recorded), the declared needs and
  activation digest the resolver gave its reagent, the endpoint of the
  worker service it runs on, its subtree deadline, its node's limits and
  its record as admitted, which names the visitor of a visit's run
  (`Opus.Record.visitor/1`).
  """
  @type chain :: %{
          ctx: Context.t(),
          authority: Authority.t(),
          disclosed: boolean(),
          entry_ref: String.t(),
          root_execution_id: String.t(),
          call_id: String.t() | nil,
          declared_needs: [String.t()],
          activation_digest: String.t() | nil,
          worker: Prima.WorkerAPI.endpoint(),
          deadline: non_neg_integer() | nil,
          limits: Prima.Limits.t(),
          record: Opus.Record.t()
        }

  @typedoc """
  What a run's ask is decided under (`Opus.Host.Question`): the context
  its calls run in, its execution, attempt and root, its reagent's
  reference and the release digest admitted for it, its deadline, fixed when
  the attempt answered its runner's attach, and its record as admitted,
  which names its caller (`Opus.Record.caller/1`). With the ask's texts, also
  the summary and the operation masked with the attempt's masking set,
  whether anything was masked, and the root's ask allowance: `:ok`, or
  `{:retry_after_ms, ms}` when it has no room.
  """
  @type question :: %{
          required(:ctx) => Context.t(),
          required(:execution_id) => String.t(),
          required(:attempt) => String.t(),
          required(:root_execution_id) => String.t(),
          required(:entry_ref) => String.t(),
          required(:release_digest) => String.t() | nil,
          required(:deadline) => DateTime.t() | nil,
          required(:record) => Opus.Record.t(),
          optional(:summary) => String.t(),
          optional(:operation) => String.t(),
          optional(:masked) => boolean(),
          optional(:allowance) => :ok | {:retry_after_ms, pos_integer()}
        }

  @doc """
  Open the attempt of an admitted execution. The calling process is its
  waiter, and the attempt stops when it exits.

  Required options: `:execution_id`, `:attempt` (the attempt id that owns
  the row), `:ctx` (the admission context), `:authority`, `:entry_ref`
  (the node's reference, which keys its `oauth:` rate), `:close` (the
  run's close state) and `:worker` (the `t:Prima.WorkerAPI.endpoint/0` of
  the worker service the run is dispatched to). The attempt runs at fence
  1, the fence its row opens at (`Arca.ExecutionAttempts`). Optional:
  `:need` (the need its edge was reached through), `:connection` (the
  person's own entry the run names, which a credential line uses where it
  fits, or nil), `:limits` (default the
  authority's node limits), `:stream_id` (the stream its guest's events go
  on, default the execution's), `:budget_id` (the root whose emit budget they draw on,
  default the execution's), `:root_execution_id` (default the execution's),
  `:call_id` (the admission decision the row was started under, as the row
  records it), `:declared_needs` (default `[]`) and `:activation_digest` (the
  resolver's, for its guest's children), `:step_spans`, `:service_id` and
  `:boot_id` (the id and the boot of that worker service), `:activation`
  (the opening its admission verified, which it acts for; with none it
  acts for nothing and stops at its first check), `:deadline` (the
  run's subtree deadline in Unix ms, which caps its children's), `:digest` (the digest of the
  reagent's artifact, which the runner fetches), `:release_digest` (the
  release admission selected that artifact from, in the registry's
  `sha256:` spelling, which a question the run asks is bound to, root or
  child, however it was dispatched), `:held_invoke` (the key of a charged
  invoke-budget slot of the authority's budget the waiter holds, which the
  attempt takes over), `:charge` (the charge row that
  slot holds, `%{id: charge_id}`) and `:assignment` (what the run's
  assignment is signed from, `t:Opus.Assignments.admitted/0`,
  which `admitted/3` answers to the runner holding the claim), `:grant`
  (the `Prima.ExecutionGrant` the run was admitted under; without one,
  every effect is refused).

  Answers `{:error, {:already_started, pid}}` when the execution already
  has an open attempt, and `{:error, :closing}` when the context's opening
  is closing, whose gate refuses the attempt a ticket (`Cyfr.Instances.Gate`):
  nothing starts.
  """
  @spec open(keyword()) :: {:ok, pid()} | {:error, term()}
  def open(opts) when is_list(opts) do
    opts =
      Keyword.merge(opts,
        owner: self(),
        callers: [self() | Process.get(:"$callers", [])],
        logger: Prima.LoggerContext.capture()
      )

    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, opts}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:shutdown, :closing}} -> {:error, :closing}
      {:error, {:shutdown, :closed}} -> {:error, :control_plane_lost}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The key `instance`'s `local` id is registered under in Opus's process
  registries (`Opus.Registry`, `Opus.Attempt.Registry`,
  `Opus.Brain.Registry`, `Opus.Browser.Registry`): the CYFR's id beside
  its local id, so two CYFRs holding the same local id hold two entries.
  The entry's value still carries the instance, whose activation decides
  whether a lookup of another opening of the same CYFR finds it.
  """
  @spec registry_key(Prima.Instance.t(), term()) :: {Prima.Instance.id(), term()}
  def registry_key(%Prima.Instance{id: id}, local), do: {id, local}

  @doc """
  The key `instance`'s athanor `athanor_id` holds execution slots under in
  `Opus.Slots`: the machine's one set of slots, counted per athanor of
  each CYFR (§2.13 of the hosting plan), so two CYFRs' athanors of one id
  are two keys.
  """
  @spec slot_key(Prima.Instance.t(), String.t() | nil) :: {Prima.Instance.id(), String.t()} | nil
  def slot_key(%Prima.Instance{}, nil), do: nil

  def slot_key(%Prima.Instance{id: id}, athanor_id) when is_binary(athanor_id),
    do: {id, athanor_id}

  @doc false
  # The registration's value carries the opening the attempt acts in (its
  # admission context's), so a lookup answers only for its own.
  def start_link(opts) do
    %Context{instance: %Prima.Instance{} = instance} = Keyword.fetch!(opts, :ctx)
    value = {instance, opts[:attempt]}
    key = registry_key(instance, Keyword.fetch!(opts, :execution_id))
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {@registry, key, value}})
  end

  @doc """
  The process of the open attempt of `execution_id` in `instance`, or nil:
  an attempt of another CYFR, or of another opening of this one, is none.
  """
  @spec whereis(Prima.Instance.t(), String.t()) :: pid() | nil
  def whereis(%Prima.Instance{} = instance, execution_id) when is_binary(execution_id) do
    case Registry.lookup(@registry, registry_key(instance, execution_id)) do
      [{pid, {registered, _attempt}}] -> if Prima.Instance.same?(registered, instance), do: pid
      [] -> nil
    end
  end

  @doc """
  Take the run's execution slot of `class` for this attempt, keyed by its
  athanor, waiting at most `timeout` ms (`Prima.Slots.acquire/4` on
  `Opus.Slots`, in the attempt's slot holder). Answers `:ok`
  when the attempt holds the slot and its row, read once the slot was
  granted, is still its to run: the caller may start the run. A refusal
  closes the run failed with the refusal's sentence
  (`Prima.Slots.refusal/1`) and answers `:closed`, as does a row that
  cannot be read. An attempt whose row had ended when it was asked, that
  stops while the run is queued, or whose row ended by the time the slot
  was granted, answers `:closed` without closing the run, and holds no
  slot.
  """
  @spec take_slot(pid(), Slots.class(), timeout()) :: :ok | :closed
  def take_slot(pid, class, timeout) when is_pid(pid) do
    GenServer.call(pid, {:take_slot, class, timeout}, :infinity)
  catch
    :exit, _reason -> :closed
  end

  @doc """
  Tell the open attempt of `execution_id`, if there is one, that its row
  was ended by the caller (a cancel, its parent's end). Nothing is
  waited for: whoever ends a row is never held up by what its attempt is
  doing.

  The row decides, not the caller: the attempt re-reads it, and one whose
  row ended does what the moduledoc's "A row another's write ended" says.
  This is the faster way to what the attempt's own check does within a
  second. One whose row is still live, or cannot be read, is left as it
  is; a queued one re-reads its row when its slot is granted, and the
  check reads it again.
  """
  @spec stop_ended(Prima.Instance.t(), String.t()) :: :ok
  def stop_ended(%Prima.Instance{} = instance, execution_id) when is_binary(execution_id) do
    case whereis(instance, execution_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, :stop_ended)
    end
  end

  @doc """
  Close the run of the attempt `pid` failed with `sentence`, for a run
  whose runner was not started, and stop; the waiter hears the result.
  Answers `:closed`, or `:attached` when a runner has attached: the run
  was started, and it is left to that runner.
  """
  @spec refuse(pid(), String.t()) :: :closed | :attached
  def refuse(pid, sentence) when is_pid(pid) and is_binary(sentence) do
    GenServer.call(pid, {:refuse, sentence}, :infinity)
  catch
    :exit, _reason -> :closed
  end

  @doc """
  Close the run of the attempt `pid` failed with `sentence`, kept under
  the refusal class `class`, and stop, whether or not a runner has
  attached: the runner that claimed it gives it back
  (`c:Prima.HostAPI.release_child/2`), which `Opus.Host` verifies before
  calling, or a child's stop ends its root with the class it stopped with
  (`Opus.Close.fail/4`). Answers `:closed`.
  """
  @spec release(pid(), String.t(), Prima.Refusal.class()) :: :closed
  def release(pid, sentence, class) when is_pid(pid) and is_binary(sentence) and is_atom(class) do
    GenServer.call(pid, {:release, sentence, class}, :infinity)
  catch
    :exit, _reason -> :closed
  end

  @doc """
  Hand the attempt `pid`, attached by the runner that claimed it, from its
  waiter to that runner: the calling process, its waiter, stops waiting and
  the attempt is registered under its execution's id in
  `Opus.Registry` as dispatched to its worker service. Answers
  `:ok`, or `{:error, :lost}` when the attempt is not attached, is not the
  caller's to hand over, or has stopped.
  """
  @spec hand_over(pid()) :: :ok | {:error, :lost}
  def hand_over(pid) when is_pid(pid) do
    GenServer.call(pid, :hand_over, :infinity)
  catch
    :exit, _reason -> {:error, :lost}
  end

  @doc """
  Attach the caller's runner, whose claim on the attempt row is written
  (`Arca.ExecutionAttempts.claim/4`), and answer an empty map: a run is
  handed no credential at attach. A field of an entry reaches its guest
  only through `secret_get` and a token through `oauth_token`, each once
  its line is answered (`call/4`), and a value CYFR attaches to a request
  never reaches it.

  The first attach marks the guest's start on the run's clock
  (`Opus.StepSpans.guest_started/1`). An attach by the runner already
  attached answers the same; one by any other runner is `:replayed`. A
  caller naming another attempt, fence or worker service, or an attempt
  that is not open, is `:lost`.
  """
  @spec attach(Prima.Instance.t(), String.t(), caller()) ::
          {:ok, %{}} | {:error, :lost | :replayed}
  def attach(%Prima.Instance{} = instance, execution_id, caller)
      when is_binary(execution_id) and is_map(caller) do
    call(instance, execution_id, {:attach, caller})
  end

  @doc """
  Run `op` for the caller's runner. Before it runs, the caller must be the
  attached runner at this attempt, fence and worker service, its nonce must
  not have been
  presented before, and the attempt row must still be held by it
  (`Arca.ExecutionAttempts.held?/4`). A caller that fails the first two is
  `:lost`; a row no longer held stops the attempt and is `:ended` when
  another write ended it under the caller's claim (`ended?/2`), else
  `:lost`; a store that cannot answer is `:unavailable`.

  - `:chain` answers what the run's guest's children and catalog tools are
    decided under (`t:chain/0`). Before it does, the row must also be live
    (`Arca.ExecutionAttempts.live?/4`): a row with a cancel asked of it, or
    whose execution is no longer running, is `:lost` without stopping the
    attempt. `{:chain, :reach}` answers the same for a child or a catalog
    tool the guest asks to run, and keeps that it did: what either does has
    no number here, so a run that reached for one is never closed as only
    waiting at a question. An egress pin, an attached fetch and a credential
    read `:chain` and are told by their numbers.
  - `{:question, nil}` answers what a run's ask is decided under
    (`t:question/0`), under the same live row `:chain` needs, checked in
    a read transaction, so the host can check the attempt is live around
    a wait.
  - `{:line, ask_no, call, request}` binds the number `ask_no` at its
    first sight to `call`, the guarded call's operation and digest, and
    decides `request`'s line through `Opus.Host.Question.decide/3`, its
    texts masked with the attempt's set: `{:ok, decision}`
    (`t:Opus.Host.Question.decision/0`), or `{:error, :call_mismatch}`
    for a number bound to another call and `{:error, :spent}` for a spent
    one. A guest's ask (`call` naming `:question_ask`) takes one ask from
    the root's allowance (`Prima.RateLimiter`, #{@asks_per_window} a
    minute under every run of the root in this BEAM) at the number's
    first sight, and with no room answers `{:ok, {:retry_after_ms, ms}}`
    and binds nothing. A line no answer covers in an unwatched run
    (`:left`) closes the run failed with the reason `asked` and answers
    `{:error, :asked}`.
  - `{:spend, ask_no, call}` spends the bound number, once: `:ok`, then
    `{:error, :spent}`.
  - `{:guarded, ask_no, call, op}` spends the bound number and runs `op`,
    a storage operation, in the same step.
  - `{:secret, ask_no, call, credential, field}` spends the bound number,
    reads `field` from the entry the line chose (`Sanctum.VaultReader`),
    adds its value to the masking set and marks the run as holding a
    readable credential (`t:chain/0`'s `disclosed`), all before it
    answers `{:ok, value}`.
  - `{:complete, outcome}` closes the run with the outcome's output:
    `{:ok, masked_output}`, or `{:error, {:failed, message}}` when the close
    recorded a failure instead.
  - `{:fail, outcome}` closes the run failed with the outcome's error:
    `{:ok, message}`, the failure as the close recorded it, masked. An
    `abandoned` outcome is first counted against the athanor as a kill
    whose native work may still run (`note_unreaped/3`), unless the run,
    or a child it waited for, waited at a question, where no guest was
    computing, and closes
    uncertain (`Opus.Close.abandoned/3`): what the run did is not known.
    A root whose time ended while a guarded call of its waited at its
    question, and nothing else of it is in doubt, closes as that
    (`Opus.Close.unanswered/2`): the call's number was never spent, and
    no post of it is admitted after this one.
  - `{:push_deltas, deltas}` emits each delta's event on the attempt's
    stream, masked with its set: `{:ok, replies}`, one reply per delta, the
    JSON a guest's `emit` returns. A delta naming another attempt is
    refused in its reply.
  - `{:oauth_token, ask_no, call, credential}` spends the bound number
    and dispenses a token from the entry the line chose, charged to the
    node's `oauth:` rate and added to the masking set before it is
    answered, and from then on the run holds a readable credential
    (`t:chain/0`'s `disclosed`): `{:ok, token}`, or
    `{:error, {:guest_error, "oauth_error", sentence}}` naming the shape of
    what went wrong, never the material involved.
  - `{:take_rate, bucket}` takes one request from the node's consented rate
    for `bucket`, which must be `"http:"` followed by the node's reference:
    `:ok`, or `{:error, {:guest_error, "rate_limited", sentence}}`.
  - `{:attached, value}` joins a value CYFR attaches to its guest's request
    (`Opus.Host.AttachedFetch`) to the masking set before the request
    is made, for the rest of the attempt: `:ok`.
  - `{:storage_check, op, args}` runs a storage operation's checks alone
    and answers the declared entry its path falls under.
  - `{:storage, op, args}`, `{:fetch_artifact, digest}` and
    `{:record_denial, denial}` run as `Opus.Host.Storage.run/2`
    answers them, in the attempt's context, under its edge and limits, for
    its reagent. A storage write records its intent, runs the store call
    outside any transaction and settles the intent against the same hold
    (`Arca.ExecutionAttempts.while_held/6`): one the attempt does not hold
    its row for is answered as a row no longer held is, touches nothing
    and stops the attempt, and one whose hold ended while the store call
    was in flight, or whose store could not say what it did, is
    `:unanswered`: never answered as written and never as refused, so the
    guest meets `cyfr:host`'s own `uncertain`.

  An outcome or delta naming another attempt than the caller's is refused
  without closing anything.
  """
  @spec call(Prima.Instance.t(), String.t(), caller(), op()) :: term()
  def call(%Prima.Instance{} = instance, execution_id, caller, op)
      when is_binary(execution_id) and is_map(caller) do
    case whereis(instance, execution_id) do
      nil -> {:error, gone(instance, caller)}
      pid -> GenServer.call(pid, {:call, caller, op}, :infinity)
    end
  catch
    # No process holds the attempt here: its row ended under the caller's
    # claim (`ended?/2`), or the claim is gone.
    :exit, _reason -> {:error, gone(instance, caller)}
  end

  @typedoc """
  Who holds an attempt: the worker service it was dispatched to (nil when
  the control plane holds it), that service's boot, and the runner that
  claimed it (nil to match any). `assigned?` is set by a report that is the
  worker service's own word that it gave that runner the attempt,
  `refusal` by one whose keeper refused that runner after the start was
  answered: the refusal's code (`Prima.WorkerAPI.runner_refusal/1`), and
  `memory` by one whose runner the kernel ended for memory: the limit
  that ended it.
  """
  @type holder :: %{
          required(:service_id) => String.t() | nil,
          required(:boot_id) => String.t(),
          required(:runner) => String.t() | nil,
          optional(:assigned?) => boolean(),
          optional(:refusal) => String.t() | nil,
          optional(:memory) => Prima.HostAPI.memory_end()
        }

  @terminal_attempt_states Prima.ExecutionState.terminal_attempt_states()

  @doc """
  Whether another write already ended the attempt a host call's verified
  header names, in `instance`, while its runner held it: the attempt's row is terminal
  (`Prima.ExecutionState.terminal_attempt_states/0`: a cancel, a lapse,
  its parent's close, or its own close), at the header's fence and claimed
  by the header's runner. `false` when the claim is gone (another fence,
  another runner, no such row) or the row still runs; `:unavailable` when
  the store cannot answer. The HostAPI answers such a call `ended`
  (`Prima.HostAPI`), and `lost` only when the claim is gone.
  """
  @spec ended?(Prima.Instance.t(), %{
          required(:athanor_id) => String.t(),
          required(:attempt) => String.t(),
          required(:fence) => pos_integer(),
          required(:runner) => String.t(),
          optional(atom()) => term()
        }) :: boolean() | :unavailable
  def ended?(%Prima.Instance{} = instance, %{
        athanor_id: athanor_id,
        attempt: attempt,
        fence: fence,
        runner: runner
      }) do
    case Arca.ExecutionAttempts.get(Prima.Actor.in_athanor(instance, athanor_id), attempt) do
      %{state: state, fence: ^fence, claimed_by: ^runner} ->
        state in @terminal_attempt_states

      {:error, _reason} ->
        :unavailable

      _gone ->
        false
    end
  end

  @doc """
  What the attempt of `execution_id` in `instance` was admitted with, for the runner
  that holds its claim to be handed it again: what its assignment is
  signed from (`t:Opus.Assignments.admitted/0`, the `:assignment`
  it was opened with). `holder` must
  name the runner that attached on the service and boot the attempt was
  dispatched to, and the row must still be live under it
  (`Arca.ExecutionAttempts.live?/4`): a child that ended, or one another
  runner holds, is `{:error, :lost}`; a store that cannot answer is
  `{:error, :unavailable}`.
  """
  @spec admitted(Prima.Instance.t(), String.t(), holder()) ::
          {:ok, %{assignment: Opus.Assignments.admitted()}}
          | {:error, :lost | :unavailable}
  def admitted(%Prima.Instance{} = instance, execution_id, %{runner: runner} = holder)
      when is_binary(execution_id) and is_binary(runner) do
    call(instance, execution_id, {:admitted, holder})
  end

  @doc """
  Stop the open attempt `attempt` of `instance` held by `holder`: its
  runner exited, or its row lapsed. An attempt held by another service,
  boot or runner, one of another CYFR or opening, or none open, is left
  alone.

  A `holder` naming a runner is a worker service's report of that runner's
  exit (`Opus.Host.runner_exited/2`), so nothing of the run is
  running any more. Unless a caller ended the row first and is killing what
  ran it (`stop_ended/2`), such an attempt closes the run lost
  (`Opus.Close.lost/2`), saying that it ran out of memory where the
  holder's `memory` names the limit that ended its runner
  (`Opus.Lapse.ended_for_memory/1`), and tells its waiter the result, which
  answers the row as the waiter's own lost close would and spares the run a
  kill of a runner already ended and the athanor its count. A holder naming
  no runner is a lapse, whose runner may still be running, and a row a
  caller ended is that caller's kill to count: each stops the attempt
  without closing the run, leaving it to its waiter's lost close.

  A holder that is `assigned?` also ends an attempt that has answered no
  attach: its runner ended before it took the run. This process alone
  answers an attach, and every effect needs that answer, so nothing of
  the run ran and an attach still on its way finds nothing to take. It
  closes the run failed, saying so, and why in CYFR's words for the code
  of the keeper's refusal of the runner, or answers the row as it stands
  if that ended.
  """
  @spec stop_unclosed(Prima.Instance.t(), String.t(), holder()) :: :ok
  def stop_unclosed(%Prima.Instance{} = instance, attempt, %{boot_id: boot_id} = holder)
      when is_binary(attempt) and is_binary(boot_id) do
    cyfr = instance.id

    held =
      Registry.select(@registry, [
        {{{cyfr, :_}, :"$1", {:"$2", attempt}}, [], [{{:"$1", :"$2"}}]}
      ])

    for {pid, registered} <- held, Prima.Instance.same?(registered, instance) do
      try do
        GenServer.call(pid, {:stop_unclosed, attempt, holder}, :infinity)
      catch
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  @doc """
  Count a kill of `instance`'s `execution_id` whose native work may still
  run against `tenant`'s execution slots (`Prima.Slots.note_unreaped/3`), and emit
  `[:cyfr, :opus, :execution, :unreaped_kill]` with the tenant's live
  count. From any process: a cancel runs in the canceller's, never the
  holder's, and the note is acknowledged before the kill it precedes. A
  nil tenant charges nobody; a kill the slots could not be told of is
  uncharged, and logged by execution.
  """
  @spec note_unreaped(Prima.Instance.t(), String.t() | nil, String.t()) :: :ok
  def note_unreaped(%Prima.Instance{}, nil, _execution_id), do: :ok

  def note_unreaped(%Prima.Instance{} = instance, tenant, execution_id) when is_binary(tenant) do
    case Slots.note_unreaped(@slots, slot_key(instance, tenant), execution_id) do
      {:ok, count} ->
        :telemetry.execute(
          [:cyfr, :opus, :execution, :unreaped_kill],
          %{system_time: System.system_time(), unreaped_count: count},
          %{tenant: tenant, execution_id: execution_id}
        )

      {:error, :unavailable} ->
        Logger.error(
          "[Opus.Attempt] unreaped kill of #{inspect(execution_id)} for tenant " <>
            "#{inspect(tenant)} is uncharged: the execution slots did not answer"
        )
    end

    :ok
  end

  defp call(instance, execution_id, message) do
    case whereis(instance, execution_id) do
      nil -> {:error, :lost}
      pid -> GenServer.call(pid, message, :infinity)
    end
  catch
    :exit, _reason -> {:error, :lost}
  end

  # ---------------------------------------------------------------------------
  # Server
  # ---------------------------------------------------------------------------

  # The attempt holds a ticket of its opening's gate for its whole life
  # (`Cyfr.Instances.Gate`), taken first, before `open/1` answers its
  # opener, whose own ticket is still out: no close counts the opening's
  # tickets between the two. A refused one starts nothing.
  @impl true
  def init(opts) do
    %Context{instance: instance} = Keyword.fetch!(opts, :ctx)

    case Cyfr.Instances.Gate.admit(instance) do
      {:ok, _ticket} -> start(opts)
      {:error, refusal} -> {:stop, {:shutdown, refusal}}
    end
  end

  defp start(opts) do
    # The opener's callers, so its database sandbox allowance covers the
    # writes and reads made here.
    Process.put(:"$callers", Keyword.fetch!(opts, :callers))
    Prima.LoggerContext.restore(Keyword.fetch!(opts, :logger))

    # Trapped, so a supervisor's stop runs `terminate/2` instead of cutting
    # off a reaction to the waiter partway.
    Process.flag(:trap_exit, true)

    execution_id = Keyword.fetch!(opts, :execution_id)
    authority = Keyword.fetch!(opts, :authority)
    ctx = Context.enter_guest(Keyword.fetch!(opts, :ctx))
    owner = Keyword.fetch!(opts, :owner)
    owner_ref = Process.monitor(owner)

    state = %__MODULE__{
      execution_id: execution_id,
      attempt: Keyword.fetch!(opts, :attempt),
      fence: 1,
      ctx: ctx,
      authority: authority,
      entry_ref: Keyword.fetch!(opts, :entry_ref),
      need: Keyword.get(opts, :need),
      connection: Keyword.get(opts, :connection),
      limits: Keyword.get_lazy(opts, :limits, fn -> Authority.limits(authority) end),
      emit:
        Emit.new(Keyword.get(opts, :stream_id, execution_id),
          ctx: ctx,
          authority: authority,
          budget_id: Keyword.get(opts, :budget_id, execution_id),
          step_spans: Keyword.get(opts, :step_spans)
        ),
      close: Keyword.fetch!(opts, :close),
      owner: owner_ref,
      waiter: owner,
      root_execution_id: Keyword.get(opts, :root_execution_id, execution_id),
      call_id: Keyword.get(opts, :call_id),
      declared_needs: Keyword.get(opts, :declared_needs, []),
      activation_digest: Keyword.get(opts, :activation_digest),
      release_digest: Keyword.get(opts, :release_digest),
      worker: Keyword.fetch!(opts, :worker),
      service_id: Keyword.get(opts, :service_id),
      boot_id: Keyword.get(opts, :boot_id),
      deadline: Keyword.get(opts, :deadline),
      digest: Keyword.get(opts, :digest),
      charge: Keyword.get(opts, :charge),
      assignment: Keyword.get(opts, :assignment),
      grant: Keyword.get(opts, :grant),
      held_invoke:
        take_over_invoke(ctx.instance, Keyword.get(opts, :held_invoke), authority, owner),
      activation: Keyword.get(opts, :activation)
    }

    Process.send_after(self(), :owner_check, @owner_check_ms)
    {:ok, state}
  end

  # The waiter holds the slot under the invoke-budget guard until here; a
  # waiter that died first had its slot given back already.
  defp take_over_invoke(instance, slot, authority, owner) when is_binary(slot) do
    if Sanctum.Authority.take_over_invoke(instance, authority, slot, owner) == :ok, do: slot
  end

  defp take_over_invoke(_instance, nil, _authority, _owner), do: nil

  # A row can end before its attempt is registered, where no `stop_ended/2`
  # finds it: a parent's end waits on the lock its child's admission
  # holds, and lands as that admission commits. So the row is read before
  # the wait as well as at the grant, and every row that ends later finds a
  # registered attempt to tell. A row that cannot be read here is read at
  # the grant.
  #
  # The call is answered when the slot holder reports (`handle_info/2`), or
  # by whatever stops the attempt first (`release_holds/1`).
  @impl true
  def handle_call({:take_slot, class, timeout}, from, %__MODULE__{slot: nil} = state) do
    if row_live(state) == false do
      {:stop, :normal, :closed, release_holds(state)}
    else
      holder = hold_slot(slot_key(state.ctx.instance, state.ctx.athanor_id), class, timeout)
      {:noreply, %{state | slot: {:waiting, holder, from}}}
    end
  end

  # A runner that attached was started: the answer its waiter lost, not the
  # start, and the run stays the runner's.
  def handle_call({:refuse, _sentence}, _from, %__MODULE__{claimed_by: runner} = state)
      when is_binary(runner),
      do: {:reply, :attached, state}

  def handle_call({:refuse, sentence}, _from, state), do: refuse_run(state, sentence)

  # A claimant's give-back closes the run whoever holds the claim.
  def handle_call({:release, sentence, class}, _from, state),
    do: refuse_run(state, sentence, class)

  # Only the waiter hands the attempt over, once a runner has attached, and
  # only to a worker service that can stop the run.
  def handle_call(:hand_over, {from, _tag}, %__MODULE__{waiter: from} = state)
      when is_binary(state.claimed_by) and is_map(state.worker) do
    case Registry.register(
           Opus.Registry,
           registry_key(state.ctx.instance, state.execution_id),
           {state.ctx.instance, {:dispatched, state.worker}}
         ) do
      {:ok, _owner} ->
        Process.demonitor(state.owner, [:flush])
        {:reply, :ok, %{state | owner: nil, waiter: nil}}

      {:error, {:already_registered, _holder}} ->
        {:reply, {:error, :lost}, state}
    end
  end

  def handle_call(:hand_over, _from, state), do: {:reply, {:error, :lost}, state}

  def handle_call({:attach, _caller} = message, _from, state), do: owned(message, state)

  def handle_call({:call, _caller, _op} = message, _from, state), do: owned(message, state)

  def handle_call({:admitted, holder}, _from, state) do
    held? =
      is_map(state.assignment) and state.claimed_by == holder.runner and
        state.service_id == holder.service_id and state.boot_id == holder.boot_id

    with true <- held?,
         true <-
           Arca.ExecutionAttempts.live?(
             Context.actor(state.ctx),
             state.attempt,
             state.fence,
             holder.runner,
             standing(state)
           ) do
      {:reply, {:ok, %{assignment: state.assignment}}, state}
    else
      false ->
        {:reply, {:error, :lost}, state}

      {:error, reason} when reason in [:not_standing, :missing_grant] ->
        {:reply, {:error, :lost}, state}

      {:error, _reason} ->
        {:reply, {:error, :unavailable}, state}
    end
  end

  def handle_call({:stop_unclosed, attempt, holder}, _from, state) do
    dispatched? =
      state.attempt == attempt and state.service_id == holder.service_id and
        state.boot_id == holder.boot_id

    held? = is_nil(holder.runner) or state.claimed_by == holder.runner

    cond do
      not dispatched? ->
        {:reply, :ok, state}

      is_nil(state.claimed_by) and Map.get(holder, :assigned?, false) ->
        close_untaken(state, Map.get(holder, :refusal))

      not held? ->
        {:reply, :ok, state}

      runner_ended?(state, holder) ->
        close_lost(state, Map.get(holder, :memory))

      true ->
        {:stop, :normal, :ok, release_holds(state)}
    end
  end

  # A call no clause names is refused without matching its terms, which
  # can carry what a runner sent.
  def handle_call(message, _from, state) do
    Logger.error(
      "[Opus.Attempt] #{state.execution_id} refused an unknown call " <>
        inspect(message_shape(message))
    )

    {:reply, {:error, :lost}, state}
  end

  defp owned(message, state) do
    if acts?(state),
      do: handle_owned(message, state),
      else: stop_unowned({:error, :lost}, state)
  end

  defp acts?(%__MODULE__{activation: nil}), do: false

  defp acts?(%__MODULE__{ctx: ctx, activation: activation}),
    do: Arca.ControlPlane.owner?(ctx.instance, activation)

  # An attach is answered, and answered again to the runner already
  # attached, only under a grant that stands: the claim the runner just
  # wrote is read back with it.
  defp handle_owned({:attach, caller}, state) do
    cond do
      not names_attempt?(state, caller) ->
        {:reply, {:error, :lost}, state}

      is_binary(state.claimed_by) and state.claimed_by != caller.runner ->
        {:reply, {:error, :replayed}, state}

      true ->
        case held(state, caller, :attach) do
          :ok when state.claimed_by == caller.runner ->
            {:reply, {:ok, %{}}, state}

          :ok ->
            first_attach(state, caller)

          :unavailable ->
            {:reply, {:error, :unavailable}, state}

          _gone ->
            {:stop, :normal, {:error, gone(state.ctx.instance, caller)}, release_holds(state)}
        end
    end
  end

  defp handle_owned({:call, caller, op}, state) do
    with :ok <- claimant(state, caller),
         {:ok, noted} <- fresh_nonce(state, caller) do
      case held(noted, caller, op) do
        :ok ->
          run(op, noted)

        :ending ->
          {:reply, {:error, :lost}, noted}

        :gone ->
          {:stop, :normal, {:error, gone(noted.ctx.instance, caller)}, release_holds(noted)}

        :unavailable ->
          {:reply, {:error, :unavailable}, noted}
      end
    else
      :lost -> {:reply, {:error, :lost}, state}
    end
  end

  # What a call on a row no longer held answers: `ended` when another
  # write ended it under the caller's claim (`ended?/2`), else `lost`.
  defp gone(instance, caller) do
    case ended?(instance, caller) do
      true -> :ended
      false -> :lost
      :unavailable -> :unavailable
    end
  end

  @impl true
  def handle_cast(:stop_ended, state) do
    case row_live(state) do
      true ->
        {:noreply, state}

      false ->
        row_ended(state)

      :unavailable ->
        Logger.error(
          "[Opus.Attempt] #{state.execution_id} was told its row ended, and could " <>
            "not read it"
        )

        {:noreply, state}
    end
  end

  def handle_cast(message, state) do
    Logger.error(
      "[Opus.Attempt] #{state.execution_id} dropped an unknown cast " <>
        inspect(message_shape(message))
    )

    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %__MODULE__{owner: ref} = state) do
    waiter_gone(state)
    {:stop, :normal, release_holds(state)}
  end

  def handle_info(:owner_check, state) do
    if acts?(state) do
      Process.send_after(self(), :owner_check, @owner_check_ms)
      checked(state)
    else
      {:stop, :normal, release_holds(state)}
    end
  end

  def handle_info({:slot, holder, {:ok, _ref}}, %__MODULE__{slot: {:waiting, holder, _}} = state),
    do: granted(state)

  def handle_info(
        {:slot, holder, {:error, reason}},
        %__MODULE__{slot: {:waiting, holder, _}} = state
      ),
      do: refuse_slot(state, Slots.refusal(reason))

  # The holder reports before it ends, and the attempt ends it before it
  # stops, so an exit seen here is a holder that died of something else:
  # the slots took back whatever it had.
  def handle_info({:EXIT, holder, _reason}, %__MODULE__{slot: {:waiting, holder, _}} = state),
    do: refuse_slot(state, Slots.refusal(:unavailable))

  def handle_info({:EXIT, holder, reason}, %__MODULE__{slot: {:held, holder}} = state) do
    Logger.error(
      "[Opus.Attempt] #{state.execution_id}'s slot holder ended (" <>
        "#{inspect(reason_shape(reason))}): the run goes on without its execution slot"
    )

    {:noreply, %{state | slot: nil}}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # Every stop but a normal one (after which nothing is held) finishes here:
  # a supervisor's shutdown can arrive before the waiter's exit is handled.
  @impl true
  def terminate(:normal, _state), do: :ok

  def terminate(_reason, state) do
    if is_pid(state.waiter) and not Process.alive?(state.waiter), do: waiter_gone(state)
    _ = release_holds(state)
    :ok
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %__MODULE__{} = state} -> {:state, redact(state)}
      {:message, message} -> {:message, message_shape(message)}
      {:reason, reason} -> {:reason, reason_shape(reason)}
      {:log, _log} -> {:log, []}
      other -> other
    end)
  end

  defp redact(state) do
    %{
      state
      | dispensed: @redacted,
        attached: @redacted,
        nonces: @redacted,
        emit: %{state.emit | held: @redacted}
    }
  end

  # A call's operation, without the outcome, deltas or assignment it carried.
  defp message_shape({:call, _caller, op}) when is_tuple(op), do: {:call, elem(op, 0)}
  defp message_shape(message) when is_tuple(message), do: elem(message, 0)
  defp message_shape(_message), do: @redacted

  # An exit reason can carry what the attempt held or a call carried (an
  # exception's fields, a failed match's value): only its kind is shown.
  defp reason_shape(reason) when is_atom(reason), do: reason
  defp reason_shape(%module{__exception__: true}), do: module

  defp reason_shape(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: elem(reason, 0)

  defp reason_shape(_reason), do: @redacted

  # ---------------------------------------------------------------------------
  # Holds
  # ---------------------------------------------------------------------------

  # What the run held while open goes back when the attempt stops: its
  # execution slot or its place in the queue for one, its invoke-budget
  # slot and its charge row. The attempt stops right after, so each goes
  # back once.
  defp release_holds(state) do
    give_back_slot(state.slot)
    give_back_budget(%{state | slot: nil})
  end

  defp give_back_budget(state) do
    if state.held_invoke,
      do:
        Sanctum.Authority.release_invoke(
          state.ctx.instance,
          state.authority.budget.id,
          state.held_invoke
        )

    if state.charge, do: give_back_charge(state)
    %{state | held_invoke: nil, charge: nil}
  end

  # A row another's write ended (the moduledoc's "A row another's write
  # ended"), however the attempt heard. With a runner attached: the kill
  # first, so the athanor's next acquisition sees it counted, then the
  # budget given back before the waiter hears the row's answer.
  defp row_ended(%__MODULE__{claimed_by: nil} = state), do: {:stop, :normal, release_holds(state)}

  defp row_ended(state) do
    state = state |> kill_ended() |> give_back_budget() |> answer_waiter()

    if state.runner_killed == :not_found,
      do: {:stop, :normal, release_holds(state)},
      else: {:noreply, state}
  end

  # Once: a kill that was answered is not asked again.
  defp kill_ended(%__MODULE__{runner_killed: killed} = state) when killed != false, do: state

  defp kill_ended(state) do
    case Opus.WorkerClient.kill(state.ctx.instance, state.worker, state.execution_id) do
      :ok ->
        note_unreaped(state.ctx.instance, state.ctx.athanor_id, state.execution_id)
        %{state | runner_killed: :killed}

      {:error, :not_found} ->
        %{state | runner_killed: :not_found}

      _unanswered ->
        state
    end
  end

  # The waiter is answered as the row stands, from this process, and lets
  # go of the attempt: it neither writes the run's end nor kills its runner.
  defp answer_waiter(%__MODULE__{waiter: waiter} = state) when is_pid(waiter) do
    result = Close.lost(state.close)
    if state.owner, do: Process.demonitor(state.owner, [:flush])
    send(waiter, {__MODULE__, self(), result})
    %{state | waiter: nil, owner: nil}
  end

  defp answer_waiter(state), do: state

  # The check each second reads the attempt's own row, which only another's
  # write ends while the attempt lives, and acts at the second reading that
  # finds it ended: a living closer has its usual time to tell the attempt
  # first, and a closer that is gone leaves it to the check. A waiter it
  # answers before the closer stopped what waits on the run finds its run
  # ended. A runner it killed is waited for.
  defp checked(%__MODULE__{runner_killed: :killed} = state), do: {:noreply, state}

  defp checked(state) do
    cond do
      not own_row_ended?(state) -> {:noreply, state}
      state.ended_seen -> row_ended(state)
      true -> {:noreply, %{state | ended_seen: true}}
    end
  end

  defp own_row_ended?(state) do
    case Arca.ExecutionAttempts.current(Context.actor(state.ctx), state.execution_id) do
      %{attempt: attempt, state: ended} when attempt == state.attempt ->
        ended in Prima.ExecutionState.terminal_attempt_states()

      _other ->
        false
    end
  end

  # The process that waits for the run's execution slot and then holds it
  # (the moduledoc's "The execution slot"). It is linked, so it ends with an
  # attempt that is killed, and it watches the attempt, so it ends with one
  # that stopped any other way; it reports once, before it holds or ends.
  defp hold_slot(key, class, timeout) do
    attempt = self()

    spawn_link(fn ->
      answer = Slots.acquire(@slots, key, class, wait_ms: timeout)
      send(attempt, {:slot, self(), answer})

      with {:ok, _ref} <- answer do
        watch = Process.monitor(attempt)

        receive do
          {:DOWN, ^watch, :process, ^attempt, _reason} -> :ok
        end
      end
    end)
  end

  # Ending the holder gives back whichever it had: `Prima.Slots` takes a dead
  # process out of its queue, and takes back the slot it held or was handed
  # meanwhile. A call still waiting for the slot is answered.
  defp give_back_slot(nil), do: :ok
  defp give_back_slot({:held, holder}), do: end_holder(holder)

  defp give_back_slot({:waiting, holder, from}) do
    end_holder(holder)
    GenServer.reply(from, :closed)
  end

  defp end_holder(holder) do
    Process.unlink(holder)
    Process.exit(holder, :kill)
    :ok
  end

  # A granted slot is kept only by a run that may still start: a boot that
  # lost the control plane starts nothing, and a row that ended while the
  # run was queued (a cancel, its parent's end, a lapse) is read here,
  # before `take_slot/3` is answered `:ok`.
  defp granted(%__MODULE__{slot: {:waiting, holder, from}} = state) do
    case acts?(state) and row_live(state) do
      true ->
        GenServer.reply(from, :ok)
        {:noreply, %{state | slot: {:held, holder}}}

      false ->
        {:stop, :normal, release_holds(state)}

      :unavailable ->
        refuse_slot(state, "the execution could not be read before its start")
    end
  end

  # A run refused its slot was not started: it is closed failed, which
  # answers the `take_slot/3` call with what else the run held.
  defp refuse_slot(state, sentence) do
    {:stop, :normal, :closed, state} = refuse_run(state, sentence)
    {:stop, :normal, state}
  end

  # Whether the run is still this attempt's to start: its execution points
  # at this attempt, running at its fence. Every write that ends a run ends
  # its attempt row in the same transaction, so one read decides.
  defp row_live(state) do
    case Arca.ExecutionAttempts.current(Context.actor(state.ctx), state.execution_id) do
      %{attempt: attempt, fence: fence, state: "running"}
      when attempt == state.attempt and fence == state.fence ->
        true

      {:error, _reason} ->
        :unavailable

      _ended ->
        false
    end
  end

  # A charge row the store cannot give back now is reclaimed by the
  # sweeper's reservation sweep (`Opus.Sweeper`) once its holder has ended.
  defp give_back_charge(state) do
    with %{id: id} <- state.charge,
         do:
           Sanctum.Authority.give_back_charge(
             Context.actor(state.ctx),
             state.authority.budget.id,
             id
           )
  catch
    :exit, reason ->
      Logger.error(
        "[Opus.Attempt] #{state.execution_id}'s charge was not given back: " <>
          Prima.LogFilter.inspect_reason(reason)
      )
  end

  # The worker service reported this runner's exit to an attempt whose
  # waiter still waits: the run ended on its own, and nothing native is left
  # for a kill to reap. An attempt that heard its row ended answered its
  # waiter then, and one handed to its runner has none.
  defp runner_ended?(state, holder),
    do: is_binary(holder.runner) and is_pid(state.waiter)

  # The run is closed as its waiter would close it, in this process, and
  # what the run held goes back before the waiter hears the result.
  defp close_lost(state, memory \\ nil) do
    result = Close.lost(state.close, memory)

    state = release_holds(state)
    send(state.waiter, {__MODULE__, self(), result})
    {:stop, :normal, :ok, state}
  end

  # A row that ended first (a lapse of a claim written and never answered,
  # a cancel) is answered as it stands, never as a run of which nothing ran.
  defp close_untaken(state, refusal) do
    if row_live(state) == false, do: close_lost(state), else: refuse_run(state, untaken(refusal))
  end

  # What a run its runner never took closes with: why, when the keeper's
  # refusal of that runner names a code CYFR has words for.
  defp untaken(code), do: Prima.WorkerAPI.runner_refusal(code) || @untaken

  # A waiter that exited kills its run and lapses its row. The kill of a
  # runner that attached is counted before the attempt gives back its slot,
  # so the athanor's next acquisition sees it.
  defp waiter_gone(state) do
    kill_runner(state)
    lapse(state)
  end

  # A run still waiting for its slot was never started: it has no runner.
  defp kill_runner(%__MODULE__{slot: {:waiting, _holder, _from}}), do: :ok

  defp kill_runner(state) do
    killed = Opus.WorkerClient.kill(state.ctx.instance, state.worker, state.execution_id)

    if killed == :ok and is_binary(state.claimed_by),
      do: note_unreaped(state.ctx.instance, state.ctx.athanor_id, state.execution_id)

    :ok
  end

  defp lapse(state),
    do:
      Lapse.dispatched(state.ctx.instance, state.service_id, state.boot_id, nil, [state.attempt])

  # ---------------------------------------------------------------------------
  # Attach
  # ---------------------------------------------------------------------------

  # A run is handed no credential at attach: a field of an entry reaches
  # its guest only through `secret_get`, once its line is answered
  # (`{:secret, ...}`), and a token through `oauth_token`.
  defp first_attach(state, caller) do
    StepSpans.guest_started(state.close.step_spans)

    {:reply, {:ok, %{}}, %{state | claimed_by: caller.runner, run_deadline: run_deadline(state)}}
  end

  # One audit entry for a field handed to the claiming runner, by its name
  # and never its value, attributed from what this attempt was admitted
  # with: its athanor and person, execution, attempt, fence and reagent,
  # with the runner that claimed it and the worker service it was
  # dispatched to.
  defp audit_disclosed(state, field) do
    :telemetry.execute(
      [:cyfr, :opus, :secret, :dispensed],
      %{system_time: System.system_time()},
      Map.put(audit_identity(state, state.claimed_by), :field, field)
    )
  end

  defp audit_identity(state, runner) do
    %{
      athanor_id: state.ctx.athanor_id,
      user_id: state.ctx.user_id,
      execution_id: state.execution_id,
      attempt: state.attempt,
      fence: state.fence,
      entry_ref: state.entry_ref,
      runner: runner,
      service: state.service_id
    }
  end

  # ---------------------------------------------------------------------------
  # Calls
  # ---------------------------------------------------------------------------

  defp claimant(state, caller) do
    if names_attempt?(state, caller) and state.claimed_by == caller.runner,
      do: :ok,
      else: :lost
  end

  # The header names this attempt at this fence, on the worker service and
  # the boot the row was dispatched to: a delayed call from an earlier boot
  # of the same service is lost.
  defp names_attempt?(state, caller) do
    caller.execution_id == state.execution_id and caller.attempt == state.attempt and
      caller.fence == state.fence and caller.service == state.service_id and
      caller.boot == state.boot_id
  end

  defp fresh_nonce(state, %{nonce: nonce, ts: ts}) do
    now = System.system_time(:millisecond)
    nonces = Map.reject(state.nonces, fn {_nonce, seen} -> now - seen > @nonce_ttl_ms end)

    if Map.has_key?(nonces, nonce),
      do: :lost,
      else: {:ok, %{state | nonces: Map.put(nonces, nonce, max(ts, now))}}
  end

  # A call its guest's children and tools are decided under needs a live
  # row; one still held but ending (a cancel asked, its execution closed)
  # is refused without stopping the attempt, which its runner still closes.
  # Every effect but a failure is admitted under the run's grant, in the
  # same transaction as the hold: a grant that no longer stands is a hold
  # that is gone.
  # An ask writes no row of the attempt's: `Sanctum.Questions` records it
  # in a transaction of its own, so the check takes no write lock, as the
  # effects that write no row are checked.
  defp held(state, caller, {:guarded, _ask_no, _call, op}), do: held(state, caller, op)

  defp held(state, caller, op) when elem(op, 0) in [:question, :line, :spend] do
    case Arca.ExecutionAttempts.live?(
           Prima.Actor.in_athanor(state.ctx.instance, caller.athanor_id),
           caller.attempt,
           caller.fence,
           caller.runner,
           [read_only: true] ++ standing(state)
         ) do
      true -> :ok
      false -> with(:ok <- held(state, caller, :hold), do: :ending)
      refused -> refused(refused)
    end
  end

  defp held(state, caller, {:chain, :reach}), do: held(state, caller, :chain)

  defp held(state, caller, :chain) do
    case Arca.ExecutionAttempts.live?(
           Prima.Actor.in_athanor(state.ctx.instance, caller.athanor_id),
           caller.attempt,
           caller.fence,
           caller.runner,
           standing(state)
         ) do
      true -> :ok
      false -> with(:ok <- held(state, caller, :hold), do: :ending)
      refused -> refused(refused)
    end
  end

  # A failure retires the run: it needs the hold, never a standing grant.
  defp held(state, caller, {:fail, _outcome}) do
    case Arca.ExecutionAttempts.held?(
           Prima.Actor.in_athanor(state.ctx.instance, caller.athanor_id),
           caller.attempt,
           caller.fence,
           caller.runner
         ) do
      true -> :ok
      false -> :gone
      {:error, _reason} -> :unavailable
    end
  end

  defp held(state, caller, op) do
    case Arca.ExecutionAttempts.held?(
           Prima.Actor.in_athanor(state.ctx.instance, caller.athanor_id),
           caller.attempt,
           caller.fence,
           caller.runner,
           [read_only: read_only?(op)] ++ standing(state)
         ) do
      true -> :ok
      false -> :gone
      refused -> refused(refused)
    end
  end

  # A grant that does not stand, or that the attempt was never given, is
  # the wire's `lost`; a check that could not answer is `unavailable`.
  defp refused({:error, reason}) when reason in [:not_standing, :missing_grant], do: :gone
  defp refused({:error, _reason}), do: :unavailable

  # The effects that write no row of their own — a storage read, an
  # artifact fetch, the egress checkpoint — are admitted by a check that
  # takes no write lock (`Arca.ExecutionAttempts.held?/5`).
  defp read_only?({:storage, action, _args}) when action in [:read, :list, :exists], do: true
  defp read_only?({:storage_check, _action, _args}), do: true
  defp read_only?({:fetch_artifact, _digest}), do: true
  defp read_only?({:take_rate, _bucket}), do: true
  defp read_only?({:attached, _value}), do: true
  defp read_only?(_op), do: false

  # The grant contract's inputs for this attempt's effects
  # (`Arca.ExecutionStanding`).
  defp standing(state),
    do: [
      grant: state.grant || :missing,
      verify: &Sanctum.ExecutionStanding.verify(state.ctx.instance, &1)
    ]

  defp run(:chain, state) do
    chain = %{
      ctx: state.ctx,
      authority: state.authority,
      disclosed: state.disclosed,
      entry_ref: state.entry_ref,
      root_execution_id: state.root_execution_id,
      call_id: state.call_id,
      declared_needs: state.declared_needs,
      activation_digest: state.activation_digest,
      worker: state.worker,
      deadline: state.deadline,
      limits: state.limits,
      record: state.close.record
    }

    {:reply, {:ok, chain}, state}
  end

  defp run({:chain, :reach}, state), do: run(:chain, %{state | reached: true})

  defp run({:question, nil}, state), do: {:reply, {:ok, question(state)}, state}

  # A guarded call's number is bound at first sight to the call's
  # operation and digest, and its line decided; a declared ask is paced at
  # its first sight alone, and binds nothing when paced, so its resend is
  # admitted afresh.
  defp run({:line, ask_no, call, request}, state) do
    case number(state, ask_no, call) do
      :bound ->
        decide(state, ask_no, request)

      :unbound ->
        case pace(state, call) do
          :ok -> decide(bound(state, ask_no, call), ask_no, request)
          {:retry_after_ms, ms} -> {:reply, {:ok, {:retry_after_ms, ms}}, state}
        end

      {:error, refusal} ->
        {:reply, {:error, refusal}, state}
    end
  end

  # The decision that admits a pinned request's or an attached fetch's
  # effect spends its number, once.
  defp run({:spend, ask_no, call}, state) do
    case number(state, ask_no, call) do
      :bound -> {:reply, :ok, spent(state, ask_no, call)}
      :unbound -> {:reply, {:error, :lost}, state}
      {:error, refusal} -> {:reply, {:error, refusal}, state}
    end
  end

  # A storage operation whose line was answered spends its number in the
  # step that runs it.
  defp run({:guarded, ask_no, call, op}, state) do
    case number(state, ask_no, call) do
      :bound -> run(op, spent(state, ask_no, call))
      :unbound -> {:reply, {:error, :lost}, state}
      {:error, refusal} -> {:reply, {:error, refusal}, state}
    end
  end

  # A secret's disclosure, in one step: the number its line admitted is
  # spent, the field read from the chosen entry, the value joins the
  # masking set and the run holds a readable credential, all before the
  # reply.
  defp run({:secret, ask_no, call, credential, field}, state) do
    case number(state, ask_no, call) do
      :bound -> disclose(spent(state, ask_no, call), credential, field)
      :unbound -> {:reply, {:error, :lost}, state}
      {:error, refusal} -> {:reply, {:error, refusal}, state}
    end
  end

  defp run({:complete, %Outcome{status: :completed} = outcome}, state) do
    if names_outcome?(state, outcome) do
      secrets = masking_set(state)
      state = recording(state, outcome)

      close_run(state, &completed_answer/1, fn ->
        Close.complete(state.close, secrets, outcome.output)
      end)
    else
      refuse_outcome(state)
    end
  end

  # A run the runtime abandoned at its budget was killed with its native
  # work possibly still running: the kill is counted against its athanor,
  # and what the run did is not known, so it closes uncertain under the
  # runtime's message. One that waited at a question was not computing, so
  # its kill is not counted, whatever else of it is in doubt; and it closes
  # as that where nothing is (`unanswered?/2`). Nor is a parent's whose
  # child waited so to the parent's own time, though it closes uncertain.
  defp run({:fail, %Outcome{status: :failed} = outcome}, state) do
    if names_outcome?(state, outcome) do
      waiting = outcome.abandoned and Enum.any?(state.numbers, &waits?(state, &1))

      if outcome.abandoned and not waiting and not child_waited?(state),
        do: note_unreaped(state.ctx.instance, state.ctx.athanor_id, state.execution_id)

      state = recording(state, outcome)

      close_run(state, &failed_answer/1, fn ->
        cond do
          outcome.call_refused and is_binary(outcome.error) ->
            Close.fail(state.close, masking_set(state), outcome.error, :invalid_argument)

          not outcome.abandoned ->
            Close.fail(state.close, masking_set(state), outcome.error)

          waiting and unanswered?(state, outcome) ->
            Close.unanswered(state.close, let_through?(state))

          true ->
            Close.abandoned(state.close, masking_set(state), outcome.error || "Execution failed")
        end
      end)
    else
      refuse_outcome(state)
    end
  end

  defp run({:push_deltas, deltas}, state) do
    {replies, emit} =
      Enum.map_reduce(deltas, state.emit, fn delta, emit -> emit_delta(state, emit, delta) end)

    {:reply, {:ok, replies}, %{state | emit: emit}}
  end

  defp run({:oauth_token, ask_no, call, credential}, state) do
    case number(state, ask_no, call) do
      :bound ->
        case check_dispense_rate(state) do
          :ok ->
            {reply, state} = dispense(state, ask_no, call, credential)
            {:reply, reply, state}

          {:error, message} ->
            {:reply, oauth_refusal(message), state}
        end

      :unbound ->
        {:reply, {:error, :lost}, state}

      {:error, refusal} ->
        {:reply, {:error, refusal}, state}
    end
  end

  defp run({:take_rate, bucket}, state) do
    {:reply, take_rate(state, bucket), state}
  end

  # Joined before the request it is attached to is made, and kept for the
  # rest of the attempt: every later event, output and failure message is
  # masked against it.
  defp run({:attached, value}, state) when is_binary(value) do
    attached = if value in state.attached, do: state.attached, else: [value | state.attached]
    {:reply, :ok, %{state | attached: attached}}
  end

  # A guest object's read under `data/` is answered through the hold,
  # which joins its settled generation's read threads into the run before
  # the bytes come back (`Arca.ExecutionAttempts.while_held/6`).
  defp run(op, state)
       when elem(op, 0) in [:storage, :storage_check, :fetch_artifact, :record_denial] do
    case Host.Storage.run(op, host_storage(state)) do
      {:error, :lost} ->
        {:stop, :normal,
         {:error, gone(state.ctx.instance, audit_identity(state, state.claimed_by))},
         release_holds(state)}

      reply ->
        {:reply, reply, state}
    end
  end

  defp run(_op, state), do: {:reply, {:error, :lost}, state}

  # The run's close as its runner's outcome ends it, naming the posts the
  # runner cannot know the effect of, so whichever terminal write ends the
  # row, the close's own or the fallback after an exception, records them.
  defp recording(state, %Outcome{uncertain: uncertain}),
    do: %{state | close: Close.recording(state.close, uncertain)}

  defp names_outcome?(state, %Outcome{} = outcome) do
    outcome.execution_id == state.execution_id and outcome.attempt == state.attempt and
      outcome.fence == state.fence
  end

  defp refuse_outcome(state) do
    Logger.error("[Opus.Attempt] #{state.execution_id} refused an outcome naming another attempt")

    {:reply, {:error, :lost}, state}
  end

  # A close sends what the emitter holds, masked with the set as it stands,
  # before the terminal row is written; what the run held goes back before
  # the waiter hears the result, and the waiter hears it before the runner
  # is answered and the attempt stops.
  defp close_run(state, answer, close, unowned \\ {:error, :lost}) do
    if acts?(state),
      do: close_owned(state, answer, close),
      else: stop_unowned(unowned, state)
  end

  # A run its runner was not started for answers its waiter `:closed`,
  # closed or not.
  defp refuse_run(state, sentence, class \\ :internal) do
    close_run(
      state,
      fn _result -> :closed end,
      fn -> Close.fail(state.close, [], sentence, class) end,
      :closed
    )
  end

  # Nothing of the run is sent, written or unsealed: its waiter's lost
  # close answers without writing either.
  defp stop_unowned(reply, state), do: {:stop, :normal, reply, release_holds(state)}

  defp close_owned(state, answer, close) do
    result =
      try do
        flush_held(state)
        close.()
      rescue
        exception ->
          Close.fail(
            state.close,
            masking_set(state),
            Close.exception_message(exception, __STACKTRACE__)
          )
      end

    state = release_holds(state)
    if is_pid(state.waiter), do: send(state.waiter, {__MODULE__, self(), result})
    {:stop, :normal, answer.(result), state}
  end

  # The text the emitter still holds is published only while the run's
  # grant stands, read once for the whole drained batch; a grant that
  # retired, or a standing that cannot be read, drops it unpublished.
  defp flush_held(%__MODULE__{emit: %Emit{held: held}}) when held == %{}, do: :ok

  defp flush_held(state) do
    case Arca.ExecutionAttempts.standing?(
           Context.actor(state.ctx),
           state.attempt,
           state.execution_id,
           standing(state)
         ) do
      true ->
        _flushed = Emit.flush(state.emit, masking_set(state))
        :ok

      _retired ->
        Logger.warning(
          "[Opus.Attempt] #{state.execution_id} closed with held text its grant " <>
            "no longer publishes; it is dropped"
        )
    end
  end

  # A close's answer carries the failure as recorded to its runner, which
  # hands a child's to the reagent awaiting it: redacted of credential
  # shapes as every sentence a guest is answered is (`Prima.Sanitizer`).
  # The row keeps the failure's own words, masked.
  defp completed_answer({:ok, %{output: output}}), do: {:ok, output}

  defp completed_answer({:error, message}) when is_binary(message),
    do: {:error, {:failed, Prima.Sanitizer.sanitize(message)}}

  defp completed_answer({:error, _typed}), do: {:error, {:failed, "Execution failed"}}

  defp failed_answer({:error, message}) when is_binary(message),
    do: {:ok, Prima.Sanitizer.sanitize(message)}

  # A run that ended at its question (`Opus.Close.unanswered/2`).
  defp failed_answer({:error, %Prima.Refusal{message: message}}),
    do: {:ok, Prima.Sanitizer.sanitize(message)}

  defp failed_answer({:error, {:uncertain, message}}) when is_binary(message),
    do: {:ok, Prima.Sanitizer.sanitize(message)}

  defp failed_answer(_result), do: {:ok, "Execution failed"}

  defp emit_delta(state, emit, %Delta{} = delta) do
    if delta.execution_id == state.execution_id and delta.attempt == state.attempt and
         delta.fence == state.fence do
      Emit.emit(emit, delta.event, masking_set(state))
    else
      {emit_failed(), emit}
    end
  rescue
    exception ->
      Logger.error(
        "[Opus.Attempt] #{state.execution_id} emit raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      {emit_failed(), emit}
  end

  defp emit_failed, do: Prima.WitResponse.encode_error(:dispatch_error, "The emit call failed.")

  defp masking_set(state), do: state.dispensed ++ state.attached

  # What a run's ask and a guarded call's line are decided under.
  defp question(state) do
    %{
      ctx: state.ctx,
      execution_id: state.execution_id,
      attempt: state.attempt,
      root_execution_id: state.root_execution_id,
      entry_ref: state.entry_ref,
      release_digest: state.release_digest,
      deadline: state.run_deadline && DateTime.from_unix!(state.run_deadline, :millisecond),
      record: state.close.record
    }
  end

  defp number(state, ask_no, {op, digest}) do
    case Map.fetch(state.numbers, ask_no) do
      :error -> :unbound
      {:ok, {^op, ^digest, held}} when held in [:bound, :told] -> :bound
      {:ok, {^op, ^digest, :spent}} -> {:error, :spent}
      {:ok, _another} -> {:error, :call_mismatch}
    end
  end

  defp bound(state, ask_no, {op, digest}),
    do: %{state | numbers: Map.put(state.numbers, ask_no, {op, digest, :bound})}

  # The line of the bound number answered, and its runner told: the call is
  # the guest's to make from here, so the run waits on it no more, whether
  # or not the call is then let through.
  defp told(state, ask_no) do
    update_in(state.numbers[ask_no], fn {op, digest, _bound} -> {op, digest, :told} end)
  end

  defp spent(state, ask_no, {op, digest}),
    do: %{state | numbers: Map.put(state.numbers, ask_no, {op, digest, :spent})}

  # Whether nothing is in doubt of an abandoned run that waited at a
  # question (`waits?/2`). Its runner names no post whose effect it cannot
  # know, a storage write answered `uncertain` among them; its guest
  # reached for no child and no tool, whose effects no number here tells;
  # and it was let through to no HTTP request, which can fail once sent and
  # whose end CYFR is not told. A spend and this read are calls of this one
  # process, so a call allowed at the same instant either spent its number
  # before, and is no longer waiting, or finds the run closed. Its own time
  # must have ended; a stop its runner reports later than that closes the
  # same, which the sentence allows for (`Opus.Close.unanswered_sentence/1`).
  # A child keeps `uncertain`, as its runner answers its parent for every
  # child it stops.
  defp unanswered?(%{close: %Close{record: %{parent_execution_id: nil}}} = state, outcome) do
    outcome.uncertain == [] and not state.reached and time_ended?(state) and
      not Enum.any?(state.numbers, &requested?/1)
  end

  defp unanswered?(_child, _outcome), do: false

  # A child's time is capped by its parent's, so one that waited to the
  # parent's end asked until then; one that ended before asked for less.
  defp child_waited?(%{reached: true, run_deadline: deadline} = state) when is_integer(deadline),
    do:
      Sanctum.Questions.root_waited?(
        state.ctx,
        state.root_execution_id,
        DateTime.from_unix!(deadline, :millisecond)
      )

  defp child_waited?(_state), do: false

  defp time_ended?(%{run_deadline: deadline}),
    do: is_integer(deadline) and System.system_time(:millisecond) >= deadline

  defp requested?({_no, {op, _digest, :spent}}), do: op in [:egress_pin, :attached_fetch]
  defp requested?(_unspent), do: false

  # Whether the call numbered `ask_no` waits on its person, or was allowed
  # in the last instant and its runner not yet told (`told/2`).
  defp waits?(state, {ask_no, {op, _digest, :bound}}) do
    case Sanctum.Questions.wait(state.ctx, state.attempt, ask_no, 0) do
      :pending -> true
      {:answer, :asked} -> true
      # A guest hears of its own ask's allow from its wait, and goes on; a
      # guarded call's is posted again, and told here.
      {:answer, :allowed} -> op != :question_ask
      {:answer, {:allowed, _entry}} -> true
      {:answer, _denied_or_unread} -> false
    end
  end

  defp waits?(_state, _told_or_spent), do: false

  # Whether a guarded call of the run was let through: what it did stands.
  defp let_through?(state),
    do: Enum.any?(state.numbers, &match?({_no, {_op, _digest, :spent}}, &1))

  defp pace(state, {:question_ask, _digest}), do: allowance(state)
  defp pace(_state, _call), do: :ok

  # The line's texts are masked with the attempt's set before anything is
  # recorded. A line no answer covers in an unwatched run is answered
  # `asked`, and the run ends there, failed with that reason; its question
  # stays `left`.
  defp decide(state, ask_no, request) do
    secrets = masking_set(state)
    summary = SecretMasker.mask(request.summary, secrets)
    operation = SecretMasker.mask(request.operation, secrets)

    request = %{
      request
      | summary: summary,
        operation: operation,
        masked: summary != request.summary or operation != request.operation,
        connection: named(request.line, state.connection)
    }

    case Host.Question.decide(question(state), ask_no, request) do
      :left ->
        close_run(state, fn _result -> {:error, :asked} end, fn ->
          # Recorded as `Opus.Close.stopped_at_line/2`'s sentence, a
          # visit's naming its owner; a child that stops so ends its root.
          Close.fail(state.close, masking_set(state), {:asked, request.line})
        end)

      :pending ->
        {:reply, {:ok, :pending}, state}

      decision ->
        {:reply, {:ok, decision}, told(state, ask_no)}
    end
  end

  # A credential line uses the entry the run names, where it fits.
  defp named({kind, _subject}, connection) when kind in [:credential, :secret], do: connection
  defp named(_line, _connection), do: nil

  # The field the chosen entry holds, read through the vault reader's
  # checks for this use; the value is masked from then on, and the run
  # holds a readable credential. A share's material never crosses, for any
  # run, a visit's root and its children included.
  defp disclose(state, %{choice: {:entry, entry_id}, need: need}, field) do
    case Sanctum.VaultReader.secret(state.ctx, entry_id, need) do
      {:ok, %{^field => value}} when is_binary(value) ->
        audit_disclosed(state, field)

        {:reply, {:ok, value}, %{state | dispensed: [value | state.dispensed], disclosed: true}}

      {:error, :unavailable} ->
        {:reply, {:error, :unavailable}, state}

      {:error, :disclosure_refused} ->
        {:reply, {:error, {:guest_error, "disclosure_refused", field}}, state}

      _refused ->
        {:reply, {:error, {:guest_error, "secret_denied", field}}, state}
    end
  rescue
    exception ->
      Logger.error(
        "[Opus.Attempt] #{state.execution_id} secret read raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      {:reply, {:error, :unavailable}, state}
  end

  defp disclose(state, %{choice: {:share, _share_id}}, field),
    do: {:reply, {:error, {:guest_error, "disclosure_refused", field}}, state}

  # A root's asks are paced in this BEAM, shared by every run under it:
  # a flood guard on its own work, as a root's emit budget is, not an
  # authority. The limiter answers whole seconds; the wire carries
  # milliseconds.
  defp allowance(state) do
    case Prima.RateLimiter.check(
           {:question, state.ctx.athanor_id, state.root_execution_id},
           @asks_per_window,
           @ask_window_ms
         ) do
      :ok -> :ok
      {:deny, seconds} -> {:retry_after_ms, seconds * 1000}
    end
  end

  # The run's deadline, fixed when the attempt answers its runner's attach:
  # its timeout from then, and no later than its subtree's deadline. The
  # runner starts its own budget once the attach is answered, so this is
  # never later than the moment the runner ends the run.
  defp run_deadline(state) do
    now = System.system_time(:millisecond)

    case {state.assignment, state.deadline} do
      {%{timeout_ms: timeout_ms}, deadline} when is_integer(deadline) ->
        min(now + timeout_ms, deadline)

      {%{timeout_ms: timeout_ms}, nil} ->
        now + timeout_ms

      {_none, deadline} ->
        deadline
    end
  end

  defp host_storage(state) do
    %{
      ctx: state.ctx,
      admission_ctx: state.close.ctx,
      authority: state.authority,
      limits: state.limits,
      entry_ref: state.entry_ref,
      digest: state.digest,
      audit: audit_identity(state, state.claimed_by),
      hold: &while_held(state, &1)
    }
  end

  # The claim the call was checked against: this attempt, at its fence, held
  # by the runner that attached.
  defp while_held(state, write) do
    case Arca.ExecutionAttempts.while_held(
           Context.actor(state.ctx),
           state.attempt,
           state.fence,
           state.claimed_by,
           write,
           standing(state)
         ) do
      {:ok, result} -> {:ok, result}
      {:error, reason} when reason in [:lost, :not_standing, :missing_grant] -> {:error, :lost}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  # Each HTTP request draws on the athanor's `http:` bucket under its
  # consented limit; a rate authority that cannot answer refuses. The call
  # reached here only once the run's grant was checked with its hold
  # (`held/3`), so an unlimited rate is still a checkpoint.
  defp take_rate(state, "http:" <> ref = bucket) when ref == state.entry_ref do
    case Opus.Rates.check(Context.actor(state.ctx), bucket, %{
           rate_limit: state.limits.rate_limit
         }) do
      {:ok, _remaining} ->
        :ok

      {:error, :rate_limited, retry_after} ->
        rate_refusal("HTTP egress rate limit exceeded; retry in #{retry_after}ms")

      {:error, :missing_tenant} ->
        rate_refusal("HTTP egress refused: no resolved athanor")

      {:error, :unavailable} ->
        rate_refusal("HTTP egress refused: rate limiter unavailable")
    end
  end

  defp take_rate(_state, _bucket),
    do: rate_refusal("HTTP egress refused: the rate bucket is not this reagent's")

  defp rate_refusal(message), do: {:error, {:guest_error, "rate_limited", message}}

  defp oauth_refusal(message), do: {:error, {:guest_error, "oauth_error", message}}

  # Token requests are metered under their own `oauth:` bucket, apart from
  # HTTP egress; a rate authority that cannot answer refuses the dispense.
  defp check_dispense_rate(state) do
    case Opus.Rates.check(
           Context.actor(state.ctx),
           "oauth:" <> state.entry_ref,
           %{rate_limit: state.limits.rate_limit}
         ) do
      {:ok, _remaining} ->
        :ok

      {:error, :rate_limited, retry_after} ->
        {:error, "token dispense rate limit exceeded; retry in #{retry_after}ms"}

      {:error, :missing_tenant} ->
        {:error, "token dispense refused: no resolved athanor"}

      {:error, :unavailable} ->
        {:error, "token dispense refused: rate limiter unavailable"}
    end
  end

  defp dispense(state, ask_no, call, %{need: %{provider: provider}} = credential) do
    start_time = System.monotonic_time(:millisecond)

    case resolve_token(state, credential) do
      {:ok, token} ->
        token_request(state, provider, start_time, %{status: :ok})
        # A run handed a token holds a readable credential from then on.
        {{:ok, token},
         %{spent(state, ask_no, call) | dispensed: [token | state.dispensed], disclosed: true}}

      {:error, reason} ->
        message = refusal_message(reason)

        token_request(state, provider, start_time, %{
          status: :error,
          reason: String.slice(message, 0, 100)
        })

        {oauth_refusal(message), state}
    end
  end

  # The token comes from the entry the line chose, through the vault
  # reader's checks for this use; a share offers no token, to any run, a
  # visit's root and its children included.
  defp resolve_token(_state, %{choice: {:share, _share_id}}), do: {:error, :no_oauth_material}

  defp resolve_token(state, %{choice: {:entry, entry_id}, need: need}) do
    Sanctum.VaultReader.token(state.ctx, entry_id, need)
  rescue
    exception ->
      Logger.error(
        "[Opus.Attempt] #{state.execution_id} token dispense raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      {:error, :resolver_unavailable}
  catch
    _kind, _value -> {:error, :resolver_unavailable}
  end

  defp token_request(state, provider, start_time, metadata) do
    :telemetry.execute(
      [:cyfr, :opus, :oauth, :token_request],
      %{duration_ms: System.monotonic_time(:millisecond) - start_time},
      Map.merge(%{entry_ref: state.entry_ref, provider: provider}, metadata)
    )
  end

  defp bound_provider(provider) when is_binary(provider),
    do: binary_part(provider, 0, min(byte_size(provider), @provider_max))

  # One sentence per shape. The vault reader's reasons name what went wrong
  # and sometimes quote the material that did — `{:invalid_payload, payload}`
  # carries the payload itself — so the guest is told the shape of the
  # failure and never its contents.
  defp refusal_message(reason) when is_binary(reason), do: reason
  defp refusal_message(:binding_mismatch), do: "the credential changed since the run chose it"
  defp refusal_message(:unseal_failed), do: "the credential could not be unsealed"
  defp refusal_message(:no_oauth_material), do: "this credential carries no OAuth material"
  defp refusal_message(:resolver_unavailable), do: "the credential store is unavailable"
  defp refusal_message({:entry_unavailable, status}), do: "the credential is #{status}"

  defp refusal_message({:provider_mismatch, provider}),
    do: "this credential is not for #{bound_provider(provider)}"

  defp refusal_message({:scope_projection_unsatisfiable, _scopes}),
    do: "the granted scopes do not cover this request"

  defp refusal_message(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp refusal_message({tag, _detail}) when is_atom(tag), do: refusal_message(tag)
  defp refusal_message(_other), do: "the token could not be dispensed"
end
