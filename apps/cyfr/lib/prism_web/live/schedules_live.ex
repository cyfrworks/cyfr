# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SchedulesLive do
  @moduledoc """
  Schedules: list, create, edit, pause, resume and delete through the
  `schedule` tool. Over the list, which is newest first and paged, one
  line says what runs next of all of them (`schedule.list` ordered by
  `next_run`), read with the list.

  A row is four parts, one drawing at every width: the schedule's name with
  what it runs under it ("Ask Aqua: ‹line›" with its thread, or a
  reagent's name and version); when it runs; its next run with its
  results, and Paused when it is; and one Manage. Manage opens the row on
  its acts (Edit, Pause or Resume, Delete), its last error with the run it
  names, and Details: the reference, the cron, who set it, what becomes of
  runs it missed and its last success. The row a focus link names
  (`?id=sched_…`) stands first, marked and open, however old it is.

  A time of day is worded on the clock of the screen that shows it
  (`when_words/3`), as every other time on the page is: the
  cron a preset sends is read in UTC and is the same for everyone, and the
  words are computed from it each time the list is read or the form
  opened, from the next time it fires and the zone this screen's browser
  reported as the page connected (`Cyfr.Day.in_zone/2`), so they follow a
  clock change, and a screen in another zone changes neither these words
  nor when anything runs;
  where the day differs there, the words name the person's day. With no
  zone known they say UTC.

  New schedule and a row's Edit open one form, in the order a person
  answers: its name; what runs, Ask Aqua first, or a reagent with its
  function and arguments; when; and what becomes of runs CYFR was off
  for, which is changed here alone. Edit prefills it with the schedule and
  saves through `schedule.update`, sending what it runs (the reference)
  only when it changed, since naming it is binding the schedule again,
  which the tool authorizes as at create. The save names the definition
  the form was opened with: a schedule changed since is refused, and the
  form shows it as it is now. A change of kind, a reagent's schedule made
  a line for Aqua or back, is the same form's choice. A refusal is said
  under the field it is of: a field left empty, a function or arguments
  that are no call, and a catch-up with no whole number of runs by the
  page, before the tool is asked; and what the tool refuses of one
  argument, which its refusal names (the name, the time, the catch-up
  limit, the reagent, its function or arguments, the line), under that
  argument's field. A refusal of no one field, or of a field the form
  does not show, is said under the form, which names it as what
  describes it. A field's
  refusal goes when that field is changed, the form's when any is, and
  all when the form is sent again; and the form keeps what was typed.
  The page makes no call off its events, so no press is left waiting.

  A press is answered where it was made: a schedule made, saved, paused or
  resumed is marked where it stands, and a refusal of a row's act is said
  in that row (`row_answer/1`); both go at the next press. A notice is
  raised only where no row is left to say it in.

  A reagent's schedule calls one of its functions: its input is the call
  document (`Prima.Call`), the function the form names and its arguments,
  a JSON object read strictly as the text first enters CYFR
  (`PrismWeb.Ops.read_call/2`); a repeated member or anything but an
  object is told in the form and saves nothing.

  A run a schedule starts records the `schedule` origin.

  A reagent's schedule gives whoever set it each new answer of its runs,
  and the form's tick says so (`answers_label/1`): the person, on a card
  (`PrismWeb.SystemLayer`), an app they approved it for, in its page
  (`schedule_answers.changes`), or Aqua, in the thread it names, when her turn
  set it or asked for it here. Cleared, the answers stay with the runs
  (`quiet`). Under it, what the reagent's
  manifest reaches is asked as CYFR would ask it in the run, always for
  this schedule or for its next run alone, nothing chosen
  (`PrismWeb.SchedulePermissions`), so a first run need not stop at a
  question the person could answer here. The answers are written once the
  schedule is, and one that could not be is said in the schedule's row.

  Aqua asks for a schedule of a reagent here: its `schedule.create` from
  a turn opens this page's form, filled in, through a link under the
  person's chat (`Aqua.Loop`), and the person's own Create makes it, for
  the thread and the agent of the turn that asked (`asked_by_turn`). The
  query `?new` opens the form with what it names: `name`,
  `cron_expression`, `reference`, `function`, `args`, `quiet`, `missed_runs` and
  `catch_up_limit`, on the reagent when it names one and on Ask Aqua
  otherwise, and the form it opened closes back to the bare page.

  A schedule may instead hold a line for Aqua: each time it runs, Aqua is sent
  the line in the person's daily thread, under the schedule's name, and uses
  the tools it is offered (`Aqua.ScheduleTurns`). The person makes one here,
  signed in, and Aqua or a crew member may make one from a turn of theirs,
  which fires in that turn's workspace thread when it worked under one. A
  schedule set for one time reads as Once; editing it keeps it once unless its
  time is changed. The newest 25 show first, and Show more adds 25 older ones
  at a time, so every live schedule can be reached and stopped: the tool says
  whether more remain. Delete and a feed's Remove ask in their operation's
  words (`Sanctum.Catalog.words/1`) with the name the owner reads for the live
  row (`Sanctum.Catalog.describe/3`), and the press acts on the row the owner
  bound, a schedule as it was then; what went is said by the name the owner
  answers. A list that could not be read says so, in the tool's words, never
  that there is none.

  Below the schedules, while there are any, the athanor's feeds
  (`feed.list`): each feed's name, binding id, reagent, function,
  interval, the time of its last accepted result and its actions' labels,
  removed through `feed.remove`. The page never shows a feed's arguments
  or a result's content. It reads them again when a result is published
  (`Cyfr.Bus.FeedPublished`) and when a run ends. A feed's fire is a
  scheduled fire to the telemetry and the tray, which name it by its
  binding id.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.SchedulePermissions
  alias PrismWeb.SystemLayer

  require Logger

  @aqua_line Arca.CronSchedule.aqua_line()

  @empty_form %{
    "name" => "",
    "target" => "aqua",
    "line" => "",
    "reference" => "",
    "function" => "",
    "args" => "",
    "quiet" => "false",
    "permit" => %{},
    "entry" => %{},
    "missed_runs" => "skip",
    "catch_up_limit" => ""
  }

  # How many schedules the page shows at first, and how many more each
  # Show more adds; and the most the `schedule` tool lists in one call.
  @page 25
  @tool_page 1000

  # The presets, by the cron each sends, which is read in UTC. One that
  # names a time of day is worded on the screen's clock (`when_words/3`),
  # from the days it fires on at an hour of UTC: every day, a set of days
  # of the week or a set of days of the month. The others read the same
  # everywhere.
  @cron_presets [
    {"* * * * *", "Every minute"},
    {"*/5 * * * *", "Every 5 minutes"},
    {"*/15 * * * *", "Every 15 minutes"},
    {"*/30 * * * *", "Every 30 minutes"},
    {"0 * * * *", "Every hour"},
    {"0 */6 * * *", "Every 6 hours"},
    {"0 */12 * * *", "Every 12 hours"},
    {"0 0 * * *", {:daily, 0}},
    {"0 9 * * *", {:daily, 9}},
    {"0 9 * * 1-5", {{:week, [1, 2, 3, 4, 5]}, 9}},
    {"0 0 * * 0", {{:week, [0]}, 0}},
    {"0 0 1 * *", {{:month, [1]}, 0}}
  ]
  @preset_crons Enum.map(@cron_presets, &elem(&1, 0))

  # The refusals a changed field takes with it, by the field's name in the
  # form: its own, and those of the fields it draws or hides.
  @takes %{
    "name" => [:name],
    "target" => [:line, :reference, :function, :args, :quiet],
    "line" => [:line],
    "reference" => [:reference],
    "function" => [:function],
    "quiet" => [:quiet],
    "args" => [:args],
    "cron_preset" => [:when, :cron],
    "cron_custom" => [:cron],
    "missed_runs" => [:limit],
    "catch_up_limit" => [:limit]
  }
  @days ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)
  # The most days of the month a cron's words name; one on more is shown
  # as written.
  @month_days 3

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
      |> assign(:asked_by_turn, nil)
      |> assign(:told_in, nil)
      |> assign(:facts, nil)
      # The row Manage opened; what the last press answered in a row,
      # `%{at: id, kind: :refused | :said, lines: [words]}`; and the row
      # just made or changed, marked where it stands. The last two go at
      # the next press.
      |> assign(:managing, nil)
      |> assign(:answer, nil)
      |> assign(:made, nil)
      # What the form refuses, each under its own field: `%{field => words}`.
      |> assign(:refused, %{})
      |> assign(:zone, (get_connect_params(socket) || %{})["time_zone"])
      |> worded()

    {:ok, socket}
  end

  @impl true
  def handle_event("toggle_create", _params, socket) do
    socket = pressed(socket)

    if socket.assigns.show_create,
      do: {:noreply, close_form(socket)},
      else: {:noreply, socket |> fetch_reagents() |> worded() |> assign(:show_create, true)}
  end

  # A row's Manage, which opens the row on its acts and closes it again.
  def handle_event("manage", %{"id" => id}, socket) do
    socket = pressed(socket)
    {:noreply, assign(socket, :managing, if(socket.assigns.managing == id, do: nil, else: id))}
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
        {:noreply, socket |> pressed() |> fetch_reagents() |> worded() |> open_edit(sched)}
    end
  end

  # Every change of the form sends the whole form, so a field the person
  # typed stands whatever else changed. A field the form no longer draws
  # (a reagent's call while it runs a line for Aqua) keeps its value.
  def handle_event("change", params, socket) do
    held = socket.assigns.form.params
    form = Map.merge(held, Map.take(params, Map.keys(@empty_form)))

    # A field changed takes its own refusal with it, and the form's.
    changed = List.first(params["_target"] || [])

    {:noreply,
     assign(socket,
       form: to_form(form),
       refused: Map.drop(socket.assigns.refused, Map.get(@takes, changed, [])),
       form_error: if(changed, do: nil, else: socket.assigns.form_error),
       cron_preset: Map.get(params, "cron_preset", socket.assigns.cron_preset),
       cron_custom: Map.get(params, "cron_custom", socket.assigns.cron_custom)
     )
     |> fetch_facts()}
  end

  # A create sends what the form holds. What the page can see is empty
  # or unreadable is refused under its field and nothing is asked of the
  # tool; what the tool then refuses is said under the field it speaks of.
  def handle_event("create", params, socket) do
    socket = socket |> pressed() |> assign(:form_error, nil) |> keep_form(params)

    case refusals(socket, params) do
      refused when refused == %{} ->
        {:noreply, create_schedule(socket, create_args(socket, params), params)}

      refused ->
        {:noreply, assign(socket, :refused, refused)}
    end
  end

  # The edited schedule saved through `schedule.update`; the schedule is
  # the one the form was opened for, never one the submission names.
  def handle_event("save", params, %{assigns: %{editing: %{} = sched}} = socket) do
    socket = socket |> pressed() |> assign(:form_error, nil) |> keep_form(params)

    with refused when refused == %{} <- refusals(socket, params),
         args = update_args(sched, params, cron_of(socket, params)),
         {:ok, saved} <- call_tool(socket, "schedule.update", args) do
      case saved do
        # One of one time that the edit left with nothing more to do.
        %{deleted: true, name: name} ->
          {:noreply,
           socket
           |> close_form()
           |> fetch_schedules()
           |> put_flash(:info, "The schedule #{name} had nothing left to do and is gone")}

        # The saved schedule is marked where it stands.
        _stands ->
          {:noreply, stands_made(socket, saved, params)}
      end
    else
      %{} = refused -> {:noreply, assign(socket, :refused, refused)}
      {:error, :schedule_changed} -> {:noreply, reopen(socket, sched)}
      {:error, reason} -> {:noreply, refuse(socket, reason)}
    end
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  def handle_event("pause", %{"id" => id}, socket), do: {:noreply, stand(socket, "pause", id)}
  def handle_event("resume", %{"id" => id}, socket), do: {:noreply, stand(socket, "resume", id)}

  def handle_event("ask_delete", %{"id" => id}, socket) do
    {:noreply,
     ask_owner(pressed(socket), id, "schedule.delete", %{"schedule_id" => id}, "schedule",
       label: "Delete",
       event: "delete"
     )}
  end

  def handle_event("ask_remove_feed", %{"id" => id}, socket) do
    {:noreply,
     ask_owner(pressed(socket), nil, "feed.remove", %{"binding" => id}, "feed",
       label: "Remove",
       event: "remove_feed"
     )}
  end

  # The press carries the arguments the owner bound when it described the
  # row the card names, so it acts on that row as it was then; that row
  # changed or gone since, even with another made under its name, it acts
  # on nothing.
  def handle_event("delete", %{"schedule_id" => id} = params, socket) do
    case call_tool(socket, "schedule.delete", Map.take(params, ["schedule_id", "definition"])) do
      {:ok, %{name: name}} ->
        {:noreply, fetch_schedules(socket) |> put_flash(:info, "Deleted the schedule #{name}")}

      {:error, {:not_found, "Schedule", ^id}} ->
        {:noreply,
         fetch_schedules(socket)
         |> put_flash(
           :error,
           "The schedule this card was drawn for is gone, so nothing was deleted."
         )}

      {:error, :schedule_changed} ->
        {:noreply,
         socket
         |> fetch_schedules()
         |> row_refused(id, "This schedule changed since you were asked, so nothing was deleted.")}

      {:error, reason} ->
        {:noreply,
         socket |> fetch_schedules() |> row_refused(id, "Failed: #{error_message(reason)}")}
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
    {:noreply, socket |> pressed() |> fetch_schedules() |> fetch_feeds() |> refetch_facts()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if connected?(socket), do: send(self(), :load)

    # `ui.schedule.focus` navigates here with `?id=sched_…`. This page has
    # no detail row to open — a schedule IS its row — so focus marks the
    # row instead of expanding it. Unlike the pages with a click-driven
    # expansion, nothing else sets this, so an absent key clears it.
    focused = focused_id(params["id"])

    {:noreply,
     socket
     |> assign(:focused_id, focused)
     |> assign(:managing, focused || socket.assigns.managing)
     |> open_new(params)}
  end

  @doc """
  What an address's query, as the page reads it (`handle_params/3`), fills
  the New Schedule form with: nil when it opens no form (no `new`), else
  each field it holds as text, one held as other than a string
  (`name[a]=b`) read as absent. The one reading of it: the page opens its
  form by it, and Aqua's offer of the page says the name it fills in by it
  (`PrismWeb.ThreadPaneLive`).
  """
  @spec prefill(map()) :: %{String.t() => String.t()} | nil
  def prefill(%{"new" => _} = params),
    do: for({key, value} <- params, is_binary(value), into: %{}, do: {key, value})

  def prefill(_params), do: nil

  # `?new` opens the New Schedule form filled with what the query names;
  # the form's own read of the reagents waits for the connection.
  defp open_new(socket, %{"new" => _} = query) do
    params = prefill(query)
    cron = params["cron_expression"] || ""

    preset =
      cond do
        cron == "" -> ""
        cron in @preset_crons -> cron
        true -> "custom"
      end

    # Aqua's offer names a reagent, and the form opens on it; one that
    # names none opens as New schedule does, on Ask Aqua.
    target = if (params["reference"] || "") == "", do: "aqua", else: "reagent"

    form =
      @empty_form
      |> Map.merge(
        Map.take(params, Map.keys(@empty_form) -- ["target", "line", "permit", "entry"])
      )
      |> Map.put("target", target)

    socket =
      assign(socket,
        show_create: true,
        offered: true,
        editing: nil,
        form_error: nil,
        refused: %{},
        cron_preset: preset,
        cron_custom: cron,
        asked_by_turn: params["asked_by_turn"],
        told_in: asked_in(socket, params["asked_by_turn"]),
        facts: nil,
        form: to_form(form)
      )

    if connected?(socket), do: socket |> fetch_reagents() |> fetch_facts(), else: socket
  end

  defp open_new(socket, _params), do: socket

  # The workspace thread a schedule the turn asked for is made for, nil for
  # the daily thread; a turn the save would refuse has none.
  defp asked_in(socket, turn) when is_binary(turn) do
    case Opus.schedule_asked_in(socket.assigns.context, turn) do
      {:ok, thread_id} -> thread_id
      {:error, _refused} -> nil
    end
  end

  defp asked_in(_socket, _none), do: nil

  defp focused_id(id) when is_binary(id) and id != "", do: id
  defp focused_id(_id), do: nil

  @impl true
  def handle_info(:load, socket) do
    {:noreply,
     socket
     |> worded()
     |> fetch_schedules()
     |> fetch_feeds()
     |> fetch_reagents()
     |> assign(:loading, false)}
  end

  # The schedule being edited moved: a run may have spent an answer its
  # form shows, or its person given one on a card.
  def handle_info(%Cyfr.Bus.Schedules{schedule_id: id}, socket) do
    socket = fetch_schedules(socket)
    editing = socket.assigns.editing

    {:noreply,
     if(editing && f(editing, :schedule_id) == id, do: refetch_facts(socket), else: socket)}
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
    {:noreply, socket |> fetch_reagents() |> refetch_facts()}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The new schedule is marked where it stands, on top of the list.
  defp create_schedule(socket, args, params) do
    case call_tool(socket, "schedule.create", args) do
      {:ok, made} -> stands_made(socket, made, params)
      {:error, reason} -> refuse(socket, reason)
    end
  end

  # A schedule made or saved, with what the form allowed its reagent
  # written for it; one that could not be written is said in its row.
  defp stands_made(socket, made, params) do
    refused = SchedulePermissions.give(socket, permissions(socket, params), made, params)
    id = f(made, :schedule_id)

    socket
    |> close_form()
    |> assign(:made, id)
    |> assign(:answer, if(refused != [], do: %{at: id, kind: :refused, lines: refused}))
    |> fetch_schedules()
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
      refused: %{},
      cron_preset: "",
      cron_custom: "",
      asked_by_turn: nil,
      told_in: nil,
      facts: nil,
      form: to_form(@empty_form)
    )
  end

  # The form opened for `sched` as listed, its time as a preset or custom.
  defp open_edit(socket, sched) do
    cron = f(sched, :cron_expression)
    preset = if cron in @preset_crons, do: cron, else: "custom"

    assign(socket,
      show_create: true,
      editing: sched,
      form_error: nil,
      refused: %{},
      cron_preset: preset,
      cron_custom: cron,
      told_in: f(sched, :thread_id),
      facts: nil,
      form: to_form(edit_params(sched))
    )
    |> fetch_facts()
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
  defp ask_owner(socket, row, operation, args, detail, opts) do
    case Sanctum.Catalog.describe(socket.assigns.context, operation, args) do
      {:ok, %{details: %{^detail => name}, takes: takes, sentence: sentence}}
      when is_binary(name) ->
        SystemLayer.ask(socket, %{
          title: PrismWeb.Ops.asked(operation, name).title,
          sentence: sentence,
          label: Keyword.fetch!(opts, :label),
          event: Keyword.fetch!(opts, :event),
          params: Map.merge(args, takes)
        })

      {:error, reason} ->
        row_refused(socket, row, "Failed: #{error_message(reason)}")
    end
  end

  # Pause or Resume: the row then stands as it is now, marked; a refusal
  # is said in it.
  defp stand(socket, act, id) do
    socket = pressed(socket)

    case call_tool(socket, "schedule." <> act, %{"schedule_id" => id}) do
      {:ok, _} -> socket |> assign(:made, id) |> fetch_schedules()
      {:error, reason} -> row_refused(socket, id, "Failed: #{error_message(reason)}")
    end
  end

  # A new press: what the last one answered in a row is taken down.
  defp pressed(socket), do: assign(socket, answer: nil, made: nil, refused: %{})

  # A refusal of a row's act is said in that row, where the press was
  # made; of a row no longer listed, or of a feed's, as a notice, there
  # being no row to say it in.
  defp row_refused(socket, id, words) do
    if is_binary(id) and Enum.any?(socket.assigns.schedules, &(f(&1, :schedule_id) == id)),
      do: assign(socket, :answer, %{at: id, kind: :refused, lines: [words]}),
      else: put_flash(socket, :error, words)
  end

  # What a create sends, of a form the page refused nothing of: the name,
  # what runs, when, and what becomes of missed runs.
  defp create_args(socket, params) do
    params
    |> missed_input()
    |> Map.merge(%{
      "name" => params["name"],
      "reference" => reference_of(params),
      "input" => input_of(params),
      "cron_expression" => cron_of(socket, params)
    })
    |> asked_for(socket)
    |> then(&if(quiet?(params), do: Map.put(&1, "quiet", true), else: &1))
  end

  # Whether the form keeps a reagent's answers with its runs: a line for
  # Aqua has no such choice.
  defp quiet?(params), do: params["target"] == "reagent" and params["quiet"] == "true"

  # The turn whose offer opened the form: the schedule is made for its
  # thread and its agent.
  defp asked_for(args, %{assigns: %{asked_by_turn: turn}}) when is_binary(turn),
    do: Map.put(args, "asked_by_turn", turn)

  defp asked_for(args, _socket), do: args

  defp reference_of(%{"target" => "aqua"}), do: @aqua_line
  defp reference_of(params), do: params["reference"]

  defp input_of(%{"target" => "aqua"} = params), do: %{"line" => params["line"]}

  defp input_of(params) do
    {:ok, call} = read_call(params["function"], params["args"] || "")
    call
  end

  # What the page itself refuses of the form as submitted, each under its
  # field: a field left empty, a function or arguments that are no call
  # (`PrismWeb.Ops.read_call/2`, in its words), and a catch-up with no
  # whole number of runs. A form refused here asks nothing of the tool.
  defp refusals(socket, params) do
    said =
      [
        name: blank?(params["name"]) && "Give the schedule a name.",
        when: socket.assigns.cron_preset == "" && "Choose when it runs.",
        cron:
          socket.assigns.cron_preset == "custom" && blank?(params["cron_custom"]) &&
            "Write the cron expression.",
        limit: limit_refusal(missed_input(params))
      ] ++ target_refusals(params)

    socket
    |> permissions(params)
    |> SchedulePermissions.refusals(params)
    |> Map.merge(for {field, words} <- said, is_binary(words), into: %{}, do: {field, words})
  end

  defp target_refusals(%{"target" => "aqua"} = params),
    do: [line: blank?(params["line"]) && "Write the line for Aqua."]

  # The function is read with no arguments, so what it is refused for is
  # its own; the arguments' refusal is whatever else the call is refused
  # for.
  defp target_refusals(params) do
    function = call_refusal(params["function"], "")
    args = call_refusal(params["function"], params["args"] || "")

    [
      reference: blank?(params["reference"]) && "Choose a reagent.",
      function: if(blank?(params["function"]), do: "Name the function.", else: function),
      args: args != function && args
    ]
  end

  defp call_refusal(function, args) do
    case read_call(function, args) do
      {:ok, _call} -> nil
      {:error, said} -> said
    end
  end

  defp limit_refusal(%{"missed_runs" => "catch_up", "catch_up_limit" => limit})
       when not is_integer(limit) or limit < 1,
       do: "Say how many runs to catch up on, as a whole number of 1 or more."

  defp limit_refusal(_missed), do: nil

  defp blank?(text), do: String.trim(text || "") == ""

  # A refusal of the tool's or the store's. The tool's refusal of one
  # argument names it in its reason (`Opus.Schedules.Provider`), and the
  # page says it at that argument's field while the form shows the field:
  # the name and the catch-up limit in the field's words, from what the
  # owner holds of them, any other in the tool's own. A refusal that names
  # no argument, or one whose field the form does not show now, is the
  # form's own, in its line under the fields: no refusal goes unsaid.
  defp refuse(socket, %Prima.Refusal{reason: {:schedule_argument, argument, detail}} = refusal) do
    case shown_field(socket, argument) do
      nil -> assign(socket, :form_error, refusal.message)
      field -> assign(socket, :refused, %{field => field_words(field, detail, refusal.message)})
    end
  end

  defp refuse(socket, reason), do: assign(socket, :form_error, error_message(reason))

  # The form's field for one of the tool's arguments, as the form stands:
  # nil for an argument it has no field for, or none drawn now.
  defp shown_field(socket, argument) do
    form = socket.assigns.form.params
    reagent? = form["target"] == "reagent"
    custom? = socket.assigns.cron_preset == "custom"

    case argument do
      "name" -> :name
      "cron_expression" when custom? -> :cron
      "cron_expression" -> :when
      "catch_up_limit" -> if form["missed_runs"] == "catch_up", do: :limit
      "reference" when reagent? -> :reference
      "input.function" when reagent? -> :function
      "input.args" when reagent? -> :args
      "quiet" when reagent? -> :quiet
      "input.line" when not reagent? -> :line
      _none_or_not_shown -> nil
    end
  end

  defp field_words(:name, said, _message) when is_binary(said), do: "The name #{said}."

  defp field_words(:limit, most, _message) when is_integer(most),
    do: "Say how many runs to catch up on, from 1 to #{most}."

  defp field_words(_field, _detail, message), do: message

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
      "quiet" => to_string(f(sched, :quiet) == true),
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
  defp update_args(sched, params, cron) do
    runs =
      %{}
      |> changed("input", input_of(params), f(sched, :input))
      |> changed("reference", reference_of(params), f(sched, :reference))

    sched
    |> update_base(params, cron)
    |> Map.merge(runs)
    |> quieted(params, f(sched, :quiet))
  end

  # A line for Aqua takes the choice away with the reagent (the tool's own).
  defp quieted(args, %{"target" => "reagent"} = params, was),
    do: changed(args, "quiet", quiet?(params), was)

  defp quieted(args, _line, _was), do: args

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
    |> fetch_facts()
  end

  # What the form shows of the reagent it names: what its manifest reaches
  # for the schedule being made or edited; of the reagent an edited schedule runs,
  # at the version it is pinned to. Read again when the form names another;
  # an entry that could not be read has none, and the save is refused in
  # the tool's words.
  defp fetch_facts(socket) do
    form = socket.assigns.form.params
    ref = if form["target"] == "reagent", do: form["reference"] || "", else: ""

    case socket.assigns.facts do
      %{reference: ^ref} -> socket
      _another -> assign(socket, :facts, facts(socket, ref))
    end
  end

  # The same read again, what the person chose and typed left as it is.
  defp refetch_facts(socket), do: socket |> assign(:facts, nil) |> fetch_facts()

  defp facts(_socket, ""), do: nil

  defp facts(socket, ref) do
    editing = socket.assigns.editing
    unmoved? = editing != nil and f(editing, :reference) == ref
    read = if unmoved?, do: f(editing, :resolved_reference), else: ref

    with {:ok, entry} <- call_tool(socket, "entry.inspect", %{"reference" => read}) do
      {permissions, unread} =
        case SchedulePermissions.read(socket, entry, editing && f(editing, :schedule_id)) do
          {:ok, permissions} -> {permissions, nil}
          {:error, reason} -> {nil, error_message(reason)}
        end

      %{
        reference: ref,
        permissions: permissions,
        permissions_unread: unread
      }
    else
      _unread -> %{reference: ref, permissions: nil, permissions_unread: nil}
    end
  end

  # What the form's reagent reaches, while the form names the one read.
  defp permissions(%{assigns: %{facts: %{reference: ref, permissions: permissions}}}, %{
         "target" => "reagent",
         "reference" => ref
       }),
       do: permissions

  defp permissions(_socket, _form), do: nil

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
    rows = focused_first(socket, rows)

    socket
    |> worded()
    |> assign(:schedules, rows)
    |> assign(:more?, more?)
    |> assign(:schedules_unread, unread)
    |> assign(:next, next_schedule(socket))
    |> assign(:rooms, rooms(socket, rows))
  end

  # The row the address names, read by itself, since it may stand on no page
  # shown.
  defp focused_first(%{assigns: %{focused_id: id}} = socket, rows) when is_binary(id) do
    case call_tool(socket, "schedule.get", %{"schedule_id" => id}) do
      {:ok, %{} = focused} -> [focused | Enum.reject(rows, &(f(&1, :schedule_id) == id))]
      {:error, _gone_or_unread} -> rows
    end
  end

  defp focused_first(_socket, rows), do: rows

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

  # The title of each workspace thread a shown schedule starts turns in,
  # by its line for Aqua or its reagent's answers, by id; one that does not
  # read is shown by its id. Any other starts none.
  defp rooms(socket, schedules) do
    actor = Sanctum.Context.actor(socket.assigns[:context])

    for sched <- schedules,
        f(sched, :reference) == @aqua_line or answers_agent?(sched),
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

  # Who set a schedule (`Prima.Question.Caller`'s spelling): the person, the
  # agent whose turn did, an app they approved it for, or an API key.
  defp maker_label(sched) do
    case {f(sched, :maker), f(sched, :set_by)} do
      {maker, _aqua} when is_binary(maker) -> "Set by " <> maker
      {nil, "tincture:" <> app} -> "Set by the app " <> app
      {nil, "key:" <> _id} -> "Set by an API key"
      _person -> "Set by you"
    end
  end

  # Whether each new answer of its runs starts a turn of the agent that set it.
  defp answers_agent?(sched),
    do: match?("agent:" <> _agent, f(sched, :set_by)) and f(sched, :quiet) != true

  # Where what a schedule brings goes: a line for Aqua each time it runs, a
  # reagent's answers to whoever set it, or nowhere while they stay with the
  # runs, as a key's always do.
  defp room_label(sched, rooms) do
    room =
      case f(sched, :thread_id) do
        nil -> "Daily thread"
        id -> "Workspace thread: " <> Map.get(rooms, id, id)
      end

    cond do
      f(sched, :reference) == @aqua_line -> room
      f(sched, :quiet) == true -> goes_to(nil, room)
      true -> goes_to(answers_to(%{editing: sched}), room)
    end
  end

  defp goes_to(:aqua, room), do: "Answers go to Aqua. #{room}"
  defp goes_to({:app, app}, _room), do: "Answers go to the app #{app}"
  defp goes_to(:person, _room), do: "Shows you each new answer"
  defp goes_to(nil, _room), do: "Answers stay with its runs"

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

  # A reagent as a person reads it: its name and version, "http 2.0.4",
  # with its publisher before the name when that is not this CYFR's own.
  # The whole reference stands under a row's Details. What does not read
  # as a reference is drawn as it is.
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

  # ————— when a schedule runs, in the person's words —————

  # The presets' words on this screen's clock now, by cron, and whether
  # its zone is known: read again with the list and as the form opens, so
  # they follow its clock changes.
  defp worded(%{assigns: %{zone: zone}} = socket) do
    now = DateTime.utc_now()
    to_local = &Cyfr.Day.in_zone(zone, &1)

    socket
    |> assign(:whens, for(cron <- @preset_crons, do: {cron, when_words(cron, now, to_local)}))
    |> assign(:clock, {now, to_local})
    |> assign(:zoned, to_local.(now) != nil)
  end

  @doc """
  A cron's words for the person: a preset's, or those of a cron that runs
  at one time of day every day, on a set of days of the week, or on at
  most #{@month_days} days of the month, none after the 28th; nil for any other
  (several times, days of the month and of the week both restricted),
  which is shown as written.

  A preset that names no time of day reads the same everywhere. One that
  does, and any other cron so worded, is worded from the next time it
  fires at or after `now`, read on the person's clock by `to_local` (an
  instant of UTC to the same instant in their zone, or nil when their zone
  is not known): the hour is theirs at that firing, so the words move with
  a clock change, and where their date differs from UTC's then, the days
  named are theirs (the weekdays read "Tuesday to Saturday", the 1st of
  the month "The last day of every month"); a day of the month that moves
  to one not every month has is no words. Days of the week read as the
  weekdays, the weekends, one day, a run ("Tuesday to Saturday") or their
  names ("Monday, Wednesday and Friday"). With no zone known the hour is
  said in UTC.
  """
  @spec when_words(String.t(), DateTime.t(), (DateTime.t() -> DateTime.t() | nil)) ::
          String.t() | nil
  def when_words(cron, %DateTime{} = now, to_local) when is_function(to_local, 1) do
    case List.keyfind(@cron_presets, cron, 0) || one_time_of_day(cron) do
      nil ->
        nil

      {_cron, words} when is_binary(words) ->
        words

      {_cron, {kind, hour}} ->
        when_words(kind, {hour, 0}, now, to_local)

      {_cron, {kind, hour, minute}} ->
        when_words(kind, {hour, minute}, now, to_local)
    end
  end

  defp when_words(kind, at, now, to_local) do
    fires = next_fire(kind, at, now)

    case to_local.(fires) do
      %DateTime{} = local ->
        shift = Date.diff(DateTime.to_date(local), DateTime.to_date(fires))
        in_words(kind, clock(local), shift)

      nil ->
        in_words(kind, clock(fires) <> " UTC", 0)
    end
  end

  # A cron of one time of day, by what it fires on as the scheduler reads it
  # (`Opus.cron/1`), however it is spelled: one minute and one hour, every
  # month, and every day, a set of days of the week, or a few days of the
  # month no later than the 28th, which every month has.
  defp one_time_of_day(cron) do
    with {:ok, %{minute: [minute], hour: [hour], month: month, dom: dom, dow: dow}} <-
           Opus.cron(cron),
         true <- every?(month, 1..12),
         kind when kind != nil <- timed_kind(every?(dom, 1..31), dom, every?(dow, 0..6), dow) do
      {cron, {kind, hour, minute}}
    else
      _other -> nil
    end
  end

  defp every?(values, range), do: Enum.sort(Enum.uniq(values)) == Enum.to_list(range)

  defp timed_kind(true, _dom, true, _dow), do: :daily
  defp timed_kind(true, _dom, false, dow), do: {:week, Enum.sort(Enum.uniq(dow))}

  defp timed_kind(false, dom, true, _dow) do
    days = Enum.sort(Enum.uniq(dom))
    if length(days) <= @month_days and List.last(days) <= 28, do: {:month, days}
  end

  defp timed_kind(_dom?, _dom, _dow?, _dow), do: nil

  # The next instant, at or after `now`, a cron of `kind` fires at `hour`
  # and `minute` UTC: the first day from then it fires on.
  defp next_fire(kind, {hour, minute}, now) do
    at = fn date -> DateTime.new!(date, Time.new!(hour, minute, 0), "Etc/UTC") end
    today = DateTime.to_date(now)
    from = if DateTime.compare(at.(today), now) == :lt, do: Date.add(today, 1), else: today
    at.(Enum.find(Date.range(from, Date.add(from, 31)), &fires_on?(kind, &1)))
  end

  defp fires_on?(:daily, _date), do: true
  defp fires_on?({:week, days}, date), do: rem(Date.day_of_week(date), 7) in days
  defp fires_on?({:month, days}, date), do: date.day in days

  # The words of a cron of `kind` at `clock`, its days moved by `shift`
  # (the person's date less UTC's at a firing: -1, 0 or 1), or nil where
  # the days moved are none that can be said truly.
  defp in_words(:daily, clock, _shift), do: "Every day at #{clock}"

  defp in_words({:week, days}, clock, shift) do
    local = days |> Enum.map(&rem(&1 + shift + 7, 7)) |> Enum.sort_by(&rem(&1 + 6, 7))
    "#{week_words(local)} at #{clock}"
  end

  defp in_words({:month, days}, clock, shift) do
    case month_days(days, shift) do
      nil ->
        nil

      [first | rest] ->
        "The #{joined([first | Enum.map(rest, &("the " <> &1))])} of every month at #{clock}"
    end
  end

  # Days of the week (0 Sunday to 6 Saturday), Monday first, in words.
  defp week_words([1, 2, 3, 4, 5]), do: "Weekdays"
  defp week_words([6, 0]), do: "Weekends"
  defp week_words([day]), do: "Every #{day_name(day)}"

  defp week_words(days) do
    case {run(days), length(days)} do
      {{first, last}, 2} -> "#{day_name(first)} and #{day_name(last)}"
      {{first, last}, _count} -> "#{day_name(first)} to #{day_name(last)}"
      {nil, _count} -> days |> Enum.map(&day_name/1) |> joined()
    end
  end

  # Days that follow one another round the week, as their first and their
  # last: Friday to Monday is one, and Sunday and Monday.
  defp run(days) when length(days) >= 2 do
    count = length(days)

    Enum.find_value(days, fn first ->
      following = for step <- 0..(count - 1), do: rem(first + step, 7)
      if Enum.sort(following) == Enum.sort(days), do: {first, List.last(following)}
    end)
  end

  defp run(_days), do: nil

  defp day_name(day), do: Enum.at(@days, rem(day + 6, 7))

  # Days of the month moved a day by the zone: one later is a day every
  # month has only up to the 28th, one earlier makes the 1st the last day.
  defp month_days(days, 0), do: Enum.map(days, &ordinal/1)

  defp month_days(days, 1) do
    if List.last(days) < 28, do: Enum.map(days, &ordinal(&1 + 1))
  end

  defp month_days(days, -1) do
    {firsts, others} = Enum.split_with(days, &(&1 == 1))
    Enum.map(others, &ordinal(&1 - 1)) ++ Enum.map(firsts, fn _ -> "last day" end)
  end

  defp month_days(_days, _shift), do: nil

  defp ordinal(day) when day in 11..13, do: "#{day}th"

  defp ordinal(day) do
    case rem(day, 10) do
      1 -> "#{day}st"
      2 -> "#{day}nd"
      3 -> "#{day}rd"
      _ -> "#{day}th"
    end
  end

  # Words joined as a person lists them: "a", "a and b", "a, b and c".
  defp joined([one]), do: one

  defp joined(words) do
    {init, [last]} = Enum.split(words, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  # An instant's time of day as a person says it: "8:00 AM".
  defp clock(%DateTime{hour: hour, minute: minute}) do
    twelve = if rem(hour, 12) == 0, do: 12, else: rem(hour, 12)
    half = if hour < 12, do: "AM", else: "PM"
    "#{twelve}:#{String.pad_leading(Integer.to_string(minute), 2, "0")} #{half}"
  end

  # What a row says of when its schedule runs, on the clock the page read
  # (`worded/1`): its cron's words, or nil for one set for one time or by a
  # cron no words say.
  defp preset_words(_clock, %{once: true}), do: nil

  defp preset_words({now, to_local}, sched),
    do: when_words(f(sched, :cron_expression) || "", now, to_local)

  defp once?(sched), do: match?(%{once: true}, sched)

  # What becomes of runs CYFR was off for, among a row's details.
  defp missed_words(sched) do
    case {f(sched, :missed_runs), f(sched, :catch_up_limit)} do
      {"catch_up", limit} when is_integer(limit) -> "catches up on up to #{limit}"
      {"catch_up", _none} -> "catches up"
      _skip -> "skipped"
    end
  end

  defp managing?(assigns, id), do: assigns.managing == id

  defp runs_words(count) when count == 1, do: "1 run"
  defp runs_words(count), do: "#{count} runs"

  defp errors_words(count) when count == 1, do: "1 error"
  defp errors_words(count), do: "#{count} errors"

  # The tick over a reagent's answers, by who the schedule is, or would be,
  # set by: a turn's schedule, or one a turn asked for here, is Aqua's, and
  # a key's shows nobody its answers, so its form has no tick.
  defp answers_to(%{editing: nil, asked_by_turn: turn}),
    do: if(is_binary(turn), do: :aqua, else: :person)

  defp answers_to(%{editing: sched}) do
    case f(sched, :set_by) do
      "agent:" <> _agent -> :aqua
      "key:" <> _id -> nil
      "tincture:" <> app -> {:app, app}
      _person -> :person
    end
  end

  defp answers_label(:aqua), do: "Send each new answer to Aqua"
  defp answers_label(:person), do: "Show me each new answer"
  defp answers_label({:app, app}), do: "Give each new answer to the app " <> app

  defp answers_hint(:person, _room),
    do:
      "On a card, wherever you are in CYFR. The same answer again, or none, shows nothing. " <>
        "Cleared, its answers stay with its runs."

  defp answers_hint({:app, _app}, _room),
    do:
      "Its page shows them when you open it. The same answer again, or none, gives it nothing. " <>
        "Cleared, its answers stay with its runs."

  defp answers_hint(:aqua, room) do
    thread = if room, do: "the thread that asked for this", else: "that day's daily thread"

    "In #{thread}, once nothing else runs there, the newest only, as one turn. The same " <>
      "answer again, or none, starts no turn. Cleared, its answers stay with its runs."
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, aqua_line: @aqua_line, answers_to: answers_to(assigns))

    ~H"""
    <div id="schedules-page" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title="Schedules" explain="Things CYFR runs for you at set times.">
        <:actions>
          <.button variant="ghost" size="sm" phx-click="refresh">Refresh</.button>
          <%!-- An open form has its own Cancel, beside its solid button. --%>
          <.button :if={!@show_create} phx-click="toggle_create">New schedule</.button>
        </:actions>
      </.page_header>

      <%!-- The one form, for a new schedule and for a row's Edit: its name,
           what runs, when, and what becomes of runs CYFR was off for. --%>
      <.part
        :if={@show_create}
        id="schedule-edit"
        title={if @editing, do: "Edit #{f(@editing, :name)}", else: "A new schedule"}
      >
        <.form
          for={@form}
          id="schedule-form"
          phx-change="change"
          phx-submit={if @editing, do: "save", else: "create"}
          aria-describedby={@form_error && "schedule-form-error"}
          class="max-w-xl space-y-5"
        >
          <span :if={@editing} class="sr-only" data-test="schedule-editing">
            Edit {f(@editing, :name)}
          </span>
          <.form_field
            label="Name"
            for="schedule-name"
            refusal={@refused[:name]}
          >
            <.input
              id="schedule-name"
              name="name"
              value={@form[:name].value}
              placeholder="morning-summary"
            />
          </.form_field>

          <.form_field label="What runs" for="schedule-target">
            <select
              id="schedule-target"
              name="target"
              data-test="schedule-target"
              class={["w-full", field_class()]}
            >
              <option value="aqua" selected={@form[:target].value != "reagent"}>Ask Aqua</option>
              <option value="reagent" selected={@form[:target].value == "reagent"}>
                Run a reagent
              </option>
            </select>
          </.form_field>

          <.form_field
            :if={@form[:target].value != "reagent"}
            label="What to ask"
            for="schedule-line"
            hint="Each time it runs, Aqua is sent this line in your daily thread. What needs your answer stops and waits on your screens; Aqua may go on without it."
            refusal={@refused[:line]}
          >
            <textarea
              id="schedule-line"
              name="line"
              rows="3"
              data-test="schedule-line"
              placeholder="Summarise what is unread"
              aria-describedby="schedule-line-refusal"
              class={["w-full", field_class()]}
            >{@form[:line].value}</textarea>
          </.form_field>

          <.form_field
            :if={@form[:target].value == "reagent"}
            label="Reagent"
            for="schedule-reference"
            hint={if @reagents == [], do: "No reagent could be listed. Type its reference."}
            refusal={@refused[:reference]}
          >
            <select
              :if={@reagents != []}
              id="schedule-reference"
              name="reference"
              aria-describedby="schedule-reference-refusal"
              class={["w-full", field_class()]}
            >
              <option value="" disabled selected={@form[:reference].value == ""}>
                Choose a reagent…
              </option>
              <option
                :for={ref <- reagent_options(@reagents, @form[:reference].value)}
                value={ref}
                selected={@form[:reference].value == ref}
              >
                {reagent_words(ref)}
              </option>
            </select>
            <.input
              :if={@reagents == []}
              id="schedule-reference"
              name="reference"
              value={@form[:reference].value}
              phx-debounce="blur"
              placeholder="r:local.http:2.0.4"
              class="font-mono"
            />
          </.form_field>
          <.form_field
            :if={@form[:target].value == "reagent"}
            label="Function"
            for="schedule-function"
            refusal={@refused[:function]}
          >
            <.input
              id="schedule-function"
              name="function"
              value={@form[:function].value}
              placeholder="api#read"
              class="font-mono"
            />
          </.form_field>
          <.form_field
            :if={@form[:target].value == "reagent"}
            label="Arguments"
            for="schedule-args"
            hint="A JSON object. Leave empty for none."
            refusal={@refused[:args]}
          >
            <textarea
              id="schedule-args"
              name="args"
              rows="3"
              placeholder='{"url":"https://example.com"}'
              aria-describedby="schedule-args-refusal"
              class={["w-full font-mono", field_class()]}
            >{@form[:args].value}</textarea>
          </.form_field>

          <.tick_field
            :if={@form[:target].value == "reagent" && @answers_to}
            label={answers_label(@answers_to)}
            for="schedule-answers"
            hint={answers_hint(@answers_to, @told_in)}
            refusal={@refused[:quiet]}
          >
            <input type="hidden" name="quiet" value="true" />
            <input
              type="checkbox"
              id="schedule-answers"
              name="quiet"
              value="false"
              checked={@form[:quiet].value != "true"}
              aria-describedby={
                if @refused[:quiet], do: "schedule-answers-refusal", else: "schedule-answers-hint"
              }
              class="mt-0.5 h-4 w-4 rounded border-border-default"
            />
          </.tick_field>
          <SchedulePermissions.permissions
            :if={@form[:target].value == "reagent" && @facts && @facts.permissions}
            permissions={@facts.permissions}
            params={@form.params}
            refused={@refused}
          />
          <p
            :if={@form[:target].value == "reagent" && @facts && @facts.permissions_unread}
            class="text-note text-status-error"
            role="alert"
            data-test="schedule-permissions-unread"
          >
            What it may do could not be read: {@facts.permissions_unread}
          </p>

          <.form_field label="When" for="schedule-when" refusal={@refused[:when]}>
            <select
              id="schedule-when"
              name="cron_preset"
              aria-describedby="schedule-when-refusal"
              class={["w-full", field_class()]}
            >
              <option value="" disabled selected={@cron_preset == ""}>Choose when…</option>
              <option
                :for={{cron, words} <- @whens}
                value={cron}
                selected={@cron_preset == cron}
                data-cron={cron}
              >
                {words}
              </option>
              <option value="custom" selected={@cron_preset == "custom"}>
                Custom, by a cron expression
              </option>
            </select>
            <p
              :if={@cron_preset not in ["", "custom"]}
              class="text-note text-text-muted"
              data-test="schedule-cron"
            >
              As a cron expression, read in UTC: <code>{@cron_preset}</code>
            </p>
            <p class="max-w-prose-line text-note text-text-muted" data-test="schedule-zone">
              {if @zoned,
                do: "A schedule runs at the same moment everywhere; the times shown are yours.",
                else: "A schedule runs at the same moment everywhere; the times shown are in UTC."}
            </p>
          </.form_field>
          <.form_field
            :if={@cron_preset == "custom"}
            label="Cron expression"
            for="schedule-cron-custom"
            hint="Format: minute hour day-of-month month day-of-week, read in UTC"
            refusal={@refused[:cron]}
          >
            <.input
              id="schedule-cron-custom"
              name="cron_custom"
              value={@cron_custom}
              placeholder="*/5 * * * *"
              class="font-mono"
            />
          </.form_field>

          <.form_field
            label="If CYFR was off at the time"
            for="schedule-missed"
            hint="Skip the runs it missed, or catch up on them when it is back, oldest first."
          >
            <select
              id="schedule-missed"
              name="missed_runs"
              class={[["w-full", field_class()], "w-auto"]}
            >
              <option value="skip" selected={@form[:missed_runs].value != "catch_up"}>Skip</option>
              <option value="catch_up" selected={@form[:missed_runs].value == "catch_up"}>
                Catch up
              </option>
            </select>
          </.form_field>
          <.form_field
            :if={@form[:missed_runs].value == "catch_up"}
            label="How many runs at most"
            for="schedule-catch-up"
            refusal={@refused[:limit]}
          >
            <.input
              id="schedule-catch-up"
              name="catch_up_limit"
              type="number"
              value={@form[:catch_up_limit].value}
              class="w-44"
            />
          </.form_field>

          <.field_refusal :if={@form_error} id="schedule-form-error">
            <span data-test="schedule-form-error">{@form_error}</span>
          </.field_refusal>
          <div class="flex flex-wrap items-center gap-2">
            <.button type="submit">
              {if @editing, do: "Save", else: "Create schedule"}
            </.button>
            <.button variant="ghost" type="button" phx-click="toggle_create">Cancel</.button>
          </div>
        </.form>
      </.part>

      <.card>
        <.live_loading :if={@loading} />
        <%!-- What runs next of all the schedules, whichever page holds it. A
             name of one long word breaks, as a row's does, so the line
             never runs wider than the page. --%>
        <p
          :if={!@loading && @next}
          id="schedule-next"
          class="min-w-0 pb-3 text-read text-text-secondary [overflow-wrap:anywhere]"
        >
          Runs next: <span class="font-medium text-text-primary">{f(@next, :name)}</span>,
          <.ago at={f(@next, :next_run_at)} exact />
        </p>
        <p
          :if={@schedules_unread}
          class="py-4 text-read text-status-error"
          data-test="schedules-unread"
          role="alert"
        >
          {if @schedules == [], do: "The schedules", else: "The rest of the schedules"} could not be read: {@schedules_unread}
        </p>
        <div :if={!@loading && @schedules == [] && !@schedules_unread} class="py-8">
          <.empty_state message="No schedules yet" />
        </div>
        <%!-- A row is four parts at every width: side by side while the page
             (its main, a size container) holds them, from @3xl, and one
             under the other when narrower, the name first. Words wrap, so
             nothing scrolls sideways. --%>
        <ul
          :if={!@loading && @schedules != []}
          id="schedule-rows"
          class="divide-y divide-border-default"
        >
          <li
            :for={sched <- @schedules}
            id={"schedule-" <> f(sched, :schedule_id)}
            data-schedule={f(sched, :schedule_id)}
            data-focused={f(sched, :schedule_id) == @focused_id}
            class={[
              "space-y-3 py-4",
              f(sched, :schedule_id) == @focused_id && "rounded-lg bg-surface-overlay px-3",
              made_class(@made == f(sched, :schedule_id))
            ]}
          >
            <div class="grid items-start gap-x-6 gap-y-2 @3xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)_minmax(0,2fr)_auto]">
              <div class="min-w-0 space-y-0.5 [overflow-wrap:anywhere]" data-part="name">
                <div class="text-read font-medium text-text-primary" data-test="schedule-name">
                  {f(sched, :name)}
                </div>
                <div class="text-note text-text-secondary" data-test="schedule-runs">
                  {if f(sched, :reference) == @aqua_line,
                    do: "Ask Aqua: " <> line_of(sched),
                    else: reagent_words(f(sched, :reference))}
                </div>
                <div class="text-note text-text-muted" data-test="schedule-room">
                  {room_label(sched, @rooms)}
                </div>
              </div>
              <div
                class="min-w-0 text-read text-text-primary"
                data-part="when"
                data-test="schedule-when"
              >
                <span :if={once?(sched)}>Once</span>
                <span :if={preset_words(@clock, sched)}>{preset_words(@clock, sched)}</span>
                <code
                  :if={!once?(sched) and is_nil(preset_words(@clock, sched))}
                  class="text-note"
                  title="A cron expression, read in UTC"
                >
                  {f(sched, :cron_expression)}
                </code>
              </div>
              <div class="min-w-0 space-y-0.5 text-note text-text-secondary" data-part="next">
                <div data-test="schedule-next-run">
                  Next <.ago at={f(sched, :next_run_at)} exact />
                </div>
                <div data-test="schedule-results">
                  {runs_words(f(sched, :run_count) || 0)},
                  <span class={(f(sched, :error_count) || 0) > 0 && "text-status-error"}>
                    {errors_words(f(sched, :error_count) || 0)}
                  </span>
                </div>
                <div
                  :if={f(sched, :status) == "paused"}
                  class="font-medium text-status-warning"
                  data-test="schedule-status"
                >
                  Paused
                </div>
              </div>
              <div data-part="manage">
                <.button
                  variant="secondary"
                  size="sm"
                  phx-click="manage"
                  phx-value-id={f(sched, :schedule_id)}
                  aria-expanded={to_string(managing?(assigns, f(sched, :schedule_id)))}
                  aria-controls={"schedule-manage-" <> f(sched, :schedule_id)}
                  data-test="schedule-manage"
                >
                  Manage
                </.button>
              </div>
            </div>

            <div
              :if={@answer && @answer.at == f(sched, :schedule_id)}
              data-answer={f(sched, :schedule_id)}
            >
              <.row_answer answer={@answer} />
            </div>

            <%!-- The row's acts are drawn closed until Manage opens them. --%>
            <div
              hidden={not managing?(assigns, f(sched, :schedule_id))}
              id={"schedule-manage-" <> f(sched, :schedule_id)}
              data-test="schedule-manage-panel"
              class="space-y-3 rounded-lg bg-surface-base p-3"
            >
              <div class="flex flex-wrap gap-2">
                <.button
                  variant="ghost"
                  size="sm"
                  phx-click="edit"
                  phx-value-id={f(sched, :schedule_id)}
                  data-test="schedule-edit"
                >
                  Edit
                </.button>
                <.button
                  :if={f(sched, :status) == "active"}
                  variant="ghost"
                  size="sm"
                  phx-click="pause"
                  phx-value-id={f(sched, :schedule_id)}
                >
                  Pause
                </.button>
                <.button
                  :if={f(sched, :status) == "paused"}
                  variant="ghost"
                  size="sm"
                  phx-click="resume"
                  phx-value-id={f(sched, :schedule_id)}
                >
                  Resume
                </.button>
                <.button
                  variant="danger"
                  size="sm"
                  phx-click="ask_delete"
                  phx-value-id={f(sched, :schedule_id)}
                >
                  Delete
                </.button>
              </div>
              <p
                :if={f(sched, :refused)}
                class="text-note text-status-error [overflow-wrap:anywhere]"
                data-test="schedule-refused"
              >
                <.said_line id={"refused-#{f(sched, :schedule_id)}"} line={f(sched, :refused)} />
              </p>
              <p
                :if={f(sched, :last_error)}
                class="text-note text-status-error [overflow-wrap:anywhere]"
                data-test="schedule-last-error"
              >
                <.said_line id={"said-#{f(sched, :schedule_id)}"} line={f(sched, :last_error)} />
                <.link
                  :if={f(sched, :last_execution_id)}
                  navigate={
                    PrismWeb.Focus.path(
                      @athanor_route,
                      "/executions?id=" <> f(sched, :last_execution_id)
                    )
                  }
                  class="ml-1 underline"
                >
                  Open the run
                </.link>
              </p>
              <.details_fold id={"schedule-details-" <> f(sched, :schedule_id)}>
                <dl
                  class="grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-1 text-note text-text-secondary"
                  data-test="schedule-details"
                >
                  <dt :if={f(sched, :reference) != @aqua_line} class="text-text-muted">Runs</dt>
                  <dd
                    :if={f(sched, :reference) != @aqua_line}
                    class="font-mono [overflow-wrap:anywhere]"
                    data-test="schedule-reference"
                  >
                    {f(sched, :reference)}
                  </dd>
                  <%!-- The cron stands here unless the row itself shows it. --%>
                  <dt :if={once?(sched) or preset_words(@clock, sched)} class="text-text-muted">
                    Cron, in UTC
                  </dt>
                  <dd
                    :if={once?(sched) or preset_words(@clock, sched)}
                    class="font-mono"
                    data-test="schedule-cron-expression"
                  >
                    {f(sched, :cron_expression)}
                  </dd>
                  <dd class="col-span-2 [overflow-wrap:anywhere]" data-test="schedule-maker">
                    {maker_label(sched)}
                  </dd>
                  <dt class="text-text-muted">Missed runs</dt>
                  <dd data-test="schedule-missed">{missed_words(sched)}</dd>
                  <dt class="text-text-muted">Last completed run</dt>
                  <dd data-test="schedule-last-success">
                    <.ago at={f(sched, :last_run_at)} exact />
                  </dd>
                </dl>
              </.details_fold>
            </div>
          </li>
        </ul>
        <div :if={!@loading && @more?} class="pt-4 text-center">
          <.button variant="ghost" phx-click="show_more" data-test="schedules-more">
            Show more schedules
          </.button>
        </div>
      </.card>

      <%!-- The feeds, while there are any, or while they could not be read. --%>
      <.part
        :if={@feeds != [] or @feeds_unread}
        id="feeds"
        title="Feeds"
        explain="What a canvas asked CYFR to fetch at an interval."
      >
        <p
          :if={@feeds_unread}
          class="py-2 text-read text-status-error"
          data-test="feeds-unread"
          role="alert"
        >
          The feeds could not be read: {@feeds_unread}
        </p>
        <ul :if={@feeds != []} class="divide-y divide-border-default">
          <li
            :for={feed <- @feeds}
            id={"feed-#{f(feed, :binding)}"}
            class="grid items-start gap-x-6 gap-y-1 py-3 @3xl:grid-cols-[minmax(0,2fr)_minmax(0,2fr)_minmax(0,2fr)_auto]"
          >
            <div class="min-w-0 [overflow-wrap:anywhere]">
              <div class="text-read font-medium text-text-primary" title={f(feed, :label)}>
                {f(feed, :feed)}
              </div>
              <div class="font-mono text-note text-text-muted">{f(feed, :binding)}</div>
            </div>
            <div class="min-w-0 text-note text-text-secondary [overflow-wrap:anywhere]">
              <div title={f(feed, :reference)}>{reagent_words(f(feed, :reference))}</div>
              <div class="font-mono text-text-muted">{f(feed, :function)}</div>
            </div>
            <div class="min-w-0 text-note text-text-secondary">
              <div>{interval_label(f(feed, :interval_minutes))}</div>
              <div>Last result <.ago at={f(feed, :at)} exact /></div>
              <div :if={action_labels(f(feed, :actions)) != ""}>
                {action_labels(f(feed, :actions))}
              </div>
            </div>
            <div>
              <.button
                variant="danger"
                size="sm"
                phx-click="ask_remove_feed"
                phx-value-id={f(feed, :binding)}
              >
                Remove
              </.button>
            </div>
          </li>
        </ul>
      </.part>
      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end
end
