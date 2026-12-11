# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Authority.Manifest do
  @moduledoc """
  The authority an activation graph's manifests grant: the policy blob a
  run's root is built on (`Prima.Authority.root/3`), read from each
  node's manifest at the release the activation resolved, and nothing
  else. No person's decision enters it: the manifest is the ceiling, and
  what a run may use inside it is asked at the call (`Prima.Question.Line`).

  Every edge A → B carries B's own resources, and the source's
  `@ingress` edge its own:

    * `egress`, `storage` and `tools` from the declared caps
      (`declared_caps/2`), the tool patterns expanded against the live
      catalog (`granted_tools/1`), and schemes absent read as https only;
    * each credential need B declares (`Prima.Manifest.Needs.offered/1`,
      a credential kind), unbound: the `provider` its type names, the
      `fields` the reagent reads it by, the OAuth `scopes` and its
      `attach` rule (absent for a disclose-only need). The entry a call
      uses is the one the person's answer to its credential line names.

  Each node's limits are `Prima.Limits.defaults/0` under its declared
  `caps.limits`. A manifest with no `needs` or `caps` blocks grants
  nothing but the default limits; one whose `caps` block does not meet
  the grammar, or that does not decode, is refused by the ref it was read
  under (`{:corrupt, {:manifest, ref}}`), never read as asking for
  nothing.

  Every node is read at the release the closure resolved
  (`closure_rows/3`), never at its latest: a dependency its dependent pins
  is granted what that release asks.
  """

  alias Prima.Authority.Blob
  alias Prima.Manifest.Caps
  alias Prima.Manifest.Needs
  alias Prima.ToolPattern
  alias Sanctum.Consent.Entries
  alias Sanctum.Context

  # The actions a pattern never grants: each binds or ends a standing
  # conduit, sets runs firing on their own or rearranges the person's
  # screen, so it is granted only where it is named. No source asks for
  # one (`declared_caps/2`).
  @exact_only Caps.agent_only_tools()

  # The provider's own search: no catalog action, so no pattern reaches
  # it, and a grant carries it only by its name. No source asks for it
  # (`declared_caps/2`).
  @provider_search "native_search"

  @ingress Blob.ingress_key()

  @doc """
  The policy blob the activation `graph` (node ref → release digest)
  grants its source `source_ref`, as the module doc builds it.

  `opts[:rows]` are the closure's rows by node key when the caller holds
  them (`closure_rows/3`), and `opts[:source_row]` the source's row the
  activation was resolved from, its latest release when neither is given.
  A node the rows do not hold is `{:error, {node, {:missing_node_row,
  reason}}}`.
  """
  @spec build(Context.t(), %{String.t() => String.t()}, String.t(), keyword()) ::
          {:ok, Blob.t()} | {:error, term()}
  def build(%Context{} = ctx, graph, source_ref, opts \\ [])
      when is_map(graph) and is_binary(source_ref) do
    with {:ok, rows} <- build_rows(ctx, graph, source_ref, opts),
         {:ok, nodes} <- build_nodes(graph, rows, source_ref) do
      Blob.parse(%{"canonical" => Blob.canonical(), "nodes" => nodes})
    end
  end

  @doc """
  The rows the closure resolved, by node key: the walk
  `Compendium.Activation` makes from the source (a dependency its
  dependent's manifest pins at that version, any other at its latest),
  each held to the release digest the closure's graph records. A row the
  graph does not record at that digest is `{:error, {:activation_moved,
  node_key}}`: the closure moved under the read. A dependency whose stored
  manifest does not decode, the source's among them, is `{:error,
  {:corrupt, {:manifest, node_key}}}`: read as declaring nothing, its
  needs would drop out of the grant.
  """
  @spec closure_rows(Context.t(), map(), %{String.t() => String.t()}) ::
          {:ok, %{String.t() => map()}} | {:error, term()}
  def closure_rows(%Context{} = ctx, source_row, graph) when is_map(graph),
    do: walk_rows(ctx, source_row, graph, %{})

  @doc """
  What a stored manifest's `caps` block asks for: the block normalized,
  `Prima.Manifest.Caps.empty/0` for a manifest that declares none, and
  `{:error, {:corrupt, {:manifest, source_ref}}}` for a block that is
  present but does not meet the grammar this release enforces. Such a
  block is refused, never read as asking for nothing.

  No source asks for `#{Enum.join(@exact_only, "`, `")}` or the
  provider's own search, `#{@provider_search}`, whatever its manifest
  says: an entry stored with a manifest that names one, past the publish
  that refuses it (`Prima.Manifest.Caps`), is granted none of them.
  """
  @spec declared_caps(map(), String.t()) ::
          {:ok, map()} | {:error, {:corrupt, {:manifest, String.t()}}}
  def declared_caps(manifest, source_ref) when is_map(manifest) do
    case Caps.from_manifest(manifest, &Arca.Storage.valid_guest_path?/1) do
      %{} = caps ->
        {:ok, %{caps | tools: caps.tools -- [@provider_search | @exact_only]}}

      nil ->
        if Map.has_key?(manifest, "caps"),
          do: {:error, {:corrupt, {:manifest, source_ref}}},
          else: {:ok, Caps.empty()}
    end
  end

  @doc """
  Expand tool patterns against the registered tool catalog. Grants are
  built expanded: a pattern is not a stable capability, so an action
  added upstream later is outside a grant built before it.

  `#{Enum.join(@exact_only, "`, `")}` are granted only by their exact
  names, never by a pattern (`*`, `feed.*`, `layout.*` or any other).
  """
  @spec expand_tools([String.t()]) :: [String.t()]
  def expand_tools(patterns) when is_list(patterns) do
    patterns
    # The operation table's own roster, so a grant built here can only
    # name actions the table can serve; an unloaded table raises
    # `Sanctum.Catalog.NotLoadedError` rather than answer none.
    |> ToolPattern.expand(Sanctum.Catalog.tool_actions())
    |> Enum.reject(&(&1 in @exact_only and &1 not in patterns))
  end

  @doc """
  What a node's grant holds of the tools `patterns` names: their catalog
  actions (`expand_tools/1`), and the provider's own search,
  `#{@provider_search}`, by its name when `patterns` names it.
  """
  @spec granted_tools([String.t()]) :: [String.t()]
  def granted_tools(patterns) when is_list(patterns) do
    expand_tools(patterns) ++ if(@provider_search in patterns, do: [@provider_search], else: [])
  end

  # ---------------------------------------------------------------------------
  # The closure's rows
  # ---------------------------------------------------------------------------

  defp build_rows(ctx, graph, source_ref, opts) do
    case Keyword.fetch(opts, :rows) do
      {:ok, rows} when is_map(rows) ->
        {:ok, rows}

      :error ->
        with {:ok, source_row} <- source_row(ctx, source_ref, opts),
             do: closure_rows(ctx, source_row, graph)
    end
  end

  defp source_row(ctx, source_ref, opts) do
    case Keyword.fetch(opts, :source_row) do
      {:ok, row} when is_map(row) ->
        {:ok, row}

      :error ->
        with {:ok, ref} <- Prima.EntryRef.parse(source_ref),
             {:ok, row} <- Entries.get_latest(ctx, ref.name, ref.namespace, ref.kind) do
          {:ok, row}
        else
          {:error, reason} -> {:error, {source_ref, {:missing_node_row, reason}}}
        end
    end
  end

  defp walk_rows(ctx, row, graph, rows) do
    key = Prima.EntryRow.node_key(row)

    cond do
      Map.has_key?(rows, key) ->
        {:ok, rows}

      Map.get(graph, key) != Map.get(row, :release_digest) ->
        {:error, {:activation_moved, key}}

      true ->
        with {:ok, manifest} <- manifest(row, key),
             do: walk_dependencies(ctx, {key, row}, manifest, graph, rows)
    end
  end

  defp walk_dependencies(ctx, {key, row}, manifest, graph, rows) do
    manifest
    |> dependencies()
    |> Enum.reduce_while({:ok, Map.put(rows, key, row)}, fn dep, {:ok, rows} ->
      # As the activation walks: an optional dependency whose release is
      # not installed is skipped; any other that does not read leaves the
      # closure incomplete.
      case dependency_row(ctx, dep) do
        {:ok, dep_row} ->
          case walk_rows(ctx, dep_row, graph, rows) do
            {:ok, rows} -> {:cont, {:ok, rows}}
            {:error, _} = refused -> {:halt, refused}
          end

        {:error, :not_found} when dep.optional == true ->
          {:cont, {:ok, rows}}

        {:error, :not_found} ->
          dep_key = Prima.EntryRef.build(dep.dep_kind, dep.dep_namespace, dep.dep_name)
          {:halt, {:error, {:incomplete, {:unresolvable_dependency, dep_key}}}}

        {:error, _} = refused ->
          {:halt, refused}
      end
    end)
  end

  defp dependency_row(ctx, %{dep_version: version} = dep) when is_binary(version),
    do: Entries.get_entry(ctx, dep.dep_name, version, dep.dep_namespace, dep.dep_kind)

  defp dependency_row(ctx, dep),
    do: Entries.get_latest(ctx, dep.dep_name, dep.dep_namespace, dep.dep_kind)

  # ---------------------------------------------------------------------------
  # The nodes
  # ---------------------------------------------------------------------------

  defp build_nodes(graph, rows, source_ref) do
    Enum.reduce_while(Enum.sort(Map.keys(graph)), {:ok, %{}}, fn node_key, {:ok, acc} ->
      case node_grant(rows, node_key) do
        {:ok, grant} -> {:cont, {:ok, Map.put(acc, node_key, grant)}}
        {:error, reason} -> {:halt, {:error, {node_key, reason}}}
      end
    end)
    |> case do
      {:ok, grants} -> nodes(grants, graph, source_ref)
      {:error, _} = refused -> refused
    end
  end

  # Each node of the blob: its limits, and an edge into each dependency it
  # declares, carrying that dependency's own resources, beside the
  # source's ingress edge carrying its own. A dependency edge into no node
  # of the graph is `{:dangling_dep, key}`.
  defp nodes(grants, graph, source_ref) do
    Enum.reduce_while(Enum.sort(grants), {:ok, %{}}, fn {node_key, grant}, {:ok, acc} ->
      grant.manifest
      |> direct_dep_keys(graph, node_key)
      |> Enum.reduce_while({:ok, %{}}, fn dep_key, {:ok, edges} ->
        case Map.fetch(grants, dep_key) do
          {:ok, dep} -> {:cont, {:ok, Map.put(edges, dep_key, edge(dep))}}
          :error -> {:halt, {:error, {:dangling_dep, dep_key}}}
        end
      end)
      |> case do
        {:ok, edges} ->
          edges =
            if node_key == source_ref, do: Map.put(edges, @ingress, edge(grant)), else: edges

          {:cont, {:ok, Map.put(acc, node_key, %{"limits" => grant.limits, "edges" => edges})}}

        {:error, _} = refused ->
          {:halt, refused}
      end
    end)
  end

  defp edge(%{resources: resources, needs: needs}) when needs == %{}, do: resources
  defp edge(%{resources: resources, needs: needs}), do: Map.put(resources, "needs", needs)

  defp node_grant(rows, node_key) do
    with {:ok, row} <- closure_row(rows, node_key),
         {:ok, manifest} <- manifest(row, node_key),
         {:ok, caps} <- declared_caps(manifest, node_key) do
      {:ok,
       %{
         manifest: manifest,
         resources: resources(caps),
         limits: limits(caps),
         needs: needs(manifest)
       }}
    end
  end

  # Schemes absent means https only: the one place the default
  # materializes.
  defp resources(caps) do
    %{
      "egress" => %{
        "domains" => caps.egress.domains,
        "methods" => caps.egress.methods,
        "schemes" => if(caps.egress.schemes == [], do: ["https"], else: caps.egress.schemes),
        "private_ips" => caps.egress.private_ips
      },
      "storage" => %{
        "paths" => caps.storage.paths,
        "actions" => caps.storage.actions
      },
      "tools" => granted_tools(caps.tools)
    }
  end

  defp limits(caps) do
    Prima.Limits.defaults()
    |> Map.from_struct()
    |> Map.merge(caps.limits)
    |> Map.new(fn
      {:rate_limit, %{requests: requests, window: window}} ->
        {"rate_limit", %{"requests" => requests, "window" => window}}

      {key, value} ->
        {Atom.to_string(key), value}
    end)
  end

  # Each credential need the node is offered, unbound, under its declared
  # name: the qualifier of its `kind:provider` type, the fields, the
  # scopes, the attach rule and, when the reagent may also read it,
  # `disclose`. A need naming a reagent binds nothing.
  defp needs(manifest) do
    for need <- Needs.offered(manifest) || [],
        need.kind in Needs.binding_kinds(),
        into: %{} do
      {need.name,
       %{"provider" => need.qualifier, "fields" => need.fields}
       |> Prima.MapUtil.put_present("scopes", if(need.scopes == [], do: nil, else: need.scopes))
       |> Prima.MapUtil.put_present("attach", need.attach && Needs.attach_to_map(need.attach))
       |> Prima.MapUtil.put_present("disclose", if(need.disclose, do: true))}
    end
  end

  # A closure node's row, at the release the closure resolved.
  defp closure_row(rows, node_key) do
    case Map.fetch(rows, node_key) do
      {:ok, row} -> {:ok, row}
      :error -> {:error, {:missing_node_row, :not_in_closure}}
    end
  end

  # The node's dependency edges: every declared dependency, except an
  # optional one the activation does not carry: it is not installed, and
  # an edge to nothing would dangle. A required dependency always edges:
  # the activation refused to resolve without it.
  defp direct_dep_keys(manifest, graph, node_key) do
    manifest
    |> dependencies()
    |> Enum.map(fn dep ->
      {Prima.EntryRef.build(dep.dep_kind, dep.dep_namespace, dep.dep_name), dep.optional == true}
    end)
    |> Enum.reject(fn {key, optional?} -> optional? and not Map.has_key?(graph, key) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.reject(&(&1 == node_key))
  end

  defp dependencies(manifest) do
    case Prima.Manifest.Dependencies.from_manifest(manifest) do
      {:ok, deps} -> deps
      {:error, _} -> []
    end
  end

  # A manifest that does not decode is a damaged row, refused by the ref
  # it was read under and never by its bytes.
  defp manifest(row, ref) do
    case Prima.Manifest.decode_strict(Map.get(row, :manifest)) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, :malformed_manifest} -> {:error, {:corrupt, {:manifest, ref}}}
    end
  end
end
