# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule MultiTenantIsolationTest do
  @moduledoc """
  Cross-athanor isolation smoke test.

  Checks isolation across shared row and blob stores. Reads must use the
  caller's athanor through query scoping and storage path authorization.

  This test exercises the *real* `Sanctum.Webhook` / `Sanctum.ApiKey` /
  `Sanctum.Vault` / `Arca` API with two athanor contexts and confirms that
  reads from one never return what the other created.
  """

  use ExUnit.Case, async: false

  alias Arca.Test.UnitFixtures
  alias Sanctum.Tenancy.Athanors

  @permissions [:execute, :storage_read, :storage_write, :vault_read, :admin]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    instance = Arca.Test.SuiteBoot.instance()

    {:ok, athanor_a} =
      Athanors.create(instance, %{
        name: "Alpha",
        slug: "alpha",
        owner_user_id: "u_a",
        created_by: "u_a"
      })

    {:ok, athanor_b} =
      Athanors.create(instance, %{
        name: "Beta",
        slug: "beta",
        owner_user_id: "u_b",
        created_by: "u_b"
      })

    # Two athanor contexts; the same namespace on both, because identity is
    # not what separates them.
    ctx_a =
      Sanctum.Context.build(
        instance: instance,
        user_id: "u_a",
        athanor_id: athanor_a.id,
        permissions: @permissions,
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true
      )

    ctx_b =
      Sanctum.Context.build(
        instance: instance,
        user_id: "u_b",
        athanor_id: athanor_b.id,
        permissions: @permissions,
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true
      )

    # Webhook creation validates target_ref existence athanor-scoped, so the
    # target must be registered in each athanor — and binds a consented
    # profile, seeded per athanor (the consent source partitions by athanor).
    Sanctum.Test.EntryHelpers.register_test_entry("h", "1.0.0", "r", %{}, ctx_a)
    Sanctum.Test.EntryHelpers.register_test_entry("h", "1.0.0", "r", %{}, ctx_b)
    # A profile id is a primary key: each athanor's profile is its own row
    # with its own id, and a webhook names the one in its own tenant.
    prof_a = Sanctum.Test.ConsentFixtures.bindable_profile(ctx_a, "r:local.h")
    prof_b = Sanctum.Test.ConsentFixtures.bindable_profile(ctx_b, "r:local.h")

    {:ok, a: ctx_a, b: ctx_b, prof_a: prof_a, prof_b: prof_b}
  end

  describe "Sanctum.Webhook isolation" do
    test "list/1 from athanor A does not return webhooks created in athanor B",
         %{a: ctx_a, b: ctx_b, prof_a: prof_a, prof_b: prof_b} do
      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx_a, %{
          name: "hk_a",
          replay_protection: "none",
          target_ref: "r:local.h",
          function: "api#run",
          profile_id: prof_a
        })

      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx_b, %{
          name: "hk_b",
          replay_protection: "none",
          target_ref: "r:local.h",
          function: "api#run",
          profile_id: prof_b
        })

      {:ok, list_a} = Sanctum.Webhook.list(ctx_a)
      {:ok, list_b} = Sanctum.Webhook.list(ctx_b)

      names_a = Enum.map(list_a, & &1.name)
      names_b = Enum.map(list_b, & &1.name)

      assert "hk_a" in names_a
      refute "hk_b" in names_a

      assert "hk_b" in names_b
      refute "hk_a" in names_b
    end

    test "get/2 from athanor A returns :not_found for athanor B's webhook",
         %{a: ctx_a, b: ctx_b, prof_b: prof_b} do
      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx_b, %{
          name: "private",
          replay_protection: "none",
          target_ref: "r:local.h",
          function: "api#run",
          profile_id: prof_b
        })

      assert {:error, :not_found} = Sanctum.Webhook.get(ctx_a, "private")
    end

    test "the same name in two athanors is allowed and the two never collide",
         %{a: ctx_a, b: ctx_b, prof_a: prof_a, prof_b: prof_b} do
      assert {:ok, %{slug: slug_a}} =
               Sanctum.TestContext.create_webhook(ctx_a, %{
                 name: "shared",
                 replay_protection: "none",
                 target_ref: "r:local.h",
                 function: "api#run",
                 profile_id: prof_a
               })

      assert {:ok, %{slug: slug_b}} =
               Sanctum.TestContext.create_webhook(ctx_b, %{
                 name: "shared",
                 replay_protection: "none",
                 target_ref: "r:local.h",
                 function: "api#run",
                 profile_id: prof_b
               })

      refute slug_a == slug_b

      {:ok, hk_a} = Sanctum.Webhook.get(ctx_a, "shared")
      {:ok, hk_b} = Sanctum.Webhook.get(ctx_b, "shared")
      assert hk_a.slug == slug_a
      assert hk_b.slug == slug_b
    end
  end

  describe "Sanctum.ApiKey isolation" do
    # A key is issued only by a person this server knows, in the athanor
    # that is theirs, against the standing their rows were read at: each
    # context is a person working in their own.
    defp issuers(ctx_a, ctx_b), do: {issuer!(ctx_a, "u_a"), issuer!(ctx_b, "u_b")}

    defp issuer!(ctx, key) do
      {ctx, user} =
        Sanctum.TestContext.person!(%{ctx | user_id: "github|https://github.com|" <> key})

      Sanctum.TestContext.issuer!(%{ctx | athanor_id: Sanctum.Test.People.athanor!(user).id})
    end

    test "list/1 from athanor A does not return athanor B's keys", %{a: ctx_a, b: ctx_b} do
      {ctx_a, ctx_b} = issuers(ctx_a, ctx_b)

      {:ok, _} =
        Sanctum.TestContext.create_key(ctx_a, %{name: "key_a", scope: []})

      {:ok, _} =
        Sanctum.TestContext.create_key(ctx_b, %{name: "key_b", scope: []})

      {:ok, list_a} = Sanctum.ApiKey.list(ctx_a)
      {:ok, list_b} = Sanctum.ApiKey.list(ctx_b)

      names_a = Enum.map(list_a, & &1.name)
      names_b = Enum.map(list_b, & &1.name)

      assert "key_a" in names_a
      refute "key_b" in names_a

      assert "key_b" in names_b
      refute "key_a" in names_b
    end

    test "the same key name is allowed in both athanors", %{a: ctx_a, b: ctx_b} do
      {ctx_a, ctx_b} = issuers(ctx_a, ctx_b)
      attrs = %{name: "same", scope: []}
      assert {:ok, _} = Sanctum.TestContext.create_key(ctx_a, attrs)
      assert {:ok, _} = Sanctum.TestContext.create_key(ctx_b, attrs)
    end
  end

  describe "Arca.Execution isolation" do
    test "list/1 for athanor A never returns athanor B's executions",
         %{a: ctx_a, b: ctx_b} do
      common_user = "user_shared"

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "exec_t1_" <> Integer.to_string(System.unique_integer([:positive])),
          reference: "r:local.h",
          input_hash: "ih1",
          user_id: common_user,
          athanor_id: ctx_a.athanor_id,
          status: "running",
          function: "api#run",
          started_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
        })

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: "exec_t2_" <> Integer.to_string(System.unique_integer([:positive])),
          reference: "r:local.h",
          input_hash: "ih2",
          user_id: common_user,
          athanor_id: ctx_b.athanor_id,
          status: "running",
          function: "api#run",
          started_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
        })

      list_a = Arca.Execution.list(Prima.Actor.in_athanor(ctx_a.instance, ctx_a.athanor_id), [])
      list_b = Arca.Execution.list(Prima.Actor.in_athanor(ctx_b.instance, ctx_b.athanor_id), [])

      assert list_a != []
      assert list_b != []
      assert Enum.all?(list_a, &(&1.athanor_id == ctx_a.athanor_id))
      assert Enum.all?(list_b, &(&1.athanor_id == ctx_b.athanor_id))
    end

    test "list/2 for an actor without an athanor is refused, not a cross-athanor read" do
      instance = Arca.Test.SuiteBoot.instance()
      assert {:error, :no_athanor} = Arca.Execution.list(%Prima.Actor{instance: instance}, [])

      assert {:error, :no_athanor} =
               Arca.Execution.list(%Prima.Actor{instance: instance, athanor_id: ""}, [])
    end
  end

  # Vault entries are the only credential store, so the credential-store
  # isolation smoke lives here.
  # Where the cases' entries may go; none is ever sent.
  @destination %{"hosts" => ["api.example.com"]}

  describe "Sanctum.Vault isolation" do
    test "athanor A cannot read or enumerate athanor B's vault entries", %{a: ctx_a, b: ctx_b} do
      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx_a, %{
          name: "shared-name",
          kind: "api_key",
          destination: @destination
        })

      {:ok, _} =
        Sanctum.TestContext.create_vault(ctx_b, %{
          name: "shared-name",
          kind: "api_key",
          destination: @destination
        })

      {:ok, b_only} =
        Sanctum.TestContext.create_vault(ctx_b, %{
          name: "b-only",
          kind: "api_key",
          destination: @destination
        })

      {:ok, list_a} = Sanctum.Vault.list(ctx_a)
      names_a = Enum.map(list_a, & &1.name)
      assert "shared-name" in names_a
      refute "b-only" in names_a

      # Storage-level get is athanor-keyed: B's entry id is invisible
      # through A's athanor.
      assert {:error, :not_found} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx_a), b_only.id)
      assert {:ok, _} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx_b), b_only.id)
    end

    test "no Sanctum.Vault verb reaches another athanor's entry by id",
         %{a: ctx_a, b: ctx_b} do
      {:ok, b_entry} =
        Sanctum.TestContext.create_vault(ctx_b, %{
          name: "b-cred",
          kind: "api_key",
          destination: @destination
        })

      # The id must not resolve through any verb — read, rename, revoke,
      # rotate or delete.
      assert {:error, :not_found} = Sanctum.Vault.rename(ctx_a, b_entry.id, "stolen")
      assert {:error, :not_found} = Sanctum.Vault.revoke(ctx_a, b_entry.id)
      assert {:error, :not_found} = Sanctum.Vault.delete(ctx_a, b_entry.id)

      assert {:error, _} =
               Sanctum.TestContext.rotate_vault(ctx_a, %{
                 id: b_entry.id,
                 fields: %{"k" => "v"},
                 expected_payload_rev: 0
               })

      # And the consent walk cannot bind it: the commit-side entry fetch is
      # athanor-keyed too.
      assert {:error, :not_found} =
               Arca.VaultStorage.get(Sanctum.Context.actor(ctx_a), b_entry.id)

      # The owner athanor still sees it untouched.
      assert {:ok, row} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx_b), b_entry.id)
      assert row.status == "active"
      assert row.name == "b-cred"
    end
  end

  describe "Arca blob isolation" do
    test "an athanor's private tree is invisible to another athanor", %{a: ctx_a, b: ctx_b} do
      :ok = Arca.put(Sanctum.Context.actor(ctx_a), ["data", "secret.txt"], "for A only")

      assert {:ok, "for A only"} = Arca.get(Sanctum.Context.actor(ctx_a), ["data", "secret.txt"])
      assert {:error, :not_found} = Arca.get(Sanctum.Context.actor(ctx_b), ["data", "secret.txt"])
      refute Arca.exists?(Sanctum.Context.actor(ctx_b), ["data", "secret.txt"])
    end

    test "the entries tree is tenant-relative: the same spelling is each athanor's own",
         %{a: ctx_a, b: ctx_b} do
      # An entry lands as a committed unit, the one way a unit lands.
      unit =
        UnitFixtures.tenant_entry!(ctx_a, "r", "local", "tool", "1.0.0",
          files: [{"x.txt", "compiled"}]
        )

      path = unit ++ ["x.txt"]

      # b's context addresses b's tree — a's bytes are unreachable, not
      # merely refused: no path spelling names another athanor.
      assert {:ok, "compiled"} = Arca.get(Sanctum.Context.actor(ctx_a), path)
      assert {:error, :not_found} = Arca.get(Sanctum.Context.actor(ctx_b), path)
      refute Arca.exists?(Sanctum.Context.actor(ctx_b), path)
      assert {:error, :not_found} = Arca.delete(Sanctum.Context.actor(ctx_b), path)

      # b's own unit at the same spelling is b's alone, and b's write
      # inside it reaches no byte of a's.
      assert ^unit =
               UnitFixtures.tenant_entry!(ctx_b, "r", "local", "tool", "1.0.0",
                 files: [{"x.txt", "b's first"}]
               )

      assert :ok = Arca.put(Sanctum.Context.actor(ctx_b), path, "b's own")
      assert {:ok, "compiled"} = Arca.get(Sanctum.Context.actor(ctx_a), path)
      assert {:ok, "b's own"} = Arca.get(Sanctum.Context.actor(ctx_b), path)
    end

    test "the seed bundle is readable only by the system", %{a: ctx_a} do
      path = ["seed", "entries", "local", "r", "seed", "1.0.0", "manifest.json"]
      assert {:error, :forbidden} = Arca.get(Sanctum.Context.actor(ctx_a), path)
      assert {:error, :seed_read_only} = Arca.put(Sanctum.Context.actor(ctx_a), path, "{}")
    end
  end

  # An athanor-less context must never reach a shared bucket on a WRITE
  # (insert has no query-side backstop — only the Sanctum-layer
  # require_tenant!/tenant_ok chokepoint and the NOT NULL column protect
  # it). Proven here through the *real* Sanctum API.
  describe "athanor-less write/authorize is refused (fail-closed)" do
    setup do
      # An authenticated context that has not resolved an athanor
      # (Context.build leaves athanor_id nil when none is supplied).
      {:ok,
       unresolved:
         Sanctum.Context.build(
           instance: Arca.Test.SuiteBoot.instance(),
           user_id: "u1",
           namespace: "u1",
           permissions: [:vault_read],
           authenticated: true
         )}
    end

    # The credential store (vault) has no in-module tenant gate: every
    # ingress that can reach Sanctum.Vault (the MCP session plug, the web
    # surface) must pass the require_tenant!/tenant_ok chokepoint first.
    # Pin both halves: the chokepoint refuses the unresolved shape, and the
    # storage layer has no fallback tenant — an athanor-less write cannot
    # land anywhere.
    test "an athanor-less context is refused at the vault ingress chokepoint",
         %{unresolved: ctx} do
      assert {:error, :missing_tenant} = Sanctum.Context.tenant_ok(ctx)

      assert_raise Sanctum.UnauthorizedError, fn ->
        Sanctum.Context.require_tenant!(ctx)
      end

      attrs = %{
        name: "unresolved-probe",
        kind: "api_key",
        status: "active",
        sealed_payload: <<4, 2, "k1", 0>>,
        destination: ~s({"hosts":["api.example.com"],"scheme":"https"})
      }

      # The facade takes the tenant from the actor and has no fallback:
      # an actor with no athanor is a refusal, before any query.
      assert {:error, :no_athanor} =
               Arca.VaultStorage.put(Sanctum.Context.actor(ctx), attrs)

      # And an athanor supplied as an argument is not a tenant at all —
      # neither a context, nor a bare id, nor a value smuggled in the
      # attributes selects one.
      assert_raise FunctionClauseError, fn -> apply(Arca.VaultStorage, :put, [ctx, attrs]) end

      assert_raise ArgumentError, fn ->
        Arca.VaultStorage.put(
          %Prima.Actor{instance: ctx.instance, athanor_id: "ath_other"},
          Map.put(attrs, :athanor_id, "ath_other")
        )
      end
    end

    test "Sanctum.Webhook.create raises at the chokepoint", %{unresolved: ctx} do
      assert_raise Sanctum.UnauthorizedError, fn ->
        Sanctum.Webhook.create(ctx, %{
          name: "wh",
          replay_protection: "none",
          target_ref: "r:local.h",
          function: "api#run"
        })
      end
    end

    test "Context.authorize rejects an athanor-less context on every shape",
         %{unresolved: ctx} do
      record = %{user_id: "someone", athanor_id: "ath_x"}

      assert {:error, _} = Sanctum.Context.authorize(ctx, :write)
      assert {:error, _} = Sanctum.Context.authorize(ctx, :read, {:owned, record})
      assert {:error, _} = Sanctum.Context.authorize(ctx, :read, {:execution, record})
    end

    test "Arca refuses an athanor-less blob path", %{unresolved: ctx} do
      # The facade refuses before any adapter is asked; the raise stays
      # under it, at the backstop a direct adapter call still meets.
      assert {:error, :no_athanor} = Arca.put(Sanctum.Context.actor(ctx), ["data", "x"], "y")
      assert {:error, :no_athanor} = Arca.get(Sanctum.Context.actor(ctx), ["data", "x"])

      assert_raise ArgumentError, fn ->
        Arca.Storage.tenant_segments(Sanctum.Context.actor(ctx))
      end
    end

    test "an athanor-scoped context is still allowed", %{a: ctx} do
      assert ^ctx = Sanctum.Context.require_tenant!(ctx)

      assert {:ok, view} =
               Sanctum.TestContext.create_vault(ctx, %{
                 name: "ok-entry",
                 kind: "api_key",
                 destination: @destination
               })

      {:ok, listed} = Sanctum.Vault.list(ctx)
      assert Enum.any?(listed, &(&1.id == view.id))
    end

    # The require_tenant! chokepoint must EXEMPT scope: :platform. System
    # tasks (retention, audit, the registry CredentialStore that backs
    # Sanctum.Namespace.lookup/1) carry no athanor by design. Without the
    # bypass the chokepoint would *raise* for every system-context op —
    # which would break Namespace.lookup → context_from_metadata → ALL
    # production MCP-plug API-key auth.
    test "a platform/system context bypasses the require_tenant! chokepoint" do
      instance = Arca.Test.SuiteBoot.instance()
      sys = Sanctum.Context.internal(instance, permissions: [:execute])
      assert sys.scope == :platform
      assert is_nil(sys.athanor_id)

      # No raise; context returned unchanged.
      assert ^sys = Sanctum.Context.require_tenant!(sys)

      # Namespace lookup must succeed under the API-key context.
      result = Sanctum.Namespace.lookup(instance, "nobody|x|y")
      assert is_nil(result) or is_binary(result)
    end
  end
end
