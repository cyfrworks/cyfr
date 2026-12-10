# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.BlobTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Blob.Edge
  alias Prima.Destination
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
              "vault" =>
                Fixtures.bound_vault(@caller, "#{@callee}|source", "vault-1", "sha256:aaa",
                  attach: Fixtures.attach_map(),
                  projection: %{
                    "fields" => %{"url" => "url", "anon_key" => "anon key"},
                    "scopes" => []
                  }
                ),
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
              "vault" =>
                Fixtures.bound_vault(@caller, "#{@callee}|dest", "vault-2", "sha256:bbb",
                  projection: %{
                    "fields" => %{"url" => "url", "service_key" => "service_key"},
                    "scopes" => []
                  }
                )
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
               vault: %{
                 entry_id: "vault-1",
                 binding_digest: "sha256:aaa",
                 scope: "athanor",
                 binding_key: "r:local.daily-report|r:supabase.com.database|source|default",
                 destination: %Destination{hosts: ["prod.supabase.co"], scheme: "https"},
                 attach: %{in: "header", name: "Authorization", template: "Bearer {value}"},
                 projection: %{fields: %{"url" => "url", "anon_key" => "anon key"}, scopes: []}
               },
               egress: %{domains: ["prod.supabase.co"], methods: ["GET", "POST"]},
               storage: %{paths: [], actions: []},
               tools: ["storage.read"],
               tool_servers: [
                 %{
                   server_digest: "sha256:srv",
                   server_name: "github",
                   tool_patterns: ["github.*"],
                   descriptions_digest: nil,
                   record: %{"address" => "https://api.github.example/mcp"}
                 }
               ]
             } = source

      {:ok, dest} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      assert dest.vault.entry_id == "vault-2"
      # A disclose-only need's binding attaches nothing.
      assert dest.vault.attach == nil
      assert dest.egress == nil
      assert dest.tools == []
    end

    test "a projection's field map, keyed by the reagent's names, round-trips" do
      blob = parse!(golden())
      {:ok, source} = Blob.lookup_edge(blob, @caller, @callee, "source")

      assert source.vault.projection == %{
               fields: %{"url" => "url", "anon_key" => "anon key"},
               scopes: []
             }

      assert Blob.vault_to_map(source.vault)["projection"] == %{
               "fields" => %{"url" => "url", "anon_key" => "anon key"},
               "scopes" => []
             }

      assert Blob.parse(Blob.to_map(blob)) == {:ok, blob}
      assert blob |> Blob.to_map() |> Jason.encode!() |> Blob.parse() == {:ok, blob}
    end

    test "the ingress edge is an ordinary empty Edge" do
      blob = parse!(golden())

      assert {:ok, %Edge{vault: nil, egress: nil, storage: nil, tools: [], tool_servers: []}} =
               Blob.ingress(blob, @caller)
    end
  end

  # ============================================================================
  # Lookup
  # ============================================================================

  describe "an edge's unbound credential needs" do
    test "read back as written, each need's provider, fields, scopes and attach rule" do
      map = Fixtures.manifest_graph_map()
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

  describe "entry_digest_conflicts/1" do
    test "the same entry with two binding digests is listed" do
      blob = parse!(golden())
      assert Blob.entry_digest_conflicts(blob) == []

      conflicted =
        golden()
        |> put_in(
          ["nodes", @caller, "edges", "#{@callee}|dest", "vault"],
          Fixtures.bound_vault(@caller, "#{@callee}|dest", "vault-1", "sha256:other",
            projection: %{"fields" => %{"url" => "url"}, "scopes" => []}
          )
        )
        |> parse!()

      assert Blob.entry_digest_conflicts(conflicted) == ["vault-1"]
    end

    test "a named binding's entry counts as the default's does" do
      named =
        Fixtures.bound_vault(@caller, "#{@callee}|dest", "vault-1", "sha256:other",
          name: "Second",
          projection: %{"fields" => %{"url" => "url"}, "scopes" => []}
        )

      conflicted =
        golden()
        |> put_in(["nodes", @caller, "edges", "#{@callee}|dest", "vault", "named"], %{
          "Second" => named
        })
        |> parse!()

      assert Blob.entry_digest_conflicts(conflicted) == ["vault-1"]
    end
  end

  describe "lookup" do
    test "edge_key/2 canonical spelling" do
      assert Blob.edge_key(@callee, "") == @callee
      assert Blob.edge_key(@callee, "source") == "#{@callee}|source"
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
      assert {:error, {:invalid_resource, @caller, _, :vault, _}} =
               golden()
               |> update_in(
                 ["nodes", @caller, "edges", "#{@callee}|source", "vault"],
                 &Map.delete(&1, "entry_id")
               )
               |> Blob.parse()

      assert {:error, {:invalid_resource, @caller, _, :vault, _}} =
               golden()
               |> put_in(
                 ["nodes", @caller, "edges", "#{@callee}|source", "vault", "projection"],
                 %{"fields" => %{"url" => "url"}, "scopes" => [], "rows" => ["*"]}
               )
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
  # Bindings: scope, destination, attach, named, selected, provided
  # ============================================================================

  @golden_path Path.expand(
                 "../../support/fixtures/authority/resolved_policy_golden.json",
                 __DIR__
               )

  @dest_key "#{@callee}|dest"

  defp vault_path(edge_key), do: ["nodes", @caller, "edges", edge_key, "vault"]

  defp with_vault(edge_key, vault), do: put_in(golden(), vault_path(edge_key), vault)

  @dest_projection %{
    "fields" => %{"url" => "url", "service_key" => "service_key"},
    "scopes" => []
  }

  defp named(name, entry_id \\ "vault-named", opts \\ []) do
    Fixtures.bound_vault(
      @caller,
      @dest_key,
      entry_id,
      "sha256:named",
      [name: name] ++ Keyword.put_new(opts, :projection, @dest_projection)
    )
  end

  defp dest_vault(opts \\ []),
    do:
      Fixtures.bound_vault(
        @caller,
        @dest_key,
        "vault-2",
        "sha256:bbb",
        Keyword.put_new(opts, :projection, @dest_projection)
      )

  defp refused?(map), do: match?({:error, {:invalid_resource, _, _, :vault, _}}, Blob.parse(map))

  describe "bindings" do
    test "a vault key that is no string is refused" do
      refute refused?(with_vault(@dest_key, dest_vault()))
      assert refused?(with_vault(@dest_key, Map.put(dest_vault(), nil, 1)))
    end

    test "a bound entry or a named account without a projection, or with a null one, is refused" do
      refused =
        {:error, {:invalid_resource, @caller, @dest_key, :vault, "projection must be an object"}}

      for damaged <- [&Map.delete(&1, "projection"), &Map.put(&1, "projection", nil)] do
        assert Blob.parse(with_vault(@dest_key, damaged.(dest_vault()))) == refused

        named = %{"Archive" => damaged.(named("Archive"))}
        assert Blob.parse(with_vault(@dest_key, dest_vault(named: named))) == refused
      end

      # The same named account with its projection parses.
      assert {:ok, _blob} =
               Blob.parse(
                 with_vault(@dest_key, dest_vault(named: %{"Archive" => named("Archive")}))
               )
    end

    test "the golden blob holds a bound, a named, a resolved and a provided edge, and round-trips" do
      blob = @golden_path |> File.read!() |> Blob.parse() |> elem(1)

      {:ok, source} = Blob.lookup_edge(blob, @caller, @callee, "source")
      assert source.vault.scope == "athanor"
      assert source.vault.attach == %{in: "header", name: "apikey", template: "{value}"}
      assert source.vault.destination.paths == ["/rest/v1"]

      assert source.vault.projection == %{
               fields: %{"anon_key" => "anon key", "url" => "url"},
               scopes: []
             }

      {:ok, dest} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      assert dest.vault.attach == nil

      assert dest.vault.projection == %{
               fields: %{"service_key" => "service_key", "url" => "url"},
               scopes: []
             }

      assert %{"Archive" => %{scope: "athanor", entry_id: "vault-entry-archive"}} =
               dest.vault.named

      {:ok, lent} = Blob.lookup_edge(blob, @caller, @callee, "lent")

      assert lent.vault.lender == %{
               profile_id: "prof-supabase",
               consent_id: "consent-supabase-3",
               binding_key: "#{@callee}|@ingress|default"
             }

      assert lent.vault.binding_key == "#{@caller}|#{@callee}|lent|default"

      {:ok, public} = Blob.lookup_edge(blob, @caller, @callee, "public")

      assert %{provided: %{values: %{"anon_key" => "public-anon-key"}, attach: %{}}} =
               public.vault

      assert Blob.bound_vault?(public.vault)

      assert Blob.parse(Blob.to_map(blob)) == {:ok, blob}

      # Both identities of the resolved selection cross the wire and back.
      {:ok, root} =
        Authority.root(
          %{
            profile_id: "prof-daily-report",
            consent_id: "consent-rev-2",
            source_ref: @caller,
            kind: :owner,
            invoke_mode: :open_inert,
            activation: %{}
          },
          blob,
          ceiling: Fixtures.ceiling()
        )

      child = Authority.bound_child(root, @callee, lent)

      assert {:ok, back} =
               child
               |> Authority.to_wire()
               |> Jason.encode!()
               |> Jason.decode!()
               |> Authority.from_wire()

      assert back.resources.vault == lent.vault
      assert back.policy == root.policy
    end

    test "a list projection is refused" do
      refute refused?(
               with_vault(
                 @dest_key,
                 dest_vault(projection: %{"fields" => %{"url" => "url"}, "scopes" => []})
               )
             )

      for fields <- [["url"], [], ["url", "service_key"]] do
        assert refused?(
                 with_vault(
                   @dest_key,
                   dest_vault(projection: %{"fields" => fields, "scopes" => []})
                 )
               ),
               inspect(fields)
      end
    end

    test "a map with a non-string value is refused" do
      for fields <- [
            %{"url" => 1},
            %{"url" => nil},
            %{"url" => ["url"]},
            %{"url" => %{"url" => "url"}},
            %{1 => "url"}
          ] do
        assert refused?(
                 with_vault(
                   @dest_key,
                   dest_vault(projection: %{"fields" => fields, "scopes" => []})
                 )
               ),
               inspect(fields)
      end
    end

    test "a field map naming an empty field, or a projection without fields or scopes, is refused" do
      for projection <- [
            %{"fields" => %{"" => "url"}, "scopes" => []},
            %{"fields" => %{"url" => ""}, "scopes" => []},
            %{"scopes" => []},
            %{"fields" => %{"url" => "url"}},
            %{"fields" => %{"url" => "url"}, "scopes" => "none"}
          ] do
        assert refused?(with_vault(@dest_key, dest_vault(projection: projection))),
               inspect(projection)
      end

      # Two of the reagent's names may read one entry field.
      assert {:ok, _blob} =
               Blob.parse(
                 with_vault(
                   @dest_key,
                   dest_vault(
                     projection: %{
                       "fields" => %{"url" => "url", "service_key" => "url"},
                       "scopes" => []
                     }
                   )
                 )
               )
    end

    test "a disclose-only binding writes no rule and reads an absent or a null one as none" do
      blob = parse!(golden())
      {:ok, dest} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      refute Map.has_key?(Blob.vault_to_map(dest.vault), "attach")
      assert {:ok, _canonical} = Prima.JCS.encode(Blob.to_map(blob))

      nulled = with_vault(@dest_key, Map.put(dest_vault(), "attach", nil))
      assert {:ok, blob} = Blob.parse(nulled)
      assert {:ok, %{vault: %{attach: nil}}} = Blob.lookup_edge(blob, @caller, @callee, "dest")
    end

    test "a bound vault names its scope, destination and binding key" do
      for field <- ["scope", "binding_key", "destination"] do
        assert refused?(with_vault(@dest_key, Map.delete(dest_vault(), field))), field
      end

      assert refused?(with_vault(@dest_key, dest_vault(scope: "athanors")))
      assert refused?(with_vault(@dest_key, dest_vault(destination: %{"hosts" => ["*"]})))
      assert refused?(with_vault(@dest_key, dest_vault(destination: %{"hosts" => []})))

      assert refused?(
               with_vault(
                 @dest_key,
                 dest_vault(attach: %{"in" => "body", "name" => "k", "template" => "{value}"})
               )
             )

      assert refused?(
               with_vault(
                 @dest_key,
                 dest_vault(attach: %{"in" => "header", "name" => "k", "template" => "none"})
               )
             )
    end

    test "a bound vault's scope is the athanor's entry or a share" do
      for scope <- ["athanor", "share"] do
        assert {:ok, blob} = Blob.parse(with_vault(@dest_key, dest_vault(scope: scope)))

        assert {:ok, %{vault: %{scope: ^scope}}} =
                 Blob.lookup_edge(blob, @caller, @callee, "dest")
      end

      assert {:error, {:invalid_resource, @caller, @dest_key, :vault, why}} =
               Blob.parse(with_vault(@dest_key, dest_vault(scope: "shared")))

      assert why == "scope must be athanor or share"
    end

    test "a binding key names the node and edge it sits on and its own slot" do
      elsewhere = %{
        dest_vault()
        | "binding_key" => Blob.binding_key(@caller, "#{@callee}|source", nil)
      }

      assert refused?(with_vault(@dest_key, elsewhere))

      other_node = %{dest_vault() | "binding_key" => Blob.binding_key(@callee, @dest_key, nil)}
      assert refused?(with_vault(@dest_key, other_node))

      # `name:` on the unnamed binding, and `default` on a named one.
      assert refused?(with_vault(@dest_key, dest_vault(name: "Archive")))

      default_slot = %{
        named("Archive")
        | "binding_key" => Blob.binding_key(@caller, @dest_key, nil)
      }

      assert refused?(with_vault(@dest_key, dest_vault(named: %{"Archive" => default_slot})))

      other_name = %{
        named("Archive")
        | "binding_key" => Blob.binding_key(@caller, @dest_key, "Other")
      }

      assert refused?(with_vault(@dest_key, dest_vault(named: %{"Archive" => other_name})))

      # An account named "default" is a named slot, never the unnamed one.
      assert {:ok, blob} =
               Blob.parse(
                 with_vault(@dest_key, dest_vault(named: %{"default" => named("default")}))
               )

      {:ok, edge} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      assert edge.vault.named["default"].binding_key == "#{@caller}|#{@dest_key}|name:default"
      assert edge.vault.binding_key == "#{@caller}|#{@dest_key}|default"
    end

    test "named bindings: none on a selection, no empty, repeated or reserved name, no nesting" do
      via = %{"via" => %{"label" => "default"}, "named" => %{"A" => named("A")}}
      assert refused?(with_vault(@dest_key, via))

      assert refused?(with_vault(@dest_key, dest_vault(named: %{})))
      assert refused?(with_vault(@dest_key, dest_vault(named: %{"" => named("")})))
      assert refused?(with_vault(@dest_key, dest_vault(named: %{"a|b" => named("a|b")})))

      # Two names a person reads as one are one name repeated.
      repeated = %{
        "Supabase" => named("Supabase"),
        "supabase" => named("supabase", "vault-other")
      }

      assert refused?(with_vault(@dest_key, dest_vault(named: repeated)))

      nested = Map.put(named("A"), "named", %{"B" => named("B")})
      assert refused?(with_vault(@dest_key, dest_vault(named: %{"A" => nested})))

      lent =
        Map.put(named("A"), "lender", %{
          "profile_id" => "p",
          "consent_id" => "c",
          "binding_key" => "#{@callee}|@ingress|default"
        })

      assert refused?(with_vault(@dest_key, dest_vault(named: %{"A" => lent})))
    end

    test "a lender names its profile, consent and binding key" do
      lender = %{
        "profile_id" => "p",
        "consent_id" => "c",
        "binding_key" => "#{@callee}|@ingress|default"
      }

      assert {:ok, _blob} = Blob.parse(with_vault(@dest_key, dest_vault(lender: lender)))

      for field <- Map.keys(lender) do
        assert refused?(with_vault(@dest_key, dest_vault(lender: Map.delete(lender, field)))),
               field
      end

      assert refused?(
               with_vault(@dest_key, dest_vault(lender: %{lender | "binding_key" => "not a key"}))
             )
    end

    test "provided configuration names its destination, values and attach rule" do
      provided = %{
        "destination" => Fixtures.destination_map(),
        "values" => %{"anon_key" => "public"},
        "attach" => Fixtures.attach_map()
      }

      assert {:ok, blob} = Blob.parse(with_vault(@dest_key, %{"provided" => provided}))
      {:ok, edge} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      assert %{provided: %{values: %{"anon_key" => "public"}}} = edge.vault
      assert Blob.edge_to_map(edge)["vault"] == %{"provided" => provided}

      assert refused?(with_vault(@dest_key, %{"provided" => Map.delete(provided, "attach")}))
      assert refused?(with_vault(@dest_key, %{"provided" => Map.put(provided, "attach", nil)}))
      assert refused?(with_vault(@dest_key, %{"provided" => Map.delete(provided, "values")}))

      too_large = %{provided | "values" => %{"k" => String.duplicate("v", 4096)}}
      assert refused?(with_vault(@dest_key, %{"provided" => too_large}))

      assert refused?(
               with_vault(@dest_key, %{"provided" => provided, "named" => %{"A" => named("A")}})
             )
    end

    test "bound_vault? is true for an entry and for provided configuration" do
      blob = @golden_path |> File.read!() |> Blob.parse() |> elem(1)

      for need <- ["source", "dest", "lent", "public"] do
        {:ok, edge} = Blob.lookup_edge(blob, @caller, @callee, need)
        assert Blob.bound_vault?(edge.vault), need
      end

      refute Blob.bound_vault?(%{via: %{label: "x", binding_digest: nil}})
      refute Blob.bound_vault?(nil)
    end
  end

  describe "vault_for/2" do
    setup do
      blob = @golden_path |> File.read!() |> Blob.parse() |> elem(1)
      {:ok, dest} = Blob.lookup_edge(blob, @caller, @callee, "dest")
      {:ok, public} = Blob.lookup_edge(blob, @caller, @callee, "public")
      %{dest: dest, public: public}
    end

    test "picks the default without its named bindings, or the named account", %{dest: dest} do
      assert {:ok, default} = Blob.vault_for(dest, nil)
      assert default == Map.delete(dest.vault, :named)
      assert default.entry_id == "vault-entry-warehouse"

      assert {:ok, archive} = Blob.vault_for(dest, "Archive")
      assert archive == dest.vault.named["Archive"]
    end

    test "a name in another case is the same account: its binding, under its stored key", %{
      dest: dest
    } do
      for spelled <- ["archive", "ARCHIVE", "aRcHiVe"] do
        assert {:ok, archive} = Blob.vault_for(dest, spelled)
        assert archive == dest.vault.named["Archive"]
        assert {:ok, {_node, _edge, "Archive"}} = Blob.parse_binding_key(archive.binding_key)
      end
    end

    test "a name the edge does not bind is connection_not_granted", %{dest: dest, public: public} do
      assert Blob.vault_for(dest, "Archives") == {:error, :connection_not_granted}
      assert Blob.vault_for(dest, "default") == {:error, :connection_not_granted}
      assert Blob.vault_for(public, "Archive") == {:error, :connection_not_granted}
      assert Blob.vault_for(%Edge{}, "Archive") == {:error, :connection_not_granted}
      assert Blob.vault_for(nil, "Archive") == {:error, :connection_not_granted}
      assert Blob.vault_for(nil, nil) == {:ok, nil}
      assert Blob.vault_for(%Edge{}, nil) == {:ok, nil}
    end
  end

  describe "account names" do
    @account_names Path.expand("../../../../../tests/fixtures/account_names.json", __DIR__)

    # The rule the command line folds by too (`apps/codex/cmd/profile_test.go`
    # reads the same vector), on the Unicode tables the vector names.
    test "fold to the shared vector's keys, and are one account exactly when the keys are" do
      %{"unicode" => unicode, "keys" => keys, "same" => same, "different" => different} =
        @account_names |> File.read!() |> Jason.decode!()

      assert keys != [] and same != [] and different != []

      assert String.Unicode.version() |> Tuple.to_list() |> Enum.join(".") == unicode,
             "the home folds on Unicode #{inspect(String.Unicode.version())}, " <>
               "the vector on #{unicode}"

      for %{"name" => name, "key" => key} <- keys do
        assert Blob.account_name_key(name) == key,
               "#{inspect(name)} folds to #{inspect(Blob.account_name_key(name))}, not #{inspect(key)}"
      end

      for [a, b] <- same, do: assert(Blob.same_account_name?(a, b), "#{a} and #{b} are one")
      for [a, b] <- different, do: refute(Blob.same_account_name?(a, b), "#{a} and #{b} are two")
    end

    test "a blob naming one account twice, in two cases, is refused" do
      named = %{
        "Work" =>
          Fixtures.bound_vault(@caller, "@ingress", "vault-2", "sha256:b",
            name: "Work",
            projection: @dest_projection
          ),
        "WORK" =>
          Fixtures.bound_vault(@caller, "@ingress", "vault-3", "sha256:c",
            name: "WORK",
            projection: @dest_projection
          )
      }

      assert {:error, _reason} =
               Blob.parse(%{
                 "canonical" => "jcs-1",
                 "nodes" => %{
                   @caller => %{
                     "limits" => limits_map(),
                     "edges" => %{
                       "@ingress" => %{
                         "vault" =>
                           Fixtures.bound_vault(@caller, "@ingress", "vault-1", "sha256:a",
                             named: named,
                             projection: @dest_projection
                           )
                       }
                     }
                   }
                 }
               })
    end
  end

  describe "binding keys" do
    test "spell the node, the edge key and the slot, and parse back" do
      for {node, edge, slot} <- [
            {@caller, "@ingress", nil},
            {@caller, @callee, nil},
            {@caller, @dest_key, "Supabase 1"},
            {@caller, @dest_key, "default"}
          ] do
        key = Blob.binding_key(node, edge, slot)
        assert Blob.parse_binding_key(key) == {:ok, {node, edge, slot}}, key
      end

      assert Blob.binding_key(@caller, "@ingress", nil) == "#{@caller}|@ingress|default"
    end

    test "outside the grammar are refused" do
      for bad <- [
            "",
            @caller,
            "#{@caller}|@ingress",
            "#{@caller}|@ingress|",
            "#{@caller}|@ingress|named",
            "#{@caller}|@ingress|name:",
            "#{@caller}|@bogus|default",
            "#{@caller}||default",
            "#{@caller}:1.0.0|@ingress|default",
            "not a ref|@ingress|default",
            nil
          ] do
        assert Blob.parse_binding_key(bad) == :error, inspect(bad)
      end
    end

    test "an edge read alone holds its key to the grammar, not to a place" do
      picked = Map.put(named("Archive"), "attach", Fixtures.attach_map())
      assert {:ok, %Edge{vault: %{binding_key: key}}} = Blob.parse_edge(%{"vault" => picked})
      assert key == "#{@caller}|#{@dest_key}|name:Archive"

      assert {:error, {:invalid_resource, _, _, :vault, _}} =
               Blob.parse_edge(%{"vault" => %{picked | "binding_key" => "nonsense"}})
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
