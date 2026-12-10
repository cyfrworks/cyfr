# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.FilesHandHostRootsTest do
  @moduledoc """
  The assistant cannot rewrite its own definition through the files hand:
  a `files.write` to the soul's file, run end to end from a turn through
  the files reagent and its guest storage door, is refused and leaves the
  file as it was, while the same hand writes under `data/`. And what it
  writes under `data/playground/` lands in its own thread's folder there,
  whatever thread the path names.

  The loop, the gate, the files reagent (run on the runtime) and its
  storage door are real; the model is scripted.
  """

  use ExUnit.Case, async: false

  alias Aqua.Files.Path, as: AquaPath
  alias Aqua.Tape
  alias Cyfr.Test.ScriptedWorker
  alias Sanctum.Consent.Bootstrap

  @model "r:local.openai"
  @files "r:local.files"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    # The person whose turn it is: the files reagent's storage lines are
    # theirs to answer.
    {ctx, _user} =
      Sanctum.TestContext.person!(ScriptedWorker.athanor!(Sanctum.TestContext.local(:prism)))

    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
    refute File.exists?(tree), "#{ctx.athanor_id}'s tree is left from another test"

    on_exit(fn -> File.rm_rf!(tree) end)
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))

    # The loops' work stops before their tree is removed and the seed tree restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    # A turn's model call is a root of its own, admitted only in a filled
    # athanor.
    _filled = Sanctum.TestContext.ready!(ctx.athanor_id)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    {:ok, _} = Bootstrap.run(ctx)
    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, @files])

    # The person answered the files reagent's writes under `data/` "always"
    # for their Aqua, as a card's "always" answers it.
    line = "storage write data/"

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        "files",
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: {:agent, Prima.AgentRef.soul_name()}}
      )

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

  test "a page written under data/playground/ lands in the turn's thread's folder, never another's",
       %{ctx: ctx, thread: thread} do
    theirs = Prima.UUID7.generate_id("thread")
    turn = accept!(ctx, thread, "@aqua draw me a page")

    script!([
      calls([
        {"c1", "files",
         %{"action" => "write", "path" => "data/playground/index.html", "content" => "<p>mine"}}
      ]),
      calls([
        {"c2", "files",
         %{
           "action" => "write",
           "path" => "data/playground/#{theirs}/index.html",
           "content" => "<p>theirs"
         }}
      ]),
      reply("done")
    ])

    assert :completed = run(ctx, turn)
    actor = Sanctum.Context.actor(ctx)

    # The daily thread's folder is `daily`, whichever day's thread asked.
    assert %{outcome: "ok"} = step_result(ctx, turn, "c1")
    assert {:ok, "<p>mine"} = Arca.get(actor, ~w(data playground daily index.html))

    # A path naming another thread's folder names one inside this thread's.
    assert %{outcome: "ok"} = step_result(ctx, turn, "c2")

    assert {:ok, "<p>theirs"} =
             Arca.get(actor, ["data", "playground", "daily", theirs, "index.html"])

    assert {:error, _absent} = Arca.get(actor, ["data", "playground", theirs, "index.html"])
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
