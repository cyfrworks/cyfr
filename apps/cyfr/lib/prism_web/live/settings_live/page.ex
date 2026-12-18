# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.Page do
  @moduledoc """
  What the pages of Settings share: the page's frame (`page/1`), with the
  sentence an administrators' page shows anyone else in place of itself,
  and a list that could not be read, kept under its name in `unread` and
  said in its place with the refusal's own sentence, never as none
  (`read/2`, `unread/4`). Times on a page show in the person's own zone
  (`time[data-local]`, which the page's `LocalTimes` hook rewrites).
  """

  use PrismWeb, :html

  alias Phoenix.LiveView.JS
  alias PrismWeb.SystemLayer

  attr :title, :string, required: true
  attr :explain, :string, default: nil, doc: "the one sentence that says what the page is for"
  attr :context, Sanctum.Context, required: true
  attr :loading, :boolean, default: false

  attr :refused, :boolean,
    default: false,
    doc: "an administrators' page opened by someone who is none: none of it is drawn"

  slot :actions
  slot :inner_block, required: true

  def page(assigns) do
    ~H"""
    <div id="settings" class="space-y-6" phx-hook="LocalTimes">
      <.page_header title={@title} explain={@explain}>
        <:actions>{render_slot(@actions)}</:actions>
      </.page_header>

      <p
        :if={@refused}
        role="alert"
        class="text-read text-text-secondary"
        data-test="administrators-only"
      >
        Only an administrator of this CYFR can open this page.
      </p>
      <div :if={@loading and not @refused} class="py-12 text-center text-read text-text-muted">
        Loading…
      </div>
      <%!-- A link to one of the page's sections lands once they are drawn. The
            id makes the body a new element, never the loading line changed. --%>
      <div
        :if={not @loading and not @refused}
        id="settings-body"
        class="space-y-6"
        phx-mounted={JS.dispatch("phx:to-section")}
      >
        {render_slot(@inner_block)}
      </div>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end

  @doc "A list read: whatever it failed with before is gone."
  @spec read(Phoenix.LiveView.Socket.t(), atom()) :: Phoenix.LiveView.Socket.t()
  def read(socket, list), do: update(socket, :unread, &Map.delete(&1, list))

  @doc """
  The list `list`, called `what` to a person, could not be read: `answer`
  is the call's whole answer, whose refusal says why.
  """
  @spec unread(Phoenix.LiveView.Socket.t(), atom(), String.t(), term()) ::
          Phoenix.LiveView.Socket.t()
  def unread(socket, list, what, answer) do
    reason =
      case answer do
        {:error, reason} -> reason
        other -> {:unexpected_shape, other}
      end

    said = "#{what} could not be read: #{PrismWeb.Ops.error_message(reason)}"
    assign(socket, unread: Map.put(socket.assigns.unread, list, said))
  end
end
