# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.CanvasesComponent do
  @moduledoc """
  The person's two canvas settings, on Settings' Preferences page
  (`PrismWeb.SettingsLive.PreferencesLive`): the layout's `daily`, the
  canvas of the daily thread, and `workspace`, the canvas of each
  workspace thread whose own row names none. Each lists every canvas
  installed in the athanor, of any publisher, and says of a named one
  that is not installed that it is not. A pick reads the layout through
  the `layout` tool as the person and edits it with that one key
  replaced; an edit over a layout published since is read and made once
  more. Below them, each canvas CYFR ships that the athanor lacks has
  Install, and one it holds only older has Update, each the Compendium
  page's pull (`entry.pull`) of the version the row names; the settings
  then offer it, and picking it is the person's own act.

  The component owns its reads and its writes: it reads the settings as
  it is first drawn, and again after each pick and each pull. What a
  press caused is said beside its button.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section, only: [notice: 1]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:read, false)
     |> assign(:canvases, nil)
     # The ref of the canvas pull running, Install's or Update's.
     |> assign(:pulling, nil)
     # What each press said, by the place beside the button that caused it.
     |> assign(:said, %{})}
  end

  @impl true
  def update(assigns, %{assigns: %{read: false}} = socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(assign(socket, assigns), fn socket ->
        {:noreply,
         socket
         |> assign(:canvases, read_canvases(socket.assigns.context))
         |> assign(:read, true)}
      end)

    {:ok, socket}
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  # One of the two canvas settings, the daily thread's canvas or the
  # default for workspace threads, picked among the installed canvases
  # and written into the person's layout through the gate as the person:
  # the layout is read at the pick and the one key replaced, so the other
  # key and the daily thread's apps are written as they stand.
  def handle_event("canvas_set", %{"key" => key, "ref" => ref}, socket)
      when key in ["daily", "workspace"] and is_binary(ref) and ref != "" do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context

      socket =
        case write_canvas(ctx, key, ref, 2) do
          :ok -> socket
          {:error, reason} -> say(socket, :canvases, :error, Sanctum.Refusals.render(reason))
        end

      {:noreply, assign(socket, :canvases, read_canvases(ctx))}
    end)
  end

  # Install or Update on a canvas CYFR ships: the pull the Compendium
  # page's button runs (`entry.pull`), as the person, off the event and
  # run to its end. Only a ref the settings offer when the press arrives
  # is pulled, read again here and not taken from the button: a pushed
  # ref of no shipped canvas, of another publisher or of a version already
  # held pulls nothing. One pull at a time; a press while one runs does
  # nothing. The page hears no entry change, so a press on a row whose
  # canvas landed another way (Aqua, another tab, the Compendium page)
  # reads the settings again: the row goes and the canvas is a choice.
  # The setting offers the canvas once it lands, and choosing it is the
  # person's own pick.
  def handle_event("canvas_pull", %{"ref" => ref}, socket) when is_binary(ref) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context

      offered? =
        Enum.any?(
          canvas_offers(ctx, Prism.TinctureRegistry.list_tinctures(ctx)),
          &(&1.ref == ref)
        )

      cond do
        not offered? ->
          {:noreply, assign(socket, :canvases, read_canvases(ctx))}

        socket.assigns.pulling ->
          {:noreply, socket}

        true ->
          tag = CyfrWeb.ContextGuard.capture(ctx)

          {:noreply,
           socket
           |> assign(:pulling, ref)
           |> update(:said, &(&1 |> Map.delete({:canvas, ref}) |> Map.delete(:canvas_pulled)))
           |> start_async(
             :canvas_pull,
             fn ->
               {tag, ref,
                PrismWeb.Ops.run_to_end(ctx.instance, fn ->
                  PrismWeb.Ops.call_tool(ctx, "entry.pull", %{"reference" => ref})
                end)}
             end,
             supervisor: Prism.TaskSupervisor
           )}
      end
    end)
  end

  @impl true
  # A canvas pull ended, in the focus it was pressed in: the settings are
  # read again, so a canvas it brought is a choice, its receipt is said
  # below the offers, and a refusal is said beside the row it was pressed
  # on, the choice left as it was.
  def handle_async(:canvas_pull, {:ok, {tag, ref, result}}, socket) do
    CyfrWeb.ContextGuard.deliver(assign(socket, :pulling, nil), tag, fn socket ->
      socket =
        case result do
          {:ok, pulled} -> say(socket, :canvas_pulled, :pulled, PrismWeb.PullReceipt.read(pulled))
          {:error, reason} -> say(socket, {:canvas, ref}, :error, error_message(reason))
        end

      {:noreply, assign(socket, :canvases, read_canvases(socket.assigns.context))}
    end)
  end

  # Only the node's shutdown stops the pull (`PrismWeb.Ops.run_to_end/2`).
  def handle_async(:canvas_pull, {:exit, _reason}, socket), do: {:noreply, socket}

  # What a press caused, kept by the place beside the button that caused
  # it: the settings, or a shipped canvas's row. A later one said there
  # replaces it.
  defp say(socket, place, kind, text),
    do: update(socket, :said, &Map.put(&1, place, {kind, text}))

  # The two canvas settings as the person's layout names them, every
  # canvas installed in the athanor, of any publisher, each by its
  # versionless reference, and what CYFR ships that a pull would add
  # (`canvas_offers/2`); nil when the layout cannot be read.
  defp read_canvases(ctx) do
    case PrismWeb.Ops.call_tool(ctx, "layout.get", %{}) do
      {:ok, %{document: document}} ->
        tinctures = Prism.TinctureRegistry.list_tinctures(ctx)

        choices =
          for t <- tinctures,
              Prism.Frames.canvas?(t),
              do: %{ref: Prism.Frames.ref_of(t), name: t.name, publisher: t.publisher}

        %{
          choices: Enum.sort_by(choices, &{&1.name, &1.publisher}),
          daily: document["daily"],
          workspace: document["workspace"],
          offers: canvas_offers(ctx, tinctures)
        }

      {:error, _unread} ->
        nil
    end
  end

  # Each canvas CYFR ships (`Compendium.shipped_canvases/1`) that the
  # athanor holds no tincture of its name for, offered to install, or
  # holds only older than the shipped version, offered to update: the
  # newest installed version decides, the athanor's own on the shipped
  # line among them, so a newer own version is never offered an older
  # one. Each offer's ref names the version its pull brings.
  defp canvas_offers(ctx, tinctures) do
    local = Prima.EntryPath.default_publisher()

    case Compendium.shipped_canvases(ctx.instance) do
      {:ok, shipped} ->
        Enum.flat_map(shipped, fn %{name: name, version: version} ->
          held = Enum.find(tinctures, &(&1.publisher == local and &1.name == name))

          if is_nil(held) or Prima.Semver.strictly_newer?(version, held.version),
            do: [
              %{
                ref: Prima.EntryRef.build("t", local, name, version),
                name: name,
                version: version,
                held: held && held.version
              }
            ],
            else: []
        end)

      {:error, _unread} ->
        []
    end
  end

  # The layout read again and written with `key` naming `ref`; a layout
  # published between the read and the write is read again and the pick
  # made once more on it.
  defp write_canvas(ctx, key, ref, tries) do
    with {:ok, %{document: document, revision: revision}} <-
           PrismWeb.Ops.call_tool(ctx, "layout.get", %{}),
         {:ok, _published} <-
           PrismWeb.Ops.call_tool(ctx, "layout.edit", %{
             "document" => Map.put(document, key, ref),
             "revision" => revision
           }) do
      :ok
    else
      {:error, reason} ->
        if tries > 1 and conflict?(reason),
          do: write_canvas(ctx, key, ref, tries - 1),
          else: {:error, reason}
    end
  end

  defp conflict?({:conflict, _sentence}), do: true
  defp conflict?(%Prima.Refusal{class: :conflict}), do: true
  defp conflict?(_reason), do: false

  # The two canvas settings, the layout's `daily` and `workspace`, and
  # below them each canvas CYFR ships that a pull would add, by its name
  # and the version the pull brings.
  @impl true
  def render(assigns) do
    ~H"""
    <div id="aqua-canvases" data-test="aqua-canvases" class="space-y-3">
      <.notice said={@said[:canvases]} />
      <p :if={is_nil(@canvases)} class="text-[11px] text-amber-300">
        Your layout cannot be read right now.
      </p>
      <.canvas_choice
        :if={@canvases}
        key="daily"
        label="The daily thread"
        named={@canvases.daily}
        choices={@canvases.choices}
        target={@myself}
      />
      <.canvas_choice
        :if={@canvases}
        key="workspace"
        label="Workspace threads, unless Aqua names one"
        named={@canvases.workspace}
        choices={@canvases.choices}
        target={@myself}
      />
      <div
        :if={@canvases && @canvases.offers != []}
        data-test="aqua-canvas-offers"
        class="divide-y divide-gray-800/70 border-t border-gray-800/70"
      >
        <div
          :for={offer <- @canvases.offers}
          id={"aqua-canvas-offer-" <> offer.name}
          data-test="aqua-canvas-offer"
          class="py-2"
        >
          <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3">
            <span class="min-w-0 truncate text-xs">
              <span class="font-medium text-gray-100">{offer.name}</span>
              <span class="text-gray-400" data-test="aqua-canvas-offer-version">
                {if offer.held, do: "#{offer.held} → #{offer.version}", else: offer.version}
              </span>
            </span>
            <button
              type="button"
              phx-click="canvas_pull"
              phx-value-ref={offer.ref}
              phx-target={@myself}
              disabled={@pulling != nil}
              data-test={if offer.held, do: "update", else: "install"}
              class="rounded border border-gray-700 px-3 py-1 text-xs font-medium text-gray-100 hover:bg-gray-800 disabled:opacity-50"
            >
              {pull_words(offer, @pulling == offer.ref)}
            </button>
          </div>
          <.notice said={@said[{:canvas, offer.ref}]} />
        </div>
      </div>
      <%!-- What the last canvas pull pulled, below the offers: the offer
            it answered leaves the list once its canvas is held. --%>
      <.notice said={@said[:canvas_pulled]} />
    </div>
    """
  end

  defp pull_words(%{held: nil}, false), do: "Install"
  defp pull_words(%{held: nil}, true), do: "Installing…"
  defp pull_words(_update, false), do: "Update"
  defp pull_words(_update, true), do: "Updating…"

  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :named, :string, default: nil
  attr :choices, :list, required: true
  attr :target, :any, required: true

  # One setting: every installed canvas, the one named marked; a named
  # canvas that is not installed is shown as it is, with that said.
  defp canvas_choice(assigns) do
    assigns =
      assign(
        assigns,
        :missing,
        if(assigns.named && not Enum.any?(assigns.choices, &(&1.ref == assigns.named)),
          do: missing_words(assigns.named)
        )
      )

    ~H"""
    <form
      id={"aqua-canvas-" <> @key}
      data-test="aqua-canvas-setting"
      phx-change="canvas_set"
      phx-target={@target}
      phx-auto-recover="ignore"
      class="space-y-1"
    >
      <input type="hidden" name="key" value={@key} />
      <label for={"aqua-canvas-" <> @key <> "-ref"} class="block text-[11px] text-gray-300">
        {@label}
      </label>
      <p :if={@choices == [] and is_nil(@missing)} class="text-[11px] text-gray-500">
        No canvas is installed.
      </p>
      <select
        :if={@choices != [] or @missing}
        id={"aqua-canvas-" <> @key <> "-ref"}
        name="ref"
        class="w-full md:w-1/2 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
      >
        <option :if={@missing} value={@named} selected>{@missing}, not installed</option>
        <option :for={choice <- @choices} value={choice.ref} selected={choice.ref == @named}>
          {choice_words(choice)}
        </option>
      </select>
      <p :if={@missing} data-test="aqua-canvas-missing" class="text-[11px] text-amber-300">
        {@missing} is not installed, so no canvas shows there until you pick one or install it.
      </p>
    </form>
    """
  end

  # A canvas by its name, and one of another publisher with its publisher.
  defp choice_words(%{name: name, publisher: publisher}) do
    if publisher == Prima.EntryPath.default_publisher(),
      do: name,
      else: "#{name} by #{publisher}"
  end

  defp missing_words(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{namespace: publisher, name: name}} ->
        choice_words(%{name: name, publisher: publisher})

      _unread ->
        ref
    end
  end
end
