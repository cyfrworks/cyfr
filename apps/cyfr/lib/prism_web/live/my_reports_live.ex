# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.MyReportsLive do
  @moduledoc """
  "Reports" — lists abuse reports the current user has filed on
  cyfr.run. Read-only view that surfaces status (open / resolved /
  dismissed), SLA countdown, and the resolution note once moderators
  close a report.

  Data source: `registry.list-my-reports` MCP action → cyfr.run's
  `GET /v1/abuse-reports/mine`. Scoped server-side by the push-token
  identity tuple, so no additional filter is needed here.

  With no push token held it links to the Registry page's Get a push
  token; in the CYFR app, where that cannot finish, it says where a push
  token is got instead (`PrismWeb.RegistryLive.signed_in_a_browser/1`).
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  @page_size 50

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      send(self(), :load)
    end

    {:ok,
     socket
     |> assign(:page_title, "Reports")
     |> assign(:active_nav, "reports")
     |> assign(:reports, [])
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:no_push_token, false)
     |> assign(:offset, 0)
     |> assign(:has_more, false)}
  end

  @impl true
  def handle_event("reload", _params, socket) do
    send(self(), :load)
    {:noreply, socket |> assign(:loading, true) |> assign(:offset, 0)}
  end

  def handle_event("load-more", _params, socket) do
    send(self(), :load)
    {:noreply, assign(socket, :loading, true)}
  end

  @impl true
  def handle_info(:load, socket) do
    offset = socket.assigns.offset

    args = %{"limit" => @page_size, "offset" => offset}

    case call_tool(socket, "registry.list_my_reports", args) do
      {:ok, %{"reports" => reports}} when is_list(reports) ->
        existing = if offset == 0, do: [], else: socket.assigns.reports

        {:noreply,
         socket
         |> assign(:reports, existing ++ reports)
         |> assign(:offset, offset + length(reports))
         |> assign(:has_more, length(reports) >= @page_size)
         |> assign(:loading, false)
         |> assign(:no_push_token, false)
         |> assign(:error, nil)}

      {:ok, %{reports: reports}} when is_list(reports) ->
        # Atom-keyed map fallback (in case upstream normalises).
        existing = if offset == 0, do: [], else: socket.assigns.reports

        {:noreply,
         socket
         |> assign(:reports, existing ++ reports)
         |> assign(:offset, offset + length(reports))
         |> assign(:has_more, length(reports) >= @page_size)
         |> assign(:loading, false)
         |> assign(:no_push_token, false)
         |> assign(:error, nil)}

      {:ok, _unknown} ->
        {:noreply,
         socket
         |> assign(:reports, [])
         |> assign(:has_more, false)
         |> assign(:loading, false)
         |> assign(:no_push_token, false)
         |> assign(:error, nil)}

      # No push token yet: the Registry page's sync mints one, so the page
      # offers it in place of the refusal's sentence.
      {:error, %Prima.Refusal{reason: :no_push_token}} ->
        {:noreply,
         socket
         |> assign(:loading, false)
         |> assign(:no_push_token, true)
         |> assign(:error, nil)}

      {:error, err} ->
        Logger.warning("[MyReportsLive] load failed: #{inspect(err)}")

        {:noreply,
         socket
         |> assign(:loading, false)
         |> assign(:no_push_token, false)
         |> assign(:error, error_message(err))}
    end
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="my-reports-page" class="space-y-6" phx-hook="LocalTimes">
      <div class="flex items-start justify-between gap-4">
        <div>
          <h2 class="text-heading font-semibold text-text-primary">My Reports</h2>
          <p class="text-note text-text-secondary mt-1">
            Abuse reports you've filed with the registry. Moderator outcomes show here
            once a report is resolved or dismissed.
          </p>
        </div>
        <button
          type="button"
          phx-click="reload"
          class="text-label text-text-secondary hover:text-text-primary border border-border-control rounded-full px-3 py-1.5"
        >
          Refresh
        </button>
      </div>

      <div :if={@loading && @reports == []} class="text-note text-text-muted">Loading…</div>

      <div
        :if={@error}
        class="rounded-lg border border-status-error bg-error-surface p-3 text-label text-status-error"
      >
        Couldn't load reports: {@error}
      </div>

      <div
        :if={@no_push_token}
        class="rounded-lg border border-border-default bg-surface-raised p-3 text-note text-text-secondary"
      >
        Your reports are read with a push token, and you hold none yet.
        <.link
          :if={!PrismWeb.DeviceUnlockController.shell?(@context)}
          navigate={PrismWeb.Focus.path(@athanor_route, "/registry")}
          class="ml-1 underline hover:text-text-primary"
        >
          Get a push token
        </.link>
      </div>
      <PrismWeb.RegistryLive.signed_in_a_browser
        :if={@no_push_token && PrismWeb.DeviceUnlockController.shell?(@context)}
        instance={@context.instance}
      />

      <div
        :if={!@loading && @reports == [] && !@error && !@no_push_token}
        class="text-note text-text-muted"
      >
        You haven't filed any reports yet.
      </div>

      <ul
        :if={@reports != []}
        class="divide-y divide-border-default rounded-lg border border-border-default"
      >
        <li :for={r <- @reports} class="p-4 space-y-2">
          <div class="flex items-start justify-between gap-3">
            <div class="flex-1 min-w-0">
              <div class="flex items-center gap-2 text-note">
                <span class="font-mono text-text-secondary">{target(r)}</span>
                <span class={"px-2 py-0.5 rounded-md text-label " <> badge_class(r["status"])}>
                  {r["status"]}
                </span>
              </div>
              <p class="text-label text-text-muted mt-1">
                {r["category"]} · filed <.local_time at={r["created_at"]} />
              </p>
            </div>
            <div class="text-label text-text-muted text-right shrink-0">
              <span :if={r["sla_due_at"] && r["status"] == "open"}>
                SLA: <.local_time at={r["sla_due_at"]} />
              </span>
              <span :if={r["resolved_at"]}>
                closed <.local_time at={r["resolved_at"]} />
              </span>
            </div>
          </div>
          <p :if={r["resolution"]} class="text-label text-text-secondary italic">
            Moderator note: {r["resolution"]}
          </p>
        </li>
      </ul>

      <div :if={@has_more} class="text-center">
        <button
          type="button"
          phx-click="load-more"
          disabled={@loading}
          class="text-label text-text-secondary hover:text-text-primary border border-border-control rounded-full px-3 py-1.5 disabled:opacity-50"
        >
          <span :if={@loading}>Loading…</span>
          <span :if={!@loading}>Load more</span>
        </button>
      </div>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end

  defp target(r) do
    cond do
      is_binary(r["target_namespace"]) and r["target_namespace"] != "" ->
        "ns:" <> r["target_namespace"]

      is_binary(r["target_entry_id"]) and r["target_entry_id"] != "" ->
        "entry:" <> r["target_entry_id"]

      true ->
        "(no target)"
    end
  end

  defp badge_class("open"),
    do: "bg-warning-surface text-status-warning border border-status-warning"

  defp badge_class("resolved"),
    do: "bg-work-surface text-status-success border border-status-success"

  defp badge_class("dismissed"),
    do: "bg-surface-overlay text-text-secondary border border-border-control"

  defp badge_class(_), do: "bg-surface-overlay text-text-secondary border border-border-control"
end
