# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Lease do
  @moduledoc """
  The open opening holding the file's lease, as a deployment's does, for
  a synchronous case: the claimant switched on, the row taken under the
  open instance's activation and the opening declared open. Every
  process-wide value it changes has its restore registered before it
  changes (`ExUnit.Callbacks.on_exit/1`), through `Arca.ControlPlane`'s
  own functions: the cached standing is cleared when the case ends
  (`Arca.ControlPlane.reset/1`), as a new opening clears it.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Ecto.Query, only: [from: 2]

  @doc """
  Hold the lease as `instance`'s opening (the suite's CYFR by default),
  declared open, and answer its slot. The row is written in the calling
  test's sandbox.
  """
  @spec hold!(Prima.Instance.t()) :: Arca.ControlPlane.slot()
  def hold!(%Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance()) do
    # What the case leaves behind is cleared as a new opening clears it.
    on_exit(fn -> :ok = Arca.ControlPlane.reset(instance) end)

    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)

    node = "node-lease-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance)
    slot
  end

  @doc """
  A successor, another activation, takes `instance`'s row (the suite's
  CYFR by default) over in its file; that opening's cached standing is
  left as it was, so only a write's own transaction can tell.
  """
  @spec take_over!(Arca.ControlPlane.slot(), Prima.Instance.t()) :: :ok
  def take_over!(
        %{node: node, generation: generation},
        %Prima.Instance{} = instance \\ Arca.Test.SuiteBoot.instance()
      ) do
    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^node),
          set: [owner: Prima.Instance.new_activation(), generation: generation + 1]
        )
      end)

    :ok
  end
end
