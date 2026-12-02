# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.SandboxStopTest do
  @moduledoc """
  A shared sandbox owner's stop (`Arca.Test.Sandbox.stop_owner/2`): once
  it has answered, the pool names the owner no more, so a process with no
  connection of its own is told so (`DBConnection.OwnershipError`) and is
  never handed the owner's ending connection.

  The case holds the owner's connection (its ownership proxy) suspended
  across the stop, which is the window in which the pool's manager, not
  yet told the owner is gone, would share that connection.
  """

  # Takes the suite's pool in shared mode itself: alone, and no owner in setup.
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  test "a process with no connection, straight after a shared owner's stop, is told it has none" do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(pool, shared: true)
    proxy = proxy!(pool, owner)

    # Suspended by this process, so resumed by its end if the case fails.
    true = :erlang.suspend_process(proxy)
    :ok = Arca.Test.Sandbox.stop_owner(pool, owner)

    # The owner's end has reached its connection, which cannot act on it.
    wait_until(fn -> Enum.any?(messages(proxy), &match?({:DOWN, _, :process, ^owner, _}, &1)) end)

    caller =
      Task.async(fn ->
        try do
          Arca.Instance.bind(instance, fn -> Arca.Repo.query!("SELECT 1") end)
        rescue
          DBConnection.OwnershipError -> :no_connection
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    # Answered at once, or handed the owner's connection and waiting on it.
    wait_until(fn -> not Process.alive?(caller.pid) or checkout_waits?(proxy) end)
    true = :erlang.resume_process(proxy)

    assert Task.await(caller) == :no_connection
  end

  defp proxy!(pool, owner) do
    %{pid: manager} = Ecto.Adapter.lookup_meta(pool)
    %{checkouts: %{^owner => {:owner, _ref, proxy}}} = :sys.get_state(manager)
    proxy
  end

  defp messages(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    messages
  end

  defp checkout_waits?(proxy),
    do: Enum.any?(messages(proxy), &match?({:db_connection, _from, {:checkout, _, _, _}}, &1))
end
