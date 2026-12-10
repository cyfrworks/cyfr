# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.OAuthTokenCallTest do
  @moduledoc """
  What CYFR answers a guest's token request, the `oauth_token` host call
  of its execution's attached attempt, posted to the host API as a
  runner's worker service posts it. The call asks the line `credential
  <need> <provider>` of the need its reagent's manifest declares for the
  provider; once a standing answer allows an entry for it, the token
  that entry holds is the answer. Every refusal is a guest error whose
  message is a bounded sentence naming the shape of the failure, never
  the material involved: a provider no declared need names, a need that
  reads no OAuth scopes, a tampered payload. An entry revoked or
  relabelled since the answer no longer fits, and the line is asked
  again. An attempt that is no longer open is answered no token. Every
  dispense the attempt tries is a `[:cyfr, :opus, :oauth, :token_request]`
  event naming the attempt's reagent (`entry_ref`), the provider asked
  for and how it ended.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.{AttemptFixtures, HostCaller, RuntimeService}

  @token "tok-live"
  @token_request [:cyfr, :opus, :oauth, :token_request]

  @needs %{
    "calendar" => %{
      "type" => "oauth:google",
      "reason" => "to read your calendar",
      "scopes" => ["fixture.scope"],
      "hosts" => ["www.googleapis.com"],
      "disclose" => true
    },
    "hub" => %{
      "type" => "api_key:github",
      "reason" => "to call GitHub with your key",
      "fields" => ["KEY"],
      "hosts" => ["api.github.com"],
      "disclose" => true
    }
  }

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Cyfr.Test.QuestionFixtures.isolate!()
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    {:ok, ctx: ctx}
  end

  # A reagent declaring `@needs`, shipped into the person's athanor, and an
  # attached attempt of it under the authority its manifest grants: each
  # need unbound, with its provider, fields, scopes and attach rule.
  defp run!(ctx) do
    name = "oauth-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "caps" => %{
        "egress" => %{
          "domains" => ["www.googleapis.com", "api.github.com"],
          "methods" => ["GET"],
          "schemes" => ["https"]
        }
      },
      "needs" => @needs
    }

    {:ok, reagent} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, "1.0.0",
        manifest: manifest
      )

    needs =
      for need <- Prima.Manifest.Needs.from_manifest(manifest), into: %{} do
        {need.name,
         %{
           provider: need.qualifier,
           fields: need.fields,
           scopes: need.scopes,
           attach: need.attach
         }}
      end

    ctx
    |> then(
      &AttemptFixtures.attached!(
        ctx: &1,
        authority: %{Prima.Authority.zero() | resources: %Prima.Authority.Blob.Edge{needs: needs}},
        entry_ref: Prima.EntryRef.build("r", "local", name, "1.0.0"),
        release_digest: reagent.release_digest
      )
    )
    |> Map.put(:reagent, reagent)
  end

  # The person's own disclosed OAuth entry fitting the need `calendar`.
  defp oauth_entry!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "calendar #{System.unique_integer([:positive])}",
        kind: "oauth",
        provider_hint: "google",
        oauth: %{"access_token" => @token},
        oauth_scopes: ["fixture.scope"],
        disclose: true,
        destination: %{"hosts" => ["www.googleapis.com"], "scheme" => "https"}
      })

    entry
  end

  # The person's own disclosed key fitting the need `hub`.
  defp key_entry!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "github key #{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: "github",
        fields: %{"KEY" => "k"},
        disclose: true,
        destination: %{"hosts" => ["api.github.com"], "scheme" => "https"}
      })

    entry
  end

  # The person's standing always for `line` and the run's caller, naming
  # `entry`.
  defp always!(fixture, line, entry) do
    {:ok, caller} = Opus.Record.caller(fixture.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               fixture.ctx,
               "local",
               fixture.reagent.name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: caller},
               %{vault_entry_id: entry.id}
             )
  end

  # A run whose `calendar` line its person allows for an OAuth entry: the
  # run and the entry.
  defp allowed!(ctx) do
    fixture = run!(ctx)
    entry = oauth_entry!(ctx)
    always!(fixture, "credential calendar google", entry)
    {fixture, entry}
  end

  # CYFR's answer to the attempt's `oauth_token` for a provider, under a
  # number of its own: the token, the message of the guest error it
  # refused with, or the wire's other answer.
  defp token(attempt, provider) do
    args = %{"ask_no" => System.unique_integer([:positive]), "provider" => provider}

    case HostCaller.call(attempt, RuntimeService.host_url(), :oauth_token, args) do
      {:ok, token} -> {:ok, token}
      {:error, "guest_error", %{"message" => message}} -> {:error, message}
      other -> other
    end
  end

  defp set_entry!(entry, fields) do
    {1, _} =
      Arca.Repo.update_all(from(e in Arca.Schemas.VaultEntry, where: e.id == ^entry.id),
        set: fields
      )

    :ok
  end

  # A token request's event, sent on to the test that attached it.
  @doc false
  def forward(_event, measurements, metadata, test),
    do: send(test, {:token_request, measurements, metadata})

  test "a dispensed token crosses as the token", %{ctx: ctx} do
    {fixture, _entry} = allowed!(ctx)
    assert {:ok, @token} = token(fixture, "google")
  end

  test "each request is an event naming the attempt's reagent, its provider and how it ended",
       %{ctx: ctx} do
    id = "token-request-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(id, @token_request, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    {dispensed, _entry} = allowed!(ctx)
    dispensed_ref = dispensed.entry_ref
    assert {:ok, @token} = token(dispensed, "google")

    assert_receive {:token_request, %{duration_ms: ms}, %{entry_ref: ^dispensed_ref} = metadata}
    assert is_integer(ms)
    assert metadata == %{entry_ref: dispensed_ref, provider: "google", status: :ok}

    refused = run!(ctx)
    refused_ref = refused.entry_ref
    always!(refused, "credential hub github", key_entry!(ctx))
    assert {:error, "this credential carries no OAuth material"} = token(refused, "github")

    assert_receive {:token_request, _measured, %{entry_ref: ^refused_ref} = metadata}

    assert metadata == %{
             entry_ref: refused_ref,
             provider: "github",
             status: :error,
             reason: "this credential carries no OAuth material"
           }
  end

  test "every refusal crosses as a string, and an entry that no longer fits asks again", %{
    ctx: ctx
  } do
    {fixture, entry} = allowed!(ctx)
    assert {:error, "no credential need for this provider is declared"} = token(fixture, "gitlab")

    always!(fixture, "credential hub github", key_entry!(ctx))
    assert {:error, "this credential carries no OAuth material"} = token(fixture, "github")

    # Relabelled for another provider, the allowed entry no longer fits
    # its need, and the line is asked again; so is it once revoked.
    :ok = set_entry!(entry, provider_hint: "rebound")
    assert {:error, "asked", %{"ask_no" => _}} = token(fixture, "google")

    {revoked, revoked_entry} = allowed!(ctx)
    {:ok, _} = Sanctum.Vault.revoke(ctx, revoked_entry.id)
    assert {:error, "asked", %{"ask_no" => _}} = token(revoked, "google")
  end

  test "a refusal does not carry the payload it refused", %{ctx: ctx} do
    # The reason names the material it could not decode; the guest gets the
    # shape of the failure, not its contents.
    {fixture, entry} = allowed!(ctx)
    aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, entry.id, "google")

    {:ok, sealed} =
      Sanctum.Cipher.encrypt(ctx.instance, ~s({"v":3,"fields":{},"cyfr_live_leak":1}), aad)

    :ok = set_entry!(entry, sealed_payload: sealed)

    assert {:error, message} = token(fixture, "google")
    assert is_binary(message)
    refute message =~ "cyfr_live_leak"
  end

  test "the guest-supplied provider name is bounded", %{ctx: ctx} do
    {fixture, _entry} = allowed!(ctx)

    assert {:error, message} = token(fixture, String.duplicate("x", 10_000))
    assert byte_size(message) < 1_000
  end

  test "an attempt that is no longer open is answered no token", %{ctx: ctx} do
    {fixture, _entry} = allowed!(ctx)
    ref = Process.monitor(fixture.pid)
    Process.exit(fixture.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    assert {:error, "lost", _fields} = token(fixture, "google")
  end
end
