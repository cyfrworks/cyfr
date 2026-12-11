# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.BlobTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Blob.Edge
  alias Prima.Limits
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  @caller "r:local.daily-report"
  @callee "r:supabase.com.database"

  defp limits_map(overrides \\ %{}) do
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

  # Authority graph fixture with full limits.
  defp golden do
    %{
      "canonical" => "jcs-1",
      "nodes" => %{
        @caller => %{
          "limits" => limits_map(),
          "edges" => %{
            "@ingress" => %{},
            "#{@callee}|source" => %{
              "needs" => %{
                "key" => %{
                  "provider" => "supabase.com",
                  "fields" => ["anon_key", "url"],
                  "attach" => Fixtures.attach_map()
                }
              },
              "egress" => %{
                "domains" => ["prod.supabase.co"],
                "methods" => ["GET", "POST"],
                "schemes" => ["https"],
                "private_ips" => []
              },
              "storage" => %{"paths" => [], "actions" => []},
              "tools" => ["storage.read"],
              "tool_servers" => [
                %{
                  "server_digest" => "sha256:srv",
                  "server_name" => "github",
                  "tool_patterns" => ["github.*"],
                  "record" => %{
                    "address" => "https://api.github.example/mcp",
                    "headers" => [%{"name" => "authorization", "entry" => "github"}]
                  }
                }
              ]
            },
            "#{@callee}|dest" => %{
              "needs" => %{
                "key" => %{"provider" => "supabase.com", "fields" => ["service_key", "url"]}
              }
            }
          }
        },
        @callee => %{
          "limits" => limits_map(%{"timeout" => "30s"}),
          "edges" => %{}
        }
      }
    }
  end

  defp parse!(map) do
    {:ok, blob} = Blob.parse(map)
    blob
  end

  # ============================================================================
  # Golden parse
  # ============================================================================

  describe "parse/1 golden" do
    test "parses the JSON string form" do
      {:ok, blob} = golden() |> Jason.encode!() |> Blob.parse()

      assert blob.canonical == "jcs-1"
      assert Map.keys(blob.nodes) |> Enum.sort() == Enum.sort([@callee, @caller])

      {:ok, limits} = Blob.node_limits(blob, @caller)
      assert %Limits{timeout: "15m", max_concurrent_tasks: 30} = limits

      {:ok, callee_limits} = Blob.node_limits(blob, @callee)
      assert callee_limits.timeout == "30s"
    end

    test "edges carry exactly their declared resources, atom-keyed" do
      blob = parse!(golden())

      {:ok, source} = Blob.lookup_edge(blob, @caller, @callee, "source")

      assert %Edge{
               needs: %{
                 "key" => %{
                   provider: "supabase.com",
                   fields: ["anon_key", "url"],
                   attach: %{in: "header", name: "Authorization", template: "Bearer {value}"}
                 }
               },
               egress: %{domains: ["prod.supabase.co"], methods: ["GET", "POST"]},
               storage: %{paths: [], actions: []},
               tools: ["storage.read"],
               tool_servers: [
                 %{
                   server_digest: "sha256:srv",
                   server_name: "github",
                   tool_patterns: ["github.*"],
                   record: %{"address" => "https://api.github.example/mcp"}
                 }
               ]
             } = source

      {:ok, dest} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      assert dest.needs["key"].fields == ["service_key", "url"]
      # A disclose-only need attaches nothing.
      assert dest.needs["key"].attach == nil
      assert dest.egress == nil
      assert dest.tools == []
    end

    test "round-trips through its map and its JSON" do
      blob = parse!(golden())

      assert Blob.parse(Blob.to_map(blob)) == {:ok, blob}
      assert blob |> Blob.to_map() |> Jason.encode!() |> Blob.parse() == {:ok, blob}
    end

    test "the ingress edge is an ordinary empty Edge" do
      blob = parse!(golden())

      assert {:ok, %Edge{egress: nil, storage: nil, tools: [], tool_servers: [], needs: %{}}} =
               Blob.ingress(blob, @caller)
    end
  end

  # ============================================================================
  # Lookup
  # ============================================================================

  describe "an edge's unbound credential needs" do
    test "read back as written, each need's provider, fields, scopes and attach rule" do
      map = Fixtures.graph_map()
      {:ok, blob} = Blob.parse(map)

      assert {:ok, ^blob} = blob |> Blob.to_map() |> Jason.encode!() |> Blob.parse()

      for key <- ["#{@callee}|source", "#{@callee}|dest"] do
        assert get_in(Blob.to_map(blob), ["nodes", @caller, "edges", key, "needs"]) ==
                 get_in(map, ["nodes", @caller, "edges", key, "needs"])
      end

      {:ok, edge} = Blob.lookup_edge(blob, @caller, @callee, "source")

      assert edge.needs == %{
               "key" => %{
                 provider: "supabase.com",
                 fields: ["anon_key", "url"],
                 scopes: [],
                 attach: %{in: "header", name: "Authorization", template: "Bearer {value}"},
                 disclose: false
               }
             }

      # An attached need the reagent may also read says so, and only then.
      signed = %{
        "provider" => "supabase.com",
        "fields" => ["secret"],
        "attach" => %{"in" => "header", "name" => "apikey", "template" => "{value}"},
        "disclose" => true
      }

      assert {:ok, %Edge{needs: %{"signed" => %{disclose: true}}} = both} =
               Blob.parse_edge(%{"needs" => %{"signed" => signed}})

      assert Blob.edge_to_map(both) == %{"needs" => %{"signed" => signed}}

      assert {:error, _} =
               Blob.parse_edge(%{"needs" => %{"signed" => %{signed | "disclose" => "yes"}}})

      oauth = %{"provider" => "google", "fields" => [], "scopes" => ["calendar.readonly"]}

      assert {:ok, %Edge{needs: %{"calendar" => need}} = alone} =
               Blob.parse_edge(%{"needs" => %{"calendar" => oauth}})

      assert need == %{
               provider: "google",
               fields: [],
               scopes: ["calendar.readonly"],
               attach: nil,
               disclose: false
             }

      assert Blob.edge_to_map(alone) == %{"needs" => %{"calendar" => oauth}}

      # An edge with no need writes none.
      refute Map.has_key?(Blob.edge_to_map(%Edge{}), "needs")
    end

    test "a need outside its shape is refused, never read looser" do
      good = %{"provider" => "supabase.com", "fields" => ["url"]}

      for needs <- [
            %{},
            [],
            %{"Key" => good},
            %{"key" => "supabase.com"},
            %{"key" => Map.delete(good, "provider")},
            %{"key" => Map.put(good, "provider", "")},
            %{"key" => Map.delete(good, "fields")},
            %{"key" => Map.put(good, "fields", [""])},
            %{"key" => Map.put(good, "scopes", "all")},
            %{"key" => Map.put(good, "attach", %{"in" => "header"})},
            %{"key" => Map.put(good, "entry_id", "vault-1")},
            %{"key" => Map.put(good, "values", %{"url" => "x"})}
          ] do
        assert {:error, {:invalid_resource, "<wire>", "<wire>", :needs, _reason}} =
                 Blob.parse_edge(%{"needs" => needs}),
               inspect(needs)
      end
    end
  end

  describe "lookup" do
    test "edge_key/2 canonical spelling" do
      assert Blob.edge_key(@callee, "") == @callee
      assert Blob.edge_key(@callee, "source") == "#{@callee}|source"
    end

    test "edge_target/1 names an edge's target as the loader reads it" do
      assert Blob.edge_target("@ingress") == :ingress
      assert Blob.edge_target(@callee) == {:ok, @callee}
      assert Blob.edge_target(@callee <> "|api_key") == {:ok, @callee}
    end

    test "lookup misses fail closed" do
      blob = parse!(golden())

      assert {:error, :no_edge} = Blob.lookup_edge(blob, @caller, @callee, "")
      assert {:error, :no_edge} = Blob.lookup_edge(blob, @caller, @callee, "backup")
      assert {:error, :no_edge} = Blob.lookup_edge(blob, @callee, @caller, "")

      assert {:error, :no_edge} =
               Blob.lookup_edge(blob, "r:local.ghost", @callee, "source")

      assert {:error, :missing_ingress} = Blob.ingress(blob, @callee)
      assert {:error, :unknown_node} = Blob.node(blob, "r:local.ghost")
    end
  end

  describe "an edge's allowed lists" do
    test "name what the edge grants" do
      {:ok, source} = Blob.lookup_edge(parse!(golden()), @caller, @callee, "source")

      assert Edge.domains(source) == ["prod.supabase.co"]
      assert Edge.paths(source) == []
      assert Edge.actions(source) == []
      assert Edge.tools(source) == ["storage.read"]
    end

    test "are empty for a nil edge and for an absent resource group" do
      {:ok, dest} = Blob.lookup_edge(parse!(golden()), @caller, @callee, "dest")

      for edge <- [nil, dest] do
        assert Edge.domains(edge) == []
        assert Edge.paths(edge) == []
        assert Edge.actions(edge) == []
        assert Edge.tools(edge) == []
      end
    end
  end

  # ============================================================================
  # Clamp
  # ============================================================================

  describe "clamp/2" do
    test "clamps every node's limits" do
      blob = parse!(golden())
      clamped = Blob.clamp(blob, %{timeout: "1m", max_concurrent_tasks: 5})

      {:ok, caller_limits} = Blob.node_limits(clamped, @caller)
      assert caller_limits.timeout == "1m"
      assert caller_limits.max_concurrent_tasks == 5

      {:ok, callee_limits} = Blob.node_limits(clamped, @callee)
      assert callee_limits.timeout == "30s"
      assert callee_limits.max_concurrent_tasks == 5
    end
  end

  # ============================================================================
  # Error taxonomy — one mutation, one specific error
  # ============================================================================

  describe "parse/1 errors" do
    test "invalid JSON" do
      assert {:error, {:invalid_json, _}} = Blob.parse("{not json")
      assert {:error, {:invalid_json, nil}} = Blob.parse(nil)
      assert {:error, {:invalid_structure, "", _}} = Blob.parse("[1,2]")
    end

    test "unsupported canonical" do
      assert {:error, {:unsupported_canonical, "jcs-2"}} =
               golden() |> Map.put("canonical", "jcs-2") |> Blob.parse()

      assert {:error, {:unsupported_canonical, nil}} =
               golden() |> Map.delete("canonical") |> Blob.parse()
    end

    test "a key that is no string is unknown, at the top and on a node" do
      assert {:error, {:unknown_field, _}} = golden() |> Map.put(nil, 1) |> Blob.parse()

      assert {:error, {:unknown_field, "nodes[" <> _}} =
               golden() |> put_in(["nodes", @callee, nil], 1) |> Blob.parse()
    end

    test "unknown fields at every level" do
      assert {:error, {:unknown_field, "signature"}} =
               golden() |> Map.put("signature", "x") |> Blob.parse()

      assert {:error, {:unknown_field, "nodes[" <> _}} =
               golden()
               |> put_in(["nodes", @callee, "policy"], %{})
               |> Blob.parse()
    end

    test "nodes must be an object" do
      assert {:error, {:invalid_structure, "nodes", _}} =
               golden() |> Map.put("nodes", []) |> Blob.parse()

      assert {:error, {:invalid_structure, "nodes", _}} =
               golden() |> Map.delete("nodes") |> Blob.parse()

      assert {:error, {:invalid_structure, "nodes[r:local.x]", _}} =
               golden() |> put_in(["nodes", "r:local.x"], "oops") |> Blob.parse()
    end

    test "node refs must parse and be name-level" do
      assert {:error, {:invalid_node_ref, "garbage"}} =
               golden() |> put_in(["nodes", "garbage"], node_stub()) |> Blob.parse()

      pinned = "r:local.daily-report:1.0.0"

      assert {:error, {:invalid_node_ref, ^pinned}} =
               golden() |> put_in(["nodes", pinned], node_stub()) |> Blob.parse()
    end

    test "limits are required and validated" do
      assert {:error, {:invalid_structure, path, _}} =
               golden()
               |> update_in(["nodes", @callee], &Map.delete(&1, "limits"))
               |> Blob.parse()

      assert path =~ "limits"

      assert {:error, {:invalid_limits, @callee, {:invalid_limit, :timeout, _}}} =
               golden()
               |> put_in(["nodes", @callee, "limits", "timeout"], "forever")
               |> Blob.parse()
    end

    test "edge keys reject reserved, pinned, and ambiguous spellings" do
      for bad <- [
            "@bogus",
            "#{@callee}|",
            "#{@callee}|a|b",
            "#{@callee}:0.3.3|source",
            "not a ref"
          ] do
        assert {:error, {:invalid_edge_key, @caller, ^bad}} =
                 golden()
                 |> put_in(["nodes", @caller, "edges", bad], %{})
                 |> Blob.parse(),
               "expected #{inspect(bad)} to be rejected"
      end
    end

    test "edge targets must have node entries" do
      dangling = "r:local.ghost"

      assert {:error, {:dangling_edge, @caller, ^dangling}} =
               golden()
               |> put_in(["nodes", @caller, "edges", dangling], %{})
               |> Blob.parse()
    end

    test "resource shapes are validated per kind" do
      # An edge binds no vault: its credential needs are unbound.
      assert {:error, {:unknown_field, "nodes[#{@caller}].edges[#{@callee}|source].vault"}} =
               golden()
               |> put_in(["nodes", @caller, "edges", "#{@callee}|source", "vault"], %{
                 "entry_id" => "vault-1"
               })
               |> Blob.parse()

      assert {:error, {:invalid_resource, @caller, _, :egress, _}} =
               golden()
               |> put_in(
                 ["nodes", @caller, "edges", "#{@callee}|source", "egress"],
                 %{"domains" => ["x.com"], "ports" => [443]}
               )
               |> Blob.parse()

      assert {:error, {:invalid_resource, @caller, _, :tools, _}} =
               golden()
               |> put_in(["nodes", @caller, "edges", "#{@callee}|source", "tools"], [
                 "storage.read",
                 ""
               ])
               |> Blob.parse()

      assert {:error, {:invalid_resource, @caller, _, :tool_servers, _}} =
               golden()
               |> put_in(["nodes", @caller, "edges", "#{@callee}|source", "tool_servers"], [
                 %{"tool_patterns" => ["a.*"]}
               ])
               |> Blob.parse()
    end

    test "a tool server carrying a description baseline is refused as an unknown key" do
      assert {:error,
              {:invalid_resource, @caller, _, :tool_servers,
               "unknown key \"descriptions_digest\""}} =
               golden()
               |> put_in(["nodes", @caller, "edges", "#{@callee}|source", "tool_servers"], [
                 %{
                   "server_digest" => "sha256:srv",
                   "server_name" => "github",
                   "tool_patterns" => ["github.*"],
                   "descriptions_digest" => "sha256:descriptions",
                   "record" => %{"address" => "https://api.github.example/mcp"}
                 }
               ])
               |> Blob.parse()
    end

    test "a tool server's record names its address, each value by name and a program's " <>
           "settings, never a literal's value" do
      server = fn record ->
        golden()
        |> put_in(["nodes", @caller, "edges", "#{@callee}|source", "tool_servers"], [
          %{
            "server_digest" => "sha256:srv",
            "server_name" => "github",
            "tool_patterns" => ["github.*"],
            "record" => record
          }
        ])
        |> Blob.parse()
      end

      held = %{
        "address" => "npx -y server-github",
        "env" => [
          %{"name" => "GITHUB_TOKEN", "entry" => "personal"},
          %{"name" => "NODE_ENV", "literal" => true}
        ],
        "folder" => "kept",
        "hosts" => ["api.github.com", "github.com"],
        "home_max_bytes" => 1_073_741_824
      }

      # Each setting but the folder is absent when unset; no host at all is
      # a list of its own.
      bare = Map.take(held, ["address", "env", "folder"])
      http = %{"address" => "https://mcp.example/v1", "headers" => []}

      for record <- [
            held,
            bare,
            %{bare | "folder" => "scratch"},
            Map.put(bare, "hosts", []),
            http
          ] do
        assert {:ok, blob} = server.(record)

        assert %Edge{tool_servers: [%{record: ^record}]} =
                 blob.nodes[@caller].edges["#{@callee}|source"]
      end

      for refused <- [
            nil,
            Map.delete(held, "address"),
            Map.put(held, "headers", []),
            put_in(held, ["env", Access.at(1), "value"], "production"),
            put_in(held, ["env", Access.at(0), "literal"], true),
            Map.update!(held, "env", &Enum.reverse/1),
            Map.update!(held, "env", &(&1 ++ [%{"name" => "NODE_ENV", "entry" => "x"}])),
            Map.delete(held, "folder"),
            %{held | "folder" => "shared"},
            %{held | "hosts" => nil},
            %{held | "hosts" => ["github.com", "api.github.com"]},
            %{held | "hosts" => ["github.com", "github.com"]},
            %{held | "hosts" => [""]},
            %{held | "home_max_bytes" => nil},
            %{held | "home_max_bytes" => 0},
            %{held | "home_max_bytes" => "1 GiB"},
            # A record written while a program could name its memory bound.
            Map.put(held, "memory_bytes", 268_435_456),
            Map.put(held, "sign_in_command", "gh auth login"),
            Map.put(http, "folder", "kept"),
            Map.put(http, "hosts", ["mcp.example"])
          ] do
        assert {:error, {:invalid_resource, @caller, _, :tool_servers, _}} = server.(refused),
               inspect(refused)
      end
    end
  end

  # ============================================================================
  # The golden blob
  # ============================================================================

  @golden_path Path.expand(
                 "../../support/fixtures/authority/resolved_policy_golden.json",
                 __DIR__
               )

  describe "the golden blob" do
    test "holds an attached and a disclose-only need, and round-trips" do
      blob = @golden_path |> File.read!() |> Blob.parse() |> elem(1)

      {:ok, source} = Blob.lookup_edge(blob, @caller, @callee, "source")

      assert %{attach: %{in: "header", name: "apikey", template: "{value}"}, disclose: true} =
               source.needs["key"]

      {:ok, dest} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      assert dest.needs["key"].attach == nil

      assert Blob.parse(Blob.to_map(blob)) == {:ok, blob}

      # A child's edge crosses the wire and back.
      {:ok, root} =
        Authority.root(%{source_ref: @caller, activation: %{}}, blob, ceiling: Fixtures.ceiling())

      child = Authority.bound_child(root, @callee, source)

      assert {:ok, back} =
               child
               |> Authority.to_wire()
               |> Jason.encode!()
               |> Jason.decode!()
               |> Authority.from_wire()

      assert back.resources == source
      assert back.policy == root.policy
    end
  end

  # ============================================================================
  # The old shape
  # ============================================================================

  describe "an edge that holds flows" do
    test "is no edge: a blob written with one does not parse" do
      edge = "#{@callee}|source"

      stored =
        put_in(golden(), ["nodes", @caller, "edges", edge, "flows"], [
          %{"from" => "pinned", "to" => "prod.supabase.co"}
        ])

      assert Blob.parse(stored) ==
               {:error, {:unknown_field, "nodes[#{@caller}].edges[#{edge}].flows"}}

      refute Map.has_key?(Map.from_struct(%Edge{}), :flows)
    end
  end

  defp node_stub do
    %{"limits" => limits_map(), "edges" => %{}}
  end
end
