# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ExecutionLockOrderTest do
  @moduledoc """
  Every write to a run's tree takes its locks in the one order
  `Arca.Execution.settle_descendants!/2` states (execution rows ancestor
  first, each attempt after its row, then charge rows, the reservation
  last), so two writes of one tree wait on each other in that order and
  never deadlock: a lapse of a run against the run's own terminal write, a
  lapse of a turn's root against the turn's end, a grandchild's admission
  against its grandparent's end, and a descendant's own end against an
  ancestor's, each with its charges given back. A turn's writers take
  the turn before its thread, a retirement of the thread among them, and a
  room's deletion holds the athanor's lock a child's creation waits on.
  Turns, then the athanor's row, then thread rows
  (`Arca.ThreadStorage.lock_threads!/2` states the order): a write that
  takes more than one thread row takes the athanor's row before them,
  retention and a report landing on its daily thread among them; the
  standing check reads the athanor's row after a turn, so an opening
  takes its asking turn first and a deletion the turns it stops; a step
  write, which takes no second thread row, takes no athanor lock. A write
  that takes more than one turn takes them by when each was accepted,
  then by id (`Arca.TurnStorage.hold_turns!/2`), a retirement and a
  deletion alike. A write that ends several turns, a stop of a
  workspace's work, takes every turn's rows before any reservation, and
  the sweep takes the reservations it writes in one pass by id, so
  neither holds a reservation while it waits on what the other holds.
  These run outside the sandbox, on connections of their own, with the
  run's attempt held by a third transaction so both writes are seen
  waiting before either goes on; a PostgreSQL deadlock would abort one of
  them with a database error.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Arca.Schemas.{
    BudgetCharge,
    BudgetReservation,
    Execution,
    ExecutionAttempt,
    ExecutionEvent,
    Message,
    Thread,
    Turn,
    TurnStep
  }

  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :postgres
  @moduletag timeout: 60_000

  defp unboxed(fun), do: Sandbox.unboxed_run(Arca.Repo, fun)

  defp backend! do
    %{rows: [[backend]]} = Arca.Repo.query!("SELECT pg_backend_pid()")
    backend
  end

  # `fun` on a connection of its own, telling the test its backend first.
  defp waiting(tag, fun) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          send(test, {tag, backend!()})
          fun.()
        end)
      end)

    on_exit(fn -> if Process.alive?(task.pid), do: Process.exit(task.pid, :kill) end)
    assert_receive {^tag, backend}, 5_000
    {task, backend}
  end

  # The row `query` names held by a transaction of its own until it is
  # released.
  defp hold(query) do
    test = self()

    blocker =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.locking_transaction(fn ->
            query
            |> Arca.QueryHelpers.for_update()
            |> Arca.Repo.one!()

            send(test, :held)

            receive do
              :release -> :ok
            after
              30_000 -> Arca.Repo.rollback(:timeout)
            end
          end)
        end)
      end)

    on_exit(fn -> if Process.alive?(blocker.pid), do: Process.exit(blocker.pid, :kill) end)
    assert_receive :held, 5_000
    blocker
  end

  defp hold_attempt(attempt), do: hold(from(a in ExecutionAttempt, where: a.attempt == ^attempt))

  defp hold_thread(id), do: hold(from(c in Thread, where: c.id == ^id))

  defp hold_turn(id), do: hold(from(t in Turn, where: t.id == ^id))

  # A turn of the member's in `thread`, accepted and never run.
  defp accepted!(actor, thread) do
    unboxed(fn ->
      {:ok, %{turn: turn}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "planner", requested_by: actor.user_id, origin: :interactive}
        })

      turn
    end)
  end

  # An athanor no other case names, its row committed, whose rows go with
  # it when the case ends: the athanor's row lock is the one in question.
  defp committed_athanor! do
    athanor_id = "ath_lock_order_#{System.unique_integer([:positive])}"
    actor = Arca.Test.Actor.local(athanor_id: athanor_id)

    on_exit(fn ->
      unboxed(fn ->
        {:ok, _} = Arca.Test.TenantTables.delete_all_for(actor)
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id))
      end)
    end)

    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor_id) end)
    actor
  end

  # An opening of a workspace thread from `daily`.
  defp opening(actor, daily, attrs) do
    Map.merge(
      %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          content: "write the moon report",
          payload: %{}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      },
      attrs
    )
  end

  # A running turn of `agent` in `thread`, its root `root_id` admitted
  # with its reservation (`reservation_of/1`) and started, committed in an
  # athanor whose rows go with it (`committed_athanor!/0`).
  defp running!(
         actor,
         thread,
         agent,
         root_id \\ "exec_lock_order_#{System.unique_integer([:positive])}"
       ) do
    unboxed(fn ->
      {:ok, %{turn: turn}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go"},
          turn: %{agent: agent, requested_by: actor.user_id, origin: :interactive}
        })

      budget_id = reservation_of(root_id)

      {:ok, %{attempt: attempt}} =
        Arca.Execution.admit(
          %{
            id: root_id,
            reference: "agent:local.#{agent}",
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            component_type: "agent",
            kind: "turn",
            turn_id: turn.id,
            origin: :interactive
          },
          reservation: %{budget_id: budget_id, cap: 4},
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1
        )

      {:ok, started} =
        TurnStorage.start(actor, turn.id, %{
          root_execution_id: root_id,
          attempt: attempt.attempt,
          budget_id: budget_id,
          recovery_limit: 3,
          fence: turn.fence
        })

      started
    end)
  end

  # The standing check a write runs (`attrs[:verify]`), paused: it tells
  # the test that made it (the calling process) it is about to read the
  # athanor's row, and once let go reads it shared, as the identity
  # domain's check does (`Arca.Test.Actor.verify/1`).
  defp paused_verify do
    test = self()

    fn grant ->
      send(test, {:verifying, self()})

      receive do
        :verify -> Arca.Test.Actor.verify(grant)
      after
        10_000 -> {:error, :unavailable}
      end
    end
  end

  # The athanor's row held shared by a transaction of its own, as a
  # standing check holds it, until it is released.
  defp hold_standing(athanor_id) do
    test = self()

    blocker =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.locking_transaction(fn ->
            {:ok, %{}} =
              Arca.ExecutionStanding.locked(Prima.Actor.in_athanor(athanor_id), athanor_id)

            send(test, :held)

            receive do
              :release -> :ok
            after
              30_000 -> Arca.Repo.rollback(:timeout)
            end
          end)
        end)
      end)

    on_exit(fn -> if Process.alive?(blocker.pid), do: Process.exit(blocker.pid, :kill) end)
    assert_receive :held, 5_000
    blocker
  end

  defp release(blocker) do
    send(blocker.pid, :release)
    assert {:ok, :ok} = Task.await(blocker, 10_000)
  end

  defp delete_run!(execution_id) do
    Arca.Repo.delete_all(from(e in ExecutionEvent, where: e.execution_id == ^execution_id))
    Arca.Repo.delete_all(from(a in ExecutionAttempt, where: a.execution_id == ^execution_id))

    Arca.Repo.delete_all(
      from(r in BudgetReservation, where: r.root_execution_id == ^execution_id)
    )

    Arca.Repo.delete_all(from(e in Execution, where: e.id == ^execution_id))
  end

  defp delete_thread!(athanor_id, thread_id) do
    turn_ids =
      Arca.Repo.all(
        from(t in Turn,
          where: t.athanor_id == ^athanor_id and t.thread_id == ^thread_id,
          select: t.id
        )
      )

    Arca.Repo.delete_all(from(s in TurnStep, where: s.turn_id in ^turn_ids))
    Arca.Repo.delete_all(from(m in Message, where: m.thread_id == ^thread_id))
    Arca.Repo.delete_all(from(t in Turn, where: t.id in ^turn_ids))
    Arca.Repo.delete_all(from(t in Thread, where: t.id == ^thread_id))
  end

  defp lapse_opts(attempt),
    do:
      Arca.Test.Actor.stored()
      |> Keyword.put(:attempt, attempt)
      |> Keyword.put(:verify, &Arca.Test.Actor.verify/1)

  @ended %{completed_at: nil, duration_ms: 1, error_message: "lapsed"}

  test "a lapse and the run's own terminal write wait on each other in one order" do
    athanor_id = Arca.Test.Actor.athanor_id()
    actor = Prima.Actor.in_athanor(athanor_id)
    id = "exec_lock_order_#{System.unique_integer([:positive])}"
    on_exit(fn -> unboxed(fn -> delete_run!(id) end) end)

    {:ok, %{execution: row}} =
      unboxed(fn ->
        Arca.Execution.admit(
          %{
            id: id,
            reference: "catalyst:local.probe:1.0.0",
            user_id: "usr_test",
            athanor_id: athanor_id,
            component_type: "catalyst",
            origin: :programmatic
          },
          Arca.Test.Actor.standing(athanor_id)
        )
      end)

    attempt = row.current_attempt
    ended = %{@ended | completed_at: DateTime.utc_now()}

    log =
      capture_log(fn ->
        blocker = hold_attempt(attempt)

        {lapse, lapse_backend} =
          waiting(:lapse, fn ->
            Arca.Execution.mark_failed_if_running(id, ended, lapse_opts(attempt))
          end)

        Arca.Test.LockWait.await_lock_wait!(lapse_backend, ["execution_attempts"])

        {ending, ending_backend} =
          waiting(:ending, fn ->
            Arca.Execution.record_end(
              actor,
              id,
              "completed",
              Map.take(ended, [:completed_at, :duration_ms]),
              attempt,
              Keyword.put(Arca.Test.Actor.stored(), :verify, &Arca.Test.Actor.verify/1)
            )
          end)

        Arca.Test.LockWait.await_lock_wait!(ending_backend, [])
        release(blocker)

        # The lapse took the row first, so the end finds it no longer open.
        assert {1, seq, [], []} = Task.await(lapse, 10_000)
        assert is_integer(seq)
        assert {:error, :not_running} = Task.await(ending, 10_000)
      end)

    refute log =~ "deadlock", log
    assert %Execution{status: "failed"} = unboxed(fn -> Arca.Repo.get!(Execution, id) end)
  end

  # A root with its reservation and a child under the root's attempt,
  # charged on the reservation, committed: the grandparent and the parent
  # of a grandchild a test admits while the root's run ends.
  defp grandparent!(athanor_id) do
    root_id = "exec_lock_order_root_#{System.unique_integer([:positive])}"
    child_id = "exec_lock_order_child_#{System.unique_integer([:positive])}"
    on_exit(fn -> unboxed(fn -> Enum.each([child_id, root_id], &delete_run!/1) end) end)

    unboxed(fn ->
      {:ok, %{execution: root}} =
        Arca.Execution.admit(
          tree_row(athanor_id, %{id: root_id}),
          Keyword.put(
            Arca.Test.Actor.standing(athanor_id),
            :reservation,
            %{budget_id: reservation_of(root_id), cap: 4}
          )
        )

      {root, charged_child!(athanor_id, root, child_id)}
    end)
  end

  defp reservation_of(root_id), do: "bgt_#{root_id}"

  defp charge_of(child_id), do: "chg_#{child_id}"

  # The charge a dispatch takes for the child `id` under `parent`'s
  # attempt, on the root's reservation, in its own transaction.
  defp charge!(athanor_id, parent, id) do
    :ok =
      Arca.BudgetReservations.charge(
        Prima.Actor.in_athanor(athanor_id),
        reservation_of(parent.root_execution_id),
        %{id: charge_of(id), attempt: parent.current_attempt, holder_execution_id: id},
        1
      )
  end

  # A child of `parent` admitted under its attempt and its charge, as a
  # dispatch admits one: the charge first, then the admission that stamps
  # it admitted.
  defp charged_child!(athanor_id, parent, id) do
    charge!(athanor_id, parent, id)
    {:ok, %{execution: child}} = child_admission(athanor_id, parent, id).()
    child
  end

  defp child_admission(athanor_id, parent, id) do
    fn ->
      Arca.Execution.admit(
        tree_row(athanor_id, %{
          id: id,
          parent_execution_id: parent.id,
          root_execution_id: parent.root_execution_id
        }),
        Arca.Test.Actor.standing(athanor_id)
        |> Keyword.put(:parent_attempt, parent.current_attempt)
        |> Keyword.put(:charge, %{
          reservation_id: reservation_of(parent.root_execution_id),
          id: charge_of(id)
        })
      )
    end
  end

  # The reservation of `root` as it stands, whole: its count, whether it
  # is closed and every charge row on it, by id, with its holder, its
  # size and whether admission stamped it.
  defp reservation_state(root) do
    unboxed(fn ->
      reservation = Arca.Repo.get!(BudgetReservation, reservation_of(root.id))

      charges =
        from(c in BudgetCharge,
          where: c.reservation_id == ^reservation.id,
          order_by: [asc: c.id]
        )
        |> Arca.Repo.all()
        |> Enum.map(
          &%{
            id: &1.id,
            holder: &1.holder_execution_id,
            n: &1.n,
            admitted: not is_nil(&1.admitted_at)
          }
        )

      %{
        charged: reservation.charged,
        cap: reservation.cap,
        released: not is_nil(reservation.released_at),
        charges: charges
      }
    end)
  end

  defp open_reservation(charges),
    do: %{
      charged: Enum.sum(Enum.map(charges, & &1.n)),
      cap: 4,
      released: false,
      charges: Enum.sort_by(charges, & &1.id)
    }

  defp charge_row(holder, admitted),
    do: %{id: charge_of(holder), holder: holder, n: 1, admitted: admitted}

  # The charges a settlement answers it gave back for `holder`.
  defp given_back(root, holder),
    do: [%{reservation_id: reservation_of(root.id), id: charge_of(holder)}]

  # A run of the tree: a root records its origin, and a child names none
  # and carries its parent's.
  defp tree_row(athanor_id, attrs) do
    Map.merge(
      %{
        reference: "formula:local.tree:1.0.0",
        user_id: "usr_test",
        athanor_id: athanor_id,
        component_type: "formula",
        origin: if(Map.get(attrs, :parent_execution_id), do: nil, else: :programmatic),
        root_execution_id: Map.get(attrs, :parent_execution_id) && attrs.parent_execution_id
      },
      attrs
    )
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp root_cancel(athanor_id, root) do
    fn ->
      Arca.Execution.record_end(
        Prima.Actor.in_athanor(athanor_id),
        root.id,
        "cancelled",
        %{completed_at: DateTime.utc_now(), duration_ms: 1},
        root.current_attempt,
        Keyword.put(Arca.Test.Actor.stored(), :verify, &Arca.Test.Actor.verify/1)
      )
    end
  end

  test "a grandchild admitted while its grandparent's run ends waits for the end's fence and is settled with it" do
    athanor_id = Arca.Test.Actor.athanor_id()
    {root, child} = grandparent!(athanor_id)
    grandchild_id = "exec_lock_order_grandchild_#{System.unique_integer([:positive])}"
    on_exit(fn -> unboxed(fn -> delete_run!(grandchild_id) end) end)
    unboxed(fn -> charge!(athanor_id, child, grandchild_id) end)

    assert reservation_state(root) ==
             open_reservation([charge_row(child.id, true), charge_row(grandchild_id, false)])

    log =
      capture_log(fn ->
        blocker = hold_attempt(child.current_attempt)

        # The admission holds the child's attempt first: it waits for it,
        # then the end waits behind it.
        {admit, admit_backend} =
          waiting(:admit, child_admission(athanor_id, child, grandchild_id))

        Arca.Test.LockWait.await_lock_wait!(admit_backend, ["execution_attempts"])
        {ending, ending_backend} = waiting(:ending, root_cancel(athanor_id, root))
        Arca.Test.LockWait.await_lock_wait!(ending_backend, ["execution_attempts"])
        release(blocker)

        assert {:ok, %{execution: %{id: ^grandchild_id}}} = Task.await(admit, 10_000)
        assert {:ok, %{status: "cancelled", settled: settled}} = Task.await(ending, 10_000)

        assert Enum.map(settled, &{&1.id, &1.charges}) == [
                 {child.id, given_back(root, child.id)},
                 {grandchild_id, given_back(root, grandchild_id)}
               ]
      end)

    refute log =~ "deadlock", log

    for id <- [child.id, grandchild_id] do
      assert %Execution{status: "failed", error_message: "Parent execution ended"} =
               unboxed(fn -> Arca.Repo.get!(Execution, id) end)
    end

    assert reservation_state(root) == open_reservation([])
  end

  test "a grandchild admitted while its grandparent's run ends after the end's fence is refused, writing nothing" do
    athanor_id = Arca.Test.Actor.athanor_id()
    {root, child} = grandparent!(athanor_id)
    grandchild_id = "exec_lock_order_grandchild_#{System.unique_integer([:positive])}"
    on_exit(fn -> unboxed(fn -> delete_run!(grandchild_id) end) end)
    unboxed(fn -> charge!(athanor_id, child, grandchild_id) end)

    assert reservation_state(root) ==
             open_reservation([charge_row(child.id, true), charge_row(grandchild_id, false)])

    log =
      capture_log(fn ->
        blocker = hold_attempt(child.current_attempt)

        # The end reaches the child's attempt first: the admission behind it
        # finds the attempt no longer running.
        {ending, ending_backend} = waiting(:ending, root_cancel(athanor_id, root))
        Arca.Test.LockWait.await_lock_wait!(ending_backend, ["execution_attempts"])

        {admit, admit_backend} =
          waiting(:admit, child_admission(athanor_id, child, grandchild_id))

        Arca.Test.LockWait.await_lock_wait!(admit_backend, ["execution_attempts"])
        release(blocker)

        assert {:ok, %{status: "cancelled", settled: settled}} = Task.await(ending, 10_000)
        assert Enum.map(settled, &{&1.id, &1.charges}) == [{child.id, given_back(root, child.id)}]
        assert {:error, :parent_ended} = Task.await(admit, 10_000)
      end)

    refute log =~ "deadlock", log
    refute unboxed(fn -> Arca.Repo.get(Execution, grandchild_id) end)

    assert %Execution{status: "failed", error_message: "Parent execution ended"} =
             unboxed(fn -> Arca.Repo.get!(Execution, child.id) end)

    # The refused admission's charge stays held, unadmitted, until its
    # caller gives it back, as a dispatch does after a refusal.
    assert reservation_state(root) == open_reservation([charge_row(grandchild_id, false)])

    assert :ok =
             unboxed(fn ->
               Arca.BudgetReservations.release(
                 Prima.Actor.in_athanor(athanor_id),
                 reservation_of(root.id),
                 charge_of(grandchild_id)
               )
             end)

    assert reservation_state(root) == open_reservation([])
  end

  # A root, its child, grandchild and great-grandchild, each child charged
  # on the root's reservation under its parent's attempt and admitted.
  defp great_grandparent!(athanor_id) do
    {root, child} = grandparent!(athanor_id)
    grandchild_id = "exec_lock_order_grandchild_#{System.unique_integer([:positive])}"
    great_id = "exec_lock_order_great_#{System.unique_integer([:positive])}"
    on_exit(fn -> unboxed(fn -> Enum.each([great_id, grandchild_id], &delete_run!/1) end) end)

    unboxed(fn ->
      grandchild = charged_child!(athanor_id, child, grandchild_id)
      {root, child, grandchild, charged_child!(athanor_id, grandchild, great_id)}
    end)
  end

  defp own_end(athanor_id, row, status) do
    fn ->
      Arca.Execution.record_end(
        Prima.Actor.in_athanor(athanor_id),
        row.id,
        status,
        %{completed_at: DateTime.utc_now(), duration_ms: 1},
        row.current_attempt,
        Keyword.put(Arca.Test.Actor.stored(), :verify, &Arca.Test.Actor.verify/1)
      )
    end
  end

  defp row_states(rows) do
    unboxed(fn ->
      Map.new(rows, fn row ->
        stored = Arca.Repo.get!(Execution, row.id)
        {row.id, {stored.status, stored.error_message}}
      end)
    end)
  end

  @parent_ended {"failed", "Parent execution ended"}

  test "a descendant's end that holds a deeper row and its ancestor's end waiting on that row never deadlock" do
    athanor_id = Arca.Test.Actor.athanor_id()
    {root, child, grandchild, great} = great_grandparent!(athanor_id)

    assert reservation_state(root) ==
             open_reservation(Enum.map([child, grandchild, great], &charge_row(&1.id, true)))

    log =
      capture_log(fn ->
        blocker = hold_attempt(great.current_attempt)

        # The grandchild's own end takes its row and attempt and waits at
        # its child's attempt; the root's end fences the child and waits on
        # the grandchild's row. Neither holds the reservation while it waits.
        {own, own_backend} = waiting(:own, own_end(athanor_id, grandchild, "completed"))
        Arca.Test.LockWait.await_lock_wait!(own_backend, ["execution_attempts"])
        {ending, ending_backend} = waiting(:ending, root_cancel(athanor_id, root))
        Arca.Test.LockWait.await_lock_wait!(ending_backend, ["parent_execution_id", "FOR UPDATE"])
        release(blocker)

        assert {:ok, %{status: "completed", settled: own_settled}} = Task.await(own, 10_000)

        assert Enum.map(own_settled, &{&1.id, &1.charges}) == [
                 {great.id, given_back(root, great.id)}
               ]

        # The grandchild ended before the root's end read it: the root's end
        # settles the child alone.
        assert {:ok, %{status: "cancelled", settled: settled}} = Task.await(ending, 10_000)
        assert Enum.map(settled, &{&1.id, &1.charges}) == [{child.id, given_back(root, child.id)}]
      end)

    refute log =~ "deadlock", log

    assert row_states([root, child, grandchild, great]) == %{
             root.id => {"cancelled", nil},
             child.id => @parent_ended,
             grandchild.id => {"completed", nil},
             great.id => @parent_ended
           }

    # The grandchild's own charge is its attempt's to give back, as a run
    # gives back its own after its end.
    assert reservation_state(root) == open_reservation([charge_row(grandchild.id, true)])

    assert :ok =
             unboxed(fn ->
               Arca.BudgetReservations.release(
                 Prima.Actor.in_athanor(athanor_id),
                 reservation_of(root.id),
                 charge_of(grandchild.id)
               )
             end)

    assert reservation_state(root) == open_reservation([])
  end

  test "an ancestor's end that holds a descendant's row and the descendant's own end waiting on it never deadlock" do
    athanor_id = Arca.Test.Actor.athanor_id()
    {root, child, grandchild, great} = great_grandparent!(athanor_id)

    log =
      capture_log(fn ->
        blocker = hold_attempt(great.current_attempt)

        # The root's end fences the child and the grandchild and waits at the
        # great-grandchild's attempt; the grandchild's own end waits on its
        # row.
        {ending, ending_backend} = waiting(:ending, root_cancel(athanor_id, root))
        Arca.Test.LockWait.await_lock_wait!(ending_backend, ["execution_attempts"])
        {own, own_backend} = waiting(:own, own_end(athanor_id, grandchild, "completed"))
        Arca.Test.LockWait.await_lock_wait!(own_backend, [~s("executions"), "FOR UPDATE"])
        release(blocker)

        assert {:ok, %{status: "cancelled", settled: settled}} = Task.await(ending, 10_000)

        assert Enum.map(settled, &{&1.id, &1.charges}) ==
                 Enum.map([child, grandchild, great], &{&1.id, given_back(root, &1.id)})

        assert {:error, :not_running} = Task.await(own, 10_000)
      end)

    refute log =~ "deadlock", log

    assert row_states([root, child, grandchild, great]) == %{
             root.id => {"cancelled", nil},
             child.id => @parent_ended,
             grandchild.id => @parent_ended,
             great.id => @parent_ended
           }

    assert reservation_state(root) == open_reservation([])
  end

  test "a lapse of a turn's root and the turn's end wait on each other in one order" do
    actor = Arca.Test.Actor.local()
    budget_id = "bgt_lock_order_#{System.unique_integer([:positive])}"

    {thread, turn} =
      unboxed(fn ->
        {:ok, thread} = Arca.Test.Days.thread(actor)

        {:ok, %{turn: turn}} =
          TurnStorage.accept_message(actor, thread.id, %{
            message: %{author: actor.user_id, sent_by: "person", content: "@aqua go"},
            turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
          })

        {thread, turn}
      end)

    root_id = "exec_lock_order_root_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn ->
        delete_thread!(actor.athanor_id, thread.id)
        delete_run!(root_id)
      end)
    end)

    {turn, attempt} =
      unboxed(fn ->
        {:ok, %{attempt: attempt}} =
          Arca.Execution.admit(
            %{
              id: root_id,
              reference: "agent:local.aqua",
              user_id: actor.user_id,
              athanor_id: actor.athanor_id,
              component_type: "agent",
              kind: "turn",
              turn_id: turn.id,
              origin: :interactive
            },
            reservation: %{budget_id: budget_id, cap: 4},
            grant: Arca.Test.Actor.grant(actor.athanor_id),
            verify: &Arca.Test.Actor.admits/1
          )

        {:ok, started} =
          TurnStorage.start(actor, turn.id, %{
            root_execution_id: root_id,
            attempt: attempt.attempt,
            budget_id: budget_id,
            recovery_limit: 3,
            fence: turn.fence
          })

        {started, attempt.attempt}
      end)

    log =
      capture_log(fn ->
        blocker = hold_attempt(attempt)

        {finish, finish_backend} =
          waiting(:finish, fn ->
            TurnStorage.finish(actor, turn.id, "cancelled", %{
              grant: :stored,
              verify: &Arca.Test.Actor.admits/1,
              fence: turn.fence
            })
          end)

        Arca.Test.LockWait.await_lock_wait!(finish_backend, ["execution_attempts"])

        {lapse, lapse_backend} =
          waiting(:lapse, fn ->
            Arca.Execution.mark_failed_if_running(
              root_id,
              %{@ended | completed_at: DateTime.utc_now()},
              lapse_opts(attempt)
            )
          end)

        Arca.Test.LockWait.await_lock_wait!(lapse_backend, [])
        release(blocker)

        # The turn's end took its root first, so the lapse finds it ended.
        assert {:ok, %{status: "cancelled"}} = Task.await(finish, 10_000)
        assert {0, nil, [], []} = Task.await(lapse, 10_000)
      end)

    refute log =~ "deadlock", log
    assert %Execution{status: "cancelled"} = unboxed(fn -> Arca.Repo.get!(Execution, root_id) end)
  end

  # A turn on a program brain whose start is admitted, with its own post
  # waiting for its delivery (`TurnStorage.carry/3`).
  defp delivering!(actor) do
    unboxed(fn ->
      {:ok, thread} = Arca.Test.Days.thread(actor)

      {:ok, %{turn: turn}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      root_id = "exec_lock_order_#{System.unique_integer([:positive])}"
      budget_id = "bgt_lock_order_#{System.unique_integer([:positive])}"

      {:ok, %{attempt: attempt}} =
        Arca.Execution.admit(
          %{
            id: root_id,
            reference: "agent:local.aqua",
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            component_type: "agent",
            kind: "turn",
            turn_id: turn.id,
            origin: :interactive
          },
          reservation: %{budget_id: budget_id, cap: 4},
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1
        )

      {:ok, turn} =
        TurnStorage.start(actor, turn.id, %{
          root_execution_id: root_id,
          attempt: attempt.attempt,
          budget_id: budget_id,
          recovery_limit: 3,
          fence: turn.fence
        })

      {:ok, turn} = TurnStorage.pin_program(actor, turn.id, "prg_brain", %{fence: turn.fence})

      {:ok, _start} =
        TurnStorage.put_step(actor, turn.id, %{
          purpose: "brain",
          tool: "program",
          action: "start",
          idempotency_key: TurnStorage.admission_key(turn.id),
          dispatch_state: "dispatched",
          fence: turn.fence
        })

      {:ok, [row]} = TurnStorage.brain_posts(actor, turn.id)

      on_exit(fn ->
        unboxed(fn ->
          delete_thread!(actor.athanor_id, thread.id)
          delete_run!(root_id)
        end)
      end)

      record = %{
        fence: turn.fence,
        deliver: "post",
        row_id: row.id,
        generation: 0,
        silence_ms: 60_000
      }

      %{turn: turn, thread: thread, attempt: attempt.attempt, row: row, record: record}
    end)
  end

  test "a delivery's record and the turn's end take the turn before its thread and never " <>
         "deadlock: a record that holds the turn goes first, and the end waits for it" do
    actor = Arca.Test.Actor.local()
    %{turn: turn, thread: thread, row: row, record: record} = delivering!(actor)

    log =
      capture_log(fn ->
        blocker = hold_thread(thread.id)

        {carry, carry_backend} =
          waiting(:carry, fn -> TurnStorage.carry(actor, turn.id, record) end)

        Arca.Test.LockWait.await_lock_wait!(carry_backend, ["threads"])

        {finish, finish_backend} =
          waiting(:finish, fn ->
            TurnStorage.finish(actor, turn.id, "cancelled", %{
              grant: :stored,
              verify: &Arca.Test.Actor.admits/1,
              fence: turn.fence
            })
          end)

        Arca.Test.LockWait.await_lock_wait!(finish_backend, ["turns"])
        release(blocker)

        assert {:ok, %{step: %{kind: "input"}}} = Task.await(carry, 10_000)
        assert {:ok, %{status: "cancelled"}} = Task.await(finish, 10_000)
      end)

    refute log =~ "deadlock", log
    assert unboxed(fn -> Arca.Repo.get!(Message, row.id).carried_by end) != nil
  end

  test "a delivery's record and the turn's end take the turn before its thread and never " <>
         "deadlock: an end that holds the turn goes first, and the record finds the turn over" do
    actor = Arca.Test.Actor.local()
    %{turn: turn, attempt: attempt, row: row, record: record} = delivering!(actor)

    log =
      capture_log(fn ->
        blocker = hold_attempt(attempt)

        {finish, finish_backend} =
          waiting(:finish, fn ->
            TurnStorage.finish(actor, turn.id, "cancelled", %{
              grant: :stored,
              verify: &Arca.Test.Actor.admits/1,
              fence: turn.fence
            })
          end)

        Arca.Test.LockWait.await_lock_wait!(finish_backend, ["execution_attempts"])

        {carry, carry_backend} =
          waiting(:carry, fn -> TurnStorage.carry(actor, turn.id, record) end)

        Arca.Test.LockWait.await_lock_wait!(carry_backend, ["turns"])
        release(blocker)

        assert {:ok, %{status: "cancelled"}} = Task.await(finish, 10_000)
        assert {:error, :not_running} = Task.await(carry, 10_000)
      end)

    refute log =~ "deadlock", log
    assert unboxed(fn -> Arca.Repo.get!(Message, row.id).carried_by end) == nil
  end

  # A member's turn running in its child thread of a fresh room.
  defp running_child_turn!(actor) do
    budget_id = "bgt_lock_order_#{System.unique_integer([:positive])}"
    root_id = "exec_lock_order_child_#{System.unique_integer([:positive])}"

    {room, child, turn} =
      unboxed(fn ->
        {:ok, room} = Arca.Test.Days.thread(actor)
        {:ok, child} = Threads.crew_thread(actor, room.id, "planner")

        {:ok, %{turn: turn}} =
          TurnStorage.accept_message(actor, child.id, %{
            message: %{author: actor.user_id, sent_by: "person", content: "go"},
            turn: %{agent: "planner", requested_by: actor.user_id, origin: :interactive}
          })

        {room, child, turn}
      end)

    on_exit(fn ->
      unboxed(fn ->
        for thread <- [child, room], do: delete_thread!(actor.athanor_id, thread.id)
        delete_run!(root_id)
      end)
    end)

    unboxed(fn ->
      {:ok, %{attempt: attempt}} =
        Arca.Execution.admit(
          %{
            id: root_id,
            reference: "agent:local.planner",
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            component_type: "agent",
            kind: "turn",
            turn_id: turn.id,
            origin: :interactive
          },
          reservation: %{budget_id: budget_id, cap: 4},
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1
        )

      {:ok, started} =
        TurnStorage.start(actor, turn.id, %{
          root_execution_id: root_id,
          attempt: attempt.attempt,
          budget_id: budget_id,
          recovery_limit: 3,
          fence: turn.fence
        })

      %{room: room, child: child, turn: started, attempt: attempt.attempt}
    end)
  end

  @stored %{grant: :stored, verify: &Arca.Test.Actor.admits/1}

  test "a retirement and the end of a turn it would cancel take the turn first and never deadlock" do
    actor = Arca.Test.Actor.local()
    %{child: child, turn: turn, attempt: attempt} = running_child_turn!(actor)

    log =
      capture_log(fn ->
        blocker = hold_attempt(attempt)

        # The end holds its turn and waits on the root.
        {finish, finish_backend} =
          waiting(:finish, fn ->
            TurnStorage.finish(actor, turn.id, "completed", Map.put(@stored, :fence, turn.fence))
          end)

        Arca.Test.LockWait.await_lock_wait!(finish_backend, ["execution_attempts"])

        {retire, retire_backend} =
          waiting(:retire, fn -> Threads.retire(actor, child.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(retire_backend, ["turns"])
        release(blocker)

        # The end took the turn first, so the retirement finds it ended.
        assert {:ok, %{status: "completed"}} = Task.await(finish, 10_000)

        assert {:ok, %{thread: %{retired_at: %DateTime{}}, cancelled: []}} =
                 Task.await(retire, 10_000)
      end)

    refute log =~ "deadlock", log
  end

  test "retention and a report landing on its daily thread take the athanor first and never deadlock" do
    actor = committed_athanor!()

    {daily, workspace} =
      unboxed(fn ->
        {:ok, daily} = Arca.Test.Days.thread(actor)

        {:ok, %{workspace: workspace}} =
          TurnStorage.open_workspace(actor, opening(actor, daily, %{}))

        # Finished, its opening stopped before it started, so no work
        # remains and both are retention's to archive.
        {1, _} =
          Arca.Repo.update_all(from(c in Thread, where: c.id == ^workspace.id),
            set: [workspace_state: "done", workspace_outcome: "done"]
          )

        {1, _} =
          Arca.Repo.update_all(
            from(m in Message, where: m.thread_id == ^workspace.id and m.kind == "opening"),
            set: [status: "expired"]
          )

        {daily, workspace}
      end)

    # Retention takes the athanor's row, then both threads in one statement
    # in id order (`Arca.ThreadStorage.lock_threads!/2`): with the daily
    # thread's row held it waits on a thread row whichever id sorts first,
    # and the two ids, made in one millisecond, may sort either way.
    cutoff = DateTime.add(DateTime.utc_now(), 3600)

    report = %{
      author: "aqua",
      sent_by: "aqua",
      kind: "report",
      workspace_id: workspace.id,
      content: "Done."
    }

    log =
      capture_log(fn ->
        blocker = hold_thread(daily.id)

        # Retention holds the athanor and waits on the daily thread.
        {retention, retention_backend} =
          waiting(:retention, fn -> Threads.archive_idle(actor, cutoff) end)

        Arca.Test.LockWait.await_lock_wait!(retention_backend, ["threads"])

        {landing, landing_backend} =
          waiting(:landing, fn ->
            TurnStorage.accept_message(actor, daily.id, %{message: report})
          end)

        Arca.Test.LockWait.await_lock_wait!(landing_backend, ["athanors"])
        release(blocker)

        # Retention went first and archived both; the report, which starts
        # no work, lands on the archived daily thread after it.
        assert {:ok, 2} = Task.await(retention, 10_000)
        assert {:ok, %{message: %{kind: "report"}, turn: nil}} = Task.await(landing, 10_000)
      end)

    refute log =~ "deadlock", log
    assert {:ok, %{archived_at: %DateTime{}}} = unboxed(fn -> Threads.get(actor, daily.id) end)

    assert {:ok, %{archived_at: %DateTime{}}} =
             unboxed(fn -> Threads.get(actor, workspace.id) end)
  end

  test "a child made while its room is deleted waits for the deletion and finds no room" do
    actor = Arca.Test.Actor.local()
    %{room: room, turn: turn, attempt: attempt} = running_child_turn!(actor)
    turn_id = turn.id

    log =
      capture_log(fn ->
        blocker = hold_attempt(attempt)

        # The deletion holds the athanor and waits on the child turn's root.
        {deletion, deletion_backend} =
          waiting(:deletion, fn -> Threads.delete(actor, room.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(deletion_backend, ["execution_attempts"])

        {creation, creation_backend} =
          waiting(:creation, fn -> Threads.crew_thread(actor, room.id, "builder") end)

        Arca.Test.LockWait.await_lock_wait!(creation_backend, ["athanors"])
        release(blocker)

        assert {:ok, %{cancelled: [%{turn_id: ^turn_id}]}} = Task.await(deletion, 10_000)
        assert {:error, :not_found} = Task.await(creation, 10_000)
      end)

    refute log =~ "deadlock", log
    assert unboxed(fn -> Threads.children(actor, room.id) end) == []
  end

  test "an opening takes its asking turn before the athanor's row, so a takeover of that turn never deadlocks it" do
    actor = committed_athanor!()
    {:ok, daily} = unboxed(fn -> Arca.Test.Days.thread(actor) end)
    turn = running!(actor, daily, "aqua")

    verify = paused_verify()

    log =
      capture_log(fn ->
        # The takeover holds the turn and is about to read the standing.
        {takeover, _backend} =
          waiting(:takeover, fn ->
            TurnStorage.takeover(actor, turn.id, %{
              fence: turn.fence,
              grant: :stored,
              verify: verify
            })
          end)

        assert_receive {:verifying, verifier}, 5_000

        {opening, opening_backend} =
          waiting(:opening, fn ->
            TurnStorage.open_workspace(
              actor,
              opening(actor, daily, %{turn: %{id: turn.id, fence: turn.fence}})
            )
          end)

        Arca.Test.LockWait.await_lock_wait!(opening_backend, ["turns"])
        send(verifier, :verify)

        # The takeover moved the fence, so the opening it held off finds
        # its turn superseded.
        assert {:ok, %{fence: fence}} = Task.await(takeover, 10_000)
        assert fence == turn.fence + 1
        assert {:error, :superseded} = Task.await(opening, 10_000)
      end)

    refute log =~ "deadlock", log
  end

  test "a step write in a crew member's thread under a workspace thread takes no lock on the athanor's row" do
    actor = committed_athanor!()
    {:ok, daily} = unboxed(fn -> Arca.Test.Days.thread(actor) end)

    {:ok, %{workspace: workspace}} =
      unboxed(fn -> TurnStorage.open_workspace(actor, opening(actor, daily, %{})) end)

    {:ok, child} = unboxed(fn -> Threads.crew_thread(actor, workspace.id, "planner") end)
    turn = running!(actor, child, "planner")
    standing = hold_standing(actor.athanor_id)

    step =
      Task.async(fn ->
        unboxed(fn ->
          TurnStorage.put_step(actor, turn.id, %{
            kind: "model",
            idempotency_key: "model:lock-order",
            fence: turn.fence
          })
        end)
      end)

    # It lands while the athanor's row is held, so it never asked for it.
    assert {:ok, {:ok, %{kind: "model"}}} = Task.yield(step, 5_000)
    release(standing)
  end

  test "a deletion takes the turns it stops before the athanor's row, so a completion's standing check never deadlocks it" do
    actor = committed_athanor!()
    {:ok, room} = unboxed(fn -> Arca.Test.Days.thread(actor) end)
    {:ok, child} = unboxed(fn -> Threads.crew_thread(actor, room.id, "planner") end)
    turn = running!(actor, child, "planner")

    verify = paused_verify()

    log =
      capture_log(fn ->
        # The completion holds the child's turn and is about to read the
        # standing.
        {completion, _backend} =
          waiting(:completion, fn ->
            TurnStorage.finish(actor, turn.id, "completed", %{
              fence: turn.fence,
              grant: :stored,
              verify: verify
            })
          end)

        assert_receive {:verifying, verifier}, 5_000

        {deletion, deletion_backend} =
          waiting(:deletion, fn -> Threads.delete(actor, room.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(deletion_backend, ["turns"])
        send(verifier, :verify)

        # The deletion waited on the turn without the athanor's row, so
        # the completion read its standing and ended the turn first.
        assert {:ok, %{status: "completed"}} = Task.await(completion, 10_000)
        assert {:ok, %{cancelled: []}} = Task.await(deletion, 10_000)
      end)

    refute log =~ "deadlock", log
    assert {:error, :not_found} = unboxed(fn -> Threads.get(actor, room.id) end)
  end

  test "a retirement and a deletion take a crew thread's turns in one order, by when each was accepted" do
    actor = committed_athanor!()
    {:ok, room} = unboxed(fn -> Arca.Test.Days.thread(actor) end)
    {:ok, child} = unboxed(fn -> Threads.crew_thread(actor, room.id, "planner") end)
    [lower, higher] = Enum.sort_by([accepted!(actor, child), accepted!(actor, child)], & &1.id)

    # The lower id accepted later: by id and by acceptance the two turns
    # stand in opposite orders.
    unboxed(fn ->
      {1, _} =
        Arca.Repo.update_all(from(t in Turn, where: t.id == ^lower.id),
          set: [accepted_at: DateTime.add(higher.accepted_at, 1, :second)]
        )
    end)

    log =
      capture_log(fn ->
        blocker = hold_turn(higher.id)

        # The retirement waits on the earlier-accepted turn, holding none.
        {retire, retire_backend} =
          waiting(:retire, fn -> Threads.retire(actor, child.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(retire_backend, ["turns"])

        {deletion, deletion_backend} =
          waiting(:deletion, fn -> Threads.delete(actor, room.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(deletion_backend, ["turns"])
        release(blocker)

        # Both took the earlier-accepted turn first, so the retirement went
        # first with both and the deletion followed with nothing to cancel.
        assert {:ok, %{thread: %{retired_at: %DateTime{}}, cancelled: cancelled}} =
                 Task.await(retire, 10_000)

        assert length(cancelled) == 2
        assert {:ok, %{cancelled: []}} = Task.await(deletion, 10_000)
      end)

    refute log =~ "deadlock", log
  end

  # A room with a crew member's thread holding one accepted turn, that
  # turn held by a third transaction.
  defp member_turn_held! do
    actor = committed_athanor!()
    {:ok, room} = unboxed(fn -> Arca.Test.Days.thread(actor) end)
    {:ok, child} = unboxed(fn -> Threads.crew_thread(actor, room.id, "planner") end)
    turn = accepted!(actor, child)
    %{actor: actor, room: room, child: child, turn: turn, blocker: hold_turn(turn.id)}
  end

  test "a retirement that a deletion of its room goes before finds no thread, and writes nothing" do
    %{actor: actor, room: room, child: child, turn: turn, blocker: blocker} = member_turn_held!()
    turn_id = turn.id

    log =
      capture_log(fn ->
        {deletion, deletion_backend} =
          waiting(:deletion, fn -> Threads.delete(actor, room.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(deletion_backend, ["turns"])

        {retire, retire_backend} =
          waiting(:retire, fn -> Threads.retire(actor, child.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(retire_backend, ["turns"])
        release(blocker)

        assert {:ok, %{cancelled: [%{turn_id: ^turn_id}]}} = Task.await(deletion, 10_000)
        assert {:error, :not_found} = Task.await(retire, 10_000)
      end)

    refute log =~ "MatchError", log
    assert {:error, :not_found} = unboxed(fn -> Threads.get(actor, child.id) end)
  end

  test "a deletion that a retirement of its member's thread goes before removes the retired thread" do
    %{actor: actor, room: room, child: child, turn: turn, blocker: blocker} = member_turn_held!()
    turn_id = turn.id

    log =
      capture_log(fn ->
        {retire, retire_backend} =
          waiting(:retire, fn -> Threads.retire(actor, child.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(retire_backend, ["turns"])

        {deletion, deletion_backend} =
          waiting(:deletion, fn -> Threads.delete(actor, room.id, @stored) end)

        Arca.Test.LockWait.await_lock_wait!(deletion_backend, ["turns"])
        release(blocker)

        assert {:ok, %{thread: %{retired_at: %DateTime{}}, cancelled: [%{turn_id: ^turn_id}]}} =
                 Task.await(retire, 10_000)

        assert {:ok, %{cancelled: []}} = Task.await(deletion, 10_000)
      end)

    refute log =~ "deadlock", log
    assert {:error, :not_found} = unboxed(fn -> Threads.get(actor, child.id) end)
    assert {:error, :not_found} = unboxed(fn -> Threads.get(actor, room.id) end)
  end

  # A workspace thread with a crew thread under it, each holding a running
  # turn whose root has its own reservation, the workspace turn's first by
  # id. Under the workspace turn's root runs a child holding its charge;
  # under the crew turn's, one running and one that ended itself and kept
  # its charge, as a run's own end gives back none of its own: the sweep
  # reclaims that one, its holder's attempt being terminal.
  defp two_turns_at_work! do
    actor = committed_athanor!()
    athanor_id = actor.athanor_id
    n = System.unique_integer([:positive])
    {:ok, daily} = unboxed(fn -> Arca.Test.Days.thread(actor) end)

    {:ok, %{workspace: workspace}} =
      unboxed(fn -> TurnStorage.open_workspace(actor, opening(actor, daily, %{})) end)

    {:ok, crew} = unboxed(fn -> Threads.crew_thread(actor, workspace.id, "planner") end)
    a = running!(actor, workspace, "aqua", "exec_lock_order_a_#{n}")
    b = running!(actor, crew, "planner", "exec_lock_order_b_#{n}")

    unboxed(fn ->
      [a_root, b_root] = Enum.map([a, b], &Arca.Repo.get!(Execution, &1.root_execution_id))
      a_child = charged_child!(athanor_id, a_root, "exec_lock_order_a_child_#{n}")
      b_child = charged_child!(athanor_id, b_root, "exec_lock_order_b_child_#{n}")
      b_done = charged_child!(athanor_id, b_root, "exec_lock_order_b_done_#{n}")
      {:ok, %{status: "completed", settled: []}} = own_end(athanor_id, b_done, "completed").()

      %{
        actor: actor,
        workspace: workspace,
        crew: crew,
        a: a,
        b: b,
        a_root: a_root,
        b_root: b_root,
        a_child: a_child,
        b_child: b_child,
        b_done: b_done
      }
    end)
  end

  defp stop(%{actor: actor, workspace: workspace}),
    do: fn -> TurnStorage.stop_work(actor, workspace.id, Map.put(@stored, :error, "stopped")) end

  defp sweep(%{actor: actor}),
    do: fn -> Arca.BudgetReservations.sweep(Prima.Actor.in_athanor(actor.athanor_id)) end

  # Every row of the two turns and their trees as the stop and the sweep
  # left them, whole: each turn's status and error, each run's status,
  # error and its attempt's state, and each reservation.
  defp work_state(work) do
    unboxed(fn ->
      turns =
        Map.new([work.a, work.b], fn turn ->
          stored = Arca.Repo.get!(Turn, turn.id)
          {turn.id, {stored.status, stored.error}}
        end)

      runs =
        Map.new([work.a_root, work.b_root, work.a_child, work.b_child, work.b_done], fn row ->
          stored = Arca.Repo.get!(Execution, row.id)
          attempt = Arca.Repo.get_by!(ExecutionAttempt, attempt: stored.current_attempt)
          {row.id, {stored.status, stored.error_message, attempt.state}}
        end)

      %{turns: turns, runs: runs}
    end)
    |> Map.put(:reservations, %{
      work.a_root.id => reservation_state(work.a_root),
      work.b_root.id => reservation_state(work.b_root)
    })
  end

  defp assert_stopped(work, stopped, swept, log) do
    refute log =~ "deadlock", log
    assert {:ok, %{cancelled: cancelled, aborted: []}} = stopped
    assert swept == {:ok, {:ok, 1}}

    assert Enum.map(cancelled, fn entry ->
             {entry.turn_id, entry.thread_id, entry.steps,
              Enum.map(entry.settled, &{&1.id, &1.status, &1.error_message, &1.charges})}
           end) == [
             {work.a.id, work.workspace.id, [],
              [
                {work.a_child.id, "failed", "Parent execution ended",
                 given_back(work.a_root, work.a_child.id)}
              ]},
             {work.b.id, work.crew.id, [],
              [
                {work.b_child.id, "failed", "Parent execution ended",
                 given_back(work.b_root, work.b_child.id)}
              ]}
           ]

    closed = %{charged: 0, cap: 4, released: true, charges: []}

    assert work_state(work) == %{
             turns: %{
               work.a.id => {"cancelled", "stopped"},
               work.b.id => {"cancelled", "stopped"}
             },
             runs: %{
               work.a_root.id => {"cancelled", "stopped", "cancelled"},
               work.b_root.id => {"cancelled", "stopped", "cancelled"},
               work.a_child.id => {"failed", "Parent execution ended", "failed"},
               work.b_child.id => {"failed", "Parent execution ended", "failed"},
               work.b_done.id => {"completed", nil, "completed"}
             },
             reservations: %{work.a_root.id => closed, work.b_root.id => closed}
           }
  end

  test "a stop that ends several turns takes every turn's rows before any reservation, so a sweep never deadlocks it" do
    work = two_turns_at_work!()

    assert reservation_state(work.a_root) == open_reservation([charge_row(work.a_child.id, true)])

    assert reservation_state(work.b_root) ==
             open_reservation([
               charge_row(work.b_child.id, true),
               charge_row(work.b_done.id, true)
             ])

    {{stopped, swept}, log} =
      with_log(fn ->
        blocker = hold(from(e in Execution, where: e.id == ^work.b_root.id))

        # The stop ends the workspace's turn and waits on the crew turn's
        # root, holding no reservation: the sweep, which reclaims the
        # crew turn's ended child and so takes that turn's reservation,
        # finds the workspace turn's free and lands while the stop waits.
        {stop, stop_backend} = waiting(:stop, stop(work))
        Arca.Test.LockWait.await_lock_wait!(stop_backend, [~s("executions"), "FOR UPDATE"])
        {sweep, _backend} = waiting(:sweep, sweep(work))
        swept = Task.yield(sweep, 2_000)
        release(blocker)
        stopped = Task.await(stop, 10_000)
        {stopped, swept || Task.yield(sweep, 10_000)}
      end)

    assert_stopped(work, stopped, swept, log)
  end

  test "a sweep takes the reservations it writes in one pass by id, so a stop that ends several turns never deadlocks it" do
    work = two_turns_at_work!()
    blocker = hold(from(r in BudgetReservation, where: r.id == ^reservation_of(work.a_root.id)))

    {{stopped, swept}, log} =
      with_log(fn ->
        # The stop has taken every row of both turns and waits on the
        # workspace turn's reservation, the first by id; the sweep, which
        # reclaims a charge on the crew turn's, waits on it too, holding
        # neither reservation.
        {stop, stop_backend} = waiting(:stop, stop(work))
        Arca.Test.LockWait.await_lock_wait!(stop_backend, [~s("budget_reservations")])
        {sweep, sweep_backend} = waiting(:sweep, sweep(work))

        Arca.Test.LockWait.await_lock_wait!(sweep_backend, [
          ~s("budget_reservations"),
          "FOR UPDATE"
        ])

        release(blocker)
        {Task.await(stop, 10_000), Task.yield(sweep, 10_000)}
      end)

    assert_stopped(work, stopped, swept, log)
  end
end
