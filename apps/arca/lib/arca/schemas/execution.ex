# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Execution do
  @moduledoc """
  One execution record: the complete lifecycle of a run, including its
  input and output payloads, WASI traces and host policy snapshot. Owned
  by the athanor. The facade is `Arca.Execution`.

  - `id` - Execution ID (exec_<uuid7>)
  - `request_id` - MCP request ID (req_<uuid7>) for cross-entity correlation
  - `reference` - the run's reference: a reagent's (`r:`), or the turn's
    agent or tool server's
  - `function` - the canonical name of the function a reagent's run calls
    (`Prima.Call`); nil for a turn or a tool call
  - `input_hash` - SHA256 hash of input JSON (for deduplication)
  - `user_id` - User who initiated the execution
  - `reference_digest` - the digest of what the row's reference names: a
    reagent's WebAssembly binary, or a tool server's configuration
  - `started_at` - When execution started
  - `completed_at` - When execution finished (nil if running)
  - `duration_ms` - Execution duration in milliseconds
  - `status` - running, completed, failed, or cancelled
  - `error_message` - Error message if failed
  - `error_class` - The refusal class of that error (`Prima.Refusal`)
  - `input` - JSON-encoded execution input
  - `output` - JSON-encoded execution output
  - `host_policy` - JSON-encoded host policy snapshot
  - `call_id` - The admission the run was started under
    (`Arca.DecisionLog`), nil when none recorded one
  - `caller` - Who started the root, as `Prima.Question.Caller`'s text;
    nil on a child, which reads its root's, and a root with none reads as
    `unknown`
  - `uncertain_posts` - The posts the runner's close named as uncertain,
    whose effect it cannot know (`Prima.Outcome`), a JSON list of
    `{"op", "key"}` written by the terminal write; nil for an end no
    runner reported
  """

  use Ecto.Schema
  import Ecto.Changeset

  # The execution lifecycle vocabulary is `Prima.ExecutionState`'s. A row
  # starts "running" and ends in exactly one of the terminal three.
  @statuses Prima.ExecutionState.statuses()
  @terminal_statuses Prima.ExecutionState.terminal_statuses()
  # What a row is: a reagent's run, a host loop's logical turn root, or an
  # outbound tool call.
  @turn "turn"
  @kinds ["reagent", @turn, "tool_call"]

  @type t :: %__MODULE__{}

  @doc "Every status an execution row can carry (`Prima.ExecutionState.statuses/0`)."
  def statuses, do: @statuses

  @doc """
  The statuses a finished execution can carry
  (`Prima.ExecutionState.terminal_statuses/0`).
  """
  def terminal_statuses, do: @terminal_statuses

  @doc "Every kind an execution row can carry."
  def kinds, do: @kinds

  @doc "The kind of a host loop's logical turn root."
  def turn, do: @turn

  @doc "The classes a failed row's error is kept under (`Prima.Refusal.classes/0`)."
  def error_classes, do: Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)

  @primary_key {:id, :string, autogenerate: false}
  @timestamps_opts []

  schema "executions" do
    field :reference, :string
    field :input_hash, :string
    field :user_id, :string
    field :athanor_id, :string
    field :request_id, :string
    field :function, :string
    field :reference_digest, :string
    field :started_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    field :duration_ms, :integer
    field :status, :string, default: "running"
    field :error_message, :string
    field :error_class, :string
    field :input, :string
    field :output, :string
    field :host_policy, :string
    field :parent_execution_id, :string
    # The key the parent's runner minted for this child (`Prima.HostAPI`
    # `t:child_key/0`): unique under the parent, so a retried admission is
    # answered with this row (`child_by_key/3`). Nil for a root.
    field :child_key, :string
    # The root of the run's tree: a root names itself, a child its root.
    field :root_execution_id, :string
    field :resolver_digest, :string
    field :activation_digest, :string
    field :activation_graph, :string
    # Which consent this execution rooted under: stamped by every root —
    # `run_root/5` and a `run_root_edge/5` tincture ingress alike — and nil
    # for a child row, which walks its parent's authority rather than
    # rooting one. The row is the SSOT: a caller that needs the turn's
    # authority again — a retry, an audit — reads it here instead of
    # re-deriving a selection that may since have become ambiguous.
    field :profile_id, :string
    # The consent revision the root's authority was loaded at, beside its
    # profile; nil for a child.
    field :consent_id, :string
    # What the row is: a `reagent`'s run, the logical `turn` root a host
    # loop holds without a guest, or an outbound `tool_call`. Only a
    # reagent's run names a function.
    field :kind, :string, default: "reagent"
    # The turn or schedule this execution belongs to.
    field :turn_id, :string
    field :schedule_id, :string
    # The attempt that owns the row (`Arca.ExecutionAttempts`): every
    # attempt-scoped write names it, and a successor moves it in the same
    # transaction that retires the predecessor.
    field :current_attempt, :string
    # The durable event counter: `Arca.ExecutionEvents` allocates a seq by
    # incrementing it inside the writer's transaction.
    field :event_seq, :integer, default: 0
    # The admission decision the run was started under
    # (`Arca.DecisionLog`): the calls its chain makes name it as their
    # parent call.
    field :call_id, :string
    # How the run started (`Prima.Origin`'s wire spelling): the admission
    # path names it for a root, and a child carries its parent's. It is
    # recorded on the row, not in the authority a runner receives
    # (`Prima.Authority`), which carries no origin.
    field :origin, :string
    # The ids of the threads whose posts the run holds
    # (`Arca.ThreadStorage.threads_text/1`): seeded at admission and only
    # ever grown.
    field :read_threads, :string, default: "[]"
    # Who started the root (`Prima.Question.Caller`'s text); nil on a child.
    field :caller, :string
    # The posts the runner's close named as uncertain, written with the
    # terminal row.
    field :uncertain_posts, :string
  end

  # Every column a start writes — the write path's half of the row shape,
  # exposed so the engine's record layer can pin its attrs against it.
  @start_fields [
    :id,
    :reference,
    :input_hash,
    :user_id,
    :athanor_id,
    :request_id,
    :function,
    :reference_digest,
    :started_at,
    :status,
    :input,
    :host_policy,
    :parent_execution_id,
    :child_key,
    :root_execution_id,
    :resolver_digest,
    :activation_digest,
    :activation_graph,
    :profile_id,
    :consent_id,
    :kind,
    :turn_id,
    :schedule_id,
    :current_attempt,
    :event_seq,
    :call_id,
    :origin,
    :read_threads,
    :caller
  ]

  @doc "The columns `start_changeset/1` casts, for the write path to pin against."
  def start_fields, do: @start_fields

  @doc """
  Creates a changeset for inserting a new execution record when starting.
  """
  def start_changeset(attrs) do
    %__MODULE__{}
    |> cast(wire_origin(attrs), @start_fields)
    |> validate_required([
      :id,
      :reference,
      :user_id,
      :athanor_id,
      :started_at,
      :status,
      :root_execution_id
    ])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:origin, Prima.Origin.spellings())
    |> validate_function()
    |> validate_child_key()
    |> validate_caller(attrs)
  end

  # A caller is stored as its text, and only a text that names one: `any`
  # is a standing answer's, never a run's. Read from what was handed in,
  # since the cast turns an empty text into none: only an absent caller is
  # absent (a child, or a root that recorded none), and a supplied one the
  # codec refuses, the empty text among them, is refused here, whichever
  # key form the attributes arrive in, as the cast takes either.
  defp validate_caller(changeset, attrs) do
    case Map.get(attrs, :caller, Map.get(attrs, "caller")) do
      nil ->
        changeset

      text ->
        case Prima.Question.Caller.decode(text) do
          {:ok, _caller} when is_binary(text) -> changeset
          _refused -> add_error(changeset, :caller, "names no caller")
        end
    end
  end

  # An origin arrives as a `Prima.Origin` atom or its wire spelling and is
  # stored as the spelling; anything else is left for the inclusion check
  # to refuse.
  defp wire_origin(%{origin: origin} = attrs) when is_atom(origin) and not is_nil(origin) do
    if Prima.Origin.origin?(origin),
      do: %{attrs | origin: Prima.Origin.to_wire(origin)},
      else: attrs
  end

  defp wire_origin(attrs), do: attrs

  # A child key is the wire's shape and belongs to a child: a root carries
  # none. The unique index decides the race between two admissions of one
  # key; `Arca.Execution` names its loss.
  defp validate_child_key(changeset) do
    case get_field(changeset, :child_key) do
      nil ->
        changeset

      key ->
        changeset
        |> validate_change(:child_key, fn :child_key, _key ->
          if Prima.HostAPI.valid_child_key?(key), do: [], else: [child_key: "is malformed"]
        end)
        |> validate_required([:parent_execution_id])
        |> unique_constraint(:child_key,
          name: :executions_athanor_id_parent_execution_id_child_key_index
        )
    end
  end

  # A reagent's run calls one function, named canonically
  # (`Prima.TinctureWire.function_name?/1`, the grammar `Prima.Call`
  # reads); a turn root and an outbound tool call call none.
  defp validate_function(changeset) do
    case get_field(changeset, :kind) do
      "reagent" ->
        changeset
        |> validate_required([:function])
        |> validate_change(:function, fn :function, function ->
          if Prima.TinctureWire.function_name?(function),
            do: [],
            else: [function: "is not a canonical function name"]
        end)

      _turn_or_tool_call ->
        validate_change(changeset, :function, fn :function, _function ->
          [function: "is named only by a reagent's run"]
        end)
    end
  end

  @doc """
  Creates a changeset for completing an execution.
  """
  def complete_changeset(execution, attrs) do
    execution
    |> cast(attrs, [
      :completed_at,
      :duration_ms,
      :status,
      :error_message,
      :error_class,
      :output,
      :uncertain_posts
    ])
    |> validate_required([:completed_at, :duration_ms, :status])
    |> validate_inclusion(:status, @terminal_statuses)
    |> validate_inclusion(:error_class, error_classes())
  end
end
