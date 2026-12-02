# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.RecordSink do
  @moduledoc """
  The write-behind for the hot path's bookkeeping rows, one per opening
  of a file (`Arca.Instance`), registered under it (`Arca.Instance.via/2`).

  Batches bookkeeping writes every 250 ms or 200 items in one transaction:
  allowed policy checks and vault last-used timestamps. Denials remain
  synchronous. The MCP request log is not bookkeeping here: its rows are
  projections of admission decisions, written in the decision's own
  transaction (`Arca.DecisionLog`).

  An item is queued with the `%Prima.Instance{}` it was made under, and
  goes to that opening's sink. A batch is written as a write only that
  opening's holder makes (`Arca.Repo.owned/3`): bound to that opening's
  file, with its slot checked inside the writing transaction. So an item
  of an ended activation is never written: queued after its opening
  stopped, it finds no sink and is shed; drained after its slot was
  taken over, its batch is refused and shed. A shed item is counted
  (`[:cyfr, :record_sink, :dropped]`), never logged one by one.

  `flush/1` drains an opening's sink synchronously (the retention scheduler runs it before a
  sweep; tests use it for ordering); `terminate/2` drains the buffered
  items — casts still in the mailbox at shutdown are lost, which is the
  write-behind's honest cost. With `config :arca, record_sink_inline:
  true` (the test env, a test seam only a test build reads:
  `Prima.TestSeam`) every enqueue writes at once in the caller — the
  sandbox never sees another process's writes.

  ## Where it starts

  After `Arca.Repo` in its opening's supervisor (`Arca.Instance`), and that order is a
  data-integrity constraint rather than a convenience: a supervisor stops
  its children in reverse start order, so starting after the repo is what
  makes the sink stop **before** it. The buffered rows `terminate/2`
  drains are written through a repo that is still up; started before the
  repo, the same drain would meet a closed pool and every row held at
  shutdown would be lost silently. Anything that starts later and
  enqueues on its way down (the retention scheduler) is likewise still
  above the sink when it flushes.
  """

  use GenServer
  use Prima.InstanceParticipant

  require Logger
  require Prima.TestSeam
  import Ecto.Query

  @flush_ms 250
  @batch 200

  # The buffer this process holds is bounded by @batch — every 200th enqueue
  # drains before returning. Its MAILBOX is not: a drain runs inside
  # `handle_cast/2`, so while the database is slow (a SQLite `busy_timeout`)
  # casts keep arriving and queue up behind it, and
  # nothing in a fire-and-forget path ever pushes back. Under sustained
  # request volume that grows until the server runs out of memory — and it is
  # bookkeeping that would take the server down, not the work itself.
  #
  # So the sink sheds instead. A dropped row is a missing audit line, which
  # is a real cost and is why the ceiling is high enough that only a genuine
  # stall reaches it; losing the server loses every subsequent row anyway.
  @max_queue 10_000

  @type item ::
          {:policy_log, map()}
          | {:vault_touch, String.t(), String.t()}

  @doc false
  def child_spec(%Prima.Instance{} = instance),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [instance]}}

  @doc "Start `instance`'s sink, registered under its opening (`Arca.Instance.via/2`)."
  @spec start_link(Prima.Instance.t()) :: GenServer.on_start()
  def start_link(%Prima.Instance{} = instance) do
    GenServer.start_link(__MODULE__, instance, name: Arca.Instance.via(instance, __MODULE__))
  end

  @doc """
  Queue one row write of `instance`'s file. Never raises; never blocks on
  the database. With no sink of that opening running, its opening has
  ended (or never began here), and the item is shed.
  """
  @spec enqueue(Prima.Instance.t(), item()) :: :ok
  def enqueue(%Prima.Instance{} = instance, item) do
    if inline?() do
      write(instance, [item])
    else
      case Arca.Instance.whereis(instance, __MODULE__) do
        nil -> shed(item)
        pid -> if backlogged?(pid), do: shed(item), else: GenServer.cast(pid, {:enqueue, item})
      end
    end

    :ok
  end

  defp backlogged?(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} -> len > @max_queue
      nil -> false
    end
  end

  # Loud in telemetry, quiet in the log: a stall drops many rows, and a line
  # each would be its own flood. Operators watch the counter.
  defp shed(item) do
    :telemetry.execute([:cyfr, :record_sink, :dropped], %{count: 1}, %{kind: elem(item, 0)})
    :ok
  end

  @doc """
  Write everything `instance`'s sink queued so far, synchronously.
  `{:error, :instance_closed}` when that opening runs no sink: it has
  ended, or never began here, or it stops before the sink answers. Its
  callers outlive one CYFR, so a close never reaches them as an exit.
  """
  @impl Prima.InstanceParticipant
  @spec flush(Prima.Instance.t()) :: :ok | {:error, :instance_closed}
  def flush(%Prima.Instance{} = instance) do
    case Arca.Instance.whereis(instance, __MODULE__) do
      nil -> {:error, :instance_closed}
      pid -> call_flush(pid)
    end
  end

  # The sink is its opening's: the opening's stop ends it between the
  # lookup and the call (`:noproc`) or while the call waits (the stop's
  # reason, or `:killed` past its shutdown time). Any other exit is the
  # sink's own failure and stays an exit.
  defp call_flush(pid) do
    GenServer.call(pid, :flush, 30_000)
  catch
    :exit, {reason, {GenServer, :call, _call}}
    when reason in [:noproc, :normal, :shutdown, :killed] ->
      {:error, :instance_closed}

    :exit, {{:shutdown, _why}, {GenServer, :call, _call}} ->
      {:error, :instance_closed}
  end

  defp inline?,
    do:
      Prima.TestSeam.value(false, fn -> Application.get_env(:arca, :record_sink_inline, false) end)

  # ---------------------------------------------------------------------------
  # GenServer
  # ---------------------------------------------------------------------------

  @impl true
  def init(%Prima.Instance{} = instance) do
    Process.flag(:trap_exit, true)
    {:ok, %{instance: instance, items: [], count: 0, timer: nil}}
  end

  @impl true
  def handle_cast({:enqueue, item}, state) do
    state = %{state | items: [item | state.items], count: state.count + 1}

    cond do
      state.count >= @batch ->
        {:noreply, drain(state)}

      state.timer == nil ->
        {:noreply, %{state | timer: Process.send_after(self(), :tick, @flush_ms)}}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, drain(state)}

  @impl true
  def handle_info(:tick, state), do: {:noreply, drain(%{state | timer: nil})}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    drain(state)
    :ok
  end

  defp drain(%{items: []} = state), do: cancel_timer(state)

  defp drain(state) do
    write(state.instance, Enum.reverse(state.items))
    cancel_timer(%{state | items: [], count: 0})
  end

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | timer: nil}
  end

  # ---------------------------------------------------------------------------
  # Writes
  # ---------------------------------------------------------------------------

  @doc false
  def write(%Prima.Instance{}, []), do: :ok

  def write(%Prima.Instance{} = instance, items) when is_list(items) do
    grouped = Enum.group_by(items, &elem(&1, 0))

    Arca.Repo.owned(instance, "Arca.RecordSink", fn ->
      write_policy_logs(Map.get(grouped, :policy_log, []))
      write_vault_touches(Map.get(grouped, :vault_touch, []))
      {:ok, :ok}
    end)
    |> case do
      {:ok, :ok} ->
        :ok

      # Not this opening's file to write any more: its activation ended, or
      # its slot was taken over. Nothing of the batch is written.
      {:error, reason} when reason in [:instance_closed, :not_owner] ->
        Enum.each(items, &shed/1)

      # A batch the store refused, logged by `owned/3` under its tag: one
      # bad row must not take the batch with it, so the rest are written
      # singly. A lone row that failed is already its own retry, so it is
      # shed, counted rather than dropped silently.
      {:error, _reason} ->
        if length(items) > 1,
          do: Enum.each(items, &write(instance, [&1])),
          else: Enum.each(items, &shed/1)
    end
  end

  # Every row still passes the schema's changeset — a batch bypasses
  # `Repo.insert/1`, not validation.
  defp write_policy_logs([]), do: :ok

  # arca:unscoped-ok each batched row passed PolicyLog's changeset, athanor required, before enqueue.
  defp write_policy_logs(items) do
    rows =
      items
      |> Enum.flat_map(fn {:policy_log, attrs} ->
        case Arca.Schemas.PolicyLog.create_changeset(attrs) do
          %{valid?: true} = changeset ->
            [
              Ecto.Changeset.apply_changes(changeset)
              |> Map.from_struct()
              |> Map.drop([:__meta__])
            ]

          changeset ->
            Logger.warning(
              "[Arca.RecordSink] dropping invalid policy log: #{inspect(changeset.errors)}"
            )

            []
        end
      end)

    if rows != [], do: Arca.Repo.insert_all(Arca.Schemas.PolicyLog, rows)
    :ok
  end

  # One update per entry however many times it was read in the window,
  # in `{athanor_id, id}` order: the batch holds each row it updates to the
  # end of its transaction, and a consent revision holds the entries it
  # binds shared in id order (`Arca.ConsentStorage`), so updating them in
  # arrival order could wait on a revision that waits on this batch.
  defp write_vault_touches([]), do: :ok

  defp write_vault_touches(items) do
    now = DateTime.utc_now()

    items
    |> Enum.map(fn {:vault_touch, athanor_id, id} -> {athanor_id, id} end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn {athanor_id, id} ->
      Arca.Repo.update_all(
        from(v in Arca.Schemas.VaultEntry, where: v.id == ^id and v.athanor_id == ^athanor_id),
        set: [last_used_at: now]
      )
    end)
  end
end
