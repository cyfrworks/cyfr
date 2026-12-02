# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.OwnerTest do
  @moduledoc """
  Openings beside each other in one BEAM: one of whose pieces already
  runs for another CYFR is refused naming the piece, and the CYFR that
  runs it goes on; one that has just ended holds nothing, so another CYFR
  on its file opens at once and the file answers it.
  """
  # Opens CYFRs beside the suite's, or in its place, in the one registry:
  # alone.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.Registry, as: Openings

  @moduletag :tmp_dir

  test "a piece another CYFR's opening runs refuses this opening and leaves that one open",
       %{tmp_dir: dir} do
    running = Process.whereis(Arca.Instance)
    {:ok, suite} = Cyfr.Instances.fetch(Cyfr.RuntimeConfig.instance_description().id)
    other = description(dir)

    assert {:error, {:already_running, sentence}} = Cyfr.Instances.open(other)
    assert sentence == "Arca.Instance is already running for another CYFR"
    assert Cyfr.Instances.fetch(other.id) == :error

    assert Process.alive?(running)
    assert Process.whereis(Arca.Instance) == running
    assert Cyfr.Instances.fetch(suite.id) == {:ok, suite}
  end

  describe "an opening that has just ended" do
    setup :close_the_suites_opening

    test "holds nothing: another CYFR on its file opens at once, and the file refuses its id",
         %{tmp_dir: dir} do
      first = description(dir)
      second = %{first | id: Prima.Instance.new_id()}
      assert {:ok, _instance} = Cyfr.Instances.open(first)
      {:ok, owner, _footprint} = Openings.lookup({:owner, first.id})

      answer =
        holding_the_registry(fn ->
          :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)

          # The ended owner is still in the registry's table, as it is
          # until the registry handles its exit.
          refute Process.alive?(owner)

          assert Registry.select(Openings, [{{{:owner, first.id}, :"$1", :_}, [], [:"$1"]}]) ==
                   [owner]

          Cyfr.Instances.open(second)
        end)

      assert answer == {:error, :wrong_instance}
    end
  end

  defp description(dir) do
    %{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        addresses: %{private: nil, browser: nil}
    }
  end

  # The suite's CYFR closes for the case, and opens again after it as the
  # boot opens it, once every opening the case left has closed. The restore
  # is registered before the close, so it runs whatever the close does.
  defp close_the_suites_opening(_context) do
    on_exit(fn ->
      for {_id, left, _type, _modules} <-
            DynamicSupervisor.which_children(Cyfr.Instances.Supervisor),
          is_pid(left),
          do: DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, left)

      :ignore = Cyfr.Application.open_at_boot()
      :ok = Ecto.Adapters.SQL.Sandbox.mode(Arca.Repo, :manual)
    end)

    {:ok, owner, _footprint} =
      Openings.lookup({:owner, Cyfr.RuntimeConfig.instance_description().id})

    :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)
  end

  # The registry's partitions held still while `fun` runs, so a key whose
  # process has died stays in the table.
  defp holding_the_registry(fun) do
    partitions = for {_id, pid, _type, _modules} <- Supervisor.which_children(Openings), do: pid
    Enum.each(partitions, &:sys.suspend/1)

    try do
      fun.()
    after
      Enum.each(partitions, &:sys.resume/1)
    end
  end
end
