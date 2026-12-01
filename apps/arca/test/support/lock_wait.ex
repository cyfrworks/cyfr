# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.LockWait do
  @moduledoc """
  The wait on a lock another held, on an observable event rather than for
  a fixed time: a unit's node-local lock seen free after its holder died
  (`await_unit_lock_free!/3`).
  """

  @doc """
  Answer `:ok` once no process holds `unit`'s node-local lock, the half
  of `Arca.Overlay`'s fence a publication, repair or removal holds on
  this node, so that the next take of the unit is answered by its row
  alone.

  A test that kills a writer inside its publication waits here before
  its next step. `:global` releases a dead holder's lock when the name
  server's own monitor of the holder fires, which can come after the
  test's `:DOWN`, and until then a take of the unit answers
  `{:error, :stale_writer}` at once. The probe takes the lock under the
  name `Arca.Overlay` gives it and gives it straight back. At
  `timeout_ms` it fails the test, naming the unit.
  """
  @spec await_unit_lock_free!(Prima.Actor.t(), Arca.Storage.path(), non_neg_integer()) :: :ok
  def await_unit_lock_free!(%Prima.Actor{athanor_id: athanor}, unit, timeout_ms \\ 5_000)
      when is_list(unit) do
    id = {{Arca.Overlay, athanor, unit}, self()}

    Prima.Test.Wait.wait_until(
      fn -> :global.set_lock(id, [node()], 0) and :global.del_lock(id, [node()]) end,
      timeout_ms,
      "the node-local lock on #{Enum.join(unit, "/")} to be free"
    )
  end
end
