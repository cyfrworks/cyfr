# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Policy.EnforcementAuditTest do
  # A policy line stores the runtime facts of its decision.
  use ExUnit.Case, async: false

  alias Sanctum.Policy.Enforcement

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp in_athanor(ctx), do: Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id)

  test "the runtime facts are stored on the row", %{ctx: ctx} do
    :ok =
      Enforcement.record(%{
        ctx: ctx,
        entry_ref: "r:local.gmail",
        event_type: :policy_consultation,
        decision: :allowed,
        execution_id: "exec_audit",
        activation_digest: "sha256:activation",
        dep_ref: "r:local.gmail",
        need: "@ingress",
        cursor_state: "bound:r:local.audited",
        chain: ["r:local.audited", "r:local.gmail"],
        value_source: "vault:vlt_123"
      })

    {:ok, [row]} = Arca.PolicyLog.list(in_athanor(ctx), limit: 1)

    assert row.activation_digest == "sha256:activation"
    assert row.dep_ref == "r:local.gmail"
    assert row.need == "@ingress"
    assert row.cursor_state == "bound:r:local.audited"
    assert row.value_source == "vault:vlt_123"
    # Lists have no native column — text + Jason.
    assert Jason.decode!(row.chain) == ["r:local.audited", "r:local.gmail"]
  end

  test "a record naming no chain carries none of it and records all the same",
       %{ctx: ctx} do
    :ok =
      Enforcement.record(%{
        ctx: ctx,
        entry_ref: "r:local.unconsented",
        event_type: :domain_blocked,
        decision: :denied,
        decision_reason: "domain not allowed"
      })

    {:ok, [row]} = Arca.PolicyLog.list(in_athanor(ctx), limit: 1)

    assert row.chain == nil
    assert row.decision == "denied"
  end
end
