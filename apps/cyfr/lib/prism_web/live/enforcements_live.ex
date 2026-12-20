# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.EnforcementsLive do
  @moduledoc """
  Live feed of policy enforcement decisions.

  Each row is one `Arca.PolicyLog` record — an allow/deny outcome from one
  of the enforcement chokepoints (`Opus.Admission` pre-execution gate, the
  HTTP egress validators, or the tincture rate limiter). Telemetry from
  `[:cyfr, :sanctum, :policy, :decision]` fans out via PubSub so the table
  updates without a full reload.

  Click a row → jump to `/activities?id=…` to see the request-anchored
  causal chain (call_log + executions + every policy decision in that request).
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  @page_size 100

  @event_types [
    {"All", ""},
    {"policy_consultation", "policy_consultation"},
    {"domain_blocked", "domain_blocked"},
    {"method_blocked", "method_blocked"},
    {"scheme_blocked", "scheme_blocked"},
    {"rate_limit", "rate_limit"},
    {"request_size", "request_size"},
    {"denied", "denied"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.enforcement(actor))
    end

    {:ok,
     socket
     |> assign(:page_title, "Enforcements")
     |> assign(:active_nav, "enforcements")
     |> assign(:logs, [])
     |> assign(:event_type_filter, nil)
     |> assign(:decision_filter, nil)
     |> assign(:entry_filter, nil)
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:refresh_pending, false)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign(:event_type_filter, normalize_filter(params["event_type"]))
      |> assign(:decision_filter, normalize_filter(params["decision"]))
      |> assign(:entry_filter, normalize_filter(params["entry"]))

    if connected?(socket) do
      send(self(), :load_data)
      {:noreply, assign(socket, :loading, true)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event(
        "filter",
        %{"event_type" => et, "decision" => d, "entry" => c},
        socket
      ) do
    socket =
      socket
      |> assign(:event_type_filter, normalize_filter(et))
      |> assign(:decision_filter, normalize_filter(d))
      |> assign(:entry_filter, normalize_filter(c))

    {:noreply, push_patch(socket, to: filters_path(socket))}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, fetch_logs(socket)}
  end

  @impl true
  def handle_info(%Cyfr.Bus.PolicyDecision{}, socket),
    do: schedule_refresh(socket)

  def handle_info(:load_data, socket) do
    {:noreply, fetch_logs(socket)}
  end

  def handle_info(:do_refresh, socket) do
    {:noreply, socket |> assign(:refresh_pending, false) |> fetch_logs()}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # ============================================================================
  # Data
  # ============================================================================

  defp fetch_logs(socket) do
    args =
      %{"limit" => @page_size}
      |> Prima.MapUtil.put_present("event_type", socket.assigns.event_type_filter)

    case call_tool(socket, "policy_log.list", args) do
      {:ok, %{logs: logs}} when is_list(logs) ->
        filtered = apply_client_filters(logs, socket.assigns)

        socket
        |> assign(:logs, filtered)
        |> assign(:loading, false)
        |> assign(:error, nil)

      {:error, reason} ->
        Logger.warning("[EnforcementLive] policy_log list failed: #{inspect(reason)}")

        socket
        |> assign(:logs, [])
        |> assign(:loading, false)
        |> assign(:error, "Failed to load enforcement: #{error_message(reason)}")
    end
  end

  # `policy_log.list` doesn't accept `decision` / `entry_ref` filters on
  # the server side yet, so apply those client-side. With @page_size = 100 the
  # cost is negligible.
  defp apply_client_filters(logs, assigns) do
    logs
    |> Enum.filter(fn log ->
      decision_match?(log, assigns.decision_filter) and
        entry_match?(log, assigns.entry_filter)
    end)
  end

  defp decision_match?(_log, nil), do: true
  defp decision_match?(log, decision), do: f(log, :decision) == decision

  defp entry_match?(_log, nil), do: true

  defp entry_match?(log, query) do
    ref = f(log, :entry_ref) || ""
    String.contains?(ref, query)
  end

  defp schedule_refresh(socket) do
    if socket.assigns.refresh_pending do
      {:noreply, socket}
    else
      Process.send_after(self(), :do_refresh, 250)
      {:noreply, assign(socket, :refresh_pending, true)}
    end
  end

  defp filters_path(socket) do
    params =
      [
        {"event_type", socket.assigns.event_type_filter},
        {"decision", socket.assigns.decision_filter},
        {"entry", socket.assigns.entry_filter}
      ]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    case params do
      [] ->
        PrismWeb.Focus.path(socket.assigns.athanor_route, "/enforcements")

      p ->
        # `URI.encode_query/1`, not interpolation: a list of tuples has no
        # String.Chars implementation, so `"?#{p}"` raised and took the
        # LiveView down on every filter that was not "all".
        PrismWeb.Focus.path(
          socket.assigns.athanor_route,
          "/enforcements?" <> URI.encode_query(p)
        )
    end
  end

  defp normalize_filter(nil), do: nil
  defp normalize_filter(""), do: nil
  defp normalize_filter(value), do: value

  defp event_type_chip(event_type) do
    case to_string(event_type || "") do
      "policy_consultation" -> "bg-work-surface text-status-success"
      "domain_blocked" -> "bg-error-surface text-status-error"
      "method_blocked" -> "bg-error-surface text-status-error"
      "scheme_blocked" -> "bg-error-surface text-status-error"
      "rate_limit" -> "bg-warning-surface text-status-warning"
      "request_size" -> "bg-warning-surface text-status-warning"
      "denied" -> "bg-error-surface text-status-error"
      _ -> "bg-surface-overlay text-text-secondary"
    end
  end

  defp decision_status("allowed"), do: "ok"
  defp decision_status("denied"), do: "failed"
  defp decision_status(_), do: "pending"

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :event_types, @event_types)

    ~H"""
    <div id="enforcements-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="Enforcements">
        <:actions>
          <span class="flex items-center gap-1.5 text-label text-status-success">
            <span class="h-2 w-2 rounded-full bg-status-success animate-pulse" /> Live
          </span>
          <.button size="sm" variant="secondary" phx-click="refresh">Refresh</.button>
        </:actions>
      </.page_header>

      <p class="text-label text-text-muted max-w-2xl">
        Every allow / deny decision from CYFR's enforcement chokepoints —
        pre-execution gate, HTTP egress, tincture rate limit — lands here.
        Click a row to jump to the request's full causal chain in Activities.
      </p>

      <form id="enforcements-filter" phx-change="filter" class="flex items-center gap-3 flex-wrap">
        <select
          name="event_type"
          aria-label="Event"
          class={field_class()}
        >
          <option
            :for={{label, value} <- @event_types}
            value={value}
            selected={(@event_type_filter || "") == value}
          >
            {label}
          </option>
        </select>
        <select
          name="decision"
          aria-label="Decision"
          class={field_class()}
        >
          <option value="" selected={is_nil(@decision_filter)}>All decisions</option>
          <option value="allowed" selected={@decision_filter == "allowed"}>allowed</option>
          <option value="denied" selected={@decision_filter == "denied"}>denied</option>
          <option value="default" selected={@decision_filter == "default"}>default</option>
        </select>
        <input
          type="text"
          name="entry"
          value={@entry_filter}
          placeholder="Filter by entry…"
          class={["w-64", field_class()]}
          phx-debounce="300"
        />
      </form>

      <.live_loading :if={@loading} message="Loading enforcement decisions…" />
      <.live_error :if={!@loading && @error} message={@error} />
      <.live_empty
        :if={!@loading && !@error && @logs == []}
        message={
          if Enum.all?([@event_type_filter, @decision_filter, @entry_filter], &is_nil/1),
            do: "No enforcement decisions yet. They'll appear here as reagents run.",
            else: "No decisions match this filter."
        }
      />

      <div
        :if={!@loading && !@error && @logs != []}
        class="overflow-hidden rounded-lg border border-border-default bg-surface-raised"
      >
        <%!-- A table while the page (its main, a size container) holds its
              columns; narrower, each decision stacks: when, its rule and
              decision, the entry, then the reason. A name wraps after its marks
              (`machine_name/1`), so nothing is cut and no row runs past the
              card. --%>
        <table class="block w-full @min-[52rem]:table @min-[52rem]:table-fixed">
          <thead class="sr-only border-b border-border-default bg-surface-raised @min-[52rem]:not-sr-only @min-[52rem]:table-header-group">
            <tr>
              <th class="w-60 px-4 py-2 text-left text-label font-medium text-text-muted">
                When
              </th>
              <th class="w-48 px-4 py-2 text-left text-label font-medium text-text-muted">
                Rule
              </th>
              <th class="w-28 px-4 py-2 text-left text-label font-medium text-text-muted">
                Decision
              </th>
              <th class="px-4 py-2 text-left text-label font-medium text-text-muted">
                Entry
              </th>
              <th class="px-4 py-2 text-left text-label font-medium text-text-muted">
                Reason
              </th>
            </tr>
          </thead>
          <tbody class="block @min-[52rem]:table-row-group">
            <%= for log <- @logs do %>
              <% req_id = f(log, :request_id) %>
              <% to_request =
                req_id &&
                  Phoenix.LiveView.JS.navigate(
                    PrismWeb.Focus.path(@athanor_route, "/activities?id=#{req_id}")
                  ) %>
              <tr
                phx-click={to_request}
                class={[
                  "flex flex-wrap items-center gap-x-4 gap-y-1 border-t border-border-default px-4 py-3 transition-colors @min-[52rem]:table-row",
                  if(req_id, do: "cursor-pointer hover:bg-surface-overlay", else: "cursor-default")
                ]}
              >
                <td class="basis-full text-label text-text-secondary @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2">
                  <.ago at={f(log, :timestamp)} exact />
                </td>
                <td class="text-note whitespace-nowrap @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2">
                  <span class={[
                    "inline-flex items-center px-2 py-0.5 rounded-md text-label font-medium",
                    event_type_chip(f(log, :event_type))
                  ]}>
                    <.row_open :if={to_request} phx-click={to_request}>
                      {f(log, :event_type) || "—"}
                    </.row_open>
                    <span :if={!to_request}>{f(log, :event_type) || "—"}</span>
                  </span>
                </td>
                <td class="text-note whitespace-nowrap @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2">
                  <.status_indicator status={decision_status(f(log, :decision))} />
                </td>
                <td class="min-w-0 basis-full break-words font-mono text-label text-text-secondary @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2">
                  <.machine_name text={f(log, :entry_ref) || "—"} />
                </td>
                <td class={[
                  "min-w-0 basis-full break-words text-label text-text-secondary italic @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2",
                  is_nil(f(log, :decision_reason)) && "hidden"
                ]}>
                  {f(log, :decision_reason) || "-"}
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end
end
