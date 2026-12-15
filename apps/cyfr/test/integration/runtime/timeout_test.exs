# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.TimeoutTest do
  use ExUnit.Case, async: false

  alias Opus.{Dispatch, Provider}
  alias Prima.Authority
  alias Prima.Authority.Blob

  @test_ref "r:local.test-math:0.1.0"
  @spin_node "r:local.spin"
  @spin_ref "r:local.spin:0.1.0"
  # A reagent of the `hostile` world whose `compute` never returns: only the
  # run's own timeout ends it.
  @spin_wasm Path.expand("../../../../../tests/wasm/spin.wasm", __DIR__)
  @hostile_wit Path.expand("../../../../../tests/wasm/hostile/wit", __DIR__)

  setup tags do
    # Use a test-specific base path to avoid state leaking between tests
    test_path = Path.join(System.tmp_dir!(), "runtime_timeout_test_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # Checkout the Ecto sandbox to isolate SQLite data between tests
    Cyfr.Test.Sandbox.setup!(tags)

    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
    Arca.Test.Actor.athanor!(ctx.athanor_id)

    # Plant the test reagents in a private seed.
    Cyfr.Test.SeedBundle.isolate!()

    {:ok, _test_math} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "test-math", "0.1.0",
        manifest: manifest("test-math", "A reagent that answers that it ran"),
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    {:ok, _spin} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "spin", "0.1.0",
        manifest: manifest("spin", "A reagent that never returns"),
        wasm: File.read!(@spin_wasm),
        unit_files: Cyfr.Test.NestedExecution.wit_unit_files(@hostile_wit)
      )

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx, test_path: test_path, ref: @test_ref}
  end

  defp manifest(name, description) do
    %{
      "name" => name,
      "version" => "0.1.0",
      "publisher" => "local",
      "description" => description
    }
  end

  # The spin reagent under an authority whose node limit is `timeout`, built as
  # resource_limits_test.exs builds its own.
  defp spin_authority(timeout) do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @spin_node => %{
            "limits" => %{
              "timeout" => timeout,
              "max_memory_bytes" => 64 * 1024 * 1024,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 100, "window" => "1m"},
              "max_concurrent_tasks" => 5
            },
            "edges" => %{"@ingress" => %{}}
          }
        }
      })

    {:ok, auth} =
      Authority.root(
        %{source_ref: @spin_node, activation: %{@spin_node => "sha256:act-spin"}},
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  describe "timeout enforcement" do
    test "a run past its declared timeout is ended at it and recorded as failed", %{ctx: ctx} do
      auth = spin_authority("1s")
      assert Authority.limits(auth).timeout == "1s"

      {micros, result} =
        :timer.tc(fn ->
          Dispatch.run(ctx, @spin_ref, %{"function" => "compute", "args" => %{"input" => "x"}},
            authority: auth
          )
        end)

      assert {:error, _reason} = result
      # The 1 s limit ends the run; the bound leaves room for a loaded host.
      assert micros < 5_000_000

      {:ok, records} = Opus.Record.list(ctx)

      assert [%{status: :failed, error: error}] =
               Enum.filter(records, &(&1.reference == @spin_ref))

      assert error =~ "timeout"
    end
  end

  describe "runs still computing at their time" do
    test "nine put their athanor in the penalty box, so its next run is refused", %{ctx: ctx} do
      call = %{"function" => "compute", "args" => %{"input" => "x"}}
      spin = fn -> Dispatch.run(ctx, @spin_ref, call, authority: spin_authority("1s")) end

      # Three at a time: nine at once is more than the machine's share. The
      # eighth note closes the box to a run not yet admitted, so the last
      # three start together.
      ended =
        Enum.flat_map(1..3, fn _round ->
          1..3 |> Enum.map(fn _n -> Task.async(spin) end) |> Task.await_many(60_000)
        end)

      assert Enum.all?(ended, &match?({:error, {:uncertain, "Execution timeout" <> _}}, &1))

      assert Prima.Slots.status(Opus.Slots).unreaped[
               Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
             ] == 9

      assert {:error, refused} = spin.()
      assert refused =~ "recently timed-out executions"
    end
  end

  describe "timeout edge cases" do
    test "multiple executions create independent records", %{ctx: ctx, ref: ref} do
      # Run multiple executions — each creates a record
      for _i <- 1..3 do
        _result =
          Provider.handle("execution", ctx, %{
            "action" => "run",
            "reference" => ref,
            "function" => "api#run",
            "args" => %{}
          })
      end

      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 3
    end
  end
end
