# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentIdTest do
  use ExUnit.Case, async: true

  alias Compendium.ComponentId

  describe "compute/5" do
    test "is deterministic for the same coordinate" do
      a = ComponentId.compute("r", "local", "foo", "1.0.0", "ath_a")
      b = ComponentId.compute("r", "local", "foo", "1.0.0", "ath_a")
      assert a == b
      assert String.starts_with?(a, "comp_")
    end

    test "hashes the athanor, publisher, kind, name and version in that order" do
      hex =
        :crypto.hash(:sha256, "ath_a:acme:t:foo:1.0.0")
        |> Base.encode16(case: :lower)
        |> binary_part(0, 16)

      assert ComponentId.compute("t", "acme", "foo", "1.0.0", "ath_a") == "comp_" <> hex
    end

    test "a reagent and a tincture of one name and version are two ids" do
      refute ComponentId.compute("r", "local", "foo", "1.0.0", "ath_a") ==
               ComponentId.compute("t", "local", "foo", "1.0.0", "ath_a")
    end

    test "a different athanor yields a distinct id" do
      a = ComponentId.compute("r", "local", "foo", "1.0.0", "ath_a")
      b = ComponentId.compute("r", "local", "foo", "1.0.0", "ath_b")
      refute a == b
    end

    test "nil, empty, and the local publisher all collapse to the same id" do
      ids =
        for pub <- [nil, "", "local"] do
          ComponentId.compute("r", pub, "foo", "1.0.0", "ath_a")
        end

      assert Enum.uniq(ids) |> length() == 1
    end

    test "a kind that is not an entry kind's letter is refused" do
      for kind <- ["reagent", "tincture", "s", "x"] do
        assert_raise MatchError, fn ->
          ComponentId.compute(kind, "local", "foo", "1.0.0", "ath_a")
        end
      end
    end

    test "an unresolved athanor is refused" do
      for bad <- [nil, ""] do
        assert_raise FunctionClauseError, fn ->
          ComponentId.compute("r", "local", "foo", "1.0.0", bad)
        end
      end
    end
  end
end
