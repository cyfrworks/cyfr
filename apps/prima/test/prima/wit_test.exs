# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WITTest do
  @moduledoc """
  The embedded WIT tree follows wit/ without a forced compile: every
  directory under an executable type's folder is one of the module's
  external resources, so a file added anywhere under it makes a resource
  newer than the module, and Mix recompiles it before the release or
  `mix cyfr.gen.builder_sources` reads the embed.
  """

  # It writes a file into the checkout's wit/ tree, which every compile reads.
  use ExUnit.Case, async: false

  @wit Path.expand("../../../../wit", __DIR__)

  defp directories do
    for type <- Prima.ComponentRef.executable_types(),
        dir <- [Path.join(@wit, type) | Path.wildcard(Path.join([@wit, type, "**"]))],
        File.dir?(dir),
        do: dir
  end

  test "every directory under a type's folder is watched" do
    assert Prima.WIT.watched() == directories() |> Enum.uniq() |> Enum.sort()
  end

  test "a WIT file added under a type's folder makes a watched directory newer than the module" do
    dir = Path.join(@wit, "reagent")
    assert dir in Prima.WIT.watched()
    added = Path.join(dir, "zz-added-by-wit-test.wit")
    on_exit(fn -> File.rm(added) end)

    compiled = File.stat!(:code.which(Prima.WIT), time: :posix).mtime
    File.write!(added, "// added by Prima.WITTest\n")
    assert File.stat!(dir, time: :posix).mtime > compiled
  end
end
