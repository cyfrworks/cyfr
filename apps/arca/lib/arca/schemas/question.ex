# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Question do
  @moduledoc """
  A question before one line (`Prima.Question.Line`'s text) a run or a
  turn would cross, for its recipient (`user_id`). A run's question is
  keyed by the asking attempt and the ask's number in the run (`ask_no`);
  a turn's names its turn and step and leaves the run's columns and
  `release_digest` null, never both (`questions_names_run_or_turn`). The
  row is written with its first state: `open`, waiting until its
  deadline; `left`, asked of nobody watching, which waits for its
  recipient past its deadline and its run; or decided at once. It leaves
  `open` or `left` once: `allowed` or `denied` by a person (`decided_by`)
  or by a standing answer (`standing_answer_id`), `none` with its reason,
  or, from `open` only, `ended` by the write that ended its run. A
  credential or secret question names at most one entry, an own entry
  (`vault_entry_id`) or a share (`share_id`): the one its run's
  connection named when asked, and the one an allow chose once answered.
  `visitor_id` names the person visiting a shared tincture when the run
  that asked is a visit's (its root's `visitor_id`), nil otherwise.
  `Arca.Questions` is its store; `Sanctum.Questions` its only reader.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:ref, :string, autogenerate: false}
  @type t :: %__MODULE__{}

  @states ~w(open allowed denied none ended left)
  @none_reasons ~w(invalid unavailable)
  @digest ~r/\A[0-9a-f]{64}\z/
  # A release's identity is the registry's own spelling, kept verbatim
  # (`Compendium.ReleaseDigest`, `Prima.Digest.sha256/1`).
  @release_digest ~r/\Asha256:[0-9a-f]{64}\z/
  @ref ~r/\A[A-Za-z0-9_-]{1,64}\z/

  schema "questions" do
    field :athanor_id, :string
    field :user_id, :string
    field :execution_id, :string
    field :attempt_id, :string
    field :root_execution_id, :string
    field :ask_no, :integer
    field :turn_id, :string
    field :step_id, :string
    field :vault_entry_id, :string
    field :share_id, :string
    field :visitor_id, :string
    field :request_digest, :string
    field :reagent_ref, :string
    field :release_digest, :string
    field :line, :string
    field :title, :string
    field :summary, :string
    field :operation, :string
    field :masked, :boolean
    field :caller, :string
    field :opened_at, :utc_datetime_usec
    field :deadline, :utc_datetime_usec
    field :state, :string
    field :none_reason, :string
    field :decided_by, :string
    field :standing_answer_id, :string
    field :decided_at, :utc_datetime_usec
  end

  @fields [
    :ref,
    :athanor_id,
    :user_id,
    :execution_id,
    :attempt_id,
    :root_execution_id,
    :ask_no,
    :turn_id,
    :step_id,
    :vault_entry_id,
    :share_id,
    :visitor_id,
    :request_digest,
    :reagent_ref,
    :release_digest,
    :line,
    :title,
    :summary,
    :operation,
    :masked,
    :caller,
    :opened_at,
    :deadline,
    :state,
    :none_reason,
    :standing_answer_id,
    :decided_at
  ]

  # A run's columns, which a turn's row leaves null, and a turn's, which a
  # run's leaves null.
  @run [:execution_id, :attempt_id, :root_execution_id, :ask_no, :release_digest]
  @turn [:turn_id, :step_id]

  @required @fields --
              ([
                 :none_reason,
                 :standing_answer_id,
                 :decided_at,
                 :vault_entry_id,
                 :share_id,
                 :visitor_id
               ] ++
                 @run ++ @turn)

  @doc "Every state a question can carry."
  @spec states() :: [String.t()]
  def states, do: @states

  @doc "Why a question was answered `none`."
  @spec none_reasons() :: [String.t()]
  def none_reasons, do: @none_reasons

  @doc """
  The row an admission writes: every column present but who decided it
  and the run's or the turn's, a run's columns all present and a turn's
  absent or the other way round, the first state any but `ended`, a
  reason exactly when the state is `none`, a standing answer only beside
  `allowed` or `denied`, a URL-safe ref of at most 64 characters, a
  positive ask number, at most one entry or share, the request's digest
  lowercase SHA-256
  hexadecimal, the release's digest the registry's
  `sha256:<hexadecimal>`, a line's text (`Prima.Question.Line`) and a
  caller's text (`Prima.Question.Caller`).
  """
  @spec admit_changeset(map()) :: Ecto.Changeset.t()
  def admit_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, @fields, empty_values: [])
    |> validate_required(@required)
    |> validate_run_or_turn()
    |> validate_one_entry()
    |> validate_format(:ref, @ref)
    |> validate_number(:ask_no, greater_than: 0)
    |> validate_format(:request_digest, @digest)
    |> validate_format(:release_digest, @release_digest)
    |> validate_inclusion(:state, @states -- ["ended"])
    |> validate_reason()
    |> validate_standing()
    |> validate_change(:line, fn :line, text ->
      case Prima.Question.Line.decode(text) do
        {:ok, _line} -> []
        {:error, _} -> [line: "names no line"]
      end
    end)
    |> validate_change(:caller, fn :caller, text ->
      case Prima.Question.Caller.decode(text) do
        {:ok, _caller} -> []
        {:error, _} -> [caller: "names no caller"]
      end
    end)
    |> unique_constraint([:athanor_id, :attempt_id, :ask_no],
      name: :questions_athanor_id_attempt_id_ask_no_index
    )
  end

  defp validate_run_or_turn(changeset) do
    run = Enum.map(@run, &get_field(changeset, &1))
    turn = Enum.map(@turn, &get_field(changeset, &1))

    if (Enum.all?(run) and not Enum.any?(turn)) or (Enum.all?(turn) and not Enum.any?(run)),
      do: changeset,
      else: add_error(changeset, :execution_id, "names a run or a turn, never both")
  end

  defp validate_one_entry(changeset) do
    if get_field(changeset, :vault_entry_id) && get_field(changeset, :share_id),
      do: add_error(changeset, :vault_entry_id, "names an entry or a share, never both"),
      else: changeset
  end

  defp validate_reason(changeset) do
    case {get_field(changeset, :state), get_field(changeset, :none_reason)} do
      {"none", reason} when reason in @none_reasons -> changeset
      {"none", _} -> add_error(changeset, :none_reason, "names why no answer was given")
      {_state, nil} -> changeset
      {_state, _reason} -> add_error(changeset, :none_reason, "is only a none's")
    end
  end

  defp validate_standing(changeset) do
    case {get_field(changeset, :state), get_field(changeset, :standing_answer_id)} do
      {_state, nil} -> changeset
      {state, _id} when state in ["allowed", "denied"] -> changeset
      _ -> add_error(changeset, :standing_answer_id, "names the answer that decided it")
    end
  end
end
