# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.SafeRedirect do
  @moduledoc """
  Single source of truth for where a browser flow lands.

  Completed console sign-in flows land on the fixed console root, or on
  the page of the person's own athanor a sign-in names for them, a path
  the server made (`/a/…`), never one a browser handed in.
  """

  import Phoenix.Controller, only: [redirect: 2]

  @doc "Issue the post-login redirect on `conn`, to `to` where it is an athanor's page."
  @spec post_login(Plug.Conn.t(), String.t() | nil) :: Plug.Conn.t()
  def post_login(conn, to \\ nil)

  # An athanor's page: `/a/` and segments, none empty and none a step up,
  # and a query, so it names a page of this origin and no other.
  @page ~r{\A/a(/[^/\\?#]+)+(\?[^#\\]*)?\z}

  def post_login(conn, to) when is_binary(to) do
    if Regex.match?(@page, to) and ".." not in String.split(to, "/"),
      do: redirect(conn, to: to),
      else: redirect(conn, to: "/")
  end

  def post_login(conn, _to), do: redirect(conn, to: "/")
end
