# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.ContextPlaneTest do
  use ExUnit.Case, async: true

  alias Sanctum.Context

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # Guest contexts cannot authorize external-plane operations, including
  # with wildcard permissions. enter_guest/1 only transitions into the guest plane.

  describe "defaults" do
    test "every construction path starts on the external plane" do
      assert Context.build(%{instance: instance(), user_id: "u", via: :screen}).plane == :external
      assert Context.build(instance: instance(), user_id: "u", via: :screen).plane == :external
      assert Context.internal(instance(), user_id: "system", via: :system).plane == :external
      assert Context.for_scheduled(instance(), "u", athanor_id: "ath_test").plane == :external
      assert %Context{instance: instance(), via: :screen}.plane == :external
    end

    test "build/1 rejects unknown planes" do
      assert_raise ArgumentError, ~r/invalid plane/, fn ->
        Context.build(%{instance: instance(), user_id: "u", plane: :internal, via: :screen})
      end

      assert_raise ArgumentError, ~r/invalid plane/, fn ->
        Context.build(%{instance: instance(), user_id: "u", plane: "guest", via: :screen})
      end
    end

    test "build/1 accepts explicit valid planes" do
      assert Context.build(%{instance: instance(), user_id: "u", plane: :guest, via: :screen}).plane ==
               :guest

      assert Context.build(%{instance: instance(), user_id: "u", plane: :external, via: :screen}).plane ==
               :external
    end
  end

  describe "enter_guest/1" do
    test "flips the plane and nothing else" do
      ctx =
        Context.build(%{
          instance: instance(),
          user_id: "u",
          permissions: [:*],
          authenticated: true,
          via: :screen
        })

      guest = Context.enter_guest(ctx)

      assert guest.plane == :guest
      assert %{guest | plane: :external} == ctx
    end

    test "is idempotent and has no inverse" do
      guest =
        Context.enter_guest(Context.build(%{instance: instance(), user_id: "u", via: :screen}))

      assert Context.enter_guest(guest).plane == :guest
      Code.ensure_loaded!(Context)
      refute function_exported?(Context, :leave_guest, 1)
      refute function_exported?(Context, :exit_guest, 1)
    end
  end

  describe "require_permission fails closed on the guest plane" do
    test "a wildcard admin context inside a guest closure authorizes nothing" do
      admin =
        Context.build(%{
          instance: instance(),
          user_id: "u",
          permissions: [:*],
          authenticated: true,
          via: :screen
        })

      assert Context.require_permission(admin, :admin) == :ok

      guest = Context.enter_guest(admin)

      # The raw predicate still holds — it is the in-chain identity
      # conjunct — but the authorization gate does not.
      assert Context.has_permission?(guest, :admin)
      assert {:error, {:guest_plane, :admin}} = Context.require_permission(guest, :admin)
    end

    test "every permission is refused, not just wildcards" do
      guest =
        Context.enter_guest(
          Context.build(%{
            instance: instance(),
            user_id: "u",
            permissions: [:execute, :vault_read],
            via: :screen
          })
        )

      for permission <- [:execute, :vault_read, :entry_read] do
        assert {:error, _} = Context.require_permission(guest, permission)
      end
    end
  end

  describe "require_permission/3 on an in-chain call (the gate providers call)" do
    test "external plane fails closed, exactly like require_permission/2" do
      external =
        Context.build(%{
          instance: instance(),
          user_id: "u",
          permissions: [:execute],
          via: :screen
        })

      assert :ok = Context.require_permission(external, :execute, :in_chain)

      assert {:error, {:missing_permission, :admin}} =
               Context.require_permission(external, :admin, :in_chain)
    end

    test "guest plane uses the identity conjunct, not the plane refusal" do
      guest =
        Context.enter_guest(
          Context.build(%{
            instance: instance(),
            user_id: "u",
            permissions: [:execute],
            via: :screen
          })
        )

      # Allowed when identity carries the permission (authority conjunct is
      # applied upstream at the dispatch chokepoint)...
      assert :ok = Context.require_permission(guest, :execute, :in_chain)
      # ...and refused when it does not — but never with the guest-plane error.
      assert {:error, {:missing_permission, :admin}} =
               Context.require_permission(guest, :admin, :in_chain)
    end
  end
end
