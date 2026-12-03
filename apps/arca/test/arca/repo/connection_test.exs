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
  while the client it cut off lives on.

  Every case reads this OS process's open descriptors from
  `/proc/self/fd` and is tagged `:linux`; elsewhere they are excluded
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

    test "whose supervisor ends while its start waits on the file takes the start's opening with it",
         %{target: target} do
      # A file another connection holds exclusively: the start's opening of
      # it waits in SQLite's busy handler, up to the busy timeout.
      {:ok, holder} = Exqlite.Sqlite3.open(target.database)
      on_exit(fn -> Exqlite.Sqlite3.close(holder) end)
      :ok = Exqlite.Sqlite3.execute(holder, "BEGIN EXCLUSIVE")

      test = self()

      starter =
        spawn(fn ->
          send(
            test,
            {:started,
             Arca.Repo.start_link(
               name: nil,
               database: target.database,
               pool: DBConnection.ConnectionPool,
               pool_size: 1
             )}
          )
        end)

      wait_until(
        fn -> match?({:links, [_]}, Process.info(starter, :links)) end,
        5_000,
        "the repo's supervisor started"
      )

      {:links, [supervisor]} = Process.info(starter, :links)

      wait_until(
        fn -> match?({:monitors, [{:process, _}]}, Process.info(supervisor, :monitors)) end,
        5_000,
        "the start opening the file"
      )

      {:monitors, [{:process, opening}]} = Process.info(supervisor, :monitors)
      watched = Process.monitor(opening)

      Process.exit(supervisor, :kill)

      # Killed with its supervisor, not ended on its own once its wait on
      # the file has passed.
      assert_receive {:DOWN, ^watched, :process, ^opening, :killed}, 5_000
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
