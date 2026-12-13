# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Vault.OAuthGrantStandingTest do
  @moduledoc """
  A grant writes a credential only for an actor that still stands where
  it started the grant (`Sanctum.Vault.OAuthGrant.complete/4`): the
  session that authorized it is revalidated, and a context with no session
  is held to the rule an athanor-owned channel stands by. A refusal is
  answered before the provider is asked for anything.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Sanctum.{Caller, Context}
  alias Sanctum.Vault.OAuthGrant

  @redirect "https://cyfr.test/auth/oauth/callback"

  setup tags do
    Arca.Cache.init()
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp person! do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|grant-#{n}",
        provider: "github",
        email: "grant#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    {:ok, session} =
      Sanctum.TestContext.create_session(
        Context.build(
          instance: instance(),
          user_id: user.id,
          provider: "github",
          athanor_id: athanor.id,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )
      )

    {:ok, ctx} =
      Caller.establish(instance(), session.token,
        focus: athanor.id,
        entry: :loopback,
        via: :screen
      )

    ctx
  end

  # The pending record `authorize_url/2` mints for `ctx`. Its token URL is
  # one nothing answers: a grant that got as far as the exchange would say
  # the endpoint is unreachable, not that its actor no longer stands.
  defp pending!(pending) do
    state = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    Sanctum.CyfrCache.put(
      instance(),
      {:vault_oauth_pending, state},
      Map.merge(
        %{
          target: %{
            kind: :new,
            entry_id: nil,
            name: "Mail",
            provider: "google",
            endpoints: %{
              "authorize_url" => "https://accounts.google.com/o/oauth2/v2/auth",
              "token_url" => "https://127.0.0.1:9/token"
            },
            scopes: ["mail"],
            destination: ~s({"hosts":["gmail.googleapis.com"],"scheme":"https"}),
            attach_only: true
          },
          redirect_uri: @redirect,
          code_verifier: "verifier"
        },
        pending
      ),
      120_000
    )

    state
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp for_context(ctx), do: pending!(%{context: ctx, actor: Context.actor(ctx)})

  defp entries(athanor_id) do
    Arca.Repo.all(from(v in Arca.Schemas.VaultEntry, where: v.athanor_id == ^athanor_id))
  end

  test "a session revoked since the grant started writes nothing" do
    ctx = person!()
    state = for_context(ctx)

    Arca.Repo.delete_all(
      from(s in Arca.Schemas.Session, where: s.token_hash == ^ctx.session_token_hash)
    )

    assert {:error, :unauthenticated} = OAuthGrant.complete(instance(), state, "code", @redirect)
    assert entries(ctx.athanor_id) == []
  end

  test "a person denied since the grant started writes nothing" do
    ctx = person!()
    state = for_context(ctx)

    Arca.Repo.update_all(from(u in Arca.Schemas.User, where: u.id == ^ctx.user_id),
      set: [status: "denied"]
    )

    assert {:error, :unauthenticated} = OAuthGrant.complete(instance(), state, "code", @redirect)
    assert entries(ctx.athanor_id) == []
  end

  test "the grant's athanor archived since the grant started writes nothing there" do
    ctx = person!()
    state = for_context(ctx)

    Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
      set: [status: "archived"]
    )

    assert {:error, :unauthenticated} = OAuthGrant.complete(instance(), state, "code", @redirect)
    assert entries(ctx.athanor_id) == []
  end

  test "a store that cannot answer is unavailable, and writes nothing" do
    ctx = person!()
    state = for_context(ctx)
    Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

    assert {:error, :unavailable} = OAuthGrant.complete(instance(), state, "code", @redirect)
  end

  test "a person whose account cannot be confirmed fresh is paused as unavailable" do
    ctx = person!()
    state = for_context(ctx)
    stale_remote!(ctx.user_id)

    {answer, log} =
      ExUnit.CaptureLog.with_log(fn ->
        OAuthGrant.complete(instance(), state, "code", @redirect)
      end)

    # A pause, as when the store cannot answer, never "no longer signed in":
    # the callback answers 503 and the session stands.
    assert {:error, :unavailable} = answer
    assert log =~ "freshness bound"
    assert entries(ctx.athanor_id) == []

    assert Arca.Repo.exists?(
             from(s in Arca.Schemas.Session, where: s.token_hash == ^ctx.session_token_hash)
           )
  end

  # `user_id`'s account head (`Sanctum.TestContext.account!/1`) past its
  # bound, at the suite's directory, which this CYFR cannot reach, on a
  # public CYFR, which pauses a head it cannot refresh.
  defp stale_remote!(user_id) do
    Sanctum.TestContext.change_values!(&%{&1 | exposure: :public})
    %{identifier: identifier} = Sanctum.TestContext.account!(user_id)

    Arca.Repo.update_all(
      from(h in Arca.Schemas.DirectoryHead, where: h.identifier == ^identifier),
      set: [verified_at: DateTime.add(DateTime.utc_now(), -400, :second)]
    )

    :ok
  end

  test "a context with no session is held to the channel rule: an archived athanor writes nothing" do
    ctx = person!()
    sessionless = %{ctx | session_token_hash: nil, credential_binding: nil}
    state = pending!(%{context: sessionless, actor: Context.actor(sessionless)})

    Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
      set: [status: "archived"]
    )

    assert {:error, :unauthenticated} = OAuthGrant.complete(instance(), state, "code", @redirect)
    assert entries(ctx.athanor_id) == []
  end

  test "a standing actor goes on to the exchange" do
    ctx = person!()
    state = for_context(ctx)

    assert {:error, reason} = OAuthGrant.complete(instance(), state, "code", @redirect)
    refute reason in [:unauthenticated, :unavailable]
  end
end
