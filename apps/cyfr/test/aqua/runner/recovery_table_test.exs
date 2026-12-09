# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Runner.RecoveryTableTest do
  @moduledoc """
  A running turn a dead runner left with its launch dispatched, found at
  recovery, is taken over like any running turn, the launch never
  dispatched again by the plan, and a turn another process holds is left
  to it. A running turn whose take finds this member's slot taken by a
  successor refuses the plan as a lost slot, with nothing written: its
  turns are the slot holder's. A running turn taken over, and carried on,
  says the restart happened during it.
  """

  use ExUnit.Case, async: false

  alias Aqua.Runner.{RecoveryPolicy, RecoveryTable}
  alias Aqua.Tape
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Test.Instances

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Sanctum.TestContext.athanor!()
    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp started!(ctx) do
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    {:ok, turn} =
      Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: RecoveryPolicy.max_attempts()
      })

    turn
  end

  # The turn as a dead runner leaves it mid launch: the launch step a
  # model response proposed, dispatched, the turn still running.
  defp launch_dispatched!(ctx, turn) do
    {:ok, model} = Tape.record_model_intent(ctx, turn, %{})

    {:ok, %{asks: [%{step: proposed}]}} =
      Tape.commit_events(
        ctx,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "launch",
               tool: "execution",
               action: "run",
               idempotency_key: "call:#{turn.id}:#{model.id}:l1",
               call: %{
                 kind: "tool_call",
                 content: "execution.run",
                 payload: %{
                   "tool_call_id" => "l1",
                   "name" => "execution.run",
                   "tool" => "execution",
                   "action" => "run",
                   "arguments" => %{
                     "reference" => "r:local.nowhere:1.0.0",
                     "function" => "api#run",
                     "args" => %{}
                   },
                   "kind" => "execute",
                   "step_id" => model.id
                 }
               }
             }}
          ],
          position: {:step, model.id}
        }
      )

    {:ok, dispatched} = Tape.mark_dispatched(ctx, turn, proposed)
    dispatched
  end

  # A running turn as a dead runner leaves it holding an unknown outcome:
  # a call dispatched and marked uncertain, with no row covering it.
  defp uncertain!(ctx, turn) do
    {:ok, model} = Tape.record_model_intent(ctx, turn, %{})

    {:ok, %{asks: [%{step: proposed}]}} =
      Tape.commit_events(
        ctx,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "tool",
               tool: "http",
               action: "get",
               idempotency_key: "call:#{turn.id}:#{model.id}:c1",
               call: %{
                 kind: "tool_call",
                 content: "http.get",
                 payload: %{
                   "tool_call_id" => "c1",
                   "name" => "http.get",
                   "tool" => "http",
                   "action" => "get",
                   "arguments" => %{"url" => "https://example.test/"},
                   "kind" => "execute",
                   "step_id" => model.id
                 }
               }
             }}
          ],
          position: {:step, model.id}
        }
      )

    {:ok, dispatched} = Tape.mark_dispatched(ctx, turn, proposed)
    {:ok, _marked} = Tape.mark_uncertain(ctx, turn, dispatched, "lost")
    assert Tape.unacknowledged_episode?(ctx, turn)
  end

  # The turn, its steps and its thread's rows, as one read.
  defp rows(ctx, turn),
    do:
      {Tape.turn(ctx, turn.id), Tape.steps(ctx, turn),
       Threads.messages(Sanctum.Context.actor(ctx), turn.thread_id)}

  defp aborted(ctx, turn),
    do:
      Enum.filter(
        Threads.messages(Sanctum.Context.actor(ctx), turn.thread_id),
        &(&1.kind == "turn_aborted")
      )

  test "a running turn left with its launch dispatched is taken over like any running turn, " <>
         "the launch never dispatched again by the plan",
       %{ctx: ctx} do
    turn = started!(ctx)
    launch = launch_dispatched!(ctx, turn)
    assert launch.dispatch_state == "dispatched"
    turn_id = turn.id
    assert aborted(ctx, turn) == []

    assert {:ok, [{:adopt, %{id: ^turn_id, status: "running", recovery_attempts: 1} = taken}]} =
             RecoveryTable.plan(ctx, turn.thread_id)

    assert taken.fence > turn.fence

    # The launch is left as the dead runner left it, for the adopted loop
    # to settle as an unknown outcome: the plan dispatches nothing again.
    assert {:ok, %{dispatch_state: "dispatched", generation: generation}} =
             Tape.step(ctx, launch.id)

    assert generation == launch.generation
    {:ok, steps} = Tape.steps(ctx, turn)
    assert [%{id: only}] = Enum.filter(steps, &(&1.kind == "launch"))
    assert only == launch.id
    assert [row] = aborted(ctx, turn)
    assert {row.turn_id, Threads.payload(row)} == {turn_id, %{"restarted" => true}}
  end

  test "a running turn with its launch dispatched that another process holds is left to it", %{
    ctx: ctx
  } do
    turn = started!(ctx)
    launch = launch_dispatched!(ctx, turn)
    turn_id = turn.id
    me = self()

    {:ok, _} = Registry.register(Aqua.RunnerRegistry, {:turn, Instances.a().id, turn_id}, nil)

    assert {:ok, [{:held, %{id: ^turn_id}, ^me}]} = RecoveryTable.plan(ctx, turn.thread_id)
    assert {:ok, %{dispatch_state: "dispatched"}} = Tape.step(ctx, launch.id)

    assert {:ok, %{status: "running", fence: fence, recovery_attempts: 0}} =
             Tape.turn(ctx, turn_id)

    assert fence == turn.fence
    assert aborted(ctx, turn) == []
  end

  test "a running turn taken over at recovery is carried on, with the line that says the " <>
         "restart happened during it",
       %{ctx: ctx} do
    turn = started!(ctx)
    turn_id = turn.id

    assert {:ok, [{:adopt, %{id: ^turn_id}}]} = RecoveryTable.plan(ctx, turn.thread_id)
    assert [row] = aborted(ctx, turn)
    assert {row.turn_id, Threads.payload(row)} == {turn_id, %{"restarted" => true}}
  end

  # This member still believes it holds its slot (its cached standing)
  # after a successor took it over: the take's own transaction finds the
  # slot lost and writes nothing, and the plan is refused as a lost slot,
  # never answered with the turn given up as one that could not be taken.
  describe "a slot a successor took" do
    test "a running turn's takeover refuses the plan, nothing written", %{ctx: ctx} do
      turn = started!(ctx)
      slot = Arca.Test.Lease.hold!()
      :ok = Arca.Test.Lease.take_over!(slot)
      before = rows(ctx, turn)

      assert {:error, :control_plane_lost} = RecoveryTable.plan(ctx, turn.thread_id)
      assert rows(ctx, turn) == before
      assert {:ok, %{status: "running", recovery_attempts: 0}} = elem(before, 0)
    end

    test "a running turn holding an unknown outcome is not set down: the plan is refused", %{
      ctx: ctx
    } do
      turn = started!(ctx)
      uncertain!(ctx, turn)
      slot = Arca.Test.Lease.hold!()
      :ok = Arca.Test.Lease.take_over!(slot)
      before = rows(ctx, turn)

      assert {:error, :control_plane_lost} = RecoveryTable.plan(ctx, turn.thread_id)
      assert rows(ctx, turn) == before
      assert {:ok, %{status: "running"}} = elem(before, 0)
      assert aborted(ctx, turn) == []
    end
  end
end
