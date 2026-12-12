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

  A seat's switch, `tell_aqua`, says whether any member's send there,
  the person's own among them, reaches the person's own Aqua, off by
  default; `told_seq` and `told_revision` are the marks a pending nudge
  opened at, null together while none is pending
  (`Arca.SharedThreadMembers.mark!/2`). A seat's `archived_at` is its
  person's own archive of the thread: set, it leaves their list alone
  (`Arca.SharedThreads.archive/3`).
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
    field :tell_aqua, :boolean, default: false
    field :archived_at, :utc_datetime_usec
    field :told_seq, :integer
    field :told_revision, :integer
  end
end
