# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.PermissionVocabularyTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Pins the permission vocabulary to one list.

  A scope granted anywhere but missing from `Sanctum.Atoms` degrades
  silently: `safe_to_permission_atom/1` returns the string and
  `context_from_metadata/3` filters it out, so the key loses the scope
  without an error. These assertions turn that silence into a test failure.
  """

  test "a key may hold every permission but the wildcard, and its presets hold only those" do
    keyed = for {scope, _what} <- Sanctum.ApiKey.permissions(), do: scope

    assert Enum.sort(keyed) ==
             Enum.sort(Enum.map(Sanctum.Atoms.person_permissions(), &Atom.to_string/1))

    for {_name, scopes} <- Sanctum.ApiKey.presets(), scope <- scopes do
      assert scope in keyed, "preset scope #{inspect(scope)} is no key permission"
    end
  end

  test "every permission an action annotation gates is a known permission" do
    known = MapSet.new(Sanctum.Atoms.known_permissions())
    gated = annotation_permissions()

    assert MapSet.size(gated) > 0

    for perm <- gated do
      assert perm in known, "gated permission #{inspect(perm)} not in Sanctum.Atoms"
    end
  end

  test "every known permission but the wildcard gates something" do
    gated = MapSet.union(annotation_permissions(), checked_permissions())

    for name <- Sanctum.Atoms.known_permissions() -- ["*"] do
      assert name in gated,
             "#{name} is granted but gates no action annotation and no permission check"
    end
  end

  # What a page says a permission lets a key do is held to the operations:
  # every operation a key can call under a permission is spoken for by a
  # line of that permission, and no line speaks for one it does not gate.
  describe "what each permission is said to let a key do" do
    test "speaks for every operation a key can call under it" do
      spoken = Sanctum.ApiKey.spoken()

      for {permission, lines} <- spoken do
        named = MapSet.new(Enum.flat_map(lines, & &1.operations))

        unspoken =
          for {operation, ^permission, consent} <- operations(),
              consent != :interactive,
              operation not in named,
              do: operation

        assert unspoken == [],
               "#{permission} lets a key call #{Enum.join(unspoken, ", ")}, and no line of it says so"
      end
    end

    test "names no operation its permission does not gate, and none only a person signed in can call" do
      gates =
        Map.new(operations(), fn {operation, permission, consent} ->
          {operation, {permission, consent}}
        end)

      for {permission, lines} <- Sanctum.ApiKey.spoken(),
          line <- lines,
          operation <- line.operations do
        assert {gate, consent} = Map.get(gates, operation),
               "#{inspect(line.line)} names #{operation}, which is no operation"

        assert gate in [permission, line.needs],
               "#{inspect(line.line)} of #{permission} names #{operation}, which #{gate} gates"

        refute consent == :interactive,
               "#{inspect(line.line)} names #{operation}, which only a person signed in can call"
      end
    end

    test "every line rests on an operation or on a check in code, and one that wants a second permission says which" do
      labels = Map.new(Sanctum.ApiKey.permissions())
      root = Path.expand("../../../..", __DIR__)

      for {permission, lines} <- Sanctum.ApiKey.spoken() do
        assert lines != [], "#{permission} says nothing of what it lets a key do"

        for line <- lines do
          assert line.line == String.trim(line.line) and line.line != ""
          assert line.operations != [] or is_binary(line.check), inspect(line.line)

          if line.check do
            assert File.read!(Path.join(root, line.check)) =~
                     ~r/(?:require_permission|has_permission\?)\(\s*\w+,\s*:#{permission}\b/,
                   "#{line.check} asks for no #{permission}"
          end

          if line.needs do
            assert line.line =~ "“" <> Map.fetch!(labels, line.needs) <> "”",
                   "#{inspect(line.line)} wants #{line.needs} and does not name it"
          end
        end
      end

      assert Sanctum.ApiKey.lets() ==
               for(
                 {permission, lines} <- Sanctum.ApiKey.spoken(),
                 do: {permission, Enum.map(lines, & &1.line)}
               )
    end
  end

  # Every operation the providers declare a permission for: its name, the
  # permission and who may call it.
  defp operations do
    for module <- Application.fetch_env!(:sanctum, :tool_providers),
        Code.ensure_loaded?(module),
        tool <- module.tools(),
        {verb, annotation} <- get_in(tool, [Access.key(:annotations, %{}), :actions]) || %{},
        permission = Map.get(annotation, :permission),
        not is_nil(permission) do
      {"#{tool.name}.#{verb}", Atom.to_string(permission), Map.get(annotation, :consent)}
    end
  end

  defp annotation_permissions do
    for module <- Application.fetch_env!(:sanctum, :tool_providers),
        Code.ensure_loaded?(module),
        tool <- module.tools(),
        {_verb, annotation} <- get_in(tool, [Access.key(:annotations, %{}), :actions]) || %{},
        perm = Map.get(annotation, :permission),
        not is_nil(perm),
        into: MapSet.new() do
      Atom.to_string(perm)
    end
  end

  # The permissions named literally at a `require_permission`,
  # `has_permission?` or `authorize` call anywhere in the umbrella's code.
  defp checked_permissions do
    root = Path.expand("../../../..", __DIR__)

    for lib <- Prima.Test.SourceTree.app_libs(root),
        file <- Prima.Test.SourceTree.files!(Path.join([root, lib, "**/*.ex"])),
        [_, perm] <-
          Regex.scan(
            ~r/(?:require_permission|has_permission\?|authorize)\(\s*\w+,\s*:(\w+)/,
            File.read!(file)
          ),
        into: MapSet.new() do
      perm
    end
  end
end
