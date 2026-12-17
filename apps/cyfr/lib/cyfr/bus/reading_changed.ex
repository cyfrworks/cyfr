# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.ReadingChanged do
  @moduledoc """
  A person's time zone moved, on the global `Cyfr.Bus.reading/1` topic
  keyed by the person: the browser of the screen they opened last reported
  another zone, which now reads their one day (`Aqua.Reading`,
  `Aqua.Day`). Each of their screens says that day from then on.
  Published by the writer after the write committed.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:changed]

  @enforce_keys [:kind, :user_id, :time_zone]
  defstruct [:instance, :kind, :user_id, :time_zone]

  @type kind :: :changed
  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          kind: kind(),
          user_id: String.t(),
          time_zone: String.t()
        }

  @doc "The one kind: the zone changed."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "`user_id`'s time zone is now `time_zone`."
  @spec new(String.t(), String.t()) :: t()
  def new(user_id, time_zone) when is_binary(user_id) and is_binary(time_zone),
    do: %__MODULE__{
      kind: Payload.kind!(__MODULE__, :changed, @kinds),
      user_id: user_id,
      time_zone: time_zone
    }
end
