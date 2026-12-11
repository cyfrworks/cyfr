# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: a filesystem's free space, read for the
# storage reserve on the host's own paths, outside every athanor's tree.
defmodule Cyfr.StorageReserve.Readings do
  @moduledoc """
  The filesystem as every opening's storage reserve monitor
  (`Cyfr.StorageReserve`) reads it on a machine of many CYFRs: while
  readings succeed, one free-space reading of each filesystem an
  interval, however many monitors read paths on it.

  Every reading is made in the monitor's own process, as by
  `Cyfr.StorageReserve.Disk`; what is shared is a table of successful
  readings, keyed by the interval (the monotonic clock in steps of the
  monitors' poll interval, on whose boundaries each monitor polls) and the
  path's filesystem, told by its identity as the monitor tells
  filesystems apart (`Cyfr.StorageReserve.Disk.device/1`). The first
  monitor in an interval to claim a filesystem reads it. One that finds
  it claimed waits for that reading, at most one reading's bound, and
  answers it. A reading that fails or raises is its reader's alone, and
  every monitor reads that filesystem for itself for the rest of the
  interval; so does every monitor after a claim left unanswered past the
  bound, its reader slow or gone, until that reading succeeds. A path whose
  identity cannot be read is read alone. So a fault of one reading, or a
  slow filesystem, reaches only the monitors that read it, as each did
  alone before.

  The table's owner, this module's process, holds nothing else and does
  nothing; it starts after the CYFRs open and before nothing that needs
  it. Without the table, before it starts, or while it restarts, each
  monitor reads alone.
  """

  @behaviour Cyfr.StorageReserve.Disk

  use GenServer

  alias Cyfr.StorageReserve.Disk

  # The monitors' poll interval (`Cyfr.StorageReserve`).
  @interval_ms 5_000
  # One reading's bound (Disk's), past which a claimed reading is late.
  @wait_ms 2_000
  # How often a monitor waiting for a claimed reading looks for it.
  @look_ms 5

  @doc """
  Start the table's owner. Options: `:name`, the table's and the
  process's (default this module).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, name, name: name)
  end

  @doc "The monitors' poll interval, whose boundaries they poll on."
  @spec interval_ms() :: pos_integer()
  def interval_ms, do: @interval_ms

  @doc "The free bytes of `path`'s filesystem, read once an interval while readings succeed."
  @impl Disk
  def free_bytes(path) when is_binary(path), do: free_bytes(path, [])

  @doc """
  As `free_bytes/1`, with `opts`: `:table` (this module), `:disk` (the
  filesystem's module, `Cyfr.StorageReserve.Disk`) and `:interval` (a
  function answering the current interval's number, by default the
  monotonic clock in #{@interval_ms} ms steps).
  """
  @spec free_bytes(Path.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def free_bytes(path, opts) when is_binary(path) and is_list(opts) do
    table = Keyword.get(opts, :table, __MODULE__)
    disk = Keyword.get(opts, :disk, Disk)

    case filesystem(disk, path) do
      {:ok, filesystem} ->
        key = {Keyword.get(opts, :interval, &interval/0).(), filesystem}
        shared(table, key, fn -> disk.free_bytes(path) end)

      :unknown ->
        disk.free_bytes(path)
    end
  end

  @impl Disk
  defdelegate device(path), to: Disk

  @impl Disk
  defdelegate allocate(file, bytes), to: Disk

  @impl GenServer
  def init(name) do
    _table = :ets.new(name, [:named_table, :public, :set, read_concurrency: true])
    {:ok, name}
  end

  # A stray message is dropped.
  @impl GenServer
  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  defp interval, do: Integer.floor_div(System.monotonic_time(:millisecond), @interval_ms)

  defp filesystem(disk, path) do
    case disk.device(path) do
      {:ok, device} -> {:ok, device}
      _unread -> :unknown
    end
  end

  # The interval's reading of the filesystem: kept, claimed by another
  # monitor and awaited, or read here.
  defp shared(table, key, read) do
    case look(table, key) do
      {:ok, _free} = kept ->
        kept

      :reading ->
        awaited(table, key, read, System.monotonic_time(:millisecond) + @wait_ms)

      :absent ->
        if claim(table, key), do: claimed(table, key, read), else: shared(table, key, read)

      _alone_or_no_table ->
        read.()
    end
  end

  # Read by the claimant: a success is kept for the interval, anything
  # else, a raise included, leaves the interval to each monitor alone.
  defp claimed(table, key, read) do
    case read.() do
      {:ok, free} = reading when is_integer(free) ->
        keep(table, key, reading)
        reading

      other ->
        keep(table, key, :alone)
        other
    end
  catch
    kind, reason ->
      keep(table, key, :alone)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Awaited until `deadline`; a reading still claimed then is late.
  defp awaited(table, key, read, deadline) do
    case look(table, key) do
      {:ok, _free} = kept ->
        kept

      :reading ->
        if System.monotonic_time(:millisecond) < deadline do
          # sleep-ok: the claimant's reading is a fork in another process, which announces it to no one
          Process.sleep(@look_ms)
          awaited(table, key, read, deadline)
        else
          late(table, key)
          read.()
        end

      _failed_late_or_gone ->
        read.()
    end
  end

  # A claim not answered within the bound, its reader slow or gone, leaves
  # the rest of the interval to each monitor alone, so none waits twice.
  defp late(table, key) do
    _late = :ets.select_replace(table, [{{key, :reading}, [], [{{{:const, key}, :alone}}]}])
  rescue
    ArgumentError -> 0
  end

  defp look(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> value
      [] -> :absent
    end
  rescue
    ArgumentError -> :no_table
  end

  # The first claim of an interval drops the earlier intervals' entries.
  defp claim(table, {now, _filesystem} = key) do
    if :ets.insert_new(table, {key, :reading}) do
      _dropped = :ets.select_delete(table, [{{{:"$1", :_}, :_}, [{:<, :"$1", now}], [true]}])
      true
    else
      false
    end
  rescue
    ArgumentError -> false
  end

  defp keep(table, key, value) do
    true = :ets.insert(table, {key, value})
  rescue
    ArgumentError -> true
  end
end
