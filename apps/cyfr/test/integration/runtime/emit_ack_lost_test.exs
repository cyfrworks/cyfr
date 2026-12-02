# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Runtime.EmitAckLostTest do
  @moduledoc """
  An emit CYFR accepted whose acknowledgement is lost on the way back to
  the runner. The step stub, a model reagent the runtime runs for real
  (`model:chat`'s `chat`), emits four text deltas, its usage and its stop,
  and ignores every emit answer as the shipped models do. The suite's wire forwards the stub's
  first `push_deltas` and answers 502 in place of CYFR's answer, so CYFR
  has pushed the event and charged the root's emit budget before the
  runner hears nothing. The event is on the stream once, the budget is
  charged once for it, the runner does not post it again, and the model's
  answer completes the run.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.TwoServices, only: [arm!: 2, lay_seed!: 1, plan!: 2, seen: 1, settled!: 0]

  alias Cyfr.Test.TwoServices
  alias Sanctum.Consent.Bootstrap

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @stub TwoServices.stub()
  @chat "model:chat/chat@1.0.0#chat"
  @stub_text "The stub answers at once."
  # The stub's events, whole and in the order it emits them: its four text
  # deltas, its usage and its stop.
  @stub_emits [
    %{"type" => "text.delta", "text" => "The stub "},
    %{"type" => "text.delta", "text" => "answers "},
    %{"type" => "text.delta", "text" => "at "},
    %{"type" => "text.delta", "text" => "once."},
    %{"type" => "usage", "usage" => %{"input_tokens" => 1, "output_tokens" => 4}},
    %{"type" => "stop", "stop_reason" => "end_turn"}
  ]
  @stub_events length(@stub_emits)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "emit_ack_lost_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(run_dir) end)

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})
    ctx = Sanctum.TestContext.local(:prism)
    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)

    Prima.Test.Env.put_app_env(:arca, :seed_path, lay_seed!(Path.join(run_dir, "seed")))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @stub in minted

    {:ok, ctx: ctx}
  end

  test "an accepted emit whose acknowledgement is lost is on the stream once and charged once",
       %{ctx: ctx} do
    _secrets = arm!(ctx, key: "k-#{System.unique_integer([:positive])}", token: "t-unused")
    plan!(:push_deltas, [:forward_then_drop])

    id = Prima.UUID7.execution_id()
    :ok = Opus.subscribe_events(id, ctx)

    assert {:ok, result} = Opus.run_root(ctx, :default, @stub, chat(), execution_id: id)
    assert %{"ok" => %{"content" => [%{"text" => @stub_text}]}} = result.output

    settled!()

    observed = %{
      live: emits(live_events()),
      replayed: emits(Opus.Events.since(ctx.instance, id, {0, 0}, ctx.athanor_id)),
      charged: emit_charges(ctx, id),
      posted: seen(:push_deltas)
    }

    # Each event whole and once on the stream, in order, live and replayed,
    # and charged once; one post per event, the one whose answer was lost
    # not posted again.
    assert observed == %{
             live: @stub_emits,
             replayed: @stub_emits,
             charged: @stub_events,
             posted: [:forward_then_drop | List.duplicate(:forward, @stub_events - 1)]
           }
  end

  defp chat do
    %{"function" => @chat, "args" => %{"request" => %{"model" => "step-stub", "messages" => []}}}
  end

  defp live_events do
    receive do
      %Cyfr.Bus.ExecutionEvent{} = event -> [Cyfr.Bus.ExecutionEvent.event(event) | live_events()]
    after
      200 -> []
    end
  end

  # Every event the guest emitted, as the stream carries it.
  defp emits(events), do: for(%{type: "emit", data: data} <- events, do: data)

  # The events charged to the root's emit budget (`Opus.Emit`): this
  # member's count in its window.
  defp emit_charges(ctx, root) do
    case :ets.lookup(Prima.RateLimiter.table_name(), {:emit, ctx.athanor_id, root}) do
      [{_key, count, _window_start}] -> count
      [] -> 0
    end
  end
end
