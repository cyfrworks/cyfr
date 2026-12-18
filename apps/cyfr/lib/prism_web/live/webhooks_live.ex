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
  reach it.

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

  alias Phoenix.LiveView.JS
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
    {:noreply, socket |> fetch_webhooks() |> assign(:loading, false)}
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
    {:noreply, reset_form(socket, !socket.assigns.show_form, nil)}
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
         |> assign(:new_secret, nil)}
    end
  end

  def handle_event("form_changed", params, socket) do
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
        {:noreply, socket |> fetch_webhooks() |> put_flash(:error, error_message(reason))}
    end
  end

  def handle_event("rotate", %{"id" => name}, socket), do: rotate(socket, name)

  # The edit form of a webhook that is gone saves nothing: it closes.
  defp close_edit(%{assigns: %{editing_name: name}} = socket, name),
    do: reset_form(socket, false, nil)

  defp close_edit(socket, _name), do: socket

  # Rotating a secret needs a fresh confirmation: asked for through the
  # system layer, and repeated from `system_layer_repeat/4` once confirmed.
  defp rotate(socket, name) do
    case SystemLayer.call(socket, {:webhook_rotate, name}, "webhook.rotate", %{"name" => name}) do
      {:ok, result, socket} ->
        {:noreply,
         socket
         |> assign(:new_secret, %{
           name: name,
           secret: result.secret,
           url: result.url,
           previous_expires_at: result[:previous_expires_at]
         })
         |> put_flash(:info, "Secret rotated. Copy the new secret now.")}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, put_flash(socket, :error, "Failed to rotate: #{error_message(reason)}")}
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
         |> fetch_webhooks()
         |> put_flash(:info, "Webhook created. Copy the secret now — it won't be shown again.")}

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
         |> reset_form(false, nil)
         |> fetch_webhooks()
         |> put_flash(:info, "Webhook updated.")}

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
  defp reach(_domain_or_proxy), do: nil

  attr :reach, :atom, required: true

  # The private address said as an invitation's says it
  # (`PrismWeb.SettingsLive.InvitationLinks`).
  defp reach_note(%{reach: :local} = assigns) do
    ~H"""
    <p class="mt-2 text-xs text-yellow-400" data-test="webhook-local">
      This address opens only on this computer: a service elsewhere cannot reach it. Make CYFR
      reachable first with <code>cyfr access</code>.
    </p>
    """
  end

  defp reach_note(%{reach: :tailnet} = assigns) do
    ~H"""
    <p class="mt-2 text-xs text-yellow-400" data-test="webhook-tailnet">
      Only devices on this CYFR's tailnet reach this address: a service elsewhere cannot.
    </p>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="webhooks-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="Webhooks">
        <:actions>
          <.button
            variant={if @show_form && is_nil(@editing_name), do: "ghost", else: "primary"}
            phx-click="toggle_create"
          >
            {if @show_form && is_nil(@editing_name), do: "Cancel", else: "Create Webhook"}
          </.button>
        </:actions>
      </.page_header>

      <!-- New / rotated secret reveal -->
      <.card :if={@new_secret}>
        <div class="space-y-2">
          <p class="text-sm text-yellow-400 font-medium">
            Copy this secret now. It will not be shown again.
          </p>
          <div :if={@new_secret[:url]}>
            <label class="block text-xs text-gray-500 uppercase mb-1">Webhook URL</label>
            <code class="block bg-gray-950 rounded p-3 text-sm text-blue-300 font-mono break-all">
              {@new_secret[:url]}
            </code>
            <.reach_note :if={@reach} reach={@reach} />
          </div>
          <p
            :if={@new_secret[:previous_expires_at]}
            class="text-sm text-gray-300"
            data-test="old-secret"
          >
            The old secret keeps working until <.local_time at={@new_secret[:previous_expires_at]} />.
            To end it now, revoke the webhook.
          </p>
          <label class="block text-xs text-gray-500 uppercase mb-1 mt-2">Secret</label>
          <div class="flex items-start gap-2">
            <code class="flex-1 block bg-gray-950 rounded p-3 text-sm text-green-400 font-mono break-all">
              {@new_secret[:secret]}
            </code>
            <.button
              variant="secondary"
              size="sm"
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: @new_secret[:secret] || ""})}
            >
              Copy
            </.button>
            <.button variant="secondary" size="sm" phx-click="dismiss_secret">
              Done
            </.button>
          </div>
        </div>
      </.card>

      <!-- Create / Edit form -->
      <.card :if={@show_form}>
        <form id="webhook-form" phx-submit="submit" phx-change="form_changed" class="space-y-4">
          <div class="grid grid-cols-2 gap-4">
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Name</label>
              <.input
                name="name"
                value={@form_name}
                required
                placeholder="github-push"
                disabled={!is_nil(@editing_name)}
              />
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Target reagent</label>
              <.input
                name="target_ref"
                value={@form_target_ref}
                required
                placeholder="r:local.handle-github-push"
              />
            </div>
          </div>

          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">Function</label>
            <.input
              name="function"
              value={@form_function}
              required
              placeholder="api#on-push"
              class="font-mono"
            />
          </div>

          <div class="grid grid-cols-2 gap-4">
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Signature header</label>
              <.input
                name="signature_header"
                value={@form_signature_header}
                placeholder={default_signature_header()}
              />
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Rate limit</label>
              <.input name="rate_limit" value={@form_rate_limit} placeholder="100/1m" />
            </div>
          </div>

          <div class="grid grid-cols-2 gap-4">
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Timestamp header</label>
              <.input
                name="timestamp_header"
                value={@form_timestamp_header}
                placeholder="None set, for example X-Cyfr-Timestamp"
              />
              <p class="mt-1 text-xs text-amber-500">
                Set one of these two, or tick the box below. A signature stays
                valid forever, so a captured delivery replays indefinitely.
              </p>
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">
                Idempotency key header
              </label>
              <.input
                name="idempotency_key_header"
                value={@form_idempotency_key_header}
                placeholder="None set, for example X-Cyfr-Delivery"
              />
              <p class="mt-1 text-xs text-gray-500">
                Repeat deliveries with the same key are answered without re-running
                the target. Once set, deliveries missing the header are refused.
              </p>
            </div>
          </div>

          <label class={[
            "flex items-start gap-3 rounded-lg border px-4 py-3",
            if(@form_accept_replays,
              do: "border-amber-500/40 bg-amber-500/5",
              else: "border-gray-700 bg-gray-800/40"
            )
          ]}>
            <input
              type="checkbox"
              name="accept_replays"
              checked={@form_accept_replays}
              class="mt-0.5 h-4 w-4 rounded border-gray-600 bg-gray-800 text-amber-500 focus:ring-amber-500"
            />
            <span class="text-xs text-gray-400">
              <span class="block text-gray-200">Accept replayed deliveries</span>
              Only needed when neither header above is set. The sender emits no
              timestamp and no delivery id, so a captured request can be re-sent
              and will run the target again.
            </span>
          </label>

          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">Description</label>
            <.input name="description" value={@form_description} />
          </div>

          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">
              Arguments template (JSON object) — the function's arguments for every delivery. A function with a parameter named
              <code>webhook</code> receives the delivery there, so the template may not name it.
            </label>
            <textarea
              name="args_template"
              rows="6"
              class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary font-mono focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
              phx-debounce="250"
            >{@form_args_template}</textarea>
          </div>

          <%!-- Beside the button, where the person is looking when it refuses. --%>
          <div
            :if={@form_error}
            id="webhook-form-error"
            class="text-sm text-red-400"
            role="alert"
          >
            {@form_error}
          </div>

          <.button type="submit">
            {if is_nil(@editing_name), do: "Create webhook", else: "Save changes"}
          </.button>
        </form>
      </.card>

      <!-- List -->
      <.card>
        <div :if={@loading} class="py-8 text-center text-gray-500">Loading...</div>
        <p
          :if={!@loading && @webhooks_unread}
          class="py-8 text-sm"
          role="alert"
          data-test="webhooks-unread"
        >
          {@webhooks_unread}
        </p>
        <div :if={!@loading && @webhooks == [] && is_nil(@webhooks_unread)} class="py-8">
          <.empty_state message="No webhooks created" />
        </div>
        <.reach_note :if={!@loading && @webhooks != [] && @reach} reach={@reach} />
        <.table :if={!@loading && @webhooks != []} id="webhooks" rows={@webhooks}>
          <:col :let={hook} label="Name">{hook[:name] || "-"}</:col>
          <:col :let={hook} label="Target">
            <code class="text-xs text-gray-300">{hook[:target_ref] || "-"}</code>
            <code :if={hook[:function]} class="block text-xs text-gray-500">{hook[:function]}</code>
          </:col>
          <:col :let={hook} label="URL">
            <code class="text-xs text-blue-300 break-all">{display_url(hook)}</code>
          </:col>
          <:col :let={hook} label="Headers">
            <div class="space-y-1 text-xs text-gray-400" data-test="webhook-headers">
              <div>Signature: <code>{hook[:signature_header] || "-"}</code></div>
              <div :if={hook[:timestamp_header]}>
                Timestamp: <code>{hook[:timestamp_header]}</code>
              </div>
              <div :if={hook[:idempotency_key_header]}>
                Idempotency key: <code>{hook[:idempotency_key_header]}</code>
              </div>
            </div>
          </:col>
          <:col :let={hook} label="Created">
            <.local_time at={hook[:created_at]} /><span :if={!hook[:created_at]}>-</span>
          </:col>
          <:col :let={hook} label="Actions">
            <div class="flex flex-col items-start gap-2 sm:flex-row" data-test="webhook-actions">
              <.button variant="ghost" phx-click="edit" phx-value-id={hook[:name]}>
                Edit
              </.button>
              <.button variant="ghost" phx-click="rotate" phx-value-id={hook[:name]}>
                Rotate
              </.button>
              <.button
                variant="ghost"
                phx-click="ask_revoke"
                phx-value-id={hook[:name]}
              >
                Revoke
              </.button>
            </div>
          </:col>
        </.table>
      </.card>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end
end
