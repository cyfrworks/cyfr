# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.McpListenSlotReleaseTest do
  use Emissary.Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  @moduletag auth: :person

  test "a listen refused by stream admission frees its slot before the next request", %{
    conn: conn
  } do
    Cyfr.Test.Settings.put("mcp_subscription_max_concurrent", 1)
    Cyfr.Test.Settings.put("mcp_subscription_max_ms", 50)
    on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)

    # The lease can be lost after the ingress admitted the request.
    # Separate authentication from controller dispatch to put that loss
    # between them; the conn is admitted for the suite's CYFR as the
    # ingress admits one.
    authenticated =
      conn
      |> CyfrWeb.ConnCase.admitted()
      |> CyfrWeb.Plugs.CallIdentity.call([])
      |> CyfrWeb.Plugs.Authenticate.call(
        CyfrWeb.Plugs.Authenticate.init(via: :mcp, errors: Emissary.Web.MCPError)
      )

    refute authenticated.halted
    assert authenticated.assigns.context.authenticated
    assert is_binary(authenticated.assigns.context.session_token_hash)

    test = self()
    lost = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        lost,
        [:cyfr, :sanctum, :decision, :lost],
        fn _event, measurements, metadata, _config ->
          send(test, {:lost, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(lost) end)
    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)
    first = Emissary.Web.MCPController.handle(authenticated, message())

    assert first.status == 400

    assert json_response(first, 400)["error"]["code"] ==
             Prima.MCP.Message.error_code(:not_owner)

    assert [request_id] = get_resp_header(first, "x-request-id")

    # Made without the slot, the refusal writes nothing to the file this
    # member no longer holds: it is counted lost, and no row is written.
    assert_receive {:lost, %{count: 1}, %{stage: :append}}, 1_000

    assert [] =
             Arca.Repo.all(
               from(d in Arca.Schemas.DecisionLog,
                 where: d.request_id == ^request_id,
                 select: %{tool: d.tool, admission: d.admission}
               )
             )

    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)

    # Keep both the credential and the HTTP process, which own the slot.
    second = first |> recycle() |> mcp_post(message())

    assert second.status == 200,
           "the refused listen kept its slot and blocked the next request: " <>
             inspect(second.resp_body)
  end

  defp message do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "subscriptions/listen",
      "params" => %{"notifications" => %{"toolsListChanged" => true}}
    }
  end
end
