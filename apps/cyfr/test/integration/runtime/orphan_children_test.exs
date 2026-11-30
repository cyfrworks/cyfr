# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)
Code.require_file("support/formula_host_helper.exs", __DIR__)

defmodule Cyfr.OrphanChildrenTest do
  @moduledoc """
  A formula's children end with it and never outlive their deadline, which
  is their parent's at most.

  Every child — called or spawned — runs in its formula's
  runner, bounded by the smaller of its own node's timeout and what
  remained of its parent's subtree deadline when it was admitted: held at
  a host call past that, its call is killed and its row fails with the
  timeout, and the formula's guest is answered so, as a call whose outcome
  is not known. A formula whose run was
  cancelled or has closed admits no new child, call-shaped or spawn-shaped,
  that its runner asks for: no row, no charge row and no invoke slot is
  left behind.

  The formula and its children are the `nested-probe`, each child asking
  for a catalog tool and held at that call on the suite's wire; a
  formula's close is held there too, to keep it running. The children the
  deadline case bounds are the probe under another name, whose consent,
  an edge of the formula's, grants it one second. What a formula whose
  run ended asks is posted as its runner's host call, over the wire with
  the keys of its attempt (`Cyfr.Test.FormulaHost`).
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait
  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Cyfr.Test.FormulaHost
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Sanctum.Consent.{Bootstrap}

  @moduletag timeout: 120_000
  @moduletag :capture_log

  @probe_node "formula:local.nested-probe"
  @brief "formula:local.brief-probe:0.1.0"
  @trapping "reagent:local.trapping-child:1.0.0"
  @terminal Arca.ExecutionEvents.terminal_types()

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "orphan_children_#{System.unique_integer([:positive])}")

    keys = [:base_path]
    previous = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :base_path, test_path)

    ctx = Sanctum.TestContext.local(:api)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(Opus.Slots, ctx.athanor_id)
      File.rm_rf!(test_path)

      for {key, value} <- previous do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    # The probe under another name, consented one second, is an edge of the
    # probe's own consent.
    :ok = Probe.publish_probe!(ctx, name: "brief-probe", limits: brief_limits())

    # A reagent that traps on `{"trap": true}`: a child that fails on its
    # own, its runtime killing nothing.
    {:ok, _} =
      Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm("reagent"), %{
        name: "trapping-child",
        version: "1.0.0",
        type: "reagent"
      })

    :ok = Probe.publish_probe!(ctx, isolate: false, dependencies: [@brief, @trapping])
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    Sanctum.TestContext.ready!(ctx.athanor_id)
    assert @probe_node in minted

    {:ok, ctx: ctx, child_slots: Prima.Slots.status(Opus.Slots).child_active}
  end

  describe "a formula that is no longer running" do
    test "admits no child once it was cancelled", %{ctx: ctx} do
      {root_id, authority, row} = held_root!(ctx)

      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, root_id)
      assert %{status: "cancelled"} = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

      refute_orphans_admitted(root_id, authority, row)
    end

    test "admits no child once it closed", %{ctx: ctx} do
      {root_id, authority, row} = held_root!(ctx)

      TwoServices.release!(row.close)
      assert_receive {:root, {:ok, %{status: :completed}}}, 30_000
      assert %{status: "completed"} = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

      refute_orphans_admitted(root_id, authority, row)
    end
  end

  test "every child is killed at its deadline, within its parent's, held past it", %{ctx: ctx} do
    root_id = Prima.UUID7.execution_id()
    hold_children!(root_id)

    # A spawned child and a called one, the guest waiting on the called one
    # and then on the spawned one.
    start_root(ctx, root_id, %{
      "op" => "steps",
      "steps" => [
        %{"spawn" => request("run", @brief)},
        %{"call" => request("run", @brief)},
        %{"await" => 0}
      ]
    })

    held =
      for _ <- 1..2 do
        assert_receive {:held, id, _held}, 30_000
        id
      end

    started = System.monotonic_time(:millisecond)
    authority = TwoServices.entered(root_id)

    wait_until(
      fn -> Enum.all?(held, &(Arca.Repo.get!(Arca.Schemas.Execution, &1).status == "failed")) end,
      15_000
    )

    assert System.monotonic_time(:millisecond) - started < 10_000

    # Each child's timeout is its own consented second capped by what was
    # left of the parent's, so it ends at or before the parent's deadline.
    timeout = ~r/^Execution timeout after (\d+)ms$/

    for id <- held do
      assert %{error_message: message, error_class: "uncertain"} =
               Arca.Repo.get!(Arca.Schemas.Execution, id)

      assert %{outcome: "uncertain"} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

      assert [_, ms] = Regex.run(timeout, message)
      assert String.to_integer(ms) in 1..1000
      wait_until(fn -> Opus.Attempt.whereis(id) == nil end)
    end

    # The formula's guest was answered each child's end, the called one's
    # and the spawned one's as the timeout, and as a call whose outcome is
    # not known: a child killed at its budget may have done its work.
    assert_receive {:root, {:ok, %{output: output}}}, 30_000
    %{"results" => [spawned, called, awaited]} = decoded(output)
    assert %{"task_id" => _} = Jason.decode!(spawned)

    assert %{"error" => %{"type" => "uncertain", "message" => called_answer}} =
             Jason.decode!(called)

    assert called_answer =~ ~r/^Execution timeout after \d+ms$/

    assert %{
             "status" => "error",
             "error" => %{"type" => "uncertain", "message" => spawned_answer}
           } = Jason.decode!(awaited)

    assert spawned_answer =~ ~r/^Execution timeout after \d+ms$/

    wait_until(fn -> Sanctum.TestContext.invoke_budget(authority).in_flight == 0 end)
    assert charges(ctx, authority) == []
  end

  test "a child that fails on its own is answered as the failure it is", %{ctx: ctx} do
    assert {:ok, %{status: :completed, output: output}} =
             Opus.run_root(
               ctx,
               :default,
               Probe.probe_ref(),
               %{
                 "op" => "call",
                 "request" => %{
                   "tool" => "execution",
                   "action" => "run",
                   "args" => %{"reference" => @trapping, "input" => %{"trap" => true}}
                 }
               },
               []
             )

    assert %{"error" => %{"type" => "dispatch_error", "message" => message}} =
             raw(output, "result_raw")

    refute message =~ "Execution timeout"
  end

  # The runtime killed the child at its budget, then a cancel ended its row
  # before the report of that kill landed: the close is refused, the
  # formula still reads what the runtime knows, that the child's work may
  # have happened, and goes on to complete in the runner it shares with
  # the child. The cancel itself tells that runner: the child's attempt
  # is held from before the cancel until the formula has answered, so
  # neither its notice of the cancel nor its own check can, and the
  # runner hears the refused close of a child it was not told of
  # otherwise, which ends every attempt it runs.
  for {op, rest, task} <- [
        {"call", %{"op" => "call"}, %{}},
        {"spawn_await", %{"op" => "spawn_await", "task_id" => "task_1"},
         %{"status" => "error", "task_id" => "task_1"}}
      ] do
    @op op
    @rest rest
    @task task
    test "a child killed at its budget and then cancelled is answered uncertain (#{op})",
         %{ctx: ctx, child_slots: child_slots} do
      root_id = Prima.UUID7.execution_id()
      hold_children!(root_id)

      TwoServices.hold!(
        :fail,
        fn row, call ->
          row != nil and row.parent_execution_id == root_id and
            call.args["outcome"]["abandoned"] == true and
            Regex.match?(~r/^Execution timeout after \d+ms$/, call.args["outcome"]["error"])
        end,
        once: true
      )

      start_root(ctx, root_id, %{"op" => @op, "request" => request("run", @brief)})
      assert_receive {:held, child_id, _tool}, 30_000
      assert_receive {:held, ^child_id, failure}, 30_000
      authority = TwoServices.entered(root_id)

      # The runtime has already killed the child at its one-second budget.
      attempt = Opus.Attempt.whereis(child_id)
      :ok = :sys.suspend(attempt)
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, child_id)
      TwoServices.release!(failure)

      assert_receive {:root, root}, 30_000
      :ok = :sys.resume(attempt)

      assert {:ok, %{output: %{"result_raw" => result_raw}}} = root
      answer = Jason.decode!(result_raw)
      message = get_in(answer, ["error", "message"])
      assert message =~ ~r/^Execution timeout after \d+ms$/
      assert answer == Map.put(@task, "error", %{"type" => "uncertain", "message" => message})

      # The caller's whole answer: the output, and the metadata the
      # completed row holds.
      row = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

      assert root ==
               {:ok,
                %{
                  status: :completed,
                  output: Map.put(@rest, "result_raw", result_raw),
                  read_threads: [],
                  metadata: %{
                    execution_id: root_id,
                    duration_ms: row.duration_ms,
                    component_type: String.to_existing_atom(row.component_type),
                    component_digest: row.component_digest,
                    user_id: ctx.user_id,
                    reference: row.reference,
                    policy_applied: atomized(Jason.decode!(row.host_policy)),
                    signature_verified: false
                  }
                }}

      # Once the child's attempt has heard of its cancel and its runner's
      # end, the tree holds nothing: the formula completed, the child is
      # cancelled, and the root's budget is whole again.
      wait_until(fn -> Opus.Attempt.whereis(child_id) == nil end, 30_000)
      assert tree(root_id) == Enum.sort([root_id, child_id])

      assert ended(ctx, root_id) == %{
               status: "completed",
               error: nil,
               attempt: {"completed", "ok"},
               terminal: ["execution.completed"]
             }

      assert ended(ctx, child_id) == %{
               status: "cancelled",
               error: nil,
               attempt: {"cancelled", "cancelled"},
               terminal: ["execution.cancelled"]
             }

      wait_until(fn -> budget(ctx, authority).child_slots == child_slots end, 30_000)

      # The child was asked killed twice, by the cancel and by its attempt:
      # the kill is counted against the athanor once, and the worker
      # service holds nothing of the tree.
      assert budget(ctx, authority) == %{
               in_flight: 0,
               charged: 0,
               charges: [],
               child_slots: child_slots,
               unreaped: 1
             }

      attempts = for id <- [root_id, child_id], do: current_attempt(id)
      wait_until(fn -> Enum.all?(attempts, &(&1 not in RuntimeService.status().attempts)) end)
    end
  end

  # ---------------------------------------------------------------------------

  # The probe as a root, echoing, held at its close: its id, its authority
  # as its runner attached with it, the held close and the attempt its
  # runner holds.
  defp held_root!(ctx) do
    root_id = Prima.UUID7.execution_id()
    TwoServices.hold!(:complete, root_id, once: true)
    start_root(ctx, root_id, %{"op" => "echo"})
    assert_receive {:held, ^root_id, close}, 30_000

    {root_id, TwoServices.entered(root_id),
     %{close: close, host: FormulaHost.current!(ctx.athanor_id, root_id)}}
  end

  # A root run of the probe in a process of its own, which waits on it.
  defp start_root(ctx, root_id, input) do
    test_pid = self()

    spawn(fn ->
      send(
        test_pid,
        {:root, Opus.run_root(ctx, :default, Probe.probe_ref(), input, execution_id: root_id)}
      )
    end)
  end

  # Each child of the root asks for a catalog tool, and is held at that
  # call: the test receives `{:held, id, held}` for each.
  defp hold_children!(root_id) do
    TwoServices.hold!(
      :tool_call,
      fn row, _call -> row != nil and row.parent_execution_id == root_id end,
      []
    )
  end

  defp request(action, reference) do
    %{
      "tool" => "execution",
      "action" => action,
      "args" => %{"reference" => reference, "input" => Probe.held_input(), "type" => "formula"}
    }
  end

  defp refute_orphans_admitted(root_id, authority, row) do
    # The formula's attempt is gone: every child its runner asks CYFR to
    # admit, call-shaped or spawn-shaped, is refused before anything is
    # admitted or charged.
    for guest_fn <- ["call", "spawn"] do
      assert {:error, "lost", _fields} =
               FormulaHost.admit_child(row.host, Probe.probe_ref(), guest_fn, %{
                 "input" => Probe.held_input()
               })
    end

    children =
      from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^root_id, select: e.id)

    assert Arca.Repo.all(children) == []
    assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
    assert charges(Sanctum.TestContext.local(:api), authority) == []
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

  # Every execution of the tree under `root_id`, the root's own row among
  # them.
  defp tree(root_id) do
    from(e in Arca.Schemas.Execution, where: e.root_execution_id == ^root_id, select: e.id)
    |> Arca.Repo.all()
    |> Enum.sort()
  end

  # What the root's budget holds: slots on this node, its reservation's
  # charge and charge rows, the children's execution slots, and the
  # athanor's live unreaped-kill notes.
  defp budget(ctx, authority) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, charges} = Arca.BudgetReservations.charges(actor, authority.budget.id)

    %{
      in_flight: Sanctum.TestContext.invoke_budget(authority).in_flight,
      charged: Arca.BudgetReservations.lookup(actor, authority.budget.id).charged,
      charges: Enum.map(charges, & &1.holder_execution_id),
      child_slots: Prima.Slots.status(Opus.Slots).child_active,
      unreaped: Map.get(Prima.Slots.status(Opus.Slots).unreaped, ctx.athanor_id, 0)
    }
  end

  # A JSON object read back with the atom keys the answer carries.
  defp atomized(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {String.to_existing_atom(key), atomized(value)} end)

  defp atomized(list) when is_list(list), do: Enum.map(list, &atomized/1)
  defp atomized(value), do: value

  defp current_attempt(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id).current_attempt

  defp brief_limits do
    %{
      "timeout" => "1s",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"}
    }
  end

  defp decoded(output) when is_binary(output), do: Jason.decode!(output)
  defp decoded(output) when is_map(output), do: output

  defp raw(output, key), do: output |> decoded() |> Map.fetch!(key) |> Jason.decode!()

  defp charges(ctx, authority) do
    {:ok, charges} =
      Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)

    charges
  end
end
