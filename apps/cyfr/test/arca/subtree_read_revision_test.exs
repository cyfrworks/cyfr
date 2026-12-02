# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SubtreeReadRevisionTest.ParkRead do
  use Arca.Storage.TestDouble
  @gate {__MODULE__, :gate}
  def arm(parent, path), do: :persistent_term.put(@gate, {parent, path})
  def disarm, do: :persistent_term.erase(@gate)

  def get(actor, path) do
    answer = Arca.Adapters.Local.get(actor, path)

    case :persistent_term.get(@gate, nil) do
      {parent, leaf} ->
        if path == leaf do
          disarm()
          send(parent, {:read_first, self(), path, answer})

          receive do
            :continue -> :ok
          after
            20_000 -> exit(:park_timeout)
          end
        end

      nil ->
        :ok
    end

    answer
  end
end

defmodule Arca.SubtreeReadRevisionTest do
  use ExUnit.Case, async: false
  alias Arca.SubtreeReadRevisionTest.ParkRead
  alias Arca.Storage.UnitLocator

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base =
      Path.join(System.tmp_dir!(), "subtree_read_revision_#{System.unique_integer([:positive])}")

    actor = Sanctum.Context.actor(Sanctum.TestContext.local())

    previous =
      for key <- [:test_storage, :seed_path, :test_storage_adapter, :read_subtree_concurrency],
          do: {key, Application.fetch_env(:arca, key)}

    on_exit(fn ->
      ParkRead.disarm()

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:arca, key, value)
          :error -> Application.delete_env(:arca, key)
        end
      end

      Arca.Usage.invalidate(actor)
      File.rm_rf!(base)
    end)

    Application.put_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Application.put_env(:arca, :seed_path, Path.join(base, "seed"))
    Application.put_env(:arca, :test_storage_adapter, ParkRead)
    Application.put_env(:arca, :read_subtree_concurrency, 1)
    File.mkdir_p!(Path.join(base, "seed"))
    {:ok, actor: actor}
  end

  test "a subtree read keeps the revision it resolved across a whole-unit commit", %{actor: actor} do
    unit = ["entries", "local", "r", "astra-read-revision", "1.0.0"]

    files = fn version ->
      for name <- ["a.txt", "b.txt", "cyfr-manifest.json"], do: {[name], version}
    end

    assert {:ok, _} = Arca.Overlay.commit_unit(actor, unit, {:files, files.("V1")}, cap: :exempt)
    {root, key} = UnitLocator.unit_key(unit)
    assert {:ok, %{current_revision: one}} = Arca.StorageUnits.current(actor, root, key)
    ParkRead.arm(self(), UnitLocator.revision_prefix(unit, one) ++ ["a.txt"])
    reader = Task.async(fn -> Arca.read_subtree(actor, unit) end)
    on_exit(fn -> if Process.alive?(reader.pid), do: Process.exit(reader.pid, :kill) end)
    assert_receive {:read_first, leaf, _path, {:ok, "V1"}}, 5_000
    assert {:ok, _} = Arca.Overlay.commit_unit(actor, unit, {:files, files.("V2")}, cap: :exempt)
    send(leaf, :continue)
    assert {:ok, pairs} = Task.await(reader, 5_000)
    assert Map.new(pairs) == Map.new(files.("V1"))
  end
end
