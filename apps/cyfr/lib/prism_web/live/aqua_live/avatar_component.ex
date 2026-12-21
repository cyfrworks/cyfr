# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.AvatarComponent do
  @moduledoc """
  A crew member's avatar in its row's editor: the picture as it stands and,
  once Change is pressed, what it is chosen from (`Aqua.wardrobe/4`), one
  slot at a time, each part a small picture.

  Each press writes the whole avatar as it then stands through
  `aqua.update`, so the first choice keeps the rest of what the member's
  name had picked; Start over takes it off the file again. Add your own
  writes the file through `aqua.skill_file`, as Aqua adds a part, into the
  person's scroll of parts, made first where there is none, and puts the
  part on; the refusal of a file is the writer's own sentence. Remove
  deletes the part's file as Files does. Nothing here reads a drawing:
  every picture is an image's address the domain made.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(open: false, tab: nil, wardrobe: nil, seen: nil, said: nil, chosen: nil)
     |> allow_upload(:part,
       accept: ~w(.svg),
       max_entries: 1,
       max_file_size: Aqua.avatar_part_bound(),
       auto_upload: true,
       progress: &landed/3
     )}
  end

  @impl true
  # The ask card's yes (`PrismWeb.SystemLayer.ask/3`): the act it named.
  def update(%{asked: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  def update(assigns, socket) do
    {:noreply, socket} =
      socket
      |> assign(assigns)
      |> standing()
      |> CyfrWeb.ContextGuard.guard(&{:noreply, read(&1, false)})

    {:ok, socket}
  end

  # The row is drawn again on every notice the page hears, from a read of
  # the crew that may be older than a choice written here since: an avatar
  # this picker wrote over is not taken back.
  defp standing(%{assigns: %{agent: agent, chosen: {avatar, over}}} = socket) do
    if agent["avatar"] in over,
      do: assign(socket, :agent, Map.put(agent, "avatar", avatar)),
      else: assign(socket, :chosen, nil)
  end

  defp standing(socket), do: socket

  # Read while it is open, and again only when what it shows moved: the
  # member's row is drawn anew on every notice the page hears.
  defp read(%{assigns: %{open: false}} = socket, _again), do: socket

  defp read(%{assigns: %{agent: agent}} = socket, again) do
    seen = {agent["avatar"], agent["program"], agent["brain_ref"]}

    if again or seen != socket.assigns.seen do
      brain = %{program: agent["program"], brain_ref: agent["brain_ref"]}

      case Aqua.wardrobe(socket.assigns.context, agent["name"], agent["avatar"], brain) do
        {:ok, wardrobe} ->
          tabs = ["palette" | Enum.map(wardrobe.slots, & &1.slot)]
          tab = if socket.assigns.tab in tabs, do: socket.assigns.tab, else: "palette"
          assign(socket, wardrobe: wardrobe, seen: seen, tab: tab)

        {:error, _reason} ->
          socket
          |> assign(wardrobe: nil, seen: nil)
          |> say(:error, "The avatar parts cannot be read right now. Try again.")
      end
    else
      socket
    end
  end

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("toggle", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket
       |> assign(open: not socket.assigns.open, said: nil)
       |> read(true)}
    end)
  end

  def handle_event("tab", %{"tab" => tab}, socket) when is_binary(tab),
    do: {:noreply, socket |> assign(:said, nil) |> assign(:tab, tab)}

  def handle_event("wear", %{"slot" => slot, "ref" => ref}, %{assigns: %{wardrobe: %{}}} = socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      worn = Map.drop(socket.assigns.wardrobe.worn, [slot, slot <> ".main", slot <> ".accent"])

      if Enum.any?(socket.assigns.wardrobe.slots, &(&1.slot == slot)),
        do: {:noreply, written(socket, if(ref == "", do: worn, else: Map.put(worn, slot, ref)))},
        else: {:noreply, socket}
    end)
  end

  # A colour of the character's or of a part's; an empty one is the
  # drawing's own again. The writer checks that it is a colour.
  def handle_event(
        "colour",
        %{"of" => of, "value" => value},
        %{assigns: %{wardrobe: %{}}} = socket
      )
      when is_binary(of) and is_binary(value) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      worn = socket.assigns.wardrobe.worn
      worn = if value == "", do: Map.delete(worn, of), else: Map.put(worn, of, value)
      {:noreply, written(socket, worn)}
    end)
  end

  def handle_event("set", %{"set" => set}, %{assigns: %{wardrobe: %{sets: sets}}} = socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply, if(set in sets, do: written(socket, %{"set" => set}), else: socket)}
    end)
  end

  def handle_event("start_over", _params, socket),
    do: CyfrWeb.ContextGuard.guard(socket, &{:noreply, written(&1, nil)})

  # The upload's own form: its file is written once it is here (`landed/3`).
  def handle_event("part_chosen", _params, socket), do: {:noreply, assign(socket, :said, nil)}

  def handle_event("ask_remove", %{"file" => file, "title" => title}, socket) do
    {:noreply,
     PrismWeb.SystemLayer.ask(socket, %{
       title: "Remove #{title}?",
       sentence: "Crew members wearing it go without.",
       label: "Remove",
       event: "remove",
       params: %{"file" => file}
     })}
  end

  def handle_event("remove", %{"file" => file}, %{assigns: %{wardrobe: %{}}} = socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      own = for slot <- socket.assigns.wardrobe.slots, offer <- slot.offers, do: offer.file

      with true <- file in own,
           {:ok, _deleted} <-
             PrismWeb.Ops.call_tool(socket.assigns.context, "file.delete", %{"path" => file}) do
        send(self(), {:refresh, :agents})
        {:noreply, socket |> assign(:said, nil) |> read(true)}
      else
        false -> {:noreply, socket}
        {:error, reason} -> {:noreply, say(socket, :error, error_message(reason))}
      end
    end)
  end

  defp written(socket, avatar) do
    agent = socket.assigns.agent

    case call_aqua(socket.assigns.context, "update", %{
           "name" => agent["name"],
           "avatar" => avatar
         }) do
      {:ok, _updated} ->
        send(self(), {:refresh, :agents})
        {_last, over} = socket.assigns.chosen || {nil, []}

        socket
        |> assign(:chosen, {avatar, List.delete([agent["avatar"] | over], avatar)})
        |> assign(:agent, Map.put(agent, "avatar", avatar))
        |> assign(:said, nil)
        |> read(true)

      {:error, reason} ->
        say(socket, :error, error_message(reason))
    end
  end

  defp landed(:part, %{done?: false}, socket), do: {:noreply, socket}

  defp landed(:part, entry, socket) do
    bytes =
      consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
        # arca:bypass-ok=D — Plug-managed upload tmp file.
        {:ok, File.read!(tmp)}
      end)

    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply, add(socket, socket.assigns.wardrobe, entry.client_name, bytes)}
    end)
  end

  defp add(socket, %{add_to: pack} = wardrobe, filename, bytes) when is_binary(pack) do
    slot = Enum.find(wardrobe.slots, &(&1.slot == socket.assigns.tab))
    ctx = socket.assigns.context

    with %{slot: slot, offers: offers} <- slot,
         {ref, path} = Aqua.avatar_part(pack, slot, filename, Enum.map(offers, & &1.ref)),
         # A call's text is UTF-8: other bytes are no SVG, and are refused as
         # the empty file is.
         text = if(String.valid?(bytes), do: bytes, else: ""),
         :ok <- scroll(ctx, pack),
         {:ok, _written} <-
           call_aqua(ctx, "skill_file", %{
             "name" => Aqua.avatar_scroll(pack),
             "path" => path,
             "content" => text
           }) do
      written(socket, Map.put(wardrobe.worn, slot, ref))
    else
      nil -> socket
      {:error, reason} -> say(socket, :error, error_message(reason))
    end
  end

  defp add(socket, _closed, _filename, _bytes), do: socket

  # The person's scroll of parts, made where the pack has none.
  defp scroll(ctx, pack) do
    name = Aqua.avatar_scroll(pack)

    with {:error, _none} <- Aqua.skill(ctx, name),
         {:ok, _created} <-
           call_aqua(ctx, "skill_create", %{
             "name" => name,
             "description" => "My avatar parts",
             "content" => "The avatar parts I added."
           }) do
      :ok
    else
      {:ok, _here} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp say(socket, kind, text), do: assign(socket, :said, {kind, text})

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(
        :slot,
        assigns.wardrobe && Enum.find(assigns.wardrobe.slots, &(&1.slot == assigns.tab))
      )
      |> assign(:dom, "aqua-avatar-" <> assigns.agent["name"])

    ~H"""
    <section id={@dom} aria-label="Avatar" class="space-y-3">
      <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
        <.face
          src={if @open && @wardrobe, do: @wardrobe.picture, else: @face}
          class={if @open, do: "h-20 w-20 md:h-24 md:w-24", else: "h-12 w-12"}
        />
        <p class="text-note font-medium text-text-primary">Avatar</p>
        <span class="ml-auto flex shrink-0 items-center gap-1">
          <button
            :if={@open and @agent["avatar"] != nil}
            id={@dom <> "-start-over"}
            type="button"
            phx-click="start_over"
            phx-target={@myself}
            class={button_class("ghost", "sm")}
          >
            Start over
          </button>
          <button
            id={@dom <> "-toggle"}
            type="button"
            phx-click="toggle"
            phx-target={@myself}
            aria-expanded={to_string(@open)}
            class={button_class("secondary", "sm")}
          >
            {if @open, do: "Done", else: "Change"}
          </button>
        </span>
      </div>

      <div :if={@open and @wardrobe != nil} class="space-y-3">
        <form
          :if={length(@wardrobe.sets) > 1}
          id={@dom <> "-set"}
          phx-change="set"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <select name="set" aria-label="Set of parts" class={["w-full md:w-1/2", field_class()]}>
            <option :for={set <- @wardrobe.sets} value={set} selected={set == @wardrobe.set}>
              {set}
            </option>
          </select>
        </form>

        <div role="tablist" aria-label="Parts" class="flex flex-wrap gap-1">
          <button
            :for={
              {tab, title} <- [
                {"palette", @wardrobe.palette.title} | Enum.map(@wardrobe.slots, &{&1.slot, &1.title})
              ]
            }
            id={@dom <> "-tab-" <> tab}
            type="button"
            role="tab"
            aria-selected={to_string(tab == @tab)}
            phx-click="tab"
            phx-value-tab={tab}
            phx-target={@myself}
            class={[
              "min-h-9 rounded-full px-3 text-label font-medium",
              if(tab == @tab,
                do: "bg-surface-overlay text-text-primary",
                else: "text-text-secondary hover:bg-surface-overlay hover:text-text-primary"
              )
            ]}
          >
            {title}
          </button>
        </div>

        <.colours
          :if={@slot == nil}
          id={@dom <> "-palette"}
          of="palette"
          label={@wardrobe.palette.title}
          chosen={@wardrobe.worn["palette"]}
          choices={
            Enum.map(
              @wardrobe.palette.choices,
              &{&1.name, &1.title, &1.colours[@wardrobe.palette.main]}
            )
          }
          myself={@myself}
        />

        <div :if={@slot} class="space-y-3">
          <div class="flex flex-wrap gap-2" role="group" aria-label={@slot.title}>
            <button
              :if={not @slot.always}
              id={@dom <> "-none"}
              type="button"
              phx-click="wear"
              phx-value-slot={@slot.slot}
              phx-value-ref=""
              phx-target={@myself}
              aria-pressed={to_string(@wardrobe.worn[@slot.slot] == nil)}
              class={part_class(@wardrobe.worn[@slot.slot] == nil)}
            >
              <span class="flex h-14 w-14 items-center justify-center text-label text-text-muted">None</span>
            </button>
            <button
              :for={offer <- @slot.offers}
              id={@dom <> "-part-" <> String.replace(offer.ref, ":", "-")}
              type="button"
              phx-click="wear"
              phx-value-slot={@slot.slot}
              phx-value-ref={offer.ref}
              phx-target={@myself}
              title={offer.title}
              aria-label={offer.title}
              aria-pressed={to_string(@wardrobe.worn[@slot.slot] == offer.ref)}
              class={part_class(@wardrobe.worn[@slot.slot] == offer.ref)}
            >
              <.face src={offer.picture} class="h-14 w-14" />
            </button>
            <form
              :if={@wardrobe.add_to}
              id={@dom <> "-add"}
              phx-change="part_chosen"
              phx-submit="part_chosen"
              phx-target={@myself}
            >
              <label
                for={@uploads.part.ref}
                class="flex h-[4.25rem] w-[4.25rem] cursor-pointer items-center justify-center rounded-lg border border-dashed border-border-control p-1 text-center text-label text-text-secondary focus-within:ring-2 hover:bg-surface-overlay hover:text-text-primary"
              >
                Add your own<.live_file_input upload={@uploads.part} class="sr-only" />
              </label>
            </form>
          </div>
          <p :if={@wardrobe.add_to} class="text-label text-text-muted">
            Your own is an SVG of plain shapes.
          </p>
          <p
            :for={words <- upload_words(@uploads.part)}
            role="alert"
            data-test="notice"
            class="text-label text-status-error"
          >
            {words}
          </p>
          <.notice said={@said} />

          <%= if worn = Enum.find(@slot.offers, &(&1.ref == @wardrobe.worn[@slot.slot])) do %>
            <.colours
              :for={tone <- worn.tones}
              id={@dom <> "-" <> tone}
              of={@slot.slot <> "." <> tone}
              label={if tone == "main", do: "Colour", else: "Trim"}
              chosen={@wardrobe.worn[@slot.slot <> "." <> tone]}
              choices={Enum.map(@wardrobe.swatches, &{&1, &1, &1})}
              as_drawn
              myself={@myself}
            />
            <button
              :if={worn.file}
              id={@dom <> "-remove"}
              type="button"
              phx-click="ask_remove"
              phx-value-file={worn.file}
              phx-value-title={worn.title}
              phx-target={@myself}
              class={button_class("danger", "sm")}
            >
              Remove {worn.title}
            </button>
          <% end %>
        </div>
      </div>
      <.notice :if={@slot == nil} said={@said} />
    </section>
    """
  end

  attr :id, :string, required: true
  attr :of, :string, required: true
  attr :label, :string, required: true
  attr :chosen, :any, required: true
  attr :choices, :list, required: true
  attr :as_drawn, :boolean, default: false
  attr :myself, :any, required: true

  # The colours offered, each `{value, title, colour}`, and one of the
  # person's own.
  defp colours(assigns) do
    own =
      if assigns.chosen && not Enum.any?(assigns.choices, &(elem(&1, 0) == assigns.chosen)),
        do: assigns.chosen

    assigns = assign(assigns, :own, own)

    ~H"""
    <div id={@id} class="space-y-1.5">
      <p class="text-label text-text-muted">{@label}</p>
      <div class="flex flex-wrap items-center gap-2" role="group" aria-label={@label}>
        <button
          :if={@as_drawn}
          type="button"
          phx-click="colour"
          phx-value-of={@of}
          phx-value-value=""
          phx-target={@myself}
          aria-pressed={to_string(@chosen == nil)}
          class={[
            "min-h-8 rounded-full px-2.5 text-label",
            if(@chosen == nil,
              do: "bg-surface-overlay text-text-primary",
              else: "text-text-secondary hover:bg-surface-overlay"
            )
          ]}
        >
          As drawn
        </button>
        <button
          :for={{value, title, colour} <- @choices}
          type="button"
          phx-click="colour"
          phx-value-of={@of}
          phx-value-value={value}
          phx-target={@myself}
          title={title}
          aria-label={title}
          aria-pressed={to_string(@chosen == value)}
          style={"background:#{colour}"}
          class={[
            "h-8 w-8 rounded-full border border-border-control",
            @chosen == value && "ring-2 ring-text-primary ring-offset-2 ring-offset-surface-base"
          ]}
        />
        <form id={@id <> "-own"} phx-change="colour" phx-auto-recover="ignore" phx-target={@myself}>
          <input type="hidden" name="of" value={@of} />
          <label class="flex items-center gap-1.5 text-label text-text-secondary">
            Your own<input
              type="color"
              name="value"
              value={@own || elem(hd(@choices), 2)}
              phx-debounce="300"
              aria-label={"Your own colour: " <> @label}
              class={[
                "block h-8 w-10 cursor-pointer rounded-md border border-border-control bg-surface-raised p-0.5",
                @own && "ring-2 ring-text-primary ring-offset-2 ring-offset-surface-base"
              ]}
            />
          </label>
        </form>
      </div>
    </div>
    """
  end

  defp part_class(chosen?) do
    [
      "rounded-lg border bg-surface-raised p-1.5",
      if(chosen?,
        do: "border-text-primary ring-1 ring-text-primary",
        else: "border-border-default hover:bg-surface-overlay"
      )
    ]
  end

  defp upload_words(upload) do
    errors =
      upload_errors(upload) ++ Enum.flat_map(upload.entries, &upload_errors(upload, &1))

    for error <- Enum.uniq(errors) do
      case error do
        :too_large -> "That file is larger than #{div(Aqua.avatar_part_bound(), 1024)} KB."
        :not_accepted -> "That file is no SVG."
        _other -> "That file did not arrive. Try again."
      end
    end
  end
end
