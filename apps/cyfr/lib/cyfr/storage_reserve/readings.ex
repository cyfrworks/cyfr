# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: a filesystem's free space, read for the
# storage reserve on the host's own paths, outside every athanor's tree.
defmodule Cyfr.StorageReserve.Readings do
  @moduledoc """
  The filesystem as every opening's storage reserve monitor
  (`Cyfr.StorageReserve`) reads it on a machine of many CYFRs: one
  free-space reading of each filesystem an interval, however many
  monitors read paths on it. One process serves the BEAM, started before
  any CYFR opens.

  A reading is keyed by the path's filesystem, told by its identity as the
  monitor tells filesystems apart (`Cyfr.StorageReserve.Disk.device/1`),
  and by the interval it falls in: the monotonic clock in steps of the
  monitors' poll interval, on whose boundaries each monitor polls. The
  first reading of a filesystem in an interval is read
  (`Cyfr.StorageReserve.Disk.free_bytes/1`), failed or not, and every
  later one in that interval answers it, so a hung filesystem holds up
  one reader an interval, not each monitor in turn. A path whose identity
  cannot be read is read on its own. Readings of an earlier interval are
  dropped when a later one is kept. The identity and the reserve file's
  allocation are the filesystem's own, unshared.

  A reading that cannot be had from this process, gone, restarting or
  late, is an error, which the monitor takes as unread.
  """

  @behaviour Cyfr.StorageReserve.Disk

  use GenServer

  alias Cyfr.StorageReserve.Disk

  # The monitors' poll interval (`Cyfr.StorageReserve`).
  @interval_ms 5_000
  # One reading's bound is Disk's 2 s; a caller waits for two, as one ahead
  # of it may be reading another filesystem.
  @call_ms 5_000

  @doc """
  Start the readings. Options: `:name` (default this module), `:disk`
  (the filesystem's module, `Cyfr.StorageReserve.Disk`) and `:interval`
  (a function answering the current interval's number, by default the
  monotonic clock in #{@interval_ms} ms steps).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The monitors' poll interval, whose boundaries they poll on."
  @spec interval_ms() :: pos_integer()
  def interval_ms, do: @interval_ms

  @doc "The free bytes of `path`'s filesystem, read once an interval."
  @impl Disk
  def free_bytes(path) when is_binary(path), do: free_bytes(__MODULE__, path)

  @doc "As `free_bytes/1`, from the readings `server`."
  @spec free_bytes(GenServer.server(), Path.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def free_bytes(server, path) when is_binary(path) do
    GenServer.call(server, {:free_bytes, path}, @call_ms)
  catch
    :exit, _gone_or_late -> {:error, :unread}
  end

  @impl Disk
  defdelegate device(path), to: Disk

  @impl Disk
  defdelegate allocate(file, bytes), to: Disk

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       disk: Keyword.get(opts, :disk, Disk),
       interval: Keyword.get(opts, :interval, &interval/0),
       readings: %{}
     }}
  end

  @impl GenServer
  def handle_call({:free_bytes, path}, _from, %{disk: disk} = state) do
    now = state.interval.()

    case filesystem(disk, path) do
      {:ok, filesystem} ->
        case Map.fetch(state.readings, {now, filesystem}) do
          {:ok, reading} ->
            {:reply, reading, state}

          :error ->
            reading = read(disk, path)
            readings = for {{^now, _}, _} = kept <- state.readings, into: %{}, do: kept
            {:reply, reading, %{state | readings: Map.put(readings, {now, filesystem}, reading)}}
        end

      :unread ->
        {:reply, read(disk, path), state}
    end
  end

  # A stray message is dropped: a crash here would restart every CYFR the
  # infrastructure tier opened after this child.
  @impl GenServer
  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  defp interval, do: Integer.floor_div(System.monotonic_time(:millisecond), @interval_ms)

  defp filesystem(disk, path) do
    case disk.device(path) do
      {:ok, device} -> {:ok, device}
      _unread -> :unread
    end
  rescue
    _ -> :unread
  catch
    _kind, _reason -> :unread
  end

  defp read(disk, path) do
    disk.free_bytes(path)
  rescue
    _ -> {:error, :unread}
  catch
    _kind, _reason -> {:error, :unread}
  end
end
