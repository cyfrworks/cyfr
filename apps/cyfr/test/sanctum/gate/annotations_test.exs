# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.AnnotationsTest do
  use ExUnit.Case, async: true

  alias Sanctum.Annotations

  @annotation %{
    kind: :write,
    planes: [:external, :in_chain],
    auth: :anonymous,
    permission: :admin,
    consent: :staging,
    scope: :platform
  }
  @actions %{"create" => @annotation, "list" => %{kind: :read, planes: [:external]}}

  @provider_shape %{name: "thing", input_schema: %{}, annotations: %{actions: @actions}}
  @meta_shape %{annotations: %{actions: @actions}, description: "cached"}

  @sources [@provider_shape, @meta_shape]

  test "every accessor answers the same across a declaration and the table's entry" do
    for source <- @sources do
      assert Annotations.actions_of(source) == @actions
      assert Annotations.annotation(source, "create") == @annotation
      assert Annotations.kind(source, "create") == :write
      assert Annotations.planes(source, "create") == [:external, :in_chain]
    end
  end

  test "absence fails closed" do
    for source <- @sources do
      assert Annotations.annotation(source, "missing") == nil
      assert Annotations.annotation(source, nil) == nil
      assert Annotations.kind(source, "missing") == nil
      assert Annotations.planes(source, "missing") == []
    end

    assert Annotations.actions_of(%{}) == %{}
    assert Annotations.actions_of(%{annotations: nil}) == %{}
    # MCP's spelling is no declaration's, and a proxied tool's hints are no actions.
    assert Annotations.actions_of(%{"annotations" => %{actions: @actions}}) == %{}
    assert Annotations.actions_of(%{annotations: %{readOnlyHint: true}}) == %{}
    assert Annotations.planes(%{}, "x") == []
  end

  test "a kind that is not an atom is not a kind" do
    source = %{annotations: %{actions: %{"x" => %{kind: "write"}}}}
    assert Annotations.kind(source, "x") == nil
  end
end
