# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SchemaKeysTest do
  @moduledoc """
  Every primary-key column of every table is NOT NULL, read from the live
  catalog.

  SQLite admits NULL in any key column it was not told is NOT NULL, so
  two rows with the same NULL key both land: a key column the baseline
  declares without `null: false` is no key. The one exception SQLite
  itself guarantees is a table's single `INTEGER PRIMARY KEY`, which
  aliases the rowid and is never NULL.
  """

  use ExUnit.Case, async: true

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  test "every primary-key column of every table is NOT NULL" do
    keys = key_columns()

    # The catalog answered: an empty read is never a pass.
    assert Enum.any?(keys, &match?({"turns", "id", _}, &1))
    assert Enum.any?(keys, &match?({"cell_leases", "node", _}, &1))

    nullable = for {table, column, false} <- keys, do: "#{table}.#{column}"

    assert nullable == [],
           "These primary-key columns admit NULL; declare them null: false:\n  " <>
             Enum.join(nullable, "\n  ")
  end

  # `{table, column, not_null?}` for every primary-key column.
  defp key_columns do
    %{rows: rows} =
      Arca.Repo.query!("""
      SELECT m.name, p.name, p.type, p."notnull", p.pk,
             (SELECT count(*) FROM pragma_table_info(m.name) q WHERE q.pk > 0)
      FROM sqlite_master m JOIN pragma_table_info(m.name) p
      WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite_%' AND p.pk > 0
      ORDER BY m.name, p.pk
      """)

    for [table, column, type, not_null, _pk, key_width] <- rows do
      rowid? = key_width == 1 and String.upcase(type || "") == "INTEGER"
      {table, column, not_null == 1 or rowid?}
    end
  end
end
