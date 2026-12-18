# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.PasskeyController do
  @moduledoc """
  A sign-in's last hop: the sign-in page (`PrismWeb.LoginLive`) took the
  account pages' answer, which minted the session (`Sanctum.SignIn`), and
  hands a one-time ticket to `GET /auth/passkey/complete/:ticket`, which
  sets the cookie session and routes as every sign-in does
  (`CyfrWeb.SignInResponse`). No request chooses where a ticket lands.

  The ticket is taken in one operation, so of two requests presenting it
  only one finds it, and it is spent whichever way the check goes. It is
  bound to the browser that started the sign-in, through the session's
  forgery token, so a ticket handed to another browser signs no one in,
  and to the entry its page came in by (`Sanctum.ClientIp.ingress/1`), so
  one presented at the server's other address sets no cookie there.
  """

  use PrismWeb, :controller

  require Logger

  alias CyfrWeb.SignInResponse

  @doc "Set the cookie session a sign-in minted (the module doc)."
  def complete(conn, %{"ticket" => ticket})
      when is_binary(ticket) and byte_size(ticket) > 0 and byte_size(ticket) <= 64 do
    case Arca.Cache.take(ticket_key(CyfrWeb.Ingress.instance!(conn), ticket)) do
      {:ok, %{session_token: token} = payload} when is_binary(token) ->
        cond do
          not same_browser?(conn, payload) ->
            Logger.warning(
              "[PasskeyController] passkey ticket presented by a different browser than the " <>
                "one that signed in — refusing"
            )

            refused(
              conn,
              403,
              "That sign-in was started in a different browser. Please sign in again."
            )

          not same_entry?(conn, payload) ->
            Logger.warning(
              "[PasskeyController] passkey ticket presented at another entry than the one " <>
                "that signed in — refusing"
            )

            refused(
              conn,
              403,
              "That sign-in was started at another address of this CYFR. Please sign in again."
            )

          true ->
            SignInResponse.respond(conn, :proceed,
              session: {:token, token},
              to: Map.get(payload, :to)
            )
        end

      _missing ->
        refused(conn, 404, "That sign-in expired. Please try again.")
    end
  end

  def complete(conn, _params), do: refused(conn, 404, "That sign-in expired. Please try again.")

  @doc """
  The cache key of a sign-in's ticket at `instance`: a CYFR's cache row,
  its CYFR's id first, so a ticket minted at one CYFR is found, and taken,
  at no other's address.
  """
  @spec ticket_key(Prima.Instance.t(), String.t()) ::
          {String.t(), {:login_passkey_ticket, String.t()}}
  def ticket_key(%Prima.Instance{id: id}, ticket) when is_binary(ticket),
    do: {id, {:login_passkey_ticket, ticket}}

  defp same_browser?(conn, %{browser_binding: binding}) when is_binary(binding) do
    case get_session(conn, "_csrf_token") do
      current when is_binary(current) and current != "" ->
        Plug.Crypto.secure_compare(current, binding)

      _ ->
        false
    end
  end

  defp same_browser?(_conn, _payload), do: false

  defp same_entry?(conn, %{entry: entry}) when entry in [:loopback, :proxy, :tunnel],
    do: Sanctum.ClientIp.ingress(conn) == entry

  defp same_entry?(_conn, _payload), do: false

  # A sign-in refused here is the request's refused decision, recorded
  # once under its sentence with no person or athanor
  # (`CyfrWeb.Plugs.CallIdentity.refused/3`), and the browser goes back to
  # the sign-in page.
  defp refused(conn, status, message) do
    conn
    |> CyfrWeb.Plugs.CallIdentity.refused(status, message)
    |> put_flash(:error, message)
    |> redirect(to: "/login")
  end
end
