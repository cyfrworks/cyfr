# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Cache.Sweeper do
  @moduledoc """
  Periodic sweeper that removes expired entries from the Arca.Cache ETS table.

  Sweeps expired cache entries every 60 seconds.
  `Prima.RateLimiter` owns its separate table and sweeper.
  """

  use GenServer
  require Logger

  @sweep_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Recreate the cache table from THIS supervised process.

  `Arca.Cache.put/3` calls this when the table is missing. Creating the
  table from the caller instead would make that transient request process
  the table's owner — the whole cache would die again with it.
  """
  @spec ensure_table() :: :ok | {:error, :cache_unavailable}
  def ensure_table do
    GenServer.call(__MODULE__, :ensure_table)
  catch
    :exit, _ -> {:error, :cache_unavailable}
  end

  @impl true
  def init(_opts) do
    # The table's one creation path at boot (Cyfr.Application deliberately
    # does not own it) — `ensure_table/0` stays the recovery path.
    Arca.Cache.init()
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:ensure_table, _from, state) do
    Arca.Cache.init()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  @impl true
  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @doc """
  Run a sweep immediately: remove expired entries, then enforce the size cap
  as a backstop. Returns the number of expired entries removed.

  Both run here, off the `Arca.Cache.put/3` hot path — a request never pays for
  an O(n) eviction scan. With attacker-cardinality counters moved to
  `Prima.RateLimiter`, the cap is a defense-in-depth bound, not a load-bearing
  eviction path.
  """
  @spec sweep() :: non_neg_integer()
  def sweep do
    table = Arca.Cache.table_name()
    now = System.monotonic_time(:millisecond)

    expired =
      :ets.foldl(
        fn {_key, _value, expires_at} = entry, count ->
          if now >= expires_at do
            :ets.delete_object(table, entry)
            count + 1
          else
            count
          end
        end,
        0,
        table
      )

    enforce_cap(table, Arca.Cache.max_entries())
    enforce_binary_budget(table)
    expired
  rescue
    e in ArgumentError ->
      Logger.warning("[Arca.Cache.Sweeper] Sweep failed: #{Exception.message(e)}")
      0
  end

  # Protect sign-in state and scan locks from capacity eviction, by the
  # kind of their key: removing them can interrupt a sign-in or admit a
  # duplicate scan. The sign-in state spared is what a signed-in person or
  # a paired device holds between two requests: an OAuth return's pending
  # grant, a device's session ticket, the login page's passkey ticket, and
  # the established-caller memo. A sign-in request and its new-passkey wait
  # are not spared: anyone with no account makes them, bounded per address
  # alone, and the cap is the table's bound; evicted, the person is asked
  # again. Nor is a registry signature's nonce: its answer needs the
  # request it names, which is evictable beside it.
  @protected_kinds [
    :vault_oauth_pending,
    :device_ticket,
    :login_passkey_ticket,
    :established,
    :tincture_scan_running
  ]

  # After expired rows are gone, if the table is still over the cap, drop the
  # nearest-to-expiry rows down to it — never the protected auth state; a
  # cap breach evicts caches, not credentials in flight. Runs at most once
  # per interval.
  defp enforce_cap(table, max) do
    size = :ets.info(table, :size)

    if is_integer(size) and size > max do
      table
      |> :ets.tab2list()
      |> Enum.reject(fn {key, _value, _expires_at} -> protected?(key) end)
      |> Enum.sort_by(fn {_key, _value, expires_at} -> expires_at end)
      |> Enum.take(size - max)
      |> Enum.each(fn {key, _value, _expires_at} -> :ets.delete(table, key) end)
    end
  end

  # A key of one CYFR's thing is its id around the key's own shape
  # (`Arca.Cache.Keys`, `Sanctum.CyfrCache`): its kind is the inner key's
  # head. Any other key's kind is its own head.
  defp protected?({id, inner}) when is_binary(id), do: kind(inner) in @protected_kinds
  defp protected?(key), do: kind(key) in @protected_kinds

  defp kind(key) when is_tuple(key) and tuple_size(key) > 0, do: elem(key, 0)
  defp kind(key) when is_atom(key), do: key
  defp kind(_key), do: nil

  # The entry cap counts rows, not bytes — 10k multi-MB WASM blobs is a very
  # different table than 10k session rows. Binary values get their own byte
  # budget, evicting nearest-to-expiry first. Non-binary values are left to
  # the entry cap.
  defp enforce_binary_budget(table) do
    budget = Application.get_env(:arca, :cache_max_binary_bytes, 268_435_456)

    # Apply protected-key exclusions to the byte budget as well.
    binaries =
      :ets.foldl(
        fn
          {key, value, expires_at}, acc when is_binary(value) ->
            if protected?(key), do: acc, else: [{key, byte_size(value), expires_at} | acc]

          _entry, acc ->
            acc
        end,
        [],
        table
      )

    total = Enum.reduce(binaries, 0, fn {_k, size, _e}, acc -> acc + size end)

    if total > budget do
      binaries
      |> Enum.sort_by(fn {_key, _size, expires_at} -> expires_at end)
      |> Enum.reduce_while(total, fn {key, size, _expires_at}, remaining ->
        if remaining > budget do
          :ets.delete(table, key)
          {:cont, remaining - size}
        else
          {:halt, remaining}
        end
      end)
    end
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
