# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.DecisionLog do
  @moduledoc """
  The admission decision log: one row per call the gate admitted or
  refused (`Prima.Decision`), and later, separately, how the admitted work
  ended.

  ## The budget

  Audit is best-effort for the operation: the caller of `append/3` or
  `finish/4` waits on the database at most `budget_ms/0` (500 ms, unless
  a test build sets `:decision_log_budget_ms`, a test seam that
  `Prima.TestSeam` keeps from every release), checkout included, and is answered a
  typed `Arca.DecisionLog.AuditFailure` when the write did not finish in
  time, never an unbounded wait. Neither retries anything;
  what the caller does with a failure is the caller's, and no failure here
  is a reason to run an operation again.

  Each runs on a connection of its own, in a process of its own, so it is
  never part of a caller's transaction: a caller's rollback cannot take an
  admission back with it. It must not be called from inside one either —
  the caller's transaction holds the one write lock this would wait for.

  ## The storage reserve

  While the CYFR's storage reserve is depleted (`Arca.StorageReserve`),
  every append and completion is refused at once as `:storage_reserve`,
  before a worker starts: the space the reserve freed is kept for the
  authority-reducing changes the gate still admits, and an audit row
  never spends it.

  ## The writers

  The writing processes are supervised workers of the opening's writer
  supervisor, at most 16 at once (`max_writers/0`). A write past that
  cap is refused at once as `:capacity` and waits for nothing, so an
  overload never grows the number of writers or their queue. A caller's
  timeout or death never stops its worker: the worker holds its slot
  until its database work has returned, and traps the supervisor's stop
  so a shutdown drains it before the repo goes. A worker that dies by a
  fault frees its slot at its exit, though its native call may continue;
  that surviving native work and its cleanup are bounded by the
  connection pool, which disconnects a dead worker's connection and does
  not lend it again until the driver's disconnect has finished. That
  disconnect cancels the call before it closes the connection, so a
  running statement stops at its next progress check; a lock wait under
  SQLite's own busy handler and I/O already under way run to their end
  first (`Arca.WriteTurn`'s moduledoc). Each worker takes its turn at the
  lock through `Arca.WriteTurn`, asked once it holds its connection and
  within its deadline, so a renewal of the server's lease goes ahead of
  every queued audit write.

  The writing process has a bound of its own. The pool's disconnect
  cancels a statement still stepping inside the driver, ending the
  writer's transaction under it, and closes the connection once that
  statement has returned (the driver's close takes the lock the statement
  holds), so the writer is answered a closed connection instead of its own
  busy timeout and the pool opens the connection again. The pool counts
  its deadline from the checkout request, so a wait for a connection eats
  into it. The writer's pool timeout is the lock-wait bound
  (`Arca.Repo.busy_timeout_ms/0`) plus a 1 s margin, and the transaction
  is told that deadline as an absolute instant: the lock step in
  `Arca.Repo` waits for the turn and then the lock only as long as still
  fits before the pool acts, with room for the last quantum, the pause
  and the commit, and a writer that reaches the lock with less than that
  left refuses at once and touches nothing. A write that lands after its
  caller was told `:timeout` is the same row a repeat would write, which
  idempotence makes harmless.

  ## The file's holder

  Each opening of a file runs its own writers (`child_spec/1`, registered
  under the opening, `Arca.Instance.via/2`), and a write goes to the
  writers of the opening its actor, or the instance it is given, names. A
  writer binds to that opening (`Arca.Instance.bind/2`) before its write,
  so a writer that runs after its opening ended, the next activation
  included, writes nothing and is answered `:not_owner`.

  A decision is written to the file only by the opening that holds its
  lease: each write verifies that opening's slot inside its own
  transaction, first, as every host-owned write does
  (`Arca.ControlPlane.verify_member!/1`). A refusal an opening makes while
  it still waits for the lease, or after it lost it, writes nothing and is
  answered `:not_owner`, which the caller counts as a lost record. Where
  no claimant runs, there is no slot and the write goes ahead.

  ## Idempotence

  A decision is keyed by its call id. Appending the identical admission
  again is `:ok`; appending a different one under the same id is
  `:conflict` and writes nothing. `finish/4` records the completion once:
  the identical completion again is `:ok`, a different one is
  `:conflict`, and no admission under the id — or one outside the actor's
  tenant — is `:not_found`; nothing is synthesized.

  ## Tenancy

  The row's tenant and person are the actor's. A refusal made before any
  caller was established is appended under the bare instance and is the
  host's row, with neither. The tenant readers take the actor first and never answer
  a row without a tenant; the global readers are the platform admin's.
  Tenant rows go with the athanor (`Arca.TenantTables`), tenant retention
  is `Arca.Retention.Decisions`, and the host purges the rows without a
  tenant under its own claim (`purge_global/2`).
  """

  use Prima.InstanceParticipant

  import Ecto.Query

  require Arca.Repo.Errors
  require Logger
  require Prima.TestSeam

  alias Arca.Schemas.DecisionLog, as: Row
  alias Prima.Decision

  @budget_ms 500
  @default_limit 50
  @max_limit 500
  @max_search 100

  # How many writers an opening runs at once.
  @max_writers 16

  # Above the lock-wait bound, so that a writer that reaches the
  # lock with its full time left can wait the bound out and still commit.
  @lock_margin_ms 1_000

  # Beyond a worker's own bound, what its stop at shutdown allows for the
  # answer and the process's exit.
  @drain_margin_ms 1_000

  defmodule AuditFailure do
    @moduledoc """
    Why a decision was not written: `:timeout` (the budget ran out),
    `:unavailable` (the store could not answer), `:not_owner` (this
    opening does not hold the file's lease), `:capacity` (every
    writer the opening runs was busy, so none was started),
    `:storage_reserve` (the CYFR's storage reserve is depleted, so nothing
    was written), `:conflict` (the
    call id holds a different decision or completion) or `:not_found` (no
    admission under the id in the actor's tenant, for a completion).
    `stage` is the write that failed.
    """

    @enforce_keys [:kind, :stage]
    defstruct [:kind, :stage]

    @type kind ::
            :timeout
            | :unavailable
            | :not_owner
            | :capacity
            | :storage_reserve
            | :conflict
            | :not_found
    @type stage :: :append | :finish
    @type t :: %__MODULE__{kind: kind(), stage: stage()}
  end

  @type result :: :ok | {:error, AuditFailure.t()}
  @type read_refusal :: :no_athanor | :not_found | :database_error | :instance_closed

  @doc "The database waiting budget of one append or finish, in milliseconds."
  @spec budget_ms() :: pos_integer()
  def budget_ms,
    do:
      Prima.TestSeam.value(@budget_ms, fn ->
        Application.get_env(:arca, :decision_log_budget_ms, @budget_ms)
      end)

  @doc "How many writers an opening runs at once; a write past them is `:capacity`."
  @spec max_writers() :: pos_integer()
  def max_writers, do: @max_writers

  @doc """
  The writer supervisor of `instance`'s opening, registered under it
  (`Arca.Instance.via/2`): a child of `Arca.Instance` started after
  `Arca.WriteTurn`, so it stops, draining its writers, while the turn and
  the pool are still up.
  """
  @spec child_spec(Prima.Instance.t()) :: Supervisor.child_spec()
  def child_spec(%Prima.Instance{} = instance) do
    Supervisor.child_spec(
      {Task.Supervisor,
       name: Arca.Instance.via(instance, __MODULE__), max_children: @max_writers},
      id: __MODULE__
    )
  end

  @doc "How many writers `instance`'s opening runs now. For measurement and tests."
  @spec writers(Prima.Instance.t()) :: non_neg_integer()
  def writers(%Prima.Instance{} = instance) do
    case Arca.Instance.whereis(instance, __MODULE__) do
      nil -> 0
      supervisor -> DynamicSupervisor.count_children(supervisor).active
    end
  end

  @doc """
  The writes `instance`'s opening has under way, each `{:decision_write,
  pid}` naming its writer: what a close of that opening waits for. Only
  that opening's writers are counted, never another CYFR's or another
  activation's, and none once its writer supervisor has stopped.
  """
  @impl Prima.InstanceParticipant
  @spec outstanding(Prima.Instance.t()) :: [{:decision_write, pid()}]
  def outstanding(%Prima.Instance{} = instance) do
    case Arca.Instance.whereis(instance, __MODULE__) do
      nil -> []
      writers -> for pid <- Task.Supervisor.children(writers), do: {:decision_write, pid}
    end
  catch
    # The supervisor stopped between the lookup and the call: its opening
    # is stopping, and its writers with it.
    :exit, _reason -> []
  end

  # ============================================================================
  # Writes
  # ============================================================================

  @doc """
  Append the admission `decision` under the actor, or, for a refusal
  before any caller was established, under the bare instance whose
  request it refused: the host's row of that CYFR.

  `call_log:` — the attributes of an `Arca.CallLog` row that projects this
  decision, written in the same transaction; its tenant is the actor's,
  so it needs one. An identical repeat writes neither row again.

  Raises `ArgumentError` for a decision outside `Prima.Decision`'s
  vocabulary, one naming another tenant or person than the actor's, or a
  projection that is not a row.
  """
  @spec append(Prima.Actor.t() | Prima.Instance.t(), Decision.t(), keyword()) :: result()
  def append(actor_or_instance, decision, opts \\ [])

  def append(actor_or_instance, %Decision{} = decision, opts) when is_list(opts) do
    {instance, actor} = whose(actor_or_instance)
    row = admission_row!(actor, decision)
    projection = projection!(actor, Keyword.get(opts, :call_log))
    budgeted(instance, :append, fn -> write_admission(instance, row, projection) end)
  end

  @doc """
  Record how the admitted call `call_id` ended: `completion` is a
  `t:Prima.Decision.completion_record/0`, `completed_at` defaulting to now.

  `call_log:` — the completion's columns of the call's `Arca.CallLog` row
  (`status`, `duration_ms`, `routed_to`, `output`, `error`), written in
  the same transaction; the row is the call's own in the actor's tenant.

  A row outside the actor's tenant is `:not_found`, as is no row.
  """
  @spec finish(Prima.Actor.t() | Prima.Instance.t(), String.t(), map(), keyword()) :: result()
  def finish(actor_or_instance, call_id, completion, opts \\ [])

  def finish(actor_or_instance, call_id, %{} = completion, opts)
      when is_binary(call_id) and is_list(opts) do
    {instance, actor} = whose(actor_or_instance)
    record = completion_row!(completion)
    projection = completion_projection!(actor, Keyword.get(opts, :call_log))
    tenant = tenant_of(actor)

    budgeted(instance, :finish, fn ->
      write_completion(instance, tenant, call_id, record, projection)
    end)
  end

  # The opening a write goes to and the actor it is attributed to: the
  # actor's own instance, or the bare instance of a refusal made before
  # any caller, attributed to no one.
  defp whose(%Prima.Actor{instance: %Prima.Instance{} = instance} = actor), do: {instance, actor}
  defp whose(%Prima.Instance{} = instance), do: {instance, nil}

  # The admission's columns, attributed to the actor. A decision that names
  # a tenant or person is held to the actor's: attribution is the actor's
  # and never the caller's to choose.
  defp admission_row!(actor, %Decision{} = decision) do
    case Decision.validate(decision) do
      :ok -> :ok
      {:error, why} -> raise ArgumentError, "invalid decision: #{why}"
    end

    athanor_id = attributed!(:athanor_id, decision.athanor_id, actor && actor.athanor_id)
    user_id = attributed!(:user_id, decision.user_id, actor && actor.user_id)

    row = %{
      call_id: decision.call_id,
      parent_call_id: decision.parent_call_id,
      request_id: decision.request_id,
      user_id: user_id,
      athanor_id: athanor_id,
      plane: Atom.to_string(decision.plane),
      tool: decision.tool,
      action: decision.action,
      admission: Atom.to_string(decision.admission),
      refusal_class: name(decision.refusal_class),
      reason: decision.reason,
      inserted_at: DateTime.truncate(decision.inserted_at, :microsecond)
    }

    case Row.create_changeset(row) do
      %Ecto.Changeset{valid?: true} -> row
      changeset -> raise ArgumentError, "invalid decision: #{inspect(invalid(changeset))}"
    end
  end

  defp attributed!(_field, nil, actor_value), do: actor_value
  defp attributed!(_field, same, same), do: same

  defp attributed!(field, _named, _actor_value),
    do: raise(ArgumentError, "a decision's #{field} is the actor's")

  defp projection!(_actor, nil), do: nil

  defp projection!(%Prima.Actor{athanor_id: athanor_id}, %{} = attrs)
       when is_binary(athanor_id) and athanor_id != "" do
    case Arca.Schemas.CallLog.create_changeset(Map.put(attrs, :athanor_id, athanor_id)) do
      %Ecto.Changeset{valid?: true} = changeset -> changeset
      changeset -> raise ArgumentError, "invalid call_log: #{inspect(invalid(changeset))}"
    end
  end

  defp projection!(_actor, _attrs),
    do: raise(ArgumentError, "a call_log projection is filed under the actor's athanor")

  @completion_columns [:status, :duration_ms, :routed_to, :output, :error]

  defp completion_projection!(_actor, nil), do: nil

  defp completion_projection!(%Prima.Actor{athanor_id: athanor_id}, %{} = attrs)
       when is_binary(athanor_id) and athanor_id != "" do
    case Map.keys(attrs) -- @completion_columns do
      [] ->
        attrs |> Map.to_list()

      extra ->
        raise ArgumentError,
              "not completion columns of a call_log: #{Prima.LoggerContext.shape(extra)}"
    end
  end

  defp completion_projection!(_actor, _attrs),
    do: raise(ArgumentError, "a call_log projection is filed under the actor's athanor")

  defp completion_row!(completion) do
    case Decision.validate_completion(completion) do
      :ok -> :ok
      {:error, why} -> raise ArgumentError, "invalid completion: #{why}"
    end

    %{
      completion: Atom.to_string(completion.completion),
      completion_class: name(Map.get(completion, :completion_class)),
      completed_at:
        DateTime.truncate(Map.get(completion, :completed_at) || DateTime.utc_now(), :microsecond),
      duration_ms: Map.get(completion, :duration_ms)
    }
  end

  # Whose rows a completion may touch: the actor's athanor, or — for no
  # actor, or one with no athanor — the rows without one.
  defp tenant_of(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "", do: {:athanor, id}
  defp tenant_of(_actor), do: :none

  # arca:unscoped-ok the row and its projection are stamped with the actor's athanor by
  # admission_row!/2 and projection!/2, and the conflict read is the stamped athanor's
  # (call_row/2 by owner/1).
  defp write_admission(instance, row, projection) do
    {pool_ms, pool_deadline} = pool_bound()

    Arca.Repo.locking_transaction(
      fn ->
        :ok = Arca.ControlPlane.verify_member!(instance)

        case Arca.Repo.insert_all(Row, [row],
               on_conflict: :nothing,
               conflict_target: [:call_id],
               timeout: db_timeout()
             ) do
          {1, _} ->
            if projection do
              Arca.Repo.insert(projection,
                on_conflict: :nothing,
                conflict_target: :id,
                timeout: db_timeout()
              )
            end

            :ok

          {0, _} ->
            existing =
              Arca.Repo.one(call_row(owner(row), row.call_id), timeout: db_timeout())

            if same_admission?(existing, row), do: :ok, else: Arca.Repo.rollback(:conflict)
        end
      end,
      timeout: pool_ms,
      pool_deadline: pool_deadline,
      write_turn: :audit
    )
  end

  # The row is the call's own inside the tenant the completion names: an
  # athanor's, or the host's rows without one.
  # arca:unscoped-ok every read and write is of the tenant's own rows: the decision row by
  # call_row/2, its call log row by project_completion/4's athanor and call id.
  defp write_completion(instance, tenant, call_id, record, projection) do
    {pool_ms, pool_deadline} = pool_bound()

    Arca.Repo.locking_transaction(
      fn ->
        :ok = Arca.ControlPlane.verify_member!(instance)

        case Arca.Repo.one(call_row(tenant, call_id), timeout: db_timeout()) do
          nil ->
            Arca.Repo.rollback(:not_found)

          %Row{completion: nil} ->
            case Arca.Repo.update_all(
                   where(call_row(tenant, call_id), [r], is_nil(r.completion)),
                   [set: Map.to_list(record)],
                   timeout: db_timeout()
                 ) do
              {1, _} ->
                project_completion(tenant, call_id, projection)

              # Another finish landed between the read and the write.
              {0, _} ->
                same_or_conflict(tenant, call_id, record)
            end

          %Row{} = row ->
            if same_completion?(row, record), do: :ok, else: Arca.Repo.rollback(:conflict)
        end
      end,
      timeout: pool_ms,
      pool_deadline: pool_deadline,
      write_turn: :audit
    )
  end

  defp same_or_conflict(tenant, call_id, record) do
    row = Arca.Repo.one(call_row(tenant, call_id), timeout: db_timeout())
    if same_completion?(row, record), do: :ok, else: Arca.Repo.rollback(:conflict)
  end

  # The tenant an admission row was stamped with, read back as stored, so a
  # replay looks for the row exactly where the first write put it.
  defp owner(row) do
    case row.athanor_id do
      nil -> :none
      athanor_id -> {:athanor, athanor_id}
    end
  end

  defp call_row({:athanor, athanor_id}, call_id),
    do: from(r in Row, where: r.call_id == ^call_id and r.athanor_id == ^athanor_id)

  # The host's own rows, which carry no tenant: a completion recorded with
  # no actor reaches only rows without an athanor.
  defp call_row(:none, call_id),
    do: from(r in Row, where: r.call_id == ^call_id and is_nil(r.athanor_id))

  defp project_completion(_tenant, _call_id, nil), do: :ok

  defp project_completion({:athanor, athanor_id}, call_id, set) do
    Arca.Repo.update_all(
      from(l in Arca.Schemas.CallLog, where: l.id == ^call_id and l.athanor_id == ^athanor_id),
      [set: set],
      timeout: db_timeout()
    )

    :ok
  end

  defp same_admission?(%Row{} = existing, row) do
    Enum.all?(Row.admission_fields(), fn
      :inserted_at -> DateTime.compare(existing.inserted_at, row.inserted_at) == :eq
      field -> Map.fetch!(existing, field) == Map.fetch!(row, field)
    end)
  end

  defp same_admission?(nil, _row), do: false

  # A completion is its outcome, class and duration; `completed_at` is when
  # it was first recorded.
  defp same_completion?(%Row{} = row, record) do
    row.completion == record.completion and row.completion_class == record.completion_class and
      row.duration_ms == record.duration_ms
  end

  defp same_completion?(nil, _record), do: false

  # ============================================================================
  # The budget
  # ============================================================================

  # Run `write` in a worker of the writer supervisor under one deadline, and
  # wait for it no longer than that. The answer comes back on an alias that
  # is dropped when the caller stops waiting, so an answer sent after that
  # is never delivered; one that lands between the timeout and the unalias
  # stays in the caller's mailbox as a single `{alias, answer}` message,
  # which a request process tolerates. The worker is not linked to the
  # caller: the caller's death does not stop a write already under way, and
  # the write's crash is an answer. No worker free is `:capacity` at once.
  defp budgeted(instance, stage, write) do
    if Arca.StorageReserve.depleted?(instance),
      do: {:error, failure(stage, :storage_reserve)},
      else: write_budgeted(instance, stage, write)
  end

  defp write_budgeted(instance, stage, write) do
    deadline = System.monotonic_time(:millisecond) + budget_ms()
    reply = Process.alias([:reply])

    case start_writer(instance, fn ->
           send(reply, {reply, attempt(instance, stage, write, deadline)})
         end) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)

        receive do
          {^reply, answer} ->
            Process.demonitor(monitor, [:flush])
            answer(stage, answer)

          {:DOWN, ^monitor, :process, ^pid, _reason} ->
            Process.unalias(reply)
            {:error, failure(stage, :unavailable)}
        after
          left(deadline) ->
            Process.unalias(reply)
            Process.demonitor(monitor, [:flush])
            {:error, failure(stage, :timeout)}
        end

      {:error, kind} ->
        Process.unalias(reply)
        {:error, failure(stage, kind)}
    end
  end

  # The task supervisor gives the worker the caller's `$callers`, through
  # which the sandbox finds its owner. The worker traps exits so that the
  # supervisor's stop at shutdown waits for its write rather than cutting
  # it off mid-statement; the stop's bound covers the writer's own. The
  # writers are the opening's own: with none of that activation running,
  # it is not open here and nothing is started.
  defp start_writer(instance, fun) do
    worker = fn ->
      Process.flag(:trap_exit, true)
      fun.()
    end

    case Arca.Instance.whereis(instance, __MODULE__) do
      nil ->
        {:error, :not_owner}

      writers ->
        case Task.Supervisor.start_child(writers, worker,
               restart: :temporary,
               shutdown: drain_ms()
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, :max_children} -> {:error, :capacity}
          {:error, _reason} -> {:error, :unavailable}
        end
    end
  catch
    # The supervisor stopped as it was asked: its opening is stopping.
    :exit, _reason -> {:error, :unavailable}
  end

  # How long a worker is given to finish at shutdown: its pool timeout, which
  # bounds its wait for a connection, its turn, the lock and the commit,
  # with a margin for the answer.
  defp drain_ms, do: db_timeout() + @drain_margin_ms

  defp answer(_stage, {:ok, :ok}), do: :ok
  defp answer(stage, {:error, kind}) when is_atom(kind), do: {:error, failure(stage, kind)}

  # The writer binds to the opening it was handed before its write: one
  # whose activation has ended, the next one's included, is not open to it,
  # and its write is the lost holder's `:not_owner`, checking nothing out.
  defp attempt(instance, stage, write, deadline) do
    # A writer that starts past its deadline asks the pool for nothing.
    if left(deadline) == 0 do
      {:error, :timeout}
    else
      case Arca.Instance.bind(instance, write) do
        {:ok, :ok} = ok -> ok
        {:error, :instance_closed} -> {:error, :not_owner}
        {:error, kind} when kind in [:conflict, :not_found, :not_owner] -> {:error, kind}
        {:error, :rollback} -> rolled_back(stage, deadline)
      end
    end
  rescue
    e in DBConnection.ConnectionError ->
      kind = if timed_out?(e, deadline), do: :timeout, else: :unavailable
      logged(stage, kind, e)

    e in Arca.Repo.BusyTimeoutError ->
      logged(stage, :timeout, e)

    e in Arca.WriteTurn.CapacityError ->
      logged(stage, :capacity, e)

    e in Arca.Repo.Errors.db_errors() ->
      logged(stage, :unavailable, e)
  catch
    :exit, reason ->
      # Its shape only: an exit reason can carry a connection's state.
      Prima.LoggerContext.unexpected(__MODULE__, reason, :warning)
      {:error, :unavailable}
  end

  # A connection error after the deadline is the deadline's: the pool
  # closes a connection its holder kept past it.
  defp timed_out?(%DBConnection.ConnectionError{reason: :queue_timeout}, _deadline), do: true

  defp timed_out?(%DBConnection.ConnectionError{}, deadline),
    do: System.monotonic_time(:millisecond) >= deadline

  # The write asks for no rollback but these three, so `{:error, :rollback}` is
  # the transaction's own: the pool took the connection back after the
  # statements answered and before the commit, and nothing committed. Past
  # the deadline it is the deadline's, as a connection error is.
  defp rolled_back(stage, deadline) do
    kind = if System.monotonic_time(:millisecond) >= deadline, do: :timeout, else: :unavailable
    Logger.warning("[Arca.DecisionLog] #{stage} #{kind}: the transaction rolled back")
    {:error, kind}
  end

  # The exception's module only: a driver's message can carry a statement.
  defp logged(stage, kind, exception) do
    Logger.warning("[Arca.DecisionLog] #{stage} #{kind}: #{inspect(exception.__struct__)}")

    {:error, kind}
  end

  defp failure(stage, kind), do: %AuditFailure{kind: kind, stage: stage}

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The writer's pool timeout. The pool should not act while the writer's
  # statement is still stepping inside the driver: its disconnect cancels
  # that statement and closes the connection once it returns, so the
  # writer is answered a closed connection instead of its own busy timeout
  # and the pool opens the connection again. The pool counts
  # its deadline from the checkout request, so a wait for the connection
  # eats into it: the timeout is the lock-wait bound plus a margin (never
  # `:infinity`, which would unbound the wait for a connection as well), and
  # the transaction is told the absolute deadline (`:pool_deadline`), so
  # `Arca.Repo`'s lock step cuts its wait to what still fits before the pool
  # acts and refuses at once when nothing does. The caller's wait is the
  # budget.
  defp db_timeout, do: Arca.Repo.busy_timeout_ms() + @lock_margin_ms

  # The pool timeout and the absolute instant it names, taken just before
  # the checkout request so the two agree.
  defp pool_bound do
    pool_ms = db_timeout()
    {pool_ms, System.monotonic_time(:millisecond) + pool_ms}
  end

  # ============================================================================
  # Tenant readers
  # ============================================================================

  @doc """
  The actor's tenant's decision under `call_id`. A decision without a
  tenant is never one of them.
  """
  @spec get(Prima.Actor.t(), String.t()) :: {:ok, Decision.t()} | {:error, read_refusal()}
  def get(%Prima.Actor{athanor_id: id} = actor, call_id)
      when is_binary(id) and id != "" and is_binary(call_id) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.get", fn ->
      from(r in Row, where: r.call_id == ^call_id)
      |> Arca.QueryHelpers.where_tenant(actor)
      |> Arca.Repo.one()
      |> found()
    end)
  end

  def get(%Prima.Actor{}, call_id) when is_binary(call_id), do: {:error, :no_athanor}

  @doc """
  The actor's tenant's decisions, newest first. Options: `:limit`
  (default #{@default_limit}, at most #{@max_limit}), `:request_id`,
  `:admission`, `:refusal_class`, `:tool`, `:user_id` and `:since`;
  `:completion`, how the admitted work ended; `:except_class`, refusal
  classes, for the rows whose work ended in none of them; `:before`,
  `{inserted_at, call_id}` of a row, for the rows older than it in this
  order (the next page of a list read newest first); `:search`, a text the
  row's operation
  (`tool.action`), refusal class, completion class or refusal sentence holds,
  case ignored, at most #{@max_search} characters of it read, or the id its
  request or the row itself begins with; `:doors`, for the calls that came
  in by one of those doors (its call row's `via`, which each decision
  answers as `via`); and
  `:hide`, a list of `%{doors: [String.t()], prefixes: [String.t()],
  operations: [String.t()]}`, which leaves out every call admitted on the
  external plane, and not ended failed, that came in by one of a rule's
  `doors` (its call row's `via`) and whose tool begins with one of that
  rule's `prefixes` or whose `tool.action` is one of its `operations`. A
  call with no call row came in by no door a rule names, and stays.
  """
  @spec list(Prima.Actor.t(), keyword()) ::
          {:ok, [Decision.t()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def list(actor, opts \\ [])

  def list(%Prima.Actor{athanor_id: id} = actor, opts)
      when is_binary(id) and id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.list", fn ->
      rows =
        Row
        |> Arca.QueryHelpers.where_tenant(actor)
        |> doored()
        |> filtered(opts)
        |> order_by([r], desc: r.inserted_at, desc: r.call_id)
        |> limit(^limit(opts))
        |> select([r, door: c], {r, c.via})
        |> Arca.Repo.all()

      {:ok, Enum.map(rows, fn {row, via} -> %{to_decision(row) | via: via} end)}
    end)
  end

  def list(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :no_athanor}

  @doc """
  How many of the actor's tenant's decisions `list/2`'s filters `opts`
  hold, all of them and not only a page.
  """
  @spec count(Prima.Actor.t(), keyword()) ::
          {:ok, non_neg_integer()}
          | {:error, :no_athanor | :database_error | :instance_closed}
  def count(actor, opts \\ [])

  def count(%Prima.Actor{athanor_id: id} = actor, opts)
      when is_binary(id) and id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.count", fn ->
      {:ok,
       Row
       |> Arca.QueryHelpers.where_tenant(actor)
       |> doored()
       |> filtered(opts)
       |> Arca.Repo.aggregate(:count)}
    end)
  end

  def count(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :no_athanor}

  @doc """
  Every decision of the actor's tenant made under the ingress request
  `request_id` — a chain's calls — oldest first.
  """
  @spec correlate(Prima.Actor.t(), String.t()) ::
          {:ok, [Decision.t()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def correlate(%Prima.Actor{athanor_id: id} = actor, request_id)
      when is_binary(id) and id != "" and is_binary(request_id) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.correlate", fn ->
      rows =
        from(r in Row,
          where: r.request_id == ^request_id,
          order_by: [asc: r.inserted_at, asc: r.call_id],
          limit: ^@max_limit
        )
        |> Arca.QueryHelpers.where_tenant(actor)
        |> Arca.Repo.all()

      {:ok, Enum.map(rows, &to_decision/1)}
    end)
  end

  def correlate(%Prima.Actor{}, request_id) when is_binary(request_id), do: {:error, :no_athanor}

  @doc """
  The ids of the actor's tenant's decisions, among those of the request
  (`request_id:`) or of the one call (`call_id:`) named, whose call row is
  gone, oldest first. Every decision a tenant holds was written with its
  row (`append/3`), so one without it had its row deleted.
  """
  @spec without_row(Prima.Actor.t(), [{:request_id | :call_id, String.t()}]) ::
          {:ok, [String.t()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def without_row(%Prima.Actor{athanor_id: id} = actor, [{by, named}])
      when is_binary(id) and id != "" and by in [:request_id, :call_id] and is_binary(named) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.without_row", fn ->
      ids =
        from(r in Row,
          left_join: c in Arca.Schemas.CallLog,
          on: c.id == r.call_id and c.athanor_id == r.athanor_id,
          where: field(r, ^by) == ^named and is_nil(c.id),
          order_by: [asc: r.inserted_at, asc: r.call_id],
          limit: ^@max_limit,
          select: r.call_id
        )
        |> Arca.QueryHelpers.where_tenant(actor)
        |> Arca.Repo.all()

      {:ok, ids}
    end)
  end

  def without_row(%Prima.Actor{}, [{_by, _named}]), do: {:error, :no_athanor}

  # ============================================================================
  # Global readers — the platform admin's, over the host's own rows
  # ============================================================================

  # A platform administrator holds a capability over the instance
  # (`ARCHITECTURE.md` §5.1): the rows these read are the host's own,
  # the decisions made before any athanor was resolved, and never an
  # athanor's. An athanor's decisions are its person's (`list/2`, `get/2`),
  # an administrator's only in their own athanor.

  @doc """
  The host's own decision under `call_id`: a row no athanor holds. The
  actor must be a platform admin (`:forbidden` otherwise); an athanor's
  decision is `:not_found` here, as a missing one is.
  """
  @spec get_global(Prima.Actor.t(), String.t()) ::
          {:ok, Decision.t()}
          | {:error, :forbidden | :not_found | :database_error | :instance_closed}
  # arca:unscoped-ok platform-admin audit read of the host's own rows, which name no athanor
  def get_global(%Prima.Actor{platform_admin: true} = actor, call_id) when is_binary(call_id) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.get_global", fn ->
      from(r in Row, where: r.call_id == ^call_id)
      |> host_rows()
      |> Arca.Repo.one()
      |> found()
    end)
  end

  def get_global(%Prima.Actor{}, call_id) when is_binary(call_id), do: {:error, :forbidden}

  @doc """
  The host's own decisions, newest first: the rows no athanor holds. The
  actor must be a platform admin (`:forbidden` otherwise). Options are
  `list/2`'s.
  """
  @spec list_global(Prima.Actor.t(), keyword()) ::
          {:ok, [Decision.t()]} | {:error, :forbidden | :database_error | :instance_closed}
  def list_global(actor, opts \\ [])

  # arca:unscoped-ok platform-admin audit read of the host's own rows, which name no athanor
  def list_global(%Prima.Actor{platform_admin: true} = actor, opts) when is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.list_global", fn ->
      rows =
        Row
        |> host_rows()
        |> doored()
        |> filtered(opts)
        |> order_by([r], desc: r.inserted_at, desc: r.call_id)
        |> limit(^limit(opts))
        |> Arca.Repo.all()

      {:ok, Enum.map(rows, &to_decision/1)}
    end)
  end

  def list_global(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :forbidden}

  defp host_rows(query), do: where(query, [r], is_nil(r.athanor_id))

  # Each decision beside its call's own row, which keeps the door the call
  # came in by (`call_logs.via`, written with the decision under its call
  # id), read in the decision's own tenant.
  defp doored(query) do
    join(query, :left, [r], c in Arca.Schemas.CallLog,
      as: :door,
      on: c.id == r.call_id and c.athanor_id == r.athanor_id
    )
  end

  defp filtered(query, opts) do
    Enum.reduce(opts, query, fn
      {:request_id, v}, q when is_binary(v) -> where(q, [r], r.request_id == ^v)
      {:admission, v}, q when is_atom(v) -> where(q, [r], r.admission == ^name(v))
      {:completion, v}, q when is_atom(v) -> where(q, [r], r.completion == ^name(v))
      {:except_class, v}, q when is_list(v) -> except_class(q, v)
      {:refusal_class, v}, q when is_atom(v) -> where(q, [r], r.refusal_class == ^name(v))
      {:tool, v}, q when is_binary(v) -> where(q, [r], r.tool == ^v)
      {:user_id, v}, q when is_binary(v) -> where(q, [r], r.user_id == ^v)
      {:since, %DateTime{} = v}, q -> where(q, [r], r.inserted_at >= ^v)
      {:before, {%DateTime{} = at, id}}, q when is_binary(id) -> older(q, at, id)
      {:search, v}, q when is_binary(v) -> searched(q, v)
      {:doors, [_ | _] = v}, q -> where(q, [door: c], c.via in ^v)
      {:hide, [_ | _] = v}, q -> hidden(q, v)
      _other, q -> q
    end)
  end

  # Every row but one whose work ended in one of `classes`; a row with no
  # completion class, its work unfinished or done, stays.
  defp except_class(q, classes) do
    names = Enum.map(classes, &name/1)
    where(q, [r], is_nil(r.completion_class) or r.completion_class not in ^names)
  end

  # The rows after `{at, id}` in the list's order, newest first.
  defp older(q, at, id),
    do: where(q, [r], r.inserted_at < ^at or (r.inserted_at == ^at and r.call_id < ^id))

  # A text the row's words hold, case ignored: its wildcards are matched
  # as themselves.
  defp searched(q, text) do
    case text |> String.trim() |> String.slice(0, @max_search) do
      "" ->
        q

      text ->
        pattern = "%" <> escape_like(String.downcase(text)) <> "%"

        where(
          q,
          [r],
          fragment(
            "lower(? || '.' || coalesce(?, '')) LIKE ? ESCAPE '\\'",
            r.tool,
            r.action,
            ^pattern
          ) or
            fragment("lower(?) LIKE ? ESCAPE '\\'", r.refusal_class, ^pattern) or
            fragment("lower(?) LIKE ? ESCAPE '\\'", r.completion_class, ^pattern) or
            fragment("lower(?) LIKE ? ESCAPE '\\'", r.reason, ^pattern) or
            fragment("? LIKE ? ESCAPE '\\'", r.request_id, ^identified(text)) or
            fragment("? LIKE ? ESCAPE '\\'", r.call_id, ^identified(text))
        )
    end
  end

  # The ids a text names: those it begins, an ellipsis a page cut one short
  # with aside. A text that is no id's beginning names none, an id's bare
  # prefix among them, which every id has.
  defp identified(text) do
    id = text |> String.downcase() |> String.trim_trailing("…")
    if id =~ ~r/\A(req|call)_[0-9a-f][0-9a-f-]*\z/, do: escape_like(id) <> "%", else: ""
  end

  defp escape_like(text),
    do: String.replace(text, ["\\", "%", "_"], fn char -> "\\" <> char end)

  # Calls admitted on the external plane that a rule of `hide` names, by
  # the door they came in by and their tool or operation, are left out; a
  # refusal, a call that failed and a call a run made stay, and so does a
  # call that came in by another door, whatever it read.
  defp hidden(q, rules) when is_list(rules) do
    named =
      Enum.reduce(rules, dynamic(false), fn
        %{doors: doors, prefixes: prefixes, operations: operations}, acc
        when is_list(doors) and is_list(prefixes) and is_list(operations) ->
          tools =
            Enum.reduce(prefixes, dynamic(false), fn prefix, tools ->
              pattern = escape_like(prefix) <> "%"
              dynamic([r], ^tools or fragment("? LIKE ? ESCAPE '\\'", r.tool, ^pattern))
            end)

          dynamic(
            [r, door: c],
            ^acc or
              (fragment("coalesce(?, '')", c.via) in ^doors and
                 (^tools or
                    fragment("(? || '.' || coalesce(?, ''))", r.tool, r.action) in ^operations))
          )
      end)

    kept =
      dynamic(
        [r],
        not (r.admission == "admitted" and r.plane == "external" and
               (is_nil(r.completion) or r.completion != "failed") and ^named)
      )

    where(q, ^kept)
  end

  defp limit(opts) do
    case Keyword.get(opts, :limit, @default_limit) do
      n when is_integer(n) and n > 0 -> min(n, @max_limit)
      _ -> @default_limit
    end
  end

  defp found(nil), do: {:error, :not_found}
  defp found(%Row{} = row), do: {:ok, to_decision(row)}

  # ============================================================================
  # Retention
  # ============================================================================

  @doc """
  Delete one athanor's decisions made before `cutoff` (`:athanor_id`
  required) from `instance`'s file: the tenant kind's cleanup
  (`Arca.Retention.Decisions`).
  """
  @spec delete_before(Prima.Instance.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def delete_before(%Prima.Instance{} = instance, %DateTime{} = cutoff, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "DecisionLog.delete_before", fn ->
      {count, _} =
        Row
        |> Arca.QueryHelpers.where_athanor(athanor_id)
        |> Arca.QueryHelpers.where_before(:inserted_at, cutoff)
        |> Arca.Repo.delete_all()

      {:ok, count}
    end)
  end

  @doc "How many rows `delete_before/3` would remove — the dry-run count."
  @spec count_before(Prima.Instance.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def count_before(%Prima.Instance{} = instance, %DateTime{} = cutoff, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "DecisionLog.count_before", fn ->
      count =
        Row
        |> Arca.QueryHelpers.where_athanor(athanor_id)
        |> Arca.QueryHelpers.where_before(:inserted_at, cutoff)
        |> Arca.Repo.aggregate(:count)

      {:ok, count}
    end)
  end

  @doc """
  Delete the host's decisions — the rows without a tenant — made before
  `cutoff`. The host's responsibility under its held retention claim
  (`Cyfr.Boundaries.system_responsibilities/0`), so only the platform
  system actor (`Prima.Actor.system/1`) may; any other is `:forbidden`
  before any query. Never touches a tenant's row.
  """
  @spec purge_global(Prima.Actor.t(), DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, :forbidden | :database_error | :instance_closed}
  # arca:unscoped-ok the host's own decision rows, which carry no tenant,
  # purged under its held retention claim (Cyfr.Boundaries.system_responsibilities/0)
  def purge_global(
        %Prima.Actor{system: true, scope: :platform, athanor_id: nil} = actor,
        %DateTime{} = cutoff
      ) do
    Arca.Repo.Errors.on_file(actor, "DecisionLog.purge_global", fn ->
      {count, _} =
        from(r in Row, where: is_nil(r.athanor_id))
        |> Arca.QueryHelpers.where_before(:inserted_at, cutoff)
        |> Arca.Repo.delete_all()

      {:ok, count}
    end)
  end

  def purge_global(%Prima.Actor{}, %DateTime{}), do: {:error, :forbidden}

  # ============================================================================
  # Rows
  # ============================================================================

  defp to_decision(%Row{} = r) do
    %Decision{
      call_id: r.call_id,
      parent_call_id: r.parent_call_id,
      request_id: r.request_id,
      user_id: r.user_id,
      athanor_id: r.athanor_id,
      plane: known(r.plane, Decision.planes()),
      tool: r.tool,
      action: r.action,
      inserted_at: r.inserted_at,
      admission: known(r.admission, Decision.admissions()),
      refusal_class: class(r.refusal_class),
      reason: r.reason,
      completion: known(r.completion, Decision.completions()),
      completion_class: class(r.completion_class),
      completed_at: r.completed_at,
      duration_ms: r.duration_ms
    }
  end

  defp known(nil, _vocabulary), do: nil
  defp known(name, vocabulary), do: Enum.find(vocabulary, &(Atom.to_string(&1) == name))

  # A stored class outside the table reads as the table's own fallback.
  defp class(nil), do: nil
  defp class(name), do: known(name, Prima.Refusal.classes()) || :internal

  defp name(nil), do: nil
  defp name(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp invalid(changeset), do: Arca.Data.invalid(changeset)
end
