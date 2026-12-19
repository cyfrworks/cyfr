# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Webhook do
  @moduledoc """
  Webhook tool handlers for Sanctum's provider — create, list, get,
  update, revoke, rotate, and re-enable inbound webhooks. `revoke` declares
  the words a person is asked with and the argument naming what it
  destroys, and answers `message`, its sentence of what went. `update`
  changes only the fields it is sent, `""` clearing one.
  """

  require Logger
  require Prima.ConsentSignal
  require Sanctum.Issuance

  # A sensitive change's own answers (`Sanctum.Consent.Authz`), which pass
  # as they are: the confirmation signal is matched apart, by its shape.
  @confirmation_refusals [:identity_stale, :identity_gone, :missing_tenant]

  # What a key is answered when its tool list, or the key itself, does not
  # admit the webhook's target (`Sanctum.ApiKey.admit_tool/2`).
  @key_refusals [:key_tool_not_named, :invalid_api_key]

  alias Sanctum.Context

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}

    Operation.tool(
      [
        Operation.new(
          "webhook",
          "create",
          "Create webhook",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the webhook (unique per tenant)"
            ),
            Arg.new("target_ref", :string,
              required: true,
              description:
                "The reagent a delivery calls, by its reference (e.g. 'r:alice.handle-github-push' or 'r:alice.handle-github-push:1.0.0')"
            ),
            Arg.new("function", :string,
              required: true,
              description:
                "The reagent's function a delivery calls, by its name (e.g. 'api#on-push'). A function with a parameter named webhook receives the delivery there: its headers, body and metadata."
            ),
            Arg.new("args_template", {:map, Arg.new(nil, :json)},
              description:
                "The function's arguments by parameter name, as a JSON object, passed on every delivery. It never names webhook, the parameter the delivery fills. Max 16 KB."
            ),
            Arg.new("signature_header", :string,
              description:
                "HTTP header carrying the HMAC signature (default 'x-cyfr-signature'). Use 'x-hub-signature-256' for GitHub, 'stripe-signature' for Stripe, etc."
            ),
            Arg.new("timestamp_header", :string,
              description:
                "HTTP header carrying a unix-seconds timestamp for replay protection. When set, HMAC payload becomes '<ts>.<raw_body>' (Stripe-style) and requests outside ±5 min are rejected. Without it (and without idempotency_key_header) a captured delivery replays indefinitely — a signature stays valid forever — so create refuses unless you pass replay_protection: 'none'. Set it to whatever the sender emits ('stripe-signature' carries its own; GitHub has no timestamp header). Empty string clears the field."
            ),
            Arg.new("idempotency_key_header", :string,
              description:
                "HTTP header carrying a unique event id (e.g. 'x-github-delivery' for GitHub, the Stripe event id for Stripe). When set, repeat deliveries with the same id short-circuit to a 200 with status 'duplicate' for as long as the delivery record is retained (the retention scheduler's cadence; unbounded when retention is off), and deliveries MISSING the header are refused with 400. Left unset, a sender's own retries each run the bound reagent again. Empty string clears the field."
            ),
            Arg.new("replay_protection", :string,
              description:
                "Required on create when NEITHER timestamp_header NOR idempotency_key_header is set, and on any update that would clear the last one: pass 'none' to state that this webhook accepts replayed deliveries. There is no default — the decision has to be made rather than fallen into.",
              enum: ["none"]
            ),
            Arg.new("description", :string,
              description: "Free-form description for operator reference"
            ),
            Arg.new("rate_limit", :string,
              description:
                "Per-slug rate limit (e.g. '100/1m', '1000/1h'). Default 100/1m if unset."
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [created_answer()],
          words: %{
            title: "Make the webhook",
            sentence: "Whoever holds its secret can start its run.",
            labels: [{"runs", "What it runs"}, {"given", "What it is given"}]
          }
        ),
        Operation.new("webhook", "list", "List webhook", [],
          kind: :read,
          planes: [:external, :in_chain],
          permission: :storage_read,
          answers: [
            Arg.new(
              "webhooks",
              {:record,
               [
                 Arg.new("webhooks", {:array, Arg.new(nil, {:record, hook_fields()})},
                   required: true,
                   description: "The webhooks not revoked, oldest first, without their secrets"
                 ),
                 Arg.new("count", :integer, required: true, min: 0)
               ]},
              description: "The athanor's webhooks"
            )
          ]
        ),
        Operation.new(
          "webhook",
          "get",
          "Get webhook",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the webhook (unique per tenant)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          permission: :storage_read,
          answers: [hook_answer()]
        ),
        Operation.new(
          "webhook",
          "update",
          "Update webhook",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the webhook (unique per tenant)"
            ),
            Arg.new("target_ref", :string,
              description:
                "The reagent a delivery calls, by its reference (e.g. 'r:alice.handle-github-push' or 'r:alice.handle-github-push:1.0.0')"
            ),
            Arg.new("function", :string,
              description:
                "The reagent's function a delivery calls, by its name (e.g. 'api#on-push'). A function with a parameter named webhook receives the delivery there: its headers, body and metadata."
            ),
            Arg.new("args_template", {:map, Arg.new(nil, :json)},
              description:
                "The function's arguments by parameter name, as a JSON object, passed on every delivery. It never names webhook, the parameter the delivery fills. Max 16 KB."
            ),
            Arg.new("signature_header", :string,
              description:
                "HTTP header carrying the HMAC signature (default 'x-cyfr-signature'). Use 'x-hub-signature-256' for GitHub, 'stripe-signature' for Stripe, etc."
            ),
            Arg.new("timestamp_header", :string,
              description:
                "HTTP header carrying a unix-seconds timestamp for replay protection. When set, HMAC payload becomes '<ts>.<raw_body>' (Stripe-style) and requests outside ±5 min are rejected. Without it (and without idempotency_key_header) a captured delivery replays indefinitely — a signature stays valid forever — so create refuses unless you pass replay_protection: 'none'. Set it to whatever the sender emits ('stripe-signature' carries its own; GitHub has no timestamp header). Empty string clears the field."
            ),
            Arg.new("idempotency_key_header", :string,
              description:
                "HTTP header carrying a unique event id (e.g. 'x-github-delivery' for GitHub, the Stripe event id for Stripe). When set, repeat deliveries with the same id short-circuit to a 200 with status 'duplicate' for as long as the delivery record is retained (the retention scheduler's cadence; unbounded when retention is off), and deliveries MISSING the header are refused with 400. Left unset, a sender's own retries each run the bound reagent again. Empty string clears the field."
            ),
            Arg.new("replay_protection", :string,
              description:
                "Required on create when NEITHER timestamp_header NOR idempotency_key_header is set, and on any update that would clear the last one: pass 'none' to state that this webhook accepts replayed deliveries. There is no default — the decision has to be made rather than fallen into.",
              enum: ["none"]
            ),
            Arg.new("description", :string,
              description: "Free-form description for operator reference"
            ),
            Arg.new("rate_limit", :string,
              description:
                "Per-slug rate limit (e.g. '100/1m', '1000/1h'). Default 100/1m if unset."
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [hook_answer()]
        ),
        Operation.new(
          "webhook",
          "revoke",
          "Revoke webhook",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the webhook (unique per tenant)"
            )
          ],
          reduces_authority: true,
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [
            Arg.new(
              "receipt",
              {:record,
               [
                 Arg.new("revoked", :boolean, required: true, example: true),
                 Arg.new("name", :string, required: true),
                 Arg.new("message", :string,
                   required: true,
                   description: "What went, in a sentence"
                 )
               ]},
              description: "The webhook revoked"
            )
          ],
          destroys: "name",
          words: %{
            title: "Revoke the webhook",
            sentence:
              "Its address stops accepting POSTs now, whichever secret signs them, and a " <>
                "revoked webhook is never turned on again."
          }
        ),
        Operation.new(
          "webhook",
          "rotate",
          "Rotate webhook",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the webhook (unique per tenant)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [rotated_answer()],
          words: %{
            title: "Replace the secret of the webhook",
            sentence:
              "Deliveries signed with the old secret keep running for " <>
                "#{Sanctum.Webhook.previous_secret_grace_hours()} hours. " <>
                "To end them now, revoke the webhook."
          }
        ),
        Operation.new(
          "webhook",
          "reenable",
          "Re-enable a webhook a restore suspended",
          [
            Arg.new("webhook_id", :string,
              required: true,
              description:
                "The id of your webhook that restoring this CYFR from a backup suspended (webhook.list shows it)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          consent: :interactive,
          answers: [reenabled_answer()],
          words: %{
            title: "Re-enable the webhook",
            sentence:
              "It was suspended when this CYFR was restored from a backup, and deliveries signed with its secret run again.",
            labels: [
              {"effect", "What it does"}
            ]
          }
        )
      ],
      description:
        "Manage inbound webhooks — stable URLs that accept HMAC-SHA256-signed POSTs and call a function of a target reagent. Secrets are returned plaintext exactly once on create/rotate.",
      title: "Webhook Management"
    )
  end

  # What webhook's actions answer. No word of an entry names an action: a
  # view of the tool shows these to a caller shown only some of its actions.
  defp text(name, opts \\ []), do: Prima.Arg.new(name, :string, [required: true] ++ opts)

  defp iso8601(name, opts \\ []), do: text(name, [description: "ISO 8601"] ++ opts)

  defp template,
    do:
      Prima.Arg.new("args_template", {:map, Prima.Arg.new(nil, :json)},
        required: true,
        description: "The function's arguments every delivery passes, by parameter name"
      )

  # A webhook as it is read back (`Sanctum.Webhook`'s public view), never
  # its secret.
  defp hook_fields do
    [
      text("id"),
      text("name"),
      text("slug", description: "Its address's last part, /hooks/<slug>"),
      text("url"),
      text("target_ref"),
      text("function"),
      text("signature_header"),
      text("timestamp_header", nullable: true),
      text("idempotency_key_header", nullable: true),
      template(),
      text("description", nullable: true),
      Prima.Arg.new("enabled", :boolean, required: true, example: true),
      Prima.Arg.new("suspended", :boolean,
        required: true,
        description: "Suspended when this CYFR was restored from a backup"
      ),
      text("rate_limit", nullable: true),
      iso8601("created_at"),
      iso8601("rotated_at", nullable: true)
    ]
  end

  defp hook_answer,
    do:
      Prima.Arg.new("webhook", {:record, hook_fields()}, description: "The webhook as it stands")

  defp secret,
    do: text("secret", description: "The signing secret, answered this once and never again")

  defp created_answer do
    Prima.Arg.new(
      "created",
      {:record,
       [
         text("name"),
         text("slug", description: "Its address's last part, /hooks/<slug>"),
         secret(),
         text("url"),
         text("target_ref"),
         text("function"),
         template(),
         text("signature_header"),
         text("replay_protection", description: "What refuses a replayed delivery"),
         iso8601("created_at")
       ]},
      description: "The webhook made, with its secret"
    )
  end

  defp rotated_answer do
    Prima.Arg.new(
      "rotated",
      {:record,
       [
         text("name"),
         text("slug", description: "Its address's last part, /hooks/<slug>"),
         secret(),
         text("url"),
         iso8601("rotated_at"),
         iso8601("previous_expires_at",
           description: "ISO 8601: until then the old secret signs deliveries too"
         )
       ]},
      description: "The webhook with its new secret"
    )
  end

  defp reenabled_answer do
    Prima.Arg.new(
      "reenabled",
      {:record,
       [
         Prima.Arg.new(
           "reenabled",
           {:record,
            [
              text("id"),
              text("name"),
              text("slug", description: "Its address's last part, /hooks/<slug>"),
              text("url"),
              text("target_ref"),
              text("function"),
              text("description", nullable: true),
              Prima.Arg.new("enabled", :boolean, required: true, example: true),
              Prima.Arg.new("suspended", :boolean, required: true, example: false),
              iso8601("created_at"),
              iso8601("rotated_at", nullable: true)
            ]},
           required: true,
           description: "The webhook, without its secret"
         )
       ]},
      description: "The webhook re-enabled"
    )
  end

  def handle(%Context{} = ctx, %{"action" => "list"}) do
    case Sanctum.Webhook.list(ctx) do
      {:ok, hooks} ->
        {:ok, %{webhooks: hooks, count: length(hooks)}}

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Webhook] Failed to list webhooks: #{inspect(reason)}")
        {:error, "Failed to list webhooks"}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "get", "name" => name}) do
    case Sanctum.Webhook.get(ctx, name) do
      {:ok, hook} ->
        {:ok, hook}

      {:error, :not_found} ->
        {:error, {:not_found, "Webhook", name}}
    end
  end

  def handle(_ctx, %{"action" => "get"}) do
    {:error, "Missing required argument: name"}
  end

  def handle(
        %Context{} = ctx,
        %{
          "action" => "create",
          "name" => name,
          "target_ref" => target_ref,
          "function" => function
        } =
          args
      ) do
    opts = build_webhook_opts(args, %{name: name, target_ref: target_ref, function: function})

    case Sanctum.Webhook.create(ctx, opts) do
      {:ok, result} ->
        broadcast_webhooks_changed(ctx)
        {:ok, result}

      {:error, :already_exists} ->
        {:error, {:conflict, "Webhook already exists: #{name}"}}

      {:error, :name_revoked} ->
        {:error,
         {:conflict,
          "The name #{name} belonged to a webhook that was revoked, and a revoked webhook's name is not used again: choose another name"}}

      {:error, reason}
      when reason in [
             :delivery_param_in_template,
             :args_template_too_large,
             :invalid_args_template
           ] ->
        {:error, template_refusal(reason)}

      # A target or a function the webhook cannot call, in its sentence.
      {:error, %Prima.Refusal{reason: {:too_long, _part}}} = refused ->
        refused

      {:error, {:invalid_argument, message}} = refused when is_binary(message) ->
        refused

      {:error, :replay_protection_required} ->
        {:error,
         "Name a timestamp_header or an idempotency_key_header, or pass " <>
           "replay_protection: \"none\" to accept replayed deliveries. Without one, a " <>
           "signed body captured off the wire re-fires the bound reagent indefinitely."}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, {:confirmation_required, payload} = signal}
      when Prima.ConsentSignal.is_signal(:confirmation_required, payload) ->
        {:error, signal}

      {:error, reason} when reason in @confirmation_refusals or reason in @key_refusals ->
        {:error, reason}

      {:error, {:conflict, message} = conflict} when is_binary(message) ->
        {:error, conflict}

      {:error, reason} when Sanctum.Issuance.standing_refusal?(reason) ->
        {:error, Sanctum.Issuance.standing_refusal(reason)}

      # This server's slot is not live: nothing was written, and the
      # refusal reads as itself.
      {:error, :not_owner} = refused ->
        refused

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Webhook] Failed to create webhook: #{inspect(reason)}")
        {:error, "Failed to create webhook"}
    end
  end

  def handle(_ctx, %{"action" => "create"}) do
    {:error, "Missing required arguments: name, target_ref and function"}
  end

  def handle(%Context{} = ctx, %{"action" => "update", "name" => name} = args) do
    attrs = build_webhook_opts(args, %{})

    case Sanctum.Webhook.update(ctx, name, attrs) do
      {:ok, result} ->
        broadcast_webhooks_changed(ctx)
        {:ok, result}

      {:error, :not_found} ->
        {:error, {:not_found, "Webhook", name}}

      {:error, reason} when reason in @key_refusals ->
        {:error, reason}

      {:error, :no_fields} ->
        {:error,
         "No mutable fields supplied. Allowed: target_ref, function, signature_header, timestamp_header, idempotency_key_header, args_template, description, rate_limit"}

      {:error, reason}
      when reason in [
             :delivery_param_in_template,
             :args_template_too_large,
             :invalid_args_template
           ] ->
        {:error, template_refusal(reason)}

      # A target or a function the webhook cannot call, in its sentence.
      {:error, {:invalid_argument, message}} = refused when is_binary(message) ->
        refused

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Webhook] Failed to update webhook: #{inspect(reason)}")
        {:error, "Failed to update webhook"}
    end
  end

  def handle(_ctx, %{"action" => "update"}) do
    {:error, "Missing required argument: name"}
  end

  def handle(%Context{} = ctx, %{"action" => "revoke", "name" => name}) do
    case Sanctum.Webhook.revoke(ctx, name) do
      :ok ->
        broadcast_webhooks_changed(ctx)
        {:ok, %{revoked: true, name: name, message: "The webhook #{name} is revoked."}}

      {:error, :not_found} ->
        {:error, {:not_found, "Webhook", name}}

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Webhook] Failed to revoke webhook: #{inspect(reason)}")
        {:error, "Failed to revoke webhook"}
    end
  end

  def handle(_ctx, %{"action" => "revoke"}) do
    {:error, "Missing required argument: name"}
  end

  def handle(%Context{} = ctx, %{"action" => "rotate", "name" => name}) do
    case Sanctum.Webhook.rotate(ctx, name) do
      {:ok, result} ->
        broadcast_webhooks_changed(ctx)
        {:ok, result}

      {:error, :not_found} ->
        {:error, {:not_found, "Webhook", name}}

      # Another rotation of this webhook landed first; retrying is safe and
      # is what keeps the loser from erasing the winner's grace secret.
      {:error, :conflict} ->
        {:error, "Another rotation of this webhook is in flight — try again"}

      {:error, {:confirmation_required, payload} = signal}
      when Prima.ConsentSignal.is_signal(:confirmation_required, payload) ->
        {:error, signal}

      {:error, reason} when reason in @confirmation_refusals or reason in @key_refusals ->
        {:error, reason}

      {:error, {:conflict, message} = conflict} when is_binary(message) ->
        {:error, conflict}

      {:error, reason} when Sanctum.Issuance.standing_refusal?(reason) ->
        {:error, Sanctum.Issuance.standing_refusal(reason)}

      {:error, :not_owner} = refused ->
        refused

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Webhook] Failed to rotate webhook: #{inspect(reason)}")
        {:error, "Failed to rotate webhook"}
    end
  end

  def handle(_ctx, %{"action" => "rotate"}) do
    {:error, "Missing required argument: name"}
  end

  def handle(%Context{} = ctx, %{"action" => "reenable", "webhook_id" => webhook_id})
      when is_binary(webhook_id) do
    case Sanctum.Webhook.reenable(ctx, webhook_id) do
      {:ok, hook} ->
        broadcast_webhooks_changed(ctx)
        {:ok, %{reenabled: hook}}

      {:error, reason} ->
        {:error, reenable_refusal(reason)}
    end
  end

  def handle(_ctx, %{"action" => "reenable"}) do
    {:error,
     %Prima.Refusal{
       class: :invalid_argument,
       reason: :missing_argument,
       message: "Name the webhook to re-enable by its id (webhook_id)"
     }}
  end

  def handle(_ctx, _args) do
    {:error, Prima.Provider.invalid_action("webhook", action_enum())}
  end

  # --- helpers ---

  # A template's refusals, each in its sentence.
  defp template_refusal(:delivery_param_in_template),
    do: %Prima.Refusal{
      class: :invalid_argument,
      reason: :delivery_param_in_template,
      message:
        "args_template must not name webhook: that parameter receives the delivery " <>
          "itself, never a template's value"
    }

  defp template_refusal(:args_template_too_large),
    do: %Prima.Refusal{
      class: :invalid_argument,
      reason: :args_template_too_large,
      message: "args_template exceeds 16 KB limit"
    }

  defp template_refusal(:invalid_args_template),
    do: %Prima.Refusal{
      class: :invalid_argument,
      reason: :invalid_args_template,
      message: "args_template must be a JSON object of arguments by parameter name"
    }

  # A re-enable's refusals, each in the sentence the person reads; the
  # confirmation's own answers pass as they are.
  defp reenable_refusal(:not_found),
    do: %Prima.Refusal{
      class: :not_found,
      reason: :not_found,
      message: "You have no webhook with that id in this athanor"
    }

  defp reenable_refusal(:revoked),
    do: %Prima.Refusal{
      class: :conflict,
      reason: :revoked,
      message:
        "That webhook was revoked, and a revoked webhook is never re-enabled: create a new one"
    }

  defp reenable_refusal(:not_suspended),
    do: %Prima.Refusal{
      class: :conflict,
      reason: :not_suspended,
      message: "That webhook is not suspended, so there is nothing to re-enable"
    }

  defp reenable_refusal(reason) when reason in [:database_error, :unavailable],
    do: Prima.Refusal.classify(:unavailable)

  defp reenable_refusal(reason) when Sanctum.Issuance.standing_refusal?(reason),
    do: Sanctum.Issuance.standing_refusal(reason)

  defp reenable_refusal(reason), do: reason

  defp broadcast_webhooks_changed(ctx),
    do: Sanctum.Telemetry.webhooks_changed(ctx.instance, Sanctum.Context.athanor!(ctx))

  # Translate string-keyed JSON args from the MCP boundary into the atom-keyed
  # map shape that `Sanctum.Webhook.{create,update}` expect. Only known fields
  # are forwarded; unknown keys are ignored.
  defp build_webhook_opts(args, base) when is_map(args) and is_map(base) do
    Enum.reduce(
      [
        {"target_ref", :target_ref},
        {"function", :function},
        {"args_template", :args_template},
        {"signature_header", :signature_header},
        {"timestamp_header", :timestamp_header},
        {"idempotency_key_header", :idempotency_key_header},
        # Not a stored column — the caller's explicit acknowledgement that
        # this webhook accepts replays, which `Sanctum.Webhook.create/2`
        # requires when neither header above is named.
        {"replay_protection", :replay_protection},
        {"description", :description},
        {"rate_limit", :rate_limit}
      ],
      base,
      fn {string_key, atom_key}, acc ->
        case Map.get(args, string_key) do
          nil -> acc
          value -> Map.put(acc, atom_key, value)
        end
      end
    )
  end

  defp action_enum, do: Prima.Provider.action_enum(definition())
end
