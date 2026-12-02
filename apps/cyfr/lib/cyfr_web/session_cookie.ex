# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.SessionCookie do
  @moduledoc """
  The browser session's token in its cookie (`_cyfr_key`), and the CYFR
  that issued it.

  The cookie is signed with the endpoint's secret, which is the server's
  and not a CYFR's, so its signature alone does not say which CYFR it is
  for. Sign-in writes the issuing CYFR's id (`"instance"`) beside the
  token (`put/3`), and every reader takes the token only through
  `token/2`, which answers nil unless that id is the route's, before any
  lookup: a cookie one CYFR issued names no session at another, whatever
  rows the other's file holds. The session row's own address check stays
  behind it (`Sanctum.Caller`).
  """

  import Plug.Conn, only: [put_session: 3, get_session: 2]

  @token CyfrWeb.ContextGuard.session_key()
  @issuer :instance

  @doc """
  Put `token`, a session `instance` minted, in `conn`'s session, with
  `instance`'s id as its issuer. The session is the caller's to have
  renewed first (`CyfrWeb.SignInResponse`).
  """
  @spec put(Plug.Conn.t(), Prima.Instance.t(), String.t()) :: Plug.Conn.t()
  def put(%Plug.Conn{} = conn, %Prima.Instance{id: id}, token) when is_binary(token) do
    conn
    |> put_session(@token, token)
    |> put_session(@issuer, id)
  end

  @doc """
  The session token in `conn`'s session, or in a LiveView's session map,
  when the cookie was issued by `instance`'s CYFR; nil when it holds no
  token, names no issuer or names another.
  """
  @spec token(Plug.Conn.t() | map(), Prima.Instance.t()) :: String.t() | nil
  def token(%Plug.Conn{} = conn, %Prima.Instance{} = instance),
    do: issued(get_session(conn, @issuer), get_session(conn, @token), instance)

  def token(session, %Prima.Instance{} = instance) when is_map(session),
    do: issued(session[to_string(@issuer)], session[to_string(@token)], instance)

  defp issued(id, token, %Prima.Instance{id: id}) when is_binary(id) and is_binary(token),
    do: token

  defp issued(_issuer, _token, _instance), do: nil
end
