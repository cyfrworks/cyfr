# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.InstanceEvent do
  @moduledoc """
  An opening of a CYFR changed, on the host topic `Cyfr.Bus.instances/0`:
  `:opened` once its gate opens, `:closing` when its gate turns to close,
  and `:closed` once the opening has ended. The instance names the CYFR
  and the opening; no CYFR's data crosses it, and publishing it checks
  out no database connection.
  """

  alias Cyfr.Bus.Payload

  @kinds [:opened, :closing, :closed]

  @enforce_keys [:kind, :instance]
  defstruct [:kind, :instance]

  @type kind :: :opened | :closing | :closed
  @type t :: %__MODULE__{kind: kind(), instance: Prima.Instance.t()}

  @doc "The closed union: opened, closing, closed."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The event `kind` of `instance`'s opening."
  @spec new(kind(), Prima.Instance.t()) :: t()
  def new(kind, %Prima.Instance{} = instance),
    do: %__MODULE__{kind: Payload.kind!(__MODULE__, kind, @kinds), instance: instance}
end
