# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Dispatch do
  @moduledoc """
  Runs an execution on a worker service, and stops one.

  `run/4` dispatches to the first worker service in
  `config :cyfr, :locus_runtime_workers` (each a `t:Prima.WorkerAPI.endpoint/0`, reached
  through `Opus.WorkerClient`) whose status, asked for at each dispatch,
  answers its configured id. The boot that status names is the attempt
  row's runner and the assignment's audience, so a dispatch after a
  worker service restarted is addressed to its new boot; a restart that
  lands between that status and the start fails that one run, refused by
  the service as addressed to a boot it no longer is. In order:

    1. the run is admitted (`Opus.Admission.admit/4`): its row
       and its `Opus.Attempt`;
    2. the calling process, the run's waiter, is registered under the
       execution's id in `Opus.Registry` as `:admitted`: it has
       started nothing yet;
    3. the attempt takes the run's execution slot — `:child` for a run
       with a parent, `:background` when `opts[:class]` says so, `:root`
       otherwise — waiting at most the run's timeout or 30 seconds; a
       refusal closes the run failed, and a run whose row ended while it
       was queued (a cancel, its parent's end) leaves the queue when
       its row ends and is not started
       (`Opus.Attempt.take_slot/3`);
    4. the waiter's registration becomes `{:dispatched, endpoint}`, the
       assignment is signed (`Opus.Assignments.issue/1`), its
       attempt's keys are sealed with the worker service's dispatch seal key
       (`Prima.WorkerAuth.seal_attempt_keys/3`), and it is started on the
       worker service (`Opus.WorkerClient.start/4`) with the bytes of
       its call document, the bytes the assignment signs the digest of;
       a run that is not started is closed failed, and a
       start the worker service refused (`{:unavailable, refusal}`: its
       keeper starts no runner) is closed failed with CYFR's words for the
       refusal's reason, the words of a run its runner never took
       (`Prima.WorkerAPI.runner_refusal/1`), or for a reason without them
       with the service's sentence, "the execution worker refused the
       start: …", and one refused for room (`{:no_memory, held}`) with the one sentence of
       what holds the memory alone (`Prima.LocusPool.refusal_sentence/1`). A start
       whose answer was lost after the worker service may have acted is
       reconciled against the attempt, never dispatched again: a runner
       that attached keeps the run, and a run no runner attached to is
       closed failed as "the execution worker did not answer the start"
       (a runner attaching after that finds no attempt and stops);
    5. the waiter waits for the attempt to close the run (the attempt's
       `{Opus.Attempt, pid, result}` message, or its exit) and answers
       what the close recorded.

  A waiter that exits kills its run: its attempt asks the worker service
  to kill the runner. An attempt that stops without closing the run — its
  runner exited, its row lapsed or was lost — has the run closed lost
  (`Opus.Close.lost/1`), which answers the row as it stands, and then the
  worker service is asked to kill its runner, unless the run was never
  started; that kill is the one the run is counted by as an unreaped kill.
  An attempt whose row another writer ended answers its waiter itself and
  kills and counts its runner (`Opus.Attempt`'s "A row another's write
  ended"), so `stop/2` never kills a waiter.

  `claim/4` admits a run for a runner that already runs instead of
  starting one: a reagent's child, run in its parent's runner. The run's
  attempt is claimed for that runner and handed to it
  (`Opus.Attempt.hand_over/1`), so nothing on CYFR waits for it,
  and the runner closes it as it closes its own.

  A child's caller, called or spawned, holds the invoke-budget slot it charged under
  the guard under the key `opts[:held_invoke]` names, with `opts[:charge]`
  naming its charge row; the run's attempt takes it over, and gives it back when it stops.
  A run refused before its attempt opens gives it back here.

  A run's input is its call document (`Prima.Call`): the function the
  run calls and its arguments. Every entry here takes it whole, as
  admission settles it; nothing here reads or changes it.

  `cancel/2` cancels a running execution's row and kills what runs it
  (`stop/2`). Every terminal write of a run fails the descendants still
  open under it in its own transaction (`Arca.Execution.settle_descendants!/2`),
  and `settled/2`, after that write commits, announces them, gives back
  their budget slots and stops what runs each.
  """

  use Prima.InstanceParticipant

  require Logger

  alias Opus.{Admission, Assignments, Attempt, Charge, Close, Events, Keys, Record, Telemetry}
  alias Opus.WorkerClient
  alias Prima.{WorkerAPI, WorkerAuth}
  alias Sanctum.Context

  @slot_wait_ms 30_000

  @typedoc """
  A run claimed for a runner that already runs: its signed assignment, its
  attempt's keys, its attempt by the ids its CYFR's file holds, and what
  its vault edge discloses (`secrets`): a disclosed
  entry's projected fields or a publisher's provided values, and never an
  attach-only entry's or a share's, which CYFR attaches to the run's
  requests instead.
  """
  @type claimed :: %{
          assignment: Prima.Assignment.token(),
          attempt_keys: WorkerAuth.attempt_keys(),
          attempt: WorkerAuth.attempt(),
          secrets: %{optional(String.t()) => String.t()}
        }

  @typedoc """
  A run `admit/4` admitted and has not dispatched: the calling process is
  its waiter, and only `dispatch/1` in that process carries it on.
  """
  @opaque admitted_run :: {map(), WorkerAPI.endpoint(), keyword()}

  @doc """
  Run `reference` with the call document `call` in `ctx` on a worker
  service. `opts` are
  `Opus.Admission.admit/4`'s (without `:service_id`, `:boot_id`
  and `:worker`, which dispatch sets) and `:class`. Answers the run's result
  as its close recorded it, or `{:error, :execution_unavailable}` when no
  configured worker service answers.
  """
  @spec run(Context.t(), String.t(), Prima.Call.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run(%Context{} = ctx, reference, call, opts \\ [])
      when is_binary(reference) and is_map(call) and is_list(opts) do
    with {:ok, admitted, _execution_id} <- admit(ctx, reference, call, opts),
         do: dispatch(admitted)
  end

  @doc """
  The first step of `run/4` alone: select the worker service and admit
  the run with the calling process as its waiter. Answers the admitted run,
  which `dispatch/1` in the same process carries on, and its execution's
  id; a refusal answers what `run/4` would, with nothing dispatched.
  """
  @spec admit(Context.t(), String.t(), Prima.Call.t(), keyword()) ::
          {:ok, admitted_run(), String.t()} | {:error, term()}
  def admit(%Context{} = ctx, reference, call, opts)
      when is_binary(reference) and is_map(call) and is_list(opts) do
    with {:ok, worker} <- worker(reference),
         admission_opts =
           Keyword.merge(opts,
             service_id: worker.service,
             boot_id: worker.boot,
             worker: worker.endpoint
           ),
         {:ok, admitted} <- Admission.admit(ctx, reference, call, admission_opts) do
      {:ok, {admitted, worker.endpoint, opts}, admitted.execution_id}
    else
      {:error, _reason} = refused ->
        give_back_invoke(ctx, opts)
        refused
    end
  end

  @doc """
  Steps 2 to 5 of `run/4` for a run `admit/4` admitted in the calling
  process: take its slot, start it and wait for its close. Answers the
  run's result as its close recorded it.
  """
  @spec dispatch(admitted_run()) :: {:ok, map()} | {:error, term()}
  def dispatch({admitted, endpoint, opts}), do: dispatch(admitted, endpoint, opts)

  @doc """
  Admit `reference` with the call document `call` in `ctx` for a runner
  that already runs
  on a worker service, and hand it the run. `opts` are
  `Opus.Admission.admit/4`'s, with `:service_id`, `:boot_id` and
  `:worker` naming the worker service the runner belongs to (its id, its
  boot and its `t:Prima.WorkerAPI.endpoint/0`), and `:runner` the runner.

  In order: the run is admitted with the calling process as its waiter;
  its attempt takes a `:child` execution slot, waiting as `run/4` does; its
  assignment is signed; the attempt row is claimed for the runner
  (`Arca.ExecutionAttempts.claim/5`, under the run's grant) and what the
  run's vault edge discloses is unsealed (`Opus.Attempt.attach/3`);
  and the attempt is handed to the
  runner (`Opus.Attempt.hand_over/1`). Answers
  `{:ok, claimed}` (`t:claimed/0`), or, when any step refuses, the refusal
  the run was closed with: `{:error, reason}` as `Opus.Close`
  answered, a `{:setup_required, payload}` refusal included.
  """
  @spec claim(Context.t(), String.t(), Prima.Call.t(), keyword()) ::
          {:ok, claimed()} | {:error, term()}
  def claim(%Context{} = ctx, reference, call, opts)
      when is_binary(reference) and is_map(call) and is_list(opts) do
    case Admission.admit(ctx, reference, call, opts) do
      {:ok, admitted} ->
        hand_over(admitted, Keyword.fetch!(opts, :runner), Keyword.fetch!(opts, :boot_id))

      {:error, _reason} = refused ->
        give_back_invoke(ctx, opts)
        refused
    end
  end

  @doc """
  Cancel a running execution: the tenant-scoped record cancel
  (`Opus.Record.cancel/2`) first, which decides whether this caller may
  cancel it and is the only thing that decides the cancel, and which
  settles its descendants in its write; then what runs it is stopped
  (`stop/2`) and the cancel telemetry fires. A run cancelled while it is
  queued for its execution slot gives back its invoke-budget slot and its
  charge row here, and never takes the slot.
  """
  @spec cancel(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def cancel(%Context{} = ctx, execution_id) do
    # The record cancel enforces tenant ownership and the running
    # precondition, so it must succeed before the id-keyed registry is
    # touched: a caller must not stop another tenant's run by its id.
    case Record.cancel(ctx, execution_id) do
      {:ok, record} ->
        # The descendants' rows ended in the cancel's own write, so
        # stopping the run, which stops what it started, lapses none of
        # them.
        stop(ctx.instance, execution_id)
        Opus.Telemetry.execute_cancelled(record, ctx.user_id)
        {:ok, %{cancelled: true, execution_id: execution_id}}

      error ->
        error
    end
  end

  @doc """
  What follows, after its commit, a terminal write that settled
  descendants (`Arca.Execution.settle_descendants!/2`): each descendant's
  closed questions, failure telemetry and `execution.failed` event, then
  each live root-budget slot it held given back by its charge
  (`Sanctum.Authority.release_invoke/3`), then what runs it stopped
  (`stop/2`). Every row ended in that write, so no descendant starts on
  an execution slot a stopped sibling gives back. Each step runs whatever
  the one before did: a publication that cannot be made is logged, and
  never leaves a descendant running.
  """
  @spec settled(Prima.Instance.t(), [map()]) :: :ok
  def settled(%Prima.Instance{} = instance, descendants) when is_list(descendants) do
    Enum.each(descendants, &announce_settled(instance, &1))

    Enum.each(descendants, fn descendant ->
      after_settled(descendant, "slot", fn ->
        Enum.each(
          descendant.charges,
          &Sanctum.Authority.release_invoke(instance, &1.reservation_id, &1.id)
        )
      end)

      after_settled(descendant, "stop", fn -> stop(instance, descendant.id) end)
    end)
  end

  defp announce_settled(instance, descendant) do
    after_settled(descendant, "questions", fn ->
      Record.questions_ended(instance, descendant.athanor_id, descendant.closed_questions)
    end)

    after_settled(descendant, "telemetry", fn ->
      Telemetry.row_failed(instance, descendant, %{
        error: descendant.error_message,
        error_class: :cancelled,
        ended_at: descendant.completed_at,
        duration_ms: descendant.duration_ms
      })
    end)

    after_settled(descendant, "event", fn ->
      owner = Prima.Actor.in_athanor(instance, descendant.athanor_id)

      Events.publish(descendant.id, owner, "execution.failed", descendant.event_seq, %{
        "status" => "failed",
        "error" => descendant.error_message
      })
    end)
  end

  defp after_settled(descendant, what, fun) do
    fun.()
  rescue
    exception ->
      Logger.error(
        "[Opus.Dispatch] #{descendant.id} was settled, but its #{what} failed: " <>
          Prima.LogFilter.exception_message(exception)
      )
  catch
    :exit, reason ->
      Logger.error(
        "[Opus.Dispatch] #{descendant.id} was settled, but its #{what} failed: " <>
          Prima.LogFilter.inspect_reason(reason)
      )
  end

  @doc """
  Stop what runs `instance`'s `execution_id`, for a caller that already
  ended its row:
  the row's terminal write decided, and nothing here does more than
  release.

  The run's attempt is told, without waiting for it
  (`Opus.Attempt.stop_ended/2`), and does the rest of a run it owns for
  itself: it kills what runs the run through its worker service, counts
  that kill, gives back what the run held and answers its waiter as the
  row stands; its own check each second does the same for a closer that
  never got here. So a run whose waiter has not started it (`:admitted`),
  and a dispatched run or one handed to its runner (`claim/4`), are their
  attempt's. A run handed to its runner shares that runner with the rest
  of its subtree, which runs on, and a close of it that the ended row
  refuses, reaching the runner before it hears of the stop, ends that
  whole subtree: its worker service is therefore asked to kill it here
  too, before the caller is answered, and the attempt's own kill is the
  one counted. Any other holder under the id in `Opus.Registry` is a
  process of this BEAM (a turn root's, a task that has not dispatched
  yet), and is killed; that kill reaches nothing native, and is counted
  as nothing. An entry of another CYFR, or of another opening of this
  one, is not `instance`'s and is left alone.

  A repeat finds no attempt to stop and gives nothing back again.
  """
  @spec stop(Prima.Instance.t(), String.t()) :: :ok
  def stop(%Prima.Instance{} = instance, execution_id) when is_binary(execution_id) do
    Attempt.stop_ended(instance, execution_id)

    case own_entry(instance, execution_id) do
      {_waiter, :admitted} ->
        :ok

      {holder, {:dispatched, endpoint}} ->
        stop_handed_over(instance, holder, endpoint, execution_id)

      {pid, _value} ->
        Process.exit(pid, :kill)

      nil ->
        :ok
    end

    :ok
  end

  # The entry under the id, when its value names `instance`: every entry
  # carries the CYFR its run is in (`register_waiter/2`, `Opus.TurnRoot`,
  # `Opus.Attempt`'s hand-over).
  defp own_entry(instance, execution_id) do
    case Registry.lookup(Opus.Registry, Attempt.registry_key(instance, execution_id)) do
      [{pid, {%Prima.Instance{} = registered, value}}] ->
        if Prima.Instance.same?(registered, instance), do: {pid, value}

      _none_or_unowned ->
        nil
    end
  end

  # The entry of a run handed to its runner is its attempt's own; any other
  # is a waiter's, whose run its attempt and waiter stop.
  defp stop_handed_over(instance, holder, endpoint, execution_id) do
    if holder == Attempt.whereis(instance, execution_id),
      do: WorkerClient.kill(instance, endpoint, execution_id)

    :ok
  end

  @typedoc """
  A worker service a run can be dispatched to: its configured service id,
  the boot its status answered, and its endpoint.
  """
  @type worker :: %{service: String.t(), boot: String.t(), endpoint: WorkerAPI.endpoint()}

  @doc """
  The worker service runs are dispatched to: the first entry of
  `config :cyfr, :locus_runtime_workers` (a `t:Prima.WorkerAPI.endpoint/0`, whose
  `reagents` list names the name-level references it alone runs, or is
  nil) whose status answers its configured id, with the boot that status
  names; an entry that does not answer, or answers as another service, is
  skipped. Each entry is asked for its status now. `worker/1` also
  requires the entry to run `reference`: a `reagents` of nil runs any, a
  list runs its members, and an entry of any other shape runs none, so a
  restriction written in a shape this module does not read never widens
  to every reagent.
  `{:error, :execution_unavailable}` when no entry qualifies or answers.
  """
  @spec worker() :: {:ok, worker()} | {:error, :execution_unavailable}
  def worker, do: select(fn _entry -> true end)

  @spec worker(String.t()) :: {:ok, worker()} | {:error, :execution_unavailable}
  def worker(reference) when is_binary(reference) do
    name = name_of(reference)

    select(fn entry ->
      case entry do
        %{reagents: nil} -> true
        %{reagents: names} when is_list(names) -> name != nil and name in names
        _ -> false
      end
    end)
  end

  defp select(runs?) do
    :cyfr
    |> Application.get_env(:locus_runtime_workers, [])
    |> Enum.find_value({:error, :execution_unavailable}, fn
      %{id: id, url: url} = entry when is_binary(id) and is_binary(url) ->
        if runs?.(entry), do: answering(entry)

      _ ->
        nil
    end)
  end

  defp answering(%{id: id} = entry) do
    endpoint = Map.put_new(entry, :reagents, nil)

    case WorkerClient.status(endpoint) do
      {:ok, %{service: ^id, boot: boot}} when is_binary(boot) ->
        {:ok, %{service: id, boot: boot, endpoint: endpoint}}

      _ ->
        nil
    end
  end

  defp name_of(reference) do
    case Prima.EntryRef.to_name_ref(reference) do
      {:ok, name} -> name
      {:error, _reason} -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Dispatch
  # ---------------------------------------------------------------------------

  defp dispatch(admitted, endpoint, opts) do
    instance = admitted.close.ctx.instance
    registered? = register_waiter(instance, admitted.execution_id)

    try do
      slot_wait = min(admitted.timeout_ms, @slot_wait_ms)

      # Only a run whose attempt holds its slot, its row still live, is
      # started, and its registration says so before the start sets off:
      # a run that was not started has no runner to kill.
      started? =
        case Attempt.take_slot(admitted.attempt, class(opts), slot_wait) do
          :ok ->
            mark_dispatched(instance, admitted.execution_id, endpoint)
            start(admitted, endpoint)
            true

          :closed ->
            false
        end

      case wait(admitted.attempt, admitted.close) do
        {:closed, result} ->
          result

        {:lost, result} ->
          if started?,
            do:
              kill_runner(
                instance,
                endpoint,
                admitted.execution_id,
                admitted.close.ctx.athanor_id
              )

          result
      end
    after
      if registered?,
        do:
          Registry.unregister(
            Opus.Registry,
            Attempt.registry_key(instance, admitted.execution_id)
          )
    end
  end

  # The assignment is signed once the attempt holds its slot, so its claim
  # window is not spent waiting for one, and the start sends the call's
  # bytes the signing answered, the ones it signed the digest of. A run
  # that is not started is closed failed by its attempt; one whose start's
  # answer was lost is closed only if no runner attached
  # (`Opus.Attempt.refuse/2`), since the worker service may have started it.
  defp start(admitted, endpoint) do
    with {:signed, {:ok, issued}} <- {:signed, Assignments.issue(admitted.assignment)},
         {:ok, worker_key} <- Keys.locus_runtime_key(admitted.assignment.service),
         {:ok, sealed} <-
           WorkerAuth.seal_attempt_keys(
             WorkerAuth.dispatch_seal_key(worker_key),
             issued.attempt_keys
           ),
         :ok <- WorkerClient.start(endpoint, issued.assignment, issued.input, sealed) do
      :ok
    else
      {:signed, {:error, reason}} ->
        refuse(admitted, "the execution assignment could not be signed", reason)

      # The worker service refused the start and started nothing, and
      # there is nothing to reconcile. The run fails with CYFR's words for
      # the keeper's reason, whichever way its refusal came, or with the
      # service's sentence for a reason CYFR has none for.
      {:error, {:unavailable, %{reason: reason, message: message}}} ->
        refuse(
          admitted,
          WorkerAPI.runner_refusal(reason) ||
            "the execution worker refused the start: " <> message,
          {:unavailable, reason}
        )

      # Refused for room: what holds the memory, in its one sentence alone.
      {:error, {:no_memory, held}} ->
        refuse(admitted, Prima.LocusPool.refusal_sentence(held), :no_memory)

      {:error, :lost} ->
        case Attempt.refuse(admitted.attempt, "the execution worker did not answer the start") do
          :attached ->
            Logger.warning(
              "[Opus.Dispatch] #{admitted.execution_id}: the start's answer was " <>
                "lost, and its runner attached"
            )

          :closed ->
            Logger.error(
              "[Opus.Dispatch] #{admitted.execution_id} was not started: the " <>
                "start's answer was lost, and no runner attached"
            )
        end

      {:error, reason} ->
        refuse(admitted, "the execution worker did not start the run", reason)
    end
  end

  # The attempt of a run claimed for a runner already running. Every
  # refusal closes the run, which answers its waiter, this process, what the
  # close recorded.
  defp hand_over(admitted, runner, boot) do
    slot_wait = min(admitted.timeout_ms, @slot_wait_ms)

    with :ok <- Attempt.take_slot(admitted.attempt, :child, slot_wait),
         {:ok, issued} <- sign(admitted),
         claimant =
           Map.merge(issued.attempt, %{
             instance: admitted.close.ctx.instance,
             runner: runner,
             boot: boot
           }),
         :ok <- claim_row(admitted, claimant),
         {:ok, secrets} <-
           Attempt.attach(admitted.close.ctx.instance, admitted.execution_id, claimant),
         :ok <- Attempt.hand_over(admitted.attempt) do
      {:ok,
       %{
         assignment: issued.assignment,
         attempt_keys: issued.attempt_keys,
         attempt: issued.attempt,
         secrets: secrets
       }}
    else
      _refused ->
        Attempt.refuse(admitted.attempt, "the execution could not be handed to its runner")

        case wait(admitted.attempt, admitted.close) do
          {_ended, {:error, _reason} = refused} -> refused
          {_ended, {:ok, _result}} -> {:error, "Execution attempt ended before it closed"}
        end
    end
  end

  defp sign(admitted) do
    case Assignments.issue(admitted.assignment) do
      {:ok, issued} ->
        {:ok, issued}

      {:error, reason} ->
        refuse(admitted, "the execution assignment could not be signed", reason)
    end
  end

  defp claim_row(admitted, claimant) do
    case Arca.ExecutionAttempts.claim(
           Prima.Actor.in_athanor(admitted.close.ctx.instance, claimant.athanor_id),
           claimant.attempt,
           claimant.fence,
           claimant.runner,
           grant: Keyword.fetch!(admitted.close.admission, :grant),
           verify: &Sanctum.ExecutionStanding.verify(admitted.close.ctx.instance, &1)
         ) do
      :ok -> :ok
      {:error, reason} -> refuse(admitted, "the execution could not be claimed", reason)
    end
  end

  defp refuse(admitted, sentence, reason) do
    Logger.error("[Opus.Dispatch] #{admitted.execution_id} was not started: #{inspect(reason)}")

    _closed = Attempt.refuse(admitted.attempt, sentence)
    :ok
  end

  # The waiter's entry says how far the run has come, which is what
  # `stop/2` reads: `:admitted` until its attempt holds its slot, and then
  # `{:dispatched, endpoint}`, set before the start sets off, each beside
  # the CYFR the run is in. A process that registered the id itself (a
  # background task, before it runs what it registered) keeps its entry,
  # with the same values.
  defp register_waiter(instance, execution_id) do
    key = Attempt.registry_key(instance, execution_id)

    case Registry.register(Opus.Registry, key, {instance, :admitted}) do
      {:ok, _owner} ->
        true

      {:error, {:already_registered, owner}} when owner == self() ->
        Registry.update_value(Opus.Registry, key, fn _ -> {instance, :admitted} end)
        false

      {:error, {:already_registered, _other}} ->
        false
    end
  end

  # An entry another process holds is not the waiter's to change.
  defp mark_dispatched(instance, execution_id, endpoint) do
    Registry.update_value(Opus.Registry, Attempt.registry_key(instance, execution_id), fn _ ->
      {instance, {:dispatched, endpoint}}
    end)

    :ok
  end

  defp class(opts) do
    cond do
      opts[:class] == :background -> :background
      opts[:parent_execution_id] -> :child
      true -> :root
    end
  end

  defp wait(pid, close) do
    ref = Process.monitor(pid)

    receive do
      {Attempt, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        {:closed, result}

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {:lost, Close.lost(close)}
    end
  end

  # A kill that found a runner is counted. A waiter kills its lost run's
  # runner only after closing the run, so the runner's exit report finds
  # nothing left to lapse.
  defp kill_runner(instance, endpoint, execution_id, tenant) do
    if WorkerClient.kill(instance, endpoint, execution_id) == :ok,
      do: Attempt.note_unreaped(instance, tenant, execution_id)

    :ok
  end

  defp give_back_invoke(ctx, opts) do
    with slot when is_binary(slot) <- opts[:held_invoke],
         %Prima.Authority{} = authority <- opts[:authority] do
      Sanctum.Authority.release_invoke(ctx.instance, authority.budget.id, slot)
      Charge.give_back(authority, charge: opts[:charge], ctx: ctx)
    end

    :ok
  end
end
