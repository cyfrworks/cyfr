# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.InvitationLinks do
  @moduledoc """
  The invitations `invitation.list` answers the person, every one to the
  platform administrator (the People page) and a person's own to anyone
  else (the Account page), a thread's among them: each by whom it is for,
  the place it names, its state and expiry, and, while pending, revoked
  (`invitation.revoke`).

  `made/1` is the invitation just made, where it was made (the People
  page and a chat's invite): to whom to send it, until when it works and
  for whom, and where nobody has its @name yet that they get it first, its link, shown this once, with its QR code, drawn here from
  the link (`PrismWeb.QR`), no service asked and no picture stored, and
  **Copy link**, **Copy QR code** and **Save QR code**. Where this CYFR has
  both the CYFR app's link and a browser address, the box offers one of
  two, "For a browser or phone" first and "For the CYFR app", and the
  link, its code, its buttons and the sentence saying what to do with it
  are the chosen one's: the same invitation and code, used once either
  way. The page's script
  (the `InvitationQr` hook) draws the picture the last two copy and save,
  and shows **Copy QR code** only where the browser can put a picture on
  the clipboard.

  Its controls carry `invitation-name`, `invitation-revoke`,
  `invitation-new`, `invitation-for`, `invitation-terms`,
  `invitation-qr`, `invitation-link`, `invitation-how`, the choice's
  `invitation-way` and the browser's `invitation-browser-` ones beside
  the app's, `invitation-unheld`,
  `invitation-local`, `invitation-copy`, `invitation-copy-qr` and
  `invitation-save-qr`, and the page's sentence for a list that could
  not be read `invitations-unread`.
  """

  use PrismWeb, :html

  alias Phoenix.LiveView.JS

  import PrismWeb.Ops, only: [call_tool: 3, error_message: 1]
  import PrismWeb.SettingsLive.Page, only: [read: 2, unread: 4]

  alias Phoenix.LiveView.Socket
  alias PrismWeb.SystemLayer

  attr :invitations, :list, required: true
  attr :unread, :string, default: nil

  attr :answer, :map,
    default: nil,
    doc: "what a press on a row answered, `%{at: id, kind:, lines:}`, drawn in that row"

  attr :made, :string, default: nil, doc: "the row a press just changed, marked where it stands"

  def links(assigns) do
    ~H"""
    <div :if={@unread} class="mb-4" data-test="invitations-unread">
      <.field_refusal>{@unread}</.field_refusal>
    </div>
    <.table :if={@invitations != []} id="invitation-rows" rows={@invitations}>
      <:col :let={i} label="For">
        <span class={made_class(@made != nil and @made == i[:id])} data-test="invitation-name">{if i[
                                                                                                     :name
                                                                                                   ],
                                                                                                   do:
                                                                                                     "@" <>
                                                                                                       i.name,
                                                                                                   else:
                                                                                                     "Anyone with the link"}</span>
      </:col>
      <:col :let={i} label="Into">{invitation_place(i)}</:col>
      <:col :let={i} label="Made">
        <.local_time at={i[:made_at]} clock data-test="invitation-made" />
      </:col>
      <:col :let={i} label="State">
        <span :if={i[:used_by]} data-test="invitation-used">
          Used by {i.used_by}, <.local_time at={i.used_at} day />
        </span>
        <.badge :if={!i[:used_by]} color={if i[:state] == "pending", do: "green", else: "yellow"}>
          {state_word(i[:state])}
        </.badge>
      </:col>
      <:col :let={i} label="Expires"><.local_time at={i[:expires_at]} /></:col>
      <:col :let={i} label="Actions">
        <.button
          :if={i[:state] == "pending"}
          variant="ghost"
          phx-click="ask_invitation_revoke"
          phx-value-id={i[:id]}
          data-test="invitation-revoke"
        >
          Cancel
        </.button>
        <div :if={@answer && @answer.at == i[:id]} data-test="invitation-answer" class="mt-2">
          <.row_answer answer={@answer} />
        </div>
      </:col>
    </.table>
    """
  end

  @doc """
  What `made/1` shows of the invitation `invitation.create` answered,
  `answer`, with the `name` it is for, or none.
  """
  @spec made(map()) :: map()
  def made(%{invitation: invitation, invitation_url: link} = answer) do
    %{
      id: invitation.id,
      link: link,
      browser: answer[:browser_url],
      local: Map.get(answer, :local_only, false),
      unheld: Map.get(answer, :unheld, false),
      name: invitation[:name],
      expires_at: invitation.expires_at
    }
  end

  attr :made, :map, required: true, doc: "what `made/1` answers"
  attr :id, :string, required: true
  attr :class, :string, default: nil
  attr :close, :string, default: nil, doc: "the event of its Close, where it may be put away"
  attr :reads, :string, default: nil, doc: "what its newcomer reads, where it seats them"

  @doc "The invitation just made (the module doc), shown this once."
  def made_link(assigns) do
    assigns = assign(assigns, :ways, ways(assigns.made))

    ~H"""
    <div
      id={@id}
      data-test="invitation-new"
      role="status"
      phx-hook="InvitationQr"
      phx-mounted={JS.dispatch("phx:reveal")}
      class={["space-y-3 rounded-lg border border-border-default bg-surface-raised p-5", @class]}
    >
      <div class="space-y-1">
        <div class="flex items-start gap-2">
          <p class="min-w-0 flex-1 text-note font-medium text-text-primary" data-test="invitation-for">
            {if @made.name,
              do: "Send this to @" <> @made.name,
              else: "Send this to the person you invite"}
          </p>
          <.button
            :if={@close}
            variant="ghost"
            phx-click={@close}
            data-test="invitation-close"
          >
            Close
          </.button>
        </div>
        <p :if={@reads} class="text-label text-text-secondary" data-test="invitation-reads">
          {@reads}
        </p>
        <p
          id={@id <> "-terms"}
          phx-hook="LocalTimes"
          class="text-label text-text-secondary"
          data-test="invitation-terms"
        >
          It works once, until
          <.local_time at={@made.expires_at} />{if @made.name,
            do: ", and only for @" <> @made.name <> ".",
            else: ", for the first person to open it."}
        </p>
      </div>
      <div
        :if={length(@ways) == 2}
        role="radiogroup"
        aria-label="Where it is opened"
        class="flex flex-wrap gap-2"
        data-test="invitation-ways"
      >
        <button
          :for={{way, first?} <- Enum.zip(@ways, [true, false])}
          id={"#{@id}-#{way.key}-way"}
          type="button"
          role="radio"
          aria-checked={to_string(first?)}
          aria-controls={"#{@id}-#{way.key}"}
          phx-click={choose(@id, @ways, way.key)}
          data-test="invitation-way"
          data-way={way.key}
          class="min-h-11 rounded-full border border-border-control px-5 py-2 text-read font-semibold text-text-primary hover:bg-surface-overlay aria-checked:border-status-success aria-checked:bg-work-surface aria-checked:text-status-success"
        >
          {way.label}
        </button>
      </div>
      <div
        :for={{way, first?} <- Enum.zip(@ways, [true, false])}
        id={"#{@id}-#{way.key}"}
        data-qr-panel
        data-way={way.key}
        class={["flex flex-wrap gap-4", not first? && "hidden"]}
      >
        <div
          data-test={way.test <> "qr"}
          data-qr
          class="shrink-0 self-start rounded-lg bg-[white] [&>svg]:block"
          role="img"
          aria-label="QR code of the link"
        >
          {Phoenix.HTML.raw(PrismWeb.QR.svg(way.link))}
        </div>
        <div class="min-w-0 flex-[1_1_14rem] space-y-2">
          <p class="text-label text-text-secondary" data-test={way.test <> "how"}>{way.how}</p>
          <code
            data-test={way.test <> "link"}
            class="block truncate rounded-md bg-surface-overlay px-2 py-2 text-label text-text-primary"
            title={way.link}
          >{way.link}</code>
          <div class="flex flex-wrap gap-2">
            <.copy_button
              text={way.link}
              label="Copy link"
              variant="primary"
              size="md"
              data-test={way.test <> "copy"}
            />
            <.copy_button
              label="Copy QR code"
              variant="secondary"
              size="md"
              class="hidden"
              data-test={way.test <> "copy-qr"}
              data-qr-copy
            />
            <.copy_button
              label="Save QR code"
              icon={nil}
              variant="secondary"
              size="md"
              data-test={way.test <> "save-qr"}
              data-qr-save
            />
          </div>
        </div>
      </div>
      <p :if={@made.unheld} class="text-label text-status-warning" data-test="invitation-unheld">
        Nobody has @{@made.name} yet. Ask them to get that @name first, then use the link.
      </p>
      <p :if={@made.local} class="text-label text-status-warning" data-test="invitation-local">
        This address opens only on the computer that runs CYFR. To invite someone on another
        computer, make CYFR reachable there first with <code>cyfr access</code>.
      </p>
    </div>
    """
  end

  # The ways an invitation is opened: a browser's link first, since the
  # person invited seldom has the app yet, and the CYFR app's beside it, a
  # choice of two, where this CYFR has both; else
  # the one link it has. One invitation and one code either way.
  defp ways(%{link: "cyfr://" <> _ = link, browser: browser}) when is_binary(browser),
    do: [browser_way(browser, "invitation-browser-"), app_way(link)]

  defp ways(%{link: "cyfr://" <> _ = link}), do: [app_way(link)]
  defp ways(%{link: link}), do: [browser_way(link, "invitation-")]

  defp app_way(link),
    do: %{
      key: "app",
      label: "For the CYFR app",
      link: link,
      test: "invitation-",
      how: "In the CYFR app, under Connect to CYFR Server, scan this code or paste the link."
    }

  defp browser_way(link, test),
    do: %{
      key: "browser",
      label: "For a browser or phone",
      link: link,
      test: test,
      how: "It opens in a browser: scan this code with a phone's camera, or send the link."
    }

  # The choice of `key`: its panel shown, laid out as it is drawn (a shown
  # element is a block unless told), and its radio checked, the other's
  # hidden and unchecked, on the page alone.
  defp choose(id, ways, key) do
    Enum.reduce(ways, %JS{}, fn way, js ->
      chosen? = way.key == key

      js
      |> then(
        &if(chosen?,
          do: JS.show(&1, to: "##{id}-#{way.key}", display: "flex"),
          else: JS.hide(&1, to: "##{id}-#{way.key}")
        )
      )
      |> JS.set_attribute({"aria-checked", to_string(chosen?)}, to: "##{id}-#{way.key}-way")
    end)
  end

  @doc "The invitations read into the socket, newest first."
  @spec load(Socket.t()) :: Socket.t()
  def load(socket, args \\ %{}) do
    case call_tool(socket, "invitation.list", args) do
      {:ok, %{invitations: invitations}} ->
        socket |> read(:invitations) |> assign(:invitations, invitations)

      unread ->
        socket
        |> unread(:invitations, "The invitations", unread)
        |> assign(:invitations, [])
    end
  end

  @doc "The page's question before a link is revoked, answered as `invitation_revoke`."
  @spec ask_revoke(Socket.t(), String.t()) :: Socket.t()
  def ask_revoke(socket, id) do
    invitation = Enum.find(socket.assigns.invitations, &(&1.id == id))

    named =
      case invitation do
        %{name: name} when is_binary(name) -> "for @" <> name
        invitation -> "into " <> invitation_place(invitation)
      end

    # The question names the row it was asked from, by when it was made,
    # which the layer shows in the person's own time (`SystemLayer.ask/3`).
    SystemLayer.ask(
      socket,
      Map.merge(PrismWeb.Ops.asked("invitation.revoke", named), %{
        label: "Cancel the invitation",
        keep: true,
        event: "invitation_revoke",
        params: %{"id" => id},
        made_at: made_at(invitation)
      })
    )
  end

  # When a listed invitation was made, as `invitation.list` writes it.
  defp made_at(%{made_at: made_at}) when is_binary(made_at) do
    case DateTime.from_iso8601(made_at) do
      {:ok, at, _offset} -> at
      _unread -> nil
    end
  end

  defp made_at(_invitation), do: nil

  @doc """
  The link `id` revoked and the list read again. A refusal is the owner's
  sentence alone (a link used meanwhile says so), and the list read again
  offers no Revoke on one no longer pending.
  """
  @spec revoke(Socket.t(), String.t()) ::
          {:ok, String.t(), Socket.t()} | {:error, String.t(), Socket.t()}
  def revoke(socket, id) do
    case call_tool(socket, "invitation.revoke", %{"invitation_id" => id}) do
      {:ok, %{message: message}} ->
        {:ok, message, load(socket)}

      # One gone meanwhile is said so, never as a record not found by its id.
      {:error, {:not_found, _what, _id}} ->
        {:error, "That invitation is no longer here, so there was nothing to cancel.",
         load(socket)}

      {:error, reason} ->
        {:error, error_message(reason), load(socket)}
    end
  end

  # A state as the page says it: one word, Cancel, for what the row's
  # press does and what it did.
  defp state_word("revoked"), do: "cancelled"
  defp state_word(state), do: state

  # Where an invitation seats its newcomer: the thread's title to a viewer
  # seated there, a thread for anyone else, or this CYFR alone.
  defp invitation_place(%{thread_title: title}), do: title
  defp invitation_place(%{thread_id: _id}), do: "a thread"
  defp invitation_place(_none), do: "this CYFR"
end
