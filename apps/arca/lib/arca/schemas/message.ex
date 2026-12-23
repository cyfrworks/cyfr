# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Message do
  @moduledoc """
  Ecto schema for the `messages` table (backs `Arca.ThreadStorage`).

  One row per thread entry, in `seq` order. A shared thread's row carries
  no `athanor_id`, as its thread does not (`Arca.SharedMessages`): its
  lines are `text` rows sent by `person`, their writer's user id their
  `author`. `author` is a user id or one
  of the two reserved authors below (`agent_author/0`, `system_author/0`);
  `kind` is one of `@kinds` below.

  `sent_by` is who said it, `"person"` or an agent name, on every row: a
  turn's own rows carry its agent, so what anyone else wrote into a turn
  is told apart by it. A request to a crew member names it in `addressee`
  and is `pending` until a reply answers it: then `answered`, with the
  reply's id in `resolved_by`, or `expired` when the person's stop ended
  it before an answer came, a stop of its room's work or of the member's
  thread working it. A reply names the request it answers in
  `reply_to`, its `outcome` (`outcomes/0`) and, in `addressee`, who the
  request came from.

  A workspace thread's rows: an `opening` is the first message of a
  workspace thread and each further ask sent there (its envelope in
  `payload`), waiting for its turn while it has none and no `status`:
  `expired` once the person stopped the thread's work before it started,
  `error` once its delivery was refused for good; a `report` a workspace
  thread's row of how its work ended, written in that thread
  (`Arca.TurnStorage`'s "Workspace threads"). Rows of earlier releases
  stand on daily threads too, written there no more: a `pointer` that
  points at a workspace thread opened or asked again, a `report` of its
  outcome, and the server's line of its wait on its person, a `system`
  row of no turn whose payload's `waits_since` names the wait. Each
  names its workspace thread in `workspace_id`, by which it goes with
  it when it is deleted.

  A model's call's result, a `tool_result`, is `proposed` when it offers
  the person a pack or a share, which the thread shows them as a card.

  A `nudge` is the server's line to the Aqua of a workspace thread whose
  work in flight went silent (`Aqua.Nudge`), sent by `system` and written
  in the server's voice: the ask to check on it. It is no post: it counts as
  nothing unread and reopens nothing. It is answered once a model step of
  its turn carried it, and that step's id is its `resolved_by`; for a
  program brain, once the program's own end of its turn named the
  `input` step that delivered it.

  `carried_by` is the step that first carried a post to its brain: a
  program brain's `input` step (`Arca.TurnStorage.carry/3`), or the chat
  model step whose request first held it, which places it in every later
  reading of the thread (`Arca.TurnStorage.projection/2`). A post with
  none still waits; one carried is no steer and the turn reads it as
  history. On a canvas's act on a card it means something else: the
  message that told Aqua of the act, nil until one has. That id names no
  step, and a thread's projection places only a turn's posts, so the row
  is placed nowhere.

  A card is a run of rows. Its first row is a `card` row with no
  `card_id` and `card_rev` 1; each later row of it, Aqua's change, the
  person's act or a canvas's act, names that first row in `card_id` and
  carries the card's next `card_rev`, which orders the card's rows as ids
  cannot. A request or a post that names a card carries its `card_id`
  and no `card_rev`. Only a card's own writes (`Arca.Cards`) give a
  revision, so a `card` row without one is refused, whoever writes it.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}
  # A `question` is a program's own question to the thread's person during
  # a turn (`Arca.TurnStorage.commit_events/3`): its payload the program's
  # words, options or fields, never a value given, and its status
  # `pending` until it ends once, `answered`, `submitted`, `declined`,
  # `withdrawn`, `ended` or `expired` (`Arca.TurnStorage.question_states/0`).
  # `tool_call`, `tool_result`, `compaction` and `turn_aborted` are the
  # turn's own rows: the loop writes them through `Aqua.Tape`. A
  # `page_call` is a call a page in Aqua's browser made, which the host
  # proposed as a step, and a `page_result` its answer: the turn's own
  # rows too, which no model's request carries (`Aqua.PageCalls`). A
  # `page_call`'s `resolved_at` is when its request ended unanswered
  # (`Arca.TurnStorage.end_call/4`). A `woke` opens the turn of what a
  # program that waited began by itself: no post, and nothing a person or a
  # model reads (`Aqua.Runner`).
  @kinds ~w(text error system tool_call tool_result compaction turn_aborted
             opening pointer report page_call page_result nudge card question woke)
  @statuses ~w(pending error expired answered proposed submitted declined withdrawn ended stopped)

  @doc """
  The statuses of a request to a crew member, from `pending` to
  `answered` or `expired`: a message naming an addressee is a request
  only in one of them, and a line sent to an agent carries none.
  """
  @spec request_statuses() :: [String.t()]
  def request_statuses, do: ~w(pending answered expired)

  @doc """
  A reply's `outcome` vocabulary, the `messages_outcome_known`
  check's: `Prima.OutboxRecord.reply_outcomes/0`, which a reply's outbox
  record carries.
  """
  @spec outcomes() :: [String.t()]
  def outcomes, do: Prima.OutboxRecord.reply_outcomes()

  # The two reserved authors are `Prima.Author`'s, where every side of a
  # thread reads them; the two heads below are this table's spelling.

  @doc "The `author` of a row the assistant wrote — `Prima.Author.agent/0`."
  @spec agent_author() :: String.t()
  defdelegate agent_author(), to: Prima.Author, as: :agent

  @doc """
  The `author` of a row written in the server's voice rather than the
  assistant's — `Prima.Author.system/0`.
  """
  @spec system_author() :: String.t()
  defdelegate system_author(), to: Prima.Author, as: :system

  schema "messages" do
    field :thread_id, :string
    field :athanor_id, :string
    field :seq, :integer
    field :author, :string
    field :kind, :string, default: "text"
    field :content, :string, default: ""
    field :payload, :string
    field :status, :string
    field :resolved_by, :string
    field :carried_by, :string
    field :resolved_at, :utc_datetime_usec
    field :execution_id, :string
    field :inserted_at, :utc_datetime_usec
    field :turn_id, :string
    field :client_id, :string
    field :sent_by, :string
    field :addressee, :string
    field :reply_to, :string
    field :outcome, :string
    field :workspace_id, :string
    field :card_id, :string
    field :card_rev, :integer
  end

  @fields [
    :id,
    :thread_id,
    :athanor_id,
    :seq,
    :author,
    :kind,
    :content,
    :payload,
    :status,
    :resolved_by,
    :resolved_at,
    :execution_id,
    :inserted_at,
    :turn_id,
    :client_id,
    :sent_by,
    :addressee,
    :reply_to,
    :outcome,
    :workspace_id,
    :card_id,
    :card_rev
  ]

  def changeset(row, attrs) do
    row
    |> cast(attrs, @fields)
    |> validate_required([
      :id,
      :thread_id,
      :athanor_id,
      :seq,
      :author,
      :sent_by,
      :kind,
      :inserted_at
    ])
    |> validate_inclusion(:kind, @kinds)
    |> revised_card()
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:outcome, outcomes())
    |> unique_constraint([:thread_id, :seq])
    |> unique_constraint([:thread_id, :client_id])
    # The primary key, under the index name SQLite reports.
    |> unique_constraint(:id, name: :messages_id_index)
  end

  defp revised_card(changeset) do
    if get_field(changeset, :kind) == "card",
      do: validate_required(changeset, [:card_rev]),
      else: changeset
  end
end
