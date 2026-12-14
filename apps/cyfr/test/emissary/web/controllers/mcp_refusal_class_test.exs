# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.MCPRefusalClassTest do
  @moduledoc """
  Every JSON-RPC error `/mcp` answers carries, in `error.data` under
  `Prima.MCP.Protocol.meta_refusal_class_key/0`, the class of the refusal
  it answers: every error there is built one way
  (`Emissary.MCP.refusal_error/2`).

  The first test holds that way to it for every class of the refusal
  table, at every method, and for every reason that is also a CYFR code
  name. The second drives each place on `/mcp` that answers an error. The
  class it expects is the one the request's decision recorded, or, at a
  place that records none, the table's class for the refusal that place
  answers, so no case writes a class of its own.
  """
  use Emissary.Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Prima.MCP.{Message, Protocol}
  alias Sanctum.TestContext

  @moduletag auth: :key

  @class_key Protocol.meta_refusal_class_key()
  @wheres [:tools_call, :resources_read, :transport]

  test "the one way an error is built carries each refusal's own class" do
    for class <- Prima.Refusal.classes(), where <- @wheres do
      refusal = %Prima.Refusal{class: class, reason: {:probe, class}, message: "probe"}
      assert {code, "probe", data} = Emissary.MCP.refusal_error(refusal, where: where)
      assert Message.code?(code)
      assert data == %{@class_key => Atom.to_string(class)}
    end

    # A reason that is also a code name answers with that code, its class
    # beside it.
    for reason <- Map.keys(Message.cyfr_error_codes()),
        Sanctum.Refusals.known?(reason),
        where <- @wheres do
      assert {^reason, _message, data} = Emissary.MCP.refusal_error(reason, where: where)
      assert data == %{@class_key => Atom.to_string(Sanctum.Refusals.classify(reason).class)}
    end
  end

  test "every place on /mcp that answers an error carries the class of the refusal it answers",
       %{conn: conn} do
    anonymous = delete_req_header(conn, "authorization")

    wrong_key =
      put_req_header(anonymous, "authorization", "Bearer cyfr_sk_" <> String.duplicate("x", 43))

    caps = Protocol.meta_client_capabilities_key()
    version = Protocol.meta_protocol_version_key()

    # `{place, refusal answered where the place records no decision,
    # request}`, one per place that answers an error.
    places = [
      {"an unknown built-in tool", nil, &tool(&1, "no_such_tool", %{})},
      {"an absent outside tool", nil, &tool(&1, "absent:echo", %{})},
      {"a call that names no tool", nil, &rpc(&1, "tools/call", %{"arguments" => %{}})},
      {"a read that names no resource", nil, &rpc(&1, "resources/read", %{})},
      {"a read whose resource is no string", nil, &rpc(&1, "resources/read", %{"uri" => 7})},
      {"an unknown method", nil, &rpc(&1, "example/unknown", %{})},
      {"a cursor this server never issued", :invalid_params,
       &rpc(&1, "tools/list", %{"cursor" => "not-a-cursor"})},
      {"a message of another JSON-RPC version", :invalid_request,
       &mcp_post(&1, %{"jsonrpc" => "1.0", "id" => 17, "method" => "tools/list"})},
      {"a withdrawal with nothing waiting", {:not_found, "confirmation", "ref"},
       &rpc(&1, "tools/call", %{"name" => "key", "arguments" => %{"action" => "list"}}, %{
         Protocol.meta_confirmation_id_key() => "cnf_" <> String.duplicate("A", 43),
         Protocol.meta_confirmation_withdraw_key() => true
       })},
      {"a permission the key lacks", nil,
       fn _conn ->
         tool(scoped(conn), "connections", %{"action" => "get", "name" => "example"})
       end},
      {"client capabilities that are no object", nil, &rpc(&1, "tools/list", %{}, %{caps => []})},
      {"a protocol version unlike its header", nil,
       &rpc(&1, "tools/list", %{}, %{version => "1999-01-01"})},
      {"an unsupported protocol version", nil, &unsupported_version/1},
      {"a body that is no JSON", nil, &mcp_post_as_is(&1, ~s({"jsonrpc":"2.0","id":7,))},
      {"a body of another media type", nil,
       &(&1 |> put_req_header("content-type", "text/plain") |> mcp_post_as_is("tools/list"))},
      {"a batch", nil,
       &mcp_post_as_is(&1, [
         %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"},
         %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}
       ])},
      {"a GET", nil, &Phoenix.ConnTest.dispatch(&1, CyfrWeb.Endpoint, :get, "/mcp")},
      {"an origin refused", nil,
       &(&1 |> put_req_header("origin", "https://unrelated.example") |> ping())},
      {"a key that is no key", nil, fn _conn -> ping(wrong_key) end},
      {"a listen with no credential", nil,
       fn _conn ->
         rpc(anonymous, "subscriptions/listen", %{
           "notifications" => %{"toolsListChanged" => true}
         })
       end},
      # Last: the ceiling it sets holds for the rest of the test.
      {"the transport's rate limit", nil, &rate_limited/1}
    ]

    for {place, unrecorded, request} <- places do
      response = request.(conn)
      body = Jason.decode!(response.resp_body)
      assert %{"error" => %{"data" => data}} = body, "#{place} answered #{inspect(body)}"

      expected =
        case recorded(response) do
          [class] -> class
          [] when unrecorded != nil -> Atom.to_string(Sanctum.Refusals.classify(unrecorded).class)
          other -> flunk("#{place} recorded #{inspect(other)} and names no refusal")
        end

      assert data == %{@class_key => expected}, "#{place} answered #{inspect(body)}"
    end
  end

  defp rpc(conn, method, params, meta \\ %{}) do
    mcp_post(
      conn,
      %{"jsonrpc" => "2.0", "id" => 17, "method" => method, "params" => params},
      meta
    )
  end

  defp tool(conn, name, arguments),
    do: rpc(conn, "tools/call", %{"name" => name, "arguments" => arguments})

  defp ping(conn), do: tool(conn, "system", %{"action" => "status"})

  # Header and `_meta` agree on a version this server does not speak.
  defp unsupported_version(conn) do
    conn
    |> put_req_header("mcp-protocol-version", "1999-01-01")
    |> put_req_header("mcp-method", "tools/list")
    |> mcp_post_as_is(%{
      "jsonrpc" => "2.0",
      "id" => 17,
      "method" => "tools/list",
      "params" => %{
        "_meta" => %{
          Protocol.meta_protocol_version_key() => "1999-01-01",
          Protocol.meta_client_info_key() => %{"name" => "test", "version" => "0.0.0"},
          Protocol.meta_client_capabilities_key() => %{}
        }
      }
    })
  end

  # From an address of its own, so only its own two requests count.
  defp rate_limited(conn) do
    Cyfr.Test.Settings.machine(:mcp_rate_limit_max, 1)
    conn = %{conn | remote_ip: client_address()}
    assert ping(conn).status == 200
    ping(conn)
  end

  # A key of the person's own athanor holding `execute` alone.
  defp scoped(conn) do
    {person, user} = TestContext.person!(TestContext.local(:prism))
    ctx = TestContext.issuer!(%{person | athanor_id: Sanctum.Test.People.athanor!(user).id})
    {:ok, %{api_key: key}} = TestContext.create_key(ctx, %{name: "scoped", scope: ["execute"]})
    put_req_header(conn, "authorization", "Bearer " <> key)
  end

  # The refusal classes the request's decisions recorded.
  defp recorded(response) do
    case get_resp_header(response, "x-request-id") do
      [request_id] ->
        # arca:unscoped-ok this request's own decisions, a refusal before any tenant among them.
        Arca.Repo.all(
          from d in Arca.Schemas.DecisionLog,
            where: d.request_id == ^request_id,
            select: d.refusal_class
        )

      [] ->
        []
    end
  end
end
