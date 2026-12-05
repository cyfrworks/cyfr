# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.AfterCommitTest do
  @moduledoc """
  `Arca.Repo.after_commit/2`: what a write deep in its transaction gives
  runs once the outermost transaction commits, once a key, outside the
  transaction; nothing for one rolled back or raised; at once where no
  transaction is open.
  """

  use ExUnit.Case, async: false

  alias Arca.Repo

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  # The function `key` runs: it tells the test process, and whether a
  # transaction was open when it ran.
  defp given(key) do
    me = self()
    Repo.after_commit(key, fn -> send(me, {:ran, key, Repo.in_transaction?()}) end)
  end

  test "outside a transaction it runs at once" do
    :ok = given(:now)
    assert_received {:ran, :now, false}
  end

  test "inside one it runs after the outermost commit, once a key, in the order of the keys" do
    assert {:ok, :done} =
             Repo.locking_transaction(fn ->
               :ok = given(:b)

               {:ok, :inner} =
                 Repo.transaction(fn ->
                   :ok = given(:a)
                   :ok = given(:b)
                   :inner
                 end)

               refute_received {:ran, _, _}
               :done
             end)

    assert_received {:ran, :a, false}
    assert_received {:ran, :b, false}
    refute_received {:ran, _, _}

    :ok = given(:after)
    assert_received {:ran, :after, false}
  end

  test "a transaction rolled back or raised runs nothing, and the next one runs its own" do
    assert {:error, :undone} =
             Repo.locking_transaction(fn ->
               :ok = given(:rolled_back)
               Repo.rollback(:undone)
             end)

    assert_raise RuntimeError, fn ->
      Repo.locking_transaction(fn ->
        :ok = given(:raised)
        raise "gone"
      end)
    end

    refute_received {:ran, _, _}

    assert {:ok, :kept} =
             Repo.locking_transaction(fn ->
               :ok = given(:kept)
               :kept
             end)

    assert_received {:ran, :kept, false}
    refute_received {:ran, _, _}
  end
end
