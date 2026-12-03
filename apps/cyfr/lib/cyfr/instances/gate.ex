# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Gate do
  @moduledoc """
  One opening's admission: one process an opening, the last piece its
  owner starts (`Cyfr.Instances.Owner`), which issues a ticket to every
  piece of work the opening serves.

  A gate is `:open` from its start, once every check of its opening has
  passed, and `:closing` while a close waits for its tickets
  (`begin_close/1`): a close that fails before it commits opens it again
  (`reopen/1`), unless the server is stopping (`stop/1`), whose closing
  no close undoes. `:closed` is final: the opening has ended, and the next opening of the same CYFR has
  a gate of its own under a new activation. A gate that is gone is closed
  too, and its opening stops it before any other piece. Its state is the
  value it registers beside its key (`Cyfr.Instances.Registry`), so
  `state/1` reads a table and never calls the process.

  `admit/1` answers a ticket only while the gate is `:open` and its
  activation is the file's owner (`Arca.ControlPlane.owner?/2`): declared
  open and holding the lease on its own countdown, so a lease past its
  known expiry admits nothing, whatever the gate last heard. Every other answer is a refusal: `:closing` while it closes,
  `:closed` before it opens, after it ended, for an activation that is not
  this gate's, for a gate that is gone and for one that does not answer in
  time.

  A ticket's holder is monitored, so its death returns the ticket; a
  holder that lives on, a keep-alive connection's process between two
  requests, returns it with `release/1`. A request's or a socket's ticket,
  the ones the ingress takes, is a `:request` ticket; every other is
  `:work`. `idle_since/1` answers when the last request ticket was
  returned, for a closer of idle openings.
  """

  use GenServer

  alias Cyfr.Instances.Registry, as: Openings
  alias Prima.Instance

  @typedoc "What a gate answers: issuing tickets, or why not."
  @type state :: :open | :closing | :closed

  @opaque ticket :: {pid(), reference()}

  @doc """
  Start the gate of `instance`'s opening, `:open`. `:held?` names whether
  the opening holds the file now (default: `Arca.ControlPlane.owner?/2` of
  its activation).
  """
  @spec start_link({Instance.t(), keyword()}) :: GenServer.on_start()
  def start_link({%Instance{id: id, activation: activation} = instance, opts}) do
    GenServer.start_link(__MODULE__, {instance, opts},
      name: Openings.via({:gate, id}, {activation, :open})
    )
  end

  @doc false
  def child_spec({%Instance{}, _opts} = arg),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, restart: :temporary}

  @doc """
  A ticket for the calling process's work in `instance`'s opening, or why
  none. `kind` is `:request` for a request or a socket the ingress admits
  (`CyfrWeb.Ingress`), which `idle_since/1` counts, and `:work` for any
  other (the default), which it does not. A gate that does not answer
  within a call's default wait refuses, and a ticket it issues after that
  is returned.
  """
  @spec admit(Instance.t(), :work | :request) :: {:ok, ticket()} | {:error, :closing | :closed}
  def admit(%Instance{} = instance, kind \\ :work) when kind in [:work, :request] do
    case gate(instance) do
      {:ok, pid, _state} -> ask(pid, make_ref(), kind)
      :error -> {:error, :closed}
    end
  end

  # The caller names its ticket, so one whose answer it stopped waiting
  # for is returned all the same: the release reaches the gate after the
  # admission, as one process's messages to another arrive in the order
  # they were sent.
  defp ask(pid, ref, kind) do
    GenServer.call(pid, {:admit, self(), ref, kind})
  catch
    :exit, _gone_or_late ->
      release({pid, ref})
      {:error, :closed}
  end

  @doc """
  Run `fun` in the calling process under a ticket of `instance`'s
  opening, returned once `fun` returns or raises: `{:ok, result}`, or the
  refusal with `fun` not run. A ticket covers one piece of work: a
  process that waits between pieces, as a timer's tick does, takes one
  for each and holds none while it waits.
  """
  @spec held(Instance.t(), (-> result)) :: {:ok, result} | {:error, :closing | :closed}
        when result: term()
  def held(%Instance{} = instance, fun) when is_function(fun, 0) do
    with {:ok, ticket} <- admit(instance) do
      try do
        {:ok, fun.()}
      after
        release(ticket)
      end
    end
  end

  @doc """
  Return `ticket`. Its holder's death returns it too; a ticket already
  returned, or of a gate that is gone, is `:ok` all the same.
  """
  @spec release(ticket()) :: :ok
  def release({pid, ref}) when is_pid(pid) and is_reference(ref),
    do: GenServer.cast(pid, {:release, ref})

  @doc """
  The gate's state for `instance`, read from the registry: `:closed` when
  no gate of that activation is registered.
  """
  @spec state(Instance.t()) :: state()
  def state(%Instance{} = instance) do
    case gate(instance) do
      {:ok, _pid, state} -> state
      :error -> :closed
    end
  end

  @doc """
  End admission at once, for good: the opening has ended (its lease was
  lost, or a check refused it). Every later `admit/1` is `:closed`. It
  answers once the gate has shut; a gate that is gone has shut.
  """
  @spec shut(Instance.t()) :: :ok
  def shut(%Instance{} = instance) do
    case gate(instance) do
      # No deadline: an answer before the gate has heard it would report
      # admission ended while it goes on.
      {:ok, pid, _state} -> GenServer.call(pid, :shut, :infinity)
      :error -> :ok
    end
  catch
    :exit, _gone -> :ok
  end

  @doc """
  Turn `instance`'s gate `:closing` and answer how many tickets it has out
  at that turn. The turn and the count are one step of the gate's own
  process, so no ticket is issued after the count: an admission that
  reached the gate first is counted, any later one is refused `:closing`.
  A gate already closing answers `{:error, :closing}`; one shut, gone or
  of another activation `{:error, :closed}`.
  """
  @spec begin_close(Instance.t()) :: {:ok, non_neg_integer()} | {:error, :closing | :closed}
  def begin_close(%Instance{} = instance), do: control(instance, :begin_close)

  @doc """
  Open `instance`'s closing gate again: the close failed before it
  committed, and the opening serves as before. A gate that was shut, or is
  gone, stays closed (`{:error, :closed}`); one already open is `:ok`; while
  the server stops (`stop/1`) a closing gate stays closing
  (`{:error, :closing}`).
  """
  @spec reopen(Instance.t()) :: :ok | {:error, :closing | :closed}
  def reopen(%Instance{} = instance), do: control(instance, :reopen)

  @doc """
  The server is stopping: each gate of `instances` turns `:closing` and
  stays so, one a close had turned closing before the stop included, whose
  failure would otherwise open it again (`reopen/1`). A gate that has ended
  is passed over.
  """
  @spec stop([Instance.t()]) :: :ok
  def stop(instances) when is_list(instances) do
    Enum.each(instances, &control(&1, :stop))
  end

  # No deadline, as `shut/1`: the answer reports the gate's own state.
  defp control(instance, request) do
    case gate(instance) do
      {:ok, pid, _state} -> GenServer.call(pid, request, :infinity)
      :error -> {:error, :closed}
    end
  catch
    :exit, _gone -> {:error, :closed}
  end

  @doc """
  The monotonic millisecond (`System.monotonic_time(:millisecond)`) since
  which `instance`'s gate has had no request ticket out: its start, or the
  last request's or socket's return; `nil` while one is out, and for a
  gate that is gone or of another activation. A `:work` ticket (a task, a
  timer's fire, a periodic writer's tick) never moves it: work under way
  when an idle closer acts is that close's own answer, `:busy`.
  """
  @spec idle_since(Instance.t()) :: integer() | nil
  def idle_since(%Instance{} = instance) do
    case gate(instance) do
      {:ok, pid, _state} -> GenServer.call(pid, :idle_since)
      :error -> nil
    end
  catch
    :exit, _gone -> nil
  end

  @doc "How many tickets `instance`'s gate has out."
  @spec tickets(Instance.t()) :: non_neg_integer()
  def tickets(%Instance{} = instance) do
    case gate(instance) do
      {:ok, pid, _state} -> GenServer.call(pid, :tickets)
      :error -> 0
    end
  catch
    :exit, _gone -> 0
  end

  defp gate(%Instance{id: id, activation: activation}) do
    case Openings.lookup({:gate, id}) do
      {:ok, pid, {^activation, state}} -> {:ok, pid, state}
      _none_or_another -> :error
    end
  end

  # ── the process ─────────────────────────────────────────────────────

  @impl true
  def init({%Instance{} = instance, opts}) do
    {:ok,
     %{
       instance: instance,
       state: :open,
       held?:
         Keyword.get(opts, :held?, fn ->
           Arca.ControlPlane.owner?(instance, instance.activation)
         end),
       # Set by the server's stop (`stop/1`): the gate never opens again.
       stopping: false,
       # ticket reference => holder's monitor; monitor => ticket reference
       tickets: %{},
       holders: %{},
       # the references of the `:request` tickets out, and since when none
       # is (nil while one is)
       requests: MapSet.new(),
       idle_since: System.monotonic_time(:millisecond)
     }}
  end

  @impl true
  def handle_call({:admit, holder, ref, kind}, _from, %{state: :open} = state) do
    if state.held?.() do
      monitor = Process.monitor(holder)

      state = %{
        state
        | tickets: Map.put(state.tickets, ref, monitor),
          holders: Map.put(state.holders, monitor, ref)
      }

      {:reply, {:ok, {self(), ref}},
       if(kind == :request,
         do: %{state | requests: MapSet.put(state.requests, ref), idle_since: nil},
         else: state
       )}
    else
      {:reply, {:error, :closed}, state}
    end
  end

  def handle_call({:admit, _holder, _ref, _kind}, _from, %{state: :closing} = state),
    do: {:reply, {:error, :closing}, state}

  def handle_call({:admit, _holder, _ref, _kind}, _from, state),
    do: {:reply, {:error, :closed}, state}

  def handle_call(:tickets, _from, state), do: {:reply, map_size(state.tickets), state}
  def handle_call(:idle_since, _from, state), do: {:reply, state.idle_since, state}

  def handle_call(:shut, _from, state), do: {:reply, :ok, put_state(state, :closed)}

  def handle_call(:begin_close, _from, %{state: :open} = state),
    do: {:reply, {:ok, map_size(state.tickets)}, put_state(state, :closing)}

  def handle_call(:begin_close, _from, %{state: :closing} = state),
    do: {:reply, {:error, :closing}, state}

  def handle_call(:begin_close, _from, state), do: {:reply, {:error, :closed}, state}

  # The gate's mailbox orders a close's reopen against the stop: one
  # handled before the stop is closed by it, one after is refused.
  def handle_call(:stop, _from, %{state: :closed} = state), do: {:reply, :ok, state}

  def handle_call(:stop, _from, %{state: :closing} = state),
    do: {:reply, :ok, %{state | stopping: true}}

  def handle_call(:stop, _from, state),
    do: {:reply, :ok, %{put_state(state, :closing) | stopping: true}}

  def handle_call(:reopen, _from, %{state: :closing, stopping: true} = state),
    do: {:reply, {:error, :closing}, state}

  def handle_call(:reopen, _from, %{state: :closing} = state),
    do: {:reply, :ok, put_state(state, :open)}

  def handle_call(:reopen, _from, %{state: :open} = state), do: {:reply, :ok, state}
  def handle_call(:reopen, _from, state), do: {:reply, {:error, :closed}, state}

  @impl true
  def handle_cast({:release, ref}, state) do
    case Map.pop(state.tickets, ref) do
      {nil, _tickets} ->
        {:noreply, state}

      {monitor, tickets} ->
        Process.demonitor(monitor, [:flush])
        {:noreply, returned(state, ref, tickets, Map.delete(state.holders, monitor))}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _holder, _reason}, state) do
    case Map.pop(state.holders, monitor) do
      {nil, _holders} ->
        {:noreply, state}

      {ref, holders} ->
        {:noreply, returned(state, ref, Map.delete(state.tickets, ref), holders)}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # The tickets after `ref` returned: the last request ticket's return
  # marks the gate idle from now.
  defp returned(state, ref, tickets, holders) do
    state = %{state | tickets: tickets, holders: holders}

    if MapSet.member?(state.requests, ref) do
      requests = MapSet.delete(state.requests, ref)

      %{
        state
        | requests: requests,
          idle_since:
            if(MapSet.size(requests) == 0, do: System.monotonic_time(:millisecond), else: nil)
      }
    else
      state
    end
  end

  defp put_state(%{instance: %Instance{id: id, activation: activation}} = state, next) do
    {_new, _old} = Registry.update_value(Openings, {:gate, id}, fn _ -> {activation, next} end)
    %{state | state: next}
  end
end
