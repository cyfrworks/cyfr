# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.BrowserLogoutTest do
  @moduledoc """
  The browser's sign-out (`PrismWeb.AuthController.browser_logout/2`),
  posted as a browser posts it: with the session cookie a signed-in page
  set and the forgery token that page carries.

  When the store deletes the session the cookie names, the answer is the
  signed-out redirect, and the cookie the browser held is refused
  afterwards; the same cookie signed out again is redirected again. When
  the store cannot delete it, the answer is `503` with no redirect, and
  that same cookie still signs the browser in, so the sign-out can be
  sent again. A sign-out with no session redirects and retires nothing,
  and so does one at the server's other address than the session's.
  """

  # Installs a trigger on the sessions table, which is schema state every
  # concurrent sandbox would see.
  use CyfrWeb.ConnCase, async: false

  @cookie "_cyfr_key"

  # A signed-in browser: the cookie the first page under a new session of
  # the test athanor's person set, and the forgery token that page
  # carries.
  defp signed_in!(conn) do
    person = Sanctum.TestContext.owner!()

    {:ok, %{token: token}} =
      Sanctum.TestContext.create_session(
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: person.id,
          provider: "local",
          athanor_id: Sanctum.TestContext.athanor_id(),
          permissions: Sanctum.Context.person_permissions(),
          auth_method: :session,
          via: :screen
        )
      )

    page =
      conn
      |> Plug.Test.init_test_session(%{
        CyfrWeb.SignInResponse.session_key() => token,
        "instance" => Arca.Test.SuiteBoot.instance_id()
      })
      |> get(~p"/")

    html = html_response(page, 200)
    [_, csrf] = Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html)
    %{cookie: page.resp_cookies[@cookie].value, csrf: csrf, token: token}
  end

  defp with_cookie(conn, cookie), do: put_req_cookie(conn, @cookie, cookie)

  defp sign_out(conn, %{cookie: cookie, csrf: csrf}) do
    conn
    |> with_cookie(cookie)
    |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)
    |> post(~p"/auth/logout", %{"_csrf_token" => csrf})
  end

  # Whether the cookie still signs a browser in: `/` serves the desktop to
  # a session that stands and sends anyone else to the sign-in page.
  defp signs_in?(cookie) do
    case build_conn() |> with_cookie(cookie) |> get(~p"/") do
      %{status: 200} -> true
      %{status: 302} = conn -> refute_redirect_to_sign_in(conn)
    end
  end

  defp refute_redirect_to_sign_in(conn) do
    assert redirected_to(conn) =~ "/login"
    false
  end

  # The store refuses to delete the row of `token`'s session, and only
  # that row; sandbox rollback removes the trigger if the test fails
  # before `allow_deletes/0`.
  defp refuse_delete(token) do
    hash = Base.encode16(Sanctum.Session.token_hash(token), case: :lower)

    Arca.Repo.query!("""
    CREATE TRIGGER refuse_logout BEFORE DELETE ON sessions WHEN OLD.token_hash = X'#{hash}'
    BEGIN SELECT RAISE(ABORT, 'test session delete refused'); END
    """)
  end

  defp allow_deletes, do: Arca.Repo.query!("DROP TRIGGER refuse_logout")

  test "a failed delete answers 503 and keeps the session; the retry retires it",
       %{conn: conn} do
    browser = signed_in!(conn)
    assert signs_in?(browser.cookie)

    refuse_delete(browser.token)
    failed = sign_out(conn, browser)

    assert failed.status == 503
    assert get_resp_header(failed, "location") == []
    assert failed.resp_body =~ "still signed in"

    # What the browser holds after that answer: the cookie it set, if any,
    # or none if it dropped it; the page and the retry go with that.
    held = carried(failed, browser.cookie)

    allow_deletes()
    assert held && signs_in?(held)

    retired = sign_out(conn, %{browser | cookie: held})

    assert redirected_to(retired) == "/login?error=signed_out"
    refute signs_in?(browser.cookie)
  end

  # The session cookie a browser holds after `answer`, which held `cookie`
  # before it: the one the answer set, nil when the answer dropped it, and
  # `cookie` when the answer left it alone.
  defp carried(answer, cookie) do
    case answer.resp_cookies[@cookie] do
      nil -> cookie
      %{max_age: 0} -> nil
      %{value: value} -> value
    end
  end

  test "the same cookie signed out again lands signed out again",
       %{conn: conn} do
    browser = signed_in!(conn)

    first = sign_out(conn, browser)
    assert redirected_to(first) == "/login?error=signed_out"
    refute signs_in?(browser.cookie)

    again = sign_out(conn, browser)
    assert redirected_to(again) == "/login?error=signed_out"
    refute signs_in?(browser.cookie)
  end

  test "a sign-out at the other address lands signed out there and leaves the session standing",
       %{conn: conn} do
    Cyfr.Test.Instances.route_hosts!()
    Cyfr.Test.SanctumValues.browser!({:proxy, Cyfr.Test.Instances.origin(:a)})
    browser = signed_in!(conn)

    elsewhere = sign_out(CyfrWeb.ConnCase.at(build_conn(), :a), browser)

    assert redirected_to(elsewhere) == "/login?error=signed_out"
    assert signs_in?(browser.cookie)
  end

  test "a cookie another CYFR issued signs out nothing here and is dropped",
       %{conn: conn} do
    browser = signed_in!(conn)

    # The same token under another CYFR's issuer: this CYFR's file holds
    # its session, and still the cookie names none here.
    page =
      build_conn()
      |> Plug.Test.init_test_session(%{
        CyfrWeb.SignInResponse.session_key() => browser.token,
        "instance" => Prima.Instance.new_id()
      })
      |> get(~p"/login")

    [_, csrf] = Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(page, 200))
    foreign = page.resp_cookies[@cookie].value

    signed_out = sign_out(conn, %{cookie: foreign, csrf: csrf})

    assert redirected_to(signed_out) == "/login?error=signed_out"
    assert carried(signed_out, foreign) == nil
    assert signs_in?(browser.cookie)
  end

  test "a sign-out with no session lands signed out and retires nothing",
       %{conn: conn} do
    browser = signed_in!(conn)
    page = build_conn() |> Plug.Test.init_test_session(%{}) |> get(~p"/login")
    [_, csrf] = Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(page, 200))

    signed_out = sign_out(conn, %{cookie: page.resp_cookies[@cookie].value, csrf: csrf})

    assert redirected_to(signed_out) == "/login?error=signed_out"
    assert signs_in?(browser.cookie)
  end
end
