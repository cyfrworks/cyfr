# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveSocket do
  @moduledoc """
  The console's LiveView socket, mounted at `/live`: `Phoenix.LiveView.Socket`
  with two refusals. Once this node drains (`drain/0`), every connect is
  refused, on a new connection or on one already open. And a connect is
  admitted as a request is (`CyfrWeb.Ingress.admit_connect/1`: its
  listener, its `:uri`'s host, then a ticket of that CYFR's gate the
  socket's process holds for its life), or refused, as its upgrade's
  request was before the endpoint read its cookie. The socket keeps the
  instance it was admitted for (`:instance` in its assigns).

  A graceful stop marks the drain before the endpoint stops accepting
  (`Cyfr.Application.prep_stop/1`). Closing the listening port refuses a
  new connection, but the connections already open stay open through the
  drain, idle keep-alive ones included. With every
  connect refused here too, a tab that rejoins reaches another member or
  the restarted server, never the node that is stopping.
  """

  use Phoenix.LiveView.Socket

  # Read on every connect, written once per stop: a persistent term costs
  # the read nothing, and the write happens when the node is going away.
  @draining {__MODULE__, :draining}

  # `Phoenix.Socket`'s connect callback, overriding the default the `use`
  # defines; LiveView's own connect runs after it on an `{:ok, socket}`.
  # Left without `@impl`: the `use` defines `id/1` without one, and a
  # module that marks one callback must mark them all.
  def connect(_params, socket, connect_info) do
    with false <- draining?(),
         {:ok, instance} <- CyfrWeb.Ingress.admit_connect(connect_info) do
      {:ok, Phoenix.Socket.assign(socket, :instance, instance)}
    else
      _draining_or_refused -> :error
    end
  end

  @doc """
  Mark this node draining: from here on every connect is refused. Nothing
  clears the mark while the node stops; the application's start clears it
  (`undrain/0`), so a stop and a start in one VM do not leave `/live`
  refusing.
  """
  @spec drain() :: :ok
  def drain, do: :persistent_term.put(@draining, true)

  @doc "Clear the drain mark: `Cyfr.Application.start/2` calls it before the endpoint starts."
  @spec undrain() :: :ok
  def undrain do
    _existed = :persistent_term.erase(@draining)
    :ok
  end

  @doc "Whether this node is draining (`drain/0`), and so refuses every connect."
  @spec draining?() :: boolean()
  def draining?, do: :persistent_term.get(@draining, false)
end
