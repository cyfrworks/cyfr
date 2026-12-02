# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Lease do
  @moduledoc """
  A CYFR's lease as a reopening leaves it, for a test of a claimant that
  lives across openings. The suite runs no claimant, so the open opening
  acts throughout (`Arca.ControlPlane.owner/1`); these put an opening's
  control plane in a claimant's state instead, with the restore of what
  it cached registered before it changes (`keep!/1`). Each takes the
  instance whose opening it changes, the suite's by default.

    * `held_by_another!/0` — another activation of this CYFR holds the
      lease: the opening the test began under has ended, and no
      activation acts here.
    * `held_undeclared!/0` — the open opening holds the lease, its row
      taken in the calling test's sandbox, and has not declared itself
      open (`Arca.ControlPlane.declare_open/1`): a reopening whose checks
      have not all passed, which does not act yet, though a write's own
      slot check passes.

    * `keep!/1` — what an opening cached (its standing, generation, slot
      and declaration, `Arca.ControlPlane.cached_state/1`) is put back
      when the test ends (`Arca.ControlPlane.restore_cached_state/2`):
      for a test that changes it by other means.

  Each changes what every test of the suite's CYFR reads, and the claim
  switch is the BEAM's: a test that uses them runs with `async: false`.
  """

  @doc """
  Put `instance`'s cached lease state back as it is now when the test
  ends: registered before anything changes it, so a failing test leaves
  it as it found it too.
  """
  @spec keep!(Prima.Instance.t()) :: :ok
  def keep!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance()) do
    state = Arca.ControlPlane.cached_state(instance)
    ExUnit.Callbacks.on_exit(fn -> Arca.ControlPlane.restore_cached_state(instance, state) end)
    :ok
  end

  @doc "Another activation holds `instance`'s lease; answers it."
  @spec held_by_another!(Prima.Instance.t()) :: Prima.Instance.activation()
  def held_by_another!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance()) do
    another = Prima.Instance.new_activation()
    claimant!(instance)

    :ok =
      Arca.ControlPlane.record_slot(instance, %{
        node: "node-#{System.unique_integer([:positive])}",
        owner: another,
        generation: 2,
        fence: 1,
        lease_until: DateTime.add(DateTime.utc_now(), 60, :second),
        release: Prima.UUID7.generate_id("rel")
      })

    :ok = Arca.ControlPlane.record(instance, {:held, 60_000})
    another
  end

  @doc "`instance`'s open opening holds its lease, undeclared; answers its activation."
  @spec held_undeclared!(Prima.Instance.t()) :: Prima.Instance.activation()
  def held_undeclared!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance()) do
    claimant!(instance)
    node = "node-#{System.unique_integer([:positive])}"
    {:ok, _slot} = Arca.ControlPlane.take(instance, node, 60_000)
    instance.activation
  end

  # A claimant's opening with nothing cached yet: the restore registered
  # first, then the switch the suite turns off, then the cache cleared.
  defp claimant!(instance) do
    :ok = keep!(instance)
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    :ok = Arca.ControlPlane.reset(instance)
  end
end
