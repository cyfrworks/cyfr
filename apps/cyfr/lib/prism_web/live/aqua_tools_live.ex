# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaToolsLive do
  @moduledoc """
  What Aqua may use, at `/a/<athanor>/aqua/tools`: the page of the
  athanor in focus that holds what Aqua and every crew member are
  offered. Its one section (`PrismWeb.AquaLive.ToolsComponent`) owns its
  reads and its writes under the section contract
  (`PrismWeb.AquaLive.Section`), with the scrolls
  (`PrismWeb.AquaLive.ScrollsComponent`) as one of its groups.

  The page holds what the two share and what feeds them: the provenance
  of every file in the tree, read from the `aqua` tool's `status` and
  again before each reload; the notices that a pack of scrolls changed
  (`Cyfr.Bus.PacksChanged`), which the Scrolls group hears, and that a
  connection or a program row did (`Cyfr.Bus.Connections`,
  `Cyfr.Bus.ProgramRows`), on which the servers' groups read their rows
  again; and `?pack_offer=<row>`, an Aqua's offer's Read its sheet, which
  opens the Scrolls group on that offer's sheet. It loads one section per
  message, so a child LiveView's mount (the topbar, the panel) is
  answered between them rather than after them all. What a section asks
  the person first is asked on the page's system layer
  (`PrismWeb.SystemLayer`).
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias PrismWeb.AquaLive.{ScrollsComponent, ToolsComponent}
  alias PrismWeb.SystemLayer

  # Each section reloads on its own message, so a write refreshes what it
  # changed and nothing else.
  @sections [:tools, :skills]

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "What Aqua may use")
      |> assign(:active_nav, "aqua_tools")
      |> assign(:loading, true)
      |> assign(:provenance, %{})
      |> assign(:pack_offer, nil)

    # Subscribe before the load asks whether the athanor is ready: a fill
    # that finishes in between must still reach this page.
    if connected?(socket) and socket.assigns[:context] do
      actor = Sanctum.Context.actor(socket.assigns.context)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.packs(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.connections(actor))
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))

      # Paint first, load after: the frame shows its spinner while the
      # reads run.
      send(self(), :load)
    end

    {:ok, socket}
  end

  # `?pack_offer=<row>`, an Aqua's offer's Read its sheet, opens the
  # Scrolls group on that offer's sheet: handed to the group once the page
  # has loaded, or now when it already has.
  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :pack_offer, pack_offer(params["pack_offer"]))
    {:noreply, if(socket.assigns.loading, do: socket, else: offer_pack(socket))}
  end

  defp pack_offer(id) when is_binary(id) and id != "", do: id
  defp pack_offer(_none), do: nil

  @impl true
  # Everything the load needs is queued from this one message: the
  # provenance is read here, each section's read is the `send_update/3`
  # message its section serves, and `:loaded` is queued last.
  def handle_info(:load, socket) do
    socket = load_provenance(socket)
    load_tools(socket)
    load_skills(socket)
    socket = offer_pack(socket)
    send(self(), :loaded)
    {:noreply, socket}
  end

  def handle_info(:loaded, socket), do: {:noreply, assign(socket, :loading, false)}

  # The athanor's row changed. A fill completing changes what the page
  # reads, so it is read again.
  def handle_info(%Cyfr.Bus.Notify{kind: :athanor_changed}, socket) do
    if connected?(socket) and not socket.assigns.loading, do: send(self(), :load)
    {:noreply, socket}
  end

  # A pack of scrolls changed, a scroll Aqua wrote among them: the Scrolls
  # group hears it (`ScrollsComponent`). Packs are no part of `aqua.status`,
  # so nothing else is read again.
  def handle_info(%Cyfr.Bus.PacksChanged{}, socket) do
    unless socket.assigns.loading,
      do: send_update(ScrollsComponent, id: "aqua-scrolls-section", heard: true)

    {:noreply, socket}
  end

  # A connection or a program row changed, one added or removed among
  # them: the servers' groups of what Aqua may use read the rows again,
  # one read per notice, so a removed server's group says it is no longer
  # here without a reload.
  def handle_info(%Cyfr.Bus.Connections{}, socket), do: servers_moved(socket)
  def handle_info(%Cyfr.Bus.ProgramRows{}, socket), do: servers_moved(socket)

  def handle_info({:refresh, section}, socket) when section in @sections do
    {:noreply, load_section(socket, section)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  defp servers_moved(socket) do
    unless socket.assigns.loading,
      do: send_update(ToolsComponent, id: "aqua-tools", servers_moved: true)

    {:noreply, socket}
  end

  # A section's own reload. The scrolls read their provenance from one
  # `status` call, re-read first: a revert changes what a scroll may
  # offer.
  defp load_section(socket, :tools), do: socket |> load_provenance() |> load_tools()
  defp load_section(socket, :skills), do: socket |> load_provenance() |> load_skills()

  # Every unit's provenance, keyed by its path in the tree: shipped and
  # unedited, shipped but edited here, or the athanor's own. What a scroll
  # may offer is read from this, never guessed from a name.
  defp load_provenance(socket) do
    provenance =
      case PrismWeb.AquaLive.Section.call_aqua(socket.assigns.context, "status", %{}) do
        {:ok, %{files: files}} when is_list(files) ->
          Map.new(files, fn %{path: path, state: state} -> {path, state} end)

        _ ->
          %{}
      end

    assign(socket, :provenance, provenance)
  end

  # Each section reads itself when told, with the provenance as it is now.
  defp load_tools(socket) do
    send_update(ToolsComponent,
      id: "aqua-tools",
      provenance: socket.assigns.provenance,
      load: true
    )

    socket
  end

  defp load_skills(socket) do
    send_update(ScrollsComponent,
      id: "aqua-scrolls-section",
      provenance: socket.assigns.provenance,
      load: true
    )

    socket
  end

  # The offer the address named, handed to the Scrolls group once: a
  # later read of the group opens no sheet again.
  defp offer_pack(%{assigns: %{pack_offer: id}} = socket) when is_binary(id) do
    if connected?(socket),
      do: send_update(ScrollsComponent, id: "aqua-scrolls-section", pack_offer: id)

    assign(socket, :pack_offer, nil)
  end

  defp offer_pack(socket), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <div id="aqua-tools-page" class="space-y-6">
      <.page_header title="What Aqua may use" explain="Offered to Aqua and every crew member." />

      <.live_loading :if={@loading} message="Loading what Aqua may use…" />

      <.live_component
        module={ToolsComponent}
        id="aqua-tools"
        context={@context}
        athanor={@athanor}
        provenance={@provenance}
      />

      <.live_component
        module={SystemLayer}
        id={SystemLayer.layer_id()}
        context={@context}
        athanor_route={@athanor_route}
        athanor_name={@athanor && @athanor.name}
      />
    </div>
    """
  end
end
