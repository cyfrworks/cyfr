# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.QuestionAnswer do
  @moduledoc """
  A person's standing answer to one line (`Prima.Question.Line`'s text)
  of one entry, named by its publisher, kind and name, for one caller's
  text (`Prima.Question.Caller`) or `any`: `allow` or `deny`, until a
  time or, with no `until`, always. A credential or secret line's allow
  names the one own entry (`vault_entry_id`) or share (`share_id`) it
  allows, by id, never a version; every other answer names neither. The
  kind is the asker's: an entry's letter (`Prima.EntryRef.kinds/0`), so
  an answer given for `r:alice.x` never answers `t:alice.x`, or `agent`
  for the soul a turn's tool line asks for (`Prima.EntryRef.source_kinds/0`). The declaration's digest is what
  the line was given under, and `question_ref` the question it was given
  on, if any. The identity is the athanor, person, publisher, kind, name,
  line, caller and the entry or share (`Arca.Questions`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  @type t :: %__MODULE__{}

  @effects ~w(allow deny)
  @digest ~r/\A[0-9a-f]{64}\z/

  schema "question_answers" do
    field :athanor_id, :string
    field :user_id, :string
    field :publisher, :string
    field :kind, :string
    field :name, :string
    field :action, :string
    field :line, :string
    field :declaration_digest, :string
    field :caller, :string
    field :effect, :string
    field :vault_entry_id, :string
    field :share_id, :string
    field :until, :utc_datetime_usec
    field :answered_at, :utc_datetime_usec
    field :question_ref, :string
  end

  @fields [
    :id,
    :athanor_id,
    :user_id,
    :publisher,
    :kind,
    :name,
    :line,
    :declaration_digest,
    :caller,
    :effect,
    :vault_entry_id,
    :share_id,
    :until,
    :answered_at,
    :question_ref
  ]

  @doc "The effects a standing answer may carry."
  @spec effects() :: [String.t()]
  def effects, do: @effects

  @doc """
  The row a write holds: every column but `until`, `question_ref` and the
  entry's or share's present, the kind an entry's letter or `agent`, the
  line a line's text, the effect in the vocabulary, the digest lowercase
  SHA-256 hexadecimal, the caller `any` or a caller's text, and one entry
  or share exactly when it is a credential or secret line's allow.
  """
  @spec changeset(map()) :: Ecto.Changeset.t()
  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, @fields, empty_values: [])
    |> validate_required(@fields -- [:until, :question_ref, :vault_entry_id, :share_id])
    |> validate_inclusion(:kind, Prima.EntryRef.kinds() ++ Prima.EntryRef.source_kinds())
    |> validate_inclusion(:effect, @effects)
    |> validate_change(:line, fn :line, text ->
      if match?({:ok, _}, Prima.Question.Line.decode(text)), do: [], else: [line: "names no line"]
    end)
    |> validate_format(:declaration_digest, @digest)
    |> validate_change(:caller, fn :caller, caller ->
      if caller == Prima.Question.Caller.any() or match?({:ok, _}, decode(caller)),
        do: [],
        else: [caller: "names no caller"]
    end)
    |> validate_entry()
  end

  # A credential or secret line's allow names one own entry or one share;
  # every other answer, such a line's deny included, names neither.
  defp validate_entry(changeset) do
    named = Enum.reject([:vault_entry_id, :share_id], &is_nil(get_field(changeset, &1)))

    case {entry_allow?(changeset), named} do
      {true, [_one]} ->
        changeset

      {false, []} ->
        changeset

      {true, _} ->
        add_error(changeset, :vault_entry_id, "names one entry or share")

      {false, _} ->
        add_error(changeset, :vault_entry_id, "is only a credential or secret allow's")
    end
  end

  defp entry_allow?(changeset) do
    get_field(changeset, :effect) == "allow" and
      match?(
        {:ok, {kind, _}} when kind in [:credential, :secret],
        Prima.Question.Line.decode(get_field(changeset, :line))
      )
  end

  defp decode(nil), do: :error
  defp decode(text), do: Prima.Question.Caller.decode(text)
end
