# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.WebhookEntriesTest do
  # The webhook entry above Sanctum: the ingress lookup a delivery's slug
  # makes before any caller is known; and `create/2`'s checks of its own arguments, which it makes
  # before it asks the Compendium whether the target exists. Rows
  # are written past `create/2`, since this suite has no Compendium.
  use ExUnit.Case, async: false

  alias Sanctum.CipherAAD
  alias Sanctum.Webhook

  @target "r:local.hook-target"

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {ctx, other} = Sanctum.TestContext.two_contexts()
    {:ok, ctx: ctx, other: other}
  end

  defp seal(ctx, name, secret) do
    aad = CipherAAD.webhook_secret(ctx.athanor_id, name)
    elem(Sanctum.Cipher.encrypt(ctx.instance, secret, aad), 1)
  end

  defp hook!(ctx, name, opts \\ []) do
    slug = "wh_" <> name <> "_#{System.unique_integer([:positive])}"
    secret = "whsec_" <> name

    :ok =
      Arca.WebhookStorage.create_webhook(ctx.instance, %{
        name: name,
        slug: slug,
        target_ref: Keyword.get(opts, :target_ref, @target <> ":1.0.0"),
        function: "api#on-push",
        secret_encrypted: Keyword.get(opts, :secret_encrypted, seal(ctx, name, secret)),
        athanor_id: ctx.athanor_id,
        created_by: ctx.user_id
      })

    {:ok, row} = Arca.WebhookStorage.get_by_slug(instance(), slug)
    %{slug: slug, secret: secret, id: row.id, name: name}
  end

  defp sign(secret, body),
    do: "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, body), case: :lower)

  defp outage!, do: Arca.Repo.query!("ALTER TABLE webhooks RENAME TO webhooks_unavailable")

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # With no keyring, any decryption raises: a call that returns without one
  # decrypted nothing. The keyring is the suite's opening's, so its values
  # are taken back for the call (`Sanctum.close/1`) and handed over again
  # after it, the restore registered before.
  defp without_keyring(fun) do
    instance = instance()
    values = Sanctum.Values.fetch!(instance)
    on_exit(fn -> :ok = Sanctum.open(instance, values) end)
    :ok = Sanctum.close(instance)

    try do
      fun.()
    after
      :ok = Sanctum.open(instance, values)
    end
  end

  describe "create/2's arguments, checked before anything is read" do
    # The suite's entry-facts port answers every fact unavailable, so
    # a create that reached the target's read would refuse with that
    # outage: each refusal here is made before it.
    defp create(ctx, overrides) do
      Webhook.create(
        ctx,
        Map.merge(
          %{
            name: "args",
            target_ref: @target,
            function: "api#on-push",
            replay_protection: "none"
          },
          overrides
        )
      )
    end

    test "a template that names webhook is refused, and nothing is written", %{ctx: ctx} do
      assert {:error, :delivery_param_in_template} =
               create(ctx, %{args_template: %{"webhook" => %{"body" => "forged"}}})

      assert {:error, :delivery_param_in_template} =
               create(ctx, %{args_template: %{"webhook" => nil, "channel" => "alerts"}})

      assert {:error, :not_found} =
               Arca.WebhookStorage.get_by_name(Sanctum.Context.actor(ctx), "args")

      # The same template without it goes on to the target's read, which
      # refuses the target by its name: this suite's stand-in port answers
      # it unavailable, an umbrella run's host port not found.
      assert {:error, message} = create(ctx, %{args_template: %{"channel" => "alerts"}})
      assert message =~ "'#{@target}'"
    end

    test "a target that is not a reagent is refused", %{ctx: ctx} do
      for target <- [
            "t:local.hook-target",
            "t:local.hook-target:1.0.0",
            "agent:local.hook-target"
          ] do
        assert {:error, {:invalid_argument, message}} = create(ctx, %{target_ref: target})

        assert message ==
                 "Cannot use target_ref '#{target}': a webhook calls a reagent, " <>
                   "whose reference begins with r:"
      end

      assert {:error, "Cannot use target_ref 'local.hook-target': " <> _} =
               create(ctx, %{target_ref: "local.hook-target"})
    end

    test "a function that is not one canonical name is refused", %{ctx: ctx} do
      for function <- ["", "api#", "api#on_push", "api#on push", nil] do
        assert {:error,
                {:invalid_argument, "function must name one function of the reagent" <> _}} =
                 create(ctx, %{function: function}),
               inspect(function)
      end
    end
  end

  describe "resolve_ingress/1" do
    test "an enabled hook carries its secret opened, and never printable", %{ctx: ctx} do
      %{slug: slug, secret: secret} = hook!(ctx, "opened")

      assert {:ok, row} = Webhook.resolve_ingress(instance(), slug)
      assert row.enabled == true
      assert row.athanor_id == ctx.athanor_id
      refute Map.has_key?(row, :secret_encrypted)
      refute Map.has_key?(row, :previous_secret_encrypted)

      assert %{current: ^secret, previous: nil} = row.signing_secrets.()
      refute inspect(row) =~ secret

      assert :ok = Webhook.verify_with_grace(instance(), row, "{}", sign(secret, "{}"))

      assert {:error, :signature_mismatch} =
               Webhook.verify_with_grace(instance(), row, "{}", sign("whsec_wrong", "{}"))
    end

    test "nothing is decrypted at the lookup; the secrets open when called", %{ctx: ctx} do
      %{slug: slug, secret: secret} = hook!(ctx, "lazy")

      assert {:ok, row} = without_keyring(fn -> Webhook.resolve_ingress(instance(), slug) end)
      assert is_function(row.signing_secrets, 0)

      assert %{current: ^secret} = row.signing_secrets.()
    end

    test "a disabled hook is found, marked disabled, and carries no secret", %{ctx: ctx} do
      %{slug: slug} = hook!(ctx, "disabled")
      :ok = Arca.WebhookStorage.set_disabled(Sanctum.Context.actor(ctx), "disabled")

      assert {:ok, %{enabled: false} = row} = Webhook.resolve_ingress(instance(), slug)
      refute Map.has_key?(row, :signing_secrets)
      refute Map.has_key?(row, :secret_encrypted)
    end

    test "an unknown slug is absent" do
      assert {:error, :not_found} = Webhook.resolve_ingress(instance(), "wh_nobody")
    end

    @tag :capture_log
    test "a store that cannot answer is unavailable, never absent", %{ctx: ctx} do
      %{slug: slug} = hook!(ctx, "outage")
      outage!()

      assert {:error, :unavailable} = Webhook.resolve_ingress(instance(), slug)
    end

    test "a secret that does not open is unreadable, not a signature failure", %{ctx: ctx} do
      # Sealed for another tenant: the row's own AAD does not open it.
      aad = CipherAAD.webhook_secret("ath_b", "x")
      foreign = elem(Sanctum.Cipher.encrypt(instance(), "whsec_x", aad), 1)
      %{slug: slug} = hook!(ctx, "damaged", secret_encrypted: foreign)

      assert {:ok, row} = Webhook.resolve_ingress(instance(), slug)
      assert %{current: :unreadable} = row.signing_secrets.()

      assert {:error, :secret_unreadable} =
               Webhook.verify_with_grace(instance(), row, "{}", sign("whsec_x", "{}"))

      # A delivery that is malformed is still reported as malformed.
      assert {:error, :malformed_signature} =
               Webhook.verify_with_grace(instance(), row, "{}", "nope")
    end

    test "the outgoing secret verifies through its grace window and not after", %{ctx: ctx} do
      %{slug: slug, secret: old} = hook!(ctx, "rotating")
      actor = Sanctum.Context.actor(ctx)
      later = DateTime.add(DateTime.utc_now(), 3600, :second)

      :ok =
        Arca.WebhookStorage.rotate_secret(
          actor,
          "rotating",
          seal(ctx, "rotating", "whsec_new"),
          later
        )

      assert {:ok, row} = Webhook.resolve_ingress(instance(), slug)
      assert %{current: "whsec_new", previous: ^old} = row.signing_secrets.()
      assert :ok = Webhook.verify_with_grace(instance(), row, "{}", sign("whsec_new", "{}"))
      assert :ok = Webhook.verify_with_grace(instance(), row, "{}", sign(old, "{}"))

      earlier = DateTime.add(DateTime.utc_now(), -1, :second)

      :ok =
        Arca.WebhookStorage.rotate_secret(
          actor,
          "rotating",
          seal(ctx, "rotating", "whsec_3"),
          earlier
        )

      assert {:ok, row} = Webhook.resolve_ingress(instance(), slug)
      assert %{current: "whsec_3", previous: nil} = row.signing_secrets.()

      assert {:error, :signature_mismatch} =
               Webhook.verify_with_grace(instance(), row, "{}", sign("whsec_new", "{}"))
    end
  end
end
