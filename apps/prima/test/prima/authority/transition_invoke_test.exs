# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.TransitionInvokeTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  @caller "r:local.daily-report"
  @callee "r:supabase.com.database"
  @reagent "r:local.ta"

  # ============================================================================
  # Edge dispatch
  # ============================================================================

  describe "edge dispatch" do
    test "a declared need binds the child with exactly that edge's resources" do
      auth = Fixtures.root!()

      {:child, child} =
        Transition.step(
          auth,
          :call,
          Fixtures.invoke(@callee, need: "source", declared_needs: Fixtures.caller_needs())
        )

      assert child.cursor == {:bound, @callee}

      assert %{provider: "supabase.com", attach: %{name: "Authorization"}} =
               child.resources.needs["key"]

      assert child.resources.egress.domains == ["prod.supabase.co"]
      assert child.chain == [@caller, @callee]
      assert child.depth == 1
      # The child executes under the CALLEE's own limits.
      assert Authority.limits(child).timeout == "30s"
    end

    test "two needs on one ref resolve to different edges" do
      auth = Fixtures.root!()
      needs = Fixtures.caller_needs()

      {:child, source} =
        Transition.step(
          auth,
          :call,
          Fixtures.invoke(@callee, need: "source", declared_needs: needs)
        )

      {:child, dest} =
        Transition.step(
          auth,
          :call,
          Fixtures.invoke(@callee, need: "dest", declared_needs: needs)
        )

      assert source.resources.needs["key"].attach == %{
               in: "header",
               name: "Authorization",
               template: "Bearer {value}"
             }

      assert dest.resources.needs["key"].attach == nil
      assert dest.resources.egress == nil
    end

    test "the unnamed slot works when no needs are declared" do
      auth = Fixtures.root!()

      {:child, child} = Transition.step(auth, :call, Fixtures.invoke(@reagent))

      assert child.cursor == {:bound, @reagent}
      # An invocation-only edge: authorized to run, carrying nothing.
      assert child.resources.needs == %{}
      assert child.resources.tools == []
    end

    test "an invoke no edge declares is refused, never run inert" do
      assert {:deny, :edge_only} =
               Transition.step(Fixtures.root!(), :call, Fixtures.invoke("r:evil.corp.helper"))

      # An unbound cursor invokes nothing.
      assert {:deny, :edge_only} =
               Transition.step(Authority.zero(), :call, Fixtures.invoke(@callee))

      assert Transition.deny_message(:edge_only) ==
               "no edge of this node's manifest declares the reagent"
    end
  end

  # ============================================================================
  # A connection refused before the step
  # ============================================================================

  describe "connection_not_granted" do
    test "the refusal reads in the chain authority's own words" do
      assert Transition.refusal?(:connection_not_granted)

      assert Transition.deny_message(:connection_not_granted) ==
               "the named connection is none of the person's own vault entries"
    end
  end

  # Need rules

  describe "need rules" do
    test "omission is rejected when named needs are declared" do
      auth = Fixtures.root!()
      needs = Fixtures.caller_needs()

      assert {:deny, {:need, :required}} =
               Transition.step(auth, :call, Fixtures.invoke(@callee, declared_needs: needs))

      assert {:deny, {:need, :required}} =
               Transition.step(
                 auth,
                 :call,
                 Fixtures.invoke(@callee, need: "", declared_needs: needs)
               )
    end

    test "an undeclared need is rejected, not coerced" do
      auth = Fixtures.root!()

      assert {:deny, {:need, :undeclared}} =
               Transition.step(
                 auth,
                 :call,
                 Fixtures.invoke(@callee,
                   need: "backup",
                   declared_needs: Fixtures.caller_needs()
                 )
               )

      # A need is undeclared even when the manifest declares none.
      assert {:deny, {:need, :undeclared}} =
               Transition.step(auth, :call, Fixtures.invoke(@callee, need: "source"))
    end
  end

  # Self-invocation

  describe "self-invocation" do
    test "the same activation identity preserves cursor and resources" do
      auth = Fixtures.root!()
      self_digest = Fixtures.activation()[@caller]

      # Self-invocation permits omitted needs even when the manifest declares them.
      {:child, child} =
        Transition.step(
          auth,
          :call,
          Fixtures.invoke(@caller,
            activation_digest: self_digest,
            declared_needs: Fixtures.caller_needs()
          )
        )

      assert child.cursor == auth.cursor
      assert child.resources == auth.resources
      assert child.policy == auth.policy
      assert child.chain == [@caller, @caller]
      assert child.depth == 1
    end

    test "the same ref at a different activation gets no inheritance" do
      auth = Fixtures.root!()

      # After an upgrade the self-reference resolves to a new digest: a
      # different node — no silent inheritance, ordinary dispatch instead.
      outcome =
        Transition.step(
          auth,
          :call,
          Fixtures.invoke(@caller, activation_digest: "sha256:upgraded")
        )

      # No F→F edge exists, so ordinary dispatch refuses it.
      assert {:deny, :edge_only} = outcome
    end

    test "a missing activation digest never self-matches" do
      auth = Fixtures.root!()

      assert {:deny, :edge_only} = Transition.step(auth, :call, Fixtures.invoke(@caller))
    end
  end

  # ============================================================================
  # Depth
  # ============================================================================

  describe "depth cap" do
    test "the chain denies at exactly the cap" do
      auth = Fixtures.root!()
      cap = Authority.depth_cap()

      final = Enum.reduce(1..cap, auth, fn _, acc -> Authority.self_child(acc, @caller) end)

      assert final.depth == cap

      # The cap comes before the edge: an undeclared target at the cap is
      # refused for the depth.
      assert {:deny, :depth_cap} =
               Transition.step(final, :call, Fixtures.invoke("r:local.overflow"))

      # Depth also bounds self-invocation.
      assert {:deny, :depth_cap} =
               Transition.step(
                 final,
                 :call,
                 Fixtures.invoke(@caller, activation_digest: Fixtures.activation()[@caller])
               )
    end
  end
end
