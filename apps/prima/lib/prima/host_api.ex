# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.HostAPI do
  @moduledoc """
  What a runner asks of CYFR while it runs execution attempts, and what a
  worker service reports to CYFR. CYFR implements this behaviour; runners
  and worker services are its clients.

  ## A runner's calls

  Every callback but `c:runner_exited/5` and `c:report_events/2` answers a
  runner, for one attempt
  it runs. The call is signed with that attempt's call key
  (`Prima.WorkerAuth.host_call_header/3`), and its body and answer are
  sealed with the attempt's seal key (`Prima.WorkerAuth.seal_call/5`).
  Before a callback runs, CYFR verifies the header
  (`Prima.WorkerAuth.verify_host_call/5`), refuses a nonce already seen for
  the attempt on a call that is not idempotent, and, for every call but
  `c:attach/2`, checks that the attempt row is current, running, at the
  header's fence, on the header's boot and claimed by the header's runner.
  A call that fails any of those checks is answered `:lost`, and the
  runner stops the attempt's work; a call on an attempt whose row another
  write already ended (a cancel, a lapse, its parent's close) is answered
  `:ended`, `c:complete/2` and `c:fail/2` above all, and is never asked
  again.

  A callback receives the verified header as its `t:caller/0`. The tenant,
  execution, attempt and runner a call acts for come from the caller, never
  from its body.

  ## The worker service's reports

  `c:runner_exited/5` and `c:report_events/2` answer a worker service.
  Each report is signed with that worker service's own dispatch key
  (`Prima.WorkerAuth.report_header/3`) and verified with
  `Prima.WorkerAuth.verify_report/4`, so it speaks only for the runners of
  the worker service it names. A `runner_exited`'s `args` name the member
  the runner's attempts were issued by, beside the runner and the
  attempts, and a member that is not the one named lapses nothing: the
  attempts belong to the member holding them, as a host call's do. A
  `report_events`'s `args` name no member: its operator events are the
  deployment's, emitted by whichever member answers, and carry nothing
  that acts on an attempt.

  ## Retrying a lost answer

  A transport may lose an answer after CYFR acted. `retry/1` says what a
  client may do then, per callback (`t:retry/0`); `request_timeout_ms/1`
  bounds how long it waits for each answer, and `max_body_bytes/0` and
  `max_answer_bytes/0` bound what crosses in either direction. A retried
  call is a new call with a fresh nonce; only its effect is repeatable.

  ## An attached request's answer

  `c:attached_fetch/3` is answered in one of two ways, either side of its
  admission boundary: the point where CYFR has pinned the request's URL
  and resolved the credential it attaches. Before it, a refusal is an
  ordinary sealed answer, a guest error naming the request's `call_id`.
  After it, the answer is a stream of sealed frames
  (`Prima.WorkerAuth.seal_frame/7`): a `head`, zero or more `chunk`s and
  one `end` or `error`, and any failure from there on is an `error` frame.
  `request_timeout_ms/1` bounds the wait for the answer's beginning; the
  stream after it is bounded by the attempt's deadline and the grant's
  `max_response_size`. Its effect is an upstream request, so it is never
  retried.

  ## An ask

  `c:question_ask/3` and `c:question_wait/3` carry a reagent's ask before
  an action its manifest declares (`cyfr:host/ask`): the person's
  answer, or a permission's. The runner takes `ask_no` once for each call
  of the guest's `ask`, and the ask is keyed by the signed attempt and that
  number, so a repeat after a lost answer is answered what the first
  admitted, its decision or the same wait, and an ask paced by its root's
  allowance (`{:retry_after_ms, ms}`) is sent again, the same arguments
  under a fresh header, after so long. An ask still open is answered
  `:pending`, and the runner waits on it in calls of at most
  `max_question_wait_ms/0`, less than the request timeout. The runner
  loops itself, since a client repeats a lost answer once and never an
  answer CYFR gave: it stops when CYFR answers `:lost`, its attempt no
  longer live, or when the run's deadline ends the run. An answer
  crosses as `answer_to_wire/1` writes it. An unwatched run's ask that no
  standing answer covers is refused `asked`, as a guarded call is, and its
  run ends there.

  ## A guarded call's number

  The guarded calls, `c:egress_pin/3`, `c:attached_fetch/3`, `c:storage/3`,
  `c:oauth_token/3` and `c:secret_get/3`, each take one number, `ask_no`, from
  the run's ask counter, the one a guest's ask takes its number from,
  before the call's first decision, and carry it as a member of their args
  on every decision of that call, a repeat included (`valid_ask_no?/1`).
  CYFR binds the number at first sight to the operation and the digest of
  the request's stable members, every member but `ask_no`, `recheck` and
  `call_id`, and spends it at the decision that admits the call's effect:
  the keeper's recheck of a pinned request (its args with `recheck`
  true), the one admitting decision of every other call. Besides its own
  answers a guarded call may be refused by name (`t:line_refusal/0`), the
  refusal naming its `ask_no` beside it:

    * `asked` — a question with the call's number waits for the person.
      The runner waits on it with `c:question_wait/3` naming the number
      and repeats the call with the same number: the same args under a
      fresh header, an attached fetch's with a fresh `call_id`.
    * `line_denied` — the person said no; the call answers `line_denied`
      to its guest.
    * `spent` — the number already admitted its effect.
    * `call_mismatch` — the number is bound to another operation or
      request.

  An attached fetch's refusals are sealed and name its `call_id` beside
  `ask_no`.

  `secret_get` discloses one field of a credential need the reagent's
  manifest declares: its args are `ask_no` and `field`, the field's name,
  and it answers the field's value, `asked`, `line_denied`, or before any
  question a guest error whose message is the field, of type
  `secret_denied` for a field no declared need projects or
  `disclosure_refused` for a field of a need CYFR attaches and never
  discloses. Its effect is a disclosure, so it is never retried.
  """

  @typedoc """
  What a client may do when a call's answer is lost:

    * `:idempotent` — call again; the effect is the same.
    * `:outcome` — call again; a duplicate returns the outcome CYFR already
      recorded, never a second one.
    * `:keyed` — call again with the same caller-chosen key; CYFR answers
      the admission it already recorded under that key, never a second
      one.
    * `:never` — do not call again: the effect may have happened, and a
      repeat could act twice. The work ends `uncertain` unless the catalog
      declares the operation replay-safe.
  """
  @type retry :: :idempotent | :outcome | :keyed | :never

  @typedoc """
  The key a runner mints for a child before it asks CYFR to admit it:
  1 to 128 characters of unpadded base64url text, unique within the
  parent attempt (`valid_child_key?/1`). A lost `admit_child` answer is
  retried with the same key, and CYFR answers the child it already
  admitted under it.
  """
  @type child_key :: String.t()

  @typedoc """
  The vault entry a child's run uses: nil for none, or the name of one of
  the person's own vault entries, a name unique among the athanor's
  entries and held to the vault's name rule. It crosses as the
  `connection` member of an `admit_child` body's args, absent for nil.
  """
  @type connection :: String.t() | nil

  @typedoc """
  The memory limit a runner was ended at, as a worker service's report
  carries it: the runner's own bound (`:cap`), a limit above it
  (`:machine`), one its keeper could not lay to either (`:either`), or
  none (nil).
  """
  @type memory_end :: :cap | :machine | :either | nil

  @child_key ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @post_key @child_key

  @max_field_name_bytes 256

  @callbacks [
    :attach,
    :renew,
    :complete,
    :fail,
    :push_deltas,
    :oauth_token,
    :take_rate,
    :fetch_artifact,
    :storage,
    :admit_child,
    :tool_call,
    :record_denial,
    :release_child,
    :egress_pin,
    :attached_fetch,
    :question_ask,
    :question_wait,
    :secret_get,
    :runner_exited,
    :report_events
  ]

  @retries %{
    attach: :idempotent,
    renew: :idempotent,
    complete: :outcome,
    fail: :outcome,
    push_deltas: :never,
    oauth_token: :never,
    take_rate: :never,
    fetch_artifact: :idempotent,
    storage: :never,
    admit_child: :keyed,
    tool_call: :never,
    record_denial: :never,
    release_child: :idempotent,
    egress_pin: :idempotent,
    attached_fetch: :never,
    question_ask: :keyed,
    question_wait: :idempotent,
    secret_get: :never,
    runner_exited: :idempotent,
    report_events: :never
  }

  # A `report_events` batch: at most this many records, each an `event`
  # frame's members, whose line spans at most
  # `Prima.RunnerControl.max_event_line_bytes/0`, so the largest batch
  # fits a host call's body with room for its envelope.
  @max_report_events 64
  @max_event_record_bytes Prima.RunnerControl.max_event_line_bytes() + 1

  if @max_report_events * @max_event_record_bytes + 1024 >
       Prima.Limits.default_max_request_size() do
    raise CompileError, description: "a report_events batch would not fit a host call's body"
  end

  # The longest a `question_wait` may wait for an answer: the header window
  # less the margin a slow host's answer needs, so the wait ends inside the
  # call's request timeout.
  @max_question_wait_ms 20_000
  @unanswered [:invalid, :unavailable]

  # 2^53 − 1: the largest integer every JSON reader holds exactly.
  @max_ask_no 9_007_199_254_740_991

  @doc "The callbacks, as `retry/1` and `request_timeout_ms/1` name them."
  @spec callbacks() :: [atom()]
  def callbacks, do: @callbacks

  @doc """
  The callbacks a worker service makes as its own reports, signed under
  its dispatch key and naming no attempt: no runner makes either.
  """
  @spec reports() :: [atom()]
  def reports, do: [:runner_exited, :report_events]

  @doc "What a client may do when `callback`'s answer is lost (`t:retry/0`)."
  @spec retry(atom()) :: retry()
  def retry(callback) when is_map_key(@retries, callback), do: Map.fetch!(@retries, callback)

  @doc """
  The most milliseconds a `c:question_wait/3` may ask to wait,
  #{@max_question_wait_ms}: less than `request_timeout_ms(:question_wait)`,
  so the host answers within the time its client waits.
  """
  @spec max_question_wait_ms() :: pos_integer()
  def max_question_wait_ms, do: @max_question_wait_ms

  @doc """
  An ask's answer as it crosses: `"allowed"`, `"denied"`, or
  `{"none": reason}` with `reason` `invalid` or `unavailable`.
  """
  @spec answer_to_wire(question_answer()) :: String.t() | map()
  def answer_to_wire(:allowed), do: "allowed"
  def answer_to_wire(:denied), do: "denied"

  def answer_to_wire({:none, reason}) when reason in @unanswered,
    do: %{"none" => Atom.to_string(reason)}

  @doc "The answer `answer_to_wire/1` wrote, or `:error` for anything else."
  @spec answer_from_wire(term()) :: {:ok, question_answer()} | :error
  def answer_from_wire("allowed"), do: {:ok, :allowed}
  def answer_from_wire("denied"), do: {:ok, :denied}

  def answer_from_wire(%{"none" => reason} = wire) when map_size(wire) == 1 do
    case Enum.find(@unanswered, &(Atom.to_string(&1) == reason)) do
      nil -> :error
      reason -> {:ok, {:none, reason}}
    end
  end

  def answer_from_wire(_wire), do: :error

  @memory_ends %{"cap" => :cap, "machine" => :machine, "either" => :either}

  @doc """
  A report's args with the memory limit that ended its runner
  (`t:memory_end/0`) as their `memory` member, `"cap"`, `"machine"` or
  `"either"`; nil adds none.
  """
  @spec put_memory_end(map(), memory_end()) :: map()
  def put_memory_end(args, nil) when is_map(args), do: args

  def put_memory_end(args, memory) when is_map(args) and memory in [:cap, :machine, :either],
    do: Map.put(args, "memory", Atom.to_string(memory))

  @doc """
  The memory limit a report's args name: nil where they carry no
  `memory` member, the limit for one of `"cap"`, `"machine"` and
  `"either"`, and `:error` for a member of any other value, null included.
  """
  @spec read_memory_end(map()) :: {:ok, memory_end()} | :error
  def read_memory_end(args) when is_map(args) do
    case Map.fetch(args, "memory") do
      :error ->
        {:ok, nil}

      {:ok, memory} when is_map_key(@memory_ends, memory) ->
        {:ok, Map.fetch!(@memory_ends, memory)}

      {:ok, _other} ->
        :error
    end
  end

  @doc """
  The most operator events one `c:report_events/2` batch carries,
  #{@max_report_events}, each within an `event` frame's line, so the
  largest batch fits a host call's body.
  """
  @spec max_report_events() :: pos_integer()
  def max_report_events, do: @max_report_events

  @doc """
  The args of a `report_events` batch carrying `events`, each an `event`
  frame's message (`Prima.RunnerControl`): `{"events": [record, ...]}`,
  each record the frame's `name`, `measurements` and `metadata` in wire
  order. Raises for no event, more than `max_report_events/0`, or one the
  roster refuses, since they are the caller's own data.
  """
  @spec report_events_args([Prima.RunnerControl.event(), ...]) :: map()
  def report_events_args(events)
      when is_list(events) and events != [] and length(events) <= @max_report_events,
      do: %{"events" => Enum.map(events, &Prima.RunnerControl.event_record/1)}

  @doc """
  The events a `report_events` batch's args carry, each read by the
  roster as an `event` frame's members are (`Prima.RunnerControl.read_event/1`),
  or `:error` for args that are not exactly `events`, a list of one to
  `max_report_events/0` records each of which reads: the batch is read
  whole or refused whole.
  """
  @spec read_events(term()) :: {:ok, [Prima.RunnerControl.event(), ...]} | :error
  def read_events(%{"events" => records} = args)
      when map_size(args) == 1 and is_list(records) and records != [] and
             length(records) <= @max_report_events do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, read} ->
      case Prima.RunnerControl.read_event(record) do
        {:ok, event} -> {:cont, {:ok, [event | read]}}
        {:error, _reason} -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      :error -> :error
    end
  end

  def read_events(_args), do: :error

  @doc "Every value a report's `memory` member may carry."
  @spec memory_ends() :: [String.t(), ...]
  def memory_ends, do: Map.keys(@memory_ends)

  @doc """
  What an outcome's uncertain posts (`Prima.Outcome`) may name as their
  `op`: `fetch`, a request on its relay (`Prima.RunnerRelay`), keyed by its
  `call_id` or, for a pinned one, its pin's `id`; then each callback of the
  `:never` class a runner posts as a host call, keyed by the nonce its
  header carried. A runner names a call still waiting for its answer, or
  whose answer was lost or came after it stopped waiting, and a fetch whose
  end had not reached it when its attempt closed: what each did is not
  known to it.

  The calls are derived from what a runner can post: the operations a
  relay's `host_call` names (`Prima.RunnerRelay.ops/0`) but any the relay
  closes on (a close code of `Prima.RunnerRelay.close_codes/0`, as
  `take_rate`, the worker service's own), so the list names no operation a
  runner cannot post.
  """
  @spec uncertain_ops() :: [String.t(), ...]
  def uncertain_ops do
    closes = Enum.map(Prima.RunnerRelay.close_codes(), &elem(&1, 0))

    calls =
      for op <- Prima.RunnerRelay.ops(),
          retry(op) == :never,
          name = Atom.to_string(op),
          name not in closes,
          do: name

    ["fetch" | calls]
  end

  @doc """
  The uncertain posts an outcome's `uncertain` member carries, each
  `{"op", "key"}` and nothing else, its `op` one of `uncertain_ops/0` and
  its `key` 1 to 128 characters of unpadded base64url text, as
  `%{op: op, key: key}`; or `:error`, the list read whole or refused whole.
  """
  @spec read_uncertain(term()) :: {:ok, [Prima.Outcome.post()]} | :error
  def read_uncertain(posts) when is_list(posts) do
    ops = uncertain_ops()

    Enum.reduce_while(posts, {:ok, []}, fn
      %{"op" => op, "key" => key} = post, {:ok, read}
      when map_size(post) == 2 and is_binary(key) ->
        if op in ops and Regex.match?(@post_key, key),
          do: {:cont, {:ok, [%{op: op, key: key} | read]}},
          else: {:halt, :error}

      _post, _read ->
        {:halt, :error}
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      :error -> :error
    end
  end

  def read_uncertain(_posts), do: :error

  @doc """
  The outcome the callback `op` (`:complete` or `:fail`) carries, read
  whole: its status's own members and no other, or `:error`. `complete`
  takes `completed`, with its `output`; `fail` takes `failed`, with its
  `error` and whether the runner stopped it (`abandoned`), and `refused`,
  with its `error` and no uncertain post, for a call the runner refused
  before anything of the reagent ran. A status read here by no name is refused, so one a newer
  runner closes with is never taken for another: a status is added at the
  wire's version, and a member of one that stands is not.
  `tests/fixtures/host_api.json`'s `outcome_cases` hold each.
  """
  @spec read_outcome(:complete | :fail, term()) :: {:ok, Prima.Outcome.t()} | :error
  def read_outcome(op, %{"uncertain" => uncertain} = wire) do
    with {:ok, %Prima.Outcome{} = outcome} <- ended(op, Map.delete(wire, "uncertain")),
         {:ok, posts} <- read_uncertain(uncertain),
         true <- outcome.status != :refused or posts == [] do
      {:ok, %{outcome | uncertain: posts}}
    else
      _unread -> :error
    end
  end

  def read_outcome(_op, _wire), do: :error

  defp ended(:complete, %{"status" => "completed", "output" => output} = wire)
       when map_size(wire) == 5,
       do: ended(wire, :completed, output: output)

  defp ended(:fail, %{"status" => "failed", "error" => error, "abandoned" => abandoned} = wire)
       when map_size(wire) == 6 and is_binary(error) and is_boolean(abandoned),
       do: ended(wire, :failed, error: error, abandoned: abandoned)

  defp ended(:fail, %{"status" => "refused", "error" => error} = wire)
       when map_size(wire) == 5 and is_binary(error),
       do: ended(wire, :refused, error: error)

  defp ended(_op, _wire), do: :error

  defp ended(%{"execution_id" => id, "attempt" => attempt, "fence" => fence}, status, said)
       when is_binary(id) and is_binary(attempt) and is_integer(fence) and fence > 0 do
    {:ok,
     struct!(
       Prima.Outcome,
       [execution_id: id, attempt: attempt, fence: fence, status: status, uncertain: []] ++ said
     )}
  end

  defp ended(_wire, _status, _said), do: :error

  @doc """
  Whether `ask_no` is a guarded call's number as it crosses: an integer
  from 1 to 2^53 − 1, the largest every JSON reader holds exactly.
  """
  @spec valid_ask_no?(term()) :: boolean()
  def valid_ask_no?(ask_no), do: is_integer(ask_no) and ask_no in 1..@max_ask_no

  @doc "Whether `key` is a well-formed `t:child_key/0`."
  @spec valid_child_key?(term()) :: boolean()
  def valid_child_key?(key) when is_binary(key), do: Regex.match?(@child_key, key)
  def valid_child_key?(_key), do: false

  @doc """
  Whether `name` is a field name a `secret_get` may ask for: 1 to 256
  bytes of UTF-8 without a control character. The name is the guest's,
  so a runner sends no other, and CYFR records no other.
  """
  @spec valid_field_name?(term()) :: boolean()
  def valid_field_name?(name) when is_binary(name) do
    byte_size(name) in 1..@max_field_name_bytes and String.valid?(name) and
      not String.match?(name, ~r/[\x00-\x1F\x7F]/)
  end

  def valid_field_name?(_name), do: false

  @doc """
  How long a client waits for `callback`'s answer, in milliseconds, before
  it treats the answer as lost: the host-call header window for every
  call, so a late answer never verifies as fresh. For `attached_fetch` it
  bounds the wait for the answer's beginning, a refusal or the first
  frame; for `question_wait` it exceeds the longest wait a call may ask
  (`max_question_wait_ms/0`).
  """
  @spec request_timeout_ms(atom()) :: pos_integer()
  def request_timeout_ms(callback) when is_map_key(@retries, callback),
    do: Prima.WorkerAuth.window_ms()

  @doc "The most bytes a host call's body may carry."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: Prima.Limits.default_max_request_size()

  @doc "The most bytes a host call's answer may carry."
  @spec max_answer_bytes() :: pos_integer()
  def max_answer_bytes, do: Prima.Limits.default_max_response_size()

  @doc """
  The most bytes a host call's answer text may have and still reach its
  runner: sealed (`Prima.WorkerAuth.sealed_bytes/1`), it is held to every
  bound on its way, `max_answer_bytes/0` as CYFR answers it and the body
  its runner's relay frame carries
  (`Prima.RunnerRelay.max_answer_body_bytes/0`).
  """
  @spec max_answer_text_bytes() :: pos_integer()
  def max_answer_text_bytes do
    max = min(max_answer_bytes(), Prima.RunnerRelay.max_answer_body_bytes())

    # Sealing only lengthens an answer, so the longest whose seal fits is
    # at most three quarters of the bound.
    Enum.find(div(3 * max, 4)..0//-1, &(Prima.WorkerAuth.sealed_bytes(&1) <= max))
  end

  @doc """
  The most bytes a reagent may have and still reach its runner, which
  fetches it as one `c:fetch_artifact/2` answer: the bytes in standard
  base64 as the answer's `ok` value (`Prima.WorkerWire.ok/1`), within
  `max_answer_text_bytes/0`. Registration admits no larger reagent
  (`Prima.Wasm`).
  """
  @spec max_artifact_bytes() :: pos_integer()
  def max_artifact_bytes do
    opening = byte_size(Jason.encode!(Prima.WorkerWire.ok("")))
    div(max_answer_text_bytes() - opening, 4) * 3
  end

  alias Prima.Assignment
  alias Prima.Delta
  alias Prima.Outcome
  alias Prima.WorkerAuth

  @typedoc """
  A verified call: its header's fields (`Prima.WorkerAuth.host_call/0`),
  the attempt it is made for and the runner presenting it, and, as
  `:instance`, the CYFR whose opening verified it.
  """
  @type caller :: %{required(:instance) => Prima.Instance.t(), optional(atom()) => term()}

  @typedoc """
  A refusal every runner call may answer. `:lost`: the attempt is not
  current, running, at the caller's fence and claimed by the caller's
  runner, and the runner stops its work. `:ended`: another write already
  ended the attempt's row (a cancel, a lapse, its parent's close), which
  recorded its end; final, so the call is never asked again.
  `:unavailable`: CYFR's store could not answer; the runner may retry, and
  keeps working only while the lease it last held still holds.
  """
  @type refusal :: :lost | :ended | :unavailable

  @typedoc """
  A refusal the runner hands its guest: its type and sentence, and for a
  `setup_required` refusal its remediation. The
  runner hands them on as the `kind`, `message` and `remediation` of its
  error's refusal record (`cyfr:host/types.refusal`).
  """
  @type guest_error ::
          {:guest_error, type :: String.t(), message :: String.t()}
          | {:guest_error, type :: String.t(), message :: String.t(), remediation :: map()}

  @typedoc """
  How an attached request is refused before its admission boundary: a
  guest error whose type is the reason. That is a credential refusal of
  `Prima.Refusal.credential_reasons/0`, `invalid_request`, an egress
  refusal a guest's own fetch would get (`method_blocked`,
  `scheme_blocked`, `domain_blocked`, `private_ip_blocked`, `dns_error`),
  `rate_limited`, or `request_too_large` for a request past the grant's
  `max_request_size`. On the wire it names the request's `call_id`.
  """
  @type attached_refusal :: {:guest_error, type :: String.t(), message :: String.t()}

  @typedoc """
  Writes one sealed answer frame (`Prima.WorkerAuth.seal_frame/7`) of an
  attached request to its runner, answering `:ok`, or why it could not.
  """
  @type emit :: (binary() -> :ok | {:error, term()})

  @typedoc """
  What an ask is answered: allowed or denied, by the person or a
  permission of theirs, or none, with why: the request or its action is
  wrong (`:invalid`), or CYFR could not ask or record just now
  (`:unavailable`).
  """
  @type question_answer :: :allowed | :denied | {:none, :invalid | :unavailable}

  @typedoc """
  A guarded call refused by its number, the answer naming the call's
  `ask_no` beside the refusal (the module doc's "A guarded call's
  number"): its question waits for the person (`:asked`), the person said
  no (`:line_denied`), the number already admitted its effect (`:spent`),
  or the number is bound to another operation or request
  (`:call_mismatch`).
  """
  @type line_refusal :: :asked | :line_denied | :spent | :call_mismatch

  @typedoc """
  What a `c:question_ask/3` answers: the ask's answer, `:pending` while
  its question is open, or `{:retry_after_ms, ms}` when the root's
  allowance has no room, to be sent again after `ms`.
  """
  @type question_asked ::
          {:answer, question_answer()} | :pending | {:retry_after_ms, pos_integer()}

  @typedoc "An ask's request: a declared action's name, its summary and its operation."
  @type question_request :: %{action: String.t(), summary: String.t(), operation: String.t()}

  @typedoc """
  One attempt's lease renewal: its new expiry in Unix ms, or its loss. A
  cancel is a terminal write on the row, so a cancelled attempt renews as
  lost.
  """
  @type renewal :: {:ok, lease_until :: non_neg_integer()} | :lost

  @typedoc """
  An admitted child, as its runner is answered: `"assignment"`, its
  assignment, already claimed for the calling runner; `"attempt_keys"`,
  its attempt's keys sealed with the calling attempt's seal key
  (`Prima.WorkerAuth.seal_attempt_keys/3`); and `"input"`, the JSON text
  of the call document it was admitted with (`Prima.Call`), the bytes the
  assignment's `input_digest` binds. It carries no credential: only the
  child's own attempt hands one to its run, at a credential line.
  """
  @type child :: %{required(String.t()) => String.t()}

  @type storage_op :: :read | :write | :append | :list | :delete | :exists

  @doc """
  Claim an assignment for the caller's runner, answering an empty map: no
  credential is handed over at attach (`secret_get` discloses a field,
  `c:oauth_token/3` a token, each once its line is answered).

  CYFR verifies the token (`Prima.Assignment.verify/3`), checks that it names
  the caller's attempt and generation and is addressed to the caller's
  worker service and boot, and claims the attempt row: running, at the assignment's
  fence and unclaimed. An attach from the runner that
  already holds the claim answers as the first did; one from any other
  runner is `:replayed`. On success CYFR keeps the verified assignment,
  its authority and the attempt's masking set until the attempt's
  terminal write.
  """
  @callback attach(caller(), Assignment.token()) ::
              {:ok, %{}} | {:error, refusal() | Assignment.refusal() | :replayed}

  @doc """
  Renew the leases of attempts the caller's runner holds (its own attempt
  and the children it runs), answering each attempt's renewal by attempt
  id. An attempt the runner does not hold is `:lost`.
  """
  @callback renew(caller(), attempts :: [String.t()]) ::
              {:ok, %{optional(String.t()) => renewal()}} | {:error, refusal()}

  @doc """
  Close the caller's attempt as completed. CYFR waits for the attempt's
  in-flight `c:push_deltas/2`, releases the deltas it holds back, masks the
  output, checks it against the node's response size, stages it and writes
  the terminal row. Answers the output as recorded, masked, which is what
  the runner hands onward (to a parent guest), or `{:failed, message}` when
  CYFR closed the attempt as failed instead: the output was too large or
  could not be retained. The outcome's uncertain posts are recorded in the
  same terminal write, whichever way it closes.
  """
  @callback complete(caller(), Outcome.t()) ::
              {:ok, output :: term()} | {:error, refusal() | {:failed, String.t()}}

  @doc """
  Close the caller's attempt as failed with the outcome's error. CYFR waits
  for the attempt's in-flight `c:push_deltas/2` and releases the deltas it
  holds back, then writes the terminal row, with the outcome's uncertain
  posts, and fails the attempt's children. Answers the failure as
  recorded, masked, which is what the runner hands onward (to a parent
  guest).
  """
  @callback fail(caller(), Outcome.t()) :: {:ok, message :: String.t()} | {:error, refusal()}

  @doc """
  Deliver the caller's guest events, in the order they were emitted. A
  runner keeps one `push_deltas` in flight per attempt and batches the
  events that arrive meanwhile. Answers one reply per delta, in order, a
  JSON text (`Prima.WitResponse`): `{"ok": true, "sequence": seq}` naming
  the sequence CYFR assigned the last event that delta released,
  `{"ok": true}` acknowledging an event held back whole, or the refusal
  `{"error": {"type", "message"}}`, which the runner hands its guest's
  `emit` as its error's refusal record. A delta carries no identity, so a batch is never sent again
  (`:never`): one whose answer was lost may already be on the stream and
  charged, and each of its emits is answered uncertain.
  """
  @callback push_deltas(caller(), [Delta.t()]) :: {:ok, [String.t()]} | {:error, refusal()}

  @doc """
  Dispense an OAuth access token for `provider` from the entry the
  person's answer to the line of the provider's need chose, charged to
  the reagent's `oauth:` rate. The need is the first by name of the
  provider's declared needs that the reagent reads itself (one declaring
  no `attach`, or `disclose`). CYFR adds the token to the attempt's
  masking set. A guarded call: its args are `provider` and its `ask_no`,
  and it may be refused by its number (`t:line_refusal/0`); before any
  question a provider no declared need names is the guest error
  `oauth_error`, and one whose every need CYFR attaches and never
  discloses `disclosure_refused` with the provider as its message,
  recorded for the attempt as `c:secret_get/3`'s refusals are.
  """
  @callback oauth_token(caller(), ask_no :: pos_integer(), provider :: String.t()) ::
              {:ok, String.t()} | {:error, refusal() | guest_error() | line_refusal()}

  @doc """
  Take one request from the caller's consented rate for `bucket` (such as
  `http:<reagent ref>`), before the runner makes the request it limits.
  """
  @callback take_rate(caller(), bucket :: String.t()) ::
              :ok | {:error, refusal() | guest_error()}

  @doc "The bytes of the reagent's artifact with `digest`, for a runner whose cache lacks it."
  @callback fetch_artifact(caller(), digest :: String.t()) ::
              {:ok, binary()} | {:error, refusal() | :not_found}

  @doc """
  Run the caller's guest storage operation in the caller's athanor: `args`
  are the guest request's members other than `action`, and the call's
  `ask_no`. CYFR checks the path, the consented storage scope and the
  athanor's usage. Answers the success response's members. A write,
  append or delete that may have landed is `:unanswered`: the runner is
  given no answer, so the guest's call ends with `cyfr:host`'s own error
  case `uncertain`, never a refusal that says nothing was written. A
  guarded call: it may be refused by its number (`t:line_refusal/0`).
  """
  @callback storage(caller(), storage_op(), args :: map()) ::
              {:ok, map()}
              | {:error, refusal() | guest_error() | line_refusal() | :unanswered}

  @doc """
  Admit a child the caller's guest runs (`invoke.run`): the reagent `ref`,
  through the edge named `need`, called with `function`, its canonical
  name (`Prima.TinctureWire.function_name?/1`), and `args`, a JSON object.
  The input CYFR admits for the child is the call document of `function`
  and `args` (`Prima.Call`); a `function` that is not a canonical name, or
  `args` that are not an object, is refused as the guest error
  `invalid_request`. CYFR steps the authority it holds for the caller's
  attempt, charges the root budget for the child, applies limits, rates,
  policy and attestation, writes the child's row under the caller's
  attempt and claims the child for the caller's runner, handing it no
  credential. A child is one async call: its guest awaits it or drops it.
  The child runs in the caller's runner, which closes its attempt; what
  the child holds goes back at its terminal write. The caller's attempt
  must be live: no cancel asked of it and its execution running.

  `child_key` is the runner's key for this child (`t:child_key/0`). A
  repeat under the caller's attempt with the same key answers the child
  already admitted under it, with the same assignment and sealed keys; a
  key whose child has already ended is refused `:lost`; a malformed key
  is refused as a guest error.

  `connection` is the vault entry the child's run uses
  (`t:connection/0`), named by the person's own entry, a self-call's
  as any child's. A name that is none of the person's own entries is
  refused as the guest error `connection_not_granted`, and no other entry
  is used in its place; one the vault's name rule refuses is refused
  `invalid_request`. A key names the connection its child was admitted
  with, so a repeat under it naming another is refused `invalid_request`
  before anything is answered from that child.
  """
  @callback admit_child(
              caller(),
              ref :: String.t(),
              need :: String.t() | nil,
              function :: String.t(),
              args :: map(),
              child_key(),
              connection()
            ) :: {:ok, child()} | {:error, refusal() | guest_error()}

  @doc """
  Run the catalog tool `name` with `args` for the caller's guest
  (`invoke.tool`). The body names the guest's tool, action and arguments
  apart (`name`, `action`, `args`); the host reads them as one operation
  (`Prima.OperationName.call/2`), so `args` here carry the action. It
  runs on the in-chain plane under the authority CYFR holds
  for the caller's attempt, with the caller's execution and attempt as its
  lineage. The caller's attempt must be live: no cancel asked of it and
  its execution running. A call whose handler stopped once it may have
  acted is `:unanswered`: the runner is given no answer, so the guest's
  call ends with `cyfr:host`'s own error case `uncertain`, never a refusal
  that says nothing was done.
  """
  @callback tool_call(caller(), name :: String.t(), args :: map()) ::
              {:ok, term()} | {:error, refusal() | guest_error() | :unanswered}

  @doc """
  Record a denial the runner made for the caller's reagent, as `attrs`'
  `type` and `message`: a refusal of the runner's own egress checks, by
  its refusal's kind and sentence, audited for the caller's attempt. A
  field `secret_get` refuses is CYFR's own to record, never the
  runner's.
  """
  @callback record_denial(caller(), attrs :: map()) :: :ok | {:error, refusal()}

  @doc """
  Give back a child the caller's runner was handed but could not start:
  its keys did not open, or it did not run here. The child is named by
  the `child_key` the runner admitted it under (`t:child_key/0`), which
  the runner holds whether or not an answer to its admission reached it.
  CYFR closes it failed and releases what it held, once, for the child of
  the caller's execution under that key that the caller's runner claims
  on its boot and that is still running; a child that already ended
  answers `:ok` as well, so a repeat is harmless. Any other key is
  `:lost`. A child the runner never gives back ends with its parent's
  terminal write.
  """
  @callback release_child(caller(), child_key()) :: :ok | {:error, refusal()}

  @doc """
  Pin the address the caller's guest may reach `url` at, for one request
  of the `purpose` `opts` names (`:fetch`, `:stream` or `:redirect`, and
  for a redirect `from`, the id of the pin the redirecting answer came
  from), under the call's number `ask_no`; `recheck` is the keeper's
  recheck of a request whose pin it holds, which spends that number. A
  guarded call: the pin carries its `ask_no`, and the call may be refused
  by its number. CYFR resolves the URL's host itself, refuses a metadata
  address before any policy, applies the private-address policy of the
  authority it holds for the caller's attempt, and answers the validated address
  with the URL's scheme, port and host and an expiry (`Prima.PinnedTarget`).
  The engine connects to exactly that address (`Prima.Network.pin/3`) and
  resolves nothing itself. A pin is only an address: the request it
  enables is still the guest's, charged and checked as the engine charges
  and checks it. Refused as `Prima.PinnedTarget.refusals/0` names, each a
  denial CYFR records for the attempt.
  """
  @callback egress_pin(
              caller(),
              url :: String.t(),
              opts :: [
                purpose: Prima.PinnedTarget.purpose(),
                from: String.t(),
                ask_no: pos_integer(),
                recheck: boolean()
              ]
            ) ::
              {:ok, Prima.PinnedTarget.t()} | {:error, refusal() | Prima.PinnedTarget.refusal()}

  @doc """
  Make the caller's guest's request `request` with the credential its
  connection's need is bound to attached by CYFR, writing the answer's
  frames with `emit`. CYFR reads the edge the node reached its need
  through from the authority it holds for the caller's attempt, checks the
  URL and method against the binding's destination, pins the URL once
  under that authority, takes the `http:` rate, resolves the credential,
  applies the need's attach rule and makes the request to exactly the
  pinned address, masking the attached value out of every frame. A
  refusal before the request is admitted is `{:error, attached_refusal}`
  and emits nothing; once admitted the answer is the frames `emit` wrote,
  a failure among them an `error` frame, and the call answers `:ok`. A
  guarded call: the request carries its `ask_no`, and a refusal by its
  number (`t:line_refusal/0`) names the request's `call_id` too.
  """
  @callback attached_fetch(caller(), request :: Prima.AttachedRequest.t(), emit()) ::
              :ok | {:error, refusal() | attached_refusal() | line_refusal()}

  @doc """
  Ask the caller's ask `ask_no` (a positive integer, once for each call of
  the guest's `ask`) with `request` (`t:question_request/0`). An ask
  already admitted under that number answers what it holds and spends
  nothing; the same number with another request is `none(invalid)`. An
  ask past its root's allowance is `{:retry_after_ms, ms}`. An unwatched
  run's ask that no standing answer covers is refused `:asked`, and its
  run ends there. The attempt must be live.
  """
  @callback question_ask(caller(), ask_no :: pos_integer(), question_request()) ::
              {:ok, question_asked()} | {:error, refusal() | :asked}

  @doc """
  Wait up to `max_wait_ms` (at most `max_question_wait_ms/0`) for the
  caller's ask `ask_no` to be decided: its answer, or `:pending`. The
  attempt must be live before the wait and after it, so an attempt
  stopped while it waited is `:lost`, or `:ended` when another write
  ended its row, and is handed no answer.
  """
  @callback question_wait(caller(), ask_no :: pos_integer(), max_wait_ms :: non_neg_integer()) ::
              {:ok, {:answer, question_answer()} | :pending} | {:error, refusal()}

  @doc """
  Disclose the field `field` (`valid_field_name?/1`) of a credential need
  the caller's reagent's manifest declares, under the call's number
  `ask_no`: the value of that field of the entry the person's answer
  chose, added to the attempt's masking set before it is answered. The
  need is the first by name of those holding the field that the reagent
  reads itself. A guarded call, refused by its number
  (`t:line_refusal/0`); before any question a field no declared need
  projects is the guest error `secret_denied`, and a field whose every
  need CYFR attaches and never discloses `disclosure_refused`, each with
  the field as its message and recorded for the attempt.
  """
  @callback secret_get(caller(), ask_no :: pos_integer(), field :: String.t()) ::
              {:ok, String.t()} | {:error, refusal() | guest_error() | line_refusal()}

  @doc """
  Report that the runner `runner` of the reporting worker service exited,
  with the attempts it was started with and had not closed. CYFR lapses
  each of them that was dispatched to the reporting service and boot, is
  claimed by that runner and is still running, and stops what it holds
  for each. A report always names the attempt the service assigned; one
  named alone that no runner took is closed failed at once. A report
  speaks for its own boot only: another boot of the
  same service lapses nothing, and neither does a member the report's
  `member` does not name. `refusal` is the code of the keeper's refusal
  of the runner after the service answered its start
  (`Prima.WorkerAPI.runner_refusal/1`), whose sentence an attempt the
  runner never took closes with; `nil` otherwise. `memory` is the memory
  limit the kernel ended the runner at (`t:memory_end/0`), whose sentence
  a run the runner held closes with (`Prima.Refusal`'s `{:memory, what,
  cause}`); `nil` for a runner that ended otherwise. It crosses as the
  `memory` member of the report's args, `"cap"`, `"machine"` or
  `"either"`, absent for nil; a report carrying any other is refused
  `lost`.
  """
  @callback runner_exited(
              report :: WorkerAuth.dispatch(),
              runner :: String.t(),
              attempts :: [String.t()],
              refusal :: String.t() | nil,
              memory :: memory_end()
            ) ::
              :ok | {:error, :unavailable}

  @doc """
  Report operator events the reporting worker service's runners sent, at
  most `max_report_events/0` in one batch (`report_events_args/1`), each
  an `event` frame the service read by `Prima.RunnerControl`'s roster.
  CYFR reads the batch whole, refusing it whole when any record is off
  the roster, and emits each event in order as
  `[:cyfr, :locus, :runtime | name's parts]`, its `system_time`
  (microseconds since the epoch here) in its own native unit and a status
  word as its atom. The report acts on no attempt and names no member.
  It is never sent again (`:never`): a batch whose answer was lost may
  have been emitted, and an event counted twice misleads more than one
  missed, so CYFR remembers its nonce and refuses its replay.
  """
  @callback report_events(
              report :: WorkerAuth.dispatch(),
              events :: [Prima.RunnerControl.event(), ...]
            ) :: :ok | {:error, :unavailable}
end
