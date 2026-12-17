# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.SignInResponse do
  @moduledoc """
  One transcription of an admitted sign-in to a browser response: the
  session an already-minted token names becomes the browser's cookie on a
  clean Plug session, and the browser lands on the console. Two tickets
  hand it a token: a sign-in's (`PrismWeb.PasskeyController`) and a
  protected device's unlock (`PrismWeb.DeviceUnlockController`).

  The session token travels in the cookie and nowhere else, beside the
  CYFR that issued it (`CyfrWeb.SessionCookie`).
  """

  import Plug.Conn, only: [configure_session: 2, clear_session: 1]

  @session_key CyfrWeb.ContextGuard.session_key()

  @doc """
  The Plug session key holding the Sanctum session token. This module is
  the one writer, through `CyfrWeb.SessionCookie.put/3`; the spelling is
  the guard's (`CyfrWeb.ContextGuard.session_key/0`), and every reader
  takes the token through `CyfrWeb.SessionCookie.token/2`, which answers
  it only for the CYFR that issued it.
  """
  def session_key, do: @session_key

  @doc """
  Cookie the session `token` names on a clean Plug session and land (the
  module doc): on `to:`, an athanor's page the sign-in named, where given.
  """
  @spec respond(Plug.Conn.t(), :proceed, keyword()) :: Plug.Conn.t()
  def respond(conn, :proceed, opts) do
    case Keyword.fetch!(opts, :session) do
      {:token, token} when is_binary(token) ->
        conn
        |> renew_session()
        |> CyfrWeb.SessionCookie.put(CyfrWeb.Ingress.instance!(conn), token)
        |> CyfrWeb.SafeRedirect.post_login(Keyword.get(opts, :to))
    end
  end

  # Start the authenticated session on a clean one. Whatever the browser
  # carried while anonymous — most of all Phoenix's `_csrf_token`, which is
  # the value `PasskeyController.same_browser?/2` binds a sign-in ticket to
  # — must not survive the exchange, or a session an attacker could plant on
  # this origin beforehand keeps its hold afterwards. `clear_session/1` drops
  # the data (the cookie store keeps no id to rotate) and `renew: true` moves
  # the id for a server-side store.
  defp renew_session(conn), do: conn |> configure_session(renew: true) |> clear_session()
end
