# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.MemoryOpeningsTest do
  @moduledoc """
  The usage poller (`Opus.Memory`) lives across openings of its CYFR: each
  poll claims under the activation open at that poll, never the one that
  was open when the poller started.
  """
  # Closes the suite's CYFR and opens one of its own in its place: alone.
  use ExUnit.Case, async: false

  alias Arca.JobClaims
  alias Cyfr.Instances.Registry, as: Openings

  @moduletag :tmp_dir

  setup :close_the_suites_opening

  test "a poll after the CYFR opened again claims under the new activation", %{tmp_dir: dir} do
    description = %{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        addresses: %{private: nil, browser: nil}
    }

    {:ok, first} = Cyfr.Instances.open(description)
    poller = start_supervised!({Opus.Memory, endpoints: [], name: :memory_openings_test})
    # Its first poll, sent at its start, has run once its state reads.
    _state = :sys.get_state(poller)

    assert {:ok, %{owner: owner} = held} =
             JobClaims.read(first, "memory", JobClaims.instance_key())

    assert owner == first.activation

    close!(description.id)
    {:ok, second} = Cyfr.Instances.open(description)
    assert second.activation != first.activation

    # The ended activation's claim given up, as its lease would lapse.
    :ok = JobClaims.release(second, held)
    send(poller, :poll)
    _state = :sys.get_state(poller)

    assert {:ok, %{owner: owner}} = JobClaims.read(second, "memory", JobClaims.instance_key())
    assert owner == second.activation
  end

  defp close!(id) do
    {:ok, owner, _footprint} = Openings.lookup({:owner, id})
    :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)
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
      :ok = Arca.Test.SuiteBoot.manual!(Arca.Test.SuiteBoot.instance())
    end)

    close!(Cyfr.RuntimeConfig.instance_description().id)
  end
end
