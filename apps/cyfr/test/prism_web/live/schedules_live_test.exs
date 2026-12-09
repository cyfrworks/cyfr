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

    profile_id =
      Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.schedule-target")

    {view, _html} = mount_athanor(conn, "/schedules")
    render_click(view, "toggle_create")
    render_change(view, "change", %{"cron_preset" => "custom"})

    params = %{
      "name" => "console-schedule-#{System.unique_integer([:positive])}",
      "reference" => "r:local.schedule-target",
      "profile_id" => profile_id,
      "cron_custom" => "0 0 1 1 *",
      "function" => "api#run",
      "args" => ~s({"trap":false})
    }

    {:ok, conn: conn, view: view, ctx: ctx, params: params}
  end

  # The profile's grant, made again through the walk as the grant sheet
  # commits it.
  defp grant!(ctx) do
    ref = "r:local.schedule-target"
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
    decisions = %{ref: ref}
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  defp schedule(ctx, params),
    do: Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

  defp grant_open?(view), do: has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

  test "creation binds the explicitly entered profile and holds the call document, its values kept",
       %{
         view: view,
         ctx: ctx,
         params: params
       } do
    assert has_element?(view, "select[name=profile_id][required]")
    render_submit(view, "create", params)

    assert {:ok, schedule} =
             Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

    assert schedule.profile_id == params["profile_id"]

    assert Jason.decode!(schedule.input) == %{
             "function" => "api#run",
             "args" => %{"trap" => false}
           }

    refute :sys.get_state(view.pid).socket.assigns.show_create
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

  test "a missing profile does not choose authority automatically", %{
    view: view,
    ctx: ctx,
    params: params
  } do
    submitted = Map.delete(params, "profile_id")
    html = render_submit(view, "create", submitted)
    assert html =~ "Please choose the grant this schedule runs under"

    assert {:error, :not_found} =
             Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

    assert_form(view, Map.put(submitted, "profile_id", ""))
  end

  test "the profile is picked from the named reagent's grants", %{
    view: view,
    params: params
  } do
    assert profile_options(view) == [{"", "No grant to choose"}]

    render_change(view, "change", Map.delete(params, "profile_id"))

    assert profile_options(view) == [
             {"", "Choose a grant"},
             {params["profile_id"], "default (#{params["profile_id"]})"}
           ]
  end

  # The address Aqua's schedule.create of a reagent offers (`Aqua.Loop`).
  test "?new opens the form filled in, and its Create as rendered makes the schedule", %{
    conn: conn,
    ctx: ctx,
    params: params
  } do
    {view, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer(params)))

    assert {params["profile_id"], "default (#{params["profile_id"]})"} in profile_options(view)
    assert {:error, :not_found} = schedule(ctx, params)

    view |> form("#schedule-form") |> render_submit()

    # The page leaves the offer's address, so a reload makes no second one.
    assert_patch(view, athanor_path("/schedules"))
    refute has_element?(view, "#schedule-form")
    assert {:ok, made} = schedule(ctx, params)
    assert made.profile_id == params["profile_id"]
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

  test "a filled new form naming another reagent's grant offers the reagent's own, none chosen",
       %{conn: conn, ctx: ctx, params: params} do
    other = other_reagent!(ctx)

    {view, _html} =
      mount_athanor(
        conn,
        "/schedules?" <> URI.encode_query(offer(%{params | "profile_id" => other}))
      )

    assert profile_options(view) == [
             {"", "Choose a grant"},
             {params["profile_id"], "default (#{params["profile_id"]})"}
           ]

    refute has_element?(view, ~s(#schedule-form select[name="profile_id"] option[selected]))
  end

  # The form sends every field on each change, as a browser does, so what
  # the person typed before naming the reagent stands.
  test "a name typed before the reagent is picked stays, and the reagent's grants are offered",
       %{view: view, params: params} do
    view |> form("#schedule-form", %{"name" => "typed-first"}) |> render_change()

    view
    |> form("#schedule-form", %{"name" => "typed-first", "reference" => reagent_option(view)})
    |> render_change(%{"_target" => ["reference"]})

    assert has_element?(view, ~s(#schedule-form input[name="name"][value="typed-first"]))
    assert {params["profile_id"], "default (#{params["profile_id"]})"} in profile_options(view)
  end

  test "another reagent on a filled offer keeps the rest of the form and asks its grant again",
       %{conn: conn, ctx: ctx, params: params} do
    other = other_reagent!(ctx)
    {view, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer(params)))

    render_change(view, "change", %{
      "_target" => ["reference"],
      "reference" => "r:local.other-target:0.1.0"
    })

    assigns = :sys.get_state(view.pid).socket.assigns

    assert Map.take(assigns.form.params, ~w(name function args missed_runs catch_up_limit)) ==
             Map.take(offer(params), ~w(name function args missed_runs catch_up_limit))

    assert {assigns.cron_preset, assigns.cron_custom} == {"custom", "0 0 1 1 *"}
    assert assigns.form.params["profile_id"] == ""
    assert profile_options(view) == [{"", "Choose a grant"}, {other, "default (#{other})"}]
  end

  test "a refused profile binding keeps the form for correction", %{
    view: view,
    ctx: ctx,
    params: params
  } do
    submitted = Map.put(params, "profile_id", "nonexistent-profile")
    render_submit(view, "create", submitted)
    assert has_element?(view, ~s(#schedule-form [data-test="schedule-form-error"]))
    refute :sys.get_state(view.pid).socket.assigns.flash["error"]

    assert {:error, :not_found} =
             Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), params["name"])

    assert_form(view, submitted)
  end

  describe "a line for Aqua" do
    test "the form takes a line in place of a reagent, a profile and a call, and the schedule holds it",
         %{view: view, ctx: ctx, params: params} do
      render_change(view, "change", %{"target" => "aqua"})

      assert has_element?(view, "textarea[name=line][required]")
      refute has_element?(view, "select[name=profile_id]")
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

      assert %{
               reference: "agent:local.aqua",
               resolved_reference: "agent:local.aqua",
               profile_id: nil
             } =
               schedule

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
      refute has_element?(page, "a", "Open the run")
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
  end

  describe "a profile whose grant was made through the walk" do
    test "making a schedule for it creates the schedule at once, with no grant prompt", %{
      view: view,
      ctx: ctx,
      params: params
    } do
      grant!(ctx)
      render_submit(view, "create", params)
      render(view)

      refute grant_open?(view)
      assert {:ok, %{id: id} = made} = schedule(ctx, params)
      assert made.profile_id == params["profile_id"]
      assert has_element?(view, "#missed-#{id}")
      assert :sys.get_state(view.pid).socket.assigns.flash == %{"info" => "Schedule created"}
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

      assert ask_card(view) == %{
               title: "Remove this feed?",
               sentence: "It stops running, and no result of it arrives again.",
               label: "Remove feed"
             }

      assert {:ok, _feed} = Arca.CronSchedule.get_feed(actor, feed.id)
      answer_ask(view)
      refute render(view) =~ feed.id
      assert {:error, :not_found} = Arca.CronSchedule.get_feed(actor, feed.id)
      assert :sys.get_state(view.pid).socket.assigns.flash["info"] == "Feed removed"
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
        profile_id: "prof_schedules_page",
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
              :profile_id,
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
                 "profile_id" => params["profile_id"],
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

    test "another reagent keeps the rest of the edit, and the stored grant is offered for its own reagent alone",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)
      other = other_reagent!(ctx)
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = Arca.CronSchedule.update(actor, before.id, %{profile_id: "prof_unlisted"})
      render_click(view, "refresh")

      edit!(view, before.id)
      stored = {"prof_unlisted", "This schedule's grant, no longer active (prof_unlisted)"}
      assert stored in profile_options(view)
      kept = Map.take(:sys.get_state(view.pid).socket.assigns.form.params, ~w(name function args))

      render_change(view, "change", %{
        "_target" => ["reference"],
        "reference" => "r:local.other-target:0.1.0"
      })

      form = :sys.get_state(view.pid).socket.assigns.form
      assert Map.take(form.params, ~w(name function args)) == kept
      assert form.params["profile_id"] == ""
      assert profile_options(view) == [{"", "Choose a grant"}, {other, "default (#{other})"}]
    end

    test "what it runs moves to a reagent the new profile's grant covers",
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

      other_profile =
        Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.other-target")

      edit!(view, before.id)

      render_submit(view, "save", %{
        params
        | "reference" => "r:local.other-target:0.1.0",
          "profile_id" => other_profile
      })

      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)

      assert %{
               reference: "r:local.other-target:0.1.0",
               resolved_reference: "r:local.other-target:0.1.0",
               profile_id: ^other_profile
             } = now

      same_but(before, now, [:reference, :resolved_reference, :profile_id])
    end

    test "a repoint the grant does not cover, or a time that is no time, is refused in the form and the row is unchanged",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "uncovered",
            version: "0.1.0",
            description: "No grant covers it"
          },
          unit_files: @wit
        )

      edit!(view, before.id)
      repoint = %{params | "reference" => "r:local.uncovered:0.1.0"}
      render_submit(view, "save", repoint)

      assert form_error(view) =~ "profile binding refused"
      refute :sys.get_state(view.pid).socket.assigns.flash["info"] == "Schedule saved"

      assert :sys.get_state(view.pid).socket.assigns.form.params["reference"] ==
               repoint["reference"]

      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(before, now, [])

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

    test "a reagent's schedule becomes a line for Aqua and back, binding a profile again",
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

      assert %{
               reference: "agent:local.aqua",
               resolved_reference: "agent:local.aqua",
               profile_id: nil
             } =
               aqua

      assert Jason.decode!(aqua.input) == %{"line" => "what changed overnight"}

      # Back to a reagent: the profile is asked for, then bound.
      edit!(view, before.id)
      assert :sys.get_state(view.pid).socket.assigns.form.params["target"] == "aqua"
      render_change(view, "change", %{"target" => "reagent"})
      back = Map.put(params, "target", "reagent")
      render_submit(view, "save", %{back | "profile_id" => ""})
      assert form_error(view) =~ "Please choose the grant this schedule runs under"
      {:ok, still} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(aqua, still, [])

      render_submit(view, "save", back)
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
                 "profile_id" => params["profile_id"],
                 "input" => %{"function" => "api#run", "args" => %{"trap" => false}}
               })

      assert said =~ "may not begin with sched_ or feed_"

      {:ok, other} =
        Opus.Schedules.Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "other-#{System.unique_integer([:positive])}",
          "cron_expression" => "0 0 1 1 *",
          "reference" => params["reference"],
          "profile_id" => params["profile_id"],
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

      profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.replacement")

      {:ok, _} =
        Opus.Schedules.Provider.handle("schedule", ctx, %{
          "action" => "update",
          "schedule_id" => opened.id,
          "reference" => "r:local.replacement:0.1.0",
          "profile_id" => profile,
          "input" => %{"function" => "api#run", "args" => %{"trap" => true}}
        })

      {:ok, changed} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), opened.id)
      render_submit(view, "save", %{params | "cron_custom" => "0 0 2 2 *"})

      assert form_error(view) =~ "This schedule changed since you opened it"
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), opened.id)
      same_but(changed, now, [])

      # The form now holds the schedule as it is, and saves against it.
      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.form.params["reference"] == "r:local.replacement:0.1.0"
      assert assigns.form.params["profile_id"] == profile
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
            profile_id: nil,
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
            profile_id: opened.profile_id,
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
      assert has_element?(view, "#schedule-form select[name=profile_id]")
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
      "profile_id" => params["profile_id"],
      "function" => params["function"],
      "args" => params["args"],
      "missed_runs" => "catch_up",
      "catch_up_limit" => "2"
    }
  end

  # A second reagent and its grant's profile id.
  defp other_reagent!(ctx) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "other-target", version: "0.1.0", description: "Another target"},
        unit_files: @wit
      )

    Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.other-target")
  end

  # The first reagent the form's Reagent select offers.
  defp reagent_option(view) do
    view
    |> element(~s(#schedule-form select[name="reference"] option[value*="schedule-target"]))
    |> render()
    |> then(&Regex.run(~r/value="([^"]+)"/, &1, capture: :all_but_first))
    |> hd()
  end

  # The profile select's options, each as its value and its text.
  defp profile_options(view) do
    view
    |> element(~s(#schedule-form select[name="profile_id"]))
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("option")
    |> Enum.map(fn option ->
      {option |> LazyHTML.attribute("value") |> List.first(),
       option |> LazyHTML.text() |> String.trim()}
    end)
  end

  defp assert_form(view, params) do
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.show_create

    for field <- ~w(name reference profile_id function args) do
      assert assigns.form.params[field] == params[field]
    end

    assert assigns.cron_preset == "custom"
    assert assigns.cron_custom == params["cron_custom"]
  end
end
