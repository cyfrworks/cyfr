# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AttemptSlotWaitTest do
  @moduledoc """
  A run whose row ends while it is queued for its execution slot leaves the
  queue when the row ends, and is never started.

  A task is a child admitted as a reagent's runner asks for one
  (`Opus.admit_child/5`): its attempt waits for its slot in the admitting
  process, and is claimed for and handed to a runner of the scripted
  worker service once it holds one. A root is dispatched for real
  (`Opus.run_root/4`) to that service. The service sits behind a gate
  that tells the test every `start` and `kill` it is asked for, with every
  free slot of the boot's `Opus.Slots` held by the test, so a run is
  queued until the test frees one. A cancel is `Opus.cancel/2`. What a
  queued task holds is counted at each host-side authority: the node's
  budget count, the reservation's charge rows and the execution slots.

  The cancel and the grant race in three orders, each forced by holding one
  side: the cancel whole before a task's grant; the grant between the
  cancel's terminal write and its stop; and the grant whole before the
  cancel of a root, which lands while its start is on its way to the
  worker service. In each the slot goes back once and no runner claims
  the cancelled run, and a task's sibling keeps what it holds.

  A queued task leaves the same way when its parent's end settles its
  row and when its admitting process is killed, and gives back what it
  held when it waits its slot wait out. An attempt whose row ended before it was asked
  for its slot does not queue. And a background root cancelled while it
  is queued under its athanor's full share leaves its place to the next
  in line.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.TwoServices, only: [root!: 3, with_child_id: 2]
  import Prima.Test.Wait

  alias Opus.{Attempt, Dispatch, Record}
  alias Prima.Slots
  alias Cyfr.Test.{AttemptFixtures, ScriptedWorker, ScriptedWorkerListener}
  alias Prima.Test.AuthorityFixtures

  @moduletag :capture_log

  @node "r:local.slot-wait"
  @ref "r:local.slot-wait:1.0.0"
  @slots Opus.Slots
  @runner "runner_slot_wait"
  @cancelled "Execution cancelled"
  @lapsed "Execution terminated: runner stopped without cleanup"

  # The scripted worker service behind a gate: each `start` and `kill` it
  # is asked for is told to the test first, a `start` waits at the gate
  # while it is closed, and a kill the test holds is answered only once the
  # test lets it go, the runner killed meanwhile. A hold ends with the test
  # as well: every kill of a held run waits, and one the test never lets go
  # would otherwise hold the listener's stop. Served under the scripted
  # service's id, so its requests are signed and its runners attach as that
  # service's.
  defmodule Gate do
    @moduledoc false
    @behaviour Prima.WorkerAPI

    def start_link(test),
      do:
        Agent.start_link(fn -> %{test: test, closed: false, held_kills: MapSet.new()} end,
          name: __MODULE__
        )

    def close, do: Agent.update(__MODULE__, &%{&1 | closed: true})

    def open(handler) do
      Agent.update(__MODULE__, &%{&1 | closed: false})
      send(handler, :open)
    end

    # The kill of `execution_id` kills its runner and then waits, telling
    # the test `{:killed, execution_id, handler}`, until the test sends the
    # handler `:proceed`: whoever asked for the kill is held after it.
    def hold_kill(execution_id),
      do: Agent.update(__MODULE__, &%{&1 | held_kills: MapSet.put(&1.held_kills, execution_id)})

    @impl true
    def start(token, input, sealed_keys) do
      {:ok, %{execution_id: sent}} = Prima.Assignment.read(token)
      {:ok, {_cyfr, id}} = Prima.Instance.Wire.decode(sent)
      %{test: test, closed: closed?} = Agent.get(__MODULE__, & &1)
      send(test, {:start, id, self()})

      if closed?, do: hold(test, :open)

      ScriptedWorker.start(token, input, sealed_keys)
    end

    @impl true
    def kill(execution_id) do
      %{test: test, held_kills: held} = Agent.get(__MODULE__, & &1)
      {:ok, {_cyfr, id}} = Prima.Instance.Wire.decode(execution_id)
      send(test, {:kill, id})
      answer = ScriptedWorker.kill(execution_id)

      if MapSet.member?(held, id) do
        send(test, {:killed, id, self()})
        hold(test, :proceed)
      end

      answer
    end

    defp hold(test, word) do
      ref = Process.monitor(test)

      receive do
        ^word -> :ok
        {:DOWN, ^ref, :process, ^test, _reason} -> :ok
      end

      Process.demonitor(ref, [:flush])
    end

    @impl true
    def status, do: ScriptedWorker.status()
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "slot_wait_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage, cyfr: :locus_runtime_workers]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, run_dir})
    ctx = Sanctum.TestContext.local(:prism)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(@slots, Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id))

      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "slot-wait", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    # The rate window and the unreaped notes are this boot's, not the
    # sandbox's: every run of these tests draws on them.
    ScriptedWorker.fresh_limits!(ctx, [@ref])

    {:ok, ctx: ctx}
  end

  # ---------------------------------------------------------------------------
  # A queued task
  # ---------------------------------------------------------------------------

  # A root at the fixture's caller whose manifest declares an edge to the
  # reagent its children run: an invoke no edge declares is refused.
  defp slot_authority do
    caller = AuthorityFixtures.caller_ref()

    nodes = %{
      caller => %{
        "limits" => AuthorityFixtures.limits_map(),
        "edges" => %{"@ingress" => %{}, "r:local.slot-wait" => %{}}
      },
      "r:local.slot-wait" => %{"limits" => AuthorityFixtures.limits_map(), "edges" => %{}}
    }

    {:ok, blob} = Prima.Authority.Blob.parse(%{"canonical" => "jcs-1", "nodes" => nodes})

    {:ok, authority} =
      Prima.Authority.root(
        %{source_ref: caller, activation: %{caller => "sha256:slot-wait"}},
        blob,
        ceiling: AuthorityFixtures.ceiling()
      )

    authority
  end

  describe "a task queued for its execution slot" do
    setup %{ctx: ctx} do
      serve!([])
      authority = slot_authority()
      root = root!(ctx, authority, cap: 2)
      before = Slots.status(@slots).child_active

      # A sibling of the same root, claimed for its runner and holding its
      # slot, its budget slot and its charge row throughout.
      assert {{:ok, _claimed}, sibling} = admit!(ctx, authority, root)
      assert %{state: "running", claimed_by: @runner} = attempt(ctx, sibling)

      filler = fill_slots!()
      test = self()
      waiter = Task.async(fn -> admit!(ctx, authority, root, notify: test) end)
      assert_receive {:child_admitted, queued}, 10_000

      wait_until(
        fn -> Slots.status(@slots).queued_by_class.child == 1 end,
        10_000,
        "a queued task"
      )

      # Admitted, charged and waiting: the sibling and the queued task each
      # hold a budget slot and a charge row, and the sibling alone a slot.
      assert %{state: "running", claimed_by: nil} = attempt(ctx, queued)
      held = %{ctx: ctx, authority: authority, children: before + filler.held}
      assert accounting(held) == expected(held, [sibling, queued], 1)

      {:ok,
       held: held,
       authority: authority,
       root: root,
       sibling: sibling,
       queued: queued,
       waiter: waiter,
       filler: filler}
    end

    test "cancelled, it gives back its budget slot and charge row at the cancel, takes no slot freed later and is never claimed",
         %{ctx: ctx, held: held, sibling: sibling, queued: queued, waiter: waiter, filler: filler} do
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, queued)

      # At the cancel, with every slot still held: nothing was granted.
      assert {{:error, @cancelled}, ^queued} = Task.await(waiter, 10_000)

      wait_until(
        fn -> Attempt.whereis(instance(), queued) == nil end,
        10_000,
        "the queued attempt stopped"
      )

      assert_accounting(held, [sibling], 1)
      assert_slots(%{available: 0, queued: 0})
      assert %{state: "cancelled", claimed_by: nil} = attempt(ctx, queued)

      # The next slot freed is nobody's.
      release_slots!(filler, 1)

      wait_until(
        fn -> Slots.status(@slots).available == 1 end,
        10_000,
        "the freed slot stayed free"
      )

      assert_accounting(%{held | children: held.children - 1}, [sibling], 1)

      # No worker service was asked anything of the cancelled run, and none
      # started a runner for a task: each runs in its parent's.
      refute_received {:start, ^queued, _handler}
      refute_received {:kill, ^queued}
      assert ScriptedWorker.calls() == []
    end

    test "cancelled twice, and stopped again, it gives back once: its sibling keeps what it holds, and one more task fits",
         %{
           ctx: ctx,
           held: held,
           authority: authority,
           root: root,
           sibling: sibling,
           queued: queued,
           waiter: waiter,
           filler: filler
         } do
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, queued)
      assert {{:error, @cancelled}, ^queued} = Task.await(waiter, 10_000)
      assert_accounting(held, [sibling], 1)

      # The cancel again, and the stop it ends with delivered again.
      assert {:error, :not_cancellable} = Opus.cancel(ctx, queued)
      assert :ok = Dispatch.stop(instance(), queued)
      assert_accounting(held, [sibling], 1)
      assert is_pid(Attempt.whereis(instance(), sibling))

      # The root's two tasks are the sibling and one more: not one short
      # (the queued task's hold came back), not one over (the sibling's did
      # not come back with it).
      release_slots!(filler, filler.held)

      assert {{:ok, _claimed}, third} = admit!(ctx, authority, root)
      assert %{state: "running", claimed_by: @runner} = attempt(ctx, third)

      assert {{:error, {:invoke_denied, :invoke_budget_exhausted}}, _refused} =
               admit!(ctx, authority, root)

      assert_accounting(%{held | children: held.children - filler.held}, [sibling, third], 2)
    end

    test "whose row ends before the grant and whose stop comes after it gives the granted slot straight back",
         %{ctx: ctx, held: held, sibling: sibling, queued: queued, waiter: waiter, filler: filler} do
      # The cancel, held between its terminal write and its stop: the row
      # is cancelled, and the attempt has not been told.
      assert {:ok, %{status: :cancelled}} = Record.cancel(ctx, queued)
      assert %{queued: 1} = Slots.status(@slots)

      # The grant: the attempt reads its row before it answers, and the
      # slot goes back instead of being claimed for a runner.
      release_slots!(filler, 1)
      assert {{:error, @cancelled}, ^queued} = Task.await(waiter, 10_000)

      wait_until(
        fn -> Attempt.whereis(instance(), queued) == nil end,
        10_000,
        "the queued attempt stopped"
      )

      wait_until(
        fn -> Slots.status(@slots).available == 1 end,
        10_000,
        "the granted slot came back"
      )

      assert_accounting(%{held | children: held.children - 1}, [sibling], 1)

      # The rest of the cancel finds nothing to stop and releases nothing.
      assert :ok = Dispatch.stop(instance(), queued)
      assert_accounting(%{held | children: held.children - 1}, [sibling], 1)
      assert_slots(%{available: 1, queued: 0})

      assert %{state: "cancelled", claimed_by: nil} = attempt(ctx, queued)
      refute_received {:start, ^queued, _handler}
      refute_received {:kill, ^queued}
    end

    test "whose parent is cancelled leaves the queue with its parent's end, and takes no slot the kill of its sibling's runner frees",
         %{ctx: ctx, held: held, root: root, sibling: sibling, queued: queued, waiter: waiter} do
      ended = "Parent execution ended"

      # The sibling's runner is killed, once by its attempt, told its row
      # ended, and once by the cancel's stop before it answers
      # (`Opus.Dispatch.stop/2`), and each kill is held at the worker
      # service: the queued task leaves the queue with its parent's end
      # while the sibling still holds its slot, and the slot those kills
      # free is offered to no one queued.
      Gate.hold_kill(sibling)
      cancel = Task.async(fn -> Opus.cancel(ctx, root.id) end)
      assert_receive {:killed, ^sibling, first}, 10_000

      wait_until(
        fn -> Slots.status(@slots).queued == 0 end,
        10_000,
        "the queued task left the queue with its parent's end"
      )

      assert is_pid(Attempt.whereis(instance(), sibling))
      send(first, :proceed)
      assert_receive {:killed, ^sibling, second}, 10_000
      send(second, :proceed)
      assert {:ok, %{cancelled: true}} = Task.await(cancel, 10_000)

      wait_until(
        fn -> Attempt.whereis(instance(), sibling) == nil end,
        10_000,
        "the sibling's attempt stopped"
      )

      # Its row had ended by then: the slot went back, and it was claimed
      # for no runner.
      assert {{:error, ^ended}, ^queued} = Task.await(waiter, 10_000)

      wait_until(
        fn -> Attempt.whereis(instance(), queued) == nil end,
        10_000,
        "the queued attempt stopped"
      )

      assert %{state: "failed", claimed_by: nil} = attempt(ctx, queued)
      assert_accounting(held, [], 0)
      assert_slots(%{available: 1, queued: 0})

      # Only the task that had a runner had it killed.
      assert_received {:kill, ^sibling}
      refute_received {:start, ^queued, _handler}
      refute_received {:kill, ^queued}
    end

    test "whose admitting process is killed gives back at the kill, with no slot freed",
         %{ctx: ctx, held: held, sibling: sibling, queued: queued, waiter: waiter} do
      assert Task.shutdown(waiter, :brutal_kill) == nil

      wait_until(
        fn -> Attempt.whereis(instance(), queued) == nil end,
        10_000,
        "the queued attempt stopped"
      )

      assert_accounting(held, [sibling], 1)
      assert_slots(%{available: 0, queued: 0})
      assert %{state: "lapsed", claimed_by: nil} = attempt(ctx, queued)

      assert %{status: "failed", error_message: @lapsed} =
               Arca.Repo.get!(Arca.Schemas.Execution, queued)

      refute_received {:start, ^queued, _handler}
      refute_received {:kill, ^queued}
    end

    test "that waits out its slot is closed failed and gives back what it held",
         %{
           ctx: ctx,
           held: held,
           authority: authority,
           root: root,
           sibling: sibling,
           queued: queued,
           waiter: waiter
         } do
      # The cancelled task makes room under the root's cap for a task
      # whose slot wait is a second long, which it waits out.
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, queued)
      assert {{:error, @cancelled}, ^queued} = Task.await(waiter, 10_000)

      assert {{:error, refusal}, timed_out} =
               admit!(ctx, authority, root,
                 parent_deadline: System.system_time(:millisecond) + 1_000
               )

      assert refusal == Slots.refusal(:timeout)

      wait_until(
        fn -> Attempt.whereis(instance(), timed_out) == nil end,
        10_000,
        "the timed-out attempt stopped"
      )

      assert %{state: "failed", claimed_by: nil} = attempt(ctx, timed_out)
      assert_accounting(held, [sibling], 1)
      assert_slots(%{available: 0, queued: 0})
      refute_received {:start, ^timed_out, _handler}
    end
  end

  # ---------------------------------------------------------------------------
  # A root granted its slot
  # ---------------------------------------------------------------------------

  describe "a root queued for its execution slot" do
    setup do
      serve!([:hang])
      :ok
    end

    test "granted its slot and cancelled while its start is on its way gives the slot back once, and its runner's attach is refused",
         %{ctx: ctx} do
      roots = Slots.status(@slots).root_active
      filler = fill_slots!()
      id = Prima.UUID7.execution_id()
      waiter = Task.async(fn -> Opus.run_root(ctx, @ref, input(), execution_id: id) end)

      wait_until(
        fn -> Slots.status(@slots).queued_by_class.root == 1 end,
        10_000,
        "a queued root"
      )

      # The grant first: the row is live, so the start sets off, and is held
      # at the worker service's door. A root takes no slot of the children's
      # reserve, so one more than the reserve is freed.
      reserve = Slots.status(@slots).child_reserve
      Gate.close()
      release_slots!(filler, reserve + 1)
      assert_receive {:start, ^id, handler}, 10_000
      assert_slots(%{available: reserve, root_active: roots + 1})

      # The cancel lands on an attempt that holds its slot and has no
      # runner yet: it gives back the slot, once, and kills nothing, since
      # the start it would reach has not answered.
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, id)

      wait_until(
        fn -> Attempt.whereis(instance(), id) == nil end,
        10_000,
        "the cancelled attempt stopped"
      )

      assert_slots(%{available: reserve + 1, root_active: roots})
      refute_received {:kill, ^id}

      # The start arrives after all. The row refuses its runner's claim, so
      # no runner attaches, and the waiter answers the row and has the
      # runner killed.
      Gate.open(handler)
      assert {:error, @cancelled} = Task.await(waiter, 10_000)
      assert_receive {:kill, ^id}, 10_000

      wait_until(
        fn -> match?({:ok, %{attempts: []}}, ScriptedWorker.status()) end,
        10_000
      )

      assert ScriptedWorker.calls() == []
      assert %{state: "cancelled", claimed_by: nil} = attempt(ctx, id)
      assert_slots(%{available: reserve + 1, queued: 0, root_active: roots})
    end
  end

  # ---------------------------------------------------------------------------
  # A row that ended first
  # ---------------------------------------------------------------------------

  describe "an attempt whose row ended before it was asked for its slot" do
    test "does not wait for one: no stop found it, so it reads its row", %{ctx: ctx} do
      # A row ended before its attempt was registered is told to nobody:
      # the terminal write alone, as a parent's end lands when its
      # child's admission commits.
      fixture = AttemptFixtures.attached!(ctx: ctx, attach: false)
      assert {:ok, %{status: :cancelled}} = Record.cancel(ctx, fixture.execution_id)
      assert Process.alive?(fixture.pid)

      # With no slot free, and a slot wait far longer than the answer is
      # given to come: it is answered without queueing.
      fill_slots!()
      watch = Process.monitor(fixture.pid)
      asked = Task.async(fn -> Attempt.take_slot(fixture.pid, :child, 60_000) end)
      assert Task.await(asked, 10_000) == :closed
      assert_receive {:DOWN, ^watch, :process, _pid, :normal}, 5_000
      assert_slots(%{available: 0, queued: 0})
    end
  end

  # ---------------------------------------------------------------------------
  # A queued root
  # ---------------------------------------------------------------------------

  describe "a background root queued under its athanor's full share" do
    setup do
      serve!([{:output, %{"ran" => true}}])
      :ok
    end

    test "cancelled, it frees its place: the next waiter of the athanor takes the share freed next",
         %{ctx: ctx} do
      # Background work stops at half the athanor's cap: with that half
      # held, the athanor's background roots queue in order.
      share = Slots.background_ceiling(Slots.status(@slots).key_max)
      key = Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      holders = for _ <- 1..share, do: hold!(key, :background)

      first = Prima.UUID7.execution_id()
      first_task = Task.async(fn -> background(ctx, first) end)
      wait_until(fn -> Slots.status(@slots).queued_by_class.background == 1 end, 10_000)

      second = Prima.UUID7.execution_id()
      second_task = Task.async(fn -> background(ctx, second) end)
      wait_until(fn -> Slots.status(@slots).queued_by_class.background == 2 end, 10_000)

      # The first in line is cancelled: it leaves the queue at the cancel.
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, first)
      assert {:error, @cancelled} = Task.await(first_task, 10_000)
      wait_until(fn -> Slots.status(@slots).queued_by_class.background == 1 end, 10_000)

      # One share freed is the second's: it runs to its end.
      send(hd(holders), :release)
      assert {:ok, %{status: :completed}} = Task.await(second_task, 30_000)

      assert_receive {:start, ^second, _handler}
      refute_received {:start, ^first, _handler}
      refute_received {:kill, ^first}
      assert [%{execution_id: ^second}] = ScriptedWorker.calls()

      Enum.each(tl(holders), &send(&1, :release))

      wait_until(
        fn -> Map.get(Slots.status(@slots).keys, key, 0) == 0 end,
        10_000,
        "the athanor's share came back"
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Work
  # ---------------------------------------------------------------------------

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp input, do: %{"function" => "api#run", "args" => %{}}

  # The scripted service, reached through the gate.
  defp serve!(script) do
    start_supervised!({ScriptedWorker, ref: @node, script: script})
    start_supervised!(%{id: Gate, start: {Gate, :start_link, [self()]}})

    listener =
      start_supervised!({ScriptedWorkerListener, worker: Gate, service: ScriptedWorker.service()})

    gate = ScriptedWorkerListener.url(listener)
    scripted = ScriptedWorker.service()

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      Enum.map(Application.get_env(:cyfr, :locus_runtime_workers), fn
        %{id: ^scripted} = entry -> %{entry | url: gate}
        entry -> entry
      end)
    )
  end

  # A task of `root`, asked for as a reagent's runner asks
  # (`Opus.admit_child/5`): its step charges the root's budget, its charge
  # row is taken in the root's reservation, and its attempt waits in the
  # calling process for a child's execution slot, then is claimed for and
  # handed to a runner of the scripted service, which runs nothing. A
  # `:parent_deadline` caps its timeout, and so its slot wait. With
  # `:notify`, that process is told `{:child_admitted, id}` at its
  # admission. Answers what the admission answered and the task's id, nil
  # for one refused before its admission.
  defp admit!(ctx, authority, root, opts \\ []) do
    {:ok, worker} = Dispatch.worker(@ref)

    with_child_id(
      fn ->
        Opus.admit_child(
          authority,
          @ref,
          nil,
          input(),
          [
            ctx: ctx,
            parent_execution_id: root.id,
            attempt: root.attempt,
            declared_needs: [],
            child_key: "key_#{System.unique_integer([:positive])}",
            runner: @runner,
            service_id: worker.service,
            boot_id: worker.boot,
            worker: worker.endpoint
          ] ++ Keyword.take(opts, [:parent_deadline])
        )
      end,
      Keyword.get(opts, :notify)
    )
  end

  defp background(ctx, id) do
    Opus.run_root(ctx, @ref, input(),
      execution_id: id,
      class: :background
    )
  end

  # ---------------------------------------------------------------------------
  # The accounting
  # ---------------------------------------------------------------------------

  # What each host-side authority counts for the root: the node's budget
  # count, the reservation's count and its charge rows by the task that
  # holds each, and the children's execution slots.
  defp accounting(%{ctx: ctx, authority: authority}) do
    budget = authority.budget.id
    {:ok, charges} = Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), budget)

    %{
      in_flight: Sanctum.TestContext.invoke_budget(authority).in_flight,
      charged: Arca.BudgetReservations.lookup(Sanctum.Context.actor(ctx), budget).charged,
      charges: charges |> Enum.map(& &1.holder_execution_id) |> Enum.sort(),
      child_slots: Slots.status(@slots).child_active
    }
  end

  # `tasks` each hold a budget slot and a charge row, and `slots` of them an
  # execution slot, beside the `children` slots held otherwise.
  defp expected(%{children: children}, tasks, slots) do
    %{
      in_flight: length(tasks),
      charged: length(tasks),
      charges: Enum.sort(tasks),
      child_slots: children + slots
    }
  end

  # A stopping attempt gives back what it held after its waiter has its
  # answer, so the accounting is polled, and then asserted so a failure
  # shows what it was.
  defp assert_accounting(held, tasks, slots) do
    expected = expected(held, tasks, slots)

    try do
      wait_until(fn -> accounting(held) == expected end, 10_000)
    rescue
      ExUnit.AssertionError -> :ok
    end

    assert accounting(held) == expected
  end

  # The slots hear of a holder's end after its attempt has stopped, so their
  # counts are polled too.
  defp assert_slots(expected) do
    counts = fn -> Map.take(Slots.status(@slots), Map.keys(expected)) end

    try do
      wait_until(fn -> counts.() == expected end, 10_000)
    rescue
      ExUnit.AssertionError -> :ok
    end

    assert counts.() == expected
  end

  defp attempt(ctx, id), do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

  # Every free execution slot, held by one process until `release_slots!/2`
  # gives it back or the test ends.
  defp fill_slots! do
    free = Slots.status(@slots).available

    # The test's supervisor owns the holder and stops it before any on_exit
    # callback runs: linked to the test process it ended with it, and a stop
    # from a callback that met it ending exited.
    holder =
      start_supervised!(
        Supervisor.child_spec(
          {Agent,
           fn ->
             for _ <- 1..free//1 do
               {:ok, ref} = Slots.acquire(@slots, nil, :child, wait_ms: 0)
               ref
             end
           end},
          id: :slot_holder
        )
      )

    assert Slots.status(@slots).available == 0
    %{holder: holder, held: free}
  end

  defp release_slots!(%{holder: holder}, count) do
    Agent.update(holder, fn refs ->
      {released, kept} = Enum.split(refs, count)
      Enum.each(released, &Slots.release(@slots, &1))
      kept
    end)
  end

  # A process holding one slot of `class` for `key` until told to release,
  # linked so a failing test takes it down.
  defp hold!(key, class) do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, ref} = Slots.acquire(@slots, key, class, wait_ms: 0)
        send(test, {:holding, self()})

        receive do
          :release -> Slots.release(@slots, ref)
        end
      end)

    assert_receive {:holding, ^pid}, 5_000
    pid
  end
end
