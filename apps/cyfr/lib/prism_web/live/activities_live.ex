# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ActivitiesLive do
  @moduledoc """
  Unified activity view: every admission decision and what it led to.

  Each row is one `Prima.Decision` — a call the server admitted or
  refused in this athanor (a tool call, a tincture invoke, a schedule's fire),
  whose own id is its call id — read through `Sanctum.Decisions` under the
  caller's context. A row is keyed by the request it belongs to — its
  `request_id`, which the calls of one chain share. A run CYFR starts
  for its own pages belongs to a request no call was decided for: it has
  no row here, and `?id=` shows what is recorded of it all the same.
  A request named by `?id=` is shown above the list, in view at once
  wherever its row stands.
  Expanding a row
  correlates that request (its decisions, the call rows that carry
  each call's input and output, the executions it started and its policy
  logs), the fan-out counts are the request's, and `?id=req_…` focuses
  the request.

  The decisions, the call rows and the policy logs are security
  rows, read through Sanctum under the caller's context
  (`Sanctum.Decisions.list/2` and `correlate/2`, `Sanctum.CallLog.list/2`,
  `Sanctum.PolicyLog.list/2`); the executions through execution's own
  reads under the same context (`Opus.list_by_request/3`,
  `Opus.count_by_request/2`). Every read is held to the freshness rule first
  (`CyfrWeb.ContextGuard.check/1`), and none of them is an operation.
  `ExecutionsLive` at `/executions` groups activity by execution for run
  inspection and control.

  The list reads 50 rows at a time, newest first, and "Load older"
  reads the next ones after the last row shown, under the same filters
  and time range, so a row reached stays where it was while new ones
  arrive on top. A search (`?q=`) keeps the rows whose tool, action,
  refusal or failure class or refusal sentence holds its words, and those
  of the request or the call it names by its id. The calls
  CYFR's own screens make to keep themselves current
  (`Sanctum.Decisions.background/0`) are left out unless the person asks
  for them (`?all=1`). A call that started a run which answered its
  reagent's error case says so before its technical outcome
  (`Opus.answered_err/2`), and so does one whose work ended without a
  failure: an argument it could not use, a stop at a question
  (`Cyfr.Bus.Execution.no_failure/1`). The decision filter's "failed"
  leaves those out.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Cyfr.Bus

  alias Phoenix.LiveView.JS

  require Logger

  @page_size 50
  # One fewer than a read answers at most (`Arca.DecisionLog.list/2`), the
  # one more read saying whether older rows remain.
  @max_shown 499

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])

      for topic <- [
            Bus.requests(actor),
            Bus.tinctures(actor),
            Bus.schedule_runs(actor),
            Bus.feed_runs(actor)
          ] do
        Bus.subscribe(actor, topic)
      end
    end

    {:ok,
     socket
     |> assign(:page_title, "Activities")
     |> assign(:active_nav, "activities")
     |> assign(:decisions, [])
     |> assign(:leaders, MapSet.new())
     |> assign(:fan_outs, %{})
     |> assign(:source_filter, nil)
     |> assign(:admission_filter, nil)
     |> assign(:time_filter, nil)
     |> assign(:search, nil)
     |> assign(:everything, false)
     |> assign(:more, false)
     |> assign(:answered_err, MapSet.new())
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:linked_id, nil)
     |> assign(:expanded_id, nil)
     |> assign(:expanded_tree, nil)
     |> assign(:expanded_loading, false)
     |> assign(:refresh_pending, false)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign(:source_filter, normalize_filter(params["source"]))
      |> assign(:admission_filter, normalize_filter(params["admission"]))
      |> assign(:time_filter, normalize_filter(params["time"]))
      |> assign(:search, normalize_filter(params["q"]))
      |> assign(:everything, params["all"] == "1")
      |> focus_request(params["id"])

    if connected?(socket) do
      send(self(), :load_data)
      {:noreply, assign(socket, :loading, true)}
    else
      {:noreply, socket}
    end
  end

  # `ui.activity.focus` navigates here with `?id=req_…` — the agent's half
  # of the act a person performs by clicking the row, so it lands in the
  # same state. Reading the key is also what makes the palette honest:
  # `PrismWeb.ActiveContext` already derives `{:request, id}` from this URL,
  # so without this the palette offered "rerun current request" over a page
  # showing a bare list.
  #
  # Absent key leaves the socket alone: a filter `push_patch` carries no
  # `id`, and must not collapse a row the person opened by hand.
  defp focus_request(socket, id) when is_binary(id) and id != "" do
    socket = assign(socket, :linked_id, id)

    if socket.assigns.expanded_id == id do
      socket
    else
      if connected?(socket), do: send(self(), {:load_correlate, id})

      socket
      |> assign(:expanded_id, id)
      |> assign(:expanded_tree, nil)
      |> assign(:expanded_loading, connected?(socket))
    end
  end

  defp focus_request(socket, _id), do: socket

  @impl true
  def handle_event("filter", %{"source" => source, "admission" => admission} = params, socket) do
    socket =
      socket
      |> assign(:source_filter, normalize_filter(source))
      |> assign(:admission_filter, normalize_filter(admission))
      |> assign(:search, normalize_filter(params["q"] && String.trim(params["q"])))
      |> assign(:everything, params["all"] == "1")

    {:noreply, push_patch(socket, to: filters_path(socket))}
  end

  # The next rows after the last one shown, under the same filters.
  def handle_event("older", _params, socket) do
    case List.last(socket.assigns.decisions) do
      %{inserted_at: at, call_id: id} -> {:noreply, fetch_decisions(socket, before: {at, id})}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("time_filter", %{"time" => time}, socket) do
    socket = assign(socket, :time_filter, normalize_filter(time))
    {:noreply, push_patch(socket, to: filters_path(socket))}
  end

  # An open request is read again with the rows, as after a fact.
  def handle_event("refresh", _params, socket), do: handle_info(:do_refresh, socket)

  def handle_event("toggle_expand", %{"id" => id}, socket) do
    socket = assign(socket, :linked_id, nil)

    if socket.assigns.expanded_id == id do
      {:noreply,
       socket
       |> assign(:expanded_id, nil)
       |> assign(:expanded_tree, nil)
       |> assign(:expanded_loading, false)}
    else
      socket =
        socket
        |> assign(:expanded_id, id)
        |> assign(:expanded_tree, nil)
        |> assign(:expanded_loading, true)

      send(self(), {:load_correlate, id})
      {:noreply, socket}
    end
  end

  @impl true
  # Bus messages the host's bridge publishes — re-fetch the row list on a
  # debounced timer so a burst of events doesn't hammer the DB. The cockpit
  # is single-user; rates are low and clarity beats micro-optimisation here.
  # A schedule that fired or failed is an activity either way.
  def handle_info(%Bus.Request{}, socket), do: schedule_refresh(socket)

  def handle_info(%Bus.Tinctures{kind: kind}, socket)
      when kind in [:invoke_started, :invoke_stopped],
      do: schedule_refresh(socket)

  def handle_info(%Bus.Tinctures{}, socket), do: {:noreply, socket}

  def handle_info(%Bus.ScheduleRun{}, socket), do: schedule_refresh(socket)

  def handle_info(%Bus.FeedRun{}, socket), do: schedule_refresh(socket)

  def handle_info(:load_data, socket) do
    {:noreply, fetch_decisions(socket)}
  end

  def handle_info(:do_refresh, socket) do
    socket = socket |> assign(:refresh_pending, false) |> fetch_decisions()

    # An open request is correlated again so its detail reflects fresh
    # data, under its row or, off the loaded page, above the list.
    if is_nil(socket.assigns.expanded_id) do
      {:noreply, socket}
    else
      send(self(), {:load_correlate, socket.assigns.expanded_id})
      {:noreply, assign(socket, :expanded_loading, true)}
    end
  end

  def handle_info({:load_correlate, request_id}, socket) do
    if socket.assigns.expanded_id == request_id do
      tree =
        case correlate(socket, request_id) do
          {:ok, tree} ->
            tree

          {:error, reason} ->
            Logger.warning("[ActivitiesLive] correlate failed: #{inspect(reason)}")
            nil
        end

      {:noreply, socket |> assign(:expanded_tree, tree) |> assign(:expanded_loading, false)}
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

  # The newest rows, as many as are shown (a page at least), or with
  # `before:` the page after the last shown, appended. One row more than
  # asked says whether older ones remain.
  defp fetch_decisions(socket, page \\ []) do
    # A refresh reads again as many as are shown, within the read's bound.
    shown =
      if page == [],
        do: min(max(length(socket.assigns.decisions), @page_size), @max_shown),
        else: @page_size

    opts =
      [limit: shown + 1]
      |> Keyword.merge(list_filters(socket.assigns))
      |> Keyword.merge(page)

    with {:ok, ctx} <- reader(socket),
         {:ok, read} <- Sanctum.Decisions.list(ctx, opts) do
      {read, more} = Enum.split(Enum.map(read, &Map.from_struct/1), shown)
      decisions = if page == [], do: read, else: socket.assigns.decisions ++ read

      socket
      |> assign(:decisions, decisions)
      |> assign(:more, more != [])
      |> assign(:leaders, leaders(decisions))
      |> assign(:fan_outs, build_fan_outs(ctx, decisions))
      |> assign(:answered_err, answered_err(ctx, decisions))
      |> assign(:loading, false)
      |> assign(:error, nil)
    else
      {:error, reason} ->
        Logger.warning("[ActivitiesLive] decision list failed: #{inspect(reason)}")

        socket
        |> assign(:decisions, [])
        |> assign(:leaders, MapSet.new())
        |> assign(:loading, false)
        |> assign(:error, "Failed to load activity: #{error_message(read_refusal(reason))}")
    end
  end

  @doc """
  The read options of the list's filters as `assigns` hold them: the
  source, the decision, the time range, the search and, unless the person
  asked for everything, the app's own calls left out. System's figures
  read the same (`PrismWeb.SettingsLive.SystemLive`).
  """
  @spec list_filters(map()) :: keyword()
  def list_filters(assigns) do
    []
    |> put_opt(:tool, assigns[:source_filter])
    |> Keyword.merge(decided(assigns[:admission_filter]))
    |> put_opt(:since, since(assigns[:time_filter]))
    |> put_opt(:search, assigns[:search])
    |> put_opt(:hide, if(assigns[:everything], do: nil, else: Sanctum.Decisions.background()))
  end

  @doc """
  What the list shows of the last hour with no filter but the app's own
  calls left out, counted: `total`, the `refused` and the `failed` among
  them, which System says, each the count of the list its link opens
  (`list_filters/1`).
  """
  @spec last_hour(Sanctum.Context.t()) ::
          {:ok,
           %{total: non_neg_integer(), refused: non_neg_integer(), failed: non_neg_integer()}}
          | {:error, term()}
  def last_hour(%Sanctum.Context{} = ctx) do
    counted = fn ctx, decision ->
      Sanctum.Decisions.count(
        ctx,
        list_filters(%{time_filter: "1h", admission_filter: decision})
      )
    end

    with {:ok, ctx} <- CyfrWeb.ContextGuard.check(ctx),
         {:ok, total} <- counted.(ctx, nil),
         {:ok, refused} <- counted.(ctx, "refused"),
         {:ok, failed} <- counted.(ctx, "failed"),
         do: {:ok, %{total: total, refused: refused, failed: failed}}
  end

  # The caller's context, once it still stands: a long-lived socket's
  # context is revalidated past the freshness bound before any read, as
  # `PrismWeb.Ops.call_tool/3` does before a call.
  defp reader(socket) do
    case socket.assigns do
      %{context: %Sanctum.Context{} = ctx} -> CyfrWeb.ContextGuard.check(ctx)
      _ -> {:error, :no_context}
    end
  end

  defp read_refusal(:no_athanor), do: :missing_tenant
  defp read_refusal(:database_error), do: {:unavailable, "Storage"}
  defp read_refusal(reason), do: reason

  # The first row of each request on the page: the one its expansion
  # renders under, so a chain's calls expand once.
  defp leaders(decisions) do
    decisions
    |> Enum.uniq_by(& &1.request_id)
    |> MapSet.new(& &1.call_id)
  end

  # A request's correlation: its decisions, the call rows that
  # project them (a call's input and output), the executions it started
  # and its policy logs. The decisions are the tree's spine, so a store
  # that cannot answer them is the expansion's refusal; the other legs are
  # joined best-effort, and one that could not be read is `unread`, said
  # beside the rest and never taken for an empty one.
  defp correlate(socket, request_id) do
    with {:ok, ctx} <- reader(socket),
         {:ok, decisions} <- Sanctum.Decisions.correlate(ctx, request_id) do
      scope = [request_id: request_id, limit: 100]

      calls = Sanctum.CallLog.list(ctx, scope)
      runs = Opus.list_by_request(ctx, request_id, 100)
      policy = Sanctum.PolicyLog.list(ctx, scope)
      not_kept = Sanctum.CallLog.not_kept(Sanctum.Context.actor(ctx), request_id: request_id)

      {:ok,
       %{
         request_id: request_id,
         decisions: Enum.map(decisions, &Map.from_struct/1),
         call_logs: leg(calls),
         executions: leg(runs),
         policy_logs: leg(policy),
         not_kept: leg(not_kept),
         unread: Enum.any?([calls, not_kept, runs, policy], &match?({:error, _reason}, &1))
       }}
    end
  end

  defp leg({:ok, rows}) when is_list(rows), do: rows
  defp leg({:error, _reason}), do: []

  # Fan-out count per request_id: how many executions share this request's
  # id? One GROUP BY, scoped to the current page's requests.
  defp build_fan_outs(ctx, decisions) do
    ids =
      decisions
      |> Enum.map(& &1.request_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case ids != [] && Opus.count_by_request(ctx, ids) do
      {:ok, counts} -> counts
      _ -> %{}
    end
  end

  defp schedule_refresh(socket) do
    if socket.assigns.refresh_pending do
      {:noreply, socket}
    else
      Process.send_after(self(), :do_refresh, 250)
      {:noreply, assign(socket, :refresh_pending, true)}
    end
  end

  defp normalize_filter(nil), do: nil
  defp normalize_filter(""), do: nil
  defp normalize_filter(value), do: value

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  # The decision filter: an admission, or `failed`, admitted work that
  # ended in a failure. A name outside the vocabulary filters nothing.
  defp decided("failed"),
    do: [admission: :admitted, completion: :failed, except_class: Bus.Execution.no_failure()]

  defp decided(name) when is_binary(name) do
    case Enum.find(Prima.Decision.admissions(), &(Atom.to_string(&1) == name)) do
      nil -> []
      admission -> [admission: admission]
    end
  end

  defp decided(_name), do: []

  # The page's calls that started a run which answered its reagent's
  # error case.
  defp answered_err(ctx, decisions) do
    ids = for %{call_id: id, admission: :admitted} <- decisions, do: id

    case ids != [] && Opus.answered_err(ctx, ids) do
      {:ok, answered} -> answered
      _ -> MapSet.new()
    end
  end

  # Build a shareable /activities URL from current filter assigns. Filters that
  # are nil/empty are omitted so the canonical "all" URL stays clean.
  defp filters_path(socket) do
    params =
      [
        {"source", socket.assigns.source_filter},
        {"admission", socket.assigns.admission_filter},
        {"time", socket.assigns.time_filter},
        {"q", socket.assigns.search},
        {"all", if(socket.assigns.everything, do: "1")}
      ]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    case params do
      [] ->
        PrismWeb.Focus.path(socket.assigns.athanor_route, "/activities")

      p ->
        # `URI.encode_query/1`, not interpolation: a list of tuples has no
        # String.Chars implementation, so `"?#{p}"` raised and took the
        # LiveView down on every filter that was not "all".
        PrismWeb.Focus.path(
          socket.assigns.athanor_route,
          "/activities?" <> URI.encode_query(p)
        )
    end
  end

  defp since("1h"), do: DateTime.add(DateTime.utc_now(), -3600, :second)
  defp since("24h"), do: DateTime.add(DateTime.utc_now(), -86_400, :second)
  defp since("7d"), do: DateTime.add(DateTime.utc_now(), -7 * 86_400, :second)
  defp since(_), do: nil

  defp operation_label(%{tool: tool, action: action})
       when tool not in [nil, ""] and action not in [nil, ""],
       do: "#{tool}.#{action}"

  defp operation_label(%{tool: tool}) when tool not in [nil, ""], do: tool
  defp operation_label(_decision), do: "-"

  defp plane_label(:in_chain), do: "in-chain"
  defp plane_label(plane), do: to_string(plane || "-")

  # The admission's indicator: green for an admission, red for a refusal,
  # whose class stands beside it.
  defp admission_status(%{admission: :admitted}), do: "ok"
  defp admission_status(_decision), do: "failed"

  defp admission_label(%{admission: :refused, refusal_class: class}) when not is_nil(class),
    do: "refused: #{class}"

  defp admission_label(decision), do: to_string(decision.admission)

  # How the admitted work ended. No completion is an unknown outcome — in
  # flight, or never recorded — never a success; a refusal ran nothing.
  defp completion_status(%{completion: :succeeded}), do: "success"
  defp completion_status(%{completion: :failed}), do: "failed"
  defp completion_status(%{completion: :cancelled}), do: "cancelled"
  defp completion_status(%{completion: :uncertain}), do: "degraded"
  defp completion_status(_decision), do: "unknown"

  # What an admitted call came to for the person, as `{status, words}`,
  # where its technical outcome does not say it: a run it started answered
  # its reagent's error case, or the work ended without a failure. A change
  # that waits for the person's confirmation ends in the class of a run's
  # stop at a question, and no question was asked: it is told from one by
  # its operation, which declares the words of its confirmation
  # (`Sanctum.Catalog.words/1`) as none that starts a run does. Nil
  # otherwise.
  defp outcome(%{admission: :admitted, call_id: id, completion_class: class} = call, answered) do
    no_failure = Bus.Execution.no_failure(class)

    cond do
      MapSet.member?(answered, id) ->
        {"failed", "ended with an error"}

      class == :confirmation_required and Sanctum.Catalog.words(operation_label(call)) != nil ->
        {"degraded", "Asked you to confirm"}

      no_failure ->
        {"degraded", no_failure}

      true ->
        nil
    end
  end

  defp outcome(_decision, _answered), do: nil

  defp completion_label(%{admission: :refused}), do: "—"
  defp completion_label(%{completion: nil}), do: "unknown"

  defp completion_label(%{completion: completion, completion_class: class})
       when not is_nil(class),
       do: "#{completion}: #{class}"

  defp completion_label(%{completion: completion}), do: to_string(completion)

  # Indent the Reference cell in the inline execution tree by depth. Inline
  # style so depth can grow arbitrarily without a fixed Tailwind class for
  # each level. Mirrors the pattern in ExecutionsLive.
  defp depth_padding(depth), do: "padding-left: #{depth * 1.25}rem"

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div id="activities-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header
        title="Activities"
        explain="What you, Aqua, your tinctures, schedules and keys asked of CYFR, newest first."
      >
        <:actions>
          <span class="flex items-center gap-1.5 text-label text-status-success">
            <span class="h-2 w-2 rounded-full bg-status-success animate-pulse" /> Live
          </span>
          <.button size="sm" variant="secondary" phx-click="refresh">Refresh</.button>
        </:actions>
      </.page_header>

      <!-- Filters -->
      <div class="flex items-center gap-3 flex-wrap">
        <form id="activities-filter" phx-change="filter" class="flex flex-wrap gap-3">
          <select
            name="source"
            aria-label="Source"
            class={field_class()}
          >
            <option value="" selected={is_nil(@source_filter)}>All Sources</option>
            <option value="tincture" selected={@source_filter == "tincture"}>Tinctures</option>
            <option value="schedule" selected={@source_filter == "schedule"}>Cron</option>
            <option value="webhook" selected={@source_filter == "webhook"}>Webhooks</option>
            <option value="execution" selected={@source_filter == "execution"}>
              Execution
            </option>
          </select>
          <select
            name="admission"
            aria-label="Decision"
            class={field_class()}
          >
            <option value="" selected={is_nil(@admission_filter)}>All Decisions</option>
            <option value="admitted" selected={@admission_filter == "admitted"}>admitted</option>
            <option value="refused" selected={@admission_filter == "refused"}>refused</option>
            <option value="failed" selected={@admission_filter == "failed"}>failed</option>
          </select>
          <input
            type="search"
            name="q"
            value={@search}
            placeholder="Search"
            aria-label="Search activity"
            phx-debounce="300"
            maxlength="100"
            class={field_class()}
          />
          <label class="flex items-center gap-2 text-note text-text-secondary">
            <input type="hidden" name="all" value="0" />
            <input
              type="checkbox"
              name="all"
              value="1"
              checked={@everything}
              class="rounded-md border-border-control bg-surface-overlay"
            /> Show the app's own calls
          </label>
        </form>
        <div class="flex gap-1">
          <.filter_pill
            :for={preset <- [{"1h", "1h"}, {"24h", "24h"}, {"7d", "7d"}, {"All", ""}]}
            label={elem(preset, 0)}
            active={(@time_filter || "") == elem(preset, 1)}
            active_class="bg-surface-overlay text-text-primary underline"
            phx-click="time_filter"
            phx-value-time={elem(preset, 1)}
          />
        </div>
      </div>

      <.live_loading :if={@loading} message="Loading activity…" />
      <.live_error :if={!@loading && @error} message={@error} />
      <%!-- A request shown off the list (`#activity-focus`) is activity:
           the list says nothing of being empty above it. --%>
      <.live_empty
        :if={!@loading && !@error && @decisions == [] && is_nil(@expanded_id)}
        message="No activity yet."
      />

      <% listed? = Enum.any?(@decisions, &(&1.request_id == @expanded_id)) %>
      <div
        :if={!@loading && @expanded_id && (@expanded_id == @linked_id || !listed?)}
        id="activity-focus"
        class="rounded-lg border border-border-default bg-surface-raised px-4 py-4"
      >
        <div class="flex items-center justify-between mb-3">
          <span class="text-label text-text-muted" data-test="activity-focus-why">
            {if !listed?, do: focus_why(@expanded_tree, length(@decisions))}
          </span>
          <button
            type="button"
            phx-click="toggle_expand"
            phx-value-id={@expanded_id}
            class="text-label text-text-secondary hover:text-text-primary"
          >
            Close
          </button>
        </div>
        <.live_loading :if={@expanded_loading} message="Correlating…" />
        <%!-- The request's newest decision heads it, as its row would: correlate reads oldest first. --%>
        <.expanded_tree
          :if={!@expanded_loading && recorded?(@expanded_tree)}
          tree={@expanded_tree}
          decision={List.last(@expanded_tree.decisions)}
        />
        <.live_empty
          :if={!@expanded_loading && !recorded?(@expanded_tree)}
          message={
            if @expanded_tree && !@expanded_tree.unread,
              do: "Nothing is recorded of this request.",
              else: "This request could not be read. Try Refresh."
          }
        />
      </div>

      <div
        :if={!@loading && !@error && @decisions != []}
        class="overflow-hidden rounded-lg border border-border-default bg-surface-raised"
      >
        <%!-- A table while the page (its main, a size container) holds its
              columns, each as wide as its longest word: Operation takes the
              rest. Narrower, each row stacks: when and the operation, then
              how it was decided and how it ended; Plane, Execs and Request
              ID are the row's detail's to say. A name wraps after its marks
              (`machine_name/1`), so no word is cut in two and no row runs
              past the card. A day of another year takes one line from
              55rem up, two below it; stacked, one too long to stand beside
              the operation, as some languages write it, stands above it. --%>
        <table class="block w-full @min-[52rem]:table @min-[52rem]:table-fixed">
          <thead class="sr-only border-b border-border-default bg-surface-raised @min-[52rem]:not-sr-only @min-[52rem]:table-header-group">
            <tr>
              <th class="w-[4.5rem] @min-[55rem]:w-[7rem] px-3 py-2 text-left text-label font-medium text-text-muted">
                When
              </th>
              <th class="px-3 py-2 text-left text-label font-medium text-text-muted">
                Operation
              </th>
              <th class="w-[5.5rem] px-3 py-2 text-left text-label font-medium text-text-muted">
                Plane
              </th>
              <th class="w-[9.5rem] px-3 py-2 text-left text-label font-medium text-text-muted">
                Admission
              </th>
              <th class="w-[9.5rem] px-3 py-2 text-left text-label font-medium text-text-muted">
                Completion
              </th>
              <th class="w-[4.5rem] px-3 py-2 text-left text-label font-medium text-text-muted">
                Execs
              </th>
              <th class="w-[9.5rem] px-3 py-2 text-left text-label font-medium text-text-muted">
                Request ID
              </th>
            </tr>
          </thead>
          <tbody class="block @min-[52rem]:table-row-group">
            <%= for decision <- @decisions do %>
              <% id = decision.request_id || "-" %>
              <% fan_out = Map.get(@fan_outs, id, 0) %>
              <% at = Prima.Time.iso8601(decision.inserted_at) %>
              <% outcome = outcome(decision, @answered_err) %>
              <tr
                phx-click="toggle_expand"
                phx-value-id={id}
                data-call-id={decision.call_id}
                class={[
                  "flex flex-wrap items-baseline gap-x-4 gap-y-1 border-t border-border-default px-4 py-3 cursor-pointer transition-colors @min-[52rem]:table-row",
                  if(@expanded_id == id, do: "bg-surface-overlay", else: "hover:bg-surface-overlay")
                ]}
              >
                <td class="min-w-[5.5rem] whitespace-nowrap text-label text-text-secondary @min-[52rem]:table-cell @min-[52rem]:min-w-0 @min-[52rem]:whitespace-normal @min-[52rem]:px-3 @min-[52rem]:py-2">
                  <.ago at={at} day />
                </td>
                <td
                  class="min-w-0 basis-[calc(100%-6.5rem)] break-words font-mono text-label text-text-secondary @min-[52rem]:table-cell @min-[52rem]:px-3 @min-[52rem]:py-2"
                  title={operation_label(decision)}
                >
                  <.row_open
                    phx-click="toggle_expand"
                    phx-value-id={id}
                    expanded={@expanded_id == id}
                  >
                    <.machine_name text={operation_label(decision)} />
                  </.row_open>
                </td>
                <td class="hidden px-3 py-2 text-label text-text-secondary @min-[52rem]:table-cell">
                  {plane_label(decision.plane)}
                </td>
                <td
                  class="min-w-0 text-note @min-[52rem]:table-cell @min-[52rem]:px-3 @min-[52rem]:py-2"
                  title={decision.reason}
                >
                  <.decision_state status={admission_status(decision)}>
                    <.machine_name text={admission_label(decision)} />
                  </.decision_state>
                  <span
                    :if={decision.admission == :refused and decision.reason not in [nil, ""]}
                    class="block break-words text-label text-text-secondary @min-[52rem]:truncate"
                    data-test="refusal-reason"
                  >
                    {decision.reason}
                  </span>
                </td>
                <td class="min-w-0 text-note @min-[52rem]:table-cell @min-[52rem]:px-3 @min-[52rem]:py-2">
                  <span
                    :if={decision.admission == :refused}
                    class="hidden text-text-muted @min-[52rem]:inline"
                  >
                    —
                  </span>
                  <.decision_state
                    :if={outcome}
                    status={elem(outcome, 0)}
                    data-test="activity-outcome"
                  >
                    {elem(outcome, 1)}
                  </.decision_state>
                  <span :if={outcome} class="block text-label text-text-muted">
                    <.machine_name text={completion_label(decision)} />
                  </span>
                  <.decision_state
                    :if={decision.admission != :refused and !outcome}
                    status={completion_status(decision)}
                  >
                    <.machine_name text={completion_label(decision)} />
                  </.decision_state>
                </td>
                <td class="hidden px-3 py-2 text-note text-text-secondary @min-[52rem]:table-cell">
                  <span :if={fan_out > 0} class="inline-flex items-center gap-1">
                    <span class="font-mono">{fan_out}</span>
                    <span class="text-label">↳</span>
                  </span>
                  <span :if={fan_out == 0} class="text-text-muted">—</span>
                </td>
                <td class="hidden whitespace-nowrap px-3 py-2 font-mono text-label text-text-primary @min-[52rem]:table-cell">
                  <span title={id}>{truncate(id, 14)}</span>
                </td>
              </tr>

              <tr
                :if={
                  @expanded_id == id and @linked_id != id and
                    MapSet.member?(@leaders, decision.call_id)
                }
                class="block border-t border-border-default bg-surface-raised @min-[52rem]:table-row"
              >
                <td colspan="7" class="block px-4 py-4 @min-[52rem]:table-cell">
                  <.live_loading :if={@expanded_loading} message="Correlating…" />

                  <div :if={!@expanded_loading && @expanded_tree} class="space-y-4">
                    <.expanded_tree tree={@expanded_tree} decision={decision} />
                  </div>

                  <.live_empty
                    :if={!@expanded_loading && !@expanded_tree}
                    message="No correlation data."
                  />
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <div :if={!@loading && !@error && @more} class="flex justify-center">
        <.button size="sm" variant="secondary" phx-click="older" phx-disable-with="Loading older…">
          Load older
        </.button>
      </div>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end

  # One state cell: the indicator's colour for `status`, the words given.
  attr :status, :string, required: true
  attr :rest, :global
  slot :inner_block, required: true

  defp decision_state(assigns) do
    ~H"""
    <span class="inline-flex max-w-full items-center gap-2" data-status={@status} {@rest}>
      <span class={["h-2 w-2 rounded-full shrink-0", state_dot(@status)]} />
      <span class="min-w-0 break-words text-label text-text-secondary">
        {render_slot(@inner_block)}
      </span>
    </span>
    """
  end

  defp state_dot("ok"), do: "bg-status-success"
  defp state_dot("success"), do: "bg-status-success"
  defp state_dot("failed"), do: "bg-status-error"
  defp state_dot("cancelled"), do: "bg-status-warning"
  defp state_dot("degraded"), do: "bg-status-warning"
  defp state_dot(_unknown), do: "bg-text-muted"

  # ----------------------------------------------------------------------------
  # Expanded tree component — the request's decisions, the call's own row
  # in the call log, the execution tree and the policy logs.
  # ----------------------------------------------------------------------------

  attr :tree, :map, required: true
  attr :decision, :map, default: nil, doc: "nil for a request no call was decided for"

  defp expanded_tree(assigns) do
    # The call's own row in the call log carries its input and output; a
    # refusal before any caller was established has none.
    call_id = assigns.decision && assigns.decision.call_id

    log =
      Enum.find(Map.get(assigns.tree, :call_logs, []), &(call_id && f(&1, :id) == call_id)) || %{}

    has_input = f(log, :input) not in [nil, "", %{}]
    has_output = f(log, :output) not in [nil, "", %{}]
    has_error = f(log, :error) not in [nil, ""]
    show_error = has_error and not has_output
    has_right = has_output or show_error

    assigns =
      assigns
      |> assign(:log, log)
      |> assign(:not_kept, Map.new(assigns.tree.not_kept, &{&1.call_id, &1.why}))
      |> assign(:has_input, has_input)
      |> assign(:has_output, has_output)
      |> assign(:show_error, show_error)
      |> assign(:has_right, has_right)
      |> assign(:err, PrismWeb.Answer.err_words(f(log, :output)))

    ~H"""
    <div class="space-y-4">
      <!-- Top metadata: 4 cells with copy buttons on IDs -->
      <dl class="grid grid-cols-2 md:grid-cols-4 gap-3 text-note">
        <div class="min-w-0">
          <dt class="text-label text-text-muted">Request ID</dt>
          <dd class="text-text-primary mt-0.5 font-mono text-label flex items-center gap-1.5">
            <span class="min-w-0 break-words">
              <.machine_name text={@tree.request_id || "—"} />
            </span>
            <button
              :if={@tree.request_id}
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: @tree.request_id})}
              class="text-text-muted hover:text-text-secondary shrink-0"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </dd>
        </div>
        <div :if={@decision} class="min-w-0">
          <dt class="text-label text-text-muted">Call ID</dt>
          <dd class="text-text-primary mt-0.5 font-mono text-label flex items-center gap-1.5">
            <span class="min-w-0 break-words"><.machine_name text={@decision.call_id} /></span>
            <button
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: @decision.call_id})}
              class="text-text-muted hover:text-text-secondary shrink-0"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </dd>
        </div>
        <div :if={@log != %{}} class="min-w-0">
          <dt class="text-label text-text-muted">Routed To</dt>
          <dd class="text-text-primary mt-0.5 font-mono text-label truncate">
            {f(@log, :routed_to) || "—"}
          </dd>
        </div>
        <div :if={@decision} class="min-w-0">
          <dt class="text-label text-text-muted">When</dt>
          <dd class="text-text-primary mt-0.5 text-label break-words">
            <.local_time at={Prima.Time.iso8601(@decision.inserted_at)} /><span :if={
              !@decision.inserted_at
            }>—</span>
          </dd>
        </div>
      </dl>

      <p :if={@err} class="text-note text-status-error" data-test="activity-err">
        Ended with an error: {@err}
      </p>

      <p :if={@tree.unread} class="text-label text-status-warning" data-test="activity-unread">
        Part of this request could not be read. Try Refresh.
      </p>

      <p :if={@decision && @decision.reason} class="text-label text-text-secondary">
        <span class="text-text-muted">Reason</span>
        <span class="ml-2">{@decision.reason}</span>
      </p>

      <!-- The request's decisions: every call of its chain -->
      <section :if={Map.get(@tree, :decisions) not in [nil, []]}>
        <h4 class="text-label font-medium text-text-muted mb-2">
          Decisions ({length(@tree.decisions)})
        </h4>
        <div class="rounded-lg border border-border-default bg-surface-raised overflow-hidden">
          <%= for call <- @tree.decisions do %>
            <div
              class="flex flex-wrap items-center gap-x-3 gap-y-1 px-4 py-1.5 text-note border-t border-border-default first:border-t-0"
              data-decision={call.call_id}
            >
              <.decision_state status={admission_status(call)}>
                {admission_label(call)}
              </.decision_state>
              <span class="min-w-[8rem] flex-1 break-words font-mono text-label text-text-secondary">
                <.machine_name text={operation_label(call)} />
              </span>
              <span class="text-text-muted text-label">
                <.local_time at={call.inserted_at} data-test="decision-at" />
              </span>
              <span class="text-text-muted text-label whitespace-nowrap">{plane_label(call.plane)}</span>
              <span class="text-text-muted text-label">{completion_label(call)}</span>
              <span class="min-w-0 break-words font-mono text-label text-text-muted">
                <.machine_name text={call.call_id} />
              </span>
              <p
                :if={why = @not_kept[call.call_id]}
                class="basis-full text-text-secondary"
                data-test="activity-not-kept"
              >
                {why}
              </p>
            </div>
          <% end %>
        </div>
      </section>

      <!-- Execution tree — same visual idiom as the /executions main table -->
      <section :if={Map.get(@tree, :executions) not in [nil, []]}>
        <h4 class="text-label font-medium text-text-muted mb-2">
          Executions ({length(@tree.executions)})
        </h4>
        <div class="rounded-lg border border-border-default bg-surface-raised overflow-hidden">
          <%= for {exec, depth} <- annotated_executions(@tree.executions) do %>
            <div class="flex flex-wrap items-center gap-x-3 gap-y-1 px-4 py-1.5 text-note border-t border-border-default first:border-t-0">
              <div
                class="flex min-w-[12rem] flex-1 flex-wrap items-center gap-x-2"
                style={depth_padding(depth)}
              >
                <span :if={depth > 0} class="text-text-muted shrink-0">↳</span>
                <span class="min-w-0 break-words font-mono text-label text-text-secondary">
                  <.machine_name text={format_ref(f(exec, :reference))} />
                </span>
                <span
                  :if={f(exec, :function)}
                  class="min-w-0 break-words font-mono text-label text-text-muted"
                  data-test="execution-function"
                >
                  <.machine_name text={f(exec, :function)} />
                </span>
              </div>
              <span
                :if={words = Bus.Execution.no_failure(f(exec, :error_class))}
                class="text-label text-status-warning"
                data-test="run-outcome"
              >
                {words}
              </span>
              <.status_indicator status={to_string(f(exec, :status) || "unknown")} />
              <span class="text-text-muted text-label whitespace-nowrap">
                {format_duration(f(exec, :duration_ms))}
              </span>
              <span class="min-w-0 break-words font-mono text-label text-text-muted">
                <.machine_name text={f(exec, :id) || "-"} />
              </span>
            </div>
          <% end %>
        </div>
      </section>

      <!-- Policy decisions -->
      <section :if={Map.get(@tree, :policy_logs) not in [nil, []]}>
        <h4 class="text-label font-medium text-text-muted mb-2">
          Policy decisions ({length(@tree.policy_logs)})
        </h4>
        <div class="rounded-lg border border-border-default bg-surface-raised overflow-hidden">
          <%= for plog <- @tree.policy_logs do %>
            <div class="flex flex-wrap items-center gap-x-3 gap-y-1 px-4 py-1.5 text-note border-t border-border-default first:border-t-0">
              <.status_indicator status={policy_decision_status(f(plog, :decision))} />
              <span class="text-text-secondary font-mono text-label">{f(plog, :event_type) || "-"}</span>
              <span class="min-w-0 break-words text-label text-text-muted">
                <.machine_name text={f(plog, :entry_ref) || ""} />
              </span>
              <span
                :if={f(plog, :decision_reason)}
                class="min-w-0 break-words text-label text-text-muted italic"
              >
                {f(plog, :decision_reason)}
              </span>
            </div>
          <% end %>
        </div>
      </section>

      <!-- Input + Output/Error side-by-side -->
      <div :if={@has_input or @has_right} class="grid grid-cols-1 gap-4 md:grid-cols-2">
        <section :if={@has_input} class={if !@has_right, do: "md:col-span-2", else: ""}>
          <div class="flex items-center justify-between mb-1">
            <h4 class="text-label font-medium text-text-secondary">Input</h4>
            <button
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: format_input(f(@log, :input))})}
              class="text-text-muted hover:text-text-secondary"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </div>
          <pre class="text-label text-text-secondary bg-surface-base rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code data-test="call-input">{format_input(f(@log, :input))}</code></pre>
        </section>
        <section :if={@has_output} class={if !@has_input, do: "md:col-span-2", else: ""}>
          <div class="flex items-center justify-between mb-1">
            <h4 class="text-label font-medium text-text-secondary">Output</h4>
            <button
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: format_json(f(@log, :output))})}
              class="text-text-muted hover:text-text-secondary"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </div>
          <pre class="text-label text-text-secondary bg-surface-base rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code>{format_json(f(@log, :output))}</code></pre>
        </section>
        <section :if={@show_error} class={if !@has_input, do: "md:col-span-2", else: ""}>
          <div class="flex items-center justify-between mb-1">
            <h4 class="text-label font-medium text-status-error">Error</h4>
            <button
              phx-click={JS.dispatch("phx:clipboard", detail: %{text: to_string(f(@log, :error))})}
              class="text-text-muted hover:text-text-secondary"
              title="Copy"
            >
              <.icon name="clipboard" class="h-3.5 w-3.5" />
            </button>
          </div>
          <pre class="text-label text-status-error bg-error-surface rounded-md p-3 overflow-auto max-h-48 whitespace-pre-wrap break-words"><code>{f(@log, :error)}</code></pre>
        </section>
      </div>
    </div>
    """
  end

  # Order executions parent-first and annotate depth in a single traversal.
  defp annotated_executions(executions) do
    by_parent = Enum.group_by(executions, fn e -> f(e, :parent_execution_id) end)
    exec_ids = MapSet.new(Enum.map(executions, &f(&1, :id)))

    real_roots = Map.get(by_parent, nil, [])

    orphan_roots =
      by_parent
      |> Map.delete(nil)
      |> Enum.flat_map(fn {parent_id, children} ->
        if parent_id && MapSet.member?(exec_ids, parent_id), do: [], else: children
      end)

    roots = real_roots ++ orphan_roots

    Enum.flat_map(roots, fn root -> walk_with_depth(root, by_parent, 0) end)
  end

  defp walk_with_depth(exec, by_parent, depth) do
    children = Map.get(by_parent, f(exec, :id), [])
    [{exec, depth} | Enum.flat_map(children, &walk_with_depth(&1, by_parent, depth + 1))]
  end

  # What is recorded of a request shown off the list.
  defp recorded?(nil), do: false

  defp recorded?(%{
         decisions: decisions,
         call_logs: calls,
         executions: runs,
         policy_logs: policy
       }),
       do: Enum.any?([decisions, calls, runs, policy], &(&1 != []))

  # Why a focused request has no row in the list: it is older than the
  # rows shown or left out by a filter, or it holds no decision.
  defp focus_why(%{decisions: []} = tree, _shown) do
    if recorded?(tree),
      do:
        "This request has no row in the list: CYFR started it for one of its own pages, " <>
          "or its call is no longer kept.",
      else: nil
  end

  defp focus_why(_tree, shown),
    do: "This request's row is not among the #{shown} newest shown."

  defp policy_decision_status("allowed"), do: "ok"
  defp policy_decision_status("denied"), do: "failed"
  defp policy_decision_status(_), do: "pending"
end
