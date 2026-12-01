# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Instance do
  @moduledoc """
  The supervisor of one opening's file: started by its owner with the
  opening (`%Prima.Instance{}`) and where its data lives
  (`Arca.Instance.Target`), and stopped by it when the opening ends.

  While it runs, the opening it was started with is Arca's open instance
  (`current/0`), whose activation is the lease's owner
  (`Arca.ControlPlane.owner/0`). Before it starts and once it has stopped
  there is none. It is recorded in this supervisor's own `init/1`, before
  any child starts, beside this supervisor's pid, so a supervisor that
  is gone, however it went, leaves no instance behind: `current/0`
  answers one only while the pid it was recorded with is alive.

  One opening runs in a BEAM until a second CYFR shares one, so the
  supervisor is registered under this module's name.
  """

  use Supervisor

  @current_key {__MODULE__, :current}

  @doc "Start the supervisor of `instance`'s file at `target`."
  @spec start_link({Prima.Instance.t(), Arca.Instance.Target.t()}) :: Supervisor.on_start()
  def start_link({%Prima.Instance{} = instance, %Arca.Instance.Target{} = target}),
    do: Supervisor.start_link(__MODULE__, {instance, target}, name: __MODULE__)

  @doc """
  The opening whose supervisor runs now, and where its data lives; `:none`
  before any opening and after it has stopped. A term read and a
  liveness check of a local pid, never a call.
  """
  @spec current() :: {:ok, Prima.Instance.t(), Arca.Instance.Target.t()} | :none
  def current do
    case :persistent_term.get(@current_key, nil) do
      {pid, instance, target} -> if Process.alive?(pid), do: {:ok, instance, target}, else: :none
      nil -> :none
    end
  end

  @impl true
  def init({instance, target}) do
    :persistent_term.put(@current_key, {self(), instance, target})
    Supervisor.init([], strategy: :one_for_one)
  end
end
