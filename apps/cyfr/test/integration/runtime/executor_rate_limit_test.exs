# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ExecutorRateLimitTest do
  use ExUnit.Case, async: false

  alias Sanctum.Context

  @test_ref "r:local.test-math:0.1.0"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    # Use a test-specific base path to avoid state leaking between tests
    test_path = Path.join(System.tmp_dir!(), "runtime_rate_limit_test_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # Create test context
    ctx = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
      via: :screen,
      user_id: "test_user_#{:rand.uniform(100_000)}",
      athanor_id: Sanctum.TestContext.athanor_id(),
      scope: :athanor,
      permissions: MapSet.new([:read, :write, :execute]),
      origin: :programmatic
    }

    # Register the test WASM in Compendium using admin context
    admin_ctx = Sanctum.TestContext.local()

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        admin_ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "test-math", version: "0.1.0", description: "Test math reagent"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    {:ok, ctx: ctx, ref: @test_ref}
  end

  describe "rate limit enforcement" do
    @tag :requires_wasm
    test "allows execution when under rate limit", %{ctx: ctx, ref: ref} do
      # The first execution is not rate-limited: it runs and completes.
      assert {:ok, %{status: :completed}} =
               Opus.Dispatch.run(ctx, ref, @call, authority: Prima.Authority.zero())
    end

    test "passing the policy gate records one policy_consultation row", %{ctx: ctx, ref: ref} do
      _result = Opus.Dispatch.run(ctx, ref, @call, authority: Prima.Authority.zero())

      rows =
        ctx.instance
        |> Prima.Actor.in_athanor(ctx.athanor_id)
        |> Arca.PolicyLog.list(event_type: "policy_consultation", limit: 50)
        |> then(fn {:ok, rows} -> rows end)
        |> Enum.filter(&(&1.entry_ref == ref))

      assert [row] = rows
      assert row.decision == "allowed"
      assert is_binary(row.execution_id) and row.execution_id != ""
    end

    test "blocks execution when rate limit exceeded", %{ctx: ctx} do
      # Create a mock that simulates rate limiting
      # Since we can't easily test with real WASM, we test the rate limiter directly
      entry_ref = "test-rate-limited-reagent"

      # Set up a very restrictive rate limit (1 request per minute)
      limit_source = %{rate_limit: %{requests: 1, window: "1m"}}

      # First request should succeed
      assert {:ok, _} =
               Opus.Rates.check(Context.actor(ctx), entry_ref, limit_source)

      # Second request should be rate limited
      assert {:error, :rate_limited, retry_after} =
               Opus.Rates.check(Context.actor(ctx), entry_ref, limit_source)

      assert retry_after > 0

      # Clean up
      :ok = Arca.RateWindows.clear(Context.actor(ctx), entry_ref)
    end

    test "rate limiter tracks per athanor and reagent", %{ctx: ctx} do
      entry_ref_a = "reagent-a-#{:rand.uniform(100_000)}"
      entry_ref_b = "reagent-b-#{:rand.uniform(100_000)}"

      limit_source = %{rate_limit: %{requests: 1, window: "1m"}}

      # Request to reagent A
      assert {:ok, _} =
               Opus.Rates.check(Context.actor(ctx), entry_ref_a, limit_source)

      # Request to reagent B should still work (different reagent)
      assert {:ok, _} =
               Opus.Rates.check(Context.actor(ctx), entry_ref_b, limit_source)

      # Second request to reagent A should be rate limited
      assert {:error, :rate_limited, _} =
               Opus.Rates.check(Context.actor(ctx), entry_ref_a, limit_source)

      # Clean up
      :ok = Arca.RateWindows.clear(Context.actor(ctx), entry_ref_a)
      :ok = Arca.RateWindows.clear(Context.actor(ctx), entry_ref_b)
    end

    test "unlimited requests when no rate limit configured", %{ctx: ctx} do
      entry_ref = "no-limit-reagent-#{:rand.uniform(100_000)}"

      limit_source = %{rate_limit: nil}

      # Should return :unlimited for all requests
      for _ <- 1..10 do
        assert {:ok, :unlimited} =
                 Opus.Rates.check(Context.actor(ctx), entry_ref, limit_source)
      end
    end
  end
end
