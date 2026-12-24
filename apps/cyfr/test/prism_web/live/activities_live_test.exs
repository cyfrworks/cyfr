# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ActivitiesLiveTest do
  @moduledoc """
  The activities log and its filters.

  Checks that filter changes update the query string and preserve
  the LiveView session, that the rows are the athanor's admission
  decisions, and that a row is keyed by the request its call belongs to
  and expands into that request's correlation, read in the seated
  athanor alone.
  """
  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  setup %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "/activities")
    {:ok, view: view, conn: conn}
  end

  test "the source and admission filters patch instead of crashing", %{view: view} do
    html = render_change(view, "filter", %{"source" => "mcp", "admission" => ""})
    assert is_binary(html)
    assert settled_render(view) =~ "Activities"

    render_change(view, "filter", %{"source" => "", "admission" => "refused"})
    render_change(view, "filter", %{"source" => "tincture", "admission" => "admitted"})
    render_change(view, "filter", %{"source" => "", "admission" => "not_an_admission"})

    assert settled_render(view) =~ "Activities"
  end

  test "the time filter patches instead of crashing", %{view: view} do
    for window <- ["1h", "24h", "7d", ""] do
      render_change(view, "time_filter", %{"time" => window})

      assert settled_render(view) =~ "Activities",
             "the #{inspect(window)} window crashed the view"
    end
  end

  test "a filtered path is a real query string", %{view: view} do
    # The proof the crash is gone AND that the URL is well-formed: the patch
    # must carry `source=mcp`, not an inspected keyword list.
    render_change(view, "filter", %{"source" => "mcp", "admission" => "refused"})

    path = assert_patch(view)
    assert path =~ "/activities?"

    assert URI.decode_query(URI.parse(path).query) == %{
             "source" => "mcp",
             "admission" => "refused"
           }

    settled_render(view)
  end

  test "clearing every filter patches back to the bare path", %{view: view} do
    render_change(view, "filter", %{"source" => "mcp", "admission" => ""})
    assert_patch(view)

    render_change(view, "filter", %{"source" => "", "admission" => ""})
    path = assert_patch(view)

    refute path =~ "?"
    settled_render(view)
  end

  test "a row is keyed by its request, and expanding it correlates that request",
       %{conn: conn} do
    ctx = athanor_context()

    # One recorded call under a request, and an execution the same request
    # started.
    decision = decision(ctx, tool: "execution", action: "run")
    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{"reference" => "probe-input"}})
    _lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)

    {view, _html} = mount_athanor(conn, "/activities")

    row = ~s(tr[phx-value-id="#{ctx.request_id}"])
    assert has_element?(view, row)
    refute has_element?(view, ~s(tr[phx-value-id="#{decision.call_id}"]))

    # The row is the decision: its operation, who asked and admission, and
    # no completion yet.
    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"]), "execution.run")

    assert has_element?(
             view,
             ~s(tr[data-call-id="#{decision.call_id}"] [data-test="activity-source"]),
             "Your screens"
           )

    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"]), "admitted")
    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"]), "unknown")

    # The fan-out count is the request's: the execution it started.
    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"] span.font-mono), "1")

    view |> element(row) |> render_click()
    html = settled_render(view)

    # The expansion is the request's: its decision, the execution it
    # started, and the call's input from its call row.
    assert html =~ "Decisions (1)"
    assert html =~ "Executions (1)"
    assert has_element?(view, "section", "r:local.lineage-fixture:0.1.0")
    assert html =~ "probe-input"
  end

  test "a call whose header was a literal is drawn with the reference beside it and in the literal's " <>
         "place how long it was",
       %{conn: conn} do
    ctx = athanor_context()
    secret = "sk-drawn-canary-0123456789"

    assert {:error, _refused} =
             Sanctum.Gate.call_external("connections", ctx, %{
               "action" => "create",
               "name" => "hub",
               "config" => %{
                 "url" => "https://127.0.0.1:9/mcp",
                 "headers" => %{"X-Key" => secret, "X-Hub" => "vault:hub-entry"}
               }
             })

    {view, _html} = mount_athanor(conn, "/activities")
    view |> element(~s(tr[phx-value-id="#{ctx.request_id}"])) |> render_click()
    html = settled_render(view)

    assert html =~ "connections.create"
    assert html =~ "vault:hub-entry"
    said = "CYFR does not keep what was sent here: #{byte_size(secret)} bytes."
    assert html =~ "X-Key&quot;: &quot;#{said}&quot;"
    refute html =~ "not_kept_bytes"
    refute html =~ secret
  end

  test "a call of a tool there is not is drawn by its name, and says its arguments are not kept",
       %{conn: conn} do
    ctx = athanor_context()
    secret = "sk-undrawn-canary-0123456789"
    args = %{"action" => "create", "headers" => %{"X-Key" => secret}}
    assert {:error, _refused} = Sanctum.Gate.call_external("connection", ctx, args)

    {view, _html} = mount_athanor(conn, "/activities")
    view |> element(~s(tr[phx-value-id="#{ctx.request_id}"])) |> render_click()
    html = settled_render(view)

    assert html =~ "connection.create"
    sent = byte_size(Jason.encode!(args))

    assert view
           |> element(~s([data-test="call-input"]))
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.text() ==
             "CYFR does not keep what was sent here: #{sent} bytes."

    refute html =~ secret
  end

  # A reagent's call carries its lineage beside the mark, and what a tool
  # was truly sent is drawn as it was.
  test "an input is drawn with words wherever the log keeps no value, and there alone" do
    said = fn input -> PrismWeb.DisplayHelpers.format_input(Jason.encode!(input)) end

    assert said.(%{"not_kept_bytes" => 9, "thread_id" => "thr_1"}) |> Jason.decode!() ==
             %{
               "not kept" => "CYFR does not keep what was sent here: 9 bytes.",
               "thread_id" => "thr_1"
             }

    assert said.(%{"files" => [%{"data" => %{"not_kept_bytes" => 1}}]}) |> Jason.decode!() ==
             %{"files" => [%{"data" => "CYFR does not keep what was sent here: 1 byte."}]}

    assert said.(%{"image" => %{"size" => 12}}) |> Jason.decode!() == %{
             "image" => %{"size" => 12}
           }

    assert PrismWeb.DisplayHelpers.format_input("no JSON") == "no JSON"
  end

  test "the expansion shows the request's policy rows and executions, never another athanor's",
       %{conn: conn} do
    ctx = athanor_context()
    decision = decision(ctx, tool: "execution", action: "run")
    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{}})
    _lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)
    policy!(ctx.athanor_id, ctx.request_id, "the seated athanor's consultation")

    # Another athanor's executions and policy row under the same request id:
    # the page reads the seated member's athanor alone.
    foreign_execution!("ath_other_activities", ctx.request_id)
    foreign_execution!("ath_other_activities", ctx.request_id)
    policy!("ath_other_activities", ctx.request_id, "another athanor's consultation")

    {view, _html} = mount_athanor(conn, "/activities")

    # The fan-out count is the seated athanor's one execution, not three.
    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"] span.font-mono), "1")

    view |> element(~s(tr[phx-value-id="#{ctx.request_id}"])) |> render_click()
    html = settled_render(view)

    assert html =~ "Executions (1)"
    assert html =~ "Policy decisions (1)"
    assert html =~ "the seated athanor&#39;s consultation"
    refute html =~ "another athanor"
    refute page_text(view) =~ "foreign-fixture"
  end

  # A row's words stand whole at every width: its names wrap after their
  # marks alone. Narrower than the table, the row stacks, and Execs
  # and Request ID are left to its detail.
  test "no word of a row is cut in two, and a narrow page stacks it", %{conn: conn} do
    ctx = athanor_context()
    long = decision(ctx, tool: "stream", action: "schedule_runs.changes")
    :ok = Sanctum.Decisions.open(ctx, long, %{input: %{}})

    {view, _html} = mount_athanor(conn, "/activities")
    row = ~s(tr[data-call-id="#{long.call_id}"])
    assert has_element?(view, row, "stream.schedule_runs.changes")

    html = view |> element(row) |> render()
    assert html =~ "stream.<wbr/>schedule_<wbr/>runs.<wbr/>changes"

    classes =
      for cell <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(row <> " td"),
          [class] = LazyHTML.attribute(cell, "class"),
          do: String.split(class)

    assert length(classes) == 7

    # When, then Operation, at every width: the order read is the one seen.
    refute Enum.any?(List.flatten(classes), &(&1 =~ ~r/(^|:)-?order-/))

    assert page_text(view) =~
             ~r/just now\s+stream\.schedule_runs\.changes\s+Your screens\s+admitted/

    assert Enum.count(classes, &("hidden" in &1 and "@min-[52rem]:table-cell" in &1)) == 2

    for anywhere <- ["[overflow-wrap:anywhere]", "break-all"], do: refute(html =~ anywhere)
  end

  test "a row opens from its operation's button, which says whether it is open", %{conn: conn} do
    ctx = athanor_context()

    :ok =
      Sanctum.Decisions.open(ctx, decision(ctx, tool: "storage", action: "put"), %{input: %{}})

    {view, _html} = mount_athanor(conn, "/activities")

    button = ~s(tr[data-call-id] button[type="button"][phx-value-id="#{ctx.request_id}"])
    assert has_element?(view, button <> ~s([aria-expanded="false"]), "storage.put")

    view |> element(button) |> render_click()
    settled_render(view)
    assert has_element?(view, button <> ~s([aria-expanded="true"]))
    assert page_text(view) =~ ctx.request_id
  end

  test "a refusal is a row with its class, and a completion shows how the work ended",
       %{conn: conn} do
    ctx = athanor_context()

    refused =
      decision(ctx,
        tool: "storage",
        action: "put",
        admission: :refused,
        refusal_class: :forbidden,
        reason: "Not allowed here."
      )

    :ok = Sanctum.Decisions.open(ctx, refused, %{input: %{}})

    admitted = decision(ctx, tool: "storage", action: "get")
    :ok = Sanctum.Decisions.open(ctx, admitted, %{input: %{}})

    :ok =
      Sanctum.Decisions.close(ctx, admitted.call_id, %{
        result: {:error, {:not_found, "File", "x"}},
        duration_ms: 3
      })

    # The host's own row — a refusal before any caller — is never the
    # athanor's to see.
    host = decision(nil, tool: "storage", admission: :refused, refusal_class: :unauthenticated)
    :ok = Arca.DecisionLog.append(Arca.Test.SuiteBoot.instance(), host)

    {view, _html} = mount_athanor(conn, "/activities")

    assert has_element?(view, ~s(tr[data-call-id="#{refused.call_id}"]), "refused: forbidden")

    # A refusal's row says why, in the stored reason's own words.
    assert has_element?(
             view,
             ~s(tr[data-call-id="#{refused.call_id}"] [data-test="refusal-reason"]),
             "Not allowed here."
           )

    assert has_element?(view, ~s(tr[data-call-id="#{admitted.call_id}"]), "failed: not_found")
    refute has_element?(view, ~s(tr[data-call-id="#{host.call_id}"]))

    # The admission filter narrows the list to the refusals.
    render_change(view, "filter", %{"source" => "", "admission" => "refused"})
    assert_patch(view)
    settled_render(view)

    assert has_element?(view, ~s(tr[data-call-id="#{refused.call_id}"]))
    refute has_element?(view, ~s(tr[data-call-id="#{admitted.call_id}"]))
  end

  for {who, kind} <- [{"feed", "feed"}, {"schedule", "schedule"}] do
    test "a #{who}'s fire shows its decision without a reload", %{view: view} do
      # A fire comes in by the schedule's door.
      ctx = %{athanor_context() | origin: :schedule, via: :schedule}
      fire = decision(ctx, tool: "schedule", action: "fire")
      :ok = Sanctum.Decisions.open(ctx, fire, %{input: %{}})
      row = ~s(tr[data-call-id="#{fire.call_id}"])

      # Nothing told the page yet: the row it read at mount stands.
      settled_render(view)
      refute has_element?(view, row)

      :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: ctx.athanor_id,
        schedule_id: "sch_or_feed_1",
        kind: unquote(kind),
        occurrence_id: "occ_1",
        execution_id: "exec_1"
      })

      wait_until(fn -> has_element?(view, row) end, 5_000, "the fire's decision to show")
    end
  end

  test "?id=req_… focuses the request and correlates it", %{conn: conn} do
    ctx = athanor_context()
    decision = decision(ctx, tool: "execution", action: "run")
    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{}})

    {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
    html = settled_render(view)

    assert html =~ "Decisions (1)"
    assert html =~ decision.call_id
  end

  test "?id=req_… of a request whose row is past the first page shows its detail",
       %{conn: conn} do
    ctx = athanor_context()
    earlier = DateTime.add(DateTime.utc_now(), -3600, :second)
    decision = decision(ctx, tool: "execution", action: "run", inserted_at: earlier)
    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{"reference" => "page-three"}})

    # 110 newer requests put its row on the third page of 50.
    for _ <- 1..110 do
      other = %{ctx | request_id: Prima.UUID7.request_id()}
      :ok = Sanctum.Decisions.open(other, decision(other, tool: "execution", action: "run"), %{})
    end

    {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
    html = settled_render(view)

    refute has_element?(view, ~s(tr[phx-value-id="#{ctx.request_id}"]))
    assert html =~ "Decisions (1)"
    assert html =~ decision.call_id
    assert html =~ "page-three"
  end

  # An enforcement names the request of a run CYFR started for a page of
  # its own, which no call was decided for (`Aqua.Models`).
  test "?id=req_… of a request no call was decided for shows its policy rows and runs, and " <>
         "why it has no row",
       %{conn: conn} do
    ctx = athanor_context()
    policy!(ctx.athanor_id, ctx.request_id, "a page's own run")
    _lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)

    {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
    html = settled_render(view)

    assert has_element?(view, "#activity-focus", ctx.request_id)
    assert has_element?(view, "#activity-focus", "a page's own run")
    assert html =~ ~r/Executions \(\d+\)/

    assert has_element?(
             view,
             ~s([data-test="activity-focus-why"]),
             "CYFR started it for one of its own pages, or its call is no longer kept."
           )

    refute html =~ "newest shown"
    refute html =~ "Decisions ("
  end

  test "?id=req_… of a request nothing is recorded of says so", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/activities?id=#{Prima.UUID7.request_id()}")
    settled_render(view)
    assert has_element?(view, "#activity-focus", "Nothing is recorded of this request.")
  end

  # A link shows its request above the list, so it is in view wherever its
  # row stands; a press on the row shows it there instead.
  test "a linked request listed on the page is shown above the list, once", %{conn: conn} do
    ctx = athanor_context()
    decision = decision(ctx, tool: "execution", action: "run")
    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{"reference" => "linked"}})

    {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
    settled_render(view)
    assert has_element?(view, "#activity-focus", "linked")
    assert has_element?(view, ~s(tr[phx-value-id="#{ctx.request_id}"]))
    refute has_element?(view, "td[colspan]", "linked")
    refute has_element?(view, "#activity-focus", "newest shown")

    row = ~s(tr[phx-value-id="#{ctx.request_id}"])
    view |> element(row) |> render_click()
    refute has_element?(view, "#activity-focus")
    view |> element(row) |> render_click()
    settled_render(view)
    assert has_element?(view, "td[colspan]", "linked")
    refute has_element?(view, "#activity-focus")
  end

  test "a linked request part of which cannot be read says so, and Refresh reads it again", %{
    conn: conn
  } do
    ctx = athanor_context()
    policy!(ctx.athanor_id, ctx.request_id, "read it after recovery")

    {view, before} =
      ExUnit.CaptureLog.with_log(fn ->
        Arca.Repo.query!("ALTER TABLE policy_logs RENAME TO policy_logs_temporarily_unavailable")

        try do
          {v, _} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
          settled_render(v)

          {v,
           v
           |> element("#activity-focus")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.text()}
        after
          Arca.Repo.query!(
            "ALTER TABLE policy_logs_temporarily_unavailable RENAME TO policy_logs"
          )
        end
      end)
      |> elem(0)

    render_click(view, "refresh", %{})
    settled_render(view)

    shown =
      view
      |> element("#activity-focus")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    {again, _} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
    settled_render(again)
    assert has_element?(again, "#activity-focus", "read it after recovery")

    refute before =~ "Nothing is recorded"
    assert before =~ "This request could not be read. Try Refresh."
    assert shown =~ "read it after recovery"
  end

  test "a request shown off the list stays open across a refresh, and the list never calls itself empty above it",
       %{conn: conn} do
    ctx = athanor_context()
    decision = decision(ctx, tool: "execution", action: "run")
    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{"reference" => "kept-open"}})

    # The source filter leaves its row, and every other, off the list.
    {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}&source=tincture")
    settled_render(view)
    assert has_element?(view, "#activity-focus", "kept-open")
    refute render(view) =~ "No activity yet."

    send(view.pid, :do_refresh)
    settled_render(view)
    assert has_element?(view, "#activity-focus", "kept-open")
    refute render(view) =~ "No activity yet."

    # Closed, it stays closed through the next refresh.
    view |> element("#activity-focus button", "Close") |> render_click()
    send(view.pid, :do_refresh)
    settled_render(view)
    refute has_element?(view, "#activity-focus")
  end

  # An execution row of another athanor under `request_id`, written as the
  # store holds it: nobody is seated there to start a run.
  defp foreign_execution!(athanor_id, request_id) do
    id = Prima.UUID7.execution_id()

    Arca.Repo.insert!(%Arca.Schemas.Execution{
      id: id,
      root_execution_id: id,
      reference: "r:local.foreign-fixture:0.1.0",
      function: "api#run",
      user_id: "user_foreign",
      athanor_id: athanor_id,
      request_id: request_id,
      started_at: DateTime.utc_now(),
      status: "running"
    })

    :ok
  end

  # A call's row goes with its retention or an update, and its decision
  # stays: the expansion says so beside that decision, beside no other, and
  # names no cause it cannot know.
  test "each call of a request whose detail is gone says so, beside one whose detail is kept", %{
    conn: conn
  } do
    ctx = athanor_context()
    words = Prima.Refusal.message(:call_not_kept)
    at = DateTime.add(DateTime.utc_now(), -45, :day)
    old = decision(ctx, tool: "schedule", action: "create", inserted_at: at)
    :ok = Sanctum.Decisions.open(ctx, old, %{input: %{}})
    assert {:ok, 1} = Arca.Retention.CallLogs.prune(Sanctum.Context.actor(ctx), 30, false)

    fresh = decision(ctx, tool: "schedule", action: "update")
    :ok = Sanctum.Decisions.open(ctx, fresh, %{input: %{}})

    {view, _html} = mount_athanor(conn, "/activities")

    for call <- [old, fresh],
        do: assert(has_element?(view, ~s(tr[data-call-id="#{call.call_id}"])))

    render_click(view, "toggle_expand", %{"id" => ctx.request_id})
    settled_render(view)

    notice = &~s([data-decision="#{&1.call_id}"] [data-test="activity-not-kept"])
    assert has_element?(view, notice.(old), words)
    assert has_element?(view, ~s([data-decision="#{fresh.call_id}"]))
    refute has_element?(view, notice.(fresh))
    # The newest call heads the expansion, and its detail is there.
    assert page_text(view) =~ "Routed To"
  end

  # One policy consultation row in `athanor_id` under `request_id`.
  defp policy!(athanor_id, request_id, reason) do
    {:ok, _row} =
      Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
        id: Prima.UUID7.generate_id("pl"),
        request_id: request_id,
        athanor_id: athanor_id,
        user_id: "user_activities",
        timestamp: DateTime.utc_now(),
        event_type: "policy_consultation",
        entry_ref: "r:local.lineage-fixture:0.1.0",
        decision: "allowed",
        decision_reason: reason
      })

    :ok
  end

  describe "all of it, searched, the app's own calls aside" do
    test "the list goes on past its newest 50 by Load older, its filters holding", %{conn: conn} do
      ctx = athanor_context()
      at = DateTime.add(DateTime.utc_now(), -600, :second)

      written =
        for i <- 1..55 do
          other = %{ctx | request_id: Prima.UUID7.request_id()}

          row =
            decision(other, tool: "execution", action: "run", inserted_at: DateTime.add(at, i))

          :ok = Sanctum.Decisions.open(other, row, %{})
          row
        end

      refusal =
        decision(ctx,
          tool: "execution",
          action: "run",
          admission: :refused,
          refusal_class: :forbidden,
          reason: "Not yours.",
          inserted_at: DateTime.add(at, -60)
        )

      :ok = Sanctum.Decisions.open(ctx, refusal, %{})
      oldest = hd(written)

      {view, _html} = mount_athanor(conn, "/activities?source=screen")
      settled_render(view)

      assert rows(view) == 50
      refute has_element?(view, ~s(tr[data-call-id="#{oldest.call_id}"]))

      view |> element("button", "Load older") |> render_click()
      assert rows(view) == 56
      assert has_element?(view, ~s(tr[data-call-id="#{oldest.call_id}"]))
      assert has_element?(view, ~s(tr[data-call-id="#{refusal.call_id}"]))
      refute has_element?(view, "button", "Load older")

      # A refresh keeps what was loaded.
      render_click(view, "refresh")
      assert rows(view) == 56
    end

    test "a row says who asked for its call, and the source filter keeps those of one", %{
      conn: conn
    } do
      calls =
        for {via, said} <- [frame: "Tinctures", schedule: "Schedules", assistant: "Aqua"] do
          ctx = %{athanor_context() | via: via}
          row = decision(ctx, tool: "schedule", action: "delete")
          :ok = Sanctum.Decisions.open(ctx, row, %{})
          {row.call_id, said}
        end

      {view, _html} = mount_athanor(conn, "/activities")
      settled_render(view)

      for {call, said} <- calls do
        source = ~s(tr[data-call-id="#{call}"] [data-test="activity-source"])
        assert has_element?(view, source, said)
      end

      [{of_an_app, _said} | others] = calls
      render_change(view, "filter", %{"source" => "tincture", "admission" => ""})
      assert_patch(view)
      settled_render(view)
      assert has_element?(view, ~s(tr[data-call-id="#{of_an_app}"]))
      for {call, _said} <- others, do: refute(has_element?(view, ~s(tr[data-call-id="#{call}"])))
    end

    test "a search takes the request id a row shows, and the one its detail holds", %{conn: conn} do
      ctx = athanor_context()
      other = %{ctx | request_id: Prima.UUID7.request_id()}
      named = decision(ctx, tool: "storage", action: "put")

      for {ctx, row} <- [{ctx, named}, {other, decision(other, tool: "storage", action: "get")}],
          do: :ok = Sanctum.Decisions.open(ctx, row, %{})

      {view, _html} = mount_athanor(conn, "/activities")
      render_change(view, "filter", %{"source" => "", "admission" => "", "q" => named.request_id})
      assert_patch(view)
      settled_render(view)

      assert rows(view) == 1
      assert has_element?(view, ~s(tr[data-call-id="#{named.call_id}"]))
    end

    test "a search keeps the rows whose operation or refusal holds its words", %{conn: conn} do
      ctx = athanor_context()

      refusal =
        decision(ctx,
          tool: "storage",
          action: "put",
          admission: :refused,
          refusal_class: :forbidden,
          reason: "The disk is full."
        )

      run =
        decision(%{ctx | request_id: Prima.UUID7.request_id()}, tool: "execution", action: "run")

      for row <- [refusal, run], do: :ok = Sanctum.Decisions.open(ctx, row, %{})

      {view, _html} = mount_athanor(conn, "/activities?q=DISK")
      settled_render(view)
      assert has_element?(view, ~s(tr[data-call-id="#{refusal.call_id}"]))
      refute has_element?(view, ~s(tr[data-call-id="#{run.call_id}"]))

      render_change(view, "filter", %{"source" => "", "admission" => "", "q" => "execution.run"})
      path = assert_patch(view)
      assert URI.decode_query(URI.parse(path).query) == %{"q" => "execution.run"}
      settled_render(view)
      assert has_element?(view, ~s(tr[data-call-id="#{run.call_id}"]))
      refute has_element?(view, ~s(tr[data-call-id="#{refusal.call_id}"]))
    end

    test "a read by a program through MCP or by an API key is no call of the app's own, and shows",
         %{conn: conn} do
      ctx = athanor_context()
      mcp_ctx = %{ctx | via: :mcp, request_id: Prima.UUID7.request_id()}
      api_ctx = %{ctx | via: :api, request_id: Prima.UUID7.request_id()}
      mcp_read = decision(mcp_ctx, tool: "file", action: "read")
      api_list = decision(api_ctx, tool: "file", action: "list")
      :ok = Sanctum.Decisions.open(mcp_ctx, mcp_read, %{input: %{"path" => "notes/plans.md"}})
      :ok = Sanctum.Decisions.open(api_ctx, api_list, %{input: %{"path" => ""}})

      {view, _html} = mount_athanor(conn, "/activities?time=1h")
      settled_render(view)

      for row <- [mcp_read, api_list],
          do: assert(has_element?(view, ~s(tr[data-call-id="#{row.call_id}"])))
    end

    test "the app's own calls are out of the list and its counts unless asked for", %{
      conn: conn
    } do
      ctx = athanor_context()
      own = fn fields -> decision(%{ctx | request_id: Prima.UUID7.request_id()}, fields) end

      read = own.(tool: "schedule", action: "list")
      stream = own.(tool: "stream:cards.changes")
      made = own.(tool: "schedule", action: "create")

      refused =
        own.(
          tool: "schedule",
          action: "list",
          admission: :refused,
          refusal_class: :forbidden,
          reason: "No."
        )

      for row <- [read, stream, made, refused], do: :ok = Sanctum.Decisions.open(ctx, row, %{})

      {view, _html} = mount_athanor(conn, "/activities?time=1h")
      settled_render(view)

      for row <- [made, refused],
          do: assert(has_element?(view, ~s(tr[data-call-id="#{row.call_id}"])))

      for row <- [read, stream],
          do: refute(has_element?(view, ~s(tr[data-call-id="#{row.call_id}"])))

      listed = rows(view)

      # System counts what the list shows: every row, the refused among them.
      {system, _html} = mount_athanor(conn, "/settings/system")
      settled_render(system)
      assert has_element?(system, ~s([data-test="stats-total"] dd), "#{listed}")
      assert has_element?(system, ~s([data-test="stats-refused"] dd), "1")

      {view, _html} = mount_athanor(conn, "/activities?time=1h&all=1")
      settled_render(view)

      for row <- [read, stream, made, refused],
          do: assert(has_element?(view, ~s(tr[data-call-id="#{row.call_id}"])))
    end

    test "a call refused for its argument, or stopped at a question, is no failure: its row " <>
           "says which, and neither System nor the failed list counts it",
         %{conn: conn} do
      ctx = athanor_context()

      [wrong, stopped, broke] =
        for class <- [:invalid_argument, :confirmation_required, :internal] do
          own = %{ctx | request_id: Prima.UUID7.request_id()}
          call = decision(own, tool: "execution", action: "run")
          :ok = Sanctum.Decisions.open(own, call, %{input: %{}})
          refusal = %Prima.Refusal{class: class, reason: class, message: "No."}
          :ok = Sanctum.Decisions.close(own, call.call_id, %{result: {:error, refusal}})
          call.call_id
        end

      row = &~s(tr[data-call-id="#{&1}"])
      outcome = &(row.(&1) <> ~s( [data-test="activity-outcome"]))

      {view, _html} = mount_athanor(conn, "/activities?time=1h")
      settled_render(view)
      assert has_element?(view, outcome.(wrong), "Bad input")
      assert has_element?(view, row.(wrong), "failed: invalid_argument")
      assert has_element?(view, outcome.(stopped), "Stopped at a question")
      assert has_element?(view, row.(broke), "failed: internal")
      refute has_element?(view, outcome.(broke))
      listed = rows(view)

      {system, _html} = mount_athanor(conn, "/settings/system")
      settled_render(system)
      assert has_element?(system, ~s([data-test="stats-total"] dd), "#{listed}")
      assert has_element?(system, ~s([data-test="stats-failed"] dd), ~r/^\s*1\s*$/)

      {view, _html} = mount_athanor(conn, "/activities?time=1h&admission=failed")
      settled_render(view)
      assert has_element?(view, row.(broke))
      assert rows(view) == 1
    end

    test "a change that waits for the person's confirmation says so, never that it stopped at " <>
           "a question",
         %{conn: conn} do
      ctx = athanor_context()
      call = decision(ctx, tool: "key", action: "create")
      :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})

      signal =
        {:confirmation_required, %{id: "a", operation: "key.create", expires_at: "2026-12-20"}}

      :ok = Sanctum.Decisions.close(ctx, call.call_id, %{result: {:error, signal}})

      {view, _html} = mount_athanor(conn, "/activities")
      settled_render(view)
      row = ~s(tr[data-call-id="#{call.call_id}"])

      assert has_element?(
               view,
               row <> ~s( [data-test="activity-outcome"]),
               "Asked you to confirm"
             )

      assert has_element?(view, row, "failed: confirmation_required")
      refute has_element?(view, row, "question")
    end

    test "a request's detail says of a run refused for its argument what its row says, by its " <>
           "row, by its link and with no call decided for it",
         %{conn: conn} do
      said = &(&1 <> ~s( [data-test="run-outcome"]))
      called = athanor_context()
      call = decision(called, tool: "execution", action: "run")
      :ok = Sanctum.Decisions.open(called, call, %{input: %{}})
      refused_run!(%{called | call_id: call.call_id})

      {view, _html} = mount_athanor(conn, "/activities")
      settled_render(view)
      view |> element(~s(tr[data-call-id="#{call.call_id}"])) |> render_click()
      settled_render(view)
      assert has_element?(view, said.("td[colspan]"), "Bad input")

      uncalled = athanor_context()
      refused_run!(uncalled)

      for ctx <- [called, uncalled] do
        {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
        settled_render(view)
        assert has_element?(view, said.("#activity-focus"), "Bad input")
      end
    end

    test "every call of a request says its full time in the detail, its newest or not", %{
      conn: conn
    } do
      ctx = athanor_context()
      day = DateTime.add(DateTime.utc_now(), -30, :day)
      early = %{day | hour: 3, minute: 17}
      late = %{day | hour: 4, minute: 52}

      [old, newest] =
        for at <- [early, late] do
          call = decision(ctx, tool: "schedule", action: "create", inserted_at: at)
          :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})
          call.call_id
        end

      {view, _html} = mount_athanor(conn, "/activities")
      settled_render(view)
      view |> element(~s(tr[data-call-id="#{old}"])) |> render_click()
      settled_render(view)

      for {id, at} <- [{old, early}, {newest, late}] do
        stamp = ~s([data-test="decision-at"][datetime="#{DateTime.to_iso8601(at)}"])
        assert has_element?(view, ~s([data-decision="#{id}"] time) <> stamp)
        refute has_element?(view, ~s([data-decision="#{id}"] time[data-local="day"]))
      end
    end

    test "a row older than a week says its day alone, and its detail the instant", %{conn: conn} do
      ctx = athanor_context()
      at = DateTime.add(DateTime.utc_now(), -30, :day)
      old = decision(ctx, tool: "schedule", action: "create", inserted_at: at)
      :ok = Sanctum.Decisions.open(ctx, old, %{input: %{}})

      {view, _html} = mount_athanor(conn, "/activities")
      settled_render(view)
      row = ~s(tr[data-call-id="#{old.call_id}"])
      stamp = ~s([datetime="#{DateTime.to_iso8601(at)}"])
      assert has_element?(view, row <> ~s( time[data-local="day"]) <> stamp)

      render_click(view, "toggle_expand", %{"id" => old.request_id})
      settled_render(view)
      assert has_element?(view, ~s(td[colspan] dl time) <> stamp)
      refute has_element?(view, ~s(td[colspan] dl time[data-local="day"]))
    end

    test "an admitted call whose run answered its error case reads as that error first", %{
      conn: conn
    } do
      ctx = athanor_context()
      call = decision(ctx, tool: "tincture", action: "invoke_protected")
      :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})

      answer = %{"err" => %{"refused" => "The person answered no to this call (line_denied)"}}

      :ok =
        Sanctum.Decisions.close(ctx, call.call_id, %{result: {:ok, answer}, duration_ms: 3})

      # The run the call started, under its admission.
      record =
        Opus.Record.new(
          %{ctx | call_id: call.call_id},
          "r:local.http:2.0.4",
          %{"function" => "api#fetch", "args" => %{}},
          function: "api#fetch"
        )

      {:ok, _} = Opus.Record.write_started(ctx, record)

      {:ok, _read_threads} =
        Opus.Record.write_completed(Opus.Record.complete(record, answer), retention_class: "api")

      {view, _html} = mount_athanor(conn, "/activities")
      settled_render(view)

      row = ~s(tr[data-call-id="#{call.call_id}"])
      assert has_element?(view, row <> ~s( [data-test="activity-outcome"]), "ended with an error")
      assert has_element?(view, row, "succeeded")

      view |> element(row) |> render_click()

      assert settled_render(view) =~ "Ended with an error: The person answered no to this call"
    end
  end

  # The list's rows.
  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tr[data-call-id]")
    |> Enum.count()
  end

  # A context in the seated athanor under a request of its own.  # A context in the seated athanor under a request of its own.
  defp athanor_context do
    %{
      Sanctum.TestContext.local(:prism)
      | athanor_id: seated_athanor().id,
        request_id: Prima.UUID7.request_id()
    }
  end

  # A run under `ctx`, refused for a missing argument.
  defp refused_run!(ctx) do
    record =
      Opus.Record.new(ctx, "r:local.http:2.0.4", %{"function" => "api#read", "args" => %{}},
        function: "api#read"
      )

    {:ok, record} = Opus.Record.write_started(ctx, record)
    failed = Opus.Record.fail(record, "args/url: the parameter is missing", :invalid_argument)
    :ok = Opus.Record.write_failed(failed, retention_class: "api")
  end

  # One decision under `ctx`, or under none for the host's row, with
  # `fields` over an admitted default.
  defp decision(ctx, fields) do
    Prima.Decision.new(
      Keyword.merge(
        [
          call_id: Prima.UUID7.generate_id("call"),
          request_id: (ctx && ctx.request_id) || Prima.UUID7.request_id(),
          user_id: ctx && ctx.user_id,
          athanor_id: ctx && ctx.athanor_id,
          plane: :external,
          inserted_at: DateTime.utc_now(),
          admission: :admitted
        ],
        fields
      )
    )
  end
end
