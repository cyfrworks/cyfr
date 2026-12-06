# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.VerifyWebhookSignatureTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias CyfrWeb.Plugs.VerifyWebhookSignature
  alias Sanctum.Webhook

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp create_hook!(ctx, name, opts \\ []) do
    Sanctum.Test.EntryHelpers.register_test_entry("handler", "1.0.0", "r", %{})
    profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.handler")

    {:ok, result} =
      Sanctum.TestContext.create_webhook(
        ctx,
        Map.merge(
          %{name: name, target_ref: "r:local.handler", function: "api#run", profile_id: profile},
          Map.new(opts)
        )
        |> Map.put_new(:replay_protection, "none")
      )

    result
  end

  # A delivery as the pipeline hands it to the plug: on the `/hooks/:slug`
  # route, its raw body read, and the slug's lookup made as
  # `WebhookRateLimit` makes it before this plug runs.
  defp build_request(slug, body, headers) do
    conn =
      slug
      |> hook_conn(body)
      |> Plug.Conn.assign(:raw_body, body)

    Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
  end

  defp hook_conn(slug, body) do
    instance = Arca.Test.SuiteBoot.instance()

    Plug.Test.conn(:post, "/hooks/" <> slug, body)
    |> CyfrWeb.Ingress.put_instance(instance)
    |> Map.put(:path_params, %{"slug" => slug})
    |> Plug.Conn.assign(:webhook_lookup, Webhook.resolve_ingress(instance, slug))
  end

  defp hmac_hex(secret, body) do
    :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
  end

  # A signature refusal as the sender reads it: a 401 whose body names the
  # reason, the header it concerns and the format a sender signs in.
  defp refused_401(result) do
    assert result.halted
    assert result.status == 401
    Jason.decode!(result.resp_body)
  end

  defp unauthenticated(message), do: %{"code" => "unauthenticated", "message" => message}

  test "200/passthrough on valid signature, assigns :webhook", %{ctx: ctx} do
    %{slug: slug, secret: secret} = create_hook!(ctx, "valid")
    body = ~s({"event":"x"})
    sig = "sha256=" <> hmac_hex(secret, body)

    conn = build_request(slug, body, [{"x-cyfr-signature", sig}])

    result = VerifyWebhookSignature.call(conn, [])

    refute result.halted
    assert %{slug: ^slug} = result.assigns[:webhook]
    assert result.assigns[:raw_body] == body
  end

  test "the verified connection carries no signing secret, cached or assigned", %{ctx: ctx} do
    %{slug: slug, secret: secret} = create_hook!(ctx, "scrubbed")
    body = ~s({"event":"x"})
    sig = "sha256=" <> hmac_hex(secret, body)

    # The rate limiter resolves the slug first and caches what it read.
    conn =
      build_request(slug, body, [{"x-cyfr-signature", sig}])
      |> CyfrWeb.Plugs.WebhookRateLimit.call(%{})

    assert {:ok, %{signing_secrets: _}} = conn.assigns[:webhook_lookup]

    result = VerifyWebhookSignature.call(conn, [])

    refute result.halted
    refute Map.has_key?(result.assigns, :webhook_lookup)
    refute Map.has_key?(result.assigns[:webhook], :signing_secrets)
    refute Map.has_key?(result.assigns[:webhook], :secret_encrypted)
    refute inspect(result) =~ secret
  end

  test "a refused delivery leaves no signing secret on the connection either", %{ctx: ctx} do
    %{slug: slug} = create_hook!(ctx, "scrubbed-refused")

    conn =
      build_request(slug, "{}", [{"x-cyfr-signature", "sha256=00"}])
      |> CyfrWeb.Plugs.WebhookRateLimit.call(%{})

    result = VerifyWebhookSignature.call(conn, [])

    assert result.status == 401
    refute Map.has_key?(result.assigns, :webhook_lookup)
    refute Map.has_key?(result.assigns, :webhook)
  end

  test "500 when the stored secret cannot be opened — not the sender's signature", %{ctx: ctx} do
    %{slug: slug, secret: secret} = create_hook!(ctx, "unreadable")

    Arca.Repo.update_all(
      Ecto.Query.from(w in Arca.Schemas.Webhook, where: w.slug == ^slug),
      set: [secret_encrypted: "not a sealed secret"]
    )

    body = "{}"
    conn = build_request(slug, body, [{"x-cyfr-signature", "sha256=" <> hmac_hex(secret, body)}])

    result = VerifyWebhookSignature.call(conn, [])

    assert result.halted
    assert result.status == 500
  end

  test "404 on unknown slug" do
    conn = build_request("wh_does_not_exist", "{}", [{"x-cyfr-signature", "sha256=abc"}])

    result = VerifyWebhookSignature.call(conn, [])

    assert result.halted
    assert result.status == 404
    assert result.resp_body =~ "not_found"
  end

  test "503 when the rate limiter's cached lookup says the store could not answer" do
    conn =
      build_request("wh_any", "{}", [{"x-cyfr-signature", "sha256=00"}])
      |> Plug.Conn.assign(:webhook_lookup, {:error, :unavailable})

    result = VerifyWebhookSignature.call(conn, [])

    assert result.halted
    assert result.status == 503
    assert Plug.Conn.get_resp_header(result, "retry-after") == ["5"]
    assert result.resp_body =~ "unavailable"
  end

  test "503 when the store cannot answer the slug's lookup, never a 404" do
    drop_webhooks!()
    conn = build_request("wh_any", "{}", [{"x-cyfr-signature", "sha256=00"}])
    assert conn.assigns.webhook_lookup == {:error, :unavailable}

    result = VerifyWebhookSignature.call(conn, [])

    assert result.halted
    assert result.status == 503
  end

  # An outage, simulated: the table is gone.
  defp drop_webhooks!, do: Arca.Repo.query!("DROP TABLE webhooks")

  test "404 on disabled webhook (no enumeration leak)", %{ctx: ctx} do
    %{slug: slug, secret: secret} = create_hook!(ctx, "to-disable")
    :ok = Webhook.revoke(ctx, "to-disable")

    body = "{}"
    sig = "sha256=" <> hmac_hex(secret, body)

    conn = build_request(slug, body, [{"x-cyfr-signature", sig}])

    result = VerifyWebhookSignature.call(conn, [])

    assert result.halted
    assert result.status == 404
  end

  test "401 on missing signature header", %{ctx: ctx} do
    %{slug: slug} = create_hook!(ctx, "missing-sig")
    conn = build_request(slug, "{}", [])

    result = VerifyWebhookSignature.call(conn, [])

    assert refused_401(result) ==
             unauthenticated(
               "This delivery carries no x-cyfr-signature header: send sha256=<hex>, the " <>
                 "HMAC-SHA256 of the body under the webhook's secret, in lowercase hex"
             )
  end

  test "401 on malformed signature header", %{ctx: ctx} do
    %{slug: slug} = create_hook!(ctx, "malformed")

    conn = build_request(slug, "{}", [{"x-cyfr-signature", "not-prefixed-correctly"}])

    result = VerifyWebhookSignature.call(conn, [])

    assert refused_401(result) ==
             unauthenticated(
               "The x-cyfr-signature header is not sha256=<hex>, the HMAC-SHA256 of the " <>
                 "body under the webhook's secret, in lowercase hex"
             )
  end

  test "401 on signature mismatch", %{ctx: ctx} do
    %{slug: slug} = create_hook!(ctx, "mismatch")
    conn = build_request(slug, ~s({"x":1}), [{"x-cyfr-signature", "sha256=deadbeef"}])

    result = VerifyWebhookSignature.call(conn, [])

    assert refused_401(result) ==
             unauthenticated(
               "The signature does not match: sign the exact body with the webhook's current secret"
             )
  end

  test "401 when signature signed against different body (tamper detection)", %{ctx: ctx} do
    %{slug: slug, secret: secret} = create_hook!(ctx, "tamper")
    signed_body = ~s({"original":true})
    sig = "sha256=" <> hmac_hex(secret, signed_body)

    delivered_body = ~s({"tampered":true})
    conn = build_request(slug, delivered_body, [{"x-cyfr-signature", sig}])

    result = VerifyWebhookSignature.call(conn, [])

    assert refused_401(result) ==
             unauthenticated(
               "The signature does not match: sign the exact body with the webhook's current secret"
             )
  end

  test "400 when raw_body assign is missing — a malformed request, not a server fault",
       %{ctx: ctx} do
    %{slug: slug, secret: secret} = create_hook!(ctx, "no-raw-body")
    body = "{}"
    sig = "sha256=" <> hmac_hex(secret, body)

    # No raw body: what a sender using an unsupported content type
    # produces. `Plug.Parsers`' `pass: ["*/*"]` means no parser matches, so
    # `RawBodyReader` never runs and there is nothing to verify against,
    # and a retry can never succeed.
    conn =
      slug
      |> hook_conn(body)
      |> Plug.Conn.put_req_header("x-cyfr-signature", sig)

    result = VerifyWebhookSignature.call(conn, [])

    assert result.halted
    assert result.status == 400
  end

  describe "replay protection (timestamp_header set)" do
    test "401 when timestamp header is missing on a webhook configured for it", %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "ts-missing", timestamp_header: "X-Cyfr-Timestamp")

      body = ~s({"event":"x"})
      ts = System.system_time(:second) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, ts <> "." <> body)

      conn = build_request(slug, body, [{"x-cyfr-signature", sig}])
      result = VerifyWebhookSignature.call(conn, [])

      assert refused_401(result) ==
               unauthenticated(
                 "This webhook requires the x-cyfr-timestamp header: the time the delivery " <>
                   "is sent, in Unix seconds, signed with the body as <time>.<body>"
               )
    end

    test "401 on a missing signature names <time>.<body> as what is signed", %{ctx: ctx} do
      %{slug: slug} = create_hook!(ctx, "ts-no-sig", timestamp_header: "X-Cyfr-Timestamp")

      ts = System.system_time(:second) |> Integer.to_string()
      conn = build_request(slug, "{}", [{"x-cyfr-timestamp", ts}])

      result = VerifyWebhookSignature.call(conn, [])

      assert refused_401(result) ==
               unauthenticated(
                 "This delivery carries no x-cyfr-signature header: send sha256=<hex>, the " <>
                   "HMAC-SHA256 of <time>.<body> (the x-cyfr-timestamp header's value, a dot " <>
                   "and the exact body) under the webhook's secret, in lowercase hex"
               )
    end

    test "200 when valid timestamp + signed payload arrive together", %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "ts-valid", timestamp_header: "X-Cyfr-Timestamp")

      body = ~s({"event":"x"})
      ts = System.system_time(:second) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, ts <> "." <> body)

      conn =
        build_request(slug, body, [
          {"x-cyfr-signature", sig},
          {"x-cyfr-timestamp", ts}
        ])

      result = VerifyWebhookSignature.call(conn, [])

      refute result.halted
      assert result.assigns[:webhook].slug == slug
    end

    test "401 when timestamp is outside the skew window", %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "ts-skewed", timestamp_header: "X-Cyfr-Timestamp")

      body = "{}"
      stale = (System.system_time(:second) - 600) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, stale <> "." <> body)

      conn =
        build_request(slug, body, [
          {"x-cyfr-signature", sig},
          {"x-cyfr-timestamp", stale}
        ])

      result = VerifyWebhookSignature.call(conn, [])

      # Told apart from a wrong signature: the signature over the stale
      # time is right.
      assert refused_401(result) ==
               unauthenticated(
                 "The x-cyfr-timestamp header's time is too far from now to accept: sign " <>
                   "each delivery with the time it is sent"
               )
    end

    test "401 naming the header when the timestamp is not whole Unix seconds", %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "ts-malformed", timestamp_header: "X-Cyfr-Timestamp")

      body = "{}"
      sig = "sha256=" <> hmac_hex(secret, "2026-11-14T12:00:00Z." <> body)

      conn =
        build_request(slug, body, [
          {"x-cyfr-signature", sig},
          {"x-cyfr-timestamp", "2026-11-14T12:00:00Z"}
        ])

      assert refused_401(VerifyWebhookSignature.call(conn, [])) ==
               unauthenticated("The x-cyfr-timestamp header is not a time in whole Unix seconds")
    end

    test "401 naming the signed form when the body alone was signed", %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "ts-unsigned-time", timestamp_header: "X-Cyfr-Timestamp")

      body = "{}"
      ts = System.system_time(:second) |> Integer.to_string()

      conn =
        build_request(slug, body, [
          {"x-cyfr-signature", "sha256=" <> hmac_hex(secret, body)},
          {"x-cyfr-timestamp", ts}
        ])

      assert refused_401(VerifyWebhookSignature.call(conn, [])) ==
               unauthenticated(
                 "The signature does not match: sign <time>.<body>, the x-cyfr-timestamp " <>
                   "header's value, a dot and the exact body, with the webhook's current secret"
               )
    end

    @tag :capture_log
    test "503 when the skew window cannot be read — the delivery is refused, not admitted",
         %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "ts-window-outage", timestamp_header: "X-Cyfr-Timestamp")

      body = "{}"
      ts = System.system_time(:second) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, ts <> "." <> body)

      conn =
        build_request(slug, body, [
          {"x-cyfr-signature", sig},
          {"x-cyfr-timestamp", ts}
        ])

      Cyfr.Test.Settings.expire("webhook_max_skew_seconds")
      Cyfr.Test.Settings.break_store!()

      result = VerifyWebhookSignature.call(conn, [])

      assert result.halted
      assert result.status == 503
      assert Plug.Conn.get_resp_header(result, "retry-after") == ["5"]
      assert result.resp_body =~ "unavailable"
    end

    test "without timestamp_header on the webhook, no timestamp header is required", %{ctx: ctx} do
      %{slug: slug, secret: secret} = create_hook!(ctx, "no-ts-required")

      body = ~s({"event":"y"})
      sig = "sha256=" <> hmac_hex(secret, body)

      conn = build_request(slug, body, [{"x-cyfr-signature", sig}])
      result = VerifyWebhookSignature.call(conn, [])

      refute result.halted
      assert result.assigns[:webhook].slug == slug
    end
  end

  describe "telemetry on verify failures" do
    setup do
      handler_id = "test-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach_many(
        handler_id,
        [
          [:cyfr, :emissary, :webhook, :verify_failed],
          [:cyfr, :emissary, :webhook, :verify_succeeded]
        ],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      :ok
    end

    test "emits :verify_succeeded on the happy path", %{ctx: ctx} do
      %{slug: slug, secret: secret} = create_hook!(ctx, "tel-success")
      body = ~s({"event":"x"})
      sig = "sha256=" <> hmac_hex(secret, body)

      conn = build_request(slug, body, [{"x-cyfr-signature", sig}])
      result = VerifyWebhookSignature.call(conn, [])

      refute result.halted

      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :verify_succeeded], %{count: 1},
                      %{slug: ^slug, webhook_id: webhook_id}}

      assert is_binary(webhook_id)
    end

    test "emits :signature_mismatch on bad signature", %{ctx: ctx} do
      %{slug: slug} = create_hook!(ctx, "tel-mismatch")
      conn = build_request(slug, "{}", [{"x-cyfr-signature", "sha256=00"}])
      VerifyWebhookSignature.call(conn, [])

      assert_receive {:telemetry, _event, %{count: 1},
                      %{slug: ^slug, reason: :signature_mismatch}}
    end

    test "emits :missing_signature when header is absent", %{ctx: ctx} do
      %{slug: slug} = create_hook!(ctx, "tel-nosig")
      conn = build_request(slug, "{}", [])
      VerifyWebhookSignature.call(conn, [])

      assert_receive {:telemetry, _, _, %{slug: ^slug, reason: :missing_signature}}
    end

    test "emits :not_found_or_disabled on unknown slug" do
      conn = build_request("wh_nope", "{}", [{"x-cyfr-signature", "sha256=00"}])
      VerifyWebhookSignature.call(conn, [])

      assert_receive {:telemetry, _, _, %{reason: :not_found_or_disabled}}
    end

    test "emits :timestamp_skew when timestamp is too old", %{ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "tel-skew", timestamp_header: "X-Cyfr-Timestamp")

      stale = (System.system_time(:second) - 600) |> Integer.to_string()
      sig = "sha256=" <> hmac_hex(secret, stale <> "." <> "{}")

      conn =
        build_request(slug, "{}", [
          {"x-cyfr-signature", sig},
          {"x-cyfr-timestamp", stale}
        ])

      VerifyWebhookSignature.call(conn, [])

      assert_receive {:telemetry, _, _, %{slug: ^slug, reason: :timestamp_skew}}
    end
  end

  test "honors custom signature_header configured on the webhook", %{ctx: ctx} do
    %{slug: slug, secret: secret} =
      create_hook!(ctx, "custom-header", signature_header: "X-Hub-Signature-256")

    body = ~s({"github":"event"})
    sig = "sha256=" <> hmac_hex(secret, body)

    # Default header should NOT work
    conn1 = build_request(slug, body, [{"x-cyfr-signature", sig}])
    r1 = VerifyWebhookSignature.call(conn1, [])
    assert r1.halted
    assert r1.status == 401

    # Custom header should work
    conn2 = build_request(slug, body, [{"x-hub-signature-256", sig}])
    r2 = VerifyWebhookSignature.call(conn2, [])
    refute r2.halted
  end
end
