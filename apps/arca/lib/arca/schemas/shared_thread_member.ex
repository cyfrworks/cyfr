# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Schemas.SharedThreadMember do
  @moduledoc """
  Ecto schema for the `thread_members` table (backs
  `Arca.SharedThreadMembers`): a person's seat in a shared thread or a
  pair (`active`, naming `user_id`), or an invitation waiting for a person
  identifier (`invited`, naming `person_identifier`) that becomes their
  seat at their sign-in. A seat's `read_seq` is the person's read mark:
  the `seq` (`Arca.Schemas.Message`) of the thread's newest message they
  have had open, 0 before any.

  A seat's two toggles, `send_mine` and `send_others`, say whether the
  person's own sends there, and the others', reach their own Aqua, both
  off by default; `told_seq` and `told_revision` are the marks a pending
  nudge opened at, null together while none is pending
  (`Arca.SharedThreadMembers.mark!/3`).
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  @statuses ~w(active invited)

  @doc "A row's statuses: a seat, or an invitation."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  schema "thread_members" do
    field :thread_id, :string
    field :user_id, :string
    field :person_identifier, :string
    field :status, :string, default: "active"
    field :added_by, :string
    field :created_at, :utc_datetime_usec
    field :read_seq, :integer, default: 0
    field :send_mine, :boolean, default: false
    field :send_others, :boolean, default: false
    field :told_seq, :integer
    field :told_revision, :integer
  end
end
