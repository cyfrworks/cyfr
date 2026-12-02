# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveSocket do
  @moduledoc """
  The console's LiveView socket, mounted at `/live`: LiveView's own
  socket (`Phoenix.LiveView.Socket`'s channels, connect and id) with two
  refusals. A connect is admitted as a request is
  (`CyfrWeb.Ingress.admit_connect/1`: its listener, its `:uri`'s host,
  then a ticket of that CYFR's gate the socket's process holds for its
  life), or refused, as its upgrade's request was before the endpoint
  read its cookie. And once that CYFR drains (`drain/1`), every connect to
  it is refused, on a new connection or on one already open.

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

  A graceful stop marks each open CYFR draining before the endpoint stops
  accepting (`Cyfr.Application.prep_stop/1`). Closing the listening port refuses a
  new connection, but the connections already open stay open through the
  drain, idle keep-alive ones included. With every
  connect refused here too, a tab that rejoins reaches the restarted
  server, never the one that is stopping.
  """

  use Phoenix.Socket
  use Prima.InstanceParticipant

  alias Cyfr.Instances.Registry, as: Openings

  channel "lvu:*", CyfrWeb.UploadChannel
  channel "lv:*", Phoenix.LiveView.Channel

  @impl Phoenix.Socket
  def connect(params, socket, connect_info) do
    with {:ok, instance} <- CyfrWeb.Ingress.admit_connect(connect_info),
         false <- draining?(instance) do
      :ok = CyfrWeb.LiveInstances.register(:socket, instance)

      Phoenix.LiveView.Socket.connect(
        params,
        Phoenix.Socket.assign(socket, :instance, instance),
        Map.put(connect_info, :instance, instance)
      )
    else
      _refused_or_draining -> :error
    end
  end

  @impl Phoenix.Socket
  defdelegate id(socket), to: Phoenix.LiveView.Socket

  @doc """
  Mark `instance`'s opening draining: from here on every connect to it is
  refused. The mark is a row of the openings' registry keyed by the CYFR's
  id and holding its activation, so it ends with this server, and a later
  opening of the CYFR, under another activation, is not draining.
  """
  @spec drain(Prima.Instance.t()) :: :ok
  def drain(%Prima.Instance{id: id, activation: activation}),
    do: Openings.put_meta({:draining, id}, activation)

  @doc "Whether `instance`'s opening is draining (`drain/1`), and so refuses every connect."
  @spec draining?(Prima.Instance.t()) :: boolean()
  def draining?(%Prima.Instance{id: id, activation: activation}),
    do: Openings.meta({:draining, id}) == {:ok, activation}

  @doc """
  End every socket `instance`'s opening holds, and no other's: each socket
  of that CYFR and activation (`CyfrWeb.LiveInstances`) is told
  `"disconnect"`, which Phoenix's socket stops on, ending its LiveViews and
  returning its gate ticket. A tab reconnects as any other does, and is
  admitted or refused by its CYFR's gate then. The sockets carry no id, so
  no broadcast by id could reach them.
  """
  @spec disconnect(Prima.Instance.t()) :: :ok
  def disconnect(%Prima.Instance{} = instance) do
    message = %Phoenix.Socket.Broadcast{topic: nil, event: "disconnect", payload: %{}}
    Enum.each(CyfrWeb.LiveInstances.pids(:socket, instance), &send(&1, message))
  end
end
