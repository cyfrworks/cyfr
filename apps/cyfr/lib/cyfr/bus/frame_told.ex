# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.FrameTold do
  @moduledoc """
  A frame told the other open frames of its scope something: `value`,
  from the person `from`, by the connection `sender`, which never hears
  it back however late it arrives. Never stored. An own thread's or the shelf's
  scope rides the tenant `Cyfr.Bus.frame_told/2` topic; a shared thread's
  rides its instance row (`Cyfr.Bus.shared_thread_told/1`), whose payload
  names no athanor (`global/2`). The stream a page reads (`frame.told`)
  forwards it as one item.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:told]
  @fields [:scope, :value, :from, :sender, :revision, :at]

  @enforce_keys [:athanor_id, :kind, :scope, :from]
  defstruct [:instance, :athanor_id, :kind, :scope, :value, :from, :sender, :revision, :at]

  @type kind :: :told

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t() | nil,
          kind: kind(),
          scope: String.t(),
          value: term(),
          from: String.t(),
          sender: pid() | nil,
          revision: non_neg_integer(),
          at: DateTime.t()
        }

  @doc "The one kind: a frame told."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor, on a tenant row. A kind outside
  `kinds/0` or a field this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields) do
    Payload.build(__MODULE__, @fields, Payload.stamped(fields), %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end

  @doc """
  The payload of an instance row (a shared thread's tells), which names no
  athanor. A kind outside `kinds/0` or a field this struct does not
  declare raises.
  """
  @spec global(kind(), map() | keyword()) :: t()
  def global(kind, fields) do
    Payload.build(__MODULE__, @fields, Payload.stamped(fields), %{
      athanor_id: nil,
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end
end
