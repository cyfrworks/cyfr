# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.RunTest do
  @moduledoc """
  A root run through `Opus` on the runtime's worker service, and the
  records it leaves: a run that fails is recorded failed, an unconsented or
  empty reference runs nothing, and a finished run cannot be cancelled.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.Test.ConsentFixtures

  @test_ref "r:local.test-math:0.1.0"
  @test_node "r:local.test-math"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    test_path = Path.join(System.tmp_dir!(), "run_test_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # Checkout the Ecto sandbox to isolate SQLite data between tests
    Cyfr.Test.Sandbox.setup!(tags)

    rand_id = :rand.uniform(100_000)

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "run_test_user_#{rand_id}",
        athanor_id: "ath_test",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true
      )
      |> Sanctum.TestContext.via(:prism)

    Sanctum.TestContext.ready!(ctx.athanor_id)

    # Register the test reagent in Compendium so string references resolve
    {:ok, entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "test-math", version: "0.1.0", description: "Test math reagent"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    # Every execution roots under a consent: seed the in-memory source
    # with an owner profile whose blob is the policy for the test node.
    profile = %{
      id: "prof-runtime-test",
      kind: :owner,
      source_ref: @test_node,
      label: "default",
      status: :active
    }

    :ok =
      ConsentFixtures.seed_head!(ctx, profile, %{
        id: "consent-runtime-test",
        revision: 1,
        scope: :versionless,
        pinned_version: "",
        invoke_mode: :open_inert,
        shape_digest: "sha256:shape-runtime-test",
        commit_digest: "sha256:commit-runtime-test",
        resolved_policy:
          Jason.encode!(%{
            "canonical" => "jcs-1",
            "nodes" => %{
              @test_node => %{
                "limits" => %{
                  "timeout" => "1m",
                  "max_memory_bytes" => 67_108_864,
                  "max_request_size" => 1_048_576,
                  "max_response_size" => 5_242_880,
                  "rate_limit" => %{"requests" => 100, "window" => "1m"},
                  "max_concurrent_tasks" => 5
                },
                "edges" => %{"@ingress" => %{}}
              }
            }
          }),
        activation: %{@test_node => entry.release_digest},
        vault_refs: []
      })

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    {:ok, ctx: ctx, ref: @test_ref}
  end

  defp run_consented(ctx, call) do
    Opus.run_root(ctx, @test_ref, call, [])
  end

  defp trap, do: %{"function" => "api#run", "args" => %{"trap" => true}}

  describe "run_root/5" do
    test "a run that fails as it runs answers its error and is recorded failed", %{ctx: ctx} do
      # The guest traps on this call.
      {:error, error_msg} = run_consented(ctx, trap())

      assert error_msg =~ "Reagent call failed"

      # Failed execution record is still written
      {:ok, records} = Opus.Record.list(ctx)
      assert records != []
      failed = Enum.find(records, &(&1.status == :failed))
      assert failed != nil
    end

    test "refuses a reagent the registry does not hold as not found", %{ctx: ctx} do
      assert {:error, {:not_found, {:entry, "r:local.nonexistent:0.1.0"}}} =
               Opus.run_root(ctx, "r:local.nonexistent:0.1.0", @call, [])
    end

    test "returns error for empty reference", %{ctx: ctx} do
      assert {:error, {:invalid_reference, _reason}} =
               Opus.run_root(ctx, "", @call, [])
    end
  end

  describe "list/2" do
    test "lists execution records", %{ctx: ctx} do
      {:ok, records} = Opus.Record.list(ctx)
      assert is_list(records)
    end

    test "returns empty list initially", %{ctx: ctx} do
      {:ok, records} = Opus.Record.list(ctx)
      assert records == []
    end
  end

  describe "get/2" do
    test "returns :not_found for non-existent execution", %{ctx: ctx} do
      assert {:error, :not_found} = Opus.get(ctx, "exec_nonexistent")
    end

    test "retrieves execution after run", %{ctx: ctx} do
      {:ok, %{metadata: %{execution_id: id}}} = run_consented(ctx, @call)

      {:ok, fetched} = Opus.get(ctx, id)
      assert fetched.id == id
      assert fetched.status == :completed
      assert fetched.output == %{"ran" => true}
    end
  end

  describe "cancel/2" do
    test "returns :not_found for non-existent execution", %{ctx: ctx} do
      assert {:error, :not_found} = Opus.cancel(ctx, "exec_nonexistent")
    end

    test "returns :not_cancellable for failed execution", %{ctx: ctx} do
      # The guest traps on this call.
      {:error, _} = run_consented(ctx, trap())

      # Find the failed record via list
      {:ok, records} = Opus.Record.list(ctx)
      record = hd(records)
      assert {:error, :not_cancellable} = Opus.cancel(ctx, record.id)
    end
  end
end
