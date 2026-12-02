# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ControlPlane do
  @moduledoc """
  Whether this CYFR's open opening holds the lease on its file, and under
  which generation: the one `leases` row its claimant
  (`Cyfr.Instances.Lease`) takes, and the cached copy every gate reads.

  Every gate in the product asks `held?/1` on the way in: the operation
  catalog before dispatch, the ownership plug on every request, the runner
  before it starts a thread, each background job on every tick. So that
  question is a table read and an integer comparison, never a query. The
  row is the authority; the cache is what the authority leaves behind, and
  this module writes both so they cannot drift apart. The claimant keeps
  no second copy: what it wrote through `take/4` is what it reads back
  through `held/1`.

  ## The owner

  The lease's owner is an opening's activation (`Prima.Instance`), minted
  at each opening and never reused. Every claimant of work that is alive
  while the lease is (an occurrence's `claimed_by`, a turn's
  `runner_id`, an attempt the control plane holds, a job claim, a budget
  charge) names that same activation, so work is live exactly while its
  activation holds the row (`live_member?/2`).

  `owner/1` is the one answer to "which activation acts now". It names an
  activation only while three things hold at once: the open
  `Arca.Instance` is that activation's; the slot cached here is that
  activation's and `held?/1` is true; and its owner has declared the
  opening open (`declare_open/1`), once every check of the opening has
  passed. So an opening that waits for the row, or holds it and has not
  passed its own checks, has no owner, and a claimant that lives across
  openings claims nothing for it. The opening's own steps before the
  declaration act through the slot their take returned and
  `member_slot/1`, which answers a slot only while it is the open
  instance's.

  ## The cached standing

  What an opening holds lives in one row of a table its `Arca.Instance`
  owns and makes before any of its children starts: keyed by its CYFR's
  id, holding its activation, its standing, its generation, its slot and
  its declaration. Each opening reads and writes its own row alone, so
  two CYFRs open in one BEAM hold their leases apart, and the table goes
  with the opening however it ends: a lease process killed outright, or
  a supervisor that dies, hands the next opening nothing. An opening
  that is not open here has no row: it holds nothing, has no owner and
  no slot, and a record for it writes nothing.

  ## The row

  One row, `id = 1`, whoever holds it. Losing it ends the opening that
  held it: a renewal that finds the row taken, or its own lease run out,
  records the loss and never renews again, and the next opening, another
  activation, takes the row over once its lease has run out. The row
  survives every opening, so the generation carries on from the last
  instead of starting again at one: an opening must never reissue a
  generation a worker has already retired. `node` names the BEAM the
  holder runs in, for the operator reading who holds the file; it decides
  nothing.

  `generation` and `fence` do different jobs. `generation` is the outward
  stamp on what the holder issues — worker assignments, host-call
  bindings, bridge grants — and rises only when the row is taken over
  past its lease. `fence` is the row's write token, raised by every write,
  so a renewal is itself a compare-and-set and two writers cannot
  interleave. `(node, owner, generation)` is the slot a write verifies.

  ## The two clocks

  Which opening holds the row is decided on DATABASE time
  (`Arca.ServerMetaStorage.now!/0`), inside the transaction that writes
  it: a take compares the lease it is replacing against the database's
  clock.

  How long an opening goes on believing its own answer is decided on its
  BEAM's MONOTONIC clock: `held?/1` compares it with a deadline on that
  clock, which a step of the wall clock, a leap second or an operator's
  hand cannot move. `take/4` and `renew/2` read the monotonic clock once,
  BEFORE they issue their write, and publish as the deadline that instant
  plus the lease, less `margin_ms/0` for the two clocks' rate difference.
  Nothing after the write reads the clock again, so a process paused
  anywhere between its write and its record publishes a deadline that has
  only run down, and what this module believes always runs out before the
  row it stands for becomes takeable, never after. `record/2` takes a
  duration from now, for a test putting an opening in a given state.

  ## The generation

  `generation/1` is the held row's.

    * `{:ok, n}` — this opening holds `n`.
    * `:none` — no claimant runs in this deployment, so there is no
      generation to stamp and nothing to fence.
    * `{:error, :unavailable}` — a claimant runs here but this opening
      holds no generation: before its take is won, or after it lost the
      row. Never `:none`: the generation is not known, so nothing may be
      issued or checked under one.

  ## Who writes it

  The claimant, and a maintenance command that holds the file while no
  opening does (`Arca.Instance.Offline`, through `take_row/3`,
  `renew_row/2` and `release_row/1`, which record nothing here). This
  module keeps no timer and no process: `take/4`, `renew/2` and
  `release/1` are called from the claimant's own process and leave the
  cached standing behind them.
  `verify_held/1` writes nothing: it is how a security transaction or a
  fenced publication (`Arca.FencedPublication`) proves, inside its locking
  transaction, that the slot it runs for is still the holder's. Every
  locking transaction holds the database's one write lock from its start
  (`Arca.Repo.locking_transaction/2`), so a take, a renewal, a release and
  every holder-only write run one after another: a holder-only write that
  starts after a take or a release has committed finds its slot taken or
  released.

  ## Its own connection

  Audit traffic must not consume the capacity a renewal needs
  (`ARCHITECTURE.md` §6.4), so each of the three writes is one
  `Arca.Repo.locking_transaction/2` on a pool of one connection of its
  own (`pool_spec/2`), started beside the main pool and selected for the
  call alone: a full ordinary pool never delays it. The transaction also
  asks for the control plane's turn (`Arca.WriteTurn`), which is issued
  ahead of every queued audit writer. Where the pool is configured and not
  running, the write fails; it never falls back to the ordinary pool. The
  reads (`live_member?/2`, `slot/1`) write nothing and stay
  on the ordinary pool, and `verify_held/1` runs in its caller's
  transaction.

  ## The release on the row

  Every take and renewal stamps the release of the holder
  (`Prima.Version.current/0`) on the row, so the row names one:
  `cyfr update` reads it to name a live server it refuses.

  What a write won is published only once its transaction has committed:
  a rollback, a raised commit or a store that cannot answer publishes
  nothing, and the standing recorded before runs out on its own. A loss
  a renewal discovers is recorded as the statement answers it, before
  the function returns.
  """

  import Ecto.Query, only: [from: 2]

  require Logger
  require Prima.TestSeam

  alias Arca.Schemas.Lease

  # The positions of the opening's row (`{id, activation, standing,
  # generation, slot, declared}`) in its table (`Arca.Instance`).
  @standing 3
  @generation 4
  @slot 5
  @declared 6

  # The child id of the control plane's own pool beside the main one.
  @pool :control_plane_pool

  # How much of a won lease an opening gives up before it believes it holds
  # one, covering the rate difference between its monotonic clock and the
  # database's wall clock over a single lease.
  @margin_ms 1_000

  # A take that loses its compare-and-set re-reads the row; past this many
  # rounds whoever keeps winning holds it.
  @rounds 3

  # The key a take names to `Arca.Repo.transaction_lock/1`; its
  # transaction's write lock keeps two takes apart.
  @owner_lock :erlang.phash2("arca:one_server")

  # The one row's key.
  @row 1

  @typedoc """
  What this opening holds: the row for a further `ms` milliseconds on the
  local monotonic clock, nothing after a loss, or nothing recorded yet.
  """
  @type standing :: {:held, non_neg_integer()} | :lost | :unclaimed

  @typedoc """
  The slot this opening won: the BEAM it runs in, its activation, the
  generation it stamps outward, the fence its next write names and the
  release it runs.
  """
  @type slot :: %{
          node: String.t(),
          owner: String.t(),
          generation: pos_integer(),
          fence: pos_integer(),
          lease_until: DateTime.t(),
          release: String.t()
        }

  @doc """
  Whether `instance`'s opening holds the row right now. No query, no
  process, no wall clock. An opening that is not open here holds nothing.
  """
  @spec held?(Prima.Instance.t()) :: boolean()
  def held?(%Prima.Instance{} = instance) do
    case cached(instance, @standing) do
      {:ok, {:held, deadline}} -> System.monotonic_time(:millisecond) < deadline
      {:ok, :lost} -> false
      # With a claimant, an opening that has recorded nothing holds
      # nothing: the fail-closed direction, and the state of every opening
      # between its start and its first take. Without one every open
      # opening holds.
      {:ok, :unclaimed} -> not claimed?()
      :none -> false
    end
  end

  @doc """
  The activation that acts now: that of the open `Arca.Instance`
  (`Arca.Instance.open?/1`) while it holds the row (the cached slot is
  its own and `held?/1` is true) and its owner has declared it open
  (`declare_open/1`); `:none` otherwise, before any opening and after it
  has stopped. Where no claimant runs (`claimed?/0` is false) it is the
  open instance's activation while `held?/1` is true, so a standing
  recorded as lost or run out (`record/2`) leaves no owner there either. A table
  read, like `held?/1`: claimants read it at each claim, never once at
  their start, since they live across openings; a write still verifies
  its slot inside its own transaction.
  """
  @spec owner(Prima.Instance.t()) :: {:ok, Prima.Instance.activation()} | :none
  def owner(%Prima.Instance{} = instance) do
    with {:ok, activation} <- open_activation(instance),
         true <-
           (not claimed?() and held?(instance)) or
             (holds?(instance, activation) and declared?(instance, activation)) do
      {:ok, activation}
    else
      _no_owner -> :none
    end
  end

  @doc "Whether `activation` is the one `owner/1` answers for `instance` now."
  @spec owner?(Prima.Instance.t(), Prima.Instance.activation()) :: boolean()
  def owner?(%Prima.Instance{} = instance, activation), do: owner(instance) == {:ok, activation}

  @doc """
  Inside a caller's transaction: the claimant a write may name, judged
  against the slot it verifies there. A write that records who holds its
  work (an occurrence's `claimed_by`, an attempt held here, a turn's
  `runner_id`, a budget charge's `runner_id`) asks this in the same
  transaction, so the claimant it writes is the owner of the slot that
  transaction verified, never one read before it.

    * `{:ok, owner}` — the slot this opening holds (`member_slot/1`)
      stands on the database (`verify_held/1`), its owner acts now: the
      opening was declared open (`owner?/2`), and `claimant` is that owner
      or `nil`, which takes it. An opening that holds the lease and is not
      yet declared writes no claim: its own steps write under
      `member_slot/1`, and recovery runs after the declaration.
    * `{:ok, claimant}` — no claimant runs here (`member_slot/1` is
      `{:ok, :none}`): the caller's claimant stands, and `nil` takes the
      open activation (`owner/1`).
    * `:lost` — no slot, a slot taken or run out, a claimant that is not
      its owner, or, with nothing to take `nil` from, no owner. The caller
      answers its own lost-slot refusal and writes nothing.

  Raises outside a transaction, as `verify_held/1` does.
  """
  @spec verify_claimant(Prima.Instance.t(), Prima.Instance.activation() | nil) ::
          {:ok, Prima.Instance.activation()} | :lost
  def verify_claimant(%Prima.Instance{} = instance, claimant)
      when is_nil(claimant) or (is_binary(claimant) and claimant != "") do
    unless Arca.Repo.in_transaction?() do
      raise ArgumentError, "Arca.ControlPlane.verify_claimant/2 runs inside a transaction"
    end

    case member_slot(instance) do
      {:ok, %{owner: owner} = slot} ->
        if claimant in [nil, owner] and owner?(instance, owner) and verify_held(slot) == :ok,
          do: {:ok, owner},
          else: :lost

      {:ok, :none} when is_binary(claimant) ->
        {:ok, claimant}

      {:ok, :none} ->
        with :none <- owner(instance), do: :lost

      {:error, :not_owner} ->
        :lost
    end
  end

  @doc """
  Whether a claim may be written at all: `:ok` while an opening runs
  (`Arca.Instance.open?/1`), and `{:error, :not_owner}` between
  openings, when there is no file and no repo to write to. Every claim
  writer asks it before it asks for a transaction, so between openings it
  answers this refusal and raises nothing; inside the transaction
  `verify_claimant/2` judges the claimant.
  """
  @spec claimable(Prima.Instance.t()) :: :ok | {:error, :not_owner}
  def claimable(%Prima.Instance{} = instance),
    do: if(open_activation(instance) == :none, do: {:error, :not_owner}, else: :ok)

  @doc """
  `verify_claimant/2` as a step of the caller's transaction: the claimant
  to write, or the transaction rolled back with `:not_owner`.
  """
  @spec claimant!(Prima.Instance.t(), Prima.Instance.activation() | nil) ::
          Prima.Instance.activation()
  # arca:db-raise-ok a step inside the caller's transaction; a refusal rolls it back.
  def claimant!(%Prima.Instance{} = instance, claimant) do
    Arca.Repo.Errors.bound!(instance)

    case verify_claimant(instance, claimant) do
      {:ok, owner} -> owner
      :lost -> Arca.Repo.rollback(:not_owner)
    end
  end

  @doc """
  Declare the opening of `activation` open: its owner calls it once, when
  every check of the opening has passed, just before it opens its gate.
  From then `owner/1` answers `activation` for as long as it holds the
  row. `:lost` when `activation` is not the open instance's or, where a
  claimant runs, no longer holds the row; nothing is recorded then. The
  declaration is cleared with the rest of the cached standing: on a loss,
  a release, and when the next `Arca.Instance` starts.
  """
  @spec declare_open(Prima.Instance.t()) :: :ok | :lost
  def declare_open(%Prima.Instance{activation: activation} = instance) do
    if open_activation(instance) == {:ok, activation} and
         (not claimed?() or holds?(instance, activation)) do
      cache(instance, [{@declared, activation}])
    else
      :lost
    end
  end

  # The activation of `instance` while its opening is open in Arca
  # (`Arca.Instance.open?/1`), and `:none` otherwise.
  defp open_activation(%Prima.Instance{activation: activation} = instance) do
    if Arca.Instance.open?(instance), do: {:ok, activation}, else: :none
  end

  defp holds?(instance, activation),
    do: held?(instance) and match?({:ok, %{owner: ^activation}}, held(instance))

  defp declared?(instance, activation), do: cached(instance, @declared) == {:ok, activation}

  @doc """
  The generation `instance`'s opening holds. See the module doc. An
  opening that is not open here holds none: `{:error, :unavailable}`.
  """
  @spec generation(Prima.Instance.t()) :: {:ok, pos_integer()} | :none | {:error, :unavailable}
  def generation(%Prima.Instance{} = instance) do
    case cached(instance, @generation) do
      {:ok, generation} when is_integer(generation) -> {:ok, generation}
      {:ok, :none} -> :none
      {:ok, nil} -> if claimed?(), do: {:error, :unavailable}, else: :none
      :none -> {:error, :unavailable}
    end
  end

  @doc """
  The slot `instance`'s opening last won, as it was written. `:none`
  before a take, after a release or a loss, and for an opening that is
  not open here. A table read, like `held?/1`.
  """
  @spec held(Prima.Instance.t()) :: {:ok, slot()} | :none
  def held(%Prima.Instance{} = instance) do
    case cached(instance, @slot) do
      {:ok, %{} = slot} -> {:ok, slot}
      _none -> :none
    end
  end

  @doc """
  The slot a host-owned write of this opening names
  (`Arca.FencedPublication`, `Arca.ProvisioningClaims.claim/5`), from the
  cached standing alone — a table read, like `held?/1`. What it answers is
  the writer's claim and never the guarantee: the write's own transaction
  verifies it live (`verify_held/1`). It does not wait for the
  declaration (`declare_open/1`): the opening's own steps write through it
  before their checks have all passed.

    * `{:ok, slot}` — the slot this opening won and still believes it
      holds, while its owner is the open instance's activation.
    * `{:ok, :none}` — no claimant runs in this deployment (`claimed?/0`
      is false) and no slot was recorded, so there is nothing to fence.
    * `{:error, :not_owner}` — a claimant runs here and this opening
      holds no slot: before its first take, after a loss or a release, or past
      its own countdown; or the slot cached is not the open instance's.
  """
  @spec member_slot(Prima.Instance.t()) :: {:ok, slot()} | {:ok, :none} | {:error, :not_owner}
  def member_slot(%Prima.Instance{} = instance) do
    case {held?(instance), held(instance)} do
      {true, {:ok, %{owner: owner} = slot}} ->
        if open_activation(instance) == {:ok, owner}, do: {:ok, slot}, else: not_owner()

      {true, :none} ->
        if generation(instance) == :none and not claimed?(),
          do: {:ok, :none},
          else: not_owner()

      {false, _held} ->
        not_owner()
    end
  end

  defp not_owner, do: {:error, :not_owner}

  @doc """
  Whether a claimant runs in this deployment: always in a release. Only a
  test build reads `:control_plane_claim_enabled` (`Prima.TestSeam`), and
  only an explicit `false` there turns the claimant off. Without a
  claimant no opening holds the row, so a host-owned write has none to be
  fenced by (`member_slot/1`).
  """
  @spec claimed?() :: boolean()
  def claimed?,
    do:
      Prima.TestSeam.value(true, fn ->
        Application.get_env(:arca, :control_plane_claim_enabled, true) != false
      end)

  @doc "The slice of a won lease an opening does not count as its own."
  @spec margin_ms() :: pos_integer()
  def margin_ms, do: @margin_ms

  # ---- its own connection ----------------------------------------------------

  @doc """
  Whether the control plane writes on a pool of its own: always in a
  release. Only a test build reads `:control_plane_pool`
  (`Prima.TestSeam`), which the test configuration turns off, since under
  the SQL sandbox a second connection would neither see nor roll back a
  test's rows.
  """
  @spec own_pool?() :: boolean()
  def own_pool?,
    do:
      Prima.TestSeam.value(true, fn ->
        Application.get_env(:arca, :control_plane_pool, true) != false
      end)

  @doc """
  The child that is `instance`'s control plane's pool: `Arca.Repo` again,
  one connection, under no name, registered as that opening's
  `:control_plane` pool (`Arca.Instance.pool/2`), with the repo's
  configuration and `overrides` over it (a test starting one outside the
  sandbox names the plain pool).
  """
  @spec pool_spec(Prima.Instance.t(), keyword()) :: Supervisor.child_spec()
  def pool_spec(%Prima.Instance{} = instance, overrides \\ []) do
    opts =
      [pool_size: 1]
      |> Keyword.merge(overrides)
      |> Keyword.merge(name: nil, instance: instance, role: :control_plane)

    Supervisor.child_spec({Arca.Repo, opts}, id: @pool)
  end

  @doc """
  The children `Arca.Instance` starts for the control plane: its pool, when
  it has one, opened with `overrides` (the opening's file).
  """
  @spec children(Prima.Instance.t(), keyword()) :: [Supervisor.child_spec()]
  def children(%Prima.Instance{} = instance, overrides \\ []),
    do: if(own_pool?(), do: [pool_spec(instance, overrides)], else: [])

  # ---- the writes ------------------------------------------------------------

  @doc """
  Take the row for `instance`'s opening, its activation the owner (`owner/1`), for
  `lease_ms` of database time, and record what was won. `node` names the
  BEAM the opening runs in, stamped on the row; it decides nothing.

    * A row nobody has ever held is inserted at generation 1, fence 1.
    * A row this same activation already holds is renewed in place: its
      fence rises and its generation does NOT, because an opening is not
      its own successor and must not fence out work it is still running.
    * A row whose lease has run out is taken over: owner replaced,
      generation and fence both raised by one, so the predecessor's
      outward artifacts are refused by the holders that compare them and
      its own renewal writes nothing.
    * A row another activation holds live answers `{:busy, row}` and
      writes nothing.

  The release is `Prima.Version.current/0`; `opts[:release]` names
  another only for a test standing in for an opening of another release.
  Every write stamps it on the row, and the slot won carries it, so the
  opening's renewals stamp the same one. The take-over names the fence it
  read, so a take racing this one loses its compare-and-set rather than
  both replacing the row.

  The row is judged on the clock read once the transaction holds the
  write lock, so a holder-only write that starts after the take has
  committed finds its slot gone.
  """
  @spec take(Prima.Instance.t(), String.t(), pos_integer(), keyword()) ::
          {:ok, slot()}
          | {:busy, map()}
          | {:error, :database_error}
  def take(%Prima.Instance{activation: owner} = instance, node, lease_ms, opts \\ [])
      when is_binary(node) and node != "" and is_integer(lease_ms) and lease_ms > 0 and
             is_list(opts) do
    release = Keyword.get_lazy(opts, :release, &Prima.Version.current/0)

    # Read before the connection, the turn and the lock are waited for, so
    # every wait shortens the countdown and none lengthens it.
    started = System.monotonic_time(:millisecond)

    take = fn -> admit_and_take({node, owner, release}, lease_ms) end

    case write("Arca.ControlPlane.take", take, {:own, instance}) do
      {:ok, {:ok, row}} -> {:ok, won(instance, row, lease_ms, started)}
      {:ok, {:busy, _row} = busy} -> busy
      _unwritten -> {:error, :database_error}
    end
    |> Arca.Data.project()
  end

  @doc """
  Push the row this opening holds `lease_ms` further out, and record the
  time won.

  The statement names the owner and the fence this opening last wrote,
  and a lease that still stands on the database's clock, so it is itself a
  compare-and-set. Zero rows is `:lost`: a successor took the row, or this
  opening's own lease ran out. Either ends this opening: the loss is
  recorded BEFORE this function returns, so nothing is admitted between
  the discovery and the next gate, and nothing renews the row under this
  activation again. The next opening is another activation, which takes
  the row over once its lease has run out.

  It waits, as every write does, for the database's one write lock: a
  holder-only write that has verified its slot (`verify_held/1`) holds
  that lock until it commits or rolls back, and the renewal waits for it
  as a take-over and a release do.

  `{:error, :database_error}` records nothing: an opening that cannot
  reach the row does not know it lost it, and its countdown runs out on
  its own. So does a renewal that could not take the lock within its
  deadline, and one whose transaction did not commit.
  """
  @spec renew(Prima.Instance.t(), pos_integer()) ::
          {:ok, slot()}
          | :lost
          | :unclaimed
          | {:error, :database_error}
  def renew(%Prima.Instance{} = instance, lease_ms) when is_integer(lease_ms) and lease_ms > 0 do
    case held(instance) do
      :none ->
        :unclaimed

      {:ok, slot} ->
        started = System.monotonic_time(:millisecond)

        renewal = fn -> renewal(instance, slot, lease_ms) end

        case write("Arca.ControlPlane.renew", renewal, {:own, instance}) do
          {:ok, {:renewed, renewed}} -> {:ok, won(instance, renewed, lease_ms, started)}
          {:ok, :lost} -> :lost
          _unwritten -> {:error, :database_error}
        end
    end
  end

  # The loss is recorded inside the transaction: the row is no longer this
  # opening's whether or not the transaction commits.
  defp renewal(instance, slot, lease_ms) do
    case push_out(slot, lease_ms) do
      :lost ->
        lost(instance)
        :lost

      renewed ->
        renewed
    end
  end

  # The clock is read inside the transaction's write lock, so the lease
  # compared below is judged at an instant no take can come after. The row
  # is renewed while it still reads this holder at the fence it last
  # wrote under a lease that stands; a row that no longer does is lost.
  defp push_out(slot, lease_ms) do
    now = Arca.ServerMetaStorage.now!()
    lease_until = lease_end(now, lease_ms)

    from(l in mine(slot), where: l.lease_until > ^now)
    |> Arca.Repo.update_all(
      set: [
        lease_until: lease_until,
        fence: slot.fence + 1,
        release: slot.release,
        updated_at: now
      ]
    )
    |> case do
      {1, _} ->
        # What the statement set, not what a later read would see: the
        # renewal keeps this opening's own generation, and a successor's
        # must never be mistaken for it.
        {:renewed, %{slot | fence: slot.fence + 1, lease_until: lease_until}}

      {0, _} ->
        :lost
    end
  end

  @doc """
  Give this opening's row up: the row is left with its lease already run
  out, so the next opening takes it at once and the generation still
  rises on that take. The row is never deleted, and its owner and
  generation are kept.

  `:taken` when the row is no longer this opening's at this fence, and
  then nothing is written. Either way this opening holds nothing
  afterwards. A holder-only write that starts after the release has
  committed finds the lease run out.
  """
  @spec release(Prima.Instance.t()) :: :ok | :taken | :unclaimed | {:error, :database_error}
  def release(%Prima.Instance{} = instance) do
    case held(instance) do
      :none ->
        :unclaimed

      {:ok, slot} ->
        result = write("Arca.ControlPlane.release", fn -> give_up(slot) end, {:own, instance})
        lost(instance)

        case result do
          {:ok, answer} when answer in [:ok, :taken] -> answer
          _unwritten -> {:error, :database_error}
        end
    end
  end

  # The row left with its lease already run out, while it is still this
  # opening's at the fence it last wrote.
  defp give_up(slot) do
    now = Arca.ServerMetaStorage.now!()

    slot
    |> mine()
    |> Arca.Repo.update_all(set: [lease_until: now, fence: slot.fence + 1, updated_at: now])
    |> case do
      {1, _} -> :ok
      {0, _} -> :taken
    end
  end

  # ---- a holder outside this BEAM's opening ------------------------------------

  @doc """
  `take/4` for a holder that is not this BEAM's opening, a maintenance
  command's (`Arca.Instance.Offline`): the same transition of the row, on
  the repo the caller has bound, recording nothing in this BEAM's cached
  standing, generation or slot, and asking no write turn (the turns order
  an opening's writers, and none runs on the file). Answers the slot won,
  which the holder hands to `renew_row/2` and `release_row/1`.
  """
  @spec take_row(String.t(), String.t(), pos_integer()) ::
          {:ok, slot()} | {:busy, map()} | {:error, :database_error}
  def take_row(node, owner, lease_ms)
      when is_binary(node) and node != "" and is_binary(owner) and owner != "" and
             is_integer(lease_ms) and lease_ms > 0 do
    take = fn -> admit_and_take({node, owner, Prima.Version.current()}, lease_ms) end

    case write("Arca.ControlPlane.take_row", take, :bound) do
      {:ok, {:ok, row}} -> {:ok, slot_of(row)}
      {:ok, {:busy, _row} = busy} -> busy
      _unwritten -> {:error, :database_error}
    end
    |> Arca.Data.project()
  end

  @doc """
  `renew/2` of `slot`, a slot `take_row/3` or this function won, on the
  repo the caller has bound, recording nothing: the renewed slot, `:lost`
  when the row is no longer the holder's, or `{:error, :database_error}`.
  """
  @spec renew_row(slot(), pos_integer()) :: {:ok, slot()} | :lost | {:error, :database_error}
  def renew_row(slot, lease_ms) when is_integer(lease_ms) and lease_ms > 0 do
    case write("Arca.ControlPlane.renew_row", fn -> push_out(slot, lease_ms) end, :bound) do
      {:ok, {:renewed, renewed}} -> {:ok, renewed}
      {:ok, :lost} -> :lost
      _unwritten -> {:error, :database_error}
    end
  end

  @doc """
  `release/1` of `slot` on the repo the caller has bound, recording
  nothing: the row left with its lease run out, or `:taken` when it is no
  longer the holder's at that fence.
  """
  @spec release_row(slot()) :: :ok | :taken | {:error, :database_error}
  def release_row(slot) do
    case write("Arca.ControlPlane.release_row", fn -> give_up(slot) end, :bound) do
      {:ok, answer} when answer in [:ok, :taken] -> answer
      _unwritten -> {:error, :database_error}
    end
  end

  @doc """
  Inside a caller's `Arca.Repo.locking_transaction/2`: whether `slot` —
  node, owner and generation as `take/4` won them — still names the row,
  under a lease that stands on the database's clock.

  The locking transaction's write lock serializes every writer of the
  row, the renewal included, until the caller commits. Nothing is
  written, so the fence the claimant's renewal names does not move.

  The lease is compared with the database's clock read once the
  transaction holds the lock, so a wait behind a release or a take-over
  cannot pass on an instant taken before it, and a lease that ran out
  with no successor refuses exactly as a take-over does. Never touches the
  cached standing: `renew/2` writes that, and it is not called here.

  `:none` is the slot `member_slot/1` answers where no claimant runs: it
  is `:ok` while `claimed?/0` is false, with nothing read, and `:lost`
  wherever a claimant runs, so a writer that holds no slot is never taken
  for one with nothing to fence.

  Raises outside a transaction and on a store that cannot answer, so the
  caller's transaction rolls back.
  """
  @spec verify_held(slot() | :none) :: :ok | :lost
  def verify_held(:none) do
    unless Arca.Repo.in_transaction?() do
      raise ArgumentError, "Arca.ControlPlane.verify_held/1 runs inside a locking transaction"
    end

    if claimed?(), do: :lost, else: :ok
  end

  # arca:db-raise-ok a step inside the caller's locking transaction; a raise rolls it back.
  def verify_held(%{node: node, owner: owner, generation: generation})
      when is_binary(node) and is_binary(owner) and is_integer(generation) do
    unless Arca.Repo.in_transaction?() do
      raise ArgumentError, "Arca.ControlPlane.verify_held/1 runs inside a locking transaction"
    end

    held =
      from(l in Lease,
        where: l.id == ^@row,
        where: l.node == ^node and l.owner == ^owner and l.generation == ^generation,
        select: l.lease_until
      )

    case Arca.Repo.one(held) do
      nil ->
        :lost

      lease_until ->
        if DateTime.compare(lease_until, Arca.ServerMetaStorage.now!()) == :gt,
          do: :ok,
          else: :lost
    end
  end

  @doc """
  The opening's slot as a step of the caller's locking transaction: the
  slot this opening believes it holds now (`member_slot/1`), verified on
  the database (`verify_held/1`; a take-over waits for the transaction's
  write lock until it ends). An opening that holds none, or whose slot
  was taken or ran out, rolls the transaction back with `:not_owner`;
  where no claimant runs it passes. Called after the last lock its
  transaction takes, it judges the slot the write commits under.
  """
  @spec verify_member!(Prima.Instance.t()) :: :ok
  # arca:db-raise-ok a step inside the caller's locking transaction; a refusal rolls it back.
  def verify_member!(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.bound!(instance)

    with {:ok, slot} <- member_slot(instance),
         :ok <- verify_held(slot) do
      :ok
    else
      _not_held -> Arca.Repo.rollback(:not_owner)
    end
  end

  # ---- the roster ------------------------------------------------------------

  @doc """
  The live slots of the file at `database`: the row, when its lease still
  stands on the database's clock, and nothing otherwise. Read before any
  pool opens the file, on a read-only connection of its own (`Arca.Repo.read_unopened/2`), so the
  reader takes no lock, no lease and no journal change, and counts no
  holder of its own. A maintenance command's inspection: `cyfr update`,
  `cyfr backup` and `cyfr restore` refuse to go on while one stands
  (`Arca.Instance.Offline.holders/1`). `{:error, reason}` for a file that
  does not answer.
  """
  @spec roster_unopened(Path.t()) :: {:ok, [Lease.t()]} | {:error, term()}
  def roster_unopened(database) when is_binary(database) do
    Arca.Repo.read_unopened(database, fn conn ->
      sql =
        "SELECT node, owner, generation, fence, lease_until, release FROM leases WHERE id = ?1"

      with {:ok, rows} <- Arca.Repo.select_unopened(conn, sql, [@row]) do
        now = Arca.ServerMetaStorage.now!()
        {:ok, for(row <- rows, lease = unopened(row), live?(lease, now), do: lease)}
      end
    end)
  end

  # A row as SQLite holds it, its times in ISO 8601 as the adapter writes them.
  defp unopened([node, owner, generation, fence, lease_until, release]) do
    {:ok, naive} = NaiveDateTime.from_iso8601(lease_until)

    %Lease{
      id: @row,
      node: node,
      owner: owner,
      generation: generation,
      fence: fence,
      lease_until: DateTime.from_naive!(naive, "Etc/UTC"),
      release: release
    }
  end

  @doc """
  Whether `owner`, an activation, holds the row now: the one question
  behind every "is the claimant still alive?" — a turn's holder, an
  occurrence's claimant, an attempt's runner, a job claim's owner.

  An activation is never reused, so a claim left by an ended opening is
  not live even while a later opening of the same CYFR holds the row:
  that opening is gone.

  A store that cannot answer reads as not live, which refuses a takeover
  rather than admitting one.
  """
  @spec live_member?(Prima.Instance.t(), String.t()) :: boolean()
  def live_member?(%Prima.Instance{} = instance, owner) when is_binary(owner) and owner != "" do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.Errors.with_db_rescue("Arca.ControlPlane.live_member?", false, fn ->
        Arca.Repo.exists?(live_owner_query(owner, Arca.ServerMetaStorage.now!()))
      end)
    end)
    |> case do
      {:error, :instance_closed} -> false
      live -> live
    end
  end

  def live_member?(%Prima.Instance{}, _owner), do: false

  @doc """
  The activations holding the row at `now`, as a query a claimant's own
  statement takes as a subquery, so every row it judges is judged against
  one instant of database time: at most one, the row's owner while its
  lease stands.
  """
  @spec live_owners(DateTime.t()) :: Ecto.Query.t()
  def live_owners(%DateTime{} = now),
    do: from(l in Lease, where: l.id == ^@row and l.lease_until > ^now, select: l.owner)

  defp live_owner_query(owner, now),
    do: from(l in Lease, where: l.id == ^@row and l.owner == ^owner and l.lease_until > ^now)

  @doc "The row as it reads now, for diagnostics and tests."
  @spec slot(Prima.Instance.t()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  def slot(%Prima.Instance{} = instance) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.Errors.with_db_rescue("Arca.ControlPlane.slot", fn ->
        case read() do
          nil -> {:error, :not_found}
          row -> {:ok, row}
        end
      end)
      |> Arca.Data.project()
    end)
  end

  # ---- the cache -------------------------------------------------------------

  @doc """
  Record what this opening holds. The claimant's writes call it; a test
  that needs an opening in a given state calls it too.

  `{:held, ms}` is a DURATION, counted down from now on the local
  monotonic clock — see the module doc for why it is not a deadline.
  """
  @spec record(Prima.Instance.t(), standing()) :: :ok
  def record(%Prima.Instance{} = instance, {:held, ms}) when is_integer(ms) and ms >= 0,
    do: cache(instance, [{@standing, {:held, System.monotonic_time(:millisecond) + ms}}])

  def record(%Prima.Instance{} = instance, standing) when standing in [:lost, :unclaimed],
    do: cache(instance, [{@standing, standing}])

  @doc """
  Record the generation this opening won, or `:none` where no claimant
  runs. `forget_generation/1` for an opening that holds none: its
  generation is unknown, which is not the same as there being none.
  """
  @spec record_generation(Prima.Instance.t(), pos_integer() | :none) :: :ok
  def record_generation(%Prima.Instance{} = instance, :none),
    do: cache(instance, [{@generation, :none}])

  def record_generation(%Prima.Instance{} = instance, generation)
      when is_integer(generation) and generation > 0,
      do: cache(instance, [{@generation, generation}])

  @doc "Unrecord the generation: this opening holds none and none is known."
  @spec forget_generation(Prima.Instance.t()) :: :ok
  def forget_generation(%Prima.Instance{} = instance), do: cache(instance, [{@generation, nil}])

  @doc """
  Record the slot this opening holds, so `renew/2` and `release/1` know
  which row to write against. `take/4` calls it with what it won; a test
  putting an opening back in a state it held calls it too.
  """
  @spec record_slot(Prima.Instance.t(), slot()) :: :ok
  def record_slot(
        %Prima.Instance{} = instance,
        %{node: node, owner: owner, generation: generation, fence: fence, release: release} =
          slot
      )
      when is_binary(node) and is_binary(owner) and is_integer(generation) and is_integer(fence) and
             is_binary(release),
      do: cache(instance, [{@slot, slot}])

  @doc "Unrecord the slot: this opening holds none, so its next act is a take."
  @spec forget(Prima.Instance.t()) :: :ok
  def forget(%Prima.Instance{} = instance), do: cache(instance, [{@slot, nil}])

  @doc """
  Clear everything cached for `instance`'s opening: the standing, the
  generation, the slot and the declaration. `Arca.Instance` calls it
  before any of its children starts, and a test that put the opening in a
  state calls it to put it back.
  """
  @spec reset(Prima.Instance.t()) :: :ok
  def reset(%Prima.Instance{id: id, activation: activation} = instance) do
    case Arca.Instance.standing_table(instance) do
      {:ok, table} ->
        true = :ets.insert(table, {id, activation, :unclaimed, nil, nil, nil})
        :ok

      :none ->
        :ok
    end
  end

  @typedoc """
  Everything `instance`'s opening has cached here, whole (`cached_state/1`):
  for a test that puts the opening in a state and back.
  """
  @opaque cached_state :: tuple() | :none

  @doc """
  What `instance`'s opening has cached, whole: its standing, generation,
  slot and declaration, as one term `restore_cached_state/2` puts back.
  For a test that puts the opening in a state of its own and must leave it
  as it found it. An opening that is not open here has nothing cached.
  """
  @spec cached_state(Prima.Instance.t()) :: cached_state()
  def cached_state(%Prima.Instance{id: id, activation: activation} = instance) do
    with {:ok, table} <- Arca.Instance.standing_table(instance),
         [row] when elem(row, 1) == activation <- :ets.lookup(table, id) do
      row
    else
      _closed -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc """
  Put back what `cached_state/1` answered for the same opening: its
  standing, generation, slot and declaration, all at once. Nothing for an
  opening that is no longer open here, or a state another opening's.
  """
  @spec restore_cached_state(Prima.Instance.t(), cached_state()) :: :ok
  def restore_cached_state(%Prima.Instance{id: id, activation: activation} = instance, state) do
    with {^id, ^activation, _standing, _generation, _slot, _declared} <- state,
         {:ok, table} <- Arca.Instance.standing_table(instance) do
      true = :ets.insert(table, state)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # One position of `instance`'s row, while its opening is open here.
  defp cached(%Prima.Instance{id: id, activation: activation} = instance, position) do
    with {:ok, table} <- Arca.Instance.standing_table(instance),
         [row] when elem(row, 1) == activation <- :ets.lookup(table, id) do
      {:ok, elem(row, position - 1)}
    else
      _closed -> :none
    end
  rescue
    # The table went with its opening between the lookup and the read.
    ArgumentError -> :none
  end

  # Positions of `instance`'s row written together; nothing for an opening
  # that is not open here.
  defp cache(%Prima.Instance{id: id} = instance, updates) do
    with {:ok, table} <- Arca.Instance.standing_table(instance) do
      _ = :ets.update_element(table, id, updates)
    end

    :ok
  rescue
    # The table went with its opening between the lookup and the write.
    ArgumentError -> :ok
  end

  # ---- internal --------------------------------------------------------------

  # One of the three writes: a locking transaction on the control plane's
  # own connection, which asks for the control plane's turn.
  # `{:ok, answer}` once it has committed, and `{:error, :database_error}`
  # for everything else: a store that could not answer, a lock not taken in
  # time, a commit that raised, a transaction rolled back, or an own pool
  # that is not running or stopped under the call.
  # `:bound` is a holder outside this BEAM's opening, on its caller's repo:
  # one locking transaction, with no turn.
  defp write(tag, fun, connection) do
    Arca.Repo.Errors.with_db_rescue(tag, fn ->
      case connection do
        {:own, instance} ->
          on_own_connection(tag, instance, fn ->
            Arca.Repo.locking_transaction(fun, write_turn: :control_plane)
          end)

        :bound ->
          Arca.Repo.locking_transaction(fun)
      end
    end)
    |> case do
      {:ok, _answer} = committed ->
        committed

      {:error, :database_error} = error ->
        error

      unwritten ->
        Logger.error("[#{tag}] the write did not commit: #{Prima.LoggerContext.shape(unwritten)}")
        {:error, :database_error}
    end
  end

  # The opening's pool of the control plane is bound for this call alone
  # (`Arca.Instance.bind/3`) and the caller's binding put back, whatever
  # the call did; where the control plane has no pool of its own, that
  # role is the main pool. Where the pool should run and does not — not
  # started, or stopped between its lookup and the call — the write
  # fails; it never falls back to the ordinary pool.
  defp on_own_connection(tag, instance, fun) do
    case Arca.Instance.bind(instance, :control_plane, fun) do
      {:error, :instance_closed} -> pool_down(tag)
      answer -> answer
    end
  rescue
    # What the repo's lookup raises for a pool that is no longer a started
    # repo. Raised with the pool running, it is not the pool's.
    e in [RuntimeError, ArgumentError] ->
      if pool_running?(instance), do: reraise(e, __STACKTRACE__), else: pool_down(tag)
  catch
    # The pool went while the checkout waited on it.
    :exit, {_reason, {DBConnection.Holder, :checkout, _args}} -> pool_down(tag)
  end

  defp pool_running?(instance),
    do: match?({:ok, _pool}, Arca.Instance.pool(instance, :control_plane))

  defp pool_down(tag) do
    Logger.error("[#{tag}] the control plane's own pool is not running")
    {:error, :database_error}
  end

  # Everything a won lease leaves behind, in one place so the row and the
  # cache cannot drift: the slot the next write names, the generation
  # stamped outward, and the deadline counted from the instant BEFORE the
  # write went out, with no second reading of the clock. Called once the
  # write has committed, never inside it.
  defp won(instance, row, lease_ms, started) do
    slot = slot_of(row)
    deadline = started + max(lease_ms - @margin_ms, 0)
    record_slot(instance, slot)
    record_generation(instance, row.generation)
    before_standing()
    :ok = cache(instance, [{@standing, {:held, deadline}}])
    slot
  end

  defp slot_of(row) do
    %{
      node: row.node,
      owner: row.owner,
      generation: row.generation,
      fence: row.fence,
      lease_until: row.lease_until,
      release: row.release
    }
  end

  # A test's pause between the write and the standing it leaves
  # (`:control_plane_before_standing`, a function of no arguments), read
  # only in a build compiled with the test permission (`Prima.TestSeam`).
  defp before_standing do
    pause =
      Prima.TestSeam.value(nil, fn ->
        Application.get_env(:arca, :control_plane_before_standing)
      end)

    if is_function(pause, 0), do: pause.()
    :ok
  end

  defp lost(instance),
    do: cache(instance, [{@standing, :lost}, {@generation, nil}, {@slot, nil}, {@declared, nil}])

  # The take, in one transaction under its write lock: the clock every
  # round below reads is read once that lock is held.
  defp admit_and_take(holder, lease_ms) do
    :ok = Arca.Repo.transaction_lock(@owner_lock)
    do_take(holder, lease_ms, @rounds)
  end

  defp do_take(_holder, _lease_ms, 0) do
    case read() do
      nil -> {:error, :database_error}
      row -> {:busy, row}
    end
  end

  # What a write that landed is answered with is built from what the
  # statement SET, never re-read. A read after the write could see a
  # successor's row and hand this opening a generation that is not its
  # own — the quietest way there is to believe a fence that fences
  # nothing.
  defp do_take({_node, owner, release} = holder, lease_ms, rounds) do
    row = read()
    now = Arca.ServerMetaStorage.now!()

    case row do
      nil ->
        if insert(holder, lease_ms, now),
          do: {:ok, opened(holder, lease_ms, now)},
          else: do_take(holder, lease_ms, rounds - 1)

      %Lease{} = row ->
        cond do
          live?(row, now) and row.owner == owner ->
            # This activation's own row, still standing: pushed out under
            # the same generation. An opening is not its own successor.
            if push(row, release, lease_ms, now),
              do: {:ok, pushed(row, release, lease_ms, now)},
              else: do_take(holder, lease_ms, rounds - 1)

          live?(row, now) ->
            {:busy, row}

          take_over(row, holder, lease_ms, now) ->
            {:ok, taken(row, holder, lease_ms, now)}

          true ->
            do_take(holder, lease_ms, rounds - 1)
        end
    end
  end

  defp opened({node, owner, release}, lease_ms, now) do
    %Lease{
      id: @row,
      node: node,
      owner: owner,
      generation: 1,
      fence: 1,
      lease_until: lease_end(now, lease_ms),
      taken_at: now,
      release: release
    }
  end

  defp taken(%Lease{} = row, {node, owner, release}, lease_ms, now) do
    %Lease{
      pushed(row, release, lease_ms, now)
      | node: node,
        owner: owner,
        generation: row.generation + 1,
        taken_at: now
    }
  end

  defp pushed(%Lease{} = row, release, lease_ms, now) do
    %Lease{
      row
      | fence: row.fence + 1,
        lease_until: lease_end(now, lease_ms),
        release: release
    }
  end

  # The primary key decides a race between two first takes: the loser
  # inserts nothing and goes round again, where it finds the winner's row.
  defp insert({node, owner, release}, lease_ms, now) do
    row = %{
      id: @row,
      node: node,
      owner: owner,
      generation: 1,
      fence: 1,
      lease_until: lease_end(now, lease_ms),
      taken_at: now,
      release: release,
      inserted_at: now,
      updated_at: now
    }

    match?({1, _}, Arca.Repo.insert_all(Lease, [row], on_conflict: :nothing))
  end

  # The row is taken only as it was read — same fence — and only while it
  # is still takeable. Both conditions carry weight: the holder renewing
  # between the read and this write raises the fence, so the take finds a
  # number it did not read and the live claim is kept; and a second taker
  # racing this one loses for the same reason.
  defp take_over(%Lease{} = row, {node, owner, release}, lease_ms, now) do
    query =
      from(l in Lease,
        where: l.id == ^@row and l.fence == ^row.fence,
        where: l.lease_until <= ^now
      )

    match?(
      {1, _},
      Arca.Repo.update_all(query,
        set: [
          node: node,
          owner: owner,
          generation: row.generation + 1,
          fence: row.fence + 1,
          lease_until: lease_end(now, lease_ms),
          taken_at: now,
          release: release,
          updated_at: now
        ]
      )
    )
  end

  defp push(%Lease{} = row, release, lease_ms, now) do
    match?(
      {1, _},
      row
      |> mine()
      |> Arca.Repo.update_all(
        set: [
          lease_until: lease_end(now, lease_ms),
          fence: row.fence + 1,
          release: release,
          updated_at: now
        ]
      )
    )
  end

  # The row while it is still this opening's, at the fence it last wrote.
  defp mine(%{owner: owner, fence: fence}),
    do: from(l in Lease, where: l.id == ^@row and l.owner == ^owner and l.fence == ^fence)

  defp live?(%Lease{lease_until: until}, now), do: DateTime.compare(until, now) == :gt

  defp read, do: Arca.Repo.one(from(l in Lease, where: l.id == ^@row))

  defp lease_end(now, lease_ms), do: DateTime.add(now, lease_ms, :millisecond)
end
