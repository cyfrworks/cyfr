# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Record do
  @moduledoc """
  Struct and storage for execution records.

  Execution records capture the complete state of a run for auditing,
  debugging, and forensic replay purposes: a reagent's run or an outbound
  tool call (`kind`).

  ## Storage

  Records are stored through `Arca.Execution` in the `executions` table.
  The crash-resilient pattern writes a "started"
  record BEFORE execution begins, and updates it with completion/failure
  data AFTER execution finishes.

  If an execution record exists with status "running" but no completion,
  the execution crashed or was interrupted.

  ## Usage

      # Create and write started record BEFORE execution
      record = Record.new(ctx, reference, input)
      {:ok, record} = Record.write_started(ctx, record, retention_class: class)

      # Execute...

      # On success: write completion
      record = Record.complete(record, output)
      {:ok, _read_threads} = Record.write_completed(record, retention_class: class)

      # On failure: write failure
      record = Record.fail(record, error)
      :ok = Record.write_failed(record)

  ## Correlation IDs

  All IDs use UUID v7 (RFC 9562) format for time-ordering:
  - `execution_id`: `exec_<uuid7>` - Generated for each execution
  - `request_id`: `req_<uuid7>` - From the ingress request's context (if available)
  - `call_id`: `call_<uuid7>` - The admission decision the run was started
    under (`Sanctum.Context`'s `call_id`), which the calls its chain makes
    name as their parent call; the record holds it in `admitted`
  """

  require Logger

  alias Sanctum.Context

  # Each stored execution status (`Prima.ExecutionState.statuses/0`) and
  # its atom, made at compile time so parsing a row never makes one.
  @status_atoms Map.new(Prima.ExecutionState.statuses(), &{&1, String.to_atom(&1)})

  @typedoc """
  A decoded JSON value. The `input`, `output` and `host_policy` columns hold
  whatever the execution produced, and a reagent's result is not required
  to be an object.
  """
  @type json :: map() | list() | String.t() | number() | boolean() | nil

  @typedoc """
  What a row is (`Arca.Schemas.Execution`): a reagent's run or an
  outbound tool call (`Opus.ToolServers.Proxy`).
  """
  @type kind :: String.t()

  @type t :: %__MODULE__{
          id: String.t(),
          instance: Prima.Instance.t(),
          request_id: String.t() | nil,
          admitted: admitted(),
          user_id: String.t(),
          athanor_id: String.t() | nil,
          reference: String.t(),
          resolved_from: String.t() | nil,
          function: String.t() | nil,
          reference_digest: String.t() | nil,
          input: json(),
          output: json(),
          status: :running | :completed | :failed | :cancelled,
          started_at: DateTime.t(),
          completed_at: DateTime.t() | nil,
          duration_ms: non_neg_integer() | nil,
          error: String.t() | nil,
          error_class: Prima.Refusal.class() | nil,
          host_policy: json(),
          parent_execution_id: String.t() | nil,
          child_key: String.t() | nil,
          root_execution_id: String.t() | nil,
          resolver_digest: String.t() | nil,
          activation_digest: String.t() | nil,
          activation_graph: String.t() | nil,
          attempt: String.t() | nil,
          kind: kind(),
          turn_id: String.t() | nil,
          schedule_id: String.t() | nil,
          visitor_id: String.t() | nil,
          uncertain_posts: [Prima.Outcome.post()] | nil,
          read_threads: [String.t()]
        }

  # One execution row, as its admission builds it and a read returns it.
  # What admission alone needs to write the row (its grant, its
  # reservation, its payloads' retention class and retained input) is
  # admission's (`write_started/3`), not the row's.
  #
  # One execution row, field for field, and `instance`, the CYFR whose file
  # holds it: no field is merged to stay under the struct-size check.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :id,
    # The CYFR whose file holds the row: the context's that admitted or
    # read it. Every write-back and event of the record acts there.
    :instance,
    :request_id,
    :user_id,
    :athanor_id,
    :reference,
    :resolved_from,
    # The canonical name of the function a reagent's run calls, from its
    # call document (`Prima.Call`); nil for a tool call.
    :function,
    :reference_digest,
    :input,
    :output,
    :status,
    :started_at,
    :completed_at,
    :duration_ms,
    :error,
    # The refusal class of `error` (`Prima.Refusal.classes/0`), kept with
    # it, so its cause is read without its sentence.
    :error_class,
    :host_policy,
    :parent_execution_id,
    # The key the parent's runner minted for this child (`Prima.HostAPI`
    # `t:child_key/0`), unique under the parent; nil for a root.
    :child_key,
    :root_execution_id,
    :resolver_digest,
    :activation_digest,
    :activation_graph,
    # The attempt that owns the row (`Arca.ExecutionAttempts`): minted with
    # the record, opened at admission, named by every later write.
    :attempt,
    # What the row is (`reagent | tool_call`) and the turn of Aqua's it
    # belongs to: the one a root names at its admission, copied into each
    # descendant's row at its own.
    :kind,
    :turn_id,
    # The schedule or feed this root runs for (`Opus.Schedules`), when
    # the scheduler fired it; nil otherwise.
    :schedule_id,
    # The person who visited the share a visit's root runs through
    # (`Opus.Tincture`); nil for any other run, and for every child.
    :visitor_id,
    # The posts a runner's close named uncertain (`Opus.Close.recording/2`),
    # which its terminal write records; nil for an end no runner reported.
    :uncertain_posts,
    # A root's seed, from what admitted it (`root_seed/1`); a child's is
    # its parent's read threads, read where it is admitted. On a record
    # read back, the row's read threads as that read found them.
    read_threads: [],
    # What the run was admitted under (`admitted/4`): the admission decision
    # (`call_id`, `Arca.DecisionLog`), what started it (`origin`,
    # `Prima.Origin`) and who (`caller`, `Prima.Question.Caller`), the last
    # two a root's alone, taken from what the record is made from.
    # `write_started/3` writes the row's origin and caller from it, one
    # derivation, and a read takes them back from the row; a child reads
    # its root's caller (`caller/1`).
    admitted: %{call_id: nil, origin: nil, caller: nil}
  ]

  @doc """
  Create a new execution record when starting execution.

  Options:
  - `:kind` - What the row is: `"reagent"`, the default.
  - `:turn_id` - The turn of Aqua's a root runs for.
  - `:aqua` - `true` for a root Aqua starts outside any turn: a brain's
    reads the console shows (`Aqua.Models`), whose caller is Aqua as a
    turn's model call's is.
  - `:read_threads` - A turn's run's seed: the read threads its turn
    holds, which only a root naming its turn takes.
  - `:function` - The function a reagent's run calls, its canonical name
    (`Prima.Call`); a reagent's row requires one and no other row has one.
  - `:execution_id` - The row's id, when its caller minted it.
  - `:parent_execution_id` - The parent run of a child.
  - `:child_key` - The key the parent's runner minted for this child, which
    the row carries so a repeated admission under it answers this child.
  - `:visitor_id` - The person a visit's root runs for, in its owner's
    athanor (`Opus.Tincture`); a child names none.

  A root's read threads are seeded from what admitted it: a launch's stamp
  (`:launch`, `%{read_threads}`, which `Opus.Admission` takes off the
  context `Aqua.Launch` builds alone), or, for a run a turn starts, the
  turn's read threads its host caller names with the turn
  (`:read_threads` beside `:turn_id`, `Opus.run_root/4`); any other root
  starts with none until it reads. A child's are its parent's.

  A root's caller (`Prima.Question.Caller`) is derived here, once, from
  what admitted it, and never from an argument a caller of the gate
  sends: the frame whose verified credential the context carries
  (`Sanctum.Context`'s `frame`), or the frame the shell made the person's
  call for, by a control, a feed's press or a request the person approved
  (its `frame_ref`, read from that frame's credential row); the tincture
  or webhook its ingress
  hands in (`:caller`, a `{:tincture, %{publisher, name}}` or
  `{:webhook, id}` alone, which `Opus.Tincture`, whose run's context is
  the tincture's own, and the webhook controller pass); Aqua, for a run
  a turn starts (`:turn_id`) or that Aqua starts outside one (`:aqua`),
  since toward CYFR the crew is one caller; the agent a launch's stamp
  names; the schedule or feed it fired for
  (`:schedule_id`); the
  key, or the paired device after its proof, on the context; or a
  person's own sign-in, on a page or the HTTP API. Where several apply
  the nearest wins (`Prima.Question.Caller.nearest/1`); none is
  `:unknown`. A child records none.
  """
  @spec new(Context.t(), String.t(), map(), keyword()) :: t()
  def new(%Context{} = ctx, reference, input, opts \\ []) do
    parent_execution_id = supplied!(opts, :parent_execution_id)
    id = supplied!(opts, :execution_id) || generate_id()
    # A root execution is its own root: one comparison answers "is this
    # row in my chain" without walking parents. A child's is its parent's,
    # which the store derives as it admits the row (`write_started/3`).
    root_execution_id = if is_nil(parent_execution_id), do: id

    %__MODULE__{
      id: id,
      instance: ctx.instance,
      request_id: ctx.request_id,
      admitted: admitted(ctx.call_id, ctx.origin, starter(ctx, opts), parent_execution_id),
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      reference: reference,
      function: Keyword.get(opts, :function),
      reference_digest: nil,
      input: input,
      output: nil,
      status: :running,
      started_at: DateTime.utc_now(),
      completed_at: nil,
      duration_ms: nil,
      error: nil,
      host_policy: nil,
      parent_execution_id: parent_execution_id,
      child_key: Keyword.get(opts, :child_key),
      root_execution_id: root_execution_id,
      attempt: Arca.ExecutionAttempts.generate_id(),
      kind: Keyword.get(opts, :kind, "reagent"),
      turn_id: Keyword.get(opts, :turn_id),
      schedule_id: Keyword.get(opts, :schedule_id),
      visitor_id: if(is_nil(parent_execution_id), do: Keyword.get(opts, :visitor_id)),
      read_threads: if(is_nil(parent_execution_id), do: root_seed(opts), else: [])
    }
  end

  # A supplied execution id is sent to Locus under its CYFR's id
  # (`Prima.Instance.Wire`): one the wire could not carry is refused here.
  defp supplied!(opts, key) do
    case Keyword.get(opts, key) do
      nil -> nil
      id -> Prima.Instance.Wire.local!(id, key)
    end
  end

  # Every starter that applies, the nearest of them the caller, which
  # `admitted/4` keeps for a root alone. The agent's name comes from a
  # turn's run, which is Aqua's, or a launch's stamp, never from
  # `:caller`, which names a tincture or a webhook alone.
  defp starter(%Context{} = ctx, opts) do
    Prima.Question.Caller.nearest([
      frame(ctx),
      handed_caller(Keyword.get(opts, :caller)),
      turn_agent(Keyword.get(opts, :turn_id)),
      aqua(Keyword.get(opts, :aqua)),
      launch_agent(Keyword.get(opts, :launch)),
      named(:schedule, Keyword.get(opts, :schedule_id)),
      named(:key, ctx.api_key_id),
      device(ctx),
      person(ctx)
    ])
  end

  defguardp text?(value) when is_binary(value) and value != ""

  defp handed_caller(nil), do: nil
  defp handed_caller({:webhook, id}) when text?(id), do: {:webhook, id}

  defp handed_caller({:tincture, %{publisher: publisher, name: name} = tincture})
       when text?(publisher) and text?(name),
       do: tincture(tincture)

  defp handed_caller(other),
    do:
      raise(
        ArgumentError,
        "a root's handed caller is a tincture or a webhook, not " <>
          Prima.LoggerContext.shape(other)
      )

  # The frame a frame credential established the context for: the
  # tincture its verified credential names. Or the frame the shell made a
  # person's call for: the tincture its credential's row pins, so a run a
  # frame started is the frame's, never the person's own.
  defp frame(%Context{frame: %{reference: reference}}), do: tincture(reference)
  defp frame(%Context{frame_ref: %{} = reference}), do: tincture(reference)
  defp frame(%Context{}), do: nil

  # A tincture as a caller: its publisher and name, with no type and no
  # version, so every version of one tincture is the same caller.
  defp tincture(%{publisher: publisher, name: name}) when text?(publisher) and text?(name),
    do: {:tincture, publisher <> "." <> name}

  defp tincture(_other), do: nil

  defp turn_agent(turn_id) when text?(turn_id), do: named(:agent, Prima.AgentRef.soul_name())
  defp turn_agent(_none), do: nil

  defp aqua(true), do: named(:agent, Prima.AgentRef.soul_name())
  defp aqua(_none), do: nil

  defp launch_agent(%{agent: name}), do: named(:agent, name)
  defp launch_agent(_none), do: nil

  defp device(%Context{auth_method: :device, client_id: id}), do: named(:device, id)
  defp device(%Context{}), do: nil

  # A person's own sign-in: a page's, or a session's on the HTTP API.
  defp person(%Context{auth_method: :session, authenticated: true, user_id: id})
       when is_binary(id),
       do: :person

  defp person(%Context{}), do: nil

  defp named(kind, id) when is_binary(id) and id != "", do: {kind, id}
  defp named(_kind, _none), do: nil

  defp root_seed(opts) do
    case {Keyword.get(opts, :launch), Keyword.get(opts, :turn_id)} do
      {%{read_threads: ids}, _turn} when is_list(ids) -> ids
      {_no_launch, turn_id} when text?(turn_id) -> Keyword.get(opts, :read_threads, [])
      _neither -> []
    end
  end

  @doc """
  The class a run's payloads are kept under when its admission names none
  (`Arca.Retention.Payloads` and its siblings): derived from the caller —
  `webhook` for a webhook identity, `system` for the server's own context,
  else `api`. A turn's runs name `chat_step`.
  """
  @spec default_retention_class(Context.t()) :: String.t()
  def default_retention_class(%Context{} = ctx),
    do: Arca.Retention.default_class(Context.actor(ctx))

  @doc "Mark execution as completed with output."
  @spec complete(t(), map()) :: t()
  def complete(%__MODULE__{} = record, output) do
    now = DateTime.utc_now()
    duration_ms = DateTime.diff(now, record.started_at, :millisecond)

    %{
      record
      | output: output,
        status: :completed,
        completed_at: now,
        duration_ms: duration_ms
    }
  end

  @doc """
  Mark execution as failed with error message `error`, a refusal of
  `class` (`Prima.Refusal.classes/0`): a producer's own sentence is
  `:internal`, the default.
  """
  @spec fail(t(), String.t(), Prima.Refusal.class()) :: t()
  def fail(%__MODULE__{} = record, error, class \\ :internal) do
    now = DateTime.utc_now()
    duration_ms = DateTime.diff(now, record.started_at, :millisecond)

    %{
      record
      | status: :failed,
        error: error,
        error_class: class,
        completed_at: now,
        duration_ms: duration_ms
    }
  end

  @doc """
  Cancel a running execution.

  Only running executions can be cancelled. Returns:
  - `{:ok, record}` - Successfully cancelled
  - `{:error, :not_found}` - Execution not found
  - `{:error, :not_cancellable}` - Execution already completed/failed/cancelled
  """
  @spec cancel(Context.t(), String.t()) ::
          {:ok, t()} | {:error, :not_found | :not_cancellable | term()}
  def cancel(%Context{} = ctx, id) do
    case get(ctx, id) do
      {:ok, %{status: :running} = record} ->
        # `get/2` authorized the READ; cancelling is a mutation and takes the
        # :execute permission — every ingress funnels through here, so a
        # viewer credential cannot kill executions.
        case Context.authorize(ctx, :execute, {:execution, Map.from_struct(record)}) do
          :ok -> do_cancel(record)
          {:error, _} = error -> error
        end

      {:ok, _record} ->
        {:error, :not_cancellable}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, _} = error ->
        error
    end
  end

  defp do_cancel(record) do
    now = DateTime.utc_now()
    duration_ms = DateTime.diff(now, record.started_at, :millisecond)

    cancelled_record = %{
      record
      | status: :cancelled,
        completed_at: now,
        duration_ms: duration_ms
    }

    case write_failed(cancelled_record) do
      :ok ->
        {:ok, cancelled_record}

      {:error, :not_running} ->
        # The run finished between the `:running` read above and this write
        # — the row's conditional guard refused the stamp, so the completed
        # result stands and nothing gets killed.
        {:error, :not_cancellable}

      error ->
        error
    end
  end

  # ============================================================================
  # Storage API (delegates to Arca.Execution)
  # ============================================================================

  @doc """
  Admit the execution BEFORE it begins, in `ctx`, the context it was
  admitted in: the row, its first attempt and, for a root carrying a
  reservation, its budget row, in one transaction
  (`Arca.Execution.admit/2`). A root's row records the origin the record
  was admitted under (`admitted`, `Prima.Origin`), which `new/4` took from
  the context the admission entry built; a child's row takes its parent's.

  `opts` carry what the admission settled: `:grant`, the
  `Prima.ExecutionGrant` the run is admitted under (a child's admission
  names the stamp it inherits, `inherited_grant/2`; when absent, a root's
  athanor standing read now, `Sanctum.ExecutionStanding.capture/1`);
  `:retention_class`, the class its payloads are kept under
  (`default_retention_class/1` of `ctx` when absent); and
  `:retained_input`, the map kept as the input payload in place of the
  input, when the sent input carries transient content (the row's hash
  and envelope still describe the input). They also carry the admission
  barriers a child
  passes through (`:charge`, `:step`, and `:parent_attempt`, the attempt of
  its parent it is admitted under), a scheduled run's `:occurrence_id`, a
  visit's root's `:share_use` (the use of its share it counts, refused
  unless the frame's credential row is still live, the visitor's and
  naming that share, and the share still admits its visitor:
  `Arca.Execution.admit/3`), a root's `:reservation`
  (`%{budget_id, cap}`, minted with the row), and
  the worker side holding the attempt: `:service_id`, the worker service it
  is dispatched to (absent when this control plane holds it), and
  `:boot_id`, the worker service's boot holding it. Absent, the attempt is
  this control plane's, and its holder is the owner of the slot the
  admission's transaction verifies (`Arca.Execution.admit/2`), never an
  activation read before it.

  The row keeps an input envelope — the reference, digest, sizes,
  top-level keys — and the input itself is the
  payload store's, staged first and committed by the admission
  transaction under the retention class — the retained form when there
  is one, else the input as sent: an input that cannot be kept is
  `{:error, {:payload_not_retained, reason}}` and nothing is admitted.

  The row is admitted under the grant, checked in the admission
  transaction (`Sanctum.ExecutionStanding.verify/2`): a grant that does
  not stand admits nothing and is refused `{:error, :not_standing}`, a
  barrier's refusal (`Arca.Execution.barrier_refusal?/1`).

  Answers `{:ok, record}`, the record as admitted: its
  `root_execution_id` the one the store derived (a root's its own id, a
  child's its parent's), which no caller names.
  """
  @spec write_started(Context.t(), t(), keyword()) :: {:ok, t()} | {:error, term()}
  def write_started(%Context{} = admitted_ctx, %__MODULE__{} = record, opts \\ []) do
    ctx = record_to_ctx(record)

    class =
      Keyword.get_lazy(opts, :retention_class, fn -> default_retention_class(admitted_ctx) end)

    input = Keyword.get(opts, :retained_input) || record.input || %{}

    with {:ok, grant} <- admission_grant(record, opts),
         {:ok, staged} <- stage_input(ctx, record, input, class) do
      case admit(record, record.admitted.origin, grant, opts, [staged]) do
        {:ok, record} ->
          {:ok, record}

        {:error, reason} ->
          _ = Arca.ExecutionPayloads.discard(staged)
          {:error, reason}
      end
    end
  end

  defp stage_input(ctx, record, input, class) do
    case stage(ctx, record, "input", encode_json(input), class) do
      {:ok, staged} -> {:ok, staged}
      {:error, reason} -> {:error, {:payload_not_retained, reason}}
    end
  end

  # The grant `record` is admitted under: the one admission settled, else,
  # for a root, its athanor standing read now (`{:error, :not_standing}`
  # when it does not stand).
  defp admission_grant(record, opts) do
    case Keyword.get(opts, :grant) do
      %Prima.ExecutionGrant{} = grant ->
        {:ok, grant}

      nil when is_nil(record.parent_execution_id) ->
        Sanctum.ExecutionStanding.capture(record_to_ctx(record))
    end
  end

  @doc """
  The grant a child of `parent_execution_id` in `instance`'s `athanor_id`
  inherits: the
  stamp its parent's current attempt stores, unchanged.
  `{:error, :not_standing}` when the parent has none, `{:error,
  :unavailable}` when the store cannot answer.
  """
  @spec inherited_grant(Prima.Instance.t(), String.t() | nil, String.t()) ::
          {:ok, Prima.ExecutionGrant.t()} | {:error, :not_standing | :unavailable}
  def inherited_grant(%Prima.Instance{} = instance, athanor_id, parent_execution_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(parent_execution_id) do
    case Arca.ExecutionAttempts.grant(
           Prima.Actor.in_athanor(instance, athanor_id),
           parent_execution_id
         ) do
      {:ok, grant} -> {:ok, grant}
      {:error, :database_error} -> {:error, :unavailable}
      {:error, _none} -> {:error, :not_standing}
    end
  end

  def inherited_grant(_instance, _athanor_id, _parent_execution_id), do: {:error, :not_standing}

  defp admit(%__MODULE__{} = record, origin, grant, opts, payloads) do
    case Arca.Execution.admit(
           record.instance,
           %{
             id: record.id,
             request_id: record.request_id,
             call_id: record.admitted.call_id,
             reference: record.reference,
             input_hash: Arca.Execution.hash_input(record.input),
             user_id: record.user_id,
             athanor_id: record.athanor_id,
             function: record.function,
             reference_digest: record.reference_digest,
             started_at: record.started_at,
             status: "running",
             input: encode_json(input_envelope(record)),
             host_policy: encode_json(record.host_policy),
             parent_execution_id: record.parent_execution_id,
             child_key: record.child_key,
             resolver_digest: record.resolver_digest,
             activation_digest: record.activation_digest,
             activation_graph: record.activation_graph,
             kind: record.kind,
             turn_id: record.turn_id,
             schedule_id: record.schedule_id,
             visitor_id: record.visitor_id,
             origin: origin,
             read_threads: record.read_threads,
             caller:
               record.admitted.caller && Prima.Question.Caller.encode(record.admitted.caller)
           },
           Keyword.merge(
             [
               attempt: record.attempt,
               reservation: Keyword.get(opts, :reservation),
               payloads: payloads,
               grant: grant,
               verify: &Sanctum.ExecutionStanding.verify(record.instance, &1)
             ],
             Keyword.take(opts, [
               :charge,
               :step,
               :parent_attempt,
               :occurrence_id,
               :share_use,
               :service_id,
               :boot_id,
               :claimant
             ])
           )
         ) do
      {:ok, %{execution: execution}} ->
        record = %{record | root_execution_id: execution.root_execution_id}

        :ok =
          publish(record, "execution.started", execution.event_seq, %{
            "attempt" => record.attempt,
            "reference" => record.reference
          })

        {:ok, record}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The lifecycle row committed; its subscribers hear of it now, in the
  # order the rows were numbered.
  defp publish(%__MODULE__{} = record, type, seq, data) when is_integer(seq) do
    _ = Opus.Events.publish(record.id, record, type, seq, data)
    :ok
  end

  defp publish(_record, _type, _seq, _data), do: :ok

  defp stage(ctx, %__MODULE__{} = record, kind, bytes, class),
    do: Arca.ExecutionPayloads.stage(Sanctum.Context.actor(ctx), record.id, kind, bytes, class)

  @doc "A fresh lease expiry from now, by the clock of `instance`'s file."
  @spec lease_until(Prima.Instance.t()) :: DateTime.t()
  def lease_until(%Prima.Instance{} = instance), do: Arca.ExecutionAttempts.lease_until(instance)

  @doc """
  Renew the lease this attempt holds on its running execution.

  `{:ok, until}` is the new expiry the attempt now carries. `:lost` means
  the store answered and the attempt no longer owns its execution — it
  finished, was cancelled or lapsed — or its grant no longer stands (its athanor was archived), and the runner
  stops authorized work at once. `:unavailable` means the store could not
  answer; the runner keeps working only while the lease it last held
  still holds.
  """
  @spec renew_lease(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, DateTime.t()} | :lost | :unavailable
  def renew_lease(%Prima.Instance{} = instance, execution_id, attempt)
      when is_binary(execution_id) and is_binary(attempt) do
    Arca.ExecutionAttempts.renew(instance, attempt, lease_until(instance),
      grant: :stored,
      verify: &Sanctum.ExecutionStanding.verify(instance, &1)
    )
  rescue
    e ->
      Logger.warning(
        "[Opus.Record] lease renewal failed for #{execution_id}: #{Prima.LogFilter.exception_message(e)}"
      )

      :unavailable
  end

  @doc """
  Close the row as completed, answering `{:ok, read_threads}`: the run's
  read threads as the terminal transaction itself read them
  (`Arca.Execution.row_threads/1`), which whoever it answers carries on —
  never a read after the write, which retention may race. The row keeps
  an envelope of the output (`persisted_output/1`); the output itself is
  staged as the result payload and committed by the same transaction
  that closes the attempt. A result that cannot be kept
  closes the attempt `result_lost` and the row failed — durably, so
  nothing retries an effect that already happened — and answers
  `{:error, {:result_lost, reason}}`; when that ending cannot be written
  either, it answers `{:error, {:not_recorded, sentence}}`.

  `opts`: `:retention_class`, the class the run's input was staged under
  (`write_started/3`), required; and `:grant`, the grant the run was
  admitted under (the attempt's stored stamp when absent). A completion
  commits only under a grant that stands
  (`Sanctum.ExecutionStanding.verify/2`). One whose athanor was archived
  while the run was in flight is never recorded as a success: its attempt
  closes `uncertain` and the row failed, since what the run did may
  already have happened, and the answer is `{:error, :not_standing}`.
  """
  @spec write_completed(t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def write_completed(record, opts)

  def write_completed(%__MODULE__{status: :completed} = record, opts) do
    ctx = record_to_ctx(record)
    grant = written_grant(opts)

    close =
      with_uncertain(
        %{
          completed_at: record.completed_at,
          duration_ms: record.duration_ms,
          output: encode_json(persisted_output(record))
        },
        record
      )

    case stage_result(ctx, record, Keyword.fetch!(opts, :retention_class)) do
      {:ok, staged} ->
        case Arca.Execution.record_end(
               Sanctum.Context.actor(ctx),
               record.id,
               "completed",
               Map.put(close, :payloads, List.wrap(staged)),
               record.attempt,
               grant: grant,
               verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
             ) do
          {:ok, execution} ->
            questions_ended(record.instance, record.athanor_id, execution)

            :ok =
              publish(record, "execution.completed", execution.event_seq, execution.event_data)
              |> settled(record, execution)

            {:ok, Arca.Execution.row_threads(execution)}

          {:error, :not_standing} ->
            if staged, do: Arca.ExecutionPayloads.discard(staged)
            retired(ctx, record, grant)

          {:error, {:payload_not_retained, reason}} ->
            if staged, do: Arca.ExecutionPayloads.discard(staged)
            result_lost(ctx, record, grant, reason)

          {:error, reason} ->
            if staged, do: Arca.ExecutionPayloads.discard(staged)
            {:error, reason}
        end

      {:error, reason} ->
        result_lost(ctx, record, grant, reason)
    end
  end

  def write_completed(%__MODULE__{status: status}, _opts) do
    {:error, "Cannot write completed record for status: #{status}"}
  end

  # The grant a terminal write is fenced on: the one the run was admitted
  # under, else the attempt's stored stamp.
  defp written_grant(opts), do: Keyword.get(opts, :grant, :stored)

  defp stage_result(_ctx, %__MODULE__{output: nil}, _class), do: {:ok, nil}

  defp stage_result(ctx, %__MODULE__{} = record, class),
    do: stage(ctx, record, "result", encode_json(record.output), class)

  # The grant retired while the run was in flight: the run may have acted,
  # so the attempt closes `uncertain`, never `ok`, and the output is
  # neither kept nor published.
  defp retired(ctx, %__MODULE__{} = record, grant) do
    message = "the execution's athanor is no longer active"

    case Arca.Execution.record_end(
           Sanctum.Context.actor(ctx),
           record.id,
           "failed",
           with_uncertain(
             %{
               completed_at: record.completed_at,
               duration_ms: record.duration_ms,
               error_message: message,
               error_class: "uncertain",
               outcome: "uncertain"
             },
             record
           ),
           record.attempt,
           grant: grant,
           verify: &Sanctum.ExecutionStanding.stamp_only/1
         ) do
      {:ok, execution} ->
        questions_ended(record.instance, record.athanor_id, execution)

        publish(record, "execution.failed", execution.event_seq, execution.event_data)
        |> settled(record, execution)

      _ ->
        :ok
    end

    {:error, :not_standing}
  end

  defp result_lost(ctx, %__MODULE__{} = record, grant, reason) do
    Logger.error(
      "[Opus.Record] result of #{record.id} not retained: #{inspect(reason)}; " <>
        "the attempt closes result_lost"
    )

    case Arca.Execution.record_end(
           Sanctum.Context.actor(ctx),
           record.id,
           "failed",
           with_uncertain(
             %{
               completed_at: record.completed_at,
               duration_ms: record.duration_ms,
               error_message: "result not retained",
               error_class: "uncertain",
               outcome: "result_lost"
             },
             record
           ),
           record.attempt,
           grant: grant,
           verify: &Sanctum.ExecutionStanding.stamp_only/1
         ) do
      {:ok, execution} ->
        questions_ended(record.instance, record.athanor_id, execution)

        publish(record, "execution.result_lost", execution.event_seq, execution.event_data)
        |> settled(record, execution)

        {:error, {:result_lost, reason}}

      {:error, why} ->
        Logger.error(
          "[Opus.Record] the result_lost ending of #{record.id} not recorded: #{inspect(why)}"
        )

        {:error, {:not_recorded, "the run's result and its ending could not be kept"}}
    end
  end

  @doc """
  Close the row as failed or cancelled, and publish the lifecycle event.
  A failure and a cancel retire work, so they need the attempt's stamp and
  not a grant that still stands (`Sanctum.ExecutionStanding.stamp_only/1`):
  `opts[:grant]`, the grant the run was admitted under, else the
  attempt's stored stamp.
  """
  @spec write_failed(t(), keyword()) :: :ok | {:error, term()}
  def write_failed(record, opts \\ [])

  def write_failed(%__MODULE__{status: status} = record, opts)
      when status in [:failed, :cancelled],
      do: write_ended(record, nil, written_grant(opts))

  def write_failed(%__MODULE__{status: status}, _opts) do
    {:error, "Cannot write failed record for status: #{status}"}
  end

  @doc """
  `write_failed/2` for a run its attempt stopped holding before it closed
  the run: the attempt closes with outcome `uncertain`, since what the
  run did before it ended is not known, and the row fails as
  `write_failed/2` fails it. `record` is one `fail/2` made.
  """
  @spec write_uncertain(t(), keyword()) :: :ok | {:error, term()}
  def write_uncertain(%__MODULE__{status: :failed} = record, opts \\ []),
    do: write_ended(record, "uncertain", written_grant(opts))

  # The class an ended row's error is kept under: a cancel's own, or the
  # class `fail/3` gave the failure.
  defp ended_class(%__MODULE__{status: :cancelled}), do: "cancelled"
  defp ended_class(%__MODULE__{error_class: nil}), do: nil
  defp ended_class(%__MODULE__{error_class: class}), do: Atom.to_string(class)

  defp write_ended(%__MODULE__{status: status} = record, outcome, grant) do
    ctx = record_to_ctx(record)

    case Arca.Execution.record_end(
           Sanctum.Context.actor(ctx),
           record.id,
           Atom.to_string(status),
           %{
             completed_at: record.completed_at,
             duration_ms: record.duration_ms,
             error_message: record.error,
             error_class: ended_class(record)
           }
           |> Prima.MapUtil.put_present(:outcome, outcome)
           |> with_uncertain(record),
           record.attempt,
           grant: grant,
           verify: &Sanctum.ExecutionStanding.stamp_only/1
         ) do
      {:ok, execution} ->
        questions_ended(record.instance, record.athanor_id, execution)

        record
        |> publish(
          "execution." <> Atom.to_string(status),
          execution.event_seq,
          execution.event_data
        )
        |> settled(record, execution)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Announce, after the write that ended a run committed, the questions it
  closed: `ended` is the closed questions, each its `ref`, `user_id`,
  `deadline` and `state`, or the ended row whose `closed_questions` they
  are. A question the write left, its deadline passed, is announced
  expired and open again as a left card (`Sanctum.Questions.left/3`); of
  the ended ones, one whose own deadline has passed is `:expired` and any
  other `:withdrawn` (`Sanctum.Questions.ended/4`). Shared by every write
  that ends a run (`Opus.Lapse`, `Opus.Dispatch.settled/2`) and a turn's
  end (`Opus.questions_closed/3`).
  """
  @spec questions_ended(Prima.Instance.t(), String.t(), [map()] | map()) :: :ok
  def questions_ended(instance, athanor_id, ended)

  def questions_ended(%Prima.Instance{} = instance, athanor_id, closed) when is_list(closed) do
    now = DateTime.utc_now()
    {left, closed} = Enum.split_with(closed, &(&1.state == "left"))
    if left != [], do: Sanctum.Questions.left(instance, athanor_id, left)

    {expired, withdrawn} =
      Enum.split_with(closed, fn %{deadline: deadline} ->
        DateTime.compare(deadline, now) != :gt
      end)

    if expired != [], do: Sanctum.Questions.ended(instance, athanor_id, expired, :expired)
    if withdrawn != [], do: Sanctum.Questions.ended(instance, athanor_id, withdrawn, :withdrawn)
    :ok
  end

  def questions_ended(instance, athanor_id, %{} = execution),
    do: questions_ended(instance, athanor_id, Map.get(execution, :closed_questions, []))

  # What follows a committed terminal write once the run's own event is
  # out: the descendants it settled (`Opus.Dispatch.settled/2`). Answers
  # what the publication answered.
  defp settled(published, record, execution) do
    Opus.Dispatch.settled(record.instance, execution.settled)
    published
  end

  @doc """
  Whether `execution.retry` runs `record` again, by its one rule: `:ok`
  for a failed reagent root a schedule or a feed fired (its
  `schedule_id`), whose attempt closed `error`, the run's own failure;
  otherwise the refusal the retry answers. A run started anywhere else may
  have carried a launch's read threads or an account its row does not record,
  so only such a run is repeated exactly from its row; and an `uncertain`
  or `result_lost` outcome may have completed what it did, which no
  contract proves safe to run again (ARCHITECTURE.md §6.5). Reads the
  closed attempt only for a run the rest of the rule admits.
  """
  @spec retriable(t()) :: :ok | {:error, term()}
  def retriable(%__MODULE__{status: status}) when status != :failed,
    do: {:error, {:conflict, "Only a failed run can be retried."}}

  def retriable(
        %__MODULE__{parent_execution_id: nil, kind: "reagent", schedule_id: schedule} = record
      )
      when is_binary(schedule),
      do: known_failed(record)

  def retriable(%__MODULE__{}),
    do: {:error, {:conflict, "Only a run a schedule or a feed started can be retried."}}

  @doc "Whether `retriable/1` admits `record`: what a run's change says of its Retry."
  @spec retryable?(t()) :: boolean()
  def retryable?(%__MODULE__{} = record), do: retriable(record) == :ok

  defp known_failed(%__MODULE__{} = record) do
    case ended_outcome(record) do
      {:ok, "error"} ->
        :ok

      {:ok, _uncertain} ->
        {:error, uncertain_outcome()}

      {:error, :not_found} ->
        {:error, uncertain_outcome()}

      {:error, _unread} ->
        {:error, {:unavailable, "Executions"}}
    end
  end

  defp uncertain_outcome,
    do:
      {:conflict,
       "This run's outcome is uncertain: it is not known to have failed, so it is not run again."}

  @doc """
  The outcome the attempt that owns the row `record` was reread as
  (`reread/1`) closed with — `"ok"`, `"error"`, `"uncertain"`,
  `"result_lost"` or `"cancelled"` — read in the record's own athanor.
  `{:error, :not_found}` for a record with no attempt or an attempt not
  yet closed, `{:error, reason}` when the store cannot answer.
  """
  @spec ended_outcome(t()) :: {:ok, String.t()} | {:error, term()}
  def ended_outcome(%__MODULE__{attempt: attempt} = record) when is_binary(attempt) do
    case Arca.ExecutionAttempts.get(Sanctum.Context.actor(record_to_ctx(record)), attempt) do
      %{outcome: outcome} when is_binary(outcome) -> {:ok, outcome}
      {:error, _} = error -> error
      _open_or_missing -> {:error, :not_found}
    end
  end

  def ended_outcome(%__MODULE__{}), do: {:error, :not_found}

  @doc """
  Load an execution record by ID.

  Options:
  - `:chain` - the chain an in-chain caller is scoped to (nil, the
    default, scopes nothing): `{:root, id}`, a reagent run's chain, holds
    that root and the rows stamped with it; `{:turn, id}`, a turn's, holds
    the rows that name that turn, its runs and their descendants. A row
    outside it is `{:error, :outside_chain}`, judged on its stored id,
    root and turn before the rest of the row is read, so a row outside the
    chain answers the same whether it is intact or damaged.
  """
  @spec get(Context.t(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def get(%Context{} = ctx, id, opts \\ []) do
    case Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), id) do
      nil ->
        {:error, :not_found}

      # get_tenant is db-rescued and answers a tuple on an outage. Bound as
      # the row it reaches execution_to_map/1, whose `is_map`
      # guard raises — an outage read as a crash. Passed through, the
      # caller sees the storage refusal its siblings already answer.
      {:error, _} = err ->
        err

      record ->
        result = execution_to_map(record)

        with :ok <- read_authorized(ctx, result),
             :ok <- in_chain(result, Keyword.get(opts, :chain)),
             {:ok, record} <- from_row(result, ctx.instance) do
          {:ok, hydrate_output(ctx, record)}
        end
    end
  end

  @doc """
  The row `record` was admitted as, as it stands now: read in the record's
  own athanor with a host-side context, whatever plane the run was
  admitted on. The context a run was admitted with is never widened for
  it.
  """
  @spec reread(t()) :: {:ok, t()} | {:error, term()}
  def reread(%__MODULE__{} = record) do
    ctx =
      Sanctum.Context.internal(record.instance,
        via: :system,
        user_id: record.user_id,
        athanor_id: record.athanor_id,
        permissions: [:storage_read],
        scope: :athanor
      )

    get(ctx, record.id)
  end

  @doc """
  Who started the run `record` stands for (`Prima.Question.Caller`): a
  root's own, and a child's root's, read from the root's row as
  `reread/1` reads, since a child records none. A root that cannot be
  read answers its refusal.
  """
  @spec caller(t()) :: {:ok, Prima.Question.Caller.t()} | {:error, term()}
  def caller(%__MODULE__{parent_execution_id: nil, admitted: %{caller: caller}}),
    do: {:ok, caller || :unknown}

  def caller(%__MODULE__{root_execution_id: root} = record) when is_binary(root) do
    case reread(%{record | id: root}) do
      {:ok, %__MODULE__{parent_execution_id: nil} = read} -> caller(read)
      {:ok, %__MODULE__{}} -> {:error, {:corrupt, {:execution, root}}}
      {:error, _} = refused -> refused
    end
  end

  @doc """
  The person a visit's run is for (`Opus.Tincture`): a root's own
  `visitor_id`, and a child's root's, read from the root's row as
  `caller/1` reads it, since a child names none. `{:ok, nil}` for a run
  that is no visit. A root that cannot be read answers its refusal.
  """
  @spec visitor(t()) :: {:ok, String.t() | nil} | {:error, term()}
  def visitor(%__MODULE__{parent_execution_id: nil, visitor_id: visitor}), do: {:ok, visitor}

  def visitor(%__MODULE__{root_execution_id: root} = record) when is_binary(root) do
    case reread(%{record | id: root}) do
      {:ok, %__MODULE__{parent_execution_id: nil} = read} -> visitor(read)
      {:ok, %__MODULE__{}} -> {:error, {:corrupt, {:execution, root}}}
      {:error, _} = refused -> refused
    end
  end

  @doc """
  List execution records for the context's athanor.

  This returns the athanor's executions, whichever of its credentials
  started them.

  Options:
  - `:limit` - Maximum number of records (default: 20)
  - `:status` - Filter by status (:running, :completed, :failed, :all)
  - `:chain` - the chain an in-chain caller is scoped to, as `get/3`
    takes it (nil, the default, scopes nothing): only the rows in it,
    judged on their stored id, root and turn before any row is read, so a
    row outside the chain, intact or damaged, is never read. A turn's
    chain is the query's own filter, so the limit takes the turn's rows
    alone; a root's is judged on the rows the limit takes
  """
  @spec list(Context.t(), keyword()) :: {:ok, [t()]} | {:error, term()}
  def list(%Context{} = ctx, opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)
    status_filter = Keyword.get(opts, :status, :all)
    chain = Keyword.get(opts, :chain)

    opts = [limit: limit]

    opts =
      case chain do
        {:turn, turn_id} -> Keyword.put(opts, :turn_id, turn_id)
        _root_or_none -> opts
      end

    opts =
      if status_filter != :all,
        do: Keyword.put(opts, :status, to_string(status_filter)),
        else: opts

    # `Arca.Execution.list/2` runs under `with_db_rescue`, so an outage
    # comes back as a refusal rather than rows, and the refusal travels:
    # every caller's error branch (`Opus.ArchiveWatch` among them) is
    # written for it.
    case Arca.Execution.list(Context.actor(ctx), opts) do
      {:error, reason} ->
        {:error, reason}

      records ->
        records
        |> Enum.map(&execution_to_map/1)
        |> Enum.filter(&(in_chain(&1, chain) == :ok))
        |> Enum.reduce_while({:ok, []}, fn result, {:ok, acc} ->
          case from_row(result, ctx.instance) do
            {:ok, record} -> {:cont, {:ok, [record | acc]}}
            {:error, _} = damaged -> {:halt, damaged}
          end
        end)
        |> case do
          {:ok, records} -> {:ok, Enum.reverse(records)}
          damaged -> damaged
        end
    end
  end

  defp read_authorized(ctx, result) do
    case Context.authorize(ctx, :storage_read, {:execution, result}) do
      :ok -> :ok
      {:error, _} -> {:error, :not_found}
    end
  end

  # Whether a stored row is in the caller's chain, read on its id, root
  # and turn columns alone, which a row damaged elsewhere still holds: a
  # reagent run's chain is its root and the rows stamped with it; a turn's
  # is every row that names the turn.
  defp in_chain(_result, nil), do: :ok
  defp in_chain(%{id: root}, {:root, root}), do: :ok
  defp in_chain(%{root_execution_id: root}, {:root, root}), do: :ok
  defp in_chain(%{turn_id: turn}, {:turn, turn}) when is_binary(turn), do: :ok
  defp in_chain(_result, _chain), do: {:error, :outside_chain}

  # ===========================================================================
  # Private - Struct Conversion
  # ===========================================================================

  # A row's stored status and kind are closed sets (the status CHECK, and
  # the kinds its writers stamp, `Arca.Execution.kinds/0`), its input,
  # output and host policy are JSON or SQL NULL, and its uncertain posts a
  # list of posts or SQL NULL; a row holding anything else is damaged,
  # refused `{:corrupt, {:execution, id}}` rather than read as something it
  # is not.
  @spec from_row(map(), Prima.Instance.t()) ::
          {:ok, t()} | {:error, {:corrupt, {:execution, String.t()}}}
  defp from_row(result, %Prima.Instance{} = instance) when is_map(result) do
    with {:ok, status} <- parse_status(result.status),
         {:ok, kind} <- parse_kind(result[:kind]),
         {:ok, input} <- stored_json(result, :input),
         {:ok, output} <- stored_json(result, :output),
         {:ok, host_policy} <- stored_json(result, :host_policy),
         {:ok, uncertain} <- stored_uncertain(result),
         {:ok, caller} <- stored_caller(result) do
      # An input the read does not select (a listing selects no payload
      # column) reads as empty.
      json = %{
        input: input || %{},
        output: output,
        host_policy: host_policy,
        uncertain_posts: uncertain
      }

      {:ok, %{record_of(result, status, kind, json, caller) | instance: instance}}
    else
      :error ->
        Logger.error(
          "[Opus.Record] execution #{result.id} is stored damaged: status " <>
            "#{inspect(result.status)}, kind #{inspect(result[:kind])}"
        )

        {:error, {:corrupt, {:execution, result.id}}}

      {:not_json, column} ->
        Logger.error(
          "[Opus.Record] execution #{result.id} is stored damaged: its #{column} is not JSON"
        )

        {:error, {:corrupt, {:execution, result.id}}}

      :not_a_caller ->
        Logger.error(
          "[Opus.Record] execution #{result.id} is stored damaged: its caller names none"
        )

        {:error, {:corrupt, {:execution, result.id}}}
    end
  end

  # A row's stored caller, a row that recorded none reading as `:unknown`,
  # which `admitted/4` keeps for a root alone. Stored text the codec
  # refuses is damage.
  defp stored_caller(result) do
    case Prima.Question.Caller.decode(result[:caller]) do
      {:ok, caller} -> {:ok, caller}
      {:error, _} -> :not_a_caller
    end
  end

  defp record_of(result, status, kind, json, caller) do
    %__MODULE__{
      id: result.id,
      request_id: result.request_id,
      admitted:
        admitted(
          result[:call_id],
          stored_origin(result[:origin]),
          caller,
          result[:parent_execution_id]
        ),
      user_id: result.user_id,
      athanor_id: result[:athanor_id],
      reference: result.reference,
      function: result[:function],
      reference_digest: result.reference_digest,
      input: json.input,
      output: json.output,
      status: status,
      started_at: result.started_at,
      completed_at: result.completed_at,
      duration_ms: result.duration_ms,
      error: result.error_message,
      error_class: stored_class(result[:error_class]),
      host_policy: json.host_policy,
      parent_execution_id: result[:parent_execution_id],
      child_key: result[:child_key],
      root_execution_id: result[:root_execution_id],
      resolver_digest: result[:resolver_digest],
      activation_digest: result[:activation_digest],
      # The canonically-encoded graph string, exactly as stamped — never
      # decoded and re-encoded, which could break its canonical form.
      activation_graph: result[:activation_graph],
      attempt: result[:current_attempt],
      kind: kind,
      turn_id: result[:turn_id],
      schedule_id: result[:schedule_id],
      visitor_id: result[:visitor_id],
      uncertain_posts: json.uncertain_posts,
      read_threads: Arca.Execution.row_threads(result)
    }
  end

  # SQL NULL is a column its writer leaves empty (a running row's output,
  # the host policy of a run admitted with none) or one the read does not
  # select, and reads as nil; stored bytes that do not decode are damage.
  defp stored_json(result, column) do
    case Map.fetch!(result, column) do
      nil ->
        {:ok, nil}

      json when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, value} -> {:ok, value}
          {:error, _not_json} -> {:not_json, column}
        end
    end
  end

  # The posts a close named uncertain, as `with_uncertain/2` wrote them:
  # SQL NULL, an end no runner reported (or a listing, which does not
  # select the column), reads as nil, and an empty list as an empty list.
  # Stored text that is not such a list is damage.
  defp stored_uncertain(result) do
    with {:ok, posts} when is_list(posts) <- stored_json(result, :uncertain_posts),
         {:ok, read} <- Prima.HostAPI.read_uncertain(posts) do
      {:ok, read}
    else
      {:ok, nil} -> {:ok, nil}
      {:not_json, _column} = damaged -> damaged
      _not_posts -> {:not_json, :uncertain_posts}
    end
  end

  defp parse_status(status) when is_map_key(@status_atoms, status),
    do: {:ok, @status_atoms[status]}

  defp parse_status(_damaged), do: :error

  # ===========================================================================
  # Private
  # ===========================================================================

  @doc """
  Generate a unique execution ID.

  Uses `Prima.UUID7` for time-ordered execution identifiers.
  """
  @spec generate_id() :: String.t()
  def generate_id, do: Prima.UUID7.execution_id()

  # The posts a runner's close named uncertain (`Opus.Close.recording/2`),
  # written with whichever terminal write ends the row; an end no runner
  # reported writes none.
  defp with_uncertain(attrs, %__MODULE__{uncertain_posts: nil}), do: attrs

  defp with_uncertain(attrs, %__MODULE__{uncertain_posts: posts}),
    do:
      Map.put(
        attrs,
        :uncertain_posts,
        encode_json(Enum.map(posts, &%{"op" => &1.op, "key" => &1.key}))
      )

  # A string is a JSON string: a reagent's result of type string is kept
  # encoded, so a read decodes it back to that string, never to the
  # document its text may spell.
  defp encode_json(nil), do: nil
  defp encode_json(value), do: Prima.Json.safe_encode(value)

  # What the row keeps of the input: enough to say what ran and to tell
  # two inputs apart, nothing of what they said.
  defp input_envelope(%__MODULE__{} = record) do
    input = record.input || %{}
    encoded = Jason.encode!(input)

    %{
      "envelope" => "v1",
      "reference" => record.reference,
      "input_hash" => Arca.Execution.hash_input(input),
      "bytes" => byte_size(encoded),
      "keys" => input |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    }
  end

  # The row keeps an envelope of every output — its digest and its size,
  # nothing read of the result itself (a reagent's result is its own) —
  # and the payload store keeps the bytes, under the execution's retention
  # class, for as long as retention does.
  defp persisted_output(%__MODULE__{output: nil}), do: nil

  defp persisted_output(%__MODULE__{output: output}) do
    encoded = encode_json(output)

    %{
      "envelope" => "v1",
      "output_hash" => Prima.Digest.sha256(encoded),
      "bytes" => byte_size(encoded)
    }
  end

  # A read joins the retained bytes back onto the envelope the row keeps;
  # once retention has swept them, the envelope alone answers.
  @spec hydrate_output(Context.t(), t()) :: t()
  defp hydrate_output(
         ctx,
         %__MODULE__{output: %{"envelope" => "v1", "output_hash" => _}} = record
       ) do
    with {:ok, _row, bytes} <-
           Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), record.id, "result",
             attempt: record.attempt
           ),
         {:ok, output} <- Jason.decode(bytes) do
      %{record | output: output}
    else
      _ -> record
    end
  end

  defp hydrate_output(_ctx, record), do: record

  @doc """
  The input `record` was admitted with, as the payload store keeps it for
  the record's attempt (its row holds only the input's envelope), read
  under `ctx`: `{:error, {:payload_not_retained, reason}}` when the store
  no longer keeps it or what it keeps does not read as JSON.
  """
  @spec input(Context.t(), t()) :: {:ok, json()} | {:error, {:payload_not_retained, term()}}
  def input(%Context{} = ctx, %__MODULE__{} = record) do
    with {:ok, _row, bytes} <-
           Arca.ExecutionPayloads.get(Context.actor(ctx), record.id, "input",
             attempt: record.attempt
           ),
         {:ok, input} <- Jason.decode(bytes) do
      {:ok, input}
    else
      {:error, %Jason.DecodeError{}} -> {:error, {:payload_not_retained, :unreadable}}
      {:error, reason} -> {:error, {:payload_not_retained, reason}}
    end
  end

  # The row's shape has one owner: the storage row (`Arca.Execution.fields/0`).
  # The read map carries every column except the lease mechanics, which belong to the
  # write path and the sweeper alone — `write_started` stamps them fresh
  # and nothing read back through here may act on them. A new column
  # flows into the map on its own; only `from_row/1` (the parser layer)
  # needs a decision about it.
  @row_only_fields [:event_seq]

  defp execution_to_map(record) when is_map(record) do
    Map.new(Arca.Execution.fields() -- @row_only_fields, fn field ->
      {field, Map.get(record, field)}
    end)
  end

  # A stored error class read as its atom, from the closed set made at
  # compile time; a column naming none, or nothing, is nil.
  @error_classes Map.new(Prima.Refusal.classes(), &{Atom.to_string(&1), &1})

  defp stored_class(class), do: Map.get(@error_classes, class)

  @typedoc "What a run was admitted under: its decision and what started it."
  @type admitted :: %{
          call_id: String.t() | nil,
          origin: Prima.Origin.t() | nil,
          caller: Prima.Question.Caller.t() | nil
        }

  # The one derivation of what a record was admitted under, at admission
  # and from its row alike: a root keeps the origin it was started with
  # and its caller, and a child has neither, though its row stores its
  # parent's origin (`Arca.Execution.admit/2`), so a child reads the same
  # before and after it is stored.
  defp admitted(call_id, origin, caller, nil = _parent_execution_id),
    do: %{call_id: call_id, origin: origin, caller: caller}

  defp admitted(call_id, _origin, _caller, _parent_execution_id),
    do: %{call_id: call_id, origin: nil, caller: nil}

  @doc """
  What started the run a record, or its stored row, stands for
  (`Prima.Origin`): a root's origin, and nil for a child or for a row read
  without its origin. A stored row answers as the record read from it
  does, so a child's row, which stores its parent's origin, answers nil.
  """
  @spec origin(t() | map()) :: Prima.Origin.t() | nil
  def origin(%__MODULE__{admitted: %{origin: origin}}), do: origin

  def origin(row) when is_map(row) do
    spelling = Map.get(row, :origin)

    %{origin: origin} =
      admitted(nil, stored_origin(spelling), nil, Map.get(row, :parent_execution_id))

    origin
  end

  # A row's origin is one of `Prima.Origin`'s spellings, checked as it is
  # written; one the read does not select is nil.
  defp stored_origin(spelling) do
    case Prima.Origin.from_wire(spelling) do
      {:ok, origin} -> origin
      {:error, _none} -> nil
    end
  end

  @kinds Arca.Execution.kinds()

  defp parse_kind(kind) when kind in @kinds, do: {:ok, kind}
  defp parse_kind(_kind), do: :error

  # Rebuild a minimal context from execution record fields for tenant-scoped writes.
  # namespace is identity-only and not path-bearing, so it is omitted — the
  # row lands in the correct partition via athanor_id.
  defp record_to_ctx(%__MODULE__{} = record) do
    # Server-built write-back, but tenant-scoped to the originating athanor
    # (scope: :athanor + the record's athanor) so the row lands in the
    # correct partition. Routed through the single server-internal builder
    # (auth_method: :system).
    Sanctum.Context.internal(record.instance,
      via: :system,
      user_id: record.user_id,
      athanor_id: record.athanor_id,
      permissions: [],
      scope: :athanor
    )
  end
end
