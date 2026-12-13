# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ProjectionReconciler do
  @moduledoc """
  Keeps the projections of the seeded roots in step with the units under
  them, and holds every read of them to that: a read observes the rows the
  tree derives, or `{:error, :projection_unavailable}`, never a silently
  stale index.

  A projection is the Compendium's entry registry of `entries/`, named
  by its root `"entries"`, or a module of another domain that implements
  this module's behaviour: its `root/0` and the replacement of its rows
  from a snapshot of that root (`project/3`). The Compendium names no
  such module; its owner hands it in, to the barrier and to a process of
  its own started with `projections:`.

  ## The contract it consumes

  Arca stamps every change of a unit under a seeded root with a
  generation, the root's new epoch, pending while its writer is at work
  and ready once the change is what readers see — a commit released, a
  removal's delete returned, an edit written
  (`Arca.StorageProjectionChanges`). The root's row says how far its
  projection has acknowledged. This module never reads a unit's bytes to
  learn whether it changed.

  ## The barrier

  `await/2` is what every facade read of a projection passes first: one
  consistent read of the root's epoch and the epoch its projection
  acknowledged. Equal, and the rows stand. Behind, and the read reconciles
  the root itself, in its own process, before it answers — so a read that
  follows a successful write observes that write with no notification
  delivered. A change still pending (a commit not released, a write not
  returned) older than `settle_after_ms` gets one repair attempt through
  the storage API (`Arca.Overlay.repair_unit/2`); a younger one is a
  writer still at work, and the read answers unavailable rather than race
  it. What cannot be made ready answers
  `{:error, :projection_unavailable}`; a journal that names another
  revision stays so until the unit is dropped or republished. The read
  path never sleeps.

  ## Reconciliation

  `reconcile/3` takes a snapshot of the root (`Arca.StorageProjectionChanges.snapshot/3`),
  and the projection derives the rows of the units it names from the tree
  and replaces them through the root's storage facade, which acknowledges
  them in the same transaction or refuses the whole replacement as a
  generation conflict when anything under the root changed since the
  snapshot. Three conflicts answer `{:error, :projection_unavailable}` and
  leave the old rows and the pending changes for the next reader or the
  recovery.

  The entry registry is replaced unit by unit
  (`Compendium.Registry.projection_plan/3`, `Arca.EntryStorage.replace_projection/3`),
  a unit still pending left as it is; after each acknowledged replacement
  this node's execution caches for the athanor are swept, and a change
  touching `tinctures/` is announced on the athanor's tinctures topic. A
  projection module answers a snapshot it cannot replace as it stands
  itself.

  ## The process

  Started after `Compendium.ProvisioningSupervisor` with `enabled: true`
  for the entry registry, and by each projection module's owner for its
  own (`projections:`), it attaches
  to the storage change notification (`Cyfr.Telemetry.Catalog.consumed_by(:projection)`),
  whose handler only sends to this process's registered name, and
  reconciles the athanor a ready change of one of its roots names, in the
  CYFR the change names (the event's `:instance`). For each open CYFR
  (`Cyfr.Instances.open_instances/0`) whose opening acts
  (`Arca.ControlPlane.owner/1` answers its activation) it recovers every
  athanor one of its roots is behind in once it has started (`handle_continue/2`,
  never `init/1`) and every `interval_ms`, so each opening is recovered
  within an interval of its start and none before its checks pass,
  settling first the changes whose writer is gone
  (`Arca.StorageProjectionChanges.settle_stale/3`). Each reconcile and
  each CYFR's recovery runs under a ticket of its opening
  (`Cyfr.Instances.Gate.held/2`): refused, while the CYFR closes or once
  it has, it is not run, and a later recovery finds what is still behind.
  A change of an activation that has ended is refused by Arca (`{:error,
  :instance_closed}`) and logged. It takes no job
  claim: a replacement is generation-checked, and two members replacing
  one root replace it the same. Nothing here is required for a read to
  be right — a lost notification, a crashed or absent process costs the
  next reader a reconciliation.

  `enabled`, `interval_ms` and `settle_after_ms` are fixed in a release,
  and the same for every process of this module.
  `config :cyfr, Compendium.ProjectionReconciler` is read through
  `Prima.TestSeam.value/2`, so only a build that permits test seams takes other
  values.
  """

  use GenServer
  use Prima.InstanceParticipant

  require Logger
  require Prima.TestSeam

  alias Arca.{StorageProjectionChanges, StorageProjectionRoots}
  alias Cyfr.Instances.Gate
  alias Sanctum.Context

  @entries "entries"
  @conflicts 3
  @reconciling {__MODULE__, :reconciling}

  @defaults [enabled: true, interval_ms: :timer.minutes(1), settle_after_ms: :timer.seconds(60)]

  @type root :: String.t()

  @typedoc "The entry registry by its root, or a module implementing this behaviour."
  @type projection :: String.t() | module()

  @doc "The seeded root the projection follows."
  @callback root() :: root()

  @doc """
  Derive the rows of the units `token` names (`Arca.StorageProjectionChanges.snapshot/3`)
  and replace them through the root's storage facade under it. Runs
  behind the barrier, so it reads the tree directly. `opts` are
  `reconcile/3`'s.
  """
  @callback project(Context.t(), token :: map(), keyword()) :: {:ok, map()} | {:error, term()}

  # ---------------------------------------------------------------------------
  # The barrier
  # ---------------------------------------------------------------------------

  @doc """
  Hold a read of a projection until it reflects every change of its
  root: `:ok`, or `{:error, :projection_unavailable}` when a change cannot
  be made ready or three replacements conflicted. `{:error, :no_athanor}`
  for a context with no athanor, and the store's own error when it cannot
  answer.

  Inside a reconciliation of this process the reconciliation is the
  barrier, and `:ok` is answered at once.
  """
  @spec await(Context.t(), projection()) ::
          :ok | {:error, :projection_unavailable | :no_athanor | term()}
  def await(%Context{} = ctx, projection) do
    if Process.get(@reconciling) do
      :ok
    else
      case StorageProjectionRoots.epoch(Context.actor(ctx), root(projection)) do
        {:ok, %{epoch: epoch, acknowledged_epoch: epoch}} -> :ok
        {:ok, _behind} -> reconciled(reconcile(ctx, projection))
        {:error, _} = error -> error
      end
    end
  end

  defp reconciled({:ok, %{complete: true}}), do: :ok
  defp reconciled({:ok, _pending_left}), do: {:error, :projection_unavailable}
  defp reconciled({:error, _} = error), do: error

  @doc """
  The epoch a projection has acknowledged, after the barrier: what
  a cache derived from the root records beside what it derived, and
  compares on its next read (`Prism.TinctureRegistry`). `await: false`
  reads it as it stands, for a process that must not reconcile.
  """
  @spec acknowledged_epoch(Context.t(), projection(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def acknowledged_epoch(%Context{} = ctx, projection, opts \\ []) do
    if Keyword.get(opts, :await, true), do: _ = await(ctx, projection)

    with {:ok, %{acknowledged_epoch: acknowledged}} <-
           StorageProjectionRoots.epoch(Context.actor(ctx), root(projection)),
         do: {:ok, acknowledged}
  end

  # ---------------------------------------------------------------------------
  # Reconciliation
  # ---------------------------------------------------------------------------

  @doc """
  Reconcile a projection for the context's athanor: snapshot,
  derive, replace, acknowledge — again on a generation conflict, three
  conflicts at most, then `{:error, :projection_unavailable}`.

  Options:

    * `units:` — unit keys to derive whether pending or not (a register
      of one unit, a scan of every unit).
    * `force:` — unit keys to write again even when their derivation is
      unchanged.
    * `claim:` — a provisioning claim a projection module replaces its
      rows under; `{:error, :claim_lost}` is answered, never retried.
    * `settle_after_ms:` — how old a pending change must be before it is
      given a repair attempt; the configured one by default.

  Answers `%{complete: boolean}` merged with the projection's result: the
  registry's `outcomes` by unit key and the rows it `removed`, or what a
  projection module's `project/3` answers. `complete: false` says a
  pending change was left as it was.
  """
  @spec reconcile(Context.t(), projection(), keyword()) :: {:ok, map()} | {:error, term()}
  def reconcile(%Context{} = ctx, projection, opts \\ []) when is_list(opts) do
    previous = Process.put(@reconciling, true)

    try do
      attempt(ctx, projection, opts, 0, false)
    after
      if previous, do: :ok, else: Process.delete(@reconciling)
    end
  end

  # `repair_tried?` holds the one repair attempt to one per reconciliation,
  # across the retries of a conflict.
  # A pending change that stays pending is the projection's to answer:
  # the registry replaces every unit that is ready and leaves that one, and
  # the root, unacknowledged.
  defp attempt(ctx, projection, opts, conflicts, repair_tried?) do
    actor = Context.actor(ctx)
    root = root(projection)

    with {:ok, token} <-
           StorageProjectionChanges.snapshot(actor, root, units: Keyword.get(opts, :units, [])) do
      case Enum.reject(token.units, & &1.ready) do
        [] ->
          replace(ctx, projection, token, opts, conflicts, repair_tried?)

        stuck when not repair_tried? ->
          if repair(actor, root, stuck, opts) > 0,
            do: attempt(ctx, projection, opts, conflicts, true),
            else: replace(ctx, projection, token, opts, conflicts, true)

        _stuck ->
          replace(ctx, projection, token, opts, conflicts, true)
      end
    end
  end

  defp replace(ctx, projection, token, opts, conflicts, repair_tried?) do
    root = root(projection)

    case project(ctx, projection, token, opts) do
      {:ok, result} ->
        {:ok, Map.put(result, :complete, StorageProjectionChanges.complete?(token))}

      {:error, :generation_conflict} when conflicts + 1 >= @conflicts ->
        Logger.warning(
          "[Compendium.ProjectionReconciler] #{root} of #{token.athanor_id}: " <>
            "#{@conflicts} replacements conflicted; the pending changes stay for the next read"
        )

        {:error, :projection_unavailable}

      {:error, :generation_conflict} ->
        attempt(ctx, projection, opts, conflicts + 1, repair_tried?)

      {:error, _} = error ->
        error
    end
  end

  # One repair attempt for each pending change old enough that its writer
  # is gone; a younger one is a writer still at work, never raced. Answers
  # how many were repaired.
  defp repair(actor, root, stuck, opts) do
    cutoff = DateTime.add(DateTime.utc_now(), -settle_after_ms(opts), :millisecond)

    Enum.count(stuck, fn %{unit_key: key, updated_at: at} ->
      at != nil and DateTime.compare(at, cutoff) != :gt and
        match?(
          {:ok, :repaired},
          Arca.Overlay.repair_unit(actor, Arca.Storage.UnitLocator.unit_path(root, key))
        )
    end)
  end

  defp project(ctx, @entries, token, opts) do
    with {:ok, plan} <- Compendium.Registry.projection_plan(ctx, token, opts),
         {:ok, %{deleted: removed}} <-
           Arca.EntryStorage.replace_projection(Context.actor(ctx), token, %{
             put: plan.put,
             delete: plan.delete
           }) do
      Compendium.Registry.projected(ctx, plan)
      if tinctures?(token, plan), do: announce_tinctures(ctx)
      {:ok, %{outcomes: plan.outcomes, removed: removed}}
    end
  end

  defp project(ctx, projection, token, opts) when is_atom(projection),
    do: projection.project(ctx, token, opts)

  defp root(@entries), do: @entries
  defp root(projection) when is_atom(projection), do: projection.root()

  # A replacement that named a tincture's unit, or wrote or removed one's
  # row, is what the console's tincture cache follows.
  defp tinctures?(token, plan) do
    Enum.any?(token.units, &(&1.pending and tincture_key?(&1.unit_key))) or
      Enum.any?(plan.changed, &tincture_key?/1)
  end

  # A unit key is a version directory under the root,
  # `{publisher}/{kind}/{name}/{version}` (`Prima.EntryPath`).
  defp tincture_key?(key), do: match?([_publisher, "t" | _], String.split(key, "/"))

  # After the replacement committed: the console's tincture cache re-reads.
  defp announce_tinctures(%Context{} = ctx) do
    actor = Context.actor(ctx)
    Cyfr.Bus.broadcast(actor, Cyfr.Bus.tinctures(actor), Cyfr.Bus.Tinctures.new(actor, :changed))
  end

  defp settle_after_ms(opts),
    do: Keyword.get_lazy(opts, :settle_after_ms, fn -> config()[:settle_after_ms] end)

  # The defaults above are the shipped settings: only `config/test.exs`
  # names this module, to turn the process off.
  defp config,
    do:
      Keyword.merge(
        @defaults,
        Prima.TestSeam.value([], fn -> Application.get_env(:cyfr, __MODULE__, []) end)
      )

  # ---------------------------------------------------------------------------
  # The process
  # ---------------------------------------------------------------------------

  @doc false
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Start the reconciler. Options override the configuration: `name:`
  (default this module), `projections:` (default the entry registry
  alone), `enabled:`, `interval_ms:`, `settle_after_ms:`.
  A reconciler that is not enabled starts, attaches nothing and ticks
  nothing.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @impl true
  def init(opts) do
    config = Keyword.merge(config(), opts)

    state = %{
      name: Keyword.fetch!(config, :name),
      projections: Map.new(Keyword.get(config, :projections, [@entries]), &{root(&1), &1}),
      enabled: Keyword.fetch!(config, :enabled) == true,
      interval_ms: Keyword.fetch!(config, :interval_ms),
      settle_after_ms: Keyword.fetch!(config, :settle_after_ms)
    }

    if state.enabled do
      # Handlers are the node's, not this process's: detached when it
      # stops, and replaced when it starts again.
      Process.flag(:trap_exit, true)
      attach(state.name)
      {:ok, state, {:continue, :recover}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:recover, state) do
    recover(state)
    {:noreply, schedule(state)}
  end

  @impl true
  def handle_info(:tick, state) do
    recover(state)
    {:noreply, schedule(state)}
  end

  def handle_info(
        {:projection_changed, %Prima.Instance{} = instance, athanor_id, root, true},
        %{projections: projections} = state
      )
      when is_map_key(projections, root) do
    Gate.held(instance, fn ->
      guarded("#{root} of #{athanor_id}", fn ->
        reconcile(athanor(instance, athanor_id), Map.fetch!(projections, root))
      end)
    end)

    {:noreply, state}
  end

  # A ready change of a root another process follows.
  def handle_info({:projection_changed, _instance, _athanor_id, _root, true}, state),
    do: {:noreply, state}

  # A change not yet ready is reconciled when it is marked ready.
  def handle_info({:projection_changed, _instance, _athanor_id, _root, false}, state),
    do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %{enabled: true, name: name}), do: detach(name)
  def terminate(_reason, _state), do: :ok

  @doc false
  # The notification's handler: a send to the registered name, and no
  # database. Runs in the process that committed the change.
  def handle_event(
        _event,
        %{epoch: _},
        %{
          instance: %Prima.Instance{} = instance,
          athanor_id: athanor_id,
          root: root,
          ready: ready
        },
        %{name: name}
      ) do
    case Process.whereis(name) do
      nil -> :ok
      pid -> send(pid, {:projection_changed, instance, athanor_id, root, ready})
    end

    :ok
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  # Attach the handler for the reconciler registered as `name` to exactly
  # the catalog's `:projection` roster, replacing any earlier attach of it.
  @spec attach(atom()) :: :ok | {:error, term()}
  defp attach(name) do
    detach(name)

    case :telemetry.attach_many(
           handler_id(name),
           Cyfr.Telemetry.Catalog.consumed_by(:projection),
           &__MODULE__.handle_event/4,
           %{name: name}
         ) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.error(
          "[Compendium.ProjectionReconciler] could not attach: #{inspect(reason)} — " <>
            "projections follow reads and the periodic recovery alone on this node"
        )

        error
    end
  end

  @spec detach(atom()) :: :ok
  defp detach(name) do
    _ = :telemetry.detach(handler_id(name))
    :ok
  end

  @spec handler_id(atom()) :: {module(), atom()}
  defp handler_id(name), do: {__MODULE__, name}

  defp schedule(state) do
    Process.send_after(self(), :tick, state.interval_ms)
    state
  end

  # Each open CYFR whose opening acts: an opening not yet declared open, or
  # one whose lease is lost, is passed over until a later tick.
  defp recover(state) do
    for %Prima.Instance{activation: activation} = instance <- Cyfr.Instances.open_instances(),
        Arca.ControlPlane.owner(instance) == {:ok, activation},
        do: Gate.held(instance, fn -> recover(state, instance) end)

    :ok
  end

  # Every athanor a root of this process is behind in: the writers gone are
  # settled, then the root is reconciled. One athanor's failure is logged and the walk
  # goes on.
  defp recover(state, instance) do
    # The one read across athanors (`Cyfr.Boundaries.system_responsibilities/0`).
    case Arca.StorageProjectionChanges.pending_athanors(Prima.Actor.system(instance)) do
      {:ok, athanors} ->
        for athanor_id <- athanors, {root, projection} <- state.projections do
          ctx = athanor(instance, athanor_id)

          guarded("#{root} of #{athanor_id}", fn ->
            _ =
              StorageProjectionChanges.settle_stale(Context.actor(ctx), root,
                settle_after_ms: state.settle_after_ms
              )

            reconcile(ctx, projection, settle_after_ms: state.settle_after_ms)
          end)
        end

        :ok

      {:error, reason} ->
        Logger.warning(
          "[Compendium.ProjectionReconciler] pending athanors could not be read: #{inspect(reason)}"
        )
    end
  end

  defp guarded(what, fun) do
    case fun.() do
      {:error, reason} ->
        Logger.info(
          "[Compendium.ProjectionReconciler] #{what} not reconciled: #{inspect(reason)}"
        )

      _reconciled ->
        :ok
    end
  rescue
    e ->
      Logger.error(
        "[Compendium.ProjectionReconciler] #{what} raised: " <>
          Prima.LogFilter.format_exception(:error, e, __STACKTRACE__)
      )
  end

  # The server's own context inside one athanor of `instance`, reading its tree.
  defp athanor(instance, athanor_id) do
    Sanctum.Context.internal(instance,
      via: :system,
      user_id: "_projection",
      athanor_id: athanor_id,
      scope: :athanor,
      permissions: [:storage_read]
    )
  end
end
