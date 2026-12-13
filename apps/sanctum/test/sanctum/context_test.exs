# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ContextTest do
  # async: false — run serially with an owned sandbox connection
  # (`Arca.Test.Sandbox.setup!/1`) so a concurrent test flipping global
  # shared mode can't strand it.
  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.Unauthorized

  @instance %Prima.Instance{
    id: Prima.Instance.new_id(),
    activation: Prima.Instance.new_activation()
  }

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "local/0" do
    test "returns context with canonical local id and namespace" do
      ctx = Sanctum.TestContext.local()
      assert ctx.user_id == "local|local|testns"
      assert ctx.namespace == "testns"
      # The single-user test context works in the "ath_test" athanor.
      assert ctx.athanor_id == Sanctum.TestContext.athanor_id()
      assert ctx.scope == :athanor
    end

    test "holds every declared permission, never the wildcard" do
      ctx = Sanctum.TestContext.local()
      assert MapSet.equal?(ctx.permissions, MapSet.new(Context.person_permissions()))
      refute MapSet.member?(ctx.permissions, :*)
    end

    test "is authenticated" do
      ctx = Sanctum.TestContext.local()
      assert ctx.authenticated == true
    end

    test "includes new fields" do
      ctx = Sanctum.TestContext.local()
      assert ctx.api_key_id == nil
    end
  end

  describe "for_scheduled/3" do
    test "creates a scheduled context in the given athanor" do
      ctx = Context.for_scheduled(@instance, "user_1", athanor_id: "ath_1")
      assert ctx.user_id == "user_1"
      assert ctx.athanor_id == "ath_1"
      assert ctx.scope == :athanor
      assert ctx.auth_method == :scheduled
    end

    test "requires :athanor_id — a schedule has no default home" do
      assert_raise KeyError, fn -> Context.for_scheduled(@instance, "user_1") end
    end

    test "builds context from map" do
      ctx =
        Context.build(%{
          instance: @instance,
          user_id: "user_1",
          permissions: MapSet.new([:execute]),
          namespace: "testns",
          authenticated: true,
          via: :screen
        })

      assert ctx.user_id == "user_1"
      assert MapSet.member?(ctx.permissions, :execute)
    end

    test "defaults to unauthenticated" do
      ctx = Context.build(instance: @instance, user_id: "user_1", via: :screen)
      assert ctx.authenticated == false
    end

    test "defaults scope to :athanor" do
      ctx = Context.build(instance: @instance, user_id: "user_1", via: :screen)
      assert ctx.scope == :athanor
    end

    test "converts list permissions to MapSet" do
      ctx = Context.build(instance: @instance, permissions: [:a, :b, :c], via: :screen)
      assert MapSet.size(ctx.permissions) == 3
    end

    test "preserves MapSet permissions" do
      perms = MapSet.new([:x, :y])
      ctx = Context.build(instance: @instance, permissions: perms, via: :screen)
      assert ctx.permissions == perms
    end

    test "includes api_key_id" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          api_key_id: "key_123",
          namespace: "testns",
          authenticated: true,
          via: :screen
        )

      assert ctx.api_key_id == "key_123"
    end

    test "keeps the scope it is given" do
      assert Context.internal(@instance, user_id: "u1", via: :system).scope == :platform

      assert Context.build(instance: @instance, user_id: "u1", athanor_id: "ath_1", via: :screen).scope ==
               :athanor
    end
  end

  describe "authenticated field" do
    test "unauthenticated context has authenticated: false" do
      ctx = %Context{
        instance: @instance,
        via: :screen,
        user_id: nil,
        athanor_id: nil,
        permissions: MapSet.new(),
        scope: :athanor,
        authenticated: false
      }

      assert ctx.authenticated == false
    end

    test "default value is false" do
      ctx = %Context{
        instance: @instance,
        via: :screen,
        user_id: "test",
        athanor_id: nil,
        permissions: MapSet.new(),
        scope: :athanor
      }

      assert ctx.authenticated == false
    end
  end

  describe "the confirmation secret" do
    test "is left out of the context's inspection, so no crash report carries it" do
      secret = "cnf_" <> String.duplicate("A", 43)

      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_1",
          confirmation_id: secret,
          via: :screen
        )

      assert ctx.confirmation_id == secret
      refute inspect(ctx) =~ secret
      assert inspect(ctx) =~ "Sanctum.Context"
    end
  end

  describe "has_permission?/2" do
    test "returns true for any permission with the wildcard an admin key may hold" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "usr_admin_key",
          permissions: [:*],
          authenticated: true,
          via: :screen
        )

      assert Context.has_permission?(ctx, :execute)
      assert Context.has_permission?(ctx, :publish)
      assert Context.has_permission?(ctx, :any_random_permission)
    end

    test "a person answers only for declared permissions" do
      ctx = Sanctum.TestContext.local()
      assert Context.has_permission?(ctx, :execute)
      assert Context.has_permission?(ctx, :admin)
      refute Context.has_permission?(ctx, :any_random_permission)
    end

    test "returns true for specific permission when granted" do
      ctx = %Context{
        instance: @instance,
        via: :screen,
        user_id: "test",
        athanor_id: nil,
        permissions: MapSet.new([:execute, :publish]),
        scope: :athanor
      }

      assert Context.has_permission?(ctx, :execute)
      assert Context.has_permission?(ctx, :publish)
      refute Context.has_permission?(ctx, :admin)
    end
  end

  describe "require_permission/2" do
    test "returns :ok when permission granted" do
      ctx = Sanctum.TestContext.local()
      assert :ok == Context.require_permission(ctx, :execute)
    end

    test "returns error with API key hint when auth_method is :api_key" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :api_key,
          via: :screen
        )

      assert {:error, {:missing_permission, :execute} = reason} =
               Context.require_permission(ctx, :execute)

      msg = Unauthorized.message(reason, :api_key)
      assert msg =~ "missing required permission 'execute'"
      assert msg =~ "recreate with --scope execute"
    end

    test "returns error without hint for non-api_key auth" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      assert {:error, {:missing_permission, :execute} = reason} =
               Context.require_permission(ctx, :execute)

      msg = Unauthorized.message(reason)
      assert msg =~ "missing required permission 'execute'"
      refute msg =~ "recreate"
    end
  end

  describe "authorize/3" do
    test "the local context is authorized for every permission it holds" do
      ctx = Sanctum.TestContext.local()
      assert :ok == Context.authorize(ctx, :execute)
      assert :ok == Context.authorize(ctx, :admin)
      record = %{user_id: "other", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "unauthenticated context always denied" do
      ctx = Context.build(instance: @instance, user_id: nil, authenticated: false, via: :screen)
      assert {:error, _} = Context.authorize(ctx, :execute)
    end

    test "permission-only check succeeds with correct permission" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:execute],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      assert :ok == Context.authorize(ctx, :execute)
    end

    test "permission-only check fails without permission" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      assert {:error, _} = Context.authorize(ctx, :execute)
    end

    test "a record of the caller's own in its athanor is authorized" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "u1", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "execution is accessible to any same-tenant member (interchangeable)" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      # u2's record, same athanor — there is no owner gate, so u1 is
      # authorized. Cross-tenant access is still rejected (see tenant tests).
      record = %{user_id: "u2", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "an admin is authorized for another member's record in its athanor" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "admin",
          athanor_id: "ath_test",
          permissions: [:storage_read, :admin],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "other_user", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "authorize/2 shorthand works" do
      ctx = Sanctum.TestContext.local()
      assert :ok == Context.authorize(ctx, :execute)
    end

    test "owned resource check" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      resource = %{user_id: "u1", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, resource})
    end

    test "owned resource is accessible to any same-tenant member" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      resource = %{user_id: "u2", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, resource})
    end
  end

  describe "authorize/3 tenant verification" do
    test "rejects cross-tenant execution access" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_a",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "u1", athanor_id: "ath_b"}

      assert {:error, :tenant_mismatch} =
               Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "allows same-tenant admin access to other user's execution" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "admin_user",
          athanor_id: "ath_a",
          permissions: [:storage_read, :admin],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "other_user", athanor_id: "ath_a"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "platform scope bypasses tenant check" do
      ctx =
        Sanctum.TestContext.platform(
          user_id: "platform_admin",
          permissions: [:storage_read, :*],
          namespace: "testns",
          auth_method: :session
        )

      record = %{user_id: "other_user", athanor_id: "ath_x"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "a context passes the tenant check against a record of its own athanor" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "u1", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end
  end

  describe "authorize/3 malformed tagged resources fail closed" do
    test "{:execution, map} with no :user_id is rejected (not silently downgraded)" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      assert {:error, {:malformed_resource, :execution}} =
               Context.authorize(ctx, :storage_read, {:execution, %{}})
    end

    test "an untagged map carrying an athanor is refused, never downgraded" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      # An untagged tenant-owned record is refused, never read as untenanted.
      record = %{athanor_id: "ath_other", user_id: "u1"}
      assert {:error, :untagged_tenant_resource} = Context.authorize(ctx, :storage_read, record)

      assert {:error, :untagged_tenant_resource} =
               Context.authorize(ctx, :storage_read, %{"athanor_id" => "ath_other"})
    end

    test "{:execution, map} with no :user_id is rejected" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      assert {:error, {:malformed_resource, :execution}} =
               Context.authorize(ctx, :storage_read, {:execution, %{athanor_id: "ath_a"}})
    end

    test "{:tenant, non_map} payload is rejected" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      assert {:error, {:malformed_resource, :tenant}} =
               Context.authorize(ctx, :storage_read, {:tenant, "not-a-map"})
    end

    test "wildcard/admin does NOT bypass per-record tenant check" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "admin_user",
          athanor_id: "ath_a",
          permissions: [:storage_read, :*, :admin],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "other_user", athanor_id: "ath_b"}

      assert {:error, :tenant_mismatch} =
               Context.authorize(ctx, :storage_read, {:execution, record})
    end

    test "well-formed tagged resource still authorized (no regression)" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          athanor_id: "ath_test",
          permissions: [:storage_read],
          namespace: "testns",
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      record = %{user_id: "u1", athanor_id: "ath_test"}
      assert :ok == Context.authorize(ctx, :storage_read, {:execution, record})
    end
  end

  describe "the door a context carries" do
    test "build/1 and internal/2 refuse a context with no door or an unknown one" do
      for attrs <- [[], [via: nil], [via: :tools_call], [via: "screen"]] do
        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Context.build([instance: @instance, user_id: "user_1"] ++ attrs)
        end

        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Context.internal(@instance, attrs)
        end
      end
    end

    test "every value of Prima.Via builds, and the context carries it" do
      for via <- Prima.Via.values() do
        assert %Context{via: ^via} = Context.build(instance: @instance, via: via)
        assert %Context{via: ^via} = Context.internal(@instance, via: via)
      end
    end

    test "a schedule's context comes in by the schedule's door" do
      assert %Context{via: :schedule} =
               Context.for_scheduled(@instance, "user_1", athanor_id: "ath_1")
    end
  end

  describe "build/1 validation" do
    test "rejects invalid scope atom" do
      assert_raise ArgumentError, ~r/invalid scope/, fn ->
        Context.build(instance: @instance, scope: :banana, via: :screen)
      end
    end

    test "rejects non-string user_id" do
      assert_raise ArgumentError, ~r/user_id must be a string or nil/, fn ->
        Context.build(instance: @instance, user_id: 123, via: :screen)
      end
    end

    test "rejects non-string athanor_id" do
      assert_raise ArgumentError, ~r/athanor_id must be a string or nil/, fn ->
        Context.build(instance: @instance, athanor_id: 42, via: :screen)
      end
    end

    test "rejects an empty-string athanor_id — there is no sentinel to coerce into" do
      assert_raise ArgumentError, ~r/athanor_id must be a resolved id or nil/, fn ->
        Context.build(instance: @instance, athanor_id: "", via: :screen)
      end
    end

    test "rejects non-string request_id" do
      assert_raise ArgumentError, ~r/request_id must be a string or nil/, fn ->
        Context.build(instance: @instance, request_id: 999, via: :screen)
      end
    end

    test "rejects non-string api_key_id" do
      assert_raise ArgumentError, ~r/api_key_id must be a string or nil/, fn ->
        Context.build(instance: @instance, api_key_id: 42, via: :screen)
      end
    end

    test "accepts all valid scopes" do
      assert Context.build(instance: @instance, user_id: "u1", scope: :athanor, via: :screen).scope ==
               :athanor

      assert Context.internal(@instance, user_id: "u1", via: :system).scope == :platform
    end

    test "accepts nil for all string fields" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: nil,
          athanor_id: nil,
          request_id: nil,
          api_key_id: nil,
          via: :screen
        )

      assert ctx.user_id == nil
      # nil is the unresolved state; there is no sentinel to default into.
      assert ctx.athanor_id == nil
    end

    test "allows authenticated non-platform context with nil namespace (identity-only)" do
      # A context without a claimed namespace remains valid for tenant storage.
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          scope: :athanor,
          authenticated: true,
          via: :screen
        )

      assert ctx.namespace == nil
      assert ctx.authenticated
    end

    test "allows authenticated non-platform context with empty-string namespace" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          namespace: "",
          scope: :athanor,
          authenticated: true,
          via: :screen
        )

      assert ctx.authenticated
    end

    test "allows nil namespace when authenticated: false (a denied session's shape)" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          scope: :athanor,
          authenticated: false,
          via: :screen
        )

      assert ctx.namespace == nil
      refute ctx.authenticated
    end

    test "allows nil namespace when scope: :platform (system tasks set namespace explicitly)" do
      ctx = Context.internal(@instance, user_id: "system", via: :system)
      assert ctx.namespace == nil
      assert ctx.scope == :platform
    end

    test "accepts authenticated non-platform context with valid namespace" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "u1",
          namespace: "alice",
          scope: :athanor,
          authenticated: true,
          via: :screen
        )

      assert ctx.namespace == "alice"
      assert ctx.authenticated
    end
  end

  describe "construction centralization" do
    test "local/0 produces same result as equivalent build/1" do
      local = Sanctum.TestContext.local()

      built =
        Context.build(
          instance: @instance,
          user_id: "local|local|testns",
          provider: "local",
          namespace: "testns",
          athanor_id: Sanctum.TestContext.athanor_id(),
          permissions: Context.person_permissions(),
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      assert local.user_id == built.user_id
      assert local.athanor_id == built.athanor_id
      assert local.permissions == built.permissions
      assert local.scope == built.scope
      assert local.auth_method == built.auth_method
      assert local.authenticated == built.authenticated
    end

    test "for_scheduled/3 produces same result as equivalent build/1" do
      scheduled =
        Context.for_scheduled(@instance, "user_1", athanor_id: "ath_1")

      built =
        Context.build(
          instance: @instance,
          user_id: "user_1",
          athanor_id: "ath_1",
          permissions: [:execute, :storage_read, :storage_write],
          scope: :athanor,
          auth_method: :scheduled,
          namespace: "testns",
          authenticated: true,
          via: :screen
        )

      assert scheduled.user_id == built.user_id
      assert scheduled.athanor_id == built.athanor_id
      assert scheduled.permissions == built.permissions
      assert scheduled.scope == built.scope
      assert scheduled.auth_method == built.auth_method
      assert scheduled.authenticated == built.authenticated
    end

    test "internal/2 builds the single server-internal context (:system, platform)" do
      ctx = Context.internal(@instance, via: :system)

      assert ctx.auth_method == :system
      assert ctx.scope == :platform
      assert ctx.user_id == "system"
      # namespace is identity-only now; the system context carries no sentinel.
      assert ctx.namespace == nil
      assert ctx.authenticated
    end

    test "internal/2 honors caller coordinates; provenance stays :system" do
      ctx =
        Context.internal(@instance,
          user_id: "u|i|s",
          namespace: "alice",
          scope: :athanor,
          athanor_id: "ath_o1",
          permissions: [:storage_read],
          via: :system
        )

      assert ctx.auth_method == :system
      assert ctx.scope == :athanor
      assert ctx.namespace == "alice"
      assert ctx.athanor_id == "ath_o1"
      assert ctx.permissions == MapSet.new([:storage_read])
      assert ctx.authenticated
    end

    test "for_scheduled/3 keeps :scheduled provenance and delegates to internal/2" do
      scheduled = Context.for_scheduled(@instance, "user_1", athanor_id: "ath_o")

      assert scheduled.auth_method == :scheduled
      assert scheduled.origin == :schedule

      delegated =
        Context.internal(@instance,
          user_id: "user_1",
          namespace: scheduled.namespace,
          athanor_id: "ath_o",
          scope: :athanor,
          auth_method: :scheduled,
          origin: :schedule,
          via: :schedule
        )

      # Single construction path: for_scheduled/3 is byte-identical to the
      # equivalent internal/2 call (only the provenance tag, the origin and
      # the door differ from internal/2's :system defaults).
      assert scheduled == delegated
    end

    test "a paired client, a repeated confirmation and an origin are built, and nothing else is" do
      ctx =
        Context.build(
          instance: @instance,
          user_id: "usr_1",
          auth_method: :device,
          client_id: "pcl_1",
          confirmation_id: "cnf_1",
          origin: :interactive,
          authenticated: true,
          via: :screen
        )

      assert {ctx.auth_method, ctx.client_id, ctx.confirmation_id, ctx.origin} ==
               {:device, "pcl_1", "cnf_1", :interactive}

      plain =
        Context.build(
          instance: @instance,
          user_id: "usr_1",
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      assert {plain.client_id, plain.confirmation_id, plain.origin} == {nil, nil, nil}

      assert_raise ArgumentError, ~r/origin must be a Prima.Origin/, fn ->
        Context.build(instance: @instance, user_id: "usr_1", origin: "interactive", via: :screen)
      end

      assert_raise ArgumentError, ~r/client_id must be a string/, fn ->
        Context.build(instance: @instance, user_id: "usr_1", client_id: 1, via: :screen)
      end

      # An internal context names an origin only when its caller does.
      assert Context.internal(@instance, via: :system).origin == nil
    end

    test "TestContext.local/0 impersonates a logged-in user (:session)" do
      assert Sanctum.TestContext.local().auth_method == :session
    end
  end

  describe "actor/1" do
    @external [
      instance: @instance,
      user_id: "user_1",
      athanor_id: "ath_1",
      request_id: "req_1",
      client_ip: "203.0.113.7",
      permissions: [:execute],
      auth_method: :session,
      via: :screen,
      authenticated: true
    ]

    test "projects an authenticated external context one field each" do
      ctx = Context.build(@external)
      assert tenant_resolved?(Context.actor(ctx))

      assert Context.actor(ctx) == %Prima.Actor{
               instance: @instance,
               athanor_id: "ath_1",
               plane: :external,
               user_id: "user_1",
               request_id: "req_1",
               authenticated: true,
               client_ip: "203.0.113.7",
               scope: :athanor,
               system: false,
               platform_admin: false
             }
    end

    test "projects the platform-admin capability as it stands, widening no scope" do
      admin = Context.build(Keyword.put(@external, :platform_admin, true))

      assert %Prima.Actor{platform_admin: true, scope: :athanor, athanor_id: "ath_1"} =
               Context.actor(admin)

      refute Context.actor(Context.build(@external)).platform_admin
    end

    test "keeps the guest plane a context has entered" do
      external = Context.build(@external)
      guest = Context.enter_guest(external)

      assert Context.actor(guest).plane == :guest
      assert %{Context.actor(guest) | plane: :external} == Context.actor(external)
    end

    test "the admission a context is inside is not the actor's, and survives the guest plane" do
      ctx = Context.build(Keyword.put(@external, :call_id, "call_1"))

      assert ctx.call_id == "call_1"
      assert Context.actor(ctx) == Context.actor(Context.build(@external))
      refute Map.has_key?(Map.from_struct(Context.actor(ctx)), :call_id)
      assert Context.enter_guest(ctx).call_id == "call_1"

      assert_raise ArgumentError, fn -> Context.build(Keyword.put(@external, :call_id, 1)) end
    end

    test "a context without an athanor projects athanor_id: nil, never a sentinel" do
      for ctx <- [
            Context.build(
              instance: @instance,
              user_id: "user_1",
              permissions: [:execute],
              authenticated: true,
              via: :screen
            ),
            Context.build(instance: @instance, user_id: "user_1", via: :screen),
            Context.internal(@instance, via: :system)
          ] do
        actor = Context.actor(ctx)

        assert is_nil(actor.athanor_id)
        refute tenant_resolved?(actor)
      end
    end

    test "the context stores no duplicate actor field" do
      refute Map.has_key?(%Context{instance: @instance, via: :screen}, :actor)
      refute Map.has_key?(Context.build(@external), :actor)
    end

    test "projects the tenancy scope and the system provenance the stores authorize on" do
      # The server's own contexts: both authorities, so Arca reads across
      # athanors and may mutate the seed and global paths.
      for ctx <- [
            Sanctum.system_context(@instance),
            Sanctum.Context.internal(@instance, via: :system)
          ] do
        actor = Context.actor(ctx)

        assert actor.scope == :platform
        assert actor.system
      end

      # An ordinary established caller has neither.
      ordinary = Context.actor(Context.build(@external))

      assert ordinary.scope == :athanor
      refute ordinary.system
    end

    test "the scope and the system provenance project independently" do
      # An internal task working inside one athanor: system authority, one
      # tenant's rows.
      inside_one =
        Context.actor(
          Sanctum.Context.internal(@instance, athanor_id: "ath_1", scope: :athanor, via: :system)
        )

      assert inside_one.scope == :athanor
      assert inside_one.system
      assert inside_one.athanor_id == "ath_1"

      # Cron is server-constructed and crosses no tenant, and its
      # provenance is not `:system`: it writes no seed or global path.
      scheduled = Context.actor(Context.for_scheduled(@instance, "user_1", athanor_id: "ath_1"))

      assert scheduled.scope == :athanor
      refute scheduled.system

      # Provenance alone never grants the platform read.
      platform_scheduled =
        Context.actor(Sanctum.Context.internal(@instance, auth_method: :scheduled, via: :system))

      assert platform_scheduled.scope == :platform
      refute platform_scheduled.system
    end
  end

  describe "the opening a context acts in" do
    test "build/1 refuses a context without one" do
      assert_raise ArgumentError, ~r/:instance must be a %Prima.Instance/, fn ->
        Context.build(user_id: "u1", via: :screen)
      end

      assert_raise ArgumentError, ~r/:instance must be a %Prima.Instance/, fn ->
        Context.build(%{user_id: "u1", via: :screen})
      end
    end

    test "build/1 refuses a malformed one" do
      assert_raise ArgumentError, ~r/:instance must be a %Prima.Instance/, fn ->
        Context.build(instance: nil, user_id: "u1", via: :screen)
      end

      assert_raise ArgumentError, ~r/:instance must be a %Prima.Instance/, fn ->
        Context.build(instance: Map.from_struct(@instance), user_id: "u1", via: :screen)
      end

      assert_raise ArgumentError, ~r/:instance must be a %Prima.Instance/, fn ->
        Context.build(instance: %{@instance | id: 1}, user_id: "u1", via: :screen)
      end

      assert_raise ArgumentError, ~r/:instance must be a %Prima.Instance/, fn ->
        Context.build(instance: %{@instance | activation: nil}, user_id: "u1", via: :screen)
      end
    end

    test "a context struct is never made without one" do
      assert_raise ArgumentError, ~r/:instance/, fn -> struct!(Context, []) end
    end

    test "build/1, internal/2 and for_scheduled/3 carry the one they are given" do
      other = new_instance()
      refute other == @instance

      for instance <- [@instance, other] do
        assert Context.build(instance: instance, user_id: "u1", via: :screen).instance == instance
        assert Context.internal(instance, via: :system).instance == instance

        assert Context.internal(instance, athanor_id: "ath_1", scope: :athanor, via: :system).instance ==
                 instance

        assert Context.for_scheduled(instance, "user_1", athanor_id: "ath_1").instance == instance
      end
    end

    test "actor/1 carries the context's into the actor" do
      for instance <- [@instance, new_instance()] do
        assert Context.actor(Context.build(instance: instance, user_id: "u1", via: :screen)).instance ==
                 instance

        assert Context.actor(Context.internal(instance, via: :system)).instance == instance
      end
    end
  end

  defp new_instance,
    do: %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}

  # The clause a facade that takes the actor matches: a resolved tenant is a
  # binary, and nothing else is admitted before a query.
  defp tenant_resolved?(%Prima.Actor{athanor_id: id}) when is_binary(id), do: true
  defp tenant_resolved?(%Prima.Actor{}), do: false
end
