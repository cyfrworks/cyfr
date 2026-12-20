# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ExecutionsLive do
  @moduledoc """
  Opus execution monitor — every WASM run, grouped by the request that
  triggered it and laid out as a parent/child tree.

  Distinct from `ActivitiesLive` (`/activities`):

  - `/activities` is **request-anchored** — one row per `Arca.CallLog`
    request, with executions surfaced as a fan-out count and tree on
    row expand. Right surface for "what happened around request X."
  - `/executions` is **execution-anchored** — every `Arca.Execution` is
    a row, organised by request_id (collapsible sections) with the
    parent_execution_id tree shown via indentation. Right surface for
    "what's running right now / why did this run fail / what did the
    reagent start."

  Both subscribe to `bus:executions` for live updates.

  A visit's run (a tincture shared by the athanor's person and run as
  theirs, `Opus.Tincture`) names who visited on its row, read once per
  fetch from the id the listing hands on.

  A link to a run (`?id=exec_…`) shows that run's detail above the list,
  in view at once wherever its row stands, or when it has none among the
  newest; a press on a row shows its detail under the row.

  ## Data shape

  Executions form a 3-level hierarchy at the data layer:

      request_id (Arca.CallLog row, shared)
      └── root execution        parent_execution_id = nil
            ├── child           parent_execution_id = root.id
            │   └── grandchild  parent_execution_id = child.id
            └── child

  Trees can be deeper than 2 levels (reagent → child → grandchild),
  but `parent_execution_id` always points exactly one step up. Roots
  within a request are rows where `parent_execution_id` is nil. Orphan
  children whose parent isn't in the visible page are also treated as
  local roots (rendered at depth 0 with a small indicator).
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Cyfr.Bus.Execution
  alias Phoenix.LiveView.JS

  require Logger

  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))
    end

    {:ok,
     socket
     |> assign(:page_title, "Executions")
     |> assign(:active_nav, "executions")
     |> assign(:executions, [])
     |> assign(:groups, [])
     |> assign(:collapsed_groups, MapSet.new())
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:status_filter, nil)
     |> assign(:linked_id, nil)
     |> assign(:expanded_id, nil)
     |> assign(:expanded_detail, nil)
     |> assign(:expanded_loading, false)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign(:status_filter, normalize(params["status"]))
      |> focus_execution(params["id"])

    if connected?(socket) do
      {:noreply, fetch_executions(socket)}
    else
      {:noreply, socket}
    end
  end

  # A link names its run, `ui.execution.focus` among them. See
  # `ActivitiesLive.focus_request/2` for why an absent key must leave the
  # socket alone.
  defp focus_execution(socket, id) when is_binary(id) and id != "" do
    socket = assign(socket, :linked_id, id)

    if socket.assigns.expanded_id == id do
      socket
    else
      if connected?(socket), do: send(self(), {:load_detail, id})

      socket
      |> assign(:expanded_id, id)
      |> assign(:expanded_detail, nil)
      |> assign(:expanded_loading, connected?(socket))
    end
  end

  defp focus_execution(socket, _id), do: socket

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("filter", %{"status" => status}, socket) do
    {:noreply,
     socket
     |> assign(:status_filter, normalize(status))
     |> fetch_executions()}
  end

  def handle_event("refresh", _params, socket), do: {:noreply, fetch_executions(socket)}

  def handle_event("toggle_group", %{"id" => request_id}, socket) do
    set =
      if MapSet.member?(socket.assigns.collapsed_groups, request_id) do
        MapSet.delete(socket.assigns.collapsed_groups, request_id)
      else
        MapSet.put(socket.assigns.collapsed_groups, request_id)
      end

    {:noreply, assign(socket, :collapsed_groups, set)}
  end

  def handle_event("toggle_expand", %{"id" => id}, socket) do
    socket = assign(socket, :linked_id, nil)

    if socket.assigns.expanded_id == id do
      {:noreply,
       socket
       |> assign(:expanded_id, nil)
       |> assign(:expanded_detail, nil)
       |> assign(:expanded_loading, false)}
    else
      send(self(), {:load_detail, id})

      {:noreply,
       socket
       |> assign(:expanded_id, id)
       |> assign(:expanded_detail, nil)
       |> assign(:expanded_loading, true)}
    end
  end

  def handle_event("cancel", %{"id" => id}, socket) do
    case call_tool(socket, "execution.cancel", %{"execution_id" => id}) do
      # The owner commits the cancel before it answers (`Opus.cancel/2`).
      {:ok, %{cancelled: true}} ->
        {:noreply, put_flash(socket, :info, "The run was cancelled.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Cancel failed: #{error_message(reason)}")}
    end
  end

  # ============================================================================
  # PubSub fan-in
  # ============================================================================

  @impl true
  def handle_info(%Execution{kind: :started} = started, socket) do
    eid = started.execution_id

    if eid && Enum.any?(socket.assigns.executions, &(f(&1, :execution_id) == eid)) do
      {:noreply, socket}
    else
      entry = %{
        execution_id: eid,
        request_id: started.request_id,
        parent_execution_id: started.parent_execution_id,
        reference: started.reference,
        function: started.function,
        status: "running",
        started_at: DateTime.utc_now() |> DateTime.to_iso8601(),
        duration_ms: nil,
        error: nil,
        visitor_id: started.visitor_id
      }

      if matches?(entry, socket.assigns.status_filter) do
        [entry] = visitors_named(socket, [entry])
        executions = [entry | socket.assigns.executions] |> Enum.take(@page_size)
        {:noreply, socket |> assign(:executions, executions) |> regroup()}
      else
        {:noreply, socket}
      end
    end
  end

  def handle_info(%Execution{kind: :completed} = ended, socket) do
    {:noreply, socket |> update_execution(ended, "completed") |> regroup()}
  end

  def handle_info(%Execution{kind: kind} = ended, socket) when kind in [:failed, :cancelled] do
    {:noreply, socket |> update_execution(ended, Atom.to_string(kind)) |> regroup()}
  end

  def handle_info({:load_detail, id}, socket) do
    if socket.assigns.expanded_id == id do
      detail =
        case call_tool(socket, "execution.logs", %{"execution_id" => id}) do
          {:ok, result} -> result
          _ -> nil
        end

      {:noreply, socket |> assign(:expanded_detail, detail) |> assign(:expanded_loading, false)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # ============================================================================
  # Data
  # ============================================================================

  defp fetch_executions(socket) do
    args =
      %{"limit" => @page_size}
      |> Prima.MapUtil.put_present("status", socket.assigns.status_filter)

    case call_tool(socket, "execution.list", args) do
      {:ok, %{executions: list}} when is_list(list) ->
        socket
        |> assign(:executions, visitors_named(socket, list))
        |> assign(:loading, false)
        |> assign(:error, nil)
        |> regroup()

      {:error, reason} ->
        Logger.warning("[ExecutionsLive] list failed: #{inspect(reason)}")

        socket
        |> assign(:executions, [])
        |> assign(:groups, [])
        |> assign(:loading, false)
        |> assign(:error, "Failed to load executions: #{error_message(reason)}")

      _ ->
        socket
        |> assign(:executions, [])
        |> assign(:groups, [])
        |> assign(:loading, false)
    end
  end

  # A visit's run names the person visiting by id alone
  # (`Opus.Tincture`): each distinct visitor's name is read once per
  # fetch, or once as a visit's row arrives, and put on their rows.
  defp visitors_named(socket, list) do
    instance = socket.assigns.context.instance

    visitors = for exec <- list, id = f(exec, :visitor_id), is_binary(id), uniq: true, do: id
    names = Map.new(visitors, &{&1, Sanctum.Tenancy.Users.public_name(instance, &1)})

    Enum.map(list, fn exec ->
      case Map.fetch(names, f(exec, :visitor_id)) do
        {:ok, name} -> Map.put(exec, :visitor, name)
        :error -> exec
      end
    end)
  end

  defp update_execution(socket, %Execution{} = ended, status) do
    target = ended.execution_id

    # The linked run's detail says how it stands, which just changed.
    if target && target == socket.assigns.linked_id, do: send(self(), {:load_detail, target})

    list =
      Enum.map(socket.assigns.executions, fn exec ->
        if f(exec, :execution_id) == target do
          exec
          |> Map.put(:status, status)
          |> put_some(:duration_ms, ended.duration_ms)
          |> put_some(:error, ended.error && error_sentence(ended.error.cause))
          |> put_some(:error_class, ended.error && Atom.to_string(ended.error.class))
          |> put_some(:request_id, ended.request_id)
          |> put_some(:function, ended.function)
          |> put_some(:parent_execution_id, ended.parent_execution_id)
        else
          exec
        end
      end)

    assign(socket, :executions, list)
  end

  # A live failure carries its cause, never its sentence: the row reads the
  # cause's own sentence until the list is read again from the records.
  defp error_sentence(cause) do
    case List.keyfind(Execution.causes(), cause, 0) do
      {^cause, sentence} -> sentence
      nil -> nil
    end
  end

  # ============================================================================
  # Grouping + tree flattening
  # ============================================================================

  defp regroup(socket) do
    assign(socket, :groups, build_groups(socket.assigns.executions))
  end

  defp build_groups(executions) do
    executions
    |> Enum.group_by(fn e -> f(e, :request_id) || "(no request)" end)
    |> Enum.map(fn {request_id, execs} ->
      flat = flatten_tree(execs)
      total_duration = Enum.reduce(execs, 0, fn e, acc -> acc + (f(e, :duration_ms) || 0) end)
      latest = latest_started_at(execs)
      running = Enum.count(execs, &(f(&1, :status) == "running"))

      %{
        request_id: request_id,
        executions: flat,
        count: length(execs),
        total_duration_ms: total_duration,
        latest_started_at: latest,
        running: running
      }
    end)
    |> Enum.sort_by(& &1.latest_started_at, fn a, b -> a >= b end)
  end

  # Depth-first walk producing a flat list with `:__depth` and `:__last`
  # annotations. Roots are `parent_execution_id == nil` plus orphans whose
  # parent isn't in the page (so the row still renders).
  defp flatten_tree(executions) do
    by_parent = Enum.group_by(executions, fn e -> f(e, :parent_execution_id) end)
    exec_ids = MapSet.new(Enum.map(executions, &f(&1, :execution_id)))

    real_roots = Map.get(by_parent, nil, [])

    orphan_roots =
      by_parent
      |> Map.delete(nil)
      |> Enum.flat_map(fn {parent_id, children} ->
        if parent_id && MapSet.member?(exec_ids, parent_id), do: [], else: children
      end)

    roots = sort_by_started_at_asc(real_roots ++ orphan_roots)

    Enum.flat_map(roots, fn root -> walk(root, by_parent, 0) end)
  end

  defp walk(exec, by_parent, depth) do
    exec_id = f(exec, :execution_id)
    children = Map.get(by_parent, exec_id, []) |> sort_by_started_at_asc()

    [Map.put(exec, :__depth, depth) | Enum.flat_map(children, &walk(&1, by_parent, depth + 1))]
  end

  defp sort_by_started_at_asc(execs) do
    Enum.sort_by(execs, fn e -> f(e, :started_at) || "" end)
  end

  defp latest_started_at(execs) do
    execs
    |> Enum.map(&(f(&1, :started_at) || ""))
    |> Enum.max(fn -> "" end)
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp matches?(entry, status_filter),
    do: is_nil(status_filter) or f(entry, :status) == status_filter

  defp normalize(nil), do: nil
  defp normalize(""), do: nil
  defp normalize(v), do: v

  # Truncate using the shared character-count helper; missing ids use "-".
  defp short(s), do: truncate(s, 14)

  defp running_count(executions) do
    Enum.count(executions, &(f(&1, :status) == "running"))
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div id="executions-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header
        title="Executions"
        explain="Each run of a reagent, newest first: what it was given, what it answered and how it ended."
      >
        <:actions>
          <span class="flex items-center gap-1.5 text-label text-status-success">
            <span class="h-2 w-2 rounded-full bg-status-success animate-pulse" /> Live
          </span>
          <span :if={running_count(@executions) > 0} class="text-label text-status-warning">
            {running_count(@executions)} running
          </span>
          <.button size="sm" variant="secondary" phx-click="refresh">Refresh</.button>
        </:actions>
      </.page_header>

      <div class="flex items-center gap-3 flex-wrap">
        <form id="executions-filter" phx-change="filter" class="flex flex-wrap gap-3">
          <select
            name="status"
            aria-label="Status"
            class={field_class()}
          >
            <option value="" selected={is_nil(@status_filter)}>All statuses</option>
            <option
              :for={status <- Arca.Execution.statuses()}
              value={status}
              selected={@status_filter == status}
            >
              {status}
            </option>
          </select>
        </form>
      </div>

      <.live_loading :if={@loading} message="Loading executions…" />
      <.live_error :if={!@loading && @error} message={@error} />
      <.live_empty
        :if={!@loading && !@error && @groups == [] && is_nil(@linked_id)}
        message="No executions yet."
      />

      <div
        :if={!@loading && @linked_id}
        id="execution-focus"
        class="rounded-lg border border-border-default bg-surface-raised px-4 py-4"
      >
        <div class="flex items-center justify-between gap-3 mb-3">
          <h3 class="min-w-0 text-note font-medium text-text-primary break-words">
            {linked_title(@expanded_detail)}
          </h3>
          <button
            type="button"
            phx-click="toggle_expand"
            phx-value-id={@linked_id}
            class="text-label text-text-secondary hover:text-text-primary"
          >
            Close
          </button>
        </div>
        <.run_detail loading={@expanded_loading} detail={@expanded_detail} />
      </div>

      <div
        :if={!@loading && !@error && @groups != []}
        class="overflow-hidden rounded-lg border border-border-default bg-surface-raised"
      >
        <%!-- A table while the page (its main, a size container) holds its
              columns, each as wide as its longest word: Reference takes the
              rest. Narrower, each run stacks: its reference, then its
              function and how it stands; the group's row above says its
              count, time and age, and its detail its ids. A name wraps
              after its marks (`machine_name/1`), so no word is cut in two
              and no row runs past the card. A day of another year takes one
              line from 55rem up, two below it. --%>
        <table class="block w-full @min-[52rem]:table @min-[52rem]:table-fixed">
          <thead class="sr-only border-b border-border-default bg-surface-raised @min-[52rem]:not-sr-only @min-[52rem]:table-header-group">
            <tr>
              <th class="px-4 py-2 text-left text-label font-medium text-text-muted">
                Reference
              </th>
              <th class="w-[20%] px-4 py-2 text-left text-label font-medium text-text-muted">
                Function
              </th>
              <th class="w-36 px-4 py-2 text-left text-label font-medium text-text-muted">
                Status
              </th>
              <th class="w-24 px-4 py-2 text-left text-label font-medium text-text-muted">
                Duration
              </th>
              <th class="w-[9.75rem] px-4 py-2 text-left text-label font-medium text-text-muted">
                Execution
              </th>
              <th class="w-24 @min-[55rem]:w-[7.5rem] px-4 py-2 text-left text-label font-medium text-text-muted">
                Started
              </th>
            </tr>
          </thead>
          <tbody class="block @min-[52rem]:table-row-group">
            <%= for group <- @groups do %>
              <% collapsed = MapSet.member?(@collapsed_groups, group.request_id) %>
              <tr class="block border-t border-border-default bg-surface-overlay cursor-pointer @min-[52rem]:table-row">
                <td
                  colspan="6"
                  class="block px-4 py-1.5 @min-[52rem]:table-cell"
                  phx-click="toggle_group"
                  phx-value-id={group.request_id}
                >
                  <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 text-label">
                    <div class="flex min-w-0 items-baseline gap-2">
                      <span class="text-text-muted font-mono w-3 shrink-0 text-center">
                        {if collapsed, do: "▶", else: "▼"}
                      </span>
                      <span class="min-w-0 break-words font-mono text-text-primary">
                        <.row_open
                          phx-click="toggle_group"
                          phx-value-id={group.request_id}
                          expanded={!collapsed}
                        >
                          <.machine_name text={group.request_id} />
                        </.row_open>
                      </span>
                      <span
                        :if={group.running > 0}
                        class="inline-flex items-center gap-1 whitespace-nowrap text-status-warning"
                      >
                        <span class="h-1.5 w-1.5 rounded-full bg-status-warning animate-pulse" />
                        {group.running} running
                      </span>
                    </div>
                    <div class="flex items-center gap-3 text-text-muted whitespace-nowrap">
                      <span>{group.count} {if group.count == 1, do: "exec", else: "execs"}</span>
                      <span :if={group.total_duration_ms > 0}>
                        {format_duration(group.total_duration_ms)}
                      </span>
                      <span><.ago at={group.latest_started_at} day /></span>
                    </div>
                  </div>
                </td>
              </tr>

              <%= if !collapsed do %>
                <%= for exec <- group.executions do %>
                  <% eid = f(exec, :execution_id) || "-" %>
                  <% depth = exec[:__depth] || 0 %>
                  <tr
                    phx-click="toggle_expand"
                    phx-value-id={eid}
                    class={[
                      "flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 border-t border-border-default px-4 py-3 cursor-pointer transition-colors @min-[52rem]:table-row",
                      if(@expanded_id == eid,
                        do: "bg-surface-overlay",
                        else: "hover:bg-surface-overlay"
                      )
                    ]}
                  >
                    <td
                      class="min-w-0 basis-full break-words pl-[calc(var(--depth)*1.25rem)] text-note text-text-secondary @min-[52rem]:table-cell @min-[52rem]:py-2 @min-[52rem]:pr-4 @min-[52rem]:pl-[calc(1rem+var(--depth)*1.25rem)]"
                      style={"--depth: #{depth}"}
                    >
                      <span :if={depth > 0} class="text-text-muted mr-1">↳</span>
                      <.row_open
                        phx-click="toggle_expand"
                        phx-value-id={eid}
                        expanded={@expanded_id == eid}
                      >
                        <.machine_name text={format_ref(f(exec, :reference))} />
                      </.row_open>
                      <span
                        :if={f(exec, :visitor)}
                        class="ml-2 text-label text-text-secondary"
                        data-test="execution-visitor"
                      >
                        visited by {f(exec, :visitor)}
                      </span>
                    </td>
                    <td
                      class="min-w-0 break-words font-mono text-label text-text-secondary @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2"
                      data-test="execution-function"
                    >
                      <.machine_name text={f(exec, :function) || "—"} />
                    </td>
                    <td class="min-w-0 text-note @min-[52rem]:table-cell @min-[52rem]:px-4 @min-[52rem]:py-2">
                      <span
                        :if={f(exec, :answered) == "err"}
                        class="block text-note text-status-error"
                        data-test="execution-outcome"
                      >
                        Ended with an error
                      </span>
                      <span
                        :if={Execution.no_failure(f(exec, :error_class))}
                        class="block text-note text-status-warning"
                        data-test="execution-outcome"
                      >
                        {Execution.no_failure(f(exec, :error_class))}
                      </span>
                      <.status_indicator status={to_string(f(exec, :status) || "unknown")} />
                      <button
                        :if={to_string(f(exec, :status)) == "running"}
                        phx-click="cancel"
                        phx-value-id={eid}
                        onclick="event.stopPropagation()"
                        class="ml-2 text-label text-status-error underline"
                      >
                        cancel
                      </button>
                    </td>
                    <td class="hidden px-4 py-2 text-note text-text-secondary @min-[52rem]:table-cell">
                      {format_duration(f(exec, :duration_ms))}
                    </td>
                    <td class="hidden whitespace-nowrap px-4 py-2 font-mono text-label text-text-primary @min-[52rem]:table-cell">
                      <span title={eid}>{short(eid)}</span>
                    </td>
                    <td class="hidden px-4 py-2 text-label text-text-secondary @min-[52rem]:table-cell">
                      <.ago at={f(exec, :started_at)} day />
                    </td>
                  </tr>

                  <tr
                    :if={@expanded_id == eid and @linked_id != eid}
                    class="block border-t border-border-default bg-surface-raised @min-[52rem]:table-row"
                  >
                    <td colspan="6" class="block px-4 py-4 @min-[52rem]:table-cell">
                      <.run_detail loading={@expanded_loading} detail={@expanded_detail} />
                    </td>
                  </tr>
                <% end %>
              <% end %>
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

  attr :loading, :boolean, required: true
  attr :detail, :map, required: true

  # A run's detail, under its row or above the list.
  defp run_detail(assigns) do
    ~H"""
    <.live_loading :if={@loading} message="Loading detail…" />
    <.expanded_detail :if={!@loading && @detail} detail={@detail} />
    <.live_empty :if={!@loading && !@detail} message="No detail available." />
    """
  end

  # The run a link named, as its row would name it.
  defp linked_title(nil), do: "The run"

  defp linked_title(detail) do
    function = f(detail, :function)

    "#{format_ref(f(detail, :reference))}#{if function, do: " " <> function} · " <>
      (Execution.no_failure(f(detail, :error_class)) || to_string(f(detail, :status) || "unknown"))
  end

  attr :detail, :map, required: true

  defp expanded_detail(assigns) do
    has_input = f(assigns.detail, :input) not in [nil, %{}]
    has_output = f(assigns.detail, :output) not in [nil, %{}]
    has_error = f(assigns.detail, :error) not in [nil, ""]
    # Error and output are mutually exclusive in the schema; error fills the
    # right column when the execution failed.
    show_error = has_error and not has_output
    has_right = has_output or show_error

    assigns =
      assigns
      |> assign(:has_input, has_input)
      |> assign(:has_output, has_output)
      |> assign(:show_error, show_error)
      |> assign(:has_right, has_right)
      |> assign(:err, PrismWeb.Answer.err_words(f(assigns.detail, :output)))

    ~H"""
    <div class="space-y-4">
      <p :if={@err} class="text-note text-status-error" data-test="execution-err">
        Ended with an error: {@err}
      </p>
      <dl class="grid grid-cols-2 md:grid-cols-4 gap-3 text-note">
        <div class="min-w-0">
          <dt class="text-label text-text-muted">Execution ID</dt>
          <dd class="text-text-primary mt-0.5 font-mono text-label flex items-center gap-1.5">
            <span class="min-w-0 break-words">
              <.machine_name text={f(@detail, :execution_id) || "—"} />
            </span>
            <button
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: f(@detail, :execution_id)})}
              class="text-text-muted hover:text-text-secondary shrink-0"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </dd>
        </div>
        <div class="min-w-0">
          <dt class="text-label text-text-muted">Request ID</dt>
          <dd class="text-text-primary mt-0.5 font-mono text-label flex items-center gap-1.5">
            <span class="min-w-0 break-words">
              <.machine_name text={f(@detail, :request_id) || "—"} />
            </span>
            <button
              :if={f(@detail, :request_id)}
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: f(@detail, :request_id)})}
              class="text-text-muted hover:text-text-secondary shrink-0"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </dd>
        </div>
        <div class="min-w-0">
          <dt class="text-label text-text-muted">Started</dt>
          <dd class="text-text-primary mt-0.5 text-label">
            <.local_time at={f(@detail, :started_at)} seconds />
          </dd>
        </div>
        <div class="min-w-0">
          <dt class="text-label text-text-muted">Completed</dt>
          <dd class="text-text-primary mt-0.5 text-label">
            <.local_time at={f(@detail, :completed_at)} seconds />{if !f(@detail, :completed_at),
              do: "—"}
          </dd>
        </div>
        <%!-- The table leaves Duration out on a narrow page; a run's own
              detail always says it. --%>
        <div class="min-w-0">
          <dt class="text-label text-text-muted">Duration</dt>
          <dd class="text-text-primary mt-0.5 text-label truncate" data-test="execution-duration">
            {format_duration(f(@detail, :duration_ms))}
          </dd>
        </div>
      </dl>

      <div :if={@has_input or @has_right} class="grid grid-cols-1 gap-4 md:grid-cols-2">
        <section :if={@has_input} class={if !@has_right, do: "md:col-span-2", else: ""}>
          <div class="flex items-center justify-between mb-1">
            <h4 class="text-label font-medium text-text-secondary">Input</h4>
            <button
              phx-click={
                JS.dispatch("phx:clipboard", detail: %{text: format_json(f(@detail, :input))})
              }
              class="text-text-muted hover:text-text-secondary"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </div>
          <pre class="text-label text-text-secondary bg-surface-base rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code>{format_json(f(@detail, :input))}</code></pre>
        </section>
        <section :if={@has_output} class={if !@has_input, do: "md:col-span-2", else: ""}>
          <div class="flex items-center justify-between mb-1">
            <h4 class="text-label font-medium text-text-secondary">Output</h4>
            <button
              phx-click={
                JS.dispatch("phx:clipboard", detail: %{text: format_json(f(@detail, :output))})
              }
              class="text-text-muted hover:text-text-secondary"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </div>
          <pre class="text-label text-text-secondary bg-surface-base rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code>{format_json(f(@detail, :output))}</code></pre>
        </section>
        <section :if={@show_error} class={if !@has_input, do: "md:col-span-2", else: ""}>
          <div class="flex items-center justify-between mb-1">
            <h4 class="text-label font-medium text-status-error">Error</h4>
            <button
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: to_string(f(@detail, :error))})}
              class="text-text-muted hover:text-text-secondary"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </div>
          <pre class="text-label text-status-error bg-error-surface rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code>{f(@detail, :error)}</code></pre>
        </section>
      </div>

      <section :if={f(@detail, :logs) not in [nil, "", []]}>
        <div class="flex items-center justify-between mb-1">
          <h4 class="text-label font-medium text-text-secondary">Logs</h4>
          <button
            phx-click={JS.dispatch("phx:clipboard", detail: %{text: to_string(f(@detail, :logs))})}
            class="text-text-muted hover:text-text-secondary"
            title="Copy"
          >
            <.icon name="clipboard" class="h-3.5 w-3.5" />
          </button>
        </div>
        <pre class="text-label text-text-secondary bg-surface-base rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code>{f(@detail, :logs)}</code></pre>
      </section>
    </div>
    """
  end
end
