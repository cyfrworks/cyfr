# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.RunnerRecovery do
  @moduledoc """
  Starts a runner for every thread holding an open turn at each opening of
  each CYFR (`Aqua.Runner.recover_all/1`): at its own start for every
  opening already open (`Cyfr.Instances.open_instances/0`), and on each
  `:opened` on the host topic `Cyfr.Bus.instances/0` after, since the
  runners outlive an opening that ends and the next one finds the turns
  the ended one left.

  One recovery an opening, counted only once its scan ran: a recovery
  that found its opening not acting (`:not_owner`: an opening still
  waiting for its lease or its checks, or one already ended) records
  nothing, so the `:opened` that follows runs the scan. What ran and
  what runs is kept by CYFR id with the activation it was for. Each
  recovery runs in a process linked to this one, so this process stays
  free to hear the next opening, and a recovery still running when this
  process stops stops with it. `recover_all/1` never exits abnormally.

  `:recover`, a test's own recovery in place of `recover_all/1`, given the
  instance and answering as it does; `:name`, this module's by default.
  """

  use GenServer

  alias Cyfr.Bus.InstanceEvent

  @doc false
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    # Subscribed before the open instances are read, so an opening
    # announced in between is heard and recovered once.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

    state = %{
      recover: Keyword.get(opts, :recover, &Aqua.Runner.recover_all/1),
      # By CYFR id: the activation whose scan ran, and the one whose scan
      # runs now.
      recovered: %{},
      running: %{}
    }

    {:ok, Enum.reduce(Cyfr.Instances.open_instances(), state, &recover(&2, &1))}
  end

  @impl true
  def handle_info(%InstanceEvent{kind: :opened, instance: %Prima.Instance{} = instance}, state),
    do: {:noreply, recover(state, instance)}

  def handle_info(%InstanceEvent{}, state), do: {:noreply, state}

  def handle_info({:recovered, %Prima.Instance{id: id, activation: a}, answer}, state) do
    state =
      if Map.get(state.running, id) == a,
        do: %{state | running: Map.delete(state.running, id)},
        else: state

    if answer == :ok,
      do: {:noreply, %{state | recovered: Map.put(state.recovered, id, a)}},
      else: {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # An opening announced while its scan runs is not scanned twice: that
  # scan found it acting, and it answers `:not_owner` only once the
  # opening has ended, when there is nothing left to recover for it.
  defp recover(state, %Prima.Instance{id: id, activation: a} = instance) do
    if Map.get(state.recovered, id) == a or Map.get(state.running, id) == a do
      state
    else
      recovery = self()
      recover = state.recover

      {:ok, _pid} =
        Task.start_link(fn -> send(recovery, {:recovered, instance, recover.(instance)}) end)

      %{state | running: Map.put(state.running, id, a)}
    end
  end
end
