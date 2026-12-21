# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Cache do
  @moduledoc """
  ETS-backed read-through cache with TTL support.

  A valid public API for ephemeral in-memory data: services may use
  `Arca.Cache` directly for short-lived, non-persistent state.

  Attacker-cardinality state does **not** belong here — request rate-limit
  counters live in `Prima.RateLimiter`'s own table, so a flood cannot evict
  sessions or OAuth state from this shared one. Eviction and expiry run on
  `Arca.Cache.Sweeper`'s timer, never on the `put/3` hot path.

  For persistent data, services call the appropriate `Arca.*Storage` module directly.

  Keys are tuples; the tenant-keyed shapes are built by `Arca.Cache.Keys`,
  an athanor's the CYFR's id around the athanor's own key, e.g.:
  - `{instance.id, {:entry_meta, "ath_…", "r:local.demo:0.1.0"}}`
  - `{:wasm_bytes, "sha256:…"}`
  """

  use Prima.InstanceParticipant

  require Logger

  @table_name :arca_cache
  @default_ttl_ms 60_000
  # A compile-time ceiling, not a knob: `compile_env` on a key no config
  # file sets is a constant that reads like something an operator can
  # tune. The byte budget in `Arca.Cache.Sweeper` is the tunable one.
  @max_entries 10_000

  @doc """
  Make sure the ETS cache table is up, whoever asks.

  The table is `Arca.Cache.Sweeper`'s, and only the sweeper's: an ETS
  table dies with the process that created it, so a caller that made one
  of its own would take the whole cache with it when it exits. Any other
  caller is therefore routed to the sweeper
  (`Arca.Cache.Sweeper.ensure_table/0`) rather than creating a table it
  would own — that is the difference between a cache the node keeps and
  one a transient request process happens to hold.

  A sweeper crash flushes the cache, which is harmless for a read-through
  entry: a miss re-derives it.
  """
  @spec init() :: :ok
  def init do
    cond do
      :ets.whereis(@table_name) != :undefined ->
        :ok

      self() == Process.whereis(Arca.Cache.Sweeper) ->
        :ets.new(@table_name, [
          :set,
          :public,
          :named_table,
          read_concurrency: true,
          # Written on hot paths (HTTP-stream chunks, session state, each
          # athanor's external tools) from many processes — without this,
          # every write takes a whole-table lock. The sibling limiter tables
          # set it too.
          write_concurrency: true
        ])

        :ok

      true ->
        # Answers `{:error, :cache_unavailable}` when no sweeper is running
        # at all; the cache is a read-through and a caller that cannot have
        # one carries on without it.
        _ = Arca.Cache.Sweeper.ensure_table()
        :ok
    end
  end

  @doc """
  Get a cached value by key.

  Returns `{:ok, value}` if the key exists and has not expired,
  or `:miss` if the key is absent or expired.
  """
  @spec get(term()) :: {:ok, term()} | :miss
  def get(key) do
    case :ets.lookup(@table_name, key) do
      [{^key, value, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:ok, value}
        else
          :ets.delete(@table_name, key)
          :miss
        end

      [] ->
        :miss
    end
  rescue
    ArgumentError ->
      Logger.warning(
        "[Arca.Cache] ETS table #{@table_name} not available during get(#{inspect(key)})"
      )

      :miss
  end

  @doc """
  Atomically get AND remove a cached value — `:ets.take/2`, one operation.

  For single-use state (OAuth pending records, one-shot tickets): a
  `get/1` followed by a separate delete leaves a window where two
  concurrent readers both see the value, which is exactly the replay the
  single-use contract exists to refuse.
  """
  @spec take(term()) :: {:ok, term()} | :miss
  def take(key) do
    case :ets.take(@table_name, key) do
      [{^key, value, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:ok, value}
        else
          :miss
        end

      [] ->
        :miss
    end
  rescue
    ArgumentError ->
      Logger.warning(
        "[Arca.Cache] ETS table #{@table_name} not available during take(#{inspect(key)})"
      )

      :miss
  end

  @doc """
  Cache a value with the default TTL (#{@default_ttl_ms}ms).
  """
  @spec put(term(), term()) :: :ok | {:error, :cache_unavailable}
  def put(key, value), do: put(key, value, @default_ttl_ms)

  @doc """
  Cache a value with a custom TTL in milliseconds.
  """
  @spec put(term(), term(), non_neg_integer()) :: :ok | {:error, :cache_unavailable}
  def put(key, value, ttl_ms) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    :ets.insert(@table_name, {key, value, expires_at})
    :ok
  rescue
    ArgumentError ->
      # Recreate through the supervised Sweeper, never from here: an
      # :ets.new in this rescue would make the CALLING request process the
      # table's owner, and the whole cache would vanish again when it exits.
      Logger.warning("[Arca.Cache] ETS table #{@table_name} missing during put, re-initializing")

      with :ok <- Arca.Cache.Sweeper.ensure_table() do
        try do
          expires_at = System.monotonic_time(:millisecond) + ttl_ms
          :ets.insert(@table_name, {key, value, expires_at})
          :ok
        rescue
          ArgumentError ->
            Logger.error(
              "[Arca.Cache] ETS table #{@table_name} re-initialization failed during put(#{inspect(key)})"
            )

            {:error, :cache_unavailable}
        end
      end
  end

  @doc """
  Replace the value of `key` by `fun` of the one kept, nil while none is,
  for `ttl_ms` from now, in one step: a value another process wrote
  meanwhile is given to `fun` again, so of two that add to one value neither
  loses the other's part. `fun` may therefore run more than once.
  """
  @spec update(term(), non_neg_integer(), (term() | nil -> term())) ::
          :ok | {:error, :cache_unavailable}
  def update(key, ttl_ms, fun) when is_function(fun, 1) do
    now = System.monotonic_time(:millisecond)

    replaced? =
      case :ets.lookup(@table_name, key) do
        [] ->
          :ets.insert_new(@table_name, {key, fun.(nil), now + ttl_ms})

        [{^key, value, expires_at}] ->
          next = fun.(if now < expires_at, do: value)

          # The row as read alone is replaced, by its key, value and expiry.
          :ets.select_replace(@table_name, [
            {{key, :"$1", :"$2"}, [{:"=:=", :"$1", {:const, value}}, {:"=:=", :"$2", expires_at}],
             [{{{:const, key}, {:const, next}, now + ttl_ms}}]}
          ]) == 1
      end

    if replaced?, do: :ok, else: update(key, ttl_ms, fun)
  rescue
    ArgumentError ->
      Logger.warning("[Arca.Cache] ETS table #{@table_name} not available during update")
      with :ok <- Arca.Cache.Sweeper.ensure_table(), do: put(key, fun.(nil), ttl_ms)
  end

  @doc """
  Match entries by key pattern, filtering out expired entries.

  The pattern is matched against the key portion of the ETS tuple.
  For example, `{:session, "user_1", :_}` matches all sessions for user_1.

  Returns a list of `{key, value}` tuples.
  """
  @spec match(term()) :: [{term(), term()}]
  def match(key_pattern) do
    now = System.monotonic_time(:millisecond)

    {active, expired} =
      :ets.match_object(@table_name, {key_pattern, :_, :_})
      |> Enum.split_with(fn {_key, _value, expires_at} -> now < expires_at end)

    # Clean up expired entries found during match
    for {key, _value, _expires_at} <- expired do
      :ets.delete(@table_name, key)
    end

    Enum.map(active, fn {key, value, _expires_at} -> {key, value} end)
  rescue
    ArgumentError ->
      Logger.warning(
        "[Arca.Cache] ETS table #{@table_name} not available during match(#{inspect(key_pattern)})"
      )

      []
  end

  @doc """
  Delete all entries matching the given key pattern.

  The pattern is matched against the key portion of the ETS tuple.
  For example, `{:session, "user_1", :_}` deletes all sessions for user_1.
  """
  @spec delete_match(term()) :: :ok
  def delete_match(key_pattern) do
    :ets.match_delete(@table_name, {key_pattern, :_, :_})
    :ok
  rescue
    ArgumentError ->
      Logger.warning(
        "[Arca.Cache] ETS table #{@table_name} not available during delete_match(#{inspect(key_pattern)})"
      )

      :ok
  end

  @doc """
  Atomically add `delta` to an existing integer entry, preserving its
  expiry. A missing entry stays missing — the next read-through
  recomputes — and a non-integer value is left untouched. Never extends
  a TTL: an expired-but-unswept entry is bumped in place and still reads
  as a miss.
  """
  @spec bump_existing(term(), integer()) :: :ok
  def bump_existing(key, delta) when is_integer(delta) do
    :ets.update_counter(@table_name, key, {2, delta})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Remove a cached value by key.
  """
  @spec invalidate(term()) :: :ok
  def invalidate(key) do
    :ets.delete(@table_name, key)
    :ok
  rescue
    ArgumentError ->
      Logger.warning(
        "[Arca.Cache] ETS table #{@table_name} not available during invalidate(#{inspect(key)})"
      )

      :ok
  end

  @doc """
  Delete every row of `instance`'s CYFR (`Arca.Cache.Keys.match_instance/1`),
  whichever opening of it wrote the row; another CYFR's rows and rows of
  verified content, which name no CYFR, stay. A row of a CYFR holds no
  activation, so an opening forgets what an earlier one cached before it
  serves, and reads nothing that opening knew.
  """
  @spec forget(Prima.Instance.t()) :: :ok
  def forget(%Prima.Instance{} = instance),
    do: Enum.each(Arca.Cache.Keys.match_instance(instance), &delete_match/1)

  @doc """
  The close of `instance`'s opening: its CYFR's rows are forgotten
  (`forget/1`), unless another opening of the CYFR is open here
  (`Arca.Instance.lookup/1`), whose rows they now are.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{id: id, activation: activation} = instance) do
    case Arca.Instance.lookup(id) do
      {:ok, %Prima.Instance{activation: ^activation}} -> forget(instance)
      {:ok, %Prima.Instance{}} -> :ok
      :none -> forget(instance)
    end
  end

  @doc false
  def table_name, do: @table_name

  @doc false
  def max_entries, do: @max_entries
end
