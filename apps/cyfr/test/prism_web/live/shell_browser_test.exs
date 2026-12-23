# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive.BrowserLiveTest do
  # Aqua's browser view of a workspace thread, in its window on that
  # thread's canvas (`PrismWeb.ShellLive.BrowserLive`, which the shell
  # renders while the thread is shown): what it offers, the screen it
  # shows on the person's ask, what they do on it, and every way it ends.
  # Driven against a scripted browser program. What of it reaches a log or
  # a report is `PrismWeb.TypedSecretFramesTest`'s.
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.WatchedBrowser
  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Test.ScriptedDriver, as: Driver

  @away_button ~s([data-canvas-frame="browser"] [data-canvas-action="minimise"])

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

    Cyfr.Test.ShellAddress.address(view, %{"canvas" => workspace.id})
    {view, child!(view, "shell-browser-" <> workspace.id)}
  end

  describe "Aqua's browser on a workspace thread's canvas" do
    setup %{me: me}, do: {:ok, driver: start!(me)}

    test "a thread whose work uses the browser offers its window, and no screen opens before it is asked",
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
      # The screen is fitted to the view, so the view is as high as its window.
      assert has_element?(view, "#shell-browser-#{work.id}.h-full")
      refute_received {:driver, :req, _session, %{"op" => "screen"}}
    end

    test "a thread that kept the tabs of a window put away is offered it as one with a window, and showing it opens them again",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      tab = %{"url" => "https://bank.test/in?key=s3cr3t", "by" => "person"}

      :ok =
        Arca.BrowserTabs.put(Sanctum.Context.actor(me), work.id, %{"tabs" => [tab], "front" => 0})

      {view, browser} = browser!(conn, work)
      assert has_element?(browser, "#workspace-browser-watch", "Show Aqua's browser")
      refute_received {:driver, :opened, _session}

      watch!(browser)
      assert_received {:driver, :req, _s, %{"op" => "restore", "args" => %{"tabs" => [^tab]}}}

      wait_until(
        fn -> has_element?(browser, "#workspace-browser[data-stream=showing]") end,
        2_000,
        "the window on the screen"
      )

      refute render(view) =~ "s3cr3t"
    end

    test "a thread that no window can be opened for says why, and is offered it again",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      watch!(browser)
      %{watch: watch} = :sys.get_state(browser.pid).socket.assigns
      send(browser.pid, {Opus.Browser, watch, {:ended, :too_many_windows}})

      assert has_element?(browser, "#workspace-browser-ended", "4 windows open")
      assert has_element?(browser, "#workspace-browser-watch")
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

      view |> element(~s(#canvas-dock [data-canvas-dock-app="browser"])) |> render_click()
      assert has_element?(view, ~s(#{full}[data-canvas-shown="true"]))
    end

    test "asked, the page has the screen's bytes in order, what the person does goes to the screen, and putting its window away ends it",
         %{conn: conn, me: me, daily: daily, driver: driver} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      work_id = work.id

      show!(browser)

      assert_receive {:driver, :req, _s, %{"op" => "screen", "id" => id, "win" => ^work_id}},
                     5_000

      :ok = Driver.screen(driver, id, 0, "RFB 003.008\n")
      :ok = Driver.screen(driver, id, 1, <<0, 255, 1>>)
      first = Base.encode64("RFB 003.008\n")
      assert_push_event(browser, "browser_screen", %{screen: on, n: 1, bytes: ^first}, 5_000)
      second = Base.encode64(<<0, 255, 1>>)
      assert_push_event(browser, "browser_screen", %{screen: ^on, n: 2, bytes: ^second}, 5_000)
      assert has_element?(browser, "#workspace-browser[data-stream=showing]")
      assert on == screen_of(browser)

      say(browser, on, 2, <<4, 1, 0, 0, 0, 0, 0, ?a>>)
      assert_receive {:driver, :screen, _s, ^id, 0, <<4, 1, 0, 0, 0, 0, 0, ?a>>}, 5_000

      # The page hears that the screen took them once it has.
      refute_push_event(browser, "browser_taken", %{}, 100)
      :ok = Driver.screenack(driver, id, 0)
      assert_push_event(browser, "browser_taken", %{screen: ^on, n: 1}, 5_000)

      put_away(view)
      assert_receive {:driver, :screenend, _s, ^id}, 5_000
      assert screen_of(browser) == nil
    end

    test "put away in the dock the browser shows nothing; opened from there it is live at once, with no more to press",
         %{conn: conn, me: me, daily: daily, user: user} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      assert has_element?(browser, "#workspace-browser-watch")
      id = watch!(browser)
      # The window's own button is the one control of it.
      assert view |> controls() |> length() == 1
      refute has_element?(browser, "#workspace-browser button:not([data-browser-act])")

      put_away(view)
      assert_receive {:driver, :screenend, _s, ^id}, 5_000

      take_out(view)
      assert has_element?(browser, "#workspace-browser[data-stream=starting]")
      refute has_element?(browser, "#workspace-browser-watch")
      again = watched!(browser)
      assert again != id

      # Put away on another page of theirs, it is put away here too, and
      # opening it there is no asking of this one's.
      other = log_in_user(Phoenix.ConnTest.build_conn(), user)
      {second, _elsewhere} = browser!(other, work)
      wait_until(fn -> has_element?(second, @away_button) end, 2_000, "the window there")
      put_away(second)
      assert_receive {:driver, :screenend, _s, ^again}, 5_000
      take_out(second)

      wait_until(
        fn -> has_element?(view, ~s([data-canvas-frame="browser"][data-canvas-shown="true"])) end,
        5_000,
        "the window back on the first page"
      )

      assert has_element?(browser, "#workspace-browser-watch")
    end

    test "the browser is asked for once, at the size it stands on the page, and takes each size after as it stands",
         %{conn: conn, me: me, daily: daily, driver: driver} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)

      render_hook(browser, "browser_watch", %{})
      assert has_element?(browser, "#workspace-browser-starting")
      refute_receive {:driver, :req, _s, %{"op" => "screen"}}, 100

      stands(browser, 366, 650)
      assert_receive {:driver, :req, _s, %{"op" => "screen", "id" => screen} = asked}, 5_000
      assert asked["args"] == %{"width" => 366, "height" => 650}
      wait_until(fn -> screen_of(browser) != nil end, 2_000, "the page to be on the screen")
      on = screen_of(browser)

      # The phone is turned, twice, on the one screen.
      for {width, height} <- [{700, 300}, {366, 650}] do
        stands(browser, width, height)
        assert_receive {:driver, :screensize, _s, ^screen, ^width, ^height}, 5_000
      end

      :ok = Driver.screen(driver, screen, 0, "RFB 003.008\n")
      assert_push_event(browser, "browser_screen", %{screen: ^on, n: 1}, 5_000)
      assert has_element?(browser, "#workspace-browser[data-stream=showing]")
      refute_received {:driver, :screenend, _s, _screen}
      refute_received {:driver, :req, _s, %{"op" => "screen"}}

      put_away(view)
      assert_receive {:driver, :screenend, _s, ^screen}, 5_000

      # A page that shows it no more asks for none.
      stands(browser, 900, 500)
      refute_receive {:driver, :req, _s, %{"op" => "screen"}}, 200
    end

    test "with its thread's last window gone the page says so and holds nothing of the browser, whatever other window stands, " <>
           "and shows the next one Aqua opens there",
         %{conn: conn, me: me, daily: daily, driver: driver} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      other = open!(me, daily, "Look elsewhere")
      browse!(me, other)
      {_view, browser} = browser!(conn, work)

      says = fn ->
        wait_until(
          fn -> has_element?(browser, "#workspace-browser-waiting") end,
          2_000,
          "the waiting words"
        )

        assert render(browser) =~ "Aqua has no page open now."
        assert screen_of(browser) == nil
      end

      # Closed on purpose, with another thread's window left.
      screen = watch!(browser)
      :ok = Driver.tabs(driver, work.id, [])
      :ok = Driver.windows(driver, [other.id])
      says.()
      assert_receive {:driver, :screenend, _s, ^screen}, 5_000
      refute has_element?(browser, "#workspace-browser-watch")
      stands(browser, 620, 522)
      refute_receive {:driver, :req, _s, %{"op" => "screen"}}, 100

      browse_again!(me, work)
      _screen = watched!(browser)

      # Its page crashed: the last window, which its thread kept.
      :ok = Driver.windows(driver, [])
      says.()
      eventually_stopped!(me)
      assert has_element?(browser, "#workspace-browser-watch", "Show Aqua's browser")

      # The turn it crashed in ends: the tabs it kept open for nobody.
      :ok = Aqua.Tape.announce(me, work.id, :turn_finished, %{status: "completed"})
      says.()
      stands(browser, 620, 522)
      refute_receive {:driver, :req, _s, _asked}, 200
      refute Opus.Browser.running?(me.instance, me.athanor_id, me.user_id)
      assert has_element?(browser, "#workspace-browser-watch", "Show Aqua's browser")
      _screen = watch!(browser)
    end

    test "a screen that ends by itself is said, and offered again",
         %{conn: conn, me: me, daily: daily, driver: driver} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      id = watch!(browser)
      :ok = Driver.screenend(driver, id)

      wait_until(
        fn -> has_element?(browser, "#workspace-browser-ended", "stopped showing here") end,
        2_000,
        "the page to say the screen ended"
      )

      assert has_element?(browser, "#workspace-browser-watch")
      assert watch!(browser) != id
    end

    test "a page that cannot draw what came, or lost what the person did, ends its screen",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)

      for broken <- [
            &render_hook(browser, "browser_failed", %{"screen" => &1}),
            &render_hook(browser, "browser_say", %{
              "screen" => &1,
              "taken" => 0,
              "typed_secret" => %{"screen" => "a token nothing is held for"}
            })
          ] do
        id = watch!(browser)
        broken.(screen_of(browser))
        assert_receive {:driver, :screenend, _s, ^id}, 5_000
        assert has_element?(browser, "#workspace-browser-ended")
      end
    end

    test "a person of another athanor is refused this one's browser: its thread, its window and its screen",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      watch!(browser)

      stranger = test_user()
      theirs = Sanctum.Test.People.athanor!(stranger.user_id)
      {:ok, theirs} = Sanctum.TestContext.mark_provisioned(theirs)
      ready_athanor!(theirs.id, stranger.user_id)

      them = %{
        Sanctum.TestContext.local(:prism)
        | user_id: stranger.user_id,
          athanor_id: theirs.id,
          origin: :interactive,
          via: :screen
      }

      assert {:error, refusal} =
               PrismWeb.Ops.call_tool(them, "browser.watch", %{
                 "thread" => work.id,
                 "width" => 620,
                 "height" => 522
               })

      assert Sanctum.Refusals.render(refusal) =~ "not found"
      assert Opus.Browser.windows(them.instance, them.athanor_id, them.user_id) == []
      refute_receive {:driver, :req, _s, %{"op" => "screen"}}, 200
      assert has_element?(browser, "#workspace-browser[data-stream=showing]")
    end

    test "while the setting is off the screen is refused in the provider's words; turned off while it shows, it ends in them",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      watch!(browser)

      assert {:ok, %{on: false}} =
               Aqua.Providers.Browser.handle("browser", me, %{"action" => "turn_off"})

      wait_until(
        fn -> render(browser) =~ Aqua.Providers.Browser.turned_off() end,
        2_000,
        "the screen to end in the turned-off sentence"
      )

      # The thread kept its tabs, which are offered still, and refused so.
      assert has_element?(browser, "#workspace-browser-watch")

      show!(browser)

      assert has_element?(
               browser,
               "#workspace-browser-refused",
               Aqua.Providers.Browser.turned_off()
             )

      refute_receive {:driver, :req, _s, %{"op" => "screen"}}, 200
    end

    test "another page of the person's takes the screen; this one says so, and takes it back",
         %{conn: conn, me: me, daily: daily, user: user} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      first = watch!(browser)

      other = log_in_user(Phoenix.ConnTest.build_conn(), user)
      {_second, elsewhere} = browser!(other, work)
      second = watch!(elsewhere)
      assert_receive {:driver, :screenend, _s, ^first}, 5_000

      wait_until(
        fn -> has_element?(browser, "#workspace-browser-taken") end,
        2_000,
        "the first page to say the screen went elsewhere"
      )

      assert render(browser) =~ "showing on another page of yours now"

      browser
      |> element("#workspace-browser-taken button", "Show it here instead")
      |> render_click()

      stands(browser, 620, 522)
      assert_receive {:driver, :screenend, _s, ^second}, 5_000

      wait_until(
        fn -> has_element?(elsewhere, "#workspace-browser-taken") end,
        2_000,
        "the second page to say so in its turn"
      )
    end

    test "a page whose size changed late takes the browser back from no other page",
         %{conn: conn, me: me, daily: daily, user: user} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {_view, browser} = browser!(conn, work)
      first = watch!(browser)

      other = log_in_user(Phoenix.ConnTest.build_conn(), user)
      {_second, elsewhere} = browser!(other, work)

      # The browser is held up as the second page asks for it, and the first
      # changes its size before it hears that it lost it.
      %{watch: {holder, _ref}} = :sys.get_state(browser.pid).socket.assigns
      :ok = :sys.suspend(holder)
      takes = Task.async(fn -> show!(elsewhere) end)
      wait_until(fn -> waiting(holder) == 1 end, 2_000, "the second page to ask")
      late = Task.async(fn -> stands(browser, 701, 461) end)
      wait_until(fn -> waiting(holder) == 2 end, 2_000, "the size to wait")
      :ok = :sys.resume(holder)
      assert_receive {:driver, :req, _s, %{"op" => "screen", "id" => second}}, 5_000
      assert_receive {:driver, :screenend, _s, ^first}, 5_000
      for each <- [takes, late], do: Task.await(each)

      wait_until(
        fn -> has_element?(browser, "#workspace-browser-taken") end,
        2_000,
        "the first page to say the screen went elsewhere"
      )

      refute_receive {:driver, :screenend, _s, ^second}, 200
      refute_received {:driver, :req, _s, %{"op" => "screen"}}
      assert has_element?(elsewhere, "#workspace-browser[data-stream=showing]")
    end

    test "a deleted thread's screen ends on its page though the shell has not left it, and says so",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      browse!(me, open!(me, daily, "Go on"))
      {view, browser} = browser!(conn, work)
      screen = watch!(browser)
      on = screen_of(browser)

      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.thread_id == ^work.id),
        set: [status: "completed"]
      )

      :ok = :sys.suspend(view.pid)
      assert {:ok, _} = Cyfr.Test.Deletion.delete_thread(me, work.id)
      assert_receive {:driver, :screenend, _s, ^screen}, 5_000

      wait_until(
        fn -> has_element?(browser, "#workspace-browser-ended", "archived or deleted") end,
        2_000,
        "the page to say its thread is gone"
      )

      say(browser, on, 0, "typed on")
      refute_receive {:driver, :screen, _s, _screen, _seq, _bytes}, 200
      :ok = :sys.resume(view.pid)
    end

    test "a screen shown again takes nothing meant for the one before it, and stands though that came too late to open",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      old = watch!(browser)
      before = screen_of(browser)

      put_away(view)
      assert_receive {:driver, :screenend, _s, ^old}, 5_000

      take_out(view)
      new = watched!(browser)
      now = screen_of(browser)
      assert is_binary(now) and now != before

      say(browser, before, 0, "for the one before")

      render_hook(browser, "browser_say", %{
        "screen" => before,
        "taken" => 0,
        "typed_secret" => %{"screen" => "held no more"}
      })

      refute_receive {:driver, :screen, _s, ^new, _seq, _bytes}, 200
      refute_received {:driver, :screenend, _s, ^new}

      say(browser, now, 0, "for this one")
      assert_receive {:driver, :screen, _s, ^new, 0, "for this one"}, 5_000
    end

    test "putting the browser away leaves no monitor of the browser behind",
         %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Stop monitoring")
      browse!(me, work)
      {view, browser} = browser!(conn, work)

      for _ <- 1..3 do
        id = watch!(browser)
        %{watch: {holder, _ref}} = :sys.get_state(browser.pid).socket.assigns
        assert {:process, holder} in monitors(browser)
        put_away(view)
        assert_receive {:driver, :screenend, _s, ^id}, 5_000
        # The driver hears it before the page is done.
        render(browser)
        refute {:process, holder} in monitors(browser)
        take_out(view)
      end
    end

    test "the shell ending ends its screen", %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      id = watch!(browser)

      GenServer.stop(view.pid)
      assert_receive {:driver, :screenend, _s, ^id}, 5_000
    end

    test "showing another thread ends its screen", %{conn: conn, me: me, daily: daily} do
      work = open!(me, daily, "Look it up")
      browse!(me, work)
      {view, browser} = browser!(conn, work)
      id = watch!(browser)

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      assert_receive {:driver, :screenend, _s, ^id}, 5_000
      refute find_live_child(view, "shell-browser-" <> work.id)
    end
  end

  # The window's own button, and its item in the dock.
  defp put_away(view), do: view |> element(@away_button) |> render_click()

  defp take_out(view),
    do: view |> element(~s(#canvas-dock [data-canvas-dock-app="browser"])) |> render_click()

  defp controls(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-canvas-frame="browser"] [role="toolbar"] button))
    |> Enum.to_list()
  end

  defp eventually_stopped!(ctx) do
    wait_until(
      fn -> not Opus.Browser.running?(ctx.instance, ctx.athanor_id, ctx.user_id) end,
      5_000,
      "the browser to stop with its last window"
    )
  end

  # The person asks to see the browser: the id of the screen the driver is
  # asked for, once the page is on it.
  defp watch!(browser) do
    render_hook(browser, "browser_watch", %{})
    watched!(browser)
  end

  # And once they have asked, however they did.
  defp watched!(browser) do
    render(browser)
    stands(browser, 620, 522)
    assert_receive {:driver, :req, _s, %{"op" => "screen", "id" => id}}, 5_000
    wait_until(fn -> screen_of(browser) != nil end, 2_000, "the page to be on the screen")
    id
  end

  # The person asks for the browser, and the hook says how large it stands.
  defp show!(browser) do
    render_hook(browser, "browser_watch", %{})
    stands(browser, 620, 522)
  end

  defp stands(browser, width, height),
    do: render_hook(browser, "browser_view", %{"width" => width, "height" => height})

  # How many messages wait for `pid` to come to them.
  defp waiting(pid), do: pid |> Process.info(:message_queue_len) |> elem(1)

  defp monitors(browser) do
    {:monitors, monitors} = Process.info(browser.pid, :monitors)
    monitors
  end

  # What the hook says, `bytes` as the console's serializer hands them on.
  defp say(browser, screen, taken, bytes) do
    %{transport_pid: transport, id: id} = :sys.get_state(browser.pid).socket
    token = CyfrWeb.TypedSecrets.hold(transport, "lv:" <> id, Base.encode64(bytes))

    render_hook(browser, "browser_say", %{
      "screen" => screen,
      "taken" => taken,
      "typed_secret" => %{"screen" => token}
    })
  end

  # The connection the view names on the page, as the hook reads it, or nil.
  defp screen_of(browser) do
    browser
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workspace-browser")
    |> LazyHTML.attribute("data-screen")
    |> List.first()
  end
end
