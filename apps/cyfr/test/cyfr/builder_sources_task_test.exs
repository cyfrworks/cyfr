# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BuilderSourcesTaskTest do
  @moduledoc """
  `mix cyfr.gen.builder_sources` reads `wit/` from disk when it runs: in a
  copy of the tree, a WIT file added, changed or removed makes the
  generated file stale, and once the file is rendered from the moved tree
  the task still fails, saying to recompile, since `Prima.WIT`'s embed is
  then the stale side. An unmoved copy is current.
  """

  use ExUnit.Case, async: true

  alias Mix.Tasks.Cyfr.Gen.BuilderSources

  @wit Path.expand("../../../../wit", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "builder_sources_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    File.mkdir_p!(root)
    File.cp_r!(@wit, Path.join(root, "wit"))
    assert {:ok, "wrote " <> _} = BuilderSources.write(root)
    %{root: root}
  end

  test "a copy of the tree, rendered, is current", %{root: root} do
    assert {:ok, "apps/locus/keeper/internal/builds/sources_gen.go is current"} =
             BuilderSources.check(root)
  end

  for {move, change} <- [added: :add, changed: :change, removed: :remove] do
    test "a WIT file #{move} makes the file stale, then the embed", %{root: root} do
      apply(__MODULE__, unquote(change), [root])

      assert {:error, "apps/locus/keeper/internal/builds/sources_gen.go is stale" <> _} =
               BuilderSources.check(root)

      assert {:error, "Prima.WIT's embedded WIT is not wit/ as it is on disk" <> _} =
               BuilderSources.write(root)

      assert {:error, "Prima.WIT's embedded WIT is not wit/ as it is on disk" <> _} =
               BuilderSources.check(root)
    end
  end

  # Each in a directory nested under a type's folder.
  def add(root), do: File.write!(wit(root, ["deps", "cyfr-emit", "added.wit"]), "// added\n")

  def change(root),
    do: File.write!(wit(root, ["deps", "cyfr-emit", "events.wit"]), "// changed\n", [:append])

  def remove(root), do: File.rm!(wit(root, ["deps", "cyfr-emit", "events.wit"]))

  defp wit(root, segments), do: Path.join([root, "wit", "catalyst" | segments])
end
