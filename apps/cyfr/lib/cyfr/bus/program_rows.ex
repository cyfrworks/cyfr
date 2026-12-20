# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.ProgramRows do
  @moduledoc """
  The athanor's programs changed, on `Cyfr.Bus.program_rows/1`: a row
  written, the tool list of a program CYFR talks MCP to moved, or an
  install or update of a brain's program began or what it last failed with
  ended (`Opus.Brain`). Readers re-read them; an MCP listener tells its client `tools/list_changed`.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [:changed]
  @fields []

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind | @fields]

  @type kind :: :changed

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t(),
          kind: kind()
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
