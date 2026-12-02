# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ExecutionStanding do
  @moduledoc """
  The rows an admitted execution's grant (`Prima.ExecutionGrant`) is held
  to, and the one contract every execution write that admits, renews,
  resumes, recovers or ends work runs under.

  ## The athanor row

  `current/2` reads an athanor's standing and `locked/2` reads it inside
  the caller's transaction, each as the plain map
  `Arca.SecurityTransitions.Projection.athanor/1` answers (nil when there
  is no row). Nothing is decided here: the identity domain alone reads
  these rows and decides whether a grant still stands
  (`Sanctum.ExecutionStanding`).

  ## The fenced write

  An execution write that must hold a grant takes `grant:` — a
  `Prima.ExecutionGrant` or `:stored`, the stamp its attempt row carries —
  and `verify:`, the caller's check over that grant, which answers `:ok`
  or `{:error, reason}`. The write calls `verify` first in its locking
  transaction, before it locks any execution or attempt row, and matches
  the grant's generation against the attempt row's own
  `athanor_generation` once it holds that row. A write missing either
  input is refused `{:error, :missing_grant}`, and a stamp that does not
  match refuses the write as `:not_standing`.

  The lock order extends the standing transitions'
  (`Arca.SecurityTransitions`): the athanor `verify` locks, then execution
  rows, then attempt rows by id, then the write intents of those attempts.
  A write never holds an attempt row and then asks for its athanor's.
  Every locking transaction holds the database's one write lock from its
  start, so an archive serializes against each execution write: the write
  either commits first, and the archive retires what it admitted, or
  waits and reads the archive's result. A read-only host effect verifies
  in `Arca.Repo.read_transaction/1`, which reads a snapshot rather than
  taking the write lock.

  ## The retired scan

  `retired_attempts/3` pages, by attempt id, through the open attempts
  whose stored generation no longer matches their athanor's active
  standing, for the sweep that cancels them (`Opus.Sweeper`).
  It answers identifiers and stored stamps only.
  """

  import Ecto.Query

  alias Arca.Schemas.{Athanor, ExecutionAttempt}
  alias Arca.SecurityTransitions.Projection

  @typedoc "The caller's check over a grant, asked inside the write's transaction."
  @type verify :: (Prima.ExecutionGrant.t() -> :ok | {:error, term()})

  @typedoc "An attempt the retired scan found: execution, attempt, athanor and stored generation."
  @type retired :: {String.t(), String.t(), String.t(), pos_integer()}

  @doc """
  The athanor `athanor_id`'s standing row, read without a lock: `{:ok, row}`
  (nil when there is no such athanor) or `{:error, :database_error}`. The
  actor must be in that athanor.
  """
  @spec current(Prima.Actor.t(), String.t()) ::
          {:ok, map() | nil} | {:error, :database_error | :cross_tenant | :instance_closed}
  def current(%Prima.Actor{athanor_id: athanor_id} = actor, athanor_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.ExecutionStanding.current", fn ->
      {:ok, Projection.athanor(Arca.Repo.one(athanor(athanor_id)))}
    end)
  end

  def current(%Prima.Actor{}, _athanor_id), do: {:error, :cross_tenant}

  @doc """
  The athanor `athanor_id`'s standing row, as the caller's transaction
  holds it until it ends: a locking transaction's write lock keeps every
  other writer out, and a read transaction reads its snapshot.
  `{:ok, row}` (nil when there is no such athanor)
  or `{:error, :database_error}`. Runs only inside a caller's transaction
  (`Arca.Repo.locking_transaction/2`, or `Arca.Repo.read_transaction/1`
  for a read-only effect), and raises outside one.
  """
  @spec locked(Prima.Actor.t(), String.t()) ::
          {:ok, map() | nil} | {:error, :database_error | :cross_tenant}
  def locked(%Prima.Actor{athanor_id: athanor_id} = actor, athanor_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.bound!(actor)

    unless Arca.Repo.in_transaction?() do
      raise ArgumentError, "Arca.ExecutionStanding.locked/2 runs inside a transaction"
    end

    Arca.Repo.Errors.with_db_rescue("Arca.ExecutionStanding.locked", fn ->
      row = athanor_id |> athanor() |> Arca.Repo.one()
      {:ok, Projection.athanor(row)}
    end)
  end

  def locked(%Prima.Actor{}, _athanor_id), do: {:error, :cross_tenant}

  defp athanor(athanor_id), do: from(a in Athanor, where: a.id == ^athanor_id)

  @doc """
  Up to `limit` open attempts — `running` or `paused`, and their
  execution's current one — whose stored generation no longer matches
  their athanor's active standing (an athanor archived, reopened since, or
  gone), with attempt ids after `cursor` (nil for the first page), in
  attempt-id order. The server's own actor only.
  """
  @spec retired_attempts(Prima.Actor.t(), String.t() | nil, pos_integer()) ::
          {:ok, [retired()]} | {:error, :database_error | :cross_tenant | :instance_closed}
  # arca:unscoped-ok the retired scan is a system responsibility across every
  # athanor: its caller is the sweep, and it answers identifiers and stamps only.
  def retired_attempts(%Prima.Actor{scope: :platform, system: true} = actor, cursor, limit)
      when (is_nil(cursor) or is_binary(cursor)) and is_integer(limit) and limit > 0 do
    Arca.Repo.Errors.on_file(actor, "Arca.ExecutionStanding.retired_attempts", fn ->
      {:ok, Arca.Repo.all(retired_page(cursor, limit))}
    end)
  end

  def retired_attempts(%Prima.Actor{}, _cursor, _limit), do: {:error, :cross_tenant}

  defp retired_page(cursor, limit) do
    query =
      from(a in ExecutionAttempt,
        join: e in Arca.Schemas.Execution,
        on: e.id == a.execution_id and e.current_attempt == a.attempt,
        left_join: t in Athanor,
        on: t.id == a.athanor_id,
        where:
          a.state in ^Prima.ExecutionState.open_attempt_states() and
            e.status in ^Prima.ExecutionState.open_statuses(),
        where:
          is_nil(t.id) or t.status != "active" or
            t.security_generation != a.athanor_generation,
        order_by: [asc: a.attempt],
        limit: ^limit,
        select: {a.execution_id, a.attempt, a.athanor_id, a.athanor_generation}
      )

    if is_nil(cursor), do: query, else: where(query, [a], a.attempt > ^cursor)
  end

  # ---------------------------------------------------------------------------
  # The fenced write
  # ---------------------------------------------------------------------------

  @doc false
  # The grant and check a fenced write was handed: `stored` resolves
  # `grant: :stored` (nil when there is no such attempt, which the write
  # then refuses as it refuses a row it cannot find). Missing either input
  # is `{:error, :missing_grant}`; a malformed grant is the same.
  @spec inputs(keyword() | map(), (-> Prima.ExecutionGrant.t() | nil)) ::
          {:ok, Prima.ExecutionGrant.t() | nil, verify()} | {:error, :missing_grant}
  def inputs(opts, stored) when is_function(stored, 0) do
    get = fn key -> if is_map(opts), do: Map.get(opts, key), else: Keyword.get(opts, key) end

    case {get.(:grant), get.(:verify)} do
      {:stored, verify} when is_function(verify, 1) ->
        {:ok, stored.(), verify}

      {%Prima.ExecutionGrant{} = grant, verify} when is_function(verify, 1) ->
        if Prima.ExecutionGrant.valid?(grant),
          do: {:ok, grant, verify},
          else: {:error, :missing_grant}

      _missing ->
        {:error, :missing_grant}
    end
  end

  @doc false
  @spec verify!(Prima.ExecutionGrant.t(), verify()) :: :ok
  # Ask the caller's check over `grant`, first in the caller's locking
  # transaction; a refusal rolls it back with its reason.
  # arca:db-raise-ok a transaction step: its callers rescue around the transaction.
  def verify!(%Prima.ExecutionGrant{} = grant, verify) when is_function(verify, 1) do
    case verify.(grant) do
      :ok -> :ok
      {:error, reason} -> Arca.Repo.rollback(reason)
    end
  end

  @doc false
  @spec stored(Prima.Actor.t() | :any, String.t()) :: Prima.ExecutionGrant.t() | nil
  # The stamp attempt `attempt` of an execution carries, read without a
  # lock — the input a `grant: :stored` write verifies before it locks the
  # row and matches the stamp again. Read in the actor's athanor, or by id
  # alone (`:any`) for the sweeps and a runner's own attempt, whose ids
  # come from trusted runtime state; the stamp names its own athanor
  # either way.
  # arca:db-raise-ok called inside its caller's rescue.
  def stored(%Prima.Actor{athanor_id: athanor_id} = actor, attempt)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(attempt) do
    Arca.Repo.Errors.bound!(actor)

    from(a in ExecutionAttempt,
      join: e in Arca.Schemas.Execution,
      on: e.id == a.execution_id and e.athanor_id == a.athanor_id,
      where: a.athanor_id == ^athanor_id and a.attempt == ^attempt,
      select: {a.athanor_id, a.athanor_generation}
    )
    |> Arca.Repo.one()
    |> grant()
  end

  # arca:unscoped-ok by attempt id alone, for the sweeps and a runner's own
  # attempt, whose ids come from trusted runtime state, never a request.
  # arca:db-raise-ok called inside its caller's rescue.
  def stored(:any, attempt) when is_binary(attempt) do
    Arca.Repo.Errors.bound!()

    from(a in ExecutionAttempt,
      join: e in Arca.Schemas.Execution,
      on: e.id == a.execution_id and e.athanor_id == a.athanor_id,
      where: a.attempt == ^attempt,
      select: {a.athanor_id, a.athanor_generation}
    )
    |> Arca.Repo.one()
    |> grant()
  end

  @doc false
  @spec stored_of_execution(Prima.Actor.t(), String.t()) :: Prima.ExecutionGrant.t() | nil
  # The stamp the current attempt of `execution_id` carries, read without
  # a lock: the grant a child of it, or a successor of it, inherits.
  # arca:db-raise-ok called inside its caller's rescue.
  def stored_of_execution(%Prima.Actor{athanor_id: athanor_id} = actor, execution_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(execution_id) do
    Arca.Repo.Errors.bound!(actor)

    from(a in ExecutionAttempt,
      join: e in Arca.Schemas.Execution,
      on: e.id == a.execution_id and e.current_attempt == a.attempt,
      where: a.athanor_id == ^athanor_id and e.athanor_id == ^athanor_id,
      where: e.id == ^execution_id,
      select: {a.athanor_id, a.athanor_generation}
    )
    |> Arca.Repo.one()
    |> grant()
  end

  defp grant({athanor_id, generation}) do
    case Prima.ExecutionGrant.new(athanor_id, generation) do
      {:ok, grant} -> grant
      {:error, :invalid_grant} -> nil
    end
  end

  defp grant(nil), do: nil
end
