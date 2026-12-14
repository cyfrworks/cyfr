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
      auth_method: :session,
      authenticated: true,
      via: :screen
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

    # A key cannot connect a server whatever its scopes, since connecting
    # needs a person signed in: its refusal says that, and sends no one to
    # recreate the key with a scope that would not help.
    test "a key without admin is told connecting needs a person signed in, not a scope to add" do
      key = %{execute_only_ctx() | auth_method: :api_key}

      assert {:error, %Prima.Refusal{stage: :admission, reason: reason}} =
               Sanctum.Gate.call_external("connections", key, %{
                 "action" => "create",
                 "name" => "some-connection",
                 "url" => "https://example.com/mcp"
               })

      assert reason == {:consent_class_required, {:surface_not_permitted, :api_key}}

      assert Sanctum.Refusals.classify(reason, :api_key).message ==
               "Only a person signed in to CYFR can do this; an API key cannot."
    end

    # One sentence answers a key at every act only a person makes, a read
    # among them: it promises no change.
    test "a key reading what the files tool offers is told the read needs a person signed in" do
      key = %{execute_only_ctx() | auth_method: :api_key}

      assert {:error, %Prima.Refusal{stage: :admission, reason: reason}} =
               Sanctum.Gate.call_external("file", key, %{"action" => "offers"})

      assert reason == {:consent_class_required, {:surface_not_permitted, :api_key}}

      assert Sanctum.Refusals.classify(reason, :api_key).message ==
               "Only a person signed in to CYFR can do this; an API key cannot."
    end

    test "the listing stays open to authenticated callers" do
      ctx = execute_only_ctx()

      assert {:ok, %{connections: _}} =
               Opus.ToolServers.Provider.handle(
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
