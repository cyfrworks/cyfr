# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Opener do
  @moduledoc """
  Where an opening is decided, in the infrastructure tier:
  `Cyfr.Instances.open/2` asks here for a CYFR no owner is registered for.

  One decision of an id runs at a time, in a process of its own that
  starts the owner under `Cyfr.Instances.Supervisor` and waits for its
  answer. A caller asking for that id while the decision runs waits for
  the same answer, a refusal included, so callers that ask before the
  owner registers make one attempt between them. Decisions of different
  ids run side by side and meet at the owners' supervisor, which starts
  one owner at a time and checks each against the open ones before it
  registers (`Cyfr.Instances.Owner.start_link/1`).
  """

  use GenServer

  alias Cyfr.Instances.{Description, Owner}

  @doc false
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_arg), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  The answer of the decision of `description`'s opening: a new one, its
  owner started with `restart` (`Cyfr.Instances.open/2`), or the one of
  its id under way, whatever that one's `restart`. An owner the decision
  started that ends before it answers is a refusal, `{:error, :ended}`;
  `:ended` is for an owner it found started, which ended so.
  """
  @spec open(Description.t(), :transient | :temporary) ::
          {:ok, Prima.Instance.t()} | {:error, term()} | :ended
  def open(%Description{} = description, restart) when restart in [:transient, :temporary],
    do: GenServer.call(__MODULE__, {:open, description, restart}, :infinity)

  # Each id under decision: its decision's process and the callers that
  # wait for its answer.
  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:open, %Description{id: id} = description, restart}, from, deciding) do
    case deciding do
      %{^id => {decision, waiting}} ->
        {:noreply, %{deciding | id => {decision, [from | waiting]}}}

      %{} ->
        # The answer is the decision's exit reason, read from its monitor
        # as `:erpc` reads a call's: a decision that crashes answers its
        # crash, and none outlives its answer.
        {decision, _monitor} = spawn_monitor(__MODULE__, :decided, [description, restart])
        {:noreply, Map.put(deciding, id, {decision, [from]})}
    end
  end

  @impl true
  def handle_info({:DOWN, _monitor, :process, decision, reason} = msg, deciding) do
    case Enum.find(deciding, &match?({_id, {^decision, _waiting}}, &1)) do
      {id, {^decision, waiting}} ->
        answer = answer(reason)
        Enum.each(waiting, &GenServer.reply(&1, answer))
        {:noreply, Map.delete(deciding, id)}

      nil ->
        Prima.LoggerContext.unexpected(__MODULE__, msg)
        {:noreply, deciding}
    end
  end

  def handle_info(msg, deciding) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, deciding}
  end

  defp answer({:decided, answer}), do: answer
  defp answer(crash), do: {:error, crash}

  # A decision's process: it ends with its answer as its exit reason.
  @doc false
  @spec decided(Description.t(), :transient | :temporary) :: no_return()
  def decided(description, restart), do: exit({:decided, decide(description, restart)})

  defp decide(description, restart) do
    owner = Supervisor.child_spec({Owner, description}, restart: restart)

    case DynamicSupervisor.start_child(Cyfr.Instances.Supervisor, owner) do
      {:ok, owner} ->
        # This decision's own opening: its end is the answer, so one ask
        # starts one opening at most.
        with :ended <- Owner.instance(owner), do: {:error, :ended}

      {:error, {:already_started, owner}} ->
        Owner.instance(owner)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
