# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest do
  @moduledoc """
  An entry's manifest: decoding a stored value, the closed top-level key
  roster, the kind its blocks declare, what it declares it reaches, and
  the one validator every write boundary runs.

  `decode/1` and `decode_strict/1` normalize a manifest from its storage
  representations (nil, JSON string, map) into a map. `validate/2` holds a
  decoded manifest to the schema; the `needs`, `caps` and `provides`
  blocks are `Prima.Manifest.Needs`, `Prima.Manifest.Caps` and
  `Prima.Manifest.Provides`, a reagent's declared actions
  `Prima.Manifest.Asks`, the libraries built into it
  `Prima.Manifest.Embeds`, the tincture's frame, streams and
  actions `Prima.Manifest.Tincture`, and the operations'
  result shapes `Prima.Manifest.Results`. Which storage paths a
  guest may name is the storage boundary's fact, so the validator takes
  that predicate as an argument (`Arca.Storage.valid_guest_path?/1` at
  every caller) and restates nothing about the layout.

  `words/1` is a refusal's one wording, for every surface that shows it:
  `Prima.Refusal`, the write of an entry's manifest file through
  `Arca.Files`, and the canvas's own check.
  """

  alias Prima.Manifest.{Asks, Caps, Embeds, Needs, Provides, Results, Tincture}

  # The closed top-level key roster — every field a manifest may carry,
  # which is also the roster reagent-guide.md documents. Identity fields
  # are validated against the directory at registration; presentational
  # fields are free text; `needs`/`caps`/`provides` delegate to their owners.
  @known_keys ~w(
    name version publisher
    description license tags category
    needs caps dependencies embeds tincture
    examples defaults forked_from
    agent provides
    results asks
  )

  @max_examples 16

  # The longest string or key a refusal names as itself.
  @shown_bytes 64

  @one_object "a manifest is one JSON object of its keys, such as name and version"

  # The blocks whose refusal is a term of their own, worded by their
  # owner's `words/1`; every other block's refusal is its sentence.
  @termed [:invalid_caps, :invalid_needs, :invalid_provides]

  @typedoc """
  One refusal: the block's tag and its detail. The block validators speak
  in sentences; `needs`, `caps` and `provides` in their own terms
  (`t:Prima.Manifest.Needs.error/0`, `t:Prima.Manifest.Caps.error/0`,
  `t:Prima.Manifest.Provides.error/0`), which `words/1` words.
  """
  @type failure :: {atom(), term()}

  @typedoc "What `validate/2` refuses with: the first failure, in the refusal order."
  @type error :: {:invalid_manifest, [failure(), ...]}

  @doc """
  Whether `{tag, detail}` is a refusal `words/1` words: a block's tag
  with its sentence, or the tag of a block that refuses in its own terms.
  Usable in guards.
  """
  defguard is_failure(tag, detail)
           when is_atom(tag) and (is_binary(detail) or tag in @termed)

  @doc """
  A `validate/2` refusal in a person's words: the block, what is wrong
  with it and what to do, never its term. A block that refuses in its own
  terms words them (`Prima.Manifest.Caps.words/1`,
  `Prima.Manifest.Needs.words/1`, `Prima.Manifest.Provides.words/1`);
  every other block's refusal is its sentence.
  """
  @spec words(failure()) :: String.t()
  def words({:invalid_caps, _detail} = failure), do: Caps.words(failure)
  def words({:invalid_needs, _detail} = failure), do: Needs.words(failure)
  def words({:invalid_provides, _detail} = failure), do: Provides.words(failure)
  def words({tag, sentence}) when is_failure(tag, sentence), do: sentence

  @doc """
  A manifest value a refusal names, by its shape and never a term's
  inspection, so a sentence stays a sentence: a string of at most
  #{@shown_bytes} bytes as itself in quotes, a longer one by its length,
  a number or a boolean as itself, and anything else by its kind. Every
  control or format character (`\\p{Cc}`, `\\p{Cf}`: a newline, a
  terminal escape, a direction override) reads as `?`, so the sentence is
  one line of text wherever it lands: a tool's reply, the CLI's output, a
  log line.

  It neither escapes markup, which Prism escapes where it renders a
  sentence, nor hides secrets: a short value is shown as it is. Keys and
  paths go through `key/1`.

      iex> Prima.Manifest.show("api.example.com")
      ~s("api.example.com")

      iex> Prima.Manifest.show("a\\nb")
      ~s("a?b")

      iex> Prima.Manifest.show(%{"a" => 1})
      "an object"
  """
  @spec show(term()) :: String.t()
  def show(value) when is_binary(value) and byte_size(value) <= @shown_bytes do
    if String.valid?(value), do: ~s("#{printable(value)}"), else: printable(value)
  end

  def show(value) when is_binary(value), do: "a string of #{String.length(value)} characters"
  def show(nil), do: "nothing"
  def show(value) when is_number(value) or is_boolean(value), do: to_string(value)
  def show(value) when is_list(value), do: "a list"
  def show(value) when is_map(value), do: "an object"
  def show(_value), do: "a value of another kind"

  @doc """
  A manifest key, or a segment of a path into a manifest, as a refusal
  names it: `show/1`'s rule without the quotes, since a key sits inside a
  dotted path; one longer than #{@shown_bytes} bytes reads as its length.

      iex> Prima.Manifest.key("setup")
      "setup"

      iex> Prima.Manifest.key("a\\e[0m")
      "a?[0m"
  """
  @spec key(term()) :: String.t()
  def key(key) when is_binary(key) and byte_size(key) <= @shown_bytes, do: printable(key)
  def key(key) when is_binary(key), do: "a key of #{String.length(key)} characters"
  def key(key) when is_integer(key), do: Integer.to_string(key)

  def key(key) when is_atom(key) and not is_nil(key) and not is_boolean(key),
    do: key(Atom.to_string(key))

  def key(other), do: show(other)

  # Every control and format character as `?`; text that is not UTF-8
  # reads as its length, since no character of it can be named.
  defp printable(text) do
    if String.valid?(text),
      do: String.replace(text, ~r/[\p{Cc}\p{Cf}]/u, "?"),
      else: "text of #{byte_size(text)} bytes that is not UTF-8"
  end

  @doc """
  An entry's manifest from its text, or the refusal a person reads for
  text that is no manifest: text that is not JSON, named by where it
  breaks and never by what it holds, or JSON that is no object. The one
  reading of a manifest's text for every ingress: a register, a publish,
  a pull's config blob and a write of the manifest file.
  """
  @spec parse(binary()) :: {:ok, map()} | {:error, {:invalid_manifest, String.t()}}
  def parse(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, manifest} when is_map(manifest) ->
        {:ok, manifest}

      {:ok, other} ->
        {:error, {:invalid_manifest, "it is #{json_kind(other)}, not an object; #{@one_object}"}}

      {:error, %Jason.DecodeError{position: position}} ->
        {:error,
         {:invalid_manifest,
          "it is not valid JSON: #{where_it_breaks(text, position)}; #{@one_object}"}}
    end
  end

  defp where_it_breaks(text, position) when position >= byte_size(text),
    do: "it ends before its JSON does"

  defp where_it_breaks(_text, position), do: "it breaks at byte #{position + 1}"

  defp json_kind(list) when is_list(list), do: "a JSON list"
  defp json_kind(text) when is_binary(text), do: "a JSON string"
  defp json_kind(number) when is_number(number), do: "a JSON number"
  defp json_kind(boolean) when is_boolean(boolean), do: "JSON true or false"
  defp json_kind(nil), do: "JSON null"

  @doc "The closed top-level manifest key roster (docs derive from this)."
  @spec known_keys() :: [String.t()]
  def known_keys, do: @known_keys

  @doc """
  The kind a manifest's blocks declare: `"t"`, a tincture, for one with a
  `tincture` block; `"agent"`, an agent's projected consent shape, for
  one with an `agent` block; `"r"`, a reagent, otherwise. A reference's
  letter (`Prima.EntryRef`) must be the kind its manifest declares,
  and a manifest with both blocks declares none (`validate/2` refuses
  it), answered `:error`.

      iex> Prima.Manifest.kind(%{"tincture" => %{}})
      {:ok, "t"}

      iex> Prima.Manifest.kind(%{"caps" => %{}})
      {:ok, "r"}
  """
  @spec kind(map()) :: {:ok, String.t()} | :error
  def kind(%{"tincture" => _, "agent" => _}), do: :error
  def kind(%{"tincture" => _}), do: {:ok, "t"}
  def kind(%{"agent" => _}), do: {:ok, "agent"}
  def kind(manifest) when is_map(manifest), do: {:ok, "r"}

  @doc """
  Whether a manifest names a dependency: a non-empty `dependencies.static`
  as `Prima.Manifest.Dependencies` reads it. A `dependencies.dynamic`
  block names no dependency, since a reagent it reaches holds no
  authority and is neither pulled nor consented; a block that does not
  read names none. The one reading of the fact, for every reader.
  """
  @spec declares_dependencies?(term()) :: boolean()
  def declares_dependencies?(manifest) when is_map(manifest),
    do: match?({:ok, [_ | _]}, Prima.Manifest.Dependencies.from_manifest(manifest))

  def declares_dependencies?(_manifest), do: false

  @doc """
  Whether a manifest names a catalog tool: a non-empty `caps.tools` as
  `Prima.Manifest.Caps` reads it. A block that does not read names none.
  The one reading of the fact, for every reader.
  """
  @spec declares_tools?(term()) :: boolean()
  def declares_tools?(manifest) when is_map(manifest) do
    case Caps.from_manifest(manifest, fn _path -> true end) do
      %{tools: tools} -> tools != []
      nil -> false
    end
  end

  def declares_tools?(_manifest), do: false

  @doc """
  Validate a decoded manifest at a write boundary — the ONE manifest
  validator, called by every ingress (directory registration,
  `publish_bytes`, tincture publish, a write to an entry's manifest
  file; OCI store lands through those). `storage_path_ok?` decides
  whether a `caps.storage.paths` entry names a guest scope.

  The refusals, in order; the first one found is the answer:

      * unknown top-level keys;
      * malformed `needs` or `caps` blocks;
      * a malformed `tincture` block;
      * a malformed `results` block (`Prima.Manifest.Results.validate/1`),
        which any reagent may carry;
      * a malformed `examples` or `agent` block;
      * a malformed `asks` block, or one on a manifest that is not a
        reagent's (`Prima.Manifest.Asks.validate/1`);
      * a malformed `embeds` block — more than
        `Prima.Manifest.Embeds.max/0` libraries among it, or a pin of the
        reagent's own reference — or one on a manifest that is not a
        reagent's (`Prima.Manifest.Embeds.validate/2`);
      * a malformed `dependencies` block, which feeds activation-graph and
        release-digest validation;
      * a malformed `provides` block, or one naming a dependency
        `dependencies.static` does not. Whether that dependency declares
        the need it provides for is the registry's check at publish, since
        the dependency's manifest is not knowable here.

  A value that is not a map declares nothing and passes; decoding is
  `decode_strict/1`'s.

  ## Options

    * `:reference` — the entry's own pinned reference, as the caller
      that registers or publishes it knows it, which the `embeds` block
      is held to; without it, the reference the manifest declares by its
      `publisher`, `name` and `version`, when it names all three
      (`Prima.Manifest.Embeds.validate/1`).
  """
  @spec validate(term(), Caps.storage_path_check(), keyword()) :: :ok | {:error, error()}
  def validate(manifest, storage_path_ok?, opts \\ [])

  def validate(manifest, storage_path_ok?, opts)
      when is_map(manifest) and is_function(storage_path_ok?, 1) and is_list(opts) do
    with :ok <- reject_unknown_keys(manifest),
         :ok <- one_kind(manifest),
         :ok <- Needs.validate(manifest),
         :ok <- Caps.validate(manifest, storage_path_ok?),
         :ok <- validate_tincture_block(manifest),
         :ok <- validate_results_block(manifest),
         :ok <- validate_examples_block(manifest),
         :ok <- validate_agent_block(manifest),
         :ok <- Asks.validate(manifest),
         :ok <- validate_embeds_block(manifest, opts),
         :ok <- validate_dependencies_block(manifest),
         :ok <- Provides.validate(manifest) do
      :ok
    else
      {:error, {tag, detail}} -> {:error, {:invalid_manifest, [{tag, detail}]}}
    end
  end

  def validate(_manifest, storage_path_ok?, opts)
      when is_function(storage_path_ok?, 1) and is_list(opts),
      do: :ok

  defp validate_embeds_block(manifest, opts) do
    case Keyword.fetch(opts, :reference) do
      {:ok, reference} -> Embeds.validate(manifest, reference)
      :error -> Embeds.validate(manifest)
    end
  end

  @doc """
  Whether a `tincture.connect` entry is a bare domain with an optional
  `*.` prefix — the grammar the served page's CSP `connect-src` is built
  from. Rejects a wildcard without a domain, IP addresses, paths, ports,
  schemes, and characters outside the domain grammar.
  """
  @spec valid_connect_domain?(term()) :: boolean()
  def valid_connect_domain?(domain) when is_binary(domain) do
    base = String.replace_prefix(domain, "*.", "")

    cond do
      domain == "*" -> false
      String.contains?(domain, "/") -> false
      String.contains?(domain, ":") -> false
      String.contains?(domain, " ") -> false
      not Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9.-]+\.[a-zA-Z]{2,}\z/, base) -> false
      true -> true
    end
  end

  def valid_connect_domain?(_), do: false

  @doc """
  A manifest value as a map: nil is the empty manifest, a map is itself,
  and JSON text is its decoded object. Anything else, text that is not a
  JSON object among it, is `{:error, :malformed_manifest}`.

  Registration never accepts a manifest it cannot parse, since a
  malformed manifest would register an entry with no declared
  capabilities and skip all manifest validation; a stored manifest that
  does not decode is damage, and every reader refuses it as such rather
  than read it as declaring nothing.
  """
  @spec decode_strict(nil | map() | binary()) :: {:ok, map()} | {:error, :malformed_manifest}
  def decode_strict(nil), do: {:ok, %{}}
  def decode_strict(manifest) when is_map(manifest), do: {:ok, manifest}

  def decode_strict(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :malformed_manifest}
    end
  end

  def decode_strict(_), do: {:error, :malformed_manifest}

  defp reject_unknown_keys(manifest) do
    case manifest |> Map.keys() |> Enum.filter(&(is_binary(&1) and &1 not in @known_keys)) do
      [] ->
        :ok

      [one] ->
        {:error,
         {:unknown_manifest_keys,
          "#{key(one)} is no manifest key; remove it, or use one of #{Enum.join(@known_keys, ", ")}"}}

      keys ->
        {:error,
         {:unknown_manifest_keys,
          "#{Enum.map_join(Enum.sort(keys), ", ", &key/1)} are no manifest keys; remove them, or use one " <>
            "of #{Enum.join(@known_keys, ", ")}"}}
    end
  end

  # The shape of what each function answers. Any reagent may declare it; a
  # feed's binding is what reads it.
  defp validate_results_block(%{"results" => block}) do
    case Results.validate(block) do
      {:ok, _shapes} -> :ok
      {:error, {:invalid_results, _sentence}} = refusal -> refusal
    end
  end

  defp validate_results_block(_manifest), do: :ok

  defp one_kind(manifest) do
    case kind(manifest) do
      {:ok, _kind} ->
        :ok

      :error ->
        {:error,
         {:invalid_kind,
          "it declares both a tincture block and an agent block; keep the tincture block " <>
            "for a tincture, or the agent block for an agent"}}
    end
  end

  # Examples are keyed by a function's canonical name
  # (`Prima.TinctureWire.function_name?/1`), each a list of objects whose
  # `args` is the function's arguments as a JSON caller sends them.
  defp validate_examples_block(%{"examples" => examples}) when is_map(examples) do
    case Enum.find(Enum.sort(examples), &(not example_entry?(&1))) do
      nil ->
        :ok

      {name, _list} ->
        {:error,
         {:invalid_examples,
          "examples.#{key(name)} must be a function's name keying at most #{@max_examples} " <>
            "objects, each with its args as an object"}}
    end
  end

  defp validate_examples_block(%{"examples" => _other}) do
    {:error, {:invalid_examples, "examples must be an object of function names to examples"}}
  end

  defp validate_examples_block(_manifest), do: :ok

  defp example_entry?({name, list}) do
    Prima.TinctureWire.function_name?(name) and is_list(list) and length(list) <= @max_examples and
      Enum.all?(list, &match?(%{"args" => %{}}, &1))
  end

  # The `agent` block is the projected consent shape of an Aqua agent: its
  # brain and model; its tools are its caps.
  defp validate_agent_block(%{"agent" => agent}), do: validate_agent_value(agent)
  defp validate_agent_block(_), do: :ok

  defp validate_agent_value(agent) when is_map(agent) do
    extras =
      agent
      |> Map.keys()
      |> Enum.filter(&(is_binary(&1) and &1 not in ~w(brain model)))

    cond do
      extras != [] ->
        {:error,
         {:invalid_agent,
          "agent has no key #{Enum.map_join(Enum.sort(extras), ", ", &key/1)}; its keys are brain and model"}}

      not valid_agent_brain?(agent["brain"]) ->
        {:error, {:invalid_agent, "agent.brain must be a reagent's reference at its name"}}

      not valid_agent_model?(agent["model"]) ->
        {:error, {:invalid_agent, "agent.model must be a non-empty string"}}

      true ->
        :ok
    end
  end

  defp validate_agent_value(_other) do
    {:error, {:invalid_agent, "agent must be an object"}}
  end

  defp valid_agent_brain?(nil), do: true

  defp valid_agent_brain?(ref) when is_binary(ref) and ref != "" do
    match?({:ok, %{kind: "r", version: nil}}, Prima.EntryRef.normalize_flexible(ref))
  end

  defp valid_agent_brain?(_), do: false

  defp valid_agent_model?(nil), do: true
  defp valid_agent_model?(model) when is_binary(model) and model != "", do: true
  defp valid_agent_model?(_), do: false

  # The tincture block is presentation metadata, one capability grant —
  # `connect` feeds the served page's CSP connect-src — and the frame
  # declaration (`Prima.Manifest.Tincture`). Shapes are enforced for the
  # keys the system reads (unknown extras stay open — the rest of the block
  # is descriptive); connect entries are held to the same domain grammar the
  # CSP builder applies, so a bad entry refuses at publish instead of
  # being dropped silently at serve time.
  defp validate_tincture_block(%{"tincture" => tincture} = manifest) when is_map(tincture) do
    connect = tincture["connect"]

    cond do
      not (is_nil(tincture["entry"]) or is_binary(tincture["entry"])) ->
        {:error, {:invalid_tincture, "tincture.entry must be a string"}}

      not (is_nil(connect) or is_list(connect)) ->
        {:error, {:invalid_tincture, "tincture.connect must be a list of domains"}}

      is_list(connect) and Enum.reject(connect, &valid_connect_domain?/1) != [] ->
        bad = connect |> Enum.reject(&valid_connect_domain?/1) |> Enum.map(&show/1)

        {:error,
         {:invalid_tincture,
          "tincture.connect names #{Enum.join(bad, ", ")}; each entry is a bare domain " <>
            "such as api.example.com or *.example.com, with no scheme, port, path, " <>
            "IP address or bare wildcard"}}

      not (is_nil(tincture["media"]) or is_map(tincture["media"])) ->
        {:error, {:invalid_tincture, "tincture.media must be an object"}}

      true ->
        declaration(manifest)
    end
  end

  defp validate_tincture_block(%{"tincture" => _other}) do
    {:error, {:invalid_tincture, "tincture must be an object"}}
  end

  defp validate_tincture_block(_), do: :ok

  # The frame, streams, actions and desktop blocks are held to their shapes
  # here, at every write; the rules over the names they use are the
  # Compendium's publish check.
  defp declaration(manifest) do
    case Tincture.from_manifest(manifest) do
      {:ok, _declaration} -> :ok
      {:error, _} = refusal -> refusal
    end
  end

  # Dependencies drive the activation graph and are one of the three
  # release-digest blocks — a malformed value must refuse at the one
  # validator, not surface later as a per-caller parse error. `static` is
  # the resolvable list; `dynamic` is a free-form discovery descriptor
  # (only its presence is read), so only its container shape is held.
  defp validate_dependencies_block(%{"dependencies" => deps} = manifest) when is_map(deps) do
    with :ok <- static_deps(manifest) do
      case deps["dynamic"] do
        nil ->
          :ok

        dynamic when is_map(dynamic) or is_list(dynamic) ->
          :ok

        _other ->
          {:error, {:invalid_dependencies, "dependencies.dynamic must be an object or list"}}
      end
    end
  end

  defp validate_dependencies_block(%{"dependencies" => _other}) do
    {:error, {:invalid_dependencies, "dependencies must be an object"}}
  end

  defp validate_dependencies_block(_), do: :ok

  # `static` is read by the one parse its readers share
  # (`Prima.Manifest.Dependencies`), so a ref the activation cannot name
  # is refused here, at the write, in that parse's sentence.
  defp static_deps(manifest) do
    case Prima.Manifest.Dependencies.from_manifest(manifest) do
      {:ok, _static} -> :ok
      {:error, sentence} -> {:error, {:invalid_dependencies, sentence}}
    end
  end
end
