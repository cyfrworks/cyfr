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

    # The row is the decision: its operation, plane and admission, and no
    # completion yet.
    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"]), "execution.run")
    assert has_element?(view, ~s(tr[data-call-id="#{decision.call_id}"]), "external")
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
    assert html =~ "lineage-fixture"
    assert html =~ "probe-input"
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
    refute html =~ "foreign-fixture"
  end

  # N26: a row fits its card as Executions' does: no cell held to one
  # line, the operation's name whole (wrapping on a narrow page, on hover
  # in the wide table), and Plane, Execs and Request ID left out below the
  # page's @3xl width, the request id being the row's detail's.
  test "a row fits its card: no cell held to one line, the operation's name kept whole",
       %{conn: conn} do
    ctx = athanor_context()
    long = decision(ctx, tool: "stream", action: "schedule_runs.changes")
    :ok = Sanctum.Decisions.open(ctx, long, %{input: %{}})

    {view, _html} = mount_athanor(conn, "/activities")
    row = ~s(tr[data-call-id="#{long.call_id}"])
    html = view |> element(row) |> render()

    assert html =~ "stream.schedule_runs.changes"
    [tr] = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(row) |> Enum.to_list()
    cells = tr |> LazyHTML.query("td") |> Enum.to_list()
    classes = Enum.map(cells, &(&1 |> LazyHTML.attribute("class") |> hd() |> String.split()))

    [operation] = for {cell, c} <- Enum.zip(cells, classes), "font-mono" in c, do: cell
    assert LazyHTML.attribute(operation, "title") == ["stream.schedule_runs.changes"]

    assert "[overflow-wrap:anywhere]" in (operation
                                          |> LazyHTML.attribute("class")
                                          |> hd()
                                          |> String.split())

    # The cells in sight hold no word to one line; the three out of sight
    # below @3xl hold theirs so they take no height.
    for c <- classes, "invisible" not in c, do: refute("whitespace-nowrap" in c)
    assert Enum.count(classes, &("invisible" in &1 and "@3xl:visible" in &1)) == 3
    assert length(cells) == 7
  end

  # The fixed columns take the width a narrow page has; what they leave is
  # Operation's. 320 px of screen are 276 of the table, 390 are 346.
  test "below the wide width the fixed columns leave Operation a column its name is read in",
       %{conn: conn} do
    ctx = athanor_context()
    :ok = Sanctum.Decisions.open(ctx, decision(ctx, tool: "entry", action: "list"), %{input: %{}})
    {view, _html} = mount_athanor(conn, "/activities")

    classes =
      for th <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("table th"),
          [class] = LazyHTML.attribute(th, "class"),
          do: String.split(class)

    width = fn
      "w-[" <> rem -> rem |> Float.parse() |> elem(0) |> Kernel.*(16)
      "w-" <> step -> String.to_integer(step) * 4
      _other -> nil
    end

    taken = fn prefix ->
      for class <- classes, reduce: 0 do
        sum ->
          at = for name <- class, w = width.(String.replace_prefix(name, prefix, "")), do: w
          sum + (List.last(at) || 0)
      end
    end

    # Its heading is 61 px wide, and 8 more are its room.
    assert 276 - taken.("") >= 70
    assert 346 - taken.("@xs:") >= 96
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
             ~s(tr[data-call-id="#{refused.call_id}"] td span.truncate),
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

  # A context in the seated athanor under a request of its own.
  defp athanor_context do
    %{
      Sanctum.TestContext.local(:prism)
      | athanor_id: seated_athanor().id,
        request_id: Prima.UUID7.request_id()
    }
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
