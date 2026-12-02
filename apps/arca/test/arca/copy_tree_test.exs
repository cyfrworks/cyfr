# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CopyTreeTest.RecordingAdapter do
  @moduledoc false
  # Delegates to the Local adapter but records every put — stands in for an
  # object store so the bundle→storage seeding seam is exercised with a
  # non-default adapter configured.
  use Arca.Storage.TestDouble

  def put(actor, path, content) do
    if pid = Process.whereis(:copy_tree_recorder), do: send(pid, {:adapter_put, path})
    Arca.Adapters.Local.put(actor, path, content)
  end
end

defmodule Arca.CopyTreeTest.VanishingAdapter do
  @moduledoc false
  # Lists one leaf more than exists, so the copy meets a file that vanished
  # between the walk and its read.
  use Arca.Storage.TestDouble

  def list_recursive(actor, path) do
    with {:ok, leaves} <- Arca.Adapters.Local.list_recursive(actor, path) do
      {:ok, leaves ++ [path ++ ["ghost.txt"]]}
    end
  end

  # The ghost is in every listing, so no listing is empty and the double's
  # prefix listing has no empty prefix to probe: it is that listing.
  def list_prefix(actor, path), do: list_recursive(actor, path)
end

defmodule Arca.CopyTreeTest do
  @moduledoc """
  `Arca.copy_tree/3` is the tree-copy primitive under overlay
  materialization and fork: the source is read per-path (the seed bundle
  stays pinned to local disk), the destination is written per-path through
  the configured adapter.
  """

  use ExUnit.Case, async: false

  setup tags do
    # A copy into a unit is a plain write inside it, and stamps the unit's
    # pending generation for the root's projection first.
    Arca.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "copy_tree_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")
    bundle = Path.join(seed, "entries")
    File.mkdir_p!(bundle)

    on_exit(fn -> File.rm_rf!(base) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)

    {:ok, bundle: bundle}
  end

  test "copies a subtree preserving relative layout, source untouched" do
    actor = Arca.Test.Actor.local()
    :ok = Arca.put(actor, ["data", "src", "a.txt"], "A")
    :ok = Arca.put(actor, ["data", "src", "sub", "b.txt"], "B")

    assert {:ok, _} =
             Arca.copy_tree(actor, ["data", "src"], ["data", "dest"])

    assert {:ok, "A"} = Arca.get(actor, ["data", "dest", "a.txt"])
    assert {:ok, "B"} = Arca.get(actor, ["data", "dest", "sub", "b.txt"])
    assert {:ok, "A"} = Arca.get(actor, ["data", "src", "a.txt"])
  end

  test "exclude: skips matching files before their content is read" do
    actor = Arca.Test.Actor.local()
    :ok = Arca.put(actor, ["data", "src", "a.txt"], "A")

    :ok =
      Arca.put(actor, ["data", "src", "target", "debug", "junk.o"], "JUNK")

    exclude = fn relative -> "target" in relative end

    assert {:ok, _} =
             Arca.copy_tree(actor, ["data", "src"], ["data", "dest"], exclude: exclude)

    assert {:ok, "A"} = Arca.get(actor, ["data", "dest", "a.txt"])

    assert {:error, :not_found} =
             Arca.get(actor, ["data", "dest", "target", "debug", "junk.o"])
  end

  test "a file that vanishes between the walk and its read is skipped, not fatal" do
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Arca.CopyTreeTest.VanishingAdapter)

    actor = Arca.Test.Actor.local()
    :ok = Arca.put(actor, ["data", "src", "a.txt"], "A")

    assert {:ok, _} =
             Arca.copy_tree(actor, ["data", "src"], ["data", "dest"])

    assert {:ok, "A"} = Arca.get(actor, ["data", "dest", "a.txt"])

    assert {:error, :not_found} =
             Arca.get(actor, ["data", "dest", "ghost.txt"])
  end

  test "materializes bundle bytes through the configured adapter, reading seed in place", %{
    bundle: bundle
  } do
    # The overlay-materialization contract on an object-store deployment:
    # the bundle is read from local disk and only the copies reach the
    # adapter — staged under the unit's revision prefix by the pull's
    # commit, and read at the unit's own paths through the row.
    version_dir = Path.join([bundle, "local", "r", "x", "1.0.0"])
    File.mkdir_p!(version_dir)
    File.write!(Path.join(version_dir, "cyfr-manifest.json"), "{}")

    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Arca.CopyTreeTest.RecordingAdapter)

    Process.register(self(), :copy_tree_recorder)

    internal = %{
      Arca.Test.Actor.platform()
      | user_id: "_overlay",
        athanor_id: "ath_seeded",
        scope: :athanor
    }

    unit = ["entries", "local", "r", "x", "1.0.0"]
    assert :ok = Arca.Overlay.pull_shipped(internal, unit)

    dest_leaf = unit ++ ["cyfr-manifest.json"]
    staging = Arca.Storage.UnitLocator.staging_prefix(unit)
    puts = recorded_puts()

    assert Enum.any?(puts, fn key ->
             List.starts_with?(key, staging) and List.last(key) == "cyfr-manifest.json"
           end)

    refute dest_leaf in puts
    assert {:ok, "{}"} = Arca.get(internal, dest_leaf)
  end

  defp recorded_puts(acc \\ []) do
    receive do
      {:adapter_put, key} -> recorded_puts([key | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
