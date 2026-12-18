# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.WebhooksLive do
  @moduledoc """
  Inbound webhooks management dashboard.

  Mirrors the API keys page in posture: list/create/update/revoke/rotate
  through the `webhook` operation. Secrets are surfaced exactly once on create
  or rotate via the same `@new_secret` reveal card; never thereafter.

  The webhook URL is absolute, at the server's shared address
  (`Sanctum.Webhook`), so users can copy the full URL into their external
  service (GitHub, Stripe, etc). Where this CYFR has no browser address
  that address is the private one, which nothing off this computer
  reaches, and the page says so beside it and names `cyfr access`; at a
  tailnet browser address it says that only devices on that tailnet
  reach it. The form says who reaches the address before a webhook is
  made, at an address anyone reaches too, and so does the page while it
  lists none.

  The form offers the installed reagents (`entry.list`) and, of the one
  chosen, its functions with a JSON form (`entry.inspect`), and takes
  either typed where its list could not be read. What few change, the
  signature header, the rate limit, the description and the arguments
  template, is folded under Advanced.

  Creating a webhook and rotating its secret are sensitive changes: the
  page asks for a fresh confirmation through its system layer
  (`PrismWeb.SystemLayer.call/5`), which shows the request as this page's
  own, and the page repeats the change once its record is confirmed,
  wherever the person proved it.

  A webhook calls one function of its target reagent: the form names the
  function and the arguments template, a JSON object read strictly as the
  text first enters CYFR (`PrismWeb.Ops.read_call/2`). A function with a
  parameter named `webhook` receives the delivery there, so the template
  may not name it; one that names it is refused here and saves nothing.

  Revoking one is asked in the owner's words (`PrismWeb.Ops.asked/2`) and
  shows its answer. Saving an edit sends only the fields changed since
  the form opened, an emptied one as `""`, and the owner checks the
  result. A list that could not be read says so with the refusal's
  sentence, never that there are none.

  A delivery's run records the `webhook` origin.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.SystemLayer
  require Logger

  @default_signature_header Prima.Webhook.default_signature_header()

  # The form's text fields an update may change.
  @fields ~w(target_ref function signature_header timestamp_header idempotency_key_header description rate_limit)

  defp default_signature_header, do: @default_signature_header

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe once, at mount — handle_params re-fires on every patch,
    # and PubSub's :duplicate registry would deliver every message twice.
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.webhooks(actor))
    end

    {:ok,
     socket
     |> assign(:page_title, "Webhooks")
     |> assign(:active_nav, "webhooks")
     |> assign(:webhooks, [])
     |> assign(:reach, reach(Sanctum.browser(socket.assigns[:context].instance)))
     |> assign(:loading, true)
     |> assign(:show_form, false)
     |> assign(:editing_name, nil)
     |> assign(:form_opened, nil)
     |> assign(:webhooks_unread, nil)
     |> assign(:form_name, "")
     |> assign(:form_target_ref, "")
     |> assign(:form_signature_header, @default_signature_header)
     |> assign(:form_timestamp_header, "")
     |> assign(:form_idempotency_key_header, "")
     |> assign(:form_accept_replays, false)
     |> assign(:form_description, "")
     |> assign(:form_rate_limit, "")
     |> assign(:form_function, "")
     |> assign(:form_args_template, "{}")
     |> assign(:form_error, nil)
     |> assign(:reagents, [])
     |> assign(:functions, [])
     |> assign(:row_refusal, nil)
     |> assign(:made, nil)
     |> assign(:new_secret, nil)}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    if connected?(socket) do
      send(self(), :load_data)
      {:noreply, assign(socket, :loading, true)}
    else
      {:noreply, socket}
    end
  end

  # A create or a rotate this page asked for was confirmed: made again, once.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat(:webhook_create, _tool, args, socket), do: create(socket, args)
  def system_layer_repeat({:webhook_rotate, name}, _tool, _args, socket), do: rotate(socket, name)

  @impl true
  def handle_info(:load_data, socket) do
    {:noreply, socket |> fetch_webhooks() |> fetch_reagents() |> assign(:loading, false)}
  end

  def handle_info(%Cyfr.Bus.Webhooks{}, socket) do
    {:noreply, fetch_webhooks(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # ============================================================================
  # Form events
  # ============================================================================

  @impl true
  # The revealed secret is plaintext in the socket's assigns, which
  # `Phoenix.LiveView.Socket` prints in a crash report and the DOM holds until
  # the page changes. Only the unrelated "edit" event happened to clear it, so
  # a person who created a webhook and did nothing else kept it there for the
  # session.
  def handle_event("dismiss_secret", _params, socket) do
    {:noreply, assign(socket, :new_secret, nil)}
  end

  def handle_event("toggle_create", _params, socket) do
    {:noreply, socket |> pressed() |> reset_form(!socket.assigns.show_form, nil)}
  end

  def handle_event("edit", %{"id" => name}, socket) do
    case Enum.find(socket.assigns.webhooks, &(&1.name == name)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Webhook not found")}

      hook ->
        {:noreply,
         socket
         |> assign(:show_form, true)
         |> assign(:editing_name, name)
         |> assign(:form_name, hook[:name] || "")
         |> assign(:form_target_ref, hook[:target_ref] || "")
         |> assign(:form_signature_header, hook.signature_header)
         |> assign(:form_timestamp_header, hook[:timestamp_header] || "")
         |> assign(:form_idempotency_key_header, hook[:idempotency_key_header] || "")
         # A row that names neither header already accepts replays, so the
         # box opens ticked — editing it must not silently re-refuse on
         # save, and the operator should see the state they are in.
         |> assign(
           :form_accept_replays,
           blank?(hook[:timestamp_header]) and blank?(hook[:idempotency_key_header])
         )
         |> assign(:form_description, hook[:description] || "")
         |> assign(:form_rate_limit, hook[:rate_limit] || "")
         |> assign(:form_function, hook[:function] || "")
         |> assign(:form_args_template, encode_template_for_form(hook[:args_template]))
         |> assign(:form_opened, opened(hook))
         |> assign(:form_error, nil)
         |> fetch_functions(hook[:target_ref])
         |> assign(:new_secret, nil)}
    end
  end

  def handle_event("form_changed", params, socket) do
    target = params["target_ref"] || socket.assigns.form_target_ref

    # Another reagent chosen: its functions are the ones offered.
    socket =
      if target == socket.assigns.form_target_ref,
        do: socket,
        else: fetch_functions(socket, target)

    {:noreply,
     socket
     |> assign(:form_name, params["name"] || socket.assigns.form_name)
     |> assign(:form_target_ref, params["target_ref"] || socket.assigns.form_target_ref)
     |> assign(
       :form_signature_header,
       params["signature_header"] || socket.assigns.form_signature_header
     )
     |> assign(
       :form_timestamp_header,
       params["timestamp_header"] || socket.assigns.form_timestamp_header
     )
     |> assign(
       :form_idempotency_key_header,
       params["idempotency_key_header"] || socket.assigns.form_idempotency_key_header
     )
     # An unchecked box submits no parameter at all, so this reads
     # presence rather than falling back to the previous assign the way
     # the text fields do — otherwise it could be ticked and never
     # un-ticked.
     |> assign(:form_accept_replays, params["accept_replays"] == "on")
     |> assign(:form_description, params["description"] || socket.assigns.form_description)
     |> assign(:form_rate_limit, params["rate_limit"] || socket.assigns.form_rate_limit)
     |> assign(:form_function, params["function"] || socket.assigns.form_function)
     |> assign(
       :form_args_template,
       params["args_template"] || socket.assigns.form_args_template
     )}
  end

  def handle_event("submit", params, socket) do
    with {:ok, template_map} <- args_template(params),
         :ok <- replays_decided(params, socket.assigns.form_opened || %{}) do
      if socket.assigns.editing_name,
        do: submit_update(socket, params, template_map),
        else: create(socket, build_args(params, template_map))
    else
      {:error, msg} ->
        {:noreply, assign(socket, :form_error, msg)}
    end
  end

  def handle_event("ask_revoke", %{"id" => name}, socket) do
    {:noreply,
     SystemLayer.ask(
       socket,
       Map.merge(PrismWeb.Ops.asked("webhook.revoke", name), %{
         label: "Revoke webhook",
         event: "revoke",
         params: %{"id" => name}
       })
     )}
  end

  def handle_event("revoke", %{"id" => name}, socket) do
    case call_tool(socket, "webhook.revoke", %{"name" => name}) do
      {:ok, %{message: message}} ->
        {:noreply,
         socket
         |> close_edit(name)
         |> fetch_webhooks()
         |> put_flash(:info, message)}

      {:error, reason} ->
        {:noreply, socket |> fetch_webhooks() |> row_refused(name, error_message(reason))}
    end
  end

  def handle_event("rotate", %{"id" => name}, socket), do: socket |> pressed() |> rotate(name)

  # The edit form of a webhook that is gone saves nothing: it closes.
  defp close_edit(%{assigns: %{editing_name: name}} = socket, name),
    do: reset_form(socket, false, nil)

  defp close_edit(socket, _name), do: socket

  # Rotating a secret needs a fresh confirmation: asked for through the
  # system layer, and repeated from `system_layer_repeat/4` once confirmed.
  defp rotate(socket, name) do
    case SystemLayer.call(socket, {:webhook_rotate, name}, "webhook.rotate", %{"name" => name}) do
      {:ok, result, socket} ->
        # The new secret's card is the answer.
        made = %{
          name: name,
          secret: result.secret,
          url: result.url,
          previous_expires_at: result[:previous_expires_at]
        }

        {:noreply, assign(socket, :new_secret, made)}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, row_refused(socket, name, "Secret not replaced: #{error_message(reason)}")}
    end
  end

  # ============================================================================
  # Submission helpers
  # ============================================================================

  # A form left with no header to refuse replays by and "Accept replayed
  # deliveries" unticked is refused here for both its buttons, in its own
  # words: the owner refuses it naming the arguments of its call
  # (`Sanctum.Webhook`). A header the submit does not carry is as it opened.
  defp replays_decided(params, opened) do
    headers =
      for field <- ["timestamp_header", "idempotency_key_header"],
          do: params[field] || opened[field]

    if params["accept_replays"] == "on" or not Enum.all?(headers, &blank?/1),
      do: :ok,
      else:
        {:error,
         "Nothing was saved. Fill in Timestamp header or Idempotency key header, or tick " <>
           "Accept replayed deliveries."}
  end

  # Minting a webhook's secret needs a fresh confirmation: asked for
  # through the system layer, and repeated from `system_layer_repeat/4`
  # once confirmed.
  defp create(socket, args) do
    case SystemLayer.call(socket, :webhook_create, "webhook.create", args) do
      {:ok, result, socket} ->
        {:noreply,
         socket
         |> reset_form(false, nil)
         |> assign(:new_secret, %{
           name: result.name,
           secret: result.secret,
           url: result.url
         })
         # The secret's card is the answer.
         |> fetch_webhooks()}

      {:asked, socket} ->
        {:noreply, assign(socket, :form_error, nil)}

      {:error, reason, socket} ->
        {:noreply, assign(socket, :form_error, error_message(reason))}
    end
  end

  # An update sends only what changed since the form opened, a field
  # emptied as `""`, which the owner reads as clearing it; the owner checks
  # the webhook that results. "Accept replays" is a change too when it
  # differs from how the form opened: ticked, the person's stated decision
  # is sent; cleared, the webhook refuses replays by the header the form
  # names (`replays_decided/2`).
  defp submit_update(socket, params, template_map) do
    opened = socket.assigns.form_opened

    decision =
      if params["accept_replays"] == "on" and not opened["accept_replays"],
        do: %{"replay_protection" => "none"},
        else: %{}

    send_update(socket, params, template_map, opened, decision)
  end

  defp send_update(socket, params, template_map, opened, decision) do
    args =
      for {field, value} <- Map.put(Map.take(params, @fields), "args_template", template_map),
          not is_nil(value),
          # Exactly: a template's 1 rewritten as 1.0 is a change.
          value !== Map.fetch!(opened, field),
          into: %{"name" => socket.assigns.editing_name},
          do: {field, value}

    args = Map.merge(args, decision)

    case call_tool(socket, "webhook.update", args) do
      {:ok, _result} ->
        {:noreply,
         socket
         # The changed webhook is marked where it stands.
         |> assign(:made, socket.assigns.editing_name)
         |> reset_form(false, nil)
         |> fetch_webhooks()}

      {:error, reason} ->
        {:noreply, assign(socket, :form_error, error_message(reason))}
    end
  end

  defp build_args(params, template_map) do
    %{
      "name" => params["name"],
      "target_ref" => params["target_ref"],
      "function" => params["function"],
      "args_template" => template_map,
      "signature_header" => default_or_value(params["signature_header"]),
      "timestamp_header" => default_or_value(params["timestamp_header"]),
      "idempotency_key_header" => default_or_value(params["idempotency_key_header"]),
      "description" => default_or_value(params["description"]),
      "rate_limit" => default_or_value(params["rate_limit"]),
      # `create/2` refuses a webhook that names neither replay header
      # unless the decision is stated. Without this the console could not
      # create one at all: the form has no way to say "yes, replays are
      # acceptable here", and the refusal names a key it never sent.
      "replay_protection" => if(params["accept_replays"] == "on", do: "none")
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new()
  end

  # The webhook's fields as its form showed them when it opened, the
  # "accept replays" box among them.
  defp opened(hook) do
    @fields
    |> Map.new(&{&1, to_string(hook[String.to_existing_atom(&1)] || "")})
    |> Map.put("args_template", hook[:args_template] || %{})
    |> Map.put(
      "accept_replays",
      blank?(hook[:timestamp_header]) and blank?(hook[:idempotency_key_header])
    )
  end

  defp default_or_value(nil), do: nil
  defp default_or_value(""), do: nil
  defp default_or_value(value), do: value

  defp reset_form(socket, show, _name) do
    socket
    |> assign(:show_form, show)
    |> assign(:editing_name, nil)
    |> assign(:form_opened, nil)
    |> assign(:form_name, "")
    |> assign(:form_target_ref, "")
    |> assign(:form_signature_header, @default_signature_header)
    # These two were missing from the reset, so a webhook edited with e.g.
    # x-github-delivery left its header names pre-filled in the next
    # create form.
    |> assign(:form_timestamp_header, "")
    |> assign(:form_idempotency_key_header, "")
    |> assign(:form_accept_replays, false)
    |> assign(:form_description, "")
    |> assign(:form_rate_limit, "")
    |> assign(:form_function, "")
    |> assign(:form_args_template, "{}")
    |> assign(:form_error, nil)
    |> assign(:functions, [])
  end

  defp blank?(value), do: is_nil(value) or value == ""

  # The function and its arguments template as a call names them, read
  # strictly; the template may not name `webhook`, the parameter a
  # delivery fills.
  defp args_template(params) do
    case read_call(params["function"], params["args_template"] || "") do
      {:ok, %{"args" => %{"webhook" => _}}} ->
        {:error,
         "The arguments template may not name webhook: a function with that parameter " <>
           "receives the delivery there."}

      {:ok, %{"args" => args}} ->
        {:ok, args}

      {:error, _sentence} = refused ->
        refused
    end
  end

  defp encode_template_for_form(nil), do: "{}"
  defp encode_template_for_form(%{} = map), do: Jason.encode!(map, pretty: true)
  defp encode_template_for_form(other) when is_binary(other), do: other
  defp encode_template_for_form(_), do: "{}"

  # A list that could not be read says so with the refusal's sentence,
  # never that there are none.
  defp fetch_webhooks(socket) do
    case fetch_list(socket, "webhook.list", :webhooks) do
      {:ok, webhooks} ->
        assign(socket, webhooks: webhooks, webhooks_unread: nil)

      {:error, message} ->
        Logger.warning("[WebhooksLive] webhook.list failed: #{message}")

        assign(socket,
          webhooks: [],
          webhooks_unread: "Your webhooks could not be read: #{message}"
        )
    end
  end

  # Display the URL exactly as the server returned it. The LiveView never
  # reconstructs it.
  defp display_url(%{url: url}) when is_binary(url) and url != "", do: url
  defp display_url(%{slug: slug}) when is_binary(slug) and slug != "", do: "/hooks/" <> slug
  defp display_url(_), do: ""

  # ============================================================================
  # Render
  # ============================================================================

  # Who reaches the webhook's address: this computer alone with no browser
  # address, the tailnet's devices at a tailnet one, else anyone.
  defp reach(:none), do: :local
  defp reach(:tailnet), do: :tailnet
  defp reach(_domain_or_proxy), do: :public

  attr :reach, :atom, required: true

  # The private address said as an invitation's says it
  # (`PrismWeb.SettingsLive.InvitationLinks`).
  defp reach_note(%{reach: :local} = assigns) do
    ~H"""
    <p class="max-w-prose-line text-note text-status-warning" data-test="webhook-local">
      This address opens only on this computer: a service elsewhere cannot reach it. Make CYFR
      reachable first with <code>cyfr access</code>.
    </p>
    """
  end

  defp reach_note(%{reach: :tailnet} = assigns) do
    ~H"""
    <p class="max-w-prose-line text-note text-status-warning" data-test="webhook-tailnet">
      Only devices on this CYFR's tailnet reach this address: a service elsewhere cannot.
    </p>
    """
  end

  defp reach_note(%{reach: :public} = assigns) do
    ~H"""
    <p class="max-w-prose-line text-note text-text-secondary" data-test="webhook-public">
      Anyone who has the address can send to it. Only a delivery signed with the webhook's
      secret starts anything.
    </p>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="webhooks-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header
        title="Webhooks"
        explain="Addresses other services call to start something here."
      >
        <:actions>
          <%!-- An open form has its own Cancel, beside its solid button. --%>
          <.button :if={!@show_form} phx-click="toggle_create" data-test="webhook-new">
            Create webhook
          </.button>
        </:actions>
      </.page_header>

      <%!-- The secret just made, or made again, shown once. --%>
      <.part
        :if={@new_secret}
        id="webhook-made"
        title={"The secret of #{@new_secret[:name]}"}
        explain="Copy this secret now. It will not be shown again."
        class="made"
      >
        <div class="space-y-4">
          <div :if={@new_secret[:url]} class="space-y-1.5">
            <p class="text-label font-medium text-text-secondary">Address</p>
            <div class="flex flex-wrap items-start gap-2">
              <code
                data-test="shown-address"
                class="block min-w-0 flex-1 rounded-lg bg-surface-base p-3 font-mono text-note break-all text-text-primary"
              >
                {@new_secret[:url]}
              </code>
              <.copy_button text={@new_secret[:url]} what="the address" />
            </div>
            <.reach_note :if={@reach != :public} reach={@reach} />
          </div>
          <p
            :if={@new_secret[:previous_expires_at]}
            class="text-read text-text-secondary"
            data-test="old-secret"
          >
            The old secret keeps working until <.local_time at={@new_secret[:previous_expires_at]} />.
            To end it now, revoke the webhook.
          </p>
          <div class="space-y-1.5">
            <p class="text-label font-medium text-text-secondary">Secret</p>
            <div class="flex flex-wrap items-start gap-2">
              <code
                data-test="shown-secret"
                class="block min-w-0 flex-1 rounded-lg bg-surface-base p-3 font-mono text-note break-all text-text-primary"
              >
                {@new_secret[:secret]}
              </code>
              <.copy_button text={@new_secret[:secret] || ""} what="the secret" />
              <.button variant="ghost" size="sm" phx-click="dismiss_secret">Done</.button>
            </div>
          </div>
        </div>
      </.part>

      <%!-- The form: who can reach it, its name, what it runs, and what is
           done with a delivery sent twice; the rest under Advanced. --%>
      <.part
        :if={@show_form}
        id="webhook-create"
        title={if is_nil(@editing_name), do: "A new webhook", else: "Edit #{@editing_name}"}
      >
        <form id="webhook-form" phx-submit="submit" phx-change="form_changed" class="space-y-5">
          <div data-test="webhook-reach"><.reach_note reach={@reach} /></div>

          <.form_field label="Name" for="webhook-name">
            <.input
              id="webhook-name"
              name="name"
              value={@form_name}
              required
              placeholder="github-push"
              disabled={!is_nil(@editing_name)}
            />
          </.form_field>

          <.form_field
            label="What it runs"
            for="webhook-target"
            hint={
              if @reagents == [],
                do:
                  "No reagent could be listed. Type its reference, such as r:local.handle-github-push."
            }
          >
            <select
              :if={@reagents != []}
              id="webhook-target"
              name="target_ref"
              required
              class="w-full rounded-lg border border-border-default bg-surface-base px-4 py-2 text-read text-text-primary focus:border-border-focus"
            >
              <option value="" disabled selected={@form_target_ref == ""}>Choose a reagent…</option>
              <option
                :for={ref <- offered(@reagents, @form_target_ref)}
                value={ref}
                selected={@form_target_ref == ref}
              >
                {reagent_words(ref)}
              </option>
            </select>
            <.input
              :if={@reagents == []}
              id="webhook-target"
              name="target_ref"
              value={@form_target_ref}
              required
              placeholder="r:local.handle-github-push"
              class="font-mono"
            />
          </.form_field>

          <.form_field
            label="Which function"
            for="webhook-function"
            hint={
              if @functions == [] and @reagents != [] and @form_target_ref != "",
                do: "Its functions could not be listed. Type one, such as api#on-push."
            }
          >
            <select
              :if={@functions != []}
              id="webhook-function"
              name="function"
              required
              class="w-full rounded-lg border border-border-default bg-surface-base px-4 py-2 font-mono text-read text-text-primary focus:border-border-focus"
            >
              <option value="" disabled selected={@form_function == ""}>Choose a function…</option>
              <option
                :for={name <- offered(@functions, @form_function)}
                value={name}
                selected={@form_function == name}
              >
                {name}
              </option>
            </select>
            <.input
              :if={@functions == []}
              id="webhook-function"
              name="function"
              value={@form_function}
              required
              placeholder="api#on-push"
              class="font-mono"
            />
          </.form_field>

          <%!-- A delivery sent twice: the three choices, one under the other. --%>
          <fieldset data-test="webhook-replays" class="space-y-3">
            <legend class="text-label font-medium text-text-secondary">A delivery sent twice</legend>
            <p class="max-w-prose-line text-note text-text-muted">
              A signature stays valid, so a captured delivery can be sent again. Name the header
              the sender dates a delivery with, the header it numbers one with, or accept replays.
            </p>
            <.form_field
              label="Timestamp header"
              for="webhook-timestamp"
              hint="A delivery older than a few minutes is refused."
            >
              <.input
                id="webhook-timestamp"
                name="timestamp_header"
                value={@form_timestamp_header}
                placeholder="None set, for example X-Cyfr-Timestamp"
              />
            </.form_field>
            <.form_field
              label="Idempotency key header"
              for="webhook-idempotency"
              hint="A delivery repeated with the same key is answered without running again. Once set, one without the header is refused."
            >
              <.input
                id="webhook-idempotency"
                name="idempotency_key_header"
                value={@form_idempotency_key_header}
                placeholder="None set, for example X-Cyfr-Delivery"
              />
            </.form_field>
            <label class="flex items-start gap-3 rounded-lg border border-border-default px-4 py-3">
              <input
                type="checkbox"
                name="accept_replays"
                checked={@form_accept_replays}
                class="mt-0.5 h-4 w-4 rounded border-border-default"
              />
              <span class="text-note text-text-secondary">
                <span class="block text-read text-text-primary">Accept replayed deliveries</span>
                Only where the sender sends neither header: a captured delivery sent again runs
                again.
              </span>
            </label>
          </fieldset>

          <.details_fold id="webhook-advanced" summary="Advanced">
            <div class="space-y-4">
              <.form_field label="Signature header" for="webhook-signature">
                <.input
                  id="webhook-signature"
                  name="signature_header"
                  value={@form_signature_header}
                  placeholder={default_signature_header()}
                />
              </.form_field>
              <.form_field label="Rate limit" for="webhook-rate">
                <.input
                  id="webhook-rate"
                  name="rate_limit"
                  value={@form_rate_limit}
                  placeholder="100/1m"
                />
              </.form_field>
              <.form_field label="Description" for="webhook-description">
                <.input id="webhook-description" name="description" value={@form_description} />
              </.form_field>
              <.form_field
                label="Arguments template"
                for="webhook-template"
                hint="A JSON object: the function's arguments for every delivery. A function with a parameter named webhook receives the delivery there, so the template may not name it."
              >
                <textarea
                  id="webhook-template"
                  name="args_template"
                  rows="6"
                  class="w-full rounded-lg border border-border-default bg-surface-base px-4 py-2 font-mono text-read text-text-primary focus:border-border-focus"
                  phx-debounce="250"
                >{@form_args_template}</textarea>
              </.form_field>
            </div>
          </.details_fold>

          <%!-- Beside the button, where the person is looking when it refuses. --%>
          <.field_refusal :if={@form_error} id="webhook-form-error">{@form_error}</.field_refusal>
          <div class="flex flex-wrap items-center gap-2">
            <.button type="submit" phx-disable-with="Working…">
              {if is_nil(@editing_name), do: "Create webhook", else: "Save changes"}
            </.button>
            <.button type="button" variant="ghost" phx-click="toggle_create">Cancel</.button>
          </div>
        </form>
      </.part>

      <%!-- The webhooks. --%>
      <.card>
        <div :if={@loading} class="py-8 text-center text-read text-text-muted">Loading...</div>
        <p
          :if={!@loading && @webhooks_unread}
          class="py-8 text-read text-status-error"
          role="alert"
          data-test="webhooks-unread"
        >
          {@webhooks_unread}
        </p>
        <div
          :if={!@loading && @webhooks == [] && is_nil(@webhooks_unread)}
          class="space-y-3 py-8"
          data-test="webhooks-none"
        >
          <.empty_state message="No webhooks yet" />
          <div :if={!@show_form} class="flex justify-center text-center">
            <.reach_note reach={@reach} />
          </div>
        </div>
        <div :if={!@loading && @webhooks != [] && @reach != :public} class="mb-3">
          <.reach_note reach={@reach} />
        </div>
        <.table :if={!@loading && @webhooks != []} id="webhooks" rows={@webhooks}>
          <:col :let={hook} label="Name">
            <span class={made_class(@made == hook[:name])} data-test="webhook-name">
              {hook[:name] || "-"}
            </span>
          </:col>
          <:col :let={hook} label="What it runs">
            <span class="text-read text-text-primary" data-test="webhook-runs">
              {reagent_words(hook[:target_ref])}
            </span>
            <code :if={hook[:function]} class="block text-note text-text-muted">{hook[:function]}</code>
          </:col>
          <:col :let={hook} label="Address">
            <div class="flex flex-wrap items-start gap-2">
              <code class="min-w-0 text-note break-all text-text-primary">{display_url(hook)}</code>
              <.copy_button
                :if={display_url(hook) != ""}
                text={display_url(hook)}
                what="the address"
                data-copy-address={hook[:name]}
              />
            </div>
            <.details_fold id={"webhook-details-#{hook[:name]}"} class="mt-2">
              <div class="mb-1 text-note text-text-secondary">
                Runs: <code data-test="webhook-reference">{reference(hook)}</code>
              </div>
              <div class="space-y-1 text-note text-text-secondary" data-test="webhook-headers">
                <div>Signature: <code>{hook[:signature_header] || "-"}</code></div>
                <div :if={hook[:timestamp_header]}>
                  Timestamp: <code>{hook[:timestamp_header]}</code>
                </div>
                <div :if={hook[:idempotency_key_header]}>
                  Idempotency key: <code>{hook[:idempotency_key_header]}</code>
                </div>
              </div>
            </.details_fold>
          </:col>
          <:col :let={hook} label="Created">
            <.local_time at={hook[:created_at]} /><span :if={!hook[:created_at]}>-</span>
          </:col>
          <:col :let={hook} label="Actions">
            <div class="flex flex-col items-start gap-2 sm:flex-row" data-test="webhook-actions">
              <.button variant="ghost" size="sm" phx-click="edit" phx-value-id={hook[:name]}>
                Edit
              </.button>
              <.button
                variant="ghost"
                size="sm"
                phx-click="rotate"
                phx-value-id={hook[:name]}
                title="Make a new secret; the old one keeps working for a while"
              >
                Replace secret
              </.button>
              <.button variant="danger" size="sm" phx-click="ask_revoke" phx-value-id={hook[:name]}>
                Revoke
              </.button>
            </div>
            <.field_refusal
              :if={is_tuple(@row_refusal) and elem(@row_refusal, 0) == hook[:name]}
              id={"webhook-refusal-#{hook[:name]}"}
              class="mt-2"
            >
              {elem(@row_refusal, 1)}
            </.field_refusal>
          </:col>
        </.table>
      </.card>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end

  # A new press: what the last one answered in a row is no longer news.
  defp pressed(socket), do: assign(socket, row_refusal: nil, made: nil)

  # A refusal of an act on a webhook is said in its row, where the press
  # was made; of one no longer listed, as a notice, there being no row.
  defp row_refused(socket, name, words) do
    if Enum.any?(socket.assigns.webhooks, &(&1[:name] == name)),
      do: assign(socket, :row_refusal, {name, words}),
      else: put_flash(socket, :error, words)
  end

  # A reagent as a person reads it: its name and version, "openrouter
  # 2.0.4", with its publisher before the name when that is not this
  # CYFR's own. The whole reference stands under a row's Details. What does
  # not read as a reference is drawn as it is.
  defp reagent_words(ref) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{namespace: namespace, name: name, version: version}} ->
        named = if namespace == "local", do: name, else: namespace <> "." <> name
        if version in [nil, ""], do: named, else: named <> " " <> version

      {:error, _unread} ->
        ref
    end
  end

  defp reagent_words(_none), do: "-"

  defp reference(hook), do: hook[:target_ref] || "-"

  # What a picker offers, with the one the form holds though it is not
  # listed: a reference of an edited webhook since removed, a function
  # typed before the list was read.
  defp offered(list, current) when is_binary(current) and current != "",
    do: if(current in list, do: list, else: [current | list])

  defp offered(list, _current), do: list

  # The installed reagents the form offers to run, by their references; a
  # list that could not be read is none, and the form takes a typed one.
  defp fetch_reagents(socket) do
    case call_tool(socket, "entry.list", %{"kind" => "r", "limit" => 1000}) do
      {:ok, %{entries: list}} ->
        assign(socket, :reagents, Enum.map(list, & &1.entry_ref))

      other ->
        Logger.warning("[WebhooksLive] entry.list failed: #{inspect(other)}")
        assign(socket, :reagents, [])
    end
  end

  # The functions of reagent `ref` a delivery can run, those with a JSON
  # form, by name; none where they could not be read, and the form takes a
  # typed one.
  defp fetch_functions(socket, ref) when is_binary(ref) and ref != "" do
    functions =
      case call_tool(socket, "entry.inspect", %{"reference" => ref}) do
        {:ok, %{"functions" => functions}} when is_list(functions) ->
          for %{"name" => name, "json" => true} <- functions, do: name

        _unread ->
          []
      end

    assign(socket, :functions, functions)
  end

  defp fetch_functions(socket, _none), do: assign(socket, :functions, [])
end
