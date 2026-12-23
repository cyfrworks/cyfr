# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.CronSchedule do
  @moduledoc """
  One of an athanor's recurring reagent runs; `user_id` records
  who created it (attribution), the athanor owns it. The facade is
  `Arca.CronSchedule`.

  A row's `kind` is `schedule` or `feed`. A feed's row id is its binding
  id, and it carries the binding's JSON text (`feed_spec`), the last seq a
  run claimed (`feed_fire_seq`) and the accepted result's JSON text, time
  and seq (`feed_result`, `feed_result_at`, `feed_result_seq`). Only
  `Arca.CronSchedule.create_feed/2` writes a feed; the schedule changesets
  cast none of those fields.

  `missed_runs` is the schedule's declared policy for due times it missed
  (`skip`, the default, or `catch_up`), and `catch_up_limit` how many of
  them one catch-up episode fires: set under `catch_up`, never under
  `skip`. An open episode is `catch_up_left` missed times still to fire,
  up to the horizon `catch_up_until`; only `Arca.ScheduleOccurrences.claim/3`
  opens, walks and closes one, and a write that moves the cursor or the
  policy here closes it. The upper bound of the limit is the scheduler's
  (`Opus.Schedules.Scheduler.max_catch_up/0`), held by the
  table's CHECK, which this changeset reads back as a validation error.

  A schedule whose reference is Aqua's (`aqua_line/0`) holds a line for
  Aqua instead of a reagent: the line is its `input`, and each fire is a
  turn of the person's daily thread current when it fires
  (`Aqua.ScheduleTurns`).

  A reagent's schedule whose `wake` is true wakes its thread when the
  reagent finds news: `news` is what waits to be told, `last_news` the
  last its person was told, and `untold` why news was told nobody, until
  the schedule tells again or is dealt with (`Arca.CronSchedule`). A write
  that changes what the schedule runs (`runs/1`) clears all three, and one
  that turns `wake` off what waits and `untold`.

  `maker` is the agent whose turn made the schedule or asked for it, none
  for one its person made themselves, and `thread_id` the workspace thread
  its turns join, none for the person's daily thread current when one
  starts (`Aqua.ScheduleTurns`). Both are written at create from that
  turn (`Opus.Schedules.Provider`) and never changed.

  `beside` is the chat the schedule's turns are asked beside
  (`Arca.CronSchedule.reach/1`): the making turn's, or "none" for one made beside no chat,
  by a turn or by the person themself (`Arca.CronSchedule.beside/1`). It is written by the
  server from the turn that writes what the schedule runs, at create and
  with each new line or call, never from a caller's argument; a row with
  none reaches nothing (`Aqua.ScheduleTurns`).

  A `once` schedule's expression names one minute: its claim fires it
  however late, under any missed-run policy, marks that occurrence as its
  one fire and leaves it no cursor (`Arca.ScheduleOccurrences.claim/3`),
  and the write that records the end of that occurrence's run removes it
  while that fire is still its last (`Arca.CronSchedule.record_run/4`,
  `record_error/4`), or, with news left to tell or told nobody, the write
  that leaves neither (`told!/2`, `update/4`). A pause that ends the fire before it started gives
  the row that fire's time back instead (`Arca.CronSchedule.update/4`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(active paused deleted)
  @concurrency ~w(forbid allow)
  @missed_runs ~w(skip catch_up)
  @kinds ~w(schedule feed)
  @aqua_line "agent:local.aqua"
  # What every row's id begins with (`Prima.UUID7.generate_id/1`).
  @id_prefixes ["sched_", "feed_"]

  @primary_key {:id, :string, autogenerate: false}
  @timestamps_opts []

  @type t :: %__MODULE__{}
  schema "cron_schedules" do
    field :kind, :string, default: "schedule"
    field :user_id, :string
    field :maker, :string
    field :thread_id, :string
    field :beside, :string
    field :wake, :boolean, default: false
    field :news, :string
    field :last_news, :string
    field :untold, :string
    field :name, :string
    field :cron_expression, :string
    field :once, :boolean, default: false
    field :reference, :string
    # The pinned version a fire runs: the reference as resolved when the
    # row was created or last repointed.
    field :resolved_reference, :string
    field :input, :string
    field :status, :string, default: "active"
    field :athanor_id, :string
    field :last_run_at, :utc_datetime_usec
    field :next_run_at, :utc_datetime_usec
    # The run of the last fire, failed or not: none when that fire failed
    # before a run started.
    field :last_execution_id, :string
    field :run_count, :integer, default: 0
    field :error_count, :integer, default: 0
    # Why the last fire failed, in words a person reads; cleared by the
    # next fire that succeeds.
    field :last_error, :string
    # Whether a due occurrence is claimed while another of this schedule
    # is still open: `forbid` or `allow` (`Arca.ScheduleOccurrences`).
    field :concurrency, :string, default: "forbid"
    # skip | catch_up, and the episode `ScheduleOccurrences.claim/3` walks.
    field :missed_runs, :string, default: "skip"
    field :catch_up_limit, :integer
    field :catch_up_until, :utc_datetime_usec
    field :catch_up_left, :integer, default: 0
    field :feed_spec, :string
    field :feed_fire_seq, :integer, default: 0
    field :feed_result_seq, :integer, default: 0
    field :feed_result, :string
    field :feed_result_at, :utc_datetime_usec
    field :created_at, :utc_datetime_usec
    field :updated_at, :utc_datetime_usec
  end

  @doc "The reference of a schedule that holds a line for Aqua rather than a reagent."
  @spec aqua_line() :: String.t()
  def aqua_line, do: @aqua_line

  @doc "The status vocabulary this table's rows may hold."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "The kinds a row may be: a schedule, or a feed."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The changeset a new schedule is inserted through: always of kind
  `schedule`. A live name the athanor's schedules already hold is a
  unique-constraint error, declared as `feed_changeset/1` declares it.
  """
  @spec create_changeset(map()) :: Ecto.Changeset.t()
  def create_changeset(attrs) do
    %__MODULE__{kind: "schedule"}
    |> cast(Map.new(attrs), [
      :id,
      :user_id,
      :maker,
      :thread_id,
      :beside,
      :wake,
      :name,
      :cron_expression,
      :once,
      :reference,
      :resolved_reference,
      :input,
      :status,
      :concurrency,
      :missed_runs,
      :catch_up_limit,
      :athanor_id,
      :next_run_at,
      :created_at,
      :updated_at
    ])
    |> validate_required([
      :id,
      :user_id,
      :name,
      :cron_expression,
      :reference,
      :resolved_reference,
      :athanor_id,
      :created_at,
      :updated_at
    ])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:concurrency, @concurrency)
    |> validate_missed_runs()
    |> validate_name()
    |> unique_constraint(:name, name: :cron_schedules_athanor_id_kind_name_index)
  end

  @doc """
  The changeset a new feed is inserted through: of kind `feed`, with its
  binding's JSON text, a pinned version to run and a cursor to fire at.
  A live name the athanor's feeds already hold is a unique-constraint
  error, declared by the name ecto_sqlite3 derives from the columns
  SQLite's error lists.
  A feed takes no missed-run policy and stays `skip`: a poll missed is
  covered by the next.
  """
  @spec feed_changeset(map()) :: Ecto.Changeset.t()
  def feed_changeset(attrs) do
    %__MODULE__{kind: "feed"}
    |> cast(Map.new(attrs), [
      :id,
      :user_id,
      :name,
      :cron_expression,
      :reference,
      :resolved_reference,
      :input,
      :concurrency,
      :athanor_id,
      :feed_spec,
      :next_run_at,
      :created_at,
      :updated_at
    ])
    |> validate_required([
      :id,
      :user_id,
      :name,
      :cron_expression,
      :reference,
      :resolved_reference,
      :input,
      :athanor_id,
      :feed_spec,
      :next_run_at,
      :created_at,
      :updated_at
    ])
    |> validate_inclusion(:concurrency, @concurrency)
    |> validate_name()
    |> unique_constraint(:name, name: :cron_schedules_athanor_id_kind_name_index)
  end

  @doc "The changeset an existing schedule is updated through."
  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(%__MODULE__{} = schedule, attrs) do
    schedule
    |> cast(Map.new(attrs), [
      :name,
      :cron_expression,
      :once,
      :reference,
      :resolved_reference,
      :input,
      :beside,
      :wake,
      :status,
      :concurrency,
      :missed_runs,
      :catch_up_limit,
      :next_run_at,
      :last_run_at,
      :last_execution_id,
      :run_count,
      :error_count,
      :updated_at
    ])
    |> validate_required([:resolved_reference])
    |> validate_name()
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:concurrency, @concurrency)
    |> validate_missed_runs()
    |> close_episode()
    |> forget_news()
  end

  # The news was of what the schedule ran, and is told only while it wakes:
  # another reagent's or another call's is not compared with it.
  defp forget_news(changeset) do
    cond do
      runs(changeset.data) != runs(apply_changes(changeset)) ->
        change(changeset, news: nil, last_news: nil, untold: nil)

      not get_field(changeset, :wake) ->
        change(changeset, news: nil, untold: nil)

      true ->
        changeset
    end
  end

  @doc """
  What a schedule runs, as a run's own row keeps it: the version its
  reference is resolved to and the hash of its input. Another name for the
  same version, or the same input written another way, is the same call.
  """
  @spec runs(t()) :: {String.t() | nil, String.t() | nil}
  def runs(%__MODULE__{resolved_reference: resolved, input: input}) do
    case Jason.decode(input || "") do
      {:ok, call} -> {resolved, Arca.Execution.hash_input(call)}
      {:error, _unread} -> {resolved, input}
    end
  end

  # A row is named by its id or its name in one lookup
  # (`Arca.CronSchedule.get_by_id_or_name/3`), so no name may begin as an
  # id does: an identifier then never means two rows, not even after the
  # row an id named is deleted.
  defp validate_name(changeset) do
    validate_change(changeset, :name, fn :name, name ->
      case name_refusal(name) do
        nil -> []
        said -> [name: said]
      end
    end)
  end

  @doc """
  Why `name` may not name a row, or nil: no name begins as an id does.
  Every insert and update holds it, and a caller asks it of a name before
  it asks anyone to make the row (`Arca.CronSchedule.name_allowed/1`).
  """
  @spec name_refusal(String.t()) :: String.t() | nil
  def name_refusal(name) when is_binary(name) do
    if String.starts_with?(name, @id_prefixes),
      do: "may not begin with sched_ or feed_, as only an id does"
  end

  # The policy and its limit agree: `catch_up` names a limit of at least
  # one, `skip` names none. The limit's ceiling is the CHECK's, read back
  # here rather than raised, so a store refusal crosses as a field error.
  defp validate_missed_runs(changeset) do
    changeset =
      changeset
      |> validate_inclusion(:missed_runs, @missed_runs)
      |> check_constraint(:catch_up_limit, name: :cron_schedules_catch_up_limit_declared)
      |> check_constraint(:catch_up_left, name: :cron_schedules_catch_up_episode)

    case {get_field(changeset, :missed_runs), get_field(changeset, :catch_up_limit)} do
      {"catch_up", nil} ->
        add_error(changeset, :catch_up_limit, "is required when missed_runs is catch_up")

      {"catch_up", limit} when limit < 1 ->
        add_error(changeset, :catch_up_limit, "must be at least 1")

      {"skip", limit} when not is_nil(limit) ->
        add_error(changeset, :catch_up_limit, "must be empty when missed_runs is skip")

      _agreed ->
        changeset
    end
  end

  # A write that moves the cursor or changes the policy ends any catch-up
  # episode the claim had open: the missed times it counted were counted
  # against the old cursor and the old limit.
  defp close_episode(changeset) do
    if Enum.any?(
         [:next_run_at, :missed_runs, :catch_up_limit, :cron_expression],
         &changed?(changeset, &1)
       ),
       do: change(changeset, catch_up_until: nil, catch_up_left: 0),
       else: changeset
  end

  @doc "The changeset a schedule is soft-deleted through."
  @spec delete_changeset(t(), DateTime.t()) :: Ecto.Changeset.t()
  def delete_changeset(%__MODULE__{} = schedule, %DateTime{} = now),
    do: change(schedule, status: "deleted", updated_at: now, news: nil)
end
