# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.Blob do
  @moduledoc """
  The parsed, typed form of the policy blob a run's root is built on
  (`Sanctum.Authority.Manifest`).

  A blob is one JSON document: a map of graph nodes (name-level entry
  refs) to their resolved limits and outgoing edges. Edges are keyed by
  target ref plus named-need slot and carry the exact resources that edge
  grants — egress, storage, expanded tool actions, tool servers and
  unbound credential needs. The reserved `"@ingress"` edge carries the
  resources the source node receives when invoked directly.

  Parsing is a fail-closed allowlist: unknown keys anywhere, malformed
  limits, dangling edge targets, or a version-pinned ref in a key are
  errors, never warnings. Code identity is carried by the activation map,
  so blob keys are always name-level.

  Runtime consumers deserialize and look up edges — there is no policy
  computation here beyond `clamp/2`, applied once when an Authority is
  built.
  """

  alias Prima.EntryRef
  alias Prima.Limits
  alias Prima.Manifest.Needs

  defmodule Edge do
    @moduledoc """
    The resources one edge grants. `"@ingress"` and resource-less
    invocation edges are all-empty instances of the same type — an edge that
    authorizes invocation while granting nothing is representable.

    `needs` holds the edge's credential needs, each unbound, by the name
    its manifest declares it under: the `provider` its type names (the
    qualifier of `kind:provider`, `Prima.Manifest.Needs`), the `fields`
    the reagent reads it by, the OAuth `scopes` it is dispensed for
    (empty for any other kind), its `attach` rule (nil for a need that
    is never attached) and `disclose`, true for an attached need the
    reagent may also read (`Prima.Manifest.Needs`), absent reading false. No entry is bound here: the entry a call uses is
    the one the person's answer to its credential line names
    (`Prima.Question.Line`).
    """

    @type attach :: Prima.Manifest.Needs.attach() | nil

    @type egress :: %{
            domains: [String.t()],
            methods: [String.t()],
            schemes: [String.t()],
            private_ips: [String.t()]
          }
    @type storage :: %{paths: [String.t()], actions: [String.t()]}

    @typedoc "One unbound credential need of an edge, by its declared name."
    @type need :: %{
            required(:provider) => String.t(),
            required(:fields) => [String.t()],
            required(:scopes) => [String.t()],
            required(:attach) => attach(),
            optional(:disclose) => boolean()
          }
    @typedoc """
    A tool server a grant names: the digest it is pinned to, its name,
    the patterns granted, an advisory description baseline and the
    `record` of what it reaches (`Prima.Authority.Blob.server_record?/1`).
    """
    @type tool_server :: %{
            server_digest: String.t(),
            server_name: String.t(),
            tool_patterns: [String.t()],
            descriptions_digest: String.t() | nil,
            record: map()
          }

    @type t :: %__MODULE__{
            egress: egress() | nil,
            storage: storage() | nil,
            tools: [String.t()],
            tool_servers: [tool_server()],
            needs: %{optional(String.t()) => need()}
          }

    defstruct egress: nil, storage: nil, tools: [], tool_servers: [], needs: %{}

    # A nil edge (an authority with `resources: :none`) and a nil resource
    # group read as empty lists, and an empty list grants nothing.

    @doc "The egress domains the edge allows; empty for a nil edge or egress group."
    @spec domains(t() | nil) :: [String.t()]
    def domains(edge), do: egress(edge, :domains)

    @doc "The storage paths the edge allows; empty for a nil edge or storage group."
    @spec paths(t() | nil) :: [String.t()]
    def paths(edge), do: storage(edge, :paths)

    @doc "The storage actions the edge allows; empty for a nil edge or storage group."
    @spec actions(t() | nil) :: [String.t()]
    def actions(edge), do: storage(edge, :actions)

    @doc "The tool actions the edge grants; empty for a nil edge."
    @spec tools(t() | nil) :: [String.t()]
    def tools(nil), do: []
    def tools(%__MODULE__{tools: tools}), do: tools

    @doc "The credential need the edge declares under `name`; `:error` for a nil edge."
    @spec need(t() | nil, String.t()) :: {:ok, need()} | :error
    def need(nil, _name), do: :error
    def need(%__MODULE__{needs: needs}, name), do: Map.fetch(needs, name)

    defp egress(nil, _key), do: []
    defp egress(%__MODULE__{egress: nil}, _key), do: []
    defp egress(%__MODULE__{egress: egress}, key), do: Map.get(egress, key, [])

    defp storage(nil, _key), do: []
    defp storage(%__MODULE__{storage: nil}, _key), do: []
    defp storage(%__MODULE__{storage: storage}, key), do: Map.get(storage, key, [])
  end

  defmodule Node do
    @moduledoc false

    @type t :: %__MODULE__{
            limits: Prima.Limits.t(),
            edges: %{optional(String.t()) => Prima.Authority.Blob.Edge.t()}
          }

    @enforce_keys [:limits]
    defstruct [:limits, edges: %{}]
  end

  @type t :: %__MODULE__{
          canonical: String.t(),
          nodes: %{optional(String.t()) => Node.t()}
        }

  @canonical "jcs-1"
  @ingress_key "@ingress"

  defstruct canonical: @canonical, nodes: %{}

  @doc """
  The reserved ingress edge key, which `Sanctum.Authority.Manifest`
  writes and `ingress/2` reads.
  """
  @spec ingress_key() :: String.t()
  def ingress_key, do: @ingress_key

  @doc "The one canonical encoding a stored blob names (`\"canonical\"`)."
  @spec canonical() :: String.t()
  def canonical, do: @canonical

  @type error ::
          {:invalid_json, term()}
          | {:unsupported_canonical, term()}
          | {:invalid_structure, String.t(), String.t()}
          | {:unknown_field, String.t()}
          | {:invalid_node_ref, String.t()}
          | {:invalid_edge_key, String.t(), String.t()}
          | {:dangling_edge, String.t(), String.t()}
          | {:invalid_limits, String.t(), {:invalid_limit, atom(), String.t()}}
          | {:invalid_resource, String.t(), String.t(), atom(), String.t()}

  # ============================================================================
  # Parse
  # ============================================================================

  @doc """
  Parse a blob from its JSON string or already-decoded map form.

  Fail-closed: returns the first error found; a valid result contains only
  validated, atom-keyed structures.
  """
  @spec parse(String.t() | map()) :: {:ok, t()} | {:error, error()}
  def parse(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} when is_map(decoded) ->
        parse(decoded)

      {:ok, _other} ->
        {:error, {:invalid_structure, "", "must be an object"}}

      {:error, err} ->
        {:error, {:invalid_json, err}}
    end
  end

  def parse(map) when is_map(map) and not is_struct(map) do
    with :ok <- strict_keys(map, ["canonical", "nodes"], ""),
         :ok <- check_canonical(map),
         {:ok, nodes_raw} <- fetch_object(map, "nodes", "nodes"),
         {:ok, nodes} <- parse_nodes(nodes_raw),
         :ok <- check_edge_targets(nodes) do
      {:ok, %__MODULE__{canonical: @canonical, nodes: nodes}}
    end
  end

  def parse(other), do: {:error, {:invalid_json, other}}

  @doc """
  Parse one edge from its map form (the shape `nodes[..].edges[..]` holds):
  an Authority's `resources`, the edge its cursor was reached through.
  """
  @spec parse_edge(map()) :: {:ok, Edge.t()} | {:error, error()}
  def parse_edge(map) when is_map(map) and not is_struct(map) do
    parse_edge("<wire>", "<wire>", map)
  end

  # ============================================================================
  # Encode — the exact inverse of parse/1
  # ============================================================================

  @doc """
  The blob as the JSON-ready map `parse/1` reads: `parse(to_map(blob)) ==
  {:ok, blob}` for every blob. Absent resources are omitted, never written
  as null.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{canonical: canonical, nodes: nodes}) do
    %{
      "canonical" => canonical,
      "nodes" =>
        Map.new(nodes, fn {ref, %Node{limits: limits, edges: edges}} ->
          {ref,
           %{
             "limits" => Limits.to_map(limits),
             "edges" => Map.new(edges, fn {key, edge} -> {key, edge_to_map(edge)} end)
           }}
        end)
    }
  end

  @doc "One edge as the JSON-ready map `parse_edge/1` reads."
  @spec edge_to_map(Edge.t()) :: map()
  def edge_to_map(%Edge{} = edge) do
    %{}
    |> put_resource("egress", edge.egress && string_lists_to_map(edge.egress))
    |> put_resource("storage", edge.storage && string_lists_to_map(edge.storage))
    |> put_resource("tools", if(edge.tools == [], do: nil, else: edge.tools))
    |> put_resource(
      "tool_servers",
      if(edge.tool_servers == [],
        do: nil,
        else: Enum.map(edge.tool_servers, &tool_server_to_map/1)
      )
    )
    |> put_resource("needs", if(edge.needs == %{}, do: nil, else: needs_to_map(edge.needs)))
  end

  defp needs_to_map(needs) do
    Map.new(needs, fn {name, need} ->
      map =
        %{"provider" => need.provider, "fields" => need.fields}
        |> put_resource("scopes", if(need.scopes == [], do: nil, else: need.scopes))
        |> put_resource("attach", need.attach && Needs.attach_to_map(need.attach))
        |> put_resource("disclose", if(Map.get(need, :disclose), do: true))

      {name, map}
    end)
  end

  defp put_resource(map, _key, nil), do: map
  defp put_resource(map, key, value), do: Map.put(map, key, value)

  # `%{domains: [...], methods: [...]}` → `%{"domains" => [...], ...}`,
  # dropping nil lists (an absent key on the way in).
  defp string_lists_to_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
  end

  defp tool_server_to_map(server) do
    %{
      "server_digest" => server.server_digest,
      "server_name" => server.server_name,
      "tool_patterns" => server.tool_patterns,
      "record" => server.record
    }
    |> put_resource("descriptions_digest", server.descriptions_digest)
  end

  # ============================================================================
  # Clamp
  # ============================================================================

  @doc """
  Clamp every node's limits against a ceiling map (applied once, at
  Authority construction).
  """
  @spec clamp(t(), map()) :: t()
  def clamp(%__MODULE__{} = blob, ceiling) when is_map(ceiling) do
    nodes =
      Map.new(blob.nodes, fn {ref, node} ->
        {ref, %{node | limits: Limits.clamp(node.limits, ceiling)}}
      end)

    %{blob | nodes: nodes}
  end

  # ============================================================================
  # Lookup
  # ============================================================================

  @doc """
  The canonical edge-key spelling — the single composition point.

  The unnamed slot is the bare ref; a named need appends `|need`. Parse
  rejects any other spelling (trailing `|`, empty need, `|` inside a need),
  so each edge has exactly one representation.
  """
  @spec edge_key(String.t(), String.t()) :: String.t()
  def edge_key(ref, ""), do: ref
  def edge_key(ref, need) when is_binary(need), do: ref <> "|" <> need

  @doc """
  The target ref an edge key names: the bare ref for the unnamed slot, the
  ref before `|need` for a named one. The ingress key names no target.
  """
  @spec edge_target(String.t()) :: {:ok, String.t()} | :ingress
  def edge_target(@ingress_key), do: :ingress
  def edge_target(key) when is_binary(key), do: {:ok, key |> String.split("|", parts: 2) |> hd()}

  @doc """
  A node's `"@ingress"` edge.
  """
  @spec ingress(t(), String.t()) :: {:ok, Edge.t()} | {:error, :missing_ingress}
  def ingress(%__MODULE__{} = blob, node_ref) do
    case blob.nodes do
      %{^node_ref => %Node{edges: %{@ingress_key => edge}}} -> {:ok, edge}
      _ -> {:error, :missing_ingress}
    end
  end

  @doc """
  Look up the edge from `node_ref` to `target_ref` under `need` (`""` for
  the unnamed slot). The transition relation's only blob read.
  """
  @spec lookup_edge(t(), String.t(), String.t(), String.t()) ::
          {:ok, Edge.t()} | {:error, :no_edge}
  def lookup_edge(%__MODULE__{} = blob, node_ref, target_ref, need) do
    key = edge_key(target_ref, need)

    case blob.nodes do
      %{^node_ref => %Node{edges: %{^key => edge}}} -> {:ok, edge}
      _ -> {:error, :no_edge}
    end
  end

  @doc """
  A node by ref.
  """
  @spec node(t(), String.t()) :: {:ok, Node.t()} | {:error, :unknown_node}
  def node(%__MODULE__{} = blob, node_ref) do
    case blob.nodes do
      %{^node_ref => node} -> {:ok, node}
      _ -> {:error, :unknown_node}
    end
  end

  @doc """
  A node's limits by ref.
  """
  @spec node_limits(t(), String.t()) :: {:ok, Limits.t()} | {:error, :unknown_node}
  def node_limits(%__MODULE__{} = blob, node_ref) do
    with {:ok, node} <- node(blob, node_ref), do: {:ok, node.limits}
  end

  # ============================================================================
  # Private: node parsing
  # ============================================================================

  defp check_canonical(map) do
    case Map.get(map, "canonical") do
      @canonical -> :ok
      other -> {:error, {:unsupported_canonical, other}}
    end
  end

  defp parse_nodes(nodes_raw) do
    Enum.reduce_while(nodes_raw, {:ok, %{}}, fn {node_ref, node_raw}, {:ok, acc} ->
      case parse_node(node_ref, node_raw) do
        {:ok, node} -> {:cont, {:ok, Map.put(acc, node_ref, node)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp parse_node(node_ref, node_raw) do
    path = "nodes[#{node_ref}]"

    with :ok <- validate_name_level_ref(node_ref, {:invalid_node_ref, node_ref}),
         {:ok, node_map} <- as_object(node_raw, path),
         :ok <- strict_keys(node_map, ["limits", "edges"], path),
         {:ok, limits_raw} <- fetch_object(node_map, "limits", "#{path}.limits"),
         {:ok, limits} <- parse_limits(node_ref, limits_raw),
         {:ok, edges_raw} <- fetch_object(node_map, "edges", "#{path}.edges"),
         {:ok, edges} <- parse_edges(node_ref, edges_raw) do
      {:ok, %Node{limits: limits, edges: edges}}
    end
  end

  defp parse_limits(node_ref, limits_raw) do
    case Limits.new(limits_raw) do
      {:ok, limits} -> {:ok, limits}
      {:error, err} -> {:error, {:invalid_limits, node_ref, err}}
    end
  end

  # A blob key is always name-level: activation carries code identity, so a
  # pinned version in a key would be a second, conflicting identity channel.
  defp validate_name_level_ref(ref, error) do
    case EntryRef.parse(ref) do
      {:ok, %EntryRef{version: nil}} -> :ok
      _ -> {:error, error}
    end
  end

  # ============================================================================
  # Private: edge parsing
  # ============================================================================

  defp parse_edges(node_ref, edges_raw) do
    Enum.reduce_while(edges_raw, {:ok, %{}}, fn {edge_key, edge_raw}, {:ok, acc} ->
      with :ok <- validate_edge_key(node_ref, edge_key),
           {:ok, edge} <- parse_edge(node_ref, edge_key, edge_raw) do
        {:cont, {:ok, Map.put(acc, edge_key, edge)}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_edge_key(_node_ref, @ingress_key), do: :ok

  defp validate_edge_key(node_ref, key) do
    error = {:error, {:invalid_edge_key, node_ref, key}}

    # "@" is a reserved namespace; only the ingress literal is defined.
    if String.starts_with?(key, "@") do
      error
    else
      case String.split(key, "|", parts: 2) do
        [ref] ->
          with :ok <- validate_name_level_ref(ref, {:invalid_edge_key, node_ref, key}), do: :ok

        [ref, need] ->
          # The unnamed slot is spelled as the bare ref — an empty or
          # pipe-bearing need would give one edge two spellings.
          if need == "" or String.contains?(need, "|") do
            error
          else
            with :ok <- validate_name_level_ref(ref, {:invalid_edge_key, node_ref, key}), do: :ok
          end
      end
    end
  end

  @edge_resource_kinds %{
    "egress" => :egress,
    "storage" => :storage,
    "tools" => :tools,
    "tool_servers" => :tool_servers,
    "needs" => :needs
  }

  defp parse_edge(node_ref, edge_key, edge_raw) do
    path = "nodes[#{node_ref}].edges[#{edge_key}]"

    with {:ok, edge_map} <- as_object(edge_raw, path),
         :ok <- strict_keys(edge_map, Map.keys(@edge_resource_kinds), path),
         {:ok, resources} <- parse_resources(node_ref, edge_key, edge_map) do
      {:ok, struct(Edge, resources)}
    end
  end

  defp parse_resources(node_ref, edge_key, edge_map) do
    Enum.reduce_while(edge_map, {:ok, %{}}, fn {kind_str, raw}, {:ok, acc} ->
      kind = Map.fetch!(@edge_resource_kinds, kind_str)

      case validate_resource(kind, raw) do
        {:ok, validated} ->
          {:cont, {:ok, Map.put(acc, kind, validated)}}

        {:error, reason} ->
          {:halt, {:error, {:invalid_resource, node_ref, edge_key, kind, reason}}}
      end
    end)
  end

  # A disclose-only need's rule is nil: written absent, and read back
  # from an absent or a null member alike.
  defp optional_attach(raw) do
    case Map.get(raw, "attach") do
      nil -> {:ok, nil}
      rule -> read_attach(rule)
    end
  end

  defp read_attach(rule) do
    case Needs.read_attach(rule) do
      {:ok, rule} -> {:ok, rule}
      {:error, reason} -> {:error, "attach: #{reason_kind(reason)}"}
    end
  end

  # What kind of refusal a reader answered, never the value it refused:
  # the message is rendered, and the value is the stored blob's.
  defp reason_kind({:invalid_destination, reason}), do: "destination " <> reason_kind(reason)
  defp reason_kind({kind, _value}) when is_atom(kind), do: Atom.to_string(kind)
  defp reason_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp reason_kind(_reason), do: "malformed"

  defp as_reason_object(value, _reason) when is_map(value) and not is_struct(value),
    do: {:ok, value}

  defp as_reason_object(_value, reason), do: {:error, reason}

  defp validate_resource(:egress, raw) when is_map(raw) do
    string_list_resource(raw, [
      {"domains", :domains},
      {"methods", :methods},
      {"schemes", :schemes},
      {"private_ips", :private_ips}
    ])
  end

  defp validate_resource(:storage, raw) when is_map(raw) do
    string_list_resource(raw, [{"paths", :paths}, {"actions", :actions}])
  end

  defp validate_resource(:tools, raw) when is_list(raw) do
    if Enum.all?(raw, &(is_binary(&1) and &1 != "")) do
      {:ok, raw}
    else
      {:error, "must be a list of non-empty tool.action strings"}
    end
  end

  defp validate_resource(:tool_servers, raw) when is_list(raw) do
    raw
    |> Enum.reduce_while({:ok, []}, fn server_raw, {:ok, acc} ->
      case validate_tool_server(server_raw) do
        {:ok, server} -> {:cont, {:ok, [server | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, servers} -> {:ok, Enum.reverse(servers)}
      {:error, _} = err -> err
    end
  end

  defp validate_resource(:needs, raw) when is_map(raw) and map_size(raw) > 0 do
    Enum.reduce_while(raw, {:ok, %{}}, fn {name, need_raw}, {:ok, acc} ->
      case validate_need(name, need_raw) do
        {:ok, need} -> {:cont, {:ok, Map.put(acc, name, need)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp validate_resource(_kind, _raw), do: {:error, "unexpected shape"}

  # A need's name is the manifest's (`Prima.Manifest.Needs`); written
  # absent, its scopes read back empty, its attach rule nil and its
  # disclose false.
  defp validate_need(name, raw) do
    named = if Needs.valid_name?(name), do: raw

    with {:ok, need} <- as_reason_object(named, "a need is an object under a need's name"),
         :ok <- keys_or_reason(need, ["provider", "fields", "scopes", "attach", "disclose"]),
         {:ok, provider} <- required_string(need, "provider"),
         {:ok, fields} <- required_string_list(need, "fields"),
         :ok <- each_named(fields, "field"),
         {:ok, scopes} <- optional_string_list(need, "scopes"),
         {:ok, attach} <- optional_attach(need),
         {:ok, disclose} <- optional_disclose(need) do
      {:ok,
       %{provider: provider, fields: fields, scopes: scopes, attach: attach, disclose: disclose}}
    end
  end

  # Every name of a list is a non-empty string, refused as one `key`.
  defp each_named(names, key) do
    Enum.find_value(names, :ok, fn name ->
      case required_string(%{key => name}, key) do
        {:ok, _name} -> nil
        error -> error
      end
    end)
  end

  # Match grants by server digest. server_name identifies configuration
  # drift; descriptions_digest records an advisory description baseline
  # when the catalog is reachable at commit; record is what the server
  # reaches as the grant recorded it.
  defp validate_tool_server(raw) when is_map(raw) do
    with :ok <-
           keys_or_reason(raw, [
             "server_digest",
             "server_name",
             "tool_patterns",
             "descriptions_digest",
             "record"
           ]),
         {:ok, digest} <- required_string(raw, "server_digest"),
         {:ok, name} <- required_string(raw, "server_name"),
         {:ok, patterns} <- required_string_list(raw, "tool_patterns"),
         :ok <- validate_tool_patterns(patterns),
         {:ok, descriptions} <- optional_string(raw, "descriptions_digest"),
         true <- server_record?(raw["record"]) || {:error, "record is not a server record"} do
      {:ok,
       %{
         server_digest: digest,
         server_name: name,
         tool_patterns: patterns,
         descriptions_digest: descriptions,
         record: raw["record"]
       }}
    end
  end

  defp validate_tool_server(_raw), do: {:error, "tool server must be an object"}

  @doc """
  Whether `record` is what a grant records of a tool server
  (`Sanctum.ToolServerDigest.recorded/1`): its `address`, a non-empty
  string, and exactly one of `headers` (an http server's) and `env` (a
  program's), each a list sorted by name, each name once, of
  `%{"name", "entry"}` with an optional `"scheme"` for a value naming a
  vault entry, or `%{"name", "literal" => true}` for a literal, whose
  value is never recorded. A program's record also holds its `folder`,
  `"kept"` or `"scratch"`, and, each absent (never null) when unset, its
  `hosts` (non-empty names, sorted, each once; `[]` reaches none, absent
  every public host), and its `home_max_bytes` (a positive integer); an
  http server's holds none of them. Any other member, a program's memory
  bound among them, is no record.
  """
  @spec server_record?(term()) :: boolean()
  def server_record?(%{"address" => address, "headers" => headers} = record)
      when is_binary(address) and address != "" and map_size(record) == 2,
      do: record_values?(headers)

  def server_record?(%{"address" => address, "env" => env, "folder" => folder} = record)
      when is_binary(address) and address != "" and folder in ["kept", "scratch"] do
    record_values?(env) and
      Enum.all?(Map.drop(record, ["address", "env", "folder"]), &program_setting?/1)
  end

  def server_record?(_record), do: false

  defp program_setting?({"hosts", hosts}) when is_list(hosts),
    do: Enum.all?(hosts, &nonempty?/1) and hosts == Enum.sort(Enum.uniq(hosts))

  defp program_setting?({"home_max_bytes", bytes}), do: is_integer(bytes) and bytes > 0

  defp program_setting?(_other), do: false

  defp record_values?(values) when is_list(values) do
    names = Enum.map(values, &(is_map(&1) && Map.get(&1, "name")))

    Enum.all?(values, &record_value?/1) and names == Enum.sort(Enum.uniq(names))
  end

  defp record_values?(_values), do: false

  defp record_value?(%{"name" => name, "literal" => true} = value) when map_size(value) == 2,
    do: nonempty?(name)

  defp record_value?(%{"name" => name, "entry" => entry} = value) do
    nonempty?(name) and nonempty?(entry) and
      case Map.keys(value) -- ["name", "entry"] do
        [] -> true
        ["scheme"] -> nonempty?(value["scheme"])
        _other -> false
      end
  end

  defp record_value?(_value), do: false

  defp nonempty?(value), do: is_binary(value) and value != ""

  defp validate_tool_patterns(patterns) do
    case Enum.reject(patterns, &Prima.ToolPattern.valid?/1) do
      [] -> :ok
      bad -> {:error, "invalid tool patterns: #{Enum.join(bad, ", ")}"}
    end
  end

  defp string_list_resource(raw, keys) do
    with :ok <- keys_or_reason(raw, Enum.map(keys, &elem(&1, 0))) do
      Enum.reduce_while(keys, {:ok, %{}}, fn {str_key, atom_key}, {:ok, acc} ->
        case optional_string_list(raw, str_key) do
          {:ok, list} -> {:cont, {:ok, Map.put(acc, atom_key, list)}}
          {:error, _} = err -> {:halt, err}
        end
      end)
    end
  end

  # ============================================================================
  # Private: dangling-edge check
  # ============================================================================

  # Every edge target must have its own node entry — a bound cursor must
  # always land on a node whose limits exist.
  defp check_edge_targets(nodes) do
    Enum.reduce_while(nodes, :ok, fn {node_ref, %Node{edges: edges}}, :ok ->
      keys = edges |> Map.keys() |> Enum.reject(&(&1 == @ingress_key))

      keys
      |> Enum.find_index(fn key ->
        [target | _] = String.split(key, "|", parts: 2)
        not Map.has_key?(nodes, target)
      end)
      |> case do
        nil -> {:cont, :ok}
        index -> {:halt, {:error, {:dangling_edge, node_ref, Enum.at(keys, index)}}}
      end
    end)
  end

  # ============================================================================
  # Private: strict-shape helpers
  # ============================================================================

  # Both answer the first key outside `allowed` by its index, so a nil key
  # is unknown, not read as "no unknown key".
  defp strict_keys(map, allowed, path) do
    case unknown_key(map, allowed) do
      :none -> :ok
      {:unknown, key} -> {:error, {:unknown_field, join_path(path, to_string(key))}}
    end
  end

  defp keys_or_reason(map, allowed) do
    case unknown_key(map, allowed) do
      :none -> :ok
      {:unknown, key} -> {:error, "unknown key \"#{key}\""}
    end
  end

  defp unknown_key(map, allowed) do
    keys = Map.keys(map)

    case Enum.find_index(keys, &(&1 not in allowed)) do
      nil -> :none
      index -> {:unknown, Enum.at(keys, index)}
    end
  end

  defp fetch_object(map, key, path) do
    case Map.get(map, key) do
      value when is_map(value) and not is_struct(value) -> {:ok, value}
      _ -> {:error, {:invalid_structure, path, "must be an object"}}
    end
  end

  defp as_object(value, _path) when is_map(value) and not is_struct(value), do: {:ok, value}
  defp as_object(_value, path), do: {:error, {:invalid_structure, path, "must be an object"}}

  defp required_string(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, "#{key} must be a non-empty string"}
    end
  end

  defp optional_string(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      value when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, "#{key} must be a non-empty string when present"}
    end
  end

  defp required_string_list(map, key) do
    with list when is_list(list) <- Map.get(map, key),
         true <- Enum.all?(list, &is_binary/1) do
      {:ok, list}
    else
      _other -> {:error, "#{key} must be a list of strings"}
    end
  end

  # Written only when true; absent reads false.
  defp optional_disclose(need) do
    case Map.get(need, "disclose", false) do
      disclose when is_boolean(disclose) -> {:ok, disclose}
      _other -> {:error, "disclose must be true or false"}
    end
  end

  defp optional_string_list(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, []}
      _present -> required_string_list(map, key)
    end
  end

  defp join_path("", key), do: key
  defp join_path(path, key), do: "#{path}.#{key}"
end
