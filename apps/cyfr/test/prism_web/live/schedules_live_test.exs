# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SchedulesLiveTest do
  use PrismWeb.ConnCase, async: false

  # The test guest's WIT folder, as a publish carries it beside the binary.
  @wit Cyfr.Test.Guests.unit_files(:reagent)

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | athanor_id: seated_athanor().id, user_id: user.user_id}

    wasm = Cyfr.Test.Guests.wasm(:reagent)

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        wasm,
        %{
          name: "schedule-target",
          version: "0.1.0",
          description: "Schedule target"
        },
        unit_files: @wit
      )

    {view, _html} = mount_athanor(conn, "/schedules")
    render_click(view, "toggle_create")
    render_change(view, "change", %{"cron_preset" => "custom"})

    params = %{
      "name" => "console-schedule-#{System.unique_integer([:positive])}",
      "reference" => "r:local.schedule-target",
      "cron_custom" => "0 0 1 1 *",
      "function" => "api#run",
      "args" => ~s({"trap":false})
    }

    {:ok, conn: conn, view: view, ctx: ctx, params: params}
  end

  defp schedule(ctx, params),
    do: Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

  test "creation holds the call document, its values kept, and the form names no profile",
       %{
         view: view,
         ctx: ctx,
         params: params
       } do
    refute has_element?(view, ~s(#schedule-form [name="profile_id"]))
    render_submit(view, "create", params)

    assert {:ok, schedule} =
             Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

    assert Jason.decode!(schedule.input) == %{
             "function" => "api#run",
             "args" => %{"trap" => false}
           }

    refute :sys.get_state(view.pid).socket.assigns.show_create
  end

  # N25: the schedules' table is drawn as the shared table is: no
  # sideways scroll and no cell held to one line; while the page is
  # narrower than its nine columns each row stacks its cells under their
  # labels, Missed Runs' form and the row's actions among them; a name or
  # reference cut short in the wide table is whole on hover.
  test "a schedule's row stacks under its labels and nothing scrolls sideways",
       %{view: view, params: params} do
    render_submit(view, "create", params)

    [table] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("table")
      |> Enum.filter(&(LazyHTML.text(&1) =~ "Missed Runs"))

    html = LazyHTML.to_html(table)
    refute html =~ "whitespace-nowrap"
    refute view |> element("#schedule-rows") |> render() =~ "overflow-x-auto"
    rows = table
    classes = table |> LazyHTML.attribute("class") |> hd() |> String.split()
    assert "block" in classes and "@5xl:table" in classes

    [row] = rows |> LazyHTML.query("tbody tr") |> Enum.to_list()

    assert row |> LazyHTML.query("td") |> Enum.flat_map(&LazyHTML.attribute(&1, "data-label")) ==
             [
               "Name",
               "Reference",
               "Schedule",
               "Missed Runs",
               "Status",
               "Next Run",
               "Last Success",
               "Results"
             ]

    for cell <- LazyHTML.query(row, "td") do
      assert "[overflow-wrap:anywhere]" in (cell
                                            |> LazyHTML.attribute("class")
                                            |> hd()
                                            |> String.split())
    end

    assert row |> LazyHTML.query(~s(span[title="#{params["name"]}"])) |> Enum.count() == 1
    assert row |> LazyHTML.query(~s(span[title="r:local.schedule-target"])) |> Enum.count() == 1
    assert row |> LazyHTML.query(~s(form.flex-wrap)) |> Enum.count() == 1
    assert row |> LazyHTML.query(~s(td:last-child div.flex-wrap button)) |> Enum.count() >= 3
  end

  # The arguments' text first enters CYFR here: a repeated member is
  # refused with its path, never resolved to one of its values.
  test "malformed, non-object and repeated-member arguments refuse without creating a schedule",
       %{
         view: view,
         ctx: ctx,
         params: params
       } do
    for {args, said} <- [
          {"{broken", "The arguments are not valid JSON."},
          {"[]", "The arguments must be a JSON object"},
          {"null", "The arguments must be a JSON object"},
          {"false", "The arguments must be a JSON object"},
          {"1", "The arguments must be a JSON object"},
          {~s({"trap": false, "trap": true}), "repeated member at /trap"}
        ] do
      submitted = Map.put(params, "args", args)
      html = render_submit(view, "create", submitted)
      assert html =~ Phoenix.HTML.html_escape(said) |> Phoenix.HTML.safe_to_string()

      assert {:error, :not_found} =
               Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

      assert_form(view, submitted)
    end
  end

  # The address Aqua's schedule.create of a reagent offers (`Aqua.Loop`).
  test "?new opens the form filled in, and its Create as rendered makes the schedule", %{
    conn: conn,
    ctx: ctx,
    params: params
  } do
    {view, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer(params)))

    assert {:error, :not_found} = schedule(ctx, params)

    view |> form("#schedule-form") |> render_submit()

    # The page leaves the offer's address, so a reload makes no second one.
    assert_patch(view, athanor_path("/schedules"))
    refute has_element?(view, "#schedule-form")
    assert {:ok, made} = schedule(ctx, params)
    assert made.cron_expression == "0 0 1 1 *"
    assert {made.missed_runs, made.catch_up_limit} == {"catch_up", 2}
    assert Jason.decode!(made.input) == %{"function" => "api#run", "args" => %{"trap" => false}}
  end

  test "?new with a field the query holds as other than text opens the form with that field empty",
       %{conn: conn} do
    {view, _html} =
      mount_athanor(conn, "/schedules?new=&name[a]=b&cron_expression[]=x&function=api%23run")

    params = :sys.get_state(view.pid).socket.assigns.form.params
    assert {params["name"], params["function"]} == {"", "api#run"}
    assert has_element?(view, "#schedule-form")
  end

  # The form sends every field on each change, as a browser does, so what
  # the person typed before naming the reagent stands.
  test "a name typed before the reagent is picked stays", %{view: view} do
    view |> form("#schedule-form", %{"name" => "typed-first"}) |> render_change()

    view
    |> form("#schedule-form", %{"name" => "typed-first", "reference" => reagent_option(view)})
    |> render_change(%{"_target" => ["reference"]})

    assert has_element?(view, ~s(#schedule-form input[name="name"][value="typed-first"]))
  end

  test "another reagent on a filled offer keeps the rest of the form",
       %{conn: conn, ctx: ctx, params: params} do
    :ok = other_reagent!(ctx)
    {view, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer(params)))

    render_change(view, "change", %{
      "_target" => ["reference"],
      "reference" => "r:local.other-target:0.1.0"
    })

    assigns = :sys.get_state(view.pid).socket.assigns

    assert Map.take(assigns.form.params, ~w(name function args missed_runs catch_up_limit)) ==
             Map.take(offer(params), ~w(name function args missed_runs catch_up_limit))

    assert {assigns.cron_preset, assigns.cron_custom} == {"custom", "0 0 1 1 *"}
  end

  describe "a line for Aqua" do
    test "the form takes a line in place of a reagent and a call, and the schedule holds it",
         %{view: view, ctx: ctx, params: params} do
      render_change(view, "change", %{"target" => "aqua"})

      assert has_element?(view, "textarea[name=line][required]")

      # A scheduled turn can stop at a question, and a reagent it ran can
      # stop at one while Aqua goes on: the form says what holds for both,
      # never that nothing is asked.
      refute render(view) =~ "Nothing is asked of you"

      assert has_element?(
               view,
               "form p",
               "What needs your answer stops and waits on your screens; Aqua may go on " <>
                 "without it."
             )

      refute has_element?(view, "input[name=function]")
      refute has_element?(view, "input[name=args]")

      render_submit(view, "create", %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "summarise what is unread",
        "cron_custom" => "0 0 1 1 *",
        "missed_runs" => "skip"
      })

      assert {:ok, schedule} = schedule(ctx, params)

      assert %{reference: "agent:local.aqua", resolved_reference: "agent:local.aqua"} = schedule

      assert Jason.decode!(schedule.input) == %{"line" => "summarise what is unread"}
      assert render(view) =~ "Aqua: summarise what is unread"
    end

    test "an empty line makes no schedule and keeps the form", %{
      view: view,
      ctx: ctx,
      params: params
    } do
      render_change(view, "change", %{"target" => "aqua"})

      render_submit(view, "create", %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "   ",
        "cron_custom" => "0 0 1 1 *"
      })

      assert render(view) =~ "A line for Aqua must say something"
      assert {:error, :not_found} = schedule(ctx, params)
      assert has_element?(view, "textarea[name=line]")
    end
  end

  # `ui.schedule.focus` names a schedule by its id: that one row is marked,
  # and a page opened without one marks none.
  describe "who set a schedule and where it fires" do
    # A line for Aqua as its row stands, written by hand: one the person
    # made, one a crew member's turn made in the daily thread, and one the
    # soul's turn made in a workspace thread, set for one time.
    defp line!(ctx, name, fields) do
      {:ok, row} =
        Arca.CronSchedule.create(
          Sanctum.Context.actor(ctx),
          Map.merge(
            %{
              user_id: ctx.user_id,
              name: name,
              cron_expression: "0 9 * * *",
              reference: "agent:local.aqua",
              resolved_reference: "agent:local.aqua",
              input: Jason.encode!(%{"line" => "look at #{name}"}),
              next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
              by_person: true,
              cap: 0
            },
            fields
          )
        )

      row
    end

    defp workspace!(ctx, title) do
      id = Prima.UUID7.generate_id("thread")

      Arca.Repo.insert!(%Arca.Schemas.Thread{
        id: id,
        athanor_id: ctx.athanor_id,
        created_by: ctx.user_id,
        kind: "workspace",
        title: title,
        workspace_state: "open"
      })

      id
    end

    # The row of the schedule named `name`, the only row that names it.
    defp row_text(view, row),
      do: view |> element("tbody tr", ~r/\A\s*#{Regex.escape(row.name)}\s/) |> render()

    test "with one more than a page, the page offers the rest, and the oldest can be reached and paused",
         %{conn: conn, ctx: ctx} do
      oldest = line!(ctx, "Reminder 0", %{maker: "planner"})
      for n <- 1..25, do: line!(ctx, "Reminder #{n}", %{maker: "planner"})
      {view, _html} = mount_athanor(conn, "/schedules")

      makers = fn -> length(Regex.scan(~r/data-test="schedule-maker"/, render(view))) end
      assert makers.() == 25
      refute render(view) =~ ~s(phx-value-id="#{oldest.id}")

      view |> element(~s([data-test="schedules-more"])) |> render_click()
      assert makers.() == 26
      refute has_element?(view, ~s([data-test="schedules-more"]))

      view
      |> element(~s(button[phx-click="pause"][phx-value-id="#{oldest.id}"]))
      |> render_click()

      assert {:ok, %{status: "paused"}} =
               Arca.CronSchedule.get(Sanctum.Context.actor(ctx), oldest.id)
    end

    # A cron expression is read in UTC: a preset that names a time of day
    # says so, and so does the Custom field.
    test "the form's presets that name a time of day, and Custom, say the cron is read in UTC",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/schedules")
      render_click(view, "toggle_create")

      labels =
        view
        |> element(~s(select[name="cron_preset"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("option")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert "Daily at 9am UTC — 0 9 * * *" in labels
      assert "Weekdays at 9am UTC — 0 9 * * 1-5" in labels
      assert "Monthly (1st at midnight UTC) — 0 0 1 * *" in labels
      assert "Every hour — 0 * * * *" in labels

      render_change(view, "change", %{"cron_preset" => "custom"})

      assert render(view) =~
               "Format: minute hour day-of-month month day-of-week, read in UTC"
    end

    # The span ("in 1h") and, under it, the instant in the person's own
    # zone: no hover holds a time.
    test "a row's next run shows the instant under its span, in the person's own zone",
         %{conn: conn, ctx: ctx} do
      row = line!(ctx, "Timed", %{})
      {view, _html} = mount_athanor(conn, "/schedules")

      next = row.next_run_at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      shown = row_text(view, row)

      assert has_element?(
               view,
               ~s(#schedules-page[phx-hook="LocalTimes"] tbody tr time.block[data-local][datetime^="#{String.trim_trailing(next, "Z")}"])
             )

      assert shown =~ "in 59m" or shown =~ "in 1h"
      refute shown =~ ~r/title="\d{4}-/
    end

    test "a row shows its time as the form's Frequency does, the cron once",
         %{conn: conn, ctx: ctx} do
      custom = line!(ctx, "Custom", %{cron_expression: "0 7 * * *"})
      preset = line!(ctx, "Preset", %{cron_expression: "0 * * * *"})
      {view, _html} = mount_athanor(conn, "/schedules")

      assert row_text(view, custom) |> String.split("0 7 * * *") |> length() == 2
      assert row_text(view, preset) |> String.split("0 * * * *") |> length() == 2
      assert row_text(view, preset) =~ "Every hour — 0 * * * *"
    end

    # N25: a "Set by" line cut short in its cell is whole on hover.
    test "a long schedule maker can be read whole", %{conn: conn, ctx: ctx} do
      maker = "family-travel-reminder-planner-for-the-school-holidays-2026"
      line!(ctx, "Packing", %{maker: maker})
      {view, _} = mount_athanor(conn, "/schedules")

      row =
        view
        |> element("[data-test=schedule-maker]", maker)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-test=schedule-maker]")

      assert not (LazyHTML.attribute(row, "class") |> hd() |> String.contains?("truncate")) or
               LazyHTML.attribute(row, "title") == ["Set by " <> maker]
    end

    test "each row names its maker and, for a line for Aqua, its room; one set for one time reads Once and stays once when edited",
         %{conn: conn, ctx: ctx} do
      mine = line!(ctx, "Mine", %{})
      planner = line!(ctx, "Planner's", %{maker: "planner"})
      workspace = workspace!(ctx, "Deploy")

      soul =
        line!(ctx, "Deploy check", %{
          maker: "aqua",
          thread_id: workspace,
          once: true,
          cron_expression: "30 9 26 11 *"
        })

      {view, _html} = mount_athanor(conn, "/schedules")

      assert row_text(view, mine) =~ "Set by you"
      assert row_text(view, mine) =~ "Daily thread"
      assert row_text(view, planner) =~ "Set by planner"
      assert row_text(view, planner) =~ "Daily thread"
      assert row_text(view, soul) =~ "Set by aqua"
      assert row_text(view, soul) =~ "Workspace thread: Deploy"
      assert row_text(view, soul) =~ "Once"

      render_click(view, "edit", %{"id" => soul.id})

      render_submit(view, "save", %{
        "name" => "Deploy check again",
        "target" => "aqua",
        "line" => "look at the deploy",
        "cron_custom" => "30 9 26 11 *",
        "missed_runs" => "skip"
      })

      assert {:ok, %{name: "Deploy check again", once: true, cron_expression: "30 9 26 11 *"}} =
               Arca.CronSchedule.get(Sanctum.Context.actor(ctx), soul.id)
    end
  end

  test "the schedule a focus link names is the one row marked", %{
    conn: conn,
    view: view,
    ctx: ctx,
    params: params
  } do
    render_submit(view, "create", params)
    assert {:ok, %{id: id}} = schedule(ctx, params)

    marked = ~s(tr[class*="bg-gray-800/80"] #missed-#{id})

    {focused, _html} = mount_athanor(conn, "/schedules?id=#{id}")
    assert has_element?(focused, marked)

    {unfocused, _html} = mount_athanor(conn, "/schedules")
    assert has_element?(unfocused, "#missed-#{id}")
    refute has_element?(unfocused, marked)
  end

  describe "a run that did not succeed" do
    test "the row says what its schedule says of it and links its run, until a good run clears it",
         %{conn: conn, view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id} = schedule} = schedule(ctx, params)
      actor = Sanctum.Context.actor(ctx)
      failed = "Last run failed: The upstream closed the connection."
      unknown = "Last run did not report its end, so whether it had its effect is not known."
      run = athanor_path("/executions?id=exec_failed")

      {:ok, _} = Arca.CronSchedule.record_error(actor, id, failed, occurrence!(ctx, schedule))
      {page, _html} = mount_athanor(conn, "/schedules")
      assert has_element?(page, "p", failed)
      # The counts are named for what they count: a failure is no run of the success column.
      assert has_element?(page, "th", "Last Success")
      assert results(page) == "Successes 0 · errors 1"
      assert has_element?(page, ~s(a[href="#{run}"]), "Open the run")

      # A run whose end was never recorded is never called a failure.
      {:ok, _} = Arca.CronSchedule.record_error(actor, id, unknown, occurrence!(ctx, schedule))
      {page, _html} = mount_athanor(conn, "/schedules")
      assert has_element?(page, "p", unknown)
      refute has_element?(page, "p", "Last run failed")
      assert has_element?(page, ~s(a[href="#{run}"]), "Open the run")

      # A run that never started names no run.
      {:ok, _} =
        Arca.CronSchedule.record_error(
          actor,
          id,
          "Last run did not start: Invalid JSON input",
          nil
        )

      {page, _html} = mount_athanor(conn, "/schedules")
      assert has_element?(page, "p", "Last run did not start: Invalid JSON input")
      refute has_element?(page, "a", "Open the run")

      {:ok, _} = Arca.CronSchedule.record_run(actor, id, "exec_good")
      {page, _html} = mount_athanor(conn, "/schedules")
      refute has_element?(page, "p", "Last run")
      assert results(page) == "Successes 1 · errors 3"
      refute has_element?(page, "a", "Open the run")
    end

    test "a failed run's line draws the program's words it carries after CYFR's sentence, in " <>
           "an element of their own, as text",
         %{conn: conn, view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id} = schedule} = schedule(ctx, params)

      words =
        "OpenCode reported an error of its provider: Read [help](https://example.invalid/docs)"

      line =
        "Last run failed: " <>
          Prima.Refusal.message({:harness, "Aqua", {:provider, "provider_error", words}})

      {:ok, _} =
        Arca.CronSchedule.record_error(
          Sanctum.Context.actor(ctx),
          id,
          line,
          occurrence!(ctx, schedule)
        )

      {page, _html} = mount_athanor(conn, "/schedules")
      assert has_element?(page, "p", "Last run failed: Aqua could not answer:")
      assert has_element?(page, ~s(p [id="said-#{id}-words"]), words)
      refute has_element?(page, ~s(a[href="https://example.invalid/docs"]))
    end
  end

  # An ended occurrence of `schedule` whose run is `exec_failed`, each due
  # at a time of its own.
  defp occurrence!(ctx, schedule) do
    n = System.unique_integer([:positive, :monotonic])

    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: "occ_" <> Integer.to_string(n),
      athanor_id: ctx.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(DateTime.utc_now(), -n, :second),
      state: "failed",
      execution_id: "exec_failed",
      claimed_at: DateTime.utc_now()
    }).id
  end

  describe "missed runs" do
    test "a schedule is made with the policy chosen, its row shows it, and the row saves a change",
         %{view: view, ctx: ctx, params: params} do
      render_submit(
        view,
        "create",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "3"})
      )

      assert {:ok, %{id: id, missed_runs: "catch_up", catch_up_limit: 3}} = schedule(ctx, params)

      # The row shows the policy it holds.
      assert has_element?(view, ~s(#missed-#{id} option[value="catch_up"][selected]))
      assert has_element?(view, ~s(#missed-#{id} input[name="catch_up_limit"][value="3"]))

      view
      |> form("#missed-#{id}", %{"missed_runs" => "catch_up", "catch_up_limit" => "5"})
      |> render_submit()

      assert {:ok, %{catch_up_limit: 5}} = schedule(ctx, params)
      assert has_element?(view, ~s(#missed-#{id} input[name="catch_up_limit"][value="5"]))

      view |> form("#missed-#{id}", %{"missed_runs" => "skip"}) |> render_submit()
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = schedule(ctx, params)
      assert has_element?(view, ~s(#missed-#{id} option[value="skip"][selected]))
    end

    test "a row's form saves against the schedule it drew: a change made since is not overwritten",
         %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id} = row} = schedule(ctx, params)

      # Another caller changes the policy after the row was drawn.
      {:ok, _} =
        Arca.CronSchedule.update(Sanctum.Context.actor(ctx), id, %{
          missed_runs: "catch_up",
          catch_up_limit: 4
        })

      # The row's form as it was drawn before that change, skip, against
      # the definition it carried then: refused, and the policy stands.
      assert row.missed_runs == "skip"

      render_submit(view, "missed_runs", %{
        "schedule_id" => id,
        "missed_runs" => "skip",
        "definition" => Arca.CronSchedule.definition(row)
      })

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 4}} = schedule(ctx, params)
      assert :sys.get_state(view.pid).socket.assigns.flash["error"] =~ "changed"
      assert has_element?(view, ~s(#missed-#{id} option[value="catch_up"][selected]))

      # The row it draws again carries what it now reads, and saves.
      view |> form("#missed-#{id}", %{"missed_runs" => "skip"}) |> render_submit()
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = schedule(ctx, params)
    end

    test "a catch-up without a whole limit, or with 0, is refused and the schedule stands",
         %{view: view, ctx: ctx, params: params} do
      render_submit(
        view,
        "create",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => ""})
      )

      assert {:error, :not_found} = schedule(ctx, params)

      render_submit(view, "create", params)
      assert {:ok, %{id: id, missed_runs: "skip"}} = schedule(ctx, params)

      for limit <- ["0", "two"] do
        html =
          view
          |> form("#missed-#{id}", %{"missed_runs" => "catch_up", "catch_up_limit" => limit})
          |> render_submit()

        assert html =~ "Failed"
        assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = schedule(ctx, params)
      end
    end

    test "a row's form another tab's save draws again is drawn whole: no field stays under " <>
           "the definition it moved from",
         %{conn: conn, view: view, ctx: ctx, params: params} do
      render_submit(
        view,
        "create",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "4"})
      )

      assert {:ok, %{id: id} = row} = schedule(ctx, params)
      drawn = Arca.CronSchedule.definition(row)

      # Each field of the row's form is the one drawn with its definition.
      for name <- ~w(missed_runs catch_up_limit) do
        assert has_element?(view, ~s(#missed-#{id} [name="#{name}"][id$="-#{drawn}"])), name
      end

      # Another tab saves 8.
      {other, _html} = mount_athanor(conn, "/schedules")

      other
      |> form("#missed-#{id}", %{"missed_runs" => "catch_up", "catch_up_limit" => "8"})
      |> render_submit()

      assert {:ok, %{catch_up_limit: 8} = saved} = schedule(ctx, params)
      now = Arca.CronSchedule.definition(saved)

      # This tab draws the row again from the store: every field is a new
      # one under the new definition, so a value typed into the old one
      # is gone with it, and none is sent against what it never drew.
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, ~s(#missed-#{id} input[name="definition"][value="#{now}"])) end,
        5_000,
        "the row drawn again"
      )

      refute has_element?(view, ~s(#missed-#{id} [id$="-#{drawn}"]))

      for name <- ~w(missed_runs catch_up_limit) do
        assert has_element?(view, ~s(#missed-#{id} [name="#{name}"][id$="-#{now}"])), name
      end

      assert has_element?(view, ~s(#missed-#{id} input[name="catch_up_limit"][value="8"]))
    end

    test "a cleared catch-up limit is refused, never saved as the limit it had",
         %{view: view, ctx: ctx, params: params} do
      render_submit(
        view,
        "create",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "4"})
      )

      assert {:ok, %{id: id}} = schedule(ctx, params)

      view
      |> form("#missed-#{id}", %{"missed_runs" => "catch_up", "catch_up_limit" => ""})
      |> render_submit()

      # Refused in the owner's words for a catch-up with no limit, never
      # in the declaration's words about a field's type.
      flash = :sys.get_state(view.pid).socket.assigns.flash
      assert flash["error"] =~ "needs a catch_up_limit of 1 to", inspect(flash)
      refute flash["info"] == "Missed runs saved"
      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 4}} = schedule(ctx, params)
    end
  end

  describe "deleting a schedule" do
    test "the card says what goes in the owner's words with the schedule's name, and its press " <>
           "deletes that schedule, never one made under its name since",
         %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id}} = schedule(ctx, params)
      name = params["name"]
      words = Sanctum.Catalog.words("schedule.delete")

      view
      |> element(~s(button[phx-click="ask_delete"][phx-value-id="#{id}"]))
      |> render_click()

      assert ask_card(view) == %{
               title: "#{words.title} #{name}?",
               sentence: words.sentence,
               label: "Delete schedule"
             }

      # Meanwhile the schedule goes, and another is made under its name.
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = Arca.CronSchedule.soft_delete(actor, id)
      render_click(view, "toggle_create")
      render_change(view, "change", %{"cron_preset" => "custom"})
      render_submit(view, "create", params)
      assert {:ok, %{id: again}} = schedule(ctx, params)
      refute again == id

      # The press is refused in a person's words, never with the gone id
      # (the walk's S69), and acts on nothing.
      answer_ask(view)
      assert {:ok, %{status: "active"}} = Arca.CronSchedule.get(actor, again)

      assert :sys.get_state(view.pid).socket.assigns.flash["error"] ==
               "The schedule this card was drawn for is gone, so nothing was deleted."
    end

    test "a delete answered says what went, by name", %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id}} = schedule(ctx, params)

      view
      |> element(~s(button[phx-click="ask_delete"][phx-value-id="#{id}"]))
      |> render_click()

      answer_ask(view)
      assert {:error, :not_found} = schedule(ctx, params)

      assert :sys.get_state(view.pid).socket.assigns.flash["info"] ==
               "Deleted the schedule #{params["name"]}"
    end
  end

  describe "what runs next of all" do
    test "is named over the list, whatever page holds it, a paused schedule never; with no schedule nothing is",
         %{view: view, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      refute has_element?(view, "#schedule-next")

      # The first made runs soonest of the active ones; the 25 made after
      # it are a page of newer ones that run later. A paused one would run
      # sooner still.
      rows =
        [{"soonest", 600}, {"paused-sooner", 300}] ++ for(i <- 1..25, do: {"later-#{i}", 86_400})

      for {name, ahead} <- rows do
        {:ok, _} =
          Arca.CronSchedule.create(actor, %{
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            name: name,
            cron_expression: "0 * * * *",
            reference: "r:local.schedule-target:0.1.0",
            resolved_reference: "r:local.schedule-target:0.1.0",
            input: "{}",
            next_run_at: DateTime.add(DateTime.utc_now(), ahead, :second),
            cap: 0
          })
      end

      {:ok, paused} = Arca.CronSchedule.get_by_id_or_name(actor, "paused-sooner")
      {:ok, _} = Arca.CronSchedule.update(actor, paused.id, %{status: "paused"})

      send(view.pid, :load)
      render(view)

      # The newest page shown holds neither.
      shown = view |> element("#schedule-rows") |> render()
      assert shown =~ "later-25"
      refute shown =~ "soonest"
      refute shown =~ "paused-sooner"

      line = view |> element("#schedule-next") |> render()
      assert line =~ "Runs next:"
      assert line =~ "soonest"
      refute line =~ "paused-sooner"
      refute line =~ "later-"
    end
  end

  describe "a list that could not be read" do
    test "says so for the schedules and the feeds, never that there are none",
         %{view: view} do
      {_html, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Arca.Repo.query!("ALTER TABLE cron_schedules RENAME TO cron_schedules_unavailable")

          try do
            send(view.pid, :load)
            render(view)
          after
            Arca.Repo.query!("ALTER TABLE cron_schedules_unavailable RENAME TO cron_schedules")
          end
        end)

      assert has_element?(view, ~s([data-test="schedules-unread"]), "could not be read")
      assert has_element?(view, ~s([data-test="feeds-unread"]), "could not be read")
      refute render(view) =~ "No schedules found"
      refute render(view) =~ "No feeds"
    end
  end

  describe "the feeds" do
    test "lists each feed and never its arguments or result, reads them again on a publication, " <>
           "and removes one through feed.remove",
         %{view: view, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      {feed, binding} = feed!(actor, "btc")
      refute render(view) =~ feed.id

      # A published result sends the page back to the feeds' list.
      envelope =
        Prima.Feed.envelope(feed.id, binding, 1, DateTime.utc_now(), %{"price" => "SECRET-PRICE"})

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.feeds(actor),
          Cyfr.Bus.FeedPublished.new(actor, envelope)
        )

      Prima.Test.Wait.wait_until(fn -> render(view) =~ feed.id end, 2_000, "the feed's row")

      row = view |> element("#feed-#{feed.id}") |> render()

      for shown <- [
            "btc",
            feed.id,
            "r:local.markets",
            "api#quote",
            "Every 5 minutes",
            "Refresh"
          ],
          do: assert(row =~ shown, shown)

      refute render(view) =~ "SECRET"

      view
      |> element(~s(button[phx-click="ask_remove_feed"][phx-value-id="#{feed.id}"]))
      |> render_click()

      words = Sanctum.Catalog.words("feed.remove")

      assert ask_card(view) == %{
               title: "#{words.title} btc?",
               sentence: words.sentence,
               label: "Remove feed"
             }

      assert {:ok, _feed} = Arca.CronSchedule.get_feed(actor, feed.id)
      answer_ask(view)
      refute render(view) =~ feed.id
      assert {:error, :not_found} = Arca.CronSchedule.get_feed(actor, feed.id)
      assert :sys.get_state(view.pid).socket.assigns.flash["info"] == "Removed the feed btc"
    end

    # A Remove pressed after its feed went named the gone id; it says so in
    # a person's words, as a schedule's Delete does, and acts on nothing.
    test "a feed's Remove pressed after the feed went says it is gone", %{view: view} do
      render_click(view, "remove_feed", %{"binding" => "feed_gone"})

      assert :sys.get_state(view.pid).socket.assigns.flash["error"] ==
               "The feed this card was drawn for is gone, so nothing was removed."
    end
  end

  defp feed!(actor, name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{"symbol" => "SECRET-ARG"},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => [%{"name" => "refresh", "label" => "Refresh", "kind" => "refresh"}]
      })

    {:ok, feed} =
      Arca.CronSchedule.create_feed(actor, %{
        binding: binding,
        resolved_reference: "r:local.markets:1.0.0",
        cap: 1_000
      })

    {feed, binding}
  end

  describe "editing a schedule" do
    # A schedule made through the form, and its row as stored.
    defp made!(view, ctx, params) do
      render_submit(view, "create", params)
      {:ok, row} = schedule(ctx, params)
      row
    end

    defp edit!(view, id), do: render_click(view, "edit", %{"id" => id})

    defp form_error(view),
      do: view |> element(~s(#schedule-form [data-test="schedule-form-error"])) |> render()

    # Only what the update may change moves; the rest of the row stays.
    defp same_but(before, now, fields) do
      for key <-
            [
              :name,
              :cron_expression,
              :reference,
              :resolved_reference,
              :input,
              :status,
              :missed_runs,
              :catch_up_limit
            ] -- fields do
        assert Map.fetch!(now, key) == Map.fetch!(before, key), "#{key} moved"
      end
    end

    test "Edit opens the one form prefilled, and Save changes the name, the time, the call and the missed runs",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)
      edit!(view, before.id)

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.show_create and assigns.editing.schedule_id == before.id
      assert assigns.cron_preset == "custom" and assigns.cron_custom == "0 0 1 1 *"

      assert assigns.form.params ==
               %{
                 "name" => params["name"],
                 "target" => "reagent",
                 "line" => "",
                 "reference" => "r:local.schedule-target",
                 "function" => "api#run",
                 "args" => ~s({"trap":false}),
                 "missed_runs" => "skip",
                 "catch_up_limit" => ""
               }

      # The schedule's unversioned reference is offered though the list names versions.
      assert has_element?(
               view,
               ~s(#schedule-form select[name=reference] option[value="r:local.schedule-target"][selected])
             )

      assert has_element?(view, ~s(#schedule-form [data-test="schedule-editing"]), params["name"])

      renamed = params["name"] <> "-renamed"

      render_submit(
        view,
        "save",
        %{
          params
          | "name" => renamed,
            "cron_custom" => "0 0 2 2 *",
            "args" => ~s({"trap":true})
        }
        |> Map.merge(%{"missed_runs" => "catch_up", "catch_up_limit" => "2"})
      )

      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)

      assert %{
               name: ^renamed,
               cron_expression: "0 0 2 2 *",
               missed_runs: "catch_up",
               catch_up_limit: 2
             } =
               now

      assert Jason.decode!(now.input) == %{"function" => "api#run", "args" => %{"trap" => true}}
      assert %DateTime{month: 2, day: 2, hour: 0, minute: 0} = now.next_run_at
      same_but(before, now, [:name, :cron_expression, :input, :missed_runs, :catch_up_limit])
      refute :sys.get_state(view.pid).socket.assigns.show_create
      assert :sys.get_state(view.pid).socket.assigns.flash == %{"info" => "Schedule saved"}

      # Emptied arguments call the function with none.
      edit!(view, before.id)
      render_submit(view, "save", %{params | "name" => renamed, "args" => ""})
      {:ok, cleared} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      assert Jason.decode!(cleared.input) == %{"function" => "api#run", "args" => %{}}
    end

    test "another reagent keeps the rest of the edit",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)
      :ok = other_reagent!(ctx)

      edit!(view, before.id)
      kept = Map.take(:sys.get_state(view.pid).socket.assigns.form.params, ~w(name function args))

      render_change(view, "change", %{
        "_target" => ["reference"],
        "reference" => "r:local.other-target:0.1.0"
      })

      form = :sys.get_state(view.pid).socket.assigns.form
      assert Map.take(form.params, ~w(name function args)) == kept
    end

    test "what it runs moves to another reagent",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "other-target",
            version: "0.1.0",
            description: "Another target"
          },
          unit_files: @wit
        )

      edit!(view, before.id)
      render_submit(view, "save", %{params | "reference" => "r:local.other-target:0.1.0"})
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)

      assert %{
               reference: "r:local.other-target:0.1.0",
               resolved_reference: "r:local.other-target:0.1.0"
             } = now

      same_but(before, now, [:reference, :resolved_reference])
    end

    test "a time that is no time is refused in the form and the row is unchanged",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)
      edit!(view, before.id)

      render_submit(view, "save", %{params | "cron_custom" => "* * *"})
      assert form_error(view) =~ "cron"
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(before, now, [])
    end

    test "a line for Aqua is edited by its person, and an empty one is refused in the tool's words",
         %{view: view, ctx: ctx, params: params} do
      render_change(view, "change", %{"target" => "aqua"})

      aqua = %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "summarise what is unread",
        "cron_custom" => "0 0 1 1 *",
        "missed_runs" => "skip"
      }

      before = made!(view, ctx, aqua)
      edit!(view, before.id)

      assert :sys.get_state(view.pid).socket.assigns.form.params["line"] ==
               "summarise what is unread"

      assert has_element?(view, "#schedule-form textarea[name=line]", "summarise what is unread")

      render_submit(view, "save", %{aqua | "line" => "list what is due today"})
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      assert Jason.decode!(now.input) == %{"line" => "list what is due today"}
      same_but(before, now, [:input])

      edit!(view, before.id)
      render_submit(view, "save", %{aqua | "line" => "  "})
      assert form_error(view) =~ "A line for Aqua must say something"
      {:ok, unchanged} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(now, unchanged, [])
    end

    test "a line renamed in the form keeps its line and the chat it was made beside",
         %{view: view, ctx: ctx, params: params} do
      render_change(view, "change", %{"target" => "aqua"})

      aqua = %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "look at the studio",
        "cron_custom" => "0 0 1 1 *",
        "missed_runs" => "skip"
      }

      made = made!(view, ctx, aqua)
      room = %{"shared_thread_id" => "studio", "title" => "Bo studio"}

      {:ok, before} =
        Arca.CronSchedule.update(
          Sanctum.Context.actor(ctx),
          made.id,
          %{beside: Arca.CronSchedule.beside(room)},
          by_person: true
        )

      edit!(view, before.id)
      renamed = params["name"] <> "-renamed"
      render_submit(view, "save", %{aqua | "name" => renamed})

      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      assert now.name == renamed
      assert now.input == before.input
      assert Arca.CronSchedule.reach(now.beside) == {:ok, {:beside, room}}
      same_but(before, now, [:name])
    end

    test "a reagent's schedule becomes a line for Aqua and back",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)

      edit!(view, before.id)
      render_change(view, "change", %{"target" => "aqua"})

      render_submit(view, "save", %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "what changed overnight",
        "cron_custom" => "0 0 1 1 *",
        "missed_runs" => "skip"
      })

      {:ok, aqua} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)

      assert %{reference: "agent:local.aqua", resolved_reference: "agent:local.aqua"} = aqua

      assert Jason.decode!(aqua.input) == %{"line" => "what changed overnight"}

      # Back to a reagent.
      edit!(view, before.id)
      assert :sys.get_state(view.pid).socket.assigns.form.params["target"] == "aqua"
      render_change(view, "change", %{"target" => "reagent"})
      render_submit(view, "save", Map.put(params, "target", "reagent"))
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(before, now, [])
    end

    test "a paused schedule edited stays paused", %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)
      render_click(view, "pause", %{"id" => before.id})
      edit!(view, before.id)
      render_submit(view, "save", %{params | "name" => params["name"] <> "-p"})

      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      assert %{status: "paused"} = now
      assert now.name == params["name"] <> "-p"
    end

    test "a form whose schedule was deleted saves nothing: its id names no other row, and Save answers not found",
         %{view: view, ctx: ctx, params: params} do
      gone = made!(view, ctx, params)
      edit!(view, gone.id)

      {:ok, _} =
        Opus.Schedules.Provider.handle("schedule", ctx, %{
          "action" => "delete",
          "schedule_id" => gone.id
        })

      # No schedule may take the deleted one's id as its name.
      assert {:error, {:invalid_argument, said}} =
               Opus.Schedules.Provider.handle("schedule", ctx, %{
                 "action" => "create",
                 "name" => gone.id,
                 "cron_expression" => "0 0 1 1 *",
                 "reference" => params["reference"],
                 "input" => %{"function" => "api#run", "args" => %{"trap" => false}}
               })

      assert said =~ "may not begin with sched_ or feed_"

      {:ok, other} =
        Opus.Schedules.Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "other-#{System.unique_integer([:positive])}",
          "cron_expression" => "0 0 1 1 *",
          "reference" => params["reference"],
          "input" => %{"function" => "api#run", "args" => %{"trap" => false}}
        })

      {:ok, before} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), other.schedule_id)
      render_submit(view, "save", %{params | "name" => "stale-save"})

      assert form_error(view) =~ "not found"
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), other.schedule_id)
      same_but(before, now, [])
    end

    test "a schedule changed since the form opened is not written; the form says so and shows it as it is",
         %{view: view, ctx: ctx, params: params} do
      opened = made!(view, ctx, params)
      edit!(view, opened.id)

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "replacement",
            version: "0.1.0",
            description: "Another target"
          },
          unit_files: @wit
        )

      {:ok, _} =
        Opus.Schedules.Provider.handle("schedule", ctx, %{
          "action" => "update",
          "schedule_id" => opened.id,
          "reference" => "r:local.replacement:0.1.0",
          "input" => %{"function" => "api#run", "args" => %{"trap" => true}},
          "definition" => Arca.CronSchedule.definition(opened)
        })

      {:ok, changed} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), opened.id)
      render_submit(view, "save", %{params | "cron_custom" => "0 0 2 2 *"})

      assert form_error(view) =~ "This schedule changed since you opened it"
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), opened.id)
      same_but(changed, now, [])

      # The form now holds the schedule as it is, and saves against it.
      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.form.params["reference"] == "r:local.replacement:0.1.0"
      assert assigns.form.params["function"] == "api#run"
      assert assigns.form.params["args"] == ~s({"trap":true})

      render_submit(view, "save", Map.put(assigns.form.params, "cron_custom", "0 0 2 2 *"))

      {:ok, saved} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), opened.id)
      assert saved.cron_expression == "0 0 2 2 *"
      same_but(changed, saved, [:cron_expression])
    end

    test "a form whose schedule changed kind since it opened hears that it changed, either way, and reloads as the other kind",
         %{view: view, ctx: ctx, params: params} do
      actor = Sanctum.Context.actor(ctx)
      opened = made!(view, ctx, params)
      edit!(view, opened.id)

      # Made a line for Aqua elsewhere, by its person.
      {:ok, aqua} =
        Arca.CronSchedule.update(
          actor,
          opened.id,
          %{
            reference: "agent:local.aqua",
            resolved_reference: "agent:local.aqua",
            input: ~s({"line":"made elsewhere"})
          },
          by_person: true
        )

      render_submit(view, "save", %{params | "cron_custom" => "0 0 2 2 *"})
      assert form_error(view) =~ "This schedule changed since you opened it"
      {:ok, now} = Arca.CronSchedule.get(actor, opened.id)
      same_but(aqua, now, [])

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.form.params["target"] == "aqua"
      assert assigns.form.params["line"] == "made elsewhere"
      assert has_element?(view, "#schedule-form textarea[name=line]", "made elsewhere")

      # And back: the Aqua form, saved after the schedule became a reagent's.
      {:ok, reagent} =
        Arca.CronSchedule.update(
          actor,
          opened.id,
          %{
            reference: opened.reference,
            resolved_reference: opened.resolved_reference,
            input: ~s({"function":"api#run","args":{"trap":true}})
          },
          by_person: true
        )

      render_submit(view, "save", %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "made elsewhere",
        "cron_custom" => "0 0 2 2 *",
        "missed_runs" => "skip"
      })

      assert form_error(view) =~ "This schedule changed since you opened it"
      {:ok, now} = Arca.CronSchedule.get(actor, opened.id)
      same_but(reagent, now, [])

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.form.params["target"] == "reagent"
      assert assigns.form.params["function"] == "api#run"
      assert assigns.form.params["args"] == ~s({"trap":true})
      assert has_element?(view, "#schedule-form input[name=function]")
    end

    test "a fire, a failure, a pause and a resume between opening and Save do not make the form stale",
         %{view: view, ctx: ctx, params: params} do
      opened = made!(view, ctx, params)
      edit!(view, opened.id)
      actor = Sanctum.Context.actor(ctx)

      {:ok, _} = Arca.CronSchedule.record_run(actor, opened.id, "exec_1")
      {:ok, _} = Arca.CronSchedule.record_error(actor, opened.id, "boom", nil)
      render_click(view, "pause", %{"id" => opened.id})
      render_click(view, "resume", %{"id" => opened.id})

      render_submit(view, "save", %{params | "name" => params["name"] <> "-later"})

      refute has_element?(view, ~s(#schedule-form [data-test="schedule-form-error"]))
      assert {:ok, %{name: name}} = Arca.CronSchedule.get(actor, opened.id)
      assert name == params["name"] <> "-later"
    end

    test "a person who is not the schedule's cannot edit it", %{
      view: view,
      ctx: ctx,
      params: params
    } do
      before = made!(view, ctx, params)

      other = test_user()
      other_conn = log_in_user(build_conn(), other)
      {other_view, _html} = mount_athanor(other_conn, "/schedules")

      # Their page lists none of it, so Edit opens nothing.
      edit!(other_view, before.id)
      refute :sys.get_state(other_view.pid).socket.assigns.show_create
      render_submit(other_view, "save", %{params | "name" => "taken"})

      other_ctx = %{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: other.user_id
      }

      assert {:error, _not_found} =
               Opus.Schedules.Provider.handle("schedule", other_ctx, %{
                 "action" => "update",
                 "schedule_id" => before.id,
                 "name" => "taken"
               })

      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(before, now, [])
    end
  end

  # The address Aqua offers for a schedule of `params`.
  defp offer(params) do
    %{
      "new" => "",
      "name" => params["name"],
      "cron_expression" => "0 0 1 1 *",
      "reference" => params["reference"],
      "function" => params["function"],
      "args" => params["args"],
      "missed_runs" => "catch_up",
      "catch_up_limit" => "2"
    }
  end

  # A second reagent.
  defp other_reagent!(ctx) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "other-target", version: "0.1.0", description: "Another target"},
        unit_files: @wit
      )

    :ok
  end

  # The first reagent the form's Reagent select offers.
  defp reagent_option(view) do
    view
    |> element(~s(#schedule-form select[name="reference"] option[value*="schedule-target"]))
    |> render()
    |> then(&Regex.run(~r/value="([^"]+)"/, &1, capture: :all_but_first))
    |> hd()
  end

  defp assert_form(view, params) do
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.show_create

    for field <- ~w(name reference function args) do
      assert assigns.form.params[field] == params[field]
    end

    assert assigns.cron_preset == "custom"
    assert assigns.cron_custom == params["cron_custom"]
  end

  defp results(page) do
    page
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-test="schedule-results"]))
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  test "the new schedule's examples name a shipped reagent, an operation it has, and its arguments",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/schedules")
    render_click(view, "toggle_create")
    doc = view |> render() |> LazyHTML.from_fragment()

    placeholder = fn name ->
      doc
      |> LazyHTML.query(~s(input[name="#{name}"]))
      |> LazyHTML.attribute("placeholder")
      |> hd()
    end

    # The reference is typed only where no reagent is registered, which a
    # suite's athanor always has: its example is read from the page's source.
    source =
      File.read!(Path.expand("../../../lib/prism_web/live/schedules_live.ex", __DIR__))

    [reference] =
      Regex.run(~r/name="reference"[^>]*?placeholder="([^"]+)"/s, source, capture: :all_but_first)

    {:ok, ref} = Prima.EntryRef.parse(reference)

    manifest =
      Path.expand(
        "../../../../../seed/entries/#{ref.namespace}/#{ref.kind}/#{ref.name}/#{ref.version}/cyfr-manifest.json",
        __DIR__
      )
      |> File.read!()
      |> Jason.decode!()

    function = placeholder.("function")
    assert Map.has_key?(manifest["examples"], function)

    [example | _] = manifest["examples"][function]
    args = Jason.decode!(placeholder.("args"))
    assert args != %{}
    assert Map.keys(args) -- Map.keys(example["args"]) == []
  end
end
