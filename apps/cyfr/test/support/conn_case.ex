# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.ConnCase do
  @moduledoc """
  The case template for tests that send requests through
  `CyfrWeb.Endpoint`: it imports `Phoenix.ConnTest`, `Plug.Conn` and the
  verified routes, builds the case's `conn` from its tags (`conn_for/1`),
  and starts the case's sandbox owner (`Cyfr.Test.Sandbox.setup!/1`,
  shared unless the case is async), so every write the case makes is
  rolled back when it ends.

  ## Authentication

  A request is authenticated only when it carries a credential the
  product issued. A sync test or module tagged `auth: :person` gets a
  `conn` that carries a session of the test athanor's person
  (`authenticate_as/1`); `auth: :none` or no tag gives a bare `conn`,
  which reaches the plug as an anonymous caller. `auth` on an async test
  raises: the person is one row, which concurrent sandboxes would contend
  for.

  The `conn` carries the endpoint's `secret_key_base`, as the endpoint
  sets it on every request it serves, so a test that calls a plug or a
  controller action directly signs and encrypts cookies as a request does.

  ## Its CYFR

  A request the case sends reaches the endpoint past every listener, so
  the endpoint's test seam admits it for the CYFR its route resolves to,
  as the ingress would (`CyfrWeb.Endpoint`): the suite's on the loopback
  listener, the case's default. A test of two CYFRs (`Cyfr.Test.Instances`,
  with `route_hosts!/0` installed) sends a request to either through
  `at/2`, which puts it on the proxy listener at that CYFR's host. A test
  that calls a plug or a LiveView directly puts the CYFR on the conn
  itself (`admitted/2`).
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint CyfrWeb.Endpoint

      use CyfrWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import CyfrWeb.ConnCase
    end
  end

  @doc """
  Puts the bearer of a new session on `conn`: a session of the person who
  owns the test athanor (`Sanctum.TestContext.owner!/0`), focused there,
  minted by `Sanctum.Session.create/2` as a sign-in mints one, so the
  fixtures a test writes through `Sanctum.TestContext.local/0` are the
  signed-in person's athanor's. It replaces any Authorization header, and
  `recycle/1` carries it to the next request.
  """
  @spec authenticate_as(Plug.Conn.t(), Prima.Instance.t()) :: Plug.Conn.t()
  def authenticate_as(%Plug.Conn{} = conn, instance \\ Arca.Test.SuiteBoot.instance()) do
    person = Sanctum.TestContext.owner!()

    {:ok, %{token: token}} =
      Sanctum.TestContext.create_session(
        Sanctum.Context.build(
          instance: instance,
          user_id: person.id,
          provider: "local",
          athanor_id: Sanctum.TestContext.athanor_id(),
          permissions: Sanctum.Context.person_permissions(),
          auth_method: :session,
          via: :screen
        )
      )

    Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token)
  end

  @doc """
  `conn` sent to `side`'s CYFR of the two `Cyfr.Test.Instances` holds: on
  the proxy listener, at that CYFR's host, which the test resolver
  (`Cyfr.Test.Instances.route_hosts!/0`) routes to it. A CYFR the conn
  was admitted for before (`admitted/2`, a sign-in's) is taken off it, so
  the seam admits the one its new route reaches.
  """
  @spec at(Plug.Conn.t(), Cyfr.Test.Instances.side()) :: Plug.Conn.t()
  def at(%Plug.Conn{} = conn, side) when side in [:a, :b] do
    host = Cyfr.Test.Instances.host(side)

    # The request's host is `conn.host`, which the test adapter sends as
    # the Host header; Plug refuses a host put as a request header. The
    # admitted CYFR is the private key `CyfrWeb.Ingress.put_instance/2`
    # writes.
    %{conn | host: host, private: Map.delete(conn.private, :cyfr_instance)}
    |> Sanctum.ClientIp.put_ingress(:proxy)
  end

  @doc """
  `conn` admitted for `instance`, as the ingress admits a request for the
  CYFR its route names: for a test that calls a plug, a controller action
  or a LiveView's mount directly, past the endpoint and its seam.
  """
  @spec admitted(Plug.Conn.t(), Prima.Instance.t()) :: Plug.Conn.t()
  def admitted(%Plug.Conn{} = conn, instance \\ Arca.Test.SuiteBoot.instance()),
    do: CyfrWeb.Ingress.put_instance(conn, instance)

  @doc """
  The `conn` a test's tags ask for: a session's bearer under
  `auth: :person` (`authenticate_as/1`), a bare conn under `auth: :none`
  or no tag. It raises for `auth` on an async test and for any other
  `auth` value, before the setup touches the sandbox.
  """
  @spec conn_for(map()) :: Plug.Conn.t()
  def conn_for(tags) when is_map(tags) do
    if tags[:async] == true and Map.has_key?(tags, :auth) do
      raise ArgumentError,
            "`auth` is tagged on an async test: the test athanor's person is one " <>
              "row, so only a sync test may sign in as them"
    end

    case tags[:auth] do
      :person -> :ok
      none when none in [nil, :none] -> :ok
      other -> raise ArgumentError, "unknown `auth` tag #{inspect(other)}: use :person or :none"
    end

    # Through the loopback listener, as a request on the server's own
    # machine comes (`CyfrWeb.Ingress`), so a plug the test calls itself reads
    # the listener's tag as the endpoint's would.
    conn = %{
      Phoenix.ConnTest.build_conn()
      | secret_key_base: Application.fetch_env!(:cyfr, CyfrWeb.Endpoint)[:secret_key_base]
    }

    Sanctum.ClientIp.put_ingress(conn, :loopback)
  end

  setup tags do
    conn = conn_for(tags)
    Cyfr.Test.Sandbox.setup!(tags)

    # The session is minted inside the sandbox the case just started, so
    # its rows go when the test does.
    conn = if tags[:auth] == :person, do: authenticate_as(conn), else: conn

    {:ok, conn: conn}
  end
end
