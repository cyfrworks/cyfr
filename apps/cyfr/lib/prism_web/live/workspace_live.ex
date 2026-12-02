# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.WorkspaceLive do
  @moduledoc """
  One of the person's workspace threads, at `/a/<athanor>/workspace/<id>`:
  a page of the `:athanor` session drawn full over the desktop
  (`overlay: :full`, `PrismWeb.Layouts`), so the desktop's frames keep
  running under it, and the shelf, Aqua's panel (`PrismWeb.AquaPanelLive`,
  which opens the daily thread over it) and the system layer stand above
  it. It opens from the thread's pointer or a report on the daily thread,
  and from the panel's list, and its close goes back to the desktop.

  On the desk the thread's posts stand at the side and its steps and what
  it made stand in the middle; in the hand the posts are the screen and
  the steps and results are a second tab. The posts are the thread pane (`PrismWeb.ThreadPaneLive`) on this thread, so words
  typed there go to this thread's own soul, and a crew member's thread
  under it opens in that pane, which leads back. The steps are
  `Aqua.steps/3`'s, worded by Aqua (`Aqua.Steps`), read again as the
  thread's events arrive; the results are the posts of Aqua's that hold a
  picture, a file or a link, which the pane reads and tells this page
  (`{:results, …}`, `{:result, …}`), drawn as the pane draws a post, and
  with none of them a finished thread's result is Aqua's last answer
  there (`{:answer, …}`). The
  pane reads a thread's newest posts only, as many as it shows: when its
  read filled that window, the results say they are what the latest posts
  hold, as the thread shows them, and no earlier result is listed
  as if there were none. The thread's title and state are `Aqua.workspace/2`'s, worded by
  `PrismWeb.DisplayHelpers.work_state/1`, read again when the person's
  list announces the thread (`Cyfr.Bus.ThreadListed`), which a crew
  member's thread under it announces too. Above the steps stands who
  is at work there, one row an agent with its last step and how long ago
  (`Aqua.at_work/2`), read with the steps and again every few seconds,
  since a crew member's steps happen in its own thread. Stop, while the
  thread is working or needs the person, stops all of its work.

  The row's toggle opens the pane's menu (`<pane>-menu`) by JS commands
  alone; the pane, told the toggle's id (`"menu_toggle"`), closes it on a
  press away and on Escape. While the menu is open the toggle stands
  expanded and out of reach (`inert`), so a press on it is a press away,
  which closes it. The menu's Delete of this thread leaves the page for
  the desktop, as the pane tells it (`{:deleted, id}`).

  Every read is the person's own: the page's context is focused on the
  athanor in its address, which only its person may focus
  (`PrismWeb.Focus`), and the thread is read under it, so a thread of
  another athanor, a thread of another kind, an id of none or a thread
  deleted while it is open reads as not here, with nothing of it shown
  and no composer. A grant the pane's turn needs is asked in this
  page's system layer (`PrismWeb.SystemLayer`), under its context.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Cyfr.Bus.{ThreadEvent, ThreadListed}
  alias Phoenix.LiveView.JS
  alias PrismWeb.{SystemLayer, ThreadPaneLive}

  # The thread's events after which its steps are read again.
  @step_events [
    :message,
    :tool_activity,
    :turn_started,
    :turn_paused,
    :turn_finished
  ]

  @tabs ~w(posts work)

  # How often the rows of who is at work are read again: a crew member's
  # step happens in its own thread, and each row's age moves.
  @at_work_every 10_000

  @doc "The address of workspace thread `id` in the athanor `route` names."
  @spec address(String.t() | nil, String.t()) :: String.t()
  def address(route, id) when is_binary(id),
    do: PrismWeb.Focus.path(route, "/workspace/" <> URI.encode(id, &URI.char_unreserved?/1))

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    ctx = socket.assigns.context

    socket =
      socket
      |> assign(:page_title, "Workspace thread")
      |> assign(:overlay, :full)
      |> assign(:tab, "posts")
      |> assign(:steps, [])
      |> assign(:at_work, [])
      |> assign(:results, [])
      |> assign(:answer, nil)
      |> assign(:window, nil)
      |> assign(:pane, nil)
      |> assign(:thread_id, id)

    case Aqua.workspace(ctx, id) do
      {:ok, work} ->
        if connected?(socket) do
          follow(ctx, id)
          Process.send_after(self(), :at_work, @at_work_every)
        end

        {:ok,
         socket
         |> assign(:work, work)
         |> assign(:page_title, work.title)
         |> read_steps()}

      {:error, _none} ->
        {:ok, assign(socket, :work, :none)}
    end
  end

  # The thread's own events and the person's list of threads.
  defp follow(ctx, id) do
    actor = Sanctum.Context.actor(ctx)
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, id))
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, ctx.user_id))
  end

  # The steps and who is at work as they stand; a read that fails keeps
  # what was shown.
  defp read_steps(%{assigns: %{work: %{id: id}}} = socket) do
    socket =
      case Aqua.steps(socket.assigns.context, id) do
        {:ok, steps} -> assign(socket, :steps, steps)
        {:error, _unread} -> socket
      end

    read_at_work(socket)
  end

  defp read_steps(socket), do: socket

  defp read_at_work(%{assigns: %{work: %{id: id}}} = socket) do
    case Aqua.at_work(socket.assigns.context, id) do
      {:ok, rows} -> assign(socket, :at_work, rows)
      {:error, _unread} -> socket
    end
  end

  defp read_at_work(socket), do: socket

  # The thread as it is now; one that cannot be found is gone, and the
  # page says so, with nothing of it left.
  defp read_work(%{assigns: %{work: %{id: id}}} = socket) do
    case Aqua.workspace(socket.assigns.context, id) do
      {:ok, work} -> socket |> assign(:work, work) |> assign(:page_title, work.title)
      {:error, :not_found} -> gone(socket)
      {:error, _unread} -> socket
    end
  end

  defp gone(socket) do
    socket
    |> assign(:work, :none)
    |> assign(:page_title, "Workspace thread")
    |> assign(:steps, [])
    |> assign(:results, [])
    |> assign(:answer, nil)
    |> assign(:window, nil)
    |> assign(:pane, nil)
  end

  # ============================================================================
  # Events
  # ============================================================================

  # In the hand: the thread's posts, or the steps and results.
  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, assign(socket, :tab, tab)}

  def handle_event("tab", _params, socket), do: {:noreply, socket}

  # The person's stop of the thread's work, all of it, its crew members'
  # included (`Aqua.Runner.stop_turn/2`); the state is read again when the
  # list announces it.
  def handle_event("stop", _params, %{assigns: %{work: %{id: id}}} = socket) do
    case PrismWeb.Ops.call_tool(socket, "thread/stop", %{"thread" => id}) do
      {:ok, _stopped} ->
        {:noreply, read_work(socket)}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not stop: #{PrismWeb.Ops.error_message(reason)}")}
    end
  end

  def handle_event("stop", _params, socket), do: {:noreply, socket}

  # ============================================================================
  # The thread, the person's list and what the pane tells this page
  # ============================================================================

  @impl true
  def handle_info(
        %ThreadEvent{thread_id: id, kind: kind},
        %{assigns: %{work: %{id: id}}} = socket
      )
      when kind in @step_events,
      do: {:noreply, read_steps(socket)}

  def handle_info(%ThreadEvent{}, socket), do: {:noreply, socket}

  def handle_info(:at_work, socket) do
    Process.send_after(self(), :at_work, @at_work_every)
    {:noreply, read_at_work(socket)}
  end

  def handle_info(
        %ThreadListed{kind: :workspace, id: id},
        %{assigns: %{work: %{id: id}}} = socket
      ),
      do: {:noreply, socket |> read_work() |> read_at_work()}

  def handle_info(%ThreadListed{kind: :removed, id: id}, %{assigns: %{work: %{id: id}}} = socket),
    do: {:noreply, gone(socket)}

  def handle_info(%ThreadListed{}, socket), do: {:noreply, socket}

  def handle_info({:pane, _pane, {:ready, pid, _thread_id}}, socket) when is_pid(pid),
    do: {:noreply, assign(socket, :pane, pid)}

  # What the thread made, as the pane read it: the newest first, and
  # whether the pane's read filled its window.
  def handle_info(
        {:pane, _pane, {:results, id, results, window}},
        %{assigns: %{work: %{id: id}}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:results, Enum.sort_by(results, & &1.seq, :desc))
     |> assign(:window, window)}
  end

  def handle_info({:pane, _pane, {:result, id, result}}, %{assigns: %{work: %{id: id}}} = socket) do
    results = [result | Enum.reject(socket.assigns.results, &(&1.id == result.id))]
    {:noreply, assign(socket, :results, Enum.sort_by(results, & &1.seq, :desc))}
  end

  # Aqua's newest answer on the thread, as the pane read it.
  def handle_info({:pane, _pane, {:answer, id, answer}}, %{assigns: %{work: %{id: id}}} = socket),
    do: {:noreply, assign(socket, :answer, answer)}

  # The person deleted this thread from the pane's menu: the page leaves
  # for the desktop, whether or not the list's removal came first.
  def handle_info({:pane, _pane, {:deleted, id}}, %{assigns: %{thread_id: id}} = socket),
    do:
      {:noreply,
       push_navigate(socket, to: PrismWeb.DesktopLive.path(socket.assigns.athanor_route))}

  # The pane asked for a thread: this one, or a crew member's thread under
  # it, which the pane shows and leads back from; another workspace thread
  # is its own layer.
  def handle_info({:pane, _pane, {:open_thread, id}}, %{assigns: %{work: %{id: id}}} = socket),
    do: {:noreply, switch_pane(socket, id)}

  def handle_info({:pane, _pane, {:open_thread, id}}, %{assigns: %{work: %{}}} = socket)
      when is_binary(id) do
    case Aqua.workspace(socket.assigns.context, id) do
      {:ok, _another} ->
        {:noreply, push_navigate(socket, to: address(socket.assigns.athanor_route, id))}

      {:error, _not_a_workspace} ->
        {:noreply, switch_pane(socket, id)}
    end
  end

  # A grant the pane's turn needs: asked in this page's layer, under this
  # page's context; the outcome goes back to the pane.
  def handle_info({:pane, _pane, {:grant, pid, prompt}}, socket) when is_pid(pid),
    do: {:noreply, SystemLayer.relay(socket, pid, prompt)}

  def handle_info({:pane, _pane, _message}, socket), do: {:noreply, socket}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The pane is turned to a thread by message once it has reported in; the
  # pane reads the thread under its own context, so an id of another
  # athanor's shows nothing.
  defp switch_pane(%{assigns: %{pane: pid}} = socket, id) when is_pid(pid) do
    send(pid, {:switch_thread, id})
    socket
  end

  defp switch_pane(socket, _id), do: socket

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(%{work: :none} = assigns) do
    ~H"""
    <div id="workspace" class="flex h-full min-h-0 flex-col">
      <.close_row athanor_route={@athanor_route} />
      <div
        id="workspace-missing"
        class="flex flex-1 flex-col items-center justify-center gap-2 p-4 text-sm text-gray-400"
      >
        <p>This workspace thread is not here.</p>
        <.link
          navigate={PrismWeb.DesktopLive.path(@athanor_route)}
          class="text-blue-400 hover:underline"
        >
          Back to the desktop
        </.link>
      </div>

      <.live_component
        module={SystemLayer}
        id={SystemLayer.layer_id()}
        context={@context}
        athanor_route={@athanor_route}
      />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id="workspace" class="flex h-full min-h-0 flex-col" data-state={@work.state}>
      <.close_row athanor_route={@athanor_route}>
        <h1 id="workspace-title" class="min-w-0 truncate text-sm font-semibold text-gray-100">
          {@work.title}
        </h1>
        <span
          id="workspace-state"
          data-state={@work.state}
          class={[
            "shrink-0 text-xs",
            if(@work.waits_on_you, do: "text-amber-300", else: "text-gray-400")
          ]}
        >
          {work_state(@work.state)}
        </span>
        <button
          :if={@work.state in ["open", "needs_you"]}
          id="workspace-stop"
          type="button"
          phx-click="stop"
          title="Stop all of this thread's work, its crew members' included"
          class="shrink-0 rounded px-2 text-xs text-gray-400 hover:bg-gray-800 hover:text-gray-100"
        >
          Stop
        </button>
        <:menu>
          <button
            id="workspace-menu-toggle"
            type="button"
            aria-controls="workspace-pane-menu"
            aria-expanded="false"
            aria-label="This thread's menu"
            title="This thread's menu"
            phx-click={open_menu()}
            class="shrink-0 rounded-md px-2 py-1 text-gray-400 hover:bg-gray-800 hover:text-gray-200"
          >
            <svg class="h-3.5 w-3.5" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
              <circle cx="3" cy="8" r="1.4" />
              <circle cx="8" cy="8" r="1.4" />
              <circle cx="13" cy="8" r="1.4" />
            </svg>
          </button>
        </:menu>
      </.close_row>

      <%!-- In the hand, the thread's posts and the steps and results are two
            tabs; on the desk both stand, and the tabs are not drawn. --%>
      <div
        id="workspace-tabs"
        role="tablist"
        aria-label="This workspace thread"
        class="flex shrink-0 border-b border-gray-800/60 md:hidden"
      >
        <button
          :for={{tab, words} <- [{"posts", "Thread"}, {"work", "Steps and results"}]}
          id={"workspace-tab-" <> tab}
          type="button"
          role="tab"
          aria-selected={to_string(@tab == tab)}
          aria-controls={"workspace-" <> tab}
          phx-click="tab"
          phx-value-tab={tab}
          class={[
            "min-h-10 flex-1 border-b-2 px-3 text-sm",
            if(@tab == tab,
              do: "border-blue-400 text-gray-100",
              else: "border-transparent text-gray-400 hover:text-gray-200"
            )
          ]}
        >
          {words}
        </button>
      </div>

      <div class="flex min-h-0 flex-1">
        <section
          id="workspace-work"
          aria-label="Steps and results"
          class={[
            "min-h-0 min-w-0 flex-1 space-y-6 overflow-y-auto p-4 lg:p-6",
            @tab != "work" && "max-md:hidden"
          ]}
        >
          <div :if={@at_work != []}>
            <h2 class="mb-2 text-xs font-semibold uppercase tracking-wide text-gray-500">
              At work
            </h2>
            <ul id="workspace-at-work" class="space-y-1">
              <li
                :for={row <- @at_work}
                id={"workspace-at-work-" <> row.agent}
                data-status={row.status}
                class="flex min-h-6 items-center gap-2 text-sm"
              >
                <span class="shrink-0 font-medium text-gray-100">{agent_name(row.agent)}</span>
                <span class="min-w-0 flex-1 truncate text-gray-300">{row.sentence}</span>
                <span class="shrink-0 text-xs text-gray-500">{relative_time(row.at)}</span>
              </li>
            </ul>
          </div>

          {live_render(@socket, PrismWeb.WorkspaceLive.BrowserLive,
            id: "workspace-browser-view",
            session:
              Map.merge(
                %{
                  "athanor_id" => @context.athanor_id,
                  "thread_id" => @work.id,
                  "entry" => @request_entry,
                  "peer" => @request_peer
                },
                CyfrWeb.ContextGuard.view_session(@instance)
              )
          )}
          <div>
            <h2 class="mb-2 text-xs font-semibold uppercase tracking-wide text-gray-500">Steps</h2>
            <p :if={@steps == []} id="workspace-no-steps" class="text-sm text-gray-500">
              Nothing done yet.
            </p>
            <ol :if={@steps != []} id="workspace-steps" class="space-y-1">
              <li
                :for={step <- @steps}
                id={"workspace-step-" <> step.id}
                data-status={step.status}
                class="flex min-h-6 items-center gap-2 text-sm"
              >
                <span
                  class={["h-2 w-2 shrink-0 rounded-full", step_dot(step.status)]}
                  aria-hidden="true"
                ></span>
                <span class="min-w-0 flex-1 truncate text-gray-200">{step.sentence}</span>
                <span :if={words = step_words(step.status)} class="shrink-0 text-xs text-gray-400">
                  {words}
                </span>
                <span class="shrink-0 text-xs text-gray-500">{format_time(step.at, :time)}</span>
              </li>
            </ol>
          </div>

          <div>
            <h2 class="mb-2 text-xs font-semibold uppercase tracking-wide text-gray-500">
              Results
            </h2>
            <p :if={@window} id="workspace-results-window" class="mb-2 text-xs text-gray-500">
              What the latest {@window} posts hold, as the thread shows them.
            </p>
            <p
              :if={made(@results, @answer, @work.state) == []}
              id="workspace-no-results"
              class="text-sm text-gray-500"
            >
              {if @window, do: "Nothing in them.", else: "Nothing made yet."}
            </p>
            <div
              :if={made(@results, @answer, @work.state) != []}
              id="workspace-results"
              class="space-y-3"
            >
              <ThreadPaneLive.message_bubble
                :for={result <- made(@results, @answer, @work.state)}
                id={"workspace-result-" <> result.id}
                role="assistant"
                content={result.content}
                author="Aqua"
                attachments={result.attachments}
                attachment_href={&ThreadPaneLive.attachment_path(@athanor_route, result.id, &1)}
                links={result.links}
              />
            </div>
          </div>
        </section>

        <%!-- The thread's posts, at the side on the desk: the thread pane on
              this thread, whose sends go to its own soul. --%>
        <aside
          id="workspace-posts"
          aria-label="Thread"
          class={[
            "flex min-h-0 min-w-0 flex-col max-md:flex-1 md:w-[26rem] md:shrink-0 md:border-l md:border-gray-800/60",
            @tab != "posts" && "max-md:hidden"
          ]}
        >
          {live_render(@socket, ThreadPaneLive,
            id: "workspace-pane",
            container: {:div, class: "flex min-h-0 flex-1 flex-col"},
            session:
              Map.merge(
                %{
                  "athanor_id" => @context.athanor_id,
                  "thread_id" => @work.id,
                  "ui_mode" => @ui_mode,
                  "menu_toggle" => "workspace-menu-toggle",
                  "entry" => @request_entry,
                  "peer" => @request_peer
                },
                CyfrWeb.ContextGuard.view_session(@instance)
              )
          )}
        </aside>
      </div>

      <.live_component
        module={SystemLayer}
        id={SystemLayer.layer_id()}
        context={@context}
        athanor_route={@athanor_route}
      />
    </div>
    """
  end

  attr :athanor_route, :any, required: true
  slot :inner_block
  slot :menu

  # The layer's own row: the thread's name and state, its menu's toggle,
  # and the close that returns to the desktop.
  defp close_row(assigns) do
    ~H"""
    <div class="flex h-10 shrink-0 items-center gap-2 border-b border-gray-800/60 pl-4 pr-2">
      {render_slot(@inner_block)}
      <span class="flex-1"></span>
      {render_slot(@menu)}
      <.link
        id="workspace-close"
        navigate={PrismWeb.DesktopLive.path(@athanor_route)}
        class="rounded-md px-2 py-0.5 text-sm text-gray-400 hover:bg-gray-800 hover:text-gray-200"
        aria-label="Back to the desktop"
        title="Back to the desktop"
      >
        ×
      </.link>
    </div>
    """
  end

  # The pane's menu opened from the row's toggle: the toggle expanded and
  # out of reach while it is open, and focus in the menu.
  defp open_menu do
    JS.remove_attribute("hidden", to: "#workspace-pane-menu")
    |> JS.set_attribute({"aria-expanded", "true"})
    |> JS.set_attribute({"inert", ""})
    |> JS.focus_first(to: "#workspace-pane-menu")
  end

  # What the thread made: the posts that hold a picture, a file or a link;
  # with none, a finished thread's last answer.
  defp made([], %{} = answer, "done"), do: [answer]
  defp made(results, _answer, _state), do: results

  # An agent at work as a person reads its name: the soul is Aqua.
  defp agent_name(name), do: if(Prima.AgentRef.soul?(name), do: "Aqua", else: name)

  # A step's state as a person reads it beside its sentence; a step done
  # says nothing more.
  defp step_words(:running), do: "Running"
  defp step_words(:failed), do: "Failed"
  defp step_words(:refused), do: "Refused"
  defp step_words(:skipped), do: "Skipped"
  defp step_words(_done), do: nil

  defp step_dot(:running), do: "bg-green-400 animate-pulse"
  defp step_dot(:done), do: "bg-green-400"
  defp step_dot(:failed), do: "bg-red-400"
  defp step_dot(_other), do: "bg-gray-500"
end
