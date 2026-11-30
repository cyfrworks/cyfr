# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.ParentEndTest do
  @moduledoc """
  A run's end settles its descendants: every owning terminal write fails
  each descendant still open under the run, with its charge, in its own
  transaction (`Arca.Execution.settle_descendants!/2`), and Opus then
  stops what runs each and gives each live budget slot back once, by its
  charge (`Opus.Dispatch.settled/1`).

  Each path is checked with the real runner: a formula's cancel and
  completion, a root's lapse and a turn's end; a grandchild whose
  admission reaches CYFR after its grandparent ended; the closer gone
  between its commit and its stop; the parent ended while a child's stop
  is under way; and the late release of a settled child, its attempt's
  own and a late exit report of its runner. After each, the whole of what
  the tree holds is compared with what it should: every row's status,
  error and terminal events and its attempt's state and outcome, the
  runner's stop (the service holds none of the tree's attempts), and the
  root's budget, counted on this node, in its reservation and by its
  charge rows, with the children's execution slots, at its full size.

  The formulas are the `nested-probe`, their children the probe again,
  each held at a host call on the suite's wire.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait
  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Opus.{Attempt, Keys}
  alias Prima.{WorkerAuth, WorkerWire}
  alias Sanctum.Consent.Bootstrap

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @probe_node "formula:local.nested-probe"
  @terminal Arca.ExecutionEvents.terminal_types()
  @slots Opus.Slots
  @tasks 3
  @settled %{
    status: "failed",
    error: "Parent execution ended",
    attempt: {"failed", "error"},
    terminal: ["execution.failed"]
  }

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "parent_end_#{System.unique_integer([:positive])}")
    previous = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    ctx = Sanctum.TestContext.local(:api)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(@slots, ctx.athanor_id)
      File.rm_rf!(test_path)

      if previous,
        do: Application.put_env(:arca, :base_path, previous),
        else: Application.delete_env(:arca, :base_path)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Probe.publish_probe!(ctx, limits: %{"max_concurrent_tasks" => @tasks})
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @probe_node in minted

    {:ok, authority} = Opus.authority_for(ctx, :default, Probe.probe_ref())
    assert authority.budget.cap == @tasks

    {:ok, ctx: ctx, children: Prima.Slots.status(@slots).child_active}
  end

  # ---------------------------------------------------------------------------
  # The four terminal writes
  # ---------------------------------------------------------------------------

  test "a formula's cancel ends its children and grandchildren and holds nothing", %{
    ctx: ctx,
    children: children
  } do
    root_id = Prima.UUID7.execution_id()
    hold_tools!(root_id)

    root =
      start_root(
        ctx,
        root_id,
        steps([
          %{"spawn" => run(steps([%{"spawn" => run(held())}, %{"await" => 0}]))},
          %{"spawn" => run(held())},
          %{"await" => 0}
        ])
      )

    # The grandchild under the spawned formula and the root's second child
    # are each held at their catalog call.
    held = for _ <- 1..2, do: held_id()
    [formula_id, sibling_id] = admitted(root_id)
    [grandchild_id] = admitted(formula_id)
    assert Enum.sort(held) == Enum.sort([grandchild_id, sibling_id])

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    tree = [root_id, formula_id, grandchild_id, sibling_id]
    assert Enum.all?(tree, &(runner_of(ctx, &1) == runner))

    assert_budget(ctx, authority, [formula_id, grandchild_id, sibling_id], children)

    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, root_id)

    assert ended(ctx, root_id) == %{
             status: "cancelled",
             error: nil,
             attempt: {"cancelled", "cancelled"},
             terminal: ["execution.cancelled"]
           }

    for id <- [formula_id, grandchild_id, sibling_id], do: assert(ended(ctx, id) == @settled)

    assert_stopped(runner, tree)
    assert tree(root_id) == Enum.sort(tree)
    assert_budget(ctx, authority, [], children)
    assert {:root, {:error, _cancelled}} = await_root(root)
  end

  test "a formula's completion ends a child whose admission's answers were both lost, and its root's budget is whole again",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()

    # The root's own admission of the formula reaches its runner; the
    # formula's admission of its child is answered twice and both answers
    # are lost: CYFR admitted the child, and its runner never learns it.
    TwoServices.plan!(:admit_child, [:forward, :forward_then_drop, :forward_then_drop])

    # The formula then completes; the root runs as many children as its
    # budget holds after it.
    root =
      start_root(
        ctx,
        root_id,
        steps(
          [%{"call" => run(steps([%{"spawn" => run(echo())}]))}] ++
            List.duplicate(%{"spawn" => run(echo())}, @tasks) ++
            [%{"await_all" => Enum.to_list(1..@tasks)}]
        )
      )

    assert {:root, {:ok, %{status: :completed, output: output}}} = await_root(root)
    authority = TwoServices.entered(root_id)
    [formula_id | spawned] = admitted(root_id)
    assert length(spawned) == @tasks

    # The formula's child, admitted under the key its runner sent twice.
    assert [lost_id] = children_of(formula_id)

    assert TwoServices.seen(:admit_child) |> Enum.take(3) == [
             :forward,
             :forward_then_drop,
             :forward_then_drop
           ]

    assert %{status: "completed", attempt: {"completed", "ok"}} = ended(ctx, formula_id)
    assert ended(ctx, lost_id) == @settled

    # Every one of the root's children ran: none was refused for a slot the
    # lost child held.
    %{"op" => "steps", "results" => [_formula | results]} = decoded(output)
    spawns = results |> Enum.take(@tasks) |> Enum.map(&Jason.decode!/1)
    assert Enum.all?(spawns, &match?(%{"task_id" => _}, &1)), inspect(spawns)

    for id <- spawned,
        do: assert(%{status: "completed", attempt: {"completed", "ok"}} = ended(ctx, id))

    assert_stopped(runner_of(ctx, root_id), [root_id, formula_id, lost_id | spawned])
    assert tree(root_id) == Enum.sort([root_id, formula_id, lost_id | spawned])
    assert_budget(ctx, authority, [], children)
  end

  test "a root's lapse ends its child, stops its runner and holds nothing", %{
    ctx: ctx,
    children: children
  } do
    {:ok, authority} = Opus.authority_for(ctx, :default, Probe.probe_ref())
    root = TwoServices.root!(ctx, authority)
    {child_id, task} = held_child!(ctx, authority, root)
    runner = runner_of(ctx, child_id)
    assert_budget(ctx, authority, [child_id], children)

    # The sweep's lapse of the root, on the lease it observed.
    [stale] =
      DateTime.utc_now()
      |> DateTime.add(600, :second)
      |> Arca.Execution.list_stale_running(1_000)
      |> Enum.filter(&(&1.id == root.id))

    assert Opus.Lapse.lapse(stale)

    assert %{
             status: "failed",
             error: "Execution terminated: runner stopped without cleanup",
             attempt: {"lapsed", "uncertain"},
             terminal: ["execution.lapsed"]
           } = ended(ctx, root.id)

    assert ended(ctx, child_id) == @settled
    assert {{:error, _ended}, ^child_id} = Task.await(task, 30_000)
    assert_stopped(runner, [child_id])
    assert_budget(ctx, authority, [], children)
  end

  test "a turn's end ends the child its root runs, stops its runner and holds nothing", %{
    ctx: ctx,
    children: children
  } do
    {:ok, authority} = Opus.authority_for(ctx, :default, Probe.probe_ref())
    turn = turn!(ctx, authority)
    root = %{id: turn.root_execution_id, attempt: turn.attempt}
    {child_id, task} = held_child!(ctx, authority, root)
    runner = runner_of(ctx, child_id)
    assert_budget(ctx, authority, [child_id], children)

    # The Aqua call site that ends a turn: its one terminal write, then
    # what follows its commit.
    assert {:ok, %{status: "cancelled", settled: [%{id: ^child_id}]}} =
             Aqua.Tape.finish(ctx, turn, "cancelled", %{error: "stopped"})

    assert %{status: "cancelled", attempt: {"cancelled", "cancelled"}} = ended(ctx, root.id)
    assert ended(ctx, child_id) == @settled
    assert {{:error, _ended}, ^child_id} = Task.await(task, 30_000)
    assert_stopped(runner, [child_id])
    assert_budget(ctx, authority, [], children)
  end

  # ---------------------------------------------------------------------------
  # Races and losses
  # ---------------------------------------------------------------------------

  test "a grandchild whose admission reaches CYFR after its grandparent ended is never admitted",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()

    # The formula's admission of its child is held on the wire: the
    # root's own admission of the formula names the root.
    TwoServices.hold!(:admit_child, fn row, _call ->
      row != nil and row.parent_execution_id == root_id
    end)

    root =
      start_root(
        ctx,
        root_id,
        steps([
          %{"spawn" => run(steps([%{"spawn" => run(held())}, %{"await" => 0}]))},
          %{"await" => 0}
        ])
      )

    assert_receive {:held, formula_id, admission}, 30_000
    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)

    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, root_id)
    assert ended(ctx, formula_id) == @settled

    TwoServices.release!(admission)

    assert_stopped(runner, [root_id, formula_id])
    assert children_of(formula_id) == []
    assert tree(root_id) == Enum.sort([root_id, formula_id])
    assert_budget(ctx, authority, [], children)
    assert {:root, {:error, _cancelled}} = await_root(root)
  end

  test "a cancel whose closer is gone after its commit leaves the tree settled, and the runner ends its child at its next call",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()
    hold_tools!(root_id)
    root = start_root(ctx, root_id, steps([%{"spawn" => run(held())}, %{"await" => 0}]))
    child_id = held_id()
    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    assert_budget(ctx, authority, [child_id], children)

    # The cancel's terminal write commits, and nothing after it runs: no
    # announcement, no slot given back, no stop.
    %{current_attempt: attempt} = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

    assert {:ok, %{status: "cancelled", settled: [%{id: ^child_id, charges: [_charge]}]}} =
             Arca.Execution.record_end(
               Sanctum.Context.actor(ctx),
               root_id,
               "cancelled",
               %{completed_at: DateTime.utc_now(), duration_ms: 1},
               attempt,
               grant: :stored,
               verify: &Sanctum.ExecutionStanding.stamp_only/1
             )

    # The rows and charges are settled already.
    assert ended(ctx, child_id) == @settled
    {:ok, rows} = Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)
    assert rows == []

    # The child's attempt reads its row ended and stops what runs it, and
    # its next host call finds its attempt fenced, whichever comes first.
    release_held!()

    assert_stopped(runner, [root_id, child_id])
    assert tree(root_id) == Enum.sort([root_id, child_id])
    assert ended(ctx, child_id) == @settled
    assert_budget(ctx, authority, [], children)
    assert {:root, {:error, _cancelled}} = await_root(root)
  end

  test "a closer gone after its commit leaves nothing held of a child whose admission's answers were both lost",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()

    # The root's admission of its child is answered twice and both answers
    # are lost: CYFR admitted the child, and its runner never learns it.
    # The root is held at its completion, so the cancel finds it running.
    TwoServices.plan!(:admit_child, [:forward_then_drop, :forward_then_drop])
    TwoServices.hold!(:complete, root_id, once: true)
    root = start_root(ctx, root_id, steps([%{"spawn" => run(echo())}]))
    assert_receive {:held, ^root_id, close}, 30_000
    assert [child_id] = children_of(root_id)
    assert TwoServices.seen(:admit_child) == [:forward_then_drop, :forward_then_drop]
    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    assert_budget(ctx, authority, [child_id], children)

    # The cancel's terminal write commits, and nothing after it runs: no
    # announcement, no slot given back, no stop.
    %{current_attempt: attempt} = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

    assert {:ok, %{status: "cancelled", settled: [%{id: ^child_id, charges: [_charge]}]}} =
             Arca.Execution.record_end(
               Sanctum.Context.actor(ctx),
               root_id,
               "cancelled",
               %{completed_at: DateTime.utc_now(), duration_ms: 1},
               attempt,
               grant: :stored,
               verify: &Sanctum.ExecutionStanding.stamp_only/1
             )

    assert ended(ctx, child_id) == @settled

    # The root's runner ends, and no report of a runner's end names the
    # child: its attempt reads its row ended, finds nothing running it and
    # gives back what it held, with no sweep.
    TwoServices.release!(close)
    assert {:root, {:error, _cancelled}} = await_root(root)
    assert_stopped(runner, [root_id, child_id])
    assert tree(root_id) == Enum.sort([root_id, child_id])
    assert_budget(ctx, authority, [], children)
  end

  test "a parent cancelled while its child's stop is under way settles the child, and nothing waits on its lease",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()

    # The tree's catalog calls and closes are held on the wire, each told
    # by its callback.
    hold_calls!(root_id, [:tool_call, :fail])

    # The root cancels its child's task while the child is held at its
    # catalog call, and is then held at a catalog call of its own.
    root =
      start_root(
        ctx,
        root_id,
        steps([
          %{"spawn" => run(held())},
          %{"cancel" => "task_1"},
          %{"call" => held()["request"]}
        ])
      )

    # The child's close as abandoned and the root's own call: the root has
    # cancelled the child's task by then. A catalog call the child reached
    # first is let go, so its stop goes on to its close.
    {close, root_call} = stop_under_way(root_id, nil, nil)
    [child_id] = admitted(root_id)
    assert {:fail, ^child_id, _conn} = close
    assert {:tool_call, ^root_id, _conn} = root_call
    held = [elem(close, 2), elem(root_call, 2)]

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)

    # The child's stop is under way, its close held, when the root's
    # cancel ends the tree.
    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, root_id)
    assert ended(ctx, child_id) == @settled

    # The child's own close, and the root's call, land after the end.
    Enum.each(held, &TwoServices.release!/1)

    assert_stopped(runner, [root_id, child_id])
    assert tree(root_id) == Enum.sort([root_id, child_id])
    assert ended(ctx, child_id) == @settled
    assert_budget(ctx, authority, [], children)
    assert {:root, {:error, _cancelled}} = await_root(root)
  end

  test "a settled child's late releases give back nothing twice: its attempt's own and a late exit report",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()
    hold_tools!(root_id)

    root =
      start_root(
        ctx,
        root_id,
        steps([
          %{"spawn" => run(steps([%{"spawn" => run(held())}, %{"await" => 0}]))},
          %{"spawn" => run(held())},
          %{"await" => 0},
          %{"await" => 1}
        ])
      )

    held = for _ <- 1..2, do: held_id()
    [formula_id, sibling_id] = admitted(root_id)
    [grandchild_id] = admitted(formula_id)
    assert Enum.sort(held) == Enum.sort([grandchild_id, sibling_id])

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    %{current_attempt: grandchild_attempt} = Arca.Repo.get!(Arca.Schemas.Execution, grandchild_id)
    assert_budget(ctx, authority, [formula_id, grandchild_id, sibling_id], children)

    # The formula alone is cancelled: its child is settled with it, both
    # give back their budget slots and charges at once, and the root's other
    # child runs on, holding its own. The two attempts stopped inside the
    # runner are stopped by a report of their runner's end: until then each
    # holds its execution slot alone.
    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, formula_id)
    assert ended(ctx, grandchild_id) == @settled
    assert_budget(ctx, authority, [sibling_id], children + 2)

    # A late report of an exit naming them stops both attempts, each
    # releasing its execution slot and its budget slot a second time, by
    # its charge, which gives back nothing.
    %{current_attempt: formula_attempt} = Arca.Repo.get!(Arca.Schemas.Execution, formula_id)

    assert {200, %{"ok" => true}} =
             exit_report(RuntimeService.service(), RuntimeService.boot(), runner, [
               formula_attempt,
               grandchild_attempt
             ])

    wait_until(fn ->
      Attempt.whereis(grandchild_id) == nil and Attempt.whereis(formula_id) == nil
    end)

    assert ended(ctx, grandchild_id) == @settled
    assert_budget(ctx, authority, [sibling_id], children)
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, sibling_id)

    # The root's last child finishes, and the root with it.
    release_held!()
    assert {:root, {:ok, %{status: :completed}}} = await_root(root)
    assert_stopped(runner, [root_id, formula_id, grandchild_id, sibling_id])
    assert_budget(ctx, authority, [], children)
  end

  test "a cancel racing the formula's completion leaves exactly one terminal outcome", %{
    ctx: ctx
  } do
    # The cancel lands at staggered points of the run's last moments: while
    # its close crosses the wire, as CYFR records it, and after its row closed.
    for delay <- [0, 1, 2, 3, 4, 5, 6, 8, 12, 20, 80] do
      root_id = Prima.UUID7.execution_id()
      TwoServices.hold!(:complete, root_id, once: true)
      root = start_root(ctx, root_id, echo())
      assert_receive {:held, ^root_id, close}, 30_000

      test_pid = self()

      spawn(fn ->
        # sleep-ok: the cancel's stagger under test, delay ms into the run's close
        Process.sleep(delay)
        send(test_pid, {:cancelled, Opus.cancel(ctx, root_id)})
      end)

      TwoServices.release!(close)
      assert_receive {:cancelled, cancel}, 30_000
      assert {:root, _answered} = await_root(root)

      row = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

      case row.status do
        "cancelled" ->
          assert {:ok, %{cancelled: true}} = cancel
          assert %{terminal: ["execution.cancelled"]} = ended(ctx, root_id)

        "completed" ->
          assert {:error, _} = cancel
          assert %{terminal: ["execution.completed"]} = ended(ctx, root_id)
      end

      refute ended(ctx, root_id).attempt |> elem(0) == "running"
    end
  end

  # ---------------------------------------------------------------------------
  # The tree
  # ---------------------------------------------------------------------------

  # A root run of the probe in a process of its own, which waits on it.
  defp start_root(ctx, root_id, input) do
    test_pid = self()

    pid =
      spawn(fn ->
        send(
          test_pid,
          {:root, Opus.run_root(ctx, :default, Probe.probe_ref(), input, execution_id: root_id)}
        )
      end)

    {pid, root_id}
  end

  defp await_root({_pid, _root_id}) do
    receive do
      {:root, result} -> {:root, result}
    after
      60_000 -> flunk("the root never answered")
    end
  end

  defp steps(steps), do: %{"op" => "steps", "steps" => steps}

  defp decoded(output) when is_binary(output), do: Jason.decode!(output)
  defp decoded(output) when is_map(output), do: output
  defp held, do: Probe.held_input()
  defp echo, do: %{"op" => "echo"}

  defp run(input) do
    %{
      "tool" => "execution",
      "action" => "run",
      "args" => %{"reference" => Probe.probe_ref(), "input" => input, "type" => "formula"}
    }
  end

  # Every catalog call of the tree under `root_id` is held on the wire,
  # each told as `{:held, id, conn}`.
  defp hold_tools!(root_id) do
    TwoServices.hold!(:tool_call, fn row, _call ->
      row != nil and row.root_execution_id == root_id
    end)
  end

  # Every call of `callbacks` the tree under `root_id` makes is held on
  # the wire, each told as `{:held_by, callback, id, conn}`.
  defp hold_calls!(root_id, callbacks) do
    _ref =
      TwoServices.Wire.hold(
        TwoServices.watch!(),
        fn %{callback: callback, fields: %{execution_id: id}} ->
          callback in callbacks and
            match?(%{root_execution_id: ^root_id}, Arca.Repo.get(Arca.Schemas.Execution, id))
        end,
        holder: self(),
        notify: fn call, conn -> {:held_by, call.callback, call.fields.execution_id, conn} end
      )

    :ok
  end

  # Collect the root's child's close and the root's own catalog call,
  # letting go of a catalog call of the child's.
  defp stop_under_way(root_id, close, root_call) when is_nil(close) or is_nil(root_call) do
    case held_by_callback() do
      {:fail, _id, _conn} = held ->
        stop_under_way(root_id, held, root_call)

      {:tool_call, ^root_id, _conn} = held ->
        stop_under_way(root_id, close, held)

      {:tool_call, _child, conn} ->
        TwoServices.release!(conn) && stop_under_way(root_id, close, root_call)
    end
  end

  defp stop_under_way(_root_id, close, root_call), do: {close, root_call}

  defp held_by_callback do
    assert_receive {:held_by, callback, id, conn}, 30_000
    {callback, id, conn}
  end

  defp held_id do
    assert_receive {:held, id, conn}, 30_000
    Process.put({__MODULE__, :held}, [conn | Process.get({__MODULE__, :held}, [])])
    id
  end

  # Let every call held so far go on.
  defp release_held! do
    for conn <- Process.delete({__MODULE__, :held}) || [], do: TwoServices.release!(conn)
    :ok
  end

  # A child of `root`, the probe held at its catalog call, run under
  # `authority` by a waiter of its own, as a chain's child is.
  defp held_child!(ctx, authority, root) do
    child_id = Prima.UUID7.execution_id()
    TwoServices.hold!(:tool_call, child_id, once: true)

    task =
      Task.async(fn ->
        TwoServices.spawn_child!(ctx, authority, root, Probe.probe_ref(), held(),
          execution_id: child_id
        )
      end)

    assert_receive {:held, ^child_id, conn}, 30_000
    Process.put({__MODULE__, :held}, [conn])
    {child_id, task}
  end

  # A running turn whose root is admitted under `authority`'s budget, its
  # attempt and reservation, as a turn root's claim writes them.
  defp turn!(ctx, authority) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    root_id = Prima.UUID7.execution_id()
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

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
        reservation: %{budget_id: authority.budget.id, cap: authority.budget.cap},
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify/1
      )

    {:ok, started} =
      Arca.TurnStorage.start(actor, turn.id, %{
        root_execution_id: root_id,
        attempt: attempt.attempt,
        budget_id: authority.budget.id,
        recovery_limit: 3,
        fence: turn.fence
      })

    started
  end

  # The children `parent_id` was admitted, in the order its runner asked,
  # as the admissions' answers crossed the wire.
  defp admitted(parent_id) do
    for %{fields: %{execution_id: ^parent_id}, answer: %{"ok" => %{"assignment" => token}}} <-
          TwoServices.calls(),
        {:ok, %{execution_id: id}} <- [Prima.Assignment.read(token)],
        do: id
  end

  # Every row whose parent is `parent_id`, however its admission was
  # answered.
  defp children_of(parent_id) do
    from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id, select: e.id)
    |> Arca.Repo.all()
  end

  # Every execution of the tree under `root_id`, the root's own row among
  # them: a stop is checked against the whole tree, so a row the test did
  # not expect is seen.
  defp tree(root_id) do
    from(e in Arca.Schemas.Execution, where: e.root_execution_id == ^root_id, select: e.id)
    |> Arca.Repo.all()
    |> Enum.sort()
  end

  defp runner_of(ctx, id),
    do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id).claimed_by

  # ---------------------------------------------------------------------------
  # What the tree holds
  # ---------------------------------------------------------------------------

  # What an end leaves of `id`: its row's status and error, its attempt's
  # state and outcome, and its terminal events.
  defp ended(ctx, id) do
    row = Arca.Repo.get!(Arca.Schemas.Execution, id)
    attempt = Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)
    {:ok, events} = Arca.ExecutionEvents.since(Sanctum.Context.actor(ctx), id, 0)

    %{
      status: row.status,
      error: row.error_message,
      attempt: {attempt.state, attempt.outcome},
      terminal: for(%{type: type} <- events, type in @terminal, do: type)
    }
  end

  # The runner the tree ran in ends with nothing of the tree left: no
  # waiter or attempt on CYFR's side, and the service holding none of its
  # attempts.
  defp assert_stopped(runner, ids) do
    live = fn ->
      Enum.filter(ids, &(Attempt.whereis(&1) != nil or Registry.lookup(Opus.Registry, &1) != []))
    end

    try do
      wait_until(fn -> live.() == [] end, 30_000)
    rescue
      ExUnit.AssertionError -> :ok
    end

    assert live.() == []

    attempts =
      for id <- ids,
          do: Arca.Repo.get!(Arca.Schemas.Execution, id).current_attempt

    wait_until(
      fn -> Enum.all?(attempts, &(&1 not in RuntimeService.status().attempts)) end,
      30_000,
      "the service holds none of the tree's attempts"
    )

    assert is_binary(runner)
  end

  # Exactly `holders` hold of the root's budget: a slot of it on this
  # node, a charge row in its reservation each, and a child's execution
  # slot each beside the `children` held before. A stopping attempt gives
  # back what it held after its row ended, so the accounting is polled,
  # and then asserted whole so a failure shows what it was.
  defp assert_budget(ctx, authority, holders, children) do
    expected = %{
      in_flight: length(holders),
      cap: @tasks,
      charged: length(holders),
      charges: Enum.sort(holders),
      child_slots: children + length(holders)
    }

    assert_accounting(ctx, authority, expected)
  end

  defp assert_accounting(ctx, authority, expected) do
    try do
      wait_until(fn -> budget(ctx, authority) == expected end, 15_000)
    rescue
      ExUnit.AssertionError -> :ok
    end

    assert budget(ctx, authority) == expected
  end

  defp budget(ctx, authority) do
    actor = Sanctum.Context.actor(ctx)
    budget = authority.budget.id
    {:ok, charges} = Arca.BudgetReservations.charges(actor, budget)
    reservation = Arca.BudgetReservations.lookup(actor, budget)

    %{
      in_flight: Sanctum.TestContext.invoke_budget(authority).in_flight,
      cap: reservation.cap,
      charged: reservation.charged,
      charges: charges |> Enum.map(& &1.holder_execution_id) |> Enum.sort(),
      child_slots: Prima.Slots.status(@slots).child_active
    }
  end

  # A runner exit report to the host listener, signed as `service` signs
  # it for its `boot`, naming this member, `runner` and `attempts`.
  defp exit_report(service, boot, runner, attempts) do
    body =
      Jason.encode!(%{
        "v" => 4,
        "op" => "runner_exited",
        "args" => %{"member" => Keys.member(), "runner" => runner, "attempts" => attempts}
      })

    fields = %{
      service: service,
      boot: boot,
      ts: System.system_time(:millisecond),
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    }

    {:ok, worker_key} = Keys.locus_runtime_key(service)
    {:ok, header} = WorkerAuth.report_header(WorkerAuth.dispatch_key(worker_key), fields, body)

    {:ok, %Req.Response{status: status, body: answer}} =
      Req.post(RuntimeService.host_url() <> WorkerWire.host_route(:runner_exited),
        headers: [{WorkerWire.auth_header(), header}, {"content-type", "application/json"}],
        body: body,
        retry: false,
        decode_body: false
      )

    {status, Jason.decode!(answer)}
  end
end
