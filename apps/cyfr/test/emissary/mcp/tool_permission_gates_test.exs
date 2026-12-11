# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.MCP.ToolPermissionGatesTest do
  use ExUnit.Case, async: false

  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  defp execute_only_ctx do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: "exec-only",
      athanor_id: "ath_test",
      scope: :athanor,
      permissions: [:execute, :storage_read, :storage_write],
      authenticated: true
    )
  end

  describe "connections management requires :admin" do
    # Denials are asserted through the dispatcher — the permission gate lives
    # in the action annotations, enforced by the catalog, not in the handler.
    test "mutating actions, and reading a connection's config, are denied for an execute-only context" do
      ctx = execute_only_ctx()

      for action <- ~w(create delete enable disable test refresh get) do
        assert {:error, %Prima.Refusal{stage: :admission, reason: reason}} =
                 Sanctum.Gate.call_external("connections", ctx, %{
                   "action" => action,
                   "name" => "some-connection"
                 })

        assert reason == {:missing_permission, :admin},
               "expected admin denial for #{action}, got: #{inspect(reason)}"
      end
    end

    test "the listing stays open to authenticated callers" do
      ctx = execute_only_ctx()

      assert {:ok, %{connections: _}} =
               Emissary.External.Provider.handle(
                 "connections",
                 ctx,
                 %{"action" => "list"}
               )
    end
  end

  describe "programs management requires :admin" do
    # A program's definition binds vault entries to its env, and its
    # operating actions run it, sign it in, open it or reset its home.
    # (`remove_disk` is the platform's, refused before any permission.)
    test "every action of an athanor's program but the listing is denied for an execute-only context" do
      ctx = execute_only_ctx()

      for action <-
            ~w(create update delete get test refresh enable disable restart open reset_home
               upgrade sign_in sign_in_code) do
        assert {:error, %Prima.Refusal{stage: :admission, reason: reason}} =
                 Sanctum.Gate.call_external("programs", ctx, %{
                   "action" => action,
                   "name" => "some-program"
                 })

        assert reason == {:missing_permission, :admin},
               "expected admin denial for #{action}, got: #{inspect(reason)}"
      end
    end

    test "the listing stays open to authenticated callers" do
      ctx = execute_only_ctx()

      assert {:ok, %{programs: _}} =
               Opus.Programs.Operations.handle("programs", ctx, %{"action" => "list"})
    end
  end

  describe "registry identity mutations require :entry_manage" do
    test "namespace/token/member mutations are denied for an execute-only context" do
      ctx = execute_only_ctx()

      for action <-
            ~w(claim_publisher verify_publisher tokens_issue tokens_revoke members_add members_update members_remove) do
        assert {:error, %Prima.Refusal{stage: :admission, reason: reason}} =
                 Sanctum.Gate.call_external("registry", ctx, %{
                   "action" => action,
                   "slug" => "someslug"
                 })

        assert reason == {:missing_permission, :entry_manage},
               "expected entry_manage denial for #{action}, got: #{inspect(reason)}"
      end
    end

    test "whoami stays open" do
      ctx = execute_only_ctx()
      assert {:ok, _identity} = Compendium.Providers.Registry.handle(ctx, %{"action" => "whoami"})
    end
  end

  describe "connections.create rejects plaintext credential headers" do
    defp create_args(headers) do
      %{
        "action" => "create",
        "name" => "hdr-test-#{System.unique_integer([:positive])}",
        "config" => %{"url" => "https://example.com/mcp", "headers" => headers}
      }
    end

    test "a literal authorization header is rejected with an actionable error" do
      ctx = Sanctum.TestContext.local()

      assert {:error, message} =
               Emissary.External.Provider.handle(
                 "connections",
                 ctx,
                 create_args(%{"Authorization" => "Bearer sk-live-plaintext"})
               )

      assert message =~ "vault:ENTRY"
      assert message =~ "Authorization"
    end

    test "credential-shaped custom headers are rejected too" do
      ctx = Sanctum.TestContext.local()

      for header <- ["X-Api-Key", "X-Access-Token", "My-Secret"] do
        assert {:error, _} =
                 Emissary.External.Provider.handle(
                   "connections",
                   ctx,
                   create_args(%{header => "literal-value"})
                 )
      end
    end

    test "vault references and innocuous literals are accepted; secret: refs are not" do
      ctx = Sanctum.TestContext.local()

      # The entry the header names, bound to where the connection is.
      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "my-token",
          kind: "api_key",
          fields: %{"token" => "t-my-token"},
          destination: %{"hosts" => ["example.com"]}
        })

      assert {:ok, _} =
               Emissary.External.Provider.handle(
                 "connections",
                 ctx,
                 create_args(%{
                   "Authorization" => "vault:my-token",
                   "Content-Type" => "application/json",
                   "X-Client-Version" => "1.2.3"
                 })
               )

      for unresolved <- ["secret:my-token", "Token secret:my-token", "Bearer vault:"] do
        assert {:error, message} =
                 Emissary.External.Provider.handle(
                   "connections",
                   ctx,
                   create_args(%{"X-Client-Version" => unresolved})
                 )

        assert message =~ "does not resolve"
        assert message =~ "vault:ENTRY"
      end
    end
  end

  describe "system.notify requires :admin" do
    test "denied for an execute-only context" do
      ctx = execute_only_ctx()

      assert {:error, %Prima.Refusal{stage: :admission, reason: {:missing_permission, :admin}}} =
               Sanctum.Gate.call_external("system", ctx, %{
                 "action" => "notify",
                 "event" => "test.event"
               })
    end

    test "status stays open" do
      ctx = execute_only_ctx()

      assert {:ok, %{status: _}} =
               Sanctum.Providers.System.handle("system", ctx, %{"action" => "status"})
    end
  end
end
