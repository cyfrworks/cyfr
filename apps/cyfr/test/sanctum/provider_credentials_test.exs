# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProviderCredentialsTest do
  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.ProviderCredentials
  alias Sanctum.Test.DirectoryServer

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp narrow_ctx(permissions) do
    Context.build(
      instance: instance(),
      user_id: "narrow",
      athanor_id: "ath_test",
      scope: :athanor,
      permissions: permissions,
      authenticated: true,
      via: :screen
    )
  end

  # A person with their own athanor, and the context their session
  # establishes there.
  defp signed_in! do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|oauth-client-#{n}",
        provider: "github",
        email: "oauth-client#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: instance(),
        user_id: user.id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(instance(), session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    ctx
  end

  # The sources of the statements this process ran, as the handler told it.
  defp ran do
    receive do
      {:statement, source} -> [source | ran()]
    after
      0 -> []
    end
  end

  describe "put/4 + fetch_for_oauth/4" do
    test "round-trips client credentials through the sealed store", %{ctx: ctx} do
      assert :ok =
               Sanctum.TestContext.put_provider_credentials(
                 ctx,
                 "google",
                 "client-abc",
                 "secret-xyz"
               )

      assert {:ok, %{"client_id" => "client-abc", "client_secret" => "secret-xyz"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "public clients store a nil client_secret", %{ctx: ctx} do
      assert :ok = Sanctum.TestContext.put_provider_credentials(ctx, "github", "public-client")

      assert {:ok, %{"client_id" => "public-client", "client_secret" => nil}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "github")
    end

    test "put replaces existing credentials", %{ctx: ctx} do
      assert :ok =
               Sanctum.TestContext.put_provider_credentials(ctx, "google", "old-id", "old-secret")

      assert :ok =
               Sanctum.TestContext.put_provider_credentials(ctx, "google", "new-id", "new-secret")

      assert {:ok, %{"client_id" => "new-id", "client_secret" => "new-secret"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "a context that is no paired device's takes no device hold, and stores",
         %{ctx: ctx} do
      confirmed =
        Sanctum.TestContext.confirmed_change(
          ctx,
          "oauth.set_client",
          %{provider: "google", client_id: "session-id", client_secret: "session-secret"},
          "google"
        )

      test = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _, _, meta, _ -> if self() == test, do: send(test, {:statement, meta[:source]}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      answer = ProviderCredentials.put(confirmed, "google", "session-id", "session-secret")
      :telemetry.detach(handler)

      assert answer == :ok
      sources = ran()
      refute "paired_clients" in sources
      refute "device_certificates" in sources

      assert {:ok, %{"client_id" => "session-id"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "fetch takes tenant coordinates, never the caller's permissions", %{ctx: ctx} do
      assert :ok =
               Sanctum.TestContext.put_provider_credentials(
                 ctx,
                 "google",
                 "client-abc",
                 "secret-xyz"
               )

      # No Context argument exists on this path — the read is keyed by tenant
      # alone, which is exactly why an executing reagent's context can no
      # longer reach the client secret through a permission set.
      assert {:ok, _} = ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
      assert {:error, _} = ProviderCredentials.fetch_for_oauth(instance(), "ath_other", "google")
    end

    test "missing credentials are refused as a client to set", %{ctx: _ctx} do
      assert ProviderCredentials.fetch_for_oauth(instance(), "ath_test", "unconfigured") ==
               {:error, {:oauth_client_required, "unconfigured"}}
    end
  end

  describe "permission gates" do
    test "put requires an interactive session" do
      ctx = narrow_ctx([:execute])
      assert {:error, _} = ProviderCredentials.put(ctx, "google", "id", "sec")
    end

    test "delete requires an interactive session" do
      ctx = narrow_ctx([:execute, :vault_read])
      assert {:error, _} = ProviderCredentials.delete(ctx, "google", "opc_x")
    end
  end

  describe "the consent class" do
    # These are the athanor's OAuth *app* identity — the material
    # `vault.authorize` then spends to obtain third-party tokens. They sit on
    # the outbound side of the credential line with vault entries, not with
    # the inbound keys CYFR mints for itself, so the writes are interactive
    # and a key cannot make them however wide its permission set.
    defp key_ctx do
      Context.build(
        instance: instance(),
        user_id: "svc",
        athanor_id: "ath_test",
        scope: :athanor,
        permissions: [:*],
        auth_method: :api_key,
        authenticated: true,
        via: :mcp
      )
    end

    test "an API-key caller cannot substitute the OAuth client" do
      assert {:error, {:surface_not_permitted, :api_key}} =
               ProviderCredentials.put(key_ctx(), "google", "attacker-id", "attacker-secret")
    end

    test "an API-key caller cannot delete the OAuth client" do
      assert {:error, {:surface_not_permitted, :api_key}} =
               ProviderCredentials.delete(key_ctx(), "google", "opc_x")
    end

    test "reads stay available to a key", %{ctx: ctx} do
      assert :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "id", "sec")
      assert {:ok, [%{provider: "google"}]} = ProviderCredentials.list(key_ctx())
    end

    test "both oauth mutations are annotated interactive" do
      actions = Sanctum.Providers.OAuth.definition().annotations.actions

      assert actions["set_client"][:consent] == :interactive
      assert actions["delete_client"][:consent] == :interactive
      assert actions["list"][:consent] == nil
    end
  end

  describe "delete/3" do
    test "removes stored credentials", %{ctx: ctx} do
      assert :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "id", "sec")
      assert {:ok, [%{id: id}]} = ProviderCredentials.list(ctx)
      assert :ok = ProviderCredentials.delete(ctx, "google", id)

      assert {:error, :not_found} =
               Arca.ProviderCredentialStorage.get(Sanctum.Context.actor(ctx), "google")
    end

    test "a press decided over a client takes nothing once the provider's client was set " <>
           "again, and says so; the client set since stays",
         %{ctx: ctx} do
      assert :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "first", "sec")

      assert {:ok, %{id: shown}} =
               Arca.ProviderCredentialStorage.get(Sanctum.Context.actor(ctx), "google")

      # Another tab removes it and sets the provider's client again, under
      # the same name.
      assert :ok =
               Sanctum.TestContext.put_provider_credentials(ctx, "google", "second", "sec")

      assert {:error, {:conflict, sentence}} =
               Sanctum.Providers.OAuth.handle(ctx, %{
                 "action" => "delete_client",
                 "provider" => "google",
                 "id" => shown
               })

      assert sentence =~ "set again since it was shown; nothing was removed"

      assert {:ok, %{"client_id" => "second"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "the tool answers the provider whose client it removed", %{ctx: ctx} do
      assert :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "id", "sec")
      assert {:ok, [%{id: id}]} = ProviderCredentials.list(ctx)

      assert {:ok, %{status: "deleted", provider: "google", id: ^id}} =
               Sanctum.Providers.OAuth.handle(ctx, %{
                 "action" => "delete_client",
                 "provider" => "google",
                 "id" => id
               })
    end
  end

  # The one moment a person needs to replace or remove a client is when
  # its stored copy cannot be read: the card says so, and the set and
  # the removal go on. A token exchange still fails closed on it.
  describe "a stored client that cannot be unsealed" do
    test "is said to be unreadable and replaced by a set, which stores the new client",
         %{ctx: ctx} do
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "old-id", "old-secret")
      :ok = Sanctum.TestContext.unreadable_provider_credentials!(ctx, "google")

      assert {:error, _closed} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")

      assert {:ok, %{details: %{"stored" => "the stored one cannot be read, and is replaced"}}} =
               ProviderCredentials.set_change(ctx, "google", "new-id", "new-secret")

      assert :ok =
               Sanctum.TestContext.put_provider_credentials(ctx, "google", "new-id", "new-secret")

      assert {:ok, %{"client_id" => "new-id", "client_secret" => "new-secret"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "is said to be unreadable and removed by a removal, which removes it", %{ctx: ctx} do
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "old-id", "old-secret")
      :ok = Sanctum.TestContext.unreadable_provider_credentials!(ctx, "google")
      {:ok, [%{id: id}]} = ProviderCredentials.list(ctx)
      args = %{"provider" => "google", "id" => id}

      assert {:ok, %{details: %{"stored" => "cannot be read, and it is removed"}}} =
               Sanctum.Catalog.describe(ctx, "oauth.delete_client", args)

      assert {:ok, %{status: "deleted"}} =
               Sanctum.Providers.OAuth.handle(ctx, Map.put(args, "action", "delete_client"))

      assert {:error, :not_found} =
               Arca.ProviderCredentialStorage.get(Sanctum.Context.actor(ctx), "google")
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what oauth answers" do
    test "each success is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Sanctum.Provider, "oauth", &1, &2, &3)
      args = %{provider: "google", client_id: "held-id", client_secret: "held-secret"}
      confirmed = Sanctum.TestContext.confirmed_change(ctx, "oauth.set_client", args, "google")

      held.(
        "set_client",
        "stored",
        Sanctum.Providers.OAuth.handle(confirmed, %{
          "action" => "set_client",
          "provider" => "google",
          "client_id" => "held-id",
          "client_secret" => "held-secret"
        })
      )

      %{providers: [%{id: id}]} =
        held.("list", "clients", Sanctum.Providers.OAuth.handle(ctx, %{"action" => "list"}))

      held.(
        "delete_client",
        "receipt",
        Sanctum.Providers.OAuth.handle(ctx, %{
          "action" => "delete_client",
          "provider" => "google",
          "id" => id
        })
      )
    end

    # The receipt reads only what its entry requires: handed the least
    # answer, the card names the provider it answered.
    test "a removal's receipt reads its least answer", %{ctx: ctx} do
      [tool] = Enum.filter(Sanctum.Provider.tools(), &(&1.name == "oauth"))
      op = Enum.find(tool.operations, &(&1.action == "delete_client"))
      %{provider: provider} = least = Prima.Operation.example_answer(op, "receipt", :least)

      assert {:ok, %{details: %{"provider" => ^provider}, kept: %{provider: ^provider}}} =
               Sanctum.Providers.OAuth.described_delete_client(ctx, %{}, least)
    end
  end

  describe "oauth.set_client MCP action" do
    test "stores credentials via the tool surface", %{ctx: ctx} do
      confirmed =
        Sanctum.TestContext.confirmed_change(
          ctx,
          "oauth.set_client",
          %{provider: "google", client_id: "tool-id", client_secret: "tool-secret"},
          "google"
        )

      assert {:ok, %{status: "ok"}} =
               Sanctum.Providers.OAuth.handle(confirmed, %{
                 "action" => "set_client",
                 "provider" => "google",
                 "client_id" => "tool-id",
                 "client_secret" => "tool-secret"
               })

      assert {:ok, %{"client_id" => "tool-id"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "a client configuration refused for ownership answers the ownership refusal and stores nothing",
         %{ctx: ctx} do
      confirmed =
        Sanctum.TestContext.confirmed_change(
          ctx,
          "oauth.set_client",
          %{provider: "google", client_id: "unowned-id", client_secret: "unowned-secret"},
          "google"
        )

      Cyfr.Test.Lease.keep!()
      Arca.ControlPlane.record(instance(), :lost)

      assert {:error, :not_owner} =
               Sanctum.Providers.OAuth.handle(confirmed, %{
                 "action" => "set_client",
                 "provider" => "google",
                 "client_id" => "unowned-id",
                 "client_secret" => "unowned-secret"
               })

      Arca.ControlPlane.record(instance(), :unclaimed)

      assert {:error, _missing} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "by a person whose account was closed answers the closed-account refusal, and stores nothing" do
      ctx = signed_in!()

      set_client =
        &Sanctum.Providers.OAuth.handle(&1, %{
          "action" => "set_client",
          "provider" => "google",
          "client_id" => "closed-id",
          "client_secret" => "closed-secret"
        })

      assert DirectoryServer.repeated_once_closed(ctx, set_client) == {:error, :identity_gone}

      assert {:error, :not_found} =
               Arca.ProviderCredentialStorage.get(Context.actor(ctx), "google")
    end

    test "a call that leaves the secret out is refused and keeps the stored one; null " <>
           "stores a public client",
         %{ctx: ctx} do
      stored = %{provider: "google", client_id: "kept-id", client_secret: "kept-secret"}
      confirmed = Sanctum.TestContext.confirmed_change(ctx, "oauth.set_client", stored, "google")

      assert {:ok, _} =
               Sanctum.Providers.OAuth.handle(confirmed, %{
                 "action" => "set_client",
                 "provider" => "google",
                 "client_id" => "kept-id",
                 "client_secret" => "kept-secret"
               })

      # Proven as a public client's change, so only the omission refuses it.
      omitted = %{provider: "google", client_id: "kept-id", client_secret: nil}
      proven = Sanctum.TestContext.confirmed_change(ctx, "oauth.set_client", omitted, "google")

      assert {:error, {:invalid_argument, _sentence}} =
               Sanctum.Providers.OAuth.handle(proven, %{
                 "action" => "set_client",
                 "provider" => "google",
                 "client_id" => "kept-id"
               })

      assert {:ok, %{"client_secret" => "kept-secret"}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")

      public = %{provider: "google", client_id: "kept-id", client_secret: nil}
      confirmed = Sanctum.TestContext.confirmed_change(ctx, "oauth.set_client", public, "google")

      assert {:ok, _} =
               Sanctum.Providers.OAuth.handle(confirmed, %{
                 "action" => "set_client",
                 "provider" => "google",
                 "client_id" => "kept-id",
                 "client_secret" => nil
               })

      assert {:ok, %{"client_secret" => nil}} =
               ProviderCredentials.fetch_for_oauth(instance(), ctx.athanor_id, "google")
    end

    test "requires provider and client_id" do
      ctx = Sanctum.TestContext.local()
      assert {:error, _} = Sanctum.Providers.OAuth.handle(ctx, %{"action" => "set_client"})
    end

    test "requires the interactive class" do
      # The tool surface refuses at the dispatch chokepoint, where the
      # action's consent annotation is enforced. A permission set — however
      # wide — does not open an outbound-credential write.
      for ctx <- [narrow_ctx([:execute]), key_ctx()] do
        assert {:error, %Prima.Refusal{stage: :admission, reason: {:consent_class_required, _}}} =
                 Sanctum.Gate.call_external("oauth", ctx, %{
                   "action" => "set_client",
                   "provider" => "google",
                   "client_id" => "x"
                 })
      end
    end
  end
end
