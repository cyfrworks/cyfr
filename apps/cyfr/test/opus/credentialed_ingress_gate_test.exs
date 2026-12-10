# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.CredentialedIngressGateTest do
  @moduledoc """
  Verifies that execution entry points dispense no credential their
  authority does not hold.

  Every classified ingress roots on its reagent's manifest, whose edges
  name no vault entry, so it withholds credentials. Cyfr.IngressInventoryTest
  checks the roster for complete ingress coverage.
  """

  use ExUnit.Case, async: false

  # What a dispense is made for, as an attempt names it. These resources
  # carry no binding key, so no binding lifetime is read for them.
  @dispense %{root_execution_id: "exec_reader_test", profile_id: nil, consent_id: nil}

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Sanctum.CipherAAD
  alias Sanctum.Vault.Payload
  alias Sanctum.VaultReader

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp seeded_entry(ctx) do
    id = Prima.UUID7.generate_id("vlt")
    aad = CipherAAD.vault_entry(ctx.athanor_id, id, "")
    {:ok, json} = Payload.encode_material(%{"api_key" => "sk-operator-only"}, nil)
    {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)

    {:ok, entry} =
      Arca.VaultStorage.put(Sanctum.Context.actor(ctx), %{
        id: id,
        name: "gate-entry",
        provider_hint: "",
        kind: "api_key",
        field_names: Jason.encode!(["api_key"]),
        sealed_payload: sealed,
        # The cases read the material back, so the entry is disclosed.
        destination: ~s({"hosts":["api.example.com"],"scheme":"https"}),
        attach_only: false
      })

    {:ok, digest} = VaultReader.binding_digest(entry)
    {entry, digest}
  end

  # An authority whose ingress edge holds NO vault resource — the shape
  # every ingress's root takes, built from manifests that name no entry.
  defp ungranted_authority do
    node = "r:local.gate-probe"

    graph = %{
      "canonical" => "jcs-1",
      "nodes" => %{
        node => %{
          "limits" => %{
            "timeout" => "1m",
            "max_memory_bytes" => 67_108_864,
            "max_request_size" => 1_048_576,
            "max_response_size" => 5_242_880,
            "rate_limit" => %{"requests" => 100, "window" => "1m"},
            "max_concurrent_tasks" => 1
          },
          "edges" => %{"@ingress" => %{}}
        }
      }
    }

    {:ok, blob} = Blob.parse(graph)

    {:ok, auth} =
      Authority.root(%{source_ref: node, activation: %{node => "sha256:gate"}}, blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  describe "the resolution path every ingress shares" do
    test "an authority with no vault edge resolves no secrets", %{ctx: ctx} do
      {_entry, _digest} = seeded_entry(ctx)
      auth = ungranted_authority()

      # This is what the executor's grant stage sees: an edge without a
      # vault resource yields the empty map.
      assert auth.resources.vault == nil
    end

    test "an edge naming an entry is the ONLY way material appears", %{ctx: ctx} do
      {entry, digest} = seeded_entry(ctx)

      # Without the edge: nothing.
      assert ungranted_authority().resources.vault == nil

      # With it: exactly the granted fields, and only through the reader.
      assert {:ok, %{"api_key" => "sk-operator-only"}} =
               VaultReader.fetch(
                 ctx,
                 %{
                   entry_id: entry.id,
                   binding_digest: digest,
                   projection: %{fields: %{"api_key" => "api_key"}, scopes: []}
                 },
                 @dispense
               )
    end

    test "an anonymous caller is refused even holding a valid edge", %{ctx: ctx} do
      {entry, digest} = seeded_entry(ctx)

      assert {:error, :anonymous_denied} =
               VaultReader.fetch(
                 %{ctx | anonymous: true},
                 %{
                   entry_id: entry.id,
                   binding_digest: digest,
                   projection: %{fields: %{"api_key" => "api_key"}, scopes: []}
                 },
                 @dispense
               )
    end
  end

  describe "per-ingress routing" do
    # Each classified ingress roots on its reagent's manifest, and so
    # inherits the shared resolution above. Every tincture surface shares
    # the :tincture flag — one ingress, three transports, one
    # implementation (`Opus.Tincture.invoke/2`, behind the declared
    # `tincture` operation), so one row here.
    @ingresses [
      {:mcp, "apps/cyfr/lib/opus/provider.ex"},
      {:cron, "apps/cyfr/lib/opus/schedules/scheduler.ex"},
      {:webhook, "apps/cyfr/lib/emissary/web/controllers/webhook_controller.ex"},
      {:tincture, "apps/cyfr/lib/opus/tincture.ex"},
      {:feed, "apps/cyfr/lib/opus/feeds.ex"}
    ]

    test "each ingress routes through the chain" do
      root = Path.expand("../../../..", __DIR__)

      for {_ingress, path} <- @ingresses do
        source = File.read!(Path.join(root, path))

        assert String.contains?(source, "Opus.run_root"),
               "#{path} does not route through the chain"
      end
    end
  end
end
