# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs do
  @moduledoc """
  The programs controller: what the backends service runs, its sessions and
  its kept homes. A program is what runs in a person's space, a row of
  `programs`, with how CYFR talks to it (`talk`): `terminal` (the
  terminal every program has, and nothing more), `mcp` (CYFR speaks MCP
  over its session and offers its tools, `Opus.Programs.Mcp`), `brain`
  (`Opus.Brain` drives it) or `browser` (Aqua's browser, `Opus.Browser`).
  CYFR's side of a program is always a
  holder (`Opus.Brain`, `Opus.Browser`), with a driver, on Opus's own
  wire, only where CYFR must act on what it says. A session belongs to
  the person, turn or thread it was opened for.

  It is shaped per box: one `Opus.Programs.Box` per backends service, each
  with its own owner table and lease loop, found by name in this
  supervisor's registry. The local box, named by `.env`
  (`CYFR_LOCUS_BACKENDS_URL` and `CYFR_LOCUS_BACKENDS_KEY`, which the
  composition root reads and passes down), is the only one, and every row
  runs on it. With no URL or key there is no box: `running?/0` is false and every call is refused
  `:backends_not_configured`.

  ## Owners and holders

  `hold/1` asks the box to run a row's owner (the row of one athanor of
  one CYFR, at one epoch) for the calling process, its holder, and
  answers the grant the holder speaks over the session routes with
  (`Opus.Programs.Session`). An owner lives while one of its holders
  does; `release/1`, or the holder's exit, lets it go. A holder hears
  `{Opus.Programs, :owner, grant}` when the box synced the owner again
  (the service restarted, or this BEAM's generation moved), and
  `{Opus.Programs, :stand_down, {athanor_id, server_id}}` when the owner is
  not its to use any more (the claim moved to another BEAM, the row changed,
  the service forgot it): it stops using the grant and stops itself.
  `drain/2` lets every owner of one CYFR go at once, for its close, and
  answers once the service has confirmed every session the box gave them
  closed. An operator's close of an opening first stops that opening's
  holders, each by its own participant's `quiesce/1` through
  `stop_holders/2`: its MCP clients (`Opus.Programs.Mcp`),
  terminals (`Opus.Programs.Terminal`), brains (this module's, through
  `Opus.Brain.quiesce/1`) and browsers
  (`Opus.Browser`), so their tickets are back before the close waits on
  them.

  ## Kept homes

  A program row with a kept home has one folder, its own: the home's id is
  the row's id, made at its first session and retired with the row. A
  program's own sign-in, which it writes there, is the folder's and no
  vault entry. `home/4` resets a row's kept home (every session in it ends
  and it is made again empty under the same uid) or retires it (its
  sessions end, the home is removed and its uid freed). The box that holds a home drew its uid; CYFR never
  learns it. A retire is retried until the box acknowledges it. Either way
  the brain sessions threads kept for the home are forgotten, so a member
  whose brain ran there starts a new one.

  An archive retires no home: a person let in again finds their programs
  signed in. A platform administrator removes an archived person's disk
  whole by their own confirmed act (`remove_disk/2`): every kept home of
  theirs, their `/work` and the service's copy of their packs.

  ## Terminals

  `start/3` runs a program row's command, with the words its caller gives
  after it, on a terminal of the service's, as a session that belongs to
  its caller and to no page or browser credential
  (`Opus.Programs.Terminal`). A caller is a person at a screen, as the
  gate reads an interactive caller, or a turn of Aqua's, proved from the
  store from the lineage the gate stamps on its chain's call (`turn/2`);
  every call takes the caller's context and is refused when the caller
  no longer stands.

  A person's session: any of that person's surfaces attaches to it
  (`attach/2`), types on it (`input/3`), resizes it (`resize/4`), keeps
  it past a day unwatched (`keep/3`), detaches (`detach/2`, which ends
  nothing) or closes it (`close/2`). Its words are what the person typed.

  A turn's session (`by: :aqua`): that turn alone types on it, reads
  what it printed (`read/3`, `wait/4`) and closes it; its words are the
  turn's own, decided as any of its calls (`Aqua.Loop.Policy`). A
  turn holds a few at
  once; they end with the turn, and one whose program exited answers its
  last output until then.

  The person's browser (`by: :browser`): the one session Aqua's browser
  runs in for a person, held for them by `Opus.Browser`, the only module
  that names its owner (`browser/3`). It is the person's, not a turn's:
  their turns use it through `Opus.Browser`, which acts on it only for a
  caller this module proves (`caller/1`), and no turn's end ends it. It
  starts only the rows of the browser's own definition
  (`Opus.Programs.Definition.browser?/1`), the person's Chrome and the
  second, one session of each at a time. Its
  owner reaches it while the person stands, read from the store.

  `running/1` lists a person's sessions, those their turns started and
  their browser's, and the person may close those too; nothing else of a
  turn's session or of the browser's is theirs, and nothing of a person's
  is a turn's or the browser's. `Cyfr.Bus.programs/2`
  announces every change of that list. Another person, another turn, and
  a caller that is neither (a key), find no session, whatever its state,
  and none to list or start.
  """

  use Prima.InstanceParticipant
  use Supervisor

  alias Opus.Programs.{Box, Session, Terminal}

  @registry Opus.Programs.Registry
  # The refusals of a session route that say its owner, and so its
  # session, is not on the service any more.
  @stale [:stale_boot, :epoch_ahead, :unknown_owner, :lapsed]
  # The margin an open's holder needs to answer past the deadline that it
  # passed.
  @answer_margin_ms 1_000
  @relays Opus.Programs.Relays
  # The most one input carries: the wire's one input message.
  @max_input Prima.LocusBackends.max_chunk_bytes()
  # How long a terminal's start waits for the service to run it.
  @start_ms 60_000
  # The most sessions one turn holds at once.
  @turn_sessions 4
  # How long a holder asked to stop at a close (`stop_holders/2`) may take
  # before it is killed: the graceful stop its supervisor gives it.
  @stop_holders_ms 5_000
  @local "local"
  @browser_row {:invalid_argument,
                "This program is Aqua's browser, which runs only for Aqua; turn it on or off under Tool Permissions on Aqua's page, in Settings."}

  @typedoc "One program row of one athanor of one CYFR (`instance`) at one epoch."
  @type owner :: Box.owner()

  @typedoc "What a holder signs its session messages with."
  @type grant :: Box.grant()

  @doc """
  Start the controller. Options, from the composition root: `:url` and
  `:root` (the local box's service URL and 32-byte key), `:generation`
  (this boot's, `Cyfr.HostState.generation/0`) and `:host_state` (the
  host's state folder, which holds the athanor ledger). With either of the
  first two absent or invalid the local box's start answers `:ignore` and
  there is no box. The registry comes
  first, then the supervisor of terminals, then the box: a box that dies restarts
  alone, and its holders, refused by the service once its lease lapses,
  hold their owners again.
  """
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: @registry},
        {DynamicSupervisor, name: @relays, strategy: :one_for_one},
        box_child([box: @local] ++ Keyword.take(opts, [:url, :root, :generation, :host_state]))
      ],
      strategy: :rest_for_one,
      max_restarts: 10,
      max_seconds: 60
    )
  end

  defp box_child(opts) do
    box = Keyword.fetch!(opts, :box)
    Supervisor.child_spec({Box, Keyword.put(opts, :name, via(box))}, shutdown: 5_000)
  end

  @doc "The name a box registers under."
  @spec via(String.t()) :: {:via, Registry, {atom(), term()}}
  def via(box), do: {:via, Registry, {@registry, {:box, box}}}

  @doc "The name of the local box, the only one."
  @spec local() :: String.t()
  def local, do: @local

  @doc "Whether a box runs on this boot: the backends service is configured."
  @spec running?() :: boolean()
  def running?, do: box_pid(@local) != nil

  defp box_pid(box) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, {:box, box}) do
        [{pid, _}] -> pid
        [] -> nil
      end
    end
  end

  # Every row runs on the local box; F7 adds a box to the row.
  defp box_of(_athanor_id), do: @local

  @doc """
  Ask the box to run `owner` for the calling process, its holder, and answer
  its grant once the service admitted the sync. Refused with a reason when
  another opening holds the owner's claim (`:claimed_elsewhere`) or the
  claim row cannot be read (`:claim_unavailable`), when the row no longer
  passes the fence, an env template does not resolve or names an
  attach-only entry (`:disclosure_refused`), no opening acts
  (`Arca.ControlPlane.owner/1`, `:control_plane_lost`), or the service
  cannot be reached. The holder holds a ticket of the owner's opening
  while it holds the owner, so a close counts it; a closing opening
  refuses the hold `{:error, :closing}` before the box is asked.
  """
  @spec hold(owner(), pos_integer()) :: {:ok, grant()} | {:error, term()}
  def hold(owner, timeout_ms \\ Box.hold_timeout_ms()) do
    with {:ok, taken?} <- hold_ticket(owner) do
      case call(box_of(owner.athanor_id), {:hold, owner, self()}, timeout_ms) do
        {:error, reason} = refused when taken? and reason != :backends_unavailable ->
          return_ticket(owner)
          refused

        answer ->
          answer
      end
    end
  end

  # A holder holds a ticket of its owner's opening (`Cyfr.Instances.Gate`)
  # while it holds the owner: taken in the holder's own process at its
  # first hold, before the box is asked, and returned by `release/1` or
  # the holder's exit. A closing opening refuses it `:closing`, and the box
  # is not asked. A hold the box refused returns the ticket it took; one
  # the box did not answer keeps it, since the box may register the holder
  # late, and the holder's release or exit returns it then.
  defp hold_ticket(owner) do
    key = ticket_key(owner)

    if Process.get(key) do
      {:ok, false}
    else
      case Cyfr.Instances.Gate.admit(owner.instance) do
        {:ok, ticket} ->
          Process.put(key, ticket)
          {:ok, true}

        {:error, :closing} = closing ->
          closing

        # An opening that has ended, or no longer acts, is refused as the
        # box refuses one (`:control_plane_lost`).
        {:error, :closed} ->
          {:error, :control_plane_lost}
      end
    end
  end

  defp return_ticket(owner) do
    case Process.delete(ticket_key(owner)) do
      nil -> :ok
      ticket -> Cyfr.Instances.Gate.release(ticket)
    end
  end

  defp ticket_key(owner),
    do: {__MODULE__, :ticket, owner.instance.id, owner.athanor_id, owner.server_id}

  @doc """
  Whether an open has the service's greeting to wait for
  (`Opus.Programs.Box`, "Starting"): `{:later, left_ms}` while the box is
  starting and has not greeted it, the calling process then sent `word` once
  it has and waiting `left_ms` at most by its own timer, and `:ok` at any
  other time, with no box among them.
  """
  @spec greeting(term()) :: :ok | {:later, pos_integer()}
  def greeting(word) do
    case call(@local, {:greeting, self(), word}, Box.control_timeout_ms()) do
      {:later, left_ms} -> {:later, left_ms}
      _greeted_late_or_no_box -> :ok
    end
  end

  @doc """
  The calling holder holds `owner` no more; the last holder's release
  releases it on the service, and the holder's ticket of the owner's
  opening goes back. Answers once the service acknowledged it or the
  attempt failed, within 3 s either way.
  """
  @spec release(owner()) :: :ok
  def release(owner) do
    _ = call(box_of(owner.athanor_id), {:release, owner}, Box.release_timeout_ms())
    return_ticket(owner)
  end

  @doc """
  At an operator's close of the opening `instance`
  (`Prima.InstanceParticipant`), stop its brain holders
  (`Opus.Brain.quiesce/1`); its terminals, browsers and servers are their
  own participants'.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance), do: Opus.Brain.quiesce(instance)

  @doc """
  Stop the holders `pids`, an operator's close's quiesce of one opening
  (`Prima.InstanceParticipant`), and answer once every one has ended.
  Each is stopped side by side as its supervisor's shutdown stops it, by
  its own `terminate/2`: whatever its session it closes, its owner it
  releases, so its ticket goes back by its exit. One not ended
  #{@stop_holders_ms} ms after the ask is killed, so many stragglers take
  that one deadline, not one each; the box then closes what it left, as
  it does for any holder killed. Every holder is temporary, so none is
  started again; one already gone is passed over.
  """
  @spec stop_holders([pid()], non_neg_integer()) :: :ok
  def stop_holders(pids, wait_ms \\ @stop_holders_ms) when is_list(pids) do
    deadline = System.monotonic_time(:millisecond) + wait_ms

    asked =
      for pid <- pids do
        ref = Process.monitor(pid)
        # The stop waits for the holder's `terminate/2`, which may wait on
        # the service, so it is asked from a process of its own: the
        # holders end side by side, and a straggler's stop ends when it is
        # killed.
        spawn(fn -> stop_holder(pid) end)
        {pid, ref}
      end

    for {pid, ref} <- asked, not ended?(pid, ref, deadline) do
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, :process, ^pid, _killed} -> :ok)
    end

    :ok
  end

  defp stop_holder(pid) do
    GenServer.stop(pid, :shutdown, :infinity)
  catch
    :exit, _gone_or_killed -> :ok
  end

  defp ended?(pid, ref, deadline) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> true
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> false
    end
  end

  @doc """
  Let every owner of `instance`'s CYFR go, whichever opening held it, as
  its close asks before the final usage read (`Opus.Memory.read_now/2`):
  its holders are told to stand down and it is released on the service.
  Answers `:ok` once the service has answered `closed` for every lifetime
  the box gave that CYFR's owners, and `{:error, :unanswered}` as soon as
  one of those closes is answered otherwise, or when they are not all
  confirmed within `wait_ms`; neither a release answered nor an empty
  status is taken for one (`Opus.Programs.Box`, "Draining a CYFR"). The
  closes stay owed either way. With no box there is no lifetime to wait
  for, and the answer is `:ok`.
  """
  @spec drain(Prima.Instance.t(), pos_integer()) :: :ok | {:error, :unanswered}
  def drain(%Prima.Instance{} = instance, wait_ms) when is_integer(wait_ms) and wait_ms > 0 do
    case call(@local, {:drain, instance, wait_ms}, wait_ms + @answer_margin_ms) do
      {:error, :backends_not_configured} -> :ok
      {:error, _unconfirmed} -> {:error, :unanswered}
      :ok -> :ok
    end
  end

  @doc """
  The service's status of one owner of `instance` — version, lease and
  programs, as the wire names them, with string keys — or nil when it
  runs none.
  """
  @spec status(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, map() | nil} | {:error, term()}
  def status(%Prima.Instance{} = instance, athanor_id, server_id),
    do:
      call(
        box_of(athanor_id),
        {:status, instance, {athanor_id, server_id}},
        Box.control_timeout_ms()
      )

  @doc """
  Release at once, without reading the store, every live owner of
  `instance`'s athanor whose env templates reference one of `names`
  (`:any`: any entry), its holders told to stand down. Answers the server
  ids released.
  """
  @spec release_referencing(Prima.Instance.t(), String.t(), [String.t()] | :any) :: [String.t()]
  def release_referencing(%Prima.Instance{} = instance, athanor_id, names) do
    case call(box_of(athanor_id), {:release_referencing, instance, athanor_id, names}, 10_000) do
      ids when is_list(ids) -> ids
      {:error, _} -> []
    end
  end

  @doc "Report a service boot id a holder saw, so a restarted service is greeted."
  @spec boot_seen(String.t()) :: :ok
  def boot_seen(boot) when is_binary(boot) do
    case box_pid(@local) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:boot_seen, boot})
    end
  end

  @doc """
  Reset (`:reset`) or retire (`:retire`) the kept home of `instance`'s
  athanor's program row `row_id`. Answers `:ok` once the box acknowledged it; a retire that could
  not be sent is answered with the reason and stays pending, sent again on
  every tick until it lands. A reset the box acknowledged also forgets
  what is known of the row's program, its account, listing and version
  at every epoch (`Opus.Brain.forget_known/3`).

  Whatever the box answered, the brain session kept on each thread the
  home reaches is forgotten, so its next message starts a new session
  rather than resuming one the home no longer holds: a thread that
  stores the row's id, by its session or by an open turn pinned to it,
  never a thread found by a program brain's name, which a replacement row
  may answer (`Arca.ThreadStorage.forget_sessions/2`). A session a program held
  there is owed its removal in the same transaction, which an acknowledged
  reset settles with every other of that folder, and its holder is
  closed once that commits (`Opus.Brain.forgotten/3`). A store that
  cannot forget them turns an `:ok` into
  `{:error, {:unavailable, "Threads"}}`.
  """
  @spec home(Prima.Instance.t(), String.t(), String.t(), :reset | :retire) ::
          :ok | {:error, term()}
  def home(%Prima.Instance{} = instance, athanor_id, row_id, op) when op in [:reset, :retire] do
    pointers = if op == :reset, do: pointers(instance, athanor_id, [row_id]), else: :unread

    answer =
      call(
        box_of(athanor_id),
        {:home, instance, athanor_id, row_id, op},
        Box.control_timeout_ms()
      )

    if op == :reset and answer == :ok, do: Opus.Brain.forget_known(instance, athanor_id, row_id)

    emptied = if answer == :ok, do: pointers, else: :unread

    case {answer, forget_sessions(instance, athanor_id, row_id, emptied)} do
      {:ok, {:error, _unanswered}} -> {:error, {:unavailable, "Threads"}}
      _forgotten_or_refused -> answer
    end
  end

  # An emptied folder took each session kept in it as its emptying was asked
  # (`pointers/3`), and each whose removal was owed or unconfirmed by then:
  # those removals are done, and no program is asked for one. The holders of
  # the sessions let go of are closed first, whether or not that is kept: a
  # removal asked before its receipt lands finds the session gone.
  defp forget_sessions(instance, athanor_id, row_id, emptied) do
    with {:ok, forgotten} <-
           Arca.ThreadStorage.forget_sessions(
             Prima.Actor.in_athanor(instance, athanor_id),
             row_id
           ) do
      :ok = Opus.Brain.forgotten(instance, athanor_id, forgotten)
      emptied(instance, athanor_id, forgotten, emptied)
    end
  end

  defp emptied(_instance, _athanor_id, _forgotten, :unread), do: :ok

  defp emptied(instance, athanor_id, forgotten, {:ok, %{sessions: sessions, cleanups: cleanups}}) do
    held = MapSet.new(sessions, &{&1.thread_id, &1.generation})

    took =
      for %{thread_id: id, generation: generation} <- forgotten,
          {id, generation} in held,
          do: %{
            source_kind: "thread",
            source_id: id,
            source_revision: Integer.to_string(generation)
          }

    Opus.Brain.Cleanup.gone(instance, athanor_id, cleanups ++ took)
  end

  @typedoc "A kept home's id: its program row's id."
  @type home_id :: String.t()

  @doc """
  Which of the kept homes `home_ids` (a box's) no program row keeps any
  more: its row deleted, or no longer keeping its home
  (`Arca.ProgramStorage.standing/2`). The positive evidence the
  reconciler's sweep retires a home on; a home whose kept row stands is
  not named, its athanor archived or not, since an archive can be undone.
  `{:error, :unavailable}` when the store cannot answer, so the sweep
  retires nothing and asks again later.
  """
  @spec orphaned_homes(Prima.Instance.t(), [home_id()]) ::
          {:ok, [home_id()]} | {:error, :unavailable}
  def orphaned_homes(%Prima.Instance{} = instance, home_ids) when is_list(home_ids) do
    case Arca.ProgramStorage.standing(instance, home_ids) do
      {:ok, kept} -> {:ok, Enum.reject(home_ids, &(&1 in kept))}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  A platform administrator's removal of the disk of `person_id`'s own
  athanor, which must be archived: every kept home on it, its `/work`
  and the service's copy of the person's packs (`Prima.LocusBackends`,
  `remove_disk`). It is `programs.remove_disk`'s decision, in this
  order: the caller a platform administrator as their row reads now
  (`Sanctum.Tenancy.revalidate/1`), the person (a person's id, `usr_…`),
  their own athanor, read
  archived where a read that fails refuses and never reads as archived,
  and only then the administrator's fresh confirmation
  (`Sanctum.Consent.confirm_disk_removal/2`), bound to the person, whose
  preview says what goes, so a protected device that confirms it shows
  the same words as the Settings sheet. The
  box reads the athanor archived again before every send
  (`Opus.Programs.Box`, "Messages"), and nothing sends the ask again by
  itself: asking again is another act, confirmed again.

  Answers `{:ok, %{person: id, name: name, disk: :removed | :removing,
  threads: :forgotten | :unforgotten}}`: `:removing` where the person's
  work had not all ended within the service's bound, the removal then
  going on, tried again at each start of the service. `name` is the person's `@name`, or nil, as each
  refusal made once the person is read carries it, `{reason, name}`.
  Refusals before anything is sent: `:platform_admin_required`,
  `{:invalid_argument, _}`, `{:not_found, "Person", id}`,
  `{:unavailable, _}` for a store that did not answer, the
  confirmation's own, `{:not_archived, name}`, and from the box
  `:backends_not_configured`, `:control_plane_lost` and `:athanor_unread`;
  then `{:busy, name}`, the service busy with something of that
  athanor's, another removal among them, nothing changed; and
  `{:unanswered, name}`, sent with no answer that says what became of
  the disk: its outcome unknown.

  What in this CYFR points at the disk is fixed as the removal is asked
  (`pointers/2`): each thread's saved brain session of each of the
  athanor's program rows, and each transcript cleanup owed for one. On `:removed`, `:removing` and `:unanswered`
  those, and only those, are cleared (`clear_pointers/3`) by the box,
  which hears the answer, so a caller that stops waiting leaves none
  resuming onto a disk that may be gone, and a session saved since, the
  person let in again meanwhile, stays; a caller whose box ended before
  the answer clears them too, and clearing them twice changes nothing the
  second time. One that neither cleared, the caller and the box both
  gone, is cleared by the next removal asked. `threads: :unforgotten`
  where the store could not, which a removal asked again does.
  """
  @spec remove_disk(Sanctum.Context.t(), String.t()) ::
          {:ok,
           %{
             person: String.t(),
             name: String.t() | nil,
             disk: :removed | :removing,
             threads: :forgotten | :unforgotten
           }}
          | {:error, term()}
  def remove_disk(%Sanctum.Context{} = ctx, person_id) when is_binary(person_id) do
    with {:ok, ctx} <- administering(ctx),
         {:ok, person} <- removal_person(ctx.instance, person_id),
         {:ok, athanor_id} <- archived_athanor(ctx.instance, person),
         :ok <- Sanctum.Consent.confirm_disk_removal(ctx, disk_removal(person)) do
      name = at_name(person)

      case ask_removal(ctx.instance, athanor_id, pointers(ctx.instance, athanor_id)) do
        {:ok, disk, threads} ->
          {:ok, %{person: person.id, name: name, disk: disk, threads: threads}}

        {:error, :unanswered} ->
          {:error, {:unanswered, name}}

        {:error, :conflict} ->
          {:error, {:busy, name}}

        {:error, :not_archived} ->
          {:error, {:not_archived, name}}

        {:error, _refused} = refused ->
          refused
      end
    end
  end

  @doc """
  The operator's retirement of one disk of the host's athanor ledger
  (`Cyfr.HostState.athanors/2`): `athanor` as the ledger holds it, an
  athanor as the backends service is sent it. The controller's own
  authority over its workers, under the operator's command, used by the
  removal of a whole CYFR: no person, archive or confirmation is read,
  and the CYFR's file need not be open or readable. Sent once for each
  ask, as `remove_disk/2`'s is, and never again by the box itself.

  Answers `:ok` once the service answered the disk `removed` and its
  ledger entry is deleted; `{:error, :removing}` while the service is
  still removing it (it goes on, and asking again answers `:ok` once it
  is done); `{:error, :ledger_unwritten}` for a removed disk whose entry
  could not be deleted; otherwise the box's refusal, the outcome unknown.
  Only `:ok` forgets the entry.
  """
  @spec retire_disk(String.t()) :: :ok | {:error, term()}
  def retire_disk(athanor) when is_binary(athanor) do
    case Prima.Instance.Wire.decode(athanor) do
      {:ok, _named} -> call(@local, {:retire_disk, athanor}, Box.disk_call_timeout_ms())
      :error -> {:error, :not_an_athanor}
    end
  end

  @doc """
  The answer to a removal of the disk of the person `name` (`@name`, or
  nil) whose outcome is unknown: sent, and no answer said what became of
  the disk. It is `programs.remove_disk`'s, and a page's whose call
  ended before any answer reached it, so both say the same.
  """
  @spec unknown_removal(String.t() | nil) :: {:uncertain, String.t()}
  def unknown_removal(name) do
    whose = if is_binary(name), do: name <> "'s", else: "the person's"

    {:uncertain,
     "CYFR did not hear back, so it cannot say whether #{whose} disk is removed. If the " <>
       "removal began, CYFR goes on with it, and tries again each time it starts. Ask " <>
       "again to see whether it is done."}
  end

  # The caller's standing as it is now, never a mark the context carried
  # in: another administrator may have taken it away since.
  defp administering(ctx) do
    case Sanctum.Tenancy.revalidate(ctx) do
      {:ok, %Sanctum.Context{authenticated: true, platform_admin: true} = current} ->
        {:ok, current}

      {:ok, _current} ->
        {:error, :platform_admin_required}

      {:error, _unanswered} ->
        {:error, {:unavailable, "The people store"}}
    end
  end

  defp removal_person(instance, person_id) do
    if Prima.PersonId.person?(person_id) do
      case Sanctum.Tenancy.Users.get(instance, person_id) do
        {:ok, person} -> {:ok, person}
        {:error, :not_found} -> {:error, {:not_found, "Person", person_id}}
        {:error, _unanswered} -> {:error, {:unavailable, "The people store"}}
      end
    else
      {:error, {:invalid_argument, "A person is named by their id (usr_…)"}}
    end
  end

  # Read strictly: a read that fails is no archive.
  defp archived_athanor(instance, person) do
    case Sanctum.Tenancy.Athanors.get_by_owner(instance, person.id) do
      {:ok, %{id: id, status: "archived"}} -> {:ok, id}
      {:ok, %{}} -> {:error, {:not_archived, at_name(person)}}
      {:error, :not_found} -> {:error, {:not_found, "Athanor", at_name(person) || person.id}}
      {:error, _unanswered} -> {:error, {:unavailable, "The athanor store"}}
    end
  end

  # The change the administrator confirms: the person by id, shown by
  # name, and what goes, in the preview every surface that confirms it
  # draws, the Settings sheet and a protected device alike.
  defp disk_removal(person) do
    shown = at_name(person) || person.id

    %{
      operation: "programs.remove_disk",
      arguments: %{"person" => person.id},
      resource: shown,
      details: %{"name" => shown, "consequences" => consequences(shown)}
    }
  end

  defp consequences(shown),
    do:
      "Remove #{shown}'s disk? Their files in /work, every program's folder with the programs " <>
        "they installed there, and those programs' sign-ins are removed from this CYFR. This " <>
        "cannot be undone. Snapshots that contain this disk keep their copy until you delete " <>
        "them, and restoring one brings back their athanor and their disk as they were then. " <>
        "If you let #{shown} in again, they start with an empty disk (their programs are " <>
        "still listed, and each is signed in again)."

  defp at_name(%{namespace: name}) when is_binary(name) and name != "", do: "@" <> name
  defp at_name(_person), do: nil

  # A call that ends after the ask was queued leaves the outcome unknown;
  # only no box at all sends nothing. The box clears what pointed at the
  # disk once it hears the answer, whoever still waits for it; a box that
  # ended before then may have cleared it or not, so the caller clears it
  # too, which changes nothing a second time.
  defp ask_removal(instance, athanor_id, pointers) do
    case box_pid(box_of(athanor_id)) do
      nil ->
        {:error, :backends_not_configured}

      pid ->
        GenServer.call(
          pid,
          {:remove_disk, instance, athanor_id, pointers},
          Box.disk_call_timeout_ms()
        )
    end
  catch
    :exit, _ ->
      _ = clear_pointers(instance, athanor_id, pointers)
      {:error, :unanswered}
  end

  # What in this CYFR points at the athanor's disk as its removal is
  # asked, or at the folders of `row_ids` as their emptying is: each thread's
  # saved brain session of each of those program rows
  # (`Arca.ThreadStorage.saved_sessions/2`), and each cleanup of a
  # transcript owed for one (`Opus.Brain.Cleanup.owed/3`), which would
  # open its program on whatever disk the person has next. Fixed here, so
  # the clearing clears these and nothing saved or owed since; `:unread`
  # where the store did not answer, which clears nothing.
  defp pointers(instance, athanor_id) do
    with {:ok, rows} <- Arca.ProgramStorage.list(Prima.Actor.in_athanor(instance, athanor_id)),
         do: pointers(instance, athanor_id, Enum.map(rows, & &1.id)),
         else: (_unread -> :unread)
  end

  defp pointers(instance, athanor_id, ids) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    with {:ok, sessions} <- Arca.ThreadStorage.saved_sessions(actor, ids),
         {:ok, cleanups} <- Opus.Brain.Cleanup.owed(instance, athanor_id, ids) do
      {:ok, %{sessions: sessions, cleanups: cleanups}}
    else
      _unread -> :unread
    end
  end

  @doc false
  # Clear what pointed at `instance`'s athanor's disk as its removal was
  # asked (`pointers/2`), once the disk is removed or may be: each of those
  # sessions while its thread still holds it
  # (`Arca.ThreadStorage.clear_sessions/2`), no program asked to remove a
  # transcript the disk took, and each of those cleanups settled as the
  # removal's (`Opus.Brain.Cleanup.gone/3`). `Opus.Programs.Box` runs it
  # when it hears the answer, and a caller whose box ended before then.
  @spec clear_pointers(Prima.Instance.t(), String.t(), {:ok, map()} | :unread) ::
          :forgotten | :unforgotten
  def clear_pointers(
        %Prima.Instance{} = instance,
        athanor_id,
        {:ok, %{sessions: sessions, cleanups: cleanups}}
      ) do
    with {:ok, _cleared} <-
           Arca.ThreadStorage.clear_sessions(
             Prima.Actor.in_athanor(instance, athanor_id),
             sessions
           ),
         :ok <- Opus.Brain.Cleanup.gone(instance, athanor_id, cleanups) do
      :forgotten
    else
      {:error, _unsettled} -> :unforgotten
    end
  end

  def clear_pointers(%Prima.Instance{}, _athanor_id, :unread), do: :unforgotten

  @doc """
  Every kept home the box holds, its id and the athanor whose disk holds
  it, as the `homes` answer names them (each naming its CYFR,
  `Prima.Instance.Wire`).
  """
  @spec homes() :: {:ok, [%{athanor: String.t(), home_id: String.t()}]} | {:error, term()}
  def homes, do: call(@local, :homes, Box.control_timeout_ms())

  defp call(box, message, timeout) do
    case box_pid(box) do
      nil -> {:error, :backends_not_configured}
      pid -> GenServer.call(pid, message, timeout)
    end
  catch
    :exit, _ -> {:error, :backends_unavailable}
  end

  # ============================================================================
  # A row's sessions
  # ============================================================================

  @doc """
  End every running terminal and brain session of `instance`'s
  athanor's program row `row_id`: the row was changed or deleted, so
  nothing runs as it was defined any more. Answers at once; each terminal
  and each brain holder (`Opus.Brain`) of that CYFR ends `:row_changed`.
  """
  @spec end_mounts(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def end_mounts(%Prima.Instance{} = instance, athanor_id, row_id)
      when is_binary(athanor_id) and is_binary(row_id) do
    for supervisor <- [@relays, Opus.Brain.Holders],
        Process.whereis(supervisor),
        {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(supervisor),
        is_pid(pid),
        do: GenServer.cast(pid, {:row_ended, instance, athanor_id, row_id})

    :ok
  end

  @row_ended_ms 5_000

  @doc """
  End every running terminal and brain session of `instance`'s
  athanor's program row `row_id`, as `end_mounts/3` does, and answer
  `{ended, unconfirmed}`: the terminal sessions that ended, each as
  `running/1` lists one, as each answered its own end; and those of the
  row that did not answer within `@row_ended_ms`, each by its session id,
  which end all the same once they read the end. Only the row's own
  terminals are asked, all at once: another program's, or another
  person's, never holds the answer.
  """
  @spec end_sessions(Prima.Instance.t(), String.t(), String.t()) ::
          {[running()], [%{session: String.t()}]}
  def end_sessions(%Prima.Instance{} = instance, athanor_id, row_id)
      when is_binary(athanor_id) and is_binary(row_id) do
    sessions = row_sessions(instance, row_id)

    # Each ask runs in a task linked to the caller, killed at its bound:
    # the end it asked for stays in the terminal's mailbox, which ends it
    # when it next reads; the caller's death takes its tasks with it.
    answers =
      sessions
      |> Task.async_stream(
        fn {_id, pid} -> row_ended(pid, instance, athanor_id, row_id) end,
        timeout: @row_ended_ms,
        on_timeout: :kill_task,
        max_concurrency: max(length(sessions), 1)
      )
      |> Enum.zip(sessions)

    for pid <- children(Opus.Brain.Holders),
        do: GenServer.cast(pid, {:row_ended, instance, athanor_id, row_id})

    ended = for {{:ok, {:ended, session}}, _} <- answers, do: session
    unconfirmed = for {{:exit, :timeout}, {id, _pid}} <- answers, do: %{session: id}
    {Enum.sort_by(ended, & &1.started_at, DateTime), unconfirmed}
  end

  # The terminals of row `row_id` in `instance`, each registered by the
  # row as it starts (`Opus.Programs.Terminal`), with its session id.
  defp row_sessions(instance, row_id) do
    if Process.whereis(@registry),
      do:
        for(
          {id, pid, registered} <-
            Registry.select(@registry, [
              {{{:row_session, row_id, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
            ]),
          Prima.Instance.same?(registered, instance),
          do: {id, pid}
        ),
      else: []
  end

  defp children(supervisor) do
    if Process.whereis(supervisor),
      do:
        for(
          {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(supervisor),
          is_pid(pid),
          do: pid
        ),
      else: []
  end

  # A terminal that died before it answered is gone, not ended by this.
  defp row_ended(pid, instance, athanor_id, row_id) do
    GenServer.call(pid, {:row_ended, instance, athanor_id, row_id}, :infinity)
  catch
    :exit, _ -> :none
  end

  # ============================================================================
  # Terminals
  # ============================================================================

  @typedoc "Why a terminal session ended (`Opus.Programs.Terminal`)."
  @type ended ::
          :exited
          | {:ended_by, Prima.LocusBackends.ended_by()}
          | :restarted
          | :closed
          | :unanswered
          | :idle
          | :row_changed
          | :standing

  @typedoc """
  Who calls: a person at a screen, as a `Sanctum.Context` the gate reads as
  interactive, or a turn of Aqua's, as `{:turn, context, lineage}`: the
  guest-planed context of a call in that turn's chain and the turn
  lineage the gate stamped on it (`"turn_id"`, `"fence"`, `"step_id"`,
  `"thread_id"`, `"called_by_page"`), which `turn/2` takes from a
  provider's arguments.
  """
  @type caller ::
          Sanctum.Context.t()
          | {:turn, Sanctum.Context.t(), map()}
          | {:browser, Prima.Instance.t(), String.t(), String.t()}

  @typedoc """
  Who a caller is to a session (`caller/1`): a person at a screen, a
  running turn of theirs, or their browser.
  """
  @type principal ::
          {String.t(), String.t()}
          | {String.t(), String.t(), String.t()}
          | {String.t(), String.t(), :browser}

  @typedoc "One of the person's running sessions, as `running/1` answers it."
  @type running :: %{
          required(:session) => String.t(),
          required(:row_id) => String.t(),
          required(:name) => String.t(),
          required(:started_at) => DateTime.t(),
          required(:kept) => boolean(),
          required(:attached) => boolean(),
          required(:by) => :person | :aqua | :browser,
          optional(:opening) => boolean(),
          optional(:sign_in) => boolean()
        }

  @typedoc """
  What a turn reads of its session (`read/3`, `wait/4`): its program's
  name and the output from
  byte offset `from` up to `next`, `dropped` bytes before `from` that are
  no longer kept, and whether the program still runs or how it ended.
  """
  @type transcript :: %{
          program: String.t(),
          output: Opus.Programs.Output.t(),
          from: non_neg_integer(),
          next: non_neg_integer(),
          dropped: non_neg_integer(),
          running: boolean(),
          ended: ended() | nil
        }

  @doc """
  The caller's athanor's enabled program rows, each by its id, its name,
  its pinned command and its epoch, by name: what a turn may start, which
  Aqua's browser is not (`start/3`). Nothing of a row's environment, hosts
  or folder.
  """
  @spec rows(caller()) ::
          {:ok,
           %{
             programs: [
               %{id: String.t(), name: String.t(), command: String.t(), epoch: pos_integer()}
             ]
           }}
          | {:error, term()}
  def rows(caller) do
    with {:ok, _principal} <- who(caller) |> no_stranger(),
         {:ok, rows} <- Arca.ProgramStorage.list(caller_actor(caller)) do
      programs =
        for %{enabled: true, command: command} = row <- rows,
            not Opus.Programs.Definition.browser?(row),
            is_binary(command),
            do: %{id: row.id, name: row.name, command: command, epoch: row.epoch}

      {:ok, %{programs: programs}}
    else
      {:error, :database_error} -> {:error, :unavailable}
      other -> other
    end
  end

  @doc "The most sessions one turn holds at once."
  @spec turn_sessions() :: pos_integer()
  def turn_sessions, do: @turn_sessions

  @doc """
  The caller a provider's call in a turn's chain is: its context and the
  lineage the gate stamped on its arguments (`Sanctum.Dispatch`), the
  arguments a guest sent under those names dropped before it. Which turn
  that is, and whether it is one, `start/3` and every call after it prove
  from the store.
  """
  @spec turn(Sanctum.Context.t(), map()) :: caller()
  def turn(%Sanctum.Context{} = ctx, args) when is_map(args),
    do: {:turn, ctx, Map.take(args, ~w(turn_id fence step_id thread_id called_by_page))}

  @doc """
  The person's browser as a caller: the owner of the session Aqua's
  browser runs in for the person `user_id` of `athanor_id` in `instance`,
  held by `Opus.Browser` alone, which names it here and nowhere else.
  Every call made with it reads from that CYFR's store that the person
  stands; it starts only the rows of the browser's own definition.
  """
  @spec browser(Prima.Instance.t(), String.t(), String.t()) :: caller()
  def browser(%Prima.Instance{} = instance, athanor_id, user_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and user_id != "",
      do: {:browser, instance, athanor_id, user_id}

  @doc """
  A start of `what` refused for room, as the reason its sentence is
  (`Prima.Refusal`, `{:program_full, what, held, names}`): `held` the
  keeper's account of what holds the memory, its holdings of the
  person's own athanor carrying their subjects only where they are
  programs' and terminals' (`Prima.LocusPool.t:held/0`); or nil for a
  start refused for want of a program's place, which carries none.
  `names` are the names of the person's own rows among those subjects,
  read under `actor`, the person's own scope, first: a subject of a row
  the actor cannot read (deleted, or of an athanor they left) is no name
  and is counted by its kind, and what anyone else holds is only ever
  `held`'s one sum, which names nobody. A store that does not answer
  names nothing.
  """
  @spec full(Prima.Actor.t(), String.t(), Prima.LocusPool.held() | nil) ::
          {:program_full, String.t(), Prima.LocusPool.held() | nil, %{String.t() => String.t()}}
  def full(%Prima.Actor{}, what, nil) when is_binary(what), do: {:program_full, what, nil, %{}}

  def full(%Prima.Actor{} = actor, what, held) when is_binary(what) and is_map(held),
    do: {:program_full, what, held, held_names(actor, held)}

  @doc """
  The names of `actor`'s own rows among the subjects of `held` (`full/3`
  says how they are read), by subject; none for no `held`.
  """
  @spec held_names(Prima.Actor.t(), Prima.LocusPool.held() | nil) :: %{String.t() => String.t()}
  def held_names(%Prima.Actor{}, nil), do: %{}
  def held_names(%Prima.Actor{} = actor, %{mine: mine}), do: holder_names(actor, mine)

  defp holder_names(actor, mine) do
    subjects =
      for %{subject: subject} when is_binary(subject) <- mine, into: MapSet.new(), do: subject

    with true <- MapSet.size(subjects) > 0,
         {:ok, rows} <- Arca.ProgramStorage.list(actor) do
      for %{id: id, name: name} <- rows, MapSet.member?(subjects, id), into: %{}, do: {id, name}
    else
      _none_or_unread -> %{}
    end
  end

  @doc """
  Who `caller` is to a session, proved from the store as every call
  here proves it: `{athanor, user}` for a person at a screen,
  `{athanor, user, turn}` for a running turn of theirs that made the call
  itself, `{athanor, user, :browser}` for their browser, and `:stranger`
  for a caller that stands but is none of these (a key, a frame, a
  reagent a turn started, a paused or superseded turn). Refused
  `:not_standing` for a person who no longer stands and `:unavailable`
  when the store cannot answer.
  """
  @spec caller(caller()) ::
          {:ok, principal() | :stranger} | {:error, :not_standing | :unavailable}
  def caller(caller), do: who(caller)

  @doc """
  Start the program row `row_id` of the caller's athanor on a terminal of
  `rows` by `cols`, its pinned command followed by `args`, as a session
  that belongs to the caller (`Opus.Programs.Terminal`): a person's to
  that person, started `by: :person`, a turn's to that turn, started
  `by: :aqua`, the browser's to the person's browser, started
  `by: :browser`. The row must be an enabled program, and the browser's
  a row of its own definition (`:not_browser` otherwise), one session of
  each row at a time (`:already_running`), and those rows start for no other caller
  (an `:invalid_argument` saying so). The browser's start names
  `held_by`, the process that holds the session for the person
  (`Opus.Browser`): the session lives as long as that process, from the
  moment it is asked for, starting or started, and ends `:closed` when it
  is gone (`:invalid_args` without one), and may name a `farewell`, the
  bytes its program ends by itself on, said to it before the session
  closes (`Opus.Programs.Terminal`); `args` are at most
  #{Prima.LocusBackends.max_argv()} words, each readable text
  (`Opus.Programs.Words.readable?/1`) of at most 4096 bytes, as an `Opus.Programs.Words` (a plain list is
  wrapped here), which the session holds wrapped: a person's words are
  what that person typed; a turn's are its own, decided as any of its
  calls. Neither is ever resolved from a vault. A person's start of the
  program's sign-in (`Opus.Programs.Definition.sign_in_word/0`, alone)
  first ends the one that person has of that row, opening or open, so
  there is never a second. With `epoch`, the row must
  still be at that epoch (the one the call names), else `:row_changed`.
  A turn holds at most #{@turn_sessions} sessions at once, ended ones it has not
  stopped among them: the next is refused `:too_many_sessions`. Answers
  the session's id once the service runs it, by `deadline` (Unix
  milliseconds, #{div(60_000, 1000)} s from now unless given): past it
  the start is refused `:deadline`, the box closes whatever the service
  answers later, and a new start can be made at once. Refused
  `:not_standing` (or `:unavailable`) for a caller who does not stand,
  `:not_found` for a caller who is neither, `:not_found`
  or `:disabled` for the row, `:invalid_size` or
  `:invalid_args` for the rest, and as `hold/2` and the session route
  refuse.
  """
  @spec start(caller(), String.t(), %{
          required(:rows) => pos_integer(),
          required(:cols) => pos_integer(),
          required(:args) => Opus.Programs.Words.t() | [String.t()],
          optional(:epoch) => pos_integer() | nil,
          optional(:deadline) => integer(),
          optional(:held_by) => pid(),
          optional(:farewell) => binary()
        }) :: {:ok, String.t()} | {:error, term()}
  def start(caller, row_id, %{rows: rows, cols: cols, args: args} = opts)
      when is_binary(row_id) do
    args = Opus.Programs.Words.new(args)

    instance = caller_instance(caller)

    with {:ok, principal} <- who(caller) |> no_stranger(),
         :ok <- size(rows, cols),
         :ok <- args(args),
         {:ok, held_by} <- held_by(principal, Map.get(opts, :held_by)),
         :ok <- room(instance, principal),
         {:ok, row} <- program_row(caller_actor(caller), row_id),
         :ok <- browser_row(principal, row),
         :ok <- at_epoch(row, Map.get(opts, :epoch)),
         owner = %{
           instance: instance,
           athanor_id: row.athanor_id,
           server_id: row.id,
           epoch: row.epoch
         },
         home_id = if(row.home == "kept", do: row.id),
         deadline = Map.get(opts, :deadline, System.system_time(:millisecond) + @start_ms) do
      {athanor_id, user_id, turn_id} = parts(principal)

      spec = [
        instance: instance,
        athanor_id: athanor_id,
        user_id: user_id,
        turn_id: turn_id,
        row_id: row.id,
        row_name: row.name,
        home_id: home_id,
        owner: owner,
        argv: args,
        by: by(principal),
        held_by: held_by,
        farewell: Map.get(opts, :farewell),
        rows: rows,
        cols: cols,
        sign_in:
          by(principal) == :person and
            Opus.Programs.Words.list(args) == [Opus.Programs.Definition.sign_in_word()],
        account: by(principal) == :person and Opus.Brain.brain_row?(row)
      ]

      if spec[:sign_in], do: earlier_ended(instance, row.id, principal)

      principal
      |> started(spec, deadline, _again? = true)
      |> roomless(caller_actor(caller), row.name)
    end
  catch
    :exit, _ -> {:error, :backends_unavailable}
  end

  # One try of a start is one id and one lifetime. One of a boot the
  # service no longer runs is refused before anything of it runs, and is
  # made again once, when the try before it has gone.
  defp started(principal, spec, deadline, again?) do
    with {:ok, {id, lifetime}} <- new_terminal(principal, spec[:owner], spec[:home_id]) do
      name = terminal_name(id, spec[:instance], principal)
      named = [name: name, id: id, lifetime: lifetime] ++ spec
      wait = max(deadline - System.system_time(:millisecond), 0) + @answer_margin_ms

      case DynamicSupervisor.start_child(@relays, {Terminal, named}) do
        {:ok, pid} ->
          ended = Process.monitor(pid)

          case open(pid, deadline, wait) do
            {:error, {:refused, :stale_boot, _boot}} when again? ->
              receive do
                {:DOWN, ^ended, :process, ^pid, _reason} ->
                  started(principal, spec, deadline, false)
              after
                wait -> {:error, :deadline}
              end

            answer ->
              Process.demonitor(ended, [:flush])
              answer
          end

        # Another sign-in of the row began meanwhile: the later is this one,
        # which ends it, inside the start's own deadline.
        :ignore ->
          cond do
            not spec[:sign_in] ->
              {:error, :already_running}

            System.system_time(:millisecond) > deadline ->
              {:error, :deadline}

            true ->
              earlier_ended(spec[:instance], spec[:row_id], principal)
              started(principal, spec, deadline, again?)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The person's sign-in of the row, opening or open, is ended, and gone,
  # before another starts. One whose close the box did not confirm is gone
  # here all the same, and the box still owes its close.
  defp earlier_ended(instance, row_id, principal) do
    if pid = sign_in(instance, row_id) do
      monitor = Process.monitor(pid)
      wait = Box.close_timeout_ms() + @answer_margin_ms

      try do
        GenServer.call(pid, {:close, principal}, wait)
      catch
        :exit, _timeout_or_gone -> :ok
      end

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        wait -> Process.demonitor(monitor, [:flush])
      end
    end

    :ok
  end

  defp sign_in(instance, row_id) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, Terminal.sign_in_key(instance, row_id)) do
        [{pid, _instance}] -> pid
        [] -> nil
      end
    end
  end

  # A start refused for room is said by its sentence, the person's own
  # holdings named under the person's own scope (`full/3`).
  defp roomless({:error, {:refused, {:capacity, held}, _boot}}, actor, name),
    do: {:error, full(actor, name, held)}

  defp roomless({:error, {:refused, :capacity, _boot}}, actor, name),
    do: {:error, full(actor, name, nil)}

  defp roomless(answer, _actor, _name), do: answer

  # The terminal's id, made by the box, whose root proves it: the handle
  # of the one lifetime this try is, fixed before anything is asked.
  defp new_terminal(principal, owner, home_id) do
    call(
      box_of(owner.athanor_id),
      {:terminal_id, principal, owner, home_id},
      Box.control_timeout_ms()
    )
  end

  # A start refused for its deadline is ended by its session's owner,
  # which owes the box its close: an answer the owner gives after the
  # caller stopped waiting never leaves a session nobody started.
  defp open(pid, deadline, wait) do
    GenServer.call(pid, {:open, deadline}, wait)
  catch
    :exit, {:timeout, _} ->
      GenServer.cast(pid, :refused)
      {:error, :deadline}

    :exit, _ ->
      {:error, :backends_unavailable}
  end

  @doc """
  End the caller's sign-in of the program row named `name`, opening or
  open, if there is one: asked of the session itself, which carries it out
  whoever is still there, its start refused `:closed`. Answers at once; the
  end is announced as any session's (`Cyfr.Bus.Program`).
  """
  @spec end_sign_in(caller(), String.t()) :: :ok
  def end_sign_in(caller, name) when is_binary(name) do
    with {:ok, principal} <- who(caller),
         {:ok, row} <- Arca.ProgramStorage.get(caller_actor(caller), name),
         pid when is_pid(pid) <- sign_in(caller_instance(caller), row.id),
         do: GenServer.cast(pid, {:end_sign_in, principal})

    :ok
  end

  @doc """
  Attach the calling process to the caller's session `session_id`:
  answered the last of its output (an `Opus.Programs.Output`), the
  terminal's size and whether it is kept, after which the process
  receives `{Opus.Programs, session_id, {:bytes, delivery, output}}`,
  each output an `Opus.Programs.Output` and each delivery a fresh random
  token, the next only once it said it took the last by its token
  (`taken/3`); `{Opus.Programs, session_id, {:tail, delivery, output}}`
  when more came meanwhile than is kept for it, the last
  #{div(256 * 1024, 1024)} KiB, to show in place of what it showed; and
  `{Opus.Programs, session_id, {:ended, reason}}` once (`t:ended/0`),
  after what is held for it, whatever it owes. Attaching again is
  attaching once.
  `{:error, :not_found}` for a session that is not running or not the
  caller's own: a person's screen attaches to no session a turn started.
  """
  @spec attach(caller(), String.t()) ::
          {:ok,
           %{
             tail: Opus.Programs.Output.t(),
             rows: pos_integer(),
             cols: pos_integer(),
             kept: boolean()
           }}
          | {:error, term()}
  def attach(caller, session_id),
    do: terminal_call(caller, session_id, &{:attach, &1, self()})

  @doc "Detach the calling process from the session; it ends nothing and answers `:ok`."
  @spec detach(caller(), String.t()) :: :ok
  def detach(caller, session_id) do
    _ = terminal_call(caller, session_id, &{:detach, &1, self()})
    :ok
  end

  @doc """
  Type `bytes` on the caller's own session's terminal, as they are: at
  most #{div(@max_input, 1024)} KiB a call, the wire's one input
  (`Prima.LocusBackends.max_chunk_bytes/0`; `{:error, :too_large}` past it), so one
  call holds the caller, and the service, for one write alone.
  `{:error, :ended}` once its program no longer runs,
  `{:error, :unavailable}` when the service did not take them.
  """
  @spec input(caller(), String.t(), binary()) :: :ok | {:error, term()}
  def input(_caller, _session_id, ""), do: :ok

  def input(_caller, _session_id, bytes)
      when is_binary(bytes) and byte_size(bytes) > @max_input,
      do: {:error, :too_large}

  def input(caller, session_id, bytes) when is_binary(bytes) do
    with {:ok, grant, session} <- terminal_call(caller, session_id, &{:use, &1}),
         do: typed(Session.input(grant, session, bytes))
  end

  @doc """
  The calling process, attached to the session, took the delivery whose
  token is `delivery` (a page's browser drew it): when that is the one
  outstanding for it, it is handed what came since, or the next output.
  Until it says so it is handed nothing more, and what comes meanwhile
  is kept for it, the last #{div(256 * 1024, 1024)} KiB at most
  (`Opus.Programs.Terminal`); any other token answers `:ok` and changes
  nothing. `{:error, :not_found}` for a session it is not attached to.
  """
  @spec taken(caller(), String.t(), String.t()) :: :ok | {:error, term()}
  def taken(caller, session_id, delivery) when is_binary(delivery),
    do: terminal_call(caller, session_id, &{:taken, &1, self(), delivery})

  @doc "Set the session's terminal to `rows` by `cols`; its program is signalled the change."
  @spec resize(caller(), String.t(), pos_integer(), pos_integer()) ::
          :ok | {:error, term()}
  def resize(caller, session_id, rows, cols) do
    with :ok <- size(rows, cols),
         {:ok, grant, session} <- terminal_call(caller, session_id, &{:resize, &1, rows, cols}),
         do: typed(Session.resize(grant, session, rows, cols))
  end

  @doc """
  Mark the session kept (`true`), so a day with nothing attached and
  nothing printed does not end it, or not (`false`).
  """
  @spec keep(caller(), String.t(), boolean()) :: :ok | {:error, term()}
  def keep(caller, session_id, kept) when is_boolean(kept),
    do: terminal_call(caller, session_id, &{:keep, &1, kept})

  @doc """
  What the caller's own session printed after byte offset `offset`, as it
  stands now (`t:transcript/0`): the session keeps the last
  #{div(256 * 1024, 1024)} KiB of its output, counted from its first byte,
  and answers at most #{div(Opus.Programs.Terminal.read_bytes(), 1024)} KiB a call; bytes before
  what it keeps are counted, not answered. A session whose program
  exited by itself still answers its last output, and that it ended,
  until its turn ends or it is stopped. `{:error, :not_found}` for a
  session that is not the caller's own.
  """
  @spec read(caller(), String.t(), non_neg_integer()) ::
          {:ok, transcript()} | {:error, term()}
  def read(caller, session_id, offset) when is_integer(offset) and offset >= 0,
    do: terminal_call(caller, session_id, &{:read, &1, offset})

  @doc """
  `read/3`, once the session has printed past `offset` and then printed
  nothing for half a second (`Opus.Programs.Terminal`), or its program
  has ended, or `ms` has passed, whichever comes first: with `:infinity`,
  as long as that takes, and `ms` at most what a timer holds
  (`Prima.Operation.longest_wait_ms/0`, which `Opus.Programs.Provider`
  checks at the arguments). A session of the caller's own with no process,
  its run lost with the holder at a restart of CYFR, answers
  `{:error, :ended}`, read from what its id names (`Opus.Programs.Box`,
  "A terminal's id"); any other `{:error, :not_found}`. A session whose
  process lives but did not answer in time is still running:
  `{:error, :still_running}`.
  """
  @spec wait(caller(), String.t(), non_neg_integer(), non_neg_integer() | :infinity) ::
          {:ok, transcript()} | {:error, term()}
  def wait(caller, session_id, offset, ms)
      when is_integer(offset) and offset >= 0 and
             ((is_integer(ms) and ms >= 0) or ms == :infinity) do
    with {:ok, principal} <- who(caller) do
      case terminal_pid(session_id, caller_instance(caller), principal, :owner) do
        nil ->
          lost(caller, session_id)

        pid ->
          # Every check has passed: from here a post answers a turn's wait
          # early (`Sanctum.RunningTasks.wake/1`).
          :ok = Sanctum.RunningTasks.waiting()
          waited(pid, {:wait, principal, offset, ms}, answer_timeout(ms), caller, session_id)
      end
    end
  end

  # How long the caller waits on the terminal's answer: past its own time,
  # within what a timer holds (`Prima.Operation.longest_wait_ms/0`).
  defp answer_timeout(:infinity), do: :infinity

  defp answer_timeout(ms),
    do: min(ms + @answer_margin_ms + 5_000, Prima.Operation.longest_wait_ms())

  # A wait the process answers; one it did not answer in time still runs,
  # and one whose process went meanwhile is read as gone.
  defp waited(pid, message, timeout, caller, session_id) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :still_running}
    :exit, _gone -> lost(caller, session_id)
  end

  # A session with no process to answer: ended, when its id names one of
  # the caller's own; otherwise not found, as a stranger's id reads.
  defp lost(caller, session_id) do
    with {:ok, principal} <- who(caller) do
      case terminal_named(caller_instance(caller), session_id, principal) do
        {:ok, whose, _lifetime} ->
          if reaches?(principal, whose, :owner),
            do: {:error, :ended},
            else: {:error, :not_found}

        _none_or_unread ->
          {:error, :not_found}
      end
    end
  end

  @doc """
  End the caller's session `session_id`, carried out whether or not the
  caller waits for it: `{:ok, :closed}` once the service confirmed it,
  `{:ok, :already_gone}` for a session that is not running (or not the
  caller's), and `{:error, :unanswered}` when the service did not
  confirm it in time, the box still owing the close. A session with no
  process here, after a restart of CYFR too, is closed by the lifetime its
  id names (`Opus.Programs.Box`, "A terminal's id") and is `:already_gone`
  only once the service confirmed that; an id that names no lifetime the
  caller may close is `:already_gone` with the service not asked. The
  session ends
  `:closed` of a close confirmed and `:unanswered` of one that was not,
  said so to every process attached. A person closes their own sessions, those their
  turns started and their browser's; a turn or the browser closes only
  its own.
  """
  @spec close(caller(), String.t()) ::
          {:ok, :closed | :already_gone} | {:error, :unanswered | term()}
  def close(caller, session_id) do
    with {:ok, principal} <- who(caller) do
      instance = caller_instance(caller)

      case terminal_pid(session_id, instance, principal, :closing) do
        nil ->
          close_gone(instance, session_id, principal)

        pid ->
          close_terminal(pid, instance, principal, session_id)
      end
    end
  catch
    :exit, _ -> {:error, :unanswered}
  end

  defp close_terminal(pid, instance, principal, session_id) do
    wait = Terminal.farewell_ms() + Box.close_timeout_ms() + @answer_margin_ms
    GenServer.call(pid, {:close, principal}, wait)
  catch
    :exit, {:timeout, _} -> {:error, :unanswered}
    :exit, _ -> close_gone(instance, session_id, principal)
  end

  # A session with no process is gone once its lifetime's place is back.
  # Who may ask that is who could have closed it, read from its id; to
  # anyone else, as for an id CYFR made no lifetime of, it is gone.
  defp close_gone(instance, session_id, principal) do
    case terminal_named(instance, session_id, principal) do
      {:ok, whose, lifetime} ->
        if reaches?(principal, whose, :closing) do
          with :ok <- box_close(lifetime), do: {:ok, :already_gone}
        else
          {:ok, :already_gone}
        end

      :none ->
        {:ok, :already_gone}

      # No box could read the id, so nothing says what it names is gone.
      {:error, _unread} ->
        {:error, :unanswered}
    end
  end

  # Whose the terminal `session_id` is and the lifetime it names in
  # `instance`, for `principal` (`Opus.Programs.Box`, "A terminal's id").
  defp terminal_named(instance, session_id, principal),
    do: call(@local, {:terminal_named, instance, session_id, principal}, Box.control_timeout_ms())

  @doc """
  The caller's running sessions in the caller's athanor, oldest first: a
  person's own, those the person's turns started (`by: :aqua`) and their
  browser's (`by: :browser`); a turn's or the browser's own. Each says
  whether it is still `opening` and whether it is a program's `sign_in`,
  which is none of its own terminals. A session that does not answer in time
  makes the list `{:error, :unanswered}`, never a shorter one.
  """
  @spec running(caller()) :: {:ok, [running()]} | {:error, term()}
  def running(caller) do
    with {:ok, principal} <- who(caller) do
      pids =
        if Process.whereis(@registry),
          do: @registry |> Registry.select(listing(principal)) |> own(caller_instance(caller)),
          else: []

      answers = Enum.map(pids, &summary(&1, principal))

      # A list read whole or not at all: a session that does not answer
      # in time may still run, so the list is unread, never shorter.
      if :unanswered in answers do
        {:error, :unanswered}
      else
        summaries = for {:ok, summary} <- answers, do: summary
        {:ok, Enum.sort_by(summaries, & &1.started_at, DateTime)}
      end
    end
  end

  # A person lists their own sessions, their turns' and their browser's; a
  # turn or the browser its own. Each is answered beside the CYFR it was
  # registered in (`own/2`).
  defp listing({athanor_id, user_id} = person) do
    [
      {{{:terminal, :_}, :"$1", {:"$2", person}}, [], [{{:"$1", :"$2"}}]},
      {{{:terminal, :_}, :"$1", {:"$2", {athanor_id, user_id, :_}}}, [], [{{:"$1", :"$2"}}]}
    ]
  end

  defp listing({_athanor_id, _user_id, _turn_id} = turn),
    do: [{{{:terminal, :_}, :"$1", {:"$2", turn}}, [], [{{:"$1", :"$2"}}]}]

  defp listing(:stranger), do: []

  # The sessions of `instance` among those a registry select answered,
  # each with the CYFR it was registered in: one of another CYFR, whatever
  # its owner's ids, is none.
  defp own(entries, instance) do
    for {pid, %Prima.Instance{} = registered} <- entries,
        Prima.Instance.same?(registered, instance),
        do: pid
  end

  # A session that ended between the select and the call is gone; one
  # that does not answer in time is unanswered.
  defp summary(pid, principal) do
    GenServer.call(pid, {:summary, principal}, 5_000)
  catch
    :exit, {:timeout, _} -> :unanswered
    :exit, _ -> {:error, :not_found}
  end

  @doc """
  End every session the turn `turn_id` of `instance`'s athanor started, as
  its turn ended (`:standing`): its process stops, and the box closes its
  session; one still opening refuses its start. Called once the turn's row
  is marked ended, so a start that registered too late for this call
  reads that mark before it opens anything and is refused
  (`Opus.Programs.Terminal`). Answers at once.
  """
  @spec end_turn(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def end_turn(%Prima.Instance{} = instance, athanor_id, turn_id)
      when is_binary(athanor_id) and is_binary(turn_id) do
    if Process.whereis(@registry) do
      turn = {{:terminal, :_}, :"$1", {:"$2", {athanor_id, :_, turn_id}}}

      for pid <- own(Registry.select(@registry, [{turn, [], [{{:"$1", :"$2"}}]}]), instance),
          do: GenServer.cast(pid, {:turn_ended, turn_id})
    end

    :ok
  end

  @doc false
  # Whether the person stands on `instance` (`Sanctum.Caller.stands?/2`)
  # and the athanor is active and theirs, read from that CYFR's store and
  # from no context: the one reading of a session's standing, for its
  # owner as for a turn's call.
  @spec stands(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, boolean()} | {:error, :unavailable}
  def stands(%Prima.Instance{} = instance, athanor_id, user_id) do
    with {:ok, true} <- Sanctum.Caller.stands?(instance, user_id),
         {:ok, athanor} <- Sanctum.Tenancy.Athanors.get(instance, athanor_id) do
      {:ok, athanor.status == "active" and athanor.owner_user_id == user_id}
    else
      {:ok, false} -> {:ok, false}
      {:error, :not_found} -> {:ok, false}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc false
  # The status of the turn `turn_id` of `instance`'s athanor, read from
  # the store: nil for a turn it does not hold, `{:error, :unavailable}`
  # when it cannot answer. A turn keeps its sessions while it is open and
  # uses them only while it is running.
  @spec turn_status(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :unavailable}
  def turn_status(%Prima.Instance{} = instance, athanor_id, turn_id) do
    case Arca.TurnStorage.get(Prima.Actor.in_athanor(instance, athanor_id), turn_id) do
      {:ok, %{status: status}} -> {:ok, status}
      {:error, :not_found} -> {:ok, nil}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Who the caller is to a session: `{athanor, user}` for a person at a
  # screen, `{athanor, user, turn}` for a turn, `:stranger` for a caller
  # that stands but is neither.
  defp who(%Sanctum.Context{} = ctx), do: person(ctx)

  defp who({:turn, %Sanctum.Context{} = ctx, lineage}) when is_map(lineage),
    do: turn_of(ctx, lineage)

  # The person's browser stands while its person does, read from the store
  # and from no context, as a session's owner reads its person.
  defp who({:browser, instance, athanor_id, user_id})
       when is_binary(athanor_id) and is_binary(user_id) do
    case stands(instance, athanor_id, user_id) do
      {:ok, true} -> {:ok, {athanor_id, user_id, :browser}}
      {:ok, false} -> {:error, :not_standing}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  # The person a session may belong to: the caller stands now (a context
  # validated within the caller bound is used as it is, and any other is
  # read again from the store, `Sanctum.Caller.revalidate_session/1`, as a
  # page's guard does), and is that person at a screen, as the gate reads
  # an interactive caller (`Sanctum.Consent.authorize_interactive/1`). A
  # caller who stands but is no person at a screen, a key among them, is
  # answered as a stranger is: `:stranger`, which finds no session.
  defp person(%Sanctum.Context{athanor_id: athanor_id} = ctx) do
    current =
      if Sanctum.Caller.fresh?(ctx), do: {:ok, ctx}, else: Sanctum.Caller.revalidate_session(ctx)

    case current do
      {:ok, %{authenticated: true, athanor_id: ^athanor_id, user_id: user_id} = current}
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and user_id != "" ->
        case Sanctum.Consent.authorize_interactive(current) do
          {:ok, :interactive} -> {:ok, {athanor_id, user_id}}
          {:error, _not_at_a_screen} -> {:ok, :stranger}
        end

      {:error, :unavailable} ->
        {:error, :unavailable}

      _not_standing ->
        {:error, :not_standing}
    end
  end

  # The turn a chain's call comes from, proved from the store and never
  # from an argument: the context is a call inside a running chain
  # (guest-planed, which no screen's context is, and no context returns
  # from) that the gate reads as interactive there
  # (`Sanctum.Consent.authorize_interactive_in_chain/1`, a person's own
  # sign-in; a key's chain is not); the call is the turn's own, not a
  # reagent's it started (the lineage is a turn's); its person stands; and
  # the store holds the lineage's turn open in its thread, in the
  # context's athanor, at the lineage's fence, and that person asked for
  # it. A turn that is paused, ending or not yet
  # running again is a stranger to its own sessions: they stay and go on
  # printing, and it uses them once it runs. The lineage is the gate's
  # (`Sanctum.Dispatch` drops what a guest sends under its names and stamps
  # its own), and which turn is the person's own is the store's one rule
  # (`Arca.TurnStorage.own_turn/3`): a page's call through the turn and a
  # reagent's are none. Anything else is a stranger.
  defp turn_of(%Sanctum.Context{plane: :guest, authenticated: true} = ctx, lineage)
       when is_binary(ctx.athanor_id) and ctx.athanor_id != "" and is_binary(ctx.user_id) and
              ctx.user_id != "" do
    %{athanor_id: athanor_id, user_id: user_id, instance: instance} = ctx

    with {:ok, :interactive} <- Sanctum.Consent.authorize_interactive_in_chain(ctx),
         {:ok, true} <- stands(instance, athanor_id, user_id),
         {:ok, %{status: "running", id: turn_id}} <-
           Arca.TurnStorage.own_turn(Sanctum.Context.actor(ctx), user_id, lineage) do
      {:ok, {athanor_id, user_id, turn_id}}
    else
      {:ok, %{status: _not_running}} -> {:ok, :stranger}
      {:error, reason} when reason in [:by_page, :by_reagent, :not_open] -> {:ok, :stranger}
      {:error, {:surface_not_permitted, _method}} -> {:ok, :stranger}
      {:error, :not_authenticated} -> {:ok, :stranger}
      {:ok, false} -> {:error, :not_standing}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp turn_of(%Sanctum.Context{}, _lineage), do: {:ok, :stranger}

  defp caller_actor(%Sanctum.Context{} = ctx), do: Sanctum.Context.actor(ctx)
  defp caller_actor({:turn, ctx, _lineage}), do: Sanctum.Context.actor(ctx)

  defp caller_actor({:browser, instance, athanor_id, _user_id}),
    do: Prima.Actor.in_athanor(instance, athanor_id)

  # The CYFR a caller acts in: its context's, or the one its browser was
  # named in (`browser/3`).
  defp caller_instance(%Sanctum.Context{instance: instance}), do: instance
  defp caller_instance({:turn, %Sanctum.Context{instance: instance}, _lineage}), do: instance
  defp caller_instance({:browser, instance, _athanor_id, _user_id}), do: instance

  defp parts({athanor_id, user_id}), do: {athanor_id, user_id, nil}
  defp parts({athanor_id, user_id, :browser}), do: {athanor_id, user_id, nil}
  defp parts({athanor_id, user_id, turn_id}), do: {athanor_id, user_id, turn_id}

  # The browser's session is held by one process, named at its start; no
  # other session is.
  defp held_by({_athanor_id, _user_id, :browser}, pid) when is_pid(pid), do: {:ok, pid}
  defp held_by({_athanor_id, _user_id, :browser}, _none), do: {:error, :invalid_args}
  defp held_by(_principal, _pid), do: {:ok, nil}

  defp by({_athanor_id, _user_id}), do: :person
  defp by({_athanor_id, _user_id, :browser}), do: :browser
  defp by({_athanor_id, _user_id, _turn_id}), do: :aqua

  # The browser's owner starts the row of the browser's own definition and
  # no other, so no program of the person's becomes reachable through it;
  # and that row starts for nobody else, so neither a person's terminal
  # nor a turn's run holds the browser's profile or drives its Chrome
  # past the person's browser setting.
  defp browser_row({_athanor_id, _user_id, :browser}, row) do
    if Opus.Programs.Definition.browser?(row), do: :ok, else: {:error, :not_browser}
  end

  defp browser_row(_principal, row) do
    if Opus.Programs.Definition.browser?(row), do: {:error, @browser_row}, else: :ok
  end

  # A turn holds at most `@turn_sessions` sessions at once; the person's
  # browser one of each row, which its session holds as it starts
  # (`Opus.Programs.Terminal`); a person's starts are bounded by the box.
  defp room(_instance, {_athanor_id, _user_id, :browser}), do: :ok

  defp room(instance, {_athanor_id, _user_id, _turn_id} = turn) do
    held =
      if Process.whereis(@registry) do
        spec = [{{{:terminal, :_}, :"$1", {:"$2", turn}}, [], [{{:"$1", :"$2"}}]}]
        @registry |> Registry.select(spec) |> own(instance) |> length()
      else
        0
      end

    if held < @turn_sessions, do: :ok, else: {:error, :too_many_sessions}
  end

  defp room(_instance, _person), do: :ok

  defp at_epoch(_row, nil), do: :ok
  defp at_epoch(%{epoch: epoch}, epoch), do: :ok
  defp at_epoch(_row, _shown), do: {:error, :row_changed}

  defp no_stranger({:ok, :stranger}), do: {:error, :not_found}
  defp no_stranger(answer), do: answer

  defp terminal_call(caller, session_id, message, timeout \\ 5_000) when is_binary(session_id) do
    with {:ok, principal} <- who(caller) do
      case terminal_pid(session_id, caller_instance(caller), principal, :owner) do
        nil -> {:error, :not_found}
        pid -> GenServer.call(pid, message.(principal), timeout)
      end
    end
  catch
    :exit, _ -> {:error, :not_found}
  end

  # A session is registered under its id beside the CYFR it runs for and
  # its owner.
  defp terminal_name(id, instance, principal),
    do: {:via, Registry, {@registry, {:terminal, id}, {instance, principal}}}

  # The session's process, when the caller may reach it: whose it is is
  # read from the registry, beside its name, before the process is asked
  # anything, so a stranger's answer never depends on the session's
  # state. A session of another CYFR is a stranger's. Only its owner
  # reaches it, but for a close, which a person may also make of a session
  # one of their turns started.
  defp terminal_pid(session_id, instance, principal, reach) when is_binary(session_id) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, {:terminal, session_id}) do
        [{pid, {%Prima.Instance{} = registered, owner}}] ->
          if Prima.Instance.same?(registered, instance) and reaches?(principal, owner, reach),
            do: pid

        _none_or_another ->
          nil
      end
    end
  end

  defp reaches?(:stranger, _owner, _reach), do: false
  defp reaches?(owner, owner, _reach), do: true
  defp reaches?({athanor_id, user_id}, {athanor_id, user_id, _turn}, :closing), do: true
  defp reaches?(_principal, _owner, _reach), do: false

  defp program_row(actor, row_id) do
    case Arca.ProgramStorage.get_by_id(actor, row_id) do
      {:ok, %{enabled: true} = row} -> {:ok, row}
      {:ok, _disabled} -> {:error, :disabled}
      {:error, :not_found} -> {:error, :not_found}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp size(rows, cols) do
    max = Prima.KeeperProtocol.max_pty_size()

    if is_integer(rows) and is_integer(cols) and rows in 1..max//1 and cols in 1..max//1,
      do: :ok,
      else: {:error, :invalid_size}
  end

  defp args(%Opus.Programs.Words{list: args}) when is_list(args) do
    if length(args) <= Prima.LocusBackends.max_argv() and Enum.all?(args, &arg?/1),
      do: :ok,
      else: {:error, :invalid_args}
  end

  defp arg?(arg),
    do: is_binary(arg) and byte_size(arg) <= 4096 and Opus.Programs.Words.readable?(arg)

  # What a write to a terminal answered.
  defp typed({:ok, :running}), do: :ok
  defp typed({:ok, :ended}), do: {:error, :ended}

  # The terminal's own reader says why it ended; a write to it is refused
  # as to any ended session.
  defp typed({:ok, {:ended_by, _cause}}), do: {:error, :ended}

  defp typed({:error, {:refused, code, _boot}}) when code in [:unknown_session | @stale],
    do: {:error, :ended}

  defp typed({:error, _unanswered}), do: {:error, :unavailable}

  # ============================================================================
  # A holder's sessions
  # ============================================================================

  @doc """
  A new lifetime of `named` (its `program`, `key`, `mode`, `:run` unless it
  names one, and `home_id`) under `grant` and of its service boot: one
  process, which `box_open/4` opens and `box_close/1` ends.
  """
  @spec lifetime(grant(), map()) :: Box.lifetime()
  defdelegate lifetime(grant, named), to: Box

  @doc """
  The box's open of `lifetime` for the holder `holder`, the only open
  there is (a tool server's, a brain's and a terminal's), with `params`
  (`argv`, a terminal's `rows` and `cols`, and `alone` for one that may
  run beside no other of its owner's), answered by `deadline`
  (Unix milliseconds). Answers the lifetime's session, with the digest of
  the packs it was started with (`Opus.Programs.Session.open/3`), `{:error,
  :deadline}` past it, `{:error, :control_plane_lost}` for a BEAM
  without its slot, `:packs_unready` or `:packs_moved` for a program that
  loads the person's packs whose copy could not be made ready before it
  (`Opus.Programs.Session`), `:program_in_use` for one to run alone while
  another of its owner's is held, `:program_updating` for any other
  meanwhile, or the refusal: `lifetime_over` for one closed or
  ended, and `stale_boot` for one of another boot of the service, whose
  caller holds again and mints another. An open that is never given has
  its lifetime closed (`Opus.Programs.Box`, "Sessions").
  """
  @spec box_open(Box.lifetime(), pid(), map(), integer()) ::
          {:ok, %{session: String.t(), resumed: boolean(), packs: String.t() | nil}}
          | {:error, term()}
  def box_open(lifetime, holder, params, deadline) do
    wait = max(deadline - System.system_time(:millisecond), 0) + @answer_margin_ms
    message = {:session_open, lifetime, holder, params, deadline}

    case call(box_of(lifetime.athanor), message, wait) do
      {:error, :backends_unavailable} -> {:error, :deadline}
      answer -> answer
    end
  end

  @doc """
  End `lifetime`, and no other: the box owes the close until the service
  confirms it. Answers `:ok` once the service has confirmed that nothing
  of the lifetime is held, and so its place is back, whether or not this
  box knew of it, and `{:error, :unanswered}` when it did not, the close
  window passed or the box could send nothing; either way only then, so
  the holder's release of the owner after it never outruns it. A holder
  with an earlier deadline may bound its own wait. The box still owes
  the close.
  """
  @spec box_close(Box.lifetime()) :: :ok | {:error, :unanswered}
  @spec box_close(Box.lifetime(), non_neg_integer()) :: :ok | {:error, :unanswered}
  def box_close(lifetime, timeout_ms \\ box_close_timeout_ms()) do
    wait = min(timeout_ms, box_close_timeout_ms())

    case call(box_of(lifetime.athanor), {:session_close, lifetime}, wait) do
      :ok -> :ok
      {:error, _unanswered} -> {:error, :unanswered}
    end
  end

  @doc "The most time a holder waits for the box to confirm a lifetime's close."
  @spec box_close_timeout_ms() :: pos_integer()
  defdelegate box_close_timeout_ms(), to: Box, as: :close_timeout_ms
end
