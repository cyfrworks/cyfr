# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.DeclaredOperationsTest do
  @moduledoc """
  The identity, device and grant operations: each is on the operation
  table with the annotations it is admitted under, and each argument that
  names a subject or narrows a grant is decided, never dropped, so nothing
  reads as narrower, bounded or admitted when it is not.
  """

  use ExUnit.Case, async: false

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  @seed String.duplicate("A", 43)

  # Every action that can ask the person for a fresh confirmation, as its
  # call sites open one (`Sanctum.Consent.Authz.confirm/3` and `check/3`).
  @confirmed ~w(
    vault.create vault.rotate vault.rebind vault.authorize oauth.set_client
    key.create key.rotate key.reenable webhook.create webhook.rotate webhook.reenable
    registry.tokens_issue share.create share.set_audience
    pairing.remove pairing.approve pairing.allow_again
    mcp_servers.create mcp_servers.update mcp_servers.delete mcp_servers.remove_disk
    door.mark_admin door.clear_admin question.answer question.set
  )

  defp operation(tool, action) do
    {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), tool)

    Enum.find(meta.operations, &(&1.action == action)) ||
      flunk("#{tool}.#{action} is not declared")
  end

  defp call(ctx, tool, action, args),
    do: Sanctum.Gate.call_external(tool, ctx, Map.put(args, "action", action))

  describe "the declared operations" do
    test "each that can ask a confirmation declares what a person reads of it, and no other" do
      worded =
        for {tool, {_provider, %{operations: operations}}} <- Sanctum.Catalog.operations(),
            %Prima.Operation{words: %{}} = op <- operations,
            do: "#{tool}.#{op.action}"

      assert length(@confirmed) == 25
      assert Enum.sort(worded) == Enum.sort(@confirmed)
    end

    test "are on the table as they are admitted: interactive, external, never replayed" do
      for tool <- ~w(pairing confirmation) do
        {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), tool)

        for op <- meta.operations do
          assert op.planes == [:external], "#{tool}.#{op.action}"
          assert op.recovery == nil, "#{tool}.#{op.action}"
          assert op.consent == :interactive, "#{tool}.#{op.action}"
          assert op.auth == :required, "#{tool}.#{op.action}"
        end
      end

      for action <- ~w(list end) do
        op = operation("session", action)
        assert op.planes == [:external], "session.#{action}"
        assert op.recovery == nil, "session.#{action}"
        assert op.consent == :interactive, "session.#{action}"
        assert op.auth == :required, "session.#{action}"
      end

      for {tool, action} <- [
            {"pairing", "list"},
            {"session", "list"},
            {"confirmation", "pending"}
          ] do
        assert operation(tool, action).kind == :read, "#{tool}.#{action}"
      end

      refute Map.has_key?(Sanctum.Catalog.operations(), "person")
      refute Map.has_key?(Sanctum.Catalog.operations(), "passkey")

      assert operation("pairing", "remove").kind == :destructive
      assert operation("session", "end").kind == :destructive
    end

    test "a recovery secret and a recovery code are fields the redaction vocabulary keeps out of every log" do
      assert Prima.Sanitizer.sensitive_key?("recovery_secret")
      assert Prima.Sanitizer.sensitive_key?("recovery_code")
      assert Prima.Sanitizer.sensitive_key?("invitation_secret")

      code =
        Prima.RecoveryCode.encode("per_" <> String.duplicate("c", 64), :binary.copy(<<7>>, 32))

      # A recovery secret, a typed code and an answer's `code`, wherever
      # they appear.
      sanitized =
        Prima.Sanitizer.sanitize(%{
          "recovery_secret" => @seed,
          "recovery_code" => code,
          "holder" => %{"recovery_secret" => @seed},
          "answer" => %{"code" => code},
          "setup" => %{"recovery" => %{"code" => code}}
        })

      refute inspect(sanitized) =~ @seed
      refute inspect(sanitized) =~ code
    end
  end

  describe "an argument that names, narrows or bounds" do
    test "a grant's narrowing is decided, and a grant names no origins", %{ctx: ctx} do
      decisions = %{
        "ref" => "r:local.no-such-entry",
        "subset" => %{"r:local.x" => %{"egress" => %{"domains" => []}}}
      }

      # Decoded and carried into the walk, which finds no such entry.
      assert call(ctx, "profile", "preview", %{"decisions" => decisions}) ==
               {:error, "entry_not_found"}

      origins = Map.put(decisions, "origins", ["interactive"])

      assert call(ctx, "profile", "preview", %{"decisions" => origins}) ==
               {:error,
                %Prima.Refusal{
                  class: :invalid_argument,
                  reason: {:invalid_argument, "Unknown field: decisions.origins"},
                  message: "Unknown field: decisions.origins",
                  stage: :admission
                }}
    end

    test "the grant and run reads are answered", %{ctx: ctx} do
      # An athanor that granted nothing reaches nothing
      # (`Sanctum.Providers.ProfileGrantsTest`).
      assert call(ctx, "profile", "grants", %{"domain" => "api.example.com"}) ==
               {:ok,
                %{
                  resource: %{kind: "domain", value: "api.example.com"},
                  grants: [],
                  count: 0,
                  truncated: false
                }}

      # The profile is read first, so an unknown one is refused by name
      # (`Opus.UsageTest`).
      assert call(ctx, "execution", "usage", %{"profile_id" => "prf_1"}) ==
               {:error, {:not_found, "Profile", "prf_1"}}
    end

    test "a narrowing names the limits in their own vocabulary, and the decisions no origins" do
      decisions =
        Enum.find(operation("profile", "preview").args, &(&1.name == "decisions"))

      {:record, fields} = decisions.type
      refute Enum.any?(fields, &(&1.name == "origins"))

      subset = Enum.find(fields, &(&1.name == "subset"))
      assert {:map, %{type: {:record, kinds}}} = subset.type
      assert Enum.map(kinds, & &1.name) == ~w(egress storage tools limits)

      {:record, limits} = Enum.find(kinds, &(&1.name == "limits")).type

      assert Enum.map(limits, & &1.name) ==
               Enum.map(Prima.Limits.fields(), &Atom.to_string/1)
    end
  end
end
