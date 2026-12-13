# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.SchemaFreezeTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Blob.Edge
  alias Prima.Authority.Blob.Node
  alias Prima.Authority.Transition
  alias Prima.Limits
  alias Prima.Limits.Ceiling

  # The authority schema freeze, as a machine gate. Every surface pinned
  # here is frozen — the blob shape, the transition relation, the limit and
  # ceiling field sets, and the golden resolved-policy fixture. This test IS
  # the spec: changing any pinned surface is a deliberate amendment made by
  # editing these assertions in the same diff as the change, never an
  # incidental refactor.

  # The blob is a contracts shape (`Prima.Authority.Blob`), so the golden
  # file it is pinned against lives with the contracts and both suites
  # that read it name one copy.
  @golden_path Path.join([
                 __DIR__,
                 "../../../../prima/test/support/fixtures/authority/resolved_policy_golden.json"
               ])

  test "Limits fields are locked to the ceiling-clamped set" do
    frozen = [
      :max_concurrent_tasks,
      :max_memory_bytes,
      :max_request_size,
      :max_response_size,
      :rate_limit,
      :timeout
    ]

    assert Enum.sort(Limits.fields()) == frozen
    assert Enum.sort(Ceiling.clamped_fields()) == frozen
    assert Enum.sort(Map.keys(%Limits{}) -- [:__struct__]) == frozen
  end

  # `budget` names the root-keyed invoke budget by identity (id + cap); the
  # counter behind it is node-local. The struct is plain data end to end.
  test "the Authority struct has exactly the supported fields" do
    frozen = [
      :activation,
      :ask,
      :budget,
      :chain,
      :cursor,
      :depth,
      :policy,
      :resources,
      :source_ref
    ]

    assert Enum.sort(Map.keys(%Authority{}) -- [:__struct__]) == frozen
  end

  test "the transition vocabulary is frozen" do
    assert Transition.guest_functions() == [:call, :emit]

    assert Transition.target_tags() == [:invoke, :tool, :external_tool, :event]
    assert Transition.cursor_tags() == [:bound, :unbound]

    assert Transition.outcome_tags() == [
             :child,
             :deny,
             :allow_tool,
             :allow_emit,
             :invalid
           ]

    assert map_size(Transition.relation()) == 16
  end

  test "the ZeroAuthority constants and depth cap are frozen" do
    assert Authority.zero_limits() == %Limits{
             timeout: "30s",
             max_memory_bytes: 67_108_864,
             max_request_size: 1_048_576,
             max_response_size: 5_242_880,
             rate_limit: %{requests: 100, window: "1m"},
             max_concurrent_tasks: 1
           }

    assert Authority.depth_cap() == 8
  end

  test "the Context plane vocabulary is frozen and defaults external" do
    ctx = %Sanctum.Context{instance: Arca.Test.SuiteBoot.instance(), via: :screen}
    assert ctx.plane == :external
    assert Sanctum.Context.enter_guest(ctx).plane == :guest
  end

  test "the golden resolved-policy blob parses to the exact pinned structure" do
    {:ok, blob} = @golden_path |> File.read!() |> Blob.parse()

    limits = fn timeout, tasks ->
      %Limits{
        timeout: timeout,
        max_memory_bytes: 67_108_864,
        max_request_size: 1_048_576,
        max_response_size: 5_242_880,
        rate_limit: %{requests: 100, window: "1m"},
        max_concurrent_tasks: tasks
      }
    end

    egress = fn domain ->
      %{domains: [domain], methods: ["GET", "POST"], schemes: ["https"], private_ips: []}
    end

    assert blob == %Blob{
             canonical: "jcs-1",
             nodes: %{
               "r:local.daily-report" => %Node{
                 limits: limits.("15m", 30),
                 edges: %{
                   "@ingress" => %Edge{},
                   "r:supabase.com.database|source" => %Edge{
                     needs: %{
                       "key" => %{
                         provider: "supabase.com",
                         fields: ["anon_key", "url"],
                         scopes: [],
                         attach: %{in: "header", name: "apikey", template: "{value}"},
                         disclose: true
                       }
                     },
                     egress: egress.("prod.supabase.co"),
                     storage: %{paths: [], actions: []},
                     tools: [],
                     tool_servers: []
                   },
                   "r:supabase.com.database|dest" => %Edge{
                     needs: %{
                       "key" => %{
                         provider: "supabase.com",
                         fields: ["service_key", "url"],
                         scopes: [],
                         attach: nil,
                         disclose: false
                       }
                     },
                     egress: egress.("warehouse.supabase.co")
                   }
                 }
               },
               "r:supabase.com.database" => %Node{
                 limits: limits.("30s", 10),
                 edges: %{}
               }
             }
           }
  end

  test "the golden blob roots and dispatches with the expected authority" do
    {:ok, blob} = @golden_path |> File.read!() |> Blob.parse()

    {:ok, auth} =
      Authority.root(
        %{
          source_ref: "r:local.daily-report",
          activation: %{
            "r:local.daily-report" => "sha256:act-f",
            "r:supabase.com.database" => "sha256:act-c"
          }
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    source_invoke =
      {:invoke,
       %{
         reference: "r:supabase.com.database",
         need: "source",
         activation_digest: "sha256:act-c",
         declared_needs: ["source", "dest"]
       }}

    {:child, source} = Transition.step(auth, :call, source_invoke)
    assert source.resources.needs["key"].fields == ["anon_key", "url"]
    assert source.resources.egress.domains == ["prod.supabase.co"]
    assert Authority.limits(source).timeout == "30s"

    dest_invoke =
      {:invoke,
       %{
         reference: "r:supabase.com.database",
         need: "dest",
         activation_digest: "sha256:act-c",
         declared_needs: ["source", "dest"]
       }}

    {:child, dest} = Transition.step(auth, :call, dest_invoke)
    assert dest.resources.needs["key"].fields == ["service_key", "url"]
    assert dest.resources.egress.domains == ["warehouse.supabase.co"]
  end
end
