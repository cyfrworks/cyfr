# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TopbarLive do
  @moduledoc """
  The chrome — a nested LiveView mounted via `live_render` in the app
  layout, remounted with every page: the brand (back to the canvas the
  desktop shows, at its thread's address: `PrismWeb.ShellLive`'s
  `show_canvas`),
  the link to the person's Aqua page, the Settings button (the window of
  icons, `PrismWeb.SettingsLive`), a search icon for the palette,
  the person, that they administer this CYFR, with the way to its setup
  page, until they close it, the list of tinctures shared with the person
  (`Sanctum.Shares.offered/1`, read again as a share or a seat of theirs
  changes), whose press opens the visit on the desktop (`open_visit`), how
  many passkeys wait to be added to their account
  (`PrismWeb.WaitingPasskeys`; while Settings covers the bar, said in
  Settings' own header, `#settings-notices`, instead), how many files
  people have offered the person and wait for their answer (`file.offers`,
  read again whenever their own topic, `Cyfr.Bus.file_offers/1`, says one
  moved), how many of the person's confirmations, reagents' questions and
  frames' requests wait for their answer, and — for a platform admin — how
  many door requests wait.

  What waits for the person's answer is counted from attention's one list,
  the person's `attention.changes` (`Cyfr.Providers.Attention`), opened
  through the gate (`Sanctum.Gate.open_stream/3`) and opened again at its
  grant's deadline: the items the system layer presents, whose
  destination is a `ref`, read again whenever the stream says an item
  moved and at each press, since a record that expires is told only when
  its asker repeats; it hides at none. A card put away waits
  there (`PrismWeb.SystemLayer`): the count's press dispatches
  `cyfr:bring-back` in the page, which every system layer's hook on it
  hears, so each layer draws again what it put away and still waits. The
  system draws the count and the card; no frame is told of either. A
  frame's request waits in the shell of the tab whose frame asked: it is
  counted here, this tab's press does not bring it, and it ends when
  decided there or at its expiry.

  In `dev` it also carries the live indicators, each a small icon/badge
  with a click-to-expand popover:

  | Indicator   | Source                 | Subscribes              |
  |-------------|------------------------|-------------------------|
  | Health      | system.status          | (loaded on mount)       |
  | Activity    | call_log.list          | bus:requests + tinctures + schedule_runs + feed_runs |
  | Executions  | execution.list         | bus:executions        |
  | Rate        | call_log.stats         | bus:requests          |
  | Schedules   | schedule.list          | bus:schedule_runs     |
  | Builds      | telemetry-only         | bus:builds            |
  | Tinctures   | telemetry-only         | bus:tinctures         |
  | User        | the session            |                         |

  Builds and Tinctures hide entirely when there's nothing to show,
  so the bar stays compact in normal operation. `lite` shows none of them.
  Schedules is the soonest three active schedules of all, as
  `schedule.list` orders them (`order: next_run`). An indicator whose list
  the tool refused says it could not be read, never that nothing runs, until
  a read answers.
  """

  use PrismWeb, :live_view

  alias Cyfr.Bus
  alias Cyfr.Bus.Notify
  alias PrismWeb.WaitingPasskeys

  @recent_requests_limit 5
  @recent_tincture_limit 5
  @max_in_flight_builds 5
  @running_executions_limit 20

  # The stream of what waits for the person, whose items the system layer
  # presents are counted on the bar.
  @answers "attention.changes"

  # The indicator refresh window and drain order; see `refresh/2`.
  @refresh_window_ms 250
  @refresh_order [:requests, :executions, :log_stats, :schedules]

  on_mount {CyfrWeb.ContextGuard, :protected}

  # `CyfrWeb.ContextGuard` established the session, focused on the page's
  # athanor, and subscribed this bar to the person's standing; a session
  # the guard refuses never reaches here.
  @impl true
  def mount(_params, session, socket) do
    ctx = socket.assigns.context
    ui_mode = Prism.Mode.mode(session["ui_mode"], ctx)

    if connected?(socket) do
      if ctx.platform_admin,
        do: Bus.subscribe_global(ctx.instance, Bus.platform_notify())

      if is_binary(ctx.user_id),
        do: Bus.subscribe_global(ctx.instance, Bus.file_offers(ctx.user_id))

      if is_binary(ctx.user_id),
        do: Bus.subscribe_global(ctx.instance, Bus.shared_threads(ctx.user_id))

      Bus.subscribe_global(ctx.instance, Bus.shares())

      WaitingPasskeys.subscribe(ctx)

      if ui_mode == "dev", do: subscribe_indicators(ctx)
      send(self(), :load_topbar)
    end

    # Named as people are named (`Sanctum.Tenancy.Users.public_name/2`),
    # never by their id.
    person =
      if connected?(socket), do: Sanctum.Tenancy.Users.public_name(ctx.instance, ctx.user_id)

    # Use cheap defaults for the disconnected render. Defer database reads,
    # cache writes and tool calls to the connected mount.
    {:ok,
     socket
     |> assign(:personal_namespace_slug, ctx.namespace)
     |> assign(:person, person)
     |> assign(:authenticated, true)
     |> assign(:ui_mode, ui_mode)
     |> assign(:athanor_route, PrismWeb.Focus.route_of(ctx))
     |> assign(:platform_requests, 0)
     |> assign(:administers, false)
     |> assign(:offers_waiting, 0)
     |> assign(:shared_tinctures, [])
     |> assign(:passkeys_waiting, 0)
     |> assign(:settings, session["settings"] == true)
     |> assign(:answers_waiting, 0)
     |> assign(:hearing, nil)
     |> assign(:open_popover, nil)
     |> assign(:system_status, nil)
     |> assign(:running_requests, [])
     |> assign(:running_executions, [])
     |> assign(:log_stats, %{total: 0, errors: 0, avg_duration_ms: 0, error_rate: 0.0})
     |> assign(:upcoming_schedules, [])
     |> assign(:unread, MapSet.new())
     |> assign(:in_flight_builds, [])
     |> assign(:recent_tinctures, [])
     |> assign(:refresh_pending, MapSet.new()), layout: false}
  end

  # The live indicators are dev's: their fan-in is subscribed only there.
  defp subscribe_indicators(ctx) do
    actor = Sanctum.Context.actor(ctx)

    for topic <- [
          Bus.requests(actor),
          Bus.executions(actor),
          Bus.schedules(actor),
          Bus.schedule_runs(actor),
          Bus.feed_runs(actor),
          Bus.builds(actor),
          Bus.tinctures(actor)
        ] do
      Bus.subscribe(actor, topic)
    end
  end

  # How many people wait at the door — an operator's number, nobody else's.
  # The chip is a cue to Settings' People; a read that fails keeps it, saying the
  # requests could not be read, so a pending request never vanishes.
  defp platform_requests(%{platform_admin: true, instance: instance}) do
    case Sanctum.Door.Store.requests(instance) do
      {:ok, requests} -> length(requests)
      {:error, :unavailable} -> :unread
    end
  end

  defp platform_requests(_ctx), do: 0

  # Whether the bar tells an administrator that they are one: until they
  # close it here (`users.prefs`' `admin_setup_closed`). It is told to each
  # of them, since nothing records who was first.
  defp administers?(%{platform_admin: true, user_id: user_id} = ctx) when is_binary(user_id) do
    case Sanctum.Tenancy.Users.get(ctx.instance, user_id) do
      {:ok, user} -> Sanctum.Tenancy.Users.prefs(user)["admin_setup_closed"] != true
      _unread -> false
    end
  end

  defp administers?(_ctx), do: false

  # How many passkeys browsers offered wait for a device of the person's. A
  # read that fails shows none: the Devices page says it failed.
  defp load_passkeys_waiting(socket) do
    case WaitingPasskeys.read(socket.assigns.context) do
      {:ok, waiting} -> assign(socket, :passkeys_waiting, length(waiting))
      {:error, _unread} -> assign(socket, :passkeys_waiting, 0)
    end
  end

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("toggle_popover", %{"name" => name}, socket) do
    next = if socket.assigns.open_popover == name, do: nil, else: name
    {:noreply, assign(socket, :open_popover, next)}
  end

  # The count's press: what waits is read again as the cards come back.
  def handle_event("count_answers", _params, socket),
    do: {:noreply, load_answers_waiting(socket)}

  def handle_event("administers_close", _params, %{assigns: %{context: ctx}} = socket) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{"admin_setup_closed" => true}) do
      {:noreply, assign(socket, :administers, false)}
    else
      _unwritten -> {:noreply, put_flash(socket, :error, "Couldn't save that just now.")}
    end
  end

  def handle_event("close_popover", _params, socket) do
    {:noreply, assign(socket, :open_popover, nil)}
  end

  # ============================================================================
  # PubSub fan-in
  # ============================================================================

  @impl true
  def handle_info(:load_topbar, socket) do
    ctx = socket.assigns.context

    socket =
      socket
      |> assign(:platform_requests, platform_requests(ctx))
      |> assign(:administers, administers?(ctx))
      |> load_passkeys_waiting()
      |> load_offers_waiting()
      |> load_shared()
      |> hear_answers()
      |> load_initial_state()

    {:noreply, socket}
  end

  @impl true
  def handle_info(%Bus.Request{}, socket) do
    {:noreply, refresh(socket, [:requests, :log_stats])}
  end

  def handle_info(%Bus.Tinctures{kind: :invoke_started} = invoked, socket) do
    {:noreply, socket |> add_recent_tincture(invoked, :started) |> refresh([:requests])}
  end

  def handle_info(%Bus.Tinctures{kind: :invoke_stopped} = invoked, socket) do
    {:noreply, socket |> add_recent_tincture(invoked, :stopped) |> refresh([:requests])}
  end

  def handle_info(%Bus.Tinctures{}, socket), do: {:noreply, socket}

  def handle_info(%Bus.Execution{}, socket) do
    {:noreply, refresh(socket, [:executions])}
  end

  def handle_info(%Bus.ScheduleRun{kind: :fired}, socket) do
    {:noreply, refresh(socket, [:schedules, :requests])}
  end

  def handle_info(%Bus.ScheduleRun{}, socket), do: {:noreply, socket}

  # The store's announcement of a schedule made, changed or removed: the
  # next one is read again, so one deleted is named no more.
  def handle_info(%Bus.Schedules{}, socket), do: {:noreply, refresh(socket, [:schedules])}

  # A feed's fire refreshes what a schedule's does: it is a running
  # request too.
  def handle_info(%Bus.FeedRun{kind: :fired}, socket) do
    {:noreply, refresh(socket, [:schedules, :requests])}
  end

  def handle_info(%Bus.FeedRun{}, socket), do: {:noreply, socket}

  def handle_info(:do_refresh, socket) do
    pending = socket.assigns.refresh_pending

    socket =
      Enum.reduce(@refresh_order, socket, fn key, acc ->
        if MapSet.member?(pending, key), do: reload(key, acc), else: acc
      end)

    {:noreply, assign(socket, :refresh_pending, MapSet.new())}
  end

  def handle_info(%Bus.Build{kind: :started} = build, socket) do
    {:noreply, track_build_started(socket, build)}
  end

  def handle_info(%Bus.Build{kind: :progress}, socket), do: {:noreply, socket}

  def handle_info(%Bus.Build{kind: :stopped} = build, socket) do
    {:noreply, track_build_stopped(socket, build)}
  end

  # The door's queue changed: an operator's chip re-counts.
  def handle_info(%Notify{athanor_id: :platform}, socket) do
    {:noreply, assign(socket, :platform_requests, platform_requests(socket.assigns.context))}
  end

  # A passkey was offered or decided, one's time ended, or a session of the
  # person's began, as the first sign-in with one added does.
  def handle_info(%Notify{kind: :passkey_waiting}, socket),
    do: {:noreply, load_passkeys_waiting(socket)}

  def handle_info(:waiting_passkeys, socket), do: {:noreply, load_passkeys_waiting(socket)}

  def handle_info(
        %Bus.Session{user_id: user_id},
        %{assigns: %{passkeys_waiting: count, context: %{user_id: user_id}}} = socket
      )
      when count > 0,
      do: {:noreply, load_passkeys_waiting(socket)}

  def handle_info(%Bus.Session{}, socket), do: {:noreply, socket}

  # What is shared with the person may have changed: a share anywhere, or a
  # thread they sit in.
  def handle_info(%Bus.ShareChanged{}, socket), do: {:noreply, load_shared(socket)}

  def handle_info(%Bus.SharedThreadChanged{kind: :changed}, socket),
    do: {:noreply, load_shared(socket)}

  def handle_info(%Bus.SharedThreadChanged{}, socket), do: {:noreply, socket}
  def handle_info(%Notify{}, socket), do: {:noreply, socket}

  # An offer of several files is announced once per file: the messages
  # already queued behind this one ask for the same count.
  def handle_info(%Bus.FileOffer{}, socket) do
    drain_offer_messages()
    {:noreply, load_offers_waiting(socket)}
  end

  # An item of what waits for the person moved: the messages already
  # queued behind this one ask for the same count.
  def handle_info(%Bus.Attention{}, socket) do
    drain_attention_messages()
    {:noreply, load_answers_waiting(socket)}
  end

  # The stream's grant reached its deadline: opened again through the
  # gate, which decides it afresh.
  def handle_info(
        {:hear_answers, grant_id},
        %{assigns: %{hearing: %{grant: %{grant_id: grant_id}}}} = socket
      ),
      do: {:noreply, hear_answers(socket)}

  def handle_info({:hear_answers, _ended}, socket), do: {:noreply, socket}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # A recent tincture call's row names the tincture as a person does, by
  # its name; a call that names no tincture shows its request.
  defp app_name(call) do
    ref = call.tincture_ref || call.reference

    case is_binary(ref) && Prima.EntryRef.parse(ref) do
      {:ok, %{name: name}} -> name
      _unnamed -> ref || call.request_id
    end
  end

  defp drain_offer_messages do
    receive do
      %Bus.FileOffer{} -> drain_offer_messages()
    after
      0 -> :ok
    end
  end

  defp drain_attention_messages do
    receive do
      %Bus.Attention{} -> drain_attention_messages()
    after
      0 -> :ok
    end
  end

  # ============================================================================
  # Loaders
  # ============================================================================

  # Telemetry arrives in bursts — one request fans out to several events —
  # and this bar is mounted on EVERY page, so an unthrottled reload here is
  # the most-multiplied read in the console. Each event marks the indicators
  # its data invalidates; one timer drains the set 250 ms later, so a burst
  # costs one round of tool calls instead of two per event. `ActivitiesLive`
  # and `ExecutionsLive` coalesce their own refreshes the same way.
  defp refresh(socket, keys) do
    was_idle = MapSet.size(socket.assigns.refresh_pending) == 0
    if was_idle, do: Process.send_after(self(), :do_refresh, @refresh_window_ms)

    update(socket, :refresh_pending, &MapSet.union(&1, MapSet.new(keys)))
  end

  defp reload(:requests, socket), do: load_running_requests(socket)
  defp reload(:executions, socket), do: load_running_executions(socket)
  defp reload(:log_stats, socket), do: load_log_stats(socket)
  defp reload(:schedules, socket), do: load_upcoming_schedules(socket)

  # How many offers wait for the person, as the Files page lists them. A
  # count that cannot be read keeps the one the bar last showed.
  defp load_offers_waiting(socket) do
    case call_tool(socket, "file.offers", %{}) do
      {:ok, %{inbox: inbox}} ->
        assign(socket, :offers_waiting, length(PrismWeb.FilesLive.awaiting(inbox)))

      _unread ->
        socket
    end
  end

  # The tinctures shared with the person; a read that fails keeps the list.
  defp load_shared(socket) do
    case Sanctum.Shares.offered(socket.assigns.context) do
      {:ok, shared} -> assign(socket, :shared_tinctures, shared)
      {:error, _unanswered} -> socket
    end
  end

  # The person's `attention.changes`, opened through the gate under the
  # page's context and heard by this view until its grant's deadline, when
  # it is opened again; the count read afresh with each open. A refused
  # open leaves the count as the last read gave it.
  defp hear_answers(socket) do
    ctx = socket.assigns.context
    actor = Sanctum.Context.actor(ctx)

    case socket.assigns.hearing do
      %{topic: topic} -> Bus.unsubscribe(actor, topic)
      nil -> :ok
    end

    with true <- is_binary(ctx.user_id),
         {:ok, grant} <- Sanctum.Gate.open_stream(ctx, @answers, ctx.user_id),
         topic = Bus.granted_topic(actor, grant),
         :ok <- Bus.subscribe(actor, topic) do
      remaining = max(DateTime.diff(grant.deadline, DateTime.utc_now(), :millisecond), 0)
      Process.send_after(self(), {:hear_answers, grant.grant_id}, remaining)

      socket
      |> assign(:hearing, %{grant: grant, topic: topic})
      |> load_answers_waiting()
    else
      _refused -> assign(socket, :hearing, nil)
    end
  end

  # How many of the items the stream holds now the system layer presents
  # (their destination a `ref`): the person's confirmations, questions
  # and frames' requests. The stream's current state is read as its
  # declaration reads it, projected to the grant's fields, as every holder
  # of a stream reads it. A count that cannot be read keeps the one the
  # bar last showed.
  defp load_answers_waiting(%{assigns: %{hearing: %{grant: grant}}} = socket) do
    with {:ok, {_provider, %Prima.Provider.Stream{refresh: {module, function}}}} <-
           Sanctum.Catalog.lookup_stream(@answers),
         {:ok, items} when is_list(items) <-
           apply(module, function, [socket.assigns.context, grant.subject]) do
      count =
        items
        |> Enum.map(&Prima.StreamGrant.project(grant, &1))
        |> Enum.count(&match?(%{"destination" => %{kind: "ref"}}, &1))

      assign(socket, :answers_waiting, count)
    else
      _unread -> socket
    end
  end

  defp load_answers_waiting(socket), do: socket

  defp load_initial_state(socket) do
    if socket.assigns[:authenticated] and socket.assigns[:ui_mode] == "dev" do
      socket
      |> load_system_status()
      |> load_running_requests()
      |> load_running_executions()
      |> load_log_stats()
      |> load_upcoming_schedules()
    else
      socket
    end
  end

  defp load_system_status(socket) do
    case call_tool(socket, "system.status", %{}) do
      {:ok, status} -> assign(socket, :system_status, status)
      _ -> assign(socket, :system_status, %{})
    end
  end

  defp load_running_requests(socket) do
    case call_tool(socket, "call_log.list", %{
           "limit" => @recent_requests_limit,
           "status" => "pending"
         }) do
      {:ok, %{logs: logs}} when is_list(logs) ->
        socket |> read(:activity) |> assign(:running_requests, logs)

      _refused ->
        socket |> unread(:activity) |> assign(:running_requests, [])
    end
  end

  defp load_running_executions(socket) do
    case call_tool(socket, "execution.list", %{
           "status" => "running",
           "limit" => @running_executions_limit
         }) do
      {:ok, %{executions: list}} when is_list(list) ->
        socket |> read(:executions) |> assign(:running_executions, list)

      _refused ->
        socket |> unread(:executions) |> assign(:running_executions, [])
    end
  end

  defp load_log_stats(socket) do
    case call_tool(socket, "call_log.stats", %{}) do
      {:ok, stats} ->
        assign(socket, :log_stats, %{
          total: stats[:total] || 0,
          errors: stats[:errors] || 0,
          avg_duration_ms: stats[:avg_duration_ms] || 0,
          error_rate: stats[:error_rate] || 0.0
        })

      _ ->
        socket
    end
  end

  # The soonest of all the athanor's schedules that will run, as the tool
  # orders them before its limit: a paused one runs at no time.
  defp load_upcoming_schedules(socket) do
    case call_tool(socket, "schedule.list", %{"order" => "next_run", "limit" => 3}) do
      {:ok, %{schedules: list}} when is_list(list) ->
        socket |> read(:schedules) |> assign(:upcoming_schedules, list)

      _refused ->
        socket |> unread(:schedules) |> assign(:upcoming_schedules, [])
    end
  end

  # Whether an indicator's list could be read, by its name: a refused read
  # is shown as such until a read answers.
  defp read(socket, name), do: update(socket, :unread, &MapSet.delete(&1, name))
  defp unread(socket, name), do: update(socket, :unread, &MapSet.put(&1, name))

  # ============================================================================
  # In-memory feeds
  # ============================================================================

  defp add_recent_tincture(socket, %Bus.Tinctures{} = invoked, lifecycle) do
    entry = %{
      request_id: invoked.request_id,
      tincture_ref: invoked.tincture_ref,
      reference: invoked.reference,
      status: lifecycle_status(lifecycle, invoked),
      ts: System.system_time(:millisecond)
    }

    list =
      [entry | socket.assigns.recent_tinctures]
      |> Enum.uniq_by(& &1.request_id)
      |> Enum.take(@recent_tincture_limit)

    assign(socket, :recent_tinctures, list)
  end

  defp lifecycle_status(:started, _meta), do: "pending"
  defp lifecycle_status(:stopped, %{status: :ok}), do: "success"
  defp lifecycle_status(:stopped, %{status: :error}), do: "error"
  defp lifecycle_status(:stopped, _), do: "success"

  defp track_build_started(socket, %Bus.Build{} = build) do
    entry = %{
      build_id: build.build_id,
      reference: build.reference,
      ts: System.system_time(:millisecond)
    }

    list =
      [entry | socket.assigns.in_flight_builds]
      |> Enum.uniq_by(& &1.build_id)
      |> Enum.take(@max_in_flight_builds)

    assign(socket, :in_flight_builds, list)
  end

  defp track_build_stopped(socket, %Bus.Build{} = build) do
    list =
      Enum.reject(socket.assigns.in_flight_builds, fn b -> b.build_id == build.build_id end)

    assign(socket, :in_flight_builds, list)
  end

  # ============================================================================
  # Display helpers
  # ============================================================================

  defp services_map(nil), do: %{}
  defp services_map(s) when is_map(s), do: s
  defp services_map(_), do: %{}

  # Single dot color summarising overall service health: red if any down,
  # amber if any degraded, green if all OK, gray if unknown.
  defp health_dot_class(services) when is_map(services) and map_size(services) > 0 do
    statuses = services |> Map.values() |> Enum.map(&to_string/1)

    cond do
      Enum.any?(statuses, &(&1 in ~w(error down failed))) -> "bg-red-400"
      Enum.any?(statuses, &(&1 in ~w(degraded warn warning))) -> "bg-amber-400"
      Enum.all?(statuses, &(&1 in ~w(ok healthy up))) -> "bg-green-400"
      true -> "bg-gray-400"
    end
  end

  defp health_dot_class(_), do: "bg-gray-400"

  defp service_dot(status) do
    case to_string(status) do
      s when s in ~w(ok healthy up) -> "bg-green-400"
      s when s in ~w(error down failed) -> "bg-red-400"
      s when s in ~w(degraded warn warning) -> "bg-amber-400"
      _ -> "bg-gray-400"
    end
  end

  # A call in flight is badged by the door its row says it came in by
  # (`Prima.Via`), never guessed from its tool.
  defp source_class("frame"), do: "bg-pink-900/30 text-pink-300"
  defp source_class("schedule"), do: "bg-amber-900/30 text-amber-300"
  defp source_class(_), do: "bg-blue-900/30 text-blue-300"

  defp source_label("mcp"), do: "MCP"
  defp source_label("api"), do: "API"
  defp source_label("device"), do: "Device"
  defp source_label("frame"), do: "Tincture"
  defp source_label("webhook"), do: "Webhook"
  defp source_label("schedule"), do: "Schedule"
  defp source_label("screen"), do: "Console"
  defp source_label("assistant"), do: "Aqua"
  defp source_label("turn"), do: "Turn"
  defp source_label("run"), do: "Run"

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    services = services_map(f(assigns.system_status, :services))

    assigns =
      assigns
      |> assign(:services, services)
      |> assign(:running_requests_count, length(assigns.running_requests))
      |> assign(:running_executions_count, length(assigns.running_executions))
      |> assign(:next_schedule, List.first(assigns.upcoming_schedules))
      |> assign(:builds_count, length(assigns.in_flight_builds))
      |> assign(:tincture_count, length(assigns.recent_tinctures))
      |> assign(:builds_text, counted(assigns.in_flight_builds, @max_in_flight_builds))
      |> assign(:tincture_text, counted(assigns.recent_tinctures, @recent_tincture_limit))
      |> assign(
        :requests_text,
        counted(assigns, :activity, assigns.running_requests, @recent_requests_limit)
      )
      |> assign(
        :executions_text,
        counted(assigns, :executions, assigns.running_executions, @running_executions_limit)
      )

    ~H"""
    <div class="relative flex h-12 items-center justify-between gap-2 border-b border-gray-800 bg-gray-900 px-3 text-xs">
      <%!-- The bar is a nested LiveView with no layout: a flash it puts is
            rendered here, under the bar, or nowhere. --%>
      <div
        :for={kind <- [:error, :info]}
        :if={Phoenix.Flash.get(@flash, kind)}
        id={"topbar-flash-#{kind}"}
        role="alert"
        phx-click="lv:clear-flash"
        phx-value-key={kind}
        class={[
          "absolute left-1/2 top-12 z-40 mt-1 -translate-x-1/2 cursor-pointer rounded px-3 py-1.5 text-xs shadow-lg",
          kind == :error && "bg-red-900/90 text-red-100",
          kind == :info && "bg-gray-800 text-gray-100"
        ]}
      >
        {Phoenix.Flash.get(@flash, kind)}
      </div>
      <!-- Settings, the brand, the person's Aqua -->
      <div class="flex shrink-0 items-center gap-2 lg:w-[15rem] lg:pl-1">
        <.link
          :if={@authenticated}
          id="open-settings"
          navigate={PrismWeb.Nav.href("/settings", @athanor_route)}
          class="rounded-md p-1.5 text-gray-400 hover:bg-gray-800 hover:text-gray-200"
          aria-label="Settings"
          title="Settings"
        >
          <.icon name="menu" class="h-5 w-5" />
        </.link>
        <button
          id="brand"
          type="button"
          phx-click={Phoenix.LiveView.JS.push("show_canvas", target: "#shell-page")}
          class="flex items-center gap-2"
        >
          <img src={~p"/images/logo.jpg"} alt="CYFR" class="h-7 w-7 rounded-md" />
          <span class="text-lg font-bold text-white tracking-tight">CYFR</span>
        </button>
        <.link
          :if={@authenticated}
          id="aqua-link"
          navigate={PrismWeb.Focus.path(@athanor_route, "/aqua")}
          class="rounded-md px-2 py-1 text-xs font-medium tracking-wider text-gray-300 hover:bg-gray-800/60 hover:text-gray-200"
        >
          Aqua
        </.link>
      </div>

      <div class="flex min-w-0 items-center gap-2">
        <!-- Until an administrator closes it, that they are one -->
        <span
          :if={@administers and @context.platform_admin}
          id="administers"
          class="inline-flex min-w-0 items-center overflow-hidden rounded-full bg-blue-500/20 text-[11px] text-blue-200"
        >
          <.link
            navigate={PrismWeb.Focus.path(@athanor_route, "/settings/setup")}
            class="truncate rounded-l-full py-0.5 pl-2 pr-1 hover:bg-blue-500/30"
            title="You administer this CYFR: set it up for the people you let in"
          >
            <span class="sm:hidden">Administrator</span>
            <span class="hidden sm:inline">You administer this CYFR</span>
          </.link>
          <button
            type="button"
            id="administers-close"
            phx-click="administers_close"
            class="shrink-0 rounded-r-full py-0.5 pl-1 pr-2 hover:bg-blue-500/30"
            aria-label="Do not show this again"
            title="Do not show this again"
          >
            ×
          </button>
        </span>
        <!-- A passkey a browser offered, until a device adds it or it expires -->
        <.passkey_waiting
          :if={@passkeys_waiting > 0 and not @settings}
          athanor_route={@athanor_route}
        />
        <.portal :if={@settings} id="passkeys-waiting-portal" target="#settings-notices">
          <.passkey_waiting :if={@passkeys_waiting > 0} athanor_route={@athanor_route} />
        </.portal>
        <!-- Door requests: an operator's chip -->
        <.link
          :if={@platform_requests == :unread or @platform_requests > 0}
          navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people")}
          id="door-requests"
          class="inline-flex items-center gap-1 rounded-full bg-amber-500/20 px-2 py-0.5 text-[11px] text-amber-200 hover:bg-amber-500/30"
          title="People waiting for sign-in approval"
        >
          <span class="h-1.5 w-1.5 rounded-full bg-amber-400" />
          <%= case @platform_requests do %>
            <% :unread -> %>
              Requests could not be read
            <% 1 -> %>
              1 request
            <% count -> %>
              {count} requests
          <% end %>
        </.link>
        <!-- Files offered to the person and waiting for their answer -->
        <.link
          :if={@offers_waiting > 0}
          navigate={PrismWeb.Focus.path(@athanor_route, "/files")}
          id="file-offers"
          class="inline-flex items-center gap-1 rounded-full bg-blue-500/20 px-2 py-0.5 text-[11px] text-blue-200 hover:bg-blue-500/30"
          title="Files offered to you"
        >
          <span class="h-1.5 w-1.5 rounded-full bg-blue-400" />
          {@offers_waiting} {if @offers_waiting == 1, do: "offer", else: "offers"}
        </.link>
        <!-- What waits for the person's answer: its press brings back
             every system card put away on this page -->
        <button
          :if={@answers_waiting > 0}
          type="button"
          id="answers-waiting"
          phx-click={
            Phoenix.LiveView.JS.dispatch("cyfr:bring-back")
            |> Phoenix.LiveView.JS.push("count_answers")
          }
          class="inline-flex items-center gap-1 rounded-full bg-violet-500/20 px-2 py-0.5 text-[11px] text-violet-200 hover:bg-violet-500/30"
          title="Waiting for your answer: open it again"
        >
          <span class="h-1.5 w-1.5 rounded-full bg-violet-400" />
          {@answers_waiting} waiting
        </button>
        <%!-- The tinctures shared with the person. The browser opens the list
              over the page at the button's press, and closes it at a press
              away, Escape, the button or an item's press, which opens the
              visit as its item in the dock does. A press into a frame, which
              the page never hears, closes it too (`canvas/windows.js`). --%>
        <button
          :if={@shared_tinctures != []}
          id="shell-shared-button"
          type="button"
          popovertarget="shell-shared"
          title="Tinctures shared with you"
          aria-label="Tinctures shared with you"
          class="inline-flex shrink-0 items-center gap-1.5 rounded-md p-1.5 text-gray-400 hover:bg-gray-800 hover:text-gray-200"
        >
          <.icon name="palette" class="h-4 w-4" />
          <span class="hidden md:inline">Shared</span>
        </button>
        <nav
          :if={@shared_tinctures != []}
          id="shell-shared"
          popover
          aria-label="Shared with you"
          class="fixed inset-auto right-2 top-[3.25rem] m-0 max-h-[calc(100dvh-4.5rem)] w-max max-w-[min(20rem,calc(100vw-1rem))] overflow-y-auto rounded-lg border border-gray-700 bg-gray-900 py-1 text-sm text-gray-300 shadow-xl"
        >
          <p class="px-3 py-1.5 text-xs text-gray-500">Shared with you</p>
          <button
            :for={shared <- @shared_tinctures}
            type="button"
            popovertarget="shell-shared"
            popovertargetaction="hide"
            phx-click={
              Phoenix.LiveView.JS.push("open_visit",
                target: "#shell-page",
                value: %{share: shared.id, from: "dock"}
              )
            }
            data-shared-visit={shared.id}
            class="block w-full truncate px-3 py-2 text-left hover:bg-gray-800 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-blue-300"
          >
            {shared.name}, {shared.owner_name}'s
          </button>
        </nav>
        <!-- Search: the palette, by click as well as Ctrl+Shift+K (⌘⇧K on a Mac) -->
        <button
          :if={@authenticated}
          type="button"
          id="open-palette"
          phx-click={Phoenix.LiveView.JS.push("toggle", target: "#command-palette")}
          class="rounded-md p-1.5 text-gray-400 hover:bg-gray-800 hover:text-gray-200"
          aria-label="Search"
          title="Search (Ctrl+Shift+K, or ⌘⇧K on a Mac)"
        >
          <.icon name="search" class="h-4 w-4" />
        </button>
        <div
          :if={@ui_mode == "dev"}
          id="live-indicators"
          class="hidden md:flex [[data-mode=lite]_&]:hidden items-center gap-2"
        >
          <!-- Builds (only when active) -->
          <.indicator
            :if={@builds_count > 0}
            name="builds"
            open={@open_popover == "builds"}
            label={@builds_text}
            title={"Builds in flight: #{@builds_text}"}
            icon="wrench"
            dot_class="bg-amber-400 animate-pulse"
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">Builds in flight</h4>
              <ul class="space-y-1 text-sm">
                <%= for b <- @in_flight_builds do %>
                  <li class="flex items-center gap-2">
                    <span class="h-1.5 w-1.5 rounded-full bg-amber-400 animate-pulse shrink-0" />
                    <span class="text-gray-300 font-mono text-xs truncate">
                      {b.reference || b.build_id}
                    </span>
                  </li>
                <% end %>
              </ul>
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/builds")}
                class="block mt-2 text-xs text-blue-400 hover:text-blue-300"
              >
                View all builds →
              </.link>
            </:popover>
          </.indicator>

          <!-- Tinctures (only when recent activity) -->
          <.indicator
            :if={@tincture_count > 0}
            name="tinctures"
            open={@open_popover == "tinctures"}
            label={@tincture_text}
            title={"Tinctures run recently: #{@tincture_text}"}
            icon="palette"
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">Recent tincture calls</h4>
              <ul class="space-y-1 text-sm">
                <%= for t <- @recent_tinctures do %>
                  <li class="flex items-center gap-2">
                    <.status_indicator status={t.status} />
                    <span class="text-gray-300 font-mono text-xs truncate">
                      {app_name(t)}
                    </span>
                  </li>
                <% end %>
              </ul>
              <button
                type="button"
                phx-click={Phoenix.LiveView.JS.push("show_canvas", target: "#shell-page")}
                class="block mt-2 text-xs text-blue-400 hover:text-blue-300"
              >
                Open the canvas →
              </button>
            </:popover>
          </.indicator>

          <!-- Schedules -->
          <.indicator
            :if={@next_schedule || MapSet.member?(@unread, :schedules)}
            name="schedules"
            open={@open_popover == "schedules"}
            label={
              if MapSet.member?(@unread, :schedules),
                do: "Could not be read",
                else: f(@next_schedule, :name)
            }
            title={
              if MapSet.member?(@unread, :schedules),
                do: "Next schedule: could not be read",
                else: "Next schedule: #{f(@next_schedule, :name)}"
            }
            icon="clock"
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">Upcoming schedules</h4>
              <p :if={MapSet.member?(@unread, :schedules)} class="text-sm text-red-400">
                The schedules could not be read.
              </p>
              <ul id="topbar-upcoming-schedules" phx-hook="LocalTimes" class="space-y-1 text-sm">
                <%= for s <- @upcoming_schedules do %>
                  <li class="flex items-center justify-between gap-2">
                    <span class="text-gray-300 truncate">{f(s, :name)}</span>
                    <span class="text-xs text-gray-500 whitespace-nowrap">
                      <.ago at={f(s, :next_run_at)} />
                    </span>
                  </li>
                <% end %>
              </ul>
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/schedules")}
                class="block mt-2 text-xs text-blue-400 hover:text-blue-300"
              >
                All schedules →
              </.link>
            </:popover>
          </.indicator>

          <!-- Rate -->
          <.indicator
            name="rate"
            open={@open_popover == "rate"}
            label={"#{@log_stats.total} requests/h"}
            title={"Requests in your athanor in the last hour: #{@log_stats.total}"}
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">Request rate (last 1h)</h4>
              <dl class="grid grid-cols-3 gap-3 text-sm">
                <div>
                  <dt class="text-xs text-gray-500 uppercase">Total</dt>
                  <dd class="text-white font-medium">{@log_stats.total}</dd>
                </div>
                <div>
                  <dt class="text-xs text-gray-500 uppercase">Errors</dt>
                  <dd class={[
                    "font-medium",
                    if(@log_stats.error_rate > 0, do: "text-red-400", else: "text-green-400")
                  ]}>
                    {@log_stats.error_rate}%
                  </dd>
                </div>
                <div>
                  <dt class="text-xs text-gray-500 uppercase">Avg ms</dt>
                  <dd class="text-white font-medium">{@log_stats.avg_duration_ms}</dd>
                </div>
              </dl>
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/activities")}
                class="block mt-2 text-xs text-blue-400 hover:text-blue-300"
              >
                View activity →
              </.link>
            </:popover>
          </.indicator>

          <!-- Executions -->
          <.indicator
            name="executions"
            open={@open_popover == "executions"}
            label={
              if MapSet.member?(@unread, :executions),
                do: "Could not be read",
                else: "#{@executions_text} running"
            }
            title={"Executions running now: #{@executions_text}"}
            icon="cube"
            dot_class={
              if @running_executions_count > 0, do: "bg-green-400 animate-pulse", else: "bg-gray-600"
            }
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">
                {if MapSet.member?(@unread, :executions),
                  do: "Running executions",
                  else: "Running executions (#{@running_executions_count})"}
              </h4>
              <p :if={MapSet.member?(@unread, :executions)} class="text-sm text-red-400">
                The running executions could not be read.
              </p>
              <.live_empty
                :if={@running_executions == [] && !MapSet.member?(@unread, :executions)}
                message="No executions running."
              />
              <ul :if={@running_executions != []} class="space-y-1 text-sm">
                <%= for exec <- Enum.take(@running_executions, 8) do %>
                  <li class="flex items-center gap-2">
                    <.status_indicator status={to_string(f(exec, :status) || "running")} />
                    <span class="text-gray-300 font-mono text-xs truncate flex-1">
                      {format_ref(f(exec, :reference))}
                    </span>
                  </li>
                <% end %>
              </ul>
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/executions?status=running")}
                class="block mt-2 text-xs text-blue-400 hover:text-blue-300"
              >
                View all executions →
              </.link>
            </:popover>
          </.indicator>

          <!-- Activity -->
          <.indicator
            name="activity"
            open={@open_popover == "activity"}
            label={
              if MapSet.member?(@unread, :activity),
                do: "Could not be read",
                else: "#{@requests_text} in flight"
            }
            title={"Requests in flight now: #{@requests_text}"}
            icon="play"
            dot_class={
              if @running_requests_count > 0, do: "bg-green-400 animate-pulse", else: "bg-gray-600"
            }
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">
                {if MapSet.member?(@unread, :activity),
                  do: "In-flight requests",
                  else: "In-flight requests (#{@running_requests_count})"}
              </h4>
              <p :if={MapSet.member?(@unread, :activity)} class="text-sm text-red-400">
                The requests in flight could not be read.
              </p>
              <.live_empty
                :if={@running_requests == [] && !MapSet.member?(@unread, :activity)}
                message="No requests in flight."
              />
              <ul :if={@running_requests != []} class="space-y-1 text-sm">
                <%= for log <- @running_requests do %>
                  <li class="flex items-center gap-2">
                    <span class={[
                      "inline-flex items-center px-1.5 py-0.5 rounded text-[10px] font-medium shrink-0",
                      source_class(f(log, :via))
                    ]}>
                      {source_label(f(log, :via))}
                    </span>
                    <span class="text-gray-300 font-mono text-xs truncate flex-1">
                      {f(log, :tool) || "?"} / {f(log, :action) || "?"}
                    </span>
                  </li>
                <% end %>
              </ul>
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/activities")}
                class="block mt-2 text-xs text-blue-400 hover:text-blue-300"
              >
                View activity →
              </.link>
            </:popover>
          </.indicator>

          <!-- Health -->
          <.indicator
            name="health"
            open={@open_popover == "health"}
            label={f(@system_status, :version) || "—"}
            title="CYFR's version and the health of its services"
            dot_class={health_dot_class(@services)}
          >
            <:popover>
              <h4 class="text-xs font-medium text-gray-400 mb-2">Service health</h4>
              <.live_empty :if={@services == %{}} message="No service data." />
              <ul :if={@services != %{}} class="space-y-1 text-sm">
                <%= for {name, status} <- Enum.sort(@services) do %>
                  <li class="flex items-center justify-between gap-3">
                    <div class="flex items-center gap-2">
                      <span class={["h-2 w-2 rounded-full", service_dot(status)]} />
                      <span class="text-gray-300">{name}</span>
                    </div>
                    <span class="text-xs text-gray-500 font-mono">{status}</span>
                  </li>
                <% end %>
              </ul>
              <div class="mt-2 pt-2 border-t border-gray-800 text-xs text-gray-500 space-y-0.5">
                <div :if={f(@system_status, :version)}>
                  version:
                  <span class="text-gray-300 font-mono">
                    {f(@system_status, :version)}
                  </span>
                </div>
              </div>
            </:popover>
          </.indicator>
        </div>

        <!-- Lock: a device unlocked by its shell locks there, by a top-level
             navigation to the shell's /lock: a form from an https CYFR to
             that plain-http loopback would carry Origin: null, which the
             shell refuses, and meet Chrome's insecure-form interstitial -->
        <a
          :if={PrismWeb.DeviceUnlockController.shell?(@context)}
          href={PrismWeb.DeviceUnlockController.lock_url()}
          data-test="device-lock"
          class="flex items-center gap-2 rounded-md border border-gray-700 px-3 py-1.5 text-xs text-gray-200 hover:bg-gray-800 hover:text-white transition-colors"
        >
          <.icon name="lock" class="h-3.5 w-3.5" /> Lock
        </a>

        <!-- User -->
        <.indicator
          :if={@context}
          name="user"
          open={@open_popover == "user"}
          label={@person}
          title="Your account"
          icon="user"
        >
          <:popover>
            <dl class="space-y-2 text-sm">
              <div :if={@personal_namespace_slug}>
                <dt class="text-xs text-gray-500 uppercase">Namespace</dt>
                <dd class="text-white font-mono text-xs truncate">{@personal_namespace_slug}</dd>
              </div>
              <div :if={@context.email}>
                <dt class="text-xs text-gray-500 uppercase">Email</dt>
                <dd class="text-white text-xs truncate">{@context.email}</dd>
              </div>
              <div>
                <dt class="text-xs text-gray-500 uppercase">Provider</dt>
                <dd class="text-white text-xs">{@context.provider}</dd>
              </div>
              <div>
                <dt class="text-xs text-gray-500 uppercase">User ID</dt>
                <dd class="text-gray-400 font-mono text-[11px] break-all">{@context.user_id}</dd>
              </div>
            </dl>
            <.link
              :if={!PrismWeb.DeviceUnlockController.shell?(@context)}
              id="topbar-sign-out"
              href={~p"/auth/logout"}
              method="post"
              class="mt-3 flex items-center justify-center gap-2 rounded-md border border-gray-700 px-3 py-1.5 text-xs text-gray-300 hover:bg-gray-800 hover:text-white transition-colors"
            >
              <.icon name="logout" class="h-3.5 w-3.5" /> Sign out
            </.link>
          </:popover>
        </.indicator>
      </div>
    </div>
    """
  end

  # How many a list the bar keeps holds: the bar reads at most `limit` of
  # them, so a list at its limit may stand for more.
  defp counted(list, limit) when length(list) >= limit, do: "#{length(list)} or more"
  defp counted(list, _limit), do: "#{length(list)}"

  # An indicator's count, or that its list could not be read.
  defp counted(assigns, name, list, limit) do
    if MapSet.member?(assigns.unread, name), do: "could not be read", else: counted(list, limit)
  end

  # ----------------------------------------------------------------------------
  # Indicator function component — button + anchored popover.
  # ----------------------------------------------------------------------------

  attr :name, :string, required: true
  attr :open, :boolean, required: true
  attr :label, :string, default: nil
  attr :icon, :string, default: nil
  attr :dot_class, :string, default: nil

  attr :title, :string,
    required: true,
    doc: "what the counter counts: the button's one accessible name, and its hover text"

  slot :popover, required: true

  defp indicator(assigns) do
    ~H"""
    <%!-- A press away from the button and its menu both closes it: a press
          on the button is the button's own, which closes it too. --%>
    <div class="relative" phx-click-away={@open && "close_popover"}>
      <button
        id={"topbar-" <> @name}
        type="button"
        phx-click="toggle_popover"
        phx-value-name={@name}
        title={@title}
        aria-label={@title}
        aria-expanded={to_string(@open)}
        class={[
          "inline-flex items-center gap-1.5 rounded-md px-2 py-1 transition-colors",
          if(@open,
            do: "bg-gray-800 text-gray-200",
            else: "text-gray-400 hover:bg-gray-800/60 hover:text-gray-300"
          )
        ]}
      >
        <span :if={@dot_class} class={["h-2 w-2 rounded-full", @dot_class]} />
        <.icon :if={@icon} name={@icon} class="h-3.5 w-3.5" />
        <%!-- A label truncates, and the person's name gives way to its icon
              on a phone, so the bar never runs wider than the screen. --%>
        <span
          :if={@label}
          class={["max-w-[9rem] truncate text-xs font-medium", @name == "user" && "max-sm:hidden"]}
        >
          {@label}
        </span>
      </button>

      <%!-- Escape closes it as a click away does, and gives the focus back
            to its button, so the next click lands where the person aims. --%>
      <div
        :if={@open}
        data-topbar-menu
        phx-window-keydown={
          Phoenix.LiveView.JS.push("close_popover")
          |> Phoenix.LiveView.JS.focus(to: "#topbar-" <> @name)
        }
        phx-key="Escape"
        class="absolute right-0 top-full mt-2 w-72 rounded-lg border border-gray-700 bg-gray-900 shadow-xl p-3 z-40"
      >
        {render_slot(@popover)}
      </div>
    </div>
    """
  end

  attr :athanor_route, :string, default: nil

  defp passkey_waiting(assigns) do
    ~H"""
    <.link
      navigate={PrismWeb.Focus.path(@athanor_route, "/settings/devices")}
      id="passkeys-waiting"
      class="inline-flex shrink-0 items-center gap-1 rounded-full bg-violet-500/20 px-2 py-0.5 text-[11px] text-violet-200 hover:bg-violet-500/30"
      title="A browser asks to add a passkey to your account"
    >
      <span class="h-1.5 w-1.5 rounded-full bg-violet-400" /> Passkey waiting
    </.link>
    """
  end
end
