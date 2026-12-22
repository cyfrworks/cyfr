# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.EntryLive do
  @moduledoc """
  One entry of the Compendium: what it is, its functions and a run of one,
  its README and its dependencies, and for a reagent its permissions.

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

  The permissions are the person's answers that stand for the reagent's
  lines (`question.answers`), each naming its line
  (`Prima.Question.Line`'s text). An `ask` line is an action the
  reagent's manifest says it asks about before doing it (`asks`, read
  from the registry row's manifest, `Prima.Manifest.Asks`), worded as the
  developer's claim, each with its answers. A host line (`http`,
  `credential`, `storage`, `secret`) is listed by what it reaches, and a
  credential or secret answer by the entry or share it allows; an answer
  is told apart by its line and its entry or share. Every host line the
  manifest admits is listed (`reaches/1`), answered or not, since CYFR
  asks before each. A kept line no declared one covers is apart with the
  answers for actions no longer declared: CYFR refuses it without asking.
  Only a reagent asks, so a tincture's page has none; the panel is absent
  too when the reagent declares no action and no reach and keeps no
  answer. A person sets an `ask` line's
  answer before any question has asked (`question.set`), for anyone who
  starts it or for a caller its questions have had, changes it by setting
  it again, and removes any answer (`question.forget`). An allow given
  under a title the reagent has since reworded is marked: it no longer
  covers the action, which asks again. An answer for an action the
  reagent no longer declares is listed apart, to be removed. Allowing an
  action always, for anyone, needs a fresh confirmation: the page asks
  for it through its system layer (`PrismWeb.SystemLayer.call/5`) and
  sets the answer again, once, when it is confirmed.

  A tincture's page offers Share, which opens the sharing sheet
  (`PrismWeb.SystemLayer.Share`) with that tincture on the page's layer:
  the person's confirm there is the share, and the operation decides
  whether the tincture is theirs to share.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Prima.Manifest.{Asks, Caps, Needs}
  alias Prima.Question.Line
  alias PrismWeb.SystemLayer
  alias PrismWeb.SystemLayer.Question
  alias PrismWeb.SystemLayer.Share

  require Logger

  # How long a permission set "for an hour" lasts.
  @hour_s 3600

  @impl true
  def mount(%{"ref" => ref}, _session, socket) do
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
    end

    {:ok,
     socket
     |> assign(:page_title, "Entry: #{ref}")
     |> assign(:ref, ref)
     |> assign(:kind, kind(ref))
     |> assign(:entry, nil)
     |> assign(:readme, nil)
     |> assign(:function, nil)
     |> assign(:args, "")
     |> assign(:run, nil)
     |> assign(:run_error, nil)
     |> assign(:running, false)
     |> assign(:run_for, nil)
     |> assign(:permissions, nil)
     |> assign(:permissions_refusal, nil)
     |> assign(:permission_error, nil)
     |> assign(:loading, true)}
  end

  # `entry.inspect` answers string keys
  # (`Compendium.Entry.inspect_entry/2`), its README and its
  # functions among them. The page follows a patch to another entry: its
  # reference, and a run form free of the run the last one started
  # (`left/2`).
  @impl true
  def handle_params(%{"ref" => ref}, _uri, socket) do
    {:noreply, socket |> left(ref) |> read_entry(nil)}
  end

  # The entry as the Compendium holds it now, and its permissions: an entry
  # the Compendium no longer holds shows as not found at once, as a reload
  # shows it. A read that fails for another reason, the registry's index
  # unavailable for a moment among them, leaves `kept`: what the page
  # showed when it reads again, nothing on its first read.
  defp read_entry(%{assigns: %{ref: ref}} = socket, kept) do
    entry =
      case call_tool(socket, "entry.inspect", %{
             "reference" => ref,
             "include_readme" => true
           }) do
        {:ok, entry} ->
          entry

        {:error, {:not_found, _entry}} ->
          nil

        other ->
          Logger.warning("[EntryLive] entry.inspect failed: #{inspect(other)}")
          kept
      end

    socket
    |> assign(:entry, entry)
    |> assign(:readme, extract_readme(entry))
    |> assign(:loading, false)
    |> load_permissions()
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
    case Prima.EntryRef.parse(ref) do
      {:ok, %{kind: kind}} -> kind
      {:error, _unread} -> nil
    end
  end

  # A reagent's declared actions and the person's answers that stand for
  # its lines; nothing for a tincture, which never asks, or for a reagent
  # that declares none and keeps none. Sanctum keys the answers by
  # publisher and name, the kind being a reagent's.
  defp load_permissions(%{assigns: %{kind: "r", entry: %{} = entry}} = socket) do
    with {:ok, %{namespace: publisher, name: name}} <-
           Prima.EntryRef.parse(socket.assigns.ref),
         {:ok, manifest} <- Prima.Manifest.decode_strict(entry["manifest"]),
         {:answers, {:ok, %{answers: answers, callers: callers, names: names}}} <-
           {:answers,
            call_tool(socket, "question.answers", %{"publisher" => publisher, "name" => name})} do
      declared = Asks.from_manifest(manifest)
      reaches = reaches(manifest)

      permissions =
        if declared == [] and reaches == [] and answers == [],
          do: nil,
          else: %{
            publisher: publisher,
            name: name,
            declared: declared,
            reaches: reaches,
            answers: answers,
            callers: Enum.reject(callers, &(&1 == Prima.Question.Caller.encode(:unknown))),
            names: names,
            entries: entry_names(socket, answers)
          }

      socket |> assign(:permissions, permissions) |> assign(:permissions_refusal, nil)
    else
      # The answers could not be read: said as that, never as a reagent
      # that declares nothing and keeps nothing.
      {:answers, {:error, reason}} ->
        socket
        |> assign(:permissions, nil)
        |> assign(:permissions_refusal, error_message(reason))

      _unread ->
        socket |> assign(:permissions, nil) |> assign(:permissions_refusal, nil)
    end
  end

  defp load_permissions(socket),
    do: socket |> assign(:permissions, nil) |> assign(:permissions_refusal, nil)

  # The host lines a reagent's calls can raise by its manifest, in the order
  # the page lists them: each host its egress names, each host a credential
  # is attached at (`Opus.Host.AttachedFetch`), each it reads itself, as a
  # sign-in's token or a secret (`Opus.Host`), and each storage act on each
  # path, which the registry held to the storage's own as it took the
  # manifest. A host is in lower case, as a call's line names it.
  defp reaches(manifest) do
    caps = Caps.from_manifest(manifest, fn _held -> true end) || Caps.empty()

    needs =
      for need <- Needs.from_manifest(manifest) || [],
          need.kind in Needs.binding_kinds(),
          do: need

    lines =
      for(host <- caps.egress.domains, do: {:http, String.downcase(host)}) ++
        for(
          %{attach: %{}} = need <- needs,
          host <- need.hosts,
          do: {:credential, {need.name, String.downcase(host)}}
        ) ++
        for(need <- needs, is_nil(need.attach) or need.disclose, do: handed(need)) ++
        for(
          path <- caps.storage.paths,
          act <- caps.storage.actions,
          do: {:storage, {String.downcase(act), path}}
        )

    for line <- lines, Line.line?(line), uniq: true, do: Line.encode(line)
  end

  # What a need the reagent reads itself asks: a sign-in's token by its
  # provider, any other by its secret.
  defp handed(%{kind: "oauth"} = need), do: {:credential, {need.name, need.qualifier}}
  defp handed(need), do: {:secret, need.name}

  # The names of the own entries and shares the answers allow, by id, read
  # only when an answer names one: an own entry by its name, a share by
  # its owner, as the question's card names them. An id whose name cannot
  # be read is shown as itself (`entry_words/2`).
  defp entry_names(socket, answers) do
    own = if Enum.any?(answers, &is_binary(&1[:vault_entry_id])), do: own_names(socket), else: %{}
    shared = if Enum.any?(answers, &is_binary(&1[:share_id])), do: shared_names(socket), else: %{}
    Map.merge(own, shared)
  end

  defp own_names(socket) do
    case call_tool(socket, "vault.list", %{}) do
      {:ok, %{entries: entries}} -> Map.new(entries, &{&1.id, &1.name})
      _unread -> %{}
    end
  end

  defp shared_names(socket) do
    case call_tool(socket, "share.offered", %{}) do
      {:ok, %{shares: shares}} -> Map.new(shares, &{&1.id, "Shared by " <> &1.owner})
      _unread -> %{}
    end
  end

  defp extract_readme(nil), do: nil

  defp extract_readme(entry) do
    case entry["readme"] do
      r when is_binary(r) and r != "" -> r
      _ -> nil
    end
  end

  # The functions `entry.inspect` lists, in its order; none for a
  # tincture or an entry that could not be read.
  defp listed(%{"functions" => functions}) when is_list(functions), do: functions
  defp listed(_entry), do: []

  # The functions a JSON caller can run: those with a JSON form.
  defp runnable(entry), do: Enum.filter(listed(entry), &(&1["json"] == true))

  # The function the run form stands at: the one chosen, else the first.
  defp composed(entry, name) do
    runnable = runnable(entry)
    Enum.find(runnable, hd(runnable), &(&1["name"] == name))
  end

  # What the arguments' box says while it is empty: the function's own
  # parameters, those a call must give apart from those it may leave out.
  defp arguments_hint(function) do
    required = function["schema"]["args"]["required"]
    names = Enum.map(function["params"], & &1["name"])
    {required, optional} = Enum.split_with(names, &(&1 in required))

    parts =
      for {word, [_ | _] = names} <- [{"Required", required}, {"Optional", optional}],
          do: "#{word}: #{Enum.join(names, ", ")}."

    if parts == [],
      do: "This function takes no arguments.",
      else: Enum.join(["Arguments as a JSON object keyed by name." | parts], " ")
  end

  # The run form names a function and its arguments, a JSON object keyed
  # by parameter name; an empty box runs the function with none. The
  # arguments are read strictly, as text first entering CYFR
  # (`PrismWeb.Ops.read_call/2`): text that is not JSON, a member repeated
  # in any object, or anything but an object is told here and runs nothing. A run that completes shows its result
  # on the page, whatever the result says; the run is also on Executions.
  #
  # The run is made off the page's event and run to its end (`run/2`): a
  # run may wait on its person, and the card it waits on is drawn by this
  # page's own system layer, which a page blocked in its event could not
  # draw. A press while a run is going starts nothing.
  @impl true
  def handle_event("execute", _params, %{assigns: %{running: true}} = socket),
    do: {:noreply, socket}

  def handle_event("compose", %{"function" => function, "args" => args}, socket),
    do: {:noreply, assign(socket, function: function, args: args)}

  def handle_event("execute", %{"function" => function, "args" => args}, socket) do
    socket = assign(socket, function: function, args: args)

    case read_call(function, args) do
      {:ok, call} ->
        {:noreply, run(socket, Map.put(call, "reference", socket.assigns.ref))}

      {:error, sentence} ->
        {:noreply, socket |> assign(:run, nil) |> assign(:run_error, sentence)}
    end
  end

  # A permission set from the page for a declared action's `ask` line: for
  # anyone or a caller its questions have had, allowed or denied, always
  # or for an hour, under the words the page showed for the action
  # (`declaration_digest`), which the operation stores only while an
  # installed version declares them.
  def handle_event(
        "set_permission",
        %{
          "line" => line,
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
          "line" => line,
          "declaration_digest" => digest,
          "standing" => %{"effect" => effect, "until" => until, "caller" => caller}
        })

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("forget_permission", %{"id" => id}, socket) do
    case call_tool(socket, "question.forget", %{"id" => id}) do
      {:ok, _forgotten} ->
        {:noreply, socket |> assign(:permission_error, nil) |> load_permissions()}

      {:error, reason} ->
        {:noreply, assign(socket, :permission_error, error_message(reason))}
    end
  end

  # The sharing sheet, opened with this tincture: a share of the tincture,
  # every version, so the reference drops the page's version.
  def handle_event("share", _params, %{assigns: %{kind: "t", entry: %{}}} = socket) do
    with {:ok, ref} <- Prima.EntryRef.parse(socket.assigns.ref) do
      tincture = %{tincture: Prima.EntryRef.to_name_ref(ref), name: ref.name}
      SystemLayer.show(SystemLayer.layer_id(), Share.prompt(tincture, Share.threads(socket)))
    end

    {:noreply, socket}
  end

  def handle_event("share", _params, socket), do: {:noreply, socket}

  def handle_event("open_report", _params, socket) do
    PrismWeb.ReportComponent.open("report", socket.assigns.ref)
    {:noreply, socket}
  end

  # Allowing an action always for anyone waits for a fresh confirmation,
  # and is set again from `system_layer_repeat/4` once confirmed.
  defp set_permission(socket, args) do
    case SystemLayer.call(socket, {:question_set, args["line"]}, "question.set", args) do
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
  def system_layer_repeat({:question_set, _line}, _tool, args, socket),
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

  # Only the node's shutdown stops a run (`run_to_end/2`).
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
      fn ->
        {tag, run_for, run_to_end(ctx.instance, fn -> call_tool(ctx, "execution.run", args) end)}
      end,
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
  # permissions, since a removal takes the entry and the person's answers
  # for it, and a new version may declare other actions.
  @impl true
  def handle_info(%Cyfr.Bus.Entries{}, socket),
    do: {:noreply, read_entry(socket, socket.assigns.entry)}

  def handle_info({:report_component, :submitted}, socket) do
    {:noreply, put_flash(socket, :info, "Report submitted. Thanks.")}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp result_json(result), do: Jason.encode!(result, pretty: true)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex items-start justify-between gap-4">
        <div>
          <a
            href={PrismWeb.Focus.path(@athanor_route, "/compendium")}
            class="text-note text-text-muted hover:text-text-secondary"
          >
            &larr; Back to the Compendium
          </a>
          <h2 class="text-heading font-semibold text-text-primary mt-1">{@ref}</h2>
          <p :if={@kind == "r"} class="mt-1 text-note text-text-secondary" data-glossary="reagent">
            {Prima.Glossary.sentence(:reagent)}
          </p>
          <p :if={@kind == "t"} class="mt-1 text-note text-text-secondary" data-glossary="tincture">
            {Prima.Glossary.sentence(:tincture)}
          </p>
          <p class="text-note text-text-muted" data-glossary="reference">
            {Prima.Glossary.sentence(:reference)}
          </p>
        </div>
        <div :if={!@loading && @entry} class="flex shrink-0 items-center gap-2">
          <button
            :if={@kind == "t"}
            type="button"
            phx-click="share"
            data-test="entry-share"
            class={button_class("secondary", "sm")}
          >
            Share
          </button>
          <button
            phx-click="open_report"
            class={button_class("danger", "sm")}
            title="Report this entry to the registry's moderators"
          >
            Report
          </button>
        </div>
      </div>

      <div :if={@loading} class="text-center text-text-muted py-12">Loading...</div>

      <div :if={!@loading && @entry} class="space-y-6">
        <!-- Metadata -->
        <.card>
          <dl class="grid grid-cols-2 md:grid-cols-4 gap-4">
            <div>
              <dt class="text-label text-text-muted">Name</dt>
              <dd class="text-note text-text-primary mt-1">
                {@entry["name"] || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-label text-text-muted">Version</dt>
              <dd class="text-note text-text-primary mt-1">
                {@entry["version"] || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-label text-text-muted">Category</dt>
              <dd class="text-note text-text-primary mt-1">
                {@entry["category"] || "-"}
              </dd>
            </div>
            <div>
              <dt class="text-label text-text-muted">Language</dt>
              <dd class="text-note text-text-primary mt-1">
                {@entry["language"] || "-"}
              </dd>
            </div>
          </dl>
        </.card>

        <!-- Description -->
        <.card :if={@entry["description"]}>
          <h3 class="text-note font-medium text-text-secondary mb-2">Description</h3>
          <p class="text-note text-text-secondary">
            {@entry["description"]}
          </p>
        </.card>

        <!-- Functions -->
        <.card :if={listed(@entry) != []}>
          <.functions functions={listed(@entry)} />
        </.card>

        <!-- Run -->
        <.card :if={runnable(@entry) != []}>
          <h3 class="text-note font-medium text-text-secondary mb-3">Run</h3>
          <form id="run-form" phx-change="compose" phx-submit="execute" class="space-y-3">
            <label class="block text-note text-text-secondary">
              Function
              <select
                name="function"
                class={["mt-1 block w-full font-mono", field_class()]}
              >
                <option
                  :for={function <- runnable(@entry)}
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
              phx-debounce="blur"
              aria-label="Arguments"
              placeholder={arguments_hint(composed(@entry, @function))}
              class={["w-full font-mono", field_class()]}
            >{@args}</textarea>
            <.button type="submit" disabled={@running}>
              {if @running, do: "Running…", else: "Run"}
            </.button>
          </form>
          <p :if={@running} id="run-going" role="status" class="mt-3 text-note text-text-secondary">
            The run is going. A question it asks you appears in front of this page.
          </p>
          <p :if={@run_error} id="run-error" class="mt-3 text-note text-status-error">{@run_error}</p>
          <div :if={@run} id="run-result" class="mt-4 space-y-2">
            <p class="text-note text-text-secondary">
              {String.capitalize(to_string(@run[:status]))}
              <span :if={@run[:duration_ms]} class="text-text-muted">in {@run[:duration_ms]} ms</span>
              ·
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/executions?id=#{@run.execution_id}")}
                class="text-text-primary underline hover:text-text-secondary"
              >run {@run.execution_id}</.link>
            </p>
            <pre class="max-h-96 overflow-auto rounded-md bg-surface-base p-3 text-label text-text-primary whitespace-pre-wrap">{result_json(@run[:result])}</pre>
          </div>
        </.card>

        <!-- Permissions -->
        <.card :if={@permissions}>
          <.permissions permissions={@permissions} error={@permission_error} />
        </.card>

        <.card :if={@permissions_refusal}>
          <h3 class="text-note font-medium text-text-secondary mb-2">Permissions</h3>
          <p role="alert" data-test="permissions-refusal" class="text-note text-status-error">
            Your answers for it could not be read: {@permissions_refusal}
          </p>
        </.card>

        <!-- README -->
        <.card :if={@readme}>
          <h3 class="text-note font-medium text-text-secondary mb-2">README</h3>
          <div class="prose max-w-none">
            <pre class="text-label text-text-secondary whitespace-pre-wrap">{@readme}</pre>
          </div>
        </.card>

        <!-- Dependencies -->
        <.card :if={@entry["dependencies"]}>
          <h3 class="text-note font-medium text-text-secondary mb-2">Dependencies</h3>
          <.dependencies nodes={@entry["dependencies"]} />
        </.card>
      </div>

      <div :if={!@loading && !@entry}>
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

  # Each declared action with the person's answers for its `ask` line and
  # a way to set one; then each host line its manifest admits, by what it
  # reaches, with its answers, one kept for a host under a declared pattern
  # after them; then the answers for what it no longer declares.
  defp permissions(assigns) do
    declared = MapSet.new(assigns.permissions.declared, &ask_line/1)
    lines = assigns.permissions.reaches
    by_kind = Enum.group_by(assigns.permissions.answers, &line_kind(&1.line, declared, lines))
    kept = Enum.group_by(Map.get(by_kind, :reach, []), & &1.line)
    under_pattern = Enum.sort(Map.keys(kept) -- lines)

    assigns =
      assign(assigns,
        reaches: for(line <- lines ++ under_pattern, do: {line, Map.get(kept, line, [])}),
        retired: Map.get(by_kind, :retired, [])
      )

    ~H"""
    <section id="permissions" phx-hook="LocalTimes" class="space-y-4" data-test="permissions">
      <div>
        <h3 class="text-note font-medium text-text-secondary">Permissions</h3>
        <p class="mt-1 text-note text-text-secondary">
          An answer that lasts is kept here, where you can remove it.
        </p>
      </div>

      <p :if={@error} role="alert" class="text-note text-status-error" data-test="permission-error">
        <.said_line id="permission-error" line={@error} />
      </p>

      <p
        :if={@permissions.declared != []}
        class="text-note text-text-secondary"
        data-test="permissions-asks"
      >
        The developer says {@permissions.name} asks you before each of these.
      </p>
      <div
        :for={action <- @permissions.declared}
        class="space-y-2 rounded-md border border-border-default p-3"
        data-test="permission"
        data-action={action.name}
      >
        <p class="text-note text-text-primary">{@permissions.name} wants to {action.title}</p>
        <.answers
          answers={for a <- @permissions.answers, a.line == ask_line(action), do: a}
          declared={action}
          entries={@permissions.entries}
          names={@permissions.names}
        />
        <form
          phx-submit="set_permission"
          class="flex flex-wrap items-center gap-2 text-note"
          data-test="permission-set"
        >
          <input type="hidden" name="line" value={ask_line(action)} />
          <input type="hidden" name="declaration_digest" value={Asks.digest(action)} />
          <select
            name="effect"
            class={field_class()}
          >
            <option value="allow">Allow</option>
            <option value="deny">Deny</option>
          </select>
          <select
            name="caller"
            class={field_class()}
          >
            <option value="any">when anyone starts it</option>
            <option :for={caller <- @permissions.callers} value={caller}>
              {when_words(caller, @permissions.names)}
            </option>
          </select>
          <select
            name="lasts"
            class={field_class()}
          >
            <option value="always">always</option>
            <option value="hour">for an hour</option>
          </select>
          <.button type="submit">Set</.button>
        </form>
      </div>

      <p :if={@reaches != []} class="text-note text-text-secondary" data-test="permissions-reaches">
        CYFR asks you before {@permissions.name} does any of these.
      </p>
      <div
        :for={{line, answers} <- @reaches}
        class="space-y-2 rounded-md border border-border-default p-3"
        data-test="permission-line"
        data-line={line}
      >
        <p class="text-note text-text-primary">{@permissions.name} wants to {reach_words(line)}</p>
        <.answers
          answers={answers}
          declared={nil}
          entries={@permissions.entries}
          names={@permissions.names}
        />
      </div>

      <div :if={@retired != []} class="space-y-2" data-test="permissions-retired">
        <p class="text-note text-text-secondary">
          {@permissions.name} no longer asks about these, so these answers cover nothing.
        </p>
        <.answers
          answers={@retired}
          declared={nil}
          entries={@permissions.entries}
          names={@permissions.names}
          named
        />
      </div>
    </section>
    """
  end

  attr :answers, :list, required: true
  attr :declared, :any, default: nil
  attr :entries, :map, required: true
  attr :names, :map, required: true
  attr :named, :boolean, default: false

  defp answers(assigns) do
    ~H"""
    <p :if={@answers == []} class="text-label text-text-muted" data-test="permission-none">
      No answer is kept. It asks you each time.
    </p>
    <ul :if={@answers != []} class="space-y-1">
      <li
        :for={answer <- @answers}
        class="flex flex-wrap items-center gap-2 text-note text-text-secondary"
        data-test="permission-answer"
        data-id={answer.id}
        data-caller={answer.caller}
        data-effect={answer.effect}
        data-line={answer.line}
        data-entry={answer_entry(answer)}
      >
        <span
          :if={@named}
          class="font-mono text-label text-text-secondary"
          data-test="permission-action"
        >
          {retired_words(answer.line)}:
        </span>
        <span><.answer_words answer={answer} names={@names} /></span>
        <span :if={answer_entry(answer)} data-test="permission-entry">
          with {entry_words(answer_entry(answer), @entries)}
        </span>
        <span
          :if={reworded?(answer, @declared)}
          class="text-label text-status-warning"
          data-test="permission-reworded"
        >
          The action was reworded since, so it asks again.
        </span>
        <button
          type="button"
          phx-click="forget_permission"
          phx-value-id={answer.id}
          data-test="permission-forget"
          class="text-label text-text-primary underline underline-offset-2 hover:text-text-secondary"
        >
          Remove
        </button>
      </li>
    </ul>
    """
  end

  # A standing answer as the person reads it: "Never allowed" only for a
  # denial that lasts always, as the card's "Never" is; a time it
  # lasts until is shown in the person's own time zone (`local_time/1`,
  # which the section's hook rewrites).
  attr :answer, :map, required: true
  attr :names, :map, required: true

  defp answer_words(%{answer: %{effect: "deny", until: nil}} = assigns) do
    ~H"Never allowed {when_words(@answer.caller, @names)}"
  end

  defp answer_words(assigns) do
    assigns =
      assign(assigns, :verb, if(assigns.answer.effect == "allow", do: "Allowed", else: "Denied"))

    ~H"""
    {@verb} {when_words(@answer.caller, @names)}, {if @answer.until, do: "until", else: "always"}
    <.local_time at={@answer.until} data-test="permission-until" />
    """
  end

  # Who an answer is for, as a clause: "when you start it", "when the
  # assistant Aqua starts it"; a schedule, webhook or API key by the name
  # the person reads for it, as a question card names it.
  defp when_words("person", _names), do: "when you start it"

  defp when_words(caller, names),
    do: "when #{Question.caller_words(caller, Map.get(names, caller))} starts it"

  # A declared action's line: `ask <name>`.
  defp ask_line(%{name: name}), do: Line.encode({:ask, name})

  # Where an answer is listed: under its declared action, among the host
  # lines by what each reaches, or apart as covering nothing (an action or
  # a host line no longer declared, or a line the page does not read).
  defp line_kind(line, declared, reaches) do
    cond do
      MapSet.member?(declared, line) -> :declared
      Enum.any?(reaches, &covers?(&1, line)) -> :reach
      true -> :retired
    end
  end

  # Whether the declared host line `declared` is `line`, or names its host
  # by a pattern.
  defp covers?(line, line), do: true

  defp covers?(declared, line) do
    case {Line.decode(declared), Line.decode(line)} do
      {{:ok, {:http, pattern}}, {:ok, {:http, host}}} ->
        Prima.Network.domain_allowed?(host, [pattern])

      {{:ok, {:credential, {need, pattern}}}, {:ok, {:credential, {need, host}}}} ->
        Prima.Network.domain_allowed?(host, [pattern])

      _two_lines ->
        false
    end
  end

  # What a host line reaches, as a clause after "wants to".
  defp reach_words(line) do
    case Line.decode(line) do
      {:ok, {:http, "*"}} -> "reach any host"
      {:ok, line} -> Line.wants(line)
    end
  end

  # An answer listed apart names its action, what it reached, or its line
  # when the page does not read it.
  defp retired_words(line) do
    case Line.decode(line) do
      {:ok, {:ask, action}} -> action
      {:ok, _reach} -> reach_words(line)
      {:error, _unread} -> line
    end
  end

  # The own entry or share a credential or secret answer allows, by id.
  defp answer_entry(%{vault_entry_id: id}) when is_binary(id), do: id
  defp answer_entry(%{share_id: id}) when is_binary(id), do: id
  defp answer_entry(_answer), do: nil

  defp entry_words(id, entries), do: Map.get(entries, id, id)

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
      <h3 class="text-note font-medium text-text-secondary">Functions</h3>
      <div
        :for={function <- @functions}
        class="space-y-1 rounded-md border border-border-default p-3"
        data-test="function"
        data-name={function["name"]}
      >
        <p class="font-mono text-note text-text-primary wrap-anywhere">{signature(function)}</p>
        <p
          :if={function["docs"] not in [nil, ""]}
          class="text-note text-text-secondary whitespace-pre-wrap"
          phx-no-format
        >{function["docs"]}</p>
        <p
          :if={function["json"] != true}
          class="text-label text-text-muted"
          data-test="function-no-json"
        >
          It has no JSON form, so only another reagent can call it.
        </p>
        <details :if={is_map(function["schema"])} class="text-label text-text-secondary">
          <summary class="cursor-pointer">Its arguments as JSON</summary>
          <pre class="mt-2 max-h-64 overflow-auto rounded-md bg-surface-base p-2 text-text-secondary whitespace-pre-wrap">{result_json(function["schema"]["args"])}</pre>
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

  # WIT's four results: `result`, `result<T>`, `result<_, E>` and
  # `result<T, E>`; `_` stands only for an ok side that has no type.
  defp type_text(%{"result" => %{"ok" => nil, "err" => nil}}), do: "result"
  defp type_text(%{"result" => %{"ok" => ok, "err" => nil}}), do: "result<#{type_text(ok)}>"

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
      <li :for={node <- @nodes} class="text-note text-text-secondary">
        <span class="font-mono">{node.dependency_ref}</span>
        <span :if={node.optional} class="text-label text-text-muted">optional</span>
        <span :if={node.cycle} class="text-label text-text-muted">cycle</span>
        <div :if={node.children != []} class="ml-4 mt-1">
          <.dependencies nodes={node.children} />
        </div>
      </li>
    </ul>
    """
  end
end
