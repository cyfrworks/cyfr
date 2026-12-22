# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.AvatarComponent do
  @moduledoc """
  A crew member's avatar in its row's editor: the picture as it stands and,
  once Change is pressed, what it is chosen from (`Aqua.wardrobe/3`), one
  slot at a time, each part a small picture.

  Each press writes the whole avatar as it then stands through
  `aqua.update`, so the first choice keeps the rest of what the member's
  name had picked; a part put on starts as it was drawn; Shuffle puts on a
  face at random from what is offered, written as those same choices made by
  hand; Start over takes the avatar off the file again. Add your own hands the file to the packs'
  owner (`Aqua.add_avatar_part/5`), which adds it in one edit or refuses it
  in one sentence, and puts the part on. Remove deletes the part's file as
  Files does. Nothing here reads a drawing: every picture is an image's
  address the domain made.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  # How many faces a Shuffle tries before it says it found no new one.
  @shuffles 10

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

  # A pack changed, a part Aqua added among what it may be: what is offered
  # is read again.
  def update(%{packs_changed: true}, socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, read(&1, true)})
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
    if again or socket.assigns.wardrobe == nil or agent["avatar"] != socket.assigns.seen do
      case Aqua.wardrobe(socket.assigns.context, agent["name"], agent["avatar"]) do
        {:ok, wardrobe} ->
          tabs = ["palette" | Enum.map(wardrobe.slots, & &1.slot)]
          tab = if socket.assigns.tab in tabs, do: socket.assigns.tab, else: "palette"
          assign(socket, wardrobe: wardrobe, seen: agent["avatar"], tab: tab)

        {:error, _reason} ->
          socket
          |> assign(:wardrobe, nil)
          |> say(:error, "Close this and open it again: the parts could not be read.")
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
      if Enum.any?(socket.assigns.wardrobe.slots, &(&1.slot == slot)),
        do: {:noreply, written(socket, wearing(socket.assigns.wardrobe.worn, slot, ref))},
        else: {:noreply, socket}
    end)
  end

  # A colour of the character's or of a part's; an empty one is the
  # drawing's own again. The writer checks that it is a colour. A button
  # says it as `colour`, never `value`, which a browser fills with the
  # button's own.
  def handle_event(
        "colour",
        %{"of" => of, "colour" => colour},
        %{assigns: %{wardrobe: %{}}} = socket
      )
      when is_binary(of) and is_binary(colour) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      worn = socket.assigns.wardrobe.worn
      worn = if colour == "", do: Map.delete(worn, of), else: Map.put(worn, of, colour)
      {:noreply, written(socket, worn)}
    end)
  end

  def handle_event("set", %{"set" => set}, %{assigns: %{wardrobe: %{sets: sets}}} = socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply, if(set in sets, do: written(socket, %{"set" => set}), else: socket)}
    end)
  end

  def handle_event("shuffle", _params, %{assigns: %{wardrobe: %{} = shown}} = socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      found =
        fn -> shuffled(shown) end
        |> Stream.repeatedly()
        |> Stream.take(@shuffles)
        |> Enum.find(&new_face?(socket, &1))

      if found,
        do: {:noreply, written(socket, found)},
        else: {:noreply, say(socket, :error, "Press Shuffle again: it found no new face.")}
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
        false ->
          {:noreply, socket}

        {:error, _reason} ->
          {:noreply, say(socket, :error, "Press Remove again: it is still there.")}
      end
    end)
  end

  # A part put on a slot, as it was drawn; an empty one leaves the slot bare.
  defp wearing(worn, slot, ref) do
    bare = Map.drop(worn, [slot, slot <> ".main", slot <> ".accent"])
    if ref == "", do: bare, else: Map.put(bare, slot, ref)
  end

  # A part in every slot that has one, as it was drawn, and the set's own
  # colours, said as the presses for them would write it.
  defp shuffled(wardrobe) do
    parts =
      for %{slot: slot, offers: [_ | _] = offers} <- wardrobe.slots,
          into: %{},
          do: {slot, Enum.random(offers).ref}

    Map.merge(parts, %{
      "set" => wardrobe.set,
      "palette" => Enum.random(wardrobe.palette.choices).name,
      "arcane" => Enum.random(wardrobe.arcane.swatches)
    })
  end

  # Whether there is anything to shuffle: two of a part, a coat or a light.
  defp choice?(%{slots: slots, palette: palette, arcane: arcane}) do
    Enum.any?(
      [palette.choices, arcane.swatches | Enum.map(slots, & &1.offers)],
      &match?([_, _ | _], &1)
    )
  end

  # Whether an avatar draws, and as another picture than the one shown:
  # parts together can be too large, and a colour can be on none of them.
  defp new_face?(%{assigns: %{context: ctx, agent: agent, wardrobe: shown}}, avatar) do
    case Aqua.wardrobe(ctx, agent["name"], avatar) do
      {:ok, %{picture: picture}} -> picture not in [nil, shown.picture]
      {:error, _reason} -> false
    end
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

      {:error, _reason} ->
        say(socket, :error, "Choose again: that was not saved.")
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

  defp add(%{assigns: %{tab: slot}} = socket, %{set: set, worn: worn}, filename, bytes) do
    case Aqua.add_avatar_part(socket.assigns.context, set, slot, filename, bytes) do
      {:ok, ref} -> written(socket, wearing(worn, slot, ref))
      {:error, {:invalid_argument, sentence}} -> say(socket, :error, sentence)
      {:error, _reason} -> say(socket, :error, "Choose the file again: it was not added.")
    end
  end

  defp add(socket, _closed, _filename, _bytes), do: socket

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
          src={(@open && @wardrobe && @wardrobe.picture) || @face}
          class={if @open, do: "h-20 w-20 md:h-24 md:w-24", else: "h-12 w-12"}
        />
        <div class="flex flex-col items-start gap-1.5">
          <p class="text-note font-medium text-text-primary">Avatar</p>
          <button
            :if={@open and @wardrobe != nil and choice?(@wardrobe)}
            id={@dom <> "-shuffle"}
            type="button"
            phx-click="shuffle"
            phx-target={@myself}
            class={button_class("secondary", "sm")}
          >
            Shuffle
          </button>
        </div>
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
        <p :if={@wardrobe.picture == nil} role="status" class="text-label text-status-warning">
          Take one part off: together they are too large to draw.
        </p>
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
          drawn={hd(@wardrobe.palette.choices).colours[@wardrobe.palette.main]}
          myself={@myself}
        />

        <.colours
          :if={@slot == nil}
          id={@dom <> "-arcane"}
          of="arcane"
          label={@wardrobe.arcane.title}
          chosen={@wardrobe.arcane.shown}
          choices={Enum.map(@wardrobe.arcane.swatches, &{&1, &1, &1})}
          drawn={@wardrobe.arcane.shown}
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
              id={@dom <> "-part-" <> String.replace(offer.ref, ":", ".")}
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
          <p
            :if={is_nil(@wardrobe.add_to) and Aqua.first_pack() in @wardrobe.sets}
            class="text-label text-text-muted"
          >
            Choose the set {Aqua.first_pack()} to add your own.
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
              :for={{tone, drawn} <- worn.tones}
              id={@dom <> "-" <> tone}
              of={@slot.slot <> "." <> tone}
              label={if tone == "main", do: "Colour", else: "Trim"}
              chosen={@wardrobe.worn[@slot.slot <> "." <> tone]}
              choices={Enum.map(@wardrobe.swatches, &{&1, &1, &1})}
              drawn={drawn}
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
  attr :drawn, :string, required: true
  attr :as_drawn, :boolean, default: false
  attr :myself, :any, required: true

  # The colours offered, each `{value, title, colour}`, and one of the
  # person's own, which starts at the colour shown: the one chosen, or the
  # one `drawn`.
  defp colours(assigns) do
    offered = List.keyfind(assigns.choices, assigns.chosen, 0)

    assigns =
      assigns
      |> assign(:own, assigns.chosen != nil and offered == nil)
      |> assign(:shown, if(offered, do: elem(offered, 2), else: assigns.chosen || assigns.drawn))

    ~H"""
    <div id={@id} class="space-y-1.5">
      <p class="text-label text-text-muted">{@label}</p>
      <div class="flex flex-wrap items-center gap-2" role="group" aria-label={@label}>
        <button
          :if={@as_drawn}
          type="button"
          phx-click="colour"
          phx-value-of={@of}
          phx-value-colour=""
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
          phx-value-colour={value}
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
              name="colour"
              value={@shown}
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
        :too_large -> "Choose an SVG smaller than #{div(Aqua.avatar_part_bound(), 1024)} KB."
        :not_accepted -> "Choose an SVG."
        _other -> "Choose the file again: it did not arrive."
      end
    end
  end
end
