# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Gate do
  @moduledoc """
  One opening's admission: one process an opening, started by its owner,
  which issues a ticket to every piece of work the opening serves.

  A gate is `:opening` from its start until the opening's last check has
  passed (`open/1`), then `:open`, and `:closing` while a close waits for
  its tickets. `:closed` is final: the opening has ended, and the next
  opening of the same CYFR has a gate of its own under a new activation.
  Its state is the value it registers beside its key
  (`Cyfr.Instances.Registry`), so `state/1` reads a table and never calls
  the process.

  `admit/1` answers a ticket only while the gate is `:open` and the
  opening's lease stands on its own countdown (`Arca.ControlPlane.held?/0`):
  a lease past its known expiry admits nothing, whatever the gate last
  heard. Every other answer is a refusal: `:closing` while it closes,
  `:closed` before it opens, after it ended, for an activation that is not
  this gate's, for a gate that is gone and for one that does not answer in
  time.

  A ticket's holder is monitored, so its death returns the ticket; a
  holder that lives on, a keep-alive connection's process between two
  requests, returns it with `release/1`.
  """

  use GenServer

  alias Cyfr.Instances.Registry, as: Openings
  alias Prima.Instance

  @typedoc "What a gate answers: issuing tickets, or why not."
  @type state :: :opening | :open | :closing | :closed

  @opaque ticket :: {pid(), reference()}

  @doc """
  Start the gate of `instance`'s opening, `:opening`. `:held?` names the
  lease's countdown (default `Arca.ControlPlane.held?/0`).
  """
  @spec start_link({Instance.t(), keyword()}) :: GenServer.on_start()
  def start_link({%Instance{id: id, activation: activation} = instance, opts}) do
    GenServer.start_link(__MODULE__, {instance, opts},
      name: Openings.via({:gate, id}, {activation, :opening})
    )
  end

  @doc false
  def child_spec({%Instance{}, _opts} = arg),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, restart: :temporary}

  @doc """
  A ticket for the calling process's work in `instance`'s opening, or why
  none. A gate that does not answer within a call's default wait refuses,
  and a ticket it issues after that is returned.
  """
  @spec admit(Instance.t()) :: {:ok, ticket()} | {:error, :closing | :closed}
  def admit(%Instance{} = instance) do
    case gate(instance) do
      {:ok, pid, _state} -> ask(pid, make_ref())
      :error -> {:error, :closed}
    end
  end

  # The caller names its ticket, so one whose answer it stopped waiting
  # for is returned all the same: the release reaches the gate after the
  # admission, as one process's messages to another arrive in the order
  # they were sent.
  defp ask(pid, ref) do
    GenServer.call(pid, {:admit, self(), ref})
  catch
    :exit, _gone_or_late ->
      release({pid, ref})
      {:error, :closed}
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

  @doc "Turn the gate of `instance` from `:opening` to `:open`: the opening's last step."
  @spec open(Instance.t()) :: :ok | {:error, :closed}
  def open(%Instance{} = instance), do: to(instance, :open)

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
      {:ok, pid, _state} -> GenServer.call(pid, {:to, :closed}, :infinity)
      :error -> :ok
    end
  catch
    :exit, _gone -> :ok
  end

  @doc "How many tickets `instance`'s gate has out."
  @spec tickets(Instance.t()) :: non_neg_integer()
  def tickets(%Instance{} = instance) do
    case gate(instance) do
      {:ok, pid, _state} -> call(pid, :tickets, 0)
      :error -> 0
    end
  end

  defp gate(%Instance{id: id, activation: activation}) do
    case Openings.lookup({:gate, id}) do
      {:ok, pid, {^activation, state}} -> {:ok, pid, state}
      _none_or_another -> :error
    end
  end

  defp to(instance, state) do
    case gate(instance) do
      {:ok, pid, _state} -> call(pid, {:to, state})
      :error -> {:error, :closed}
    end
  end

  # A gate that is gone, or ends under the call, admits nothing.
  defp call(pid, message, gone \\ {:error, :closed}) do
    GenServer.call(pid, message)
  catch
    :exit, _gone -> gone
  end

  # ── the process ─────────────────────────────────────────────────────

  @impl true
  def init({%Instance{} = instance, opts}) do
    {:ok,
     %{
       instance: instance,
       state: :opening,
       held?: Keyword.get(opts, :held?, &Arca.ControlPlane.held?/0),
       # ticket reference => holder's monitor; monitor => ticket reference
       tickets: %{},
       holders: %{}
     }}
  end

  @impl true
  def handle_call({:admit, holder, ref}, _from, %{state: :open} = state) do
    if state.held?.() do
      monitor = Process.monitor(holder)

      {:reply, {:ok, {self(), ref}},
       %{
         state
         | tickets: Map.put(state.tickets, ref, monitor),
           holders: Map.put(state.holders, monitor, ref)
       }}
    else
      {:reply, {:error, :closed}, state}
    end
  end

  def handle_call({:admit, _holder, _ref}, _from, %{state: :closing} = state),
    do: {:reply, {:error, :closing}, state}

  def handle_call({:admit, _holder, _ref}, _from, state), do: {:reply, {:error, :closed}, state}

  def handle_call(:tickets, _from, state), do: {:reply, map_size(state.tickets), state}

  # Only an opening gate opens, so `:closed` is final.
  def handle_call({:to, :open}, _from, %{state: :opening} = state),
    do: {:reply, :ok, put_state(state, :open)}

  def handle_call({:to, :open}, _from, state), do: {:reply, {:error, :closed}, state}

  def handle_call({:to, :closed}, _from, state), do: {:reply, :ok, put_state(state, :closed)}

  @impl true
  def handle_cast({:release, ref}, state) do
    case Map.pop(state.tickets, ref) do
      {nil, _tickets} ->
        {:noreply, state}

      {monitor, tickets} ->
        Process.demonitor(monitor, [:flush])
        {:noreply, %{state | tickets: tickets, holders: Map.delete(state.holders, monitor)}}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _holder, _reason}, state) do
    case Map.pop(state.holders, monitor) do
      {nil, _holders} ->
        {:noreply, state}

      {ref, holders} ->
        {:noreply, %{state | holders: holders, tickets: Map.delete(state.tickets, ref)}}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp put_state(%{instance: %Instance{id: id, activation: activation}} = state, next) do
    {_new, _old} = Registry.update_value(Openings, {:gate, id}, fn _ -> {activation, next} end)
    %{state | state: next}
  end
end
