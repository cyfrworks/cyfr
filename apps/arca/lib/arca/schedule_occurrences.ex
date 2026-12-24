# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ScheduleOccurrences do
  @moduledoc """
  Row-plane storage for a schedule's occurrences
  (`Arca.Schemas.ScheduleOccurrence`).

  An occurrence is taken once: `claim/4` advances the schedule's cursor
  and inserts the occurrence row in one transaction, so of two claimants
  firing the same due time one holds the row and the other is told
  `:held`. A schedule whose `concurrency` is `forbid` is
  not claimed while another of its occurrences is still open
  (`:overlapping`). Every occurrence, whatever its schedule's kind, is
  claimed only under the server's live slot, checked in the same
  transaction (`:not_owner` otherwise). The run's admission moves the
  occurrence to `started` inside its own transaction (`start!/4`, from
  `Arca.Execution.admit/3` for a reagent's fire), and only for the opening
  that claims it: a claimant whose claim a recoverer took over
  (`recover/4`) starts nothing, so only the recoverer's re-run runs. A
  `claimed` occurrence is one nothing ever invoked, and the run's end
  closes it (`finish/6`).

  ## The run

  An occurrence's run is a reagent's execution, named by its id, or the
  turn an Aqua line's fire started, named `{:turn, turn_id}` (`t:run/0`):
  the start, the end and the end of a dead runner's each name the run
  they act for, and match it against the column of its kind.

  An occurrence is ended only by the claimant that holds it, for the
  execution it intends to end, and only under the server's live slot:
  `finish/6` and `settle_dead/5` each check the slot inside their locking
  transaction (`Arca.CronSchedule.slot_fence/1`) and then
  compare-and-set the claimant and the execution, in the one transaction
  that writes the terminal state and what follows from it. A server whose
  slot a successor took over ends nothing and records nothing, however
  its cached standing reads (`:not_owner`); one whose occurrence a
  successor recovered and started ends nothing of the successor's
  (`:stale`).

  ## Its end, and who set the schedule

  An end that is for whoever set the schedule waits on its occurrence
  (`handover`), written with the end (`awaits!/3`), and this row is the
  outbox record of `ARCHITECTURE.md` §4.3: the module of who set it reads
  what waits (`waiting_for_agents/1`, `waiting_for_person/3`), hands it over
  in its own way, and takes it once (`handed!/2`, `take/3`), or says for
  good why it could not (`refused/3`). An app takes nothing: its schedule's
  end stands as handed from the start, for the app to read whenever it opens
  (`of_app/3`). What the run answered is the run's
  (`Arca.ExecutionPayloads`); nothing here copies it. Of one schedule at
  most one end waits, the newest, one was handed last and one was refused.

  `claimed_by` names the OPENING that took the occurrence, its activation
  (`Arca.ControlPlane.owner/1`): an occurrence is held while its claimant
  holds the lease (`Arca.ControlPlane.live_member?/2`), and the next
  opening of the same CYFR is another activation, whose recovery may take
  the ended opening's work. Whether the occurrence
  is due, and when it was claimed, are decided on DATABASE time
  (`Arca.ServerMetaStorage.now!/0`).

  Every function that names an athanor takes the `Prima.Actor` first and
  matches it in its head; an actor whose athanor is nil or the empty
  string is refused before any query, as `{:error, :no_athanor}` from an
  entry point and as a raise from `start!/4`, which runs inside
  admission's transaction. `claim/4` takes the schedule it advances and
  `recoverable/2` is the daemon's read across every athanor, each on the
  file of the CYFR it takes first (a `t:Prima.Instance.t/0`). Every row a
  function here answers is a plain map (`Arca.Data`).
  """

  import Ecto.Query, only: [dynamic: 2, from: 2, select: 3, where: 3]

  alias Arca.Repo.Errors
  alias Arca.Schemas.{CronSchedule, ScheduleOccurrence}

  @open ["claimed", "started"]
  @terminal ["completed", "failed", "uncertain"]

  @open_turns Prima.TurnState.open_statuses()

  @aqua_line CronSchedule.aqua_line()
  @person Prima.Question.Caller.encode(:person)

  # How many of its schedules' answers an app is handed as it opens.
  @app_ends 100

  @typedoc "An occurrence's run: a reagent's execution id, or the turn a line's fire started."
  @type run :: String.t() | {:turn, String.t()}

  @doc "Every state an occurrence can be in: the open two and the terminal three."
  @spec states() :: [String.t()]
  def states, do: @open ++ @terminal

  @doc "The states of an occurrence still to be run or running."
  def open_states, do: @open

  @doc """
  Take the occurrence `schedule.next_run_at` names, on `instance`'s file,
  for the opening
  `claimant` (its activation), and move the cursor past it: `{:ok, occurrence}` when this
  call won it, `:skipped` when the due time was missed and the schedule
  declares `skip` (the cursor moved on, nothing fired), `:held` when it
  was not due or another claimant advanced the cursor first,
  `:overlapping` when the schedule forbids concurrency and an occurrence
  of it is still open.

  `schedule` is read for its `id`, its `athanor_id` and the
  `next_run_at` the caller saw, which is the cursor the write compares
  against; everything else the claim decides on, concurrency and the
  missed-run policy and episode included, is read from the row as it
  stands in the claim's transaction. Due is decided on the database's
  clock.

  `cadence` carries what the claim cannot know of the schedule's
  expression: `next_after`, the first time the expression names strictly
  after a given instant (`{:ok, time}`, anything else when there is
  none), and `missed_bound_ms`, how late a due time may be claimed and
  still be an ordinary one: the larger of the scheduler's jitter and the
  slot lease, so neither a timer that fires a few seconds late nor a
  successor taking over a slot is downtime.

  A `once` schedule's due time fires however late it is, under either
  policy, and the cursor clears: nothing of it is due again, and the
  write that records that occurrence's end removes the row
  (`Arca.CronSchedule.record_run/3`): the occurrence records that it was
  claimed as a once fire (`once`).

  A due time older than the bound at claim was missed. Under `skip` it
  does not fire: the cursor moves to the first time the bound does not
  call missed, and the claim answers `:skipped`. Under `catch_up` it
  opens an episode: `catch_up_until` is set to the horizon (every time at
  or before it was missed when the episode opened) and `catch_up_left`
  to the limit; each claim then fires the cursor's time, decrements
  `catch_up_left` and moves the cursor to the next time while some are
  left and the next is within the horizon. Otherwise the episode closes:
  the cursor moves to the first time the bound does not call missed, and
  both columns clear. The episode lives in those columns, so a restart or
  a takeover resumes it from the row. A due time within the bound fires
  under either policy, and the cursor moves to the next time after it.
  The cursor only ever moves forward from the time it fired, so the
  claim's own walk never names a time twice; a cursor some other write
  set to a time that already fired (a clock set back) is moved past it
  with nothing fired and answered `:held`, and the unique
  `(schedule_id, scheduled_for)` stands behind both.

  Every row, a schedule's and a feed's alike, is claimed only under the
  server's live slot, and only for its owner: the slot is checked inside
  the claim's locking transaction before the cursor moves, and
  `claimant` must be its owner (`Arca.ControlPlane.claimant!/2`), so a
  server that lost its slot, even while it waited for the transaction's
  write lock, and a claimant of another opening are answered
  `{:error, :not_owner}` with the cursor unmoved and no occurrence
  written.
  """
  @type cadence :: %{
          required(:next_after) => (DateTime.t() -> {:ok, DateTime.t()} | term()),
          required(:missed_bound_ms) => non_neg_integer()
        }

  @spec claim(Prima.Instance.t(), map(), String.t(), cadence()) ::
          {:ok, map()}
          | :skipped
          | :held
          | :overlapping
          | {:error, :not_owner | :database_error | :instance_closed}
  def claim(%Prima.Instance{}, %{next_run_at: nil}, _claimant, _cadence), do: :held

  def claim(
        %Prima.Instance{} = instance,
        %{id: id, next_run_at: %DateTime{} = due_for} = schedule,
        claimant,
        %{next_after: next_after, missed_bound_ms: bound_ms}
      )
      when is_binary(id) and is_binary(claimant) and is_function(next_after, 1) and
             is_integer(bound_ms) and bound_ms >= 0 do
    with :ok <- Arca.ControlPlane.claimable(instance) do
      athanor_id = Map.fetch!(schedule, :athanor_id)

      Errors.on_file(instance, "ScheduleOccurrences.claim", fn ->
        now = Arca.ServerMetaStorage.now!()

        Arca.Repo.locking_transaction(fn ->
          # The slot is checked once the transaction holds the write lock,
          # so a server whose slot was taken over while it waited for the
          # lock moves nothing.
          lock_schedule(athanor_id, id)

          # The claimant is the owner of the slot verified here, or the
          # claim is refused: a scheduler that read an ended opening's
          # activation before a reopening claims nothing for it.
          claimant = Arca.ControlPlane.claimant!(instance, claimant)

          row = due_row(athanor_id, id, due_for, now) || Arca.Repo.rollback(:held)
          horizon = DateTime.add(now, -bound_ms, :millisecond)

          case advance(row, due_for, horizon, next_after) do
            {:skip, cursor} ->
              move_cursor(athanor_id, id, cursor)
              :skipped

            {:fire, cursor} ->
              cond do
                # A cursor naming a time that already fired (a clock set
                # back behind a write that computed it) moves past it and
                # fires nothing: each time is fired once.
                fired?(athanor_id, id, due_for) ->
                  move_cursor(athanor_id, id, cursor)
                  :fired

                # Due and won, but another occurrence of the schedule is
                # still open: the cursor and the episode stay where they
                # were, and the occurrence waits.
                row.concurrency == "forbid" and open?(athanor_id, id) ->
                  Arca.Repo.rollback(:overlapping)

                true ->
                  move_cursor(athanor_id, id, cursor)
                  actor = Prima.Actor.in_athanor(instance, athanor_id)
                  insert_occurrence(actor, id, due_for, row.once, claimant, now)
              end

            :none ->
              # The expression names no later time: nothing is claimed
              # rather than an occurrence nothing can advance past.
              Arca.Repo.rollback(:held)
          end
        end)
        |> case do
          {:ok, :skipped} -> :skipped
          {:ok, :fired} -> :held
          {:ok, row} -> {:ok, row}
          {:error, :held} -> :held
          {:error, :overlapping} -> :overlapping
          {:error, other} -> {:error, other}
        end
      end)
      |> Arca.Data.project()
    end
  end

  # The row, read only while it is active, its cursor is the one the
  # caller saw and that cursor is due on the database's clock.
  # arca:db-raise-ok inside the claim transaction
  defp due_row(athanor_id, id, due_for, now) do
    Arca.Repo.one(
      from(s in CronSchedule,
        where: s.id == ^id and s.athanor_id == ^athanor_id,
        where: s.status == "active" and s.next_run_at == ^due_for and s.next_run_at <= ^now,
        select:
          map(s, [
            :once,
            :concurrency,
            :missed_runs,
            :catch_up_limit,
            :catch_up_until,
            :catch_up_left
          ])
      )
    )
  end

  # What the claim does with the due time and where the cursor goes, as
  # `{:fire | :skip, cursor}` with the episode columns the cursor carries,
  # or `:none` when the expression names no later time.
  defp advance(%{once: true}, _due_for, _horizon, _next_after),
    do: {:fire, episode(nil, nil, 0)}

  defp advance(%{catch_up_left: left, catch_up_until: until}, due_for, horizon, next_after)
       when left > 0 do
    # An open episode: the cursor's time is one of its missed times.
    walk(due_for, left - 1, until, horizon, next_after)
  end

  defp advance(row, due_for, horizon, next_after) do
    cond do
      DateTime.compare(due_for, horizon) != :lt ->
        # Within the bound: an ordinary occurrence, whatever the policy.
        with {:ok, next} <- next_time(next_after, due_for), do: {:fire, episode(next, nil, 0)}

      row.missed_runs == "catch_up" ->
        walk(due_for, row.catch_up_limit - 1, horizon, horizon, next_after)

      true ->
        with {:ok, next} <- next_time(next_after, horizon), do: {:skip, episode(next, nil, 0)}
    end
  end

  # Fire `due_for` and keep the episode open on the next missed time while
  # some are left to fire and the next is within its horizon; otherwise
  # close it on the first time the bound does not call missed, and never
  # on one at or before `due_for`: a database clock set back since the episode
  # opened puts the horizon behind the cursor, and the cursor still moves
  # forward.
  defp walk(due_for, left, until, horizon, next_after) do
    with {:ok, next} <- next_time(next_after, due_for) do
      if left > 0 and DateTime.compare(next, until) != :gt do
        {:fire, episode(next, until, left)}
      else
        with {:ok, resumed} <- next_time(next_after, horizon),
             do: {:fire, episode(max_time(resumed, next), nil, 0)}
      end
    end
  end

  defp episode(next_run_at, until, left),
    do: [next_run_at: next_run_at, catch_up_until: until, catch_up_left: left]

  # The expression's next time strictly after `instant`, never at or
  # before it, so the cursor only moves forward.
  defp next_time(next_after, instant) do
    case next_after.(instant) do
      {:ok, %DateTime{} = next} ->
        if DateTime.compare(next, instant) == :gt, do: {:ok, next}, else: :none

      _none ->
        :none
    end
  end

  defp max_time(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  # arca:db-raise-ok inside the claim transaction
  defp move_cursor(athanor_id, id, cursor) do
    from(s in CronSchedule, where: s.id == ^id and s.athanor_id == ^athanor_id)
    |> Arca.Repo.update_all(set: cursor)
    |> case do
      {1, _} -> :ok
      {_moved, _} -> Arca.Repo.rollback(:held)
    end
  end

  # The occurrence the claim won. A time already taken (the unique
  # `(schedule_id, scheduled_for)`) is another claim's, and this one is
  # held: the transaction rolls back with the cursor unmoved.
  # arca:db-raise-ok inside the claim transaction
  defp insert_occurrence(%Prima.Actor{} = actor, id, due_for, once, claimant, now) do
    %ScheduleOccurrence{}
    |> ScheduleOccurrence.changeset(%{
      id: Prima.UUID7.generate_id("occ"),
      athanor_id: actor.athanor_id,
      schedule_id: id,
      scheduled_for: due_for,
      once: once,
      state: "claimed",
      claimed_by: claimant,
      claimed_at: now
    })
    |> Arca.Repo.insert()
    |> case do
      {:ok, row} ->
        # What the schedule's person answered for its next run alone.
        :ok = Arca.Questions.one_run!(actor, id, row.id)
        row

      {:error, _changeset} ->
        Arca.Repo.rollback(:held)
    end
  end

  @doc """
  Move a `claimed` occurrence to `started` for its `run` (`t:run/0`),
  counting the attempt, only while `claimed_by` (the admitting opening) is its
  claimant: the state and the claimant are checked in the one guarded
  statement that moves it, and nothing else is read: an occurrence's own
  state is the one answer to whether it may start. Answers the rows
  moved: 0 when the occurrence is not claimed (a pause or a delete of its
  schedule ended it, `end_unstarted!/2`, or it ended otherwise), or is
  claimed by another opening since a recoverer took it over, so the
  admission it runs inside rolls back.
  """
  @spec start!(Prima.Actor.t(), String.t(), String.t(), run()) :: non_neg_integer()
  # arca:db-raise-ok inside the admission transaction
  def start!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        occurrence_id,
        claimed_by,
        run
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(claimed_by) do
    Errors.bound!(actor)

    {count, _} =
      from(o in ScheduleOccurrence,
        where: o.athanor_id == ^athanor_id and o.id == ^occurrence_id and o.state == "claimed",
        where: o.claimed_by == ^claimed_by
      )
      |> Arca.Repo.update_all(set: [state: "started"] ++ run_column(run), inc: [attempts: 1])

    count
  end

  def start!(%Prima.Actor{}, _occurrence_id, _claimed_by, _run),
    do: Arca.QueryHelpers.no_athanor!("Arca.ScheduleOccurrences.start!/4")

  @doc """
  End every occurrence of the schedule `schedule_id` still `claimed`,
  `failed`, on the database's clock, and answer the times they were due
  for: a pause or a delete of the schedule does this inside its own
  write's transaction (`Arca.CronSchedule.update/4`, `soft_delete/2`).
  An occurrence already started is left to its run. Its admission's one
  conditional write (`start!/4`) and this end each move the occurrence
  only from `claimed`, so exactly one of them does, and a fire its person
  stopped never starts.
  """
  @spec end_unstarted!(Prima.Actor.t(), String.t()) :: [DateTime.t()]
  # arca:db-raise-ok inside the caller's transaction
  def end_unstarted!(%Prima.Actor{athanor_id: athanor_id} = actor, schedule_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(schedule_id) do
    Errors.bound!(actor)

    {_ended, ended} =
      from(o in ScheduleOccurrence,
        where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id,
        where: o.state == "claimed",
        select: {o.id, o.scheduled_for}
      )
      |> Arca.Repo.update_all(set: [state: "failed", ended_at: Arca.ServerMetaStorage.now!()])

    for {id, due} <- ended do
      :ok = Arca.Questions.run_over!(actor, schedule_id, id)
      due
    end
  end

  def end_unstarted!(%Prima.Actor{}, _schedule_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.ScheduleOccurrences.end_unstarted!/2")

  @doc """
  End an open occurrence as `completed`, `failed` or `uncertain`, only
  while it is still the one `claimed_by` holds for `run` (`t:run/0`): one
  statement, matching the occurrence's athanor and id, an open state, its
  claimant, and either that run or, still `claimed`, none at all. `run`
  nil matches only an occurrence never started.

  `also:` (optional) is the higher owner's closure (`ARCHITECTURE.md`
  §4.4), run in the same transaction once the statement moved the row,
  and handed the occurrence as it now stands. It writes what follows from
  the end (`Arca.CronSchedule.record_run/3`), so both land together or
  not at all. It answers `:ok`, or `{:error, reason}`, which
  rolls the finish back and is answered as it is; any other answer
  raises `ArgumentError`, which rolls it back too.

  The server's slot is checked (`Arca.CronSchedule.slot_fence/0`) in the
  locking transaction that moves the row and runs the closure, so a
  server whose slot was taken over, even while it waited for the
  transaction's write lock, moves nothing and records nothing:
  `{:error, :not_owner}`.

  Answers `{:ok, 1}`, or `{:error, :stale}` when nothing matched: the
  occurrence was ended already, or another claimant or run holds it
  now, and nothing moved.
  """
  @spec finish(
          Prima.Actor.t(),
          String.t(),
          String.t() | nil,
          run() | nil,
          String.t(),
          keyword()
        ) ::
          {:ok, 1}
          | {:error,
             :stale | :not_owner | :no_athanor | :database_error | :instance_closed | term()}
  def finish(actor, occurrence_id, claimed_by, run, state, opts \\ [])

  def finish(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        occurrence_id,
        claimed_by,
        run,
        state,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and state in @terminal and
             (is_binary(claimed_by) or is_nil(claimed_by)) and is_list(opts) do
    query =
      athanor_id
      |> open_held_by(occurrence_id, claimed_by)
      |> where_run(run)

    also = Keyword.get(opts, :also)

    Errors.on_file(actor, "ScheduleOccurrences.finish", fn ->
      ending(actor.instance, athanor_id, occurrence_id, fn ->
        with {:ok, 1} <- ended(query, state),
             :ok <- ran(also, actor, occurrence_id) do
          {:ok, 1}
        end
      end)
    end)
  end

  def finish(%Prima.Actor{}, _occurrence_id, _claimed_by, _run, _state, _opts),
    do: {:error, :no_athanor}

  # An occurrence's end (`finish/6`, `settle_dead/5`): one locking
  # transaction that checks the server's slot
  # (`Arca.CronSchedule.slot_fence/1`) and only then runs `write`, whose
  # `{:ok, value}` commits and whose `{:error, reason}` rolls the
  # transaction back (`Arca.Repo.committed/1`). The write lock is held
  # before the slot is read, so a server whose slot was taken over while
  # it waited for the lock writes nothing, and a takeover that starts
  # after the check waits for the end to commit.
  # arca:db-raise-ok inside the caller's rescue
  defp ending(instance, athanor_id, occurrence_id, write) do
    Arca.Repo.locking_transaction(fn ->
      lock_occurrence(athanor_id, occurrence_id)

      with {:error, reason} <- Arca.CronSchedule.slot_fence(instance),
           do: Arca.Repo.rollback(reason)

      write.() |> Arca.Repo.committed()
    end)
  end

  # The occurrence's schedule's row, then the occurrence's.
  # arca:db-raise-ok inside the end's transaction
  defp lock_occurrence(athanor_id, occurrence_id) do
    occurrence =
      from(o in ScheduleOccurrence, where: o.athanor_id == ^athanor_id and o.id == ^occurrence_id)

    with schedule_id when is_binary(schedule_id) <-
           Arca.Repo.one(from(o in occurrence, select: o.schedule_id)),
         do: lock_schedule(athanor_id, schedule_id)

    from(o in occurrence, select: o.id)
    |> Arca.Repo.one()
  end

  # What follows an occurrence's end, once its row moved: the answers its
  # person gave for that run alone go, and the owner's closure, if the end
  # carries one, runs, handed the occurrence as the transaction reads it.
  # arca:db-raise-ok inside the finish's transaction
  defp ran(also, %Prima.Actor{athanor_id: athanor_id} = actor, occurrence_id) do
    occurrence =
      ScheduleOccurrence
      |> Arca.Repo.get_by!(athanor_id: athanor_id, id: occurrence_id)
      |> Arca.Data.project()

    :ok = Arca.Questions.run_over!(actor, occurrence.schedule_id, occurrence_id)
    if also, do: also_ran(also.(occurrence)), else: :ok
  end

  defp also_ran(:ok), do: :ok
  defp also_ran({:error, _reason} = refusal), do: refusal

  defp also_ran(other) do
    raise ArgumentError,
          "an also: closure answers :ok or {:error, reason}, got " <>
            Prima.LoggerContext.shape(other)
  end

  @doc """
  End an occurrence whose runner died, only while `claimed_by` still
  holds it: one never invoked (`claimed`, with no run) `failed`, one
  started under `run` (`t:run/0`) `uncertain`, since the run may have had
  its effect. Each is a statement guarded on the occurrence's state,
  claimant and run, made under the server's slot as
  `finish/6`'s is (`{:error, :not_owner}` for a server whose slot was
  taken over, with nothing moved).

  `also:` is `finish/6`'s: the owner's closure, run in the same
  transaction once the row moved, handed the occurrence, its
  refusal rolling the end back.

  Answers the state written, or `{:error, :stale}` when neither matched:
  the occurrence was ended already, or another claimant or run holds it
  now, and nothing moved.
  """
  @spec settle_dead(Prima.Actor.t(), String.t(), String.t() | nil, run() | nil, keyword()) ::
          {:ok, String.t()}
          | {:error,
             :stale | :not_owner | :no_athanor | :database_error | :instance_closed | term()}
  def settle_dead(actor, occurrence_id, claimed_by, run, opts \\ [])

  def settle_dead(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        occurrence_id,
        claimed_by,
        run,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and
             (is_binary(claimed_by) or is_nil(claimed_by)) and is_list(opts) do
    also = Keyword.get(opts, :also)

    Errors.on_file(actor, "ScheduleOccurrences.settle_dead", fn ->
      ending(actor.instance, athanor_id, occurrence_id, fn ->
        never_invoked =
          athanor_id
          |> open_held_by(occurrence_id, claimed_by)
          |> where_run(nil)
          |> ended("failed")

        settled =
          case {never_invoked, run} do
            {{:ok, 1}, _run} ->
              {:ok, "failed"}

            {{:error, :stale}, nil} ->
              {:error, :stale}

            {{:error, :stale}, run} ->
              started_uncertain(athanor_id, occurrence_id, claimed_by, run)
          end

        with {:ok, state} <- settled,
             :ok <- ran(also, actor, occurrence_id),
             do: {:ok, state}
      end)
    end)
  end

  def settle_dead(%Prima.Actor{}, _occurrence_id, _claimed_by, _run, _opts),
    do: {:error, :no_athanor}

  # A started occurrence whose runner died, ended `uncertain` only while
  # it is still `claimed_by`'s under `run`.
  # arca:db-raise-ok inside the caller's rescue
  defp started_uncertain(athanor_id, occurrence_id, claimed_by, run) do
    from(o in open_held_by(athanor_id, occurrence_id, claimed_by), where: o.state == "started")
    |> of_run(run)
    |> ended("uncertain")
    |> case do
      {:ok, 1} -> {:ok, "uncertain"}
      stale -> stale
    end
  end

  # The open occurrence, by athanor and id, while `claimed_by` holds it.
  # A claimant read as nil matches only a row that names none.
  defp open_held_by(athanor_id, occurrence_id, nil) do
    from(o in ScheduleOccurrence,
      where: o.athanor_id == ^athanor_id and o.id == ^occurrence_id and o.state in ^@open,
      where: is_nil(o.claimed_by)
    )
  end

  defp open_held_by(athanor_id, occurrence_id, claimed_by) do
    from(o in ScheduleOccurrence,
      where: o.athanor_id == ^athanor_id and o.id == ^occurrence_id and o.state in ^@open,
      where: o.claimed_by == ^claimed_by
    )
  end

  # The run the caller intends to end, or the occurrence still `claimed`
  # with none; nil names only the second.
  defp where_run(query, nil),
    do:
      from(o in query,
        where: o.state == "claimed" and is_nil(o.execution_id) and is_nil(o.turn_id)
      )

  defp where_run(query, execution_id) when is_binary(execution_id) do
    from(o in query,
      where:
        o.execution_id == ^execution_id or
          (o.state == "claimed" and is_nil(o.execution_id) and is_nil(o.turn_id))
    )
  end

  defp where_run(query, {:turn, turn_id}) when is_binary(turn_id) do
    from(o in query,
      where:
        o.turn_id == ^turn_id or
          (o.state == "claimed" and is_nil(o.execution_id) and is_nil(o.turn_id))
    )
  end

  # The occurrence `run` names, by the column of its kind.
  defp of_run(query, execution_id) when is_binary(execution_id),
    do: from(o in query, where: o.execution_id == ^execution_id)

  defp of_run(query, {:turn, turn_id}) when is_binary(turn_id),
    do: from(o in query, where: o.turn_id == ^turn_id)

  # The column a start writes for `run`.
  defp run_column(execution_id) when is_binary(execution_id), do: [execution_id: execution_id]
  defp run_column({:turn, turn_id}) when is_binary(turn_id), do: [turn_id: turn_id]

  # The end is dated on the database's clock, as the claim is.
  # arca:db-raise-ok inside the caller's rescue
  defp ended(query, state) do
    case Arca.Repo.update_all(query,
           set: [state: state, ended_at: Arca.ServerMetaStorage.now!()]
         ) do
      {1, _} -> {:ok, 1}
      {0, _} -> {:error, :stale}
    end
  end

  @doc "The occurrence, by id, within the actor's athanor."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" do
    Errors.on_file(actor, "ScheduleOccurrences.get", fn ->
      case Arca.Repo.get_by(ScheduleOccurrence, athanor_id: athanor_id, id: id) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc "The occurrence the run `execution_id` was started for, or `:none`."
  @spec of_execution(Prima.Actor.t(), String.t()) ::
          {:ok, String.t()} | :none | {:error, :no_athanor | :database_error | :instance_closed}
  def of_execution(%Prima.Actor{athanor_id: athanor_id} = actor, execution_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(execution_id) do
    Errors.on_file(actor, "ScheduleOccurrences.of_execution", fn ->
      from(o in ScheduleOccurrence, where: o.athanor_id == ^athanor_id, select: o.id)
      |> of_run(execution_id)
      |> Arca.Repo.one()
      |> then(&if(&1, do: {:ok, &1}, else: :none))
    end)
  end

  def of_execution(%Prima.Actor{}, _execution_id), do: {:error, :no_athanor}

  @doc "The schedule's occurrences within the actor's athanor, newest first."
  @spec list(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def list(actor, schedule_id, opts \\ [])

  def list(%Prima.Actor{athanor_id: athanor_id} = actor, schedule_id, opts)
      when is_binary(athanor_id) and athanor_id != "" do
    Errors.on_file(actor, "ScheduleOccurrences.list", fn ->
      limit = Keyword.get(opts, :limit, 20)

      {:ok,
       Arca.Repo.all(
         from(o in ScheduleOccurrence,
           where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id,
           order_by: [desc: o.scheduled_for],
           limit: ^limit
         )
       )}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, _schedule_id, _opts), do: {:error, :no_athanor}

  @doc """
  The athanor's `limit:` newest occurrences of rows of kind `schedule`,
  newest due time first (the id breaks a tie), a feed's never among them.
  Read only while this server still holds its slot (`Arca.Repo.owned/3`),
  so a server that lost it answers `:not_owner` rather than what its
  store last held.
  """
  @spec recent(Prima.Actor.t(), keyword()) ::
          {:ok, [map()]}
          | {:error, :no_athanor | :not_owner | :database_error | :instance_closed}
  def recent(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" do
    limit = Keyword.fetch!(opts, :limit)

    Arca.Repo.owned(actor.instance, "ScheduleOccurrences.recent", fn ->
      {:ok,
       Arca.Repo.all(
         from(o in ScheduleOccurrence,
           join: s in CronSchedule,
           on: s.id == o.schedule_id and s.athanor_id == o.athanor_id,
           where: o.athanor_id == ^athanor_id and s.athanor_id == ^athanor_id,
           where: s.kind == "schedule",
           order_by: [desc: o.scheduled_for, desc: o.id],
           limit: ^limit
         )
       )}
    end)
  end

  def recent(%Prima.Actor{}, _opts), do: {:error, :no_athanor}

  @doc """
  The live schedules (kind `schedule`, not deleted) `user_id` made in the
  actor's athanor that a person has to look at: the latest ended
  occurrence, by due time (the id breaks a tie), is `failed` or
  `uncertain`, or an end of it reached nobody and none was handed over
  since (`refused/3`). A failed end that is handed to the person themself
  (a reagent's schedule they set, not quiet) is their card's to say
  (`waiting_for_person/3`, or its question's) and is not among them. Each is the schedule's `id`
  and `name` and that occurrence's `scheduled_for`, oldest first. An
  occurrence still claimed or started has not ended, so a failing
  schedule running again still reads failing until its run ends.
  `schedule_id:` narrows it to that one schedule. Read only while this
  server holds its slot, as `recent/2` is.
  """
  @spec failing(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [map()]}
          | {:error, :no_athanor | :not_owner | :database_error | :instance_closed}
  def failing(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_list(opts) do
    later =
      from(l in ScheduleOccurrence,
        where:
          l.athanor_id == parent_as(:latest).athanor_id and
            l.schedule_id == parent_as(:latest).schedule_id and l.state in ^@terminal,
        where:
          l.scheduled_for > parent_as(:latest).scheduled_for or
            (l.scheduled_for == parent_as(:latest).scheduled_for and l.id > parent_as(:latest).id),
        select: 1
      )

    refused =
      from(r in ScheduleOccurrence,
        where:
          r.athanor_id == parent_as(:latest).athanor_id and
            r.schedule_id == parent_as(:latest).schedule_id and r.handover == "refused",
        select: 1
      )

    query =
      from(o in ScheduleOccurrence,
        as: :latest,
        join: s in CronSchedule,
        on: s.id == o.schedule_id and s.athanor_id == o.athanor_id,
        where: o.athanor_id == ^athanor_id and s.athanor_id == ^athanor_id,
        where: s.kind == "schedule" and s.status != "deleted" and s.user_id == ^user_id,
        where: o.state in ^@terminal and not exists(later),
        where:
          exists(refused) or
            (o.state in ["failed", "uncertain"] and
               (s.quiet or s.set_by != @person or s.reference == @aqua_line)),
        order_by: [asc: o.scheduled_for, asc: o.id],
        select: %{id: s.id, name: s.name, scheduled_for: o.scheduled_for}
      )

    query =
      case Keyword.fetch(opts, :schedule_id) do
        {:ok, id} when is_binary(id) -> Ecto.Query.where(query, [o], o.schedule_id == ^id)
        :error -> query
      end

    Arca.Repo.owned(actor.instance, "ScheduleOccurrences.failing", fn ->
      {:ok, Arca.Repo.all(query)}
    end)
  end

  def failing(%Prima.Actor{}, _user_id, _opts), do: {:error, :no_athanor}

  # ---- handing an end over ----------------------------------------------------

  @typedoc "What an end came to: the run's kept answer, or why it gave none."
  @type came_to :: :answer | {:failed, String.t()}

  @doc """
  Leave the end of `occurrence` for whoever set its schedule, inside
  the end's own transaction and before the schedule's summary is written.
  Nothing waits of a feed, a line for Aqua (its turn is its answer), a
  quiet or deleted schedule, one an API key set, which nobody hands an
  end to, or a run of another call than the schedule now holds
  (`Arca.Schemas.CronSchedule.runs/1`; one that never started is of the
  call `tried`, where its fire says it). Nor of a run that finished before
  another whose end was here for them first. Nor of a repeat, by a digest
  of the call and what it came to: the end that already waits stays as it
  is while its answer is kept, and one that is what was last handed over
  leaves nothing waiting. Nor, for the person, of a run that stopped at a
  question left on their screens, whose own card says so: only a schedule of
  one time, which that run ends, keeps such an end. Any other takes the place
  of the end that waited.
  An app's schedule keeps its end as `handed` from the start, for the app to
  read, by the same rules.
  """
  @spec awaits!(Prima.Actor.t(), map(), came_to(), {String.t() | nil, String.t() | nil} | nil) ::
          :ok
  # arca:db-raise-ok inside the end's transaction
  def awaits!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %{} = occurrence,
        came_to,
        tried \\ nil
      )
      when is_binary(athanor_id) and athanor_id != "" do
    Errors.bound!(actor)

    schedule =
      Arca.Repo.get_by(CronSchedule, athanor_id: athanor_id, id: occurrence.schedule_id)

    with true <- hands_over?(schedule),
         false <- asked_the_person?(schedule, occurrence.execution_id),
         {:ok, made_with, answer} <- came_to(athanor_id, occurrence.execution_id, came_to),
         runs = CronSchedule.runs(schedule),
         true <- (made_with || tried) in [nil, runs],
         false <- later?(athanor_id, occurrence, dynamic([o], not is_nil(o.answer_digest))) do
      digest = Prima.Digest.sha256(:erlang.term_to_binary({runs, answer}, [:deterministic]))
      of = from(o in ScheduleOccurrence, where: o.athanor_id == ^athanor_id)
      this = from(o in of, where: o.id == ^occurrence.id)
      of = from(o in of, where: o.schedule_id == ^schedule.id)

      stands =
        from(o in of, where: o.handover in ["waiting", "handed"])
        |> Arca.Repo.all()
        |> Map.new(&{&1.handover, &1})

      Arca.Repo.update_all(this, set: [answer_digest: digest])

      place = if CronSchedule.apps?(schedule), do: "handed", else: "waiting"
      {stood, others} = Map.pop(stands, place)

      unless match?(%{answer_digest: ^digest}, stood) and readable?(stood) do
        from(o in of, where: o.handover == ^place)
        |> Arca.Repo.update_all(set: [handover: nil])

        unless match?(%{answer_digest: ^digest}, others["handed"]) do
          said = with {:failed, sentence} <- came_to, do: sentence, else: (_ -> nil)
          Arca.Repo.update_all(this, set: [handover: place, said: said])
        end
      end
    end

    :ok
  end

  @doc false
  # Whether another end of `occurrence`'s schedule, written before its own,
  # is of a run that finished after its run did.
  @spec late?(Prima.Actor.t(), map()) :: boolean()
  # arca:db-raise-ok inside the end's transaction
  def late?(%Prima.Actor{athanor_id: athanor_id} = actor, %{} = occurrence)
      when is_binary(athanor_id) and athanor_id != "" do
    Errors.bound!(actor)
    later?(athanor_id, occurrence, true)
  end

  # Whether an ended occurrence of `occurrence`'s schedule that is `such` is
  # of a run that finished after its run did, as each run's or turn's own row
  # says, or the occurrence's for one that has none.
  # arca:db-raise-ok inside the end's transaction
  defp later?(athanor_id, %{id: id, schedule_id: schedule_id}, such) do
    ended =
      from(o in ScheduleOccurrence,
        left_join: e in Arca.Schemas.Execution,
        on: e.id == o.execution_id and e.athanor_id == o.athanor_id,
        left_join: t in Arca.Schemas.Turn,
        on: t.id == o.turn_id and t.athanor_id == o.athanor_id,
        where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id
      )

    finished =
      Arca.Repo.one(
        from([o, e, t] in ended,
          where: o.id == ^id,
          select: type(coalesce(e.completed_at, coalesce(t.ended_at, o.ended_at)), o.ended_at)
        )
      )

    # An occurrence ends after its run, so its own time is asked first.
    Arca.Repo.exists?(
      from([o, e, t] in ended,
        where: o.id != ^id and o.ended_at > ^finished,
        where:
          coalesce(e.completed_at, coalesce(t.ended_at, o.ended_at)) > type(^finished, o.ended_at),
        where: ^such
      )
    )
  end

  # arca:db-raise-ok inside the end's transaction
  defp readable?(%{said: said}) when is_binary(said), do: true

  defp readable?(%{athanor_id: athanor_id, execution_id: run}),
    do: Arca.Repo.exists?(result(athanor_id, run))

  defp result(athanor_id, run) do
    from(p in Arca.Schemas.ExecutionPayload,
      where: p.athanor_id == ^athanor_id and p.execution_id == ^run and p.kind == "result"
    )
  end

  defp hands_over?(%CronSchedule{kind: "schedule", quiet: false, status: status} = schedule)
       when status != "deleted",
       do: schedule.reference != @aqua_line and not match?("key:" <> _id, schedule.set_by)

  defp hands_over?(_none), do: false

  # Whether the run stopped at a question its person has, or had, the card of.
  # arca:db-raise-ok inside the end's transaction
  defp asked_the_person?(%CronSchedule{set_by: @person, once: false} = schedule, run)
       when is_binary(run) do
    Arca.Repo.exists?(
      from(q in Arca.Schemas.Question,
        join: e in Arca.Schemas.Execution,
        on: e.id == q.root_execution_id and e.athanor_id == q.athanor_id,
        where: q.athanor_id == ^schedule.athanor_id and q.root_execution_id == ^run,
        where: q.user_id == ^schedule.user_id and q.state in ["left", "allowed", "denied"],
        where: e.status == "failed" and e.error_class == "confirmation_required"
      )
    )
  end

  defp asked_the_person?(_schedule, _run), do: false

  # The call a run was made with, none for a run that never started or
  # whose row is gone, and what it came to: the digest its kept answer is
  # stored under, or the sentence that says why there is none.
  # arca:db-raise-ok inside the end's transaction
  defp came_to(athanor_id, execution_id, came_to) do
    made_with =
      if execution_id,
        do:
          Arca.Repo.one(
            from(e in Arca.Schemas.Execution,
              where: e.id == ^execution_id and e.athanor_id == ^athanor_id,
              select: {e.reference, e.input_hash}
            )
          )

    case came_to do
      {:failed, sentence} ->
        {:ok, made_with, {:failed, sentence}}

      :answer ->
        from(p in result(athanor_id, execution_id),
          order_by: [desc: p.inserted_at],
          limit: 1,
          select: p.digest
        )
        |> Arca.Repo.one()
        |> then(&if(&1, do: {:ok, made_with, {:answer, &1}}, else: :none))
    end
  end

  @doc """
  The ends waiting on `instance`'s file for the agent that set their
  schedule, oldest first, paused schedules' included: the occurrence's
  `id`, `execution_id` and `said` (why the run gave no answer, none when it
  gave one), with its schedule's `schedule_id`, `athanor_id`, `user_id`,
  `name`, `maker`, `thread_id` and `beside`.
  """
  @spec waiting_for_agents(Prima.Instance.t()) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok an opening's consumer reads what waits across every
  # athanor, and acts on each under the actor its own row names.
  def waiting_for_agents(%Prima.Instance{} = instance) do
    Errors.on_file(instance, "ScheduleOccurrences.waiting_for_agents", fn ->
      {:ok,
       waiting()
       |> where([_o, s], like(s.set_by, "agent:%"))
       |> select([o, s], %{
         id: o.id,
         execution_id: o.execution_id,
         said: o.said,
         schedule_id: s.id,
         athanor_id: s.athanor_id,
         user_id: s.user_id,
         name: s.name,
         maker: s.maker,
         thread_id: s.thread_id,
         beside: s.beside
       })
       |> Arca.Repo.all()}
    end)
  end

  @doc """
  The ends waiting in the actor's athanor for the person `user_id`, of the
  schedules they set themself, oldest first: the occurrence's `id`,
  `execution_id`, `said` (as `waiting_for_agents/1` answers it),
  `scheduled_for` and `ended_at`, with its schedule's `schedule_id` and
  `name`. `schedule_id:` narrows it to one schedule. Read only while this
  server holds its slot, as `recent/2` is.
  """
  @spec waiting_for_person(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [map()]}
          | {:error, :no_athanor | :not_owner | :database_error | :instance_closed}
  def waiting_for_person(actor, user_id, opts \\ [])

  def waiting_for_person(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) do
    query = persons(waiting(), athanor_id, user_id)

    query =
      case Keyword.fetch(opts, :schedule_id) do
        {:ok, id} when is_binary(id) -> where(query, [o], o.schedule_id == ^id)
        :error -> query
      end

    Arca.Repo.owned(actor.instance, "ScheduleOccurrences.waiting_for_person", fn ->
      {:ok, query |> ended_as() |> Arca.Repo.all()}
    end)
  end

  def waiting_for_person(%Prima.Actor{}, _user_id, _opts), do: {:error, :no_athanor}

  @doc """
  The last end of each schedule in the actor's athanor that the app `set_by`
  (`Prima.Question.Caller`'s text) asked for, as `waiting_for_person/3`
  answers one: the newest #{@app_ends}, oldest first, a schedule of one time
  that is removed since among them. `schedule_id:` narrows it to one schedule.
  """
  @spec of_app(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [map()]}
          | {:error, :no_athanor | :not_owner | :database_error | :instance_closed}
  def of_app(actor, set_by, opts \\ [])

  def of_app(%Prima.Actor{athanor_id: athanor_id} = actor, "tincture:" <> _app = set_by, opts)
      when is_binary(athanor_id) and athanor_id != "" do
    query =
      from(o in ScheduleOccurrence,
        join: s in CronSchedule,
        on: s.id == o.schedule_id and s.athanor_id == o.athanor_id,
        where: o.athanor_id == ^athanor_id and s.set_by == ^set_by and o.handover == "handed",
        order_by: [desc: o.ended_at, desc: o.id],
        limit: @app_ends
      )

    query =
      case Keyword.fetch(opts, :schedule_id) do
        {:ok, id} when is_binary(id) -> where(query, [o], o.schedule_id == ^id)
        :error -> query
      end

    Arca.Repo.owned(actor.instance, "ScheduleOccurrences.of_app", fn ->
      {:ok, query |> ended_as() |> Arca.Repo.all() |> Enum.reverse()}
    end)
  end

  def of_app(%Prima.Actor{}, _set_by, _opts), do: {:error, :no_athanor}

  defp ended_as(query) do
    select(query, [o, s], %{
      id: o.id,
      execution_id: o.execution_id,
      said: o.said,
      scheduled_for: o.scheduled_for,
      ended_at: o.ended_at,
      schedule_id: s.id,
      name: s.name
    })
  end

  defp waiting do
    from(o in ScheduleOccurrence,
      join: s in CronSchedule,
      on: s.id == o.schedule_id and s.athanor_id == o.athanor_id,
      where: o.handover == "waiting" and s.status != "deleted",
      order_by: [asc: o.ended_at, asc: o.id]
    )
  end

  defp persons(query, athanor_id, user_id),
    do:
      where(
        query,
        [o, s],
        o.athanor_id == ^athanor_id and s.set_by == @person and s.user_id == ^user_id
      )

  @doc """
  Hold the end `occurrence_id` as handed over, inside the
  transaction that hands it: the one refused before it is dealt with, and a
  schedule of one time that stayed only for this end is removed
  (`Arca.CronSchedule.remove_spent!/2`). Rolls that transaction back, so
  nothing is handed, as `:end_moved` unless the end still waits, and as
  `:not_owner` on a server that lost its slot.
  """
  @spec handed!(Prima.Actor.t(), String.t()) :: :ok
  # arca:db-raise-ok a step inside the caller's transaction; a raise rolls it back.
  def handed!(%Prima.Actor{athanor_id: athanor_id} = actor, occurrence_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(occurrence_id) do
    Errors.bound!(actor)

    with {:error, reason} <- Arca.CronSchedule.slot_fence(actor.instance),
         do: Arca.Repo.rollback(reason)

    schedule_id = settle!(athanor_id, occurrence_id, handover: "handed")
    Arca.CronSchedule.remove_spent!(actor, schedule_id)
  end

  @doc """
  The person `user_id` takes the end `occurrence_id` of a schedule they set
  themself: held as handed (`handed!/2`). Answers its schedule's id, or
  `:not_found` when no such end waits for them.
  """
  @spec take(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, String.t()}
          | {:error, :no_athanor | :not_found | :not_owner | :database_error | :instance_closed}
  def take(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, occurrence_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and
             is_binary(occurrence_id) do
    Arca.Repo.owned(actor.instance, "ScheduleOccurrences.take", fn ->
      waiting()
      |> persons(athanor_id, user_id)
      |> where([o], o.id == ^occurrence_id)
      |> select([o], o.schedule_id)
      |> Arca.Repo.one()
      |> case do
        nil ->
          {:error, :not_found}

        schedule_id ->
          :ok = handed!(actor, occurrence_id)
          {:ok, schedule_id}
      end
    end)
  end

  def take(%Prima.Actor{}, _user_id, _occurrence_id), do: {:error, :no_athanor}

  @doc """
  Record that the end `occurrence_id` reached nobody, for good, and `said`,
  why: it waits no more, and its schedule reads as failing (`failing/3`)
  until another end is handed over or its person deals with it. The next
  run that ends alike has it to hand over again. `:end_moved` when the end
  no longer waits.
  """
  @spec refused(Prima.Actor.t(), String.t(), String.t()) ::
          :ok
          | {:error, :no_athanor | :end_moved | :not_owner | :database_error | :instance_closed}
  def refused(%Prima.Actor{athanor_id: athanor_id} = actor, occurrence_id, said)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(occurrence_id) and
             is_binary(said) do
    Arca.Repo.owned(actor.instance, "ScheduleOccurrences.refused", fn ->
      _schedule_id = settle!(athanor_id, occurrence_id, handover: "refused", said: said)
      {:ok, :refused}
    end)
    |> case do
      {:ok, :refused} -> :ok
      {:error, _reason} = unsaid -> unsaid
    end
  end

  def refused(%Prima.Actor{}, _occurrence_id, _said), do: {:error, :no_athanor}

  # The end that waits, settled as `set` says, and the one that stood so
  # before it, and any refused, let go. Answers the schedule's id.
  # arca:db-raise-ok inside the caller's transaction
  defp settle!(athanor_id, occurrence_id, [{:handover, handover} | _] = set) do
    of = from(o in ScheduleOccurrence, where: o.athanor_id == ^athanor_id)
    waits = from(o in of, where: o.id == ^occurrence_id and o.handover == "waiting")

    case Arca.Repo.one(from(o in waits, select: o.schedule_id)) do
      nil ->
        Arca.Repo.rollback(:end_moved)

      schedule_id ->
        from(o in of,
          where: o.schedule_id == ^schedule_id and o.handover in ^["refused", handover]
        )
        |> Arca.Repo.update_all(set: [handover: nil])

        {1, _rows} = Arca.Repo.update_all(waits, set: set)
        schedule_id
    end
  end

  @doc """
  Why the end of each schedule in `schedule_ids` that reached nobody did not
  (`refused/3`), by the schedule's id, within the actor's athanor.
  """
  @spec refusals(Prima.Actor.t(), [String.t()]) ::
          {:ok, %{String.t() => String.t()}}
          | {:error, :no_athanor | :database_error | :instance_closed}
  def refusals(%Prima.Actor{athanor_id: athanor_id} = actor, schedule_ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(schedule_ids) do
    Errors.on_file(actor, "ScheduleOccurrences.refusals", fn ->
      {:ok,
       from(o in ScheduleOccurrence,
         where: o.athanor_id == ^athanor_id and o.schedule_id in ^schedule_ids,
         where: o.handover == "refused",
         select: {o.schedule_id, o.said}
       )
       |> Arca.Repo.all()
       |> Map.new()}
    end)
  end

  def refusals(%Prima.Actor{}, _schedule_ids), do: {:error, :no_athanor}

  @doc false
  # Let go of what the runs of `schedule` left for who set it: a delete, or
  # an edit that makes it stale, does this in its write's transaction. What an
  # app still reads goes too; what was handed to anyone else stays known, so
  # the same answer is not handed to them again.
  @spec drop!(Prima.Actor.t(), CronSchedule.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def drop!(%Prima.Actor{athanor_id: athanor_id} = actor, %{id: schedule_id} = schedule)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(schedule_id) do
    Errors.bound!(actor)
    read = if CronSchedule.apps?(schedule), do: ["handed"], else: []

    from(o in ScheduleOccurrence,
      where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id,
      where: o.handover in ^["waiting", "refused" | read]
    )
    |> Arca.Repo.update_all(set: [handover: nil])

    :ok
  end

  @doc false
  # Whether an end of `schedule_id` still waits to be handed over or was refused.
  @spec kept?(Prima.Actor.t(), String.t()) :: boolean()
  # arca:db-raise-ok inside the caller's transaction
  def kept?(%Prima.Actor{athanor_id: athanor_id} = actor, schedule_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(schedule_id) do
    Errors.bound!(actor)

    Arca.Repo.exists?(
      from(o in ScheduleOccurrence,
        where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id,
        where: o.handover in ["waiting", "refused"]
      )
    )
  end

  @doc """
  What a server may take over on `instance`'s file: the occurrences
  claimed and never invoked
  (their run's start never happened, so they run once), and the started
  ones whose run has ended or was swept while the occurrence stayed open
  (the run's outcome is unknown here: uncertain): an execution that is no
  longer open, or a turn that is terminal.

  A started occurrence is answered by whose it is. One whose claimant does
  not hold the lease has no task left to end it, and is `lapsed`, to be
  ended now. One whose claimant holds it is `lapsed_live`: a run closes
  its execution before its task ends the occurrence, so the caller gives
  that task its grace, timed on the caller's own clock
  (`Opus.Schedules.Scheduler`), and no server's wall clock is read
  here. Whether a run ended is its status alone, or its row being gone;
  when it ended is never compared.

  An occurrence is ABANDONED, and only then recoverable, when its
  `claimed_by` is not the lease's live owner
  (`Arca.ControlPlane.live_owners/1`, read here as one statement against
  `leases`) or it was claimed before `claimed_before` — the caller's
  clock less twice its own tick, so a claimant that is alive but has
  stopped making progress is still reached.

  The liveness test is a subquery over the live row rather than a
  round trip per row: every occurrence is judged against one instant of
  database time.
  All three reads seek the occurrences' `(state, claimed_at)` index, so a pass
  reads the open occurrences and never the kept history.
  """
  @spec recoverable(Prima.Instance.t(), DateTime.t()) ::
          {:ok, %{never_invoked: [map()], lapsed: [map()], lapsed_live: [map()]}}
          | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok the daemon's read spans every athanor; each row is
  # acted on under its own schedule's actor.
  def recoverable(%Prima.Instance{} = instance, %DateTime{} = claimed_before) do
    Errors.on_file(instance, "ScheduleOccurrences.recoverable", fn ->
      live = Arca.ControlPlane.live_owners(Arca.ServerMetaStorage.now!())
      abandoned = abandoned(claimed_before, live)

      never_invoked = Arca.Repo.all(from(o in abandoned, where: o.state == "claimed"))

      ended =
        from(o in abandoned,
          left_join: e in Arca.Schemas.Execution,
          on: e.id == o.execution_id and e.athanor_id == o.athanor_id,
          left_join: t in Arca.Schemas.Turn,
          on: t.id == o.turn_id and t.athanor_id == o.athanor_id,
          where: o.state == "started",
          where:
            (not is_nil(o.turn_id) and (is_nil(t.id) or t.status not in ^@open_turns)) or
              (is_nil(o.turn_id) and
                 (is_nil(e.id) or e.status not in ^Prima.ExecutionState.open_statuses())),
          select: o
        )

      lapsed =
        Arca.Repo.all(
          from(o in ended, where: is_nil(o.claimed_by) or o.claimed_by not in subquery(live))
        )

      lapsed_live =
        Arca.Repo.all(
          from(o in ended, where: not is_nil(o.claimed_by) and o.claimed_by in subquery(live))
        )

      {:ok, %{never_invoked: never_invoked, lapsed: lapsed, lapsed_live: lapsed_live}}
    end)
    |> Arca.Data.project()
  end

  @doc """
  Take an abandoned `claimed` occurrence from `previous` for `claimant`,
  so of two recoverers exactly one re-runs it.

  One statement, naming the occurrence, its state and the claimant it was
  read under: the loser matches nothing and is answered `:held`. The
  claim's clock moves with it, so the winner's re-run is not itself
  abandoned on the next pass.

  `claimant` must be the owner of the server's slot, verified in the same
  locking transaction (`Arca.ControlPlane.claimant!/2`): a server that
  lost its slot, or a claimant of another opening, takes nothing,
  `{:error, :not_owner}`.
  """
  @spec recover(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          :ok | :held | {:error, :not_owner | :no_athanor | :database_error | :instance_closed}
  def recover(%Prima.Actor{athanor_id: athanor_id} = actor, occurrence_id, previous, claimant)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(previous) and
             is_binary(claimant) do
    with :ok <- Arca.ControlPlane.claimable(actor.instance) do
      Errors.on_file(actor, "ScheduleOccurrences.recover", fn ->
        Arca.Repo.locking_transaction(fn ->
          claimant = Arca.ControlPlane.claimant!(actor.instance, claimant)

          from(o in ScheduleOccurrence,
            where: o.athanor_id == ^athanor_id and o.id == ^occurrence_id,
            where: o.state == "claimed" and o.claimed_by == ^previous
          )
          |> Arca.Repo.update_all(
            set: [claimed_by: claimant, claimed_at: Arca.ServerMetaStorage.now!()]
          )
          |> case do
            {1, _} -> :ok
            {0, _} -> :held
          end
        end)
        |> case do
          {:ok, answer} -> answer
          {:error, :not_owner} -> {:error, :not_owner}
        end
      end)
    end
  end

  def recover(%Prima.Actor{}, _occurrence_id, _previous, _claimant), do: {:error, :no_athanor}

  # Occurrences no live opening is holding: the claimant is not the
  # lease's live owner, or the claim is older than the caller's window
  # whoever made it. `claimed_by` is never null for a row `claim/4` wrote;
  # one that is has no claimant to be alive. The query is built here and
  # run by `recoverable/2`, which carries the tenancy marker for it.
  defp abandoned(claimed_before, live) do
    from(o in ScheduleOccurrence,
      where:
        o.claimed_at < ^claimed_before or is_nil(o.claimed_by) or
          o.claimed_by not in subquery(live)
    )
  end

  # arca:db-raise-ok inside the claim's or the end's transaction
  defp lock_schedule(athanor_id, schedule_id) do
    from(s in CronSchedule,
      where: s.id == ^schedule_id and s.athanor_id == ^athanor_id,
      select: s.id
    )
    |> Arca.Repo.one()
  end

  # arca:db-raise-ok inside the claim transaction
  defp fired?(athanor_id, schedule_id, scheduled_for) do
    Arca.Repo.exists?(
      from(o in ScheduleOccurrence,
        where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id,
        where: o.scheduled_for == ^scheduled_for
      )
    )
  end

  # arca:db-raise-ok inside the claim transaction
  defp open?(athanor_id, schedule_id) do
    Arca.Repo.exists?(
      from(o in ScheduleOccurrence,
        where: o.athanor_id == ^athanor_id and o.schedule_id == ^schedule_id and o.state in ^@open
      )
    )
  end
end
