# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.WebhookTest do
  use ExUnit.Case, async: false

  alias Sanctum.Webhook

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # Webhook create/update validates that target_ref names a registered
    # reagent; register the refs these tests point at.
    Sanctum.Test.EntryHelpers.register_test_entry("handler", "1.0.0", "r", %{})
    Sanctum.Test.EntryHelpers.register_test_entry("h", "1.0.0", "r", %{})

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  @function "api#on-push"

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # Supplies the function so each test stays a one-liner.
  defp create(ctx, opts) do
    confirmed_create(
      ctx,
      opts
      |> Map.put_new(:function, @function)
      # These fixtures name no timestamp/idempotency header, so they must
      # say so: `create/2` refuses a webhook whose replay posture was
      # never decided.
      |> Map.put_new(:replay_protection, "none")
    )
  end

  # Issuing a webhook's secret is a sensitive change: each create and
  # rotate here runs under the confirmation its person proved
  # (`Sanctum.TestContext.confirmed/3`), for exactly its own arguments.
  defp confirmed_create(ctx, opts) do
    ctx
    |> Sanctum.TestContext.confirmed_change("webhook.create", opts, opts[:name])
    |> Webhook.create(opts)
  end

  defp rotate(ctx, name) do
    ctx
    |> Sanctum.TestContext.confirmed_change("webhook.rotate", %{name: name}, name)
    |> Webhook.rotate(name)
  end

  describe "the target is read before anything else" do
    # A webhook must never be registered against a ref that does not
    # exist: it would go live the moment anyone published that name,
    # because delivery resolves the ref again at request time. The row is
    # read through the entry-facts port, which answers the exact
    # version a pinned ref names — so a target pinned to a version the
    # athanor no longer holds is refused on its own terms, not admitted on
    # its name.
    test "a target the athanor does not hold refuses, and not as a signature failure",
         %{ctx: ctx} do
      assert {:error, message} =
               create(ctx, %{name: "ghost", target_ref: "r:local.no-such-handler"})

      assert is_binary(message)
      assert message =~ "is not in the Compendium"

      # The refusals that belong to the signature and replay posture are
      # typed words; this one is a target refusal and none of them.
      refute message =~ "signature"
      refute message =~ "replay"
    end

    test "a target pinned to a version the athanor no longer holds refuses", %{ctx: ctx} do
      assert {:ok, _} = create(ctx, %{name: "pinned-ok", target_ref: "r:local.handler:1.0.0"})

      assert {:error, message} =
               create(ctx, %{name: "pinned-gone", target_ref: "r:local.handler:9.9.9"})

      assert message =~ "is not in the Compendium"
    end

    test "a ref that is not a ref refuses before the registry is asked", %{ctx: ctx} do
      assert {:error, message} = create(ctx, %{name: "junk", target_ref: "local.handler"})
      assert message =~ "Cannot use target_ref"
    end

    test "a target that is not a reagent refuses before the registry is asked", %{ctx: ctx} do
      for target <- ["t:local.handler", "t:local.handler:1.0.0", "agent:local.handler"] do
        assert {:error, {:invalid_argument, message}} =
                 create(ctx, %{name: "page", target_ref: target})

        assert message =~ "a webhook calls a reagent, whose reference begins with r:", target
      end

      assert {:error, :not_found} = Webhook.get(ctx, "page")
    end
  end

  describe "the function a delivery calls" do
    test "is stored and read back with the webhook", %{ctx: ctx} do
      assert {:ok, %{function: "api#on-push"}} =
               create(ctx, %{name: "fn", target_ref: "r:local.handler"})

      assert {:ok, %{function: "api#on-push"}} = Webhook.get(ctx, "fn")

      assert {:ok, %{function: "handle"}} = Webhook.update(ctx, "fn", %{function: "handle"})
      assert {:ok, %{function: "handle"}} = Webhook.get(ctx, "fn")
    end

    test "is required at create, and named by its canonical name", %{ctx: ctx} do
      assert {:error, "name, target_ref and function are required"} =
               Webhook.create(ctx, %{name: "no-fn", target_ref: "r:local.handler"})

      for function <- ["", "api#", "#on-push", "api#on push", 7, nil] do
        assert {:error, {:invalid_argument, message}} =
                 create(ctx, %{name: "bad-fn", target_ref: "r:local.handler", function: function})

        assert message =~ "function must name one function of the reagent", inspect(function)
      end

      {:ok, _} = create(ctx, %{name: "fn-update", target_ref: "r:local.handler"})

      assert {:error, {:invalid_argument, message}} =
               Webhook.update(ctx, "fn-update", %{function: "api#"})

      assert message =~ "function must name one function of the reagent"
      assert {:ok, %{function: "api#on-push"}} = Webhook.get(ctx, "fn-update")
    end
  end

  describe "replay protection is a decision, not a default" do
    # These call `Webhook.create/2` directly rather than through the
    # `create/2` helper, which supplies the decision by default.

    test "a webhook with no replay protection is refused unless it says so", %{ctx: ctx} do
      # Creation without a replay-protection header or explicit acknowledgement must fail.
      assert {:error, :replay_protection_required} =
               confirmed_create(ctx, %{
                 name: "unstated",
                 target_ref: "r:local.handler",
                 function: @function
               })

      # And nothing was written — the refusal precedes the insert.
      assert {:error, :not_found} = Sanctum.Webhook.get(ctx, "unstated")
    end

    test "saying 'none' explicitly is allowed", %{ctx: ctx} do
      assert {:ok, %{replay_protection: "none"}} =
               confirmed_create(ctx, %{
                 name: "stated-none",
                 target_ref: "r:local.handler",
                 function: @function,
                 replay_protection: "none"
               })
    end

    test "naming a header is its own decision", %{ctx: ctx} do
      assert {:ok, %{replay_protection: "timestamp"}} =
               confirmed_create(ctx, %{
                 name: "stated-ts",
                 target_ref: "r:local.handler",
                 function: @function,
                 timestamp_header: "x-timestamp"
               })

      assert {:ok, %{replay_protection: "idempotency_key"}} =
               confirmed_create(ctx, %{
                 name: "stated-idem",
                 target_ref: "r:local.handler",
                 function: @function,
                 idempotency_key_header: "x-delivery-id"
               })
    end

    # The create gate is a one-shot unless update is gated too. Clearing a
    # header is spelled `""`, so a webhook that passed the gate could be
    # walked back to accepting replays with nothing recording it — there is
    # no `replay_protection` column, only the two header fields, so the row
    # afterwards is indistinguishable from one created with "none".
    test "update cannot clear the last header without saying so", %{ctx: ctx} do
      {:ok, _} =
        confirmed_create(ctx, %{
          name: "walked-back",
          target_ref: "r:local.handler",
          function: @function,
          timestamp_header: "x-timestamp"
        })

      assert {:error, :replay_protection_required} =
               Sanctum.Webhook.update(ctx, "walked-back", %{timestamp_header: ""})

      # Still protected.
      assert {:ok, %{timestamp_header: "x-timestamp"}} = Sanctum.Webhook.get(ctx, "walked-back")

      # Stated, and it goes through.
      assert {:ok, _} =
               Sanctum.Webhook.update(ctx, "walked-back", %{
                 timestamp_header: "",
                 replay_protection: "none"
               })

      assert {:ok, %{timestamp_header: nil}} = Sanctum.Webhook.get(ctx, "walked-back")
    end

    test "update that swaps one header for the other needs no restatement", %{ctx: ctx} do
      {:ok, _} =
        confirmed_create(ctx, %{
          name: "swapped",
          target_ref: "r:local.handler",
          function: @function,
          timestamp_header: "x-timestamp"
        })

      assert {:ok, _} =
               Sanctum.Webhook.update(ctx, "swapped", %{
                 timestamp_header: "",
                 idempotency_key_header: "x-delivery-id"
               })
    end
  end

  describe "create/2" do
    test "generates whsec_/wh_ prefixed credentials and stores", %{ctx: ctx} do
      assert {:ok, result} = create(ctx, %{name: "github", target_ref: "r:local.handler"})

      assert String.starts_with?(result.secret, "whsec_")
      assert String.starts_with?(result.slug, "wh_")
      assert byte_size(result.secret) > 30
      assert result.target_ref == "r:local.handler"
      assert result.function == "api#on-push"
      assert result.args_template == %{}
      assert result.signature_header == "x-cyfr-signature"
      assert is_binary(result.url)
      assert String.ends_with?(result.url, "/hooks/" <> result.slug)
    end

    test "the URL is at the browser address when the server has one", %{ctx: ctx} do
      # A sender needs an absolute URL, at an address the settings name and
      # never a request's host.
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})

      assert {:ok, result} = create(ctx, %{name: "absolute", target_ref: "r:local.handler"})
      assert result.url == "https://cyfr.example.com/hooks/" <> result.slug
    end

    test "the URL is at the private address when the server has no browser address", %{
      ctx: ctx
    } do
      Cyfr.Test.SanctumValues.browser!(nil)

      assert {:ok, result} = create(ctx, %{name: "private", target_ref: "r:local.handler"})
      assert result.url == Sanctum.private_address(ctx.instance) <> "/hooks/" <> result.slug
    end

    test "stores args_template and reads it back via get/2", %{ctx: ctx} do
      {:ok, _} =
        create(ctx, %{
          name: "with-template",
          target_ref: "r:local.handler",
          args_template: %{"channel" => "alerts", "priority" => "high"}
        })

      {:ok, fetched} = Webhook.get(ctx, "with-template")
      assert fetched.args_template == %{"channel" => "alerts", "priority" => "high"}
      refute Map.has_key?(fetched, :secret)
      refute Map.has_key?(fetched, :secret_encrypted)
    end

    test "a template that names webhook is refused, and nothing is written", %{ctx: ctx} do
      assert {:error, :delivery_param_in_template} =
               create(ctx, %{
                 name: "reserved",
                 target_ref: "r:local.handler",
                 args_template: %{"webhook" => %{"body" => "forged"}}
               })

      assert {:error, :not_found} = Webhook.get(ctx, "reserved")

      # The old envelope's key is an ordinary argument name now.
      assert {:ok, %{args_template: %{"_webhook" => 1}}} =
               create(ctx, %{
                 name: "old-key",
                 target_ref: "r:local.handler",
                 args_template: %{"_webhook" => 1}
               })
    end

    test "rejects args_template that is not a map", %{ctx: ctx} do
      assert {:error, :invalid_args_template} =
               create(ctx, %{
                 name: "bad",
                 target_ref: "r:local.handler",
                 args_template: ["not", "an", "object"]
               })
    end

    test "rejects args_template larger than 16 KB", %{ctx: ctx} do
      huge = %{"data" => String.duplicate("x", 17 * 1024)}

      assert {:error, :args_template_too_large} =
               create(ctx, %{
                 name: "big",
                 target_ref: "r:local.handler",
                 args_template: huge
               })
    end

    test "duplicate name returns already_exists", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "dup", target_ref: "r:local.handler"})

      assert {:error, :already_exists} =
               create(ctx, %{name: "dup", target_ref: "r:local.handler"})
    end

    test "missing required fields returns error", %{ctx: ctx} do
      assert {:error, _} = create(ctx, %{})
      assert {:error, _} = create(ctx, %{name: "only-name"})
    end

    test "lowercases custom signature_header", %{ctx: ctx} do
      {:ok, result} =
        create(ctx, %{
          name: "case",
          target_ref: "r:local.handler",
          signature_header: "X-Hub-Signature-256"
        })

      assert result.signature_header == "x-hub-signature-256"
    end

    test "rejects a target_ref that names no registered reagent", %{ctx: ctx} do
      assert {:error, message} =
               create(ctx, %{name: "ghost", target_ref: "r:local.never-published"})

      assert message =~ "never-published"
    end
  end

  describe "list/1, get/2" do
    test "list excludes secrets", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "a", target_ref: "r:local.handler"})
      {:ok, _} = create(ctx, %{name: "b", target_ref: "r:local.handler"})

      {:ok, hooks} = Webhook.list(ctx)
      assert length(hooks) >= 2

      Enum.each(hooks, fn h ->
        refute Map.has_key?(h, :secret)
        refute Map.has_key?(h, :secret_encrypted)
      end)
    end

    test "get returns not_found for missing", %{ctx: ctx} do
      assert {:error, :not_found} = Webhook.get(ctx, "nope")
    end
  end

  describe "update/3" do
    test "changes args_template without rotating secret", %{ctx: ctx} do
      {:ok, %{secret: original_secret}} =
        create(ctx, %{name: "u", target_ref: "r:local.handler"})

      assert {:ok, updated} =
               Webhook.update(ctx, "u", %{args_template: %{"v" => 1}})

      assert updated.args_template == %{"v" => 1}

      # Same secret still verifies — proves rotate did not happen.
      assert :ok = verify_with_secret(ctx, "u", original_secret, "body")
    end

    test "an update whose template names webhook is refused", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "r", target_ref: "r:local.handler"})

      assert {:error, :delivery_param_in_template} =
               Webhook.update(ctx, "r", %{args_template: %{"webhook" => 1}})

      assert {:ok, %{args_template: %{}}} = Webhook.get(ctx, "r")
    end

    test "ignores unknown fields", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "i", target_ref: "r:local.handler"})

      assert {:error, :no_fields} = Webhook.update(ctx, "i", %{not_a_field: "x"})
    end

    test "returns not_found for missing webhook", %{ctx: ctx} do
      assert {:error, :not_found} = Webhook.update(ctx, "missing", %{description: "x"})
    end

    test "rejects repointing at an unregistered target_ref", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "repoint", target_ref: "r:local.handler"})

      assert {:error, message} =
               Webhook.update(ctx, "repoint", %{target_ref: "r:local.never-published"})

      assert message =~ "never-published"

      # Original target is untouched
      assert {:ok, %{target_ref: "r:local.handler"}} = Webhook.get(ctx, "repoint")
    end

    test "repointing at a registered target_ref succeeds", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "repoint-ok", target_ref: "r:local.handler"})

      assert {:ok, %{target_ref: "r:local.h"}} =
               Webhook.update(ctx, "repoint-ok", %{target_ref: "r:local.h"})
    end
  end

  describe "revoke/2" do
    test "soft-disables and excludes from list", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "rev", target_ref: "r:local.handler"})
      assert :ok = Webhook.revoke(ctx, "rev")

      {:ok, hooks} = Webhook.list(ctx)
      refute Enum.any?(hooks, &(&1.name == "rev"))
    end
  end

  describe "issuing a webhook's secret is a sensitive change" do
    test "a name already taken, standing or revoked, is refused before a confirmation is asked",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      {:ok, _} = create(person, %{name: "standing", target_ref: "r:local.handler"})
      {:ok, _} = create(person, %{name: "gone", target_ref: "r:local.handler"})
      :ok = Webhook.revoke(person, "gone")

      unproven = fn name ->
        Webhook.create(person, %{
          name: name,
          target_ref: "r:local.handler",
          function: @function,
          replay_protection: "none"
        })
      end

      assert {:error, :already_exists} = unproven.("standing")
      assert {:error, :name_revoked} = unproven.("gone")
    end

    test "created or rotated from a session with no proof, it answers the signal and mints nothing",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)

      assert {:error, {:confirmation_required, %{operation: "webhook.create"}}} =
               Webhook.create(person, %{
                 name: "unproven",
                 target_ref: "r:local.handler",
                 function: @function,
                 replay_protection: "none"
               })

      assert {:error, :not_found} = Webhook.get(person, "unproven")

      {:ok, %{secret: secret}} = create(person, %{name: "proven", target_ref: "r:local.handler"})

      assert {:error, {:confirmation_required, %{operation: "webhook.rotate"}}} =
               Webhook.rotate(person, "proven")

      assert {:ok, %{slug: slug}} = Webhook.get(person, "proven")
      assert :ok = verify_grace_with_slug(slug, secret, "body")
    end
  end

  # What a webhook runs and is given decides what its deliveries do, so its
  # person reads both before they sign.
  describe "what a creation asks" do
    setup %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)

      ask = fn template ->
        Webhook.create(person, %{
          name: "asked",
          target_ref: "r:local.handler",
          function: @function,
          args_template: template,
          replay_protection: "none"
        })
      end

      shown = fn template ->
        assert {:error, {:confirmation_required, %{id: id}}} = ask.(template)
        ref = Prima.Confirmation.ref(id)
        {:ok, row} = Arca.PendingConfirmations.get(Sanctum.Context.actor(person), ref)
        Jason.decode!(row.preview)
      end

      {:ok, ask: ask, shown: shown}
    end

    test "is the function it runs and each argument it is given, by its name and value", %{
      shown: shown
    } do
      assert %{"details" => details, "labels" => labels} =
               shown.(%{"folder" => "inbox, then done", "limits" => %{"b" => 2, "a" => [1]}})

      assert labels == [["runs", "What it runs"], ["given", "What it is given"]]
      assert details["runs"] == "#{@function} of r:local.handler"
      assert ["folder = \"inbox, then done\"", "limits = " <> limits] = details["given"]
      assert Jason.decode!(limits) == %{"a" => [1], "b" => 2}
      assert shown.(%{})["details"]["given"] == "nothing beside the delivery"
    end

    test "never a value under a secret's name, which its proof still binds", %{shown: shown} do
      planted = "sk-planted-1f9d2c7b5e"

      preview =
        shown.(%{"auth" => %{"api_key" => planted}, "api_token" => planted, "mode" => "on"})

      refute inspect(preview) =~ planted
      assert "mode = \"on\"" in preview["details"]["given"]
    end

    # An argument may be as long as the webhook takes: the one bound on the
    # whole decides, not the length of one.
    test "shows an argument of any length the webhook takes whole", %{shown: shown} do
      longest = 16 * 1024 - byte_size(~s({"text":""}))

      for text <- [String.duplicate("a prompt, ", 150), String.duplicate("x", longest)] do
        assert shown.(%{"text" => text})["details"]["given"] == [~s(text = "#{text}")]
      end
    end

    test "is refused when it is too long to show whole, and nothing is asked", %{ask: ask} do
      # Within the webhook's bound as it is stored, past the preview's as a
      # person reads it: each quote is written out.
      assert {:error, %Prima.Refusal{reason: {:too_long, "given"}, message: sentence}} =
               ask.(%{"text" => String.duplicate(~s("), 7_000)})

      assert sentence =~ "Name fewer or shorter items under “What it is given”."
    end
  end

  describe "rotate/2" do
    test "old secret keeps verifying during the grace window, dropped after expiry",
         %{ctx: ctx} do
      {:ok, %{secret: old_secret, slug: slug, url: url}} =
        create(ctx, %{name: "rot", target_ref: "r:local.handler"})

      assert {:ok, rotated} = rotate(ctx, "rot")
      assert rotated.secret != old_secret
      # URL is unchanged across rotation — same slug.
      assert rotated.url == url
      assert rotated.slug == slug

      # New secret verifies. Old secret ALSO verifies via the grace path
      # (in-flight requests aren't dropped).
      assert :ok = verify_grace_with_slug(slug, rotated.secret, "body")
      assert :ok = verify_grace_with_slug(slug, old_secret, "body")

      # Expire the grace window; the old secret is now rejected, new still ok.
      import Ecto.Query
      past = DateTime.add(DateTime.utc_now(), -60, :second) |> DateTime.truncate(:microsecond)

      from(w in Arca.Schemas.Webhook, where: w.slug == ^slug)
      |> Arca.Repo.update_all(set: [previous_secret_expires_at: past])

      assert :ok = verify_grace_with_slug(slug, rotated.secret, "body")
      assert {:error, :signature_mismatch} = verify_grace_with_slug(slug, old_secret, "body")
    end

    test "the answer carries when the old secret stops verifying, as it is stored",
         %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "until", target_ref: "r:local.handler"})
      assert {:ok, rotated} = rotate(ctx, "until")

      assert rotated |> Map.keys() |> Enum.sort() ==
               [:name, :previous_expires_at, :rotated_at, :secret, :slug, :url]

      import Ecto.Query
      slug = rotated.slug

      stored =
        Arca.Repo.one!(
          from(w in Arca.Schemas.Webhook,
            where: w.slug == ^slug,
            select: w.previous_secret_expires_at
          )
        )

      assert rotated.previous_expires_at == DateTime.to_iso8601(stored)
    end

    # The card is read before the rotation: its sentence names the grace
    # the rotation then grants, never a cutover.
    test "the rotate card's sentence names the grace the old secret keeps", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "graced", target_ref: "r:local.handler"})
      assert {:ok, rotated} = rotate(ctx, "graced")
      {:ok, rotated_at, _} = DateTime.from_iso8601(rotated.rotated_at)
      {:ok, expires_at, _} = DateTime.from_iso8601(rotated.previous_expires_at)
      hours = round(DateTime.diff(expires_at, rotated_at, :second) / 3600)

      assert Sanctum.Catalog.words("webhook.rotate").sentence ==
               "Deliveries signed with the old secret keep running for #{hours} hours. " <>
                 "To end them now, revoke the webhook."

      assert hours == 24
    end

    test "returns not_found for missing webhook", %{ctx: ctx} do
      assert {:error, :not_found} = Webhook.rotate(ctx, "ghost")
    end
  end

  # ============================================================================
  # A declared restore
  # ============================================================================

  # The declared restore as the boot runs it (`Arca.SecurityTransitions`):
  # every webhook suspended. Answers the restore id.
  defp declared_restore! do
    {:ok, restore_id} =
      Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance()), :none)

    {:ok, %{restore_id: ^restore_id}} = Arca.SecurityTransitions.restore(instance(), slot: :none)
    restore_id
  end

  defp suspend!(ctx, name) do
    import Ecto.Query

    {1, _} =
      from(w in Arca.Schemas.Webhook, where: w.athanor_id == ^ctx.athanor_id and w.name == ^name)
      |> Arca.Repo.update_all(set: [suspended: true])

    :ok
  end

  defp stored_hook(id), do: Arca.Repo.get!(Arca.Schemas.Webhook, id)

  defp reenable_confirmed(ctx, id),
    do: Sanctum.TestContext.confirming(ctx, &Webhook.reenable(&1, id))

  # A delivery as the ingress plugs take it: the row its slug resolves to,
  # verified with the secret the sender signs with.
  defp deliver(slug, secret, body) do
    with {:ok, hook} <- Webhook.resolve_ingress(instance(), slug) do
      Webhook.verify_with_grace(instance(), hook, body, "sha256=" <> hmac_hex(secret, body))
    end
  end

  describe "a webhook a declared restore suspended" do
    test "releases no secret: its delivery is refused as an unknown slug's is", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{name: "restored", target_ref: "r:local.handler"})

      assert {:ok, %{signing_secrets: _}} = Webhook.resolve_ingress(instance(), slug)
      assert :ok = deliver(slug, secret, "body")

      declared_restore!()

      assert Webhook.resolve_ingress(instance(), slug) ==
               Webhook.resolve_ingress(instance(), "wh_no_such_slug")

      assert {:error, :not_found} = Webhook.resolve_ingress(instance(), slug)
      assert {:error, :not_found} = deliver(slug, secret, "body")
    end

    test "is listed as suspended, by the id that re-enables it", %{ctx: ctx} do
      {:ok, _} = create(ctx, %{name: "held", target_ref: "r:local.handler"})
      {:ok, _} = create(ctx, %{name: "live", target_ref: "r:local.h"})
      :ok = suspend!(ctx, "held")

      {:ok, hooks} = Webhook.list(ctx)
      by_name = Map.new(hooks, &{&1.name, &1})

      assert %{suspended: true, id: "whk_" <> _} = by_name["held"]
      assert %{suspended: false} = by_name["live"]
      refute Map.has_key?(by_name["held"], :secret)
    end
  end

  describe "reenable/2" do
    setup %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{name: "held", target_ref: "r:local.handler"})

      {:ok, %{id: id}} = Webhook.get(ctx, "held")
      :ok = suspend!(ctx, "held")
      # The person who made it, read off its row: a fixture's person is
      # minted anew at each call, so asking for one again names another.
      person = %{ctx | user_id: stored_hook(id).created_by}
      %{id: id, slug: slug, secret: secret, person: person}
    end

    test "asks the person's fresh confirmation, then deliveries verify again", %{
      person: person,
      id: id,
      slug: slug,
      secret: secret
    } do
      assert {:error, {:confirmation_required, %{operation: "webhook.reenable"}}} =
               Webhook.reenable(%{person | confirmation_id: nil}, id)

      assert %{suspended: true} = stored_hook(id)

      assert {:ok, %{id: ^id, name: "held", suspended: false} = hook} =
               reenable_confirmed(person, id)

      refute Map.has_key?(hook, :secret)
      assert %{suspended: false, enabled: true} = stored_hook(id)
      assert :ok = deliver(slug, secret, "body")
    end

    test "another person's webhook is not found, and asks no confirmation", %{id: id} do
      {other, _user} =
        Sanctum.TestContext.person!(
          %{Sanctum.TestContext.local() | user_id: "local|local|other"},
          %{email: "other@example.com"}
        )

      assert {:error, :not_found} =
               Webhook.reenable(%{other | confirmation_id: nil}, id)

      assert %{suspended: true} = stored_hook(id)
    end

    test "a revoked webhook is never revived, and a standing one is not suspended", %{
      ctx: ctx,
      person: person,
      id: id
    } do
      :ok = Webhook.revoke(ctx, "held")

      assert {:error, :revoked} =
               Webhook.reenable(%{person | confirmation_id: nil}, id)

      assert %{enabled: false} = stored_hook(id)

      {:ok, _} = create(person, %{name: "live", target_ref: "r:local.h"})
      {:ok, %{id: live}} = Webhook.get(ctx, "live")

      assert {:error, :not_suspended} =
               Webhook.reenable(%{person | confirmation_id: nil}, live)
    end
  end

  describe "verify_with_grace/4" do
    test "verifies a correctly-signed payload", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{name: "v", target_ref: "r:local.handler"})

      body = ~s({"hello":"world"})
      assert :ok = verify_with_slug(slug, secret, body)
    end

    test "rejects tampered body", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{name: "tamper", target_ref: "r:local.handler"})

      body = ~s({"hello":"world"})
      sig = "sha256=" <> hmac_hex(secret, body)
      tampered = ~s({"hello":"WORLD"})

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)

      assert {:error, :signature_mismatch} =
               Webhook.verify_with_grace(instance(), hook, tampered, sig)
    end

    test "rejects malformed signature header", %{ctx: ctx} do
      {:ok, %{slug: slug}} = create(ctx, %{name: "m", target_ref: "r:local.handler"})
      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)

      assert {:error, :malformed_signature} =
               Webhook.verify_with_grace(instance(), hook, "body", "no-prefix")

      assert {:error, :malformed_signature} =
               Webhook.verify_with_grace(instance(), hook, "body", "")
    end
  end

  describe "verify_with_grace/5 (replay protection)" do
    test "verifies a timestamped payload within the skew window", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{
          name: "ts-ok",
          target_ref: "r:local.handler",
          timestamp_header: "X-Cyfr-Timestamp"
        })

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)
      assert hook.timestamp_header == "x-cyfr-timestamp"

      body = ~s({"event":"x"})
      ts = System.system_time(:second) |> Integer.to_string()
      payload = ts <> "." <> body
      sig = "sha256=" <> hmac_hex(secret, payload)

      assert :ok = Webhook.verify_with_grace(instance(), hook, body, sig, ts)
    end

    test "rejects timestamps outside the skew window", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{
          name: "ts-skew",
          target_ref: "r:local.handler",
          timestamp_header: "X-Cyfr-Timestamp"
        })

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)

      body = "{}"
      stale_ts = (System.system_time(:second) - 600) |> Integer.to_string()
      payload = stale_ts <> "." <> body
      sig = "sha256=" <> hmac_hex(secret, payload)

      assert {:error, :timestamp_skew} =
               Webhook.verify_with_grace(instance(), hook, body, sig, stale_ts)
    end

    test "the skew window is the platform setting, taken by the next delivery", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{
          name: "ts-window",
          target_ref: "r:local.handler",
          timestamp_header: "X-Cyfr-Timestamp"
        })

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)

      body = "{}"
      ts = (System.system_time(:second) - 600) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, ts <> "." <> body)

      assert {:error, :timestamp_skew} =
               Webhook.verify_with_grace(instance(), hook, body, sig, ts)

      Cyfr.Test.Settings.put("webhook_max_skew_seconds", 900)
      assert :ok = Webhook.verify_with_grace(instance(), hook, body, sig, ts)
    end

    @tag :capture_log
    test "a window the store cannot answer refuses the delivery", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{
          name: "ts-outage",
          target_ref: "r:local.handler",
          timestamp_header: "X-Cyfr-Timestamp"
        })

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)

      body = "{}"
      ts = System.system_time(:second) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, ts <> "." <> body)

      Cyfr.Test.Settings.expire("webhook_max_skew_seconds")
      Cyfr.Test.Settings.break_store!()

      # A delivery inside the window, refused: the window cannot be read,
      # so it is not admitted against a window this member cannot see.
      assert {:error, :unavailable} = Webhook.verify_with_grace(instance(), hook, body, sig, ts)
    end

    test "rejects malformed (non-integer) timestamps", %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{name: "ts-bad", target_ref: "r:local.handler"})

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)

      body = "{}"
      sig = "sha256=" <> hmac_hex(secret, "0." <> body)

      assert {:error, :malformed_timestamp} =
               Webhook.verify_with_grace(instance(), hook, body, sig, "not-a-number")
    end

    test "without a timestamp arg, body-only HMAC verifies (replay protection off)",
         %{ctx: ctx} do
      {:ok, %{slug: slug, secret: secret}} =
        create(ctx, %{name: "no-ts", target_ref: "r:local.handler"})

      {:ok, hook} = Webhook.resolve_ingress(instance(), slug)
      body = ~s({"a":1})
      sig = "sha256=" <> hmac_hex(secret, body)

      assert :ok = Webhook.verify_with_grace(instance(), hook, body, sig)
      assert :ok = Webhook.verify_with_grace(instance(), hook, body, sig, nil)
    end

    test "empty timestamp_header on create stores nil (replay protection off)", %{ctx: ctx} do
      {:ok, %{slug: slug}} =
        create(ctx, %{
          name: "empty-ts",
          target_ref: "r:local.handler",
          timestamp_header: ""
        })

      {:ok, hook} = Arca.WebhookStorage.get_by_slug(instance(), slug)
      assert hook.timestamp_header == nil
    end

    # Clearing the final replay header requires an explicit choice
    # to disable replay protection.
    test "update clears timestamp_header on an empty string, once the decision is stated",
         %{ctx: ctx} do
      {:ok, %{slug: slug}} =
        create(ctx, %{
          name: "clear-ts",
          target_ref: "r:local.handler",
          timestamp_header: "X-Cyfr-Timestamp"
        })

      {:ok, hook} = Arca.WebhookStorage.get_by_slug(instance(), slug)
      assert hook.timestamp_header == "x-cyfr-timestamp"

      assert {:error, :replay_protection_required} =
               Webhook.update(ctx, "clear-ts", %{timestamp_header: ""})

      assert {:ok, _} =
               Webhook.update(ctx, "clear-ts", %{
                 timestamp_header: "",
                 replay_protection: "none"
               })

      {:ok, hook} = Arca.WebhookStorage.get_by_slug(instance(), slug)
      assert hook.timestamp_header == nil
    end
  end

  describe "decode_args_template/1" do
    test "valid JSON object decodes" do
      assert {:ok, %{"k" => "v"}} = Webhook.decode_args_template(~s({"k":"v"}))
    end

    test "non-object JSON returns :not_an_object" do
      assert {:error, :not_an_object} = Webhook.decode_args_template(~s([1,2,3]))
      assert {:error, :not_an_object} = Webhook.decode_args_template("42")
    end

    test "invalid JSON returns :invalid_json" do
      assert {:error, :invalid_json} = Webhook.decode_args_template(~s({broken))
    end

    test "a stored template that names webhook is refused, as creation refuses it" do
      assert {:error, :delivery_param_in_template} =
               Webhook.decode_args_template(~s({"note":"n","webhook":{"body":"forged"}}))
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp hmac_hex(secret, body) do
    :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
  end

  defp verify_with_slug(slug, secret, body) do
    {:ok, hook} = Webhook.resolve_ingress(instance(), slug)
    sig = "sha256=" <> hmac_hex(secret, body)
    Webhook.verify_with_grace(instance(), hook, body, sig)
  end

  # The same check, named for the cases that exercise the grace window.
  defp verify_grace_with_slug(slug, secret, body),
    do: verify_with_slug(slug, secret, body)

  defp verify_with_secret(ctx, name, secret, body) do
    {:ok, hook_meta} = Webhook.get(ctx, name)
    {:ok, hook_row} = Webhook.resolve_ingress(instance(), hook_meta.slug)
    sig = "sha256=" <> hmac_hex(secret, body)
    Webhook.verify_with_grace(instance(), hook_row, body, sig)
  end
end
