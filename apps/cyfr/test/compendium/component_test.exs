# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentTest do
  @moduledoc """
  Entry resolution answers `{:not_found, {:component, ref}}` for an entry
  the registry does not hold and a human-readable
  `{:error, binary}` for a malformed reference or a storage fault.
  """

  use ExUnit.Case, async: false

  alias Compendium.Component

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  test "a malformed reference answers the invalid-format message", %{ctx: ctx} do
    assert {:error, "Invalid reference format: " <> _} =
             Component.resolve_component(ctx, "not a ref !!")
  end

  test "a non-binary reference answers, never raises", %{ctx: ctx} do
    assert {:error, "Reference must be a string"} = Component.resolve_component(ctx, 42)
  end

  test "an unknown entry answers not-found", %{ctx: ctx} do
    assert {:error, {:not_found, {:component, "r:local.no-such-thing:9.9.9"}} = reason} =
             Component.resolve_component(ctx, "r:local.no-such-thing:9.9.9")

    assert Prima.Refusal.message(reason) == "Entry not found: r:local.no-such-thing:9.9.9"
  end

  test "a reference without its kind's letter is refused by the grammar", %{ctx: ctx} do
    for ref <- ["local.tool:1.0.0", "local.tool", "reagent:local.tool:1.0.0"] do
      assert {:error, "Invalid reference format: " <> _} = Component.resolve_component(ctx, ref)
    end
  end
end
