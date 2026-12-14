# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Provider do
  @moduledoc """
  Behaviour for built-in operation providers.

  Providers declare actions with `Prima.Operation` and return tools
  materialized by `Prima.Operation.tool/2`. Arguments, discovery schemas
  and access/effect annotations derive from those declarations. The host
  catalog performs contextual authorization before invoking `handle/3`.

  What `handle/3` receives is declared by the provider (`c:context_kind/0`):
  the caller's authenticated domain context by default, or the actor the
  gate projects from it once the call is authorized. The context is opaque
  at this shared boundary. This behaviour contains no running catalog or
  infrastructure dependency.

  A provider that serves MCP resources advertises them with
  `c:resources/0` and `c:resource_templates/0`; each advertised scheme is
  read through the one operation that declares it in `resource_schemes`
  (`Prima.Operation`).

  A provider that offers streams declares them beside its operations with
  `c:streams/0` (`Prima.Provider.Stream`): a stream is continuous data a
  gate-admitted grant opens (`Prima.StreamGrant`), riding one `Cyfr.Bus`
  topic, and never an operation of its own.

  Handlers return `{:ok, result}` or `{:error, reason}`. List results use a
  plural resource key with optional count or pagination metadata; single
  reads return the record, and mutations return their resulting state.
  """

  defmodule Stream do
    @moduledoc """
    One stream a provider offers (`c:Prima.Provider.streams/0`), declared
    where its operations are.

      * `name` — two or more dotted lowercase identifiers
        (`executions.deltas`), the name a tincture declares and opens it by
        (`Prima.Manifest.Tincture`).
      * `topic` — the `Cyfr.Bus` roster key of the topic it rides; the host
        checks at boot that the roster declares it.
      * `projection` — the payload fields a grant forwards to its holder, and
        nothing else of the topic's payload.
      * `subject` — the grammar a subject must match, as the source of an
        anchored regular expression, or `nil` for a stream that takes no
        subject.
      * `bind` — `nil`; `:holder` for a stream whose subject is the
        grant holder's own user id: the gate supplies it and refuses any
        other, so what rides one person's topic reaches no other person's
        grant; or `:thread` for a stream whose subject is the thread the
        caller's frame opening is bound to (`Sanctum.Context`'s
        `frame_thread`): the gate supplies it, refuses any other, and
        refuses a caller whose frame is bound to no thread or that came
        from no frame; or `:frame` for a stream whose subject is the scope
        of the caller's frame (its thread, the shelf or its tincture): the
        gate supplies it as it supplies a thread-bound stream's. A bound
        stream has a subject grammar, which the holder's id, the thread or
        the scope must also match.
      * `deadline_bound` — the longest a grant on it lives, in seconds; a
        grant's own deadline is never later.
      * `shape` — `nil`, or the normalized `Prima.Canvas.Shape` of its
        payload, which makes the stream canvas-readable: an `object` whose
        field names are exactly the projection's.
      * `reads` — what the stream reads, in one plain line a person can
        judge on a grant ("reads your runs: …"), which the grant sheet
        draws beside the stream's name. A stream with a shape carries one;
        a stream with none needs none.
      * `refresh` — `nil`, or `{module, function}`, called with the context
        and the subject and answering `{:ok, [payload]}`, or
        `{:ok, [payload], %{revision: n}}` for a picture that carries its
        own revision, an empty one's included (`frame.state`): the current
        state a subscriber is handed before the live events.
      * `filter` — `nil`, or a projected field whose value must equal the
        grant's subject for a payload to be delivered, for a stream whose
        subject selects payloads on one exact topic rather than naming the
        topic. A filtering stream has a subject grammar.

    A canvas-readable stream carries the delivery contract
    (`Compendium.Canvas.catalog/1`): its shape declares `revision`, a
    whole number, and `at`, a time, neither nullable, and it declares
    three more fields, each `nil` on any other stream:

      * `key` — the projected field naming one item, or `nil` for a
        stream whose one item is the stream itself;
      * `removal` — the value of the payload's `kind` enum an item that
        leaves is announced with, or `nil` for a stream whose items never
        leave;
      * `reread` — the values of the payload's `kind` enum whose change
        says only that the picture moved, which the deliverer answers
        with a fresh picture rather than the change, `[]` for none;
      * `stale_after` — the seconds past which a delivered picture with no
        fresh one is stale; its deliverer reads it again before then.
    """

    @type bind :: :holder | :thread | :frame | nil

    @typedoc "What a stream's refresh answers: the picture's items, and perhaps its revision."
    @type refreshed ::
            {:ok, [map()]} | {:ok, [map()], %{revision: non_neg_integer()}} | {:error, term()}

    @type t :: %__MODULE__{
            name: String.t(),
            topic: atom(),
            projection: [String.t()],
            subject: String.t() | nil,
            bind: bind(),
            deadline_bound: pos_integer(),
            shape: Prima.Canvas.Shape.t() | nil,
            reads: String.t() | nil,
            refresh: {module(), atom()} | nil,
            filter: String.t() | nil,
            key: String.t() | nil,
            removal: String.t() | nil,
            reread: [String.t()],
            stale_after: pos_integer() | nil
          }

    @enforce_keys [:name, :topic, :projection, :deadline_bound]
    defstruct [
      :name,
      :topic,
      :projection,
      :deadline_bound,
      subject: nil,
      bind: nil,
      shape: nil,
      reads: nil,
      refresh: nil,
      filter: nil,
      key: nil,
      removal: nil,
      reread: [],
      stale_after: nil
    ]

    @field ~r/\A[a-z][a-z0-9_]{0,62}\z/

    # The delivery fields of a canvas-readable stream's payload, as its
    # normalized shape spells them.
    @revision %{"type" => "integer", "nullable" => false}
    @at %{"type" => "time", "nullable" => false}
    @delivery_fields ["revision", "at"]

    @doc """
    Whether `stream` is a well-formed declaration: a stream name, an atom
    topic, a non-empty list of distinct field names, a subject grammar that
    compiles and is anchored at both ends (or none), a binding of `nil`,
    `:holder`, `:thread` or `:frame` (a bound stream with a grammar), a positive bound,
    a `shape`, `refresh` and `filter` each `nil` or as `t:t/0` describes,
    `reads` one non-blank line, holding none of `Prima.Card.line_breaks/0`,
    on a stream with a shape and `nil` or such a line on any other, and the
    delivery contract's `key`, `removal`, `reread` and `stale_after` as the
    moduledoc gives them: on a stream with a shape, a
    `revision` and an `at` in it and a `stale_after`, and on any other
    none of them.
    A struct missing any field is not one.
    """
    @spec valid?(term()) :: boolean()
    def valid?(%__MODULE__{
          name: name,
          topic: topic,
          projection: projection,
          subject: subject,
          bind: bind,
          deadline_bound: deadline_bound,
          shape: shape,
          reads: reads,
          refresh: refresh,
          filter: filter,
          key: key,
          removal: removal,
          reread: reread,
          stale_after: stale_after
        }) do
      Prima.Manifest.Tincture.stream_name?(name) and is_atom(topic) and
        topic not in [nil, true, false] and
        projection?(projection) and subject_grammar?(subject) and
        bind?(bind, subject) and
        is_integer(deadline_bound) and deadline_bound > 0 and
        shape?(shape, projection) and reads?(reads, shape) and refresh?(refresh) and
        filter?(filter, projection, subject) and
        delivery?(shape, projection, key, {removal, reread}, stale_after)
    end

    # Every field is matched above before any is read: a key error's report
    # would print the struct.
    def valid?(_other), do: false

    @doc """
    The payload fields every canvas-readable stream carries beside its own,
    `revision` and `at` (`Compendium.Canvas.catalog/1`), each in its
    projection.
    """
    @spec delivery_fields() :: [String.t()]
    def delivery_fields, do: @delivery_fields

    @doc """
    A normalized `object` shape with the delivery fields added, each
    required: `revision`, a whole number, and `at`, a time. A shape that
    holds them already answers as it was.
    """
    @spec delivered(Prima.Canvas.Shape.t()) :: Prima.Canvas.Shape.t()
    def delivered(%{"type" => "object", "fields" => fields, "required" => required} = shape)
        when is_map(fields) and is_list(required) do
      %{
        shape
        | "fields" => Map.merge(fields, %{"revision" => @revision, "at" => @at}),
          "required" => Enum.sort(Enum.uniq(required ++ @delivery_fields))
      }
    end

    @doc """
    A canvas-readable payload's `fields` (atom-keyed) with the delivery
    fields stamped: `at`, the one the fields carry or else `at`, and
    `revision`, the one they carry or else that time in microseconds. A
    refresh hands in the time its read began, so no item it reads outranks
    a change committed after the read; a live change, built after its
    commit, the time it is built.
    """
    @spec stamped(map() | keyword(), DateTime.t()) :: map()
    def stamped(fields, %DateTime{} = at) do
      fields = Map.new(fields)
      at = Map.get(fields, :at) || at
      Map.merge(fields, %{at: at, revision: Map.get(fields, :revision) || revision(at)})
    end

    @doc "A change's time as its revision: microseconds since the epoch."
    @spec revision(DateTime.t()) :: non_neg_integer()
    def revision(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

    @doc """
    Whether the gate supplies the stream's subject: its grant holder's own
    user id (`bind: :holder`), the thread of the caller's frame opening
    (`bind: :thread`) or its frame's scope (`bind: :frame`).
    """
    @spec bound?(t()) :: boolean()
    def bound?(%__MODULE__{bind: bind}) when bind in [:holder, :thread, :frame], do: true
    def bound?(%__MODULE__{}), do: false

    # A clause error's report would print the argument.
    def bound?(_other), do: raise(ArgumentError, "expected a Prima.Provider.Stream")

    @doc """
    Whether the stream admits `subject`: `nil` for a stream that takes none,
    or a string its grammar matches whole.
    """
    @spec admits?(t(), String.t() | nil) :: boolean()
    def admits?(%__MODULE__{subject: nil}, subject), do: is_nil(subject)

    def admits?(%__MODULE__{subject: grammar}, subject) when is_binary(subject) do
      case Regex.compile(grammar) do
        {:ok, regex} -> Regex.match?(regex, subject)
        {:error, _} -> false
      end
    end

    def admits?(%__MODULE__{}, _subject), do: false
    def admits?(_other, _subject), do: raise(ArgumentError, "expected a Prima.Provider.Stream")

    defp bind?(nil, _subject), do: true
    defp bind?(bind, subject) when bind in [:holder, :thread, :frame], do: is_binary(subject)
    defp bind?(_bind, _subject), do: false

    # Proper before it is walked: an improper tail would fail the walk with
    # a report that prints it.
    defp projection?(fields) when is_list(fields) and fields != [],
      do:
        not List.improper?(fields) and
          Enum.all?(fields, &(is_binary(&1) and Regex.match?(@field, &1))) and
          Enum.uniq(fields) == fields

    defp projection?(_fields), do: false

    # Normalized already, so the declaration is the shape a canvas is
    # promised, and its fields are exactly the payload a grant forwards.
    defp shape?(nil, _projection), do: true

    defp shape?(%{"type" => "object", "fields" => fields} = shape, projection)
         when is_map(fields) and is_list(projection) do
      Prima.Canvas.Shape.validate(shape) == {:ok, shape} and
        Enum.sort(Map.keys(fields)) == Enum.sort(projection)
    end

    defp shape?(_shape, _projection), do: false

    # A canvas-readable stream says what it reads, in one line the grant
    # sheet draws on the stream's row.
    defp reads?(nil, shape), do: is_nil(shape)

    defp reads?(reads, _shape) when is_binary(reads),
      do:
        String.valid?(reads) and String.trim(reads) != "" and
          not String.contains?(reads, Prima.Card.line_breaks())

    defp reads?(_reads, _shape), do: false

    # As for `topic`, `nil` and the booleans are atoms that name nothing.
    defp refresh?(nil), do: true

    defp refresh?({module, function}) when is_atom(module) and is_atom(function),
      do: module not in [nil, true, false] and function not in [nil, true, false]

    defp refresh?(_refresh), do: false

    defp filter?(nil, _projection, _subject), do: true

    defp filter?(field, projection, subject) when is_binary(field) and is_list(projection),
      do: field in projection and is_binary(subject)

    defp filter?(_field, _projection, _subject), do: false

    # The delivery contract a canvas-readable stream carries: an ordered,
    # timed change per item, a key among its fields, a removal among its
    # kinds, and a bound on how long a picture stands. A stream without a
    # shape declares none of it.

    defp delivery?(nil, _projection, key, {removal, reread}, stale_after),
      do: is_nil(key) and is_nil(removal) and reread == [] and is_nil(stale_after)

    defp delivery?(
           %{"fields" => fields, "required" => required},
           projection,
           key,
           {removal, reread},
           stale_after
         )
         when is_map(fields) and is_list(required) do
      kinds = kinds(fields)

      Map.get(fields, "revision") == @revision and Map.get(fields, "at") == @at and
        "revision" in required and "at" in required and
        (is_nil(key) or (is_binary(key) and key in projection)) and
        (is_nil(removal) or removal in kinds) and
        reread?(reread, kinds) and
        is_integer(stale_after) and stale_after > 0
    end

    defp delivery?(_shape, _projection, _key, _leaving, _stale_after), do: false

    # The values the payload's `kind` enum takes, none for a shape without one.
    defp kinds(%{"kind" => %{"type" => "enum", "values" => values}}) when is_list(values),
      do: values

    defp kinds(_fields), do: []

    defp reread?(reread, kinds) when is_list(reread),
      do:
        not List.improper?(reread) and Enum.uniq(reread) == reread and
          Enum.all?(reread, &(is_binary(&1) and &1 in kinds))

    defp reread?(_reread, _kinds), do: false

    # Anchored at both ends, so a grammar cannot admit a subject by matching
    # a part of it.
    defp subject_grammar?(nil), do: true

    defp subject_grammar?(grammar) when is_binary(grammar) do
      String.starts_with?(grammar, "\\A") and String.ends_with?(grammar, "\\z") and
        match?({:ok, _}, Regex.compile(grammar))
    end

    defp subject_grammar?(_grammar), do: false
  end

  @type icon :: %{
          required(:src) => String.t(),
          required(:mimeType) => String.t(),
          optional(:sizes) => [String.t()]
        }

  @type action_kind :: :read | :write | :execute | :destructive | :external

  @typedoc """
  Which authorization plane an action can be reached from.

  `:external` — reachable from an external ingress: an HTTP MCP call, the
  console, the CLI. Authorized by caller identity plus tenant policy.

  `:in_chain` — reachable from inside a running reagent. Authorized by the
  current authority's granted resources *and* the caller's identity, never
  by identity alone.

  Three things in this codebase are called a plane and none of them are the
  same: this axis, the `action_kind` value `:external` ("this action talks
  to the outside world"), and `Sanctum.Context`'s `plane` field
  (`:external | :guest`, tracking whether a context has entered a WASM
  closure). Read the qualifier, not the word.
  """
  @type plane :: :external | :in_chain

  @typedoc """
  Per-action access declaration — the gate, not a hint.

  The gate (`Sanctum.Gate.call_external/4`, `Sanctum.Gate.call_in_chain/5`)
  enforces these keys at dispatch and `Sanctum.Visibility` derives
  discovery from the same map, so what a caller is shown and what a
  caller may invoke cannot drift apart.

  - `:auth` — `:anonymous` serves uncredentialed callers (device flow,
    health); `:signed_in` serves anyone holding a live session, claimed or
    not (the registry bootstrap a first sign-in still has ahead of it:
    probe, claim, legal acceptance); the default `:required` needs a
    claimed, authenticated caller.
  - `:permission` — a `Sanctum.Atoms` permission atom, enforced through
    `Sanctum.Context.require_permission/3`. Absent means any
    authenticated caller.
  - `:consent` — the consent surface class (`Sanctum.Consent.Authz`):
    `:interactive` admits a signed-in session or a paired device at
    external dispatch and only a session's chain inside a running chain;
    `:staging` also admits API keys. The domain keeps its own finer Authz
    checks (the digest-pinned commit arm, conditional registration
    bindings) — dispatch applies the coarse class, the domain the exact
    one.
  - `:scope` — `:platform` admits only the server's operators
    (`Sanctum.Context.platform_admin`): the door verbs, and the one
    execution action that releases every athanor's slots. Everyone else is
    refused and does not see the action listed.
  """
  @type action_annotation :: %{
          required(:kind) => action_kind(),
          required(:planes) => [plane(), ...],
          optional(:auth) => :anonymous | :signed_in | :required,
          optional(:permission) => atom(),
          optional(:consent) => :interactive | :staging,
          optional(:scope) => :platform,
          # A read whose re-dispatch after an uncertain recovery is safe by
          # review: no effect beyond its answer. A recovered turn may
          # re-run only these; `kind: :read` alone says nothing about an
          # arbitrary endpoint. Refused by the boot audit on any other kind.
          optional(:recovery) => :replay_safe
        }

  @type tool_definition :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:operations) => [Prima.Operation.t(), ...],
          required(:input_schema) => map(),
          optional(:title) => String.t(),
          optional(:icons) => [icon()],
          # Derived from the operations' `answers` (`Prima.Operation.output_schema/1`).
          optional(:output_schema) => map(),
          required(:annotations) => map()
        }

  @type handle_result :: {:ok, term()} | {:error, term()}

  @typedoc """
  What a provider's `handle/3` is given as its second argument.

  `:context` — the caller's authenticated domain context, as the gate
  authorized it (the default). `:actor` — the `Prima.Actor` the gate
  projects from that context after authentication, consent, argument
  validation and lineage, and nothing else: no credential, no permission
  set, no session. A provider below the identity domain declares `:actor`.
  """
  @type context_kind :: :context | :actor

  @context_kinds [:context, :actor]

  @doc """
  Returns the service label used by `system.status` grouping and the call log's `routed_to`.
  """
  @callback service() :: String.t()

  @doc """
  Return tools materialized from operation declarations.

  Each definition retains its canonical `operations`; `input_schema` and
  `annotations` are derived views. Optional title, icons and output schema
  describe the tool. Contextual permission and ownership checks remain the
  responsibility of the catalog and domain handler.
  """
  @callback tools() :: [tool_definition()]

  @doc """
  Handle a tool call.

  Called when an MCP client invokes a tool. The context contains
  the authenticated user and permissions.

  Returns `{:ok, result}` on success or `{:error, reason}` on failure.
  """
  @callback handle(tool_name :: String.t(), ctx :: term(), args :: map()) ::
              handle_result()

  @doc """
  What `handle/3` receives: `:context` (the default when not exported) or
  `:actor`. Any other value refuses the catalog's boot.
  """
  @callback context_kind() :: context_kind()

  @doc """
  The concrete resources a provider advertises for MCP `resources/list`:
  maps with `:uri`, `:name` and optionally `:description` and `:mimeType`.
  """
  @callback resources() :: [map()]

  @doc """
  The RFC 6570 resource templates a provider advertises for MCP
  `resources/templates/list`: maps with `:uriTemplate`, `:name` and
  optionally `:description` and `:mimeType`.
  """
  @callback resource_templates() :: [map()]

  @doc """
  The health of the services a provider depends on, for `system.status`:
  service name to state (`"ok"`, `"disabled"`, `"unreachable"`, …).
  A degraded service is a state in the map, never a failed call.
  """
  @callback status() :: %{String.t() => String.t()}

  @doc """
  The streams a provider offers (`Prima.Provider.Stream`): `[]` when it
  exports none. Each names the `Cyfr.Bus` topic it rides, which the host
  checks exists at boot.
  """
  @callback streams() :: [Prima.Provider.Stream.t()]

  @optional_callbacks context_kind: 0, resources: 0, resource_templates: 0, status: 0, streams: 0

  @doc """
  A provider's declared `c:context_kind/0`: `:context` when it exports
  none. A value outside `:context | :actor` raises, so a provider that
  declares something the gate cannot honour is refused rather than handed
  a full context by default.
  """
  @spec context_kind(module()) :: context_kind()
  def context_kind(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :context_kind, 0) do
      case module.context_kind() do
        kind when kind in @context_kinds ->
          kind

        other ->
          raise ArgumentError,
                "#{inspect(module)}.context_kind/0 answered #{Prima.LoggerContext.shape(other)}; " <>
                  "a provider's handler input is :context or :actor"
      end
    else
      :context
    end
  end

  @doc """
  A provider's declared `c:streams/0`: `[]` when it exports none. A
  declaration that is not a list of well-formed `Prima.Provider.Stream`s
  with distinct names raises, so a provider that declares a stream the
  gate cannot honour is refused at boot rather than served.
  """
  @spec streams(module()) :: [Prima.Provider.Stream.t()]
  def streams(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :streams, 0) do
      declared = module.streams()

      # Proper before it is walked: an improper tail would fail the walk
      # with a report that prints it.
      cond do
        not (is_list(declared) and not List.improper?(declared) and
                 Enum.all?(declared, &Prima.Provider.Stream.valid?/1)) ->
          raise ArgumentError,
                "#{inspect(module)}.streams/0 answered #{Prima.LoggerContext.shape(declared)}; " <>
                  "a provider's streams are a list of well-formed %Prima.Provider.Stream{}"

        length(Enum.uniq_by(declared, & &1.name)) != length(declared) ->
          raise ArgumentError, "#{inspect(module)}.streams/0 declares a stream name twice"

        true ->
          declared
      end
    else
      []
    end
  end

  @doc """
  The stream `name` among `declared` (every provider's `streams/1`,
  concatenated), or `{:error, :undeclared_stream}` when no provider
  declares it.
  """
  @spec fetch_stream([Prima.Provider.Stream.t()], String.t()) ::
          {:ok, Prima.Provider.Stream.t()} | {:error, :undeclared_stream}
  def fetch_stream(declared, name) when is_list(declared) and is_binary(name) do
    case Enum.find(declared, &match?(%Prima.Provider.Stream{name: ^name}, &1)) do
      nil -> {:error, :undeclared_stream}
      stream -> {:ok, stream}
    end
  end

  @doc """
  The scheme an advertised resource URI or URI template names: the text
  before `://`, when there is some. The one reading of an advertised URI,
  shared by the catalog's boot audit and the resource adapter's lookup.
  """
  @spec resource_scheme(term()) :: {:ok, String.t()} | :error
  def resource_scheme(uri) when is_binary(uri) do
    case String.split(uri, "://", parts: 2) do
      [scheme, _rest] when scheme != "" -> {:ok, scheme}
      _ -> :error
    end
  end

  def resource_scheme(_uri), do: :error

  @doc """
  The canonical invalid-action refusal, derived from the tool's action
  enum so the prose can never drift from the schema it restates.
  """
  @spec invalid_action(String.t(), [String.t()]) :: String.t()
  def invalid_action(tool, enum) when is_list(enum) and enum != [] do
    "Invalid #{tool} action. Use: #{humanize_enum(enum)}"
  end

  @doc "The action names from a tool's derived discovery schema."
  @spec action_enum(map()) :: [String.t()] | nil
  def action_enum(definition) when is_map(definition),
    do: get_in(definition, [:input_schema, "properties", "action", "enum"])

  defp humanize_enum([one]), do: one
  defp humanize_enum([a, b]), do: "#{a} or #{b}"

  defp humanize_enum(enum) do
    {init, [last]} = Enum.split(enum, -1)
    Enum.join(init, ", ") <> ", or " <> last
  end
end
