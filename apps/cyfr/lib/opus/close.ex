# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Close do
  @moduledoc """
  How an admitted execution ends: its terminal row, its lifecycle
  telemetry and the answer its caller receives.

  `complete/3` closes a run with its output, the reagent's result in its
  JSON form: the output is masked, checked against the node's response
  size, and written with its result payload. A reagent's result completes
  its run whatever its type says, an `err` case included: nothing here
  reads its shape. `fail/3` closes a run with CYFR's own error. Every terminal
  write fails the descendants still open under the run in its own
  transaction, and stops them after it commits (`Opus.Record`,
  `Opus.Dispatch.settled/1`). Every text that
  leaves here — the output, the failure message on the row, the terminal
  event and the answer handed to the caller (an MCP client, a parent
  reagent's guest, a tincture response, a webhook log) — is masked with the
  `secrets` passed in: the masking set of the run's
  `Opus.Attempt`, which calls these functions from its own
  process. A refusal before the attempt opens (`Opus.Admission`)
  or at attach passes an empty set: nothing has been unsealed or dispensed
  yet.

  A close struct is data only: the row's record, the context the run was
  admitted in, what its admission settled, the node's limits and whether
  the row has been admitted. A runner's close names the posts whose effect
  it cannot know (`recording/2`), and whichever terminal write ends the row
  through it records them in its own transaction.

  A run whose row was never admitted is admitted on failure, so a refusal
  is on record like any other run. When one of the admission barriers
  refuses that row (`Arca.Execution.barrier_refusal?/1`), nothing is
  recorded: no row, no lifecycle telemetry and no error log, and the
  refusal is answered (`barred/1`).
  """

  require Logger

  alias Opus.{Attempt, Record, StepSpans, Telemetry}
  alias Prima.Question.Line
  alias Prima.SecretMasker
  alias Sanctum.Context

  @enforce_keys [:ctx, :record, :admission]
  defstruct [
    :ctx,
    :record,
    :admission,
    :limits,
    :step_spans,
    signature_verified: false,
    started: false
  ]

  @typedoc """
  What closing a run needs. `record` is the row as admitted; `limits` the
  node's, set once policy was enforced; `step_spans` the caller's clock;
  `signature_verified` the registry's attestation flag;
  `started` whether the row was admitted; `admission` what the run's
  admission settled, which every
  write of its row names (`Opus.Record.write_started/3`): its `:grant`,
  its payloads' `:retention_class`, and the barriers
  (`:charge`, `:step`, `:occurrence_id`) a row admitted only on failure
  passes through.
  """
  @type t :: %__MODULE__{
          ctx: Context.t(),
          record: Record.t(),
          limits: Prima.Limits.t() | nil,
          step_spans: StepSpans.t() | nil,
          signature_verified: boolean(),
          started: boolean(),
          admission: keyword()
        }

  @doc """
  `close`, recording `uncertain`, the posts its runner names as uncertain
  (`Prima.Outcome`), in the terminal write that ends the row through it:
  completed, failed or uncertain, a result lost or a grant retired
  included.
  """
  @spec recording(t(), [Prima.Outcome.post()]) :: t()
  def recording(%__MODULE__{record: record} = close, uncertain) when is_list(uncertain),
    do: %{close | record: %{record | uncertain_posts: uncertain}}

  @doc """
  Close a run that returned `output`, the reagent's result in its JSON
  form, masked with `secrets`.

  The run completes with that result, whatever case it holds: an `err`
  the reagent returns is its result, never read for a failure, and its
  row keeps that it answered its error case (`Opus.Record.answered/1`),
  which the pages a person reads say first. Only a
  bound of CYFR's fails it: an output that exceeds the node's
  `max_response_size` or cannot be encoded closes the run failed. Answers the result — `%{status: :completed, output: masked,
  metadata: map, read_threads: [String.t()]}`, `read_threads` the run's
  read threads as the terminal transaction itself read them — or
  `{:error, message}`. A cancel, lapse or takeover that closed the row
  first leaves that row standing, and the answer is the row's, as
  `lost/1` answers it: a cancelled row answers its error, so no caller
  records a cancelled run as completed.
  A run whose athanor was archived while it ran is never answered as a
  success: its completion is refused (`Opus.Record.write_completed/2`),
  the row closes failed and the answer is `{:error, message}`.
  """
  @spec complete(t(), [String.t()], term()) ::
          {:ok, map()}
          | {:error, String.t() | {:uncertain, String.t()} | {:result_lost, String.t()}}
  def complete(%__MODULE__{} = close, secrets, output) do
    masked_output = SecretMasker.mask(output, secrets)

    with :ok <- check_response_size(close, secrets, masked_output),
         completed_record = Record.complete(close.record, masked_output),
         {:written, write_result, threads} <- completed_write(close, completed_record) do
      if write_result == {:error, :not_running},
        do: closed_after(close, completed_record),
        else: completed(close, completed_record, write_result, threads)
    end
  end

  defp completed(close, completed_record, write_result, threads) do
    if write_result == :ok, do: StepSpans.completed(close.step_spans)

    # The lifecycle telemetry follows the row: a completion is announced
    # only when its write committed; any other failed write is an audit
    # error.
    audit_error = audit_error(completed_record, write_result)
    if write_result == :ok, do: Telemetry.execute_stop(completed_record)

    result = %{
      status: :completed,
      output: completed_record.output,
      metadata: metadata(close, completed_record),
      # The read threads the terminal transaction read, else read as they
      # stand now.
      read_threads: threads || read_threads(close)
    }

    result =
      if audit_error, do: put_in(result, [:metadata, :audit_error], audit_error), else: result

    {:ok, result}
  end

  # The terminal event is the row's, published by the write that closed it;
  # the output this run produced is neither recorded nor answered.
  defp closed_after(close, completed_record) do
    Logger.info(
      "[Opus.Close] execution #{completed_record.id} finished after its row closed; " <>
        "the closed row stands"
    )

    closed_answer(close, "Execution closed before its result was written")
  end

  # A completion refused because the run's grant no longer stands was
  # closed failed by the record's write: its output is neither answered
  # nor announced as a success.
  defp completed_write(close, completed_record) do
    case Record.write_completed(completed_record, close.admission) do
      {:error, :not_standing} ->
        message = "Execution refused: its athanor is no longer active"
        Telemetry.execute_exception(Record.fail(close.record, message, :uncertain), message)
        {:error, message}

      {:ok, threads} ->
        {:written, :ok, threads}

      write_result ->
        {:written, write_result, nil}
    end
  end

  @doc """
  Close a run failed with `reason`, masked with `secrets`.

  `reason` is a crafted sentence, `{:asked, line}`, or an internal term. Each is
  recorded with its refusal class (`Opus.Record.fail/3`): a sentence is
  `internal`, any other reason its own class (`Sanctum.Refusals.classify/1`).
  A sentence is recorded as it is. Any other term is recorded as the
  sentence `Sanctum.Refusals.render/1` gives it — an internal one as the
  fixed sentence, logged by its shape. Answers `{:error, masked_message}`,
  or the refusal `fail/4` answers for its class.

  `{:asked, line}` is a run that stopped at a line no answer covers, its question
  left waiting on its recipient's screens (`Opus.Attempt`): it is recorded
  as `stopped_at_line/2`'s sentence, or for a visit's run (its root names
  a visitor, `Opus.Record.visitor/1`) as `visit_stopped_at_line/1`'s
  naming the owner, `confirmation_required`, and answers its caller that
  sentence in that class (`fail/4`). A child that stopped so ends its root with the same sentence
  as its own row closes: the root's attempt is released
  (`Opus.Attempt.release/2`), whatever the root's guest does with the
  refusal its invoke is answered, and the root's open descendants settle
  as any run's end settles them.
  """
  @spec fail(t(), [String.t()], term()) :: {:error, term()}
  def fail(%__MODULE__{} = close, secrets, reason) when is_binary(reason) do
    fail(close, secrets, reason, :internal)
  end

  def fail(%__MODULE__{} = close, secrets, {:asked, line}) do
    sentence = stopped_sentence(close.record, line)
    answer = fail(close, secrets, sentence, :confirmation_required)
    end_root(close.record, sentence)
    answer
  end

  def fail(%__MODULE__{} = close, secrets, reason) do
    %Prima.Refusal{class: class, message: message} = Sanctum.Refusals.classify(reason)
    fail(close, secrets, "Execution failed: #{message}", class)
  end

  @doc """
  Close the run failed with `sentence`, kept under the refusal class
  `class`: a run whose stop is told by another (a child's stop ending its
  root, `Opus.Attempt.release/3`) is kept under the class it stopped with,
  never one guessed from its sentence. One that stopped at a question
  (`confirmation_required`), and one whose call was not accepted, its
  function or an argument (`invalid_argument`), is answered in that class
  too, a `Prima.Refusal`, where a bare sentence would read as `internal`.
  """
  @spec fail(t(), [String.t()], String.t(), Prima.Refusal.class()) :: {:error, term()}
  def fail(%__MODULE__{} = close, secrets, sentence, class)
      when is_binary(sentence) and is_atom(class),
      do: close_failed(close, secrets, sentence, class)

  # What a run that ended at a question answers its caller, in its class.
  defp at_question(message),
    do: %Prima.Refusal{class: :confirmation_required, reason: :asked, message: message}

  # What a run closed failed in `class` answers its caller.
  defp in_class(message, :confirmation_required), do: at_question(message)

  defp in_class(message, :invalid_argument),
    do: %Prima.Refusal{class: :invalid_argument, reason: :call_refused, message: message}

  defp in_class(message, _class), do: message

  @doc """
  Close a run whose attempt ended before it closed the run itself: its
  message is "Execution attempt ended before it closed", or, where the
  kernel ended its runner for memory, `memory`'s cause (`:cap`, `:machine`
  or `:either`), that cause's sentence (`Opus.Lapse.ended_for_memory/1`).
  Either is CYFR's own, chosen by its argument's type and never given as
  text, and carries nothing the guest produced, so it needs no masking set.

  What the run did before its attempt ended is not known: a step past
  which nothing is replay-safe may have taken effect. The row closes
  failed with its attempt's outcome `uncertain`
  (`Opus.Record.write_uncertain/1`), and the answer is
  `{:error, {:uncertain, message}}`, never an ordinary failure.

  The write is fenced on the run's attempt. When the row is no longer
  running under it (the attempt wrote its terminal row before it ended, a
  cancel closed the row, a lapse closed it, or another attempt took it
  over), nothing is written and no failure telemetry fires, since the
  write that ended the row settled its descendants in its own
  transaction; and the answer is the row's: its result when it completed, its
  error when it was cancelled, and when it failed, as the attempt that
  ended it closed (`Opus.Record.ended_outcome/1`) — `{:uncertain, error}`
  for `uncertain` (a lapse's), `{:result_lost, error}` for `result_lost`,
  the error itself for `error`. A row still open under another attempt,
  one that cannot be read and a failed one whose attempt's outcome cannot
  be read answer `{:error, {:uncertain, message}}`. A boot that does not
  hold the control plane (`Arca.ControlPlane.held?/0`) writes nothing and
  answers the same way.
  """
  @spec lost(t(), :cap | :machine | :either | nil) ::
          {:ok, map()}
          | {:error, String.t() | {:uncertain, String.t()} | {:result_lost, String.t()}}
  def lost(close, memory \\ nil)

  def lost(%__MODULE__{} = close, nil),
    do: uncertain(close, "Execution attempt ended before it closed")

  def lost(%__MODULE__{} = close, cause) when cause in [:cap, :machine, :either],
    do: uncertain(close, Opus.Lapse.ended_for_memory(cause))

  @doc """
  Close a run its runtime abandoned at its time budget: the reagent was
  killed, and its native work may still run, so what the run did is not
  known. It closes as `lost/1` closes, failed with its attempt's outcome
  `uncertain`, under the runtime's message masked with `secrets`, and
  answers as `lost/1` answers: `{:error, {:uncertain, message}}`, or the
  row's own answer when it is no longer running under the attempt.
  """
  @spec abandoned(t(), [String.t()], String.t()) ::
          {:ok, map()}
          | {:error, String.t() | {:uncertain, String.t()} | {:result_lost, String.t()}}
  def abandoned(%__MODULE__{} = close, secrets, message) when is_binary(message),
    do: uncertain(close, SecretMasker.mask(message, secrets))

  defp uncertain(%__MODULE__{} = close, message) do
    with {:ended, message} <- stopped(close, message, :uncertain, &Record.write_uncertain/2),
         do: {:error, {:uncertain, message}}
  end

  @doc """
  Close a run whose time ended while a call of its waited at a question
  and of which nothing is in doubt (`Opus.Attempt` decides that): the call
  was never let through, so the run closes failed under
  `unanswered_sentence/1`, `confirmation_required`, its attempt's outcome
  `error`, and answers that sentence in that class, as `fail/4` does, or
  the row's own answer when it is no longer running under the attempt.
  `let_through` says whether another guarded call of the run was let
  through.
  """
  @spec unanswered(t(), boolean()) ::
          {:ok, map()}
          | {:error,
             Prima.Refusal.t()
             | String.t()
             | {:uncertain, String.t()}
             | {:result_lost, String.t()}}
  def unanswered(%__MODULE__{} = close, let_through) when is_boolean(let_through) do
    sentence = unanswered_sentence(let_through)

    with {:ended, message} <-
           stopped(close, sentence, :confirmation_required, &Record.write_failed/2),
         do: {:error, at_question(message)}
  end

  @doc """
  What a run that ended at a question says, on its row and to its caller:
  the call it waited on was not done, and, where another call of its was
  let through (`let_through`), before the question or while it waited,
  that such calls stand, so no reader takes the run for one that did
  nothing. It names no cause: a run is ended by its time, and may be by
  another stop its runner reports after that time.
  """
  @spec unanswered_sentence(boolean()) :: String.t()
  def unanswered_sentence(false),
    do: "The run ended while it waited for an answer, so the call it waited on was not done."

  def unanswered_sentence(true),
    do: unanswered_sentence(false) <> " Its other calls that were let through stand."

  # The terminal write of a run its runner stopped or lost, fenced on its
  # attempt: the message it ended with, or the row's own answer when
  # another write ended it or this boot does not hold the control plane.
  defp stopped(%__MODULE__{record: record} = close, message, class, write) do
    if Arca.ControlPlane.held?(record.instance) do
      failed_record = Record.fail(record, message, class)

      case write.(failed_record, close.admission) do
        {:error, :not_running} ->
          closed_answer(close, message)

        written ->
          {:error, message} = ended_failed(failed_record, written, message)
          {:ended, message}
      end
    else
      closed_answer(close, message)
    end
  end

  # The read threads of the run `close` ends (`Arca.Execution.read_threads/2`),
  # read after its terminal write, for the result its caller is handed;
  # ones that cannot be read are none.
  defp read_threads(%__MODULE__{ctx: ctx, record: record}) do
    case Arca.Execution.read_threads(Sanctum.Context.actor(ctx), record.id) do
      {:ok, ids} -> ids
      {:error, _unread} -> []
    end
  end

  # The row is read with the host-side context of its own terminal writes:
  # a child admitted on the guest plane cannot read it with its own.
  defp closed_answer(%__MODULE__{record: record} = close, message) do
    case Record.reread(record) do
      {:ok, %Record{status: :completed} = row} ->
        {:ok,
         %{
           status: :completed,
           output: row.output,
           metadata: metadata(close, row),
           read_threads: row.read_threads
         }}

      {:ok, %Record{status: :cancelled, error: error}} ->
        {:error, error || "Execution cancelled"}

      {:ok, %Record{status: :failed, error: error} = row} ->
        error = error || "Execution failed"

        case Record.ended_outcome(row) do
          {:ok, "error"} -> {:error, error}
          {:ok, "result_lost"} -> {:error, {:result_lost, error}}
          _uncertain_or_unread -> {:error, {:uncertain, error}}
        end

      _open_elsewhere_or_unread ->
        {:error, {:uncertain, message}}
    end
  end

  @doc """
  What a run of `reference` that stopped at `line`, which no answer
  covers, says on its row and to its caller: the one sentence the command
  line and an MCP client print as they print any refusal
  (`Prima.Question.Line.stopped/2`).
  """
  @spec stopped_at_line(String.t(), Line.t()) :: String.t()
  def stopped_at_line(reference, line) do
    {:ok, %Prima.EntryRef{name: name}} = Prima.EntryRef.parse(reference)
    "The run " <> Line.stopped(name, line)
  end

  @doc """
  What a visit's run that stopped at a line no answer covers says, on its
  row and to the visitor whose page called it: its question went to the
  owner, named `owner` as people are named
  (`Sanctum.Tenancy.Users.public_name/2`), never "your screens". It is
  stored with the run for good, so it says what happened and never that
  anything still waits: whether the question waits is the store's pending
  question, read where it is shown.
  """
  @spec visit_stopped_at_line(String.t()) :: String.t()
  def visit_stopped_at_line(owner) when is_binary(owner),
    do: "Stopped at a question for #{owner}: the question went to their screens."

  # The sentence a run that stopped at a line closes with: a visit's names
  # its owner, read once here; a root that cannot be read may be a visit's,
  # so its sentence names nobody and nothing the run asked for.
  defp stopped_sentence(%Record{} = record, line) do
    case Record.visitor(record) do
      {:ok, visitor} when is_binary(visitor) ->
        visit_stopped_at_line(Sanctum.Tenancy.Users.public_name(record.instance, record.user_id))

      {:ok, nil} ->
        stopped_at_line(record.reference, line)

      {:error, _unread} ->
        "The run stopped at a question, and its card went to the person who answers it."
    end
  end

  # A child of the run's root, its own row closed, ends the root with the
  # sentence and the class its own row closed with. The root's attempt is released by
  # its id in this CYFR; one no longer open (it ended, or the root is this
  # run) has nothing to end.
  defp end_root(%Record{parent_execution_id: nil}, _sentence), do: :ok

  defp end_root(%Record{instance: instance, root_execution_id: root}, sentence)
       when is_binary(root) do
    case Attempt.whereis(instance, root) do
      nil -> :ok
      pid -> _closed = Attempt.release(pid, sentence, :confirmation_required)
    end

    :ok
  end

  defp end_root(%Record{}, _sentence), do: :ok

  @doc """
  The failure message for an exception raised while admitting, running or
  closing a run. A `RuntimeError` or `ArgumentError` carries a sentence
  authored where it was raised; any other exception is logged with its
  stacktrace and reported as an internal error.
  """
  @spec exception_message(Exception.t(), Exception.stacktrace()) :: String.t()
  def exception_message(%RuntimeError{message: message}, _stacktrace),
    do: "Execution error: #{message}"

  def exception_message(%ArgumentError{message: message}, _stacktrace),
    do: "Execution error: #{message}"

  def exception_message(exception, stacktrace) do
    Logger.error(
      "[Opus.Close] execution raised: " <>
        Prima.LogFilter.format_exception(:error, exception, stacktrace)
    )

    "Execution error: the engine raised an internal error"
  end

  # The limits are set when policy is enforced; a close without them was
  # never admitted, and matching raises rather than substituting a ceiling.
  defp check_response_size(close, secrets, masked_output) do
    %Prima.Limits{max_response_size: max_response} = close.limits

    case Jason.encode(masked_output) do
      {:ok, output_json} when byte_size(output_json) > max_response ->
        close_failed(
          close,
          secrets,
          "Output size (#{byte_size(output_json)} bytes) exceeds maximum (#{max_response} bytes)",
          :rate_limited
        )

      {:ok, _output_json} ->
        :ok

      {:error, _} ->
        close_failed(close, secrets, "Output could not be serialized to JSON")
    end
  end

  defp audit_error(_record, :ok), do: nil

  # The result was answered and not retained: the record's write closed
  # the row failed and said so in its own log line.
  defp audit_error(record, {:error, {:result_lost, _reason} = lost}) do
    emit_audit_error(record, :completed, lost)
    Sanctum.Refusals.render(lost)
  end

  defp audit_error(record, {:error, reason}) do
    Logger.error(
      "[Opus.Close] Failed to write completed record #{record.id}: #{inspect(reason)}. " <>
        "Audit trail is incomplete — this execution will appear as 'running' in logs."
    )

    emit_audit_error(record, :completed, reason)
    Sanctum.Refusals.render(reason)
  end

  # The reason travels as data: `Arca.AuditHandler` redacts this metadata
  # by key on its way to the sinks, and key-based redaction cannot see
  # inside a string.
  defp emit_audit_error(record, phase, reason) do
    :telemetry.execute(
      [:cyfr, :opus, :audit_error],
      %{system_time: System.system_time()},
      %{execution_id: record.id, phase: phase, reason: reason}
    )
  end

  defp metadata(close, record) do
    %{
      execution_id: record.id,
      duration_ms: record.duration_ms,
      function: record.function,
      reference_digest: record.reference_digest,
      user_id: close.ctx.user_id,
      reference: record.reference,
      policy_applied: record.host_policy,
      signature_verified: close.signature_verified
    }
    |> put_present(:resolved_from, record.resolved_from)
    |> put_present(:resolver_digest, record.resolver_digest)
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc """
  The answer to a run an admission barrier refused before its row existed
  (`Arca.Execution.barrier_refusal?/1`): a child whose parent ended is
  refused with the sentence its caller is shown, and every other barrier's
  refusal is answered as itself.
  """
  @spec barred(atom()) :: {:error, atom() | String.t()}
  def barred(:parent_ended),
    do: {:error, "Execution refused: its parent execution is no longer running"}

  def barred(reason) when is_atom(reason), do: {:error, reason}

  # The terminal failure write. A row not yet admitted is admitted first,
  # so a refusal is on record like any other run, unless a barrier refuses
  # it.
  #
  # `class` is the refusal class the failure is kept under
  # (`Opus.Record.fail/3`): a producer's own sentence is `:internal`.
  defp close_failed(close, secrets, message, class \\ :internal)

  defp close_failed(%__MODULE__{started: false, record: record} = close, secrets, message, class) do
    case Record.write_started(close.ctx, record, close.admission) do
      {:ok, record} ->
        Telemetry.execute_start(record)
        close_failed(%{close | started: true, record: record}, secrets, message, class)

      {:error, reason} ->
        if Arca.Execution.barrier_refusal?(reason) do
          barred(reason)
        else
          Logger.error(
            "[Opus.Close] Failed to write started record #{record.id}: " <>
              "#{inspect(reason)}. Audit trail is incomplete — this execution will not " <>
              "appear in logs."
          )

          emit_audit_error(record, :started, reason)
          write_failed(%{close | started: true}, secrets, message, :unadmitted, class)
        end
    end
  end

  defp close_failed(close, secrets, message, class),
    do: write_failed(close, secrets, message, :admitted, class)

  defp write_failed(close, secrets, message, admitted, class) do
    message = SecretMasker.mask(message, secrets)
    failed_record = Record.fail(close.record, message, class)

    {:error, message} =
      ended_failed(
        failed_record,
        Record.write_failed(failed_record, close.admission),
        message,
        admitted
      )

    {:error, in_class(message, class)}
  end

  # What follows a failure's terminal write, whatever it answered: the
  # failure telemetry when the write committed (nothing when there was no
  # running row to close, an audit error when it failed). `admitted` says whether the row was
  # written at all: one whose admission failed has no row for the write
  # to close, which is not a cancel winning the race.
  defp ended_failed(failed_record, written, message, admitted \\ :admitted) do
    case written do
      :ok ->
        Telemetry.execute_exception(failed_record, message)

      {:error, :not_running} when admitted == :unadmitted ->
        Logger.error(
          "[Opus.Close] execution #{failed_record.id} was never admitted; " <>
            "its failure has no row to close"
        )

      {:error, :not_running} ->
        Logger.info(
          "[Opus.Close] execution #{failed_record.id} failed after cancel; " <>
            "the cancelled row stands"
        )

      {:error, reason} ->
        Logger.error(
          "[Opus.Close] Failed to write failed record #{failed_record.id}: " <>
            "#{inspect(reason)}. Audit trail is incomplete — this execution will appear " <>
            "as 'running' in logs."
        )

        emit_audit_error(failed_record, :failed, reason)
    end

    {:error, message}
  end
end
