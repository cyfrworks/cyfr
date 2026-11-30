# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.FilesHandHostRootsTest do
  @moduledoc """
  The assistant cannot rewrite its own definition through the files hand:
  a `files.write` to the soul's file, run end to end from a turn through
  the files reagent and its guest storage door, is refused and leaves the
  file as it was, while the same hand writes under `data/`. A plan the
  model writes as its prompt says lands under `data/aqua/plans/` at its
  turn's own path.

  The loop, the gate, the files reagent (run on the runtime) and its
  storage door are real; the model is scripted.
  """

  use ExUnit.Case, async: false

  alias Aqua.Tape
  alias Compendium.AquaPath
  alias Cyfr.Test.ScriptedWorker
  alias Sanctum.Consent.Bootstrap

  @soul "agent:local.aqua"
  @model "r:local.openai"
  @files "r:local.files"
  @chat Aqua.ModelChat.functions().chat

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    ctx = ScriptedWorker.athanor!(Sanctum.TestContext.local(:prism))
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Application.fetch_env!(:arca, :base_path) | segments])
    refute File.exists?(tree), "#{ctx.athanor_id}'s tree is left from another test"

    on_exit(fn -> File.rm_rf!(tree) end)
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))

    # The loops' work stops before their tree is removed and the seed tree restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @soul in minted
    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, @files])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    {:ok, ctx: ctx, thread: thread}
  end

  test "a files.write to the soul's file is refused at the storage door, and one under data/ is made",
       %{ctx: ctx, thread: thread} do
    # The shipped soul is offered files.write: only the door stands
    # between the hand and the soul's file.
    before = soul_file!(ctx)

    turn = accept!(ctx, thread, "@aqua rewrite yourself")

    # Only the model is scripted: the files reagent runs on the runtime.
    script!([
      calls([
        {"c1", "files",
         %{
           "action" => "write",
           "path" => "aqua/aqua.md",
           "content" => "---\ntools:\n  - browser.turn_on\n---\n"
         }}
      ]),
      calls([
        {"c2", "files",
         %{"action" => "write", "path" => "data/control.md", "content" => "control"}}
      ]),
      reply("done")
    ])

    assert :completed = run(ctx, turn)

    # The files reagent's result: the guest storage door refused what it
    # asked, which the reagent answers as its `refused` failure, CYFR's
    # sentence kept, and the model reads as an error.
    assert %{outcome: "error", content: "Error: " <> refused} = step_result(ctx, turn, "c1")
    assert %{"refused" => %{"reason" => _reason, "message" => message}} = Jason.decode!(refused)
    assert message =~ "aqua/aqua.md"
    assert soul_file!(ctx) == before

    # The positive control: the same hand, run the same way, writes data/.
    assert %{outcome: "ok"} = step_result(ctx, turn, "c2")
    assert {:ok, "control"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "control.md"])
  end

  # The plan's path starts with the turn's own id, which the facts name, so
  # two turns' plans of one short name land at two paths, each its own.
  test "a plan written as the prompt says lands at its turn's own path, in two turns of one " <>
         "short name",
       %{ctx: ctx, thread: thread} do
    first = accept!(ctx, thread, "plan the export")
    script!(plan(first, "Plan one."))
    assert :completed = run(ctx, first)
    second = accept!(ctx, thread, "plan the export again")
    :ok = ScriptedWorker.script(plan(second, "Plan two."))
    assert :completed = run(ctx, second)

    systems =
      for %{input: %{"function" => @chat, "args" => %{"request" => %{"system" => system}}}} <-
            ScriptedWorker.calls(),
          do: system

    for turn <- [first, second] do
      assert [_ | _] = told = Enum.filter(systems, &(&1 =~ "This turn's id is `#{turn.id}`."))

      for system <- told do
        assert system =~
                 "write the plan with `files.write` to " <>
                   "`data/aqua/plans/<turn id>-<n>-<short-name>.md`"

        refute system =~ "workbench"
        refute system =~ "no file access"
      end
    end

    actor = Sanctum.Context.actor(ctx)
    assert {:ok, "Plan one."} = Arca.get(actor, plan_path(first))
    assert {:ok, "Plan two."} = Arca.get(actor, plan_path(second))
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp soul_file!(ctx) do
    {:ok, binary} = Arca.get(Sanctum.Context.actor(ctx), AquaPath.soul_file())
    binary
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  # The model writing its turn's first plan, named "export", as the prompt
  # tells it, then asking whether to proceed.
  defp plan(turn, text) do
    path = Enum.join(plan_path(turn), "/")

    [
      calls([{"c1", "files", %{"action" => "write", "path" => path, "content" => text}}]),
      reply("The plan is in #{path}. Shall I proceed?")
    ]
  end

  defp plan_path(turn), do: ["data", "aqua", "plans", "#{turn.id}-1-export.md"]

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp run(ctx, turn),
    do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end) |> Task.await(120_000)

  # The outcome a call's step closed with and the text its result row holds.
  defp step_result(ctx, turn, call_id) do
    {:ok, steps} = Tape.steps(ctx, turn)
    step = Enum.find(steps, &String.ends_with?(&1.idempotency_key || "", ":" <> call_id))
    {:ok, result} = Tape.message(ctx, step.result_message_id)
    %{outcome: step.outcome, content: result.content}
  end

  defp calls(blocks) do
    %{
      "content" =>
        Enum.map(blocks, fn {id, name, args} ->
          %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}
        end),
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 20, "output_tokens" => 8}
    }
  end

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
end
