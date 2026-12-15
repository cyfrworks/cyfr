# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Status do
  @moduledoc """
  How an athanor's CYFR stands (`Cyfr.Bus.SystemStatus`), read for the
  stream `system.changes` (`Aqua.Providers.Status`), and the watch that
  tells it on the athanor's `Cyfr.Bus.system/1` when it moves.

  `read/1` reads every field from its one source, under the context it
  is handed; a source that does not answer leaves its fields nil:

  | field | source |
  |---|---|
  | `health` | `low_storage` while the storage reserve is spent (`Arca.StorageReserve.depleted?/1`); otherwise the gate's own `system.status`, `ok` when it answers `ok` and `degraded` for any other answer |
  | `storage_used` | the athanor's stored bytes (`Arca.Usage.athanor_bytes/1`) |
  | `storage_cap` | the athanor storage cap (`Sanctum.Tenancy.Caps.get/1`), nil when off |
  | `model_connected`, `crew_ready`, `crew_total` | the brains (`Aqua.Crew.brains/1`) |
  | `version` | `Prima.Version.current/0` |
  | `update_available` | the release channel (`Cyfr.ReleaseChannel.update_available/0`) |

  ## The watch

  One process per server, holding the athanors whose status a refresh
  read (`watch/2`), each by its CYFR's id and its own, so two CYFRs'
  athanors of one id are watched apart: for each, the latest opening
  context, an expiry the
  stream's deadline bound after that opening, and the status last told.
  It hears the athanor's vault entries, its entries and its agents, which
  move a brain's readiness (choosing what Aqua runs on rewrites the
  agents), each settling only the athanor of the CYFR the message names,
  and reads the status again a second after a burst of them settles; it
  reads every watched athanor's status again on a
  minute's tick, after the kept context is established again
  (`Sanctum.Tenancy.revalidate/1`): a context that no longer stands, or
  an expired opening, drops the athanor. A watch belongs to one opening
  of its CYFR, and a watch is taken only of a live opening
  (`Cyfr.Instances.live?/1`): a refresh of a closed opening installs
  nothing and evicts nothing, and a refresh from the CYFR's next opening
  replaces the watch of the one before. A watch ends where a read would
  start (a tick, a settled burst) once its opening is no longer live, so
  a closed or removed CYFR is read no more, and a watch that ends takes
  the read under way for it along. A status that differs from the
  one last told is published, and only then. A read runs on
  `Aqua.TaskSupervisor` and is abandoned after a few seconds, and a read
  that fails publishes nothing, so the watch outlives every read.

  Options: `:enabled`, false for a watch that starts nothing (the
  suite's, `:status_watch_enabled`: under the test sandbox a tick would
  read on another test's connection, so the suite starts its own); and
  `:bound_ms`, the expiry after an opening, the stream's deadline bound
  by default.
  """

  use GenServer

  require Logger

  alias Cyfr.Bus.{AgentsChanged, Entries, SystemStatus, VaultEntry}
  alias Sanctum.Context

  @tick_ms 60_000
  @settle_ms 1_000
  @read_ms 5_000

  @doc "How the context's athanor stands, each field from its source (the moduledoc's)."
  @spec read(Context.t()) :: SystemStatus.t()
  def read(%Context{} = ctx) do
    began = DateTime.utc_now()

    brains =
      case Aqua.Crew.brains(ctx) do
        {:ok, brains} -> brains
        {:error, _unread} -> %{}
      end

    SystemStatus.new(Context.actor(ctx), :changed, %{
      health: health(ctx),
      storage_used: answered(Arca.Usage.athanor_bytes(Context.actor(ctx))),
      storage_cap: answered(Sanctum.Tenancy.Caps.get(ctx.instance, :athanor_storage_bytes)),
      model_connected: brains[:model_connected],
      crew_ready: brains[:crew_ready],
      crew_total: brains[:crew_total],
      version: Prima.Version.current(),
      update_available: Cyfr.ReleaseChannel.update_available(),
      at: began
    })
  end

  @doc """
  Watch the context's athanor from now: keep `ctx` as its latest opening
  and `status` as what was last told of it. A status that differs from the
  one already told is published, so the subscribers that opened earlier
  hear it too. Answers at once.
  """
  @spec watch(Context.t(), SystemStatus.t()) :: :ok
  def watch(%Context{} = ctx, %SystemStatus{} = status),
    do: GenServer.cast(__MODULE__, {:watch, ctx, status})

  defp health(ctx) do
    if Arca.StorageReserve.depleted?(ctx.instance) do
      "low_storage"
    else
      case Aqua.Ops.call_tool("system", ctx, %{"action" => "status"}) do
        {:ok, %{status: "ok"}} -> "ok"
        {:ok, _answered} -> "degraded"
        {:error, _unanswered} -> nil
      end
    end
  end

  defp answered({:ok, value}), do: value
  defp answered({:error, _unread}), do: nil

  # ---------------------------------------------------------------------------
  # The watch
  # ---------------------------------------------------------------------------

  @doc false
  def start_link(opts \\ []) do
    if Keyword.get(opts, :enabled, true),
      do: GenServer.start_link(__MODULE__, opts, name: __MODULE__),
      else: :ignore
  end

  @impl true
  def init(opts) do
    [%Prima.Provider.Stream{deadline_bound: bound}] = Aqua.Providers.Status.streams()

    {:ok,
     %{
       bound_ms: Keyword.get(opts, :bound_ms, bound * 1_000),
       watched: %{},
       reading: %{},
       settling: MapSet.new(),
       tick: Process.send_after(self(), :tick, @tick_ms)
     }}
  end

  @impl true
  def handle_cast({:watch, %Context{} = ctx, status}, state) do
    if Cyfr.Instances.live?(ctx.instance),
      do: {:noreply, take(state, ctx, status)},
      else: {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.cancel_timer(state.tick)
    now = now()

    state =
      Enum.reduce(state.watched, state, fn {id, entry}, state ->
        if now >= entry.expires, do: drop(state, id), else: start_read(state, id)
      end)

    {:noreply, %{state | tick: Process.send_after(self(), :tick, @tick_ms)}}
  end

  def handle_info(%VaultEntry{instance: %Prima.Instance{} = instance, athanor_id: id}, state),
    do: {:noreply, settle(state, watched(instance, id))}

  def handle_info(%Entries{instance: %Prima.Instance{} = instance, athanor_id: id}, state),
    do: {:noreply, settle(state, watched(instance, id))}

  def handle_info(%AgentsChanged{instance: %Prima.Instance{} = instance, athanor_id: id}, state),
    do: {:noreply, settle(state, watched(instance, id))}

  def handle_info({:settled, id}, state) do
    state = %{state | settling: MapSet.delete(state.settling, id)}

    cond do
      not Map.has_key?(state.watched, id) -> {:noreply, state}
      Map.has_key?(state.reading, id) -> {:noreply, settle(state, id)}
      true -> {:noreply, start_read(state, id)}
    end
  end

  def handle_info({ref, answer}, state) when is_reference(ref) do
    case reading(state, ref) do
      {:ok, id, timer} ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(timer)
        {:noreply, read_done(%{state | reading: Map.delete(state.reading, id)}, id, answer)}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case reading(state, ref) do
      {:ok, id, timer} ->
        Process.cancel_timer(timer)
        {:noreply, %{state | reading: Map.delete(state.reading, id)}}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:abandon, ref}, state) do
    case reading(state, ref) do
      {:ok, id, _timer} ->
        {_cyfr, athanor_id} = id

        Logger.info(
          "[Aqua.Status] a status read of #{athanor_id} outran #{@read_ms} ms and was abandoned"
        )

        {:noreply, abandon(state, id)}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # What the watch keeps an athanor by: its CYFR's id beside its own.
  defp watched(%Prima.Instance{id: cyfr}, athanor_id), do: {cyfr, athanor_id}

  # The watch of a live opening's athanor taken: a watch kept from another
  # opening of the CYFR, which is no longer live, ends, and this one starts.
  defp take(state, ctx, status) do
    id = watched(ctx.instance, ctx.athanor_id)
    expires = now() + state.bound_ms

    state =
      case state.watched do
        %{^id => %{ctx: kept}} ->
          if Prima.Instance.same?(kept.instance, ctx.instance), do: state, else: drop(state, id)

        _none ->
          state
      end

    watched =
      case state.watched do
        %{^id => entry} ->
          told = if same?(status, entry.told), do: entry.told, else: publish(ctx, status)
          %{entry | ctx: ctx, expires: expires, told: told}

        _new ->
          actor = Context.actor(ctx)
          :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.vault_entries(actor))
          :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
          :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.agents(actor))
          %{ctx: ctx, expires: expires, told: status}
      end

    put_in(state.watched[id], watched)
  end

  # A burst of changes is read once, a second after its first message.
  defp settle(state, id) do
    if Map.has_key?(state.watched, id) and not MapSet.member?(state.settling, id) do
      Process.send_after(self(), {:settled, id}, @settle_ms)
      %{state | settling: MapSet.put(state.settling, id)}
    else
      state
    end
  end

  # One read at a time per athanor: a tick that finds one running leaves
  # it be, and a settled burst waits for it. An opening no longer live is
  # read no more: its watch ends here, with any read under way for it.
  defp start_read(state, id) do
    ctx = state.watched[id].ctx

    cond do
      not Cyfr.Instances.live?(ctx.instance) ->
        drop(state, id)

      Map.has_key?(state.reading, id) ->
        state

      true ->
        task = Task.Supervisor.async_nolink(Aqua.TaskSupervisor, fn -> reread(ctx) end)
        timer = Process.send_after(self(), {:abandon, task.ref}, @read_ms)
        put_in(state.reading[id], %{task: {task.pid, task.ref}, timer: timer})
    end
  end

  # The read under way for `id` ended unheard: its answer, already sent
  # or not, reaches no watch.
  defp abandon(state, id) do
    case state.reading do
      %{^id => %{task: {pid, ref}, timer: timer}} ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(timer)
        _ = Task.Supervisor.terminate_child(Aqua.TaskSupervisor, pid)
        %{state | reading: Map.delete(state.reading, id)}

      _none ->
        state
    end
  end

  # The kept context established again before it reads: one that no
  # longer stands in its athanor drops it, and a store that cannot say
  # reads nothing this round.
  defp reread(%Context{athanor_id: id} = ctx) do
    # Revalidated in its own CYFR: `Sanctum.Tenancy.revalidate/1` reads the
    # context's instance, so the athanor it answers is that CYFR's.
    case Sanctum.Tenancy.revalidate(ctx) do
      {:ok, %Context{authenticated: true, athanor_id: ^id} = current} -> {:read, read(current)}
      {:ok, _fallen} -> :fallen
      {:error, :unavailable} -> :unread
    end
  end

  defp read_done(state, id, {:read, status}) do
    case state.watched do
      %{^id => %{told: told} = entry} ->
        if same?(status, told),
          do: state,
          else: put_in(state.watched[id].told, publish(entry.ctx, status))

      _dropped ->
        state
    end
  end

  defp read_done(state, id, :fallen), do: drop(state, id)
  defp read_done(state, _id, _unread), do: state

  # Two statuses say the same when every field but the delivery stamp
  # agrees: a read stamps the time it began, so two reads of one status
  # never match whole.
  defp same?(status, told),
    do: Map.drop(status, [:revision, :at]) == Map.drop(told, [:revision, :at])

  defp drop(state, id) do
    case state.watched do
      %{^id => %{ctx: ctx}} ->
        actor = Context.actor(ctx)
        _ = Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.vault_entries(actor))
        _ = Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.entries(actor))
        _ = Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.agents(actor))
        %{abandon(state, id) | watched: Map.delete(state.watched, id)}

      _gone ->
        state
    end
  end

  # Published, the status is what was last told.
  defp publish(ctx, status) do
    actor = Context.actor(ctx)
    _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.system(actor), status)
    status
  end

  defp reading(state, ref) do
    Enum.find_value(state.reading, :error, fn
      {id, %{task: {_pid, ^ref}, timer: timer}} -> {:ok, id, timer}
      _other -> nil
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
