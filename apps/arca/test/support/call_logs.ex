# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.CallLogs do
  @moduledoc """
  The call log as an update leaves it (`Arca.CallLog.retire/1`), for a
  test of what is said of it.
  """

  @doc """
  Record in the suite's file that an opening took the stored calls just
  now: a decision the test dates earlier is of a call made before the
  update, its row gone.
  """
  @spec retired!() :: :ok
  def retired! do
    {:ok, :recorded} =
      Arca.ServerMetaStorage.put_new(
        Arca.Test.SuiteBoot.instance(),
        "call_log_typed_values",
        "rebuilt"
      )

    :ok
  end
end
