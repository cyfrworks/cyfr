# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.WebhookIdempotency do
  @moduledoc """
  Idempotency dedup for inbound webhooks.

  Runs **after** `CyfrWeb.Plugs.VerifyWebhookSignature`, which halts every
  request it does not verify and assigns the verified webhook row, so we
  only burn dedup rows on requests that proved their signature. Lookup is
  keyed on `(webhook_id, idempotency_key)` where the key is read from the
  per-webhook configurable header (e.g. GitHub's `X-GitHub-Delivery`,
  Stripe's event id).

  ## Behavior

    * If the webhook row has no `idempotency_key_header` set → noop, request
      proceeds to the controller.
    * If the header is configured but absent on the request → **400**.
      Configuring the header is the operator's statement that every real
      delivery carries it — a request without it is either a sender
      misconfiguration or a replayer who stripped the header to skate past
      dedup, and letting it through would make the dedup opt-out per
      request, attacker's choice.
    * On a fresh `(webhook_id, key)` insert → request proceeds, controller
      runs the target reagent.
    * On a duplicate hit → 200 with `{"status": "duplicate", "first_seen_at": "..."}`,
      controller is bypassed entirely (no double-execution of the target).
    * If the store cannot answer the claim → **503** `unavailable`, and the
      controller is bypassed. The replay control fails closed: without the
      claim nothing proves this delivery has not already run.

  ## Why 200 on duplicate

  We *succeeded* — the original delivery already ran. Returning 4xx/5xx on
  duplicate would prompt the sender to keep retrying, defeating the purpose.

  ## Why the claim is released on failure

  The claim is made before dispatch, so duplicate deliveries are
  serialized, and a failed request releases its claim for the sender's
  retry: a non-2xx response gives the claim back on the way out, and the
  retry is a fresh delivery. A hard crash, where nothing could run a
  `before_send`, leaves the row, which the TTL sweep clears.
  """

  import Plug.Conn

  require Logger

  def init(opts), do: opts

  def call(%Plug.Conn{assigns: %{webhook: webhook}} = conn, _opts) do
    cond do
      is_binary(webhook.idempotency_key_header) ->
        case fetch_key(conn, webhook.idempotency_key_header) do
          nil ->
            missing_key(conn, webhook.idempotency_key_header)

          key ->
            handle_lookup(conn, webhook.id, key)
        end

      # A timestamp bounds a replay to the skew window; it does not stop
      # one inside it. The sender emits no event id to dedupe on, so the
      # signature is the nonce: it is unique per (timestamp, body) and the
      # sender cannot forge a second one for the same pair without the
      # secret. Hashed rather than stored, because the column is the
      # signature itself otherwise.
      is_binary(webhook.timestamp_header) ->
        case signature_nonce(conn, webhook) do
          nil -> conn
          nonce -> handle_lookup(conn, webhook.id, nonce)
        end

      true ->
        conn
    end
  end

  defp signature_nonce(conn, webhook) do
    case fetch_key(conn, webhook.signature_header) do
      nil -> nil
      signature -> "sig:" <> Prima.Digest.sha256(signature)
    end
  end

  defp missing_key(conn, _header) do
    conn
    |> CyfrWeb.ApiError.send(
      400,
      :missing_idempotency_key,
      nil
    )
    |> halt()
  end

  defp fetch_key(conn, header) do
    case get_req_header(conn, header) do
      [value | _] when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp handle_lookup(conn, webhook_id, key) do
    case Arca.WebhookDeliveryStorage.record(CyfrWeb.Ingress.instance!(conn), webhook_id, key) do
      :fresh ->
        conn
        # The claim is settled by whoever learns the outcome. For a
        # delivery that reaches the task that is the task
        # (`WebhookController.run_in_task/6`); the before_send below
        # covers only the synchronous refusals that never get there.
        |> assign(:webhook_delivery_claim, {webhook_id, key})
        |> release_claim_unless_delivered(webhook_id, key)

      {:duplicate, first_seen_at} ->
        body =
          Jason.encode!(%{
            "status" => "duplicate",
            "first_seen_at" => Prima.Time.iso8601(first_seen_at)
          })

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, body)
        |> halt()

      {:error, _} ->
        # The store could not say whether this delivery already ran, so it
        # does not run: a replay control that admits on an outage admits
        # the replay too. 503 is what the sender retries; the telemetry is
        # the operator's alarm for the outage.
        :telemetry.execute(
          [:cyfr, :emissary, :webhook, :dedup_unavailable],
          %{count: 1},
          %{webhook_id: webhook_id}
        )

        conn
        |> put_resp_header("retry-after", "5")
        |> CyfrWeb.ApiError.halt(503, :unavailable, nil)
    end
  end

  # Register only for fresh claims. Duplicate requests must not release
  # the original delivery’s claim. This callback handles synchronous
  # refusals; spawned tasks settle their own claims after execution.
  defp release_claim_unless_delivered(conn, webhook_id, key) do
    register_before_send(conn, fn sent ->
      if sent.status in 200..299 do
        sent
      else
        case Arca.WebhookDeliveryStorage.release(CyfrWeb.Ingress.instance!(sent), webhook_id, key) do
          :ok ->
            :ok

          {:error, reason} ->
            # The claim outlives a delivery that did not happen, so the
            # sender's retry will read as a duplicate until the TTL sweep
            # clears it, which is the fail-closed side. Say so where an
            # operator can alarm on it.
            Logger.error(
              "[Webhook] could not release idempotency claim for #{webhook_id}: " <>
                "#{inspect(reason)} — a retry of this delivery will read as a duplicate"
            )

            :telemetry.execute(
              [:cyfr, :emissary, :webhook, :dedup_release_failed],
              %{count: 1},
              %{webhook_id: webhook_id}
            )
        end

        sent
      end
    end)
  end
end
