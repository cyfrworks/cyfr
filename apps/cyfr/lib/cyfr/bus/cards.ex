# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.Cards do
  @moduledoc """
  A thread's cards moved: a `reset` on the `Cyfr.Bus.cards/2` topic of a
  binding (a workspace thread's id, or `daily`), its `id` the binding's
  subject, or on a shared thread's instance row
  (`Cyfr.Bus.shared_thread_cards/1`), whose payload names no athanor
  (`global/2`) and whose `id` is the thread's. The stream a canvas reads (`cards.changes`,
  `Cyfr.Providers.Cards`) answers it with a fresh picture, and the chat
  pane of that thread reads its cards again.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:reset]

  @enforce_keys [:athanor_id, :kind, :id]
  defstruct [:instance, :athanor_id, :kind, :id, :revision, :at]

  @type kind :: :reset

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t() | nil,
          kind: kind(),
          id: String.t(),
          revision: non_neg_integer(),
          at: DateTime.t()
        }

  @doc "The one kind: the binding's whole picture moved."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor. A kind outside `kinds/0` or a field
  this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields) do
    Payload.build(__MODULE__, [:revision, :at, :id], Payload.stamped(fields), %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end

  @doc """
  The payload of a shared thread's instance row, which names no athanor.
  A kind outside `kinds/0` or a field this struct does not declare raises.
  """
  @spec global(kind(), map() | keyword()) :: t()
  def global(kind, fields) do
    Payload.build(__MODULE__, [:revision, :at, :id], Payload.stamped(fields), %{
      athanor_id: nil,
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end
end
