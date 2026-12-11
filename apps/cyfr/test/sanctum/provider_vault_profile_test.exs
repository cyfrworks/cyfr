# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProviderVaultProfileTest do
  use ExUnit.Case, async: false

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "mcp_vault_profile_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  test "create calls an unknown destination key a field", %{ctx: ctx} do
    assert {:error, "invalid_destination: it names an unknown field"} =
             Sanctum.Providers.Vault.handle(ctx, %{
               "action" => "create",
               "name" => "unknown-destination-field",
               "kind" => "api_key",
               "destination" => %{"hosts" => ["api.example"], "unexpected" => true}
             })
  end

  test "list answers the athanor's default per provider beside its entries, never material",
       %{ctx: ctx} do
    create = fn name ->
      {:ok, %{entry: entry}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Provider.handle("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "provider_hint" => "openai.com",
            "fields" => %{"OPENAI_API_KEY" => "sk-material-#{name}"},
            "destination" => %{"hosts" => ["api.openai.com"]}
          })
        )

      entry
    end

    first = create.("first-key")
    second = create.("second-key")

    assert {:ok, %{entries: entries, defaults: defaults} = answer} =
             Sanctum.Provider.handle("vault", ctx, %{"action" => "list"})

    assert Enum.map([first, second], & &1.id) -- Enum.map(entries, & &1.id) == []
    assert defaults == %{"openai.com" => %{vault_entry_id: first.id}}

    # On the wire the defaults are an object keyed by provider hint, and
    # name an entry by id alone: no material, and no field.
    wire = Jason.encode!(answer)
    assert Jason.decode!(wire)["defaults"] == %{"openai.com" => %{"vault_entry_id" => first.id}}
    refute wire =~ "sk-material"
    refute Jason.encode!(defaults) =~ "OPENAI_API_KEY"
  end

  test "set_default makes an entry a provider's default over the wire", %{ctx: ctx} do
    create = fn name, hint ->
      {:ok, %{entry: entry}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Provider.handle("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "provider_hint" => hint,
            "fields" => %{"OPENAI_API_KEY" => "sk-material-#{name}"},
            "destination" => %{"hosts" => ["api.openai.com"]}
          })
        )

      entry
    end

    _first = create.("first-default", "openai.com")
    second = create.("second-default", "openai.com")
    other = create.("other-provider", "anthropic.com")

    assert {:ok, %{status: "default_set", default: default}} =
             Sanctum.Provider.handle("vault", ctx, %{
               "action" => "set_default",
               "provider_hint" => "openai.com",
               "entry_id" => second.id
             })

    assert default == %{provider_hint: "openai.com", vault_entry_id: second.id}

    {:ok, %{defaults: defaults}} = Sanctum.Provider.handle("vault", ctx, %{"action" => "list"})
    assert defaults["openai.com"] == %{vault_entry_id: second.id}

    assert {:error, "provider_mismatch: " <> _} =
             Sanctum.Provider.handle("vault", ctx, %{
               "action" => "set_default",
               "provider_hint" => "openai.com",
               "entry_id" => other.id
             })

    assert {:error, {:invalid_argument, _}} =
             Sanctum.Provider.handle("vault", ctx, %{
               "action" => "set_default",
               "provider_hint" => "openai.com"
             })

    # The declaration names what the handler takes, and nothing it ignores.
    %{args: args} =
      Enum.find(Sanctum.Providers.Vault.definition().operations, &(&1.action == "set_default"))

    assert Enum.map(args, & &1.name) |> Enum.sort() ==
             ["entry_id", "provider_hint"]
  end
end
