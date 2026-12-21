# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LoginLiveTest do
  @moduledoc """
  The sign-in page and the return. "Sign in with your @name" mints a
  request bound to this browser and sends the browser to the account
  pages' sign page with it; the account pages' answer, handed over from
  the fragment, signs the person in through a one-time ticket bound to
  this browser. An answer the page cannot take signs no one in and says
  so; a CYFR with no person offers only the way to set up. The page says
  none of the words the vocabulary rule keeps from a person.
  """
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import PrismWeb.Vocabulary, only: [refute_vocabulary: 1]

  alias Sanctum.Test.DirectoryServer

  @token String.duplicate("5e", 32)

  # How long a test waits for the registry's answer to reach the page,
  # which comes after the event has answered.
  @answered_ms 5_000

  # The browser gives up on a pushed event it waits on for 30 seconds and
  # reloads (the shipped script's push timeout); a test stands that wait
  # in with this one.
  @push_timeout_ms 1_000

  setup_all do
    %{tls: DirectoryServer.tls()}
  end

  setup %{tls: tls} do
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
    Cyfr.Test.SanctumValues.setup_token!(@token)
    Arca.Repo.delete_all(Arca.Schemas.User)
    %{dir: dir}
  end

  # An account at the scripted directory with a passkey, and the CYFR's
  # first person by it, admitted under the setup token.
  defp first!(dir) do
    account = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
    binding = {:browser, "first-browser"}

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(Arca.Test.SuiteBoot.instance(), :sign_in, binding,
        admission: {:setup, @token},
        entry: :loopback
      )

    answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))

    {:ok, %{user: user, session_token: token}} =
      Sanctum.SignIn.answer(Arca.Test.SuiteBoot.instance(), answer, binding, entry: :loopback)

    %{account: account, user: user, session_token: token}
  end

  # A browser holding `token`'s session, as its cookie carries it.
  defp with_session(conn, token),
    do:
      Plug.Test.init_test_session(conn, %{
        to_string(CyfrWeb.SignInResponse.session_key()) => token,
        "instance" => Arca.Test.SuiteBoot.instance_id()
      })

  # The answer `account`'s passkey gives `request`, as the account pages
  # hand it to the page.
  defp answer_of(request, account),
    do:
      request
      |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
      |> Prima.SignIn.fragment()

  defp passkey!(account, dir), do: DirectoryServer.add_passkey!(dir.dir, account)

  test "a CYFR with no person offers only the way to set up", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/login")

    assert has_element?(view, ~s([data-test="not-set-up"]))
    # A person at the address alone learns where the setup link is printed.
    assert view |> element(~s([data-test="setup-link-where"])) |> render() =~
             ~r/On the computer that runs CYFR, <code[^>]*>cyfr up<\/code>\s+prints the link;/

    # Over SSH that link is held back, so the page says what gets a person in.
    over_ssh = view |> element(~s([data-test="setup-over-ssh"])) |> render()
    assert over_ssh =~ "prints a link for the CYFR app alone"
    # `cyfr access` asks which way, starts it and prints the link.
    assert over_ssh =~ ~r/<code[^>]*>cyfr access<\/code>\s+asks which way you want, starts it/

    refute has_element?(view, ~s([data-test="sign-in"]))
    refute_vocabulary(html)
  end

  # A first person's sign-in comes back to this page before the CYFR has a
  # person: while its answer is checked the page says only that, so a good
  # sign-in never reads "not set up".
  test "at a CYFR with no person, an answer's check stands alone", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/login")

    checking = render_hook(view, "account_answer", %{"answer" => "not-an-answer"})
    assert checking =~ "Checking what you signed."
    refute checking =~ "This CYFR is not set up yet"
  end

  # A refusal there says why, and the way to set up is drawn again.
  test "at a CYFR with no person, a refused answer says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/login")

    render_hook(view, "account_answer", %{"answer" => "not-an-answer"})
    render_async(view, @answered_ms)
    assert view |> element(~s([data-test="sign-in-error"])) |> render() =~ "nobody was signed in"
    assert has_element?(view, ~s([data-test="not-set-up"]))
    refute has_element?(view, ~s([data-test="sign-in"]))
  end

  # The page as first drawn is all a browser shows when its live connection
  # never opens: it carries the notice hidden, which LiveView's client
  # shows when the connection drops or fails and hides once it connects.
  test "the sign-in page says it could not connect to CYFR when its live connection fails",
       %{conn: conn} do
    html = conn |> get(~p"/login") |> html_response(200)

    [notice] =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query(~s([data-test="connection-lost"]))
      |> Enum.to_list()

    assert LazyHTML.attribute(notice, "hidden") == [""]
    assert notice |> LazyHTML.attribute("role") == ["alert"]

    assert notice |> LazyHTML.attribute("phx-disconnected") |> hd() |> Jason.decode!() ==
             [["remove_attr", %{"attr" => "hidden"}]]

    assert notice |> LazyHTML.attribute("phx-connected") |> hd() |> Jason.decode!() ==
             [["set_attr", %{"attr" => ["hidden", ""]}]]

    assert notice |> LazyHTML.text() |> String.trim() ==
             "This page could not connect to CYFR, so nothing on it works until it does; it keeps trying."

    refute_vocabulary(html)
  end

  test "the one button sends the browser to the account pages with a request bound to it", %{
    conn: conn,
    dir: dir
  } do
    first!(dir)
    {:ok, view, html} = live(conn, ~p"/login")
    assert html =~ "Sign in with your @name"
    refute_vocabulary(html)

    for act <- ~w(sign-in create-account),
        do: assert(has_element?(view, ~s([data-test="#{act}"].min-h-12)))

    view |> element(~s([data-test="sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})

    assert String.starts_with?(url, dir.url <> "/account/sign#")
    [_page, fragment] = String.split(url, "#", parts: 2)

    assert {:ok, %{"purpose" => "sign_in", "return" => return}} =
             Prima.SignIn.parse_fragment(fragment)

    assert String.ends_with?(return, "/login")
  end

  test "the account pages' answer signs the person in through a ticket bound to this browser",
       %{conn: conn, dir: dir} do
    %{account: account} = first!(dir)
    {:ok, view, _html} = live(conn, ~p"/login")

    view |> element(~s([data-test="sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, map} = Prima.SignIn.parse_fragment(fragment)
    {:ok, request} = Prima.SignIn.decode(map)

    answer =
      request
      |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
      |> Prima.SignIn.fragment()

    path = Cyfr.Test.SignInAnswer.redirected!(view, answer)
    assert "/auth/passkey/complete/" <> _ticket = path
  end

  test "a browser that is signed in is told so on the sign-in page, with the way on, and " <>
         "offered no sign-in",
       %{conn: conn, dir: dir} do
    %{conn: conn} = signed_in!(conn, dir)
    {:ok, view, html} = live(conn, ~p"/login")

    assert view |> element(~s([data-test="signed-in"])) |> render() =~
             "You are signed in."

    assert has_element?(view, ~s([data-test="signed-in"] a[href="/"]), "Go to CYFR")
    refute has_element?(view, ~s([data-test="sign-in"]))
    refute has_element?(view, ~s([data-test="create-account"]))
    refute_vocabulary(html)
  end

  # The CYFR's first person, signed in on this browser: their session in
  # the cookie and its context.
  defp signed_in!(conn, dir) do
    %{account: account, user: user} = first!(dir)

    {:ok, %{id: athanor_id}} =
      Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), user.id)

    {:ok, session} =
      Sanctum.TestContext.create_session(
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: user.id,
          athanor_id: athanor_id,
          provider: "passkey",
          permissions: Sanctum.Context.person_permissions(),
          auth_method: :session,
          authenticated: true,
          via: :screen
        )
      )

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor_id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{
      conn:
        Plug.Test.init_test_session(conn, %{
          session_key() => session.token,
          "instance" => Arca.Test.SuiteBoot.instance_id()
        }),
      ctx: ctx,
      account: account
    }
  end

  test "a new passkey from a browser that holds none shows its code and the way on, for any account",
       %{conn: conn, dir: dir} do
    %{account: account} = first!(dir)
    stranger = DirectoryServer.account!(dir.dir, dir.url)

    for named <- [account, stranger] do
      {:ok, view, _html} = live(conn, ~p"/login")
      view |> element(~s([data-test="sign-in"])) |> render_click()
      assert_push_event(view, "account:hop", %{url: url})
      [_page, fragment] = String.split(url, "#", parts: 2)
      {:ok, map} = Prima.SignIn.parse_fragment(fragment)
      {:ok, request} = Prima.SignIn.decode(map)
      {pub, _priv} = :crypto.generate_key(:ecdh, :secp256r1)

      {:ok, key} =
        Prima.Identity.Key.new(
          alg: :es256,
          kind: :passkey,
          pub: pub,
          credential_id: :crypto.strong_rand_bytes(16)
        )

      answer = %Prima.SignIn.NewPasskey{
        challenge: request.challenge,
        identifier: named.identifier,
        key: key
      }

      render_hook(view, "account_answer", %{"answer" => Prima.SignIn.fragment(answer)})
      html = render_async(view, @answered_ms)

      assert view |> element(~s([data-test="passkey-code"])) |> render() =~
               binary_part(key.kid, 7, 16)

      assert html =~ "open Settings, Devices, and approve the code"

      assert has_element?(view, ~s([data-test="sign-in"]))
      refute has_element?(view, ~s([data-test="sign-in-error"]))
      refute_vocabulary(html)
    end

    # Past the bound the page says so, as it would for any account.
    for _n <- 1..(Sanctum.SignIn.max_waiting() - 1) do
      binding = {:browser, "csrf-#{System.unique_integer([:positive])}"}

      {:ok, %{request: request}} =
        Sanctum.SignIn.request(Arca.Test.SuiteBoot.instance(), :sign_in, binding,
          entry: :loopback
        )

      {pub, _priv} = :crypto.generate_key(:ecdh, :secp256r1)

      {:ok, key} =
        Prima.Identity.Key.new(alg: :es256, kind: :passkey, pub: pub, credential_id: "c")

      answer = %Prima.SignIn.NewPasskey{
        challenge: request.challenge,
        identifier: stranger.identifier,
        key: key
      }

      {:ok, %{waiting: _code}} =
        Sanctum.SignIn.answer(Arca.Test.SuiteBoot.instance(), answer, binding, entry: :loopback)
    end

    {:ok, view, _html} = live(conn, ~p"/login")
    view |> element(~s([data-test="sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, request} = fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()
    {pub, _priv} = :crypto.generate_key(:ecdh, :secp256r1)
    {:ok, key} = Prima.Identity.Key.new(alg: :es256, kind: :passkey, pub: pub, credential_id: "c")

    answer = %Prima.SignIn.NewPasskey{
      challenge: request.challenge,
      identifier: stranger.identifier,
      key: key
    }

    render_hook(view, "account_answer", %{"answer" => Prima.SignIn.fragment(answer)})
    html = render_async(view, @answered_ms)

    assert view |> element(~s([data-test="sign-in-error"])) |> render() =~
             "Too many passkeys already wait for this account."

    refute has_element?(view, ~s([data-test="passkey-waiting"]))
    refute_vocabulary(html)
  end

  # A person with no box and no CYFR app, who made a passkey in this
  # browser and signs in with it before anyone approved it, is told why
  # and both ways on, and is told where it is approved before that.
  test "a passkey made here and not yet approved is refused saying it waits, and the ways on",
       %{conn: conn, dir: dir} do
    %{account: account} = first!(dir)
    {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)
    credential_id = :crypto.strong_rand_bytes(16)

    {:ok, key} =
      Prima.Identity.Key.new(alg: :es256, kind: :passkey, pub: pub, credential_id: credential_id)

    {:ok, view, _html} = live(conn, ~p"/login")

    request = fn ->
      view |> element(~s([data-test="sign-in"])) |> render_click()
      assert_push_event(view, "account:hop", %{url: url})
      [_page, fragment] = String.split(url, "#", parts: 2)
      {:ok, map} = Prima.SignIn.parse_fragment(fragment)
      {:ok, request} = Prima.SignIn.decode(map)
      request
    end

    offered = %Prima.SignIn.NewPasskey{
      challenge: request.().challenge,
      identifier: account.identifier,
      key: key
    }

    render_hook(view, "account_answer", %{"answer" => Prima.SignIn.fragment(offered)})
    html = render_async(view, @answered_ms)

    assert view |> element(~s([data-test="passkey-waiting"])) |> render() |> squeezed() =~
             ~r/In the CYFR app or on your CYFR box's screen, open Settings, Devices, and approve the code [0-9a-f]{16} within five minutes\. Then sign in below\. With neither, sign in below with your recovery code\./

    refute_vocabulary(html)

    signed =
      request.()
      |> DirectoryServer.passkey_answer(account, %{
        pub: pub,
        priv: priv,
        credential_id: credential_id
      })
      |> Prima.SignIn.fragment()

    render_hook(view, "account_answer", %{"answer" => signed})
    html = render_async(view, @answered_ms)

    assert view |> element(~s([data-test="sign-in-error"])) |> render() |> squeezed() =~
             "This browser's passkey waits for approval. Approve its code in the CYFR app or " <>
               "on your CYFR box's screen, in Settings, under Devices. With neither, press Sign in " <>
               "with your @name and use your recovery code there."

    assert has_element?(view, ~s([data-test="sign-in"]))
    refute_vocabulary(html)
  end

  # An element's text, its runs of space one space each.
  defp squeezed(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  # The account's directory, read for an account this CYFR has not read
  # yet, holds the read here until the test releases it, past the
  # browser's 30 s wait on the event (stood in for by `@push_timeout_ms`).
  test "an answer whose account's directory is slow answers at once, says it is checking, checks once, and shows its outcome",
       %{conn: conn, dir: dir, tls: tls} do
    first!(dir)
    test = self()
    inner = DirectoryServer.handler(dir.dir)

    slow =
      DirectoryServer.Server.start(
        tls[:server_config],
        fn request ->
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end

          inner.(request)
        end,
        self()
      )

    on_exit(fn -> DirectoryServer.Server.stop(slow) end)
    url = "https://dir-a.test:#{slow.port}"
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, url)
    newcomer = dir.dir |> DirectoryServer.account!(url) |> passkey!(dir)

    {:ok, view, _html} = live(conn, ~p"/login")
    view |> element(~s([data-test="sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: hop})
    [_page, fragment] = String.split(hop, "#", parts: 2)
    {:ok, map} = Prima.SignIn.parse_fragment(fragment)
    {:ok, request} = Prima.SignIn.decode(map)

    answer =
      request
      |> DirectoryServer.passkey_answer(newcomer, hd(newcomer.passkeys))
      |> Prima.SignIn.fragment()

    html = handed(view, answer)
    assert_receive {:held, held}, @answered_ms

    try do
      assert is_binary(html), "the page did not answer while the directory held the read"
      assert html =~ "Checking what you signed."
      refute_vocabulary(html)

      # The same answer again starts no second check.
      assert is_binary(handed(view, answer))
      # sleep-ok: twice the browser's push wait, in which the page must not leave "Checking what
      # you signed."
      Process.sleep(2 * @push_timeout_ms)
      assert render(view) =~ "Checking what you signed."
    after
      send(held, :release)
    end

    # The door does not admit this account: the page says it is not
    # invited, as it does for any answer the door refuses.
    html = render_async(view, @answered_ms)
    assert html =~ Prima.Refusal.message({:not_invited, nil})
    refute html =~ "Checking what you signed."
    refute_receive {:held, _second}, 500
  end

  describe "a registry signature's return" do
    # The first person signed in in this browser, and the registry request
    # their session asked for through the registry tool, as the registry
    # page asks: the browser's conn, the request, and the account.
    defp asked!(conn, dir, args) do
      %{conn: signed_in, ctx: ctx, account: account} = signed_in!(conn, dir)
      {:ok, %{request: map, url: url}} = Compendium.Providers.Registry.handle(ctx, args)
      assert String.starts_with?(url, dir.url <> "/account/sign#")
      {:ok, request} = Prima.SignIn.decode(map)
      %{conn: signed_in, ctx: ctx, request: request, account: account}
    end

    defp signed_at_pages(%{request: request, account: account}) do
      request
      |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
      |> Prima.SignIn.fragment()
    end

    # The registry, checking each signed request as the registry does under
    # the account's log, and answering `answer.(request)`; its terms'
    # version read answers `legal.()`, by default a registry that cannot
    # answer it.
    defp registry(account, answer, legal \\ fn -> {503, ""} end) do
      {:ok, state} = Prima.Identity.verify_chain(account.log)

      Sanctum.Test.RegistryStub.start!(fn
        %{method: "GET", path: "/v1/legal/version"} ->
          legal.()

        %{body: body} = request ->
          case Prima.RegistryRequest.verify(
                 body,
                 state,
                 %{host: Sanctum.Test.RegistryStub.host(), directory: account.url},
                 System.system_time(:millisecond)
               ) do
            {:ok, signed} -> answer.(Map.put(request, :signed, signed))
            {:error, reason} -> flunk("the registry refused the request: #{inspect(reason)}")
          end
      end)
    end

    # What came of the act, held on the page until the person goes on from
    # it: the words, without the terms' notice beside them.
    defp came_of!(view) do
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, "[data-test=registry-done]") end,
        @answered_ms,
        "what came of the act to be shown"
      )

      view |> element("[data-test=registry-done]") |> render() |> text()
    end

    # Continue, to the person's Registry page.
    defp went_on!(view, ctx, params \\ %{}) do
      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

      registry = "/a/" <> Sanctum.Tenancy.Athanors.route_slug(athanor) <> "/registry"
      view |> element("[data-test=registered-continue]") |> render_click(params)
      assert {^registry, _flash} = assert_redirect(view, @answered_ms)
    end

    # A sync signed for a person whose account's head is stale, so the check
    # reads the directory, which holds the read until the test releases it:
    # answers the request asked, the page and the held read.
    defp checking!(conn, dir, tls) do
      observer = self()
      armed = :atomics.new(1, [])
      inner = DirectoryServer.handler(dir.dir)

      slow =
        DirectoryServer.Server.start(
          tls[:server_config],
          fn request ->
            if :atomics.get(armed, 1) == 1 do
              send(observer, {:checking_held, self()})

              receive do
                :release_check -> :ok
              end

              :atomics.put(armed, 1, 0)
            end

            inner.(request)
          end,
          self()
        )

      on_exit(fn -> DirectoryServer.Server.stop(slow) end)
      url = "https://dir-a.test:#{slow.port}"
      Prima.Test.Env.put_app_env(:sanctum, :directory_url, url)
      asked = asked!(conn, %{dir | url: url}, %{"action" => "sync"})
      identifier = asked.account.identifier

      Arca.Repo.update_all(
        from(h in Arca.Schemas.DirectoryHead, where: h.identifier == ^identifier),
        set: [verified_at: DateTime.add(DateTime.utc_now(), -31_536_000, :second)]
      )

      registry(asked.account, fn %{path: "/v1/tokens/mint"} ->
        send(observer, :minted)

        {200,
         Sanctum.Test.RegistryStub.answer(%{
           "personal_namespace" => %{"slug" => "left-person", "token" => "cyfr_pt_left-person"},
           "memberships" => []
         })}
      end)

      :atomics.put(armed, 1, 1)
      {:ok, view, _html} = live(asked.conn, ~p"/login")
      assert is_binary(handed(view, signed_at_pages(asked)))
      assert_receive {:checking_held, held}, @answered_ms
      {asked, view, held}
    end

    # The request is spent when the check begins; what it asked for is done
    # by the call that outlives the page, never by a page that left.
    test "a sync whose answer is still being checked when the person leaves is completed and stored",
         %{conn: conn, dir: dir, tls: tls} do
      {asked, view, held} = checking!(conn, dir, tls)
      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      page = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert_receive {:DOWN, ^page, :process, _pid, {:shutdown, :closed}}, @answered_ms

      send(held, :release_check)
      assert_receive :minted, @answered_ms

      Prima.Test.Wait.wait_until(
        fn ->
          match?(
            {:ok, %{token: "cyfr_pt_left-person"}},
            Compendium.Registry.CredentialStore.get(
              asked.ctx,
              Compendium.RegistryHost.canonical_host(),
              "left-person"
            )
          )
        end,
        @answered_ms,
        "the push token the registry minted to be stored"
      )
    end

    # N19: a mint whose answer names no namespace stores no token, and the
    # page says so rather than promise one.
    test "a person with no namespace and no memberships is not promised a token",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})

      registry(asked.account, fn %{path: "/v1/tokens/mint"} ->
        {200, Sanctum.Test.RegistryStub.answer(%{"memberships" => []})}
      end)

      {:ok, view, _html} = live(asked.conn, ~p"/login")
      render_hook(view, "account_answer", %{"answer" => signed_at_pages(asked)})

      assert came_of!(view) ==
               "The registry named no namespace of yours, so no push token was stored."
    end

    test "completes the sync the passkey signed, under the session that asked, and says so",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})

      registry(asked.account, fn %{path: "/v1/tokens/mint"} ->
        {200,
         Sanctum.Test.RegistryStub.answer(%{
           "personal_namespace" => %{"slug" => "page-person", "token" => "cyfr_pt_page"},
           "memberships" => []
         })}
      end)

      {:ok, view, _html} = live(asked.conn, ~p"/login")
      render_hook(view, "account_answer", %{"answer" => signed_at_pages(asked)})

      assert came_of!(view) == "You have a new push token."
      refute has_element?(view, "[data-test=dns-record]")
      went_on!(view, asked.ctx)

      assert_received {:registry_request, %{method: "POST", path: "/v1/tokens/mint"}}

      assert {:ok, %{token: "cyfr_pt_page"}} =
               Compendium.Registry.CredentialStore.get(
                 asked.ctx,
                 Compendium.RegistryHost.canonical_host(),
                 "page-person"
               )

      assert {:ok, %{namespace: "page-person"}} =
               Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), asked.ctx.user_id)
    end

    test "a sync signed while the session store could not answer the page's opening completes once it answers",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})

      registry(asked.account, fn %{path: "/v1/tokens/mint"} ->
        {200,
         Sanctum.Test.RegistryStub.answer(%{
           "personal_namespace" => %{"slug" => "page-person", "token" => "cyfr_pt_page"},
           "memberships" => []
         })}
      end)

      try do
        Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")
        {:ok, view, _html} = live(asked.conn, ~p"/login")
        Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")

        render_hook(view, "account_answer", %{"answer" => signed_at_pages(asked)})

        assert came_of!(view) == "You have a new push token."
        assert_received {:registry_request, %{method: "POST", path: "/v1/tokens/mint"}}
      after
        Arca.Repo.query("ALTER TABLE sessions_unavailable RENAME TO sessions")
      end
    end

    # A registry that holds the mint until the test releases it, then
    # answers it: the test is told `{:held, stub}` while it holds, and
    # `:answered` once it answers.
    defp held_mint(account, slug) do
      test = self()

      registry(account, fn %{path: "/v1/tokens/mint"} ->
        send(test, {:held, self()})

        receive do
          :release -> :ok
        end

        send(test, :answered)

        {200,
         Sanctum.Test.RegistryStub.answer(%{
           "personal_namespace" => %{"slug" => slug, "token" => "cyfr_pt_" <> slug},
           "memberships" => []
         })}
      end)
    end

    # The account pages' answer handed to the page as the browser hands it:
    # a push waited on no longer than the browser waits (`@push_timeout_ms`).
    defp handed(view, answer) do
      task = Task.async(fn -> render_hook(view, "account_answer", %{"answer" => answer}) end)

      case Task.yield(task, @push_timeout_ms) do
        {:ok, html} -> html
        nil -> :unanswered
      end
    end

    test "the page answers at once, says it is checking, and shows the registry's answer whenever it comes",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      held_mint(asked.account, "slow-person")
      answer = signed_at_pages(asked)

      {:ok, view, _html} = live(asked.conn, ~p"/login")
      html = handed(view, answer)
      assert_receive {:held, stub}, @answered_ms

      try do
        assert is_binary(html), "the page did not answer while the registry held the request"
        html = render(view)
        assert html =~ "Checking what you signed."
        refute_vocabulary(html)

        # The same answer again starts no second call: its request was taken.
        assert is_binary(handed(view, answer))

        # Held past the browser's wait, and past it twice, the page still
        # waits for the registry.
        # sleep-ok: twice the browser's push wait, in which the page must not leave "Checking what
        # you signed."
        Process.sleep(2 * @push_timeout_ms)
        assert render(view) =~ "Checking what you signed."
      after
        send(stub, :release)
      end

      assert came_of!(view) == "You have a new push token."

      assert_received {:registry_request, %{path: "/v1/tokens/mint"}}
      refute_received {:registry_request, %{path: "/v1/tokens/mint"}}
    end

    test "a mint the registry makes after the person left is stored", %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      held_mint(asked.account, "gone-person")

      {:ok, view, _html} = live(asked.conn, ~p"/login")
      assert is_binary(handed(view, signed_at_pages(asked)))
      assert_receive {:held, stub}, @answered_ms

      # The browser's connection gone: the page stops as a closed socket
      # stops it.
      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      page = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert_receive {:DOWN, ^page, :process, _pid, {:shutdown, :closed}}, @answered_ms

      send(stub, :release)
      assert_receive :answered, @answered_ms

      Prima.Test.Wait.wait_until(
        fn ->
          match?(
            {:ok, %{token: "cyfr_pt_gone-person"}},
            Compendium.Registry.CredentialStore.get(
              asked.ctx,
              Compendium.RegistryHost.canonical_host(),
              "gone-person"
            )
          )
        end,
        @answered_ms,
        "the minted token to be stored"
      )

      assert {:ok, %{namespace: "gone-person"}} =
               Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), asked.ctx.user_id)

      # The check goes on past the store: the terms' read, whose call opens
      # a decision writer. Its end is awaited here, not met by the sweep.
      Cyfr.Test.Sandbox.end_views()
    end

    test "a session revoked while the registry answers stores no namespace or token", %{
      conn: conn,
      dir: dir
    } do
      asked = asked!(conn, dir, %{"action" => "sync"})
      held_mint(asked.account, "revoked-person")
      {:ok, before} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), asked.ctx.user_id)
      {:ok, view, _html} = live(asked.conn, ~p"/login")
      assert is_binary(handed(view, signed_at_pages(asked)))
      assert_receive {:held, stub}, @answered_ms

      assert {:ok, count} =
               Sanctum.Session.revoke_all_for_user(
                 Arca.Test.SuiteBoot.instance(),
                 asked.ctx.user_id
               )

      assert count > 0
      send(stub, :release)
      assert came_of!(view) =~ "That did not go through"
      view |> element("[data-test=registered-continue]") |> render_click()
      assert {"/login", _flash} = assert_redirect(view, @answered_ms)

      assert {:error, :not_found} =
               Compendium.Registry.CredentialStore.get(
                 asked.ctx,
                 Compendium.RegistryHost.canonical_host(),
                 "revoked-person"
               )

      assert {:ok, after_user} =
               Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), asked.ctx.user_id)

      assert after_user.namespace == before.namespace
    end

    test "the page never keeps the session's token", %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      token = Plug.Conn.get_session(asked.conn, session_key())
      assert is_binary(token)

      {:ok, view, _html} = live(asked.conn, ~p"/login")
      assigns = :sys.get_state(view.pid).socket.assigns

      refute inspect(assigns, limit: :infinity, printable_limit: :infinity) =~ token
    end

    test "a registry's refusal stays on the page, in a person's words",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})

      registry(asked.account, fn _request ->
        Sanctum.Test.RegistryStub.refusal(:unknown_identity)
      end)

      {:ok, view, _html} = live(asked.conn, ~p"/login")

      ExUnit.CaptureLog.capture_log(fn ->
        render_hook(view, "account_answer", %{"answer" => signed_at_pages(asked)})
      end)

      message = came_of!(view)
      assert message =~ "This account is not registered."
      assert has_element?(view, "[data-test=registry-done][role=alert]")
      refute_vocabulary(message)
      went_on!(view, asked.ctx)
    end

    # A claim's record is answered once and listed by nothing: it stays on
    # the page until the person goes on from it, each part with its Copy,
    # under the Registry's title and heading, not a sign-in's welcome.
    test "a claim shows the DNS record to add until the person goes on from it, each part to copy",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "claim_publisher", "slug" => "acme.com"})
      name = "_cyfr-verify.acme.com"
      value = "_cyfr-verify=" <> String.duplicate("k", 39)

      registry(asked.account, fn %{path: "/v1/namespaces/publisher/claim"} ->
        {201,
         Sanctum.Test.RegistryStub.answer(%{
           "slug" => "acme.com",
           "txt_record_key" => name,
           "txt_value" => value
         })}
      end)

      {:ok, view, _html} = live(asked.conn, ~p"/login")
      render_hook(view, "account_answer", %{"answer" => signed_at_pages(asked)})

      assert came_of!(view) ==
               "To prove acme.com is yours, add this TXT record to its DNS. Then verify the " <>
                 "domain on the Registry page."

      record = view |> element("[data-test=dns-record]") |> render() |> LazyHTML.from_fragment()
      assert record |> LazyHTML.query("code") |> Enum.map(&LazyHTML.text/1) == [name, value]

      copied =
        record
        |> LazyHTML.query("button[data-copy]")
        |> LazyHTML.attribute("phx-click")
        |> Enum.join()

      assert copied =~ ~s("text":"#{name}")
      assert copied =~ ~s("text":"#{value}")

      assert page_title(view) =~ "Registry"
      assert view |> element("[data-test=registry-heading]") |> render() =~ "Registry"
      refute render(view) =~ "Welcome to"
      refute render(view) =~ "Dear Alchemist"

      went_on!(view, asked.ctx)
    end

    test "a verification and an appeal stay until the person goes on from them",
         %{conn: conn, dir: dir} do
      verify = %{"action" => "verify_publisher", "slug" => "acme.com"}

      appeal = %{
        "action" => "appeal",
        "action_type" => "takedown",
        "action_ref" => "c1",
        "argument" => "It is mine."
      }

      asked = asked!(conn, dir, verify)

      registry(asked.account, fn
        %{path: "/v1/namespaces/publisher/verify"} ->
          {200, Sanctum.Test.RegistryStub.answer(%{"slug" => "acme.com"})}

        %{path: "/v1/appeals"} ->
          {201, Sanctum.Test.RegistryStub.answer(%{"id" => "a1"})}
      end)

      for {args, words} <- [
            {verify, "acme.com is verified."},
            {appeal, "Your appeal is filed. Moderators review every appeal."}
          ] do
        {:ok, %{request: map}} = Compendium.Providers.Registry.handle(asked.ctx, args)
        {:ok, request} = Prima.SignIn.decode(map)
        {:ok, view, _html} = live(asked.conn, ~p"/login")

        render_hook(view, "account_answer", %{
          "answer" => signed_at_pages(%{asked | request: request})
        })

        assert came_of!(view) == words
        went_on!(view, asked.ctx)
      end
    end

    test "returned in a browser without the session that asked, it is sent nowhere",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      registry(asked.account, fn _request -> flunk("nothing is sent") end)

      {:ok, view, _html} = live(conn, ~p"/login")
      render_hook(view, "account_answer", %{"answer" => signed_at_pages(asked)})
      html = render_async(view, @answered_ms)

      assert html =~ "nobody was signed in"
      refute_received {:registry_request, _}
    end
  end

  describe "the registry's terms after a registry signature" do
    # A registry whose mint answers each time and whose terms' version read
    # answers `legal.()`.
    defp terms_registry(account, legal) do
      registry(
        account,
        fn %{path: "/v1/tokens/mint"} ->
          {200,
           Sanctum.Test.RegistryStub.answer(%{
             "personal_namespace" => %{"slug" => "terms-person", "token" => "cyfr_pt_terms"},
             "memberships" => []
           })}
        end,
        legal
      )
    end

    # The terms' version answer naming `version`, published on 10 November.
    defp legal_answer(version, at \\ "2026-11-10T09:30:00Z") do
      {200, Jason.encode!(%{"policy_version" => version, "policies" => [], "updated_at" => at})}
    end

    # A registry whose terms' version answer is what `answers` holds now.
    defp answering(asked) do
      {:ok, answers} = Agent.start_link(fn -> legal_answer("2026-11") end)
      terms_registry(asked.account, fn -> Agent.get(answers, & &1) end)
      answers
    end

    # One sync signed at the account pages and handed to a fresh sign tab
    # under the session that asked: the tab.
    defp synced!(asked) do
      {:ok, %{request: map}} =
        Compendium.Providers.Registry.handle(asked.ctx, %{"action" => "sync"})

      {:ok, request} = Prima.SignIn.decode(map)
      {:ok, view, _html} = live(asked.conn, ~p"/login")

      render_hook(view, "account_answer", %{
        "answer" => signed_at_pages(%{asked | request: request})
      })

      view
    end

    # The tab shows the act's success and says nothing of the terms.
    defp no_notice!(view) do
      ExUnit.CaptureLog.capture_log(fn ->
        assert came_of!(view) == "You have a new push token."
        refute has_element?(view, "[data-test=terms-notice]")
      end)
    end

    defp seen(user_id) do
      {:ok, user} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user_id)
      Sanctum.Tenancy.Users.prefs(user)["registry_terms_seen"]
    end

    defp seen!(user_id, version) do
      {:ok, user} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user_id)

      {:ok, _user} =
        Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), user, %{
          "registry_terms_seen" => version
        })
    end

    defp notice!(view) do
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, "[data-test=terms-notice]") end,
        @answered_ms,
        "the terms notice to be shown"
      )

      view |> element("[data-test=registered]") |> render()
    end

    # A registry whose first terms' version read is held until the test
    # sends the stub `:release`, the test told `{:legal_held, stub}`; later
    # reads answer at once.
    defp held_terms(asked, version) do
      test = self()
      first = :atomics.new(1, [])
      :atomics.put(first, 1, 1)

      terms_registry(asked.account, fn ->
        if :atomics.exchange(first, 1, 0) == 1 do
          send(test, {:legal_held, self()})

          receive do
            :release -> :ok
          end
        end

        legal_answer(version)
      end)
    end

    # The check that outlived its read has ended.
    defp settled! do
      Prima.Test.Wait.wait_until(
        fn -> Task.Supervisor.children(Prism.TaskSupervisor) == [] end,
        @answered_ms,
        "the check to end"
      )
    end

    # The task reading the terms for a check: the child of the page's task
    # supervisor called by another of its children.
    defp read_task do
      children = Task.Supervisor.children(Prism.TaskSupervisor)

      Enum.find(children, fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, dictionary} ->
            Enum.any?(Keyword.get(dictionary, :"$callers", []), &(&1 in children))

          nil ->
            false
        end
      end)
    end

    defp text(html),
      do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

    defp synced?(asked) do
      match?(
        {:ok, %{token: "cyfr_pt_terms"}},
        Compendium.Registry.CredentialStore.get(
          asked.ctx,
          Compendium.RegistryHost.canonical_host(),
          "terms-person"
        )
      )
    end

    test "a version the person was not shown is said beside what the act did, recorded on Continue, and said again when it changes again",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      answers = answering(asked)
      seen!(asked.ctx.user_id, "2026-09")

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), asked.ctx.athanor_id)

      legal = "/a/" <> Sanctum.Tenancy.Athanors.route_slug(athanor) <> "/legal"

      view = synced!(asked)
      html = notice!(view)

      assert text(html) ==
               "You have a new push token. The account service's terms changed on 10 November 2026. " <>
                 "They are now version 2026-11, and using the account service means you accept them. " <>
                 "Read the terms Continue"

      assert view |> element("[data-test=terms-read]") |> render() =~ ~s(href="#{legal}")
      refute_vocabulary(html)
      assert synced?(asked)

      # Shown, not yet gone on from: nothing is recorded.
      assert seen(asked.ctx.user_id) == "2026-09"
      went_on!(view, asked.ctx)
      assert seen(asked.ctx.user_id) == "2026-11"

      # The same version again says nothing: the browser goes back.
      no_notice!(synced!(asked))
      assert seen(asked.ctx.user_id) == "2026-11"

      # A newer version is said again.
      Agent.update(answers, fn _ -> legal_answer("2026-12") end)
      view = synced!(asked)
      assert text(notice!(view)) =~ "They are now version 2026-12,"
      went_on!(view, asked.ctx)
      assert seen(asked.ctx.user_id) == "2026-12"
    end

    test "a person with no version recorded is shown nothing, and the current one is recorded",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      answering(asked)
      assert seen(asked.ctx.user_id) == nil

      no_notice!(synced!(asked))
      assert synced?(asked)
      assert seen(asked.ctx.user_id) == "2026-11"
    end

    test "a registry that does not answer its version: the act completes, nothing is said or recorded",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      terms_registry(asked.account, fn -> {503, ""} end)
      seen!(asked.ctx.user_id, "2026-09")

      no_notice!(synced!(asked))
      assert_received {:registry_request, %{method: "GET", path: "/v1/legal/version"}}
      assert synced?(asked)
      assert seen(asked.ctx.user_id) == "2026-09"
    end

    test "an answer whose date is no time, or that is no answer, leaves the act's success and records nothing",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      answers = answering(asked)
      seen!(asked.ctx.user_id, "2026-09")

      for answer <- [
            {200, ~s({"policy_version":"2026-11","policies":[],"updated_at":{}})},
            legal_answer("2026-11", "the tenth of November"),
            legal_answer("2026-11", "2026-11-10T09:30:00+08:00"),
            {200, ~s(["2026-11"])}
          ] do
        Agent.update(answers, fn _ -> answer end)
        no_notice!(synced!(asked))
        assert seen(asked.ctx.user_id) == "2026-09", "recorded after #{inspect(answer)}"
      end

      assert synced?(asked)
    end

    test "a version that is empty, marked up or longer than 64 characters is said and recorded nowhere",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      answers = answering(asked)
      seen!(asked.ctx.user_id, "2026-09")

      for version <- ["", "<b>2026-11</b>", "2026 11", String.duplicate("a", 65)] do
        Agent.update(answers, fn _ -> legal_answer(version) end)
        no_notice!(synced!(asked))
        assert seen(asked.ctx.user_id) == "2026-09", "recorded #{inspect(version)}"
      end

      # 64 characters is a version.
      longest = String.duplicate("a", 64)
      Agent.update(answers, fn _ -> legal_answer(longest) end)
      assert text(notice!(synced!(asked))) =~ "They are now version #{longest},"
    end

    test "a tab closed while the version is read records nothing, and the next act says the version",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      seen!(asked.ctx.user_id, "2026-09")
      test = self()
      armed = :atomics.new(1, [])
      :atomics.put(armed, 1, 1)

      terms_registry(asked.account, fn ->
        if :atomics.exchange(armed, 1, 0) == 1 do
          send(test, {:legal_held, self()})

          receive do
            :release -> :ok
          end
        end

        legal_answer("2026-11")
      end)

      view = synced!(asked)
      assert_receive {:legal_held, held}, @answered_ms

      {_ref, _topic, proxy} = view.proxy
      Process.unlink(proxy)
      page = Process.monitor(view.pid)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert_receive {:DOWN, ^page, :process, _pid, {:shutdown, :closed}}, @answered_ms

      send(held, :release)

      Prima.Test.Wait.wait_until(
        fn -> Task.Supervisor.children(Prism.TaskSupervisor) == [] end,
        @answered_ms,
        "the check that outlived the tab to end"
      )

      assert synced?(asked)
      assert seen(asked.ctx.user_id) == "2026-09"

      view = synced!(asked)
      assert text(notice!(view)) =~ "They are now version 2026-11,"
      assert seen(asked.ctx.user_id) == "2026-09"
    end

    test "Continue records the held version for the held person and goes to their Registry page, whatever it is sent",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      other = Sanctum.Test.RegistryStub.person!()

      {:ok, _other} =
        Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), other, %{
          "registry_terms_seen" => "2026-01"
        })

      answering(asked)
      seen!(asked.ctx.user_id, "2026-09")

      view = synced!(asked)
      assert text(notice!(view)) =~ "They are now version 2026-11,"

      went_on!(view, asked.ctx, %{
        "user_id" => other.id,
        "version" => "forged",
        "back" => "https://elsewhere.example/"
      })

      assert seen(asked.ctx.user_id) == "2026-11"
      assert seen(other.id) == "2026-01"
    end

    test "Continue after the session ended elsewhere records nothing and goes to the sign-in",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      answering(asked)
      seen!(asked.ctx.user_id, "2026-09")

      view = synced!(asked)
      assert text(notice!(view)) =~ "They are now version 2026-11,"

      assert {:ok, count} =
               Sanctum.Session.revoke_all_for_user(
                 Arca.Test.SuiteBoot.instance(),
                 asked.ctx.user_id
               )

      assert count > 0

      view |> element("[data-test=registered-continue]") |> render_click()
      assert {"/login", _flash} = assert_redirect(view, @answered_ms)
      assert seen(asked.ctx.user_id) == "2026-09"
    end

    test "a person with no version recorded is given no version the rule refuses",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      answers = answering(asked)

      for version <- ["", "<b>2026-11</b>", String.duplicate("a", 65)] do
        Agent.update(answers, fn _ -> legal_answer(version) end)
        no_notice!(synced!(asked))
        assert seen(asked.ctx.user_id) == nil, "recorded #{inspect(version)}"
      end
    end

    test "a read that fails while it is held leaves the act's success and records nothing",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      held_terms(asked, "2026-11")
      seen!(asked.ctx.user_id, "2026-09")

      view = synced!(asked)
      assert_receive {:legal_held, stub}, @answered_ms
      reader = read_task()
      assert is_pid(reader)

      try do
        ExUnit.CaptureLog.capture_log(fn -> Process.exit(reader, :read_failed) end)
        no_notice!(view)
      after
        send(stub, :release)
      end

      assert synced?(asked)
      assert seen(asked.ctx.user_id) == "2026-09"
    end

    test "for a person with nothing recorded, a read killed or held past its bound records nothing, and the next act records silently",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})

      for ending <- [:killed, :late] do
        held_terms(asked, "2026-11")
        view = synced!(asked)
        assert_receive {:legal_held, stub}, @answered_ms

        try do
          if ending == :killed do
            ExUnit.CaptureLog.capture_log(fn -> Process.exit(read_task(), :read_failed) end)
          end

          no_notice!(view)
        after
          send(stub, :release)
        end

        settled!()
        assert seen(asked.ctx.user_id) == nil, "recorded after a read #{ending}"
      end

      no_notice!(synced!(asked))
      assert seen(asked.ctx.user_id) == "2026-11"
    end

    test "a version answered past the read's bound shows the act's success and records nothing",
         %{conn: conn, dir: dir} do
      asked = asked!(conn, dir, %{"action" => "sync"})
      held_terms(asked, "2026-11")
      seen!(asked.ctx.user_id, "2026-09")

      view = synced!(asked)
      assert_receive {:legal_held, stub}, @answered_ms

      try do
        no_notice!(view)
      after
        send(stub, :release)
      end

      assert synced?(asked)
      assert seen(asked.ctx.user_id) == "2026-09"
    end
  end

  test "an answer the page cannot take signs no one in and says so", %{conn: conn, dir: dir} do
    first!(dir)
    {:ok, view, _html} = live(conn, ~p"/login")

    render_hook(view, "account_answer", %{"answer" => "not-an-answer"})
    html = render_async(view, @answered_ms)
    assert html =~ "nobody was signed in"
    refute_vocabulary(html)
  end

  test "Get your @name sends the browser to the new-account page with a request bound to it",
       %{conn: conn, dir: dir} do
    first!(dir)
    {:ok, view, html} = live(conn, ~p"/login")
    assert html =~ "Get your @name"

    view |> element(~s([data-test="create-account"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    assert String.starts_with?(url, dir.url <> "/account/new#name=&request=")
    [_page, fragment] = String.split(url, "&request=", parts: 2)

    assert {:ok, %{"purpose" => "sign_in", "return" => return}} =
             Prima.SignIn.parse_fragment(fragment)

    assert String.ends_with?(return, "/login")
  end

  # Before anyone makes an @name for a CYFR that would refuse it.
  test "where only an invitation lets people in, the page says so beside Get your @name, " <>
         "and not while anyone may join",
       %{conn: conn, dir: dir} do
    %{user: user} = first!(dir)
    {:ok, view, html} = live(conn, ~p"/login")

    assert view |> element(~s([data-test="invitation-only"])) |> render() =~
             "Only people with an invitation can join this CYFR."

    assert has_element?(view, ~s([data-test="create-account"]))
    refute_vocabulary(html)

    instance = Arca.Test.SuiteBoot.instance()
    {:ok, _} = Sanctum.Door.Store.allow(instance, "wildcard", "*", user.id)
    {:ok, view, _html} = live(build_conn(), ~p"/login")
    refute has_element?(view, ~s([data-test="invitation-only"]))
  end

  test "signing out lands on the sign-in page saying so", %{conn: conn, dir: dir} do
    first!(dir)
    {:ok, view, html} = live(conn, ~p"/login?error=signed_out")
    assert view |> element(~s([data-test="sign-in-notice"])) |> render() =~ "You signed out."
    refute has_element?(view, ~s([data-test="sign-in-error"]))
    refute_vocabulary(html)
  end

  test "a person this CYFR has not let in reads that they are not invited, in one sentence " <>
         "whatever the reason",
       %{conn: conn, dir: dir} do
    first!(dir)
    stranger = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)
    {:ok, view, _html} = live(conn, ~p"/login")

    view |> element(~s([data-test="sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, request} = fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()

    render_hook(view, "account_answer", %{"answer" => answer_of(request, stranger)})
    html = render_async(view, @answered_ms)
    sentence = "This account is not invited to this CYFR. Ask whoever runs it for an invitation."
    assert view |> element(~s([data-test="sign-in-error"])) |> render() =~ sentence
    assert Prima.Refusal.message({:not_invited, nil}) == sentence
    refute_vocabulary(html)
  end

  # What `/login` says to `account` signing in with its passkey there.
  defp refusal_at_login(conn, account) do
    {:ok, view, _html} = live(conn, ~p"/login")
    view |> element(~s([data-test="sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, request} = fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()
    render_hook(view, "account_answer", %{"answer" => answer_of(request, account)})
    render_async(view, @answered_ms)

    view
    |> element(~s([data-test="sign-in-error"]))
    |> render()
    |> String.replace(~r/<[^>]*>/, "")
    |> String.trim()
  end

  test "a person let in and later denied reads the refusal a newcomer nobody listed reads",
       %{conn: conn, dir: dir} do
    %{user: first} = first!(dir)

    {:ok, _wildcard} =
      Sanctum.Door.Store.allow(Arca.Test.SuiteBoot.instance(), "wildcard", "*", first.id)

    denied = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(
        Arca.Test.SuiteBoot.instance(),
        :sign_in,
        {:browser, "denied-browser"},
        entry: :loopback
      )

    {:ok, %{user: person}} =
      Sanctum.SignIn.answer(
        Arca.Test.SuiteBoot.instance(),
        answer_of(request, denied),
        {:browser, "denied-browser"},
        entry: :loopback
      )

    {:ok, _denied} = Sanctum.Tenancy.Users.deny(Arca.Test.SuiteBoot.instance(), person)
    :ok = Sanctum.Door.Store.switch_off(Arca.Test.SuiteBoot.instance())
    newcomer = dir.dir |> DirectoryServer.account!(dir.url) |> passkey!(dir)

    said_to_denied = refusal_at_login(conn, denied)
    said_to_newcomer = refusal_at_login(build_conn(), newcomer)

    assert said_to_newcomer ==
             "This account is not invited to this CYFR. Ask whoever runs it for an invitation."

    assert said_to_denied == said_to_newcomer
  end

  test "a sign-in from a tab whose sign-in another tab replaced says this browser is signed in",
       %{conn: conn, dir: dir} do
    %{account: account, session_token: token} = first!(dir)

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(
        Arca.Test.SuiteBoot.instance(),
        :sign_in,
        {:browser, "an-earlier-tab"},
        entry: :loopback
      )

    {:ok, view, _html} = conn |> with_session(token) |> live(~p"/login")

    render_hook(view, "account_answer", %{"answer" => answer_of(request, account)})
    render_async(view, @answered_ms)
    error = view |> element(~s([data-test="sign-in-error"])) |> render()
    assert error =~ "This browser is signed in already, from another tab."
    assert error =~ ~s(href="/")
    refute error =~ "nobody was signed in"
  end

  test "a confirmation that names no page to return to says it is done and closes its tab",
       %{conn: conn, dir: dir} do
    %{account: account, token: token, ctx: ctx, row: row, request: request} =
      asked_to_confirm!(dir)

    {:ok, view, _html} = conn |> with_session(token) |> live(~p"/login")

    render_hook(view, "account_answer", %{"answer" => answer_of(request, account)})
    html = render_async(view, @answered_ms)
    assert_push_event(view, "account:close", %{})

    assert view |> element(~s([data-test="confirmed"])) |> render() =~
             "This tab closes by itself."

    refute has_element?(view, ~s([data-test="sign-in"]))
    refute_vocabulary(html)

    assert {:ok, %{state: "confirmed"}} =
             Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), row.ref)
  end

  @changed_nothing "This request is no longer waiting for a confirmation, so this answer " <>
                     "changed nothing."

  # A passkey tab left over from a request that ended before its answer
  # came back: cancelled in the box, confirmed from another tab, past its
  # deadline, or gone. The person is signed in and was not signing in, so
  # the tab goes to CYFR with the sentence, never to the sign-in.
  for {ended, how} <- [
        cancelled: "was cancelled",
        confirmed: "was confirmed in another tab",
        expired: "passed its deadline",
        gone: "is gone"
      ] do
    test "a leftover tab whose request #{how} goes to CYFR saying the request no longer " <>
           "waits and its answer changed nothing",
         %{conn: conn, dir: dir} do
      %{account: account, token: token, ctx: ctx, row: row, request: request} =
        asked_to_confirm!(dir)

      end_request!(unquote(ended), ctx, row, account)

      {:ok, view, _html} = conn |> with_session(token) |> live(~p"/login")

      render_hook(view, "account_answer", %{"answer" => answer_of(request, account)})

      assert {"/", %{"info" => @changed_nothing} = flash} = assert_redirect(view, @answered_ms)
      assert map_size(flash) == 1
    end
  end

  test "a leftover tab whose session ended meanwhile is told on the sign-in page",
       %{conn: conn, dir: dir} do
    %{account: account, token: token, ctx: ctx, row: row, request: request} =
      asked_to_confirm!(dir)

    end_request!(:cancelled, ctx, row, account)
    {:ok, :removed} = Sanctum.Session.destroy(Arca.Test.SuiteBoot.instance(), token, :loopback)

    {:ok, view, _html} = conn |> with_session(token) |> live(~p"/login")

    render_hook(view, "account_answer", %{"answer" => answer_of(request, account)})
    render_async(view, @answered_ms)

    assert view |> element(~s([data-test="sign-in-error"])) |> render() =~ @changed_nothing
    assert has_element?(view, ~s([data-test="sign-in"]))
  end

  # The store no longer holds the request the answer names, so nothing
  # says it was a confirmation's: it takes a refused answer's way.
  test "a confirmation's answer handed back twice is refused as an answer this browser " <>
         "no longer holds",
       %{conn: conn, dir: dir} do
    %{account: account, token: token, request: request} = asked_to_confirm!(dir)
    answer = answer_of(request, account)

    {:ok, view, _html} = conn |> with_session(token) |> live(~p"/login")
    render_hook(view, "account_answer", %{"answer" => answer})
    render_async(view, @answered_ms)
    assert_push_event(view, "account:close", %{})

    {:ok, again, _html} = conn |> with_session(token) |> live(~p"/login")
    render_hook(again, "account_answer", %{"answer" => answer})
    render_async(again, @answered_ms)

    assert again |> element(~s([data-test="sign-in-error"])) |> render() =~
             "This browser is signed in already, from another tab."

    refute_redirected(again)
  end

  defp end_request!(:cancelled, ctx, row, _account),
    do: {:ok, _} = Arca.PendingConfirmations.cancel(Sanctum.Context.actor(ctx), row.ref)

  defp end_request!(:expired, _ctx, row, _account) do
    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^row.ref),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60)]
      )
  end

  defp end_request!(:gone, _ctx, row, _account) do
    {1, _} =
      Arca.Repo.delete_all(from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^row.ref))
  end

  defp end_request!(:confirmed, ctx, row, account) do
    {:ok, %{request: other_tab}} =
      Sanctum.SignIn.request(
        Arca.Test.SuiteBoot.instance(),
        :confirm,
        {:session, ctx.session_token_hash},
        ctx: ctx,
        ref: row.ref,
        title: "Add the credential",
        entry: :loopback
      )

    assert {:ok, %{purpose: :confirm}} =
             Sanctum.SignIn.answer(
               Arca.Test.SuiteBoot.instance(),
               answer_of(other_tab, account),
               {:session, ctx.session_token_hash},
               entry: :loopback
             )
  end

  # The first person's pending confirmation of a credential entry, and the
  # `confirm` request a passkey tab of their browser holds for it.
  defp asked_to_confirm!(dir) do
    %{account: account, user: user, session_token: token} = first!(dir)

    {:ok, %{id: athanor_id}} =
      Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), user.id)

    hash = Sanctum.Session.token_hash(token)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        athanor_id: athanor_id,
        provider: "passkey",
        auth_method: :session,
        authenticated: true,
        session_token_hash: hash,
        permissions: Sanctum.Context.person_permissions(),
        via: :screen
      )

    {:ok, record} =
      Prima.Confirmation.new(
        id: Prima.Confirmation.ref("cnf_" <> Base.url_encode64(:crypto.strong_rand_bytes(32))),
        home: Sanctum.private_address(Arca.Test.SuiteBoot.instance()),
        rp_id: URI.parse(Sanctum.private_address(Arca.Test.SuiteBoot.instance())).host,
        athanor: athanor_id,
        person: user.id,
        operation: "vault.create",
        args_digest: Prima.Digest.sha256("args"),
        action: "credential_entry",
        preview: %{
          home: Sanctum.private_address(Arca.Test.SuiteBoot.instance()),
          athanor: "Home",
          operation: "vault.create"
        },
        challenge: :crypto.strong_rand_bytes(32),
        expires_at: System.system_time(:millisecond) + 300_000
      )

    {:ok, row} =
      Arca.PendingConfirmations.open(Sanctum.Context.actor(ctx), %{
        record: record,
        opener: "session:test",
        asker: %{"kind" => "session"}
      })

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(Arca.Test.SuiteBoot.instance(), :confirm, {:session, hash},
        ctx: ctx,
        ref: row.ref,
        title: "Add the credential",
        entry: :loopback
      )

    %{account: account, token: token, ctx: ctx, row: row, request: request}
  end
end
