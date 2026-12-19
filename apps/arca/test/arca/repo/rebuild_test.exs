# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.RebuildTest do
  @moduledoc """
  A rebuild (`Arca.Repo.rebuild/1`) waits out a connection that keeps the
  write-ahead log, and leaves no byte of a deleted row in the file or
  beside it. One kept past its wait, through a whole opening, is
  `Cyfr.InstancesOpeningTest`'s.
  """
  use ExUnit.Case, async: true

  import Prima.Test.Wait

  alias Exqlite.Sqlite3

  @moduletag :tmp_dir

  @deleted "deleted-canary-0123456789"

  defp holds?(database) do
    for(beside <- ["", "-wal"], File.exists?(database <> beside), do: database <> beside)
    |> Enum.any?(&String.contains?(File.read!(&1), @deleted))
  end

  test "empties the log once a connection that kept it lets go", %{tmp_dir: dir} do
    database = Path.join(dir, "cyfr.db")
    {:ok, conn} = Sqlite3.open(database)

    :ok =
      Sqlite3.execute(conn, """
      PRAGMA journal_mode = wal;
      CREATE TABLE kept (id INTEGER PRIMARY KEY, body TEXT);
      WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400)
        INSERT INTO kept SELECT i, '#{@deleted}' || hex(zeroblob(2000)) FROM n;
      DELETE FROM kept WHERE id > 200;
      UPDATE kept SET body = hex(zeroblob(2000));
      PRAGMA wal_checkpoint(TRUNCATE);
      """)

    assert holds?(database)

    # A reader of the file as it is keeps the log from being emptied.
    :ok = Sqlite3.execute(conn, "BEGIN")
    {:ok, reading} = Sqlite3.prepare(conn, "SELECT count(*) FROM kept")
    {:ok, [[200]]} = Sqlite3.fetch_all(conn, reading)

    rebuild = Task.async(fn -> Arca.Repo.rebuild(database) end)

    wait_until(
      fn -> match?({:ok, %{size: size}} when size > 500_000, File.stat(database <> "-wal")) end,
      5_000,
      "the rebuilt rows in the log"
    )

    # sleep-ok: the rebuild has no event for an attempt it was refused, and this gives it several
    Process.sleep(200)
    assert Task.yield(rebuild, 0) == nil

    :ok = Sqlite3.release(conn, reading)
    :ok = Sqlite3.execute(conn, "COMMIT")

    assert Task.await(rebuild) == :ok
    refute holds?(database)
    assert {:ok, %{size: 0}} = File.stat(database <> "-wal")
    :ok = Sqlite3.close(conn)
  end
end
