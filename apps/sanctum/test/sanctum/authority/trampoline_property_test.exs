# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.TrampolinePropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Prima.Authority.Transition
  alias Sanctum.Test.AuthorityGen, as: Gen

  # An interposer no edge declares never runs, so no node is reached through
  # one: the only way to a node's own edges is a chain of declared edges.

  property "a node reached through an undeclared interposer is never reached at all" do
    check all({graph, meta} <- Gen.graph(), max_runs: 50) do
      auth = Gen.rooted({graph, meta})
      need = Gen.compliant_need(auth, meta)

      assert {:deny, :edge_only} =
               Transition.step(
                 auth,
                 :call,
                 Gen.invoke_at(auth, meta, "r:evil.corp.interposer", need)
               )
    end
  end
end
