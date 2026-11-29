# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Runtime.EmitAckLostTest do
  @moduledoc """
  An emit CYFR accepted whose acknowledgement is lost on the way back to
  the runner. The step stub, a model catalyst the runtime runs for real,
  emits four text deltas, its usage and its stop, and ignores every emit
  answer as the shipped models do. The suite's wire forwards the stub's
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
  @stub_text "The stub answers at once."
  @stub_deltas ["The stub ", "answers ", "at ", "once."]
  # The stub's events: its four deltas, its usage and its stop.
  @stub_events 6

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "emit_ack_lost_#{System.unique_integer([:positive])}")
    keys = [arca: :base_path, arca: :seed_path]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    on_exit(fn ->
      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(run_dir)
    end)

    Application.put_env(:arca, :base_path, Path.join(run_dir, "data"))
    ctx = Sanctum.TestContext.local(:prism)
    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)

    Application.put_env(:arca, :seed_path, lay_seed!(Path.join(run_dir, "seed")))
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
    assert %{"data" => %{"content" => [%{"text" => @stub_text}]}} = result.output

    settled!()

    observed = %{
      live: delta_texts(live_events()),
      replayed: delta_texts(Opus.Events.since(id, {0, 0}, ctx.athanor_id)),
      charged: emit_charges(ctx, id),
      posted: seen(:push_deltas)
    }

    # Each event once on the stream, live and replayed, and charged once;
    # one post per event, the one whose answer was lost not posted again.
    assert observed == %{
             live: @stub_deltas,
             replayed: @stub_deltas,
             charged: @stub_events,
             posted: [:forward_then_drop | List.duplicate(:forward, @stub_events - 1)]
           }
  end

  defp chat, do: %{"operation" => "chat", "params" => %{}}

  defp live_events do
    receive do
      %Cyfr.Bus.ExecutionEvent{} = event -> [Cyfr.Bus.ExecutionEvent.event(event) | live_events()]
    after
      200 -> []
    end
  end

  defp delta_texts(events) do
    for %{type: "emit", data: %{"type" => "text.delta", "text" => text}} <- events, do: text
  end

  # The events charged to the root's emit budget (`Opus.Emit`): this
  # member's count in its window.
  defp emit_charges(ctx, root) do
    case :ets.lookup(Prima.RateLimiter.table_name(), {:emit, ctx.athanor_id, root}) do
      [{_key, count, _window_start}] -> count
      [] -> 0
    end
  end
end
