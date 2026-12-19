# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.BuildsLive do
  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook
  require Logger

  @impl true
  def mount(_params, _session, socket) do
    # Every build of the athanor, whoever started it: the ones in flight
    # are read as the page opens and again as each start and stop is
    # announced (`Compendium.builds_in_flight/1`).
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns.context)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.builds(actor))
    end

    socket =
      socket
      |> assign(:in_flight, [])
      |> read_in_flight()
      |> assign(:page_title, "Builds")
      |> assign(:active_nav, "builds")
      |> assign(:toolchains, [])
      |> assign(:reference, "")
      |> assign(:entries, [])
      |> assign(:build_output, nil)
      |> assign(:build_log, [])
      |> assign(:build_id, nil)
      |> assign(:building, false)
      |> assign(:build_timeout, nil)
      |> assign(:loading, true)

    {:ok, socket}
  end

  @impl true
  def handle_event("compile", %{"reference" => ""}, socket) do
    {:noreply, put_flash(socket, :error, "Please select an entry first.")}
  end

  def handle_event("compile", %{"reference" => reference}, socket) do
    build_id = Prima.Hex.short()

    # Keep only the selected build subscription active.
    unsubscribe_build(socket)
    actor = Sanctum.Context.actor(socket.assigns[:context])
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.progress(actor, {:build, build_id}))

    socket =
      socket
      |> assign(:reference, reference)
      |> assign(:building, true)
      |> assign(:build_id, build_id)
      |> assign(:build_log, [])
      |> assign(:build_output, nil)

    # Run compile async so progress messages can be received. The context,
    # never the socket, crosses into the task: a socket in the closure pins
    # every assign in the task's heap.
    lv = self()
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    logger_metadata = Prima.LoggerContext.capture()

    case Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
           Prima.LoggerContext.restore(logger_metadata)
           args = %{"reference" => reference, "build_id" => build_id}
           result = call_tool(ctx, "build.compile", args)
           send(lv, {:deliver, tag, {:build_complete, result}})
         end) do
      {:ok, _pid} ->
        # A generation token, so a stale deadline (an earlier build that
        # already completed) cannot wipe a LATER build's state.
        token = make_ref()
        Process.send_after(self(), {:task_timeout, :build, token}, 120_000)
        {:noreply, assign(socket, :build_timeout, token)}

      {:error, reason} ->
        Logger.error("[BuildsLive] Failed to start build task: #{inspect(reason)}")

        {:noreply,
         socket |> assign(:building, false) |> put_flash(:error, "Failed to start build")}
    end
  end

  # Validate's answer, a refusal too, is Output's whole content: it
  # replaces whatever Output said before, an earlier answer or a finished
  # build's log, and is never drawn beside it. A build still running keeps
  # its log.
  def handle_event("validate", %{"wasm_base64" => wasm_base64}, socket) do
    answer =
      case call_tool(socket, "build.validate", %{"wasm_base64" => wasm_base64}) do
        {:ok, result} -> result
        {:error, reason} -> %{refused: error_message(reason)}
      end

    socket = if socket.assigns.building, do: socket, else: assign(socket, :build_log, [])
    {:noreply, assign(socket, :build_output, answer)}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    # Paint first — toolchains and discovery are two tool calls.
    if connected?(socket), do: send(self(), :load)
    {:noreply, socket}
  end

  # The build's answer, taken only under the focus it was started for.
  @impl true
  def handle_info({:deliver, tag, message}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &handle_info(message, &1))

  def handle_info(:load, socket) do
    toolchains =
      case call_tool(socket, "build.toolchains", %{}) do
        {:ok, %{toolchains: tc}} when is_map(tc) ->
          normalize_toolchains(tc)

        other ->
          Logger.warning("[BuildsLive] build.toolchains failed: #{inspect(other)}")
          []
      end

    socket =
      case discover_local_entries(socket.assigns.context) do
        {:ok, entry_refs} ->
          assign(socket, :entries, entry_refs)

        {:error, reason} ->
          # An unreadable tree is an outage, not an empty picker — say so
          # rather than showing a roster with nothing in it.
          Logger.warning("[BuildsLive] entry discovery failed: #{inspect(reason)}")

          socket
          |> assign(:entries, [])
          |> put_flash(:error, "Entry discovery failed — storage is unreachable")
      end

    {:noreply,
     socket
     |> assign(:toolchains, toolchains)
     |> assign(:loading, false)}
  end

  def handle_info(
        %Cyfr.Bus.Progress{subject: {:build, _id}, phase: phase, message: message},
        socket
      ) do
    entry = %{phase: phase, message: message, at: DateTime.utc_now()}
    {:noreply, assign(socket, :build_log, socket.assigns.build_log ++ [entry])}
  end

  def handle_info({:build_complete, {:ok, result}}, socket) do
    socket = assign(socket, :build_timeout, nil)
    unsubscribe_build(socket)

    # A build answers once its entry is registered; one whose registration
    # refused answers that refusal, which the clause below shows.
    {:noreply,
     socket
     |> assign(:build_output, result)
     |> assign(:building, false)
     |> assign(:build_id, nil)
     |> put_flash(:info, "Build completed successfully.")}
  end

  # A refusal may carry the build's whole log, which Output shows and the
  # notice only points at.
  def handle_info({:build_complete, {:error, reason}}, socket) do
    socket = assign(socket, :build_timeout, nil)
    unsubscribe_build(socket)

    {:noreply,
     socket
     |> assign(:build_output, %{error: reason})
     |> assign(:building, false)
     |> assign(:build_id, nil)
     |> put_flash(:error, "Build failed. The reason is in Output.")}
  end

  def handle_info({:task_timeout, :build, token}, socket) do
    if socket.assigns.building and socket.assigns.build_timeout == token do
      Logger.warning("[BuildsLive] Build task timed out after 120s")

      {:noreply,
       socket
       |> assign(:building, false)
       |> assign(:build_id, nil)
       |> put_flash(:error, "Build timed out")}
    else
      {:noreply, socket}
    end
  end

  def handle_info(%Cyfr.Bus.Build{kind: kind}, socket) when kind in [:started, :stopped],
    do: {:noreply, read_in_flight(socket)}

  def handle_info(%Cyfr.Bus.Build{}, socket), do: {:noreply, socket}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The athanor's builds that run now, by reference. Read on the connected
  # page alone: the first paint names none.
  defp read_in_flight(socket) do
    if connected?(socket),
      do:
        assign(
          socket,
          :in_flight,
          Enum.sort_by(
            Compendium.builds_in_flight(socket.assigns.context),
            &(&1.reference || &1.build_id)
          )
        ),
      else: socket
  end

  defp discover_local_entries(ctx) do
    # The build plane's one walk (`Compendium.discover_entries/1`) —
    # the same manifest-bearing roster registration sees, so the picker
    # can never diverge from the scanner. Manifest-less version dirs
    # rightly vanish: a scaffold always writes the manifest, so a dir
    # without one was never buildable. Of the rest, the picker offers
    # only what a build compiles (`Compendium.compiles?/2`): a vanilla
    # tincture is registered as it is written, and has nothing to compile.
    with {:ok, segment_lists} <- Compendium.discover_entries(ctx) do
      refs =
        segment_lists
        |> Enum.flat_map(fn segments ->
          case Compendium.parse_entry_path(segments) do
            {:ok, %{kind: kind, publisher: publisher, name: name, version: version}} ->
              [
                Prima.EntryRef.to_string(%Prima.EntryRef{
                  kind: kind,
                  namespace: publisher,
                  name: name,
                  version: version
                })
              ]

            :error ->
              []
          end
        end)
        |> Enum.filter(&Compendium.compiles?(ctx, &1))
        |> Enum.sort()

      {:ok, refs}
    end
  end

  # Validate's answer as the command line prints it: a component by its
  # size and digest, and an invalid binary by the refusal's sentence, or
  # its tag where the refusal table has none; a validate refused before
  # any binary was read (bad base64, too large, the rate) as that refusal.
  defp validate_words(%{valid: true, size: size, digest: digest} = answer) do
    exports =
      case answer[:exports] do
        [_ | _] = names -> " Its exports: #{Enum.join(names, ", ")}."
        _none -> ""
      end

    "Valid: a WebAssembly component of #{size} bytes, digest #{digest}." <> exports
  end

  defp validate_words(%{refused: refusal}), do: "Validate was refused: " <> refusal

  defp validate_words(%{valid: false, message: message}) when is_binary(message),
    do: "Not valid: " <> message

  defp validate_words(%{valid: false, reason: reason}),
    do: "Not valid: " <> String.replace(to_string(reason), "_", " ")

  defp build_phase_color(:preparing), do: "bg-status-warning"
  defp build_phase_color(:compiling), do: "bg-accent-primary"
  defp build_phase_color(:validating), do: "bg-text-muted"
  defp build_phase_color(:complete), do: "bg-status-success"
  defp build_phase_color(:error), do: "bg-error-surface"
  defp build_phase_color(:output), do: "bg-surface-overlay"
  defp build_phase_color(_), do: "bg-surface-overlay"

  defp normalize_toolchains(map) when is_map(map) do
    Enum.map(map, fn {lang, info} ->
      Map.merge(info, %{name: to_string(lang)})
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <.page_header title="Builds" />

      <p :if={@in_flight != []} id="builds-in-flight" class="text-read text-text-secondary">
        Building now: {Enum.map_join(@in_flight, ", ", &(&1.reference || &1.build_id))}
      </p>

      <div :if={@loading} class="text-center text-text-muted py-12">Loading...</div>

      <div :if={!@loading} class="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <!-- Build form -->
        <.card>
          <h3 class="text-note font-medium text-text-secondary mb-4">Build an Entry</h3>
          <form phx-submit="compile" class="space-y-4">
            <div>
              <label class="block text-label text-text-muted mb-1">Entry Reference</label>
              <select
                name="reference"
                class="w-full rounded-lg bg-surface-overlay border border-border-control px-4 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
              >
                <option value="" selected={@reference == ""}>Select an entry...</option>
                <option :for={ref <- @entries} value={ref} selected={@reference == ref}>
                  {ref}
                </option>
              </select>
            </div>
            <div class="flex gap-3">
              <.button type="submit" class={@building && "opacity-50"}>
                {if @building, do: "Building...", else: "Compile"}
              </.button>
            </div>
          </form>
          <div class="mt-4 border-t border-border-control pt-4">
            <h4 class="text-label text-text-muted mb-2">Validate WASM</h4>
            <form phx-submit="validate" class="space-y-3">
              <.input name="wasm_base64" placeholder="Base64-encoded WASM binary" />
              <.button type="submit" variant="secondary">
                Validate
              </.button>
            </form>
          </div>
        </.card>

        <!-- Build output -->
        <.card>
          <h3 class="text-note font-medium text-text-secondary mb-4">Output</h3>
          <div :if={@build_log == [] and !@build_output} class="py-8">
            <.empty_state message="No build output yet" />
          </div>
          <div
            :if={@build_log != [] or @build_output}
            id="build-log"
            phx-hook="ScrollBottom"
            class="bg-surface-base rounded-md p-3 max-h-96 overflow-y-auto space-y-0.5"
          >
            <div :for={entry <- @build_log} class="flex items-start gap-2 text-label font-mono">
              <span class={[
                "shrink-0 w-2 h-2 rounded-full mt-1",
                build_phase_color(entry.phase)
              ]} />
              <span class={[
                "break-all",
                if(entry.phase == :output, do: "text-text-muted", else: "text-text-secondary")
              ]}>
                {entry.message}
              </span>
            </div>
            <p
              :if={match?(%{error: _}, @build_output)}
              data-test="build-refusal"
              class="text-label font-mono text-status-error break-words whitespace-pre-wrap pt-1"
              phx-no-format
            >Build failed: {error_message(@build_output.error)}</p>
            <p
              :if={match?(%{valid: _}, @build_output) or match?(%{refused: _}, @build_output)}
              data-test="validate-answer"
              class={[
                "text-label font-mono break-words pt-1",
                if(@build_output[:valid], do: "text-status-success", else: "text-status-error")
              ]}
            >
              {validate_words(@build_output)}
            </p>
            <div :if={@building} class="flex items-center gap-2 text-label text-text-primary pt-1">
              <span class="inline-block w-2 h-2 rounded-full bg-accent-primary animate-pulse" />
              Building...
            </div>
          </div>
        </.card>
      </div>

      <!-- Toolchains list -->
      <.card :if={!@loading}>
        <h3 class="text-note font-medium text-text-secondary mb-4">Available Toolchains</h3>
        <div :if={@toolchains == []} class="py-4">
          <.empty_state message="No toolchains available" />
        </div>
        <div :if={@toolchains != []} class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-3">
          <div
            :for={tc <- @toolchains}
            class="rounded-lg bg-surface-overlay border border-border-control p-3"
          >
            <p class="text-note font-medium text-text-primary">{tc.name}</p>
            <p :if={tc.description} class="text-label text-text-secondary mt-1">
              {tc.description}
            </p>
          </div>
        </div>
      </.card>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end

  defp unsubscribe_build(socket) do
    if build_id = socket.assigns[:build_id] do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.progress(actor, {:build, build_id}))
    end
  end
end
