# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.Caps do
  @moduledoc """
  The manifest `caps` block: what an entry *asks* to be allowed to do.

  Unlike the `setup.policy` block it succeeds, `caps` is never applied to
  anything by itself — it is hashed into the release and shape digests,
  rendered on the consent sheet, and becomes edge resources only when a
  consent revision commits (`effective = cap ∩ operator choices ∩
  ceiling`). Declaring more here widens what the operator is *asked* for,
  never what the entry *gets*.

  ## Shape

      "caps": {
        "egress":  { "domains": ["api.example"], "methods": ["GET"],
                     "schemes": ["https"], "private_ips": [] },
        "storage": { "paths": ["data/"], "actions": ["read", "write"] },
        "tools":   ["execution.run", "entry.*"],
        "limits":  { "timeout": "3m",
                     "rate_limit": { "requests": 100, "window": "1m" } }
      }

  Closed vocabulary at every level; everything optional. `tools` speaks
  the `Prima.ToolPattern` grammar and is expanded at consent time. Only
  an agent may name a tool of `agent_only_tools/0` — `feed.bind`,
  `feed.remove`, `layout.edit`, `schedule.create` or `schedule.update`:
  each binds or ends a feed under a profile's authority, sets runs firing
  on their own under one, or rearranges the person's screen. A manifest
  of any other type naming one is refused
  (`{:agent_only_tool, tool}`), and no pattern grants one at expansion,
  so an agent holds one only by naming it exactly. A
  credential need's `hosts` (`Prima.Manifest.Needs`) fall within
  `egress.domains`: a need speaks only where its reagent asks to reach.
  `limits` carries the `Prima.Limits` field names — suggestions under
  the platform ceiling, operator-adjustable at commit. `schemes` absent
  means `["https"]` at consent.

  ## Storage paths

  `caps.storage.paths` must name a guest scope, or no runtime would
  honour the grant. Which roots a guest may name is the storage
  boundary's fact (`Arca.Storage.valid_guest_path?/1`), not this
  grammar's, so every caller passes it in and none restates it:
  `Prima.Manifest.validate/2` for the write boundaries and the consent
  derivation for a stored manifest. A predicate is required — there is no
  default that quietly admits a path no runtime would serve.

  Each path is also spelled as the storage door reaches it
  (`canonical_storage_path?/1`): no empty segment (`data//secrets/`), no
  `.` or `..`, no leading `/`, and a folder ending in exactly one `/`. The
  door trims what this grammar refuses, so a path spelled otherwise would
  be shown in a preview as one thing and served as another.
  """

  @caps_keys ~w(egress storage tools limits)
  @egress_keys ~w(domains methods schemes private_ips)
  @agent_only_tools ~w(feed.bind feed.remove layout.edit schedule.create schedule.update)
  @storage_keys ~w(paths actions)
  # String-keyed spellings of `Prima.Limits.fields/0` — the manifest is
  # JSON and this module is Apache while Limits is FSL, so the copy stays,
  # but a pin test (`manifest_needs_caps_test.exs`) binds the two: a new
  # clamped limit that this roster does not admit would be refused at
  # publish while downstream accepts it.
  @limit_int_keys ~w(max_memory_bytes max_request_size max_response_size max_concurrent_tasks)
  @limit_duration_keys ~w(timeout)
  # Accept unit-suffixed durations or bare integer seconds, matching
  # Prima.Limits.parse_duration/1. Anchor the whole input to reject newlines.
  @duration_re ~r/\A\d+(ms|s|m|h)?\z/

  @type error :: {:invalid_caps, term()}

  @typedoc "Whether a `caps.storage.paths` entry names a guest scope."
  @type storage_path_check :: (String.t() -> boolean())

  @doc """
  The tools only an agent asks for, each by its exact name: binding or
  removing a feed, editing the layout, and creating or changing a
  schedule. A pattern never grants one
  (`Sanctum.Consent.ShapeDerivation.expand_tools/1`).
  """
  @spec agent_only_tools() :: [String.t()]
  def agent_only_tools, do: @agent_only_tools

  @doc """
  A `validate/2` refusal in a person's words: the key it refused, what
  is wrong with it and what shape it takes. Never its term.
  """
  @spec words(error()) :: String.t()
  def words({:invalid_caps, {:not_a_map, _value}}),
    do: "caps must be an object of #{Enum.join(@caps_keys, ", ")}"

  def words({:invalid_caps, {:egress_not_a_map, _value}}),
    do: "caps.egress must be an object of #{lists(@egress_keys)}"

  def words({:invalid_caps, {:storage_not_a_map, _value}}),
    do: "caps.storage must be an object of #{lists(@storage_keys)}"

  def words({:invalid_caps, {:limits_not_a_map, _value}}),
    do: "caps.limits must be an object of limits, such as timeout and max_memory_bytes"

  def words({:invalid_caps, {:tools_not_a_list, _value}}),
    do: "caps.tools must be a list of tool names, such as entry.list or entry.*"

  def words({:invalid_caps, {:invalid_string_list, path, _value}}) when is_list(path),
    do:
      "#{Enum.map_join(path, ".", &Prima.Manifest.key/1)} must be a list of text, none of it empty"

  def words({:invalid_caps, {:invalid_storage_path, path}}),
    do:
      "caps.storage.paths names #{Prima.Manifest.show(path)}, which is no guest scope; " <>
        "name a path under a scope a reagent may reach, such as data/, or *"

  def words({:invalid_caps, {:non_canonical_storage_path, path}}),
    do: "caps.storage.paths names #{Prima.Manifest.show(path)}#{canonical(path)}"

  def words({:invalid_caps, {:invalid_tool_pattern, tool}}),
    do:
      "caps.tools names #{Prima.Manifest.show(tool)}, which is no tool name or pattern; " <>
        "name a tool as entry.list, a family as entry.*, or every tool as *"

  def words({:invalid_caps, {:agent_only_tool, tool}}) when is_binary(tool),
    do: "caps.tools names #{tool}, which only an agent's manifest may ask for; remove it"

  def words({:invalid_caps, {:invalid_limit, "rate_limit", _value}}),
    do:
      "caps.limits.rate_limit must be an object of exactly requests, a whole number above " <>
        "0, and window, a duration such as 30s or 1m"

  def words({:invalid_caps, {:invalid_limit, key, _value}}) when key in @limit_duration_keys,
    do: "caps.limits.#{key} must be a duration such as 500ms, 30s, 5m or 1h"

  def words({:invalid_caps, {:invalid_limit, key, _value}}) when is_binary(key),
    do: "caps.limits.#{key} must be a whole number above 0"

  def words({:invalid_caps, {:need_host_outside_egress, name, host}})
      when is_binary(name) and is_binary(host),
      do:
        "needs.#{Prima.Manifest.key(name)} sends its credential to #{Prima.Manifest.show(host)}, " <>
          "which caps.egress.domains does not " <>
          "reach; add the host there, or a wildcard that covers it"

  def words({:invalid_caps, {:unknown_keys, block, [_ | _] = keys}}) when is_atom(block),
    do:
      "#{block_name(block)} has no key #{Enum.map_join(keys, ", ", &Prima.Manifest.key/1)}" <>
        known(block)

  def words({:invalid_caps, _detail}), do: "its caps are not valid"

  defp lists(keys), do: "#{Enum.join(keys, ", ")}, each a list of text"

  defp canonical(path) do
    case Prima.EntryPath.door_path(path) do
      canonical when is_binary(canonical) and canonical != path ->
        ", which the storage reaches as #{Prima.Manifest.show(canonical)}; write it so"

      _other ->
        ", which is no storage path; name a folder as data/notes/"
    end
  end

  defp known(:caps), do: "; its keys are #{Enum.join(@caps_keys, ", ")}"
  defp known(:egress), do: "; its keys are #{Enum.join(@egress_keys, ", ")}"
  defp known(:storage), do: "; its keys are #{Enum.join(@storage_keys, ", ")}"
  defp known(_block), do: ""

  defp block_name(:caps), do: "caps"
  defp block_name(block), do: "caps.#{block}"

  @doc """
  Validate a decoded manifest's `caps` block. Absent is valid.
  `storage_path_ok?` decides whether a declared storage path names a
  guest scope.
  """
  @spec validate(map() | nil, storage_path_check()) :: :ok | {:error, error()}
  def validate(manifest, storage_path_ok?)

  def validate(nil, storage_path_ok?) when is_function(storage_path_ok?, 1), do: :ok

  def validate(%{"caps" => caps} = manifest, storage_path_ok?)
      when is_map(caps) and is_function(storage_path_ok?, 1) do
    with :ok <- only_keys(caps, @caps_keys, :caps),
         :ok <- validate_egress(caps["egress"]),
         :ok <- validate_storage(caps["storage"], storage_path_ok?),
         :ok <- validate_tools(caps["tools"]),
         :ok <- agent_only_tools(caps["tools"], Prima.Manifest.kind(manifest)),
         :ok <- validate_limits(caps["limits"]) do
      need_hosts_within(manifest, egress_domains(caps["egress"]))
    end
  end

  def validate(%{"caps" => other}, storage_path_ok?) when is_function(storage_path_ok?, 1),
    do: {:error, {:invalid_caps, {:not_a_map, other}}}

  def validate(manifest, storage_path_ok?)
      when is_map(manifest) and is_function(storage_path_ok?, 1),
      do: need_hosts_within(manifest, [])

  @doc """
  Whether a storage grant's path is spelled as the storage door reaches
  it: `"*"` (the grant grammar's wildcard), or a path
  `Prima.EntryPath.door_path/1` answers unchanged. The one reading the
  manifest grammar, the consent loader and the stored-grant check share.

  ## Examples

      iex> Prima.Manifest.Caps.canonical_storage_path?("data/secrets/")
      true

      iex> Prima.Manifest.Caps.canonical_storage_path?("data//secrets/")
      false

      iex> Prima.Manifest.Caps.canonical_storage_path?("data/notes//")
      false

      iex> Prima.Manifest.Caps.canonical_storage_path?("*")
      true

  """
  @spec canonical_storage_path?(term()) :: boolean()
  def canonical_storage_path?("*"), do: true

  def canonical_storage_path?(path) when is_binary(path),
    do: Prima.EntryPath.door_path(path) == path

  def canonical_storage_path?(_path), do: false

  @doc """
  The normalized caps for a decoded manifest: string sets sorted and
  deduplicated, every key present with its
  empty default. Returns `nil` when the manifest declares no `caps` block
  — callers branch on that for source priority.
  """
  @spec from_manifest(map() | nil, storage_path_check()) :: map() | nil
  def from_manifest(manifest, storage_path_ok?)

  def from_manifest(%{"caps" => caps} = manifest, storage_path_ok?)
      when is_map(caps) and is_function(storage_path_ok?, 1) do
    with :ok <- validate(manifest, storage_path_ok?) do
      egress = caps["egress"] || %{}
      storage = caps["storage"] || %{}

      %{
        egress: %{
          domains: string_set(egress["domains"]),
          methods: string_set(egress["methods"]),
          schemes: string_set(egress["schemes"]),
          private_ips: string_set(egress["private_ips"])
        },
        storage: %{
          paths: string_set(storage["paths"]),
          actions: string_set(storage["actions"])
        },
        tools: string_set(caps["tools"]),
        limits: normalize_limits(caps["limits"] || %{})
      }
    else
      {:error, _} -> nil
    end
  end

  def from_manifest(_manifest, storage_path_ok?) when is_function(storage_path_ok?, 1), do: nil

  @doc """
  The all-empty caps — what an entry that declares none asks for.
  Every key present with its empty default, so a consent sheet renders
  the same shape whether or not a manifest carried a `caps` block.
  """
  @spec empty() :: map() | nil
  def empty, do: from_manifest(%{"caps" => %{}}, fn _path -> true end)

  # ---------------------------------------------------------------------------
  # Sections
  # ---------------------------------------------------------------------------

  defp validate_egress(nil), do: :ok

  defp validate_egress(%{} = egress) do
    with :ok <- only_keys(egress, @egress_keys, :egress) do
      Enum.reduce_while(@egress_keys, :ok, fn key, :ok ->
        case string_list(egress[key], [:caps, :egress, key]) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp validate_egress(other), do: {:error, {:invalid_caps, {:egress_not_a_map, other}}}

  defp validate_storage(nil, _storage_path_ok?), do: :ok

  defp validate_storage(%{} = storage, storage_path_ok?) do
    with :ok <- only_keys(storage, @storage_keys, :storage),
         :ok <-
           Enum.reduce_while(@storage_keys, :ok, fn key, :ok ->
             case string_list(storage[key], [:caps, :storage, key]) do
               :ok -> {:cont, :ok}
               error -> {:halt, error}
             end
           end) do
      validate_storage_paths(storage["paths"], storage_path_ok?)
    end
  end

  defp validate_storage(other, _storage_path_ok?),
    do: {:error, {:invalid_caps, {:storage_not_a_map, other}}}

  # A grant no runtime would honor is refused at parse: every path must
  # name a guest scope (the caller's predicate — `Arca.Storage.valid_guest_path?/1`,
  # which `Opus.GuestStorage` gates requests with), or be the
  # wildcard `"*"` (grant grammar, not a path); and every path is spelled
  # as the door reaches it.
  defp validate_storage_paths(nil, _storage_path_ok?), do: :ok

  defp validate_storage_paths(paths, storage_path_ok?) when is_list(paths) do
    case Enum.find_index(paths, fn path -> path != "*" and not storage_path_ok?.(path) end) do
      nil ->
        case Enum.find_index(paths, &(not canonical_storage_path?(&1))) do
          nil ->
            :ok

          index ->
            {:error, {:invalid_caps, {:non_canonical_storage_path, Enum.at(paths, index)}}}
        end

      index ->
        {:error, {:invalid_caps, {:invalid_storage_path, Enum.at(paths, index)}}}
    end
  end

  defp validate_tools(nil), do: :ok

  # The index of the first pattern refused, never the pattern itself: a nil
  # member is refused as itself, not read as "none refused".
  defp validate_tools(tools) when is_list(tools) do
    case Enum.find_index(tools, &(not Prima.ToolPattern.valid?(&1))) do
      nil -> :ok
      index -> {:error, {:invalid_caps, {:invalid_tool_pattern, Enum.at(tools, index)}}}
    end
  end

  defp validate_tools(other), do: {:error, {:invalid_caps, {:tools_not_a_list, other}}}

  # Binding or removing a feed binds or ends a standing conduit for a
  # profile's authority, a schedule fires runs on its own under one, and
  # editing the layout rearranges the person's screen: only an agent,
  # whose calls the turn's policy decides, asks for one, by its exact
  # name. A pattern never grants one
  # (`Sanctum.Consent.ShapeDerivation.expand_tools/1`).
  defp agent_only_tools(_tools, {:ok, "agent"}), do: :ok

  defp agent_only_tools(tools, _kind) when is_list(tools) do
    case Enum.find(tools, &(&1 in @agent_only_tools)) do
      nil -> :ok
      tool -> {:error, {:invalid_caps, {:agent_only_tool, tool}}}
    end
  end

  defp agent_only_tools(_tools, _kind), do: :ok

  defp validate_limits(nil), do: :ok

  defp validate_limits(%{} = limits) do
    with :ok <-
           only_keys(limits, @limit_int_keys ++ @limit_duration_keys ++ ["rate_limit"], :limits) do
      Enum.reduce_while(limits, :ok, fn {key, value}, :ok ->
        case validate_limit(key, value) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp validate_limits(other), do: {:error, {:invalid_caps, {:limits_not_a_map, other}}}

  defp validate_limit(key, value) when key in @limit_int_keys do
    if is_integer(value) and value > 0,
      do: :ok,
      else: {:error, {:invalid_caps, {:invalid_limit, key, value}}}
  end

  defp validate_limit(key, value) when key in @limit_duration_keys do
    if is_binary(value) and Regex.match?(@duration_re, value),
      do: :ok,
      else: {:error, {:invalid_caps, {:invalid_limit, key, value}}}
  end

  defp validate_limit("rate_limit", %{"requests" => requests, "window" => window} = map) do
    cond do
      map_size(map) != 2 ->
        {:error, {:invalid_caps, {:invalid_limit, "rate_limit", map}}}

      not (is_integer(requests) and requests > 0) ->
        {:error, {:invalid_caps, {:invalid_limit, "rate_limit", map}}}

      not (is_binary(window) and Regex.match?(@duration_re, window)) ->
        {:error, {:invalid_caps, {:invalid_limit, "rate_limit", map}}}

      true ->
        :ok
    end
  end

  defp validate_limit("rate_limit", value),
    do: {:error, {:invalid_caps, {:invalid_limit, "rate_limit", value}}}

  # A need's `hosts` (`Prima.Manifest.Needs`) name where the reagent
  # sends that need's credential, so each falls within what the manifest
  # asks to reach: an exact host matched by an egress domain, a wildcard
  # host covered by a wildcard domain at or above it. A manifest asking no
  # egress names no host. Needs that do not read are `Needs.validate/1`'s
  # to refuse; their hosts are skipped here.
  defp need_hosts_within(%{"needs" => needs}, domains) when is_map(needs) do
    hosts =
      needs
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn
        {name, %{"hosts" => hosts}} when is_list(hosts) ->
          for host <- hosts, is_binary(host), do: {name, host}

        _other ->
          []
      end)

    case Enum.find_index(hosts, fn {_name, host} -> not host_within?(host, domains) end) do
      nil ->
        :ok

      index ->
        {name, host} = Enum.at(hosts, index)
        {:error, {:invalid_caps, {:need_host_outside_egress, name, host}}}
    end
  end

  defp need_hosts_within(_manifest, _domains), do: :ok

  defp egress_domains(%{"domains" => domains}) when is_list(domains),
    do: Enum.filter(domains, &is_binary/1)

  defp egress_domains(_egress), do: []

  defp host_within?("*." <> base, domains) do
    base = String.downcase(base)

    Enum.any?(domains, fn domain ->
      case String.downcase(domain) do
        "*" -> true
        "*." <> covering -> base == covering or String.ends_with?(base, "." <> covering)
        _exact -> false
      end
    end)
  end

  defp host_within?(host, domains), do: Prima.Network.domain_allowed?(host, domains)

  # ---------------------------------------------------------------------------
  # Pieces
  # ---------------------------------------------------------------------------

  defp only_keys(map, allowed, section) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      unknown -> {:error, {:invalid_caps, {:unknown_keys, section, Enum.sort(unknown)}}}
    end
  end

  defp string_list(nil, _path), do: :ok

  defp string_list(list, path) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: :ok,
      else: {:error, {:invalid_caps, {:invalid_string_list, path, list}}}
  end

  defp string_list(other, path),
    do: {:error, {:invalid_caps, {:invalid_string_list, path, other}}}

  defp string_set(nil), do: []
  defp string_set(list) when is_list(list), do: list |> Enum.uniq() |> Enum.sort()

  # The limit keys are `Prima.Limits`' closed vocabulary, matched by
  # name — never `String.to_existing_atom/1`, which only answers once the
  # module that owns the atom has happened to be loaded.
  defp normalize_limits(limits) do
    Map.new(limits, fn
      {"rate_limit", %{"requests" => requests, "window" => window}} ->
        {:rate_limit, %{requests: requests, window: window}}

      {key, value} ->
        {limit_key(key), value}
    end)
  end

  defp limit_key(key) when is_binary(key) do
    Enum.find(Prima.Limits.fields(), &(Atom.to_string(&1) == key)) ||
      raise ArgumentError, "unknown limit #{Prima.LoggerContext.shape(key)}"
  end
end
