# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive.BrowserLive do
  @moduledoc """
  A workspace thread's window in Aqua's browser, shown live in a window
  on that thread's canvas (`PrismWeb.CanvasLive`, which the shell draws
  it in), where the person may click and type in it while Aqua goes on
  with its work. A view of its own, nested in the shell, which hands it
  its CYFR in its session as it does each view it renders, so the
  window's images come to a process of its own and the guard
  (`CyfrWeb.ContextGuard`) runs before each of them as before every
  event. It is CYFR's own view, not a frame: no frame credential is
  minted for it, and the window reaches the page only as images drawn
  on a canvas element, so the page in Aqua's browser reads nothing of
  the thread beside it. It tells the shell that renders it whether it has
  anything to show (`{:browser_shown, thread_id, shown?}`, after the render
  that changes it): the window around it stands only while it does.

  While the person's browser holds a window for this thread it offers to
  show it; nothing streams before they ask. Asking is `browser.watch`
  through the gate as the person, from this view's own process, which
  the watch then belongs to: its images come here and go to this page's
  own socket alone, each drawn by the `WorkspaceStream` hook
  (`assets/js/hooks/workspace_stream.js`) before the next is sent, and
  the person's input goes back the same way to that window alone
  (`Opus.Browser.input/2`). Neither is kept in this view's assigns: an
  image passes straight to the page, and what the person types travels
  as an event parameter `Prima.Sanitizer.filter_parameters/0` names.

  The stream ends when the person closes it, when this view goes (the
  screen shows another thread) or its context no longer stands, when the browser setting goes off, when the
  browser stops, and when another page of the person's takes the window,
  which this page says, offering to take it back. A window Aqua has not
  opened, or closed, waits and shows as soon as Aqua opens it.
  """

  use PrismWeb, :live_view

  alias Cyfr.Bus.ThreadEvent

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, session, socket) do
    thread_id = session["thread_id"]

    socket =
      socket
      |> assign(:thread_id, thread_id)
      |> assign(:stream, nil)
      |> assign(:watch, nil)
      |> assign(:monitor, nil)
      |> assign(:dropped, 0)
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
      send(socket.parent_pid, {:browser_shown, socket.assigns.thread_id, shown})
      assign(socket, :told, shown)
    else
      socket
    end
  end

  defp shown?(assigns), do: assigns.window? or assigns.stream != nil

  # Whether the person's browser holds a window for this thread now.
  defp read_window(%{assigns: %{context: ctx, thread_id: id}} = socket) when is_binary(id),
    do:
      assign(
        socket,
        :window?,
        id in Opus.Browser.windows(ctx.instance, ctx.athanor_id, ctx.user_id)
      )

  defp read_window(socket), do: socket

  # ============================================================================
  # Events
  # ============================================================================

  # The person asks to see the window, at the size the hook measured.
  @impl true
  def handle_event("browser_watch", %{"width" => width, "height" => height}, socket)
      when is_integer(width) and is_integer(height) and is_nil(socket.assigns.watch) do
    args = %{
      "thread" => socket.assigns.thread_id,
      "width" => clamp(width),
      "height" => clamp(height)
    }

    case PrismWeb.Ops.call_tool(socket.assigns.context, "browser.watch", args) do
      {:ok, _watching} ->
        {:noreply, assign(socket, :stream, :starting)}

      {:error, reason} ->
        {:noreply, assign(socket, :stream, {:refused, Sanctum.Refusals.render(reason)})}
    end
  end

  def handle_event("browser_watch", _params, socket), do: {:noreply, socket}

  # The page drew image n of the watch it names: the next may come. One
  # drawn for a watch this page no longer holds is dropped.
  def handle_event(
        "browser_drawn",
        %{"watch" => id, "n" => n},
        %{assigns: %{watch: watch}} = socket
      )
      when is_integer(n) and watch != nil do
    if id == watch_id(watch), do: :ok = Opus.Browser.seen(watch, n)
    {:noreply, socket}
  end

  def handle_event("browser_drawn", _params, socket), do: {:noreply, socket}

  # The person's clicks and keys, for the window this page watches, one
  # batch on its way at a time: the hook sends the next once it hears the
  # last was taken. What does not read as events, or comes while one is on
  # its way, is dropped and counted, and the hook is told it may go on.
  # A batch for a watch this page no longer holds is dropped unanswered:
  # the hook leaves what it held for that watch once it hears it ended.
  def handle_event(
        "browser_input",
        %{"watch" => id, "browser_input" => events},
        %{assigns: %{watch: watch}} = socket
      )
      when is_list(events) and watch != nil do
    if id == watch_id(watch) do
      case Opus.Browser.input(watch, events) do
        :ok ->
          {:noreply, socket}

        {:error, _busy_or_bad} ->
          {:noreply,
           socket
           |> assign(:dropped, socket.assigns.dropped + 1)
           |> push_event("browser_input_taken", %{watch: id})}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("browser_input", _params, socket), do: {:noreply, socket}

  def handle_event("browser_close", _params, socket), do: {:noreply, stop(socket)}

  # ============================================================================
  # The watch and the thread
  # ============================================================================

  @impl true
  def handle_info({Opus.Browser, {holder, _ref} = watch, :watching}, socket) do
    case socket.assigns do
      %{stream: :starting, watch: nil} ->
        {:noreply, socket |> assign(:watch, watch) |> assign(:monitor, Process.monitor(holder))}

      # The person closed it before it was admitted: it ends at once.
      _closed_meanwhile ->
        :ok = Opus.Browser.unwatch(watch)
        {:noreply, socket}
    end
  end

  def handle_info(
        {Opus.Browser, watch, {:image, n, %{bytes: jpeg}}},
        %{assigns: %{watch: watch}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:stream, :showing)
     |> push_event("browser_image", %{watch: watch_id(watch), n: n, jpeg: Base.encode64(jpeg)})}
  end

  def handle_info({Opus.Browser, watch, :waiting}, %{assigns: %{watch: watch}} = socket),
    do: {:noreply, assign(socket, :stream, :waiting)}

  # The holder took the last batch of input: the hook may send the next.
  def handle_info({Opus.Browser, watch, :input_taken}, %{assigns: %{watch: watch}} = socket) do
    :ok = Opus.Browser.input_taken(watch)
    {:noreply, push_event(socket, "browser_input_taken", %{watch: watch_id(watch)})}
  end

  # A stream that another page took leaves the window standing; any other
  # end is the browser stopping, which leaves no window to offer.
  def handle_info(
        {Opus.Browser, watch, {:ended, :replaced}},
        %{assigns: %{watch: watch}} = socket
      ),
      do: {:noreply, socket |> forget() |> assign(:stream, ended(:replaced))}

  def handle_info({Opus.Browser, watch, {:ended, reason}}, %{assigns: %{watch: watch}} = socket),
    do:
      {:noreply, socket |> forget() |> assign(:window?, false) |> assign(:stream, ended(reason))}

  # A watch this page no longer holds says nothing here.
  def handle_info({Opus.Browser, _another, _message}, socket), do: {:noreply, socket}

  def handle_info(
        {:DOWN, monitor, :process, _holder, _reason},
        %{assigns: %{monitor: monitor}} = socket
      ),
      do:
        {:noreply,
         socket |> forget() |> assign(:window?, false) |> assign(:stream, ended(:unavailable))}

  def handle_info(%ThreadEvent{kind: kind}, socket) when kind in [:tool_activity, :turn_finished],
    do: {:noreply, read_window(socket)}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp stop(%{assigns: %{watch: nil}} = socket), do: assign(socket, :stream, nil)

  defp stop(%{assigns: %{watch: watch}} = socket) do
    :ok = Opus.Browser.unwatch(watch)
    socket |> forget() |> assign(:stream, nil) |> read_window()
  end

  defp forget(%{assigns: %{watch: watch, monitor: monitor}} = socket) do
    # A watch that ended leaves nothing of its input behind in this process,
    # nor its monitor of the holder.
    if watch, do: :ok = Opus.Browser.input_taken(watch)
    if monitor, do: Process.demonitor(monitor, [:flush])
    socket |> assign(:watch, nil) |> assign(:monitor, nil)
  end

  defp clamp(side), do: side |> max(16) |> min(4096)

  # The watch as the page names it: the reference its messages carry,
  # which no other watch shares. It is a name to compare and no more.
  defp watch_id(nil), do: nil
  defp watch_id({_holder, ref}), do: ref |> :erlang.ref_to_list() |> List.to_string()

  # What the page says when the stream ended.
  defp ended(:replaced), do: :taken
  defp ended(:turned_off), do: {:ended, Aqua.browser_turned_off()}

  defp ended({:ended, {:ended_by, cause}}),
    do: {:ended, Prima.Refusal.message({:memory, "Aqua's browser", cause})}

  defp ended(_stopped),
    do: {:ended, "Aqua's browser stopped. It starts again when Aqua next uses it."}

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="workspace-browser"
      phx-hook="WorkspaceStream"
      data-stream={stream_name(@stream)}
      data-watch={watch_id(@watch)}
      data-dropped={@dropped}
    >
      <div class="mb-2 flex items-center gap-2">
        <span class="flex-1"></span>
        <button
          :if={@stream in [:starting, :showing, :waiting]}
          id="workspace-browser-close"
          type="button"
          phx-click="browser_close"
          class="rounded-full px-2 py-0.5 text-label text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
        >
          Stop showing
        </button>
      </div>

      <div :if={@stream == nil or match?({:ended, _}, @stream)} class="space-y-2">
        <p
          :if={match?({:ended, _}, @stream)}
          id="workspace-browser-ended"
          class="text-note text-text-secondary"
        >
          {elem(@stream, 1)}
        </p>
        <button
          :if={@window?}
          id="workspace-browser-watch"
          type="button"
          data-browser-watch
          class="rounded-full border border-border-control px-3 py-1.5 text-note text-text-primary hover:bg-surface-overlay"
        >
          Show Aqua's browser
        </button>
        <p :if={@window?} class="text-label text-text-muted">
          See this thread's window live and use it yourself; Aqua carries on.
        </p>
      </div>

      <div :if={match?({:refused, _}, @stream)} id="workspace-browser-refused" class="space-y-2">
        <p class="text-note text-text-secondary">{elem(@stream, 1)}</p>
        <button
          type="button"
          data-browser-watch
          class="rounded-full border border-border-control px-3 py-1.5 text-note text-text-primary hover:bg-surface-overlay"
        >
          Try again
        </button>
      </div>

      <div :if={@stream == :taken} id="workspace-browser-taken" class="space-y-2">
        <p class="text-note text-text-secondary">
          This thread's browser is showing on another page of yours now.
        </p>
        <button
          type="button"
          data-browser-watch
          class="rounded-full border border-border-control px-3 py-1.5 text-note text-text-primary hover:bg-surface-overlay"
        >
          Show it here instead
        </button>
      </div>

      <p :if={@stream == :starting} id="workspace-browser-starting" class="text-note text-text-muted">
        Opening Aqua's browser…
      </p>
      <p
        :if={@stream == :waiting}
        id="workspace-browser-waiting"
        class="text-note text-text-secondary"
      >
        Aqua has no page open in this thread yet. It shows here as soon as Aqua opens one.
      </p>

      <%!-- The window, drawn by the hook: the page keeps its own drawing,
            so only the wrapper around it is shown or hidden from here. --%>
      <div id="workspace-browser-screen" class={if(@stream == :showing, do: nil, else: "hidden")}>
        <div id="workspace-browser-canvas" phx-update="ignore">
          <canvas
            tabindex="0"
            aria-label="Aqua's browser, this thread's window. Click or type to use it."
            class="block h-auto w-full touch-none rounded-md border border-border-default bg-black outline-none focus:border-border-focus"
          ></canvas>
        </div>
      </div>
    </div>
    """
  end

  defp stream_name(nil), do: "closed"
  defp stream_name(state) when is_atom(state), do: Atom.to_string(state)
  defp stream_name({state, _sentence}), do: Atom.to_string(state)
end
