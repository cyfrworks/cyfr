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
  **Copy link**, **Copy QR code** and **Save QR code**. The page's script
  (the `InvitationQr` hook) draws the picture the last two copy and save,
  and shows **Copy QR code** only where the browser can put a picture on
  the clipboard.

  Its controls carry `invitation-name`, `invitation-revoke`,
  `invitation-new`, `invitation-for`, `invitation-terms`,
  `invitation-qr`, `invitation-link`, `invitation-browser-link`, `invitation-unheld`,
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

  def links(assigns) do
    ~H"""
    <p :if={@unread} class="text-sm mb-4" role="alert" data-test="invitations-unread">
      {@unread}
    </p>
    <.table :if={@invitations != []} id="invitation-rows" rows={@invitations}>
      <:col :let={i} label="For">
        <span data-test="invitation-name">{if i[:name],
          do: "@" <> i.name,
          else: "Anyone with the link"}</span>
      </:col>
      <:col :let={i} label="Into">{invitation_place(i)}</:col>
      <:col :let={i} label="State">
        <.badge color={if i[:state] == "pending", do: "green", else: "yellow"}>
          {i[:state]}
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
          Revoke
        </.button>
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

  @doc "The invitation just made (the module doc), shown this once."
  def made_link(assigns) do
    assigns = assign(assigns, :app?, String.starts_with?(assigns.made.link, "cyfr://"))

    ~H"""
    <div
      id={@id}
      data-test="invitation-new"
      role="status"
      phx-hook="InvitationQr"
      phx-mounted={JS.dispatch("phx:reveal")}
      class={["flex flex-wrap gap-4 rounded-lg border border-blue-800 bg-blue-950/30 p-3", @class]}
    >
      <div
        data-test="invitation-qr"
        data-qr
        class="shrink-0 self-start rounded-lg bg-white [&>svg]:block"
        role="img"
        aria-label="QR code of the link"
      >
        {Phoenix.HTML.raw(PrismWeb.QR.svg(@made.link))}
      </div>
      <div class="min-w-0 flex-[1_1_14rem] space-y-2">
        <p class="text-sm font-medium text-gray-100" data-test="invitation-for">
          {if @made.name,
            do: "Send this to @" <> @made.name,
            else: "Send this to the person you invite"}
        </p>
        <p
          id={@id <> "-terms"}
          phx-hook="LocalTimes"
          class="text-xs text-gray-400"
          data-test="invitation-terms"
        >
          It works once, until
          <.local_time at={@made.expires_at} />{if @made.name,
            do: ", and only for @" <> @made.name <> ".",
            else: ", for the first person to open it."}
          {if @app?,
            do: "In the CYFR app, under Connect to CYFR Server, scan this code or paste the link.",
            else: "It opens in a browser."}
        </p>
        <code
          data-test="invitation-link"
          class="block truncate rounded bg-gray-800 px-2 py-2 text-xs text-gray-200"
          title={@made.link}
        >{@made.link}</code>
        <p :if={@made.browser} class="text-xs text-gray-400">
          In a browser, the same link:
          <span data-test="invitation-browser-link" class="select-all break-all text-gray-200">{@made.browser}</span>
        </p>
        <p :if={@made.unheld} class="text-xs text-yellow-400" data-test="invitation-unheld">
          Nobody has @{@made.name} yet. Ask them to get that @name first, then use the link.
        </p>
        <p :if={@made.local} class="text-xs text-yellow-400" data-test="invitation-local">
          This address opens only on this computer. To invite someone on another computer, make
          CYFR reachable there first with <code>cyfr access</code>.
        </p>
        <div class="flex flex-wrap gap-2">
          <.button
            data-test="invitation-copy"
            phx-click={JS.dispatch("phx:clipboard", detail: %{text: @made.link})}
          >
            Copy link
          </.button>
          <.button variant="secondary" class="hidden" data-test="invitation-copy-qr" data-qr-copy>
            Copy QR code
          </.button>
          <.button variant="secondary" data-test="invitation-save-qr" data-qr-save>
            Save QR code
          </.button>
        </div>
      </div>
    </div>
    """
  end

  @doc "The invitations read into the socket, newest first."
  @spec load(Socket.t()) :: Socket.t()
  def load(socket) do
    case call_tool(socket, "invitation.list", %{}) do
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
    named =
      case Enum.find(socket.assigns.invitations, &(&1.id == id)) do
        %{name: name} when is_binary(name) -> "for " <> name
        invitation -> "into " <> invitation_place(invitation)
      end

    SystemLayer.ask(
      socket,
      Map.merge(PrismWeb.Ops.asked("invitation.revoke", named), %{
        label: "Revoke link",
        event: "invitation_revoke",
        params: %{"id" => id}
      })
    )
  end

  @doc """
  The link `id` revoked and the list read again. A refusal is the owner's
  sentence alone (a link used meanwhile says so), and the list read again
  offers no Revoke on one no longer pending.
  """
  @spec revoke(Socket.t(), String.t()) ::
          {:ok, String.t(), Socket.t()} | {:error, String.t(), Socket.t()}
  def revoke(socket, id) do
    case call_tool(socket, "invitation.revoke", %{"invitation_id" => id}) do
      {:ok, %{message: message}} -> {:ok, message, load(socket)}
      {:error, reason} -> {:error, error_message(reason), load(socket)}
    end
  end

  # Where an invitation seats its newcomer: the thread's title to a viewer
  # seated there, a thread for anyone else, or this CYFR alone.
  defp invitation_place(%{thread_title: title}), do: title
  defp invitation_place(%{thread_id: _id}), do: "a thread"
  defp invitation_place(_none), do: "this CYFR"
end
