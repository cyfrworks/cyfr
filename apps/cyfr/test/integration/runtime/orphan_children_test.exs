# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)
Code.require_file("support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.OrphanChildrenTest do
  @moduledoc """
  A reagent's children end with it and never outlive their deadline,
  which is their parent's at most.

  Every child runs in its parent's runner, bounded by the smaller of its
  own node's timeout and what remained of its parent's subtree deadline
  when it was admitted: held at a host call past that, its runner stops
  it, it closes failed with the timeout, its effect unknown, and its
  parent's guest is answered so, uncertain. A run that was cancelled or
  has closed admits no new child its runner asks for: the admission is
  answered `ended`, and no row, no charge row and no invoke slot is left
  behind. A child's close that crosses after its cancel is answered
  `ended` too, and its runner closes it as the cancel ended it; a close
  CYFR recorded before the cancel stands, and the cancel is refused.

  The parent and its children are the `nested-probe`, each child making a
  catalog call held on the suite's wire; a parent's close is held there
  too, to keep it running. The children the deadline cases bound are the
  probe under another name, a dependency the probe's manifest declares,
  whose own manifest gives it one second. What a run that ended asks is
  posted as its runner's host call, over the wire with the keys of its
  attempt (`Cyfr.Test.CallerHost`).
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait
  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Cyfr.Test.CallerHost
  alias Cyfr.Test.NestedExecution, as: Probe

  @moduletag timeout: 120_000
  @moduletag :capture_log

  @brief "r:local.brief-probe:0.1.0"
  @trapping "r:local.trapping-child:1.0.0"
  @terminal Arca.ExecutionEvents.terminal_types()

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "orphan_children_#{System.unique_integer([:positive])}")

    keys = [:test_storage]
    previous = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # An athanor of its own: the kills counted against it are this test's.
    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
    Arca.Test.Actor.athanor!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      for {key, value} <- previous do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    # The probe under another name, declaring one second, is a dependency
    # of the probe's own manifest.
    :ok = Probe.publish_probe!(ctx, name: "brief-probe", limits: brief_limits())

    # A reagent that traps when its `api#run` is asked to: a child that
    # fails on its own, its runner stopping nothing.
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "trapping-child", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    :ok = Probe.publish_probe!(ctx, isolate: false, dependencies: [@brief, @trapping])
    Sanctum.TestContext.ready!(ctx.athanor_id)

    {:ok, ctx: ctx, child_slots: Prima.Slots.status(Opus.Slots).child_active}
  end

  describe "a run that is no longer running" do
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

    # A child begun and one called, the guest waiting on the called one and
    # then on the begun one.
    start_root(
      ctx,
      root_id,
      Probe.steps([%{"start" => brief_child()}, %{"call" => brief_child()}, %{"wait" => 0}])
    )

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

    # Each child's timeout is its own declared second capped by what was
    # left of the parent's, so it ends at or before the parent's deadline.
    timeout = ~r/^Execution timeout after (\d+)ms$/

    for id <- held do
      assert %{error_message: message, error_class: "uncertain"} =
               Arca.Repo.get!(Arca.Schemas.Execution, id)

      assert %{outcome: "uncertain"} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

      assert [_, ms] = Regex.run(timeout, message)
      assert String.to_integer(ms) in 1..1000
      wait_until(fn -> Opus.Attempt.whereis(ctx.instance, id) == nil end)
    end

    # The parent's guest was answered each child's end, the called one's
    # and the begun one's, as uncertain: a child stopped at its budget may
    # have done its work. The case names the operation asked; the timeout's
    # sentence is the record's, above.
    assert_receive {:root, {:ok, %{output: output}}}, 30_000

    assert [
             %{"ok" => nil},
             %{"err" => %{"uncertain" => "admit_child"}},
             %{"err" => %{"uncertain" => "admit_child"}}
           ] = output

    wait_until(fn -> Sanctum.TestContext.invoke_budget(authority).in_flight == 0 end)
    assert charges(ctx, authority) == []
  end

  test "a child that fails on its own is answered as the failure it is", %{ctx: ctx} do
    trap =
      Probe.run(%{"function" => "api#run", "args" => %{"trap" => true}}, reference: @trapping)

    assert {:ok, %{status: :completed, output: [answer]}} =
             Opus.run_root(ctx, Probe.probe_ref(), Probe.steps([%{"call" => trap}]), [])

    assert %{
             "err" => %{
               "failed" => %{"kind" => "child_failed", "message" => message, "remediation" => nil}
             }
           } = answer

    refute message =~ "Execution timeout"
  end

  describe "a cancelled child's close" do
    # The runner stopped the child at its budget, and the cancel ended its
    # row while the close of that stop crossed the wire: CYFR answers the
    # close `ended`, so the runner closes the child as the cancel ended it,
    # answers the parent's guest that CYFR ended it, and the parent goes on
    # to complete in the runner it shares with the child. The cancel's kill
    # finds the child in that runner before the close goes on, and is
    # counted against the athanor once.
    test "crossing after the cancel is answered ended: the child stays cancelled and its parent completes",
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

      start_root(ctx, root_id, Probe.steps([%{"call" => brief_child()}]))
      assert_receive {:held, child_id, _tool}, 30_000
      assert_receive {:held, ^child_id, close}, 30_000
      authority = TwoServices.entered(root_id)

      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, child_id)
      wait_until(fn -> budget(ctx, authority).unreaped == 1 end, 30_000, "the cancel's kill")
      TwoServices.release!(close)

      assert_receive {:root, root}, 30_000

      # The caller's whole answer: the output, the guest's one answer, and
      # the metadata the completed row holds.
      ended_by_cyfr = %{
        "err" => %{
          "failed" => %{
            "kind" => "child_failed",
            "message" => "Execution attempt was ended by CYFR before its close",
            "remediation" => nil
          }
        }
      }

      row = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

      assert root ==
               {:ok,
                %{
                  status: :completed,
                  output: [ended_by_cyfr],
                  read_threads: [],
                  metadata: %{
                    execution_id: root_id,
                    duration_ms: row.duration_ms,
                    function: row.function,
                    reference_digest: row.reference_digest,
                    user_id: ctx.user_id,
                    reference: row.reference,
                    policy_applied: atomized(Jason.decode!(row.host_policy)),
                    signature_verified: false
                  }
                }}

      # Once the child's attempt has heard of its runner's end, the tree
      # holds nothing: the parent completed, the child is cancelled, and
      # the root's budget is whole again.
      wait_until(fn -> Opus.Attempt.whereis(ctx.instance, child_id) == nil end, 30_000)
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

      assert budget(ctx, authority) == %{
               in_flight: 0,
               charged: 0,
               charges: [],
               child_slots: child_slots,
               unreaped: 1
             }

      attempts =
        for id <- [root_id, child_id],
            do: Prima.Instance.Wire.encode(Arca.Test.SuiteBoot.instance(), current_attempt(id))

      wait_until(fn -> Enum.all?(attempts, &(&1 not in RuntimeService.status().attempts)) end)
    end

    # The child answered its parent's call, so its close was recorded, and
    # the parent is held at a catalog call of its own when the cancel
    # lands: the cancel finds the child ended, kills nothing and changes
    # nothing.
    test "recorded before the cancel stands, and the cancel is refused",
         %{ctx: ctx, child_slots: child_slots} do
      root_id = Prima.UUID7.execution_id()
      TwoServices.hold!(:tool_call, root_id, once: true)

      start_root(
        ctx,
        root_id,
        Probe.steps([%{"call" => Probe.run(Probe.echo())}, %{"call" => Probe.search()}])
      )

      assert_receive {:held, ^root_id, root_call}, 30_000
      [child_id] = children_of(root_id)
      authority = TwoServices.entered(root_id)

      closed = %{
        status: "completed",
        error: nil,
        attempt: {"completed", "ok"},
        terminal: ["execution.completed"]
      }

      assert ended(ctx, child_id) == closed
      assert {:error, :not_cancellable} = Opus.cancel(ctx, child_id)
      assert ended(ctx, child_id) == closed

      TwoServices.release!(root_call)
      assert_receive {:root, root}, 30_000
      assert {:ok, %{status: :completed, output: [%{"ok" => echoed}, %{"ok" => searched}]}} = root
      assert Jason.decode!(echoed) == "{}"
      assert is_binary(searched)

      assert tree(root_id) == Enum.sort([root_id, child_id])
      assert %{status: "completed", attempt: {"completed", "ok"}} = ended(ctx, root_id)
      assert ended(ctx, child_id) == closed

      wait_until(fn -> budget(ctx, authority).child_slots == child_slots end, 30_000)

      assert budget(ctx, authority) == %{
               in_flight: 0,
               charged: 0,
               charges: [],
               child_slots: child_slots,
               unreaped: 0
             }
    end
  end

  # ---------------------------------------------------------------------------

  # The probe as a root, echoing, held at its close: its id, its authority
  # as its runner attached with it, the held close and the attempt its
  # runner holds.
  defp held_root!(ctx) do
    root_id = Prima.UUID7.execution_id()
    TwoServices.hold!(:complete, root_id, once: true)
    start_root(ctx, root_id, Probe.echo())
    assert_receive {:held, ^root_id, close}, 30_000

    {root_id, TwoServices.entered(root_id),
     %{close: close, host: CallerHost.current!(ctx.athanor_id, root_id)}}
  end

  # A root run of the probe in a process of its own, which waits on it.
  defp start_root(ctx, root_id, input) do
    test_pid = self()

    spawn(fn ->
      send(
        test_pid,
        {:root, Opus.run_root(ctx, Probe.probe_ref(), input, execution_id: root_id)}
      )
    end)
  end

  # Each child of the root makes a catalog call, and is held at that
  # call: the test receives `{:held, id, held}` for each.
  defp hold_children!(root_id) do
    TwoServices.hold!(
      :tool_call,
      fn row, _call -> row != nil and row.parent_execution_id == root_id end,
      []
    )
  end

  # A child of the brief probe, declaring one second, making one catalog
  # call.
  defp brief_child, do: Probe.run(Probe.held_input(), reference: @brief)

  defp refute_orphans_admitted(root_id, authority, row) do
    # The run's row ended under its runner's claim: the child its runner
    # asks CYFR to admit is answered `ended` before anything is admitted
    # or charged.
    assert CallerHost.admit_child(row.host, Probe.probe_ref(), Probe.held_input()) ==
             {:error, "ended", %{}}

    assert children_of(root_id) == []
    assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
    assert charges(Sanctum.TestContext.local(:api), authority) == []
  end

  defp children_of(parent_id) do
    from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id, select: e.id)
    |> Arca.Repo.all()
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
      unreaped:
        Map.get(
          Prima.Slots.status(Opus.Slots).unreaped,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id),
          0
        )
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

  defp charges(ctx, authority) do
    {:ok, charges} =
      Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)

    charges
  end
end
