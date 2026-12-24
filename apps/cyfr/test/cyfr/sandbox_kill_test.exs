# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.SandboxKillTest do
  @moduledoc """
  A kill between queries (`Cyfr.Test.Sandbox.kill_between_queries/1`):
  a process killed while it holds the test's shared connection, inside a
  transaction, is killed only once the transaction has ended, so the
  owner's connection still answers the test after it, and so with a worker
  linked to it, which goes with it. A process killed inside its transaction
  by other means takes the connection with it, and the sweep that waited
  for it still ends what it was to end.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.Sandbox

  setup tags do
    Sandbox.setup!(tags)
    :ok
  end

  test "a process holding the shared connection is killed only once its transaction ends" do
    test = self()
    instance = Arca.Test.SuiteBoot.instance()

    victim =
      spawn(fn ->
        Arca.Instance.bind(instance, fn ->
          {:ok, :committed} =
            Arca.Repo.transaction(fn ->
              send(test, :inside)

              receive do
                :go -> :committed
              end
            end)
        end)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :inside, 5_000

    killer =
      spawn(fn ->
        Arca.Instance.bind(instance, fn -> Sandbox.kill_between_queries(victim) end)
        send(test, :killed)
      end)

    # The kill is asked for while the victim holds the connection: the
    # killer waits for it, or has already killed the victim inside its
    # transaction.
    Prima.Test.Wait.wait_until(
      fn -> not Process.alive?(killer) or waiting_for_connection?(killer) end,
      5_000,
      "the killer to wait for the connection or end"
    )

    send(victim, :go)
    assert_receive :killed, 5_000
    refute Process.alive?(victim)

    # The owner's connection answers the test after the kill.
    assert {:ok, %{rows: [[1]]}} = Arca.Repo.query("SELECT 1")
  end

  test "a worker linked to the process killed is killed between two of its queries too" do
    test = self()
    instance = Arca.Test.SuiteBoot.instance()

    victim =
      spawn(fn ->
        worker = spawn_link(fn -> Arca.Instance.bind(instance, fn -> querying(test) end) end)
        send(test, {:worker, worker})
        receive do: (:never -> :ok)
      end)

    assert_receive {:worker, worker}, 5_000
    assert_receive :querying, 5_000

    assert :ok = Sandbox.kill_between_queries(victim)
    refute Process.alive?(victim)
    refute Process.alive?(worker)
    assert {:ok, %{rows: [[1]]}} = Arca.Repo.query("SELECT 1")
  end

  test "a sweep waiting for the connection of a process killed inside its transaction runs" do
    test = self()
    instance = Arca.Test.SuiteBoot.instance()

    holder =
      spawn(fn ->
        Arca.Instance.bind(instance, fn ->
          Arca.Repo.transaction(fn ->
            send(test, :inside)
            receive do: (:never -> :ok)
          end)
        end)
      end)

    assert_receive :inside, 5_000

    {:ok, work} =
      Task.Supervisor.start_child(Opus.TaskSupervisor, fn -> receive do: (:never -> :ok) end)

    {sweep, watch} = spawn_monitor(fn -> Sandbox.sweep!(spawn(fn -> :ok end), [test]) end)

    Prima.Test.Wait.wait_until(
      fn -> waiting_for_connection?(sweep) end,
      5_000,
      "the sweep to wait for the connection"
    )

    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^watch, :process, ^sweep, :normal}, 30_000
    refute Process.alive?(work)
  end

  # Holds the connection all but the moment between two uses, without end.
  defp querying(test) do
    Arca.Repo.checkout(fn ->
      send(test, :querying)
      # sleep-ok: a query in flight for 20 ms, over and over
      Process.sleep(20)
    end)

    querying(test)
  end

  defp waiting_for_connection?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> Enum.any?(frames, &(elem(&1, 0) == DBConnection.Holder))
      nil -> false
    end
  end
end
