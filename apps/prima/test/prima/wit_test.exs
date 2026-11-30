# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WITTest do
  @moduledoc """
  The embedded WIT tree follows wit/ without a forced compile: a file added
  under an executable type's folder makes the module stale, so Mix
  recompiles it before the release or `mix cyfr.gen.builder_sources`
  reads the embed.
  """

  # It writes a file into the checkout's wit/ tree, which every compile reads.
  use ExUnit.Case, async: false

  @reagent Path.expand("../../../../wit/reagent", __DIR__)

  test "the embed is current for the tree it was compiled from" do
    refute Prima.WIT.__mix_recompile__?()
  end

  test "a WIT file added under a type's folder makes the embed stale until it recompiles" do
    added = Path.join(@reagent, "zz-added-by-wit-test.wit")
    on_exit(fn -> File.rm(added) end)

    File.write!(added, "// added by Prima.WITTest\n")
    assert Prima.WIT.__mix_recompile__?()

    File.rm!(added)
    refute Prima.WIT.__mix_recompile__?()
  end
end
