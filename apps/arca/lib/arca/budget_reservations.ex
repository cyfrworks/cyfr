# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.BudgetReservations do
  @moduledoc """
  The `budget_reservations` and `budget_charges` rows: a root's
  invocation capacity and the holds against it.

  A charge is identified by the dispatch that made it, its id minted once
  per dispatch (`Sanctum.Authority.charge_identity/2`): the row is
  inserted first, an id already taken is refused and changes nothing, and
  only a fresh row increments the reservation under its cap — an atomic
  row update, refused when the cap is full. A charge is bound to its authorizing attempt, which must own
  its execution, and names the child that will consume the capacity.

  Holds are deadlines, not ages: a charge must be admitted by `admit_by`
  (`admit_hold!/4` is the barrier admission runs), and a charge with no
  holder is reclaimable past `holder_deadline`. Both deadlines are
  written, checked and swept on the database's clock
  (`Arca.ServerMetaStorage.now!/0`), each from a window the caller
  names.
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
  def mint!(%Prima.Actor{athanor_id: athanor_id} = actor, root_execution_id, budget_id, cap)
      when is_binary(athanor_id) and athanor_id != "" and is_integer(cap) and cap >= 0 do
    Arca.Repo.Errors.bound!(actor)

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
    Arca.Repo.Errors.on_file(actor, "Arca.BudgetReservations.mint", fn ->
      Arca.Repo.transaction(fn -> mint!(actor, root_execution_id, budget_id, cap) end)
    end)
    |> Arca.Data.project()
  end

  def mint(%Prima.Actor{}, _root_execution_id, _budget_id, _cap), do: {:error, :no_athanor}

  @doc """
  Charge `n` against `reservation_id` for one dispatch. `:ok` when the
  charge stands; `{:error, :charge_taken}` when its id already names a
  row, with nothing changed; `:exhausted` when the cap is full; `:stale_attempt` when
  the authorizing attempt does not own its execution; `:released` when
  the reservation is closed; `:foreign_reservation` when the attempt's
  execution is not of the reservation's root, judged after the attempt
  and the reservation; `{:error, :not_owner}` when this opening
  holds no slot to charge under (`Arca.ControlPlane.claimant!/2`: the
  charge's `runner_id` is the owner of the slot its transaction verified),
  with nothing written. `opts`: `:holder_window_ms`, for a charge
  without a holder execution, how long it is held: its `holder_deadline`
  is that far past the database's clock at the charge.
  """
  @spec charge(Prima.Actor.t(), String.t(), charge(), pos_integer(), keyword()) ::
          :ok | :exhausted | :stale_attempt | :released | :foreign_reservation | {:error, term()}
  def charge(actor, reservation_id, charge, n, opts \\ [])

  def charge(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        reservation_id,
        %{id: id, attempt: attempt} = charge,
        n,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and is_integer(n) and n > 0 do
    with :ok <- Arca.ControlPlane.claimable(actor.instance) do
      Arca.Repo.Errors.on_file(actor, "Arca.BudgetReservations.charge", fn ->
        Arca.Repo.transaction(fn ->
          now = Arca.ServerMetaStorage.now!()

          cond do
            not attempt_owns?(athanor_id, attempt) ->
              Arca.Repo.rollback(:stale_attempt)

            released?(athanor_id, reservation_id) ->
              Arca.Repo.rollback(:released)

            not of_root?(athanor_id, attempt, reservation_id) ->
              Arca.Repo.rollback(:foreign_reservation)

            true ->
              row = %{
                id: id,
                athanor_id: athanor_id,
                reservation_id: reservation_id,
                attempt: attempt,
                holder_execution_id: Map.get(charge, :holder_execution_id),
                n: n,
                runner_id: Arca.ControlPlane.claimant!(actor.instance, nil),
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
                Arca.Repo.rollback(:charge_taken)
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
          {:ok, :ok} ->
            :ok

          {:error, reason}
          when reason in [:exhausted, :stale_attempt, :released, :foreign_reservation] ->
            reason

          other ->
            other
        end
      end)
      |> Arca.Data.project()
    end
  end

  def charge(%Prima.Actor{}, _reservation_id, _charge, _n, _opts), do: {:error, :no_athanor}

  @doc """
  Release the charge `id` on `reservation_id`: the row goes and the
  reservation is decremented by what it held. Idempotent: a charge
  already released answers `:ok` and changes nothing.
  """
  @spec release(Prima.Actor.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def release(%Prima.Actor{athanor_id: athanor_id} = actor, reservation_id, id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.BudgetReservations.release", fn ->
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
  Settle, inside the caller's transaction, what the ends of its runs owe
  the reservations, after every other row it writes is taken: every charge
  whose holder is one of the executions `holder_execution_ids` given back,
  each row deleted as `release/3` deletes it, by reservation then id; then
  each reservation those charges were on and each open reservation of a
  root among `root_execution_ids` written once, by id, decremented by
  what its given-back rows held and, for a root's, closed. A write that
  ends several runs calls it once, after the last of them
  (`Arca.Execution.settle_descendants!/2` states the order). Answers, by
  holder, `%{reservation_id, id}` of each charge given back; a charge a
  give-back or a sweep released first is not answered, and a holder with
  none given back is absent.
  """
  @spec settle!(Prima.Actor.t(), [String.t()], [String.t()]) :: %{
          String.t() => [%{reservation_id: String.t(), id: String.t()}]
        }
  # arca:db-raise-ok inside the caller's transaction
  def settle!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        holder_execution_ids,
        root_execution_ids
      )
      when is_binary(athanor_id) and athanor_id != "" and is_list(holder_execution_ids) and
             is_list(root_execution_ids) do
    Arca.Repo.Errors.bound!(actor)

    given =
      from(c in BudgetCharge,
        where: c.athanor_id == ^athanor_id and c.holder_execution_id in ^holder_execution_ids
      )
      |> Arca.Repo.all()
      |> take_back!(athanor_id)

    closing =
      from(r in BudgetReservation,
        where: r.athanor_id == ^athanor_id and r.root_execution_id in ^root_execution_ids,
        where: is_nil(r.released_at),
        select: r.id
      )
      |> Arca.Repo.all()

    write!(athanor_id, held(given), closing)

    Enum.group_by(
      given,
      & &1.holder_execution_id,
      &%{reservation_id: &1.reservation_id, id: &1.id}
    )
  end

  def settle!(%Prima.Actor{}, _holder_execution_ids, _root_execution_ids),
    do: Arca.QueryHelpers.no_athanor!("Arca.BudgetReservations.settle!/3")

  @doc """
  The hold barrier, run inside admission's transaction: stamp the charge
  admitted while its hold stands and it is the admitting row's own, held
  for `owner.holder_execution_id` under `owner.attempt`, the parent attempt
  admission verified. Answers the rows stamped — 0 when the hold expired,
  was reclaimed or is another's, and admission must abort.
  """
  @spec admit_hold!(Prima.Actor.t(), String.t(), String.t(), %{
          holder_execution_id: String.t(),
          attempt: String.t()
        }) :: non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def admit_hold!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        reservation_id,
        id,
        %{holder_execution_id: holder, attempt: attempt}
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(holder) and
             is_binary(attempt) do
    Arca.Repo.Errors.bound!(actor)

    now = Arca.ServerMetaStorage.now!()

    {count, _} =
      from(c in BudgetCharge,
        where: c.athanor_id == ^athanor_id and c.reservation_id == ^reservation_id,
        where: c.id == ^id and is_nil(c.admitted_at) and c.admit_by > ^now,
        where: c.holder_execution_id == ^holder and c.attempt == ^attempt
      )
      |> Arca.Repo.update_all(set: [admitted_at: now])

    count
  end

  def admit_hold!(%Prima.Actor{}, _reservation_id, _id, _owner),
    do: Arca.QueryHelpers.no_athanor!("Arca.BudgetReservations.admit_hold!/4")

  @doc "A reservation by its id, within the athanor."
  @spec lookup(Prima.Actor.t(), String.t()) :: map() | nil | {:error, term()}
  def lookup(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.BudgetReservations.lookup", fn ->
      Arca.Repo.one(
        from(r in BudgetReservation, where: r.athanor_id == ^athanor_id and r.id == ^id)
      )
    end)
    |> Arca.Data.project()
  end

  def lookup(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc "The live charges of a reservation."
  @spec charges(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def charges(%Prima.Actor{athanor_id: athanor_id} = actor, reservation_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.BudgetReservations.charges", fn ->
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
  is then recounted to the sum of its surviving rows under the
  transaction's write lock, so a charge committed before it is counted,
  never overwritten. Answers the number of charges reclaimed.
  """
  @spec sweep(Prima.Actor.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.BudgetReservations.sweep", fn ->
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

        reclaimed = reclaimable |> Arca.Repo.all() |> take_back!(athanor_id)
        recount!(athanor_id, held(reclaimed))
        length(reclaimed)
      end)
    end)
    |> Arca.Data.project()
  end

  def sweep(%Prima.Actor{}), do: {:error, :no_athanor}

  # Each charge given back and then each reservation it was on written.
  # Answers the charges deleted.
  # arca:db-raise-ok inside the caller's transaction
  defp give_back!(charges, athanor_id) do
    given = take_back!(charges, athanor_id)
    write!(athanor_id, held(given), [])
    given
  end

  # Delete each charge, by reservation then id: every charge row before any
  # reservation row, the order `Arca.Execution.settle_descendants!/2`
  # states, the reservations written after (`write!/3`, `recount!/2`). A
  # row read can be gone by its delete: a give-back or a sweep that
  # released it first committed between them, and decremented for it; it
  # is neither counted nor answered. Answers the charges deleted.
  # arca:db-raise-ok inside the caller's transaction
  defp take_back!(charges, athanor_id) do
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
  end

  # What the charges given back held, by reservation.
  defp held(given) do
    given
    |> Enum.group_by(& &1.reservation_id, & &1.n)
    |> Map.new(fn {reservation_id, ns} -> {reservation_id, Enum.sum(ns)} end)
  end

  # The one write of each reservation a settlement owes, by id: decremented
  # by what its given-back rows held (`held`) and, when it is among
  # `closing`, closed.
  # arca:db-raise-ok inside the caller's transaction
  defp write!(athanor_id, held, closing) do
    now = DateTime.utc_now()

    held
    |> Map.keys()
    |> Enum.concat(closing)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn id ->
      closed = if id in closing, do: [set: [released_at: now]], else: []

      from(r in BudgetReservation, where: r.athanor_id == ^athanor_id and r.id == ^id)
      |> Arca.Repo.update_all([inc: [charged: -Map.get(held, id, 0)]] ++ closed)
    end)
  end

  # Every reservation the sweep writes, read in one pass by id: each open
  # one and each closed one a reclaimed charge was on (`held`). An open
  # one's charged total is recounted to the sum of its surviving rows,
  # read under the transaction's write lock: a charge's insert and
  # increment commit together before the sweep starts, so the sum counts
  # the charge, or after it ends, so the increment adds to the recounted
  # total. A closed one is decremented by what its reclaimed rows held.
  # arca:db-raise-ok inside the caller's transaction
  defp recount!(athanor_id, held) do
    reclaimed = Map.keys(held)

    reservations =
      from(r in BudgetReservation,
        where: r.athanor_id == ^athanor_id,
        where: is_nil(r.released_at) or r.id in ^reclaimed,
        order_by: [asc: r.id],
        select: {r.id, r.released_at}
      )
      |> Arca.Repo.all()

    Enum.each(reservations, fn
      {id, nil} ->
        sum =
          Arca.Repo.one(
            from(c in BudgetCharge,
              where: c.athanor_id == ^athanor_id and c.reservation_id == ^id,
              select: coalesce(sum(c.n), 0)
            )
          )

        from(r in BudgetReservation, where: r.athanor_id == ^athanor_id and r.id == ^id)
        |> Arca.Repo.update_all(set: [charged: sum])

      {id, _released_at} ->
        write!(athanor_id, Map.take(held, [id]), [])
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

  # The attempt's execution is the reservation's root or one of its
  # descendants, each of which carries that root (`root_execution_id`),
  # derived at its admission from its parent's row
  # (`Arca.Execution.admit/3`), never named by its caller.
  # arca:db-raise-ok inside the caller's transaction
  defp of_root?(athanor_id, attempt, reservation_id) do
    Arca.Repo.exists?(
      from(a in ExecutionAttempt,
        join: e in Arca.Schemas.Execution,
        on: e.id == a.execution_id,
        join: r in BudgetReservation,
        on: r.root_execution_id == e.root_execution_id,
        where: a.athanor_id == ^athanor_id and a.attempt == ^attempt,
        where: e.athanor_id == ^athanor_id,
        where: r.athanor_id == ^athanor_id and r.id == ^reservation_id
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
