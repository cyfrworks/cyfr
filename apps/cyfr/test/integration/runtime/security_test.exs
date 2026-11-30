# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.SecurityTest do
  use ExUnit.Case, async: false

  alias Opus.Provider
  alias Sanctum.Context

  @test_ref "r:local.test-math:0.1.0"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    # Use a test-specific base path to avoid state leaking between tests
    test_path = Path.join(System.tmp_dir!(), "runtime_security_test_#{:rand.uniform(100_000)}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    # Every execution roots under a profile's consent: bootstrap mints one
    # through the production DB source, and the loader reads it back.

    # Checkout the Ecto sandbox to isolate SQLite data between tests
    Cyfr.Test.Sandbox.setup!(tags)

    rand_id = :rand.uniform(100_000)

    ctx =
      Context.build(
        user_id: "sec_test_user_#{rand_id}",
        # Unique athanor per test: executions are athanor-scoped (shared within
        # a tenant), so isolation between tests — and the cross-tenant checks
        # below — are by athanor, not user.
        athanor_id: "ath_sec_test_#{rand_id}",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true
      )
      |> Sanctum.TestContext.via(:api)

    # A run is admitted only in an athanor that stands: the test's own has a row.
    Arca.Test.Actor.athanor!(ctx.athanor_id)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    # Plant the test WASM in a private seed so bootstrap can mint it.
    Cyfr.Test.SeedBundle.isolate!()

    {:ok, _entry} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "test-math", "0.1.0",
        manifest: %{
          "name" => "test-math",
          "version" => "0.1.0",
          "publisher" => "local",
          "description" => "Test math reagent"
        },
        wasm: Cyfr.Test.Guests.wasm(:reagent),
        files: guest_wit()
      )

    {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    {:ok, ctx: ctx, test_path: test_path, ref: @test_ref}
  end

  # ============================================================================
  # Tenant Isolation
  # ============================================================================

  describe "tenant isolation" do
    test "execution access is tenant-scoped", %{ctx: ctx, ref: ref} do
      # Execute as user, which writes a record
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"]
        })

      # List user's executions to find the record
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      # Same user can see the execution
      {:ok, logs_result} =
        Provider.handle("execution", ctx, %{
          "action" => "logs",
          "execution_id" => execution_id
        })

      assert logs_result.execution_id == execution_id

      # A different tenant cannot see the execution (tenant boundary enforced)
      other_ctx =
        Context.build(
          user_id: "other-user-#{:rand.uniform(10000)}",
          athanor_id: "ath_other_#{:rand.uniform(10000)}",
          permissions: [:execute, :storage_read],
          scope: :athanor,
          auth_method: :api_key,
          namespace: "testns",
          authenticated: true
        )

      {:error, msg} =
        Provider.handle("execution", other_ctx, %{
          "action" => "logs",
          "execution_id" => execution_id
        })

      assert {:not_found, "Execution", _} = msg
    end

    test "execution listing is tenant-scoped", %{ctx: ctx, ref: ref} do
      # Execute as user — record is created even on failure
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"]
        })

      # User can see their execution
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1

      # A different tenant sees none of this athanor's executions.
      other_ctx =
        Context.build(
          user_id: "other-user-#{:rand.uniform(10000)}",
          athanor_id: "ath_other_#{:rand.uniform(10000)}",
          permissions: [:execute, :storage_read],
          scope: :athanor,
          auth_method: :api_key,
          namespace: "testns",
          authenticated: true
        )

      {:ok, other_list_result} = Provider.handle("execution", other_ctx, %{"action" => "list"})
      assert other_list_result.count == 0
    end

    test "execution cancellation is tenant-scoped", %{ctx: ctx} do
      # Create a running execution record directly (no WASM needed)
      record = Opus.Record.new(ctx, "r:local.test:0.1.0", @call, function: @call["function"])
      :ok = Opus.Record.write_started(ctx, record)

      # A different tenant cannot cancel (tenant boundary enforced)
      other_ctx =
        Context.build(
          user_id: "other-user-#{:rand.uniform(10000)}",
          athanor_id: "ath_other_#{:rand.uniform(10000)}",
          permissions: [:execute, :storage_read],
          scope: :athanor,
          auth_method: :api_key,
          namespace: "testns",
          authenticated: true
        )

      {:error, msg} =
        Provider.handle("execution", other_ctx, %{
          "action" => "cancel",
          "execution_id" => record.id
        })

      assert {:not_found, "Execution", _} = msg
    end
  end

  # ============================================================================
  # Reagent Digest
  # ============================================================================

  describe "reagent digest security" do
    test "execution record includes component_digest", %{ctx: ctx, ref: ref} do
      # The digest is computed and stored before the reagent runs.
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"]
        })

      # Retrieve the execution record to verify digest was captured
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      execution_id = hd(list_result.executions).execution_id

      {:ok, logs_result} =
        Provider.handle("execution", ctx, %{
          "action" => "logs",
          "execution_id" => execution_id
        })

      assert logs_result.component_digest != nil
      assert String.starts_with?(logs_result.component_digest, "sha256:")
      # SHA256 produces 64 hex characters
      # "sha256:" + 64 hex
      assert String.length(logs_result.component_digest) == 7 + 64
    end

    test "same reagent produces same digest", %{ctx: ctx, ref: ref} do
      # Execute twice — both records should have the same digest
      _result1 =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"]
        })

      _result2 =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"]
        })

      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert length(list_result.executions) >= 2

      digests =
        Enum.map(list_result.executions, fn exec ->
          {:ok, logs} =
            Provider.handle("execution", ctx, %{
              "action" => "logs",
              "execution_id" => exec.execution_id
            })

          logs.component_digest
        end)

      assert length(Enum.uniq(digests)) == 1
    end
  end

  # ============================================================================
  # Size Limits
  # ============================================================================

  describe "request/response size limits" do
    test "input size validation accepts normal input", %{ctx: ctx, ref: ref} do
      assert {:ok, %{status: "completed", result: %{"ran" => true}}} =
               Provider.handle("execution", ctx, %{
                 "action" => "run",
                 "reference" => ref,
                 "function" => @call["function"],
                 "args" => @call["args"]
               })
    end

    test "input size validation rejects oversized input", %{ctx: ctx, ref: ref} do
      # A call document past the 1 MiB default: its bytes are measured
      # before anything runs, whatever the function's parameters.
      large_data = String.duplicate("x", 2_000_000)

      {:error, msg} =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => %{"data" => large_data}
        })

      assert msg =~ "Input size"
      assert msg =~ "exceeds maximum"
    end

    test "default input limit is 1MB" do
      # Verify the default limit constant
      limits = Prima.Limits.defaults(:reagent)
      assert limits.max_request_size == 1_048_576
    end

    test "default output limit is 5MB" do
      # Verify the default limit constant
      limits = Prima.Limits.defaults(:reagent)
      assert limits.max_response_size == 5_242_880
    end
  end

  # ============================================================================
  # Signature Verification
  # ============================================================================

  describe "signature verification" do
    test "verify block schema is present in tool definition" do
      tools = Provider.tools()
      tool = Enum.find(tools, &(&1.name == "execution"))

      # The discovery schema is one flat object, so `verify` is a top-level
      # property that names the actions declaring it.
      verify = tool.input_schema["properties"]["verify"]
      assert verify["type"] == "object"
      assert verify["description"] =~ "Actions: run"
      assert verify["properties"]["identity"] != nil
      assert verify["properties"]["issuer"] != nil
    end

    test "verify block is optional (no signature error without it)", %{ctx: ctx, ref: ref} do
      # No verify block — should not fail due to signature verification
      result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"]
        })

      case result do
        {:ok, r} -> assert r.status == "completed"
        {:error, msg} -> refute msg =~ "Signature verification"
      end
    end

    test "registered reagents skip signature verification", %{ctx: ctx, ref: ref} do
      # Even with a verify block, a registered reagent does not fail on signature verification
      result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => @call["function"],
          "args" => @call["args"],
          "verify" => %{
            "identity" => "test@example.com",
            "issuer" => "https://example.com"
          }
        })

      case result do
        {:ok, r} -> assert r.status == "completed"
        {:error, msg} -> refute msg =~ "Signature verification"
      end
    end

    test "an unregistered reagent is not found, never a signature error", %{ctx: ctx} do
      # A reagent that was never published reads as itself, before any
      # signature is looked at.
      ref = "r:local.nonexistent:0.1.0"

      assert {:error, msg} =
               Provider.handle("execution", ctx, %{
                 "action" => "run",
                 "reference" => ref,
                 "function" => @call["function"],
                 "args" => @call["args"]
               })

      assert msg == {:not_found, {:component, ref}}
      refute Sanctum.Refusals.render(msg) =~ "Signature verification"
    end
  end

  # The reagent guest's WIT folder as a unit's files: registration reads it
  # beside the component.
  defp guest_wit do
    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
        do: {Enum.join(segments, "/"), bytes}
  end
end
