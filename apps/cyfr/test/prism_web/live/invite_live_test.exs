# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.InviteLiveTest do
  @moduledoc """
  `/invite`: the link's code, handed over from the fragment, names who
  invited and until when, and "Sign in with your @name" and "Get
  your @name" each send the browser to the account pages with a sign-in
  request holding the code's hash, never the code; the new page is
  offered the name the invitation is for, and the page says only that
  account can use it; another account is refused and makes no one. A code that admits no one is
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
    # It is for @mira alone, and says so.
    assert has_element?(view, ~s([data-test="invite-for"]), "and only for @mira")

    refute view
           |> element(~s([data-test="invite-expires"]))
           |> render()
           |> String.replace(~r{<time [^>]*data-local.*?</time>}s, "") =~ "UTC"

    assert view |> element(~s([data-test="account-host"])) |> render() =~
             "These buttons take you to dir.example and back."

    refute_vocabulary(html)

    view |> element(~s([data-test="invite-create"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    assert String.starts_with?(url, "https://dir.example/account/new#name=mira&request=")
    refute url =~ code

    view |> element(~s([data-test="invite-sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: sign})
    assert String.starts_with?(sign, "https://dir.example/account/sign#")
  end

  describe "Get your @name" do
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
               path = Cyfr.Test.SignInAnswer.redirected!(login, answer)

      path
    end

    # Whoever comes in by a chat's link lands in that chat, open before
    # them: the sign-in's ticket names its page.
    test "a newcomer by a chat's link lands in that chat", %{conn: conn, admin: admin} do
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, thread} = Sanctum.SharedThreads.create(instance, admin.user_id, "Orders")
      {:ok, %{code: code}} = Sanctum.Invitations.create(admin, thread.id)
      conn = browser(conn)
      %{account: account, answer: answer} = made!(created(conn, code))

      "/auth/passkey/complete/" <> ticket = signed_in(conn, answer)

      {:ok, %{id: user_id}} =
        Sanctum.Tenancy.Users.get_by_identifier(instance, account.identifier)

      {:ok, athanor} = Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id)

      to =
        PrismWeb.DesktopLive.chat_path(Sanctum.Tenancy.Athanors.route_slug(athanor), thread.id)

      assert {:ok, %{to: ^to}} =
               Arca.Cache.get(PrismWeb.PasskeyController.ticket_key(instance, ticket))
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

    # The name binds: another account the registry does not name by it is
    # refused in words that say so, nobody is made and the invitation is
    # left for @mira.
    test "refuses another account than the one the registry names by it, and makes no one", %{
      conn: conn,
      code: code
    } do
      conn = browser(conn)
      %{account: account, dir: dir, answer: answer} = made!(created(conn, code))
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      Sanctum.Test.RegistryStub.handles!(%{"mira" => stranger.identifier}, dir.url)

      {:ok, login, _html} = live(conn, ~p"/login")
      render_hook(login, "account_answer", %{"answer" => answer})
      html = render_async(login, 15_000)

      assert html =~ Prima.Refusal.message({:invitation_for, "mira", {:another, nil}})

      assert {:error, :not_found} =
               Sanctum.Tenancy.Users.get_by_identifier(
                 Arca.Test.SuiteBoot.instance(),
                 account.identifier
               )

      assert {:ok, %{name: "mira"}} =
               Sanctum.Invitations.lookup(Arca.Test.SuiteBoot.instance(), code)
    end
  end

  # Another link pasted into the tab changes only the address's fragment,
  # which the page's script hands over again: the page answers for it.
  test "a code handed over after another is read anew, a valid one after a refused one and back",
       %{conn: conn, code: code} do
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => unknown()})
    assert has_element?(view, ~s([data-test="invite-refused"]))

    render_hook(view, "account_token", %{"token" => code})
    refute has_element?(view, ~s([data-test="invite-refused"]))
    assert has_element?(view, ~s([data-test="invite-from"]))

    for act <- ~w(invite-sign-in invite-create),
        do: assert(has_element?(view, ~s([data-test="#{act}"].min-h-12)))

    render_hook(view, "account_token", %{"token" => unknown()})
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

  # A code that reads and names no invitation.
  defp unknown, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  test "a link cut short, or with no code, says it is not whole; only a code that reads is " <>
         "called used, and that page's way on is for those already in",
       %{conn: conn, code: code} do
    {:ok, view, _html} = live(conn, ~p"/invite")

    for cut <- ["", String.slice(code, 0, 20)] do
      render_hook(view, "account_token", %{"token" => cut})

      assert view |> element(~s([data-test="invite-not-whole"])) |> render() =~
               "This link is not whole. Copy it again, all of it, from where it was sent to you."

      refute has_element?(view, ~s([data-test="invite-refused"]))
      refute render(view) =~ Prima.Refusal.message(:invitation_invalid)
    end

    render_hook(view, "account_token", %{"token" => unknown()})
    refute has_element?(view, ~s([data-test="invite-not-whole"]))

    assert has_element?(
             view,
             ~s([data-test="invite-refused"] a[href="/login"]),
             "Already in this CYFR? Sign in"
           )
  end

  # Somebody already here who opens a link, live or spent, is told so and
  # offered no sign-in: CYFR, or the chat it names where they sit.
  test "somebody already in reads that they are, with Open CYFR, or the chat the link names " <>
         "where they sit in it, live or spent, and is offered no sign-in",
       %{code: code, admin: admin} do
    instance = Arca.Test.SuiteBoot.instance()
    person = test_user()
    Sanctum.Test.People.admit!(person.user_id)
    signed_in = log_in_user(build_conn(), person)

    {:ok, view, _html} = live(signed_in, ~p"/invite")
    render_hook(view, "account_token", %{"token" => code})

    assert view |> element(~s([data-test="invite-member"])) |> render() =~
             "You are already in this CYFR."

    assert has_element?(view, ~s([data-test="invite-open"][href="/"]), "Open CYFR")
    refute has_element?(view, ~s([data-test="invite-sign-in"]))
    refute has_element?(view, ~s([data-test="invite-create"]))

    # A chat's link, cancelled, to somebody seated in the chat.
    {:ok, thread} = Sanctum.SharedThreads.create(instance, admin.user_id, "Orders")

    {:ok, _} =
      Arca.SharedThreadMembers.seat(
        Prima.Actor.system(instance),
        thread.id,
        person.user_id,
        admin.user_id
      )

    {:ok, %{code: chat, invitation: %{id: id}}} = Sanctum.Invitations.create(admin, thread.id)
    {:ok, _} = Sanctum.Invitations.revoke(admin, id)

    render_hook(view, "account_token", %{"token" => chat})
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get_by_owner(instance, person.user_id)
    to = PrismWeb.DesktopLive.chat_path(Sanctum.Tenancy.Athanors.route_slug(athanor), thread.id)
    assert has_element?(view, ~s([data-test="invite-open"][href="#{to}"]), "Open Orders")
    refute has_element?(view, ~s([data-test="invite-refused"]))
    refute render(view) =~ "Ask whoever invited you"
  end

  # Who is signed in is read at each code the page answers: a tab whose
  # session ended since its mount knows nothing of a chat.
  test "a tab whose session ended since it opened shows no chat a link names",
       %{admin: admin} do
    instance = Arca.Test.SuiteBoot.instance()
    person = test_user()
    Sanctum.Test.People.admit!(person.user_id)
    {:ok, view, _html} = live(log_in_user(build_conn(), person), ~p"/invite")

    {:ok, thread} = Sanctum.SharedThreads.create(instance, admin.user_id, "Private Orders")

    {:ok, _} =
      Arca.SharedThreadMembers.seat(
        Prima.Actor.system(instance),
        thread.id,
        person.user_id,
        admin.user_id
      )

    {:ok, %{code: code, invitation: %{id: id}}} = Sanctum.Invitations.create(admin, thread.id)
    {:ok, _} = Sanctum.Invitations.revoke(admin, id)
    {:ok, revoked} = Sanctum.Session.revoke_all_for_user(instance, person.user_id)
    assert revoked > 0

    render_hook(view, "account_token", %{"token" => code})
    refute render(view) =~ "Private Orders"
    refute has_element?(view, ~s([data-test="invite-member"]))
    assert has_element?(view, ~s([data-test="invite-refused"]))
  end

  test "a code that admits no one is one sentence", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/invite")
    render_hook(view, "account_token", %{"token" => unknown()})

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
