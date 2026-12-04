# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.GmailOAuthSmokeTest do
  @moduledoc """
  The operator arc for the one OAuth exemplar, end to end against a stub
  provider: mint a vault entry holding a token bundle, grant a profile
  binding it, dispense through the vault, refresh when it expires, and
  watch revocation bite.

  gmail is the OAuth exemplar: a needs manifest declaring an
  `oauth:google` role plus the egress it is allowed. The reagent itself
  arrives by registry pull in production; here the same manifest shape is
  published directly, since what is under test is the credential path,
  not ingestion.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.HTTPStub
  alias Sanctum.CipherAAD
  alias Sanctum.Consent.Commit
  alias Sanctum.Consent.Plan
  alias Sanctum.Vault
  alias Sanctum.VaultReader

  @provider "google"

  # Where the cases' entries may go. Their tokens are dispensed to the
  # cases, so the entries are disclosed.
  @destination %{"hosts" => ["gmail.googleapis.com"]}
  @destination_text ~s({"hosts":["gmail.googleapis.com"],"scheme":"https"})

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "gmail_smoke_#{:rand.uniform(1_000_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    ctx = Sanctum.TestContext.local()

    # The gmail manifest's security-relevant shape: an oauth need plus
    # the egress it is allowed — the re-released bundle's vocabulary.
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "gmail",
          version: "0.2.0",
          manifest:
            Jason.encode!(%{
              "name" => "gmail",
              "version" => "0.2.0",
              "needs" => %{
                @provider => %{
                  "type" => "oauth:google",
                  "reason" => "to read your Gmail inbox",
                  "required" => true,
                  "scopes" => ["https://www.googleapis.com/auth/gmail.readonly"],
                  "hosts" => ["gmail.googleapis.com"]
                }
              },
              "caps" => %{
                "egress" => %{
                  "domains" => ["gmail.googleapis.com"],
                  "methods" => ["GET"]
                }
              }
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    {:ok, ctx: ctx}
  end

  # The provider's preset holds the endpoints the entry is created with.
  defp mint_entry!(ctx, oauth) do
    {:ok, view} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "my-gmail",
        kind: "oauth",
        provider_hint: @provider,
        fields: %{},
        oauth: oauth,
        oauth_scopes: ["https://www.googleapis.com/auth/gmail.readonly"],
        destination: @destination,
        disclose: true
      })

    view
  end

  # A row whose token URL no create would store, written as the store holds
  # one: the refresh's own scheme rule is what stands in front of it.
  defp stored_entry!(ctx, oauth, endpoints) do
    id = Prima.UUID7.generate_id("vlt")
    aad = CipherAAD.vault_entry(ctx.athanor_id, id, @provider)
    {:ok, json} = Sanctum.Vault.Payload.encode_material(%{}, oauth)
    {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)

    binding = %{
      provider_hint: @provider,
      field_names: "[]",
      oauth_endpoints: Jason.encode!(endpoints),
      oauth_scopes: Jason.encode!(["https://www.googleapis.com/auth/gmail.readonly"]),
      destination: @destination_text,
      attach_only: false
    }

    {:ok, digest} = VaultReader.binding_digest(binding)

    {:ok, entry} =
      Arca.VaultStorage.put(
        Sanctum.Context.actor(ctx),
        Map.merge(binding, %{
          id: id,
          name: "my-gmail",
          kind: "oauth",
          status: "active",
          sealed_payload: sealed,
          binding_digest: digest
        })
      )

    entry
  end

  defp decisions(entry_id, scopes) do
    binding =
      %{need: @provider, entry_id: entry_id}
      |> then(fn b -> if scopes == [], do: b, else: Map.put(b, :scopes, scopes) end)

    %{ref: "r:local.gmail", bindings: [binding]}
  end

  defp grant!(ctx, entry_id, scopes \\ []) do
    ref = "r:local.gmail"
    {:ok, plan} = Plan.plan(ctx, %{ref: ref})
    decisions = decisions(entry_id, scopes)
    {:ok, preview} = Commit.preview(ctx, decisions)

    {:ok, committed} =
      Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    committed
  end

  defp edge_resource!(ctx, profile_id) do
    {:ok, consent} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile_id)
    {:ok, blob} = Prima.Authority.Blob.parse(consent.resolved_policy)
    {:ok, edge} = Prima.Authority.Blob.ingress(blob, "r:local.gmail")
    edge.vault
  end

  # What a dispense under the profile's head is made for, as an attempt
  # admitted under it names it: the binding's row is the head's.
  defp use!(ctx, profile_id) do
    {:ok, consent} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile_id)
    %{root_execution_id: "exec_gmail_smoke", profile_id: profile_id, consent_id: consent.id}
  end

  test "the whole arc: connect, grant, dispense, revoke", %{ctx: ctx} do
    # A live token dispenses without touching the provider at all — the
    # refresh arm is the next test.
    entry =
      mint_entry!(
        ctx,
        %{"access_token" => "ya29.live", "refresh_token" => "1//rt"}
      )

    committed = grant!(ctx, entry.id)
    assert committed.revision == 1

    resource = edge_resource!(ctx, committed.profile_id)
    assert resource.entry_id == entry.id

    # Dispensing goes through the vault reader, under the committed grant.
    assert {:ok, "ya29.live"} =
             VaultReader.oauth_token(ctx, resource, @provider, use!(ctx, committed.profile_id))

    # A provider the consent does not name never leaves the reader.
    assert {:error, {:provider_mismatch, "github"}} =
             VaultReader.oauth_token(ctx, resource, "github", use!(ctx, committed.profile_id))

    # Revocation bites at the next retrieval.
    {:ok, %{affected: affected}} = Vault.revoke(ctx, entry.id)
    assert committed.profile_id in affected

    assert {:error, {:entry_unavailable, "revoked"}} =
             VaultReader.oauth_token(ctx, resource, @provider, use!(ctx, committed.profile_id))
  end

  test "a plaintext token endpoint is refused before any provider contact", %{ctx: ctx} do
    stub = HTTPStub.open()
    parent = self()

    # Stubbed, not expected: the point is that it is never called.
    HTTPStub.stub(stub, "POST", "/token", fn conn ->
      send(parent, :provider_called)
      Plug.Conn.resp(conn, 200, "{}")
    end)

    :ok =
      Sanctum.TestContext.put_provider_credentials(ctx, @provider, "client-id", "client-secret")

    entry =
      stored_entry!(
        ctx,
        %{
          "access_token" => "ya29.stale",
          "refresh_token" => "1//rt",
          "expires_at" => "2020-01-01T00:00:00Z"
        },
        %{
          "authorize_url" => "https://accounts.google.com/o/oauth2/v2/auth",
          "token_url" => "http://127.0.0.1:#{stub.port}/token"
        }
      )

    committed = grant!(ctx, entry.id)
    resource = edge_resource!(ctx, committed.profile_id)

    # The endpoint must be https, and the refusal comes before the socket
    # is ever opened — a refresh token is never sent in the clear.
    assert {:error, "token_url must use https://"} =
             VaultReader.oauth_token(ctx, resource, @provider, use!(ctx, committed.profile_id))

    # The stub tells before it answers, and a refresh waits for the answer.
    refute_received :provider_called
  end

  test "a scope projection outside the grant is refused at consent, not over-served",
       %{ctx: ctx} do
    entry = mint_entry!(ctx, %{"access_token" => "ya29.live"})

    # The consent never names a projection its entry cannot dispense, so
    # no edge reaches the reader asking for it.
    assert {:error, {:scope_projection_unsatisfiable, missing}} =
             Commit.preview(
               ctx,
               decisions(entry.id, ["https://www.googleapis.com/auth/gmail.send"])
             )

    assert "https://www.googleapis.com/auth/gmail.send" in missing
  end

  test "material never appears in what the operator surfaces return", %{ctx: ctx} do
    entry = mint_entry!(ctx, %{"access_token" => "ya29.super-secret"})

    {:ok, listed} = Vault.list(ctx)
    rendered = inspect(listed)

    refute rendered =~ "ya29.super-secret"
    refute rendered =~ "sealed_payload"

    # And the sealed column really is sealed.
    {:ok, row} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx), entry.id)
    refute row.sealed_payload =~ "ya29.super-secret"

    aad = CipherAAD.vault_entry(ctx.athanor_id, entry.id, @provider)
    assert {:ok, plaintext} = Sanctum.Cipher.decrypt(ctx.instance, row.sealed_payload, aad)
    assert plaintext =~ "ya29.super-secret"
  end
end
