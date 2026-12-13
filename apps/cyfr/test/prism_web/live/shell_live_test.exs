# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLiveTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Tests for ShellLive's picker navigation logic. The frames it creates,
  their attributes, credentials and shell verbs are
  `PrismWeb.ShellFrameTest`'s.
  """

  describe "tincture selection" do
    test "initial state has no active tincture" do
      state = initial_state()

      assert state.active_tincture == nil
      assert state.opened_tinctures == []
    end

    test "selecting a tincture sets it as active and tracks it as opened" do
      state =
        initial_state()
        |> select_tincture("t:local.stock-dashboard")

      assert state.active_tincture == "t:local.stock-dashboard"
      assert state.opened_tinctures == ["t:local.stock-dashboard"]
    end

    test "selecting the same tincture twice does not duplicate in opened list" do
      state =
        initial_state()
        |> select_tincture("t:local.stock-dashboard")
        |> select_tincture("t:local.stock-dashboard")

      assert state.active_tincture == "t:local.stock-dashboard"
      assert state.opened_tinctures == ["t:local.stock-dashboard"]
    end

    test "selecting multiple tinctures tracks all as opened" do
      state =
        initial_state()
        |> select_tincture("t:local.stock-dashboard")
        |> select_tincture("t:local.weather")

      assert state.active_tincture == "t:local.weather"
      assert state.opened_tinctures == ["t:local.stock-dashboard", "t:local.weather"]
    end

    test "selecting an unknown tincture is ignored" do
      state =
        initial_state()
        |> select_tincture("t:local.nonexistent")

      assert state.active_tincture == nil
      assert state.opened_tinctures == []
    end
  end

  describe "tincture iframe URLs" do
    test "entry URL uses the canonical athanor-scoped route" do
      url = Prima.TinctureUrl.path("home", "local", "stock-dashboard")

      # Must use the index route (not asset route) for CSP headers
      assert url == "/t/home/local/stock-dashboard"
      refute String.contains?(url, "index.html")
    end
  end

  # -- Test helpers that mirror ShellLive logic --

  defp initial_state do
    %{
      active_tincture: nil,
      opened_tinctures: [],
      tinctures: [
        %{
          id: "t:local.stock-dashboard",
          name: "stock-dashboard",
          publisher: "local",
          title: "Stock Dashboard",
          icon: "chart-line",
          url: "/t/home/local/stock-dashboard"
        },
        %{
          id: "t:local.weather",
          name: "weather",
          publisher: "local",
          title: "Weather",
          icon: "cloud",
          url: "/t/home/local/weather"
        }
      ]
    }
  end

  defp select_tincture(state, tincture_id) do
    if Enum.any?(state.tinctures, &(&1.id == tincture_id)) do
      state
      |> Map.put(:active_tincture, tincture_id)
      |> maybe_track_tincture(tincture_id)
    else
      state
    end
  end

  defp maybe_track_tincture(state, tincture_id) do
    if tincture_id in state.opened_tinctures do
      state
    else
      Map.put(state, :opened_tinctures, state.opened_tinctures ++ [tincture_id])
    end
  end
end

defmodule PrismWeb.ShellLiveTest.DesktopTest do
  @moduledoc """
  The desktop as the person meets it: what it says with no tincture
  installed, the shell's key threads and a shared thread's pick.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_desktop_#{System.unique_integer([:positive])}")
    original_path = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      Application.put_env(:arca, :test_storage, original_path)
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    {:ok, conn: conn, ctx: ctx, user: user}
  end

  test "a desktop with no tincture installed says so, with the word's sentence", %{conn: conn} do
    {_view, html} = mount_desktop(conn)
    assert html =~ "No tinctures installed"
    assert html =~ Prima.Glossary.sentence(:tincture)
    refute html =~ "No apps installed"
  end

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns

  # The shell, once the canvas has read the layout and the shell has
  # decided what it shows.
  defp shell!(conn) do
    {view, _html} = mount_desktop(conn)
    wait_until(fn -> render(view) && assigns(view).showing != :pending end, 2_000, "the canvas")
    view
  end

  # Aqua's panel, the desktop's one nested view, once it has reported in.
  defp panel!(view) do
    panel = find_live_child(view, "aqua-panel")
    render(panel)
    _ = render(view)
    panel
  end

  # This test's process stands in for Aqua's panel: the shell sends it what
  # it sends the panel, and takes from it what the panel sends.
  defp stand_in!(view) do
    _ = panel!(view)
    send(view.pid, {:aqua_panel, self()})
    _ = render(view)
    view
  end

  # The thread the person picked, which the shell holds apart from the
  # canvas it draws.
  defp picked(view), do: assigns(view).shown
  defp drawn(view), do: Prism.Frames.visible_canvas(assigns(view).frames)
  defp flash(view), do: Phoenix.Flash.get(assigns(view).flash, :error)
  defp address(view, id), do: PrismWeb.DesktopLive.thread_path(assigns(view).athanor_route, id)

  # A workspace thread of the person's titled `title`.
  defp workspace!(ctx, user, title) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: title,
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: user.user_id,
          sent_by: "person",
          content: title,
          payload: %{"ask" => title}
        },
        pointer: %{author: user.user_id, sent_by: "person", content: title, payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: user.user_id,
        origin: :interactive
      })

    workspace
  end

  # A shared thread `owner` made, which the person `user` sits in too.
  defp seated!(owner, user, title) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, thread} = Sanctum.SharedThreads.create(instance, owner.user_id, title)

    if owner.user_id != user.user_id,
      do:
        {:ok, :added} =
          Sanctum.SharedThreads.add(instance, owner.user_id, thread.id, user_id: user.user_id)

    thread
  end

  describe "the shell's key threads" do
    test "without a ref opens the one panel on its list; there is no chat beside it",
         %{conn: conn} do
      view = shell!(conn)
      assert panel!(view)
      refute find_live_child(view, "chat-overlay")

      stand_in!(view)
      assert_receive {:shown, "daily"}

      render_hook(view, "shell_key", %{"key" => "threads"})
      assert_receive {:open, :list, nil}
      refute has_element?(view, "#chat-sheet")
    end

    test "with a ref asks the panel to pick it, and answers with the address of the thread " <>
           "picked, so a reload replays no pick the person has left",
         %{conn: conn, ctx: ctx, user: user} do
      plans = workspace!(ctx, user, "Plans")
      team = seated!(user, user, "Team")
      view = conn |> shell!() |> stand_in!()
      today = address(view, "daily")

      render_hook(view, "shell_key", %{"key" => "threads", "ref" => team.id})
      assert_receive {:open, :list, ref} when ref == team.id
      assert_push_event(view, "navigate", %{to: ^today, replace: true})

      # The panel's pick of it: the shell picks the shared thread, draws its
      # page as its canvas (none placed here), and the address names it.
      send(view.pid, {:show_thread, team.id})
      _ = render(view)
      assert picked(view) == team.id
      assert drawn(view) == team.id
      assert_receive {:shown, id} when id == team.id
      to = address(view, team.id)
      assert to =~ "/workspace/" <> team.id
      assert_push_event(view, "navigate", %{to: ^to, replace: true})

      # One of the person's own, picked the same way.
      send(view.pid, {:show_thread, plans.id})
      _ = render(view)
      assert picked(view) == plans.id
      assert assigns(view).previous == team.id
    end

    test "a shared thread picked shows again at a reload of its address, and a reload after a " <>
           "later pick shows the later one",
         %{conn: conn, ctx: ctx, user: user} do
      plans = workspace!(ctx, user, "Plans")
      team = seated!(user, user, "Team")

      view = shell!(conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id, "first" => true})
      assert picked(view) == team.id
      assert drawn(view) == team.id
      assert assigns(view).previous == nil

      # The page's address after a later pick, the panel's, names that one.
      send(view.pid, {:show_thread, plans.id})
      _ = render(view)
      assert picked(view) == plans.id
      to = address(view, plans.id)
      assert_push_event(view, "navigate", %{to: ^to, replace: true})

      reloaded = shell!(conn)
      Cyfr.Test.ShellAddress.address(reloaded, %{"canvas" => plans.id, "first" => true})
      assert picked(reloaded) == plans.id
    end

    # The panel's own part: its list's pick, through the real panel.
    test "with a shared ref, the panel picks it and the address names it; with an own ref, that one",
         %{conn: conn, ctx: ctx, user: user} do
      plans = workspace!(ctx, user, "Plans")
      team = seated!(user, user, "Team")
      view = shell!(conn)
      _ = panel!(view)

      render_hook(view, "shell_key", %{"key" => "threads", "ref" => team.id})
      wait_until(fn -> render(view) && picked(view) == team.id end, 5_000, "the shared pick")
      to = address(view, team.id)
      assert_push_event(view, "navigate", %{to: ^to, replace: true})

      render_hook(view, "shell_key", %{"key" => "threads", "ref" => plans.id})
      wait_until(fn -> render(view) && picked(view) == plans.id end, 5_000, "the own pick")
    end
  end

  # A pick reads a shared thread under the person's own seat each time it
  # is asked, never as a list held it.
  describe "a shared thread's pick" do
    test "is refused for a thread the person holds no seat in, and for one whose seat went " <>
           "since with no word reaching the shell, as a missing thread is",
         %{conn: conn, user: user} do
      stranger = test_user()
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, theirs} = Sanctum.SharedThreads.create(instance, stranger.user_id, "Not the person's")
      team = seated!(stranger, user, "Team")

      view = shell!(conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => theirs.id})
      assert picked(view) == "daily"
      assert flash(view) == "This workspace thread is not here."
      # The desktop's own place and id, apart from a page's `#flash-error`.
      assert has_element?(view, "#desk-flash-error", "This workspace thread is not here.")

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id})
      assert picked(view) == team.id
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      render_hook(view, "lv:clear-flash", %{"key" => "error"})

      # The seat ends in the store alone: nothing is announced to the shell.
      {:ok, _left} =
        Arca.SharedThreadMembers.leave(Prima.Actor.system(instance), team.id, user.user_id)

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id})
      assert picked(view) == "daily"
      assert flash(view) == "This workspace thread is not here."

      # A panel's ask of it says nothing.
      render_hook(view, "lv:clear-flash", %{"key" => "error"})
      send(view.pid, {:show_thread, team.id})
      _ = render(view)
      assert picked(view) == "daily"
      assert flash(view) == nil
    end

    test "is refused for a thread closed, in Chat's words", %{conn: conn, user: user} do
      instance = Arca.Test.SuiteBoot.instance()
      team = seated!(user, user, "Team")
      Arca.Test.SharedThreads.close!(team.id, instance)

      view = shell!(conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id})
      assert picked(view) == "daily"
      assert flash(view) == "That thread has been archived."

      render_hook(view, "lv:clear-flash", %{"key" => "error"})
      send(view.pid, {:show_thread, team.id})
      _ = render(view)
      assert picked(view) == "daily"
      assert flash(view) == "That thread has been archived."
    end
  end
end
