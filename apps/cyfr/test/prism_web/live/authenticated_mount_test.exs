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

    {view, _html} = mount_athanor(conn, "/settings")
    assert has_element?(view, "#settings-person", "@" <> user.namespace)

    {account, _html} = mount_athanor(conn, "/settings/account")
    assert render(account) =~ user.email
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

  test "lite shows no Developer icon and no live indicators; dev shows both", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    # Lite is the default for a person who is not the administrator.
    {view, html} = mount_athanor(conn, "/settings")
    bar = find_live_child(view, "topbar")

    for key <- ~w(vault schedules webhooks api-keys programs),
        do: assert(has_element?(view, "#settings-icon-" <> key), key)

    for key <- ~w(executions enforcements builds registry),
        do: refute(has_element?(view, "#settings-icon-" <> key), key)

    refute html =~ ">Tinctures<"
    refute render(bar) =~ ~s(id="live-indicators")
    assert has_element?(bar, "#open-settings")
    assert has_element?(bar, "#open-palette")

    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    {view, _html} = mount_athanor(conn, "/settings")

    for key <- ~w(vault webhooks executions enforcements builds registry),
        do: assert(has_element?(view, "#settings-icon-" <> key), key)

    assert render(find_live_child(view, "topbar")) =~ ~s(id="live-indicators")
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
