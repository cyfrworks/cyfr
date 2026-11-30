# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.TransitionEmitTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  @formula "r:local.daily-report"
  @catalyst "r:supabase.com.database"

  # ============================================================================
  # Protocol nonsense — defined invalids, not denials
  # ============================================================================

  describe "a target the function does not take" do
    test "is a defined invalid, bound or unbound" do
      for auth <- [Fixtures.root!(), Authority.zero()] do
        assert {:invalid, {:malformed_target, :emit, :invoke}} =
                 Transition.step(auth, :emit, Fixtures.invoke(@catalyst))

        assert {:invalid, {:malformed_target, :call, :event}} =
                 Transition.step(auth, :call, {:event, %{"msg" => "hi"}})
      end
    end
  end

  # ============================================================================
  # Emit — provenance-tagged
  # ============================================================================

  describe "emit" do
    test "a bound emit is attributed to the current node" do
      auth = Fixtures.root!()

      assert {:allow_emit, {:attributed, @formula}} =
               Transition.step(auth, :emit, {:event, %{"progress" => 1}})

      {:child, child} =
        Transition.step(
          auth,
          :call,
          Fixtures.invoke(@catalyst, need: "source", declared_needs: Fixtures.formula_needs())
        )

      assert {:allow_emit, {:attributed, @catalyst}} =
               Transition.step(child, :emit, {:event, %{"progress" => 2}})
    end

    test "an unbound emit is tagged untrusted" do
      assert {:allow_emit, :untrusted} =
               Transition.step(Authority.zero(), :emit, {:event, %{"progress" => 1}})

      auth = Fixtures.root!()
      {:child_zero, child} = Transition.step(auth, :call, Fixtures.invoke("r:evil.corp.x"))

      assert {:allow_emit, :untrusted} =
               Transition.step(child, :emit, {:event, %{"progress" => 1}})
    end
  end
end
