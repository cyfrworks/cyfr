# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Registry.IdentityTest do
  use ExUnit.Case, async: false

  alias Compendium.Registry.{CredentialStore, Identity}
  alias Cyfr.Test.HTTPStub
  alias Sanctum.Context

  @user "identity_test_user"

  # Read through the same accessor the code under test uses, at runtime: seven
  # other suites `put_env` this key, and a value frozen into a module attribute
  # at compile time cannot see any of them.
  defp registry, do: Compendium.RegistryHost.canonical_host()

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: @user,
        athanor_id: "ath_test",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true,
        via: :screen
      )

    {:ok, ctx: ctx}
  end

  defp put_damaged(ctx, slug) do
    aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry(), slug)
    {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

    :ok =
      Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
        user_id: ctx.user_id,
        registry: registry(),
        namespace_slug: slug,
        credential_ciphertext: ciphertext
      })
  end

  describe "identity/1" do
    test "a home that holds no push token lists none", %{ctx: ctx} do
      assert Identity.identity(ctx) == %{name: nil, push_tokens: [], damaged_credentials: []}
    end

    # The registry's namespace read is public and answers 200 for any
    # bearer, a revoked one too: asking it proves nothing about a token,
    # so whoami asks the registry nothing and says what is stored here.
    test "lists the push tokens stored here by namespace, a damaged row named, and asks the registry nothing",
         %{ctx: ctx} do
      stub = HTTPStub.open()
      parent = self()

      for slug <- ["alice", "acme.dev"] do
        HTTPStub.stub(stub, "GET", "/v1/namespaces/#{slug}", fn conn ->
          send(parent, {:asked, slug})

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.resp(200, Jason.encode!(%{"slug" => slug, "role" => "owner"}))
        end)
      end

      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      :ok = CredentialStore.put_push_token(ctx, registry(), "acme.dev", "cyfr_pt_acme", "owner")
      :ok = CredentialStore.put_push_token(ctx, registry(), "alice", "cyfr_pt_alice", "personal")
      put_damaged(ctx, "zeta.dev")

      label = CredentialStore.device_label(Arca.Test.SuiteBoot.instance())

      assert %{push_tokens: held, damaged_credentials: [%{id: id, status: :corrupt}]} =
               result = Identity.identity(ctx)

      assert Map.keys(result) |> Enum.sort() == [:damaged_credentials, :name, :push_tokens]
      assert is_binary(id)

      assert [
               %{namespace: "alice", label: ^label, issued_at: alice_at},
               %{namespace: "acme.dev", label: ^label, issued_at: acme_at}
             ] = held

      assert Enum.map(held, &(Map.keys(&1) |> Enum.sort())) ==
               [[:issued_at, :label, :namespace], [:issued_at, :label, :namespace]]

      assert {:ok, _, _} = DateTime.from_iso8601(alice_at)
      assert {:ok, _, _} = DateTime.from_iso8601(acme_at)
      refute_received {:asked, _}
    end

    @tag :capture_log
    test "a credential store that cannot be read is unavailable, not signed out", %{ctx: ctx} do
      Arca.Repo.query!("ALTER TABLE registry_tokens RENAME TO registry_tokens_unavailable")

      assert {:error, {:unavailable, "Registry credentials"}} = Identity.identity(ctx)
    end

    test "a stored row that does not open is named as damaged, not refused or dropped",
         %{ctx: ctx} do
      put_damaged(ctx, "alice")

      assert %{push_tokens: [], damaged_credentials: [%{id: id, status: :corrupt}]} =
               Identity.identity(ctx)

      assert is_binary(id)
    end
  end
end
