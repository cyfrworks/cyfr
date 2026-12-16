# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CoreComponents do
  @moduledoc """
  Shared UI components for Prism.

  Provides buttons, tables, badges, modals, forms, flash messages,
  icons, and navigation helpers.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  # ============================================================================
  # Flash Messages
  # ============================================================================

  # A flash is dismissed by naming the message it shows (`flash_token/1`),
  # by a click or, for any kind but an error, by its fade (the
  # FlashAutoHide hook, which reads `data-kind`), and the server
  # clears it only while that message is still the one shown
  # (`on_mount(:flash, ...)`): a dismissal of a message that was replaced
  # meanwhile leaves the newer one standing.
  attr :kind, :atom, required: true
  attr :message, :string, required: true
  attr :id, :string, default: nil, doc: "the element's id, `flash-<kind>` when none"

  def flash(assigns) do
    ~H"""
    <div
      id={@id || "flash-#{@kind}"}
      phx-hook="FlashAutoHide"
      data-kind={@kind}
      phx-click={dismiss(@kind, @message)}
      class={[
        "rounded-lg px-4 py-3 text-sm flex items-center justify-between cursor-pointer transition-opacity duration-500 shadow-lg wrap-anywhere",
        @kind == :info && "bg-blue-900/80 text-blue-300 border border-blue-800",
        @kind == :error && "bg-red-900/80 text-red-300 border border-red-800",
        @kind == :warning && "bg-yellow-900/80 text-yellow-300 border border-yellow-800"
      ]}
      role="alert"
    >
      <span><.said_line id={(@id || "flash-#{@kind}") <> "-said"} line={@message} /></span>
      <%!-- The keyboard's way to the dismissal, which the flash's own
           click sends too. --%>
      <button
        type="button"
        aria-label="Dismiss"
        phx-click={dismiss(@kind, @message)}
        class="text-xs opacity-60 ml-3 rounded px-1"
      >
        &times;
      </button>
    </div>
    """
  end

  # A line of CYFR's that may carry another party's words
  # (`Prima.Refusal.words/1`: a program's, a model provider's or a
  # registry's): CYFR's sentence, then the words as text in an element of
  # their own, so words that imitate a line of CYFR's still read as the
  # party's. A line that carries none is drawn as it is.
  attr :id, :string, required: true
  attr :line, :string, required: true

  def said_line(assigns) do
    {sentence, words} = Prima.Refusal.words(assigns.line)
    assigns = assign(assigns, sentence: sentence, words: words)

    ~H"""
    {@sentence}<span :if={@words} id={@id <> "-words"} class="block whitespace-pre-wrap">{@words}</span>
    """
  end

  @doc """
  Renders a fixed toast container for flash messages, centered at the top of the viewport.
  Use this in layouts to get consistent toast positioning.

  It holds the page's connection notice too: hidden until the page's live
  connection drops or never opens, which LiveView's client signals on the
  element itself (`phx-disconnected`), and hidden again once it connects
  (`phx-connected`), since a page without it draws and does nothing else.

  It is centred and never wider than the screen less a gutter each side,
  and a message's long words wrap within it. It is never taller than the
  screen below its place either: a long receipt scrolls inside it.

  `place` says whose group it is, as one document shows both: a page's
  (`:page`, its flashes `flash-<kind>`) stands under the top bar, the
  desktop's (`:desk`, `desk-flash-<kind>`) above the shelf, so an error of
  each is read one beneath the other and neither covers the bar.
  """
  attr :flash, :map, required: true
  attr :place, :atom, default: :page, values: [:page, :desk]

  def flash_group(assigns) do
    ~H"""
    <div
      id={"#{@place}-flashes"}
      class={[
        "fixed inset-x-4 mx-auto z-[99999] w-fit max-w-md space-y-2 pointer-events-auto",
        "overflow-y-auto overscroll-contain",
        @place == :page && "top-14 max-h-[calc(100dvh-4.5rem)]",
        @place == :desk &&
          "bottom-[calc(var(--canvas-shelf-height)+1rem)] max-h-[calc(100dvh-var(--canvas-shelf-height)-2rem)]"
      ]}
    >
      <div
        hidden
        phx-disconnected={JS.remove_attribute("hidden")}
        phx-connected={JS.set_attribute({"hidden", ""})}
        class="rounded-lg px-4 py-3 text-sm shadow-lg bg-red-900/80 text-red-300 border border-red-800"
        role="alert"
        data-test="connection-lost"
      >
        This page could not connect to CYFR, so nothing on it works until it does; it keeps trying.
      </div>
      <.flash
        :if={Phoenix.Flash.get(@flash, :info)}
        id={flash_id(@place, :info)}
        kind={:info}
        message={Phoenix.Flash.get(@flash, :info)}
      />
      <.flash
        :if={Phoenix.Flash.get(@flash, :warning)}
        id={flash_id(@place, :warning)}
        kind={:warning}
        message={Phoenix.Flash.get(@flash, :warning)}
      />
      <.flash
        :if={Phoenix.Flash.get(@flash, :error)}
        id={flash_id(@place, :error)}
        kind={:error}
        message={Phoenix.Flash.get(@flash, :error)}
      />
    </div>
    """
  end

  defp dismiss(kind, message),
    do: JS.push("flash:dismiss", value: %{key: kind, shown: flash_token(message)})

  defp flash_id(:page, kind), do: "flash-#{kind}"
  defp flash_id(:desk, kind), do: "desk-flash-#{kind}"

  @doc """
  What names a flash message in its dismissal: a digest, so the message
  itself does not travel back.
  """
  @spec flash_token(String.t()) :: String.t()
  def flash_token(message) when is_binary(message),
    do:
      :sha256 |> :crypto.hash(message) |> binary_part(0, 12) |> Base.url_encode64(padding: false)

  @flash_kinds ~w(info warning error)

  @doc """
  Every console LiveView's dismissal of a flash (`flash/1`): the flash of
  `key` is cleared only while the message the dismissal names is still
  the one it holds.
  """
  def on_mount(:flash, _params, _session, socket),
    do: {:cont, Phoenix.LiveView.attach_hook(socket, :flash_dismiss, :handle_event, &dismiss/3)}

  defp dismiss("flash:dismiss", %{"key" => key, "shown" => shown}, socket)
       when key in @flash_kinds do
    case Phoenix.Flash.get(socket.assigns.flash, key) do
      message when is_binary(message) ->
        if flash_token(message) == shown,
          do: {:halt, Phoenix.LiveView.clear_flash(socket, key)},
          else: {:halt, socket}

      _none ->
        {:halt, socket}
    end
  end

  defp dismiss("flash:dismiss", _params, socket), do: {:halt, socket}
  defp dismiss(_event, _params, socket), do: {:cont, socket}

  # ============================================================================
  # Icons (simple SVG-based)
  # ============================================================================

  attr :name, :string, required: true
  attr :class, :string, default: "h-5 w-5"

  def icon(%{name: "play"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M5.25 5.653c0-.856.917-1.398 1.667-.986l11.54 6.347a1.125 1.125 0 0 1 0 1.972l-11.54 6.347a1.125 1.125 0 0 1-1.667-.986V5.653Z"
      />
    </svg>
    """
  end

  def icon(%{name: "cube"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="m21 7.5-9-5.25L3 7.5m18 0-9 5.25m9-5.25v9l-9 5.25M3 7.5l9 5.25M3 7.5v9l9 5.25m0-9v9"
      />
    </svg>
    """
  end

  def icon(%{name: "wrench"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M11.42 15.17 17.25 21A2.652 2.652 0 0 0 21 17.25l-5.877-5.877M11.42 15.17l2.496-3.03c.317-.384.74-.626 1.208-.766M11.42 15.17l-4.655 5.653a2.548 2.548 0 1 1-3.586-3.586l6.837-5.63m5.108-.233c.55-.164 1.163-.188 1.743-.14a4.5 4.5 0 0 0 4.486-6.336l-3.276 3.277a3.004 3.004 0 0 1-2.25-2.25l3.276-3.276a4.5 4.5 0 0 0-6.336 4.486c.091 1.076-.071 2.264-.904 2.95l-.102.085m-1.745 1.437L5.909 7.5H4.5L2.25 3.75l1.5-1.5L7.5 4.5v1.409l4.26 4.26m-1.745 1.437 1.745-1.437m6.615 8.206L15.75 15.75M4.867 19.125h.008v.008h-.008v-.008Z"
      />
    </svg>
    """
  end

  def icon(%{name: "shield"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M9 12.75 11.25 15 15 9.75m-3-7.036A11.959 11.959 0 0 1 3.598 6 11.99 11.99 0 0 0 3 9.749c0 5.592 3.824 10.29 9 11.623 5.176-1.332 9-6.03 9-11.622 0-1.31-.21-2.571-.598-3.751h-.152c-3.196 0-6.1-1.248-8.25-3.285Z"
      />
    </svg>
    """
  end

  def icon(%{name: "key"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M15.75 5.25a3 3 0 0 1 3 3m3 0a6 6 0 0 1-7.029 5.912c-.563-.097-1.159.026-1.563.43L10.5 17.25H8.25v2.25H6v2.25H2.25v-2.818c0-.597.237-1.17.659-1.591l6.499-6.499c.404-.404.527-1 .43-1.563A6 6 0 1 1 21.75 8.25Z"
      />
    </svg>
    """
  end

  def icon(%{name: "lock"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M16.5 10.5V6.75a4.5 4.5 0 1 0-9 0v3.75m-.75 11.25h10.5a2.25 2.25 0 0 0 2.25-2.25v-6.75a2.25 2.25 0 0 0-2.25-2.25H6.75a2.25 2.25 0 0 0-2.25 2.25v6.75a2.25 2.25 0 0 0 2.25 2.25Z"
      />
    </svg>
    """
  end

  def icon(%{name: "folder"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M2.25 12.75V12A2.25 2.25 0 0 1 4.5 9.75h15A2.25 2.25 0 0 1 21.75 12v.75m-8.69-6.44-2.12-2.12a1.5 1.5 0 0 0-1.061-.44H4.5A2.25 2.25 0 0 0 2.25 6v12a2.25 2.25 0 0 0 2.25 2.25h15A2.25 2.25 0 0 0 21.75 18V9a2.25 2.25 0 0 0-2.25-2.25h-5.379a1.5 1.5 0 0 1-1.06-.44Z"
      />
    </svg>
    """
  end

  def icon(%{name: "document"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M19.5 14.25v-2.625a3.375 3.375 0 0 0-3.375-3.375h-1.5A1.125 1.125 0 0 1 13.5 7.125v-1.5a3.375 3.375 0 0 0-3.375-3.375H8.25m0 12.75h7.5m-7.5 3H12M10.5 2.25H5.625c-.621 0-1.125.504-1.125 1.125v17.25c0 .621.504 1.125 1.125 1.125h12.75c.621 0 1.125-.504 1.125-1.125V11.25a9 9 0 0 0-9-9Z"
      />
    </svg>
    """
  end

  def icon(%{name: "cog"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M9.594 3.94c.09-.542.56-.94 1.11-.94h2.593c.55 0 1.02.398 1.11.94l.213 1.281c.063.374.313.686.645.87.074.04.147.083.22.127.325.196.72.257 1.075.124l1.217-.456a1.125 1.125 0 0 1 1.37.49l1.296 2.247a1.125 1.125 0 0 1-.26 1.431l-1.003.827c-.293.241-.438.613-.431.992a7.723 7.723 0 0 1 0 .255c-.007.378.138.75.43.991l1.004.827c.424.35.534.954.26 1.43l-1.298 2.247a1.125 1.125 0 0 1-1.369.491l-1.217-.456c-.355-.133-.75-.072-1.076.124a6.47 6.47 0 0 1-.22.128c-.331.183-.581.495-.644.869l-.213 1.281c-.09.543-.56.94-1.11.94h-2.594c-.55 0-1.019-.398-1.11-.94l-.213-1.281c-.062-.374-.312-.686-.644-.87a6.52 6.52 0 0 1-.22-.127c-.325-.196-.72-.257-1.076-.124l-1.217.456a1.125 1.125 0 0 1-1.369-.49l-1.297-2.247a1.125 1.125 0 0 1 .26-1.431l1.004-.827c.292-.24.437-.613.43-.991a6.932 6.932 0 0 1 0-.255c.007-.38-.138-.751-.43-.992l-1.004-.827a1.125 1.125 0 0 1-.26-1.43l1.297-2.247a1.125 1.125 0 0 1 1.37-.491l1.216.456c.356.133.751.072 1.076-.124.072-.044.146-.086.22-.128.332-.183.582-.495.644-.869l.214-1.28Z"
      />
      <path stroke-linecap="round" stroke-linejoin="round" d="M15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0Z" />
    </svg>
    """
  end

  def icon(%{name: "logout"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M8.25 9V5.25A2.25 2.25 0 0 1 10.5 3h6a2.25 2.25 0 0 1 2.25 2.25v13.5A2.25 2.25 0 0 1 16.5 21h-6a2.25 2.25 0 0 1-2.25-2.25V15m-3 0-3-3m0 0 3-3m-3 3H15"
      />
    </svg>
    """
  end

  def icon(%{name: "clock"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M12 6v6h4.5m4.5 0a9 9 0 1 1-18 0 9 9 0 0 1 18 0Z"
      />
    </svg>
    """
  end

  def icon(%{name: "clipboard"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M8.25 7.5V6.108c0-1.135.845-2.098 1.976-2.192.373-.03.748-.057 1.123-.08M15.75 18H18a2.25 2.25 0 0 0 2.25-2.25V6.108c0-1.135-.845-2.098-1.976-2.192a48.424 48.424 0 0 0-1.123-.08M15.75 18.75v-1.875a3.375 3.375 0 0 0-3.375-3.375h-1.5a1.125 1.125 0 0 1-1.125-1.125v-1.5A3.375 3.375 0 0 0 6.375 7.5H5.25m11.9-3.664A2.251 2.251 0 0 0 15 2.25h-1.5a2.251 2.251 0 0 0-2.15 1.586m5.8 0c.065.21.1.433.1.664v.75h-6V4.5c0-.231.035-.454.1-.664M6.75 7.5H4.875c-.621 0-1.125.504-1.125 1.125v12c0 .621.504 1.125 1.125 1.125h9.75c.621 0 1.125-.504 1.125-1.125V16.5a9 9 0 0 0-9-9Z"
      />
    </svg>
    """
  end

  def icon(%{name: "globe"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M12 21a9.004 9.004 0 0 0 8.716-6.747M12 21a9.004 9.004 0 0 1-8.716-6.747M12 21c2.485 0 4.5-4.03 4.5-9S14.485 3 12 3m0 18c-2.485 0-4.5-4.03-4.5-9S9.515 3 12 3m0 0a8.997 8.997 0 0 1 7.843 4.582M12 3a8.997 8.997 0 0 0-7.843 4.582m15.686 0A11.953 11.953 0 0 1 12 10.5c-2.998 0-5.74-1.1-7.843-2.918m15.686 0A8.959 8.959 0 0 1 21 12c0 .778-.099 1.533-.284 2.253m0 0A17.919 17.919 0 0 1 12 16.5c-3.162 0-6.133-.815-8.716-2.247m0 0A9.015 9.015 0 0 1 3 12c0-1.605.42-3.113 1.157-4.418"
      />
    </svg>
    """
  end

  def icon(%{name: "grid"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M3.75 6A2.25 2.25 0 0 1 6 3.75h2.25A2.25 2.25 0 0 1 10.5 6v2.25a2.25 2.25 0 0 1-2.25 2.25H6a2.25 2.25 0 0 1-2.25-2.25V6ZM3.75 15.75A2.25 2.25 0 0 1 6 13.5h2.25a2.25 2.25 0 0 1 2.25 2.25V18a2.25 2.25 0 0 1-2.25 2.25H6A2.25 2.25 0 0 1 3.75 18v-2.25ZM13.5 6a2.25 2.25 0 0 1 2.25-2.25H18A2.25 2.25 0 0 1 20.25 6v2.25A2.25 2.25 0 0 1 18 10.5h-2.25a2.25 2.25 0 0 1-2.25-2.25V6ZM13.5 15.75a2.25 2.25 0 0 1 2.25-2.25H18a2.25 2.25 0 0 1 2.25 2.25V18A2.25 2.25 0 0 1 18 20.25h-2.25a2.25 2.25 0 0 1-2.25-2.25v-2.25Z"
      />
    </svg>
    """
  end

  def icon(%{name: "menu"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M3.75 6.75h16.5M3.75 12h16.5m-16.5 5.25h16.5"
      />
    </svg>
    """
  end

  def icon(%{name: "search"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="m21 21-5.197-5.197m0 0A7.5 7.5 0 1 0 5.196 5.196a7.5 7.5 0 0 0 10.607 10.607Z"
      />
    </svg>
    """
  end

  def icon(%{name: "chat"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M8.625 12a.375.375 0 1 1-.75 0 .375.375 0 0 1 .75 0Zm0 0H8.25m4.125 0a.375.375 0 1 1-.75 0 .375.375 0 0 1 .75 0Zm0 0H12m4.125 0a.375.375 0 1 1-.75 0 .375.375 0 0 1 .75 0Zm0 0h-.375M21 12c0 4.556-4.03 8.25-9 8.25a9.764 9.764 0 0 1-2.555-.337A5.972 5.972 0 0 1 5.41 20.97a5.969 5.969 0 0 1-.474-.065 4.48 4.48 0 0 0 .978-2.025c.09-.457-.133-.901-.467-1.226C3.93 16.178 3 14.189 3 12c0-4.556 4.03-8.25 9-8.25s9 3.694 9 8.25Z"
      />
    </svg>
    """
  end

  def icon(%{name: "palette"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M4.098 19.902a3.75 3.75 0 0 0 5.304 0l6.401-6.402M6.75 21A3.75 3.75 0 0 1 3 17.25V4.125C3 3.504 3.504 3 4.125 3h5.25c.621 0 1.125.504 1.125 1.125v4.072M6.75 21a3.75 3.75 0 0 0 3.75-3.75V8.197M6.75 21h13.125c.621 0 1.125-.504 1.125-1.125v-5.25c0-.621-.504-1.125-1.125-1.125h-4.072M10.5 8.197l2.88-2.88c.438-.439 1.15-.439 1.59 0l3.712 3.713c.44.44.44 1.152 0 1.59l-2.879 2.88M6.75 17.25h.008v.008H6.75v-.008Z"
      />
    </svg>
    """
  end

  def icon(%{name: "device"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M10.5 1.5H8.25A2.25 2.25 0 0 0 6 3.75v16.5a2.25 2.25 0 0 0 2.25 2.25h7.5A2.25 2.25 0 0 0 18 20.25V3.75a2.25 2.25 0 0 0-2.25-2.25H13.5m-3 0V3h3V1.5m-3 0h3m-3 18.75h3"
      />
    </svg>
    """
  end

  def icon(%{name: "link"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M13.19 8.688a4.5 4.5 0 0 1 1.242 7.244l-4.5 4.5a4.5 4.5 0 0 1-6.364-6.364l1.757-1.757m13.35-.622 1.757-1.757a4.5 4.5 0 0 0-6.364-6.364l-4.5 4.5a4.5 4.5 0 0 0 1.242 7.244"
      />
    </svg>
    """
  end

  def icon(%{name: "flag"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M3 3v1.5M3 21v-6m0 0 2.77-.693a9 9 0 0 1 6.208.682l.108.054a9 9 0 0 0 6.086.71l3.114-.732a48.524 48.524 0 0 1-.005-10.499l-3.11.732a9 9 0 0 1-6.085-.711l-.108-.054a9 9 0 0 0-6.208-.682L3 4.5M3 15V4.5"
      />
    </svg>
    """
  end

  def icon(%{name: "users"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M15 19.128a9.38 9.38 0 0 0 2.625.372 9.337 9.337 0 0 0 4.121-.952 4.125 4.125 0 0 0-7.533-2.493M15 19.128v-.003c0-1.113-.285-2.16-.786-3.07M15 19.128v.106A12.318 12.318 0 0 1 8.624 21c-2.331 0-4.512-.645-6.374-1.766l-.001-.109a6.375 6.375 0 0 1 11.964-3.07M12 6.375a3.375 3.375 0 1 1-6.75 0 3.375 3.375 0 0 1 6.75 0Zm8.25 2.25a2.625 2.625 0 1 1-5.25 0 2.625 2.625 0 0 1 5.25 0Z"
      />
    </svg>
    """
  end

  def icon(%{name: "chip"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M8.25 3v1.5M4.5 8.25H3m18 0h-1.5M4.5 12H3m18 0h-1.5m-15 3.75H3m18 0h-1.5M8.25 19.5V21M12 3v1.5m0 15V21m3.75-18v1.5m0 15V21m-9-1.5h10.5a2.25 2.25 0 0 0 2.25-2.25V6.75a2.25 2.25 0 0 0-2.25-2.25H6.75A2.25 2.25 0 0 0 4.5 6.75v10.5a2.25 2.25 0 0 0 2.25 2.25Zm.75-12h9v9h-9v-9Z"
      />
    </svg>
    """
  end

  def icon(%{name: "bulb"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M12 18v-5.25m0 0a6.01 6.01 0 0 0 1.5-.189m-1.5.189a6.01 6.01 0 0 1-1.5-.189m3.75 7.478a12.06 12.06 0 0 1-4.5 0m3.75 2.383a14.406 14.406 0 0 1-3 0M14.25 18v-.192c0-.983.658-1.823 1.508-2.316a7.5 7.5 0 1 0-7.517 0c.85.493 1.509 1.333 1.509 2.316V18"
      />
    </svg>
    """
  end

  def icon(%{name: "terminal"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="m6.75 7.5 3 2.25-3 2.25m4.5 0h3m-9 8.25h13.5A2.25 2.25 0 0 0 21 18V6a2.25 2.25 0 0 0-2.25-2.25H5.25A2.25 2.25 0 0 0 3 6v12a2.25 2.25 0 0 0 2.25 2.25Z"
      />
    </svg>
    """
  end

  def icon(%{name: "sliders"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M10.5 6h9.75M10.5 6a1.5 1.5 0 1 1-3 0m3 0a1.5 1.5 0 1 0-3 0M3.75 6H7.5m3 12h9.75m-9.75 0a1.5 1.5 0 0 1-3 0m3 0a1.5 1.5 0 0 0-3 0m-3.75 0H7.5m9-6h3.75m-3.75 0a1.5 1.5 0 0 1-3 0m3 0a1.5 1.5 0 0 0-3 0m-9.75 0h9.75"
      />
    </svg>
    """
  end

  def icon(%{name: "box"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="m20.25 7.5-.625 10.632a2.25 2.25 0 0 1-2.247 2.118H6.622a2.25 2.25 0 0 1-2.247-2.118L3.75 7.5M10 11.25h4M3.375 7.5h17.25c.621 0 1.125-.504 1.125-1.125v-1.5c0-.621-.504-1.125-1.125-1.125H3.375c-.621 0-1.125.504-1.125 1.125v1.5c0 .621.504 1.125 1.125 1.125Z"
      />
    </svg>
    """
  end

  def icon(%{name: "user"} = assigns) do
    ~H"""
    <svg class={@class} fill="none" viewBox="0 0 24 24" stroke-width="1.5" stroke="currentColor">
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="M15.75 6a3.75 3.75 0 1 1-7.5 0 3.75 3.75 0 0 1 7.5 0zM4.501 20.118a7.5 7.5 0 0 1 14.998 0A17.933 17.933 0 0 1 12 21.75c-2.676 0-5.216-.584-7.499-1.632z"
      />
    </svg>
    """
  end

  def icon(assigns) do
    ~H"""
    <span class={@class}></span>
    """
  end

  # ============================================================================
  # Buttons
  # ============================================================================

  attr :type, :string, default: "button"
  attr :variant, :string, default: "primary"
  attr :size, :string, default: "md"
  attr :class, :string, default: ""
  attr :rest, :global, include: ~w(disabled)
  slot :inner_block, required: true

  def button(assigns) do
    ~H"""
    <button
      type={@type}
      class={[
        "inline-flex items-center justify-center gap-2 rounded-lg font-medium transition-colors focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-offset-gray-900",
        button_size_class(@size),
        button_variant_class(@variant),
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp button_size_class("sm"), do: "px-3 py-1.5 text-xs"
  defp button_size_class(_), do: "px-4 py-2 text-sm"

  defp button_variant_class("primary"),
    do: "bg-blue-600 text-white hover:bg-blue-500 focus:ring-blue-500"

  defp button_variant_class("secondary"),
    do: "bg-gray-700 text-gray-200 hover:bg-gray-600 focus:ring-gray-500"

  defp button_variant_class("danger"),
    do: "bg-red-600 text-white hover:bg-red-500 focus:ring-red-500"

  defp button_variant_class("ghost"),
    do: "text-gray-400 hover:text-white hover:bg-gray-800 focus:ring-gray-500"

  defp button_variant_class(_), do: button_variant_class("primary")

  # ============================================================================
  # Badges
  # ============================================================================

  attr :color, :string, default: "gray"
  slot :inner_block, required: true

  def badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center [overflow-wrap:normal] rounded-full px-2.5 py-0.5 text-xs font-medium",
      badge_color_class(@color)
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp badge_color_class("green"), do: "bg-green-900/50 text-green-300 border border-green-800"
  defp badge_color_class("red"), do: "bg-red-900/50 text-red-300 border border-red-800"

  defp badge_color_class("yellow"),
    do: "bg-yellow-900/50 text-yellow-300 border border-yellow-800"

  defp badge_color_class("blue"), do: "bg-blue-900/50 text-blue-300 border border-blue-800"
  defp badge_color_class(_), do: "bg-gray-800 text-gray-300 border border-gray-700"

  # ============================================================================
  # Cards
  # ============================================================================

  attr :class, :string, default: ""
  slot :inner_block, required: true

  def card(assigns) do
    ~H"""
    <div class={["rounded-lg border border-gray-800 bg-gray-900 p-6", @class]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  # ============================================================================
  # Tables
  # ============================================================================

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_click, :any, default: nil

  # A table only while the page (its main, a size container) holds its
  # columns, never by the window's width: beside Aqua's docked panel a
  # wide screen's page is narrow. Narrower, the heading is hidden from
  # sight only (a screen reader still reads each column's header) and
  # each row stacks its cells, each under its column's label (drawn from
  # `data-label`, so it is no text of the row), so every cell of a row,
  # its actions among them, is in view with no sideways scroll at every
  # width. A cell's text wraps, a long unbroken value (a name of 64
  # letters) anywhere, so no value pushes the actions past the card; a
  # button's words, and a badge's, never break inside a word.
  slot :col, required: true do
    attr :label, :string, required: true
  end

  def table(assigns) do
    ~H"""
    <table class="block w-full divide-y divide-gray-800 @3xl:table @3xl:min-w-full">
      <thead class="sr-only @3xl:not-sr-only">
        <tr>
          <th
            :for={col <- @col}
            class="px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500"
          >
            {col[:label]}
          </th>
        </tr>
      </thead>
      <tbody class="block divide-y divide-gray-800 @3xl:table-row-group">
        <tr
          :for={row <- @rows}
          class={[
            "block py-2 hover:bg-gray-800/50 transition-colors @3xl:table-row @3xl:py-0",
            @row_click && "cursor-pointer"
          ]}
          phx-click={@row_click && @row_click.(row)}
        >
          <td
            :for={col <- @col}
            data-label={col[:label]}
            class="block px-4 py-1 text-sm text-gray-300 [overflow-wrap:anywhere] [&_button]:[overflow-wrap:normal] before:block before:text-xs before:uppercase before:tracking-wider before:text-gray-500 before:content-[attr(data-label)] @3xl:table-cell @3xl:py-3 @3xl:before:content-none"
          >
            {render_slot(col, row)}
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  # ============================================================================
  # Modal
  # ============================================================================

  # A sheet is a dialog the browser shows modal (the Sheet hook): in the
  # top layer it stands over the shell's bars and everything behind it is
  # inert, so nothing there is pressable; Tab is kept inside it
  # (`focus_wrap/1`). It still stands clear of the top bar (3rem) and the
  # shelf (`--canvas-shelf-height`) with a margin, a wide sheet too, and a
  # sheet taller than that room scrolls inside itself, so its last control
  # (a Submit) is reached on a phone. The backdrop is a SIBLING of the
  # content, never its ancestor: LiveView resolves a click to the closest
  # `phx-click` ancestor, so a cancel binding on a wrapper around the
  # content would fire from a click into a textarea. Escape is the dialog's
  # own cancel, which the browser sends to the topmost modal dialog alone,
  # so a dialog on a page under another dialog keeps its Escape; the hook
  # runs `on_cancel` for it (`data-cancel`), and the dialog never closes
  # behind the server's back. `size="wide"` is for an
  # editor: wider, tall, the content laying itself out (no padding of its
  # own).
  attr :id, :string, required: true
  attr :show, :boolean, default: false
  attr :on_cancel, JS, default: %JS{}
  attr :size, :string, default: "default", values: ~w(default wide)
  slot :inner_block, required: true

  def modal(assigns) do
    ~H"""
    <dialog
      :if={@show}
      id={@id}
      phx-hook="Sheet"
      class="fixed inset-0 z-50 m-0 h-full max-h-none w-full max-w-none overflow-hidden border-0 bg-transparent px-4 pt-16 pb-[calc(var(--canvas-shelf-height)+1rem)] text-inherit backdrop:bg-transparent"
      phx-mounted={
        JS.ignore_attributes(["open"])
        |> JS.transition({"ease-out duration-200", "opacity-0", "opacity-100"})
      }
      data-cancel={@on_cancel}
    >
      <.focus_wrap id={@id <> "-wrap"} class="flex h-full items-center justify-center">
        <div
          class="fixed inset-0 bg-black/60"
          phx-click={@on_cancel}
        />
        <div
          data-sheet
          class={[
            "relative z-10 w-full rounded-lg bg-gray-900 border border-gray-800 shadow-xl",
            @size == "wide" && "max-w-2xl max-h-[min(80vh,100%)] flex flex-col",
            @size == "default" && "max-w-lg max-h-full overflow-y-auto p-6"
          ]}
        >
          {render_slot(@inner_block)}
        </div>
      </.focus_wrap>
    </dialog>
    """
  end

  # ============================================================================
  # Status Indicator
  # ============================================================================

  attr :status, :string, required: true

  def status_indicator(assigns) do
    ~H"""
    <span class="flex items-center gap-2">
      <span class={[
        "h-2 w-2 rounded-full",
        status_dot_class(@status)
      ]} />
      <span class="text-sm">{@status}</span>
    </span>
    """
  end

  # Indicator colors are mapped per semantic state, not per status string,
  # so /activities (CallLog: pending/success/error) and /executions (Execution:
  # running/completed/failed/cancelled) render the same state identically.
  #
  # Green pulse — in flight (running, pending)
  # Green       — terminal success (completed, success, ok, healthy)
  # Red         — terminal failure (failed, error)
  # Amber       — non-error termination or warning (cancelled, degraded)
  # Gray        — unknown
  defp status_dot_class("running"), do: "bg-green-400 animate-pulse"
  defp status_dot_class("pending"), do: "bg-green-400 animate-pulse"
  defp status_dot_class("completed"), do: "bg-green-400"
  defp status_dot_class("success"), do: "bg-green-400"
  defp status_dot_class("ok"), do: "bg-green-400"
  defp status_dot_class("healthy"), do: "bg-green-400"
  defp status_dot_class("failed"), do: "bg-red-400"
  defp status_dot_class("error"), do: "bg-red-400"
  defp status_dot_class("cancelled"), do: "bg-amber-400"
  defp status_dot_class("degraded"), do: "bg-amber-400"
  defp status_dot_class(_), do: "bg-gray-400"

  # ============================================================================
  # Empty State
  # ============================================================================

  attr :message, :string, default: "No data available"
  slot :inner_block

  def empty_state(assigns) do
    ~H"""
    <div class="flex flex-col items-center justify-center py-12 text-gray-500">
      <p class="text-sm">{@message}</p>
      {render_slot(@inner_block)}
    </div>
    """
  end

  # ============================================================================
  # Loading / Empty / Error State Triplet
  #
  # One canonical look for the three states every async LiveView panel cycles
  # through. Use these instead of inlining custom spinner/empty/error markup.
  # ============================================================================

  attr :message, :string, default: "Loading…"
  attr :class, :string, default: ""

  def live_loading(assigns) do
    ~H"""
    <div class={["flex items-center justify-center gap-2 py-8 text-sm text-gray-500", @class]}>
      <span
        class="inline-block h-3 w-3 animate-spin rounded-full border-2 border-gray-600 border-t-blue-400"
        aria-hidden="true"
      />
      <span>{@message}</span>
    </div>
    """
  end

  attr :message, :string, default: "Nothing here yet."
  attr :class, :string, default: ""
  slot :inner_block

  def live_empty(assigns) do
    ~H"""
    <div class={["flex flex-col items-center justify-center gap-2 py-8 text-sm text-gray-500", @class]}>
      <span>{@message}</span>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :message, :string, default: "Something went wrong."
  attr :class, :string, default: ""
  slot :inner_block

  def live_error(assigns) do
    ~H"""
    <div class={[
      "flex flex-col items-center justify-center gap-2 py-8 text-sm text-red-400",
      @class
    ]}>
      <span>{@message}</span>
      {render_slot(@inner_block)}
    </div>
    """
  end

  # ============================================================================
  # Page Header
  # ============================================================================

  attr :title, :string, required: true
  slot :actions

  def page_header(assigns) do
    ~H"""
    <div class="flex items-center justify-between">
      <h2 class="text-lg font-semibold text-white">{@title}</h2>
      <div :if={@actions != []} class="flex items-center gap-2">
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  # ============================================================================
  # Filter Pill
  # ============================================================================

  attr :label, :string, required: true
  attr :active, :boolean, default: false
  attr :active_class, :string, default: "bg-gray-700 text-white"
  attr :class, :string, default: ""
  attr :rest, :global

  def filter_pill(assigns) do
    ~H"""
    <button
      class={[
        "px-3 py-1.5 rounded-full text-xs font-medium transition-colors",
        if(@active, do: @active_class, else: "bg-gray-800 text-gray-400 hover:text-gray-300"),
        @class
      ]}
      {@rest}
    >
      {@label}
    </button>
    """
  end

  # ============================================================================
  # Form Inputs
  # ============================================================================

  attr :type, :string, default: "text"
  attr :class, :string, default: ""

  attr :rest, :global,
    include: ~w(name value required placeholder disabled readonly id list phx-debounce)

  def input(assigns) do
    ~H"""
    <input
      type={@type}
      class={[
        "w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500",
        @class
      ]}
      {@rest}
    />
    """
  end

  attr :class, :string, default: ""

  attr :rest, :global,
    include: ~w(name required placeholder disabled readonly rows id phx-debounce)

  def textarea(assigns) do
    ~H"""
    <textarea
      class={[
        "w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-white placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500",
        @class
      ]}
      {@rest}
    ></textarea>
    """
  end

  # ============================================================================
  # Times
  # ============================================================================

  @doc """
  An instant as the server answers it (ISO 8601, or a `DateTime`), which
  the page's script shows in the one form a person reads a time, in their
  own zone: the `LocalTimes` hook on an element around it, or the system
  layer's prompts (`time[data-local]`). Until the script runs, and without
  it, the instant reads in UTC ("2026-12-07 15:06 UTC"); nothing for no
  instant or one that does not parse. `clock` shows the hour and minute
  alone, with the date only when it is not the person's today; `seconds`
  adds the second, where it tells one thing from another.
  """
  attr :at, :any, required: true
  attr :clock, :boolean, default: false
  attr :seconds, :boolean, default: false
  attr :rest, :global

  def local_time(assigns) do
    assigns = update(assigns, :at, &instant/1)

    ~H"""
    <time
      :if={@at}
      datetime={DateTime.to_iso8601(@at)}
      data-local={if(@clock, do: "clock", else: true)}
      data-seconds={@seconds}
      {@rest}
    >{Calendar.strftime(@at, if(@seconds, do: "%Y-%m-%d %H:%M:%S UTC", else: "%Y-%m-%d %H:%M UTC"))}</time>
    """
  end

  defp instant(%DateTime{} = at), do: DateTime.shift_zone!(at, "Etc/UTC")

  defp instant(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp instant(_at), do: nil

  @doc """
  A sentence with one instant in it, `{before, at, after}`, the instant in
  the clock form of `local_time/1`: its hour and minute in the person's
  own zone, with its date only when that is not the person's today.
  """
  attr :words, :any, required: true

  def timed(assigns) do
    ~H"""
    {elem(@words, 0)}<.local_time at={elem(@words, 1)} clock />{elem(@words, 2)}
    """
  end

  @doc """
  How long ago, or how far ahead, `at` is (`PrismWeb.DisplayHelpers.relative_time/1`):
  "2h ago", "in 3d"; past seven days either way, the instant itself, in
  the person's own zone (`local_time/1`). `exact` puts the instant on a
  line under the span, where no other place on the page shows it.
  """
  attr :at, :any, required: true
  attr :exact, :boolean, default: false

  def ago(assigns) do
    assigns = assign(assigns, :span, PrismWeb.DisplayHelpers.relative_time(assigns.at))

    ~H"""
    <.local_time :if={match?(%DateTime{}, @span)} at={@span} />{if !match?(%DateTime{}, @span),
      do: @span}<.local_time :if={@exact and !match?(%DateTime{}, @span)} at={@at} class="block" />
    """
  end

  # ============================================================================
  # Invitations
  # ============================================================================

  @doc """
  The code and check of a CYFR app's request (`cyfr-join/1/<key>`), as
  the app shows them beside it (`Sanctum.Link.code/1`); `nil` for text
  that is no request.
  """
  @spec request_code(term()) :: %{code: String.t(), check: String.t()} | nil
  def request_code(request) do
    case Sanctum.Link.request_key(request) do
      {:ok, peer} -> Sanctum.Link.code(peer)
      :error -> nil
    end
  end

  # What an invitation form shows of the request typed into it, before a
  # link is made for it: the code and check its CYFR app shows, for the
  # person inviting to compare with the newcomer's screen. Text that is no
  # request shows nothing.
  attr :request, :any, default: nil
  attr :rest, :global

  def request_check(assigns) do
    assigns = assign(assigns, :shown, request_code(assigns.request))

    ~H"""
    <p :if={@shown} data-test="invitation-check" {@rest}>
      That request is CYFR app <span class="font-mono">{@shown.code}</span>. Its
      check is <span class="font-mono" data-test="invitation-check-value">{@shown.check}</span>.
      Make the link only if their CYFR app shows this same check.
    </p>
    """
  end

  # What an invitation form says on a CYFR with no link (no private
  # address: a hosting machine's), where it makes no invitation for a CYFR
  # app's request: the invitation links it makes work, and open in a
  # browser.
  @spec no_link_words() :: String.t()
  def no_link_words,
    do: "An invitation link made here opens in a browser, at this CYFR's address."

  # ============================================================================
  # Uploads
  # ============================================================================

  # What an upload refused, in words beside it: an entry's own refusal, or
  # without one the upload's as a whole. LiveView sends no form whose
  # upload holds a refusal and says nothing, so each upload draws both.
  attr :upload, Phoenix.LiveView.UploadConfig, required: true
  attr :entry, Phoenix.LiveView.UploadEntry, default: nil

  def upload_refusal(assigns) do
    errors =
      case assigns.entry do
        nil -> upload_errors(assigns.upload)
        entry -> upload_errors(assigns.upload, entry)
      end

    assigns = assign(assigns, :errors, errors)

    ~H"""
    <span :for={error <- @errors} role="alert" data-test="upload-refusal" class="text-xs text-red-300">
      {refusal_words(error)}
    </span>
    """
  end

  defp refusal_words(:too_large), do: "too large, remove it"
  defp refusal_words(:too_many_files), do: "too many files, remove some"
  defp refusal_words(_failed), do: "could not be uploaded, remove it"
end
