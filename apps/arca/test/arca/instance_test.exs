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
    on_exit(SuiteBoot.own_opening!())
  end

  setup %{tmp_dir: dir} do
    {:ok, suite, suite_target} = Arca.Instance.current()
    :ok = SuiteBoot.stop_opening!()

    on_exit(fn ->
      if Process.whereis(Arca.Instance), do: Supervisor.stop(Arca.Instance)
      SuiteBoot.start_opening!({suite, suite_target})
    end)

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
      assert Arca.ControlPlane.owner!() == instance.activation

      :ok = stop_supervised!(Arca.Instance)
      refute Process.alive?(pid)

      assert Arca.Instance.current() == :none
      assert Arca.ControlPlane.owner() == :none
      assert_raise ArgumentError, ~r/no opening/, fn -> Arca.ControlPlane.owner!() end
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

    test "a file it cannot make is refused, with nothing started", %{dir: dir} do
      blocker = Path.join(dir, "not-a-folder")
      File.write!(blocker, "")
      {instance, _} = opening(dir)
      target = %Target{database: Path.join([blocker, "cyfr.db"]), storage: {:local, dir}}

      assert {:error, {:unopenable, _sentence}} = Arca.Instance.start_link({instance, target})
      refute Process.whereis(Arca.Instance)
    end
  end
end
