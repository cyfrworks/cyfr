# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BuilderSourcesTaskTest do
  @moduledoc """
  `mix cyfr.gen.builder_sources` reads `wit/` from disk when it runs: in a
  copy of the tree, a WIT file added, changed or removed makes the
  generated file and `Prima.WIT`'s embed both stale, which the check says
  in one answer with both steps; once the file is rendered from the moved
  tree the task still fails, saying to recompile, since the embed is then
  the stale side. An unmoved copy is current, and a generated file edited
  alone is stale. Each test works in a folder of its own, claimed so that
  no other test or BEAM holds it; a folder that cannot be made fails the
  test with its reason.
  """

  use ExUnit.Case, async: true

  alias Mix.Tasks.Cyfr.Gen.BuilderSources

  @wit Path.expand("../../../../wit", __DIR__)

  setup do
    root = claim(names())
    on_exit(fn -> File.rm_rf!(root) end)
    File.cp_r!(@wit, Path.join(root, "wit"))
    assert {:ok, "wrote " <> _} = BuilderSources.write(root)
    %{root: root}
  end

  test "a copy of the tree, rendered, is current", %{root: root} do
    assert {:ok, "apps/locus/keeper/internal/builds/sources_gen.go is current"} =
             BuilderSources.check(root)
  end

  test "a generated file edited alone is stale", %{root: root} do
    File.write!(
      Path.join(root, "apps/locus/keeper/internal/builds/sources_gen.go"),
      "// edited\n",
      [:append]
    )

    assert {:error,
            "apps/locus/keeper/internal/builds/sources_gen.go is stale — run `mix cyfr.gen.builder_sources`"} =
             BuilderSources.check(root)
  end

  test "a folder that is already there is never claimed: the next name is", %{root: root} do
    marker = Path.join(root, "held")
    File.write!(marker, "another's\n")
    other = claim(Stream.concat([root], names()))
    on_exit(fn -> File.rm_rf!(other) end)
    assert other != root
    assert File.ls!(other) == []
    assert File.read!(marker) == "another's\n"
  end

  test "a folder its parent cannot hold fails the claim with its reason, the next name untried",
       %{
         root: root
       } do
    parent = Path.join(root, "a-file")
    File.write!(parent, "")
    next = Path.join(root, "next")

    assert_raise RuntimeError, "cannot claim #{parent}/folder: not a directory", fn ->
      claim([Path.join(parent, "folder"), next])
    end

    refute File.exists?(next)
  end

  for {move, change} <- [added: :add, changed: :change, removed: :remove] do
    test "a WIT file #{move} makes the file and the embed stale, then the embed", %{root: root} do
      apply(__MODULE__, unquote(change), [root])

      assert {:error,
              "apps/locus/keeper/internal/builds/sources_gen.go and Prima.WIT's embedded WIT are both behind wit/ on disk — recompile (`mix compile --force`), then run `mix cyfr.gen.builder_sources`"} =
               BuilderSources.check(root)

      assert {:error, "Prima.WIT's embedded WIT is not wit/ as it is on disk" <> _} =
               BuilderSources.write(root)

      assert {:error, "Prima.WIT's embedded WIT is not wit/ as it is on disk" <> _} =
               BuilderSources.check(root)
    end
  end

  # A folder made without its parents, so one that exists, another test's
  # or another BEAM's under the same TMPDIR, is passed over, never shared.
  # Only a name already there is passed over: any other refusal to make the
  # folder fails the claim at once with its reason.
  defp claim(names) do
    Enum.find_value(names, fn path ->
      case File.mkdir(path) do
        :ok -> path
        {:error, :eexist} -> nil
        {:error, reason} -> raise "cannot claim #{path}: #{:file.format_error(reason)}"
      end
    end)
  end

  defp names do
    Stream.repeatedly(fn ->
      Path.join(
        System.tmp_dir!(),
        "builder_sources_#{System.unique_integer([:positive])}_#{Base.url_encode64(:crypto.strong_rand_bytes(6))}"
      )
    end)
  end

  # Each in a directory nested under a type's folder.
  def add(root), do: File.write!(wit(root, ["deps", "cyfr-emit", "added.wit"]), "// added\n")

  def change(root),
    do: File.write!(wit(root, ["deps", "cyfr-emit", "events.wit"]), "// changed\n", [:append])

  def remove(root), do: File.rm!(wit(root, ["deps", "cyfr-emit", "events.wit"]))

  defp wit(root, segments), do: Path.join([root, "wit", "catalyst" | segments])
end
