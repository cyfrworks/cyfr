# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveInstances do
  @moduledoc """
  Which CYFR, and which opening of it, each live connection's process
  serves: every `/live` socket's transport process
  (`CyfrWeb.LiveSocket.connect/3`), every connected LiveView
  (`CyfrWeb.ContextGuard`'s mount hooks), every device channel
  (`Emissary.Web.DeviceChannel`) and every frame's stream connection
  (`Emissary.Web.FrameSocket`) registers here under its CYFR's id,
  holding its kind and the opening's activation. An entry ends with its
  process.

  Three readers. The upload channel (`CyfrWeb.UploadChannel`) admits a join
  only for a LiveView registered under the CYFR and activation its own
  socket was admitted for, so an upload token one CYFR's page signed
  registers nothing at another's, whose endpoint secret is the same.
  `CyfrWeb.LiveSocket.disconnect/1` ends every socket one opening holds,
  and no other's: the sockets carry no id a broadcast could reach. The
  opening's close ends its device channels and frame connections the same
  way, by their kinds here. And the console's serializer
  (`CyfrWeb.LiveSerializer`) knows by `socket?/1` whether the process that
  spawned it is the socket a frame came in on.
  """

  @typedoc """
  What a registered process is: a `/live` socket's transport, a LiveView,
  a device channel or a frame's stream connection.
  """
  @type kind :: :socket | :view | :device | :frame

  @kinds [:socket, :view, :device, :frame]

  @doc false
  def child_spec(_arg), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  @doc """
  Register the calling process as a `kind` serving `instance`'s opening,
  for its life. Registering again under the same opening is a no-op.
  """
  @spec register(kind(), Prima.Instance.t()) :: :ok
  def register(kind, %Prima.Instance{id: id, activation: activation} = instance)
      when kind in @kinds do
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

  @doc "Whether `pid` is a `/live` socket's transport process, whatever opening it serves."
  @spec socket?(pid()) :: boolean()
  def socket?(pid) when is_pid(pid) do
    Enum.any?(Registry.keys(__MODULE__, pid), fn id ->
      __MODULE__ |> Registry.values(id, pid) |> Enum.any?(&match?({:socket, _activation}, &1))
    end)
  end

  @doc "The processes registered as a `kind` serving `instance`'s opening."
  @spec pids(kind(), Prima.Instance.t()) :: [pid()]
  def pids(kind, %Prima.Instance{id: id, activation: activation}) do
    for {pid, {^kind, ^activation}} <- Registry.lookup(__MODULE__, id), do: pid
  end
end
