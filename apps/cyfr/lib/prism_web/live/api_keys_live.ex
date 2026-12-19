# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ApiKeysLive do
  @moduledoc """
  The athanor's API keys: list, create, rotate, revoke, through the `key`
  tool. A minted key is shown once, in its card, until dismissed (Done);
  the form that made it closes, emptied. A key's permissions are chosen as
  one of the presets, or ticked one by one under "Choose each permission",
  and may be narrowed to named tools; both are fixed once it is made
  (`Sanctum.ApiKey`). Before the key is made the form lists everything it
  will be able to do, line by line as `Sanctum.ApiKey.lets/0` holds it, and
  the tools. A create refused is said under the form, which has its own
  Cancel; a replace or a revoke refused is said in the key's row.

  Creating and rotating a key are sensitive changes: the page asks for a
  fresh confirmation through its system layer (`PrismWeb.SystemLayer.call/5`),
  which shows the request as this page's own, and the page repeats the
  change once its record is confirmed, wherever the person proved it.
  Revoking one is asked in the owner's words (`PrismWeb.Ops.asked/2`) and
  shows its answer. A list that could not be read says so with the
  refusal's sentence, never that there are none.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.SystemLayer
  require Logger

  defp first_preset, do: Sanctum.ApiKey.presets() |> hd() |> elem(1)

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe once, at mount — handle_params re-fires on every patch,
    # and PubSub's :duplicate registry would deliver every message twice.
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.api_keys(actor))
    end

    socket =
      socket
      |> assign(:page_title, "API Keys")
      |> assign(:active_nav, "api_keys")
      |> assign(:keys, [])
      # The sentence the list says in its place when it could not be read.
      |> assign(:keys_unread, nil)
      |> assign(:new_key, nil)
      |> assign(:loading, true)
      |> assign(:permissions, Sanctum.ApiKey.permissions())
      |> assign(:presets, Sanctum.ApiKey.presets())
      |> blank_form(false)

    {:ok, socket}
  end

  @impl true
  # The minted key is plaintext in the socket's assigns, which
  # `Phoenix.LiveView.Socket` prints in a crash report and the DOM holds until
  # the page changes. Once it has been copied there is no reason to keep it,
  # and nothing else cleared it for the rest of the session.
  def handle_event("dismiss_key", _params, socket) do
    {:noreply, assign(socket, :new_key, nil)}
  end

  def handle_event("toggle_create", _params, socket) do
    {:noreply,
     socket
     |> blank_form(!socket.assigns.show_create)
     |> assign(:new_key, nil)}
  end

  # A field changed: its own refusal goes with what it held, and the
  # form's, which was about the form as it stood; another field's stands.
  def handle_event("form_changed", params, socket) do
    # The browser names the field that changed (`_target`); without it, the
    # fields that hold other than the form held.
    changed =
      case params["_target"] do
        [field | _] ->
          [field]

        _unnamed ->
          for {field, held} <- [
                {"name", socket.assigns.key_name},
                {"tools", socket.assigns.key_tools}
              ],
              Map.has_key?(params, field) and params[field] != held,
              do: field
      end

    {:noreply,
     socket
     |> assign(:refusal, nil)
     |> assign(:refused, Map.drop(socket.assigns.refused, changed))
     |> assign(:key_name, params["name"] || socket.assigns.key_name)
     |> assign(:key_tools, params["tools"] || socket.assigns.key_tools)}
  end

  # A preset ticks its permissions in place of what was ticked; the person
  # may still tick or untick each one.
  def handle_event("preset", %{"preset" => name}, socket) do
    case List.keyfind(socket.assigns.presets, name, 0) do
      {^name, scopes} -> {:noreply, assign(socket, :checked_scopes, scopes)}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("toggle_scope", %{"scope" => scope}, socket) do
    checked = socket.assigns.checked_scopes

    checked =
      if scope in checked,
        do: List.delete(checked, scope),
        else: [scope | checked]

    {:noreply, assign(socket, :checked_scopes, checked)}
  end

  def handle_event("create", %{"name" => name} = params, socket) do
    # Sent in reading order; the server refuses a name it does not know.
    scope =
      for {scope, _what} <- socket.assigns.permissions,
          scope in socket.assigns.checked_scopes,
          do: scope

    create(socket, %{"name" => name, "scope" => scope, "tools" => tools(params["tools"])})
  end

  # The card is drawn for one key, by the id the list read it with: its
  # yes revokes that key alone, and the owner refuses when the name names
  # another key by then.
  def handle_event("ask_revoke", %{"id" => id}, socket) do
    socket = assign(socket, :row_refusal, nil)

    case Enum.find(socket.assigns.keys, &(&1.name == id)) do
      %{id: key_id} ->
        {:noreply,
         SystemLayer.ask(
           socket,
           Map.merge(PrismWeb.Ops.asked("key.revoke", id), %{
             label: "Revoke key",
             event: "revoke",
             params: %{"id" => id, "key_id" => key_id}
           })
         )}

      nil ->
        {:noreply, fetch_keys(socket)}
    end
  end

  def handle_event("revoke", %{"id" => id, "key_id" => key_id}, socket) do
    case call_tool(socket, "key.revoke", %{"name" => id, "key_id" => key_id}) do
      {:ok, %{message: message}} ->
        {:noreply, socket |> fetch_keys() |> put_flash(:info, message)}

      {:error, reason} ->
        {:noreply, socket |> fetch_keys() |> row_refused(id, error_message(reason))}
    end
  end

  def handle_event("rotate", %{"id" => id}, socket),
    do: socket |> assign(:row_refusal, nil) |> rotate(id)

  # Minting and rotating a key each need a fresh confirmation: asked for
  # through the system layer, and repeated from `system_layer_repeat/4`
  # once confirmed.
  defp create(socket, args) do
    case SystemLayer.call(socket, :key_create, "key.create", args) do
      {:ok, key, socket} ->
        # The form closes once its key is made, so nothing in it makes a
        # second key by mistake; the key's card stays until Done.
        {:noreply,
         socket
         |> fetch_keys()
         |> blank_form(false)
         |> assign(:new_key, key)}

      {:asked, socket} ->
        {:noreply, assign(socket, refusal: nil, refused: %{})}

      {:error, reason, socket} ->
        # Said where the press was made: under the field the owner's
        # refusal is about, by the reason it gives, or under the form when
        # it is about no one field.
        words = "Not created: #{error_message(reason)}"

        case field_of(reason) do
          nil -> {:noreply, assign(socket, refusal: words, refused: %{})}
          field -> {:noreply, assign(socket, refusal: nil, refused: %{field => words})}
        end
    end
  end

  # The field of the form a refusal of `key.create` is about, by the
  # reason `Sanctum.Providers.Key` gives it; a key too long to show whole
  # where it is confirmed names the detail that makes it so.
  defp field_of(%Prima.Refusal{reason: reason})
       when reason in [:invalid_tool, {:too_long, "tools"}],
       do: "tools"

  defp field_of(%Prima.Refusal{reason: :invalid_name}), do: "name"
  defp field_of(_reason), do: nil

  # A refusal of an act on a key is said in the key's row, where the press
  # was made; of a key no longer listed, as a notice, there being no row.
  defp row_refused(socket, name, words) do
    if Enum.any?(socket.assigns.keys, &(&1.name == name)),
      do: assign(socket, :row_refusal, {name, words}),
      else: put_flash(socket, :error, words)
  end

  defp blank_form(socket, show) do
    socket
    |> assign(:show_create, show)
    |> assign(:key_name, "")
    |> assign(:key_tools, "")
    # What the last submit was refused for: the form's own words, and
    # those about one field, `%{field => words}`, drawn under it.
    |> assign(:refusal, nil)
    |> assign(:refused, %{})
    |> assign(:row_refusal, nil)
    |> assign(:checked_scopes, first_preset())
  end

  defp rotate(socket, name) do
    case SystemLayer.call(socket, {:key_rotate, name}, "key.rotate", %{"name" => name}) do
      {:ok, key, socket} ->
        {
          :noreply,
          # The new key's card is the answer.
          assign(socket, :new_key, key)
        }

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, row_refused(socket, name, "Not replaced: #{error_message(reason)}")}
    end
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    # Paint the frame first; the rows arrive in :load so the first
    # connected render is never blocked on the fetch.
    if connected?(socket), do: send(self(), :load)
    {:noreply, socket}
  end

  # A change this page asked for was confirmed: made again, once.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat(:key_create, _tool, args, socket), do: create(socket, args)
  def system_layer_repeat({:key_rotate, name}, _tool, _args, socket), do: rotate(socket, name)

  @impl true
  def handle_info(:load, socket) do
    {:noreply, socket |> fetch_keys() |> assign(:loading, false)}
  end

  def handle_info(%Cyfr.Bus.ApiKeys{}, socket) do
    {:noreply, fetch_keys(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="api-keys-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="API Keys" explain="Keys other programs use to reach this CYFR.">
        <:actions>
          <%!-- An open form has its own Cancel, beside its solid button. --%>
          <.button :if={!@show_create} phx-click="toggle_create" data-test="api-key-new">
            Create key
          </.button>
        </:actions>
      </.page_header>

      <%!-- The key just made, shown once. --%>
      <.part
        :if={@new_key}
        id="api-key-made"
        title="Your new key"
        explain="Copy this key now. It will not be shown again."
        class="made"
      >
        <div class="flex flex-wrap items-start gap-2">
          <code
            data-test="shown-secret"
            class="block min-w-0 flex-1 rounded-lg bg-surface-base p-3 font-mono text-note break-all text-text-primary"
          >
            {@new_key[:api_key] || inspect(@new_key)}
          </code>
          <.copy_button text={@new_key[:api_key] || ""} what="the key" />
          <.button variant="ghost" size="sm" phx-click="dismiss_key">Done</.button>
        </div>
      </.part>

      <%!-- The form: a name, what the key may do, and what that comes to. --%>
      <.part
        :if={@show_create}
        id="api-key-create"
        title="A new key"
        explain="A key acts as you, within what you give it here, until you revoke it."
      >
        <form
          id="api-key-form"
          phx-submit="create"
          phx-change="form_changed"
          aria-describedby={@refusal && "api-key-refusal"}
          class="space-y-5"
        >
          <.form_field label="Name" for="api-key-name" refusal={@refused["name"]}>
            <.input id="api-key-name" name="name" value={@key_name} required placeholder="my-api-key" />
          </.form_field>

          <div class="space-y-2">
            <p class="text-label font-medium text-text-secondary">What it may do</p>
            <.segmented
              name="What the key may do"
              event="preset"
              param="preset"
              chosen={chosen_preset(@presets, @checked_scopes)}
              options={for {name, _scopes} <- @presets, do: {name, name}}
            />
            <.details_fold id="api-key-permissions" summary="Choose each permission">
              <div class="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <.tick_field
                  :for={{scope, what} <- @permissions}
                  label={what}
                  for={"api-key-scope-" <> scope}
                  class="rounded-lg border border-border-default px-3 py-2 hover:bg-surface-overlay"
                >
                  <input
                    id={"api-key-scope-" <> scope}
                    type="checkbox"
                    checked={scope in @checked_scopes}
                    phx-click="toggle_scope"
                    phx-value-scope={scope}
                    class="mt-1 rounded border-border-default"
                  />
                </.tick_field>
              </div>
            </.details_fold>
          </div>

          <.form_field
            label="Only these tools"
            for="api-key-tools"
            hint="Leave empty and the key runs any tool."
            refusal={@refused["tools"]}
          >
            <.input
              id="api-key-tools"
              name="tools"
              value={@key_tools}
              placeholder="r:local.my-tool, r:local.other"
            />
          </.form_field>

          <%!-- Everything the key will be able to do, before it is made. --%>
          <div data-test="key-grants" class="space-y-1.5 rounded-lg bg-surface-base p-3 text-read">
            <p class="font-medium text-text-primary">This key can:</p>
            <p :if={lets(@checked_scopes) == []} class="text-text-secondary">
              Nothing yet. Choose what it may do.
            </p>
            <ul class="list-disc space-y-1 pl-5 text-text-secondary">
              <li :for={{scope, line} <- lets(@checked_scopes)} data-grant={scope}>{line}</li>
            </ul>
            <p data-test="key-tools" class="text-note text-text-muted">
              {tools_words(tools(@key_tools))}
            </p>
            <p class="text-note text-text-muted">
              What it may do is fixed once it is made: to change it, make a new key and revoke this one.
            </p>
          </div>

          <.field_refusal :if={@refusal} id="api-key-refusal">{@refusal}</.field_refusal>

          <%!-- A key with nothing ticked would hold the first preset's
               permissions. The row stays in sight at the foot of the page
               however long the list above it, on a small screen too: it
               sticks to the page's own edge, past the padding the layout's
               scroller keeps (`layouts/app.html.heex`), so nothing of the
               form shows under it. --%>
          <div
            data-test="api-key-submit-row"
            class="sticky -bottom-4 @2xl:-bottom-8 z-10 -mx-5 -mb-5 flex flex-wrap items-center gap-2 rounded-b-lg border-t border-border-default bg-surface-raised px-5 py-3"
          >
            <.button type="submit" disabled={@checked_scopes == []} phx-disable-with="Creating…">
              Create key
            </.button>
            <.button type="button" variant="ghost" phx-click="toggle_create">Cancel</.button>
          </div>
        </form>
      </.part>

      <%!-- The keys. --%>
      <.card>
        <div :if={@loading} class="py-8 text-center text-read text-text-muted">Loading...</div>
        <p
          :if={!@loading && @keys_unread}
          class="py-8 text-read text-status-error"
          role="alert"
          data-test="keys-unread"
        >
          {@keys_unread}
        </p>
        <div :if={!@loading && @keys == [] && is_nil(@keys_unread)} class="py-8">
          <.empty_state message="No API keys yet" />
        </div>
        <.table :if={!@loading && @keys != []} id="api-keys" rows={@keys}>
          <:col :let={key} label="Name">{key[:name] || "-"}</:col>
          <:col :let={key} label="What it may do">
            <span :if={key[:scope_unreadable]} class="text-status-error">
              Cannot be used: what this key may do could not be read. Revoke it and make a new key.
            </span>
            <ul :if={!key[:scope_unreadable]} data-test="key-scope" class="space-y-0.5">
              <li :for={{_scope, what} <- granted(@permissions, key[:scope])}>{what}</li>
              <li :if={granted(@permissions, key[:scope]) == []}>nothing</li>
            </ul>
          </:col>
          <:col :let={key} label="Tools">
            <span data-test="key-row-tools">{format_tools(key[:tools])}</span>
            <.details_fold
              :if={is_list(key[:tools]) and key[:tools] != []}
              id={"api-key-details-" <> key.name}
              class="mt-1"
            >
              <code
                :for={tool <- key[:tools]}
                class="block text-note [overflow-wrap:anywhere]"
                data-test="key-row-reference"
              >{tool}</code>
            </.details_fold>
          </:col>
          <:col :let={key} label="Created">
            <.local_time at={key[:created_at]} /><span :if={!key[:created_at]}>-</span>
          </:col>
          <:col :let={key} label="Actions">
            <div class="flex flex-wrap gap-2">
              <.button
                variant="ghost"
                size="sm"
                phx-click="rotate"
                phx-value-id={key.name}
                title="Make a new key in its place; the old one stops working"
              >
                Replace key
              </.button>
              <.button variant="danger" size="sm" phx-click="ask_revoke" phx-value-id={key.name}>
                Revoke
              </.button>
            </div>
            <.field_refusal
              :if={match?({name, _words} when name == key.name, @row_refusal)}
              id={"api-key-refusal-" <> key.name}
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

  # The permissions a key holding `scopes` has, in reading order, each with
  # what it lets the key do (`Sanctum.ApiKey.permissions/0`).
  defp granted(permissions, scopes) when is_list(scopes),
    do: for({scope, what} <- permissions, scope in scopes, do: {scope, what})

  defp granted(_permissions, _scopes), do: []

  # What a key holding `scopes` can do, line by line, in reading order
  # (`Sanctum.ApiKey.lets/0`): each line with the permission it is of.
  defp lets(scopes) when is_list(scopes) do
    for {scope, lines} <- Sanctum.ApiKey.lets(), scope in scopes, line <- lines, do: {scope, line}
  end

  # The preset whose permissions are exactly the ones ticked, by its name;
  # none once the person ticked their own.
  defp chosen_preset(presets, checked) do
    ticked = Enum.sort(checked)
    Enum.find_value(presets, "", fn {name, scopes} -> Enum.sort(scopes) == ticked && name end)
  end

  defp tools_words([]), do: "With any tool, unless you limit it above."

  defp tools_words(tools),
    do: "With these tools only: " <> Enum.map_join(tools, ", ", &tool_words/1) <> "."

  # A tool as a person reads it: its name and version, "ship 1.0.0", with
  # its publisher before the name when that is not this CYFR's own. The
  # whole reference stands under a row's Details. What does not read as a
  # reference is drawn as it is.
  defp tool_words(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{namespace: namespace, name: name, version: version}} ->
        named = if namespace == "local", do: name, else: namespace <> "." <> name
        if version in [nil, ""], do: named, else: named <> " " <> version

      {:error, _unread} ->
        ref
    end
  end

  defp fetch_keys(socket) do
    case fetch_list(socket, "key.list", :keys) do
      {:ok, list} ->
        assign(socket, keys: list, keys_unread: nil)

      {:error, message} ->
        Logger.warning("[ApiKeysLive] key.list failed: #{message}")
        assign(socket, keys: [], keys_unread: "Your API keys could not be read: #{message}")
    end
  end

  # The tools field as the person typed it: names split on commas and
  # white space; the server checks each one.
  defp tools(nil), do: []
  defp tools(text), do: String.split(text, [",", " ", "\n", "\t"], trim: true)

  defp format_tools(tools) when is_list(tools) and tools != [],
    do: Enum.map_join(tools, ", ", &tool_words/1)

  defp format_tools(_tools), do: "any tool"
end
