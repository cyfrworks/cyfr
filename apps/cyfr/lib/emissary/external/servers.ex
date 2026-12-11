# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.External.Servers do
  @moduledoc """
  What a stored `connections` row means as a live connection.

  A connection is a name, a URL, its header templates, an optional
  timeout and an epoch; a running `Emissary.External.Server` needs those
  and the athanor it belongs to. Turning one into the other is the only
  thing both halves of the connections share — the `connections` tool
  (`Emissary.External.Provider`) builds a config to create, test or refresh
  a server, and `Emissary.External.Proxy` builds one to discover and
  dispatch its tools. They must build the same config from the same row, so
  they build it here.

  Note what this does *not* do: `server_config/2` leaves `vault:<name>`
  header templates as written. Resolving them against the vault happens
  inside `Emissary.External.Server.resolve_headers/2`, at the moment of
  the call, so a credential never sits in a config map being passed around.
  """

  alias Sanctum.Context

  @default_timeout_ms 30_000

  @doc "The default upstream call timeout for a connection whose row names none."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc """
  The keyword config `Emissary.External.ServerSupervisor.ensure_started/1`
  takes, from a stored connection: its id, name, epoch, url, header
  templates and timeout.
  """
  @spec server_config(map(), Context.t()) :: keyword()
  def server_config(%{id: id, name: name, url: url} = connection, %Context{} = ctx) do
    [
      id: id,
      name: name,
      epoch: Map.get(connection, :epoch),
      url: url,
      headers: Map.get(connection, :headers) || %{},
      timeout_ms: Map.get(connection, :timeout_ms) || @default_timeout_ms,
      instance: ctx.instance,
      athanor_id: ctx.athanor_id
    ]
  end

  @doc """
  Start the connection's process if it is not running, and return its
  tool catalogue.

  Always a typed answer: a server stopped between the two halves — a vault
  revocation, an archived athanor, a restart on a config change — is
  `{:error, {:server_exited, reason}}` and never an exit of this caller.
  """
  @spec ensure_started(map(), Context.t()) :: {:ok, [map()]} | {:error, term()}
  def ensure_started(connection, %Context{} = ctx) do
    case Emissary.External.ServerSupervisor.ensure_started(server_config(connection, ctx)) do
      {:ok, _pid} ->
        Emissary.External.Server.get_tools(ctx.instance, connection.name, ctx.athanor_id)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
