# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ExecutionReadAuthorizationTest do
  @moduledoc """
  The execution-events controller delegates to the single authorization
  chokepoint `Sanctum.Context.authorize(ctx, :storage_read, {:execution, exec})`. This
  pins the exact decision the controller relies on: the :storage_read
  permission gate + per-record `verify_tenant` (athanor equality). There is
  no owner gate — athanor members are interchangeable, so any same-tenant member
  with :storage_read may read the record; cross-tenant access is rejected.
  Runtime-free (the HTTP route is exercised by the controller suite).
  """
  use ExUnit.Case, async: false

  alias Sanctum.Context

  defp ctx(perms, opts \\ []) do
    Context.build(
      [
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "owner-1",
        namespace: "ns",
        athanor_id: "ath_a",
        permissions: perms,
        scope: :athanor,
        auth_method: :session,
        via: :screen,
        authenticated: true
      ]
      |> Keyword.merge(opts)
    )
  end

  @exec %{user_id: "owner-1", athanor_id: "ath_a"}

  test "the record's creator with :storage_read is authorized" do
    assert Context.authorize(ctx([:storage_read]), :storage_read, {:execution, @exec}) == :ok
  end

  test "the record's creator without :storage_read is refused" do
    assert {:error, _} = Context.authorize(ctx([:execute]), :storage_read, {:execution, @exec})
  end

  test "another member of the same tenant is authorized (members are interchangeable)" do
    other = ctx([:storage_read], user_id: "intruder")
    assert Context.authorize(other, :storage_read, {:execution, @exec}) == :ok
  end

  test "wildcard (:*) is fully authorized (satisfies the storage_read gate)" do
    assert Context.authorize(ctx([:*], user_id: "y"), :storage_read, {:execution, @exec}) == :ok
  end

  test ":admin alone does not pass the storage_read permission gate" do
    # require_permission(:storage_read) runs first, so :admin alone (no
    # storage_read, not :*) is refused — the permission gate is independent of
    # any role and of who created the record.
    assert {:error, _} =
             Context.authorize(ctx([:admin], user_id: "x"), :storage_read, {:execution, @exec})

    # With storage_read present, any member of the tenant is authorized.
    assert Context.authorize(
             ctx([:admin, :storage_read], user_id: "x"),
             :storage_read,
             {:execution, @exec}
           ) ==
             :ok
  end

  test "unauthenticated context is refused" do
    unauth = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
      via: :screen,
      authenticated: false,
      user_id: "owner-1"
    }

    assert {:error, _} = Context.authorize(unauth, :storage_read, {:execution, @exec})
  end

  test "the record's creator in another tenant is refused (per-record verify_tenant)" do
    # Same user_id, different athanor: the creator's id grants nothing —
    # verify_tenant decides, and there is no owner gate after it.
    foreign = %{user_id: "owner-1", athanor_id: "ath_b"}

    assert {:error, _} =
             Context.authorize(ctx([:storage_read]), :storage_read, {:execution, foreign})
  end
end
