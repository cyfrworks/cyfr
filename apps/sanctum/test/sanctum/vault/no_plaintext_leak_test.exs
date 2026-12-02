# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Vault.NoPlaintextLeakTest do
  @moduledoc """
  Plaintext credentials never reach a log line, an error term or anything
  `Arca.VaultStorage` takes or answers.

  The secret is 32 characters of random base64url, which nothing else in a
  log line or a rendered term is: a three-letter needle matched an
  unrelated element id once, and a refutation is worth nothing unless the
  needle could only have come from the credential. Each run draws a fresh
  one, so a value that leaked into a fixture cannot make the test pass.

  What is proved is the credential boundary itself. `Arca.VaultStorage`
  sits below it — Apache-2.0, no keyring, no AAD — so the one thing it
  must never hold is a decrypted value. Every term it answers is swept,
  on the success path and on every refusal, together with everything the
  vault verbs log while they succeed and while they fail. The last
  assertion reads the material back, because a test that refutes a secret
  nothing ever stored proves nothing at all.
  """

  use ExUnit.Case, async: false

  # What a dispense is made for, as an attempt names it. These resources
  # carry no binding key, so no binding lifetime is read for them.
  @dispense %{root_execution_id: "exec_reader_test", profile_id: nil, consent_id: nil}

  import ExUnit.CaptureLog

  alias Sanctum.Context
  alias Sanctum.Vault
  alias Sanctum.VaultReader

  # The edge a consent writes for these entries names the one field they hold.
  @token_projection %{fields: %{"token" => "token"}, scopes: []}

  # Where the entry may go. The cases read it back, so it is disclosed.
  @destination %{"hosts" => ["api.example.com"]}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp secret, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp contains?(term, needle) when is_binary(term), do: String.contains?(term, needle)
  defp contains?(term, needle), do: String.contains?(inspect(term, limit: :infinity), needle)

  test "no vault verb puts a credential in a log or an error", %{ctx: ctx} do
    value = secret()
    refresh = secret()
    actor = Context.actor(ctx)

    log =
      capture_log(fn ->
        params = %{
          name: "leaky",
          kind: "api_key",
          fields: %{"token" => value},
          oauth: %{"access_token" => value, "refresh_token" => refresh},
          destination: @destination,
          disclose: true
        }

        # Entering the credential is confirmed as a person confirms it; the
        # confirmation binds the arguments by a keyed digest alone.
        {:ok, view} = Vault.create(entering(ctx, "vault.create", params, "leaky"), params)

        # Everything the facade answers, on the success path.
        {:ok, stored} = Arca.VaultStorage.get(actor, view.id)
        refute contains?(stored, value)
        refute contains?(stored, refresh)
        refute contains?(view, value)

        {:ok, listed} = Vault.list(ctx)
        refute contains?(listed, value)

        {:ok, rows} = Arca.VaultStorage.list(actor)
        refute contains?(rows, value)

        # And on every refusal, which is where a term gets inspected into
        # a crash report or a 500.
        refusals = [
          Vault.create(ctx, %{
            name: "leaky",
            kind: "api_key",
            fields: %{"token" => value},
            destination: @destination
          }),
          confirmed_call(ctx, "vault.create", "leaky", &Vault.create/2, %{
            name: "leaky",
            kind: "api_key",
            fields: %{"token" => value},
            destination: @destination
          }),
          Vault.rotate(ctx, %{id: view.id, fields: %{"token" => value}, expected_payload_rev: 99}),
          confirmed_call(ctx, "vault.rotate", "leaky", &Vault.rotate/2, %{
            id: view.id,
            fields: %{"token" => value},
            expected_payload_rev: 99
          }),
          confirmed_call(ctx, "vault.rotate", "leaky", &Vault.rotate/2, %{
            id: view.id,
            fields: %{"other" => value},
            expected_payload_rev: 0
          }),
          Vault.rotate(ctx, %{id: "vlt_missing", fields: %{}, expected_payload_rev: 0}),
          Arca.VaultStorage.rotate_payload(actor, view.id, 99, stored.sealed_payload),
          Arca.VaultStorage.commit_payload(actor, view.id, %{
            expected_rev: 99,
            sealed_payload: stored.sealed_payload,
            status: "active",
            rebind: nil
          }),
          Arca.VaultStorage.move_binding(
            actor,
            view.id,
            "sha256:stale",
            %{oauth_scopes: ~s(["x"])},
            Vault.blocked_profile_status()
          ),
          Arca.VaultStorage.get(
            %Prima.Actor{instance: ctx.instance, athanor_id: "ath_other"},
            view.id
          ),
          VaultReader.fetch(
            ctx,
            %{
              entry_id: view.id,
              binding_digest: "sha256:wrong",
              projection: @token_projection
            },
            @dispense
          ),
          VaultReader.fetch(
            %{ctx | anonymous: true},
            %{
              entry_id: view.id,
              binding_digest: "sha256:wrong",
              projection: @token_projection
            },
            @dispense
          ),
          VaultReader.oauth_token(
            ctx,
            %{
              entry_id: view.id,
              binding_digest: "sha256:wrong",
              projection: %{fields: %{}, scopes: ["x"]}
            },
            "google",
            @dispense
          )
        ]

        for refusal <- refusals do
          refute contains?(refusal, value),
                 "a refusal carried the credential: #{inspect(refusal)}"

          refute contains?(refusal, refresh)
        end

        # The material is genuinely there — a test that refutes a secret
        # nothing ever stored proves nothing at all.
        {:ok, digest} = VaultReader.binding_digest(stored)

        assert {:ok, %{"token" => ^value}} =
                 VaultReader.fetch(
                   ctx,
                   %{
                     entry_id: view.id,
                     binding_digest: digest,
                     projection: @token_projection
                   },
                   @dispense
                 )
      end)

    refute String.contains?(log, value), "the credential reached a log line"
    refute String.contains?(log, refresh), "the refresh token reached a log line"
  end

  test "a payload the facade cannot store is refused without quoting it", %{ctx: ctx} do
    value = secret()
    actor = Context.actor(ctx)

    # A tampered payload: the decode refusal names the shape it rejected
    # and never the material inside it.
    id = Prima.UUID7.generate_id("vlt")
    aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, id, "")

    {:ok, sealed} =
      Sanctum.Cipher.encrypt(actor, ~s({"v":3,"fields":{},"extra":"#{value}"}), aad)

    log =
      capture_log(fn ->
        {:ok, entry} =
          Arca.VaultStorage.put(actor, %{
            id: id,
            name: "tampered",
            kind: "api_key",
            destination: ~s({"hosts":["api.example.com"],"scheme":"https"}),
            attach_only: false,
            sealed_payload: sealed
          })

        {:ok, digest} = VaultReader.binding_digest(entry)

        result =
          VaultReader.fetch(
            ctx,
            %{
              entry_id: id,
              binding_digest: digest,
              projection: @token_projection
            },
            @dispense
          )

        assert {:error, {:invalid_payload, {:unknown_keys, ["extra"]}}} = result
        refute contains?(result, value)
      end)

    refute String.contains?(log, value)
  end

  # A credential entry under the confirmation its person proved
  # (`Sanctum.TestContext.confirmed/3`), for exactly the change the vault
  # decides: its operation, its arguments and the entry by name.
  defp entering(ctx, operation, params, name) do
    Sanctum.TestContext.confirmed(ctx, :credential_entry, %{
      operation: operation,
      arguments: params,
      resource: name
    })
  end

  defp confirmed_call(ctx, operation, name, fun, params),
    do: fun.(entering(ctx, operation, params, name), params)
end
