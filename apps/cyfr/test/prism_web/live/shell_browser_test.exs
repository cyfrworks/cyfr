# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive.BrowserLiveTest do
  # Aqua's browser view of a workspace thread, in its window on that
  # thread's canvas (`PrismWeb.ShellLive.BrowserLive`, which the shell
  # renders while the thread is shown): what it offers, the stream it
  # shows on the person's ask, their input to it, and every way the
  # stream ends. Driven against a scripted browser program.
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Aqua.Providers.Workspace
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Cyfr.Test.ScriptedDriver, as: Driver

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "shell_browser_#{:rand.uniform(1_000_000)}")
    # Removed after the setting is restored: a turn the test left finishing
    # may still write under the path, so the removal tolerates it.
    on_exit(fn -> File.rm_rf(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    {:ok, mine} = Sanctum.TestContext.mark_provisioned(mine)
    conn = log_in_user(conn, user)

    me = %{
      Sanctum.TestContext.local(:prism)
      | user_id: user.user_id,
        athanor_id: mine.id,
        origin: :interactive
    }

    ready_athanor!(mine.id, user.user_id)
    script_model!()

    {:ok, daily} = Aqua.Day.current(me)
    {:ok, conn: conn, user: user, me: me, daily: daily}
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # The person opens a workspace thread from a post of the daily thread.
  defp open!(me, daily, title) do
    {:ok, %{message: asked}} =
      TurnStorage.accept_message(actor(me), daily.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "please #{title}"}
      })

    {:ok, %{workspace: id}} =
      Workspace.handle("workspace", me, %{
        "action" => "open",
        "thread" => daily.id,
        "refs" => [asked.id],
        "title" => title,
        "ask" => title
      })

    {:ok, workspace} = Threads.get(actor(me), id)
    workspace
  end

  # The turn its opening opens, as its delivery opens it: accepted, and
  # never run here.
  defp work!(me, workspace) do
    [opening | _] =
      Enum.filter(
        Threads.messages(actor(me), workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(me), workspace.id, %{
        message: %{author: me.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    turn
  end

  # A nested view mounts after its host renders; look again until it has.
  defp child!(parent, id, tries \\ 50) do
    render(parent)

    case find_live_child(parent, id) do
      nil when tries > 0 ->
        # sleep-ok: poll interval of child!'s bounded wait (50 tries) for the nested view to mount
        Process.sleep(20)
        child!(parent, id, tries - 1)

      nil ->
        flunk("no child #{id} under #{parent.id}")

      child ->
        child
    end
  end

  # The shell shows workspace thread `workspace`: the browser view it
  # renders in the thread's window, once it has read the person's threads.
  defp browser!(conn, workspace) do
    {view, _html} = mount_desktop(conn)

    wait_until(
      fn -> render(view) && :sys.get_state(view.pid).socket.assigns.arrangement != nil end,
      5_000,
      "the shell to read the person's threads"
    )

    render_hook(view, "switch_canvas", %{"canvas" => workspace.id})
    {view, child!(view, "shell-browser-" <> workspace.id)}
  end

  describe "Aqua's browser on a workspace thread's canvas" do
    setup %{me: me} do
      root = :crypto.strong_rand_bytes(32)
      fake = Scripted.start(self(), root)
      _controller = Scripted.supervise_controller(url: fake.url, root: root, tick_ms: 3_600_000)
      assert_receive {:control, "reconcile", _message, _fields}, 2_000

      answers = :ets.new(:answers, [:public])
      driver = Driver.start(self(), answer: &browser_answer(answers, &1))
      Scripted.set(fake, :terminal, driver)

      {:ok, _row} =
        Arca.McpServerStorage.insert(actor(me), %{
          cap: 0,
          name: Opus.Programs.Definition.browser_name(),
          transport: "program",
          mark: "driven",
          url: nil,
          home: "kept",
          config_json: Jason.encode!(%{"command" => "cyfr-browser", "env" => %{}})
        })

      {:ok, driver: driver, answers: answers}
    end

    test "a thread whose work uses the browser offers its window, and nothing streams before it is asked",
         %{conn: conn, me: me, daily: daily} do
      bare = open!(me, daily, "Nothing browsed")
      {view, browser} = browser!(conn, bare)
      refute has_element?(browser, "#workspace-browser-watch")
      assert has_element?(view, ~s([data-canvas-frame="browser"][data-canvas-shown="false"]))
      refute has_element?(view, ~s([data-canvas-grip="browser"]))

      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      assert has_element?(browser, "#workspace-browser-watch", "Show Aqua's browser")

      wait_until(
        fn -> has_element?(view, ~s([data-canvas-frame="browser"][data-canvas-shown="true"])) end,
        2_000,
        "the window around the browser view drawn"
      )

      assert has_element?(view, ~s([data-canvas-grip="browser"]))
      refute_received {:driver, :req, _session, %{"op" => "cast"}}
    end

    test "in the hand the browser view is full, as every tincture there, and is minimised and restored as one",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, _browser} = browser!(conn, work)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      full = ~s([data-canvas-frame="browser"][data-canvas-place="full"])

      wait_until(
        fn -> has_element?(view, ~s(#{full}[data-canvas-shown="true"])) end,
        2_000,
        "the browser view drawn full"
      )

      refute has_element?(view, ~s([data-canvas-grip="browser"]))
      refute has_element?(view, "#{full}[data-canvas-geometry]")
      refute has_element?(view, "#{full} .canvas-edge")

      view |> element(~s(#{full} [data-canvas-action="minimise"])) |> render_click()
      assert has_element?(view, ~s(#{full}[data-canvas-shown="false"]))

      view |> element(~s(#canvas-shelf [data-canvas-shelf-app="browser"])) |> render_click()
      assert has_element?(view, ~s(#{full}[data-canvas-shown="true"]))
    end

    test "asked, the window shows the stream, each image drawn before the next, the person's input goes to it, and closing ends it",
         %{conn: conn, me: me, daily: daily, driver: driver} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      work_id = work.id

      render_hook(browser, "browser_watch", %{"width" => 780, "height" => 780})

      assert_receive {:driver, :req, _s,
                      %{"op" => "cast", "id" => cast, "win" => ^work_id, "args" => args}},
                     5_000

      assert args == %{"width" => 780, "height" => 780}

      jpeg = <<0xFF, 0xD8, "first", 0xFF, 0xD9>>
      :ok = Driver.image(driver, cast, 1, jpeg)
      encoded = Base.encode64(jpeg)
      assert_push_event(browser, "browser_image", %{watch: watch, n: 1, jpeg: ^encoded}, 5_000)
      assert has_element?(browser, "#workspace-browser[data-stream=showing]")
      refute_received {:driver, :seen, _s, ^cast, _seq}

      render_hook(browser, "browser_drawn", %{"watch" => watch, "n" => 1})
      assert_receive {:driver, :seen, _s, ^cast, 1}, 5_000

      press = %{
        "k" => "mouse",
        "type" => "down",
        "x" => 0.5,
        "y" => 0.25,
        "button" => "left",
        "clicks" => 1,
        "mods" => 0
      }

      assert watch == watch_of(browser)
      render_hook(browser, "browser_input", %{"watch" => watch, "browser_input" => [press]})
      assert_receive {:driver, :input, _s, ^cast, [^press]}, 5_000
      assert_push_event(browser, "browser_input_taken", %{watch: ^watch}, 5_000)

      # What does not read as events is dropped, and the hook may go on.
      render_hook(browser, "browser_input", %{
        "watch" => watch,
        "browser_input" => [%{press | "x" => 7}]
      })

      refute_receive {:driver, :input, _s, ^cast, _events}, 200
      assert_push_event(browser, "browser_input_taken", %{watch: ^watch}, 5_000)

      browser |> element("#workspace-browser-close") |> render_click()
      assert_receive {:driver, :uncast, _s, ^cast}, 5_000
      assert has_element?(browser, "#workspace-browser-watch")
    end

    test "a window Aqua has no page open in says so in words, and shows once Aqua opens one",
         %{conn: conn, me: me, daily: daily, answers: answers} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)

      :ets.insert(
        answers,
        {"cast",
         {:error, "no_window", "There is no browser window for this thread; open a page first."}}
      )

      {_view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})

      wait_until(
        fn -> has_element?(browser, "#workspace-browser-waiting") end,
        2_000,
        "the waiting words"
      )

      assert render(browser) =~ "Aqua has no page open in this thread yet."
    end

    test "while the setting is off the stream is refused in the provider's words; turned off while it runs, it ends in them",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast"}}, 5_000

      assert {:ok, %{on: false}} =
               Aqua.Providers.Browser.handle("browser", me, %{"action" => "turn_off"})

      wait_until(
        fn -> render(browser) =~ Aqua.Providers.Browser.turned_off() end,
        2_000,
        "the stream to end in the turned-off sentence"
      )

      # The browser stopped: no window stands to offer.
      refute has_element?(browser, "#workspace-browser-watch")

      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})

      assert has_element?(
               browser,
               "#workspace-browser-refused",
               Aqua.Providers.Browser.turned_off()
             )

      refute_receive {:driver, :req, _s, %{"op" => "cast"}}, 200
    end

    test "another page of the person's takes the window; this one says so and offers to take it back",
         %{conn: conn, me: me, daily: daily, user: user} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => first}}, 5_000

      other = log_in_user(Phoenix.ConnTest.build_conn(), user)
      {_second, elsewhere} = browser!(other, work)
      render_hook(elsewhere, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :uncast, _s, ^first}, 5_000

      wait_until(
        fn -> has_element?(browser, "#workspace-browser-taken") end,
        2_000,
        "the first page to say the window went elsewhere"
      )

      assert render(browser) =~ "showing on another page of yours now"
      assert has_element?(browser, "#workspace-browser-taken button", "Show it here instead")
    end

    test "a reopened stream takes no input meant for the watch before it",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => old}}, 5_000
      before = watch_of(browser)

      browser |> element("#workspace-browser-close") |> render_click()
      assert_receive {:driver, :uncast, _s, ^old}, 5_000
      assert watch_of(browser) == nil

      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => new}}, 5_000
      now = watch_of(browser)
      assert is_binary(now) and now != before

      key = %{
        "k" => "key",
        "type" => "down",
        "key" => "x",
        "code" => "KeyX",
        "text" => "x",
        "vk" => 88,
        "mods" => 0
      }

      render_hook(browser, "browser_input", %{"watch" => before, "browser_input" => [key]})
      refute_receive {:driver, :input, _s, ^new, _events}, 200

      render_hook(browser, "browser_input", %{"watch" => now, "browser_input" => [key]})
      assert_receive {:driver, :input, _s, ^new, [^key]}, 5_000
    end

    test "an old image's acknowledgement does not acknowledge the image of the watch after it",
         %{conn: conn, me: me, daily: daily, driver: driver} do
      work = open!(me, daily, "Replaced image")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => old}}, 5_000
      :ok = Driver.image(driver, old, 1, <<0xFF, 0xD8, "old", 0xFF, 0xD9>>)
      assert_push_event(browser, "browser_image", %{watch: before, n: 1}, 5_000)

      browser |> element("#workspace-browser-close") |> render_click()
      assert_receive {:driver, :uncast, _s, ^old}, 5_000
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => new}}, 5_000
      :ok = Driver.image(driver, new, 1, <<0xFF, 0xD8, "new", 0xFF, 0xD9>>)
      assert_push_event(browser, "browser_image", %{watch: now, n: 1}, 5_000)
      assert now != before

      # The first watch's image finishes drawing only now.
      render_hook(browser, "browser_drawn", %{"watch" => before, "n" => 1})
      refute_receive {:driver, :seen, _s, ^new, 1}, 500

      render_hook(browser, "browser_drawn", %{"watch" => now, "n" => 1})
      assert_receive {:driver, :seen, _s, ^new, 1}, 5_000
    end

    test "closing the stream leaves no monitor of the browser behind",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Stop monitoring")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      {:monitors, before} = Process.info(browser.pid, :monitors)

      for _ <- 1..3 do
        render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
        assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => cast}}, 5_000
        browser |> element("#workspace-browser-close") |> render_click()
        assert_receive {:driver, :uncast, _s, ^cast}, 5_000
      end

      assert {:monitors, ^before} = Process.info(browser.pid, :monitors)
    end

    test "LiveView's line for the person's input carries nothing they typed",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Private input")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => cast}}, 5_000
      watch = watch_of(browser)
      typed = "typed-canary-7"

      key = %{
        "k" => "key",
        "type" => "down",
        "key" => "x",
        "code" => "KeyX",
        "text" => typed,
        "vk" => 88,
        "mods" => 0
      }

      Prima.Test.Env.configure_logger(level: :debug)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          render_hook(browser, "browser_input", %{"watch" => watch, "browser_input" => [key]})
          assert_receive {:driver, :input, _s, ^cast, [%{"text" => ^typed}]}, 5_000
        end)

      assert log =~ ~s(HANDLE EVENT "browser_input")
      assert log =~ ~s("browser_input" => "[FILTERED]")
      refute log =~ typed
    end

    test "the shell ending ends its stream", %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => cast}}, 5_000

      GenServer.stop(view.pid)
      assert_receive {:driver, :uncast, _s, ^cast}, 5_000
    end

    test "showing another thread ends its stream", %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      render_hook(browser, "browser_watch", %{"width" => 640, "height" => 640})
      assert_receive {:driver, :req, _s, %{"op" => "cast", "id" => cast}}, 5_000

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert_receive {:driver, :uncast, _s, ^cast}, 5_000
      refute find_live_child(view, "shell-browser-" <> work.id)
    end
  end

  # The watch the view names on the page, as the hook reads it, or nil.
  defp watch_of(browser) do
    browser
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workspace-browser")
    |> LazyHTML.attribute("data-watch")
    |> List.first()
  end

  defp browser_answer(answers, %{"op" => op}) do
    case :ets.lookup(answers, op) do
      [{^op, answer}] -> answer
      [] -> {:ok, %{"url" => "https://example.com/", "title" => "Example"}}
    end
  end

  # A turn of the workspace thread opens a page in Aqua's browser, so the
  # person's browser holds a window for it.
  defp browse!(me, workspace) do
    turn = work!(me, workspace)
    root = "exe_turn_root_#{System.unique_integer([:positive])}"

    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [root_execution_id: root, status: "running"]
      )

    lineage = %{
      "thread_id" => workspace.id,
      "root_execution_id" => root,
      "parent_execution_id" => root
    }

    assert {:ok, _} =
             Aqua.Providers.Browser.handle(
               "browser",
               Sanctum.Context.enter_guest(me),
               Map.merge(lineage, %{"action" => "open", "url" => "https://example.com/"})
             )

    assert_receive {:driver, :req, _session, %{"op" => "open"}}, 5_000
  end
end
