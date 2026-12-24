# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Hook do
  @moduledoc """
  How a view hears its system layer. A view that embeds the layer
  (`<.live_component module={PrismWeb.SystemLayer} …>`) mounts this hook
  (`on_mount PrismWeb.SystemLayer.Hook`), and every report the layer
  sends it, `{:system_layer, id, outcome}`, is handled here and never
  reaches the view's own `handle_info/2`. Each report is taken, in order:

    * relayed — a report on a prompt the view placed for a nested view
      (`PrismWeb.SystemLayer.relay/4`) goes back to that view
      (`PrismWeb.SystemLayer.relayed/2`);
    * the view's own — a report on a prompt the view placed itself and
      follows by its id (a grant it asked for, a recovery or sharing
      prompt) is the view's `c:system_layer_report/3`, when it answers
      `{:noreply, socket}`;
    * the default — every other report is the view's held asks'
      (`PrismWeb.SystemLayer.reported/2`): a change it asked for that was
      confirmed is repeated by the view's `c:system_layer_repeat/4`, and a
      change that ended lets its secret go; a share its sheet made is said
      (`PrismWeb.SystemLayer.Share.made/1`). A report the view holds
      nothing under, the layer's refusal of a malformed prompt (`id`
      nil) among them, changes nothing and is said nowhere.

  A page's yes or no (`PrismWeb.SystemLayer.ask/3`) answered yes comes
  back as `{:system_layer_ask, event, params}`, the event and params the
  view named as it asked, and runs as that event (`handle_event/3`).

  A page a card opens (`{:system_layer_page, path}`) is moved to from
  here, once the card has ended.

  What a card's no could not do is said on the page
  (`{:system_layer_said, sentence}`), since the card has left it: by the
  view that renders this one, where there is one, whose page it is.

  A page that lost its connection and came back takes up the changes it
  still waits on (`PrismWeb.SystemLayer.returned/1`) as it mounts.

  Only a view's mount can read which app its page is drawn in and what
  its page is known by, and a component's cannot. The hook reads both
  before the layer mounts and keeps them for the view's process
  (`older_app?/0`, `page_mark/0`), so the layer knows them before it draws
  its first card.

  The hook is mounted after `CyfrWeb.ContextGuard`, so the guard's
  freshness rule has run on the view's context before a report can
  repeat a change under it. The layer's id is the view's own choice, in
  the embed; the hook reads no id.
  """

  alias Phoenix.LiveView
  alias Phoenix.LiveView.Socket
  alias PrismWeb.DeviceUnlockController
  alias PrismWeb.SystemLayer

  @older_app {__MODULE__, :older_app}
  @page_mark {__MODULE__, :page_mark}

  @doc """
  A report on a prompt the view placed and follows itself: `{:noreply,
  socket}` once handled, or `:pass` to leave it to the default. `id` is
  nil for a prompt the layer refused as malformed.
  """
  @callback system_layer_report(id :: String.t() | nil, outcome :: term(), Socket.t()) ::
              {:noreply, Socket.t()} | :pass

  @doc """
  A change the view asked for under `tag` (`PrismWeb.SystemLayer.call/5`)
  was confirmed: the view makes it again, once, through `call/5` with
  the same `tag`.
  """
  @callback system_layer_repeat(tag :: term(), tool :: String.t(), args :: map(), Socket.t()) ::
              {:noreply, Socket.t()}

  @optional_callbacks system_layer_report: 3, system_layer_repeat: 4

  @doc false
  def on_mount(:default, _params, _session, socket) do
    # A nested view has connect info of its own only once connected, and the
    # layer reads what waits only then.
    older =
      LiveView.connected?(socket) and
        DeviceUnlockController.shell?(socket.assigns[:context]) and
        DeviceUnlockController.older_app?(LiveView.get_connect_info(socket, :user_agent))

    Process.put(@older_app, older)
    mark = LiveView.connected?(socket) && LiveView.get_connect_params(socket)["page_secret"]
    Process.put(@page_mark, if(is_binary(mark), do: mark))
    socket = if LiveView.connected?(socket), do: SystemLayer.returned(socket), else: socket
    {:cont, LiveView.attach_hook(socket, __MODULE__, :handle_info, &on_info/2)}
  end

  @doc """
  Whether the view this process runs is the page of a CYFR app too old to
  show a confirmation.
  """
  @spec older_app?() :: boolean()
  def older_app?, do: Process.get(@older_app, false)

  @doc """
  What the page of the view this process runs is known by across its
  reconnects: the digest `CyfrWeb.LiveSerializer` makes of the secret the
  page keeps in its memory (`assets/js/page_secret.js`), from which nobody
  can join as that page; nil for a page that is not connected or sent none.
  """
  @spec page_mark() :: String.t() | nil
  def page_mark, do: Process.get(@page_mark)

  defp on_info({:system_layer, id, outcome} = report, socket) do
    case SystemLayer.relayed(socket, report) do
      {:relayed, socket} ->
        {:halt, socket}

      :none ->
        case own(socket, id, outcome) do
          {:noreply, socket} -> {:halt, socket}
          :pass -> {:halt, reported(socket, report)}
        end
    end
  end

  defp on_info({:system_layer_ask, event, params}, %Socket{view: view} = socket) do
    case view.handle_event(event, params, socket) do
      {:noreply, socket} -> {:halt, socket}
      {:reply, _reply, socket} -> {:halt, socket}
    end
  end

  defp on_info({:system_layer_page, path}, socket),
    do:
      {:halt,
       LiveView.push_navigate(socket,
         to: PrismWeb.Focus.path(socket.assigns[:athanor_route], path)
       )}

  defp on_info({:system_layer_said, _sentence} = said, %Socket{parent_pid: page} = socket)
       when is_pid(page) do
    send(page, said)
    {:halt, socket}
  end

  defp on_info({:system_layer_said, sentence}, socket),
    do: {:halt, LiveView.put_flash(socket, :error, sentence)}

  defp on_info({:system_layer_away, page}, socket),
    do: {:halt, SystemLayer.away(socket, page)}

  defp on_info(_message, socket), do: {:cont, socket}

  defp own(%Socket{view: view} = socket, id, outcome) do
    if function_exported?(view, :system_layer_report, 3),
      do: view.system_layer_report(id, outcome, socket),
      else: :pass
  end

  defp reported(socket, {:system_layer, "share-" <> _digest, :confirmed}),
    do: SystemLayer.Share.made(socket)

  defp reported(socket, report) do
    case SystemLayer.reported(socket, report) do
      {:ok, socket} ->
        socket

      {:repeat, tag, tool, args, %Socket{view: view} = socket} ->
        # A repeat exists only for a change the view asked for without a
        # form, so the view that asked defines its repeat.
        {:noreply, socket} = view.system_layer_repeat(tag, tool, args, socket)
        socket
    end
  end
end
