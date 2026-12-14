# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.HolderIdentityTest do
  @moduledoc """
  A session stands only on its holder's identity row
  (`Sanctum.Caller.holder_identity/3`): a real session token whose holder
  has no identity row, whatever the id's shape, the server's own
  principals among them, is refused at a console mount; with the row it
  stands; and a store that cannot read the row answers unavailable, never
  a refusal.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1]

  # A person here, and a session of theirs in their own athanor: its
  # token, and the person's id.
  defp seated! do
    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(ctx)
    %{token: session.token, user_id: user.user_id, athanor: athanor}
  end

  # The session's holder with no identity row: the person's row removed,
  # or the stored session renamed to another holder, as a database a
  # restore brought back could leave it.
  defp rowless!(seated, :person) do
    Arca.Repo.delete_all(
      from(p in Arca.Schemas.PersonIdentity, where: p.user_id == ^seated.user_id)
    )

    seated
  end

  defp rowless!(seated, holder) when is_binary(holder) do
    hash = Sanctum.Session.token_hash(seated.token)

    Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
      set: [user_id: holder]
    )

    seated
  end

  # Each holder with no identity row, and where the console mount sends
  # it.
  @holders [
    {"a person", :person, "/login"},
    {"the system principal", "system", "/login?error=no_athanor"},
    {"the seed principal", "_seed", "/login?error=no_athanor"},
    {"a webhook principal", "webhook:wh_holder", "/login?error=no_athanor"},
    {"a made-up id", "github|https://github.com|holder-ghost", "/login"}
  ]

  # The person's identity rows unreadable: the store cannot answer.
  defp outage! do
    Arca.Repo.query!("ALTER TABLE person_identities RENAME TO person_identities_unavailable")
  end

  # The session's cookie, naming the suite's CYFR as its issuer, as
  # sign-in writes it (`CyfrWeb.SessionCookie.put/3`).
  defp signed_in(conn, token) do
    Plug.Test.init_test_session(conn, %{
      session_key() => token,
      instance: Arca.Test.SuiteBoot.instance().id
    })
  end

  describe "a session mounting the console" do
    test "stands on its holder's identity row", %{conn: conn} do
      seated = seated!()
      conn = signed_in(conn, seated.token)

      assert {:ok, _view, _html} = live(conn, athanor_path("/settings", seated.athanor))
    end

    for {label, holder, to} <- @holders do
      test "whose holder is #{label} with no identity row is sent to #{to}", %{conn: conn} do
        seated = rowless!(seated!(), unquote(holder))
        conn = signed_in(conn, seated.token)

        capture_log(fn ->
          assert {:error, {:redirect, %{to: unquote(to)}}} =
                   live(conn, athanor_path("/settings", seated.athanor))
        end)
      end
    end

    test "whose identity row the store cannot read is sent to /login?error=unavailable", %{
      conn: conn
    } do
      seated = seated!()
      conn = signed_in(conn, seated.token)
      outage!()

      capture_log(fn ->
        assert {:error, {:redirect, %{to: "/login?error=unavailable"}}} =
                 live(conn, athanor_path("/settings", seated.athanor))
      end)
    end
  end
end
