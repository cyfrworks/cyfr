# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.ShippedTest do
  @moduledoc """
  `Aqua.Files.Shipped` knows the text the seed ships now, the soul's and
  the rules file's: a change to `seed/aqua/aqua.md` or `seed/aqua/rules.md`
  lands with its digest added there, or the release that ships it could
  not tell its own words from a person's at the next one.
  """
  use ExUnit.Case, async: true

  alias Aqua.Files.Path, as: AquaPath
  alias Aqua.Files.Shipped

  @seed Path.expand("../../../../../seed/aqua", __DIR__)

  for {file, unit} <- [{"aqua.md", AquaPath.soul_file()}, {"rules.md", AquaPath.rules_file()}] do
    test "the seed's #{file} is a text the list knows" do
      unit = unquote(unit)
      digest = Shipped.digest(unit, File.read!(Path.join(@seed, unquote(file))))
      assert is_binary(digest), "seed/aqua/#{unquote(file)} does not parse"

      assert Shipped.shipped?(unit, digest),
             "seed/aqua/#{unquote(file)} changed: add #{digest} to its list in " <>
               "apps/cyfr/lib/aqua/files/shipped.ex, in this change"
    end
  end

  test "a text no release shipped, and any other unit, is not known" do
    refute Shipped.shipped?(
             AquaPath.soul_file(),
             Shipped.digest(AquaPath.soul_file(), "---\ntitle: X\n---\n\nmine\n")
           )

    refute Shipped.shipped?(AquaPath.rules_file(), Shipped.digest(AquaPath.rules_file(), "mine"))
    assert Shipped.digest(["aqua", "crew", "scribe.md"], "x") == nil
    refute Shipped.shipped?(AquaPath.soul_file(), nil)
  end
end
