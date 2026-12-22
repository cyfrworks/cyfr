# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give Aqua's tree; every other read is the local
# adapter's.
defmodule PrismWeb.WalkthroughTest.NoAqua do
  @moduledoc false
  use Arca.Storage.TestDouble

  def list_typed(_actor, ["aqua" | _]), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
  def get(_actor, ["aqua" | _]), do: {:error, :eacces}
  def get(actor, path), do: Arca.Adapters.Local.get(actor, path)
end

defmodule PrismWeb.WalkthroughTest do
  @moduledoc """
  The walkthroughs (`PrismWeb.SystemLayer.Walkthrough`) as the desktop
  draws them: who the first one offers itself to, where it goes on from,
  the order it takes the screen in, that it keeps the step reached and nothing else, that a page's own keeps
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

  defp shows?(view, %{title: title, words: words}) do
    has_element?(view, "#walkthrough-title", title) and
      has_element?(view, "#walkthrough-words", words)
  end

  defp buttons(view) do
    view
    |> element(@card)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    # "Take me there" stands in every card and shows where its target is not.
    |> List.delete("Take me there")
  end

  # The step by its target and its title, the one it has with no assistant
  # set up too, as these people have none.
  defp at?(view, walk, step) do
    %{target: target} = now = Enum.at(Walkthrough.steps(walk), step)
    titles = for %{title: title} <- [now, now[:waits], now[:unset]], do: title

    [named] =
      view
      |> element("#walkthrough")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-turns")

    Enum.any?(titles, &has_element?(view, "#walkthrough-title", &1)) and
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

  # The main screen whole, then Aqua's page and nothing after it.
  test "the first shows the main screen, leaves it once for Aqua's page and ends there" do
    steps = Walkthrough.steps("first")
    {main, page} = Enum.split(steps, 6)

    assert Enum.map(main, &{&1.place, &1.target}) == [
             {:strip, "#aqua-panel-button"},
             {:messages, "#aqua-panel-sheet[data-today] #aqua-panel-pane-composer"},
             {:strip, "#aqua-strip-threads"},
             {:canvas, "#canvas"},
             {:strip, "#shell-door-button"},
             {:strip, "#open-settings"}
           ]

    # Setting Aqua up is where it ends, so Done leaves them at it.
    assert List.last(page).unset.title == "Let's set up Aqua"

    assert Enum.map(page, & &1.place) ==
             ["/aqua", "/aqua", "/aqua#aqua-permissions", "/aqua"]

    # Aqua's page's own are those same steps, so the first goes on there
    # under its one count.
    assert Walkthrough.steps("aqua") == page
  end

  test "the seventh card goes to Aqua's page and Next goes on there, with no second start", %{
    conn: conn,
    user: user
  } do
    keep!(user, %{"walkthrough" => 5})
    view = desktop!(conn)

    root = fn attribute ->
      view
      |> element("#walkthrough")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute(attribute)
    end

    assert root.("data-place") == ["strip"]
    press(view, "next")
    assert has_element?(view, "#walkthrough-title", "The crew")
    assert has_element?(view, ".walkthrough-count", "7 of 10")
    assert root.("data-page") == [athanor_path("/aqua")]

    # A folded part's step leads to its own address, which opens it.
    for {title, n, page} <- [
          {"What Aqua remembers", 8, "/aqua"},
          {"Tool Permissions", 9, "/aqua#aqua-permissions"},
          {"Let's set up Aqua", 10, "/aqua"}
        ] do
      press(view, "next")
      assert has_element?(view, "#walkthrough-title", title)
      assert has_element?(view, ".walkthrough-count", "#{n} of 10")
      assert root.("data-page") == [athanor_path(page)]
    end
  end

  test "each card has Back, Skip and Next, the first no Back, and the last Back and Done", %{
    conn: conn
  } do
    view = desktop!(conn)
    assert buttons(view) == ["Skip", "Next"]

    for _step <- 2..9 do
      press(view, "next")
      assert buttons(view) == ["Back", "Skip", "Next"]
    end

    press(view, "next")
    assert buttons(view) == ["Back", "Done"]
  end

  test "Skip ends it for good, at any step", %{conn: conn, user: user} do
    for step <- [nil, 4, 7] do
      keep!(user, %{"walkthrough" => step})
      view = desktop!(conn)
      press(view, "skip")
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

  # What each step that promises Aqua's work says while Aqua has nothing to
  # run on: nobody is told to ask before the step that sets it up.
  test "until Aqua is set up the cards say so and invite no message, and once it is they do",
       %{conn: conn, user: user} do
    promising =
      for {%{waits: waits} = step, n} <- Enum.with_index(Walkthrough.steps("first")),
          do: {n, step, step[:unset] || waits}

    assert for({n, _step, _unset} <- promising, do: n) == [0, 1, 4, 9]

    for {n, step, unset} <- promising do
      refute unset.title <> unset.words =~ ~r/\bask\b/i, "#{step.title}: invites a message"
      keep!(user, %{"walkthrough" => n})
      view = desktop!(conn)
      assert shows?(view, unset)
      refute shows?(view, step)
    end

    keep!(user, %{"walkthrough" => 1})
    view = desktop!(conn)
    user |> set_up_on_program!() |> known!(:signed_in)

    # Back and on again: each step reads how Aqua stands now.
    [{0, first, _}, {1, ask, _} | _rest] = promising
    press(view, "back")
    assert shows?(view, first)
    press(view, "next")
    assert shows?(view, ask)

    for {n, step, _unset} <- promising do
      keep!(user, %{"walkthrough" => n})
      assert conn |> desktop!() |> shows?(step)
    end
  end

  # Set up and not answering: the words neither invite a message nor say it
  # is not set up, whatever the crew's file names. Each state is one the
  # pill of Aqua's page reads; one that cannot be read is among them.
  test "an Aqua set up that cannot answer now is invited nothing, nor said to be not set up", %{
    conn: conn,
    user: user
  } do
    ctx = set_up_on_program!(user)
    signed = fn account -> known!(ctx, account) end

    promising =
      for {%{waits: waits} = step, n} <- Enum.with_index(Walkthrough.steps("first")),
          do: {n, step, waits}

    said? = fn which ->
      for {n, step, waits} <- promising do
        refute waits.title <> waits.words =~ ~r/\bask\b|set up/i, step.title
        keep!(user, %{"walkthrough" => n})
        assert conn |> desktop!() |> shows?(if(which == :waits, do: waits, else: step))
      end
    end

    signed.(:signed_in)
    assert PrismWeb.AquaLive.stands(ctx) == :answers
    said?.(:own)

    signed.(:signed_out)
    assert PrismWeb.AquaLive.stands(ctx) == :waits
    said?.(:waits)

    signed.(:signed_in)
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, PrismWeb.WalkthroughTest.NoAqua)
    said?.(:waits)
  end

  # A failed check turns nobody away: the cards invite a message as ever, and
  # the one that would say Aqua is ready says what the pill does.
  test "after a failed check the cards still invite a message, and none says Aqua is ready", %{
    conn: conn,
    user: user
  } do
    ctx = set_up_on_program!(user)
    known!(ctx, :signed_in)
    check_failed!(ctx)
    assert PrismWeb.AquaLive.stands(ctx) == :check_failed

    for {%{waits: _} = step, n} <- Enum.with_index(Walkthrough.steps("first")) do
      keep!(user, %{"walkthrough" => n})
      view = desktop!(conn)
      assert shows?(view, step[:check_failed] || step)
      assert shows?(view, step) == (step.title != "Aqua is ready")
    end
  end

  # Back and a new opening across the step that leaves the main screen.
  test "Back from Aqua's page and a new opening on either side of the jump keep the road", %{
    conn: conn,
    user: user
  } do
    keep!(user, %{"walkthrough" => 5})
    view = desktop!(conn)
    press(view, "next")
    assert at?(view, "first", 6)

    # Opened again on the main screen, card 7 stands with all its buttons.
    view = desktop!(conn)
    assert at?(view, "first", 6)
    assert has_element?(view, ".walkthrough-count", "7 of 10")
    assert buttons(view) == ["Back", "Skip", "Next"]

    press(view, "back")
    assert at?(view, "first", 5)
    assert has_element?(view, ~s(#walkthrough[data-place="strip"]))

    # And opened again there, card 6 goes on to Aqua's page once more.
    view = desktop!(conn)
    assert at?(view, "first", 5)
    press(view, "next")
    assert at?(view, "first", 6)
    assert has_element?(view, ~s(#walkthrough[data-place="page"]))
  end

  # Aqua on a crew member of the program Claude Code, whose row stands.
  defp set_up_on_program!(user) do
    athanor_id = Process.get(:prism_test_athanor_id)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor_id}
    file = &Arca.put(Sanctum.Context.actor(ctx), &1, &2)
    member = "---\ntitle: Ada\nprogram: claude-code\n---\n"
    :ok = file.(Aqua.Files.Path.crew_file("ada"), member)
    :ok = file.(Aqua.Files.Path.soul_file(), "---\ntitle: Aqua\nmember: ada\n---\n\nsoul\n")
    {:ok, _} = Aqua.Files.Index.sync(ctx)

    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "claude-code",
        talk: "brain",
        home: "kept",
        command: Opus.Programs.Definition.brain("claude-code").command,
        env: %{}
      })

    ctx
  end

  # What its owner keeps of the program's account, as its driver last said.
  defp known!(ctx, account) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, row} = Arca.ProgramStorage.get(actor, "claude-code")
    Cyfr.Test.ScriptedBackends.stands!(actor, row, account: account)
  end

  defp check_failed!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, row} = Arca.ProgramStorage.get(actor, "claude-code")
    key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :checked)
    failed = %{at: DateTime.utc_now(), ready: false, reason: "No.", model: nil}
    :ok = Arca.Cache.put(key, failed, :timer.minutes(10))
  end

  # The last card away from Aqua's page: the step is not come to again, so what
  # its card says is read as the browser says its target left the screen.
  test "back on the main screen, the card of Aqua's page says how Aqua stands by then", %{
    conn: conn,
    user: user
  } do
    step = List.last(Walkthrough.steps("first"))
    keep!(user, %{"walkthrough" => 9})
    view = desktop!(conn)
    assert shows?(view, step.unset)

    # Set up on its page meanwhile, and Settings closed.
    ctx = set_up_on_program!(user)
    known!(ctx, :signed_in)
    away = fn -> view |> with_target("#walkthrough") |> render_click("away", %{}) end
    away.()
    assert shows?(view, step)
    refute has_element?(view, "#walkthrough-title", "Let's set up Aqua")

    known!(ctx, :signed_out)
    away.()
    assert shows?(view, step.waits)

    # No press, so nothing moved and the step kept is the same.
    assert has_element?(view, ~s(#walkthrough[data-moves="0"]))
    assert kept(user) == 9

    # And opened anew, it says so from the start.
    known!(ctx, :signed_in)
    assert conn |> desktop!() |> shows?(step)
  end

  # What holds of every canvas and every tab, and no more.
  test "the cards say where New starts a workspace, and of a canvas what holds for each" do
    [_, _, threads, canvas | _] = Walkthrough.steps("first")
    assert threads.words =~ "press New (+) under Aqua."

    # One set of words, whatever Aqua's state: nothing in it is Aqua's work.
    assert canvas.title == "Every thread has a canvas"

    assert canvas.words ==
             "Things show up here as the thread goes. You can change it to another design."

    refute is_map_key(canvas, :waits) or is_map_key(canvas, :unset)
    refute List.last(Walkthrough.steps("first")).words =~ "each"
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
  # connects as after. Aqua's page is in four states, whose turns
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
        "/aqua" <> _part -> page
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

    # None of the set-up step's later turns is taken by a page still loading.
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
    # What the first person to take it called weird.
    weird = ~r/as you would to a person|in your own words|to think with/i

    for walk <- ["first", "aqua"],
        step <- Walkthrough.steps(walk),
        turn <-
          [step | step[:turns] || []] ++ List.wrap(step[:waits]) ++ List.wrap(step[:unset]),
        words = turn.title <> " " <> turn.words do
      PrismWeb.Vocabulary.refute_vocabulary(words)
      refute words =~ weird
    end
  end
end
