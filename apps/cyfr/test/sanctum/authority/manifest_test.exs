# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.ManifestTest do
  @moduledoc """
  A run's grant is its activation graph's manifests and nothing else:
  every edge carries its target's declared egress, storage and tools and
  its credential needs unbound, each node the default limits under what
  it declares, and no entry is bound anywhere.
  """

  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Sanctum.Authority.Manifest

  @app "r:local.manifest-app"
  @db "r:local.manifest-db"

  @db_manifest %{
    "needs" => %{
      "database" => %{
        "type" => "api_key:supabase.co",
        "hosts" => ["abc.supabase.co"],
        "reason" => "to reach the database",
        "fields" => ["anon_key"],
        "attach" => %{"in" => "header", "name" => "apikey", "template" => "{value}"},
        "disclose" => true
      },
      "signing" => %{
        "type" => "api_key:supabase.co",
        "hosts" => ["abc.supabase.co"],
        "reason" => "to sign",
        "fields" => ["secret"]
      }
    },
    "caps" => %{
      "egress" => %{"domains" => ["abc.supabase.co"]},
      "limits" => %{"timeout" => "45s"}
    }
  }

  @app_manifest %{
    "dependencies" => %{"static" => ["r:local.manifest-db:1.0.0"]},
    "caps" => %{
      "egress" => %{"domains" => ["api.example.com"], "methods" => ["GET"]},
      "storage" => %{"paths" => ["data/"], "actions" => ["read"]},
      "tools" => ["execution.logs"]
    }
  }

  @graph %{@app => "sha256:app", @db => "sha256:db"}

  setup do
    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp rows(app \\ @app_manifest, db \\ @db_manifest) do
    %{
      @app => %{manifest: Jason.encode!(app), release_digest: "sha256:app"},
      @db => %{manifest: Jason.encode!(db), release_digest: "sha256:db"}
    }
  end

  test "every edge carries its target's declarations and its needs unbound", %{ctx: ctx} do
    assert {:ok, %Blob{} = blob} = Manifest.build(ctx, @graph, @app, rows: rows())

    {:ok, ingress} = Blob.ingress(blob, @app)
    assert ingress.egress.domains == ["api.example.com"]
    assert ingress.egress.methods == ["GET"]
    # Schemes absent read as https only.
    assert ingress.egress.schemes == ["https"]
    assert ingress.storage == %{paths: ["data/"], actions: ["read"]}
    assert ingress.tools == ["execution.logs"]
    assert ingress.needs == %{}
    assert ingress.vault == nil

    {:ok, edge} = Blob.lookup_edge(blob, @app, @db, "")
    assert edge.egress.domains == ["abc.supabase.co"]
    assert edge.vault == nil

    assert edge.needs == %{
             "database" => %{
               provider: "supabase.co",
               fields: ["anon_key"],
               scopes: [],
               attach: %{in: "header", name: "apikey", template: "{value}"},
               disclose: true
             },
             "signing" => %{
               provider: "supabase.co",
               fields: ["secret"],
               scopes: [],
               attach: nil,
               disclose: false
             }
           }
  end

  test "each node's limits are the defaults under what it declares", %{ctx: ctx} do
    {:ok, blob} = Manifest.build(ctx, @graph, @app, rows: rows())
    defaults = Prima.Limits.defaults()

    assert blob.nodes[@db].limits.timeout == "45s"
    assert blob.nodes[@app].limits.timeout == defaults.timeout
    assert blob.nodes[@app].limits.max_memory_bytes == defaults.max_memory_bytes
  end

  test "a root built on it names no profile, consent or account", %{ctx: ctx} do
    {:ok, blob} = Manifest.build(ctx, @graph, @app, rows: rows())

    assert {:ok, authority} =
             Authority.root(%{source_ref: @app, activation: @graph}, blob,
               ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
             )

    assert authority.profile_id == nil
    assert authority.consent_id == nil
    assert authority.source_ref == @app
  end

  test "a pattern expands against the catalog, and never to an action granted by name alone",
       %{ctx: ctx} do
    app =
      put_in(@app_manifest, ["caps", "tools"], ["execution.*", "native_search"])

    {:ok, blob} = Manifest.build(ctx, @graph, @app, rows: rows(app))
    {:ok, ingress} = Blob.ingress(blob, @app)

    assert "execution.logs" in ingress.tools
    assert Enum.all?(ingress.tools, &String.starts_with?(&1, "execution."))
    refute "native_search" in ingress.tools
  end

  test "a caps block outside the grammar is that damage, never a grant of nothing",
       %{ctx: ctx} do
    db = put_in(@db_manifest, ["caps", "storage"], %{"paths" => ["data//x/"]})

    assert Manifest.build(ctx, @graph, @app, rows: rows(@app_manifest, db)) ==
             {:error, {@db, {:corrupt, {:manifest, @db}}}}
  end

  test "a manifest that does not decode is damage", %{ctx: ctx} do
    rows = put_in(rows(), [@db, :manifest], "{not json")

    assert Manifest.build(ctx, @graph, @app, rows: rows) ==
             {:error, {@db, {:corrupt, {:manifest, @db}}}}
  end

  test "a node the closure did not resolve is refused", %{ctx: ctx} do
    assert {:error, {@db, {:missing_node_row, :not_in_closure}}} =
             Manifest.build(ctx, @graph, @app, rows: Map.delete(rows(), @db))
  end

  test "an optional dependency the activation does not carry has no edge; a required one dangles",
       %{ctx: ctx} do
    optional =
      put_in(@app_manifest, ["dependencies"], %{
        "static" => [%{"ref" => "r:local.manifest-db:1.0.0", "optional" => true}]
      })

    graph = Map.delete(@graph, @db)
    rows = Map.delete(rows(optional), @db)

    {:ok, blob} = Manifest.build(ctx, graph, @app, rows: rows)
    assert Map.keys(blob.nodes[@app].edges) == [Blob.ingress_key()]

    assert Manifest.build(ctx, graph, @app, rows: Map.delete(rows(), @db)) ==
             {:error, {:dangling_dep, @db}}
  end
end
