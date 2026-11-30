# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ComponentDetailLive do
  @moduledoc """
  One entry of the Compendium: what it is, its functions and a run of one,
  its grants, its README and its dependencies, and for a reagent its
  permissions.

  The functions are the reagent's exports as `entry.inspect` answers them
  (`Prima.JsonForm`'s functions document, each with its schema): each
  canonical name with its docs, parameters and result. A function with a
  JSON form can be run from the page; one without is listed and callable
  only by another reagent.

  The run form names one function and its arguments, a JSON object keyed
  by parameter name, read strictly where the text first enters CYFR
  (`Prima.Json.decode_strict!/1`): a member repeated anywhere is refused
  with its path and nothing runs. The call is `execution.run(reference,
  function, args)`, and its result is the reagent's own, shown whatever
  its case.

  The permissions are the actions the reagent's manifest says it asks
  about before doing them (`asks`, read from the registry row's manifest,
  `Prima.Manifest.Asks`), worded as the developer's claim, each with the
  person's answers that stand for it (`question.answers`). Only a reagent
  asks, so a tincture's page has none; the panel is absent too when the
  reagent declares no action and keeps no answer. A person sets one
  before any question has asked (`question.set`), for anyone who starts
  it or for a caller its questions have had, changes it by setting it
  again, and removes it (`question.forget`). An allow given under a title
  the reagent has since reworded is marked: it no longer covers the
  action, which asks again. An answer for an action the reagent no longer
  declares is listed apart, to be removed. Allowing an action always, for
  anyone, needs a fresh confirmation: the page asks for it through its
  system layer (`PrismWeb.SystemLayer.call/5`) and sets the answer again,
  once, when it is confirmed.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Prima.Manifest.Asks
  alias PrismWeb.SystemLayer
  alias PrismWeb.SystemLayer.Question

  require Logger

  # How long a permission set "for an hour" lasts.
  @hour_s 3600

  @impl true
  def mount(%{"ref" => ref}, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.components(actor))
    end

    {:ok,
     socket
     |> assign(:page_title, "Entry: #{ref}")
     |> assign(:ref, ref)
     |> assign(:kind, kind(ref))
     |> assign(:component, nil)
     |> assign(:readme, nil)
     |> assign(:function, nil)
     |> assign(:args, "")
     |> assign(:run, nil)
     |> assign(:run_error, nil)
     |> assign(:running, false)
     |> assign(:run_for, nil)
     |> assign(:permissions, nil)
     |> assign(:permission_error, nil)
     |> assign(:loading, true)}
  end

  # `entry.inspect` answers string keys
  # (`Compendium.Component.inspect_component/2`), its README and its
  # functions among them. The page follows a patch to another entry: its
  # reference, and a run form free of the run the last one started
  # (`left/2`).
  @impl true
  def handle_params(%{"ref" => ref}, _uri, socket) do
    socket = left(socket, ref)

    component =
      case call_tool(socket, "entry/inspect", %{
             "reference" => ref,
             "include_readme" => true
           }) do
        {:ok, comp} ->
          comp

        other ->
          Logger.warning("[ComponentDetailLive] entry/inspect failed: #{inspect(other)}")
          nil
      end

    readme = extract_readme(component)

    {:noreply,
     socket
     |> assign(:component, component)
     |> assign(:readme, readme)
     |> assign(:loading, false)
     |> load_permissions()}
  end

  # A run is shown only on the page of the entry it was started for
  # (`run_for`): a patch to another entry lets go of the run here, and its
  # result is on Executions alone, even if the page comes back to that
  # entry while it still goes. The run itself goes on to its end.
  defp left(%{assigns: %{ref: ref}} = socket, ref), do: socket

  defp left(socket, ref),
    do:
      assign(socket,
        ref: ref,
        kind: kind(ref),
        page_title: "Entry: #{ref}",
        function: nil,
        args: "",
        run: nil,
        run_error: nil,
        running: false,
        run_for: nil,
        permission_error: nil
      )

  # The entry's kind, the letter its reference begins with: `r` for a
  # reagent, `t` for a tincture; nil for a reference that does not read,
  # which the Compendium does not hold either.
  defp kind(ref) do
    case Prima.ComponentRef.parse(ref) do
      {:ok, %{kind: kind}} -> kind
      {:error, _unread} -> nil
    end
  end

  # A reagent's declared actions and the person's answers that stand for
  # them; nothing for a tincture, which never asks, or for a reagent that
  # declares none and keeps none. Sanctum keys the answers by publisher
  # and name, the kind being a reagent's.
  defp load_permissions(%{assigns: %{kind: "r", component: %{} = component}} = socket) do
    with {:ok, %{namespace: publisher, name: name}} <-
           Prima.ComponentRef.parse(socket.assigns.ref),
         {:ok, manifest} <- Prima.Manifest.decode_strict(component["manifest"]),
         {:ok, %{answers: answers, callers: callers}} <-
           call_tool(socket, "question/answers", %{"publisher" => publisher, "name" => name}) do
      declared = Asks.from_manifest(manifest)

      permissions =
        if declared == [] and answers == [],
          do: nil,
          else: %{
            publisher: publisher,
            name: name,
            declared: declared,
            answers: answers,
            callers: Enum.reject(callers, &(&1 == Prima.Question.Caller.encode(:unknown)))
          }

      assign(socket, :permissions, permissions)
    else
      _unread -> assign(socket, :permissions, nil)
    end
  end

  defp load_permissions(socket), do: assign(socket, :permissions, nil)

  defp extract_readme(nil), do: nil

  defp extract_readme(comp) do
    case comp["readme"] do
      r when is_binary(r) and r != "" -> r
      _ -> nil
    end
  end

  # The functions `entry.inspect` lists, in its order; none for a
  # tincture or an entry that could not be read.
  defp listed(%{"functions" => functions}) when is_list(functions), do: functions
  defp listed(_component), do: []

  # The functions a JSON caller can run: those with a JSON form.
  defp runnable(component), do: Enum.filter(listed(component), &(&1["json"] == true))

  # The run form names a function and its arguments, a JSON object keyed
  # by parameter name; an empty box runs the function with none. The
  # arguments are read strictly, as text first entering CYFR: text that is
  # not JSON, a member repeated in any object, or anything but an object
  # is told here and runs nothing. A run that completes shows its result
  # on the page, whatever the result says; the run is also on Executions.
  #
  # The run is made off the page's event and run to its end (`run/2`): a
  # run may wait on its person, and the card it waits on is drawn by this
  # page's own system layer, which a page blocked in its event could not
  # draw. A press while a run is going starts nothing.
  @impl true
  def handle_event("execute", _params, %{assigns: %{running: true}} = socket),
    do: {:noreply, socket}

  def handle_event("execute", %{"function" => function, "args" => args}, socket) do
    socket = assign(socket, function: function, args: args)

    case call(function, args) do
      {:ok, call} ->
        {:noreply, run(socket, Map.put(call, "reference", socket.assigns.ref))}

      {:error, sentence} ->
        {:noreply, socket |> assign(:run, nil) |> assign(:run_error, sentence)}
    end
  end

  # A permission set from the page: for anyone or a caller its questions
  # have had, allowed or denied, always or for an hour, under the words
  # the page showed for the action (`declaration_digest`), which the
  # operation stores only while an installed version declares them.
  def handle_event(
        "set_permission",
        %{
          "action_name" => action,
          "declaration_digest" => digest,
          "effect" => effect,
          "caller" => caller,
          "lasts" => lasts
        },
        socket
      )
      when effect in ["allow", "deny"] and lasts in ["always", "hour"] do
    case socket.assigns.permissions do
      %{publisher: publisher, name: name} ->
        until =
          if lasts == "hour",
            do:
              DateTime.utc_now()
              |> DateTime.add(@hour_s, :second)
              |> DateTime.truncate(:second)
              |> DateTime.to_iso8601()

        set_permission(socket, %{
          "publisher" => publisher,
          "name" => name,
          "action_name" => action,
          "declaration_digest" => digest,
          "standing" => %{"effect" => effect, "until" => until, "caller" => caller}
        })

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("forget_permission", %{"id" => id}, socket) do
    case call_tool(socket, "question/forget", %{"id" => id}) do
      {:ok, _forgotten} ->
        {:noreply, socket |> assign(:permission_error, nil) |> load_permissions()}

      {:error, reason} ->
        {:noreply, assign(socket, :permission_error, error_message(reason))}
    end
  end

  def handle_event("open_report", _params, socket) do
    PrismWeb.ReportComponent.open("report", socket.assigns.ref)
    {:noreply, socket}
  end

  # Allowing an action always for anyone waits for a fresh confirmation,
  # and is set again from `system_layer_repeat/4` once confirmed.
  defp set_permission(socket, args) do
    case SystemLayer.call(socket, {:question_set, args["action_name"]}, "question/set", args) do
      {:ok, _set, socket} ->
        {:noreply, socket |> assign(:permission_error, nil) |> load_permissions()}

      {:asked, socket} ->
        {:noreply, assign(socket, :permission_error, nil)}

      {:error, reason, socket} ->
        {:noreply, assign(socket, :permission_error, error_message(reason))}
    end
  end

  # A permission this page asked for was confirmed: set again, once.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:question_set, _action}, _tool, args, socket),
    do: set_permission(socket, args)

  # A question's card answered on any of the person's screens, or closed
  # on this page, may have left a permission: the list is read again. A
  # standing answer set or removed on another screen announces nothing,
  # so the list shows it on the page's next read.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_report("question-" <> _ref, _outcome, socket),
    do: {:noreply, load_permissions(socket)}

  def system_layer_report(_id, _outcome, _socket), do: :pass

  # A run's answer reaches the page only while the page still holds that
  # run: a page moved to another entry since (`left/2`) drops it.
  @impl true
  def handle_async(:run, {:ok, {tag, run_for, result}}, %{assigns: %{run_for: run_for}} = socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        assign(socket, running: false, run_for: nil),
        tag,
        &{:noreply, ran(&1, result)}
      )

  def handle_async(:run, {:ok, _let_go}, socket), do: {:noreply, socket}

  # Only the node's shutdown stops a run (`run_to_end/1`).
  def handle_async(:run, {:exit, _reason}, socket), do: {:noreply, socket}

  # The run, off the event and run to its end: the task is the run's
  # waiter (`Opus.Dispatch`), and it ignores the page's exit, so a run
  # goes on to its end when its page closes or is left, and its result is
  # on Executions.
  defp run(socket, args) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    run_for = make_ref()

    socket
    |> assign(running: true, run_for: run_for, run: nil, run_error: nil)
    |> start_async(
      :run,
      fn -> {tag, run_for, run_to_end(fn -> call_tool(ctx, "execution/run", args) end)} end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp ran(socket, {:ok, %{execution_id: _id} = run}),
    do: socket |> assign(:run, run) |> assign(:run_error, nil)

  defp ran(socket, {:error, reason}),
    do:
      socket
      |> assign(:run, nil)
      |> assign(:run_error, "The run failed: #{error_message(reason)}")

  # The registry changed: the entry is read again, and with it its
  # permissions, since a removal takes the person's answers for it and a
  # new version may declare other actions.
  @impl true
  def handle_info(%Cyfr.Bus.Components{}, socket) do
    ref = socket.assigns.ref

    component =
      case call_tool(socket, "entry/inspect", %{"reference" => ref}) do
        {:ok, comp} -> comp
        _ -> socket.assigns.component
      end

    {:noreply, socket |> assign(:component, component) |> load_permissions()}
  end

  def handle_info({:report_component, :submitted}, socket) do
    {:noreply, put_flash(socket, :info, "Report submitted. Thanks.")}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The call the form names: its function and its arguments read
  # strictly (`Prima.Json.decode_strict!/1`), then held to the call
  # document's grammar (`Prima.Call.new/2`).
  defp call(function, text) do
    with {:ok, args} <- args(text) do
      case Prima.Call.new(function, args) do
        {:ok, call} -> {:ok, call}
        {:error, :function} -> {:error, "Choose one of the reagent's functions to run."}
      end
    end
  end

  defp args(text) do
    case String.trim(text) do
      "" -> {:ok, %{}}
      text -> strict(text)
    end
  end

  defp strict(text) do
    case Prima.Json.decode_strict!(text) do
      %{} = object ->
        {:ok, object}

      _other ->
        {:error,
         "The arguments must be a JSON object keyed by parameter name, " <>
           "such as {\"city\": \"Lisbon\"}."}
    end
  rescue
    Jason.DecodeError ->
      {:error, "The arguments are not valid JSON."}

    # `Prima.Json` names the repeat and its path: "repeated member at /city".
    error in ArgumentError ->
      {:error, "The arguments have a #{error.message}: write each member once."}
  end

  defp result_json(result), do: Jason.encode!(result, pretty: true)

  # The grants are an entry's, whatever version the page shows.
  defp name_ref(ref) do
    case Prima.ComponentRef.to_name_ref(ref) do
      {:ok, name_ref} -> name_ref
      _unparsed -> ref
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex items-start justify-between gap-4">
        <div>
          <a
            href={PrismWeb.Focus.path(@athanor_route, "/compendium")}
            class="text-sm text-gray-500 hover:text-gray-300"
          >
            &larr; Back to the Compendium
          </a>
          <h2 class="text-lg font-semibold text-white mt-1">{@ref}</h2>
          <p :if={@kind == "r"} class="mt-1 text-sm text-gray-400" data-glossary="reagent">
            {Prima.Glossary.sentence(:reagent)}
          </p>
          <p :if={@kind == "t"} class="mt-1 text-sm text-gray-400" data-glossary="tincture">
            {Prima.Glossary.sentence(:tincture)}
          </p>
          <p class="text-sm text-gray-500" data-glossary="reference">
            {Prima.Glossary.sentence(:reference)}
          </p>
        </div>
        <button
          :if={!@loading && @component}
          phx-click="open_report"
          class="shrink-0 px-3 py-1.5 text-xs rounded border border-gray-700 bg-gray-800 text-gray-300 hover:bg-red-900/40 hover:text-red-200 hover:border-red-800"
          title="Report this entry to the registry's moderators"
        >
          Report
        </button>
      </div>

      <div :if={@loading} class="text-center text-gray-500 py-12">Loading...</div>

      <div :if={!@loading && @component} class="space-y-6">
        <!-- Metadata -->
        <.card>
          <dl class="grid grid-cols-2 md:grid-cols-4 gap-4">
            <div>
              <dt class="text-xs text-gray-500 uppercase">Name</dt>
              <dd class="text-sm text-white mt-1">
                {@component["name"] || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Version</dt>
              <dd class="text-sm text-white mt-1">
                {@component["version"] || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Category</dt>
              <dd class="text-sm text-white mt-1">
                {@component["category"] || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 uppercase">Language</dt>
              <dd class="text-sm text-white mt-1">
                {@component["language"] || "-"}
              </dd>
            </div>
          </dl>
        </.card>

        <!-- Description -->
        <.card :if={@component["description"]}>
          <h3 class="text-sm font-medium text-gray-400 mb-2">Description</h3>
          <p class="text-sm text-gray-300">
            {@component["description"]}
          </p>
        </.card>

        <!-- Functions -->
        <.card :if={listed(@component) != []}>
          <.functions functions={listed(@component)} />
        </.card>

        <!-- Run -->
        <.card :if={runnable(@component) != []}>
          <h3 class="text-sm font-medium text-gray-400 mb-3">Run</h3>
          <form id="run-form" phx-submit="execute" class="space-y-3">
            <label class="block text-sm text-gray-300">
              Function
              <select
                name="function"
                class="mt-1 block w-full rounded-lg bg-gray-800 border border-gray-700 px-3 py-2 font-mono text-sm text-white"
              >
                <option
                  :for={function <- runnable(@component)}
                  value={function["name"]}
                  selected={function["name"] == @function}
                >
                  {function["name"]}
                </option>
              </select>
            </label>
            <textarea
              name="args"
              rows="4"
              placeholder="Arguments as a JSON object keyed by parameter name (optional), such as {&quot;city&quot;: &quot;Lisbon&quot;}"
              class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 font-mono text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
            >{@args}</textarea>
            <.button type="submit" disabled={@running}>
              {if @running, do: "Running…", else: "Run"}
            </.button>
          </form>
          <p :if={@running} id="run-going" role="status" class="mt-3 text-sm text-gray-300">
            The run is going. A question it asks you appears in front of this page.
          </p>
          <p :if={@run_error} id="run-error" class="mt-3 text-sm text-red-300">{@run_error}</p>
          <div :if={@run} id="run-result" class="mt-4 space-y-2">
            <p class="text-sm text-gray-300">
              {String.capitalize(to_string(@run[:status]))}
              <span :if={@run[:duration_ms]} class="text-gray-500">in {@run[:duration_ms]} ms</span>
              ·
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/executions")}
                class="text-blue-400 hover:underline"
              >run {@run.execution_id}</.link>
            </p>
            <pre class="max-h-96 overflow-auto rounded bg-gray-950 p-3 text-xs text-gray-200 whitespace-pre-wrap">{result_json(@run[:result])}</pre>
          </div>
        </.card>

        <!-- Grants -->
        <.card>
          <.live_component
            module={PrismWeb.GrantsComponent}
            id="grants"
            ref={name_ref(@ref)}
            context={@context}
          />
        </.card>

        <!-- Permissions -->
        <.card :if={@permissions}>
          <.permissions permissions={@permissions} error={@permission_error} />
        </.card>

        <!-- README -->
        <.card :if={@readme}>
          <h3 class="text-sm font-medium text-gray-400 mb-2">README</h3>
          <div class="prose prose-invert prose-sm max-w-none">
            <pre class="text-xs text-gray-300 whitespace-pre-wrap">{@readme}</pre>
          </div>
        </.card>

        <!-- Dependencies -->
        <.card :if={@component["dependencies"]}>
          <h3 class="text-sm font-medium text-gray-400 mb-2">Dependencies</h3>
          <.dependencies nodes={@component["dependencies"]} />
        </.card>
      </div>

      <div :if={!@loading && !@component}>
        <.empty_state message="Entry not found" />
      </div>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />

      <!-- Report modal — the shared component owns taxonomy, validation and submit -->
      <.live_component
        module={PrismWeb.ReportComponent}
        id="report"
        context={@context}
        athanor_route={@athanor_route}
      />
    </div>
    """
  end

  attr :permissions, :map, required: true
  attr :error, :string, default: nil

  # Each declared action with the person's answers for it and a way to set
  # one; then the answers for actions it no longer declares.
  defp permissions(assigns) do
    names = MapSet.new(assigns.permissions.declared, & &1.name)

    assigns =
      assign(assigns,
        retired: Enum.reject(assigns.permissions.answers, &MapSet.member?(names, &1.action))
      )

    ~H"""
    <section id="permissions" phx-hook="LocalTimes" class="space-y-4" data-test="permissions">
      <div>
        <h3 class="text-sm font-medium text-gray-400">Permissions</h3>
        <p class="mt-1 text-sm text-gray-400">
          The developer says {@permissions.name} asks you before each of these. An answer
          that lasts is kept here, where you can change or remove it.
        </p>
      </div>

      <p :if={@error} role="alert" class="text-sm text-red-300" data-test="permission-error">
        {@error}
      </p>

      <div
        :for={action <- @permissions.declared}
        class="space-y-2 rounded border border-gray-800 p-3"
        data-test="permission"
        data-action={action.name}
      >
        <p class="text-sm text-white">{@permissions.name} wants to {action.title}</p>
        <.answers
          answers={for a <- @permissions.answers, a.action == action.name, do: a}
          declared={action}
        />
        <form
          phx-submit="set_permission"
          class="flex flex-wrap items-center gap-2 text-sm"
          data-test="permission-set"
        >
          <input type="hidden" name="action_name" value={action.name} />
          <input type="hidden" name="declaration_digest" value={Asks.digest(action)} />
          <select name="effect" class="rounded bg-gray-800 px-2 py-1 text-white">
            <option value="allow">Allow</option>
            <option value="deny">Deny</option>
          </select>
          <select name="caller" class="rounded bg-gray-800 px-2 py-1 text-white">
            <option value="any">when anyone starts it</option>
            <option :for={caller <- @permissions.callers} value={caller}>
              {when_words(caller)}
            </option>
          </select>
          <select name="lasts" class="rounded bg-gray-800 px-2 py-1 text-white">
            <option value="always">always</option>
            <option value="hour">for an hour</option>
          </select>
          <.button type="submit">Set</.button>
        </form>
      </div>

      <div :if={@retired != []} class="space-y-2" data-test="permissions-retired">
        <p class="text-sm text-gray-400">
          {@permissions.name} no longer asks about these, so these answers cover nothing.
        </p>
        <.answers answers={@retired} declared={nil} named />
      </div>
    </section>
    """
  end

  attr :answers, :list, required: true
  attr :declared, :any, default: nil
  attr :named, :boolean, default: false

  defp answers(assigns) do
    ~H"""
    <p :if={@answers == []} class="text-xs text-gray-500" data-test="permission-none">
      No answer is kept. It asks you each time.
    </p>
    <ul :if={@answers != []} class="space-y-1">
      <li
        :for={answer <- @answers}
        class="flex flex-wrap items-center gap-2 text-sm text-gray-300"
        data-test="permission-answer"
        data-id={answer.id}
        data-caller={answer.caller}
        data-effect={answer.effect}
        data-action={answer.action}
      >
        <span :if={@named} class="font-mono text-xs text-gray-400" data-test="permission-action">
          {answer.action}:
        </span>
        <span><.answer_words answer={answer} /></span>
        <span
          :if={reworded?(answer, @declared)}
          class="text-xs text-amber-300"
          data-test="permission-reworded"
        >
          The action was reworded since, so it asks again.
        </span>
        <button
          type="button"
          phx-click="forget_permission"
          phx-value-id={answer.id}
          data-test="permission-forget"
          class="text-xs text-blue-300 underline underline-offset-2 hover:text-blue-200"
        >
          Remove
        </button>
      </li>
    </ul>
    """
  end

  # A standing answer as the person reads it: "Never allowed" only for a
  # denial that lasts always, as the card's "Never" is; a time it
  # lasts until is shown in the person's own time zone (`time[data-local]`,
  # which the section's hook rewrites), and reads in UTC until it is.
  attr :answer, :map, required: true

  defp answer_words(%{answer: %{effect: "deny", until: nil}} = assigns) do
    ~H"Never allowed {when_words(@answer.caller)}"
  end

  defp answer_words(assigns) do
    until = assigns.answer.until

    assigns =
      assign(assigns,
        verb: if(assigns.answer.effect == "allow", do: "Allowed", else: "Denied"),
        until: until && DateTime.to_iso8601(until),
        utc: until && Calendar.strftime(until, "%Y-%m-%d %H:%M UTC")
      )

    ~H"""
    {@verb} {when_words(@answer.caller)}, {if @until, do: "until", else: "always"}
    <time :if={@until} datetime={@until} data-local data-test="permission-until">{@utc}</time>
    """
  end

  # Who an answer is for, as a clause: "when you start it", "when the
  # assistant Aqua starts it".
  defp when_words("person"), do: "when you start it"
  defp when_words(caller), do: "when #{Question.caller_words(caller)} starts it"

  # An allow given under a title the action no longer has: it covers
  # nothing, and the reagent asks again. A deny stays whatever the title.
  defp reworded?(%{effect: "allow", declaration_digest: digest}, %{} = declared),
    do: digest != Asks.digest(declared)

  defp reworded?(_answer, _declared), do: false

  attr :functions, :list, required: true

  # Each function as WIT writes its signature, with its docs; one without
  # a JSON form says who can call it, and one with shows its arguments'
  # schema.
  defp functions(assigns) do
    ~H"""
    <section id="functions" class="space-y-3" data-test="functions">
      <h3 class="text-sm font-medium text-gray-400">Functions</h3>
      <div
        :for={function <- @functions}
        class="space-y-1 rounded border border-gray-800 p-3"
        data-test="function"
        data-name={function["name"]}
      >
        <p class="font-mono text-sm text-white break-all">{signature(function)}</p>
        <p :if={function["docs"] not in [nil, ""]} class="text-sm text-gray-300 whitespace-pre-wrap">
          {function["docs"]}
        </p>
        <p :if={function["json"] != true} class="text-xs text-gray-500" data-test="function-no-json">
          It has no JSON form, so only another reagent can call it.
        </p>
        <details :if={is_map(function["schema"])} class="text-xs text-gray-400">
          <summary class="cursor-pointer">Its arguments as JSON</summary>
          <pre class="mt-2 max-h-64 overflow-auto rounded bg-gray-950 p-2 text-gray-300 whitespace-pre-wrap">{result_json(function["schema"]["args"])}</pre>
        </details>
      </div>
    </section>
    """
  end

  # `name(param: type, …) -> result`, the result left out when there is
  # none (`Prima.JsonForm`'s functions document).
  defp signature(function) do
    params =
      Enum.map_join(function["params"] || [], ", ", &"#{&1["name"]}: #{type_text(&1["type"])}")

    case function["result"] do
      nil -> "#{function["name"]}(#{params})"
      result -> "#{function["name"]}(#{params}) -> #{type_text(result)}"
    end
  end

  # A type in the functions document's notation as WIT spells it: a
  # primitive by its name, a named type (record, variant, enum, flags,
  # resource) by its name, the rest by their constructor.
  defp type_text(type) when is_binary(type), do: type
  defp type_text(nil), do: "_"
  defp type_text(%{"list" => inner}), do: "list<#{type_text(inner)}>"
  defp type_text(%{"option" => inner}), do: "option<#{type_text(inner)}>"
  defp type_text(%{"tuple" => types}), do: "tuple<#{Enum.map_join(types, ", ", &type_text/1)}>"

  defp type_text(%{"result" => %{"ok" => nil, "err" => nil}}), do: "result"

  defp type_text(%{"result" => %{"ok" => ok, "err" => err}}),
    do: "result<#{type_text(ok)}, #{type_text(err)}>"

  defp type_text(%{"own" => name}), do: "own<#{name}>"
  defp type_text(%{"borrow" => name}), do: "borrow<#{name}>"
  defp type_text(%{"resource" => name}), do: name
  defp type_text(%{"stream" => nil}), do: "stream"
  defp type_text(%{"stream" => inner}), do: "stream<#{type_text(inner)}>"
  defp type_text(%{"future" => nil}), do: "future"
  defp type_text(%{"future" => inner}), do: "future<#{type_text(inner)}>"

  defp type_text(%{} = named) when map_size(named) == 1,
    do: named |> Map.values() |> hd() |> name()

  defp name(%{"name" => name}), do: name

  # The inspection's dependencies are a tree of nodes
  # (`Compendium.DependencyResolver.resolve_tree/3`): each names its ref,
  # whether it is optional, whether it closes a cycle, and its children.
  attr :nodes, :list, required: true

  defp dependencies(assigns) do
    ~H"""
    <ul class="space-y-1">
      <li :for={node <- @nodes} class="text-sm text-gray-300">
        <span class="font-mono">{node.dependency_ref}</span>
        <span :if={node.optional} class="text-xs text-gray-500">optional</span>
        <span :if={node.cycle} class="text-xs text-gray-500">cycle</span>
        <div :if={node.children != []} class="ml-4 mt-1">
          <.dependencies nodes={node.children} />
        </div>
      </li>
    </ul>
    """
  end
end
