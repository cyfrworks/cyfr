# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TipsLiveTest do
  @moduledoc """
  Tips is one of the athanor's pages, and each tip's
  "Show me" opens a page the console serves.
  """
  use PrismWeb.ConnCase, async: false

  alias PrismWeb.{Nav, TipsLive}

  test "Settings lists Tips" do
    assert %{path: "/tips", label: "Tips"} = Enum.find(Nav.items(), &(&1.key == "tips"))
  end

  # An administrator, whom every tip's place is open to.
  defp administrator! do
    user = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(user.user_id)
    user
  end

  test "the page shows every tip with a Show me, in words a person reads", %{conn: conn} do
    {view, html} = conn |> log_in_user(administrator!()) |> mount_athanor("/tips")

    assert Enum.map(TipsLive.show_me(), &elem(&1, 0)) ==
             ~w(aqua canvases cards developer people keys failures)

    for {id, _path} <- TipsLive.show_me() do
      assert has_element?(view, "#tip-#{id} h3")
      assert has_element?(view, "#tip-#{id}-show", "Show me")
    end

    assert html |> LazyHTML.from_fragment() |> LazyHTML.query("[id$='-show']") |> Enum.count() ==
             length(TipsLive.show_me())

    PrismWeb.Vocabulary.refute_vocabulary(html)
  end

  # The route to a first answer that needs no key and no sign-in is the one
  # program whose sign-in is optional (`Opus.Programs.Definition.brains/0`).
  test "the Aqua tip shows the Aqua page's programs and names the program that answers with " <>
         "no key and no sign-in",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/tips")

    assert List.keyfind(TipsLive.show_me(), "aqua", 0) == {"aqua", "/aqua"}
    # The tip names the page's own controls, each one the page draws.
    for control <- ["Set up", "Run Aqua on"],
        do: assert(has_element?(view, "#tip-aqua strong", control))

    refute render(view) =~ "Set up Aqua"

    [free] =
      for %{sign_in: :optional, title: title} <- Opus.Programs.Definition.brains(), do: title

    assert has_element?(
             view,
             "#tip-aqua",
             "set up #{free}: its own free models need no key and no sign-in"
           )
  end

  test "the canvases tip says where Aqua's button stands", %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/tips")

    assert has_element?(
             view,
             "#tip-canvases",
             "press Aqua's button, at the top left (Ctrl+J)"
           )
  end

  test "the people tip says a browser's link opens only here while CYFR has no browser address and the CYFR app takes the same link or its QR code, and the keys tip says each key needs a confirmation and the terminal waits for Enter",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(administrator!()) |> mount_athanor("/tips")

    assert has_element?(
             view,
             "#tip-people",
             "While CYFR has no browser address, an invitation link for a browser opens only on the computer that runs CYFR: cyfr access gives it one."
           )

    assert has_element?(view, "#tip-people code", "cyfr access")

    # A thread's people stand behind its top line (`PrismWeb.SharedThreadLive`).
    assert has_element?(
             view,
             "#tip-people",
             "open the line at its top, such as 2 people and options, where Add someone by @name seats someone here"
           )

    assert has_element?(
             view,
             "#tip-people",
             "Someone who uses the CYFR app pastes the same link under Connect to CYFR Server, or shows it the QR code."
           )

    assert has_element?(view, "#tip-keys", "Each new key needs your fresh confirmation")
    assert has_element?(view, "#tip-keys", "then press Enter at the terminal")
  end

  test "the canvases tip shows Preferences at the canvas settings, meets tincture and canvas each with its plain sentence, and says Aqua names one workspace thread's canvas",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/tips")

    assert List.keyfind(TipsLive.show_me(), "canvases", 0) ==
             {"canvases", "/settings/preferences#canvases"}

    for word <- [:tincture, :canvas] do
      assert has_element?(
               view,
               ~s(#tip-canvases [data-glossary="#{word}"]),
               Prima.Glossary.sentence(word)
             )
    end

    assert has_element?(view, "#tip-canvases", "names another canvas for one workspace thread")
  end

  test "the cards tip says where Aqua asks, what a card takes and where a longer job goes",
       %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/tips")

    assert List.keyfind(TipsLive.show_me(), "cards", 0) == {"cards", "/"}

    for words <- [
          "Aqua writes its work on the thread's canvas as cards",
          "Answer a question on its card, or dismiss a card you do not need",
          "changes a card's title and text",
          "An answer once sent stands: to change it, ask Aqua to ask again",
          "A longer job gets a workspace thread of its own"
        ] do
      assert has_element?(view, "#tip-cards", words), words
    end
  end

  # Executions marks failed only the runs CYFR itself could not run: a
  # reagent's own `err` completes its run (reagent-guide.md, "A reagent's
  # result completes its run").
  test "the failures tip says a reagent's own failure is in its run's Output", %{conn: conn} do
    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/tips")

    assert has_element?(
             view,
             "#tip-failures",
             "A run fails only when CYFR itself could not run it"
           )

    assert has_element?(view, "#tip-failures", "A reagent's own refusal or error answer")
    assert has_element?(view, "#tip-failures strong", "Output")
  end

  test "the Developer tip says where those pages are, names the Compendium with its plain sentence, and tells of no mode",
       %{conn: conn} do
    {view, html} = conn |> log_in_user(test_user()) |> mount_athanor("/tips")

    assert has_element?(view, "#tip-developer", "Executions, the Compendium, Builds")
    assert has_element?(view, "#tip-developer", "Everybody has")
    # About follows Developer in the list: the tip names the group, not a place.
    assert has_element?(view, "#tip-developer", "group of Settings")
    refute html =~ "last group"
    refute html =~ ~r/\blite\b/
    refute html =~ ~r/\bdev\b/

    assert has_element?(
             view,
             ~s(#tip-developer [data-glossary="compendium"]),
             Prima.Glossary.sentence(:compendium)
           )
  end

  # Pressed as a person and as the administrator: each lands on the page it
  # names.
  for {who, admin?} <- [{"a person", false}, {"the administrator", true}] do
    test "every Show me opens a page that exists, for #{who}", %{conn: conn} do
      user = test_user()

      if unquote(admin?),
        do: {:ok, _} = Sanctum.TestContext.ensure_platform(user.user_id)

      conn = log_in_user(conn, user)

      # People is the administrators'.
      for {id, path} <- TipsLive.show_me(), unquote(admin?) or id != "people" do
        {view, _html} = mount_athanor(conn, "/tips")
        to = athanor_path(path)

        assert {:error, {:live_redirect, %{to: ^to}}} =
                 view |> element("#tip-#{id}-show") |> render_click()

        assert Nav.page?(to)
        assert {:ok, _page, _html} = live(conn, to)
      end
    end
  end
end
