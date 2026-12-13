# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AuthTenantResolutionTest do
  @moduledoc """
  Fresh login contexts must resolve the person's athanor with force: true before tenant-scoped operations.

  `Sanctum.Context.build/1` leaves `athanor_id` nil when none is supplied, so an
  unresolved context is rejected by the tenant gate — the auth path is
  responsible for resolving it.
  """
  # async: false — global :tenancy_resolver_override mutation.
  use ExUnit.Case, async: false

  alias Arca.Schemas.User
  alias Sanctum.Context
  alias Sanctum.Tenancy

  setup tags do
    # Isolate from other tests' committed rows: resolve_status reads the
    # person's row and the athanor they own.
    Arca.Test.Sandbox.setup!(tags)

    original_override = Application.get_env(:sanctum, :tenancy_resolver_override)

    on_exit(fn ->
      if original_override,
        do: Application.put_env(:sanctum, :tenancy_resolver_override, original_override),
        else: Application.delete_env(:sanctum, :tenancy_resolver_override)
    end)

    :ok
  end

  describe "resolve_status/2 with force: true" do
    test "resolves a freshly-built (athanor-less) context via the resolver" do
      Application.put_env(:sanctum, :tenancy_resolver_override, Sanctum.Test.OtherAthanorResolver)

      # A freshly built context: Context.build/1 leaves athanor_id nil.
      ctx = oauth_shaped_context()
      assert ctx.athanor_id == nil, "Context.build/1 should leave athanor_id unresolved"

      {:ok, result} = Tenancy.resolve_status(ctx, force: true)
      assert result.athanor_id == "ath_other"
    end

    test "without force, no-ops when ctx already carries an athanor_id (per-request safety net)" do
      Application.put_env(:sanctum, :tenancy_resolver_override, Sanctum.Test.OtherAthanorResolver)

      # A context whose athanor was already resolved at session-create time.
      ctx = %{oauth_shaped_context() | athanor_id: "ath_acme"}

      {:ok, result} = Tenancy.resolve_status(ctx)
      assert result.athanor_id == "ath_acme"
    end
  end

  describe "the platform administrator's mark is the first person's, and resolution only reads it" do
    test "the installation's first person holds the capability; resolution mints nothing" do
      Application.delete_env(:sanctum, :tenancy_resolver_override)
      ctx = oauth_shaped_context()

      # Resolution alone mints nothing.
      assert {:error, :not_standing} = Tenancy.resolve_status(ctx, force: true)
      assert {:error, :not_found} = Tenancy.Users.get(ctx.instance, ctx.user_id)

      # The setup admission's mint writes the mark on the first person's row.
      first = Sanctum.Test.People.first!()

      {:ok, result} = Tenancy.resolve_status(%{ctx | user_id: first.id}, force: true)
      assert result.platform_admin
      assert result.scope == :athanor
      assert %User{platform_admin_at: %DateTime{}} = Arca.Repo.get!(User, first.id)

      # Everyone after them is admitted without it.
      {:ok, later} =
        Sanctum.Test.People.linked(%{
          id: ctx.user_id,
          provider: "github",
          email: ctx.email,
          verified: true
        })

      {:ok, result} = Tenancy.resolve_status(%{ctx | user_id: later.id}, force: true)
      refute result.platform_admin
      assert %User{platform_admin_at: nil} = Arca.Repo.get!(User, later.id)
    end

    test "an id with no person row is refused, and resolution writes none" do
      Application.delete_env(:sanctum, :tenancy_resolver_override)
      ctx = oauth_shaped_context()

      for user_id <- [ctx.user_id, "usr_never-seen"] do
        assert {:error, :not_standing} =
                 Tenancy.resolve_status(%{ctx | user_id: user_id}, force: true)

        assert {:error, :not_found} = Tenancy.Users.get(ctx.instance, user_id)
      end

      # One of the server's own principals has no row, and resolves with
      # no binding.
      assert {:ok, %{credential_binding: nil}} =
               Tenancy.resolve_status(%{ctx | user_id: "_seed"}, force: true)
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp oauth_shaped_context do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: "github|https://github.com|12345",
      email: "tester@example.com",
      provider: "github",
      namespace: "testns",
      # Athanor-less, as a sign-in builds it — resolved from the person.
      athanor_id: nil,
      permissions: [:*],
      via: :screen
    )
  end
end
