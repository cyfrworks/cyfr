# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersRunsTest do
  @moduledoc """
  The pages that act on runs, feeds, programs and connections read a
  completed act's answer by what its entry requires: handed the least
  answer each tool's declaration allows (`Cyfr.Test.LeastAnswers`), each
  still shows the act done.
  """

  use PrismWeb.ConnCase, async: false

  alias Cyfr.Test.LeastAnswers

  # How long a test waits for a call's answer to reach the page.
  @answered_ms 5_000

  setup %{conn: conn} do
    user = test_user()
    {:ok, conn: log_in_user(conn, user), user: user, athanor: seated_athanor()}
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # What the page's flash of `kind` shows.
  defp shown(view, kind, text) do
    flash = "#flash-#{kind}"

    assert has_element?(view, flash, text),
           if(has_element?(view, flash), do: view |> element(flash) |> render(), else: "no flash")
  end

  # The event pressed and its call's answer taken by the page.
  defp pressed(view, event, params) do
    render_click(view, event, params)
    render_async(view, @answered_ms)
  end

  # A toggle's call: the page says it is out, and once the answer is taken
  # it says so no more and shows no error.
  defp toggled(view, name, working) do
    for enabled <- ["true", "false"] do
      assert render_click(view, "toggle_enabled", %{"name" => name, "enabled" => enabled}) =~
               "abling #{name}…"

      render_async(view, @answered_ms)
      refute has_element?(view, ~s([data-test="#{working}"]))
      refute has_element?(view, "#flash-error")
    end
  end

  # A row of `storage` stored for `user` in `athanor`, listed (under the
  # page's `listed` assign) and read by the page at `path`, its form open
  # on it.
  defp editing(conn, {path, listed}, athanor, user, storage, row) do
    actor =
      Sanctum.Context.actor(
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: user.user_id,
          athanor_id: athanor.id,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )
      )

    {:ok, _} = storage.insert(actor, Map.put(row, :cap, 0))
    {view, _html} = mount_athanor(conn, path, athanor)

    Prima.Test.Wait.wait_until(
      fn -> Enum.any?(assigns(view)[listed], &(&1[:name] == row.name)) end,
      @answered_ms,
      "the page lists the row"
    )

    render_click(view, "toggle_expand", %{"name" => row.name})

    Prima.Test.Wait.wait_until(
      fn -> match?(%{name: _}, assigns(view).detail) end,
      @answered_ms,
      "the page reads the row's details"
    )

    render_click(view, "edit", %{"name" => row.name})
    view
  end

  describe "the programs page" do
    setup %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      {:ok, view: view}
    end

    test "each act answered its least answer says it is done", %{view: view} do
      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        pressed(view, "test", %{"name" => "gh"})
        shown(view, "info", "Test gh: ready")

        pressed(view, "refresh", %{"name" => "gh"})
        shown(view, "info", "Refreshed gh.")

        pressed(view, "restart", %{"name" => "gh"})
        shown(view, "info", "Restarted gh: ready")

        pressed(view, "reset_home", %{"name" => "gh", "id" => "prg_1"})
        shown(view, "info", "Emptied gh's folder.")

        # The line beside a brain's row: the list the page reads again
        # after the call is the least one, so no row draws it.
        pressed(view, "upgrade", %{"name" => "gh", "id" => "prg_1", "epoch" => "1"})
        assert assigns(view).lines["prg_1"] == "Installed x"

        toggled(view, "gh", "programs-working")

        pressed(view, "delete", %{"name" => "gh", "id" => "prg_1"})
        shown(view, "info", "'gh' removed.")

        pressed(view, "add_program", %{
          "name" => "gh",
          "command" => "gh-server",
          "talk" => "terminal"
        })

        shown(view, "info", "'gh' added (ready).")

        # A change of a row read: its hosts, saved.
        pressed(view, "toggle_expand", %{"name" => "x"})
        pressed(view, "set_hosts", %{"name" => "x", "hosts" => "api.example.com"})
        shown(view, "info", "The program's hosts are saved; its next start resolves them.")

        render_click(view, "open", %{"name" => "gh"})
        render_async(view, @answered_ms)
        assert assert_patch(view) =~ "x"
      end)
    end

    test "a program's save answered its least answer says it is saved",
         %{conn: conn, athanor: athanor, user: user} do
      view =
        editing(conn, {"/programs", :servers}, athanor, user, Arca.ProgramStorage, %{
          name: "gh",
          talk: "terminal",
          command: "gh-server"
        })

      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        pressed(view, "add_program", %{"name" => "gh", "command" => "gh-server --v2"})
      end)

      shown(view, "info", "'gh' saved (ready).")
    end

    # The terminal Set up opens on this page stands in its window under
    # the session the least answer named.
    test "a Set up terminal's open answered its least answer shows that session's terminal",
         %{view: view} do
      render_click(view, "set_up", %{"program" => "claude-code"})

      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        view |> with_target("#set-up") |> render_click("own_terminal", %{})

        Prima.Test.Wait.wait_until(
          fn -> has_element?(view, ~s(#set-up-window [id$="-screen"][data-session="x"])) end,
          @answered_ms,
          "the window shows the terminal"
        )
      end)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the MCP servers page" do
    setup %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)
      {:ok, view: view}
    end

    test "each act on a connection answered its least answer says it is done", %{view: view} do
      LeastAnswers.serve(Opus.ToolServers.Provider, fn ->
        pressed(view, "add", %{"name" => "relay", "target" => "https://relay.example/mcp"})
        shown(view, "info", "'relay' added (ready).")

        pressed(view, "test", %{"name" => "relay"})
        shown(view, "info", "Test relay: ready")

        pressed(view, "refresh", %{"name" => "relay"})
        shown(view, "info", "Refreshed relay.")

        toggled(view, "relay", "mcp-working")

        pressed(view, "delete", %{"name" => "relay", "id" => "cnx_1"})
        shown(view, "info", "'x' removed.")
      end)
    end

    # An Edit stands on a row the page listed and read; only the save is
    # answered its least answer.
    test "a connection's save answered its least answer says it is saved",
         %{conn: conn, athanor: athanor, user: user} do
      view =
        editing(conn, {"/mcp-servers", :rows}, athanor, user, Arca.ConnectionStorage, %{
          name: "notion",
          url: "https://mcp.notion.example",
          enabled: false
        })

      LeastAnswers.serve(Opus.ToolServers.Provider, fn ->
        pressed(view, "save_connection", %{
          "url" => "https://mcp.notion.example/v2",
          "headers" => ""
        })
      end)

      shown(view, "info", "'notion' saved (ready).")
    end

    test "a program added from a command, answered its least answer, says it is added",
         %{view: view} do
      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        pressed(view, "add", %{"name" => "gh", "target" => "npx -y gh-server"})
        shown(view, "info", "'gh' added (ready).")
      end)
    end
  end

  test "the executions page says a cancel answered its least answer is done", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/executions")

    LeastAnswers.serve(Opus.Provider, fn ->
      render_click(view, "cancel", %{"id" => "exec_least"})
    end)

    shown(view, "info", "The run was cancelled.")
  end

  test "the schedules page says a feed removal answered its least receipt is done, by its name",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/schedules")

    LeastAnswers.serve(Opus.Providers.Feed, fn ->
      render_click(view, "remove_feed", %{"binding" => "feed_least"})
    end)

    shown(view, "info", "Removed the feed x")
  end

  test "the settings page says a disk removal answered its least answer, in the owner's words" do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    {:ok, own} =
      Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), ops.user_id)

    {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/people", own)

    LeastAnswers.serve(Opus.Programs.Operations, fn ->
      render_click(view, "door_remove_disk", %{"person" => "usr_least"})

      Prima.Test.Wait.wait_until(
        fn -> assigns(view).removing_disk == nil end,
        @answered_ms,
        "the page hears the removal's answer"
      )
    end)

    # In the row it was about, or at Blocked's head while no row is its.
    assert %{kind: :said, lines: ["x"], section: :blocked} = assigns(view).answer
    assert has_element?(view, ~s(#blocked [data-test="row-answer"]), "x")
  end

  describe "the entry page" do
    setup %{conn: conn, athanor: athanor} do
      ctx = %{Sanctum.TestContext.local(:prism) | athanor_id: athanor.id}
      Cyfr.Test.SeedBundle.isolate!()

      {:ok, _} =
        Arca.Test.UnitFixtures.ship_bytes!(ctx, Cyfr.Test.Guests.wasm(:reagent), %{
          name: "run-probe",
          version: "0.1.0",
          description: "answers every call but a trap",
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        })

      {view, _html} = mount_athanor(conn, "/compendium/r:local.run-probe:0.1.0", athanor)
      {:ok, view: view}
    end

    test "a run answered its least answer shows the run done", %{view: view} do
      LeastAnswers.serve(Opus.Provider, fn ->
        view
        |> form("#run-form", %{"function" => "api#run", "args" => ""})
        |> render_submit()

        render_async(view, @answered_ms)
      end)

      assert has_element?(view, "#run-result", "run x")
      refute has_element?(view, "#run-error")
    end
  end

  describe "a program's set-up and checks" do
    # `programs`' least answer of `action`'s `entry`.
    defp least(action, entry) do
      [tool] = Opus.Programs.Operations.tools()
      operation = Enum.find(tool.operations, &(&1.action == action))
      Prima.Operation.example_answer(operation, entry, :least)
    end

    # The Set up window of `program` as its page hands it `facts`, its
    # step `step` answered `answer`, drawn as the window draws it.
    defp set_up_answered(view, program, facts, step, answer) do
      ctx = assigns(view).context
      myself = %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}}
      {:ok, socket} = PrismWeb.SetUpComponent.mount(%Phoenix.LiveView.Socket{assigns: myself})

      {:ok, socket} =
        PrismWeb.SetUpComponent.update(
          %{
            id: "set-up",
            context: ctx,
            program: Opus.Programs.Definition.brain(program),
            facts: facts,
            terminal: nil
          },
          socket
        )

      tag = CyfrWeb.ContextGuard.capture(ctx)

      {:noreply, socket} =
        PrismWeb.SetUpComponent.handle_async(step, {:ok, {tag, {:ok, answer}}}, socket)

      socket.assigns |> PrismWeb.SetUpComponent.render() |> rendered_to_string()
    end

    defp aqua(conn, athanor) do
      {view, _html} = mount_athanor(conn, "/aqua", athanor)
      view
    end

    defp text(html, selector) do
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    # A brain's Check answered its least answer, ready, ends with
    # nothing said against the program's row.
    test "Check answered its least answer ends with the row ready",
         %{conn: conn, athanor: athanor, user: user} do
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

      {:ok, row} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "claude-code",
          talk: "brain",
          home: "kept",
          command: Opus.Programs.Definition.brain("claude-code").command,
          env: %{}
        })

      Cyfr.Test.ScriptedBackends.stands!(ctx, row, account: :signed_in)
      view = aqua(conn, athanor)
      checking? = fn -> assigns(view).checking != %{} end

      # No backends service runs here, so the page's own ask of how it stands
      # ends unanswered, and its Check is offered again then.
      Prima.Test.Wait.wait_until(
        fn -> match?(%{out: nil, waiting: []}, assigns(view)) end,
        @answered_ms,
        "the page's own ask over"
      )

      LeastAnswers.serve(Opus.Programs.Operations, %{"programs.test" => "checked"}, fn ->
        render_click(view, "check_program", %{"program" => "claude-code"})

        Prima.Test.Wait.wait_until(
          fn -> not checking?.() end,
          @answered_ms,
          "the check's run ends"
        )
      end)

      refute has_element?(view, ~s(#aqua-program-claude-code [data-test="row-said"]), "Check")

      assert Process.alive?(view.pid)
      Cyfr.Test.Sandbox.end_views()
    end

    # The terminal Set up opens answered its least answer stands in the
    # window under the session it named. The window's own event asks for
    # it: its button is offered once the program answered, and none runs
    # here.
    test "a terminal's open answered its least answer shows that session's terminal",
         %{conn: conn, athanor: athanor} do
      view = aqua(conn, athanor)
      render_click(view, "set_up", %{"program" => "claude-code"})

      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        view |> with_target("#set-up") |> render_click("own_terminal", %{})

        Prima.Test.Wait.wait_until(
          fn -> has_element?(view, ~s(#set-up-window [id$="-screen"][data-session="x"])) end,
          @answered_ms,
          "the window shows the terminal"
        )
      end)

      assert %{session: "x", name: "claude-code", panel: "set-up"} = assigns(view).terminal
      Cyfr.Test.Sandbox.end_views()
    end

    # Set up's window, its steps' readers each handed its call's least
    # answer as the window's task delivers it: install, sign-in and code
    # read the row's id and epoch from `programs.list` before their call,
    # which the least list leaves empty. How a check ended is read from what
    # is known of the program, so its answer moves the program and ends the
    # press, and nothing in the window is said from it.
    test "Set up's check answered its least answer says the program answered",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{row: :ready, installed: true, account: :signed_in},
          :check,
          least("test", "checked")
        )

      assert text(html, ~s(#set-up-check [data-test="set-up-state"])) == []
      assert_received {:set_up, :learnt, "claude-code"}
    end

    test "Set up offers no check while it installs, and does once the install is refused",
         %{conn: conn, athanor: athanor} do
      {:ok, socket} =
        PrismWeb.SetUpComponent.mount(%Phoenix.LiveView.Socket{
          assigns: %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}}
        })

      {:ok, socket} =
        PrismWeb.SetUpComponent.update(
          %{
            id: "set-up",
            context: assigns(aqua(conn, athanor)).context,
            program: Opus.Programs.Definition.brain("opencode"),
            facts: PrismWeb.SetUpComponent.facts(:ready, nil, nil),
            terminal: nil
          },
          socket
        )

      check = fn install, facts ->
        html =
          socket.assigns
          |> Map.merge(%{install: install, facts: facts})
          |> PrismWeb.SetUpComponent.render()
          |> rendered_to_string()

        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s{[data-test="set-up-check"]:not([disabled])})
        |> Enum.count()
      end

      # The last: a listing under way at Install answers while it runs.
      nothing = PrismWeb.SetUpComponent.facts(:ready, nil, nil)
      there = %{program: :available, account: :unknown, offers: [:update, :check], unsaid: false}
      there = Map.merge(Opus.Brain.nothing_known(), there)
      known = PrismWeb.SetUpComponent.facts(:ready, there, nil)
      assert check.({:pressed, make_ref()}, nothing) == 0
      assert check.({:refused, "No room."}, nothing) == 0
      assert check.({:refused, "No room."}, known) == 1
      assert check.({:pressed, make_ref()}, known) == 0
      assert check.(nil, Map.put(known, :installing, true)) == 0
    end

    test "Set up's install answered its least answer says what it did",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{},
          {:install, {"claude-code", nil}},
          least("upgrade", "versions")
        )

      # Whether it is done is the program's status to say, which follows.
      assert [did] = text(html, ~s([data-test="set-up-did"]))
      assert did =~ "x"
      assert_received {:set_up, :moved, "claude-code"}
      assert_received {:set_up, :did, "claude-code", ^did}
    end

    # A sign-in whose least answer names a page that is no https address
    # opens none, and says so.
    test "Set up's sign-in answered its least answer says its page is not one CYFR opens",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{row: :ready, installed: true},
          :sign_in,
          least("sign_in", "sign_in")
        )

      assert text(html, ~s(#set-up-sign-in [data-test="set-up-said"])) ==
               ["The sign-in named a page CYFR does not open."]
    end

    # A code answered the least `signed_in` answer, the account
    # `Opus.Brain.code/4` answers, signs the program in.
    test "Set up's code answered its least answer is signed in",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{row: :ready, installed: true},
          :code,
          least("sign_in_code", "signed_in")
        )

      assert text(html, ~s(#set-up-sign-in[data-done="true"] [data-test="set-up-state"])) ==
               ["Signed in"]

      assert_received {:set_up, :learnt, "claude-code"}
    end
  end
end
