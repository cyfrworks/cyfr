# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Lease do
  @moduledoc """
  The open opening holding the file's lease, as a deployment's does, for
  a synchronous case: the claimant switched on, the row taken under the
  open instance's activation and the opening declared open. Every
  process-wide value it changes has its restore registered before it
  changes (`ExUnit.Callbacks.on_exit/1`).
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Ecto.Query, only: [from: 2]

  @keys [
    {Arca.ControlPlane, :standing},
    {Arca.ControlPlane, :generation},
    {Arca.ControlPlane, :slot},
    {Arca.ControlPlane, :declared}
  ]

  @doc """
  Hold the lease as the open opening, declared open, and answer its slot.
  The row is written in the calling test's sandbox.
  """
  @spec hold!() :: Arca.ControlPlane.slot()
  def hold! do
    saved = Map.new(@keys, &{&1, :persistent_term.get(&1, :absent)})

    on_exit(fn ->
      for {key, value} <- saved do
        if value == :absent,
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, value)
      end
    end)

    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)

    activation = Arca.Test.SuiteBoot.activation()
    node = "node-lease-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(node, activation, 60_000)
    :ok = Arca.ControlPlane.declare_open(activation)
    slot
  end

  @doc """
  A successor, another activation, takes the row over in the database;
  this opening's cached standing is left as it was, so only a write's own
  transaction can tell.
  """
  @spec take_over!(Arca.ControlPlane.slot()) :: :ok
  def take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^node),
        set: [owner: Prima.Instance.new_activation(), generation: generation + 1]
      )

    :ok
  end
end
