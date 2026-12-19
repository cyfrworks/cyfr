# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Sparkle do
  @moduledoc """
  The mark that something waits for the person, or is new to them. It
  stands still beside the words that say what (`waits/1`), and on the
  corner of a thread's or a door's icon, whose row's words say it, it
  moves now and then (`sparkle/1`): `assets/css/sparkle.css` holds how, and
  the panel's clock (`assets/js/aqua_panel/sparkle.js`) when. It says
  nothing to a screen reader.

  Its drawing is `@mark` and `@small` alone.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  # The mark, some 19 units across about its middle, and its small kin,
  # some 6, which it lands among and lets go of.
  @mark "M-.45 -9.08C-.23 -9.59 .3 -9.91 .86 -9.86C1.42 -9.81 1.89 -9.41 2.02 -8.86C2.46 -6.92 2.55 -4.69 3.77 -3.28C4.88 -2.01 6.74 -1.42 8.41 -.75C8.97 -.52 9.32 .04 9.28 .65C9.24 1.25 8.81 1.76 8.22 1.91C6.43 2.36 4.42 2.56 3.09 3.68C1.65 4.88 1.08 6.99 .27 8.81C.05 9.31 -.46 9.6 -1 9.55C-1.54 9.49 -1.98 9.09 -2.1 8.56C-2.49 6.71 -2.76 4.65 -3.91 3.28C-4.92 2.07 -6.62 1.44 -8.17 .81C-8.76 .58 -9.12 -.01 -9.08 -.63C-9.03 -1.26 -8.59 -1.79 -7.98 -1.94C-6.29 -2.36 -4.36 -2.51 -3.12 -3.58C-1.64 -4.87 -1.26 -7.16 -.45 -9.08Z"
  @small "M-.2 -2.83C-.11 -3.03 .11 -3.16 .33 -3.13C.55 -3.11 .74 -2.94 .78 -2.72C.91 -2.13 .84 -1.42 1.2 -.98C1.49 -.62 2.01 -.49 2.44 -.3C2.67 -.2 2.81 .04 2.78 .29C2.76 .54 2.57 .75 2.33 .8C1.85 .9 1.29 .86 .93 1.15C.5 1.5 .4 2.16 .15 2.69C.06 2.89 -.15 3 -.37 2.98C-.58 2.95 -.75 2.79 -.8 2.58C-.9 2.02 -.92 1.39 -1.25 .97C-1.51 .64 -1.98 .49 -2.39 .3C-2.62 .2 -2.76 -.04 -2.73 -.29C-2.71 -.54 -2.52 -.74 -2.28 -.79C-1.82 -.89 -1.28 -.87 -.93 -1.15C-.48 -1.52 -.45 -2.26 -.2 -2.83Z"
  @dot "M-.15 -1.65C.85 -1.72 1.62 -.95 1.6 .05C1.57 1.05 .8 1.7 -.15 1.62C-1.1 1.55 -1.66 .85 -1.6 -.12C-1.55 -.95 -1 -1.58 -.15 -1.65Z"

  attr :class, :any, default: "h-[18px] w-[18px]"

  @doc "The mark, still, beside its words."
  def waits(assigns) do
    assigns = assign(assigns, :mark, @mark)

    ~H"""
    <svg class={[@class, "shrink-0 overflow-visible"]} viewBox="-10 -10 20 20" aria-hidden="true">
      <path d={@mark} fill="var(--color-wait)" />
    </svg>
    """
  end

  # What it lands among, small ones and gold dots, each with where it
  # flies, where it falls and when it leaves; and the two it lets go of on
  # its turn.
  @shower [
    {:small, "--x:-18px;--y:-9px;--x2:-25px;--y2:15px;--at:0ms"},
    {:dot, "--x:-12px;--y:-15px;--x2:-17px;--y2:21px;--at:60ms"},
    {:small, "--x:-5px;--y:-17px;--x2:-8px;--y2:25px;--at:20ms"},
    {:dot, "--x:3px;--y:-18px;--x2:4px;--y2:24px;--at:90ms"},
    {:small, "--x:9px;--y:-15px;--x2:9px;--y2:23px;--at:40ms"},
    {:dot, "--x:13px;--y:-8px;--x2:12px;--y2:16px;--at:110ms"},
    {:dot, "--x:-9px;--y:-8px;--x2:-12px;--y2:28px;--at:170ms"},
    {:small, "--x:6px;--y:-9px;--x2:6px;--y2:28px;--at:210ms"}
  ]
  @drift [
    {:small, "--x:6px;--x2:3px;--at:500ms"},
    {:dot, "--x:-5px;--x2:-1px;--at:1100ms"}
  ]

  attr :id, :string, required: true

  @doc """
  The mark on the corner of an icon. `data-moves` says it moves, which the
  clock sets and a patch leaves alone; without it the mark is still.
  """
  def sparkle(assigns) do
    assigns = assign(assigns, mark: @mark, shower: @shower, drift: @drift)

    ~H"""
    <span
      id={@id}
      class="sparkle"
      data-sparkle
      phx-mounted={JS.ignore_attributes(["data-moves"])}
      aria-hidden="true"
    >
      <svg viewBox="-20 -20 40 40">
        <g :for={{kind, flight} <- @shower} class="sparkle-shower" style={flight}>
          <.grain kind={kind} />
        </g>
        <g :for={{kind, flight} <- @drift} class="sparkle-drift" style={flight}>
          <.grain kind={kind} />
        </g>
        <path class="sparkle-mark" d={@mark} fill="var(--color-wait)" />
      </svg>
    </span>
    """
  end

  defp grain(%{kind: :small} = assigns) do
    assigns = assign(assigns, :small, @small)

    ~H"""
    <path d={@small} fill="var(--color-wait)" />
    """
  end

  defp grain(assigns) do
    assigns = assign(assigns, :dot, @dot)

    ~H"""
    <path d={@dot} fill="var(--yuzu)" />
    """
  end
end
