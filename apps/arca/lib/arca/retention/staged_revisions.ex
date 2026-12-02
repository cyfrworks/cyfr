# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Retention.StagedRevisions do
  @moduledoc """
  Staged revisions no pointer or draft keeps, older than N days, go
  (`Arca.StorageGC` owns the roots and the collection order): a writer's
  abandoned work, and the revision a commit replaced once N days have
  passed since that commit. The sweep moves no pointer.

  Collection deletes objects a successor opening may be staging against,
  so it runs only on an opening that holds the lease
  (`Arca.ControlPlane.held?/1`): anywhere else it refuses as
  `{:error, :control_plane_lost}`. One sweep collects at most `limit/0`
  prefixes per athanor; the next takes up where it stopped.
  """
  @behaviour Arca.Retention.Kind

  alias Arca.Retention.Kind

  @impl true
  def key, do: "staging_days"

  @impl true
  def default, do: Kind.configured(:staging_days, 1)

  @impl true
  def unit, do: :days

  @doc "How many prefixes one sweep of one athanor collects."
  @spec limit() :: pos_integer()
  def limit, do: Kind.configured(:staging_sweep_limit, 200)

  @impl true
  def prune(%Prima.Actor{} = actor, days, dry_run) do
    with :ok <- held(actor.instance),
         {:ok, report} <-
           Arca.StorageGC.sweep(actor,
             grace_ms: days * 86_400_000,
             limit: limit(),
             dry_run: dry_run
           ) do
      {:ok, report.collected}
    end
  end

  # The collection is this server's only while it holds its slot; a server
  # that does not refuses rather than deleting objects a successor may be
  # staging against.
  defp held(instance) do
    if Arca.ControlPlane.held?(instance), do: :ok, else: {:error, :control_plane_lost}
  end
end
