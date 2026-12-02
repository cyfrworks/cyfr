# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.RunningTasks do
  @moduledoc """
  Tracks the process doing the work for an in-flight request, so the transport
  can stop it when the caller goes away.

  Keyed by the CYFR the call is for (its id and activation) and the
  server-minted `Sanctum.Context.request_id`, minted at

  ingress (`CyfrWeb.Plugs.CallIdentity` for the HTTP routes). Client
  JSON-RPC ids may repeat across callers and must not identify running
  tasks.

  ## Why one request may hold several tasks

  A server-minted id cannot collide *across* requests, but one request can
  hold more than one task at a time: an in-chain tool call inherits its
  root's `request_id` rather than minting a new one (`Sanctum.Dispatch`
  mints one only for a call that arrives with none), which is what keeps a
  whole chain attributable to the ingress that started it.

  Each task under a request holds a claim of its own. The caller claims
  before it starts the task (`claim_request/2`), and the task registers
  its pid against that claim from inside itself, before its handler runs
  (`register/4`). A cancel that reaches a claim not yet registered marks
  it, and the registration that follows answers `:cancelled`, so the
  handler never runs. `unregister/3` drops one claim, and `cancel/2` stops
  every task the request still holds. The registered pids are kept in a
  protected ETS bag for reads from any process.

  ## Handles

  A caller that holds no request id names its call by a handle of its
  own. A handle's row lives from its claim to its release: `:pending`,
  then the task's pid, or `:cancelled` once cancelled.

  ## A call that waits

  A call of an action declared `waits: true` (`Prima.Operation`) is
  answered early by a wake (`wake/1`), sent to the process that called
  the gate for it, which awaits its task (`Sanctum.Dispatch`). The early
  answer (`Prima.Operation.woken_answer/0`) comes only once the handler,
  past every check of its own, says it waits (`waiting/0`): a wake before
  then is kept in that process's mailbox and answers the call the moment
  the handler says so, and a handler refused before then answers its
  refusal. Neither passes through this process, so no order of admission
  and wake loses one or answers early what the gate or the handler would
  refuse.

  ## Lifetimes

  Every change to a claim or a handle's row is made by this process, one
  at a time, so a cancel, a registration and a release never interleave:
  a cancel that reaches a row the release already deleted finds nothing
  and writes nothing, and a registration never overwrites a cancel. A
  registration against a claim that no longer exists answers `:released`
  and records nothing, and its task does not run.

  This process monitors each claimer and each registered task. A task's
  death deletes its row. A claimer is the process waiting on its task's
  answer, so its death, however it comes (its turn aborted, its owner
  dead, its lease lost), stops the task registered under it and deletes
  the row: no one is left to read what the task would answer, and a
  task's own nested calls stop with it, since it is their claimer. A
  cancel that follows finds nothing and writes nothing. No row outlives
  its claimer.

  ## Why there is no authorization check

  Cancellation is not reachable from the wire. MCP 2026-07-28 has no
  cancel-someone-else's-request operation: on Streamable HTTP the *only*
  cancellation signal is the caller closing its own response stream, and the
  key needed to act on that is one the transport already holds for the
  connection in front of it. Nothing accepts a request id from a caller, so
  there is no confused deputy to guard against.
  """

  use GenServer
  use Prima.InstanceParticipant

  @table __MODULE__
  @handles Module.concat(__MODULE__, Handles)

  @typedoc "A caller-owned name for one in-chain call, keyed alone: the caller need not know the request id."
  @type handle :: term()

  @typedoc "One task's claim under a request id, taken by its caller before the task starts."
  @type claim :: reference()

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  The requests of `instance`'s activation with a task running and the
  handles it still holds, for its close to wait on.
  """
  @impl Prima.InstanceParticipant
  def outstanding(%Prima.Instance{id: id, activation: activation}) do
    requests = :ets.match(@table, {{id, activation, :"$1"}, :_})
    handles = :ets.match(@handles, {{id, activation, :"$1"}, :_})

    Enum.uniq(for([name] <- requests, do: {:request, name})) ++
      for([name] <- handles, do: {:handle, name})
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Claim a place under `request_id` for a task the caller is about to start.

  The caller is monitored: if it dies before a task registers under the
  claim, the claim goes with it.
  """
  @spec claim_request(Prima.Instance.t(), String.t()) :: claim()
  def claim_request(%Prima.Instance{} = instance, request_id) when is_binary(request_id),
    do: GenServer.call(__MODULE__, {:claim_request, key(instance, request_id), self()})

  @doc """
  Register the process doing the work for `claim`, from inside that process
  before its handler runs.

  A request may hold several tasks at once — an in-chain call runs under its
  root's request id — so this adds one, it does not replace what is there.
  `:cancelled` when the request was cancelled after the claim, `:released`
  when the claim is gone (its caller released it or died); either way
  nothing is registered and the handler must not run. A registered task
  is monitored and its row is deleted when it exits.
  """
  @spec register(Prima.Instance.t(), String.t(), claim(), pid()) :: :ok | :cancelled | :released
  def register(%Prima.Instance{} = instance, request_id, claim, pid)
      when is_binary(request_id) and is_reference(claim) and is_pid(pid),
      do: GenServer.call(__MODULE__, {:register, key(instance, request_id), claim, pid})

  @doc """
  Drop one claim after its task completes, leaving any sibling or parent task
  of the same request registered.
  """
  @spec unregister(Prima.Instance.t(), String.t(), claim()) :: :ok
  def unregister(%Prima.Instance{} = instance, request_id, claim)
      when is_binary(request_id) and is_reference(claim) do
    GenServer.cast(__MODULE__, {:unregister, key(instance, request_id), claim})
    :ok
  end

  @doc """
  Stop every task still registered for `request_id`, and mark every claim
  not yet registered so its task never runs.

  Returns `:ok` when at least one task was killed or claim marked, `{:error,
  :not_found}` otherwise — which is the ordinary outcome when the work had
  already finished by the time the caller hung up, and a second cancel's.
  """
  @spec cancel(Prima.Instance.t(), String.t()) :: :ok | {:error, :not_found}
  def cancel(%Prima.Instance{} = instance, request_id) when is_binary(request_id),
    do: GenServer.call(__MODULE__, {:cancel, key(instance, request_id)})

  @doc """
  Claim `handle` before the task it names starts: `:ok`, or `:cancelled`
  when the claimed call was cancelled before its release, in which case
  the handler must not run. The caller is monitored as the handle's
  claimer.
  """
  @spec claim(Prima.Instance.t(), handle()) :: :ok | :cancelled
  def claim(%Prima.Instance{} = instance, handle),
    do: GenServer.call(__MODULE__, {:claim, key(instance, handle), self()})

  @doc """
  Register the task doing the work for `handle`, from inside that task
  before its handler runs: `:cancelled` when the caller cancelled it in
  between, `:released` when the handle holds no row (released, its
  claimer dead, or never claimed), and in either case the task exits
  without running the handler and nothing is written. A registered task
  is monitored and the handle's row is deleted when it exits.
  """
  @spec register_handle(Prima.Instance.t(), handle(), pid()) :: :ok | :cancelled | :released
  def register_handle(%Prima.Instance{} = instance, handle, pid) when is_pid(pid),
    do: GenServer.call(__MODULE__, {:register_handle, key(instance, handle), pid})

  @doc """
  Cancel the work named by `handle` while its row lives: a registered
  task is killed, and a claimed one not yet registered is refused when
  it registers. A handle already cancelled, released or never claimed
  has no work to stop, and nothing is written for it. Nothing else under
  the same request is touched.
  """
  @spec cancel_handle(Prima.Instance.t(), handle()) :: :ok
  def cancel_handle(%Prima.Instance{} = instance, handle),
    do: GenServer.call(__MODULE__, {:cancel_handle, key(instance, handle)})

  @doc """
  Wake the call that waits `claimer` runs through the gate, the process
  that called the gate for it: it is answered early once its handler says
  it waits (`waiting/0`), at once if it already has. A claimer running no
  such call ignores it, and so does one that already answered.
  """
  @spec wake(pid()) :: :ok
  def wake(claimer) when is_pid(claimer) do
    send(claimer, {__MODULE__, :wake})
    :ok
  end

  @doc """
  Said by the handler of a call that waits, from its own process, once
  every check of its own has passed and it is about to wait: from then a
  wake (`wake/1`) answers the call early. Anywhere else it does nothing.
  """
  @spec waiting() :: :ok
  def waiting do
    case Process.get({__MODULE__, :claimer}) do
      claimer when is_pid(claimer) -> send(claimer, {__MODULE__, :waiting, self()})
      nil -> :ok
    end

    :ok
  end

  @doc false
  # The gate, inside a waiting call's task before its handler runs: the
  # process `waiting/0` tells.
  @spec wakeable(pid()) :: :ok
  def wakeable(claimer) when is_pid(claimer) do
    Process.put({__MODULE__, :claimer}, claimer)
    :ok
  end

  @doc "Forget `handle` once its caller is done with it: its row is deleted."
  @spec release_handle(Prima.Instance.t(), handle()) :: :ok
  def release_handle(%Prima.Instance{} = instance, handle),
    do: GenServer.call(__MODULE__, {:release_handle, key(instance, handle)})

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    # A `:bag` because one request may hold a chain of tasks, not a single
    # one. Written only here, read from any process; both tables die with
    # this process.
    :ets.new(@table, [:named_table, :protected, :bag, read_concurrency: true])
    # Written only here (`handle_call/3`), so each change is atomic.
    :ets.new(@handles, [:named_table, :protected, :set, read_concurrency: true])

    # requests: %{claim => %{request_id, status, claimer, task}}, status
    #           `:pending | :cancelled | pid`, claimer and task monitor refs
    # handles:  %{handle => %{claimer, task}}, the row's status in `@handles`
    # monitors: %{monitor_ref => {:claimer | :task, {:request, claim} | {:handle, handle}}}
    {:ok, %{requests: %{}, handles: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:claim_request, request_id, claimer}, _from, state) do
    claim = make_ref()
    {mref, state} = monitor(state, claimer, {:claimer, {:request, claim}})

    entry = %{request_id: request_id, status: :pending, claimer: mref, task: nil}
    {:reply, claim, put_in(state.requests[claim], entry)}
  end

  def handle_call({:register, request_id, claim, pid}, _from, state) do
    case Map.fetch(state.requests, claim) do
      {:ok, %{request_id: ^request_id, status: :pending} = entry} ->
        :ets.insert(@table, {request_id, pid})
        {mref, state} = monitor(state, pid, {:task, {:request, claim}})
        entry = %{entry | status: pid, task: mref}
        {:reply, :ok, put_in(state.requests[claim], entry)}

      {:ok, %{request_id: ^request_id, status: ^pid}} ->
        {:reply, :ok, state}

      {:ok, %{request_id: ^request_id, status: :cancelled}} ->
        {:reply, :cancelled, state}

      _ ->
        {:reply, :released, state}
    end
  end

  def handle_call({:cancel, request_id}, _from, state) do
    {found?, state} =
      state.requests
      |> Enum.filter(fn {_claim, entry} -> entry.request_id == request_id end)
      |> Enum.reduce({false, state}, fn {claim, entry}, {found?, state} ->
        case entry.status do
          :cancelled ->
            {found?, state}

          # Every task under the request, innermost included: the caller has
          # gone, so nothing this request started should keep running. The
          # row goes now; the entry goes with the task's `DOWN`.
          pid when is_pid(pid) ->
            Process.exit(pid, :cancelled)
            :ets.delete_object(@table, {request_id, pid})
            {true, put_in(state.requests[claim].status, :cancelled)}

          :pending ->
            {true, put_in(state.requests[claim].status, :cancelled)}
        end
      end)

    {:reply, if(found?, do: :ok, else: {:error, :not_found}), state}
  end

  def handle_call({:claim, handle, claimer}, _from, state) do
    case :ets.lookup(@handles, handle) do
      [{_, :cancelled}] ->
        {:reply, :cancelled, state}

      [] ->
        :ets.insert(@handles, {handle, :pending})
        {mref, state} = monitor(state, claimer, {:claimer, {:handle, handle}})
        {:reply, :ok, put_in(state.handles[handle], %{claimer: mref, task: nil})}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:register_handle, handle, pid}, _from, state) do
    case :ets.lookup(@handles, handle) do
      [{_, :pending}] ->
        :ets.insert(@handles, {handle, pid})
        {mref, state} = monitor(state, pid, {:task, {:handle, handle}})
        {:reply, :ok, put_in(state.handles[handle].task, mref)}

      [{_, ^pid}] ->
        {:reply, :ok, state}

      [{_, :cancelled}] ->
        {:reply, :cancelled, state}

      # No row: released, its claimer dead, or never claimed here.
      _ ->
        {:reply, :released, state}
    end
  end

  def handle_call({:cancel_handle, handle}, _from, state) do
    case :ets.lookup(@handles, handle) do
      # The row stays until the task's `DOWN`.
      [{_, pid}] when is_pid(pid) ->
        Process.exit(pid, :cancelled)
        :ets.insert(@handles, {handle, :cancelled})

      [{_, :pending}] ->
        :ets.insert(@handles, {handle, :cancelled})

      # Already cancelled, or no row: released, or never claimed here.
      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:release_handle, handle}, _from, state) do
    {:reply, :ok, drop_handle(state, handle)}
  end

  @impl true
  def handle_cast({:unregister, request_id, claim}, state) do
    case Map.fetch(state.requests, claim) do
      {:ok, %{request_id: ^request_id}} -> {:noreply, drop_request(state, claim)}
      _ -> {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mref) do
      {nil, _} ->
        {:noreply, state}

      {{:task, {:request, claim}}, monitors} ->
        {:noreply, drop_request(%{state | monitors: monitors}, claim)}

      {{:task, {:handle, handle}}, monitors} ->
        {:noreply, drop_handle(%{state | monitors: monitors}, handle)}

      # A dead claimer's task stops with it (the moduledoc's "Lifetimes").
      {{:claimer, {:request, claim}}, monitors} ->
        state = %{state | monitors: monitors}

        with %{status: pid} when is_pid(pid) <- state.requests[claim],
             do: Process.exit(pid, :cancelled)

        {:noreply, drop_request(state, claim)}

      {{:claimer, {:handle, handle}}, monitors} ->
        state = %{state | monitors: monitors}

        with [{_, pid}] when is_pid(pid) <- :ets.lookup(@handles, handle),
             do: Process.exit(pid, :cancelled)

        {:noreply, drop_handle(state, handle)}
    end
  end

  @impl true
  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.monitors, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
    :ok
  end

  # ============================================================================
  # Private
  # ============================================================================

  # A request id or a handle is its CYFR's: the key names the CYFR's id
  # and the activation that claimed it, so one CYFR's cancel never reaches
  # another's task, nor an ended opening's call a later one's.
  defp key(%Prima.Instance{id: id, activation: activation}, name), do: {id, activation, name}

  defp monitor(state, pid, key) do
    mref = Process.monitor(pid)
    {mref, put_in(state.monitors[mref], key)}
  end

  defp demonitor(state, nil), do: state

  defp demonitor(state, mref) do
    Process.demonitor(mref, [:flush])
    %{state | monitors: Map.delete(state.monitors, mref)}
  end

  defp drop_request(state, claim) do
    case Map.pop(state.requests, claim) do
      {nil, _} ->
        state

      {entry, requests} ->
        if is_pid(entry.status), do: :ets.delete_object(@table, {entry.request_id, entry.status})

        %{state | requests: requests}
        |> demonitor(entry.claimer)
        |> demonitor(entry.task)
    end
  end

  defp drop_handle(state, handle) do
    :ets.delete(@handles, handle)

    case Map.pop(state.handles, handle) do
      {nil, _} ->
        state

      {entry, handles} ->
        %{state | handles: handles}
        |> demonitor(entry.claimer)
        |> demonitor(entry.task)
    end
  end
end
