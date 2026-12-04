# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.TwoCyfrsTest do
  @moduledoc """
  Two hosted CYFRs, A and B, closed and seeded alike (the same athanor
  ids), under the machine's restore: `Cyfr.Release.mark_restore/0`
  reaches both through the hosting resolver's `held/0` and declares a
  restore in each file, and each CYFR's next opening retires what its own
  file carried before anything of it is served, the other's file
  untouched until its own opening.

  What the restore retires (sessions, keys, generations) is
  `Arca.SecurityTransitions.restore/2`'s and the opening's step before its
  gate is `Cyfr.Instances.Owner.declare_restore/1`'s, each proved in its
  own tests; these cases prove the hosting machine's path to them.
  """

  use ExUnit.Case, async: false

  alias Arca.Schemas.Athanor
  alias Enterprise.Hosting.{Layout, Operator, Resolver}
  alias Enterprise.Test.Hosting

  @moduletag :capture_log

  setup do
    Hosting.start!()
    # The machine's tasks read the hosted CYFRs through the configured
    # resolver, and every opening runs a declared restore before its gate.
    Prima.Test.Env.put_app_env(:cyfr, :instance_resolver, Enterprise.Hosting.Resolver)
    Prima.Test.Env.put_app_env(:cyfr, :provisioning_boot_enabled, true)

    ids =
      for label <- ["a", "b"] do
        {:ok, %{id: id}} =
          Operator.create(%{address: "https://#{label}.hosting.test"}, open: false)

        :ok = Hosting.seed!(id)
        id
      end

    [a, b] = ids
    %{a: a, b: b}
  end

  # Read from the closed file, with nothing opened and nothing held.
  defp on_file(id, fun),
    do: Arca.Instance.on_own_repo(Layout.places(id).database, fn _repo -> fun.() end)

  defp marker(id), do: on_file(id, fn -> Arca.ServerMetaStorage.get("restore_pending") end)

  # Every athanor of the file with its security generation, by id.
  defp generations(id) do
    on_file(id, fn ->
      Athanor |> Arca.Repo.all() |> Map.new(&{&1.id, &1.security_generation})
    end)
  end

  defp raised?(before, now),
    do: Map.keys(before) == Map.keys(now) and Enum.all?(before, fn {id, g} -> now[id] > g end)

  test "mark_restore/0 declares a restore in every hosted CYFR, and each one's next opening " <>
         "runs its own before it serves",
       %{a: a, b: b} do
    before = %{a: generations(a), b: generations(b)}
    assert map_size(before.a) > 0
    assert Map.keys(before.a) == Map.keys(before.b)

    # One line a CYFR, each its id and its restore's, then their count.
    output = ExUnit.CaptureIO.capture_io(fn -> assert :ok = Cyfr.Release.mark_restore() end)
    assert [_one, _other, "CYFR_RESTORE_DECLARED=2", ""] = lines = String.split(output, "\n")

    declared =
      for "CYFR_RESTORE_ID=" <> line <- lines,
          [id, restore] <- [String.split(line, ":")],
          into: %{},
          do: {id, restore}

    assert Map.keys(declared) |> Enum.sort() == Enum.sort([a, b])
    assert marker(a) == {:ok, declared[a]}
    assert marker(b) == {:ok, declared[b]}

    # A's first request opens it: what it is served has run A's restore.
    assert {:ok, %Prima.Instance{id: ^a} = instance} = Resolver.acquire(Hosting.route("a"))
    assert Arca.ServerMetaStorage.get(instance, "restore_pending") == {:error, :not_found}
    assert raised?(before.a, generations(a))

    # B's file is as it was until its own opening.
    assert {:ok, _restore} = marker(b)
    assert generations(b) == before.b

    assert {:ok, %Prima.Instance{id: ^b}} = Resolver.acquire(Hosting.route("b"))
    assert marker(b) == {:error, :not_found}
    assert raised?(before.b, generations(b))
  end
end
