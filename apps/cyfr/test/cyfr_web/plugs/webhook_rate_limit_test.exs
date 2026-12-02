# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.WebhookRateLimitTest do
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances
  alias CyfrWeb.Plugs.WebhookRateLimit

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp build_conn(slug, remote_ip \\ {127, 0, 0, 1}) do
    Plug.Test.conn(:post, "/hooks/" <> slug, "{}")
    |> CyfrWeb.Ingress.put_instance(Arca.Test.SuiteBoot.instance())
    |> Map.put(:path_params, %{"slug" => slug})
    |> Map.put(:remote_ip, remote_ip)
  end

  defp create_webhook!(ctx, name, opts \\ %{}) do
    Sanctum.Test.EntryHelpers.register_test_entry("h", "1.0.0", "r", %{})
    profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.h")

    attrs =
      Map.merge(
        %{name: name, target_ref: "r:local.h", function: "api#run", profile_id: profile},
        opts
      )

    {:ok, result} =
      Sanctum.TestContext.create_webhook(ctx, Map.put_new(attrs, :replay_protection, "none"))

    result.slug
  end

  describe "known, enabled slug" do
    test "passes through under default 100/min", %{ctx: ctx} do
      slug = create_webhook!(ctx, "rl-pass-#{:rand.uniform(1_000_000)}")
      conn = build_conn(slug)

      Enum.each(1..10, fn _ ->
        result = WebhookRateLimit.call(conn, %{})
        refute result.halted
      end)
    end

    test "halts with 429 after 100 requests in window", %{ctx: ctx} do
      slug = create_webhook!(ctx, "rl-cap-#{:rand.uniform(1_000_000)}")
      conn = build_conn(slug)

      statuses =
        for _ <- 1..120 do
          WebhookRateLimit.call(conn, %{}).status
        end

      accepted = Enum.count(statuses, &is_nil/1)
      rate_limited = Enum.count(statuses, &(&1 == 429))

      assert accepted >= 99
      assert accepted <= 100
      assert rate_limited >= 20
    end

    test "different slugs get isolated buckets", %{ctx: ctx} do
      slug_a = create_webhook!(ctx, "rl-isolated-a-#{:rand.uniform(1_000_000)}")
      slug_b = create_webhook!(ctx, "rl-isolated-b-#{:rand.uniform(1_000_000)}")

      # Saturate A; B must still pass.
      conn_a = build_conn(slug_a)
      Enum.each(1..101, fn _ -> WebhookRateLimit.call(conn_a, %{}) end)

      conn_b = build_conn(slug_b)
      refute WebhookRateLimit.call(conn_b, %{}).halted
    end

    test "honors per-webhook rate_limit override", %{ctx: ctx} do
      name = "rl-tight-#{:rand.uniform(1_000_000)}"
      slug = create_webhook!(ctx, name, %{rate_limit: "5/1m"})
      conn = build_conn(slug)

      statuses =
        for _ <- 1..10 do
          WebhookRateLimit.call(conn, %{}).status
        end

      accepted = Enum.count(statuses, &is_nil/1)
      assert accepted >= 4
      assert accepted <= 5
    end

    # The per-IP bucket is checked FIRST, so it clamps whatever the row
    # configures, and one provider delivering from one stable address is
    # the ordinary case: the ceiling is the operator's, and an operator who
    # sets a higher rate_limit raises with it.
    test "a per-slug limit above the per-IP ceiling is not silently clamped", %{ctx: ctx} do
      Cyfr.Test.Settings.machine(:webhook_per_ip_rate_limit_max, 3)

      name = "rl-clamped-#{:rand.uniform(1_000_000)}"
      slug = create_webhook!(ctx, name, %{rate_limit: "50/1m"})
      conn = build_conn(slug, {10, 1, 2, 3})

      statuses = for _ <- 1..6, do: WebhookRateLimit.call(conn, %{}).status

      # The ceiling bites at 3, well before the row's 50 — proving the
      # per-IP bucket is the binding constraint and therefore has to be a
      # knob rather than a constant.
      assert Enum.count(statuses, &is_nil/1) == 3
      assert Enum.count(statuses, &(&1 == 429)) == 3
    end

    test "an unparseable rate_limit falls back loudly, not silently", %{ctx: ctx} do
      import ExUnit.CaptureLog

      name = "rl-typo-#{:rand.uniform(1_000_000)}"

      log =
        capture_log(fn ->
          slug = create_webhook!(ctx, name, %{rate_limit: "100 per minute"})
          WebhookRateLimit.call(build_conn(slug, {10, 9, 9, 9}), %{})
        end)

      assert log =~ "unparseable rate_limit"
    end
  end

  # B's file holds A's webhook row, its id and slug alike: a slug's bucket
  # is its CYFR's, so A's throttled slug leaves B's same slug served.
  describe "two CYFRs holding the same slug" do
    test "a slug throttled at A is served at B", %{ctx: ctx} = tags do
      b = Instances.b()
      _owner = Arca.Test.Sandbox.owner!(b, tags)

      slug = create_webhook!(ctx, "rl-twin-#{:rand.uniform(1_000_000)}", %{rate_limit: "2/1m"})
      row = Arca.Repo.get_by!(Arca.Schemas.Webhook, slug: slug)
      fields = row |> Map.from_struct() |> Map.take(Arca.Schemas.Webhook.__schema__(:fields))

      {1, _} =
        Arca.Instance.bind(b, fn -> Arca.Repo.insert_all(Arca.Schemas.Webhook, [fields]) end)

      at_a = build_conn(slug, {10, 7, 7, 7})
      at_b = CyfrWeb.Ingress.put_instance(build_conn(slug, {10, 7, 7, 7}), b)

      for _ <- 1..2, do: refute(WebhookRateLimit.call(at_a, %{}).halted)
      assert WebhookRateLimit.call(at_a, %{}).status == 429

      served = WebhookRateLimit.call(at_b, %{})
      refute served.halted
      assert {:ok, %{slug: ^slug}} = served.assigns.webhook_lookup
    end
  end

  describe "unknown or disabled slug — scan-evasion bucket" do
    test "limits unknown slugs to 10/min keyed by IP" do
      slug = "wh_does_not_exist_#{:rand.uniform(1_000_000_000)}"
      conn = build_conn(slug, {10, 0, 0, 1})

      statuses =
        for _ <- 1..15 do
          WebhookRateLimit.call(conn, %{}).status
        end

      accepted = Enum.count(statuses, &is_nil/1)
      rate_limited = Enum.count(statuses, &(&1 == 429))

      assert accepted >= 9
      assert accepted <= 10
      assert rate_limited >= 5
    end

    test "different unknown slugs from same IP share the bucket (no enumeration evasion)" do
      ip = {10, 0, 0, 2}

      # Saturate the IP bucket via slug A.
      conn_a = build_conn("wh_unknown_a_#{:rand.uniform(1_000_000_000)}", ip)
      Enum.each(1..11, fn _ -> WebhookRateLimit.call(conn_a, %{}) end)

      # Slug B from same IP should be rate-limited.
      conn_b = build_conn("wh_unknown_b_#{:rand.uniform(1_000_000_000)}", ip)
      result = WebhookRateLimit.call(conn_b, %{})
      assert result.halted
      assert result.status == 429
    end

    test "different IPs get isolated unknown-slug buckets" do
      conn_a = build_conn("wh_unknown_#{:rand.uniform(1_000_000_000)}", {10, 0, 0, 3})
      Enum.each(1..11, fn _ -> WebhookRateLimit.call(conn_a, %{}) end)

      conn_b = build_conn("wh_unknown_#{:rand.uniform(1_000_000_000)}", {10, 0, 0, 4})
      refute WebhookRateLimit.call(conn_b, %{}).halted
    end

    test "disabled webhook routes to scan-evasion bucket (10/min)", %{ctx: ctx} do
      name = "rl-disabled-#{:rand.uniform(1_000_000)}"
      slug = create_webhook!(ctx, name)
      :ok = Sanctum.Webhook.revoke(ctx, name)

      conn = build_conn(slug, {10, 0, 0, 50})

      statuses =
        for _ <- 1..15 do
          WebhookRateLimit.call(conn, %{}).status
        end

      accepted = Enum.count(statuses, &is_nil/1)
      assert accepted <= 10
      assert Enum.count(statuses, &(&1 == 429)) >= 5
    end
  end

  describe "the cached lookup" do
    test "a refused request carries no opened secret out of the limiter", %{ctx: ctx} do
      slug = create_webhook!(ctx, "rl-scrub-#{:rand.uniform(1_000_000)}", %{rate_limit: "1/1m"})
      conn = build_conn(slug, {10, 0, 0, 77})

      passed = WebhookRateLimit.call(conn, %{})
      refute passed.halted
      assert {:ok, %{enabled: true, signing_secrets: _}} = passed.assigns[:webhook_lookup]

      refused = WebhookRateLimit.call(conn, %{})
      assert refused.status == 429
      refute Map.has_key?(refused.assigns, :webhook_lookup)
    end
  end

  describe "the limiter opens no secret" do
    test "a request it refuses, or passes on, has decrypted nothing", %{ctx: ctx} do
      slug = create_webhook!(ctx, "rl-lazy-#{:rand.uniform(1_000_000)}", %{rate_limit: "1/1m"})
      conn = build_conn(slug, {10, 0, 0, 78})

      # With no keyring any decryption raises, so a limiter that opened a
      # secret at the lookup would crash here rather than answer: Sanctum
      # gives back what the CYFR's opening handed it (`Sanctum.close/1`),
      # its keyring among it, until the CYFR hands it over again.
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, values} = Sanctum.Values.fetch(instance)
      on_exit(fn -> :ok = Sanctum.open(instance, values) end)
      :ok = Sanctum.close(instance)

      passed = WebhookRateLimit.call(conn, %{})
      refute passed.halted
      assert {:ok, %{signing_secrets: opener}} = passed.assigns[:webhook_lookup]
      assert is_function(opener, 0)

      assert WebhookRateLimit.call(conn, %{}).status == 429

      :ok = Sanctum.open(instance, values)
    end
  end
end
