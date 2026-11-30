# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.BudgetReservations do
  @moduledoc """
  The `budget_reservations` and `budget_charges` rows: a root's
  invocation capacity and the holds against it.

  A charge is identified by the dispatch that made it, so a retry of the
  same dispatch is one charge: the row is inserted first (a conflict is
  the retry and changes nothing), and only a fresh row increments the
  reservation under its cap — an atomic row update, refused when the cap
  is full. A charge is bound to its authorizing attempt, which must own
  its execution, and names the child that will consume the capacity.

  Holds are deadlines, not ages: a charge must be admitted by `admit_by`
  (`admit_hold!/3` is the barrier admission runs), and a charge with no
  holder is reclaimable past `holder_deadline`. Both deadlines are
  written, checked and swept on the cell's clock
  (`Arca.ServerMetaStorage.now!/0`), each from a window the caller names,
  so members whose own clocks disagree with the database's agree on
  whether a hold stands.
  `sweep/1` reclaims by conditional writes on the same rows admission
  updates, so either side of a race sees the other's commit.

  ## Tenancy

  Every function takes the `Prima.Actor` first and matches it in its
  head, so the athanor comes from the caller and never from an argument.
  An actor whose athanor is nil or the empty string is refused before any
  query — `{:error, :no_athanor}` from an entry point, a raise from a `!`
  function inside a caller's transaction.
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{BudgetCharge, BudgetReservation, ExecutionAttempt}

  @admission_window_seconds 60

  @type charge :: %{
          id: String.t(),
          attempt: String.t(),
          generation: non_neg_integer(),
          holder_execution_id: String.t() | nil
        }

  @doc "How long a charged dispatch has to reach admission, in seconds."
  def admission_window_seconds, do: @admission_window_seconds

  @doc """
  Mint the reservation of a root execution inside the caller's
  admission transaction.
  """
  @spec mint!(Prima.Actor.t(), String.t(), String.t(), pos_integer()) :: BudgetReservation.t()
  # arca:db-raise-ok inside the caller's transaction
  def mint!(%Prima.Actor{athanor_id: athanor_id}, root_execution_id, budget_id, cap)
      when is_binary(athanor_id) and athanor_id != "" and is_integer(cap) and cap >= 0 do
    Arca.Repo.insert!(%BudgetReservation{
      id: budget_id,
      athanor_id: athanor_id,
      root_execution_id: root_execution_id,
      cap: cap,
      charged: 0,
      inserted_at: DateTime.utc_now()
    })
  end

  def mint!(%Prima.Actor{}, _root_execution_id, _budget_id, _cap),
    do: Arca.QueryHelpers.no_athanor!("Arca.BudgetReservations.mint!/4")

  @doc "Entry-point form of `mint!/4`."
  @spec mint(Prima.Actor.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def mint(%Prima.Actor{athanor_id: athanor_id} = actor, root_execution_id, budget_id, cap)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.with_db_rescue("Arca.BudgetReservations.mint", fn ->
      Arca.Repo.transaction(fn -> mint!(actor, root_execution_id, budget_id, cap) end)
    end)
    |> Arca.Data.project()
  end

  def mint(%Prima.Actor{}, _root_execution_id, _budget_id, _cap), do: {:error, :no_athanor}

  @doc """
  Charge `n` against `reservation_id` for one dispatch. `:ok` when the
  charge stands (a retry of the same charge id is `:ok` without a second
  increment); `:exhausted` when the cap is full; `:stale_attempt` when
  the authorizing attempt does not own its execution; `:released` when
  the reservation is closed. `opts`: `:holder_window_ms`, for a charge
  without a holder execution, how long it is held: its `holder_deadline`
  is that far past the cell's clock at the charge.
  """
  @spec charge(Prima.Actor.t(), String.t(), charge(), pos_integer(), keyword()) ::
          :ok | :exhausted | :stale_attempt | :released | {:error, term()}
  def charge(actor, reservation_id, charge, n, opts \\ [])

  def charge(
        %Prima.Actor{athanor_id: athanor_id},
        reservation_id,
        %{id: id, attempt: attempt} = charge,
        n,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and is_integer(n) and n > 0 do
    Arca.Repo.Errors.with_db_rescue("Arca.BudgetReservations.charge", fn ->
      Arca.Repo.transaction(fn ->
        now = Arca.ServerMetaStorage.now!()

        cond do
          not attempt_owns?(athanor_id, attempt) ->
            Arca.Repo.rollback(:stale_attempt)

          released?(athanor_id, reservation_id) ->
            Arca.Repo.rollback(:released)

          true ->
            row = %{
              id: id,
              athanor_id: athanor_id,
              reservation_id: reservation_id,
              attempt: attempt,
              generation: Map.get(charge, :generation, 0),
              holder_execution_id: Map.get(charge, :holder_execution_id),
              n: n,
              runner_id: Prima.Boot.id(),
              admit_by:
                if(Map.get(charge, :holder_execution_id),
                  do: DateTime.add(now, @admission_window_seconds, :second)
                ),
              holder_deadline: holder_deadline(now, Keyword.get(opts, :holder_window_ms)),
              inserted_at: now
            }

            {inserted, _} =
              Arca.Repo.insert_all(BudgetCharge, [row],
                on_conflict: :nothing,
                conflict_target: [:reservation_id, :id]
              )

            if inserted == 0 do
              :ok
            else
              {count, _} =
                from(r in BudgetReservation,
                  where: r.id == ^reservation_id and r.athanor_id == ^athanor_id,
                  where: r.charged + ^n <= r.cap and is_nil(r.released_at)
                )
                |> Arca.Repo.update_all(inc: [charged: n])

              if count == 1 do
                :ok
              else
                Arca.Repo.delete_all(
                  from(c in BudgetCharge,
                    where: c.reservation_id == ^reservation_id and c.id == ^id,
                    where: c.athanor_id == ^athanor_id
                  )
                )

                Arca.Repo.rollback(:exhausted)
              end
            end
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} when reason in [:exhausted, :stale_attempt, :released] -> reason
        other -> other
      end
    end)
    |> Arca.Data.project()
  end

  def charge(%Prima.Actor{}, _reservation_id, _charge, _n, _opts), do: {:error, :no_athanor}

  @doc """
  Release the charge `id` on `reservation_id`: the row goes and the
  reservation is decremented by what it held. Idempotent: a charge
  already released answers `:ok` and changes nothing.
  """
  @spec release(Prima.Actor.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def release(%Prima.Actor{athanor_id: athanor_id}, reservation_id, id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.with_db_rescue("Arca.BudgetReservations.release", fn ->
      Arca.Repo.transaction(fn ->
        from(c in BudgetCharge,
          where: c.athanor_id == ^athanor_id and c.reservation_id == ^reservation_id,
          where: c.id == ^id
        )
        |> Arca.Repo.all()
        |> give_back!(athanor_id)
      end)
      |> case do
        {:ok, _} -> :ok
        other -> other
      end
    end)
    |> Arca.Data.project()
  end

  def release(%Prima.Actor{}, _reservation_id, _id), do: {:error, :no_athanor}

  @doc """
  Give back, inside the caller's transaction, every charge whose holder
  is one of the executions `holder_execution_ids`: each row goes and its
  reservation is decremented by what it held, as `release/3` does, every
  charge row before any reservation (`Arca.Execution.settle_descendants!/2`
  states the order). Answers, by holder, `%{reservation_id, id}` of each
  charge given back; a charge a give-back or a sweep released first is
  not answered, and a holder with none given back is absent.
  """
  @spec release_held!(Prima.Actor.t(), [String.t()]) :: %{
          String.t() => [%{reservation_id: String.t(), id: String.t()}]
        }
  # arca:db-raise-ok inside the caller's transaction
  def release_held!(%Prima.Actor{athanor_id: athanor_id}, holder_execution_ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(holder_execution_ids) do
    from(c in BudgetCharge,
      where: c.athanor_id == ^athanor_id and c.holder_execution_id in ^holder_execution_ids
    )
    |> Arca.Repo.all()
    |> give_back!(athanor_id)
    |> Enum.group_by(& &1.holder_execution_id, &%{reservation_id: &1.reservation_id, id: &1.id})
  end

  def release_held!(%Prima.Actor{}, _holder_execution_ids),
    do: Arca.QueryHelpers.no_athanor!("Arca.BudgetReservations.release_held!/2")

  @doc """
  The hold barrier, run inside admission's transaction: stamp the charge
  admitted while its hold stands. Answers the rows stamped — 0 when the
  hold expired or was reclaimed, and admission must abort.
  """
  @spec admit_hold!(Prima.Actor.t(), String.t(), String.t()) :: non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def admit_hold!(%Prima.Actor{athanor_id: athanor_id}, reservation_id, id)
      when is_binary(athanor_id) and athanor_id != "" do
    now = Arca.ServerMetaStorage.now!()

    {count, _} =
      from(c in BudgetCharge,
        where: c.athanor_id == ^athanor_id and c.reservation_id == ^reservation_id,
        where: c.id == ^id and is_nil(c.admitted_at) and c.admit_by > ^now
      )
      |> Arca.Repo.update_all(set: [admitted_at: now])

    count
  end

  def admit_hold!(%Prima.Actor{}, _reservation_id, _id),
    do: Arca.QueryHelpers.no_athanor!("Arca.BudgetReservations.admit_hold!/3")

  @doc "Close a root's reservation inside the caller's transaction."
  @spec close!(Prima.Actor.t(), String.t()) :: non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def close!(%Prima.Actor{athanor_id: athanor_id}, root_execution_id)
      when is_binary(athanor_id) and athanor_id != "" do
    {count, _} =
      from(r in BudgetReservation,
        where: r.athanor_id == ^athanor_id and r.root_execution_id == ^root_execution_id,
        where: is_nil(r.released_at)
      )
      |> Arca.Repo.update_all(set: [released_at: DateTime.utc_now()])

    count
  end

  def close!(%Prima.Actor{}, _root_execution_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.BudgetReservations.close!/2")

  @doc "A reservation by its id, within the athanor."
  @spec lookup(Prima.Actor.t(), String.t()) :: map() | nil | {:error, term()}
  def lookup(%Prima.Actor{athanor_id: athanor_id}, id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.with_db_rescue("Arca.BudgetReservations.lookup", fn ->
      Arca.Repo.one(
        from(r in BudgetReservation, where: r.athanor_id == ^athanor_id and r.id == ^id)
      )
    end)
    |> Arca.Data.project()
  end

  def lookup(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc "The live charges of a reservation."
  @spec charges(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def charges(%Prima.Actor{athanor_id: athanor_id}, reservation_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.with_db_rescue("Arca.BudgetReservations.charges", fn ->
      {:ok,
       Arca.Repo.all(
         from(c in BudgetCharge,
           where: c.athanor_id == ^athanor_id and c.reservation_id == ^reservation_id,
           order_by: [asc: c.inserted_at]
         )
       )}
    end)
    |> Arca.Data.project()
  end

  def charges(%Prima.Actor{}, _reservation_id), do: {:error, :no_athanor}

  @doc """
  Reclaim the athanor's dead holds and recount every open reservation.
  Three conditional rules, each a write on the row admission also
  updates: an admitted charge whose holder's current attempt is terminal;
  an unadmitted hold past `admit_by`; a charge with no holder past its
  `holder_deadline`, or whose authorizing attempt is terminal. A charge a
  give-back released first is not reclaimed again. Each open reservation
  is then recounted to the sum of its surviving rows under its row lock,
  so a charge committed meanwhile is counted, never overwritten. Answers
  the number of charges reclaimed.
  """
  @spec sweep(Prima.Actor.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep(%Prima.Actor{athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.with_db_rescue("Arca.BudgetReservations.sweep", fn ->
      Arca.Repo.locking_transaction(fn ->
        now = Arca.ServerMetaStorage.now!()
        terminal = Arca.ExecutionAttempts.terminal_states()

        dead_holders =
          from(a in ExecutionAttempt,
            join: e in Arca.Schemas.Execution,
            on: e.current_attempt == a.attempt,
            where: a.athanor_id == ^athanor_id and a.state in ^terminal,
            select: e.id
          )

        dead_attempts =
          from(a in ExecutionAttempt,
            where: a.athanor_id == ^athanor_id and a.state in ^terminal,
            select: a.attempt
          )

        reclaimable =
          from(c in BudgetCharge,
            where: c.athanor_id == ^athanor_id,
            where:
              (not is_nil(c.admitted_at) and c.holder_execution_id in subquery(dead_holders)) or
                (is_nil(c.admitted_at) and not is_nil(c.admit_by) and c.admit_by < ^now) or
                (is_nil(c.holder_execution_id) and
                   ((not is_nil(c.holder_deadline) and c.holder_deadline < ^now) or
                      c.attempt in subquery(dead_attempts)))
          )

        reclaimed = reclaimable |> Arca.Repo.all() |> give_back!(athanor_id)
        recount!(athanor_id)
        length(reclaimed)
      end)
    end)
    |> Arca.Data.project()
  end

  def sweep(%Prima.Actor{}), do: {:error, :no_athanor}

  # Delete each charge, by reservation then id, then decrement each
  # reservation once by what its deleted rows held, by id: every charge row
  # before any reservation row, the order `Arca.Execution.settle_descendants!/2`
  # states. A row read can be gone by its delete: a give-back or a sweep that
  # released it first committed between them, and decremented for it; it is
  # neither counted nor answered. Answers the charges deleted.
  # arca:db-raise-ok inside the caller's transaction
  defp give_back!(charges, athanor_id) do
    given =
      charges
      |> Enum.sort_by(&{&1.reservation_id, &1.id})
      |> Enum.filter(fn %BudgetCharge{reservation_id: reservation_id, id: id} ->
        match?(
          {1, _},
          Arca.Repo.delete_all(
            from(c in BudgetCharge,
              where: c.athanor_id == ^athanor_id and c.reservation_id == ^reservation_id,
              where: c.id == ^id
            )
          )
        )
      end)

    given
    |> Enum.group_by(& &1.reservation_id, & &1.n)
    |> Enum.sort()
    |> Enum.each(fn {reservation_id, held} ->
      from(r in BudgetReservation,
        where: r.athanor_id == ^athanor_id and r.id == ^reservation_id
      )
      |> Arca.Repo.update_all(inc: [charged: -Enum.sum(held)])
    end)

    given
  end

  # The reservation's charged total is the sum of its surviving rows, read
  # under the reservation's row lock (`Arca.QueryHelpers.for_update/1`),
  # taken in id order: a charge's increment holds that lock until it
  # commits, so the sum read after it counts the charge, and a charge whose
  # increment comes later adds to the recounted total. A charge's row is
  # inserted before its increment, and a release deletes before it
  # decrements, so the lock is taken after every charge row lock this
  # transaction holds, as theirs is.
  # arca:db-raise-ok inside the caller's transaction
  defp recount!(athanor_id) do
    reservations =
      from(r in BudgetReservation,
        where: r.athanor_id == ^athanor_id and is_nil(r.released_at),
        order_by: [asc: r.id],
        select: r.id
      )
      |> Arca.QueryHelpers.for_update()
      |> Arca.Repo.all()

    Enum.each(reservations, fn id ->
      sum =
        Arca.Repo.one(
          from(c in BudgetCharge,
            where: c.athanor_id == ^athanor_id and c.reservation_id == ^id,
            select: coalesce(sum(c.n), 0)
          )
        )

      from(r in BudgetReservation, where: r.athanor_id == ^athanor_id and r.id == ^id)
      |> Arca.Repo.update_all(set: [charged: sum])
    end)

    :ok
  end

  defp holder_deadline(_now, nil), do: nil

  defp holder_deadline(now, window_ms) when is_integer(window_ms) and window_ms > 0,
    do: DateTime.add(now, window_ms, :millisecond)

  # arca:db-raise-ok inside the caller's transaction
  defp attempt_owns?(athanor_id, attempt) do
    Arca.Repo.exists?(
      from(a in ExecutionAttempt,
        join: e in Arca.Schemas.Execution,
        on: e.id == a.execution_id,
        where: a.athanor_id == ^athanor_id and a.attempt == ^attempt,
        where:
          e.current_attempt == ^attempt and
            a.state in ^Prima.ExecutionState.open_attempt_states()
      )
    )
  end

  # arca:db-raise-ok inside the caller's transaction
  defp released?(athanor_id, reservation_id) do
    not Arca.Repo.exists?(
      from(r in BudgetReservation,
        where: r.athanor_id == ^athanor_id and r.id == ^reservation_id,
        where: is_nil(r.released_at)
      )
    )
  end
end
