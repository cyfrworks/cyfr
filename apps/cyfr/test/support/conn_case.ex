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
  product issued. A sync test or module tagged `auth: :key` gets a `conn`
  that carries an API key of the test athanor's person (`with_key/1`);
  `auth: :none` or no tag gives a bare `conn`, which reaches the plug as an
  anonymous caller. `auth` on an async test raises: the person is one row,
  which concurrent sandboxes would contend for.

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
  Puts the bearer of a new API key on `conn`: a key of the person who owns
  the test athanor (`Sanctum.TestContext.owner!/0`), holding every
  permission a key may hold (`Sanctum.ApiKey.permissions/0`), made as the
  API Keys page makes one, signed in on the screen
  (`Sanctum.TestContext.signed_in!/1`) and confirmed by the person
  (`Sanctum.TestContext.create_key/2`), so the fixtures a test
  writes through `Sanctum.TestContext.local/0` are the key's athanor's. It
  replaces any Authorization header, and `recycle/1` carries it to the next
  request.
  """
  @spec with_key(Plug.Conn.t(), Prima.Instance.t()) :: Plug.Conn.t()
  def with_key(%Plug.Conn{} = conn, instance \\ Arca.Test.SuiteBoot.instance()) do
    person = Sanctum.TestContext.owner!()

    signed_in =
      Sanctum.TestContext.signed_in!(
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

    {:ok, %{api_key: key}} =
      Sanctum.TestContext.create_key(
        signed_in,
        %{
          name: "conn-case-#{System.unique_integer([:positive])}",
          scope: Enum.map(Sanctum.ApiKey.permissions(), &elem(&1, 0))
        }
      )

    Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> key)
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
  The `conn` a test's tags ask for: a key's bearer under `auth: :key`
  (`with_key/1`), a bare conn under `auth: :none` or no tag. It raises for `auth` on an async test and for any other
  `auth` value, before the setup touches the sandbox.
  """
  @spec conn_for(map()) :: Plug.Conn.t()
  def conn_for(tags) when is_map(tags) do
    if tags[:async] == true and Map.has_key?(tags, :auth) do
      raise ArgumentError,
            "`auth` is tagged on an async test: the test athanor's person is one " <>
              "row, so only a sync test may act as them"
    end

    case tags[:auth] do
      :key -> :ok
      none when none in [nil, :none] -> :ok
      other -> raise ArgumentError, "unknown `auth` tag #{inspect(other)}: use :key or :none"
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

    # The key is minted inside the sandbox the case just started, so its
    # rows go when the test does.
    conn = if tags[:auth] == :key, do: with_key(conn), else: conn

    {:ok, conn: conn}
  end
end
