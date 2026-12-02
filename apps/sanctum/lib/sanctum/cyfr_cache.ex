# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.CyfrCache do
  @moduledoc """
  `Arca.Cache` for a CYFR's own short-lived state, held for one opening.

  A row is keyed `{instance.id, key}` and its value is
  `{instance.activation, value}`. A read made for another activation than
  the one the row was written under answers `:miss`, so an ended opening's
  ticket, challenge or memo is never served to a later one, nor a later
  one's to a caller still holding the ended one. A write replaces the row
  whatever activation wrote it.
  """

  @doc "Hold `value` under `key` for this opening, for `ttl_ms`."
  @spec put(Prima.Instance.t(), term(), term(), non_neg_integer()) ::
          :ok | {:error, :cache_unavailable}
  def put(%Prima.Instance{id: id, activation: activation}, key, value, ttl_ms),
    do: Arca.Cache.put({id, key}, {activation, value}, ttl_ms)

  @doc "`{:ok, value}` held under `key` by this opening, or `:miss`."
  @spec get(Prima.Instance.t(), term()) :: {:ok, term()} | :miss
  def get(%Prima.Instance{id: id, activation: activation}, key),
    do: ours(Arca.Cache.get({id, key}), activation)

  @doc """
  Take the value held under `key` by this opening at most once: `{:ok,
  value}` or `:miss`. A row of another activation is consumed and is a miss.
  """
  @spec take(Prima.Instance.t(), term()) :: {:ok, term()} | :miss
  def take(%Prima.Instance{id: id, activation: activation}, key),
    do: ours(Arca.Cache.take({id, key}), activation)

  @doc """
  The rows whose key matches `pattern` (an `Arca.Cache.match/1` pattern
  over the key beside the CYFR's id) that this opening holds, as `{key,
  value}`.
  """
  @spec match(Prima.Instance.t(), term()) :: [{term(), term()}]
  def match(%Prima.Instance{id: id, activation: activation}, pattern) do
    for {{^id, key}, {^activation, value}} <- Arca.Cache.match({id, pattern}), do: {key, value}
  end

  @doc "Drop the row under `key`, whichever activation wrote it."
  @spec invalidate(Prima.Instance.t(), term()) :: :ok
  def invalidate(%Prima.Instance{id: id}, key), do: Arca.Cache.invalidate({id, key})

  defp ours({:ok, {activation, value}}, activation), do: {:ok, value}
  defp ours(_miss_or_other, _activation), do: :miss
end
