# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.Scheduler do
  @moduledoc """
  The scheduler of recurring runs of a reagent's function: a timer per active
  schedule (`Process.send_after/3`), each firing claiming one occurrence
  and running it as a root (`Opus.run_root/4`).

  One scheduler serves every open CYFR of the BEAM
  (`Cyfr.Instances.open_instances/0`): each of its passes walks them, and
  every timer, run and captured generation carries the CYFR it is for. A
  timer that fires for an opening no longer live is dropped.

  A fire, and a recovery's re-run, holds a ticket of its CYFR's gate
  (`Cyfr.Instances.Gate`) from before it reads the schedule until its run
  holds one of its own, which the run keeps until it returns
  (`Cyfr.Instances.Gate.held/2`, `held_run/4`). A fire the gate refuses
  reads, claims and writes nothing. At a close
  (`Prima.InstanceParticipant`) the scheduler names its runs in flight
  (`outstanding/1`), stores each recurring row's due occurrence as its
  cursor where it held none (`flush/1`), answers the earliest cursor as
  the CYFR's wake time (`wake_at/1`), and drops the ended opening's timers
  and sightings (`close/1`).

  Each occurrence fires at most once across its CYFR:
  `Arca.ScheduleOccurrences.claim/4` advances the schedule's cursor and
  inserts the occurrence row in one transaction, on the file's clock, and
  the loser is told `:held`. The occurrence is claimed for the opening
  that holds the lease (its activation, `Arca.ControlPlane.owner/1`, read
  at each claim and end), so it is held while that opening lives and
  recoverable once it has ended.

  The occurrence row is then the run's record — `started` by the
  execution's own admission (`Arca.Execution.admit/2` moves it inside
  the transaction that admits the row), `completed` or `failed` when the
  run answers, `uncertain` when the runner died with a started
  execution. A schedule's `concurrency` decides overlap: `forbid` leaves
  a due occurrence unclaimed while another is open and checks again
  shortly; `allow` claims it regardless.

  A scheduler recovers what an opening that is no longer live left, and
  never a live opening's work in hand: `Arca.ScheduleOccurrences.recoverable/2`
  answers only the occurrences whose claimant's lease is no longer live
  (`Arca.ControlPlane.live_member?/1`) or that were claimed more than two ticks ago, and the
  re-run is admitted by a compare-and-set on the occurrence, so two
  recoverers produce one re-run. An occurrence claimed and never invoked
  runs once, a started one whose execution ended or was swept while the
  occurrence stayed open is `uncertain`.

  A due time the CYFR missed is handled by the schedule's declared
  `missed_runs`. A due time is missed when, at claim, it is older than the
  missed bound (`missed_bound_ms/0`): the larger of this scheduler's
  jitter (at most 30 s) and the opening's lease, with a few seconds
  for the timer's delivery, so a timer that
  fires a few seconds late, or a successor that takes over a lapsed lease,
  fires an ordinary occurrence under either policy. Under `skip`, the
  default, a missed time does not fire and the cursor moves on to the
  first time not missed. Under `catch_up` a missed time opens an episode
  that fires at most `catch_up_limit` (1 to `max_catch_up/0`) of the
  missed times, one per claim, oldest first, and then resumes after them;
  the episode is kept on the schedule's row, so a restart or a takeover
  resumes it (`Arca.ScheduleOccurrences.claim/4`). Each fired time is its
  own occurrence, at most once per `(schedule_id, scheduled_for)`.
  Missed has this one meaning whatever kept the time from its claim:
  downtime, a `forbid` schedule held back past the bound by a run that
  overran, or retries after store errors, since why a time waited is not
  kept and a restart during the wait would read as downtime anyway.

  Every write this scheduler makes is gated twice: on its CYFR's opening
  acting (`Arca.ControlPlane.owner/1`: it holds the lease and has passed
  its checks) and on the generation of that CYFR it captured when the
  work began. An opening taken over raises its successor's
  generation, so a task that outlived the take-over stops where it stands
  instead of writing after the successor has begun.

  Those gates read the cached standing, and are the fast path only. The
  writes that take or end an occurrence check for themselves, in their
  own transactions: the claim, the run's admission and the occurrence's
  end verify the opening's lease on the database (`:not_owner` otherwise),
  and an occurrence is ended only by a compare-and-set on its claimant
  and the execution this opening minted for the run before it spawned it
  (`:stale` otherwise).

    * A claim refused `:not_owner` wrote nothing and opened no decision:
      the schedule is deferred and looked at again later, and recovery
      is armed.
    * An admission refused `:not_owner`, or `:control_plane_lost` by the
      fast path before it, leaves the claimed occurrence to recovery:
      only the decision this scheduler opened is closed, with the refusal,
      and nothing else is written and no error recorded.
    * An end answered `:stale` found the occurrence another opening's: the
      decision this scheduler opened is still closed with the run's answer,
      and nothing else is written, recorded, published or announced.
    * An end refused `:not_owner` found this opening's lease taken over,
      in the end's own transaction: it moved nothing and recorded no
      outcome, the decision this scheduler opened is still closed with the
      run's answer, nothing else is written, recorded, published or
      announced, and the occurrence is left to recovery.

  An occurrence left to recovery is reached by a recovery pass, even when
  the opening that left it is still live. Every task that leaves one (an
  admission refused for the lease, a feed's seq claim or result refused
  `:not_owner`, an end of the occurrence refused `:not_owner`, a task
  that finds its cached standing gone before it starts the run, writes
  its answer or ends a refused seq, or one whose own end of the
  occurrence did not happen) ends with
  `{:shutdown, :left_to_recovery}`, whatever the standing reads by the
  time the scheduler sees the exit. The task is monitored before it runs
  (`Task.Supervisor.async_nolink/3`), so that reason reaches the
  scheduler; an exit whose reason never did (`:noproc`) is taken for it.
  The scheduler then asks for a pass
  due two ticks and a second after the exit: by then the claim is older
  than the two ticks (`abandoned_before/0`) that make it any opening's to
  recover. A task that ends after its opening lost its generation asks
  for the same, and so does a dead runner whose occurrence its
  settlement did not end. The scheduler asks for the same pass wherever
  it leaves open, itself, an occurrence it has just claimed or re-taken:
  a run not started because the standing ran out or the task could not
  be spawned, a re-taken occurrence it did not end, a claim or a take
  answered by a store error that may have committed, and a fire or a
  recovery pass cut short by a store error. A scheduler process that
  dies is started again in the same boot, with the runs it left still in
  flight under the task supervisor: the new process watches each of them
  and asks for the pass when one ends, and at its start asks for one
  pass two ticks and a second away, which reaches a claim committed just
  before the death whose run never started. Those requests are the fast
  path: while a CYFR's opening holds the lease, a standing pass runs every
  two ticks and a second whatever was asked, so an occurrence left by a
  path no request names is reached all the same, and a CYFR whose opening
  does not hold the lease runs none. A pass reads the open occurrences through their `(state,
  claimed_at)` index, never their history, and skips only an occurrence
  a run of this process holds in flight; runs are kept by their monitor,
  so a second run of an `allow` schedule never displaces the first. A
  live opening's started occurrence whose execution ended, or whose
  execution row is gone, is ended only once the pass's own process has
  seen it so for two ticks on its monotonic clock: a run's own task has at
  least those two ticks after its execution closes to end its occurrence,
  on this scheduler's pass or another opening's, and no wall clock enters
  the decision; a task slower than that loses its end to recovery as
  `uncertain`. One whose claimant is no live opening is ended as soon as
  its execution has. That includes a task whose lease lapsed with no
  successor before it ended its occurrence: a recovery pass may end it first,
  and the task's own end then answers `:stale`, the stale owner's window,
  accepted. A `forbid` schedule's fire
  that answers `:overlapping` asks for a pass a tick away, so an
  occurrence that holds it back is reached once it is old enough. One
  timer serves every request: the earliest due is armed, the latest is
  kept (`recovery_due`), and the pass that fires re-arms for it while it
  is still ahead. A pass that comes early finds nothing yet, and re-runs
  an occurrence only through `recover/4`'s compare-and-set and the
  fences of the claim and the admission.

  Each fire is one admission decision (`Sanctum.Decisions.open/3`, tool
  `schedule`, action `fire`), recorded before the run under a call id the
  run's context carries, so the root execution's row names it, and
  completed with the run's answer (`Sanctum.Decisions.close/3`). A fire
  whose opening lost its generation between the run and its answer records
  no completion — a stale owner emits no result — and neither does one
  whose runner task died: its decision reads as unknown.

  A completed occurrence's outcome is recorded in the outbox in the
  transaction that closes it (`complete/5`, `Prima.OutboxRecord`), the
  durable fact `Aqua.ScheduleNotes` keeps a note from. It is then
  announced on `Cyfr.Bus.schedule_completions/0`
  (`Cyfr.Bus.ScheduleCompleted`) once: only when closing it moved the
  occurrence row, the schedule's run was recorded, and the generation still
  holds when checked again just before the publish. The announcement only
  wakes the consumer; a lost one loses nothing. The row's stored metadata
  says whether the outcome is kept (`keep_outcome/1`).

  ## A line for Aqua

  A schedule whose reference is Aqua's (`Arca.CronSchedule.aqua_line/0`)
  holds a line for Aqua, and this module never calls Aqua: the claimed
  occurrence row, written in the claim's own transaction, is the record
  of the fire. Its fire passes the gates a reagent's does (the lease and
  generation, the athanor and person still standing, a pinned reference
  and input that read), then spawns no run and opens no decision: it says
  the fire (`[:cyfr, :schedules, :fired]`) and wakes Aqua's turn consumer
  (`Cyfr.Bus.schedule_turns/0`). That consumer starts a turn of Aqua as
  the schedule's person in their daily thread current when it fires
  (`Aqua.ScheduleTurns`), whose start moves the occurrence to `started`
  under the turn (`turn_id`). A recovered claim of such a row is woken
  again, never run here.

  Its end is `end_turn/4`, this module's one public end of an occurrence
  besides `complete/5`, which Aqua reaches through the execution domain's
  facade alone (`Opus.end_schedule_turn/4`): the occurrence ends through
  the same one ending, as its turn's row says, so the caller decides
  nothing recovery would not read from that row itself. A turn that never
  started ends only a claim this opening still holds. The failed or
  completed event follows, as for a reagent's run, and with it the
  schedule's attention item.

  The scheduler arms a timer for every active row of each open CYFR: at
  its opening, and again at every standing pass, which holds each timer to
  its row: it arms the active rows it holds no timer for, arms again, in
  place of the old timer, a row whose cursor is no longer the one its
  timer was armed for, and drops the timers of rows gone or paused. So a
  schedule created, resumed, edited or bound by a writer whose cast never
  arrived fires all the same, its claim deciding that it runs once. A
  writer's cast to the scheduler (`add/2`, `update/2`, `resume/2`,
  `remove/2`, `pause/2`) is the fast path.

  A row of kind `feed` (`Opus.Feeds`) fires through the same claim,
  decision, run and options as a schedule, its first occurrence
  included, and its claim is refused `:not_owner` and deferred as a
  schedule's is. Its run task first claims the feed's next seq
  (`Arca.CronSchedule.claim_feed_seq/2`) under the opening's lease it reads
  then; a refused claim opens no decision and runs nothing. On the run's
  answer the output is accepted under that seq and slot
  (`Opus.Feeds.accept/5`) before the occurrence finishes: accepted,
  stale or removed completes it, and a refused result (past its bound or
  outside its shape) fails the occurrence with the refusal's reason and
  path as its error: the run itself completed. A feed announces no completion and no schedule
  update. An accepted result is published on the athanor's feeds topic
  (`Cyfr.Bus.feeds/1`) from the envelope its committed accept answered; a
  stale, refused or failed accept publishes nothing.
  """

  use Prima.InstanceParticipant
  use GenServer
  require Logger
  require Prima.TestSeam
  require Arca.Repo.Errors

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Cyfr.Bus.{FeedPublished, ScheduleCompleted, ScheduleTurnDue}
  alias Opus.Schedules.Changes
  alias Opus.Schedules.Cron
  alias Opus.Schedules.News

  @db_errors Arca.Repo.Errors.db_errors()

  @max_timer_ms 60 * 60 * 1_000
  @max_load_retries 5
  @recheck_ms 30_000
  # The most a timer is pushed past its due time (`jitter_ms/1`).
  @max_jitter_ms 30_000
  # What a fully jittered timer may still arrive past its jitter: the
  # message's own delivery, and the BEAM's clock behind the store's by a few
  # seconds, since the timer is armed on the BEAM's clock and the claim
  # decides on the store's.
  @missed_slack_ms 5_000
  # The most missed times one catch-up episode fires; the CHECK on
  # `cron_schedules.catch_up_limit` holds the same number.
  @max_catch_up 24
  # What a schedule says of a run whose end is not known.
  @unknown_end "Last run did not report its end, so whether it had its effect is not known."

  # Why a row's run is skipped when its stored input does not read: not a
  # call document for a reagent's schedule or a feed, not JSON for a line.
  @invalid_input "The schedule's input does not read"
  # The memory limit a lapsed attempt records (`ended_by`), by its value.
  @memory_causes %{"cap" => :cap, "machine" => :machine, "either" => :either}
  @memory_ends Map.keys(@memory_causes)
  # Two ticks: the grace a live opening's lapsed run is given, and the age at
  # which a claim is any opening's to recover (`abandoned_before/0`). The
  # standing pass comes a second later than this (`arm_standing/1`).
  @standing_ms 2 * @recheck_ms
  # A fire its CYFR's closing gate refused is asked again this soon: a close
  # that turns back opens the gate within its own waits, and the due time is
  # then claimed well within the missed bound.
  @closing_retry_ms 1_000
  # The most a fire waits for its run's process to hold its own ticket: the
  # gate's answer is bounded by a call's default wait (`Cyfr.Instances.Gate.admit/1`).
  @admission_wait_ms 10_000
  # The most a close's callback waits for this process (`outstanding/1`,
  # `flush/1`, `close/1`).
  @close_call_ms 15_000

  def start_link(opts \\ []) do
    # Long-lived, querying on boot and on timers: under the test sandbox
    # it would keep a lent connection past its owner's exit, so its own
    # suite starts it explicitly and nothing else runs it there.
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :cron_scheduler_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      :ignore
    end
  end

  def add(%Prima.Instance{} = instance, schedule_id),
    do: GenServer.cast(__MODULE__, {:add, instance, schedule_id})

  def remove(%Prima.Instance{} = instance, schedule_id),
    do: GenServer.cast(__MODULE__, {:remove, instance, schedule_id})

  def pause(%Prima.Instance{} = instance, schedule_id),
    do: GenServer.cast(__MODULE__, {:pause, instance, schedule_id})

  def resume(%Prima.Instance{} = instance, schedule_id),
    do: GenServer.cast(__MODULE__, {:resume, instance, schedule_id})

  def update(%Prima.Instance{} = instance, schedule_id),
    do: GenServer.cast(__MODULE__, {:update, instance, schedule_id})

  # ---------------------------------------------------------------------------
  # A CYFR's close (`Prima.InstanceParticipant`)
  # ---------------------------------------------------------------------------

  @doc """
  The runs of `instance`'s opening still in flight, each as
  `{:schedule_run, schedule_id, occurrence_id}`; none when this process is
  not running. A scheduler that does not answer in time answers
  `[:scheduler_unanswered]`: what it holds is not known, so a close waits.
  """
  @impl Prima.InstanceParticipant
  def outstanding(%Prima.Instance{} = instance) do
    case ask({:outstanding, instance}) do
      :absent -> []
      :unanswered -> [:scheduler_unanswered]
      runs -> runs
    end
  end

  @doc """
  Store, for every active recurring schedule and feed of `instance`'s
  file that holds no cursor, its due occurrence as its cursor: the time the
  timer this opening armed for it stands for, or, with none, the
  expression's next time after now. A row that holds a cursor keeps it,
  being its due occurrence already, and a `once` row with none has fired
  and keeps none. So the CYFR's next opening fires that occurrence, where
  its own derivation would name the one after its later now; and should
  the close turn back, the timer this opening armed is held to the stored
  cursor and fires it once. Stored by this process, between its timers'
  messages, when it runs; by the caller when it does not.
  """
  @impl Prima.InstanceParticipant
  def flush(%Prima.Instance{} = instance) do
    case ask({:flush, instance}) do
      :absent -> store_cursors(instance, %{})
      :unanswered -> {:error, :scheduler_unanswered}
      stored -> stored
    end
  end

  @doc """
  The earliest cursor of `instance`'s active schedules and feeds (each
  stored by `flush/1` at a close), or nil when none has one: nothing is
  scheduled. A cursor in the past is answered as it stands, overdue: the
  opening at it claims it at once, where its `missed_runs` decides it. A
  file that cannot be read answers now: what is due there is not known,
  so the CYFR wakes at once rather than never.
  """
  @impl Prima.InstanceParticipant
  def wake_at(%Prima.Instance{} = instance) do
    case CronSchedule.earliest_cursor(instance) do
      {:ok, earliest} ->
        earliest

      {:error, reason} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] the schedules' wake time was not read (#{inspect(reason)}): waking at once"
        )

        DateTime.utc_now()
    end
  end

  @doc """
  At the end of `instance`'s opening: cancel every timer it armed and
  forget its CYFR's sightings of lapsed runs. A later opening's timers,
  and its sightings once one is open, are left, as is every other CYFR's.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{} = instance) do
    _answer = ask({:close, instance})
    :ok
  end

  # This process's answer, `:absent` when it is not running (it is not
  # started where its setting is off) and `:unanswered` when it does not
  # answer in time; the request it did not answer is still handled when it
  # gets to it.
  defp ask(request) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, request, @close_call_ms)
    else
      :absent
    end
  catch
    :exit, {:noproc, _call} -> :absent
    :exit, _late -> :unanswered
  end

  @doc "The most missed times a `catch_up` schedule's episode fires (its `catch_up_limit` ceiling)."
  @spec max_catch_up() :: pos_integer()
  def max_catch_up, do: @max_catch_up

  @doc """
  How late a due time may be claimed and still fire as an ordinary
  occurrence: the larger of the jitter a timer adds (`jitter_ms/1`, at
  most 30 s) and the opening's lease (`Cyfr.Instances.Lease.lease_ms/0`), with
  5 s more for a fully jittered timer's own delivery and a BEAM clock
  slightly behind the store's. A due time older than this at claim was
  missed, and its schedule's `missed_runs` decides it.
  """
  @spec missed_bound_ms() :: pos_integer()
  def missed_bound_ms,
    do: max(@max_jitter_ms, Cyfr.Instances.Lease.lease_ms()) + @missed_slack_ms

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    # Each opening of each CYFR is armed and recovered as it opens: this
    # process lives across them.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

    {:ok,
     %{
       timers: %{},
       tasks: %{},
       orphans: MapSet.new(),
       load_retry_count: 0,
       load_failed: [],
       recovery_ref: nil,
       recovery_due: nil,
       recovery_for: MapSet.new(),
       standing_ref: nil,
       lapsed_seen: %{}
     }, {:continue, :load_schedules}}
  end

  @impl true
  # A start after this process died within the same boot finds the runs
  # its predecessor left in flight, and may follow a claim committed just
  # before the death whose task never started: the surviving runs are
  # watched, and one two-tick pass is asked for beside the pass run now,
  # which finds this boot's young claims not yet abandoned.
  def handle_continue(:load_schedules, state) do
    {:noreply,
     state
     |> adopt_runs()
     |> left_open(:all)
     |> arm_standing()
     |> load_all_schedules()
     |> recover_all()}
  end

  # A writer's cast names the opening it wrote under. One naming an ended
  # opening changes no timer of the CYFR (`arm/5`, `cancel_timer/3`).
  @impl true
  def handle_cast({:add, instance, schedule_id}, state),
    do: {:noreply, timer_of(instance, schedule_id, state)}

  def handle_cast({:update, instance, schedule_id}, state),
    do: {:noreply, timer_of(instance, schedule_id, state)}

  def handle_cast({:resume, instance, schedule_id}, state),
    do: {:noreply, timer_of(instance, schedule_id, state)}

  def handle_cast({:remove, instance, schedule_id}, state),
    do: {:noreply, cancel_timer(instance, schedule_id, state)}

  def handle_cast({:pause, instance, schedule_id}, state),
    do: {:noreply, cancel_timer(instance, schedule_id, state)}

  # A close's questions, answered between this process's timers, so what a
  # flush stores and the timers it reads cannot cross a fire.
  @impl true
  def handle_call({:outstanding, instance}, _from, state) do
    runs =
      for {_ref, %{ctx: %{instance: of}} = task} <- state.tasks,
          Prima.Instance.same?(of, instance),
          do: {:schedule_run, task.schedule_id, task.occurrence_id}

    {:reply, runs, state}
  end

  def handle_call({:flush, instance}, _from, state) do
    cursors = derived_cursors(state, instance)

    {:reply,
     for_opening(instance, {:error, :instance_closed}, fn -> store_cursors(instance, cursors) end),
     state}
  end

  def handle_call({:close, instance}, _from, state), do: {:reply, :ok, closed(state, instance)}

  @impl true
  # An opening that does not hold the lease claims no occurrence: the
  # schedule is asked again at the recheck. The message can be an older
  # timer's, fired as the standing pass replaced it: the timer the state
  # holds is cancelled, never just dropped, so no timer runs that the
  # state does not hold. A timer of an opening no longer live is dropped,
  # and cancels only a timer its own opening armed: the CYFR's next
  # opening keeps the one it armed for the same schedule.
  #
  # The time a timer derived for a row with no cursor is read before the
  # timer is cancelled and goes with the fire: a fire its closing gate
  # refuses is armed again for that same time, so the close's `flush/1`
  # stores the occurrence that fell due as the cursor, not the next one
  # after the close.
  def handle_info({:fire, instance, schedule_id}, state) do
    armed_for =
      case state.timers[{instance.id, schedule_id}] do
        {_ref, {:derived, _at} = derived, _armed_by} -> derived
        _other -> :retry
      end

    state = cancel_timer(instance, schedule_id, state)

    {:noreply,
     for_opening(instance, state, fn ->
       cond do
         not Cyfr.Instances.live?(instance) -> state
         acting?(instance) -> fire_schedule(instance, schedule_id, armed_for, state)
         true -> recheck_later(instance, schedule_id, state)
       end
     end)}
  end

  # A pass runs over the CYFRs the requests named, and the one timer is
  # armed again for the latest due a request recorded while it is still
  # ahead, those CYFRs still named for it.
  def handle_info(:recover_occurrences, state) do
    if state.recovery_ref, do: Process.cancel_timer(state.recovery_ref)
    requested = state.recovery_for
    {:noreply, state |> rearm_recovery() |> recover_requested(requested)}
  end

  # The standing pass: every two ticks and a second, over each open CYFR
  # whose opening holds the lease, whatever any exit asked for. A CYFR whose
  # opening does not hold it runs nothing, and is looked at again at the
  # next.
  def handle_info(:standing_pass, state) do
    state = arm_standing(state)

    {:noreply,
     Enum.reduce(Cyfr.Instances.open_instances(), state, fn instance, acc ->
       for_opening(instance, acc, fn -> standing_pass(instance, acc) end)
     end)}
  end

  # A new opening: the schedules are armed from its rows, which a declared
  # restore may have changed, and what an ended opening left is
  # recovered under the new one, as at the start.
  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened, instance: instance}, state) do
    {:noreply,
     for_opening(instance, state, fn ->
       state |> arm_from_rows(instance) |> recover_if_held(instance)
     end)}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  def handle_info({:recheck, instance, schedule_id}, state) do
    state = cancel_timer(instance, schedule_id, state)

    {:noreply,
     for_opening(instance, state, fn ->
       cond do
         not Cyfr.Instances.live?(instance) -> state
         acting?(instance) -> schedule_timer(instance, schedule_id, state)
         true -> recheck_later(instance, schedule_id, state)
       end
     end)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state),
    do: {:noreply, run_ended(ref, reason, state)}

  # A run's task answers its alias when its function returns (it was
  # started by `Task.Supervisor.async_nolink/3`); it has ended normally,
  # and its monitor goes with the answer.
  def handle_info({ref, _answer}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, run_ended(ref, :normal, state)}
  end

  def handle_info(:retry_load, state) do
    if state.load_retry_count >= @max_load_retries do
      Logger.error(
        "[Opus.Schedules.Scheduler] max retries (#{@max_load_retries}) exhausted loading schedules — retrying in 5 minutes"
      )

      :telemetry.execute([:cyfr, :schedules, :scheduler, :load_failed], %{count: 1}, %{
        retries: state.load_retry_count
      })

      Process.send_after(self(), :retry_load, 300_000)
      {:noreply, state}
    else
      {:noreply,
       load_schedules_of(Enum.filter(state.load_failed, &Cyfr.Instances.live?/1), state)}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # A run's admission answered after its fire stopped waiting for it
  # (`start_occurrence/7`): the run holds its ticket all the same.
  def handle_info({:run_admitted, _tag}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.timers, fn {_id, {ref, _armed_for, _cyfr}} -> Process.cancel_timer(ref) end)
    if state.recovery_ref, do: Process.cancel_timer(state.recovery_ref)
    if state.standing_ref, do: Process.cancel_timer(state.standing_ref)

    if map_size(state.tasks) > 0 do
      ids =
        state.tasks
        |> Map.values()
        |> Enum.map(& &1.schedule_id)
        |> Enum.uniq()
        |> Enum.join(", ")

      Logger.info("[Opus.Schedules.Scheduler] shutting down with running schedules: #{ids}")
    end

    :ok
  end

  # A run's end, by its monitor or its answer. A run this process started
  # is settled as its reason says; one a predecessor of this process left
  # in flight (`adopt_runs/1`) is not known here, so whatever it left is
  # reached by the two-tick pass, and so is any other run not known here
  # that ends left to recovery. Neither names its CYFR (the ref was never a
  # task of this process), so the pass they ask for is every CYFR's.
  defp run_ended(ref, reason, state) do
    case Map.pop(state.tasks, ref) do
      {%{ctx: %{instance: instance}} = task, tasks} ->
        state = %{state | tasks: tasks}
        for_opening(instance, state, fn -> task_ended(task, reason, state) end)

      {nil, _tasks} ->
        cond do
          MapSet.member?(state.orphans, ref) ->
            left_open(%{state | orphans: MapSet.delete(state.orphans, ref)}, :all)

          left_to_recovery?(reason) ->
            left_open(state, :all)

          true ->
            state
        end
    end
  end

  # A run of this process that ended, its opening's: its occurrence ended,
  # left to recovery or deferred, and its schedule armed again.
  defp task_ended(%{schedule_id: schedule_id, ctx: %{instance: instance}} = task, reason, state) do
    if still_ours?(task.generation) do
      # A dead runner whose occurrence its settlement did not end
      # leaves it open.
      state =
        if failed_run?(reason),
          do: left_open_unless_ended(state, instance, runner_died(schedule_id, task, reason)),
          else: state

      unless task.feed?, do: Changes.changed(Sanctum.Context.actor(task.ctx), schedule_id)

      # A run left to recovery asks for the pass that reaches it.
      state = if left_to_recovery?(reason), do: left_open(state, instance), else: state

      schedule_timer(instance, schedule_id, state)
    else
      # The generation was lost under the run: whatever it left is
      # reached by the same pass.
      defer_occurrence(instance, schedule_id, left_open(state, instance))
    end
  end

  # A task exit that is not the run failing: the scheduler is going down,
  # the run left its occurrence to recovery, or its reason was lost
  # (`:noproc`).
  defp failed_run?(:normal), do: false
  defp failed_run?(:noproc), do: false
  defp failed_run?(:shutdown), do: false
  defp failed_run?({:shutdown, _}), do: false
  defp failed_run?(_reason), do: true

  # The exits that leave the run's occurrence open for recovery to reach:
  # the run's own word for it, and an exit whose reason never reached this
  # process (`:noproc`, a run already gone when its monitor was placed),
  # which may have been that word.
  defp left_to_recovery?({:shutdown, :left_to_recovery}), do: true
  defp left_to_recovery?(:noproc), do: true
  defp left_to_recovery?(_reason), do: false

  # The runs a predecessor of this process left in flight under the task
  # supervisor, which outlives it: each is watched, and its end asks for
  # the two-tick pass (`run_ended/3`). They are read from the supervisor's
  # links, every child of a supervisor being linked to it, rather than
  # asked of it: a start never waits on a task supervisor that is busy or
  # held. A run already gone is answered `:noproc` and asks the same; a
  # process linked to the supervisor that is not a run asks at most one
  # pass more. A task supervisor between its own restarts is registered
  # under no name and its runs ended with it: nothing is watched, and the
  # two-tick pass asked for at the start reaches what they left.
  defp adopt_runs(state) do
    with sup when is_pid(sup) <- Process.whereis(Opus.Schedules.TaskSupervisor),
         {:links, links} <- Process.info(sup, :links),
         {:parent, parent} <- Process.info(sup, :parent) do
      orphans =
        for pid <- links,
            is_pid(pid) and pid != parent,
            into: MapSet.new(),
            do: Process.monitor(pid)

      %{state | orphans: orphans}
    else
      _gone -> state
    end
  end

  # ---------------------------------------------------------------------------
  # Loading and recovery
  # ---------------------------------------------------------------------------

  # Every open CYFR's schedules are armed. The CYFRs whose rows could not
  # be read are kept for one retry, which reads only those still live: one
  # CYFR's trouble costs no reads in another's file.
  defp load_all_schedules(state), do: load_schedules_of(Cyfr.Instances.open_instances(), state)

  defp load_schedules_of(instances, state) do
    {state, failed, why} =
      Enum.reduce(instances, {state, [], nil}, fn instance, {acc, failed, why} ->
        case for_opening(instance, {:ok, acc}, fn -> load_schedules(instance, acc) end) do
          {:ok, acc} -> {acc, failed, why}
          {:error, reason, level} -> {acc, [instance | failed], why || {reason, level}}
        end
      end)

    case why do
      nil -> %{state | load_retry_count: 0, load_failed: []}
      {reason, level} -> load_retry(%{state | load_failed: failed}, reason, level)
    end
  end

  # A CYFR that closed after it was listed has nothing to arm here, and no
  # retry is asked for it: its next opening arms its rows (`:opened`).
  defp load_schedules(instance, state) do
    case CronSchedule.active_schedules(instance) do
      {:error, :instance_closed} ->
        {:ok, state}

      {:error, :database_error} ->
        {:error, "storage unavailable", :error}

      {:ok, schedules} ->
        Logger.info("[Opus.Schedules.Scheduler] loading #{length(schedules)} active schedule(s)")

        {:ok, Enum.reduce(schedules, state, &load_one_schedule(instance, &1, &2))}
    end
  rescue
    e in @db_errors ->
      {:error, Exception.message(e), :error}
  catch
    :exit, reason ->
      {:error, Prima.LogFilter.format_exception(:exit, reason), :warning}
  end

  # The scheduler arms every active schedule from its row, so a schedule
  # made, resumed, edited or bound with no cast reaching it is armed at the next
  # standing pass: one with no timer, and one whose cursor moved from the
  # one its timer was armed for (`schedule_timer/2` replaces the timer).
  # A retry's timer reads the row itself within a tick, and is left. The
  # timer of a row gone or paused is dropped. The writer's cast to the
  # scheduler is the fast path. A pass the store does not answer arms
  # nothing and drops nothing; the next one looks again. A CYFR closed
  # since the pass was asked for has nothing to arm.
  defp arm_from_rows(state, instance) do
    case CronSchedule.active_schedules(instance) do
      {:ok, rows} ->
        active = MapSet.new(rows, & &1.id)

        # The timers are one map for every CYFR, keyed by the CYFR and the
        # schedule: a pass drops only its own CYFR's.
        cyfr = instance.id

        state =
          for({{^cyfr, id}, _timer} <- state.timers, do: id)
          |> Enum.reject(&MapSet.member?(active, &1))
          |> Enum.reduce(state, &cancel_timer(instance, &1, &2))

        rows
        |> Enum.reject(&held_to_row?(state.timers[{cyfr, &1.id}], instance, &1))
        |> Enum.reduce(state, &load_one_schedule(instance, &1, &2))

      {:error, :instance_closed} ->
        state

      {:error, :database_error} ->
        state
    end
  rescue
    e in @db_errors ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] arming schedules from their rows failed: #{Exception.message(e)}"
      )

      state
  catch
    :exit, reason ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] arming schedules from their rows exited: #{Prima.LogFilter.inspect_reason(reason)}"
      )

      state
  end

  # Work of this process for one opening of one CYFR, its reads of that
  # opening's file among them: every entry that reads a file of one opening
  # comes through here (a fire, a timer armed, a load, a pass, a recovery,
  # a run's end, a flush), so no opening's end can end this process.
  defp for_opening(instance, closed, fun) do
    fun.()
  rescue
    e -> ended_under(instance, e, __STACKTRACE__, closed)
  catch
    :exit, reason -> ended_under(instance, {:exit, reason}, __STACKTRACE__, closed)
  end

  # A raise or exit from a read of an opening that ended under it (its
  # pool, and the tables the read needs, gone part-way) is that opening
  # closed, as `{:error, :instance_closed}` is before any checkout:
  # `closed` is answered, the state as the work found it, and its next
  # opening loads and recovers it. One while the opening is still open is
  # the scheduler's own, raised again.
  defp ended_under(instance, raised, stacktrace, closed) do
    cond do
      not Arca.Instance.open?(instance) -> closed
      match?({:exit, _reason}, raised) -> :erlang.raise(:exit, elem(raised, 1), stacktrace)
      true -> reraise(raised, stacktrace)
    end
  end

  # A writer's cast arms the schedule's timer from its row.
  defp timer_of(instance, schedule_id, state),
    do: for_opening(instance, state, fn -> schedule_timer(instance, schedule_id, state) end)

  # A timer holds its row only when this opening armed it: one an ended
  # opening of the CYFR armed fires nothing, and is armed again.
  defp held_to_row?({_ref, armed_for, armed_by}, instance, row) do
    Prima.Instance.same?(armed_by, instance) and armed_for?(armed_for, row)
  end

  defp held_to_row?(nil, _instance, _row), do: false

  defp armed_for?(:retry, _row), do: true

  # A time derived for a row with no cursor holds the row until a cursor is
  # stored, and then while it is that cursor (`flush/1`).
  defp armed_for?({:derived, _at}, %{next_run_at: nil}), do: true

  defp armed_for?({:derived, at}, %{next_run_at: %DateTime{} = cursor}),
    do: DateTime.compare(at, cursor) == :eq

  defp armed_for?(%DateTime{} = armed_for, %{next_run_at: %DateTime{} = cursor}),
    do: DateTime.compare(armed_for, cursor) == :eq

  defp armed_for?(armed_for, %{next_run_at: cursor}), do: armed_for == cursor

  defp load_retry(state, why, level) do
    retry_count = state.load_retry_count + 1
    delay_ms = min(5_000 * Integer.pow(2, retry_count - 1), 60_000)

    Logger.log(
      level,
      "[Opus.Schedules.Scheduler] failed to load schedules (#{why}), retry #{retry_count}/#{@max_load_retries} in #{delay_ms}ms"
    )

    Process.send_after(self(), :retry_load, delay_ms)
    %{state | load_retry_count: retry_count}
  end

  # Boot arms timers: the cursor each row carries is the next occurrence,
  # and a cursor already in the past is claimed at once, where its
  # schedule's missed-run policy decides it.
  defp load_one_schedule(instance, schedule, acc) do
    case Cron.parse(schedule.cron_expression) do
      {:ok, _} ->
        schedule_timer(instance, schedule.id, acc)

      {:error, reason} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] invalid cron for schedule #{schedule.id}: #{reason}"
        )

        acc
    end
  rescue
    e ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] failed to load schedule #{schedule.id}: #{Prima.LogFilter.exception_message(e)}"
      )

      timer_failed(schedule.id, Prima.LogFilter.exception_message(e))
      acc
  catch
    :exit, reason ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] failed to load schedule #{schedule.id}: exited #{Prima.LogFilter.inspect_reason(reason)}"
      )

      timer_failed(schedule.id, Sanctum.Refusals.render(reason))
      acc
  end

  defp recover_all(state),
    do: Enum.reduce(Cyfr.Instances.open_instances(), state, &recover_opening(&2, &1))

  # The requested pass reads only the files of the CYFRs that asked for it:
  # another CYFR's activity costs none of its reads.
  defp recover_requested(state, :all), do: recover_all(state)

  defp recover_requested(state, requested) do
    Cyfr.Instances.open_instances()
    |> Enum.filter(&MapSet.member?(requested, &1.id))
    |> Enum.reduce(state, &recover_opening(&2, &1))
  end

  defp recover_opening(state, instance),
    do: for_opening(instance, state, fn -> recover_if_held(state, instance) end)

  defp recover_if_held(state, instance) do
    generation = generation(instance)

    if still_ours?(generation),
      do: held_recovery(state, generation),
      else: recover_later(state, instance)
  end

  # The recovery writes the CYFR's file (an occurrence ended uncertain, its
  # schedule's summary), so it runs under a ticket of the opening: refused
  # while the CYFR closes, it is tried again later, and a close that ends
  # leaves it to the next opening's own pass.
  defp held_recovery(state, {instance, _held} = generation) do
    case Cyfr.Instances.Gate.held(instance, fn -> recover_occurrences(state, generation) end) do
      {:ok, state} -> state
      {:error, _closing_or_closed} -> recover_later(state, instance)
    end
  end

  # One CYFR's standing pass: its schedules armed from its rows, and its
  # occurrences recovered while its opening holds the lease.
  defp standing_pass(instance, state) do
    state = arm_from_rows(state, instance)
    generation = generation(instance)

    if still_ours?(generation),
      do: held_recovery(state, generation),
      else: state
  end

  # The generation `instance`'s opening holds now, captured with the
  # instance it is of: the token every later check of this work is
  # against (`still_ours?/1`).
  defp generation(instance), do: {instance, Arca.ControlPlane.generation(instance)}

  # The CYFR's opening still holds the lease, under the generation the work
  # was started with. Both halves matter: the lease answers "may I act at
  # all", the generation answers "is what I issued still the current
  # holder's". A generation that could not be read authorizes nothing.
  defp still_ours?({instance, expected}) do
    known? = expected == :none or match?({:ok, n} when is_integer(n) and n > 0, expected)
    known? and acting?(instance) and Arca.ControlPlane.generation(instance) == expected
  end

  defp acting?(instance), do: match?({:ok, _activation}, Arca.ControlPlane.owner(instance))

  defp recover_later(state, scope), do: request_recovery(state, scope, @recheck_ms)

  # A live opening's started occurrence whose execution ended is ended only
  # once this process has seen it so for two ticks on its own monotonic
  # clock: the run's own task closes its execution before it ends the
  # occurrence, and has at least those two ticks to do it whatever any
  # wall clock says. `seen_at` is read after the reads that saw the
  # occurrence, so the grace never starts before the end it waits on: a
  # grace given to another process's run starts late, where the control
  # plane reads its own clock early so that its own belief runs out first.
  # What is no longer answered lapsed is forgotten, so the seen-set is
  # bounded by the open set; a restart forgets it all, and waits two ticks
  # more. The seen-set is one map for every CYFR, keyed by the CYFR and the
  # occurrence: a pass forgets only its own CYFR's sightings.
  defp graced(%Prima.Instance{id: cyfr}, lapsed_live, state, seen_at) do
    others = Map.reject(state.lapsed_seen, &match?({{^cyfr, _id}, _at}, &1))

    seen =
      Map.new(lapsed_live, fn %{id: id} ->
        {{cyfr, id}, Map.get(state.lapsed_seen, {cyfr, id}, seen_at)}
      end)

    graced =
      Enum.filter(lapsed_live, &(seen_at - Map.fetch!(seen, {cyfr, &1.id}) >= @standing_ms))

    {graced, %{state | lapsed_seen: Map.merge(others, seen)}}
  end

  # Whether a run this process holds in flight is running `instance`'s
  # `occurrence_id`: another CYFR's occurrence of the same id is not it.
  defp in_flight?(state, %Prima.Instance{id: cyfr}, occurrence_id) do
    Enum.any?(state.tasks, fn {_ref, task} ->
      task.occurrence_id == occurrence_id and task.ctx.instance.id == cyfr
    end)
  end

  # The standing pass's own timer, armed again by each pass a second past the
  # grace (the margin `Arca.ControlPlane` gives up): a sighting is stamped
  # after its pass's reads, so a timer at exactly the grace would come that
  # read's length short of it and leave the end to the pass after.
  defp arm_standing(state) do
    if state.standing_ref, do: Process.cancel_timer(state.standing_ref)
    delay_ms = @standing_ms + Arca.ControlPlane.margin_ms()
    %{state | standing_ref: Process.send_after(self(), :standing_pass, delay_ms)}
  end

  # Two ticks and the margin `Arca.ControlPlane` gives up: the exit comes
  # after the claim on the store's clock, so a pass at this due finds the
  # claim older than `abandoned_before/0`'s two ticks.
  defp left_to_recovery_ms, do: 2 * @recheck_ms + Arca.ControlPlane.margin_ms()

  # One timer serves every request for a recovery pass. With none armed, a
  # request arms one for its due; with one armed, whichever of the two
  # fires first is kept and the other cancelled. `recovery_due` keeps the
  # latest due any request asked for, on the monotonic clock, so the pass
  # that fires re-arms for it (`rearm_recovery/1`): a pass runs at or after
  # every requested due, and one that runs early finds nothing yet. A
  # request names its CYFR (`scope`), or `:all` for what this process
  # cannot place in one (its start, a run a predecessor left); the pass
  # walks the CYFRs named since the last one that ran to the latest due.
  defp request_recovery(state, scope, delay_ms) do
    due = System.monotonic_time(:millisecond) + delay_ms

    state = %{
      state
      | recovery_due: max(state.recovery_due || due, due),
        recovery_for: recovery_for(state.recovery_for, scope)
    }

    case state.recovery_ref && Process.read_timer(state.recovery_ref) do
      left when is_integer(left) and left > delay_ms ->
        Process.cancel_timer(state.recovery_ref)
        arm_recovery(state, delay_ms)

      nil ->
        arm_recovery(state, delay_ms)

      # Armed, and firing first, or fired with its message on its way.
      _first ->
        state
    end
  end

  defp recovery_for(:all, _scope), do: :all
  defp recovery_for(_named, :all), do: :all
  defp recovery_for(named, %Prima.Instance{id: id}), do: MapSet.put(named, id)

  defp rearm_recovery(%{recovery_due: due} = state) when is_integer(due) do
    case due - System.monotonic_time(:millisecond) do
      left when left > 0 -> arm_recovery(state, left)
      _passed -> recovery_done(state)
    end
  end

  defp rearm_recovery(state), do: recovery_done(state)

  defp recovery_done(state),
    do: %{state | recovery_ref: nil, recovery_due: nil, recovery_for: MapSet.new()}

  defp arm_recovery(state, delay_ms),
    do: %{state | recovery_ref: Process.send_after(self(), :recover_occurrences, delay_ms)}

  # An occurrence this opening claimed or re-took and left open, neither
  # run nor ended: the pass that reaches it is asked for, due when its
  # claim is two ticks old.
  defp left_open(state, scope), do: request_recovery(state, scope, left_to_recovery_ms())

  # An end of this opening's own occurrence that did not happen leaves it
  # open, an end refused for the lease (`:not_owner`) included. Ended, or
  # another opening's now (`:stale`), it asks for nothing.
  defp left_open_unless_ended(state, _instance, {:ok, _ended}), do: state
  defp left_open_unless_ended(state, _instance, {:error, :stale}), do: state
  defp left_open_unless_ended(state, instance, _not_ended), do: left_open(state, instance)

  defp defer_occurrence(instance, schedule_id, state),
    do: recheck_later(instance, schedule_id, recover_later(state, instance))

  # What an opening that is no longer live left open: a claimed occurrence
  # was never invoked and runs once; a started one whose execution is gone
  # is uncertain. A live opening's fresh claim is not here to be taken — the cutoff
  # is the store's clock less two of this scheduler's own ticks, so only a
  # claimant whose lease is no longer live or that stopped making progress
  # is recovered.
  defp recover_occurrences(state, {instance, _held} = generation) do
    case ScheduleOccurrences.recoverable(instance, abandoned_before()) do
      {:ok, %{never_invoked: never_invoked, lapsed: lapsed, lapsed_live: lapsed_live}} ->
        # Read once the reads that saw these occurrences have returned.
        seen_at = System.monotonic_time(:millisecond)
        {graced, state} = graced(instance, lapsed_live, state, seen_at)

        # A lapsed occurrence a run of this process still holds is that
        # run's to end: its execution closed before the run's own end.
        state =
          Enum.reduce(lapsed ++ graced, state, fn occurrence, acc ->
            cond do
              in_flight?(acc, instance, occurrence.id) ->
                acc

              still_ours?(generation) ->
                # Ended only as it was read: a row another writer moved since
                # is `:stale`, and left alone; an opening whose lease is gone
                # (`:not_owner`) ends nothing and leaves it to the holder. An
                # end whose summary could not be written ended nothing, and
                # the next pass ends both.
                case recovered_end(instance, occurrence) do
                  {:ok, run, state} ->
                    Logger.warning(
                      "[Opus.Schedules.Scheduler] occurrence #{occurrence.id} of #{occurrence.schedule_id} started " <>
                        "and its run ended without it: #{state}"
                    )

                    instance
                    |> end_occurrence(occurrence, occurrence.claimed_by, run, state, nil)
                    |> case do
                      {:ok, _ended} -> acc
                      {:error, reason} when reason in [:stale, :not_owner] -> acc
                      {:error, _not_ended} -> recover_later(acc, instance)
                    end

                  {:error, :running} ->
                    recover_later(acc, instance)
                end

              true ->
                recover_later(acc, instance)
            end
          end)

        # Only the occurrence a run in flight holds is skipped: another of
        # the same schedule, left while that run goes on, is re-run.
        Enum.reduce(never_invoked, state, fn occurrence, acc ->
          if in_flight?(acc, instance, occurrence.id),
            do: acc,
            else: rerun_claimed(occurrence, acc, generation)
        end)

      # Closed since its slot was read: its next opening recovers it.
      {:error, :instance_closed} ->
        state

      {:error, :database_error} ->
        recover_later(state, instance)
    end
  rescue
    e in @db_errors ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] occurrence recovery failed: #{Exception.message(e)}"
      )

      # Part-way through, perhaps after a take that committed.
      left_open(state, instance)
  catch
    :exit, reason ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] occurrence recovery exited: #{Prima.LogFilter.inspect_reason(reason)}"
      )

      left_open(state, instance)
  end

  # The end recovery writes for an occurrence its run left open: a turn's
  # as its turn ended (`turn_state/2`), which Aqua would have written; a
  # reagent run's `uncertain`, since its execution may have had its effect
  # though its end was never written.
  defp recovered_end(instance, %{turn_id: turn_id} = occurrence) when is_binary(turn_id) do
    actor = Prima.Actor.in_athanor(instance, occurrence.athanor_id)

    with {:ok, state} <- turn_state(actor, turn_id), do: {:ok, {:turn, turn_id}, state}
  end

  defp recovered_end(_instance, occurrence),
    do: {:ok, occurrence.execution_id, "uncertain"}

  # The occurrence is taken from its abandoned claimant in one statement
  # before anything is run under it: of two recoverers reading the same
  # row, one takes it and the other is told `:held` and does nothing.
  #
  # The lease is asked again for each occurrence, not once for the pass: an
  # opening whose lease lapsed part-way through a recovery writes nothing
  # more, take included.
  # A re-run holds its ticket from before the take, as a fire does: one its
  # gate refuses takes nothing, and is looked at again later.
  defp rerun_claimed(occurrence, state, {instance, _held} = generation) do
    if still_ours?(generation) do
      case Cyfr.Instances.Gate.held(instance, fn ->
             take_and_rerun(occurrence, state, generation)
           end) do
        {:ok, rerun} -> rerun
        {:error, _closing_or_closed} -> recover_later(state, instance)
      end
    else
      recover_later(state, instance)
    end
  end

  # A recovered occurrence runs under the same standing the fire path
  # checks: the schedule's athanor still active and its creator not denied
  # (`Sanctum.Tenancy.channel_active?/2`). One that no longer stands is
  # recorded as the fire path records a skipped run, and failed.
  defp take_and_rerun(occurrence, state, {instance, _held} = generation) do
    with :ok <- take_over(instance, occurrence),
         {:ok, %{status: "active"} = schedule} <-
           CronSchedule.get_for_daemon(instance, occurrence.schedule_id),
         :ok <- standing(instance, schedule),
         {:ok, exec_reference, input} <- runnable(schedule) do
      ctx = context_of(instance, schedule)

      Logger.info(
        "[Opus.Schedules.Scheduler] occurrence #{occurrence.id} of #{schedule.id} claimed and never run: running it"
      )

      run_occurrence(schedule, occurrence, ctx, exec_reference, input, state, generation)
    else
      :held ->
        # Another recoverer took the occurrence between this pass's read and
        # its take: theirs to run, and nothing is written here.
        state

      # Closed since its slot was read: its next opening recovers it.
      {:error, :instance_closed} ->
        state

      {:error, :database_error} ->
        # After a take that may have succeeded: the occurrence may be this
        # opening's claim now, fresh, so the tick's pass would not reach it.
        state |> recover_later(instance) |> left_open(instance)

      {:error, {:not_standing, schedule}} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] occurrence #{occurrence.id} of #{schedule.id}: athanor " <>
            "#{schedule.athanor_id} or creator #{inspect(schedule.user_id)} no longer " <>
            "active — not run"
        )

        # The occurrence ends with its schedule's summary, so one that is
        # another opening's now records no error and announces no failure.
        # One this opening re-took and did not end is left open.
        ended =
          fail_recovered(
            occurrence,
            "Athanor or creator no longer active — run skipped",
            generation
          )

        if ended != nil and not refused?(ended),
          do:
            emit_schedule_failed(
              schedule,
              context_of(instance, schedule),
              "athanor_or_creator_inactive",
              occurrence
            )

        left_open_unless_ended(state, instance, ended)

      not_run ->
        left_open_unless_ended(
          state,
          instance,
          fail_recovered(occurrence, not_run(not_run), generation)
        )
    end
  end

  # Why a recovered claim is not run, in the words its schedule keeps.
  defp not_run({:error, :invalid_input}), do: @invalid_input
  defp not_run({:error, :damaged_reference}), do: "Damaged schedule: no pinned reference"
  defp not_run({:ok, %{status: status}}), do: "the schedule is " <> status
  defp not_run({:error, reason}), do: Sanctum.Refusals.render(reason)

  defp standing(instance, schedule) do
    if Sanctum.Tenancy.channel_active?(instance, schedule.athanor_id, schedule.user_id),
      do: :ok,
      else: {:error, {:not_standing, schedule}}
  end

  # A recovered occurrence that will not run, ended as this opening's with
  # `reason` on its schedule: `recover/4` made it this opening's claim,
  # never started. Answers the end's answer, or nil when the opening no
  # longer holds its standing and ends nothing.
  defp fail_recovered(occurrence, reason, {instance, _held} = generation) do
    if still_ours?(generation),
      do: end_occurrence(instance, occurrence, claimant(instance), nil, "failed", reason)
  end

  defp take_over(instance, occurrence) do
    case claimant(instance) do
      # No opening to take it for: left to the holder of the next.
      :none ->
        :held

      claimant ->
        case ScheduleOccurrences.recover(
               Prima.Actor.in_athanor(instance, occurrence.athanor_id),
               occurrence.id,
               occurrence.claimed_by,
               claimant
             ) do
          # The take verified no slot of this opening's (lost, or the
          # claimant read before a reopening): nothing was taken, and the
          # occurrence is the holder's, as one another recoverer took first is.
          {:error, :not_owner} -> :held
          answer -> answer
        end
    end
  end

  # An occurrence claimed before this instant is abandoned whoever claimed
  # it: two of this scheduler's own ticks, which is long enough that a
  # claimant still making progress has moved the row on.
  defp abandoned_before,
    do: DateTime.add(Arca.ServerMetaStorage.now!(), -2 * @recheck_ms, :millisecond)

  # ---------------------------------------------------------------------------
  # Firing
  # ---------------------------------------------------------------------------

  # A fire holds a ticket of its CYFR's gate from before it reads the
  # schedule until its run's own process holds one (`start_occurrence/7`).
  # A fire the gate refuses reads, claims and writes nothing, and the cursor
  # stays: refused while the CYFR closes, it is asked again a moment later,
  # so a close that turns back fires it, and one that ends leaves it to the
  # next opening, which fires it at the wake time its close stored. The
  # retry while it closes is armed for what the fired timer was
  # (`armed_for`), a derived time kept as the time the close stores.
  defp fire_schedule(instance, schedule_id, armed_for, state) do
    case Cyfr.Instances.Gate.held(instance, fn -> fire_admitted(instance, schedule_id, state) end) do
      {:ok, fired} ->
        fired

      {:error, :closing} ->
        arm(schedule_id, {:fire, instance, schedule_id}, @closing_retry_ms, armed_for, state)

      {:error, :closed} ->
        recheck_later(instance, schedule_id, state)
    end
  end

  defp fire_admitted(instance, schedule_id, state) do
    case CronSchedule.get_for_daemon(instance, schedule_id) do
      {:error, :not_found} ->
        state

      # Closed since its slot was read: its next opening arms the row.
      {:error, :instance_closed} ->
        state

      {:error, :database_error} ->
        retry_later(instance, schedule_id, state)

      {:ok, %{status: "active"} = schedule} ->
        ctx = context_of(instance, schedule)

        if Sanctum.Tenancy.channel_active?(instance, schedule.athanor_id, schedule.user_id) do
          fire_active_schedule(schedule, ctx, state)
        else
          # The athanor is archived or the creator was denied on this
          # server — the run is skipped and recorded, never the schedule
          # deleted: the members who remain decide its fate. The cursor
          # stays, so the schedule is looked at again at the recheck.
          Logger.warning(
            "[Opus.Schedules.Scheduler] schedule #{schedule_id} athanor #{schedule.athanor_id} or " <>
              "creator #{inspect(schedule.user_id)} no longer active — skipping run"
          )

          record_error(ctx, schedule_id, "Athanor or creator no longer active — run skipped")

          emit_schedule_failed(schedule, ctx, "athanor_or_creator_inactive")
          recheck_later(instance, schedule_id, state)
        end

      {:ok, _other_status} ->
        state
    end
  rescue
    e in @db_errors ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] fire_schedule #{schedule_id} failed (#{Exception.message(e)}), retrying in 30s"
      )

      :telemetry.execute([:cyfr, :schedules, :scheduler, :fire_failed], %{count: 1}, %{
        schedule_id: schedule_id
      })

      # Perhaps after a claim that committed, whose run never started.
      retry_later(instance, schedule_id, left_open(state, instance))
  catch
    :exit, reason ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] fire_schedule #{schedule_id} exited (#{Prima.LogFilter.inspect_reason(reason)}), retrying in 30s"
      )

      retry_later(instance, schedule_id, left_open(state, instance))
  end

  # A run skipped before its claim (a damaged row, or input that does not
  # read) leaves the cursor where it was: the schedule is looked at again
  # at the recheck, never re-armed for a cursor already past, which would
  # fire it again at once.
  defp fire_active_schedule(schedule, %{instance: instance} = ctx, state) do
    case runnable(schedule) do
      {:error, :damaged_reference} ->
        Logger.error(
          "[Opus.Schedules.Scheduler] schedule #{schedule.id} is damaged: its row holds no " <>
            "pinned reference, skipping execution"
        )

        emit_schedule_failed(schedule, ctx, :damaged_reference)
        record_error(ctx, schedule.id, "Damaged schedule: no pinned reference")
        recheck_later(instance, schedule.id, state)

      {:error, :invalid_input} ->
        Logger.error(
          "[Opus.Schedules.Scheduler] schedule #{schedule.id} has input that does not read, " <>
            "skipping execution"
        )

        emit_schedule_failed(schedule, ctx, :invalid_input)
        record_error(ctx, schedule.id, @invalid_input)
        recheck_later(instance, schedule.id, state)

      {:ok, exec_reference, input} ->
        case claim(instance, schedule) do
          {:ok, occurrence} ->
            generation = generation(instance)
            run_occurrence(schedule, occurrence, ctx, exec_reference, input, state, generation)

          :held ->
            # Not due, or another writer advanced the cursor first; a cursor
            # naming a time already fired moved past it.
            announce(schedule, ctx)
            schedule_timer(instance, schedule.id, state)

          :skipped ->
            # Missed under `skip`: nothing ran, and the cursor moved on to
            # the first time not missed.
            Logger.info(
              "[Opus.Schedules.Scheduler] schedule #{schedule.id} missed #{DateTime.to_iso8601(schedule.next_run_at)} — skipped"
            )

            announce(schedule, ctx)
            schedule_timer(instance, schedule.id, state)

          :overlapping ->
            # An occurrence of this schedule is still open and the
            # schedule forbids overlap: the due one waits, and is looked
            # at again shortly. A recovery pass is asked for too, so an
            # open occurrence nothing will run is reached once it is old
            # enough; a running one is not touched by it.
            recheck_later(instance, schedule.id, recover_later(state, instance))

          {:error, :not_owner} ->
            # The claim checks the opening's lease itself, whatever the
            # row's kind, so the cached standing never stands in for it: an
            # opening that lost its lease wrote nothing and recorded no
            # error, and defers as a lost generation does.
            defer_occurrence(instance, schedule.id, state)

          # Closed before the claim reached its file: nothing was claimed.
          {:error, :instance_closed} ->
            state

          {:error, :database_error} ->
            # The claim's commit may have happened, leaving this opening's
            # claim open with no run.
            retry_later(instance, schedule.id, left_open(state, instance))
        end
    end
  end

  # What a run needs of the row, fail-closed: the pinned reference every
  # write stores, and input that reads. A row without the pin is damaged
  # and runs nothing. A line for Aqua's input is its line, which Aqua's
  # consumer reads; every other row's, a schedule's of a reagent or a
  # feed's, is the call document its run calls (`Prima.Call`), read
  # strictly as it was written.
  defp runnable(%{resolved_reference: reference} = schedule)
       when is_binary(reference) and reference != "" do
    case stored_input(schedule) do
      {:ok, input} -> {:ok, reference, input}
      :error -> {:error, :invalid_input}
    end
  end

  defp runnable(_damaged), do: {:error, :damaged_reference}

  defp stored_input(schedule) do
    cond do
      aqua_line?(schedule) ->
        case decode_json(schedule.input) do
          {:ok, line} -> {:ok, line}
          {:error, :invalid_json} -> :error
        end

      is_binary(schedule.input) ->
        case Prima.Call.decode(schedule.input) do
          {:ok, call} -> {:ok, call}
          {:error, _refusal} -> :error
        end

      true ->
        :error
    end
  end

  # Claiming and advancing are one write, decided on the store's clock: the
  # claim asks the expression for the time after the one it fires, or
  # after the missed horizon, and the missed bound says which due times
  # are ordinary. An expression that no longer parses cannot yield a next
  # occurrence — nothing is claimed rather than an occurrence nothing can
  # advance past.
  defp claim(instance, schedule) do
    case Cron.parse(schedule.cron_expression) do
      {:ok, parsed} ->
        case claimant(instance) do
          # No opening holds the lease: nothing is claimed, and the
          # schedule defers as an opening that lost its lease does.
          :none ->
            {:error, :not_owner}

          claimant ->
            ScheduleOccurrences.claim(instance, schedule, claimant, %{
              next_after: &Cron.next_run(parsed, &1),
              missed_bound_ms: missed_bound_ms()
            })
        end

      _unparseable ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] schedule #{schedule.id} has an unusable cron expression — not claiming"
        )

        :held
    end
  end

  defp run_occurrence(schedule, occurrence, ctx, exec_reference, input, state, generation) do
    # Right after the claim or the take, the claim is this opening's and
    # fresh: the tick's pass would find it too young, so the two-tick pass
    # is asked for beside it.
    cond do
      not still_ours?(generation) ->
        defer_occurrence(ctx.instance, schedule.id, left_open(state, ctx.instance))

      aqua_line?(schedule) ->
        due_for_aqua(schedule, occurrence, ctx, state)

      true ->
        start_occurrence(schedule, occurrence, ctx, exec_reference, input, state, generation)
    end
  end

  # An Aqua line's claim is its record: nothing runs here. The fire is
  # said and Aqua's consumer woken; a lost wake-up loses nothing, since the
  # consumer reads its opening's claims on a tick too, and a claim no turn
  # starts is reached by recovery as any claim is, and woken again.
  defp due_for_aqua(schedule, occurrence, ctx, state) do
    :telemetry.execute(
      [:cyfr, :schedules, :fired],
      %{system_time: System.system_time()},
      %{
        request_id: nil,
        schedule_id: schedule.id,
        kind: schedule.kind,
        occurrence_id: occurrence.id,
        scheduled_for: occurrence.scheduled_for,
        reference: schedule.resolved_reference,
        execution_id: nil,
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        user_id: ctx.user_id
      }
    )

    actor = Sanctum.Context.actor(ctx)

    case Cyfr.Bus.broadcast_global(
           ctx.instance,
           Cyfr.Bus.schedule_turns(),
           ScheduleTurnDue.new(actor)
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] schedule #{schedule.id}'s turn not announced: #{inspect(reason)}"
        )
    end

    announce(schedule, ctx)
    schedule_timer(ctx.instance, schedule.id, state)
  end

  defp aqua_line?(%{kind: "schedule", resolved_reference: reference}),
    do: reference == CronSchedule.aqua_line()

  defp aqua_line?(_row), do: false

  # The run's execution id is minted here, before the task is spawned: it
  # is the execution the run is admitted as, and the one every end of the
  # occurrence names, the runner's death included.
  defp start_occurrence(schedule, occurrence, ctx, exec_reference, input, state, generation) do
    logger_metadata = Prima.LoggerContext.capture()
    execution_id = Prima.UUID7.execution_id()
    scheduler = self()
    tag = make_ref()

    case spawn_run(fn ->
           Prima.LoggerContext.restore(logger_metadata)

           held_run(scheduler, tag, ctx.instance, fn ->
             # A task that starts after the cached standing ran out runs
             # nothing and leaves its claim to recovery.
             if still_ours?(generation),
               do:
                 run(schedule, occurrence, ctx, exec_reference, input, generation, execution_id),
               else: left_to_recovery()
           end)

           :ok
         end) do
      {:ok, ref} ->
        # The fire's ticket is returned only once the run holds its own.
        receive do
          {:run_admitted, ^tag} -> :ok
        after
          @admission_wait_ms -> :ok
        end

        if still_ours?(generation), do: announce(schedule, ctx)

        task = %{
          ref: ref,
          schedule_id: schedule.id,
          occurrence_id: occurrence.id,
          execution_id: execution_id,
          athanor_id: occurrence.athanor_id,
          generation: generation,
          ctx: ctx,
          feed?: feed?(schedule)
        }

        # Keyed by the run's monitor: a second run of an `allow` schedule
        # never replaces the first while it is in flight.
        %{state | tasks: Map.put(state.tasks, ref, task)}

      {:error, reason} ->
        if still_ours?(generation) do
          Logger.error(
            "[Opus.Schedules.Scheduler] failed to spawn task for schedule #{schedule.id}: #{inspect(reason)}"
          )

          # Never started, so the end matches the claim with no execution;
          # an end that did not happen leaves the claim open.
          ended =
            end_occurrence(
              ctx.instance,
              occurrence,
              claimant(ctx.instance),
              execution_id,
              "failed",
              Sanctum.Refusals.render(:unavailable)
            )

          unless refused?(ended),
            do: emit_schedule_failed(schedule, ctx, {:spawn_failed, reason}, occurrence)

          schedule_timer(
            ctx.instance,
            schedule.id,
            left_open_unless_ended(state, ctx.instance, ended)
          )
        else
          defer_occurrence(ctx.instance, schedule.id, left_open(state, ctx.instance))
        end
    end
  end

  # The run's process takes its own ticket of its CYFR's gate before it does
  # anything, says so to the scheduler, whose fire holds a ticket until then,
  # and keeps it until the run returns. Refused, it runs nothing, and the
  # occurrence the fire claimed is left to recovery, which re-runs it under
  # an opening that admits it.
  defp held_run(scheduler, tag, instance, run) do
    admitted = fn ->
      send(scheduler, {:run_admitted, tag})
      run.()
    end

    case Cyfr.Instances.Gate.held(instance, admitted) do
      {:ok, result} ->
        result

      {:error, _refused} ->
        send(scheduler, {:run_admitted, tag})
        left_to_recovery()
    end
  end

  # A run's task, monitored before its function runs:
  # `Task.Supervisor.async_nolink/3` places the monitor and only then lets
  # the task start, so no exit comes before the monitor and its reason
  # reaches `run_ended/3`. The task supervisor's ceiling on tasks is the
  # one refusal it raises for.
  defp spawn_run(fun) do
    %Task{ref: ref} = Task.Supervisor.async_nolink(Opus.Schedules.TaskSupervisor, fun)
    {:ok, ref}
  rescue
    RuntimeError -> {:error, :max_children}
  end

  # A feed's fire first claims the feed's next seq, the one its result is
  # accepted under, before any decision is opened: a refused claim opens
  # none and runs nothing. A recovered re-run of a never-invoked occurrence
  # takes the same step, so it runs under a seq of its own.
  defp run(schedule, occurrence, ctx, exec_reference, input, generation, execution_id) do
    case claim_seq(schedule, ctx) do
      {:ok, feed} ->
        fire(schedule, occurrence, ctx, exec_reference, input, generation, feed, execution_id)

      {:error, :not_owner} ->
        # This opening no longer holds the lease: it writes nothing more, and
        # the claimed occurrence is recovered as one never invoked.
        Logger.warning(
          "[Opus.Schedules.Scheduler] feed #{schedule.id} seq not claimed: this opening " <>
            "no longer holds the lease — left to recovery"
        )

        left_to_recovery()

      {:error, reason} ->
        # Refused for another reason, it is ended here while the standing
        # holds; past it, nothing is written and the claim is left to
        # recovery.
        if still_ours?(generation),
          do: seq_refused(schedule, occurrence, ctx, reason, execution_id),
          else: left_to_recovery()
    end
  end

  # A schedule claims no seq. A feed claims its next one under the
  # opening's lease read now, which its result's acceptance is later fenced by.
  defp claim_seq(%{kind: "feed", id: id}, ctx) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(ctx.instance),
         {:ok, seq} <- CronSchedule.claim_feed_seq(Sanctum.Context.actor(ctx), id) do
      {:ok, %{seq: seq, slot: slot}}
    end
  end

  defp claim_seq(_schedule, _ctx), do: {:ok, nil}

  # The seq was refused before the run: the occurrence never started, so
  # its end matches the claim with no execution.
  defp seq_refused(schedule, occurrence, ctx, reason, execution_id) do
    ended =
      end_occurrence(
        ctx.instance,
        occurrence,
        claimant(ctx.instance),
        execution_id,
        "failed",
        Sanctum.Refusals.render(reason)
      )

    unless refused?(ended) do
      Logger.warning(
        "[Opus.Schedules.Scheduler] feed #{schedule.id} seq not claimed (#{inspect(reason)}) — not run"
      )

      emit_schedule_failed(schedule, ctx, reason, occurrence)
    end

    left_to_recovery_unless_ended(ended)
  end

  # One root run, admitted as `execution_id`, the occurrence joined to the
  # execution by its admission; the occurrence closes with the answer,
  # whichever it is. The fire is one admission decision, recorded before
  # the run under a call id the context carries, so the root's row names
  # it, and completed with the run's answer.
  defp fire(schedule, occurrence, ctx, exec_reference, input, generation, feed, execution_id) do
    request_id = Prima.UUID7.request_id()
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
      input: %{schedule_id: schedule.id, reference: exec_reference, input: input}
    })

    start_native = System.monotonic_time()

    :telemetry.execute(
      [:cyfr, :schedules, :fired],
      %{system_time: System.system_time()},
      %{
        request_id: request_id,
        schedule_id: schedule.id,
        kind: schedule.kind,
        occurrence_id: occurrence.id,
        scheduled_for: occurrence.scheduled_for,
        reference: exec_reference,
        execution_id: execution_id,
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        user_id: ctx.user_id
      }
    )

    # A schedule fires on its reagent's manifest, through the one door into
    # "start a root", whoever is knocking: its run is unwatched, and a line
    # no answer of its creator's covers ends it there.
    run_result =
      Opus.run_root(ctx, exec_reference, input,
        execution_id: execution_id,
        occurrence_id: occurrence.id,
        schedule_id: schedule.id,
        class: :background,
        retention_class: "schedule"
      )
      |> answered(schedule)

    duration_ms =
      System.convert_time_unit(System.monotonic_time() - start_native, :native, :millisecond)

    if still_ours?(generation) do
      case run_result do
        {:ok, result} when is_map(feed) ->
          fired = %{
            call_id: call_id,
            request_id: request_id,
            execution_id: execution_id,
            reference: exec_reference,
            duration_ms: duration_ms
          }

          feed_completed(schedule, occurrence, ctx, feed, result.output, fired)

        {:ok, %{output: output}} ->
          closed = %{
            result: {:ok, output},
            duration_ms: duration_ms,
            routed_to: Opus.service()
          }

          case complete(ctx.instance, schedule, occurrence, execution_id, output) do
            {:error, :stale} ->
              # Another opening's occurrence now: this fire's decision is
              # still closed, and nothing else is written or announced.
              Sanctum.Decisions.close(ctx, call_id, closed)

            {:error, :not_owner} ->
              # This opening's lease was taken over: the end moved nothing
              # and recorded no outcome, this fire's decision is still
              # closed, and the occurrence is left to recovery.
              Sanctum.Decisions.close(ctx, call_id, closed)
              left_to_recovery()

            finished ->
              Sanctum.Decisions.close(ctx, call_id, closed)

              :telemetry.execute(
                [:cyfr, :schedules, :completed],
                %{system_time: System.system_time(), duration_ms: duration_ms},
                %{
                  request_id: request_id,
                  schedule_id: schedule.id,
                  kind: schedule.kind,
                  occurrence_id: occurrence.id,
                  reference: exec_reference,
                  execution_id: execution_id,
                  instance: ctx.instance,
                  athanor_id: ctx.athanor_id,
                  user_id: ctx.user_id
                }
              )

              completed = %{
                schedule: schedule,
                occurrence: occurrence,
                execution_id: execution_id,
                output: output
              }

              publish_completion(ctx, completed, finished, generation)

              Logger.debug(
                "[Opus.Schedules.Scheduler] schedule #{schedule.id} completed (#{execution_id})"
              )

              left_to_recovery_unless_ended(finished)
          end

        {:error, reason} when reason in [:not_owner, :control_plane_lost] ->
          # The admission refused the run for the opening's lease, in its own
          # transaction or on the fast path before it: nothing was written,
          # the occurrence is still this opening's claim, never invoked, and
          # recovery takes it. Only this fire's own decision is closed.
          Sanctum.Decisions.close(ctx, call_id, %{
            result: {:error, reason},
            duration_ms: duration_ms,
            routed_to: Opus.service()
          })

          Logger.warning(
            "[Opus.Schedules.Scheduler] schedule #{schedule.id}: this opening no longer " <>
              "holds the lease — run not admitted, occurrence left to recovery"
          )

          left_to_recovery()

        {:error, reason} ->
          # An admission that failed left the occurrence claimed; a run
          # that failed left it started, under this run's execution. Either
          # way it ends failed, and nothing was invoked twice.
          ended =
            end_occurrence(
              ctx.instance,
              occurrence,
              claimant(ctx.instance),
              execution_id,
              "failed",
              Sanctum.Refusals.render(reason)
            )

          Sanctum.Decisions.close(ctx, call_id, %{
            result: {:error, reason},
            duration_ms: duration_ms,
            routed_to: Opus.service()
          })

          unless refused?(ended) do
            Logger.warning(
              "[Opus.Schedules.Scheduler] schedule #{schedule.id} failed: #{inspect(reason)}"
            )

            emit_schedule_failed(
              schedule,
              ctx,
              run_refusal(ctx, execution_id, reason),
              occurrence,
              execution_id
            )
          end

          left_to_recovery_unless_ended(ended)
      end
    else
      # The run answered after this opening's cached standing ran out:
      # nothing of its answer is written, and the occurrence it held is
      # left to recovery, however the standing reads when the scheduler
      # sees the exit.
      left_to_recovery()
    end
  end

  # A feed's run answered. Its decision is closed with the run's answer
  # whatever the acceptance then decides; the result is accepted, fenced by
  # the lease read when the seq was claimed, before the occurrence finishes.
  # An accepted result, a stale one (a later-claimed run's result is
  # already in) and a feed removed during the run each complete the
  # occurrence and record the run; a refused result fails it, and the
  # error names the refusal's reason and path, never the result. An opening
  # that lost its lease writes nothing more and leaves the occurrence to
  # recovery. A feed announces no completion and no schedule update; an
  # accepted result alone is published, from the envelope its committed
  # accept answered, before the occurrence ends.
  defp feed_completed(schedule, occurrence, ctx, feed, output, fired) do
    Sanctum.Decisions.close(ctx, fired.call_id, %{
      result: {:ok, output},
      duration_ms: fired.duration_ms,
      routed_to: Opus.service()
    })

    case Opus.Feeds.accept(ctx, schedule.id, feed.seq, output, feed.slot) do
      {:ok, envelope} ->
        publish_feed(ctx, envelope)
        feed_ended(schedule, occurrence, ctx, feed, fired, :accepted)

      {:error, reason} when reason in [:stale, :not_found] ->
        feed_ended(schedule, occurrence, ctx, feed, fired, reason)

      {:error, :not_owner} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] feed #{schedule.id} seq #{feed.seq}: this opening no " <>
            "longer holds the lease — result not accepted, occurrence left to recovery"
        )

        left_to_recovery()

      {:error, {:refused, refusal}} ->
        reason = refused_result(refusal)

        ended =
          end_occurrence(
            ctx.instance,
            occurrence,
            claimant(ctx.instance),
            fired.execution_id,
            "failed",
            Sanctum.Refusals.render(reason)
          )

        unless refused?(ended) do
          Logger.warning(
            "[Opus.Schedules.Scheduler] feed #{schedule.id} seq #{feed.seq} failed: " <>
              Sanctum.Refusals.render(reason)
          )

          emit_schedule_failed(schedule, ctx, reason, occurrence, fired.execution_id)
        end

        left_to_recovery_unless_ended(ended)

      {:error, reason} ->
        ended =
          end_occurrence(
            ctx.instance,
            occurrence,
            claimant(ctx.instance),
            fired.execution_id,
            "failed",
            Sanctum.Refusals.render(reason)
          )

        unless refused?(ended) do
          Logger.warning(
            "[Opus.Schedules.Scheduler] feed #{schedule.id} seq #{feed.seq} failed: #{inspect(reason)}"
          )

          emit_schedule_failed(schedule, ctx, reason, occurrence, fired.execution_id)
        end

        left_to_recovery_unless_ended(ended)
    end
  end

  # A refused result, named by the refusal's reason and its path in the
  # result, never by the result.
  defp refused_result(%{path: path, reason: reason}),
    do: {:invalid_argument, "feed result refused: #{reason} at #{inspect(path)}"}

  # A feed's occurrence completed: its result accepted, stale (a
  # later-claimed run's result is already in) or its feed removed during
  # the run. An occurrence that is another opening's now records no run.
  # The line names the outcome, never the result.
  defp feed_ended(schedule, occurrence, ctx, feed, fired, outcome) do
    ended =
      end_occurrence(
        ctx.instance,
        occurrence,
        claimant(ctx.instance),
        fired.execution_id,
        "completed",
        nil
      )

    unless refused?(ended) do
      :telemetry.execute(
        [:cyfr, :schedules, :completed],
        %{system_time: System.system_time(), duration_ms: fired.duration_ms},
        fired_meta(schedule, occurrence, ctx, fired)
      )

      Logger.debug(
        "[Opus.Schedules.Scheduler] feed #{schedule.id} seq #{feed.seq} completed " <>
          "(#{fired.execution_id}): #{outcome}"
      )
    end

    left_to_recovery_unless_ended(ended)
  end

  # The accept committed: its envelope goes on the athanor's feeds topic.
  # A publish that fails is said by the binding id and undoes nothing.
  defp publish_feed(ctx, envelope) do
    actor = Sanctum.Context.actor(ctx)

    case Cyfr.Bus.broadcast(actor, Cyfr.Bus.feeds(actor), FeedPublished.new(actor, envelope)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] feed #{envelope["binding"]}'s accepted result " <>
            "was not published: #{inspect(reason)}"
        )
    end
  end

  # A schedule that waits for news is told so by its reagent's answer, and
  # an error in its place (`Opus.Schedules.News.read/1`) is a fire that
  # failed: its person waits for a word that would never come. Any other
  # schedule's answer is the run's result, whatever its case.
  defp answered({:ok, %{output: output}} = answer, %{wake: true}) do
    with {:ok, _news} <- News.read(output), do: answer
  end

  defp answered(result, _schedule), do: result

  # This opening's end of its own occurrence: its claim, and the execution
  # it minted for the run, or the claim with none when the run never
  # started. `:stale` is logged once here, and its caller writes nothing
  # further.
  @doc false
  # A completed run's end of its occurrence (`finish/3`, `claimed_by` this
  # opening), with the outcome's record (`Prima.OutboxRecord`) written in
  # the finish's own transaction (`Arca.ScheduleOccurrences.finish/6`'s
  # `also:`): the output as the run answered it, the schedule's choice to
  # keep it parsed from its metadata as the finish read it, the authority
  # the run fired under and the note revision the occurrence recorded at
  # the run's read. The note is never read here. The record's delivery is
  # `Aqua.ScheduleNotes`'s; the completion broadcast after it only wakes it.
  # The news of a schedule that wakes its thread is recorded there too
  # (`record_news/4`).
  #
  # `schedule` is the row as this opening read it before the run. A read's
  # revision is the revision of the note the schedule named when the run
  # read it, and the occurrence holds no name beside it: so the record
  # copies it only while the schedule row stands at that same revision
  # (`updated_at`, the row's own stored value) when the finish reads it.
  # A row written since — a changed destination among anything else — may
  # name another note than the one read, and the record says `absent`,
  # which publishes only over nothing or over this schedule's own earlier
  # outcome, never over a note the run did not read.
  @spec complete(Prima.Instance.t(), map(), map(), String.t(), term()) ::
          {:ok, 1} | {:error, :stale | :not_owner | :no_athanor | :database_error | term()}
  def complete(%Prima.Instance{} = instance, schedule, occurrence, execution_id, output) do
    end_occurrence(instance, occurrence, claimant(instance), execution_id, "completed", nil,
      also: fn finished ->
        with :ok <- record_outcome(instance, finished, schedule, output),
             do: record_news(instance, finished, schedule, output)
      end
    )
  end

  # The news a run of a waking schedule found, recorded once for the
  # thread it wakes: with the text held as the last told, so the same news
  # found again records nothing (`Arca.CronSchedule.tell_news!/3`). A
  # schedule given another reagent or call while the run went on is told
  # nothing of the one before.
  defp record_news(
         instance,
         %{occurrence: occurrence, schedule: %{wake: true} = schedule},
         %{reference: reference, input: input},
         output
       )
       when schedule.reference == reference and schedule.input == input do
    actor = Prima.Actor.in_athanor(instance, occurrence.athanor_id)

    with {:ok, news} when is_binary(news) <- News.read(output),
         true <- CronSchedule.tell_news!(actor, schedule.id, news) do
      # A record already there is this finish's own, as the outcome's is.
      _ =
        Arca.Outbox.put!(
          actor,
          Prima.OutboxRecord.schedule_news(%{
            occurrence: occurrence,
            schedule: schedule,
            news: news
          })
        )

      :ok
    else
      _nothing_new -> :ok
    end
  end

  defp record_news(_instance, _finished, _read_before, _output), do: :ok

  # The answer of a waking schedule's run that completed while nothing was
  # left to end its occurrence, as the payload store keeps it: news found
  # before a crash is told after it. Read before the end's transaction,
  # which waits on no storage.
  defp unreported_answer(actor, %{schedule_id: schedule_id}, run, state)
       when is_binary(run) and state in [:dead, "uncertain"] do
    with {:ok, %{wake: true} = schedule} <- CronSchedule.get(actor, schedule_id),
         {:ok, _row, bytes} <- Arca.ExecutionPayloads.get(actor, run, "result"),
         {:ok, output} <- Prima.Json.decode(bytes) do
      {schedule, output}
    else
      _none -> nil
    end
  end

  defp unreported_answer(_actor, _occurrence, _run, _state), do: nil

  defp tell_unreported(_instance, _finished, nil), do: :ok

  defp tell_unreported(instance, finished, {schedule, output}),
    do: record_news(instance, finished, schedule, output)

  @doc """
  End the occurrence a turn of Aqua ran for a schedule's line, through the
  one ending (`end_occurrence/7`), and say it: the completed or failed
  event, so the schedule's attention item comes or goes as for a
  reagent's run. `actor` is the schedule's athanor.

  With `turn_id`, the turn: the occurrence must be `started` under that
  turn, which must have ended; the occurrence ends `completed` when the
  turn's row says completed and `failed` otherwise, compared and set on
  the claimant the occurrence stores and that turn, and the schedule's
  summary is read from the same row (`said/3`). The caller names which
  turn, never how it went: this is the end recovery would write from that
  row two ticks later (`recover_occurrences/2`). A turn Aqua recovered on
  another boot still ends it, since the turn, not the boot, proves the
  run.

  With nil, a turn that never started: only an occurrence still `claimed`
  by this opening with no execution ends, `failed` with `reason` ("Last run
  did not start: ...").

  Refused `:not_an_aqua_line` for any occurrence whose schedule holds no
  line for Aqua, `:running` while the turn is open, `:stale` when the
  occurrence is not open under that turn (or that claim), and as
  the end itself refuses (`:not_owner` on an opening that lost its lease).
  Answers the state written.
  """
  @spec end_turn(Prima.Actor.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t()}
          | {:error, :not_an_aqua_line | :running | :stale | :not_owner | :not_found | term()}
  def end_turn(actor, occurrence_id, turn_id, reason \\ nil)

  def end_turn(%Prima.Actor{athanor_id: athanor_id} = actor, occurrence_id, turn_id, reason)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(occurrence_id) and
             (is_binary(turn_id) or is_nil(turn_id)) do
    with {:ok, occurrence} <- ScheduleOccurrences.get(actor, occurrence_id),
         {:ok, schedule} <- CronSchedule.get(actor, occurrence.schedule_id),
         :ok <- if(aqua_line?(schedule), do: :ok, else: {:error, :not_an_aqua_line}),
         {:ok, claimed_by, state} <- turn_end(actor, occurrence, turn_id) do
      ended =
        end_occurrence(actor.instance, occurrence, claimed_by, turn_run(turn_id), state, reason)

      with {:ok, _moved} <- ended do
        said_ended(actor.instance, schedule, occurrence, state)
        {:ok, state}
      end
    end
  end

  # The run an occurrence of an Aqua line names: its turn, or none for a
  # turn that never started.
  defp turn_run(nil), do: nil
  defp turn_run(turn_id), do: {:turn, turn_id}

  # Which end a turn's answer comes to, read from the rows alone.
  defp turn_end(actor, _occurrence, nil), do: {:ok, claimant(actor.instance), "failed"}

  defp turn_end(actor, %{state: "started", turn_id: id} = occurrence, id) do
    with {:ok, state} <- turn_state(actor, id), do: {:ok, occurrence.claimed_by, state}
  end

  defp turn_end(_actor, _occurrence, _turn_id), do: {:error, :stale}

  # The one reading of how a turn of an Aqua line went, for its own end
  # and for recovery's: `completed` when its row says completed, `failed`
  # for any other end, a turn gone or unread included, and `:running`
  # while it is open.
  defp turn_state(actor, turn_id) do
    case Arca.TurnStorage.get(actor, turn_id) do
      {:ok, %{status: "completed"}} ->
        {:ok, "completed"}

      {:ok, %{status: status}} ->
        if status in Prima.TurnState.open_statuses(),
          do: {:error, :running},
          else: {:ok, "failed"}

      _gone_or_unread ->
        {:ok, "failed"}
    end
  end

  # A turn is no execution: its events name the occurrence and no execution.
  defp said_ended(instance, schedule, occurrence, "completed") do
    ctx = context_of(instance, schedule)

    :telemetry.execute(
      [:cyfr, :schedules, :completed],
      %{system_time: System.system_time(), duration_ms: 0},
      %{
        request_id: nil,
        schedule_id: schedule.id,
        kind: schedule.kind,
        occurrence_id: occurrence.id,
        reference: schedule.resolved_reference,
        execution_id: nil,
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        user_id: ctx.user_id
      }
    )
  end

  defp said_ended(instance, schedule, occurrence, "failed") do
    reason =
      case CronSchedule.get(Prima.Actor.in_athanor(instance, schedule.athanor_id), schedule.id) do
        {:ok, %{last_error: said}} when is_binary(said) -> said
        _unread -> "turn_failed"
      end

    emit_schedule_failed(schedule, context_of(instance, schedule), reason, occurrence)
  end

  defp record_outcome(instance, %{occurrence: occurrence} = finished, read_before, output) do
    actor = Prima.Actor.in_athanor(instance, occurrence.athanor_id)

    record =
      Prima.OutboxRecord.schedule_outcome(%{
        occurrence: bound_read(occurrence, read_before, finished.schedule),
        schedule: finished.schedule,
        keep: keep_outcome(finished.schedule.metadata),
        output: output
      })

    # A record already there is this finish's own: the occurrence moves
    # once, so a second finish never reaches here.
    case Arca.Outbox.put!(actor, record) do
      :ok -> :ok
      {:error, :exists} -> :ok
    end
  end

  # The run's read is bound when the schedule row's `updated_at` at the
  # finish equals the stored value read before the run, and is otherwise
  # `absent`, which only creates the note or replaces this schedule's own
  # earlier outcome, so an unread note at a changed destination is a
  # conflict. The limit: a schedule edited during its run, or overlapping
  # runs of one that allows them, deliver as a conflict even where the run
  # read the very note it would update.
  defp bound_read(occurrence, %{updated_at: %DateTime{} = before}, %{
         updated_at: %DateTime{} = now
       }) do
    if DateTime.compare(before, now) == :eq,
      do: occurrence,
      else: %{occurrence | note_revision_read: nil}
  end

  # An end answered `:stale` found the occurrence another opening's now,
  # or already ended; one refused `:not_owner` found this opening's lease
  # taken over. One line says so, and the answer is handed on.
  defp logged_stale({:error, :not_owner} = lost, occurrence) do
    Logger.warning(
      "[Opus.Schedules.Scheduler] occurrence #{occurrence.id} of #{occurrence.schedule_id} " <>
        "not ended: this opening no longer holds the lease — nothing more written"
    )

    lost
  end

  defp logged_stale({:error, :stale} = stale, occurrence) do
    Logger.warning(
      "[Opus.Schedules.Scheduler] occurrence #{occurrence.id} of #{occurrence.schedule_id} " <>
        "is stale: another opening holds it now, or it was already ended — nothing more written"
    )

    stale
  end

  defp logged_stale(answer, _occurrence), do: answer

  # An end that moved no row: the occurrence is another opening's now
  # (`:stale`), or this opening's lease is gone (`:not_owner`). Nothing more
  # is written, recorded or announced after either.
  defp refused?({:error, reason}) when reason in [:stale, :not_owner], do: true
  defp refused?(_answer), do: false

  # The run task's end when it leaves its claimed occurrence to recovery:
  # the exit reason tells the scheduler (`handle_info({:DOWN, …})`) to ask
  # for the pass that reaches it. A `{:shutdown, _}` exit is not a failed
  # run (`failed_run?/1`), so the runner is not taken for dead.
  @spec left_to_recovery() :: no_return()
  defp left_to_recovery, do: exit({:shutdown, :left_to_recovery})

  # A task whose own end of its occurrence did not happen leaves it open,
  # and ends left to recovery once it has done the rest. Ended, or another
  # opening's now (`:stale`), it ends as it would.
  defp left_to_recovery_unless_ended({:ok, _ended}), do: :ok
  defp left_to_recovery_unless_ended({:error, :stale}), do: :ok
  defp left_to_recovery_unless_ended(_not_ended), do: left_to_recovery()

  defp fired_meta(schedule, occurrence, ctx, fired) do
    %{
      request_id: fired.request_id,
      schedule_id: schedule.id,
      kind: schedule.kind,
      occurrence_id: occurrence.id,
      reference: fired.reference,
      execution_id: fired.execution_id,
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id
    }
  end

  # The runner died without answering: the occurrence it held ends as
  # what the row says — never invoked, or started under the execution this
  # opening minted — while it is still this opening's, with its schedule's
  # summary read from that execution's row (`end_occurrence/7`). Answers
  # the settlement, so a settlement that did not happen leaves the
  # occurrence open (`left_open_unless_ended/2`).
  defp runner_died(schedule_id, task, reason) do
    Logger.warning(
      "[Opus.Schedules.Scheduler] schedule #{schedule_id} execution failed: " <>
        Prima.LogFilter.inspect_reason(reason)
    )

    end_occurrence(
      task.ctx.instance,
      %{id: task.occurrence_id, athanor_id: task.athanor_id, schedule_id: schedule_id},
      claimant(task.ctx.instance),
      task.execution_id,
      :dead,
      Sanctum.Refusals.render(reason)
    )
  end

  # An occurrence of `instance`'s one ending. The occurrence ends —
  # `state`, or `:dead` for a runner that died
  # (`Arca.ScheduleOccurrences.settle_dead/5`) —
  # and its schedule's summary is written in the same transaction (the
  # end's `also:`, after the owner's own `opts[:also]`), so both are
  # written or neither, and an end whose summary cannot be written leaves
  # the occurrence open for the next recovery pass. The summary is read
  # there from the outcome the run's row stores (`summary/3`); `reason` is
  # the caller's, for a run that never started or a result refused after
  # its run. `run` is the occurrence's run: an execution's id, an Aqua
  # line's `{:turn, turn_id}`, or nil for none. The schedule is announced
  # once both committed.
  defp end_occurrence(instance, occurrence, claimed_by, run, state, reason, opts \\ [])

  # No opening holds the lease: nothing is ended, as for an opening that
  # lost it.
  defp end_occurrence(_instance, _occurrence, :none, _run, _state, _reason, _opts),
    do: {:error, :not_owner}

  defp end_occurrence(instance, occurrence, claimed_by, run, state, reason, opts) do
    actor = Prima.Actor.in_athanor(instance, occurrence.athanor_id)
    own = Keyword.get(opts, :also, fn _finished -> :ok end)
    unreported = unreported_answer(actor, occurrence, run, state)

    also = fn finished ->
      with :ok <- own.(finished),
           :ok <- tell_unreported(instance, finished, unreported),
           do: summary(instance, finished, reason)
    end

    ended =
      case state do
        :dead ->
          ScheduleOccurrences.settle_dead(actor, occurrence.id, claimed_by, run, also: also)

        state ->
          ScheduleOccurrences.finish(actor, occurrence.id, claimed_by, run, state, also: also)
      end
      |> logged_stale(occurrence)

    with {:ok, _ended} <- ended, do: announce_end(actor, occurrence.schedule_id)
    ended
  end

  # A once schedule is removed by its occurrence's end (the summary's
  # write, `Arca.CronSchedule.record_run/4`), which is announced as its
  # removal; any other end as a change. A once schedule the person deleted
  # while its turn ran is announced removed a second time, which a reader
  # takes as the removal it already has.
  defp announce_end(actor, schedule_id) do
    case CronSchedule.get(actor, schedule_id) do
      {:ok, %{once: true, status: "deleted"} = row} -> Changes.removed(actor, row)
      _otherwise -> Changes.changed(actor, schedule_id)
    end
  end

  # The schedule's summary of an occurrence that just ended, inside its
  # end's transaction: a completed run is the last run; anything else is
  # what `said/3` reads from the run's row. A summary refused rolls the
  # end back, and says so to the operator.
  defp summary(instance, %{occurrence: occurrence}, reason) do
    actor = Prima.Actor.in_athanor(instance, occurrence.athanor_id)

    written =
      case said(actor, occurrence, reason) do
        :completed ->
          CronSchedule.record_run(
            actor,
            occurrence.schedule_id,
            occurrence.execution_id,
            occurrence.id
          )

        sentence ->
          CronSchedule.record_error(actor, occurrence.schedule_id, sentence, occurrence.id)
      end

    case written do
      {:ok, _row} ->
        :ok

      {:error, err} = refused ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] occurrence #{occurrence.id} not ended: its schedule's " <>
            "summary could not be written (#{inspect(err)})"
        )

        :telemetry.execute(
          [:cyfr, :schedules, :scheduler, :record_error_failed],
          %{count: 1},
          %{schedule_id: occurrence.schedule_id, error: err}
        )

        refused
    end
  end

  # The completion is announced only after both writes committed — the
  # occurrence closed by THIS finish, its outcome recorded with it, and
  # the run recorded — and only while the generation still holds, checked
  # again immediately before the publish: an opening taken over announces
  # nothing its successor might announce too. The announcement is a
  # wake-up for the outcome's consumers; the record is the fact. A finish that ended no row answered `:stale` and never
  # reaches here, since that closer's is the only word; the `moved > 0`
  # guard is the shape this clause accepts, and anything else, a finish
  # the store could not answer included, publishes nothing.
  defp publish_completion(ctx, completed, {:ok, moved}, generation)
       when is_integer(moved) and moved > 0 do
    %{schedule: schedule} = completed

    if still_ours?(generation) do
      completion = ScheduleCompleted.new(Sanctum.Context.actor(ctx))

      case Cyfr.Bus.broadcast_global(ctx.instance, Cyfr.Bus.schedule_completions(), completion) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Opus.Schedules.Scheduler] completion of #{schedule.id} not announced: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  defp publish_completion(_ctx, _completed, _finished, _generation), do: :ok

  @doc false
  # Whether a schedule keeps its outcome, and under which note name, read
  # from the row's stored metadata (`Prima.OutboxRecord.keep_pair/1`, the
  # one reading of it). Absent, empty, not a map or not valid JSON is a
  # run nobody asked to keep; invalid JSON is said in one line naming the
  # column and its size, never its bytes.
  @spec keep_outcome(term()) :: {boolean(), String.t() | nil}
  def keep_outcome(metadata) do
    case Prima.OutboxRecord.keep_pair(metadata) do
      {:ok, pair} ->
        pair

      {:error, :invalid_json} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] stored metadata is not valid JSON (#{byte_size(metadata)} bytes)"
        )

        {false, nil}
    end
  end

  # What a schedule says of an ended occurrence, read from the outcome its
  # run's row stores, never worded without it: `:completed` for a run that
  # completed; a failure or a cancellation
  # with the reason the row keeps (else the caller's); a completed run whose
  # occurrence then failed (its result refused), with the caller's reason,
  # and one whose occurrence was recovered, as the last run; a run whose
  # end was never reported, which is not known and never called a failure:
  # its row still open, gone or unreadable, or failed with its attempt
  # lapsed (`Opus.Lapse`, or a declared restore), never closed, as a runner
  # that died leaves it whether the lapse or this read comes first; and an
  # occurrence that started no run, with the caller's reason.
  # An Aqua line's occurrence is said from its turn's row the same way.
  defp said(actor, %{turn_id: turn_id, state: state}, reason) when is_binary(turn_id) do
    case Arca.TurnStorage.get(actor, turn_id) do
      {:ok, %{status: "completed"}} when state in ["completed", "uncertain"] ->
        :completed

      {:ok, %{status: "completed"}} ->
        sentence("Last run failed", reason)

      {:ok, %{status: "failed"} = turn} ->
        sentence("Last run failed", kept(turn, reason))

      {:ok, %{status: "cancelled"} = turn} ->
        sentence("Last run was cancelled", kept(turn, reason))

      _open_uncertain_gone_or_unread ->
        @unknown_end
    end
  end

  defp said(_actor, %{execution_id: nil}, reason), do: sentence("Last run did not start", reason)

  defp said(actor, %{execution_id: execution_id, state: state}, reason) do
    case Arca.Execution.get_tenant(actor, execution_id) do
      %{status: "completed"} when state in ["completed", "uncertain"] -> :completed
      %{status: "completed"} -> sentence("Last run failed", reason)
      %{status: "failed"} = row -> failed(actor, execution_id, row, reason)
      %{status: "cancelled"} = row -> sentence("Last run was cancelled", kept(row, reason))
      _open_gone_or_unread -> @unknown_end
    end
  end

  # A failed row whose attempt lapsed was never closed by its run: only a
  # lapse leaves the current attempt `lapsed`; a run's own failure closes it.
  # One whose runner a report says memory ended keeps that cause, recorded
  # on the attempt (`ended_by`), and its effect is not known either.
  defp failed(actor, execution_id, row, reason) do
    case Arca.ExecutionAttempts.current(actor, execution_id) do
      %{state: "lapsed", ended_by: cause} when cause in @memory_ends ->
        Prima.Refusal.message({:memory, "Last run", Map.fetch!(@memory_causes, cause)}) <>
          " Whether it had its effect is not known."

      %{state: "lapsed"} ->
        @unknown_end

      _closed_or_unread ->
        sentence("Last run failed", kept(row, reason))
    end
  end

  defp kept(%{error_message: message}, _reason) when is_binary(message) and message != "",
    do: Sanctum.Refusals.render(message)

  # A turn's row keeps its error as `error`.
  defp kept(%{error: message}, _reason) when is_binary(message) and message != "",
    do: Sanctum.Refusals.render(message)

  defp kept(_row, reason), do: reason

  defp sentence(said, reason) when is_binary(reason) and reason != "", do: said <> ": " <> reason
  defp sentence(said, _none), do: said <> "."

  # A fire skipped before any occurrence was claimed: no run started.
  defp record_error(%Sanctum.Context{} = ctx, schedule_id, reason) do
    actor = Sanctum.Context.actor(ctx)
    said = sentence("Last run did not start", reason)

    case CronSchedule.record_error(actor, schedule_id, said, nil) do
      {:ok, _row} ->
        Changes.changed(actor, schedule_id)

      {:error, err} ->
        Logger.warning(
          "[Opus.Schedules.Scheduler] failed to record_error for #{schedule_id}: #{inspect(err)}"
        )

        :telemetry.execute(
          [:cyfr, :schedules, :scheduler, :record_error_failed],
          %{count: 1},
          %{schedule_id: schedule_id, error: err}
        )
    end
  end

  # A schedule that could not run, or ran and failed: one event the tray
  # bridges into the athanor's badges (`Cyfr.TelemetryBridge`).
  # The row's kind says whose run it was, a schedule's or a feed's; a
  # failure before any occurrence was claimed names none.
  # What a fire's failed run is told with: a run that closed its row failed
  # is told with the sentence and class the row keeps, as `runs.changes`
  # tells it (`Opus.Providers.Feed`), so one stop reads as one cause on both
  # streams; an admission refused before any row was written is its own
  # reason.
  defp run_refusal(ctx, execution_id, reason) do
    case Opus.Record.get(ctx, execution_id) do
      {:ok, %Opus.Record{status: :failed, error: error, error_class: class}}
      when is_binary(error) ->
        Cyfr.Bus.Execution.error(error, class)

      _no_failed_row ->
        reason
    end
  end

  defp emit_schedule_failed(schedule, ctx, reason, occurrence \\ nil, execution_id \\ nil) do
    :telemetry.execute([:cyfr, :schedules, :failed], %{count: 1}, %{
      schedule_id: schedule.id,
      kind: schedule.kind,
      occurrence_id: occurrence && occurrence.id,
      scheduled_for: occurrence && occurrence.scheduled_for,
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id,
      execution_id: execution_id,
      reason: reason
    })
  end

  # A fire acts as the person the row names (the schedule's maker, or the
  # person who bound the feed) in the athanor the row is in, so its run is
  # attributed to them, its questions asked of them, and charged to that
  # athanor.
  defp context_of(instance, schedule),
    do: Sanctum.Context.for_scheduled(instance, schedule.user_id, athanor_id: schedule.athanor_id)

  # ---------------------------------------------------------------------------
  # Timers
  # ---------------------------------------------------------------------------

  # A retry after a failure waits 30 s plus a little noise, so schedules
  # that failed together do not fire together.
  defp retry_later(instance, schedule_id, state) do
    delay_ms = @recheck_ms + jitter_ms(@recheck_ms)
    arm(schedule_id, {:fire, instance, schedule_id}, delay_ms, :retry, state)
  end

  defp recheck_later(instance, schedule_id, state) do
    delay_ms = @recheck_ms + jitter_ms(@recheck_ms)
    arm(schedule_id, {:fire, instance, schedule_id}, delay_ms, :retry, state)
  end

  # One timer per schedule of each CYFR, keyed by both, beside what it was
  # armed for: the row's cursor, `{:derived, time}` for a row with none
  # (the time derived from its expression), or `:retry` for
  # a timer that reads the row again when it fires; and the opening its
  # message names. Only the CYFR's live opening arms: an ended opening's
  # work (a run that ends after the reopen, a writer's late cast) arms
  # nothing, and its timer would fire nothing.
  defp arm(schedule_id, {_kind, instance, schedule_id} = message, delay_ms, armed_for, state) do
    if Cyfr.Instances.live?(instance) do
      state = cancel_timer(instance, schedule_id, state)
      timer_ref = Process.send_after(self(), message, delay_ms)
      timers = Map.put(state.timers, {instance.id, schedule_id}, {timer_ref, armed_for, instance})
      %{state | timers: timers}
    else
      state
    end
  end

  # Up to a tenth of the delay, capped at 30 s: schedules that share a
  # minute boundary spread instead of landing on the same tick. The cap is
  # part of the missed bound (`missed_bound_ms/0`), so a jittered timer
  # never fires a missed time.
  defp jitter_ms(delay_ms) do
    case min(@max_jitter_ms, div(delay_ms, 10)) do
      spread when spread > 0 -> :rand.uniform(spread)
      _ -> 0
    end
  end

  # The occurrence is the opening's: its claimant is the activation that
  # holds `instance`'s lease, read at each claim and end, never once at
  # this process's start, since the scheduler lives across openings. An
  # ended opening's occurrences are a successor's to take; `:none` before
  # any opening and after one ends.
  @spec claimant(Prima.Instance.t()) :: String.t() | :none
  defp claimant(instance) do
    case Arca.ControlPlane.owner(instance) do
      {:ok, activation} -> activation
      :none -> :none
    end
  end

  # The timer for the row's cursor. A cursor in the past fires at once;
  # one beyond the longest timer is looked at again later.
  defp schedule_timer(instance, schedule_id, state) do
    state = cancel_timer(instance, schedule_id, state)

    case CronSchedule.get_for_daemon(instance, schedule_id) do
      {:error, :database_error} ->
        retry_later(instance, schedule_id, state)

      {:ok, %{status: "active", next_run_at: %DateTime{} = next_run}} ->
        delay_ms = max(DateTime.diff(next_run, DateTime.utc_now(), :millisecond), 0)

        if delay_ms > @max_timer_ms,
          do: arm(schedule_id, {:recheck, instance, schedule_id}, @max_timer_ms, next_run, state),
          else:
            arm(
              schedule_id,
              {:fire, instance, schedule_id},
              delay_ms + jitter_ms(delay_ms),
              next_run,
              state
            )

      # A one-time schedule with no cursor fired already, and waits only for
      # that occurrence's end to remove it: nothing of it is due again.
      {:ok, %{status: "active", once: true}} ->
        state

      {:ok, %{status: "active"} = schedule} ->
        # No cursor: one is derived from the expression, or the schedule
        # is orphaned until an update touches it — counted where
        # operators look. The timer keeps the time it derived, which a
        # close stores as the row's cursor (`flush/1`).
        case compute_next_run(schedule.cron_expression) do
          {:ok, next_run} ->
            delay_ms = max(DateTime.diff(next_run, DateTime.utc_now(), :millisecond), 0)
            message = {:fire, instance, schedule_id}
            arm(schedule_id, message, delay_ms + jitter_ms(delay_ms), {:derived, next_run}, state)

          {:error, reason} ->
            Logger.warning("[Opus.Schedules.Scheduler] cannot schedule #{schedule_id}: #{reason}")

            timer_failed(schedule_id, reason)
            state
        end

      _ ->
        state
    end
  rescue
    e in @db_errors ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] schedule_timer #{schedule_id} failed (#{Exception.message(e)}), retrying in 30s"
      )

      timer_failed(schedule_id, Exception.message(e))
      retry_later(instance, schedule_id, state)
  catch
    :exit, reason ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] schedule_timer #{schedule_id} exited (#{Prima.LogFilter.inspect_reason(reason)}), retrying in 30s"
      )

      retry_later(instance, schedule_id, state)
  end

  defp timer_failed(schedule_id, reason) do
    :telemetry.execute([:cyfr, :schedules, :scheduler, :timer_failed], %{count: 1}, %{
      schedule_id: schedule_id,
      reason: reason
    })
  end

  # The CYFR's timer of the schedule, cancelled by the opening that armed
  # it or by the CYFR's live opening: an ended opening never cancels the
  # timer a later one armed.
  defp cancel_timer(%Prima.Instance{id: cyfr} = instance, schedule_id, state) do
    case Map.get(state.timers, {cyfr, schedule_id}) do
      {timer_ref, _armed_for, armed_by} ->
        if Prima.Instance.same?(armed_by, instance) or Cyfr.Instances.live?(instance) do
          Process.cancel_timer(timer_ref)
          %{state | timers: Map.delete(state.timers, {cyfr, schedule_id})}
        else
          state
        end

      nil ->
        state
    end
  end

  # The times this opening's timers derived for rows that held no cursor
  # (`schedule_timer/3`), by schedule id.
  defp derived_cursors(state, %Prima.Instance{id: cyfr} = instance) do
    for {{^cyfr, id}, {_ref, {:derived, at}, armed_by}} <- state.timers,
        Prima.Instance.same?(armed_by, instance),
        into: %{},
        do: {id, at}
  end

  # Each active recurring row of `instance` with no cursor gets one: the
  # time its timer stands for, `derived`, or else the expression's next.
  defp store_cursors(instance, derived) do
    cursor_of = fn %{id: id, cron_expression: expression} ->
      with :error <- Map.fetch(derived, id),
           {:error, _none} <- compute_next_run(expression),
           do: :none
    end

    case CronSchedule.store_missing_cursors(instance, cursor_of) do
      {:ok, _stored} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in @db_errors ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] storing the schedules' cursors failed: #{Exception.message(e)}"
      )

      {:error, :database_error}
  catch
    :exit, reason ->
      Logger.warning(
        "[Opus.Schedules.Scheduler] storing the schedules' cursors exited: #{Prima.LogFilter.inspect_reason(reason)}"
      )

      {:error, :database_error}
  end

  # The end of `instance`'s opening: the timers it armed are cancelled, and
  # its CYFR's sightings forgotten unless a later opening of the CYFR is
  # open, whose sightings they may be by now. A sighting names no opening,
  # and a later one counts an earlier one's as its own: the same lapse on
  # the same clock.
  defp closed(state, %Prima.Instance{id: cyfr} = instance) do
    {armed, timers} =
      Map.split_with(state.timers, fn {{of, _id}, {_ref, _armed_for, armed_by}} ->
        of == cyfr and Prima.Instance.same?(armed_by, instance)
      end)

    Enum.each(armed, fn {_key, {ref, _armed_for, _armed_by}} -> Process.cancel_timer(ref) end)

    later? =
      Enum.any?(
        Cyfr.Instances.open_instances(),
        &(&1.id == cyfr and not Prima.Instance.same?(&1, instance))
      )

    seen =
      if later?,
        do: state.lapsed_seen,
        else: Map.reject(state.lapsed_seen, &match?({{^cyfr, _id}, _at}, &1))

    %{state | timers: timers, lapsed_seen: seen}
  end

  defp compute_next_run(cron_expression) do
    case Cron.parse(cron_expression) do
      {:ok, parsed} -> Cron.next_run(parsed, DateTime.utc_now())
      error -> error
    end
  end

  defp decode_json(nil), do: {:ok, %{}}
  defp decode_json(""), do: {:ok, %{}}

  defp decode_json(json) when is_binary(json) do
    case Prima.Json.decode(json) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end

  # A feed is a row of kind `feed`: it fires as a schedule does, and
  # announces no schedule update and no completion.
  defp feed?(%{kind: "feed"}), do: true
  defp feed?(_schedule), do: false

  # A write moved what a schedule's row shows: the row is announced as it
  # reads now (`Opus.Schedules.Changes`). A feed's row announces nothing.
  defp announce(%{kind: "feed"}, _ctx), do: :ok
  defp announce(%{id: id}, ctx), do: Changes.changed(Sanctum.Context.actor(ctx), id)
end
