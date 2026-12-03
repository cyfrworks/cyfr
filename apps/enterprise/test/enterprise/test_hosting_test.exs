# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Test.HostingTest do
  @moduledoc """
  The hosting test support (`Enterprise.Test.Hosting`): what it starts and
  puts back, and how a hosted CYFR opened mid-test meets the SQL sandbox.
  """

  # The tree, the openings and the application environment are the BEAM's.
  use ExUnit.Case, async: false

  alias Enterprise.Hosting.{Index, Layout, Row, Step}
  alias Enterprise.Test.Hosting

  # A hosted CYFR's file and secrets made as the operator makes them, its
  # row closed in the index.
  defp hosted!(label) do
    id = Prima.Instance.new_id()
    places = Layout.places(id)
    manifest = %{"kind" => "create", "places" => %{}, "started_at" => "2026-12-03T00:00:00Z"}
    {:ok, _row} = Index.insert_creating(id, "https://#{label}.hosting.test", manifest)
    :ok = Layout.write_keyring(id, %{primary: "k", keys: %{"k" => :crypto.strong_rand_bytes(32)}})

    :ok =
      Arca.Instance.Offline.create(
        %Arca.Instance.Target{database: places.database, storage: {:local, places.storage}},
        id
      )

    {:ok, row} = Index.transition(id, :closed)
    row
  end

  # The CYFR opened by a process of its own, as the resolver opens one.
  defp open!(%Row{} = row) do
    {:ok, description} = Layout.description(row)
    {:ok, instance} = Task.await(Task.async(fn -> Cyfr.Instances.open(description) end), 60_000)
    instance
  end

  defp count_meta(instance, key) do
    Arca.Instance.bind(instance, fn ->
      %{rows: [[count]]} =
        Arca.Repo.query!("SELECT count(*) FROM server_meta WHERE key = ?1", [key])

      count
    end)
  end

  defp put_meta!(instance, key) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.query!(
        "INSERT INTO server_meta (key, value, updated_at) VALUES (?1, 'v', ?2)",
        [key, DateTime.to_iso8601(DateTime.utc_now())]
      )
    end)
  end

  test "start! answers the test's folders and starts the tree on them" do
    %{data_root: data_root, host_state: host_state} = Hosting.start!()

    assert Layout.data_root() == data_root
    assert Cyfr.HostState.root() == host_state
    assert Index.ready?()
    assert File.regular?(Path.join(host_state, "index.db"))
  end

  test "restart! starts the tree again on the same folder" do
    Hosting.start!()
    row = hosted!("delta")
    index = Process.whereis(Index)

    assert Hosting.restart!() == :ok
    assert Process.whereis(Index) != index
    assert Index.fetch(row.id) == {:ok, row}
  end

  test "step! runs the test's function at that step alone, until the test's exit" do
    test = self()
    :ok = Hosting.step!(:create_file, fn step -> send(test, {:reached, step}) end)

    assert Step.reached(:create_row) == :ok
    refute_received {:reached, _step}
    assert Step.reached(:create_file) == :ok
    assert_received {:reached, :create_file}
    assert_raise ArgumentError, fn -> Hosting.step!(:elsewhere, fn _step -> :ok end) end
  end

  test "a hosted CYFR opened mid-test serves the test with no owner, its writes committed" do
    Hosting.start!()
    instance = open!(hosted!("epsilon"))

    put_meta!(instance, "hosting_probe")
    # Another process reads the committed row on a connection of its own.
    assert Task.await(Task.async(fn -> count_meta(instance, "hosting_probe") end)) == 1
  end

  test "checkout! puts the opening's processes on the test's one connection, rolled back" do
    Hosting.start!()
    row = hosted!("zeta")
    instance = open!(row)

    owner = Hosting.checkout!(row.id)
    assert is_pid(owner)

    put_meta!(instance, "shared_probe")

    # Shared: another process sees the owner's connection.
    assert Task.await(Task.async(fn -> count_meta(instance, "shared_probe") end)) == 1
  end
end
