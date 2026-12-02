# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.UploadChannel do
  @moduledoc """
  The console socket's upload channel (`"lvu:*"`): LiveView's own
  (`Phoenix.LiveView.UploadChannel`), joined only for a LiveView of the
  CYFR this socket was admitted for.

  An upload token is signed with the endpoint's secret, which is the
  server's and not a CYFR's, and names the LiveView process it uploads to.
  So before LiveView's join registers the upload with that process, this
  join verifies the token as LiveView does and refuses it unless the
  process is a LiveView registered in `CyfrWeb.LiveInstances` under the
  CYFR and activation the socket was admitted under (`CyfrWeb.LiveSocket`).
  A token signed by another CYFR's page, or by a LiveView that has ended,
  joins nothing, and no upload is registered or written.

  Every other callback is LiveView's, unchanged: its channel server calls
  the routed module's `handle_in/3`, `handle_info/2`, `handle_call/3` and
  `terminate/2`, and the LiveView reaches the channel by `GenServer.call`
  on its pid. Those are LiveView's private modules, pinned by `mix.lock`;
  this module's test drives a real upload through it, so an upgrade that
  moves them fails there.
  """

  use Phoenix.Channel, log_handle_in: false

  alias Phoenix.LiveView.{Static, UploadChannel}

  @impl true
  def join(topic, %{"token" => token} = auth_payload, socket) when is_binary(token) do
    with {:ok, %{pid: pid}} when is_pid(pid) <- Static.verify_token(socket.endpoint, token),
         %Prima.Instance{} = instance <- socket.assigns[:instance],
         true <- CyfrWeb.LiveInstances.registered?(pid, :view, instance) do
      UploadChannel.join(topic, auth_payload, socket)
    else
      _refused -> {:error, %{reason: :invalid_token}}
    end
  end

  def join(_topic, _auth_payload, _socket), do: {:error, %{reason: :invalid_token}}

  @impl true
  defdelegate handle_in(event, payload, socket), to: UploadChannel

  @impl true
  defdelegate handle_info(message, socket), to: UploadChannel

  @impl true
  defdelegate handle_call(request, from, socket), to: UploadChannel

  @impl true
  defdelegate terminate(reason, socket), to: UploadChannel
end
