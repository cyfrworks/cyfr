# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.TransitionToolTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  @callee "r:supabase.com.database"

  defp tool(name, action), do: {:tool, %{tool: name, action: action}}

  defp bound_child! do
    {:child, child} =
      Transition.step(
        Fixtures.root!(),
        :call,
        Fixtures.invoke(@callee, need: "source", declared_needs: Fixtures.caller_needs())
      )

    child
  end

  # ============================================================================
  # Registered tools — the current node's own edge resources only
  # ============================================================================

  describe "tool plane" do
    test "an expanded tool.action in the current edge is allowed, with the authorizing resource" do
      auth = Fixtures.root!()

      assert {:allow_tool, {:tools, "storage.read"}} =
               Transition.step(auth, :call, tool("storage", "read"))
    end

    test "anything not in the current edge is denied" do
      auth = Fixtures.root!()

      assert {:deny, :tool_not_granted} = Transition.step(auth, :call, tool("storage", "write"))

      assert {:deny, :tool_not_granted} =
               Transition.step(auth, :call, tool("entry", "search"))

      # Exact membership — no prefix or glob semantics on tool actions.
      assert {:deny, :tool_not_granted} = Transition.step(auth, :call, tool("storage", "rea"))
    end

    test "a child consumes its own edge's tools, not the root's" do
      child = bound_child!()

      # The source edge grants storage.write; the root ingress does not.
      assert {:allow_tool, {:tools, "storage.write"}} =
               Transition.step(child, :call, tool("storage", "write"))
    end

    test "unbound executions have no control plane" do
      zero = Authority.zero()

      assert {:deny, :unbound_control_plane} =
               Transition.step(zero, :call, tool("storage", "read"))
    end
  end

  # ============================================================================
  # Grant predicates — the membership halves, shared with discovery
  # ============================================================================

  describe "tool_granted?/3" do
    test "agree with the step verdicts on the same edge" do
      auth = Fixtures.root!()

      assert Transition.tool_granted?(auth, "storage", "read")
      refute Transition.tool_granted?(auth, "storage", "write")
      refute Transition.tool_granted?(auth, "entry", "search")
      # Exact membership — no prefix semantics.
      refute Transition.tool_granted?(auth, "storage", "rea")
    end

    test ":none resources grant nothing" do
      auth = %{Fixtures.root!() | resources: :none}

      refute Transition.tool_granted?(auth, "storage", "read")
    end
  end
end
