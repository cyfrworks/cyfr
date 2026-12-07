# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.DisplayHelpersTest do
  use ExUnit.Case, async: true

  import PrismWeb.DisplayHelpers
  import Phoenix.LiveViewTest, only: [render_component: 2]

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

    # Past seven days either way the span gives way to the instant, which
    # no zone on the server writes: a page shows it in the person's own
    # (`PrismWeb.CoreComponents.ago/1`).
    test "past seven days either way it is the instant itself, never a time in UTC" do
      long_ago = from_now(-8 * 86_400)
      assert relative_time(long_ago) == long_ago
      assert relative_time(DateTime.to_iso8601(long_ago)) == long_ago

      html = render_component(&PrismWeb.CoreComponents.ago/1, at: long_ago)

      assert html ==
               ~s(<time datetime="#{DateTime.to_iso8601(long_ago)}" data-local>#{Calendar.strftime(long_ago, "%Y-%m-%d %H:%M UTC")}</time>)

      assert render_component(&PrismWeb.CoreComponents.ago/1, at: from_now(-(2 * 3600 + 30))) ==
               "2h ago"
    end

    # Where no other place on a page shows the instant (a schedule's next
    # run, an enforcement's time), `exact` puts it under the span, in the
    # person's own zone, never in a hover title.
    test "exact shows the instant under the span; past seven days the instant alone" do
      at = from_now(-(2 * 3600 + 30))

      assert render_component(&PrismWeb.CoreComponents.ago/1, at: at, exact: true) ==
               ~s(2h ago<time datetime="#{DateTime.to_iso8601(at)}" data-local class="block">#{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}</time>)

      long_ago = from_now(-8 * 86_400)

      assert render_component(&PrismWeb.CoreComponents.ago/1, at: long_ago, exact: true) ==
               render_component(&PrismWeb.CoreComponents.ago/1, at: long_ago)
    end

    # A last-seen the store holds unreadable shows nothing, never the raw text.
    test "a text that is no instant reads as nothing" do
      assert relative_time("yesterday-ish") == ""
      assert render_component(&PrismWeb.CoreComponents.ago/1, at: "yesterday-ish") == ""

      assert render_component(&PrismWeb.CoreComponents.ago/1, at: "yesterday-ish", exact: true) ==
               ""
    end
  end

  describe "the one form of a time a person reads" do
    @at ~U[2026-12-07 12:21:06Z]

    # The page's script (`assets/js/system_layer/index.js`, `localTimes`)
    # shows each in the browser's zone: the full form, the clock form and
    # either to the second; until it runs, and without it, the instant
    # reads in UTC; nothing for no instant or one that does not parse.
    test "is an element the page's script shows, as the component is asked" do
      assert render_component(&PrismWeb.CoreComponents.local_time/1, at: @at) ==
               ~s(<time datetime="2026-12-07T12:21:06Z" data-local>2026-12-07 12:21 UTC</time>)

      assert render_component(&PrismWeb.CoreComponents.local_time/1,
               at: "2026-12-07T12:21:06Z",
               clock: true,
               seconds: true,
               id: "t"
             ) ==
               ~s(<time datetime="2026-12-07T12:21:06Z" data-local="clock" data-seconds id="t">2026-12-07 12:21:06 UTC</time>)

      assert render_component(&PrismWeb.CoreComponents.local_time/1, at: nil) == ""
      assert render_component(&PrismWeb.CoreComponents.local_time/1, at: "soon") == ""
    end

    test "a sentence with a time in it carries the time by the clock" do
      assert render_component(&PrismWeb.CoreComponents.timed/1, words: {"since ", @at, ", so."}) ==
               ~s(since <time datetime="2026-12-07T12:21:06Z" data-local="clock">2026-12-07 12:21 UTC</time>, so.)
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
