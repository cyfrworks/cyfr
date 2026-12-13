# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Test.AuthorityFixtures do
  @moduledoc """
  Authority fixtures that need the running store. The consented graph and
  its root authority are `Prima.Test.AuthorityFixtures`.
  """

  alias Prima.Authority
  alias Prima.Test.AuthorityFixtures

  @doc """
  Mint the reservation row an authority's budget names — the root's, as
  admission would — so the authority crosses the wire. The root records
  `origin` (`Prima.Origin`), the admission path the case models.
  """
  def reserve!(%Authority{} = auth, athanor_id, origin) when is_atom(origin) do
    instance = Arca.Test.SuiteBoot.instance()

    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Sanctum.Context.internal(instance, athanor_id: athanor_id, scope: :athanor, via: :system)
      )

    {:ok, _} =
      Arca.Execution.admit(
        instance,
        %{
          id: Prima.UUID7.execution_id(),
          reference: "#{AuthorityFixtures.caller_ref()}:1.0.0",
          user_id: "usr_wire",
          athanor_id: athanor_id,
          function: "api#run",
          origin: origin
        },
        reservation: %{budget_id: auth.budget.id, cap: auth.budget.cap},
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(instance, &1)
      )

    auth
  end
end
