# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.DisplayHelpersTest do
  use ExUnit.Case, async: true

  import PrismWeb.DisplayHelpers

  describe "f/2" do
    test "an atom key that is present answers its value, false and nil among them" do
      assert f(%{on: false}, :on) == false
      assert f(%{on: nil}, :on) == nil
      assert f(%{on: "yes"}, :on) == "yes"
    end

    test "an absent key, or no map yet, reads nil" do
      assert f(%{}, :on) == nil
      assert f(nil, :on) == nil
    end
  end

  describe "relative_time/1" do
    # A few seconds' slack either way, so a slow line between the clock
    # read here and the helper's own never moves a span across its edge.
    defp from_now(seconds), do: DateTime.utc_now() |> DateTime.add(seconds, :second)

    test "a time ahead, such as a schedule's next run, reads as how far ahead" do
      assert relative_time(from_now(2 * 3600 + 30)) == "in 2h"
      assert relative_time(from_now(10 * 60 + 30)) == "in 10m"
      assert relative_time(from_now(3 * 86_400 + 30)) == "in 3d"
      assert relative_time(from_now(5)) == "in a moment"
    end

    test "a time past reads as how long ago, a time within the last minute as just now" do
      assert relative_time(from_now(-(2 * 3600 + 30))) == "2h ago"
      assert relative_time(from_now(-(10 * 60 + 30))) == "10m ago"
      assert relative_time(from_now(-5)) == "just now"
    end
  end

  describe "principal_label/1" do
    test "the server's synthetic principals read as what they are" do
      assert principal_label(Arca.Test.SuiteBoot.instance(), "system") == "System"
      assert principal_label(Arca.Test.SuiteBoot.instance(), "_seed") == "System (seed)"

      assert principal_label(Arca.Test.SuiteBoot.instance(), "_health_probe") ==
               "System (health probe)"

      assert principal_label(Arca.Test.SuiteBoot.instance(), "_system_scan") == "System (scan)"
      assert principal_label(Arca.Test.SuiteBoot.instance(), "_tincture") == "Public tincture"
      assert principal_label(Arca.Test.SuiteBoot.instance(), "webhook:orders") == "Webhook orders"
      assert principal_label(Arca.Test.SuiteBoot.instance(), "aqua") == "Aqua"
      assert principal_label(Arca.Test.SuiteBoot.instance(), nil) == "-"
    end

    test "an unknown person id is never shown: nobody in particular is someone", tags do
      Cyfr.Test.Sandbox.setup!(tags)

      assert principal_label(Arca.Test.SuiteBoot.instance(), "usr_" <> String.duplicate("9", 26)) ==
               "someone"

      assert principal_label(
               Arca.Test.SuiteBoot.instance(),
               "github|https://github.com|" <> String.duplicate("9", 40)
             ) ==
               "someone"
    end
  end

  describe "format_ref/1" do
    test "nil returns dash" do
      assert format_ref(nil) == "-"
    end

    test "a reagent's reference passes through" do
      assert format_ref("r:local.openai:2.0.0") == "r:local.openai:2.0.0"
    end

    test "a tincture's reference passes through" do
      assert format_ref("t:cyfr.json-view:1.0.0") == "t:cyfr.json-view:1.0.0"
    end

    test "non-string value falls back to inspect" do
      ref = %{"unknown" => "something"}
      assert format_ref(ref) == inspect(ref)
    end

    test "integer value falls back to inspect" do
      assert format_ref(42) == "42"
    end
  end
end
