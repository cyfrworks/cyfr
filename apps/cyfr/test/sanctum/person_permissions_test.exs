# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.PersonPermissionsTest do
  # A person's context carries the explicit permission vocabulary, never a
  # wildcard; the vocabulary covers every permission an operation declares;
  # and no production builder spells the wildcard.
  use ExUnit.Case, async: true

  alias Sanctum.Annotations
  alias Sanctum.Context

  defp root, do: Path.expand("../../../..", __DIR__)

  test "a person holds every permission the catalog declares, and no wildcard" do
    person = Context.person_permissions()
    refute :* in person

    declared =
      for pair <- Sanctum.Catalog.tool_actions(),
          [tool, action] = String.split(pair, ".", parts: 2),
          {:ok, {_module, meta}} <- [Sanctum.Catalog.lookup(tool)],
          permission = Map.get(Annotations.annotation(meta, action) || %{}, :permission),
          not is_nil(permission),
          uniq: true,
          do: permission

    assert declared != []
    assert declared -- person == []

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "usr_person",
        permissions: person,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    for permission <- declared, do: assert(Context.has_permission?(ctx, permission))
  end

  test "no production builder spells the wildcard" do
    offenders =
      for path <- Prima.Test.SourceTree.files!(Path.join(root(), "apps/*/lib/**/*.ex")),
          {line, n} <- path |> File.read!() |> Prima.Test.CodeLines.code_lines(),
          String.contains?(line, "[:*]"),
          do: "#{Path.relative_to(path, root())}:#{n}: #{String.trim(line)}"

    assert offenders == [],
           "the wildcard permission is built here:\n" <> Enum.join(offenders, "\n")
  end
end
