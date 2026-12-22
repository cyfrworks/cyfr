# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Askers do
  @moduledoc """
  The pages of this server that asked for a change waiting on a fresh
  confirmation, each by its record's ref, and what each needs to make its
  change (`PrismWeb.SystemLayer`).

  A page that loses its connection comes back as a new process, so its ask
  outlives the process here: while the page is away it is kept, and the
  same page, its `page` term equal, takes it back as it connects
  (`take_back/1`). An ask is never taken from a process that still lives:
  a page back before the loss of its old connection is noticed is handed
  the ask once that process has ended of it. A page the person left, by a
  press to another page, is gone, and its ask with it, as is one held with
  no page; a page loaded again is another page.

  An ask holds its request's secret. It is kept in this process alone,
  handed to nobody but the page that asked, and let go at the latest as
  its record expires.
  """

  use GenServer

  @typedoc "Which page of which person, the same as it connects again; `nil` for an ask that ends with its process."
  @type page :: term() | nil

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The calling process asked for the change the record `ref` holds: `ask`
  is what `page` is handed if it comes back within `ms`, what is left of
  the record's time.
  """
  @spec hold(String.t(), page(), term(), non_neg_integer()) :: :ok
  def hold(ref, page \\ nil, ask \\ nil, ms \\ 0),
    do: GenServer.call(__MODULE__, {:hold, ref, page, ask, now() + ms})

  @doc "The calling process lets the ask of `ref` go."
  @spec let_go(String.t()) :: :ok
  def let_go(ref), do: GenServer.call(__MODULE__, {:let_go, ref})

  @doc """
  Whether the page that asked for `ref` can still make its change: `:here`,
  `:away` while its connection is lost, or `:gone`.
  """
  @spec stands(String.t()) :: :here | :away | :gone
  def stands(ref), do: GenServer.call(__MODULE__, {:stands, ref})

  @doc """
  The asks of `page` whose process is gone, the calling process's from now
  on: `{ref, ask}` each. For one whose process still lives the caller is
  told (`{:system_layer_away, page}`) if that process ends with its
  connection, and calls again.
  """
  @spec take_back(page()) :: [{String.t(), term()}]
  def take_back(page), do: GenServer.call(__MODULE__, {:take_back, page})

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:hold, ref, page, ask, until}, {pid, _tag}, asks),
    do: {:reply, :ok, put(asks, ref, %{pid: pid, page: page, ask: ask, until: until, next: nil})}

  def handle_call({:let_go, ref}, {pid, _tag}, asks) do
    case asks do
      %{^ref => %{pid: ^pid}} -> {:reply, :ok, drop(asks, ref)}
      _another -> {:reply, :ok, asks}
    end
  end

  def handle_call({:stands, ref}, _from, asks) do
    stands =
      case asks do
        %{^ref => %{pid: nil}} -> :away
        %{^ref => _held} -> :here
        _none -> :gone
      end

    {:reply, stands, asks}
  end

  def handle_call({:take_back, page}, {pid, _tag}, asks) do
    mine = for {ref, %{page: ^page} = held} <- asks, page != nil, held.pid != pid, do: {ref, held}
    {away, here} = Enum.split_with(mine, fn {_ref, held} -> held.pid == nil end)
    asks = Enum.reduce(away, asks, fn {ref, held}, asks -> put(asks, ref, %{held | pid: pid}) end)

    asks =
      Enum.reduce(here, asks, fn {ref, held}, asks -> %{asks | ref => %{held | next: pid}} end)

    {:reply, for({ref, held} <- away, do: {ref, held.ask}), asks}
  end

  # A connection lost ends its page's process as `:closed`; a page left ends
  # otherwise, and so does one that crashed, which must not be handed again
  # what it crashed on.
  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, reason}, asks) do
    case Enum.find(asks, fn {_ref, held} -> held.monitor == monitor end) do
      {ref, %{page: page} = held} when page != nil and reason == {:shutdown, :closed} ->
        Process.send_after(self(), {:ended, ref, monitor}, max(held.until - now(), 0))
        if held.next, do: send(held.next, {:system_layer_away, page})
        {:noreply, Map.put(asks, ref, %{held | pid: nil, next: nil})}

      {ref, _held} ->
        {:noreply, Map.delete(asks, ref)}

      nil ->
        {:noreply, asks}
    end
  end

  def handle_info({:ended, ref, monitor}, asks) do
    case asks do
      %{^ref => %{pid: nil, monitor: ^monitor}} -> {:noreply, Map.delete(asks, ref)}
      _taken_back -> {:noreply, asks}
    end
  end

  # A crash report of this process names no secret.
  @impl true
  def format_status(status), do: Map.replace(status, :state, :asks)

  defp put(asks, ref, held) do
    asks
    |> drop(ref)
    |> Map.put(ref, Map.put(held, :monitor, Process.monitor(held.pid)))
  end

  defp drop(asks, ref) do
    {held, asks} = Map.pop(asks, ref)
    if held, do: Process.demonitor(held.monitor, [:flush])
    asks
  end

  defp now, do: System.monotonic_time(:millisecond)
end
