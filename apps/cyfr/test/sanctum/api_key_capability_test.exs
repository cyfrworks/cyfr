# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ApiKeyCapabilityTest do
  use ExUnit.Case, async: false

  alias Sanctum.ApiKey
  alias Sanctum.Consent.Commit
  alias Sanctum.Consent.Plan

  @wasm Cyfr.Test.Guests.wasm(:reagent)
  @digest "sha256:" <> String.duplicate("ab", 32)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "key_capability_#{:rand.uniform(1_000_000)}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    # The person issues in their own athanor, the only one a key of theirs
    # is minted into.
    {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    own = Sanctum.Test.People.athanor!(user)
    {:ok, ctx: Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})}
  end

  defp future, do: DateTime.add(DateTime.utc_now(), 3600, :second)

  describe "minting a capability-bearing key" do
    test "requires the interactive class", %{ctx: ctx} do
      key_ctx = %{ctx | auth_method: :api_key}

      # A key minting a key is asked for its creator's confirmation first, and
      # mints nothing without it.
      assert {:error, {:confirmation_required, _}} =
               ApiKey.create(key_ctx, %{
                 name: "cap-key-denied",
                 consent_capability: %{commit_digest: @digest, expires_at: future()}
               })

      assert {:error, :not_found} =
               Arca.ApiKeyStorage.get_key(Sanctum.Context.actor(ctx), "cap-key-denied")

      assert {:ok, _} =
               Sanctum.TestContext.create_key(ctx, %{
                 name: "cap-key-ok",
                 consent_capability: %{commit_digest: @digest, expires_at: future()}
               })
    end

    test "refuses malformed digests and past expiries", %{ctx: ctx} do
      assert {:error, :invalid_consent_capability} =
               Sanctum.TestContext.create_key(ctx, %{
                 name: "cap-bad-digest",
                 consent_capability: %{commit_digest: "not-a-digest", expires_at: future()}
               })

      past = DateTime.add(DateTime.utc_now(), -60, :second)

      assert {:error, :capability_already_expired} =
               Sanctum.TestContext.create_key(ctx, %{
                 name: "cap-expired",
                 consent_capability: %{commit_digest: @digest, expires_at: past}
               })
    end

    test "an ordinary key stores no capability and reads back nil", %{ctx: ctx} do
      {:ok, _} = Sanctum.TestContext.create_key(ctx, %{name: "plain-key"})
      {:ok, row} = Arca.ApiKeyStorage.get_key(Sanctum.Context.actor(ctx), "plain-key")

      assert row.capability == nil
      assert {:ok, nil} = ApiKey.consent_capability(ctx, row.id)
    end

    test "consent_capability round-trips the envelope", %{ctx: ctx} do
      expires = future()

      {:ok, _} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "cap-roundtrip",
          consent_capability: %{commit_digest: @digest, expires_at: expires}
        })

      {:ok, row} =
        Arca.ApiKeyStorage.get_key(Sanctum.Context.actor(ctx), "cap-roundtrip")

      {:ok, capability} = ApiKey.consent_capability(ctx, row.id)
      assert capability.commit_digest == @digest
      assert DateTime.diff(capability.expires_at, expires) == 0
    end

    test "rotation cannot re-issue a capability the rotator could not mint", %{ctx: ctx} do
      # Rotate is `permission: :admin` and mints no capability of its own, so
      # it must not hand a fresh secret to a row that already bears one:
      # that is the interactive gate above, paid once and spent twice.
      {:ok, _} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "cap-rotate",
          consent_capability: %{commit_digest: @digest, expires_at: future()}
        })

      assert {:error, :capability_key_immutable} =
               Sanctum.TestContext.rotate_key(ctx, "cap-rotate")

      # The refusal leaves the key exactly as it was — a refused rotation is
      # not a silent revocation.
      {:ok, row} = Arca.ApiKeyStorage.get_key(Sanctum.Context.actor(ctx), "cap-rotate")
      assert {:ok, capability} = ApiKey.consent_capability(ctx, row.id)
      assert capability.commit_digest == @digest
    end

    test "an ordinary key still rotates", %{ctx: ctx} do
      {:ok, %{api_key: original}} = Sanctum.TestContext.create_key(ctx, %{name: "plain-rotate"})

      assert {:ok, %{api_key: rotated}} = Sanctum.TestContext.rotate_key(ctx, "plain-rotate")
      assert rotated != original
    end
  end

  describe "the scoped-automation walk" do
    defp publish!(ctx, name) do
      {:ok, component} =
        Compendium.Registry.publish_bytes(
          ctx,
          @wasm,
          %{
            name: name,
            version: "1.0.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      component
    end

    test "a caveated key commits exactly its pinned digest", %{ctx: ctx} do
      publish!(ctx, "cap-walk")
      key_ctx = %{ctx | auth_method: :api_key}

      # Stage as the automation would: plan + preview are open to keys.
      {:ok, plan} = Plan.plan(key_ctx, %{ref: "r:local.cap-walk"})
      decisions = %{ref: "r:local.cap-walk"}
      {:ok, preview} = Commit.preview(key_ctx, decisions)

      # The interactive operator mints the capability for THIS digest.
      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "cap-walk-key",
          consent_capability: %{commit_digest: preview.commit_digest, expires_at: future()}
        })

      # The commit rereads the key that authenticated it, so it runs under
      # the context the key itself establishes.
      {:ok, key_ctx} = Sanctum.Caller.establish({:api_key, raw})
      {:ok, capability} = ApiKey.consent_capability(key_ctx, key_ctx.api_key_id)

      assert {:ok, committed} =
               Commit.commit(
                 key_ctx,
                 %{
                   decisions: decisions,
                   plan_token: plan.plan_token,
                   proof: preview.proof,
                   commit_digest: preview.commit_digest,
                   expected_consent_revision: 0
                 },
                 key_capability: capability
               )

      {:ok, head, _refs} =
        Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), committed.profile_id)

      assert head.granted_via == "scoped_key"
    end

    test "a capability for a different digest is refused", %{ctx: ctx} do
      publish!(ctx, "cap-wrong")
      key_ctx = %{ctx | auth_method: :api_key}

      {:ok, plan} = Plan.plan(key_ctx, %{ref: "r:local.cap-wrong"})
      decisions = %{ref: "r:local.cap-wrong"}
      {:ok, preview} = Commit.preview(key_ctx, decisions)

      assert {:error, :capability_digest_mismatch} =
               Commit.commit(
                 key_ctx,
                 %{
                   decisions: decisions,
                   plan_token: plan.plan_token,
                   proof: preview.proof,
                   commit_digest: preview.commit_digest,
                   expected_consent_revision: 0
                 },
                 key_capability: %{commit_digest: @digest, expires_at: future()}
               )
    end

    test "overrides are refused from any key, capability or not", %{ctx: ctx} do
      publish!(ctx, "cap-override")
      key_ctx = %{ctx | auth_method: :api_key}

      {:ok, plan} = Plan.plan(key_ctx, %{ref: "r:local.cap-override"})
      decisions = %{ref: "r:local.cap-override", override: true}
      {:ok, preview} = Commit.preview(key_ctx, decisions)

      assert {:error, :override_requires_interactive} =
               Commit.commit(
                 key_ctx,
                 %{
                   decisions: decisions,
                   plan_token: plan.plan_token,
                   proof: preview.proof,
                   commit_digest: preview.commit_digest,
                   expected_consent_revision: 0
                 },
                 key_capability: %{commit_digest: preview.commit_digest, expires_at: future()}
               )
    end
  end
end
