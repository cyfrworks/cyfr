# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.InstanceParticipant do
  @moduledoc """
  A module that holds something of an opening of a CYFR (`Prima.Instance`)
  which that opening's close must wait for, settle or delete.

  `use Prima.InstanceParticipant` makes a module one, with defaults that
  hold nothing: no outstanding work, nothing to quiesce, flush or delete,
  and no work due. A participant overrides the callbacks for what it does
  hold; each callback is given the opening it is asked about, and answers
  for that opening alone, never for another opening of the same CYFR.

    * `c:outstanding/1` — the work a close must wait for before it ends
      the opening: each element names one piece, for the close's report.
    * `c:quiesce/1` — at an operator's close, end the work of the opening
      that resumes at its next opening; `:ok` once it is ended.
    * `c:flush/1` — write and settle what the opening holds, and delete
      nothing: the close's first phase, which a failed close can still
      return from with the opening whole.
    * `c:close/1` — delete only what belongs to that activation: the
      close's second phase.
    * `c:wake_at/1` — the earliest time the opening has work due, or nil
      for none: when a closed CYFR must open again.

  Each application names every module of its that is one in its top
  module's `participants/0`; the composition root hands the lists to the
  owner of the openings. Arca and Sanctum, which never name the host,
  declare theirs the same way.
  """

  @callback outstanding(Prima.Instance.t()) :: [term()]
  @callback quiesce(Prima.Instance.t()) :: :ok
  @callback flush(Prima.Instance.t()) :: :ok | {:error, term()}
  @callback close(Prima.Instance.t()) :: :ok
  @callback wake_at(Prima.Instance.t()) :: DateTime.t() | nil

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour Prima.InstanceParticipant

      @impl Prima.InstanceParticipant
      def outstanding(%Prima.Instance{}), do: []

      @impl Prima.InstanceParticipant
      def quiesce(%Prima.Instance{}), do: :ok

      @impl Prima.InstanceParticipant
      def flush(%Prima.Instance{}), do: :ok

      @impl Prima.InstanceParticipant
      def close(%Prima.Instance{}), do: :ok

      @impl Prima.InstanceParticipant
      def wake_at(%Prima.Instance{}), do: nil

      defoverridable outstanding: 1, quiesce: 1, flush: 1, close: 1, wake_at: 1
    end
  end
end
