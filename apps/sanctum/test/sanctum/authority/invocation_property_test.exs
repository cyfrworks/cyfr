# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.InvocationPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Sanctum.Test.AuthorityGen, as: Gen

  # Invocation permission depends on edge presence alone, independently of edge resources.

  property "edge presence fully decides invocability" do
    check all({graph, meta} <- Gen.graph(self_edges: false), max_runs: 50) do
      open = Gen.rooted({graph, meta})
      {:ok, source} = Authority.current_node(open)
      edges = Gen.reachable_edges(meta, source)

      # Every reachable edge is invocable.
      for {to, need} <- edges do
        need_arg = if need == "", do: nil, else: need

        assert {:child, _} =
                 Transition.step(open, :call, Gen.invoke_at(open, meta, to, need_arg)),
               "edge #{source} -> #{to} (#{inspect(need)}) was not invocable"
      end

      # Declared needs require an explicit need name; unnamed edges cannot satisfy the call.
      for {to, ""} <- Gen.unreachable_edges(meta, source) do
        assert {:deny, {:need, :required}} =
                 Transition.step(open, :call, Gen.invoke_at(open, meta, to, nil))
      end

      # An invoke no edge declares is refused.
      off_need = Gen.compliant_need(open, meta)

      assert {:deny, :edge_only} =
               Transition.step(
                 open,
                 :call,
                 Gen.invoke_at(open, meta, "r:evil.corp.dynamic", off_need)
               )
    end
  end
end
