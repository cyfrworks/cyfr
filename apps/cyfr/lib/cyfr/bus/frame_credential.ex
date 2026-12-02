# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.FrameCredential do
  @moduledoc """
  A frame credential of one person was suspended or revoked, on the global
  `Cyfr.Bus.frame_credentials/1` topic keyed by the person: a stream held
  open under that credential ends at once. `id` is the
  credential's row id, never its bearer.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:suspended, :revoked]

  @enforce_keys [:kind, :user_id, :id]
  defstruct [:instance, :kind, :user_id, :id]

  @type kind :: :suspended | :revoked
  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          kind: kind(),
          user_id: String.t(),
          id: String.t()
        }

  @doc "The closed union of what happened to the credential."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The frame credential `id` of `user_id` was suspended or revoked; a kind outside `kinds/0` raises."
  @spec new(kind(), String.t(), String.t()) :: t()
  def new(kind, user_id, id) when is_binary(user_id) and is_binary(id),
    do: %__MODULE__{
      kind: Payload.kind!(__MODULE__, kind, @kinds),
      user_id: user_id,
      id: id
    }
end
