# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.InvitationLinks do
  @moduledoc """
  The invitations `invitation.list` answers the person, every one to the
  platform administrator (the People page) and a person's own to anyone
  else (the Account page), a thread's among them: each by the name it
  offers, the installation it is bound to, the place it names, its state
  and expiry, and, while pending, revoked (`invitation.revoke`).

  Its controls carry `invitation-name`, `invitation-bound` and
  `invitation-revoke`, and the page's sentence for a list that could not
  be read `invitations-unread`.
  """

  use PrismWeb, :html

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
      <:col :let={i} label="Their name">
        <span data-test="invitation-name">{i[:name] || "-"}</span>
        <span
          :if={i[:app_code]}
          class="block text-xs text-gray-400"
          data-test="invitation-bound"
        >
          For CYFR app {i[:app_code]} alone
        </span>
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
