# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.InstanceTest do
  @moduledoc """
  One opening's file: what `Arca.Instance` checks before anything starts,
  what it starts, the owner `Arca.ControlPlane.owner/1` reads for it, and
  how every write reaches the file of the CYFR it was made for, and none
  of an opening that has ended.

  Each case opens CYFRs of its own, on files in a folder of its own,
  beside the suite's opening (`Arca.Test.SuiteBoot`), which it leaves
  running: an opening is one CYFR's, and many run in one BEAM. A case
  that asks what an opening's file holds reads it on a connection of its
  own, as an operator reads it.
  """

  # The openings register in the BEAM's registry, and some cases switch
  # the claimant on for the BEAM: alone.
  use ExUnit.Case, async: false

  alias Arca.Instance.Target

  @moduletag :tmp_dir

  setup %{tmp_dir: dir}, do: {:ok, dir: dir}

  defp opening(dir, name \\ "cyfr.db") do
    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    {instance, %Target{database: Path.join(dir, name), storage: {:local, dir}}}
  end

  # The next opening of the same CYFR: another activation.
  defp next(%Prima.Instance{} = instance),
    do: %Prima.Instance{instance | activation: Prima.Instance.new_activation()}

  # An opening started under the case's supervisor, under an id of its
  # own, so a case runs several.
  defp start_opening!({instance, _target} = opening) do
    start_supervised!(
      Supervisor.child_spec({Arca.Instance, opening}, id: {Arca.Instance, instance.activation})
    )
  end

  defp stop_opening!(%Prima.Instance{activation: activation}),
    do: :ok = stop_supervised!({Arca.Instance, activation})

  # The processes of the BEAM's registry of openings that hold its entries.
  defp registry_partitions do
    for {_id, pid, :worker, _modules} <- Supervisor.which_children(Arca.Instance.Registry),
        is_pid(pid),
        do: pid
  end

  # An opening of its own beside the suite's, on a file under `dir`.
  defp open_beside!(dir, name) do
    {instance, _} = opening(dir)

    target = %Target{
      database: Path.join([dir, name, "cyfr.db"]),
      storage: {:local, Path.join([dir, name, "data"])}
    }

    start_opening!({instance, target})
    instance
  end

  # The file read on a connection of its own, as an operator reads it.
  defp read_meta(database, key) do
    case read_rows(database, "SELECT value FROM server_meta WHERE key = '#{key}'") do
      [[value]] -> value
      [] -> nil
    end
  end

  defp read_rows(database, sql) do
    {:ok, conn} = Exqlite.Sqlite3.open(database)

    try do
      {:ok, statement} = Exqlite.Sqlite3.prepare(conn, sql)
      {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, statement)
      rows
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp write_meta(database, key, value) do
    {:ok, conn} = Exqlite.Sqlite3.open(database)

    try do
      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "UPDATE server_meta SET value = '#{value}' WHERE key = '#{key}'"
        )
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  describe "the open instance" do
    test "owner/1 answers none for a CYFR with no opening", %{dir: dir} do
      {instance, _target} = opening(dir)

      assert Arca.Instance.lookup(instance.id) == :none
      refute Arca.Instance.open?(instance)
      assert Arca.ControlPlane.owner(instance) == :none
    end

    test "owner/1 answers the activation of the open instance, and none once it has stopped",
         %{dir: dir} do
      {instance, target} = opening(dir)
      pid = start_opening!({instance, target})

      assert Arca.Instance.lookup(instance.id) == {:ok, instance}
      assert Arca.Instance.target(instance) == {:ok, target}
      assert Arca.ControlPlane.owner(instance) == {:ok, instance.activation}

      stop_opening!(instance)
      refute Process.alive?(pid)

      assert Arca.Instance.lookup(instance.id) == :none
      assert Arca.ControlPlane.owner(instance) == :none
    end

    # The registry drops a stopped opening's entries when its partitions
    # have handled the exits, which can be after the stop has returned:
    # held still, they still hold every entry the opening registered.
    test "an opening whose stop has returned answers closed before the registry has dropped it",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_opening!({instance, target})
      assert is_pid(Arca.Instance.whereis(instance, Arca.WriteTurn))
      actor = Prima.Actor.system(instance)

      partitions = registry_partitions()
      assert partitions != []
      Enum.each(partitions, &:sys.suspend/1)

      try do
        stop_opening!(instance)

        assert Arca.Instance.lookup(instance.id) == :none
        refute Arca.Instance.open?(instance)
        assert Arca.Instance.pool(instance) == {:error, :instance_closed}
        assert Arca.Instance.target(instance) == {:error, :instance_closed}
        assert Arca.Instance.whereis(instance, Arca.WriteTurn) == nil
        assert Arca.ControlPlane.owner(instance) == :none
        assert Arca.Instance.bind(instance, fn -> :bound end) == {:error, :instance_closed}
        assert Arca.Athanors.get(actor, "ath_test") == {:error, :instance_closed}
      after
        Enum.each(partitions, &:sys.resume/1)
      end
    end

    test "where no claimant runs, a standing lost or run out leaves no owner", %{dir: dir} do
      {instance, target} = opening(dir)
      start_opening!({instance, target})
      assert Arca.ControlPlane.owner(instance) == {:ok, instance.activation}

      :ok = Arca.ControlPlane.record(instance, :lost)
      assert Arca.ControlPlane.owner(instance) == :none
      refute Arca.ControlPlane.owner?(instance, instance.activation)

      :ok = Arca.ControlPlane.record(instance, {:held, 0})
      assert Arca.ControlPlane.owner(instance) == :none

      :ok = Arca.ControlPlane.record(instance, {:held, 60_000})
      assert Arca.ControlPlane.owner?(instance, instance.activation)
    end

    test "a supervisor killed outright leaves no owner behind", %{dir: dir} do
      {instance, _target} = opening = opening(dir)
      {:ok, pid} = Arca.Instance.start_link(opening)
      Process.unlink(pid)

      # Its children go on their own once it is gone: each is awaited, so
      # nothing of it outlives the case.
      children =
        for {_id, child, _type, _modules} <- Supervisor.which_children(pid),
            is_pid(child),
            do: {child, Process.monitor(child)}

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert Arca.ControlPlane.owner(instance) == :none

      for {child, ref} <- children, do: assert_receive({:DOWN, ^ref, :process, ^child, _}, 5_000)
    end

    test "the next opening's activation is the owner, never the last one's", %{dir: dir} do
      {first, target} = opening(dir)
      start_opening!({first, target})
      stop_opening!(first)

      second = next(first)
      start_opening!({second, target})

      assert Arca.ControlPlane.owner(second) == {:ok, second.activation}
      assert Arca.ControlPlane.owner(first) == :none
      refute second.activation == first.activation
    end

    test "another CYFR's opening beside it leaves its owner as it was", %{dir: dir} do
      a = open_beside!(dir, "a")
      b = open_beside!(dir, "b")

      assert Arca.ControlPlane.owner(a) == {:ok, a.activation}
      assert Arca.ControlPlane.owner(b) == {:ok, b.activation}

      stop_opening!(b)
      assert Arca.ControlPlane.owner(a) == {:ok, a.activation}
      assert Arca.ControlPlane.owner(b) == :none
    end
  end

  describe "the owner where a claimant runs" do
    setup do
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      :ok
    end

    test "a lease process killed after its renewal hands the next opening nothing it cached",
         %{dir: dir} do
      node = Atom.to_string(node())
      lease_ms = 3_000
      {first, target} = opening(dir)
      start_opening!({first, target})

      # The first opening's lease process: it takes the row, renews it, and
      # is killed outright, so nothing of it runs a cleanup.
      test = self()

      lease =
        spawn(fn ->
          {:ok, _slot} = Arca.ControlPlane.take(first, node, lease_ms)
          {:ok, renewed} = Arca.ControlPlane.renew(first, lease_ms)
          send(test, {:renewed, renewed})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:renewed, renewed}, 5_000
      :ok = Arca.ControlPlane.declare_open(first)
      assert Arca.ControlPlane.owner(first) == {:ok, first.activation}

      ref = Process.monitor(lease)
      Process.exit(lease, :kill)
      assert_receive {:DOWN, ^ref, :process, ^lease, :killed}
      stop_opening!(first)

      second = next(first)
      start_opening!({second, target})

      # Nothing the killed process cached is the second opening's.
      assert Arca.ControlPlane.held(second) == :none
      refute Arca.ControlPlane.held?(second)

      # The first opening's row still stands: the second waits for it, and
      # meanwhile nothing names an owner or a slot.
      assert {:busy, %{owner: owner}} = Arca.ControlPlane.take(second, node, lease_ms)
      assert owner == first.activation
      assert Arca.ControlPlane.owner(second) == :none
      assert Arca.ControlPlane.member_slot(second) == {:error, :not_owner}
      refute Arca.ControlPlane.owner?(second, first.activation)
      assert Arca.ControlPlane.declare_open(second) == :lost

      # A write of the first opening's lease process that landed after the
      # second began names the first opening, which is not open: it
      # records nothing of the second's.
      :ok = Arca.ControlPlane.record_slot(first, renewed)
      :ok = Arca.ControlPlane.record(first, {:held, lease_ms})
      assert Arca.ControlPlane.owner(second) == :none
      assert Arca.ControlPlane.member_slot(second) == {:error, :not_owner}
      assert Arca.ControlPlane.declare_open(second) == :lost

      slot = take_once_free(second, node, lease_ms, 100)
      assert slot.owner == second.activation

      # Won, and not yet declared open: the slot is the opening's own, and
      # no claimant has an owner to claim for.
      assert Arca.ControlPlane.member_slot(second) == {:ok, slot}
      assert Arca.ControlPlane.owner(second) == :none

      assert Arca.ControlPlane.declare_open(first) == :lost
      assert Arca.ControlPlane.declare_open(second) == :ok
      assert Arca.ControlPlane.owner(second) == {:ok, second.activation}
      assert Arca.ControlPlane.owner?(second, second.activation)
      refute Arca.ControlPlane.owner?(second, first.activation)
      assert Arca.ControlPlane.owner(first) == :none
    end
  end

  describe "a refused opening" do
    setup do
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      :ok
    end

    test "leaves the live opening's owner, standing and slot as they were", %{dir: dir} do
      {live, target} = opening(dir)
      start_opening!({live, target})
      {:ok, slot} = Arca.ControlPlane.take(live, Atom.to_string(node()), 60_000)
      :ok = Arca.ControlPlane.declare_open(live)

      answers = fn ->
        {Arca.ControlPlane.owner(live), Arca.ControlPlane.held?(live),
         Arca.ControlPlane.member_slot(live)}
      end

      before = answers.()
      assert before == {{:ok, live.activation}, true, {:ok, slot}}

      # Another CYFR's opening of the live file.
      {other, _} = opening(dir)
      assert Arca.Instance.start_link({other, target}) == {:error, :wrong_instance}
      assert answers.() == before

      # A second opening of the live CYFR, while its first runs: its
      # refusal is an exit the case traps.
      Process.flag(:trap_exit, true)
      first = Arca.Instance.whereis(live, Arca.Instance)
      assert Arca.Instance.start_link({next(live), target}) == {:error, {:already_open, first}}
      assert answers.() == before

      # Another CYFR's opening of a file of its own opens beside it.
      {another, elsewhere} = opening(dir, "elsewhere.db")
      start_opening!({another, elsewhere})
      assert answers.() == before
      stop_opening!(another)

      # The same file again, now of another schema.
      write_meta(elsewhere.database, "schema_fingerprint", "another")

      assert {:error, {:wrong_schema, _sentence}} =
               Arca.Instance.start_link({next(another), elsewhere})

      assert answers.() == before
    end
  end

  # The take, once the row it waits behind has run out on the database's
  # clock.
  defp take_once_free(instance, node, lease_ms, rounds) when rounds > 0 do
    case Arca.ControlPlane.take(instance, node, lease_ms) do
      {:ok, slot} ->
        slot

      {:busy, _row} ->
        # sleep-ok: the predecessor's lease runs out on the database's clock, which no event marks.
        Process.sleep(100)
        take_once_free(instance, node, lease_ms, rounds - 1)
    end
  end

  describe "opening a file" do
    test "a fresh file is built at the baseline and records the CYFR's id", %{dir: dir} do
      {instance, target} = opening(dir)
      refute File.exists?(target.database)

      start_opening!({instance, target})

      assert read_meta(target.database, "instance_id") == instance.id
      assert read_meta(target.database, "schema_fingerprint") == Arca.SchemaFingerprint.current()
    end

    test "it starts the pools, the write order and the writers, in that order, on its file",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_opening!({instance, target})

      started =
        instance
        |> Arca.Instance.whereis(Arca.Instance)
        |> Supervisor.which_children()
        |> Enum.reverse()
        |> Enum.map(fn {id, _pid, _type, _modules} -> id end)

      assert started ==
               [Arca.Repo] ++
                 Enum.map(Arca.ControlPlane.children(instance), & &1.id) ++
                 [Arca.WriteTurn, Arca.DecisionLog, Arca.RecordSink]

      %{rows: files} =
        Arca.Instance.bind(instance, fn -> Arca.Repo.query!("PRAGMA database_list") end)

      assert ["main", target.database] in Enum.map(files, &tl/1)
    end

    test "every later opening of the same CYFR opens it, under its own activation", %{dir: dir} do
      {instance, target} = opening(dir)
      start_opening!({instance, target})
      stop_opening!(instance)

      again = next(instance)
      assert {:ok, _pid} = start_supervised({Arca.Instance, {again, target}})
      assert read_meta(target.database, "instance_id") == instance.id
    end

    test "a file under another CYFR's id is refused, unchanged, with nothing started",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_opening!({instance, target})
      stop_opening!(instance)
      before = File.read!(target.database)

      {other, _} = opening(dir)

      assert Arca.Instance.start_link({other, target}) == {:error, :wrong_instance}
      assert read_meta(target.database, "instance_id") == instance.id
      assert File.read!(target.database) == before
      assert Arca.Instance.lookup(other.id) == :none
      assert Arca.ControlPlane.owner(other) == :none
    end

    test "a file of another schema is refused, naming the file, with nothing started",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_opening!({instance, target})
      stop_opening!(instance)
      write_meta(target.database, "schema_fingerprint", "another")

      again = next(instance)
      assert {:error, {:wrong_schema, sentence}} = Arca.Instance.start_link({again, target})

      assert sentence =~ target.database
      assert sentence =~ "different schema"
      assert Arca.Instance.lookup(instance.id) == :none
      assert Arca.ControlPlane.owner(again) == :none
    end

    test "a database named as the old writability probe was survives its reopening",
         %{dir: dir} do
      {instance, target} = opening(dir, ".cyfr_write_test")
      start_opening!({instance, target})
      stop_opening!(instance)
      before = File.read!(target.database)

      # Another CYFR's opening of it is refused, the file left as it was;
      # the CYFR's own next opening opens it.
      {other, _} = opening(dir)
      assert Arca.Instance.start_link({other, target}) == {:error, :wrong_instance}
      assert File.read!(target.database) == before

      assert {:ok, _pid} = start_supervised({Arca.Instance, {next(instance), target}})
      assert read_meta(target.database, "instance_id") == instance.id
    end

    test "a file beside the database, of any name, is left alone by the probe", %{dir: dir} do
      beside = Path.join(dir, ".cyfr_write_test")
      File.write!(beside, "the person's own")
      {instance, target} = opening(dir)

      start_opening!({instance, target})

      assert File.read!(beside) == "the person's own"

      assert dir |> File.ls!() |> Enum.reject(&String.starts_with?(&1, "cyfr.db")) == [
               ".cyfr_write_test"
             ]
    end

    test "an SQLite file of something else is refused as another schema, byte for byte as " <>
           "it was",
         %{dir: dir} do
      {instance, target} = opening(dir, "inventory.db")
      {:ok, conn} = Exqlite.Sqlite3.open(target.database)
      :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE inventory (value TEXT)")
      :ok = Exqlite.Sqlite3.execute(conn, "INSERT INTO inventory VALUES ('kept')")
      :ok = Exqlite.Sqlite3.close(conn)
      before = File.read!(target.database)

      assert {:error, {:wrong_schema, sentence}} = Arca.Instance.start_link({instance, target})
      assert sentence =~ target.database
      assert sentence =~ "not a CYFR's database"
      refute sentence =~ "Delete"
      assert File.read!(target.database) == before
      assert Arca.Instance.lookup(instance.id) == :none
    end

    test "an empty file is built as a fresh one", %{dir: dir} do
      {instance, target} = opening(dir)
      File.write!(target.database, "")

      start_opening!({instance, target})
      assert read_meta(target.database, "instance_id") == instance.id
    end

    test "a file it cannot make is refused, with nothing started", %{dir: dir} do
      blocker = Path.join(dir, "not-a-folder")
      File.write!(blocker, "")
      {instance, _} = opening(dir)
      target = %Target{database: Path.join([blocker, "cyfr.db"]), storage: {:local, dir}}

      assert {:error, {:unopenable, _sentence}} = Arca.Instance.start_link({instance, target})
      assert Arca.Instance.lookup(instance.id) == :none
    end
  end

  describe "a CYFR that is not open here" do
    test "a public Arca function given its actor answers instance_closed, and checks nothing " <>
           "out",
         %{dir: dir} do
      # Its file is open under the next activation, whose pool lends a
      # connection to no process: a checkout there would raise.
      {ended, target} = opening(dir)
      start_opening!({ended, target})
      stop_opening!(ended)
      live = next(ended)
      start_opening!({live, target})
      {:ok, pool} = Arca.Instance.pool(live)
      :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :manual)

      {never, _} = opening(dir)

      for instance <- [ended, never] do
        system = Prima.Actor.system(instance)
        tenant = Prima.Actor.in_athanor(instance, "ath_probe")

        assert Arca.Athanors.get(system, "ath_probe") == {:error, :instance_closed}
        assert Arca.DecisionLog.get(tenant, "call_probe") == {:error, :instance_closed}
        assert Arca.SessionStorage.get_session(instance, "hash") == {:error, :instance_closed}
      end

      assert Arca.Instance.binding() == :none
      assert Ecto.Adapters.SQL.Sandbox.mode(pool, :auto) == :ok
      assert read_rows(target.database, "SELECT id FROM athanors") == []
    end
  end

  describe "the writers of an opening" do
    setup do
      # The sink's own process, not the test build's inline write.
      Prima.Test.Env.put_app_env(:arca, :record_sink_inline, false)
      :ok
    end

    test "a decision writer and a sink batch write the file of the instance they were handed",
         %{dir: dir} do
      a = open_beside!(dir, "a")
      b = open_beside!(dir, "b")
      before_a = file_rows(a)

      decision = admitted("call_#{System.unique_integer([:positive])}")
      assert :ok = Arca.DecisionLog.append(Prima.Actor.in_athanor(b, "ath_probe"), decision)

      :ok = Arca.RecordSink.enqueue(b, {:policy_log, policy_log("pl_probe")})
      :ok = Arca.RecordSink.flush(b)

      assert rows(b, "SELECT call_id FROM decision_logs") == [[decision.call_id]]
      assert rows(b, "SELECT id FROM policy_logs") == [["pl_probe"]]
      assert file_rows(a) == before_a
    end

    test "a flush of an opening whose stop has returned answers closed", %{dir: dir} do
      a = open_beside!(dir, "a")
      stop_opening!(a)

      assert Arca.RecordSink.flush(a) == {:error, :instance_closed}
    end

    # The caller of a flush outlives the CYFR (the host's retention): the
    # stop of the opening it waits on is an answer, never an exit of it.
    test "a flush waiting on the sink when its opening stops answers closed", %{dir: dir} do
      a = open_beside!(dir, "a")
      sink = Arca.Instance.whereis(a, Arca.RecordSink)
      :ok = :sys.suspend(sink)

      flush = Task.async(fn -> Arca.RecordSink.flush(a) end)

      Prima.Test.Wait.wait_until(fn ->
        match?({:messages, [{:"$gen_call", _from, :flush} | _]}, Process.info(sink, :messages))
      end)

      stop_opening!(a)

      assert Task.await(flush) == {:error, :instance_closed}
    end

    test "a queued sink item of an ended activation is shed, not written", %{dir: dir} do
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      a = open_beside!(dir, "a")
      {:ok, slot} = Arca.ControlPlane.take(a, Atom.to_string(node()), 60_000)
      :ok = Arca.ControlPlane.declare_open(a)
      dropped = attach_dropped()

      # Queued while the activation holds the file, drained after another
      # took the row over.
      :ok = Arca.RecordSink.enqueue(a, {:policy_log, policy_log("pl_queued")})
      take_over!(a, slot)
      :ok = Arca.RecordSink.flush(a)

      assert_receive {^dropped, :policy_log}
      assert rows(a, "SELECT id FROM policy_logs") == []

      # Queued after the opening stopped: no sink of it runs, and the next
      # opening's file is not the item's.
      {:ok, target} = Arca.Instance.target(a)
      stop_opening!(a)
      again = next(a)
      start_opening!({again, target})

      :ok = Arca.RecordSink.enqueue(a, {:policy_log, policy_log("pl_ended")})
      :ok = Arca.RecordSink.flush(again)

      assert_receive {^dropped, :policy_log}
      assert rows(again, "SELECT id FROM policy_logs") == []
    end

    test "a delayed writer of an ended opening is refused, and its file is unchanged",
         %{dir: dir} do
      {first, target} = opening(dir)
      start_opening!({first, target})
      test = self()

      # A process the first opening spawned under its binding, holding its
      # instance: it writes once the next opening has begun.
      writer =
        spawn(fn ->
          Arca.Instance.bind(first, fn ->
            send(test, :bound)

            receive do
              :write -> send(test, {:in_binding, delayed_writes(first, [:entry, :owned, :query])})
            end
          end)

          send(test, {:after_binding, delayed_writes(first, [:entry, :owned])})
        end)

      assert_receive :bound
      stop_opening!(first)
      second = next(first)
      start_opening!({second, target})
      before = file_rows(second)

      send(writer, :write)
      assert_receive {:in_binding, in_binding}, 5_000
      assert_receive {:after_binding, after_binding}, 5_000

      # Inside the binding it was spawned under, the ended opening's pool is
      # gone: every query raises, and none reaches the next opening's.
      assert in_binding == %{
               entry: {:raised, ArgumentError},
               owned: {:error, :not_owner},
               query: {:raised, ArgumentError}
             }

      # Holding only the instance, it is refused before any checkout.
      assert after_binding == %{entry: {:error, :instance_closed}, owned: {:error, :not_owner}}

      assert file_rows(second) == before
    end
  end

  # The ways a writer of `instance` reaches a file: a public entry with
  # its actor, a holder-only write, and a query on the pool of the binding
  # it runs in. Each answers, or raises (by the exception's module).
  defp delayed_writes(instance, ways) do
    athanor = %{id: "ath_delayed", name: "Delayed", slug: "delayed", created_by: "system"}

    write = %{
      entry: fn -> Arca.Athanors.insert(Prima.Actor.system(instance), athanor) end,
      owned: fn ->
        Arca.Repo.owned(instance, "Arca.InstanceTest", fn ->
          {:ok, Arca.Repo.insert_all("server_meta", [%{key: "delayed", value: "1"}])}
        end)
      end,
      query: fn -> Arca.Repo.insert_all("server_meta", [%{key: "delayed", value: "1"}]) end
    }

    Map.new(ways, fn way ->
      answer =
        try do
          Map.fetch!(write, way).()
        rescue
          raised -> {:raised, raised.__struct__}
        end

      {way, answer}
    end)
  end

  describe "a step of a caller's transaction" do
    test "given one CYFR's actor under another's binding, raises before any query, " <>
           "and neither file changes",
         %{dir: dir} do
      a = open_beside!(dir, "a")
      b = open_beside!(dir, "b")
      before = Enum.map([a, b], &file_rows/1)

      for {step, call} <- steps(a) do
        # Inside B's own transaction, as a caller's step runs, so a step
        # without its line would do its work on B's file.
        in_b = fn -> Arca.Instance.bind(b, fn -> Arca.Repo.locking_transaction(call) end) end
        assert raised(in_b) =~ "another", step
        assert raised(call) =~ "outside", step
        assert Arca.Instance.binding() == :none, step
      end

      # A step that names no CYFR asserts only that it runs bound.
      assert_raise ArgumentError, ~r/outside any binding/, fn ->
        Arca.SessionStorage.delete_bound!(["usr_probe"], :all)
      end

      assert Enum.map([a, b], &file_rows/1) == before
    end
  end

  # Every step of a caller's transaction that names its CYFR, an actor's
  # or its own, called with `a`'s: each asserts its binding before its
  # first query (`Arca.Repo.Errors.bound!/1`).
  defp steps(a) do
    actor = Prima.Actor.in_athanor(a, "ath_probe")
    platform = Prima.Actor.system(a)
    {:ok, grant} = Prima.ExecutionGrant.new("ath_probe", 1)
    [closed | _] = Prima.ExecutionState.terminal_attempt_states() -- ["lapsed"]
    [outcome | _] = Prima.ExecutionState.outcomes()

    mark = %Arca.ObjectRevisions.Mark{
      segments: ["data", "probe"],
      key: "data/probe",
      generation: 1,
      op: :delete
    }

    receipt = %{
      consumer: hd(Arca.Outbox.all_consumers()),
      source_kind: "probe",
      source_id: "probe",
      source_revision: "1",
      outcome: "applied"
    }

    [
      {"ConsumerReceipts.put!", fn -> Arca.ConsumerReceipts.put!(actor, receipt) end},
      # Without its own line this step still raises under B: it is
      # `end_descendants!/2` and then `BudgetReservations.settle!/3`, which
      # asserts its binding too, so no input reaches B past both. Its
      # unbound half is the one that fails without it.
      {"Execution.settle_descendants!",
       fn -> Arca.Execution.settle_descendants!(actor, "exec_probe") end},
      {"Execution.end_descendants!",
       fn -> Arca.Execution.end_descendants!(actor, "exec_probe") end},
      {"ExecutionAttempts.pause!", fn -> Arca.ExecutionAttempts.pause!(actor, "att_probe") end},
      {"ExecutionAttempts.close!",
       fn -> Arca.ExecutionAttempts.close!(actor, "att_probe", closed, outcome, grant) end},
      {"ObjectRevisions.mark! :delete",
       fn -> Arca.ObjectRevisions.mark!(actor, ["data", "probe"], :delete, nil) end},
      {"ObjectRevisions.settle!", fn -> Arca.ObjectRevisions.settle!(actor, mark, []) end},
      {"Questions.close_run!", fn -> Arca.Questions.close_run!(actor, "exec_probe") end},
      {"ThreadStorage.insert_thread!", fn -> Arca.ThreadStorage.insert_thread!(actor, %{}) end},
      {"ThreadStorage.lock_athanor!", fn -> Arca.ThreadStorage.lock_athanor!(actor) end},
      {"ThreadStorage.owe_forgets!",
       fn ->
         Arca.ThreadStorage.owe_forgets!(actor, [
           %Arca.Schemas.Thread{
             id: "thr_probe",
             athanor_id: "ath_probe",
             brain_session: "ses_probe"
           }
         ])
       end},
      {"TurnStorage.work_remains?",
       fn ->
         Arca.TurnStorage.work_remains?(actor, %Arca.Schemas.Thread{
           id: "thr_probe",
           kind: "daily"
         })
       end},
      {"Athanors.within_caps", fn -> Arca.Athanors.within_caps(platform, []) end},
      {"ConsentStorage.block_dependents",
       fn -> Arca.ConsentStorage.block_dependents(actor, nil, ["shr_probe"], "blocked") end},
      {"Issuance.locked",
       fn -> Arca.SecurityTransitions.Issuance.locked(a, %{user_id: "usr_probe"}) end},
      {"ControlPlane.claimant!", fn -> Arca.ControlPlane.claimant!(a, nil) end},
      {"ControlPlane.verify_member!", fn -> Arca.ControlPlane.verify_member!(a) end},
      {"CronSchedule.slot_fence", fn -> Arca.CronSchedule.slot_fence(a) end}
    ]
  end

  # The message of the ArgumentError `call` raises, or "" when it raises none.
  defp raised(call) do
    _ = call.()
    ""
  rescue
    e in ArgumentError -> Exception.message(e)
  end

  defp admitted(call_id) do
    Prima.Decision.new(
      call_id: call_id,
      plane: :external,
      admission: :admitted,
      tool: "t",
      action: "a",
      inserted_at: DateTime.utc_now()
    )
  end

  defp policy_log(id) do
    %{
      id: id,
      user_id: "usr_probe",
      athanor_id: "ath_probe",
      timestamp: DateTime.utc_now(),
      event_type: "policy_consultation",
      entry_ref: "r:local.math:1.0.0",
      decision: "allowed",
      decision_reason: "default policy"
    }
  end

  # Each shed item, sent to the test as `{ref, kind}`.
  defp attach_dropped do
    test = self()
    ref = make_ref()
    id = {__MODULE__, ref}

    :telemetry.attach(
      id,
      [:cyfr, :record_sink, :dropped],
      fn _event, _measure, %{kind: kind}, _config -> send(test, {ref, kind}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    ref
  end

  # Another activation takes `instance`'s row over in its file; the
  # opening's cached standing is left as it was.
  defp take_over!(instance, %{node: node, generation: generation}) do
    import Ecto.Query, only: [from: 2]

    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^node),
          set: [owner: Prima.Instance.new_activation(), generation: generation + 1]
        )
      end)

    :ok
  end

  defp rows(instance, sql),
    do: Arca.Instance.bind(instance, fn -> Arca.Repo.query!(sql).rows end)

  # What a writer could have written: the file's meta, its athanors, its
  # receipts, decisions and policy rows.
  defp file_rows(instance) do
    for table <- [
          "server_meta",
          "athanors",
          "consumer_receipts",
          "decision_logs",
          "policy_logs"
        ],
        do: rows(instance, "SELECT * FROM #{table} ORDER BY 1")
  end
end
