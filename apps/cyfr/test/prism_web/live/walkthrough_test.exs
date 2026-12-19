# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.WalkthroughTest do
  @moduledoc """
  The walkthroughs (`PrismWeb.SystemLayer.Walkthrough`) as the desktop
  draws them: who the first one offers itself to, where it goes on from,
  that it keeps the step reached and nothing else, that a page's own keeps
  nothing, and that every step points at something the page it names draws.
  """

  use PrismWeb.ConnCase, async: false

  alias PrismWeb.SystemLayer.Walkthrough
  alias Sanctum.Tenancy.Users

  @card "#walkthrough-card"

  setup %{conn: conn} do
    user = test_user()
    {:ok, conn: log_in_user(conn, user), user: user}
  end

  defp row(user), do: Arca.Test.SuiteBoot.instance() |> Users.get(user.user_id) |> elem(1)
  defp kept(user), do: user |> row() |> Users.prefs() |> Map.get("walkthrough")

  defp keep!(user, patch),
    do: {:ok, _} = Users.put_prefs(Arca.Test.SuiteBoot.instance(), row(user), patch)

  defp desktop!(conn) do
    {view, _html} = mount_desktop(conn)
    view
  end

  defp press(view, name),
    do: view |> element(~s(#{@card} [data-test="walkthrough-#{name}"])) |> render_click()

  defp start(view, walk),
    do: view |> with_target("#walkthrough") |> render_click("start", %{"walk" => walk})

  defp at?(view, walk, step) do
    %{title: title, targets: targets} = Enum.at(Walkthrough.steps(walk), step)

    [named] =
      view
      |> element("#walkthrough")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-targets")

    has_element?(view, "#walkthrough-title", title) and Jason.decode!(named) == targets
  end

  test "a person with no step kept is offered the first, and it goes on to its end", %{
    conn: conn,
    user: user
  } do
    view = desktop!(conn)
    assert at?(view, "first", 0)
    # Shown is not taken: nothing is kept until they press.
    assert kept(user) == nil

    for step <- 1..(length(Walkthrough.steps("first")) - 1) do
      press(view, "next")
      assert at?(view, "first", step)
      assert kept(user) == step
    end

    press(view, "next")
    refute has_element?(view, @card)
    assert kept(user) == "done"
    refute conn |> desktop!() |> has_element?(@card)
  end

  test "Not now and the × end it for good, at any step", %{conn: conn, user: user} do
    for {name, step} <- [{"back", nil}, {"leave", 4}] do
      keep!(user, %{"walkthrough" => step})
      view = desktop!(conn)
      press(view, name)
      refute has_element?(view, @card)
      assert kept(user) == "done"
      refute conn |> desktop!() |> has_element?(@card)
    end
  end

  test "another opening goes on from the step reached, and Back goes one back", %{
    conn: conn,
    user: user
  } do
    keep!(user, %{"walkthrough" => 3})
    view = desktop!(conn)
    assert at?(view, "first", 3)
    # No press brought it there, so the page is moved nowhere.
    assert has_element?(view, ~s(#walkthrough[data-moves="0"]))

    press(view, "back")
    assert at?(view, "first", 2)
    assert kept(user) == 2
    assert has_element?(view, ~s(#walkthrough[data-moves="1"]))
  end

  test "it is taken again from its first step, and writes no other preference", %{
    conn: conn,
    user: user
  } do
    keep!(user, %{"walkthrough" => "done", "dock_autohide" => true})
    view = desktop!(conn)
    before = user |> row() |> Users.prefs() |> Map.delete("walkthrough")

    start(view, "first")
    assert at?(view, "first", 0)
    press(view, "next")
    assert kept(user) == 1
    assert user |> row() |> Users.prefs() |> Map.delete("walkthrough") == before
  end

  test "Aqua's own shows by a press alone and keeps nothing", %{conn: conn, user: user} do
    keep!(user, %{"walkthrough" => "done"})
    view = desktop!(conn)
    refute has_element?(view, @card)

    start(view, "aqua")
    assert at?(view, "aqua", 0)
    refute has_element?(view, ~s(#{@card} [data-test="walkthrough-back"]))
    for _step <- Walkthrough.steps("aqua"), do: press(view, "next")
    refute has_element?(view, @card)
    assert kept(user) == "done"
  end

  test "Tips and Aqua's page each start their own", %{conn: conn} do
    for {path, button, walk} <- [
          {"/tips", "#tips-walkthrough", "first"},
          {"/aqua", "#aqua-walkthrough", "aqua"}
        ] do
      {view, _html} = mount_athanor(conn, path)

      [push] =
        view
        |> element(button)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-click")

      assert [
               [
                 "push",
                 %{"event" => "start", "target" => "#walkthrough", "value" => %{"walk" => ^walk}}
               ]
             ] = Jason.decode!(push)
    end
  end

  # A target renamed where it is drawn is found here. The strip and the
  # panel are the desktop's nested view; a target one state alone draws is
  # named by its id.
  test "every step points at something the place it names draws", %{conn: conn} do
    desktop = desktop!(conn)
    panel = find_live_child(desktop, "aqua-panel")
    render_hook(panel, "screen", %{"posture" => "desk", "shown" => true})
    render_hook(panel, "today", %{})
    pane = find_live_child(panel, "aqua-panel-pane")

    Prima.Test.Wait.wait_until(
      fn -> has_element?(pane, "#aqua-panel-pane-textarea") end,
      10_000,
      "the message box"
    )

    {page, _html} = mount_athanor(conn, "/aqua")

    Prima.Test.Wait.wait_until(
      fn -> has_element?(page, "#aqua-step-connect") end,
      10_000,
      "Aqua's page read"
    )

    drawn = Enum.map_join([desktop, panel, pane, page], &render/1) |> LazyHTML.from_fragment()

    for walk <- ["first", "aqua"],
        step <- Walkthrough.steps(walk),
        selector <- step.targets do
      id = ~r/#[a-z-]+/ |> Regex.scan(selector) |> List.last() |> hd()
      assert Enum.any?(LazyHTML.query(drawn, id)), "#{step.title}: nothing is #{id}"
    end
  end

  test "its words are a person's" do
    for walk <- ["first", "aqua"], step <- Walkthrough.steps(walk) do
      met = step[:met] || %{title: "", words: ""}

      PrismWeb.Vocabulary.refute_vocabulary(
        Enum.join([step.title, step.words, met.title, met.words], " ")
      )
    end
  end
end
