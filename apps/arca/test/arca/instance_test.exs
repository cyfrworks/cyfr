# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.InstanceTest do
  @moduledoc """
  One opening's file: what `Arca.Instance` checks before anything starts,
  what it starts, and the open instance `Arca.ControlPlane.owner/0` reads.

  One `Arca.Instance` runs in a BEAM, registered under its module's name,
  and the suite runs its own (`Arca.Test.SuiteBoot`). Each case stops the
  suite's, opens files of its own in a folder of its own, and puts the
  suite's back as it was, under the same activation. In an umbrella's VM
  the running opening is the host's, set aside for the module
  (`Arca.Test.SuiteBoot.own_opening!/0`).
  """

  # Stops the suite's opening, which every other case's pool is: alone.
  use ExUnit.Case, async: false

  alias Arca.Instance.Target
  alias Arca.Test.SuiteBoot

  @moduletag :tmp_dir

  setup_all do
    SuiteBoot.own_opening!()
  end

  setup %{tmp_dir: dir} do
    {:ok, suite, suite_target} = Arca.Instance.current()

    # Registered before the suite's opening stops, so it is put back
    # however the stop or the case ends.
    on_exit(fn ->
      :ok = SuiteBoot.stop_opening!()
      if Process.whereis(Arca.Instance), do: Supervisor.stop(Arca.Instance)
      SuiteBoot.start_opening!({suite, suite_target})
    end)

    :ok = SuiteBoot.stop_opening!()
    {:ok, dir: dir}
  end

  defp opening(dir, name \\ "cyfr.db") do
    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    {instance, %Target{database: Path.join(dir, name), storage: {:local, dir}}}
  end

  # The file read on a connection of its own, as an operator reads it.
  defp read_meta(database, key) do
    {:ok, conn} = Exqlite.Sqlite3.open(database)

    try do
      {:ok, statement} =
        Exqlite.Sqlite3.prepare(conn, "SELECT value FROM server_meta WHERE key = ?1")

      :ok = Exqlite.Sqlite3.bind(statement, [key])

      case Exqlite.Sqlite3.step(conn, statement) do
        {:row, [value]} -> value
        :done -> nil
      end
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
    test "owner/0 answers none before any opening", %{dir: _dir} do
      assert Arca.Instance.current() == :none
      assert Arca.ControlPlane.owner() == :none
    end

    test "owner/0 answers the activation of the open instance, and none once it has stopped",
         %{dir: dir} do
      {instance, target} = opening(dir)
      pid = start_supervised!({Arca.Instance, {instance, target}})

      assert Arca.Instance.current() == {:ok, instance, target}
      assert Arca.ControlPlane.owner() == {:ok, instance.activation}

      :ok = stop_supervised!(Arca.Instance)
      refute Process.alive?(pid)

      assert Arca.Instance.current() == :none
      assert Arca.ControlPlane.owner() == :none
    end

    test "where no claimant runs, a standing lost or run out leaves no owner", %{dir: dir} do
      {instance, target} = opening(dir)
      start_supervised!({Arca.Instance, {instance, target}})
      assert Arca.ControlPlane.owner() == {:ok, instance.activation}

      :ok = Arca.ControlPlane.record(:lost)
      assert Arca.ControlPlane.owner() == :none
      refute Arca.ControlPlane.owner?(instance.activation)

      :ok = Arca.ControlPlane.record({:held, 0})
      assert Arca.ControlPlane.owner() == :none

      :ok = Arca.ControlPlane.record({:held, 60_000})
      assert Arca.ControlPlane.owner?(instance.activation)
    end

    test "a supervisor killed outright leaves no owner behind", %{dir: dir} do
      {:ok, pid} = Arca.Instance.start_link(opening(dir))
      Process.unlink(pid)

      # Its children go on their own once it is gone: each is awaited, so
      # the suite's opening starts again on free names.
      children =
        for {_id, child, _type, _modules} <- Supervisor.which_children(pid),
            is_pid(child),
            do: {child, Process.monitor(child)}

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert Arca.ControlPlane.owner() == :none

      for {child, ref} <- children, do: assert_receive({:DOWN, ^ref, :process, ^child, _}, 5_000)
    end

    test "the next opening's activation is the owner, never the last one's", %{dir: dir} do
      {first, target} = opening(dir)
      start_supervised!({Arca.Instance, {first, target}})
      :ok = stop_supervised!(Arca.Instance)

      second = %Prima.Instance{first | activation: Prima.Instance.new_activation()}
      start_supervised!({Arca.Instance, {second, target}})

      assert Arca.ControlPlane.owner() == {:ok, second.activation}
      refute second.activation == first.activation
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
      start_supervised!({Arca.Instance, {first, target}})

      # The first opening's lease process: it takes the row, renews it, and
      # is killed outright, so nothing of it runs a cleanup.
      test = self()

      lease =
        spawn(fn ->
          {:ok, _slot} = Arca.ControlPlane.take(node, first.activation, lease_ms)
          {:ok, renewed} = Arca.ControlPlane.renew(lease_ms)
          send(test, {:renewed, renewed})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:renewed, renewed}, 5_000
      :ok = Arca.ControlPlane.declare_open(first.activation)
      assert Arca.ControlPlane.owner() == {:ok, first.activation}

      ref = Process.monitor(lease)
      Process.exit(lease, :kill)
      assert_receive {:DOWN, ^ref, :process, ^lease, :killed}
      :ok = stop_supervised!(Arca.Instance)

      second = %Prima.Instance{first | activation: Prima.Instance.new_activation()}
      start_supervised!({Arca.Instance, {second, target}})

      # Nothing the killed process cached is the second opening's.
      assert Arca.ControlPlane.held() == :none
      refute Arca.ControlPlane.held?()

      # The first opening's row still stands: the second waits for it, and
      # meanwhile nothing names an owner or a slot.
      assert {:busy, %{owner: owner}} = Arca.ControlPlane.take(node, second.activation, lease_ms)
      assert owner == first.activation
      assert Arca.ControlPlane.owner() == :none
      assert Arca.ControlPlane.member_slot() == {:error, :not_owner}
      refute Arca.ControlPlane.owner?(first.activation)
      assert Arca.ControlPlane.declare_open(second.activation) == :lost

      # A write of the first opening's lease process that landed after the
      # clearing leaves its slot cached: still not the second opening's.
      :ok = Arca.ControlPlane.record_slot(renewed)
      :ok = Arca.ControlPlane.record({:held, lease_ms})
      assert Arca.ControlPlane.owner() == :none
      assert Arca.ControlPlane.member_slot() == {:error, :not_owner}
      assert Arca.ControlPlane.declare_open(second.activation) == :lost

      slot = take_once_free(node, second.activation, lease_ms, 100)
      assert slot.owner == second.activation

      # Won, and not yet declared open: the slot is the opening's own, and
      # no claimant has an owner to claim for.
      assert Arca.ControlPlane.member_slot() == {:ok, slot}
      assert Arca.ControlPlane.owner() == :none

      assert Arca.ControlPlane.declare_open(first.activation) == :lost
      assert Arca.ControlPlane.declare_open(second.activation) == :ok
      assert Arca.ControlPlane.owner() == {:ok, second.activation}
      assert Arca.ControlPlane.owner?(second.activation)
      refute Arca.ControlPlane.owner?(first.activation)
    end
  end

  describe "a refused second opening" do
    setup do
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      :ok
    end

    test "leaves the live opening's owner, standing and slot as they were", %{dir: dir} do
      {live, target} = opening(dir)
      start_supervised!({Arca.Instance, {live, target}})
      {:ok, slot} = Arca.ControlPlane.take(Atom.to_string(node()), live.activation, 60_000)
      :ok = Arca.ControlPlane.declare_open(live.activation)

      answers = fn ->
        {Arca.ControlPlane.owner(), Arca.ControlPlane.held?(), Arca.ControlPlane.member_slot()}
      end

      before = answers.()
      assert before == {{:ok, live.activation}, true, {:ok, slot}}

      # Another CYFR's opening of the live file.
      {other, _} = opening(dir)
      assert Arca.Instance.start_link({other, target}) == {:error, :wrong_instance}
      assert answers.() == before

      # A file of its own, which passes every check, while one opening runs.
      {another, elsewhere} = opening(dir, "elsewhere.db")
      assert {:error, {:already_started, _pid}} = Arca.Instance.start_link({another, elsewhere})
      assert answers.() == before

      # The same file again, now of another schema.
      write_meta(elsewhere.database, "schema_fingerprint", "another")

      assert {:error, {:wrong_schema, _sentence}} =
               Arca.Instance.start_link({another, elsewhere})

      assert answers.() == before
    end
  end

  # The take, once the row it waits behind has run out on the database's
  # clock.
  defp take_once_free(node, activation, lease_ms, rounds) when rounds > 0 do
    case Arca.ControlPlane.take(node, activation, lease_ms) do
      {:ok, slot} ->
        slot

      {:busy, _row} ->
        # sleep-ok: the predecessor's lease runs out on the database's clock, which no event marks.
        Process.sleep(100)
        take_once_free(node, activation, lease_ms, rounds - 1)
    end
  end

  describe "opening a file" do
    test "a fresh file is built at the baseline and records the CYFR's id", %{dir: dir} do
      {instance, target} = opening(dir)
      refute File.exists?(target.database)

      start_supervised!({Arca.Instance, {instance, target}})

      assert read_meta(target.database, "instance_id") == instance.id
      assert read_meta(target.database, "schema_fingerprint") == Arca.SchemaFingerprint.current()
    end

    test "it starts the pools, the write order and the writers, in that order, on its file",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_supervised!({Arca.Instance, {instance, target}})

      started =
        Arca.Instance
        |> Supervisor.which_children()
        |> Enum.reverse()
        |> Enum.map(fn {id, _pid, _type, _modules} -> id end)

      assert started ==
               [Arca.Repo] ++
                 Enum.map(Arca.ControlPlane.children(), & &1.id) ++
                 [Arca.WriteTurn, Arca.DecisionLog.Writers, Arca.RecordSink]

      %{rows: files} = Arca.Repo.query!("PRAGMA database_list")
      assert ["main", target.database] in Enum.map(files, &tl/1)
    end

    test "every later opening of the same CYFR opens it, under its own activation", %{dir: dir} do
      {instance, target} = opening(dir)
      start_supervised!({Arca.Instance, {instance, target}})
      :ok = stop_supervised!(Arca.Instance)

      again = %Prima.Instance{instance | activation: Prima.Instance.new_activation()}
      assert {:ok, _pid} = start_supervised({Arca.Instance, {again, target}})
      assert read_meta(target.database, "instance_id") == instance.id
    end

    test "a file under another CYFR's id is refused, unchanged, with nothing started",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_supervised!({Arca.Instance, {instance, target}})
      :ok = stop_supervised!(Arca.Instance)
      before = File.read!(target.database)

      {other, _} = opening(dir)

      assert Arca.Instance.start_link({other, target}) == {:error, :wrong_instance}
      assert read_meta(target.database, "instance_id") == instance.id
      assert File.read!(target.database) == before
      refute Process.whereis(Arca.Instance)
      assert Arca.ControlPlane.owner() == :none
    end

    test "a file of another schema is refused, naming the file, with nothing started",
         %{dir: dir} do
      {instance, target} = opening(dir)
      start_supervised!({Arca.Instance, {instance, target}})
      :ok = stop_supervised!(Arca.Instance)
      write_meta(target.database, "schema_fingerprint", "another")

      assert {:error, {:wrong_schema, sentence}} =
               Arca.Instance.start_link({instance, target})

      assert sentence =~ target.database
      assert sentence =~ "different schema"
      refute Process.whereis(Arca.Instance)
      assert Arca.ControlPlane.owner() == :none
    end

    test "a database named as the old writability probe was survives its reopening",
         %{dir: dir} do
      {instance, target} = opening(dir, ".cyfr_write_test")
      start_supervised!({Arca.Instance, {instance, target}})
      :ok = stop_supervised!(Arca.Instance)
      before = File.read!(target.database)

      # Another CYFR's opening of it is refused, the file left as it was;
      # the CYFR's own next opening opens it.
      {other, _} = opening(dir)
      assert Arca.Instance.start_link({other, target}) == {:error, :wrong_instance}
      assert File.read!(target.database) == before

      again = %Prima.Instance{instance | activation: Prima.Instance.new_activation()}
      assert {:ok, _pid} = start_supervised({Arca.Instance, {again, target}})
      assert read_meta(target.database, "instance_id") == instance.id
    end

    test "a file beside the database, of any name, is left alone by the probe", %{dir: dir} do
      beside = Path.join(dir, ".cyfr_write_test")
      File.write!(beside, "the person's own")
      {instance, target} = opening(dir)

      start_supervised!({Arca.Instance, {instance, target}})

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
      refute Process.whereis(Arca.Instance)
    end

    test "an empty file is built as a fresh one", %{dir: dir} do
      {instance, target} = opening(dir)
      File.write!(target.database, "")

      start_supervised!({Arca.Instance, {instance, target}})
      assert read_meta(target.database, "instance_id") == instance.id
    end

    test "a file it cannot make is refused, with nothing started", %{dir: dir} do
      blocker = Path.join(dir, "not-a-folder")
      File.write!(blocker, "")
      {instance, _} = opening(dir)
      target = %Target{database: Path.join([blocker, "cyfr.db"]), storage: {:local, dir}}

      assert {:error, {:unopenable, _sentence}} = Arca.Instance.start_link({instance, target})
      refute Process.whereis(Arca.Instance)
    end
  end

  describe "a step of a caller's transaction" do
    test "given one CYFR's actor under another's binding, raises before any query, " <>
           "and neither file changes",
         %{dir: dir} do
      a = open_beside!(dir, "a")
      b = open_beside!(dir, "b")
      before = Enum.map([a, b], &file_rows/1)

      receipt = %{
        consumer: hd(Arca.Outbox.all_consumers()),
        source_kind: "probe",
        source_id: "probe",
        source_revision: "1",
        outcome: "applied"
      }

      a_actor = Prima.Actor.in_athanor(a, "ath_probe")

      assert_raise ArgumentError, ~r/another/, fn ->
        Arca.Instance.bind(b, fn -> Arca.ConsumerReceipts.put!(a_actor, receipt) end)
      end

      assert_raise ArgumentError, ~r/outside/, fn ->
        Arca.ConsumerReceipts.put!(a_actor, receipt)
      end

      assert Arca.Instance.binding() == :none
      assert Enum.map([a, b], &file_rows/1) == before
    end
  end

  # An opening of its own beside the suite's, on a file under `dir`.
  defp open_beside!(dir, name) do
    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    target = %Target{
      database: Path.join([dir, name, "cyfr.db"]),
      storage: {:local, Path.join([dir, name, "data"])}
    }

    start_supervised!(
      Supervisor.child_spec({Arca.Instance, {instance, target}},
        id: {Arca.Instance, instance.activation}
      )
    )

    instance
  end

  # What a step could have written: the file's meta and its receipts.
  defp file_rows(instance) do
    Arca.Instance.bind(instance, fn ->
      for table <- ["server_meta", "consumer_receipts"],
          do: Arca.Repo.query!("SELECT * FROM #{table} ORDER BY 1, 2").rows
    end)
  end
end
