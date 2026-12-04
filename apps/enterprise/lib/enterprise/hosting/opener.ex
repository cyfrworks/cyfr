# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Opener do
  @moduledoc """
  How a hosted CYFR is opened, by a request (`Enterprise.Hosting.Resolver`),
  its due time (`Enterprise.Hosting.Waker`), its start's recovery or the
  operator: a module of functions, with no process of its own.

  `open/1` claims the opening in the index (`Enterprise.Hosting.Index.claim_open/1`),
  which refuses a row in `creating`, `removing` or `failed` or not yet
  recovered, and holds a removal off while the claim is held; it then
  builds the CYFR's description afresh from its row
  (`Enterprise.Hosting.Layout.description/1`), so each opening reads the
  newest setup token, and opens it with `restart: :temporary`
  (`Cyfr.Instances.open/2`): the core never opens a hosted CYFR again by
  itself, so one whose opening keeps ending spends no restart limit its
  neighbours share. Its row then turns `closed` with a wake of now, and the
  Waker opens it again. One opening an id is the core's: every concurrent
  caller joins the one decision under way.

  The index writes `open` from the opening's `:opened` event, not from
  here. A refused opening answers `:unavailable` and is logged once per CYFR
  per minute, its reason redacted.
  """

  require Logger

  alias Enterprise.Hosting.{Index, Layout, Row}

  # How long one CYFR's refused openings stay unlogged after one is logged.
  @log_every_ms 60_000

  @doc """
  Open the hosted CYFR `id`, or join its opening under way: its instance,
  `:unknown` when the index has no such row, or `:unavailable` when the row
  cannot be opened now or its opening was refused.
  """
  @spec open(Prima.Instance.id()) ::
          {:ok, Prima.Instance.t()} | {:error, :unknown | :unavailable}
  def open(id) when is_binary(id) do
    case Index.claim_open(id) do
      {:ok, row} ->
        try do
          opened(row)
        after
          :ok = Index.release_open(id)
        end

      {:error, refusal} when refusal in [:unknown, :unavailable] ->
        {:error, refusal}
    end
  end

  defp opened(%Row{id: id} = row) do
    with {:ok, description} <- Layout.description(row),
         {:ok, instance} <- Cyfr.Instances.open(description, restart: :temporary) do
      {:ok, instance}
    else
      {:error, reason} ->
        refused(id, reason)
        {:error, :unavailable}
    end
  end

  defp refused(id, reason) do
    if Prima.RateLimiter.check({__MODULE__, :refused, id}, 1, @log_every_ms) == :ok do
      Logger.warning(
        "[Enterprise.Hosting] the hosted CYFR #{id} could not be opened " <>
          "(#{Prima.LogFilter.inspect_reason(reason)}); it answers unavailable"
      )
    end
  end
end
