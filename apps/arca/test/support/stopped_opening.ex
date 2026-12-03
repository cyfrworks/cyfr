# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.StoppedOpening do
  @moduledoc """
  The folder of an opening on the SQL sandbox's pool, removed once the
  opening has stopped.

  A sandboxed pool's stop does not wait for its connections, as a plain
  pool's does (`Arca.Repo.Connection`). The sandbox runs on db_connection's
  ownership pool (db_connection 2.10.3, `DBConnection.Ownership`), whose
  manager starts the pool of connections linked to itself, traps no exit
  and waits for none: the stop returns while the connections are still
  opening and closing the file, and each writes the file's `-wal` and
  `-shm` beside it as it goes. A removal in that moment is refused, the
  folder not empty again; `remove_folder!/1` tries again until they have
  gone.

  It covers a folder's removal and nothing else. A connection still
  connecting when the folder goes makes it again (exqlite 0.43.0 makes the
  file's folder as it connects), and leaves it in the run's temporary
  folder; a case that reads the file itself, or asserts its folder gone,
  straight after a stop runs its opening on the plain pool.
  """

  @limit_ms 5_000
  @retry_ms 10

  @doc """
  `folder` removed as `File.rm_rf!/1` removes it, tried again while the
  removal is refused because a file appeared in it, and raising the last
  refusal after #{@limit_ms} ms.
  """
  @spec remove_folder!(Path.t()) :: :ok
  def remove_folder!(folder) do
    remove(folder, System.monotonic_time(:millisecond) + @limit_ms)
  end

  defp remove(folder, deadline) do
    case File.rm_rf(folder) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        if reason == :eexist and System.monotonic_time(:millisecond) < deadline do
          # sleep-ok: the stopped pool's connections end on their own, and nothing reports when
          Process.sleep(@retry_ms)
          remove(folder, deadline)
        else
          raise File.Error,
            reason: reason,
            action: "remove files and directories recursively from",
            path: path
        end
    end
  end
end
