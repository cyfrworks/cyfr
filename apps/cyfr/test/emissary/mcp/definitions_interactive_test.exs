# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.MCP.DefinitionsInteractiveTest do
  @moduledoc """
  A definition binds vault entries to what a program runs or where a
  connection sends them, so `connections.create`, `connections.update`,
  `programs.create` and `programs.update` are an interactive session's
  acts: an admin API key is refused at the dispatch gate and is not shown
  them in `tools/list`, a running chain reaches no action of either tool,
  and a signed-in person defines and changes connections. Opening a program
  on a terminal (`open`, a process made with the row's folder and
  environment), resetting a kept folder (`reset_home`, the person's files
  gone), and installing, updating and signing in a program (`upgrade`,
  `sign_in`, `sign_in_code`) are a person's acts too. The actions that
  operate a saved program or connection keep their admin posture.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Visibility

  # Each tool, its declaring module, its defining (interactive) actions and
  # its operating ones.
  @families [
    {"connections", Emissary.External.Provider, ~w(create update),
     ~w(delete list get test refresh enable disable)},
    {"programs", Opus.Programs.Operations,
     ~w(create update open reset_home upgrade sign_in sign_in_code),
     ~w(delete list get test refresh enable disable restart)}
  ]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  defp admin_key(ctx, permissions) do
    %{
      ctx
      | auth_method: :api_key,
        permissions: MapSet.new(permissions)
    }
  end

  defp http_config(entry, url \\ "https://127.0.0.1:9/mcp") do
    %{"url" => url, "headers" => %{"Authorization" => "Bearer vault:#{entry}"}}
  end

  # An entry a definition at `http_config/1`'s URL may name: its
  # destination covers that URL.
  defp entry!(ctx, name) do
    {:ok, _} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        fields: %{"token" => "t-" <> name},
        destination: %{"hosts" => ["127.0.0.1"], "port" => 9}
      })
  end

  defp program_config(entry) do
    %{"command" => "node relay.js", "env" => %{"TOKEN" => "vault:#{entry}"}}
  end

  defp config_for("connections", entry), do: http_config(entry)
  defp config_for("programs", entry), do: Map.put(program_config(entry), "talk", "mcp")

  defp shown_actions(ctx, tool) do
    Sanctum.Catalog.list_tools()
    |> Visibility.filter_for_context(ctx)
    |> Enum.find(&(&1["name"] == tool))
    |> get_in(["inputSchema", "properties", "action", "enum"])
    |> Enum.sort()
  end

  test "defining a program or a connection is interactive and admin; operating one is " <>
         "admin alone" do
    for {tool, provider, defining, operating} <- @families do
      actions = provider.definition().annotations.actions

      for action <- defining do
        assert actions[action].consent == :interactive, "#{tool}.#{action} is not interactive"
        assert actions[action].permission == :admin
      end

      for action <- operating do
        refute Map.has_key?(actions[action], :consent),
               "#{tool}.#{action} declares a consent class"
      end

      for action <- defining ++ operating do
        assert actions[action].planes == [:external]
      end
    end
  end

  test "an admin API key cannot define or change a program or a connection, whatever its " <>
         "permissions",
       %{ctx: ctx} do
    entry!(ctx, "saved-token")

    {:ok, _saved} =
      Sanctum.Gate.call_external("connections", ctx, %{
        "action" => "create",
        "name" => "saved",
        "config" => http_config("saved-token")
      })

    for permissions <- [[:admin], [:*]] do
      key = admin_key(ctx, permissions)

      calls = [
        {"connections",
         %{"action" => "create", "name" => "relay-http", "config" => http_config("prod-db")}},
        {"connections",
         %{
           "action" => "update",
           "name" => "saved",
           "epoch" => 1,
           "config" => http_config("prod-db")
         }},
        {"programs",
         %{
           "action" => "create",
           "name" => "relay-program",
           "config" => config_for("programs", "prod-db")
         }},
        {"programs",
         %{
           "action" => "update",
           "name" => "relay-program",
           "epoch" => 1,
           "config" => program_config("prod-db")
         }}
      ]

      for {tool, args} <- calls do
        assert {:error,
                %Prima.Refusal{
                  stage: :admission,
                  reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
                }} = Sanctum.Gate.call_external(tool, key, args),
               "#{tool}.#{args["action"]} answered an API key"
      end
    end

    actor = Sanctum.Context.actor(ctx)
    assert {:error, :not_found} = Arca.ConnectionStorage.get(actor, "relay-http")
    assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "relay-program")
    assert {:ok, %{epoch: 1} = saved} = Arca.ConnectionStorage.get(actor, "saved")
    refute inspect(saved.headers) =~ "prod-db"

    key = admin_key(ctx, [:admin])

    assert {:ok, %{connections: [_]}} =
             Sanctum.Gate.call_external("connections", key, %{"action" => "list"})

    assert {:ok, %{name: "saved", enabled: false}} =
             Sanctum.Gate.call_external("connections", key, %{
               "action" => "disable",
               "name" => "saved"
             })

    assert {:ok, %{deleted: "saved"}} =
             Sanctum.Gate.call_external("connections", key, %{
               "action" => "delete",
               "name" => "saved"
             })
  end

  test "an admin API key is shown the operating actions and not the defining ones", %{ctx: ctx} do
    for {tool, _provider, defining, operating} <- @families do
      for permissions <- [[:admin], [:*]] do
        assert shown_actions(admin_key(ctx, permissions), tool) == Enum.sort(operating), tool
      end

      assert shown_actions(ctx, tool) == Enum.sort(defining ++ operating), tool
    end
  end

  test "a signed-in person defines and changes a connection", %{ctx: ctx} do
    entry!(ctx, "gh-token")
    entry!(ctx, "gh-token-2")

    assert {:ok, %{name: "wired", epoch: 1}} =
             Sanctum.Gate.call_external("connections", ctx, %{
               "action" => "create",
               "name" => "wired",
               "config" => http_config("gh-token")
             })

    assert {:ok, %{name: "wired", epoch: 2}} =
             Sanctum.Gate.call_external("connections", ctx, %{
               "action" => "update",
               "name" => "wired",
               "epoch" => 1,
               "config" => http_config("gh-token-2")
             })

    assert {:ok, %{headers: %{"Authorization" => "Bearer vault:gh-token-2"}}} =
             Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "wired")
  end

  test "a signed-in person's connection is refused where its header's entry may not go, " <>
         "naming the header and never the entry",
       %{ctx: ctx} do
    entry!(ctx, "gh-token")

    for config <- [
          http_config("gh-token", "https://evil.example/mcp"),
          http_config("absent-token")
        ] do
      assert {:error, {:invalid_argument, message}} =
               Sanctum.Gate.call_external("connections", ctx, %{
                 "action" => "create",
                 "name" => "wired",
                 "config" => config
               })

      assert message ==
               "Header 'Authorization' names no active vault entry whose destination covers " <>
                 "this connection's URL"
    end

    assert {:error, :not_found} =
             Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "wired")
  end

  test "a running chain reaches no action of programs or connections", %{ctx: ctx} do
    guest = Sanctum.Context.enter_guest(ctx)
    authority = Prima.Test.AuthorityFixtures.root!()

    for {tool, _provider, defining, operating} <- @families, action <- defining ++ operating do
      args = %{"action" => action, "name" => "wired", "config" => config_for(tool, "gh-token")}

      assert {:error, %Prima.Refusal{stage: :admission, reason: reason}} =
               Sanctum.Gate.call_in_chain(tool, guest, args, authority,
                 lineage: Cyfr.Test.AttemptFixtures.lineage!(guest)
               )

      assert is_binary(reason) and String.starts_with?(reason, "Tool action '#{tool}."),
             inspect(reason)

      assert {:error, %Prima.Refusal{stage: :admission, reason: {:guest_plane_call, ^tool}}} =
               Sanctum.Gate.call_external(tool, guest, args)
    end

    actor = Sanctum.Context.actor(ctx)
    assert {:error, :not_found} = Arca.ConnectionStorage.get(actor, "wired")
    assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "wired")
  end
end
