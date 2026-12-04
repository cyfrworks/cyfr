# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.LongStatement do
  @moduledoc """
  How large a recursive count runs inside SQLite's driver for about a
  given time on this machine, for the cases that need one statement to
  hold the driver, or the write lock, for that long.

  The count is `WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1
  FROM c WHERE x < rows) SELECT count(*) FROM c WHERE x < 0`, which keeps
  no row and answers 0. Every caller runs that count, alone or as a
  subquery, so the statement measured is the statement run.

  The count is sized by the fastest of five measured counts. A measure
  taken while the machine is busy reads slow and sizes a statement that
  ends early once the machine is not; a statement that runs while the
  machine is busy only runs longer. So the fastest measure is the one
  the statement can be trusted to last.
  """

  # The rows of one measured count.
  @measured 500_000

  @doc "The rows of the count that steps for about `ms` here."
  @spec rows(pos_integer()) :: pos_integer()
  def rows(ms) when is_integer(ms) and ms > 0 do
    count =
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < #{@measured}) " <>
        "SELECT count(*) FROM c WHERE x < 0"

    # The count is computation alone, so a database of its own measures it.
    {:ok, conn} = Exqlite.Sqlite3.open(":memory:")

    try do
      us =
        Enum.min(
          for _ <- 1..5 do
            {us, :ok} = :timer.tc(fn -> Exqlite.Sqlite3.execute(conn, count) end)
            us
          end
        )

      max(div(ms * @measured * 1_000, max(us, 1)), 1_000)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end
end
