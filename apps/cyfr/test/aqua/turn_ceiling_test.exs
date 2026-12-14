# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.TurnCeilingTest do
  @moduledoc """
  A turn is offered exactly what its soul's tool list names. At the turn:
  a person's message to Aqua is admitted and its turn runs to its answer.
  At the gate: with the turn's lineage, a catalog action passes
  (`Sanctum.Gate.call_in_turn/4`). A crew member is offered no more than
  the soul: its own file that names tools is refused, and its turn runs
  nothing.
  """

  use ExUnit.Case, async: false

  alias Aqua.{Runner, Tape}
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.{AthanorFixture, Instances, ScriptedWorker}

  @model "r:local.openai"

  setup_all do
    fixture =
      AthanorFixture.prepare!(
        reagents: ~w(openai files http),
        mode: :provision,
        person: :local
      )

    {:ok, athanor_fixture: fixture}
  end

  setup %{athanor_fixture: fixture} do
    # Deliberate crashes in other tests must not spend this test's restart budget.
    :ok = Supervisor.terminate_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
    {:ok, _} = Supervisor.restart_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)

    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()
    ctx = AthanorFixture.checkout!(fixture)
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    :ok = Runner.subscribe(Instances.a(), thread.id, ctx.athanor_id)
    {:ok, ctx: ctx, thread: thread}
  end

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  # A turn of the person's running at its fence under its athanor's
  # standing, as the loop starts one, and the lineage the loop's calls
  # carry from it (`Aqua.Loop.Binding`).
  defp running_turn!(ctx, thread) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua list my notes"},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {:ok, running} =
      Tape.start_turn(ctx, turn, %{
        grant: grant,
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    %{
      turn_id: running.id,
      fence: running.fence,
      step_id: "step_ceiling",
      thread_id: thread.id,
      called_by_page: false
    }
  end

  # `notes.list` called from the turn `lineage` names.
  defp list_notes(guest, lineage),
    do: Aqua.Ops.call_in_turn("notes", guest, %{"action" => "list"}, lineage: lineage)

  test "at the turn: a person's message to Aqua is admitted and its turn runs to its answer",
       %{ctx: ctx, thread: thread} do
    start_supervised!({ScriptedWorker, ref: @model, script: [reply("hello back")]})

    assert {:ok, %{admitted: :turn, turn_id: turn_id}} =
             Runner.send_message(ctx, thread.id, "@aqua say hello", :no_chat, [])

    assert_receive %ThreadEvent{kind: :turn_finished}, 60_000
    assert {:ok, %{status: "completed", error: nil}} = Tape.turn(ctx, turn_id)

    rows = Threads.messages(Sanctum.Context.actor(ctx), thread.id)
    assert Enum.any?(rows, &(&1.turn_id == turn_id and &1.content == "hello back"))
    refute Enum.any?(rows, &(&1.kind == "system"))
  end

  test "at the gate: with the turn's lineage, a catalog action passes",
       %{ctx: ctx, thread: thread} do
    lineage = running_turn!(ctx, thread)
    guest = Sanctum.Context.enter_guest(ctx)

    assert {:ok, _notes} = list_notes(guest, lineage)
  end

  test "a crew member's own file that names tools is refused, and its turn runs nothing",
       %{ctx: ctx, thread: thread} do
    start_supervised!({ScriptedWorker, ref: @model, script: [reply("never asked")]})
    actor = Sanctum.Context.actor(ctx)

    :ok =
      Arca.put(
        actor,
        Aqua.Files.Path.crew_file("planner"),
        "---\ntitle: Planner\ndescription: Plans.\navoid: Building.\n" <>
          "brain_ref: #{@model}\nmodel: claude-sonnet-5-5\ntools:\n  - notes.forget\n---\n"
      )

    assert {:error, :crew_has_no_tools} = Aqua.Files.Index.snapshot(ctx, "planner")

    {:ok, child} = Threads.crew_thread(actor, thread.id, "planner")

    {:ok, %{turn: turn}} =
      Tape.accept(ctx, child.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "forget my notes"},
        turn: %{agent: "planner", requested_by: ctx.user_id}
      })

    assert {:failed, :crew_has_no_tools} = Aqua.Loop.run(ctx: ctx, turn_id: turn.id)
    assert {:ok, %{status: "failed"}} = Tape.turn(ctx, turn.id)
    assert ScriptedWorker.calls() == []
    assert nil == Arca.Repo.get_by(Arca.Schemas.Execution, turn_id: turn.id)
  end
end
