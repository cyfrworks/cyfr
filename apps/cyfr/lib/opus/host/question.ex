# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.Question do
  @moduledoc """
  The host's side of a question: a reagent's ask (`cyfr:host/ask`,
  `question_ask` and `question_wait`) and the line a guarded call raises
  (`Prima.Question.Line`), each decided by `Sanctum.Questions`.

  `Opus.Host` verifies each call and reads its args before it reaches
  here. Every step runs under the calling runner's live attempt: an
  attempt with a cancel asked of it is `lost`, one whose row another
  write ended is `ended` (`Opus.Attempt.ended?/2`), and either is asked
  nothing.

  ## The number

  A guarded call and a guest's ask each take one number, `ask_no`, from
  the run's ask counter. The attempt binds the number at first sight, in
  its own serialized calls (`Opus.Attempt.call/4` with `{:line, ...}`),
  to the call's operation and the digest of its request: a later call
  naming the number with another operation or digest is `call_mismatch`,
  and one naming a spent number `spent`. A guest's ask is the operation
  `question_ask`, its digest `request_digest/3`; the same number with
  another request is answered `none(invalid)`, and an ask already
  admitted answers what its row holds and spends nothing. A declared ask
  takes one ask from its root's allowance at the number's first sight;
  with no room it is answered `{retry_after_ms}`, binds nothing, and the
  runner sends it again.

  ## The line

  `decide/3` is the attempt's one call into `Sanctum.Questions` for a
  number: the question with the call's number and digest, decided by a
  standing answer that covers its line for the run's exact caller, or
  opened for the run's person. A question that opens in a watched run
  answers `asked`, and the runner waits on it (`wait/3`) and repeats the
  call with the same number; in an unwatched run it opens `left`, the
  call is answered `asked`, and the attempt ends its run failed with that
  reason. A "this time only" answer covers the one call its number binds,
  until the call's effect spends the number.

  ## A wait

  `Sanctum.Questions.wait/4` by the attempt and the number, at most
  `Prima.HostAPI.max_question_wait_ms/0`, in the caller's process. The
  attempt is checked live before the wait and again after it, under a
  nonce of this step's own derived from the header's: an attempt stopped
  while it waited is `ended` (`lost` when its claim is gone), and is
  handed no allow.

  Nothing a request carries is logged.
  """

  alias Opus.Attempt
  alias Prima.Question.{Caller, Line}

  @typedoc """
  A line's request: the line, the card's summary and operation (masked by
  the attempt before anything is recorded, `masked` saying whether
  anything was), the call's digest, and for a credential line the entry
  the run names, or nil.
  """
  @type line_request :: %{
          line: Line.t(),
          summary: String.t(),
          operation: String.t(),
          masked: boolean(),
          request_digest: String.t(),
          connection: String.t() | nil
        }

  @typedoc """
  A credential line's need and the entry its answer chose: the need's
  name, provider, fields and scopes, and the person's own entry or a
  share offered to them.
  """
  @type credential :: %{
          need: String.t(),
          provider: String.t(),
          fields: [String.t()],
          scopes: [String.t()],
          entry: %{vault_entry_id: String.t()} | %{share_id: String.t()}
        }

  @typedoc """
  What a line is decided: allowed (for a credential line, with the entry
  its answer chose), denied, a question that waits for the person
  (`:pending`), one opened `left` in an unwatched run, or none, with why.
  """
  @type decision ::
          {:allowed, nil | %{vault_entry_id: String.t()} | %{share_id: String.t()}}
          | :denied
          | :pending
          | :left
          | {:none, :invalid | :unavailable}

  @doc """
  The digest of an ask's request, as `Sanctum.Questions` keys a retry by
  it: SHA-256, as lowercase hexadecimal, over its `action`, `summary` and
  `operation`, each prefixed with its UTF-8 byte length as an unsigned
  32-bit big-endian integer, taken before masking.
  """
  @spec request_digest(String.t(), String.t(), String.t()) :: String.t()
  def request_digest(action, summary, operation)
      when is_binary(action) and is_binary(summary) and is_binary(operation) do
    :sha256
    |> :crypto.hash([field(action), field(summary), field(operation)])
    |> Base.encode16(case: :lower)
  end

  defp field(text), do: [<<byte_size(text)::unsigned-big-32>>, text]

  @doc "Ask `request` (`action`, `summary`, `operation`) as the caller's ask `ask_no`."
  @spec ask(Attempt.caller(), pos_integer(), map()) ::
          {:ok, Prima.HostAPI.question_asked()} | {:error, term()}
  def ask(caller, ask_no, %{action: action, summary: summary, operation: operation}) do
    digest = request_digest(action, summary, operation)

    request = %{
      line: {:ask, action},
      summary: summary,
      operation: operation,
      masked: false,
      request_digest: digest,
      connection: nil
    }

    case Attempt.call(
           caller.instance,
           caller.execution_id,
           caller,
           {:line, ask_no, {:question_ask, digest}, request}
         ) do
      {:ok, {:retry_after_ms, ms}} -> {:ok, {:retry_after_ms, ms}}
      {:ok, :pending} -> {:ok, :pending}
      {:ok, {:allowed, _entry}} -> {:ok, {:answer, :allowed}}
      {:ok, :denied} -> {:ok, {:answer, :denied}}
      {:ok, {:none, reason}} -> {:ok, {:answer, {:none, reason}}}
      {:error, refusal} when refusal in [:call_mismatch, :spent] -> invalid()
      {:error, _refusal} = refused -> refused
    end
  end

  defp invalid, do: {:ok, {:answer, {:none, :invalid}}}

  @doc """
  Raise `request`'s line for the caller's guarded call `ask_no`, bound to
  `call` (its operation and digest), in the attempt: `:ok`, or for a
  credential line `{:ok, entry}`, once an answer covers it; otherwise the
  call's refusal by its number, `:asked`, `:line_denied`, `:spent` or
  `:call_mismatch`, or the attempt's own.
  """
  @spec line(Attempt.caller(), pos_integer(), Attempt.call(), line_request()) ::
          :ok | {:ok, map()} | {:error, term()}
  def line(caller, ask_no, call, request) do
    case Attempt.call(
           caller.instance,
           caller.execution_id,
           caller,
           {:line, ask_no, call, Map.put(request, :masked, false)}
         ) do
      {:ok, {:allowed, nil}} -> :ok
      {:ok, {:allowed, entry}} -> {:ok, entry}
      {:ok, :denied} -> {:error, :line_denied}
      {:ok, :pending} -> {:error, :asked}
      {:ok, {:none, _reason}} -> {:error, :unavailable}
      {:error, _refusal} = refused -> refused
    end
  end

  @doc """
  Raise the credential `line` (`{:credential, {need, subject}}` or
  `{:secret, need}`) of the declared `need` for the caller's guarded call
  `ask_no`, bound to `call`: the need with the entry the answer chose
  (`t:credential/0`), or the call's refusal as `line/4` answers it.
  """
  @spec credential(Attempt.caller(), pos_integer(), Attempt.call(), Line.t(), map()) ::
          {:ok, credential()} | {:error, term()}
  def credential(caller, ask_no, {_op, digest} = call, line, need) do
    request = %{
      line: line,
      summary: Line.encode(line),
      operation: Line.encode(line),
      request_digest: digest,
      connection: nil
    }

    case line(caller, ask_no, call, request) do
      {:ok, entry} ->
        {:ok,
         %{
           need: line_need(line),
           provider: need.provider,
           fields: need.fields,
           scopes: need.scopes,
           entry: entry
         }}

      :ok ->
        {:error, :unavailable}

      {:error, _refusal} = refused ->
        refused
    end
  end

  defp line_need({:secret, name}), do: name
  defp line_need({:credential, {name, _subject}}), do: name

  @doc "Wait up to `max_wait_ms` for the caller's ask `ask_no` to be decided."
  @spec wait(Attempt.caller(), pos_integer(), non_neg_integer()) ::
          {:ok, {:answer, Prima.HostAPI.question_answer()} | :pending} | {:error, term()}
  def wait(caller, ask_no, max_wait_ms) do
    with {:ok, run} <-
           Attempt.call(caller.instance, caller.execution_id, caller, {:question, nil}) do
      waited = Sanctum.Questions.wait(run.ctx, run.attempt, ask_no, max_wait_ms)

      with {:ok, _still_live} <-
             Attempt.call(
               caller.instance,
               caller.execution_id,
               step(caller, "wait"),
               {:question, nil}
             ) do
        {:ok, waited}
      end
    end
  end

  @doc """
  Decide `request`'s line for the run `question` (`t:Opus.Attempt.question/0`)
  under the number `ask_no`, as the module doc says. The attempt calls it
  in its own process, with the request's texts already masked.
  """
  @spec decide(map(), pos_integer(), line_request()) :: decision()
  def decide(question, ask_no, request) do
    case caller_text(question) do
      {:ok, caller} ->
        run = %{
          execution_id: question.execution_id,
          attempt_id: question.attempt,
          root_execution_id: question.root_execution_id,
          reagent_ref: question.entry_ref,
          release_digest: question.release_digest,
          caller: caller,
          deadline: question.deadline
        }

        case Sanctum.Questions.ask(question.ctx, run, ask_no, request) do
          {:answer, :allowed} -> {:allowed, nil}
          {:answer, {:allowed, entry}} -> {:allowed, entry}
          {:answer, :denied} -> :denied
          {:answer, {:none, reason}} -> {:none, reason}
          {:pending, _ref} -> :pending
          {:left, _ref} -> :left
        end

      :error ->
        {:none, :unavailable}
    end
  end

  @doc """
  The vault resource `credential`'s chosen entry is read through
  (`Sanctum.VaultReader`): the person's own entry or the share, projecting
  `field` alone for a secret, or the need's scopes for a token.
  """
  @spec resource(credential(), String.t() | nil) :: map()
  def resource(%{entry: entry} = credential, field) do
    projection =
      if field,
        do: %{fields: %{field => field}, scopes: []},
        else: %{fields: %{}, scopes: credential.scopes}

    case entry do
      %{vault_entry_id: id} -> %{scope: "athanor", entry_id: id, projection: projection}
      %{share_id: id} -> %{scope: "share", share_id: id, projection: projection}
    end
  end

  # The caller is the root's: a root's own record carries it, and a child,
  # which records none, reads its root's row (`Opus.Record.caller/1`).
  defp caller_text(question) do
    case Opus.Record.caller(question.record) do
      {:ok, caller} -> {:ok, Caller.encode(caller)}
      {:error, _unreadable} -> :error
    end
  end

  defp step(caller, name), do: %{caller | nonce: caller.nonce <> "/question-" <> name}
end
