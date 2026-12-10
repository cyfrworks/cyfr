# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Test.AuthorityFixtures do
  @moduledoc """
  Shared fixtures for the Authority test suite: a small graph as its
  manifests build it (`Sanctum.Authority.Manifest`), with named needs, an
  unnamed edge, a privileged onward edge (for trampoline tests) and
  tool/tool-server resources.

  Graph:

      daily-report ─@ingress→ (tools: storage.read, tool server gh)
      daily-report ─|source→ supabase (need key, attached, egress, storage tools)
      daily-report ─|dest──→ supabase (need key, disclose-only)
      daily-report ────────→ ta       (invocation-only, unnamed slot)
      supabase ────────────→ http     (privileged onward edge)
  """

  alias Prima.Authority
  alias Prima.Authority.Blob

  @caller "r:local.daily-report"
  @callee "r:supabase.com.database"
  @http "r:local.http"
  @reagent "r:local.ta"
  @server_digest "sha256:github-server"

  def caller_ref, do: @caller
  def callee_ref, do: @callee
  def server_digest, do: @server_digest

  @doc "An attach rule's wire map: the bearer header."
  def attach_map,
    do: %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"}

  def limits_map(overrides \\ %{}) do
    Map.merge(
      %{
        "timeout" => "15m",
        "max_memory_bytes" => 67_108_864,
        "max_request_size" => 1_048_576,
        "max_response_size" => 5_242_880,
        "rate_limit" => %{"requests" => 100, "window" => "1m"},
        "max_concurrent_tasks" => 30
      },
      overrides
    )
  end

  def graph_map do
    %{
      "canonical" => "jcs-1",
      "nodes" => %{
        @caller => %{
          "limits" => limits_map(),
          "edges" => %{
            "@ingress" => %{
              "tools" => ["storage.read"],
              "tool_servers" => [
                %{
                  "server_digest" => @server_digest,
                  "server_name" => "github",
                  "tool_patterns" => ["issues.*", "repo_get"],
                  "record" => %{
                    "address" => "https://api.github.example/mcp",
                    "headers" => [%{"name" => "authorization", "entry" => "github"}]
                  }
                }
              ]
            },
            "#{@callee}|source" => %{
              "needs" => %{"key" => Map.put(need(), "attach", attach_map())},
              "egress" => %{"domains" => ["prod.supabase.co"], "schemes" => ["https"]},
              "tools" => ["storage.read", "storage.write"]
            },
            "#{@callee}|dest" => %{"needs" => %{"key" => need()}},
            @reagent => %{}
          }
        },
        @callee => %{
          "limits" => limits_map(%{"timeout" => "30s"}),
          "edges" => %{
            @http => %{
              "egress" => %{"domains" => ["internal.example"]},
              "tools" => ["execution.run"]
            }
          }
        },
        @http => %{"limits" => limits_map(%{"timeout" => "10s"}), "edges" => %{}},
        @reagent => %{"limits" => limits_map(%{"timeout" => "1m"}), "edges" => %{}}
      }
    }
  end

  def blob! do
    {:ok, blob} = Blob.parse(graph_map())
    blob
  end

  # The callee's credential need, unbound: attached on the source edge and
  # never on the destination edge.
  defp need, do: %{"provider" => "supabase.com", "fields" => ["anon_key", "url"]}

  @doc "What a root is built for (`Prima.Authority.root/3`): the caller and the activation."
  def spec(overrides \\ %{}),
    do: Map.merge(%{source_ref: @caller, activation: activation()}, overrides)

  def activation do
    %{
      @caller => "sha256:act-caller",
      @callee => "sha256:act-callee",
      @http => "sha256:act-http",
      @reagent => "sha256:act-reagent"
    }
  end

  @doc "The compiled platform ceiling, with no operator override lowering it."
  def ceiling, do: Prima.Limits.Ceiling.lowered(%{})

  @doc """
  Root authority over the fixture graph, built from `spec/1` with
  `overrides`. Opts pass through to root/3, with `:ceiling` defaulting to
  `ceiling/0`.
  """
  def root!(overrides \\ %{}, opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :ceiling, &ceiling/0)
    {:ok, auth} = Authority.root(spec(overrides), blob!(), opts)
    auth
  end

  @doc "An invoke target with resolver-supplied fields defaulted."
  def invoke(reference, opts \\ []) do
    {:invoke,
     %{
       reference: reference,
       need: Keyword.get(opts, :need),
       activation_digest: Keyword.get(opts, :activation_digest),
       declared_needs: Keyword.get(opts, :declared_needs, [])
     }}
  end

  @doc "The caller's declared needs in the fixture manifest."
  def caller_needs, do: ["source", "dest"]
end
