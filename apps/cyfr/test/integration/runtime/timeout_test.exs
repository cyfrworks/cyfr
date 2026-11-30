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
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    # Every execution roots under a profile's consent: bootstrap mints one
    # through the production DB source, and the loader reads it back.

    # Checkout the Ecto sandbox to isolate SQLite data between tests
    Cyfr.Test.Sandbox.setup!(tags)

    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
    Arca.Test.Actor.athanor!(ctx.athanor_id)

    # Plant the test reagents in a private seed so bootstrap can mint them.
    Cyfr.Test.SeedBundle.isolate!()

    {:ok, _test_math} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "test-math", "0.1.0",
        manifest: manifest("test-math", "A reagent that answers that it ran"),
        wasm: Cyfr.Test.Guests.wasm(:reagent),
        files: wit_files(Cyfr.Test.Guests.unit_files(:reagent))
      )

    {:ok, _spin} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "spin", "0.1.0",
        manifest: manifest("spin", "A reagent that never returns"),
        wasm: File.read!(@spin_wasm),
        files: wit_files(Cyfr.Test.NestedExecution.wit_unit_files(@hostile_wit))
      )

    {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(Opus.Slots, ctx.athanor_id)
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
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

  # A WIT folder's unit files as the seed lays them: each path under `wit/`
  # joined.
  defp wit_files(unit_files),
    do: for({segments, bytes} <- unit_files, do: {Enum.join(segments, "/"), bytes})

  # The spin reagent under a consent whose node limit is `timeout`, built as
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
              "max_concurrent_tasks" => 5,
              "batch_timeout" => "1m"
            },
            "edges" => %{"@ingress" => %{}}
          }
        }
      })

    profile = %{
      profile_id: "prof-spin",
      consent_id: "consent-spin",
      source_ref: @spin_node,
      kind: :owner,
      invoke_mode: :open_inert,
      activation: %{@spin_node => "sha256:act-spin"}
    }

    {:ok, auth} =
      Authority.root(profile, blob, ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

    auth
  end

  describe "timeout enforcement" do
    test "a run past its consented timeout is ended at it and recorded as failed", %{ctx: ctx} do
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
