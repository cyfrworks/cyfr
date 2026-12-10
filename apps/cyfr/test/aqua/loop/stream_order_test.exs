# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.StreamOrderTest do
  @moduledoc """
  A chat step's stream reaches the thread whole, in order and masked. Every
  `text.delta` the brain emits during its `Opus.run_root/5`
  is forwarded to the thread in sequence order, once, before the loop
  lands the step's row — the forwarder is closed only after the call
  returns, so a delta published after that is never forwarded. A
  credential attached to the brain's request that is split across two
  deltas, with a `tool_call.delta` between them, is never forwarded or
  streamed unmasked. Text held back when the stream ends without a `stop` still
  reaches the thread, before the step's row.

  The loop runs against a scripted worker service whose runner pushes the
  brain's events through its attempt, which masks them with every value
  it attached to the brain's requests.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Aqua.Tape
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.{AttemptFixtures, ScriptedWorker}

  @model "r:local.openai"
  @chat Aqua.ModelChat.functions().chat
  @deltas 50

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    test_path = Path.join(System.tmp_dir!(), "stream_order_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage, cyfr: :locus_runtime_workers]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, test_path})
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    # The loops' work stops before the paths it runs under are restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Sanctum.TestContext.local(:prism)
    # A turn's model call is a root of its own, admitted only in a filled
    # athanor.
    _filled = Sanctum.TestContext.ready!(ctx.athanor_id)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    # The person's key, which the brain's requests carry attached.
    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    :ok = Aqua.Runner.subscribe(Instances.a(), thread.id, ctx.athanor_id)
    {:ok, ctx: ctx, thread: thread}
  end

  test "fifty text deltas reach the thread in sequence order, once each, before the step's row",
       %{ctx: ctx, thread: thread} do
    texts = for i <- 1..@deltas, do: "d#{i} "
    answer = Enum.join(texts)

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         {:emit,
          Enum.map(texts, &%{"type" => "text.delta", "text" => &1}) ++
            [%{"type" => "stop", "stop_reason" => "end_turn"}]},
         reply(answer)
       ]}
    )

    turn = accept!(ctx, thread, "@aqua count")

    assert :completed = Task.await(run(ctx, turn), 60_000)
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000

    events =
      for event <- thread_events(drain()),
          match?({:delta, _}, event) or match?({:message, %{kind: "text", author: "aqua"}}, event),
          do: event

    {deltas, [{:message, row}]} = Enum.split_while(events, &match?({:delta, _}, &1))
    assert row.content == answer

    assert Enum.map(deltas, fn {:delta, delta} -> delta.text end) == texts
    seqs = Enum.map(deltas, fn {:delta, delta} -> delta.seq end)
    assert seqs == Enum.sort(seqs) and seqs == Enum.uniq(seqs)
    assert length(deltas) == @deltas
  end

  test "a credential split across deltas with a tool call between never streams unmasked",
       %{ctx: ctx, thread: thread} do
    secret = "sk-live-0123456789"

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         {:hold, self()},
         {:emit,
          [
            %{"type" => "text.delta", "text" => "your key is sk-li"},
            %{"type" => "tool_call.delta", "index" => 0, "arguments" => "{\"q\":"},
            %{"type" => "text.delta", "text" => "ve-0123456789, keep it"},
            %{"type" => "tool_call.delta", "index" => 0, "arguments" => "1}"},
            %{"type" => "stop", "stop_reason" => "end_turn"}
          ]},
         reply("noted")
       ]}
    )

    turn = accept!(ctx, thread, "@aqua my key")
    task = run(ctx, turn)
    attach!(ctx, secret)
    assert :completed = Task.await(task, 60_000)
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000

    forwarded = for {:delta, delta} <- thread_events(drain()), do: delta.text
    assert Enum.join(forwarded) == "your key is [REDACTED], keep it"
    refute Enum.any?(forwarded, &(&1 =~ secret))

    assert [chat_id] = chat_calls()
    stream = Opus.events_since(Instances.a(), chat_id, {0, 0}, ctx.athanor_id)
    emitted = for %{type: "emit", data: data} <- stream, do: data

    assert [
             %{"type" => "text.delta", "text" => "your key is "},
             %{"type" => "tool_call.delta", "arguments" => "{\"q\":"},
             %{"type" => "text.delta", "text" => "[REDACTED], keep it"},
             %{"type" => "tool_call.delta", "arguments" => "1}"},
             %{"type" => "stop"}
           ] = emitted

    refute inspect(stream, limit: :infinity, printable_limit: :infinity) =~ secret
  end

  test "text held back when the stream ends without a stop reaches the thread before the step's row",
       %{ctx: ctx, thread: thread} do
    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         {:hold, self()},
         {:emit, [%{"type" => "text.delta", "text" => "almost done sk-li"}]},
         reply("almost done sk-li")
       ]}
    )

    turn = accept!(ctx, thread, "@aqua finish")
    task = run(ctx, turn)
    attach!(ctx, "sk-live-0123456789")
    assert :completed = Task.await(task, 60_000)
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000

    events =
      for event <- thread_events(drain()),
          match?({:delta, _}, event) or match?({:message, %{kind: "text", author: "aqua"}}, event),
          do: event

    {deltas, [{:message, row}]} = Enum.split_while(events, &match?({:delta, _}, &1))
    assert Enum.map(deltas, fn {:delta, delta} -> delta.text end) == ["almost done ", "sk-li"]
    assert row.content == "almost done sk-li"
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

  defp run(ctx, turn), do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)

  # The brain's run, held once its runner attached, has `secret` attached
  # to its request as an attached fetch joins it, then plays on.
  defp attach!(ctx, secret) do
    assert_receive {:scripted_probe, runner, id}, 60_000
    held = AttemptFixtures.current!(ctx.athanor_id, id)

    assert :ok =
             Opus.Attempt.call(
               Instances.a(),
               id,
               AttemptFixtures.caller(held),
               {:attached, secret}
             )

    send(runner, :continue)
  end

  defp chat_calls do
    for %{execution_id: id, input: %{"function" => @chat}} <- ScriptedWorker.calls(), do: id
  end

  # What a viewer of the thread heard, as `{kind, data}` pairs.
  defp thread_events(messages),
    do: for(%ThreadEvent{kind: kind, data: data} <- messages, do: {kind, data})

  defp drain do
    receive do
      message -> [message | drain()]
    after
      0 -> []
    end
  end
end
