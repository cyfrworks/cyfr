# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.NavTest do
  use ExUnit.Case, async: true

  alias PrismWeb.Nav

  test "lite is the everyday pages, dev adds the Developer ones, each in its group" do
    titles = fn mode, administrator? ->
      mode |> Nav.sections(administrator?) |> Enum.map(&elem(&1, 0))
    end

    assert titles.("lite", false) == ["You", "Connections", "About"]
    assert titles.("dev", false) == ["You", "Connections", "Developer", "About"]
    assert titles.("dev", true) == ["You", "Connections", "This CYFR", "Developer", "About"]

    developer = Enum.map(Nav.items("dev"), & &1.key) -- Enum.map(Nav.items("lite"), & &1.key)
    assert developer == ~w(activities executions enforcements compendium builds registry reports)
  end

  test "the administrators' pages are offered to an administrator alone" do
    for mode <- ~w(lite dev) do
      assert Enum.map(Nav.items(mode, true), & &1.key) -- Enum.map(Nav.items(mode), & &1.key) ==
               ~w(people platform memory setup)
    end
  end

  test "Settings alone is a page with no icon; Aqua's is the first" do
    for mode <- ~w(lite dev), administrator? <- [false, true] do
      icons =
        for {_title, items} <- Nav.sections(mode, administrator?), item <- items, do: item.key

      keys = Enum.map(Nav.items(mode, administrator?), & &1.key)
      assert keys -- icons == ~w(settings)
      assert hd(icons) == "aqua"
    end

    assert Nav.shown?("/aqua", "lite")
  end

  test "a mode shows its pages, a record under one and the desktop, and nothing else" do
    assert Nav.shown?("/vault", "lite")
    refute Nav.shown?("/settings/people", "lite")
    refute Nav.shown?("/settings/people#allowlist", "dev")
    assert Nav.shown?("/settings/people", "lite", true)
    assert Nav.shown?("/schedules/sched_abc?tab=runs", "lite")
    refute Nav.shown?("/executions", "lite")
    assert Nav.shown?("/api-keys", "lite")
    assert Nav.shown?("/executions/exec_abc", "dev")

    for mode <- ~w(lite dev) do
      assert Nav.shown?("/", mode)
      assert Nav.shown?("/?publisher=acme&tincture_name=widget", mode)
      refute Nav.shown?("/tinctures", mode)
      refute Nav.shown?("/canvas", mode)
      refute Nav.shown?("/chat", mode)
    end
  end

  test "an unknown mode is the default, lite, and an id spells its key with hyphens" do
    assert Nav.items(nil) == Nav.items("lite")
    assert Nav.dom_id("settings-icon", "api_keys") == "settings-icon-api-keys"
  end

  test "every nav destination is a routed page" do
    # Settings' icons and the palette derive from Nav; a nav
    # item whose path the router does not serve is a dead link on
    # both. Dev mode, for an administrator, is the full set.
    route_paths =
      Cyfr.Boundaries.routes()
      |> Enum.map(& &1.path)
      |> MapSet.new()

    for item <- Nav.items("dev", true) do
      expected = "/a/:athanor" <> item.path

      assert MapSet.member?(route_paths, expected),
             "nav item #{item.key} points at #{item.path}, but no route serves #{expected}"
    end
  end

  test "every link is focused on the athanor, a bare path and a query string alike" do
    aqua = Enum.find(Nav.items("lite"), &(&1.key == "aqua"))
    assert Nav.href(aqua, "home") == "/a/home/aqua"

    # A bare path decides the same way — the palette and an intent hand
    # one in — and a query string does not change the answer.
    assert Nav.href("/aqua", "home") == "/a/home/aqua"
    assert Nav.href("/executions?id=exec_1", "home") == "/a/home/executions?id=exec_1"

    assert Nav.href("/?publisher=p&tincture_name=n", "home") ==
             "/a/home/?publisher=p&tincture_name=n"

    refute Enum.any?(Nav.items("dev"), &(&1.key == "chat"))
  end

  # The one place a navigate the assistant proposes meets the router: a
  # page the console serves passes, with its parameters; a redirect stub
  # and a path no route matches do not.
  test "a navigate lands on a page the router serves: every nav item, a record's page, no stub" do
    focus = "/a/:athanor"

    stubs =
      for %{path: path, metadata: %{phoenix_live_view: live}} <- Cyfr.Boundaries.routes(),
          is_tuple(live),
          live |> elem(0) |> Atom.to_string() |> String.ends_with?("RedirectLive"),
          do: String.replace(path, ":athanor", "home")

    assert "/chat" in stubs

    for stub <- stubs do
      refute Nav.page?(stub), "#{stub} forwards elsewhere and must not be a navigate target"
    end

    assert Nav.page?(focus |> String.replace(":athanor", "home"))

    for mode <- ~w(dev lite), item <- Nav.items(mode, true) do
      assert Nav.page?(Nav.href(item, "home")),
             "#{mode} nav offers #{item.path}, the router does not"
    end

    assert Nav.page?(Nav.href("/executions?id=exec_a", "home"))
    assert Nav.page?(Nav.href("/aqua#aqua-programs", "home"))
    assert Nav.page?(Nav.href("/compendium/r:local.weather:1.0.0", "home"))
    refute Nav.page?(Nav.href("/etc/passwd", "home"))
    refute Nav.page?(Nav.href("/compendium/not/a/page", "home"))
    refute Nav.page?(Nav.href("/entries", "home"))
    refute Nav.page?(Nav.href("/entries/r:local.weather:1.0.0", "home"))
  end
end
