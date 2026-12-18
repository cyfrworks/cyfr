# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.OneModeTest do
  @moduledoc """
  One screen: sign-in lands on the desktop, every Dashboard page draws over
  it as an overlay, the desktop is rendered beside the page by the session's
  root layout rather than routed, Settings' link stands at the strip's foot
  on every page, and no mode switch remains.
  """

  use PrismWeb.ConnCase, async: false

  alias Sanctum.Tenancy.Athanors

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, conn: conn, user: user, athanor: seated_athanor()}
  end

  defp route(athanor), do: Athanors.route_slug(athanor)

  # A control whose press pushes `show_canvas` to the desktop's own element.
  defp canvas_asked(control),
    do: ~s(#{control}[phx-click*='"show_canvas"'][phx-click*='"#shell-page"'])

  # The desktop's LiveView, as the session's root layout renders it beside
  # the page's: a root view of its own, its signed session on its container,
  # the shell inside it.
  defp desktop?(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("body > [data-phx-session]:not([data-phx-main]) > #shell")
    |> Enum.count() == 1
  end

  describe "the desktop" do
    test "sign-in lands on it: / is the desktop alone, the desktop beside it and no overlay",
         %{conn: conn, athanor: athanor} do
      for path <- ["/", "/a", "/a/#{route(athanor)}"] do
        {:ok, view, _html} = live(conn, path)
        assert view.module == PrismWeb.DesktopLive, path
        refute has_element?(view, "#settings-overlay"), path

        html = conn |> get(path) |> html_response(200)
        assert desktop?(html), path
      end
    end

    test "a Dashboard page draws over the desktop, with the way back to all of them and a close back to it",
         %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/vault")
      assert has_element?(view, "#settings-overlay")
      # The close asks the desktop for the canvas it shows
      # (`PrismWeb.ShellLive`'s `show_canvas`), whose thread's address the
      # page moves to.
      assert has_element?(view, canvas_asked("#settings-close"))

      # The whole list stands beside the page; on a screen that shows one of
      # the two, the bar's link leads back to it.
      assert has_element?(view, "#settings-list #settings-icon-vault[aria-current=page]")

      assert has_element?(
               view,
               ~s(#settings-all[href="/a/#{route(athanor)}/settings"]),
               "Settings"
             )

      html = conn |> get("/a/#{route(athanor)}/vault") |> html_response(200)
      assert desktop?(html)
    end

    test "no page has a mode switch, and the Settings link stands at the strip's foot on every page",
         %{conn: conn, athanor: athanor} do
      # The strip is the desktop's, which the root layout renders beside
      # every page: the page as it is served holds it.
      for path <- ["/vault", ""] do
        {view, _html} = mount_athanor(conn, path)
        refute has_element?(view, "#mode-switch"), path

        served =
          conn
          |> get("/a/#{route(athanor)}#{path}")
          |> html_response(200)
          |> LazyHTML.from_document()

        assert Enum.empty?(LazyHTML.query(served, "#mode-switch")), path

        assert served
               |> LazyHTML.query("#aqua-strip-foot #open-settings")
               |> LazyHTML.attribute("href") == ["/a/#{route(athanor)}/settings"],
               path
      end

      {desktop, _html} = mount_desktop(conn)
      strip = find_live_child(desktop, "aqua-panel")
      refute has_element?(strip, "#mode-switch")
      refute has_element?(strip, "[data-mode]")

      assert has_element?(
               strip,
               ~s(#aqua-strip-foot #open-settings[href="/a/#{route(athanor)}/settings"]),
               "Settings"
             )
    end

    test "the Canvas's old address is gone and the chat's forwards to the desktop",
         %{conn: conn, athanor: athanor} do
      assert get(conn, "/a/#{route(athanor)}/canvas").status == 404
      assert get(conn, "/a/#{route(athanor)}/tinctures").status == 404

      assert {:error, {:live_redirect, %{to: to}}} = live(conn, "/chat")
      assert to == "/a/#{route(athanor)}"

      assert {:error, {:live_redirect, %{to: ^to}}} = live(conn, "/chat?s=thread_x&c=y")
    end
  end

  describe "the desktop's left side" do
    test "is the one nested panel, the desktop's own",
         %{conn: conn} do
      {view, html} = mount_desktop(conn)

      refute find_live_child(view, "chat-overlay")
      assert find_live_child(view, "aqua-panel")
      assert html =~ ~s(phx-hook="ShellPage")
    end
  end

  describe "the nav" do
    test "names no chat, no Canvas and no Tinctures page; the desktop is shown" do
      for item <- PrismWeb.Nav.items(true) do
        refute item.key in ~w(chat canvas tinctures)
        refute item.path in ~w(/chat /canvas /tinctures)
      end

      assert PrismWeb.Nav.shown?("/?publisher=acme&tincture_name=widget")

      assert PrismWeb.Nav.href("/settings", "@alice") == "/a/@alice/settings"
      assert PrismWeb.Nav.page?("/a/@alice?publisher=acme&tincture_name=widget")
      refute PrismWeb.Nav.page?("/chat")
    end
  end
end
