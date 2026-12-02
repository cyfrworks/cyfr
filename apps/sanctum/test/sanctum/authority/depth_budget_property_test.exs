# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.DepthBudgetPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Sanctum.Test.AuthorityGen, as: Gen

  # Depth caps apply at the configured level; all work shares one root invoke budget.

  property "any chain denies at exactly the depth cap" do
    check all({graph, meta} <- Gen.graph(), max_runs: 30) do
      auth = Gen.rooted({graph, meta})
      cap = Authority.depth_cap()

      final =
        Enum.reduce(1..cap, auth, fn i, acc ->
          need = Gen.compliant_need(acc, meta)

          {:child_zero, child} =
            Transition.step(acc, :call, Gen.invoke_at(acc, meta, "r:evil.corp.d#{i}", need))

          child
        end)

      assert final.depth == cap

      assert {:deny, :depth_cap} =
               Transition.step(
                 final,
                 :call,
                 Gen.invoke_at(final, meta, "r:evil.corp.overflow", nil)
               )
    end
  end

  property "calls drain the root pool from any level, and release re-admits" do
    check all({graph, meta} <- Gen.graph(), levels <- integer(0..4), max_runs: 30) do
      auth = Gen.rooted({graph, meta}, ceiling: %{max_concurrent_tasks: 3})

      # The ceiling only clamps downward: the pool is the root node's own
      # max_concurrent_tasks bounded by the ceiling, never raised to it.
      generated = graph["nodes"][meta.source]["limits"]["max_concurrent_tasks"]
      cap = min(generated, 3)
      assert Sanctum.TestContext.invoke_budget(auth).cap == cap

      # Descend through the decision alone, which charges nothing…
      bottom =
        if levels == 0 do
          auth
        else
          Enum.reduce(1..levels, auth, fn i, acc ->
            need = Gen.compliant_need(acc, meta)

            {:child_zero, child} =
              Transition.step(
                acc,
                :call,
                Gen.invoke_at(acc, meta, "r:evil.corp.l#{i}", need)
              )

            child
          end)
        end

      # …then call at the bottom until the ROOT pool runs dry.
      successes =
        Enum.count(1..(cap + 2), fn i ->
          need = Gen.compliant_need(bottom, meta)

          match?(
            {:child_zero, _},
            Sanctum.Authority.step(
              Arca.Test.SuiteBoot.instance(),
              bottom,
              :call,
              Gen.invoke_at(bottom, meta, "r:evil.corp.s#{i}", need),
              {:guarded, "chg_s#{i}"}
            )
          )
        end)

      assert successes == cap
      assert Sanctum.TestContext.invoke_budget(auth) == %{in_flight: cap, cap: cap}

      # The pool is shared: the ROOT cannot call either.
      assert {:deny, :invoke_budget_exhausted} =
               Sanctum.Authority.step(
                 Arca.Test.SuiteBoot.instance(),
                 auth,
                 :call,
                 Gen.invoke_at(
                   auth,
                   meta,
                   "r:evil.corp.root-call",
                   Gen.compliant_need(auth, meta)
                 ),
                 {:guarded, "chg_root"}
               )

      # Releasing re-admits exactly as many as were released.
      Enum.each(
        1..cap,
        &Sanctum.Authority.release_invoke(
          Arca.Test.SuiteBoot.instance(),
          auth.budget.id,
          "chg_s#{&1}"
        )
      )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      assert {:child_zero, _} =
               Sanctum.Authority.step(
                 Arca.Test.SuiteBoot.instance(),
                 bottom,
                 :call,
                 Gen.invoke_at(
                   bottom,
                   meta,
                   "r:evil.corp.again",
                   Gen.compliant_need(bottom, meta)
                 ),
                 {:guarded, "chg_again"}
               )
    end
  end
end
