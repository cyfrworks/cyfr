# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.Request do
  @moduledoc """
  One `/mcp` request answered, on `Cyfr.Bus.requests/1`: the call log it
  was recorded in grew. The host's bridge builds it from the transport's
  request telemetry.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:logged]
  @fields [:request_id, :method, :tool, :action, :status, :duration_ms]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind | @fields]

  @type kind :: :logged

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind(),
          request_id: String.t() | nil,
          method: String.t() | nil,
          tool: String.t() | nil,
          action: String.t() | nil,
          status: atom() | nil,
          duration_ms: non_neg_integer() | nil
        }

  @doc "The closed union of what this payload says happened."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The payload for `actor`'s athanor. A kind outside `kinds/0` or a field
  this struct does not declare raises.
  """
  @spec new(Prima.Actor.t(), kind(), map() | keyword()) :: t()
  def new(%Prima.Actor{} = actor, kind, fields \\ %{}) do
    Payload.build(__MODULE__, @fields, fields, %{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds)
    })
  end
end
