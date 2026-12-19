# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Drawings do
  @moduledoc """
  Everything Prism draws by hand: its line icons (`icon/1`), the capybara
  that is Aqua (`aqua/1`, `bath/1`), the flask a tincture wears when it
  ships no icon of its own (`flask/1`), and the marks that say something:
  a gold star, that something waits for the person (`waits/1`, and on a
  thread's icon `sparkle/1`, which moves now and then), and a flat purple
  one, that a tincture is new (`new_star/1`). Aqua at work is neither: it is
  bubbles (`bubbles/1`).

  Each is an inline SVG in the colours of `assets/css/app.css`, so it
  follows light and dark. None says anything to a screen reader: the words
  beside it do. Aqua's face stands beside every reply of a thread, so its
  shape is in the document once (`shapes/1`, the root layouts') and each
  face uses it.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  # The icons, each one path on a 24-unit grid, drawn with a round stroke.
  @icons %{
    "alert" =>
      "M10 4.5C6.2 5.3 3.9 8.8 4.3 12.5C4.7 16.6 8 19.7 12.1 19.7C16.4 19.7 19.8 16.2 19.7 12C19.6 8.3 17.1 5.2 13.5 4.5M12 8.2V12.9M12 16H12.01",
    "back" => "M14.6 5.6L8.3 12L14.7 18.3",
    "book" =>
      "M9 4.5H17C18 4.5 18.6 5.1 18.6 6V19.5H7.7C6.3 19.5 5.4 18.7 5.4 17.4V6.6C5.4 5.5 6 4.8 6.8 4.6M5.6 17C5.8 16.1 6.5 15.6 7.6 15.6H18.4",
    "box" =>
      "m20.25 7.5-.625 10.632a2.25 2.25 0 0 1-2.247 2.118H6.622a2.25 2.25 0 0 1-2.247-2.118L3.75 7.5M10 11.25h4M3.375 7.5h17.25c.621 0 1.125-.504 1.125-1.125v-1.5c0-.621-.504-1.125-1.125-1.125H3.375c-.621 0-1.125.504-1.125 1.125v1.5c0 .621.504 1.125 1.125 1.125Z",
    "brush" =>
      "M13.5 13.8L19.5 5.3C19.9 4.6 19.1 3.9 18.5 4.4L10.6 11.2M13.5 13.8C12.9 12.6 11.9 11.6 10.6 11.2C8.4 11.6 7.9 13.4 7.7 15C7.5 16.7 6.6 17.8 4.6 18.2C6.5 20 9.7 20.2 11.7 18.6C13.2 17.4 13.9 15.6 13.5 13.8",
    "bulb" =>
      "M12 18v-5.25m0 0a6.01 6.01 0 0 0 1.5-.189m-1.5.189a6.01 6.01 0 0 1-1.5-.189m3.75 7.478a12.06 12.06 0 0 1-4.5 0m3.75 2.383a14.406 14.406 0 0 1-3 0M14.25 18v-.192c0-.983.658-1.823 1.508-2.316a7.5 7.5 0 1 0-7.517 0c.85.493 1.509 1.333 1.509 2.316V18",
    "chat" =>
      "M6.2 15.6C4.8 14.4 4 12.9 4 11.2C4 7.3 7.4 4.6 12 4.5C16.7 4.4 20.1 7.2 20 11.2C19.9 15.2 16.4 17.8 12.2 17.8C11.2 17.8 10.3 17.7 9.5 17.5L5.7 19.5M8.7 11.3H8.71M12 11.3H12.01M15.3 11.3H15.31",
    "check" => "M5 12.7L9.7 17.3L19 7.3",
    "clip" =>
      "M18.9 11.3L12.3 17.9C10.4 19.8 7.6 19.9 5.9 18.2C4.2 16.5 4.3 13.8 6.2 11.9L12.8 5.3C14.1 4 16 3.9 17.2 5.1C18.4 6.3 18.3 8.2 17 9.5L10.6 15.8C9.9 16.5 9 16.5 8.5 16C8 15.5 8 14.6 8.7 13.9L13.8 8.9",
    "clipboard" =>
      "M9 5.2H7.2C6 5.2 5.2 6 5.2 7.2V18.4C5.2 19.6 6 20.4 7.2 20.4H16.8C18 20.4 18.8 19.6 18.8 18.4V7.2C18.8 6 18 5.2 16.8 5.2H15M9.2 3.7H14.8V6.8H9.2ZM9 13.3L11.2 15.5L15.2 11",
    "clock" =>
      "M8.7 4.9C4.8 6.3 3.3 10.2 4.5 13.9C5.7 17.7 9.5 20 13.3 19.3C17.2 18.6 20 15.2 19.9 11.5C19.7 7.4 16.2 4.1 12 4.2M12.1 8.2V12.4L14.9 14.2",
    "close" => "M6.5 6.7L17.5 17.5M17.4 6.6L6.6 17.4",
    "cog" =>
      "M13.94 6.16L14.33 6.1L14.96 5.61L15.78 4.89L16.4 4.75L16.85 4.93L17.25 5.19L17.62 5.5L17.95 5.86L18.14 6.33L17.91 7.13L17.36 8.07L17.22 8.61L17.31 8.95L17.45 9.27L17.6 9.57L17.77 9.88L18.07 10.15L18.84 10.32L19.91 10.53L20.41 10.92L20.56 11.38L20.6 11.86L20.59 12.35L20.51 12.82L20.26 13.27L19.49 13.59L18.42 13.74L17.91 13.96L17.69 14.25L17.54 14.56L17.39 14.87L17.26 15.19L17.23 15.59L17.58 16.3L18.09 17.27L18.09 17.9L17.82 18.3L17.47 18.64L17.08 18.93L16.66 19.17L16.16 19.25L15.43 18.84L14.64 18.1L14.15 17.84L13.79 17.86L13.45 17.93L13.12 18L12.78 18.1L12.46 18.33L12.11 19.04L11.68 20.04L11.18 20.44L10.7 20.48L10.22 20.41L9.75 20.29L9.3 20.11L8.92 19.77L8.79 18.95L8.88 17.87L8.77 17.32L8.54 17.05L8.27 16.83L8 16.62L7.72 16.42L7.34 16.3L6.56 16.48L5.51 16.76L4.89 16.62L4.56 16.27L4.31 15.85L4.11 15.41L3.97 14.95L4.01 14.44L4.56 13.82L5.46 13.22L5.83 12.79L5.89 12.44L5.9 12.1L5.9 11.75L5.88 11.41L5.73 11.04L5.11 10.54L4.23 9.89L3.96 9.33L4.02 8.84L4.19 8.39L4.41 7.96L4.69 7.57L5.11 7.27L5.94 7.32L6.97 7.65L7.53 7.67L7.85 7.5L8.12 7.29L8.39 7.08L8.65 6.85L8.84 6.5L8.84 5.7L8.8 4.61L9.07 4.04L9.5 3.8L9.95 3.65L10.43 3.55L10.91 3.52L11.4 3.66L11.88 4.35L12.27 5.35M14.9 12.2C14.8 13.8 13.5 14.9 12 14.9C10.4 14.9 9.1 13.6 9.1 12C9.1 10.4 10.4 9.1 12 9.1C12.9 9.1 13.7 9.5 14.2 10.1",
    "copy" =>
      "M8.9 10.8V18.2C8.9 19.3 9.6 20 10.7 20H17C18.1 20 18.9 19.3 18.9 18.2V10.7C18.9 9.6 18.1 8.9 17 8.9H11M5.9 15.1H5.7C4.7 15.1 4.1 14.4 4.1 13.4V5.9C4.1 4.8 4.8 4.1 5.9 4.1H12.8C13.8 4.1 14.5 4.7 14.6 5.7",
    "cube" => "M14 5L19 7.7V16.1L12 20.1L5 16.1V7.7L12 3.9M5.3 8L12 11.8L18.7 8M12 12V19.8",
    "device" =>
      "M9.6 3.8H15.2C16.5 3.8 17.3 4.6 17.3 5.9V18.1C17.3 19.4 16.5 20.2 15.2 20.2H8.8C7.5 20.2 6.7 19.4 6.7 18.1V5.9C6.7 5.1 7 4.5 7.5 4.2M10.9 17.2H13.1",
    "document" =>
      "M13.5 3.9H8C6.7 3.9 5.9 4.7 5.9 6V18C5.9 19.3 6.7 20.1 8 20.1H16C17.3 20.1 18.1 19.3 18.1 18V8.6L13.6 4V8.6H17.5",
    "dots" => "M6 12H6.01M12 12H12.01M18 12H18.01",
    "flag" =>
      "M3 3v1.5M3 21v-6m0 0 2.77-.693a9 9 0 0 1 6.208.682l.108.054a9 9 0 0 0 6.086.71l3.114-.732a48.524 48.524 0 0 1-.005-10.499l-3.11.732a9 9 0 0 1-6.085-.711l-.108-.054a9 9 0 0 0-6.208-.682L3 4.5M3 15V4.5",
    "flask" =>
      "M9.9 3.8V8.7C6.9 9.8 5 12.2 5 15.2C5 18.4 7.9 20.4 12 20.4C16.1 20.4 19 18.4 19 15.2C19 13.1 18.1 11.3 16.5 10.1M14.1 3.8V8.7M8.4 3.7H15.6M7.7 15C9.2 14 10.4 15.9 12.1 15C13.6 14.2 14.7 15.7 16.3 15",
    "folder" =>
      "M7.2 19H17.8C19.1 19 19.9 18.2 19.9 17V9.8C19.9 8.6 19.1 7.8 17.9 7.8H12.5L10.7 5.5C10.5 5.2 10.1 5 9.7 5H6.2C4.9 5 4.1 5.8 4.1 7V17C4.1 17.7 4.4 18.3 4.9 18.6",
    "history" => "M4 6v5h5M4 11a8.2 8.2 0 1 1 .6 5M12 8v5l3 1",
    "key" =>
      "M10 11.7C8.5 11 6.8 11.3 5.6 12.5C4 14.1 4 16.6 5.5 18.2C7.1 19.8 9.7 19.9 11.3 18.3C12.8 16.8 12.9 14.5 11.7 12.8L19.3 4.9M16.2 8L18.7 10.3",
    "link" =>
      "M10.2 13.6C11.6 15.3 13.9 15.4 15.5 13.9L18.5 10.9C20 9.4 20 7.1 18.6 5.7C17.2 4.3 14.9 4.3 13.4 5.8L12.1 7.1M13.9 10.5C12.5 8.7 10.2 8.6 8.6 10.1L5.6 13.1C4.1 14.6 4.1 16.9 5.5 18.3C6.9 19.7 9.2 19.7 10.7 18.2L11.9 17",
    "lock" =>
      "M7.6 10.5V8.2C7.6 5.7 9.4 4 12 4C14.6 4 16.4 5.7 16.4 8.2V10.5M9 10.6H16.8C18.1 10.6 18.9 11.4 18.9 12.7V17.9C18.9 19.2 18.1 20 16.8 20H7.2C5.9 20 5.1 19.2 5.1 17.9V12.7C5.1 11.7 5.6 11 6.4 10.7M12 14.2V16.4",
    "logout" =>
      "M8.25 9V5.25A2.25 2.25 0 0 1 10.5 3h6a2.25 2.25 0 0 1 2.25 2.25v13.5A2.25 2.25 0 0 1 16.5 21h-6a2.25 2.25 0 0 1-2.25-2.25V15m-3 0-3-3m0 0 3-3m-3 3H15",
    "mark" => "M3 18 11 4q1-1.8 2 0l8 14q1 2-1 2H4q-2 0-1-2ZM7 12h10m-5 8 5-8m-10 0 5 8",
    "minimise" => "M5.5 17.5H18.5",
    "pin" =>
      "M8.3 5H17C18.7 5 19.9 6.1 19.9 7.7V16.4C19.9 18 18.8 19 17.2 19H6.9C5.2 19 4.1 18 4.1 16.4V7.6C4.1 6.5 4.6 5.7 5.5 5.3M9.6 8.2V15.9",
    "play" =>
      "M12 7.5L9 5.8C8 5.2 7 5.9 7 7V17C7 18.1 8 18.7 9 18.1L17.5 13.2C18.4 12.6 18.4 11.4 17.5 10.9L14.5 9",
    "plug" =>
      "M9.2 3.9V7.9M14.8 3.9V7.9M9.5 8.1H17.5V11.5C17.5 14.6 15.2 16.8 12 16.8C8.8 16.8 6.5 14.6 6.5 11.5V8.2M12 17V20.4",
    "plus" => "M12 5.2V18.9M5.1 12.1H18.9",
    "right" => "M9.5 5.7L15.8 12L9.4 18.3",
    "search" =>
      "M13.9 17.1C13.1 17.5 12.3 17.7 11.4 17.7C7.7 17.8 4.7 15 4.6 11.3C4.5 7.6 7.4 4.7 11.2 4.6C14.9 4.5 17.9 7.4 18.1 11C18.2 12.9 17.5 14.6 16.2 15.9L20 19.8",
    "send" => "M12 19V5m-7 7 7-7 7 7",
    "shelf" =>
      "M5 4.8H9.5V19.2H5ZM9.7 7.2H13.7V19.2H9.7M14.3 8.3L17.8 7.2L20.6 18L17 19.2L15 12M5.2 8.5H9.2",
    "shield" =>
      "M9.5 4.8L12 3.9L18.6 6.3V11.5C18.6 15.5 16 18.6 12 20.2C8 18.6 5.4 15.5 5.4 11.5V6.3L7 5.7M9.2 12L11.3 14.1L15 10.2",
    "sliders" =>
      "M4.5 7.6H10.9M15.5 7.4H19.5M4.5 16.5H8.3M12.9 16.5H19.5M15.2 7.5A2.1 2.1 0 1 1 13.9 5.55M12.6 16.5A2.1 2.1 0 1 1 11.3 14.55",
    "terminal" =>
      "M8.2 4.9H17.5C19 4.9 19.9 5.8 19.9 7.2V16.8C19.9 18.2 19 19.1 17.5 19.1H6.5C5 19.1 4.1 18.2 4.1 16.8V7.2C4.1 6.3 4.5 5.6 5.2 5.2M8 9.5L10.8 12L8 14.6M13 14.8H16",
    "user" =>
      "M14.2 11.3C13.6 11.8 12.8 12 12 12C9.9 12 8.4 10.4 8.4 8.3C8.4 6.1 9.9 4.5 12 4.5C14.1 4.5 15.6 6.1 15.6 8.3M5.3 19.5C5.6 16.4 8.3 14.6 12 14.6C15.7 14.6 18.4 16.4 18.7 19.5",
    "users" =>
      "M11 11.2C10.5 11.6 9.8 11.8 9.1 11.8C7.2 11.8 5.9 10.4 5.9 8.5C5.9 6.6 7.2 5.2 9.1 5.2C11 5.2 12.3 6.6 12.3 8.5M3.5 18.8C3.7 16 6 14.3 9.1 14.3C12.2 14.3 14.5 16 14.7 18.8M15.2 5.5C16.9 5.6 18.1 6.9 18.1 8.6C18.1 10.2 17 11.5 15.5 11.7M17.2 14.5C19.1 15.1 20.4 16.6 20.6 18.8",
    "wrench" =>
      "M14.8 4.7C12.3 5.1 10.9 7.6 11.8 10L4.8 17C4 17.8 4 18.9 4.7 19.5C5.3 20.1 6.4 20.1 7.1 19.4L14.2 12.3C16.7 13.1 19.2 11.5 19.5 8.9L16.9 10L14.3 7.5L15.5 4.9"
  }

  @doc "The names `icon/1` draws."
  @spec icons() :: [String.t()]
  def icons, do: Map.keys(@icons)

  attr :name, :string, required: true
  attr :class, :any, default: "h-5 w-5"

  def icon(assigns) do
    assigns = assign(assigns, :d, Map.fetch!(@icons, assigns.name))

    ~H"""
    <svg
      class={@class}
      aria-hidden="true"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width={if @name == "dots", do: "2.8", else: "1.8"}
      stroke-linecap="round"
      stroke-linejoin="round"
    >
      <path d={@d} />
    </svg>
    """
  end

  @doc "The shapes drawn many times over, once in a document."
  def shapes(assigns) do
    ~H"""
    <svg class="absolute" width="0" height="0" aria-hidden="true">
      <symbol id="aqua-face" viewBox="36 30 122 122">
        <path
          d="M44 152C41 132 44 112 51 94C55 84.5 58 75 61.5 66.5C58.5 60.5 60.2 54.8 64.8 54.6C68.6 54.5 70.5 58 71.5 62C80 59.5 88 58.3 97 58.3C107 58.3 118 59.5 127 63C135 73 138.5 83 142.5 94C150 112 153 132 150 152Z"
          fill="var(--cap-fur)"
          stroke="var(--cap-line)"
          stroke-width="6.5"
          stroke-linejoin="round"
        />
        <circle cx="70" cy="90" r="5" fill="var(--cap-line)" />
        <circle cx="124.5" cy="90" r="5" fill="var(--cap-line)" />
        <path
          d="M84 97C91 92.5 103.5 92.5 110.5 97C114.5 104 115.5 113 113.5 121C110 131 104 134.5 97.2 134.5C90.5 134.5 84.5 131 81 121C79 113 80 104 84 97Z"
          fill="var(--cap-snout)"
        />
        <path
          d="M97.25 106V121M91.5 127L97.25 121.3L103 127"
          fill="none"
          stroke="var(--cap-line)"
          stroke-width="5"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
        <g transform="translate(-19 -5.5) scale(1.08)">
          <path
            d="M106.3 52.6C110.5 56.5 115.5 58.6 119.8 58.7C123.6 50.6 131 44.6 141.5 44C150.5 43.6 155 48.2 154.4 53.6C153.9 58 151.6 60 149.6 59.3C147.6 58.6 147.5 55.2 145.6 55C143.6 54.9 143 58 142.2 62C141.3 66 140 68.7 138 70.5C141.8 74 145 78 147 81.6C144.5 82.7 140.5 82 136.5 80.2C130.5 76.6 123.5 73.8 116 71.7C109.8 69.3 106.9 62 106.3 52.6Z"
            fill="var(--hat)"
            stroke="var(--hat-line)"
            stroke-width="4"
            stroke-linejoin="round"
          />
          <path
            d="M119.8 58.7C127 61 133 65 138 70.5"
            fill="none"
            stroke="var(--hat-line)"
            stroke-width="5.6"
            stroke-linecap="round"
          />
        </g>
      </symbol>
    </svg>
    """
  end

  attr :class, :any, default: "h-7 w-7"

  @doc "Aqua's face."
  def aqua(assigns) do
    ~H"""
    <svg class={[@class, "shrink-0"]} aria-hidden="true"><use href="#aqua-face" /></svg>
    """
  end

  # Each flask: its liquid, its glass, and two bubbles in it.
  @flasks [
    {"M8 23.5C11 21.7 14 25 17.5 23.5C21 22 25 25.2 32 23.4C33.4 30.5 28 34.5 20 34.5C12 34.5 6.6 30.5 8 23.5Z",
     "M15.5 6.5V14.5C10.5 16.4 7.5 20.5 7.5 25.5C7.5 31.5 12.6 35 20 35C27.4 35 32.5 31.5 32.5 25.5C32.5 20.5 29.5 16.4 24.5 14.5V6.5M13.2 6.3H26.8",
     [{16.5, 28.5}, {22.5, 26}]},
    {"M14.3 19.5C17 17.8 19 20.8 22 19.5C23.5 18.8 24.5 19 25.7 19.6V29.5C25.7 32.8 23.5 34.8 20 34.8C16.5 34.8 14.3 32.8 14.3 29.5Z",
     "M14 7V29.5C14 33 16.3 35.2 20 35.2C23.7 35.2 26 33 26 29.5V7M11.5 6.8H28.5",
     [{19, 28.5}, {22, 26}]},
    {"M9.3 21C13 19 16 22.5 20 20.8C24 19.3 27 21.8 30.7 20.6V29.8C30.7 32.8 29 34.5 26 34.5H14C11 34.5 9.3 32.8 9.3 29.8Z",
     "M14.5 6.5V11.5C10.7 12.6 9 14.8 9 18V29.8C9 33 10.8 34.8 14 34.8H26C29.2 34.8 31 33 31 29.8V18C31 14.8 29.3 12.6 25.5 11.5V6.5M12.5 6.3H27.5",
     [{16.5, 28.5}, {22.5, 26}]}
  ]

  attr :name, :string, required: true
  attr :class, :any, default: "h-full w-full"

  @doc "The flask of a tincture that ships no icon: the same one for a name each time."
  def flask(assigns) do
    {liquid, glass, bubbles} =
      Enum.at(@flasks, :erlang.phash2(assigns.name, length(@flasks)))

    assigns =
      assign(assigns,
        liquid: liquid,
        glass: glass,
        bubbles: bubbles,
        colour: "var(--liquid-#{:erlang.phash2({:liquid, assigns.name}, 4) + 1})"
      )

    ~H"""
    <svg class={@class} viewBox="0 0 40 40" aria-hidden="true">
      <path d={@liquid} fill={@colour} />
      <path
        d={@glass}
        fill="none"
        stroke="var(--drawn-line)"
        stroke-width="2.2"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
      <circle
        :for={{{x, y}, at} <- Enum.with_index(@bubbles)}
        cx={x}
        cy={y}
        r={1.3 - at * 0.3}
        fill="var(--bubble)"
      />
    </svg>
    """
  end

  # The one star of the look, round and flat, about its middle: each size
  # drawn for itself. What it says is its colour: gold waits, purple is new.
  @stars %{
    whole:
      "M-.45 -9.08C-.23 -9.59 .3 -9.91 .86 -9.86C1.42 -9.81 1.89 -9.41 2.02 -8.86C2.46 -6.92 2.55 -4.69 3.77 -3.28C4.88 -2.01 6.74 -1.42 8.41 -.75C8.97 -.52 9.32 .04 9.28 .65C9.24 1.25 8.81 1.76 8.22 1.91C6.43 2.36 4.42 2.56 3.09 3.68C1.65 4.88 1.08 6.99 .27 8.81C.05 9.31 -.46 9.6 -1 9.55C-1.54 9.49 -1.98 9.09 -2.1 8.56C-2.49 6.71 -2.76 4.65 -3.91 3.28C-4.92 2.07 -6.62 1.44 -8.17 .81C-8.76 .58 -9.12 -.01 -9.08 -.63C-9.03 -1.26 -8.59 -1.79 -7.98 -1.94C-6.29 -2.36 -4.36 -2.51 -3.12 -3.58C-1.64 -4.87 -1.26 -7.16 -.45 -9.08Z",
    mid:
      "M-1.45 -5.17C-1.38 -5.54 -1.08 -5.81 -.72 -5.86C-.35 -5.9 -0 -5.71 .15 -5.37C.67 -4.28 .91 -2.93 1.79 -2.21C2.5 -1.64 3.57 -1.59 4.52 -1.38C4.93 -1.3 5.23 -.96 5.27 -.55C5.31 -.14 5.09 .25 4.71 .41C3.79 .82 2.68 1.01 2.07 1.74C1.38 2.55 1.45 3.85 1.2 4.96C1.12 5.3 .83 5.55 .49 5.58C.14 5.61 -.18 5.41 -.32 5.09C-.75 4.07 -1.06 2.89 -1.86 2.22C-2.55 1.65 -3.55 1.45 -4.47 1.22C-4.87 1.12 -5.16 .77 -5.19 .36C-5.22 -.05 -4.98 -.43 -4.6 -.58C-3.71 -.94 -2.63 -1.09 -2.04 -1.77C-1.31 -2.61 -1.67 -4.02 -1.45 -5.17Z",
    small:
      "M.13 -3.9C.26 -4.14 .54 -4.27 .82 -4.22C1.1 -4.17 1.31 -3.94 1.34 -3.66C1.45 -2.82 1.22 -1.83 1.68 -1.18C2.05 -.65 2.77 -.42 3.37 -.1C3.65 .05 3.8 .35 3.74 .66C3.69 .97 3.44 1.2 3.13 1.25C2.43 1.35 1.64 1.25 1.09 1.62C.44 2.06 .23 2.99 -.19 3.71C-.32 3.95 -.59 4.07 -.85 4.01C-1.12 3.95 -1.31 3.74 -1.34 3.47C-1.42 2.68 -1.32 1.79 -1.74 1.17C-2.08 .67 -2.75 .41 -3.32 .11C-3.6 -.04 -3.75 -.34 -3.69 -.65C-3.64 -.96 -3.39 -1.2 -3.08 -1.24C-2.41 -1.33 -1.64 -1.23 -1.12 -1.6C-.43 -2.08 -.3 -3.12 .13 -3.9Z",
    grain:
      "M-.2 -2.83C-.11 -3.03 .11 -3.16 .33 -3.13C.55 -3.11 .74 -2.94 .78 -2.72C.91 -2.13 .84 -1.42 1.2 -.98C1.49 -.62 2.01 -.49 2.44 -.3C2.67 -.2 2.81 .04 2.78 .29C2.76 .54 2.57 .75 2.33 .8C1.85 .9 1.29 .86 .93 1.15C.5 1.5 .4 2.16 .15 2.69C.06 2.89 -.15 3 -.37 2.98C-.58 2.95 -.75 2.79 -.8 2.58C-.9 2.02 -.92 1.39 -1.25 .97C-1.51 .64 -1.98 .49 -2.39 .3C-2.62 .2 -2.76 -.04 -2.73 -.29C-2.71 -.54 -2.52 -.74 -2.28 -.79C-1.82 -.89 -1.28 -.87 -.93 -1.15C-.48 -1.52 -.45 -2.26 -.2 -2.83Z"
  }

  attr :size, :atom, default: :whole, values: ~w(whole mid small grain)a
  attr :colour, :string, default: "var(--star)"
  attr :rest, :global, include: ~w(transform)

  defp star(assigns) do
    assigns = assign(assigns, :d, Map.fetch!(@stars, assigns.size))

    ~H"""
    <path d={@d} fill={@colour} {@rest} />
    """
  end

  attr :class, :any, default: "h-3.5 w-3.5"

  @doc "The star beside the word New."
  def new_star(assigns) do
    ~H"""
    <svg class={[@class, "shrink-0"]} viewBox="-10 -10 20 20" aria-hidden="true">
      <.star colour="var(--color-magic)" />
    </svg>
    """
  end

  attr :class, :any, default: "h-[18px] w-[18px]"

  @doc """
  The gold star, still: something waits for the person. It stands beside
  the words that say what.
  """
  def waits(assigns) do
    ~H"""
    <svg class={[@class, "shrink-0 overflow-visible"]} viewBox="-10 -10 20 20" aria-hidden="true">
      <.star />
    </svg>
    """
  end

  # The grains of the shower a star lands in, gold and purple in turn, each
  # with where it flies, where it falls and when it leaves; and the two a
  # resting star lets go of (`assets/css/sparkle.css` moves them).
  @shower [
    {:gold, "--x:-18px;--y:-9px;--x2:-25px;--y2:15px;--at:0ms"},
    {:dust, "--x:-12px;--y:-15px;--x2:-17px;--y2:21px;--at:60ms"},
    {:gold, "--x:-5px;--y:-17px;--x2:-8px;--y2:25px;--at:20ms"},
    {:dust, "--x:3px;--y:-18px;--x2:4px;--y2:24px;--at:90ms"},
    {:gold, "--x:9px;--y:-15px;--x2:9px;--y2:23px;--at:40ms"},
    {:dust, "--x:13px;--y:-8px;--x2:12px;--y2:16px;--at:110ms"},
    {:dust, "--x:-9px;--y:-8px;--x2:-12px;--y2:28px;--at:170ms"},
    {:gold, "--x:6px;--y:-9px;--x2:6px;--y2:28px;--at:210ms"}
  ]
  @drift [
    {:gold, "--x:6px;--x2:3px;--at:500ms"},
    {:dust, "--x:-5px;--x2:-1px;--at:1100ms"}
  ]

  attr :id, :string, required: true

  @doc """
  The gold star on the corner of a thread's or a door's icon: it holds
  something new, or something that waits for the person. The words of the
  row say which, and how many. The panel's clock
  (`assets/js/aqua_panel/sparkle.js`) says when it moves, in `data-moves`,
  which a patch leaves alone; without it the star is still.
  """
  def sparkle(assigns) do
    assigns = assign(assigns, shower: @shower, drift: @drift)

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
        <g class="sparkle-star">
          <.star />
        </g>
      </svg>
    </span>
    """
  end

  defp grain(%{kind: :dust} = assigns) do
    ~H"""
    <path
      d="M-.15 -1.65C.85 -1.72 1.62 -.95 1.6 .05C1.57 1.05 .8 1.7 -.15 1.62C-1.1 1.55 -1.66 .85 -1.6 -.12C-1.55 -.95 -1 -1.58 -.15 -1.65Z"
      fill="var(--color-magic)"
    />
    """
  end

  defp grain(assigns) do
    ~H"""
    <.star size={:grain} />
    """
  end

  attr :live, :boolean, default: false

  @doc """
  The bath's bubbles, beside the words that say what Aqua is doing: they
  rise while it works (`live`) and stand still once it is done.
  """
  def bubbles(assigns) do
    ~H"""
    <svg class={["bubbles", @live && "bubbles-live"]} viewBox="0 0 20 20" aria-hidden="true">
      <circle cx="6" cy="12.5" r="3.8" /><circle cx="14.5" cy="7.5" r="3" />
      <circle cx="13.5" cy="16" r="2" />
    </svg>
    """
  end

  attr :class, :any, default: nil

  @doc "Aqua in its bath, with three yuzu: where nothing is made yet."
  def bath(assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 1112 560"
      preserveAspectRatio="xMaxYMax slice"
      aria-hidden="true"
    >
      <g fill="none" stroke="var(--steam)" stroke-width="4" stroke-linecap="round" opacity=".55">
        <path d="M596 300C578 280 612 264 596 240C584 222 606 208 600 190" />
        <path d="M624 250C612 236 634 226 624 210" />
        <path d="M966 306C948 286 982 270 966 246C954 228 976 214 970 196" />
        <path d="M996 256C984 242 1006 232 996 216" />
      </g>
      <g transform="translate(562 78) scale(2.16)">
        <path
          d="M36 200C33 188 33.6 172 37.5 157C41 143.5 47 131.5 50.5 121C45.5 113 46.5 102 51 92.5C55 84.5 58 75 61.5 66.5C58.5 60.5 60.2 55.8 64.3 55.6C67.6 55.5 70 58.5 71 62.5C80 59.5 88 58.3 97 58.3C107 58.3 118 59.5 127 63C135 73 138.5 83 142.5 92.5C147 102 148 113 143.5 121C147 131.5 153 143.5 156.5 157C160.4 172 161 188 158 200Z"
          fill="var(--cap-fur)"
        />
        <g
          stroke="var(--cap-line)"
          stroke-linecap="round"
          stroke-linejoin="round"
          fill="none"
          stroke-width="4.2"
        >
          <path d="M36 200C33 188 33.6 172 37.5 157C41 143.5 47 131.5 50.5 121" />
          <path d="M158 200C161 188 160.4 172 156.5 157C153 143.5 147 131.5 143.5 121" />
          <path d="M57.5 127.5C46 119.5 45.5 104 51 92.5C55 84.5 58 75 61.5 66.5C58.5 60.5 60.2 55.8 64.3 55.6C67.6 55.5 70 58.5 71 62.5C78 60 84 58.9 90 58.6" />
          <path d="M136.5 127.5C148 119.5 148 104 142.5 92.5C139 84.5 137 80 135 74" />
          <path d="M103.5 58.6L109 59.2" />
          <path d="M93.7 56.2L95.3 59.6M100.6 56.2L98.9 59.6" />
          <path d="M65.3 63.5L67 66.2" stroke-width="3.024" />
        </g>
        <g
          stroke="var(--cap-line)"
          stroke-linecap="round"
          stroke-linejoin="round"
          fill="none"
          stroke-width="2.6"
        >
          <path d="M64.4 87.6C66.5 90.2 70.7 90.2 72.8 87.6" />
          <path d="M121.7 87.6C123.8 90.2 128 90.2 130.1 87.6" />
        </g>
        <path
          d="M87.5 95C93 91.8 101.5 91.8 107 95C110.2 100.5 111.3 107 110 113C108.5 119 106.3 123.5 103.5 125.8C99.5 128 95 128 91 125.8C88.2 123.5 86 119 84.5 113C83.2 107 84.3 100.5 87.5 95Z"
          fill="var(--cap-snout)"
        />
        <g
          stroke="var(--cap-line)"
          stroke-linecap="round"
          stroke-linejoin="round"
          fill="none"
          stroke-width="2.7"
        >
          <path d="M89.3 98.8L89 96.6L92.8 98.9M105.2 98.8L105.5 96.6L101.7 98.9" />
          <path d="M97.25 99.6V119.2" />
          <path d="M93.8 122.6L97.25 119.3L100.7 122.6" />
        </g>
        <path
          d="M106.3 52.6C110.5 56.5 115.5 58.6 119.8 58.7C123.6 50.6 131 44.6 141.5 44C150.5 43.6 155 48.2 154.4 53.6C153.9 58 151.6 60 149.6 59.3C147.6 58.6 147.5 55.2 145.6 55C143.6 54.9 143 58 142.2 62C141.3 66 140 68.7 138 70.5C141.8 74 145 78 147 81.6C144.5 82.7 140.5 82 136.5 80.2C130.5 76.6 123.5 73.8 116 71.7C109.8 69.3 106.9 62 106.3 52.6Z"
          fill="var(--hat)"
          stroke="var(--hat-line)"
          stroke-width="4"
          stroke-linejoin="round"
        />
        <path
          d="M119.8 58.7C127 61 133 65 138 70.5"
          fill="none"
          stroke="var(--hat-line)"
          stroke-width="5.6"
          stroke-linecap="round"
        />
      </g>
      <.star colour="var(--color-magic)" transform="translate(915.5 121.5) scale(2)" />
      <.star size={:mid} colour="var(--color-magic)" transform="translate(954.5 158.5) scale(2.1)" />
      <.star size={:small} colour="var(--color-magic)" transform="translate(890.5 74.5) scale(2.8)" />
      <path
        d="M-10 356C40 356 40 344 92 344S144 356 196 356S248 344 300 344S352 356 404 356S456 344 508 344S560 356 612 356S664 344 716 344S768 356 820 356S872 344 924 344S976 356 1028 356S1080 344 1130 344V570H-10Z"
        fill="var(--water)"
      />
      <g fill="none" stroke="var(--water-line)" stroke-width="4" stroke-linecap="round">
        <path d="M-10 356C40 356 40 344 92 344S144 356 196 356S248 344 300 344S352 356 404 356S456 344 508 344S560 356 612 356C630 356 643 354 655 351.5M889 345.6C900 344.6 911 344 924 344C976 344 976 356 1028 356S1080 344 1130 344" />
        <path d="M640 384C700 398 850 398 906 384M672 408C730 418 820 418 872 408" opacity=".75" />
        <path
          d="M120 420C150 428 190 428 214 420M392 462C430 472 480 472 512 462M964 440C990 447 1030 447 1052 440M236 506C262 513 300 513 322 506M780 500C820 509 880 509 914 500"
          opacity=".55"
        />
      </g>
      <g transform="translate(470 352) rotate(-12) scale(2.1)">
        <.yuzu />
      </g>
      <g transform="translate(1030 366) rotate(14) scale(2.5)">
        <.yuzu />
      </g>
      <g transform="translate(300 400) rotate(8) scale(2.3)">
        <.yuzu />
      </g>
      <g fill="none" stroke="var(--water-line)" stroke-width="4" stroke-linecap="round">
        <path d="M436 374C452 382 488 382 504 374M990 394C1008 403 1052 403 1070 394M262 426C280 434 320 434 338 426" />
      </g>
    </svg>
    """
  end

  defp yuzu(assigns) do
    ~H"""
    <g transform="translate(-12 -13)">
      <path
        d="M12 5.8C17 5.3 20.6 8.7 20.5 13.2C20.4 17.8 16.8 21 12 21C7.2 21 3.6 17.9 3.5 13.3C3.4 8.8 7 5.3 12 5.8Z"
        fill="var(--yuzu)"
        stroke="var(--yuzu-line)"
        stroke-width="1.7"
      />
      <path
        d="M12.2 6C12 4.8 12.2 4 12.9 3.2"
        fill="none"
        stroke="var(--yuzu-line)"
        stroke-width="1.7"
        stroke-linecap="round"
      />
      <path
        d="M13.2 4.3C14.8 2.3 17.5 2 19.3 3.1C18 5 15.3 5.5 13.2 4.3Z"
        fill="var(--leaf)"
        stroke="var(--yuzu-line)"
        stroke-width="1.5"
        stroke-linejoin="round"
      />
    </g>
    """
  end
end
