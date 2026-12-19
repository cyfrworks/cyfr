# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Sparkle do
  @moduledoc """
  The fizz that says a reply is on its way: three bubbles that rise and pop
  at a thread's foot, where the reply will stand, from the turn's start
  until it writes or takes a step up. `assets/css/sparkle.css` holds how it
  moves. It says nothing to a screen reader: the words beside it do.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  attr :id, :string, required: true

  @doc """
  The fizz, moving while it is in sight: `data-out` says it is not, which
  its hook sets and a patch leaves alone.
  """
  def fizz(assigns) do
    ~H"""
    <svg
      id={@id}
      class="sparkle"
      viewBox="-10 -14 20 24"
      phx-hook="Brew"
      phx-mounted={JS.ignore_attributes(["data-out"])}
      aria-hidden="true"
    >
      <%!-- A ring with a glint, and two small bubbles above it. Each part
            moves from its own place, so the place is its group's. --%>
      <g transform="translate(-2 4)">
        <g fill="none" stroke="var(--color-wait)">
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
    """
  end
end
