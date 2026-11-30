# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ComponentRefGrammarTest do
  @moduledoc """
  Checks construction uses the shared kind:namespace.name grammar, the
  kind one letter, with an optional :version suffix.

  `Prima.ComponentRef.build/4` is the one author of a ref. This test holds
  it so, and pins the grammar it produces.
  """

  use ExUnit.Case, async: true

  alias Prima.ComponentRef

  # The shape a hand-spelled ref takes: a literal kind prefix, a colon, an
  # interpolation, a dot, an interpolation. Anything matching this is a
  # second author of the grammar.
  @hand_spelled ~r/"[a-z_]*:#\{[^}]+\}\.#\{/

  defp root, do: Path.expand("../../../..", __DIR__)

  test "build/4 produces the canonical grammar" do
    assert ComponentRef.build("t", "acme", "docs") == "t:acme.docs"
    assert ComponentRef.build("r", "local", "fetch", "1.2.0") == "r:local.fetch:1.2.0"
    assert ComponentRef.build("r", "local", "run", nil) == "r:local.run"
  end

  test "what build/4 makes, parse/1 reads back" do
    for {kind, ns, name, version} <- [
          {"t", "acme", "docs", nil},
          {"r", "local", "fetch", "1.2.0"},
          {"r", "ns-with-dash", "n", "0.0.1-rc1"}
        ] do
      ref = ComponentRef.build(kind, ns, name, version)

      assert {:ok, parsed} = ComponentRef.parse(ref)
      assert parsed.kind == kind
      assert parsed.namespace == ns
      assert parsed.name == name
      assert parsed.version == version
    end
  end

  test "nothing else spells the grammar" do
    offenders =
      root()
      |> Prima.Test.SourceTree.app_libs()
      |> Enum.flat_map(&Prima.Test.SourceTree.files!(Path.join([root(), &1, "**/*.ex"])))
      |> Enum.reject(&String.ends_with?(&1, "component_ref.ex"))
      |> Enum.flat_map(fn path ->
        path
        |> Prima.Test.SourceTree.read()
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.reject(fn {line, _n} -> String.match?(line, ~r/^\s*#/) end)
        |> Enum.filter(fn {line, _n} -> String.match?(line, @hand_spelled) end)
        |> Enum.map(fn {line, n} ->
          "#{Path.relative_to(path, root())}:#{n}: #{String.trim(line)}"
        end)
      end)

    assert offenders == [],
           """
           These build a component reference by hand:

           #{Enum.map_join(offenders, "\n", &"  #{&1}")}

           Use `Prima.ComponentRef.build/4` so the one place that knows a
           ref is `type:namespace.name` stays one place.
           """
  end
end
