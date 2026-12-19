# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.ToolsComponent do
  @moduledoc """
  What Aqua and every crew member may use, the one section of its page
  (`PrismWeb.AquaToolsLive`): the soul's tools mode, the person's answers
  that stand for those tools, and one panel in groups
  (`PrismWeb.AquaLive.Catalog.groups/5`): each MCP server of the athanor,
  each of CYFR's tool families, Search and Scrolls (`ScrollsComponent`,
  rendered inside its group). The section owns its reads and its writes
  under the section contract (`PrismWeb.AquaLive.Section`): it reads the
  soul's `tools` and `tools_mode` through the `aqua` tool, and every
  write goes through that tool, the gate every writer of an agent file
  goes through, then asks the page to read the section again
  (`{:refresh, :tools}`).

  A switch, an entry's or a group's, carries the state the person chose
  and writes only keys this page lists for the athanor and the list can
  hold, a group's in one `update`. The page renders the block from what
  CYFR holds and asks nobody for it: the servers' names come from their
  rows (`connections.list`, and the `mcp` rows of `programs.list`); after
  the render each server that is on is asked once what it offers
  (`Aqua.offerings/3`), and its group fills in when its own answer comes.
  Why a turn would not hand each entry is judged from the answers held,
  again after every write of the list. The Browser group's switch is the
  person's browser setting, read and written through the `browser` tool
  as the person: the browser's own actions follow it, so the group leaves
  them out. While either of Aqua's browsers, the person's or the second
  for work kept apart, is not added, the group offers to add it on the
  Programs page, where its definition is confirmed as any program's is.

  A soul that cannot be read, or whose file still holds the retired
  `tool_policy`, is said in place of the panel, in the sentence the
  `aqua` tool refuses it with.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  alias Phoenix.LiveView.JS
  alias PrismWeb.AquaLive.Catalog

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded, false)
     |> assign(:soul, nil)
     |> assign(:soul_unread, nil)
     |> assign(:provenance, %{})
     |> assign(:tool_actions, nil)
     |> assign(:servers, [])
     # Each MCP server's own answer as it came (its listing, or :silent),
     # the servers asked and not yet answered, and why a turn would not
     # hand each entry of the list, judged from the answers held.
     |> assign(:answers, %{})
     |> assign(:asking, MapSet.new())
     # The person's answers that stand for Aqua's own tools, or :unread.
     |> assign(:kept_answers, [])
     |> assign(:judgement, nil)
     |> assign(:browser, nil)
     # What the last press said, at the head of the panel.
     |> assign(:said, %{})}
  end

  @impl true
  def update(%{load: true} = assigns, socket) do
    socket = assign(socket, Map.delete(assigns, :load))

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, &1 |> load_tools() |> assign(:loaded, true)}
      )

    {:ok, socket}
  end

  # One MCP server's own answer, as it lands (`ask_servers/1`), in the
  # focus it was asked in.
  def update(%{offered: {tag, name, listing}}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, &1 |> answered(name, listing) |> judge()})
      end)

    {:ok, socket}
  end

  # The athanor's servers moved (`Cyfr.Bus.Connections`,
  # `Cyfr.Bus.ProgramRows`): their rows are read again and a server added
  # since is asked; before the first load there is nothing to read again.
  def update(%{servers_moved: true}, %{assigns: %{loaded: true}} = socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, fn socket ->
        {:noreply,
         socket
         |> assign(:servers, mcp_servers(socket.assigns.context))
         |> settle_answers()
         |> ask_servers()
         |> judge()}
      end)

    {:ok, socket}
  end

  def update(%{servers_moved: true}, socket), do: {:ok, socket}

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  # One entry's switch, set to what the person chose: on adds its key to
  # the list as it stands when the write lands, off takes it off, so a
  # switch pressed in two tabs means the same in both. Only a key this
  # page lists for the athanor is written; any other changes nothing.
  def handle_event(
        "editor_toggle_capability",
        %{"name" => name, "key" => key, "on" => on},
        socket
      )
      when is_binary(key) and on in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      if key in shown_keys(socket.assigns),
        do: write_tools(socket, name, on, [key]),
        else: {:noreply, socket}
    end)
  end

  # A group's switch, set to what the person chose: on adds every key the
  # group can set, off takes them all off, in one `update`.
  def handle_event("group_toggle", %{"group" => id, "on" => on}, socket)
      when is_binary(id) and on in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case shown_group(socket, id) do
        %{keys: [_ | _] = keys} -> write_tools(socket, "aqua", on, keys)
        _nothing_to_set -> {:noreply, socket}
      end
    end)
  end

  # The soul's tools mode, set to what the person chose: automatic, or
  # manual, which asks the person before each tool call.
  def handle_event("tools_mode_set", %{"mode" => mode}, socket)
      when mode in ["automatic", "manual"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case socket.assigns.soul do
        %{"name" => name} ->
          update_agent(socket, name, %{"tools_mode" => mode}, fn socket ->
            update(socket, :soul, &Map.put(&1, "tools_mode", mode))
          end)

        nil ->
          {:noreply, socket}
      end
    end)
  end

  # An answer that stands for one of Aqua's tools, taken back: the next
  # call of it asks, as a first one does.
  def handle_event("answer_forget", %{"id" => id}, socket) when is_binary(id) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case PrismWeb.Ops.call_tool(socket.assigns.context, "question.forget", %{"id" => id}) do
        {:ok, _gone} ->
          {:noreply, read_answers(socket)}

        {:error, reason} ->
          {:noreply,
           socket
           |> read_answers()
           |> say(:may_use, :error, PrismWeb.Ops.error_message(reason))}
      end
    end)
  end

  # Read the servers' rows again and ask each MCP server that is on and
  # has not answered, the ones that were silent among them; one already
  # being asked is not asked twice.
  def handle_event("offerings_again", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket
       |> assign(:servers, mcp_servers(socket.assigns.context))
       |> update(:answers, &Map.reject(&1, fn {_name, answer} -> answer == :silent end))
       |> settle_answers()
       |> ask_servers()
       |> judge()}
    end)
  end

  # The person's browser setting, set through the gate as the person:
  # turning it on or off on this page is their own act, which asks
  # nothing more.
  # The Browser group's switch is the setting and the group's keys
  # together, so a group switched off has none of its entries on.
  def handle_event("browser_set", %{"on" => on}, socket) when on in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context
      action = if on == "true", do: "browser.turn_on", else: "browser.turn_off"

      case PrismWeb.Ops.call_tool(ctx, action, %{}) do
        {:ok, _set} ->
          socket = assign(socket, :browser, browser_status(ctx))

          case shown_group(socket, "family-browser") do
            %{keys: [_ | _] = keys} -> write_tools(socket, "aqua", on, keys)
            _no_keys -> {:noreply, socket}
          end

        {:error, reason} ->
          {:noreply, say(socket, :may_use, :error, Sanctum.Refusals.render(reason))}
      end
    end)
  end

  @impl true
  # The servers' asks end with the batch; each answer came on its own.
  def handle_async(:offerings, _ended, socket), do: {:noreply, socket}

  # Why a turn would not hand each entry, judged from the answers held, in
  # the focus it was asked in.
  def handle_async(:judgement, {:ok, {tag, judgement}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        socket,
        tag,
        &{:noreply, assign(&1, :judgement, judgement)}
      )

  def handle_async(:judgement, {:exit, _reason}, socket), do: {:noreply, socket}

  defp say(socket, place, kind, text),
    do: update(socket, :said, &Map.put(&1, place, {kind, text}))

  # The soul alone, as the `aqua` tool's `get` reads it, in the string-keyed projection
  # the panel reads: its name, its tools and its tools mode. A list that
  # cannot be read is not a soul with no tools: the page says so in place
  # of the panel, and a soul whose file still holds the retired
  # `tool_policy` is refused as a conflict whose sentence says what to
  # change, which stands there instead of a fault's words.
  defp load_tools(socket) do
    ctx = socket.assigns.context
    soul_type = Aqua.agent_soul_type()

    {soul, unread} =
      case call_aqua(ctx, "get", %{"name" => Prima.AgentRef.soul_name()}) do
        {:ok, %{type: ^soul_type} = g} ->
          {%{"name" => g.name, "tools" => g[:tools] || [], "tools_mode" => g[:tools_mode]}, nil}

        {:error, {:not_found, _what, _name}} ->
          {nil, nil}

        {:error, {:conflict, sentence}} when is_binary(sentence) ->
          {nil, sentence}

        _unread ->
          {nil, "Aqua and its crew members cannot be read right now — try again."}
      end

    socket
    |> assign(:soul, soul)
    |> assign(:soul_unread, unread)
    |> ensure_tool_actions_loaded()
    |> assign(:browser, browser_status(ctx))
    |> assign(:servers, mcp_servers(ctx))
    |> read_answers()
    |> settle_answers()
    |> ask_servers()
    |> judge()
  end

  # The person's answers that stand for Aqua's own tools.
  defp read_answers(socket) do
    case PrismWeb.Ops.call_tool(socket.assigns.context, "question.answers", %{}) do
      {:ok, %{answers: answers}} -> assign(socket, :kept_answers, answers)
      {:error, _unread} -> assign(socket, :kept_answers, :unread)
    end
  end

  # The athanor's MCP servers as their rows stand, asking none of them:
  # its connections and the programs whose talk is mcp; a program of any
  # other talk offers no tools. nil when either list cannot be read, which
  # is not an athanor with none.
  defp mcp_servers(ctx) do
    with {:ok, %{connections: connections}} <-
           PrismWeb.Ops.call_tool(ctx, "connections.list", %{}),
         {:ok, %{programs: programs}} <- PrismWeb.Ops.call_tool(ctx, "programs.list", %{}) do
      for %{name: name} = row <- connections ++ Enum.filter(programs, &(&1[:talk] == "mcp")),
          do: %{name: name, enabled: row.enabled == true}
    else
      _unread -> nil
    end
  end

  # Ask each MCP server that is on, has not answered and is not being
  # asked already what it offers, each in its own read, after the render:
  # each answer comes back on its own as it lands (`update/2`'s
  # `offered`), so a silent server holds no other's group.
  defp ask_servers(%{assigns: %{soul: %{"tools" => tools}}} = socket) do
    %{context: ctx, servers: servers, answers: answers, asking: asking, myself: myself} =
      socket.assigns

    names =
      for %{name: name, enabled: true} <- servers || [],
          not Map.has_key?(answers, name),
          not MapSet.member?(asking, name),
          do: name

    if names == [] do
      socket
    else
      tag = CyfrWeb.ContextGuard.capture(socket)
      view = self()

      socket
      |> assign(:asking, MapSet.union(asking, MapSet.new(names)))
      |> start_async(:offerings, fn ->
        names
        |> Task.async_stream(&{&1, Aqua.offerings(ctx, tools, [&1])},
          ordered: false,
          timeout: :infinity,
          max_concurrency: 10
        )
        |> Enum.each(fn {:ok, {name, %{listings: listings}}} ->
          Phoenix.LiveView.send_update(view, myself, offered: {tag, name, List.first(listings)})
        end)
      end)
    end
  end

  defp ask_servers(socket), do: socket

  defp answered(socket, name, listing) do
    socket
    |> update(:asking, &MapSet.delete(&1, name))
    |> update(:answers, &Map.put(&1, name, listing || :silent))
  end

  # Only the answers of servers that are on stay: one turned off or gone
  # since offers nothing to switch on.
  defp settle_answers(%{assigns: %{servers: servers}} = socket) do
    on = for %{name: name, enabled: true} <- servers || [], do: name
    update(socket, :answers, &Map.take(&1, on))
  end

  # Why a turn would not hand each entry of the list, from the answers
  # held: the answered servers read again, which answer from what they
  # hold. A judgement asked while another reads replaces it: the other
  # runs to its end, since it only reads and a kill landing in a read
  # takes its connection with it, and LiveView drops a replaced task's
  # result, so the page shows the newest.
  defp judge(%{assigns: %{soul: %{"tools" => tools}}} = socket) do
    %{context: ctx, answers: answers} = socket.assigns
    answered = for {name, %{}} <- answers, do: name
    tag = CyfrWeb.ContextGuard.capture(socket)

    socket
    |> start_async(:judgement, fn -> {tag, Aqua.offerings(ctx, tools, answered)} end)
  end

  defp judge(socket), do: socket

  # The soul's list with `keys` added or taken off, as the person chose.
  # The list as written is read back into the reply to the press, so the
  # switch shows the write before it takes another press; the section is
  # read again after.
  defp write_tools(socket, name, on, keys) do
    edit = if on == "true", do: "tools_add", else: "tools_remove"
    update_agent(socket, name, %{edit => keys}, &written(&1, socket.assigns.context))
  end

  # One `aqua` `update` of the agent `name` from what Aqua may use:
  # written, `shown` draws it in the reply to the press and the section is
  # read again after; refused, the group says why.
  defp update_agent(socket, name, change, shown) do
    case call_aqua(socket.assigns.context, "update", Map.put(change, "name", name)) do
      {:ok, _} ->
        send(self(), {:refresh, :tools})
        {:noreply, shown.(socket)}

      {:error, reason} ->
        {:noreply, say(socket, :may_use, :error, "Update failed: #{error_message(reason)}")}
    end
  end

  defp written(%{assigns: %{soul: %{"name" => soul} = stored}} = socket, ctx) do
    case call_aqua(ctx, "get", %{"name" => soul}) do
      {:ok, %{tools: tools}} when is_list(tools) ->
        assign(socket, :soul, Map.put(stored, "tools", tools))

      _unread ->
        socket
    end
  end

  defp written(socket, _ctx), do: socket

  # Every key the page lists for this athanor and can set.
  defp shown_keys(assigns) do
    {own, servers} = shown_groups(assigns)
    Enum.flat_map(own ++ servers, & &1.keys)
  end

  # The groups the block shows now: CYFR's own, then the servers'.
  defp shown_groups(assigns) do
    tools = (assigns.soul && assigns.soul["tools"]) || []

    Catalog.groups(
      assigns.tool_actions || [],
      assigns.servers,
      assigns.answers,
      (assigns.judgement && assigns.judgement.unhanded) || %{},
      tools
    )
  end

  defp shown_group(socket, id) do
    {own, servers} = shown_groups(socket.assigns)
    Enum.find(own ++ servers, &(&1.id == id))
  end

  # The browser setting, whether each of Aqua's browsers is added and
  # whether either runs, as `browser.status` answers them; nil when it
  # cannot be read.
  defp browser_status(ctx) do
    case PrismWeb.Ops.call_tool(ctx, "browser.status", %{}) do
      {:ok, status} -> status
      {:error, _unread} -> nil
    end
  end

  # Enumerate `(tool, [actions...])` from the live MCP registry — populated
  # once per page open, so the matrix UI can render real (tool, action)
  # pairs the user can toggle. native_search is included as a bare key
  # (no actions enum); its own checkbox stands for it.
  defp ensure_tool_actions_loaded(socket) do
    if socket.assigns[:tool_actions] do
      socket
    else
      assign(socket, :tool_actions, without_setting(Catalog.enumerate_tool_actions()))
    end
  end

  # The actions that follow the person's browser setting have no checkbox:
  # the browser section stands for them.
  defp without_setting(tool_actions) do
    for {tool, actions} <- tool_actions do
      kept =
        if is_list(actions),
          do:
            Enum.reject(actions, fn {action, _kind} ->
              Sanctum.Catalog.follows_setting?(tool, action)
            end),
          else: actions

      {tool, kept}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="aqua-tools">
      <%!-- Why the soul could not be read: a fault's words, or the
            sentence that says what to change in a soul still holding
            `tool_policy`. --%>
      <p
        :if={@loaded and @soul_unread != nil}
        data-test="agents-unavailable"
        class="px-4 py-6 text-center text-label text-status-warning"
      >
        {@soul_unread}
      </p>
      <section
        :if={@soul}
        id="aqua-may-use-panel"
        class="rounded-lg border border-border-default bg-surface-raised px-4 py-3"
      >
        <.may_use
          myself={@myself}
          agent={@soul}
          groups={shown_groups(assigns)}
          tools={@soul["tools"] || []}
          browser={@browser}
          athanor={@athanor}
          context={@context}
          provenance={@provenance}
          servers_read={@servers != nil}
          answers={@kept_answers}
          said={@said[:may_use]}
        />
      </section>
    </div>
    """
  end

  attr :myself, :any, required: true
  attr :agent, :map, required: true
  attr :groups, :any, required: true
  attr :tools, :list, required: true
  attr :browser, :map, default: nil
  attr :athanor, :any, default: nil
  attr :context, :any, required: true
  attr :provenance, :map, default: %{}
  attr :servers_read, :boolean, default: true
  attr :answers, :any, default: []
  attr :said, :any, default: nil

  # What Aqua and every crew member may use: the MCP servers' groups,
  # then CYFR's own.
  defp may_use(assigns) do
    {own, servers} = assigns.groups

    assigns =
      assign(assigns,
        own: own,
        servers: servers,
        unread?: not assigns.servers_read
      )

    ~H"""
    <section
      id="aqua-may-use"
      aria-label="What Aqua may use"
      class="space-y-3"
    >
      <div>
        <p class="mt-0.5 text-label text-text-secondary">
          These switches bind CYFR's tools and your MCP servers, not a program's own tools or setup.
        </p>
        <p class="mt-0.5 text-label text-text-secondary">
          A program can still reach a host you said no to on a card. To limit that, set its Hosts in Programs, under Settings.
        </p>
        <.notice said={@said} />
      </div>

      <.tools_mode mode={@agent["tools_mode"]} answers={@answers} target={@myself} />

      <div class="space-y-1.5">
        <h5 class="text-label font-medium text-text-secondary">Your MCP servers</h5>
        <p
          :if={@unread?}
          data-test="aqua-servers-unread"
          class="flex flex-wrap items-center gap-2 text-label text-status-warning"
        >
          Your MCP servers cannot be read right now.
          <button
            type="button"
            phx-click="offerings_again"
            phx-target={@myself}
            class="rounded-full px-2 py-1 text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
          >
            Ask again
          </button>
        </p>
        <p
          :if={@servers == [] and not @unread?}
          data-test="aqua-no-servers"
          class="rounded-md border border-dashed border-border-default px-3 py-2 text-label text-text-muted"
        >
          No MCP server here yet. One you add on
          <.link
            :if={@athanor}
            navigate={PrismWeb.Focus.path(@athanor, "/mcp-servers")}
            class="text-text-primary underline hover:text-text-secondary"
          >
            MCP servers
          </.link>
          shows here with its tools, resources and prompts, off until you switch them on.
        </p>
        <div
          :if={@servers != []}
          class="rounded-md border border-border-default divide-y divide-border-default"
        >
          <.group
            :for={group <- @servers}
            group={group}
            tools={@tools}
            target={@myself}
            agent={@agent["name"]}
            athanor={@athanor}
          />
        </div>
      </div>
      <div class="space-y-1.5">
        <h5 class="text-label font-medium text-text-secondary">CYFR's own</h5>
        <div class="rounded-md border border-border-default divide-y divide-border-default">
          <%= for group <- @own do %>
            <%= cond do %>
              <% group.id == "scrolls" -> %>
                <.live_component
                  module={PrismWeb.AquaLive.ScrollsComponent}
                  id="aqua-scrolls-section"
                  context={@context}
                  athanor={@athanor}
                  provenance={@provenance}
                  group={group}
                  tools={@tools}
                  target={@myself}
                />
              <% group.id == "family-browser" and @browser != nil -> %>
                <.group
                  group={group}
                  tools={@tools}
                  target={@myself}
                  agent={@agent["name"]}
                  switch={
                    %{
                      setting: @browser[:on] == true,
                      event: "browser_set",
                      missing: browser_missing(@browser),
                      none_added: none_added?(@browser),
                      link: browser_link(@athanor, @browser)
                    }
                  }
                >
                  <.browser_setting athanor={@athanor} browser={@browser} />
                </.group>
              <% true -> %>
                <.group
                  group={group}
                  tools={@tools}
                  target={@myself}
                  agent={@agent["name"]}
                />
            <% end %>
          <% end %>
        </div>
      </div>
    </section>
    """
  end

  attr :mode, :string, default: nil
  attr :answers, :any, required: true
  attr :target, :any, required: true

  # The soul's tools mode, at the head of what Aqua may use: automatic,
  # the mode when none is set, uses what is switched on below without
  # asking; manual asks the person before each tool call. Under it, in
  # either mode, the person's answers that stand for those tools, each
  # with its Remove; `:unread` when they could not be read.
  defp tools_mode(assigns) do
    assigns = assign(assigns, :manual, assigns.mode == "manual")

    ~H"""
    <div
      id="aqua-tools-mode"
      data-mode={if @manual, do: "manual", else: "automatic"}
      class="space-y-2 rounded-md border border-border-default px-3 py-2"
    >
      <div class="flex items-center justify-between gap-3">
        <div>
          <p class="text-label font-medium text-text-primary">Ask before each tool call</p>
          <p class="text-label text-text-secondary">
            {if @manual,
              do:
                "Manual: Aqua asks you before each tool call, unless your answer for that tool stands or the call only shows you something.",
              else: "Automatic: Aqua uses what is switched on below without asking."}
          </p>
        </div>
        <button
          id="aqua-tools-mode-switch"
          type="button"
          role="switch"
          aria-checked={to_string(@manual)}
          aria-label="Ask before each tool call"
          phx-click="tools_mode_set"
          phx-disable-with="Saving…"
          phx-value-mode={if @manual, do: "automatic", else: "manual"}
          phx-target={@target}
          class={[
            "min-w-12 shrink-0 rounded-full px-3 py-1 text-label font-medium [&.phx-click-loading]:animate-pulse",
            if(@manual,
              do: "bg-work-surface text-status-success hover:bg-surface-overlay",
              else: "bg-surface-overlay text-text-secondary hover:bg-surface-overlay"
            )
          ]}
        >
          {if @manual, do: "Manual", else: "Automatic"}
        </button>
      </div>
      <p
        :if={@answers == :unread}
        class="text-label text-status-warning"
        data-test="aqua-answers-unread"
      >
        Your answers for these tools cannot be read right now.
      </p>
      <div :if={is_list(@answers) and @answers != []} data-test="aqua-answers">
        <p class="text-label text-text-secondary">
          You answered these on a card, for every later turn of Aqua and its crew:
        </p>
        <ul class="divide-y divide-border-default">
          <li
            :for={answer <- @answers}
            class="flex items-center justify-between gap-3 py-1 text-label"
            data-test="aqua-answer"
            data-line={answer.line}
          >
            <span class="min-w-0 break-words text-text-secondary">
              <span class="font-mono">{tool_of(answer.line)}</span>: {standing_words(answer)}
            </span>
            <button
              type="button"
              phx-click="answer_forget"
              phx-value-id={answer.id}
              phx-target={@target}
              aria-label={"Remove your answer for " <> tool_of(answer.line)}
              class="shrink-0 rounded-md px-2 py-1 text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
            >
              Remove
            </button>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  defp tool_of(line) do
    {:ok, {:tool, key}} = Prima.Question.Line.decode(line)
    key
  end

  defp standing_words(%{effect: effect, until: until}) do
    said = if effect == "allow", do: "allowed", else: "not allowed"
    if until, do: "#{String.capitalize(said)} for a while", else: "Always #{said}"
  end

  @doc """
  One group of what Aqua may use (`t:PrismWeb.AquaLive.Catalog.group/0`): a
  disclosure whose summary names the group and how much of it is on, the
  group's switch beside it, which adds or takes off its keys in one
  update (or, given `switch`, sends that switch's own event), and its
  entries, each with its own switch, its kind and why a turn would not
  hand it. A server's group says its state once: asked, silent with Ask
  again, turned off, or no longer here. The person's open or closed
  stays theirs across the page's updates.
  """
  attr :group, :map, required: true
  attr :tools, :list, required: true
  attr :target, :any, required: true
  attr :agent, :string, default: "aqua"
  attr :details_id, :string, default: nil
  attr :open, :boolean, default: false
  attr :switch, :map, default: nil
  attr :athanor, :any, default: nil
  # The plain sentence of the word the group's title is, shown beside it.
  attr :sentence, :string, default: nil
  slot :inner_block

  def group(assigns) do
    assigns =
      assigns
      |> assign(:on, switch_state(assigns.group, assigns.tools, assigns.switch))
      |> assign(:summary, summary_words(assigns.group, assigns.tools, assigns.switch))
      |> assign(
        :not_handed,
        Enum.count(
          assigns.group.entries,
          &(&1.why not in [nil, :unlistable, :per_thread] and &1.key in assigns.tools)
        )
      )
      |> assign(:server, server_of(assigns.group))

    ~H"""
    <div
      id={"aqua-group-" <> @group.id}
      data-test="aqua-group"
      data-state={@group.state}
      class="relative"
    >
      <details
        id={@details_id || "aqua-group-#{@group.id}-entries"}
        open={@open}
        phx-mounted={JS.ignore_attributes(["open"])}
        class="group/entries"
      >
        <summary class={[
          "flex min-h-11 cursor-pointer list-none items-center gap-2 py-2 pl-3 hover:bg-surface-overlay [&::-webkit-details-marker]:hidden",
          if(wide_header?(@group, @switch), do: "pr-44", else: "pr-24")
        ]}>
          <span
            aria-hidden="true"
            class="text-text-muted transition-transform group-open/entries:rotate-90"
          >
            ›
          </span>
          <span class="min-w-0 flex-1">
            <span class="text-label font-medium text-text-primary">{@group.title}</span>
            <span
              :if={@sentence}
              data-glossary-summary
              class="block text-label text-text-muted"
            >
              {@sentence}
            </span>
            <span class={[
              "ml-1 text-label tabular-nums",
              if(@group.state in [:silent, :gone, :unread] or @switch[:missing],
                do: "text-status-warning",
                else: "text-text-muted"
              )
            ]}>
              {@summary}
            </span>
            <span :if={@not_handed > 0} class="ml-1 text-label text-status-warning tabular-nums">
              {@not_handed} not handed
            </span>
          </span>
        </summary>
        <div class="space-y-1 pb-2">
          <p
            :if={state_words(@group)}
            data-test="aqua-group-state"
            class="px-3 text-label text-text-muted"
          >
            {state_words(@group)}
            <.link
              :if={@group.state == :off and @athanor}
              navigate={
                PrismWeb.Focus.path(
                  @athanor,
                  "/mcp-servers?name=" <> URI.encode_www_form(server_of(@group))
                )
              }
              class="text-text-primary underline hover:text-text-secondary"
            >
              MCP servers
            </.link>
          </p>
          {render_slot(@inner_block)}
          <ul :if={@group.entries != []} class="divide-y divide-border-default">
            <li :for={entry <- @group.entries} data-key={entry.key} class="px-3">
              <label class={[
                "flex min-h-11 cursor-pointer gap-2 py-1.5 sm:min-h-0",
                if(entry.description || entry.why, do: "items-start", else: "items-center")
              ]}>
                <input
                  type="checkbox"
                  checked={entry.key in @tools}
                  disabled={entry.why == :unlistable}
                  phx-click="editor_toggle_capability"
                  phx-target={@target}
                  phx-value-name={@agent}
                  phx-value-key={entry.key}
                  phx-value-on={to_string(entry.key not in @tools)}
                  phx-disable-with=""
                  class={[
                    "rounded-md bg-surface-raised border-border-control",
                    (entry.description || entry.why) && "mt-0.5"
                  ]}
                />
                <span class="min-w-0 flex-1">
                  <span class="flex flex-wrap items-center gap-x-2 gap-y-0.5">
                    <span
                      data-test="aqua-entry-name"
                      class={[
                        "text-label text-text-secondary break-all",
                        entry.kind == :tool && "font-mono"
                      ]}
                    >
                      {entry.name}
                    </span>
                    <.kind_tag kind={entry.kind} />
                  </span>
                  <span
                    :if={entry.description}
                    class="block break-words text-label text-text-muted"
                  >
                    {entry.description}
                  </span>
                  <%!-- Why a turn would not hand it, said of an entry that is on,
                        or of one the list can never hold. --%>
                  <span
                    :if={entry.why == :unlistable or (entry.why && entry.key in @tools)}
                    data-test="aqua-not-handed"
                    data-reason={entry.why}
                    class="block text-label text-status-warning"
                  >
                    {Catalog.not_handed(entry.why, @server)}
                  </span>
                </span>
              </label>
            </li>
          </ul>
        </div>
      </details>
      <div class="absolute right-2 top-0 flex h-11 items-center gap-1">
        <.link
          :if={@switch[:link]}
          navigate={@switch.link.to}
          class="rounded-md px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
        >
          {@switch.link.label}
        </.link>
        <button
          :if={@group.state == :silent}
          type="button"
          phx-click="offerings_again"
          phx-target={@target}
          class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
        >
          Ask again
        </button>
        <%!-- While neither browser the setting governs is added, the
              header's one control is the link that adds one: a switch
              beside it would say On for a browser no turn can use. --%>
        <button
          :if={not (@switch[:none_added] == true)}
          id={"aqua-group-" <> @group.id <> "-switch"}
          type="button"
          role="switch"
          aria-checked={aria_checked(@on)}
          aria-label={@group.title <> ": all of it"}
          data-test={@switch && @switch.event == "browser_set" && "aqua-browser-switch"}
          disabled={is_nil(@switch) and (@group.keys == [] or @group.state == :asking)}
          phx-click={if @switch, do: @switch.event, else: "group_toggle"}
          phx-disable-with="Saving…"
          phx-value-group={@group.id}
          phx-value-on={to_string(@on != :on)}
          phx-target={@target}
          class={[
            "min-w-12 shrink-0 rounded-md px-3 py-1 text-label font-medium disabled:cursor-not-allowed disabled:opacity-50 [&.phx-click-loading]:animate-pulse",
            cond do
              @on == :on -> "bg-work-surface text-status-success hover:bg-surface-overlay"
              @on == :some -> "bg-work-surface text-status-success hover:bg-work-surface"
              true -> "bg-surface-overlay text-text-secondary hover:bg-surface-overlay"
            end
          ]}
        >
          {switch_words(@on)}
        </button>
      </div>
    </div>
    """
  end

  # The browser's switch reads what a turn would have: on only while the
  # setting is on and every one of its keys is, off only while neither is.
  defp switch_state(group, tools, %{setting: setting}) do
    keys = Catalog.switch(group.keys, tools)

    cond do
      group.keys == [] -> if setting, do: :on, else: :off
      setting and keys == :on -> :on
      not setting and keys == :off -> :off
      true -> :some
    end
  end

  defp switch_state(group, tools, nil), do: Catalog.switch(group.keys, tools)

  # What of Aqua's browser is missing for a turn to use it, said on the
  # Browser group's header, and where to put it right.
  defp browser_missing(%{browser: "not added"}), do: "not added yet"
  defp browser_missing(%{browser: "turned off in Programs"}), do: "turned off in Programs"

  defp browser_missing(%{browser: "named for another program"}),
    do: "its name is another program's"

  defp browser_missing(_ready), do: nil

  # Whether neither of Aqua's browsers, the person's or the second, is
  # added: the setting then governs none.
  defp none_added?(browser), do: browser[:browser] != "added" and browser[:apart] != "added"

  defp browser_link(nil, _browser), do: nil

  defp browser_link(athanor, %{browser: "not added"}),
    do: %{label: "Add it", to: PrismWeb.Focus.path(athanor, "/programs?add=browser&from=aqua")}

  defp browser_link(athanor, %{browser: state})
       when state in ["turned off in Programs", "named for another program"],
       do: %{label: "Programs", to: PrismWeb.Focus.path(athanor, "/programs")}

  defp browser_link(_athanor, _ready), do: nil

  defp aria_checked(:on), do: "true"
  defp aria_checked(:off), do: "false"
  defp aria_checked(:some), do: "mixed"

  defp switch_words(:on), do: "On"
  defp switch_words(:off), do: "Off"
  defp switch_words(:some), do: "Some"

  # Whether the header leaves room for a wider control beside the switch:
  # Ask again or a link.
  defp wide_header?(group, switch),
    do: group.state == :silent or (switch || %{})[:link] != nil

  defp server_of(%{id: "server-" <> name}), do: name
  defp server_of(_own), do: nil

  # How much of a group is on, or what it is when it switches no entries
  # of its own.
  defp summary_words(%{id: "search"}, _tools, _switch), do: "the provider's own web search"
  defp summary_words(_group, _tools, %{missing: missing}) when is_binary(missing), do: missing
  defp summary_words(_group, _tools, %{event: "browser_set"}), do: "Aqua's own Chrome"

  defp summary_words(%{state: state, entries: entries}, tools, _switch)
       when state in [:asking, :silent, :off, :gone, :unread] do
    case Enum.count(entries, &(&1.key in tools)) do
      0 -> server_state(state)
      on -> server_state(state) <> kept(state, on)
    end
  end

  defp summary_words(%{entries: []}, _tools, _switch), do: nil

  defp summary_words(%{entries: entries}, tools, _switch),
    do: "#{Enum.count(entries, &(&1.key in tools))} of #{length(entries)} on"

  defp server_state(:asking), do: "asking what it offers…"
  defp server_state(:silent), do: "did not answer"
  defp server_state(:off), do: "turned off"
  defp server_state(:gone), do: "no longer here"
  defp server_state(:unread), do: "cannot be read now"

  # What of a server that is not answering stays on, in the same reading.
  defp kept(:off, on), do: ", #{entries_word(on)} kept on for when it is back"
  defp kept(:gone, on), do: ", #{entries_word(on)} still on, to switch off"
  defp kept(_state, on), do: ", #{entries_word(on)} on for when it answers"

  defp entries_word(1), do: "1 entry"
  defp entries_word(n), do: "#{n} entries"

  # What a server's state means, inside its group; the state itself is
  # said on the group's summary.
  defp state_words(%{state: :silent}),
    do:
      "What it offers is not shown until it answers. What is on stays on until you switch it off."

  defp state_words(%{state: :off}),
    do: "It is not asked, and nothing of it is handed. Turn it on in"

  defp state_words(%{state: :gone, title: name}),
    do: "There is no MCP server named #{name} here now. Switch off what the list still names."

  defp state_words(%{id: "search"}),
    do:
      "Search that the model's provider runs itself, inside its own service, where the " <>
        "provider offers it."

  defp state_words(_group), do: nil

  attr :kind, :atom, required: true

  # An entry's kind: a CYFR action's as a turn's policy reads it, a
  # server's offering by what it is.
  defp kind_tag(%{kind: kind} = assigns) when kind in [:tool, :resources, :prompts] do
    ~H"""
    <span class="inline-flex items-center rounded-md bg-surface-overlay px-1.5 py-0.5 text-label font-medium text-text-secondary">
      {kind_label(@kind)}
    </span>
    """
  end

  defp kind_tag(%{kind: kind} = assigns) when kind in [:read, :write, :execute, :destructive] do
    ~H"""
    <span class={[
      "inline-flex items-center rounded-md px-1.5 py-0.5 text-label font-medium",
      case @kind do
        :read -> "bg-work-surface text-status-success"
        :write -> "bg-surface-overlay text-text-primary"
        :execute -> "bg-warning-surface text-status-warning"
        :destructive -> "bg-error-surface text-status-error"
      end
    ]}>
      {kind_label(@kind)}
    </span>
    """
  end

  defp kind_tag(assigns), do: ~H""

  defp kind_label(:read), do: "Read"
  defp kind_label(:write), do: "Write"
  defp kind_label(:execute), do: "Execute"
  defp kind_label(:destructive), do: "Destructive"
  defp kind_label(:tool), do: "Tool"
  defp kind_label(:resources), do: "Resources"
  defp kind_label(:prompts), do: "Prompts"

  attr :athanor, :any, default: nil
  attr :browser, :map, required: true

  # What the person's browser setting, the Browser group's switch, means,
  # and adding Aqua's browser while it is not added.
  defp browser_setting(assigns) do
    ~H"""
    <div id="aqua-browser" data-test="aqua-browser" class="space-y-2 px-3">
      <p class="text-label text-text-secondary">
        Aqua has a Chrome of its own that is yours alone, with a window for each thread. While this is on, Aqua opens, reads and acts on sites in it. Off, Aqua cannot use it and its windows close; your sign-ins in it stay.
      </p>
      <p class="text-label text-text-muted">
        Aqua is told never to send, submit, buy or publish on a site without your word; that is its instruction, not a lock. A site you sign in to in this Chrome is open to Aqua too.
      </p>
      <p
        :if={@browser[:browser] == "not added"}
        class="text-label text-text-secondary"
        data-test="aqua-browser-add"
      >
        Aqua's browser is not added yet.
        <.link
          :if={@athanor}
          navigate={PrismWeb.Focus.path(@athanor, "/programs?add=browser&from=aqua")}
          class="text-text-primary underline hover:text-text-secondary"
        >
          Add Aqua's browser
        </.link>
      </p>
      <p :if={@browser[:browser] == "turned off in Programs"} class="text-label text-status-warning">
        Aqua's browser is disabled on the Programs page; enable it there.
      </p>
      <p
        :if={@browser[:browser] == "named for another program"}
        class="text-label text-status-warning"
      >
        A program named aqua-browser is not Aqua's browser; rename or remove it on the Programs page.
      </p>
      <p
        :if={@browser[:apart] == "not added"}
        class="text-label text-text-secondary"
        data-test="aqua-browser-add-apart"
      >
        Work you ask Aqua to keep apart uses a second Chrome, with none of your sign-ins in it. It is not added yet.
        <.link
          :if={@athanor}
          navigate={PrismWeb.Focus.path(@athanor, "/programs?add=browser-apart&from=aqua")}
          class="text-text-primary underline hover:text-text-secondary"
        >
          Add the second browser
        </.link>
      </p>
      <p :if={@browser[:apart] == "turned off in Programs"} class="text-label text-status-warning">
        Aqua's second browser is disabled on the Programs page; enable it there.
      </p>
      <p :if={@browser[:apart] == "named for another program"} class="text-label text-status-warning">
        A program named aqua-browser-apart is not Aqua's second browser; rename or remove it on the Programs page.
      </p>
    </div>
    """
  end
end
