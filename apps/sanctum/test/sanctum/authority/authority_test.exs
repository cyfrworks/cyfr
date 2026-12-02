# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.AuthorityTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Blob

  @caller "r:local.daily-report"
  @callee "r:supabase.com.database"

  defp limits_map(overrides \\ %{}) do
    Map.merge(
      %{
        "timeout" => "15m",
        "max_memory_bytes" => 67_108_864,
        "max_request_size" => 1_048_576,
        "max_response_size" => 5_242_880,
        "rate_limit" => %{"requests" => 100, "window" => "1m"},
        "max_concurrent_tasks" => 30
      },
      overrides
    )
  end

  defp blob do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @caller => %{
            "limits" => limits_map(),
            "edges" => %{
              "@ingress" => %{},
              "#{@callee}|source" => %{
                "vault" =>
                  Prima.Test.AuthorityFixtures.bound_vault(
                    @caller,
                    "#{@callee}|source",
                    "vault-1",
                    "sha256:aaa",
                    projection: %{"fields" => %{"url" => "url"}, "scopes" => []}
                  ),
                "egress" => %{"domains" => ["prod.supabase.co"]}
              }
            }
          },
          @callee => %{"limits" => limits_map(%{"timeout" => "30s"}), "edges" => %{}}
        }
      })

    blob
  end

  defp profile do
    %{
      profile_id: "prof-1",
      consent_id: "consent-1",
      source_ref: @caller,
      kind: :owner,
      invoke_mode: :open_inert,
      activation: %{@caller => "sha256:f", @callee => "sha256:c"}
    }
  end

  # ============================================================================
  # root/3
  # ============================================================================

  describe "root/3" do
    test "clamps the blob by construction and sizes the budget from the clamped root node" do
      ceiling = %{timeout: "1m", max_concurrent_tasks: 5}
      {:ok, auth} = Authority.root(profile(), blob(), ceiling: ceiling)

      limits = Authority.limits(auth)
      assert limits.timeout == "1m"
      assert limits.max_concurrent_tasks == 5
      assert Sanctum.TestContext.invoke_budget(auth) == %{in_flight: 0, cap: 5}
    end
  end

  # ============================================================================
  # Child construction
  # ============================================================================

  describe "child construction" do
    setup do
      {:ok, auth} =
        Authority.root(profile(), blob(), ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

      {:ok, edge} = Blob.lookup_edge(auth.policy, @caller, @callee, "source")
      %{auth: auth, edge: edge}
    end

    test "bound_child carries exactly the selected edge", %{auth: auth, edge: edge} do
      child = Authority.bound_child(auth, @callee, edge)

      assert child.cursor == {:bound, @callee}
      assert child.resources == edge
      assert child.resources.vault.entry_id == "vault-1"
      assert child.chain == [@caller, @callee]
      assert child.depth == 1
      # Identity, blob and activation ride along unchanged.
      assert child.profile_id == auth.profile_id
      assert child.policy == auth.policy
      assert child.activation == auth.activation
      # The child runs under the CALLEE's own limits.
      assert Authority.limits(child).timeout == "30s"
      # Root-keyed budget: same atomics ref, not a copy.
      assert child.budget == auth.budget

      assert Sanctum.Authority.guarded_acquire_invoke(
               Arca.Test.SuiteBoot.instance(),
               child,
               "chg_child"
             ) == :ok

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1
    end
  end

  # ============================================================================
  # Budget
  # ============================================================================

  describe "budget" do
    test "budget exhausts at the root cap and release re-admits" do
      ceiling = %{max_concurrent_tasks: 2}
      {:ok, auth} = Authority.root(profile(), blob(), ceiling: ceiling)

      assert Sanctum.Authority.guarded_acquire_invoke(
               Arca.Test.SuiteBoot.instance(),
               auth,
               "chg_1"
             ) == :ok

      assert Sanctum.Authority.guarded_acquire_invoke(
               Arca.Test.SuiteBoot.instance(),
               auth,
               "chg_2"
             ) == :ok

      assert Sanctum.Authority.guarded_acquire_invoke(
               Arca.Test.SuiteBoot.instance(),
               auth,
               "chg_3"
             ) ==
               {:error, :invoke_budget_exhausted}

      assert Sanctum.TestContext.invoke_budget(auth) == %{in_flight: 2, cap: 2}

      assert Sanctum.Authority.release_invoke(
               Arca.Test.SuiteBoot.instance(),
               auth.budget.id,
               "chg_1"
             ) == :ok

      assert Sanctum.Authority.guarded_acquire_invoke(
               Arca.Test.SuiteBoot.instance(),
               auth,
               "chg_3"
             ) == :ok
    end
  end
end
