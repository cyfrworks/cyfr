# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.Seed do
  @moduledoc """
  An athanor's copy of the Aqua that ships: the shipped soul checked
  well-formed (`Aqua.Files.Template.seed_check/1`), every shipped unit of
  `aqua/` the athanor does not hold copied in, the packs settled with the
  person's first pack, `mine`, made empty (`Aqua.Files.Packs.settle/2`),
  and the agents indexed (`Aqua.Files.Index.sync/2`).

  `ensure/1` makes it at an athanor's first read of its agents or packs,
  which reads what the athanor holds whatever it answers, and a turn's
  admission asks it and refuses on its answer; a seed already made, an
  athanor holding a unit that ships, answers at once. A seed that
  cannot be made is logged.
  `sync/1` is the boot's re-sync: for every filled athanor it copies the
  shipped units only when the athanor holds none, brings a copy of the
  soul or the rules file still holding a text an earlier release shipped
  to this release's (`Aqua.Files.Template.follow/2`), so a person's edits
  are kept and nobody's unchanged copy stays behind, and settles the
  packs against the release.

  Each holds the athanor's provisioning claim under its own entry kind,
  `aqua_seed` (`Sanctum.Provisioning`), so every write carries the fence
  the overlay, the packs and the agent index verify: a seed whose claim a
  later attempt took writes nothing more. `ensure/1` tries the claim once,
  as an install does, and answers `{:error, :provisioning_busy}` while
  another attempt holds it; the boot's re-sync waits it out within a
  bound.
  """

  require Logger

  alias Sanctum.Context
  alias Sanctum.Provisioning, as: Athanor

  @kind "aqua_seed"
  @sync_wait_ms 30_000
  @sync_poll_ms 250

  @doc """
  The athanor's seed, made unless its agent index holds a row or the
  athanor already holds a unit that ships, edited or not, whatever its agent index holds (a soul that does
  not parse indexes no agent) and whatever it made itself (a scroll in its
  own pack before Aqua was seeded): `:ok`, or why it could not be made — the shipped
  soul not well-formed (`{:error, {:aqua_template, reason}}`), the claim
  held by another attempt or lost to one (`{:error, :provisioning_busy}`),
  a context of no athanor (`{:error, :no_athanor}`).
  """
  @spec ensure(Context.t()) :: :ok | {:error, term()}
  def ensure(%Context{instance: instance, athanor_id: athanor_id} = ctx)
      when is_binary(athanor_id) and athanor_id != "" do
    # Cheapest first: an index holding a row answers in one query; only an
    # empty one has the units listed.
    with {:ok, []} <- Arca.AgentStorage.list(Context.actor(ctx)),
         {:ok, statuses} <- Arca.Overlay.unit_statuses(Context.actor(ctx), "aqua") do
      if seeded?(statuses),
        do: :ok,
        else:
          instance
          |> Athanor.under_claim(athanor_id, @kind, &seed(instance, athanor_id, &1))
          |> said(athanor_id)
    else
      {:ok, [_ | _]} -> :ok
      {:error, _} = error -> error
    end
  end

  def ensure(%Context{}), do: {:error, :no_athanor}

  @doc """
  The boot's re-sync of every filled athanor of `instance`: the shipped
  Aqua tree copied in when the athanor holds no unit of it, the shipped
  files nobody changed brought to the release, the packs settled, the
  agents indexed. A failure logs and moves on to the next athanor.
  """
  @spec sync(Prima.Instance.t()) :: :ok
  def sync(%Prima.Instance{} = instance) do
    for athanor <- Athanor.filled_athanors(instance) do
      case Athanor.await_claim(
             instance,
             athanor.id,
             @kind,
             @sync_wait_ms,
             @sync_poll_ms,
             &resync(instance, athanor.id, &1)
           ) do
        {:error, reason} ->
          Logger.warning("[Aqua.Files.Seed] #{athanor.id}: re-sync skipped — #{inspect(reason)}")

        _ ->
          :ok
      end
    end

    :ok
  end

  # A seed another attempt's claim holds back is made by a later read.
  defp said({:error, reason} = refused, athanor_id) when reason != :provisioning_busy do
    Logger.warning("[Aqua.Files.Seed] #{athanor_id}: not seeded — #{inspect(reason)}")
    refused
  end

  defp said(answer, _athanor_id), do: answer

  # The shipped Aqua tree, checked well-formed first (a mount with no soul,
  # or a soul or crew member that does not parse, fails loud here instead
  # of as an empty roster later), then copied into the athanor's `aqua/` —
  # every shipped unit it does not yet hold, `cyfr` among them, under the
  # claim and its slot — and the person's first pack, `mine`, made empty.
  defp seed(instance, athanor_id, claim) do
    ctx = Athanor.seed_ctx(instance, athanor_id)

    with :ok <- Aqua.Files.Template.seed_check(instance),
         {:ok, _copied} <-
           Arca.Overlay.materialize_shipped(Context.actor(ctx), "aqua", claim: fence(claim)),
         :ok <- Aqua.Files.Packs.settle(ctx, claim: fence(claim), fill: true) do
      index(ctx, athanor_id, claim)
    else
      {:error, :claim_lost} -> Athanor.lost(athanor_id)
      {:error, reason} -> {:error, {:aqua_template, reason}}
    end
  end

  # What the athanor already chose, kept: the shipped tree is copied in
  # only when the athanor holds no Aqua unit at all, a shipped file still
  # as an earlier release shipped it follows this one, and the packs are
  # made whole against the release, `cyfr` the seed's again with its
  # switch kept. A heal: what fails is said and the next boot tries again.
  defp resync(instance, athanor_id, claim) do
    ctx = Athanor.seed_ctx(instance, athanor_id)
    actor = Context.actor(ctx)

    case Arca.Overlay.unit_statuses(actor, "aqua") do
      {:ok, statuses} ->
        held? = Enum.any?(statuses, fn {_unit, status} -> status != :available end)

        if not held? and statuses != %{} do
          case Arca.Overlay.materialize_shipped(actor, "aqua", claim: fence(claim)) do
            {:ok, copied} ->
              Logger.info(
                "[Aqua.Files.Seed] #{athanor_id}: copied #{length(copied)} shipped Aqua unit(s)"
              )

            {:error, reason} ->
              Logger.warning(
                "[Aqua.Files.Seed] #{athanor_id}: Aqua not restored — #{inspect(reason)}"
              )
          end
        end

      {:error, reason} ->
        Logger.warning("[Aqua.Files.Seed] #{athanor_id}: Aqua heal skipped — #{inspect(reason)}")
    end

    case Aqua.Files.Template.follow(ctx, claim: fence(claim)) do
      {:ok, []} ->
        :ok

      {:ok, followed} ->
        Logger.info(
          "[Aqua.Files.Seed] #{athanor_id}: #{Enum.join(followed, ", ")} followed the release"
        )

      {:error, reason} ->
        Logger.warning(
          "[Aqua.Files.Seed] #{athanor_id}: shipped files not followed — #{inspect(reason)}"
        )
    end

    case Aqua.Files.Packs.settle(ctx, claim: fence(claim)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[Aqua.Files.Seed] #{athanor_id}: packs not settled — #{inspect(reason)}")
    end

    index(ctx, athanor_id, claim)
  end

  # Whether the athanor holds a unit that ships, edited or not: a shipped
  # unit it does not hold is `:available`, and one it made itself `:own`.
  defp seeded?(statuses), do: Enum.any?(statuses, fn {_unit, status} -> status == :shipped end)

  # The athanor's agents as rows, derived from the tree just filled or
  # moved, written in the transaction that holds the claim: a seed a
  # successor took publishes no index. Anything else — a file that would
  # not parse, a tree that could not be read — leaves the rows as they
  # were and is reported.
  defp index(ctx, athanor_id, claim) do
    case Aqua.Files.Index.sync(ctx, claim: fence(claim)) do
      {:ok, _rows} ->
        :ok

      {:error, :claim_lost} ->
        Athanor.lost(athanor_id)

      {:error, reason} ->
        Logger.warning("[Aqua.Files.Seed] #{athanor_id}: agents not indexed — #{inspect(reason)}")
        :ok
    end
  end

  # The claim's fence as every write it makes names it: the owner and
  # fence, and the member slot the claim was taken under.
  defp fence(claim), do: %{owner: claim.owner, fence: claim.fence, slot: claim.slot}
end
