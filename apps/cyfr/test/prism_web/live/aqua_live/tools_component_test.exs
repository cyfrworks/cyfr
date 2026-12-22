# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give the Aqua crew listing; every other read is the
# local adapter's.
defmodule PrismWeb.AquaLive.ToolsComponentTest.UnreadableCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Aqua.Files.Path.crew_root()

  def list_typed(_actor, @crew), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

defmodule PrismWeb.AquaLive.ToolsComponentTest do
  # The page of what Aqua may use shows the soul's tools, the person's MCP
  # servers and the scrolls of the person's own athanor, and every write
  # lands there through the `aqua` tool. These drive the LiveView itself.
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage

  setup do
    tree!()
  end

  test "the person's browser setting stands beside the soul's capabilities, which leave the browser's actions to it",
       %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}

    {view, _html} = mount_permissions(conn, mine)
    switch = ~s([data-test="aqua-browser-switch"])

    # Not added, the header offers the one thing to do, Add it, and no
    # switch reads On beside it.
    refute has_element?(view, switch)

    assert has_element?(
             view,
             ~s([data-test="aqua-browser-add"] a[href*="programs?add=browser&"]),
             "Add Aqua's browser"
           )

    # The second, for work kept apart, is offered beside it.
    assert has_element?(
             view,
             ~s([data-test="aqua-browser-add-apart"] a[href*="programs?add=browser-apart"]),
             "Add the second browser"
           )

    # The setting decides the browser's own actions, so no checkbox offers
    # them; turning it on is the person's switch alone, so none offers
    # that either, and turning it off stays a tool the soul is offered.
    refute has_element?(view, ~s([phx-value-key="browser.open"]))
    refute has_element?(view, ~s([phx-value-key="browser.read"]))
    refute has_element?(view, ~s([phx-value-key="browser.turn_on"]))
    assert has_element?(view, ~s([phx-value-key="browser.turn_off"]))

    # The group's header says what a turn would have: Aqua's browser is not
    # added, and where to add it.
    browser = "#aqua-group-family-browser"

    # N19: ticked, turning it off reads as what Aqua may do, never as Aqua
    # already stopped.
    assert texts(
             view,
             browser <> ~s( [data-key="browser.turn_off"] [data-test="aqua-entry-name"])
           ) == ["Turn the browser setting off"]

    assert has_element?(view, browser <> " summary", "not added yet")

    assert has_element?(
             view,
             browser <> ~s( a[href*="programs?add=browser&"]),
             "Add it"
           )

    # Added, the switch stands for the setting, which is on.
    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: Opus.Programs.Definition.browser_name(),
        talk: "browser",
        home: "kept",
        command: "cyfr-browser",
        env: %{}
      })

    {view, _html} = mount_permissions(conn, mine)
    assert has_element?(view, switch <> ~s([aria-checked="true"]), "On")
    refute has_element?(view, browser <> " summary", "not added yet")

    # Off, the group has none of its entries on; on again, all of them.
    view |> element(switch) |> render_click()
    assert {:ok, false} = Aqua.BrowserSetting.allowed?(ctx)
    assert has_element?(view, switch <> ~s([aria-checked="false"]), "Off")

    settled(
      fn -> Enum.all?(entries(view, browser), fn {_key, on} -> not on end) end,
      "none of the browser's entries on"
    )

    view |> element(switch) |> render_click()
    assert {:ok, true} = Aqua.BrowserSetting.allowed?(ctx)
    assert has_element?(view, switch <> ~s([aria-checked="true"]))
    settled(fn -> Enum.all?(entries(view, browser), &elem(&1, 1)) end, "all of them on")
  end

  describe "Tool Permissions" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      {:ok, conn: conn, ctx: ctx, athanor: athanor}
    end

    # The part reads the soul alone: a crew whose listing the store cannot
    # give leaves what Aqua may use as it is.
    test "the panel stands on the soul's own read, whatever the crew's listing answers",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)

      Prima.Test.Env.put_app_env(
        :arca,
        :test_storage_adapter,
        PrismWeb.AquaLive.ToolsComponentTest.UnreadableCrew
      )

      {view, _html} = mount_permissions(conn)
      assert has_element?(view, "#aqua-may-use #aqua-tools-mode")
      refute view |> element("#aqua-tools") |> render() =~ "cannot be read right now"
    end

    # One part of Aqua's page and no page of its own: Settings' list has no
    # row for it, its search finds it by name and leads to it, opened (the
    # `AquaPage` hook's test), and the address it had is no page.
    test "it is a part of Aqua's page: no row of Settings' list, found by the search, its old address no page",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/settings")
      refute has_element?(view, "#settings-list a", "Tool Permissions")

      %{settings: parts} = PrismWeb.Nav.item("aqua")

      assert %{at: "#aqua-permissions", words: words} =
               Enum.find(parts, &(&1.label == "Tool Permissions"))

      assert "tools" in words and "scrolls" in words

      assert conn |> get(athanor_path("/aqua/tools")) |> response(404)
      refute PrismWeb.Nav.page?(athanor_path("/aqua/tools"))
      assert conn |> get(athanor_path("/settings/nothing-here")) |> response(404)
    end

    # Folded, the part says how it stands and nothing of it is read or
    # asked; the event an address that names it sends opens it, and never
    # folds it.
    test "it is folded with one line that says how it stands, and an address that names it opens it",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      stands = ~s(#aqua-permissions [data-test="permissions-stand"])
      press = ~s(#aqua-permissions [data-test="permissions-press"])

      settled(
        fn ->
          texts(view, stands) == ["Automatic: Aqua uses what is switched on without asking."]
        end,
        "how it stands"
      )

      assert has_element?(view, press <> ~s([aria-expanded="false"]), "Open")
      refute has_element?(view, "#aqua-may-use")

      for _twice <- 1..2 do
        render_hook(view, "permissions_open", %{})
        assert has_element?(view, press <> ~s([aria-expanded="true"]), "Close")
        assert has_element?(view, "#aqua-may-use #aqua-tools-mode")
        assert has_element?(view, "#aqua-may-use #aqua-scrolls")
        # Told once, behind the part's own reads.
        assert_push_event(view, "part_drawn", %{})
        refute has_element?(view, "#aqua-permissions [hidden] #aqua-may-use")
      end

      assert texts(view, stands) == ["Offered to Aqua and every crew member."]
      view |> element("#aqua-tools-mode-switch") |> render_click()

      # Folded, it stays drawn, so nothing typed or opened in it is lost,
      # and its line follows what was chosen in it.
      view |> element(press) |> render_click()

      settled(
        fn -> texts(view, stands) == ["Manual: Aqua asks first."] end,
        "the line follows the mode"
      )

      assert has_element?(view, press <> ~s([aria-expanded="false"]), "Open")
      assert has_element?(view, "#aqua-permissions [hidden] #aqua-may-use")
    end

    # The browser may name the part before the page's reads ran. What the
    # crew's read tells the page draws the steps above the part, so the
    # browser is told the part stands only after it. The page's callbacks
    # run here over this process's own mailbox, so the order is the queue's.
    test "the part an address named is said to stand after what the crew's read draws above it",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      socket = :sys.get_state(view.pid).socket

      send(self(), :the_crew_is_read)
      {:noreply, socket} = PrismWeb.AquaLive.handle_event("permissions_open", %{}, socket)

      assert_received :the_crew_is_read
      send(self(), :what_it_tells_the_page)

      {:noreply, _socket} = hand_on(:reads_out, socket)
      assert next_of([:what_it_tells_the_page, :drawn]) == :what_it_tells_the_page
      assert next_of([:what_it_tells_the_page, :drawn]) == :drawn
    end

    test "S32 with just the second browser added the person can turn it off",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: Opus.Programs.Definition.browser_name(:apart),
          talk: "browser",
          home: "kept",
          command: "cyfr-browser",
          env: %{}
        })

      assert {:ok, true} = Aqua.BrowserSetting.allowed?(ctx)
      assert {:ok, _} = Opus.Browser.row(ctx.instance, ctx.athanor_id, :apart)
      {view, _} = mount_permissions(conn)

      assert has_element?(
               view,
               ~s(#aqua-group-family-browser a[href*="programs?add=browser&"]),
               "Add it"
             )

      assert has_element?(view, ~s([phx-click="browser_set"]))
      view |> element(~s([phx-click="browser_set"])) |> render_click()
      assert {:ok, false} = Aqua.BrowserSetting.allowed?(ctx)
    end

    # A box ticked offers the soul the tool, and every crew member with
    # it; cleared, it takes it off. The provider's own search is the
    # Search group's switch on the same list.
    test "a checkbox offers the soul a tool and takes it off again; a crew member holds none",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_permissions(conn)
      {:ok, before} = get_agent(ctx, "aqua")
      refute "storage.write" in before["tools"]
      assert "native_search" in before["tools"]

      for {key, during, box, on} <- [
            {"storage.write", Enum.sort(["storage.write" | before["tools"]]),
             ~s(#aqua-may-use input[phx-click=editor_toggle_capability][phx-value-key="storage.write"]),
             "[checked]"},
            {"native_search", before["tools"] -- ["native_search"],
             "#aqua-may-use #aqua-group-search-switch", ~s([aria-checked="true"])}
          ] do
        ticked? = key in before["tools"]
        assert has_element?(view, box <> on) == ticked?

        view |> element(box) |> render_click()
        assert {:ok, %{before | "tools" => during}} == get_agent(ctx, "aqua")
        assert {:ok, %{"tools" => ^during}} = get_agent(ctx, "explorer")

        settled(
          fn -> has_element?(view, box <> on) == not ticked? end,
          "#{key}'s switch after the first click"
        )

        view |> element(box) |> render_click()
        assert {:ok, before} == get_agent(ctx, "aqua")

        settled(
          fn -> has_element?(view, box <> on) == ticked? end,
          "#{key}'s switch after the second click"
        )
      end

      # A crew member's own write is refused.
      html =
        view
        |> with_target("#aqua-tools")
        |> render_click("editor_toggle_capability", %{
          "name" => "explorer",
          "key" => "storage.list",
          "on" => "true"
        })

      assert html =~ "A crew member is offered the soul&#39;s tools and has none of its own"
      assert {:ok, before} == get_agent(ctx, "aqua")
    end

    # A person reads what an action does, never the operation's id.
    test "a permission shows its action's declared title", %{conn: conn} do
      {view, _html} = mount_permissions(conn)

      row =
        "#aqua-may-use label:has([phx-value-key='aqua.skill_create']) [data-test=aqua-entry-name]"

      labels =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(row)
        |> LazyHTML.text()
        |> String.trim()

      assert labels == Aqua.action_title("aqua", "skill_create")
      refute texts(view, "#aqua-may-use label") |> Enum.any?(&(&1 == "aqua.skill_create"))
    end

    test "a tools edit lands on the list as it is now, not on the copy the page loaded",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_permissions(conn)
      {:ok, %{"tools" => shipped}} = get_agent(ctx, "aqua")

      # Another member's edit, after this page read the soul.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["vault.list"]
        })

      # A toggle on the soul's card keeps it…
      view
      |> with_target("#aqua-tools")
      |> render_click("editor_toggle_capability", %{
        "name" => "aqua",
        "key" => "storage.write",
        "on" => "true"
      })

      want = Enum.sort(["storage.write", "vault.list" | shipped])
      assert {:ok, %{"tools" => ^want}} = get_agent(ctx, "aqua")

      # …and another, after yet another edit, keeps both.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["vault.get"]
        })

      view
      |> with_target("#aqua-tools")
      |> render_click("editor_toggle_capability", %{
        "name" => "aqua",
        "key" => "storage.write",
        "on" => "false"
      })

      want = Enum.sort(["vault.get", "vault.list" | shipped])
      assert {:ok, %{"tools" => ^want}} = get_agent(ctx, "aqua")
    end

    # A turn runs execution.run as a launch (`Aqua.Launch`), not in a
    # running chain: the Execution group offers it, on as the soul ships
    # it, and switching it off takes it off the soul's list.
    test "the Execution group lists Run execution, on as the soul ships it, and switching it " <>
           "off is saved",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      {:ok, %{"tools" => shipped} = before} = get_agent(ctx, "aqua")
      assert "execution.run" in shipped

      {view, _html} = mount_permissions(conn)
      group = "#aqua-group-family-execution"
      run = group <> ~s( [data-key="execution.run"])

      assert texts(view, run <> ~s( [data-test="aqua-entry-name"])) == ["Run execution"]
      assert {"execution.run", true} in entries(view, group)

      view |> element(entry_box(group, "execution.run")) |> render_click()
      assert {:ok, %{before | "tools" => shipped -- ["execution.run"]}} == get_agent(ctx, "aqua")

      settled(
        fn -> {"execution.run", false} in entries(view, group) end,
        "Run execution's switch off"
      )
    end

    # Each MCP server of the athanor is a group of its own: its tools, then
    # its resources and its prompts, off until the person switches them on
    # there, one entry or the whole group in one update; an entry that
    # cannot be handed says why, and a server that does not answer says so
    # once, its entries already on the list still there to switch off.
    test "each MCP server is a group of its own, its offerings off until switched on there",
         %{conn: conn, ctx: ctx} do
      # Aqua as setup leaves it: shipped, with the list it ships with,
      # which every switch here moves past.
      aqua_shipped!(ctx)
      {view, _html} = mount_permissions(conn)

      assert has_element?(
               view,
               ~s(#aqua-may-use [data-test="aqua-no-servers"] a[href$="/mcp-servers"]),
               "MCP servers"
             )

      # An underlined link ends at its last letter, not at a space after it.
      assert view
             |> element(~s(#aqua-may-use [data-test="aqua-no-servers"] a[href$="/mcp-servers"]))
             |> render() =~ ">MCP servers</a>"

      Cyfr.Test.Sandbox.end_views()

      offering_server!(ctx, "docs", ~w(search fetch two__parts))
      offering_server!(ctx, "quiet", [], silent: true)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["quiet:ask"]
        })

      {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      docs = "#aqua-group-server-docs"
      quiet = "#aqua-group-server-quiet"

      # Each server's name stands before it answers.
      {view, _html} = mount_permissions(conn)
      assert has_element?(view, docs, "docs")
      assert has_element?(view, quiet, "quiet")
      render_async(view, 5_000)

      assert entries(view, docs) == [
               {"docs:fetch", false},
               {"docs:search", false},
               {"docs:two__parts", false},
               {"docs:@resources", false},
               {"docs:@prompts", false}
             ]

      assert has_element?(view, docs <> ~s( [data-key="docs:@resources"]), "Resources")
      assert has_element?(view, docs <> ~s( [data-key="docs:@prompts"]), "Prompts")
      assert has_element?(view, docs <> ~s(-switch[aria-checked="false"]))

      assert has_element?(view, quiet <> ~s([data-state="silent"]), "quiet did not answer")
      assert has_element?(view, quiet <> " button[phx-click=offerings_again]", "Ask again")
      assert entries(view, quiet) == [{"quiet:ask", true}]

      # One entry switched on writes the one list, and one whose name no
      # model can be given says why once the page has asked again.
      view |> element(entry_box(docs, "docs:two__parts")) |> render_click()
      assert {:ok, %{"tools" => with_one}} = get_agent(ctx, "aqua")
      assert with_one == Enum.sort(["docs:two__parts" | before])

      settled(
        fn ->
          render_async(view, 5_000)

          has_element?(
            view,
            docs <>
              ~s( [data-key="docs:two__parts"] [data-test="aqua-not-handed"][data-reason="name"])
          )
        end,
        "the reason a turn would give"
      )

      assert has_element?(view, docs <> ~s(-switch[aria-checked="mixed"]))

      # The group's switch adds the rest in one update, then takes them all
      # off in one more.
      everything = ~w(docs:@prompts docs:@resources docs:fetch docs:search docs:two__parts)
      updates = aqua_updates(ctx)
      view |> element(docs <> "-switch") |> render_click()
      assert {:ok, %{"tools" => all_on}} = get_agent(ctx, "aqua")
      assert all_on == Enum.sort(everything ++ before)
      settled(fn -> aqua_updates(ctx) == updates + 1 end, "one update")

      settled(
        fn -> has_element?(view, docs <> ~s(-switch[aria-checked="true"])) end,
        "the group on"
      )

      view |> element(docs <> "-switch") |> render_click()
      assert {:ok, %{"tools" => ^before}} = get_agent(ctx, "aqua")
      settled(fn -> aqua_updates(ctx) == updates + 2 end, "one more update")

      # The silent server's entry is still switched off from its group.
      view |> element(entry_box(quiet, "quiet:ask")) |> render_click()
      assert {:ok, %{"tools" => without}} = get_agent(ctx, "aqua")
      assert without == before -- ["quiet:ask"]
      Cyfr.Test.Sandbox.end_views()
    end

    # The soul's tools mode heads what Aqua may use: automatic while the
    # soul's file sets none, and a press writes manual into it, which a
    # page opened afterwards reads. No crew member's card carries one.
    test "the tools mode heads it, reads automatic when none is set, " <>
           "and a press writes manual",
         %{conn: conn} do
      {view, html} = mount_permissions(conn)
      mode = "#aqua-may-use #aqua-tools-mode"

      assert has_element?(view, mode <> ~s([data-mode="automatic"]))
      assert has_element?(view, mode <> ~s( [role="switch"][aria-checked="false"]), "Automatic")

      # At the head of the list, before every group of it, and nowhere else.
      {at, _} = :binary.match(html, ~s(id="aqua-tools-mode"))
      {group, _} = :binary.match(html, ~s(id="aqua-group-))
      assert at < group
      refute has_element?(view, ~s([id^="aqua-card-"] #aqua-tools-mode))

      view |> element("#aqua-tools-mode-switch") |> render_click()
      assert has_element?(view, mode <> ~s([data-mode="manual"]))

      # Written into the soul's file: a page opened now reads it.
      {fresh, _html} = mount_permissions(conn)
      assert has_element?(fresh, mode <> ~s([data-mode="manual"]))
      assert has_element?(fresh, mode <> ~s( [role="switch"][aria-checked="true"]), "Manual")
    end

    # The switches bind what reaches a brain through CYFR: a program
    # brain's own tools and setup are its program's, which its driver
    # allows, so the header does not claim them. Manual's line says what
    # `Aqua.Loop.Policy` does: an offered call asks first unless a standing
    # answer covers it, and a `ui` call, which only shows something, never
    # asks.
    test "it says its switches bind CYFR's tools and servers, " <>
           "and Manual says which calls it asks before",
         %{conn: conn} do
      {view, _html} = mount_permissions(conn)

      assert has_element?(
               view,
               "#aqua-may-use p",
               "These switches bind CYFR's tools and your MCP servers, not a program's own " <>
                 "tools or setup."
             )

      # The part says its title and whom it is for once.
      text =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#aqua-permissions")
        |> LazyHTML.text()

      assert length(String.split(text, "Tool Permissions")) == 2
      assert length(String.split(text, "Offered to Aqua and every crew member.")) == 2

      view |> element("#aqua-tools-mode-switch") |> render_click()

      assert has_element?(
               view,
               "#aqua-tools-mode p",
               "Manual: Aqua asks first, unless your answer for that " <>
                 "tool stands or the call only shows you something."
             )
    end

    # A no on a card binds the reagent that asked, never the program a
    # member runs on: said once, with the place that does limit it.
    test "it says a program can still reach a host a card refused, and " <>
           "where its hosts are set",
         %{conn: conn} do
      {view, _html} = mount_permissions(conn)

      assert has_element?(
               view,
               "#aqua-may-use p",
               "A program can still reach a host you said no to on a card. To limit that, set " <>
                 "its Hosts in Programs, under Settings."
             )
    end

    # An Always given on a card for one of Aqua's own tools stands for every
    # later turn: the person sees it where the tools are turned on and off,
    # and removes it there.
    test "an answer that stands for one of Aqua's tools is listed under the tools mode and " <>
           "removed there",
         %{conn: conn} do
      {view, _html} = mount_permissions(conn)
      refute has_element?(view, ~s([data-test="aqua-answers"]))

      ctx = :sys.get_state(view.pid).socket.assigns.context

      step = %{
        turn_id: "trn_aqua_answers",
        step_id: "stp_1",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second)
      }

      request = %{
        line: {:tool, "notes.pin"},
        summary: "Aqua asks to call notes.pin",
        operation: "notes.pin",
        masked: false,
        request_digest: String.duplicate("a", 64)
      }

      {:pending, ref} = Sanctum.Questions.ask_step(%{ctx | origin: :interactive}, step, request)

      {:ok, always} =
        Prima.Question.Answer.decode(%{
          "effect" => "allow",
          "lasts" => "always",
          "covers" => "this_caller"
        })

      {:ok, _} = Sanctum.Questions.answer(ctx, ref, always)

      {fresh, _html} = mount_permissions(conn)
      row = ~s(#aqua-tools-mode [data-test="aqua-answer"][data-line="tool notes.pin"])
      assert has_element?(fresh, row, "notes.pin")
      assert has_element?(fresh, row, "Always allowed")

      fresh |> element(row <> " button", "Remove") |> render_click()
      refute has_element?(fresh, row)
      assert {:ok, %{answers: []}} = Sanctum.Questions.answers(ctx)
    end

    # A switch writes only a key this page lists for the athanor, and
    # means what the person chose: a press in a tab that still shows the
    # old state is the same choice, not its undoing.
    test "a switch writes only what the page lists, set to what the person chose",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      {view, _html} = mount_permissions(conn)
      {other, _html} = mount_permissions(conn)

      view
      |> with_target("#aqua-tools")
      |> render_click("editor_toggle_capability", %{
        "name" => "aqua",
        "key" => "absent:read",
        "on" => "true"
      })

      assert {:ok, %{"tools" => ^before}} = get_agent(ctx, "aqua")

      search = "#aqua-group-search-switch"
      on? = "native_search" in before
      view |> element(search) |> render_click()
      other |> element(search) |> render_click()
      assert {:ok, %{"tools" => after_both}} = get_agent(ctx, "aqua")
      assert "native_search" in after_both == not on?
      Cyfr.Test.Sandbox.end_views()
    end

    # Each server's group fills in as its own answer comes: one held server
    # keeps no answered one waiting, and a write meanwhile asks it no
    # second time.
    test "an answered server's group fills in while another is still asked",
         %{conn: conn, ctx: ctx} do
      {:ok, hold} = Agent.start_link(fn -> true end)
      offering_server!(ctx, "docs", ["search"])
      offering_server!(ctx, "held", ["read"], hold: hold)
      docs = "#aqua-group-server-docs"
      held = "#aqua-group-server-held"

      {view, _html} = mount_permissions(conn)
      assert_receive {:holding, "held", stub}, 5_000

      settled(
        fn ->
          has_element?(view, docs <> ~s([data-state="answered"] [data-key="docs:search"]))
        end,
        "docs answered while held is asked"
      )

      assert has_element?(view, held <> ~s([data-state="asking"]))

      view |> element(entry_box(docs, "docs:search")) |> render_click()
      settled(fn -> has_element?(view, entry_box(docs, "docs:search") <> "[checked]") end, "on")
      assert has_element?(view, held <> ~s([data-state="asking"]))
      refute_received {:holding, "held", _second}

      :ok = Agent.update(hold, fn _ -> false end)
      send(stub, :go)

      settled(
        fn -> has_element?(view, held <> ~s([data-state="answered"] [data-key="held:read"])) end,
        "held answered"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # A judgement asked while the one before still reads replaces it: the
    # page shows the newer one's answer and the older one runs to its end
    # unharmed. The older is held holding the connection, as in a read,
    # while the page takes the answer that asks the newer; the page's
    # context stays fresh, so it reads nothing on the way to asking.
    test "a judgement asked while the one before still reads shows its own answer, and the page stands",
         %{conn: conn, ctx: ctx} do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)
      {:ok, hold} = Agent.start_link(fn -> true end)
      offering_server!(ctx, "docs", ["two__parts"])
      offering_server!(ctx, "held", ["two__parts"], hold: hold)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["docs:two__parts", "held:two__parts"]
        })

      reason = ~s( [data-test="aqua-not-handed"][data-reason="name"])
      docs = ~s(#aqua-group-server-docs [data-key="docs:two__parts"]) <> reason
      held = ~s(#aqua-group-server-held [data-key="held:two__parts"]) <> reason

      {view, _html} = mount_permissions(conn)
      assert_receive {:holding, "held", stub}, 5_000
      settled(fn -> has_element?(view, docs) end, "docs judged")

      {:ok, armed} = Agent.start_link(fn -> true end)
      pause_first_judgement(armed)
      view |> with_target("#aqua-tools") |> render_click("offerings_again", %{})
      assert_receive {:judging, first}, 5_000

      # The page is held while held's answer reaches it, and the first
      # judgement takes the connection before the page reads that answer.
      :ok = :sys.suspend(view.pid)
      :ok = Agent.update(hold, fn _ -> false end)
      send(stub, :go)
      settled(fn -> update_queued?(view.pid) end, "held's answer queued")
      send(first, :hold)
      assert_receive {:holding_connection, ^first}, 5_000
      :ok = :sys.resume(view.pid)
      render(view)
      send(first, :go)

      settled(fn -> has_element?(view, held) end, "the second judgement")
      assert Process.alive?(view.pid)
      assert has_element?(view, docs)
      Cyfr.Test.Sandbox.end_views()
    end

    # A switch pressed takes no other press while its write is under way,
    # and the answer to the press already shows the write: a second press
    # means what the person sees then, never the state before the first.
    test "a pressed switch shows its write in the answer to the press, and takes no press meanwhile",
         %{conn: conn, ctx: ctx} do
      offering_server!(ctx, "docs", ["search", "fetch"])
      switch = "#aqua-group-server-docs-switch"
      {view, _html} = mount_permissions(conn)

      settled(
        fn -> has_element?(view, "#aqua-group-server-docs[data-state=answered]") end,
        "docs"
      )

      assert has_element?(view, switch <> "[phx-disable-with]")

      assert has_element?(
               view,
               entry_box("#aqua-group-server-docs", "docs:search") <> "[phx-disable-with]"
             )

      answered =
        view
        |> element(switch)
        |> render_click()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(switch <> ~s([aria-checked="true"][phx-value-on="false"]))

      assert Enum.count(answered) == 1
      Cyfr.Test.Sandbox.end_views()
    end

    # A server turned off is asked nothing and offers nothing to switch on:
    # what the list names of it stays, to be switched off, while another
    # server is still being asked.
    test "a server turned off after it answered offers only what is on, to switch off",
         %{conn: conn, ctx: ctx} do
      {:ok, hold} = Agent.start_link(fn -> true end)
      offering_server!(ctx, "docs", ["search", "fetch"])
      offering_server!(ctx, "held", ["read"], hold: hold)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["docs:search"]
        })

      docs = "#aqua-group-server-docs"
      {view, _html} = mount_permissions(conn)
      settled(fn -> has_element?(view, docs <> ~s([data-state="answered"])) end, "answered")

      {:ok, _} =
        Arca.ConnectionStorage.update(Sanctum.Context.actor(ctx), "docs", %{enabled: false})

      send(view.pid, {:refresh, :tools})
      settled(fn -> has_element?(view, docs <> ~s([data-state="off"])) end, "turned off")
      assert entries(view, docs) == [{"docs:search", true}]

      # A connection is turned on in its own row, on the MCP servers page.
      assert has_element?(
               view,
               docs <> ~s( [data-test="aqua-group-state"] a[href$="/mcp-servers?name=docs"]),
               "MCP servers"
             )

      assert has_element?(
               view,
               docs <> " summary",
               "turned off, 1 entry kept on for when it is back"
             )

      :ok = Agent.update(hold, fn _ -> false end)
      for {:holding, "held", stub} <- drain_holding(), do: send(stub, :go)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a single refresh on each kind of server notice", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_permissions(conn)
      assert has_element?(view, "#aqua-may-use")
      pid = view.pid

      session = :trace.session_create(:review_counts, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, pid, true, [:call])
      :trace.function(session, {PrismWeb.Ops, :call_tool, 3}, true, [])
      :trace.function(session, {Aqua, :model_status, 2}, true, [])
      agent = Sanctum.Context.actor(ctx)

      for {topic, notice, expected} <- [
            {Cyfr.Bus.connections(agent), Cyfr.Bus.Connections.new(agent, :changed),
             ["connections.list", "programs.list"]},
            {Cyfr.Bus.program_rows(agent), Cyfr.Bus.ProgramRows.new(agent, :changed),
             ["connections.list", "programs.list"]}
          ] do
        :ok = Cyfr.Bus.broadcast(agent, topic, notice)
        render(view)
        render(view)
        marker = :trace.delivered(session, pid)
        assert_receive {:trace_delivered, ^pid, ^marker}, 2_000

        calls =
          for {:trace, ^pid, :call, {mod, fun, [context, op | _]}} <-
                elem(Process.info(self(), :messages), 1) do
            assert context.athanor_id == ctx.athanor_id
            assert context.user_id == ctx.user_id
            assert context.instance.id == ctx.instance.id
            if {mod, fun} == {Aqua, :model_status}, do: :model_status, else: op
          end

        # A program's row moves how Aqua stands too, which the page reads
        # for itself: the servers' rows are read once either way.
        servers = Enum.filter(calls, &(&1 in expected))
        assert servers == expected
        if notice.__struct__ == Cyfr.Bus.Connections, do: assert(calls == expected)

        for _ <- calls do
          assert_receive {:trace, ^pid, :call, _}, 1_000
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # N3: a page left open hears a server removed, on the topics that
    # announce it, a connection's and a program row's, and says the
    # server's entries still on the list are no longer here, without a
    # reload.
    test "a page left open says a removed server's tools are no longer here",
         %{conn: conn, ctx: ctx} do
      offering_server!(ctx, "docs", ["search", "fetch"])
      offering_server!(ctx, "more", ["read"])

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["docs:search", "more:read"]
        })

      docs = "#aqua-group-server-docs"
      more = "#aqua-group-server-more"
      {view, _html} = mount_permissions(conn)
      settled(fn -> has_element?(view, docs <> ~s([data-state="answered"])) end, "answered")
      settled(fn -> has_element?(view, more <> ~s([data-state="answered"])) end, "answered")

      # Removed through its operation, which says so on the connections'
      # topic.
      assert {:ok, %{deleted: "docs"}} =
               Opus.ToolServers.Provider.handle("connections", ctx, %{
                 "action" => "delete",
                 "name" => "docs"
               })

      settled(fn -> has_element?(view, docs <> ~s([data-state="gone"])) end, "docs gone")
      assert has_element?(view, docs <> " summary", "no longer here")
      assert entries(view, docs) == [{"docs:search", true}]

      # A program row's notice is heard the same way.
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = Arca.ConnectionStorage.delete(actor, "more")

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.program_rows(actor),
        Cyfr.Bus.ProgramRows.new(actor, :changed)
      )

      settled(fn -> has_element?(view, more <> ~s([data-state="gone"])) end, "more gone")
      Cyfr.Test.Sandbox.end_views()
    end

    # A group's switch sets what the list can hold; an entry the list
    # cannot name says why on its own line, and a name that holds what
    # reads as a thread's mark is each turn's to decide. Each server entry
    # carries its kind.
    test "a group's switch sets what the list can hold, and each entry that cannot says why",
         %{conn: conn, ctx: ctx} do
      marked = "cyfr-AAAAAAAAAAAAAAAA"
      offering_server!(ctx, "ns", ["read", "ns:read", marked])

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["ns:" <> marked]
        })

      {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      group = "#aqua-group-server-ns"
      {view, _html} = mount_permissions(conn)

      settled(
        fn ->
          render_async(view, 5_000)
          has_element?(view, group <> ~s( [data-key="ns:#{marked}"] [data-reason="per_thread"]))
        end,
        "each turn decides"
      )

      unlistable = group <> ~s( [data-key="ns:ns:read"])
      assert has_element?(view, unlistable <> " input[disabled]")
      assert has_element?(view, unlistable <> ~s( [data-reason="unlistable"]))
      assert has_element?(view, group <> ~s( [data-key="ns:read"]), "Tool")
      assert has_element?(view, group <> ~s( [data-key="ns:@resources"]), "Resources")

      view |> element(group <> "-switch") |> render_click()
      assert {:ok, %{"tools" => after_switch}} = get_agent(ctx, "aqua")
      assert after_switch == Enum.sort(before ++ ~w(ns:@prompts ns:@resources ns:read))
      Cyfr.Test.Sandbox.end_views()
    end
  end

  # `name`, an MCP server of the athanor's over HTTP that declares tools,
  # resources and prompts and lists `tools` by name: a connection. Silent,
  # it answers nothing, and its client gives up on it after half a second.
  # Held, while the Agent `:hold` holds true, each
  # request tells the test `{:holding, name, pid}` and waits for `:go`.
  defp offering_server!(ctx, name, tools, opts \\ []) do
    stub = Cyfr.Test.HTTPStub.open()
    silent? = Keyword.get(opts, :silent, false)
    hold = Keyword.get(opts, :hold)
    test = self()

    Cyfr.Test.HTTPStub.stub(stub, "POST", "/" <> name, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      if hold && Agent.get(hold, & &1) do
        send(test, {:holding, name, self()})
        receive do: (:go -> :ok)
      end

      if silent? do
        # Past the client's half second, so it never reads this.
        receive do: (:never -> :ok), after: (2_000 -> :ok)
        Plug.Conn.resp(conn, 503, "")
      else
        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}, "resources" => %{}, "prompts" => %{}}}

            "tools/list" ->
              %{
                "tools" =>
                  for(
                    tool <- tools,
                    do: %{
                      "name" => tool,
                      "description" => "The #{tool} of #{name}.",
                      "inputSchema" => %{"type" => "object"}
                    }
                  )
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end
    end)

    {:ok, _} =
      Arca.ConnectionStorage.insert(
        Sanctum.Context.actor(ctx),
        Map.merge(
          %{cap: 0, name: name, url: "http://127.0.0.1:#{stub.port}/#{name}"},
          if(silent?, do: %{timeout_ms: 500}, else: %{})
        )
      )

    on_exit(fn ->
      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        name,
        ctx.athanor_id
      )
    end)
  end

  # The first judgement task to read once `armed` holds true tells the
  # test, between two of its reads, and waits: `:hold` has it take the
  # connection and hold it until `:go`, as a read under way holds it.
  defp pause_first_judgement(armed) do
    test = self()
    handler = "aqua-judgement-pause-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, _meta, _config ->
          if judging?() and not Arca.Repo.in_transaction?() and
               Agent.get_and_update(armed, &{&1, false}) do
            send(test, {:judging, self()})

            receive do
              :hold ->
                Arca.Repo.checkout(fn ->
                  send(test, {:holding_connection, self()})
                  receive do: (:go -> :ok)
                end)
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp judging? do
    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)

    Enum.any?(frames, fn {module, fun, _arity, _location} ->
      module == PrismWeb.AquaLive.ToolsComponent and
        String.starts_with?(Atom.to_string(fun), "-judge/")
    end)
  end

  # Whether a component update waits in the page's mailbox.
  defp update_queued?(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:phoenix, :send_update, _}, &1))
  end

  # The held requests a scripted server has told the test of so far.
  defp drain_holding(held \\ []) do
    receive do
      {:holding, _name, _stub} = holding -> drain_holding([holding | held])
    after
      0 -> held
    end
  end

  # The person's writes of an agent file through the `aqua` tool so far.
  defp aqua_updates(ctx) do
    {:ok, decisions} = Arca.DecisionLog.list(Sanctum.Context.actor(ctx), limit: 500)
    Enum.count(decisions, &(&1.tool == "aqua" and &1.action == "update"))
  end

  # The page's own message, handled as the page would once it is its turn;
  # none waiting is one the page does not send.
  defp hand_on(message, socket) do
    assert_received ^message
    PrismWeb.AquaLive.handle_info(message, socket)
  end

  # The first of `messages` the mailbox holds, in its order.
  defp next_of(messages) do
    receive do
      message when is_atom(message) ->
        if message in messages, do: message, else: next_of(messages)
    after
      0 -> nil
    end
  end
end
