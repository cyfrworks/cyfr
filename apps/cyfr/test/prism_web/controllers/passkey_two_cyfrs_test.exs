# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.PasskeyTwoCyfrsTest do
  @moduledoc """
  A sign-in's ticket (`PrismWeb.PasskeyController`) with two CYFRs open in
  one BEAM (`Cyfr.Test.Instances`): the cache is the server's, and the
  ticket's key names the CYFR its sign-in was made at, so a ticket minted
  at A is found, and taken, at no other's address, and still completes
  at A.
  """

  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import CyfrWeb.ConnCase, only: [at: 2]
  import Plug.Conn, only: [get_session: 2]

  alias Cyfr.Test.Instances

  @endpoint CyfrWeb.Endpoint

  @moduletag :capture_log

  @binding "csrf-of-the-signing-browser"

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup tags do
    Instances.checkout!(tags)
    Instances.route_hosts!()
    Arca.Cache.init()
    :ok
  end

  defp complete(side, ticket) do
    build_conn()
    |> at(side)
    |> init_test_session(%{"_csrf_token" => @binding})
    |> get("/auth/passkey/complete/" <> ticket)
  end

  test "a ticket minted at A redeems nothing at B, and completes at A" do
    ticket = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    key = PrismWeb.PasskeyController.ticket_key(Instances.a(), ticket)

    Arca.Cache.put(
      key,
      %{session_token: "tok-of-a", browser_binding: @binding, entry: :proxy},
      60_000
    )

    at_b = complete(:b, ticket)
    assert redirected_to(at_b) == "/login"
    assert get_session(at_b, CyfrWeb.ContextGuard.session_key()) == nil

    # B took nothing: the ticket is A's still.
    assert {:ok, %{session_token: "tok-of-a"}} = Arca.Cache.get(key)

    at_a = complete(:a, ticket)
    assert redirected_to(at_a) == "/"
    assert get_session(at_a, CyfrWeb.ContextGuard.session_key()) == "tok-of-a"
  end
end
