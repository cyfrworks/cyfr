# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Sweeper do
  @moduledoc """
  Periodic sweep that lapses running executions whose lease lapsed,
  cancels the open work of an athanor that was archived, and reclaims the
  invoke-budget charges whose holders are gone.

  Runs every 60 seconds. A running row's attempt carries a lease
  (`execution_attempts.lease_until`) that its runner renews while the work
  runs, or that a turn root's keeper renews; a lapsed lease means nothing
  renewed it — the runner or its worker service is gone, a partition
  outlasted the lease, or a boot restarted. Each such execution is lapsed
  (`Opus.Lapse`), wherever it was dispatched, and the attempt
  process still open for it is stopped (`Opus.Attempt.stop_unclosed/3`),
  so its waiter answers the lapsed row.

  A tick sweeps each open CYFR (`Cyfr.Instances.open_instances/0`) whose
  opening acts (`Arca.ControlPlane.owner/1`: it holds the lease and has
  passed its checks), and each step of that CYFR's sweep only while that
  same opening still acts (`Arca.ControlPlane.owner?/2`), so a reopening
  that holds the lease before its checks pass sweeps nothing, and a sweep
  that spans a reopening stops. Each CYFR's sweep runs under a ticket of
  its opening (`Cyfr.Instances.Gate.held/2`): refused, while the CYFR
  closes or once it has, the CYFR is not swept until the next tick. The
  process starts only when
  `config :cyfr, :execution_sweeper_enabled` is true (the default).

  The sweep needs no claim of its own. Its authority is the attempt row:
  `Arca.ExecutionAttempts.lapse/2` matches the exact `lease_until` the
  scan observed, so two members sweeping one attempt produce one lapse
  and one no-op. What it does need is the database's clock
  (`Arca.ServerMetaStorage.now!/0`) for "the lease has run out", because
  two members could disagree about that and both would lapse: a member
  whose own clock runs fast would lapse attempts a peer is still
  renewing.

  ## Retired grants

  An archive retires the grant of every execution admitted in the athanor
  (`Sanctum.ExecutionStanding`), and `Opus.ArchiveWatch`
  cancels what is running when it hears of it. The announcement is only
  an accelerator: each sweep also pages through every open attempt whose
  stored grant no longer stands (`Sanctum.ExecutionStanding.retired_attempts/3`,
  a page at a time by attempt id, `bounds/0`) and asks for its normal
  cancellation — a turn's root ends the turn (`Arca.TurnStorage.finish/4`,
  which closes its attempt, its root row and its reservation together),
  any other run is cancelled as a caller's cancel is
  (`Opus.Dispatch.cancel/2`). Each write is a retirement under
  the attempt's stored stamp (`Cyfr.Boundaries.system_responsibilities/0`):
  it never needs the grant to stand, never reports success, and matches
  only the attempt that carries the stamp. The cursor advances only past a
  page the sweep has acted on, a member that no longer holds its slot
  stops at once, and every sweep starts a fresh scan, so work that a
  failure left, or that changed while a scan ran, is found by the next.
  Work whose runner cannot be reached stays retired — it can renew and do
  nothing — until its lease lapses here.

  ## Leaked budget charges

  Each sweep then reclaims, athanor by athanor, the invoke-budget charges
  no live holder will give back (`Arca.BudgetReservations.sweep/1`): a
  charge whose child never reached admission, or whose holder ended
  without giving it back (killed, its node gone, or the store unable to
  take the give-back), so a root's cap counts only live work.
  """

  use Prima.InstanceParticipant
  use GenServer
  require Logger
  require Prima.TestSeam

  alias Opus.{Attempt, Dispatch, Lapse}

  @sweep_interval_ms 60_000

  # One page of the retired scan.
  @retired_page 50

  @retired_message "the execution's athanor was archived"

  def start_link(opts \\ []) do
    # Timer-driven DB queries from a permanent process poison the test
    # sandbox (the lent connection outlives its owning test) — the gate
    # `Opus.Schedules.Scheduler` and `Cyfr.RetentionScheduler` have too;
    # test config turns it off and the sweep logic is exercised directly.
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :execution_sweeper_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      :ignore
    end
  end

  @impl true
  def init(_opts) do
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    :ok = sweep()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end

  @doc false
  # One sweep of every open CYFR, each for the opening that acts for it
  # now; none for a CYFR without one.
  def sweep do
    Enum.each(Cyfr.Instances.open_instances(), fn instance ->
      case Arca.ControlPlane.owner(instance) do
        {:ok, activation} ->
          Cyfr.Instances.Gate.held(instance, fn -> sweep(instance, activation) end)

        :none ->
          :ok
      end
    end)
  end

  defp sweep(instance, activation) do
    lapse_stale(instance, activation)
    retire_retired(instance, activation, nil)
    reclaim_charges(instance, activation, Sanctum.Tenancy.Athanors.list_active(instance))
  end

  # An opening that no longer acts stops at once; an athanor whose sweep
  # fails is swept again at the next tick.
  defp reclaim_charges(instance, activation, athanors) do
    Enum.reduce_while(athanors, :ok, fn athanor, :ok ->
      if Arca.ControlPlane.owner?(instance, activation) do
        reclaim_charges(instance, athanor.id)
        {:cont, :ok}
      else
        {:halt, :ok}
      end
    end)
  end

  defp reclaim_charges(instance, athanor_id) do
    case Arca.BudgetReservations.sweep(Prima.Actor.in_athanor(instance, athanor_id)) do
      {:ok, 0} ->
        :ok

      {:ok, reclaimed} ->
        Logger.info("[Opus.Sweeper] reclaimed #{reclaimed} budget charges in #{athanor_id}")

      {:error, reason} ->
        Logger.error(
          "[Opus.Sweeper] budget charges in #{athanor_id} were not reclaimed: #{inspect(reason)}"
        )
    end
  rescue
    exception ->
      Logger.error(
        "[Opus.Sweeper] budget charges in #{athanor_id} were not reclaimed: " <>
          Prima.LogFilter.exception_message(exception)
      )
  end

  defp lapse_stale(instance, activation) do
    stale =
      try do
        # Database time, not this member's: see the module doc. `now!/0`
        # raises when the store cannot answer, which the rescue below
        # turns into an empty sweep — a lease decision taken on a clock
        # that could not be read is the one thing that must not happen.
        Arca.Execution.list_stale_running(instance, Arca.ServerMetaStorage.now!())
      rescue
        e ->
          Logger.error(
            "[Opus.Sweeper] Failed to query stale executions: #{Prima.LogFilter.exception_message(e)}"
          )

          []
      end

    for record <- stale, Arca.ControlPlane.owner?(instance, activation) do
      if Lapse.lapse(instance, record),
        do:
          Attempt.stop_unclosed(instance, record.attempt, %{
            service_id: record.service_id,
            boot_id: record.boot_id,
            runner: nil
          })
    end

    :ok
  end

  # One page after another from `cursor`, each acted on before the cursor
  # moves past it; a short page ends the scan. A store that cannot answer
  # ends it too, and the next sweep scans afresh.
  defp retire_retired(instance, activation, cursor) do
    case Sanctum.ExecutionStanding.retired_attempts(
           Prima.Actor.system(instance),
           cursor,
           @retired_page
         ) do
      {:ok, []} ->
        :ok

      {:ok, page} ->
        if Enum.all?(page, &retire(instance, activation, &1)) and length(page) == @retired_page do
          {_execution_id, last, _athanor_id, _generation} = List.last(page)
          retire_retired(instance, activation, last)
        else
          :ok
        end

      {:error, reason} ->
        Logger.error("[Opus.Sweeper] retired attempts could not be listed: #{inspect(reason)}")

        :ok
    end
  end

  # The normal cancellation of one retired attempt, answering whether the
  # scan may go on: false once the opening it runs for no longer acts.
  defp retire(instance, activation, {execution_id, _attempt, athanor_id, generation}) do
    if Arca.ControlPlane.owner?(instance, activation) do
      {:ok, grant} = Prima.ExecutionGrant.new(athanor_id, generation)
      cancel(instance, execution_id, athanor_id, grant)
      true
    else
      false
    end
  rescue
    exception ->
      Logger.error(
        "[Opus.Sweeper] retired execution #{execution_id} was not cancelled: " <>
          Prima.LogFilter.exception_message(exception)
      )

      true
  end

  defp cancel(instance, execution_id, athanor_id, grant) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    case Arca.Execution.get_tenant(actor, execution_id) do
      %{kind: "turn", turn_id: turn_id} when is_binary(turn_id) ->
        end_turn(actor, execution_id, turn_id, grant)

      %{status: "running"} ->
        ctx = Sanctum.Context.internal(instance, athanor_id: athanor_id, scope: :athanor)
        _ = Dispatch.cancel(ctx, execution_id)
        :ok

      _other ->
        :ok
    end
  end

  # A turn's root ends with its turn, in the turn's one terminal
  # transaction, which settles its descendants; whatever still holds the
  # root or a descendant on this member is stopped once the rows have
  # ended, and so is every program session the turn started.
  defp end_turn(actor, execution_id, turn_id, grant) do
    with {:ok, turn} <- Arca.TurnStorage.get(actor, turn_id),
         {:ok, ended} <-
           Arca.TurnStorage.finish(actor, turn_id, "cancelled", %{
             fence: turn.fence,
             error: @retired_message,
             grant: grant,
             verify: &Sanctum.ExecutionStanding.stamp_only/1
           }) do
      Logger.info("[Opus.Sweeper] retired turn #{ended.id} ended cancelled")
      Opus.Programs.end_turn(actor.instance, actor.athanor_id, ended.id)
      Dispatch.settled(actor.instance, ended.settled)
      Dispatch.stop(actor.instance, execution_id)
    else
      {:error, reason} ->
        Logger.warning("[Opus.Sweeper] retired turn #{turn_id} was not ended: #{inspect(reason)}")
    end

    :ok
  end
end
