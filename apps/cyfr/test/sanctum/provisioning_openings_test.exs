# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProvisioningOpeningsTest do
  @moduledoc """
  A wait for an athanor's provisioning claim (`Sanctum.Provisioning.await_claim/5`)
  names its owner for the opening that acts at each attempt, never the
  one that acted when the wait began: a wait that spans a reopening wins
  the claim under the new opening's activation.
  """
  # Closes the suite's CYFR and opens one of its own in its place: alone.
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Arca.ProvisioningClaims, as: Claims
  alias Cyfr.Instances.Registry, as: Openings

  @moduletag :tmp_dir

  setup :close_the_suites_opening

  test "a wait that spans a reopening wins the claim under the new opening's owner", %{
    tmp_dir: dir
  } do
    description = %{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        addresses: %{private: nil, browser: nil}
    }

    {:ok, first} = Cyfr.Instances.open(description)
    athanor_id = "ath_openings_#{System.unique_integer([:positive])}"
    actor = Sanctum.Provisioning.actor(athanor_id)

    # A peer holds the athanor's claim, so the wait goes round.
    {:ok, _peer} = Claims.claim(actor, "peer/attempt", "provision", 60_000, :none)
    test = self()

    waiter =
      Task.async(fn ->
        Sanctum.Provisioning.await_claim(athanor_id, "provision", 60_000, 20, fn claim ->
          send(test, {:won, claim.owner})
          :ok
        end)
      end)

    # Held between two rounds, asleep, while the CYFR closes and opens
    # again under a new activation; the peer's claim then runs out.
    wait_until(fn ->
      Process.info(waiter.pid, :current_function) == {:current_function, {Process, :sleep, 1}}
    end)

    true = :erlang.suspend_process(waiter.pid)

    close!(description.id)
    {:ok, second} = Cyfr.Instances.open(description)
    assert second.activation != first.activation

    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.ProvisioningClaim,
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    true = :erlang.resume_process(waiter.pid)

    assert_receive {:won, owner}, 10_000
    assert String.starts_with?(owner, second.activation <> "/")
    assert :ok = Task.await(waiter, 10_000)
  end

  defp close!(id) do
    {:ok, owner, _footprint} = Openings.lookup({:owner, id})
    :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)
  end

  # The suite's CYFR closes for the case, its restore registered first, and
  # opens again after it as the boot opens it, once every opening the case
  # left has closed.
  defp close_the_suites_opening(_context) do
    on_exit(fn ->
      for {_id, left, _type, _modules} <-
            DynamicSupervisor.which_children(Cyfr.Instances.Supervisor),
          is_pid(left),
          do: DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, left)

      :ignore = Cyfr.Application.open_at_boot()
      :ok = Ecto.Adapters.SQL.Sandbox.mode(Arca.Repo, :manual)
    end)

    close!(Cyfr.RuntimeConfig.instance_description().id)
  end
end
