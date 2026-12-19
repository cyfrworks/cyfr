# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Sparkle do
  @moduledoc """
  The mark that something waits for the person, or is new to them: a fizz
  of three bubbles on their way up. It stands still beside the words that
  say what (`waits/1`), and on the corner of a thread's or a door's icon,
  whose row's words say it, it moves now and then (`sparkle/1`):
  `assets/css/sparkle.css` holds how, and the panel's clock
  (`assets/js/aqua_panel/sparkle.js`) when. It says nothing to a screen
  reader.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  attr :class, :any, default: "h-[18px] w-[18px]"

  @doc "The mark, still, beside its words."
  def waits(assigns) do
    ~H"""
    <svg class={[@class, "shrink-0 overflow-visible"]} viewBox="-10 -10 20 20" aria-hidden="true">
      <.fizz />
    </svg>
    """
  end

  # The five bubbles an arrival brings, each its size and its flight: where
  # it sets out, where it passes, where it pops, for how long and after what.
  @arrival [
    {1.5, "--x0:-3px;--x1:-3.8px;--x:-7px;--y:-13px;--for:820ms;--at:0ms"},
    {1.9, "--x0:2px;--x1:2.6px;--x:5px;--y:-17px;--for:960ms;--at:90ms"},
    {1.3, "--x0:-1px;--x1:-1.2px;--x:-2px;--y:-19px;--for:1000ms;--at:220ms"},
    {1.4, "--x0:4px;--x1:4.8px;--x:8px;--y:-11px;--for:860ms;--at:330ms"},
    {1.7, "--x0:0px;--x1:.4px;--x:2px;--y:-15px;--for:980ms;--at:480ms"}
  ]

  attr :id, :string, required: true

  @doc """
  The mark on the corner of an icon. `data-moves` says it moves, which the
  clock sets and a patch leaves alone; without it the mark is still.
  """
  def sparkle(assigns) do
    assigns = assign(assigns, :arrival, @arrival)

    ~H"""
    <span
      id={@id}
      class="sparkle"
      data-sparkle
      phx-mounted={JS.ignore_attributes(["data-moves"])}
      aria-hidden="true"
    >
      <svg viewBox="-20 -20 40 40">
        <circle
          :for={{r, flight} <- @arrival}
          class="sparkle-rise"
          style={flight}
          r={r}
          fill="var(--color-wait)"
        />
        <.fizz />
        <g transform="translate(2.1 -13.6)">
          <path
            class="sparkle-pop"
            d="M-.33 -1.87L-.59 -3.35M1.65 -.95L2.94 -1.7M-1.87 -.33L-3.35 -.59"
            fill="none"
            stroke="var(--color-wait)"
            stroke-width="1.3"
            stroke-linecap="round"
          />
        </g>
      </svg>
    </span>
    """
  end

  # A ring with a glint, and two small bubbles above it. Each part moves
  # from its own place, so the place is its group's.
  defp fizz(assigns) do
    ~H"""
    <g transform="translate(-2 4)">
      <g class="sparkle-ring" fill="none" stroke="var(--color-wait)">
        <circle r="3.85" stroke-width="1.9" />
        <path
          class="sparkle-glint"
          d="M-1.5 0A1.5 1.5 0 0 1 0 -1.5"
          stroke-width="1.2"
          stroke-linecap="round"
        />
      </g>
    </g>
    <g transform="translate(4.6 -2.2)">
      <circle class="sparkle-near" r="2.2" fill="var(--color-wait)" />
    </g>
    <g transform="translate(.9 -6.6)">
      <circle class="sparkle-far" r="1.5" fill="var(--color-wait)" />
    </g>
    """
  end
end
