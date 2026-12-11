# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.DepthBudgetPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Transition

  # Depth caps apply at the configured level; all work shares one root
  # invoke budget. Every invoke is one a manifest declares: two reagents
  # whose manifests each declare the other, so a chain descends as deep as
  # the cap allows along declared edges alone.

  @a "r:local.depth-a"
  @b "r:local.depth-b"

  defp graph(max_concurrent_tasks) do
    limits = %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => max_concurrent_tasks
    }

    {:ok, blob} =
      Blob.parse(%{
        "canonical" => Blob.canonical(),
        "nodes" => %{
          @a => %{"limits" => limits, "edges" => %{Blob.ingress_key() => %{}, @b => %{}}},
          @b => %{"limits" => limits, "edges" => %{@a => %{}}}
        }
      })

    blob
  end

  defp rooted(max_concurrent_tasks, opts \\ []) do
    ceiling = Keyword.get_lazy(opts, :ceiling, &Sanctum.Policy.Ceiling.platform_ceiling/0)

    {:ok, auth} =
      Authority.root(
        %{source_ref: @a, activation: %{@a => "sha256:a", @b => "sha256:b"}},
        graph(max_concurrent_tasks),
        ceiling: ceiling
      )

    auth
  end

  # The declared invoke out of `auth`'s current node: A calls B, B calls A.
  defp next(auth) do
    target = if Authority.current_node(auth) == {:ok, @a}, do: @b, else: @a

    {:invoke,
     %{
       reference: target,
       need: nil,
       activation_digest: if(target == @a, do: "sha256:a", else: "sha256:b"),
       declared_needs: []
     }}
  end

  property "any chain denies at exactly the depth cap" do
    check all(tasks <- integer(1..16), max_runs: 10) do
      auth = rooted(tasks)
      cap = Authority.depth_cap()

      final =
        Enum.reduce(1..cap, auth, fn _i, acc ->
          {:child, child} = Transition.step(acc, :call, next(acc))
          child
        end)

      assert final.depth == cap
      assert {:deny, :depth_cap} = Transition.step(final, :call, next(final))
    end
  end

  property "calls drain the root pool from any level, and release re-admits" do
    check all(tasks <- integer(1..6), levels <- integer(0..4), max_runs: 30) do
      auth = rooted(tasks, ceiling: %{max_concurrent_tasks: 3})

      # The ceiling only clamps downward: the pool is the root node's own
      # max_concurrent_tasks bounded by the ceiling, never raised to it.
      cap = min(tasks, 3)
      assert Sanctum.TestContext.invoke_budget(auth).cap == cap

      # Descend through the decision alone, which charges nothing…
      bottom =
        Enum.reduce(List.duplicate(:down, levels), auth, fn :down, acc ->
          {:child, child} = Transition.step(acc, :call, next(acc))
          child
        end)

      charged = fn who, key ->
        Sanctum.Authority.step(
          Arca.Test.SuiteBoot.instance(),
          who,
          :call,
          next(who),
          {:guarded, key}
        )
      end

      # …then call at the bottom until the ROOT pool runs dry.
      successes = Enum.count(1..(cap + 2), &match?({:child, _}, charged.(bottom, "chg_s#{&1}")))

      assert successes == cap
      assert Sanctum.TestContext.invoke_budget(auth) == %{in_flight: cap, cap: cap}

      # The pool is shared: the ROOT cannot call either.
      assert {:deny, :invoke_budget_exhausted} = charged.(auth, "chg_root")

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
      assert {:child, _} = charged.(bottom, "chg_again")
    end
  end
end
