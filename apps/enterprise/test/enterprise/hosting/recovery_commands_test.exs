# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.RecoveryCommandsTest do
  @moduledoc """
  The start's recovery and the operator's commands exclude each other by
  the CYFR's command claim, a row at a time (`Enterprise.Hosting.Recovery`,
  `Enterprise.Hosting.Commands`): a command asked while recovery holds a
  row is refused, a row a running command holds is left to it and
  reachable once it ends, and recovery acts on the row as it reads under
  the claim. Links are never printed.
  """

  # The hosting tree is the BEAM's.
  use ExUnit.Case, async: false

  # A recovery run ended on purpose logs its task's end.
  @moduletag :capture_log

  import Prima.Test.Wait

  alias Enterprise.Hosting.{Index, Layout, Operator, Resolver}
  alias Enterprise.Test.Hosting

  setup do
    Hosting.start!()
  end

  # Each row recovery reaches waits for the case's word: `:go` goes on,
  # `:end` ends recovery's run abnormally, as an index call of it that
  # timed out would end it, and its supervisor starts it again.
  defp hold_recovery! do
    test = self()

    Hosting.step!(:recover_row, fn _step ->
      send(test, {:recover_row, self()})

      receive do
        :go -> :ok
        :end -> exit(:timeout)
      end
    end)
  end

  # Holds the process that reaches `step` until it is sent `:go`.
  defp hold_at!(step) do
    test = self()

    Hosting.step!(step, fn _step ->
      send(test, {:held, step, self()})
      receive do: (:go -> :ok)
    end)
  end

  defp recovery_done? do
    case List.keyfind(
           Supervisor.which_children(Enterprise.Hosting.Supervisor),
           Enterprise.Hosting.Recovery,
           0
         ) do
      {_id, pid, _type, _modules} when is_pid(pid) -> not Process.alive?(pid)
      {_id, _undefined, _type, _modules} -> true
    end
  end

  # Answers recovery's word for every row it reaches until its run ends.
  defp recovery_runs_out! do
    wait_until(
      fn ->
        receive do
          {:recover_row, recovery} -> send(recovery, :go)
        after
          0 -> :ok
        end

        recovery_done?()
      end,
      30_000,
      "recovery's run ended"
    )
  end

  # A CYFR's places as names; a database's -wal and -shm, which its
  # connections' late close may leave or take, are not counted.
  defp places(id) do
    folder = Layout.places(id).folder

    if File.exists?(folder),
      do:
        folder
        |> File.ls!()
        |> Enum.reject(&String.ends_with?(&1, ["-wal", "-shm"]))
        |> Enum.sort(),
      else: :none
  end

  # An answer as compared: a link is replaced by its presence.
  defp shown({:ok, %{id: id, setup_link: link}}) when is_binary(link), do: {:ok, id, :link}
  defp shown(answer), do: answer

  test "a removal asked again while the start's recovery finishes the same removal is " <>
         "refused, and one removal runs" do
    {:ok, %{id: a}} = Operator.create(%{address: "https://a.hosting.test"}, open: false)

    # The operator's removal ends part way, its row left removing.
    Hosting.step!(:remove_disks, fn _step -> Process.exit(self(), :kill) end)
    assert Operator.remove(a) == {:error, :ended}
    assert {:ok, %{state: :removing}} = Index.fetch(a)

    test = self()
    Hosting.step!(:recover_row, fn _step -> Process.put(:recovering, true) end)

    Hosting.step!(:remove_disks, fn _step ->
      if Process.get(:recovering) do
        send(test, {:recovery_removes, self()})
        receive do: (:go -> :ok)
      end
    end)

    Hosting.step!(:remove_places, fn _step -> send(test, :places_deleted) end)

    :ok = Hosting.restart!()
    assert_receive {:recovery_removes, recovery}, 30_000
    again = Operator.remove(a)

    send(recovery, :go)
    wait_until(&recovery_done?/0, 30_000, "recovery ended")
    assert_receive :places_deleted
    refute_received :places_deleted

    assert {again, Index.fetch(a), places(a)} == {{:error, :command_under_way}, :error, :none}
  end

  test "a second run of recovery leaves a create under way to its command: the create " <>
         "answers its link, and its row and places stand" do
    {:ok, %{id: b}} = Operator.create(%{address: "https://b.hosting.test"}, open: false)
    hold_recovery!()
    :ok = Hosting.restart!()
    assert_receive {:recover_row, first_run}, 30_000

    hold_at!(:create_row)

    creator =
      Task.async(fn -> Operator.create(%{address: "https://a.hosting.test"}, open: false) end)

    assert_receive {:held, :create_row, command}, 10_000
    assert [%{id: a}] = for(%{state: :creating} = row <- Index.rows(), do: row)

    # The first run ends abnormally; the second lists A creating.
    ref = Process.monitor(first_run)
    send(first_run, :end)
    assert_receive {:DOWN, ^ref, :process, ^first_run, :timeout}, 10_000
    recovery_runs_out!()

    # A stands as its command left it, and is reached once the command ends.
    assert {:ok, %{state: :creating}} = Index.fetch(a)
    assert {Index.recovered?(b), Index.recovered?(a)} == {true, true}

    send(command, :go)
    answer = Task.await(creator, 30_000)

    assert {shown(answer), places(a)} == {{:ok, a, :link}, ["cyfr.db", "secrets", "storage"]}
    assert {:ok, %{state: :closed, operation: nil}} = Index.fetch(a)
  end

  test "a create that ends between recovery's listing and recovery reaching its row is " <>
         "not undone" do
    {:ok, %{id: b}} = Operator.create(%{address: "https://b.hosting.test"}, open: false)
    hold_recovery!()
    :ok = Hosting.restart!()
    assert_receive {:recover_row, first_run}, 30_000

    hold_at!(:create_file)

    creator =
      Task.async(fn -> Operator.create(%{address: "https://a.hosting.test"}, open: false) end)

    assert_receive {:held, :create_file, command}, 10_000
    assert [%{id: a}] = for(%{state: :creating} = row <- Index.rows(), do: row)

    # The second run lists A creating and is held before its first row.
    send(first_run, :end)
    assert_receive {:recover_row, second_run}, 30_000

    send(command, :go)
    assert shown(Task.await(creator, 30_000)) == {:ok, a, :link}
    assert {:ok, %{state: :closed, operation: nil}} = Index.fetch(a)

    send(second_run, :go)
    recovery_runs_out!()

    assert {Index.recovered?(b), Index.recovered?(a), places(a)} ==
             {true, true, ["cyfr.db", "secrets", "storage"]}

    assert {:ok, %{state: :closed, operation: nil}} = Index.fetch(a)
  end

  test "a row recovery leaves to its running command is reached by a request once the " <>
         "command has ended" do
    {:ok, %{id: b}} = Operator.create(%{address: "https://b.hosting.test"}, open: true)
    hold_recovery!()
    :ok = Hosting.restart!()
    assert_receive {:recover_row, recovery}, 30_000
    refute Index.recovered?(b)

    # The operator's close of B, held once its row is closing.
    hold_at!(:close_persisted)
    closer = Task.async(fn -> Operator.close(b) end)
    assert_receive {:held, :close_persisted, owner}, 10_000

    send(recovery, :go)
    wait_until(&recovery_done?/0, 30_000, "recovery ended")

    send(owner, :go)
    assert Task.await(closer, 30_000) == :ok
    wait_until(fn -> match?({:ok, %{state: :closed}}, Index.fetch(b)) end, 10_000, "B closed")

    assert {:ok, instance} = Resolver.acquire(Hosting.route("b"))
    assert {:ok, _state} = Sanctum.Newcomer.setup_state(instance)
  end
end
