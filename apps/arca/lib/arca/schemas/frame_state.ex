# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.FrameState do
  @moduledoc """
  Ecto schema for the `frame_state` table (backs `Arca.FrameState`): one
  key of a scope's state. A scope is an own workspace thread's id, the
  shelf's `daily:<athanor_id>`, or a shared thread's id, whose rows hold
  no `athanor_id`; `(scope, key)` is unique.

  The head of a scope, key `""`, holds the scope's counter in `revision`,
  which only rises, and for a thread or the shelf when it last took a
  send (`sent_at`); it holds no value. Every other row is a key with its
  `value`, compact JSON text, the `revision` its last put took, and `by`,
  the person whose page or Aqua wrote it, with `by_kind` saying which
  (`by_kinds/0`).
  """

  use Ecto.Schema

  @primary_key false

  @type t :: %__MODULE__{}

  @by_kinds ~w(person agent)

  @doc "Who wrote a key: a person's page, or their Aqua; the `frame_state_by_kind_known` check's."
  @spec by_kinds() :: [String.t()]
  def by_kinds, do: @by_kinds

  schema "frame_state" do
    field :scope, :string
    field :key, :string
    field :athanor_id, :string
    field :value, :string
    field :revision, :integer
    field :by, :string
    field :by_kind, :string
    field :sent_at, :utc_datetime_usec
    field :updated_at, :utc_datetime_usec
  end
end
