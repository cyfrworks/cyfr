# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.StoreRefusal do
  @moduledoc """
  The store refusing one kind of write, for a test of what a write that
  was not kept does: a trigger refuses an insert into, or an update of, a
  table's row whose every named column holds its value; or rewriting one,
  a budget hold written already expired. A trigger is transactional test
  state, gone with the test's sandbox.
  """

  @typedoc "Columns and the values that make a row's write refused."
  @type columns :: [{String.t(), String.t()}]

  @doc "The store refuses an insert into `table` of a row that holds `columns`."
  @spec refuse_insert!(String.t(), columns()) :: :ok
  def refuse_insert!(table, columns), do: refuse!("insert", table, columns)

  @doc """
  Every budget hold the store writes from here on has already passed its
  admission window: the row Sanctum mints for a child is expired before
  its admission reads it.
  """
  @spec expire_holds!() :: :ok
  def expire_holds! do
    Arca.Repo.query!("""
    CREATE TRIGGER test_expired_hold AFTER INSERT ON budget_charges
    WHEN NEW.admit_by IS NOT NULL
    BEGIN
      UPDATE budget_charges SET admit_by = '2000-01-01T00:00:00.000000Z'
      WHERE reservation_id = NEW.reservation_id AND id = NEW.id;
    END
    """)

    :ok
  end

  @doc "The store refuses an update of `table` that leaves a row holding `columns`."
  @spec refuse_update!(String.t(), columns()) :: :ok
  def refuse_update!(table, columns), do: refuse!("update", table, columns)

  defp refuse!(write, table, columns) when columns != [] do
    name = "test_#{write}_refusal"
    event = String.upcase(write)

    holds =
      Enum.map_join(columns, " AND ", fn {column, value} -> "NEW.#{column} = '#{value}'" end)

    Arca.Repo.query!("""
    CREATE TRIGGER #{name} BEFORE #{event} ON #{table}
    WHEN #{holds}
    BEGIN SELECT RAISE(ABORT, 'test #{write} refused'); END
    """)

    :ok
  end
end
