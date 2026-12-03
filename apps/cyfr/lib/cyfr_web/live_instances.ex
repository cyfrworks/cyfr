# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveInstances do
  @moduledoc """
  Which CYFR, and which opening of it, each live console process serves:
  every `/live` socket's transport process (`CyfrWeb.LiveSocket.connect/3`)
  and every connected LiveView (`CyfrWeb.ContextGuard`'s mount hooks)
  registers here under its CYFR's id, holding its kind and the opening's
  activation. An entry ends with its process.

  Two readers. The upload channel (`CyfrWeb.UploadChannel`) admits a join
  only for a LiveView registered under the CYFR and activation its own
  socket was admitted for, so an upload token one CYFR's page signed
  registers nothing at another's, whose endpoint secret is the same. And
  `CyfrWeb.LiveSocket.disconnect/1` ends every socket one opening holds,
  and no other's: the sockets carry no id a broadcast could reach.
  """

  @typedoc "What a registered process is: a socket's transport, or a LiveView."
  @type kind :: :socket | :view

  @doc false
  def child_spec(_arg), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  @doc """
  Register the calling process as a `kind` serving `instance`'s opening,
  for its life. Registering again under the same opening is a no-op.
  """
  @spec register(kind(), Prima.Instance.t()) :: :ok
  def register(kind, %Prima.Instance{id: id, activation: activation} = instance)
      when kind in [:socket, :view] do
    unless registered?(self(), kind, instance) do
      {:ok, _owner} = Registry.register(__MODULE__, id, {kind, activation})
    end

    :ok
  end

  @doc "Whether `pid` is registered as a `kind` serving `instance`'s opening."
  @spec registered?(pid(), kind(), Prima.Instance.t()) :: boolean()
  def registered?(pid, kind, %Prima.Instance{id: id, activation: activation})
      when is_pid(pid) do
    {kind, activation} in Registry.values(__MODULE__, id, pid)
  end

  @doc "The processes registered as a `kind` serving `instance`'s opening."
  @spec pids(kind(), Prima.Instance.t()) :: [pid()]
  def pids(kind, %Prima.Instance{id: id, activation: activation}) do
    for {pid, {^kind, ^activation}} <- Registry.lookup(__MODULE__, id), do: pid
  end
end
