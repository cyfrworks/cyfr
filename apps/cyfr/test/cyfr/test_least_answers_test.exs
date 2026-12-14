# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.TestLeastAnswersTest do
  # It replaces a configured provider in the catalog every test reads.
  use ExUnit.Case, async: false

  alias Cyfr.Test.LeastAnswers

  # A page that crashes inside the block kills its caller through their
  # link, and a killed process runs no `after`: the configured provider
  # comes back only through the restore the seam registered before it
  # planted anything. The caller here is a process ExUnit treats as a
  # test's, and its callbacks run as the runner runs a dead test's.
  test "a caller killed inside serve/3 leaves the configured provider serving its tools" do
    on_exit(fn -> Sanctum.Catalog.load!() end)
    test = self()

    caller =
      spawn(fn ->
        receive do
          :serve -> :ok
        end

        LeastAnswers.serve(Opus.Schedules.Provider, fn ->
          send(test, {:serving, Sanctum.Catalog.lookup("schedule")})
          spawn_link(fn -> exit(:page_crashed) end)

          receive do
            :never -> :ok
          end
        end)
      end)

    ExUnit.OnExitHandler.register(caller)
    watched = Process.monitor(caller)
    send(caller, :serve)

    assert_receive {:serving, {:ok, {LeastAnswers, _tool}}}, 5_000
    assert_receive {:DOWN, ^watched, :process, ^caller, :page_crashed}, 5_000
    assert :ok = ExUnit.OnExitHandler.run(caller, 5_000)

    assert {:ok, {Opus.Schedules.Provider, _tool}} = Sanctum.Catalog.lookup("schedule")
  end
end
