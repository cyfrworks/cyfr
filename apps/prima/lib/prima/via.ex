# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Via do
  @moduledoc """
  The door a call came in by, set by the adapter that received the
  request and never by the caller. The list is closed:

    * `mcp` — `/mcp`: its router, its refusals before the gate and its
      subscriptions' stream opens.
    * `api` — the HTTP API's run event route.
    * `device` — the device channel.
    * `frame` — tincture routes and the frame socket.
    * `webhook` — webhooks.
    * `schedule` — a schedule's fire and a scheduled turn.
    * `screen` — Prism's console and its stream opens.
    * `assistant` — Aqua's own external calls.
    * `turn` — a call inside an Aqua turn.
    * `run` — a reagent's call through the HostAPI.
    * `system` — CYFR's own work, such as sweeps, retention, write-back and
      health checks, which no caller's door starts.

  The wire spelling of each is its name. Every context carries one
  (`Sanctum.Context`): `values/0` is what a context may carry, and
  `doors/0`, the same without `system`, is all the call log, its check and
  the decision record accept. A context marked `system` that reaches the
  call log is refused: work no door started has no call to record.

  An adapter that makes a call with a context it was handed stamps its own
  door on that context first (`Aqua.Ops` `assistant` and `turn`,
  `PrismWeb.Ops` `screen`, `Opus.Host.Children` `run`), so a borrowed
  context never carries another entry's door into a row.
  """

  @doors [:mcp, :api, :device, :frame, :webhook, :schedule, :screen, :assistant, :turn, :run]
  @values @doors ++ [:system]

  @type door ::
          :mcp
          | :api
          | :device
          | :frame
          | :webhook
          | :schedule
          | :screen
          | :assistant
          | :turn
          | :run
  @type t :: door() | :system

  @doc "The ten doors a call row may name, in their fixed order."
  @spec doors() :: [door()]
  def doors, do: @doors

  @doc "The doors and `system`: every value a context may carry."
  @spec values() :: [t()]
  def values, do: @values

  @doc "A value's wire spelling."
  @spec to_wire(t()) :: String.t()
  def to_wire(via) when via in @values, do: Atom.to_string(via)
end
