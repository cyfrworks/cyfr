# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.EnforcementsLiveTest do
  @moduledoc """
  The enforcements log and its filters.

  Checks filter changes update the query string without crashing
  or resetting the LiveView.
  """
  use PrismWeb.ConnCase, async: false

  setup %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "/enforcements")
    {:ok, conn: conn, view: view}
  end

  defp filter(view, params) do
    defaults = %{"event_type" => "", "decision" => "", "entry" => ""}
    render_change(view, "filter", Map.merge(defaults, params))
  end

  test "each filter patches instead of crashing", %{view: view} do
    filter(view, %{"event_type" => "policy_consultation"})
    assert settled_render(view) =~ "Enforcements"

    filter(view, %{"decision" => "denied"})
    assert settled_render(view) =~ "Enforcements"

    filter(view, %{"entry" => "r:local.http"})
    assert settled_render(view) =~ "Enforcements"
  end

  # The page names Activities as the list does.
  test "a row leads to Activities, by the list's own name", %{view: view} do
    assert render(view) =~ "see its request in Activities."
  end

  test "a filtered path is a real query string", %{view: view} do
    filter(view, %{"decision" => "denied", "entry" => "r:local.http"})

    path = assert_patch(view)
    assert path =~ "/enforcements?"

    assert URI.decode_query(URI.parse(path).query) == %{
             "decision" => "denied",
             "entry" => "r:local.http"
           }

    settled_render(view)
  end

  test "an entry's name with characters that need escaping survives", %{view: view} do
    # The reason to encode rather than interpolate: a ref carries `:` and a
    # `.`, and a filter value is free text.
    filter(view, %{"entry" => "r:local.a b&c"})

    path = assert_patch(view)
    assert URI.decode_query(URI.parse(path).query)["entry"] == "r:local.a b&c"
    settled_render(view)
  end

  test "an empty list says whether a filter or the log is empty", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/enforcements")
    assert settled_render(view) =~ "No enforcement decisions yet."

    {view, _html} = mount_athanor(conn, "/enforcements?decision=denied")
    html = settled_render(view)
    assert html =~ "No decisions match this filter."
    refute html =~ "No enforcement decisions yet."
  end

  test "clearing every filter patches back to the bare path", %{view: view} do
    filter(view, %{"decision" => "denied"})
    assert_patch(view)

    filter(view, %{})
    path = assert_patch(view)

    refute path =~ "?"
    settled_render(view)
  end

  test "a row's entry and reason are whole, its names wrapping after their marks", %{conn: conn} do
    reason =
      "The request to a.long.example.com was refused: " <> String.duplicate("why ", 20) <> "."

    {:ok, row} =
      Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
        id: Prima.UUID7.generate_id("pl"),
        athanor_id: seated_athanor().id,
        user_id: "user_enforcements",
        timestamp: DateTime.utc_now(),
        event_type: "domain_blocked",
        entry_ref: "r:local.weather-report:0.1.0",
        decision: "denied",
        decision_reason: reason
      })

    assert row.decision_reason == reason
    {view, _html} = mount_athanor(conn, "/enforcements")
    html = settled_render(view)

    assert html =~ reason
    # When, rule, decision, entry, reason: the order read is the one seen.
    refute view |> element("table") |> render() =~ ~r/[ ":]order-/

    assert page_text(view) =~
             ~r/just now.*domain_blocked\s*denied\s*r:local\.weather-report:0\.1\.0\s*The request/s

    # It leads to no request, so nothing offers to open one.
    refute has_element?(view, "tbody button")
    assert html =~ "r:<wbr/>local.<wbr/>weather-<wbr/>report:<wbr/>0.1.0"
  end

  test "a row's link opens the activities page on its request", %{conn: conn} do
    # A call the gate admitted, and the policy row its request recorded.
    ctx = %{
      Sanctum.TestContext.local(:prism)
      | athanor_id: seated_athanor().id,
        request_id: Prima.UUID7.request_id()
    }

    decision =
      Prima.Decision.new(
        call_id: Prima.UUID7.generate_id("call"),
        request_id: ctx.request_id,
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        plane: :external,
        inserted_at: DateTime.utc_now(),
        admission: :admitted,
        tool: "execution",
        action: "run"
      )

    :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{}})

    {:ok, _row} =
      Arca.PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{
        id: Prima.UUID7.generate_id("pl"),
        request_id: ctx.request_id,
        athanor_id: ctx.athanor_id,
        user_id: "user_enforcements",
        timestamp: DateTime.utc_now(),
        event_type: "policy_consultation",
        entry_ref: "r:local.enforced-fixture:0.1.0",
        decision: "allowed",
        decision_reason: "the row under test"
      })

    {view, _html} = mount_athanor(conn, "/enforcements")
    assert has_element?(view, "tbody td", "allowed")

    assert {:error, {:live_redirect, %{to: path}}} =
             view
             |> element(~s(tbody button[type="button"]), "policy_consultation")
             |> render_click()

    {:ok, activities, _html} = live(conn, path)
    html = settled_render(activities)

    assert html =~ "Policy decisions (1)"
    assert html =~ "the row under test"
  end
end
