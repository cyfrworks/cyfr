# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BudgetGuardTest do
  @moduledoc """
  Every slot is held under its key and comes back once: by its key,
  whoever releases it, or at its holder's death, whichever comes first,
  and a later release of the same key gives back nothing. A process holds
  as many slots as it takes, each under its own key, and a guard that is
  not running hands out none.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Prima.Authority.Budget
  alias Sanctum.Authority.BudgetGuard

  setup do
    {:ok, budget: Budget.new(2)}
  end

  defp in_flight(budget), do: Sanctum.TestContext.invoke_budget(budget).in_flight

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
        fn ->
          not Enum.any?(
            Map.values(:sys.get_state(BudgetGuard).slots),
            &match?({_, _, ^pid, _}, &1)
          )
        end,
        2_000,
        "the guard's handling of the holder's death"
      )
    end)

    pid
  end

  # A process that takes the slots `keys` name and waits.
  defp holding!(budget, keys) do
    test_pid = self()

    holder =
      spawn_holder(fn ->
        for key <- keys, do: :ok = BudgetGuard.acquire(budget, key, self())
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
    assert {:error, :invoke_budget_exhausted} = BudgetGuard.acquire(budget, "chg_c", self())

    # One goes back by its key, the other at the holder's death.
    :ok = BudgetGuard.release(budget.id, "chg_a")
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
    :ok = BudgetGuard.release(budget.id, "chg_a")
    assert in_flight(budget) == 1

    # The holder's own late release, and then its death, find no slot:
    # the sibling's stays counted.
    :ok = BudgetGuard.release(budget.id, "chg_a")
    kill!(holder)
    assert in_flight(budget) == 1
  end

  test "a key that holds a slot is that slot: taking it again takes nothing more", %{
    budget: budget
  } do
    _holder = holding!(budget, ["chg_a", "chg_a"])
    assert in_flight(budget) == 1
    :ok = BudgetGuard.release(budget.id, "chg_a")
    assert in_flight(budget) == 0
  end

  test "a key of no slot gives back nothing", %{budget: budget} do
    _holder = holding!(budget, ["chg_a"])
    :ok = BudgetGuard.release(budget.id, "chg_none")
    :ok = BudgetGuard.release("bgt_other", "chg_a")
    assert in_flight(budget) == 1
  end

  test "a guard that is not running hands out no slot, and one that starts again counts from nothing",
       %{budget: budget} do
    _holder = holding!(budget, ["chg_a"])
    assert in_flight(budget) == 1

    on_exit(fn -> Supervisor.restart_child(Sanctum.Supervisor, BudgetGuard) end)
    :ok = Supervisor.terminate_child(Sanctum.Supervisor, BudgetGuard)

    assert {:error, :invoke_budget_exhausted} = BudgetGuard.acquire(budget, "chg_b", self())
    assert :released = BudgetGuard.handover(budget, "chg_a", self(), self())
    assert :ok = BudgetGuard.release(budget.id, "chg_a")

    {:ok, _pid} = Supervisor.restart_child(Sanctum.Supervisor, BudgetGuard)
    assert in_flight(budget) == 0
    assert :ok = BudgetGuard.acquire(budget, "chg_b", self())
    assert in_flight(budget) == 1
    :ok = BudgetGuard.release(budget.id, "chg_b")
  end

  describe "handover/4" do
    test "the slot moves: the old holder's death releases nothing, the new holder's releases it",
         %{budget: budget} do
      from = holding!(budget, ["chg_a"])

      to =
        spawn_holder(fn ->
          receive do
            :never -> :ok
          end
        end)

      assert :ok = BudgetGuard.handover(budget, "chg_a", from, to)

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

      assert :released = BudgetGuard.handover(budget, "chg_a", from, self())
      assert :released = BudgetGuard.handover(budget, "chg_b", from, self())

      assert {_ref, _budget, ^other, nil} =
               :sys.get_state(BudgetGuard).slots[{budget.id, "chg_b"}]
    end
  end
end
