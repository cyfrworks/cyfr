# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.ScheduleAnswer do
  @moduledoc """
  The last answer a schedule an app asked for stands at, on the app's own
  topic (`Cyfr.Bus.schedule_answers/2`): `answered`, with what
  `Opus.Schedules.Answer.item/2` reads of it, whole, as the app's page reads
  it, or `removed`, with its `schedule_id` alone, once nothing of the
  schedule stands. Published only after the write committed, under the
  schedule's lock (`Cyfr.Bus.Schedules.serialized/3`) and by what stands
  then, so none is told after its removal or after a newer one.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:answered, :removed]
  @fields [:schedule_id, :name, :ran_at, :ended, :value, :text]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind | @fields]

  @type kind :: :answered | :removed

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          schedule_id: String.t(),
          name: String.t() | nil,
          ran_at: String.t() | nil,
          ended: String.t() | nil,
          value: term(),
          text: String.t() | nil
        }

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor. A kind outside `kinds/0` or a field
  this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields) do
    Payload.build(__MODULE__, @fields, fields, %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end

  @doc """
  Publish `payload` to the app that asked for the schedule `row`, on the
  topic of its publisher and name in the row's athanor: nothing when no app
  did.
  """
  @spec tell(Prima.Actor.t(), map(), t()) :: :ok | {:error, term()}
  def tell(%Prima.Actor{} = actor, %{set_by: "tincture:" <> app}, %__MODULE__{} = payload) do
    with {:ok, %{namespace: publisher, name: name}} <-
           Prima.EntryRef.normalize_flexible("t:" <> app) do
      scope = Arca.FrameState.tincture_scope(actor, publisher, name)
      Cyfr.Bus.broadcast(actor, Cyfr.Bus.schedule_answers(actor, scope), payload)
    end
  end

  def tell(%Prima.Actor{}, %{set_by: _no_app}, %__MODULE__{}), do: :ok
end
