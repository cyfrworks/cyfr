# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.ScheduleTurnDue do
  @moduledoc """
  Something a schedule says into its thread may be sent, on the global
  `Cyfr.Bus.schedule_turns/0`: a schedule holding a line for Aqua was
  claimed for one of its due times, or a run of a schedule an agent set
  ended, each published once the write committed, or a thread that was too
  busy for such an end is at rest.

  It names the athanor alone. The claimed occurrence and the schedule's own
  row are the records of what there is to send; this only wakes the
  consumer (`Aqua.ScheduleTurns`), so a peer that hears it finds none of its
  own and writes nothing. A lost one loses nothing: the consumer reads them
  on a tick too.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:due]

  @enforce_keys [:kind, :athanor_id]
  defstruct [:instance, :kind, :athanor_id]

  @type kind :: :due

  @type t :: %__MODULE__{instance: Prima.Instance.t() | nil, kind: kind(), athanor_id: String.t()}

  @doc "The closed union: something may be sent."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "What may be sent in `actor`'s athanor."
  @spec new(Prima.Actor.t()) :: t()
  def new(%Prima.Actor{} = actor) do
    %__MODULE__{
      kind: Payload.kind!(__MODULE__, :due, @kinds),
      athanor_id: Payload.athanor!(actor)
    }
  end
end
