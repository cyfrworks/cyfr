# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.Cards do
  @moduledoc """
  One item of a thread's cards, on the `Cyfr.Bus.cards/2` topic of its
  binding (a workspace thread's id, or `daily`), for the stream a canvas
  reads (`cards.changes`, `Cyfr.Providers.Cards`, which derives
  every item and names its fields) and for the chat pane of that thread,
  which reads its cards again when one arrives: a `card`, a `job`, a
  `file`, a `thread`, `removed` with the `id` of an item that left, or
  `reset` with the binding's subject when the whole picture moved. A
  field another kind carries is nil.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:card, :job, :file, :thread, :removed, :reset]
  # Every kind's fields, beside `id` (`Cyfr.Providers.Cards`'s
  # table says which kind carries which).
  @fields [:id | ~w(card_key title text params card_kind mark stands waits asks choices question
                     press answer inside after order done of jobs_more files_more made_at
                     closed_at card member status asked_at delivered_at ended_at post
                     stored_name name media_type size at_work open_more closed_more
                     jobs_more threads_more)a]
          |> Enum.uniq()

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind, :revision, :at | @fields]

  @type kind :: :card | :job | :file | :thread | :removed | :reset

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          revision: non_neg_integer(),
          at: DateTime.t()
        }

  @doc "The fields an item may carry beside its kind, `revision` and `at`."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc "The closed union: an item of the stream, its leaving, or the whole picture moved."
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
