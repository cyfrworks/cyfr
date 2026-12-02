# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Charge do
  @moduledoc """
  The durable side of a child's invoke charge: the hold the
  transition charged in the root's budget is a `budget_charges` row too
  (`Arca.BudgetReservations`), taken before the child runs and given back
  with the slot, and the reservation row is the authority — a row it
  refuses gives the slot back and refuses the run.

  The charge identity (`%{id, attempt, generation, holder_execution_id}`)
  is the loop's per dispatch; a child without one but under a known
  attempt — a reagent's own child, which its guest calls — is given one
  by `identify/1`: a fresh charge id, the caller's attempt, and the
  child's execution id, minted here so admission's hold barrier can name
  it. A child under no attempt at all holds the slot alone.
  """

  alias Prima.Authority

  @doc """
  The call's options with a charge identity: the given one, or, for a
  child under a known attempt, one derived from `:attempt` (with
  `:execution_id` minted for the child when absent). A child under no
  attempt is left unchanged.
  """
  @spec identify(keyword()) :: keyword()
  def identify(opts) do
    case {Keyword.get(opts, :charge), Keyword.get(opts, :attempt)} do
      {%{id: _}, _} ->
        opts

      {nil, attempt} when is_binary(attempt) ->
        execution_id = Keyword.get(opts, :execution_id) || Opus.Record.generate_id()

        opts
        |> Keyword.put(:execution_id, execution_id)
        |> Keyword.put(:charge, %{
          id: Prima.UUID7.generate_id("chg"),
          attempt: attempt,
          generation: 0,
          holder_execution_id: execution_id
        })

      _ ->
        opts
    end
  end

  @doc """
  Take the charge row for `opts[:charge]`, or `:ok` when there is none. A
  row the reservation refuses gives back the slot its step took under
  `slot`, and the run is refused; a charge whose transaction finds this
  member's slot lost gives it back too and is refused `{:error,
  :not_owner}`, as the child's admission refuses a lost slot.
  """
  @spec take(Authority.t(), Sanctum.Authority.BudgetGuard.key(), keyword()) ::
          :ok | {:error, term()}
  def take(%Authority{budget: budget}, slot, opts) do
    with %{id: _} = charge <- Keyword.get(opts, :charge),
         %Prima.Actor{} = actor <- actor_of(opts) do
      case Arca.BudgetReservations.charge(actor, budget.id, charge, 1) do
        :ok ->
          :ok

        refusal ->
          # The slot was taken guarded (`Sanctum.Authority.step/4`); its
          # release takes the guard with it, so the holder's later death
          # gives back nothing twice.
          Sanctum.Authority.release_invoke(actor.instance, budget.id, slot)
          refused(refusal)
      end
    else
      _ -> :ok
    end
  end

  @doc "Give the charge row back, idempotently; nothing without an identity."
  @spec give_back(Authority.t(), keyword()) :: :ok
  def give_back(%Authority{budget: budget}, opts) do
    with %{id: id} <- Keyword.get(opts, :charge),
         %Prima.Actor{} = actor <- actor_of(opts) do
      Arca.BudgetReservations.release(actor, budget.id, id)
      :ok
    else
      _ -> :ok
    end
  end

  defp actor_of(opts) do
    case Keyword.get(opts, :ctx) do
      %Sanctum.Context{athanor_id: athanor_id} = ctx when is_binary(athanor_id) ->
        Sanctum.Context.actor(ctx)

      _ ->
        nil
    end
  end

  # A lost slot is no denial of the chain's authority: it is refused as
  # admission's barrier refuses it (`Arca.Execution.admit/2`).
  defp refused({:error, :not_owner} = lost), do: lost
  defp refused(refusal), do: {:error, {:invoke_denied, refusal_reason(refusal)}}

  defp refusal_reason(:exhausted), do: :invoke_budget_exhausted
  defp refusal_reason(:stale_attempt), do: :stale_attempt
  defp refusal_reason(:released), do: :reservation_released
  defp refusal_reason({:error, _}), do: :invoke_budget_exhausted
end
