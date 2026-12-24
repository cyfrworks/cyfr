# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.ScheduleAnswer do
  @moduledoc """
  A run of a schedule an app asked for ended with something new to say, on
  the app's own topic (`Cyfr.Bus.schedule_answers/2`): what
  `Opus.Schedules.Answer.item/2` reads of it, whole, as the app's page reads
  it. Published only after the end committed.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:answered]
  @fields [:schedule_id, :name, :ran_at, :ended, :value, :text]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind | @fields]

  @type kind :: :answered

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          schedule_id: String.t(),
          name: String.t(),
          ran_at: String.t(),
          ended: String.t(),
          value: term(),
          text: String.t()
        }

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor. A field this struct does not declare
  raises.
  """
  @spec new(Prima.Actor.t(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, fields) do
    Payload.build(__MODULE__, @fields, fields, %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, :answered, @kinds)
    })
  end
end
