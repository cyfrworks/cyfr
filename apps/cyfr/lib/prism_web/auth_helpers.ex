# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AuthHelpers do
  @moduledoc """
  The console's reading of `Sanctum.Caller`'s refusals: one decision table
  every surface renders its own way, the sign-in path, and the socket's
  client address. Establishing and keeping a caller current is
  `CyfrWeb.ContextGuard`'s.
  """

  alias Sanctum.Caller

  @doc """
  The canonical disposition for a session refusal — one decision table
  for every surface. How a surface renders it stays local: a LiveView
  gate redirects, a binary endpoint answers a status, and the topbar —
  a nested layout LiveView that renders on every page and cannot
  meaningfully redirect — degrades to its signed-out shape.

    * `:sign_in` — no session, or one denied or revoked since it was
      minted: back through the door.
    * `:no_workspace` — signed in, but nowhere to work.
    * `:unavailable` — a transient failure reading who the person is, or
      a remote person's identity that could not be confirmed fresh: say
      so; never bounce them into a claim or sign-in they did not earn.
  """
  @spec disposition(Caller.refusal()) :: :sign_in | :no_workspace | :unavailable
  def disposition({:denied, _ctx}), do: :sign_in
  def disposition(reason) when reason in [:unavailable, :identity_stale], do: :unavailable

  def disposition(reason) when reason in [:no_athanor, :not_member, :archived, :not_found],
    do: :no_workspace

  def disposition(_), do: :sign_in

  @doc """
  The client address behind a LiveView socket, for the anonymous flows
  that must budget by IP themselves.

  The `/live` socket is handled by `CyfrWeb.Endpoint` before the
  router, so it passes no rate-limit plug: a LiveView that starts a device
  flow (sign-in, the registry appeal) is the only thing standing between
  one address and the server-wide budget. `connect_info` is readable only
  during `mount/3`, and only on the connected mount — the static render
  answers `"0.0.0.0"`, which no flow can reach, since starting one takes a
  click on a live socket.

  One spelling for both call sites: the hop rules live in
  `Sanctum.ClientIp` and the assembly of the two `connect_info` keys they
  need lives here, rather than once per LiveView.
  """
  @spec socket_client_ip(Phoenix.LiveView.Socket.t()) :: String.t()
  def socket_client_ip(socket) do
    if Phoenix.LiveView.connected?(socket) do
      Sanctum.ClientIp.from_connect_info(%{
        peer_data: Phoenix.LiveView.get_connect_info(socket, :peer_data),
        x_headers: Phoenix.LiveView.get_connect_info(socket, :x_headers)
      })
    else
      "0.0.0.0"
    end
  end

  @doc """
  Every binding this browser's session cookie holds: its forgery token,
  and its session by its row key (`Sanctum.Session.token_hash/1`), never
  its token, since a socket's assigns print in its crash reports; a
  cookie another CYFR issued holds none here (`CyfrWeb.SessionCookie.token/2`).
  """
  def bindings(session, instance) do
    token = CyfrWeb.SessionCookie.token(session, instance)

    [{:browser, session["_csrf_token"]}] ++
      if(is_binary(token) and token != "",
        do: [{:session, Sanctum.Session.token_hash(token)}],
        else: []
      )
  end

  @doc """
  The person whose session `bindings` holds, on the public pages that
  read a browser's sign-in (`PrismWeb.LoginLive`, `PrismWeb.InviteLive`):
  the session read from the store as a holder of its row key reads it
  (`Sanctum.Session.load_by_hash/3`), then established at the page's
  entry, through the console's door (`Prima.Via`), and held to the
  person's standing as a session is.
  """
  def session_caller(instance, bindings, entry, peer) do
    with {:session, hash} <- List.keyfind(bindings, :session, 0, {:error, :unauthenticated}),
         {:ok, stored} <- stored_session(instance, hash),
         {:ok, ctx} <-
           Sanctum.Caller.establish_context(stored, entry: entry, peer: peer, via: :screen) do
      Sanctum.Caller.revalidate_session(ctx)
    end
  end

  defp stored_session(instance, hash) do
    case Sanctum.Session.load_by_hash(instance, hash, :screen) do
      {:ok, ctx} -> {:ok, ctx}
      {:error, :invalid_session} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc "The one spelling of the sign-in path."
  def sign_in_path, do: "/login"
end
