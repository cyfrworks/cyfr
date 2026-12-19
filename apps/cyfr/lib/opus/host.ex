# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host do
  @moduledoc """
  Where a runner's host calls reach CYFR: `attach`, `renew`, `complete`,
  `fail`, `push_deltas`, `oauth_token`, `take_rate`, `storage`,
  `fetch_artifact`, `record_denial`, `admit_child`, `tool_call`,
  `release_child`, `egress_pin`, `attached_fetch`, `question_ask`,
  `question_wait` and `secret_get`, as `Prima.HostAPI` describes them.

  `call/3` is the one entry point. It takes a host call's header
  (`Prima.WorkerAuth.host_call_header/3`), its JSON body,
  `{"v": 4, "op": name, "args": {...}}` (`Prima.WorkerWire.request_body/2`),
  and the `emit` an admitted `attached_fetch` writes its sealed frames
  with, and answers JSON. The operation is named inside the body, so the
  header's MAC covers it; the body's version is read before its operation
  (`Prima.WorkerWire.read_request_body/2`). The tenant, execution,
  attempt and runner a call acts for come from the verified header, never
  from the body. Over HTTP, `Opus.HostListener` carries the
  header and body here and the answer back, as JSON or, for an admitted
  attached request, as the frames `emit` wrote; `call/3` verifies the
  whole call itself either way. `call/2` is `call/3` with nowhere to
  stream: an attached request it admits ends as one whose runner's
  connection closed.

  This module implements `Prima.HostAPI`: each callback is the operation
  of its name for a caller that has already passed checks 0 and 1 below,
  and `call/2` is how a call reaches one. `runner_exited/5` is the report's
  operation, which `runner_exited/2` settles the same way.

  ## Checks, in order

    0. An opening of this BEAM holds its CYFR's lease
       (`Arca.ControlPlane.held?/1`). A BEAM whose openings hold none has
       no attempt to answer for: its open attempts stop without closing
       their runs (`Opus.Attempt`), and the rows are the holder's to write.
    1. The call's CYFR is the open one the header's athanor names
       (`Prima.Instance.Wire`; `opening/2`, the one place it is decided).
       The header verifies (`Prima.WorkerAuth.verify_host_call/5`) under
       the call key of the attempt it names, derived from that opening's
       own root (`Opus.Keys.opening_root/1`), and names that opening's
       standing (`Opus.Keys.standing/1`: its current generation, which
       the control plane must be able to answer, and its activation as
       the `member`); every id it names names that CYFR; the opening
       holds its lease; and the body is at this wire's version and is a
       known operation with well-formed arguments. Every operation acts in
       that CYFR (`caller.instance`), on the local ids its file holds. A
       call of another opening, an ended one of the same CYFR included,
       is `lost` here: the attempt's process is the opening's that issued
       it.
    2. `attach`: the assignment verifies (`Prima.Assignment.verify/3`), it
       names the header's athanor, execution, attempt, fence, generation
       and `member`, it is addressed to the header's worker service and
       boot, its attempt is open in this BEAM, and the attempt row is
       claimed for the header's runner (`Arca.ExecutionAttempts.claim/5`)
       under the grant the row stores (`Opus.Attempt.attach/3`), which
       hands no credential over.
    3. `renew`: each named attempt's lease is renewed by one update
       predicated on the header's runner holding it on the header's
       service and boot, under the grant that attempt itself stores
       (`Arca.ExecutionAttempts.renew_held/4`), the runner's own attempt
       and the children it runs alike; one it does not hold, or whose
       grant no longer stands, renews as `lost`.
    4. Every other operation: the header's nonce has not been presented to
       the attempt before, and the attempt row is held by the header's
       runner under a grant that stands, before the attempt runs it
       (`Opus.Attempt.call/4`); `fail` needs the hold alone.
       `admit_child`, `tool_call`, `egress_pin` and `attached_fetch` act
       under what the attempt holds (`Opus.Host.Children`,
       `Opus.Host.Egress`, `Opus.Host.AttachedFetch`), and need the row
       live as well: no cancel asked of it and its execution running.

  A grant stands while its athanor is active at the generation the run was
  admitted under (`Sanctum.ExecutionStanding.verify/2`). An archive
  retires it for good, whether or not the archive was heard: a call under
  it is `lost`, and one whose standing cannot be read is `unavailable`,
  with no effect.

  ## Answers

  ## A guarded call

  `egress_pin`, `attached_fetch`, `storage`, `oauth_token` and
  `secret_get` each carry the call's number, `ask_no`. Each is decided in
  the order its module gives (`Opus.Host.Egress`,
  `Opus.Host.AttachedFetch`, `Opus.GuestStorage`, and below): first what
  the manifest declares and the run's own refusals, with no question;
  then the call's line (`Prima.Question.Line`), which the attempt binds
  the number for, to the operation and the digest of the request's
  stable members (`call_digest/2`), and decides through
  `Opus.Host.Question`; then, for a credential line, the entry the answer
  chose, checked for this use; then the effect, whose admitting decision
  spends the number. `oauth_token` raises `credential <need> <provider>`
  for the need the manifest declares for its provider; `secret_get`
  raises `secret <need>` for the declared need whose fields hold the
  asked field, a field no declared need holds refused `secret_denied`
  and one of a need CYFR attaches `disclosure_refused`, each with the
  field as its message and recorded for the attempt before any question.
  Its disclosure is one step of the attempt's: the number spent, the
  field read from the chosen entry, the value in the masking set and the
  run marked as holding a credential before it replies.

  ## Answers

  Every answer carries the wire's version first
  (`Prima.WorkerWire.ok/1` and `error/2`): `{"v": 4, "ok": value}` on
  success, and a refusal is `{"v": 4, "error": name}`:

    * `lost` — this boot does not hold the control plane, the header does
      not verify, the header names another opening, the body is not an
      operation, the nonce was presented before, or the attempt is not
      open, current, running, at the header's fence and claimed by its
      runner;
    * `ended` — another write already ended the attempt's row (a cancel,
      a lapse, its parent's close) while the header's runner held it: the
      row is terminal at the header's fence and claimed by its runner
      (`Opus.Attempt.ended?/2`). Final: the call is never asked again, and
      the runner closes that attempt as ended while the rest of its
      subtree goes on;
    * `unknown_version` — the body has no `v`, or another one;
    * `unavailable` — the store could not answer;
    * at attach, `malformed`, `bad_mac`, `unknown_version` or
      `claim_expired` for an assignment that does not verify, and
      `replayed` when another runner holds the claim;
    * `failed` with its `message`, when `complete` closed the run failed;
    * `not_found`, when `fetch_artifact` names no artifact of the attempt's;
    * for `egress_pin`, `malformed` for args that do not read
      (`Prima.PinnedTarget.read_request/1`), and `denied`, `metadata`,
      `resolution` or `redirect_credentials` for a pin CYFR does not grant
      (`Opus.Host.Egress`);
    * `guest_error` with its `type` and `message`, and a `remediation` for
      a `setup_required` one, a refusal the runner hands its guest; for
      `attached_fetch`, beside them the request's `call_id`, so the runner
      takes the refusal for the fetch it made, and `malformed` for args
      that do not even name a call id;
    * for a guarded call, and for an unwatched run's ask, `asked`,
      `line_denied`, `spent` or `call_mismatch` with the call's `ask_no`
      beside it, and an attached fetch's `call_id` too
      (`t:Prima.HostAPI.line_refusal/0`).

  An admitted `attached_fetch` answers no JSON: its answer is the sealed
  frames its `emit` wrote (`Opus.Host.AttachedFetch`), the last an
  `end` or an `error`.

  | Operation | `args` | `ok` |
  |---|---|---|
  | `attach` | `assignment` (token) | an empty object: no credential is handed over at attach |
  | `renew` | `attempts` (ids) | attempt id to `{"lease_until": ms}` or `"lost"` |
  | `complete` | `outcome` (`status` `completed`, `output`, `uncertain`) | `output`, masked |
  | `fail` | `outcome` (`status` `failed`, `error`, optional `abandoned`: killed at its budget, closed uncertain; optional `call_refused`: its function or an argument not accepted, closed `invalid_argument`; `uncertain`) | the failure as recorded, masked |
  | `push_deltas` | `deltas` (each `execution_id`, `attempt`, `fence`, `event` text) | one emit reply per delta |
  | `oauth_token` | `ask_no`, `provider` | the token |
  | `take_rate` | `bucket` | `true` |
  | `storage` | `ask_no`, `action`, `path`, optional `content` | the answer's members; nothing for a write, append or delete that may have landed |
  | `fetch_artifact` | `digest` | the artifact's bytes, base64 |
  | `record_denial` | `type`, `message` | `true` |
  | `admit_child` | `reference`, optional `need`, `function` (a canonical name), `args` (object), `child_key`, optional `connection` (the name of one of the person's own vault entries) | `assignment`, `attempt_keys` (sealed), `input` (the call document's JSON text) |
  | `tool_call` | `name`, `action`, `args` (object) | the tool's result; nothing for a handler that stopped once it may have acted |
  | `egress_pin` | `ask_no`, `url`, `purpose` (`fetch`, `stream` or `redirect`), `from` for a redirect, `recheck` on the keeper's recheck | the pin (`Prima.PinnedTarget`) |
  | `attached_fetch` | `Prima.AttachedRequest`'s members | sealed frames |
  | `question_ask` | `ask_no` (a positive integer), `action`, `summary`, `operation` (strings) | `answer`, `pending: true`, or `retry_after_ms` |
  | `question_wait` | `ask_no`, `max_wait_ms` (at most `Prima.HostAPI.max_question_wait_ms/0`) | `answer` or `pending: true` |
  | `secret_get` | `ask_no`, `field` | the field's value |

  An outcome names its `execution_id`, `attempt` and `fence`. Its
  `uncertain` posts, a list that is always present (an outcome without it
  is lost, as a malformed one is), are what its runner cannot know the
  effect of (`Prima.HostAPI.read_uncertain/1`), recorded in the close's
  terminal write. `storage`,
  `fetch_artifact` and `record_denial` are `Opus.Host.Storage`'s;
  `admit_child`, `tool_call` and `release_child` are
  `Opus.Host.Children`'s; the question calls are `Opus.Host.Question`'s. An `answer` is `"allowed"`, `"denied"` or
  `{"none": "invalid" | "unavailable"}`. `admit_child` is keyed: a repeat with
  the same `child_key` answers the child already admitted under it, and
  one naming another `connection` than that child was admitted with is
  refused `invalid_request`.

  ## A worker service's report

  `runner_exited/2` takes a report's header (`Prima.WorkerAuth.report_header/3`)
  and its JSON body, `{"v": 4, "op": "runner_exited", "args": {"member":
  activation, "runner": id, "attempts": [ids], "refusal"?: code, "memory"?:
  limit}}`, and answers JSON; `refusal`, when present, is a code
  (`Prima.WorkerAPI.refusal_code?/1`), and `memory`, when present, one of
  `"cap"`, `"machine"` and `"either"` (`Prima.HostAPI.read_memory_end/1`),
  or the report is lost. The header must
  verify under the dispatch key of the worker service it names
  (`Prima.WorkerAuth.verify_report/4`), which only that worker service
  holds; a report is idempotent, so its nonce is not checked. Every
  attempt one runner holds was issued by one opening, whose activation is
  the report's `member`: each attempt it names is settled in the CYFR its
  id names (`Prima.Instance.Wire`), when that CYFR is open here and its
  opening's activation is the `member`, and nowhere else. A report none of
  whose attempts names such an opening lapses nothing: they are another
  opening's to lapse and the processes open for them are its to stop.
  Each named attempt dispatched to the reporting service on the
  reporting boot, claimed by the named runner, that still owns its running
  execution is lapsed (`Opus.Lapse`), and the attempt process
  open for each is stopped without closing its run
  (`Opus.Attempt.stop_unclosed/3`). A report names the attempt the service
  assigned whatever else it names, so one naming a single attempt is the
  service's own word that the runner was given that run: if no attach of
  it was answered, nothing of it ran and it is closed failed at once. An
  attempt named beside others can be the runner's word and is never
  closed so. A report whose `memory` names the limit its runner was ended
  at hands it to each attempt it stops, so a run that runner held says
  so. A report from another boot of the same service lapses
  nothing.
  It answers `{"v": 4, "ok": true}`, `{"v": 4, "error": "lost"}` for a
  report that does not verify, is not a report at this version or names
  no opening here, and `{"v": 4, "error": "unavailable"}` when this boot
  does not hold the control plane (nothing is lapsed) or the store cannot
  list the attempts.

  `events_report/2` takes a worker service's batch of its runners'
  operator events, `{"v": 4, "op": "report_events", "args": {"events":
  [record, ...]}}` (`Prima.HostAPI.report_events_args/1`), under a report
  header verified as `runner_exited/2`'s is. It names no `member`, so
  whichever BEAM answers emits it. The batch is read whole
  (`Prima.HostAPI.read_events/1`): one record off the runner's roster
  refuses it whole, `lost`, and nothing of it is emitted; otherwise each
  event is emitted in order (`Opus.Host.RunnerEvents`), and it answers
  `{"v": 4, "ok": true}`. The listener has refused its replay already,
  since a batch is never sent again (`Prima.HostAPI.retry/1`).
  """

  @behaviour Prima.HostAPI

  require Logger

  alias Prima.{
    AttachedRequest,
    Assignment,
    Delta,
    HostAPI,
    PinnedTarget,
    WorkerAPI,
    WorkerAuth,
    WorkerWire
  }

  alias Opus.{Attempt, Keys, Lapse}
  alias Prima.Instance.Wire
  alias Prima.Outcome
  alias Opus.Host.{AttachedFetch, Children, Egress, Question}

  @assignment_fields [:athanor_id, :execution_id, :attempt, :fence, :generation, :member]
  # The plain refusals an answer names: the host API's own, and a pin's,
  # which `Prima.PinnedTarget` defines.
  @refusals Enum.uniq(
              [
                :lost,
                :ended,
                :unavailable,
                :replayed,
                :malformed,
                :bad_mac,
                :unknown_version,
                :claim_expired,
                :not_found
              ] ++ PinnedTarget.refusals()
            )
  # The refusals by a guarded call's number, each answered naming it.
  @line_refusals [:asked, :line_denied, :spent, :call_mismatch]

  @doc """
  Answer one host call: `header` and the JSON `body` it signs, answered as
  JSON, with nowhere to stream an attached request's frames (`call/3`).
  """
  @spec call(String.t(), String.t()) :: String.t() | :unanswered
  def call(header, body) when is_binary(header) and is_binary(body),
    do: call(header, body, fn _frame -> {:error, :closed} end)

  @doc """
  Answer one host call: `header` and the JSON `body` it signs, answered as
  JSON. An admitted `attached_fetch` writes its answer's sealed frames
  with `emit` instead, and the JSON answered after them is not sent. A
  tool call whose handler stopped once it may have acted, and a storage
  write, append or delete that may have landed, answer `:unanswered`,
  which the listener sends no answer for (`c:Prima.HostAPI.tool_call/3`,
  `c:Prima.HostAPI.storage/3`).
  """
  @spec call(String.t(), String.t(), HostAPI.emit()) :: String.t() | :unanswered
  def call(header, body, emit)
      when is_binary(header) and is_binary(body) and is_function(emit, 1) do
    now = System.system_time(:millisecond)

    answer =
      with :ok <- owner(:lost),
           {:ok, caller} <- verify(header, body, now),
           {:ok, op} <- decode(body) do
        dispatch(caller, local_op(caller, op), emit)
      end

    case answer do
      {:error, :unanswered} -> :unanswered
      answer -> encode(answer)
    end
  rescue
    exception ->
      Logger.error(
        "[Opus.Host] host call raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      encode({:error, :lost})
  end

  @doc "Answer one worker service report of a runner's exit: `header` and the JSON `body` it signs."
  @spec runner_exited(String.t(), String.t()) :: String.t()
  def runner_exited(header, body) when is_binary(header) and is_binary(body) do
    now = System.system_time(:millisecond)

    answer =
      with :ok <- owner(:unavailable),
           {:ok, report} <- verify_report(header, body, now),
           {:ok, reporter, attempts} <- reported_attempts(body),
           {:ok, openings} <- reported_here(reporter, attempts) do
        settle_exit(report, reporter, openings, match?([{_instance, [_local]}], openings))
      end

    encode(answer)
  rescue
    exception ->
      Logger.error(
        "[Opus.Host] runner exit report raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      encode({:error, :unavailable})
  end

  @doc "Answer one worker service's batch of its runners' operator events: `header` and the JSON `body` it signs."
  @spec events_report(String.t(), String.t()) :: String.t()
  def events_report(header, body) when is_binary(header) and is_binary(body) do
    now = System.system_time(:millisecond)

    answer =
      with :ok <- owner(:unavailable),
           {:ok, report} <- verify_report(header, body, now),
           {:ok, events} <- reported_events(body) do
        report_events(report, events)
      end

    encode(answer)
  rescue
    # A raise may come after some of the batch was emitted, so the batch is
    # answered lost, which its forwarder never sends again: a record is
    # emitted once or not at all. A handler's own raise never comes here:
    # `:telemetry` catches it and detaches the handler.
    exception ->
      Logger.error(
        "[Opus.Host] runner events report raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      encode({:error, :lost})
  end

  defp reported_events(body) do
    with {:ok, decoded} <- Jason.decode(body),
         {:ok, :report_events, args} <- WorkerWire.read_request_body(HostAPI, decoded),
         {:ok, events} <- HostAPI.read_events(args) do
      {:ok, events}
    else
      _ ->
        Logger.warning("[Opus.Host] runner events report refused: a record is not the roster's")
        {:error, :lost}
    end
  end

  # Some opening of this BEAM holds its CYFR's lease. A call's own CYFR is
  # checked again once `opening/2` has named it.
  defp owner(refusal) do
    if Enum.any?(Cyfr.Instances.open_instances(), &Arca.ControlPlane.held?/1) do
      :ok
    else
      Logger.warning("[Opus.Host] refused: no opening of this BEAM holds its lease")
      {:error, refusal}
    end
  end

  @doc """
  The CYFR a host call acts in, decided here and nowhere else: the one its
  header's athanor names (`Prima.Instance.Wire`), when that CYFR is open
  here, its header verifies under its opening's standing and root
  (`Opus.Keys.standing/1`, `Opus.Keys.opening_root/1`), every id the
  header names names that CYFR, and its opening holds its lease. Answers
  that instance with the header's verified fields as the worker sent them
  (each id naming its CYFR) and the body hash; `local/2` gives the fields
  the CYFR's own file names.

  The athanor is read before the MAC only to choose the key: nothing read
  then is acted on or logged. A header whose athanor names no CYFR open
  here is verified under a root no opening holds, so it is refused as a
  header whose MAC fails is, at the same cost: a caller learns nothing of
  which CYFRs are open. A generation that cannot be read is
  `{:error, :unavailable}`; an opening that does not hold its lease
  `{:error, :not_held}`.
  """
  @spec opening(String.t(), integer()) ::
          {:ok, Prima.Instance.t(), map(), binary()}
          | {:error, :unavailable | :not_held | atom()}
  def opening(header, now) when is_binary(header) and is_integer(now) do
    with {:ok, athanor} <- WorkerAuth.host_call_athanor(header) do
      case open_instance(athanor) do
        {:ok, instance} -> verify_opening(instance, header, now)
        :none -> unopened(header, now)
      end
    end
  end

  @doc """
  The fields `opening/2` answered for `instance`, their athanor, execution
  and attempt the CYFR's own ids; `:error` when one of them names another
  CYFR or none.
  """
  @spec local(Prima.Instance.t(), map()) :: {:ok, map()} | :error
  def local(%Prima.Instance{id: id}, %{athanor_id: a, execution_id: e, attempt: t} = fields) do
    case Wire.decode_all([a, e, t]) do
      {:ok, {^id, [athanor_id, execution_id, attempt]}} ->
        {:ok, %{fields | athanor_id: athanor_id, execution_id: execution_id, attempt: attempt}}

      _other ->
        :error
    end
  end

  defp open_instance(athanor) do
    with {:ok, {id, _local}} <- Wire.decode(athanor),
         {:ok, instance} <- Cyfr.Instances.fetch(id) do
      {:ok, instance}
    else
      _none -> :none
    end
  end

  # The header verifies under this opening's keys before anything its
  # athanor named is acted on: a generation that cannot be read is
  # answered only for a header those keys verify, and the lease is
  # checked only then.
  defp verify_opening(instance, header, now) do
    root = Keys.opening_root(instance)

    case Keys.standing(instance) do
      {:ok, standing} ->
        with {:ok, fields, body_hash} <-
               WorkerAuth.verify_host_call_header(root, header, now, standing),
             {:ok, _local} <- local_or_lost(instance, fields) do
          if Arca.ControlPlane.held?(instance),
            do: {:ok, instance, fields, body_hash},
            else: {:error, :not_held}
        end

      {:error, :unavailable} ->
        mac_checked(root, header, now, :unavailable)
    end
  end

  # Its MAC verified under this opening's keys, which derive over ids that
  # all name this CYFR: one naming another was not issued here.
  defp local_or_lost(instance, fields) do
    case local(instance, fields) do
      {:ok, local} -> {:ok, local}
      :error -> {:error, :lost}
    end
  end

  # No opening here holds the key this header would verify under: it is
  # verified under the root of an activation none holds, derived as an
  # opening's is, for the refusal a bad MAC gets after the same parse,
  # window and derivations.
  defp unopened(header, now) do
    nobody = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    mac_checked(Keys.opening_root(nobody), header, now, :bad_mac)
  end

  # `header` verified under `root` up to its MAC, standing aside: the
  # verifier's refusal before the standing is checked, else `answer`,
  # whatever the standing given here would have answered.
  defp mac_checked(root, header, now, answer) do
    case WorkerAuth.verify_host_call_header(root, header, now, %{generation: 1, member: ""}) do
      {:error, reason} when reason not in [:generation_mismatch, :member_mismatch] ->
        {:error, reason}

      _mac_verified ->
        {:error, answer}
    end
  end

  defp verify_report(header, body, now) do
    case WorkerAuth.verify_report(Keys.root(), header, body, now) do
      {:ok, report} ->
        {:ok, report}

      {:error, reason} ->
        Logger.warning("[Opus.Host] worker service report refused: #{reason}")
        {:error, :lost}
    end
  end

  defp reported_attempts(body) do
    with {:ok, decoded} <- Jason.decode(body),
         {:ok, :runner_exited, args} <- WorkerWire.read_request_body(HostAPI, decoded),
         %{"member" => member, "runner" => runner, "attempts" => attempts} <- args,
         true <- is_binary(member) and member != "",
         true <- is_binary(runner) and runner != "" and is_list(attempts),
         true <- Enum.all?(attempts, &(is_binary(&1) and &1 != "")),
         refusal = args["refusal"],
         true <- refusal == nil or WorkerAPI.refusal_code?(refusal),
         {:ok, memory} <- HostAPI.read_memory_end(args) do
      {:ok, %{member: member, runner: runner, refusal: refusal, memory: memory},
       Enum.uniq(attempts)}
    else
      _ -> {:error, :lost}
    end
  end

  # Every attempt one runner holds was issued by one opening, whose
  # activation is the report's `member`, so the report of its exit belongs
  # to that opening: the rows are its to lapse and the attempt processes
  # open for them are its to stop. The attempts naming an open CYFR whose
  # opening's activation is that `member` are the report's, by opening;
  # none is a report of an ended opening, or of none here.
  defp reported_here(%{member: member}, attempts) do
    case Enum.filter(by_opening(attempts), &match?({%{activation: ^member}, _locals}, &1)) do
      [] ->
        Logger.warning("[Opus.Host] runner exit report refused: it names no opening here")
        {:error, :lost}

      held ->
        {:ok, held}
    end
  end

  # A generation the control plane cannot answer verifies nothing, and a
  # call of another opening is refused here rather than answered from rows
  # whose work this opening does not hold. The caller carries the CYFR
  # `opening/2` named and the ids its file holds.
  defp verify(header, body, now) do
    with {:ok, instance, fields, body_hash} <- opening(header, now),
         :ok <- WorkerAuth.verify_body(body_hash, body),
         {:ok, local} <- local_or_lost(instance, fields) do
      {:ok, Map.put(local, :instance, instance)}
    else
      {:error, reason} ->
        Logger.warning("[Opus.Host] host call refused: #{reason}")
        {:error, :lost}
    end
  end

  # ---------------------------------------------------------------------------
  # Operations
  # ---------------------------------------------------------------------------

  # A decoded operation reaches the callback of its name. The callbacks
  # below trust their caller: `call/3` reaches them only once this boot
  # holds the control plane and the header has verified, and `caller` is
  # that verified header. Whatever an attached request answers, it names
  # the request's call id (`wire/1`); admitted, its frames went to `emit`.
  defp dispatch(caller, {:attached_fetch, %AttachedRequest{} = request}, emit),
    do:
      {:attached, request.call_id,
       numbered(attached_fetch(caller, request, emit), request.ask_no)}

  defp dispatch(caller, op, _emit), do: dispatch(caller, op)

  defp dispatch(caller, {:attach, token}), do: attach(caller, token)
  defp dispatch(caller, {:renew, attempts}), do: renew(caller, attempts)
  defp dispatch(caller, {:complete, outcome}), do: complete(caller, outcome)
  defp dispatch(caller, {:fail, outcome}), do: fail(caller, outcome)
  defp dispatch(caller, {:push_deltas, deltas}), do: push_deltas(caller, deltas)

  defp dispatch(caller, {:oauth_token, ask_no, provider}),
    do: numbered(oauth_token(caller, ask_no, provider), ask_no)

  defp dispatch(caller, {:secret_get, ask_no, field}),
    do: numbered(secret_get(caller, ask_no, field), ask_no)

  defp dispatch(caller, {:take_rate, bucket}), do: take_rate(caller, bucket)

  defp dispatch(caller, {:storage, op, args}),
    do: numbered(storage(caller, op, args), args["ask_no"])

  defp dispatch(caller, {:fetch_artifact, digest}), do: fetch_artifact(caller, digest)
  defp dispatch(caller, {:record_denial, denial}), do: record_denial(caller, denial)

  defp dispatch(caller, {Children, {:admit_child, child}}) do
    admit_child(
      caller,
      child.reference,
      child.need,
      child.function,
      child.args,
      child.child_key,
      child.connection
    )
  end

  defp dispatch(caller, {Children, {:tool_call, call}}),
    do: tool_call(caller, call.name, call.args)

  defp dispatch(caller, {Children, {:release_child, child_key}}),
    do: release_child(caller, child_key)

  defp dispatch(caller, {:egress_pin, request}) do
    caller
    |> egress_pin(request.url,
      purpose: request.purpose,
      from: request.from,
      ask_no: request.ask_no,
      recheck: request.recheck
    )
    |> numbered(request.ask_no)
  end

  defp dispatch(caller, {:question_ask, ask_no, request}),
    do: numbered(question_ask(caller, ask_no, request), ask_no)

  defp dispatch(caller, {:question_wait, ask_no, max_wait_ms}),
    do: question_wait(caller, ask_no, max_wait_ms)

  defp dispatch(_caller, {:attached_refusal, call_id, refusal}),
    do: {:attached, call_id, {:error, refusal}}

  @impl HostAPI
  def attach(caller, token) do
    with {:ok, assignment} <-
           Assignment.verify(token, Keys.assign_key(), System.system_time(:millisecond)),
         :ok <- names_caller(assignment, caller),
         :ok <- open_here(caller),
         :ok <- claim(caller) do
      Attempt.attach(caller.instance, caller.execution_id, caller)
    end
  end

  @impl HostAPI
  def renew(caller, attempts) do
    Enum.reduce_while(attempts, {:ok, %{}}, fn attempt, {:ok, renewals} ->
      case renew_named(caller, attempt) do
        {:ok, renewal} -> {:cont, {:ok, Map.put(renewals, attempt, renewal_wire(renewal))}}
        :unavailable -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  @impl HostAPI
  def complete(caller, outcome),
    do: Attempt.call(caller.instance, caller.execution_id, caller, {:complete, outcome})

  @impl HostAPI
  def fail(caller, outcome),
    do: Attempt.call(caller.instance, caller.execution_id, caller, {:fail, outcome})

  @impl HostAPI
  def push_deltas(caller, deltas),
    do: Attempt.call(caller.instance, caller.execution_id, caller, {:push_deltas, deltas})

  @impl HostAPI
  def oauth_token(caller, ask_no, provider) do
    call = {:oauth_token, call_digest(:oauth_token, %{"provider" => provider})}

    with {:ok, chain} <- Attempt.call(caller.instance, caller.execution_id, caller, :chain),
         {:ok, name, need} <- provider_need(chain, provider),
         {:ok, credential} <-
           Question.credential(
             step(caller, "line"),
             ask_no,
             call,
             {:credential, {name, provider}},
             need
           ) do
      Attempt.call(
        caller.instance,
        caller.execution_id,
        step(caller, "dispense"),
        {:oauth_token, ask_no, call, credential}
      )
    end
  end

  @impl HostAPI
  def secret_get(caller, ask_no, field) do
    call = {:secret_get, call_digest(:secret_get, %{"field" => field})}

    with {:ok, chain} <- Attempt.call(caller.instance, caller.execution_id, caller, :chain),
         {:ok, name, need} <- field_need(chain, field),
         {:ok, credential} <-
           Question.credential(step(caller, "line"), ask_no, call, {:secret, name}, need) do
      Attempt.call(
        caller.instance,
        caller.execution_id,
        step(caller, "disclose"),
        {:secret, ask_no, call, credential, field}
      )
    end
  end

  @impl HostAPI
  def take_rate(caller, bucket),
    do: Attempt.call(caller.instance, caller.execution_id, caller, {:take_rate, bucket})

  @impl HostAPI
  def storage(caller, op, %{"ask_no" => ask_no, "path" => path} = args) do
    act = Atom.to_string(op)
    call = {:storage, call_digest(:storage, Map.put(args, "action", act))}

    with {:ok, declared} <-
           Attempt.call(caller.instance, caller.execution_id, caller, {:storage_check, op, args}),
         :ok <-
           Question.line(step(caller, "line"), ask_no, call, %{
             line: {:storage, {act, declared}},
             summary: Prima.Question.Line.encode({:storage, {act, declared}}),
             operation: "#{act} #{path}",
             request_digest: elem(call, 1),
             connection: nil
           }) do
      Attempt.call(
        caller.instance,
        caller.execution_id,
        step(caller, "storage"),
        {:guarded, ask_no, call, {:storage, op, args}}
      )
    end
  end

  @impl HostAPI
  def fetch_artifact(caller, digest),
    do: Attempt.call(caller.instance, caller.execution_id, caller, {:fetch_artifact, digest})

  @impl HostAPI
  def record_denial(caller, denial),
    do: Attempt.call(caller.instance, caller.execution_id, caller, {:record_denial, denial})

  @impl HostAPI
  def admit_child(caller, reference, need, function, args, child_key, connection) do
    Children.call(
      caller,
      {:admit_child,
       %{
         reference: reference,
         need: need,
         function: function,
         args: args,
         child_key: child_key,
         connection: connection
       }}
    )
  end

  @impl HostAPI
  def tool_call(caller, name, args),
    do: Children.call(caller, {:tool_call, %{name: name, args: args}})

  @impl HostAPI
  def release_child(caller, child_key), do: Children.call(caller, {:release_child, child_key})

  @doc """
  The digest a guarded call's number binds: SHA-256, as lowercase
  hexadecimal, over the RFC 8785 text of the operation's name and its
  request's stable members, every member of `args` but `ask_no`,
  `recheck` and `call_id`.
  """
  @spec call_digest(atom(), map()) :: String.t()
  def call_digest(op, args) when is_atom(op) and is_map(args) do
    {:ok, text} =
      Prima.JCS.encode(%{
        "op" => Atom.to_string(op),
        "args" => Map.drop(args, ["ask_no", "recheck", "call_id"])
      })

    Prima.Digest.sha256_hex(text)
  end

  # A refusal by a guarded call's number is answered naming the number.
  defp numbered({:error, refusal}, ask_no) when refusal in @line_refusals,
    do: {:error, {:number, refusal, ask_no}}

  defp numbered(answer, _ask_no), do: answer

  # The need an OAuth `provider`'s token is read under (`read_need/2`): a
  # provider no declared need names dispenses nothing and asks nobody, and
  # one whose every need CYFR only attaches is `disclosure_refused`,
  # recorded for the attempt before any question, as a field's is.
  defp provider_need(chain, provider) do
    case read_need(chain.authority, &(&1.provider == provider)) do
      {:ok, name, need} ->
        {:ok, name, need}

      :attach_only ->
        refused(chain, %{provider: provider}, "disclosure_refused", provider)

      :none ->
        {:error,
         {:guest_error, "oauth_error", "no credential need for this provider is declared"}}
    end
  end

  # The need a `field` is read under (`read_need/2`): none holding it is
  # `secret_denied`, and one whose every need holding it CYFR only
  # attaches `disclosure_refused`, each recorded for the attempt before
  # any question.
  defp field_need(chain, field) do
    case read_need(chain.authority, &(field in &1.fields)) do
      {:ok, name, need} -> {:ok, name, need}
      :attach_only -> refused(chain, %{field: field}, "disclosure_refused", field)
      :none -> refused(chain, %{field: field}, "secret_denied", field)
    end
  end

  # Of the declared needs `holds?` selects, the first by name the reagent
  # reads itself: one declaring no `attach`, or `disclose` beside it. Two
  # needs of one provider, or holding one field, may differ in that, and
  # the one CYFR only attaches is passed over; of two the reagent reads,
  # the first by name is read, as the contract names no other order.
  # `:attach_only` when every need selected only attaches, `:none` when
  # none is selected.
  defp read_need(authority, holds?) do
    held = authority |> needs() |> Enum.filter(fn {_name, need} -> holds?.(need) end)

    case Enum.find(held, fn {_name, need} -> need.attach == nil or need.disclose == true end) do
      {name, need} -> {:ok, name, need}
      nil when held == [] -> :none
      nil -> :attach_only
    end
  end

  defp needs(%Prima.Authority{resources: %Prima.Authority.Blob.Edge{needs: needs}}),
    do: Enum.sort_by(needs, &elem(&1, 0))

  defp needs(_authority), do: []

  # A secret or token refused before any question, recorded for the
  # attempt by what the guest asked for: its `field`, or its `provider`.
  defp refused(chain, asked, type, message) do
    :telemetry.execute(
      [:cyfr, :opus, :secret, :denied],
      %{system_time: System.system_time()},
      Map.merge(
        %{
          athanor_id: chain.ctx.athanor_id,
          user_id: chain.ctx.user_id,
          entry_ref: chain.entry_ref,
          root_execution_id: chain.root_execution_id,
          reason: type
        },
        asked
      )
    )

    {:error, {:guest_error, type, message}}
  end

  # A step of a call after its first attempt call presents a nonce of its
  # own, derived from the verified header's.
  defp step(caller, name), do: %{caller | nonce: caller.nonce <> "/" <> name}

  @impl HostAPI
  def egress_pin(caller, url, opts) do
    request = %{
      url: url,
      purpose: Keyword.fetch!(opts, :purpose),
      from: Keyword.get(opts, :from),
      ask_no: Keyword.fetch!(opts, :ask_no),
      recheck: Keyword.get(opts, :recheck, false)
    }

    Egress.pin(caller, request)
  end

  @impl HostAPI
  def attached_fetch(caller, %AttachedRequest{} = request, emit) when is_function(emit, 1),
    do: AttachedFetch.run(caller, request, emit)

  @impl HostAPI
  def question_ask(caller, ask_no, request), do: Question.ask(caller, ask_no, request)

  @impl HostAPI
  def question_wait(caller, ask_no, max_wait_ms), do: Question.wait(caller, ask_no, max_wait_ms)

  @doc """
  The needs the running node's manifest declares, read through
  `Opus.Admission.inspect_entry/2` at the attempt's pinned reference
  and held to the node's trusted digest: at a root the digest its
  consent's activation graph pins for it, at a child its reagent's
  release digest, which the child's transition was stepped with. `:error`
  when the manifest cannot be read at that digest. `chain` is what
  `Opus.Attempt.call/4` answers `:chain` with for `caller`.
  """
  @spec node_needs(Attempt.caller(), Attempt.chain()) ::
          {:ok, [map()]} | :error
  def node_needs(caller, chain) do
    with {:ok, _ref, entry} <-
           Opus.Admission.inspect_entry(chain.ctx, chain.entry_ref),
         digest when is_binary(digest) and digest != "" <-
           trusted_digest(caller, chain, entry),
         true <- entry["release_digest"] == digest,
         {:ok, manifest} <- Prima.Manifest.decode_strict(entry["manifest"]),
         needs when is_list(needs) <- Prima.Manifest.Needs.from_manifest(manifest) do
      {:ok, needs}
    else
      _unreadable -> :error
    end
  end

  defp trusted_digest(caller, %{authority: authority} = chain, entry) do
    if caller.execution_id == chain.root_execution_id do
      case Prima.Authority.current_node(authority) do
        {:ok, node} -> Map.get(authority.activation, node)
        :unbound -> nil
      end
    else
      entry["release_digest"]
    end
  end

  # The report's operation: `report` is the verified report header and
  # `attempts` are named as the worker was sent them. `runner_exited/2`
  # settles the same way, once the report has verified, on the openings
  # whose activation is its member.
  @impl HostAPI
  #
  # Each attempt is settled in the CYFR it names, open here and acting,
  # and its attempt process there stopped; one naming a CYFR not open
  # here, or none, is settled nowhere. Every CYFR named is settled
  # whatever another answers; one whose store failed answers the report
  # unavailable, and the worker sends it again.
  def runner_exited(report, runner, attempts, refusal, memory) do
    reporter = %{runner: runner, refusal: refusal, memory: memory}
    settle_exit(report, reporter, by_opening(attempts), match?([_], attempts))
  end

  # `openings` are the open CYFRs the report's attempts name, each with
  # their local ids (`by_opening/1`); `assigned?` whether the runner held
  # one attempt alone.
  defp settle_exit(report, %{runner: runner, memory: memory} = reporter, openings, assigned?) do
    holder = %{
      service_id: report.service,
      boot_id: report.boot,
      runner: runner,
      assigned?: assigned?,
      refusal: reporter.refusal,
      memory: memory
    }

    openings
    |> Enum.filter(fn {instance, _locals} ->
      match?({:ok, _}, Arca.ControlPlane.owner(instance))
    end)
    |> Enum.map(fn {instance, locals} ->
      case Lapse.dispatched(instance, report.service, report.boot, runner, locals, memory) do
        :ok ->
          Enum.each(locals, &Attempt.stop_unclosed(instance, &1, holder))
          :ok

        {:error, _reason} = refused ->
          refused
      end
    end)
    |> Enum.find(:ok, &match?({:error, _reason}, &1))
  end

  # The open CYFRs `attempts` (as the worker names them) name, each with
  # the local ids of its attempts, in the order of their ids.
  defp by_opening(attempts) do
    attempts
    |> Enum.flat_map(fn attempt ->
      with {:ok, {id, local}} <- Wire.decode(attempt),
           {:ok, instance} <- Cyfr.Instances.fetch(id) do
        [{instance, local}]
      else
        _none -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {instance, _locals} -> instance.id end)
  end

  # Reached from `events_report/2` once the report has verified and its
  # batch has read whole: `report` is the verified report header.
  @impl HostAPI
  def report_events(_report, events), do: Opus.Host.RunnerEvents.emit(events)

  # The assignment names the caller's ids as the worker was sent them,
  # each under its CYFR, and its opening's activation.
  defp names_caller(%Assignment{} = assignment, caller) do
    sent = Keys.wire_attempt(caller.instance, Map.take(caller, @assignment_fields))

    cond do
      not Enum.all?(@assignment_fields, &(Map.fetch!(assignment, &1) == Map.fetch!(sent, &1))) ->
        {:error, :lost}

      assignment.service != caller.service or assignment.boot != caller.boot ->
        Logger.warning(
          "[Opus.Host] attach of #{caller.execution_id} refused: the assignment " <>
            "is addressed to another worker service or another boot of it"
        )

        {:error, :lost}

      true ->
        :ok
    end
  end

  # An attempt with no process open in this BEAM has nothing to attach
  # to: its row is not claimed for a runner that could never be answered.
  defp open_here(caller) do
    if Attempt.whereis(caller.instance, caller.execution_id), do: :ok, else: {:error, :lost}
  end

  defp claim(caller) do
    case Arca.ExecutionAttempts.claim(
           Prima.Actor.in_athanor(caller.instance, caller.athanor_id),
           caller.attempt,
           caller.fence,
           caller.runner,
           grant: :stored,
           verify: &Sanctum.ExecutionStanding.verify(caller.instance, &1)
         ) do
      :ok -> :ok
      {:error, reason} when reason in [:database_error, :unavailable] -> {:error, :unavailable}
      {:error, :replayed} -> {:error, :replayed}
      {:error, _lost} -> {:error, :lost}
    end
  end

  # A runner renews every attempt it holds on its worker service and boot:
  # its own and the children it runs. Each renewal is one update predicated
  # on that hold and on the grant that attempt stores, so a stale runner,
  # boot or service renews nothing, and neither does one whose athanor was
  # archived.
  # Each attempt as the runner names it, under its CYFR; one naming
  # another CYFR, or none, is not the caller's to renew and is lost.
  defp renew_named(caller, attempt) do
    case Wire.decode(attempt) do
      {:ok, {id, local}} when id == caller.instance.id -> renew_held(caller, local)
      _other -> {:ok, :lost}
    end
  end

  defp renew_held(caller, attempt) do
    holder = %{service_id: caller.service, boot_id: caller.boot, runner: caller.runner}

    case Arca.ExecutionAttempts.renew_held(
           Prima.Actor.in_athanor(caller.instance, caller.athanor_id),
           attempt,
           holder,
           grant: :stored,
           verify: &Sanctum.ExecutionStanding.verify(caller.instance, &1)
         ) do
      {:ok, until} -> {:ok, {:ok, DateTime.to_unix(until, :millisecond)}}
      :lost -> {:ok, :lost}
      {:error, _reason} -> :unavailable
    end
  end

  # ---------------------------------------------------------------------------
  # Wire
  # ---------------------------------------------------------------------------

  # The version is read before the operation: a body at another version
  # is told so, and one that is no operation at this version is lost.
  defp decode(body) do
    with {:ok, decoded} <- Jason.decode(body),
         {:ok, callback, args} <- WorkerWire.read_request_body(HostAPI, decoded) do
      operation(Atom.to_string(callback), args)
    else
      {:error, :unknown_version} -> {:error, :unknown_version}
      _not_an_operation -> {:error, :lost}
    end
  end

  defp operation("attach", %{"assignment" => token}) when is_binary(token),
    do: {:ok, {:attach, token}}

  defp operation("renew", %{"attempts" => attempts}) when is_list(attempts) do
    if Enum.all?(attempts, &is_binary/1),
      do: {:ok, {:renew, Enum.uniq(attempts)}},
      else: {:error, :lost}
  end

  defp operation("complete", %{"outcome" => %{"status" => "completed"} = outcome}),
    do: with({:ok, outcome} <- outcome(outcome, :completed), do: {:ok, {:complete, outcome}})

  defp operation("fail", %{"outcome" => %{"status" => "failed"} = outcome}),
    do: with({:ok, outcome} <- outcome(outcome, :failed), do: {:ok, {:fail, outcome}})

  defp operation("push_deltas", %{"deltas" => deltas}) when is_list(deltas) do
    deltas
    |> Enum.reduce_while({:ok, []}, fn delta, {:ok, acc} ->
      case delta(delta) do
        {:ok, delta} -> {:cont, {:ok, [delta | acc]}}
        :error -> {:halt, {:error, :lost}}
      end
    end)
    |> case do
      {:ok, deltas} -> {:ok, {:push_deltas, Enum.reverse(deltas)}}
      refused -> refused
    end
  end

  defp operation("oauth_token", %{"ask_no" => ask_no, "provider" => provider} = args)
       when is_binary(provider) and map_size(args) == 2 do
    if HostAPI.valid_ask_no?(ask_no),
      do: {:ok, {:oauth_token, ask_no, provider}},
      else: {:error, :lost}
  end

  defp operation("secret_get", %{"ask_no" => ask_no, "field" => field} = args)
       when map_size(args) == 2 do
    if HostAPI.valid_ask_no?(ask_no) and HostAPI.valid_field_name?(field),
      do: {:ok, {:secret_get, ask_no, field}},
      else: {:error, :lost}
  end

  defp operation("take_rate", %{"bucket" => bucket}) when is_binary(bucket),
    do: {:ok, {:take_rate, bucket}}

  defp operation(op, args) when op in ["storage", "fetch_artifact", "record_denial"],
    do: Opus.Host.Storage.operation(op, args)

  defp operation(op, args) when op in ["admit_child", "tool_call", "release_child"] do
    with {:ok, call} <- Children.operation(op, args), do: {:ok, {Children, call}}
  end

  defp operation("egress_pin", args) do
    case PinnedTarget.read_request(args) do
      {:ok, request} -> {:ok, {:egress_pin, request}}
      {:error, :malformed} -> {:error, :malformed}
    end
  end

  # A request that does not read is refused before admission like any
  # other, for the call id it names; one naming none is malformed.
  defp operation("attached_fetch", args) do
    case AttachedRequest.read(args) do
      {:ok, request} ->
        {:ok, {:attached_fetch, request}}

      {:error, reason} ->
        call_id = args["call_id"]

        if AttachedRequest.valid_call_id?(call_id),
          do: {:ok, {:attached_refusal, call_id, attached_refusal(reason)}},
          else: {:error, :malformed}
    end
  end

  defp operation("question_ask", %{
         "ask_no" => ask_no,
         "action" => action,
         "summary" => summary,
         "operation" => operation
       })
       when is_integer(ask_no) and ask_no > 0 and is_binary(action) and is_binary(summary) and
              is_binary(operation),
       do:
         {:ok, {:question_ask, ask_no, %{action: action, summary: summary, operation: operation}}}

  defp operation("question_wait", %{"ask_no" => ask_no, "max_wait_ms" => wait})
       when is_integer(ask_no) and ask_no > 0 and is_integer(wait) and wait >= 0 do
    if wait <= HostAPI.max_question_wait_ms(),
      do: {:ok, {:question_wait, ask_no, wait}},
      else: {:error, :lost}
  end

  defp operation(_op, _args), do: {:error, :lost}

  defp attached_refusal(:credential_header_refused),
    do:
      {:guest_error, "credential_header_refused",
       Prima.Refusal.message(:credential_header_refused)}

  defp attached_refusal({:invalid_request, header}),
    do: {:guest_error, "invalid_request", "An attached request cannot set the #{header} header."}

  defp attached_refusal(_reason),
    do: {:guest_error, "invalid_request", "The attached request does not read."}

  defp outcome(%{"execution_id" => id, "attempt" => attempt, "fence" => fence} = wire, status)
       when is_binary(id) and is_binary(attempt) and is_integer(fence) and fence > 0 do
    error = Map.get(wire, "error")
    abandoned = Map.get(wire, "abandoned", false)
    call_refused = Map.get(wire, "call_refused", false)

    with true <-
           (is_nil(error) or is_binary(error)) and is_boolean(abandoned) and
             is_boolean(call_refused),
         {:ok, uncertain} <- HostAPI.read_uncertain(Map.get(wire, "uncertain")) do
      {:ok,
       %Outcome{
         execution_id: id,
         attempt: attempt,
         fence: fence,
         status: status,
         output: Map.get(wire, "output"),
         error: error,
         abandoned: abandoned and status == :failed,
         call_refused: call_refused and status == :failed,
         uncertain: uncertain
       }}
    else
      _unread -> {:error, :lost}
    end
  end

  defp outcome(_wire, _status), do: {:error, :lost}

  defp delta(%{"execution_id" => id, "attempt" => attempt, "fence" => fence, "event" => event})
       when is_binary(id) and is_binary(attempt) and is_integer(fence) and fence > 0 and
              is_binary(event),
       do: {:ok, %Delta{execution_id: id, attempt: attempt, fence: fence, event: event}}

  defp delta(_wire), do: :error

  # An outcome or a delta names its attempt as the worker was sent it; the
  # attempt process holds its ids local. One naming another CYFR, or
  # none, names no attempt here (nil), and is refused as one naming
  # another attempt is.
  defp local_op(caller, {kind, %Outcome{} = outcome}) when kind in [:complete, :fail],
    do: {kind, local_ids(caller.instance, outcome)}

  defp local_op(caller, {:push_deltas, deltas}),
    do: {:push_deltas, Enum.map(deltas, &local_ids(caller.instance, &1))}

  defp local_op(_caller, op), do: op

  defp local_ids(%Prima.Instance{id: id}, %{execution_id: execution, attempt: attempt} = named) do
    case Wire.decode_all([execution, attempt]) do
      {:ok, {^id, [execution_id, attempt]}} ->
        %{named | execution_id: execution_id, attempt: attempt}

      _other ->
        %{named | execution_id: nil, attempt: nil}
    end
  end

  defp renewal_wire({:ok, until}), do: %{"lease_until" => until}
  defp renewal_wire(:lost), do: "lost"

  defp encode(answer), do: answer |> wire() |> Jason.encode!()

  defp wire(:ok), do: WorkerWire.ok(true)

  defp wire({:ok, {:answer, answer}}),
    do: WorkerWire.ok(%{"answer" => HostAPI.answer_to_wire(answer)})

  defp wire({:ok, :pending}), do: WorkerWire.ok(%{"pending" => true})
  defp wire({:ok, {:retry_after_ms, ms}}), do: WorkerWire.ok(%{"retry_after_ms" => ms})
  defp wire({:ok, %PinnedTarget{} = pin}), do: WorkerWire.ok(PinnedTarget.to_wire(pin))
  defp wire({:ok, value}), do: WorkerWire.ok(value)

  defp wire({:error, {:guest_error, type, message}}),
    do: WorkerWire.error(:guest_error, %{"type" => type, "message" => message})

  defp wire({:error, {:guest_error, type, message, remediation}}) do
    WorkerWire.error(:guest_error, %{
      "type" => type,
      "message" => message,
      "remediation" => remediation
    })
  end

  defp wire({:attached, call_id, {:error, {:number, refusal, ask_no}}}) do
    WorkerWire.error(refusal, %{"ask_no" => ask_no, "call_id" => call_id})
  end

  defp wire({:error, {:number, refusal, ask_no}}),
    do: WorkerWire.error(refusal, %{"ask_no" => ask_no})

  # An attached request's refusal names its call id, so the runner takes it
  # for the fetch it made.
  defp wire({:attached, call_id, {:error, {:guest_error, type, message}}}) do
    WorkerWire.error(:guest_error, %{"type" => type, "message" => message, "call_id" => call_id})
  end

  defp wire({:attached, _call_id, answer}), do: wire(answer)

  defp wire({:error, {:failed, message}}), do: WorkerWire.error(:failed, %{"message" => message})
  defp wire({:error, reason}) when reason in @refusals, do: WorkerWire.error(reason)
  defp wire(_other), do: WorkerWire.error(:lost)
end
