# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.ChildNeverLoadsProfileTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  # A child receives the caller's selected edge, even when the callee runs
  # as a root of its own with broader grants. Transition must not load the
  # callee's own root.

  @caller "r:local.daily-report"
  @callee "r:supabase.com.database"

  test "a callee with its own (broader) root still receives only the caller's edge" do
    # The supabase callee also runs as a root of its own in this
    # deployment, with far broader authority. It must be invisible in-chain.
    callee_own_spec = %{source_ref: @callee, activation: %{@callee => "sha256:act-callee"}}

    # It is loadable as a ROOT (external ingress)…
    {:ok, direct_blob} =
      Prima.Authority.Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @callee => %{
            "limits" => Fixtures.limits_map(),
            "edges" => %{
              "@ingress" => %{"tools" => ["storage.read", "storage.write", "entry.search"]}
            }
          }
        }
      })

    {:ok, direct} = Authority.root(callee_own_spec, direct_blob, ceiling: Fixtures.ceiling())
    assert "entry.search" in direct.resources.tools

    # …but in-chain, the child transition uses the CALLER's edge only.
    caller = Fixtures.root!()

    {:child, child} =
      Transition.step(
        caller,
        :call,
        Fixtures.invoke(@callee, need: "source", declared_needs: Fixtures.caller_needs())
      )

    {:ok, edge} = Prima.Authority.Blob.lookup_edge(caller.policy, @caller, @callee, "source")
    assert child.resources == edge
    refute "entry.search" in child.resources.tools

    assert {:deny, :tool_not_granted} =
             Transition.step(child, :call, {:tool, %{tool: "entry", action: "search"}})
  end

  test "step/3 has no way to be handed another root's authority" do
    # Structural half of the gate: the relation's entire input surface is
    # (authority, guest_fn, target) — pinned here so a future "convenience"
    # parameter shows up as a red test.
    assert {:module, Transition} = Code.ensure_loaded(Transition)
    assert function_exported?(Transition, :step, 3)
    refute function_exported?(Transition, :step, 4)
  end
end
