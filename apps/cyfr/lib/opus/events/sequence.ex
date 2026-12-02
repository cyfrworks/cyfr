# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Events.Sequence do
  @moduledoc """
  The delta counters of an execution stream, one per durable prefix.

  A durable event is numbered by the row (`executions.event_seq`); a
  delta between two durable events rides a sub-sequence under the last
  durable number — `<durable>.<n>`, `n` starting at 1 for each new
  durable prefix — and is never replayed after a restart. The counter
  is keyed by `{cyfr_id, execution_id, durable}`: a prefix already
  emitted keeps its count whatever is published later for an older one,
  every emitter under one root shares the numbering, and a run of the
  same id in another CYFR numbers its own. `next/3` is a single atomic
  ETS increment; `forget/2` retires every prefix of a finished stream.
  Each takes the CYFR the stream belongs to; every opening of one CYFR
  shares its counters, as it shares its file.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  The next delta number under `durable` for `instance`'s `execution_id`,
  starting at 1.
  Raises when the counter table is absent: a delta is never numbered
  outside the stream's one counter.
  """
  @spec next(Prima.Instance.t(), String.t(), non_neg_integer()) :: pos_integer()
  def next(%Prima.Instance{id: cyfr}, execution_id, durable)
      when is_binary(execution_id) and is_integer(durable) do
    key = {cyfr, execution_id, durable}

    case :ets.update_counter(@table, key, {2, 1}, {key, 0}) do
      n when is_integer(n) and n > 0 -> n
    end
  end

  @doc """
  Drop a finished stream's counters, every prefix. Called from the
  stream's terminal publication — the last event this id ever numbers —
  after its row committed and before what its end cleans up, so it never
  raises: a table that is absent, its owner restarting, holds no counters
  to drop, and the call logs that and answers `:ok`.
  """
  @spec forget(Prima.Instance.t(), String.t()) :: :ok
  def forget(%Prima.Instance{id: cyfr}, execution_id) when is_binary(execution_id) do
    case :ets.whereis(@table) do
      :undefined -> absent(execution_id)
      table -> drop(table, cyfr, execution_id)
    end
  end

  # The owner can exit between the lookup above and this delete, and the
  # table goes with it: a table that is gone holds nothing to drop. Any
  # other failure raises.
  defp drop(table, cyfr, execution_id) do
    :ets.match_delete(table, {{cyfr, execution_id, :_}, :_})
    :ok
  rescue
    error in ArgumentError ->
      if :ets.info(table) == :undefined,
        do: absent(execution_id),
        else: reraise(error, __STACKTRACE__)
  end

  defp absent(execution_id) do
    Logger.warning(
      "[Opus.Events.Sequence] no counter table to retire #{execution_id}'s counters from: " <>
        "its owner is restarting"
    )

    :ok
  end

  @doc """
  Raise the counter of `instance`'s `{execution_id, durable}` to at least `floor` —
  never lower it. A buffer resuming from its cache floors the prefix it
  last numbered, so a counter table that restarted mid-run does not
  re-number under deltas already in the replay window.
  """
  @spec reseed(Prima.Instance.t(), String.t(), non_neg_integer(), non_neg_integer()) :: :ok
  def reseed(%Prima.Instance{id: cyfr}, execution_id, durable, floor)
      when is_binary(execution_id) and is_integer(durable) and is_integer(floor) and floor >= 0 do
    key = {cyfr, execution_id, durable}

    # A tuple in a match specification's body is an expression, so the key
    # is written back as a constant.
    unless :ets.insert_new(@table, {key, floor}) do
      :ets.select_replace(@table, [
        {{key, :"$1"}, [{:<, :"$1", floor}], [{{{:const, key}, floor}}]}
      ])
    end

    :ok
  end

  @impl true
  def init(:ok) do
    # Written from the guest's own process on every emit, so both
    # concurrency flags — the same posture as the other hot counter tables.
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}}
  end

  @impl true
  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end
end
