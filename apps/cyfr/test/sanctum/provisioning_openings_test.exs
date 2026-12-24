# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProvisioningOpeningsTest do
  @moduledoc """
  A wait for an athanor's provisioning claim (`Sanctum.Provisioning.await_claim/6`)
  acts for the opening it is handed and asks at each attempt whether that
  opening still acts: a wait that spans a reopening never takes the claim
  under the ended opening's owner, and stops (`{:error, :not_owner}`) even
  once the claim is free.
  """
  # Closes the suite's CYFR and opens one of its own in its place: alone.
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Arca.ProvisioningClaims, as: Claims
  alias Cyfr.Instances.Registry, as: Openings

  @moduletag :tmp_dir

  setup :close_the_suites_opening

  test "a wait that spans a reopening stops, never taking the claim for the ended opening", %{
    tmp_dir: dir
  } do
    description = %{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        # A CYFR is opened only with an address to be reached at.
        addresses: %{private: nil, browser: {:proxy, "https://openings.cyfr.test"}}
    }

    {:ok, first} = Cyfr.Instances.open(description)
    athanor_id = "ath_openings_#{System.unique_integer([:positive])}"
    actor = Sanctum.Provisioning.actor(first, athanor_id)

    # A peer holds the athanor's claim, so the wait goes round.
    {:ok, _peer} = Claims.claim(actor, "peer/attempt", "provision", 60_000, :none)
    test = self()

    waiter =
      Task.async(fn ->
        Sanctum.Provisioning.await_claim(first, athanor_id, "provision", 60_000, 20, fn claim ->
          send(test, {:won, claim.owner})
          :ok
        end)
      end)

    # The wait is its keeper's, held between two rounds, asking nothing,
    # while the CYFR closes and opens again under a new activation; the
    # peer's claim then runs out.
    wait_until(fn ->
      match?([_], Sanctum.Outstanding.outstanding(first)) and
        Process.info(keeper(first), :current_function) ==
          {:current_function, {Sanctum.Provisioning, :take, 4}}
    end)

    keeper = keeper(first)
    true = :erlang.suspend_process(keeper)

    close!(description.id)
    {:ok, second} = Cyfr.Instances.open(description)
    assert second.activation != first.activation

    {1, _} =
      Arca.Instance.bind(second, fn ->
        Arca.Repo.update_all(Arca.Schemas.ProvisioningClaim,
          set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
        )
      end)

    true = :erlang.resume_process(keeper)

    assert {:error, :not_owner} = Task.await(waiter, 10_000)
    refute_received {:won, _owner}
  end

  defp keeper(instance) do
    [{:provisioning_keeper, keeper}] = Sanctum.Outstanding.outstanding(instance)
    keeper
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
      :ok = Arca.Test.SuiteBoot.manual!(Arca.Test.SuiteBoot.instance())
    end)

    close!(Cyfr.RuntimeConfig.instance_description().id)
  end
end
