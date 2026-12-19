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
  named, its functions with a JSON form (`entry.inspect`), and takes
  either typed where its list could not be read. A reference can also be
  typed under Advanced, one that names no version among them, and then it
  is the reagent named. Naming another reagent lets go of the function
  chosen, and a submit whose function is not one of the named reagent's
  is refused under the field, with nothing asked, wherever those
  functions could be read: a reagent read to have none is refused there
  too. Where they could not be read the function typed is taken, and the
  form says the page could not check it. An edit shows the webhook's
  stored reagent in the field that names what it runs, whether or not
  the list holds it. A refusal about one field stands under it and goes
  at the form's next change. What few change, the signature header,
  the rate limit, the description and the arguments template, is folded
  under Advanced, and a refusal about a field in there opens the fold.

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

  # The fields folded under Advanced that a refusal can be about.
  @advanced ~w(typed_ref args_template)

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
     # The named reagent's functions: `{:read, names}`, or `:unread` where
     # none is named or they could not be read.
     |> assign(:functions, :unread)
     |> assign(:form_typed_ref, "")
     |> assign(:refusals, %{})
     |> assign(:advanced_refused, 0)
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
         |> held_target(hook[:target_ref] || "")
         |> assign(:refusals, %{})
         |> assign(:advanced_refused, 0)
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

  # A change of the form: what it holds is kept, a refusal it showed is no
  # longer about what it holds, and another reagent named, by the picker
  # or typed, lets go of the function chosen for the one before: the
  # functions offered are the named reagent's alone.
  def handle_event("form_changed", params, socket) do
    picked = params["target_ref"] || socket.assigns.form_target_ref
    typed = params["typed_ref"] || socket.assigns.form_typed_ref
    before = target(socket.assigns.form_target_ref, socket.assigns.form_typed_ref)
    now = target(picked, typed)

    socket =
      if now == before,
        do: assign(socket, :form_function, params["function"] || socket.assigns.form_function),
        else: socket |> fetch_functions(now) |> assign(:form_function, "")

    {:noreply,
     socket
     |> assign(form_error: nil, refusals: %{})
     |> assign(:form_name, params["name"] || socket.assigns.form_name)
     |> assign(:form_target_ref, picked)
     |> assign(:form_typed_ref, typed)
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
     |> assign(
       :form_args_template,
       params["args_template"] || socket.assigns.form_args_template
     )}
  end

  # A refusal that is about one field stands under it and nothing is
  # asked: no reagent named, a function that is not one of the named
  # reagent's, a template that cannot be read, no decision on a delivery
  # sent twice. The owner's refusal stands under the field it is about
  # (`owner_refused/2`), and any other is the form's own.
  def handle_event("submit", params, socket) do
    socket =
      socket
      |> assign(form_error: nil, refusals: %{})
      |> assign(:form_typed_ref, params["typed_ref"] || "")

    params = named(params)

    with :ok <- reagent_named(params),
         :ok <- function_of_reagent(socket, params),
         {:ok, template_map} <- args_template(params),
         :ok <- replays_decided(params, socket.assigns.form_opened || %{}) do
      if socket.assigns.editing_name,
        do: submit_update(socket, params, template_map),
        else: create(socket, build_args(params, template_map))
    else
      {:refused, field, words} -> {:noreply, refused(socket, field, words)}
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

  # A refusal under its field. One about a field folded under Advanced
  # opens the fold: the fold keeps the state the person left it in
  # (`details_fold/1`), so it is drawn as a new one, open.
  defp refused(socket, field, words) do
    socket = assign(socket, :refusals, %{field => words})

    if field in @advanced,
      do: update(socket, :advanced_refused, &(&1 + 1)),
      else: socket
  end

  # The owner's refusal, under the field whose argument it names: the
  # arguments template, or the reagent, in the field the person named it
  # in: the reference typed under Advanced when one was, else what it
  # runs; arguments too long to show whole where the webhook is confirmed
  # are the template's. Its words about anything else are the form's own.
  defp owner_refused(socket, %Prima.Refusal{reason: {:too_long, "given"}} = refusal),
    do: refused(socket, "args_template", error_message(refusal))

  defp owner_refused(socket, reason) do
    words = error_message(reason)
    typed? = String.trim(socket.assigns.form_typed_ref) != ""

    cond do
      String.starts_with?(words, "args_template") ->
        refused(socket, "args_template", words)

      words =~ "target_ref" or String.starts_with?(words, "Reagent '") ->
        refused(socket, if(typed?, do: "typed_ref", else: "target_ref"), words)

      true ->
        assign(socket, :form_error, words)
    end
  end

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
        {:refused, "replays",
         "Nothing was saved. Fill in Timestamp header or Idempotency key header, or tick " <>
           "Accept replayed deliveries."}
  end

  # The reagent a form names: the reference typed under Advanced when
  # there is one, as typed, else the one picked.
  defp target(picked, typed) do
    case String.trim(typed || "") do
      "" -> picked || ""
      typed -> typed
    end
  end

  # The submit as the owner is asked: `target_ref` the reagent named.
  defp named(params) do
    params
    |> Map.put("target_ref", target(params["target_ref"], params["typed_ref"]))
    |> Map.delete("typed_ref")
  end

  defp reagent_named(%{"target_ref" => ""}),
    do: {:refused, "target_ref", "Choose what it runs."}

  defp reagent_named(_params), do: :ok

  # The function is one of the named reagent's, wherever those could be
  # read, and a reagent read to have none a delivery can run is refused
  # whatever is typed; where they could not be read, the owner's own check
  # stands.
  defp function_of_reagent(socket, %{"target_ref" => ref} = params) do
    function = String.trim(params["function"] || "")

    case functions_of(socket, ref) do
      :unread ->
        :ok

      {:read, []} ->
        {:refused, "function", no_function(ref)}

      {:read, _listed} when function == "" ->
        {:refused, "function", "Choose which function it runs."}

      {:read, listed} ->
        if function in listed,
          do: :ok,
          else:
            {:refused, "function",
             "#{reagent_words(ref)} has no function #{function}. Choose one of its own."}
    end
  end

  defp no_function(ref),
    do: "#{reagent_words(ref)} has no function a webhook can run. Choose another reagent."

  # What the form says under Function before a press: that the named
  # reagent has none, or that its functions could not be read, so the one
  # typed goes unchecked by the page.
  defp function_hint({:read, []}, ref) when ref != "", do: no_function(ref)

  defp function_hint(:unread, ref) when ref != "",
    do:
      "Its functions could not be read, so this page cannot check the one you type. " <>
        "Type one, such as api#on-push."

  defp function_hint(_functions, _ref), do: nil

  # The reagents the picker offers: the installed ones, and the one the
  # form holds when the list lacks it (an edited webhook's stored reagent
  # that names no version, or one since removed).
  defp offered_reagents(reagents, held) when held == "", do: reagents

  defp offered_reagents(reagents, held),
    do: if(held in reagents, do: reagents, else: [held | reagents])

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
        {:noreply, owner_refused(socket, reason)}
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
        {:noreply, owner_refused(socket, reason)}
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
    |> assign(:form_typed_ref, "")
    |> assign(:refusals, %{})
    |> assign(:advanced_refused, 0)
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
    |> assign(:functions, :unread)
  end

  defp blank?(value), do: is_nil(value) or value == ""

  defp advanced_id(0), do: "webhook-advanced"
  defp advanced_id(refused), do: "webhook-advanced-#{refused}"

  # The function and its arguments template as a call names them, read
  # strictly; the template may not name `webhook`, the parameter a
  # delivery fills. A function that is no function's name is refused
  # under its own field, and the rest under the template's.
  defp args_template(params) do
    with {:function, {:ok, _call}} <- {:function, read_call(params["function"], "")},
         {:ok, %{"args" => args}} when not is_map_key(args, "webhook") <-
           read_call(params["function"], params["args_template"] || "") do
      {:ok, args}
    else
      {:function, {:error, sentence}} ->
        {:refused, "function", sentence}

      {:ok, _names_webhook} ->
        {:refused, "args_template",
         "The arguments template may not name webhook: a function with that parameter " <>
           "receives the delivery there."}

      {:error, sentence} ->
        {:refused, "args_template", sentence}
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
        <form
          id="webhook-form"
          phx-submit="submit"
          phx-change="form_changed"
          aria-describedby={@form_error && "webhook-form-error"}
          class="space-y-5"
        >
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
            refusal={@refusals["target_ref"]}
            hint={
              cond do
                @reagents != [] ->
                  nil

                @editing_name && @form_target_ref != "" ->
                  "Now #{reagent_words(@form_target_ref)}. No reagent could be listed: to change it, type another reference."

                true ->
                  "No reagent could be listed. Type its reference, such as r:local.handle-github-push."
              end
            }
          >
            <select
              :if={@reagents != []}
              id="webhook-target"
              name="target_ref"
              aria-describedby={@refusals["target_ref"] && "webhook-target-refusal"}
              class="w-full rounded-lg border border-border-default bg-surface-base px-4 py-2 text-read text-text-primary focus:border-border-focus"
            >
              <option value="" selected={@form_target_ref == ""}>Choose a reagent…</option>
              <option
                :for={ref <- offered_reagents(@reagents, @form_target_ref)}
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
            refusal={@refusals["function"]}
            hint={function_hint(@functions, target(@form_target_ref, @form_typed_ref))}
          >
            <select
              :if={@functions != :unread}
              id="webhook-function"
              name="function"
              aria-describedby={@refusals["function"] && "webhook-function-refusal"}
              class="w-full rounded-lg border border-border-default bg-surface-base px-4 py-2 font-mono text-read text-text-primary focus:border-border-focus"
            >
              <option value="" selected={@form_function == ""}>Choose a function…</option>
              <option
                :for={name <- elem(@functions, 1)}
                value={name}
                selected={@form_function == name}
              >
                {name}
              </option>
            </select>
            <.input
              :if={@functions == :unread}
              id="webhook-function"
              name="function"
              value={@form_function}
              required
              placeholder="api#on-push"
              class="font-mono"
            />
          </.form_field>

          <%!-- A delivery sent twice: the three choices, one under the other. --%>
          <fieldset
            data-test="webhook-replays"
            aria-describedby={@refusals["replays"] && "webhook-replays-refusal"}
            class="space-y-3"
          >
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
            <.tick_field
              label="Accept replayed deliveries"
              for="webhook-accept-replays"
              hint="Only where the sender sends neither header: a captured delivery sent again runs again."
              class="rounded-lg border border-border-default px-4 py-3"
            >
              <input
                type="checkbox"
                id="webhook-accept-replays"
                name="accept_replays"
                checked={@form_accept_replays}
                aria-describedby={
                  if @refusals["replays"],
                    do: "webhook-replays-refusal",
                    else: "webhook-accept-replays-hint"
                }
                class="mt-0.5 h-4 w-4 rounded border-border-default"
              />
            </.tick_field>
            <.field_refusal :if={@refusals["replays"]} id="webhook-replays-refusal">
              {@refusals["replays"]}
            </.field_refusal>
          </fieldset>

          <.details_fold
            id={advanced_id(@advanced_refused)}
            summary="Advanced"
            open={@advanced_refused > 0 or @form_typed_ref != ""}
          >
            <div class="space-y-4">
              <.form_field
                :if={@reagents != []}
                label="Or type a reference"
                for="webhook-typed"
                refusal={@refusals["typed_ref"]}
                hint="In place of the one chosen above, such as r:local.http. With no version named, its newest version runs."
              >
                <.input
                  id="webhook-typed"
                  name="typed_ref"
                  value={@form_typed_ref}
                  placeholder="r:local.handle-github-push"
                  class="font-mono"
                  phx-debounce="250"
                />
              </.form_field>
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
                refusal={@refusals["args_template"]}
                hint="A JSON object: the function's arguments for every delivery. A function with a parameter named webhook receives the delivery there, so the template may not name it."
              >
                <textarea
                  id="webhook-template"
                  name="args_template"
                  rows="6"
                  class="w-full rounded-lg border border-border-default bg-surface-base px-4 py-2 font-mono text-read text-text-primary focus:border-border-focus"
                  phx-debounce="250"
                  aria-describedby={@refusals["args_template"] && "webhook-template-refusal"}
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

  # An edited webhook's stored reagent stands in the field that names
  # what it runs, whether the list holds it or not (`offered_reagents/2`),
  # or could not be read at all.
  defp held_target(socket, ref), do: assign(socket, form_target_ref: ref, form_typed_ref: "")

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
  # form, by name: `{:read, names}`, which may be none, or `:unread` where
  # no reagent is named or its functions could not be read, and the form
  # takes a typed one.
  defp fetch_functions(socket, ref), do: assign(socket, :functions, functions_of(socket, ref))

  defp functions_of(socket, ref) when is_binary(ref) and ref != "" do
    case call_tool(socket, "entry.inspect", %{"reference" => ref}) do
      {:ok, %{"functions" => functions}} when is_list(functions) ->
        {:read, for(%{"name" => name, "json" => true} <- functions, do: name)}

      _unread ->
        :unread
    end
  end

  defp functions_of(_socket, _none), do: :unread
end
