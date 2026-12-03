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

    test "a file that holds no table, and a half-made one, are answered as they are",
         %{target: target} do
      File.write!(target.database, "")
      assert {:error, :unbuilt} = Offline.holders(target)
      assert File.read!(target.database) == ""

      before = half_made!(target)
      assert {:error, {:half_made, sentence}} = Offline.holders(target)
      assert sentence =~ "holds only the record of its migrations"
      assert File.read!(target.database) == before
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

    test "a file made and never built, and a half-made one, are said as they are and kept",
         %{target: target, id: id} do
      File.write!(target.database, "")
      assert {:error, :unbuilt} = Offline.create(target, id)
      assert File.read!(target.database) == ""

      before = half_made!(target)
      assert {:error, {:half_made, _sentence}} = Offline.create(target, id)
      assert File.read!(target.database) == before
    end

    test "of two creators at once, one makes the file and the other is refused",
         %{target: target} do
      ids = [Prima.Instance.new_id(), Prima.Instance.new_id()]

      answers =
        ids
        |> Enum.map(fn id -> Task.async(fn -> {id, Offline.create(target, id)} end) end)
        |> Task.await_many(30_000)

      assert [{made, :ok}] = Enum.filter(answers, &match?({_id, :ok}, &1))
      # The other finds the file made, as far as the one making it has got:
      # empty, migrating or built.
      assert [{_other, {:error, refusal}}] = Enum.reject(answers, &match?({_id, :ok}, &1))
      assert refusal in [:exists, :unbuilt] or match?({:half_made, _sentence}, refusal)
      assert recorded_id(target) == {:ok, made}
    end

    test "many fresh files made at once are each built", %{dir: dir} do
      made =
        1..16
        |> Enum.map(fn n ->
          id = Prima.Instance.new_id()
          target = %Target{database: Path.join([dir, "#{n}", "cyfr.db"]), storage: {:local, dir}}
          Task.async(fn -> {target, id, Offline.create(target, id)} end)
        end)
        |> Task.await_many(60_000)

      for {target, id, answer} <- made do
        assert answer == :ok
        assert recorded_id(target) == {:ok, id}
      end
    end
  end

  describe "with_file/3" do
    test "the callback holds the file under an activation of its own, on the file's own repo",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)

      held =
        Offline.with_file(target, id, fn instance, slot ->
          {:ok, :recorded} =
            Arca.ServerMetaStorage.put_new(instance, "offline-test", "written")

          {instance, slot, Offline.holders(target)}
        end)

      # The callback is handed the file's CYFR under the hold's own
      # activation, which is the slot's owner.
      assert {:ok, {%Prima.Instance{id: ^id, activation: activation}, slot, holders}} = held
      assert %{owner: ^activation, generation: 1} = slot
      assert is_binary(activation) and activation != "elsewhere"
      assert {:ok, [%{owner: ^activation}]} = holders
      assert meta(target, "offline-test") == {:ok, "written"}
    end

    # The suite's seed, the athanor rows a test's fixtures name, writes
    # through the file's own plain pool as through the suite's sandboxed
    # one, and once.
    test "the suite's seed writes its athanor rows into a held file, and a second seed adds none",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)
      assert athanors(target) == []

      assert {:ok, :ok} =
               Offline.with_file(target, id, fn instance, _slot ->
                 Arca.Test.Actor.seed_athanors!(instance)
               end)

      seeded = athanors(target)
      assert {"ath_test", "test", "Test test"} in seeded
      assert Enum.all?(seeded, fn {_id, slug, name} -> name == "Test " <> slug end)

      assert {:ok, :ok} =
               Offline.with_file(target, id, fn instance, _slot ->
                 Arca.Test.Actor.seed_athanors!(instance)
               end)

      assert athanors(target) == seeded
    end

    # The renewer finds the row taken at its next renewal, 5 s on; the
    # callback answers well before it.
    test "a write after the row was taken over is refused, and the lease is not said released",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:error, {:not_released, :taken}} =
               Offline.with_file(target, id, fn instance, slot ->
                 # The pause past the lease, in which a successor takes the row.
                 {:ok, _} = lapse(target)
                 {:ok, _successor} = take(target, "a-successor")

                 send(
                   self(),
                   {:written,
                    Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance), slot),
                    Arca.CipherRotation.swap(
                      Prima.Actor.system(instance),
                      :webhooks,
                      "wh_offline",
                      "sealed-before",
                      %{secret_encrypted: "sealed-after"},
                      slot
                    )}
                 )

                 :written
               end)

      assert_received {:written, {:error, :not_owner}, {:error, :not_owner}}
      assert meta(target, "restore_pending") == {:error, :not_found}
      assert [%Lease{owner: "a-successor"}] = leases(target)
    end

    test "the lease is released when the callback returns", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, :done} = Offline.with_file(target, id, fn _instance, _slot -> :done end)
      assert {:ok, []} = Offline.holders(target)
    end

    test "the lease is released when the callback raises, and the raise goes on",
         %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert_raise RuntimeError, "the callback failed", fn ->
        Offline.with_file(target, id, fn _instance, _slot -> raise "the callback failed" end)
      end

      assert {:ok, []} = Offline.holders(target)
    end

    test "a file another holds is refused and left unchanged", %{target: target, id: id} do
      :ok = Offline.create(target, id)
      {:ok, slot} = take(target, "a-live-holder")

      assert {:error, :held_elsewhere} =
               Offline.with_file(target, id, fn _instance, _slot ->
                 Arca.ServerMetaStorage.put_new("offline-test", "written")
               end)

      assert [%Lease{owner: "a-live-holder", fence: fence, generation: 1}] = leases(target)
      assert fence == slot.fence
      assert meta(target, "offline-test") == {:error, :not_found}
    end

    test "while one holds the file, a second is refused", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, {:error, :held_elsewhere}} =
               Offline.with_file(target, id, fn _instance, _slot ->
                 Task.await(
                   Task.async(fn ->
                     Offline.with_file(target, id, fn _instance, _slot -> :ran end)
                   end)
                 )
               end)
    end

    test "a file of another CYFR, and no file, are refused", %{target: target, id: id} do
      assert {:error, :missing} = Offline.with_file(target, id, fn _instance, _slot -> :ran end)
      refute File.exists?(target.database)

      :ok = Offline.create(target, id)

      assert {:error, :wrong_instance} =
               Offline.with_file(target, Prima.Instance.new_id(), fn _instance, _slot -> :ran end)

      assert leases(target) == []
    end

    test "a file of no CYFR is refused by the opening's own check and left as it was",
         %{target: target, id: id} do
      # Tables and no record of the baseline: another program's file.
      {:ok, conn} = Exqlite.Sqlite3.open(target.database)
      :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE notes (body TEXT)")
      :ok = Exqlite.Sqlite3.close(conn)
      before = File.read!(target.database)

      assert {:error, {:wrong_schema, sentence}} =
               Offline.with_file(target, id, fn _instance, _slot -> :ran end)

      assert sentence =~ "is not a CYFR's database"
      assert File.read!(target.database) == before
    end

    test "an empty file is no CYFR's yet: refused, and not migrated", %{target: target, id: id} do
      File.write!(target.database, "")

      assert {:error, :unbuilt} = Offline.with_file(target, id, fn _instance, _slot -> :ran end)
      assert File.read!(target.database) == ""
    end

    test "a half-made file is refused as such and left as it was", %{target: target, id: id} do
      before = half_made!(target)

      assert {:error, {:half_made, sentence}} =
               Offline.with_file(target, id, fn _instance, _slot -> :ran end)

      assert sentence =~ "Remove it"
      assert File.read!(target.database) == before
    end

    test "the lease is renewed while the callback runs", %{target: target, id: id} do
      :ok = Offline.create(target, id)

      assert {:ok, {first, renewed}} =
               Offline.with_file(target, id, fn _instance, _slot ->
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
          Offline.with_file(target, id, fn _instance, _slot ->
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

  describe "delete_storage/2" do
    test "deletes one CYFR's local root, none of another's, and answers :ok again",
         %{dir: dir} do
      [{a, a_target, a_root}, {_b, _b_target, b_root}] = side_by_side!(dir)
      b_before = tree(b_root)

      assert Offline.delete_storage(a_target, a) == :ok
      refute File.exists?(a_root)
      assert tree(b_root) == b_before
      assert File.exists?(a_target.database)

      assert Offline.delete_storage(a_target, a) == :ok
      File.rm!(a_target.database)
      assert Offline.delete_storage(a_target, a) == :ok
    end

    test "refuses a place that does not end in the CYFR's id, deleting nothing",
         %{dir: dir} do
      [{a, a_target, a_root}, {b, _b_target, b_root}] = side_by_side!(dir)
      before = tree(dir)

      for storage <- [
            {:local, dir},
            {:local, Path.join([dir, "cyfrs", a])},
            {:local, Path.join([dir, "cyfrs", b, "storage"])},
            {:local, Path.join([dir, "cyfrs", a, "storage", "..", "..", b, "storage"])},
            {:local, "storage"},
            {:s3, s3_options(nil)},
            {:s3, s3_options("")},
            {:s3, s3_options("/")},
            {:s3, s3_options("hosted")},
            {:s3, s3_options("hosted/#{b}")},
            {:s3, s3_options("hosted/#{a}x")}
          ] do
        assert Offline.delete_storage(%{a_target | storage: storage}, a) ==
                 {:error, :not_its_place},
               inspect(storage)
      end

      assert Offline.delete_storage(%{a_target | storage: {:local, b_root}}, "") ==
               {:error, :not_its_place}

      assert tree(dir) == before
      assert File.exists?(a_root)
    end

    test "refuses while the file's lease is held, deleting nothing", %{dir: dir} do
      [{a, a_target, a_root}, _b] = side_by_side!(dir)
      before = tree(a_root)
      {:ok, _slot} = take(a_target, "a-live-holder")

      assert Offline.delete_storage(a_target, a) == {:error, :held_elsewhere}
      assert tree(a_root) == before

      {:ok, _past} = lapse(a_target)
      assert Offline.delete_storage(a_target, a) == :ok
      refute File.exists?(a_root)
    end

    test "deletes every object under one CYFR's prefix, none under another's, and answers :ok again",
         %{dir: dir} do
      [{a, a_target, _a_root}, {b, _b_target, _b_root}] = side_by_side!(dir)
      bucket = bucket!()

      # More than one batch of DeleteObjects under A, the same keys under B.
      relative = for n <- 1..1_005, do: "athanors/ath_one/data/#{n}.json"
      put_objects!(bucket, for(id <- [a, b], key <- relative, do: "hosted/#{id}/#{key}"))
      put_objects!(bucket, ["hosted/#{a}x/beside", "hosted/top", "elsewhere/#{a}/kept"])
      b_before = objects(bucket, "hosted/#{b}/")

      s3 = %{a_target | storage: {:s3, s3_options("/hosted/#{a}/")}}
      assert Offline.delete_storage(s3, a) == :ok

      assert objects(bucket, "hosted/#{a}/") == []
      assert objects(bucket, "hosted/#{b}/") == b_before
      assert length(b_before) == 1_005

      assert objects(bucket, "") |> Enum.reject(&String.starts_with?(&1, "hosted/#{b}/")) ==
               Enum.sort(["elsewhere/#{a}/kept", "hosted/#{a}x/beside", "hosted/top"])

      assert Offline.delete_storage(s3, a) == :ok
    end
  end

  # A and B lie side by side, each holding the same relative files.
  defp side_by_side!(dir) do
    for id <- [Prima.Instance.new_id(), Prima.Instance.new_id()] do
      root = Path.join([dir, "cyfrs", id, "storage"])

      target = %Target{
        database: Path.join([dir, "cyfrs", id, "cyfr.db"]),
        storage: {:local, root}
      }

      :ok = Offline.create(target, id)

      for file <- ["athanors/ath_one/data/notes.json", "cache/blob"] do
        File.mkdir_p!(Path.dirname(Path.join(root, file)))
        File.write!(Path.join(root, file), "same bytes")
      end

      {id, target, root}
    end
  end

  defp tree(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true), File.regular?(path) do
      {Path.relative_to(path, root), File.read!(path)}
    end
    |> Enum.sort()
  end

  defp s3_options(prefix) do
    [
      bucket: "offline-bucket",
      region: "us-east-1",
      endpoint: "http://localhost:9000",
      access_key_id: "AKIATEST",
      secret_access_key: "secret/test+key",
      prefix: prefix,
      path_style: true
    ]
  end

  # An object store of the test's own, its keys in an Agent: ListObjectsV2
  # in one page and DeleteObjects, as the adapter speaks them.
  defp bucket! do
    {:ok, bucket} = Agent.start_link(fn -> MapSet.new() end)

    Req.Test.stub(:offline_s3, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case {conn.method, String.trim_trailing(conn.request_path, "/"), conn.query_params} do
        {"GET", "/offline-bucket", %{"list-type" => "2", "prefix" => prefix}} ->
          keys = bucket |> Agent.get(& &1) |> Enum.filter(&String.starts_with?(&1, prefix))

          xml =
            "<ListBucketResult><IsTruncated>false</IsTruncated>" <>
              Enum.map_join(
                Enum.sort(keys),
                "",
                &"<Contents><Key>#{&1}</Key><Size>1</Size></Contents>"
              ) <>
              "</ListBucketResult>"

          Plug.Conn.send_resp(conn, 200, xml)

        {"POST", "/offline-bucket", %{"delete" => _}} ->
          keys = for [_, key] <- Regex.scan(~r{<Key>([^<]+)</Key>}, body), do: key
          Agent.update(bucket, &MapSet.difference(&1, MapSet.new(keys)))
          Plug.Conn.send_resp(conn, 200, "<DeleteResult></DeleteResult>")
      end
    end)

    Req.default_options(plug: {Req.Test, :offline_s3})
    on_exit(fn -> Req.default_options([]) end)
    bucket
  end

  defp put_objects!(bucket, keys), do: Agent.update(bucket, &MapSet.union(&1, MapSet.new(keys)))

  defp objects(bucket, prefix),
    do: bucket |> Agent.get(& &1) |> Enum.filter(&String.starts_with?(&1, prefix)) |> Enum.sort()

  defp leases(target),
    do: on_file(target, fn -> Arca.Repo.all(Lease) end)

  defp recorded_id(target), do: meta(target, Arca.Instance.instance_key())

  defp meta(target, key), do: on_file(target, fn -> Arca.ServerMetaStorage.get(key) end)

  # Every athanor row of the file, `{id, slug, name}`, by id.
  defp athanors(target) do
    on_file(target, fn ->
      Arca.Schemas.Athanor
      |> Arca.Repo.all()
      |> Enum.map(&{&1.id, &1.slug, &1.name})
      |> Enum.sort()
    end)
  end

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
    do: Arca.Instance.on_own_repo(target.database, fn _repo -> fun.() end)

  # What a making of the file stopped mid-migration leaves: the migrator's
  # ledger and nothing else. Answers the file's bytes.
  defp half_made!(target) do
    File.rm(target.database)
    {:ok, conn} = Exqlite.Sqlite3.open(target.database)

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, inserted_at TEXT)"
      )

    :ok = Exqlite.Sqlite3.close(conn)
    File.read!(target.database)
  end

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
