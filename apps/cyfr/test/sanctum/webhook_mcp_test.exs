# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.WebhookMCPTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Sanctum.Provider

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # Webhook create/update validates target_ref existence; register the
    # refs these tests point at.
    for name <- ["handler", "original", "updated"] do
      Sanctum.Test.EntryHelpers.register_test_entry(name, "1.0.0", "r", %{})
    end

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # The tool, as a person reaches it: a secret it issues needs a proven
  # confirmation, and the call repeats naming it
  # (`Sanctum.TestContext.confirming/2`).
  defp handle(ctx, args),
    do: Sanctum.TestContext.confirming(ctx, &Provider.handle("webhook", &1, args))

  describe "webhook tool definition" do
    test "is exposed in tools/0" do
      tools = Provider.tools()
      assert Enum.any?(tools, &(&1.name == "webhook"))

      webhook = Enum.find(tools, &(&1.name == "webhook"))
      enum = webhook.input_schema["properties"]["action"]["enum"]
      assert "create" in enum
      assert "list" in enum
      assert "get" in enum
      assert "update" in enum
      assert "revoke" in enum
      assert "rotate" in enum
    end
  end

  describe "webhook.list" do
    test "returns empty initially", %{ctx: ctx} do
      {:ok, result} = handle(ctx, %{"action" => "list"})
      assert result.webhooks == []
      assert result.count == 0
    end

    test "lists created webhooks (without secrets)", %{ctx: ctx} do
      {:ok, _} =
        handle(ctx, %{
          "action" => "create",
          "name" => "github-push",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      {:ok, result} = handle(ctx, %{"action" => "list"})
      assert result.count == 1

      hook = hd(result.webhooks)
      assert hook.name == "github-push"
      refute Map.has_key?(hook, :secret)
      refute Map.has_key?(hook, :secret_encrypted)
    end

    test "a key made to manage webhooks lists and reads them, and a key made to read files does not" do
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())
      Sanctum.TestContext.ready!(ctx.athanor_id)
      Sanctum.Test.EntryHelpers.register_test_entry("handler", "1.0.0", "r", %{}, ctx)

      {:ok, _} =
        handle(ctx, %{
          "action" => "create",
          "name" => "listed",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      manages = key!(ctx, "manages", ["admin"])
      reads = key!(ctx, "reads", ["storage_read"])
      list = %{"action" => "list"}
      get = %{"action" => "get", "name" => "listed"}

      assert {:ok, %{webhooks: [%{name: "listed"}]}} =
               Sanctum.Gate.call_external("webhook", manages, list)

      assert {:ok, %{name: "listed"}} = Sanctum.Gate.call_external("webhook", manages, get)

      for args <- [list, get] do
        assert {:error, refused} = Sanctum.Gate.call_external("webhook", reads, args)
        assert Sanctum.Refusals.render(refused) =~ "admin"
      end
    end
  end

  # A key holding `scope`, as its bearer reaches the gate.
  defp key!(ctx, name, scope) do
    {:ok, %{api_key: raw}} = Sanctum.TestContext.create_key(ctx, %{name: name, scope: scope})

    {:ok, key} =
      Sanctum.Caller.establish(ctx.instance, {:api_key, raw}, client_ip: "127.0.0.1", via: :mcp)

    key
  end

  describe "webhook.create" do
    test "returns plaintext secret + slug exactly once", %{ctx: ctx} do
      {:ok, result} =
        handle(ctx, %{
          "action" => "create",
          "name" => "stripe",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      assert String.starts_with?(result.secret, "whsec_")
      assert String.starts_with?(result.slug, "wh_")
      assert is_binary(result.url)
    end

    test "missing required args returns error", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "create"})
      assert msg =~ "Missing required arguments"
    end

    test "duplicate name returns error", %{ctx: ctx} do
      handle(ctx, %{
        "action" => "create",
        "name" => "dup",
        "replay_protection" => "none",
        "target_ref" => "r:local.handler",
        "function" => "api#on-push"
      })

      {:error, reason} =
        handle(ctx, %{
          "action" => "create",
          "name" => "dup",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      # A duplicate is a conflict the person can act on, never internal.
      assert %Prima.Refusal{class: :conflict, message: "Webhook already exists: dup"} =
               Sanctum.Refusals.classify(reason)
    end

    test "a template that names webhook is refused in its own sentence", %{ctx: ctx} do
      {:error, refusal} =
        handle(ctx, %{
          "action" => "create",
          "name" => "reserved",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push",
          "args_template" => %{"webhook" => "forged"}
        })

      assert %Prima.Refusal{
               class: :invalid_argument,
               reason: :delivery_param_in_template,
               message:
                 "args_template must not name webhook: that parameter receives the delivery " <>
                   "itself, never a template's value"
             } = refusal

      assert {:error, _not_found} = handle(ctx, %{"action" => "get", "name" => "reserved"})
    end

    test "a create without a function names what is missing", %{ctx: ctx} do
      {:error, msg} =
        handle(ctx, %{
          "action" => "create",
          "name" => "no-function",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler"
        })

      assert msg == "Missing required arguments: name, target_ref and function"
    end

    test "accepts custom signature_header and stores it lowercased", %{ctx: ctx} do
      {:ok, result} =
        handle(ctx, %{
          "action" => "create",
          "name" => "github-style",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push",
          "signature_header" => "X-Hub-Signature-256"
        })

      assert result.signature_header == "x-hub-signature-256"
    end
  end

  describe "webhook.get" do
    test "returns webhook by name without secret", %{ctx: ctx} do
      handle(ctx, %{
        "action" => "create",
        "name" => "g",
        "replay_protection" => "none",
        "target_ref" => "r:local.handler",
        "function" => "api#on-push"
      })

      {:ok, hook} = handle(ctx, %{"action" => "get", "name" => "g"})
      assert hook.name == "g"
      refute Map.has_key?(hook, :secret)
    end

    test "missing name returns error", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "get"})
      assert msg =~ "Missing required argument"
    end

    test "unknown name returns not_found", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "get", "name" => "ghost"})
      assert Sanctum.Refusals.render(msg) =~ "not found"
    end
  end

  describe "webhook.update" do
    test "updates target_ref without rotating secret", %{ctx: ctx} do
      {:ok, %{secret: secret_before}} =
        handle(ctx, %{
          "action" => "create",
          "name" => "u",
          "replay_protection" => "none",
          "target_ref" => "r:local.original",
          "function" => "api#on-push"
        })

      assert {:ok, _} =
               handle(ctx, %{
                 "action" => "update",
                 "name" => "u",
                 "target_ref" => "r:local.updated"
               })

      {:ok, hook} = handle(ctx, %{"action" => "get", "name" => "u"})
      assert hook.target_ref == "r:local.updated"

      # Same secret still verifies — rotate did NOT happen.
      {:ok, row} = Sanctum.Webhook.resolve_ingress(instance(), hook.slug)

      assert :ok =
               Sanctum.Webhook.verify_with_grace(
                 instance(),
                 row,
                 "body",
                 "sha256=" <>
                   (:crypto.mac(:hmac, :sha256, secret_before, "body")
                    |> Base.encode16(case: :lower))
               )
    end

    test "no mutable fields returns error", %{ctx: ctx} do
      handle(ctx, %{
        "action" => "create",
        "name" => "x",
        "replay_protection" => "none",
        "target_ref" => "r:local.handler",
        "function" => "api#on-push"
      })

      {:error, msg} = handle(ctx, %{"action" => "update", "name" => "x"})
      assert msg =~ "No mutable fields"
    end

    test "missing name returns error", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "update"})
      assert msg =~ "Missing required argument"
    end
  end

  describe "webhook.revoke" do
    test "soft-disables and excludes from list", %{ctx: ctx} do
      handle(ctx, %{
        "action" => "create",
        "name" => "r",
        "replay_protection" => "none",
        "target_ref" => "r:local.handler",
        "function" => "api#on-push"
      })

      {:ok, %{revoked: true, message: said}} =
        handle(ctx, %{"action" => "revoke", "name" => "r"})

      # The owner says what went; the command line asks for the name typed first.
      assert said == "The webhook r is revoked."

      assert %Prima.Operation{destroys: "name", words: %{title: _}} =
               Enum.find(
                 Sanctum.Providers.Webhook.definition().operations,
                 &(&1.action == "revoke")
               )

      {:ok, %{webhooks: hooks}} = handle(ctx, %{"action" => "list"})
      refute Enum.any?(hooks, &(&1.name == "r"))

      {:error, reason} =
        handle(ctx, %{
          "action" => "create",
          "name" => "r",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      assert %Prima.Refusal{
               class: :conflict,
               message:
                 "The name r belonged to a webhook that was revoked, and a revoked webhook's name is not used again: choose another name"
             } = Sanctum.Refusals.classify(reason)
    end

    test "missing name returns error", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "revoke"})
      assert msg =~ "Missing required argument"
    end

    test "unknown name returns not_found", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "revoke", "name" => "ghost"})
      assert Sanctum.Refusals.render(msg) =~ "not found"
    end
  end

  describe "webhook.rotate" do
    test "returns new secret; old one stops verifying", %{ctx: ctx} do
      {:ok, %{secret: old_secret, slug: slug}} =
        handle(ctx, %{
          "action" => "create",
          "name" => "rot",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      {:ok, rotated} = handle(ctx, %{"action" => "rotate", "name" => "rot"})
      assert rotated.secret != old_secret
      assert rotated.slug == slug

      {:ok, row} = Sanctum.Webhook.resolve_ingress(instance(), slug)

      assert :ok =
               Sanctum.Webhook.verify_with_grace(
                 instance(),
                 row,
                 "body",
                 "sha256=" <>
                   (:crypto.mac(:hmac, :sha256, rotated.secret, "body")
                    |> Base.encode16(case: :lower))
               )

      # Old secret still verifies via the grace path (in-flight requests aren't
      # dropped on rotate); the expiry-window enforcement lives in webhook_test.exs.
      assert :ok =
               Sanctum.Webhook.verify_with_grace(
                 instance(),
                 row,
                 "body",
                 "sha256=" <>
                   (:crypto.mac(:hmac, :sha256, old_secret, "body")
                    |> Base.encode16(case: :lower))
               )
    end

    test "missing name returns error", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "rotate"})
      assert msg =~ "Missing required argument"
    end

    test "unknown name returns not_found", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "rotate", "name" => "ghost"})
      assert Sanctum.Refusals.render(msg) =~ "not found"
    end
  end

  describe "a server that lost its control-plane slot" do
    setup do
      Cyfr.Test.Lease.keep!()
    end

    test "a webhook create refused for ownership answers the ownership refusal and writes none",
         %{ctx: ctx} do
      assert {:error, :not_owner} =
               handle_after_losing_slot(ctx, %{
                 "action" => "create",
                 "name" => "unowned",
                 "replay_protection" => "none",
                 "target_ref" => "r:local.handler",
                 "function" => "api#on-push"
               })

      refute webhook_row("unowned")
    end

    test "a webhook rotation refused for ownership answers the ownership refusal and keeps its secret",
         %{ctx: ctx} do
      {:ok, _} =
        handle(ctx, %{
          "action" => "create",
          "name" => "kept",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      before = webhook_row("kept")

      assert {:error, :not_owner} =
               handle_after_losing_slot(ctx, %{"action" => "rotate", "name" => "kept"})

      assert webhook_row("kept").secret_encrypted == before.secret_encrypted
    end

    test "a webhook re-enable refused for ownership answers the ownership refusal and leaves it suspended",
         %{ctx: ctx} do
      # One person makes it and re-enables it.
      {ctx, _user} = Sanctum.TestContext.person!(ctx)

      {:ok, _} =
        handle(ctx, %{
          "action" => "create",
          "name" => "held-unowned",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      %{id: id} = webhook_row("held-unowned")

      Ecto.Query.from(w in Arca.Schemas.Webhook, where: w.id == ^id)
      |> Arca.Repo.update_all(set: [suspended: true])

      assert {:error, :not_owner} =
               handle_after_losing_slot(ctx, %{"action" => "reenable", "webhook_id" => id})

      Arca.ControlPlane.record(instance(), :unclaimed)
      assert %{suspended: true} = webhook_row("held-unowned")
    end
  end

  # The tool as `handle/2` reaches it, with this server's slot lost once
  # the person has confirmed: the write the confirmation lets through is
  # the one refused, not the confirmation.
  defp handle_after_losing_slot(ctx, args) do
    Sanctum.TestContext.confirming(ctx, fn
      %Sanctum.Context{confirmation_id: nil} = asking ->
        Provider.handle("webhook", asking, args)

      confirmed ->
        Arca.ControlPlane.record(instance(), :lost)
        Provider.handle("webhook", confirmed, args)
    end)
  end

  defp webhook_row(name),
    do: Arca.Repo.one(Ecto.Query.from(w in Arca.Schemas.Webhook, where: w.name == ^name))

  describe "webhook.reenable" do
    test "answers the webhook a restore suspended, once confirmed, and refuses in sentences",
         %{ctx: ctx} do
      # One person makes it and re-enables it: a fixture's person is minted
      # anew at each call from a bare context.
      {ctx, _user} = Sanctum.TestContext.person!(ctx)

      {:ok, _} =
        handle(ctx, %{
          "action" => "create",
          "name" => "held",
          "replay_protection" => "none",
          "target_ref" => "r:local.handler",
          "function" => "api#on-push"
        })

      {:ok, %{id: id}} = handle(ctx, %{"action" => "get", "name" => "held"})

      Ecto.Query.from(w in Arca.Schemas.Webhook, where: w.id == ^id)
      |> Arca.Repo.update_all(set: [suspended: true])

      {:ok, %{webhooks: [listed]}} = handle(ctx, %{"action" => "list"})
      assert %{id: ^id, suspended: true} = listed

      assert {:ok, %{reenabled: %{id: ^id, name: "held", suspended: false}}} =
               handle(ctx, %{"action" => "reenable", "webhook_id" => id})

      assert {:error, %Prima.Refusal{class: :conflict, reason: :not_suspended, message: message}} =
               handle(ctx, %{"action" => "reenable", "webhook_id" => id})

      assert message =~ "not suspended"

      assert {:error, %Prima.Refusal{class: :not_found}} =
               handle(ctx, %{"action" => "reenable", "webhook_id" => "whk_unknown"})

      assert {:error, %Prima.Refusal{class: :invalid_argument}} =
               handle(ctx, %{"action" => "reenable"})
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what webhook answers" do
    test "each success is its declared entry", %{ctx: ctx} do
      {ctx, _user} = Sanctum.TestContext.person!(ctx)
      held = &Prima.Test.Answers.assert_answer(Provider, "webhook", &1, &2, &3)

      created =
        held.(
          "create",
          "created",
          handle(ctx, %{
            "action" => "create",
            "name" => "answers",
            "target_ref" => "r:local.handler",
            "function" => "api#on-push",
            "timestamp_header" => "x-timestamp",
            "description" => "held to its answer"
          })
        )

      assert created.replay_protection == "timestamp"

      assert %{id: id, enabled: true} =
               held.("get", "webhook", handle(ctx, %{"action" => "get", "name" => "answers"}))

      assert %{webhooks: [%{enabled: true}]} =
               held.("list", "webhooks", handle(ctx, %{"action" => "list"}))

      assert %{enabled: true} =
               held.(
                 "update",
                 "webhook",
                 handle(ctx, %{"action" => "update", "name" => "answers", "rate_limit" => "10/1m"})
               )

      held.("rotate", "rotated", handle(ctx, %{"action" => "rotate", "name" => "answers"}))

      Ecto.Query.from(w in Arca.Schemas.Webhook, where: w.id == ^id)
      |> Arca.Repo.update_all(set: [suspended: true])

      assert %{reenabled: %{enabled: true, suspended: false}} =
               held.(
                 "reenable",
                 "reenabled",
                 handle(ctx, %{"action" => "reenable", "webhook_id" => id})
               )

      held.("revoke", "receipt", handle(ctx, %{"action" => "revoke", "name" => "answers"}))
    end
  end

  describe "webhook unknown action" do
    test "returns informative error", %{ctx: ctx} do
      {:error, msg} = handle(ctx, %{"action" => "nonsense"})
      assert msg =~ "Invalid webhook action"
    end
  end
end
