# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TopbarLiveTest do
  @moduledoc """
  The topbar: the Aqua link to the person's own athanor, standing alone;
  the operator's door chip; the live indicators; and the count of files
  offered to the person, from their own topic.
  """
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  # The topbar is a nested LiveView; find it inside the page.
  defp topbar(view), do: find_live_child(view, "topbar")

  # The indicators the bar has been told to reload but has not reloaded yet.
  defp pending(bar), do: :sys.get_state(bar.pid).socket.assigns.refresh_pending

  # The indicators marked once the bar has handled `events`, read before
  # anything else reaches it. The bar is held while the events and the read
  # queue behind one another, so the refresh timer the first event arms
  # cannot fire between them however slowly this process is scheduled.
  defp pending_after(bar, events) do
    ref = make_ref()
    true = :erlang.suspend_process(bar.pid)
    for event <- events, do: send(bar.pid, event)
    # What `:sys.get_state/1` sends, queued here behind the events.
    send(bar.pid, {:system, {self(), ref}, :get_state})
    true = :erlang.resume_process(bar.pid)
    assert_receive {^ref, {:ok, state}}, 30_000
    state.socket.assigns.refresh_pending
  end

  test "the Aqua link stands alone: it opens the person's own Aqua, and no athanor list opens",
       %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)

    assert has_element?(bar, ~s(#aqua-link[href="/a/@#{seated_athanor().slug}/aqua"]), "Aqua")
    # The assistant's name reads as it is written: no style upper-cases it.
    refute has_element?(bar, ~s(#aqua-link[class~="uppercase"]))
    refute has_element?(bar, ~s([phx-value-name="athanors"]))
  end

  test "each counter of the bar has one accessible name, which says what it counts", %{
    conn: conn
  } do
    # The platform administrator starts in dev, where the counters show.
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("")
    bar = topbar(view)

    # The counts move as the page itself is served; the words do not.
    for {name, title, words} <- [
          {"rate", "Requests in your athanor in the last hour: ", ~r/\d+ requests\/h/},
          {"executions", "Executions running now: ", ~r/\d+ running/},
          {"activity", "Requests in flight now: ", ~r/\d+ in flight/},
          {"health", "CYFR's version and the health of its services", nil},
          {"user", "Your account", nil}
        ] do
      [label] = attribute(bar, name, "aria-label")
      assert String.starts_with?(label, title), name
      assert attribute(bar, name, "title") == [label], name

      # The name is said once: no second, hidden copy of it in the button.
      refute has_element?(bar, ~s(button[phx-value-name="#{name}"] .sr-only)), name
      if words, do: assert(has_element?(bar, ~s(button[phx-value-name="#{name}"]), words), name)
    end

    # Every counter of the bar carries a name.
    html = bar |> element("#live-indicators") |> render()
    tags = Regex.scan(~r/<button[^>]*phx-value-name="[^"]+"[^>]*>/, html)
    assert tags != []
    assert Enum.all?(tags, fn [tag] -> tag =~ ~s(aria-label=") end)
  end

  test "Upcoming schedules lists what will run, and no paused schedule", %{conn: conn} do
    # The platform administrator starts in dev, where the indicators show.
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    conn = log_in_user(conn, ops)

    actor =
      Sanctum.Context.actor(%{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: ops.user_id
      })

    for {name, ahead} <- [{"runs-soon", 3_600}, {"paused-sooner", 600}] do
      {:ok, _} =
        Arca.CronSchedule.create(actor, %{
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          name: name,
          cron_expression: "0 * * * *",
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          input: "{}",
          next_run_at: DateTime.add(DateTime.utc_now(), ahead, :second),
          cap: 0
        })
    end

    {:ok, paused} = Arca.CronSchedule.get_by_id_or_name(actor, "paused-sooner")
    {:ok, _} = Arca.CronSchedule.update(actor, paused.id, %{status: "paused"})

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    bar |> element(~s(button[phx-value-name="schedules"])) |> render_click()

    assert has_element?(bar, "h4", "Upcoming schedules")
    html = render(bar)
    assert html =~ "runs-soon"
    refute html =~ "paused-sooner"
  end

  test "the next schedule is the soonest of all, however many and however old", %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    conn = log_in_user(conn, ops)

    actor =
      Sanctum.Context.actor(%{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: ops.user_id
      })

    # The first made runs soonest; the 25 made after it are a page of
    # newer ones that run later.
    for {name, ahead} <- [{"soonest", 600} | for(i <- 1..25, do: {"later-#{i}", 86_400})] do
      {:ok, _} =
        Arca.CronSchedule.create(actor, %{
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          name: name,
          cron_expression: "0 * * * *",
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          input: "{}",
          next_run_at: DateTime.add(DateTime.utc_now(), ahead, :second),
          cap: 0
        })
    end

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)

    assert attribute(bar, "schedules", "title") == ["Next schedule: soonest"]
  end

  test "an indicator whose list could not be read says so, never that nothing runs",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("")
    bar = topbar(view)

    actor =
      Sanctum.Context.actor(%{
        Sanctum.TestContext.local()
        | athanor_id: seated_athanor().id,
          user_id: ops.user_id
      })

    tables = ~w(executions cron_schedules call_logs)

    {_html, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        for table <- tables,
            do: Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")

        try do
          send(bar.pid, Cyfr.Bus.Execution.new(actor, :started))
          send(bar.pid, Cyfr.Bus.ScheduleRun.new(actor, :fired))
          send(bar.pid, :do_refresh)
          :sys.get_state(bar.pid)
        after
          for table <- tables,
              do: Arca.Repo.query!("ALTER TABLE #{table}_unavailable RENAME TO #{table}")
        end
      end)

    for name <- ~w(executions activity schedules) do
      [label] = attribute(bar, name, "aria-label")
      assert label =~ "could not be read", name
    end

    bar |> element(~s(button[phx-value-name="executions"])) |> render_click()
    refute render(bar) =~ "No executions running."
    bar |> element(~s(button[phx-value-name="activity"])) |> render_click()
    refute render(bar) =~ "No requests in flight."
  end

  test "the next schedule follows the store's announcement: one deleted is named no more",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    conn = log_in_user(conn, ops)

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | athanor_id: seated_athanor().id,
        user_id: ops.user_id
    }

    {:ok, %{schedule_id: id}} =
      Opus.Schedules.Provider.handle("schedule", ctx, %{
        "action" => "create",
        "name" => "morning",
        "reference" => "agent:local.aqua",
        "input" => %{"line" => "hello"},
        "cron_expression" => "0 5 * * *"
      })

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    assert attribute(bar, "schedules", "title") == ["Next schedule: morning"]

    {:ok, _} =
      Opus.Schedules.Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})

    wait_until(
      fn -> attribute(bar, "schedules", "title") != ["Next schedule: morning"] end,
      5_000,
      "the deleted schedule named no more"
    )
  end

  test "a list the bar keeps at its limit is counted as that many or more", %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("")
    bar = topbar(view)

    actor = %Prima.Actor{
      Prima.Actor.system(Arca.Test.SuiteBoot.instance())
      | athanor_id: seated_athanor().id,
        scope: :athanor
    }

    started = fn n ->
      for i <- 1..n do
        send(
          bar.pid,
          Cyfr.Bus.Build.new(actor, :started, %{build_id: "bld_#{n}_#{i}", reference: "r#{i}"})
        )
      end

      :sys.get_state(bar.pid)
    end

    # Under the limit: the count as it is.
    started.(2)
    assert attribute(bar, "builds", "aria-label") == ["Builds in flight: 2"]
    assert has_element?(bar, ~s(button[phx-value-name="builds"]), "2")

    # At the limit the bar keeps (five), and past it: that many or more.
    started.(6)
    assert attribute(bar, "builds", "aria-label") == ["Builds in flight: 5 or more"]
    assert has_element?(bar, ~s(button[phx-value-name="builds"]), "5 or more")
  end

  # The attribute `attr` of the bar's button `name`, as a browser reads it.
  defp attribute(bar, name, attr) do
    bar
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(button[phx-value-name="#{name}"]))
    |> LazyHTML.attribute(attr)
  end

  test "the bar names the person as people are named, never by their id", %{conn: conn} do
    # No name, no email and no name at cyfr.run yet.
    unnamed = test_user(email: nil)
    {view, _html} = conn |> log_in_user(unnamed, claim: false) |> mount_athanor("")
    bar = topbar(view)

    assert has_element?(bar, ~s(button[phx-value-name="user"]), "someone")
    refute render(bar) =~ unnamed.user_id

    named = test_user(name: "Mira Ito")
    {view, _html} = build_conn() |> log_in_user(named) |> mount_athanor("")

    assert has_element?(topbar(view), ~s(button[phx-value-name="user"]), "Mira Ito")
  end

  test "a request read that fails keeps the chip: it says the requests could not be read",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    conn = log_in_user(conn, ops)
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    identifier = "per_" <> Prima.Digest.sha256_hex("unread-#{ops.namespace}")

    {:ok, :created, _} =
      Sanctum.Door.Store.request(instance, "identifier", identifier, ops.user_id)

    Sanctum.Notify.allowlist_request(instance, identifier)
    :sys.get_state(bar.pid)
    assert render(bar) =~ "1 request"

    Arca.Repo.query!("ALTER TABLE server_allowlist RENAME TO server_allowlist_unavailable")
    Sanctum.Notify.allowlist_request(instance, identifier)
    :sys.get_state(bar.pid)
    html = render(bar)
    Arca.Repo.query!("ALTER TABLE server_allowlist_unavailable RENAME TO server_allowlist")

    assert has_element?(bar, "#door-requests")
    assert html =~ "Requests could not be read"
  end

  test "an operator sees how many wait at the door; the chip follows the door", %{conn: conn} do
    ops = test_user()
    conn = log_in_user(conn, ops)
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    refute has_element?(bar, "#door-requests")

    identifier = "per_" <> Prima.Digest.sha256_hex("carol-#{ops.namespace}")

    {:ok, :created, _} =
      Sanctum.Door.Store.request(
        Arca.Test.SuiteBoot.instance(),
        "identifier",
        identifier,
        ops.user_id
      )

    Sanctum.Notify.allowlist_request(Arca.Test.SuiteBoot.instance(), identifier)
    :sys.get_state(bar.pid)
    assert render(bar) =~ "1 request"

    [%{id: id}] = elem({:ok, _} = Sanctum.Door.Store.requests(Arca.Test.SuiteBoot.instance()), 1)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: ops.user_id,
        athanor_id: seated_athanor().id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        platform_admin: true,
        via: :screen
      )

    assert {:ok, _} =
             Sanctum.Gate.call_external("door", ctx, %{
               "action" => "resolve",
               "id" => id,
               "decision" => "reject"
             })

    :sys.get_state(bar.pid)
    refute has_element?(bar, "#door-requests")
  end

  test "a burst of telemetry costs one round of reads, not one per event", %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)

    # Whatever the mount set off has drained, so no refresh is already due
    # when the burst lands.
    wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the mount's refresh to drain")

    # Coalesce bursts of telemetry into one reload.
    actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), seated_athanor().id)
    burst = for _ <- 1..10, do: Cyfr.Bus.Request.new(actor, :logged)

    # All ten have been seen and none has been served — that is the whole
    # claim. The two indicators a request invalidates are marked once.
    assert pending_after(bar, burst) == MapSet.new([:requests, :log_stats])

    # One timer drains the set, and only `:do_refresh` empties it.
    wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the coalesced refresh to drain")

    # And the window re-arms: a burst after a drain is coalesced too, rather
    # than the bar going unthrottled or silent for the rest of the session.
    burst = for _ <- 1..5, do: Cyfr.Bus.Execution.new(actor, :started)
    assert pending_after(bar, burst) == MapSet.new([:executions])

    wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the second burst to drain")
  end

  test "the apps run recently are counted and listed as apps", %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("")
    bar = topbar(view)
    actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), seated_athanor().id)

    send(
      bar.pid,
      Cyfr.Bus.Tinctures.new(actor, :invoke_started, %{
        request_id: "req_app_1",
        tincture_ref: "t:local.maps"
      })
    )

    :sys.get_state(bar.pid)
    assert attribute(bar, "tinctures", "aria-label") == ["Tinctures run recently: 1"]
    render_click(bar, "toggle_popover", %{"name" => "tinctures"})
    html = render(bar)
    assert html =~ "Recent tincture calls"
    refute html =~ "Recent tincture invokes"
    # The row names the app as a person does, never by its reference.
    assert html =~ ~r/<span[^>]*>\s*maps\s*<\/span>/
    refute html =~ "t:local.maps"
  end

  test "Escape closes the account popover, so a later click cannot land on Sign out",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("")
    bar = topbar(view)

    bar |> element("#topbar-user") |> render_click()
    assert has_element?(bar, "[data-topbar-menu]", "Sign out")

    # The browser sends it on Escape alone (phx-key), which the test's
    # client does not filter.
    assert has_element?(bar, ~s([data-topbar-menu][phx-key="Escape"]))

    bar |> element("[data-topbar-menu]") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(bar, "[data-topbar-menu]")
  end

  test "the menu and Search wear different icons, and the shortcut is named for each keyboard",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("")
    bar = topbar(view)

    menu = bar |> element("#open-drawer svg path") |> render()
    search = bar |> element("#open-palette svg path") |> render()
    assert menu != search

    title =
      bar
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#open-palette")
      |> LazyHTML.attribute("title")

    assert title == ["Search (Ctrl+Shift+K, or ⌘⇧K on a Mac)"]
  end

  test "Escape on a popover gives the focus back to the button that opened it", %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("")
    bar = topbar(view)
    bar |> element("#topbar-user") |> render_click()

    [keydown] =
      bar
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-topbar-menu]")
      |> LazyHTML.attribute("phx-window-keydown")

    assert [["push", %{"event" => "close_popover"}], ["focus", %{"to" => "#topbar-user"}]] =
             Jason.decode!(keydown)
  end

  # Walk 20, H D5: the press away closed the menu and the button's own press
  # then opened it again, since the button stood outside what counts as away.
  test "a second press on a menu's button closes it, the button being no press away from it",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("")
    bar = topbar(view)
    refute has_element?(bar, "[phx-click-away]")

    bar |> element("#topbar-user") |> render_click()
    assert has_element?(bar, ~s(#topbar-user[aria-expanded="true"]))
    assert has_element?(bar, ~s([phx-click-away="close_popover"] #topbar-user))
    assert has_element?(bar, ~s([phx-click-away="close_popover"] [data-topbar-menu]), "Sign out")
    refute has_element?(bar, "[data-topbar-menu][phx-click-away]")

    bar |> element("#topbar-user") |> render_click()
    refute has_element?(bar, "[data-topbar-menu]")
  end

  # Walk 20, D3: the menu opened with the focus left behind it.
  test "the menu is a sheet the browser shows modal, closed until its button opens it",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings")

    assert has_element?(
             view,
             ~s|dialog#drawer[phx-hook="Sheet"][data-closed][data-cancel]:not([open])|
           )

    assert has_element?(view, ~s(#drawer [phx-hook="Phoenix.FocusWrap"] [data-sheet] a))

    js = fn view, selector, name ->
      [js] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(selector)
        |> LazyHTML.attribute(name)

      Jason.decode!(js)
    end

    assert [["dispatch", %{"event" => "cyfr:open-sheet", "to" => "#drawer"}]] =
             js.(topbar(view), "#open-drawer", "phx-click")

    for {selector, name} <- [
          {"#drawer", "data-cancel"},
          {~s(#drawer [aria-label="Close menu"]), "phx-click"}
        ] do
      assert [["dispatch", %{"event" => "cyfr:close-sheet", "to" => "#drawer"}]] =
               js.(view, selector, name)
    end
  end

  test "the dev desktop keeps its Open menu at every width", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    assert has_element?(bar, "#live-indicators")

    [class] =
      bar
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#open-drawer")
      |> LazyHTML.attribute("class")

    refute class =~ "hidden"
  end

  test "the drawer's Search row names the shortcut for each keyboard, and a row opens the person's threads",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings")
    doc = view |> render() |> LazyHTML.from_fragment()

    search = doc |> LazyHTML.query("#drawer-search")

    assert search |> LazyHTML.query("[class*=\"html[data-mac]_&]:hidden\"]") |> LazyHTML.text() ==
             "Ctrl+Shift+K"

    assert search |> LazyHTML.query("[class*=\"html[data-mac]_&]:inline\"]") |> LazyHTML.text() ==
             "⌘⇧K"

    [threads] = doc |> LazyHTML.query("#drawer-threads") |> Enum.to_list()
    assert LazyHTML.text(threads) =~ "Your threads"

    assert [_hide | pushes] =
             threads |> LazyHTML.attribute("phx-click") |> hd() |> Jason.decode!()

    assert [
             ["push", %{"event" => "open", "target" => "#aqua-panel-root"}],
             ["push", %{"event" => "back", "target" => "#aqua-panel-root"}]
           ] = Enum.filter(pushes, &match?(["push", _], &1))
  end

  test "a tincture's request in flight is badged as a tincture's", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the mount's refresh to drain")
    render_click(bar, "toggle_popover", %{"name" => "activity"})

    athanor_id = seated_athanor().id

    # A frame's call: the person's interactive context, through the frame's
    # door.
    ctx = %{
      Sanctum.TestContext.local(:prism)
      | athanor_id: athanor_id,
        via: :frame,
        request_id: Prima.UUID7.request_id()
    }

    call =
      Prima.Decision.new(
        call_id: Prima.UUID7.generate_id("call"),
        request_id: ctx.request_id,
        user_id: ctx.user_id,
        athanor_id: athanor_id,
        plane: :external,
        tool: "tincture",
        action: "invoke",
        inserted_at: DateTime.utc_now(),
        admission: :admitted
      )

    :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})

    send(
      bar.pid,
      Cyfr.Bus.Request.new(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
        :logged
      )
    )

    wait_until(
      fn -> render(bar) =~ "In-flight requests (1)" end,
      5_000,
      "the app's request to show in flight"
    )

    html = render(bar)
    assert html =~ ~r/<span[^>]*>\s*Tincture\s*<\/span>/
    refute html =~ ~r/>\s*App\s*</
  end

  test "a request in flight is badged by the door its row names, never guessed from its tool",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the mount's refresh to drain")
    render_click(bar, "toggle_popover", %{"name" => "activity"})

    athanor_id = seated_athanor().id

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | athanor_id: athanor_id,
        request_id: Prima.UUID7.request_id()
    }

    # A run started from the console: its tool is execution, its door the
    # console's.
    call =
      Prima.Decision.new(
        call_id: Prima.UUID7.generate_id("call"),
        request_id: ctx.request_id,
        user_id: ctx.user_id,
        athanor_id: athanor_id,
        plane: :external,
        tool: "execution",
        action: "run",
        inserted_at: DateTime.utc_now(),
        admission: :admitted
      )

    :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})

    send(
      bar.pid,
      Cyfr.Bus.Request.new(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
        :logged
      )
    )

    wait_until(
      fn -> render(bar) =~ "In-flight requests (1)" end,
      5_000,
      "the console's request to show in flight"
    )

    html = render(bar)

    assert html =~
             ~r/<span[^>]*>\s*Console\s*<\/span>\s*<span[^>]*>\s*execution \/ run\s*<\/span>/

    refute html =~ ~r/<span[^>]*>\s*MCP\s*<\/span>/
  end

  test "a hand's run of a turn shows running on the executions stream; a thread's post reads " <>
         "nothing",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

    {view, _html} = mount_athanor(conn, "")
    bar = topbar(view)
    wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the mount's refresh to drain")
    assert has_element?(bar, ~s(button[phx-value-name="executions"]), "0 running")

    ctx = %{Sanctum.TestContext.local(:prism) | athanor_id: seated_athanor().id}
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "hello"},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    # A thread's post is no execution: the bar hears nothing of it.
    true = :erlang.suspend_process(bar.pid)
    :ok = Aqua.ThreadList.changed(ctx, thread.id)
    ref = make_ref()
    send(bar.pid, {:system, {self(), ref}, :get_state})
    true = :erlang.resume_process(bar.pid)
    assert_receive {^ref, {:ok, state}}, 30_000
    assert state.socket.assigns.refresh_pending == MapSet.new()

    # The hand the turn runs is a root of its own, which names its turn and
    # is told on the executions stream as every run is.
    {:ok, %{execution: run}} =
      Arca.Execution.admit(
        Arca.Test.SuiteBoot.instance(),
        %{
          id: "exec_topbar_#{System.unique_integer([:positive])}",
          reference: "r:local.topbar-hand:0.1.0",
          function: "api#run",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          turn_id: turn.id,
          origin: :interactive
        },
        reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
      )

    :ok =
      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.executions(actor),
        Cyfr.Bus.Execution.new(actor, :started)
      )

    wait_until(
      fn -> has_element?(bar, ~s(button[phx-value-name="executions"]), "1 running") end,
      5_000,
      "the turn's hand to show running"
    )

    {1, _, _, []} =
      Arca.Execution.mark_failed_if_running(
        Arca.Test.SuiteBoot.instance(),
        run.id,
        %{error_message: "ended"},
        Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id)
      )

    :ok =
      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.executions(actor),
        Cyfr.Bus.Execution.new(actor, :failed)
      )

    wait_until(
      fn -> has_element?(bar, ~s(button[phx-value-name="executions"]), "0 running") end,
      5_000,
      "the hand's end to leave nothing running"
    )
  end

  for {who, kind} <- [{"feed", "feed"}, {"schedule", "schedule"}] do
    test "a #{who}'s fire shows its request in flight", %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)

      # The live indicators are dev's; a person lands in lite unless they
      # chose dev.
      {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

      {:ok, _} =
        Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "dev"})

      {view, _html} = mount_athanor(conn, "")
      bar = topbar(view)
      wait_until(fn -> Enum.empty?(pending(bar)) end, 2_000, "the mount's refresh to drain")
      render_click(bar, "toggle_popover", %{"name" => "activity"})
      assert render(bar) =~ "In-flight requests (0)"

      athanor_id = seated_athanor().id

      ctx = %{
        Sanctum.TestContext.local(:schedule)
        | athanor_id: athanor_id,
          request_id: Prima.UUID7.request_id()
      }

      fire =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: ctx.request_id,
          user_id: ctx.user_id,
          athanor_id: athanor_id,
          plane: :external,
          tool: "schedule",
          action: "fire",
          inserted_at: DateTime.utc_now(),
          admission: :admitted
        )

      :ok = Sanctum.Decisions.open(ctx, fire, %{input: %{}})
      assert render(bar) =~ "In-flight requests (0)"

      :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: athanor_id,
        schedule_id: "sch_or_feed_1",
        kind: unquote(kind),
        occurrence_id: "occ_1",
        execution_id: "exec_1"
      })

      wait_until(
        fn -> render(bar) =~ "In-flight requests (1)" end,
        5_000,
        "the fire's request to show in flight"
      )
    end
  end

  test "a badge counts the offers waiting for the person, on each of their browsers, as they " <>
         "come and go",
       %{conn: conn} do
    rita = test_user(name: "Rita")
    conn = log_in_user(conn, rita)
    home = seated_athanor()
    # A second browser of the same person: a session of its own.
    other = log_in_user(Phoenix.ConnTest.build_conn(), rita)

    sam = test_user(name: "Sam")
    sams = Sanctum.Test.People.athanor!(sam.user_id)
    together!(sam, rita)

    sam_ctx = session(sam.user_id, sams.id)
    :ok = Arca.ensure_roots(Sanctum.Context.actor(sam_ctx))

    for name <- ~w(a.txt b.txt c.txt),
        do: :ok = Arca.put(Sanctum.Context.actor(sam_ctx), ["data", name], name)

    offer = fn paths ->
      {:ok, %{offer_id: offer_id}} =
        Sanctum.Gate.call_external("file", sam_ctx, %{
          "action" => "offer",
          "paths" => paths,
          "to" => rita.user_id
        })

      offer_id
    end

    bars =
      for browser <- [conn, other] do
        {view, _html} = mount_athanor(browser, "/settings", home)
        topbar(view)
      end

    for bar <- bars, do: refute(has_element?(bar, "#file-offers"))

    # One offer of two files is one offer, heard by every browser.
    first = offer.(["data/a.txt", "data/b.txt"])

    for bar <- bars do
      :sys.get_state(bar.pid)
      assert has_element?(bar, "#file-offers", "1 offer")
    end

    _second = offer.(["data/c.txt"])

    for bar <- bars do
      :sys.get_state(bar.pid)
      assert has_element?(bar, "#file-offers", "2 offers")
    end

    # Declined, it waits no longer; the other still does.
    assert {:ok, %{status: "declined"}} =
             Sanctum.Gate.call_external("file", session(rita.user_id, home.id), %{
               "action" => "decline",
               "offer_id" => first
             })

    for bar <- bars do
      :sys.get_state(bar.pid)
      assert has_element?(bar, "#file-offers", "1 offer")
      refute has_element?(bar, "#file-offers", "2 offers")
    end
  end

  test "an offer past its expiry counts for nothing before the sweep removes it", %{conn: conn} do
    rita = test_user(name: "Rita")
    conn = log_in_user(conn, rita)
    home = seated_athanor()

    sam = test_user(name: "Sam")
    sams = Sanctum.Test.People.athanor!(sam.user_id)
    together!(sam, rita)

    sam_ctx = session(sam.user_id, sams.id)
    :ok = Arca.ensure_roots(Sanctum.Context.actor(sam_ctx))

    for name <- ~w(a.txt b.txt),
        do: :ok = Arca.put(Sanctum.Context.actor(sam_ctx), ["data", name], name)

    offer = fn path ->
      {:ok, %{offer_id: offer_id}} =
        Sanctum.Gate.call_external("file", sam_ctx, %{
          "action" => "offer",
          "paths" => [path],
          "to" => rita.user_id
        })

      offer_id
    end

    # Still `offered`, its expiry passed, and no sweep has run.
    expired = offer.("data/a.txt")

    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.FileOffer, where: o.offer_id == ^expired),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {view, _html} = mount_athanor(conn, "/settings", home)
    bar = topbar(view)
    :sys.get_state(bar.pid)
    refute has_element?(bar, "#file-offers")

    # A live offer beside it is counted alone.
    _live = offer.("data/b.txt")
    :sys.get_state(bar.pid)
    assert has_element?(bar, "#file-offers", "1 offer")
    refute has_element?(bar, "#file-offers", "2 offers")
  end

  test "a count shows while a confirmation, a reagent's question or a frame's request waits for " <>
         "the person, hides at none, and its press brings back what the page's layers put away",
       %{conn: conn} do
    Cyfr.Test.QuestionFixtures.isolate!()
    rita = test_user(name: "Rita")
    conn = log_in_user(conn, rita)
    home = seated_athanor()
    ctx = session(rita.user_id, home.id)

    {view, _html} = mount_athanor(conn, "/settings", home)
    bar = topbar(view)
    waiting = fn count -> render(bar) =~ ~r/#{count} waiting\s*</ end

    :sys.get_state(bar.pid)
    refute has_element?(bar, "#answers-waiting")

    # A credential another browser of Rita's asks for: a confirmation.
    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: home.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other, "vault.create", %{
               "name" => "counted-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "x"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    wait_until(fn -> waiting.(1) end, 5_000, "the confirmation counted")

    # A reagent's question to Rita.
    reagent = Cyfr.Test.QuestionFixtures.reagent!(ctx)
    {run, _ref} = Cyfr.Test.QuestionFixtures.open!(ctx, reagent)
    wait_until(fn -> waiting.(2) end, 5_000, "the question counted")

    # A frame's request of Rita, held by this process as a shell holds it.
    request = "req-#{System.unique_integer([:positive])}"
    :ok = Cyfr.Requests.open(ctx, request, "vault.list")
    wait_until(fn -> waiting.(3) end, 5_000, "the request counted")

    # Its press is the page's own: every system layer on it hears it.
    assert bar |> element("#answers-waiting") |> render() =~ "cyfr:bring-back"

    :ok = Cyfr.Requests.decide(ctx.instance, request, :resolved)
    wait_until(fn -> waiting.(2) end, 5_000, "the request decided")

    _closed = Cyfr.Test.QuestionFixtures.end!(ctx, run, :withdrawn)
    wait_until(fn -> waiting.(1) end, 5_000, "the question withdrawn")

    {:ok, _cancelled} =
      PrismWeb.Ops.call_tool(other, "confirmation.cancel", %{
        "ref" => Prima.Confirmation.ref(id)
      })

    wait_until(
      fn -> not has_element?(bar, "#answers-waiting") end,
      5_000,
      "the count hidden at none"
    )
  end

  test "the count's press reads it again: a confirmation that expired untold leaves it",
       %{conn: conn} do
    rita = test_user(name: "Rita")
    conn = log_in_user(conn, rita)
    home = seated_athanor()
    ctx = session(rita.user_id, home.id)

    {view, _html} = mount_athanor(conn, "/settings", home)
    bar = topbar(view)

    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: home.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other, "vault.create", %{
               "name" => "expiring-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "x"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    wait_until(fn -> has_element?(bar, "#answers-waiting", "1 waiting") end, 5_000, "counted")

    # It expires, and nothing tells the bar: its asker never repeats.
    ref = Prima.Confirmation.ref(id)

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^ref),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    :sys.get_state(bar.pid)
    assert has_element?(bar, "#answers-waiting", "1 waiting")

    bar |> element("#answers-waiting") |> render_click()
    refute has_element?(bar, "#answers-waiting")
  end

  # A confirmation the person proved waits for its asker alone: a command
  # line that exited never repeats it. Nothing of it waits for the
  # person, so the count drops it, and its press has nothing to open.
  test "a confirmation the person confirmed leaves the count, though its asker never repeats",
       %{conn: conn} do
    rita = test_user(name: "Rita")
    conn = log_in_user(conn, rita)
    home = seated_athanor()
    ctx = session(rita.user_id, home.id)

    {view, _html} = mount_athanor(conn, "/settings", home)
    bar = topbar(view)

    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: home.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other, "vault.create", %{
               "name" => "proven-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "x"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    wait_until(fn -> has_element?(bar, "#answers-waiting", "1 waiting") end, 5_000, "counted")

    Sanctum.TestContext.prove!(ctx, id)

    wait_until(
      fn -> render(bar) && not has_element?(bar, "#answers-waiting") end,
      5_000,
      "the confirmed record left the count"
    )

    # Read again, as the press reads it: still none.
    render_hook(bar, "count_answers", %{})
    refute has_element?(bar, "#answers-waiting")
  end

  # A shared thread seating `from` and `to`, where an offer between them
  # may be made.
  defp together!(from, to) do
    {:ok, thread} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        from.user_id,
        "Plans #{from.namespace}"
      )

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), from.user_id, thread.id,
        user_id: to.user_id
      )

    thread
  end

  defp session(user_id, athanor_id) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user_id,
      athanor_id: athanor_id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end
end
