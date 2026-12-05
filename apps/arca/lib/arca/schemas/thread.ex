# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Thread do
  @moduledoc """
  Ecto schema for the `threads` table (backs `Arca.ThreadStorage`).

  A thread is the athanor's, and so its person's. Its transcript is its messages;
  its turns are their own rows (`Arca.TurnStorage`). `agent` is
  the one the last turn addressed, `turn_seq` the cursor of the last
  human row a turn took up.

  `active_turn_id` is the thread's claim: which turn holds it, or nil.
  It is taken in one statement that also names the `turn_seq` the claimant
  read, so of two claimants reading the same thread at the same moment
  only one claim lands. The claim is the authority; a runner process is a
  lookup, never evidence of ownership.

  `kind` is `"daily"`, `"workspace"` or `"crew"`. A daily thread is the
  person's thread of one `day`, the date in their own time zone, one per
  date of the athanor. A workspace thread is one Aqua opens for a piece of
  work, with its `workspace_state` (`workspace_states/0`), the daily
  thread's post it was `opened_from`, and its `workspace_outcome`
  (`workspace_outcomes/0`): how its work last ended since it last took
  new work (Aqua's report, the person's stop, or the server's error),
  which it becomes once nothing of it remains to run
  (`Arca.TurnStorage`'s "Workspace threads"), and its `waits_since`:
  when it last came to wait on its person, reading `needs_you` or
  `error`, or the person last acted on it while it still waited, by the
  database's clock and always later than the value before it, so each
  wait is told apart from the last; it is the wait a reminder names
  (`Aqua.Nudge`) and stays once the thread stops waiting. A crew thread is a child
  thread a crew member (`agent`) works in under the room thread
  `parent_id` names, a daily or a workspace thread, one per member per
  room while it stands; `retired_at` is when a crew thread was retired,
  after which it admits nothing and the next request to its member opens
  a new one. Each kind holds its own fields and no other's, which the
  table's CHECK holds too.

  `archived_at` is when a daily or a workspace thread was archived
  (`archived?/1`): the person's list shows it behind its Archived filter,
  and nothing else about it changes. It is set only while no work remains
  in the thread or in a crew thread under it, and new work there clears
  it (`Arca.ThreadStorage`'s "Archive").

  A workspace thread keeps its `notes`, which its own turns write and its
  prompt reads (`Arca.TurnStorage.write_notes/4`): the note's bytes as
  `Aqua.Notes` encodes one, with the provenance it was written with. They
  are the thread's own and go with its row.

  A workspace thread may name its `canvas`: a tincture's versionless
  reference in its canonical spelling, which its Aqua writes; with none
  it draws the person's default for workspace threads. Its `arrangement`
  is one JSON document of its `revision`, its apps by posture and its
  browser's placement, written whole over the revision its writer read.
  Neither writer carries the other's value. Both go with the row.

  A workspace thread may carry `tags`, free words its Aqua and its person
  write, in their order (`Tags`); a thread with none, and every thread of
  another kind, reads nil. No list of tags is kept anywhere else.

  `read_seq` is the `seq` of the last message the person has seen; an
  athanor is one person's, so one mark per thread, moved forward only.
  `brain_session` is the brain's own opaque session for the thread, and
  `brain_generation` how many times it was forgotten: a turn keeps a
  session only under the generation it read, or the one its own forget
  raised (`Arca.TurnStorage`).

  `brain_progress` is a program brain's session as its attendant last
  committed it (`Aqua.Harness.Program`, `Arca.TurnStorage.commit_events/3`), one
  JSON map: `row` and `epoch`, the program row and epoch the native
  session (`brain_session`) is stored with, written in the same write as
  the session a `started` names and in no other, so a new driver's hello
  leaves them and a forget that clears the session still reads them;
  `driver`, the `row` and `epoch` the last committed batch ran on, with
  `boot` the owner the next batch is held to; `boot`, the driver process,
  and `seq`, the last of its lines whose effects are committed;
  `baseline`, what usage was counted against (`results`, the newest
  result identities, and `total`, the last running total that carried
  counts: the native `thread` it is of and its four `counts`, whatever
  model it came under); `unattributed`, usage no work could be given,
  never charged to later work; `owed`, the post and notice `input` steps
  written and not yet named by the program's end of a turn, and those a
  reconcile reported, until their turn is over; `notices`,
  the recovery prompts a reconcile left owed, each `step`, the post or
  answer step it continues, and `context`, true for a session started
  anew, until the driver answers for the prompt's write or a reconcile
  finds its step recorded; `busy`,
  whether the program owes output since a delivery was taken; and
  `clock`, the open turn's silence clock, which runs over that output and
  over a delivery not acknowledged: `since` when it last ran from,
  nil while it is paused, and `left_ms`, what is left of its interval,
  which each driver process's hello starts whole.
  """

  use Ecto.Schema
  import Ecto.Changeset

  defmodule Tags do
    @moduledoc """
    A workspace thread's tags as the row stores them: one text, the tags
    joined by commas in their order, which no tag holds
    (`Aqua.Crew.parse_tags/2`), so a tag is matched whole between two
    commas (`Arca.ThreadStorage.list/2`'s `:tag`). An empty list is stored
    as null.
    """
    use Ecto.Type

    @impl true
    def type, do: :string

    @impl true
    def cast(tags) when is_list(tags) do
      if Enum.all?(tags, &(is_binary(&1) and &1 != "" and not String.contains?(&1, ","))),
        do: {:ok, tags},
        else: :error
    end

    def cast(_tags), do: :error

    @impl true
    def load(text) when is_binary(text), do: {:ok, String.split(text, ",", trim: true)}

    @impl true
    def dump([]), do: {:ok, nil}

    def dump(tags) do
      with {:ok, tags} <- cast(tags), do: {:ok, Enum.join(tags, ",")}
    end
  end

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  @kinds ~w(daily workspace crew)
  @workspace_states ~w(open needs_you done stopped error)
  @workspace_outcomes ~w(done needs_you stopped error)

  @doc "The `kind` vocabulary, the `threads_kind_known` check's."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The kinds a crew member's thread works under: a person's rooms."
  @spec room_kinds() :: [String.t()]
  def room_kinds, do: ~w(daily workspace)

  @doc """
  Whether a daily or a workspace thread is archived, read from its row; a
  crew thread never is (it is retired, `retired_at`).
  """
  @spec archived?(%{
          required(:archived_at) => DateTime.t() | nil,
          optional(atom()) => term()
        }) :: boolean()
  def archived?(%{archived_at: archived_at}), do: not is_nil(archived_at)

  @doc "A workspace thread's states, the `threads_workspace_state_known` check's."
  @spec workspace_states() :: [String.t()]
  def workspace_states, do: @workspace_states

  @doc "How a workspace thread's work last ended, the `threads_workspace_outcome_known` check's."
  @spec workspace_outcomes() :: [String.t()]
  def workspace_outcomes, do: @workspace_outcomes

  schema "threads" do
    field :athanor_id, :string
    field :kind, :string
    field :parent_id, :string
    field :day, :date
    field :opened_from, :string
    field :workspace_state, :string
    field :workspace_outcome, :string
    field :waits_since, :utc_datetime_usec
    field :notes, :string
    field :arrangement, :string
    field :canvas, :string
    field :tags, Tags
    field :read_seq, :integer, default: 0
    field :brain_session, :string
    field :brain_generation, :integer, default: 0
    field :brain_progress, :string
    field :archived_at, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec
    field :title, :string
    field :created_by, :string
    field :agent, :string
    field :turn_seq, :integer, default: 0
    field :active_turn_id, :string
    field :last_message_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  @fields [
    :id,
    :athanor_id,
    :kind,
    :parent_id,
    :day,
    :opened_from,
    :workspace_state,
    :workspace_outcome,
    :tags,
    :title,
    :created_by,
    :agent,
    :turn_seq,
    :active_turn_id,
    :last_message_at
  ]

  def changeset(row, attrs) do
    row
    |> cast(attrs, @fields)
    |> validate_required([:id, :athanor_id, :kind, :title, :created_by])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:workspace_state, @workspace_states)
    |> validate_inclusion(:workspace_outcome, @workspace_outcomes)
    |> validate_length(:title, max: 200)
    |> validate_kind_fields()
    # One daily thread per date of an athanor, by its partial unique index.
    |> unique_constraint([:athanor_id, :day])
  end

  # Each kind's own fields, present on it and on no other kind.
  defp validate_kind_fields(changeset) do
    kind = get_field(changeset, :kind)

    changeset
    |> own_field(:day, kind == "daily")
    |> own_field(:workspace_state, kind == "workspace")
    |> own_field(:parent_id, kind == "crew")
    |> then(fn cs ->
      if kind != "workspace" and get_field(cs, :opened_from) != nil,
        do: add_error(cs, :opened_from, "only a workspace thread is opened from a post"),
        else: cs
    end)
    |> then(fn cs ->
      if kind != "workspace" and get_field(cs, :workspace_outcome) != nil,
        do: add_error(cs, :workspace_outcome, "only a workspace thread reports"),
        else: cs
    end)
    |> then(fn cs ->
      if kind != "workspace" and get_field(cs, :waits_since) != nil,
        do: add_error(cs, :waits_since, "only a workspace thread waits on its person"),
        else: cs
    end)
    |> then(fn cs ->
      if kind != "workspace" and get_field(cs, :notes) != nil,
        do: add_error(cs, :notes, "only a workspace thread keeps notes"),
        else: cs
    end)
    |> then(fn cs ->
      if kind != "workspace" and get_field(cs, :canvas) != nil,
        do: add_error(cs, :canvas, "only a workspace thread names a canvas"),
        else: cs
    end)
    |> then(fn cs ->
      if kind != "workspace" and get_field(cs, :tags) not in [nil, []],
        do: add_error(cs, :tags, "only a workspace thread carries tags"),
        else: cs
    end)
  end

  defp own_field(changeset, field, true = _its_kind?) do
    if get_field(changeset, field) == nil,
      do: add_error(changeset, field, "can't be blank for this kind"),
      else: changeset
  end

  defp own_field(changeset, field, false) do
    if get_field(changeset, field) == nil,
      do: changeset,
      else: add_error(changeset, field, "belongs to another kind of thread")
  end
end
