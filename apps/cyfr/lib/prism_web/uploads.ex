# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Uploads do
  @moduledoc """
  How a composer lets go of the files waiting in it, once for every view
  that has one.
  """

  import Phoenix.LiveView, only: [cancel_upload: 3]

  @doc """
  Lets go of every file waiting in the upload `name`.

  Each file is held by a process of its own, and stays listed until the view
  hears that process end, which it cannot while it handles an event. One let
  go of twice in an event, as by a send that opens the thread it joined, is
  therefore listed still with its process ended: there is nothing left to
  cancel, and the view drops it as it hears.
  """
  @spec drop(Phoenix.LiveView.Socket.t(), atom()) :: Phoenix.LiveView.Socket.t()
  def drop(socket, name) do
    Enum.reduce(socket.assigns.uploads[name].entries, socket, fn entry, socket ->
      try do
        cancel_upload(socket, name, entry.ref)
      catch
        :exit, _ended -> socket
      end
    end)
  end
end
