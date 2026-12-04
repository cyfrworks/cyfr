# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Idle do
  @moduledoc """
  Closes an open hosted CYFR nobody uses, so it is data alone (C15): every
  60 s, each `open` row with a live opening whose gate has had no ticket
  out for 15 minutes (`Cyfr.Instances.Gate.idle_since/1`) is closed with
  an idle close (`Cyfr.Instances.close/3`). Work outstanding is the
  close's own check: it answers `:busy`, and the CYFR is looked at again
  at the next tick. The close's `persist/1` stores `closing` with its
  wake time before the lease is released; the index writes `closed` at
  the close's end.
  """

  use GenServer

  require Logger

  alias Cyfr.Instances.Gate
  alias Enterprise.Hosting.{Index, Row}

  @tick_ms 60_000
  @idle_ms 15 * 60_000

  @doc false
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_arg), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Close every open hosted CYFR idle 15 minutes or more at `now_ms`
  (monotonic milliseconds), one after another: each one's id and its
  close's answer. A CYFR with a ticket out, or whose opening is gone, is
  left as it is.
  """
  @spec sweep(integer()) :: [{Prima.Instance.id(), term()}]
  def sweep(now_ms) when is_integer(now_ms) do
    # First an ended opening the index never heard of: its row turns
    # `closed` and due, so the Waker opens it again.
    :ok = Index.reconcile()

    for %Row{id: id, state: :open} <- Index.rows(),
        {:ok, instance} <- [Cyfr.Instances.fetch(id)],
        since <- [Gate.idle_since(instance)],
        is_integer(since) and now_ms - since >= @idle_ms do
      {id, close(id)}
    end
  end

  defp close(id) do
    answer = Cyfr.Instances.close(id, :idle, persist(id))

    with {:error, {:failed, step, reason}} <- answer do
      Logger.warning(
        "[Enterprise.Hosting] the idle close of #{id} failed at #{step} " <>
          "(#{Prima.LogFilter.inspect_reason(reason)})"
      )
    end

    answer
  end

  @doc """
  A close's `persist` for the hosted CYFR `id` (`Cyfr.Instances.close/3`):
  its row `closing` with the close's wake time, in the index.
  """
  @spec persist(Prima.Instance.id()) :: Cyfr.Instances.Owner.persist()
  def persist(id) do
    fn %{state: :closing, wake_at: wake_at} ->
      case Index.transition(id, :closing, wake_at: wake_at) do
        {:ok, _row} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl true
  def init(:ok) do
    tick()
    {:ok, %{sweep: nil}}
  end

  @impl true
  def handle_info(:tick, state) do
    tick()

    # One sweep at a time, in a process of its own: a slow close holds
    # back no tick.
    case state.sweep do
      nil ->
        {_pid, monitor} = spawn_monitor(fn -> sweep(System.monotonic_time(:millisecond)) end)
        {:noreply, %{state | sweep: monitor}}

      _running ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{sweep: monitor} = state),
    do: {:noreply, %{state | sweep: nil}}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp tick, do: Process.send_after(self(), :tick, @tick_ms)
end
