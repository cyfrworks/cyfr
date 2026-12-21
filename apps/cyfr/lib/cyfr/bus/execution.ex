# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.Execution do
  @moduledoc """
  An execution's lifecycle on `Cyfr.Bus.executions/1`: admitted, completed,
  failed, or cancelled by a caller. The host's bridge builds it from the
  execution's lifecycle telemetry, taking only the fields below; `error`
  is a refusal's class and the cause it reads as (`causes/0`), never its
  sentence, which may carry a reagent's own words, nor an arbitrary
  term. `function` is the function the run calls. `started_at` is when
  the row was admitted and `ended_at` when it ended, nil while it runs.
  `origin` is who started a root
  (`Prima.Origin`), nil for a child and for a visit's root, `visitor_id` the person a visit's
  root runs for, on its start alone and nil for a run that is no visit,
  `retryable` whether `execution.retry` runs it again
  (`Opus.Record.retriable/1`), and `answered` the case a completed run's
  answer held, `"ok"` or `"err"` when the reagent answered its `result`'s
  error case (`Opus.Record.answered/1`), nil for a run that has not
  completed. The payload rides the owner's athanor's
  topic alone, and a stream's projection names the fields it hands on.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:started, :completed, :failed, :cancelled]
  @fields [
    :execution_id,
    :request_id,
    :parent_execution_id,
    :reference,
    :function,
    :duration_ms,
    :started_at,
    :ended_at,
    :error,
    :origin,
    :visitor_id,
    :retryable,
    :answered
  ]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind, :revision, :at | @fields]

  @type kind :: :started | :completed | :failed | :cancelled

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          revision: non_neg_integer(),
          at: DateTime.t(),
          execution_id: String.t() | nil,
          request_id: String.t() | nil,
          parent_execution_id: String.t() | nil,
          reference: String.t() | nil,
          function: String.t() | nil,
          duration_ms: non_neg_integer() | nil,
          started_at: DateTime.t() | nil,
          ended_at: DateTime.t() | nil,
          error: %{class: Prima.Refusal.class(), cause: atom()} | nil,
          origin: Prima.Origin.t() | nil,
          visitor_id: String.t() | nil,
          retryable: boolean() | nil,
          answered: String.t() | nil
        }

  # What each cause says of a run.
  @causes [
    failed: "The run failed.",
    cancelled: "The run was cancelled.",
    timed_out: "The run ran out of time.",
    refused: "The run was refused.",
    needs_setup: "The run needs a setup first.",
    stopped_at_question: "The run stopped at a question.",
    rate_limited: "The run reached a limit.",
    unavailable: "Something the run needs is unavailable.",
    bad_input: "The run was given input it could not use.",
    not_found: "Something the run names was not found.",
    uncertain: "The run's outcome is uncertain."
  ]

  # The causes that are no failure: the work was turned back for what it
  # was given, or stopped for the person's answer, and nothing broke. Each
  # has the words a page says of it, the canvas's own
  # (`seed/entries/local/t/canvas`, `SHORT_REASONS`).
  @no_failure [stopped_at_question: "Stopped at a question", bad_input: "Bad input"]

  @no_failure_words for {cause, words} <- @no_failure,
                        class <- Payload.classes(cause),
                        into: %{},
                        do: {class, words}

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  Every cause an error reads as, each with its readable sentence, in one
  order: the finite set a canvas lists and reads.
  """
  @spec causes() :: [{atom(), String.t()}]
  def causes, do: @causes

  @doc """
  The refusal classes that end a run, or a call, without a failure: an
  argument it could not use and a stop at a question. Such a run is kept
  as failed all the same. The one definition of them: what counts or
  lists failures leaves them out, and what shows one says `no_failure/1`.
  """
  @spec no_failure() :: [Prima.Refusal.class()]
  def no_failure, do: Map.keys(@no_failure_words)

  @doc """
  What an end in `class`, as a class or as a record stores it, is called
  when it is no failure (`no_failure/0`); nil for any other class and for
  none.
  """
  @spec no_failure(Prima.Refusal.class() | String.t() | nil) :: String.t() | nil
  def no_failure(class) do
    Enum.find_value(@no_failure_words, fn {no_failure, words} ->
      if to_string(class) == Atom.to_string(no_failure), do: words
    end)
  end

  @doc """
  An error as a run's record keeps it: its sentence and the refusal class
  it is kept under, for `new/3`'s `error`, or nil for none. A sentence kept
  with no class is a producer's own, `internal`.
  """
  @spec error(String.t() | nil, Prima.Refusal.class() | nil) :: Prima.Refusal.t() | nil
  def error(nil, _class), do: nil

  def error(message, class) when is_binary(message),
    do: %Prima.Refusal{class: class || :internal, reason: message, message: message}

  @doc """
  The payload for `actor`'s athanor. A kind outside `kinds/0` or a field
  this struct does not declare raises.
  `error` is a refusal's class and cause (`%{class, cause}`).
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields \\ %{}) do
    fields = Map.new(fields)

    fields = Payload.caused(fields, [:error])

    Payload.build(__MODULE__, [:revision, :at | @fields], Payload.stamped(fields), %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end
end
