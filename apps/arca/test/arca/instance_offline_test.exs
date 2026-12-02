# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Instance.OfflineTest do
  # Each case makes files of its own, outside the suite's sandboxed file,
  # and the opening's migration toggles a compiler option the whole BEAM
  # reads: one case at a time.
  use ExUnit.Case, async: false

  alias Arca.Instance.{Offline, Target}
  alias Arca.Schemas.Lease

  setup do
    dir = Path.join(System.tmp_dir!(), "instance-offline-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(dir)

    target = %Target{database: Path.join(dir, "cyfr.db"), storage: {:local, dir}}
    %{dir: dir, target: target, id: Prima.Instance.new_id()}
  end

  describe "holders/1" do
    test "a file that does not exist has none, and none is made", %{target: target} do
      assert {:ok, []} = Offline.holders(target)
      refute File.exists?(target.database)
    end

    test "an idle file has none, and the read takes no lease", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, []} = Offline.holders(target)
      assert leases(target) == []
    end

    test "a live lease is answered as it stands; the reader writes nothing", %{
      target: target,
      id: id
    } do
      :ok = Offline.create(target, id)
      {:ok, slot} = take(target, "a-live-holder")

      assert {:ok, [holder]} = Offline.holders(target)
      assert %{owner: "a-live-holder", generation: 1} = holder
      assert holder.lease_until == slot.lease_until
      assert [%Lease{fence: fence}] = leases(target)
      assert fence == slot.fence
    end
  end

  describe "create/2" do
    test "makes a fresh file recording the id it is given", %{target: target, id: id} do
      assert :ok = Offline.create(target, id)
      assert recorded_id(target) == {:ok, id}
    end

    test "a second creation at the same path is refused and leaves the file as it was",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:error, :exists} = Offline.create(target, Prima.Instance.new_id())
      assert recorded_id(target) == {:ok, id}
    end

    test "of two creators at once, one makes the file and the other is refused",
         %{target: target} do
      ids = [Prima.Instance.new_id(), Prima.Instance.new_id()]

      answers =
        ids
        |> Enum.map(fn id -> Task.async(fn -> {id, Offline.create(target, id)} end) end)
        |> Task.await_many(30_000)

      assert [{made, :ok}] = Enum.filter(answers, &match?({_id, :ok}, &1))
      assert [{_other, {:error, :exists}}] = Enum.reject(answers, &match?({_id, :ok}, &1))
      assert recorded_id(target) == {:ok, made}
    end
  end

  describe "with_file/3" do
    test "the callback holds the file under an activation of its own, on the file's own repo",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, {instance, holders}} =
               Offline.with_file(target, id, fn instance ->
                 {:ok, :recorded} = Arca.ServerMetaStorage.put_new("offline-test", "written")
                 {instance, Offline.holders(target)}
               end)

      assert %Prima.Instance{id: ^id, activation: activation} = instance
      assert {:ok, [%{owner: ^activation}]} = holders
      assert meta(target, "offline-test") == {:ok, "written"}
    end

    test "the lease is released when the callback returns", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, :done} = Offline.with_file(target, id, fn _instance -> :done end)
      assert {:ok, []} = Offline.holders(target)
    end

    test "the lease is released when the callback raises, and the raise goes on",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert_raise RuntimeError, "the callback failed", fn ->
        Offline.with_file(target, id, fn _instance -> raise "the callback failed" end)
      end

      assert {:ok, []} = Offline.holders(target)
    end

    test "a file another holds is refused and left unchanged", %{target: target, id: id} do
      :ok = Offline.create(target, id)
      {:ok, slot} = take(target, "a-live-holder")

      assert {:error, :held_elsewhere} =
               Offline.with_file(target, id, fn _instance ->
                 Arca.ServerMetaStorage.put_new("offline-test", "written")
               end)

      assert [%Lease{owner: "a-live-holder", fence: fence, generation: 1}] = leases(target)
      assert fence == slot.fence
      assert meta(target, "offline-test") == {:error, :not_found}
    end

    test "while one holds the file, a second is refused", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, {:error, :held_elsewhere}} =
               Offline.with_file(target, id, fn _instance ->
                 Task.await(Task.async(fn -> Offline.with_file(target, id, fn _ -> :ran end) end))
               end)
    end

    test "a file of another CYFR, and no file, are refused", %{target: target, id: id} do
      assert {:error, :missing} = Offline.with_file(target, id, fn _ -> :ran end)
      refute File.exists?(target.database)

      :ok = Offline.create(target, id)

      assert {:error, :wrong_instance} =
               Offline.with_file(target, Prima.Instance.new_id(), fn _ -> :ran end)

      assert leases(target) == []
    end

    test "a file of no CYFR is refused by the opening's own check and left as it was",
         %{target: target, id: id} do
      # Tables and no record of the baseline: another program's file.
      {:ok, conn} = Exqlite.Sqlite3.open(target.database)
      :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE notes (body TEXT)")
      :ok = Exqlite.Sqlite3.close(conn)
      before = File.read!(target.database)

      assert {:error, {:wrong_schema, sentence}} = Offline.with_file(target, id, fn _ -> :ran end)
      assert sentence =~ "is not a CYFR's database"
      assert File.read!(target.database) == before
    end

    test "an empty file is no CYFR's yet: refused, and not migrated", %{target: target, id: id} do
      File.write!(target.database, "")

      assert {:error, :missing} = Offline.with_file(target, id, fn _ -> :ran end)
      assert File.read!(target.database) == ""
    end

    test "the lease is renewed while the callback runs", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, {first, renewed}} =
               Offline.with_file(target, id, fn _instance ->
                 {:ok, [%{lease_until: first}]} = Offline.holders(target)
                 {first, renewed(target, first, 8_000)}
               end)

      assert DateTime.compare(renewed, first) == :gt
    end

    # The holder's repo goes down with it, logging the reason.
    @tag :capture_log
    test "a renewal that finds the row taken ends the holder", %{target: target, id: id} do
      :ok = Offline.create(target, id)
      Process.flag(:trap_exit, true)

      holder =
        spawn_link(fn ->
          Offline.with_file(target, id, fn _instance ->
            # The row taken past its lease, as a successor takes it.
            {:ok, _} = lapse(target)
            {:ok, _slot} = take(target, "a-successor")
            receive do: (:never -> :ok)
          end)
        end)

      assert_receive {:EXIT, ^holder, {:lease_lost, :lost}}, 10_000
      assert [%Lease{owner: "a-successor"}] = leases(target)
    end
  end

  # ---- the file, read and written apart from the call under test ----------

  defp leases(target),
    do: on_file(target, fn -> Arca.Repo.all(Lease) end)

  defp recorded_id(target), do: meta(target, Arca.Instance.instance_key())

  defp meta(target, key), do: on_file(target, fn -> Arca.ServerMetaStorage.get(key) end)

  defp take(target, owner),
    do: on_file(target, fn -> Arca.ControlPlane.take_row("elsewhere@host", owner, 60_000) end)

  defp lapse(target) do
    on_file(target, fn ->
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)
      {1, _} = Arca.Repo.update_all(Lease, set: [lease_until: past])
      {:ok, past}
    end)
  end

  defp on_file(target, fun),
    do: Arca.Instance.on_own_repo(target.database, [], fn _repo -> fun.() end)

  # The lease as the holders read it, until it stands past `first` or the
  # deadline has passed: the renewal comes on its own cadence.
  defp renewed(target, first, within_ms),
    do: poll(target, first, System.monotonic_time(:millisecond) + within_ms)

  defp poll(target, first, deadline) do
    {:ok, [%{lease_until: until}]} = Offline.holders(target)

    if DateTime.compare(until, first) == :gt or System.monotonic_time(:millisecond) > deadline do
      until
    else
      # sleep-ok: a bounded poll for the renewal, which comes every 5 s.
      Process.sleep(100)
      poll(target, first, deadline)
    end
  end
end
