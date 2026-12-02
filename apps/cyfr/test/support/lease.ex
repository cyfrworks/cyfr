# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Lease do
  @moduledoc """
  The file's lease as a reopening leaves it, for a test of a claimant that
  lives across openings. The suite runs no claimant, so the open opening
  acts throughout (`Arca.ControlPlane.owner/0`); these put the control
  plane in a claimant's state instead, with each cached term's restore
  registered before it changes (`Prima.Test.Env`).

    * `held_by_another!/0` — another activation of this CYFR holds the
      lease: the opening the test began under has ended, and no
      activation acts here.
    * `held_undeclared!/0` — the open opening holds the lease, its row
      taken in the calling test's sandbox, and has not declared itself
      open (`Arca.ControlPlane.declare_open/1`): a reopening whose checks
      have not all passed, which does not act yet, though a write's own
      slot check passes.

  Both change the BEAM's control plane: a test that uses them runs with
  `async: false`.
  """

  @terms [:standing, :slot, :generation, :declared]

  @doc "Another activation holds the lease; answers it."
  @spec held_by_another!() :: Prima.Instance.activation()
  def held_by_another! do
    another = Prima.Instance.new_activation()
    held_by!(another)
    another
  end

  @doc "The open opening holds the lease, undeclared; answers its activation."
  @spec held_undeclared!() :: Prima.Instance.activation()
  def held_undeclared! do
    open = Arca.Test.SuiteBoot.activation()
    claimant!()
    node = "node-#{System.unique_integer([:positive])}"
    {:ok, _slot} = Arca.ControlPlane.take(node, open, 60_000)
    open
  end

  defp claimant! do
    for term <- @terms, do: Prima.Test.Env.erase_persistent_term({Arca.ControlPlane, term})
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
  end

  defp held_by!(owner) do
    claimant!()

    :ok =
      Arca.ControlPlane.record_slot(%{
        node: "node-#{System.unique_integer([:positive])}",
        owner: owner,
        generation: 2,
        fence: 1,
        lease_until: DateTime.add(DateTime.utc_now(), 60, :second),
        release: Prima.UUID7.generate_id("rel")
      })

    Arca.ControlPlane.record({:held, 60_000})
  end
end
