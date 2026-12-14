# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.SharedLimitsTest do
  @moduledoc """
  One manifest's rate holds across two worker services. The step stub's
  manifest allows 10 invocations a minute, and its runs are split between
  the runtime, which runs the stub for real, and the scripted service,
  each reached over HTTP: ten invocations are admitted between them and
  the eleventh is refused whichever service it was headed for.

  The rate has one authority, on the host: admission's (`Opus.Rates`). A
  worker service counts nothing that admits.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.TwoServices
  import Prima.Test.Wait

  alias Prima.Authority
  alias Cyfr.Test.{RuntimeService, ScriptedWorker}

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @stub stub()
  @stub_ref "#{stub()}:#{version()}"
  @slots Opus.Slots
  @rate %{requests: 10, window: "1m"}
  @local RuntimeService.service()
  @other ScriptedWorker.service()

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "shared_limits_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage, arca: :seed_path, cyfr: :locus_runtime_workers]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})

    ctx = Sanctum.TestContext.local(:prism)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      fresh_limits!(ctx)

      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    # The rate: what the stub's manifest asks for is what a run holds.
    seed =
      lay_seed!(Path.join(run_dir, "seed"),
        limits: %{"rate_limit" => %{"requests" => @rate.requests, "window" => @rate.window}}
      )

    Application.put_env(:arca, :seed_path, seed)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)

    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, @stub)
    assert %{rate_limit: @rate} = Authority.limits(authority)

    # The rate window and the unreaped notes are this boot's, not the
    # sandbox's: every test of the athanor draws on them.
    fresh_limits!(ctx)

    {:ok, ctx: ctx}
  end

  # ---------------------------------------------------------------------------
  # The rate
  # ---------------------------------------------------------------------------

  test "ten invocations a minute are ten across both services, and the eleventh is refused on either",
       %{ctx: ctx} do
    answers = for n <- 1..5, do: %{"content" => [%{"type" => "text", "text" => "scripted #{n}"}]}
    start_supervised!({ScriptedWorker, ref: @stub, script: answers})

    admitted =
      for n <- 1..@rate.requests do
        service = if rem(n, 2) == 1, do: @local, else: @other
        id = Prima.UUID7.execution_id()
        route!(service)
        assert {:ok, %{status: :completed}} = invoke(ctx, id)
        assert %{state: "completed", service_id: ^service} = attempt(ctx, id)
        {service, id}
      end

    # Five ran on each, and the window is full.
    assert %{@local => 5, @other => 5} = Enum.frequencies_by(admitted, &elem(&1, 0))
    assert length(ScriptedWorker.calls()) == 5

    assert {:ok, 10, 0, _window_ms} =
             Arca.RateWindows.estimate(Sanctum.Context.actor(ctx), @stub_ref, 10, 60_000)

    # A refused invocation is recorded failed, and no runner claims it.
    for service <- [@local, @other] do
      id = Prima.UUID7.execution_id()
      route!(service)
      assert {:error, "Execution failed: Too many requests; retry in " <> _} = invoke(ctx, id)
      assert %{state: "failed", service_id: ^service, claimed_by: nil} = attempt(ctx, id)
    end

    # Neither service was asked to run a refused invocation.
    assert length(ScriptedWorker.calls()) == 5
    assert {:ok, %{attempts: []}} = ScriptedWorker.status()
    wait_until(fn -> RuntimeService.status().attempts == [] end, 10_000)

    assert {:ok, 10, 0, _window_ms} =
             Arca.RateWindows.estimate(Sanctum.Context.actor(ctx), @stub_ref, 10, 60_000)
  end

  # ---------------------------------------------------------------------------
  # Work
  # ---------------------------------------------------------------------------

  # The stub's `chat` (`model:chat/chat@1.0.0`), asked one line.
  defp chat do
    %{
      "function" => "model:chat/chat@1.0.0#chat",
      "args" => %{
        "request" => %{
          "model" => "step-stub",
          "messages" => [%{"role" => "user", "content" => [%{"text" => "hello"}]}]
        }
      }
    }
  end

  # One invocation of the stub, as an external caller makes it.
  defp invoke(ctx, id),
    do: Opus.run_root(ctx, @stub, chat(), execution_id: id)

  defp route!(@local), do: route!(:runtime, @stub)
  defp route!(@other), do: route!(:scripted, @stub)

  defp attempt(ctx, id), do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

  defp fresh_limits!(ctx) do
    for bucket <- [@stub_ref, "oauth:" <> @stub_ref],
        do: :ok = Arca.RateWindows.clear(Sanctum.Context.actor(ctx), bucket)

    Prima.Test.Slots.clear_unreaped(@slots, Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id))
  end
end
