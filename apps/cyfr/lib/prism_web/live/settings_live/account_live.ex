# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.AccountLive do
  @moduledoc """
  Settings' Account page: who the person is to this CYFR.

    * **Your @name** — the person's name (`PrismWeb.IdentityCard`). A
      person with no name recorded here types the name their account
      holds, which is recorded once cyfr.run says it is theirs
      (`session.name`). How the session signed in is said only when it is
      not the account's own sign-in: a device of the account, an API key.
      The account's identifier and this CYFR's id for the person stand
      under Details, each with its Copy, and nowhere else. The account
      itself, its keys and its recovery code, are the account pages'.
    * **Sign out** — in a browser alone: in the CYFR app and on the box's
      screen signing out is theirs. It ends the session this browser holds
      and nothing else (`POST /auth/logout`).
    * **Invitation links** — the links the person made themselves, once
      they made one (`PrismWeb.SettingsLive.InvitationLinks`), an
      administrator's too: everyone's are on the People page alone. A
      Cancel answers in its row: the row reads cancelled and is marked, or
      says why not; a notice says it only where the row is gone.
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
     |> assign(:name_error, nil)
     # What the last press on an invitation's row answered, and the row it
     # changed; both go at the next press.
     |> assign(:answer, nil)
     |> assign(:made, nil)}
  end

  @impl true
  # The name the person's account holds, recorded once cyfr.run says so.
  # Each answer, a refusal too, ends the button's "Checking…" with the
  # event's reply; a refusal stands until the field changes or is sent again.
  def handle_event("identity_name", %{"name" => name}, socket) when is_binary(name) do
    socket = assign(socket, :name_error, nil)

    case call_tool(socket, "session.name", %{"name" => name}) do
      {:ok, %{name: recorded}} ->
        {:noreply, socket |> assign(:name, recorded) |> assign(:name_error, nil)}

      {:error, reason} ->
        {:noreply, assign(socket, :name_error, error_message(reason))}
    end
  end

  def handle_event("identity_name_changed", _params, socket),
    do: {:noreply, assign(socket, :name_error, nil)}

  def handle_event("ask_invitation_revoke", %{"id" => id}, socket),
    do: {:noreply, socket |> assign(answer: nil, made: nil) |> InvitationLinks.ask_revoke(id)}

  def handle_event("invitation_revoke", %{"id" => id}, socket) do
    case InvitationLinks.revoke(socket, id) do
      {:ok, message, socket} ->
        socket = own_invitations(socket)

        # The row now reads cancelled, which is the answer.
        if listed?(socket, id),
          do: {:noreply, assign(socket, :made, id)},
          else: {:noreply, put_flash(socket, :info, message)}

      {:error, message, socket} ->
        socket = own_invitations(socket)

        if listed?(socket, id),
          do: {:noreply, assign(socket, :answer, %{at: id, kind: :refused, lines: [message]})},
          else: {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp listed?(socket, id), do: Enum.any?(socket.assigns.invitations, &(&1.id == id))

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

  # How this page's session signed in, in words, where that says something:
  # the account's own sign-in, a passkey's in a browser or in the CYFR app
  # (`Sanctum.Session`), is the plain case and says nothing.
  defp signed_in_with(:device), do: "a device of your account"
  defp signed_in_with(:api_key), do: "an API key"
  defp signed_in_with(_account_or_unknown), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <.page title="Account" explain="Who you are on this CYFR." context={@context} loading={@loading}>
      <.part id="account-you" title="Your @name">
        <div class="space-y-4">
          <IdentityCard.card name={@name} error={@name_error} />
          <p
            :if={signed_in_with(@context.auth_method)}
            class="text-read text-text-secondary"
            data-test="auth-method"
          >
            Signed in with {signed_in_with(@context.auth_method)}.
          </p>
          <.details_fold id="account-details">
            <dl class="space-y-3" data-test="account-details">
              <div :if={@identifier} class="space-y-1">
                <dt class="text-label text-text-muted">Account id</dt>
                <dd class="flex flex-wrap items-start gap-2">
                  <span
                    data-test="identity-identifier"
                    class="min-w-0 flex-1 font-mono text-note text-text-primary [overflow-wrap:anywhere]"
                  >
                    {@identifier}
                  </span>
                  <.copy_button text={@identifier} what="your account id" />
                </dd>
              </div>
              <div class="space-y-1">
                <dt class="text-label text-text-muted">User id</dt>
                <dd class="flex flex-wrap items-start gap-2">
                  <span
                    data-test="identity-user-id"
                    class="min-w-0 flex-1 font-mono text-note text-text-primary [overflow-wrap:anywhere]"
                  >
                    {@context.user_id}
                  </span>
                  <.copy_button text={@context.user_id} what="your user id" />
                </dd>
              </div>
            </dl>
          </.details_fold>
        </div>
      </.part>

      <.part
        :if={!PrismWeb.DeviceUnlockController.shell?(@context)}
        id="account-sign-out"
        title="Sign out"
        explain="Ends your sign-in in this browser. Signing in again with your @name brings everything back."
      >
        <%!-- A plain form, so the sign-out is the browser's own POST with
              its token, and its button is the shared one. --%>
        <.form for={%{}} id="settings-sign-out" action={~p"/auth/logout"} method="post">
          <.button type="submit" variant="secondary">
            <.icon name="logout" class="h-4 w-4" /> Sign out
          </.button>
        </.form>
      </.part>

      <section
        :if={@invitations != [] or @unread[:invitations]}
        id="invite-cyfr"
        data-test="invite-cyfr"
      >
        <.part
          title="Invitation links"
          explain="The links you made. Each works once and expires after seven days."
        >
          <InvitationLinks.links
            invitations={@invitations}
            unread={@unread[:invitations]}
            answer={@answer}
            made={@made}
          />
        </.part>
      </section>
    </.page>
    """
  end
end
