# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.DatabaseExistsTest do
  @moduledoc """
  `Arca.database_exists?/1` asks, without starting a repository, whether
  the database file a configuration names exists: the suite's own does,
  and one it never made does not, and asking makes nothing.
  """

  use ExUnit.Case, async: true

  test "the suite's database exists, and a database never made does not" do
    absent = "arca_absent_#{System.unique_integer([:positive])}"

    assert Arca.database_exists?(database: Arca.Repo.config()[:database])

    path = Path.join(System.tmp_dir!(), absent <> ".db")
    refute Arca.database_exists?(database: path)
    refute File.exists?(path)
  end
end
