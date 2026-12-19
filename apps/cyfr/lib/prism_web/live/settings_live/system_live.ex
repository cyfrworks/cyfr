# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.SystemLive do
  @moduledoc """
  Settings' System page: this CYFR's version, uptime and services, as
  anyone signed in reads them (`system.status`), and what Activities lists
  of the person's own athanor's last hour, counted
  (`PrismWeb.ActivitiesLive.last_hour/1`): the app's own calls left out,
  and how many were refused and how many failed, each a link to the list
  filtered so. Read again as each call is announced. Under them what runs
  there now: how many executions are running (`execution.list`) and how
  many requests are in flight (`call_log.list`), each read again as one is
  announced, a tincture's call, a schedule's fire and a feed's among them,
  and each with the way to its page. A list the tool refused
  says it could not be read, never that nothing runs.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  # The most of each list read to count it: a list at its limit may stand
  # for more.
  @running_limit 20

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns.context)
      # Every kind of run that is a request in flight while it lasts: a
      # call, an execution, a tincture's call, a schedule's fire and a
      # feed's.
      for topic <- [
            Cyfr.Bus.requests(actor),
            Cyfr.Bus.executions(actor),
            Cyfr.Bus.tinctures(actor),
            Cyfr.Bus.schedule_runs(actor),
            Cyfr.Bus.feed_runs(actor)
          ],
          do: Cyfr.Bus.subscribe(actor, topic)

      # Paint first: the system's status probes the registry.
      send(self(), :load)
    end

    {:ok,
     socket
     |> assign(:page_title, "System")
     |> assign(:active_nav, "system")
     |> assign(:loading, true)
     |> assign(:system_status, nil)
     |> assign(:running, nil)
     |> assign(:in_flight, nil)
     |> assign(:log_stats, %{total: 0, refused: 0, failed: 0})}
  end

  @impl true
  def handle_info(:load, socket),
    do:
      {:noreply,
       socket
       |> load_system_status()
       |> load_log_stats()
       |> load_running()
       |> load_in_flight()
       |> assign(:loading, false)}

  def handle_info(%Cyfr.Bus.Request{}, socket) do
    {:noreply, socket |> load_log_stats() |> load_in_flight()}
  end

  def handle_info(%Cyfr.Bus.Execution{}, socket), do: {:noreply, load_running(socket)}

  # A tincture's call begun or ended, and a schedule's or a feed's fire,
  # each a request in flight: counted as they start and end.
  def handle_info(%Cyfr.Bus.Tinctures{kind: kind}, socket)
      when kind in [:invoke_started, :invoke_stopped],
      do: {:noreply, load_in_flight(socket)}

  def handle_info(%Cyfr.Bus.Tinctures{}, socket), do: {:noreply, socket}
  def handle_info(%Cyfr.Bus.ScheduleRun{}, socket), do: {:noreply, load_in_flight(socket)}
  def handle_info(%Cyfr.Bus.FeedRun{}, socket), do: {:noreply, load_in_flight(socket)}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp load_system_status(socket) do
    case call_tool(socket, "system.status", %{}) do
      {:ok, status} -> assign(socket, :system_status, status)
      {:error, _} -> assign(socket, :system_status, %{})
    end
  end

  defp load_log_stats(socket) do
    case PrismWeb.ActivitiesLive.last_hour(socket.assigns.context) do
      {:ok, stats} -> assign(socket, :log_stats, stats)
      _ -> socket
    end
  end

  # How many executions run now, or `:unread` when the list was refused.
  defp load_running(socket) do
    case call_tool(socket, "execution.list", %{"status" => "running", "limit" => @running_limit}) do
      {:ok, %{executions: list}} when is_list(list) -> assign(socket, :running, length(list))
      _refused -> assign(socket, :running, :unread)
    end
  end

  defp load_in_flight(socket) do
    case call_tool(socket, "call_log.list", %{"status" => "pending", "limit" => @running_limit}) do
      {:ok, %{logs: logs}} when is_list(logs) -> assign(socket, :in_flight, length(logs))
      _refused -> assign(socket, :in_flight, :unread)
    end
  end

  defp counted(:unread), do: "Could not be read"
  defp counted(nil), do: "-"
  defp counted(count) when count >= @running_limit, do: "#{count} or more"
  defp counted(count), do: "#{count}"

  defp services_map(nil), do: %{}
  defp services_map(services) when is_map(services), do: services
  defp services_map(_), do: %{}

  defp service_dot("ok"), do: "bg-status-success"
  defp service_dot("error"), do: "bg-status-error"
  defp service_dot("degraded"), do: "bg-status-warning"
  defp service_dot(_), do: "bg-text-muted"

  defp format_uptime(nil), do: "-"

  defp format_uptime(seconds) when is_number(seconds) do
    cond do
      seconds >= 86400 ->
        days = div(trunc(seconds), 86400)
        hours = div(rem(trunc(seconds), 86400), 3600)
        "#{days}d #{hours}h"

      seconds >= 3600 ->
        hours = div(trunc(seconds), 3600)
        mins = div(rem(trunc(seconds), 3600), 60)
        "#{hours}h #{mins}m"

      seconds >= 60 ->
        mins = div(trunc(seconds), 60)
        secs = rem(trunc(seconds), 60)
        "#{mins}m #{secs}s"

      true ->
        "#{trunc(seconds)}s"
    end
  end

  defp format_uptime(_), do: "-"
  @impl true
  def render(assigns) do
    services = services_map(f(assigns.system_status, :services))
    mcp = f(assigns.system_status, :mcp) || %{}

    assigns =
      assigns
      |> assign(:services, services)
      |> assign(:mcp, mcp)

    ~H"""
    <.page
      title="System"
      explain="How this CYFR is doing: its version, its services and what it is running now."
      context={@context}
      loading={@loading}
    >
      <.card>
        <h3 class="text-note font-medium text-text-secondary mb-4">System Status</h3>
        <%!-- Two to a row at every width: the page opens in a window narrower
                than the screen, and a version such as 0.6.0-alpha.19 is shown
                whole on one line. --%>
        <div class="grid grid-cols-2 gap-4">
          <div>
            <dt class="text-label text-text-muted">Version</dt>
            <dd
              data-test="version"
              class="text-note text-text-primary mt-1 font-mono whitespace-nowrap"
            >
              {f(@system_status, :version) || "-"}
            </dd>
          </div>
          <div>
            <dt class="text-label text-text-muted">Uptime</dt>
            <dd class="text-title font-bold text-text-primary mt-1">
              {format_uptime(f(@system_status, :uptime_seconds))}
            </dd>
          </div>
          <div>
            <dt class="text-label text-text-muted">MCP Protocol</dt>
            <dd class="text-note text-text-primary mt-1 font-mono">
              {f(@mcp, :protocol_version) || "-"}
            </dd>
            <dd class="text-label text-text-muted mt-0.5">
              {f(@mcp, :tools_count) || 0} tools, {f(@mcp, :resources_count) ||
                0} resources
            </dd>
          </div>
        </div>
      </.card>

      <%!-- Services --%>
      <.card :if={@services != %{}}>
        <h3 class="text-note font-medium text-text-secondary mb-4">Services</h3>
        <div class="flex flex-wrap gap-x-4 gap-y-2">
          <%= for {name, status} <- Enum.sort(@services) do %>
            <span class="flex items-center gap-1.5">
              <span class={["h-2 w-2 rounded-full", service_dot(to_string(status))]} />
              <span class="text-note text-text-secondary">{name}</span>
            </span>
          <% end %>
        </div>
      </.card>

      <%!-- The person's own athanor's requests in the last hour --%>
      <.card>
        <section id="request-stats">
          <h3 class="text-note font-medium text-text-secondary mb-1">Your requests, last hour</h3>
          <p class="text-label text-text-muted mb-4">
            What you, your tinctures, schedules and API keys did in your own athanor in the last
            hour, as
            <.link
              navigate={activities(assigns[:athanor_route], [])}
              class="underline"
              data-test="activities-link"
            >Activities</.link>
            lists it, the app's own calls left out. Nobody's athanor but yours is counted here.
          </p>
          <div class="grid grid-cols-3 gap-4">
            <.link navigate={activities(assigns[:athanor_route], [])} data-test="stats-total">
              <dt class="text-label text-text-muted">Requests</dt>
              <dd class="text-title font-bold text-text-primary mt-1">{@log_stats.total}</dd>
            </.link>
            <.link
              navigate={activities(assigns[:athanor_route], admission: "refused")}
              data-test="stats-refused"
            >
              <dt class="text-label text-text-muted">Refused</dt>
              <dd class={"text-title font-bold mt-1 #{if @log_stats.refused > 0, do: "text-status-error", else: "text-status-success"}"}>
                {@log_stats.refused}
              </dd>
            </.link>
            <.link
              navigate={activities(assigns[:athanor_route], admission: "failed")}
              data-test="stats-failed"
            >
              <dt class="text-label text-text-muted">Failed</dt>
              <dd class={"text-title font-bold mt-1 #{if @log_stats.failed > 0, do: "text-status-error", else: "text-status-success"}"}>
                {@log_stats.failed}
              </dd>
            </.link>
          </div>
        </section>
      </.card>

      <.card>
        <section id="running-now">
          <h3 class="text-read font-medium text-text-secondary mb-4">Running now</h3>
          <div class="grid grid-cols-2 gap-4">
            <div>
              <dt class="text-label text-text-muted uppercase">Executions running</dt>
              <dd data-test="running" class="text-title font-bold text-text-primary mt-1">
                {counted(@running)}
              </dd>
              <.link
                navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/executions?status=running")}
                class="text-label text-text-secondary underline"
              >
                Executions
              </.link>
            </div>
            <div>
              <dt class="text-label text-text-muted uppercase">Requests in flight</dt>
              <dd data-test="in-flight" class="text-title font-bold text-text-primary mt-1">
                {counted(@in_flight)}
              </dd>
              <.link
                navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/activities")}
                class="text-label text-text-secondary underline"
              >
                Activities
              </.link>
            </div>
          </div>
        </section>
      </.card>
    </.page>
    """
  end

  # Activities over the same last hour, with `filters` beside it.
  defp activities(route, filters),
    do: PrismWeb.Focus.path(route, "/activities?" <> URI.encode_query([{"time", "1h"} | filters]))
end
