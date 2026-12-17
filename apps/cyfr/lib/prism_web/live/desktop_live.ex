# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.DesktopLive do
  @moduledoc """
  The desktop alone, at `/`, `/a` and `/a/<athanor>`: the page that draws
  nothing over the person's desktop, so sign-in lands there. The desktop
  itself is `PrismWeb.ShellLive`, which the session's root layout renders
  beside every page of the session; this page is what stands in the
  page's place while no Dashboard page is open over it. A Dashboard page's
  close asks the desktop for the canvas it shows, and the page moves to
  that thread's address (`thread_path/2`; `PrismWeb.ShellLive`,
  `show_canvas`).

  A thread's address, `/a/<athanor>/workspace/<id>` (`thread_path/2`), a
  workspace thread's or a shared thread's, is this page too: the desktop's
  own hook reads the thread from it and the shell picks that thread, as
  its lookup admits it (`PrismWeb.ShellLive`), so the page does nothing
  with it.

  A visit's address, `/visit/<share>`, the same for every person the
  share reaches and naming no athanor, is this page too: the desktop's
  own hook hands the share to the shell, which opens the visit as the
  share admits the person now (`PrismWeb.ShellLive`, `open_visit`), so
  the page does nothing with it.

  `?publisher=<p>&tincture_name=<n>` (the palette's and Aqua's
  `ui.tincture.focus`) asks the desktop to open that tincture; the
  desktop's own hook reads it from this page's address and hands it to
  the shell (`PrismWeb.ShellLive`, `focus_named`), so the page does
  nothing with it. Once the shell has acted on it, the hook patches this
  page to the address of the thread the desktop shows in the named one's
  place (`thread_path/2`), which is why the page takes params at all. A
  person with no athanor of their own is sent to sign in again.

  It holds the page's system layer (`PrismWeb.SystemLayer`), as every
  page that asks does: on the desktop it is the one that draws the
  person's confirmations and their restore checklist, since the desktop's
  own layer draws only its own prompts.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  @impl true
  def mount(_params, _session, socket) do
    case socket.assigns[:athanor] do
      nil ->
        {:ok, redirect(socket, to: "/login?error=no_athanor")}

      _athanor ->
        {:ok, socket |> assign(:page_title, "Canvas") |> assign(:overlay, false)}
    end
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={PrismWeb.SystemLayer}
      id={PrismWeb.SystemLayer.layer_id()}
      context={@context}
      athanor_route={@athanor_route}
      athanor_name={@athanor && @athanor.name}
    />
    """
  end

  @doc "The desktop's address for the athanor route `route`: `/a/<route>`, or `/` for none."
  @spec path(String.t() | nil) :: String.t()
  def path(route), do: PrismWeb.Focus.path(route, "")

  @doc """
  Whether `path` is one of this page's own addresses, the canvas's: the
  router serves it with this view. Every other address of the session is
  a Dashboard page drawn over the canvas (`PrismWeb.ShellLive`'s
  `covered`).
  """
  @spec own?(String.t()) :: boolean()
  def own?(path) when is_binary(path) do
    case Phoenix.Router.route_info(CyfrWeb.Router, "GET", path, "") do
      %{phoenix_live_view: live} when is_tuple(live) -> elem(live, 0) == __MODULE__
      _other -> false
    end
  end

  @doc """
  The address of thread `subject` in the athanor `route` names: any
  thread's id, a workspace thread's or a shared thread's,
  `/a/<route>/workspace/<id>`, and the daily thread's, the desktop's
  (`path/1`).
  """
  @spec thread_path(String.t() | nil, String.t()) :: String.t()
  def thread_path(route, "daily"), do: path(route)

  def thread_path(route, id) when is_binary(id),
    do: PrismWeb.Focus.path(route, "/workspace/" <> URI.encode(id, &URI.char_unreserved?/1))

  @doc """
  The desktop of the athanor `route` names with the shared thread `id`'s
  chat open before the person: the shell's key `threads` with its `ref`
  (`PrismWeb.ShellLive`), as the palette opens one.
  """
  @spec chat_path(String.t(), String.t()) :: String.t()
  def chat_path(route, id) when is_binary(route) and is_binary(id),
    do: PrismWeb.Focus.path(route, "?" <> URI.encode_query(shell: "threads", ref: id))
end
