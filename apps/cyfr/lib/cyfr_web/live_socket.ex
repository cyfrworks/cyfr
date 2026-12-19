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

  An opening's connections end with it, however it ends, and this module
  is their participant (`Prima.InstanceParticipant`): its console sockets,
  its device channels, its frames' streams and the link service's control
  channel (`CyfrWeb.LiveInstances`). Each was admitted to one opening and
  asks that one for as long as it lives, so one left open would go on
  asking an opening that answers nothing. An operator's close tells them
  while the opening still serves (`quiesce/1`, which is `disconnect/1`),
  and asks again while it waits; every end, one whose lease was lost
  among them, waits for them to have gone (`close/1`) before the next
  opening starts. Each then connects again by itself, as after a broken
  connection, and the gate admits it to the opening there is.
  """

  use Phoenix.Socket
  use Prima.InstanceParticipant

  # How long an opening's end waits for its connections to go before it
  # ends them itself.
  @close_ms 1_000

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
  End every connection `instance`'s opening holds, and no other's: each
  one of that CYFR and activation (`CyfrWeb.LiveInstances.connections/1`)
  is told to end (`CyfrWeb.LiveInstances.disconnect/0`), a console
  socket's LiveViews with it, returning its gate ticket. Its client
  connects again where it stands, as after any broken connection, and is
  admitted or refused by its CYFR's gate then. Asking again only repeats
  it.
  """
  @spec disconnect(Prima.Instance.t()) :: :ok
  def disconnect(%Prima.Instance{} = instance) do
    instance
    |> CyfrWeb.LiveInstances.connections()
    |> Enum.each(&send(&1, CyfrWeb.LiveInstances.disconnect()))
  end

  @doc "At an operator's close (`Prima.InstanceParticipant`): `disconnect/1`."
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance), do: disconnect(instance)

  @doc """
  At the end of `instance`'s opening (`Prima.InstanceParticipant`): its
  connections are told to go (`disconnect/1`), and one still there
  #{@close_ms} ms after, as one whose client reads nothing, is killed, so
  the end waits that long at most, however many there are.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{} = instance) do
    monitors = Enum.map(CyfrWeb.LiveInstances.connections(instance), &{&1, Process.monitor(&1)})
    :ok = disconnect(instance)
    deadline = System.monotonic_time(:millisecond) + @close_ms

    Enum.each(monitors, fn {pid, monitor} ->
      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          Process.demonitor(monitor, [:flush])
          Process.exit(pid, :kill)
      end
    end)
  end
end
