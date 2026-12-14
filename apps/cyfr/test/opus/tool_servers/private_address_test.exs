# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.PrivateAddressTest do
  @moduledoc """
  An outside MCP server's address as a person gives it on the screen
  (`PrismWeb.Ops.call_tool/3`, through the gate), validated under the
  shipped private-egress policy, which names no private address unless the
  operator sets one (`CYFR_PRIVATE_EGRESS_TARGETS`): a loopback and a
  private address are refused at every caller that validates one, `create`,
  `update` and the server's connect.
  """

  use CyfrWeb.ConnCase, async: false

  alias Sanctum.{Context, TestContext}

  @loopback "http://127.0.0.1:9/mcp"
  @private "http://10.20.30.40/mcp"

  setup do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|private-address-#{n}",
        provider: "github",
        email: "private-address#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    {:ok, session} =
      TestContext.create_session(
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
      )

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{ctx: ctx}
  end

  # The call as the console makes it for the signed-in person.
  defp screen(ctx, tool, arguments), do: PrismWeb.Ops.call_tool(ctx, tool, arguments)

  defp result!({:ok, result}), do: result |> Jason.encode!() |> Jason.decode!()

  defp refusal!({:error, reason}), do: Sanctum.Refusals.classify(reason).message

  describe "an external MCP server's address" do
    setup do
      # The shipped policy: the operator's allowlist is empty unless set
      # (config/runtime.exs reads `CYFR_PRIVATE_EGRESS_TARGETS`); the suite's
      # names loopback for its fake servers.
      Prima.Test.Env.put_app_env(:sanctum, :private_egress_targets, [])
      :ok
    end

    test "create refuses a loopback and a private address", %{ctx: ctx} do
      for url <- [@loopback, @private] do
        text =
          screen(ctx, "connections", %{
            "action" => "create",
            "name" => "relay",
            "config" => %{"url" => url}
          })
          |> refusal!()

        assert text =~ "Invalid URL: private IP"
      end

      assert {:error, :not_found} = Arca.ConnectionStorage.get(Context.actor(ctx), "relay")
    end

    test "each form of a loopback or private destination is refused at create, update and saved connect",
         %{ctx: ctx} do
      forms = [
        {@private, ["10.0.0.0/8"]},
        {"http://[::1]:9/mcp", ["::1/128"]},
        {"http://[::ffff:127.0.0.1]:9/mcp", ["127.0.0.0/8"]},
        {"http://localhost:9/mcp", ["localhost"]}
      ]

      for {{url, allowed}, n} <- Enum.with_index(forms, 1) do
        name = "form-#{n}"
        Prima.Test.Env.put_app_env(:sanctum, :private_egress_targets, [])

        text =
          screen(ctx, "connections", %{
            "action" => "create",
            "name" => name,
            "config" => %{"url" => url}
          })
          |> refusal!()

        assert text =~ "private IP", text
        Prima.Test.Env.put_app_env(:sanctum, :private_egress_targets, allowed)

        assert %{"epoch" => 1} =
                 screen(ctx, "connections", %{
                   "action" => "create",
                   "name" => name,
                   "config" => %{"url" => url}
                 })
                 |> result!()

        Prima.Test.Env.put_app_env(:sanctum, :private_egress_targets, [])

        text =
          screen(ctx, "connections", %{
            "action" => "update",
            "name" => name,
            "epoch" => 1,
            "config" => %{"url" => url}
          })
          |> refusal!()

        assert text =~ "private IP", text

        # A failed probe is a refusal, whoever asked.
        error =
          screen(ctx, "connections", %{"action" => "test", "name" => name})
          |> refusal!()

        assert error =~ "private IP", error
      end
    end

    test "update refuses them, and a saved server's connect refuses its own",
         %{ctx: ctx} do
      # Saved while the operator named loopback, as one who later removed it.
      Prima.Test.Env.put_app_env(:sanctum, :private_egress_targets, ["127.0.0.1/8"])

      assert %{"epoch" => 1, "url" => @loopback} =
               screen(ctx, "connections", %{
                 "action" => "create",
                 "name" => "relay",
                 "config" => %{"url" => @loopback}
               })
               |> result!()

      Prima.Test.Env.put_app_env(:sanctum, :private_egress_targets, [])

      for url <- [@loopback, @private] do
        text =
          screen(ctx, "connections", %{
            "action" => "update",
            "name" => "relay",
            "epoch" => 1,
            "config" => %{"url" => url}
          })
          |> refusal!()

        assert text =~ "Invalid URL: private IP"
      end

      assert {:ok, %{epoch: 1, url: @loopback}} =
               Arca.ConnectionStorage.get(Context.actor(ctx), "relay")

      # Its connect validates the saved address again, under today's policy.
      # Two checks hold this refusal: the connect's own validation and the
      # egress pin on every request it sends (`Opus.ToolServers.Server`).
      # Weakening either alone leaves the answer standing, so this proves
      # the pair, not the first check by itself.
      error =
        screen(ctx, "connections", %{"action" => "test", "name" => "relay"})
        |> refusal!()

      assert error == "private IP 127.0.0.1 blocked (resolved from 127.0.0.1)"
    end
  end
end
