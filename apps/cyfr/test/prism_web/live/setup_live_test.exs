# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SetupLiveTest do
  @moduledoc """
  `/setup`: the setup link's token, handed over from the fragment, opens
  the page while it is the CYFR's current token and unspent, whether
  people are here or not: "Sign in with your account" and "Create your
  account" each send the browser to the account pages with a sign-in
  request holding the token's digest, and a browser signed in here is
  offered "Become an administrator", which signs in the same way. On a
  CYFR that has people it says the CYFR is set up and the link makes one
  more administrator. A token that is not this CYFR's current one, or one
  spent, goes to `/`. The page says none of the words the vocabulary rule
  keeps from a person.
  """
  use PrismWeb.ConnCase, async: false

  import PrismWeb.Vocabulary, only: [refute_vocabulary: 1]

  alias Sanctum.Test.DirectoryServer

  @token String.duplicate("5e", 32)

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)
    Cyfr.Test.SanctumValues.setup_token!(@token)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, "https://dir.example")
    Arca.Repo.delete_all(Arca.Schemas.User)
    :ok
  end

  test "the token opens both ways to the account pages, each holding it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/setup")
    html = render_hook(view, "account_token", %{"token" => @token})

    assert html =~ "This link makes your account this CYFR&#39;s administrator."
    assert html =~ "Sign in with your account"
    assert html =~ "Create your account"
    refute html =~ "Become an administrator"

    assert view |> element(~s([data-test="account-host"])) |> render() =~
             "Your account lives at dir.example. These buttons take you there and bring you back here."

    refute_vocabulary(html)

    view |> element(~s([data-test="setup-sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: sign})
    assert String.starts_with?(sign, "https://dir.example/account/sign#")

    view |> element(~s([data-test="setup-create"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: new})
    assert String.starts_with?(new, "https://dir.example/account/new#name=&request=")
  end

  test "Create your account offers no name, so the first person's answer asks the registry for the account's name by its identifier and records none while it holds none",
       %{conn: conn} do
    tls = DirectoryServer.tls()
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
    Sanctum.Test.RegistryStub.handles!(%{}, dir.url)

    # One browser across the setup page and the sign-in page: the forgery
    # token its session holds binds the request to it.
    conn =
      Plug.Test.init_test_session(conn, %{
        "_csrf_token" => Base.url_encode64(:crypto.strong_rand_bytes(18))
      })

    {:ok, view, _html} = live(conn, ~p"/setup")
    render_hook(view, "account_token", %{"token" => @token})
    view |> element(~s([data-test="setup-create"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    assert [_page, fragment] = String.split(url, "#name=&request=", parts: 2)

    account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
    {:ok, map} = Prima.SignIn.parse_fragment(fragment)
    {:ok, request} = Prima.SignIn.decode(map)

    answer =
      request
      |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
      |> Prima.SignIn.fragment()

    {:ok, login, _html} = live(conn, ~p"/login")
    # The answer is checked off the event; the page redirects once it is.
    render_hook(login, "account_answer", %{"answer" => answer})
    assert {"/auth/passkey/complete/" <> _ticket, _flash} = assert_redirect(login, 5_000)

    assert {:ok, %{namespace: nil}} =
             Sanctum.Tenancy.Users.get_by_identifier(
               Arca.Test.SuiteBoot.instance(),
               account.identifier
             )

    assert_received {:registry_request, %{path: "/v1/identities/" <> rest}}
    assert rest == account.identifier <> "/handle"
    refute_received {:registry_request, %{path: "/v1/handles/" <> _}}
  end

  # "/" is the way on for whoever holds it: the sign-in page, or on a CYFR
  # not set up, where its setup link comes from.
  @dead %{"error" => "This setup link no longer works: it was used, or a newer one replaced it."}

  test "a token that is not this CYFR's goes to /, saying that the link is dead", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/setup")
    render_hook(view, "account_token", %{"token" => String.duplicate("00", 32)})
    assert assert_redirect(view, ~p"/") == @dead
  end

  test "a spent token goes to /, saying the same", %{conn: conn} do
    {:ok, :ok} = Arca.Repo.transaction(fn -> Arca.InstallationClaims.spend_current!() end)
    {:ok, view, _html} = live(conn, ~p"/setup")
    render_hook(view, "account_token", %{"token" => @token})
    assert assert_redirect(view, ~p"/") == @dead
  end

  # Another link pasted into the tab changes only the address's fragment,
  # so nothing loads again and the script hands the page its token.
  test "an old link pasted into the tab that shows the new one is said to be dead", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/setup")
    render_hook(view, "account_token", %{"token" => @token})
    assert has_element?(view, ~s([data-test="setup-sign-in"]))

    render_hook(view, "account_token", %{"token" => String.duplicate("00", 32)})
    assert assert_redirect(view, ~p"/") == @dead
  end

  test "a token that cannot be read now leaves no earlier one's way in standing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/setup")
    render_hook(view, "account_token", %{"token" => @token})
    Arca.Repo.query!("ALTER TABLE server_meta RENAME TO server_meta_unavailable")

    try do
      render_hook(view, "account_token", %{"token" => @token})
      assert has_element?(view, ~s([data-test="setup-error"]))
      refute has_element?(view, ~s([data-test="setup-sign-in"]))
      refute has_element?(view, ~s([data-test="setup-create"]))
    after
      Arca.Repo.query!("ALTER TABLE server_meta_unavailable RENAME TO server_meta")
    end
  end

  # The page was open when a newer link replaced its own: the person signs
  # at the account pages and is refused where they come back, on a CYFR
  # that nobody can sign in to yet.
  test "a person whose link was replaced while they signed in is told to ask for the new one",
       %{conn: conn} do
    tls = DirectoryServer.tls()
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)

    conn =
      Plug.Test.init_test_session(conn, %{
        "_csrf_token" => Base.url_encode64(:crypto.strong_rand_bytes(18))
      })

    {:ok, view, _html} = live(conn, ~p"/setup")
    render_hook(view, "account_token", %{"token" => @token})
    view |> element(~s([data-test="setup-sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    Cyfr.Test.SanctumValues.setup_token!(String.duplicate("6f", 32))

    account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
    {:ok, map} = url |> URI.parse() |> Map.fetch!(:fragment) |> Prima.SignIn.parse_fragment()
    {:ok, request} = Prima.SignIn.decode(map)

    answer =
      request
      |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
      |> Prima.SignIn.fragment()

    {:ok, login, _html} = live(conn, ~p"/login")
    render_hook(login, "account_answer", %{"answer" => answer})
    render_async(login, 5_000)

    assert login |> element(~s([data-test="sign-in-error"])) |> render() =~
             "If this CYFR is not set up yet, ask for its new link."

    assert has_element?(login, ~s([data-test="not-set-up"]))
  end

  test "an unspent token opens the page on a CYFR that has people, which says it is set up and the link makes one more administrator",
       %{conn: conn} do
    {_person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    {:ok, view, _html} = live(conn, ~p"/setup")
    html = render_hook(view, "account_token", %{"token" => @token})
    assert html =~ "Sign in with your account"
    assert html =~ "Create your account"

    assert has_element?(view, "h1", "Become an administrator")
    refute has_element?(view, "h1", "Set up CYFR")

    assert has_element?(
             view,
             ~s([data-test="setup-set-up"]),
             "This CYFR is already set up. This link makes your account one of its administrators."
           )

    refute html =~ "This link makes your account this CYFR&#39;s administrator."
    refute_vocabulary(html)
  end

  test "a browser signed in here is offered the one step, which signs in under the token",
       %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {:ok, view, _html} = live(conn, ~p"/setup")
    html = render_hook(view, "account_token", %{"token" => @token})

    assert has_element?(view, ~s([data-test="setup-become"]), "Become an administrator")
    refute html =~ "Create your account"
    refute_vocabulary(html)

    # One button, and the sentence over it says one.
    assert view |> element(~s([data-test="account-host"])) |> render() =~
             "Your account lives at dir.example. This button takes you there and brings you back here."

    view |> element(~s([data-test="setup-become"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: sign})
    assert String.starts_with?(sign, "https://dir.example/account/sign#")
  end
end
