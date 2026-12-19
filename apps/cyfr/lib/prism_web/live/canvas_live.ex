# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CanvasLive do
  @moduledoc """
  The canvas layer: the person's layout read for the posture their client
  reports, every frame the shell holds (`Prism.Frames`) drawn where its
  placement puts it, the chrome the shell draws around each app, and the
  dock.

  It reads the layout through `Compendium.layout/2` and draws the canvas
  of the thread shown filling the apps' area (the whole layer;
  a hidden canvas's frame is held invisible and frozen, and a validation
  frame is hidden and inert, its place saying which version is tried while
  it is the shown thread's), narrowed by the tiles beside it; its tiles
  at their edge and share; its windows at their geometry; and the active
  `full` frame over the whole apps' area, with its capsule inside it.
  The apps' area is the desktop's, from the screen's top to its foot;
  the dock floats over it. Geometry and shares are
  hundredths of a percent of the apps' area. While a full frame is shown
  every other layer is `inert`, so no key reaches a control it covers; the
  full frame and its capsule stay reachable.

  The page stacks by z-index alone, from the bottom: the canvas's frame
  (0); tiles (20); the windows shown, 30 plus each one's rank in the
  stacking order, whatever the layout's orders are (at most 32 apps, so up
  to 61); a workspace thread's browser view (62); a thread's playground
  window (63); a full app (64); the
  canvas's own controls, 66 to 69 (the dock
  66, the dock's edge 67,
  the layout note 68, the connection notice 69); the
  strip and the panel (70, `PrismWeb.AquaPanelLive`; 71 in the hand,
  where a list or the panel covers the strip's bar); Settings, over all of these
  (72, `PrismWeb.Layouts`); the dock while something waits for the
  person, over Settings too (73); the command palette (80); and
  the system layer's prompts, which the
  browser draws in its top layer above every z-index. Raising an app
  restyles its wrapper and never moves it. A window or tile raised above a
  full app hides it (`Prism.Frames`); the full app keeps its placement
  until it is raised again.

  Each app's wrapper carries what it stands as for the hook:
  `data-canvas-place` (`window`, `tile` or `full`),
  `data-canvas-minimised`, `data-canvas-geometry` (`x y w h`) or
  `data-canvas-side` and `data-canvas-share`, `data-canvas-active` (the
  app the keys and the ring act on: the shown full app, or else the
  topmost shown window or tile), and what the app takes when it changes
  placement, from one rule here: a window's `data-canvas-tile-share` (the
  share it takes as a tile) and a tile's or full app's `data-canvas-window`
  (the geometry it takes as a window).

  A window or a tile wears the shell's chrome, drawn outside its iframe so
  no app draws or presses it: a title bar (`data-canvas-grip`, the app's
  icon and name, and five controls: share, minimise, tile or window, full
  and close, which push `share_tincture`, `frame_minimise`, `frame_tile`
  or `frame_move`, `frame_full` and `frame_close` to the shell), and the edges a window is
  resized from or the divider a tile is (`data-canvas-edge`). The hook
  turns a drag, a resize, a drop on a screen edge and the keys into the
  shell's arrangement events (`PrismWeb.ShellLive`), one per settled
  gesture.

  A full app wears the capsule instead, inside its wrapper: a visit's
  owner named ("‹tincture›, ‹owner›'s"), More options, which opens a menu
  of minimise (`frame_minimise`), Back to window for an app over the
  canvas at a desk (`frame_move`, as the window chord makes it), Share for
  a tincture of the person's own (`share_tincture`), close
  (`close_active_tincture`) and the other open tinctures, each pushing
  what its dock item pushes, and close. Each close names the frame it
  was pressed on. At a phone's width the dock draws each open tincture as
  its icon, so one minimised there comes back with a tap.

  A workspace thread's browser view (`browser`, the shell's: the thread
  and where its arrangement places the view, `Prism.Arrangement.browser/1`)
  is a window of CYFR's own, never a frame: the view the shell renders
  into the `browser_view` slot (`PrismWeb.ShellLive.BrowserLive`), in a
  wrapper that carries `data-canvas-frame="browser"` and wears the
  chrome's title bar, with minimise as its one control, and a window's
  edges, so the hook moves, resizes and minimises it as it does a window,
  sending the same events naming the frame `browser`. It stands at 62,
  above the apps' windows and under a full app. Its title bar, edges and
  dock entry are drawn, and it is shown, only while the view has
  something to show (the assign's `shown`, which the view tells the
  shell); otherwise the wrapper stays, hidden, holding the view. In the
  hand, where every app is full, it is full too: no title bar, edges or
  geometry, a capsule with minimise its one control, and minimised and
  restored as an app is there.

  A thread's playground window (`playground`, the shell's: the thread,
  where its document places the window or else where its canvas declares
  it, `Prism.Arrangement.playground/2`, the page's address and a reload
  count) stands as the browser view does, at 63, and is chromed, moved,
  resized, minimised and restored as it is, its frame `playground`. It
  holds one iframe of the page Aqua wrote, under the playground's sandbox
  (`Compendium.tincture_playground_sandbox_tokens/0`) and no hook: no
  bridge attaches to it, it carries no frame id or kind, and nothing it
  sends reaches the shell. Its id carries the reload count, so a count
  the shell moves replaces the iframe, which loads the page again. Being
  a window, its rectangle reaches every canvas frame in `covered`.

  The dock (`#canvas-dock`) floats over the foot of the canvas and takes no
  room of the apps' area. It stands
  while anything is open or waits. After the open tinctures it tells what
  waits for the person (`waiting`, `PrismWeb.ShellLive.Waiting`): the
  fallen canvas's notice in a few words (`notice`, its press opening what
  the system layer says of it), how many confirmations, questions and
  requests wait, whose press dispatches `cyfr:bring-back` in the page,
  which every system layer's hook on it hears, so each layer draws again
  what it put away and still waits; a passkey that waits to be added, the
  way to Devices; the files offered, the way to Files; and a newer
  version of the canvas their threads are drawn on, whose press
  (`canvas_newer`) opens Preferences at Canvases and whose second control
  (`canvas_newer_close`) puts it away for that version. While any of
  them stands the dock never hides, and it draws over Settings' window.
  Before them, "Open tinctures", every
  tincture the person has open whoever opened it (`data-canvas-dock-app`,
  the active one marked, a minimised one dimmed, another person's named
  with its owner): the apps of the thread shown (a click raises one,
  `frame_raise`, or restores it, `app_restore`), then every full launch the
  shell holds, the person's own and visits alike (a click shows it again,
  `select_tincture` or `open_visit`, which reads the share again; each
  marked `from: "dock"`, so the shell, once the tincture shows, leaves a
  page over the desktop and moves the keyboard into its window,
  `frame_focus`), and the browser view and the playground window while
  minimised. The list is derived at each render from the frames the shell
  holds, the thread's arrangement (the apps it holds minimised) and the
  tinctures shared with the person (`shared`, the shell's, which names a
  visit's owner); it keeps nothing of its own and grants no right.

  A dock that hides by itself (`autohide`, the person's choice on Settings'
  Preferences page, and any dock while a tincture, or in the hand the browser view
  or the playground, fills the screen) stands below the screen's foot until the pointer is at
  that edge or on the dock, the keyboard is in it, or a swipe up from the
  edge raises it for a moment. The edge is a strip of Prism's own
  (`#canvas-dock-edge`), since a tincture's frame would keep the pointer:
  drawn while such a dock hides, and in the hand always, where a sideways
  swipe along it or the dock moves to the next or the previous thread.

  The posture is the client's: the `Canvas` hook (`assets/js/canvas/`)
  reports `hand` or `desk` as the event `posture`, and any other value is
  ignored. Before the first report the canvas draws `desk`. Each
  layout read is sent to the shell whole, as
  `{PrismWeb.CanvasLive, :layout, posture, read}` (`Compendium.layout/2`'s
  answer), and the shell opens, stands and discards frames for the
  thread shown in that posture (`Prism.Frames.show_thread/6`); a read
  that fails is sent as `{PrismWeb.CanvasLive, :layout_unavailable}`. The
  canvas itself opens no frame and holds no credential. An update with
  `reload: true` reads the layout again.

  Assigns: `context`, `frames` (the shell's `Prism.Frames`), `tinctures`
  (the shell's tincture cards), `shared` (the tinctures shared with the
  person, as the shell lists them), `arrangement` (the shell's threads in
  order, each with its subject `id`, its `title`, the canvas it runs and
  the apps its arrangement places in the posture; `nil` before the
  shell's first read, when no waiting app is drawn), `autohide` (whether
  the dock hides by itself), `browser` (nil on
  the daily thread and before a workspace thread's arrangement is read),
  `playground` (nil while the thread shown has no page or its canvas
  declares no playground).

  The hook sits on an empty element of its own, `#<id>-hook`, after the
  frames, which carries `data-posture`; it reads the layer as that
  element's parent, and its pushes go from that element. It relays the
  shell's `frame_state`, `frame_credential`, `canvas_installed` and
  `canvas_answer` pushes to each frame's bridge, wears the visible
  desktop's chrome the shell pushes (`chrome`) on the page's root, and
  sends each canvas frame its posture and the
  rectangles of the windows over it (a tile narrows the canvas's frame
  instead of covering it, and a full app's cover is the frozen state). A
  canvas or validation frame carries `data-frame-kind="canvas"`, so its
  bridge hands it the canvas's handshake and forwards its messages as a
  canvas's.

  An iframe is never moved in the document, since a moved frame reloads:
  no patch removes or re-inserts a held frame's iframe or any element
  around it, and only that frame's own discard removes it. The page's
  patch moves an element when an earlier sibling is removed or one whose
  presence varies appears or disappears before it, so the frames' wrappers
  are a stream: the only children of one `phx-update="stream"` container,
  where a patch updates a child in place and never re-adds it, and in each
  wrapper the iframe comes first, with the chrome or the capsule after it,
  so a placement that adds or drops them never moves the iframe. Every
  update streams each held frame, a wrapper already drawn patched where it
  stands and a new one appended, so frames keep the order they were opened
  in, and deletes the wrapper of each frame no longer held. In the layer
  the container follows only the geometry and status elements, which are
  always drawn; the hook's element, the layout note and the dock follow
  it. The shell draws nothing whose presence varies before the layer.

  No element around the frames, up to the page's root, carries a hook or
  an event binding. The page locks the element an event is pushed from
  until its reply and patches a copy of it meanwhile; a wrapper deleted
  then is removed from the document but kept in the copy, which the reply
  puts back, and the discarded frame would load again. The chrome's
  controls are inside a wrapper, never around one.

  A full app's capsule carries an id of its own. A stream's item is drawn
  afresh at every update, which gives a function component's single root
  a new key, and the page replaces such a root with no id of its own
  rather than patching it: the Close under a person's pressed pointer
  would be replaced with it, and the release, ending on another element,
  would click nothing.
  """

  use PrismWeb, :live_component

  alias Phoenix.LiveView.JS
  alias Prism.Frames

  @postures Prima.Layout.postures()
  @max_fraction 10_000
  # Tiles stand at 20 beside the canvas (0), the windows shown from 30 by
  # their rank.
  @tile_z 20
  @window_z 30
  @browser_z 62
  @playground_z 63

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       posture: "desk",
       loaded: nil,
       arrangement: nil,
       layout_unavailable: false,
       frames: Frames.new(),
       streamed: nil,
       tinctures: [],
       autohide: false,
       waiting: %{answers: 0, offers: 0, passkeys: 0, canvas: nil},
       notice: nil,
       athanor_route: nil,
       shared: [],
       browser: nil,
       playground: nil,
       browser_view: []
     )}
  end

  @impl true
  def update(%{reload: true} = assigns, socket) do
    update(Map.delete(assigns, :reload), assign(socket, :loaded, nil))
  end

  def update(assigns, socket) do
    socket = socket |> assign(assigns) |> stream_frames()

    if connected?(socket) and socket.assigns.loaded != socket.assigns.posture do
      {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, load(&1)})
      {:ok, socket}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event("posture", %{"posture" => posture}, socket) when posture in @postures do
    if posture == socket.assigns.posture do
      {:noreply, socket}
    else
      CyfrWeb.ContextGuard.guard(socket, fn socket ->
        {:noreply, socket |> assign(:posture, posture) |> load()}
      end)
    end
  end

  def handle_event("posture", _params, socket), do: {:noreply, socket}

  # Every frame held, streamed: a wrapper already drawn is updated where it
  # stands, a new one is appended after the rest, and the wrapper of a
  # frame no longer held is deleted. A wrapper is never deleted and
  # inserted in one update, which would re-insert it. The stream's ids are
  # the wrappers', so it is configured once the component's id is known.
  defp stream_frames(%{assigns: %{streamed: nil, id: id}} = socket) do
    socket
    |> stream_configure(:frames, dom_id: &wrapper_id(id, &1.id))
    |> stream(:frames, [])
    |> assign(:streamed, MapSet.new())
    |> stream_frames()
  end

  defp stream_frames(%{assigns: %{id: id, frames: frames, streamed: streamed}} = socket) do
    list = Frames.list(frames)
    held = MapSet.new(list, & &1.id)

    streamed
    |> MapSet.difference(held)
    |> Enum.reduce(socket, &stream_delete_by_dom_id(&2, :frames, wrapper_id(id, &1)))
    |> stream(:frames, list)
    |> assign(:streamed, held)
  end

  defp wrapper_id(id, frame_id), do: "#{id}-frame-#{frame_id}"

  # The layout for the posture, read under the caller's context. A read
  # that fails keeps what is drawn and marks the posture read, so the
  # next update does not read again; the next posture report does.
  defp load(socket) do
    %{context: ctx, posture: posture} = socket.assigns

    case Compendium.layout(ctx, posture) do
      {:ok, read} ->
        send(self(), {__MODULE__, :layout, posture, read})
        assign(socket, loaded: posture, layout_unavailable: false)

      {:error, _refusal} ->
        send(self(), {__MODULE__, :layout_unavailable})
        assign(socket, loaded: posture, layout_unavailable: true)
    end
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    # The shell's threads, current with every gesture.
    arrangement = assigns.arrangement
    visible = Frames.visible_canvas(assigns.frames)
    active = active_app(assigns.frames, visible)

    assigns =
      assign(assigns,
        visible: visible,
        active: active,
        boxes: boxes(assigns.frames),
        cards: Map.new(assigns.tinctures, &{&1.id, &1}),
        dock_apps: dock_apps(assigns, arrangement, visible, active),
        # Under a shown full frame every other layer is covered, and taken
        # out of reach so no key lands on a control nobody can see.
        covering: covering(assigns.frames)
      )

    # The dock stands while it holds anything. Its edge is the strip the
    # pointer finds a hidden dock by, and the swipes of the hand, whose
    # threads it moves between with nothing open too.
    waits = PrismWeb.ShellLive.Waiting.any?(assigns.waiting) or assigns.notice != nil

    dock =
      waits or assigns.dock_apps != [] or minimised_view?(assigns.browser) or
        minimised_view?(assigns.playground)

    # What fills the screen has the whole of it, whatever the person chose:
    # a full tincture, and in the hand a browser view or a playground.
    filled =
      assigns.covering != nil or
        (assigns.posture == "hand" and
           Enum.any?([assigns.browser, assigns.playground], &standing_view?/1))

    # While something waits the dock shows itself, whatever fills the
    # screen and whatever the person chose.
    hides = not waits and (assigns.autohide or filled)

    assigns =
      assign(assigns,
        dock: dock,
        waits: waits,
        dock_hides: hides,
        dock_edge: (dock and hides) or (assigns.posture == "hand" and visible != nil)
      )

    ~H"""
    <div id={@id} class="pointer-events-none absolute inset-0">
      <div id={"#{@id}-geometry"} phx-update="ignore"></div>
      <div id={"#{@id}-status"} phx-update="ignore">
        <div
          data-canvas-connection="connected"
          hidden
          class="absolute left-1/2 top-3 z-[69] -translate-x-1/2 rounded-full bg-black/70 px-3 py-1 text-xs text-white/90"
        >
          Disconnected. Reconnecting…
        </div>
      </div>

      <%!-- Every frame, in the order it was opened, as a stream: nothing
           before this container but the two elements above, which are
           always drawn. It fills the apps' area (the whole layer),
           clips a window hanging past the area's edge so the page
           never scrolls for it (a full app is fixed, which it does not
           clip), and sets no z-index, so it adds no stacking context. The
           sandbox and allow attributes are the rules' derivation, never
           written here. In each wrapper the iframe comes first and the
           chrome after it, so a placement that adds or drops the chrome
           never moves the iframe. --%>
      <div
        id={"#{@id}-frames"}
        phx-update="stream"
        class="pointer-events-none absolute inset-0 overflow-hidden"
      >
        <div
          :for={{wrapper_id, frame} <- @streams.frames}
          id={wrapper_id}
          data-canvas-frame={frame.id}
          data-canvas-place={place(frame)}
          data-canvas-minimised={app_attribute(frame, :minimised)}
          data-canvas-geometry={geometry_attribute(frame.placement)}
          data-canvas-side={side_attribute(frame.placement)}
          data-canvas-share={share_attribute(frame.placement)}
          data-canvas-tile-share={tile_share_attribute(frame.placement)}
          data-canvas-window={window_attribute(frame.placement)}
          data-canvas-active={app_frame?(frame) && to_string(frame.id == @active)}
          data-canvas-shown={to_string(frame.visible)}
          inert={inert?(frame, @covering)}
          tabindex={unless Frames.canvas_key?(frame.key), do: "-1"}
          class={frame_class(frame, frame.id == @active, @visible)}
          style={Map.get(@boxes, frame.id)}
        >
          <iframe
            :if={frame.state != :refused}
            id={frame.id}
            src={frame.src}
            sandbox={frame.sandbox}
            allow={if frame.allow not in [nil, ""], do: frame.allow}
            class={iframe_class(frame)}
            phx-hook="IframeBridge"
            data-frame-id={frame.id}
            data-frame-state={frame.state}
            data-frame-kind={if Frames.canvas_key?(frame.key), do: "canvas"}
            inert={frame.state == :frozen or match?({:validation, _}, frame.key)}
          />
          <div
            :if={frame.state == :refused}
            id={"tincture_state_#{frame.id}"}
            data-tincture-state={frame.refusal}
            class={[
              "flex items-center justify-center p-4 text-center text-sm text-text-muted",
              if(chrome?(frame), do: "canvas-app-body", else: "h-full w-full")
            ]}
          >
            <div class="space-y-3">
              <p>{refusal_sentence(frame.refusal)}</p>
            </div>
          </div>
          <p
            :if={trial_shown?(frame, @visible)}
            data-canvas-trial={frame.reference.version}
            class="text-sm text-text-muted"
          >
            Trying {frame.reference.name} {frame.reference.version}…
          </p>
          <.chrome :if={chrome?(frame)} frame={frame} card={Map.get(@cards, frame.tincture_id)} />
          <.iframe_capsule
            :if={frame.placement == :full}
            frame={frame}
            others={Enum.reject(@dock_apps, &(&1.frame == frame.id))}
            owner={owner_of(frame, @shared)}
            window={window_push(frame, @frames)}
          />
        </div>
      </div>

      <%!-- The thread's views, its browser view and its playground window:
           after the frames' container, so their presence moves no frame,
           in a box of the frames' container's own (the apps' area), so a view's geometry, in hundredths of that area as
           a window's, is drawn where the hook measures it. --%>
      <div class="pointer-events-none absolute inset-0 overflow-hidden">
        <%!-- The browser view of the workspace thread shown. --%>
        <div
          :if={@browser}
          id={"#{@id}-browser"}
          data-canvas-frame="browser"
          data-canvas-place={if(@posture == "hand", do: "full", else: "window")}
          data-canvas-geometry={
            @posture != "hand" && geometry_attribute({:window, @browser.placement.geometry})
          }
          data-canvas-shown={to_string(@browser.shown and not @browser.placement.minimised)}
          inert={@covering != nil}
          class={[
            if(@posture == "hand",
              do: "pointer-events-auto absolute inset-0 z-[64] flex flex-col bg-surface-base",
              else: "canvas-window pointer-events-auto absolute overflow-hidden"
            ),
            (@browser.placement.minimised or not @browser.shown) && "hidden"
          ]}
          style={@posture != "hand" && view_box(:browser, @browser.placement)}
        >
          <div
            :if={@browser.shown and @posture == "hand"}
            class="absolute right-4 top-4 z-30 flex items-center rounded-full border border-white/10 bg-black/55 shadow-lg backdrop-blur-md"
            role="toolbar"
            aria-label="Aqua's browser controls"
          >
            <button
              type="button"
              class="flex h-8 w-10 items-center justify-center rounded-full text-text-secondary transition-colors hover:bg-white/5 hover:text-text-primary"
              data-canvas-action="minimise"
              phx-click={JS.push("frame_minimise", value: %{frame: "browser"})}
              aria-label="Minimise"
              title="Minimise"
            >
              <svg
                class="h-4 w-4"
                fill="none"
                viewBox="0 0 24 24"
                stroke="currentColor"
                stroke-width="2"
              >
                <path stroke-linecap="round" d="M6 16h12" />
              </svg>
            </button>
          </div>
          <div
            :if={@browser.shown and @posture != "hand"}
            class="canvas-titlebar"
            data-canvas-grip="browser"
          >
            <span class="canvas-app-icon" aria-hidden="true"><.icon name="plug" /></span>
            <span class="canvas-app-name">Aqua's browser</span>
            <div class="canvas-controls" role="toolbar" aria-label="Aqua's browser controls">
              <button
                type="button"
                class="canvas-ghost"
                data-canvas-action="minimise"
                phx-click={JS.push("frame_minimise", value: %{frame: "browser"})}
                aria-label="Minimise"
                title="Minimise"
              >
                <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4 11h8" /></svg>
              </button>
            </div>
          </div>
          <div class="canvas-app-body overflow-y-auto p-3">
            {render_slot(@browser_view, @browser.thread)}
          </div>
          <div
            :for={edge <- if(@browser.shown and @posture != "hand", do: edges(:window), else: [])}
            class="canvas-edge"
            data-canvas-edge={edge}
            aria-hidden="true"
          >
          </div>
        </div>

        <%!-- A thread's playground window: its iframe first in it, so the
           chrome a posture adds or drops never moves the iframe. The
           iframe has no hook, frame id or kind: no bridge attaches to it.
           Its id carries the reload count, so a new count loads the page
           again. --%>
        <div
          :if={@playground}
          id={"#{@id}-playground"}
          data-canvas-frame="playground"
          data-canvas-place={if(@posture == "hand", do: "full", else: "window")}
          data-canvas-geometry={
            @posture != "hand" && geometry_attribute({:window, @playground.placement.geometry})
          }
          data-canvas-shown={to_string(not @playground.placement.minimised)}
          inert={@covering != nil}
          class={[
            if(@posture == "hand",
              do: "pointer-events-auto absolute inset-0 z-[64] flex flex-col bg-surface-base",
              else: "canvas-window pointer-events-auto absolute overflow-hidden"
            ),
            @playground.placement.minimised && "hidden"
          ]}
          style={@posture != "hand" && view_box(:playground, @playground.placement)}
        >
          <iframe
            id={"#{@id}-playground-#{@playground.reload}"}
            src={@playground.src}
            sandbox={Enum.join(Compendium.tincture_playground_sandbox_tokens(), " ")}
            referrerpolicy="no-referrer"
            title="Playground"
            class={
              if(@posture == "hand", do: "h-full w-full border-0", else: "canvas-app-body border-0")
            }
          />
          <div
            :if={@posture == "hand"}
            class="absolute right-4 top-4 z-30 flex items-center rounded-full border border-white/10 bg-black/55 shadow-lg backdrop-blur-md"
            role="toolbar"
            aria-label="Playground controls"
          >
            <button
              type="button"
              class="flex h-8 w-10 items-center justify-center rounded-full text-text-secondary transition-colors hover:bg-white/5 hover:text-text-primary"
              data-canvas-action="minimise"
              phx-click={JS.push("frame_minimise", value: %{frame: "playground"})}
              aria-label="Minimise"
              title="Minimise"
            >
              <svg
                class="h-4 w-4"
                fill="none"
                viewBox="0 0 24 24"
                stroke="currentColor"
                stroke-width="2"
              >
                <path stroke-linecap="round" d="M6 16h12" />
              </svg>
            </button>
          </div>
          <div :if={@posture != "hand"} class="canvas-titlebar" data-canvas-grip="playground">
            <span class="canvas-app-icon" aria-hidden="true"><.icon name="play" /></span>
            <span class="canvas-app-name">Playground</span>
            <div class="canvas-controls" role="toolbar" aria-label="Playground controls">
              <button
                type="button"
                class="canvas-ghost"
                data-canvas-action="minimise"
                phx-click={JS.push("frame_minimise", value: %{frame: "playground"})}
                aria-label="Minimise"
                title="Minimise"
              >
                <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4 11h8" /></svg>
              </button>
            </div>
          </div>
          <div
            :for={edge <- if(@posture != "hand", do: edges(:window), else: [])}
            class="canvas-edge"
            data-canvas-edge={edge}
            aria-hidden="true"
          >
          </div>
        </div>
      </div>

      <%!-- The `Canvas` hook, on an empty element of its own: the page locks
           the element an event is pushed from until its reply, and a locked
           element around the frames keeps a frame the layer discards while
           it waits. The hook reads the layer as this element's parent. --%>
      <div
        id={"#{@id}-hook"}
        phx-hook="Canvas"
        phx-target={@myself}
        data-posture={@posture}
      >
      </div>

      <%!-- The dock's edge, before what comes and goes: a patch that moved it
           would end a swipe in progress. --%>
      <div :if={@dock_edge} id="canvas-dock-edge" class="canvas-dock-edge" aria-hidden="true"></div>

      <p
        :if={@layout_unavailable}
        data-canvas-layout="unavailable"
        inert={@covering != nil}
        class="absolute bottom-16 left-3 z-[68] text-xs text-text-muted"
      >
        Your layout can't be read right now.
      </p>

      <%!-- The dock is Prism's: no canvas draws or reaches it. It holds the
           open tinctures, so with none open there is none, and scrolls
           sideways when they are more than the screen is wide. What the
           hook raises (`data-canvas-raised`) a patch keeps. --%>
      <nav
        :if={@dock}
        id="canvas-dock"
        aria-label="Open tinctures"
        data-canvas-autohide={@dock_hides && "true"}
        data-canvas-waits={@waits && "true"}
        phx-mounted={JS.ignore_attributes(["data-canvas-raised"])}
        class="canvas-dock pointer-events-auto"
      >
        <div class="canvas-dock-scroll">
          <div id="canvas-dock-apps" role="group" aria-label="Open tinctures">
            <button
              :for={app <- @dock_apps}
              type="button"
              phx-click={app.push}
              data-canvas-dock-app={app.ref}
              data-canvas-active={to_string(app.active)}
              data-canvas-minimised={to_string(app.minimised)}
              aria-pressed={to_string(app.active)}
              aria-label={app.title}
              title={app.title}
              class="canvas-dock-app"
            >
              <.app_icon icon={app.icon} />
              <span class="canvas-dock-app-name truncate">{app.name}</span>
            </button>
            <button
              :if={minimised_view?(@browser)}
              type="button"
              phx-click={JS.push("app_restore", value: %{ref: "browser"})}
              data-canvas-dock-app="browser"
              data-canvas-minimised="true"
              aria-label="Aqua's browser, minimised: restore it"
              title="Aqua's browser, minimised: restore it"
              class="canvas-dock-app"
            >
              <span class="canvas-app-icon" aria-hidden="true"><.icon name="plug" /></span>
              <span class="canvas-dock-app-name truncate">Aqua's browser</span>
            </button>
            <button
              :if={minimised_view?(@playground)}
              type="button"
              phx-click={JS.push("app_restore", value: %{ref: "playground"})}
              data-canvas-dock-app="playground"
              data-canvas-minimised="true"
              aria-label="Playground, minimised: restore it"
              title="Playground, minimised: restore it"
              class="canvas-dock-app"
            >
              <span class="canvas-app-icon" aria-hidden="true"><.icon name="play" /></span>
              <span class="canvas-dock-app-name truncate">Playground</span>
            </button>
          </div>
        </div>
        <%!-- What waits for the person, after the open tinctures. The
             count's press is one event every system layer's hook on the
             page hears, so each draws again what it put away. --%>
        <div :if={@waits} id="canvas-dock-waits" role="group" aria-label="Waiting for you">
          <button
            :if={@notice}
            id="canvas-notice"
            type="button"
            popovertarget="system-layer-desktop-notice"
            title="Your canvas: what happened, and what you can do"
            class="canvas-dock-wait"
          >
            <.waits /> {notice_words(@notice)}
          </button>
          <button
            :if={@waiting.answers > 0}
            type="button"
            id="answers-waiting"
            phx-click={JS.dispatch("cyfr:bring-back") |> JS.push("count_answers")}
            title="Waiting for your answer: open it again"
            class="canvas-dock-wait"
          >
            <.waits /> {@waiting.answers} waiting
          </button>
          <.link
            :if={@waiting.passkeys > 0}
            navigate={PrismWeb.Focus.path(@athanor_route, "/settings/devices")}
            id="passkeys-waiting"
            title="A browser asks to add a passkey to your account"
            class="canvas-dock-wait"
          >
            <.waits /> Passkey waiting
          </.link>
          <.link
            :if={@waiting.offers > 0}
            navigate={PrismWeb.Focus.path(@athanor_route, "/files")}
            id="file-offers"
            title="Files offered to you"
            class="canvas-dock-wait"
          >
            <.waits /> {@waiting.offers} {if @waiting.offers == 1, do: "offer", else: "offers"}
          </.link>
          <span :if={@waiting.canvas} class="canvas-dock-wait canvas-dock-wait-closes">
            <button
              type="button"
              id="canvas-newer"
              phx-click="canvas_newer"
              title={"#{@waiting.canvas.name} #{@waiting.canvas.version}: update it in Preferences"}
              aria-label="A newer version of this canvas is ready"
            >
              <.waits />
              <span class="canvas-dock-wait-long">A newer version of this canvas is ready</span>
              <span class="canvas-dock-wait-short" aria-hidden="true">Newer canvas</span>
            </button>
            <button
              type="button"
              id="canvas-newer-close"
              phx-click="canvas_newer_close"
              aria-label="Do not show this again"
              title="Do not show this again"
            >
              <.icon name="close" class="h-4 w-4" />
            </button>
          </span>
        </div>
      </nav>
    </div>
    """
  end

  defp notice_words(:not_ready), do: "Canvas did not start"
  defp notice_words(:not_validated), do: "New canvas not used"
  defp notice_words(:gone), do: "Canvas stopped"

  attr :frame, :map, required: true
  attr :card, :map, default: nil

  # The chrome the shell draws around an app's frame, outside it, so no app
  # draws or presses it: the title bar (drag it to move the window; the
  # hook reads `data-canvas-grip`), its four controls, and the edges a
  # window is resized from or the divider a tile is.
  defp chrome(assigns) do
    assigns =
      assign(assigns,
        name: app_name(assigns.card, assigns.frame),
        subtitle: app_subtitle(assigns.card),
        icon: app_icon(assigns.card, assigns.frame),
        tile?: match?({:tile, _, _}, assigns.frame.placement)
      )

    ~H"""
    <div class="canvas-titlebar" data-canvas-grip={@frame.id}>
      <.app_icon icon={@icon} />
      <span class="canvas-app-name">{@name}</span>
      <span :if={@subtitle} class="canvas-app-title" title={@subtitle}>{@subtitle}</span>
      <div class="canvas-controls" role="toolbar" aria-label={"#{@name} controls"}>
        <button
          type="button"
          class="canvas-ghost"
          data-canvas-action="share"
          phx-click={JS.push("share_tincture", value: %{frame: @frame.id})}
          aria-label="Share"
          title="Share"
        >
          <svg viewBox="0 0 16 16" aria-hidden="true">
            <path d="M8 10V2.5M5 5.5l3-3 3 3M3.5 8.5v5h9v-5" />
          </svg>
        </button>
        <button
          type="button"
          class="canvas-ghost"
          data-canvas-action="minimise"
          phx-click={JS.push("frame_minimise", value: %{frame: @frame.id})}
          aria-label="Minimise"
          title="Minimise (Ctrl+Alt+M while the page has the focus)"
        >
          <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4 11h8" /></svg>
        </button>
        <button
          type="button"
          class="canvas-ghost"
          data-canvas-action={if @tile?, do: "window", else: "tile"}
          phx-click={toggle_push(@frame)}
          aria-label={if @tile?, do: "Make a window", else: "Tile at the side"}
          title={
            if @tile?,
              do: "Make a window (Ctrl+Alt+Down)",
              else:
                "Tile at the side (Ctrl+Alt+Left or Right; with no tincture open, " <>
                  "the same keys walk today's thread and your workspaces)"
          }
        >
          <svg :if={not @tile?} viewBox="0 0 16 16" aria-hidden="true">
            <rect x="2.5" y="3.5" width="11" height="9" rx="1" /><path d="M8 3.5v9" />
          </svg>
          <svg :if={@tile?} viewBox="0 0 16 16" aria-hidden="true">
            <rect x="3.5" y="4.5" width="9" height="7" rx="1" />
          </svg>
        </button>
        <button
          type="button"
          class="canvas-ghost"
          data-canvas-action="full"
          phx-click={JS.push("frame_full", value: %{frame: @frame.id})}
          aria-label="Full screen"
          title="Full screen (Ctrl+Alt+Up)"
        >
          <svg viewBox="0 0 16 16" aria-hidden="true">
            <path d="M3 6V3h3M10 3h3v3M13 10v3h-3M6 13H3v-3" />
          </svg>
        </button>
        <button
          type="button"
          class="canvas-ghost canvas-ghost-close"
          data-canvas-action="close"
          phx-click={JS.push("frame_close", value: %{frame: @frame.id})}
          aria-label="Close"
          title="Close (Ctrl+Alt+W)"
        >
          <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4.5 4.5l7 7M11.5 4.5l-7 7" /></svg>
        </button>
      </div>
    </div>
    <div
      :for={edge <- edges(@frame.placement)}
      class={if @tile?, do: "canvas-divider", else: "canvas-edge"}
      data-canvas-edge={edge}
      aria-hidden="true"
    >
    </div>
    """
  end

  attr :frame, :map, required: true
  attr :others, :list, required: true
  attr :owner, :string, default: nil
  attr :window, :any, default: nil

  # A full app's capsule: a visit's owner named, More options, which opens
  # a menu of minimise, Back to window (`window`, an app over the canvas
  # at a desk), Share (a tincture of the person's own), close and the
  # other open tinctures, each a push to the shell, and close. The
  # menu is shown and hidden in the page alone: its
  # `hidden` class, never the attribute (which the stylesheet hides with
  # `!important`), is what `JS.toggle`'s inline display overrides, and a
  # patch keeps what the toggle set, More's `aria-expanded` with it. Every
  # choice from the menu shuts it through `shut_menu/2`, and so does Escape
  # typed on More or on an item of the menu (`escape_menu/1`), which hands
  # the keyboard back to More and closes no window (the desktop leaves a key typed on a button alone,
  # `shell_page.js`'s `desktopKey`). The menu stays
  # inside the screen at every width, above the dock, and scrolls inside
  # itself; a name cut short is whole in its item's accessible name.
  defp iframe_capsule(assigns) do
    assigns =
      assigns
      |> assign(:menu, capsule_menu(assigns.frame.id))
      |> assign(:escape, escape_menu(assigns.frame.id))

    ~H"""
    <div
      id={"capsule-#{@frame.id}"}
      class="absolute right-4 top-4 z-30 flex items-center rounded-full border border-white/10 bg-black/55 shadow-lg backdrop-blur-md"
      role="toolbar"
      aria-label="Tincture controls"
    >
      <span
        :if={@owner}
        data-canvas-owner
        class="max-w-[12rem] truncate pl-3 pr-1 text-xs text-text-secondary"
      >
        {@frame.reference.name}, {@owner}'s
      </span>
      <button
        type="button"
        class="flex h-8 w-10 items-center justify-center rounded-l-full text-text-secondary transition-colors hover:bg-white/5 hover:text-text-primary"
        title="More"
        aria-label="More options"
        aria-haspopup="menu"
        aria-controls={@menu}
        aria-expanded="false"
        data-canvas-action="more"
        phx-keydown={@escape}
        phx-key="Escape"
        phx-click={
          JS.toggle(to: "##{@menu}")
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
        }
      >
        <svg class="h-4 w-4" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2">
          <circle cx="5" cy="12" r="1" fill="currentColor" />
          <circle cx="12" cy="12" r="1" fill="currentColor" />
          <circle cx="19" cy="12" r="1" fill="currentColor" />
        </svg>
      </button>
      <span class="h-4 w-px bg-white/15" aria-hidden="true"></span>
      <button
        phx-click="close_active_tincture"
        phx-value-frame={@frame.id}
        class="flex h-8 w-10 items-center justify-center rounded-r-full text-text-secondary transition-colors hover:bg-white/5 hover:text-text-primary"
        title="Close (Esc)"
        aria-label="Close tincture"
      >
        <svg class="h-4 w-4" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2">
          <path stroke-linecap="round" stroke-linejoin="round" d="M6 18 18 6M6 6l12 12" />
        </svg>
      </button>
      <div
        id={@menu}
        role="menu"
        aria-label="More options"
        phx-window-keydown={shut_menu(@frame.id)}
        phx-key="Escape"
        class="hidden absolute right-0 top-10 min-w-[12rem] max-w-[calc(100vw-2rem)] max-h-[calc(100dvh-var(--canvas-dock-top)-7.5rem)] overflow-y-auto overflow-x-hidden overscroll-contain rounded-lg border border-white/10 bg-gray-950 py-1 text-sm text-text-secondary shadow-xl"
      >
        <button
          type="button"
          role="menuitem"
          phx-keydown={@escape}
          phx-key="Escape"
          data-canvas-menu="minimise"
          phx-click={shut_menu(@frame.id) |> JS.push("frame_minimise", value: %{frame: @frame.id})}
          class="block w-full px-3 py-2 text-left hover:bg-white/10 hover:text-text-primary"
        >
          Minimise
        </button>
        <button
          :if={@window}
          type="button"
          role="menuitem"
          phx-keydown={@escape}
          phx-key="Escape"
          data-canvas-menu="window"
          phx-click={shut_menu(@window, @frame.id)}
          class="block w-full px-3 py-2 text-left hover:bg-white/10 hover:text-text-primary"
        >
          Back to window
        </button>
        <button
          :if={is_nil(@frame.share)}
          type="button"
          role="menuitem"
          phx-keydown={@escape}
          phx-key="Escape"
          data-canvas-menu="share"
          phx-click={shut_menu(@frame.id) |> JS.push("share_tincture", value: %{frame: @frame.id})}
          class="block w-full px-3 py-2 text-left hover:bg-white/10 hover:text-text-primary"
        >
          Share
        </button>
        <button
          type="button"
          role="menuitem"
          phx-keydown={@escape}
          phx-key="Escape"
          data-canvas-menu="close"
          phx-click={
            shut_menu(@frame.id) |> JS.push("close_active_tincture", value: %{frame: @frame.id})
          }
          class="block w-full px-3 py-2 text-left hover:bg-white/10 hover:text-text-primary"
        >
          Close
        </button>
        <div :if={@others != []} class="my-1 border-t border-white/10" role="separator"></div>
        <button
          :for={other <- @others}
          type="button"
          role="menuitem"
          phx-keydown={@escape}
          phx-key="Escape"
          data-canvas-menu-app={other.ref}
          phx-click={shut_menu(other.push, @frame.id)}
          aria-label={other.title}
          title={other.title}
          class="flex w-full items-center gap-2 px-3 py-2 text-left hover:bg-white/10 hover:text-text-primary"
        >
          <span class="canvas-app-icon" aria-hidden="true">{other.icon}</span>
          <span class="min-w-0 truncate">{other.name}</span>
        </button>
      </div>
    </div>
    """
  end

  defp capsule_menu(frame_id), do: "capsule-menu-#{frame_id}"

  # Escape typed on More or on an item of its menu: the menu shut and the
  # keyboard back on More. LiveView hears a key on the element that has
  # it, so each of them carries it; Escape typed anywhere else on the page
  # shuts the menu too (its window binding) and leaves the keyboard where
  # it is. Inside the tincture's frame the page hears no key: the canvas
  # shuts the menu when the page loses focus to a frame (`windows.js`).
  defp escape_menu(frame_id),
    do: shut_menu(frame_id) |> JS.focus(to: "#capsule-#{frame_id} [data-canvas-action=more]")

  # The capsule's menu of frame `frame_id` shut, after `js`: hidden, and More
  # told it is collapsed. A patch keeps both, as it keeps what More's own
  # toggle set, so this is the one way the menu shuts.
  defp shut_menu(js \\ %JS{}, frame_id) do
    js
    |> JS.hide(to: "#" <> capsule_menu(frame_id))
    |> JS.set_attribute({"aria-expanded", "false"},
      to: "#capsule-#{frame_id} [data-canvas-action=more]"
    )
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp canvases(arrangement) when is_list(arrangement), do: arrangement
  defp canvases(nil), do: []

  # A view's window, the browser view's or the playground's, at its
  # geometry, above the apps' windows.
  defp view_box(view, %{geometry: %{x: x, y: y, w: w, h: h}}),
    do:
      "left: #{percent(x)}; top: #{percent(y)}; width: #{percent(w)}; height: #{percent(h)}; " <>
        "z-index: #{view_z(view)};"

  defp view_z(:browser), do: @browser_z
  defp view_z(:playground), do: @playground_z

  # Whether the browser view or the playground window waits in the dock: it
  # has something to show and is minimised.
  # One of the two drawn where it stands.
  defp standing_view?(nil), do: false
  defp standing_view?(view), do: Map.get(view, :shown, true) and not view.placement.minimised

  defp minimised_view?(nil), do: false
  defp minimised_view?(view), do: Map.get(view, :shown, true) and view.placement.minimised

  # The key of the shown full frame, which covers every other layer, or nil.
  defp covering(frames) do
    case Frames.active(frames) do
      %{key: key, visible: true} -> key
      _none -> nil
    end
  end

  defp trial_shown?(%{key: {:validation, subject}}, subject), do: true
  defp trial_shown?(_frame, _visible), do: false

  # A validation frame is always out of reach; any other frame is while a
  # full frame covers it.
  defp inert?(%{key: {:validation, _}}, _covering), do: true
  defp inert?(%{key: key}, covering), do: covering not in [nil, key]

  defp place(%{key: {:canvas, _}}), do: "canvas"
  defp place(%{key: {:validation, _}}), do: "validation"
  defp place(%{placement: {:window, _}}), do: "window"
  defp place(%{placement: {:tile, _, _}}), do: "tile"
  defp place(%{placement: :full}), do: "full"

  defp app_attribute(%{key: {:app, _, _}} = frame, field), do: to_string(Map.fetch!(frame, field))
  defp app_attribute(_frame, _field), do: nil

  defp app_frame?(%{key: {:app, _, _}}), do: true
  defp app_frame?(_frame), do: false

  # A window or a tile carries the shell's chrome; a full app its capsule.
  defp chrome?(%{key: {:app, _, _}, placement: {:window, _}}), do: true
  defp chrome?(%{key: {:app, _, _}, placement: {:tile, _, _}}), do: true
  defp chrome?(_frame), do: false

  # The app the keys and the ring act on, by frame id: the topmost shown
  # app of the visible canvas, full or not.
  defp active_app(frames, canvas) do
    frames
    |> Frames.list()
    |> Enum.filter(&match?(%{key: {:app, ^canvas, _}, visible: true}, &1))
    |> Enum.max_by(&{&1.stack, &1.id}, fn -> nil end)
    |> then(&(&1 && &1.id))
  end

  # "Open tinctures": every tincture the person has open, whoever opened
  # it, derived from the frames the shell holds and the thread's
  # arrangement at each render, nothing kept of its own. The visible
  # canvas's apps first, in the order they were opened (a click raises
  # one, or restores it when minimised), then each app the thread's
  # arrangement holds minimised and no frame does (a click restores it),
  # then every full launch the shell holds, the person's own launches and
  # visits of a tincture shared with them alike: the active one marked,
  # any other out of sight and so minimised, a click showing it again. A
  # launch shows through `select_tincture`, which opens it from the
  # person's list, and a visit through `open_visit`, which reads the share
  # again as the person may visit it now: the list grants no right.
  defp dock_apps(assigns, arrangement, canvas, active) do
    cards = Map.new(assigns.tinctures, &{Frames.ref_of(&1), &1})
    frames = Frames.list(assigns.frames)

    held =
      for %{key: {:app, ^canvas, ref}} = frame <- frames do
        push =
          if frame.minimised,
            do: JS.push("app_restore", value: %{ref: ref, from: "dock"}),
            else: JS.push("frame_raise", value: %{frame: frame.id, from: "dock"})

        dock_entry(Map.get(cards, ref), frame, ref, push, frame.id == active, frame.minimised)
      end

    held_refs = MapSet.new(held, & &1.ref)

    waiting =
      for %{id: ^canvas, apps: apps} <- canvases(arrangement),
          %{tincture: ref, minimised: true} <- apps,
          not MapSet.member?(held_refs, ref),
          card = Map.get(cards, ref),
          card != nil,
          do:
            dock_entry(
              card,
              nil,
              ref,
              JS.push("app_restore", value: %{ref: ref, from: "dock"}),
              false,
              true
            )

    shown = Frames.active(assigns.frames)

    launched =
      for %{key: {:full, id}} = frame <- frames do
        push =
          if frame.share,
            do: JS.push("open_visit", value: %{share: id, from: "dock"}),
            else: JS.push("select_tincture", value: %{tincture: id, from: "dock"})

        on_top = match?(%{key: {:full, ^id}}, shown)

        card = if frame.share, do: nil, else: Map.get(cards, id)

        card
        |> dock_entry(frame, frame.id, push, on_top, not on_top)
        |> owned_by(owner_of(frame, assigns.shared))
      end

    held ++ waiting ++ launched
  end

  # Who a visit's tincture belongs to, by the share the shell lists it
  # under; nil for every other frame.
  defp owner_of(%{share: share}, shared) when is_binary(share),
    do: Enum.find_value(shared, &(&1.id == share && &1.owner_name))

  defp owner_of(_frame, _shared), do: nil

  # An item of another person's tincture names them after its name.
  defp owned_by(entry, nil), do: entry

  defp owned_by(entry, owner) do
    name = "#{entry.name}, #{owner}'s"
    title = if entry.minimised, do: "#{name}, minimised: restore it", else: name
    %{entry | name: name, title: title}
  end

  # Back to window, for a full app over the canvas at a desk: it becomes a
  # window in the middle, as the window chord makes it. A launch stands in
  # no layout, and in the hand every app is full, so neither offers it.
  defp window_push(%{key: {:app, _, _}} = frame, frames) do
    if Frames.posture(frames) == "desk", do: toggle_push(frame)
  end

  defp window_push(_frame, _frames), do: nil

  # An item named by the tincture's card, or by its frame's reference when
  # the person's list holds no card for it (a visit's).
  defp dock_entry(card, frame, ref, push, active, minimised) do
    name = app_name(card, frame) || ref

    %{
      ref: ref,
      frame: frame && frame.id,
      name: name,
      icon: app_icon(card, frame),
      push: push,
      active: active,
      minimised: minimised,
      title: if(minimised, do: "#{name}, minimised: restore it", else: name)
    }
  end

  # What a person reads an app as: its name, as the canvas's launcher
  # names it.
  defp app_name(%{} = card, _frame), do: card.name
  defp app_name(nil, %{reference: %{name: name}}), do: name
  defp app_name(nil, _frame), do: nil

  # A title the app set (or its manifest's), shown after its name as
  # secondary text; nothing when it only repeats the name. The dock shows
  # the name alone.
  defp app_subtitle(%{title: title, name: name}) when is_binary(title) do
    case String.trim(title) do
      "" -> nil
      ^name -> nil
      trimmed -> trimmed
    end
  end

  defp app_subtitle(_card), do: nil

  # What an app wears: its own picture, its manifest's emoji, or the flask
  # of its name (`PrismWeb.Drawings.flask/1`).
  defp app_icon(%{icon_url: url}, _frame) when is_binary(url), do: {:picture, url}

  defp app_icon(%{icon_emoji: icon}, _frame) when is_binary(icon) and icon != "",
    do: {:emoji, icon}

  defp app_icon(card, frame), do: {:flask, app_name(card, frame) || ""}

  attr :icon, :any, required: true

  defp app_icon(assigns) do
    ~H"""
    <span class="canvas-app-icon" aria-hidden="true">
      <%= case @icon do %>
        <% {:picture, url} -> %>
          <img src={url} alt="" />
        <% {:emoji, emoji} -> %>
          {emoji}
        <% {:flask, name} -> %>
          <.flask name={name} />
      <% end %>
    </span>
    """
  end

  # The tile or window control: a window becomes a tile at the side its
  # middle is on, a tile a window where it stood.
  defp toggle_push(%{id: id, placement: {:window, %{x: x, w: w}} = placement}) do
    side = if x + div(w, 2) < div(@max_fraction, 2), do: "left", else: "right"
    JS.push("frame_tile", value: %{frame: id, side: side, share: tile_share(placement)})
  end

  defp toggle_push(%{id: id, placement: placement}),
    do: JS.push("frame_move", value: %{frame: id, geometry: window_geometry(placement)})

  # The share a window takes as a tile: its own width, within reason.
  defp tile_share({:window, %{w: w}}), do: w |> max(2000) |> min(7000)

  # The geometry a tile or a full app takes as a window: a tile's where it
  # stood, a full app's in the middle.
  defp window_geometry({:tile, side, share}) do
    w = share |> max(3000) |> min(7000)
    x = if side == :left, do: 200, else: @max_fraction - w - 200
    %{x: x, y: 800, w: w, h: 7000}
  end

  defp window_geometry(_full), do: %{x: 1500, y: 1000, w: 7000, h: 7500}

  defp tile_share_attribute({:window, _} = placement),
    do: Integer.to_string(tile_share(placement))

  defp tile_share_attribute(_placement), do: nil

  defp window_attribute({:window, _}), do: nil

  defp window_attribute(placement) when placement == :full or is_tuple(placement) do
    %{x: x, y: y, w: w, h: h} = window_geometry(placement)
    "#{x} #{y} #{w} #{h}"
  end

  defp window_attribute(_placement), do: nil

  defp edges({:tile, :left, _share}), do: ["e"]
  defp edges({:tile, :right, _share}), do: ["w"]
  defp edges(_window), do: ~w(n s e w ne nw se sw)

  defp geometry_attribute({:window, %{x: x, y: y, w: w, h: h}}), do: "#{x} #{y} #{w} #{h}"
  defp geometry_attribute(_placement), do: nil

  defp side_attribute({:tile, side, _share}), do: Atom.to_string(side)
  defp side_attribute(_placement), do: nil

  defp share_attribute({:tile, _side, share}), do: Integer.to_string(share)
  defp share_attribute(_placement), do: nil

  # A trial runs hidden; while it is of the canvas shown, its wrapper fills
  # the canvas's place and says what is tried.
  defp frame_class(%{key: {:validation, _}} = frame, _active, visible) do
    if trial_shown?(frame, visible),
      do:
        "pointer-events-none absolute inset-0 z-0 flex items-center justify-center bg-surface-base",
      else: "hidden"
  end

  defp frame_class(frame, active, _visible), do: frame_class(frame, active)

  # A canvas fills the layer under every app, narrowed by its tiles.
  defp frame_class(%{key: {:canvas, _}, visible: visible}, _active) do
    [
      "pointer-events-auto absolute inset-0 z-0 overflow-hidden bg-surface-base",
      if(not visible, do: "invisible")
    ]
  end

  defp frame_class(%{placement: :full, visible: visible}, _active) do
    [
      "pointer-events-auto absolute inset-0 z-[64] flex flex-col bg-surface-base",
      if(not visible, do: "hidden")
    ]
  end

  defp frame_class(%{placement: {:tile, _, _}, visible: visible}, active) do
    [
      "canvas-tile pointer-events-auto absolute overflow-hidden",
      active && "canvas-active",
      if(not visible, do: "invisible")
    ]
  end

  defp frame_class(%{placement: {:window, _}, visible: visible}, active) do
    [
      "canvas-window pointer-events-auto absolute overflow-hidden",
      active && "canvas-active",
      if(not visible, do: "invisible")
    ]
  end

  # Under the chrome's title bar, or filling the wrapper.
  defp iframe_class(%{key: {:validation, _}}), do: "hidden"

  defp iframe_class(frame),
    do: if(chrome?(frame), do: "canvas-app-body border-0", else: "h-full w-full border-0")

  # Where each frame stands, as CSS, by frame id: a window at its geometry
  # and a tile at its edge and share, and the visible canvas narrowed by the
  # tiles shown beside it. Tiles on one edge sit side by side in their
  # stacking order, left to right, at `z-index` 20. The windows shown are
  # stacked by their rank in that order, 30 for the lowest and one more for
  # each above it, whatever the layout's orders are, so raising an app
  # changes its style and never its place in the document.
  defp boxes(frames) do
    list = Frames.list(frames)
    canvas = Frames.visible_canvas(frames)

    ranks =
      list
      |> Enum.filter(&stacked?/1)
      |> Enum.sort_by(&{&1.stack, &1.id})
      |> Enum.with_index()
      |> Map.new(fn {frame, rank} -> {frame.id, rank} end)

    tiles =
      for %{key: {:app, ^canvas, _}, visible: true, placement: {:tile, _, _}} = frame <- list,
          do: frame

    {left, right} =
      Enum.split_with(Enum.sort_by(tiles, & &1.stack), &match?({:tile, :left, _}, &1.placement))

    left_total = left |> Enum.map(&share/1) |> Enum.sum() |> min(@max_fraction)
    right_total = right |> Enum.map(&share/1) |> Enum.sum() |> min(@max_fraction - left_total)

    tile_boxes =
      edge(left, 0) ++ edge(right, @max_fraction - right_total)

    Map.new(list, fn frame ->
      z = @window_z + Map.get(ranks, frame.id, 0)
      {frame.id, box(frame, tile_boxes, canvas, left_total, right_total, z)}
    end)
  end

  defp stacked?(%{key: {:app, _, _}, visible: true, placement: {:window, _}}), do: true
  defp stacked?(_frame), do: false

  defp share(%{placement: {:tile, _, share}}), do: share

  defp edge(tiles, from) do
    {boxes, _end} =
      Enum.map_reduce(tiles, from, fn frame, at ->
        width = min(share(frame), @max_fraction - at)
        {{frame.id, {at, width}}, at + width}
      end)

    boxes
  end

  defp box(%{key: {:canvas, id}}, _tiles, id, left, right, _z),
    do: "left: #{percent(left)}; right: #{percent(right)};"

  defp box(%{placement: {:window, %{x: x, y: y, w: w, h: h}}}, _tiles, _canvas, _l, _r, z),
    do:
      "left: #{percent(x)}; top: #{percent(y)}; width: #{percent(w)}; height: #{percent(h)}; " <>
        "z-index: #{z};"

  defp box(%{id: id, placement: {:tile, side, share}}, tiles, _canvas, _l, _r, _z) do
    {at, width} = List.keyfind(tiles, id, 0, {id, {fallback(side, share), share}}) |> elem(1)

    "top: 0; bottom: 0; left: #{percent(at)}; width: #{percent(width)}; z-index: #{@tile_z};"
  end

  defp box(_frame, _tiles, _canvas, _l, _r, _z), do: nil

  # A tile not shown keeps its own edge, at its own share.
  defp fallback(:left, _share), do: 0
  defp fallback(:right, share), do: @max_fraction - share

  defp percent(hundredths), do: :erlang.float_to_binary(hundredths / 100, decimals: 2) <> "%"

  defp refusal_sentence(:unavailable),
    do: "This tincture can't be opened right now. Try again shortly."

  defp refusal_sentence(:undeclared),
    do: "This tincture is not declared to open here, so it is not opened."

  defp refusal_sentence(:unregistered),
    do: "This tincture's version is not registered. Refresh the tinctures and try again."

  defp refusal_sentence(:refused),
    do: "Your session can no longer open this tincture. Sign in again."
end
