# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.GmailOAuthSmokeTest do
  @moduledoc """
  The operator arc for the one OAuth exemplar, end to end against a stub
  provider: mint a vault entry holding a token bundle, allow it for the
  reagent's need with a standing answer, dispense the token through an
  attempt of the reagent (`oauth_token`), refuse a refresh over plaintext,
  and watch revocation bite.

  gmail is the OAuth exemplar: a needs manifest declaring an
  `oauth:google` role plus the egress it is allowed. The reagent itself
  arrives by registry pull in production; here the same manifest shape is
  published directly, since what is under test is the credential path,
  not ingestion.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.{AttemptFixtures, HTTPStub}
  alias Sanctum.CipherAAD
  alias Sanctum.Vault
  alias Sanctum.VaultReader

  @provider "google"

  # The line a token for the manifest's need `google` asks.
  @line "credential google google"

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

    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))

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

  # An attempt of the gmail reagent under the authority its manifest
  # grants (`Opus.Admission.root/3`).
  defp run!(ctx) do
    ref = "r:local.gmail:0.2.0"
    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, ref)
    {:ok, entry_ref, row} = Opus.Admission.inspect_entry(ctx, ref)

    AttemptFixtures.attached!(
      ctx: ctx,
      authority: authority,
      entry_ref: entry_ref,
      release_digest: row["release_digest"]
    )
  end

  # The person's standing always for the need's line and the run's caller,
  # naming the entry.
  defp allow!(fixture, entry) do
    {:ok, caller} = Opus.Record.caller(fixture.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               fixture.ctx,
               "local",
               "gmail",
               @line,
               Sanctum.Questions.line_digest(@line),
               %Prima.Question.Standing{effect: :allow, caller: caller},
               %{vault_entry_id: entry.id}
             )
  end

  # The attempt's `oauth_token` for `provider` under the number `ask_no`.
  defp token(fixture, ask_no, provider),
    do:
      AttemptFixtures.call(fixture, "oauth_token", %{"ask_no" => ask_no, "provider" => provider})

  test "the whole arc: connect, allow, dispense, revoke", %{ctx: ctx} do
    # A live token dispenses without touching the provider at all — the
    # refresh arm is the next test.
    entry =
      mint_entry!(
        ctx,
        %{"access_token" => "ya29.live", "refresh_token" => "1//rt"}
      )

    fixture = run!(ctx)
    allow!(fixture, entry)

    # Dispensing goes through the attempt, from the entry the answer allows.
    assert %{"ok" => "ya29.live"} = token(fixture, 1, @provider)

    # A provider the manifest declares no need for asks nobody and
    # dispenses nothing.
    assert %{"error" => "guest_error", "type" => "oauth_error"} = token(fixture, 2, "github")

    # Revocation bites at the next call: the revoked entry is allowed no
    # more, and the line is asked again.
    {:ok, _revoked} = Vault.revoke(ctx, entry.id)
    assert %{"error" => "asked", "ask_no" => 3} = token(fixture, 3, @provider)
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

    fixture = run!(ctx)
    allow!(fixture, entry)

    # The endpoint must be https, and the refusal comes before the socket
    # is ever opened — a refresh token is never sent in the clear.
    assert %{"error" => "guest_error", "message" => "token_url must use https://"} =
             token(fixture, 1, @provider)

    # The stub tells before it answers, and a refresh waits for the answer.
    refute_received :provider_called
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
