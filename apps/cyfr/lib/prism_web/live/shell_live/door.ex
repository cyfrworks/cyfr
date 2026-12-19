# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive.Door do
  @moduledoc """
  The door: every tincture the person may open, their own and those
  shared with them, in one grid with a search on top.

  It is a popover of the shell's (`#shell-door`), so its one way in is
  the browser's: any button whose `popovertarget` names it opens it, and
  the palette's "Tinctures" asks the same of its hook (`show_door`,
  `assets/js/hooks/door.js`). A press away, Escape, Close or an item's
  press closes it. While anything is shared with the person its root says
  so (`data-door-shared`), which is what shows the strip's button to a
  person with no athanor of their own. A canvas is no item: the shell opens a canvas for a
  thread.

  An item of the person's own pushes `door_open` and one shared with them
  `open_visit`, both the shell's (`PrismWeb.ShellLive`), which decides
  what opens; the door lists what the shell holds and asks nothing new.
  The search narrows the grid to the items whose name, words or owner
  hold what is typed (`door_search`); the hook empties it when the door
  closes, and tells the shell each time the door is shown (`door_shown`).
  With nothing to list it draws Aqua in its bath, and its one press opens
  Aqua's panel (`door_ask_aqua`).
  An item of the person's own that arrived while they had not opened it
  is marked New. A name too long for its tile wraps to a second line
  before it is cut, and the tile carries the whole name as its title.
  """

  use Phoenix.Component

  import PrismWeb.CoreComponents, only: [button: 1]
  import PrismWeb.Drawings

  alias Phoenix.LiveView.JS

  @doc """
  What the door lists for `query`: the person's own cards first, by name,
  then what is shared with them, each one whose words hold `query`.
  """
  @spec items([map()], [map()], MapSet.t(), String.t()) :: [map()]
  def items(tinctures, shared, new, query) do
    needle = query |> String.trim() |> String.downcase()

    own =
      for card <- Enum.sort_by(tinctures, &String.downcase(&1.name)) do
        %{
          key: card.id,
          name: card.name,
          words: own_words(card),
          icon_url: card.icon_url,
          icon_emoji: card.icon_emoji,
          new: MapSet.member?(new, card.id),
          press: JS.push("door_open", value: %{tincture: card.id, from: "dock"})
        }
      end

    theirs =
      for share <- shared do
        %{
          key: share.id,
          name: share.name,
          words: share.owner_name <> "'s",
          icon_url: nil,
          icon_emoji: nil,
          new: false,
          press: JS.push("open_visit", value: %{share: share.id, from: "dock"})
        }
      end

    Enum.filter(own ++ theirs, &holds?(&1, needle))
  end

  # A card's title is its manifest's description, or its name again.
  defp own_words(%{tagline: tagline}) when is_binary(tagline) and tagline != "", do: tagline
  defp own_words(%{title: title, name: name}) when is_binary(title) and title != name, do: title
  defp own_words(_card), do: nil

  defp holds?(_item, ""), do: true

  defp holds?(item, needle),
    do: Enum.any?([item.name, item.words], &(is_binary(&1) and String.downcase(&1) =~ needle))

  attr(:tinctures, :list, required: true)
  attr(:shared, :list, required: true)
  attr(:new, :any, required: true)
  attr(:query, :string, required: true)

  def door(assigns) do
    assigns =
      assigns
      |> assign(:items, items(assigns.tinctures, assigns.shared, assigns.new, assigns.query))
      |> assign(:none, assigns.tinctures == [] and assigns.shared == [])

    ~H"""
    <div
      id="shell-door"
      popover
      phx-hook="Door"
      aria-label="Tinctures"
      data-door-shared={@shared != []}
      class="door"
    >
      <header>
        <h2>Tinctures</h2>
        <button
          type="button"
          popovertarget="shell-door"
          popovertargetaction="hide"
          aria-label="Close"
          title="Close (Esc)"
          class="icon-button"
        >
          <.icon name="close" />
        </button>
        <form id="shell-door-search" phx-change="door_search" phx-submit="door_search">
          <.icon name="search" />
          <input
            type="search"
            name="query"
            value={@query}
            placeholder="Search tinctures"
            aria-label="Search tinctures"
            autocomplete="off"
            phx-debounce="100"
          />
        </form>
      </header>
      <div :if={@none} data-door="empty" class="door-empty">
        <h3>Nothing here yet.</h3>
        <p>Ask Aqua to build a tincture and it shows here.</p>
        <.button popovertarget="shell-door" popovertargetaction="hide" phx-click="door_ask_aqua">
          Ask Aqua
        </.button>
        <.bath class="door-bath" />
      </div>
      <p :if={not @none and @items == []} data-door="no-match" class="door-none">
        Nothing matches “{String.trim(@query)}”.
      </p>
      <ul :if={@items != []}>
        <li :for={item <- @items}>
          <button
            type="button"
            popovertarget="shell-door"
            popovertargetaction="hide"
            phx-click={item.press}
            data-door-item={item.key}
            title={item.name}
          >
            <span class="door-icon" aria-hidden="true">
              <img :if={item.icon_url} src={item.icon_url} alt="" />
              <span :if={!item.icon_url && item.icon_emoji}>{item.icon_emoji}</span>
              <.flask :if={!item.icon_url && !item.icon_emoji} name={item.name} />
            </span>
            <span class="door-name">{item.name}</span>
            <span :if={item.new} data-door-new class="door-new"><.new_star /> New</span>
            <span :if={item.words} class="door-words">{item.words}</span>
          </button>
        </li>
      </ul>
    </div>
    """
  end
end
