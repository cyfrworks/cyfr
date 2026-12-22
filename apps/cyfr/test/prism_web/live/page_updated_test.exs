# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.PageUpdatedTest do
  @moduledoc """
  A page left open across an update says so, with one way to load it
  afresh: it joins again naming the script and the styling it loaded, and
  is told when either is not this release's. A page that holds this
  release's own is told nothing.
  """

  use PrismWeb.ConnCase, async: true

  @own ["/assets/app-suite.css", "/assets/app-suite.js"]
  @older_script ["/assets/app-suite.css", "/assets/app-older.js"]
  @older_styling ["/assets/app-older.css", "/assets/app-suite.js"]

  # The page at `path` as it stands once it has joined holding `loaded`.
  defp joined(conn, path, loaded) do
    held = Enum.map(loaded, &("http://www.example.com" <> &1 <> "?vsn=d"))
    {:ok, view, _html} = conn |> put_connect_params(%{"_track_static" => held}) |> live(path)
    view
  end

  defp told(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-test="updated"]))
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  # Reload is a link to the page's own address, so it needs nothing of the
  # older script the page runs.
  defp assert_told(view, path) do
    assert told(view) == ["CYFR was updated. Reload"], path
    assert has_element?(view, ~s([data-test="updated"] a[href=""]), "Reload"), path
  end

  test "the pages before a sign-in say it", %{conn: conn} do
    for path <- ~w(/login /setup /invite) do
      for older <- [@older_script, @older_styling],
          do: conn |> joined(path, older) |> assert_told(path)

      assert conn |> joined(path, @own) |> told() == [], path
    end
  end

  test "the canvas and the pages over it say it", %{conn: conn} do
    conn = log_in_user(conn, test_user())
    home = "/a/" <> Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

    for path <- [
          home | Enum.map(~w(/settings /settings/account /aqua /compendium), &(home <> &1))
        ] do
      for older <- [@older_script, @older_styling],
          do: conn |> joined(path, older) |> assert_told(path)

      assert conn |> joined(path, @own) |> told() == [], path
    end
  end
end
