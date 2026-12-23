# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Origin do
  @moduledoc """
  How a run started, set by the admission path that starts it and never by
  the credential it carries. The enum is closed:

    * `interactive` — a person acting on an interactive surface: Prism
      under a session, or a paired device.
    * `programmatic` — a call over the HTTP API or MCP, whatever credential
      is behind it.
    * `schedule` — a scheduler's fire.
    * `webhook` — a delivery to a webhook.

  The wire spelling of each is its name. Children inherit their root's
  origin. Origin decides how a run's question is asked: an `interactive`
  run is watched, and its question waits on a card its person answers;
  a run of any other origin is unwatched, and a question its person's
  standing answers do not settle ends it, answered `asked`. It admits or
  refuses no run, since a run reaches what its manifest declares whatever
  started it. The few acts that only a person's own surface may make read
  the path from it: an Aqua line of a schedule (`Opus.Schedules.Provider`)
  and a watch of Aqua's browser, a page's alone (`Opus.Browser.watch/4`).
  """

  @origins [:interactive, :programmatic, :schedule, :webhook]
  @by_spelling Map.new(@origins, &{Atom.to_string(&1), &1})

  @type t :: :interactive | :programmatic | :schedule | :webhook

  @doc "The four origins, in their fixed order."
  @spec values() :: [t()]
  def values, do: @origins

  @doc "The four wire spellings, in the same order."
  @spec spellings() :: [String.t()]
  def spellings, do: Enum.map(@origins, &Atom.to_string/1)

  @doc "Whether `value` is an origin."
  @spec origin?(term()) :: boolean()
  def origin?(value), do: value in @origins

  @doc """
  The lesser of two origins by their wire spellings, for work that may be of
  either: `interactive` is the most, a `schedule` less, and `programmatic` and
  `webhook`, which nobody watches or set for a time, the least; `one` of two
  alike.
  """
  @spec lesser(String.t(), String.t()) :: String.t()
  def lesser(one, other), do: if(rank(other) < rank(one), do: other, else: one)

  defp rank("interactive"), do: 2
  defp rank("schedule"), do: 1
  defp rank(_programmatic_or_webhook), do: 0

  @doc "An origin's wire spelling."
  @spec to_wire(t()) :: String.t()
  def to_wire(origin) when origin in @origins, do: Atom.to_string(origin)

  @doc "The origin a wire spelling names; any other value is refused."
  @spec from_wire(term()) :: {:ok, t()} | {:error, {:unknown_origin, term()}}
  def from_wire(spelling) do
    case Map.fetch(@by_spelling, spelling) do
      {:ok, origin} -> {:ok, origin}
      :error -> {:error, {:unknown_origin, spelling}}
    end
  end
end
