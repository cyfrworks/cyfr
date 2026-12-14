# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Authority.Budget do
  @moduledoc """
  The root-keyed invoke budget: how many children and tool calls, called
  or spawned, a root's tree may have in flight at once. The root itself
  holds none of it.

  An Authority names its budget by *identity* — `%Budget{id, cap}` — and
  the count lives wherever that id is charged. The struct is plain data:
  it crosses the wire, and a copy is the same budget.
  """

  @type t :: %__MODULE__{id: String.t(), cap: non_neg_integer()}
  @enforce_keys [:id, :cap]
  defstruct [:id, :cap]

  @doc """
  A budget of `cap` slots, under a fresh id, counting from nothing in
  flight.
  """
  @spec new(non_neg_integer()) :: t()
  def new(cap) when is_integer(cap) and cap >= 0 do
    %__MODULE__{id: Prima.UUID7.generate_id("bgt"), cap: cap}
  end
end
