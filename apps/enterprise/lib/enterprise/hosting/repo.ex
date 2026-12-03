# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Repo do
  @moduledoc """
  The index's repository: `index.db` in the host's state, on SQLite,
  started by `Enterprise.Hosting.Supervisor` with the file's path and one
  connection, since one process writes it (`Enterprise.Hosting.Index`).
  It is the hosting application's own file and no CYFR's.
  """

  use Ecto.Repo, otp_app: :enterprise, adapter: Ecto.Adapters.SQLite3

  @doc """
  The options of the repository on `database`: one connection, in WAL
  mode, with foreign keys enforced so an address goes with its row.
  """
  @spec options(Path.t()) :: keyword()
  def options(database) when is_binary(database),
    do: [database: database, pool_size: 1, journal_mode: :wal, foreign_keys: :on]
end
