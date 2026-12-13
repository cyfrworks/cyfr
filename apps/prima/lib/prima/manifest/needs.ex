# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.Needs do
  @moduledoc """
  The manifest `needs` block: named roles a reagent asks the operator
  to satisfy with vault entries.

  Two vocabularies meet only at consent — the developer names *roles*
  (`source`, `dest`, `api_key`); the operator names *credentials*;
  consent maps them. A reagent never writes or learns a vault entry
  name.

  ## Shape

      "needs": {
        "api_key": { "type": "api_key:anthropic.com",
                     "reason": "to call the Anthropic API with your key",
                     "fields": ["ANTHROPIC_API_KEY"], "required": true,
                     "hosts": ["api.anthropic.com"],
                     "attach": { "in": "header", "name": "x-api-key",
                                 "template": "{value}" } }
      }

  The need name is the slot key (`ref|need` in blob edge keys), so the
  edge-key grammar constrains it: lowercase, no `@` prefix, no `|`.
  `type` is `kind:qualifier` — a credential kind (`api_key`, `oauth`,
  `bundle`) or `reagent` for a need that names a reagent; a credential
  type's qualifier is its provider: the label an entry ranks by, and the
  one it must name to serve an OAuth need or a `secret` line
  (`Sanctum.VaultReader.fit/3`). `reason` is
  the prose the operator sees instead of the developer's key names.
  `fields` are the guest-visible read keys, served from the bound entry's
  material as the projection — the names the reagent passes to
  `cyfr:host/secrets`' `get`. `scopes` applies to OAuth kinds only.

  ## Attaching and disclosing

  A credential need may declare, beside those:

    * `attach` — how the control plane attaches the value to a request
      the reagent names this need on: `{"in": "header" | "query",
      "name": ..., "template": ...}` (`t:attach/0`). The template holds
      `{value}` exactly once; a header's name is an RFC 9110 token, a
      query key unreserved URI characters, and a header is none of the
      headers that route or frame a request or override its method or
      target or claim a forwarded origin
      (`Prima.Network.framing_or_override_header?/1`). An `oauth` need's `attach`
      that omits `template` takes `Authorization: Bearer {value}`.
      A `query` rule puts the value in the request's URL, which a
      destination may write to its logs, so a credential attached that
      way can reach them.
    * `hosts` and `paths` — the destination the need speaks to, in
      `Prima.Destination`'s host and path grammar and at most
      `Prima.Destination.max_entries/0` distinct entries each, as a
      destination names. `hosts` is required: a credential need without
      it is refused `{:hosts_required, name}`. They decide which vault
      entries can serve the need (`fit/2`), and a surface prefills a new
      entry's destination from them. `Prima.Manifest.Caps` holds the
      hosts within the manifest's egress domains.
    * `disclose` — `true` when the reagent must hold the material
      itself (`cyfr:host/secrets`' `get` and `token`); `false` by default.

  **A need that declares no `attach` is disclose-only**, OAuth included,
  and is satisfied by a disclosed entry alone: nothing opts such a need
  into attachment. A need may both attach and disclose. A `reagent` need
  names a dependency, not a credential, and refuses all four.

  A vault entry answers a credential need; `binding_kinds/0` are their
  kinds, and the other kind, `reagent`, names a reagent.
  """

  @name_re ~r/^[a-z][a-z0-9_-]{0,31}$/
  @type_re ~r/^[a-z_]+:[a-z0-9._-]+$/
  # Needs accept the credential kinds and `reagent`, a reagent to invoke.
  @credential_kinds Prima.CredentialKinds.all()
  @kinds @credential_kinds ++ ["reagent"]
  @credential_only_keys ~w(attach hosts paths disclose)
  @entry_keys ~w(type reason fields scopes required) ++ @credential_only_keys

  @attach_ins ~w(header query)
  @placeholder "{value}"
  @max_template_bytes 1024
  # RFC 9110 `token`: a header name.
  @token ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]{1,256}\z/
  # RFC 3986 unreserved characters: a query key that needs no encoding.
  @query_key ~r/\A[A-Za-z0-9._~-]{1,256}\z/
  @bearer %{in: "header", name: "Authorization", template: "Bearer {value}"}

  @typedoc """
  An attach rule: where the value goes in a request, under which name,
  and the template it is rendered into, `{value}` exactly once.
  """
  @type attach :: %{in: String.t(), name: String.t(), template: String.t()}

  @type error :: {:invalid_needs, term()}

  @doc """
  Whether `name` is a need's name: lowercase, at most 32 characters, a
  letter first, then letters, digits, `_` and `-`.
  """
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name_re, name)

  @doc """
  Validate a decoded manifest's `needs` block. Absent is valid.
  """
  @spec validate(map() | nil) :: :ok | {:error, error()}
  def validate(nil), do: :ok

  def validate(%{"needs" => needs}) when is_map(needs) do
    Enum.reduce_while(needs, :ok, fn {name, entry}, :ok ->
      case validate_need(name, entry) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def validate(%{"needs" => other}), do: {:error, {:invalid_needs, {:not_a_map, other}}}
  def validate(manifest) when is_map(manifest), do: :ok

  @doc """
  A `validate/1` refusal in a person's words: the need and the key it
  refused, what is wrong with it and what it takes. Never its term.
  """
  @spec words(error()) :: String.t()
  def words({:invalid_needs, {:not_a_map, _value}}),
    do: "needs must be an object of need names, each to the need it declares"

  def words({:invalid_needs, {:need_not_a_map, name}}),
    do: "#{at(name)} must be an object with at least its type and its reason"

  def words({:invalid_needs, {:invalid_name, name}}),
    do:
      "needs names #{Prima.Manifest.show(name)}, which is no need's name: a lowercase " <>
        "letter, then up to 31 lowercase letters, digits, _ or -"

  def words({:invalid_needs, {:unknown_keys, name, [_ | _] = keys}}) when is_binary(name),
    do:
      "#{at(name)} has no key #{Enum.map_join(keys, ", ", &Prima.Manifest.key/1)}; its keys are " <>
        Enum.join(@entry_keys, ", ")

  def words({:invalid_needs, {:invalid_type, name, type}}) when is_binary(name),
    do:
      "#{at(name)} has the type #{Prima.Manifest.show(type)}, which is no need type; " <>
        "a type is a kind and a provider, such as api_key:openai.com, its kind one of " <>
        Enum.join(@kinds, ", ")

  def words({:invalid_needs, {:reason_required, name}}),
    do: "#{at(name)} must have a reason: the sentence a person reads when asked for it"

  # A need's hosts and paths, when given, name at least one entry; its
  # other lists may be empty.
  def words({:invalid_needs, {:invalid_list, name, :hosts}}),
    do: "#{at(name)}.hosts must be a list of at least one host name"

  def words({:invalid_needs, {:invalid_list, name, :paths}}),
    do:
      "#{at(name)}.paths must be a list of at least one path, each beginning with /, " <>
        "or left out"

  def words({:invalid_needs, {:invalid_list, name, key}}),
    do: "#{at(name)}.#{key} must be a list of text, none of it empty"

  def words({:invalid_needs, {:scopes_on_non_oauth, name}}),
    do: "#{at(name)} has scopes, which only an oauth need has; remove them"

  def words({:invalid_needs, {:invalid_required, name, _value}}),
    do: "#{at(name)}.required must be true or false"

  def words({:invalid_needs, {:invalid_disclose, name, _value}}),
    do: "#{at(name)}.disclose must be true or false"

  def words({:invalid_needs, {:not_a_credential, name, keys}}),
    do:
      "#{at(name)} names a reagent, which takes no #{Enum.join(keys, ", ")}; " <>
        "remove #{if length(keys) == 1, do: "it", else: "them"}"

  def words({:invalid_needs, {:hosts_required, name}}),
    do: "#{at(name)} must name its hosts: where the reagent sends this credential"

  def words({:invalid_needs, {:invalid_host, name, host}}),
    do: "#{at(name)}.hosts names #{Prima.Manifest.show(host)}, which is no host name"

  def words({:invalid_needs, {:invalid_path, name, path}}),
    do:
      "#{at(name)}.paths names #{Prima.Manifest.show(path)}, which is no path; " <>
        "a path begins with /"

  def words({:invalid_needs, {:too_many, name, key}}),
    do: "#{at(name)}.#{key} names more than #{Prima.Destination.max_entries()} entries"

  def words({:invalid_needs, {:invalid_attach, name, reason}}),
    do: "#{at(name)}.attach #{attach_words(reason)}"

  def words({:invalid_needs, _detail}), do: "its needs are not valid"

  # A need's place in the manifest, its name as a refusal names a key.
  defp at(name), do: "needs.#{Prima.Manifest.key(name)}"

  defp attach_words(:malformed_attach),
    do: "must be an object of in, name and template"

  defp attach_words({:unknown_keys, keys}),
    do:
      "has no key #{Enum.map_join(keys, ", ", &Prima.Manifest.key/1)}; its keys are in, " <>
        "name and template"

  defp attach_words(:template_required),
    do:
      "names another place than the bearer header, so it needs a template holding " <>
        "#{@placeholder}"

  defp attach_words({:invalid_in, _where}), do: "must say in header or in query"

  defp attach_words({:invalid_name, name}),
    do: "names #{Prima.Manifest.show(name)}, which is no header name or query key"

  defp attach_words({:reserved_header, name}),
    do:
      "names #{Prima.Manifest.show(name)}, a header that routes or frames the request and is never attached; " <>
        "attach to another header"

  defp attach_words({:invalid_template, _template}),
    do:
      "template must hold #{@placeholder} exactly once, with no control character, " <>
        "in at most #{@max_template_bytes} bytes"

  defp attach_words(_reason), do: "is not valid"

  @doc """
  The normalized needs for a decoded manifest: a sorted list of
  `%{name, kind, qualifier, reason, fields, scopes, required, attach,
  hosts, paths, disclose}`, `attach` the need's rule (`t:attach/0`) or
  nil for a disclose-only need, and `hosts` and `paths` de-duplicated
  and sorted. Returns `nil` when the manifest declares no `needs` block.
  """
  @spec from_manifest(map() | nil) :: [map()] | nil
  def from_manifest(%{"needs" => needs} = manifest) when is_map(needs) do
    case validate(manifest) do
      :ok ->
        needs
        |> Enum.map(fn {name, entry} ->
          [kind, qualifier] = String.split(entry["type"], ":", parts: 2)
          {:ok, attach} = attach_of(name, kind, entry)

          %{
            name: name,
            kind: kind,
            qualifier: qualifier,
            reason: entry["reason"],
            fields: Enum.sort(entry["fields"] || []),
            scopes: Enum.sort(entry["scopes"] || []),
            required: Map.get(entry, "required", true),
            attach: attach,
            hosts: set(entry["hosts"] || []),
            paths: set(entry["paths"] || []),
            disclose: Map.get(entry, "disclose", false)
          }
        end)
        |> Enum.sort_by(& &1.name)

      {:error, _} ->
        nil
    end
  end

  def from_manifest(_manifest), do: nil

  @doc """
  The needs an entry is offered a credential for, as a run's source or
  as a dependency on another's edge (`Sanctum.Authority.Manifest`). It
  is what the entry declares (`from_manifest/1`), or `nil` for a manifest with no
  `needs` block, which keeps the one `@ingress` slot the entry reads
  itself. A canvas is offered none, `[]`, whatever it declares: it
  declares no egress and no dependency, and runs nothing of its own, so
  no credential it held could be read.
  """
  @spec offered(map() | nil) :: [map()] | nil
  def offered(%{"tincture" => %{"canvas" => %{}}}), do: []
  def offered(manifest), do: from_manifest(manifest)

  @doc """
  The kinds of need a vault entry answers: the credential kinds, each
  met by an entry. The other kind, `reagent`, names a reagent.
  """
  @spec binding_kinds() :: [String.t()]
  def binding_kinds, do: @credential_kinds

  @doc """
  The key a reagent asks for: the first required need of a binding kind
  (`binding_kinds/0`) among the normalized needs `from_manifest/1`
  returns, in their order, or `nil` when it declares none (or no `needs`
  block). A brain is connected through it (`Aqua.Models`), and the Vault
  page hints it beside a new entry's empty fields.
  """
  @spec required_credential([map()] | nil) :: map() | nil
  def required_credential(needs) when is_list(needs),
    do: Enum.find(needs, &(&1.required != false and &1.kind in @credential_kinds))

  def required_credential(nil), do: nil

  @doc """
  How an entry whose destination is `outer` can serve the normalized
  credential need `need` (`from_manifest/1`'s) by where it may go:
  `:exact` when every need host is one of the entry's hosts as written,
  `:wildcard` when every need host is matched and at least one only by a
  `*.` pattern, and `:none` otherwise.

  It compares what the need declares and nothing more. The need's side
  takes the entry's scheme, port and methods, and the entry's paths
  when the need declares none, so only two tests remain: every need host
  is matched by an entry host pattern (`Prima.Network.domain_allowed?/2`,
  so `api.x.ai` fits `*.x.ai` and `x.ai` does not), and every path the
  need declares has an entry path that is a segment prefix of it
  (`Prima.Destination.within?/2`). The entry's own scheme, port, methods
  and paths still bound every request it is attached to.
  """
  @spec fit(map(), Prima.Destination.t()) :: :exact | :wildcard | :none
  def fit(%{hosts: [_ | _] = hosts, paths: paths}, %Prima.Destination{} = outer) do
    inner = %Prima.Destination{
      hosts: hosts,
      paths: if(paths == [], do: outer.paths, else: paths),
      scheme: outer.scheme,
      port: outer.port,
      methods: outer.methods
    }

    cond do
      not Prima.Destination.within?(inner, outer) -> :none
      Enum.all?(hosts, &(&1 in outer.hosts)) -> :exact
      true -> :wildcard
    end
  end

  def fit(_need, _outer), do: :none

  @doc """
  Whether a normalized need (`from_manifest/1`'s) is disclose-only: it
  declares no attach rule, so only a disclosed entry satisfies it.
  """
  @spec disclose_only?(map()) :: boolean()
  def disclose_only?(%{attach: nil}), do: true
  def disclose_only?(%{attach: %{}}), do: false

  @doc """
  An attach rule from its wire map, `%{"in", "name", "template"}`, every
  member present (no default applies on the wire), or why it is refused.
  """
  @spec read_attach(term()) :: {:ok, attach()} | {:error, term()}
  def read_attach(%{"in" => _, "name" => _, "template" => _} = raw) when map_size(raw) == 3,
    do: check_attach(%{in: raw["in"], name: raw["name"], template: raw["template"]})

  def read_attach(_raw), do: {:error, :malformed_attach}

  @doc "An attach rule as its wire map."
  @spec attach_to_map(attach()) :: %{String.t() => String.t()}
  def attach_to_map(%{in: where, name: name, template: template}),
    do: %{"in" => where, "name" => name, "template" => template}

  @doc """
  The value an attach rule carries for `value`: the template with its one
  `{value}` replaced. The one renderer of a rule; nothing concatenates a
  credential into a header or a query elsewhere.
  """
  @spec render_attach(attach(), String.t()) :: String.t()
  def render_attach(%{template: template}, value) when is_binary(value) do
    [before, rest] = String.split(template, @placeholder, parts: 2)
    before <> value <> rest
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  defp validate_need(name, entry) do
    cond do
      not valid_name?(name) ->
        {:error, {:invalid_needs, {:invalid_name, name}}}

      not is_map(entry) ->
        {:error, {:invalid_needs, {:need_not_a_map, name}}}

      true ->
        with :ok <- only_keys(entry, name),
             :ok <- validate_type(name, entry["type"]),
             :ok <- validate_reason(name, entry["reason"]),
             :ok <- validate_names(name, :fields, entry["fields"]),
             :ok <- validate_scopes(name, entry),
             :ok <- validate_required(name, entry),
             :ok <- credential_only(name, entry),
             {:ok, _attach} <- attach_of(name, kind_of(entry), entry),
             :ok <- validate_hosts(name, kind_of(entry), entry["hosts"]),
             :ok <- validate_paths(name, entry["paths"]),
             :ok <- validate_disclose(name, entry) do
          :ok
        end
    end
  end

  defp kind_of(entry), do: entry["type"] |> String.split(":", parts: 2) |> hd()

  # A `reagent` need names a dependency to invoke, not a credential:
  # nothing is attached to its requests or disclosed to it.
  defp credential_only(name, entry) do
    if kind_of(entry) in @credential_kinds do
      :ok
    else
      case Enum.filter(@credential_only_keys, &Map.has_key?(entry, &1)) do
        [] -> :ok
        keys -> {:error, {:invalid_needs, {:not_a_credential, name, keys}}}
      end
    end
  end

  # The rule a need's `attach` spells: nil when it declares none, and for
  # an `oauth` need whose rule names no template, the bearer header.
  defp attach_of(_name, _kind, entry) when not is_map_key(entry, "attach"), do: {:ok, nil}
  defp attach_of(_name, _kind, %{"attach" => nil}), do: {:ok, nil}

  defp attach_of(name, kind, %{"attach" => raw}) when is_map(raw) do
    with :ok <- attach_keys(name, raw),
         {:ok, rule} <- attach_rule(kind, raw),
         {:ok, rule} <- check_attach(rule) do
      {:ok, rule}
    else
      {:error, {:invalid_needs, _}} = error -> error
      {:error, reason} -> {:error, {:invalid_needs, {:invalid_attach, name, reason}}}
    end
  end

  defp attach_of(name, _kind, _entry),
    do: {:error, {:invalid_needs, {:invalid_attach, name, :malformed_attach}}}

  defp attach_keys(name, raw) do
    case Map.keys(raw) -- ["in", "name", "template"] do
      [] -> :ok
      unknown -> {:error, {:invalid_needs, {:invalid_attach, name, {:unknown_keys, unknown}}}}
    end
  end

  # Only an `oauth` need's template defaults, and only to the bearer
  # header, so a rule that names another place keeps its own template.
  defp attach_rule("oauth", raw) when not is_map_key(raw, "template") do
    if Map.get(raw, "in", @bearer.in) == @bearer.in and
         Map.get(raw, "name", @bearer.name) == @bearer.name,
       do: {:ok, @bearer},
       else: {:error, :template_required}
  end

  defp attach_rule(_kind, %{"in" => where, "name" => name, "template" => template}),
    do: {:ok, %{in: where, name: name, template: template}}

  defp attach_rule(_kind, _raw), do: {:error, :malformed_attach}

  defp check_attach(%{in: where, name: name, template: template} = rule) do
    cond do
      where not in @attach_ins -> {:error, {:invalid_in, where}}
      not valid_attach_name?(where, name) -> {:error, {:invalid_name, name}}
      reserved_header?(where, name) -> {:error, {:reserved_header, name}}
      not valid_template?(template) -> {:error, {:invalid_template, template}}
      true -> {:ok, rule}
    end
  end

  defp valid_attach_name?("header", name) when is_binary(name), do: Regex.match?(@token, name)
  defp valid_attach_name?("query", name) when is_binary(name), do: Regex.match?(@query_key, name)
  defp valid_attach_name?(_where, _name), do: false

  # The headers that route or frame a request are the client's to set, and
  # one that overrides its method or target would take it outside its
  # destination.
  defp reserved_header?("header", name), do: Prima.Network.framing_or_override_header?(name)

  defp reserved_header?(_where, _name), do: false

  # `{value}` exactly once, and nothing a header or a query would read as
  # its end: no control character.
  defp valid_template?(template) when is_binary(template) do
    byte_size(template) <= @max_template_bytes and String.valid?(template) and
      not String.match?(template, ~r/[\x00-\x1F\x7F]/) and
      length(String.split(template, @placeholder)) == 2
  end

  defp valid_template?(_template), do: false

  # A credential need names the hosts it calls; `credential_only/2` has
  # already refused hosts on a reagent need.
  defp validate_hosts(name, kind, nil) when kind in @credential_kinds,
    do: {:error, {:invalid_needs, {:hosts_required, name}}}

  defp validate_hosts(_name, _kind, nil), do: :ok

  # The index of the first member the grammar refuses, never the member
  # itself: a nil member is refused as itself, not read as "none refused".
  defp validate_hosts(name, _kind, hosts) when is_list(hosts) and hosts != [] do
    case Enum.find_index(hosts, &(not (is_binary(&1) and Prima.Destination.valid_host?(&1)))) do
      nil -> bounded(name, :hosts, hosts)
      index -> {:error, {:invalid_needs, {:invalid_host, name, Enum.at(hosts, index)}}}
    end
  end

  defp validate_hosts(name, _kind, _hosts),
    do: {:error, {:invalid_needs, {:invalid_list, name, :hosts}}}

  defp validate_paths(_name, nil), do: :ok

  defp validate_paths(name, paths) when is_list(paths) and paths != [] do
    case Enum.find_index(paths, &(not (is_binary(&1) and Prima.Destination.valid_path?(&1)))) do
      nil -> bounded(name, :paths, paths)
      index -> {:error, {:invalid_needs, {:invalid_path, name, Enum.at(paths, index)}}}
    end
  end

  defp validate_paths(name, _paths), do: {:error, {:invalid_needs, {:invalid_list, name, :paths}}}

  # A destination's own bound (`Prima.Destination.max_entries/0`), counted
  # over the distinct entries `from_manifest/1` reads.
  defp bounded(name, key, list) do
    if length(set(list)) > Prima.Destination.max_entries(),
      do: {:error, {:invalid_needs, {:too_many, name, key}}},
      else: :ok
  end

  defp validate_disclose(name, entry) do
    case Map.get(entry, "disclose", false) do
      value when is_boolean(value) -> :ok
      other -> {:error, {:invalid_needs, {:invalid_disclose, name, other}}}
    end
  end

  defp set(list), do: list |> Enum.uniq() |> Enum.sort()

  defp only_keys(entry, name) do
    case Map.keys(entry) -- @entry_keys do
      [] -> :ok
      unknown -> {:error, {:invalid_needs, {:unknown_keys, name, Enum.sort(unknown)}}}
    end
  end

  defp validate_type(name, type) do
    with true <- is_binary(type),
         true <- Regex.match?(@type_re, type),
         [kind, _qualifier] <- String.split(type, ":", parts: 2),
         true <- kind in @kinds do
      :ok
    else
      _ -> {:error, {:invalid_needs, {:invalid_type, name, type}}}
    end
  end

  defp validate_reason(name, reason) do
    if is_binary(reason) and String.trim(reason) != "",
      do: :ok,
      else: {:error, {:invalid_needs, {:reason_required, name}}}
  end

  defp validate_names(_name, _key, nil), do: :ok

  defp validate_names(name, key, list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: :ok,
      else: {:error, {:invalid_needs, {:invalid_list, name, key}}}
  end

  defp validate_names(name, key, _other),
    do: {:error, {:invalid_needs, {:invalid_list, name, key}}}

  defp validate_scopes(name, entry) do
    case entry["scopes"] do
      nil ->
        :ok

      scopes ->
        with :ok <- validate_names(name, :scopes, scopes) do
          if String.starts_with?(entry["type"] || "", "oauth:"),
            do: :ok,
            else: {:error, {:invalid_needs, {:scopes_on_non_oauth, name}}}
        end
    end
  end

  defp validate_required(name, entry) do
    case Map.get(entry, "required", true) do
      value when is_boolean(value) -> :ok
      other -> {:error, {:invalid_needs, {:invalid_required, name, other}}}
    end
  end
end
