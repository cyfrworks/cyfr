# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority do
  @moduledoc """
  The runtime authority of one execution in a chain, as data.

  An Authority is built once per root execution from the policy blob its
  graph's manifests build (`Sanctum.Authority.Manifest`), then travels the
  chain by value: every
  child transition returns a *new* Authority. What a node may do is decided
  entirely by the cursor position and the edge resources captured here —
  the request context supplies tenant binding and attribution, never
  in-chain authorization.

  ## Cursor

  `{:bound, node_ref}` — the execution is a node of the graph;
  its consumable resources are exactly the edge it was reached through.
  `:unbound` — the zero authority's (`zero/0`): no graph. Unbound is
  structural: `policy` and `resources` are `:none` and the identity
  fields nil, and an unbound authority's every invoke is refused
  (`Prima.Authority.Transition`), so it has no descendant.

  ## ZeroAuthority

  `zero/0` is the authority of code outside any graph: no resources, no
  control-plane access and no invocation, under the `zero_limits/0`
  constants. Their byte ceilings and rate limit are the
  shared `Prima.Limits` defaults; the other two fields (timeout and
  max_concurrent_tasks) are deliberately tighter than
  `Prima.Limits.defaults/0`, so they are never derived from it.

  ## Root budget

  `budget` names the root-keyed invoke budget (`Prima.Authority.Budget`):
  an id and a cap, created once per root and copied into every child
  Authority — including unbound ones — so concurrency is bounded per root
  tree, not per level, and the bound survives closure capture across spawn
  layers. The id names the root's reservation row, which is the authority
  on what is in flight. The struct itself is plain data, and the wire
  carries the id alone: a reader takes the cap from the row.

  ## Wire

  An Authority is plain data end to end — `to_wire/1` gives the JCS-ready
  map of its eight fields — so a runner can read the authority its
  assignment carries (`from_wire/1`) for its own egress checks. The copy
  grants nothing: CYFR decides from its own. The policy comes back as it
  was clamped when its root was built, and the budget as its id with a
  cap of 0, since the cap is the reservation row's.
  """

  alias Prima.Authority.Blob
  alias Prima.Authority.Budget
  alias Prima.Limits

  @type cursor :: {:bound, String.t()} | :unbound
  @type root_error ::
          {:invalid_root, :source_ref | :activation}
          | {:unknown_source_node, String.t()}
          | {:missing_ingress, String.t()}

  @type t :: %__MODULE__{
          source_ref: String.t() | nil,
          policy: Blob.t() | :none,
          activation: %{optional(String.t()) => String.t()},
          cursor: cursor(),
          resources: Blob.Edge.t() | :none,
          chain: [String.t()],
          depth: non_neg_integer(),
          budget: Budget.t(),
          ask: boolean()
        }

  @typedoc """
  What a root is built for: the node it stands on and the code identity
  of every node of its graph (`Prima.Authority.Blob` keys to release
  digests).
  """
  @type root_spec :: %{
          required(:source_ref) => String.t(),
          required(:activation) => %{optional(String.t()) => String.t()}
        }

  @typedoc "A soul's `tools_mode`: `:manual` asks before each tool call."
  @type tools_mode :: :automatic | :manual

  defstruct [
    :source_ref,
    :policy,
    :activation,
    :cursor,
    :resources,
    :chain,
    :depth,
    :budget,
    ask: false
  ]

  # Chain depth bound. Must sit strictly below the per-tenant execution
  # slot count (`Prima.Slots`, default 16): a parent holds its slot while
  # blocking on a child, so a deeper chain than there are slots would
  # self-deadlock a tenant. Asserted against live config in the runtime's suite.
  @depth_cap 8

  # ZeroAuthority limits (see moduledoc): the timeout and the task bound
  # stay tighter than the defaults.
  @zero_limits %Limits{
    timeout: "30s",
    max_memory_bytes: Limits.default_max_memory_bytes(),
    max_request_size: Limits.default_max_request_size(),
    max_response_size: Limits.default_max_response_size(),
    rate_limit: Limits.default_rate_limit(),
    max_concurrent_tasks: 1
  }

  # ============================================================================
  # Construction
  # ============================================================================

  @doc """
  The authority of code outside any graph.
  """
  @spec zero() :: t()
  def zero do
    %__MODULE__{
      source_ref: nil,
      policy: :none,
      activation: %{},
      cursor: :unbound,
      resources: :none,
      chain: [],
      depth: 0,
      budget: Budget.new(@zero_limits.max_concurrent_tasks)
    }
  end

  @doc """
  A turn's whole authority: the soul's tool list and nothing else.

  Bound to `agent_ref`, it reaches the catalog actions `tools` names,
  `"native_search"` among them only when named, and the outside tools
  `tool_servers` match, as given. It reads no source or policy node
  (`policy: :none`). Its
  budget is an unreserved one of `Prima.Limits`' default
  `max_concurrent_tasks`. A turn is no execution, so this authority is
  never asked its limits (`limits/1`) nor carried on the wire. `ask` is
  true when the soul's `tools_mode` is `:manual`: each tool call it makes
  then asks its person first.
  """
  @spec turn(String.t(), [String.t()], [Blob.Edge.tool_server()], tools_mode()) :: t()
  def turn(agent_ref, tools, tool_servers, tools_mode)
      when is_binary(agent_ref) and agent_ref != "" and is_list(tools) and
             is_list(tool_servers) and tools_mode in [:automatic, :manual] do
    %__MODULE__{
      source_ref: nil,
      policy: :none,
      activation: %{},
      cursor: {:bound, agent_ref},
      resources: %Blob.Edge{tools: tools, tool_servers: tool_servers},
      chain: [agent_ref],
      depth: 0,
      budget: Budget.new(Limits.defaults().max_concurrent_tasks),
      ask: tools_mode == :manual
    }
  end

  @doc """
  The ZeroAuthority limit constants.
  """
  @spec zero_limits() :: Limits.t()
  def zero_limits, do: @zero_limits

  @doc """
  Build the root Authority for `spec`, a `t:root_spec/0`, from the graph
  its manifests build (`Sanctum.Authority.Manifest`).

  The blob is ceiling-clamped here — an Authority is clamped by
  construction, never at use time. Fails closed when the blob has no node
  for the spec's source ref or that node lacks an `"@ingress"` edge
  (authority always comes from an edge, even for direct invocation).

  Options:

    * `:ceiling` (required) — the ceiling map the blob is clamped to (the
      shape `Prima.Limits.Ceiling.lowered/1` returns); the instance's platform
      ceiling in production.
    * `:budget_id` — the id of an existing reservation the root budget
      charges; a fresh id when absent.
  """
  @spec root(root_spec(), Blob.t(), keyword()) :: {:ok, t()} | {:error, root_error()}
  def root(spec, %Blob{} = blob, opts) when is_map(spec) and is_list(opts) do
    ceiling = Keyword.fetch!(opts, :ceiling)

    with :ok <- validate_spec(spec),
         clamped = Blob.clamp(blob, ceiling),
         {:ok, source_node} <- fetch_source_node(clamped, spec.source_ref),
         {:ok, ingress} <- fetch_ingress(clamped, spec.source_ref) do
      {:ok,
       %__MODULE__{
         source_ref: spec.source_ref,
         policy: clamped,
         activation: spec.activation,
         cursor: {:bound, spec.source_ref},
         resources: ingress,
         chain: [spec.source_ref],
         depth: 0,
         budget:
           Budget.new(source_node.limits.max_concurrent_tasks, Keyword.get(opts, :budget_id))
       }}
    end
  end

  # ============================================================================
  # Child construction (used by Prima.Authority.Transition)
  # ============================================================================

  @doc """
  The Authority a child receives through an edge: bound at the target,
  carrying exactly that edge's resources.
  """
  @spec bound_child(t(), String.t(), Blob.Edge.t()) :: t()
  def bound_child(%__MODULE__{cursor: {:bound, _}} = auth, dep_ref, %Blob.Edge{} = edge) do
    %{
      auth
      | cursor: {:bound, dep_ref},
        resources: edge,
        chain: auth.chain ++ [dep_ref],
        depth: auth.depth + 1
    }
  end

  @doc """
  Self-invocation at the same activation identity preserves the cursor
  and resources; only chain and depth advance.
  """
  @spec self_child(t(), String.t()) :: t()
  def self_child(%__MODULE__{cursor: {:bound, _}} = auth, reference) do
    %{auth | chain: auth.chain ++ [reference], depth: auth.depth + 1}
  end

  # ============================================================================
  # Inspection
  # ============================================================================

  @doc """
  The chain depth cap.
  """
  @spec depth_cap() :: pos_integer()
  def depth_cap, do: @depth_cap

  @spec bound?(t()) :: boolean()
  def bound?(%__MODULE__{cursor: {:bound, _}}), do: true
  def bound?(%__MODULE__{cursor: :unbound}), do: false

  @spec current_node(t()) :: {:ok, String.t()} | :unbound
  def current_node(%__MODULE__{cursor: {:bound, node}}), do: {:ok, node}
  def current_node(%__MODULE__{cursor: :unbound}), do: :unbound

  @doc """
  The limits governing this execution: the current node's clamped limits
  when bound, the ZeroAuthority constants when unbound. A bound Authority
  whose cursor names no node of its policy is a turn's (`turn/4`), which
  is no execution and is never asked; no other constructor builds one and
  `from_wire/1` refuses one, so there is deliberately no clause for it.
  """
  @spec limits(t()) :: Limits.t()
  def limits(%__MODULE__{cursor: {:bound, node}, policy: %Blob{} = blob}) do
    {:ok, limits} = Blob.node_limits(blob, node)
    limits
  end

  def limits(%__MODULE__{cursor: :unbound}), do: @zero_limits

  @doc """
  The limits of one node of the graph, by ref, whether or not
  the cursor stands on it. A caller that must size a request before
  stepping onto the node that will receive it needs this; `limits/1`
  answers only for where the cursor is.
  """
  @spec node_limits(t(), String.t()) :: {:ok, Limits.t()} | {:error, :unknown_node}
  def node_limits(%__MODULE__{policy: %Blob{} = blob}, node_ref) when is_binary(node_ref),
    do: Blob.node_limits(blob, node_ref)

  def node_limits(%__MODULE__{}, _node_ref), do: {:error, :unknown_node}

  @doc """
  Whether a run holds a readable credential: `disclosed`, its attempt's
  word that a credential reached it — an entry disclosed to it, an OAuth
  one naming only scopes included, or a token dispensed to it. The
  attempt keeps that word, and once true it stays true for the run's
  life. Such a run's guest runs no reagent, itself included, and calls
  no tool: every child it asks for, a call of itself and an edge-less
  one included, and every tool call it makes are refused
  `credential_holder`. An attached credential the reagent never reads is
  no disclosure. Calls CYFR itself starts with that authority, such as
  an assistant's model step, are not the run's own and are not decided
  here.
  """
  @spec credential_holder?(boolean()) :: boolean()
  def credential_holder?(disclosed) when is_boolean(disclosed), do: disclosed

  # ============================================================================
  # Wire
  # ============================================================================

  @doc """
  The Authority as a JCS-ready map: string keys, JSON values, nothing
  process-bound. The budget travels as its id alone.
  """
  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{} = auth) do
    %{
      "source_ref" => auth.source_ref,
      "policy" => if(match?(%Blob{}, auth.policy), do: Blob.to_map(auth.policy), else: nil),
      "activation" => auth.activation,
      "cursor" =>
        case auth.cursor do
          {:bound, ref} -> %{"bound" => ref}
          :unbound -> "unbound"
        end,
      "resources" =>
        if(match?(%Blob.Edge{}, auth.resources), do: Blob.edge_to_map(auth.resources), else: nil),
      "chain" => auth.chain,
      "depth" => auth.depth,
      "budget" => %{"id" => auth.budget.id}
    }
  end

  @doc """
  An Authority back from `to_wire/1`'s map, or from the map an assignment
  carries, which omits every member whose value is nil: an absent member
  reads as nil.

  Fail-closed: a member other than the eight, a malformed cursor, policy,
  edge or budget, a source ref that is not a non-empty string, a
  chain or activation of the wrong shape, a depth beyond the depth cap and
  a bound cursor naming no node of the policy are each an error, never a
  looser Authority. The budget carries its id
  alone and comes back with a cap of 0, so no spawn can be charged
  through a decoded copy.
  """
  @spec from_wire(term()) :: {:ok, t()} | {:error, term()}
  def from_wire(%{} = wire) when not is_struct(wire) do
    with :ok <- wire_keys(wire),
         :ok <- wire_identity(wire),
         {:ok, policy} <- wire_policy(wire["policy"]),
         {:ok, cursor} <- wire_cursor(wire["cursor"]),
         {:ok, resources} <- wire_resources(wire["resources"]),
         {:ok, budget} <- wire_budget(wire["budget"]),
         :ok <- wire_bound_node(cursor, policy),
         :ok <- wire_chain(wire["chain"]),
         :ok <- wire_activation(wire["activation"]),
         :ok <- wire_depth(wire["depth"]) do
      {:ok,
       %__MODULE__{
         source_ref: wire["source_ref"],
         policy: policy,
         activation: wire["activation"],
         cursor: cursor,
         resources: resources,
         chain: wire["chain"],
         depth: wire["depth"],
         budget: budget
       }}
    end
  end

  def from_wire(other), do: {:error, {:invalid_wire, other}}
  # ============================================================================
  # Private
  # ============================================================================

  defp validate_spec(spec) do
    cond do
      not (is_binary(spec[:source_ref]) and spec[:source_ref] != "") ->
        {:error, {:invalid_root, :source_ref}}

      not valid_activation?(spec[:activation]) ->
        {:error, {:invalid_root, :activation}}

      true ->
        :ok
    end
  end

  defp valid_activation?(%{} = activation) when not is_struct(activation) do
    Enum.all?(activation, fn {k, v} -> is_binary(k) and is_binary(v) end)
  end

  defp valid_activation?(_), do: false

  defp fetch_source_node(blob, source_ref) do
    case Blob.node(blob, source_ref) do
      {:ok, node} -> {:ok, node}
      {:error, :unknown_node} -> {:error, {:unknown_source_node, source_ref}}
    end
  end

  defp fetch_ingress(blob, source_ref) do
    case Blob.ingress(blob, source_ref) do
      {:ok, edge} -> {:ok, edge}
      {:error, :missing_ingress} -> {:error, {:missing_ingress, source_ref}}
    end
  end

  @wire_keys ~w(source_ref policy activation cursor resources chain depth budget)

  defp wire_keys(wire) do
    case Map.keys(wire) -- @wire_keys do
      [] -> :ok
      unknown -> {:error, {:invalid_wire_keys, Enum.sort(unknown)}}
    end
  end

  defp wire_identity(wire) do
    if optional_id?(wire["source_ref"]),
      do: :ok,
      else: {:error, {:invalid_wire_value, "source_ref"}}
  end

  defp optional_id?(nil), do: true
  defp optional_id?(value), do: is_binary(value) and value != ""

  defp wire_policy(nil), do: {:ok, :none}

  defp wire_policy(%{} = map) do
    case Blob.parse(map) do
      {:ok, blob} -> {:ok, blob}
      {:error, reason} -> {:error, {:invalid_wire_policy, reason}}
    end
  end

  defp wire_policy(other), do: {:error, {:invalid_wire_policy, other}}

  defp wire_cursor("unbound"), do: {:ok, :unbound}
  defp wire_cursor(%{"bound" => ref}) when is_binary(ref) and ref != "", do: {:ok, {:bound, ref}}
  defp wire_cursor(other), do: {:error, {:invalid_wire_cursor, other}}

  # A bound cursor stands on a node of the policy: `limits/1` answers from
  # the blob and has no clause for a bound Authority that carries none, so
  # the pairing is refused here rather than raising at the first read of
  # what the wire handed back. Only a turn's authority (`turn/4`) is bound
  # with no policy, and a turn is no execution, so no assignment carries
  # one; the other constructors build neither shape — a root fetches its
  # source node from the blob, and the zero authority is unbound with no
  # policy — so nothing is lost by refusing them.
  defp wire_bound_node(:unbound, _policy), do: :ok

  defp wire_bound_node({:bound, ref}, %Blob{} = blob) do
    case Blob.node_limits(blob, ref) do
      {:ok, _limits} -> :ok
      {:error, :unknown_node} -> {:error, {:invalid_wire_cursor, {:unknown_node, ref}}}
    end
  end

  defp wire_bound_node({:bound, ref}, :none),
    do: {:error, {:invalid_wire_cursor, {:bound_without_policy, ref}}}

  defp wire_resources(nil), do: {:ok, :none}

  defp wire_resources(%{} = map) do
    case Blob.parse_edge(map) do
      {:ok, edge} -> {:ok, edge}
      {:error, reason} -> {:error, {:invalid_wire_resources, reason}}
    end
  end

  defp wire_resources(other), do: {:error, {:invalid_wire_resources, other}}

  defp wire_budget(%{"id" => id} = map) when is_binary(id) and id != "" and map_size(map) == 1,
    do: {:ok, %Budget{id: id, cap: 0}}

  defp wire_budget(other), do: {:error, {:invalid_wire_budget, other}}

  defp wire_chain(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: :ok,
      else: {:error, {:invalid_wire_chain, list}}
  end

  defp wire_chain(other), do: {:error, {:invalid_wire_chain, other}}

  defp wire_activation(activation) do
    if valid_activation?(activation),
      do: :ok,
      else: {:error, {:invalid_wire_activation, activation}}
  end

  # Bounded by the same cap `Prima.Authority.Transition` checks before every
  # invoke, so a wire map can neither hand back an authority past the cap
  # nor restart its count.
  defp wire_depth(depth) when is_integer(depth) and depth >= 0 and depth <= @depth_cap, do: :ok
  defp wire_depth(other), do: {:error, {:invalid_wire_depth, other}}
end
