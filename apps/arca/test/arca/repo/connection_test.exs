# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.ConnectionTest do
  @moduledoc """
  A stopped pool has closed its file (`Arca.Repo.Connection`): when a
  maintenance command returns (`Arca.Instance.Offline`) and when an
  opening's supervisor has stopped as its owner stops it, no handle of
  this BEAM holds the file or its WAL, even while the caller still holds
  a statement it prepared, so the caller may overwrite the file at once
  and read back what it wrote; a running repo holds the file by its
  pool's connections alone. A pool stopped while a query runs and while a
  transaction is open stops within its limit, and the file is released
  while the client it cut off lives on. A stopped pool of one connection
  or of many, written to at once, leaves the file the database alone: its
  log folded in, `-wal` and `-shm` removed, and the rows read from the
  file by a fresh handle. A query an interrupt cuts short, while the
  interrupt stays set as a stopping pool's can, leaves no statement of it
  to defer the close.

  The cases that read this OS process's open descriptors from
  `/proc/self/fd` are tagged `:linux`; elsewhere they are excluded
  (`test_helper.exs`) and none of this runs. The overwrite read back
  whole is asserted beside the descriptors, not alone: alone it does not
  fail without `Arca.Repo.Connection`.
  """
  # The openings run on the plain pool a release runs (the suite's
  # configuration names the SQL sandbox's), and the cases make files of
  # their own: one case at a time.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.Instance.{Offline, Target}

  defmodule Standstill do
    # A pragma's value the test runs code from: the driver writes each
    # pragma out as it opens the file, in the process that opens it, and a
    # date is written out by its calendar, which is this module.
    def value(test, pause), do: %Date{calendar: __MODULE__, year: test, month: pause, day: 0}

    def date_to_string(test, pause, _day) do
      [supervisor | _] = Process.get(:"$ancestors")
      send(test, {:opening, supervisor, self()})
      # sleep-ok: none, or for good: the opening stands still until it is killed
      Process.sleep(pause)
      "0"
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "repo-connection-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(dir)

    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    %{
      instance: instance,
      target: %Target{database: Path.join(dir, "cyfr.db"), storage: {:local, dir}}
    }
  end

  # This OS process's descriptors on the file and its WAL.
  defp descriptors(database) do
    for fd <- File.ls!("/proc/self/fd"),
        {:ok, path} <- [File.read_link("/proc/self/fd/" <> fd)],
        path in [database, database <> "-wal"],
        do: path
  end

  # Two statements on the bound pool answered to the caller, who keeps
  # them: one prepared alone, one prepared and run.
  defp statements! do
    %{pid: pool} = Ecto.Adapter.lookup_meta(Arca.Repo.get_dynamic_repo())
    query = Exqlite.Query.build(statement: "SELECT count(*) FROM server_meta")
    {:ok, prepared} = DBConnection.prepare(pool, query, [])
    {:ok, executed, _result} = DBConnection.prepare_execute(pool, query, [], [])
    [prepared, executed]
  end

  # Something the opening writes, so its WAL holds frames a late close
  # would copy into the file.
  defp write!(instance) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.query!("INSERT INTO server_meta (key, value, updated_at) VALUES (?1, 'x', ?2)", [
        "connection-test-#{System.unique_integer([:positive])}",
        DateTime.to_iso8601(DateTime.utc_now())
      ])
    end)
  end

  # `count` rows written at once through `bind`, as many of them side by
  # side as the pool has connections to run them: their keys.
  defp written!(bind, count) do
    1..count
    |> Task.async_stream(
      fn n ->
        key = "folded-#{n}"

        bind.(fn ->
          Arca.Repo.query!(
            "INSERT INTO server_meta (key, value, updated_at) VALUES (?1, 'x', ?2)",
            [key, DateTime.to_iso8601(DateTime.utc_now())]
          )
        end)

        key
      end,
      max_concurrency: count
    )
    |> Enum.map(fn {:ok, key} -> key end)
  end

  # A repo started on the file from a process of its own, once the start's
  # opening has begun: its supervisor and the opening. Each attempt of the
  # opening stands still for `pause` before it touches the file, so under
  # `:infinity` the opening cannot end by itself, whatever the machine is
  # busy with.
  defp starting!(database, pause) do
    test = self()

    spawn(fn ->
      Arca.Repo.start_link(
        name: nil,
        database: database,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        custom_pragmas: [opening: Standstill.value(test, pause)]
      )
    end)

    assert_receive {:opening, supervisor, opening}, 5_000
    {supervisor, opening}
  end

  # What stands beside a stopped file, then the keys a fresh handle reads
  # from it.
  defp stopped_file(database) do
    beside = Enum.filter(["-wal", "-shm"], &File.exists?(database <> &1))
    {:ok, db} = Exqlite.Sqlite3.open(database)

    try do
      {:ok, rows} =
        Arca.Repo.select_unopened(
          db,
          "SELECT key FROM server_meta WHERE key LIKE 'folded-%' ORDER BY key",
          []
        )

      {beside, List.flatten(rows)}
    after
      Exqlite.Sqlite3.close(db)
    end
  end

  # The file overwritten, the caller's statements let go and collected,
  # and the file read back.
  defp overwritten_and_read_back(database, statements) do
    written = :crypto.strong_rand_bytes(256 * 1024)
    File.write!(database, written)
    # The statements are used here, so they are held to this point.
    [%Exqlite.Query{}, %Exqlite.Query{}] = statements
    :erlang.garbage_collect()
    File.read!(database) == written
  end

  # The openings started by a case run on the plain pool; put back at exit.
  defp plain_pool! do
    config = Application.fetch_env!(:arca, Arca.Repo)

    Prima.Test.Env.put_app_env(
      :arca,
      Arca.Repo,
      Keyword.put(config, :pool, DBConnection.ConnectionPool)
    )
  end

  # An opening's supervisor, stopped as its owner stops it.
  defp open!(instance, target) do
    {:ok, opening} = Arca.Instance.start_link({instance, target})
    Process.unlink(opening)
    on_exit(fn -> if Process.alive?(opening), do: Supervisor.stop(opening) end)
    opening
  end

  describe "a repo started on the file" do
    @tag :linux
    test "holds the file by its pool's connections alone, none by what its start left to collect",
         %{instance: instance, target: target} do
      :ok = Offline.create(target, instance.id)

      # A start whose processes collect nothing by chance: the BEAM's
      # default heap made large enough that the repo's supervisor ends its
      # start without a collection, and put back once it has started.
      {:min_heap_size, default} = :erlang.system_info(:min_heap_size)
      on_exit(fn -> :erlang.system_flag(:min_heap_size, default) end)
      :erlang.system_flag(:min_heap_size, 1_000_000)

      {:ok, repo} =
        Arca.Repo.start_link(
          name: nil,
          database: target.database,
          pool: DBConnection.ConnectionPool,
          pool_size: 1
        )

      :erlang.system_flag(:min_heap_size, default)

      on_exit(fn -> if Process.alive?(repo), do: Supervisor.stop(repo) end)
      Process.unlink(repo)

      # The pool's one connection is open once a query has run on it.
      Arca.Instance.bound(repo, fn -> Arca.Repo.query!("SELECT 1") end)
      held = descriptors(target.database)

      # A handle closed while statements of its own were alive stays open
      # until they are collected: the repo's supervisor collecting its
      # garbage closes nothing.
      :erlang.garbage_collect(repo)

      assert descriptors(target.database) == held
    end

    test "stopped, has folded its log into the file and removed -wal and -shm, for one connection and for ten",
         %{instance: instance, target: target} do
      for size <- [1, 10] do
        database = Path.join(Path.dirname(target.database), "pool-#{size}.db")
        :ok = Offline.create(%{target | database: database}, instance.id)

        {:ok, repo} =
          Arca.Repo.start_link(
            name: nil,
            database: database,
            pool: DBConnection.ConnectionPool,
            pool_size: size
          )

        Process.unlink(repo)
        keys = written!(&Arca.Instance.bound(repo, &1), size * 4)

        :ok = Supervisor.stop(repo)

        assert stopped_file(database) == {[], Enum.sort(keys)}, "a pool of #{size}"
      end
    end

    test "whose supervisor ends while its start opens the file takes the start's opening with it",
         %{target: target} do
      {supervisor, opening} = starting!(target.database, :infinity)
      watched = Process.monitor(opening)

      Process.exit(supervisor, :kill)

      assert_receive {:DOWN, ^watched, :process, ^opening, :killed}, 5_000
    end

    test "whose supervisor ends while its start waits on the file leaves the file as it was once it comes free",
         %{target: target} do
      # A file another connection holds exclusively: the start's opening of
      # it waits, attempting it again and again.
      {:ok, holder} = Exqlite.Sqlite3.open(target.database)
      on_exit(fn -> Exqlite.Sqlite3.close(holder) end)
      :ok = Exqlite.Sqlite3.execute(holder, "BEGIN EXCLUSIVE")

      {supervisor, opening} = starting!(target.database, 0)
      # sleep-ok: gives the start time to be waiting, inside the driver were
      # it to wait there; one that is not yet, or no more, is as true a case
      Process.sleep(100)

      watched = Process.monitor(opening)
      Process.exit(supervisor, :kill)
      assert_receive {:DOWN, ^watched, :process, ^opening, _reason}, 5_000

      # The holder lets go at once: a start that waited inside the driver
      # would take the file when its sleep there ended, at most 50 ms on;
      # a killed start's last driver call answers busy at once.
      :ok = Exqlite.Sqlite3.close(holder)
      # sleep-ok: an absence, three times the driver's longest busy sleep (50 ms)
      Process.sleep(150)
      assert File.ls!(Path.dirname(target.database)) == ["cyfr.db"]
      assert File.stat!(target.database).size == 0
    end
  end

  describe "a query an interrupt cuts short" do
    @tag :linux
    test "leaves no statement to collect though the interrupt, still set, refuses its prepare again",
         %{target: target} do
      {:ok, state} = Arca.Repo.Connection.connect(database: target.database, journal_mode: :wal)
      test = self()

      # A client whose heap is large from its start, so it collects
      # nothing by chance.
      client =
        :erlang.spawn_opt(
          fn ->
            rows =
              "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1000000000)"

            # A stream part-way through: SQLite clears an interrupt only once
            # no statement of the handle runs, so it is still set when the
            # count's failure prepares the count again.
            stream = Exqlite.Query.build(statement: rows <> " SELECT x FROM c")

            {:ok, stream, cursor, state} =
              Arca.Repo.Connection.handle_declare(stream, [], [], state)

            {:cont, _rows, state} =
              Arca.Repo.Connection.handle_fetch(stream, cursor, [max_rows: 1], state)

            send(test, :counting)
            count = Exqlite.Query.build(statement: rows <> " SELECT count(*) FROM c")
            {:error, error, state} = Arca.Repo.Connection.handle_execute(count, [], [], state)

            {:ok, _result, state} =
              Arca.Repo.Connection.handle_deallocate(stream, cursor, [], state)

            :ok = Arca.Repo.Connection.disconnect(error, state)
            send(test, {:counted, error})
            receive do: (:never -> :ok)
          end,
          min_heap_size: 1_000_000
        )

      on_exit(fn -> Process.exit(client, :kill) end)
      assert_receive :counting

      wait_until(
        fn ->
          match?(
            {:current_function, {Exqlite.Sqlite3NIF, :multi_step, 3}},
            Process.info(client, :current_function)
          )
        end,
        5_000,
        "the count running"
      )

      :ok = Exqlite.Sqlite3.cancel(state.sqlite.db)

      assert_receive {:counted, %Exqlite.Error{message: "interrupted"}}, 5_000
      # The handle closed whole while the client idles: the count's
      # statement was collected, not left to defer the close.
      assert descriptors(target.database) == []
      assert Process.alive?(client)
    end
  end

  describe "Arca.Instance.Offline.with_file/3" do
    @tag :linux
    test "has closed the file when it returns, though the caller holds statements of it, and the file overwritten reads back as written",
         %{instance: instance, target: target} do
      :ok = Offline.create(target, instance.id)

      {:ok, statements} =
        Offline.with_file(target, instance.id, fn bound, _slot ->
          write!(bound)
          statements!()
        end)

      assert descriptors(target.database) == []
      assert overwritten_and_read_back(target.database, statements)
    end

    @tag :linux
    test "has closed the file when it returns, though the caller keeps a stream suspended in a transaction that has ended",
         %{instance: instance, target: target} do
      :ok = Offline.create(target, instance.id)
      names = from(m in "sqlite_master", select: m.name)

      {:ok, {:ok, {:suspended, [_first], continuation}}} =
        Offline.with_file(target, instance.id, fn _bound, _slot ->
          Arca.Repo.read_transaction(fn ->
            Arca.Repo.stream(names, max_rows: 1)
            |> Enumerable.reduce({:cont, []}, fn name, read -> {:suspend, [name | read]} end)
          end)
        end)

      assert descriptors(target.database) == []
      # The stream is kept to this point.
      assert is_function(continuation, 1)
    end
  end

  describe "an opening stopped as its owner stops it" do
    setup do
      plain_pool!()
    end

    @tag :linux
    test "has closed the file when the stop returns, though a caller holds statements of it, and the file overwritten reads back as written",
         %{instance: instance, target: target} do
      opening = open!(instance, target)
      write!(instance)
      statements = Arca.Instance.bind(instance, &statements!/0)

      :ok = Supervisor.stop(opening, :shutdown, 30_000)

      assert descriptors(target.database) == []
      assert overwritten_and_read_back(target.database, statements)
    end

    test "has folded its log into the file and removed -wal and -shm when the stop returns, the rows read from the file",
         %{instance: instance, target: target} do
      opening = open!(instance, target)
      keys = written!(&Arca.Instance.bind(instance, &1), 40)

      :ok = Supervisor.stop(opening, :shutdown, 30_000)

      assert stopped_file(target.database) == {[], Enum.sort(keys)}
    end

    @tag :linux
    test "stops within its limit while a query runs and a transaction is open, and the file is released while the cut-off client lives on",
         %{instance: instance, target: target} do
      opening = open!(instance, target)
      test = self()

      in_transaction =
        spawn(fn ->
          Arca.Instance.bind(instance, fn ->
            Arca.Repo.transaction(fn ->
              Arca.Repo.query!(
                "INSERT INTO server_meta (key, value, updated_at) VALUES ('open', 'x', ?1)",
                [
                  DateTime.to_iso8601(DateTime.utc_now())
                ]
              )

              send(test, :in_transaction)
              receive do: (:never -> :ok)
            end)
          end)
        end)

      # A query that runs until it is cut short: every row of a long count.
      counting =
        spawn(fn ->
          # A client whose heap does not fill before it idles, so it
          # collects nothing by chance.
          Process.flag(:min_heap_size, 1_000_000)

          answer =
            try do
              Arca.Instance.bind(instance, fn ->
                Arca.Repo.query(
                  "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1000000000) " <>
                    "SELECT count(*) FROM c",
                  [],
                  timeout: :infinity
                )
              end)
            catch
              kind, reason -> {kind, reason}
            end

          send(test, {:counted, answer})
          receive do: (:never -> :ok)
        end)

      on_exit(fn -> Enum.each([in_transaction, counting], &Process.exit(&1, :kill)) end)
      assert_receive :in_transaction

      # The count is running once its process is inside SQLite's step:
      # exqlite's fetch_all steps through `multi_step/3`, a native function
      # of its own, apart from the prepare, bind and columns before it.
      wait_until(
        fn ->
          match?(
            {:current_function, {Exqlite.Sqlite3NIF, :multi_step, 3}},
            Process.info(counting, :current_function)
          )
        end,
        5_000,
        "the count running"
      )

      assert :ok = Supervisor.stop(opening, :shutdown, 10_000)
      assert_receive {:counted, answer}, 5_000
      refute match?({:ok, _}, answer)

      # A client cut off in the middle of a query may hold the file a
      # moment past the stop (the module's stated limit), never for as long
      # as it lives on idle, as this one does.
      wait_until(fn -> descriptors(target.database) == [] end, 2_000, "the file released")
      assert Process.alive?(counting)
    end
  end
end
