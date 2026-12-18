# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SchedulesLive do
  @moduledoc """
  Cron schedules: list, create, edit, pause, resume and delete through
  the `schedule` tool. Over the list, which is newest first and paged, one
  line says what runs next of all of them (`schedule.list` ordered by
  `next_run`), read with the list.

  New Schedule and a row's Edit open one form: Edit prefills it with the
  schedule and saves through `schedule.update`, sending what it runs (the
  reference) only when it changed, since naming it is binding the
  schedule again, which the tool authorizes as at create. The
  save names the definition the form was opened with: a schedule changed
  since is refused, and the form shows it as it is now. A
  change of kind, a reagent's schedule made a line for Aqua or back, is
  the same form's Runs choice. A refusal shows in the form in the tool's
  own words, and the form keeps what was typed.

  A reagent's schedule calls one of its functions: its input is the call
  document (`Prima.Call`), the function the form names and its arguments,
  a JSON object read strictly as the text first enters CYFR
  (`PrismWeb.Ops.read_call/2`); a repeated member or anything but an
  object is told in the form and saves nothing.

  A run a schedule starts records the `schedule` origin.

  Aqua asks for a schedule of a reagent here: its `schedule.create` from
  a turn opens this page's New Schedule form, filled in, through a link
  under the person's chat (`Aqua.Loop`), and the person's own Create makes
  it. The query `?new` opens the form with what it names: `name`,
  `cron_expression`, `reference`, `function`, `args`, `missed_runs` and
  `catch_up_limit`, and the form it opened closes back to the bare page.

  A schedule may instead hold a line for Aqua: each time it runs, Aqua is
  sent the line in the person's daily thread, under the schedule's name,
  and uses the tools it is offered (`Aqua.ScheduleTurns`). The person
  makes one here, signed in, and Aqua or a crew member may make one from
  a turn of theirs, which fires in that turn's workspace thread when it
  worked under one. Each row names who set it (the person, or that agent)
  and, for a line for Aqua, where it fires: the daily thread, or the
  workspace thread by its title. A schedule set for one time reads as
  Once; editing it keeps it once unless its time is changed. The newest
  25 show first, and Show more adds 25 older ones at a time, so every
  live schedule can be reached and stopped: the tool says whether more
  remain. A row's missed-runs form saves against the definition the row
  was drawn with, so a change made since is refused and the row drawn
  again as it is. Delete and a feed's Remove ask in their operation's
  words (`Sanctum.Catalog.words/1`) with the name the owner reads for the
  live row (`Sanctum.Catalog.describe/3`), and the press acts on the row
  the owner bound, by its id; what went is said by the name the owner
  answers. A list that could not be read says so, in the tool's words,
  never that there is none.

  Below the schedules, the athanor's feeds (`feed.list`): each feed's name,
  binding id, reagent, function, interval, the time of its last
  accepted result and its actions' labels, removed through `feed.remove`.
  The page never shows a feed's arguments or a result's content. It reads
  them again when a result is published (`Cyfr.Bus.FeedPublished`) and
  when a run ends. A feed's fire is a scheduled fire to the telemetry and
  the tray, which name it by its binding id.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.SystemLayer

  require Logger

  @aqua_line Arca.CronSchedule.aqua_line()

  @empty_form %{
    "name" => "",
    "target" => "reagent",
    "line" => "",
    "reference" => "",
    "function" => "",
    "args" => "",
    "missed_runs" => "skip",
    "catch_up_limit" => ""
  }

  # How many schedules the page shows at first, and how many more each
  # Show more adds; and the most the `schedule` tool lists in one call.
  @page 25
  @tool_page 1000

  # A cron expression is read in UTC; a preset that names a time of day
  # says so.
  @cron_presets [
    {"Every minute", "* * * * *"},
    {"Every 5 minutes", "*/5 * * * *"},
    {"Every 15 minutes", "*/15 * * * *"},
    {"Every 30 minutes", "*/30 * * * *"},
    {"Every hour", "0 * * * *"},
    {"Every 6 hours", "0 */6 * * *"},
    {"Every 12 hours", "0 */12 * * *"},
    {"Daily at midnight UTC", "0 0 * * *"},
    {"Daily at 9am UTC", "0 9 * * *"},
    {"Weekdays at 9am UTC", "0 9 * * 1-5"},
    {"Weekly (Sunday midnight UTC)", "0 0 * * 0"},
    {"Monthly (1st at midnight UTC)", "0 0 1 * *"},
    {"Custom", "custom"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])

      for topic <- [
            Cyfr.Bus.schedules(actor),
            Cyfr.Bus.executions(actor),
            Cyfr.Bus.entries(actor),
            Cyfr.Bus.feeds(actor)
          ],
          do: Cyfr.Bus.subscribe(actor, topic)
    end

    socket =
      socket
      |> assign(:page_title, "Schedules")
      |> assign(:active_nav, "schedules")
      |> assign(:schedules, [])
      |> assign(:shown, @page)
      |> assign(:more?, false)
      |> assign(:schedules_unread, nil)
      |> assign(:next, nil)
      |> assign(:feeds_unread, nil)
      |> assign(:rooms, %{})
      |> assign(:feeds, [])
      |> assign(:reagents, [])
      |> assign(:loading, true)
      |> assign(:show_create, false)
      |> assign(:cron_preset, "")
      |> assign(:cron_custom, "")
      |> assign(:form, to_form(@empty_form))
      |> assign(:editing, nil)
      |> assign(:form_error, nil)
      |> assign(:focused_id, nil)
      |> assign(:offered, false)

    {:ok, socket}
  end

  @impl true
  def handle_event("toggle_create", _params, socket) do
    if socket.assigns.show_create,
      do: {:noreply, close_form(socket)},
      else: {:noreply, socket |> fetch_reagents() |> assign(:show_create, true)}
  end

  # The next older schedules, after the ones shown.
  def handle_event("show_more", _params, socket),
    do: {:noreply, socket |> assign(:shown, socket.assigns.shown + @page) |> fetch_schedules()}

  # A row's Edit: the one form, prefilled with the schedule as listed.
  def handle_event("edit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.schedules, &(f(&1, :schedule_id) == id)) do
      nil ->
        {:noreply, socket}

      sched ->
        {:noreply, socket |> fetch_reagents() |> open_edit(sched)}
    end
  end

  # Every change of the form sends the whole form, so a field the person
  # typed stands whatever else changed. A field the form no longer draws
  # (a reagent's call while it runs a line for Aqua) keeps its value.
  def handle_event("change", params, socket) do
    held = socket.assigns.form.params
    form = Map.merge(held, Map.take(params, Map.keys(@empty_form)))

    {:noreply,
     assign(socket,
       form: to_form(form),
       cron_preset: Map.get(params, "cron_preset", socket.assigns.cron_preset),
       cron_custom: Map.get(params, "cron_custom", socket.assigns.cron_custom)
     )}
  end

  # A create sends what the form holds; the tool's own preflight refuses
  # what it cannot make (no time, an empty line), in its words.
  def handle_event("create", %{"name" => name, "target" => "aqua"} = params, socket) do
    socket = keep_form(socket, params)

    args =
      params
      |> missed_input()
      |> Map.merge(%{
        "name" => name,
        "reference" => @aqua_line,
        "input" => %{"line" => params["line"] || ""}
      })
      |> timed(cron_of(socket, params))

    {:noreply, create_schedule(socket, args)}
  end

  def handle_event("create", %{"name" => name, "reference" => ref} = params, socket) do
    socket = keep_form(socket, params)

    case create_input(params) do
      {:ok, input_args} ->
        args =
          params
          |> missed_input()
          |> Map.merge(input_args)
          |> Map.merge(%{"name" => name, "reference" => ref})
          |> timed(cron_of(socket, params))

        {:noreply, create_schedule(socket, args)}

      {:error, reason} ->
        {:noreply, refuse(socket, reason)}
    end
  end

  # The edited schedule saved through `schedule.update`; the schedule is
  # the one the form was opened for, never one the submission names.
  def handle_event("save", params, %{assigns: %{editing: %{} = sched}} = socket) do
    socket = keep_form(socket, params)

    with {:ok, args} <- update_args(sched, params, cron_of(socket, params)),
         {:ok, _} <- call_tool(socket, "schedule.update", args) do
      {:noreply,
       socket |> close_form() |> fetch_schedules() |> put_flash(:info, "Schedule saved")}
    else
      {:error, :schedule_changed} -> {:noreply, reopen(socket, sched)}
      {:error, reason} -> {:noreply, refuse(socket, reason)}
    end
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  # A schedule's missed-run policy, changed in its row, against the
  # definition the row was drawn with. The tool decides what a limit may
  # be; the page only reads the number it was given.
  def handle_event("missed_runs", %{"schedule_id" => id} = params, socket) do
    args =
      params
      |> missed_input()
      |> Map.merge(%{
        "schedule_id" => id,
        "definition" => params["definition"]
      })

    case call_tool(socket, "schedule.update", args) do
      {:ok, _} ->
        {:noreply, socket |> fetch_schedules() |> put_flash(:info, "Missed runs saved")}

      {:error, :schedule_changed} ->
        {:noreply,
         socket
         |> fetch_schedules()
         |> put_flash(
           :error,
           "This schedule changed since the page read it. Its row now shows it as it is; make your change again."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed: #{error_message(reason)}")}
    end
  end

  def handle_event("pause", %{"id" => id}, socket) do
    case call_tool(socket, "schedule.pause", %{"schedule_id" => id}) do
      {:ok, _} ->
        {:noreply, fetch_schedules(socket)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed: #{error_message(reason)}")}
    end
  end

  def handle_event("resume", %{"id" => id}, socket) do
    case call_tool(socket, "schedule.resume", %{"schedule_id" => id}) do
      {:ok, _} ->
        {:noreply, fetch_schedules(socket)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed: #{error_message(reason)}")}
    end
  end

  def handle_event("ask_delete", %{"id" => id}, socket) do
    {:noreply,
     ask_owner(socket, "schedule.delete", %{"schedule_id" => id}, "schedule",
       label: "Delete schedule",
       event: "delete"
     )}
  end

  def handle_event("ask_remove_feed", %{"id" => id}, socket) do
    {:noreply,
     ask_owner(socket, "feed.remove", %{"binding" => id}, "feed",
       label: "Remove feed",
       event: "remove_feed"
     )}
  end

  # The press carries the arguments the owner bound when it described the
  # row the card names, so it acts on that row, by its id; that row gone
  # since, even with another made under its name, it acts on nothing.
  def handle_event("delete", %{"schedule_id" => id}, socket) do
    case call_tool(socket, "schedule.delete", %{"schedule_id" => id}) do
      {:ok, %{name: name}} ->
        {:noreply, fetch_schedules(socket) |> put_flash(:info, "Deleted the schedule #{name}")}

      {:error, {:not_found, "Schedule", ^id}} ->
        {:noreply,
         fetch_schedules(socket)
         |> put_flash(
           :error,
           "The schedule this card was drawn for is gone, so nothing was deleted."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed: #{error_message(reason)}")}
    end
  end

  def handle_event("remove_feed", %{"binding" => id}, socket) do
    case call_tool(socket, "feed.remove", %{"binding" => id}) do
      {:ok, %{feed: name}} ->
        {:noreply, fetch_feeds(socket) |> put_flash(:info, "Removed the feed #{name}")}

      {:error, {:not_found, "Feed", ^id}} ->
        {:noreply,
         fetch_feeds(socket)
         |> put_flash(:error, "The feed this card was drawn for is gone, so nothing was removed.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed: #{error_message(reason)}")}
    end
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> fetch_schedules() |> fetch_feeds()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if connected?(socket), do: send(self(), :load)

    # `ui.schedule.focus` navigates here with `?id=sched_…`. This page has
    # no detail row to open — a schedule IS its row — so focus marks the
    # row instead of expanding it. Unlike the pages with a click-driven
    # expansion, nothing else sets this, so an absent key clears it.
    {:noreply,
     socket
     |> assign(:focused_id, focused_id(params["id"]))
     |> open_new(params)}
  end

  # `?new` opens the New Schedule form filled with what the query names;
  # the form's own read of the reagents waits for the connection.
  defp open_new(socket, %{"new" => _} = params) do
    # A field the query holds as other than a string (`name[a]=b`) is
    # read as absent.
    params = for {key, value} <- params, is_binary(value), into: %{}, do: {key, value}
    cron = params["cron_expression"] || ""

    preset =
      cond do
        cron == "" -> ""
        Enum.any?(@cron_presets, &(elem(&1, 1) == cron)) -> cron
        true -> "custom"
      end

    form = Map.merge(@empty_form, Map.take(params, Map.keys(@empty_form) -- ["target", "line"]))

    socket =
      assign(socket,
        show_create: true,
        offered: true,
        editing: nil,
        form_error: nil,
        cron_preset: preset,
        cron_custom: cron,
        form: to_form(form)
      )

    if connected?(socket), do: fetch_reagents(socket), else: socket
  end

  defp open_new(socket, _params), do: socket

  defp focused_id(id) when is_binary(id) and id != "", do: id
  defp focused_id(_id), do: nil

  @impl true
  def handle_info(:load, socket) do
    {:noreply,
     socket
     |> fetch_schedules()
     |> fetch_feeds()
     |> fetch_reagents()
     |> assign(:loading, false)}
  end

  def handle_info(%Cyfr.Bus.Schedules{}, socket) do
    {:noreply, fetch_schedules(socket)}
  end

  # A feed's result was accepted: its last result time moved.
  def handle_info(%Cyfr.Bus.FeedPublished{}, socket) do
    {:noreply, fetch_feeds(socket)}
  end

  # Refresh schedule and feed stats when executions end (run_count,
  # last_run_at update)
  def handle_info(%Cyfr.Bus.Execution{kind: kind}, socket)
      when kind in [:completed, :failed, :cancelled] do
    {:noreply, socket |> fetch_schedules() |> fetch_feeds()}
  end

  def handle_info(%Cyfr.Bus.Execution{}, socket), do: {:noreply, socket}

  # Refresh the reagent dropdown when the registry changes, whatever changed it
  def handle_info(%Cyfr.Bus.Entries{}, socket) do
    {:noreply, fetch_reagents(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp create_schedule(socket, args) do
    case call_tool(socket, "schedule.create", args) do
      {:ok, _} ->
        socket
        |> close_form()
        |> fetch_schedules()
        |> put_flash(:info, "Schedule created")

      {:error, reason} ->
        refuse(socket, reason)
    end
  end

  # A form `?new` opened closes back to the bare page, so a reload after
  # its Create shows the list rather than the same form filled again.
  defp close_form(%{assigns: %{offered: true}} = socket) do
    socket
    |> assign(:offered, false)
    |> push_patch(
      to: PrismWeb.Focus.path(socket.assigns.athanor_route, "/schedules"),
      replace: true
    )
    |> close_form()
  end

  defp close_form(socket) do
    assign(socket,
      show_create: false,
      editing: nil,
      form_error: nil,
      cron_preset: "",
      cron_custom: "",
      form: to_form(@empty_form)
    )
  end

  # The form opened for `sched` as listed, its time as a preset or custom.
  defp open_edit(socket, sched) do
    cron = f(sched, :cron_expression)
    preset = if Enum.any?(@cron_presets, &(elem(&1, 1) == cron)), do: cron, else: "custom"

    assign(socket,
      show_create: true,
      editing: sched,
      form_error: nil,
      cron_preset: preset,
      cron_custom: cron,
      form: to_form(edit_params(sched))
    )
  end

  # The schedule changed after the form was opened: the form shows it as
  # it is now, or, when it is gone, says so.
  defp reopen(socket, sched) do
    socket = fetch_schedules(socket)
    id = f(sched, :schedule_id)

    case Enum.find(socket.assigns.schedules, &(f(&1, :schedule_id) == id)) do
      nil ->
        refuse(socket, {:not_found, "Schedule", id})

      now ->
        socket
        |> open_edit(now)
        |> assign(
          :form_error,
          "This schedule changed since you opened it. The form now shows it as it is; make your change again."
        )
    end
  end

  # A destroying act asked in its operation's words, the title followed by
  # the name its owner reads for the live row (`detail`), and pressed with
  # the arguments the owner bound. A row the owner cannot describe is told
  # as it refused, and nothing is asked.
  defp ask_owner(socket, operation, args, detail, opts) do
    case Sanctum.Catalog.describe(socket.assigns.context, operation, args) do
      {:ok, %{details: %{^detail => name}, takes: takes}} when is_binary(name) ->
        words = Sanctum.Catalog.words(operation)

        SystemLayer.ask(socket, %{
          title: "#{words.title} #{name}?",
          sentence: words.sentence,
          label: Keyword.fetch!(opts, :label),
          event: Keyword.fetch!(opts, :event),
          params: Map.merge(args, takes)
        })

      {:error, reason} ->
        put_flash(socket, :error, "Failed: #{error_message(reason)}")
    end
  end

  # A refusal, the page's or the tool's, in the form's one line.
  defp refuse(socket, reason), do: assign(socket, :form_error, error_message(reason))

  # The form's fields for a schedule as `schedule.list` answers it.
  defp edit_params(sched) do
    aqua? = f(sched, :reference) == @aqua_line

    Map.merge(@empty_form, %{
      "name" => f(sched, :name),
      "target" => if(aqua?, do: "aqua", else: "reagent"),
      "line" => line_of(sched),
      "reference" => if(aqua?, do: "", else: f(sched, :reference)),
      "function" => if(aqua?, do: "", else: function_of(sched)),
      "args" => if(aqua?, do: "", else: args_text(sched)),
      "missed_runs" => f(sched, :missed_runs) || "skip",
      "catch_up_limit" => to_string(f(sched, :catch_up_limit) || "")
    })
  end

  # A reagent's schedule's call document, as its form shows it.
  defp function_of(sched) do
    case f(sched, :input) do
      %{"function" => function} when is_binary(function) -> function
      _none -> ""
    end
  end

  defp args_text(sched) do
    case f(sched, :input) do
      %{"args" => args} when is_map(args) and map_size(args) > 0 -> Jason.encode!(args)
      _none -> ""
    end
  end

  # `schedule.update`'s arguments for the form as submitted, against the
  # definition the form was opened with, which the store compares in its
  # write's transaction. Only what the person changed is sent: the name,
  # the time, the missed-run policy, the input or line and the reference
  # each when it differs from the schedule the form was opened for, so a
  # rename leaves a line, and the chat it was made beside, as they were;
  # naming the reference binds the schedule again (and resolves an
  # unversioned reference anew). Emptied arguments call the function
  # with none.
  defp update_args(sched, %{"target" => "aqua"} = params, cron) do
    {:ok,
     sched
     |> update_base(params, cron)
     |> changed("input", %{"line" => params["line"] || ""}, f(sched, :input))
     |> changed("reference", @aqua_line, f(sched, :reference))}
  end

  defp update_args(sched, params, cron) do
    with {:ok, input_args} <- create_input(params) do
      {:ok,
       sched
       |> update_base(params, cron)
       |> changed("input", input_args["input"], f(sched, :input))
       |> changed("reference", params["reference"], f(sched, :reference))}
    end
  end

  defp update_base(sched, params, cron) do
    missed =
      for {key, value} <- missed_input(params),
          value != f(sched, String.to_existing_atom(key)),
          into: %{},
          do: {key, value}

    %{
      "schedule_id" => f(sched, :schedule_id),
      "definition" => f(sched, :definition)
    }
    |> changed("name", params["name"], f(sched, :name))
    |> changed("cron_expression", cron, f(sched, :cron_expression))
    |> Map.merge(missed)
  end

  defp changed(args, _key, value, value), do: args
  defp changed(args, key, value, _was), do: Map.put(args, key, value)

  # The reagents the form offers, with the one an edited schedule runs
  # though it is not listed (an unversioned or since-removed reference).
  defp reagent_options(reagents, current) when is_binary(current) and current != "",
    do: if(current in reagents, do: reagents, else: [current | reagents])

  defp reagent_options(reagents, _current), do: reagents

  defp cron_of(socket, params) do
    case socket.assigns.cron_preset do
      "custom" -> params["cron_custom"] || ""
      "" -> ""
      preset -> preset
    end
  end

  defp keep_form(socket, params) do
    socket
    |> assign(:form, to_form(Map.merge(@empty_form, Map.take(params, Map.keys(@empty_form)))))
    |> assign(:cron_custom, params["cron_custom"] || socket.assigns.cron_custom)
  end

  defp create_input(params) do
    with {:ok, call} <- read_call(params["function"], params["args"] || ""),
         do: {:ok, %{"input" => call}}
  end

  # The time the form names, sent only when it names one: the tool
  # refuses a schedule with none in its own words.
  defp timed(args, ""), do: args
  defp timed(args, cron), do: Map.put(args, "cron_expression", cron)

  # What the form says of missed runs, as the tool's arguments: `skip`
  # takes no limit, and `catch_up` the limit entered, a whole number as a
  # number, an emptied one as null, no limit, which the policy may not
  # keep, and anything else as typed. The tool decides what a limit may
  # be and refuses the rest in its words.
  defp missed_input(%{"missed_runs" => "catch_up"} = params) do
    typed = String.trim(params["catch_up_limit"] || "")

    case Integer.parse(typed) do
      :error when typed == "" -> %{"missed_runs" => "catch_up", "catch_up_limit" => nil}
      {limit, ""} -> %{"missed_runs" => "catch_up", "catch_up_limit" => limit}
      _not_whole -> %{"missed_runs" => "catch_up", "catch_up_limit" => typed}
    end
  end

  defp missed_input(_params), do: %{"missed_runs" => "skip"}

  # The newest `shown` live schedules, in the tool's pages of at most
  # @tool_page, and whether more remain, as the tool says. A page the tool
  # refused leaves the rows read before it, and says the rest could not be
  # read.
  defp fetch_schedules(socket) do
    {rows, more?, unread} = list_schedules(socket, 0, socket.assigns.shown, [])

    socket
    |> assign(:schedules, rows)
    |> assign(:more?, more?)
    |> assign(:schedules_unread, unread)
    |> assign(:next, next_schedule(socket))
    |> assign(:rooms, rooms(socket, rows))
  end

  # The schedule that runs next of all the athanor's, as the tool orders
  # them before its limit: the list is newest first and paged, so the
  # soonest may stand on no page shown. None while none will run, or while
  # it cannot be read: the list says that it could not be.
  defp next_schedule(socket) do
    case call_tool(socket, "schedule.list", %{"order" => "next_run", "limit" => 1}) do
      {:ok, %{schedules: [next | _]}} -> next
      _none -> nil
    end
  end

  defp list_schedules(socket, offset, wanted, acc) do
    limit = min(wanted, @tool_page)

    case call_tool(socket, "schedule.list", %{"limit" => limit, "offset" => offset}) do
      {:ok, %{schedules: page, more: true, next_offset: next}} when wanted > limit ->
        list_schedules(socket, next, wanted - limit, acc ++ page)

      {:ok, %{schedules: page, more: more?}} ->
        {acc ++ page, more?, nil}

      {:error, reason} ->
        {acc, false, error_message(reason)}
    end
  end

  # The title of each workspace thread a shown line for Aqua fires in, by
  # id; one that does not read is shown by its id. A reagent's schedule
  # fires in no thread, so none is read for it.
  defp rooms(socket, schedules) do
    actor = Sanctum.Context.actor(socket.assigns[:context])

    for sched <- schedules,
        f(sched, :reference) == @aqua_line,
        id = f(sched, :thread_id),
        is_binary(id),
        uniq: true,
        into: %{} do
      case Arca.ThreadStorage.get(actor, id) do
        {:ok, %{title: title}} when is_binary(title) -> {id, title}
        _unread -> {id, id}
      end
    end
  end

  # Who set a schedule: the person, or the agent whose turn did.
  defp maker_label(sched) do
    case f(sched, :maker) do
      maker when is_binary(maker) -> "Set by " <> maker
      _person -> "Set by you"
    end
  end

  # Where a line for Aqua fires; a reagent's schedule fires in no thread.
  defp room_label(sched, rooms) do
    cond do
      f(sched, :reference) != @aqua_line -> nil
      id = f(sched, :thread_id) -> "Workspace thread: " <> Map.get(rooms, id, id)
      true -> "Daily thread"
    end
  end

  # `feed.list` answers no arguments and no result's content, so the page
  # has none to show.
  # A refused read keeps no rows and says so.
  defp fetch_feeds(socket) do
    case call_tool(socket, "feed.list", %{}) do
      {:ok, %{feeds: list}} when is_list(list) ->
        assign(socket, feeds: list, feeds_unread: nil)

      {:error, reason} ->
        assign(socket, feeds: [], feeds_unread: error_message(reason))
    end
  end

  defp interval_label(1), do: "Every minute"
  defp interval_label(60), do: "Every hour"
  defp interval_label(minutes) when is_integer(minutes), do: "Every #{minutes} minutes"
  defp interval_label(_minutes), do: "-"

  defp action_labels(actions) when is_list(actions),
    do: Enum.map_join(actions, ", ", &f(&1, :label))

  defp action_labels(_actions), do: ""

  defp fetch_reagents(socket) do
    all =
      case call_tool(socket, "entry.list", %{"kind" => "r", "limit" => 1000}) do
        {:ok, %{entries: list}} ->
          list

        other ->
          Logger.warning("[SchedulesLive] entry list failed: #{inspect(other)}")
          []
      end

    # Every row of `entry.list` carries its versioned reference.
    assign(socket, :reagents, Enum.map(all, & &1.entry_ref))
  end

  defp line_of(sched) do
    case f(sched, :input) do
      %{"line" => line} when is_binary(line) -> line
      _none -> ""
    end
  end

  # A cell of the schedules' table, as `CoreComponents.table/1` draws one:
  # under its column's label (`data-label`) while rows stack, a table cell
  # from the page's @5xl width.
  defp cell,
    do:
      "block px-4 py-1 [overflow-wrap:anywhere] [&_button]:[overflow-wrap:normal] " <>
        "before:block before:text-xs before:font-normal before:uppercase before:tracking-wider " <>
        "before:text-gray-500 before:content-[attr(data-label)] " <>
        "@5xl:table-cell @5xl:py-3 @5xl:before:content-none"

  defp status_badge_color("active"), do: "green"
  defp status_badge_color("paused"), do: "yellow"
  defp status_badge_color(_), do: "gray"

  # A schedule's time as the form's Frequency shows it: a preset's name
  # and its cron, a custom cron alone, and one set for one time as Once.
  defp cron_label(%{once: true} = sched), do: "Once — " <> f(sched, :cron_expression)

  defp cron_label(sched) do
    expr = f(sched, :cron_expression)

    case Enum.find(@cron_presets, fn {_label, val} -> val == expr end) do
      {label, _} -> "#{label} — #{expr}"
      nil -> expr
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, cron_presets: @cron_presets, aqua_line: @aqua_line)

    ~H"""
    <div id="schedules-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="Cron Schedules">
        <:actions>
          <.button variant="secondary" size="sm" phx-click="refresh">Refresh</.button>
          <.button variant={if @show_create, do: "ghost", else: "primary"} phx-click="toggle_create">
            {if @show_create, do: "Cancel", else: "New Schedule"}
          </.button>
        </:actions>
      </.page_header>

      <!-- Create form -->
      <div :if={@show_create}>
        <.card>
          <.form
            for={@form}
            id="schedule-form"
            phx-change="change"
            phx-submit={if @editing, do: "save", else: "create"}
            class="space-y-4 p-4"
          >
            <h3
              :if={@editing}
              class="text-sm font-medium text-text-primary"
              data-test="schedule-editing"
            >
              Edit {f(@editing, :name)}
            </h3>
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div>
                <label class="block text-xs font-medium text-gray-400 mb-1">Name</label>
                <.input name="name" value={@form[:name].value} placeholder="my-schedule" required />
              </div>
              <div>
                <label class="block text-xs font-medium text-gray-400 mb-1">Frequency</label>
                <select
                  name="cron_preset"
                  required
                  class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
                >
                  <option value="" disabled selected={@cron_preset == ""}>
                    Select a schedule...
                  </option>
                  <%= for {label, value} <- @cron_presets do %>
                    <option value={value} selected={@cron_preset == value}>
                      {label}{if value != "custom", do: " — #{value}", else: ""}
                    </option>
                  <% end %>
                </select>
              </div>
              <div :if={@cron_preset == "custom"}>
                <label class="block text-xs font-medium text-gray-400 mb-1">
                  Custom Cron Expression
                </label>
                <.input
                  name="cron_custom"
                  value={@cron_custom}
                  placeholder="*/5 * * * *"
                  required
                  class="font-mono"
                />
                <p class="mt-1 text-xs text-gray-500">
                  Format: minute hour day-of-month month day-of-week, read in UTC
                </p>
              </div>
              <div>
                <label class="block text-xs font-medium text-gray-400 mb-1">Runs</label>
                <select
                  name="target"
                  data-test="schedule-target"
                  class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
                >
                  <option value="reagent" selected={@form[:target].value != "aqua"}>
                    A reagent
                  </option>
                  <option value="aqua" selected={@form[:target].value == "aqua"}>
                    A line for Aqua
                  </option>
                </select>
              </div>
              <div :if={@form[:target].value == "aqua"} class="md:col-span-2">
                <label class="block text-xs font-medium text-gray-400 mb-1">Line for Aqua</label>
                <textarea
                  name="line"
                  required
                  rows="3"
                  data-test="schedule-line"
                  placeholder="Summarise what is unread"
                  class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
                >{@form[:line].value}</textarea>
                <p class="mt-1 text-xs text-gray-500">
                  Each time it runs, Aqua is sent this line in your daily thread, under the schedule's name. It can use every tool it is offered; what needs you signed in, such as writing a scroll, it cannot do. What needs your answer stops and waits on your screens; Aqua may go on without it.
                </p>
              </div>
              <div :if={@form[:target].value != "aqua"}>
                <label class="block text-xs font-medium text-gray-400 mb-1">Reagent</label>
                <%= if @reagents != [] do %>
                  <select
                    name="reference"
                    required
                    class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
                  >
                    <option value="" disabled selected={@form[:reference].value == ""}>
                      Select a reagent...
                    </option>
                    <%= for ref <- reagent_options(@reagents, @form[:reference].value) do %>
                      <option value={ref} selected={@form[:reference].value == ref}>{ref}</option>
                    <% end %>
                  </select>
                <% else %>
                  <.input
                    name="reference"
                    value={@form[:reference].value}
                    phx-debounce="blur"
                    placeholder="r:local.http:2.0.4"
                    required
                    class="font-mono"
                  />
                  <p class="mt-1 text-xs text-gray-500">
                    No registered reagents found. Enter a reference manually.
                  </p>
                <% end %>
              </div>
              <div :if={@form[:target].value != "aqua"}>
                <label class="block text-xs font-medium text-gray-400 mb-1">Function</label>
                <.input
                  name="function"
                  value={@form[:function].value}
                  required
                  placeholder="api#read"
                  class="font-mono"
                />
              </div>
              <div :if={@form[:target].value != "aqua"}>
                <label class="block text-xs font-medium text-gray-400 mb-1">
                  Arguments (a JSON object, optional)
                </label>
                <.input
                  name="args"
                  value={@form[:args].value}
                  placeholder='{"url":"https://example.com"}'
                  class="font-mono"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-gray-400 mb-1">Missed runs</label>
                <div class="flex gap-2">
                  <select
                    name="missed_runs"
                    class="rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
                  >
                    <option value="skip" selected={@form[:missed_runs].value != "catch_up"}>
                      Skip
                    </option>
                    <option value="catch_up" selected={@form[:missed_runs].value == "catch_up"}>
                      Catch up
                    </option>
                  </select>
                  <.input
                    name="catch_up_limit"
                    type="number"
                    value={@form[:catch_up_limit].value}
                    placeholder="how many"
                  />
                </div>
                <p class="mt-1 text-xs text-gray-500">
                  What becomes of runs the server missed while it was down: skip them, or catch up on up to this many, oldest first.
                </p>
              </div>
            </div>
            <p
              :if={@form_error}
              role="alert"
              data-test="schedule-form-error"
              class="text-sm text-red-400"
            >
              {@form_error}
            </p>
            <div class="flex justify-end gap-2">
              <.button variant="ghost" type="button" phx-click="toggle_create">Cancel</.button>
              <.button variant="primary" type="submit">
                {if @editing, do: "Save", else: "Create Schedule"}
              </.button>
            </div>
          </.form>
        </.card>
      </div>

      <.card>
        <div :if={@loading} class="py-8 text-center text-gray-500">Loading...</div>
        <%!-- What runs next of all the schedules, whichever page holds it. --%>
        <p :if={!@loading && @next} id="schedule-next" class="pb-3 text-read text-text-secondary">
          Runs next: <span class="font-medium text-text-primary">{f(@next, :name)}</span>,
          <.ago at={f(@next, :next_run_at)} exact />
        </p>
        <p
          :if={@schedules_unread}
          class="py-4 text-sm text-red-400"
          data-test="schedules-unread"
          role="alert"
        >
          {if @schedules == [], do: "The schedules", else: "The rest of the schedules"} could not be read: {@schedules_unread}
        </p>
        <div :if={!@loading && @schedules == [] && !@schedules_unread} class="py-8">
          <.empty_state message="No schedules found" />
        </div>
        <%!-- The shared table's way (`CoreComponents.table/1`): a table only
              while the page (its main, a size container) holds its nine
              columns, from @5xl; narrower, the heading is hidden from sight
              only and each row stacks its cells, each under its column's
              label, so every cell, Missed Runs' form and the row's actions
              among them, is in view with no sideways scroll. Words wrap, a
              name or reference cut short in the table is whole on hover, and
              a cell's controls wrap rather than push past it. --%>
        <div :if={!@loading && @schedules != []} id="schedule-rows">
          <table class="block w-full divide-y divide-gray-800 @5xl:table @5xl:min-w-full @5xl:table-fixed">
            <thead class="sr-only @5xl:not-sr-only">
              <tr>
                <th class="w-[13%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Name
                </th>
                <th class="w-[15%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Reference
                </th>
                <th class="w-[12%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Schedule
                </th>
                <th class="w-[16%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Missed Runs
                </th>
                <th class="w-[8%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Status
                </th>
                <th class="w-[10%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Next Run
                </th>
                <th class="w-[10%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Last Success
                </th>
                <th class="w-[6%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                  Results
                </th>
                <th class="w-[10%] px-4 py-3 text-right text-xs font-medium uppercase tracking-wider text-gray-500">
                </th>
              </tr>
            </thead>
            <tbody class="block divide-y divide-gray-800 @5xl:table-row-group">
              <%= for sched <- @schedules do %>
                <tr class={[
                  "block py-2 @5xl:table-row @5xl:py-0",
                  if(f(sched, :schedule_id) == @focused_id,
                    do: "bg-gray-800/80",
                    else: "hover:bg-gray-800/50"
                  )
                ]}>
                  <td
                    data-label="Name"
                    class={[cell(), "text-sm text-text-primary font-medium @5xl:truncate"]}
                  >
                    <span title={f(sched, :name)}>{f(sched, :name)}</span>
                    <span
                      class="block text-xs font-normal text-gray-500 truncate"
                      data-test="schedule-maker"
                      title={maker_label(sched)}
                    >
                      {maker_label(sched)}
                    </span>
                    <span
                      :if={room_label(sched, @rooms)}
                      class="block text-xs font-normal text-gray-500 truncate"
                      title={room_label(sched, @rooms)}
                      data-test="schedule-room"
                    >
                      {room_label(sched, @rooms)}
                    </span>
                  </td>
                  <td
                    data-label="Reference"
                    class={[cell(), "text-sm text-gray-300 @5xl:truncate @5xl:max-w-0"]}
                  >
                    <span
                      :if={f(sched, :reference) == @aqua_line}
                      class="text-xs text-blue-400"
                      title={line_of(sched)}
                    >
                      Aqua: {line_of(sched)}
                    </span>
                    <span
                      :if={f(sched, :reference) != @aqua_line}
                      class="font-mono text-xs text-blue-400"
                      title={f(sched, :reference)}
                    >
                      {f(sched, :reference)}
                    </span>
                  </td>
                  <td data-label="Schedule" class={[cell(), "text-sm"]}>
                    <span class="text-gray-300">{cron_label(sched)}</span>
                  </td>
                  <td data-label="Missed Runs" class={[cell(), "text-sm"]}>
                    <form
                      id={"missed-#{f(sched, :schedule_id)}"}
                      phx-submit="missed_runs"
                      class="flex flex-wrap items-center gap-1"
                    >
                      <input type="hidden" name="schedule_id" value={f(sched, :schedule_id)} />
                      <input type="hidden" name="definition" value={f(sched, :definition)} />
                      <%!-- Each field is keyed by the definition it was drawn
                      with: a row drawn again from a change made elsewhere
                      replaces them whole, so a value typed into one, which
                      the browser would keep, never goes out against a
                      definition it was not drawn with. --%>
                      <select
                        id={"missed-runs-#{f(sched, :schedule_id)}-#{f(sched, :definition)}"}
                        name="missed_runs"
                        class="rounded bg-gray-800 border border-gray-700 px-2 py-1 text-xs text-text-primary"
                      >
                        <option value="skip" selected={f(sched, :missed_runs) != "catch_up"}>
                          Skip
                        </option>
                        <option value="catch_up" selected={f(sched, :missed_runs) == "catch_up"}>
                          Catch up
                        </option>
                      </select>
                      <input
                        id={"catch-up-#{f(sched, :schedule_id)}-#{f(sched, :definition)}"}
                        name="catch_up_limit"
                        type="number"
                        min="1"
                        value={f(sched, :catch_up_limit)}
                        class="w-14 rounded bg-gray-800 border border-gray-700 px-2 py-1 text-xs text-text-primary"
                      />
                      <.button variant="ghost" type="submit" class="text-xs px-2 py-1">Save</.button>
                    </form>
                  </td>
                  <td data-label="Status" class={[cell(), "text-sm"]}>
                    <.badge color={status_badge_color(f(sched, :status))}>
                      {f(sched, :status)}
                    </.badge>
                  </td>
                  <td data-label="Next Run" class={[cell(), "text-sm"]}>
                    <span class="text-xs text-gray-400">
                      <.ago at={f(sched, :next_run_at)} exact />
                    </span>
                  </td>
                  <td data-label="Last Success" class={[cell(), "text-sm"]}>
                    <span class="text-xs text-gray-400">
                      <.ago at={f(sched, :last_run_at)} exact />
                    </span>
                  </td>
                  <td data-label="Results" class={[cell(), "text-sm text-gray-300"]}>
                    <span data-test="schedule-results">
                      Successes {f(sched, :run_count) || 0} ·
                      <span class={(f(sched, :error_count) || 0) > 0 && "text-red-400"}>
                        errors {f(sched, :error_count) || 0}
                      </span>
                    </span>
                    <p :if={f(sched, :last_error)} class="mt-1 text-xs text-red-400 break-words">
                      <.said_line id={"said-#{f(sched, :schedule_id)}"} line={f(sched, :last_error)} />
                      <.link
                        :if={f(sched, :last_execution_id)}
                        navigate={
                          PrismWeb.Focus.path(
                            @athanor_route,
                            "/executions?id=" <> f(sched, :last_execution_id)
                          )
                        }
                        class="ml-1 underline text-red-300 hover:text-red-200"
                      >
                        Open the run
                      </.link>
                    </p>
                  </td>
                  <td class={[cell(), "text-sm text-right"]}>
                    <div class="flex flex-wrap items-center gap-1 @5xl:justify-end">
                      <.button
                        variant="ghost"
                        class="text-xs px-2 py-1"
                        phx-click="edit"
                        phx-value-id={f(sched, :schedule_id)}
                        data-test="schedule-edit"
                      >
                        Edit
                      </.button>
                      <.button
                        :if={f(sched, :status) == "active"}
                        variant="ghost"
                        class="text-xs px-2 py-1"
                        phx-click="pause"
                        phx-value-id={f(sched, :schedule_id)}
                      >
                        Pause
                      </.button>
                      <.button
                        :if={f(sched, :status) == "paused"}
                        variant="ghost"
                        class="text-xs px-2 py-1"
                        phx-click="resume"
                        phx-value-id={f(sched, :schedule_id)}
                      >
                        Resume
                      </.button>
                      <.button
                        variant="danger"
                        class="text-xs px-2 py-1"
                        phx-click="ask_delete"
                        phx-value-id={f(sched, :schedule_id)}
                      >
                        Delete
                      </.button>
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
        <div :if={!@loading && @more?} class="pt-4 text-center">
          <.button variant="ghost" phx-click="show_more" data-test="schedules-more">
            Show more schedules
          </.button>
        </div>
      </.card>

      <section id="feeds" class="space-y-3">
        <h2 class="text-sm font-semibold uppercase tracking-wider text-gray-400">Feeds</h2>
        <.card>
          <p
            :if={@feeds_unread}
            class="py-4 text-sm text-red-400"
            data-test="feeds-unread"
            role="alert"
          >
            The feeds could not be read: {@feeds_unread}
          </p>
          <div :if={!@loading && @feeds == [] && !@feeds_unread} class="py-8">
            <.empty_state message="No feeds" />
          </div>
          <div :if={@feeds != []} class="overflow-x-auto">
            <table class="min-w-full divide-y divide-gray-800 table-fixed">
              <thead>
                <tr>
                  <th class="w-[14%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Name
                  </th>
                  <th class="w-[18%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Binding
                  </th>
                  <th class="w-[18%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Reagent
                  </th>
                  <th class="w-[10%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Function
                  </th>
                  <th class="w-[10%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Interval
                  </th>
                  <th class="w-[10%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Last Result
                  </th>
                  <th class="w-[12%] px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500">
                    Actions
                  </th>
                  <th class="w-[8%] px-4 py-3 text-right text-xs font-medium uppercase tracking-wider text-gray-500">
                  </th>
                </tr>
              </thead>
              <tbody class="divide-y divide-gray-800">
                <%= for feed <- @feeds do %>
                  <tr id={"feed-#{f(feed, :binding)}"} class="hover:bg-gray-800/50">
                    <td class="px-4 py-3 text-sm text-text-primary font-medium truncate">
                      <span title={f(feed, :label)}>{f(feed, :feed)}</span>
                    </td>
                    <td class="px-4 py-3 text-sm truncate max-w-0">
                      <span class="font-mono text-xs text-gray-400">{f(feed, :binding)}</span>
                    </td>
                    <td class="px-4 py-3 text-sm truncate max-w-0">
                      <span class="font-mono text-xs text-blue-400">{f(feed, :reference)}</span>
                    </td>
                    <td class="px-4 py-3 text-sm text-gray-300 truncate">{f(feed, :function)}</td>
                    <td class="px-4 py-3 text-sm text-gray-300 whitespace-nowrap">
                      {interval_label(f(feed, :interval_minutes))}
                    </td>
                    <td class="px-4 py-3 text-sm whitespace-nowrap">
                      <span class="text-xs text-gray-400">
                        <.ago at={f(feed, :at)} exact />
                      </span>
                    </td>
                    <td class="px-4 py-3 text-sm text-gray-300 truncate">
                      {action_labels(f(feed, :actions))}
                    </td>
                    <td class="px-4 py-3 text-sm text-right">
                      <.button
                        variant="danger"
                        class="text-xs px-2 py-1"
                        phx-click="ask_remove_feed"
                        phx-value-id={f(feed, :binding)}
                      >
                        Remove
                      </.button>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        </.card>
      </section>
      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end
end
