# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProviderVaultStatusTest do
  @moduledoc """
  `vault.status`: each living entry's name, kind, status, created and
  updated times and whether a standing allow names it — for every
  kind of entry the vault holds, and never a value or a field. It is a
  read on the external plane under no consent class, so a tincture frame
  reaches it where `vault.list` refuses it; a guest has no enumeration of
  the vault.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Vault

  @secret "s3cret-value-never-shown"
  @field "SECRET_FIELD_NAME"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp status(ctx), do: Sanctum.Provider.handle("vault", ctx, %{"action" => "status"})

  defp entries!(ctx) do
    assert {:ok, %{entries: entries}} = status(ctx)
    entries
  end

  # One entry of each kind, every one holding the secret somewhere.
  defp one_of_each!(ctx) do
    for {kind, params} <- [
          {"api_key", %{fields: %{@field => @secret}}},
          {"bundle", %{fields: %{@field => @secret, "OTHER" => @secret <> "-2"}}},
          {"oauth",
           %{
             provider_hint: "example-idp",
             oauth: %{"access_token" => @secret, "refresh_token" => @secret <> "-r"},
             oauth_scopes: ["scope-#{@secret}"],
             oauth_endpoints: %{
               "authorize_url" => "https://idp.example/authorize",
               "token_url" => "https://idp.example/#{@secret}"
             }
           }}
        ] do
      name = "#{kind}-#{System.unique_integer([:positive])}"

      {:ok, view} =
        Sanctum.TestContext.create_vault(
          ctx,
          Map.merge(
            %{name: name, kind: kind, destination: %{"hosts" => ["api.example.com"]}},
            params
          )
        )

      {kind, view}
    end
  end

  test "answers each entry's standing for every kind, and never a value or a field", %{ctx: ctx} do
    created = one_of_each!(ctx)
    entries = entries!(ctx)

    for {kind, view} <- created do
      entry = Enum.find(entries, &(&1.id == view.id))
      assert entry, "#{kind} is not answered"

      assert Map.keys(entry) |> Enum.sort() ==
               ~w(bound created_at id kind name status updated_at)a

      assert %{name: name, kind: ^kind, status: "active", bound: false} = entry
      assert name == view.name
      assert {:ok, _at, 0} = DateTime.from_iso8601(entry.created_at)
      assert {:ok, _at, 0} = DateTime.from_iso8601(entry.updated_at)
    end

    wire = Jason.encode!(%{entries: entries})
    refute wire =~ @secret
    refute wire =~ @field
    refute wire =~ "OTHER"
    refute wire =~ "idp.example"
  end

  test "names an entry a standing allow names as bound, and leaves out a deleted one",
       %{ctx: ctx} do
    [{_, bound_view}, {_, deleted_view}, _oauth] = one_of_each!(ctx)
    line = "credential key db.example"

    {:ok, _allow} =
      Arca.Questions.put_standing(
        Sanctum.Context.actor(ctx),
        %{
          publisher: "local",
          kind: "r",
          name: "status-consumer",
          line: line,
          declaration_digest: Sanctum.Questions.line_digest(line),
          caller: "any",
          effect: "allow",
          vault_entry_id: bound_view.id,
          until: nil
        },
        verify: fn -> :ok end
      )

    {:ok, _took} = Vault.delete(ctx, deleted_view.id)
    entries = entries!(ctx)

    assert %{bound: true} = Enum.find(entries, &(&1.id == bound_view.id))
    refute Enum.any?(entries, &(&1.id == deleted_view.id))
  end

  test "is a read on the external plane under no consent class; a guest reaches neither" do
    assert {:ok, {Sanctum.Provider, meta}} = Sanctum.Catalog.lookup("vault")

    tincture = %{Sanctum.TestContext.local(:prism) | auth_method: :tincture}
    args = fn action -> %{"action" => action} end

    assert :ok =
             Sanctum.Catalog.authorize_annotated_action("vault", meta, tincture, args.("status"))

    assert {:error, {:consent_class_required, _}} =
             Sanctum.Catalog.authorize_annotated_action("vault", meta, tincture, args.("list"))

    # No running chain reaches either: a guest has no enumeration of the
    # vault.
    refute Sanctum.Catalog.chain_reachable?("vault", "status")
    refute Sanctum.Catalog.chain_reachable?("vault", "list")
  end
end
