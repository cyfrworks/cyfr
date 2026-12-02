# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.SessionCookieTest do
  # A cookie names the CYFR that issued it, and a CYFR reads the token of
  # its own cookies only (`CyfrWeb.SessionCookie`). Two CYFRs open side by
  # side hold identical local ids, so a token whose hash B holds, carried
  # in a cookie A signed, finds B's row unless the issuer is checked first.
  # Not `CyfrWeb.ConnCase`, which owns A's sandbox alone: an owner on each
  # opening's pool (`Cyfr.Test.Instances.checkout!/1`).
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import CyfrWeb.ConnCase, only: [at: 2]

  alias Cyfr.Test.Instances

  @endpoint CyfrWeb.Endpoint

  @session_key CyfrWeb.ContextGuard.session_key()

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup %{b: b} = tags do
    Instances.checkout!(tags)
    Instances.route_hosts!()

    # B's own person and their session at B's browser address: the token
    # whose hash B holds.
    person = person!(b)

    ctx =
      Sanctum.Context.build(
        instance: b,
        user_id: person.id,
        provider: "local",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session
      )

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(ctx, Instances.origin(:b))
    %{a: Instances.a(), b: b, token: token}
  end

  test "B's own cookie for the token reaches B's session", %{b: b, token: token} do
    # The control: the token stands at B, so a refusal below is the issuer's.
    conn = build_conn() |> at(:b) |> put_req_cookie("_cyfr_key", cookie(b, token)) |> get("/")

    assert conn.status == 200
  end

  test "a cookie A signed for a token whose hash B holds reaches no session at B",
       %{a: a, token: token} do
    conn = build_conn() |> at(:b) |> put_req_cookie("_cyfr_key", cookie(a, token)) |> get("/")

    assert redirected_to(conn) =~ "/login"
  end

  test "its sign-out at B deletes nothing of B's and clears the cookie",
       %{a: a, b: b, token: token} do
    conn =
      build_conn()
      |> at(:b)
      |> put_req_cookie("_cyfr_key", cookie(a, token))
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
      |> post("/auth/logout")

    assert redirected_to(conn) == "/login?error=signed_out"
    assert %{max_age: 0} = conn.resp_cookies["_cyfr_key"]

    assert {:ok, %Sanctum.Context{}} =
             Sanctum.Session.load_by_hash(b, Sanctum.Session.token_hash(token))
  end

  # The test athanor's owner in B's own file (B is seeded with A's local
  # ids), with their account's identity row, as `Sanctum.TestContext.owner!/0`
  # makes them in A: a session whose holder has none is refused.
  defp person!(b) do
    id = Arca.Test.Actor.owner_id()

    person =
      case Sanctum.Tenancy.Users.get(b, id) do
        {:ok, person} ->
          person

        {:error, :not_found} ->
          now = DateTime.utc_now()

          {:ok, person} =
            Arca.Instance.bind(b, fn ->
              Arca.Test.People.mint(Prima.Actor.system(b), %{
                id: id,
                namespace: Sanctum.TestContext.local().namespace,
                prefs: "{}",
                first_seen_at: now,
                last_seen_at: now,
                created_at: now,
                updated_at: now
              })
            end)

          person
      end

    _account = Arca.Instance.bind(b, fn -> Sanctum.TestContext.account!(id, instance: b) end)
    person
  end

  # The session cookie `instance`'s sign-in writes for `token`, signed as
  # the endpoint signs every cookie: with the server's secret, which no
  # CYFR owns, so the signature alone names no CYFR.
  defp cookie(instance, token) do
    conn =
      build_conn()
      |> Map.put(:secret_key_base, CyfrWeb.Endpoint.config(:secret_key_base))
      |> Plug.Session.call(Plug.Session.init(CyfrWeb.Endpoint.session_options()))
      |> Plug.Conn.fetch_session()
      |> CyfrWeb.SessionCookie.put(instance, token)
      |> Plug.Conn.send_resp(200, "")

    assert Plug.Conn.get_session(conn, @session_key) == token
    conn.resp_cookies["_cyfr_key"].value
  end
end
