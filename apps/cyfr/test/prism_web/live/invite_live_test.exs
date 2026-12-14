# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.InviteLiveTest do
  @moduledoc """
  `/invite`: the link's code, handed over from the fragment, names who
  invited and until when, and "Sign in with your account" and "Create
  your account" each send the browser to the account pages with a sign-in
  request holding the code's hash, never the code; the new page is
  offered the name the invitation carries. A code that admits no one is
  one sentence. Each code handed over is read anew, and one that cannot
  be read now leaves no earlier invitation standing. Its expiry is shown
  in the reader's own zone. The page says none of the words the vocabulary rule keeps
  from a person.
  """
  use PrismWeb.ConnCase, async: false

  import PrismWeb.Vocabulary, only: [refute_vocabulary: 1]

  alias Sanctum.Test.DirectoryServer

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, "https://dir.example")

    {admin, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    {:ok, _row} = Sanctum.TestContext.ensure_platform(user.id)

    admin = %{admin | platform_admin: true}
    {:ok, %{code: code}} = Sanctum.Invitations.create(admin, nil, "mira")

    %{code: code, admin: admin}
  end

  test "names the invitation, and sends the browser to the account pages with its hash", %{
    conn: conn,
    code: code
  } do
    {:ok, view, _html} = live(conn, ~p"/invite")
    html = render_hook(view, "account_token", %{"token" => code})

    assert has_element?(view, ~s([data-test="invite-from"]))
    # Its expiry is a time the page's script shows in the reader's own
    # zone; UTC is only the element's text until the script runs.
    assert has_element?(view, ~s(#invite-expires[phx-hook="LocalTimes"] time[data-local]))

    refute view
           |> element(~s([data-test="invite-expires"]))
           |> render()
           |> String.replace(~r{<time [^>]*data-local.*?</time>}s, "") =~ "UTC"

    assert view |> element(~s([data-test="account-host"])) |> render() =~
             "Your account lives at dir.example. These buttons take you there and bring you back here."

    refute_vocabulary(html)

    view |> element(~s([data-test="invite-create"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    assert String.starts_with?(url, "https://dir.example/account/new#name=mira&request=")
    refute url =~ code

    view |> element(~s([data-test="invite-sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: sign})
    assert String.starts_with?(sign, "https://dir.example/account/sign#")
  end

  describe "Create your account" do
    # The account the newcomer makes at a scripted directory with a
    # passkey, and the answer the new page returns for the request in
    # `url`, as the account pages hand it to the sign-in page.
    defp made!(url) do
      dir = served!()
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      [_page, request] = String.split(url, "request=", parts: 2)
      {:ok, map} = Prima.SignIn.parse_fragment(request)
      {:ok, request} = Prima.SignIn.decode(map)
      answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))
      %{account: account, dir: dir, answer: Prima.SignIn.fragment(answer)}
    end

    defp served! do
      tls = DirectoryServer.tls()
      DirectoryServer.listen!()
      DirectoryServer.seam!(tls)
      dir = DirectoryServer.start!(tls)
      Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
      dir
    end

    # One browser across the invitation page and the sign-in page: the
    # forgery token its session holds binds the request to it.
    defp browser(conn) do
      csrf = Base.url_encode64(:crypto.strong_rand_bytes(18))
      Plug.Test.init_test_session(conn, %{"_csrf_token" => csrf})
    end

    defp created(conn, code) do
      {:ok, view, _html} = live(conn, ~p"/invite")
      render_hook(view, "account_token", %{"token" => code})
      view |> element(~s([data-test="invite-create"])) |> render_click()
      assert_push_event(view, "account:hop", %{url: url})
      url
    end

    defp signed_in(conn, answer) do
      {:ok, login, _html} = live(conn, ~p"/login")
      # The answer is checked off the event; the page redirects once it is.
      assert "/auth/passkey/complete/" <> _ticket =
               Cyfr.Test.SignInAnswer.redirected!(login, answer)
    end

    test "records the offered name once the registry says the new account holds it", %{
      conn: conn,
      code: code
    } do
      conn = browser(conn)
      %{account: account, dir: dir, answer: answer} = made!(created(conn, code))
      Sanctum.Test.RegistryStub.handles!(%{"mira" => account.identifier}, dir.url)

      signed_in(conn, answer)

      assert {:ok, %{namespace: "mira"}} =
               Sanctum.Tenancy.Users.get_by_identifier(
                 Arca.Test.SuiteBoot.instance(),
                 account.identifier
               )
    end

    test "records nothing when the registry names another account by the offered name", %{
      conn: conn,
      code: code
    } do
      conn = browser(conn)
      %{account: account, dir: dir, answer: answer} = made!(created(conn, code))
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      Sanctum.Test.RegistryStub.handles!(%{"mira" => stranger.identifier}, dir.url)

      signed_in(conn, answer)

      assert {:ok, %{namespace: nil}} =
               Sanctum.Tenancy.Users.get_by_identifier(
                 Arca.Test.SuiteBoot.instance(),
                 account.identifier
               )
    end
  end

  # Another link pasted into the tab changes only the address's fragment,
  # which the page's script hands over again: the page answers for it.
  test "a code handed over after another is read anew, a valid one after a refused one and back",
       %{conn: conn, code: code} do
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => "unknown"})
    assert has_element?(view, ~s([data-test="invite-refused"]))

    render_hook(view, "account_token", %{"token" => code})
    refute has_element?(view, ~s([data-test="invite-refused"]))
    assert has_element?(view, ~s([data-test="invite-from"]))
    assert has_element?(view, ~s([data-test="invite-sign-in"]))

    render_hook(view, "account_token", %{"token" => "unknown"})
    assert has_element?(view, ~s([data-test="invite-refused"]))
    refute has_element?(view, ~s([data-test="invite-sign-in"]))
  end

  # A later code the page cannot read now leaves the earlier one's
  # invitation off the page: it says why, and offers nothing.
  test "a code that cannot be read now leaves no earlier invitation standing",
       %{conn: conn, code: code} do
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => code})
    assert has_element?(view, ~s([data-test="invite-sign-in"]))

    Arca.Repo.query!("ALTER TABLE invitations RENAME TO invitations_unavailable")

    try do
      render_hook(view, "account_token", %{"token" => code})
      assert has_element?(view, ~s([data-test="invite-error"]))
      refute has_element?(view, ~s([data-test="invite-from"]))
      refute has_element?(view, ~s([data-test="invite-sign-in"]))
      refute has_element?(view, ~s([data-test="invite-create"]))
    after
      Arca.Repo.query!("ALTER TABLE invitations_unavailable RENAME TO invitations")
    end
  end

  test "a code that admits no one is one sentence", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => "unknown"})

    assert has_element?(view, ~s([data-test="invite-refused"]))
    assert render(view) =~ Prima.Refusal.message(:invitation_invalid)
  end

  # The heading is true for whatever the link turns out to be: an
  # invitation that still admits says you are invited, a revoked one
  # never does.
  test "a revoked invitation's page is not headed as an invitation that admits",
       %{conn: conn, admin: admin} do
    {:ok, %{code: code, invitation: %{id: id}}} = Sanctum.Invitations.create(admin, nil, "vic")
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => code})

    assert view |> element(~s([data-test="invite-heading"])) |> render() =~
             "You are invited to CYFR"

    {:ok, _revoked} = Sanctum.Invitations.revoke(admin, id)
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => code})

    assert has_element?(view, ~s([data-test="invite-refused"]))
    heading = view |> element(~s([data-test="invite-heading"])) |> render()
    assert heading =~ "An invitation to CYFR"
    refute render(view) =~ "invited to CYFR"
  end
end
