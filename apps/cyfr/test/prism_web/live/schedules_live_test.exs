# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SchedulesLiveTest do
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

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
    # The form opens on Ask Aqua; these tests make a reagent's schedule.
    render_change(view, "change", %{"cron_preset" => "custom", "target" => "reagent"})

    # A form is sent whole, the target it shows among its fields.
    params = %{
      "name" => "console-schedule-#{System.unique_integer([:positive])}",
      "target" => "reagent",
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

  # The schedules are a list, never a table: each row its four parts, side
  # by side while the page holds them and one under the other when it
  # does not, with no part held to one line and nothing scrolled sideways,
  # the "Runs next" line above the rows among them.
  test "a schedule's row is four parts at every width, in no table, and nothing scrolls sideways",
       %{view: view, ctx: ctx, params: params} do
    render_submit(view, "create", params)
    {:ok, %{id: id}} = schedule(ctx, params)

    next = view |> element("#schedule-next") |> render() |> LazyHTML.from_fragment()
    refute LazyHTML.to_html(next) =~ "whitespace-nowrap"
    refute LazyHTML.to_html(next) =~ "overflow-x-auto"
    assert Enum.empty?(LazyHTML.query(next, "table, th, td"))

    # A name of one long word breaks; that the line then fits a phone is
    # the browser's to show.
    assert next |> LazyHTML.query("p#schedule-next") |> LazyHTML.attribute("class") |> hd() =~
             "[overflow-wrap:anywhere]"

    rows = view |> element("#schedule-rows") |> render() |> LazyHTML.from_fragment()
    refute LazyHTML.to_html(rows) =~ "whitespace-nowrap"
    refute LazyHTML.to_html(rows) =~ "overflow-x-auto"
    assert Enum.empty?(LazyHTML.query(rows, "table, th, td"))
    refute LazyHTML.to_html(rows) =~ "data-label"

    [row] = rows |> LazyHTML.query("ul#schedule-rows > li") |> Enum.to_list()

    # Name, when, next and results, Manage: one drawing, side by side
    # while the page holds them and one under the other when it does not.
    [grid] = row |> LazyHTML.query("li > div.grid") |> Enum.to_list()

    assert grid
           |> LazyHTML.query("[data-part]")
           |> Enum.flat_map(&LazyHTML.attribute(&1, "data-part")) ==
             ~w(name when next manage)

    assert grid |> LazyHTML.attribute("class") |> hd() =~ "@3xl:grid-cols-"

    part = fn name ->
      grid
      |> LazyHTML.query(~s([data-part="#{name}"]))
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    # A reagent reads as its name, its reference under Details.
    assert part.("name") == params["name"] <> " schedule-target Shows you each new answer"
    assert part.("when") == "0 0 1 1 *"
    assert part.("next") =~ ~r/\ANext .+ 0 runs, 0 errors\z/
    refute part.("next") =~ "active"
    assert part.("manage") == "Manage"

    # Nothing of its acts stands in the row until Manage opens it.
    assert has_element?(view, ~s(#schedule-manage-#{id}[hidden]))
    refute has_element?(view, "#missed-#{id}")

    assert has_element?(
             view,
             ~s(#schedule-manage-#{id} [data-test="schedule-reference"]),
             "r:local.schedule-target"
           )

    view |> element(~s(#schedule-#{id} [data-test="schedule-manage"])) |> render_click()
    refute has_element?(view, ~s(#schedule-manage-#{id}[hidden]))

    assert view
           |> element("#schedule-manage-#{id}")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("button")
           |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) == ~w(Edit Pause Delete)

    view |> element(~s(#schedule-#{id} [data-test="schedule-manage"])) |> render_click()
    assert has_element?(view, ~s(#schedule-manage-#{id}[hidden]))
  end

  test "Manage's acts each still do what they did, and answer in the row",
       %{view: view, ctx: ctx, params: params} do
    render_submit(view, "create", params)
    {:ok, %{id: id}} = schedule(ctx, params)
    # The schedule just made is marked where it stands, with no notice.
    assert has_element?(view, "#schedule-#{id}.made")
    assert :sys.get_state(view.pid).socket.assigns.flash == %{}

    view |> element(~s(#schedule-#{id} [data-test="schedule-manage"])) |> render_click()
    refute has_element?(view, "#schedule-#{id}.made")

    view |> element(~s(#schedule-manage-#{id} button[phx-click="pause"])) |> render_click()
    assert {:ok, %{status: "paused"}} = schedule(ctx, params)
    assert has_element?(view, ~s(#schedule-#{id}.made [data-test="schedule-status"]), "Paused")
    assert :sys.get_state(view.pid).socket.assigns.flash == %{}

    view |> element(~s(#schedule-manage-#{id} button[phx-click="resume"])) |> render_click()
    assert {:ok, %{status: "active"}} = schedule(ctx, params)
    assert has_element?(view, "#schedule-#{id}.made")
    refute has_element?(view, ~s(#schedule-#{id} [data-test="schedule-status"]))

    view |> element(~s(#schedule-manage-#{id} [data-test="schedule-edit"])) |> render_click()
    assert has_element?(view, ~s(#schedule-form [data-test="schedule-editing"]), params["name"])

    # A refusal of a row's act is said in that row, and goes at the next press.
    {:ok, _} = Arca.CronSchedule.soft_delete(Sanctum.Context.actor(ctx), id)
    render_click(view, "pause", %{"id" => id})
    assert has_element?(view, ~s([data-answer="#{id}"] [role="alert"]))
    assert :sys.get_state(view.pid).socket.assigns.flash == %{}
    render_click(view, "manage", %{"id" => id})
    refute has_element?(view, ~s([data-answer="#{id}"]))
  end

  describe "the form" do
    test "asks in a person's order, opens on Ask Aqua, and on the reagent when Aqua's offer names one",
         %{conn: conn, params: params} do
      {view, _html} = mount_athanor(conn, "/schedules")
      render_click(view, "toggle_create")

      names = fn view ->
        view
        |> element("#schedule-form")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input[name], select[name], textarea[name]")
        |> Enum.flat_map(&LazyHTML.attribute(&1, "name"))
      end

      assert names.(view) == ~w(name target line cron_preset missed_runs)

      assert has_element?(
               view,
               ~s(select[name="target"] option[value="aqua"][selected]),
               "Ask Aqua"
             )

      assert view
             |> element(~s(select[name="target"]))
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("option")
             |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) == [
               "Ask Aqua",
               "Run a reagent"
             ]

      render_change(view, "change", %{"target" => "reagent", "missed_runs" => "catch_up"})

      assert names.(view) ==
               ~w(name target reference function args quiet quiet cron_preset missed_runs catch_up_limit)

      # How many is asked only for Catch up.
      render_change(view, "change", %{"missed_runs" => "skip"})
      refute has_element?(view, ~s(#schedule-form input[name="catch_up_limit"]))

      {offered, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer(params)))
      assert has_element?(offered, ~s(select[name="target"] option[value="reagent"][selected]))

      {bare, _html} = mount_athanor(conn, "/schedules?new=&name=nightly")
      assert has_element?(bare, ~s(select[name="target"] option[value="aqua"][selected]))
      assert has_element?(bare, ~s(#schedule-form input[name="name"][value="nightly"]))
    end

    test "has one Cancel beside its solid button, and the header shows no button for it meanwhile",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/schedules")

      toggles = fn ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#schedules-page button[phx-click="toggle_create"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      assert toggles.() == ["New schedule"]
      render_click(view, "toggle_create")
      assert toggles.() == ["Cancel"]
      assert has_element?(view, ~s(#schedule-form button[type="submit"]), "Create schedule")

      view |> element(~s(#schedule-form button[phx-click="toggle_create"])) |> render_click()
      refute has_element?(view, "#schedule-form")
      assert toggles.() == ["New schedule"]
    end

    test "a missing name is refused under its field by the page, and the refusal goes as the field changes",
         %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", %{params | "name" => "  "})
      assert {:error, :not_found} = schedule(ctx, %{"name" => "  "})

      assert has_element?(
               view,
               ~s(#schedule-form input#schedule-name ~ [role="alert"]),
               "Give the schedule a name."
             )

      refute has_element?(view, "#schedule-form-error")

      view
      |> form("#schedule-form", %{"name" => "n"})
      |> render_change(%{"_target" => ["name"]})

      refute has_element?(view, ~s(#schedule-form [role="alert"]))

      # A refusal of no one field (the schedule an Edit saves is gone) is
      # the form's own: it names the form it describes, goes when a field
      # changes, and when the form is sent again.
      render_submit(view, "create", params)
      assert {:ok, %{id: id}} = schedule(ctx, params)
      render_click(view, "edit", %{"id" => id})
      {:ok, _} = Arca.CronSchedule.soft_delete(Sanctum.Context.actor(ctx), id)

      render_submit(view, "save", params)
      assert has_element?(view, ~s(form#schedule-form[aria-describedby="schedule-form-error"]))
      assert has_element?(view, "#schedule-form-error[role=alert]")
      assert alerts(view) == 1

      view |> form("#schedule-form", %{"args" => "{}"}) |> render_change(%{"_target" => ["args"]})
      refute has_element?(view, "#schedule-form-error")
      refute has_element?(view, "form#schedule-form[aria-describedby]")
      render_submit(view, "save", params)
      assert has_element?(view, "#schedule-form-error")
    end

    # What the tool refuses is placed by the argument its refusal names,
    # never by its words: a reagent whose very name holds another
    # argument's is refused under the reagent, whatever else the form holds.
    test "a reagent that is not there is refused under its field, though its name is another argument's",
         %{conn: conn, ctx: ctx} do
      offered =
        "/schedules?new=1&name=Weekly&reference=r:local.catch_up_limit:1.0.0" <>
          "&function=api%23read&cron_expression=0%209%20*%20*%201-5"

      under = ~s(#schedule-reference-refusal[role="alert"])

      for missed <- [
            %{"missed_runs" => "skip"},
            %{"missed_runs" => "catch_up", "catch_up_limit" => "2"}
          ] do
        {view, _html} = mount_athanor(conn, offered)

        for {field, value} <- Enum.sort(missed, :desc) do
          view
          |> form("#schedule-form", %{field => value})
          |> render_change(%{"_target" => [field]})
        end

        view |> form("#schedule-form") |> render_submit()

        assert {:error, :not_found} = schedule(ctx, %{"name" => "Weekly"})
        assert has_element?(view, under, "r:local.catch_up_limit:1.0.0"), inspect(missed)

        assert has_element?(
                 view,
                 ~s(#schedule-reference[aria-describedby="schedule-reference-refusal"])
               )

        refute has_element?(view, "#schedule-catch-up-refusal")
        refute has_element?(view, "#schedule-form-error")
        assert alerts(view) == 1

        view |> form("#schedule-form") |> render_change(%{"_target" => ["reference"]})
        refute has_element?(view, under)
      end
    end

    test "a function the reagent does not have is refused under Function",
         %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", %{params | "function" => "api#missing"})
      assert {:error, :not_found} = schedule(ctx, params)

      under = ~s(#schedule-function-refusal[role="alert"])
      assert has_element?(view, under, "has no function api#missing")

      assert has_element?(
               view,
               ~s(#schedule-function[aria-describedby="schedule-function-refusal"])
             )

      refute has_element?(view, "#schedule-form-error")
      assert alerts(view) == 1

      view
      |> form("#schedule-form", %{"function" => "api#run"})
      |> render_change(%{"_target" => ["function"]})

      refute has_element?(view, under)
    end

    # What the page refuses before the tool is asked, and what the tool
    # refuses of one field, each said under that field and nowhere else,
    # and gone when that field is changed.
    test "an empty or refused field is said under that field, never under the form, and goes when the field changes",
         %{view: view, ctx: ctx, params: params} do
      aqua = %{
        "name" => params["name"],
        "target" => "aqua",
        "line" => "  ",
        "cron_custom" => "0 0 1 1 *"
      }

      catch_up = fn limit ->
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => limit})
      end

      for {sent, field, id, said} <- [
            {aqua, "line", "schedule-line", "Write the line for Aqua."},
            {%{params | "reference" => ""}, "reference", "schedule-reference",
             "Choose a reagent."},
            {%{params | "function" => " "}, "function", "schedule-function",
             "Name the function."},
            {%{params | "function" => "no such"}, "function", "schedule-function",
             "Choose one of the reagent's functions to run."},
            {%{params | "args" => "[1]"}, "args", "schedule-args",
             "The arguments must be a JSON object"},
            {%{params | "cron_custom" => " "}, "cron_custom", "schedule-cron-custom",
             "Write the cron expression."},
            # The tool's refusals, of the one field each speaks of.
            {%{params | "cron_custom" => "* * *"}, "cron_custom", "schedule-cron-custom",
             "Invalid cron expression"},
            {%{aqua | "line" => String.duplicate("a", 32 * 1024 + 1)}, "line", "schedule-line",
             "The line is too long"},
            {%{params | "name" => "sched_mine"}, "name", "schedule-name",
             "The name may not begin with sched_ or feed_"},
            {catch_up.("1000000"), "catch_up_limit", "schedule-catch-up",
             "Say how many runs to catch up on, from 1 to "},
            {catch_up.(""), "catch_up_limit", "schedule-catch-up",
             "Say how many runs to catch up on, as a whole number of 1 or more."},
            {catch_up.("0"), "catch_up_limit", "schedule-catch-up",
             "Say how many runs to catch up on, as a whole number of 1 or more."},
            {catch_up.("two"), "catch_up_limit", "schedule-catch-up",
             "Say how many runs to catch up on, as a whole number of 1 or more."}
          ] do
        render_change(view, "change", %{"target" => sent["target"]})
        render_submit(view, "create", sent)

        assert has_element?(view, ~s(##{id}[aria-describedby="#{id}-refusal"])), id
        assert has_element?(view, ~s(label[for="#{id}"])), id
        assert has_element?(view, "##{id}-refusal[role=alert]", said), said
        assert alerts(view) == 1, said
        refute has_element?(view, "#schedule-form-error")
        assert {:error, :not_found} = schedule(ctx, sent)

        render_change(view, "change", %{field => "x", "_target" => [field]})
        refute has_element?(view, ~s(#schedule-form [role="alert"])), said
      end

      # Two fields refused are each said under their own.
      render_submit(view, "create", %{params | "name" => "", "function" => ""})
      assert has_element?(view, "#schedule-name-refusal", "Give the schedule a name.")
      assert has_element?(view, "#schedule-function-refusal", "Name the function.")
      render_change(view, "change", %{"name" => "n", "_target" => ["name"]})
      refute has_element?(view, "#schedule-name-refusal")
      assert has_element?(view, "#schedule-function-refusal")

      # No time chosen is said under When, and choosing one takes it.
      render_change(view, "change", %{"cron_preset" => ""})
      render_submit(view, "create", params)
      assert has_element?(view, ~s(#schedule-when[aria-describedby="schedule-when-refusal"]))
      assert has_element?(view, "#schedule-when-refusal[role=alert]", "Choose when it runs.")
      refute has_element?(view, "#schedule-form-error")
      assert {:error, :not_found} = schedule(ctx, params)
      render_change(view, "change", %{"cron_preset" => "custom", "_target" => ["cron_preset"]})
      refute has_element?(view, ~s(#schedule-form [role="alert"]))

      # Sent again as it should be, the form makes the schedule.
      render_submit(view, "create", params)
      assert {:ok, _made} = schedule(ctx, params)
    end

    test "every label is tied to its field by the shared form field, and the page starts no call off its events" do
      source = File.read!(Path.expand("../../../lib/prism_web/live/schedules_live.ex", __DIR__))
      refute source =~ "<label"
      refute source =~ ~r/\srequired(\s|>|=)/
      # No press is left waiting: nothing runs off an event to be given back.
      refute source =~ "start_async"
      refute source =~ "Task."
    end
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

  describe "a reagent's answers and permissions" do
    @watch "r:local.watch:1.0.0"
    @hosts ["example.net", "api.example.com", "*.example.org"]
    @credential "credential api_key api.example.com"

    # A reagent that reaches a host, a host
    # by a pattern and a key, and declares an action it asks before.
    setup %{ctx: ctx, params: params} do
      manifest = %{
        "name" => "watch",
        "version" => "1.0.0",
        "publisher" => "local",
        "asks" => [%{"name" => "delete_table", "title" => "delete a table"}],
        "caps" => %{"egress" => %{"domains" => @hosts}},
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:example.com",
            "reason" => "to ask",
            "fields" => ["KEY"],
            "hosts" => ["api.example.com"],
            "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
          }
        }
      }

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "watch", version: "1.0.0", manifest: Jason.encode!(manifest)},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      watch =
        Map.merge(params, %{"reference" => @watch, "function" => "api#run", "args" => "{}"})

      {:ok, watch: watch}
    end

    defp watch_key!(ctx, name) do
      {:ok, entry} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: name,
          kind: "api_key",
          provider_hint: "example.com",
          fields: %{"KEY" => "k"},
          destination: %{"hosts" => ["api.example.com"]}
        })

      entry
    end

    # The form's name for the choice of `line`, as its row draws it.
    defp permit(view, line) do
      [name] =
        view
        |> element(~s([data-line="#{line}"] select[name^="permit"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("select")
        |> LazyHTML.attribute("name")

      [_, key] = Regex.run(~r/\Apermit\[(.+)\]\z/, name)
      key
    end

    defp answers(ctx, name \\ "watch") do
      {:ok, rows} =
        Arca.Questions.standing(Sanctum.Context.actor(ctx), ctx.user_id, "local", "r", name)

      rows
    end

    defp stands(view, line),
      do:
        ~s([data-line="#{line}"] [data-test="schedule-permission-stands"])
        |> then(&element(view, &1))
        |> render()

    # The watch's schedule, made with these choices by line.
    defp watched!(view, ctx, watch, choices \\ %{}) do
      render_change(view, "change", watch)
      permit = Map.new(choices, fn {line, lasts} -> {permit(view, line), lasts} end)
      render_submit(view, "create", Map.put(watch, "permit", permit))
      {:ok, made} = schedule(ctx, watch)
      made
    end

    defp answer!(ctx, effect, caller, until \\ nil) do
      digest = Prima.Manifest.Asks.digest(%{name: "delete_table", title: "delete a table"})
      answer = %Prima.Question.Standing{effect: effect, caller: caller, until: until}
      {:ok, _} = Sanctum.Questions.set(ctx, "local", "watch", "ask delete_table", digest, answer)
    end

    # The next run of a schedule, `meanwhile` called while it goes on, and
    # its row once that ended.
    defp run!(ctx, id, meanwhile \\ fn -> :ok end) do
      row = fn -> elem(Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id), 1) end
      %{run_count: runs, error_count: errors} = row.()

      Arca.Repo.get!(Arca.Schemas.CronSchedule, id)
      |> Ecto.Changeset.change(next_run_at: DateTime.add(DateTime.utc_now(), -2, :second))
      |> Arca.Repo.update!()

      start_supervised!(Opus.Schedules.Scheduler)
      meanwhile.()

      Prima.Test.Wait.wait_until(
        fn -> row.().run_count + row.().error_count == runs + errors + 1 end,
        15_000
      )

      stop_supervised!(Opus.Schedules.Scheduler)
      if row.().run_count > runs, do: :ran, else: :failed
    end

    defp asks_to(ask_no \\ 1),
      do:
        {:ask,
         %{
           "ask_no" => ask_no,
           "action" => "delete_table",
           "summary" => "Drop the table users",
           "operation" => "DROP TABLE users"
         }}

    test "are each new one the person's to see, ticked, or stay with the runs once cleared",
         %{view: view, ctx: ctx, watch: watch} do
      render_change(view, "change", %{"target" => "aqua"})
      refute has_element?(view, "#schedule-answers")

      render_change(view, "change", watch)
      assert has_element?(view, "label[for=schedule-answers]", "Show me each new answer")
      assert has_element?(view, "#schedule-answers[checked]")

      view |> form("#schedule-form") |> render_submit()
      assert {:ok, %{quiet: false, set_by: "person", id: id}} = schedule(ctx, watch)
      assert has_element?(view, "#schedule-#{id}", "Shows you each new answer")

      render_click(view, "edit", %{"id" => id})
      assert has_element?(view, "#schedule-answers[checked]")
      view |> element("#schedule-form") |> render_submit(%{"quiet" => "true"})
      assert {:ok, %{quiet: true}} = schedule(ctx, watch)
      assert has_element?(view, "#schedule-#{id}", "Answers stay with its runs")

      render_click(view, "edit", %{"id" => id})
      assert has_element?(view, "#schedule-answers")
      refute has_element?(view, "#schedule-answers[checked]")
      render_submit(view, "save", Map.put(watch, "quiet", "false"))
      assert {:ok, %{quiet: false}} = schedule(ctx, watch)

      off = Map.merge(watch, %{"name" => "quiet", "quiet" => "true"})
      render_click(view, "toggle_create")
      render_change(view, "change", %{"cron_preset" => "custom"})
      render_submit(view, "create", off)
      assert {:ok, %{quiet: true}} = schedule(ctx, off)
    end

    test "of a key's schedule are nobody's to be shown, and its form asks nothing",
         %{conn: conn, ctx: ctx} do
      key =
        line!(ctx, "By key", %{
          set_by: "key:key_1",
          reference: @watch,
          input: ~s({"function":"api#run","args":{}})
        })

      {view, _html} = mount_athanor(conn, "/schedules")
      row = view |> element("#schedule-#{key.id}") |> render()
      assert row =~ "Set by an API key"
      assert row =~ "Answers stay with its runs"
      render_click(view, "edit", %{"id" => key.id})
      assert has_element?(view, "#schedule-form")
      refute has_element?(view, "#schedule-answers")
    end

    test "a choice made for one reagent is none for another, whatever both reach",
         %{conn: conn, ctx: ctx, watch: watch} do
      manifest = %{
        "name" => "another",
        "version" => "1.0.0",
        "publisher" => "local",
        "caps" => %{"egress" => %{"domains" => ["example.net"]}}
      }

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "another", version: "1.0.0", manifest: Jason.encode!(manifest)},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {view, _html} = mount_athanor(conn, "/schedules")
      render_click(view, "toggle_create")
      render_change(view, "change", %{"cron_preset" => "custom", "target" => "reagent"})
      render_change(view, "change", watch)
      line = "http example.net"
      chosen = Map.put(watch, "permit", %{permit(view, line) => "always"})
      render_change(view, "change", chosen)
      assert has_element?(view, ~s([data-line="#{line}"] option[value=always][selected]))

      other = %{chosen | "reference" => "r:local.another:1.0.0"}
      render_change(view, "change", Map.put(other, "_target", ["reference"]))
      refute has_element?(view, ~s([data-line="#{line}"] option[selected]))
      view |> form("#schedule-form") |> render_submit()
      assert {:ok, %{resolved_reference: "r:local.another:1.0.0"}} = schedule(ctx, other)
      assert answers(ctx, "another") == []
    end

    test "asks what it may do, chooses nothing for the person, and gives nothing they left",
         %{view: view, ctx: ctx, watch: watch} do
      key = watch_key!(ctx, "work key")
      render_change(view, "change", watch)

      for line <- ["http example.net", @credential, "ask delete_table"] do
        row = ~s([data-line="#{line}"])
        assert has_element?(view, row <> " select option[value=ask]", "Ask me in the run")
        assert has_element?(view, row <> " select option[value=always]")
        assert has_element?(view, row <> " select option[value=once]")
        refute has_element?(view, row <> " option[selected]")
      end

      # A run names the host a pattern stands for, so only a run asks it.
      assert stands(view, "http *.example.org") =~ "Asked in the run"
      refute has_element?(view, ~s([data-line="http *.example.org"] select))

      render_submit(view, "create", watch)
      assert {:ok, _made} = schedule(ctx, watch)
      assert answers(ctx) == []
      assert key.id
    end

    test "always stands for this schedule, one time for its next run, whenever that is",
         %{view: view, ctx: ctx, watch: watch} do
      key = watch_key!(ctx, "work key")
      render_change(view, "change", watch)
      # The one key that fits is named, since the answer lets it be used.
      assert has_element?(view, ~s([data-line="#{@credential}"] label), "with work key")

      made =
        watched!(view, ctx, watch, %{
          "http example.net" => "always",
          @credential => "always",
          "ask delete_table" => "once"
        })

      caller = "schedule:" <> made.id
      next = caller <> "/next"
      entry = key.id

      given = fn -> ctx |> answers() |> Enum.sort_by(& &1.line) end

      assert [
               %{line: "ask delete_table", caller: ^next, vault_entry_id: nil},
               %{line: @credential, caller: ^caller, vault_entry_id: ^entry},
               %{line: "http example.net", caller: ^caller, vault_entry_id: nil}
             ] = before = given.()

      for row <- before, do: assert(%{effect: "allow", until: nil} = row)

      # Edit says how each stands, and asks none of them again.
      render_click(view, "edit", %{"id" => made.id})
      assert stands(view, "http example.net") =~ "Allowed, always"
      assert stands(view, "ask delete_table") =~ "Allowed in its next run"

      for line <- ["http example.net", @credential, "ask delete_table"],
          do: refute(has_element?(view, ~s([data-line="#{line}"] select)), line)

      # Another time of the schedule's changes none of them.
      render_submit(view, "save", %{watch | "cron_custom" => "0 0 2 1 *"})
      assert {:ok, %{cron_expression: "0 0 2 1 *"}} = schedule(ctx, watch)
      assert given.() == before
    end

    test "one time chosen while a run goes on is for the run after it, and for no other",
         %{view: view, ctx: ctx, watch: watch} do
      quiet = {:output, %{"ok" => nil}}

      worker!("r:local.watch", [
        {:probe, self()},
        asks_to(),
        asks_to(),
        asks_to(2),
        quiet,
        asks_to()
      ])

      %{id: id} = watched!(view, ctx, watch)

      assert :failed ==
               run!(ctx, id, fn ->
                 assert_receive {:scripted_probe, player, _run}, 10_000
                 render_click(view, "edit", %{"id" => id})
                 permit = %{permit(view, "ask delete_table") => "once"}
                 render_submit(view, "save", Map.put(watch, "permit", permit))
                 send(player, :continue)
               end)

      assert [%{line: "ask delete_table"}] = answers(ctx)
      assert run!(ctx, id) == :ran
      assert answers(ctx) == []
      render_click(view, "edit", %{"id" => id})
      assert has_element?(view, ~s([data-line="ask delete_table"] select))
      assert run!(ctx, id) == :failed
    end

    test "says how a line stands as its run would find it, and until when",
         %{view: view, ctx: ctx, watch: watch} do
      %{id: id} = watched!(view, ctx, watch)
      stands = fn -> stands(view, "ask delete_table") end

      # This schedule's own answer comes before one for every caller.
      answer!(ctx, :deny, :any)
      render_click(view, "edit", %{"id" => id})
      assert stands.() =~ "Not allowed, always"
      answer!(ctx, :allow, {:schedule, id})
      render_click(view, "edit", %{"id" => id})
      assert stands.() =~ "Allowed, always"
      worker!("r:local.watch", [asks_to(), {:output, %{"ok" => nil}}])
      assert run!(ctx, id) == :ran

      # An hour's refusal is an hour's, whatever the schedule's time becomes.
      hour = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
      answer!(ctx, :deny, {:schedule, id}, hour)
      render_click(view, "edit", %{"id" => id})

      assert stands.() =~
               ~r/Not allowed until\s+<time[^>]*#{Calendar.strftime(hour, "%Y-%m-%dT%H:%M:%S")}/

      render_submit(view, "save", %{watch | "cron_custom" => "0 0 2 1 *"})
      assert Enum.any?(answers(ctx), &match?(%{effect: "deny", until: %DateTime{}}, &1))
    end

    test "pages left open read how a line stands again as its run spends it, what was typed kept",
         %{conn: conn, view: view, ctx: ctx, watch: watch} do
      %{id: id} =
        watched!(view, ctx, watch, %{"ask delete_table" => "once", "http example.net" => "once"})

      {reagent, _html} = mount_athanor(conn, "/compendium/" <> @watch)
      assert has_element?(reagent, "[data-test=permission-answer]", "one run of the schedule")
      render_click(view, "edit", %{"id" => id})
      assert stands(view, "ask delete_table") =~ "Allowed in its next run"

      worker!("r:local.watch", [{:output, %{"ok" => nil}}])
      assert run!(ctx, id) == :ran
      assert answers(ctx) == []

      # Each follows the schedule by itself.
      assert has_element?(view, ~s([data-line="ask delete_table"] select))
      refute has_element?(reagent, "[data-test=permission-answer]")

      # What the person typed and chose stays as the form reads again.
      row = permit(view, "ask delete_table")
      typed = Map.merge(watch, %{"name" => "typed", "permit" => %{row => "always"}})
      render_change(view, "change", typed)
      answer!(ctx, :deny, :any)
      render_click(view, "refresh")
      assert stands(view, "ask delete_table") =~ "Not allowed, always"
      for %{id: answer} <- answers(ctx), do: :ok = Sanctum.Questions.forget(ctx, answer)
      render_click(view, "refresh")
      assert has_element?(view, ~s(#schedule-form input[name="name"][value="typed"]))
      assert has_element?(view, ~s([data-line="ask delete_table"] option[value=always][selected]))
    end

    test "why an answer reached nobody and what its last run said are two lines",
         %{conn: conn, view: view, ctx: ctx, watch: watch} do
      %{id: id} = watched!(view, ctx, watch)
      actor = Sanctum.Context.actor(ctx)

      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
          set: [set_by: "agent:aqua"]
        )

      worker!("r:local.watch", [{:output, "red"}])
      assert run!(ctx, id) == :ran
      {:ok, waiting} = Arca.ScheduleOccurrences.waiting_for_agents(ctx.instance)
      [%{id: ended}] = Enum.filter(waiting, &(&1.schedule_id == id))
      :ok = Arca.ScheduleOccurrences.refused(actor, ended, "Its thread is archived.")
      {:ok, _} = Arca.CronSchedule.record_error(actor, id, "The watch is offline.", nil)

      {page, _html} = mount_athanor(conn, "/schedules")
      row = "#schedule-#{id} "
      assert has_element?(page, row <> "[data-test=schedule-refused]", "Its thread is archived.")
      assert has_element?(page, row <> "[data-test=schedule-last-error]", "The watch is offline.")

      get = %{"action" => "get", "schedule_id" => id}

      assert {:ok, %{refused: "Its thread is archived.", last_error: "The watch is offline."}} =
               Opus.Schedules.Provider.handle("schedule", ctx, get)
    end

    test "one of one time that ran goes with the edit that leaves nothing waiting",
         %{conn: conn, view: view, ctx: ctx, watch: watch} do
      at = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

      {:ok, %{schedule_id: id}} =
        Opus.Schedules.Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => watch["name"],
          "reference" => @watch,
          "input" => %{"function" => "api#run", "args" => %{}},
          "at" => at
        })

      worker!("r:local.watch", [{:output, "green"}])
      assert run!(ctx, id) == :ran
      {other, _html} = mount_athanor(conn, "/schedules")
      assert has_element?(other, "#schedule-#{id}")
      actor = Sanctum.Context.actor(ctx)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))

      render_click(view, "refresh")
      render_click(view, "edit", %{"id" => id})
      view |> element("#schedule-form") |> render_submit(%{"quiet" => "true"})

      assert render(view) =~ "The schedule #{watch["name"]} had nothing left to do and is gone"
      refute has_element?(view, "#schedule-form")
      assert_receive %Cyfr.Bus.Schedules{schedule_id: ^id, kind: :removed}
      refute has_element?(view, "#schedule-#{id}")
      refute has_element?(other, "#schedule-#{id}")
    end

    test "a line whose key more than one fits is refused until one is named",
         %{view: view, ctx: ctx, watch: watch} do
      _work = watch_key!(ctx, "work key")
      home = watch_key!(ctx, "home key")
      render_change(view, "change", watch)
      row = permit(view, @credential)
      permitted = Map.put(watch, "permit", %{row => "always"})

      render_submit(view, "create", permitted)
      assert has_element?(view, "#permit-#{row}-refusal", "Choose which key")
      assert {:error, :not_found} = schedule(ctx, watch)

      render_submit(view, "create", Map.put(permitted, "entry", %{row => home.id}))
      assert {:ok, _made} = schedule(ctx, watch)
      assert [%{line: @credential, vault_entry_id: named}] = answers(ctx)
      assert named == home.id
    end

    test "a first run allowed always goes through with nothing asked",
         %{view: view, ctx: ctx, watch: watch} do
      worker!("r:local.watch", [asks_to(), {:output, %{"ok" => nil}}])
      %{id: id} = watched!(view, ctx, watch, %{"ask delete_table" => "always"})
      assert run!(ctx, id) == :ran
      assert {:ok, []} = Arca.Questions.list_open(Sanctum.Context.actor(ctx), ctx.user_id)
    end
  end

  # The form a turn's `schedule.create` opened makes the schedule for the
  # thread and the agent that asked, whatever it runs: a workspace's own
  # thread, and no thread for the daily one, whose day passes.
  test "a schedule Aqua asked for is made for its agent, and its thread as its hint says", %{
    conn: conn,
    ctx: ctx
  } do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "watch", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    workspace = Prima.UUID7.generate_id("thread")

    Arca.Repo.insert!(%Arca.Schemas.Thread{
      id: workspace,
      athanor_id: ctx.athanor_id,
      created_by: ctx.user_id,
      kind: "workspace",
      title: "Deploy",
      workspace_state: "open"
    })

    {:ok, %{id: today}} = Aqua.Day.current(ctx)

    for {name, thread, made_for, hint} <- [
          {"deploy", workspace, workspace, "In the thread that asked for this"},
          {"daily", today, nil, "In that day's daily thread"}
        ] do
      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(Sanctum.Context.actor(ctx), thread, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "watch it"},
          turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
        })

      watch = %{
        "name" => name,
        "reference" => "r:local.watch:1.0.0",
        "function" => "api#run",
        "args" => "{}"
      }

      offer = watch |> offer() |> Map.put("asked_by_turn", turn.id)
      {view, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer))
      assert has_element?(view, "label[for=schedule-answers]", "Send each new answer to Aqua")
      assert has_element?(view, "#schedule-answers-hint", hint)
      view |> form("#schedule-form") |> render_submit()

      assert {:ok, %{set_by: "agent:aqua", quiet: false, thread_id: ^made_for, id: id}} =
               schedule(ctx, watch)

      render_click(view, "edit", %{"id" => id})
      assert has_element?(view, "label[for=schedule-answers]", "Send each new answer to Aqua")
      assert has_element?(view, "#schedule-answers-hint", hint)
    end
  end

  test "a schedule an app asked for says that app gets its answers", %{conn: conn, ctx: ctx} do
    {:ok, %{id: id}} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        set_by: "tincture:local.weather",
        name: "morning-rain",
        cron_expression: "0 6 * * *",
        reference: "r:local.watch:1.0.0",
        resolved_reference: "r:local.watch:1.0.0",
        input: ~s({"function":"api#run","args":{}}),
        next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        cap: 0
      })

    {view, _html} = mount_athanor(conn, "/schedules")
    assert has_element?(view, "#schedule-#{id}", "Answers go to the app local.weather")
    refute has_element?(view, "#schedule-#{id}", "Shows you each new answer")
    render_click(view, "edit", %{"id" => id})
    ticked = "Give each new answer to the app local.weather"
    assert has_element?(view, "label[for=schedule-answers]", ticked)
    assert has_element?(view, "#schedule-answers[checked]")
  end

  # The shipped watcher of GitHub's checks, asked for as its own example asks.
  test "a watch of a public repository's checks opens filled in, and is made once allowed",
       %{conn: conn, ctx: ctx} do
    Cyfr.Test.SeedBundle.lay!(["github-actions"])
    %{manifest: manifest} = unit = Cyfr.Test.SeedBundle.local_unit!("r", "github-actions")
    segments = Compendium.EntryPath.version_dir("r", "local", unit.name, unit.version)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), segments)
    {:ok, _} = Compendium.Registry.register_from_arca(ctx, segments)

    [%{"args" => args}] =
      Enum.filter(manifest["examples"]["api#watch"], &is_map_key(&1["args"], "workflow"))

    watch = %{
      "name" => "checks",
      "reference" => "#{unit.ref}:#{unit.version}",
      "function" => "api#watch",
      "args" => Jason.encode!(args)
    }

    {view, _html} = mount_athanor(conn, "/schedules?" <> URI.encode_query(offer(watch)))
    assert has_element?(view, "#schedule-answers[checked]")
    line = ~s([data-line="http api.github.com"] select)
    assert has_element?(view, line <> " option[value=always]")

    # A key is for a private repository alone: nothing here needs one.
    key = ~s([data-line="credential github api.github.com"])
    assert has_element?(view, key, ~r/Optional: .*private repository/)
    refute has_element?(view, key, "asked in the run")

    [name] =
      view |> element(line) |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute("name")

    view |> form("#schedule-form", %{name => "always"}) |> render_submit()

    assert {:ok, %{quiet: false, input: input} = made} = schedule(ctx, watch)
    assert Jason.decode!(input) == %{"function" => "api#watch", "args" => args}
    caller = "schedule:" <> made.id

    assert {:ok, [%{line: "http api.github.com", caller: ^caller, effect: "allow", until: nil}]} =
             Arca.Questions.standing(
               Sanctum.Context.actor(ctx),
               ctx.user_id,
               "local",
               "r",
               unit.name
             )
  end

  describe "a line for Aqua" do
    test "the form takes a line in place of a reagent and a call, and the schedule holds it",
         %{view: view, ctx: ctx, params: params} do
      render_change(view, "change", %{"target" => "aqua"})

      assert has_element?(view, "textarea[name=line]")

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

      assert has_element?(view, "#schedule-line-refusal[role=alert]", "Write the line for Aqua.")
      refute has_element?(view, "#schedule-form-error")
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
              set_by: "person",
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
      do: view |> element("#schedule-rows > li", ~r/\A\s*#{Regex.escape(row.name)}\s/) |> render()

    test "with one more than a page, the page offers the rest, and the oldest can be reached and paused",
         %{conn: conn, ctx: ctx} do
      oldest = line!(ctx, "Reminder 0", %{set_by: "agent:aqua", maker: "planner"})
      for n <- 1..25, do: line!(ctx, "Reminder #{n}", %{set_by: "agent:aqua", maker: "planner"})
      {view, _html} = mount_athanor(conn, "/schedules")

      setters = fn -> length(Regex.scan(~r/data-test="schedule-maker"/, render(view))) end
      assert setters.() == 25
      refute render(view) =~ ~s(phx-value-id="#{oldest.id}")

      view |> element(~s([data-test="schedules-more"])) |> render_click()
      assert setters.() == 26
      refute has_element?(view, ~s([data-test="schedules-more"]))

      view
      |> element(~s(button[phx-click="pause"][phx-value-id="#{oldest.id}"]))
      |> render_click()

      assert {:ok, %{status: "paused"}} =
               Arca.CronSchedule.get(Sanctum.Context.actor(ctx), oldest.id)
    end

    # The page on a screen whose browser reports `zone`.
    defp on_screen(conn, zone),
      do: mount_athanor(put_connect_params(conn, %{"time_zone" => zone}), "/schedules")

    # A cron expression is read in UTC: a preset that names a time of day
    # says so, and so does the Custom field.
    defp presets(view) do
      view
      |> element(~s(select[name="cron_preset"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("option[data-cron]")
      |> Map.new(
        &{hd(LazyHTML.attribute(&1, "data-cron")), &1 |> LazyHTML.text() |> String.trim()}
      )
    end

    test "the form's presets say their time on the screen's clock, send the same cron, and Custom says it is read in UTC",
         %{conn: conn, ctx: ctx} do
      # No zone known yet: the hour is said in UTC, and the page says so.
      {view, _html} = mount_athanor(conn, "/schedules")
      render_click(view, "toggle_create")
      assert presets(view)["0 9 * * *"] == "Every day at 9:00 AM UTC"
      assert presets(view)["0 * * * *"] == "Every hour"
      assert has_element?(view, ~s([data-test="schedule-zone"]), "the times shown are in UTC")

      # A zone by its shape that no one knows is none reported.
      {view, _html} = on_screen(conn, "Not/A_Zone")
      render_click(view, "toggle_create")
      assert presets(view)["0 9 * * *"] == "Every day at 9:00 AM UTC"
      assert has_element?(view, ~s([data-test="schedule-zone"]), "the times shown are in UTC")

      # Singapore keeps one offset all year, eight hours ahead.
      {view, _html} = on_screen(conn, "Asia/Singapore")
      render_click(view, "toggle_create")

      assert presets(view) == %{
               "* * * * *" => "Every minute",
               "*/5 * * * *" => "Every 5 minutes",
               "*/15 * * * *" => "Every 15 minutes",
               "*/30 * * * *" => "Every 30 minutes",
               "0 * * * *" => "Every hour",
               "0 */6 * * *" => "Every 6 hours",
               "0 */12 * * *" => "Every 12 hours",
               "0 0 * * *" => "Every day at 8:00 AM",
               "0 9 * * *" => "Every day at 5:00 PM",
               "0 9 * * 1-5" => "Weekdays at 5:00 PM",
               "0 0 * * 0" => "Every Sunday at 8:00 AM",
               "0 0 1 * *" => "The 1st of every month at 8:00 AM"
             }

      assert has_element?(
               view,
               ~s([data-test="schedule-zone"]),
               "A schedule runs at the same moment everywhere; the times shown are yours."
             )

      # The words are the person's; what is sent is the preset's own cron.
      render_change(view, "change", %{"cron_preset" => "0 9 * * *"})
      assert has_element?(view, ~s([data-test="schedule-cron"] code), "0 9 * * *")

      render_submit(view, "create", %{
        "name" => "evening",
        "target" => "aqua",
        "line" => "look back at the day",
        "missed_runs" => "skip"
      })

      assert {:ok, %{cron_expression: "0 9 * * *"} = row} = schedule(ctx, %{"name" => "evening"})
      assert row_text(view, row) =~ "Every day at 5:00 PM"

      render_click(view, "toggle_create")
      render_change(view, "change", %{"cron_preset" => "custom"})

      assert render(view) =~
               "Format: minute hour day-of-month month day-of-week, read in UTC"
    end

    # C5: the person's stored zone is the last screen's they opened or
    # wrote from, which words no time of day on another.
    test "each screen words a schedule on its own clock, and a second one moves neither those words nor when it runs",
         %{conn: conn, ctx: ctx} do
      :ok = Aqua.put_reading(ctx.instance, ctx.user_id, %{"time_zone" => "Etc/UTC"})
      {phone, _html} = on_screen(conn, "Asia/Singapore")
      render_click(phone, "toggle_create")
      render_change(phone, "change", %{"cron_preset" => "0 9 * * *"})

      render_submit(phone, "create", %{
        "name" => "words",
        "target" => "aqua",
        "line" => "ten words",
        "missed_runs" => "skip"
      })

      {:ok, made} = schedule(ctx, %{"name" => "words"})
      assert row_text(phone, made) =~ "Every day at 5:00 PM"

      {laptop, _html} = on_screen(conn, "Etc/UTC")
      assert row_text(laptop, made) =~ "Every day at 9:00 AM"
      refute row_text(laptop, made) =~ "5:00 PM"

      render_click(phone, "refresh")
      assert row_text(phone, made) =~ "Every day at 5:00 PM"
      assert {:ok, now} = schedule(ctx, %{"name" => "words"})
      assert {now.cron_expression, now.next_run_at} == {"0 9 * * *", made.next_run_at}
    end

    test "a preset's words follow the zone they are read in, its clock changes, and the day it falls on there" do
      words = fn cron, now, zone ->
        PrismWeb.SchedulesLive.when_words(cron, now, fn at ->
          {:ok, local} = DateTime.shift_zone(at, zone, Tz.TimeZoneDatabase)
          local
        end)
      end

      winter = ~U[2026-01-15 12:00:00Z]
      summer = ~U[2026-07-15 12:00:00Z]

      # New York: the same cron reads an hour later once its clocks go forward.
      assert words.("0 9 * * *", winter, "America/New_York") == "Every day at 4:00 AM"
      assert words.("0 9 * * *", summer, "America/New_York") == "Every day at 5:00 AM"
      # The firing just before the change reads the old hour, the one after it the new.
      assert words.("0 9 * * *", ~U[2026-03-07 10:00:00Z], "America/New_York") ==
               "Every day at 5:00 AM"

      assert words.("0 9 * * *", ~U[2026-03-06 10:00:00Z], "America/New_York") ==
               "Every day at 4:00 AM"

      # Midnight UTC is the evening before in Los Angeles: the days named are theirs.
      assert words.("0 0 * * *", winter, "America/Los_Angeles") == "Every day at 4:00 PM"
      assert words.("0 0 * * 0", winter, "America/Los_Angeles") == "Every Saturday at 4:00 PM"

      assert words.("0 0 1 * *", winter, "America/Los_Angeles") ==
               "The last day of every month at 4:00 PM"

      # 9:00 UTC on a weekday is still that weekday in Singapore and in Auckland.
      assert words.("0 9 * * 1-5", winter, "Asia/Singapore") == "Weekdays at 5:00 PM"
      assert words.("0 9 * * 1-5", winter, "Pacific/Auckland") == "Weekdays at 10:00 PM"
      assert words.("0 0 * * 0", winter, "Asia/Singapore") == "Every Sunday at 8:00 AM"
      assert words.("0 0 1 * *", winter, "Asia/Singapore") == "The 1st of every month at 8:00 AM"

      # No zone known: UTC, said.
      assert PrismWeb.SchedulesLive.when_words("0 0 * * 0", winter, fn _ -> nil end) ==
               "Every Sunday at 12:00 AM UTC"

      # No time of day.
      assert words.("*/5 * * * *", winter, "Asia/Singapore") == "Every 5 minutes"

      # A cron of its own at one time of day reads as a preset does, its
      # minutes said; any other is no words.
      assert words.("0 7 * * *", winter, "Asia/Singapore") == "Every day at 3:00 PM"
      assert words.("0 6 * * 1-5", winter, "Etc/UTC") == "Weekdays at 6:00 AM"
      assert words.("30 22 * * 1-5", winter, "Asia/Singapore") == "Tuesday to Saturday at 6:30 AM"
      assert words.("15 8 * * 3", winter, "Etc/UTC") == "Every Wednesday at 8:15 AM"
      assert words.("0 8 * * 7", winter, "Etc/UTC") == "Every Sunday at 8:00 AM"
      assert words.("5 4 1 * *", winter, "Etc/UTC") == "The 1st of every month at 4:05 AM"
      # What it fires on, however spelled: a list of the weekdays as their range.
      assert words.("30 23 * * 1,2,3,4,5", winter, "Asia/Singapore") ==
               "Tuesday to Saturday at 7:30 AM"

      assert words.("30 23 * * 1-5", winter, "Asia/Singapore") ==
               "Tuesday to Saturday at 7:30 AM"

      assert words.("0 6 * 1-12 *", winter, "Etc/UTC") == "Every day at 6:00 AM"
      assert words.("0 9 1 * 1", winter, "Etc/UTC") == nil
      assert words.("0 9,17 * * *", winter, "Etc/UTC") == nil
      assert words.("0 24 * * *", winter, "Etc/UTC") == nil
    end

    # The third press: Monday, Wednesday and Friday at midnight UTC read
    # raw on both screens, though a range of days read in words.
    test "a schedule on a list of days reads in words on each screen, its days moved with the hour",
         %{conn: conn, ctx: ctx} do
      row = line!(ctx, "shop check", %{cron_expression: "0 0 * * 1,3,5"})

      {east, _html} = on_screen(conn, "Asia/Singapore")
      when_east = east |> element(~s(#schedule-rows [data-test="schedule-when"])) |> render()
      assert when_east =~ "Monday, Wednesday and Friday at 8:00 AM"
      refute when_east =~ "1,3,5"

      # Midnight UTC is the afternoon before in Los Angeles.
      {west, _html} = on_screen(conn, "America/Los_Angeles")
      assert row_text(west, row) =~ ~r/Tuesday, Thursday and Sunday at [45]:00 PM/
      when_west = west |> element(~s(#schedule-rows [data-test="schedule-when"])) |> render()
      refute when_west =~ "1,3,5"
      # The cron stands among the details once the row speaks it.
      assert has_element?(west, ~s([data-test="schedule-cron-expression"]), "0 0 * * 1,3,5")
    end

    test "any set of days of the week, and a few days of the month, read in words east and west of UTC" do
      words = fn cron, zone ->
        PrismWeb.SchedulesLive.when_words(cron, ~U[2026-01-15 12:00:00Z], fn at ->
          {:ok, local} = DateTime.shift_zone(at, zone, Tz.TimeZoneDatabase)
          local
        end)
      end

      # In January Singapore is UTC+8, Auckland UTC+13, Los Angeles UTC-8.
      shapes = [
        {"0 0 * * 0-6", "Every day at 8:00 AM", "Every day at 4:00 PM"},
        {"0 0 * * 1-5", "Weekdays at 8:00 AM", "Sunday to Thursday at 4:00 PM"},
        {"0 12 * * 0,6", "Weekends at 8:00 PM", "Weekends at 4:00 AM"},
        {"0 0 * * 6,0", "Weekends at 8:00 AM", "Friday and Saturday at 4:00 PM"},
        {"0 0 * * 3", "Every Wednesday at 8:00 AM", "Every Tuesday at 4:00 PM"},
        {"0 0 * * 2-6", "Tuesday to Saturday at 8:00 AM", "Weekdays at 4:00 PM"},
        {"0 0 * * 5,6,0,1", "Friday to Monday at 8:00 AM", "Thursday to Sunday at 4:00 PM"},
        {"0 0 * * 1,3,5", "Monday, Wednesday and Friday at 8:00 AM",
         "Tuesday, Thursday and Sunday at 4:00 PM"},
        {"0 0 * * 1,4", "Monday and Thursday at 8:00 AM", "Wednesday and Sunday at 4:00 PM"},
        {"0 0 1 * *", "The 1st of every month at 8:00 AM",
         "The last day of every month at 4:00 PM"},
        {"0 0 1,15 * *", "The 1st and the 15th of every month at 8:00 AM",
         "The 14th and the last day of every month at 4:00 PM"},
        {"0 0 2,12,22 * *", "The 2nd, the 12th and the 22nd of every month at 8:00 AM",
         "The 1st, the 11th and the 21st of every month at 4:00 PM"}
      ]

      for {cron, east, west} <- shapes do
        assert {cron, words.(cron, "Asia/Singapore")} == {cron, east}
        assert {cron, words.(cron, "America/Los_Angeles")} == {cron, west}
      end

      # Late enough in UTC, the days east are the next ones.
      assert words.("0 12 * * 1,3,5", "Pacific/Auckland") ==
               "Tuesday, Thursday and Saturday at 1:00 AM"

      assert words.("0 20 * * 6,0", "Asia/Singapore") == "Sunday and Monday at 4:00 AM"
      assert words.("0 20 * * 1-5", "Asia/Singapore") == "Tuesday to Saturday at 4:00 AM"

      assert words.("0 20 1,15 * *", "Asia/Singapore") ==
               "The 2nd and the 16th of every month at 4:00 AM"

      # No zone known: UTC, said.
      assert PrismWeb.SchedulesLive.when_words("0 0 * * 1,3,5", ~U[2026-01-15 12:00:00Z], fn _ ->
               nil
             end) == "Monday, Wednesday and Friday at 12:00 AM UTC"

      # What no short line says truly is shown as written: several times,
      # both kinds of day, more than three days of the month, a day of the
      # month not every month has, or one moved onto such a day.
      for cron <- [
            "0 9,17 * * 1,3,5",
            "0 9 1 * 1",
            "0 9 1,8,15,22 * *",
            "0 9 29 * *",
            "0 9 * 1-6 1,3"
          ] do
        assert {cron, words.(cron, "Etc/UTC")} == {cron, nil}
      end

      assert words.("0 20 28 * *", "Asia/Singapore") == nil
      assert words.("0 20 28 * *", "Etc/UTC") == "The 28th of every month at 8:00 PM"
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
               ~s(#schedules-page[phx-hook="LocalTimes"] #schedule-rows li time.block[data-local][datetime^="#{String.trim_trailing(next, "Z")}"])
             )

      assert shown =~ "in 59m" or shown =~ "in 1h"
      refute shown =~ ~r/title="\d{4}-/
    end

    test "a row shows its time as the form's When does, the cron once",
         %{conn: conn, ctx: ctx} do
      custom = line!(ctx, "Custom", %{cron_expression: "0 7 * * *"})
      preset = line!(ctx, "Preset", %{cron_expression: "0 * * * *"})
      {view, _html} = mount_athanor(conn, "/schedules")

      assert row_text(view, custom) |> String.split("0 7 * * *") |> length() == 2
      assert row_text(view, preset) |> String.split("0 * * * *") |> length() == 2
      assert row_text(view, preset) =~ "Every hour"
    end

    # N25: a "Set by" line cut short in its cell is whole on hover.
    test "who set a schedule can be read whole, however long", %{conn: conn, ctx: ctx} do
      agent = "family-travel-reminder-planner-for-the-school-holidays-2026"
      line!(ctx, "Packing", %{set_by: "agent:aqua", maker: agent})
      {view, _} = mount_athanor(conn, "/schedules")

      row =
        view
        |> element("[data-test=schedule-maker]", agent)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-test=schedule-maker]")

      assert not (LazyHTML.attribute(row, "class") |> hd() |> String.contains?("truncate")) or
               LazyHTML.attribute(row, "title") == ["Set by " <> agent]
    end

    test "each row names who set it and, for a line for Aqua, its room; one set for one time reads Once and stays once when edited",
         %{conn: conn, ctx: ctx} do
      mine = line!(ctx, "Mine", %{})
      planner = line!(ctx, "Planner's", %{set_by: "agent:aqua", maker: "planner"})
      workspace = workspace!(ctx, "Deploy")

      soul =
        line!(ctx, "Deploy check", %{
          set_by: "agent:aqua",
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

    # More newer ones than the page first shows.
    for n <- 1..25, do: line!(ctx, "Newer #{n}", %{})

    marked = ~s(#schedule-rows li[data-focused][data-schedule="#{id}"])

    # The row a link names is marked and stands open on its acts.
    {focused, _html} = mount_athanor(conn, "/schedules?id=#{id}")
    assert has_element?(focused, marked <> ":first-child")
    render_click(focused, "show_more")
    assert has_element?(focused, marked <> ":first-child")
    refute has_element?(focused, marked <> " ~ " <> marked)
    refute has_element?(focused, "#schedule-manage-#{id}[hidden]")

    {unfocused, _html} = mount_athanor(conn, "/schedules")
    render_click(unfocused, "show_more")
    assert has_element?(unfocused, ~s(#schedule-rows li[data-schedule="#{id}"]))
    refute has_element?(unfocused, marked)
    assert has_element?(unfocused, "#schedule-manage-#{id}[hidden]")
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
      # A run that answered with an error completed too, so the time is of
      # the last that completed.
      assert has_element?(page, "dt", "Last completed run")
      assert results(page) == "0 runs, 1 error"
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
      assert results(page) == "1 run, 3 errors"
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
    # The policy is changed in Edit alone: the form opened for the row,
    # and saved with `missed` over what the schedule holds.
    defp save_missed!(view, id, params, missed) do
      render_click(view, "edit", %{"id" => id})
      render_submit(view, "save", Map.merge(params, missed))
    end

    defp missed_error(view),
      do: view |> element(~s(#schedule-form [data-test="schedule-form-error"])) |> render()

    defp limit_refused?(view) do
      not has_element?(view, "#schedule-form-error") and
        has_element?(
          view,
          "#schedule-catch-up-refusal[role=alert]",
          "Say how many runs to catch up on, as a whole number of 1 or more."
        )
    end

    test "a schedule is made with the policy chosen, its row's Details say it, and Edit saves a change",
         %{view: view, ctx: ctx, params: params} do
      render_submit(
        view,
        "create",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "3"})
      )

      assert {:ok, %{id: id, missed_runs: "catch_up", catch_up_limit: 3}} = schedule(ctx, params)

      # The row holds no form of its own; its Details say the policy.
      refute has_element?(view, "#missed-#{id}")
      refute has_element?(view, ~s(#schedule-rows form))
      missed = ~s(#schedule-#{id} [data-test="schedule-missed"])
      assert has_element?(view, missed, "catches up on up to 3")

      # Edit opens on the policy it holds, with how many asked.
      render_click(view, "edit", %{"id" => id})
      assert has_element?(view, ~s(#schedule-form option[value="catch_up"][selected]))
      assert has_element?(view, ~s(#schedule-form input[name="catch_up_limit"][value="3"]))

      render_submit(
        view,
        "save",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "5"})
      )

      assert {:ok, %{catch_up_limit: 5}} = schedule(ctx, params)
      assert has_element?(view, missed, "catches up on up to 5")
      assert has_element?(view, "#schedule-#{id}.made")

      save_missed!(view, id, params, %{"missed_runs" => "skip"})
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = schedule(ctx, params)
      assert has_element?(view, missed, "skipped")
    end

    test "Edit saves against the schedule it opened on: a change made since is not overwritten",
         %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id} = row} = schedule(ctx, params)
      assert row.missed_runs == "skip"
      render_click(view, "edit", %{"id" => id})

      # Another caller changes the policy after the form opened.
      {:ok, _} =
        Arca.CronSchedule.update(Sanctum.Context.actor(ctx), id, %{
          missed_runs: "catch_up",
          catch_up_limit: 4
        })

      # The form as it opened, against the definition it carried then:
      # refused, the policy stands, and the form shows it as it is now.
      render_submit(view, "save", Map.merge(params, %{"missed_runs" => "skip"}))
      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 4}} = schedule(ctx, params)
      assert missed_error(view) =~ "changed"
      assert has_element?(view, ~s(#schedule-form option[value="catch_up"][selected]))

      # The form it draws again carries what it now reads, and saves.
      render_submit(view, "save", Map.merge(params, %{"missed_runs" => "skip"}))
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = schedule(ctx, params)
    end

    test "an Edit left open while another tab saves keeps what was typed, and its save is refused as changed",
         %{conn: conn, view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id, missed_runs: "skip"}} = schedule(ctx, params)

      render_click(view, "edit", %{"id" => id})
      typed = Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "2"})
      render_change(view, "change", Map.put(typed, "_target", ["catch_up_limit"]))

      # Another tab opens the same schedule's Edit and saves it.
      {other, _html} = mount_athanor(conn, "/schedules")
      render_click(other, "edit", %{"id" => id})

      render_submit(
        other,
        "save",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "5"})
      )

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 5}} = schedule(ctx, params)

      # This tab hears of it: its row says the schedule as it is now.
      row = ~s(#schedule-#{id} [data-test="schedule-missed"])

      Prima.Test.Wait.wait_until(
        fn -> view |> element(row) |> render() =~ "up to 5" end,
        2_000,
        "the row as the other tab saved it"
      )

      # The open form is one form still, each field once, holding what was
      # typed here and not what the other tab saved.
      assert has_element?(view, ~s(#schedule-form option[value="catch_up"][selected]))
      assert has_element?(view, ~s(#schedule-form input[name="catch_up_limit"][value="2"]))
      form = view |> element("#schedule-form") |> render() |> LazyHTML.from_fragment()

      for field <- ~w(name target reference function cron_preset missed_runs catch_up_limit) do
        assert form |> LazyHTML.query(~s([name="#{field}"])) |> Enum.count() == 1,
               "the open form draws #{field} other than once"
      end

      # Its save is against the schedule it opened on: refused, the other
      # tab's change stands, and the form shows the schedule as it is now.
      render_submit(view, "save", typed)
      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 5}} = schedule(ctx, params)
      assert missed_error(view) =~ "changed"
      assert has_element?(view, ~s(#schedule-form input[name="catch_up_limit"][value="5"]))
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
        save_missed!(view, id, params, %{"missed_runs" => "catch_up", "catch_up_limit" => limit})
        assert limit_refused?(view)
        assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = schedule(ctx, params)
      end
    end

    test "a cleared catch-up limit is refused, never saved as the limit it had",
         %{view: view, ctx: ctx, params: params} do
      render_submit(
        view,
        "create",
        Map.merge(params, %{"missed_runs" => "catch_up", "catch_up_limit" => "4"})
      )

      assert {:ok, %{id: id}} = schedule(ctx, params)
      save_missed!(view, id, params, %{"missed_runs" => "catch_up", "catch_up_limit" => ""})

      # Refused under the field, in its words, never in the declaration's
      # words about a field's type.
      assert limit_refused?(view)
      refute has_element?(view, "#schedule-#{id}.made")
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

      view
      |> element(~s(button[phx-click="ask_delete"][phx-value-id="#{id}"]))
      |> render_click()

      assert ask_card(view) == %{
               title: "Delete the schedule #{name}?",
               sentence: nil,
               label: "Delete"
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

    test "a schedule changed while its card was open is left as it is, and its row says so",
         %{view: view, ctx: ctx, params: params} do
      render_submit(view, "create", params)
      assert {:ok, %{id: id}} = schedule(ctx, params)

      view
      |> element(~s(button[phx-click="ask_delete"][phx-value-id="#{id}"]))
      |> render_click()

      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = Arca.CronSchedule.update(actor, id, %{name: "retimed"})
      answer_ask(view)

      assert {:ok, %{status: "active", name: "retimed"}} = Arca.CronSchedule.get(actor, id)

      assert render(view) =~
               "This schedule changed since you were asked, so nothing was deleted."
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
            set_by: "person",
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
    test "are drawn only while there are any", %{view: view} do
      refute has_element?(view, "#feeds")
      refute render(view) =~ "No feeds"
    end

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
               title: "Remove the feed btc?",
               sentence: nil,
               label: "Remove"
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
                 "quiet" => "false",
                 "permit" => %{},
                 "entry" => %{},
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
      # The saved schedule is marked where it stands, with no notice.
      assert has_element?(view, "#schedule-#{before.id}.made")
      assert :sys.get_state(view.pid).socket.assigns.flash == %{}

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

    test "a time that is no time is refused under its field and the row is unchanged",
         %{view: view, ctx: ctx, params: params} do
      before = made!(view, ctx, params)
      edit!(view, before.id)

      render_submit(view, "save", %{params | "cron_custom" => "* * *"})
      assert has_element?(view, "#schedule-cron-custom-refusal[role=alert]", "cron")
      refute has_element?(view, "#schedule-form-error")
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), before.id)
      same_but(before, now, [])
    end

    test "a line for Aqua is edited by its person, and an empty one is refused under its field",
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
      assert has_element?(view, "#schedule-line-refusal[role=alert]", "Write the line for Aqua.")
      refute has_element?(view, "#schedule-form-error")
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
      assert {:error, %Prima.Refusal{class: :invalid_argument, message: said}} =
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

  # The scheduler's runs of `ref` answered by `script`.
  defp worker!(ref, script) do
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
    configured = Application.get_env(:cyfr, :locus_runtime_workers)
    workers = Cyfr.Test.ScriptedWorker.workers(ref, configured)
    Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, workers)
    Cyfr.Test.Sandbox.stop_work_on_exit()
    start_supervised!({Cyfr.Test.ScriptedWorker, ref: ref, script: script})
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

  # How many refusals the form says.
  defp alerts(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#schedule-form [role="alert"]))
    |> Enum.count()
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
    render_change(view, "change", %{"target" => "reagent"})
    doc = view |> render() |> LazyHTML.from_fragment()

    placeholder = fn name ->
      doc
      |> LazyHTML.query(~s(#schedule-form [name="#{name}"]))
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
