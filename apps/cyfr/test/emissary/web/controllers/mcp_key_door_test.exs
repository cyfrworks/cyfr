# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.MCPKeyDoorTest do
  @moduledoc """
  `/mcp` as a person's client speaks to it: under the person's API key,
  each request's body sent as bytes.

  A key issued over `/mcp` asks for the person's confirmation, is minted
  once they prove it and the client repeats the call, and then
  authenticates a request of its own. A change only a person makes is
  refused to a key, whatever it holds: the person makes it on the screen.
  """

  use Emissary.Web.ConnCase, async: false

  alias Sanctum.{Context, TestContext}

  @confirmation "cyfr/confirmationId"

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|mcp-door-#{n}",
        provider: "github",
        email: "mcp-door#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    authenticator = TestContext.passkey!(user.id)
    {:ok, %{api_key: key}} = TestContext.create_key(ctx, %{name: "client", scope: ["admin"]})

    %{
      ctx: ctx,
      authenticator: authenticator,
      as_key: put_req_header(conn, "authorization", "Bearer #{key}")
    }
  end

  defp call(conn, name, arguments, meta \\ %{}) do
    conn
    |> recycle()
    |> mcp_post(
      %{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      },
      meta
    )
  end

  # The call as a person's client makes it under their key: asked,
  # answered the confirmation signal, proven by the person, repeated under
  # its id.
  defp confirmed_call(conn, %{ctx: ctx, authenticator: authenticator}, name, arguments) do
    assert %{
             "error" => %{
               "data" => %{"tag" => "confirmation_required", "payload" => %{"id" => id}}
             }
           } =
             json_response(call(conn, name, arguments), 400)

    TestContext.prove!(ctx, id, authenticator)
    call(conn, name, arguments, %{@confirmation => id})
  end

  defp result!(conn) do
    assert %{"result" => %{"content" => [%{"text" => text}]} = result} = json_response(conn, 200)
    refute result["isError"], text
    Jason.decode!(text)
  end

  describe "a key issued over /mcp" do
    test "is minted once the person confirms it, and then authenticates a request of its own",
         %{as_key: as_key} = seat do
      key =
        as_key
        |> confirmed_call(seat, "key", %{
          "action" => "create",
          "name" => "laptop",
          "scope" => ["admin"]
        })
        |> result!()

      assert %{"api_key" => "cyfr_" <> _ = api_key, "name" => "laptop"} = key

      as_laptop =
        as_key
        |> delete_req_header("authorization")
        |> put_req_header("authorization", "Bearer #{api_key}")

      listed = as_laptop |> call("key", %{"action" => "list"}) |> result!()
      assert Enum.any?(listed["keys"], &(&1["name"] == "laptop"))

      # Without it the same request is refused: the key is what admitted it.
      refused =
        as_key
        |> delete_req_header("authorization")
        |> call("key", %{"action" => "list"})

      assert %{"error" => %{"message" => "Unauthorized: tool 'key' requires authentication"}} =
               json_response(refused, 401)
    end
  end

  describe "a change only a person makes" do
    test "is refused to a key holding the permission it names, and makes nothing",
         %{as_key: as_key, ctx: ctx} do
      refused =
        call(as_key, "connections", %{
          "action" => "create",
          "name" => "relay",
          "config" => %{"url" => "https://mcp.example.com/mcp"}
        })

      assert %{"error" => %{"message" => message, "data" => data}} = json_response(refused, 403)
      assert data == %{"cyfr/refusalClass" => "forbidden"}
      assert message == Sanctum.Consent.Authz.message({:surface_not_permitted, :api_key})
      assert {:error, :not_found} = Arca.ConnectionStorage.get(Context.actor(ctx), "relay")
    end
  end
end
