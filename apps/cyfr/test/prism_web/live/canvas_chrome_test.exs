# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CanvasChromeTest do
  @moduledoc """
  The chrome the shell draws around each window and tile, and the dock.
  Each control of a title bar reaches the shell (`PrismWeb.ShellLive`) as
  its arrangement event and changes what the app stands as; the dock
  lists the visible canvas's apps, the active one marked and a minimised
  one dimmed, and a click raises or restores one. However an app is
  raised, tiled or made full, its frame is the same frame: the same id and
  source, its wrapper where it was in the stream.
  """

  use PrismWeb.ConnCase, async: false

  alias Prism.Frames

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "canvas_chrome_#{System.unique_integer([:positive])}")
    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    {:ok, conn: conn, user: user, ctx: ctx}
  end

  # What waits never widens the dock past a phone's screen: the row is
  # swiped inside the dock with every control of it reachable, no word
  # breaks, and the canvas's line says itself in two words in the hand.
  test "the dock's row of what waits stays inside the dock at a phone's width" do
    css = File.read!(Path.expand("../../../assets/css/canvas_chrome.css", __DIR__))

    assert css =~
             ~r/#canvas-dock-waits \{[^}]*min-width: 0;[^}]*overflow-x: auto;[^}]*\}/

    refute css =~ ~r/#canvas-dock-waits \{[^}]*flex-shrink: 0/
    assert css =~ "#canvas-dock-waits > * { flex-shrink: 0; white-space: nowrap; }"

    assert css =~
             ~r/@media \(width < 640px\) \{\s*\.canvas-dock-wait-long \{ display: none; \}\s*\.canvas-dock-wait-short \{ display: inline; \}/
  end

  # A tincture version committed in the athanor's tree and its entry
  # row, with `tincture` its manifest's block.
  defp lay!(ctx, name, tincture) do
    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => tincture
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    :ok
  end

  defp installed!(ctx) do
    lay!(ctx, "markets", %{
      "entry" => "index.html",
      "canvas" => %{}
    })

    {:ok, _} =
      Arca.CanvasVersions.publish(
        Sanctum.Context.actor(ctx),
        Prima.EntryRef.canvas_key("local", "markets"),
        %{Arca.CanvasVersions.empty() | working: "1.0.0"},
        0
      )

    for name <- ~w(slot-dash tile-dash hidden-dash),
        do: lay!(ctx, name, %{"entry" => "index.html", "frame" => %{}})
  end

  defp app(tincture, placement, order, minimised \\ false) do
    %{
      "tincture" => "t:local.#{tincture}",
      "placement" => placement,
      "order" => order,
      "minimised" => minimised
    }
    |> Map.merge(
      case placement do
        "window" -> %{"geometry" => %{"x" => 2500, "y" => 2000, "w" => 3000, "h" => 4000}}
        "tile" -> %{"side" => "right", "share" => 2500}
      end
    )
  end

  # The desk: a window under a tile, and a window kept minimised.
  defp layout!(ctx, user) do
    document = %{
      "version" => 4,
      "daily" => "t:local.markets",
      "workspace" => "t:local.markets",
      "postures" => %{
        "desk" => %{
          "tinctures" => [
            app("slot-dash", "window", 0),
            app("tile-dash", "tile", 1),
            app("hidden-dash", "window", 2, true)
          ]
        }
      }
    }

    {:ok, layout} = Prima.Layout.validate(document)
    {:ok, _revision} = Arca.Layouts.publish(Sanctum.Context.actor(ctx), user.user_id, layout, 0)
    :ok
  end

  # The person's choice, made on Settings' Preferences page.
  defp choose_dock!(conn, hide) do
    {page, _html} = mount_athanor(conn, "/settings/preferences")
    page |> element(~s([phx-click="set_dock"][phx-value-hide="#{hide}"])) |> render_click()
  end

  defp shell!(conn, ctx, user) do
    installed!(ctx)
    layout!(ctx, user)
    {view, _html} = mount_desktop(conn)
    view
  end

  defp frames(view), do: :sys.get_state(view.pid).socket.assigns.frames

  defp app_frame(view, name),
    do: Frames.get(frames(view), {:app, "daily", "t:local.#{name}"})

  defp control(view, frame, action),
    do: element(view, ~s(#canvas-frame-#{frame.id} [data-canvas-action="#{action}"]))

  # Every wrapper in the stream in document order, with its iframe's id and
  # source.
  defp wrappers(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#canvas-frames > *")
    |> Enum.map(fn child ->
      iframe = LazyHTML.query(child, "iframe")

      {LazyHTML.attribute(child, "id"), LazyHTML.attribute(iframe, "id"),
       LazyHTML.attribute(iframe, "src")}
    end)
  end

  test "a window and a tile wear the shell's chrome; the full frame its capsule", %{
    conn: conn,
    ctx: ctx,
    user: user
  } do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")
    tile = app_frame(view, "tile-dash")

    # A title bar after the frame, with the app's name and its four controls.
    for frame <- [window, tile],
        action <- ~w(minimise full close),
        do: assert(has_element?(control(view, frame, action)))

    assert has_element?(
             view,
             ~s(#canvas-frame-#{window.id} [data-canvas-grip="#{window.id}"]),
             "slot-dash"
           )

    assert has_element?(control(view, window, "tile"))
    assert has_element?(control(view, tile, "window"))

    html = render(view)
    assert html =~ ~r/id="#{window.id}"[^>]*>(<\/iframe>)?\s*<div class="canvas-titlebar"/

    # A window is resized from eight edges and corners; a tile from its
    # inner divider alone.
    for edge <- ~w(n s e w ne nw se sw),
        do:
          assert(
            has_element?(
              view,
              ~s(#canvas-frame-#{window.id} .canvas-edge[data-canvas-edge="#{edge}"])
            )
          )

    assert has_element?(view, ~s(#canvas-frame-#{tile.id} .canvas-divider[data-canvas-edge="w"]))
    refute has_element?(view, ~s(#canvas-frame-#{tile.id} .canvas-edge))

    # The tile is the topmost app: the active one, ringed; what each takes
    # when it changes placement is rendered for the keys.
    assert has_element?(
             view,
             ~s(#canvas-frame-#{tile.id}.canvas-active[data-canvas-active="true"])
           )

    assert has_element?(view, ~s(#canvas-frame-#{window.id}[data-canvas-active="false"]))
    assert has_element?(view, ~s(#canvas-frame-#{window.id}[data-canvas-tile-share="3000"]))

    assert has_element?(
             view,
             ~s(#canvas-frame-#{tile.id}[data-canvas-window="6800 800 3000 7000"])
           )

    refute has_element?(view, ~s(#canvas-frame-#{window.id} [aria-label="Tincture controls"]))
  end

  test "each control of a title bar reaches the shell and changes what its app stands as", %{
    conn: conn,
    ctx: ctx,
    user: user
  } do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")
    tile = app_frame(view, "tile-dash")

    # Tile or window toggles: the window, its middle on the left, tiles at
    # the left at its own width; the tile becomes a window where it stood.
    control(view, window, "tile") |> render_click()
    assert %{placement: {:tile, :left, 3000}} = app_frame(view, "slot-dash")

    control(view, tile, "window") |> render_click()

    assert %{placement: {:window, %{x: 6800, y: 800, w: 3000, h: 7000}}} =
             app_frame(view, "tile-dash")

    control(view, tile, "full") |> render_click()
    assert %{placement: :full} = app_frame(view, "tile-dash")

    control(view, window, "minimise") |> render_click()
    assert %{minimised: true, visible: false} = app_frame(view, "slot-dash")

    render_hook(view, "app_restore", %{"ref" => "t:local.slot-dash"})
    control(view, app_frame(view, "slot-dash"), "close") |> render_click()
    assert app_frame(view, "slot-dash") == nil
  end

  test "a title bar shows the app's name first and the title it set after it; the dock shows the name alone",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")
    title = "Your vault: the names of your stored credentials and where each may go"

    render_hook(view, "frame_verb", %{
      "frame" => window.id,
      "message" => Prima.TinctureWire.shell_message(:title, window.id, %{"title" => title})
    })

    bar = ~s(#canvas-frame-#{window.id} [data-canvas-grip="#{window.id}"])
    assert has_element?(view, "#{bar} .canvas-app-name", "slot-dash")
    refute has_element?(view, "#{bar} .canvas-app-name", "Your vault")
    assert has_element?(view, ~s(#{bar} .canvas-app-title[title="#{title}"]), title)

    dock = ~s(#canvas-dock-apps [data-canvas-dock-app="t:local.slot-dash"])
    assert has_element?(view, dock, "slot-dash")
    refute has_element?(view, dock, "Your vault")

    # A title that only repeats the name is not shown twice.
    render_hook(view, "frame_verb", %{
      "frame" => window.id,
      "message" => Prima.TinctureWire.shell_message(:title, window.id, %{"title" => "slot-dash"})
    })

    refute has_element?(view, "#{bar} .canvas-app-title")
  end

  # The dock holds what is open and nothing else; whether it hides by itself
  # is the person's, read as the desktop opens and told as they change it.
  test "the dock hides by itself only for a person who chose it, its edge drawn then, and goes with the last tincture",
       %{conn: conn, ctx: ctx, user: user} do
    hides = ~s(#canvas-dock[data-canvas-autohide="true"])

    view = shell!(conn, ctx, user)
    assert has_element?(view, "#canvas-dock")
    refute has_element?(view, hides)
    refute has_element?(view, "#canvas-dock-edge")

    # Chosen on one screen, it holds on every one of the person's.
    {other, _html} = mount_desktop(conn)
    choose_dock!(conn, true)

    for screen <- [view, other] do
      assert has_element?(screen, hides)
      assert has_element?(screen, "#canvas-dock-edge")
    end

    {view, _html} = mount_desktop(conn)
    assert has_element?(view, hides)

    # Each item brought to the front and closed, until none is left.
    for name <- ["tile-dash", "slot-dash", "hidden-dash"] do
      item = element(view, ~s(#canvas-dock-apps [data-canvas-dock-app="t:local.#{name}"]))
      if has_element?(item), do: render_click(item)
      render_click(view, "frame_close", %{"frame" => app_frame(view, name).id})
    end

    refute has_element?(view, "#canvas-dock")
    refute has_element?(view, "#canvas-dock-edge")
  end

  test "a full tincture shown hides the dock by itself, and the person's own setting stands again once it is not",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    tile = app_frame(view, "tile-dash")
    hides = ~s(#canvas-dock[data-canvas-autohide="true"])
    item = element(view, ~s(#canvas-dock-apps [data-canvas-dock-app="t:local.tile-dash"]))
    refute has_element?(view, hides)

    control(view, tile, "full") |> render_click()
    assert has_element?(view, hides)
    assert has_element?(view, "#canvas-dock-edge")

    # Minimised, it covers nothing; restored, it is full again.
    render_click(view, "frame_minimise", %{"frame" => tile.id})
    assert has_element?(view, "#canvas-dock")
    refute has_element?(view, hides)
    refute has_element?(view, "#canvas-dock-edge")
    render_click(item)
    assert has_element?(view, hides)

    # A person whose dock hides keeps it hidden after the tincture closes.
    choose_dock!(conn, true)
    render_click(view, "frame_close", %{"frame" => tile.id})
    assert has_element?(view, hides)
  end

  test "the dock lists the canvas's apps, the active one marked and a minimised one dimmed, and a click raises or restores",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")
    dock = "#canvas-dock #canvas-dock-apps"

    assert has_element?(
             view,
             ~s(#{dock} [data-canvas-dock-app="t:local.tile-dash"][data-canvas-active="true"][aria-pressed="true"]),
             "tile-dash"
           )

    assert has_element?(
             view,
             ~s(#{dock} [data-canvas-dock-app="t:local.slot-dash"][data-canvas-active="false"][data-canvas-minimised="false"])
           )

    # Minimised in the layout and never opened: on the dock, dimmed.
    assert has_element?(
             view,
             ~s(#{dock} [data-canvas-dock-app="t:local.hidden-dash"][data-canvas-minimised="true"])
           )

    assert app_frame(view, "hidden-dash") == nil

    # A click on the window raises it: it is the active one now.
    view
    |> element(~s(#{dock} [data-canvas-dock-app="t:local.slot-dash"]))
    |> render_click()

    assert has_element?(view, ~s(#canvas-frame-#{window.id}[data-canvas-active="true"]))

    assert has_element?(
             view,
             ~s(#{dock} [data-canvas-dock-app="t:local.slot-dash"][data-canvas-active="true"])
           )

    # A click on the minimised one restores it, opened and raised.
    view
    |> element(~s(#{dock} [data-canvas-dock-app="t:local.hidden-dash"]))
    |> render_click()

    assert %{minimised: false, visible: true} = hidden = app_frame(view, "hidden-dash")
    assert has_element?(view, ~s(#canvas-frame-#{hidden.id}[data-canvas-active="true"]))

    # Minimised through its chrome, it stays on the dock, dimmed.
    control(view, hidden, "minimise") |> render_click()

    assert has_element?(
             view,
             ~s(#{dock} [data-canvas-dock-app="t:local.hidden-dash"][data-canvas-minimised="true"])
           )
  end

  test "an app's frame is the same frame across a raise, a tile and a full, its wrapper where it was in the stream",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")
    before = wrappers(view)
    assert {["canvas-frame-#{window.id}"], [window.id], [window.src]} in before

    for {event, params} <- [
          {"frame_raise", %{}},
          {"frame_tile", %{"side" => "left", "share" => 3000}},
          {"frame_raise", %{}},
          {"frame_full", %{}},
          {"frame_move", %{"geometry" => %{"x" => 100, "y" => 100, "w" => 4000, "h" => 4000}}}
        ] do
      render_hook(view, event, Map.put(params, "frame", window.id))

      assert %{id: id, src: src} = app_frame(view, "slot-dash")
      assert {id, src} == {window.id, window.src}, event
      assert wrappers(view) == before, event
    end

    # Each gesture was made: the last one leaves the app a window again.
    assert %{placement: {:window, %{x: 100, y: 100, w: 4000, h: 4000}}} =
             app_frame(view, "slot-dash")
  end

  describe "a full app's More options" do
    # The daily thread's canvas with `apps` as its tinctures in `posture`,
    # published over the layout.
    defp lay_out!(ctx, user, canvas_tincture, posture, apps) do
      document = %{
        "version" => 4,
        "daily" => canvas_tincture,
        "workspace" => canvas_tincture,
        "postures" => %{posture => %{"tinctures" => apps}}
      }

      {:ok, layout} = Prima.Layout.validate(document)
      {:ok, _revision} = Arca.Layouts.publish(Sanctum.Context.actor(ctx), user.user_id, layout, 0)

      :ok
    end

    defp full(tincture, order),
      do: %{
        "tincture" => "t:local.#{tincture}",
        "placement" => "full",
        "order" => order,
        "minimised" => false
      }

    defp menu(view, frame, item),
      do: element(view, ~s(#capsule-menu-#{frame.id} [data-canvas-menu="#{item}"]))

    # More options pressed: the page shows the menu, which no push does, so
    # the press is read as the browser runs it. The menu starts hidden by
    # its class, which the toggle's inline display overrides (a `hidden`
    # attribute it could not), and the button toggles exactly that menu.
    defp open_menu!(view, frame) do
      menu = "capsule-menu-#{frame.id}"
      html = view |> render() |> LazyHTML.from_fragment()

      [button] =
        html
        |> LazyHTML.query(~s(#canvas-frame-#{frame.id} button[data-canvas-action="more"]))
        |> Enum.to_list()

      assert LazyHTML.attribute(button, "aria-controls") == [menu]
      assert LazyHTML.attribute(button, "aria-expanded") == ["false"]
      [click] = LazyHTML.attribute(button, "phx-click")

      assert ["toggle", %{"to" => "#" <> ^menu}] =
               click |> Jason.decode!() |> Enum.find(&match?(["toggle", _], &1))

      [list] = html |> LazyHTML.query("#" <> menu) |> Enum.to_list()
      assert LazyHTML.attribute(list, "hidden") == []
      assert "hidden" in (list |> LazyHTML.attribute("class") |> hd() |> String.split())
      :ok
    end

    defp settled!(view, check),
      do: Prima.Test.Wait.wait_until(fn -> render(view) && check.() end, 2_000, "the shell")

    test "at a phone's width, the only open app minimised from it is restored from the dock",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "hand", [full("slot-dash", 0)])
      {view, _html} = mount_desktop(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)
      app = app_frame(view, "slot-dash")

      assert has_element?(
               view,
               ~s(#canvas-frame-#{app.id} button[data-canvas-action="more"][aria-controls="capsule-menu-#{app.id}"])
             )

      assert has_element?(menu(view, app, "close"))

      :ok = open_menu!(view, app)
      menu(view, app, "minimise") |> render_click()

      assert %{minimised: true, visible: false} = app_frame(view, "slot-dash")
      dock = ~s(#canvas-dock-apps [data-canvas-dock-app="t:local.slot-dash"])
      assert has_element?(view, dock <> ~s([data-canvas-minimised="true"]))

      view |> element(dock) |> render_click()

      assert %{id: id, minimised: false, visible: true} = app_frame(view, "slot-dash")
      assert id == app.id
    end

    test "lists the canvas's other open apps, and one chosen there is raised",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)

      lay_out!(ctx, user, "t:local.markets", "desk", [
        app("tile-dash", "window", 0),
        full("slot-dash", 1)
      ])

      {view, _html} = mount_desktop(conn)
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)
      full = app_frame(view, "slot-dash")

      other = ~s(#capsule-menu-#{full.id} [data-canvas-menu-app="t:local.tile-dash"])
      assert has_element?(view, other, "tile-dash")

      refute has_element?(
               view,
               ~s(#capsule-menu-#{full.id} [data-canvas-menu-app="t:local.slot-dash"])
             )

      :ok = open_menu!(view, full)
      view |> element(other) |> render_click()

      window = app_frame(view, "tile-dash")
      assert has_element?(view, ~s(#canvas-frame-#{window.id}[data-canvas-active="true"]))
    end

    test "minimises a launch from the picker, which shows the picker and comes back launched again",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.ghost", "desk", [])
      {view, _html} = mount_desktop(conn)
      settled!(view, fn -> has_element?(view, "#shell-picker") end)

      render_click(view, "select_tincture", %{"tincture" => "t:local.slot-dash"})
      launch = Frames.get(frames(view), {:full, "t:local.slot-dash"})
      assert %{visible: true} = launch
      refute has_element?(view, "#shell-picker")

      :ok = open_menu!(view, launch)
      menu(view, launch, "minimise") |> render_click()

      assert %{id: id, visible: false, state: :frozen} =
               Frames.get(frames(view), {:full, "t:local.slot-dash"})

      assert id == launch.id
      assert has_element?(view, "#shell-picker")

      render_click(view, "select_tincture", %{"tincture" => "t:local.slot-dash"})
      assert %{id: ^id, visible: true} = Frames.get(frames(view), {:full, "t:local.slot-dash"})
    end

    # R31: at a phone's width a tincture opened from Search is a launch
    # over the canvas, and minimised it vanished from every list.
    test "a launch over the canvas is an item of Open tinctures, and minimised at a phone's " <>
           "width it stays there and comes back from it",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "hand", [full("slot-dash", 0)])
      {view, _html} = mount_desktop(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)
      # In the hand every app is full: none goes back to a window.
      refute has_element?(menu(view, app_frame(view, "slot-dash"), "window"))

      render_click(view, "select_tincture", %{"tincture" => "t:local.tile-dash"})
      launch = Frames.get(frames(view), {:full, "t:local.tile-dash"})
      assert %{visible: true} = launch
      item = ~s(#canvas-dock-apps [data-canvas-dock-app="#{launch.id}"])
      assert has_element?(view, item <> ~s([data-canvas-active="true"]), "tile-dash")

      :ok = open_menu!(view, launch)
      menu(view, launch, "minimise") |> render_click()

      assert %{id: id, visible: false} = Frames.get(frames(view), {:full, "t:local.tile-dash"})
      assert id == launch.id
      assert has_element?(view, item <> ~s([data-canvas-minimised="true"]), "tile-dash")

      view |> element(item) |> render_click()
      assert %{id: ^id, visible: true} = Frames.get(frames(view), {:full, "t:local.tile-dash"})
    end

    test "minimising a launch shows the canvas, a launch minimised before it staying minimised",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "hand", [full("slot-dash", 0)])
      {view, _html} = mount_desktop(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)

      render_click(view, "select_tincture", %{"tincture" => "t:local.tile-dash"})
      first = Frames.get(frames(view), {:full, "t:local.tile-dash"})
      render_click(view, "frame_minimise", %{"frame" => first.id})
      render_click(view, "select_tincture", %{"tincture" => "t:local.hidden-dash"})
      second = Frames.get(frames(view), {:full, "t:local.hidden-dash"})
      render_click(view, "frame_minimise", %{"frame" => second.id})

      assert {false, false, true} ==
               {Frames.get(frames(view), {:full, "t:local.tile-dash"}).visible,
                Frames.get(frames(view), {:full, "t:local.hidden-dash"}).visible,
                app_frame(view, "slot-dash").visible}
    end

    test "an app's item pressed while a launch shows switches to that app, the launch kept " <>
           "on the dock",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "hand", [full("slot-dash", 0)])
      {view, _html} = mount_desktop(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)

      render_click(view, "select_tincture", %{"tincture" => "t:local.tile-dash"})
      launch = Frames.get(frames(view), {:full, "t:local.tile-dash"})
      assert %{visible: false} = app_frame(view, "slot-dash")

      view
      |> element(~s(#canvas-dock-apps [data-canvas-dock-app="t:local.slot-dash"]))
      |> render_click()

      assert %{visible: true} = app_frame(view, "slot-dash")
      assert %{visible: false} = Frames.get(frames(view), {:full, "t:local.tile-dash"})

      assert has_element?(
               view,
               ~s(#canvas-dock-apps [data-canvas-dock-app="#{launch.id}"][data-canvas-minimised="true"])
             )
    end

    # R40: a full app at a desk had no way back to a window but a key.
    # N12: Escape typed on More or in its menu shuts the menu and hands
    # the keyboard back to More, as the browser runs the capsule's key
    # binding; it pushes nothing, so no window closes.
    test "Escape on a full app's More menu shuts it and gives the keyboard back to More",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "desk", [full("slot-dash", 0), full("tile-dash", 1)])
      {view, _html} = mount_desktop(conn)
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "tile-dash")) end)
      full = app_frame(view, "tile-dash")
      :ok = open_menu!(view, full)
      more = "#capsule-#{full.id} [data-canvas-action=more]"

      # LiveView hears a key on the element that has it: More and every
      # item of its menu, the other open tinctures among them.
      keyed =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#{more}, #capsule-menu-#{full.id} [role=menuitem]")
        |> Enum.to_list()

      assert length(keyed) >= 4

      for element <- keyed do
        assert LazyHTML.attribute(element, "phx-key") == ["Escape"]
        [keydown] = LazyHTML.attribute(element, "phx-keydown")
        ops = Jason.decode!(keydown)

        assert Enum.any?(ops, &match?(["hide", %{"to" => "#capsule-menu-" <> _}], &1))

        assert Enum.any?(
                 ops,
                 &match?(["set_attr", %{"attr" => ["aria-expanded", "false"], "to" => ^more}], &1)
               )

        assert Enum.any?(ops, &match?(["focus", %{"to" => ^more}], &1))
        refute Enum.any?(ops, &match?(["push", _], &1))
      end

      # Escape typed anywhere else on the page shuts it too, and leaves the
      # keyboard where it is.
      [menu] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#capsule-menu-#{full.id}")
        |> Enum.to_list()

      assert LazyHTML.attribute(menu, "phx-key") == ["Escape"]
      [window_key] = LazyHTML.attribute(menu, "phx-window-keydown")
      ops = Jason.decode!(window_key)
      assert Enum.any?(ops, &match?(["hide", %{"to" => "#capsule-menu-" <> _}], &1))
      refute Enum.any?(ops, &match?(["focus", _], &1))
      refute Enum.any?(ops, &match?(["push", _], &1))
    end

    test "a full app over the canvas at a desk goes back to a window from its menu; a launch " <>
           "offers no window",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "desk", [full("slot-dash", 0)])
      {view, _html} = mount_desktop(conn)
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)
      full = app_frame(view, "slot-dash")

      assert has_element?(
               view,
               ~s(#capsule-menu-#{full.id} [data-canvas-menu="window"]),
               "Back to window"
             )

      :ok = open_menu!(view, full)
      menu(view, full, "window") |> render_click()

      assert %{id: id, placement: {:window, _geometry}} = app_frame(view, "slot-dash")
      assert id == full.id

      render_click(view, "select_tincture", %{"tincture" => "t:local.tile-dash"})
      launch = Frames.get(frames(view), {:full, "t:local.tile-dash"})
      refute has_element?(menu(view, launch, "window"))
    end

    # R34: a tincture's own window offered no Share.
    test "a full app of the person's own offers Share, which opens the sharing sheet",
         %{conn: conn, ctx: ctx, user: user} do
      installed!(ctx)
      lay_out!(ctx, user, "t:local.markets", "desk", [full("slot-dash", 0)])
      {view, _html} = mount_desktop(conn)
      settled!(view, fn -> match?(%{visible: true}, app_frame(view, "slot-dash")) end)
      full = app_frame(view, "slot-dash")
      refute render(view) =~ ~s(data-kind="share")

      :ok = open_menu!(view, full)
      menu(view, full, "share") |> render_click()

      assert render(view) =~ ~s(data-kind="share")
      assert render(view) =~ "slot-dash"
    end
  end

  test "a window's Share opens the sharing sheet of its tincture",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")
    refute render(view) =~ ~s(data-kind="share")

    control(view, window, "share") |> render_click()

    assert render(view) =~ ~s(data-kind="share")

    # Made once confirmed, and said on the page it was asked from.
    view
    |> form(~s([data-kind="share"] form), %{"audience" => "everyone"})
    |> render_submit()

    refute render(view) =~ "Shared."

    {:ok, [%{ref: ref, operation: "share.create"}]} =
      Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), user.user_id)

    Sanctum.TestContext.prove!(%{ctx | user_id: user.user_id}, ref)

    Prima.Test.Wait.wait_until(
      fn -> render(view) =~ "Shared." end,
      2_000,
      "the desktop said the share was made"
    )
  end

  # R52: the chord tiles a window, and with none open walks the threads.
  test "the tile control names what its chord does with no tincture open",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")

    assert has_element?(
             view,
             ~s|#canvas-frame-#{window.id} [data-canvas-action="tile"][title="Tile at the side (Ctrl+Alt+Left or Right; with no tincture open, the same keys walk today's thread and your workspaces)"]|
           )
  end

  test "the minimise control says its key works while the page has the focus",
       %{conn: conn, ctx: ctx, user: user} do
    view = shell!(conn, ctx, user)
    window = app_frame(view, "slot-dash")

    assert has_element?(
             view,
             ~s|#canvas-frame-#{window.id} [data-canvas-action="minimise"][title="Minimise (Ctrl+Alt+M while the page has the focus)"]|
           )
  end
end
