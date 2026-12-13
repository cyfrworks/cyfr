# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.WorkspaceStateTest do
  @moduledoc """
  A workspace thread's state through its runner: the person's message to
  a turn that reported its work is new work, which the runner steers into
  the running turn and the thread reads as Working, though a crew member
  beside it waits paused at an unknown outcome (`Arca.TurnStorage`'s
  "Workspace threads").
  """

  use ExUnit.Case, async: false

  alias Aqua.Providers.Workspace
  alias Aqua.Tape
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedWorker

  @model "r:local.openai"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()
    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    athanor = Sanctum.Test.People.athanor!(user)
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, %{provisioned_at: %DateTime{}}} =
      Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)

    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])
    {:ok, daily} = Arca.Test.Days.thread(actor(ctx))
    {:ok, ctx: ctx, daily: daily}
  end

  test "the person's message after Done, beside a paused crew member, is steered in and " <>
         "the thread reads Working",
       %{ctx: ctx, daily: daily} do
    w = open!(ctx, daily)
    [opening] = Threads.messages(actor(ctx), w.id)
    c = crew_turn!(actor(ctx), w)

    {:ok, c} =
      Tape.start_turn(ctx, c, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: 3
      })

    {:ok, step} = Tape.record_model_intent(ctx, c, %{})
    {:ok, _} = Tape.mark_dispatched(ctx, c, step)
    {:ok, _} = Tape.pause_uncertain(ctx, c, %{step_id: step.id, generation: 0})

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         call("r1", "workspace", %{
           "action" => "report",
           "outcome" => "done",
           "summary" => "Done."
         }),
         {:probe, self()},
         :hang
       ]}
    )

    {:ok, %{turn_id: id}} =
      Aqua.Runner.send_message(ctx, w.id, opening.content, :no_chat, opening: opening)

    assert_receive {:scripted_probe, player, _}, 30_000
    send(player, :continue)

    try do
      # Its report is its own record; the paused crew member still waits.
      assert {:ok, %{ended_as: "done"}} = Tape.turn(ctx, id)
      assert %{workspace_state: "stopped"} = thread(ctx, w.id)

      assert {:ok, %{turn_id: ^id, admitted: :steer}} =
               Aqua.Runner.send_message(ctx, w.id, "Add tides", :no_chat, [])

      assert %{running: true} = Aqua.Runner.state(ctx.instance, w.id, ctx.athanor_id)
      assert TurnStorage.steer_pending?(actor(ctx), id)
      assert %{workspace_state: "open"} = thread(ctx, w.id)
    after
      Aqua.Runner.stop_turn(ctx, w.id)
    end
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp thread(ctx, id), do: elem(Threads.get(actor(ctx), id), 1)

  defp call(id, name, args),
    do: %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  # The person opens a workspace thread from a post of the daily thread.
  defp open!(ctx, daily) do
    {:ok, %{message: asked}} =
      TurnStorage.accept_message(actor(ctx), daily.id, %{
        message: %{
          author: ctx.user_id,
          sent_by: "person",
          content: "please write the moon report"
        }
      })

    {:ok, %{workspace: id}} =
      Workspace.handle("workspace", ctx, %{
        "action" => "open",
        "thread" => daily.id,
        "refs" => [asked.id],
        "title" => "Moon report",
        "ask" => "write the moon report"
      })

    thread(ctx, id)
  end

  # Aqua's request of a crew member in `workspace`, delivered into the
  # member's thread as the crew's consumer delivers it: the turn it opens.
  defp crew_turn!(actor, workspace) do
    {:ok, %{message: request}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: "planner",
          status: "pending",
          content: "plan it"
        },
        request: %{
          member: "planner",
          task: "plan it",
          tools: nil,
          options: %{},
          person_id: actor.user_id,
          origin: :interactive
        }
      })

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, crew.id, %{
        message: %{
          author: "aqua",
          sent_by: request.sent_by,
          addressee: crew.agent,
          content: request.content,
          payload: %{"request_id" => request.id}
        },
        turn: %{agent: crew.agent, requested_by: actor.user_id, origin: :interactive},
        reply_address: %{asking_thread_id: workspace.id, request_id: request.id}
      })

    turn
  end
end
