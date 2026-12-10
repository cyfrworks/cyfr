# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: the reserve's directory and its file
# are the host's own, outside every athanor's tree and every adapter.
defmodule Cyfr.StorageReserve do
  @moduledoc """
  A CYFR's storage reserve (`ARCHITECTURE.md` §6.9): headroom kept so a
  CYFR that runs out of space can still take authority away. One monitor
  runs for each opening, a child of that opening's owner
  (`Cyfr.Instances.Owner`): it starts as its CYFR opens and stops at its
  close, reads that CYFR's own filesystems and settles that CYFR's latch
  alone, so a full filesystem of one CYFR latches no other.

  At boot, before the gate opens, it checks the reserve's directory
  (`storage_reserve_path`), keeps the reserve file there,
  `storage_reserve_bytes` long, and derives the latch
  (`Arca.StorageReserve`); then every 5 s, on the interval's boundaries,
  it reads the free space of that directory's filesystem and of each
  local storage root. Every monitor polls at the start of the same
  interval, and while readings succeed each filesystem is read once in
  it, however many CYFRs sit on it (`Cyfr.StorageReserve.Readings`); a
  reading that fails is its monitor's alone, and the others read that
  filesystem for themselves for the rest of the interval. While the latch
  reads `depleted`, Arca refuses new bytes in an athanor's tree, the
  decision log writes nothing, and the gate admits only reads, the
  operations declared `reduces_authority` and their confirmations.

  ## The latch and the file

  The latch is each opening's own; the reserve file is the host's, one
  for the filesystem that holds `storage_reserve_path`, kept by every
  opening's monitor together.

    * **`ok`** while every filesystem the monitor reads has at least
      `storage_reserve_bytes` free and the file is there. When one falls
      below that mark, a reading fails or the file is gone, the latch
      turns `depleted` first. The file is deleted after, and only when
      the reserve directory's own filesystem is below the mark or unread:
      whichever opening's poll sees that first deletes it, and the others
      find it gone. A CYFR's root filling on another filesystem latches
      that CYFR and leaves the file. The space the file held is there for
      a revocation and the log or WAL growth its commit causes.
    * **`depleted`** until every filesystem the monitor reads has more
      than the mark plus the reserve free and the file is there: the space
      the freed file gave back never reads as headroom, so the polls after
      the free stay `depleted`. A monitor that finds the file absent makes
      it, one maker at a time: it takes the in-server lock on the file's
      path without waiting, allocates and syncs the reserve beside the
      path and renames it into place, so the path holds a whole reserve
      or none. A monitor that finds the lock taken stays `depleted` for
      that poll and finds the file there on its next. A failed allocation
      stays `depleted`. A whole file already there, made by this monitor
      or another, has taken the reserve's bytes on the reserve directory's
      filesystem: a `depleted` monitor that finds it comes back at the
      mark there, so two CYFRs on one filesystem come back together, and
      at more than the mark plus the reserve on any other filesystem it
      reads, told by the filesystem's identity, so a root hovering at the
      mark elsewhere does not flap. Before it makes the file, a monitor
      that takes the lock clears a stray one: the `.part` of a maker
      stopped at its opening's close or lost with its server, or a file of
      an earlier reserve size.

  The last opening's close leaves the file: it is the host's. Nothing
  stores the latch; each boot derives it, by the `depleted` rule, and
  writes the file only as a maker: a whole file present at boot means the
  reserve is held, and the latch is `ok` when every reading is at the
  mark. Without the file — a monitor freed it, or it was never made — the
  file is made, and the latch is `ok`, only above the mark plus the
  reserve. So a restart while `depleted` stays `depleted` until space is
  freed, and a crash that lost the file's directory entry (no directory
  is synced) reads as no file, never as a reserve held. A boot below the
  mark, or one whose reading fails, is `depleted`.

  Without a directory, as the test suite starts it, no file is kept and
  the local storage roots alone are read, with the same mark and the same
  way back; with no local root either, nothing is read and the latch is
  `ok`. A database file on a filesystem the reserve does not share and
  an S3 store are outside it, the stated limits. So is a burst of authority-reducing
  writes larger than the reserve: a revocation whose commit then fails
  does not take effect and is answered as the store's failure
  (`:database_error`, refused as unavailable). Retained object
  generations, stored execution payloads and the decision audit have no
  byte ceiling, since their retention is by age (`Arca.Retention`).

  ## The boot's refusals

  The directory, set or the database's by default, must exist, be writable and
  report its free space, or `init/1` stops with
  `{:storage_reserve_path, reason}` and the boot is refused. A reading
  that fails later is `depleted`, never a crash: a restart of this child
  restarts everything the infrastructure tier starts after it.
  """

  use GenServer
  use Prima.InstanceParticipant

  require Logger

  @poll_ms Cyfr.StorageReserve.Readings.interval_ms()
  @file_name "cyfr-storage-reserve"

  @typedoc "Why the boot refused the reserve's directory."
  @type refusal :: :not_found | :not_writable | :no_free_space_reading

  @doc """
  Start the monitor of the opening `:instance` (required), whose latch it
  settles (`Arca.StorageReserve.put/2`, the opening's own latch). Every other option defaults to
  this server's configuration: `:bytes` (`storage_reserve_bytes`),
  `:directory` (`storage_reserve_path`, nil for none), `:roots` (the
  opening's, `Arca.StorageReserve.local_roots/1`), `:disk` (the
  filesystem's module, by default the machine's readings,
  `Cyfr.StorageReserve.Readings`), `:interval` (5 s, polled on its
  boundaries; `:infinity` polls only on `poll/1`) and `:name` (by default registered
  under the opening, `Arca.Instance.via/2`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    %Prima.Instance{} = instance = Keyword.fetch!(opts, :instance)

    {name, opts} =
      Keyword.pop_lazy(opts, :name, fn -> Arca.Instance.via(instance, __MODULE__) end)

    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The reserve file's path in `directory`."
  @spec file(Path.t()) :: Path.t()
  def file(directory), do: Path.join(directory, @file_name)

  @doc "Read the free space now and settle the latch, answering it."
  @spec poll(GenServer.server()) :: Arca.StorageReserve.state()
  def poll(server), do: GenServer.call(server, :poll)

  @impl true
  def init(opts) do
    instance = Keyword.fetch!(opts, :instance)

    state = %{
      instance: instance,
      bytes: Keyword.get_lazy(opts, :bytes, &configured_bytes/0),
      directory: Keyword.get_lazy(opts, :directory, &configured_directory/0),
      roots: Keyword.get_lazy(opts, :roots, fn -> Arca.StorageReserve.local_roots(instance) end),
      disk: Keyword.get(opts, :disk, Cyfr.StorageReserve.Readings),
      interval: Keyword.get(opts, :interval, @poll_ms),
      latch: nil
    }

    case check_directory(state) do
      :ok ->
        state = boot(state)
        schedule(state)
        {:ok, state}

      {:error, reason} ->
        Logger.error(
          "[Cyfr.StorageReserve] the storage reserve's directory #{state.directory} " <>
            "(CYFR_STORAGE_RESERVE_PATH) #{refused(reason)}; the boot is refused"
        )

        {:stop, {:storage_reserve_path, reason}}
    end
  end

  @impl true
  def handle_call(:poll, _from, state) do
    state = polled(state)
    {:reply, state.latch, state}
  end

  @impl true
  def handle_info(:poll, state) do
    state = polled(state)
    schedule(state)
    {:noreply, state}
  end

  # A stray message is logged by its shape and dropped: a crash here would
  # restart everything the infrastructure tier starts after this child.
  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  defp configured_bytes, do: Application.fetch_env!(:cyfr, :storage_reserve_bytes)

  defp configured_directory, do: Application.get_env(:cyfr, :storage_reserve_path)

  # On the interval's boundary on the monotonic clock, where every other
  # monitor polls too, so each reads the reading its interval took.
  defp schedule(%{interval: :infinity}), do: :ok

  defp schedule(%{interval: interval}) do
    left = interval - Integer.mod(System.monotonic_time(:millisecond), interval)
    Process.send_after(self(), :poll, left)
  end

  # ---------------------------------------------------------------------------
  # The directory, checked once at boot
  # ---------------------------------------------------------------------------

  defp check_directory(%{directory: nil}), do: :ok

  defp check_directory(%{directory: directory, disk: disk}) do
    cond do
      not File.dir?(directory) -> {:error, :not_found}
      not writable?(directory) -> {:error, :not_writable}
      not match?({:ok, _}, disk.free_bytes(directory)) -> {:error, :no_free_space_reading}
      true -> :ok
    end
  end

  # A file can be made there. A filesystem too full to take even an empty
  # file is writable: being full is the reserve's case to handle, not a
  # reason to refuse the boot.
  defp writable?(directory) do
    probe = Path.join(directory, ".#{@file_name}.probe")

    case File.write(probe, "") do
      :ok ->
        _ = File.rm(probe)
        true

      {:error, reason} ->
        reason in [:enospc, :edquot]
    end
  end

  defp refused(:not_found), do: "does not exist"
  defp refused(:not_writable), do: "is not writable"
  defp refused(:no_free_space_reading), do: "does not report its free space"

  # ---------------------------------------------------------------------------
  # The latch
  # ---------------------------------------------------------------------------

  # A boot takes the `depleted` rule: it writes the file only through
  # `make/1`, as every opening's boot may run at once.
  defp boot(state), do: settle(state, recover(state))

  defp polled(%{latch: :ok} = state), do: settle(state, steady(state))
  defp polled(%{latch: :depleted} = state), do: settle(state, recover(state))

  # `ok`: every reading at the mark, and the file there. Another opening's
  # monitor may have freed it: its freed bytes are not this one's headroom.
  defp steady(state) do
    case lowest(state) do
      :unguarded -> :ok
      {:ok, free} when free >= state.bytes -> if(present?(state), do: :ok, else: :depleted)
      _below_or_unread -> :depleted
    end
  end

  # `depleted`, with a whole file there: its maker, this monitor or another,
  # has taken the reserve's bytes on the reserve directory's own
  # filesystem, which comes back at the mark; a root on any other comes
  # back above the mark plus the reserve, the width that keeps it from
  # flapping. Without one: a stray file cleared, then every reading above
  # the mark plus the reserve, and the file made where there is a directory.
  defp recover(%{directory: directory} = state) when is_binary(directory) do
    if present?(state), do: returned(state), else: replenish(clear(state))
  end

  defp recover(state), do: replenish(state)

  defp returned(state) do
    if steady(state) == :ok and Enum.all?(elsewhere(state), &above?(state, &1)),
      do: :ok,
      else: :depleted
  end

  # The roots on a filesystem other than the reserve directory's, told by
  # the filesystem's identity; a root whose identity is unread is other.
  defp elsewhere(%{directory: directory, roots: roots, disk: disk}) do
    case identify(disk, directory) do
      {:ok, _device} = home -> Enum.reject(roots, &(identify(disk, &1) == home))
      _unread -> roots
    end
  end

  defp identify(disk, path) do
    disk.device(path)
  rescue
    _ -> {:error, :unread}
  catch
    _kind, _reason -> {:error, :unread}
  end

  defp above?(state, path),
    do:
      match?({:ok, free} when is_integer(free) and free > 2 * state.bytes, read(state.disk, path))

  # A stray file at the reserve's paths while no whole file is there: the
  # `.part` of a maker stopped at its opening's close or lost with its
  # server, or a file of an earlier reserve size. Removed only under the
  # maker's lock, taken without waiting: a live maker holds it from its
  # check to its rename, so its `.part` is never taken, and a maker that
  # died holds it no more.
  defp clear(state) do
    if :global.set_lock(lock(state), [node()], 0) do
      try do
        unless present?(state) do
          remove(file(state.directory) <> ".part")
          remove(file(state.directory))
        end
      after
        :global.del_lock(lock(state), [node()])
      end
    end

    state
  end

  # One lock for every opening's monitor in this server: the reserve file's
  # path, the host's one `storage_reserve_path`, names it.
  defp lock(state), do: {{__MODULE__, file(state.directory)}, self()}

  defp replenish(state) do
    case lowest(state) do
      :unguarded -> :ok
      {:ok, free} when free > 2 * state.bytes -> allocate(state)
      _below_or_unread -> :depleted
    end
  end

  defp allocate(%{directory: nil}), do: :ok

  # Found whole, or made by this monitor alone: the lock on the file's path
  # is taken without waiting, and a monitor that loses it is `depleted`
  # until a poll finds the file. The maker writes beside the path and
  # renames, so the path never holds a half-made reserve.
  defp allocate(state) do
    cond do
      present?(state) -> :ok
      not :global.set_lock(lock(state), [node()], 0) -> :depleted
      true -> try(do: make(state), after: :global.del_lock(lock(state), [node()]))
    end
  end

  defp make(%{directory: directory, bytes: bytes, disk: disk} = state) do
    {file, part} = {file(directory), file(directory) <> ".part"}

    cond do
      present?(state) ->
        :ok

      disk.allocate(part, bytes) == :ok and File.rename(part, file) == :ok ->
        :ok

      true ->
        remove(part)
        :depleted
    end
  end

  defp present?(%{directory: nil}), do: true

  defp present?(%{directory: directory, bytes: bytes}),
    do: match?({:ok, %File.Stat{type: :regular, size: ^bytes}}, File.stat(file(directory)))

  # The least free space among the filesystems read, or `:error` when a
  # reading fails; `:unguarded` with nothing to read.
  defp lowest(state) do
    case Enum.uniq(Enum.reject([state.directory | state.roots], &is_nil/1)) do
      [] -> :unguarded
      paths -> Enum.reduce_while(paths, {:ok, nil}, &(read(state.disk, &1) |> lower(&2)))
    end
  end

  defp read(disk, path) do
    disk.free_bytes(path)
  rescue
    _ -> {:error, :unread}
  catch
    _kind, _reason -> {:error, :unread}
  end

  defp lower({:ok, free}, {:ok, nil}) when is_integer(free), do: {:cont, {:ok, free}}

  defp lower({:ok, free}, {:ok, least}) when is_integer(free),
    do: {:cont, {:ok, min(free, least)}}

  defp lower(_unread, _acc), do: {:halt, :error}

  # The reserve directory's own filesystem below the mark, or unread.
  defp short?(%{directory: nil}), do: false

  defp short?(%{directory: directory, bytes: bytes, disk: disk}),
    do: not match?({:ok, free} when is_integer(free) and free >= bytes, read(disk, directory))

  # The latch published first, the file freed after, and only for its own
  # filesystem's shortage: nothing reads the freed space as headroom while
  # the latch still says `ok`, and another filesystem's leaves the file.
  defp settle(state, latch) do
    :ok = Arca.StorageReserve.put(state.instance, latch)
    if latch == :depleted and short?(state), do: remove(file(state.directory))
    announce(state.latch, latch, state)
    %{state | latch: latch}
  end

  defp remove(file) do
    _ = File.rm(file)
    false
  end

  defp announce(same, same, _state), do: :ok

  defp announce(_was, :depleted, state) do
    Logger.error(
      "[Cyfr.StorageReserve] free space is below the storage reserve's mark of " <>
        "#{state.bytes} bytes, or could not be read: the CYFR #{state.instance.id} " <>
        "admits only reads and changes that take authority away until more than " <>
        "twice that is free, or, once the reserve file is there again, that much " <>
        "on the reserve's own filesystem"
    )
  end

  defp announce(nil, :ok, _state), do: :ok

  defp announce(:depleted, :ok, state) do
    Logger.warning(
      "[Cyfr.StorageReserve] the storage reserve is held again: the CYFR " <>
        "#{state.instance.id} admits all work"
    )
  end
end
