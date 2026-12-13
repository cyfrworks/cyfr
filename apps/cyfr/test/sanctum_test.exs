# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule SanctumTest do
  use ExUnit.Case, async: true

  alias Sanctum.Context

  describe "Sanctum.TestContext.local/0" do
    test "returns local context" do
      ctx = Sanctum.TestContext.local()

      assert ctx.user_id == "local|local|testns"
      assert Context.has_permission?(ctx, :execute)
    end
  end

  # A tincture context is its signed-in person's, and stays tenant-scoped.
  describe "build_tincture_context/2" do
    @tincture %{publisher: "alice", name: "widget"}

    test "authenticated caller: inherits namespace and own permissions, athanor-scoped" do
      caller = Sanctum.TestContext.local()

      ctx = Sanctum.build_tincture_context(caller, @tincture)

      assert ctx.namespace == "testns"
      assert ctx.user_id == "local|local|testns"
      assert ctx.scope == :athanor
      refute ctx.scope == :platform
      assert ctx.auth_method == :tincture
      assert ctx.authenticated == true
      # The invoker's execution is exactly as strong as the invoker — the
      # caller's own permission set rides through, no minting.
      assert MapSet.equal?(ctx.permissions, caller.permissions)
    end

    test "authenticated caller with a narrow permission set stays narrow" do
      caller =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: "narrow-user",
          namespace: "testns",
          permissions: [:execute],
          scope: :athanor,
          authenticated: true,
          via: :screen
        )

      ctx = Sanctum.build_tincture_context(caller, @tincture)

      assert MapSet.equal?(ctx.permissions, MapSet.new([:execute]))
    end

    test "a caller who is not signed in is refused: a tincture opens for a person alone" do
      caller =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          authenticated: false,
          scope: :athanor,
          via: :screen
        )

      assert_raise FunctionClauseError, fn ->
        Sanctum.build_tincture_context(caller, @tincture)
      end
    end
  end
end
