# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.AuthenticateTest do
  @moduledoc """
  Tests for the credential-resolution plug.

  Verifies that a key is the one bearer it admits, and context
  propagation.
  The MCP endpoint's own conformance rules are a separate plug and are
  exercised end-to-end through the pipeline in
  `Emissary.Web.MCPControllerTest`.
  """
  use CyfrWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias CyfrWeb.Plugs.Authenticate

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # The plug as a pipeline mounts it: its options through `init/1`.
  # The plug as a request reaches it through the loopback listener, which
  # tags it (`CyfrWeb.Ingress`) unless the test tagged it itself, and
  # admitted for the suite's CYFR.
  defp authenticate(conn, opts \\ []) do
    conn =
      if Sanctum.ClientIp.ingress(conn),
        do: conn,
        else: Sanctum.ClientIp.put_ingress(conn, :loopback)

    Authenticate.call(admitted(conn), Authenticate.init(Keyword.put_new(opts, :via, :api)))
  end

  # A person admitted by their account, their head cached here
  # (`Sanctum.TestContext.account!/1`), and a session of theirs: what a
  # signed-in browser holds. Answers its token.
  defp signed_in! do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|bearer-#{n}",
        provider: "github",
        email: "bearer#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)
    _account = Sanctum.TestContext.account!(user.id)

    {:ok, session} =
      Sanctum.TestContext.create_session(
        Sanctum.Context.build(
          instance: instance(),
          user_id: user.id,
          athanor_id: athanor.id,
          provider: "passkey",
          permissions: Sanctum.Context.person_permissions(),
          auth_method: :session,
          authenticated: true,
          via: :screen
        )
      )

    # It stands on the screen, where a person acts.
    assert {:ok, %{user_id: user_id}} =
             Sanctum.Caller.establish(instance(), session.token,
               refresh: false,
               entry: :loopback,
               via: :screen
             )

    assert user_id == user.id
    %{token: session.token, athanor_id: athanor.id}
  end

  # What the plug answers `authorization` with: its status, body and
  # challenge, under both renderers a pipeline mounts it with, `/mcp`'s
  # through its door and the run event route's through its own.
  defp answer(conn, authorization) do
    for {via, errors} <- [mcp: Emissary.Web.MCPError, api: CyfrWeb.ApiError] do
      refused =
        conn
        |> recycle()
        |> Sanctum.ClientIp.put_ingress(:loopback)
        |> put_req_header("authorization", authorization)
        |> Map.put(:body_params, %{"method" => "tools/call"})
        |> authenticate(via: via, errors: errors)

      assert refused.halted

      {refused.status, Jason.decode!(refused.resp_body),
       get_resp_header(refused, "www-authenticate")}
    end
  end

  # A key a declared restore suspended is its holder's to learn of: it says
  # it waits and where, a revoked one still says it was revoked, and one
  # this CYFR does not know reads as any wrong key.
  describe "call/2 — a key that waits since a restore" do
    test "says it waits to be re-enabled, and a revoked or unknown key says what it did",
         %{conn: conn} do
      %{athanor_id: athanor_id, token: token} = signed_in!()

      {:ok, ctx} =
        Sanctum.Caller.establish(instance(), token,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      [waits, revoked] =
        for name <- ["waits", "gone"] do
          {:ok, %{api_key: key}} =
            Sanctum.TestContext.confirming(
              ctx,
              &Sanctum.ApiKey.create(&1, %{name: name, scope: []})
            )

          key
        end

      flag! = fn name, set ->
        {1, _} =
          Arca.Repo.update_all(
            from(k in Arca.Schemas.ApiKey,
              where: k.athanor_id == ^athanor_id and k.name == ^name
            ),
            set: set
          )
      end

      flag!.("waits", suspended: true)
      flag!.("gone", suspended: true, revoked: true)

      for {key, said} <- [
            {waits,
             "This API key waits to be re-enabled, since this CYFR was restored from a backup — " <>
               "open CYFR and press Re-enable beside the key, under This CYFR was restored " <>
               "from a backup"},
            {revoked, "API key has been revoked"},
            {"cyfr_sk_invalid123456789012345678", "Invalid API key"}
          ] do
        assert [
                 {401, %{"error" => %{"code" => -33002, "message" => ^said}}, ["Bearer"]},
                 {401, %{"code" => "unauthenticated", "message" => ^said}, ["Bearer"]}
               ] = answer(conn, "Bearer " <> key)
      end
    end
  end

  # A key is the one credential at this plug: a person's session token is
  # refused there as a wrong key is, in the same status, words and
  # challenge, whatever became of the session, so the answer says nothing
  # of which kind it was.
  describe "call/2 — a session token as the bearer" do
    test "is refused as a wrong key is, standing, ended, expired or of another athanor",
         %{conn: conn} do
      wrong_key = answer(conn, "Bearer cyfr_sk_invalid123456789012345678")

      assert [
               {401,
                %{
                  "error" => %{
                    "message" => "Invalid API key",
                    "data" => %{"cyfr/refusalClass" => "unauthenticated"}
                  }
                }, ["Bearer"]},
               {401, %{"code" => "unauthenticated", "message" => "Invalid API key"}, ["Bearer"]}
             ] = wrong_key

      standing = signed_in!()

      ended = signed_in!()
      {:ok, :removed} = Sanctum.Session.destroy(instance(), ended.token, :loopback)

      expired = signed_in!()
      hash = Sanctum.Session.token_hash(expired.token)

      Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

      archived = signed_in!()
      Sanctum.TestContext.archive!(archived.athanor_id)

      for {why, token} <- [
            standing: standing.token,
            ended: ended.token,
            expired: expired.token,
            archived: archived.token,
            no_session: "not-a-real-session-token"
          ] do
        assert answer(conn, "Bearer " <> token) == wrong_key, "#{why} session"
      end
    end

    test "is refused as a wrong key is through the proxy, where its browser holds it",
         %{conn: conn} do
      standing = signed_in!()

      proxied =
        conn
        |> Sanctum.ClientIp.put_ingress(:proxy)
        |> put_req_header("authorization", "Bearer " <> standing.token)
        |> authenticate(errors: Emissary.Web.MCPError)

      wrong_key =
        conn
        |> recycle()
        |> Sanctum.ClientIp.put_ingress(:proxy)
        |> put_req_header("authorization", "Bearer cyfr_sk_invalid123456789012345678")
        |> authenticate(errors: Emissary.Web.MCPError)

      assert {proxied.status, proxied.resp_body} == {wrong_key.status, wrong_key.resp_body}
      assert proxied.status == 401
    end
  end

  describe "call/2 — the ConnCase's key" do
    test "a request with no credential gets an unauthenticated context", %{conn: conn} do
      conn = authenticate(conn)

      refute conn.halted
      ctx = conn.assigns[:context]
      assert ctx.user_id == nil
      assert ctx.permissions == MapSet.new()
      assert ctx.authenticated == false
    end

    test "the key is the test athanor person's, holding every permission a key may hold" do
      conn = conn_for(%{async: false}) |> with_key() |> authenticate()

      refute conn.halted
      ctx = conn.assigns.context
      assert ctx.user_id == Arca.Test.Actor.owner_id()
      assert ctx.athanor_id == Sanctum.TestContext.athanor_id()
      assert ctx.auth_method == :api_key
      assert is_binary(ctx.api_key_id)

      assert Enum.sort(ctx.permissions) ==
               Enum.sort(
                 for {name, _} <- Sanctum.ApiKey.permissions(),
                     do: Sanctum.Atoms.safe_to_permission_atom(name)
               )
    end

    @tag auth: :key
    test "the case's conn carries a key's bearer only under `auth: :key`", %{conn: conn} do
      assert ["Bearer " <> key] = get_req_header(conn, "authorization")

      assert {:ok, ctx} =
               Sanctum.Caller.establish(instance(), {:api_key, key}, entry: :loopback, via: :api)

      assert ctx.user_id == Arca.Test.Actor.owner_id()

      assert get_req_header(conn_for(%{async: false, auth: :none}), "authorization") == []
      assert get_req_header(conn_for(%{async: false}), "authorization") == []
    end

    test "`auth` tagged on an async test raises" do
      assert_raise ArgumentError, ~r/async test/, fn ->
        conn_for(%{async: true, auth: :key})
      end
    end

    test "an unknown `auth` value raises" do
      assert_raise ArgumentError, ~r/unknown `auth` tag :admin/, fn ->
        conn_for(%{async: false, auth: :admin})
      end
    end
  end

  describe "API key authentication" do
    setup do
      # Create a test API key
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())

      {:ok, key_result} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "test-mcp-key"
        })

      {:ok, api_key: key_result.api_key}
    end

    test "a key whose creator names nobody is refused at the plug", %{
      conn: conn,
      api_key: api_key
    } do
      import Ecto.Query
      hash = :crypto.hash(:sha256, api_key)

      for creator <- ["nobody", "usr_nobody", nil] do
        {1, _} =
          Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.key_hash == ^hash),
            set: [created_by: creator]
          )

        result =
          conn
          |> put_req_header("authorization", "Bearer " <> api_key)
          |> authenticate(errors: Emissary.Web.MCPError)

        assert result.halted
        assert result.status == 401
      end
    end

    test "authenticates with valid API key", %{conn: conn, api_key: api_key} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{api_key}")
        |> authenticate()

      refute conn.halted
      ctx = conn.assigns[:context]

      assert ctx.auth_method == :api_key
      # Application keys get default scopes: execute, entry_read, storage_read
      assert ctx.permissions ==
               MapSet.new([:execute, :entry_read, :storage_read])
    end

    test "returns 401 for invalid API key", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer cyfr_sk_invalid123456789012345678")
        |> authenticate(errors: Emissary.Web.MCPError)

      assert conn.halted
      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["message"] =~ "Invalid API key"
    end

    # Every HTTP 401 must include an authentication challenge (RFC 9110).
    test "every 401 carries a WWW-Authenticate challenge", %{conn: conn} do
      for authorization <- [
            "Bearer cyfr_sk_invalid123456789012345678",
            "Bearer not-a-real-session-token"
          ] do
        conn =
          conn
          |> put_req_header("authorization", authorization)
          |> authenticate()

        assert conn.status == 401, "expected 401 for #{authorization}"
        assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
      end
    end

    test "a key authenticates with no session", %{conn: conn, api_key: api_key} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{api_key}")
        |> authenticate()

      refute conn.halted
      assert conn.assigns[:context].auth_method == :api_key
    end

    test "context has authenticated: true for valid API key", %{conn: conn, api_key: api_key} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{api_key}")
        |> authenticate()

      refute conn.halted
      ctx = conn.assigns[:context]
      assert ctx.authenticated == true
    end
  end

  describe "IP address extraction" do
    test "handles empty X-Forwarded-For header gracefully", %{conn: conn} do
      conn =
        conn
        |> put_req_header("x-forwarded-for", "")
        |> authenticate()

      # Should not crash, should use remote_ip fallback
      refute conn.halted
      assert conn.assigns[:context]
    end

    test "handles malformed X-Forwarded-For header", %{conn: conn} do
      conn =
        conn
        |> put_req_header("x-forwarded-for", "not-an-ip, also-not-an-ip")
        |> authenticate()

      # Should not crash, should use remote_ip fallback
      refute conn.halted
      assert conn.assigns[:context]
    end

    test "handles valid X-Forwarded-For with multiple IPs", %{conn: conn} do
      conn =
        conn
        |> put_req_header("x-forwarded-for", "192.168.1.1, 10.0.0.1, 172.16.0.1")
        |> authenticate()

      # Should take first IP
      refute conn.halted
      assert conn.assigns[:context]
    end
  end
end
