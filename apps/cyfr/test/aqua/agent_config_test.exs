# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.AgentConfigTest do
  # The soul's tools are DECLARED, read from the athanor's own copy of
  # the shipped template.
  use ExUnit.Case, async: false

  alias Aqua.AgentConfig

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "agent_config_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    # A read of an agent asks for the shared athanor's fill, which runs in
    # the background under the path above: it stops before the path is put
    # back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Sanctum.TestContext.shipped!(Sanctum.TestContext.athanor_id())
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp declared(ctx, name) do
    {:ok, guide} =
      Sanctum.Gate.call_external("aqua", ctx, %{"action" => "get", "name" => name})

    Map.take(AgentConfig.stringify_deep(guide), ["tools"])
  end

  # Every Aqua unit that ships is held as a copy of it, and the one unit
  # the athanor made is the person's first pack, which a read's seed makes
  # (`Aqua.Files.Seed`).
  defp pristine?(ctx) do
    {:ok, statuses} = Arca.Overlay.unit_statuses(Sanctum.Context.actor(ctx), "aqua")
    {own, shipped} = Enum.split_with(statuses, fn {_unit, status} -> status == :own end)
    mine = Aqua.Files.Path.pack_dir(Aqua.Files.Packs.mine())

    shipped != [] and Enum.all?(shipped, fn {_unit, status} -> status == :shipped end) and
      Enum.all?(own, fn {unit, _status} -> unit == mine end)
  end

  test "the shipped roster is read from the athanor's own copy", %{ctx: ctx} do
    assert %{"tools" => tools} = declared(ctx, "aqua")
    assert "files.read" in tools
    assert Arca.exists?(Sanctum.Context.actor(ctx), Aqua.Files.Path.agent_file("aqua"))
    assert pristine?(ctx)
  end
end
