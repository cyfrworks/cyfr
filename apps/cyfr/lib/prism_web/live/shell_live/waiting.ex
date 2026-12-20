# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLive.Waiting do
  @moduledoc """
  What waits for the person, counted for the dock (`PrismWeb.CanvasLive`),
  which the shell (`PrismWeb.ShellLive`) holds as `waiting`:

    * `answers`, how many of the person's confirmations, reagents'
      questions and frames' requests wait for their answer: the items of
      attention's one list, the person's `attention.changes`
      (`Cyfr.Providers.Attention`), that the system layer presents, whose
      destination is a `ref`. The stream is opened through the gate
      (`Sanctum.Gate.open_stream/3`) and opened again at its grant's
      deadline; the count is read again whenever the stream says an item
      moved and at each press of it, since a record that expires is told
      only when its asker repeats. A frame's request waits in the shell
      of the tab whose frame asked: it is counted here, and ends when
      decided there or at its expiry.
    * `offers`, how many files people have offered the person and wait
      for their answer (`file.offers`), read again whenever their own
      topic, `Cyfr.Bus.file_offers/1`, says one moved.
    * `passkeys`, how many passkeys browsers offered wait to be added to
      their account (`PrismWeb.WaitingPasskeys`).
    * `canvas`, the shipped canvas the person's threads are drawn on, by
      its `name`, that they changed and a newer shipped `version` is
      offered for (`Compendium.canvas_offers/2`), or nil: the canvas their layout names for
      the daily thread or for workspace threads (`layout.get`'s `daily`
      and `workspace`), the daily thread's first. It is read again
      (`canvas/1`) whenever the shell reads its tinctures again or hears
      the person's layout published, so it goes once the update is
      taken. One the person put away (`put_away/1`) is kept in their own
      preferences, one key of `users.prefs` for each
      (`canvas_newer_closed:<athanor>:<name>:<version>`, set alone against
      what the store holds then), so two of the person's screens never
      lose each other's; it is not told again for that version, and a
      later version is.

  A count that cannot be read keeps the one last shown. The shell
  subscribes itself to its athanor's notices, which carry a passkey's
  news; this module subscribes to the rest.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Cyfr.Bus
  alias Cyfr.Bus.Notify
  alias PrismWeb.WaitingPasskeys

  @answers "attention.changes"

  # What begins each key of `users.prefs` that holds a canvas's version the
  # person put away.
  @closed "canvas_newer_closed:"

  @type t :: %{
          answers: non_neg_integer(),
          offers: non_neg_integer(),
          passkeys: non_neg_integer(),
          canvas: nil | %{name: String.t(), version: String.t()}
        }

  @doc "Nothing waiting, and no stream heard: the shell's assigns before it connects."
  @spec init(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> assign(:waiting, %{answers: 0, offers: 0, passkeys: 0, canvas: nil})
    |> assign(:hearing, nil)
  end

  @doc "The connected shell's first read of each count, and its subscriptions."
  @spec start(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def start(%{assigns: %{context: ctx}} = socket) do
    if is_binary(ctx.user_id),
      do: Bus.subscribe_global(ctx.instance, Bus.file_offers(ctx.user_id))

    socket |> passkeys() |> offers() |> canvas() |> hear()
  end

  @doc "Whether any of it waits."
  @spec any?(t()) :: boolean()
  def any?(waiting),
    do:
      waiting.answers > 0 or waiting.offers > 0 or waiting.passkeys > 0 or
        waiting.canvas != nil

  @doc """
  The newer version of the person's canvas, read again: the first offer
  of an update (`Compendium.canvas_offers/2`) to a canvas their layout
  names that they have not put away at that version, or none. A layout
  or preferences that cannot be read keep what was last shown.
  """
  @spec canvas(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def canvas(%{assigns: %{context: ctx}} = socket) do
    with true <- is_binary(ctx.user_id),
         {:ok, %{document: document}} <- PrismWeb.Ops.call_tool(ctx, "layout.get", %{}),
         {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id) do
      drawn_on = for key <- ["daily", "workspace"], name = local_name(document[key]), do: name

      offers =
        for %{held: held} = offer <-
              Compendium.canvas_offers(ctx, Prism.TinctureRegistry.list_tinctures(ctx)),
            held != nil,
            not closed?(user, ctx, offer),
            into: %{},
            do: {offer.name, %{name: offer.name, version: offer.version}}

      put(socket, :canvas, Enum.find_value(drawn_on, &offers[&1]))
    else
      _unread -> socket
    end
  end

  @doc """
  The canvas line put away: the version it tells is kept under the
  canvas's name in the person's own preferences, and what waits is read
  again. A write that fails leaves the line.
  """
  @spec put_away(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def put_away(
        %{assigns: %{context: ctx, waiting: %{canvas: %{name: name, version: version}}}} = socket
      ) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, ctx.user_id),
         {:ok, _user} <-
           Sanctum.Tenancy.Users.put_prefs(ctx.instance, user, %{
             closed_key(ctx, name, version) => true
           }) do
      canvas(socket)
    else
      _unwritten -> socket
    end
  end

  def put_away(socket), do: socket

  defp closed_key(%{athanor_id: athanor}, name, version),
    do: @closed <> to_string(athanor) <> ":" <> name <> ":" <> version

  defp closed?(user, ctx, %{name: name, version: version}),
    do: Sanctum.Tenancy.Users.prefs(user)[closed_key(ctx, name, version)] == true

  # The name of the shipped line's canvas a layout's key names, nil for
  # another publisher's or none.
  defp local_name(ref) when is_binary(ref) do
    local = Prima.EntryPath.default_publisher()

    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{namespace: ^local, name: name}} -> name
      _other -> nil
    end
  end

  defp local_name(_none), do: nil

  @doc "The count's press: what waits is read again as the cards come back."
  @spec count(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def count(socket), do: answers(socket)

  @doc """
  A message of the shell's mailbox that moves a count, answered with the
  socket it leaves; `:pass` for every other message.
  """
  @spec heard(term(), Phoenix.LiveView.Socket.t()) :: {:ok, Phoenix.LiveView.Socket.t()} | :pass
  # An offer of several files is announced once per file: the messages
  # already queued behind this one ask for the same count.
  def heard(%Bus.FileOffer{}, socket) do
    drain(Bus.FileOffer)
    {:ok, offers(socket)}
  end

  def heard(%Bus.Attention{}, socket) do
    drain(Bus.Attention)
    {:ok, answers(socket)}
  end

  # The stream's grant reached its deadline: opened again through the
  # gate, which decides it afresh.
  def heard(
        {:hear_answers, grant_id},
        %{assigns: %{hearing: %{grant: %{grant_id: grant_id}}}} = socket
      ),
      do: {:ok, hear(socket)}

  def heard({:hear_answers, _ended}, socket), do: {:ok, socket}

  # A passkey was offered or decided, one's time ended, or a session of
  # the person's began, as the first sign-in with one added does.
  def heard(%Notify{kind: :passkey_waiting}, socket), do: {:ok, passkeys(socket)}
  def heard(:waiting_passkeys, socket), do: {:ok, passkeys(socket)}

  def heard(
        %Bus.Session{user_id: user_id},
        %{assigns: %{waiting: %{passkeys: count}, context: %{user_id: user_id}}} = socket
      )
      when count > 0,
      do: {:ok, passkeys(socket)}

  def heard(%Bus.Session{}, socket), do: {:ok, socket}
  def heard(_other, _socket), do: :pass

  defp drain(struct) do
    receive do
      %{__struct__: ^struct} -> drain(struct)
    after
      0 -> :ok
    end
  end

  defp put(socket, key, count),
    do: assign(socket, :waiting, Map.put(socket.assigns.waiting, key, count))

  # A read that fails shows none: the Devices page says it failed.
  defp passkeys(socket) do
    case WaitingPasskeys.read(socket.assigns.context) do
      {:ok, waiting} -> put(socket, :passkeys, length(waiting))
      {:error, _unread} -> put(socket, :passkeys, 0)
    end
  end

  defp offers(socket) do
    case PrismWeb.Ops.call_tool(socket, "file.offers", %{}) do
      {:ok, %{inbox: inbox}} -> put(socket, :offers, length(PrismWeb.FilesLive.awaiting(inbox)))
      _unread -> socket
    end
  end

  # A refused open leaves the count as the last read gave it.
  defp hear(socket) do
    ctx = socket.assigns.context
    actor = Sanctum.Context.actor(ctx)

    case socket.assigns.hearing do
      %{topic: topic} -> Bus.unsubscribe(actor, topic)
      nil -> :ok
    end

    with true <- is_binary(ctx.user_id),
         {:ok, grant} <- Sanctum.Gate.open_stream(ctx, @answers, ctx.user_id),
         topic = Bus.granted_topic(actor, grant),
         :ok <- Bus.subscribe(actor, topic) do
      remaining = max(DateTime.diff(grant.deadline, DateTime.utc_now(), :millisecond), 0)
      Process.send_after(self(), {:hear_answers, grant.grant_id}, remaining)

      socket
      |> assign(:hearing, %{grant: grant, topic: topic})
      |> answers()
    else
      _refused -> assign(socket, :hearing, nil)
    end
  end

  # The stream's current state is read as its declaration reads it,
  # projected to the grant's fields, as every holder of a stream reads it.
  defp answers(%{assigns: %{hearing: %{grant: grant}}} = socket) do
    with {:ok, {_provider, %Prima.Provider.Stream{refresh: {module, function}}}} <-
           Sanctum.Catalog.lookup_stream(@answers),
         {:ok, items} when is_list(items) <-
           apply(module, function, [socket.assigns.context, grant.subject]) do
      count =
        items
        |> Enum.map(&Prima.StreamGrant.project(grant, &1))
        |> Enum.count(&match?(%{"destination" => %{kind: "ref"}}, &1))

      put(socket, :answers, count)
    else
      _unread -> socket
    end
  end

  defp answers(socket), do: socket
end
