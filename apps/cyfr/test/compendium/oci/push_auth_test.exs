# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.PushAuthTest do
  @moduledoc """
  Verifies that OCI requests carry the caller's push token.

  Authenticated uploads carry the caller's bearer token; anonymous requests carry no credentials.

  `Transport.request` takes `ctx` as its required first argument, so the
  compiler holds every `Blob` and `Client` call site to supplying it; these
  tests cover that the chokepoint then attaches the header.
  """
  use ExUnit.Case, async: false

  alias Compendium.OCI.{Reference, Transport}
  alias Compendium.Registry.CredentialStore
  alias Cyfr.Test.HTTPStub
  alias Sanctum.Context

  @user "oci_push_auth_test_user"
  @namespace "alice"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    stub = HTTPStub.open()
    # A loopback registry is reached over http (`Compendium.RegistryHost.base_url/1`),
    # so the stub answers it.
    registry = "localhost:#{stub.port}"
    ref = %Reference{registry: registry, repository: "#{@namespace}/r/foo", tag: "1.0.0"}

    # No manual cleanup: the shared SQL sandbox rolls back the stored
    # credential when the test ends.
    {:ok, stub: stub, registry: registry, ref: ref}
  end

  defp ctx do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: @user,
      athanor_id: "ath_test",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      namespace: @namespace,
      authenticated: true,
      via: :screen
    )
  end

  test "a write request carries Bearer <push_token> when ctx holds a credential", c do
    %{stub: stub, registry: registry, ref: ref} = c

    :ok =
      CredentialStore.put_push_token(ctx(), registry, @namespace, "cyfr_pt_push_test", "personal")

    test_pid = self()
    path = "/v2/#{ref.repository}/manifests/#{ref.tag}"

    HTTPStub.expect_once(stub, "PUT", path, fn conn ->
      send(test_pid, {:auth, Plug.Conn.get_req_header(conn, "authorization")})
      Plug.Conn.resp(conn, 201, "")
    end)

    assert {:ok, 201, _headers, _body} =
             Transport.request(
               ctx(),
               :put,
               path,
               ref,
               [{"content-type", "application/json"}],
               "{}"
             )

    assert_received {:auth, ["Bearer cyfr_pt_push_test"]}
  end

  test "a request with nil ctx carries no Authorization header (anonymous read)", c do
    %{stub: stub, ref: ref} = c
    test_pid = self()
    path = "/v2/#{ref.repository}/tags/list"

    HTTPStub.expect_once(stub, "GET", path, fn conn ->
      send(test_pid, {:auth, Plug.Conn.get_req_header(conn, "authorization")})

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(200, ~s({"tags":[]}))
    end)

    assert {:ok, 200, _headers, _body} = Transport.request(nil, :get, path, ref)

    assert_received {:auth, []}
  end
end
