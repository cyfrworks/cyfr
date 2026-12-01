# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.ControlPlaneOwnership do
  @moduledoc """
  Refuses every request while this server's opening does not hold its
  file's lease (`Arca.ControlPlane.held?/0`): a lease that lapsed
  unrenewed means a successor may hold the row, and a request served here
  could accept a turn or admit an execution that the successor also
  admits. The check is a term read and an integer comparison, which is
  what lets it sit on every request. Health stays reachable so a probe
  can see the state instead of a bare 503.

  The ingress refuses first (`CyfrWeb.Ingress`): its gate admits nothing
  once the lease's countdown has run out, so this plug refuses only a
  request whose countdown ran out between its ticket and here.

  It sits in the endpoint before any pipeline, so a refusal here is an
  admission refusal with no identity minted yet: it mints the request
  and call ids itself (`CyfrWeb.Plugs.CallIdentity.mint/1`) and the
  renderer records the decision — class `not_owner`, no actor, a null
  tenant. A request it passes it leaves unminted.
  """

  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: ["api", "health" | _]} = conn, _opts), do: conn

  def call(conn, _opts) do
    if Arca.ControlPlane.held?() do
      conn
    else
      conn
      |> CyfrWeb.Plugs.CallIdentity.mint()
      |> put_resp_header("retry-after", "5")
      |> CyfrWeb.ApiError.halt(
        503,
        :control_plane_lost,
        nil
      )
    end
  end
end
