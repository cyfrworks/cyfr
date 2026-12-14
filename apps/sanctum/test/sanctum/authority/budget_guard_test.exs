# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BudgetGuardTest do
  @moduledoc """
  Every slot is held under its key and comes back once: by its key,
  whoever releases it, or at its holder's death, whichever comes first,
  and a later release of the same key gives back nothing. A process holds
  as many slots as it takes, each under its own key, and a guard that is
  not running hands out none. The slots outlive the guard: one that starts
  again watches every live holder, and gives back, slot and charge, a
  holder that died while it was down.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Arca.Test.SuiteBoot
  alias Prima.Authority.Budget
  alias Sanctum.Authority.BudgetCounter
  alias Sanctum.Authority.BudgetGuard

  setup do
    {:ok, budget: Budget.new(2)}
  end

  defp in_flight(budget), do: Sanctum.TestContext.invoke_budget(budget).in_flight

  # The whole of what a running guard holds of `budget`: its count, and
  # each slot's key, holder, charge and whether the guard's own live
  # monitor watches it.
  defp held(budget) do
    refs = :sys.get_state(BudgetGuard).refs

    instance_id = SuiteBoot.instance_id()

    slots =
      for {^instance_id, id, key, holder, charge, ref} <- BudgetCounter.held(),
          id == budget.id,
          do: {key, holder, charge, Map.get(refs, ref) == {instance_id, id, key}}

    %{in_flight: in_flight(budget), slots: slots}
  end

  # A waiting call's charge row on a root's reservation of its own, the
  # budget that names the reservation, and the charge the guard gives back.
  defp charged! do
    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create(SuiteBoot.instance(), %{
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        name: "Guard",
        slug: "guard-#{System.unique_integer([:positive])}",
        created_by: "system"
      })

    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Sanctum.Context.internal(SuiteBoot.instance(),
          athanor_id: athanor.id,
          scope: :athanor,
          via: :system
        )
      )

    budget = Budget.new(1)

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        SuiteBoot.instance(),
        %{
          id: Prima.UUID7.execution_id(),
          reference: "r:local.guard:0.1.0",
          user_id: "usr_guard",
          athanor_id: athanor.id,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: budget.id, cap: 1},
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(SuiteBoot.instance(), &1)
      )

    actor = Prima.Actor.in_athanor(SuiteBoot.instance(), athanor.id)

    :ok =
      Arca.BudgetReservations.charge(
        actor,
        budget.id,
        %{id: "chg_w", attempt: attempt.attempt, holder_execution_id: nil},
        1
      )

    {actor, budget, {actor, budget.id, "chg_w"}}
  end

  # The guard stopped, put back however the test ends.
  defp stop_guard! do
    on_exit(fn -> Supervisor.restart_child(Sanctum.Supervisor, BudgetGuard) end)
    :ok = Supervisor.terminate_child(Sanctum.Supervisor, BudgetGuard)
  end

  defp start_guard!,
    do: {:ok, _pid} = Supervisor.restart_child(Sanctum.Supervisor, BudgetGuard)

  # A holder the test drives, killed when the test ends whether or not it
  # passed: an unlinked holder outlives a failed assertion otherwise. The
  # cleanup returns once the holder is gone and the guard holds no slot of
  # it.
  defp spawn_holder(fun) do
    pid = spawn(fun)

    on_exit(fn ->
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end

      wait_until(
        fn -> not Enum.any?(BudgetCounter.held(), &match?({_, _, _, ^pid, _, _}, &1)) end,
        2_000,
        "the guard's handling of the holder's death"
      )
    end)

    pid
  end

  # A process that takes the slots `keys` name, each a key or a key and
  # its charge, and waits.
  defp holding!(budget, keys) do
    test_pid = self()

    holder =
      spawn_holder(fn ->
        for key <- keys do
          {key, charge} = if is_binary(key), do: {key, nil}, else: key
          :ok = BudgetGuard.acquire(SuiteBoot.instance(), budget, key, self(), charge)
        end

        send(test_pid, :held)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :held, 1_000
    holder
  end

  # A holder as `holding!/2` makes, which marks each of its slots as one
  # whose charge row was written, as its take of the row does.
  defp holding_marked!(budget, keys) do
    test_pid = self()

    holder =
      spawn_holder(fn ->
        for key <- keys do
          :ok = BudgetGuard.acquire(SuiteBoot.instance(), budget, key, self())
          :ok = BudgetGuard.charge_written(SuiteBoot.instance(), budget.id, key)
        end

        send(test_pid, :held)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :held, 1_000
    holder
  end

  defp kill!(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
    # The guard's own `:DOWN` is in its mailbox by now; a synchronous call
    # drains past it.
    :sys.get_state(BudgetGuard)
  end

  test "a brutally killed holder's slot is given back by its death", %{budget: budget} do
    holder = holding!(budget, ["chg_a"])
    assert in_flight(budget) == 1

    # The untrappable kill — the exact signal `Task.shutdown(:brutal_kill)`
    # sends, which skips every `after` in the holder.
    Process.exit(holder, :kill)
    wait_until(fn -> in_flight(budget) == 0 end, 2_000, "the killed holder's slot to come back")
  end

  test "a process holding two slots of one budget has both guarded, each by its key", %{
    budget: budget
  } do
    holder = holding!(budget, ["chg_a", "chg_b"])
    assert in_flight(budget) == 2

    assert {:error, :invoke_budget_exhausted} =
             BudgetGuard.acquire(SuiteBoot.instance(), budget, "chg_c", self())

    # One goes back by its key, the other at the holder's death.
    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_a")
    assert in_flight(budget) == 1
    kill!(holder)
    assert in_flight(budget) == 0
  end

  test "a slot goes back once by its key, whoever releases it: a later release and its holder's death give back nothing",
       %{budget: budget} do
    holder = holding!(budget, ["chg_a"])
    _sibling = holding!(budget, ["chg_b"])
    assert in_flight(budget) == 2

    # Released by its key from another process, as a settlement releases
    # the slot of a descendant it settled.
    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_a")
    assert in_flight(budget) == 1

    # The holder's own late release, and then its death, find no slot:
    # the sibling's stays counted.
    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_a")
    kill!(holder)
    assert in_flight(budget) == 1
  end

  test "a key that holds a slot is that slot: taking it again takes nothing more", %{
    budget: budget
  } do
    _holder = holding!(budget, ["chg_a", "chg_a"])
    assert in_flight(budget) == 1
    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_a")
    assert in_flight(budget) == 0
  end

  test "a budget is its CYFR's: another CYFR naming its budget id and key releases and takes over none of its slots, and takes its own, counted apart" do
    budget = Budget.new(1)

    other = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    holder = holding!(budget, ["chg_a"])
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    :ok = BudgetGuard.release(other, budget.id, "chg_a")
    :ok = BudgetGuard.release_after_exit(other, budget.id, "chg_a", :shutdown)
    assert :released = BudgetGuard.handover(other, budget, "chg_a", holder, self())
    assert BudgetCounter.lookup(other, budget.id, "chg_a") == nil
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    # The suite's CYFR's budget is full; the other's, of the same id, is
    # empty, and its slot under the same key is its own.
    assert :ok = BudgetGuard.acquire(other, budget, "chg_a", self())
    assert BudgetCounter.in_flight(other.id, budget.id) == 1
    assert {pid, nil, _ref} = BudgetCounter.lookup(other, budget.id, "chg_a")
    assert pid == self()
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    :ok = BudgetGuard.release(other, budget.id, "chg_a")
    assert BudgetCounter.in_flight(other.id, budget.id) == 0
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}
  end

  test "a slot answers only to the opening that took it: a later opening of its CYFR releases, takes over and takes again nothing of it",
       %{budget: budget} do
    later = %{SuiteBoot.instance() | activation: Prima.Instance.new_activation()}

    holder = holding!(budget, ["chg_a"])

    :ok = BudgetGuard.release(later, budget.id, "chg_a")
    :ok = BudgetGuard.release_after_exit(later, budget.id, "chg_a", :shutdown)
    assert :released = BudgetGuard.handover(later, budget, "chg_a", holder, self())

    assert {:error, :invoke_budget_exhausted} =
             BudgetGuard.acquire(later, budget, "chg_a", self())

    assert BudgetCounter.lookup(later, budget.id, "chg_a") == nil
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}
  end

  test "a key of no slot gives back nothing", %{budget: budget} do
    _holder = holding!(budget, ["chg_a"])
    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_none")
    :ok = BudgetGuard.release(SuiteBoot.instance(), "bgt_other", "chg_a")
    assert in_flight(budget) == 1
  end

  test "a guard that is not running hands out no slot, and one that starts again keeps every live hold and its monitor" do
    budget = Budget.new(1)
    holder = holding!(budget, ["chg_a"])
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    stop_guard!()

    assert {:error, :invoke_budget_exhausted} =
             BudgetGuard.acquire(SuiteBoot.instance(), budget, "chg_b", self())

    assert :released = BudgetGuard.handover(SuiteBoot.instance(), budget, "chg_a", holder, self())

    # The live holder's slot is watched again, and still counts.
    start_guard!()
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    assert {:error, :invoke_budget_exhausted} =
             BudgetGuard.acquire(SuiteBoot.instance(), budget, "chg_b", self())

    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    # Its death, seen by the new guard's monitor, gives it back.
    kill!(holder)
    assert held(budget) == %{in_flight: 0, slots: []}
    assert :ok = BudgetGuard.acquire(SuiteBoot.instance(), budget, "chg_b", self())
    assert held(budget) == %{in_flight: 1, slots: [{"chg_b", self(), nil, true}]}
    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_b")
    assert held(budget) == %{in_flight: 0, slots: []}
  end

  test "a waiting holder that died while no guard ran is given back, slot and charge, as the guard starts" do
    Arca.Test.Sandbox.setup!(%{async: false})
    {actor, budget, charge} = charged!()
    holder = holding!(budget, [{"chg_w", charge}])
    assert held(budget) == %{in_flight: 1, slots: [{"chg_w", holder, charge, true}]}
    assert {:ok, [%{id: "chg_w"}]} = Arca.BudgetReservations.charges(actor, budget.id)

    stop_guard!()
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}, 1_000
    budget_id = budget.id

    instance_id = SuiteBoot.instance_id()

    assert [{^instance_id, ^budget_id, "chg_w", ^holder, ^charge, _ref}] =
             Enum.filter(BudgetCounter.held(), &(elem(&1, 1) == budget_id))

    start_guard!()

    wait_until(
      fn ->
        Arca.BudgetReservations.charges(actor, budget.id) == {:ok, []} and
          Task.Supervisor.children(Sanctum.TaskSupervisor) == [] and
          in_flight(budget) == 0
      end,
      5_000,
      "the dead holder's charge to be given back"
    )

    assert held(budget) == %{in_flight: 0, slots: []}
    assert %{charged: 0} = Arca.BudgetReservations.lookup(actor, budget.id)
  end

  test "a guard that dies while it gives back a dead waiting holder's charge leaves the slot to the next guard, which gives back both" do
    Arca.Test.Sandbox.setup!(%{async: false})
    {actor, budget, charge} = charged!()
    holder = holding!(budget, [{"chg_w", charge}])
    guard = Process.whereis(BudgetGuard)

    # The barrier: the task supervisor the give-back is started under is
    # held, so the guard's request to start it waits in its mailbox.
    tasks = Process.whereis(Sanctum.TaskSupervisor)
    :ok = :sys.suspend(tasks)
    on_exit(fn -> if Process.alive?(tasks), do: :sys.resume(tasks) end)

    Process.exit(holder, :kill)

    wait_until(
      fn ->
        {:messages, messages} = Process.info(tasks, :messages)
        Enum.any?(messages, &match?({:"$gen_call", {^guard, _}, _}, &1))
      end,
      5_000,
      "the guard's request to give the charge back"
    )

    # The guard dies there, and so does the request it made: the
    # supervisor is killed with it in its mailbox and starts again empty.
    stop_guard!()
    Process.exit(tasks, :kill)

    wait_until(
      fn -> Process.whereis(Sanctum.TaskSupervisor) not in [nil, tasks] end,
      5_000,
      "the task supervisor started again"
    )

    start_guard!()

    wait_until(
      fn ->
        Arca.BudgetReservations.charges(actor, budget.id) == {:ok, []} and
          Task.Supervisor.children(Sanctum.TaskSupervisor) == [] and
          in_flight(budget) == 0
      end,
      5_000,
      "the next guard to give the dead holder's charge back"
    )

    assert held(budget) == %{in_flight: 0, slots: []}

    assert %{charged: 0, cap: 1, root_execution_id: root} =
             Arca.BudgetReservations.lookup(actor, budget.id)

    assert {:ok, []} = Arca.BudgetReservations.charges(actor, budget.id)

    # The budget is whole: its one slot and its one charge are taken again.
    assert :ok = BudgetGuard.acquire(SuiteBoot.instance(), budget, "chg_next", self())
    %{current_attempt: attempt} = Arca.Repo.get!(Arca.Schemas.Execution, root)

    assert :ok =
             Arca.BudgetReservations.charge(
               actor,
               budget.id,
               %{id: "chg_next", attempt: attempt, holder_execution_id: nil},
               1
             )

    :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_next")
  end

  # The table is the guard's to write: its keeper hands it to the process
  # registered as the guard and to no other, whether a guard runs or not.
  test "the keeper hands its table to the registered guard alone: a stray's claim is refused, " <>
         "with a guard running and with none" do
    keeper = Process.whereis(BudgetCounter)
    guard = Process.whereis(BudgetGuard)
    assert :ets.info(BudgetCounter, :owner) == guard
    assert stray_claim() == {{:error, :not_the_guard}, false}
    assert :ets.info(BudgetCounter, :owner) == guard

    stop_guard!()
    assert :ets.info(BudgetCounter, :owner) == keeper
    assert stray_claim() == {{:error, :not_the_guard}, false}
    assert :ets.info(BudgetCounter, :owner) == keeper

    start_guard!()
    assert :ets.info(BudgetCounter, :owner) == Process.whereis(BudgetGuard)
  end

  # The keeper and the guard are restarted each on its own: a keeper that
  # starts again while the guard owns the table is named its heir again,
  # so neither the keeper's end nor the guard's after it loses a slot.
  test "the keeper's end loses no slot, and the guard's end after it neither", %{budget: budget} do
    holder = holding!(budget, ["chg_a", "chg_b"])
    keeper = Process.whereis(BudgetCounter)
    guard = Process.whereis(BudgetGuard)

    ref = Process.monitor(keeper)
    Process.exit(keeper, :kill)
    assert_receive {:DOWN, ^ref, :process, ^keeper, :killed}, 1_000
    wait_until(fn -> Process.whereis(BudgetCounter) not in [nil, keeper] end, 5_000, "a keeper")

    assert Process.whereis(BudgetGuard) == guard
    assert :ets.info(BudgetCounter, :owner) == guard

    assert held(budget) == %{
             in_flight: 2,
             slots: [{"chg_a", holder, nil, true}, {"chg_b", holder, nil, true}]
           }

    assert BudgetGuard.acquire(SuiteBoot.instance(), budget, "chg_c", self()) ==
             {:error, :invoke_budget_exhausted}

    ref = Process.monitor(guard)
    Process.exit(guard, :kill)
    assert_receive {:DOWN, ^ref, :process, ^guard, :killed}, 1_000
    wait_until(fn -> Process.whereis(BudgetGuard) not in [nil, guard] end, 5_000, "a guard")

    assert held(budget) == %{
             in_flight: 2,
             slots: [{"chg_a", holder, nil, true}, {"chg_b", holder, nil, true}]
           }

    kill!(holder)
    assert held(budget) == %{in_flight: 0, slots: []}
  end

  # A keeper that starts while the guard owns the table and is too busy to
  # answer within a call's timeout starts all the same, creating no table
  # of its own, and is named the table's heir once the guard answers: a
  # keeper that failed its start there would be restarted against
  # `Sanctum.Supervisor`'s restart limit for as long as the guard is busy.
  # It is started under the test's own supervisor, so that limit is never
  # spent here.
  test "a keeper that starts while the guard is too busy to answer starts, and is named heir once it answers",
       %{budget: budget} do
    holder = holding!(budget, ["chg_a"])
    guard = Process.whereis(BudgetGuard)

    on_exit(fn ->
      if Process.alive?(guard), do: :sys.resume(guard)
      Supervisor.restart_child(Sanctum.Supervisor, BudgetCounter)
    end)

    :ok = Supervisor.terminate_child(Sanctum.Supervisor, BudgetCounter)
    :ok = :sys.suspend(guard)
    keeper = start_supervised!(BudgetCounter)
    assert :ets.info(BudgetCounter, :owner) == guard
    :ok = :sys.resume(guard)

    wait_until(
      fn -> :ets.info(BudgetCounter, :heir) == keeper end,
      15_000,
      "the keeper named the table's heir"
    )

    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    # The guard's end after that passes the table to this keeper, and the
    # guard that starts again takes it back with its slot.
    ref = Process.monitor(guard)
    Process.exit(guard, :kill)
    assert_receive {:DOWN, ^ref, :process, ^guard, :killed}, 1_000
    wait_until(fn -> Process.whereis(BudgetGuard) not in [nil, guard] end, 5_000, "a guard")
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    kill!(holder)
    assert held(budget) == %{in_flight: 0, slots: []}
  end

  # A guard that ends before it reads a new keeper's request takes the
  # table with it, its heir being the keeper before. The guard that starts
  # next is handed an empty table, rather than refused one, and the
  # supervisor stands.
  test "a guard that ends before it reads a new keeper's request leaves the next guard an empty table, and the supervisor standing",
       %{budget: budget} do
    {tree, watch} = own_tree!()
    holder = holding!(budget, ["chg_a"])
    guard = Process.whereis(BudgetGuard)

    ended = Process.whereis(BudgetCounter)

    :ok = :sys.suspend(guard)
    end_now!(ended)
    keeper = replaced!(BudgetCounter, ended)

    wait_until(
      fn ->
        {:messages, messages} = Process.info(guard, :messages)
        {:"$gen_cast", {:adopt_keeper, keeper}} in messages
      end,
      5_000,
      "the new keeper's request"
    )

    end_one!(:guard)

    refute_received {:DOWN, ^watch, :process, ^tree, _reason}
    assert Process.whereis(BudgetCounter) == keeper
    assert :ets.info(BudgetCounter, :owner) == Process.whereis(BudgetGuard)
    assert :ets.info(BudgetCounter, :heir) == keeper
    assert held(budget) == %{in_flight: 0, slots: []}

    kill!(holder)
    back_to_sanctum!()
  end

  # The slots are lost only when the guard ends while no living keeper is
  # its heir: one end at a time, each waited for, loses none, and the two
  # ended together lose them all. The supervisor stands through every one.
  test "after any order of single ends a live holder keeps its slots, after both at once none, and the supervisor stands",
       %{budget: budget} do
    {tree, watch} = own_tree!()
    holder = holding!(budget, ["chg_a", "chg_b"])
    both = %{in_flight: 2, slots: [{"chg_a", holder, nil, true}, {"chg_b", holder, nil, true}]}

    for order <- [
          [:keeper, :guard],
          [:guard, :keeper],
          [:keeper, :keeper, :guard]
        ] do
      Enum.each(order, &end_one!/1)
      assert held(budget) == both, inspect(order)
    end

    keeper = Process.whereis(BudgetCounter)
    guard = Process.whereis(BudgetGuard)

    # Both end before the supervisor restarts either.
    :ok = :sys.suspend(tree)

    try do
      end_now!(keeper)
      end_now!(guard)
    after
      :ok = :sys.resume(tree)
    end

    replaced!(BudgetCounter, keeper)
    replaced!(BudgetGuard, guard)
    wait_until(fn -> :ets.info(BudgetCounter, :owner) == Process.whereis(BudgetGuard) end)
    assert held(budget) == %{in_flight: 0, slots: []}

    refute_received {:DOWN, ^watch, :process, ^tree, _reason}
    kill!(holder)
    back_to_sanctum!()
  end

  # The keeper and the guard under a supervisor of this test's, which
  # restarts them as `Sanctum.Supervisor` does, each on its own and at
  # most ten times a minute, so a test that ends them several times spends
  # none of Sanctum's restarts. Sanctum's own are stopped first and started
  # again by `back_to_sanctum!/0`, or when the test ends. Answers the
  # supervisor and a monitor on it.
  defp own_tree! do
    on_exit(fn ->
      Supervisor.restart_child(Sanctum.Supervisor, BudgetCounter)
      Supervisor.restart_child(Sanctum.Supervisor, BudgetGuard)
    end)

    :ok = Supervisor.terminate_child(Sanctum.Supervisor, BudgetGuard)
    :ok = Supervisor.terminate_child(Sanctum.Supervisor, BudgetCounter)

    tree =
      start_supervised!(%{
        id: :budget_tree,
        type: :supervisor,
        restart: :temporary,
        start:
          {Supervisor, :start_link,
           [
             [BudgetCounter, BudgetGuard],
             [strategy: :one_for_one, max_restarts: 10, max_seconds: 60]
           ]}
      })

    {tree, Process.monitor(tree)}
  end

  # The test's tree stopped, and Sanctum's keeper and guard started again,
  # in that order, before the holders' cleanup reads the table.
  defp back_to_sanctum! do
    :ok = stop_supervised!(:budget_tree)
    {:ok, _keeper} = Supervisor.restart_child(Sanctum.Supervisor, BudgetCounter)
    {:ok, _guard} = Supervisor.restart_child(Sanctum.Supervisor, BudgetGuard)
    assert Process.alive?(Process.whereis(Sanctum.Supervisor))
  end

  # One end, waited for until its replacement holds what it holds: a
  # guard that owns the table, or a keeper that is its heir.
  defp end_one!(:keeper) do
    keeper = Process.whereis(BudgetCounter)
    end_now!(keeper)
    replaced = replaced!(BudgetCounter, keeper)
    wait_until(fn -> :ets.info(BudgetCounter, :heir) == replaced end, 5_000, "the keeper heir")
  end

  defp end_one!(:guard) do
    guard = Process.whereis(BudgetGuard)
    end_now!(guard)
    replaced = replaced!(BudgetGuard, guard)
    wait_until(fn -> :ets.info(BudgetCounter, :owner) == replaced end, 5_000, "the guard owner")
  end

  defp end_now!(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  # The process registered as `name` once it is another than `ended`.
  defp replaced!(name, ended) do
    wait_until(fn -> Process.whereis(name) not in [nil, ended] end, 5_000, inspect(name))
    Process.whereis(name)
  end

  # A process that is not the guard asks the keeper for the table: what it
  # was answered, and whether it then owned the table.
  defp stray_claim do
    test = self()

    spawn(fn ->
      send(test, {:claimed, BudgetCounter.claim(), :ets.info(BudgetCounter, :owner) == self()})
    end)

    assert_receive {:claimed, answer, owned}, 1_000
    {answer, owned}
  end

  test "a release with no guard running releases directly", %{budget: budget} do
    holder = holding!(budget, ["chg_a"])
    assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

    stop_guard!()
    assert :ok = BudgetGuard.release(SuiteBoot.instance(), budget.id, "chg_a")
    assert in_flight(budget) == 0
    assert BudgetCounter.lookup(SuiteBoot.instance(), budget.id, "chg_a") == nil

    start_guard!()
    kill!(holder)
    assert held(budget) == %{in_flight: 0, slots: []}
  end

  describe "release_after_exit/4: what a release the guard did not answer means for the slot" do
    test "a timeout does not release: the queued message still will", %{budget: budget} do
      holder = holding!(budget, ["chg_a"])

      # The guard is alive and the release is in its mailbox; only the
      # reply was given up on, and the guard still releases the slot.
      assert :ok =
               BudgetGuard.release_after_exit(
                 SuiteBoot.instance(),
                 budget.id,
                 "chg_a",
                 {:timeout,
                  {GenServer, :call,
                   [BudgetGuard, {:release, SuiteBoot.instance(), budget.id, "chg_a"}, 5000]}}
               )

      assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}
    end

    test "an exit that means the call never landed releases directly", %{budget: budget} do
      _holder = holding!(budget, ["chg_a"])

      assert :ok =
               BudgetGuard.release_after_exit(
                 SuiteBoot.instance(),
                 budget.id,
                 "chg_a",
                 {:noproc, {GenServer, :call, []}}
               )

      assert held(budget) == %{in_flight: 0, slots: []}
    end

    test "a guard that died mid-handling still gives the slot back", %{budget: budget} do
      holder = holding!(budget, ["chg_a"])

      assert :ok =
               BudgetGuard.release_after_exit(SuiteBoot.instance(), budget.id, "chg_a", :shutdown)

      assert held(budget) == %{in_flight: 0, slots: []}

      # The holder's later death finds no slot of its monitor.
      kill!(holder)
      assert held(budget) == %{in_flight: 0, slots: []}
    end
  end

  describe "charge_written/3: the mark a settlement gives a slot back by" do
    test "a mark stays with its slot through a guard's restart, and goes with it at its holder's death, once",
         %{budget: budget} do
      instance = SuiteBoot.instance()
      holder = holding_marked!(budget, ["chg_a"])
      assert BudgetGuard.charge_written?(instance, budget.id, "chg_a")

      # The mark lives in the slot's row, which outlives the guard.
      stop_guard!()
      start_guard!()
      assert BudgetGuard.charge_written?(instance, budget.id, "chg_a")
      assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}

      kill!(holder)
      assert held(budget) == %{in_flight: 0, slots: []}
      refute BudgetGuard.charge_written?(instance, budget.id, "chg_a")
      :ok = BudgetGuard.release(instance, budget.id, "chg_a")
      assert in_flight(budget) == 0
    end

    test "no process but the guard writes the table: a mark, a take or a give-back made elsewhere raises, and every slot stands",
         %{budget: budget} do
      instance = SuiteBoot.instance()
      holder = holding!(budget, ["chg_a"])

      assert_raise ArgumentError, fn ->
        BudgetCounter.charge_written(instance, budget.id, "chg_a")
      end

      assert_raise ArgumentError, fn ->
        :ets.update_element(BudgetCounter, {instance.id, budget.id, "chg_a"}, {6, true})
      end

      assert_raise ArgumentError, fn ->
        BudgetCounter.take(instance, budget, "chg_b", self(), nil)
      end

      assert_raise ArgumentError, fn -> BudgetCounter.release(instance, budget.id, "chg_a") end

      refute BudgetGuard.charge_written?(instance, budget.id, "chg_a")
      assert held(budget) == %{in_flight: 1, slots: [{"chg_a", holder, nil, true}]}
    end

    # The guard marks a slot for its holder, which took the charge row the
    # mark stands for (`Sanctum.Authority.take_charge/5`), and for no one
    # else: a process holding nothing names another's key and marks nothing.
    test "a mark is set only for a slot its asker holds", %{budget: budget} do
      instance = SuiteBoot.instance()
      holder = holding!(budget, ["chg_a"])

      :ok = BudgetGuard.charge_written(instance, budget.id, "chg_a")
      refute BudgetGuard.charge_written?(instance, budget.id, "chg_a")

      marker = holding_marked!(budget, ["chg_b"])
      assert BudgetGuard.charge_written?(instance, budget.id, "chg_b")

      assert held(budget) == %{
               in_flight: 2,
               slots: [{"chg_a", holder, nil, true}, {"chg_b", marker, nil, true}]
             }
    end

    test "a slot given back before its mark is not marked, and nothing is taken", %{
      budget: budget
    } do
      instance = SuiteBoot.instance()
      holder = holding!(budget, ["chg_a"])
      kill!(holder)

      :ok = BudgetGuard.charge_written(instance, budget.id, "chg_a")
      refute BudgetGuard.charge_written?(instance, budget.id, "chg_a")
      assert held(budget) == %{in_flight: 0, slots: []}
    end
  end

  describe "handover/5" do
    test "the slot moves: the old holder's death releases nothing, the new holder's releases it",
         %{budget: budget} do
      from = holding!(budget, ["chg_a"])

      to =
        spawn_holder(fn ->
          receive do
            :never -> :ok
          end
        end)

      assert :ok = BudgetGuard.handover(SuiteBoot.instance(), budget, "chg_a", from, to)

      kill!(from)
      assert in_flight(budget) == 1

      Process.exit(to, :kill)
      wait_until(fn -> in_flight(budget) == 0 end, 2_000, "the new holder's slot to come back")
    end

    test "a slot its holder already gave back, or one another holds, is not taken over", %{
      budget: budget
    } do
      from = holding!(budget, ["chg_a"])
      other = holding!(budget, ["chg_b"])
      kill!(from)
      assert in_flight(budget) == 1

      assert :released = BudgetGuard.handover(SuiteBoot.instance(), budget, "chg_a", from, self())
      assert :released = BudgetGuard.handover(SuiteBoot.instance(), budget, "chg_b", from, self())

      assert held(budget) == %{in_flight: 1, slots: [{"chg_b", other, nil, true}]}
    end
  end
end
