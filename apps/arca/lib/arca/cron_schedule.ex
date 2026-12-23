# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CronSchedule do
  @moduledoc """
  Row-plane storage for an athanor's cron schedules and feeds
  (`Arca.Schemas.CronSchedule`); `user_id` records who created a row
  (attribution), the athanor owns it.

  Uses the `Arca.QueryHelpers` return convention: database failures return
  `{:error, :database_error}`, missing rows return `{:error, :not_found}`,
  and validation returns `{:error, {:validation, %{field => [message]}}}`.
  Every row a function here answers is a plain map (`Arca.Data`); raw
  changesets do not leave the storage layer.

  ## Kinds

  A row is a `schedule` or a `feed`. The scheduler fires both, so
  `active_schedules/1`, `get_for_daemon/2`, `record_run/5` and
  `record_error/4` answer either. `list/2` and `get_by_id_or_name/3` take
  a `kind:` option (nil reads both). A live name is unique per kind, so a feed may share a schedule's name.

  ## Feeds

  A feed's row id is its binding id, and only `create_feed/2` writes one.
  Every feed function takes the actor first and touches that athanor's
  rows alone: another athanor's actor naming a feed id finds nothing and
  changes nothing. Every feed write runs in one locking transaction whose
  first step checks the server's slot (`Arca.ControlPlane.verify_held/1`),
  so a server that lost its slot writes nothing and is answered
  `:not_owner`:

    * `create_feed/2` reads the athanor's row, counts its live feeds and
      inserts, refusing `:feed_cap` at the caller's cap;
    * `claim_feed_seq/2` raises the feed's `feed_fire_seq`, the seq a run
      starts under;
    * `accept_feed_result/5` writes a result only under the slot its
      claimant read, only for a claimed seq, and only when that seq is
      above the accepted one, so an earlier-started result never replaces
      a later one; `check_feed_acceptance/4` answers the same for the
      slot and the seq, writing nothing, so a caller checks both before
      it reads a result;
    * `remove_feed/2` soft-deletes.

  ## Schedules

  `create/2` writes a schedule as `create_feed/2` binds a feed: one
  locking transaction checks the server's slot, reads the athanor's row,
  counts its non-deleted schedules and inserts, refusing `:schedule_cap`
  at the caller's cap. A paused schedule holds its place, so resuming one
  needs no count.

  ## News

  What a waking schedule's reagent found waits on its row (`news`) until
  it is told or dropped, and `last_news` is the last text its person was
  told. A run's end leaves the news (`record_run/5`), whoever sends it
  reads what waits (`waiting_news/1`), and the message that tells it
  moves it to `last_news` in its own transaction (`told!/2`), or a
  refusal for good drops it and says why (`news_refused/4`).

  ## The generic writers

  The generic writers (`update/3`, `record_run/5`, `record_error/4`,
  `news_refused/4`, `soft_delete/2`) read and lock their row tenant-scoped in a transaction
  of their own, and check the server's slot in it after the read
  (`slot_fence/1`), whatever the row's kind: a server that lost its slot
  writes no row, records no run and no error, and is answered
  `:not_owner`.

  `list_feeds/1` and `get_feed/2` read the live feed rows and decode
  nothing.
  """

  import Ecto.Query, except: [update: 2]
  import Arca.QueryHelpers, only: [where_tenant_unless_platform: 2]
  # Every function that names a tenant takes the `Prima.Actor` first and
  # reads a schedule through `get_tenant/2`, whose platform bypass is the
  # shared `where_tenant_unless_platform/2`. A platform-scope actor
  # carries no athanor by design, so these match the actor and leave the
  # refusal to that backstop; `get_for_daemon/2` reads unscoped and says
  # why where it stands. The feed functions are held to the actor's own
  # athanor (`Arca.QueryHelpers.where_tenant/2`), and refuse an actor that
  # names none.

  alias Arca.QueryHelpers
  alias Arca.Repo.Errors
  alias Arca.Schemas.Athanor
  alias Arca.Schemas.CronSchedule, as: Row
  alias Prima.Feed.Binding

  # A schedule's create and every feed write run as `Arca.Repo.owned/3`: one
  # locking transaction whose first step checks the server's slot on the
  # database's clock, so a takeover that committed first refuses it and one
  # that starts later waits for it. A feed's result is accepted, and its
  # acceptance checked, under the slot its claimant read when it claimed
  # the seq (`Arca.Repo.owned/4`).

  @kinds Row.kinds()
  @aqua_line Row.aqua_line()

  @doc "The reference of a schedule that holds a line for Aqua rather than a reagent."
  @spec aqua_line() :: String.t()
  def aqua_line, do: @aqua_line

  @doc "The status vocabulary this table's rows may hold."
  @spec statuses() :: [String.t()]
  def statuses, do: Row.statuses()

  @doc "The kinds a row may be: a schedule, or a feed."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Creates a schedule in the actor's athanor (kind `schedule`) from `attrs`,
  whose `cap` is the most non-deleted schedules the athanor may hold,
  which the caller names (`Opus.Schedules.Provider`), and 0 no ceiling. A
  paused schedule holds its place; a deleted one and a feed hold none.

  One locking transaction checks the server's slot, reads the athanor's
  row, counts its schedules and inserts, so creates racing for the last
  place leave one row in it. Refused with `:schedule_cap` at `cap`,
  `:schedule_turns_by_person` for a line for Aqua or a `wake` unless
  `attrs` say `by_person: true` (`update/4`), `:conflict` when a live or paused
  schedule of the athanor holds the name,
  `:not_owner` on a server that no longer owns its slot, `:not_found` when
  the athanor has no row, `:no_athanor` for an actor that names none,
  `{:validation, errors}` for a malformed field or cap, and
  `:database_error`.
  """
  @spec create(Prima.Actor.t(), map()) ::
          {:ok, map()}
          | {:error,
             :schedule_cap
             | :conflict
             | :not_owner
             | :not_found
             | :no_athanor
             | :database_error
             | :instance_closed
             | {:validation, %{atom() => [String.t()]}}}
  def create(%Prima.Actor{athanor_id: athanor_id} = actor, %{} = attrs)
      when is_binary(athanor_id) and athanor_id != "" do
    with {:ok, row, cap} <- schedule_row(actor, attrs) do
      Arca.Repo.owned(actor.instance, "CronSchedule.create", fn ->
        insert_schedule(actor, row, cap)
      end)
    end
  end

  def create(%Prima.Actor{}, %{}), do: {:error, :no_athanor}

  @doc """
  Updates a live row with tenant-scoped lookup: a deleted row is
  `:not_found`, decided in the write's own locked read, so a write that
  raced a delete changes nothing. Every row, whatever its kind, is
  written only under the server's live slot (`:not_owner` otherwise).

  A write that touches a row's target (`reference`, `resolved_reference`
  or `input`) or its `wake`, where the row as it stands under its lock
  starts turns of Aqua (it holds a line for Aqua, or wakes a thread with a
  reagent's news), or would after the write, is refused
  `:schedule_turns_by_person`
  unless `by_person: true` says the caller is the schedule's person, in a
  signed-in session of their own or a turn of theirs (`turns_target/3`,
  decided by `Opus.Schedules.Provider`): who may write is
  decided against the row being written, never one read before.

  The time of such a row (`cron_expression`, `once`) is held to the same
  rule: it says when those turns may start.

  With `definition:` (the row's `definition/1` as the caller read it), the
  write is refused `:schedule_changed` unless the row under its lock still
  has that definition: a change made since the caller read it is never
  overwritten by one made against what it replaced. `definition: nil` is
  refused as `as_read/2` refuses it; a write that names no `definition:`
  at all (a pause, a resume, a re-resolve) is made against the row as its
  lock holds it.

  With `verify:`, the higher owner's check of the row as the write leaves
  it (`ARCHITECTURE.md` §4.4), answering `:ok` or
  `{:error, {:invalid_argument, said}}`, the write is refused with that
  reason, `said` a sentence for the caller, unless the row it would leave passes:
  asked under the lock, so two writes that each pass on the row they read
  cannot together leave one that does not. It reads only the row it is
  handed.

  A write that pauses the row ends every occurrence of it claimed and not
  yet started, in the same transaction, and records why (`last_error`,
  "Last run did not start: the schedule is paused"), as `soft_delete/2`
  does for a delete: admission starts only a claimed occurrence
  (`Arca.ScheduleOccurrences.start!/4`), so no fire its person stopped
  runs, and a resume revives none. A once row whose fire it ended gets
  that fire's time back as its cursor, so a resume fires it.

  A write that gives the row another reagent or call, or turns its
  waking off, drops the news it had waiting.
  """
  @spec update(Prima.Actor.t(), String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :not_owner
             | :schedule_turns_by_person
             | :schedule_changed
             | {:validation, %{atom() => [String.t()]}}
             | {:invalid_argument, String.t()}
             | :database_error
             | :instance_closed}
  # arca:unscoped-ok the row was read and locked tenant-scoped by `guarded/4`'s locked_tenant/3.
  def update(%Prima.Actor{} = actor, id, attrs, opts \\ []) do
    by_person = Keyword.get(opts, :by_person, false) == true
    read = Keyword.fetch(opts, :definition)
    verify = Keyword.get(opts, :verify, fn _row -> :ok end)

    Errors.on_file(actor, "CronSchedule.update", fn ->
      guarded(actor, id, :live, fn schedule ->
        changeset =
          Row.update_changeset(schedule, Map.put(attrs, :updated_at, DateTime.utc_now()))

        with :ok <- read_against(schedule, read),
             :ok <- turns_target(schedule, attrs, by_person),
             :ok <- verified(changeset, verify),
             {:ok, updated} <- changeset |> Arca.Repo.update() |> mapped_validation() do
          {:ok, stopped(actor, schedule.status, updated)}
        end
      end)
    end)
    |> Arca.Data.project()
  end

  # The row a valid write leaves, as the caller's check reads it; an
  # invalid one is refused by its own validation.
  defp verified(%Ecto.Changeset{valid?: true} = changeset, verify) do
    case verify.(Ecto.Changeset.apply_changes(changeset)) do
      :ok -> :ok
      {:error, {:invalid_argument, said}} = refused when is_binary(said) -> refused
    end
  end

  defp verified(%Ecto.Changeset{}, _verify), do: :ok

  # A row the write just paused or deleted: every occurrence of it claimed
  # and not started ends here, in the write's transaction, saying why on
  # the row; a once row whose one fire ended gets that fire's time back as
  # its cursor. Answers the row as it now stands.
  # arca:db-raise-ok inside the caller's transaction
  defp stopped(%Prima.Actor{} = actor, before, %Row{status: status} = row)
       when status in ["paused", "deleted"] and before != status do
    owner = Prima.Actor.in_athanor(actor.instance, row.athanor_id)

    case Arca.ScheduleOccurrences.end_unstarted!(owner, row.id) do
      [] ->
        row

      due ->
        cursor =
          if row.once and is_nil(row.next_run_at),
            do: [next_run_at: Enum.max(due, DateTime)],
            else: []

        {1, [stopped]} =
          from(s in Row, where: s.id == ^row.id and s.athanor_id == ^row.athanor_id, select: s)
          |> Arca.Repo.update_all(
            set: [last_error: "Last run did not start: the schedule is #{status}"] ++ cursor
          )

        stopped
    end
  end

  defp stopped(_actor, _before, row), do: row

  @doc """
  Whether `name` may name a schedule or a feed, by the rule every insert
  and update holds (`Arca.Schemas.CronSchedule.name_refusal/1`): `:ok`,
  else refused as that write would refuse it, `{:validation, errors}`.
  """
  @spec name_allowed(String.t()) :: :ok | {:error, {:validation, %{name: [String.t()]}}}
  def name_allowed(name) do
    case Row.name_refusal(name) do
      nil -> :ok
      said -> {:error, {:validation, %{name: [said]}}}
    end
  end

  @doc """
  A digest of which schedule a row is and of every field an update may
  write: its id, name, time (and whether it fires once), reference and
  the version it runs, input, the chat it was made beside, whether its
  reagent's news wakes, overlapping runs and missed-run policy. What the
  scheduler records of its fires (the run times and counts, the last
  error) and its status are not part of it, so a fire or a pause between a read and a write
  does not change it; a schedule made again under a deleted one's name
  has another id, so a read of the first never writes the second.
  """
  @spec definition(map()) :: String.t()
  def definition(%{} = row) do
    [
      row.id,
      row.name,
      row.cron_expression,
      Map.get(row, :once, false),
      row.reference,
      row.resolved_reference,
      row.input,
      Map.get(row, :beside),
      Map.get(row, :wake, false),
      row.concurrency,
      row.missed_runs,
      row.catch_up_limit
    ]
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Whether `row` still has the definition a caller read (`definition/1`):
  `:ok`, else `{:error, :schedule_changed}`. A change made from a read
  names what it read, so none is refused `{:invalid_argument, said}`.
  `update/4` asks it under the row's lock, which decides; a caller may
  ask it of a row it read first to refuse sooner.
  """
  @spec as_read(map(), String.t() | nil) ::
          :ok | {:error, :schedule_changed | {:invalid_argument, String.t()}}
  def as_read(_row, nil),
    do:
      {:error,
       {:invalid_argument,
        "An update names the definition it was made against: get or list the schedule " <>
          "and send the definition it answers"}}

  def as_read(%{} = row, read) when is_binary(read) do
    if definition(row) == read, do: :ok, else: {:error, :schedule_changed}
  end

  # A write that names a definition is held to it; one that names none
  # (`update/4`'s pause, resume and re-resolve) is made against the
  # locked row.
  defp read_against(_row, :error), do: :ok
  defp read_against(row, {:ok, read}), do: as_read(row, read)

  @doc "Gets a schedule by ID with tenant-scoped lookup."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  def get(%Prima.Actor{} = actor, id) do
    Errors.on_file(actor, "CronSchedule.get", fn -> get_tenant(actor, id) end)
    |> Arca.Data.project()
  end

  @doc """
  Gets a schedule by ID with tenant-scoped lookup, read only while this
  server holds its slot (`Arca.Repo.owned/3`): a server that lost it
  answers `:not_owner` rather than a row it may no longer speak for.
  """
  @spec get_held(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :not_owner | :database_error | :instance_closed}
  def get_held(%Prima.Actor{} = actor, id),
    do: Arca.Repo.owned(actor.instance, "CronSchedule.get_held", fn -> get_tenant(actor, id) end)

  @doc """
  Gets a schedule by ID (unscoped) from `instance`'s file.

  Reserved for the scheduler daemon, which needs to load schedules
  before a tenant context can be constructed (chicken-and-egg: we need
  the schedule's user_id/athanor_id to build a context).
  """
  @spec get_for_daemon(Prima.Instance.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  # arca:unscoped-ok the daemon reads the row to LEARN the athanor it must
  # build a context from — scoping first would need the answer it is asking for.
  def get_for_daemon(%Prima.Instance{} = instance, id) do
    Errors.on_file(instance, "CronSchedule.get_for_daemon", fn ->
      case Arca.Repo.get(Row, id) do
        nil -> {:error, :not_found}
        schedule -> {:ok, schedule}
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Gets one of the athanor's live rows by either ID or name. `kind:` reads
  one kind, and nil (the default) both. An id names one row whatever its
  kind; a name both a schedule and a feed hold, read with no kind, names
  neither and is `:not_found`, never one of the two picked.
  """
  @spec get_by_id_or_name(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  def get_by_id_or_name(%Prima.Actor{} = actor, id_or_name, opts \\ []) do
    Errors.on_file(actor, "CronSchedule.get_by_id_or_name", fn ->
      # At most three rows match: the one the id names, and one live row
      # of that name per kind.
      from(s in Row,
        where: s.status != "deleted",
        where: s.id == ^id_or_name or s.name == ^id_or_name
      )
      |> where_tenant_unless_platform(actor)
      |> of_kind(Keyword.get(opts, :kind))
      |> Arca.Repo.all()
      |> case do
        [] -> {:error, :not_found}
        [row] -> {:ok, row}
        rows -> by_id(rows, id_or_name)
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Lists the athanor's live rows, newest first (by creation, then id, so
  a page's edge never moves between reads). `kind:` lists one kind and
  nil (the default) both; `limit:` bounds the answer (50), and `:infinity`
  answers every live row; `offset:` passes over that many first (0).
  `order: :next_run` lists instead the active rows that have a next run,
  soonest first (then by id), ordered before the limit and the offset
  apply, so the first is the soonest of all.
  """
  @spec list(Prima.Actor.t(), keyword()) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  def list(actor, opts \\ [])

  def list(%Prima.Actor{} = actor, opts) do
    Errors.on_file(actor, "CronSchedule.list", fn ->
      rows =
        opts
        |> Keyword.get(:order, :made)
        |> listed()
        |> limited(Keyword.get(opts, :limit, 50))
        |> passed_over(Keyword.get(opts, :offset, 0))
        |> where_tenant_unless_platform(actor)
        |> of_kind(Keyword.get(opts, :kind))
        |> Arca.Repo.all()

      {:ok, rows}
    end)
    |> Arca.Data.project()
  end

  @doc """
  Returns all active rows on `instance`'s file, schedules and feeds alike
  (unscoped).

  Unscoped daemon query. The scheduler constructs a context from each
  row's `user_id` and `athanor_id` before executing it.
  """
  @spec active_schedules(Prima.Instance.t()) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok the firing loop walks every athanor by design, then runs
  # each schedule inside a context built from its own row.
  def active_schedules(%Prima.Instance{} = instance) do
    Errors.on_file(instance, "CronSchedule.active_schedules", fn ->
      rows =
        from(s in Row,
          where: s.status == "active",
          order_by: [asc: s.next_run_at]
        )
        |> Arca.Repo.all()

      {:ok, rows}
    end)
    |> Arca.Data.project()
  end

  @doc """
  The earliest cursor (`next_run_at`) of `instance`'s active rows,
  schedules and feeds alike, or nil when no active row holds one: a
  paused or deleted row fires nothing, and a `once` row with no cursor
  has fired. A cursor in the past is answered as it stands: overdue.
  """
  @spec earliest_cursor(Prima.Instance.t()) ::
          {:ok, DateTime.t() | nil} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok a closing CYFR's wake time is the earliest due row of
  # its own file, whichever athanor holds it; nothing of the row leaves.
  def earliest_cursor(%Prima.Instance{} = instance) do
    Errors.on_file(instance, "CronSchedule.earliest_cursor", fn ->
      earliest =
        from(s in Row,
          where: s.status == "active" and not is_nil(s.next_run_at),
          order_by: [asc: s.next_run_at],
          limit: 1,
          select: s.next_run_at
        )
        |> Arca.Repo.one()

      {:ok, earliest}
    end)
  end

  @doc """
  Store a cursor on each active recurring row of `instance`'s file that
  holds none: `cursor_of` answers, for the row's `id` and
  `cron_expression`, the time it is due (`{:ok, time}`), or `:none` for an
  expression that names none, which is left without. A `once` row with no
  cursor has fired, and is left as it is. Each row is written only while
  it is still active, recurring and without a cursor, so a writer that set
  one meanwhile keeps its own. One write of the slot's holder
  (`Arca.Repo.owned/3`): an opening that lost its slot stores nothing and
  is answered `:not_owner`. Answers how many cursors it stored.
  """
  @spec store_missing_cursors(
          Prima.Instance.t(),
          (%{id: String.t(), cron_expression: String.t()} -> {:ok, DateTime.t()} | :none)
        ) ::
          {:ok, non_neg_integer()}
          | {:error, :not_owner | :database_error | :instance_closed}
  # arca:unscoped-ok a closing CYFR stores the cursors of its own file's
  # rows, every athanor's; each write names its row's own athanor.
  def store_missing_cursors(%Prima.Instance{} = instance, cursor_of)
      when is_function(cursor_of, 1) do
    Arca.Repo.owned(instance, "CronSchedule.store_missing_cursors", fn ->
      stored =
        from(s in Row,
          where: s.status == "active" and s.once == false and is_nil(s.next_run_at),
          select: map(s, [:id, :athanor_id, :cron_expression])
        )
        |> Arca.Repo.all()
        |> Enum.count(fn row ->
          case cursor_of.(Map.take(row, [:id, :cron_expression])) do
            {:ok, %DateTime{} = at} -> store_cursor(row, at)
            :none -> false
          end
        end)

      {:ok, stored}
    end)
  end

  # arca:db-raise-ok inside store_missing_cursors/2's transaction
  defp store_cursor(row, at) do
    {stored, _rows} =
      from(s in Row,
        where: s.id == ^row.id and s.athanor_id == ^row.athanor_id,
        where: s.status == "active" and s.once == false and is_nil(s.next_run_at)
      )
      |> Arca.Repo.update_all(set: [next_run_at: at])

    stored == 1
  end

  @doc """
  Records a successful run with tenant-scoped lookup: its run is the last
  one, and the last failure's reason is cleared, but for news told nobody,
  which reads until the schedule tells or is dealt with.

  `news` is what the run found, or nil. It waits to be told, over any
  older one, on a row that wakes, is not deleted and still runs the call
  the run was made with, as the run's own row keeps it (its reference and
  its input's hash); the text last told leaves nothing waiting, and nil
  changes nothing.

  When `occurrence_id` started, was claimed as the schedule's one fire
  and is still its last (no later fire claimed, no time given since: the
  schedule, as it now stands, fires once and awaits nothing else), and no
  news waits, the same write removes it (`spent/3`). Every row, whatever
  its kind, is written only under the server's live slot (`:not_owner`
  otherwise).
  """
  @spec record_run(Prima.Actor.t(), String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :not_owner
             | {:validation, %{atom() => [String.t()]}}
             | :database_error
             | :instance_closed}
  # arca:unscoped-ok the row was read and locked tenant-scoped by `guarded/4`'s locked_tenant/3.
  # Increment atomically; concurrent runs must not overwrite each other’s counts.
  def record_run(%Prima.Actor{} = actor, id, execution_id, occurrence_id \\ nil, news \\ nil) do
    Errors.on_file(actor, "CronSchedule.record_run", fn ->
      guarded(actor, id, fn schedule ->
        now = DateTime.utc_now()
        waiting = waiting(schedule, execution_id, news)

        from(s in Row, where: s.id == ^schedule.id)
        |> Arca.Repo.update_all(
          set:
            [
              last_run_at: now,
              last_execution_id: execution_id,
              last_error: schedule.untold,
              news: waiting,
              updated_at: now
            ] ++ spent(schedule, waiting, occurrence_id),
          inc: [run_count: 1]
        )

        get_tenant(actor, id)
      end)
    end)
    |> Arca.Data.project()
  end

  # The news a row has waiting once `run` found `news`.
  # arca:db-raise-ok inside the caller's transaction
  defp waiting(%{wake: true, status: status} = schedule, run, news)
       when is_binary(news) and status != "deleted" do
    made_with =
      from(e in Arca.Schemas.Execution,
        where: e.id == ^run and e.athanor_id == ^schedule.athanor_id,
        select: {e.reference, e.input_hash}
      )
      |> Arca.Repo.one()

    cond do
      made_with != {schedule.resolved_reference, input_hash(schedule)} -> schedule.news
      news == schedule.last_news -> nil
      true -> news
    end
  end

  defp waiting(schedule, _run, _news), do: schedule.news

  defp input_hash(%{input: input}) do
    with {:ok, call} <- Jason.decode(input), do: Arca.Execution.hash_input(call)
  end

  @doc """
  Records a fire that did not succeed, with tenant-scoped lookup: `said`,
  the sentence a person reads, is kept as the last one's, and the run it
  names is the one `occurrence_id`'s row records, read in the same
  transaction, or none when the fire failed before a run started or had
  no occurrence (nil). A failure so never names an earlier run, and never
  loses its run to a read of its own. A failed run of the occurrence
  claimed as a once schedule's one fire removes it, as `record_run/5`
  says; a fire that never started, or no occurrence, leaves it. Every row, whatever its kind, is
  written only under the server's live slot (`:not_owner` otherwise).
  """
  @spec record_error(Prima.Actor.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :not_owner
             | {:validation, %{atom() => [String.t()]}}
             | :database_error
             | :instance_closed}
  # arca:unscoped-ok the row was read and locked tenant-scoped by `guarded/4`'s locked_tenant/3.
  # Atomic increment, for the reason spelled out at `record_run/5`.
  def record_error(%Prima.Actor{} = actor, id, said, occurrence_id)
      when is_binary(said) and (is_binary(occurrence_id) or is_nil(occurrence_id)) do
    Errors.on_file(actor, "CronSchedule.record_error", fn ->
      guarded(actor, id, fn schedule ->
        from(s in Row, where: s.id == ^schedule.id)
        |> Arca.Repo.update_all(
          set:
            [
              last_error: said,
              last_execution_id: run_of(schedule, occurrence_id),
              updated_at: DateTime.utc_now()
            ] ++ spent(schedule, schedule.news, occurrence_id),
          inc: [error_count: 1]
        )

        get_tenant(actor, id)
      end)
    end)
    |> Arca.Data.project()
  end

  @doc """
  The news waiting on `instance`'s file to be told (the moduledoc's), one
  per schedule, paused ones included: the schedule's `id`, `athanor_id`,
  `user_id`, `name`, `news`, `maker`, `thread_id` and `beside`.
  """
  @spec waiting_news(Prima.Instance.t()) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok an opening's consumer reads what waits across every
  # athanor, and acts on each under the actor its own row names.
  def waiting_news(%Prima.Instance{} = instance) do
    Errors.on_file(instance, "CronSchedule.waiting_news", fn ->
      fields = [:id, :athanor_id, :user_id, :name, :news, :maker, :thread_id, :beside]

      {:ok,
       from(s in Row,
         where: not is_nil(s.news) and s.wake and s.status != "deleted",
         order_by: [asc: s.updated_at, asc: s.id],
         select: map(s, ^fields)
       )
       |> Arca.Repo.all()}
    end)
  end

  @doc """
  Hold `text` as told, inside the caller's transaction, which accepts the
  message that tells it: the schedule `id`'s waiting news becomes its
  `last_news`, why earlier news was told nobody is forgotten, and a
  schedule of one time that waited only for this is removed (`spent/3`).
  Rolls the transaction back, so nothing is sent, as `:news_moved` unless
  that text is still what waits on a row that wakes and is not deleted, and
  as `:not_owner` on a server that lost its slot.
  """
  @spec told!(Prima.Actor.t(), %{schedule_id: String.t(), text: String.t()}) :: :ok
  # arca:db-raise-ok a step inside the acceptance's transaction; a raise rolls it back.
  def told!(%Prima.Actor{athanor_id: athanor_id} = actor, %{schedule_id: id, text: text})
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_binary(text) do
    Errors.bound!(actor)

    with {:error, reason} <- slot_fence(actor.instance), do: Arca.Repo.rollback(reason)

    row = from(s in Row, where: s.id == ^id and s.athanor_id == ^athanor_id)

    case Arca.Repo.one(row) do
      %{news: ^text, wake: true, status: status} = schedule when status != "deleted" ->
        said = if schedule.last_error == schedule.untold, do: nil, else: schedule.last_error

        {1, _rows} =
          Arca.Repo.update_all(row,
            set:
              [last_news: text, news: nil, untold: nil, last_error: said] ++
                spent(schedule, nil, :last)
          )

        :ok

      _moved ->
        Arca.Repo.rollback(:news_moved)
    end
  end

  @doc """
  Records that `text`, the news waiting on the schedule `id`, was told
  nobody, for good, and `said`, why, in one write: nothing waits any more,
  the failure counts and reads until the schedule tells or is dealt with
  (`untold`), and `last_news` stays, so a run that finds the text again
  has it to tell. `:news_moved` when it is no longer what waits.
  """
  @spec news_refused(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()}
          | {:error, :news_moved | :not_found | :not_owner | :database_error | :instance_closed}
  # arca:unscoped-ok the row was read and locked tenant-scoped by `guarded/4`'s locked_tenant/3.
  def news_refused(%Prima.Actor{} = actor, id, text, said)
      when is_binary(text) and is_binary(said) do
    Errors.on_file(actor, "CronSchedule.news_refused", fn ->
      guarded(actor, id, :live, fn
        %{news: ^text} = schedule ->
          from(s in Row, where: s.id == ^schedule.id)
          |> Arca.Repo.update_all(
            set: [news: nil, untold: said, last_error: said, updated_at: DateTime.utc_now()],
            inc: [error_count: 1]
          )

          get_tenant(actor, id)

        _moved ->
          {:error, :news_moved}
      end)
    end)
    |> Arca.Data.project()
  end

  # What an ended occurrence leaves of its schedule: it is removed when
  # the occurrence started (a run was admitted for it, or a turn started
  # for an Aqua line's fire), was claimed as the row's one fire, and is
  # still the row's last: no later fire was claimed and no time given since
  # (the row, under its lock, still fires once with no cursor), and no news
  # waits to be told, whose telling asks this of the last occurrence
  # (`:last`). A recurring occurrence ending after the row was made
  # a wake, a wake's fire ending after it was given a new time or after
  # that time's own fire was claimed, and a fire that never started leave
  # it; so does one a pause ended, which never comes here.
  # arca:db-raise-ok inside the caller's transaction
  defp spent(%{once: true, next_run_at: nil} = schedule, nil, ended) when not is_nil(ended) do
    last =
      from(o in Arca.Schemas.ScheduleOccurrence,
        where: o.athanor_id == ^schedule.athanor_id and o.schedule_id == ^schedule.id,
        order_by: [desc: o.scheduled_for],
        limit: 1
      )
      |> Arca.Repo.one()

    spent? =
      last != nil and last.once and (last.execution_id || last.turn_id) != nil and
        if(ended == :last, do: last.ended_at != nil, else: last.id == ended)

    if spent?, do: [status: "deleted"], else: []
  end

  defp spent(_schedule, _waiting, _ended), do: []

  # The run an occurrence of this schedule records, in its athanor.
  # arca:db-raise-ok inside the caller's transaction
  defp run_of(_schedule, nil), do: nil

  defp run_of(schedule, occurrence_id) do
    from(o in Arca.Schemas.ScheduleOccurrence,
      where: o.athanor_id == ^schedule.athanor_id and o.id == ^occurrence_id,
      where: o.schedule_id == ^schedule.id,
      select: o.execution_id
    )
    |> Arca.Repo.one()
  end

  @doc """
  Soft-deletes a live row with tenant-scoped lookup, and answers the row
  as the delete's own locked read found it, the moment before it was
  deleted. A row already deleted is `:not_found`, decided in that read,
  so of two deletes that race exactly one answers the removed row. The
  delete ends every occurrence of the row claimed and not yet started, in
  its transaction, as a pause does (`update/4`). Every
  row, whatever its kind, is written only under the server's live slot
  (`:not_owner` otherwise).

  `verify:`, a function of the row as that locked read found it, holds
  the delete to a row it answers `:ok` for: a row it refuses is left as
  it is and its refusal answered (`:moved` for a registration re-pointed
  at another component since its caller listed it).
  """
  @spec soft_delete(Prima.Actor.t(), String.t(), [{:verify, (map() -> :ok | {:error, term()})}]) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :moved
             | :not_owner
             | {:validation, %{atom() => [String.t()]}}
             | :database_error
             | :instance_closed}
  def soft_delete(%Prima.Actor{} = actor, id, opts \\ []) do
    verify = Keyword.get(opts, :verify, fn _row -> :ok end)

    Errors.on_file(actor, "CronSchedule.soft_delete", fn ->
      guarded(actor, id, :live, fn schedule ->
        with :ok <- verify.(schedule), do: delete_row(actor, schedule)
      end)
    end)
    |> Arca.Data.project()
  end

  # arca:unscoped-ok the row was read and locked tenant-scoped by `guarded/4`'s locked_tenant/3.
  defp delete_row(actor, schedule) do
    schedule
    |> Row.delete_changeset(DateTime.utc_now())
    |> Arca.Repo.update()
    |> mapped_validation()
    |> case do
      {:ok, deleted} ->
        _ = stopped(actor, schedule.status, deleted)
        {:ok, schedule}

      refused ->
        refused
    end
  end

  # ---- Aqua lines -------------------------------------------------------------

  @doc """
  The occurrences on `instance`'s file `claimed_by` (an opening's
  activation) holds still
  `claimed` of every schedule that holds a line for Aqua
  (`Row.aqua_line/0`), oldest due first: what that opening's turn consumer (`Aqua.ScheduleTurns`) has to
  start or end. Each is the occurrence's `id`, `athanor_id`,
  `schedule_id`, `scheduled_for` and `claimed_by`, with its schedule's
  `user_id`, `name`, `input` (the line), `maker`, `thread_id` and
  `beside`. A
  paused or deleted schedule has none: its pause or delete ended them
  (`update/4`, `soft_delete/2`).

  The claimed row is the record of the fire, written in the claim's own
  transaction (`Arca.ScheduleOccurrences.claim/4`); nothing else records
  it, and only a turn's admission moves it on (to `started`).
  """
  @spec aqua_claims(Prima.Instance.t(), String.t()) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok an opening's consumer reads its own claims across every
  # athanor, and acts on each under the actor its own row names.
  def aqua_claims(%Prima.Instance{} = instance, claimed_by)
      when is_binary(claimed_by) and claimed_by != "" do
    Errors.on_file(instance, "CronSchedule.aqua_claims", fn ->
      rows =
        from(o in Arca.Schemas.ScheduleOccurrence,
          join: s in Row,
          on: s.id == o.schedule_id and s.athanor_id == o.athanor_id,
          where: o.state == "claimed" and o.claimed_by == ^claimed_by,
          where: s.kind == "schedule" and s.reference == ^Row.aqua_line(),
          order_by: [asc: o.scheduled_for, asc: o.id],
          select: %{
            id: o.id,
            athanor_id: o.athanor_id,
            schedule_id: o.schedule_id,
            scheduled_for: o.scheduled_for,
            claimed_by: o.claimed_by,
            user_id: s.user_id,
            name: s.name,
            input: s.input,
            maker: s.maker,
            thread_id: s.thread_id,
            beside: s.beside
          }
        )
        |> Arca.Repo.all()

      {:ok, rows}
    end)
  end

  @doc "A schedule's `beside` for the room a writing turn was asked beside, or none."
  @spec beside(%{String.t() => String.t()} | nil) :: String.t()
  def beside(nil), do: "none"

  def beside(%{"shared_thread_id" => id} = room) when is_binary(id) and id != "",
    do: room |> Map.take(["shared_thread_id", "title"]) |> Jason.encode!()

  @doc """
  The reach a schedule's turn states, read from its `beside`:
  `{:beside, room}`, `:no_chat` for "none", and an error for a row that
  states neither, which fires nothing.
  """
  @spec reach(String.t() | nil) ::
          {:ok, :no_chat | {:beside, map()}} | {:error, :no_cause}
  def reach("none"), do: {:ok, :no_chat}

  def reach(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"shared_thread_id" => id} = room} when is_binary(id) and id != "" ->
        {:ok, {:beside, Map.take(room, ["shared_thread_id", "title"])}}

      _unread ->
        {:error, :no_cause}
    end
  end

  def reach(_none), do: {:error, :no_cause}

  # ---- feeds ------------------------------------------------------------------

  @doc """
  Binds a feed in the actor's athanor: `binding` (a `Prima.Feed.Binding`),
  the pinned version the caller resolved for it (`resolved_reference`), and
  `cap`, the most live feeds the athanor may hold, which the caller names
  (`Opus.Feeds`), and 0 no ceiling.

  The row's id is a new binding id (`Prima.UUID7.generate_id("feed")`). It
  runs `Prima.Feed.input/1` on `Prima.Feed.cron/1`, never overlapping
  itself, and carries the binding's JSON text. Its first occurrence is due
  at once, on the database's clock, and the scheduler's claim advances the
  cursor along the cron from there, as it does any schedule's.

  One locking transaction checks the server's slot, reads the athanor's
  row, counts its live feeds and inserts, so binds racing for the last
  slot leave one row in it. Refused with `:feed_cap` at `cap`, `:conflict`
  for a name a live feed holds, `:not_owner` on a server that no longer
  owns its slot, `:not_found` when the athanor has no row, `:no_athanor`
  for an actor that names none, `{:validation, errors}` for a malformed
  binding or field, and `:database_error`.
  """
  @spec create_feed(Prima.Actor.t(), map()) ::
          {:ok, map()}
          | {:error,
             :feed_cap
             | :conflict
             | :not_owner
             | :not_found
             | :no_athanor
             | :database_error
             | :instance_closed
             | {:validation, %{atom() => [String.t()]}}}
  def create_feed(%Prima.Actor{athanor_id: athanor_id} = actor, %{} = attrs)
      when is_binary(athanor_id) and athanor_id != "" do
    with {:ok, row, cap} <- feed_row(actor, attrs) do
      Arca.Repo.owned(actor.instance, "CronSchedule.create_feed", fn ->
        insert_feed(actor, row, cap)
      end)
    end
  end

  def create_feed(%Prima.Actor{}, %{}), do: {:error, :no_athanor}

  @doc """
  Claims the next seq of the athanor's live feed `binding_id`: raises its
  `feed_fire_seq` and answers it. A result is accepted only for a seq
  claimed here (`accept_feed_result/5`). A schedule's id, a deleted or
  another athanor's feed, or an absent id is `:not_found`, and a server
  that lost its slot `:not_owner`; neither writes anything.
  """
  @spec claim_feed_seq(Prima.Actor.t(), String.t()) ::
          {:ok, pos_integer()}
          | {:error, :not_found | :not_owner | :no_athanor | :database_error | :instance_closed}
  def claim_feed_seq(%Prima.Actor{athanor_id: athanor_id} = actor, binding_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(binding_id) do
    Arca.Repo.owned(actor.instance, "CronSchedule.claim_feed_seq", fn ->
      claim_seq(actor, binding_id)
    end)
  end

  def claim_feed_seq(%Prima.Actor{}, _binding_id), do: {:error, :no_athanor}

  @doc """
  Accepts `result_json`, a result's JSON text, as the athanor's live feed
  `binding_id`'s result for the run that claimed `seq`, under `slot`: the
  server's slot the claimant read when it claimed the seq
  (`Arca.ControlPlane.member_slot/1`), verified live in this write's own
  transaction.

  On the locked row it writes `feed_result`, `feed_result_at` (the
  database's clock) and `feed_result_seq`, only when `seq` was claimed (at
  most `feed_fire_seq`, else `:unclaimed`) and is above the accepted seq
  (else `:stale`). So an earlier-started result never replaces a later
  one, and an unclaimed seq never makes later results stale. A schedule's
  id, a deleted or another athanor's feed, or an absent id is
  `:not_found`, and a lost slot `:not_owner`. Only `{:ok, row}` writes.
  """
  @spec accept_feed_result(
          Prima.Actor.t(),
          String.t(),
          integer(),
          String.t(),
          Arca.ControlPlane.slot() | :none
        ) ::
          {:ok, map()}
          | {:error,
             :stale
             | :unclaimed
             | :not_found
             | :not_owner
             | :no_athanor
             | :database_error
             | :instance_closed}
  def accept_feed_result(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        binding_id,
        seq,
        result_json,
        slot
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(binding_id) and
             is_integer(seq) and is_binary(result_json) and (slot == :none or is_map(slot)) do
    Arca.Repo.owned(actor.instance, "CronSchedule.accept_feed_result", slot, fn ->
      accept_result(actor, binding_id, seq, result_json)
    end)
  end

  def accept_feed_result(%Prima.Actor{}, _binding_id, _seq, _result_json, _slot),
    do: {:error, :no_athanor}

  @doc """
  What `accept_feed_result/5` would answer for `slot` and `seq`, before a
  result is handed to it: `:ok`, or the refusal it would make for the slot
  (`:not_owner`) or the sequence (`:not_found`, `:unclaimed`, `:stale`),
  checked in that order under the same fence and writing nothing. A
  caller checks this before it reads a result's bytes, so a stale owner or
  a stale seq is answered as such, never as a refusal of the result.
  `accept_feed_result/5` checks both again in its own transaction, so
  anything that moves between the two writes nothing.
  """
  @spec check_feed_acceptance(
          Prima.Actor.t(),
          String.t(),
          integer(),
          Arca.ControlPlane.slot() | :none
        ) ::
          :ok
          | {:error,
             :stale
             | :unclaimed
             | :not_found
             | :not_owner
             | :no_athanor
             | :database_error
             | :instance_closed}
  def check_feed_acceptance(%Prima.Actor{athanor_id: athanor_id} = actor, binding_id, seq, slot)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(binding_id) and
             is_integer(seq) and (slot == :none or is_map(slot)) do
    case Arca.Repo.owned(actor.instance, "CronSchedule.check_feed_acceptance", slot, fn ->
           with {:ok, _row} <- acceptable(unlocked_feed(actor, binding_id), seq), do: {:ok, :ok}
         end) do
      {:ok, :ok} -> :ok
      {:error, _reason} = refused -> refused
    end
  end

  def check_feed_acceptance(%Prima.Actor{}, _binding_id, _seq, _slot), do: {:error, :no_athanor}

  @doc """
  Soft-deletes the athanor's live feed `binding_id`, under the server's
  live slot. Its name is free again, and binding it again is a new id. A
  schedule's id, a deleted or another athanor's feed, or an absent id is
  `:not_found`, and a server that lost its slot `:not_owner`; neither
  writes anything.
  """
  @spec remove_feed(Prima.Actor.t(), String.t()) ::
          {:ok, map()}
          | {:error, :not_found | :not_owner | :no_athanor | :database_error | :instance_closed}
  def remove_feed(%Prima.Actor{athanor_id: athanor_id} = actor, binding_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(binding_id) do
    Arca.Repo.owned(actor.instance, "CronSchedule.remove_feed", fn ->
      soft_delete_feed(actor, binding_id)
    end)
  end

  def remove_feed(%Prima.Actor{}, _binding_id), do: {:error, :no_athanor}

  @doc "The athanor's live feeds, by name. Nothing is decoded."
  @spec list_feeds(Prima.Actor.t()) ::
          {:ok, [map()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def list_feeds(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Errors.on_file(actor, "CronSchedule.list_feeds", fn ->
      {:ok, actor |> live_feeds() |> order_by([s], asc: s.name) |> Arca.Repo.all()}
    end)
    |> Arca.Data.project()
  end

  def list_feeds(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc """
  The athanor's live feed `binding_id`, or `:not_found` for a schedule's
  id, a deleted or another athanor's feed, or an absent id. Nothing is
  decoded.
  """
  @spec get_feed(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def get_feed(%Prima.Actor{athanor_id: athanor_id} = actor, binding_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(binding_id) do
    Errors.on_file(actor, "CronSchedule.get_feed", fn ->
      case actor |> live_feeds() |> where([s], s.id == ^binding_id) |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get_feed(%Prima.Actor{}, _binding_id), do: {:error, :no_athanor}

  # The tenant-scoped single-row read every mutation goes through. The
  # platform bypass is the shared `where_tenant_unless_platform/2` — the
  # one spelling the other record readers use, not a hand-rolled fourth.
  defp get_tenant(%Prima.Actor{} = actor, id) do
    from(s in Row, where: s.id == ^id)
    |> where_tenant_unless_platform(actor)
    |> Arca.Repo.one()
    |> case do
      nil -> {:error, :not_found}
      schedule -> {:ok, schedule}
    end
  end

  defp listed(:made),
    do: from(s in Row, where: s.status != "deleted", order_by: [desc: s.created_at, desc: s.id])

  defp listed(:next_run),
    do:
      from(s in Row,
        where: s.status == "active" and not is_nil(s.next_run_at),
        order_by: [asc: s.next_run_at, asc: s.id]
      )

  defp live_only(query, :any), do: query
  defp live_only(query, :live), do: where(query, [s], s.status != "deleted")

  defp limited(query, :infinity), do: query
  defp limited(query, limit) when is_integer(limit) and limit >= 0, do: limit(query, ^limit)

  defp passed_over(query, 0), do: query

  defp passed_over(query, offset) when is_integer(offset) and offset > 0,
    do: offset(query, ^offset)

  defp of_kind(query, nil), do: query
  defp of_kind(query, kind) when kind in @kinds, do: where(query, [s], s.kind == ^kind)

  # Two or three rows match an id-or-name: the id's row is the one meant,
  # and two live rows of one name with no id among them are ambiguous.
  defp by_id(rows, id) do
    case Enum.find(rows, &(&1.id == id)) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  # A raw changeset never escapes the storage layer: validation failures
  # cross as a plain field=>messages map a seam can render with no Ecto
  # knowledge.
  defp mapped_validation({:ok, _} = ok), do: ok

  defp mapped_validation({:error, %Ecto.Changeset{} = changeset}) do
    {:invalid, errors} = Arca.Data.invalid(changeset)
    {:error, {:validation, errors}}
  end

  # ---- schedule internals -----------------------------------------------------

  @targets [:reference, :resolved_reference, :input, :wake, :cron_expression, :once]

  # A turn a schedule starts, by its line for Aqua or by a reagent's news,
  # runs as its person with nobody present: a write that touches what
  # starts one (the row's target, its line or call, whether it wakes and
  # its time), before or after the write, is that person's own
  # act or nothing. `row` is the row as the write's
  # transaction holds it (none for a create).
  defp turns_target(row, attrs, by_person) do
    touches? = Enum.any?(@targets, &Map.has_key?(attrs, &1))

    turns? =
      (row != nil and row.wake) or attrs[:wake] == true or
        Enum.any?(
          [row && row.reference, attrs[:reference], attrs[:resolved_reference]],
          &(&1 == @aqua_line)
        )

    if touches? and turns? and not by_person,
      do: {:error, :schedule_turns_by_person},
      else: :ok
  end

  # The row a create writes, checked before any lock is taken, so a
  # malformed create waits on nothing. The athanor is the actor's, whatever
  # `attrs` names.
  defp schedule_row(actor, attrs) do
    with {:ok, cap} <- schedule_cap(Map.fetch(attrs, :cap)),
         :ok <- turns_target(nil, Map.delete(attrs, :by_person), attrs[:by_person] == true) do
      now = DateTime.utc_now()

      row =
        attrs
        |> Map.drop([:cap, :by_person])
        |> Map.put_new(:id, Prima.UUID7.generate_id("sched"))
        |> Map.put_new(:created_at, now)
        |> Map.put_new(:updated_at, now)

      row = QueryHelpers.stamp_tenant!(actor, row)

      case Row.create_changeset(row) do
        %Ecto.Changeset{valid?: true} -> {:ok, row, cap}
        changeset -> mapped_validation({:error, changeset})
      end
    end
  end

  defp schedule_cap({:ok, cap}), do: feed_cap(cap)
  defp schedule_cap(:error), do: feed_cap(nil)

  # In the create's transaction, whose write lock runs creates in one
  # athanor one at a time: the athanor's row is read before the count.
  # arca:unscoped-ok the row carries the actor's athanor, stamped by schedule_row/2.
  defp insert_schedule(actor, row, cap) do
    with {:ok, _athanor} <- lock_athanor(actor),
         :ok <- below_cap(actor, "schedule", cap) do
      row
      |> Row.create_changeset()
      |> Arca.Repo.insert()
      |> inserted()
    end
  end

  # ---- feed internals ---------------------------------------------------------

  # The row a bind writes, but for the clock's columns, which the insert's
  # own transaction reads. It is checked before any lock is taken, so a
  # malformed bind waits on nothing. The binding is read back from its own
  # JSON, so a hand-built struct its grammar refuses is refused here too.
  defp feed_row(actor, %{binding: binding, resolved_reference: resolved} = attrs) do
    with {:ok, binding} <- feed_binding(binding),
         {:ok, cap} <- feed_cap(Map.get(attrs, :cap)),
         {:ok, input} <- json_text(Prima.Feed.input(binding)),
         {:ok, spec} <- json_text(Binding.to_json(binding)) do
      row =
        QueryHelpers.stamp_tenant!(actor, %{
          id: Prima.UUID7.generate_id("feed"),
          user_id: actor.user_id,
          name: binding.name,
          cron_expression: Prima.Feed.cron(binding),
          reference: binding.reference,
          resolved_reference: resolved,
          input: input,
          concurrency: "forbid",
          feed_spec: spec
        })

      checked = DateTime.utc_now()

      case Row.feed_changeset(
             Map.merge(row, %{next_run_at: checked, created_at: checked, updated_at: checked})
           ) do
        %Ecto.Changeset{valid?: true} -> {:ok, row, cap}
        changeset -> mapped_validation({:error, changeset})
      end
    end
  end

  defp feed_row(_actor, _attrs) do
    {:error, {:validation, %{binding: ["binding and resolved_reference are required"]}}}
  end

  defp feed_binding(%Binding{} = binding) do
    case binding |> Binding.to_json() |> Binding.validate() do
      {:ok, %Binding{}} ->
        {:ok, binding}

      {:error, %{path: path, reason: reason}} ->
        {:error, {:validation, %{binding: ["#{reason} at #{inspect(path)}"]}}}
    end
  rescue
    # `to_json/1` raises, naming no value, on a struct whose actions are no
    # list of actions.
    ArgumentError -> {:error, {:validation, %{binding: ["is not a feed binding"]}}}
  end

  defp feed_binding(_binding),
    do: {:error, {:validation, %{binding: ["is not a feed binding"]}}}

  defp feed_cap(cap) when is_integer(cap) and cap >= 0, do: {:ok, cap}
  defp feed_cap(_cap), do: {:error, {:validation, %{cap: ["must be a non-negative integer"]}}}

  defp json_text(value) do
    case Prima.Json.encode(value) do
      {:ok, text} -> {:ok, text}
      {:error, _} -> {:error, {:validation, %{binding: ["is not JSON"]}}}
    end
  end

  # The fence's one check, inside the caller's locking transaction: the
  # slot still names this server under a standing lease.
  defp held(slot) do
    case Arca.ControlPlane.verify_held(slot) do
      :ok -> :ok
      :lost -> {:error, :not_owner}
    end
  end

  # A generic writer's transaction (`update/3`, `record_run/5`,
  # `record_error/4`, `soft_delete/2`): the row is read and locked
  # tenant-scoped, `:live` reading a row that is not deleted and `:any`
  # any row, then the server's slot is checked, in the same transaction
  # and before anything is written, whatever the row's kind.
  defp guarded(actor, id, rows \\ :any, write) do
    Arca.Repo.locking_transaction(fn ->
      with {:ok, row} <- locked_tenant(actor, id, rows),
           :ok <- slot_fence(actor.instance) do
        write.(row) |> Arca.Repo.committed()
      else
        {:error, reason} -> Arca.Repo.rollback(reason)
      end
    end)
  end

  defp locked_tenant(actor, id, rows) do
    from(s in Row, where: s.id == ^id)
    |> live_only(rows)
    |> where_tenant_unless_platform(actor)
    |> Arca.Repo.one()
    |> case do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  @doc false
  # The fence a write passes when it carries no slot of its own, whatever
  # the kind of the row it writes: the server's slot, read now and
  # verified inside the caller's locking transaction, after the caller's
  # read of its row and before anything is written. The generic writers
  # here and `Arca.ScheduleOccurrences`' ends use it, so a server that
  # lost its slot records no run or error on any row, writes no feed's
  # row and ends no occurrence; a claim names its claimant and is fenced
  # by `Arca.ControlPlane.claimant!/2` instead. `instance` is the CYFR
  # whose file the caller's transaction is on.
  @spec slot_fence(Prima.Instance.t()) :: :ok | {:error, :not_owner}
  def slot_fence(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.bound!(instance)

    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance), do: held(slot)
  end

  # In the bind's transaction, whose write lock runs binds into one
  # athanor one at a time: the athanor's row is read before the count.
  # arca:unscoped-ok the row carries the actor's athanor, stamped by feed_row/2.
  defp insert_feed(actor, row, cap) do
    with {:ok, _athanor} <- lock_athanor(actor),
         :ok <- below_cap(actor, "feed", cap) do
      now = Arca.ServerMetaStorage.now!()

      row
      |> Map.merge(%{next_run_at: now, created_at: now, updated_at: now})
      |> Row.feed_changeset()
      |> Arca.Repo.insert()
      |> inserted()
    end
  end

  # The athanor's row, read as `Arca.SecurityTransitions` reads one.
  defp lock_athanor(%Prima.Actor{athanor_id: athanor_id}) do
    case from(a in Athanor, where: a.id == ^athanor_id)
         |> Arca.Repo.one() do
      nil -> {:error, :not_found}
      athanor -> {:ok, athanor}
    end
  end

  # The athanor's non-deleted rows of `kind`, read under the write lock: a
  # paused row holds its place, a deleted one holds none. A cap of 0 is no
  # ceiling, the meaning the operator's setting gives it, and counts nothing.
  defp below_cap(_actor, _kind, 0), do: :ok

  defp below_cap(actor, kind, cap) do
    count =
      from(s in Row, where: s.kind == ^kind and s.status != "deleted", select: count(s.id))
      |> QueryHelpers.where_tenant(actor)
      |> Arca.Repo.one()

    if (count || 0) < cap, do: :ok, else: {:error, cap_refusal(kind)}
  end

  defp cap_refusal("feed"), do: :feed_cap
  defp cap_refusal("schedule"), do: :schedule_cap

  # A live name the kind already holds in the athanor is `:conflict`.
  defp inserted({:ok, row}), do: {:ok, row}

  defp inserted({:error, %Ecto.Changeset{errors: errors} = changeset}) do
    if Enum.any?(errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end),
      do: {:error, :conflict},
      else: mapped_validation({:error, changeset})
  end

  # The athanor's live feed rows: a schedule's row, a deleted feed and
  # another athanor's rows are never among them.
  defp live_feeds(actor) do
    from(s in Row, where: s.kind == "feed" and s.status != "deleted")
    |> QueryHelpers.where_tenant(actor)
  end

  defp locked_feed(actor, binding_id) do
    actor
    |> live_feeds()
    |> where([s], s.id == ^binding_id)
    |> Arca.Repo.one()
  end

  # A check that writes nothing reads the row without holding it.
  defp unlocked_feed(actor, binding_id) do
    actor
    |> live_feeds()
    |> where([s], s.id == ^binding_id)
    |> Arca.Repo.one()
  end

  # arca:unscoped-ok the row was read and locked under the actor's athanor (`locked_feed/2`).
  defp claim_seq(actor, binding_id) do
    case locked_feed(actor, binding_id) do
      nil ->
        {:error, :not_found}

      %Row{feed_fire_seq: fired} = row ->
        claimed = fired + 1

        with {:ok, _row} <-
               row |> Ecto.Changeset.change(feed_fire_seq: claimed) |> Arca.Repo.update(),
             do: {:ok, claimed}
    end
  end

  # arca:unscoped-ok the row was read and locked under the actor's athanor (`locked_feed/2`).
  defp accept_result(actor, binding_id, seq, result_json) do
    with {:ok, row} <- acceptable(locked_feed(actor, binding_id), seq) do
      row
      |> Ecto.Changeset.change(
        feed_result: result_json,
        feed_result_at: Arca.ServerMetaStorage.now!(),
        feed_result_seq: seq
      )
      |> Arca.Repo.update()
    end
  end

  # The one sequence rule, read on the row the caller's transaction holds:
  # a live feed, a claimed seq, and one above the accepted result's.
  defp acceptable(nil, _seq), do: {:error, :not_found}
  defp acceptable(%Row{feed_fire_seq: fired}, seq) when seq > fired, do: {:error, :unclaimed}

  defp acceptable(%Row{feed_result_seq: accepted}, seq) when seq <= accepted,
    do: {:error, :stale}

  defp acceptable(%Row{} = row, _seq), do: {:ok, row}

  # arca:unscoped-ok the row was read and locked under the actor's athanor (`locked_feed/2`).
  defp soft_delete_feed(actor, binding_id) do
    case locked_feed(actor, binding_id) do
      nil ->
        {:error, :not_found}

      row ->
        row
        |> Row.delete_changeset(Arca.ServerMetaStorage.now!())
        |> Arca.Repo.update()
    end
  end
end
