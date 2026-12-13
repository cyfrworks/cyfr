# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.Reconciler do
  @moduledoc """
  Makes vault mutations and archives bite immediately for connections and
  programs.

  A connection's process caches resolved header credentials for its
  lifetime, an MCP program's process the entries its env names,
  and the backends service holds a program's resolved env for its
  lease, so a rotate, rebind, revoke, delete or rename of a referenced
  entry would otherwise keep flowing until a restart. This listener watches the global
  vault signal and acts on the names it carries — a signal that names no
  entry matches every template:

    1. in memory first, the backends controller releases every live program
       owner of the athanor whose env templates reference a changed name
       (`Opus.Programs.release_referencing/2`), which needs no store;
    2. then the tenant's connections whose header templates and programs
       whose env templates reference one (`Prima.VaultRef.names/1`) have
       their processes stopped (`Opus.ToolServers.ServerSupervisor.stop/3`,
       `Opus.Programs.Mcp.stop/3`) — which ends their calls in flight and
       releases their programs — and their epochs raised, so no grant
       issued before the change is honoured again; the tenant caches are
       dropped. The next call re-resolves fresh, or fails closed if the
       credential is gone.

  Raising an epoch is a host-owned write: `Arca.ConnectionStorage.bump_epoch/3`
  and `Arca.ProgramStorage.bump_epoch/3` read the row and publishes the raise under this BEAM's live
  ownership of its slot and the revision it read
  (`Arca.FencedPublication`). A raise racing another write to the row —
  a second rotation's reconcile, an edit — is refused `:stale` and the
  reconcile is retried whole, reading the rows again; a BEAM that lost
  its slot writes nothing and leaves the reconcile pending for whichever
  BEAM holds one.

  A rename belongs in that set even though it touches no material: header
  templates reference an entry by NAME and resolve at request time, so moving
  a name between entries changes what a live server sends.

  An archived athanor (`Cyfr.Bus.athanor_archived_global/0`) has every one
  of its connections' and MCP programs' processes stopped, and keeps every
  kept home: an archive can be undone, and the person who comes back
  finds their programs signed in.

  A kept home goes with its program row, whose id is the home's. The
  periodic sweep asks the backends service which kept homes it holds,
  each with the athanor whose disk holds it (`Opus.Programs.homes/0`), and
  retires every one that no kept program row holds any more
  (`Opus.Programs.orphaned_homes/2`) under that athanor, so a deletion
  whose word was lost delays a home's retirement by a sweep and never
  loses it, and a store that cannot answer retires nothing. The box's homes are the machine's,
  each naming its CYFR (`Prima.Instance.Wire`): each open CYFR judges its
  own, so one CYFR's sweep never retires a home another CYFR's row keeps.

  Each CYFR is reconciled apart. A signal acts under the CYFR its message
  names (`Cyfr.Bus` sets it), a pending reconcile is its CYFR's activation's
  and is dropped once that opening ends, and the sweep walks every open
  CYFR (`Cyfr.Instances.open_instances/0`). The reconciler hears the host's
  `instances` topic and holds each open CYFR's vault and archive topics
  while it is open. A reconcile, a home's retirement and each CYFR's part of the sweep run under a ticket of the CYFR's
  opening (`Cyfr.Instances.Gate.held/2`): refused, while the CYFR closes
  or once it has, a reconcile stays pending and the rest waits for a
  later sweep.

  Reconcile failures are **not** swallowed: a raise or transient storage error
  emits `[:cyfr, :opus, :tool_servers, :reconcile_failed]` telemetry and is
  retried (fast retries, then a periodic sweep), because dropping one would
  leave a revoked credential flowing until the server process restarts.

  A signal can also be lost — delivered to a BEAM that was restarting,
  or dropped by the PubSub itself. The periodic sweep therefore also walks
  every live connection's and MCP program's process on this BEAM
  (`Opus.ToolServers.ServerSupervisor.live/1`, `Opus.Programs.Mcp.live/1`),
  rereads the revision tokens of the entries it resolved against
  (`Opus.ToolServers.Server.vault_revisions/1`,
  `Opus.Programs.Mcp.vault_revisions/1`, `Sanctum.VaultReader.revisions/3`:
  the payload revision and the binding digest) and restarts, as above, any whose token moved — a rotation or a
  rebind — or whose entry is no longer active. A lost signal of any
  relevant verb costs at most one sweep interval.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger
  require Prima.TestSeam

  alias Cyfr.Bus.{AthanorArchived, InstanceEvent, VaultEntryChanged}
  alias Cyfr.Instances.Gate

  @relevant_verbs [:rotate, :rebind, :revoke, :delete, :rename]

  # A reconcile that raises or hits a transient storage error is retried
  # instead of being dropped: a swallowed failure leaves a revoked credential
  # flowing until the server process restarts. Fast retries cover blips; the
  # periodic sweep drains anything still failing so a longer outage recovers.
  @max_fast_retries 5
  @retry_backoff_ms 2_000
  @sweep_interval_ms :timer.minutes(5)

  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :tool_server_reconciler_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      :ignore
    end
  end

  @impl GenServer
  def init(_opts) do
    # The host's topic first, then the CYFRs already open: one that opens
    # between the two is heard twice, and a subscription is held once.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    Enum.each(Cyfr.Instances.open_instances(), &hear/1)
    schedule_sweep()
    {:ok, %{pending: %{}}}
  end

  @impl GenServer
  def handle_info(%InstanceEvent{kind: :opened, instance: instance}, state) do
    hear(instance)
    {:noreply, state}
  end

  def handle_info(%InstanceEvent{kind: :closed, instance: instance}, state),
    do: {:noreply, forget(instance, state)}

  def handle_info(%InstanceEvent{}, state), do: {:noreply, state}

  def handle_info(%VaultEntryChanged{kind: verb, instance: %Prima.Instance{}} = changed, state)
      when verb in @relevant_verbs do
    meta = %{name: changed.name, old_name: changed.old_name}
    key = {changed.instance, changed.athanor_id, changed.entry_id}
    {:noreply, attempt(state, key, meta, 0)}
  end

  # A vault change with a verb we don't reconcile (e.g. :create) — expected;
  # ignore without the catch-all's warning.
  def handle_info(%VaultEntryChanged{}, state), do: {:noreply, state}

  def handle_info(%AthanorArchived{instance: %Prima.Instance{} = instance} = archived, state) do
    Opus.ToolServers.ServerSupervisor.stop_athanor(instance, archived.athanor_id)
    Opus.Programs.Mcp.stop_athanor(instance, archived.athanor_id)

    Opus.ToolServers.Proxy.invalidate_external_tools_cache(
      Sanctum.Context.internal(instance,
        via: :system,
        athanor_id: archived.athanor_id,
        scope: :athanor
      )
    )

    {:noreply, state}
  end

  def handle_info({:retry, key, meta, attempt_no}, state) do
    {:noreply, attempt(state, key, meta, attempt_no)}
  end

  def handle_info(:sweep, state) do
    # Re-run every reconcile still pending (received but not yet succeeded), on
    # the slow cadence, so a persistent failure eventually resolves.
    state =
      Enum.reduce(state.pending, state, fn {key, %{meta: meta}}, acc ->
        attempt(acc, key, meta, 0)
      end)

    # Then catch what no signal said: a live server whose vault revisions
    # moved under it, in each open CYFR that acts.
    for instance <- Cyfr.Instances.open_instances(),
        do: while_acting(instance, fn -> sweep_revisions(instance) end)

    # And the kept homes the box holds that no program row keeps any more.
    _ = sweep_homes()

    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  # A CYFR's vault and archive topics, held while it is open. Until each
  # CYFR's topics carry its id (S2c), with two CYFRs open one's close drops
  # the other's subscription; the sweep still finds what that loses.
  defp hear(instance) do
    :ok = Cyfr.Bus.subscribe_global(instance, Cyfr.Bus.vault_changed_global())
    :ok = Cyfr.Bus.subscribe_global(instance, Cyfr.Bus.athanor_archived_global())
  end

  # A closed CYFR's pending reconciles end with its opening: the next
  # opening's own sweep finds what is still owed.
  defp forget(instance, state) do
    Cyfr.Bus.unsubscribe_global(instance, Cyfr.Bus.vault_changed_global())
    Cyfr.Bus.unsubscribe_global(instance, Cyfr.Bus.athanor_archived_global())

    pending =
      Map.reject(state.pending, fn {{pending, _athanor, _entry}, _} ->
        Prima.Instance.same?(pending, instance)
      end)

    %{state | pending: pending}
  end

  # Each retire waits on the backends service, so they run in a task of
  # their own; the programs controller keeps an unacknowledged one and sends
  # it again until it lands.
  defp retire_homes(_instance, _athanor_id, []), do: :ok

  defp retire_homes(instance, athanor_id, home_ids) do
    {:ok, _task} =
      Task.Supervisor.start_child(Opus.ToolServers.TaskSupervisor, fn ->
        Gate.held(instance, fn ->
          for home_id <- home_ids, do: Opus.Programs.home(instance, athanor_id, home_id, :retire)
        end)
      end)

    :ok
  end

  # A reconcile stops server processes and raises epochs, which is work an
  # opening admits, so it runs only while its CYFR's opening acts
  # (`Arca.ControlPlane.owner/1`: it holds the lease and has passed its
  # checks) and is asked on every attempt rather than once: an opening
  # that loses the lease mid-retry, or one still before its checks, stops
  # here. A pending reconcile of an ended activation is dropped: its
  # CYFR's next opening is another activation, whose sweep reads afresh.
  defp attempt(state, {instance, athanor_id, entry_id} = key, meta, attempt_no) do
    case while_acting(instance, fn -> reconcile(instance, athanor_id, entry_id, meta) end) do
      :ended ->
        %{state | pending: Map.delete(state.pending, key)}

      # Kept pending: the next sweep asks again.
      :not_owner ->
        %{state | pending: Map.put(state.pending, key, %{attempts: attempt_no, meta: meta})}

      :ok ->
        %{state | pending: Map.delete(state.pending, key)}

      {:error, reason} ->
        :telemetry.execute(
          [:cyfr, :opus, :tool_servers, :reconcile_failed],
          %{count: 1},
          # As data: `Arca.AuditHandler` redacts this metadata by key, and
          # key-based redaction cannot see inside a flattened string.
          %{athanor_id: athanor_id, entry_id: entry_id, reason: reason}
        )

        if attempt_no < @max_fast_retries do
          Process.send_after(self(), {:retry, key, meta, attempt_no + 1}, @retry_backoff_ms)
        else
          Logger.warning(
            "[Opus.ToolServers.Reconciler] reconcile of #{entry_id} still failing after " <>
              "#{attempt_no} retries; will retry on the next sweep"
          )
        end

        %{state | pending: Map.put(state.pending, key, %{attempts: attempt_no + 1, meta: meta})}
    end
  end

  # `:ended` when the activation is no longer its CYFR's live opening;
  # `:not_owner` while it is but does not act (its lease lost, or before
  # its checks), or its gate refuses `fun` a ticket.
  defp while_acting(%Prima.Instance{activation: activation} = instance, fun) do
    case Arca.ControlPlane.owner(instance) do
      {:ok, ^activation} ->
        case Gate.held(instance, fun) do
          {:ok, result} -> result
          {:error, _closing_or_closed} -> :not_owner
        end

      _none ->
        if Cyfr.Instances.live?(instance), do: :not_owner, else: :ended
    end
  end

  @spec reconcile(Prima.Instance.t(), String.t(), String.t(), map()) ::
          :ok | :not_owner | {:error, term()}
  defp reconcile(instance, athanor_id, entry_id, meta) do
    ctx =
      Sanctum.Context.internal(instance, via: :system, athanor_id: athanor_id, scope: :athanor)

    names = changed_names(meta)

    _released = Opus.Programs.release_referencing(instance, athanor_id, names)

    with {:ok, rows} <- rows(ctx) do
      rows
      |> Enum.filter(&references?(&1, names))
      |> stop_servers(athanor_id, entry_id, ctx)
    end
  rescue
    error ->
      {:error, Prima.LogFilter.exception_message(error)}
  end

  # The names a live template may spell for the changed entry: its name and,
  # on a rename, the one it vacated. A signal naming none matches every
  # template.
  defp changed_names(meta) do
    case Enum.filter([meta[:name], meta[:old_name]], &is_binary/1) do
      [] -> :any
      names -> names
    end
  end

  # The athanor's rows of both tables, each tagged with its kind: a name is
  # held once across them.
  defp rows(ctx) do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, connections} <- Arca.ConnectionStorage.list(actor),
         {:ok, programs} <- Arca.ProgramStorage.list(actor) do
      {:ok, Enum.map(connections, &{:connection, &1}) ++ Enum.map(programs, &{:program, &1})}
    end
  end

  # A row whose epoch could not be raised is retried whole: stopping a
  # process and raising an epoch again are both harmless.
  defp stop_servers(affected, athanor_id, entry_id, ctx) do
    results =
      Enum.map(affected, fn {kind, server} ->
        Logger.info(
          "[Opus.ToolServers.Reconciler] restarting '#{server.name}' — " <>
            "a referenced vault entry changed"
        )

        stop(kind, ctx.instance, server.name, athanor_id)
        bumped = bump_epoch(kind, Sanctum.Context.actor(ctx), server.id)

        # Reconciled once the raise landed, or once the row is gone; a
        # refused raise is retried, not reported done.
        if match?({:ok, _}, bumped) or bumped == {:error, :not_found} do
          :telemetry.execute(
            [:cyfr, :opus, :tool_servers, :reconciled],
            %{count: 1},
            %{server: server.name, athanor_id: athanor_id, entry_id: entry_id}
          )
        end

        bumped
      end)

    if affected != [], do: Opus.ToolServers.Proxy.invalidate_external_tools_cache(ctx)

    # A slot lost mid-reconcile is not a failure to report: the reconcile
    # stays pending, and a BEAM that holds its slot does it.
    cond do
      {:error, :not_owner} in results ->
        :not_owner

      refused = Enum.find(results, &match?({:error, reason} when reason != :not_found, &1)) ->
        refused

      true ->
        :ok
    end
  end

  defp stop(:connection, instance, name, athanor_id),
    do: Opus.ToolServers.ServerSupervisor.stop(instance, name, athanor_id)

  defp stop(:program, instance, name, athanor_id),
    do: Opus.Programs.Mcp.stop(instance, name, athanor_id)

  defp bump_epoch(:connection, actor, id), do: Arca.ConnectionStorage.bump_epoch(actor, id)
  defp bump_epoch(:program, actor, id), do: Arca.ProgramStorage.bump_epoch(actor, id)

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)

  # Each open CYFR that acts judges the kept homes the box holds whose id
  # and athanor both name it: one whose row in its file is gone or no longer
  # keeps a home is retired under the athanor the box names, whose disk
  # holds it. A home whose id or athanor names another CYFR, open or
  # closed, or names none, is no CYFR's to judge here. A box or store that
  # cannot answer, or a CYFR that does not act, retires nothing this sweep.
  @doc false
  @spec sweep_homes() :: :ok
  def sweep_homes do
    with {:ok, [_ | _] = homes} <- Opus.Programs.homes() do
      for instance <- Cyfr.Instances.open_instances(),
          do: while_acting(instance, fn -> sweep_homes(instance, homes) end)
    end

    :ok
  end

  defp sweep_homes(instance, homes) do
    with own when map_size(own) > 0 <- own_homes(instance, homes),
         {:ok, orphans} <- Opus.Programs.orphaned_homes(instance, Map.keys(own)) do
      own
      |> Map.take(orphans)
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.each(fn {athanor, ids} -> retire_homes(instance, athanor, ids) end)
    end
  end

  # The box lists every kept home on the machine as Locus holds it, its id
  # and its athanor each naming its CYFR (`Prima.Instance.Wire`):
  # `instance` judges its own, by their local ids, under their local
  # athanors, and none whose id or athanor is another's.
  defp own_homes(%Prima.Instance{id: id}, homes),
    do:
      Map.new(
        for %{home_id: home, athanor: athanor} <- homes,
            {:ok, {^id, local}} <- [Prima.Instance.Wire.decode_home(home)],
            {:ok, {^id, athanor_id}} <- [Prima.Instance.Wire.decode(athanor)],
            do: {local, athanor_id}
      )

  # The revision pass over `instance`'s connections and MCP programs, one
  # athanor at a time. A process that is not connected resolved nothing
  # and is skipped; an athanor whose revisions or rows cannot be read is
  # left for the next pass, counted.
  @spec sweep_revisions(Prima.Instance.t()) :: :ok
  defp sweep_revisions(instance) do
    connections =
      for {name, athanor_id, pid} <- Opus.ToolServers.ServerSupervisor.live(instance),
          do: {name, athanor_id, Opus.ToolServers.Server.vault_revisions(pid)}

    programs =
      for {name, athanor_id, pid} <- Opus.Programs.Mcp.live(instance),
          do: {name, athanor_id, Opus.Programs.Mcp.vault_revisions(pid)}

    (connections ++ programs)
    |> Enum.flat_map(fn
      {name, athanor_id, {:ok, recorded}} when map_size(recorded) > 0 ->
        [{athanor_id, name, recorded}]

      _ ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.each(fn {athanor_id, held} -> sweep_athanor(instance, athanor_id, held) end)
  end

  defp sweep_athanor(instance, athanor_id, held) do
    names = held |> Enum.flat_map(fn {_athanor, _name, recorded} -> Map.keys(recorded) end)

    with {:ok, current} <- Sanctum.VaultReader.revisions(instance, athanor_id, Enum.uniq(names)),
         [_ | _] = moved <- moved(held, current) do
      ctx =
        Sanctum.Context.internal(instance, via: :system, athanor_id: athanor_id, scope: :athanor)

      moved_names = moved |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()
      _released = Opus.Programs.release_referencing(instance, athanor_id, moved_names)

      with {:ok, rows} <- rows(ctx) do
        server_names = MapSet.new(moved, &elem(&1, 0))

        affected =
          Enum.filter(rows, fn {_kind, row} -> MapSet.member?(server_names, row.name) end)

        stop_servers(affected, athanor_id, nil, ctx)
      end
    end
    |> case do
      {:error, reason} ->
        :telemetry.execute(
          [:cyfr, :opus, :tool_servers, :reconcile_failed],
          %{count: 1},
          %{athanor_id: athanor_id, entry_id: nil, reason: reason}
        )

      _ ->
        :ok
    end
  rescue
    error ->
      :telemetry.execute(
        [:cyfr, :opus, :tool_servers, :reconcile_failed],
        %{count: 1},
        %{athanor_id: athanor_id, entry_id: nil, reason: Prima.LogFilter.exception_message(error)}
      )
  end

  # Each live server with the names whose revision token is no longer the
  # one it resolved against: rotated, rebound, or no longer active.
  defp moved(held, current) do
    for {_athanor, name, recorded} <- held,
        stale = for({entry, rev} <- recorded, Map.get(current, entry) != rev, do: entry),
        stale != [],
        do: {name, stale}
  end

  # The entries a connection's headers or a program's env name.
  defp references?({kind, row}, names) do
    templates = if kind == :connection, do: row.headers, else: row.env
    referenced = Prima.VaultRef.names(templates || %{})

    case names do
      :any -> referenced != []
      names -> Enum.any?(referenced, &(&1 in names))
    end
  end
end
