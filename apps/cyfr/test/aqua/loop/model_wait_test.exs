# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.ModelWaitTest do
  @moduledoc """
  The loop waits for a run it dispatched, a brain's answer or a hand's
  tool step, until the run ends at the budget its reagent's manifest
  asks, which the worker service enforces, and keeps no clock of its
  own. A run still running at its budget is stopped by the worker service
  and closed uncertain, its kill counted against the athanor once: a
  brain asking five seconds that never answers ends its turn on the
  timeout sentence, with no kill asked by the host, and the athanor's
  next root is still admitted; a hand's tool step that hangs to its
  budget pauses its turn uncertain, since what it did is not known, rather
  than hand the model an error it may answer by running it again (the
  `:long` test's hand asks past the five minutes the loop once
  kept over every tool step). A hand whose budget ends while its write
  waits at its question wrote nothing for certain: the model is handed
  that, and the turn goes on.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Aqua.Tape
  alias Cyfr.Test.ScriptedWorker

  @model "r:local.openai"
  @hand "r:local.files"
  @budget_ms 5_000

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:ownership_timeout, :timeout]))

    ctx = person!()
    tree = own_tree!(ctx)
    workers = Application.get_env(:cyfr, :locus_runtime_workers)

    on_exit(fn ->
      File.rm_rf!(tree)

      if workers,
        do: Application.put_env(:cyfr, :locus_runtime_workers, workers),
        else: Application.delete_env(:cyfr, :locus_runtime_workers)
    end)

    # A seed of this test's own, whose brain's manifest asks the test's time
    # for one answer and whose files hand the test's time for one run: the
    # shipped reagents, with those limits changed before anything reads
    # them.
    seed = Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    budget = "#{div(@budget_ms, 1000)}s"
    manifest_timeout!(seed, "openai", budget)
    manifest_timeout!(seed, "files", Map.get(tags, :hand_budget, budget))

    # The loop's work stops before its tree is removed and the seed restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    # A turn's model call is a root of its own, admitted only in a filled
    # athanor.
    _filled = Sanctum.TestContext.ready!(ctx.athanor_id)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    :ok = Aqua.Runner.subscribe(Instances.a(), thread.id, ctx.athanor_id)
    {:ok, ctx: ctx, thread: thread}
  end

  test "a brain that never answers is abandoned at its manifest's time, and its turn fails on the timeout",
       %{ctx: ctx, thread: thread} do
    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    turn = accept!(ctx, thread, "hello")
    start_supervised!({ScriptedWorker, ref: @model, script: [:hang]})

    started = System.monotonic_time(:millisecond)
    assert {:failed, _timeout} = Task.await(run(ctx, turn), 60_000)
    waited = System.monotonic_time(:millisecond) - started

    # The worker service stopped the run at its budget, with the run's
    # start and its close around it: far under the ten minutes the loop
    # once gave every model call.
    assert waited >= @budget_ms
    assert waited < 3 * @budget_ms
    {:ok, failed} = Tape.turn(ctx, turn.id)
    assert failed.error =~ ~r/^The model could not be reached: Execution timeout after \d+ms$/

    # The run was stopped at its budget, not by its watchdog, and the loop
    # asked for no kill.
    assert ScriptedWorker.expired() == []
    assert ScriptedWorker.kills() == []
  end

  test "a brain run abandoned at its budget is counted against the athanor once, and its next root is admitted",
       %{ctx: ctx, thread: thread} do
    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    turn = accept!(ctx, thread, "hello")
    start_supervised!({ScriptedWorker, ref: @model, script: [:hang, reply("hi")]})
    assert {:failed, _timeout} = Task.await(run(ctx, turn), 60_000)

    # The stopped guest's native work may still run: CYFR notes it on the
    # athanor's slot, as it notes the runtime's abandoned runs.
    :ok = ScriptedWorker.await_reports()
    assert ScriptedWorker.kills() == []

    assert Map.get(
             Prima.Slots.status(Opus.Slots).unreaped,
             Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id),
             0
           ) == 1

    # One note is under the athanor's cap: its next root is admitted and runs.
    next = accept!(ctx, thread, "again")
    assert :completed = Task.await(run(ctx, next), 30_000)
  end

  # A clock of the loop's at or under the hand's deadline fails
  # this test. One longer than the test's budget, as the five minutes the
  # loop once kept over every tool step, does not: the long test below
  # asks its hand's budget past those five minutes to fail on that one.
  test "a hand's tool step that hangs to its budget pauses its turn uncertain, is counted once against the athanor, and its next root is admitted",
       %{ctx: ctx, thread: thread} do
    hangs_to_its_deadline!(ctx, thread, @budget_ms)
  end

  @budget_long_ms 6 * 60_000
  @tag :long
  @tag hand_budget: "6m"
  @tag timeout: 15 * 60_000
  @tag ownership_timeout: 15 * 60_000
  test "a hand's tool step whose budget is longer than five minutes is waited for to its budget",
       %{ctx: ctx, thread: thread} do
    hangs_to_its_deadline!(ctx, thread, @budget_long_ms)
  end

  # The person was still reading the card when the hand's time ended: the
  # write was never let through, so the turn goes on with that answer, as it
  # does after a "no", and no turn is left paused.
  test "a hand whose time ends at its question hands the model that answer, and the turn goes on",
       %{ctx: ctx, thread: thread} do
    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    turn = accept!(ctx, thread, "write my notes")
    write = %{"action" => "write", "path" => "data/a.txt", "content" => Base.encode64("x")}

    start_supervised!(
      {ScriptedWorker,
       ref: [@model, @hand],
       script: [
         calls([
           {"c1", "files", %{"action" => "write", "path" => "data/a.txt", "content" => "x"}}
         ]),
         {:storage, Map.put(write, "ask_no", 1)},
         :hang,
         reply("You did not answer in time, so I wrote nothing.")
       ]}
    )

    assert :completed = Task.await(run(ctx, turn), @budget_ms + 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)

    sentence =
      "The run ended while it waited for an answer, so the call it waited on was not done."

    assert [%{outcome: "error"} = step] = Enum.filter(steps, &(&1.kind == "tool"))
    {:ok, result} = Tape.message(ctx, step.result_message_id)
    assert result.content =~ sentence

    # What the model read before it answered, and the card it left.
    assert inspect(List.last(ScriptedWorker.calls()).input) =~ sentence
    assert {:ok, [%{state: "left"}]} = Sanctum.Questions.pending(ctx)
    refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "a.txt"])
  end

  # A files hand whose budget is `budget_ms` hangs: the worker service stops
  # its run at that budget and closes it abandoned. What the hand did is
  # unknown, so the turn pauses uncertain rather than hand the model an
  # error it may answer by running the write again; the stopped run is
  # noted against the athanor, under its cap, so its next root runs.
  defp hangs_to_its_deadline!(ctx, thread, budget_ms) do
    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    turn = accept!(ctx, thread, "list my files")

    start_supervised!(
      {ScriptedWorker,
       ref: [@model, @hand],
       script: [calls([{"c1", "files", %{"action" => "list", "path" => "data"}}]), :hang]}
    )

    started = System.monotonic_time(:millisecond)
    assert {:paused, :uncertain} = Task.await(run(ctx, turn), budget_ms + 60_000)
    waited = System.monotonic_time(:millisecond) - started

    assert waited >= budget_ms
    assert ScriptedWorker.expired() == []
    {:ok, steps} = Tape.steps(ctx, turn)

    assert [%{outcome: "uncertain", error: error}] =
             Enum.filter(steps, &(&1.kind == "tool"))

    assert error =~ "Execution timeout after"
    :ok = ScriptedWorker.await_reports()
    assert ScriptedWorker.kills() == []

    assert Map.get(
             Prima.Slots.status(Opus.Slots).unreaped,
             Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id),
             0
           ) == 1

    # The athanor's next root is admitted and runs, in a thread of its own
    # beside the stopped turn's.
    ScriptedWorker.script([reply("hi")])
    {:ok, other} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    next = accept!(ctx, other, "again")
    assert :completed = Task.await(run(ctx, next), 30_000)
  end

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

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

  defp manifest_timeout!(seed, reagent, timeout) do
    [path] =
      Path.wildcard(
        Path.join([seed, "entries", "local", "r", reagent, "*", "cyfr-manifest.json"])
      )

    manifest = path |> File.read!() |> Jason.decode!()
    File.write!(path, Jason.encode!(put_in(manifest, ["caps", "limits", "timeout"], timeout)))
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  defp run(ctx, turn), do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)

  # A person minted for the test with their own athanor, signed in
  # through Prism.
  defp person! do
    n = System.unique_integer([:positive])

    {:ok, person} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|wait#{n}",
        provider: "github",
        email: "wait#{n}@example.com",
        verified: true,
        name: "Wait"
      })

    %{
      Sanctum.TestContext.local(:prism)
      | user_id: person.id,
        athanor_id: Sanctum.Test.People.athanor!(person).id
    }
  end

  # The athanor's tree under the partition's storage root, which no earlier
  # test may have left behind.
  defp own_tree!(ctx) do
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
    refute File.exists?(tree), "#{ctx.athanor_id}'s tree is left from another test"
    tree
  end
end
