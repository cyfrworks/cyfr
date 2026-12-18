# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.SignInResponseTest do
  @moduledoc """
  The one transcription of an admitted sign-in to a browser response: a
  ticket's token becomes the session on a clean Plug session, and the
  browser lands on the console root. Nothing beside the session is
  written.
  """
  use CyfrWeb.ConnCase, async: false

  alias CyfrWeb.SignInResponse

  @secret String.duplicate("s", 64)

  defp browser_conn(session \\ %{}) do
    build_conn()
    |> Map.put(:secret_key_base, @secret)
    |> admitted()
    |> init_test_session(session)
    |> fetch_flash()
  end

  test "the session key is the context guard's" do
    assert SignInResponse.session_key() == CyfrWeb.ContextGuard.session_key()
  end

  test "a refused passkey return sends the browser to the sign-in page with the reason", %{
    conn: conn
  } do
    refused = get(conn, "/auth/passkey/complete/no-such-ticket")
    assert redirected_to(refused) == "/login"

    assert Phoenix.Flash.get(refused.assigns.flash, :error) ==
             "That sign-in expired. Please try again."
  end

  test "a passkey ticket completes only at the entry its sign-in page came in by" do
    binding = "csrf-of-the-signing-browser"

    # The proxy listener's request reaches the suite's CYFR at its host on
    # that listener (`Cyfr.Test.Instances.route_hosts!/0`), as one the
    # ingress admits does; the loopback listener's reaches it at any host.
    Cyfr.Test.Instances.route_hosts!()

    complete = fn entry ->
      ticket = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

      Arca.Cache.put(
        PrismWeb.PasskeyController.ticket_key(Cyfr.Test.Instances.a(), ticket),
        %{session_token: "tok-entry", browser_binding: binding, entry: :loopback},
        60_000
      )

      case entry do
        :proxy -> at(build_conn(), :a)
        :loopback -> Sanctum.ClientIp.put_ingress(build_conn(), :loopback)
      end
      |> init_test_session(%{"_csrf_token" => binding})
      |> get("/auth/passkey/complete/" <> ticket)
    end

    refused = complete.(:proxy)
    assert redirected_to(refused) == "/login"
    assert get_session(refused, SignInResponse.session_key()) == nil

    completed = complete.(:loopback)
    assert redirected_to(completed) == "/"
    assert get_session(completed, SignInResponse.session_key()) == "tok-entry"
  end

  describe "respond/3 — a proceed" do
    test "a ticket's token becomes the session and the console root is the landing" do
      conn =
        SignInResponse.respond(browser_conn(), :proceed, session: {:token, "tok-1"})

      assert redirected_to(conn) == "/"
      assert get_session(conn, SignInResponse.session_key()) == "tok-1"
    end

    test "a sign-in that names an athanor's page lands there" do
      to = "/a/@ivy/workspace/sth_1"

      conn =
        SignInResponse.respond(browser_conn(), :proceed, session: {:token, "tok-3"}, to: to)

      assert redirected_to(conn) == to
      assert get_session(conn, SignInResponse.session_key()) == "tok-3"
    end

    test "the anonymous session is cleared before the token is written" do
      conn =
        %{"_csrf_token" => "planted"}
        |> browser_conn()
        |> SignInResponse.respond(:proceed, session: {:token, "tok-2"})

      assert get_session(conn, "_csrf_token") == nil
      assert get_session(conn, SignInResponse.session_key()) == "tok-2"
    end

    test "nothing beside the session is written: no provider token is kept" do
      conn = SignInResponse.respond(browser_conn(), :proceed, session: {:token, "tok-3"})

      assert conn.resp_cookies == %{}
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :info) == nil
    end

    test "a response without flash still lands" do
      conn =
        build_conn()
        |> admitted()
        |> init_test_session(%{})
        |> SignInResponse.respond(:proceed, session: {:token, "tok-4"})

      assert redirected_to(conn) == "/"
      refute Map.has_key?(conn.assigns, :flash)
    end
  end
end
