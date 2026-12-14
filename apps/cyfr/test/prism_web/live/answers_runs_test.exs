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

  defp flash(view, kind), do: :sys.get_state(view.pid).socket.assigns.flash[kind]
  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # The event pressed and its call's answer taken by the page.
  defp pressed(view, event, params) do
    render_click(view, event, params)
    render_async(view, @answered_ms)
  end

  describe "the programs page" do
    setup %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/programs", athanor)
      {:ok, view: view}
    end

    test "each act answered its least answer says it is done", %{view: view} do
      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        pressed(view, "test", %{"name" => "gh"})
        assert flash(view, "info") == "Test gh: x"

        pressed(view, "refresh", %{"name" => "gh"})
        assert flash(view, "info") == "Refreshed gh."

        pressed(view, "restart", %{"name" => "gh"})
        assert flash(view, "info") == "Restarted gh: x"

        pressed(view, "reset_home", %{"name" => "gh", "id" => "prg_1"})
        assert flash(view, "info") == "Emptied x."

        pressed(view, "upgrade", %{"name" => "gh", "id" => "prg_1", "epoch" => "1"})
        assert assigns(view).lines["prg_1"] == "Installed x"

        # A toggle that changed nothing says nothing more, and the call ends.
        for enabled <- ["true", "false"] do
          pressed(view, "toggle_enabled", %{"name" => "gh", "enabled" => enabled})
          assert assigns(view).working == nil
          refute flash(view, "error")
        end

        pressed(view, "delete", %{"name" => "gh", "id" => "prg_1"})
        assert flash(view, "info") == "'gh' removed."

        pressed(view, "add_program", %{
          "name" => "gh",
          "command" => "gh-server",
          "talk" => "terminal"
        })

        assert flash(view, "info") == "'gh' added (x)."

        # A change of a row read: its hosts, saved.
        pressed(view, "toggle_expand", %{"name" => "x"})
        pressed(view, "set_hosts", %{"name" => "x", "hosts" => "api.example.com"})

        assert flash(view, "info") ==
                 "The program's hosts are saved; its next start resolves them."

        render_click(view, "open", %{"name" => "gh"})
        render_async(view, @answered_ms)
        assert assert_patch(view) =~ "x"
      end)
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
        assert flash(view, "info") == "'relay' added (x)."

        pressed(view, "test", %{"name" => "relay"})
        assert flash(view, "info") == "Test relay: x"

        pressed(view, "refresh", %{"name" => "relay"})
        assert flash(view, "info") == "Refreshed relay."

        for enabled <- ["true", "false"] do
          pressed(view, "toggle_enabled", %{"name" => "relay", "enabled" => enabled})
          assert assigns(view).working == nil
          refute flash(view, "error")
        end

        pressed(view, "delete", %{"name" => "relay", "id" => "cnx_1"})
        assert flash(view, "info") == "'x' removed."
      end)
    end

    # An Edit stands on a row the page listed and read; only the save is
    # answered its least answer.
    test "a connection's save answered its least answer says it is saved",
         %{conn: conn, athanor: athanor, user: user} do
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

      {:ok, _} =
        Arca.ConnectionStorage.insert(actor, %{
          cap: 0,
          name: "notion",
          url: "https://mcp.notion.example",
          enabled: false
        })

      {view, _html} = mount_athanor(conn, "/mcp-servers", athanor)

      Prima.Test.Wait.wait_until(
        fn -> Enum.any?(assigns(view).rows, &(&1[:name] == "notion")) end,
        @answered_ms,
        "the page lists the connection"
      )

      render_click(view, "toggle_expand", %{"name" => "notion"})

      Prima.Test.Wait.wait_until(
        fn -> match?(%{name: "notion"}, assigns(view).detail) end,
        @answered_ms,
        "the page reads the connection's details"
      )

      render_click(view, "edit", %{"name" => "notion"})

      LeastAnswers.serve(Opus.ToolServers.Provider, fn ->
        pressed(view, "save_connection", %{
          "url" => "https://mcp.notion.example/v2",
          "headers" => ""
        })
      end)

      assert flash(view, "info") == "'notion' saved (x)."
    end

    test "a program added from a command, answered its least answer, says it is added",
         %{view: view} do
      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        pressed(view, "add", %{"name" => "gh", "target" => "npx -y gh-server"})
        assert flash(view, "info") == "'gh' added (x)."
      end)
    end
  end

  test "the executions page says a cancel answered its least answer is done", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/executions")

    LeastAnswers.serve(Opus.Provider, fn ->
      render_click(view, "cancel", %{"id" => "exec_least"})
    end)

    assert flash(view, "info") == "The run was cancelled."
  end

  test "the schedules page says a feed removal answered its least receipt is done, by its name",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/schedules")

    LeastAnswers.serve(Opus.Providers.Feed, fn ->
      render_click(view, "remove_feed", %{"binding" => "feed_least"})
    end)

    assert flash(view, "info") == "Removed the feed x"
  end

  test "the settings page says a disk removal answered its least answer, in the owner's words" do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    {:ok, own} =
      Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), ops.user_id)

    {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings", own)

    LeastAnswers.serve(Opus.Programs.Operations, fn ->
      render_click(view, "door_remove_disk", %{"person" => "usr_least"})

      Prima.Test.Wait.wait_until(
        fn -> assigns(view).removing_disk == nil end,
        @answered_ms,
        "the page hears the removal's answer"
      )
    end)

    assert flash(view, "info") == "x"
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

    # A ready program's Check again answered the least `tested` answer
    # says, on the program's row, the status it answered.
    test "Check again answered its least answer says the program's status on its row",
         %{conn: conn, athanor: athanor, user: user} do
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

      {:ok, _row} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "claude-code",
          talk: "brain",
          home: "kept",
          command: Opus.Programs.Definition.brain("claude-code").command,
          env: %{}
        })

      view = aqua(conn, athanor)
      said = ~s(#aqua-program-claude-code [data-test="row-said"])

      LeastAnswers.serve(Opus.Programs.Operations, fn ->
        view |> element(~s([data-test="check-all"]), "Check again") |> render_click()

        Prima.Test.Wait.wait_until(
          fn -> has_element?(view, said, "Not ready: x") end,
          @answered_ms,
          "the row says the check's answer"
        )
      end)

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
    # read the row's id and epoch from `programs/list` before their call,
    # which the least list leaves empty, and the window draws a check's
    # answer only for a program installed and signed in, which none is here.
    test "Set up's check answered its least answer says the program's status",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{row: :ready, installed: true, account: :signed_in},
          :check,
          least("test", "tested")
        )

      assert text(html, ~s(#set-up-check [data-test="set-up-said"])) == ["Not ready: x"]
      assert_received {:set_up, :moved, "claude-code"}
    end

    test "Set up's install answered its least answer is done, at the version it named",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{},
          :install,
          least("upgrade", "versions")
        )

      assert text(html, ~s(#set-up-install[data-done="true"] [data-test="set-up-state"])) ==
               ["x"]

      assert_received {:set_up, :moved, "claude-code"}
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

    # A code answered the least `signed_in` answer, its account the one
    # word `Opus.Brain.code/4` answers, signs the program in.
    test "Set up's code answered its least answer is signed in",
         %{conn: conn, athanor: athanor} do
      html =
        set_up_answered(
          aqua(conn, athanor),
          "claude-code",
          %{row: :ready, installed: true},
          :code,
          %{least("sign_in_code", "signed_in") | account: "signed_in"}
        )

      assert text(html, ~s(#set-up-sign-in[data-done="true"] [data-test="set-up-state"])) ==
               ["Signed in"]

      assert_received {:set_up, :signed_in, "claude-code"}
    end
  end
end
