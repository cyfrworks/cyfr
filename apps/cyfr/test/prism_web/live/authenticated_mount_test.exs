# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AuthenticatedMountTest do
  @moduledoc """
  The harness contract: a signed-in test user (their own athanor, a
  session) mounts an authenticated LiveView, with or without a publisher
  namespace.
  """

  use PrismWeb.ConnCase, async: false

  test "a signed-in user mounts /settings", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    {view, html} = mount_athanor(conn, "/settings")

    assert html =~ user.email
    assert render(view) =~ "Settings"
  end

  test "a mounted view lets go when the person's sessions are revoked", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/settings")

    {:ok, _} = Sanctum.Session.revoke_all_for_user(Arca.Test.SuiteBoot.instance(), user.user_id)
    assert_redirect(view, "/login")
  end

  test "no mounted socket keeps the raw session token in its assigns", %{conn: conn} do
    # `Phoenix.LiveView.Socket` derives Inspect with `:assigns` in the `only:`
    # list, so a crash in any LiveView prints them in the GenServer terminate
    # report — and `PrismWeb.LiveDefaults` exists precisely because a client
    # can name an event that crashes one. The HTTP plug stamps only
    # `Session.token_hash/1` for the same reason; the socket now matches.
    user = test_user()
    conn = log_in_user(conn, user)
    token = Plug.Conn.get_session(conn, CyfrWeb.SignInResponse.session_key())
    assert is_binary(token)

    {view, _html} = mount_athanor(conn, "/settings")

    for {name, assigns} <- [{"page", :sys.get_state(view.pid).socket.assigns}] do
      refute token in Map.values(assigns),
             "the #{name} socket holds the raw session token in assigns"
    end
  end

  test "an anonymous conn is redirected to /login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} =
             live(conn, athanor_path("/settings", "@nobody"))
  end

  test "a session without a publisher namespace mounts like any other", %{conn: conn} do
    conn = log_in_user(conn, test_user(), claim: false)

    assert {:ok, _view, html} = live(conn, athanor_path("/settings"))
    assert html =~ "Settings"
  end

  test "focus is the URL: a person mounts their own athanor, another person's and an unknown address are turned away",
       %{conn: conn} do
    conn = log_in_user(conn, test_user())

    # The person's own athanor is addressed as @<slug>.
    own = seated_athanor()
    assert "@" <> _ = Sanctum.Tenancy.Athanors.route_slug(own)

    {view, _html} = mount_athanor(conn, "/settings", own)
    assert render(view) =~ "Settings"

    theirs = Sanctum.Test.People.athanor!(test_user().user_id)

    assert {:error, {:redirect, %{to: "/"}}} = live(conn, athanor_path("/settings", theirs))
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, "/a/@no-such-athanor/settings")
  end

  test "the root lands on the desktop, on the session's athanor", %{conn: conn} do
    conn = log_in_user(conn, test_user())
    assert {:ok, view, _html} = live(conn, "/")
    assert view.module == PrismWeb.DesktopLive
    assert :sys.get_state(view.pid).socket.assigns.athanor.id == seated_athanor().id
  end

  test "lite mode hides the developer views and their words", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    # Lite is the default for a person who is not the administrator.
    {_view, html} = mount_athanor(conn, "/settings")
    refute html =~ "nav-executions"
    assert html =~ "drawer-nav-aqua"

    # Dev: the full sidebar in the runtime's vocabulary.
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, row} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    {view, _html} = mount_athanor(conn, "/settings")
    assert has_element?(view, "#nav-executions", "Executions")

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "lite"})

    {view, html} = mount_athanor(conn, "/settings")
    refute html =~ "nav-executions"
    assert html =~ "drawer-nav-api-keys"
    assert html =~ "drawer-nav-aqua"
    refute html =~ "nav-chat"
    refute has_element?(view, "#drawer", "Executions")
    refute html =~ ">Tinctures<"
  end

  test "lite is the drawer: no sidebar, no live indicators; dev keeps both",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    # Dev: the sidebar with every page (webhooks and enforcements included),
    # the live indicators, and the drawer for narrow screens.
    {view, html} = mount_athanor(conn, "/settings")
    assert html =~ ~s(id="nav-webhooks")
    assert html =~ ~s(id="nav-enforcements")
    assert has_element?(view, "#drawer #drawer-nav-executions")
    assert render(find_live_child(view, "topbar")) =~ ~s(id="live-indicators")

    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "lite"})

    # Lite: no sidebar link at all, the drawer holds the lite pages, and the
    # topbar carries no indicators — the drawer button is always shown.
    {view, html} = mount_athanor(conn, "/settings")
    refute html =~ ~s(id="nav-aqua")
    refute html =~ ~s(id="nav-webhooks")

    for key <-
          ~w(aqua vault schedules webhooks api-keys programs settings) do
      assert has_element?(view, "#drawer #drawer-nav-#{key}"), "lite drawer lacks #{key}"
    end

    for key <- ~w(executions enforcements builds registry) do
      refute has_element?(view, "#drawer #drawer-nav-#{key}"), "lite drawer shows #{key}"
    end

    bar = find_live_child(view, "topbar")
    refute render(bar) =~ ~s(id="live-indicators")
    assert has_element?(bar, "#open-drawer")
    assert has_element?(bar, "#open-palette")
    assert has_element?(view, "#drawer-search")
  end

  test "a signed-in page keeps the camera and microphone to itself and refuses screen capture",
       %{conn: conn} do
    page = conn |> log_in_user(test_user()) |> get(athanor_path("/settings"))

    assert page.status == 200

    assert get_resp_header(page, "permissions-policy") ==
             ["camera=(self), microphone=(self), display-capture=()"]
  end

  describe "a request a frame made" do
    # A sandboxed tincture frame may navigate itself to a Prism page, and
    # some browsers attach the session cookie: the page is refused before
    # the session is read.
    test "is refused with no page, a signed-in person's session notwithstanding",
         %{conn: conn} do
      conn = log_in_user(conn, test_user())
      path = athanor_path("/settings")

      framed = conn |> put_req_header("sec-fetch-dest", "iframe") |> get(path)

      assert framed.status == 403
      assert framed.halted
      refute framed.resp_body =~ "<html"
      assert get_resp_header(framed, "set-cookie") == []
      assert get_resp_header(framed, "location") == []

      page = get(conn, path)
      assert html_response(page, 200) =~ "Settings"

      # Nothing frames a Prism page, the shell included.
      [csp] = get_resp_header(page, "content-security-policy")
      assert csp =~ "frame-ancestors 'none'"
      assert csp =~ "frame-src 'self'"
      assert get_resp_header(page, "x-frame-options") == ["DENY"]
    end

    test "is refused before a stale or malformed session cookie is read" do
      for cookie <- ["_cyfr_key=not-a-signed-session", "_cyfr_key="] do
        framed =
          build_conn()
          |> put_req_header("cookie", cookie)
          |> put_req_header("sec-fetch-dest", "iframe")
          |> get("/")

        assert framed.status == 403
        assert get_resp_header(framed, "set-cookie") == []
      end
    end

    test "is refused on the sign-in pages and on an attachment", %{conn: conn} do
      conn = log_in_user(conn, test_user())

      for path <- [
            "/login",
            "/auth/passkey/complete/tkt_not_issued",
            athanor_path("/attachments/msg_1/file.png")
          ] do
        framed = conn |> put_req_header("sec-fetch-dest", "embed") |> get(path)
        assert framed.status == 403, "#{path} answered #{framed.status} to a frame"
      end
    end
  end
end
