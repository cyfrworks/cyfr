# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.ThreadListed do
  @moduledoc """
  One thread in one person's list of threads, on that person's own
  `Cyfr.Bus.threads/2` topic, for the stream a canvas reads
  (`threads.changes`): the kind is `daily` or `workspace`, a thread of the
  person's athanor, or `shared`, with the thread's `title`, for a thread
  of the athanor its `tags` (a workspace thread's, none for a daily one), the display
  names of its `people`, its `last_activity`, whether it `waits_on_you`,
  how many of its posts are `unread` to the person and, for a thread of
  the athanor, whether it is `archived` (behind the list's Archived
  filter), or `removed` with its `id` once it leaves the list. Never a
  message, a person's id or an address.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:daily, :workspace, :shared, :removed]
  @fields [:id, :title, :tags, :people, :last_activity, :waits_on_you, :unread, :archived]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind, :revision, :at | @fields]

  @type kind :: :daily | :workspace | :shared | :removed

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          revision: non_neg_integer(),
          at: DateTime.t(),
          id: String.t() | nil,
          title: String.t() | nil,
          tags: [String.t()] | nil,
          people: [String.t()] | nil,
          last_activity: DateTime.t() | nil,
          waits_on_you: boolean() | nil,
          unread: non_neg_integer() | nil,
          archived: boolean() | nil
        }

  @doc """
  The closed union: the thread is a daily or a workspace thread of the
  person's athanor or a shared one, or it left their list.
  """
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor. A kind outside `kinds/0` or a field
  this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields \\ %{}) do
    Payload.build(__MODULE__, [:revision, :at | @fields], Payload.stamped(fields), %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end
end
