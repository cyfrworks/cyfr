# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.EntryRef do
  @moduledoc """
  The reference grammar: how CYFR names an entry of the Compendium.

      kind:namespace.name[:version]

  The kind is one letter, and the only spelling: `r` for a reagent, `t`
  for a tincture (`kinds/0`). `r:alice.weather:1.2.0` is pinned,
  `t:alice.weather` names every version. There is no long form and no
  reference without its kind, and `s:` is reserved for scrolls and
  refused until scrolls are entries. A reagent and a tincture may share a
  name: the kind is part of the key.

  One reference names no entry: `agent:local.<name>`, a grant source
  (`source_kinds/0`), parses here because it is a node in the same
  consent graphs, at a name only. It is never registered or run.

  ## `namespace` here, `publisher` in paths and rows

  References use `namespace`; storage paths and entry rows use
  `publisher` for the same value (`Prima.EntryPath`).

  ## Namespace shapes

  | Shape     | Marker                | Example      |
  |-----------|-----------------------|--------------|
  | Publisher | contains `.` (≥1 dot) | `stripe.com` |
  | Personal  | bare (no dot)         | `alice`      |

  `@` is forbidden in any slug. Personal slugs follow GitHub-style naming
  (`^[a-z0-9]+(-[a-z0-9]+)*$`, 1–39 chars). Publisher slugs follow RFC 1035
  hostname rules (≤253 chars, labels 1–63, no IDN / IP / localhost / port).
  cyfr.run is the authority for namespace claims, reserved slugs such as
  `local` included; the check here is the shape alone.

  The parser takes the version after the last `:` and splits namespace
  from name at the last `.`, since a name has no dots and a publisher may
  have several (`r:stripe.com.api:0.1.0`).

  ## Validation

  - **Kind**: `r` or `t` (`agent` at a name only)
  - **Namespace**: publisher or personal shape (see above)
  - **Name**: lowercase alphanumeric + hyphens, 1–64 chars, cannot start/end with hyphen
  - **Version**: strict semver (`1.0.0`, `1.0.0-beta.1`, `1.0.0+build.1`)

  The shared vectors are `tests/fixtures/entry_refs.json`, which the
  CLI's copy of the grammar also reads.
  """

  @type kind :: String.t()

  @type t :: %__MODULE__{
          kind: kind(),
          namespace: String.t(),
          name: String.t(),
          version: String.t() | nil
        }

  defstruct [:kind, :namespace, :name, :version]

  @kinds ~w(r t)
  # Consent source kinds that name no entry: an agent ref
  # (`agent:local.<name>`, `Prima.AgentRef`) parses like an entry
  # reference and is a node in the same graphs, but it names no registry
  # row and never runs.
  @source_kinds ~w(agent)
  # Reserved for scrolls, and refused until scrolls are entries.
  @reserved_kinds ~w(s)

  # Anchored \A…\z, never ^…$: PCRE `$` also matches just before a final
  # newline, so "alice\n" passed every one of these — and they are the
  # cross-service SSOT called on untrimmed input (namespace corruption
  # defense, scaffold paths).
  @name_regex ~r/\A[a-z0-9][a-z0-9-]*[a-z0-9]\z/
  @single_char_name_regex ~r/\A[a-z0-9]\z/
  # Strict semver (semver.org): no leading zeros in the numeric parts or
  # in numeric prerelease identifiers — the SAME grammar `Version.parse/1`
  # (the ordering authority in Compendium.Semver) accepts. The looser
  # spelling admitted `1.0.0-01`, which registered fine and then sorted by
  # the byte-compare fallback instead of semver.
  @version_regex ~r/\A(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(\.(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?(\+[0-9a-zA-Z-]+(\.[0-9a-zA-Z-]+)*)?\z/

  # Personal slug: GitHub-style. 1–39 chars, lowercase alphanumeric with
  # single-hyphen separators; no leading/trailing/consecutive hyphens.
  # One unanchored source feeds both spellings: the server validator wraps
  # it in \A…\z, and the HTML `pattern` attribute (which anchors implicitly
  # and cannot parse \A/\z) takes it bare.
  @personal_source "[a-z0-9]+(-[a-z0-9]+)*"
  @personal_regex Regex.compile!("\\A#{@personal_source}\\z")
  @personal_max_length 39

  # Publisher label (single DNS label per RFC 1035): 1–63 chars, lowercase
  # alphanumeric + hyphens, cannot start/end with hyphen.
  @publisher_label_regex ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/
  @publisher_max_length 253

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Parse a reference into a `%EntryRef{}`. The kind is required, and
  is one letter.

      iex> Prima.EntryRef.parse("r:local.my-tool:1.0.0")
      {:ok, %Prima.EntryRef{kind: "r", namespace: "local", name: "my-tool", version: "1.0.0"}}

      iex> Prima.EntryRef.parse("t:stripe.com.widget")
      {:ok, %Prima.EntryRef{kind: "t", namespace: "stripe.com", name: "widget", version: nil}}

  A reference that names no kind is refused with one that parses: what was
  typed, as a reagent's, under `local` when it names no publisher.

      iex> Prima.EntryRef.parse("my-tool:1.0.0")
      {:error, "a reference begins with its kind: r: for a reagent, t: for a tincture (r:local.my-tool:1.0.0)"}

      iex> Prima.EntryRef.parse("reagent:local.my-tool:1.0.0")
      {:error, "reagent is not a kind: a reference begins with r: for a reagent or t: for a tincture (r:local.my-tool:1.0.0)"}
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(ref) when is_binary(ref) do
    trimmed = String.trim(ref)

    case String.split(trimmed, ":", parts: 2) do
      [""] ->
        {:error, "a reference cannot be empty"}

      [kind, rest] when kind in @kinds or kind in @source_kinds ->
        with {:ok, parsed} <- parse_ns_name(rest), do: {:ok, %{parsed | kind: kind}}

      [kind, _rest] when kind in @reserved_kinds ->
        {:error, "s: is reserved for scrolls, which are not entries yet"}

      [kind, rest] ->
        # "local.greeting:0.1.0", or a bare name and its version.
        if String.contains?(kind, ".") or Regex.match?(@version_regex, rest),
          do: kindless(trimmed),
          else: {:error, not_a_kind(kind, rest)}

      [_kindless] ->
        kindless(trimmed)
    end
  end

  def parse(_), do: {:error, "a reference must be a string"}

  defp kindless(ref) do
    ref = published(ref)
    {:error, "a reference begins with its kind: r: for a reagent, t: for a tincture (r:#{ref})"}
  end

  defp not_a_kind(kind, rest) do
    "#{kind} is not a kind: a reference begins with r: for a reagent " <>
      "or t: for a tincture (r:#{published(rest)})"
  end

  # What was typed after the kind, under `local`, where an athanor's own
  # entries are, when it names no publisher, so the example given parses.
  defp published(rest) do
    if rest |> String.split(":") |> hd() |> String.contains?("."),
      do: rest,
      else: "local." <> rest
  end

  @doc """
  A reference's canonical text.

      iex> Prima.EntryRef.to_string(%Prima.EntryRef{kind: "r", namespace: "local", name: "my-tool", version: "1.0.0"})
      "r:local.my-tool:1.0.0"

      iex> Prima.EntryRef.to_string(%Prima.EntryRef{kind: "t", namespace: "local", name: "my-tool", version: nil})
      "t:local.my-tool"
  """
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{kind: kind, namespace: ns, name: name, version: nil}),
    do: "#{kind}:#{ns}.#{name}"

  def to_string(%__MODULE__{kind: kind, namespace: ns, name: name, version: version}),
    do: "#{kind}:#{ns}.#{name}:#{version}"

  @doc """
  Build a reference from its parts.

      iex> Prima.EntryRef.build("t", "acme", "docs")
      "t:acme.docs"

      iex> Prima.EntryRef.build("r", "local", "fetch", "1.2.0")
      "r:local.fetch:1.2.0"
  """
  @spec build(kind(), String.t(), String.t(), String.t() | nil) :: String.t()
  def build(kind, namespace, name, version \\ nil) do
    __MODULE__.to_string(%__MODULE__{
      kind: kind,
      namespace: namespace,
      name: name,
      version: version
    })
  end

  @doc """
  A canvas's part of a fenced document's key: the bare lowercase hex
  SHA-256 of the canvas's versionless reference as `build/3` spells it,
  64 characters whatever the publisher, so a key that also holds a
  person's id fits its bound. Two publishers' canvases of one name have
  two keys.

      iex> Prima.EntryRef.canvas_key("local", "canvas") ==
      ...>   Prima.Digest.sha256_hex("t:local.canvas")
      true
  """
  @spec canvas_key(String.t(), String.t()) :: String.t()
  def canvas_key(publisher, name) when is_binary(publisher) and is_binary(name),
    do: Prima.Digest.sha256_hex(build("t", publisher, name))

  @doc """
  Parse and validate a reference whose version may be left out, which
  then names every version (`version: nil`), for a caller that resolves
  it. A versioned reference must name an entry kind; one at a name only
  may also name a grant source (`source_kinds/0`).

      iex> Prima.EntryRef.normalize_flexible("r:local.my-tool")
      {:ok, %Prima.EntryRef{kind: "r", namespace: "local", name: "my-tool", version: nil}}

      iex> Prima.EntryRef.normalize_flexible("local.my-tool:1.0.0")
      {:error, "a reference begins with its kind: r: for a reagent, t: for a tincture (r:local.my-tool:1.0.0)"}
  """
  @spec normalize_flexible(String.t()) :: {:ok, t()} | {:error, String.t()}
  def normalize_flexible(ref) when is_binary(ref) do
    case parse(ref) do
      {:ok, %__MODULE__{version: nil} = parsed} ->
        with :ok <- validate_namespace(parsed.namespace),
             :ok <- validate_name(parsed.name),
             do: {:ok, parsed}

      {:ok, parsed} ->
        with :ok <- validate_parsed(parsed), do: {:ok, parsed}

      {:error, _} = error ->
        error
    end
  end

  def normalize_flexible(_), do: {:error, "a reference must be a string"}

  @doc """
  A reference at its name, without a version: what name-level policy and
  standing answers are keyed by.

      iex> Prima.EntryRef.to_name_ref(%Prima.EntryRef{kind: "r", namespace: "local", name: "files", version: "1.0.0"})
      "r:local.files"

      iex> Prima.EntryRef.to_name_ref("r:local.files:1.0.0")
      {:ok, "r:local.files"}
  """
  @spec to_name_ref(t()) :: String.t()
  def to_name_ref(%__MODULE__{kind: kind, namespace: ns, name: name}), do: "#{kind}:#{ns}.#{name}"

  @spec to_name_ref(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def to_name_ref(ref_string) when is_binary(ref_string) do
    with {:ok, parsed} <- parse(ref_string), do: {:ok, to_name_ref(parsed)}
  end

  @doc """
  Validate a pinned reference: an entry kind, and every part, the version
  included.

      iex> Prima.EntryRef.validate("r:local.my-tool:1.0.0")
      :ok

      iex> Prima.EntryRef.validate("")
      {:error, "a reference cannot be empty"}
  """
  @spec validate(String.t()) :: :ok | {:error, String.t()}
  def validate(ref) when is_binary(ref) do
    with {:ok, parsed} <- parse(ref), do: validate_parsed(parsed)
  end

  def validate(_), do: {:error, "a reference must be a string"}

  @doc """
  Validate an entry kind, as a row or a manifest's reference carries it.

      iex> Prima.EntryRef.validate_kind("r")
      :ok

      iex> Prima.EntryRef.validate_kind("reagent")
      {:error, "an entry's kind is r for a reagent or t for a tincture, not reagent"}
  """
  @spec validate_kind(term()) :: :ok | {:error, String.t()}
  def validate_kind(kind) when kind in @kinds, do: :ok

  def validate_kind(kind),
    do:
      {:error,
       "an entry's kind is r for a reagent or t for a tincture, not #{inspect_kind(kind)}"}

  defp inspect_kind(kind) when is_binary(kind), do: kind
  defp inspect_kind(kind), do: inspect(kind)

  @doc """
  The entry kinds: `r`, a reagent, and `t`, a tincture.

      iex> Prima.EntryRef.kinds()
      ["r", "t"]
  """
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The kinds a reference may carry at a name only, beside the entry kinds:
  parsed and consented, never registered or run.

      iex> Prima.EntryRef.source_kinds()
      ["agent"]
  """
  @spec source_kinds() :: [String.t()]
  def source_kinds, do: @source_kinds

  @doc """
  Whether `text` is a reference's kind: an entry kind or a source kind.
  """
  @spec kind_prefix?(term()) :: boolean()
  def kind_prefix?(text), do: text in @kinds or text in @source_kinds

  # Parse "namespace.name:version" or "namespace.name": the version after
  # the last ':', then namespace and name at the last '.'.
  defp parse_ns_name(ref) do
    {ns_name, version} = split_version(ref)

    cond do
      # Leaving the version out already names every version; a literal
      # token would be a second spelling of the same request.
      version == "latest" ->
        {:error,
         "'latest' is not a version: leave the version out instead (e.g. r:local.my-tool)"}

      is_binary(version) and not Regex.match?(@version_regex, version) ->
        {:error, "version must be valid semver (e.g., 1.0.0)"}

      true ->
        case split_last(ns_name, ".") do
          {namespace, name} when namespace != "" and name != "" ->
            {:ok, %__MODULE__{namespace: namespace, name: name, version: version}}

          _ ->
            {:error,
             "a reference is kind:namespace.name[:version] " <>
               "(e.g. r:local.my-tool:1.0.0 or t:stripe.com.widget)"}
        end
    end
  end

  defp split_version(ref) do
    case split_last(ref, ":") do
      {ns_name, ""} -> {ns_name, nil}
      {ns_name, version} -> {ns_name, version}
    end
  end

  # Split a binary on the last occurrence of `sep`. Returns `{whole, ""}` if
  # `sep` is not present.
  defp split_last(str, sep) do
    case :binary.matches(str, sep) do
      [] ->
        {str, ""}

      matches ->
        {last_pos, len} = List.last(matches)
        before = binary_part(str, 0, last_pos)
        after_ = binary_part(str, last_pos + len, byte_size(str) - last_pos - len)
        {before, after_}
    end
  end

  # ============================================================================
  # Field Validators (single source of truth for all services)
  # ============================================================================

  defp validate_parsed(%__MODULE__{kind: kind, namespace: ns, name: name, version: version}) do
    with :ok <- validate_kind(kind),
         :ok <- validate_namespace(ns),
         :ok <- validate_name(name),
         do: validate_version(version)
  end

  @doc """
  Validate a namespace string by syntactic shape.

  Dispatches on syntactic shape:
  - Contains `.` → publisher (RFC 1035 hostname rules).
  - Bare (no dot) → personal (GitHub-style, 1–39 chars).

  `@` is rejected anywhere in the slug — personal slugs are bare, publishers
  use dots, and there is no `@alice` short form. cyfr.run is the authority
  for which bare slugs are reserved (e.g. `local`); validation here is
  shape-only.

  ## Examples

      iex> Prima.EntryRef.validate_namespace("local")
      :ok

      iex> Prima.EntryRef.validate_namespace("alice")
      :ok

      iex> Prima.EntryRef.validate_namespace("stripe.com")
      :ok

      iex> Prima.EntryRef.validate_namespace("@alice")
      {:error, "namespace must not contain '@' — personal slugs are bare (e.g. 'alice'); publishers require a dot (e.g. 'stripe.com')"}
  """
  @spec validate_namespace(String.t()) :: :ok | {:error, String.t()}
  def validate_namespace(ns) when is_binary(ns) do
    cond do
      ns == "" ->
        {:error, "namespace cannot be empty"}

      String.contains?(ns, "@") ->
        {:error,
         "namespace must not contain '@' — personal slugs are bare (e.g. 'alice'); " <>
           "publishers require a dot (e.g. 'stripe.com')"}

      String.contains?(ns, ".") ->
        validate_publisher_slug(ns)

      true ->
        validate_personal_slug(ns)
    end
  end

  def validate_namespace(_), do: {:error, "namespace must be a string"}

  @doc """
  The canonical personal-namespace slug regex (GitHub-style): lowercase
  alphanumerics with single-hyphen separators, no leading/trailing/consecutive
  hyphens. Length (1–39 bytes) is enforced separately — use
  `valid_personal_slug?/1` for the full rule.
  """
  def personal_slug_regex, do: @personal_regex

  @doc """
  The slug grammar for an HTML `pattern` attribute: the same source as
  `personal_slug_regex/0`, unanchored — the attribute anchors implicitly
  and a browser cannot parse `\\A`/`\\z`.
  """
  def personal_slug_html_pattern, do: @personal_source

  @doc """
  True when `slug` satisfies the full personal-namespace rule: 1–39 bytes and
  `personal_slug_regex/0`.
  """
  def valid_personal_slug?(slug) when is_binary(slug), do: validate_personal_slug(slug) == :ok
  def valid_personal_slug?(_), do: false

  defp validate_personal_slug(ns) do
    cond do
      byte_size(ns) > @personal_max_length ->
        {:error,
         "personal namespace must be at most #{@personal_max_length} characters (GitHub-style)"}

      not Regex.match?(@personal_regex, ns) ->
        {:error,
         "personal namespace must match /^[a-z0-9]+(-[a-z0-9]+)*$/ " <>
           "(lowercase letters, digits, single hyphens; no leading/trailing/consecutive hyphens)"}

      true ->
        :ok
    end
  end

  defp validate_publisher_slug(ns) do
    cond do
      byte_size(ns) > @publisher_max_length ->
        {:error,
         "publisher namespace must be at most #{@publisher_max_length} characters (RFC 1035)"}

      String.starts_with?(ns, ".") ->
        {:error, "publisher namespace must not have a leading dot"}

      String.ends_with?(ns, ".") ->
        {:error, "publisher namespace must not have a trailing dot"}

      String.contains?(ns, "..") ->
        {:error, "publisher namespace must not have empty labels"}

      String.contains?(ns, ":") ->
        {:error, "publisher namespace must not have a port suffix"}

      looks_like_ipv4?(ns) ->
        {:error, "publisher namespace must not be an IP address (use a DNS hostname)"}

      true ->
        validate_publisher_labels(ns)
    end
  end

  defp validate_publisher_labels(ns) do
    labels = String.split(ns, ".")

    bad_label =
      Enum.find(labels, fn label -> not Regex.match?(@publisher_label_regex, label) end)

    case bad_label do
      nil ->
        :ok

      label ->
        {:error,
         "invalid publisher label #{inspect(label)} in #{inspect(ns)} — " <>
           "must match RFC 1035 (1–63 chars, lowercase alphanumeric + hyphens, " <>
           "no leading/trailing hyphen). Use punycode for internationalized domains."}
    end
  end

  defp looks_like_ipv4?(ns) do
    case String.split(ns, ".") do
      parts when length(parts) == 4 ->
        Enum.all?(parts, fn p -> Regex.match?(~r/\A\d+\z/, p) end)

      _ ->
        false
    end
  end

  @doc """
  Validate a publisher string. Alias for `validate_namespace/1`.

  Publishers follow the same three-shape validation rules as namespaces
  (the semantic distinction — "this is the publishing side" — doesn't
  change the syntactic rules).

  ## Examples

      iex> Prima.EntryRef.validate_publisher("cyfr")
      :ok

      iex> Prima.EntryRef.validate_publisher("stripe.com")
      :ok
  """
  @spec validate_publisher(String.t()) :: :ok | {:error, String.t()}
  def validate_publisher(publisher), do: validate_namespace(publisher)

  @doc """
  Validate an entry name string.

  Names must be 1–64 lowercase alphanumeric characters with hyphens,
  not starting or ending with a hyphen.

  ## Examples

      iex> Prima.EntryRef.validate_name("my-tool")
      :ok

      iex> Prima.EntryRef.validate_name("MY_CAPS")
      {:error, "name must be lowercase alphanumeric with hyphens, cannot start/end with hyphen"}
  """
  @spec validate_name(term()) :: :ok | {:error, String.t()}
  def validate_name(name) when is_binary(name) do
    cond do
      byte_size(name) < 2 and not Regex.match?(@single_char_name_regex, name) ->
        {:error, "name must be at least 2 characters"}

      byte_size(name) > 64 ->
        {:error, "name must be at most 64 characters"}

      byte_size(name) == 1 ->
        if Regex.match?(@single_char_name_regex, name),
          do: :ok,
          else: {:error, "name must be lowercase alphanumeric"}

      not Regex.match?(@name_regex, name) ->
        {:error, "name must be lowercase alphanumeric with hyphens, cannot start/end with hyphen"}

      true ->
        :ok
    end
  end

  @doc """
  Validate a publisher + name pair in one call.

  Convenience for callers that validate both fields together (e.g.,
  `TinctureAccess`).
  """
  @spec validate_ref_parts(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate_ref_parts(publisher, name) do
    with :ok <- validate_publisher(publisher),
         :ok <- validate_name(name) do
      :ok
    end
  end

  @doc """
  Validate a version string.

  Must be valid semver (e.g., `1.0.0`, `1.0.0-beta.1`). `nil` is rejected
  (version is required for strict validation).

  ## Examples

      iex> Prima.EntryRef.validate_version("1.0.0")
      :ok

      iex> Prima.EntryRef.validate_version(nil)
      {:error, "version is required. Use an explicit semver version (e.g., 1.0.0)."}
  """
  @spec validate_version(term()) :: :ok | {:error, String.t()}
  def validate_version(nil) do
    {:error, "version is required. Use an explicit semver version (e.g., 1.0.0)."}
  end

  def validate_version(version) when is_binary(version) do
    if Regex.match?(@version_regex, version) do
      :ok
    else
      {:error, "version must be valid semver (e.g., 1.0.0)"}
    end
  end

  # Answers like validate_namespace/1 does — a validator's contract is to
  # answer, never to raise on the input shape it exists to check.
  def validate_version(_), do: {:error, "version must be a string"}

  defimpl String.Chars do
    def to_string(ref), do: Prima.EntryRef.to_string(ref)
  end
end
