# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.BlobSelectionWireTest do
  @moduledoc """
  A vault resource bound to an entry or selected from a profile of the
  edge's target travels the wire unchanged, both identities of a resolved
  selection included: the borrower's binding key where it sits and the
  lender's profile, consent and binding key.
  """

  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  @caller "r:local.assistant"
  @callee "r:local.claude"

  defp graph(vault) do
    %{
      "canonical" => "jcs-1",
      "nodes" => %{
        @caller => %{
          "limits" => Fixtures.limits_map(),
          "edges" => %{
            "@ingress" => %{},
            @callee => %{"vault" => vault, "egress" => %{"domains" => ["api.anthropic.com"]}}
          }
        },
        @callee => %{"limits" => Fixtures.limits_map(), "edges" => %{}}
      }
    }
  end

  test "an authority whose edge selects a vault survives the wire" do
    {:ok, blob} = Blob.parse(graph(%{"via" => %{"label" => "default"}}))

    profile = %{
      profile_id: "prof-aqua",
      consent_id: "consent-aqua",
      source_ref: @caller,
      kind: :owner,
      invoke_mode: :open_inert,
      activation: %{@caller => "sha256:f", @callee => "sha256:c"}
    }

    {:ok, root} =
      Authority.root(profile, blob, ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

    {:ok, edge} = Blob.lookup_edge(root.policy, @caller, @callee, "")
    child = Authority.bound_child(root, @callee, edge)

    assert {:ok, back} = Authority.from_wire(Authority.to_wire(child))

    assert back.resources.vault == %{via: %{label: "default", binding_digest: nil}}

    assert back.policy == root.policy
  end

  test "a bound vault's lender survives parse, encode and the wire" do
    lender = %{
      "profile_id" => "prof-claude",
      "consent_id" => "consent-claude",
      "binding_key" => Blob.binding_key(@callee, "@ingress", nil)
    }

    bound =
      Fixtures.bound_vault(@caller, @callee, "vault-1", "sha256:key",
        destination: Fixtures.destination_map(["api.anthropic.com"]),
        attach: %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
        projection: %{"fields" => %{"ANTHROPIC_API_KEY" => "API key"}, "scopes" => []},
        lender: lender
      )

    assert {:ok, blob} = Blob.parse(graph(bound))
    assert {:ok, edge} = Blob.lookup_edge(blob, @caller, @callee, "")

    assert %{
             entry_id: "vault-1",
             binding_digest: "sha256:key",
             scope: "athanor",
             binding_key: "r:local.assistant|r:local.claude|default",
             attach: %{in: "header", name: "x-api-key", template: "{value}"},
             projection: %{fields: %{"ANTHROPIC_API_KEY" => "API key"}, scopes: []},
             lender: %{
               profile_id: "prof-claude",
               consent_id: "consent-claude",
               binding_key: "r:local.claude|@ingress|default"
             }
           } = edge.vault

    assert Blob.parse(Blob.to_map(blob)) == {:ok, blob}

    profile = %{
      profile_id: "prof-aqua",
      consent_id: "consent-aqua",
      source_ref: @caller,
      kind: :owner,
      invoke_mode: :open_inert,
      activation: %{@caller => "sha256:f", @callee => "sha256:c"}
    }

    {:ok, root} =
      Authority.root(profile, blob, ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

    {:ok, edge} = Blob.lookup_edge(root.policy, @caller, @callee, "")
    child = Authority.bound_child(root, @callee, edge)
    assert {:ok, back} = Authority.from_wire(Authority.to_wire(child))

    assert back.resources.vault.lender == %{
             profile_id: "prof-claude",
             consent_id: "consent-claude",
             binding_key: "r:local.claude|@ingress|default"
           }

    assert back.resources.vault.binding_key == edge.vault.binding_key
  end
end
