# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive.BrowserLive do
  @moduledoc """
  Aqua's browser, shown live in a window on a workspace thread's canvas
  (`PrismWeb.CanvasLive`, which the shell draws it in): the whole screen
  of the Chrome that thread works in, its window in front, which the person
  uses as they would any browser while Aqua goes on with its work. A view
  of its own, nested in the shell, which hands it its CYFR in its session
  as it does each view it renders, so the screen's bytes come to a process
  of its own and the guard (`CyfrWeb.ContextGuard`) runs before each of
  them as before every event. It is CYFR's own view, not a frame: no frame
  credential is minted for it, and the browser reaches the page only as
  what is drawn on a canvas element, so the page in Aqua's browser reads
  nothing of the thread beside it. It tells the shell that renders it
  whether it has anything to show (`{:browser_shown, thread_id, view}`,
  its own pid while it has and nil otherwise, after the render that
  changes it): the window around it stands only while it does.

  While this thread has a window in the person's browser, or kept the
  tabs of one that closed, which showing it opens again, it offers to
  show it (`Opus.Browser.window?/4`); nothing comes before they ask,
  which they do by its button or by opening the window from the dock
  (the shell's `:browser_opened`). Asking is `browser.watch` through the
  gate as the person, from this view's own process, which the watch then
  belongs to (`Opus.Browser.watch/4`): its bytes come here and go to
  this page's own socket alone, for the `BrowserScreen` hook
  (`assets/js/hooks/browser_screen.js`), and what the person does there
  goes back the same way (`Opus.Browser.say/4`).

  The browser's screen takes the size of its view here, so a page in it is
  read at its own size. The hook says how large that is once the view
  stands, which is when the watch is asked for, and each time it settles
  at another size, which is said on that watch (`Opus.Browser.say/2`): it
  asks for nothing, so it takes the browser from no other page.

  Neither is in a log, an assign, a telemetry event, a trace or a crash
  report: the screen's bytes come as an `Opus.Programs.Output`, which shows
  its size, and go to the page in the message that brought them, and what
  the person types and pastes is held out of the event by
  `CyfrWeb.TypedSecrets` and opened only to be handed to the browser.

  The watch ends when its window is put away in the dock (the shell's
  `:browser_put_away`), when this view goes (the screen shows another
  thread) or its context no longer stands, when the
  browser setting goes off, when the browser stops, and when another page
  of the person's shows the same browser, which this page says, offering
  to take it back. It ends with its thread, archived or deleted, whatever
  else the browser shows. It shows this thread's window and no other: with
  none left the watch ends and the page says so, holding nothing of the
  browser, and asks for it again by itself once an action of Aqua's gave the
  thread one.
  """

  use PrismWeb, :live_view

  alias Cyfr.Bus.ThreadEvent
  alias CyfrWeb.TypedSecrets

  on_mount {CyfrWeb.ContextGuard, :protected}

  # What the page shows while it has, or asked for, the browser's screen.
  @open [:starting, :showing]

  @impl true
  def mount(_params, session, socket) do
    thread_id = session["thread_id"]

    socket =
      socket
      |> assign(:thread_id, thread_id)
      |> assign(:stream, nil)
      |> assign(:watch, nil)
      |> assign(:screen, nil)
      |> assign(:monitor, nil)
      |> assign(:window?, false)
      |> assign(:told, nil)
      |> attach_hook(:shown, :after_render, &tell_shown/1)

    if connected?(socket) and is_binary(thread_id) do
      actor = Sanctum.Context.actor(socket.assigns.context)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, thread_id))
    end

    {:ok, read_window(socket), layout: false}
  end

  # The shell is told once per change whether this view has anything to
  # show, so it draws the window around it only then.
  defp tell_shown(%{assigns: %{told: told}} = socket) do
    shown = shown?(socket.assigns)

    if shown != told and is_pid(socket.parent_pid) and connected?(socket) do
      send(socket.parent_pid, {:browser_shown, socket.assigns.thread_id, if(shown, do: self())})
      assign(socket, :told, shown)
    else
      socket
    end
  end

  defp shown?(assigns), do: assigns.window? or assigns.stream != nil

  # Whether this thread has a window to show now.
  defp read_window(%{assigns: %{context: ctx, thread_id: id}} = socket) when is_binary(id),
    do:
      assign(
        socket,
        :window?,
        Opus.Browser.window?(ctx.instance, ctx.athanor_id, ctx.user_id, id)
      )

  defp read_window(socket), do: socket

  # Whether one stands, which kept tabs are not: only asking opens those again.
  defp stands?(%{context: ctx, thread_id: id}),
    do: id in Opus.Browser.windows(ctx.instance, ctx.athanor_id, ctx.user_id)

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("browser_watch", _params, socket), do: {:noreply, open(socket)}

  # How large the browser's screen stands on the page: it is watched at it,
  # and its watch told of each size after.
  def handle_event("browser_view", size, %{assigns: %{watch: nil, stream: stream}} = socket)
      when stream in @open do
    args = size |> Map.take(["width", "height"]) |> Map.put("thread", socket.assigns.thread_id)

    case PrismWeb.Ops.call_tool(socket.assigns.context, "browser.watch", args) do
      {:ok, _watching} ->
        {:noreply, admitted(socket)}

      {:error, reason} ->
        {:noreply, assign(socket, :stream, {:refused, Sanctum.Refusals.render(reason)})}
    end
  end

  def handle_event(
        "browser_view",
        %{"width" => width, "height" => height},
        %{assigns: %{stream: stream}} = socket
      )
      when stream in @open and is_integer(width) and is_integer(height) and width > 0 and
             height > 0 do
    :ok = Opus.Browser.say(socket.assigns.watch, %{width: width, height: height})
    {:noreply, socket}
  end

  def handle_event("browser_view", _size, socket), do: {:noreply, socket}

  # What the page took of the screen, and what the person did there. A
  # connection this page no longer holds is said nothing, and what was meant
  # for it stays unopened. One that lost a piece of what the person did is of
  # no more use.
  def handle_event("browser_say", %{"screen" => name, "taken" => taken} = params, socket)
      when is_integer(taken) do
    with true <- name == screen_name(socket.assigns),
         said when said != :ok <-
           TypedSecrets.open(socket, params, fn typed ->
             with {:ok, bytes} <- bytes(typed),
                  do: Opus.Browser.say(socket.assigns.watch, socket.assigns.screen, taken, bytes)
           end) do
      {:noreply, broken(socket)}
    else
      _said_or_ended -> {:noreply, socket}
    end
  end

  # The page could not draw what came.
  def handle_event("browser_failed", %{"screen" => name}, socket) do
    if name == screen_name(socket.assigns),
      do: {:noreply, broken(socket)},
      else: {:noreply, socket}
  end

  defp bytes(%{"screen" => typed}), do: Base.decode64(typed)
  defp bytes(_nothing_done), do: {:ok, nil}

  # ============================================================================
  # The watch and the thread
  # ============================================================================

  @impl true
  def handle_info(:browser_opened, socket), do: {:noreply, open(socket)}
  def handle_info(:browser_put_away, socket), do: {:noreply, stop(socket)}

  # Another connection, whose bytes start afresh.
  def handle_info({Opus.Browser, watch, {:screen, screen}}, %{assigns: %{watch: watch}} = socket),
    do: {:noreply, assign(socket, :screen, screen)}

  def handle_info(
        {Opus.Browser, watch, {:bytes, screen, n, %{bytes: bytes}}},
        %{assigns: %{watch: watch, screen: screen}} = socket
      ) do
    {:noreply,
     push_event(socket, "browser_screen", %{
       screen: screen_name(socket.assigns),
       n: n,
       bytes: Base.encode64(bytes)
     })}
  end

  def handle_info(
        {Opus.Browser, watch, {:taken, screen, n}},
        %{assigns: %{watch: watch, screen: screen}} = socket
      ),
      do:
        {:noreply,
         push_event(socket, "browser_taken", %{screen: screen_name(socket.assigns), n: n})}

  def handle_info({Opus.Browser, watch, :showing}, %{assigns: %{watch: watch}} = socket),
    do: {:noreply, assign(socket, :stream, :showing)}

  def handle_info({Opus.Browser, watch, {:ended, reason}}, %{assigns: %{watch: watch}} = socket),
    do: {:noreply, ended(socket, reason)}

  # A watch this page no longer holds says nothing here.
  def handle_info({Opus.Browser, _another, _message}, socket), do: {:noreply, socket}

  def handle_info(
        {:DOWN, monitor, :process, _holder, _reason},
        %{assigns: %{monitor: monitor}} = socket
      ),
      do: {:noreply, ended(socket, :unavailable)}

  def handle_info(%ThreadEvent{kind: kind}, socket)
      when kind in [:tool_activity, :turn_finished] do
    socket = read_window(socket)

    if socket.assigns.stream == :waiting and stands?(socket.assigns),
      do: {:noreply, open(socket)},
      else: {:noreply, socket}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The watch the browser admitted, which it says before it answers. The last
  # said is this one: one before it was withdrawn as this page stopped waiting.
  defp admitted(socket, watch \\ nil) do
    receive do
      {Opus.Browser, watch, :watching} -> admitted(socket, watch)
    after
      0 ->
        {holder, _ref} = watch
        socket |> assign(:watch, watch) |> assign(:monitor, Process.monitor(holder))
    end
  end

  defp open(%{assigns: %{stream: stream}} = socket) when stream in @open, do: socket
  defp open(socket), do: assign(socket, :stream, :starting)

  defp stop(%{assigns: %{watch: nil}} = socket), do: assign(socket, :stream, nil)

  defp stop(%{assigns: %{watch: watch}} = socket) do
    :ok = Opus.Browser.unwatch(watch)
    socket |> forget() |> assign(:stream, nil) |> read_window()
  end

  # The watch is no more use: it ends, and the page offers to begin again.
  defp broken(socket), do: socket |> stop() |> assign(:stream, ended(:screen_ended))

  defp ended(socket, reason),
    do: socket |> forget() |> assign(:stream, ended(reason)) |> read_window()

  defp forget(%{assigns: %{monitor: monitor}} = socket) do
    if monitor, do: Process.demonitor(monitor, [:flush])
    socket |> assign(:watch, nil) |> assign(:screen, nil) |> assign(:monitor, nil)
  end

  # The connection as the page names it: its watch's reference, which no
  # other watch shares, and its own number. A name to compare and no more.
  defp screen_name(%{watch: {_holder, ref}, screen: screen}) when is_integer(screen),
    do: "#{:erlang.ref_to_list(ref)}#{screen}"

  defp screen_name(_none), do: nil

  # What the page says when the stream ended.
  defp ended(:replaced), do: :taken
  defp ended(:no_window), do: :waiting
  defp ended(:turned_off), do: {:ended, Aqua.browser_turned_off()}

  defp ended(:put_away),
    do: {:ended, "This thread was archived or deleted, and its window in Aqua's browser closed."}

  defp ended(:screen_ended), do: {:ended, "Aqua's browser stopped showing here. Show it again."}
  defp ended(:too_many_windows), do: {:ended, Aqua.browser_too_many_windows()}
  defp ended({:driver, _code, sentence}), do: {:ended, sentence}

  defp ended({:ended, {:ended_by, cause}}),
    do: {:ended, Prima.Refusal.message({:memory, "Aqua's browser", cause})}

  defp ended(_stopped),
    do: {:ended, "Aqua's browser stopped. It starts again when it is next used."}

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="workspace-browser"
      class="flex h-full flex-col gap-2"
      phx-hook="BrowserScreen"
      data-client={~p"/assets/novnc.js"}
      data-stream={stream_name(@stream)}
      data-screen={screen_name(assigns)}
    >
      <div :if={open?(@stream)} class="hidden gap-2 pointer-coarse:flex">
        <button type="button" data-browser-act="keyboard" class={button_class("ghost", "sm")}>
          Keyboard
        </button>
        <button type="button" data-browser-act="paste" class={button_class("ghost", "sm")}>
          Paste
        </button>
      </div>

      <div :if={@stream in [nil, :waiting] or match?({:ended, _}, @stream)} class="space-y-2">
        <p
          :if={match?({:ended, _}, @stream)}
          id="workspace-browser-ended"
          class="text-note text-text-secondary"
        >
          {elem(@stream, 1)}
        </p>
        <p
          :if={@stream == :waiting}
          id="workspace-browser-waiting"
          class="text-note text-text-secondary"
        >
          Aqua has no page open now. It shows here as soon as Aqua opens one.
        </p>
        <button
          :if={@window?}
          id="workspace-browser-watch"
          type="button"
          phx-click="browser_watch"
          class={button_class("secondary", "sm")}
        >
          Show Aqua's browser
        </button>
        <p :if={@window?} class="text-label text-text-muted">
          See it live and use it yourself, to sign in or answer a page; Aqua carries on.
        </p>
      </div>

      <div :if={match?({:refused, _}, @stream)} id="workspace-browser-refused" class="space-y-2">
        <p class="text-note text-text-secondary">{elem(@stream, 1)}</p>
        <button type="button" phx-click="browser_watch" class={button_class("secondary", "sm")}>
          Try again
        </button>
      </div>

      <div :if={@stream == :taken} id="workspace-browser-taken" class="space-y-2">
        <p class="text-note text-text-secondary">
          Aqua's browser is showing on another page of yours now.
        </p>
        <button type="button" phx-click="browser_watch" class={button_class("secondary", "sm")}>
          Show it here instead
        </button>
      </div>

      <%!-- The screen, drawn by the hook, which measures it here before it is
            asked for: only what stands around it is shown or hidden from
            here. It stands at the top of its box, clear of a phone's
            keyboard. --%>
      <div class={["relative min-h-0 flex-1", !open?(@stream) && "hidden"]}>
        <p
          :if={@stream == :starting}
          id="workspace-browser-starting"
          class="waits absolute text-note text-text-muted"
        >
          Opening Aqua's browser…
        </p>
        <div class={["h-full", @stream != :showing && "invisible"]}>
          <div id="workspace-browser-screen" phx-update="ignore" class="relative h-full">
            <div data-browser-screen class="h-full touch-none [&_canvas]:mt-0!">
              <textarea
                aria-label="Aqua's browser. Click or type to use it."
                autocapitalize="none"
                autocomplete="off"
                autocorrect="off"
                spellcheck="false"
                inputmode="none"
                rows="1"
                class="pointer-events-none absolute top-0 left-0 h-6 w-6 resize-none text-read opacity-0"
              ></textarea>
            </div>
          </div>
        </div>
        <%!-- What the hook says stands over the screen, which so keeps its
              size: nothing at all while there is nothing to say. --%>
        <p
          id="workspace-browser-said"
          phx-update="ignore"
          phx-no-format
          data-browser-said
          role="status"
          class="pointer-events-none absolute bottom-2 left-2 max-w-[calc(100%-1rem)] rounded-lg bg-surface-raised px-3 py-2 text-label text-text-secondary shadow-lg empty:opacity-0"
        ></p>
      </div>
    </div>
    """
  end

  defp open?(stream), do: stream in @open

  defp stream_name(nil), do: "closed"
  defp stream_name(state) when is_atom(state), do: Atom.to_string(state)
  defp stream_name({state, _sentence}), do: Atom.to_string(state)
end
