# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.Box do
  @moduledoc """
  The controller of one box: one backends service Locus serves (over
  `Prima.LocusBackends`), the one process that tells it which programs run
  and the only holder of its service key. `Opus.Programs` starts one per
  box and routes to it; the local box, named by `.env`
  (`CYFR_LOCUS_BACKENDS_URL`, `CYFR_LOCUS_BACKENDS_KEY`), is the only one.

  An **owner** is one `programs` row of one athanor — the pair
  `(athanor_id, programs.id)` — held by one or more **holders**: the
  processes that speak over its sessions (an `Opus.Programs.Mcp` client
  for a program whose talk is `mcp`, a brain's holder
  (`Opus.Brain`) or a terminal (`Opus.Programs.Terminal`), each of
  whose sessions the box records and closes should the holder die). The service
  runs an owner's programs at a version `(g, e)`: `g` is this boot's
  generation (`Cyfr.HostState`), above every earlier boot's and the same
  for a box its supervisor restarts, and `e` is the row's epoch. A service
  that holds a later generation (the host's state lost while it ran)
  refuses every control message until it restarts: the box logs that
  once and runs no program meanwhile. An owner
  is one CYFR's (`instance` on the owner its holder names, the opening it
  was held under) and lives while one of its holders does; the last one's
  stop or exit releases it.

  Every athanor and kept home the service is sent names its CYFR
  (`Prima.Instance.Wire`), so two CYFRs' owners and homes differ on the
  box and on the service whatever their local ids. The box keys its
  owners, claims, releases and homes by those encoded ids, encoding each
  at the call that names it, so every message built from a key and every
  answer that names one match without more; it reads its CYFR's store,
  vault and claim rows, and tells its holders, by the local id.

  ## One claimed controller per owner

  Exactly one opening of the CYFR runs an owner: the `job_claims` row of kind
  `program` under the key `"<athanor_id>:<programs.id>"`
  (`Arca.JobClaims`, renewed every tick). A sync takes the row before it
  reads the store, resolves an env template or sends anything, so a BEAM
  that does not hold it runs nothing, asks the vault for nothing, and
  refuses its holder `:claimed_elsewhere` — distinct from
  `:claim_unavailable`, the row failing to answer at all.

  Three checks decide whether this controller may act for an owner: the
  claim's **fence** (every write is a compare-and-set on it), the claim's
  **owner** (the activation that holds the owner's CYFR's lease,
  `Arca.ControlPlane.owner/1`, read as each claim is asked for), and the
  row's **epoch** (a config change, a disable and a vault reconcile raise
  it, and an owner that fails that fence is released and its holders told
  to stand down).

  A renewal round is put ahead of everything else queued. A controller that
  finds its claim lost, its CYFR's lease gone to a later opening or its
  CYFR closed, **stands down**: it tells the owner's holders
  `{Opus.Programs, :stand_down, {athanor_id, server_id}}`, releases the
  owner on the service and forgets the claim without writing it, which is
  no longer this opening's. So one CYFR's lease lost, or its close,
  releases that CYFR's owners alone, and greets the service for none.
  Opus names no holder's module: each holder stops itself on that message.

  ## Starting

  CYFR may be up before its service is. For its first two minutes a box
  that has not greeted its service has a turn's session wait for the
  greeting (`Opus.Programs.greeting/1`); after them every open is asked for
  at once, and refused while the service does not answer.

  ## Messages

  Control messages are POSTed to the service's control route one at a time,
  each encoded at the protocol version and signed with the control key under
  a sequence number that only grows. Every answer is read strictly at the
  same version. A `home` and a `homes`, whose work on the service may take
  minutes, are the exception, as is a `remove_disk`: each is sent once
  nothing else is out, and then waits beside the one call in a process the
  box monitors, one at a time for each home and one list at a time, so a
  slow removal holds no renewal. A message sent after one of them may
  reach the service first, which then refuses it `stale_control`,
  applying nothing: it is sent again
  under a new sequence. Its answer settles the callers that waited when it
  was sent, and no one else: one that asked later is sent a message of its
  own. It tells the box of the service's boot only while the box still
  speaks to the boot it was sent to, and a process of it that dies answers
  its callers as refused. Lease maintenance — `renew`,
  `release` and `home`, with `hello` and `reconcile` ahead of them — is
  sent before any `sync` or `status` still waiting:

    * `hello` as the box starts and whenever the service's boot id
      changes; then `reconcile`, which releases every owner the service
      runs that is not kept here at its version (at a start, every owner
      an earlier boot or box left), and a `sync` of every owner still
      registered here;
    * `sync` when a holder asks for its owner: the row is read again
      (fenced: the same epoch, enabled, a program, its athanor
      active), its program read from its definition and its program columns
      (`Opus.Programs.Definition.program/2`), its env templates resolved
      through `Sanctum.VaultReader.unseal_disclosed/2` and sealed for the
      owner and the service's lifetime. A template naming an attach-only
      entry refuses the sync `:disclosure_refused` before any entry is
      unsealed. The service admits the version and answers at once: nothing
      starts until a holder opens a session, so the grant is answered then.
      A version the service answers `lapsed` (its lease ran out unrenewed)
      is released, and once that release has landed, after any close of
      the owner still out, the same version is synced again, its waiters
      answered by that sync; a second lapse in a row is refused;
    * `renew` every third of the lease for every live owner whose row still
      passes the fence; an owner that fails the fence is released, an owner
      the service no longer knows has its epoch raised, and either way its
      holders are told to stand down. A raise its CYFR's closing gate
      refuses is owed: every later renewal names that owner, so the
      service answers it unknown again and the raise is asked again, until
      it lands or the opening has ended;
    * `release` on every stop path, retried on every tick until the
      service acknowledges it or a later sync supersedes it;
    * `home`, resetting or retiring one kept home (`home/4`); a retire that
      does not land is retried on every tick until it does. A reset of a
      home whose earlier change is not yet answered is refused `:conflict`
      at once, and a retire asked meanwhile is sent once that is answered;
    * `remove_disk`, an administrator's removal of an archived person's
      disk (`Opus.Programs.remove_disk/2`), sent beside like a `home`, for
      each ask, and never again by itself. Its process reads that the
      athanor is archived before every send, a resend after a restart of
      the service among them, and sends nothing for one that is not, or
      whose athanor cannot be read. It waits for the answer past the
      service's own bound (`Prima.LocusBackends.remove_disk_wait_ms/0`),
      so the service's answer is what it hears. Only `removed`,
      `removing` and a refusal `conflict` say what became of the disk;
      once it was sent, any other end of it, no answer, an unreadable
      one or its process dying among them, is `:unanswered`: the
      removal's outcome is unknown. On those and on `removed` and
      `removing` a task the box owns clears what pointed at the disk as
      the removal was asked, which the ask carries
      (`Opus.Programs.clear_pointers/3`), before it answers, so a caller
      that stopped waiting stops nothing; while the CYFR closes, or once
      it has, it clears nothing (below); and every owner of the athanor
      is revoked, so a holder granted before the removal opens nothing
      after it;
    * a `remove_disk` for the operator's retirement of one entry of the
      host's athanor ledger (`Opus.Programs.retire_disk/1`), sent beside
      in the same way, once for each ask, under no opening and reading no
      archive: the controller's own authority over its workers, used by
      the removal of a whole CYFR. Only `removed` deletes the entry, and
      every owner of the athanor is revoked on any answer that may have
      removed the disk;
    * `status` for `programs.get`, naming one owner, refused as
      `{:error, :too_many_owners}` or `{:error, :status_too_large}` past the
      wire's bounds, never cut.

  Every sync asks the service to end a session with no `send` and no `recv`
  for the idle period (the operator's `CYFR_LOCUS_BACKENDS_IDLE_MS`), and
  names the ceiling of the owner's athanor on the memory its sessions on
  the box may hold (`athanor_memory_bytes`, the operator's
  `CYFR_ATHANOR_PROGRAM_MEMORY_BYTES`, one value for every owner; unset,
  the sync names none and the athanor has no ceiling but the machine's
  memory), as does every reset and retirement of a kept folder. The lease
  and idle periods and the ceiling are the machine's, read at boot
  (`Cyfr.RuntimeConfig`) and by the controller as it starts, so each names
  the one ceiling, and a session opens only under an owner a sync has
  admitted.

  The box greets the service, renews and releases whether or not a CYFR
  is open. An owner, home, disk, terminal or status of a CYFR is asked
  for, and its work sent, only while the opening it was asked under acts
  (`Arca.ControlPlane.owner?/2`), and is refused `:control_plane_lost`
  otherwise. A claim held for an opening that no longer acts is never
  renewed: the box lives across openings, so the owners under the claims
  it cached for an ended one stand down, and the next sync takes the claim
  for the opening that acts. What the box writes to a CYFR's file — a
  sync's claim, a renewal or give-back of a claim, an epoch raised, what
  pointed at a removed disk cleared — it writes under a ticket of that
  CYFR's opening (`Cyfr.Instances.Gate.held/2`), in the task that does the
  job: while the CYFR closes, a sync is refused `:claim_unavailable`, a
  claim is left unrenewed, a give-back waits for a later round, an epoch
  raise waits for a later renewal, its owner revoked all the same, and a
  removed disk's threads are answered untold; once the opening has ended its
  claims are no longer this box's, and their owners stand down. At the
  server's stop, whose closing gates stay closing, the box's own stop
  gives back, with no ticket, every claim it holds.

  Before a `sync` or a `home` reset names an athanor to the service, the
  box records it in the host's athanor ledger (`Cyfr.HostState`), durably,
  so every disk the keeper may hold for a CYFR is found there whatever
  state the CYFR's file is in; a sync or reset whose record fails sends
  nothing and is refused `:backends_unavailable`. A retire makes no disk
  and is sent unrecorded. The entry goes once a
  `remove_disk`, an administrator's or the operator's, is answered
  `removed`.

  A refusal is its code (`Prima.LocusBackends.classes/0`) as an atom, except
  that a bad signature is `:backends_refused_signature`, an unavailable
  service `:backends_unavailable`, another protocol version
  `:protocol_mismatch`, and an answer that does not read at its status
  `{:backends_status, status}`.

  ## Grants

  A holder receives a **grant** for its owner — the service's URL,
  the owner as the service is sent it and its athanor's local id, its
  generation and epoch, the service boot id, the idle period the service
  ends a session after, and the owner key
  (`Prima.LocusBackends.owner_key/2`) it signs its session messages with —
  as the answer to `Opus.Programs.hold/1` once the service admitted the
  sync. A re-sync the controller starts itself sends every holder
  `{Opus.Programs, :owner, grant}`.

  ## Sessions

  Every caller opens through the box: a program's MCP client
  (`Opus.Programs.Mcp`), a brain's holder (`Opus.Brain`) and a
  terminal (`Opus.Programs.Terminal`), the browser's among them. Each
  open names a lifetime (`t:lifetime/0`, `lifetime/2`), one process of one
  key, fixed before the open is sent and bound to the athanor,
  row, generation, epoch and service boot of the grant it was made from.
  An open of a lifetime of another boot than the service's is refused
  `stale_boot`, by the box or by the service, and never sent again: the
  caller holds the owner again, for a grant of the boot that runs, and
  mints another. The box makes
  the open itself, in a process it monitors, and only while the opening
  the owner was held under acts and the lifetime is of this boot's
  generation, read as the open is sent and again as its answer is handed
  over. An owner whose last sync defined
  a program that loads the person's packs has them held for the lifetime
  first, in that process, by `Opus.Programs.Session.open/3`. The answer is
  given to the caller that asked while it waits inside its deadline and
  its holder holds the owner. An open that asks to run `alone`, a brain
  program's update, which writes the folder every other runs from, is refused
  `:program_in_use` while the box holds any other lifetime of the owner's,
  opening, given or still to be confirmed closed, and while it holds that one
  any other open of the owner's is refused `:program_updating`: the box takes
  one open at a time, so neither ever runs beside the other. An open never given, however it failed, has its
  lifetime closed, so whatever it started is ended and nothing of it
  starts later. A holder may ask again for a lifetime it was given, which
  the service answers while that process runs.

  The service alone knows what holds a place. The box keeps the lifetimes
  it gave, to close them when their holder dies, releases or loses the
  owner, and the closes it has still to make, and neither says that a
  place is back: a close is `:ok` only of the service's answer for that
  lifetime (`Prima.LocusBackends`, "A close"), asked of a lifetime the box
  does not know too. Once the service has given that answer the box gives
  it again at once, sending nothing, and refuses an open of that lifetime,
  for as long as the lifetime's holder runs, or the asker of a close where
  the box knew of none. A close has no authority over another lifetime.

  Every try of a close is signed as the generation and epoch in its
  lifetime's name, at the service's current boot, so it needs no owner.
  One that fails is sent again on every tick, and once the service is
  greeted, whether or not its CYFR is open. Before a greeting nothing is
  sent: the close is kept and whoever waits on it is answered
  `{:error, :unanswered}` at once. The box sends no release of an
  owner while a close for it is out. A box that starts knows no lifetime:
  its reconcile keeps no owner, so the service drains what an earlier one
  left, as it drains a lease no BEAM renews, and starts a key's next
  process only once the last one's place is back.

  ## Draining a CYFR

  A drain (`Opus.Programs.drain/2`), which a CYFR's close asks before its
  final usage read, lets every owner of that CYFR go, whichever opening
  held it, as a claim lost does: its holders told to stand down, the owner
  released on the service, its lifetimes closes owed. Every close of the
  CYFR's lifetimes still owed is sent at once, and the drain is answered
  `:ok` only once the service has confirmed each of them, so once the box
  holds no lifetime of the CYFR opening, given or unconfirmed; owners of
  another CYFR are not touched. A release answered, or a status that names
  the owner no more, is no evidence: the service drops an owner's route at
  once while its sessions still hold their places. Any close of the CYFR's
  answered otherwise, or not sent for want of a greeting, answers the
  drain `{:error, :unanswered}` at once, and so does its wait running out;
  the close stays owed and is sent again on every tick. The lifetimes a
  box restarted inside one boot forgot are not waited for.

  ## A terminal's id

  A terminal is named by a handle of its lifetime (`terminal_id/4`): its
  row, opening generation and epoch, home, who of the person started it
  and the lifetime, proved under a key derived from the box's root
  together with the athanor and person. So the box reads back the lifetime
  a caller may close from the id, the caller and the caller's CYFR alone,
  after a restart too, and reads nothing from an id that is forged or
  another person's (`named_terminal/4`). It carries no key and grants no
  session.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger

  alias Arca.JobClaims
  alias Cyfr.Instances.Gate
  alias Opus.Programs.{Definition, Session, StatusRedaction}
  alias Prima.Instance.Wire
  alias Prima.LocusBackends
  alias Prima.VaultRef

  # The CYFR's claim on one owner. Its key carries no epoch: a restart at a
  # new epoch is the same owner, and the claim carries across it.
  @claim_kind "program"

  @control_timeout_ms 10_000
  # How long a box is starting ("Starting").
  @starting_ms 120_000
  # How far past the box's own deadline an open's transport waits, so the
  # deadline is what answers first.
  @open_transport_ms 1_000
  # A close's answer comes within the wire's bound, and the round trip's
  # margin is for its transport; a holder's call waits a margin beyond both.
  @close_transport_ms 3_000
  @close_call_margin_ms 2_000

  # What a terminal's id is proved by ("A terminal's id").
  @terminal_label Prima.MacEnvelope.label(:backends) <> "/terminal"
  @terminal_fields [
    athanor: :string,
    starter: :string,
    server: :string,
    generation: :integer,
    epoch: :integer,
    home: :string,
    lifetime: :string
  ]
  @terminal_proof_bytes 43
  # More than any id this box makes, and the most it reads of one given.
  @terminal_id_bytes 1_024

  @release_wait_ms 3_000

  @typedoc "One program row of one athanor of one CYFR at one epoch, as a holder names it."
  @type owner :: %{
          required(:instance) => Prima.Instance.t(),
          required(:athanor_id) => String.t(),
          required(:server_id) => String.t(),
          required(:epoch) => pos_integer()
        }

  @typedoc """
  What a holder signs its session messages to the service with: its owner
  as the service is sent it (`athanor`, encoded under its CYFR, which the
  owner key derives from) and the athanor's local id (`athanor_id`), which
  its CYFR's reads take.
  """
  @type grant :: %{
          url: String.t(),
          athanor: String.t(),
          athanor_id: String.t(),
          server: String.t(),
          generation: pos_integer(),
          epoch: pos_integer(),
          boot: String.t(),
          idle_ms: pos_integer(),
          owner_key: binary()
        }

  @typedoc """
  One process of one key, as the version that opens it names it, its
  athanor and kept home as the service is sent them (`Prima.Instance.Wire`).
  """
  @type lifetime :: %{
          athanor: String.t(),
          server: String.t(),
          generation: pos_integer(),
          epoch: pos_integer(),
          program: String.t(),
          home_id: String.t() | nil,
          key: String.t(),
          mode: :run | :terminal,
          id: LocusBackends.lifetime()
        }

  defmodule State do
    @moduledoc false
    # The root and the keys derived from it never reach a log or a crash report.
    @derive {Inspect, except: [:root, :control_key, :seal_key]}
    defstruct [
      :box,
      :url,
      :root,
      :control_key,
      :seal_key,
      :boot,
      :generation,
      :host_state,
      :inflight,
      # When the box's time to start is over, by the monotonic clock, and who
      # is told once the service is greeted, {pid, word} ("Starting").
      :starting_until,
      greeting: [],
      # Whether the service's refusal of this boot's generation was said:
      # it is said once, not at every hello it refuses.
      generation_refused: false,
      lease_ms: 30_000,
      idle_ms: 900_000,
      athanor_memory_bytes: nil,
      tick_ms: 10_000,
      disk_wait_ms: nil,
      owners: %{},
      # The `program` claim this controller holds for each owner, with
      # its CYFR (`{instance, claim}`), and the keys whose claims it is
      # giving up once the service has released their owner.
      claims: %{},
      releasing: %{},
      releases: %{},
      release_waiters: %{},
      # The epoch raises a closing gate refused, key => {instance, epoch}:
      # each owner, revoked here, is named in every renewal until its
      # raise lands.
      raises: %{},
      # Kept homes to reset or retire, by the athanor and home the service
      # is sent: {athanor, home_id} => %{instance, op, waiters}.
      homes: %{},
      # What the box routes, none of it evidence of a release ("Sessions"):
      # each lifetime a holder was given, lifetime => %{instance, holder, ended};
      # each open in flight, ref => its record, its process the record's
      # worker, monitored; each close still to be made,
      # lifetime => %{inflight, waiters, holder}, inflight the monitor of
      # the process sending it; and each close confirmed, lifetime => the
      # monitor of that holder, whose end drops it. That monitor is its
      # own: an owner let go is watched no more while its holder still runs.
      sessions: %{},
      opens: %{},
      closing: %{},
      # The lifetimes that run alone, of those held (`beside/2`).
      alone: [],
      closed: %{},
      # Each drain waiting for its CYFR's closes ("Draining a CYFR"):
      # ref => %{instance, from, timer}.
      drains: %{},
      # Lease maintenance, sent first; then syncs and status reads.
      urgent: :queue.new(),
      queue: :queue.new(),
      # The `home` and `homes` calls out beside the one in flight
      # ("Messages"), each a monitored process: pid => {job, spec, monitor};
      # and those waiting for the homes' list.
      beside: %{},
      listing: []
    ]
  end

  # ============================================================================
  # Start
  # ============================================================================

  @doc """
  Start the controller of one box. Answers `:ignore` unless `:url` is a
  non-empty URL and `:root` a 32-byte service key.

  ## Options

    * `:box` — the box's name, under which `Opus.Programs` finds it; required.
    * `:name` — the process name; required.
    * `:url`, `:root` — the service's base URL (a trailing `/` dropped) and
      its 32-byte key, from which the control and seal keys derive.
    * `:lease_ms`, `:idle_ms`, `:athanor_memory_bytes` — fixed for the
      controller's life when given; otherwise the operator's
      (`Cyfr.RuntimeConfig.backends_lease_ms/0`, `backends_idle_ms/0` and
      `athanor_program_memory_bytes/0`).
    * `:tick_ms` — the renewal cadence; default a third of the lease.
    * `:generation` — this boot's generation (`Cyfr.HostState.generation/0`);
      required.
    * `:host_state` — the host's state folder (`Cyfr.HostState.root/0`),
      whose athanor ledger the box writes; required.
    * `:disk_wait_ms` — how long a `remove_disk` waits for its answer;
      default `disk_wait_ms/0`.
  """
  def start_link(opts) do
    url = Keyword.get(opts, :url)
    root = Keyword.get(opts, :root)

    if is_binary(url) and url != "" and is_binary(root) and byte_size(root) == 32 do
      GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
    else
      :ignore
    end
  end

  @doc false
  def child_spec(opts),
    do: %{id: {__MODULE__, Keyword.fetch!(opts, :box)}, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  The backends service's report of who used what after `after_rev`
  (`Prima.LocusPool`, the pool wire), at the service `url` given the key
  `root`: a `POST` to its pool route through `Sanctum.Egress`, signed with
  its pool key (`Prima.LocusPool.pool_key/2` of `root`), read strictly
  (`Prima.LocusPool.read_answer/1`). It asks the service directly and
  nothing of a box's state, so a box at work waits for none of it.
  `{:error, :unreachable}` for no answer, `{:error, :unreadable}` for
  anything else in an answer's place.
  """
  @spec pool(String.t(), binary(), non_neg_integer()) ::
          {:ok, Prima.LocusPool.report()} | {:error, :unreachable | :unreadable}
  def pool(url, root, after_rev)
      when is_binary(url) and byte_size(root) == 32 and is_integer(after_rev) and after_rev >= 0 do
    body = Prima.LocusPool.request_body(after_rev)
    pool_key = Prima.LocusPool.pool_key(:backends, root)
    header = Prima.LocusPool.header(:backends, pool_key, System.system_time(:millisecond), body)
    headers = [{"content-type", "application/json"}, {LocusBackends.auth_header(), header}]

    opts = [
      receive_timeout: Prima.LocusPool.ask_ms(),
      private_policy: :operator,
      max_response_bytes: Prima.Limits.default_max_response_size()
    ]

    url = String.trim_trailing(url, "/") <> Prima.LocusPool.route()

    case Sanctum.Egress.pinned_request(:post, url, headers, body, opts) do
      {:ok, 200, _headers, answer} ->
        case Prima.LocusPool.read_answer(answer) do
          {:ok, report} -> {:ok, report}
          :error -> {:error, :unreadable}
        end

      {:ok, _status, _headers, _answer} ->
        {:error, :unreadable}

      {:error, _reason} ->
        {:error, :unreachable}
    end
  end

  @doc "How long `Opus.Programs.hold/1` waits on a box."
  @spec hold_timeout_ms() :: pos_integer()
  def hold_timeout_ms, do: 3 * @control_timeout_ms

  @doc "How long a release waits on a box."
  @spec release_timeout_ms() :: pos_integer()
  def release_timeout_ms, do: @release_wait_ms

  @doc "How long a holder waits on the box's close of its session: the close window and a margin."
  @spec close_timeout_ms() :: pos_integer()
  def close_timeout_ms, do: close_window_ms() + @close_call_margin_ms

  defp close_window_ms, do: LocusBackends.close_wait_ms() + @close_transport_ms

  @doc """
  A new lifetime of the key `named`, under `grant` and of its boot, its
  kept home (`home_id`, a row's id) named under the grant's CYFR.
  """
  @spec lifetime(
          grant() | map(),
          %{
            required(:program) => String.t(),
            required(:key) => String.t(),
            optional(:home_id) => String.t() | nil,
            optional(:mode) => :run | :terminal
          }
        ) :: lifetime()
  def lifetime(grant, named) do
    %{
      athanor: grant.athanor,
      server: grant.server,
      generation: grant.generation,
      epoch: grant.epoch,
      program: named.program,
      home_id: kept_home(grant.athanor, Map.get(named, :home_id)),
      key: named.key,
      mode: Map.get(named, :mode, :run),
      id: new_lifetime(grant.boot)
    }
  end

  defp kept_home(_athanor, nil), do: nil

  defp kept_home(athanor, home_id) do
    {:ok, {cyfr, _local}} = Wire.decode(athanor)
    Wire.encode_home(cyfr, home_id)
  end

  defp new_lifetime(boot), do: LocusBackends.new_lifetime(boot, :crypto.strong_rand_bytes(16))

  @doc "How long a status or a home message waits on a box."
  @spec control_timeout_ms() :: pos_integer()
  def control_timeout_ms, do: 2 * @control_timeout_ms

  @doc """
  How long a `remove_disk` waits for its answer: the service's own bound
  on one (`Prima.LocusBackends.remove_disk_wait_ms/0`) and the box's own
  wait for a control answer beyond it.
  """
  @spec disk_wait_ms() :: pos_integer()
  def disk_wait_ms, do: LocusBackends.remove_disk_wait_ms() + @control_timeout_ms

  @doc """
  How long a caller of `Opus.Programs.remove_disk/2` waits for the box:
  the removal's wait, one resend's quick refusal after a restart of the
  service, and its turn behind the one call in flight.
  """
  @spec disk_call_timeout_ms() :: pos_integer()
  def disk_call_timeout_ms, do: disk_wait_ms() + 2 * @control_timeout_ms

  # ============================================================================
  # Server
  # ============================================================================

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :root)
    generation = Keyword.fetch!(opts, :generation)
    host_state = Keyword.fetch!(opts, :host_state)

    # Without them no message could be fenced above an earlier boot's, nor
    # a disk recorded before it is made: the box refuses to start.
    unless is_integer(generation) and generation > 0 and is_binary(host_state),
      do: raise(ArgumentError, "the programs controller needs a generation and a host state")

    fixed = Keyword.take(opts, [:lease_ms, :idle_ms, :athanor_memory_bytes, :tick_ms])

    state =
      periods(fixed, %State{
        box: Keyword.fetch!(opts, :box),
        url: String.trim_trailing(Keyword.fetch!(opts, :url), "/"),
        root: root,
        control_key: LocusBackends.control_key(root),
        seal_key: LocusBackends.seal_key(root),
        generation: generation,
        host_state: host_state,
        starting_until: System.monotonic_time(:millisecond) + @starting_ms,
        disk_wait_ms: Keyword.get(opts, :disk_wait_ms, disk_wait_ms())
      })

    # So the server's stop reaches `terminate/2`.
    Process.flag(:trap_exit, true)
    send(self(), :tick)
    {:ok, state}
  end

  @impl true
  def handle_call({:hold, owner, pid}, from, state) do
    key = key_of(owner)
    epoch = owner.epoch

    cond do
      not acting?(owner.instance) ->
        {:reply, {:error, :control_plane_lost}, state}

      match?(%{epoch: registered} when registered > epoch, state.owners[key]) ->
        {:reply, {:error, :stale_epoch}, state}

      match?(
        %{epoch: ^epoch, live?: true, generation: g} when g == state.generation,
        state.owners[key]
      ) and not Map.has_key?(state.owners[key].holders, pid) ->
        # A live owner at this version answers a new holder at once: its
        # sessions are the holder's to open. A holder asking again was
        # refused by the service under its grant, so the owner is synced
        # again.
        entry = state.owners[key]
        state = put_owner(state, key, add_holder(entry, pid))
        {:reply, {:ok, grant(state, key, entry)}, state}

      true ->
        state = state |> register(key, owner, pid, from) |> enqueue({:sync, key})
        {:noreply, dispatch(state)}
    end
  end

  # An open of one lifetime ("Sessions"). Refused at once past the
  # deadline, for a holder that does not hold the owner, for an owner never
  # synced, and for a lifetime being closed or of another generation than
  # the owner's.
  def handle_call({:session_open, lifetime, holder, params, deadline}, from, state) do
    key = owner_of(lifetime)
    epoch = lifetime.epoch

    case state.owners[key] do
      %{epoch: ^epoch, generation: g, holders: %{^holder => _ref}} when g != nil ->
        open = %{
          lifetime: lifetime,
          holder: holder,
          params: params,
          deadline: deadline,
          from: from,
          timer: nil,
          worker: nil
        }

        cond do
          now_ms() >= deadline ->
            {:reply, {:error, :deadline}, state}

          g != lifetime.generation or Map.has_key?(state.closing, lifetime) or
              Map.has_key?(state.closed, lifetime) ->
            {:reply, {:error, {:refused, :lifetime_over, nil}}, state}

          refusal = beside(state, open) ->
            {:reply, {:error, refusal}, state}

          true ->
            {:noreply, start_open(state, open)}
        end

      _not_held ->
        {:reply, {:error, :not_held}, state}
    end
  end

  # A close of one lifetime, known here or not: the box owes it from here
  # until the service confirms it, and the caller hears `:ok` of that
  # confirmation alone, at once where it has come already.
  def handle_call({:session_close, lifetime}, _from, state)
      when is_map_key(state.closed, lifetime),
      do: {:reply, :ok, state}

  def handle_call({:session_close, lifetime}, {asker, _tag} = from, state) do
    state = over(state, fn named, _holder -> named == lifetime end)
    closing = Map.put_new(state.closing, lifetime, %{inflight: nil, waiters: [], holder: asker})
    closing = Map.update!(closing, lifetime, &%{&1 | waiters: [from | &1.waiters]})
    {:noreply, send_close(%{state | closing: closing}, lifetime)}
  end

  # A drain of one CYFR ("Draining a CYFR"). It is recorded before its
  # owners go, so a close that cannot even be sent fails it.
  def handle_call({:drain, instance, wait_ms}, from, state) do
    ref = make_ref()
    timer = Process.send_after(self(), {:drain_over, ref}, wait_ms)
    drain = %{instance: instance, from: from, timer: timer}
    state = %{state | drains: Map.put(state.drains, ref, drain)}

    keys =
      for {key, %{instance: owner}} <- state.owners,
          Prima.Instance.same_cyfr?(owner, instance),
          do: key

    state = Enum.reduce(keys, state, &let_go(&2, &1))

    # The closes it owed before are sent now too, not at the next tick.
    state =
      state.closing
      |> Map.keys()
      |> Enum.filter(&of_cyfr?(&1, instance))
      |> Enum.reduce(state, &send_close(&2, &1))

    {:noreply, state |> settle_drains() |> dispatch()}
  end

  def handle_call({:terminal_id, principal, owner, home_id}, from, state) do
    named = {principal, owner, home_id}

    cond do
      not acting?(owner.instance) ->
        {:reply, {:error, :control_plane_lost}, state}

      # A terminal's id carries the service's boot, so it waits for the hello.
      state.boot == nil ->
        {:noreply, state |> enqueue({:terminal_id, from, named}) |> dispatch()}

      true ->
        {:reply, {:ok, terminal_id(state, named, state.generation)}, state}
    end
  end

  def handle_call({:terminal_named, instance, id, closer}, _from, state),
    do: {:reply, named_terminal(state, instance, id, closer), state}

  # A holder is stopping: it holds the owner no more, and once no holder
  # does, this BEAM stops running it — the owner is released and the
  # claim given up with it, so the next BEAM may take it.
  def handle_call({:release, owner}, {pid, _tag} = from, state) do
    key = key_of(owner)
    epoch = owner.epoch

    {state, last?} =
      case state.owners[key] do
        nil ->
          {state, true}

        %{epoch: registered} when registered <= epoch ->
          state = over(state, fn named, holder -> holder == pid and owner_of(named) == key end)
          entry = remove_holder(state.owners[key], pid)

          if entry.holders == %{},
            do: {state |> put_owner(key, entry) |> drop_owner(key), true},
            else: {put_owner(state, key, entry), false}

        _newer ->
          {state, false}
      end

    if last? do
      state = state |> give_up_claim(key) |> pend_release(key, epoch)

      if Map.has_key?(state.releases, key) do
        state = %{
          state
          | release_waiters: Map.update(state.release_waiters, key, [from], &[from | &1])
        }

        {:noreply, state |> enqueue({:release}) |> dispatch()}
      else
        # Nothing of this owner is this controller's to end.
        {:reply, :ok, dispatch(state)}
      end
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:status, instance, {athanor_id, server_id}}, from, state) do
    key = {Wire.encode(instance, athanor_id), server_id}

    if acting?(instance),
      do: {:noreply, state |> enqueue({:status, key, from}) |> dispatch()},
      else: {:reply, {:error, :control_plane_lost}, state}
  end

  def handle_call({:greeting, pid, word}, _from, state) do
    left_ms = state.starting_until - System.monotonic_time(:millisecond)

    if state.boot == nil and left_ms > 0,
      do: {:reply, {:later, left_ms}, %{state | greeting: [{pid, word} | state.greeting]}},
      else: {:reply, :ok, state}
  end

  def handle_call(:homes, from, state) do
    {:noreply, %{state | listing: [from | state.listing]} |> enqueue({:homes}) |> dispatch()}
  end

  def handle_call({:home, instance, athanor, home_id, op}, from, state) do
    if not acting?(instance) do
      {:reply, {:error, :control_plane_lost}, state}
    else
      hkey = {Wire.encode(instance, athanor), Wire.encode_home(instance, home_id)}

      case {op, state.homes[hkey]} do
        # The home is being changed: the person asks again once that has
        # finished.
        {:reset, %{}} ->
          {:reply, {:error, :conflict}, state}

        # A retire covers a change still waiting; a reset never undoes it.
        {:retire, pending} ->
          pending = pending || %{waiters: []}
          retire = %{instance: instance, op: :retire, waiters: [from | pending.waiters]}
          homes = Map.put(state.homes, hkey, retire)
          {:noreply, %{state | homes: homes} |> enqueue({:home, hkey}) |> dispatch()}

        {:reset, nil} ->
          homes = Map.put(state.homes, hkey, %{instance: instance, op: :reset, waiters: [from]})
          {:noreply, %{state | homes: homes} |> enqueue({:home, hkey}) |> dispatch()}
      end
    end
  end

  # Each ask is sent on its own, never joined to another or sent again
  # by the box; the service answers a second one while the first runs
  # `conflict`.
  def handle_call({:remove_disk, instance, athanor, pointers}, from, state) do
    if acting?(instance),
      do: {:noreply, state |> enqueue({:disk, instance, athanor, pointers, from}) |> dispatch()},
      else: {:reply, {:error, :control_plane_lost}, state}
  end

  # The operator's retirement of a ledger entry's disk: no opening need
  # act, since it is the controller's own authority over its workers.
  def handle_call({:retire_disk, athanor}, from, state),
    do: {:noreply, state |> enqueue({:retire, athanor, from}) |> dispatch()}

  def handle_call({:release_referencing, instance, athanor_id, names}, _from, state) do
    athanor = Wire.encode(instance, athanor_id)

    keys =
      for {{^athanor, _server} = key, %{instance: owner, names: [_ | _] = referenced}} <-
            state.owners,
          Prima.Instance.same?(owner, instance),
          names == :any or Enum.any?(referenced, &(&1 in names)),
          do: key

    state = Enum.reduce(keys, state, &revoke(&2, &1))
    {:reply, Enum.map(keys, &elem(&1, 1)), state |> enqueue_release() |> dispatch()}
  end

  @impl true
  def handle_cast({:boot_seen, boot}, state) do
    {:noreply, state |> observe_boot(boot) |> dispatch()}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)

    state = if state.boot == nil, do: enqueue(state, {:hello}), else: state

    # A raise owed to an opening that has ended is no longer this box's:
    # that opening's file is read no more, so the raise would never land.
    raises =
      Map.reject(state.raises, fn {_key, {instance, _e}} -> Gate.state(instance) == :closed end)

    state = %{state | raises: raises}

    state =
      if live_keys(state) != [] or state.raises != %{},
        do: enqueue(state, {:renew}),
        else: state

    state = Enum.reduce(Map.keys(state.homes), state, &enqueue(&2, {:home, &1}))
    state = state |> enqueue_release() |> renew_claims()

    # Before a greeting a retry sends nothing and answers whoever waits.
    {:noreply, state |> retry_closing() |> dispatch()}
  end

  def handle_info({:session_opened, ref, result}, state) when is_map_key(state.opens, ref),
    do: {:noreply, session_opened(state, ref, result)}

  def handle_info({:session_opened, _ref, _result}, state), do: {:noreply, state}

  def handle_info({:open_deadline, ref}, state) when is_map_key(state.opens, ref),
    do: {:noreply, open_deadline(state, ref)}

  def handle_info({:open_deadline, _ref}, state), do: {:noreply, state}

  # A drain whose closes were not all confirmed within its wait.
  def handle_info({:drain_over, ref}, state) when is_map_key(state.drains, ref) do
    {drain, drains} = Map.pop(state.drains, ref)
    GenServer.reply(drain.from, {:error, :unanswered})
    {:noreply, %{state | drains: drains}}
  end

  def handle_info({:drain_over, _ref}, state), do: {:noreply, state}

  # A close answered lets a release it held back go.
  def handle_info({:session_closed, lifetime, result}, state),
    do: {:noreply, state |> session_closed(lifetime, result) |> enqueue_release() |> dispatch()}

  def handle_info({:beside_done, pid, result}, state) when is_map_key(state.beside, pid) do
    {{job, spec, monitor}, beside} = Map.pop(state.beside, pid)
    Process.demonitor(monitor, [:flush])
    {:noreply, %{state | beside: beside} |> settle_beside(job, spec, result) |> dispatch()}
  end

  # A call's process that died before it answered: its callers are answered
  # as refused, and the box runs on.
  def handle_info({:DOWN, _monitor, :process, pid, reason}, state)
      when is_map_key(state.beside, pid) do
    {{job, spec, _monitor}, beside} = Map.pop(state.beside, pid)
    result = {:error, {:crashed, reason}}
    {:noreply, %{state | beside: beside} |> settle_beside(job, spec, result) |> dispatch()}
  end

  def handle_info({ref, result}, %State{inflight: {ref, job, spec}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | inflight: nil} |> settle(job, spec, result) |> dispatch()}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %State{inflight: {ref, job, spec}} = state
      ) do
    result = {:error, {:crashed, reason}}
    {:noreply, %{state | inflight: nil} |> settle(job, spec, result) |> dispatch()}
  end

  # An open's process that died before it answered: its open is settled
  # as one the box could not make; one that ended normally has sent its
  # answer, which settles it. A close's process that died before it
  # answered left the close owed. Any other exit watched here is a
  # holder's, or an open's process whose open had already settled.
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Enum.find(state.opens, &match?({_ref, %{worker: ^pid}}, &1)) do
      {open, _record} when reason != :normal ->
        {:noreply, session_opened(state, open, {:error, :backends_unavailable})}

      {_open, _record} ->
        {:noreply, state}

      nil ->
        {:noreply, down(state, ref, pid)}
    end
  end

  # A job's task is linked (`Task.async/1`): one that ended normally has
  # answered, and one that crashed takes the box down, as an exit not
  # trapped would.
  def handle_info({:EXIT, _task, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _task, reason}, state), do: {:stop, reason, state}

  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  defp down(state, ref, pid) do
    case Enum.find(state.closing, &match?({_lifetime, %{inflight: ^ref}}, &1)) do
      {lifetime, _record} ->
        state
        |> session_closed(lifetime, {:error, :backends_unavailable})
        |> enqueue_release()
        |> dispatch()

      nil ->
        closed = Map.reject(state.closed, &match?({_lifetime, ^ref}, &1))
        holder_down(%{state | closed: closed}, ref, pid)
    end
  end

  # The server's stop, which stops the box after every holder and before
  # any opening (`Opus.Supervisor` follows the openings), so each CYFR's
  # file is still open: every claim the box holds is given back here with
  # no ticket, which the stop's closing gate would refuse, so the next
  # start's work takes it at once. An owner the service still runs is no
  # reason to keep one: the next controller's reconcile releases it there,
  # or its newer sync replaces it. A CYFR whose close has committed deleted
  # its claims (`Arca.JobClaims.close/1`), and the give-back finds none;
  # under a close not yet committed it ends only the lease of a claim that
  # close deletes.
  # Any other end gives nothing back, and a claim waits out its lease, or
  # goes with its opening where that ends first.
  @impl true
  def terminate(:shutdown, state), do: give_back_claims(state)
  def terminate({:shutdown, _why}, state), do: give_back_claims(state)
  def terminate(_reason, _state), do: :ok

  defp give_back_claims(state) do
    for {_key, {instance, claim}} <- state.claims, do: JobClaims.release(instance, claim)
    :ok
  end

  @impl true
  def format_status(status), do: StatusRedaction.format_status(status)

  # ============================================================================
  # Owners and holders
  # ============================================================================

  # A holder that exits, however it exits, holds its owner no more: the
  # session it recorded is closed here, since a holder killed never closed
  # it, and the last one's exit releases the owner and gives up this
  # BEAM's claim.
  defp holder_down(state, ref, pid) do
    case Enum.find(state.owners, fn {_key, entry} -> entry.holders[pid] == ref end) do
      {key, _entry} ->
        state = abandon_sessions(state, pid)
        entry = remove_holder(state.owners[key], pid)

        if entry.holders == %{} do
          state
          |> put_owner(key, entry)
          |> drop_owner(key)
          |> pend_release(key, entry.epoch)
          |> give_up_claim(key)
          |> enqueue_release()
          |> dispatch()
        else
          put_owner(state, key, entry)
        end

      nil ->
        state
    end
  end

  # A holder at the registered epoch joins the owner and waits on its sync.
  # A higher epoch replaces the owner: its holders, which hold a version
  # nothing will run again, are told to stand down, and a live one is
  # released.
  defp register(state, key, %{instance: instance, epoch: epoch}, pid, from) do
    case state.owners[key] do
      %{epoch: ^epoch} = entry ->
        put_owner(state, key, %{add_holder(entry, pid) | waiters: [from | entry.waiters]})

      previous ->
        state =
          case previous do
            nil ->
              state

            %{live?: true} ->
              notify_holders(previous, key, pid)
              state |> drop_owner(key) |> pend_release(key, previous.epoch)

            _not_live ->
              notify_holders(previous, key, pid)
              drop_owner(state, key)
          end

        put_owner(state, key, %{
          instance: instance,
          holders: %{pid => Process.monitor(pid)},
          epoch: epoch,
          generation: nil,
          live?: false,
          names: [],
          # Whether the program its sync defined loads the person's packs,
          # which its opens hold first (`Opus.Programs.Session`).
          packs: false,
          waiters: [from],
          # Whether its sync was answered lapsed and its version released
          # to be synced again (settle_job/4), once until a sync lands.
          relapsed?: false
        })
    end
  end

  defp add_holder(entry, pid) do
    if Map.has_key?(entry.holders, pid),
      do: entry,
      else: %{entry | holders: Map.put(entry.holders, pid, Process.monitor(pid))}
  end

  defp remove_holder(entry, pid) do
    case Map.pop(entry.holders, pid) do
      {nil, _holders} ->
        entry

      {ref, holders} ->
        Process.demonitor(ref, [:flush])

        %{entry | holders: holders}
    end
  end

  # Every holder but `except` is told the owner is not its to use, by the
  # local ids it names the owner with.
  defp notify_holders(entry, key, except \\ nil) do
    named = local_pair(key)

    for {pid, _ref} <- entry.holders,
        pid != except,
        do: send(pid, {Opus.Programs, :stand_down, named})

    :ok
  end

  # The key the box holds an owner under: its athanor as the service is
  # sent it, and its row.
  defp key_of(owner), do: {Wire.encode(owner.instance, owner.athanor_id), owner.server_id}

  # The local ids of an owner key, every one of which this box encoded.
  defp local_pair({athanor, server_id}), do: {local_athanor(athanor), server_id}

  defp local_athanor(athanor) do
    {:ok, {_cyfr, athanor_id}} = Wire.decode(athanor)
    athanor_id
  end

  defp put_owner(state, key, entry), do: %{state | owners: Map.put(state.owners, key, entry)}

  defp drop_owner(state, key) do
    case Map.pop(state.owners, key) do
      {nil, _owners} ->
        state

      {entry, owners} ->
        for {_pid, ref} <- entry.holders, do: Process.demonitor(ref, [:flush])
        for waiter <- entry.waiters, do: GenServer.reply(waiter, {:error, :released})

        # An owner dropped leaves its lifetimes as closes owed.
        over(%{state | owners: owners}, fn named, _holder -> owner_of(named) == key end)
    end
  end

  # A release names a version this controller ran, and it is this
  # controller's to send only while it holds the owner's claim. A BEAM
  # that stood down writes nothing more for the owner.
  defp pend_release(state, key, epoch) do
    if Map.has_key?(state.claims, key),
      do: %{state | releases: Map.update(state.releases, key, epoch, &max(&1, epoch))},
      else: state
  end

  defp enqueue_release(%State{releases: releases, releasing: releasing} = state)
       when releases == %{} and releasing == %{},
       do: state

  defp enqueue_release(state), do: enqueue(state, {:release})

  # ============================================================================
  # The owner claims
  # ============================================================================

  # The claim row lives in the owner's CYFR, so it is keyed by local ids.
  defp claim_key(key) do
    {athanor_id, server_id} = local_pair(key)
    athanor_id <> ":" <> server_id
  end

  defp hold_claim(state, key, instance, claim),
    do: %{state | claims: Map.put(state.claims, key, {instance, claim})}

  # While the server runs, the row is written only once the service has
  # released the owner running under it, which is why the two travel in one
  # job; its stop gives back every claim (`terminate/2`).
  defp give_up_claim(state, key) do
    if Map.has_key?(state.claims, key),
      do: enqueue_release(%{state | releasing: Map.put(state.releasing, key, true)}),
      else: state
  end

  defp forget_claims(state, keys) do
    %{state | claims: Map.drop(state.claims, keys), releasing: Map.drop(state.releasing, keys)}
  end

  defp giving_up(state) do
    Enum.reduce(state.releasing, %{}, fn {key, _true}, acc ->
      case state.claims[key] do
        nil -> acc
        claim -> Map.put(acc, key, claim)
      end
    end)
  end

  # The claims pass goes to the front of the queue, ahead of the tick's
  # renew: a renew names every live owner, so an owner whose CYFR no longer
  # acts must be stood down before the renew is built, never renewed.
  defp renew_claims(%State{claims: claims} = state) when claims == %{}, do: state
  defp renew_claims(state), do: enqueue_front(state, {:claims})

  # The claim is no longer this opening's: its CYFR's lease went to a later
  # opening, or the CYFR closed.
  defp stand_down(state, {_athanor, server} = key) do
    Logger.warning(
      "[Opus.Programs] the claim on #{server} is no longer this opening's; standing down"
    )

    state =
      case state.owners[key] do
        nil ->
          state

        entry ->
          Enum.each(entry.waiters, &GenServer.reply(&1, {:error, :claimed_elsewhere}))
          put_owner(state, key, %{entry | waiters: []})
      end

    let_go(state, key)
  end

  # The holders stand down and the owner is released on the service, whose
  # one controller this box is, its lifetimes left as closes owed; the
  # claim's row is left as it is, the later opening's to take.
  defp let_go(state, key) do
    state =
      case state.owners[key] do
        nil ->
          state

        entry ->
          notify_holders(entry, key)
          state |> drop_owner(key) |> pend_release(key, entry.epoch)
      end

    state |> forget_claims([key]) |> enqueue_release()
  end

  defp supersede_release(state, key, epoch) do
    state = %{state | releasing: Map.delete(state.releasing, key)}

    case state.releases do
      %{^key => pending} when pending <= epoch ->
        reply_release_waiters(%{state | releases: Map.delete(state.releases, key)}, [key])

      _ ->
        state
    end
  end

  # Out of service here first — no renewal, no grant — then released on the
  # service, and the holders told to stand down.
  defp revoke(state, key) do
    state =
      case state.owners[key] do
        nil ->
          state

        entry ->
          notify_holders(entry, key)
          state |> drop_owner(key) |> pend_release(key, entry.epoch)
      end

    give_up_claim(state, key)
  end

  defp live_keys(state) do
    for {key, %{live?: true, generation: generation}} <- state.owners,
        generation == state.generation,
        do: key
  end

  defp grant_waiters(state, key) do
    entry = state.owners[key]
    grant = grant(state, key, entry)
    Enum.each(entry.waiters, &GenServer.reply(&1, {:ok, grant}))
    put_owner(state, key, %{entry | waiters: []})
  end

  # ============================================================================
  # Openings and the service's boot
  # ============================================================================

  # Work of one CYFR goes out only while the opening it was asked under
  # holds the CYFR's lease: an ended opening's asks are refused, whatever
  # a later opening of the same CYFR holds.
  defp acting?(%Prima.Instance{activation: activation} = instance),
    do: Arca.ControlPlane.owner?(instance, activation)

  defp observe_boot(state, nil), do: state
  defp observe_boot(%State{boot: nil} = state, _boot), do: state
  defp observe_boot(%State{boot: boot} = state, boot), do: state

  defp observe_boot(state, _other) do
    Logger.warning(
      "[Opus.Programs] the backends service restarted; greeting it and syncing live owners"
    )

    forget_service(state)
  end

  # Every registered owner is synced again after the next hello.
  defp forget_service(state) do
    owners = Map.new(state.owners, fn {key, entry} -> {key, %{entry | live?: false}} end)
    enqueue(%{state | boot: nil, owners: owners}, {:hello})
  end

  # ============================================================================
  # Lanes
  # ============================================================================

  defp lane({:sync, _key}), do: :queue
  defp lane({:status, _key, _from}), do: :queue
  defp lane({:homes}), do: :queue
  defp lane(_job), do: :urgent

  defp enqueue(state, job) do
    if queued?(state, job),
      do: state,
      else: Map.update!(state, lane(job), &:queue.in(job, &1))
  end

  defp enqueue_front(state, job) do
    Map.update!(state, lane(job), fn queue ->
      :queue.in_r(job, :queue.filter(&(&1 != job), queue))
    end)
  end

  defp queued?(%State{inflight: {_ref, {:sync, key} = job, %{epoch: epoch}}} = state, job) do
    match?(%{epoch: ^epoch}, state.owners[key]) or :queue.member(job, state.queue)
  end

  defp queued?(state, job), do: :queue.member(job, Map.fetch!(state, lane(job)))

  defp next_job(state) do
    case :queue.out(state.urgent) do
      {{:value, job}, urgent} ->
        {job, %{state | urgent: urgent}}

      {:empty, _urgent} ->
        case :queue.out(state.queue) do
          {{:value, job}, queue} -> {job, %{state | queue: queue}}
          {:empty, _queue} -> :empty
        end
    end
  end

  defp dispatch(%State{inflight: nil} = state) do
    case next_job(state) do
      :empty ->
        state

      {job, state} ->
        cond do
          not job_owned?(state, job) ->
            state |> refuse(job, :control_plane_lost) |> dispatch()

          job != {:hello} and state.boot == nil ->
            state |> enqueue_front(job) |> enqueue_front({:hello}) |> dispatch()

          # One home's change, or one list, out at a time; a later ask
          # for it is answered with it.
          beside?(job) and out_beside?(state, job) ->
            dispatch(state)

          true ->
            case prepare(job, state) do
              :skip ->
                dispatch(state)

              {:send, spec} ->
                # The keys reach the task through its closure only.
                keys = %{control: state.control_key, seal: state.seal_key}

                if beside?(job) do
                  state |> send_beside(job, spec, keys) |> dispatch()
                else
                  task = Task.async(fn -> perform(spec, keys) end)
                  %{state | inflight: {task.ref, job, spec}}
                end
            end
        end
    end
  end

  defp dispatch(state), do: state

  # A job of one CYFR's owner, home, disk or terminal goes out only while
  # this BEAM owns that CYFR; the box's own jobs speak for every owner.
  defp job_owned?(state, job) do
    case job_instance(state, job) do
      nil -> true
      instance -> acting?(instance)
    end
  end

  defp job_instance(state, {:sync, key}), do: get_in(state.owners, [key, :instance])
  defp job_instance(state, {:home, hkey}), do: get_in(state.homes, [hkey, :instance])
  defp job_instance(_state, {:disk, instance, _athanor, _pointers, _from}), do: instance
  defp job_instance(_state, {:terminal_id, _from, {_principal, owner, _home}}), do: owner.instance
  defp job_instance(_state, _job), do: nil

  # The calls whose work on the service may take minutes, sent beside the
  # one call the box waits on ("Messages").
  defp beside?(job), do: elem(job, 0) in [:home, :homes, :disk, :retire]

  defp out_beside?(state, job),
    do: Enum.any?(state.beside, &match?({_pid, {^job, _spec, _monitor}}, &1))

  # Monitored and never linked, as a close's process is: one that dies
  # answers its callers as refused and takes nothing else down.
  defp send_beside(state, job, spec, keys) do
    box = self()

    {pid, monitor} =
      spawn_monitor(fn -> send(box, {:beside_done, self(), perform(spec, keys)}) end)

    %{state | beside: Map.put(state.beside, pid, {job, spec, monitor})}
  end

  defp refuse(state, {:sync, key}, reason) do
    case state.owners[key] do
      %{waiters: [_ | _] = waiters} = entry ->
        Enum.each(waiters, &GenServer.reply(&1, {:error, reason}))
        state = put_owner(state, key, %{entry | waiters: []})
        if entry.live?, do: state, else: state |> drop_owner(key) |> give_up_claim(key)

      _other ->
        state
    end
  end

  defp refuse(state, {:status, _key, from}, reason) do
    GenServer.reply(from, {:error, reason})
    state
  end

  defp refuse(state, {:release}, reason) do
    state
    |> reply_release_waiters(Map.keys(state.release_waiters))
    |> lapse_unreleased(Map.keys(state.releases), reason)
  end

  defp refuse(state, {:home, hkey}, reason), do: home_failed(state, hkey, reason)

  defp refuse(state, {:disk, _instance, _athanor, _pointers, from}, reason) do
    GenServer.reply(from, {:error, reason})
    state
  end

  defp refuse(state, {:retire, _athanor, from}, reason) do
    GenServer.reply(from, {:error, reason})
    state
  end

  defp refuse(state, {:terminal_id, from, _named}, reason) do
    GenServer.reply(from, {:error, reason})
    state
  end

  defp refuse(state, {:homes}, reason) do
    Enum.each(state.listing, &GenServer.reply(&1, {:error, reason}))
    %{state | listing: []}
  end

  defp refuse(state, _job, _reason), do: state

  defp refuse_queued(state, reason) do
    jobs = :queue.to_list(state.urgent) ++ :queue.to_list(state.queue)

    Enum.reduce(
      jobs,
      %{state | urgent: :queue.new(), queue: :queue.new()},
      &refuse(&2, &1, reason)
    )
  end

  # ============================================================================
  # Building messages
  # ============================================================================

  defp base_spec(state, kind) do
    %{
      kind: kind,
      url: state.url,
      cyfr_boot: Prima.Boot.id(),
      boot: state.boot,
      generation: state.generation,
      seq: System.unique_integer([:monotonic, :positive]),
      lease_ms: state.lease_ms
    }
  end

  defp prepare({:hello}, state) do
    body = %{type: :hello, g: state.generation, cyfr_boot: Prima.Boot.id()}
    {:send, state |> base_spec(:hello) |> Map.merge(%{boot: "-", body: body})}
  end

  defp prepare({:reconcile}, state) do
    keep =
      for {athanor, server} = key <- live_keys(state),
          do: %{athanor: athanor, server: server, e: state.owners[key].epoch}

    {:send, state |> base_spec(:reconcile) |> Map.put(:body, %{type: :reconcile, keep: keep})}
  end

  defp prepare({:terminal_id, from, named}, state) do
    GenServer.reply(from, {:ok, terminal_id(state, named, state.generation)})
    :skip
  end

  defp prepare({:sync, key}, state) do
    case state.owners[key] do
      nil ->
        :skip

      # A lapsed version is synced again only once its release has landed
      # (settle_job/4), which a close of the owner still out holds back.
      %{relapsed?: true} when is_map_key(state.releases, key) ->
        :skip

      entry ->
        {athanor, server_id} = key

        spec =
          state
          |> base_spec(:sync)
          |> Map.merge(%{
            instance: entry.instance,
            athanor: athanor,
            athanor_id: local_athanor(athanor),
            server_id: server_id,
            epoch: entry.epoch,
            idle_ms: state.idle_ms,
            athanor_memory_bytes: state.athanor_memory_bytes,
            host_state: state.host_state
          })
          |> Map.put(:claim_lease_ms, state.lease_ms)

        {:send, spec}
    end
  end

  defp prepare({:claims}, %State{claims: claims}) when claims == %{}, do: :skip

  defp prepare({:claims}, state),
    do:
      {:send,
       state
       |> base_spec(:claims)
       |> Map.merge(%{claims: state.claims, claim_lease_ms: state.lease_ms})}

  # A renewal names every live owner, and each whose epoch raise is owed.
  defp prepare({:renew}, state) do
    live = Map.new(live_keys(state), &{&1, state.owners[&1]})
    owed = Map.drop(state.raises, Map.keys(live))

    if live == %{} and owed == %{} do
      :skip
    else
      named = Map.merge(Map.new(live, fn {key, e} -> {key, {e.instance, e.epoch}} end), owed)
      owners = Map.new(named, fn {key, {_instance, epoch}} -> {key, epoch} end)
      instances = Map.new(named, fn {key, {instance, _epoch}} -> {key, instance} end)

      {:send,
       state
       |> base_spec(:renew)
       |> Map.merge(%{owners: owners, instances: instances, owed: owed})}
    end
  end

  # A release never outruns a close the box has out for the same owner: it
  # waits for the close's answer (`session_closed/3` enqueues it again).
  defp prepare({:release}, state) do
    held = closes_out(state)
    releases = Map.drop(state.releases, MapSet.to_list(held))
    giving_up = Map.drop(giving_up(state), MapSet.to_list(held))

    if releases == %{} and giving_up == %{} do
      :skip
    else
      owners =
        for {{athanor, server}, epoch} <- releases,
            do: %{athanor: athanor, server: server, e: epoch}

      spec =
        state
        |> base_spec(:release)
        |> Map.merge(%{
          releases: releases,
          giving_up: giving_up,
          body: %{type: :release, owners: owners}
        })

      {:send, spec}
    end
  end

  defp prepare({:home, {athanor, home_id} = hkey}, state) do
    case state.homes[hkey] do
      nil ->
        :skip

      %{op: op, waiters: waiters} ->
        body = %{
          type: :home,
          op: op,
          athanor: athanor,
          home_id: home_id,
          athanor_memory_bytes: state.athanor_memory_bytes
        }

        spec =
          Map.merge(base_spec(state, :home), %{
            body: body,
            home: hkey,
            op: op,
            host_state: state.host_state
          })

        {:send, Map.put(spec, :waiters, waiters)}
    end
  end

  # `athanor` is the local id the archive is read by; the service is sent
  # its encoding, which its answer names.
  defp prepare({:disk, instance, athanor, _pointers, _from}, state) do
    spec =
      Map.merge(base_spec(state, :remove_disk), %{
        instance: instance,
        athanor: athanor,
        wait_ms: state.disk_wait_ms
      })

    body = %{type: :remove_disk, athanor: Wire.encode(instance, athanor)}
    {:send, Map.put(spec, :body, body)}
  end

  defp prepare({:retire, athanor, _from}, state) do
    spec = Map.put(base_spec(state, :retire_disk), :wait_ms, state.disk_wait_ms)
    {:send, Map.put(spec, :body, %{type: :remove_disk, athanor: athanor})}
  end

  defp prepare({:homes}, state) do
    spec = Map.put(base_spec(state, :homes), :body, %{type: :homes})
    {:send, Map.put(spec, :waiters, state.listing)}
  end

  defp prepare({:status, {athanor, server}, from}, state) do
    if LocusBackends.max_status_owners() < 1 do
      GenServer.reply(from, {:error, :too_many_owners})
      :skip
    else
      body = %{type: :status, owners: [%{athanor: athanor, server: server}]}
      {:send, state |> base_spec(:status) |> Map.put(:body, body)}
    end
  end

  # A claim's owner is the opening that holds its CYFR's lease now, read
  # in the job for each claim asked for: the box lives across openings.
  # nil with no opening, which claims nothing. `cyfr_boot` stays the BEAM's
  # boot on the service's wire.
  defp claim_owner_of(instance) do
    case Arca.ControlPlane.owner(instance) do
      {:ok, activation} -> activation
      :none -> nil
    end
  end

  # ============================================================================
  # Performing: store reads, vault reads and HTTP, in the task
  # ============================================================================

  # A raised exception is reported by its module only: its message can carry
  # a resolved env value.
  defp perform(spec, keys) do
    do_perform(spec, keys)
  rescue
    error -> {:error, {:crashed, error.__struct__}}
  catch
    kind, _reason -> {:error, {:crashed, kind}}
  end

  defp do_perform(%{kind: :sync} = spec, keys) do
    case claim_owner(spec, claim_owner_of(spec.instance)) do
      {:ok, claim} -> {:claimed, claim, ledgered(spec, fn -> sync_claimed(spec, keys) end)}
      refused -> refused
    end
  end

  # A retire makes no disk (the keeper answers a folder no disk holds
  # absent), so it is not recorded first.
  defp do_perform(%{kind: :home, op: :retire} = spec, keys),
    do: post(spec, keys.control, spec.body)

  defp do_perform(%{kind: :home} = spec, keys),
    do: ledgered(spec, fn -> post(spec, keys.control, spec.body) end)

  defp do_perform(%{kind: :claims} = spec, _keys) do
    {:claims_held, Map.new(spec.claims, &{elem(&1, 0), keep_claim(&1, spec)})}
  end

  defp do_perform(%{kind: :renew} = spec, keys) do
    case fenced(spec.instances, Map.keys(spec.owners)) do
      # Every CYFR's read failed.
      {rows, [_ | _]} when rows == %{} ->
        {:error, :store_unavailable}

      # The pairs of a CYFR whose read failed are neither renewed nor
      # fenced out this round: the next round reads them again.
      {rows, unread} ->
        {kept, fenced_out} =
          rows
          |> Map.keys()
          |> Enum.split_with(&passes_fence?(rows[&1], spec.owners[&1]))

        {answer, unraised} =
          if kept == [], do: {:nothing_to_renew, []}, else: renew(spec, keys.control, kept)

        # Still owed: each raise refused now, and each owed one this round
        # did not ask, its CYFR unread or the renewal unanswered.
        unasked = if match?({:http, 200, _boot, _body}, answer), do: unread, else: unread ++ kept

        {:renewed, answer, fenced_out,
         unraised ++ Enum.filter(unasked, &is_map_key(spec.owed, &1))}
    end
  end

  defp do_perform(%{kind: :release} = spec, keys) do
    answer =
      if spec.releases == %{},
        do: :nothing_to_release,
        else: post(spec, keys.control, spec.body)

    {:released, answer, released_claims(spec, answer)}
  end

  # The athanor is read archived at every try, before anything is sent: a
  # reopened one, or one that cannot be read, is asked nothing.
  defp do_perform(%{kind: :remove_disk} = spec, keys) do
    case Sanctum.Tenancy.Athanors.get(spec.instance, spec.athanor) do
      {:ok, %{status: "archived"}} -> post(spec, keys.control, spec.body)
      {:ok, %{}} -> :not_archived
      {:error, :not_found} -> :not_archived
      {:error, _unread} -> :athanor_unread
    end
  end

  defp do_perform(spec, keys), do: post(spec, keys.control, spec.body)

  # The athanor is in the host's ledger, durably, before the service hears
  # of work that can make its disk.
  defp ledgered(spec, send) do
    athanor = if spec.kind == :sync, do: spec.athanor, else: spec.body.athanor

    case Cyfr.HostState.record_athanor(spec.host_state, athanor) do
      :ok ->
        send.()

      {:error, reason} ->
        Logger.error(
          "[Opus.Programs] the athanor ledger could not be written, so nothing is sent: " <>
            inspect(reason)
        )

        {:error, :backends_unavailable}
    end
  end

  defp sync_claimed(spec, keys) do
    owner = %{athanor_id: spec.athanor_id, server_id: spec.server_id, epoch: spec.epoch}

    with {:ok, row} <- fence_one(spec.instance, owner),
         {:ok, definition} <- Definition.validate(Definition.of_row(row)),
         {:ok, program} <- Definition.program(row, definition),
         {:ok, sealed} <- seal_env(spec, keys.seal, program) do
      # A definition's warnings never stop its program: the administrator
      # was told when it was saved, and each sync says so once in the log.
      for warning <- Definition.warnings(definition) do
        Logger.warning(
          "[Opus.Programs] server #{spec.server_id} of athanor " <>
            "#{spec.athanor_id} starts with a warning: #{warning}"
        )
      end

      body = %{
        type: :sync,
        owner: %{athanor: spec.athanor, server: spec.server_id},
        athanor_memory_bytes: spec.athanor_memory_bytes,
        e: spec.epoch,
        lease_ms: spec.lease_ms,
        idle_ms: spec.idle_ms,
        programs: [Definition.wire(program)],
        sealed: sealed
      }

      case post(spec, keys.control, body) do
        {:http, _status, _boot, _body} = answer ->
          {:synced, answer, Definition.entry_names(definition), program.packs}

        error ->
          error
      end
    end
  end

  defp claim_owner(_spec, nil), do: {:error, :claim_unavailable}

  defp claim_owner(spec, acting) do
    claimed =
      with {:ok, answer} <-
             Gate.held(spec.instance, fn ->
               JobClaims.claim(
                 spec.instance,
                 @claim_kind,
                 claim_key({spec.athanor, spec.server_id}),
                 acting,
                 spec.claim_lease_ms
               )
             end),
           do: answer

    case claimed do
      {:ok, claim} -> {:ok, claim}
      {:busy, _peers} -> {:error, :claimed_elsewhere}
      # The owner read for this job no longer acts: as with no owner.
      {:error, :not_owner} -> {:error, :claim_unavailable}
      # Closed since its owner was read: as with no owner.
      {:error, :instance_closed} -> {:error, :claim_unavailable}
      {:error, :database_error} -> {:error, :claim_unavailable}
      # Its gate refused the claim a ticket: the CYFR closes, or has closed.
      {:error, refused} when refused in [:closing, :closed] -> {:error, :claim_unavailable}
    end
  end

  # A claim taken for an opening that no longer acts is that opening's,
  # never this one's: it is not renewed, whatever its lease says. One of
  # an opening that closes is left as it is for this round, and one of an
  # opening that has ended is lost.
  defp keep_claim({key, {instance, claim}}, spec) do
    case Gate.held(instance, fn ->
           keep_claim(key, instance, claim, claim_owner_of(instance), spec)
         end) do
      {:ok, verdict} -> verdict
      {:error, :closing} -> :unverified
      {:error, :closed} -> :lost
    end
  end

  defp keep_claim(_key, _instance, %{owner: owner}, acting, _spec) when owner != acting,
    do: :lost

  defp keep_claim(key, instance, claim, acting, spec) do
    case JobClaims.renew(instance, claim, spec.claim_lease_ms) do
      {:ok, renewed} -> {:ok, {instance, renewed}}
      :taken -> :lost
      :lapsed -> retake_claim(key, instance, acting, spec)
      # Closed since its owner was read: the claim is that opening's, and
      # the pass's other claims still answer.
      {:error, :instance_closed} -> :lost
      {:error, :database_error} -> :unverified
    end
  end

  defp retake_claim(_key, _instance, nil, _spec), do: :unverified

  defp retake_claim(key, instance, acting, spec) do
    case JobClaims.claim(instance, @claim_kind, claim_key(key), acting, spec.claim_lease_ms) do
      {:ok, claim} -> {:ok, {instance, claim}}
      {:busy, _peers} -> :lost
      # The opening the claim was kept for no longer acts: not this one's.
      {:error, :not_owner} -> :lost
      {:error, :instance_closed} -> :lost
      {:error, :database_error} -> :unverified
    end
  end

  defp released_claims(spec, answer) do
    landed? =
      match?({:http, 200, _boot, %{released: _}}, answer) or answer == :nothing_to_release

    # A give-back its CYFR's closing gate refuses is asked again next
    # round; an ended opening's claim went with it.
    Enum.flat_map(spec.giving_up, fn {key, {instance, claim}} ->
      if landed? or not Map.has_key?(spec.releases, key) do
        case Gate.held(instance, fn -> JobClaims.release(instance, claim) end) do
          {:error, :closing} -> []
          _given_back_or_ended -> [key]
        end
      else
        []
      end
    end)
  end

  # An owner the service no longer knows lapsed there: its epoch is raised,
  # so the grant its holders hold names a version nothing will run again.
  # Answers the renewal's answer and the owners whose raise a closing gate
  # refused.
  defp renew(spec, control_key, kept) do
    owners =
      for {athanor, server} = key <- kept,
          do: %{athanor: athanor, server: server, e: spec.owners[key]}

    body = %{type: :renew, lease_ms: spec.lease_ms, owners: owners}
    answer = post(spec, control_key, body)

    unraised =
      case answer do
        {:http, 200, _boot, %{unknown: unknown}} ->
          for %{athanor: athanor, server: server, e: epoch} <- unknown,
              key = {athanor, server},
              Map.has_key?(spec.instances, key),
              raise_epoch(spec.instances[key], athanor, server, epoch) == {:error, :closing},
              do: key

        _unanswered ->
          []
      end

    {answer, unraised}
  end

  defp raise_epoch(instance, athanor, server, epoch) do
    ctx =
      Sanctum.Context.internal(instance,
        via: :system,
        athanor_id: local_athanor(athanor),
        scope: :athanor
      )

    Gate.held(instance, fn ->
      Arca.ProgramStorage.bump_epoch(Sanctum.Context.actor(ctx), server, epoch)
    end)
  end

  defp fence_one(instance, owner) do
    key = {owner.athanor_id, owner.server_id}

    case Arca.ProgramStorage.fenced(instance, [key]) do
      {:ok, rows} -> fence_verdict(rows[key], owner.epoch)
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  # The fences of owners of several CYFRs, each read from its own: the
  # fence of every pair whose CYFR answered, a pair it does not hold
  # included (as nil), and the pairs whose CYFR's read failed. One CYFR's
  # failing store holds back its own owners alone. Each CYFR's store is
  # read by its local ids; the fences are answered by the box's keys.
  defp fenced(instances, pairs) do
    pairs
    |> Enum.group_by(&instances[&1])
    |> Enum.reduce({%{}, []}, fn {instance, owned}, {rows, unread} ->
      case Arca.ProgramStorage.fenced(instance, Enum.map(owned, &local_pair/1)) do
        {:ok, read} -> {Map.merge(rows, Map.new(owned, &{&1, read[local_pair(&1)]})), unread}
        {:error, _} -> {rows, owned ++ unread}
      end
    end)
  end

  defp fence_verdict(nil, _epoch), do: {:error, :not_found}
  defp fence_verdict(%{athanor_active: false}, _epoch), do: {:error, :archived}
  defp fence_verdict(%{row: %{epoch: epoch, enabled: true} = row}, epoch), do: {:ok, row}
  defp fence_verdict(%{row: %{enabled: false}}, _epoch), do: {:error, :disabled}
  defp fence_verdict(_fenced, _epoch), do: {:error, :stale_epoch}

  defp passes_fence?(fenced, epoch), do: match?({:ok, _row}, fence_verdict(fenced, epoch))

  # The sealed env is keyed by the program's wire name, as a sync names it.
  defp seal_env(spec, seal_key, program) do
    owner = %{
      athanor: spec.athanor,
      server: spec.server_id,
      generation: spec.generation,
      epoch: spec.epoch
    }

    with :ok <- check_env(spec.instance, spec.athanor_id, program.env),
         {:ok, env} <- unseal_env(spec.instance, spec.athanor_id, program.env) do
      LocusBackends.seal(seal_key, owner, spec.boot, Jason.encode!(%{program.name => env}))
    end
  end

  # From metadata alone (`Sanctum.Vault.disclosed?/2`): a reference this
  # server does not resolve, or an entry missing, inactive or attach-only,
  # refuses the sync before any entry is unsealed.
  defp check_env(instance, athanor_id, env) do
    ctx =
      Sanctum.Context.internal(instance, via: :system, athanor_id: athanor_id, scope: :athanor)

    Enum.find_value(env, :ok, fn {name, value} ->
      case VaultRef.classify(value) do
        {:vault, %{name: entry}} ->
          cond do
            Sanctum.Vault.disclosed?(ctx, entry) -> nil
            active?(instance, athanor_id, entry) -> {:error, :disclosure_refused}
            true -> {:error, {:env_unresolved, name}}
          end

        :unresolved ->
          {:error, {:env_unresolved, name}}

        :literal ->
          nil
      end
    end)
  end

  defp active?(instance, athanor_id, entry) do
    match?(
      {:ok, %{^entry => {_rev, _digest}}},
      Sanctum.VaultReader.revisions(instance, athanor_id, [entry])
    )
  end

  defp unseal_env(instance, athanor_id, env) do
    Enum.reduce_while(env, {:ok, %{}}, fn {name, value}, {:ok, acc} ->
      case resolve_value(instance, athanor_id, value) do
        {:ok, resolved} -> {:cont, {:ok, Map.put(acc, name, resolved)}}
        {:error, :disclosure_refused} -> {:halt, {:error, :disclosure_refused}}
        :error -> {:halt, {:error, {:env_unresolved, name}}}
      end
    end)
  end

  defp resolve_value(instance, athanor_id, value) do
    case VaultRef.classify(value) do
      {:vault, %{name: entry} = template} ->
        case Sanctum.VaultReader.unseal_disclosed(instance, athanor_id, entry) do
          {:ok, fields} when map_size(fields) == 1 ->
            {:ok, VaultRef.render(template, fields |> Map.values() |> hd())}

          {:error, :disclosure_refused} ->
            {:error, :disclosure_refused}

          _ ->
            :error
        end

      :unresolved ->
        :error

      :literal ->
        {:ok, value}
    end
  end

  defp post(spec, control_key, message) do
    control = %{
      generation: spec.generation,
      seq: spec.seq,
      cyfr_boot: spec.cyfr_boot,
      boot: spec.boot,
      ts: System.os_time(:millisecond)
    }

    with {:ok, body} <- encode(message),
         {:ok, header} <- LocusBackends.control_header(control_key, control, body) do
      headers = [{"content-type", "application/json"}, {LocusBackends.auth_header(), header}]

      opts = [
        receive_timeout: Map.get(spec, :wait_ms, @control_timeout_ms),
        private_policy: :operator,
        max_response_bytes: answer_bytes(message.type)
      ]

      url = spec.url <> LocusBackends.route(:control)

      case Sanctum.Egress.pinned_request(:post, url, headers, body, opts) do
        {:ok, 200, resp_headers, resp_body} ->
          {:http, 200, boot_header(resp_headers), read_answer(message.type, resp_body)}

        {:ok, status, resp_headers, resp_body} ->
          {:http, status, boot_header(resp_headers), read_refusal(resp_body)}

        {:error, {:response_too_large, _read, _limit} = reason} ->
          {:error, reason}

        {:error, reason} ->
          {:error, {:transport, reason}}
      end
    end
  end

  defp encode(message) do
    case LocusBackends.encode_control(message) do
      {:ok, body} -> {:ok, body}
      {:error, {:too_large, :control, _bytes, max}} -> {:error, {:control_too_large, max}}
      {:error, error} -> {:error, LocusBackends.refusal_for(error)}
    end
  end

  defp answer_bytes(:status), do: LocusBackends.max_status_answer_bytes()
  defp answer_bytes(_type), do: LocusBackends.max_control_bytes()

  defp read_answer(type, body) do
    case LocusBackends.read_answer(type, body) do
      {:ok, answer} -> answer
      {:error, error} -> {:unreadable, error}
    end
  end

  defp read_refusal(body) do
    case LocusBackends.read_refusal(body) do
      {:ok, refusal} -> {:refused, LocusBackends.code(refusal)}
      {:error, error} -> {:unreadable, error}
    end
  end

  @doc false
  # The service boot id a response names, from its `x-cyfr-boot` header.
  @spec boot_header([{String.t(), String.t()}]) :: String.t() | nil
  def boot_header(headers) do
    name = LocusBackends.boot_header()

    Enum.find_value(headers, fn {header, value} ->
      if String.downcase(to_string(header)) == name, do: to_string(value)
    end)
  end

  # ============================================================================
  # Settling answers
  # ============================================================================

  defp settle(state, {:hello} = job, spec, result), do: settle_job(state, job, spec, result)

  defp settle(state, job, spec, result) do
    boot = answer_boot(result)
    state = observe_boot(state, boot)

    if resent?(job, spec, boot, result),
      do: enqueue_front(state, job),
      else: settle_job(state, job, spec, result)
  end

  # A home or homes answer tells the box a boot only while the box still
  # speaks to the boot it was sent to: one held past a restart the box has
  # since greeted settles its caller alone. One overtaken by a later
  # message was applied nowhere, and is sent again under a new sequence.
  defp settle_beside(state, job, spec, result) do
    boot = answer_boot(result)
    state = if state.boot == spec.boot, do: observe_boot(state, boot), else: state

    cond do
      resent?(job, spec, boot, result) -> enqueue_front(state, job)
      refusal(result) == :stale_control -> enqueue_front(state, job)
      true -> settle_job(state, job, spec, result)
    end
  end

  # A home, homes or status call the service refused for a boot it no
  # longer runs is sent again, after the box greets the boot the answer
  # names: a restart of the service fails none of them, and the boot that
  # answered never refuses the same call twice.
  defp resent?(job, spec, boot, result)
       when elem(job, 0) in [:home, :homes, :disk, :retire, :status],
       do: stale_boot?(spec.boot, boot) and refusal(result) == :stale_boot

  defp resent?(_job, _spec, _boot, _result), do: false

  defp stale_boot?(sent_under, answered), do: is_binary(answered) and answered != sent_under

  defp answer_boot({:http, _status, boot, _body}), do: boot
  defp answer_boot({:synced, answer, _names, _packs}), do: answer_boot(answer)
  defp answer_boot({:renewed, answer, _fenced_out, _owed}), do: answer_boot(answer)
  defp answer_boot({:claimed, _claim, result}), do: answer_boot(result)
  defp answer_boot({:released, answer, _given_up}), do: answer_boot(answer)
  defp answer_boot(_result), do: nil

  defp settle_job(
         state,
         {:hello},
         spec,
         {:http, 200, _boot, %{boot: boot}}
       ) do
    Logger.info(
      "[Opus.Programs] greeted the backends service #{boot} under generation #{spec.generation}"
    )

    for {pid, word} <- state.greeting, do: send(pid, word)

    state = %{
      state
      | boot: boot,
        generation: spec.generation,
        generation_refused: false,
        greeting: []
    }

    resyncs = for {key, %{live?: false}} <- state.owners, do: {:sync, key}

    resyncs
    |> Enum.reverse()
    |> Enum.reduce(state, &enqueue_front(&2, &1))
    |> enqueue_front({:reconcile})
    |> retry_closing()
  end

  defp settle_job(state, {:hello}, spec, result) do
    state
    |> hello_refused(spec, refusal(result), result)
    |> refuse_queued(:backends_unavailable)
  end

  defp settle_job(state, {:reconcile}, _spec, {:http, 200, _boot, %{released: released}}) do
    if released != [],
      do: Logger.info("[Opus.Programs] reconcile released #{length(released)} owners")

    reply_release_waiters(%{state | releases: %{}}, Map.keys(state.release_waiters))
  end

  defp settle_job(state, {:reconcile}, _spec, result) do
    log_failure("reconcile", result)
    state
  end

  defp settle_job(state, {:sync, key} = job, spec, {:claimed, claim, result}),
    do: state |> hold_claim(key, spec.instance, claim) |> settle_job(job, spec, result)

  defp settle_job(state, {:claims}, _spec, {:claims_held, verdicts}) do
    Enum.reduce(verdicts, state, fn
      {key, {:ok, {instance, claim}}}, acc -> hold_claim(acc, key, instance, claim)
      {key, :lost}, acc -> stand_down(acc, key)
      {_key, :unverified}, acc -> acc
    end)
  end

  defp settle_job(state, {:claims}, _spec, result) do
    log_failure("claims", result)
    state
  end

  defp settle_job(
         state,
         {:sync, key},
         spec,
         {:synced, {:http, 200, _boot, %{status: _status}}, names, packs}
       ) do
    case state.owners[key] do
      %{epoch: epoch} = entry when epoch == spec.epoch ->
        entry = %{
          entry
          | live?: true,
            relapsed?: false,
            generation: spec.generation,
            names: names,
            packs: packs
        }

        state =
          state
          |> put_owner(key, entry)
          |> supersede_release(key, epoch)

        entry = state.owners[key]

        if entry.waiters == [] do
          grant = grant(state, key, entry)
          for {pid, _ref} <- entry.holders, do: send(pid, {Opus.Programs, :owner, grant})
          state
        else
          grant_waiters(state, key)
        end

      # Its last holder left while the sync was out, before a claim stood
      # here to give up: it is given up now, as the last holder's exit does.
      nil ->
        state |> give_up_claim(key) |> pend_release(key, spec.epoch) |> enqueue_release()

      # A newer epoch runs under the same claim.
      _replaced ->
        state |> pend_release(key, spec.epoch) |> enqueue_release()
    end
  end

  defp settle_job(state, {:sync, key}, spec, result) do
    reason = refusal(result)

    case state.owners[key] do
      %{epoch: epoch} when epoch != spec.epoch ->
        release_unanswered(state, key, spec, result)

      nil ->
        state |> give_up_claim(key) |> release_unanswered(key, spec, result)

      _entry when reason == :stale_boot ->
        enqueue(state, {:sync, key})

      # The service holds this version lapsed: its lease ran out with no
      # renewal (a machine that slept, a controller held past it). Its
      # release retires it there, and the same version, synced once that
      # release has landed, is admitted afresh, its waiters answered by
      # that sync: no holder, claim or epoch moves. A second lapse in a
      # row is refused as any other.
      %{relapsed?: false} = entry when reason == :lapsed ->
        state
        |> put_owner(key, %{entry | relapsed?: true, live?: false})
        |> pend_release(key, spec.epoch)
        |> enqueue_release()

      entry ->
        log_failure("sync", result)
        Enum.each(entry.waiters, &GenServer.reply(&1, {:error, reason}))
        # A re-sync this controller started failed: the holders hold a grant
        # the service no longer honours.
        if entry.waiters == [], do: notify_holders(entry, key)

        state
        |> put_owner(key, %{entry | waiters: []})
        |> drop_owner(key)
        |> give_up_claim(key)
        |> release_unanswered(key, spec, result)
    end
  end

  defp settle_job(state, {:renew}, spec, {:renewed, answer, fenced_out, owed}) do
    raises = Map.new(owed, &{&1, {spec.instances[&1], spec.owners[&1]}})
    state = Enum.reduce(fenced_out, %{state | raises: raises}, &revoke(&2, &1))

    state =
      case answer do
        {:http, 200, _boot, %{unknown: unknown}} ->
          Enum.reduce(unknown, state, &lapsed(&2, &1, owed))

        :nothing_to_renew ->
          state

        other ->
          log_failure("renew", other)
          state
      end

    enqueue_release(state)
  end

  defp settle_job(state, {:renew}, _spec, result) do
    log_failure("renew", result)
    state
  end

  defp settle_job(state, {:release} = job, spec, {:released, answer, given_up}),
    do: state |> forget_claims(given_up) |> settle_job(job, spec, answer)

  defp settle_job(state, {:release}, spec, :nothing_to_release),
    do: reply_release_waiters(state, Map.keys(spec.releases))

  # A lapsed owner whose release landed is synced again now.
  defp settle_job(state, {:release}, spec, {:http, 200, _boot, %{released: _released}}) do
    releases =
      Enum.reduce(spec.releases, state.releases, fn {key, epoch}, acc ->
        case acc do
          %{^key => pending} when pending <= epoch -> Map.delete(acc, key)
          _ -> acc
        end
      end)

    state = reply_release_waiters(%{state | releases: releases}, Map.keys(spec.releases))

    for {key, %{relapsed?: true}} <- state.owners,
        is_map_key(spec.releases, key) and not is_map_key(releases, key),
        reduce: state do
      state -> enqueue(state, {:sync, key})
    end
  end

  # A release refused for a boot the service no longer runs is followed by
  # the hello and its reconcile, which retires a lapsed owner too.
  defp settle_job(state, {:release}, spec, result) do
    reason = refusal(result)
    if reason != :stale_boot, do: log_failure("release", result)
    state = reply_release_waiters(state, Map.keys(spec.releases))

    if reason == :stale_boot,
      do: state,
      else: lapse_unreleased(state, Map.keys(spec.releases), reason)
  end

  # A home message the service answered settles the callers that waited
  # when it was sent, and no one else: a caller that asked later, or a
  # retire that took over a reset, is sent a message of its own.
  defp settle_job(state, {:home, hkey}, spec, {:http, 200, _boot, %{home_id: _, state: _}}) do
    case state.homes[hkey] do
      nil ->
        state

      %{op: op, waiters: waiters} = pending ->
        Enum.each(spec.waiters, &GenServer.reply(&1, :ok))

        case waiters -- spec.waiters do
          [] when op == spec.op ->
            %{state | homes: Map.delete(state.homes, hkey)}

          rest ->
            homes = Map.put(state.homes, hkey, %{pending | waiters: rest})
            enqueue(%{state | homes: homes}, {:home, hkey})
        end
    end
  end

  defp settle_job(state, {:home, hkey}, spec, result) do
    log_failure("home", result)
    home_failed(state, hkey, refusal(result), spec.waiters)
  end

  # A removal says what became of the disk only by its answer for the
  # athanor asked or a `conflict`; a refusal before anything was sent says
  # nothing was. Any other end of one sent leaves its outcome unknown.
  defp settle_job(
         state,
         {:disk, instance, athanor, pointers, from},
         %{body: %{athanor: asked}},
         {:http, 200, _boot, %{athanor: asked, state: disk}}
       ) do
    # A disk the keeper has retired leaves the ledger.
    if disk == :removed, do: forget_athanor(state, asked)
    tell_threads(instance, athanor, pointers, from, {:ok, disk})
    revoke_athanor(state, instance, athanor)
  end

  defp settle_job(state, {:disk, _instance, _athanor, _pointers, from}, _spec, result)
       when result in [:not_archived, :athanor_unread] do
    GenServer.reply(from, {:error, result})
    state
  end

  defp settle_job(state, {:disk, instance, athanor, pointers, from}, _spec, result) do
    case refusal(result) do
      :conflict ->
        GenServer.reply(from, {:error, :conflict})
        state

      _unknown ->
        log_failure("remove_disk", result)
        tell_threads(instance, athanor, pointers, from, {:error, :unanswered})
        revoke_athanor(state, instance, athanor)
    end
  end

  # The operator's retirement forgets the ledger entry only once the
  # service answered its disk removed; every owner of the athanor is
  # revoked on any answer that may have removed it.
  defp settle_job(
         state,
         {:retire, athanor, from},
         _spec,
         {:http, 200, _boot, %{athanor: athanor, state: disk}}
       ) do
    answer = if disk == :removed, do: forget_retired(state, athanor), else: {:error, :removing}

    GenServer.reply(from, answer)
    revoke_encoded(state, athanor)
  end

  defp settle_job(state, {:retire, athanor, from}, _spec, result) do
    case refusal(result) do
      :conflict ->
        GenServer.reply(from, {:error, :conflict})
        state

      reason ->
        log_failure("retire_disk", result)
        GenServer.reply(from, {:error, reason})
        revoke_encoded(state, athanor)
    end
  end

  # The homes' list, the same way: one out at a time, answering those that
  # waited when it was sent; a later caller's is sent next.
  defp settle_job(state, {:homes}, spec, result) do
    answer =
      case result do
        {:http, 200, _boot, %{homes: homes}} -> {:ok, homes}
        _failed -> {:error, refusal(result)}
      end

    Enum.each(spec.waiters, &GenServer.reply(&1, answer))

    case state.listing -- spec.waiters do
      [] -> %{state | listing: []}
      rest -> enqueue(%{state | listing: rest}, {:homes})
    end
  end

  defp settle_job(state, {:status, key, from}, _spec, {:http, 200, _boot, %{owners: owners}}) do
    status = Enum.find(owners, &({&1.athanor, &1.server} == key))
    GenServer.reply(from, {:ok, status && wire(status)})
    state
  end

  defp settle_job(state, {:status, _key, from}, _spec, result) do
    GenServer.reply(from, {:error, refusal(result)})
    state
  end

  defp forget_athanor(state, athanor) do
    with {:error, reason} <- Cyfr.HostState.forget_athanor(state.host_state, athanor) do
      Logger.error(
        "[Opus.Programs] a removed disk's ledger entry could not be deleted: " <> inspect(reason)
      )
    end
  end

  # A disk removed, or that may be: every owner of the athanor is revoked
  # as a release revokes one, so a holder granted before the removal opens
  # nothing after it, and a later hold is a sync, which reads the archive.
  defp revoke_athanor(state, instance, athanor_id) do
    athanor = Wire.encode(instance, athanor_id)

    keys =
      for {{^athanor, _server} = key, entry} <- state.owners,
          Prima.Instance.same?(entry.instance, instance),
          do: key

    keys |> Enum.reduce(state, &revoke(&2, &1)) |> enqueue_release()
  end

  defp forget_retired(state, athanor) do
    case Cyfr.HostState.forget_athanor(state.host_state, athanor) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Opus.Programs] a retired disk's ledger entry could not be deleted: " <>
            inspect(reason)
        )

        {:error, :ledger_unwritten}
    end
  end

  defp revoke_encoded(state, athanor) do
    keys = for {{^athanor, _server} = key, _entry} <- state.owners, do: key
    keys |> Enum.reduce(state, &revoke(&2, &1)) |> enqueue_release()
  end

  # A disk removed, or that may be: what pointed at it as the removal was
  # asked is cleared by a task the box owns, which then answers the
  # caller, so one that stopped waiting leaves no thread naming a session
  # on a disk that may be gone. The clearing writes the CYFR's file under
  # a ticket of its own: refused, while the CYFR closes or once it has, it
  # clears nothing and the threads are answered untold.
  defp tell_threads(instance, athanor, pointers, from, answer) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Opus.TaskSupervisor, fn ->
        threads =
          case Gate.held(instance, fn ->
                 Opus.Programs.clear_pointers(instance, athanor, pointers)
               end) do
            {:ok, threads} -> threads
            {:error, _closing_or_closed} -> :unforgotten
          end

        case answer do
          {:ok, disk} -> GenServer.reply(from, {:ok, disk, threads})
          unknown -> GenServer.reply(from, unknown)
        end
      end)

    :ok
  end

  # A reset that failed is answered as failed and forgotten: the person asks
  # again. A retire is answered too, but stays pending and is sent again on
  # every tick until the service acknowledges it, since its entry is gone and
  # nothing would ask again. Only the callers `sent` names are answered (all,
  # for a message never sent); one that asked later is sent its own.
  defp home_failed(state, hkey, reason, sent \\ nil) do
    case state.homes[hkey] do
      nil ->
        state

      %{op: op, waiters: waiters} = pending ->
        sent = sent || waiters
        Enum.each(sent, &GenServer.reply(&1, {:error, reason}))

        case waiters -- sent do
          [] when op == :retire ->
            %{state | homes: Map.put(state.homes, hkey, %{pending | waiters: []})}

          [] ->
            %{state | homes: Map.delete(state.homes, hkey)}

          rest ->
            homes = Map.put(state.homes, hkey, %{pending | waiters: rest})
            enqueue(%{state | homes: homes}, {:home, hkey})
        end
    end
  end

  # `owed` names the owners whose raise a closing gate refused this round.
  defp lapsed(state, %{athanor: athanor, server: server, e: epoch}, owed) do
    key = {athanor, server}

    case state.owners[key] do
      %{epoch: ^epoch, live?: true} ->
        raised =
          if key in owed,
            do: "its epoch waits to be raised while its CYFR closes",
            else: "its epoch was raised"

        Logger.warning(
          "[Opus.Programs] the backends service no longer runs #{server}; " <> raised
        )

        revoke(state, key)

      _other ->
        state
    end
  end

  # An owner report as the wire names it, which is how a status answers.
  # An absent member (nil) stays absent, as the wire spells it.
  defp wire(%{} = map),
    do: for({key, value} <- map, value != nil, into: %{}, do: {to_string(key), wire(value)})

  defp wire(list) when is_list(list), do: Enum.map(list, &wire/1)
  defp wire(atom) when is_atom(atom) and atom not in [nil, true, false], do: Atom.to_string(atom)
  defp wire(value), do: value

  # A sync whose answer never arrived may have admitted the owner.
  defp release_unanswered(state, key, spec, {:error, {kind, _}})
       when kind in [:transport, :crashed],
       do: state |> pend_release(key, spec.epoch) |> enqueue_release()

  defp release_unanswered(state, _key, _spec, _result), do: state

  # A lapsed owner's sync waits for its release (prepare/2): one that fails
  # or is never sent refuses that sync's waiters, as a refused sync does.
  defp lapse_unreleased(state, keys, reason) do
    Enum.reduce(keys, state, fn key, state ->
      if match?(%{relapsed?: true}, state.owners[key]),
        do: refuse(state, {:sync, key}, reason),
        else: state
    end)
  end

  defp reply_release_waiters(state, keys) do
    {waiting, rest} = Map.split(state.release_waiters, keys)
    for {_key, waiters} <- waiting, waiter <- waiters, do: GenServer.reply(waiter, :ok)
    %{state | release_waiters: rest}
  end

  # ============================================================================
  # Sessions
  # ============================================================================

  # The one place an open is sent from: only while the owner's opening
  # acts, the lifetime is of this boot's generation and the service runs
  # the lifetime's boot, and in a process of its own, monitored here, whose
  # wait reaches just past the deadline: the box's own timer ends the open
  # at the deadline. That process is the open's worker: a watcher of its
  # own ends it with the box (`tether/2`), and the box stops it at every
  # other end of its open (`stop_worker/1`), so no hold, put or open of a
  # start already over is ever sent. Nothing links them: a worker lost leaves the box running.
  defp start_open(state, %{lifetime: lifetime} = open) do
    cond do
      not holds_slot?(state, lifetime) ->
        refuse_open(open, :control_plane_lost)
        state

      not LocusBackends.lifetime_of?(lifetime.id, state.boot) ->
        refuse_open(open, {:refused, :stale_boot, state.boot})
        state

      true ->
        ref = make_ref()
        box = self()
        left = max(open.deadline - now_ms(), 0)
        grant = grant(state, owner_of(lifetime), lifetime)

        loads_packs = match?(%{packs: true}, state.owners[owner_of(lifetime)])

        params =
          Map.merge(open.params, %{
            lifetime: lifetime,
            timeout_ms: left + @open_transport_ms,
            within_ms: left,
            loads_packs: loads_packs
          })

        timer = Process.send_after(self(), {:open_deadline, ref}, left)
        instance = state.owners[owner_of(lifetime)].instance

        {worker, _monitor} =
          spawn_monitor(fn ->
            send(box, {:session_opened, ref, Session.open(instance, grant, params)})
          end)

        tether(worker, box)
        alone = if open.params[:alone], do: [lifetime | state.alone], else: state.alone

        %{
          state
          | opens: Map.put(state.opens, ref, %{open | timer: timer, worker: worker}),
            alone: alone
        }
    end
  end

  # Why an open may not run beside what the box holds of its owner, or nil
  # ("Sessions"). A holder asks again for a lifetime it was given.
  defp beside(state, %{lifetime: lifetime, params: params}) do
    owner = owner_of(lifetime)
    others? = fn held -> Enum.any?(held, &(&1 != lifetime and owner_of(&1) == owner)) end

    cond do
      others?.(state.alone) -> :program_updating
      params[:alone] == true and others?.(held(state)) -> :program_in_use
      true -> nil
    end
  end

  # Every lifetime the box holds: opening, given or still to be confirmed
  # closed.
  defp held(state) do
    Map.keys(state.sessions) ++
      Map.keys(state.closing) ++ Enum.map(Map.values(state.opens), & &1.lifetime)
  end

  # A watcher that ends `worker` once `box` ends, however it ends, and
  # itself once the worker has.
  defp tether(worker, box) do
    spawn(fn ->
      box_ref = Process.monitor(box)
      worker_ref = Process.monitor(worker)

      receive do
        {:DOWN, ^box_ref, :process, _box, _why} -> Process.exit(worker, :kill)
        {:DOWN, ^worker_ref, :process, _worker, _why} -> :ok
      end
    end)
  end

  # An open over before its worker answered: the worker is ended, and its
  # end, seen here, answers no one.
  defp stop_worker(%{worker: worker}) when is_pid(worker) do
    Process.exit(worker, :kill)
    :ok
  end

  defp stop_worker(_open), do: :ok

  defp holds_slot?(state, lifetime) do
    case state.owners[owner_of(lifetime)] do
      %{instance: instance} -> lifetime.generation == state.generation and acting?(instance)
      nil -> false
    end
  end

  # How an open went: handed over only inside its deadline, to a holder
  # that holds the owner, while the owner's opening still acts.
  defp session_opened(state, ref, result) do
    {open, opens} = Map.pop(state.opens, ref)
    state = %{state | opens: opens}

    case result do
      {:ok, %{session: session, resumed: resumed}} ->
        cond do
          now_ms() > open.deadline or not holds?(state, open) ->
            not_given(state, open, :deadline)

          not holds_slot?(state, open.lifetime) ->
            not_given(state, open, :control_plane_lost)

          true ->
            Process.cancel_timer(open.timer)
            GenServer.reply(open.from, {:ok, %{session: session, resumed: resumed}})

            given = %{
              instance: state.owners[owner_of(open.lifetime)].instance,
              holder: open.holder,
              ended: Map.get(open.params, :ended)
            }

            %{state | sessions: Map.put(state.sessions, open.lifetime, given)}
        end

      # Refused for a boot the service no longer runs: the box greets the
      # one the answer names. The lifetime was that boot's, so the caller is
      # told, and mints another.
      {:error, {:refused, :stale_boot, boot} = reason} ->
        state |> observe_boot(boot) |> not_given(open, reason) |> dispatch()

      {:error, reason} ->
        not_given(state, open, reason)
    end
  end

  # The caller's deadline passed with the box's open still out: the caller
  # is told so, and its worker ends.
  defp open_deadline(state, ref) do
    {open, opens} = Map.pop(state.opens, ref)
    stop_worker(open)
    not_given(%{state | opens: opens}, open, :deadline)
  end

  # An open that gave nothing leaves its lifetime a close, unless it asked
  # again for one already given, which is still its holder's.
  defp not_given(state, %{lifetime: lifetime} = open, reason) do
    refuse_open(open, reason)

    if Map.has_key?(state.sessions, lifetime),
      do: state,
      else: owe_close(state, lifetime, open.holder)
  end

  defp refuse_open(open, reason) do
    if open.timer, do: Process.cancel_timer(open.timer)
    GenServer.reply(open.from, {:error, reason})
  end

  defp holds?(state, %{lifetime: lifetime, holder: holder}) do
    epoch = lifetime.epoch
    match?(%{epoch: ^epoch, holders: %{^holder => _}}, state.owners[owner_of(lifetime)])
  end

  # The lifetimes `over?` takes by name and holder are over here: an open
  # sent or a session given is a close owed, which fences an open still on
  # its way.
  defp over(state, over?) do
    {sent, opens} =
      Map.split_with(state.opens, fn {_ref, open} -> over?.(open.lifetime, open.holder) end)

    for {_ref, open} <- sent do
      stop_worker(open)
      refuse_open(open, :not_held)
    end

    {given, sessions} =
      Map.split_with(state.sessions, fn {lifetime, held} -> over?.(lifetime, held.holder) end)

    state = %{state | opens: opens, sessions: sessions}

    owed =
      for({_ref, open} <- sent, do: {open.lifetime, open.holder}) ++
        for({lifetime, held} <- given, do: {lifetime, held.holder})

    owed
    |> Map.new()
    |> Enum.reduce(state, fn {lifetime, holder}, state -> owe_close(state, lifetime, holder) end)
  end

  # A holder that died leaves the box its lifetimes to close.
  # A terminal that dies before it could say so has its end announced
  # here, from what its open named (`ended`), so no page or shelf shows a
  # session that is gone; one that ended of itself closed its session
  # first, and is no longer here.
  defp abandon_sessions(state, holder) do
    for {lifetime, %{holder: ^holder} = held} <- state.sessions,
        do: announce_ended(held.instance, lifetime.athanor, held.ended)

    over(state, fn _lifetime, held_by -> held_by == holder end)
  end

  defp announce_ended(_instance, _athanor, nil), do: :ok

  defp announce_ended(instance, athanor, %{user_id: user_id, owner: owner} = fields) do
    actor = Prima.Actor.in_athanor(instance, local_athanor(athanor))
    if fields.account, do: Opus.Brain.forget_account(owner)
    fields = fields |> Map.drop([:user_id, :owner]) |> Map.put(:reason, :exited)
    payload = Cyfr.Bus.Program.new(actor, :ended, fields)
    _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.programs(actor, user_id), payload)
    :ok
  end

  defp owner_of(%{athanor: athanor, server: server}), do: {athanor, server}

  # A close still to be made, sent now and again on every tick until the
  # service confirms it.
  defp owe_close(state, lifetime, holder) do
    closing = Map.put_new(state.closing, lifetime, %{inflight: nil, waiters: [], holder: holder})
    send_close(%{state | closing: closing}, lifetime)
  end

  defp send_close(state, lifetime) do
    record = state.closing[lifetime]

    cond do
      state.boot == nil ->
        unanswered(state, lifetime)

      record.inflight != nil ->
        state

      true ->
        box = self()
        grant = grant(state, owner_of(lifetime), lifetime)
        window = close_window_ms()

        {_pid, inflight} =
          spawn_monitor(fn ->
            send(box, {:session_closed, lifetime, Session.close(grant, lifetime, window)})
          end)

        %{state | closing: Map.put(state.closing, lifetime, %{record | inflight: inflight})}
    end
  end

  # A close not confirmed: its waiters, and every drain of its CYFR, are
  # answered so.
  defp unanswered(state, lifetime) do
    record = state.closing[lifetime]
    Enum.each(record.waiters, &GenServer.reply(&1, {:error, :unanswered}))
    state = %{state | closing: Map.put(state.closing, lifetime, %{record | waiters: []})}
    answer_drains(state, &of_cyfr?(lifetime, &1), {:error, :unanswered})
  end

  defp session_closed(state, lifetime, result) do
    case state.closing[lifetime] do
      nil ->
        state

      record ->
        if record.inflight, do: Process.demonitor(record.inflight, [:flush])

        if result == :ok do
          Enum.each(record.waiters, &GenServer.reply(&1, :ok))
          closed = Map.put(state.closed, lifetime, Process.monitor(record.holder))
          closing = Map.delete(state.closing, lifetime)
          alone = List.delete(state.alone, lifetime)
          settle_drains(%{state | closing: closing, closed: closed, alone: alone})
        else
          closing = Map.put(state.closing, lifetime, %{record | inflight: nil})
          state = unanswered(%{state | closing: closing}, lifetime)

          # Refused for a boot the service no longer runs: it is greeted,
          # and the close is sent again under the one it runs.
          case result do
            {:error, {:refused, :stale_boot, boot}} -> observe_boot(state, boot)
            _unanswered -> state
          end
        end
    end
  end

  # The owners a close is out for: their release waits for its answer.
  defp closes_out(state) do
    for {lifetime, %{inflight: inflight}} <- state.closing,
        inflight != nil,
        into: MapSet.new(),
        do: owner_of(lifetime)
  end

  defp retry_closing(state),
    do: Enum.reduce(Map.keys(state.closing), state, &send_close(&2, &1))

  # A drain is answered `:ok` once the box holds no lifetime of its CYFR:
  # none opening, given or still to be confirmed closed.
  defp settle_drains(state) do
    held = held(state)
    answer_drains(state, fn instance -> not Enum.any?(held, &of_cyfr?(&1, instance)) end, :ok)
  end

  defp answer_drains(state, answered?, answer) do
    {done, drains} =
      Map.split_with(state.drains, fn {_ref, drain} -> answered?.(drain.instance) end)

    for {_ref, drain} <- done do
      Process.cancel_timer(drain.timer)
      GenServer.reply(drain.from, answer)
    end

    %{state | drains: drains}
  end

  defp of_cyfr?(%{athanor: athanor}, %Prima.Instance{id: id}),
    do: match?({:ok, {^id, _athanor_id}}, Wire.decode(athanor))

  # ============================================================================
  # A terminal's id
  # ============================================================================

  # The id, and the lifetime it names. A terminal's key is its lifetime's
  # text, so each start is a key of its own and the id need not repeat it.
  defp terminal_id(state, {principal, owner, home_id}, generation) do
    {athanor, user} = person_of(principal)
    who = who_started(principal)
    text = new_lifetime(state.boot)
    home = if home_id, do: "kept", else: "scratch"
    named = %{server: owner.server_id, generation: generation, epoch: owner.epoch, home: home}
    proof = terminal_proof(state, {athanor, user, who}, Map.put(named, :lifetime, text))
    fields = [named.server, generation, owner.epoch, home, who, text]
    id = "trm_" <> Base.url_encode64(Enum.join(fields, "|"), padding: false) <> proof

    {id, terminal_lifetime(owner.instance, athanor, named, text)}
  end

  # Whose the terminal `id` names is and its lifetime in `instance`, the
  # closer's CYFR, for `closer` of the athanor and person the id is proved
  # for; `:none` for any other id, so a forged one and another person's
  # read alike. The proof is over local ids, as the id never reaches the
  # service; the lifetime it names does, under the closer's CYFR.
  defp named_terminal(state, instance, "trm_" <> rest, closer)
       when is_tuple(closer) and byte_size(rest) > @terminal_proof_bytes and
              byte_size(rest) <= @terminal_id_bytes do
    size = byte_size(rest) - @terminal_proof_bytes
    <<payload::binary-size(^size), proof::binary>> = rest
    {athanor, user} = person_of(closer)

    with {:ok, text} <- Base.url_decode64(payload, padding: false),
         true <- String.valid?(text),
         [server, g, e, home, who, lifetime] when home in ["kept", "scratch"] <-
           String.split(text, "|"),
         {generation, ""} when generation > 0 <- Integer.parse(g),
         {epoch, ""} when epoch > 0 <- Integer.parse(e),
         true <- LocusBackends.lifetime?(lifetime),
         {:ok, principal} <- started_by(athanor, user, who),
         named = %{server: server, generation: generation, epoch: epoch, home: home},
         expected when is_binary(expected) <-
           terminal_proof(state, {athanor, user, who}, Map.put(named, :lifetime, lifetime)),
         true <- byte_size(expected) == byte_size(proof) and :crypto.hash_equals(expected, proof) do
      {:ok, principal, terminal_lifetime(instance, athanor, named, lifetime)}
    else
      _not_one_of_theirs -> :none
    end
  end

  defp named_terminal(_state, _instance, _id, _closer), do: :none

  defp terminal_proof(state, {athanor, user, who}, named) do
    starter = Prima.Digest.sha256_hex(Jason.encode!([user, who]))
    message = Map.merge(named, %{athanor: athanor, starter: starter})

    case Prima.MacEnvelope.derive(state.root, @terminal_label, @terminal_fields, message) do
      {:ok, proof} -> Base.url_encode64(proof, padding: false)
      {:error, _invalid} -> :error
    end
  end

  defp terminal_lifetime(instance, athanor, named, text) do
    %{
      athanor: Wire.encode(instance, athanor),
      server: named.server,
      generation: named.generation,
      epoch: named.epoch,
      program: Definition.program_name(),
      home_id: if(named.home == "kept", do: Wire.encode_home(instance, named.server)),
      key: text,
      mode: :terminal,
      id: text
    }
  end

  defp person_of({athanor, user}), do: {athanor, user}
  defp person_of({athanor, user, _who}), do: {athanor, user}

  defp who_started({_athanor, _user}), do: "person"
  defp who_started({_athanor, _user, :browser}), do: "browser"
  defp who_started({_athanor, _user, turn_id}), do: "turn:" <> turn_id

  defp started_by(athanor, user, "person"), do: {:ok, {athanor, user}}
  defp started_by(athanor, user, "browser"), do: {:ok, {athanor, user, :browser}}
  defp started_by(athanor, user, "turn:" <> turn_id), do: {:ok, {athanor, user, turn_id}}
  defp started_by(_athanor, _user, _other), do: :error

  defp now_ms, do: System.system_time(:millisecond)

  defp grant(state, {athanor, server_id}, entry) do
    owner = %{
      athanor: athanor,
      server: server_id,
      generation: entry.generation,
      epoch: entry.epoch
    }

    {:ok, owner_key} = LocusBackends.owner_key(state.root, owner)

    %{
      url: state.url,
      athanor: athanor,
      athanor_id: local_athanor(athanor),
      server: server_id,
      generation: entry.generation,
      epoch: entry.epoch,
      boot: state.boot,
      idle_ms: state.idle_ms,
      owner_key: owner_key
    }
  end

  @renamed_refusals %{
    unauthorized: :backends_refused_signature,
    unavailable: :backends_unavailable,
    version: :protocol_mismatch
  }

  @doc false
  # A wire refusal code as the controller and its holders answer it.
  @spec refusal_name(LocusBackends.code()) :: atom()
  def refusal_name(code), do: Map.get(@renamed_refusals, code, code)

  defp refusal({:synced, answer, _names, _packs}), do: refusal(answer)
  defp refusal({:renewed, answer, _fenced_out, _owed}), do: refusal(answer)
  defp refusal({:claimed, _claim, result}), do: refusal(result)
  defp refusal({:released, answer, _given_up}), do: refusal(answer)
  defp refusal({:http, 401, _boot, _body}), do: :backends_refused_signature
  defp refusal({:http, _status, _boot, {:unreadable, {:version, _}}}), do: :protocol_mismatch

  defp refusal({:http, status, _boot, {:refused, code}} = answer) do
    if LocusBackends.status(code) == status,
      do: refusal_name(code),
      else: refusal(put_elem(answer, 3, :unreadable))
  end

  defp refusal({:http, status, _boot, _body}), do: {:backends_status, status}
  defp refusal({:error, {:transport, _}}), do: :backends_unavailable
  defp refusal({:error, {:crashed, _}}), do: :backends_unavailable
  defp refusal({:error, {:response_too_large, _read, _limit}}), do: :status_too_large
  defp refusal({:error, reason}), do: reason
  defp refusal(other), do: {:unexpected, other}

  # The periods and the ceiling, read once as the controller starts: each
  # the caller fixed, else the operator's, which the boot read.
  defp periods(fixed, %State{} = state) do
    lease_ms = Keyword.get_lazy(fixed, :lease_ms, &Cyfr.RuntimeConfig.backends_lease_ms/0)

    %{
      state
      | lease_ms: lease_ms,
        idle_ms: Keyword.get_lazy(fixed, :idle_ms, &Cyfr.RuntimeConfig.backends_idle_ms/0),
        athanor_memory_bytes:
          Keyword.get_lazy(
            fixed,
            :athanor_memory_bytes,
            &Cyfr.RuntimeConfig.athanor_program_memory_bytes/0
          ),
        tick_ms: Keyword.get(fixed, :tick_ms, div(lease_ms, 3))
    }
  end

  # A hello refused `stale_control` means the service holds a later
  # generation than this boot's (the host's state was lost while it ran):
  # it refuses every control message, and no program runs, until it
  # restarts. That is said once; the ticks that greet it meanwhile say
  # nothing more.
  defp hello_refused(%State{generation_refused: true} = state, _spec, :stale_control, _result),
    do: state

  defp hello_refused(state, spec, :stale_control, _result) do
    Logger.error(
      "[Opus.Programs] the backends role holds a later generation than this boot's " <>
        "(#{spec.generation}) and refuses every control message: no program runs here " <>
        "until the backends role restarts"
    )

    %{state | generation_refused: true}
  end

  defp hello_refused(state, _spec, _reason, result) do
    log_failure("hello", result)
    state
  end

  defp log_failure(what, result) do
    case refusal(result) do
      :claimed_elsewhere ->
        Logger.info("[Opus.Programs] #{what} refused: another opening holds the owner")

      :backends_refused_signature ->
        Logger.error(
          "[Opus.Programs] the backends service refused the #{what} signature — " <>
            "CYFR_LOCUS_BACKENDS_KEY must be the same value for cyfr and locus"
        )

      reason ->
        Logger.warning("[Opus.Programs] #{what} failed: #{inspect(reason)}")
    end
  end
end
