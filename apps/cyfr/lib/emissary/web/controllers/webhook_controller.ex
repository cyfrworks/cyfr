# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.WebhookController do
  @moduledoc """
  Inbound webhook receiver.

  This controller runs after `CyfrWeb.Plugs.WebhookRateLimit` and
  `CyfrWeb.Plugs.VerifyWebhookSignature`, which together guarantee:

    * `conn.assigns[:webhook]` is the looked-up, enabled webhook row.
    * `conn.assigns[:raw_body]` is the verified raw request body.

  A delivery calls the webhook's `function` of the reagent `target_ref`
  names, with the arguments its `args_template` holds, in one of two forms
  (`Prima.Call`):

    * a function that declares a parameter `webhook` of the record
      `webhook-request` (`cyfr:host/types`) receives the delivery there,
      beside the template's arguments: the headers CYFR passes on, as
      pairs in the order received, never a signature header; the body;
      the body again when it reads as JSON; and the delivery's metadata.
      The functions document names a record by its name alone, so a
      reagent's own `webhook-request` of other fields is refused by the
      runner, which names where it failed;
    * any other function is an ordinary call with the template's
      arguments.

  A template naming `webhook` is refused here as at creation
  (`Sanctum.Webhook.decode_args_template/1`), so no template field stands
  in for delivery data. A body that is not UTF-8 text never reaches here:
  the only bodies a delivery's raw bytes are kept for are the ones the
  endpoint's parsers read (`CyfrWeb.Plugs.RawBodyReader`), JSON decoded
  strictly and form fields checked as UTF-8, which refuse any other `400`
  before the signature is checked. Which form a delivery takes is read from the
  target's functions (`Compendium.inspect_entry/2`) inside the
  delivery's task, so a target that cannot be read is a failed run.

  The run is **fired** asynchronously through `Opus.run_root/5` in a
  task that holds a ticket of its CYFR's opening (`Cyfr.HeldTask`). The HTTP request
  returns `200 {"status":"accepted","request_id":...}` immediately — webhook
  senders only need a 2xx ack to consider delivery successful (Stripe /
  GitHub / Twilio / PayPal docs all converge on this). A delivery whose
  target no worker service runs (`Opus.available?/1`) is refused `503`
  instead, which the sender retries, and so is one whose CYFR is closing,
  whose task runs nothing. The delivery is
  one admission decision (`Sanctum.Decisions.open/3`), recorded with its
  request-log row before the run is spawned, under a call id minted beside
  the request id and carried on the context, so the root execution's row
  names it. The context carries the origin `webhook` (`Prima.Origin`),
  which that row records; a retried delivery the idempotency claim
  admits again runs under the same origin. The run's outcome is its
  completion (`Sanctum.Decisions.close/3`), recorded and emitted via `[:cyfr,
  :emissary, :webhook, :invoke, :stop]` telemetry from inside the spawned
  task, correlated to the HTTP response by `request_id`.

  No controller-level timeout: the executor enforces the consented node
  timeout (`Prima.Limits`). A layered controller timeout would just
  produce inconsistent error reasons for the same kill.
  """

  use Emissary.Web, :controller

  require Logger

  alias Sanctum.Webhook

  # The headers a delivery passes on, as `cyfr:host/types.webhook-request`
  # names them: none carries a signature or a credential, so a target never
  # holds one.
  @passed_headers ~w(
    content-type
    user-agent
    x-github-event
    x-github-delivery
    x-gitlab-event
    x-request-id
  )

  # The pipeline's signature plug assigns the verified row as `:webhook`
  # or halts (`CyfrWeb.Plugs.VerifyWebhookSignature`).
  def invoke(%Plug.Conn{assigns: %{webhook: webhook}} = conn, _params) do
    # The request's identity is the pipeline's
    # (`CyfrWeb.Plugs.CallIdentity`): the same key on the log lines
    # as on the request-log row this run files, and the call id the
    # delivery's decision and its execution row carry.
    request_id = conn.assigns.request_id

    case Sanctum.Caller.establish(CyfrWeb.Ingress.instance!(conn), {:webhook, webhook},
           request_id: request_id,
           entry: Sanctum.ClientIp.ingress(conn)
         ) do
      {:ok, ctx} ->
        # A delivery's run is a webhook's, whatever the request says.
        ctx = %{CyfrWeb.Plugs.CallIdentity.stamp(conn, ctx) | origin: :webhook}
        invoke_active(conn, ctx, webhook, conn.assigns[:raw_body], request_id)

      {:error, :unauthenticated} ->
        # The athanor is archived or the creator was denied on this
        # server — the stored row must not remain a standing execution
        # channel. Same response shape as a disabled webhook so
        # existence is not leaked.
        Logger.warning(
          "[WebhookInvoke] athanor #{webhook.athanor_id} or creator " <>
            "#{inspect(webhook.created_by)} no longer active — refusing slug=#{webhook.slug}"
        )

        CyfrWeb.ApiError.send(conn, 404, :not_found, nil)

      {:error, :no_athanor} ->
        # Webhook row with no resolved athanor — should never happen for
        # a well-formed row, but fail closed to preserve isolation.
        Logger.error(
          "[WebhookInvoke] webhook slug=#{webhook.slug} has no resolved athanor — rejecting"
        )

        CyfrWeb.ApiError.send(conn, 500, :internal_error, nil)
    end
  end

  defp invoke_active(conn, ctx, webhook, raw_body, request_id) do
    # This pipeline never runs Authenticate (the plug that stamps), so the
    # tenant metadata lands here — the roster exists so an aggregator can
    # filter by athanor, and webhook lines are exactly the ones that need it.
    Prima.LoggerContext.set_from_context(ctx)

    case Webhook.decode_args_template(webhook.args_template) do
      {:ok, template} ->
        delivery = delivery(conn, raw_body, webhook, request_id)
        run_logged_invoke(conn, ctx, request_id, webhook, {template, delivery})

      {:error, reason} ->
        Logger.error(
          "[WebhookInvoke] stored args_template refused slug=#{webhook.slug} reason=#{inspect(reason)}"
        )

        CyfrWeb.ApiError.send(conn, 500, :internal_error, nil)
    end
  end

  # ============================================================================
  # Internal
  # ============================================================================

  # The delivery as `cyfr:host/types.webhook-request`'s JSON form.
  defp delivery(conn, raw_body, webhook, request_id) do
    %{
      "headers" => passed_headers(conn, webhook.signature_header),
      "body" => raw_body,
      "body-json" => json_text(raw_body),
      "webhook-slug" => webhook.slug,
      "webhook-name" => webhook.name,
      "received-at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "request-id" => request_id
    }
  end

  # The body's text when it is a JSON document under CYFR's strict reading,
  # whatever its content type.
  defp json_text(raw_body) do
    Prima.Json.decode_strict!(raw_body)
    raw_body
  rescue
    _not_json in [Jason.DecodeError, ArgumentError] -> nil
  end

  # The webhook's own signature header is dropped even when it is one of
  # the passed names.
  defp passed_headers(conn, signature_header) do
    signature = String.downcase(signature_header)

    for {name, value} <- conn.req_headers,
        name = String.downcase(name),
        name in @passed_headers and name != signature,
        do: [name, value]
  end

  # The call a delivery makes: the stored template's arguments, and the
  # delivery as `webhook` when the target's function declares it.
  defp call(ctx, webhook, {template, delivery}) do
    with {:ok, entry} <- Compendium.inspect_entry(ctx, webhook.target_ref) do
      args =
        if takes_delivery?(entry["functions"], webhook.function),
          do: Map.put(template, "webhook", delivery),
          else: template

      case Prima.Call.new(webhook.function, args) do
        {:ok, call} ->
          {:ok, call}

        {:error, _not_a_call} ->
          {:error, {:invalid_argument, "The webhook's function is not a function's name"}}
      end
    end
  end

  defp takes_delivery?(functions, name) when is_list(functions) do
    Enum.any?(functions, fn function ->
      function["name"] == name and
        Enum.any?(function["params"], fn param ->
          match?(
            %{"name" => "webhook", "type" => %{"record" => %{"name" => "webhook-request"}}},
            param
          )
        end)
    end)
  end

  defp takes_delivery?(_no_functions, _name), do: false

  defp run_logged_invoke(conn, ctx, request_id, webhook, request) do
    log_input = %{
      webhook_slug: webhook.slug,
      webhook_name: webhook.name,
      target_ref: webhook.target_ref,
      function: webhook.function
    }

    telemetry_meta = %{
      request_id: request_id,
      webhook_slug: webhook.slug,
      webhook_name: webhook.name,
      reference: webhook.target_ref,
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id
    }

    decision =
      Prima.Decision.new(
        call_id: ctx.call_id,
        request_id: request_id,
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        plane: :external,
        tool: "webhook",
        action: "invoke",
        inserted_at: DateTime.utc_now(),
        admission: :admitted
      )

    Sanctum.Decisions.open(ctx, decision, %{method: "POST /hooks/:slug", input: log_input})

    start_time = System.monotonic_time()

    :telemetry.execute(
      [:cyfr, :emissary, :webhook, :invoke, :start],
      %{system_time: System.system_time()},
      telemetry_meta
    )

    # Capture Logger metadata before spawn — `Task.Supervisor.start_child` does
    # not inherit it. Same idiom as `CyfrWeb.Plugs.Authenticate`.
    logger_metadata = Prima.LoggerContext.capture()

    # With no worker service to run the hook's target (`Opus.available?/1`,
    # the selection its run makes) the delivery is refused `503`, which a
    # sender retries; an accepted delivery whose run then failed would be
    # answered `200` and never sent again.
    spawn_result =
      if Opus.available?(webhook.target_ref) do
        claim = conn.assigns[:webhook_delivery_claim]

        # The delivery holds a ticket of its CYFR's opening for its life,
        # taken before this request's ends; a closing CYFR refuses it
        # `:closing`, and nothing runs (`Cyfr.HeldTask`).
        Cyfr.HeldTask.start_child(Emissary.Web.TaskSupervisor, ctx.instance, fn ->
          Prima.LoggerContext.restore(logger_metadata)
          run_in_task(ctx, webhook, request, telemetry_meta, start_time, claim)
        end)
      else
        {:error, :no_worker_for_target}
      end

    case spawn_result do
      {:ok, _pid} ->
        json(conn, %{status: "accepted", request_id: request_id})

      {:error, reason} ->
        Logger.error("[WebhookInvoke] task spawn failed slug=#{webhook.slug}: #{inspect(reason)}")

        duration_ms = duration_ms(start_time)

        # The stored row and the telemetry read the table's sentence; the
        # term itself goes only to the log line above.
        error = Sanctum.Refusals.render(reason)

        Sanctum.Decisions.close(ctx, ctx.call_id, %{
          result: {:error, reason},
          duration_ms: duration_ms,
          routed_to: Opus.service()
        })

        :telemetry.execute(
          [:cyfr, :emissary, :webhook, :invoke, :stop],
          %{duration_ms: duration_ms},
          telemetry_meta
          |> Map.put(:status, :error)
          |> Map.put(:error, error)
        )

        # The delivery's decision was opened above and closed just now: the
        # renderer appends no second one.
        conn
        |> CyfrWeb.Plugs.CallIdentity.decided()
        |> CyfrWeb.ApiError.send(503, :service_unavailable, nil)
    end
  end

  # Task body. Wrapped in try/rescue so the audit trail (the decision's
  # completion + `:invoke, :stop` telemetry) closes whether reading the
  # target's functions or `Opus.run_root/5` answers `{:ok, _}` or
  # `{:error, _}`, or raises. The supervisor would log a crash otherwise,
  # but the decision would stay without a completion.
  defp run_in_task(ctx, webhook, request, telemetry_meta, start_time, claim) do
    outcome = run_and_audit(ctx, webhook, request, telemetry_meta, start_time)
    settle_claim(ctx.instance, claim, outcome)
  end

  # The claim the idempotency plug staked, settled by the only code that
  # knows how the delivery ended. `succeeded` keeps it — the sender's retry
  # is a genuine duplicate. `uncertain` keeps it too: the run may have taken
  # effect, and a delivery id proves nothing about the target's own
  # idempotence, so running it again could repeat that effect. `failed`
  # makes it re-deliverable, which is the case the plug's
  # `register_before_send` could never reach: the response went out as
  # `200 accepted` when this task SPAWNED.
  defp settle_claim(_instance, nil, _outcome), do: :ok

  defp settle_claim(instance, {webhook_id, key}, outcome) do
    case Arca.WebhookDeliveryStorage.settle(instance, webhook_id, key, outcome) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[Webhook] could not settle idempotency claim for #{webhook_id}: " <>
            "#{inspect(reason)} — a retry of this delivery may read as a duplicate"
        )

        :telemetry.execute(
          [:cyfr, :emissary, :webhook, :dedup_settle_failed],
          %{count: 1},
          %{webhook_id: webhook_id, outcome: outcome}
        )
    end
  end

  defp run_and_audit(ctx, webhook, request, telemetry_meta, start_time) do
    try do
      # A webhook fires under its bound profile's consent — the binding is
      # enforced at create/update and by the NOT NULL column.
      run_result =
        with {:ok, call} <- call(ctx, webhook, request) do
          Opus.run_root(ctx, {:id, webhook.profile_id}, webhook.target_ref, call,
            class: :background,
            # The run's caller is the webhook's row, known here alone.
            caller: {:webhook, webhook.id}
          )
        end

      case run_result do
        {:ok, result} ->
          duration_ms = duration_ms(start_time)

          Sanctum.Decisions.close(ctx, ctx.call_id, %{
            result: {:ok, result.output},
            duration_ms: duration_ms,
            routed_to: Opus.service()
          })

          :telemetry.execute(
            [:cyfr, :emissary, :webhook, :invoke, :stop],
            %{duration_ms: duration_ms},
            Map.put(telemetry_meta, :status, :ok)
          )

          :succeeded

        {:error, reason} ->
          duration_ms = duration_ms(start_time)
          Logger.warning("[WebhookInvoke] error slug=#{webhook.slug}: #{inspect(reason)}")
          # A run whose outcome is unknown (its runner lost after it may
          # have acted, or its result not kept) is no failure to retry.
          unknown? = Sanctum.Refusals.classify(reason).class == :uncertain

          Sanctum.Decisions.close(ctx, ctx.call_id, %{
            result: {:error, reason},
            duration_ms: duration_ms,
            routed_to: Opus.service()
          })

          # A fixed slug, never the raw term: telemetry metadata fans out
          # to consumers that must not see internal reasons. The rendered
          # sentence lives in the request log above.
          :telemetry.execute(
            [:cyfr, :emissary, :webhook, :invoke, :stop],
            %{duration_ms: duration_ms},
            telemetry_meta
            |> Map.put(:status, :error)
            |> Map.put(:error, if(unknown?, do: "execution_uncertain", else: "execution_failed"))
          )

          if unknown?, do: :uncertain, else: :failed
      end
    rescue
      e ->
        duration_ms = duration_ms(start_time)
        formatted = Prima.LogFilter.format_exception(:error, e, __STACKTRACE__)
        Logger.error("[WebhookInvoke] crashed slug=#{webhook.slug}\n#{formatted}")

        # The crash arm obeys the same two rules as the {:error, reason}
        # arm above: the stored row gets the table's sentence for the
        # exception, which is classified by its shape alone (a KeyError's
        # message quotes the map it raised on), and telemetry gets the
        # fixed slug — its consumers must not see internal reasons.
        Sanctum.Decisions.close(ctx, ctx.call_id, %{
          result: {:error, e},
          duration_ms: duration_ms,
          routed_to: Opus.service()
        })

        :telemetry.execute(
          [:cyfr, :emissary, :webhook, :invoke, :stop],
          %{duration_ms: duration_ms},
          telemetry_meta
          |> Map.put(:status, :error)
          |> Map.put(:error, "execution_crashed")
        )

        # Whether the run began before the raise is not known here: the
        # delivery is spent rather than offered again.
        :uncertain
    end
  end

  defp duration_ms(start_time) do
    System.monotonic_time()
    |> Kernel.-(start_time)
    |> System.convert_time_unit(:native, :millisecond)
  end
end
