# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.ContextGuardRosterTest do
  @moduledoc """
  Every console callback that holds a session context passes
  `CyfrWeb.ContextGuard`, and the roster of those callbacks is exact.

  The roster is the session-bearing callback inventory: the routed
  LiveViews, the nested ones, the LiveComponents and the tasks whose
  results come back to a socket. The
  tree is read against it both ways — a LiveView, component or task the
  roster does not name fails here until it is guarded and named, and a
  roster row whose module is gone fails too.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @prism_web "apps/cyfr/lib/prism_web"

  # Routed through the `:athanor` live_session, whose on_mount is the guard.
  @routed ~w(
    DesktopLive ChatRedirectLive AquaLive FilesLive ActivitiesLive
    EnforcementsLive ExecutionsLive CompendiumLive EntryLive RegistryLive
    MyReportsLive BuildsLive VaultLive ApiKeysLive WebhooksLive
    SchedulesLive SettingsLive
    SettingsLive.AccountLive SettingsLive.DevicesLive SettingsLive.PreferencesLive
    SettingsLive.PeopleLive SettingsLive.PlatformLive SettingsLive.MemoryLive
    SettingsLive.SetupLive SettingsLive.SystemLive ProgramsLive McpServersLive TipsLive LegalLive
  )

  # The sign-in page and the invitation page are what an anonymous caller
  # comes for; neither holds a session's context. The setup page's first step is sessionless too;
  # signed in, it mounts the guard itself (`CyfrWeb.ContextGuard.on_mount/4`),
  # as a nested view does.
  @public ~w(LoginLive SetupLive InviteLive)

  # Rendered by a layout or a view with `live_render/3`; each mounts the guard itself.
  # The desktop is the `:athanor` session's root layout's, beside the page.
  @nested ~w(
    ShellLive AquaPanelLive ThreadPaneLive SharedThreadLive
    ShellLive.BrowserLive
  )

  # Each `handle_event` and `update` that acts on the context runs inside `guard/2`.
  @components ~w(
    AquaLive.AgentsComponent AquaLive.AvatarComponent AquaLive.NotesComponent AquaLive.RestoreComponent
    AquaLive.ScrollsComponent AquaLive.ToolsComponent SettingsLive.CanvasesComponent
    ReportComponent
    CommandPaletteLiveComponent SystemLayer SystemLayer.Walkthrough CanvasLive
    SetUpComponent
  )

  # The tasks started from the console, by file, and each answer they send
  # back: the file whose callback takes it, and what that callback matches —
  # a `handle_info/2` message `{answer, ...}`, a `handle_async/3` named
  # `answer`, or an `update/2` whose assigns carry the key `answer`. Every
  # other deferred path — pane and host messages, runner broadcasts, a
  # component's message to its page, `send_update/3` fan-out — lands in a
  # guarded callback of its own.
  @tasks %{
    "model_catalog.ex" =>
      {1,
       [
         {"live/aqua_live.ex", :list_models_result},
         {"live/thread_pane_live.ex", :list_models_result}
       ]},
    # An entry's pull and a push, each answered to the page, and the
    # page's read of its entries and its search.
    "live/compendium_live.ex" =>
      {4,
       [
         {"live/compendium_live.ex", :deliver},
         {"live/compendium_live.ex", :entries},
         {"live/compendium_live.ex", :search}
       ]},
    "live/builds_live.ex" => {1, [{"live/builds_live.ex", :deliver}]},
    # A run started from the entry's page, which may wait on a card
    # the page's own layer draws.
    "live/entry_live.ex" => {1, [{"live/entry_live.ex", :run}]},
    # An abuse report, answered to the dialog itself.
    "live/components/report_component.ex" =>
      {1, [{"live/components/report_component.ex", :report}]},
    # A deprecate or a yank, and the page's read of the registry.
    "live/registry_live.ex" =>
      {3,
       [
         {"live/registry_live.ex", :act},
         {"live/registry_live.ex", :load},
         {"live/registry_live.ex", :managed}
       ]},
    # A program row's call: adding one, or its Test, Refresh, Restart,
    # hosts, Update or Reset folder; and its program asked whether the
    # person signed it in on Set up's terminal.
    "live/programs_live.ex" =>
      {2, [{"live/programs_live.ex", :call}, {"live/programs_live.ex", :look}]},
    # A connection's or an MCP program's call on the MCP servers page:
    # adding one, or a connection's Edit, Enable, Disable, Test, Refresh
    # or Remove.
    "live/mcp_servers_live.ex" => {1, [{"live/mcp_servers_live.ex", :call}]},
    # A person's disk removed, whose answer can take minutes.
    "live/settings_live/people_live.ex" =>
      {1, [{"live/settings_live/people_live.ex", :disk_removal}]},
    # A program's Close from a page that shows its terminal's frame, which
    # waits for its place to be back, answered to the frame's one owner.
    "live/components/terminal_component.ex" =>
      {1, [{"live/components/terminal_component.ex", :terminal_closed}]},
    # A thread with people, made in the panel; a person added in a thread.
    "live/aqua_panel_live.ex" => {1, [{"live/aqua_panel_live.ex", :create}]},
    "live/shared_thread_live.ex" => {1, [{"live/shared_thread_live.ex", :add}]},
    # A refresh of the tinctures.
    "live/shell_live.ex" => {1, [{"live/shell_live.ex", :deliver}]},
    # A brain's install, answered to the page, and each open editor's
    # options, answered to the agents section itself.
    "live/aqua_live/agents_component.ex" =>
      {2,
       [
         {"live/aqua_live.ex", :brain_installed},
         {"live/aqua_live/agents_component.ex", :brain_options}
       ]},
    # The person's MCP servers asked, each answer sent to the section as
    # it lands and the batch's end; and the judgement of what a turn
    # would hand, answered to Tool Permissions itself.
    "live/aqua_live/tools_component.ex" =>
      {2,
       [
         {"live/aqua_live/tools_component.ex", :offered},
         {"live/aqua_live/tools_component.ex", :offerings},
         {"live/aqua_live/tools_component.ex", :judgement}
       ]},
    # A shipped canvas's pull, answered to the canvas settings themselves.
    "live/settings_live/canvases_component.ex" =>
      {1, [{"live/settings_live/canvases_component.ex", :canvas_pull}]},
    # The one task out at a time, which is a program's listing a press
    # asked for or the start of the terminal Set up asked for; and the
    # page's watched task, which is Check again's checks or a key's List
    # its models: each answered to the page.
    "live/aqua_live.ex" =>
      {2,
       [
         {"live/aqua_live.ex", :program_listing},
         {"live/aqua_live.ex", :program_status},
         {"live/aqua_live.ex", :set_up_terminal},
         {"live/aqua_live.ex", :checked},
         {"live/aqua_live.ex", :list_models}
       ]},
    # An Aqua's offer's sheet, its archive fetched off the page's process,
    # answered to the Scrolls group.
    "live/aqua_live/scrolls_component.ex" =>
      {1, [{"live/aqua_live/scrolls_component.ex", :offered_sheet}]},
    # Set up's steps: a program's install, its sign-in, the code that
    # finishes it, and its check, each answered to the window.
    "live/components/set_up_component.ex" =>
      {4,
       [
         {"live/components/set_up_component.ex", :install},
         {"live/components/set_up_component.ex", :sign_in},
         {"live/components/set_up_component.ex", :code},
         {"live/components/set_up_component.ex", :check}
       ]},
    # The system layer's listener on `prompt.changes`, whose facts
    # the layer takes in the focus it was opened for.
    "live/system_layer.ex" => {1, [{"live/system_layer.ex", :fact}]}
  }

  # The tasks that answer to no focus, by file, and the `handle_async/3`
  # each answer comes back to in the same file. Each is started by a
  # public page, which holds no session's context (`@public`), so it
  # captures no focus and its answer is not delivered through the guard.
  # The sign-in page's check of an answer acts as no session: the request
  # it answers is bound to this browser, and it answers only the outcome
  # the page acts on. A registry signature it carries is completed in the
  # same task as the session its request was bound to, read from the store
  # and revalidated, and answers only the sentence the page shows
  # (`PrismWeb.LoginLive`). The check starts one task of its own, the
  # account service's terms read, under that session, and awaits it for a
  # bounded time; its result reaches the page only inside the check's
  # `:answer`, so the page takes no second answer.
  @unfocused %{"live/login_live.ex" => {2, [:answer]}}

  @capture ~r/\bCyfrWeb\.ContextGuard\.capture\(/

  # A held task (`Cyfr.HeldTask.start_child/3`) is a task start like any
  # other: it carries the page's focus and answers through the guard.
  @task_start ~r/\b(Cyfr\.HeldTask\.start_child|Task\.Supervisor\.(start_child|async|async_nolink)|Task\.(async|start|start_link)|start_async|assign_async)\(/

  # What a callback body names when it acts on the context: the context
  # itself, or the adapters that read it off the socket.
  @context_markers [:context, :call_tool, :call_aqua, :fetch_list, :ctx]

  defp sources do
    Path.wildcard(Path.join([@root, @prism_web, "**", "*.ex"]))
    |> Map.new(&{Path.relative_to(&1, Path.join(@root, @prism_web)), File.read!(&1)})
  end

  defp modules_using(sources, kinds) do
    for {path, text} <- sources,
        Regex.match?(~r/use (PrismWeb, :(#{kinds})|Phoenix\.Live(View|Component)\b)/, text),
        [_, name] <- [Regex.run(~r/defmodule PrismWeb\.([\w.]+) do/, text)],
        into: %{},
        do: {name, path}
  end

  # A rostered name is a module of the loaded application, so its atom
  # exists; a name that is not raises.
  defp mod(name), do: Module.safe_concat(PrismWeb, name)

  test "every LiveView in the console is rostered as routed, nested or public, and nothing else" do
    found = sources() |> modules_using("live_view") |> Map.keys() |> MapSet.new()
    rostered = MapSet.new(@routed ++ @nested ++ @public)

    assert MapSet.difference(found, rostered) == MapSet.new(),
           "LiveViews the guard roster does not name — guard them and add them here"

    assert MapSet.difference(rostered, found) == MapSet.new(),
           "roster rows whose LiveView is gone — remove them"
  end

  test "every routed LiveView is mounted through the guard, and every live route is rostered" do
    live_routes =
      for %{metadata: %{phoenix_live_view: {view, _action, _opts, session}}} <-
            Cyfr.Boundaries.routes(),
          do: {view, session}

    routed_views = MapSet.new(live_routes, fn {view, _} -> view end)

    for name <- @routed do
      assert mod(name) in routed_views, "#{name} is rostered as routed and has no live route"
    end

    for {view, session} <- live_routes, view not in Enum.map(@public, &mod/1) do
      assert view in Enum.map(@routed, &mod/1), "#{inspect(view)} is routed and not rostered"

      on_mount = get_in(session, [:extra, :on_mount]) || []

      assert Enum.any?(on_mount, &match?(%{id: {CyfrWeb.ContextGuard, :protected}}, &1)),
             "#{inspect(view)} is routed without CyfrWeb.ContextGuard on mount"
    end
  end

  test "every nested LiveView mounts the guard itself" do
    for name <- @nested do
      hooks = mod(name).__live__().lifecycle.mount

      assert Enum.any?(hooks, &match?(%{id: {CyfrWeb.ContextGuard, :protected}}, &1)),
             "#{name} is nested without `on_mount {CyfrWeb.ContextGuard, :protected}`"
    end
  end

  test "every component is rostered, and each callback that acts on the context is guarded" do
    sources = sources()
    found = modules_using(sources, "live_component")

    assert found |> Map.keys() |> MapSet.new() == MapSet.new(@components),
           "the LiveComponents and the guard roster differ: #{inspect(Map.keys(found))}"

    unguarded =
      for {name, path} <- found,
          {callback, line} <- unguarded_callbacks(Map.fetch!(sources, path)),
          do: "#{name}.#{callback} (#{path}:#{line})"

    assert unguarded == [],
           "component callbacks act on the context outside `CyfrWeb.ContextGuard.guard/2`:\n" <>
             Enum.join(unguarded, "\n")
  end

  test "every task the console starts is rostered, captures its focus, and is delivered through the guard" do
    sources = sources()
    starts = counts(sources, @task_start)
    rostered = Map.new(Map.merge(@tasks, @unfocused), fn {path, {n, _}} -> {path, n} end)

    assert starts == rostered,
           "the console's task starts and the guard roster differ: #{inspect(starts)}"

    # One capture per task started, file by file: a second task in a file
    # that already captures once is not covered by the first. A task that
    # answers to no focus captures none.
    assert counts(sources, @capture) == Map.drop(starts, Map.keys(@unfocused)),
           "the focus captures and the task starts differ, file by file"

    # Only a public page holds no session's context, and the answer such a
    # task sends back is taken where it was started.
    public = for {name, path} <- modules_using(sources, "live_view"), name in @public, do: path

    for {path, {_n, answers}} <- @unfocused, answer <- answers do
      assert path in public, "#{path} answers to no focus and is not a public page"

      assert answer_clauses(sources[path], answer) != [],
             "nothing in #{path} takes #{inspect(answer)}"
    end

    # Clause by clause: one guarded clause of a callback does not cover
    # another that takes the same answer.
    for {path, {_n, answers}} <- @tasks, {consumer, answer} <- answers do
      assert Map.has_key?(sources, consumer),
             "#{path}'s answer is rostered to #{consumer}, which is gone"

      clauses = answer_clauses(sources[consumer], answer)
      assert clauses != [], "no callback in #{consumer} takes #{path}'s #{inspect(answer)}"

      for {line, _args, _body, _how} = clause <- clauses do
        assert delivered?(clause),
               "#{consumer}:#{line} takes #{path}'s #{inspect(answer)} outside " <>
                 "CyfrWeb.ContextGuard.deliver/3, or its head cannot be read"
      end
    end
  end

  test "the delivery check fails a planted clause that takes an answer outside deliver/3" do
    planted = """
    defmodule PrismWeb.PlantedAnswer do
      use PrismWeb, :live_view

      def handle_info({:answer, tag, result}, socket) when is_map(result),
        do: CyfrWeb.ContextGuard.deliver(socket, tag, &shown(&1, result))

      def handle_info({:answer, _tag, result}, socket), do: {:noreply, shown(socket, result)}

      def handle_info({:answer, tag, result}, socket) do
        socket = assign(socket, :last, result)
        CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, &1})
      end

      def handle_info({:answer, _tag, _exit}, socket), do: {:noreply, socket}

      def handle_info({:answer, _tag, {:done, _} = message} = _answer, socket),
        do: handle_info(message, socket)

      def handle_info({:answer, _, %{}}, socket), do: {:noreply, assign(socket, :rows, %{})}

      def handle_info(@answer = message, socket), do: handle_info(message, socket)

      def handle_info({_kind = :answer, _tag, {:done, _} = message}, socket),
        do: handle_info(message, socket)

      def handle_info({kind, _tag, result}, socket) when kind in [:answer],
        do: {:noreply, shown(socket, result)}

      def handle_info({:other, result}, socket), do: {:noreply, shown(socket, result)}
    end
    """

    assert planted |> answer_clauses(:answer) |> Enum.map(&delivered?/1) ==
             [true, false, false, true, false, false, false, false, false]
  end

  test "the delivery check reads a task named with which of its kind it is" do
    planted = """
    defmodule PrismWeb.PlantedTask do
      use PrismWeb, :live_view

      def handle_async({:answer, which}, {:ok, {tag, result}}, socket),
        do: CyfrWeb.ContextGuard.deliver(ended(socket, which), tag, &shown(&1, result))

      def handle_async({:answer, _which}, {:ok, {_tag, result}}, socket),
        do: {:noreply, shown(socket, result)}

      def handle_async({:other, _which}, {:ok, result}, socket),
        do: {:noreply, shown(socket, result)}
    end
    """

    assert planted |> answer_clauses(:answer) |> Enum.map(&delivered?/1) == [true, false]
  end

  # The `def` clauses in `source` whose head may take `answer`, as
  # `{line, args, body, how}`: `how` is `:taken`, `:open` or `:unreadable`.
  defp answer_clauses(source, answer) do
    {:ok, ast} = Code.string_to_quoted(source)

    {_, clauses} =
      Macro.prewalk(ast, [], fn
        {:def, meta, [head, [{:do, body} | _]]} = node, acc ->
          {name, args} = call_head(head)

          case takes(name, args, answer) do
            false -> {node, acc}
            how -> {node, [{meta[:line], args, body, how} | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(clauses)
  end

  defp call_head({:when, _, [head | _]}), do: call_head(head)
  defp call_head({name, _, args}) when is_list(args), do: {name, args}
  defp call_head(_head), do: {nil, []}

  # A scan of the source: it reads heads, not guards or clause order, so a
  # catch-all clause (`msg`, `assigns`) is taken to follow the one that takes the answer.
  defp takes(:handle_info, [message, _socket], answer), do: message |> strip() |> leading(answer)

  # A task whose page may run several of a kind is named `{answer, which}`.
  defp takes(:handle_async, [name, _result, _socket], answer) do
    case strip(name) do
      {kind, _which} -> named(kind, answer)
      name -> named(name, answer)
    end
  end

  defp takes(:update, [assigns, _socket], answer), do: assigns |> strip() |> keyed(answer)
  defp takes(_name, _args, _answer), do: false

  # Every alias (`a = b`), at any depth, cut to its side that is not a variable.
  defp strip(pattern), do: Macro.prewalk(pattern, &unalias/1)

  defp unalias({:=, _, [left, right]}), do: unalias(if variable?(left), do: right, else: left)
  defp unalias(pattern), do: pattern

  defp variable?({name, _, ctx}), do: is_atom(name) and is_atom(ctx)
  defp variable?(_pattern), do: false

  # `:taken` when the answer position names `answer`; `:open` when what
  # names it is no literal (a variable, a pin, a call), so any answer fits.
  defp leading({:{}, _, [first | _]}, answer), do: named(first, answer)
  defp leading({first, _}, answer), do: named(first, answer)
  defp leading(message, _answer), do: whole(message)

  defp named(answer, answer), do: :taken
  defp named(name, _answer) when is_atom(name) or is_binary(name) or is_number(name), do: false
  defp named({:__aliases__, _, _module}, _answer), do: false
  defp named(_name, _answer), do: :open

  defp keyed({:%{}, _, pairs}, answer) do
    keys = Enum.map(pairs, fn {key, _value} -> key end)

    cond do
      answer in keys -> :taken
      Enum.all?(keys, &is_atom/1) -> false
      true -> :open
    end
  end

  defp keyed(assigns, _answer), do: whole(assigns)

  # A whole pattern no answer's shape: a variable, a literal, a map or a
  # struct; anything else (a pin, a call) is unreadable.
  defp whole({kind, _, _}) when kind in [:%, :%{}], do: false
  defp whole(pattern) when is_atom(pattern) or is_binary(pattern) or is_number(pattern), do: false
  defp whole(pattern), do: if(variable?(pattern), do: false, else: :unreadable)

  # The clause hands the answer to `deliver/3` under a tag its head bound
  # and reads nothing its head bound outside that call, or it drops the
  # answer: it answers the socket it was handed, unchanged. A clause open
  # to any answer passes only by dropping it.
  defp delivered?({_line, _args, _body, :unreadable}), do: false
  defp delivered?({_line, args, body, :open}), do: dropped?(List.last(args), body)

  defp delivered?({_line, args, body, :taken}) do
    dropped?(List.last(args), body) or delivered?(args |> Enum.drop(-1) |> vars(), body)
  end

  defp dropped?(socket, {reply, {name, _, ctx}}) when reply in [:noreply, :ok] and is_atom(ctx),
    do: name in vars(socket)

  defp dropped?(_socket, _body), do: false

  defp delivered?(bound, body) do
    {outside, tags} =
      Macro.prewalk(body, [], fn
        {{:., _, [{:__aliases__, _, [:CyfrWeb, :ContextGuard]}, :deliver]}, _, [_, tag, _]},
        acc ->
          {:delivered, [tag | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.any?(tags, fn
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> name in bound
      _expression -> false
    end) and MapSet.disjoint?(vars(outside), bound)
  end

  # The variables `ast` names, an underscored one apart.
  defp vars(ast) do
    {_, found} =
      Macro.prewalk(ast, MapSet.new(), fn
        {name, _, ctx} = node, acc when is_atom(name) and is_atom(ctx) ->
          if String.starts_with?(Atom.to_string(name), "_"),
            do: {node, acc},
            else: {node, MapSet.put(acc, name)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp counts(sources, pattern) do
    for {path, text} <- sources,
        n = length(Regex.scan(pattern, text)),
        n > 0,
        into: %{},
        do: {path, n}
  end

  test "the catalog adapter holds every context to the guard before it dispatches" do
    assert Map.fetch!(sources(), "ops.ex") =~ "CyfrWeb.ContextGuard.check(ctx)"
  end

  test "the drift check fails a planted component callback that skips the guard" do
    planted = """
    defmodule PrismWeb.Planted do
      use PrismWeb, :live_component

      def handle_event("go", _params, socket) do
        {:noreply, assign(socket, :rows, call_tool(socket, "x.list", %{}))}
      end

      def handle_event("safe", _params, socket) do
        CyfrWeb.ContextGuard.guard(socket, fn socket -> {:noreply, reload(socket)} end)
      end

      def handle_event("ui", _params, socket), do: {:noreply, assign(socket, :open, true)}

      defp reload(socket), do: assign(socket, :rows, socket.assigns.context)
    end
    """

    assert [{:handle_event, 4}] = unguarded_callbacks(planted)
  end

  test "the drift check fails a callback that acts on the context in a branch outside the guard" do
    planted = """
    defmodule PrismWeb.PlantedBranch do
      use PrismWeb, :live_component

      def handle_event("go", %{"now" => now}, socket) do
        if now == "yes" do
          {:noreply, assign(socket, :rows, call_tool(socket, "x.list", %{}))}
        else
          CyfrWeb.ContextGuard.guard(socket, fn socket -> {:noreply, socket} end)
        end
      end

      def update(assigns, socket) do
        socket = assign(socket, assigns)
        {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, reload(&1)})
        {:ok, socket}
      end

      defp reload(socket), do: assign(socket, :rows, socket.assigns.context)
    end
    """

    assert [{:handle_event, 4}] = unguarded_callbacks(planted)
  end

  # The `handle_event` and `update` clauses that act on the context —
  # directly, or through a local helper that does — anywhere outside a
  # `CyfrWeb.ContextGuard.guard/2` call.
  defp unguarded_callbacks(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    defs = definitions(ast)

    helpers =
      Enum.reduce(defs, %{}, fn
        {:defp, name, body, _line}, acc -> Map.update(acc, name, [body], &[body | &1])
        _def, acc -> acc
      end)

    tainted = taint(helpers, MapSet.new())

    for {:def, name, body, line} <- defs,
        name in [:handle_event, :update],
        acts?(outside_guard(body), tainted),
        do: {name, line}
  end

  defp definitions(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        {kind, meta, [{:when, _, [{name, _, _} | _]} | body]} = node, acc
        when kind in [:def, :defp] ->
          {node, [{kind, name, body, meta[:line]} | acc]}

        {kind, meta, [{name, _, _} | body]} = node, acc
        when kind in [:def, :defp] and is_atom(name) ->
          {node, [{kind, name, body, meta[:line]} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(acc)
  end

  defp taint(helpers, tainted) do
    next =
      for {name, bodies} <- helpers,
          Enum.any?(bodies, &acts?(&1, tainted)),
          into: MapSet.new(),
          do: name

    if MapSet.equal?(next, tainted), do: tainted, else: taint(helpers, next)
  end

  defp acts?(body, tainted) do
    {_, found} =
      Macro.prewalk(body, false, fn
        {{:., _, [_, field]}, _, _} = node, acc ->
          {node, acc or field in @context_markers}

        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, acc or name in @context_markers or MapSet.member?(tainted, name)}

        {name, _, scope} = node, acc when is_atom(name) and is_atom(scope) ->
          {node, acc or name == :ctx}

        node, acc when is_atom(node) ->
          {node, acc or node in @context_markers}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # The body with every `CyfrWeb.ContextGuard.guard/2` call cut out: what
  # is left runs whether or not the context stands.
  defp outside_guard(body) do
    Macro.prewalk(body, fn
      {{:., _, [{:__aliases__, _, [:CyfrWeb, :ContextGuard]}, :guard]}, _, _} -> :guarded
      node -> node
    end)
  end
end
