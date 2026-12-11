# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.Share do
  @moduledoc """
  One of an athanor's vault entries or installed tinctures offered to an
  audience: `everyone`, or the people seated in the shared thread
  `thread_id` names. Its source is exactly one: the entry `vault_entry_id`,
  or the tincture `publisher` and `name`. A share holds no material; it is
  the source and the audience, and one active share per source and
  audience is its natural key. `person_daily` and
  `total_daily` are its daily caps, each absent for no limit, `0` for no
  use or at most `max_cap/0`. Its status is `active` or `revoked`
  (`Arca.StatusTransitions`'s `:shares`), and a revoked share stays.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  @type t :: %__MODULE__{}

  # The largest cap a share holds, a signed 32-bit integer's ceiling; a
  # larger one is refused here.
  @max_cap 2_147_483_647
  @audiences ~w(everyone thread)

  schema "shares" do
    field :athanor_id, :string
    field :vault_entry_id, :string
    field :publisher, :string
    field :name, :string
    field :audience, :string
    field :thread_id, :string
    field :person_daily, :integer
    field :total_daily, :integer
    field :status, :string, default: "active"
    field :created_by, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The audiences a share may name."
  @spec audiences() :: [String.t()]
  def audiences, do: @audiences

  @doc "The largest daily cap a share holds."
  @spec max_cap() :: pos_integer()
  def max_cap, do: @max_cap

  @doc "Whether `cap` is a cap a share may hold: absent, or an integer from 0 to `max_cap/0`."
  @spec cap?(term()) :: boolean()
  def cap?(nil), do: true
  def cap?(cap), do: is_integer(cap) and cap >= 0 and cap <= @max_cap

  @doc """
  A new row: its athanor, its one source (an entry, or a tincture's
  publisher and name together) and creator; an audience in the
  vocabulary with `thread_id` exactly when it is `thread`; each cap absent
  or an integer within `max_cap/0`, as given. The status is the column's `active`.
  """
  @spec changeset(map()) :: Ecto.Changeset.t()
  def changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :id,
      :athanor_id,
      :vault_entry_id,
      :publisher,
      :name,
      :audience,
      :thread_id,
      :person_daily,
      :total_daily,
      :created_by
    ])
    |> validate_required([:id, :athanor_id, :audience, :created_by])
    |> validate_source()
    |> validate_audience()
    |> validate_caps(attrs)
  end

  @doc """
  An audience as a write names it, `%{audience: _, thread_id: _}`, held to
  the same rule: `everyone` with no thread, or `thread` with one.
  """
  @spec audience_valid?(term()) :: boolean()
  def audience_valid?(%{audience: "everyone", thread_id: nil}), do: true

  def audience_valid?(%{audience: "thread", thread_id: thread_id}),
    do: is_binary(thread_id) and thread_id != ""

  def audience_valid?(_other), do: false

  defp validate_source(changeset) do
    case {get_field(changeset, :vault_entry_id), get_field(changeset, :publisher),
          get_field(changeset, :name)} do
      {entry, nil, nil} when is_binary(entry) -> changeset
      {nil, publisher, name} when is_binary(publisher) and is_binary(name) -> changeset
      _other -> add_error(changeset, :source, "is an entry, or a tincture's publisher and name")
    end
  end

  defp validate_audience(changeset) do
    audience = %{
      audience: get_field(changeset, :audience),
      thread_id: get_field(changeset, :thread_id)
    }

    if audience_valid?(audience),
      do: changeset,
      else: add_error(changeset, :audience, "is everyone with no thread, or thread with one")
  end

  # Held to the value as given, not as cast: a cap is an integer, and a
  # text or a float that would cast to one is refused.
  defp validate_caps(changeset, attrs) do
    Enum.reduce([:person_daily, :total_daily], changeset, fn field, acc ->
      if cap?(Map.get(attrs, field, Map.get(attrs, Atom.to_string(field)))),
        do: acc,
        else: add_error(acc, field, "is absent or an integer from 0 to #{@max_cap}")
    end)
  end
end
