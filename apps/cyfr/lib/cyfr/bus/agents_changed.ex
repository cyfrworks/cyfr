# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.AgentsChanged do
  @moduledoc """
  Aqua or a crew member of the athanor changed, on `Cyfr.Bus.agents/1`, once
  the agents index's rewrite committed (`Aqua.Files.Index`): one made,
  edited, reset or dropped, Aqua's crew member chosen among them; or the key
  one runs on was refused by its provider, or taken again (`Aqua.Models.heard/5`).
  It names nothing: a reader reads the agents again.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:changed]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind]

  @type kind :: :changed

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind()
        }

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The payload for `actor`'s athanor."
  @spec new(Prima.Actor.t()) :: t()
  def new(%Prima.Actor{} = actor) do
    Payload.build(__MODULE__, [], %{}, %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, :changed, @kinds)
    })
  end
end
