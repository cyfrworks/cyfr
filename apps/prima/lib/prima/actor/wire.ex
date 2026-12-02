# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Actor.Wire do
  @moduledoc """
  An actor as an assignment carries it to a worker and back: its four
  wire members (`Prima.Actor.to_wire/1`) and nothing else.

  It is not a live actor. It names no CYFR, no athanor, no scope and no
  system authority, so no Arca facade and no bus topic takes it, and
  nothing makes a `Prima.Actor` from it: the worker reads it, and the
  control plane, which verifies an assignment, acts under the actor it
  admitted the attempt with, never one rebuilt from the wire.
  """

  defstruct user_id: nil, request_id: nil, client_ip: nil, authenticated: false

  @type t :: %__MODULE__{
          user_id: String.t() | nil,
          request_id: String.t() | nil,
          client_ip: String.t() | nil,
          authenticated: boolean()
        }
end
