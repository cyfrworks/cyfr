# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Test.AuthorityGen do
  @moduledoc """
  StreamData generators for the Authority property suite.

  Generates small randomized consent graphs with repeated references,
  self-edges and cycles, plus metadata used as the property-test oracle.
  Digests are synthetic fixture values.
  """

  import StreamData
  import ExUnitProperties, only: [gen: 2]

  alias Prima.Authority
  alias Prima.Authority.Blob

  @kinds ~w(r t)
  @names ~w(alpha bravo charlie delta echo)
  @needs ~w(source dest aux)
  @max_nodes 5
  @max_edges 10

  @doc "A name-level ref from a small alphabet, so collisions are common."
  def ref do
    gen all(kind <- member_of(@kinds), name <- member_of(@names)) do
      "#{kind}:local.#{name}"
    end
  end

  # Two to @max_nodes of the alphabet's refs, each once, drawn by an order
  # over all of them: the alphabet is ten refs, and `uniq_list_of/2` gives
  # up after ten duplicates in a row, which so small a space reaches.
  defp node_refs do
    refs = for kind <- @kinds, name <- @names, do: "#{kind}:local.#{name}"

    gen all(
          count <- integer(2..@max_nodes),
          order <- list_of(integer(), length: length(refs))
        ) do
      refs
      |> Enum.zip(order)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.take(count)
      |> Enum.map(&elem(&1, 0))
    end
  end

  def digest do
    gen all(hex <- string(?a..?f, min_length: 12, max_length: 12)) do
      "sha256:" <> hex
    end
  end

  @doc "Limits straddling the platform ceiling so clamping is exercised."
  def limits_map do
    gen all(
          minutes <- integer(1..60),
          memory <- member_of([1_048_576, 67_108_864, 512 * 1024 * 1024]),
          tasks <- integer(1..100)
        ) do
      %{
        "timeout" => "#{minutes}m",
        "max_memory_bytes" => memory,
        "max_request_size" => 1_048_576,
        "max_response_size" => 5_242_880,
        "rate_limit" => %{"requests" => 100, "window" => "1m"},
        "max_concurrent_tasks" => tasks
      }
    end
  end

  @doc """
  A random resource set for one edge; sometimes empty (invocation-only).
  A bound vault is an athanor entry with its destination, attached or
  disclose-only; its binding key is its place's, set where the edge is
  placed (`build_graph/8`).
  """
  def edge_resources do
    gen all(
          vault? <- boolean(),
          attached? <- boolean(),
          entry <- string(?a..?z, min_length: 3, max_length: 6),
          domains <- list_of(member_of(["a.example", "b.example"]), max_length: 2),
          tools <-
            list_of(member_of(["storage.read", "storage.write", "execution.run"]),
              max_length: 3
            )
        ) do
      base = %{"egress" => %{"domains" => Enum.uniq(domains)}, "tools" => Enum.uniq(tools)}

      if vault? do
        vault = %{
          "entry_id" => "vault-" <> entry,
          "binding_digest" => "sha256:bind-" <> entry,
          "scope" => "athanor",
          "destination" => %{"hosts" => ["a.example"], "scheme" => "https"},
          "projection" => %{"fields" => %{"value" => "value"}, "scopes" => []}
        }

        attach = %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"}
        Map.put(base, "vault", if(attached?, do: Map.put(vault, "attach", attach), else: vault))
      else
        base
      end
    end
  end

  # An edge's bound vault takes the key of the place it is put.
  defp placed(%{"vault" => vault} = resources, from, edge_key),
    do: %{
      resources
      | "vault" => Map.put(vault, "binding_key", Blob.binding_key(from, edge_key, nil))
    }

  defp placed(resources, _from, _edge_key), do: resources

  @doc """
  A randomized graph: `{graph_map, meta}`.

  `meta` includes `source`, `nodes`, `edges` as `{from, to, need}`,
  `declared_needs` per node and `activation`. `self_edges: false` excludes
  self-edges so tests can isolate activation-identity matching.
  """
  def graph(opts \\ []) do
    allow_self = Keyword.get(opts, :self_edges, true)

    gen all(
          node_refs <- node_refs(),
          limits_list <- list_of(limits_map(), length: @max_nodes),
          digests <- uniq_list_of(digest(), length: @max_nodes),
          raw_edges <-
            list_of(
              tuple(
                {integer(0..(@max_nodes - 1)), integer(0..(@max_nodes - 1)),
                 member_of(["" | @needs])}
              ),
              max_length: @max_edges
            ),
          resources_list <- list_of(edge_resources(), length: @max_edges),
          ingress_resources <- edge_resources(),
          source_index <- integer(0..(@max_nodes - 1))
        ) do
      build_graph(
        node_refs,
        limits_list,
        digests,
        raw_edges,
        resources_list,
        ingress_resources,
        source_index,
        allow_self
      )
    end
  end

  defp build_graph(
         node_refs,
         limits_list,
         digests,
         raw_edges,
         resources_list,
         ingress_resources,
         source_index,
         allow_self
       ) do
    n = length(node_refs)
    at = fn index -> Enum.at(node_refs, rem(index, n)) end
    source = at.(source_index)

    edges =
      raw_edges
      |> Enum.map(fn {from, to, need} -> {at.(from), at.(to), need} end)
      |> then(fn edges ->
        if allow_self, do: edges, else: Enum.reject(edges, fn {from, to, _} -> from == to end)
      end)
      |> Enum.uniq_by(fn {from, to, need} -> {from, Blob.edge_key(to, need)} end)

    base_nodes =
      node_refs
      |> Enum.zip(limits_list)
      |> Map.new(fn {ref, limits} -> {ref, %{"limits" => limits, "edges" => %{}}} end)

    nodes =
      edges
      |> Enum.zip(resources_list)
      |> Enum.reduce(base_nodes, fn {{from, to, need}, resources}, acc ->
        key = Blob.edge_key(to, need)
        put_in(acc, [from, "edges", key], placed(resources, from, key))
      end)
      |> put_in([source, "edges", "@ingress"], placed(ingress_resources, source, "@ingress"))

    activation = node_refs |> Enum.zip(digests) |> Map.new()

    declared_needs =
      Map.new(node_refs, fn ref ->
        needs =
          edges
          |> Enum.filter(fn {from, _, need} -> from == ref and need != "" end)
          |> Enum.map(fn {_, _, need} -> need end)
          |> Enum.uniq()
          |> Enum.sort()

        {ref, needs}
      end)

    meta = %{
      source: source,
      nodes: node_refs,
      edges: edges,
      declared_needs: declared_needs,
      activation: activation
    }

    {%{"canonical" => "jcs-1", "nodes" => nodes}, meta}
  end

  @doc "Parse a generated graph map."
  def blob!(graph_map) do
    {:ok, blob} = Blob.parse(graph_map)
    blob
  end

  @doc "Root an authority over a generated graph."
  def rooted({graph_map, meta}, opts \\ []) do
    profile = %{
      profile_id: "prof-gen",
      consent_id: "consent-gen",
      source_ref: meta.source,
      kind: Keyword.get(opts, :kind, :owner),
      invoke_mode: Keyword.get(opts, :invoke_mode, :open_inert),
      activation: meta.activation
    }

    ceiling = Keyword.get_lazy(opts, :ceiling, &Sanctum.Policy.Ceiling.platform_ceiling/0)
    {:ok, auth} = Authority.root(profile, blob!(graph_map), ceiling: ceiling)
    auth
  end

  @doc """
  The invoke target the resolver would build at `auth`'s current node for
  `reference` — declared needs come from the caller's manifest (meta), the
  activation digest from the target's resolution.
  """
  def invoke_at(auth, meta, reference, need) do
    declared =
      case Authority.current_node(auth) do
        {:ok, node} -> Map.get(meta.declared_needs, node, [])
        :unbound -> []
      end

    {:invoke,
     %{
       reference: reference,
       need: need,
       activation_digest: Map.get(meta.activation, reference),
       declared_needs: declared
     }}
  end

  @doc "A random program over a graph: invoke steps with in- and off-graph targets."
  def walk(meta) do
    target = one_of([member_of(meta.nodes), ref(), constant("r:evil.corp.helper")])

    list_of(
      tuple({constant(:call), target, member_of([nil | @needs])}),
      min_length: 1,
      max_length: 12
    )
  end

  @doc """
  Returns nil when the current node declares no needs, otherwise its first declared need.
  """
  def compliant_need(auth, meta) do
    case Authority.current_node(auth) do
      {:ok, node} ->
        case Map.get(meta.declared_needs, node, []) do
          [] -> nil
          [first | _] -> first
        end

      :unbound ->
        nil
    end
  end

  @doc """
  Fold a walk through the charged transition (`Sanctum.Authority.step/5`),
  charging the suite's CYFR,
  following child outcomes and staying put on deny/invalid. Returns the trace as
  `[{auth_before, step, outcome, auth_after}]`.
  """
  def run_walk(auth, meta, steps) do
    {trace, _final} =
      Enum.map_reduce(steps, auth, fn {fun, target_ref, need} = step, acc ->
        outcome =
          Sanctum.Authority.step(
            Arca.Test.SuiteBoot.instance(),
            acc,
            fun,
            invoke_at(acc, meta, target_ref, need),
            {:guarded, "slot_#{System.unique_integer([:positive])}"}
          )

        next =
          case outcome do
            {:child, child} -> child
            {:child_zero, child} -> child
            _ -> acc
          end

        {{acc, step, outcome, next}, next}
      end)

    trace
  end

  @doc "A random target of any of the four shapes, biased toward the graph."
  def target(meta) do
    invoke =
      gen all(
            reference <- one_of([member_of(meta.nodes), ref()]),
            need <- member_of([nil | @needs]),
            activation <-
              one_of([
                constant(nil),
                digest(),
                member_of(Map.values(meta.activation))
              ]),
            declared <- list_of(member_of(@needs), max_length: 3)
          ) do
        {:invoke,
         %{
           reference: reference,
           need: need,
           activation_digest: activation,
           declared_needs: Enum.uniq(declared)
         }}
      end

    one_of([
      invoke,
      gen all(
            tool <- member_of(["storage", "entry", "execution"]),
            action <- member_of(["read", "write", "run", "search"])
          ) do
        {:tool, %{tool: tool, action: action}}
      end,
      gen all(server <- digest(), tool <- string(?a..?z, min_length: 3, max_length: 8)) do
        {:external_tool, %{server_digest: server, tool: tool}}
      end,
      constant({:event, %{"progress" => 1}})
    ])
  end

  @doc "Outgoing edges per node, from meta: `%{from => [{to, need}]}`."
  def outgoing(meta) do
    meta.edges
    |> Enum.group_by(fn {from, _, _} -> from end, fn {_, to, need} -> {to, need} end)
    |> then(&Map.new(meta.nodes, fn ref -> {ref, Map.get(&1, ref, [])} end))
  end

  @doc """
  Returns all edges for a node with no declared needs, otherwise only its named edges.
  """
  def reachable_edges(meta, node) do
    edges = outgoing(meta)[node] || []

    case Map.get(meta.declared_needs, node, []) do
      [] -> edges
      _declared -> Enum.filter(edges, fn {_, need} -> need != "" end)
    end
  end

  @doc "The complement of `reachable_edges/2`."
  def unreachable_edges(meta, node) do
    (outgoing(meta)[node] || []) -- reachable_edges(meta, node)
  end
end
