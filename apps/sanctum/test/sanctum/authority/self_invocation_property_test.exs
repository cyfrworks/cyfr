# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.SelfInvocationPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Sanctum.Test.AuthorityGen, as: Gen

  # Self-invocation preserves cursor and resources only when activation
  # identity matches. Generate graphs without self-edges to isolate this rule.

  property "same activation inherits; same ref at a different activation does not" do
    check all({graph, meta} <- Gen.graph(self_edges: false), max_runs: 50) do
      auth = Gen.rooted({graph, meta})
      {:ok, node} = Authority.current_node(auth)
      declared = Map.get(meta.declared_needs, node, [])

      same =
        {:invoke,
         %{
           reference: node,
           need: nil,
           activation_digest: meta.activation[node],
           declared_needs: declared
         }}

      # Self-invocation bypasses need selection even when needs are declared.
      {:child, child} = Transition.step(auth, :call, same)
      assert child.cursor == auth.cursor
      assert child.resources == auth.resources
      assert child.policy == auth.policy
      assert child.depth == auth.depth + 1
      assert List.last(child.chain) == node

      # After an "upgrade", the self-reference resolves to a new digest:
      # ordinary dispatch, no inheritance.
      upgraded = %{
        reference: node,
        need: nil,
        activation_digest: "sha256:upgraded-elsewhere",
        declared_needs: declared
      }

      case Transition.step(auth, :call, {:invoke, upgraded}) do
        {:deny, :edge_only} ->
          # No edge declares the other release: it starts nothing.
          :ok

        {:deny, {:need, :required}} ->
          # A different activation uses ordinary need-dispatch rules.
          assert declared != []

        other ->
          flunk("unexpected outcome for different-activation self-invoke: #{inspect(other)}")
      end
    end
  end

  property "a nil activation digest never inherits" do
    check all({graph, meta} <- Gen.graph(self_edges: false), max_runs: 30) do
      auth = Gen.rooted({graph, meta})
      {:ok, node} = Authority.current_node(auth)

      outcome =
        Transition.step(
          auth,
          :call,
          {:invoke, %{reference: node, need: nil, activation_digest: nil, declared_needs: []}}
        )

      # No inheritance, and no edge declares it: nothing starts.
      assert {:deny, :edge_only} = outcome
    end
  end
end
