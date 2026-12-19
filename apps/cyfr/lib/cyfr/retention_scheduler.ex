# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RetentionScheduler do
  @moduledoc """
  Periodic retention cleanup of each open CYFR, run by one opening of a
  CYFR at a time.

  A cycle asks for the CYFR's `retention` claim
  (`Arca.JobClaims`, key `"instance"`) and, holding it, runs every
  kind in `Arca.Retention.kinds/0` inside every active athanor, each
  under its own settings, plus the declared sweeps below — among them the
  host's own decisions, the ones made before any tenant was resolved,
  purged past the `decision_retention_days` platform setting, and its
  record of who used what, past `memory_retention_days`. Every step
  runs behind one crash barrier: a fault in one is logged and the cycle
  moves on.

  ## When a cycle runs

  Each opening of a CYFR runs one as it opens (`:opened` on the host
  topic `Cyfr.Bus.instances/0`), and every 6 hours after, while it stays
  open, a tick runs one for each open CYFR; this process's own start
  runs one for each CYFR already open. Each cycle runs in a task of its
  own, linked to this process, so one CYFR's cycle never waits on
  another's and a cycle still running when this process stops stops
  with it; a crash of one is logged and ends that cycle alone. One CYFR
  runs one cycle an opening at a time.

  ## The cycle's ticket

  A cycle is work of its CYFR's opening, so it holds a ticket of that
  opening's gate (`Cyfr.Instances.Gate`) from before its first read to
  its end, taken in its own process: a close counts it, and waits for it
  or answers busy. A gate that refuses, `:closing` or `:closed`, starts
  no cycle, and nothing is read or written. The ticket is returned at
  the cycle's end, however it ends, and by its process's death.

  ## The athanors it walks

  Which athanors are active is the identity domain's
  (`Sanctum.Tenancy.Athanors.list_active/0`), and the walk asks again
  (`active?/1`) just before each one: an athanor archived after the list
  was read is passed over, since its records freeze with it. Each athanor
  is cleaned by `Arca.Retention.cleanup_athanor/2` under an actor of its
  own — the server's, narrowed to that one athanor, reading and writing
  storage and nothing else. A kind that fails is logged against its
  athanor; settings that cannot be read refuse the whole athanor, which
  is logged once. Either way the walk goes on to the next.

  ## Only a current claimant acts

  A CYFR's cycle does nothing unless its opening acts
  (`Arca.ControlPlane.owner/1` — a table read, no query: it holds the
  lease and has passed its checks) *and* wins the claim row, taken for
  that activation; a task is not even started for an opening that does
  not act. The cycle acts for
  that activation alone, and stops at the next step once it no longer
  acts (`Arca.ControlPlane.owner?/2`), a cycle that spans a reopening
  included. An opening that finds another live owner holding it answers
  `{:busy, owner}` and does nothing; it does not take a live claim. The claim is leased for five minutes and
  renewed about once a minute, so an opening that loses its file
  mid-cycle is succeeded within a lease and one tick, from the cursor
  below; one that closes, or stops with its server, deletes its claims
  (`Arca.JobClaims.close/1`), the cursor with them, and the next opening
  begins a fresh cycle.

  Losing the claim stops the cycle where it stands rather than letting it
  finish under a claim somebody else holds. The two ways to lose mean
  different things and are answered differently: `:taken` is a peer
  holding the row — nothing more is written; `:lapsed` is this member's
  own lease having run out with nobody yet taking it — the cursor is
  still recorded, because evidence a successor inherits is worth keeping
  whether or not the lease that produced it stood, and then the cycle
  stops.

  ## The cursor, and what survives a takeover

  A cycle is an ordered roster of steps, and the `retention` step is a
  walk over the active athanors in id order. `detail` on the claim row
  carries where the walk had reached:

      {"cycle": "2026-09-22T09:00:00.000000Z", "step": "retention",
       "athanor": "ath_01K…"}

    * `cycle` — the store's clock when this cycle began.
    * `step` — the next step to run, or `null` once the cycle finished.
    * `athanor` — inside the `retention` step, the last athanor whose
      cleanup completed; `null` before the first.

  The cursor advances only when a unit of work has *completed*, so an
  interrupted step is redone and never skipped, and a completed one is
  not repeated. A successor that takes the row over reads `detail` —
  `Arca.JobClaims` leaves it exactly as it found it on a takeover — and
  resumes from it while the recorded cycle is younger than the tick
  interval. An older cycle is due again, so the successor starts a fresh
  one rather than finishing a stale walk.

  The cursor rides the same conditional statement as the renew
  (`Arca.JobClaims.renew/3` with `:detail`), never a second write, so a
  takeover racing it either loses or finds it whole.
  """

  use GenServer
  use Prima.InstanceParticipant

  require Logger
  require Prima.TestSeam

  alias Arca.JobClaims
  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.Instances.Gate

  @interval_ms :timer.hours(6)

  @kind "retention"
  # The heads sweep's batch, and how many batches one cycle takes: the
  # heads answers to sign-in requests read for accounts admitted nowhere
  # here are bounded by the requests minted, each bounded per address.
  # 150 batches of 500 clear 75,000 heads within a cycle.
  @head_batch 500
  @head_batches 150
  @lease_ms :timer.minutes(5)
  @renew_ms :timer.minutes(1)

  # The declared roster of a cycle, in order: the id written to `detail`
  # and the label the log prints. `retention` is the per-athanor walk; the
  # rest are recurring reclaims that are not per-kind retention policy.
  @steps [
    {"flush", "record sink flush"},
    {"retention", "retention cleanup"},
    {"decisions_global", "host decision purge"},
    {"memory", "memory record purge"},
    {"sessions", "expired session sweep"},
    {"heads", "unheld account head sweep"},
    {"webhooks", "webhook delivery sweep"},
    {"rates", "rate window sweep"},
    {"share_usage", "share usage sweep"},
    {"tmp", "stale tmp sweep"},
    {"blobs", "thread blob orphan sweep"}
  ]

  @typedoc """
  What one member did under one claim: the cycle it belongs to, whether
  it resumed a predecessor's, the steps it carried to completion, the
  athanors it swept and what it deleted in them, per kind (what it
  archived, for `archive_days`).
  """
  @type summary :: %{
          cycle: DateTime.t(),
          resumed: boolean(),
          steps: [String.t()],
          athanors: [String.t()],
          deleted: %{String.t() => non_neg_integer()}
        }

  @typedoc "Why a cycle stopped part-way."
  @type stopped :: :taken | :lapsed | :not_held | :unavailable | :closed

  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :retention_scheduler_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      :ignore
    end
  end

  @doc """
  At an operator's close of the opening `instance`
  (`Prima.InstanceParticipant`): end that opening's running cycle, and no
  other opening's, so its ticket returns. The cycle is retention's own
  and resumes whole at the next opening, which runs one; its claim is
  ended with the opening's (`Arca.JobClaims`' `close/1`), so that cycle
  does not wait out the lease of this one.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance) do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      scheduler -> GenServer.call(scheduler, {:quiesce, instance}, 15_000)
    end
  catch
    :exit, _gone -> :ok
  end

  @impl true
  def init(_opts) do
    # A cycle's crash ends that cycle alone, never this process: a restart
    # here would run every open CYFR's cycle again.
    Process.flag(:trap_exit, true)
    # Subscribed before the open CYFRs are read, so an opening announced
    # in between is heard.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    Logger.info("[RetentionScheduler] Starting with interval #{div(@interval_ms, 60_000)}m")
    {:ok, %{interval: @interval_ms, running: %{}}, {:continue, :first_run}}
  end

  @impl true
  def handle_continue(:first_run, state) do
    state = tick(state)
    schedule(state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_call({:quiesce, %Prima.Instance{id: id, activation: activation}}, _from, state) do
    case Map.get(state.running, id) do
      {^activation, task} ->
        ref = Process.monitor(task)
        Process.exit(task, :kill)
        receive do: ({:DOWN, ^ref, :process, ^task, _reason} -> :ok)
        {:reply, :ok, %{state | running: Map.delete(state.running, id)}}

      _none_or_another ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info(:run_cleanup, state) do
    state = tick(state)
    schedule(state.interval)
    {:noreply, state}
  end

  def handle_info(%InstanceEvent{kind: :opened, instance: %Prima.Instance{} = instance}, state),
    do: {:noreply, start_cycle(state, instance)}

  def handle_info(%InstanceEvent{}, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, state) do
    case Enum.find(state.running, fn {_id, {_activation, task}} -> task == pid end) do
      {id, _running} ->
        unless reason == :normal,
          do:
            Logger.error(
              "[RetentionScheduler] A cycle ended: #{Prima.LoggerContext.shape(reason)}"
            )

        {:noreply, %{state | running: Map.delete(state.running, id)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @doc """
  Run one retention cycle of `instance` under its `retention` claim, in
  the calling process, holding a ticket of its opening's gate throughout
  (`{:error, :closing | :closed}` when the gate refuses one: nothing is
  read or written).

  `opts`: `:key` (the claim key, `"instance"` by default), `:owner` (the
  owner the claim is taken for, the acting activation by default; with no
  opening acting nothing is claimed and the answer is
  `{:error, :not_owner}`),
  `:renew_ms` and
  `:interval` (how old a recorded cycle may be and still be resumed).

  The four answers are different facts, and a caller must tell them
  apart: the cycle ran to its end, a live peer holds the claim and this
  member did nothing, the cycle stopped part-way and why, or the claim
  could not be asked for at all.
  """
  @spec cycle(Prima.Instance.t(), keyword()) ::
          {:ok, summary()}
          | {:busy, String.t()}
          | {:stopped, stopped(), summary()}
          | {:error, :database_error | :not_owner | :instance_closed | :closing | :closed}
  def cycle(%Prima.Instance{} = instance, opts \\ []) when is_list(opts) do
    with {:ok, cycled} <- Gate.held(instance, fn -> claimed(instance, opts) end), do: cycled
  end

  defp claimed(instance, opts) do
    key = Keyword.get(opts, :key, JobClaims.instance_key())

    with {:ok, activation} <- acting(instance),
         {:ok, claim} <-
           JobClaims.claim(instance, @kind, key, Keyword.get(opts, :owner, activation), @lease_ms) do
      open(instance, claim, activation, opts, @lease_ms)
    else
      {:busy, %{owner: peer}} -> {:busy, peer}
      {:error, _reason} = unavailable -> unavailable
    end
  end

  defp acting(instance) do
    case Arca.ControlPlane.owner(instance) do
      {:ok, activation} -> {:ok, activation}
      :none -> {:error, :not_owner}
    end
  end

  # ---------------------------------------------------------------------------
  # The cycle
  # ---------------------------------------------------------------------------

  # Every open CYFR's cycle, each in its own task.
  defp tick(state), do: Enum.reduce(Cyfr.Instances.open_instances(), state, &start_cycle(&2, &1))

  # One task for `instance`'s cycle, unless its opening does not act (a
  # table read: nothing is asked of its file) or a cycle of that opening
  # still runs. A cycle of an earlier opening of the same CYFR stops at
  # its next step on its own.
  defp start_cycle(state, %Prima.Instance{id: id, activation: activation} = instance) do
    cond do
      match?({^activation, _task}, Map.get(state.running, id)) ->
        state

      match?({:ok, ^activation}, Arca.ControlPlane.owner(instance)) ->
        interval = state.interval
        {:ok, task} = Task.start_link(fn -> report(cycle(instance, interval: interval)) end)
        %{state | running: Map.put(state.running, id, {activation, task})}

      true ->
        state
    end
  end

  defp open(instance, claim, activation, opts, lease_ms) do
    case store_now() do
      {:ok, now} ->
        cursor = resume(claim, now, Keyword.get(opts, :interval, @interval_ms))

        walk(%{
          instance: instance,
          claim: claim,
          # The opening this cycle acts for, and only while it acts.
          activation: activation,
          lease_ms: lease_ms,
          renew_ms: Keyword.get(opts, :renew_ms, @renew_ms),
          due: System.monotonic_time(:millisecond) + Keyword.get(opts, :renew_ms, @renew_ms),
          cursor: cursor,
          summary: %{
            cycle: cursor.cycle,
            resumed: cursor.resumed,
            steps: [],
            athanors: [],
            deleted: %{}
          }
        })

      :unavailable ->
        # The store's clock decides which cycle the recorded cursor belongs
        # to. A cycle started without reading it would resume a walk it
        # cannot date, or restart one it should have finished.
        {:stopped, :unavailable,
         %{
           cycle: DateTime.utc_now(),
           resumed: false,
           steps: [],
           athanors: [],
           deleted: %{}
         }}
    end
  end

  # The cursor this member carries on from: the one `detail` records while
  # its cycle is younger than a tick interval, or a fresh cycle. A
  # takeover leaves `detail` as it found it, so what is read here is what
  # the predecessor had completed.
  defp resume(%{detail: detail}, now, interval) do
    with %{"cycle" => cycle, "step" => step} = recorded when is_binary(step) <- decode(detail),
         {:ok, began, _offset} <- DateTime.from_iso8601(cycle),
         true <- step in step_ids(),
         true <- DateTime.diff(now, began, :millisecond) < interval do
      %{cycle: began, step: step, athanor: athanor_of(recorded), resumed: true}
    else
      _fresh -> %{cycle: now, step: first_step(), athanor: nil, resumed: false}
    end
  end

  defp walk(%{cursor: %{step: nil}} = state) do
    case mark(state, :force) do
      {:ok, held} ->
        _ = JobClaims.release(state.instance, held)
        {:ok, state.summary}

      {:stopped, why} ->
        {:stopped, why, state.summary}
    end
  end

  defp walk(state) do
    cond do
      not Arca.ControlPlane.owner?(state.instance, state.activation) ->
        # This opening's slot lapsed under it, or it ended. The rows are
        # the holder's to settle, so it gives the claim up rather than
        # going on: a successor takes it at once and resumes from the
        # cursor.
        _ = JobClaims.release(state.instance, state.claim)
        {:stopped, :not_held, state.summary}

      state.cursor.step == "retention" ->
        retention(state)

      true ->
        step(state)
    end
  end

  # One of the single-call steps. The cursor advances only once the step
  # has completed, so an interrupted one is redone rather than skipped. A
  # step that finds the CYFR closed under it (its flush's sink stopped)
  # ends this CYFR's cycle there, with nothing more asked of its file.
  defp step(%{cursor: %{step: id}} = state) do
    case run_step(label(id), step_fun(state.instance, id)) do
      {:error, :instance_closed} ->
        {:stopped, :closed, state.summary}

      _done ->
        state
        |> put_cursor(%{state.cursor | step: next_step(id), athanor: nil})
        |> tally(:steps, id)
        |> advance(:force)
    end
  end

  # The per-athanor walk. Athanors are taken in id order so the cursor —
  # the last one finished — names a position in a list every member
  # computes the same way, and a roster that changed between members only
  # adds or removes tenants around it.
  defp retention(%{cursor: %{athanor: from}} = state) do
    remaining =
      Sanctum.Tenancy.Athanors.list_active(state.instance)
      |> Enum.map(& &1.id)
      |> Enum.sort()
      |> Enum.filter(&(is_nil(from) or &1 > from))

    sweep_athanors(state, remaining)
  end

  defp sweep_athanors(state, []) do
    state
    |> put_cursor(%{state.cursor | step: next_step("retention"), athanor: nil})
    |> tally(:steps, "retention")
    |> advance(:force)
  end

  defp sweep_athanors(state, [athanor_id | rest]) do
    cond do
      not Arca.ControlPlane.owner?(state.instance, state.activation) ->
        _ = JobClaims.release(state.instance, state.claim)
        {:stopped, :not_held, state.summary}

      # Archived since the list was read: its records freeze with it. The
      # cursor still passes it, so a successor does not ask again.
      not Sanctum.Tenancy.Athanors.active?(state.instance, athanor_id) ->
        state
        |> put_cursor(%{state.cursor | athanor: athanor_id})
        |> renew_then(fn held -> sweep_athanors(held, rest) end)

      true ->
        deleted =
          run_step(label("retention"), fn -> run_retention(state.instance, athanor_id) end)

        state
        |> put_cursor(%{state.cursor | athanor: athanor_id})
        |> tally(:athanors, athanor_id)
        |> count(deleted)
        |> renew_then(fn held -> sweep_athanors(held, rest) end)
    end
  end

  defp advance(state, when_to_renew) do
    case mark(state, when_to_renew) do
      {:ok, held} -> walk(%{state | claim: held, due: renew_due(state, when_to_renew)})
      {:stopped, why} -> {:stopped, why, state.summary}
    end
  end

  defp renew_then(state, continue) do
    case mark(state, :when_due) do
      {:ok, held} -> continue.(%{state | claim: held, due: renew_due(state, :when_due)})
      {:stopped, why} -> {:stopped, why, state.summary}
    end
  end

  # Push the lease out and write the cursor in the SAME conditional
  # statement, so a takeover racing it either loses or finds it whole.
  # Renewing is an act of authority and lands only while the lease still
  # stands; recording is an act of evidence, so a lapse still writes the
  # cursor the successor inherits, and only then stops.
  defp mark(state, when_to_renew) do
    if when_to_renew == :force or System.monotonic_time(:millisecond) >= state.due do
      case JobClaims.renew(state.instance, state.claim, state.lease_ms,
             detail: encode(state.cursor)
           ) do
        {:ok, held} ->
          {:ok, held}

        :lapsed ->
          _ = JobClaims.record(state.instance, state.claim, encode(state.cursor))
          {:stopped, :lapsed}

        :taken ->
          {:stopped, :taken}

        {:error, :database_error} ->
          {:stopped, :unavailable}

        # The CYFR closed after the renewal found its opening acting: its
        # file is gone, and the cycle stops with nothing written.
        {:error, :instance_closed} ->
          {:stopped, :closed}
      end
    else
      {:ok, state.claim}
    end
  end

  defp renew_due(state, :force), do: System.monotonic_time(:millisecond) + state.renew_ms

  defp renew_due(state, :when_due) do
    now = System.monotonic_time(:millisecond)
    if now >= state.due, do: now + state.renew_ms, else: state.due
  end

  defp put_cursor(state, cursor), do: %{state | cursor: cursor}

  defp tally(state, field, value),
    do: %{state | summary: Map.update!(state.summary, field, &(&1 ++ [value]))}

  # What this member deleted, per kind, across the athanors it swept. A
  # crashed step's tally is nothing rather than a zero — the barrier
  # answers `nil` and the totals say what was actually reclaimed.
  defp count(state, %{} = deleted) do
    summed = Map.merge(state.summary.deleted, deleted, fn _kind, a, b -> a + b end)
    %{state | summary: %{state.summary | deleted: summed}}
  end

  defp count(state, _crashed), do: state

  # ---------------------------------------------------------------------------
  # The steps
  # ---------------------------------------------------------------------------

  defp step_fun(instance, "flush") do
    # Settle the write-behind first so a sweep sees every completion that
    # was queued before it — a row about to be pruned should not have a
    # pending update racing the delete.
    fn -> Arca.RecordSink.flush(instance) end
  end

  defp step_fun(instance, "decisions_global"), do: fn -> purge_host_decisions(instance) end
  defp step_fun(instance, "memory"), do: fn -> purge_memory_record(instance) end
  defp step_fun(instance, "sessions"), do: fn -> sweep_expired_sessions(instance) end
  defp step_fun(instance, "heads"), do: fn -> sweep_heads(instance, @head_batches, 0) end
  defp step_fun(instance, "webhooks"), do: fn -> sweep_webhook_deliveries(instance) end
  defp step_fun(instance, "rates"), do: fn -> sweep_rate_windows(instance) end
  defp step_fun(instance, "share_usage"), do: fn -> sweep_share_usage(instance) end
  defp step_fun(instance, "tmp"), do: fn -> sweep_stale_tmp_files(instance) end
  defp step_fun(instance, "blobs"), do: fn -> sweep_thread_blob_orphans(instance) end

  # The rate-window rows whose window and prior window are both past —
  # the buckets nobody claims any more. It is not housekeeping: a bucket
  # is whatever a caller names, and `Opus.Admission` names one
  # per client address, so the rows an athanor can open are as wide as
  # the addresses that reach it. A claim that opens a new bucket already
  # reclaims its own athanor's dead rows, which bounds a tenant that is
  # still claiming; this is the same delete across every athanor and
  # width, and it is what covers one that has gone quiet and left rows
  # behind. CYFR-wide work, so it runs under the CYFR's claim like every
  # other step.
  defp sweep_rate_windows(instance) do
    case Arca.RateWindows.purge_expired(instance) do
      0 -> :ok
      count -> Logger.info("[RetentionScheduler] Removed #{count} expired rate window(s)")
    end
  end

  # The day counts of every share past the days their sweep keeps
  # (`Sanctum.Shares.sweep_usage/0`): each is a row of its owner's athanor,
  # and every use through a share writes one per person and day, so the
  # rows grow with the people a share reaches rather than with the
  # athanor's own work. One age delete across every athanor, naming no
  # share and no person, under the cycle's claim.
  defp sweep_share_usage(instance) do
    case Sanctum.Shares.sweep_usage(instance) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Logger.info("[RetentionScheduler] Removed #{count} share usage row(s)")

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Share usage sweep failed: #{inspect(reason)}")
    end
  end

  # The admission decisions made before any tenant was resolved carry no
  # athanor, so no athanor's retention reaches them: the host purges them
  # through Sanctum's decision record under the claim it holds, as the
  # platform's own actor, once they are older than the
  # `decision_retention_days` platform setting, which serves a stale value.
  # Never an athanor's row.
  defp purge_host_decisions(instance) do
    {:ok, days} = Arca.PlatformSettings.effective(instance, "decision_retention_days")
    cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

    case Sanctum.Decisions.purge_global(Prima.Actor.system(instance), cutoff) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Logger.info("[RetentionScheduler] Purged #{count} host decision row(s)")

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Host decision purge failed: #{inspect(reason)}")
    end
  end

  # The record of who used what keeps the last
  # `memory_retention_days` UTC days, today among them, in every athanor,
  # and the endpoints heard from in them (`Arca.MemoryRecord.purge/2`).
  defp purge_memory_record(instance) do
    {:ok, days} = Arca.PlatformSettings.effective(instance, "memory_retention_days")
    before = Date.add(Date.utc_today(), -(days - 1))

    case Arca.MemoryRecord.purge(Prima.Actor.system(instance), before) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Logger.info("[RetentionScheduler] Purged #{count} memory record row(s)")

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Memory record purge failed: #{inspect(reason)}")
    end
  end

  # Sweep expired sessions; authentication reads independently enforce expiry.
  defp sweep_expired_sessions(instance) do
    case Sanctum.Session.cleanup(instance) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Logger.info("[RetentionScheduler] Removed #{count} expired session(s)")

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Expired-session sweep failed: #{inspect(reason)}")
    end
  end

  # The heads an answer to a sign-in request cached for an account admitted
  # nowhere here (`Sanctum.IdentityFreshness.sweep/1`), batch after batch
  # until one removes fewer than a batch's worth, at most `@head_batches`
  # a cycle, so a backlog is taken over several cycles rather than holding
  # the claim.
  defp sweep_heads(_instance, 0, removed), do: swept_heads(removed)

  defp sweep_heads(instance, left, removed) do
    case Sanctum.IdentityFreshness.sweep(instance, @head_batch) do
      {:ok, count} when count >= @head_batch ->
        sweep_heads(instance, left - 1, removed + count)

      {:ok, count} ->
        swept_heads(removed + count)

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Account head sweep failed: #{inspect(reason)}")
        swept_heads(removed)
    end
  end

  defp swept_heads(0), do: :ok

  defp swept_heads(removed) do
    Logger.info(
      "[RetentionScheduler] Removed #{removed} cached account head(s) no one here holds"
    )
  end

  # One crash barrier for every step: retention must never take the
  # server down, and one step's fault must not starve the rest.
  #
  # Deliberately broader than `Arca.Repo.Errors.db_errors()`: the DB layer
  # under every step already answers outages as tuples, so what raises here
  # is a storage-adapter or shape fault — and letting one escape would
  # crash this GenServer, whose restart re-runs the whole cycle from
  # `handle_continue(:first_run, ...)`, turning one deterministic fault
  # into a restart loop that can exhaust the supervisor: exactly the
  # "retention takes the server down" this barrier exists to prevent. The
  # full stacktrace is logged so a swallowed bug is still loud.
  defp run_step(label, fun) do
    fun.()
  rescue
    e ->
      Logger.error(
        "[RetentionScheduler] #{label} crashed: " <>
          Prima.LogFilter.format_exception(:error, e, __STACKTRACE__)
      )

      nil
  end

  # One athanor's whole policy. Answers what it deleted, per kind, which
  # the cycle sums and reports once rather than a line per tenant.
  #
  # The athanor rides as metadata, not as text in the sentence: it is on
  # the configured log roster, so an aggregator can filter a whole tenant's
  # retention failures out of a shared server without parsing messages.
  defp run_retention(instance, athanor_id) do
    case Arca.Retention.cleanup_athanor(athanor_actor(instance, athanor_id)) do
      {:ok, %{deleted: deleted, errors: errors}} ->
        for {kind, reason} <- errors do
          Logger.warning("[RetentionScheduler] #{kind} cleanup failed: #{inspect(reason)}",
            athanor_id: athanor_id
          )
        end

        deleted

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Retention skipped: #{inspect(reason)}",
          athanor_id: athanor_id
        )

        %{}
    end
  end

  # Thread blob dirs no row backs (a blob delete that failed after
  # its rows were reclaimed) — swept so the bytes stop counting against
  # the athanor's storage cap forever. Every active athanor, each inside
  # its own actor.
  defp sweep_thread_blob_orphans(instance) do
    athanors = Sanctum.Tenancy.Athanors.list_active(instance)

    reclaimed =
      Enum.reduce(athanors, 0, fn athanor, reclaimed ->
        case Arca.ThreadStorage.sweep_orphaned_blobs(athanor_actor(instance, athanor.id)) do
          {:ok, count} when is_integer(count) ->
            reclaimed + count

          {:error, reason} ->
            Logger.warning("[RetentionScheduler] Blob orphan sweep failed: #{inspect(reason)}",
              athanor_id: athanor.id
            )

            reclaimed
        end
      end)

    if reclaimed > 0 do
      Logger.info(
        "[RetentionScheduler] Reclaimed #{reclaimed} orphaned thread blob dirs " <>
          "across #{length(athanors)} tenants"
      )
    end

    :ok
  end

  # The actor each athanor's retention runs under: the server's own, inside
  # that one athanor; the user_id is audit attribution only. Least
  # privilege: a deleter reads settings and drops rows and blobs, it
  # executes nothing.
  defp athanor_actor(instance, athanor_id) do
    Sanctum.Context.actor(
      Sanctum.Context.internal(
        instance,
        via: :system,
        user_id: "_retention",
        athanor_id: athanor_id,
        scope: :athanor,
        permissions: [:storage_read, :storage_write]
      )
    )
  end

  # Orphaned atomic-write temp files are an adapter artifact; the facade
  # asks whichever adapter is configured, and one with nothing to reclaim
  # answers zero.
  defp sweep_stale_tmp_files(instance) do
    case Arca.sweep_stale_tmp(instance) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Logger.info("[RetentionScheduler] Removed #{count} stale temp files")

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Temp sweep failed: #{inspect(reason)}")
    end
  end

  # Webhook idempotency table sweep, past the
  # `webhook_idempotency_ttl_seconds` platform setting (24h by default) —
  # webhook senders that retry beyond this window cannot rely on
  # idempotency, but in practice senders give up well before that. The
  # window refuses a stale value: a store that cannot answer it sweeps
  # nothing this cycle, since a window read wrong would delete the claims
  # that stop a replay.
  defp sweep_webhook_deliveries(instance) do
    case Arca.PlatformSettings.effective(instance, "webhook_idempotency_ttl_seconds") do
      {:ok, ttl} when is_integer(ttl) and ttl > 0 ->
        sweep_webhook_deliveries(instance, DateTime.utc_now() |> DateTime.add(-ttl, :second))

      {:ok, other} ->
        Logger.error(
          "[RetentionScheduler] the stored webhook_idempotency_ttl_seconds " <>
            "#{inspect(other)} is not a positive whole number; skipping the sweep"
        )

      {:error, :unavailable} ->
        Logger.warning(
          "[RetentionScheduler] webhook_idempotency_ttl_seconds could not be read; " <>
            "skipping the webhook delivery sweep"
        )

      {:error, reason} when reason in [:uninstalled, :unknown_key] ->
        raise "[RetentionScheduler] webhook_idempotency_ttl_seconds cannot be read: " <>
                "the setting is #{reason}"
    end
  end

  defp sweep_webhook_deliveries(instance, cutoff) do
    case Arca.WebhookDeliveryStorage.sweep(instance, cutoff) do
      {:ok, count} when count > 0 ->
        Logger.info("[RetentionScheduler] Cleaned #{count} webhook delivery records")

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("[RetentionScheduler] Webhook delivery sweep failed: #{inspect(reason)}")
    end
  end

  # ---------------------------------------------------------------------------
  # The roster, the cursor's bytes and the clock
  # ---------------------------------------------------------------------------

  defp step_ids, do: Enum.map(@steps, &elem(&1, 0))

  defp first_step, do: @steps |> hd() |> elem(0)

  defp next_step(id) do
    case Enum.drop_while(step_ids(), &(&1 != id)) do
      [^id, next | _rest] -> next
      _last -> nil
    end
  end

  defp label(id), do: Enum.find_value(@steps, id, fn {step, label} -> step == id && label end)

  defp encode(%{cycle: cycle, step: step, athanor: athanor}) do
    Jason.encode!(%{
      "cycle" => DateTime.to_iso8601(cycle),
      "step" => step,
      "athanor" => athanor
    })
  end

  defp decode(nil), do: nil

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _unreadable -> nil
    end
  end

  defp athanor_of(%{"athanor" => id}) when is_binary(id) and id != "", do: id
  defp athanor_of(_recorded), do: nil

  # The store's clock, which dates the cycle every member reads. A store
  # that cannot answer it stops the tick rather than dating a walk on a
  # clock it could not read.
  defp store_now do
    {:ok, Arca.ServerMetaStorage.now!()}
  rescue
    _exception -> :unavailable
  catch
    :exit, _reason -> :unavailable
  end

  defp schedule(interval), do: Process.send_after(self(), :run_cleanup, interval)

  defp report({:ok, summary}) do
    reclaimed(summary)

    if summary.resumed do
      Logger.info(
        "[RetentionScheduler] Resumed a cycle a peer left: #{length(summary.steps)} step(s), " <>
          "#{length(summary.athanors)} athanor(s)"
      )
    end

    :ok
  end

  defp report({:busy, owner}) do
    Logger.debug("[RetentionScheduler] The cycle is #{owner}'s this tick")
    :ok
  end

  defp report({:stopped, why, summary}) do
    reclaimed(summary)

    Logger.warning(
      "[RetentionScheduler] The cycle stopped (#{why}) after #{length(summary.steps)} step(s) " <>
        "and #{length(summary.athanors)} athanor(s); the cursor is on the claim"
    )

    :ok
  end

  defp report({:error, :database_error}) do
    Logger.warning("[RetentionScheduler] The retention claim could not be read this tick")
    :ok
  end

  # No opening holds the lease, its gate refused the cycle's ticket, or
  # the CYFR closed before its claim was read: nothing to clean this time.
  defp report({:error, reason}) when reason in [:not_owner, :instance_closed, :closing, :closed],
    do: :ok

  defp reclaimed(%{deleted: deleted, athanors: athanors}) do
    cleaned = for {kind, count} <- Enum.sort(deleted), count > 0, do: "#{count} #{kind}"

    if cleaned != [] do
      Logger.info(
        "[RetentionScheduler] Cleaned #{Enum.join(cleaned, ", ")} across " <>
          "#{length(athanors)} tenants"
      )
    end

    :ok
  end
end
