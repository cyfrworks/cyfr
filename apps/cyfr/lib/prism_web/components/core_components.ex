# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CoreComponents do
  @moduledoc """
  Shared UI components for Prism.

  Provides buttons, tables, badges, modals, forms, flash messages,
  and navigation helpers. They draw with the roles and the text
  scale of `assets/css/app.css` alone, so each reads in light and in dark;
  the focus ring and a tick box's colour are that file's, one for every
  control. The icons are `PrismWeb.Drawings`'.

  ## How a page speaks

  A page explains itself in one sentence under its title
  (`page_header/1`'s `explain`), and a part of it may carry one line under
  its heading (`part/1`'s `explain`); nothing else on a page explains.

  A press is answered in one way. What it made shows itself where it now
  stands, marked for a moment (`made_class/1`). Where there is nothing to see,
  a notice says so in the one place notices stand, and goes by itself
  (`flash/1`, put with `put_flash/3`). A refusal that is about a field
  stands under that field (`form_field/1`'s `refusal`, or `field_refusal/1`), and
  goes when the field is changed. A press that takes more than a moment
  says what it is doing until it ends (`button/1`'s `busy`). The main act
  of a form or a part is its one solid button; Cancel, Close and every
  other act beside it are quiet (`variant="ghost"`).

  Three rules for a page built on these:

    * A page clears a field's refusal when the field is changed or the
      form is submitted again.
    * A busy button's state is ended on every outcome, a refusal and a
      dropped connection among them.
    * A field's label and its refusal are tied to the field by
      `form_field/1`, a tick box's by `tick_field/1`, never by raw
      markup beside it: the label by `for`,
      and the refusal by the id `input/1` and `textarea/1` name in their
      `aria-describedby` (`<the control's id>-refusal`).
  """

  use Phoenix.Component

  import PrismWeb.Drawings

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
    assigns = assign(assigns, :said, (assigns.id || "flash-#{assigns.kind}") <> "-said")

    ~H"""
    <div
      id={@id || "flash-#{@kind}"}
      phx-hook="FlashAutoHide"
      data-kind={@kind}
      phx-click={dismiss(@kind, @message)}
      class={[
        "flex cursor-pointer items-start gap-2.5 rounded-2xl bg-surface-raised py-2.5 pr-2 pl-4 text-note font-medium text-text-primary shadow-lg transition-opacity duration-500 wrap-anywhere"
      ]}
      role="alert"
    >
      <span class="min-w-0 flex-1 py-0.5"><.said_line id={@said} line={@message} /></span>
      <%!-- The mark of its kind, drawn before the words it follows. --%>
      <.icon
        name={if @kind == :info, do: "check", else: "alert"}
        class={[
          "-order-1 mt-1 h-[18px] w-[18px] shrink-0",
          @kind == :info && "text-status-success",
          @kind == :error && "text-status-error",
          @kind == :warning && "text-status-warning"
        ]}
      />
      <%!-- The keyboard's way to the dismissal, which the flash's own
           click sends too. --%>
      <button
        type="button"
        aria-label="Dismiss"
        phx-click={dismiss(@kind, @message)}
        class="grid h-7 w-7 shrink-0 place-items-center rounded-full text-text-muted hover:bg-surface-overlay hover:text-text-primary"
      >
        <.icon name="close" class="h-4 w-4" />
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

  Over a page's group stands the word that the CYFR was updated
  (`updated_bar/1`), while the page still runs the script or the styling
  of the release before.

  `place` says whose group it is, as one document shows both: a page's
  (`:page`, its flashes `flash-<kind>`) stands under Settings' header, the
  desktop's (`:desk`, `desk-flash-<kind>`) above the dock, so an error of
  each is read one beneath the other and neither covers the bar.
  """
  attr :flash, :map, required: true

  attr :updated?, :boolean,
    required: true,
    doc: "`on_mount(:flash, ...)`'s; the page's group says it"

  attr :place, :atom, default: :page, values: [:page, :desk]

  def flash_group(assigns) do
    ~H"""
    <.updated_bar :if={@updated? and @place == :page} />
    <div
      id={"#{@place}-flashes"}
      class={[
        "fixed inset-x-4 mx-auto z-[99999] w-fit max-w-md space-y-2 pointer-events-auto",
        "overflow-y-auto overscroll-contain",
        @place == :page && "top-14 max-h-[calc(100dvh-4.5rem)]",
        @place == :desk &&
          "bottom-[calc(var(--canvas-dock-top)+1rem)] max-h-[calc(100dvh-var(--canvas-dock-top)-2rem)]"
      ]}
    >
      <div
        hidden
        phx-disconnected={JS.remove_attribute("hidden")}
        phx-connected={JS.set_attribute({"hidden", ""})}
        class="rounded-2xl bg-error-surface px-4 py-3 text-note font-medium text-status-error shadow-lg"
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

  # Says that the CYFR was updated under this page, and loads the page
  # afresh at a press. It stands over everything until then, so it takes a
  # room of its own at the screen's top and what stands there moves down.
  #
  # The page that shows it runs the script and the styling of an earlier
  # release, so it asks nothing new of either: its rules come with it, its
  # classes are ones every page has long used, and Reload is a link to the
  # page's own address, which needs no script. The page's script, where it
  # knows the link (`js/reload.js`), reloads in its place, which keeps the
  # address's fragment too. In the hand the canvas already starts where the
  # head over it ends on the screen (`--head-tall`), so it moves with that.
  defp updated_bar(assigns) do
    ~H"""
    <style>
      :is(.canvas-shell, .aqua-strip, .aqua-strip-people, .aqua-panel, .aqua-panel-error, .settings-overlay, #page-flashes) { margin-top: 3rem; }
      @media (width < 1024px) { :root:has(#aqua-panel-root[data-showing]) .canvas-shell { margin-top: 0; } }
      #page-flashes { max-height: calc(100dvh - 7.5rem); }
    </style>
    <div
      id="page-updated"
      role="status"
      class="fixed top-0 right-0 z-[99999] flex h-12 w-full items-center justify-center gap-3 border-b border-border-default bg-surface-raised px-4 text-note font-medium text-text-primary"
      data-test="updated"
    >
      CYFR was updated. <a href="" data-reload class={button_class("primary", "sm")}>Reload</a>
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
  What every console LiveView's `flash_group/1` needs. The dismissal of a
  flash (`flash/1`): the flash of `key` is cleared only while the message
  the dismissal names is still the one it holds. And `updated?`: whether
  the page that joins loaded another script or styling than this release
  serves (the `phx-track-static` elements of `PrismWeb.Layouts`), which a
  page left open across an update did. Development serves its assets under
  one name whatever they hold, so no page there is told.
  """
  def on_mount(:flash, _params, _session, socket) do
    {:cont,
     socket
     |> Phoenix.Component.assign(:updated?, updated?(socket))
     |> Phoenix.LiveView.attach_hook(:flash_dismiss, :handle_event, &dismiss/3)}
  end

  # A nested view is told nothing of the document it is in, and draws none.
  defp updated?(%{parent_pid: nil} = socket), do: Phoenix.LiveView.static_changed?(socket)
  defp updated?(_nested), do: false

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
  # Buttons
  # ============================================================================

  @doc """
  A button. The main act of a form or a part is `primary`, the one solid
  button there; `ghost` is quiet, for Cancel, Close and each act beside
  the main one; `secondary` is a quiet one with an edge, where a row of
  acts needs them told apart from text; `danger` is an act that removes.
  One that takes no press, unless it is busy, is grey and says so by that.

  `busy` is a press still being worked on, for as long as the server says
  so: the button takes no second press and turns a spinner, with
  `busy_label` ("Checking the code…") in place of its words and as its
  name. Between a press and the server's answer every button turns the
  spinner by itself, and keeps its name.
  Either shows only once the wait has lasted a moment (`waits`, app.css).
  """
  attr :type, :string, default: "button"
  attr :variant, :string, default: "primary", values: ~w(primary secondary ghost danger)
  attr :size, :string, default: "md"
  attr :class, :string, default: ""
  attr :busy, :boolean, default: false
  attr :busy_label, :string, default: nil, doc: "what the press is doing, while `busy`"
  attr :rest, :global, include: ~w(disabled form name value popovertarget popovertargetaction)

  slot :inner_block, required: true

  def button(assigns) do
    assigns =
      assigns
      |> assign(:disabled, assigns.busy or assigns.rest[:disabled] in [true, "true", ""])
      |> update(:rest, &Map.delete(&1, :disabled))

    ~H"""
    <button
      type={@type}
      disabled={@disabled}
      data-busy={@busy}
      aria-busy={@busy && "true"}
      aria-label={@busy && @busy_label}
      class={[button_class(@variant, @size), @class]}
      {@rest}
    >
      <span class="btn-face">
        <span class="btn-words">{render_slot(@inner_block)}</span>
        <span class="btn-wait waits">
          <span
            aria-hidden="true"
            class="h-3.5 w-3.5 shrink-0 animate-spin rounded-full border-2 border-current border-t-transparent"
          />{if @busy, do: @busy_label}
        </span>
      </span>
    </button>
    """
  end

  @doc """
  The look of a button (`button/1`), for a link that is pressed as one and
  for a button that draws its own inside.
  """
  def button_class(variant, size \\ "md"),
    do: [
      "btn inline-flex items-center justify-center gap-2 rounded-full font-semibold transition duration-150 enabled:active:scale-[0.97] disabled:cursor-default motion-reduce:transition-none",
      button_size_class(size),
      button_variant_class(variant)
    ]

  defp button_size_class("sm"), do: "min-h-10 px-3.5 py-1 text-note"
  defp button_size_class("lg"), do: "min-h-12 px-5 py-1.5 text-read"
  defp button_size_class(_), do: "min-h-11 px-5 py-1.5 text-read"

  defp button_variant_class("primary"),
    do: "bg-accent-primary text-on-accent hover:bg-accent-hover"

  defp button_variant_class("secondary"),
    do:
      "border border-border-control bg-surface-raised text-text-primary hover:bg-surface-overlay"

  defp button_variant_class("danger"),
    do: "border border-border-control text-status-error hover:bg-error-surface"

  defp button_variant_class("ghost"),
    do: "text-text-secondary hover:bg-surface-overlay hover:text-text-primary"

  # ============================================================================
  # Badges
  # ============================================================================

  attr :color, :string, default: "gray"
  slot :inner_block, required: true

  def badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center [overflow-wrap:normal] rounded-full px-2.5 py-0.5 text-label font-semibold",
      badge_color_class(@color)
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp badge_color_class("green"),
    do: "bg-work-surface text-status-success"

  defp badge_color_class("red"),
    do: "bg-error-surface text-status-error"

  defp badge_color_class("yellow"),
    do: "bg-warning-surface text-status-warning"

  defp badge_color_class("blue"),
    do: "bg-surface-overlay text-status-info"

  defp badge_color_class(_),
    do: "bg-surface-overlay text-text-secondary"

  # ============================================================================
  # Avatars
  # ============================================================================

  # What tells one person, or one thread, from another: a ground and the
  # ink that is read on it, in light and in dark (which a test measures).
  @tints [
    "bg-work-surface text-status-success",
    "bg-warning-surface text-status-warning",
    "bg-error-surface text-status-error",
    "bg-surface-overlay text-status-info"
  ]

  @doc "The classes of one of a few tints, the same for `key` each time."
  @spec tint(term()) :: String.t()
  def tint(key), do: Enum.at(@tints, :erlang.phash2(key, length(@tints)))

  @doc """
  A person's avatar: their name's first letter on one of a few tints, the
  same for a name each time; `?` on none for nobody named.
  """
  attr :name, :string, default: nil

  def avatar(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "flex h-10 w-10 shrink-0 items-center justify-center rounded-full text-read font-bold",
        if(@name, do: tint(@name), else: "bg-surface-overlay text-text-secondary")
      ]}
    >
      {avatar_initial(@name)}
    </span>
    """
  end

  defp avatar_initial(nil), do: "?"
  defp avatar_initial(name), do: name |> String.first() |> String.upcase()

  # ============================================================================
  # Cards
  # ============================================================================

  attr :class, :string, default: ""
  slot :inner_block, required: true

  def card(assigns) do
    ~H"""
    <div class={["rounded-2xl bg-surface-base p-5", @class]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  A part of a page: its heading, at most one line under it that says what
  the part is for (`explain`), the acts that belong to the whole part, and
  what it holds, on a ground of its own: beside the heading where the page
  has the room, under it where it has not. What needs the page's whole
  width, a table or a long list, is `wide` and stands under its heading at
  every width.
  """
  attr :title, :string, required: true
  attr :explain, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :string, default: ""
  attr :wide, :boolean, default: false
  slot :actions
  slot :inner_block, required: true

  def part(assigns) do
    ~H"""
    <section
      id={@id}
      aria-label={@title}
      class={[
        "grid gap-x-10 gap-y-4 border-t border-border-default pt-8 pb-2",
        not @wide && "@3xl:grid-cols-[31fr_55fr]",
        @class
      ]}
    >
      <div class={[
        "flex flex-wrap items-start justify-between gap-x-4 gap-y-3",
        not @wide && "@3xl:flex-col @3xl:justify-start @3xl:pt-3"
      ]}>
        <div class="min-w-0">
          <h3 class="text-heading font-bold text-text-primary">{@title}</h3>
          <p
            :if={@explain}
            data-explain
            class="mt-1.5 max-w-prose-line text-note text-text-secondary"
          >
            {@explain}
          </p>
        </div>
        <div :if={@actions != []} class="flex shrink-0 items-center gap-2">
          {render_slot(@actions)}
        </div>
      </div>
      <div class="@container min-w-0 self-start rounded-2xl bg-surface-base px-4 py-4 @3xl:px-6 @3xl:py-5">
        {render_slot(@inner_block)}
      </div>
    </section>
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
    <table class="block w-full divide-y divide-border-default @3xl:table @3xl:min-w-full">
      <thead class="sr-only @3xl:not-sr-only">
        <tr>
          <th
            :for={col <- @col}
            class="px-4 py-3 text-left text-label font-semibold text-text-muted"
          >
            {col[:label]}
          </th>
        </tr>
      </thead>
      <tbody class="block divide-y divide-border-default @3xl:table-row-group">
        <tr
          :for={row <- @rows}
          class={[
            "block py-2 hover:bg-surface-overlay/50 transition-colors @3xl:table-row @3xl:py-0",
            @row_click && "cursor-pointer"
          ]}
          phx-click={@row_click && @row_click.(row)}
        >
          <td
            :for={col <- @col}
            data-label={col[:label]}
            class="block px-4 py-1 text-read text-text-primary [overflow-wrap:anywhere] [&_button]:[overflow-wrap:normal] before:block before:text-label before:text-text-muted before:content-[attr(data-label)] @3xl:table-cell @3xl:py-3 @3xl:before:content-none"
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
  # top layer it stands over the strip and everything behind it is
  # inert, so nothing there is pressable; Tab is kept inside it
  # (`focus_wrap/1`). It keeps a margin from the screen's top, a wide
  # sheet too, and a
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
  # own), its top edge fixed, so one that grows or shrinks does it downwards.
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
      class="fixed inset-0 z-50 m-0 h-full max-h-none w-full max-w-none overflow-hidden border-0 bg-transparent px-4 pt-16 pb-4 text-inherit backdrop:bg-transparent"
      phx-mounted={
        JS.ignore_attributes(["open"])
        |> JS.transition({"ease-out duration-200", "opacity-0", "opacity-100"})
      }
      data-cancel={@on_cancel}
    >
      <.focus_wrap
        id={@id <> "-wrap"}
        class={[
          "flex h-full justify-center",
          if(@size == "wide", do: "items-start", else: "items-center")
        ]}
      >
        <div
          class="fixed inset-0 bg-scrim/35"
          phx-click={@on_cancel}
        />
        <div
          data-sheet
          class={[
            "relative z-10 w-full rounded-2xl bg-surface-raised text-text-primary shadow-xl",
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
      <span class="text-read">{@status}</span>
    </span>
    """
  end

  # Indicator colors are mapped per semantic state, not per status string,
  # so /activities (CallLog: pending/success/error), /executions (Execution:
  # running/completed/failed/cancelled) and /enforcements (PolicyLog:
  # allowed/denied/default) render the same state identically.
  #
  # Green pulse — in flight (running, pending)
  # Green       — terminal success (completed, success, ok, healthy, allowed)
  # Red         — terminal failure (failed, error, denied)
  # Amber       — non-error termination or warning (cancelled, degraded)
  # Gray        — unknown
  defp status_dot_class("running"), do: "bg-status-success animate-pulse"
  defp status_dot_class("pending"), do: "bg-status-success animate-pulse"
  defp status_dot_class("completed"), do: "bg-status-success"
  defp status_dot_class("success"), do: "bg-status-success"
  defp status_dot_class("ok"), do: "bg-status-success"
  defp status_dot_class("healthy"), do: "bg-status-success"
  defp status_dot_class("allowed"), do: "bg-status-success"
  defp status_dot_class("failed"), do: "bg-status-error"
  defp status_dot_class("error"), do: "bg-status-error"
  defp status_dot_class("denied"), do: "bg-status-error"
  defp status_dot_class("cancelled"), do: "bg-status-warning"
  defp status_dot_class("degraded"), do: "bg-status-warning"
  defp status_dot_class(_), do: "bg-text-muted"

  # ============================================================================
  # Empty State
  # ============================================================================

  attr :message, :string, default: "No data available"
  slot :inner_block

  def empty_state(assigns) do
    ~H"""
    <div class="flex flex-col items-center justify-center py-12 text-text-muted">
      <p class="text-read">{@message}</p>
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
    <div class={[
      "waits flex items-center justify-center gap-2 py-8 text-read text-text-muted",
      @class
    ]}>
      <span
        class="inline-block h-3 w-3 animate-spin rounded-full border-2 border-border-default border-t-accent-primary"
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
    <div class={[
      "flex flex-col items-center justify-center gap-2 py-8 text-read text-text-muted",
      @class
    ]}>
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
      "flex flex-col items-center justify-center gap-2 py-8 text-read text-status-error",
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

  @doc """
  The look of a field a person types or chooses in (`input/1`,
  `textarea/1`), for one drawn outside them.
  """
  def field_class,
    do:
      "rounded-lg border border-border-control bg-surface-raised px-3.5 py-2.5 text-read text-text-primary placeholder:text-text-muted hover:border-text-muted"

  @doc "The bubble the reader's own words stand in, in a thread and in a chat."
  def bubble_class,
    do: "max-w-[87%] rounded-2xl rounded-br-md bg-surface-overlay px-4 py-2.5 text-text-primary"

  @doc """
  A page's title, the one sentence that says what the page is for
  (`explain`), and the acts that belong to the whole page.
  """
  attr :title, :string, required: true
  attr :explain, :string, default: nil
  slot :actions

  def page_header(assigns) do
    # The acts stand beside the title where they fit, else on lines of their
    # own, as many as they take: no word of theirs widens the page.
    ~H"""
    <div class="flex flex-wrap items-start justify-between gap-x-4 gap-y-3">
      <div class="min-w-0">
        <h2 class="text-title font-bold text-text-primary">{@title}</h2>
        <p :if={@explain} data-explain class="mt-1.5 max-w-prose-line text-read text-text-secondary">
          {@explain}
        </p>
      </div>
      <div :if={@actions != []} class="flex min-w-0 flex-wrap items-center gap-2">
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  # ============================================================================
  # Machine names
  # ============================================================================

  @doc """
  A name the machine reads (an operation, a reference, an id), whole: it
  wraps after one of its marks (`.`, `_`, `:`, `/`, `#`, `@`, `-`), never
  inside a word or a version's numbers, and copies as it is.
  """
  attr :text, :string, required: true

  def machine_name(assigns) do
    # Written as one text, since a space between two parts would be one in
    # the name.
    name =
      ~r/(?<=[._:\/#@-])(?<!\d\.)(?=.)/
      |> Regex.split(assigns.text)
      |> Enum.intersperse({:safe, "<wbr/>"})

    assigns = assign(assigns, :name, name)
    ~H"{@name}"
  end

  @doc """
  The words of a row that open it: a press anywhere on the row does the
  same, and this is the way a keyboard and a screen reader have. `rest`
  carries the row's own `phx-click` and values. `expanded` says whether the
  row stands open, and is left out of a row that leads to another page.
  """
  attr :expanded, :boolean, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def row_open(assigns) do
    ~H"""
    <button
      type="button"
      class="max-w-full break-words text-left hover:underline"
      aria-expanded={if is_boolean(@expanded), do: to_string(@expanded)}
      {@rest}
    >{render_slot(@inner_block)}</button>
    """
  end

  # ============================================================================
  # Filter Pill
  # ============================================================================

  attr :label, :string, required: true
  attr :active, :boolean, default: false
  attr :active_class, :string, default: "bg-work-surface text-status-success"
  attr :class, :string, default: ""
  attr :rest, :global

  def filter_pill(assigns) do
    ~H"""
    <button
      class={[
        "min-h-9 rounded-full px-3.5 py-1 text-note font-semibold transition-colors",
        if(@active,
          do: @active_class,
          else: "bg-surface-overlay text-text-secondary hover:text-text-primary"
        ),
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
        "w-full",
        field_class(),
        @class
      ]}
      aria-describedby={described_by(@rest)}
      {Map.delete(@rest, :"aria-describedby")}
    />
    """
  end

  # What describes a field: the refusal that may stand under it, and
  # whatever else its form names. An element takes one `aria-describedby`.
  defp described_by(rest) do
    ids = [rest[:id] && rest[:id] <> "-refusal", rest[:"aria-describedby"]]
    ids |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.join(" ")
  end

  attr :value, :string, default: nil, doc: "the text it is drawn with"
  attr :class, :string, default: ""

  attr :rest, :global,
    include: ~w(name required placeholder disabled readonly rows id phx-debounce)

  def textarea(assigns) do
    ~H"""
    <textarea
      class={[
        "w-full",
        field_class(),
        @class
      ]}
      aria-describedby={described_by(@rest)}
      {Map.delete(@rest, :"aria-describedby")}
    >{@value}</textarea>
    """
  end

  @doc """
  The control a person types a secret into, the one way a form asks for
  one: a password, a pasted key or code, lines of `FIELD=value`. It sends
  its value under a marked name, which the socket takes out of the event
  (`CyfrWeb.TypedSecrets`), so a form's change holds nothing of it and its
  submit a token the page opens with `CyfrWeb.TypedSecrets.open/3`, under
  `field`. The browser keeps what was typed, so the page draws none of it.
  A box of `lines` may start with `shown`, the stored text an edit is made
  from, which holds no secret: a reference, or a mark where one is stored.
  It stands in an element the page ignores, so a later draw leaves the
  text as the person has it.

  `as` is how it is drawn: `password`, hidden as it is typed; `lines`, a
  text area; or, for what a person checks by eye, `text`, `number`,
  `email`, `url`, `date` or `datetime-local`, each the browser's own kind with the bounds it
  is given. It looks as `input/1` or `textarea/1` does, with `class` added.
  """
  attr :id, :string, required: true
  attr :field, :string, required: true

  attr :as, :string,
    default: "password",
    values: ~w(password text number email url date datetime-local lines)

  attr :shown, :string, default: nil
  attr :class, :string, default: ""

  attr :rest, :global,
    default: %{autocomplete: "off", spellcheck: "false"},
    include: ~w(required placeholder rows disabled min max step minlength maxlength)

  def secret_field(assigns) do
    assigns = assign(assigns, :name, CyfrWeb.TypedSecrets.name(assigns.field))

    ~H"""
    <.textarea
      :if={@as == "lines"}
      id={@id}
      name={@name}
      value={@shown}
      class={@class}
      {@rest}
    />
    <.input :if={@as != "lines"} id={@id} name={@name} type={@as} class={@class} {@rest} />
    """
  end

  @doc """
  A field of a form: its label, the control, at most one line of help
  under it, and, when the press was refused for what this field holds,
  the refusal under it (`refusal`), which the form clears as the field
  changes. `for` is the control's id. In a list of settings, where the
  label is the setting's name and what a person scans for, `setting`
  draws it at the size of what is read.
  """
  attr :label, :string, required: true
  attr :for, :string, default: nil
  attr :setting, :boolean, default: false
  attr :hint, :string, default: nil
  attr :refusal, :string, default: nil
  attr :class, :string, default: ""
  slot :inner_block, required: true

  def form_field(assigns) do
    ~H"""
    <div class={["space-y-2", @class]}>
      <label for={@for} class={form_label_class(@setting)}>{@label}</label>
      {render_slot(@inner_block)}
      <p :if={@hint && !@refusal} class="max-w-prose-line text-note text-text-muted">{@hint}</p>
      <.field_refusal :if={@refusal} id={@for && @for <> "-refusal"}>{@refusal}</.field_refusal>
    </div>
    """
  end

  defp form_label_class(true), do: "block text-read font-semibold text-text-primary"
  defp form_label_class(false), do: "block text-note font-semibold text-text-primary"

  @doc """
  A tick-box row of a form: the box (the slot), its label beside it, at
  most one line of help under the label, and the refusal for what the box
  holds, tied to the box as `form_field/1` ties a field's. `for` is the
  box's id; the help is `<for>-hint` and the refusal `<for>-refusal`, for
  the box's `aria-describedby`.
  """
  attr :label, :string, required: true
  attr :for, :string, required: true
  attr :hint, :string, default: nil
  attr :refusal, :string, default: nil
  attr :class, :string, default: ""
  slot :inner_block, required: true

  def tick_field(assigns) do
    ~H"""
    <div class={["flex items-start gap-2", @class]}>
      {render_slot(@inner_block)}
      <div class="min-w-0 space-y-1">
        <label for={@for} class="block cursor-pointer text-read text-text-primary">{@label}</label>
        <p
          :if={@hint && !@refusal}
          id={@for <> "-hint"}
          class="max-w-prose-line text-note text-text-muted"
        >
          {@hint}
        </p>
        <.field_refusal :if={@refusal} id={@for <> "-refusal"}>{@refusal}</.field_refusal>
      </div>
    </div>
    """
  end

  @doc """
  One of a few, chosen by a press: the chosen one shows itself, which is
  the press's whole answer. Each option is `{value, words}`; a press sends
  `event` with the value under `param`.
  """
  attr :name, :string, required: true, doc: "what is chosen, for a screen reader"
  attr :event, :string, required: true
  attr :param, :string, required: true
  attr :chosen, :string, required: true
  attr :options, :list, required: true

  def segmented(assigns) do
    ~H"""
    <div
      role="group"
      aria-label={@name}
      class="inline-flex max-w-full flex-wrap gap-0.5 rounded-2xl bg-surface-overlay p-1"
    >
      <button
        :for={{value, words} <- @options}
        type="button"
        aria-pressed={to_string(@chosen == value)}
        phx-click={@event}
        {%{"phx-value-" <> @param => value}}
        class={[
          "min-h-9 rounded-full px-4 py-1 text-note font-semibold transition-colors",
          if(@chosen == value,
            do: "bg-accent-primary text-on-accent",
            else: "text-text-secondary hover:text-text-primary"
          )
        ]}
      >
        {words}
      </button>
    </div>
    """
  end

  @doc "Why a press was refused, under the field it is about."
  attr :id, :string, default: nil
  attr :class, :string, default: nil
  slot :inner_block, required: true

  def field_refusal(assigns) do
    ~H"""
    <p
      id={@id}
      role="alert"
      data-refusal
      class={["max-w-prose-line text-note text-status-error", @class]}
    >
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  A quiet button that copies `text`: an address, a key shown once. `what`
  names what is copied for a reader who cannot see what it stands beside.
  The press is answered on the button, by the browser (`assets/js/clipboard.js`):
  it reads "Copied" for a moment, or "Could not copy", and a reader hears
  the same from its status element. Every Copy button is this one. One with
  no `text` copies what its page's own script writes, which answers the same
  (`InvitationQr`), and one with no `icon` saves it as a file, which answers
  "Download started".
  """
  attr :text, :string, default: nil
  attr :what, :string, default: nil
  attr :label, :string, default: "Copy"
  attr :icon, :any, default: "copy"
  attr :variant, :string, default: "ghost"
  attr :size, :string, default: "sm"
  attr :class, :string, default: ""
  attr :rest, :global

  def copy_button(assigns) do
    ~H"""
    <.button
      type="button"
      variant={@variant}
      size={@size}
      class={@class}
      data-copy
      aria-label={@what && "Copy #{@what}"}
      phx-click={@text && JS.dispatch("phx:clipboard", detail: %{text: @text})}
      phx-mounted={JS.ignore_attributes(["data-copied"])}
      {@rest}
    >
      <.icon :if={@icon} name={@icon} class="h-[18px] w-[18px]" /><span data-copy-label>{@label}</span><span
        data-copy-said
        role="status"
        aria-live="polite"
        class="sr-only"
      ></span>
    </.button>
    """
  end

  @doc """
  What few people need, folded under a word that names it: an identifier
  under "Details", the rest of a form under "Advanced". It stays as the
  person left it, open or closed, while the page draws again; `open`
  draws it open from the start.

  With `heading` it is a section of its page: a card whose title is the
  summary, with one line under it (`line`) that stays open or closed.
  """
  attr :id, :string, required: true
  attr :summary, :string, default: "Details"
  attr :open, :boolean, default: false
  attr :heading, :boolean, default: false
  attr :class, :string, default: nil
  slot :line
  slot :inner_block, required: true

  def details_fold(%{heading: true} = assigns) do
    ~H"""
    <details
      id={@id}
      open={@open}
      phx-mounted={JS.ignore_attributes(["open"])}
      class={[
        "group/section scroll-mt-6 rounded-lg border border-border-default bg-surface-raised @3xl:scroll-mt-16",
        @class
      ]}
    >
      <summary class="flex cursor-pointer list-none items-center gap-2 rounded-lg px-5 py-4 select-none hover:bg-surface-overlay [&::-webkit-details-marker]:hidden">
        <.icon
          name="right"
          class="-ml-1 h-[18px] w-[18px] shrink-0 text-text-secondary transition-transform group-open/section:rotate-90"
        />
        <div class="min-w-0">
          <h3 class="text-heading font-semibold text-text-primary">{@summary}</h3>
          <p
            :if={@line != []}
            data-test="section-line"
            class="min-h-[1lh] text-note text-text-secondary"
          >
            {render_slot(@line)}
          </p>
        </div>
      </summary>
      <div class="border-t border-border-default px-5 py-3">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  def details_fold(assigns) do
    ~H"""
    <details
      id={@id}
      open={@open}
      phx-mounted={JS.ignore_attributes(["open"])}
      class={["group/fold text-note text-text-secondary", @class]}
    >
      <summary class="-ml-1 inline-flex min-h-9 cursor-pointer list-none items-center gap-1.5 rounded-full pr-3 pl-1 font-semibold text-text-primary select-none hover:bg-surface-overlay [&::-webkit-details-marker]:hidden">
        <.icon name="right" class="h-[18px] w-[18px] transition-transform group-open/fold:rotate-90" />
        {@summary}
      </summary>
      <div class="mt-3">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  @doc """
  What a press on a row answered, drawn in that row: a refusal as one, what
  was done as a plain line, each of its lines by itself, another party's
  words in an element of their own (`said_line/1`). One answer is drawn at
  a time: `%{kind: :refused | :said, lines: [words]}`.
  """
  attr :answer, :map, required: true

  def row_answer(assigns) do
    ~H"""
    <div data-test="row-answer" data-kind={@answer.kind} class="space-y-1">
      <%= for {line, at} <- Enum.with_index(@answer.lines) do %>
        <.field_refusal :if={@answer.kind == :refused and at == 0}>
          <.said_line id={"row-answer-#{at}"} line={line} />
        </.field_refusal>
        <p
          :if={@answer.kind != :refused or at > 0}
          role="status"
          class="flex max-w-prose-line gap-1.5 text-note text-status-success"
        >
          <.icon
            :if={@answer.kind != :refused and at == 0}
            name="check"
            class="mt-0.5 h-[18px] w-[18px] shrink-0"
          />
          <span class="min-w-0"><.said_line id={"row-answer-#{at}"} line={line} /></span>
        </p>
      <% end %>
    </div>
    """
  end

  @doc """
  The class of a thing just made, which marks it for a moment where it
  now stands: `class={made_class(@made == row.id)}`. A page holds what it last
  made and drops it at the next press, so the mark is drawn once.
  """
  @spec made_class(boolean()) :: String.t() | nil
  def made_class(true), do: "made"
  def made_class(_not_made), do: nil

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
  alone, with the date only when it is not the person's today; `day` the
  day and month alone, with the year only when it is not this one ("Dec
  24"); `seconds` adds the second, where it tells one thing from another.
  """
  attr :at, :any, required: true
  attr :clock, :boolean, default: false
  attr :day, :boolean, default: false
  attr :seconds, :boolean, default: false
  attr :rest, :global

  def local_time(assigns) do
    assigns = update(assigns, :at, &instant/1)

    ~H"""
    <time
      :if={@at}
      datetime={DateTime.to_iso8601(@at)}
      data-local={
        cond do
          @clock -> "clock"
          @day -> "day"
          true -> true
        end
      }
      data-seconds={@seconds}
      {@rest}
    >{utc_text(@at, @day, @seconds)}</time>
    """
  end

  # What a time reads before the page's script runs: in UTC, a day as the
  # script shows one.
  defp utc_text(at, true = _day, _seconds) do
    if at.year == DateTime.utc_now().year,
      do: Calendar.strftime(at, "%b %-d"),
      else: Calendar.strftime(at, "%b %-d, %Y")
  end

  defp utc_text(at, _day, true = _seconds), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")
  defp utc_text(at, _day, _seconds), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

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
  own zone, with its date only when that is not the person's today; words with
  no instant in them as they are.
  """
  attr :words, :any, required: true

  def timed(%{words: {_before, _at, _after}} = assigns) do
    ~H"""
    {elem(@words, 0)}<.local_time at={elem(@words, 1)} clock />{elem(@words, 2)}
    """
  end

  def timed(assigns), do: ~H"{@words}"

  @doc """
  How long ago, or how far ahead, `at` is (`PrismWeb.DisplayHelpers.relative_time/1`):
  "2h ago", "in 3d"; past seven days either way, the instant itself, in
  the person's own zone (`local_time/1`), or its day alone with `day`, for a
  narrow column whose row says the instant where it opens. `exact` puts the
  instant on a line under the span, where no other place on the page shows it.
  """
  attr :at, :any, required: true
  attr :exact, :boolean, default: false
  attr :day, :boolean, default: false

  def ago(assigns) do
    {span, instant} =
      case PrismWeb.DisplayHelpers.relative_time(assigns.at) do
        %DateTime{} = instant -> {nil, instant}
        span -> {span, nil}
      end

    assigns = assign(assigns, span: span, instant: instant)

    ~H"""
    <.local_time :if={@instant} at={@instant} day={@day} />{@span}<.local_time
      :if={@exact and @span}
      at={@at}
      class="block"
    />
    """
  end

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
    <span
      :for={error <- @errors}
      role="alert"
      data-test="upload-refusal"
      class="text-note text-status-error"
    >
      {refusal_words(error)}
    </span>
    """
  end

  defp refusal_words(:too_large), do: "too large, remove it"
  defp refusal_words(:too_many_files), do: "too many files, remove some"
  defp refusal_words(_failed), do: "could not be uploaded, remove it"
end
