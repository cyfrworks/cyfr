# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.InstanceBindingTest do
  @moduledoc """
  Two CYFRs open in one BEAM, each reached only through its own opening
  (`Arca.Instance`): a repo call bound to no CYFR raises before any
  checkout, a binding names its opening by its activation, one CYFR's
  binding never reaches another's file from inside its own, and the
  lease's cached standing is each opening's own and goes with it.

  Each test opens CYFRs of its own on files of its own, beside any the
  suite runs, and reads each file's record of its CYFR (`server_meta`'s
  `"instance_id"`), which no other test writes. It runs alone: the
  openings register in the BEAM's registry.
  """

  use ExUnit.Case, async: false

  alias Arca.{ControlPlane, Instance}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "arca-binding-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    on_exit(fn -> Arca.Test.StoppedOpening.remove_folder!(root) end)
    %{root: root}
  end

  test "a repo call bound to no CYFR raises before any checkout, and neither open file changes",
       %{root: root} do
    a = open!(root, "a")
    b = open!(root, "b")
    before = Enum.map([a, b], &meta/1)

    assert Instance.binding() == :none

    assert_raise RuntimeError, ~r/:arca_unbound/, fn ->
      Arca.Repo.query!(
        "INSERT INTO server_meta (key, value, updated_at) VALUES ('probe', 'x', '2026-01-01')"
      )
    end

    assert Enum.map([a, b], &meta/1) == before
  end

  test "each binding reaches its own CYFR's file, in either role", %{root: root} do
    a = open!(root, "a")
    b = open!(root, "b")

    assert recorded_id(a) == a.id
    assert recorded_id(b) == b.id
    assert Instance.bind(a, :control_plane, &read_recorded_id/0) == a.id

    assert Instance.bind(b, fn -> Instance.bind(b, :control_plane, &read_recorded_id/0) end) ==
             b.id

    assert Instance.binding() == :none
  end

  test "an activation that is not open here is closed, and nothing runs for it", %{root: root} do
    a = open!(root, "a")
    ended = %{a | activation: Prima.Instance.new_activation()}
    never = %Prima.Instance{id: Prima.Instance.new_id(), activation: a.activation}

    for closed <- [ended, never] do
      refute Instance.open?(closed)
      assert Instance.pool(closed) == {:error, :instance_closed}
      assert Instance.target(closed) == {:error, :instance_closed}

      assert Instance.bind(closed, fn -> flunk("ran for a closed opening") end) ==
               {:error, :instance_closed}

      assert ControlPlane.slot(closed) == {:error, :instance_closed}
    end

    assert Instance.binding() == :none
  end

  test "a binding of one CYFR inside a binding of another raises, and the first is put back",
       %{root: root} do
    a = open!(root, "a")
    b = open!(root, "b")

    assert_raise ArgumentError, ~r/never reaches another's file/, fn ->
      Instance.bind(b, fn -> Instance.bind(a, fn -> flunk("reached A from inside B") end) end)
    end

    assert Instance.binding() == :none

    assert Instance.bind(b, fn ->
             try do
               Instance.bind(a, fn -> :crossed end)
             rescue
               ArgumentError -> read_recorded_id()
             end
           end) == b.id
  end

  test "a second opening of a CYFR whose first still runs is refused, and the first's activation ends with it",
       %{root: root} do
    a = open!(root, "a")
    target = target(root, "a")
    first = Instance.whereis(a, Instance)
    again = %{a | activation: Prima.Instance.new_activation()}

    Process.flag(:trap_exit, true)
    assert Instance.start_link({again, target}) == {:error, {:already_open, first}}
    assert recorded_id(a) == a.id

    :ok = stop_supervised({Instance, a.activation})
    refute Instance.open?(a)

    start_supervised!(Supervisor.child_spec({Instance, {again, target}}, id: :again))

    assert Instance.bind(a, fn -> flunk("ran for the ended activation") end) ==
             {:error, :instance_closed}

    assert recorded_id(again) == a.id
  end

  test "each opening's lease standing is its own, saved and put back whole, and goes with it",
       %{root: root} do
    a = open!(root, "a")
    b = open!(root, "b")

    :ok = ControlPlane.record(a, {:held, 60_000})
    :ok = ControlPlane.record(b, :lost)
    assert ControlPlane.held?(a)
    refute ControlPlane.held?(b)

    saved = ControlPlane.cached_state(a)
    :ok = ControlPlane.record(a, :lost)
    refute ControlPlane.held?(a)
    :ok = ControlPlane.restore_cached_state(a, saved)
    assert ControlPlane.held?(a)

    # A's state is not B's to take.
    :ok = ControlPlane.restore_cached_state(b, saved)
    refute ControlPlane.held?(b)

    :ok = stop_supervised({Instance, a.activation})
    refute ControlPlane.held?(a)
    assert ControlPlane.held(a) == :none

    again = open!(root, "a", a.id)
    fresh = ControlPlane.cached_state(again)
    :ok = ControlPlane.record(a, {:held, 60_000})
    :ok = ControlPlane.restore_cached_state(again, saved)
    assert ControlPlane.cached_state(again) == fresh
  end

  test "a test's process entered to one CYFR reaches another only for a call, and a call's binding stays strict",
       %{root: root} do
    a = open!(root, "a")
    b = open!(root, "b")

    task =
      Task.async(fn ->
        :ok = Instance.enter(a)
        own = read_recorded_id()
        other = Instance.bind(b, &read_recorded_id/0)
        back = read_recorded_id()

        nested =
          try do
            Instance.bind(a, fn -> Instance.bind(b, fn -> :crossed end) end)
          rescue
            ArgumentError -> :refused
          end

        reentered =
          try do
            Instance.enter(b)
          rescue
            ArgumentError -> :refused
          end

        {own, other, back, nested, reentered}
      end)

    assert Task.await(task) == {a.id, b.id, a.id, :refused, :refused}
  end

  defp open!(root, name, id \\ Prima.Instance.new_id()) do
    instance = %Prima.Instance{id: id, activation: Prima.Instance.new_activation()}

    start_supervised!(
      Supervisor.child_spec({Instance, {instance, target(root, name)}},
        id: {Instance, instance.activation}
      )
    )

    instance
  end

  defp target(root, name) do
    %Instance.Target{
      database: Path.join([root, name, "cyfr.db"]),
      storage: {:local, Path.join([root, name, "data"])}
    }
  end

  defp recorded_id(instance), do: Instance.bind(instance, &read_recorded_id/0)

  defp read_recorded_id do
    %{rows: [[id]]} =
      Arca.Repo.query!("SELECT value FROM server_meta WHERE key = ?1", [Instance.instance_key()])

    id
  end

  defp meta(instance) do
    Instance.bind(instance, fn ->
      Arca.Repo.query!("SELECT key, value FROM server_meta ORDER BY key").rows
    end)
  end
end
