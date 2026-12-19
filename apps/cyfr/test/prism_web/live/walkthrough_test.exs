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
    %{title: title, target: target} = Enum.at(Walkthrough.steps(walk), step)

    [named] =
      view
      |> element("#walkthrough")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-turns")

    has_element?(view, "#walkthrough-title", title) and
      match?([%{"when" => nil, "target" => ^target} | _], Jason.decode!(named))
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

  # A target renamed where it is drawn, or misspelt in a step, is found
  # here: each whole selector on the place its step names, before the page
  # connects as after. Aqua's page is in three states, whose turns
  # `PrismWeb.AquaLiveTest` takes it through.
  test "every step points at something the place it names draws, and a page not read yet at nothing",
       %{conn: conn} do
    desktop = desktop!(conn)
    panel = find_live_child(desktop, "aqua-panel")
    render_hook(panel, "today", %{})
    pane = fn -> find_live_child(panel, "aqua-panel-pane") end

    Prima.Test.Wait.wait_until(
      fn -> pane.() && has_element?(pane.(), "#aqua-panel-pane-composer") end,
      10_000,
      "the message box"
    )

    {page, _html} = mount_athanor(conn, "/aqua")
    read = fn -> has_element?(page, "#aqua-step-connect") end
    Prima.Test.Wait.wait_until(read, 10_000, "Aqua's page read")

    unread = conn |> get(athanor_path("/aqua")) |> html_response(200)
    unread = LazyHTML.from_document(unread)

    drawn = fn place ->
      case place do
        "/aqua" -> page
        :canvas -> desktop
        :strip -> panel
        :messages -> panel
      end
      |> render()
      |> LazyHTML.from_fragment()
    end

    for walk <- ["first", "aqua"],
        %{place: place, target: target, title: title} <- Walkthrough.steps(walk) do
      assert [_one] = drawn.(place) |> LazyHTML.query(target) |> Enum.to_list(),
             "#{title}: not one #{target} at #{inspect(place)}"
    end

    # Neither of step 2's later turns is taken by a page still loading.
    [set_up] = for %{turns: _} = step <- Walkthrough.steps("first"), do: step
    for %{when: at} <- set_up.turns, do: assert(Enum.empty?(LazyHTML.query(unread, at)))
    assert Enum.empty?(LazyHTML.query(unread, set_up.target))
    assert Enum.empty?(LazyHTML.query(drawn.("/aqua"), List.last(set_up.turns).when))
  end

  # The page edits what it holds of the person; a note it opens or forgets.
  test "Aqua's own says what the page can do with what Aqua remembers" do
    [remembers] = for %{target: "#aqua-remembers"} = step <- Walkthrough.steps("aqua"), do: step

    assert remembers.words ==
             "What you tell it about yourself, which you can edit, and the notes it keeps, " <>
               "which you can read or forget."
  end

  test "its words are a person's" do
    for walk <- ["first", "aqua"],
        step <- Walkthrough.steps(walk),
        turn <- [step | step[:turns] || []],
        do: PrismWeb.Vocabulary.refute_vocabulary(turn.title <> " " <> turn.words)
  end
end
