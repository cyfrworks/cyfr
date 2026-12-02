# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TenantScopeSSOTTest do
  @moduledoc """
  Webhook + ApiKey derive their athanor through the single tenant gate
  (`Sanctum.Context.require_tenant!/1` → `Sanctum.TenantPolicy`), and the
  storage layer scopes every query through `Arca.QueryHelpers.where_tenant/2`.

  A resolved context reads and writes its own athanor's rows; an
  athanor-less (pre-resolution) context is refused, never silently scoped
  to some default bucket — there is none.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 1]

  alias Sanctum.{ApiKey, Context, Webhook}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # A person resolved into their own athanor, the one they issue in.
    {person, user} =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "github|https://github.com|s1-u",
        namespace: "ns",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )
      |> Sanctum.TestContext.person!()

    own = Sanctum.Test.People.athanor!(user)
    ctx = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})

    # An authenticated context that has not resolved an athanor yet (the
    # transient pre-resolution auth state) — the shape the tenant gate exists
    # to refuse.
    unresolved =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "u-unresolved",
        namespace: "ns",
        athanor_id: nil,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )

    {:ok, ctx: ctx, unresolved: unresolved}
  end

  describe "a resolved context" do
    test "ApiKey create/get/list work and are tenant-scoped", %{ctx: ctx} do
      {:ok, %{name: "k1"}} = Sanctum.TestContext.create_key(ctx, %{name: "k1"})
      assert {:ok, _} = ApiKey.get(ctx, "k1")
      {:ok, list} = ApiKey.list(ctx)
      assert Enum.any?(list, &(&1.name == "k1"))
    end

    test "Webhook create/get/list work", %{ctx: ctx} do
      Sanctum.Test.EntryHelpers.register_test_entry("h", "1.0.0", "r", %{}, ctx)
      profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.h")

      {:ok, %{name: "h1"}} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: "h1",
          replay_protection: "none",
          target_ref: "r:local.h",
          function: "api#on-push",
          profile_id: profile
        })

      assert {:ok, _} = Webhook.get(ctx, "h1")
      {:ok, list} = Webhook.list(ctx)
      assert Enum.any?(list, &(&1.name == "h1"))
    end
  end

  describe "ApiKey create/2 tenant gate" do
    test "athanor-less context → {:error, :athanor_required}", %{unresolved: ctx} do
      assert ApiKey.create(ctx, %{name: "nope"}) == {:error, :athanor_required}
    end
  end

  describe "ApiKey read/mutate paths enforce the tenant chokepoint" do
    test "get/list/revoke/rotate raise for an athanor-less context", %{unresolved: ctx} do
      assert_raise Sanctum.UnauthorizedError, fn -> ApiKey.get(ctx, "x") end
      assert_raise Sanctum.UnauthorizedError, fn -> ApiKey.list(ctx) end
      assert_raise Sanctum.UnauthorizedError, fn -> ApiKey.revoke(ctx, "x") end
      assert_raise Sanctum.UnauthorizedError, fn -> ApiKey.rotate(ctx, "x") end
    end

    test "a resolved context works", %{ctx: ctx} do
      {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "ok"})
      assert {:ok, _} = ApiKey.get(ctx, "ok")
      assert {:ok, _} = ApiKey.list(ctx)
    end
  end

  describe "Webhook tenant chokepoint" do
    test "athanor-less context is refused", %{unresolved: ctx} do
      assert_raise Sanctum.UnauthorizedError, fn -> Webhook.list(ctx) end
      assert_raise Sanctum.UnauthorizedError, fn -> Webhook.get(ctx, "x") end
    end
  end

  describe "the storage backstops agree with the gate" do
    test "where_tenant/2 scopes by the context's athanor and raises when unresolved",
         %{ctx: ctx, unresolved: unresolved} do
      base = from(k in Arca.Schemas.ApiKey)

      scoped = Arca.QueryHelpers.where_tenant(base, Context.actor(ctx))
      assert inspect(scoped) =~ "athanor_id == ^#{inspect(ctx.athanor_id)}"

      assert_raise ArgumentError, fn ->
        Arca.QueryHelpers.where_tenant(base, Context.actor(unresolved))
      end
    end

    test "tenant_segments/1 is the same athanor, and refuses the unresolved context",
         %{ctx: ctx, unresolved: unresolved} do
      assert Arca.Storage.tenant_segments(Sanctum.Context.actor(ctx)) == [ctx.athanor_id]

      assert_raise ArgumentError, fn ->
        Arca.Storage.tenant_segments(Context.actor(unresolved))
      end
    end

    test "TenantPolicy is the gate both paths delegate to", %{unresolved: unresolved} do
      assert {:error, :missing_tenant} = Sanctum.TenantPolicy.require_athanor(unresolved)
      assert {:error, :missing_tenant} = Sanctum.Context.tenant_ok(unresolved)
    end
  end
end
