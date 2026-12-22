# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Execution do
  @moduledoc """
  The execution records: admission, completion, the record readers and
  the retention primitives over `Arca.Schemas.Execution`. Every row a
  function here answers is a plain map (`Arca.Data`).
  """

  # An output envelope that says the run answered its error case
  # (`Opus.Record`'s `persisted_output/1`), matched in its stored text.
  @answered_err ~s(%"case":"err"%)

  import Ecto.Query

  alias Arca.Schemas.Execution, as: Row

  # Every function that names a tenant takes the `Prima.Actor` first. The
  # record readers and the lifecycle writes branch on `scope` through
  # `Arca.QueryHelpers.where_tenant_unless_platform/2` — a platform-scope
  # actor reads across athanors and legitimately carries none, so they
  # match the actor and let the backstop raise for an athanor-scope actor
  # with no athanor rather than guarding a resolved one in the head. The
  # sweeps, the retention primitives and admission carry no actor: they
  # take first the CYFR whose file they read (a `Prima.Instance`), and say
  # why where they stand.

  @terminal_statuses Row.terminal_statuses()
  @open_statuses Prima.ExecutionState.open_statuses()
  @fields Row.__schema__(:fields)

  # The outcomes an ended execution's attempt may close with, by the
  # status it ends in: a completion is `ok` and a cancel `cancelled`; a
  # failure is an error, an effect that may have landed (`uncertain`), or
  # a completed run whose result could not be kept (`result_lost`). The
  # first of each is the status's own.
  @end_outcomes %{
    "completed" => ["ok"],
    "failed" => ["error", "uncertain", "result_lost"],
    "cancelled" => ["cancelled"]
  }

  @doc "Every status an execution row can carry."
  @spec statuses() :: [String.t()]
  def statuses, do: Row.statuses()

  @doc "The statuses a finished execution can carry."
  @spec terminal_statuses() :: [String.t()]
  def terminal_statuses, do: @terminal_statuses

  @doc "Every column of an execution row, in the plain map a reader answers."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc """
  The child of `parent_execution_id` admitted under `child_key`, scoped to
  the caller's athanor: `{:ok, row}`, or `:none` when no child carries
  that key.
  """
  @spec child_by_key(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, map()} | :none | {:error, :database_error | :instance_closed}
  def child_by_key(%Prima.Actor{} = actor, parent_execution_id, child_key)
      when is_binary(parent_execution_id) and
             is_binary(child_key) do
    Arca.Repo.Errors.on_file(actor, "Execution.child_by_key", fn ->
      from(e in Row,
        where: e.parent_execution_id == ^parent_execution_id and e.child_key == ^child_key
      )
      |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
      |> Arca.Repo.one()
      |> case do
        nil -> :none
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  # An insert that lost the child-key race answers by name, so the caller
  # reads the winner instead of a changeset; one naming an id another row
  # has answers by name too, having written nothing.
  defp taken({:error, %Ecto.Changeset{errors: errors} = changeset}) do
    cond do
      unique?(errors, :child_key) -> {:error, :duplicate_child_key}
      unique?(errors, :id) -> {:error, :execution_id_taken}
      true -> {:error, changeset}
    end
  end

  defp taken(other), do: other

  defp unique?(errors, field),
    do: match?({_message, [constraint: :unique, constraint_name: _name]}, errors[field])

  @doc """
  Whether `reason` is the refusal of one of `admit/3`'s barriers: an
  expired hold, a superseded step, a parent that ended, an occurrence not
  claimed, a grant whose athanor no longer stands at its generation, an
  admission that named no grant, a server that no longer holds its
  slot when the admission checks it in its own transaction (`:not_owner`),
  a visit's share that no longer admits its visitor
  (`:share_not_admitted`) or whose set cap is reached (`:connection_cap`),
  or an id another row already has (`:execution_id_taken`).
  """
  @spec barrier_refusal?(term()) :: boolean()
  def barrier_refusal?(reason),
    do:
      reason in [
        :hold_expired,
        :step_superseded,
        :parent_ended,
        :occurrence_not_claimed,
        :not_standing,
        :missing_grant,
        :not_owner,
        :share_not_admitted,
        :connection_cap,
        :execution_id_taken
      ]

  @doc """
  Admit an execution on `instance`'s file: the row, its first attempt
  and, for a root, its budget reservation, in one transaction. `attrs` are the start
  changeset's. A root records the `:origin` its caller names
  (`Prima.Origin`, an atom or its wire spelling), and a root naming none
  is refused `{:error, :no_origin}`; a child's row carries its parent's
  origin, read in the admitting transaction, a child naming another is
  refused `{:error, :origin_mismatch}`, and a child of a parent that
  records none `{:error, :no_origin}`, each with nothing written. `opts`:

  - `:attempt` — the attempt id (minted when absent); `:service_id` (the
    worker service the attempt is dispatched to; nil, the default, when the
    control plane holds it), `:boot_id` (who holds it: the worker
    service's boot; held here, the owner of the slot the admitting
    transaction verifies, `Arca.ControlPlane.claimant!/2`, which a
    `:boot_id` named must be, or admission is refused
    `{:error, :not_owner}`), `:claimant` (for an attempt dispatched to a
    worker service, the activation the caller acts for, which must be the
    owner of the slot the admitting transaction verifies, or admission is
    refused `{:error, :not_owner}` with nothing written; absent, that owner
    is taken), `:lease_until` (defaults from `Arca.ExecutionAttempts`).
  - `:reservation` — `%{budget_id, cap}` to mint the root's reservation.
  - `:charge` — `%{reservation_id, id}` of the hold this child was
    charged under; the hold barrier stamps it admitted while it stands and
    is this row's own, held for this execution under the parent attempt
    the parent barrier verified, and admission is refused
    `{:error, :hold_expired}` otherwise.
  - `:step` — `%{id, generation, athanor_id}` of the loop step this child
    belongs to; the step barrier binds the child to it while the step is
    dispatched, on its generation and not cancelled, and admission is
    refused `{:error, :step_superseded}` otherwise.
  - `:parent_attempt` — the attempt of the row's `parent_execution_id` this
    child is admitted under; the parent barrier holds it while it owns its
    running parent, running with no cancel asked of it
    (`Arca.ExecutionAttempts.hold_for_child!/3`), and admission is refused
    `{:error, :parent_ended}` otherwise. A row names a parent and its
    attempt together, or neither: one without the other is refused
    `{:error, :parent_ended}`.
  - `:payloads` — staged payloads (`Arca.ExecutionPayloads.Staged`)
    committed for the attempt in the same transaction; one that cannot
    be kept refuses admission `{:error, {:payload_not_retained, why}}`.
  - `:occurrence_id` — the schedule occurrence this root runs; it moves
    from `claimed` to `started` in the same transaction, only while the
    owner of the slot that transaction verifies (the activation the
    scheduler claims as) is its claimant (`Arca.ScheduleOccurrences.start!/4`).
    Admission is refused `{:error, :occurrence_not_claimed}` when it is not
    claimed, or is claimed by another opening since a recoverer took it
    over, so a stale
    claimant's slow admission starts nothing. A row that names a
    `schedule_id` runs an occurrence, and is refused the same way
    without one.
  - `:share_use` — `%{share_id, user_id, admitted, credential_id}` of a
    visit's root: the share of the root's athanor its visitor `user_id` was
    admitted through, under the audience `admitted`, from the frame whose
    credential row, in the visitor's athanor, has the id `credential_id`.
    Right after the standing check, in the same transaction, the row is
    read (`Arca.FrameCredentials.visiting?/3`) and one use is counted
    (`Arca.ShareUsage.claim!/4`), so a root refused later counts nothing.
    A frame credential no longer live, not the visitor's or naming
    another share, and a share absent, no longer active, whose audience
    moved or no longer holds the visitor, are refused
    `{:error, :share_not_admitted}`, and a share whose set cap is reached
    `{:error, :connection_cap}`, each with nothing written.

  A visit's root names its visitor (`visitor_id`): the person whose use
  of the share (`:share_use`) the admitting transaction verified. It is
  derived here and never named by the caller, whatever the attrs carry,
  and no other row names one.

  A row's tree's root (`root_execution_id`) is derived here and never
  named by the caller, whatever the attrs carry: a row that names no
  parent is its own root, and a child's root is its parent's, as the
  parent's row stands in the admission's transaction.

  The row's read threads (`read_threads/2`) are seeded in the same
  transaction. A root's are the `:read_threads` attr its admission path
  names (thread ids), absent read as none. A child's are its parent's as
  they stand in the transaction, joined by any `:read_threads` its
  admission names, which are joined into its ancestors' in the same
  transaction (`join_threads/3`). An attr that is not a list of strings
  rolls the admission back `{:error, :invalid_read_threads}`.

  The turn a run belongs to (`turn_id`) is written beside them: a root's
  is the one its admission path names (a run a turn starts), and a
  child's is its parent's, copied in the same transaction whatever the
  child's attrs name. A run with a `:step` is bound to that step of its
  turn (`Arca.TurnStorage.bind_child!/4`) in the same transaction.
  - `:grant` and `:verify` (required, `Arca.ExecutionStanding`) — the
    `Prima.ExecutionGrant` the attempt is stamped with and the caller's
    check over it, asked first in the transaction, before any row is
    written or locked. A root's grant is its athanor's standing read at
    admission; a child's must be the stamp its parent's current attempt
    carries, and one that is not is refused `{:error, :not_standing}`.
    The check's refusal is answered as itself; an admission missing
    either is `{:error, :missing_grant}`.

  The server's slot is the last barrier. After the transaction's last
  write (the occurrence's start) and before the `execution.started`
  event is appended, it reads the slot this server believes it holds
  (`Arca.ControlPlane.member_slot/1`) and verifies it on the database
  (`Arca.ControlPlane.verify_held/1`): a server whose slot was taken
  over, even while the transaction waited for the write lock, admits
  nothing and is refused `{:error, :not_owner}`. Where no claimant runs
  the slot is `:none` and the check passes. Between openings, with no
  owner to hold the attempt, admission is refused `{:error, :not_owner}`
  with nothing written.

  Answers `{:ok, %{execution: row, attempt: row}}`, each a plain map; the
  execution's `event_seq` is the number of the `execution.started` event
  the transaction appended, for the caller to publish. A barrier's refusal
  (`barrier_refusal?/1`) writes nothing, and neither does a row whose
  `child_key` another child of the same parent already carries:
  `{:error, :duplicate_child_key}`, for the caller to answer with that
  child (`child_by_key/3`), nor a row whose id another row already has,
  refused `{:error, :execution_id_taken}` as a barrier is. A closed opening holds no slot and is refused
  `{:error, :not_owner}` the same way; one that closes after that check
  is `{:error, :instance_closed}`.
  """
  @spec admit(Prima.Instance.t(), map(), keyword()) ::
          {:ok, %{execution: map(), attempt: map()}} | {:error, term()}
  def admit(%Prima.Instance{} = instance, attrs, opts) when is_map(attrs) and is_list(opts) do
    with :ok <- Arca.ControlPlane.claimable(instance) do
      Arca.Repo.Errors.on_file(instance, "Execution.admit", fn ->
        athanor_id = Map.fetch!(attrs, :athanor_id)

        case Arca.ExecutionStanding.inputs(opts, fn -> nil end) do
          {:ok, %Prima.ExecutionGrant{athanor_id: ^athanor_id} = grant, verify} ->
            admit(instance, attrs, opts, grant, verify)

          {:ok, _other, _verify} ->
            {:error, :not_standing}

          {:error, :missing_grant} = refused ->
            refused
        end
      end)
      |> Arca.Data.project()
    end
  end

  # The slot's owner, and the attempt's holder: the worker service's boot
  # where one is named, else that owner. Rolls back `:not_owner` where
  # this opening holds no slot, or a `:boot_id` held here, or the
  # `:claimant` a dispatched admission acts for, is not its owner.
  # arca:db-raise-ok inside admit's transaction
  defp holder!(instance, opts) do
    case Keyword.get(opts, :service_id) do
      nil ->
        owner = Arca.ControlPlane.claimant!(instance, Keyword.get(opts, :boot_id))
        {owner, owner}

      _service ->
        owner = Arca.ControlPlane.claimant!(instance, Keyword.get(opts, :claimant))
        {owner, Keyword.get(opts, :boot_id) || owner}
    end
  end

  # arca:db-raise-ok its caller rescues around it.
  # arca:unscoped-ok the row's athanor is the one admit/3 matched to its execution grant's.
  defp admit(instance, attrs, opts, grant, verify) do
    athanor_id = Map.fetch!(attrs, :athanor_id)
    # The athanor's actor on `instance`'s file, for the steps inside the
    # admission's transaction.
    actor = Prima.Actor.in_athanor(instance, athanor_id)
    attempt_id = Keyword.get(opts, :attempt) || Arca.ExecutionAttempts.generate_id()
    lease_until = Keyword.get(opts, :lease_until) || Arca.ExecutionAttempts.lease_until(instance)
    started_at = Map.get(attrs, :started_at) || DateTime.utc_now()

    attrs =
      attrs
      |> Map.put(:started_at, started_at)
      |> Map.put(:status, "running")
      |> Map.put(:current_attempt, attempt_id)

    Arca.Repo.locking_transaction(fn ->
      # The athanor's standing first, before any execution or attempt row
      # is written or locked; a child's grant is its parent's stamp.
      Arca.ExecutionStanding.verify!(grant, verify)

      # A visit's frame and its use of its share, read and counted here,
      # after the standing: who may start a visit's run is the frame's
      # credential and the share as this transaction reads them, never an
      # earlier read.
      share_used!(actor, Keyword.get(opts, :share_use))
      attrs = visited(attrs, Keyword.get(opts, :share_use))

      # Who holds the attempt: a worker service's boot, or, held here, the
      # owner of the slot this transaction verifies, which a `:boot_id` the
      # caller names must be. The occurrence starts for that owner too.
      {owner, boot_id} = holder!(instance, opts)

      inherits!(actor, Map.get(attrs, :parent_execution_id), grant)
      attrs = origin!(athanor_id, attrs)
      attrs = seed!(actor, attrs)

      execution =
        attrs |> Row.start_changeset() |> Arca.Repo.insert() |> Arca.Repo.committed()

      attempt =
        Arca.ExecutionAttempts.open!(actor, execution.id,
          attempt: attempt_id,
          service_id: Keyword.get(opts, :service_id),
          boot_id: boot_id,
          lease_until: lease_until,
          started_at: started_at,
          grant: grant
        )

      case Keyword.get(opts, :reservation) do
        %{budget_id: budget_id, cap: cap} ->
          Arca.BudgetReservations.mint!(actor, execution.id, budget_id, cap)

        nil ->
          :ok
      end

      case Keyword.get(opts, :step) do
        %{id: step_id, generation: generation} ->
          if Arca.TurnStorage.bind_child!(actor, step_id, generation, execution.id) != 1,
            do: Arca.Repo.rollback(:step_superseded)

        nil ->
          :ok
      end

      # The barriers a row's own columns call for apply whether or not the
      # caller declared them: a child is held against its parent, and a
      # scheduled root against its occurrence.
      parent_attempt =
        case {execution.parent_execution_id, Keyword.get(opts, :parent_attempt)} do
          {nil, nil} ->
            nil

          {parent_id, parent_attempt} when is_binary(parent_id) and is_binary(parent_attempt) ->
            held = Arca.ExecutionAttempts.hold_for_child!(actor, parent_id, parent_attempt, grant)
            if held != 1, do: Arca.Repo.rollback(:parent_ended)
            parent_attempt

          _one_without_the_other ->
            Arca.Repo.rollback(:parent_ended)
        end

      # The hold barrier after the parent barrier: a charge row comes after
      # every attempt in the lock order (`settle_descendants!/2`). The hold
      # is this row's own: held for this execution, under the parent attempt
      # the barrier above verified.
      case Keyword.get(opts, :charge) do
        %{reservation_id: reservation_id, id: id} ->
          if is_nil(parent_attempt) or
               Arca.BudgetReservations.admit_hold!(
                 actor,
                 reservation_id,
                 id,
                 %{holder_execution_id: execution.id, attempt: parent_attempt}
               ) != 1,
             do: Arca.Repo.rollback(:hold_expired)

        nil ->
          :ok
      end

      commit_payloads!(Keyword.get(opts, :payloads, []), attempt_id)

      case {execution.schedule_id, Keyword.get(opts, :occurrence_id)} do
        {nil, nil} ->
          :ok

        {_schedule, occurrence_id} when is_binary(occurrence_id) ->
          if Arca.ScheduleOccurrences.start!(actor, occurrence_id, owner, execution.id) != 1,
            do: Arca.Repo.rollback(:occurrence_not_claimed)

        {_schedule, nil} ->
          Arca.Repo.rollback(:occurrence_not_claimed)
      end

      # The server's slot, checked on the database after the last write
      # this transaction makes before its event: the cached standing
      # its caller passed is never the authority, and a takeover that
      # committed while this transaction waited refuses it here.
      Arca.ControlPlane.verify_member!(instance)

      event =
        Arca.ExecutionEvents.append!(actor, execution.id, "execution.started",
          data: %{"attempt" => attempt_id}
        )

      %{
        execution: %{execution | current_attempt: attempt_id, event_seq: event.seq},
        attempt: attempt
      }
    end)
    |> taken()
  end

  # The person a visit's root runs for: the visitor of the share use just
  # verified, on a root alone; any visitor the attrs name is dropped.
  defp visited(attrs, share_use) do
    visitor =
      case {Map.get(attrs, :parent_execution_id), share_use} do
        {nil, %{user_id: visitor}} -> visitor
        _child_or_no_visit -> nil
      end

    Map.put(attrs, :visitor_id, visitor)
  end

  # One use of a visit's share, under its caps, or the admission's
  # rollback: a frame whose credential row, in the visitor's athanor, no
  # longer stands for a visit of the share by the visitor, a share that no
  # longer admits the visitor, or a set cap reached.
  # arca:db-raise-ok inside admit's transaction
  defp share_used!(_actor, nil), do: :ok

  defp share_used!(actor, %{
         share_id: share_id,
         user_id: user_id,
         admitted: admitted,
         credential_id: credential_id
       })
       when is_binary(share_id) and is_binary(user_id) and is_binary(credential_id) do
    unless Arca.FrameCredentials.visiting?(credential_id, share_id, user_id),
      do: Arca.Repo.rollback(:share_not_admitted)

    case Arca.ShareUsage.claim!(actor, share_id, user_id, admitted) do
      {:ok, _counted} -> :ok
      {:error, {:connection_cap, _reset_at}} -> Arca.Repo.rollback(:connection_cap)
      {:error, _not_admitted} -> Arca.Repo.rollback(:share_not_admitted)
    end
  end

  # A root records the origin its caller names; a child carries its
  # parent's, read in the admitting transaction, and one naming another is
  # refused. No default stands in for an origin: a root naming none, or a
  # child of a parent that records none, is refused.
  # arca:db-raise-ok inside the caller's transaction
  defp origin!(athanor_id, attrs) do
    named = spelled_origin(Map.get(attrs, :origin))

    case Map.get(attrs, :parent_execution_id) do
      nil ->
        if is_nil(named), do: Arca.Repo.rollback(:no_origin), else: attrs

      parent_id ->
        parent_origin =
          Arca.Repo.one(
            from(e in Row,
              where: e.athanor_id == ^athanor_id and e.id == ^parent_id,
              select: e.origin
            )
          )

        cond do
          is_nil(parent_origin) -> Arca.Repo.rollback(:no_origin)
          is_nil(named) or named == parent_origin -> Map.put(attrs, :origin, parent_origin)
          true -> Arca.Repo.rollback(:origin_mismatch)
        end
    end
  end

  defp spelled_origin(origin) when is_atom(origin) and not is_nil(origin) do
    if Prima.Origin.origin?(origin), do: Prima.Origin.to_wire(origin), else: origin
  end

  defp spelled_origin(origin), do: origin

  # A child inherits its parent's stored grant unchanged: the stamp the
  # parent's current attempt carries, never one read from the athanor now.
  # arca:db-raise-ok inside the caller's transaction
  defp inherits!(_actor, nil, _grant), do: :ok

  defp inherits!(actor, parent_id, %Prima.ExecutionGrant{} = grant) do
    if Arca.ExecutionStanding.stored_of_execution(actor, parent_id) != grant,
      do: Arca.Repo.rollback(:not_standing)

    :ok
  end

  # Whether `outcome` (nil for the status's own) is one an execution ending
  # in `status` may close its attempt with.
  defp outcome_allowed?(_status, nil), do: true
  defp outcome_allowed?(status, outcome), do: outcome in Map.get(@end_outcomes, status, [])

  @doc """
  Lists the recent executions of the actor's athanor, newest first, with
  optional filters, each with what a run's listing reads of it: who
  started it (`origin`) and who (`caller`), and what `execution.retry`'s
  rule reads (`schedule_id`, `current_attempt`), and `answered`, `"err"`
  when its output's envelope says it answered its error case. An actor without
  an athanor is
  `{:error, :no_athanor}`.

  Options:
  - `:limit` - Maximum records to return (default: 20)
  - `:user_id` - Filter by user ID
  - `:status` - Filter by status (`Prima.ExecutionState.statuses/0`, or `:all`)
  - `:parent_execution_id` - Filter by parent
  - `:turn_id` - Filter by the turn the runs name, before the limit
  """
  @spec list(Prima.Actor.t(), keyword()) ::
          [map()] | {:error, :no_athanor | :database_error | :instance_closed}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "Execution.list", fn -> list_rows(athanor_id, opts) end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :no_athanor}

  @doc """
  The person's failed runs no later run has settled, newest first: of each
  reference `user_id` ran at the top of a chain (no parent) in the actor's
  athanor, its failed run when no top-level run of the same reference by
  the same person ended after it, completed or failed, so a reference has
  at most one. Each is its `id`, `reference` and `completed_at`.

  Options: `:reference` narrows it to one reference; `:limit` (default 20).
  """
  @spec unresolved_failures(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def unresolved_failures(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "Execution.unresolved_failures", fn ->
      ended = ["completed", "failed"]

      # A later end of the same reference by the same person, at the top
      # of a chain; ties on `completed_at` go to the larger id, so of two
      # failures ending together exactly one is the newest.
      later =
        from(l in Row,
          where:
            l.athanor_id == parent_as(:failed).athanor_id and
              l.user_id == parent_as(:failed).user_id and
              l.reference == parent_as(:failed).reference and
              is_nil(l.parent_execution_id) and l.status in ^ended,
          where:
            l.completed_at > parent_as(:failed).completed_at or
              (l.completed_at == parent_as(:failed).completed_at and
                 l.id > parent_as(:failed).id),
          select: 1
        )

      query =
        from(e in Row,
          as: :failed,
          where: e.user_id == ^user_id and is_nil(e.parent_execution_id),
          where: e.status == "failed" and not is_nil(e.completed_at),
          where: not exists(later),
          order_by: [desc: e.completed_at, desc: e.id],
          limit: ^Keyword.get(opts, :limit, 20),
          select: map(e, [:id, :reference, :completed_at])
        )
        |> Arca.QueryHelpers.where_athanor(athanor_id)

      query =
        case Keyword.fetch(opts, :reference) do
          {:ok, reference} when is_binary(reference) ->
            where(query, [e], e.reference == ^reference)

          :error ->
            query
        end

      {:ok, Arca.Repo.all(query)}
    end)
    |> Arca.Data.project()
  end

  def unresolved_failures(%Prima.Actor{}, _user_id, _opts), do: {:error, :no_athanor}

  defp list_rows(athanor_id, opts) do
    limit = Keyword.get(opts, :limit, 20)
    user_id = Keyword.get(opts, :user_id)
    status = Keyword.get(opts, :status)

    query =
      from(e in Row,
        order_by: [desc: e.started_at],
        limit: ^limit,
        select:
          map(e, [
            :id,
            :reference,
            :input_hash,
            :user_id,
            :athanor_id,
            :request_id,
            :function,
            :reference_digest,
            :started_at,
            :completed_at,
            :duration_ms,
            :status,
            :error_message,
            :error_class,
            :parent_execution_id,
            :root_execution_id,
            :resolver_digest,
            :activation_digest,
            :origin,
            :schedule_id,
            :current_attempt,
            :caller,
            :turn_id,
            :visitor_id
          ]),
        # No payload column, but whether the output's envelope says the
        # run answered its error case (`Opus.Record.answered/1`).
        select_merge: %{
          answered: fragment("CASE WHEN ? LIKE ? THEN 'err' END", e.output, ^@answered_err)
        }
      )

    query = Arca.QueryHelpers.where_athanor(query, athanor_id)

    query = if user_id, do: where(query, [e], e.user_id == ^user_id), else: query

    query =
      if status && status != :all,
        do: where(query, [e], e.status == ^to_string(status)),
        else: query

    parent_id = Keyword.get(opts, :parent_execution_id)

    query =
      if parent_id, do: where(query, [e], e.parent_execution_id == ^parent_id), else: query

    turn_id = Keyword.get(opts, :turn_id)
    query = if turn_id, do: where(query, [e], e.turn_id == ^turn_id), else: query

    Arca.Repo.all(query)
  end

  @doc """
  Gets an execution by ID, scoped to the given tenant context.

  Platform scope bypasses tenant filtering. Any other context is scoped via
  `where_tenant/2`, which raises for a context without an athanor (fail
  closed).
  """
  @spec get_tenant(Prima.Actor.t(), String.t()) ::
          map() | nil | {:error, :database_error | :instance_closed}
  def get_tenant(%Prima.Actor{} = actor, id) do
    Arca.Repo.Errors.on_file(actor, "Execution.get_tenant", fn -> row_of(actor, id) end)
    |> Arca.Data.project()
  end

  @doc """
  The ids of the threads whose posts the run `id` holds, seeded at
  admission and only ever grown (`join_threads/3`). `{:error, :not_found}`
  for no such row in the caller's athanor.
  """
  @spec read_threads(Prima.Actor.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, :not_found | :database_error | :instance_closed}
  def read_threads(%Prima.Actor{} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Execution.read_threads", fn ->
      case row_of(actor, id) do
        nil -> {:error, :not_found}
        %Row{} = row -> {:ok, threads!(row)}
      end
    end)
  end

  @doc """
  The read threads a row read in hand holds; anything but a row holds
  none. What a caller holding the row a terminal
  write returned reads, so the threads its answer carries are the ones
  that write committed, never a read after it.
  """
  @spec row_threads(map()) :: [String.t()]
  def row_threads(%{read_threads: stored}) when is_binary(stored) or is_nil(stored),
    do: Arca.ThreadStorage.threads_of(stored)

  def row_threads(_row), do: []

  @doc """
  Join the thread ids `threads` into the read threads of the run `id` and
  of every ancestor up its admission chain (`parent_execution_id`), in
  one locking transaction: the rows are read root first under its write lock
  and written only where the list grows, so concurrent joins in one tree
  run one at a time and never lose an addition. Called before the bytes
  that carry those threads' posts reach the run, so every byte a child
  hands up is preceded by its ancestors holding its read threads.
  `{:error, :not_found}` for no such row.
  """
  @spec join_threads(Prima.Actor.t(), String.t(), [String.t()]) ::
          :ok | {:error, :not_found | :database_error | :instance_closed}
  def join_threads(%Prima.Actor{athanor_id: athanor_id} = actor, id, threads)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_list(threads) do
    Arca.Repo.Errors.on_file(actor, "Execution.join_threads", fn ->
      case row_of(actor, id) do
        nil ->
          {:error, :not_found}

        %Row{} ->
          if threads == [] do
            :ok
          else
            Arca.Repo.locking_transaction(fn -> join_chain!(athanor_id, id, threads) end)
            |> case do
              {:ok, :ok} -> :ok
              {:error, reason} -> {:error, reason}
            end
          end
      end
    end)
  end

  def join_threads(%Prima.Actor{}, _id, _threads), do: {:error, :not_found}

  # The run and its ancestors, read root first and each joined in turn.
  # arca:db-raise-ok inside the caller's transaction
  defp join_chain!(athanor_id, id, threads) do
    athanor_id
    |> chain!(id, [], 0)
    |> Enum.each(fn chain_id ->
      from(e in Row,
        where: e.athanor_id == ^athanor_id and e.id == ^chain_id,
        select: e.read_threads
      )
      |> Arca.Repo.all()
      |> case do
        [stored] ->
          joined =
            Arca.ThreadStorage.threads_text(Arca.ThreadStorage.threads_of(stored) ++ threads)

          if joined != stored do
            from(e in Row, where: e.athanor_id == ^athanor_id and e.id == ^chain_id)
            |> Arca.Repo.update_all(set: [read_threads: joined])
          end

        [] ->
          :ok
      end
    end)
  end

  # The admission chain from `id` up, as ids root first. Bounded: a chain
  # longer than any depth an admission allows is cut there rather than
  # walked without end.
  @max_chain 64

  # arca:db-raise-ok inside the caller's transaction
  defp chain!(_athanor_id, nil, acc, _depth), do: acc
  defp chain!(_athanor_id, _id, acc, depth) when depth >= @max_chain, do: acc

  defp chain!(athanor_id, id, acc, depth) do
    from(e in Row,
      where: e.athanor_id == ^athanor_id and e.id == ^id,
      select: %{parent: e.parent_execution_id}
    )
    |> Arca.Repo.one()
    |> case do
      nil -> acc
      %{parent: parent} -> chain!(athanor_id, parent, [id | acc], depth + 1)
    end
  end

  # A row's read threads: its stored list.
  defp threads!(%Row{read_threads: stored}), do: Arca.ThreadStorage.threads_of(stored)

  # The seed `admit/3` writes (see its doc): a root is its own tree's
  # root, with its read threads and turn as named; a child takes its
  # parent's root and turn, and its parent's read threads joined by what
  # its admission names, which joins its ancestors first, their execution
  # rows locked before any attempt row is.
  # arca:db-raise-ok inside the caller's transaction
  defp seed!(%Prima.Actor{athanor_id: athanor_id}, attrs) do
    named = named_threads!(Map.get(attrs, :read_threads))

    case Map.get(attrs, :parent_execution_id) do
      nil ->
        attrs
        |> Map.put(:root_execution_id, Map.get(attrs, :id))
        |> Map.put(:read_threads, Arca.ThreadStorage.threads_text(named))

      parent_id ->
        %Row{} = parent = parent!(athanor_id, parent_id)
        if named != [], do: join_chain!(athanor_id, parent_id, named)

        attrs
        |> Map.put(:root_execution_id, parent.root_execution_id)
        |> Map.put(:read_threads, Arca.ThreadStorage.threads_text(threads!(parent) ++ named))
        |> Map.put(:turn_id, parent.turn_id)
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp named_threads!(nil), do: []

  defp named_threads!(ids) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1),
      do: ids,
      else: Arca.Repo.rollback(:invalid_read_threads)
  end

  defp named_threads!(_ids), do: Arca.Repo.rollback(:invalid_read_threads)

  # The parent as it stands in the admission's transaction.
  # arca:db-raise-ok inside the caller's transaction
  defp parent!(athanor_id, parent_id) do
    Arca.Repo.one(from(e in Row, where: e.athanor_id == ^athanor_id and e.id == ^parent_id)) ||
      Arca.Repo.rollback(:parent_ended)
  end

  # The row itself, for the writers here that act on it inside their own
  # rescue or transaction.
  # arca:db-raise-ok inside the caller's rescue.
  defp row_of(actor, id) do
    from(e in Row, where: e.id == ^id)
    |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
    |> Arca.Repo.one()
  end

  @doc """
  The executions a request id started, newest first, scoped to the caller's
  athanor.

  Returns execution records associated with an ingress request for
  `call_log.correlate`.
  """
  @spec list_by_request(Prima.Actor.t(), String.t(), non_neg_integer()) ::
          [map()] | {:error, :database_error | :instance_closed}
  def list_by_request(actor, request_id, limit \\ 100)

  def list_by_request(%Prima.Actor{} = actor, request_id, limit) when is_binary(request_id) do
    Arca.Repo.Errors.on_file(actor, "Execution.list_by_request", fn ->
      from(e in Row,
        where: e.request_id == ^request_id,
        order_by: [desc: e.started_at],
        limit: ^limit
      )
      # Scoped to the caller's athanor — no per-user narrowing (the athanor
      # is one person's), and no cross-athanor reach for an operator either:
      # only a server-internal context reads unfiltered.
      |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
      |> Arca.Repo.all()
    end)
    |> Arca.Data.project()
  end

  @doc """
  How many executions each of `request_ids` started, as a map — the fan-out
  count `call_log.fan_outs` reports. Same tenant scoping as
  `list_by_request/3`.
  """
  @spec count_by_request(Prima.Actor.t(), [String.t()]) ::
          %{String.t() => non_neg_integer()} | {:error, :database_error | :instance_closed}
  def count_by_request(%Prima.Actor{} = actor, request_ids) when is_list(request_ids) do
    Arca.Repo.Errors.on_file(actor, "Execution.count_by_request", fn ->
      case Enum.filter(request_ids, &is_binary/1) do
        [] ->
          %{}

        ids ->
          from(e in Row,
            where: e.request_id in ^ids,
            group_by: e.request_id,
            select: {e.request_id, count(e.id)}
          )
          |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
          |> Arca.Repo.all()
          |> Map.new()
      end
    end)
  end

  @doc """
  Which of the admitted calls `call_ids` started a run that completed with
  its reagent's `result` error case, the case its row's output envelope
  keeps (`Opus.Record.answered/1`). Same tenant scoping as
  `list_by_request/3`.
  """
  @spec answered_err(Prima.Actor.t(), [String.t()]) ::
          MapSet.t(String.t()) | {:error, :database_error | :instance_closed}
  def answered_err(%Prima.Actor{} = actor, call_ids) when is_list(call_ids) do
    Arca.Repo.Errors.on_file(actor, "Execution.answered_err", fn ->
      case Enum.filter(call_ids, &is_binary/1) do
        [] ->
          MapSet.new()

        ids ->
          from(e in Row,
            where:
              e.call_id in ^ids and e.status == "completed" and
                like(e.output, ^@answered_err),
            distinct: true,
            select: e.call_id
          )
          |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
          |> Arca.Repo.all()
          |> MapSet.new()
      end
    end)
  end

  @doc """
  The ids of an athanor's executions on `instance`'s file older than its
  newest `keep`, for the payloads to release before `delete_ids/3`
  removes them. Members are interchangeable, so retention keeps the N
  most recent executions per athanor, not per user.
  """
  @spec stale_ids(Prima.Instance.t(), non_neg_integer(), keyword()) ::
          {:ok, [String.t()]} | {:error, :database_error | :instance_closed}
  def stale_ids(%Prima.Instance{} = instance, keep, opts) when is_list(opts) do
    Arca.Repo.Errors.on_file(instance, "Arca.Execution.stale_ids", fn ->
      {:ok, Arca.Repo.all(from(e in stale_query(keep, opts), select: e.id))}
    end)
  end

  @doc """
  The ids of an athanor's executions on `instance`'s file that started
  more than `days` ago, the age bound beside the count bound above, for
  the payloads to release before `delete_ids/3` removes them.
  """
  @spec ids_older_than_days(Prima.Instance.t(), pos_integer(), keyword()) ::
          {:ok, [String.t()]} | {:error, :database_error | :instance_closed}
  def ids_older_than_days(%Prima.Instance{} = instance, days, opts)
      when is_integer(days) and days > 0 and is_list(opts) do
    Arca.Repo.Errors.on_file(instance, "Arca.Execution.ids_older_than_days", fn ->
      {:ok, Arca.Repo.all(from(e in aged_query(days, opts), select: e.id))}
    end)
  end

  @doc """
  Deletes the named executions of an athanor on `instance`'s file — the
  retention kinds' write, after the payloads those rows reference were
  released (`Arca.ExecutionPayloads.release/2`; the database refuses a
  row whose payload is still held) — and, in the same transaction, their
  questions but the `left` ones (`Arca.Questions.purge_runs!/2`).
  """
  @spec delete_ids(Prima.Instance.t(), [String.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def delete_ids(%Prima.Instance{}, [], _opts), do: {:ok, 0}

  def delete_ids(%Prima.Instance{} = instance, ids, opts) when is_list(ids) and is_list(opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "Arca.Execution.delete_ids", fn ->
      Arca.Repo.locking_transaction(fn ->
        _questions = Arca.Questions.purge_runs!(Prima.Actor.in_athanor(instance, athanor_id), ids)

        {count, _} =
          from(e in Row, where: e.id in ^ids)
          |> Arca.QueryHelpers.where_athanor(athanor_id)
          |> Arca.Repo.delete_all()

        count
      end)
    end)
  end

  @doc "How many ids `ids_older_than_days/3` would answer: the dry-run count."
  @spec count_older_than_days(Prima.Instance.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def count_older_than_days(%Prima.Instance{} = instance, days, opts)
      when is_integer(days) and days > 0 and is_list(opts) do
    Arca.Repo.Errors.on_file(instance, "Arca.Execution.count_older_than_days", fn ->
      {:ok, Arca.Repo.aggregate(aged_query(days, opts), :count)}
    end)
  end

  defp aged_query(days, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)

    from(e in Row,
      where: e.started_at < ^cutoff,
      where: e.status not in ^@open_statuses
    )
    |> Arca.QueryHelpers.where_athanor(athanor_id)
  end

  @doc "How many ids `stale_ids/3` would answer: the dry-run count."
  @spec count_stale(Prima.Instance.t(), non_neg_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def count_stale(%Prima.Instance{} = instance, keep, opts) when is_list(opts) do
    Arca.Repo.Errors.on_file(instance, "Arca.Execution.count_stale", fn ->
      {:ok, Arca.Repo.aggregate(stale_query(keep, opts), :count)}
    end)
  end

  # Everything past the newest `keep` in the athanor: the one spelling
  # both the selection and its dry-run count share. A row still "running" is
  # never stale whatever its age: deleting it mid-flight blinds the lease
  # sweeper, makes its completion a refusal, and loses its descendants
  # from its end's settlement. The sweeper fails a lease-lapsed row first;
  # retention collects it on the next cycle.
  defp stale_query(keep, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    keep_ids_query =
      from(e in Row,
        order_by: [desc: e.started_at],
        limit: ^keep,
        select: e.id
      )
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    from(e in Row,
      where: e.id not in subquery(keep_ids_query),
      where: e.status not in ^@open_statuses
    )
    |> Arca.QueryHelpers.where_athanor(athanor_id)
  end

  @doc """
  Settle every descendant still open under `execution_id`, inside the
  caller's terminal transaction, which has already closed the attempt
  that ends `execution_id`: each owning terminal write calls it
  (`end_owned/7`, `fail_open/6`); a turn's end takes its runs the same
  way (`end_turn_runs!/2`).

  ## Lock order

  Every write to a run's tree takes its locks in one order, so two of
  them wait on each other in that order and never deadlock: the turn's
  row, then execution rows, an ancestor's before its descendants', each
  execution's attempt after its row, then charge rows (by reservation,
  then id), and a reservation's row last. A row a transaction inserts
  is no lock another waits on. Each writer:

  - this settlement: level by level from the closing execution, each
    level's open rows (by id), then each of their attempts, which it
    closes; then, under those locks, each descendant's row, event and
    questions (`end_descendants!/2`); then every descendant's charge rows,
    and last each reservation they were on, each written once
    (`Arca.BudgetReservations.settle!/3`);
  - `end_owned/7` and `fail_open/6`: the run's row, its attempt, then this
    settlement, after which they take nothing; where a question of a run
    closed, its turn's thread's state is written too
    (`Arca.Questions.close_run!/2`);
  - `Arca.TurnStorage`'s end of a turn: the turn, then its open runs'
    rows and attempts, its roots' before their descendants'
    (`end_turn_runs!/2`); then their charge rows, and last the
    reservations: those the charges were on and the runs' own, which it
    closes, each written once (`Arca.TurnStorage.settle_reservations!/2`).
    A write that ends several turns in one transaction (a stop of a
    workspace's work, a retirement, a deletion) takes every turn's rows,
    its runs' rows and attempts among them, before any charge row, and
    every charge row before any reservation, so it never holds one turn's
    reservation while it takes another's rows. Besides these, it takes only rows of
    the turns and their threads (replies, their work's state, the
    threads' claims), which no other writer listed here takes;
  - `admit/3`: the ancestors it joins read threads into (rows, root
    first), the step it binds (`Arca.TurnStorage.bind_child!/4`), its
    parent's attempt (the parent barrier), then its own charge row (the
    hold barrier); its own row and attempt are inserts;
  - `Arca.BudgetReservations`' charge (a charge row it inserts, then the
    reservation), release and sweep (charge rows, then each reservation
    it writes, in one pass by id).

  So a descendant's own end that holds a deeper row never waits on a
  reservation an ancestor's settlement holds: the settlement takes the
  reservation only after every row and attempt of the tree.

  ## Settlement

  The fence goes level by level: each child row still open is read, then
  its attempt is closed failed (`error`), and only then are that child's
  own children read. Child admission holds its immediate parent's
  attempt row (`Arca.ExecutionAttempts.hold_for_child!/4`) and needs it
  running, and the write lock runs it before or after the whole
  settlement, so a grandchild admitted meanwhile has either committed
  before that close, and is read at the next level, or is refused by it.

  Each descendant is failed "Parent execution ended" with error class
  `cancelled`, an `execution.failed` event and its own questions closed
  (`Arca.Questions.close_run!/2`), and the charge rows it holds on any
  root's reservation (`budget_charges` whose holder it is) are given back
  in the same transaction.

  Answers the settled descendants, parents before their children, each
  the row's map as the settlement left it with `:closed_questions` and
  `:charges` (`%{reservation_id, id}` of each charge given back) beside
  it, for the caller to announce and stop after its commit. Every row is
  in the actor's athanor: a child always inherits its parent's
  (`inherits!/3`).
  """
  @spec settle_descendants!(Prima.Actor.t(), String.t()) :: [map()]
  # arca:db-raise-ok inside the caller's transaction
  def settle_descendants!(%Prima.Actor{athanor_id: athanor_id} = actor, execution_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(execution_id) do
    Arca.Repo.Errors.bound!(actor)
    settled = end_descendants!(actor, execution_id)
    charged(settled, Arca.BudgetReservations.settle!(actor, Enum.map(settled, & &1.id), []))
  end

  def settle_descendants!(%Prima.Actor{}, _execution_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.Execution.settle_descendants!/2")

  @parent_ended "Parent execution ended"
  @turn_ended "Turn ended"

  @doc """
  The first half of `settle_descendants!/2`, for a write that ends several
  trees in one transaction and settles their charges and reservations
  once, after every tree's rows (`Arca.BudgetReservations.settle!/3`):
  every descendant still open under `execution_id` fenced and failed as
  that settlement fails it, its charges left to the caller. Answers the
  settled descendants as `settle_descendants!/2` does, without
  `:charges`, which `charged/2` puts beside each.
  """
  @spec end_descendants!(Prima.Actor.t(), String.t()) :: [map()]
  # arca:db-raise-ok inside the caller's transaction
  def end_descendants!(%Prima.Actor{athanor_id: athanor_id} = actor, execution_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(execution_id) do
    Arca.Repo.Errors.bound!(actor)
    now = DateTime.utc_now()

    actor
    |> fence_level!([execution_id], [])
    |> Enum.map(&fail_descendant!(actor, &1, now, @parent_ended))
  end

  def end_descendants!(%Prima.Actor{}, _execution_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.Execution.end_descendants!/2")

  @doc """
  A turn's end of its runs, inside the caller's terminal transaction,
  which holds the turn's row: every run still open whose `turn_id` is
  `turn_id` (the roots the turn admitted and, through them, every
  descendant, each of which names the turn too) fenced and failed as
  `end_descendants!/2` fails a descendant, the roots' rows first and
  each level's before the next, with the message "Turn ended". Their
  charges and the roots' own reservations are left to the caller
  (`Arca.TurnStorage.settle_reservations!/2`). Answers the runs ended,
  roots before their descendants, as `end_descendants!/2` answers its
  own.
  """
  @spec end_turn_runs!(Prima.Actor.t(), String.t()) :: [map()]
  # arca:db-raise-ok inside the caller's transaction
  def end_turn_runs!(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.bound!(actor)
    now = DateTime.utc_now()

    roots =
      from(e in Row,
        where: e.turn_id == ^turn_id and is_nil(e.parent_execution_id),
        where: e.status in ^@open_statuses,
        order_by: [asc: e.id]
      )
      |> Arca.QueryHelpers.where_athanor(athanor_id)
      |> Arca.Repo.all()

    Enum.each(roots, &fence!(actor, &1))

    actor
    |> fence_level!(Enum.map(roots, & &1.id), Enum.reverse(roots))
    |> Enum.map(&fail_descendant!(actor, &1, now, @turn_ended))
  end

  def end_turn_runs!(%Prima.Actor{}, _turn_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.Execution.end_turn_runs!/2")

  @doc """
  The descendants `settled` (`end_descendants!/2`), each with `:charges`,
  what `given` (`Arca.BudgetReservations.settle!/3`) gave back for it.
  """
  @spec charged([map()], %{String.t() => [map()]}) :: [map()]
  def charged(settled, given),
    do: Enum.map(settled, &Map.put(&1, :charges, Map.get(given, &1.id, [])))

  # The open descendants, parents before their children, each level's
  # rows locked and then their attempts closed before the next level is
  # read.
  # arca:db-raise-ok inside the caller's transaction
  defp fence_level!(_actor, [], fenced), do: Enum.reverse(fenced)

  defp fence_level!(%Prima.Actor{athanor_id: athanor_id} = actor, parents, fenced) do
    children =
      from(e in Row,
        where: e.parent_execution_id in ^parents and e.status in ^@open_statuses,
        order_by: [asc: e.id]
      )
      |> Arca.QueryHelpers.where_athanor(athanor_id)
      |> Arca.Repo.all()

    Enum.each(children, &fence!(actor, &1))
    fence_level!(actor, Enum.map(children, & &1.id), Enum.reverse(children, fenced))
  end

  # The fence: once the child's attempt is not running, nothing more is
  # admitted under it.
  # arca:db-raise-ok inside the caller's transaction
  defp fence!(actor, %Row{current_attempt: attempt}) do
    with attempt when is_binary(attempt) <- attempt,
         %Prima.ExecutionGrant{} = stamp <- Arca.ExecutionStanding.stored(actor, attempt) do
      Arca.ExecutionAttempts.close!(actor, attempt, "failed", "error", stamp)
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp fail_descendant!(%Prima.Actor{athanor_id: athanor_id} = actor, %Row{} = child, now, error) do
    duration_ms = DateTime.diff(now, child.started_at, :millisecond)

    {1, _} =
      from(e in Row, where: e.id == ^child.id and e.status in ^@open_statuses)
      |> Arca.QueryHelpers.where_athanor(athanor_id)
      |> Arca.Repo.update_all(
        set: [
          status: "failed",
          completed_at: now,
          duration_ms: duration_ms,
          error_message: error,
          error_class: "cancelled"
        ]
      )

    event =
      Arca.ExecutionEvents.append!(actor, child.id, "execution.failed",
        data: %{"status" => "failed", "error" => error}
      )

    closed = Arca.Questions.close_run!(actor, child.id)

    %{
      child
      | status: "failed",
        completed_at: now,
        duration_ms: duration_ms,
        error_message: error,
        error_class: "cancelled",
        event_seq: event.seq
    }
    |> Arca.Data.project()
    |> Map.put(:closed_questions, closed)
  end

  @doc """
  Fail an execution on `instance`'s file that is still open, closing its
  attempt with it.

  System-internal: the `id` originates from trusted runtime state — the
  `Opus.Sweeper`'s own scan, or a worker service's report of the attempts
  its runner ran — never from caller-supplied input. `fence`: `attempt:` names the attempt being retired (the row's
  current one when absent); `lease_until:` is the lease the sweeper
  observed, and the attempt lapses only if that exact lease still stands,
  so a renewal that landed after the scan matches nothing, and the row's
  event is `execution.lapsed` — without one the attempt closes failed and
  the event is `execution.failed`; `ended_by:`, with `lease_until:`, what
  ended the attempt's runner for memory (`:cap`, `:machine`, `:either`),
  recorded on the attempt it lapses; `grant:`
  (`:stored` for the current attempt's stamp) and `verify:`
  (`Arca.ExecutionStanding`, required) — a failure retires work, so its
  check need not find the grant standing, but the attempt must carry its
  stamp. The failure settles the run's open descendants in its
  transaction (`settle_descendants!/2`). Answers
  `{count, event_seq, closed_questions, settled}`: the rows failed, the
  lifecycle event's number, the run's own questions the failure closed in
  its transaction (`Arca.Questions.close_run!/2`) and the descendants it
  settled; `{0, nil, [], []}` when nothing was failed, the check refused,
  either input was missing or that opening is not open here.
  """
  def mark_failed_if_running(%Prima.Instance{} = instance, id, attrs, fence \\ [])
      when is_binary(id) and is_list(fence) do
    # Fail-open default: a row the store could not fail stays running; the sweep retries next tick.
    Arca.Repo.Errors.on_file(
      instance,
      "Execution.mark_failed_if_running",
      {0, nil, [], []},
      fn ->
        stored = fn -> stored_by_id(instance, id) end

        case Arca.ExecutionStanding.inputs(fence, stored) do
          {:ok, grant, verify} -> fail_open(instance, id, attrs, fence, grant, verify)
          {:error, :missing_grant} -> {0, nil, [], []}
        end
      end
    )
  end

  # arca:unscoped-ok the id comes from trusted runtime state (the
  # sweeper's own scan or a worker service's report), never from caller
  # input; the grant names the athanor.
  # arca:db-raise-ok inside the caller's rescue.
  defp stored_by_id(instance, id) do
    case Arca.Repo.one(from(e in Row, where: e.id == ^id, select: e.athanor_id)) do
      nil ->
        nil

      athanor_id ->
        Arca.ExecutionStanding.stored_of_execution(
          Prima.Actor.in_athanor(instance, athanor_id),
          id
        )
    end
  end

  # arca:unscoped-ok the id comes from trusted runtime state, never from
  # caller input; the row read is narrowed to the grant's athanor.
  # arca:db-raise-ok inside the caller's rescue.
  #
  # A `:stored` grant that resolved to nothing is a row that never had an
  # attempt (no admission wrote it; only test fixtures write one, outside
  # the grant contract): there is no stamp to match and no attempt to
  # retire, so it fails on its status alone. A row with an attempt and no
  # grant fails nothing.
  defp fail_open(instance, id, attrs, fence, grant, verify) do
    Arca.Repo.locking_transaction(fn ->
      if grant, do: Arca.ExecutionStanding.verify!(grant, verify)

      # The execution row is locked before its attempt is retired, the
      # order every execution write keeps (`end_owned/7`;
      # `settle_descendants!/2` states it), so a lapse and the run's own end
      # never wait on each other in opposite order.
      open =
        from(e in Row, where: e.id == ^id and e.status in ^@open_statuses)

      row =
        if grant,
          do: Arca.Repo.one(from(e in open, where: e.athanor_id == ^grant.athanor_id)),
          else: Arca.Repo.one(open)

      case row do
        nil ->
          {0, nil, [], []}

        %Row{} = execution ->
          actor = Prima.Actor.in_athanor(instance, execution.athanor_id)
          attempt = Keyword.get(fence, :attempt) || execution.current_attempt

          retired? =
            cond do
              attempt != execution.current_attempt -> false
              is_nil(attempt) -> true
              is_nil(grant) -> false
              true -> retire_attempt(actor, attempt, fence, grant)
            end

          if retired? do
            {count, _} =
              from(e in Row, where: e.id == ^id and e.status in ^@open_statuses)
              |> Arca.Repo.update_all(
                set: [
                  status: "failed",
                  completed_at: attrs[:completed_at],
                  duration_ms: attrs[:duration_ms],
                  error_message: attrs[:error_message],
                  error_class: attrs[:error_class]
                ]
              )

            # The lifecycle row of a run ended from outside, named by how
            # its attempt was retired: on the lease the sweep saw
            # (`execution.lapsed`), else failed.
            event =
              Arca.ExecutionEvents.append!(
                actor,
                id,
                failure_event(Keyword.get(fence, :lease_until)),
                data: %{"status" => "failed", "error" => attrs[:error_message]}
              )

            closed = Arca.Questions.close_run!(actor, id)
            {count, event.seq, closed, settle_descendants!(actor, id)}
          else
            {0, nil, [], []}
          end
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, _} -> {0, nil, [], []}
    end
  end

  defp failure_event(%DateTime{}), do: "execution.lapsed"
  defp failure_event(nil), do: "execution.failed"

  @doc """
  End an execution from the attempt that owns it: the attempt closes with
  `outcome`, the row leaves `running` as `status`, and the
  lifecycle event (`execution.<status>`, or `execution.result_lost` for
  a completed run whose result was not kept) is appended — its number is
  the answered execution's `event_seq` — in one transaction, which locks
  the row before the attempt. The answered execution is the row as that
  write left it, read back inside the transaction: its `read_threads` are
  those the run ended with (`row_threads/1`). `attempt`
  names the attempt ending it and is required for a row that has one
  (`{:error, :attempt_not_owner}` when nil); only a row with no attempt —
  a test fixture's, never an admission's — ends with nil.
  `{:error, :not_running}` when the row is not open or the attempt does
  not own it.
  `attrs[:outcome]` is the attempt's outcome when it is not the status's
  own, and must be one that status allows (`completed`: ok; `failed`:
  error, uncertain, result_lost; `cancelled`: cancelled), else
  `{:error, :illegal_transition}`. `attrs[:uncertain_posts]`, the posts
  the runner's close named as uncertain, are written with the terminal
  row, in the same transaction.

  `opts` are the grant contract's (`Arca.ExecutionStanding`, required):
  `grant:` (`:stored` for the current attempt's stamp) and `verify:`,
  asked before the row is locked; the owning attempt is closed only when
  it carries the grant's stamp. A completion's check must find the grant
  standing; a failure or a cancel retires work, and its check need not.
  The check's refusal is answered as itself (`{:error, :not_standing}`),
  and a missing input as `{:error, :missing_grant}`; neither writes.

  The answered map also carries `event_data`: the lifecycle event's data
  as stored, which a live publish of the event carries unchanged, so the
  event has one shape whether it is read back or received;
  `closed_questions`: the run's own open
  questions the end closed in its transaction, never another run's
  (`Arca.Questions.close_run!/2`), for the caller to announce; and
  `settled`: the descendants still open under the run, which the end
  failed in its transaction (`settle_descendants!/2`), for the caller to
  announce and stop after its commit.
  """
  @spec record_end(Prima.Actor.t(), String.t(), String.t(), map(), String.t() | nil, keyword()) ::
          {:ok, map()}
          | {:error,
             :not_running
             | :not_found
             | :database_error
             | :not_standing
             | :unavailable
             | :missing_grant
             | :attempt_not_owner
             | :illegal_transition
             | :instance_closed
             | {:payload_not_retained, term()}
             | {:invalid, Arca.Data.field_errors()}}
  def record_end(%Prima.Actor{} = actor, id, status, attrs, attempt, opts)
      when status in @terminal_statuses and is_list(opts) do
    # `attrs[:payloads]` are staged payloads committed for the owning
    # attempt in this transaction; `attrs[:event]` is data the lifecycle
    # event carries besides the status, never its type.
    if outcome_allowed?(status, Map.get(attrs, :outcome)) do
      Arca.Repo.Errors.on_file(actor, "Execution.record_end", fn ->
        case Arca.ExecutionStanding.inputs(opts, fn -> stored_of(actor, id) end) do
          {:ok, grant, verify} -> end_owned(actor, id, status, attrs, attempt, grant, verify)
          {:error, :missing_grant} = refused -> refused
        end
      end)
      |> Arca.Data.project()
    else
      {:error, :illegal_transition}
    end
  end

  # The stamp of the current attempt of an execution the actor may read.
  # arca:db-raise-ok inside the caller's rescue.
  defp stored_of(actor, id) do
    case row_of(actor, id) do
      %Row{athanor_id: athanor_id} ->
        Arca.ExecutionStanding.stored_of_execution(
          Prima.Actor.in_athanor(actor.instance, athanor_id),
          id
        )

      _none ->
        nil
    end
  end

  # A `:stored` grant that resolved to nothing is a row that never had an
  # attempt (no admission wrote it; only test fixtures write one, outside
  # the grant contract): it may fail or be cancelled on its status alone,
  # and never complete.
  # arca:db-raise-ok inside the caller's rescue.
  defp end_owned(actor, id, status, attrs, attempt, grant, verify) do
    Arca.Repo.locking_transaction(fn ->
      if grant, do: Arca.ExecutionStanding.verify!(grant, verify)

      # The execution row is locked before its attempt is, the order every
      # execution write keeps (`fail_open/6`, a turn's end of its runs;
      # `settle_descendants!/2` states it), so no thread
      # joins the run between this read and the terminal write
      # (`join_threads/3` locks the row too).
      execution =
        from(e in Row, where: e.id == ^id and e.status in ^@open_statuses)
        |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
        |> Arca.Repo.one()

      if is_nil(execution), do: Arca.Repo.rollback(:not_running)

      # The row's athanor's actor on the caller's CYFR, for the steps below.
      row_actor = Prima.Actor.in_athanor(actor.instance, execution.athanor_id)

      # The attempt ending the row names itself: a row with an attempt is
      # never ended on whichever attempt happens to own it now.
      if is_nil(attempt) and is_binary(execution.current_attempt),
        do: Arca.Repo.rollback(:attempt_not_owner)

      owner = attempt
      if owner != execution.current_attempt, do: Arca.Repo.rollback(:not_running)

      changeset = Row.complete_changeset(execution, Map.put(attrs, :status, status))
      if not changeset.valid?, do: Arca.Repo.rollback(changeset)

      {attempt_state, outcome} = attempt_end(status, Map.get(attrs, :outcome))

      if grant && execution.athanor_id != grant.athanor_id,
        do: Arca.Repo.rollback(:not_standing)

      if is_nil(grant) and (is_binary(owner) or status == "completed"),
        do: Arca.Repo.rollback(:missing_grant)

      if owner &&
           Arca.ExecutionAttempts.close!(row_actor, owner, attempt_state, outcome, grant) == 0,
         do: Arca.Repo.rollback(stamp_refusal(row_actor, owner, grant))

      commit_payloads!(Map.get(attrs, :payloads, []), owner)

      {1, _} =
        from(e in Row, where: e.id == ^id and e.status in ^@open_statuses)
        |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
        |> Arca.Repo.update_all(set: Map.to_list(changeset.changes))

      event_data =
        %{
          "status" => status,
          "outcome" => outcome,
          "duration_ms" => Map.get(attrs, :duration_ms),
          "error" => Map.get(attrs, :error_message)
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.merge(Map.drop(Map.get(attrs, :event, %{}), ["status", "outcome"]))

      event =
        Arca.ExecutionEvents.append!(
          row_actor,
          id,
          lifecycle_type(status, Map.get(attrs, :outcome)),
          data: event_data
        )

      # The row as the terminal write left it, read back under the lock:
      # its read threads are the completion result's (`row_threads/1`),
      # never what the changeset was built from.
      ended =
        from(e in Row, where: e.id == ^id)
        |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
        |> Arca.Repo.one!()

      closed = Arca.Questions.close_run!(row_actor, id)
      settled = settle_descendants!(row_actor, id)

      %{ended | event_seq: event.seq}
      |> Arca.Data.project()
      |> Map.merge(%{closed_questions: closed, settled: settled, event_data: event_data})
    end)
  end

  # Why the owning attempt did not close: a stamp other than the grant's
  # is `:not_standing`, any other miss the row not being open.
  # arca:db-raise-ok inside the caller's transaction
  defp stamp_refusal(actor, attempt, grant) do
    case Arca.ExecutionStanding.stored(actor, attempt) do
      %Prima.ExecutionGrant{} = stamp when stamp != grant -> :not_standing
      _ -> :not_running
    end
  end

  # The lifecycle event a terminal write appends; a completed run whose
  # result was lost is its own kind.
  defp lifecycle_type("failed", "result_lost"), do: "execution.result_lost"
  defp lifecycle_type(status, _outcome), do: "execution." <> status

  @doc "The execution's durable event counter, within the athanor."
  @spec event_seq(Prima.Actor.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def event_seq(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Execution.event_seq", fn ->
      case Arca.Repo.one(
             from(e in Row,
               where: e.id == ^id and e.athanor_id == ^athanor_id,
               select: e.event_seq
             )
           ) do
        nil -> {:error, :not_found}
        seq -> {:ok, seq}
      end
    end)
  end

  def event_seq(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  # Staged payloads join the transaction as the attempt's rows; one the
  # store refuses rolls the whole write back.
  # arca:db-raise-ok inside the caller's transaction
  defp commit_payloads!(staged, attempt) do
    for payload <- staged, not is_nil(payload) do
      try do
        Arca.ExecutionPayloads.commit!(payload, attempt)
      rescue
        e -> Arca.Repo.rollback({:payload_not_retained, Prima.LogFilter.exception_message(e)})
      end
    end

    :ok
  end

  defp attempt_end("completed", outcome), do: {"completed", outcome || "ok"}
  defp attempt_end("failed", outcome), do: {"failed", outcome || "error"}
  defp attempt_end("cancelled", outcome), do: {"cancelled", outcome || "cancelled"}

  # Retire the owning attempt, stamped with `grant`: on the lease the
  # sweeper observed when one is given (a renewal since matches nothing),
  # else as failed.
  # arca:db-raise-ok inside the caller's transaction
  defp retire_attempt(actor, attempt, fence, grant) do
    case Keyword.get(fence, :lease_until) do
      %DateTime{} = seen ->
        ended_by = Keyword.get(fence, :ended_by)
        Arca.ExecutionAttempts.lapse!(attempt, seen, grant, ended_by) == 1

      nil ->
        close_failed(actor, attempt, grant)
    end
  end

  defp close_failed(actor, attempt, grant),
    do: Arca.ExecutionAttempts.close!(actor, attempt, "failed", "error", grant) == 1

  @doc """
  Executions on `instance`'s file whose current attempt is running with a
  lease lapsed before
  `now` (the sweep), each as the row's map with the attempt's `attempt`,
  `athanor_generation`, `service_id`, `boot_id`, `claimed_by` and
  `lease_until` beside it.

  Intentionally spans all tenants: the `Opus.Sweeper` GC must reap
  orphaned rows left by a crashed runner — this opening's or an earlier
  one's — when no tenant context can be reconstructed. System-internal
  only — not reachable from a tenant request. None when that opening is
  not open here.
  """
  @spec list_stale_running(Prima.Instance.t(), DateTime.t(), pos_integer()) :: [map()]
  def list_stale_running(%Prima.Instance{} = instance, now, limit \\ 50) do
    # Fail-open default: an unreadable store sweeps nothing this tick; the next tick retries.
    Arca.Repo.Errors.on_file(instance, "Execution.list_stale_running", [], fn ->
      # arca:unscoped-ok the sweeper reaps orphaned rows across all tenants
      # when no tenant context can be reconstructed — system-internal only.
      from(a in Arca.Schemas.ExecutionAttempt,
        join: e in Row,
        on: e.id == a.execution_id and e.current_attempt == a.attempt,
        where: a.state == "running" and a.lease_until < ^now,
        where: e.status == "running",
        order_by: [asc: a.lease_until],
        limit: ^limit,
        select: {e, a}
      )
      |> Arca.Repo.all()
      |> Enum.map(&attempt_row/1)
    end)
    |> Arca.Data.project()
  end

  @doc """
  The running executions on `instance`'s file whose current attempt is
  one of `attempts`,
  running, dispatched to the worker service `service_id` on its boot
  `boot_id` and, when `runner` is given, claimed by that runner, in the
  shape `list_stale_running/3` answers. Spans every tenant: the ids come
  from a verified worker service report or from an attempt's own state,
  never from a request. `{:error, :database_error}` when the store cannot
  answer.
  """
  @spec list_running_dispatched(
          Prima.Instance.t(),
          [String.t()],
          String.t() | nil,
          String.t(),
          String.t() | nil
        ) :: [map()] | {:error, :database_error | :instance_closed}
  def list_running_dispatched(%Prima.Instance{} = instance, attempts, service_id, boot_id, runner)
      when is_list(attempts) and (is_binary(service_id) or is_nil(service_id)) and
             is_binary(boot_id) and (is_binary(runner) or is_nil(runner)) do
    Arca.Repo.Errors.on_file(instance, "Execution.list_running_dispatched", fn ->
      # arca:unscoped-ok a runner's attempts are lapsed across tenants when
      # its worker service reports its exit; the ids are the report's.
      query =
        from(a in Arca.Schemas.ExecutionAttempt,
          join: e in Row,
          on: e.id == a.execution_id and e.current_attempt == a.attempt,
          where: a.attempt in ^attempts and a.boot_id == ^boot_id,
          where: a.state == "running" and e.status == "running",
          select: {e, a}
        )

      query =
        if is_nil(service_id),
          do: where(query, [a], is_nil(a.service_id)),
          else: where(query, [a], a.service_id == ^service_id)

      query = if is_nil(runner), do: query, else: where(query, [a], a.claimed_by == ^runner)

      query
      |> Arca.Repo.all()
      |> Enum.map(&attempt_row/1)
    end)
    |> Arca.Data.project()
  end

  defp attempt_row({execution, attempt}) do
    execution
    |> Arca.Data.project()
    |> Map.merge(%{
      attempt: attempt.attempt,
      athanor_generation: attempt.athanor_generation,
      service_id: attempt.service_id,
      boot_id: attempt.boot_id,
      claimed_by: attempt.claimed_by,
      lease_until: attempt.lease_until
    })
  end

  @doc """
  Computes SHA256 hash of input for deduplication.
  """
  def hash_input(input) when is_map(input) do
    case Jason.encode(input) do
      {:ok, json} ->
        Prima.Digest.sha256_hex(json)

      {:error, _} ->
        nil
    end
  end

  def hash_input(_), do: nil
end
