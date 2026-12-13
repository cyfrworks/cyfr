# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TenantPolicyTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Arca.Test.SuiteBoot
  alias Sanctum.TenantPolicy
  alias Sanctum.Context

  describe "require_athanor/1" do
    test "rejects nil athanor_id" do
      ctx = %Context{instance: SuiteBoot.instance(), via: :screen, user_id: "u1", athanor_id: nil}
      assert {:error, :missing_tenant} = TenantPolicy.require_athanor(ctx)
    end

    test "rejects empty-string athanor_id" do
      ctx = %Context{instance: SuiteBoot.instance(), via: :screen, user_id: "u1", athanor_id: ""}
      assert {:error, :missing_tenant} = TenantPolicy.require_athanor(ctx)
    end

    test "accepts any non-empty athanor_id — every athanor is gated by membership alone" do
      ctx = %Context{
        instance: SuiteBoot.instance(),
        via: :screen,
        user_id: "u1",
        athanor_id: "ath_home"
      }

      assert :ok = TenantPolicy.require_athanor(ctx)
    end
  end

  describe "verify/2" do
    test ":platform scope bypasses (cross-tenant ops e.g. retention sweeps)" do
      ctx = Sanctum.TestContext.platform(user_id: "u1")
      assert :ok = TenantPolicy.verify(ctx, %{athanor_id: "any"})
    end

    test "rejects nil athanor_id even outside :platform scope" do
      ctx = %Context{instance: SuiteBoot.instance(), via: :screen, user_id: "u1", athanor_id: nil}

      assert {:error, :missing_tenant} = TenantPolicy.verify(ctx, %{athanor_id: "ath_acme"})
    end

    test "enforces tenant equality when athanor_id is set" do
      ctx =
        Context.build(
          instance: SuiteBoot.instance(),
          user_id: "u1",
          athanor_id: "ath_acme",
          via: :screen
        )

      # Match → :ok
      assert :ok = TenantPolicy.verify(ctx, %{athanor_id: "ath_acme"})

      # Mismatch → error
      assert {:error, :tenant_mismatch} = TenantPolicy.verify(ctx, %{athanor_id: "ath_evil"})
    end

    test "a record without an athanor is malformed and refused, never treated as a match" do
      ctx =
        Context.build(
          instance: SuiteBoot.instance(),
          user_id: "u1",
          athanor_id: "ath_acme",
          via: :screen
        )

      log =
        capture_log(fn ->
          assert {:error, :malformed_record} = TenantPolicy.verify(ctx, %{id: "x"})

          assert {:error, :malformed_record} = TenantPolicy.verify(ctx, %{athanor_id: nil})

          assert {:error, :malformed_record} = TenantPolicy.verify(ctx, %{athanor_id: ""})
        end)

      assert log =~ "Record without an athanor refused"
    end
  end
end
