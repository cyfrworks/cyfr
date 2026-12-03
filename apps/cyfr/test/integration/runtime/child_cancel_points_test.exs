# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.ChildCancelPointsTest do
  @moduledoc """
  A guest that drops its `invoke.run` strands nothing, wherever the drop
  lands in its child's admission: before the admission reaches CYFR,
  after CYFR committed it and before its answer reaches the runner, or
  after the runner started the child. In each case the child's row ends
  terminal, its charge row is gone and the root's budget whole again by
  the parent's close at the latest, and nothing of the child is left on
  its lease: no attempt, no waiter, nothing in the worker service.

  A child that never ran is ended by its parent's close
  (`Arca.Execution.settle_descendants!/2`); one the runner started is
  stopped by the drop and closes itself, abandoned, before its parent.

  The parent is the `nested-probe` running steps: it begins the child's
  call, makes a catalog call, drops the begun call, and makes a second
  catalog call. Each point is forced on the suite's wire, never by time:
  the guest is held at its first catalog call while the admission is held
  on its way to CYFR, or its answer on its way back, or the child at its
  own catalog call; the first call is then let go, and the second, held
  in turn, tells the test the guest has dropped the call. A drop after the
  answer reaches the runner and before the runner starts the child happens
  inside the runner, with nothing crossing the wire between the two, so no
  test here can force it; what CYFR holds of it is what the second point
  leaves.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait
  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Opus.Attempt
  alias Sanctum.Consent.Bootstrap

  @moduletag timeout: 120_000
  @moduletag :capture_log

  @probe_node "r:local.nested-probe"
  @terminal Arca.ExecutionEvents.terminal_types()
  @slots Opus.Slots
  @settled %{
    status: "failed",
    error: "Parent execution ended",
    attempt: {"failed", "error"},
    terminal: ["execution.failed"]
  }

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "child_cancel_points_#{System.unique_integer([:positive])}")

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    # An athanor of its own: the kills counted against it are this test's.
    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
    Arca.Test.Actor.athanor!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(@slots, Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id))
      File.rm_rf!(test_path)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Probe.publish_probe!(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @probe_node in minted
    Sanctum.TestContext.ready!(ctx.athanor_id)

    {:ok, ctx: ctx, children: Prima.Slots.status(@slots).child_active}
  end

  test "a call dropped before its admission reaches CYFR leaves the child CYFR then admits to its parent's close",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()
    hold_calls!(root_id, [:admit_child, :tool_call])
    root = start_root(ctx, root_id, dropping(Probe.run(Probe.echo())))

    # The admission is held on its way to CYFR, and the guest at the
    # catalog call it makes after beginning the child's call.
    admission = held_by!(:admit_child, root_id)
    first = held_by!(:tool_call, root_id)

    # The guest drops the call: it is held at its next catalog call once
    # it has.
    TwoServices.release!(first)
    last = held_by!(:tool_call, root_id)
    assert children_of(root_id) == []

    # The admission reaches CYFR after its call was dropped: CYFR admits
    # the child and hands it to the parent's runner, which never starts it.
    TwoServices.release!(admission, :forward)
    wait_until(fn -> admitted(root_id) != [] end, 30_000, "CYFR answered the admission")
    [child_id] = admitted(root_id)
    assert children_of(root_id) == [child_id]

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    assert runner_of(ctx, child_id) == runner
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, child_id)
    assert_budget(ctx, authority, [child_id], children, 0)

    # The parent completes, and its close settles the child.
    TwoServices.release!(last)
    assert_dropped_and_completed(root)
    assert_settled_by_close(ctx, authority, root_id, child_id, runner, children)
  end

  test "a call dropped before its admission reaches CYFR, its admission lost on the way, leaves no child",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()
    hold_calls!(root_id, [:admit_child, :tool_call])
    root = start_root(ctx, root_id, dropping(Probe.run(Probe.echo())))

    admission = held_by!(:admit_child, root_id)
    first = held_by!(:tool_call, root_id)
    TwoServices.release!(first)
    last = held_by!(:tool_call, root_id)

    # The admission never reaches CYFR.
    TwoServices.release!(admission, :drop)

    wait_until(
      fn -> TwoServices.seen(:admit_child) == [:drop] end,
      30_000,
      "the wire lost the admission"
    )

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)

    TwoServices.release!(last)
    assert_dropped_and_completed(root)
    assert charge_holders(ctx, authority) == []

    assert %{status: "completed", attempt: {"completed", "ok"}} = ended(ctx, root_id)
    assert children_of(root_id) == []
    assert tree(root_id) == [root_id]
    assert_stopped(runner, [root_id])
    assert_budget(ctx, authority, [], children, 0)
  end

  test "a call dropped after CYFR committed its child's admission and before the answer reaches the runner leaves the child to its parent's close",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()
    hold_calls!(root_id, [:tool_call])
    hold_answer!(root_id)
    root = start_root(ctx, root_id, dropping(Probe.run(Probe.echo())))

    # CYFR has committed the admission and answered it; the answer is held
    # on its way back to the runner, and the guest at its first catalog
    # call.
    assert_receive {:answered, child_id, answer}, 30_000
    first = held_by!(:tool_call, root_id)
    assert children_of(root_id) == [child_id]

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    assert runner_of(ctx, child_id) == runner
    assert_budget(ctx, authority, [child_id], children, 0)

    # The guest drops the call.
    TwoServices.release!(first)
    last = held_by!(:tool_call, root_id)

    # The answer goes on after the call was dropped: nothing waits for it,
    # and the child is never started.
    answer_on!(answer)
    TwoServices.settled!()
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, child_id)

    TwoServices.release!(last)
    assert_dropped_and_completed(root)
    assert_settled_by_close(ctx, authority, root_id, child_id, runner, children)
  end

  test "a call dropped after its child started stops the child, which closes before its parent and gives back what it held",
       %{ctx: ctx, children: children} do
    root_id = Prima.UUID7.execution_id()
    hold_calls!(root_id, [:tool_call])
    root = start_root(ctx, root_id, dropping(Probe.run(Probe.held_input())))

    # The child runs, held at its own catalog call, and the guest at its
    # first.
    first = held_by!(:tool_call, root_id)
    assert_receive {:held_by, :tool_call, child_id, child_call} when child_id != root_id, 30_000
    assert children_of(root_id) == [child_id]

    authority = TwoServices.entered(root_id)
    runner = runner_of(ctx, root_id)
    assert runner_of(ctx, child_id) == runner
    assert_budget(ctx, authority, [child_id], children, 0)

    # The guest drops the call: the runner stops the child, which closes
    # abandoned, its work's effect unknown.
    TwoServices.release!(first)
    last = held_by!(:tool_call, root_id)

    wait_until(
      fn -> Arca.Repo.get!(Arca.Schemas.Execution, child_id).status != "running" end,
      30_000,
      "the stopped child's close"
    )

    stopped = %{
      status: "failed",
      error: "Execution cancelled before it completed",
      attempt: {"failed", "uncertain"},
      terminal: ["execution.failed"]
    }

    assert ended(ctx, child_id) == stopped

    # Its own close gave back its charge and its slots while its parent
    # still runs, and its stop is counted against the athanor once.
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, root_id)
    assert_budget(ctx, authority, [], children, 1)

    # The catalog call it had made is let go after its end, and the parent
    # completes.
    TwoServices.release!(child_call)
    TwoServices.release!(last)
    assert_dropped_and_completed(root)

    assert %{status: "completed", attempt: {"completed", "ok"}} = ended(ctx, root_id)
    assert ended(ctx, child_id) == stopped
    assert_stopped(runner, [root_id, child_id])
    assert tree(root_id) == Enum.sort([root_id, child_id])
    assert_budget(ctx, authority, [], children, 1)
  end

  # ---------------------------------------------------------------------------
  # The parent
  # ---------------------------------------------------------------------------

  # The parent's steps: begin `child`, make a catalog call, drop the begun
  # call, and make a second catalog call.
  defp dropping(child) do
    Probe.steps([
      %{"start" => child},
      %{"call" => Probe.search()},
      %{"drop" => 0},
      %{"call" => Probe.search()}
    ])
  end

  # A root run of the probe in a process of its own, which waits on it.
  defp start_root(ctx, root_id, input) do
    test_pid = self()

    spawn(fn ->
      answered = Opus.run_root(ctx, :default, Probe.probe_ref(), input, execution_id: root_id)
      send(test_pid, {:root, root_id, answered})
    end)

    root_id
  end

  # The parent completed its steps: the begun call and its drop answer
  # nothing, each catalog call its result.
  defp assert_dropped_and_completed(root_id) do
    assert_receive {:root, ^root_id, answered}, 60_000
    assert {:ok, %{status: :completed, output: output}} = answered
    assert [%{"ok" => nil}, %{"ok" => searched}, %{"ok" => nil}, %{"ok" => again}] = output
    assert is_binary(searched) and is_binary(again)
  end

  # ---------------------------------------------------------------------------
  # The wire
  # ---------------------------------------------------------------------------

  # Every call of `callbacks` the tree under `root_id` makes is held on
  # the wire, each told as `{:held_by, callback, id, conn}`.
  defp hold_calls!(root_id, callbacks) do
    instance = Arca.Test.SuiteBoot.instance()

    _ref =
      TwoServices.Wire.hold(
        TwoServices.watch!(),
        fn %{callback: callback, fields: %{execution_id: id}} ->
          # The matcher runs in the request's process, which no CYFR binds.
          callback in callbacks and
            match?(
              %{root_execution_id: ^root_id},
              Arca.Instance.bind(instance, fn -> Arca.Repo.get(Arca.Schemas.Execution, id) end)
            )
        end,
        holder: self(),
        notify: fn call, conn -> {:held_by, call.callback, call.fields.execution_id, conn} end
      )

    :ok
  end

  # The held call of `callback` that `id` made.
  defp held_by!(callback, id) do
    assert_receive {:held_by, ^callback, ^id, conn}, 30_000
    conn
  end

  # CYFR's answer to an admission `parent_id` asks is held on the wire
  # once it is back, before it goes on to the runner: the hook tells the
  # test `{:answered, child_id, hook}` from the wire's own request process,
  # and waits there until the test lets it go (`answer_on!/1`).
  defp hold_answer!(parent_id) do
    test_pid = self()

    TwoServices.Wire.after_answer(TwoServices.watch!(), fn
      %{
        callback: :admit_child,
        fields: %{execution_id: ^parent_id},
        answer: %{"ok" => %{"assignment" => token}}
      } ->
        {:ok, %{execution_id: wire}} = Prima.Assignment.read(token)
        {:ok, {_cyfr, child_id}} = Prima.Instance.Wire.decode(wire)
        send(test_pid, {:answered, child_id, self()})

        receive do
          {:answer_on, ^test_pid} -> :ok
        after
          60_000 -> :ok
        end

      _call ->
        :ok
    end)
  end

  defp answer_on!(hook), do: send(hook, {:answer_on, self()})

  # The children `parent_id` was admitted, as their admissions' answers
  # crossed the wire.
  defp admitted(parent_id) do
    for %{fields: %{execution_id: ^parent_id}, answer: %{"ok" => %{"assignment" => token}}} <-
          TwoServices.calls(),
        {:ok, %{execution_id: wire}} <- [Prima.Assignment.read(token)],
        {:ok, {_cyfr, id}} <- [Prima.Instance.Wire.decode(wire)],
        do: id
  end

  # ---------------------------------------------------------------------------
  # What the tree holds
  # ---------------------------------------------------------------------------

  # A child that never ran, once its parent completed: its charge row went
  # in the close's own write, and its row is settled, its slots given back
  # and nothing of it running anywhere. Its runner never knew it, so no
  # kill of it is counted.
  defp assert_settled_by_close(ctx, authority, root_id, child_id, runner, children) do
    assert charge_holders(ctx, authority) == []
    assert %{status: "completed", attempt: {"completed", "ok"}} = ended(ctx, root_id)
    assert ended(ctx, child_id) == @settled
    assert_stopped(runner, [root_id, child_id])
    assert tree(root_id) == Enum.sort([root_id, child_id])
    assert_budget(ctx, authority, [], children, 0)
  end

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

  defp children_of(parent_id) do
    from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id, select: e.id)
    |> Arca.Repo.all()
  end

  # Every execution of the tree under `root_id`, the root's own row among
  # them, so a row the test did not expect is seen.
  defp tree(root_id) do
    from(e in Arca.Schemas.Execution, where: e.root_execution_id == ^root_id, select: e.id)
    |> Arca.Repo.all()
    |> Enum.sort()
  end

  defp runner_of(ctx, id),
    do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id).claimed_by

  # Nothing of `ids` is left: no attempt or waiter on CYFR's side, and the
  # runner's service holds none of their attempts.
  defp assert_stopped(runner, ids) do
    instance = Arca.Test.SuiteBoot.instance()

    live = fn ->
      Enum.filter(
        ids,
        &(Attempt.whereis(instance, &1) != nil or
            Registry.lookup(Opus.Registry, Attempt.registry_key(instance, &1)) != [])
      )
    end

    try do
      wait_until(fn -> live.() == [] end, 30_000)
    rescue
      ExUnit.AssertionError -> :ok
    end

    assert live.() == []

    # As the worker names them.
    attempts =
      for id <- ids,
          do:
            Prima.Instance.Wire.encode(
              Arca.Test.SuiteBoot.instance(),
              Arca.Repo.get!(Arca.Schemas.Execution, id).current_attempt
            )

    wait_until(
      fn -> Enum.all?(attempts, &(&1 not in RuntimeService.status().attempts)) end,
      30_000,
      "the service holds none of the tree's attempts"
    )

    assert is_binary(runner)
  end

  # Exactly `holders` hold of the root's budget: a slot of it on this
  # node, a charge row in its reservation each, and a child's execution
  # slot each beside the `children` held before; and `unreaped` kills are
  # counted against the athanor. A stopping attempt gives back what it held
  # after its row ended, so the accounting is polled, and then asserted
  # whole so a failure shows what it was.
  defp assert_budget(ctx, authority, holders, children, unreaped) do
    expected = %{
      in_flight: length(holders),
      # The root's reservation holds its node's max_concurrent_tasks
      # (`Prima.Authority.root/3`); an authority read off the wire names
      # its budget by id alone, its cap 0.
      cap: Prima.Authority.limits(authority).max_concurrent_tasks,
      charged: length(holders),
      charges: Enum.sort(holders),
      child_slots: children + length(holders),
      unreaped: unreaped
    }

    try do
      wait_until(fn -> budget(ctx, authority) == expected end, 15_000)
    rescue
      ExUnit.AssertionError -> :ok
    end

    assert budget(ctx, authority) == expected
  end

  defp budget(ctx, authority) do
    reservation = Arca.BudgetReservations.lookup(Sanctum.Context.actor(ctx), authority.budget.id)

    %{
      in_flight: Sanctum.TestContext.invoke_budget(authority).in_flight,
      cap: reservation.cap,
      charged: reservation.charged,
      charges: charge_holders(ctx, authority),
      child_slots: Prima.Slots.status(@slots).child_active,
      unreaped:
        Map.get(
          Prima.Slots.status(@slots).unreaped,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id),
          0
        )
    }
  end

  defp charge_holders(ctx, authority) do
    {:ok, charges} =
      Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)

    charges |> Enum.map(& &1.holder_execution_id) |> Enum.sort()
  end
end
