# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TurnRoot do
  @moduledoc """
  The logical root a host loop holds for a turn: an `executions` row of
  kind `turn`, its attempt and reservation, and a `:root` slot on the
  calling process — admitted like a WASM root, without a guest.

  The calling process is the slot holder for the turn's life: it claims
  here, and pauses, resumes or releases from the same pid. It waits on no
  child itself: every child is dispatched from a worker of its own, the
  child's waiter, so a child that is stopped or times out ends that
  worker and never the holder. A pause suspends the keeper, moves the
  turn, its attempt and its root out of `running` in one transaction
  (`Arca.TurnStorage.pause/3`), and only then stops the keeper and gives
  the slot back, so a crash between leaves a paused row and a slot the
  execution slots' monitor releases — never a running row with no holder.
  A pause whose rows did not move resumes the same keeper, so the claim's
  keeper is always the one a later pause or release stops. A turn's end
  keeps the same order: its holder suspends the keeper before the terminal
  write, and the release stops it. A resume takes the slot first and moves
  the rows only once it holds one.

  The slot is one of the execution slots (`Prima.Slots`, the instance
  `Opus.Slots`), keyed by the athanor. It is taken together with
  the registry entry that lets a cancel find the holder
  (`Opus.Dispatch.stop/2`), and both are given back together. A
  claim or an adoption reads its row once it holds both: a root whose row
  ended while it waited for the slot, when a cancel found no holder to
  stop, gives them straight back and is refused. A cancel that finds the
  holder kills it; nothing native runs in it, so the kill is not counted
  against the athanor as an unreaped one.

  A turn a schedule's line started (`:schedule_id` and `:occurrence_id`)
  is that schedule's fire: its root names the schedule, its admission
  moves the claimed occurrence to `started` in the admitting transaction
  (`Arca.Execution.admit/2`, only for the boot that holds the claim), and
  the fire's one admission decision (tool `schedule`, action `fire`, its
  input naming the schedule and the occurrence) is opened before the root
  is written, under the call id the root's row then names, and closed with
  the admission's answer. So the record of why a turn with nobody present
  started is one line from its root back to the fire.
  """

  use Prima.InstanceParticipant

  alias Opus.{Admission, LeaseWatch, Record}
  alias Prima.Slots
  alias Sanctum.Context

  @slots Opus.Slots
  @slot_wait_ms 30_000

  @typedoc """
  What the holder gives back when it lets the root go: its slot, and
  whether this process registered the execution in
  `Opus.Registry` (a process registered already keeps its entry).
  """
  @type token :: %{
          slot: reference(),
          registered: boolean(),
          key: {Prima.Instance.id(), String.t()},
          execution_id: String.t()
        }

  @type claim :: %{
          execution_id: String.t(),
          attempt: String.t(),
          authority: Prima.Authority.t(),
          activation_digest: String.t() | nil,
          lease_until: DateTime.t(),
          budget_id: String.t(),
          token: token(),
          keeper: pid()
        }

  @doc """
  Claim the root for `agent_ref` under its default profile: load the
  authority, admit the row with its attempt and reservation, take the
  `:root` slot on the calling process, start the keeper. `opts`:
  `:turn_id`, `:envelope` (the input the row's envelope describes),
  `:tick_ms` (the keeper's period), and for a schedule's turn both
  `:schedule_id` and `:occurrence_id` (the moduledoc's last paragraph). A refused slot
  answers `{:error, {:slot_refused, sentence}}` and fails the row; a row
  that ended while the claim waited for its slot answers
  `{:error, :not_running}`, and one that could not be read then
  `{:error, :unavailable}`, the slot given back.
  """
  @spec claim(Context.t(), String.t(), keyword()) :: {:ok, claim()} | {:error, term()}
  def claim(%Context{} = ctx, agent_ref, opts \\ []) do
    case Keyword.take(opts, [:schedule_id, :occurrence_id]) do
      [schedule_id: schedule_id, occurrence_id: occurrence_id]
      when is_binary(schedule_id) and is_binary(occurrence_id) ->
        fired(ctx, agent_ref, schedule_id, occurrence_id, opts)

      [] ->
        admit(ctx, agent_ref, opts)
    end
  end

  # A schedule's fire, admitted under its own decision.
  defp fired(ctx, agent_ref, schedule_id, occurrence_id, opts) do
    request_id = ctx.request_id || Prima.UUID7.request_id()
    call_id = Prima.UUID7.generate_id("call")
    ctx = %{ctx | request_id: request_id, call_id: call_id}

    decision =
      Prima.Decision.new(
        call_id: call_id,
        request_id: request_id,
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        plane: :external,
        tool: "schedule",
        action: "fire",
        inserted_at: DateTime.utc_now(),
        admission: :admitted
      )

    Sanctum.Decisions.open(ctx, decision, %{
      method: "cron/fire",
      input: %{schedule_id: schedule_id, occurrence_id: occurrence_id, reference: agent_ref}
    })

    started = System.monotonic_time()
    answer = admit(ctx, agent_ref, opts)

    Sanctum.Decisions.close(ctx, call_id, %{
      result:
        case answer do
          {:ok, claim} -> {:ok, %{execution_id: claim.execution_id}}
          {:error, _} = refused -> refused
        end,
      duration_ms:
        System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond),
      routed_to: Opus.service()
    })

    answer
  end

  defp admit(ctx, agent_ref, opts) do
    with {:ok, %{authority: authority, stamp: stamp}} <-
           Admission.authority_and_stamp_for(ctx, :default, agent_ref),
         record = build_record(ctx, agent_ref, authority, stamp, opts),
         :ok <-
           Record.write_started(
             ctx,
             record,
             [
               retention_class: "chat_step",
               reservation: %{budget_id: authority.budget.id, cap: authority.budget.cap},
               consent_id: authority.consent_id
             ] ++ Keyword.take(opts, [:occurrence_id])
           ),
         {:ok, token} <- claim_slot(ctx, record) do
      {:ok, keeper} =
        LeaseWatch.start(ctx.instance, record.id, record.attempt, Keyword.take(opts, [:tick_ms]))

      {:ok,
       %{
         execution_id: record.id,
         attempt: record.attempt,
         authority: authority,
         activation_digest: record.activation_digest,
         lease_until: Record.lease_until(ctx.instance),
         budget_id: authority.budget.id,
         token: token,
         keeper: keeper
       }}
    end
  end

  @doc """
  Pause the turn root from the holder: the keeper is suspended, the turn,
  its attempt and its root leave `running` together, then the keeper
  stops and the slot is released. A move that fails answers its error
  with the claim unchanged: its keeper renews again and its slot is held.
  `opts`: `:claim`, `:turn_id`, `:fence`, `:reason`, `:launch_step_id`,
  `:uncertain`. Answers the paused turn.
  """
  @spec pause(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def pause(%Context{} = ctx, _execution_id, opts) do
    claim = Keyword.fetch!(opts, :claim)
    LeaseWatch.suspend(claim.keeper)
    turn_id = Keyword.fetch!(opts, :turn_id)

    moved =
      case Keyword.get(opts, :uncertain) do
        # A call whose outcome is unknown: the step's mark, the covering
        # aborted row and the pause are one transaction.
        %{step_id: _} = uncertain ->
          Arca.TurnStorage.pause_uncertain(
            Sanctum.Context.actor(ctx),
            turn_id,
            Map.put(uncertain, :fence, Keyword.get(opts, :fence))
          )

        nil ->
          with {:ok, turn} <-
                 Arca.TurnStorage.pause(Sanctum.Context.actor(ctx), turn_id, %{
                   fence: Keyword.get(opts, :fence),
                   reason: Keyword.fetch!(opts, :reason),
                   launch_step_id: Keyword.get(opts, :launch_step_id)
                 }),
               do: {:ok, %{turn: turn, aborted: nil}}
      end

    case moved do
      {:ok, %{turn: turn, aborted: aborted}} ->
        LeaseWatch.stop(claim.keeper)
        give_back(claim.token)
        {:ok, %{turn: turn, execution_id: turn.root_execution_id, aborted: aborted}}

      {:error, _} = error ->
        # The rows did not move: the turn still runs, and the claim's own
        # keeper renews its lease again.
        LeaseWatch.resume(claim.keeper)
        error
    end
  end

  @doc """
  Resume a paused turn root from the process that will hold it: the slot
  first (a refusal leaves everything paused), then the rows, under the
  grant the root's attempt stores (`Arca.TurnStorage.resume/3`: a root
  whose athanor was archived since stays paused), then a keeper. `opts`:
  `:turn_id`, `:fence`, `:tick_ms`.
  Answers the claim the loop keeps.
  """
  @spec resume(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def resume(%Context{} = ctx, execution_id, opts) do
    with {:ok, token} <- take_slot(ctx, execution_id, @slot_wait_ms) do
      until = Record.lease_until(ctx.instance)

      case Arca.TurnStorage.resume(Sanctum.Context.actor(ctx), Keyword.fetch!(opts, :turn_id), %{
             fence: Keyword.get(opts, :fence),
             grant: :stored,
             verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
           }) do
        {:ok, turn} ->
          {:ok, keeper} =
            LeaseWatch.start(
              ctx.instance,
              execution_id,
              turn.attempt,
              Keyword.take(opts, [:tick_ms])
            )

          {:ok,
           %{
             execution_id: execution_id,
             attempt: turn.attempt,
             lease_until: until,
             token: token,
             keeper: keeper,
             turn: turn
           }}

        {:error, _} = error ->
          give_back(token)
          error
      end
    end
  end

  @doc """
  Adopt a root whose successor attempt a takeover already opened
  (`Arca.TurnStorage.takeover/3`): the slot and a keeper for
  `opts[:attempt]`, nothing else. `opts`: `:attempt`, `:tick_ms`. A row no longer running at that attempt once the slot is
  held answers `{:error, :not_running}` (`{:error, :unavailable}` when it
  could not be read), the slot given back.
  """
  @spec adopt(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def adopt(%Context{} = ctx, execution_id, opts) do
    attempt = Keyword.fetch!(opts, :attempt)

    with {:ok, token} <- take_slot(ctx, execution_id, @slot_wait_ms),
         {:ok, token} <- hold_live(ctx, execution_id, attempt, token) do
      {:ok, keeper} =
        LeaseWatch.start(ctx.instance, execution_id, attempt, Keyword.take(opts, [:tick_ms]))

      {:ok,
       %{
         execution_id: execution_id,
         attempt: attempt,
         lease_until: Record.lease_until(ctx.instance),
         token: token,
         keeper: keeper
       }}
    end
  end

  @doc """
  Local cleanup once the turn's terminal write landed
  (`Arca.TurnStorage.finish/4`): the keeper stops and the slot is
  released. The holder suspended the keeper before that write
  (`Opus.suspend_lease_watch/1`), so no renewal finds the root ended
  and exits the holder before this stop. `opts`: `:claim`; `:failed` — a
  sentence — closes a root still open as failed first, for a turn that
  ended before it carried its root (a row the turn's own terminal write
  could not reach).
  """
  @spec release(Context.t(), String.t(), keyword()) :: :ok
  def release(%Context{} = ctx, execution_id, opts) do
    %{keeper: keeper, token: token} = claim = Keyword.fetch!(opts, :claim)
    LeaseWatch.stop(keeper)

    case Keyword.get(opts, :failed) do
      error when is_binary(error) -> fail_open_root(ctx, execution_id, claim.attempt, error)
      _ -> :ok
    end

    give_back(token)
  end

  # A row the turn's terminal write already closed matches nothing here.
  # A failure retires work: it needs the attempt's stored stamp, never a
  # grant that still stands. The descendants it settles are stopped once
  # it commits.
  defp fail_open_root(ctx, execution_id, attempt, error) do
    case Arca.Execution.record_end(
           Sanctum.Context.actor(ctx),
           execution_id,
           "failed",
           %{completed_at: DateTime.utc_now(), duration_ms: 0, error_message: error},
           attempt,
           grant: :stored,
           verify: &Sanctum.ExecutionStanding.stamp_only/1
         ) do
      {:ok, ended} -> Opus.Dispatch.settled(ctx.instance, ended.settled)
      _not_ended -> :ok
    end
  end

  defp build_record(ctx, agent_ref, authority, stamp, opts) do
    record =
      Record.new(ctx, agent_ref, Keyword.get(opts, :envelope, %{}),
        kind: "turn",
        turn_id: Keyword.get(opts, :turn_id),
        profile_id: authority.profile_id,
        schedule_id: Keyword.get(opts, :schedule_id)
      )

    case stamp do
      %{activation_digest: digest, activation_graph: graph} ->
        case Compendium.encode_activation_graph(graph) do
          {:ok, encoded} -> %{record | activation_digest: digest, activation_graph: encoded}
          {:error, _} -> %{record | activation_digest: digest}
        end

      _ ->
        record
    end
  end

  # A refused slot fails the row it would have held: the claim is over
  # before it began, and the row says so.
  defp claim_slot(ctx, record) do
    case take_slot(ctx, record.id, @slot_wait_ms) do
      {:ok, token} ->
        hold_live(ctx, record.id, record.attempt, token)

      {:error, sentence} ->
        _ = Record.write_failed(Record.fail(record, sentence))
        {:error, {:slot_refused, sentence}}
    end
  end

  # A root whose row ended while its holder waited for the slot (a cancel
  # then finds no holder registered to stop) gives the slot straight back
  # and is refused `:not_running`. The row is read once the slot and the
  # registration are held, so a row that ends after the read finds the
  # holder registered, and one that ended before is seen here. A row that
  # cannot be read is refused `:unavailable`, the slot given back.
  defp hold_live(ctx, execution_id, attempt, token) do
    case Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), execution_id) do
      %{attempt: ^attempt, state: "running"} ->
        {:ok, token}

      {:error, _reason} ->
        give_back(token)
        {:error, :unavailable}

      _ended ->
        give_back(token)
        {:error, :not_running}
    end
  end

  # The `:root` slot on the calling process, waiting at most `wait_ms`,
  # and the registry entry a cancel finds the holder by, taken together;
  # a refusal is the sentence it means to the caller.
  defp take_slot(ctx, execution_id, wait_ms) do
    case Slots.acquire(@slots, Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id), :root,
           wait_ms: wait_ms
         ) do
      {:ok, ref} ->
        {:ok,
         %{
           slot: ref,
           registered: register(ctx.instance, execution_id),
           key: Opus.Attempt.registry_key(ctx.instance, execution_id),
           execution_id: execution_id
         }}

      {:error, reason} ->
        {:error, Slots.refusal(reason)}
    end
  end

  # Give the slot back and drop the registration, from the holding process.
  defp give_back(%{slot: ref, registered: registered?, key: key}) do
    Slots.release(@slots, ref)
    if registered?, do: Registry.unregister(Opus.Registry, key)
    :ok
  end

  # Register the holder for cancellation. An existing registration by the
  # same process (a background task that registered before it ran) is kept
  # as that process's, and is not dropped with the slot. The entry's value
  # carries the CYFR the run is in, so a stop answers only for its own.
  defp register(instance, execution_id) do
    case Registry.register(
           Opus.Registry,
           Opus.Attempt.registry_key(instance, execution_id),
           {instance, :running}
         ) do
      {:ok, _} -> true
      {:error, {:already_registered, _}} -> false
    end
  end
end
