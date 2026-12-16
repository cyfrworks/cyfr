# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.AccountLive do
  @moduledoc """
  Settings' Account page: who the person is to this CYFR.

    * **Your @name** — the identity card (`PrismWeb.IdentityCard`): the
      person's name and their account's identifier. A person with no name
      recorded here types the name their account holds, which is recorded
      once cyfr.run says it is theirs (`session.name`). The account itself,
      its keys and its recovery code, are the account pages'.
    * **Invitation links** — the links the person made themselves, once
      they made one (`PrismWeb.SettingsLive.InvitationLinks`), an
      administrator's too: everyone's are on the People page alone.
    * **Sign out** — in a browser alone: in the CYFR app and on the box's
      screen signing out is theirs.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  alias PrismWeb.IdentityCard
  alias PrismWeb.SettingsLive.InvitationLinks

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: send(self(), :load)

    {:ok,
     socket
     |> assign(:page_title, "Account")
     |> assign(:active_nav, "account")
     |> assign(:loading, true)
     |> assign(:unread, %{})
     |> assign(:invitations, [])
     |> assign(:identifier, nil)
     |> assign(:name, socket.assigns.context.namespace)
     |> assign(:name_error, nil)}
  end

  @impl true
  # The name the person's account holds, recorded once cyfr.run says so.
  def handle_event("identity_name", %{"name" => name}, socket) when is_binary(name) do
    case call_tool(socket, "session.name", %{"name" => name}) do
      {:ok, %{name: recorded}} ->
        {:noreply, socket |> assign(:name, recorded) |> assign(:name_error, nil)}

      {:error, reason} ->
        {:noreply, assign(socket, :name_error, error_message(reason))}
    end
  end

  def handle_event("ask_invitation_revoke", %{"id" => id}, socket),
    do: {:noreply, InvitationLinks.ask_revoke(socket, id)}

  def handle_event("invitation_revoke", %{"id" => id}, socket) do
    case InvitationLinks.revoke(socket, id) do
      {:ok, message, socket} ->
        {:noreply, socket |> own_invitations() |> put_flash(:info, message)}

      {:error, message, socket} ->
        {:noreply, socket |> own_invitations() |> put_flash(:error, message)}
    end
  end

  @impl true
  def handle_info(:load, socket),
    do:
      {:noreply,
       socket
       |> InvitationLinks.load()
       |> own_invitations()
       |> load_identifier()
       |> assign(:loading, false)}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The links the person issued, and none of anyone else's: an administrator
  # is answered everyone's, which this page keeps no hold of.
  defp own_invitations(%{assigns: %{context: %{user_id: user_id}}} = socket),
    do: update(socket, :invitations, &Enum.filter(&1, fn i -> i.issued_by == user_id end))

  # The account's identifier, as this CYFR's row for the person names it.
  defp load_identifier(socket) do
    case Sanctum.Tenancy.Users.identifier(
           socket.assigns.context.instance,
           socket.assigns.context.user_id
         ) do
      {:ok, identifier} -> assign(socket, :identifier, identifier)
      {:error, _unread} -> assign(socket, :identifier, nil)
    end
  end

  # How this page's session signed in, in words: every console session
  # is an account's sign-in, a passkey's or a device's approval, in a
  # browser or in the CYFR app (`Sanctum.Session`).
  defp signed_in_with(:session), do: "your account"
  defp signed_in_with(:device), do: "a device of your account"
  defp signed_in_with(:api_key), do: "an API key"
  defp signed_in_with(_other), do: "-"

  @impl true
  def render(assigns) do
    ~H"""
    <.page title="Account" context={@context} loading={@loading}>
      <:actions>
        <.link
          :if={!PrismWeb.DeviceUnlockController.shell?(@context)}
          id="settings-sign-out"
          href={~p"/auth/logout"}
          method="post"
          class="inline-flex items-center gap-2 rounded-lg px-4 py-2 text-sm font-medium bg-gray-700 text-gray-200 hover:bg-gray-600 transition-colors"
        >
          <.icon name="logout" class="h-4 w-4" /> Sign out
        </.link>
      </:actions>

      <.card>
        <IdentityCard.card name={@name} identifier={@identifier} error={@name_error} />
      </.card>

      <.card>
        <h3 class="text-sm font-medium text-gray-400 mb-4">User Profile</h3>
        <dl class="grid grid-cols-2 gap-4">
          <div>
            <dt class="text-xs text-gray-500 uppercase">Namespace</dt>
            <dd class="text-sm text-white mt-1">
              {assigns[:personal_namespace_slug] || "(not claimed)"}
            </dd>
          </div>
          <div>
            <dt class="text-xs text-gray-500 uppercase">Email</dt>
            <dd class="text-sm text-white mt-1">{@context.email || "-"}</dd>
          </div>
          <div>
            <dt class="text-xs text-gray-500 uppercase">Provider</dt>
            <dd class="text-sm text-white mt-1">{@context.provider}</dd>
          </div>
          <div>
            <dt class="text-xs text-gray-500 uppercase">Signed in with</dt>
            <dd class="text-sm text-white mt-1" data-test="auth-method">
              {signed_in_with(@context.auth_method)}
            </dd>
          </div>
          <div class="col-span-2">
            <dt class="text-xs text-gray-500 uppercase">User ID</dt>
            <dd class="text-xs text-gray-400 mt-1 font-mono break-all">{@context.user_id}</dd>
          </div>
        </dl>
      </.card>

      <.card :if={@invitations != [] or @unread[:invitations]}>
        <section id="invite-cyfr" data-test="invite-cyfr">
          <h3 class="text-sm font-medium text-gray-400 mb-1">Invitation links</h3>
          <p class="text-xs text-gray-500 mb-4">
            The links you made. Each works once and expires after seven days.
          </p>
          <InvitationLinks.links invitations={@invitations} unread={@unread[:invitations]} />
        </section>
      </.card>
    </.page>
    """
  end
end
