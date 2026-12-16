# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PlatformLive do
  @moduledoc """
  Settings' Platform page, the platform administrator's: this CYFR's
  platform settings (`settings.list`, `settings.set`, `settings.reset`),
  and the gate's decisions no athanor holds (`decision.list_global`), each
  opened whole (`decision.get_global`). A setting pinned by the server's
  environment is shown and not changed here.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1, read: 2, unread: 4]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) and socket.assigns.context.platform_admin do
      Cyfr.Bus.subscribe_global(socket.assigns.context.instance, Cyfr.Bus.settings_changed())
      send(self(), :load)
    end

    {:ok,
     socket
     |> assign(:page_title, "Platform")
     |> assign(:active_nav, "platform")
     |> assign(:loading, true)
     |> assign(:unread, %{})
     |> assign(:platform_settings, [])
     |> assign(:settings_revision, nil)
     |> assign(:host_decisions, [])
     |> assign(:host_decision, nil)}
  end

  @impl true
  def handle_event("host_decision", %{"id" => call_id}, socket) do
    case call_tool(socket, "decision.get_global", %{"call_id" => call_id}) do
      {:ok, %{decision: decision}} -> {:noreply, assign(socket, :host_decision, decision)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("host_decision_close", _params, socket),
    do: {:noreply, assign(socket, :host_decision, nil)}

  # A change is made against the store revision the card was drawn at,
  # which its form carries, so an administrator who saved since is not
  # overwritten: the write is refused in the owner's words and the card
  # lists again.
  def handle_event("setting_save", %{"key" => key, "value" => value} = params, socket) do
    args = %{"key" => key, "value" => value, "revision" => drawn(params)}
    setting_call(socket, "settings.set", args, "#{key} saved.")
  end

  def handle_event("setting_reset", %{"key" => key} = params, socket) do
    args = %{"key" => key, "revision" => drawn(params)}
    setting_call(socket, "settings.reset", args, "#{key} reset to its default.")
  end

  @impl true
  def handle_info(:load, socket),
    do: {:noreply, socket |> load_settings() |> load_host_decisions() |> assign(:loading, false)}

  def handle_info(%Cyfr.Bus.SettingsChanged{kind: :changed}, socket) do
    {:noreply, load_settings(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The revision the card was drawn at, as its form sent it; none sent is
  # none named, which the owner refuses.
  defp drawn(%{"revision" => revision}) when is_binary(revision) do
    case Integer.parse(revision) do
      {number, ""} -> number
      _not_a_revision -> revision
    end
  end

  defp drawn(_params), do: nil

  defp setting_call(socket, tool, args, ok_message) do
    args = if is_nil(args["revision"]), do: Map.delete(args, "revision"), else: args

    case call_tool(socket, tool, args) do
      {:ok, _} ->
        {:noreply, socket |> load_settings() |> put_flash(:info, ok_message)}

      {:error, reason} ->
        {:noreply,
         socket |> load_settings() |> put_flash(:error, "Settings: #{error_message(reason)}")}
    end
  end

  defp load_settings(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "settings.list", %{}) do
      {:ok, %{settings: settings} = listing} ->
        socket
        |> read(:settings)
        |> assign(:platform_settings, settings)
        |> assign(:settings_revision, listing.revision)

      # Nothing read now is current: no revision is kept to show or to save
      # against.
      unread ->
        socket
        |> unread(:settings, "The platform settings", unread)
        |> assign(platform_settings: [], settings_revision: nil)
    end
  end

  defp load_settings(socket), do: socket |> read(:settings) |> assign(:platform_settings, [])

  # The host's own decisions, the newest first: the administrator's.
  defp load_host_decisions(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "decision.list_global", %{"limit" => 20}) do
      {:ok, %{decisions: decisions}} ->
        socket |> read(:decisions) |> assign(:host_decisions, decisions)

      unread ->
        socket
        |> unread(:decisions, "The decisions about the host", unread)
        |> assign(:host_decisions, [])
    end
  end

  defp load_host_decisions(socket),
    do: socket |> read(:decisions) |> assign(:host_decisions, [])

  defp decision_outcome(%{"admission" => "refused"} = d),
    do: "refused: " <> (d["reason"] || d["refusal_class"] || "no reason recorded")

  defp decision_outcome(%{"completion" => completion}) when is_binary(completion), do: completion
  defp decision_outcome(_admitted), do: "admitted"

  defp setting_text(nil), do: "none"
  defp setting_text(value) when is_binary(value), do: value
  defp setting_text(value), do: to_string(value)

  defp input_text(nil), do: ""
  defp input_text(value), do: setting_text(value)

  defp source_color("environment"), do: "yellow"
  defp source_color("administrator"), do: "blue"
  defp source_color(_default), do: "gray"

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="Platform"
      context={@context}
      loading={@loading}
      refused={not @context.platform_admin}
    >
      <.card :if={@platform_settings != [] or @unread[:settings]}>
        <h3 class="text-sm font-medium text-gray-400 mb-1">Platform settings</h3>
        <p :if={@unread[:settings]} class="text-sm mb-4" role="alert" data-test="settings-unread">
          {@unread[:settings]}
        </p>
        <p class="text-xs text-gray-500 mb-1">
          A change reaches new and refreshed work at once, not work already in flight.
        </p>
        <p :if={@settings_revision} class="text-xs text-gray-500 mb-4" id="settings-revision">
          Store revision {@settings_revision}
        </p>
        <.table :if={@platform_settings != []} id="platform-settings" rows={@platform_settings}>
          <:col :let={s} label="Setting">
            <span class="inline-block min-w-56 font-mono">{s.key}</span>
            <span :if={s[:doc]} class="block text-xs text-gray-400" data-test="setting-doc">
              {s[:doc]}
            </span>
            <span :if={s.variable} class="block text-xs text-gray-500">{s.variable}</span>
          </:col>
          <:col :let={s} label="Value">
            <span class="inline-block min-w-16">{setting_text(s.value)}</span>
          </:col>
          <:col :let={s} label="Default">
            <span class="inline-block min-w-16">{setting_text(s.default)}</span>
          </:col>
          <:col :let={s} label="Source">
            <.badge color={source_color(s.source)}>{s.source}</.badge>
          </:col>
          <:col :let={s} label="Change">
            <span :if={s.source == "environment"} class="text-xs text-gray-500">
              set in this server's environment
            </span>
            <form
              :if={s.source != "environment"}
              id={"setting-" <> s.key}
              phx-submit="setting_save"
              class="flex flex-wrap gap-2 items-end"
            >
              <input type="hidden" name="key" value={s.key} />
              <input type="hidden" name="revision" value={@settings_revision} />
              <div class="w-28 grow"><.input name="value" value={input_text(s.value)} /></div>
              <.button type="submit" variant="ghost">Save</.button>
              <.button
                :if={s.source == "administrator"}
                type="button"
                variant="ghost"
                phx-click="setting_reset"
                phx-value-key={s.key}
                phx-value-revision={@settings_revision}
              >
                Reset
              </.button>
            </form>
          </:col>
        </.table>
      </.card>

      <.card>
        <section id="host-decisions">
          <h3 class="text-sm font-medium text-gray-400 mb-1">Decisions about the host</h3>
          <p class="text-xs text-gray-500 mb-4">
            What the gate admitted or refused outside every athanor: setup and the other
            calls no athanor holds. Each person's own athanor keeps its own, which only they
            read.
          </p>
          <p
            :if={@unread[:decisions]}
            class="text-sm py-2"
            role="alert"
            data-test="decisions-unread"
          >
            {@unread[:decisions]}
          </p>
          <div :if={@host_decisions == [] and is_nil(@unread[:decisions])} class="py-2">
            <.empty_state message="No decisions about the host yet" />
          </div>
          <.table :if={@host_decisions != []} id="host-decision-rows" rows={@host_decisions}>
            <:col :let={d} label="When"><.local_time at={d["inserted_at"] || ""} /></:col>
            <:col :let={d} label="Call">{d["tool"]}{if d["action"], do: "." <> d["action"]}</:col>
            <:col :let={d} label="Outcome">{decision_outcome(d)}</:col>
            <:col :let={d} label="Actions">
              <.button variant="ghost" phx-click="host_decision" phx-value-id={d["call_id"]}>
                Open
              </.button>
            </:col>
          </.table>
          <div :if={@host_decision} id="host-decision" class="mt-4 space-y-1">
            <dl class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs">
              <%= for {field, value} <- Enum.sort(@host_decision), not is_nil(value) do %>
                <dt class="text-gray-500">{field}</dt>
                <dd class="text-gray-200 break-all">{to_string(value)}</dd>
              <% end %>
            </dl>
            <.button variant="ghost" phx-click="host_decision_close">Close</.button>
          </div>
        </section>
      </.card>
    </.page>
    """
  end
end
