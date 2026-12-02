# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.RunnerRecovery do
  @moduledoc """
  Starts a runner for every thread holding an open turn at each opening of
  the CYFR (`Aqua.Runner.recover_all/1`): at its own start when an opening
  already acts, and on each `:opened` on `Cyfr.Bus.instances/0` after,
  since the runners outlive an opening that ends and the next one finds
  the turns the ended one left.

  One recovery an activation, counted only once its scan ran: a recovery
  that found its activation not acting (`:not_owner`: an opening still
  waiting for its lease or its checks, or one already ended) records
  nothing, so the `:opened` that follows runs the scan. Each recovery
  runs in a process linked to this one, so this process stays free to
  hear the next opening, and a recovery still running when this process
  stops stops with it. `recover_all/1` never exits abnormally.

  `:recover`, a test's own recovery in place of `recover_all/1`, given the
  activation and answering as it does; `:name`, this module's by default.
  """

  use GenServer

  alias Cyfr.Bus.InstanceEvent

  @doc false
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    # Subscribed before the acting activation is read, so an opening
    # announced in between is heard and recovered once.
    :ok = Cyfr.Bus.subscribe_global(Cyfr.Bus.instances())

    state = %{
      recover: Keyword.get(opts, :recover, &Aqua.Runner.recover_all/1),
      # The activation whose scan ran, and the one whose scan runs now.
      recovered: nil,
      running: nil
    }

    case Arca.ControlPlane.owner() do
      {:ok, activation} -> {:ok, recover(state, activation)}
      :none -> {:ok, state}
    end
  end

  @impl true
  def handle_info(%InstanceEvent{kind: :opened, instance: %Prima.Instance{activation: a}}, state),
    do: {:noreply, recover(state, a)}

  def handle_info(%InstanceEvent{}, state), do: {:noreply, state}

  def handle_info({:recovered, activation, answer}, state) do
    state = if state.running == activation, do: %{state | running: nil}, else: state
    if answer == :ok, do: {:noreply, %{state | recovered: activation}}, else: {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # An opening announced while its scan runs is not scanned twice: that
  # scan found it acting, and it answers `:not_owner` only once the
  # opening has ended, when there is nothing left to recover for it.
  defp recover(%{recovered: activation} = state, activation), do: state
  defp recover(%{running: activation} = state, activation), do: state

  defp recover(state, activation) do
    recovery = self()
    recover = state.recover

    {:ok, _pid} =
      Task.start_link(fn -> send(recovery, {:recovered, activation, recover.(activation)}) end)

    %{state | running: activation}
  end
end
