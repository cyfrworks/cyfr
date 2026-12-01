# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.RootIngressTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  # Direct catalyst invocation receives resources through the synthetic @ingress edge.

  @callee "r:supabase.com.database"

  defp callee_rooted_blob do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @callee => %{
            "limits" => Fixtures.limits_map(%{"timeout" => "30s"}),
            "edges" => %{
              "@ingress" => %{
                "vault" =>
                  Fixtures.bound_vault(@callee, "@ingress", "vault-direct", "sha256:bind",
                    attach: Fixtures.attach_map(),
                    projection: %{
                      "fields" => %{"url" => "url", "anon_key" => "anon_key"},
                      "scopes" => []
                    }
                  ),
                "egress" => %{"domains" => ["prod.supabase.co"]},
                "tools" => ["storage.read"]
              }
            }
          }
        }
      })

    blob
  end

  test "a directly invoked catalyst receives exactly its @ingress resources" do
    blob = callee_rooted_blob()

    {:ok, auth} =
      Authority.root(
        Fixtures.profile(%{source_ref: @callee, activation: %{@callee => "sha256:c"}}),
        blob,
        ceiling: Fixtures.ceiling()
      )

    {:ok, ingress_edge} = Blob.ingress(auth.policy, @callee)

    assert auth.cursor == {:bound, @callee}
    assert auth.resources == ingress_edge
    assert auth.resources.vault.entry_id == "vault-direct"
    assert auth.resources.vault.binding_key == "#{@callee}|@ingress|default"
    assert auth.resources.egress.domains == ["prod.supabase.co"]
    assert Authority.limits(auth).timeout == "30s"

    # And those resources are live through the transition relation.
    assert {:allow_tool, {:tools, "storage.read"}} =
             Transition.step(auth, :call, {:tool, %{tool: "storage", action: "read"}})
  end

  test "no @ingress edge, no root authority — even with other edges present" do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @callee => %{
            "limits" => Fixtures.limits_map(),
            "edges" => %{@callee => %{"tools" => ["storage.read"]}}
          }
        }
      })

    assert {:error, {:missing_ingress, @callee}} =
             Authority.root(
               Fixtures.profile(%{source_ref: @callee, activation: %{@callee => "sha256:c"}}),
               blob,
               ceiling: Fixtures.ceiling()
             )
  end
end
