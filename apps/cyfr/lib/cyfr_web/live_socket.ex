# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveSocket do
  @moduledoc """
  The console's LiveView socket, mounted at `/live`: LiveView's own
  socket (`Phoenix.LiveView.Socket`'s channels, connect and id). A
  connect is admitted as a request is (`CyfrWeb.Ingress.admit_connect/1`:
  its listener, its `:uri`'s host, then a ticket of that CYFR's gate the
  socket's process holds for its life), or refused, as its upgrade's
  request was before the endpoint read its cookie: a CYFR whose gate is
  closing, or a server that is stopping, admits no connect, on a new
  connection or on one already open.

  A socket's process registers in `CyfrWeb.LiveInstances` under the
  opening it was admitted for, so `disconnect/1` ends one opening's
  sockets and no other's, and an upload joins only on the CYFR whose page
  signed its token (`CyfrWeb.UploadChannel`).

  The socket hands the instance it was admitted for to every LiveView it
  mounts, as `:instance` in the `connect_info` LiveView builds each one's
  socket from (`CyfrWeb.Ingress.instance!/1` reads it): a transport
  socket's assigns never reach a LiveView, so the connect info is the one
  way through. That is why this module uses `Phoenix.Socket` itself and
  declares LiveView's two channels, as `Phoenix.LiveView.Socket.__using__/1`
  does, rather than `use` it: the `use` hands LiveView's connect the
  connect info as the transport gave it.

  At a close of its CYFR's opening the socket is a participant
  (`Prima.InstanceParticipant`): an operator's close ends the opening's
  sockets (`quiesce/1`, which is `disconnect/1`), and asks again while it
  waits.
  """

  use Phoenix.Socket
  use Prima.InstanceParticipant

  channel "lvu:*", CyfrWeb.UploadChannel
  channel "lv:*", Phoenix.LiveView.Channel

  @impl Phoenix.Socket
  def connect(params, socket, connect_info) do
    with {:ok, instance} <- CyfrWeb.Ingress.admit_connect(connect_info) do
      :ok = CyfrWeb.LiveInstances.register(:socket, instance)

      Phoenix.LiveView.Socket.connect(
        params,
        Phoenix.Socket.assign(socket, :instance, instance),
        Map.put(connect_info, :instance, instance)
      )
    else
      _refused -> :error
    end
  end

  @impl Phoenix.Socket
  defdelegate id(socket), to: Phoenix.LiveView.Socket

  @doc """
  End every socket `instance`'s opening holds, and no other's: each
  console socket and device socket of that CYFR and activation
  (`CyfrWeb.LiveInstances`) is told `"disconnect"`, which Phoenix's socket
  stops on, ending its LiveViews or its device channel and returning its
  gate ticket. A tab reconnects as any other does, and is
  admitted or refused by its CYFR's gate then. The sockets carry no id, so
  no broadcast by id could reach them.
  """
  @spec disconnect(Prima.Instance.t()) :: :ok
  def disconnect(%Prima.Instance{} = instance) do
    message = %Phoenix.Socket.Broadcast{topic: nil, event: "disconnect", payload: %{}}

    for kind <- [:socket, :device],
        pid <- CyfrWeb.LiveInstances.pids(kind, instance),
        do: send(pid, message)

    :ok
  end

  @doc "At an operator's close (`Prima.InstanceParticipant`): `disconnect/1`."
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance), do: disconnect(instance)
end
