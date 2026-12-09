# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.AbortTest do
  @moduledoc """
  Aborting a turn from outside its process: the fence moves first, a
  catalog handler still running for a dispatched call is stopped, and each
  dispatched step settles by `Arca.Schemas.TurnStep.unresolved/1` — an
  ordinary call is recorded `uncertain`, since a cancel does not prove the
  effect never happened.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  setup do
    Cyfr.Test.Sandbox.setup!()
    ctx = Sanctum.TestContext.local(:prism)
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(Sanctum.Context.actor(ctx), thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    {:ok, ctx: ctx, turn: turn}
  end

  # An abort acts for the opening its runner acts for. One of an ended
  # opening, though the slot is held by the opening that acts now, writes
  # nothing: the fence stays where it was.
  test "an abort for an opening that no longer acts writes nothing", %{ctx: ctx, turn: turn} do
    turn = started!(ctx, turn)
    ended = Prima.Instance.new_activation()

    assert {:error, :control_plane_lost} =
             Aqua.Loop.abort(ctx, turn, "stopped", fn -> :ok end, ended)

    assert {:ok, still} = TurnStorage.get(Sanctum.Context.actor(ctx), turn.id)
    assert still.fence == turn.fence
    assert still.status == turn.status
  end

  test "an in-process handler still running is stopped, and its call is uncertain", %{
    ctx: ctx,
    turn: turn
  } do
    turn = started!(ctx, turn)

    {:ok, model} =
      TurnStorage.put_step(Sanctum.Context.actor(ctx), turn.id, %{
        kind: "model",
        fence: turn.fence
      })

    call = proposed!(ctx, turn, model, "c1", "notes.keep")

    {:ok, call} =
      TurnStorage.dispatch_step(Sanctum.Context.actor(ctx), call.id, stood(ctx, turn))

    handler = spawn(fn -> Process.sleep(:infinity) end)
    ref = Process.monitor(handler)
    handle = {turn.id, call.id, call.generation}
    :ok = Sanctum.RunningTasks.claim(Instances.a(), handle)
    :ok = Sanctum.RunningTasks.register_handle(Instances.a(), handle, handler)

    assert {:ok, aborted} = Aqua.Loop.abort(ctx, turn, "stopped")
    assert aborted.fence != turn.fence

    assert_receive {:DOWN, ^ref, :process, ^handler, :cancelled}, 1_000

    assert {:ok, %{dispatch_state: "uncertain"}} =
             TurnStorage.step(Sanctum.Context.actor(ctx), call.id)

    # The loop that held the old fence writes nothing more.
    assert {:error, :superseded} =
             TurnStorage.close_step(Sanctum.Context.actor(ctx), call.id, "ok", %{
               fence: turn.fence
             })
  end

  # The gate's handler is claimed by the worker waiting on it. An abort
  # that stops the worker and then finds the member's slot lost settles
  # nothing here, so the worker's death alone must stop the handler.
  test "a handler whose worker the abort stops is stopped even when the slot is lost before settling",
       %{ctx: ctx, turn: turn} do
    turn = started!(ctx, turn)

    {:ok, model} =
      TurnStorage.put_step(Sanctum.Context.actor(ctx), turn.id, %{
        kind: "model",
        fence: turn.fence
      })

    call = proposed!(ctx, turn, model, "c1", "notes.keep")

    {:ok, call} =
      TurnStorage.dispatch_step(Sanctum.Context.actor(ctx), call.id, stood(ctx, turn))

    handle = {turn.id, call.id, call.generation}
    test = self()

    worker =
      spawn(fn ->
        :ok = Sanctum.RunningTasks.claim(Instances.a(), handle)

        Task.Supervisor.async_nolink(Sanctum.Gate.TaskSupervisor, fn ->
          :ok = Sanctum.RunningTasks.register_handle(Instances.a(), handle, self())
          send(test, {:handler, self()})
          Process.sleep(:infinity)
        end)

        Process.sleep(:infinity)
      end)

    assert_receive {:handler, handler}, 1_000
    ref = monitor!(handler)

    Cyfr.Test.Lease.keep!()

    stop = fn ->
      worker_ref = Process.monitor(worker)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 1_000
      Arca.ControlPlane.record(Instances.a(), :lost)
    end

    assert {:error, :control_plane_lost} = Aqua.Loop.abort(ctx, turn, "stopped", stop)

    assert_receive {:DOWN, ^ref, :process, ^handler, :cancelled}, 1_000
    :sys.get_state(Sanctum.RunningTasks)
    assert [] = :ets.lookup(Sanctum.RunningTasks.Handles, handle)

    # The step is the successor's to settle.
    assert {:ok, %{dispatch_state: "dispatched"}} =
             TurnStorage.step(Sanctum.Context.actor(ctx), call.id)
  end

  test "a model request closes as an error, and a flush's call closes with its outcome unknown",
       %{
         ctx: ctx,
         turn: turn
       } do
    turn = started!(ctx, turn)

    {:ok, flush} =
      TurnStorage.put_step(Sanctum.Context.actor(ctx), turn.id, %{
        kind: "model",
        purpose: "flush",
        fence: turn.fence
      })

    note = proposed!(ctx, turn, flush, "n1", "notes")

    {:ok, _} =
      TurnStorage.dispatch_step(Sanctum.Context.actor(ctx), note.id, stood(ctx, turn))

    {:ok, model} =
      TurnStorage.put_step(Sanctum.Context.actor(ctx), turn.id, %{
        kind: "model",
        dispatch_state: "dispatched",
        fence: turn.fence
      })

    assert {:ok, _aborted} = Aqua.Loop.abort(ctx, turn, "stopped")

    assert {:ok, %{dispatch_state: "closed", outcome: "uncertain"}} =
             TurnStorage.step(Sanctum.Context.actor(ctx), note.id)

    assert {:ok, %{dispatch_state: "closed", outcome: "error"}} =
             TurnStorage.step(Sanctum.Context.actor(ctx), model.id)

    refute TurnStorage.restricted?(Sanctum.Context.actor(ctx), turn.id)
  end

  test "a lost abort fence leaves the successor and its worker untouched", %{ctx: ctx, turn: turn} do
    {:ok, successor} =
      TurnStorage.supersede(Sanctum.Context.actor(ctx), turn.id, %{fence: turn.fence})

    test = self()

    assert {:error, :superseded} =
             Aqua.Loop.abort(ctx, turn, "stopped", fn -> send(test, :stopped) end)

    refute_received :stopped
    assert {:ok, ^successor} = Aqua.Tape.turn(ctx, turn.id)
  end

  test "failed worker shutdown raises the fence but does not settle the turn", %{
    ctx: ctx,
    turn: turn
  } do
    assert {:error, :workers_not_stopped} =
             Aqua.Loop.abort(ctx, turn, "stopped", fn -> {:error, :workers_not_stopped} end)

    assert {:ok, %{status: "accepted", fence: fence}} = Aqua.Tape.turn(ctx, turn.id)
    assert fence == turn.fence + 1

    refute Enum.any?(
             Threads.messages(Sanctum.Context.actor(ctx), turn.thread_id),
             &(&1.kind == "turn_aborted")
           )
  end

  # A `notes.keep` call a model's response proposed, recorded with the
  # model step's close (`Arca.TurnStorage.commit_events/3`).
  defp proposed!(ctx, turn, model, id, name) do
    {:ok, %{asks: [%{step: step}]}} =
      TurnStorage.commit_events(
        Sanctum.Context.actor(ctx),
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "tool",
               tool: "notes",
               action: "keep",
               idempotency_key: "call:#{turn.id}:#{model.id}:#{id}",
               call: %{
                 kind: "tool_call",
                 content: name,
                 payload: %{
                   "tool_call_id" => id,
                   "name" => name,
                   "tool" => "notes",
                   "action" => "keep",
                   "step_id" => model.id
                 }
               }
             }}
          ],
          position: {:step, model.id}
        }
      )

    step
  end

  # A runner records steps on a running turn only: these turns are
  # started under their athanor's standing, with no loop, which is all an
  # abort needs.
  # A step's writes under the turn's standing, as the loop makes them.
  defp stood(ctx, turn),
    do: Map.new([fence: turn.fence] ++ Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id))

  defp started!(ctx, turn) do
    {:ok, started} =
      TurnStorage.start(
        Sanctum.Context.actor(ctx),
        turn.id,
        Map.new(
          [fence: turn.fence, recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()] ++
            Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id)
        )
      )

    started
  end

  # A monitor request is a signal: `Process.monitor/1` returns before the
  # process has taken it, and an exit sent on another path (the registry
  # stopping a task whose claimer died) can reach it first, leaving the
  # monitor to answer `:noproc`. The process's answer to `Process.info/2`
  # comes after the monitor has landed.
  defp monitor!(pid) do
    ref = Process.monitor(pid)
    assert {:monitored_by, by} = Process.info(pid, :monitored_by)
    assert self() in by
    ref
  end
end
