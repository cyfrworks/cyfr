# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.NavTest do
  use ExUnit.Case, async: true

  alias PrismWeb.Nav

  test "one mode: everybody is offered the Developer pages, in the group before About" do
    titles = fn administrator? -> administrator? |> Nav.sections() |> Enum.map(&elem(&1, 0)) end

    assert titles.(false) == ["You", "Connections", "Developer", "About"]
    assert titles.(true) == ["You", "Connections", "This CYFR", "Developer", "About"]

    {"Developer", developer} = List.keyfind(Nav.sections(false), "Developer", 0)

    assert Enum.map(developer, & &1.key) ==
             ~w(activities executions enforcements compendium builds registry reports)
  end

  test "the administrators' pages are offered to an administrator alone" do
    assert Enum.map(Nav.items(true), & &1.key) -- Enum.map(Nav.items(), & &1.key) ==
             ~w(people platform memory setup)
  end

  test "Settings alone is a page of no group; Aqua's is the first" do
    for administrator? <- [false, true] do
      listed = for {_title, items} <- Nav.sections(administrator?), item <- items, do: item.key

      keys = Enum.map(Nav.items(administrator?), & &1.key)
      assert keys -- listed == ~w(settings)
      assert hd(listed) == "aqua"
    end

    assert Nav.first().key == "aqua"
    assert Nav.shown?("/aqua")
  end

  test "a person is shown the pages, a record under one and the desktop, and nothing else" do
    assert Nav.shown?("/vault")
    refute Nav.shown?("/settings/people")
    refute Nav.shown?("/settings/people#allowlist")
    assert Nav.shown?("/settings/people", true)
    assert Nav.shown?("/schedules/sched_abc?tab=runs")
    assert Nav.shown?("/executions")
    assert Nav.shown?("/api-keys")
    assert Nav.shown?("/executions/exec_abc")

    assert Nav.shown?("/")
    assert Nav.shown?("/?publisher=acme&tincture_name=widget")
    refute Nav.shown?("/tinctures")
    refute Nav.shown?("/canvas")
    refute Nav.shown?("/chat")
  end

  test "an id spells its key with hyphens" do
    assert Nav.dom_id("settings-icon", "api_keys") == "settings-icon-api-keys"
  end

  # A setting opens its page at the setting's place: the page's own path,
  # then a fragment or a query the router still serves the page at.
  test "every setting a page holds opens that page" do
    settings =
      for item <- Nav.items(true), setting <- Map.get(item, :settings, []), do: {item, setting}

    assert {"preferences", "Dock"} in Enum.map(settings, fn {item, s} -> {item.key, s.label} end)

    for {item, setting} <- settings do
      assert String.starts_with?(setting.at, ["#", "?"]), setting.label
      assert Nav.page?(Nav.href(item.path <> setting.at, "home")), setting.label
    end
  end

  test "a key leads to one place, a page or a part of one, for a person shown it" do
    for administrator? <- [false, true],
        item <- Nav.items(administrator?),
        do: assert(Nav.address(item.key, administrator?) == item.path)

    assert Nav.address("aqua_tools") == "/aqua#aqua-permissions"
    assert Nav.address("people") == nil
    assert Nav.address("no_such_page") == nil

    parts = for item <- Nav.items(true), %{key: key} <- item[:settings] || [], do: key
    keys = Enum.map(Nav.items(true), & &1.key) ++ parts
    assert keys == Enum.uniq(keys)
  end

  # Search finds a setting by its key, at its part of the Platform page.
  test "every platform setting's key is a word of its part of the Platform page" do
    %{settings: parts} = Enum.find(Nav.items(true), &(&1.key == "platform"))

    for entry <- Cyfr.Platform.Settings.Roster.entries() do
      part = Enum.find(parts, &(&1.at == "#settings-#{entry.group}"))
      assert part, "Platform has no place for the part #{entry.group}"
      assert entry.key in part.words, "#{entry.key} is not found at #{part.label}"
    end
  end

  test "every nav destination is a routed page" do
    # Settings' icons and the palette derive from Nav; a nav
    # item whose path the router does not serve is a dead link on
    # both. An administrator's is the full set.
    route_paths =
      Cyfr.Boundaries.routes()
      |> Enum.map(& &1.path)
      |> MapSet.new()

    for item <- Nav.items(true) do
      expected = "/a/:athanor" <> item.path

      assert MapSet.member?(route_paths, expected),
             "nav item #{item.key} points at #{item.path}, but no route serves #{expected}"
    end
  end

  test "every link is focused on the athanor, a bare path and a query string alike" do
    aqua = Enum.find(Nav.items(), &(&1.key == "aqua"))
    assert Nav.href(aqua, "home") == "/a/home/aqua"

    # A bare path decides the same way — the palette and an intent hand
    # one in — and a query string does not change the answer.
    assert Nav.href("/aqua", "home") == "/a/home/aqua"
    assert Nav.href("/executions?id=exec_1", "home") == "/a/home/executions?id=exec_1"

    assert Nav.href("/?publisher=p&tincture_name=n", "home") ==
             "/a/home/?publisher=p&tincture_name=n"

    refute Enum.any?(Nav.items(), &(&1.key == "chat"))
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

    for item <- Nav.items(true) do
      assert Nav.page?(Nav.href(item, "home")), "nav offers #{item.path}, the router does not"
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
