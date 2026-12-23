# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.Index do
  @moduledoc """
  The `agents` rows: a derived index of the athanor's `aqua/` tree.

  The tree is the source. After a write to it — a crew member created,
  edited or dropped, the soul edited, the seed synced — the index is
  rewritten from what the overlay serves before it is read again: one row
  per soul or crew member, with the digest of the file's bytes (its
  revision) and of its security-relevant subset as it runs
  (`Aqua.Files.Agent.to_manifest/1`, its capability: a crew member's
  names the soul's policy it runs under), and the brain it names, its
  reagent (`brain_ref`) or its program, by the row's name. Every
  revision's bytes are kept by digest (`Arca.AgentRevisions`) before the
  row names it, so a turn that pins a revision can always retrieve it. A
  file that fails to parse leaves no row and is reported; the index is never a
  second mutable source, and a sync that cannot read the tree leaves the
  rows as they were.

  The index is the `aqua` root's projection, this module's, kept through
  `Compendium.ProjectionReconciler`'s barrier and process: every change
  of a unit under `aqua/` is stamped for it, `list/1` waits for it to
  reflect every one (`Compendium.ProjectionReconciler.await/2`), and a
  rewrite is made against a snapshot of the root and acknowledged with
  it. A unit still pending holds the whole rewrite back. Its own process
  (`child_spec/1`) follows the root's ready changes, recovers every
  athanor the root is behind in once started and on every tick.
  """

  @behaviour Compendium.ProjectionReconciler

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath
  alias Compendium.ProjectionReconciler
  alias Sanctum.Context

  @root "aqua"

  @doc """
  The process that follows the `aqua` root's changes for this index
  (`Compendium.ProjectionReconciler.start_link/1` with this module as its
  one projection), registered under this module's name.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    ProjectionReconciler.child_spec(
      Keyword.merge([name: __MODULE__, projections: [__MODULE__]], opts)
    )
  end

  @doc """
  Rewrite the athanor's rows from its tree, through the projection
  reconciler (`Compendium.ProjectionReconciler.reconcile/3`).

  `:claim` in `opts` is the provisioning claim the rewrite is made under,
  and then the rows are written in the same transaction that holds it
  (`Arca.AgentStorage.replace_projection/4`): a sync whose claim a
  successor took publishes nothing and answers `{:error, :claim_lost}`. A
  sync with no claim — a person editing a crew member — has none to lose.
  `{:error, :projection_unavailable}` when a unit under `aqua/` is still
  pending or three rewrites conflicted.
  """
  @spec sync(Context.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def sync(ctx, opts \\ [])

  def sync(%Context{} = ctx, opts) when is_list(opts) do
    with {:ok, %{rows: rows}} <-
           ProjectionReconciler.reconcile(ctx, __MODULE__, Keyword.take(opts, [:claim])),
         do: {:ok, rows}
  end

  @impl ProjectionReconciler
  def root, do: @root

  @impl ProjectionReconciler
  # The whole rewrite from the tree, under the snapshot `token` and the
  # claim in `opts`: a unit still pending under `aqua/` holds it back.
  # Reads the tree directly: this runs behind the barrier.
  def project(%Context{} = ctx, token, opts) do
    if Enum.all?(token.units, & &1.ready) do
      with {:ok, agents, _errors} <- AquaAgent.list(ctx),
           {:ok, rows} <- rows_for(ctx, agents),
           {:ok, replaced} <-
             Arca.AgentStorage.replace_projection(
               Context.actor(ctx),
               token,
               rows,
               Keyword.take(opts, [:claim])
             ) do
        # Told once the rows committed, so an open thread reads again
        # whether Aqua can answer (`Cyfr.Bus.agents/1`).
        actor = Context.actor(ctx)
        _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.agents(actor), Cyfr.Bus.AgentsChanged.new(actor))
        {:ok, %{rows: replaced}}
      end
    else
      {:error, :projection_unavailable}
    end
  end

  @doc """
  The athanor's rows, the soul first, then the crew by name, its Aqua
  seeded first (`Aqua.Files.Seed.ensure/1`) — once the index reflects
  every change of the tree, else `{:error, :projection_unavailable}`.
  """
  @spec list(Context.t()) :: {:ok, [map()]} | {:error, term()}
  def list(%Context{} = ctx) do
    _seeded = Aqua.Files.Seed.ensure(ctx)

    with :ok <- ProjectionReconciler.await(ctx, __MODULE__),
         {:ok, rows} <- Arca.AgentStorage.list(Context.actor(ctx)) do
      {:ok, Enum.sort_by(rows, &{&1.kind != AquaAgent.soul_type(), &1.name})}
    end
  end

  @doc """
  One read of the agent's file: keep the bytes, resolve the same bytes
  as the agent runs (`Aqua.Files.Agent.resolve/4`, a crew member
  under the soul's policy, the soul on `member` where its thread names
  one), and answer the revision and capability digests a turn
  pins.
  """
  @spec snapshot(Context.t(), String.t(), String.t() | nil) ::
          {:ok,
           %{
             agent: AquaAgent.t(),
             revision_digest: String.t(),
             capability_digest: String.t()
           }}
          | {:error, term()}
  def snapshot(%Context{} = ctx, name, member \\ nil) when is_binary(name) do
    with {:ok, bytes} <- Arca.get(Sanctum.Context.actor(ctx), AquaPath.agent_file(name)),
         {:ok, revision} <- Arca.AgentRevisions.put(Context.actor(ctx), bytes),
         {:ok, agent} <- AquaAgent.resolve(ctx, name, bytes, member),
         {:ok, capability} <- AquaAgent.capability_digest(agent) do
      {:ok, %{agent: agent, revision_digest: revision, capability_digest: capability}}
    end
  end

  defp rows_for(ctx, agents) do
    athanor_id = Context.athanor!(ctx)
    now = DateTime.utc_now()

    Enum.reduce_while(agents, {:ok, []}, fn agent, {:ok, acc} ->
      case snapshot(ctx, agent.name) do
        {:ok, snap} ->
          {:cont,
           {:ok,
            [
              %{
                id: Prima.UUID7.generate_id("agt"),
                athanor_id: athanor_id,
                name: snap.agent.name,
                kind: AquaAgent.type_of(snap.agent),
                revision_digest: snap.revision_digest,
                capability_digest: snap.capability_digest,
                brain_ref: snap.agent.brain_ref,
                program: snap.agent.program,
                disabled: snap.agent.disabled == true,
                synced_at: now
              }
              | acc
            ]}}

        {:error, reason} ->
          {:halt, {:error, {:agent_unreadable, agent.name, reason}}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end
end
