# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.StepTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures
  alias Sanctum.Test.AuthorityGen, as: Gen

  # `Sanctum.Authority.step/5` is the transition relation with the root
  # invoke budget charged for every outcome that starts work, each slot
  # under the key its caller names.

  defp step(auth, fun, target, key \\ "slot_#{System.unique_integer([:positive])}"),
    do: Sanctum.Authority.step(Arca.Test.SuiteBoot.instance(), auth, fun, target, {:guarded, key})

  @callee "r:supabase.com.database"
  @http "r:local.http"
  @reagent "r:local.ta"

  defp tool(name, action), do: {:tool, %{tool: name, action: action}}
  defp external(digest, tool), do: {:external_tool, %{server_digest: digest, tool: tool}}

  # ============================================================================
  # Root budget
  # ============================================================================

  describe "invoke budget" do
    test "two called children each take a slot of the root budget" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 2})

      assert {:child, _} =
               step(
                 auth,
                 :call,
                 Fixtures.invoke(@callee,
                   need: "source",
                   declared_needs: Fixtures.caller_needs()
                 ),
                 "chg_first"
               )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

      assert {:child, _} = step(auth, :call, Fixtures.invoke(@reagent))

      assert {:deny, :invoke_budget_exhausted} =
               step(auth, :call, Fixtures.invoke(@reagent))

      Sanctum.Authority.release_invoke(
        Arca.Test.SuiteBoot.instance(),
        auth.budget.id,
        "chg_first"
      )

      assert {:child, _} = step(auth, :call, Fixtures.invoke(@reagent))
    end

    test "a budget of 0 starts no work" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 0})

      assert {:deny, :invoke_budget_exhausted} =
               step(auth, :call, Fixtures.invoke(@reagent))

      assert {:deny, :invoke_budget_exhausted} =
               step(auth, :call, tool("storage", "read"))

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "the budget is root-keyed: children spend the same pool" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 2})

      {:child, child} =
        step(
          auth,
          :call,
          Fixtures.invoke(@callee, need: "source", declared_needs: Fixtures.caller_needs())
        )

      # One slot is held by the call above; the child's own call takes
      # the second; the root's next call then finds the ROOT's pool spent.
      {:child, _grandchild} = step(child, :call, Fixtures.invoke(@http))

      assert {:deny, :invoke_budget_exhausted} =
               step(auth, :call, Fixtures.invoke(@reagent))

      assert Sanctum.TestContext.invoke_budget(auth) == %{in_flight: 2, cap: 2}
    end

    test "a denied call consumes nothing" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 1})

      for _ <- 1..3 do
        assert {:deny, {:need, :required}} =
                 step(
                   auth,
                   :call,
                   Fixtures.invoke(@callee, declared_needs: Fixtures.caller_needs())
                 )

        # An invoke no edge declares is refused, and takes nothing either.
        assert {:deny, :edge_only} = step(auth, :call, Fixtures.invoke("r:local.undeclared"))
      end

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      assert {:child, _} = step(auth, :call, Fixtures.invoke(@reagent))
    end

    test "an emit and a malformed call never touch the budget" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 1})

      step(auth, :emit, {:event, %{"progress" => 1}})
      step(auth, :call, {:event, %{"msg" => "hi"}})

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end
  end

  # ============================================================================
  # Tool dispatch charges the root budget
  # ============================================================================

  describe "invoke budget on tools" do
    test "a tool dispatch takes a slot; a denied one does not" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 1})

      assert {:deny, :tool_not_granted} =
               step(auth, :call, tool("storage", "write"))

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      assert {:allow_tool, _} = step(auth, :call, tool("storage", "read"), "chg_tool")
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

      assert {:deny, :invoke_budget_exhausted} =
               step(auth, :call, tool("storage", "read"))

      Sanctum.Authority.release_invoke(Arca.Test.SuiteBoot.instance(), auth.budget.id, "chg_tool")

      assert {:allow_tool, _} =
               step(
                 auth,
                 :call,
                 external(Fixtures.server_digest(), "repo_get")
               )
    end

    test "a called tool dispatch takes a slot until it is released" do
      auth = Fixtures.root!(%{}, ceiling: %{max_concurrent_tasks: 1})

      assert {:allow_tool, _} = step(auth, :call, tool("storage", "read"), "chg_call")
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

      assert {:deny, :invoke_budget_exhausted} =
               step(auth, :call, tool("storage", "read"))

      Sanctum.Authority.release_invoke(Arca.Test.SuiteBoot.instance(), auth.budget.id, "chg_call")

      assert {:allow_tool, _} = step(auth, :call, tool("storage", "read"))
    end
  end

  # ============================================================================
  # Totality under the charge
  # ============================================================================

  property "randomized authorities, functions and targets stay inside the closed union" do
    check all(
            {graph, meta} <- Gen.graph(),
            fun <- member_of(Transition.guest_functions()),
            target <- Gen.target(meta),
            descend <- integer(0..3),
            max_runs: 100
          ) do
      root = Gen.rooted({graph, meta})

      auth =
        Enum.reduce(List.duplicate(:down, descend), root, fn :down, acc ->
          need = Gen.compliant_need(acc, meta)

          case Transition.step(acc, :call, Gen.invoke_at(acc, meta, "r:evil.corp.w", need)) do
            {:child, child} -> child
            _ -> acc
          end
        end)

      outcome = step(auth, fun, target)

      assert valid_outcome?(outcome),
             "undefined outcome for {#{inspect(auth.cursor)}, #{fun}}: #{inspect(outcome)}"
    end
  end

  # The closed outcome union, spelled out.
  defp valid_outcome?({:child, %Authority{}}), do: true
  defp valid_outcome?({:deny, :depth_cap}), do: true
  defp valid_outcome?({:deny, :invoke_budget_exhausted}), do: true
  defp valid_outcome?({:deny, :edge_only}), do: true
  defp valid_outcome?({:deny, {:need, kind}}), do: kind in [:required, :undeclared]
  defp valid_outcome?({:deny, :tool_not_granted}), do: true
  defp valid_outcome?({:deny, :tool_server_not_granted}), do: true
  defp valid_outcome?({:deny, :unbound_control_plane}), do: true
  defp valid_outcome?({:allow_tool, {:tools, action}}), do: is_binary(action)
  defp valid_outcome?({:allow_tool, {:tool_server, digest}}), do: is_binary(digest)

  defp valid_outcome?({:allow_emit, {:attributed, node}}), do: is_binary(node)
  defp valid_outcome?({:allow_emit, :untrusted}), do: true

  defp valid_outcome?({:invalid, {:malformed_target, fun, tag}}),
    do: fun in Transition.guest_functions() and tag in Transition.target_tags()

  defp valid_outcome?(_), do: false
end
