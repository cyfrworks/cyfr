# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.FilesLive do
  @moduledoc """
  The person's files, one tree: the folders the storage layout shows a
  person, each in its tier and, at the top, with one line saying what it
  holds. `data/` is theirs to fill and clear; `entries/` and `aqua/` hold
  what their own pages manage, whose files are edited in place; `threads/` holds the files of Aqua's threads, read and deleted
  here and written by their threads; `notes/` is read here and managed on
  its own page. The server's own storage is not a folder at all.

  Every read and change goes through the `file` tool; the bytes of a
  file are downloaded from `PrismWeb.FileController`. The folder in view
  rides the URL (`?p=data/reports`), so a location is a link. A picture
  shows in the open panel only when its bytes begin as one of the raster
  types a browser draws and never runs; anything else is downloaded.

  A new folder is held by the page, listed in its parent and opened,
  until a file is written there: storage keeps no empty folder. A held
  folder offers one action, Remove, which lets it go with every held
  folder under it; once a file lands in it, it is a stored folder. Rename
  and Move are both `file.move`, a rename keeping the folder and a move
  the name, offered on stored files and folders under `data/`, where a
  move works.

  ## Sending a copy

  Files picked under `data/` are offered, through `file.offer`, to a
  person picked from those the person sits with in a shared thread
  (`Sanctum.SharedThreads.people_in_threads_with/1`). "Sent to you" lists what
  `file.offers` answers: the offers waiting for the person, each with its
  files' names and sizes and its sender, accepted into the folder the
  answer names unless the person names another, or declined; the files
  accepted here that are still landing, or that could not be delivered;
  and, under "Sent", the offers the person sent, each withdrawn while it waits.
  An offer accepted here stays listed while the page is open, saying what
  its receipts say: still landing, not delivered, or landed, with the
  folder and a way there only once it has landed.
  Nothing of an offered file's bytes reaches the page before it lands.
  The page reads the offers again whenever the person's own topic
  (`Cyfr.Bus.file_offers/1`) says one of theirs moved.

  ## What a press answers

  Each press is answered where it was made (`answer/4`, drawn by
  `PrismWeb.CoreComponents.row_answer/1`): a refusal in the row or under
  the form pressed, and what was done beside the thing it was done to,
  which is marked for a moment (`made/2`). Both go at the next press. A
  notice says only what has no place left: a file deleted, a held folder
  removed, a file moved out of the folder in view, an offer declined.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  alias Cyfr.Bus
  alias PrismWeb.Ops
  alias Sanctum.Tenancy.Users

  @impl true
  def mount(_params, _session, socket) do
    ctx = socket.assigns.context

    if connected?(socket) and is_binary(ctx.user_id) do
      Bus.subscribe_global(ctx.instance, Bus.file_offers(ctx.user_id))
      send(self(), :load_offers)
    end

    {:ok,
     socket
     |> assign(:page_title, "Files")
     |> assign(:active_nav, "files")
     |> assign(:path, "")
     |> assign(:listing, nil)
     |> assign(:loading, true)
     |> assign(:open, nil)
     |> assign(:editing, false)
     |> assign(:upload_error, nil)
     |> assign(:selected, MapSet.new())
     |> assign(:picker, nil)
     |> assign(:offers, nil)
     |> assign(:people, %{})
     |> assign(:new_folders, MapSet.new())
     |> assign(:naming, nil)
     |> assign(:relocating, nil)
     |> assign(:accepted, [])
     |> assign(:answer, nil)
     |> assign(:made, MapSet.new())
     |> allow_upload(:files,
       accept: :any,
       max_entries: 10,
       max_file_size: Arca.Files.max_write()
     )}
  end

  @doc """
  The offers of a `file.offers` inbox still waiting for the person:
  offered and not yet past their expiry, one entry per offer carrying its
  files, in the order the inbox lists them. The Files page lists these and
  the dock counts them.
  """
  @spec awaiting([map()]) :: [map()]
  def awaiting(inbox) when is_list(inbox) do
    now = DateTime.utc_now()

    inbox
    |> Enum.filter(&(&1.status == "offered" and DateTime.compare(&1.expires_at, now) == :gt))
    |> by_offer()
  end

  # One entry per offer, in the order the listing first names it, with the
  # files it carries.
  defp by_offer(rows) do
    {order, offers} =
      Enum.reduce(rows, {[], %{}}, fn %{offer_id: id} = row, {order, offers} ->
        file = %{filename: row.filename, size: row.size}

        case offers do
          %{^id => offer} ->
            {order, Map.put(offers, id, %{offer | files: offer.files ++ [file]})}

          _new ->
            offer = row |> Map.drop([:filename, :size]) |> Map.put(:files, [file])
            {[id | order], Map.put(offers, id, offer)}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(offers, &1))
  end

  @impl true
  def handle_params(params, _uri, socket) do
    path = params |> Map.get("p", "") |> String.trim("/")

    socket =
      socket
      |> assign(:path, path)
      |> assign(:open, nil)
      |> assign(:editing, false)
      |> assign(:naming, nil)
      |> assign(:relocating, nil)

    if connected?(socket) do
      send(self(), :load)
      {:noreply, assign(socket, :loading, true)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:load, socket), do: {:noreply, load(socket)}

  def handle_info(:load_offers, socket), do: {:noreply, load_offers(socket)}

  # An offer of several files is announced once per file: the messages
  # already queued behind this one ask for the same read, so one serves
  # them all. Each is applied to the accepted cards first, so a landing or
  # a failure the page heard settles its card whatever the read answers.
  def handle_info(%Bus.FileOffer{} = message, socket) do
    messages = [message | drain_offer_messages([])]

    {:noreply,
     socket
     |> update(:accepted, &Enum.reduce(messages, &1, fn m, cards -> heard(cards, m) end))
     |> load_offers()}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # ---- presses ------------------------------------------------------------

  # The page's presses.
  @events ~w(accept ask_delete cancel_edit cancel_new_folder cancel_relocate cancel_upload changed clear_selection close close_picker create_folder decline delete edit move navigate new_folder open open_picker relocate remove save send_copy toggle_select upload validate withdraw)

  # A new press: what the last one answered in its place, and what it
  # marked as just made, are no longer news.
  @impl true
  def handle_event(name, params, socket) when name in @events,
    do: event(name, params, pressed(socket))

  defp pressed(socket), do: assign(socket, answer: nil, made: MapSet.new())

  # What a press answered, said where it was pressed: `at` names the place
  # (`{:row, path}`, `{:offer, id}`, `{:sent, id}`, or a
  # form, `:folder`, `:move`, `:upload`, `:open`, `:picker`, `:listing`;
  # `:choice` is the upload's file picker).
  defp refused(socket, at, words), do: answer(socket, at, :refused, List.wrap(words))
  defp said(socket, at, words), do: answer(socket, at, :said, List.wrap(words))

  defp answer(socket, at, kind, lines),
    do: assign(socket, :answer, %{at: at, kind: kind, lines: lines})

  # The thing just made, saved, moved or sent is marked where it stands.
  defp made(socket, keys),
    do: update(socket, :made, &MapSet.union(&1, MapSet.new(List.wrap(keys))))

  # ---- navigation ----------------------------------------------------------

  defp event("navigate", %{"path" => path}, socket) do
    {:noreply, push_patch(socket, to: folder_href(socket.assigns.athanor_route, path))}
  end

  defp event("open", %{"path" => path}, socket) do
    case Ops.call_tool(socket, "file.read", %{"path" => path}) do
      {:ok, file} ->
        {:noreply,
         socket
         |> assign(:open, Map.put(file, :picture, picture(file)))
         |> assign(:editing, false)}

      {:error, reason} ->
        {:noreply, refused(socket, {:row, path}, Ops.error_message(reason))}
    end
  end

  defp event("close", _params, socket) do
    {:noreply, socket |> assign(:open, nil) |> assign(:editing, false)}
  end

  # ---- editing --------------------------------------------------------------

  defp event("edit", _params, socket), do: {:noreply, assign(socket, :editing, true)}

  defp event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, :editing, false)}

  defp event("save", %{"content" => content}, %{assigns: %{open: %{path: path}}} = socket) do
    case Ops.call_tool(socket, "file.write", %{"path" => path, "content" => content}) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:editing, false)
         |> assign(:open, %{socket.assigns.open | content: content, size: byte_size(content)})
         |> load()
         |> said(:open, "Saved #{path}")
         |> made(path)}

      {:error, reason} ->
        {:noreply, refused(socket, :open, Ops.error_message(reason))}
    end
  end

  defp event("save", _params, socket), do: {:noreply, socket}

  # A delete is asked first on the system layer's card, which names a
  # folder's as removing all it holds.
  defp event("ask_delete", %{"path" => path}, socket) do
    {what, sentence} =
      case socket.assigns.listing do
        %{entries: entries} ->
          if Enum.any?(
               entries,
               &(&1.kind == :dir and child(socket.assigns.path, &1.name) == path)
             ),
             do: {"folder", "The folder and everything in it are removed"},
             else: {"file", "The file is removed"}

        _unread ->
          {"file", "The file is removed"}
      end

    {:noreply,
     PrismWeb.SystemLayer.ask(socket, %{
       title: "Delete #{path}?",
       sentence: sentence <> ". It cannot be brought back.",
       label: "Delete #{what}",
       event: "delete",
       params: %{"path" => path}
     })}
  end

  defp event("delete", %{"path" => path}, socket), do: {:noreply, delete(socket, path)}

  # A held folder has nothing stored: Remove lets it go, with every held
  # folder under it.
  defp event("remove", %{"path" => path}, socket) do
    {:noreply,
     socket
     |> update(:new_folders, &forget(&1, path))
     |> put_flash(:info, "Removed the empty folder #{path}")}
  end

  # ---- folders, rename and move -------------------------------------------

  defp event("new_folder", _params, socket),
    do: {:noreply, socket |> assign(:naming, :folder) |> assign(:relocating, nil)}

  defp event("cancel_new_folder", _params, socket),
    do: {:noreply, assign(socket, :naming, nil)}

  defp event("create_folder", %{"name" => name}, socket) do
    name = String.trim(name)

    case folder_name(name, socket.assigns) do
      :ok ->
        folder = child(socket.assigns.path, name)

        {:noreply,
         socket
         |> update(:new_folders, &MapSet.put(&1, folder))
         |> assign(:naming, nil)
         |> push_patch(to: folder_href(socket.assigns.athanor_route, folder))}

      {:error, message} ->
        {:noreply, refused(socket, :folder, message)}
    end
  end

  defp event("relocate", %{"path" => path, "mode" => mode}, socket)
       when mode in ~w(rename move) do
    {:noreply, socket |> assign(:relocating, %{path: path, mode: mode}) |> assign(:naming, nil)}
  end

  defp event("cancel_relocate", _params, socket),
    do: {:noreply, assign(socket, :relocating, nil)}

  defp event("move", params, %{assigns: %{relocating: %{path: path, mode: mode}}} = socket),
    do: {:noreply, move(socket, path, destination(path, mode, params))}

  defp event("move", _params, socket), do: {:noreply, socket}

  # ---- uploads --------------------------------------------------------------

  # A field of a form changed: what the last press answered, a refusal
  # under that field among it, is gone with the press (`pressed/1`).
  defp event("changed", _params, socket), do: {:noreply, socket}

  defp event("validate", _params, socket),
    do: {:noreply, assign(socket, :upload_error, nil)}

  defp event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :files, ref)}

  defp event("upload", _params, socket) do
    folder = socket.assigns.path

    outcomes =
      consume_uploaded_entries(socket, :files, fn %{path: tmp}, entry ->
        # arca:bypass-ok=D — Plug-managed upload tmp file.
        bytes = File.read!(tmp)
        target = Enum.join(Enum.reject([folder, entry.client_name], &(&1 == "")), "/")

        result =
          Ops.call_tool(socket, "file.write", %{
            "path" => target,
            "content" => Base.encode64(bytes),
            "encoding" => "base64"
          })

        {:ok, {target, result}}
      end)

    failed =
      for {target, {:error, reason}} <- outcomes, do: "#{target}: #{Ops.error_message(reason)}"

    landed = for {target, {:ok, _}} <- outcomes, do: target

    # The files that landed are marked in the listing; each that did not
    # is said under the form, with why.
    socket = socket |> load() |> made(landed)

    socket =
      cond do
        failed != [] -> refused(socket, :upload, failed)
        landed != [] -> said(socket, :upload, "Uploaded #{count(landed, "file")}")
        # Nothing was chosen: said under the picker, until a file is.
        true -> refused(socket, :choice, "Choose a file first.")
      end

    {:noreply, socket}
  end

  # ---- sending a copy -------------------------------------------------------

  defp event("toggle_select", %{"path" => path}, socket) do
    if offerable?(path) do
      {:noreply,
       update(socket, :selected, fn selected ->
         if MapSet.member?(selected, path),
           do: MapSet.delete(selected, path),
           else: MapSet.put(selected, path)
       end)}
    else
      {:noreply, socket}
    end
  end

  defp event("clear_selection", _params, socket),
    do: {:noreply, socket |> assign(:selected, MapSet.new()) |> assign(:picker, nil)}

  # Who the person may send to is read when they ask, so the list is as
  # current as the moment they pick from it.
  defp event("open_picker", _params, socket) do
    ctx = socket.assigns.context

    picker =
      case Sanctum.SharedThreads.people_in_threads_with(ctx.instance, ctx.user_id) do
        {:ok, people} ->
          people

        {:error, _reason} ->
          :error
      end

    {:noreply, assign(socket, :picker, picker)}
  end

  defp event("close_picker", _params, socket), do: {:noreply, assign(socket, :picker, nil)}

  defp event("send_copy", %{"to" => to}, socket) when is_binary(to) and to != "" do
    paths = socket.assigns.selected |> MapSet.to_list() |> Enum.sort()

    case Ops.call_tool(socket, "file.offer", %{"paths" => paths, "to" => to}) do
      {:ok, %{files: files} = offered} ->
        # The offer stands under Sent, marked, with what was offered.
        {:noreply,
         socket
         |> assign(:selected, MapSet.new())
         |> assign(:picker, nil)
         |> load_offers()
         |> said(:sent, "Offered a copy of #{count(files, "file")}")
         |> made({:sent, Map.get(offered, :offer_id)})}

      {:error, reason} ->
        {:noreply, refused(socket, :picker, Ops.error_message(reason))}
    end
  end

  defp event("send_copy", _params, socket),
    do: {:noreply, refused(socket, :picker, "Pick who to send the copy to.")}

  defp event("accept", %{"offer_id" => offer_id} = params, socket) do
    args =
      case params |> Map.get("folder", "") |> String.trim() do
        "" -> %{"offer_id" => offer_id}
        folder -> %{"offer_id" => offer_id, "folder" => folder}
      end

    case Ops.call_tool(socket, "file.accept", args) do
      {:ok, %{folder: folder, receipts: receipts}} ->
        card = accepted(socket.assigns, offer_id, folder, receipts)

        {:noreply,
         socket
         |> update(:accepted, &[card | &1])
         |> load_offers()
         |> load()
         # The accepted card says how its delivery stands, and goes on
         # saying it as that changes; it is marked, and nothing else is said.
         |> made({:accepted, offer_id})}

      {:error, reason} ->
        {:noreply,
         socket |> load_offers() |> offer_refused(:offer, offer_id, Ops.error_message(reason))}
    end
  end

  defp event("decline", %{"offer_id" => offer_id}, socket),
    do: {:noreply, end_offer(socket, "file.decline", offer_id, "Declined")}

  defp event("withdraw", %{"offer_id" => offer_id}, socket),
    do: {:noreply, end_offer(socket, "file.withdraw", offer_id, "Withdrawn")}

  # An offer declined leaves the list, and one withdrawn stays under Sent
  # as withdrawn: what was done is said in its row while it is listed, and
  # as a notice once it is not. A refusal likewise.
  defp end_offer(socket, operation, offer_id, done) do
    part = if operation == "file.withdraw", do: :sent, else: :offer

    case Ops.call_tool(socket, operation, %{"offer_id" => offer_id}) do
      {:ok, _} ->
        socket = load_offers(socket)

        if offer_listed?(socket, part, offer_id),
          do: socket |> said({part, offer_id}, done) |> made({part, offer_id}),
          else: put_flash(socket, :info, done)

      {:error, reason} ->
        socket |> load_offers() |> offer_refused(part, offer_id, Ops.error_message(reason))
    end
  end

  defp offer_refused(socket, part, offer_id, words) do
    if offer_listed?(socket, part, offer_id),
      do: refused(socket, {part, offer_id}, words),
      else: put_flash(socket, :error, words)
  end

  defp offer_listed?(%{assigns: %{offers: %{awaiting: waiting}}}, :offer, id),
    do: Enum.any?(waiting, &(&1.offer_id == id))

  defp offer_listed?(%{assigns: %{offers: %{sent: sent}}}, :sent, id),
    do: Enum.any?(sent, &(&1.offer_id == id))

  defp offer_listed?(_socket, _part, _id), do: false

  # What the Inbox keeps of an offer accepted here: its files, as the
  # acceptance's own receipts name them and with those already published
  # counted as landed; who sent it, by the name the page showed (the
  # answer does not carry the sender); the folder it was accepted into;
  # and its delivery as the receipts say. The folder an answer
  # names, `<into>/<offer>[-<n>]/`, is where the files are only once every
  # receipt is published; its parent is the folder accepted into.
  defp accepted(%{offers: offers, people: people}, offer_id, folder, receipts) do
    offer =
      if is_map(offers), do: Enum.find(offers.awaiting, &(&1.offer_id == offer_id)), else: nil

    %{
      offer_id: offer_id,
      into: folder |> String.trim_trailing("/") |> Path.dirname(),
      from: person(people, offer && offer.sender),
      files: Enum.map(receipts, &Map.take(&1, [:filename, :size])),
      landed:
        for(
          %{delivery: "landed", filename: name} <- receipts,
          into: MapSet.new(),
          do: name
        ),
      delivery: delivery(Enum.map(receipts, & &1.delivery), folder)
    }
  end

  # Each receipt's delivery as its owner reads it (`file.accept`'s
  # `delivery`).
  defp delivery([_ | _] = deliveries, folder) do
    cond do
      "failed" in deliveries -> :failed
      Enum.all?(deliveries, &(&1 == "landed")) -> {:landed, folder}
      true -> :landing
    end
  end

  defp delivery([], _folder), do: :landing

  # What the page heard of a card's offer: a failed file fails it; a
  # landed file counts, and the card has landed once every file it lists
  # has, in a folder under the one it was accepted into, since the message
  # names no path. Only a card not yet settled moves.
  defp heard(cards, %Bus.FileOffer{kind: kind, offer_id: id, filename: filename})
       when kind in [:failed, :landed] do
    Enum.map(cards, fn
      %{offer_id: ^id, delivery: :landing} = card ->
        heard_file(card, kind, filename)

      %{offer_id: ^id, delivery: {:unlisted, _into}} = card ->
        heard_file(card, kind, filename)

      card ->
        card
    end)
  end

  defp heard(cards, _message), do: cards

  defp heard_file(card, :failed, _filename), do: %{card | delivery: :failed}

  defp heard_file(card, :landed, filename) do
    landed = MapSet.put(card.landed, filename)
    names = MapSet.new(card.files, & &1.filename)

    if MapSet.subset?(names, landed),
      do: %{card | landed: landed, delivery: {:landed_under, card.into}},
      else: %{card | landed: landed}
  end

  # A card still landing takes what `file.offers` now lists of its
  # receipts: a failed one fails it and one still received keeps it
  # landing. None listed proves nothing, since retention removes a failed
  # receipt too: the card says it no longer knows, and only a landing it
  # heard says it landed.
  defp redelivered(cards, receipts) do
    Enum.map(cards, fn
      %{delivery: :landing, offer_id: id} = card ->
        statuses = for %{offer_id: ^id, status: status} <- receipts, do: status

        cond do
          "failed" in statuses -> %{card | delivery: :failed}
          statuses != [] -> card
          true -> %{card | delivery: {:unlisted, card.into}}
        end

      card ->
        card
    end)
  end

  # Only a file under `data/` is offered; the operation holds to it too.
  defp offerable?(path), do: String.starts_with?(path, "data/")

  defp in_data?(folder), do: folder == "data" or offerable?(folder)

  defp drain_offer_messages(acc) do
    receive do
      %Bus.FileOffer{} = message -> drain_offer_messages([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp move(socket, path, to) do
    case Ops.call_tool(socket, "file.move", %{"path" => path, "to" => to}) do
      {:ok, %{moved: moved, to: to}} ->
        open = if match?(%{path: ^moved}, socket.assigns.open), do: nil, else: socket.assigns.open

        socket
        |> assign(:relocating, nil)
        |> assign(:open, open)
        |> assign(:editing, false)
        |> update(:selected, &MapSet.delete(&1, moved))
        |> update(:new_folders, &forget(&1, moved))
        |> load()
        |> moved(moved, to)

      {:error, reason} ->
        refused(socket, :move, Ops.error_message(reason))
    end
  end

  # A file renamed, or moved within the folder in view, is marked where it
  # now stands; one moved out of view is said, there being no row.
  defp moved(socket, from, to) do
    if parent(to) == socket.assigns.path,
      do: socket |> said({:row, to}, "Moved #{from} to #{to}") |> made(to),
      else: put_flash(socket, :info, "Moved #{from} to #{to}")
  end

  # The held folders at or under `path`.
  defp forget(held, path),
    do: MapSet.reject(held, &(&1 == path or String.starts_with?(&1, path <> "/")))

  defp delete(socket, path) do
    case Ops.call_tool(socket, "file.delete", %{"path" => path}) do
      {:ok, _} ->
        open = if match?(%{path: ^path}, socket.assigns.open), do: nil, else: socket.assigns.open

        socket
        |> assign(:open, open)
        |> assign(:editing, false)
        |> update(:selected, &MapSet.delete(&1, path))
        |> put_flash(:info, "Deleted #{path}")
        |> load()

      {:error, reason} ->
        if parent(path) == socket.assigns.path,
          do: refused(socket, {:row, path}, Ops.error_message(reason)),
          else: put_flash(socket, :error, Ops.error_message(reason))
    end
  end

  # A rename keeps the folder and takes the typed name; a move keeps the
  # name and takes the typed folder.
  defp destination(path, "rename", %{"name" => name}),
    do: child(parent(path), String.trim(name))

  defp destination(path, "move", %{"folder" => folder}),
    do: child(String.trim(folder, "/") |> String.trim(), Path.basename(path))

  defp destination(path, _mode, _params), do: path

  defp folder_name("", _assigns), do: {:error, "Name the folder."}

  defp folder_name(name, %{listing: listing, path: path, new_folders: held}) do
    cond do
      String.contains?(name, "/") or Prima.PathSafety.validate_segments([name]) != :ok ->
        {:error, "'#{name}' cannot name a folder: use one name without / or .."}

      listing && Enum.any?(entries(listing, path, held), &(&1.name == name)) ->
        {:error, "'#{name}' already exists here — choose another name"}

      true ->
        :ok
    end
  end

  # ---- data -----------------------------------------------------------------

  defp load(socket) do
    case Ops.call_tool(socket, "file.list", %{"path" => socket.assigns.path}) do
      {:ok, listing} ->
        socket
        |> assign(:listing, listing)
        |> assign(:loading, false)
        |> update(:new_folders, &unheld(&1, socket.assigns.path, listing))

      {:error, reason} ->
        socket
        |> assign(:listing, nil)
        |> assign(:loading, false)
        |> refused(:listing, Ops.error_message(reason))
    end
  end

  # What the page shows of `file.offers`, and nothing more: the offers
  # waiting, the receipts with their senders, the offers sent. A failed
  # read says so rather than showing an empty inbox.
  defp load_offers(socket) do
    case Ops.call_tool(socket, "file.offers") do
      {:ok, %{inbox: inbox, outbox: outbox, receipts: receipts}} ->
        senders = Map.new(inbox, &{&1.offer_id, &1.sender})
        receipts = Enum.map(receipts, &Map.put(&1, :sender, Map.get(senders, &1.offer_id)))
        waiting = awaiting(inbox)
        sent = by_offer(outbox)

        people =
          (Enum.map(waiting, & &1.sender) ++
             Enum.map(receipts, & &1.sender) ++ Enum.map(sent, & &1.recipient))
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Map.new(&{&1, Users.public_name(socket.assigns.context.instance, &1)})

        socket
        |> assign(:offers, %{awaiting: waiting, receipts: receipts, sent: sent})
        |> assign(:people, people)
        |> update(:accepted, &redelivered(&1, receipts))

      {:error, reason} ->
        Logger.debug("[PrismWeb.FilesLive] offers not read: #{inspect(reason)}")
        assign(socket, :offers, :error)
    end
  end

  # ---- links ----------------------------------------------------------------

  defp folder_href(route, ""), do: PrismWeb.Focus.path(route, "/files")

  defp folder_href(route, path),
    do: PrismWeb.Focus.path(route, "/files?" <> URI.encode_query(%{"p" => path}))

  defp download_href(route, path) do
    encoded =
      path
      |> String.split("/")
      |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)

    PrismWeb.Focus.path(route, "/files/download/" <> encoded)
  end

  defp child(path, name), do: Enum.join(Enum.reject([path, name], &(&1 == "")), "/")

  defp parent(path), do: path |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")

  # What the listing shows stored is held no more, nor is any folder above
  # it: a child listed under the folder in view, and that folder itself
  # once anything is in it.
  defp unheld(held, path, %{entries: entries}) do
    stored = Enum.map(entries, &child(path, &1.name)) ++ if(entries != [], do: [path], else: [])

    MapSet.reject(held, fn folder ->
      Enum.any?(stored, &(&1 == folder or String.starts_with?(&1, folder <> "/")))
    end)
  end

  # The folder's entries with the new folders the page holds under it,
  # directories first, each by name, as the listing orders them.
  defp entries(%{entries: entries}, path, new_folders) do
    listed = MapSet.new(entries, & &1.name)

    held =
      for folder <- new_folders,
          parent(folder) == path,
          name = Path.basename(folder),
          not MapSet.member?(listed, name),
          do: %{name: name, kind: :dir, size: nil, held: true}

    Enum.sort_by(entries ++ held, &{&1.kind != :dir, &1.name})
  end

  # The raster types a browser draws and never runs, told by their first
  # bytes rather than the file's name; SVG, which can carry script, is
  # downloaded like any other file.
  defp picture(%{encoding: "base64", content: content}) do
    case Base.decode64(binary_part(content, 0, min(byte_size(content), 16))) do
      {:ok, <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>} -> "image/png"
      {:ok, <<0xFF, 0xD8, 0xFF, _::binary>>} -> "image/jpeg"
      {:ok, <<"GIF8", v, "a", _::binary>>} when v in [?7, ?9] -> "image/gif"
      {:ok, <<"RIFF", _size::binary-size(4), "WEBP", _::binary>>} -> "image/webp"
      _other -> nil
    end
  end

  defp picture(_file), do: nil

  # The breadcrumb: each folder on the way, with the path it opens.
  defp crumbs(""), do: []

  defp crumbs(path) do
    path
    |> String.split("/")
    |> Enum.scan([], fn segment, acc -> acc ++ [segment] end)
    |> Enum.map(fn segments -> {List.last(segments), Enum.join(segments, "/")} end)
  end

  # Whose hands a folder is open to: the person's and Aqua's, nobody
  # else's, so the badge never reads as a folder open to others.
  defp tier_label(:open), do: "Aqua can edit"
  defp tier_label(:shaped), do: "managed by its page"
  defp tier_label(:removable), do: "read and delete"
  defp tier_label(:read), do: "read-only"
  defp tier_label(_), do: nil

  # What each top folder holds, and whether files are put there, in one
  # line beside its name.
  defp folder_line("data"), do: "Files you and Aqua keep. You can add files here."

  defp folder_line("aqua"),
    do: "Aqua's instructions, crew and scrolls, managed on the Aqua page."

  defp folder_line("entries"),
    do: "What Aqua built: reagents and tinctures, managed in the Compendium."

  defp folder_line("threads"), do: "Files of your threads. You can read and delete them."
  defp folder_line("notes"), do: "Aqua's notes. Read and change them on the Aqua page."
  defp folder_line(_other), do: nil

  defp tier_hint(:shaped, "entries" <> _),
    do:
      "The files of each reagent and tincture, inside its version's folder, edited in " <>
        "place. Make, pull or reset one in"

  defp tier_hint(:shaped, "aqua/scrolls" <> _),
    do:
      "Your packs of scrolls, one folder each, as their authors published them. A pack of " <>
        "your own is written here: a scroll's skills/<name>/SKILL.md under a new folder " <>
        "makes one. A pack you brought in, and cyfr, change only by an update."

  defp tier_hint(:shaped, "aqua" <> _),
    do:
      "Aqua's instructions, its crew and its scrolls, edited in place. Create, disable or " <>
        "reset its instructions and crew from the Aqua page, and the scrolls under What Aqua " <>
        "may use, in Settings."

  defp tier_hint(:read, "notes" <> _),
    do: "Aqua's notes, kept out of threads. Read and change them under Notes on the Aqua page."

  defp tier_hint(:removable, "threads" <> _),
    do:
      "The files of Aqua's threads, one folder per thread and per post. Deleting one " <>
        "frees its space; the post then says the file was removed."

  defp tier_hint(_tier, _path), do: nil

  defp size_label(nil), do: ""
  defp size_label(bytes), do: format_bytes(bytes)

  defp writable?(nil), do: false
  defp writable?(%{tier: tier}), do: tier in [:open, :shaped]

  defp count([_one], noun), do: "1 #{noun}"
  defp count(list, noun), do: "#{length(list)} #{noun}s"

  defp person(people, user_id), do: Map.get(people, user_id) || "someone"

  # What the upload has chosen, in words.
  defp chosen([]), do: "No file chosen"
  defp chosen([_one]), do: "1 file chosen"
  defp chosen(entries), do: "#{length(entries)} files chosen"

  defp sent_status("offered"), do: "waiting"
  defp sent_status(status), do: status

  # Whether the last press answered at `at`.
  defp answered?(%{at: at}, at), do: true
  defp answered?(_answer, _at), do: false

  # A field drawn as `input/1` draws one, in the page's own forms.
  defp field_class,
    do:
      "min-h-11 rounded-md border border-border-control bg-surface-base px-3 font-mono text-read text-text-primary"

  # ---- render ---------------------------------------------------------------

  attr :answer, :any, required: true
  attr :at, :any, required: true
  attr :class, :string, default: nil
  # A form whose refusal stands under its field (`refused_at/2`) draws only
  # what was done here; one refused as a whole names the id its form is
  # described by.
  attr :field, :boolean, default: false
  attr :id, :string, default: nil

  # What the last press answered here, if it was pressed here.
  defp answer_at(assigns) do
    ~H"""
    <div
      :if={answered?(@answer, @at) and not (@field and @answer.kind == :refused)}
      id={@id}
      class={@class}
      data-answer-at
    >
      <.row_answer answer={@answer} />
    </div>
    """
  end

  # The refusal of the last press at `at`, for the field it is about.
  defp refused_at(%{at: at, kind: :refused, lines: lines}, at), do: Enum.join(lines, " ")
  defp refused_at(_answer, _at), do: nil

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :crumbs, crumbs(assigns.path))

    ~H"""
    <div class="space-y-6" id="files-page" phx-hook="LocalTimes">
      <.page_header title="Files" explain="Your files on this CYFR, and Aqua's." />

      <nav
        id="files-crumbs"
        class="flex flex-wrap items-center gap-1 text-read text-text-secondary"
      >
        <button
          type="button"
          phx-click="navigate"
          phx-value-path=""
          class="hover:text-text-primary"
        >
          Your files
        </button>
        <span :for={{name, path} <- @crumbs} class="flex items-center gap-1">
          <span class="text-text-muted">/</span>
          <button
            type="button"
            phx-click="navigate"
            phx-value-path={path}
            class="hover:text-text-primary"
          >
            {name}
          </button>
        </span>
        <span
          :if={@listing && @listing.tier}
          data-test="files-tier"
          class="ml-2 inline-flex items-center rounded-md border border-border-default px-1.5 py-0.5 text-label font-medium text-text-secondary"
        >
          {tier_label(@listing.tier)}
        </span>
      </nav>

      <p
        :if={@listing && tier_hint(@listing.tier, @path)}
        class="max-w-prose-line text-note text-text-muted"
      >
        {tier_hint(@listing.tier, @path)}
        <.link
          :if={@listing.tier == :shaped and String.starts_with?(@path, "entries")}
          navigate={PrismWeb.Focus.path(@athanor_route, "/compendium")}
          data-test="files-compendium-page"
          class="underline"
        >the Compendium</.link>
      </p>

      <.answer_at answer={@answer} at={:listing} />

      <div
        :if={MapSet.size(@selected) > 0}
        id="files-selection"
        class="flex flex-wrap items-center gap-3 text-read text-text-secondary"
      >
        <span>{MapSet.size(@selected)} selected</span>
        <.button id="files-send-copy" variant="secondary" size="sm" phx-click="open_picker">
          Send a copy
        </.button>
        <.button variant="ghost" size="sm" phx-click="clear_selection">Clear</.button>
      </div>

      <.part
        :if={@picker}
        id="send-copy"
        title="Send a copy"
        explain={"A copy of #{count(MapSet.to_list(@selected), "file")}, taken now, for someone you share a thread with. Nothing lands until they accept it."}
      >
        <div class="space-y-3">
          <.field_refusal :if={@picker == :error}>
            Who you share a thread with could not be read. Try again.
          </.field_refusal>
          <p :if={@picker == []} class="text-read text-text-muted">
            You share no thread with anyone yet.
          </p>
          <form
            :if={is_list(@picker) and @picker != []}
            id="send-copy-form"
            phx-submit="send_copy"
            phx-change="changed"
            aria-describedby="send-copy-answer"
            class="space-y-3"
          >
            <.tick_field
              :for={person <- @picker}
              label={person.name}
              for={"send-copy-to-" <> person.user_id}
              hint={if is_binary(person.email) and person.email != person.name, do: person.email}
              class="items-center"
            >
              <input
                type="radio"
                id={"send-copy-to-" <> person.user_id}
                name="to"
                value={person.user_id}
              />
            </.tick_field>
            <.answer_at answer={@answer} at={:picker} id="send-copy-answer" />
            <div class="flex gap-2">
              <.button type="submit" size="sm">Send</.button>
              <.button type="button" variant="ghost" size="sm" phx-click="close_picker">
                Cancel
              </.button>
            </div>
          </form>
          <.button
            :if={not is_list(@picker) or @picker == []}
            variant="ghost"
            size="sm"
            phx-click="close_picker"
          >
            Close
          </.button>
        </div>
      </.part>

      <.card :if={@relocating}>
        <form id="files-move" phx-submit="move" phx-change="changed" class="space-y-3">
          <.form_field
            :if={@relocating.mode == "rename"}
            label={"Rename #{@relocating.path} to"}
            for="files-move-name"
            refusal={refused_at(@answer, :move)}
          >
            <.input
              id="files-move-name"
              name="name"
              value={Path.basename(@relocating.path)}
              class="font-mono"
            />
          </.form_field>
          <.form_field
            :if={@relocating.mode == "move"}
            label={"Move #{@relocating.path} into the folder"}
            for="files-move-folder"
            refusal={refused_at(@answer, :move)}
          >
            <.input
              id="files-move-folder"
              name="folder"
              value={parent(@relocating.path)}
              class="font-mono"
            />
          </.form_field>
          <.answer_at answer={@answer} at={:move} field />
          <div class="flex gap-2">
            <.button type="submit" size="sm">
              {if @relocating.mode == "rename", do: "Rename", else: "Move"}
            </.button>
            <.button type="button" variant="ghost" size="sm" phx-click="cancel_relocate">
              Cancel
            </.button>
          </div>
        </form>
      </.card>

      <%!-- The listing and the preview beside it follow the page's width (the
            page's main, a size container), and the rows follow the
            listing's (a size container too), never the window's: beside
            Aqua's docked panel the page is narrow on a wide screen. --%>
      <div class="grid grid-cols-1 gap-6 @3xl:grid-cols-5">
        <.card class={if @open, do: "@container @3xl:col-span-2", else: "@container @3xl:col-span-5"}>
          <div :if={@path != "" and writable?(@listing)} class="mb-3 space-y-2">
            <.button
              :if={is_nil(@naming)}
              id="files-new-folder"
              variant="ghost"
              size="sm"
              phx-click="new_folder"
            >
              New folder
            </.button>
            <form
              :if={@naming == :folder}
              id="files-folder-form"
              phx-submit="create_folder"
              phx-change="changed"
              class="space-y-2"
            >
              <.form_field
                label="The new folder's name"
                for="files-folder-name"
                refusal={refused_at(@answer, :folder)}
              >
                <.input id="files-folder-name" name="name" class="font-mono" />
              </.form_field>
              <div class="flex flex-wrap items-center gap-2">
                <.button type="submit" size="sm">Create</.button>
                <.button type="button" variant="ghost" size="sm" phx-click="cancel_new_folder">
                  Cancel
                </.button>
              </div>
              <.answer_at answer={@answer} at={:folder} field />
            </form>
          </div>

          <div :if={@loading} class="py-8 text-center text-read text-text-muted">Loading...</div>

          <div
            :if={!@loading && @listing && entries(@listing, @path, @new_folders) == []}
            class="py-8"
          >
            <.empty_state message="Nothing here yet" />
          </div>

          <table
            :if={!@loading && @listing && entries(@listing, @path, @new_folders) != []}
            id="files-entries"
            class="block w-full @xl:table"
          >
            <tbody class="block divide-y divide-border-default @xl:table-row-group">
              <%!-- In a narrow listing a row wraps: its actions take a line of their own
                    under the name. A long name breaks in a wide one too, so it never
                    widens the table past the page. --%>
              <tr
                :for={entry <- entries(@listing, @path, @new_folders)}
                data-entry={child(@path, entry.name)}
                class={[
                  "flex flex-wrap items-center hover:bg-surface-overlay @xl:table-row",
                  made_class(MapSet.member?(@made, child(@path, entry.name)))
                ]}
              >
                <td :if={in_data?(@path)} class="w-6 py-2 pl-3 @xl:table-cell">
                  <input
                    :if={entry.kind == :file}
                    type="checkbox"
                    phx-click="toggle_select"
                    phx-value-path={child(@path, entry.name)}
                    checked={MapSet.member?(@selected, child(@path, entry.name))}
                    aria-label={"Pick #{entry.name}"}
                    class="rounded-md border-border-default"
                  />
                </td>
                <td class="min-w-0 flex-1 px-3 py-2 text-read @xl:table-cell">
                  <button
                    :if={entry.kind == :dir}
                    type="button"
                    phx-click="navigate"
                    phx-value-path={child(@path, entry.name)}
                    class="flex items-center gap-2 text-text-primary hover:underline"
                  >
                    <.icon name="folder" class="h-4 w-4 shrink-0 text-text-muted" />
                    <span class="font-mono break-all text-left @xl:break-normal @xl:wrap-anywhere">{entry.name}/</span>
                  </button>
                  <%!-- At the top, what each folder holds and whether files go there. --%>
                  <p
                    :if={@path == "" and folder_line(entry.name)}
                    data-test="folder-line"
                    class="mt-0.5 pl-6 text-note text-text-secondary"
                  >
                    {folder_line(entry.name)}
                  </p>
                  <button
                    :if={entry.kind == :file}
                    type="button"
                    phx-click="open"
                    phx-value-path={child(@path, entry.name)}
                    class="flex items-center gap-2 text-text-primary hover:underline"
                  >
                    <.icon name="document" class="h-4 w-4 shrink-0 text-text-muted" />
                    <span class="font-mono break-all text-left @xl:break-normal @xl:wrap-anywhere">{entry.name}</span>
                  </button>
                  <.answer_at
                    answer={@answer}
                    at={{:row, child(@path, entry.name)}}
                    class="mt-1 pl-6"
                  />
                </td>
                <td class="px-3 py-2 text-right text-note whitespace-nowrap text-text-muted @xl:table-cell">
                  {size_label(entry.size)}
                </td>
                <td
                  data-row-actions
                  class="w-full px-3 pb-2 text-left @xl:table-cell @xl:w-auto @xl:pt-2 @xl:text-right @xl:whitespace-nowrap"
                >
                  <a
                    :if={entry.kind == :file}
                    href={download_href(@athanor_route, child(@path, entry.name))}
                    class="mr-2 text-note text-text-primary underline hover:text-text-secondary"
                  >
                    Download
                  </a>
                  <button
                    :if={in_data?(@path) and not Map.get(entry, :held, false)}
                    type="button"
                    phx-click="relocate"
                    phx-value-path={child(@path, entry.name)}
                    phx-value-mode="rename"
                    class="mr-2 text-note text-text-secondary hover:text-text-primary"
                  >
                    Rename
                  </button>
                  <button
                    :if={in_data?(@path) and not Map.get(entry, :held, false)}
                    type="button"
                    phx-click="relocate"
                    phx-value-path={child(@path, entry.name)}
                    phx-value-mode="move"
                    class="mr-2 text-note text-text-secondary hover:text-text-primary"
                  >
                    Move
                  </button>
                  <%!-- The store's own answer to a delete, read by the listing: a row it refuses offers none and says why, but a top folder, which is no file to delete, says nothing. --%>
                  <.button
                    :if={not Map.get(entry, :held, false) and is_nil(entry.delete_refused)}
                    variant="danger"
                    size="sm"
                    phx-click="ask_delete"
                    phx-value-path={child(@path, entry.name)}
                  >
                    Delete
                  </.button>
                  <span
                    :if={Map.get(entry, :delete_refused) && @path != ""}
                    data-delete-refused={child(@path, entry.name)}
                    class="text-note text-text-muted"
                  >
                    {entry.delete_refused}
                  </span>
                  <button
                    :if={Map.get(entry, :held, false)}
                    type="button"
                    phx-click="remove"
                    phx-value-path={child(@path, entry.name)}
                    class="text-note text-text-secondary hover:text-text-primary"
                  >
                    Remove
                  </button>
                </td>
              </tr>
            </tbody>
          </table>

          <p :if={@listing && @listing.truncated} class="px-3 py-2 text-note text-text-muted">
            Only the first entries are shown.
          </p>

          <form
            :if={@path != "" and writable?(@listing)}
            id="files-upload"
            phx-submit="upload"
            phx-change="validate"
            aria-describedby="files-upload-answer"
            class="mt-4 space-y-2 border-t border-border-default pt-4"
          >
            <p class="break-all text-label font-medium text-text-secondary">
              Upload into {@path}/
            </p>
            <%!-- The browser's own file box says "No file chosen" once LiveView has read
                  the choice, so the page says what is chosen; Upload stands before
                  anything a choice adds, so it never moves under the pointer. --%>
            <div class="flex flex-wrap items-center gap-2">
              <label
                for={@uploads.files.ref}
                class="inline-flex cursor-pointer items-center rounded-lg border border-border-default px-3 py-1.5 text-note font-medium text-text-primary hover:bg-surface-overlay has-[:focus-visible]:border-border-focus"
              >
                Choose files
                <.live_file_input
                  upload={@uploads.files}
                  class="sr-only"
                  aria-describedby={refused_at(@answer, :choice) && "files-upload-choice-refusal"}
                />
              </label>
              <.button type="submit" size="sm" phx-disable-with="Uploading…">Upload</.button>
            </div>
            <.field_refusal :if={refused_at(@answer, :choice)} id="files-upload-choice-refusal">
              {refused_at(@answer, :choice)}
            </.field_refusal>
            <p class="text-note text-text-secondary" data-test="upload-chosen">
              {chosen(@uploads.files.entries)}
            </p>
            <div
              :for={entry <- @uploads.files.entries}
              class="flex items-start gap-2 text-note text-text-secondary"
              data-test="upload-entry"
            >
              <%!-- A name of one long word breaks, so its × stays on a narrow screen. --%>
              <span class="min-w-0 font-mono [overflow-wrap:anywhere]" data-test="upload-entry-name">
                {entry.client_name}
              </span>
              <.upload_refusal upload={@uploads.files} entry={entry} />
              <button
                type="button"
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                aria-label={"Do not upload #{entry.client_name}"}
                class="shrink-0 text-text-muted hover:text-text-primary"
              >
                ×
              </button>
            </div>
            <.upload_refusal upload={@uploads.files} />
            <.answer_at answer={@answer} at={:upload} id="files-upload-answer" />
          </form>
        </.card>

        <.card :if={@open} class="@3xl:col-span-3">
          <div id="files-open" class="space-y-3">
            <div class="flex items-center justify-between gap-2">
              <span class="min-w-0 truncate font-mono text-read text-text-primary">{@open.path}</span>
              <div class="flex shrink-0 items-center gap-1">
                <span class="text-note text-text-muted">{size_label(@open.size)}</span>
                <a
                  href={download_href(@athanor_route, @open.path)}
                  class="rounded-md px-2 py-1 text-note text-text-primary underline hover:text-text-secondary"
                >
                  Download
                </a>
                <.button
                  :if={@open.encoding == "utf8" and !@editing and writable?(@listing)}
                  variant="ghost"
                  size="sm"
                  phx-click="edit"
                >
                  Edit
                </.button>
                <button
                  type="button"
                  phx-click="close"
                  class="px-1 text-text-muted hover:text-text-primary"
                  aria-label="Close"
                >
                  ×
                </button>
              </div>
            </div>

            <.answer_at answer={@answer} at={:open} field={@editing} />

            <form
              :if={@editing}
              id="files-editor"
              phx-submit="save"
              phx-change="changed"
              class="space-y-2"
            >
              <.form_field
                label={"The text of #{Path.basename(@open.path)}"}
                for="files-editor-content"
                refusal={refused_at(@answer, :open)}
              >
                <textarea
                  id="files-editor-content"
                  name="content"
                  rows="24"
                  phx-debounce="400"
                  aria-describedby="files-editor-content-refusal"
                  class={["w-full", field_class()]}
                >{@open.content}</textarea>
              </.form_field>
              <div class="flex gap-2">
                <.button type="submit" size="sm" phx-disable-with="Saving…">Save</.button>
                <.button type="button" variant="ghost" size="sm" phx-click="cancel_edit">
                  Cancel
                </.button>
              </div>
            </form>

            <pre
              :if={!@editing and @open.encoding == "utf8"}
              class="max-h-[70vh] overflow-auto rounded-md bg-surface-base p-3 font-mono text-note break-words whitespace-pre-wrap text-text-secondary"
            >{@open.content}</pre>

            <img
              :if={@open.picture}
              id="files-picture"
              src={"data:#{@open.picture};base64,#{@open.content}"}
              alt={@open.path}
              class="max-h-[70vh] max-w-full rounded-md"
            />

            <p
              :if={@open.encoding == "base64" and is_nil(@open.picture)}
              class="text-note text-text-muted"
            >
              Binary content — download it to open.
            </p>
          </div>
        </.card>
      </div>

      <div id="files-offers" class="space-y-6">
        <.part
          id="files-sent-to-you"
          title="Sent to you"
          explain="Copies people sent you. Nothing lands here until you accept it."
        >
          <div class="space-y-3">
            <p :if={is_nil(@offers)} class="text-read text-text-muted">Loading...</p>
            <.field_refusal :if={@offers == :error}>Your offers could not be read.</.field_refusal>
            <p
              :if={is_map(@offers) and @offers.awaiting == [] and @offers.receipts == []}
              class="text-read text-text-muted"
            >
              Nothing is waiting for you.
            </p>

            <div
              :for={offer <- if(is_map(@offers), do: @offers.awaiting, else: [])}
              id={"offer-#{offer.offer_id}"}
              class="space-y-2 rounded-lg border border-border-default p-3"
            >
              <div class="flex flex-wrap items-center justify-between gap-2 text-read">
                <span class="text-text-primary" data-test="offer-who">
                  From {person(@people, offer.sender)}
                </span>
                <span class="text-note text-text-muted">
                  until <.local_time at={offer.expires_at} />
                </span>
              </div>
              <ul class="space-y-0.5 text-note text-text-secondary">
                <li :for={file <- offer.files} class="flex justify-between gap-2">
                  <span class="font-mono">{file.filename}</span>
                  <span>{size_label(file.size)}</span>
                </li>
              </ul>
              <div class="flex flex-wrap items-center gap-2">
                <form
                  id={"accept-#{offer.offer_id}"}
                  phx-submit="accept"
                  phx-change="changed"
                  class="flex flex-1 flex-wrap items-end gap-2"
                >
                  <input type="hidden" name="offer_id" value={offer.offer_id} />
                  <.form_field
                    label="The folder under data/ to accept into"
                    for={"accept-folder-#{offer.offer_id}"}
                    refusal={refused_at(@answer, {:offer, offer.offer_id})}
                    class="min-w-0 flex-1"
                  >
                    <.input
                      id={"accept-folder-#{offer.offer_id}"}
                      name="folder"
                      value={offer.folder}
                      class="font-mono"
                    />
                  </.form_field>
                  <.button type="submit" size="sm" phx-disable-with="Accepting…">Accept</.button>
                </form>
                <.button
                  variant="ghost"
                  size="sm"
                  phx-click="decline"
                  phx-value-offer_id={offer.offer_id}
                >
                  Decline
                </.button>
              </div>
              <.answer_at answer={@answer} at={{:offer, offer.offer_id}} field />
            </div>

            <div
              :for={offer <- @accepted}
              id={"accepted-#{offer.offer_id}"}
              class={[
                "space-y-2 rounded-lg border border-border-default p-3",
                made_class(MapSet.member?(@made, {:accepted, offer.offer_id}))
              ]}
            >
              <div class="flex flex-wrap items-center justify-between gap-2 text-read">
                <span
                  :if={offer.delivery == :landing}
                  class="min-w-0 text-text-primary [overflow-wrap:anywhere]"
                  data-test="accepted-said"
                >
                  From {offer.from}, accepted. It is still landing: it waits for space here, or for the next retry.
                </span>
                <span
                  :if={offer.delivery == :failed}
                  class="min-w-0 text-status-error [overflow-wrap:anywhere]"
                  data-test="accepted-said"
                >
                  From {offer.from}, accepted, but it could not be delivered. Ask them to send it again.
                </span>
                <span
                  :if={match?({:landed, _}, offer.delivery)}
                  class="min-w-0 text-text-primary [overflow-wrap:anywhere]"
                  data-test="accepted-said"
                >
                  From {offer.from}, landed in
                  <span class="font-mono">{elem(offer.delivery, 1)}</span>
                </span>
                <span
                  :if={match?({:landed_under, _}, offer.delivery)}
                  class="min-w-0 text-text-primary [overflow-wrap:anywhere]"
                  data-test="accepted-said"
                >
                  From {offer.from}, landed in a folder under
                  <span class="font-mono">{elem(offer.delivery, 1)}/</span>
                </span>
                <span
                  :if={match?({:unlisted, _}, offer.delivery)}
                  class="min-w-0 text-text-primary [overflow-wrap:anywhere]"
                  data-test="accepted-said"
                >
                  From {offer.from}, accepted. Its delivery is no longer listed; look in
                  <span class="font-mono">{elem(offer.delivery, 1)}/</span> for it.
                </span>
                <.button
                  :if={is_tuple(offer.delivery)}
                  variant="ghost"
                  size="sm"
                  phx-click="navigate"
                  phx-value-path={String.trim_trailing(elem(offer.delivery, 1), "/")}
                >
                  Open
                </.button>
              </div>
              <ul class="space-y-0.5 text-note text-text-secondary">
                <li
                  :for={file <- offer.files}
                  class="flex justify-between gap-2"
                  data-test="accepted-file"
                >
                  <span class="min-w-0 font-mono [overflow-wrap:anywhere]">{file.filename}</span>
                  <span>{size_label(file.size)}</span>
                </li>
              </ul>
            </div>

            <ul
              :if={is_map(@offers) and @offers.receipts != []}
              class="space-y-1 text-read text-text-secondary"
            >
              <li :for={receipt <- @offers.receipts} data-receipt={receipt.offer_id}>
                <span class="font-mono">{receipt.filename}</span>
                from {person(@people, receipt.sender)}
                <span :if={receipt.status == "failed"} class="text-status-error">
                  could not be delivered. Ask them to send it again.
                </span>
                <span :if={receipt.status != "failed"} class="text-text-muted">
                  is still landing: it waits for space here, or for the next retry.
                </span>
              </li>
            </ul>
          </div>
        </.part>

        <.part :if={is_map(@offers)} id="files-sent" title="Sent">
          <div class="space-y-3">
            <.answer_at answer={@answer} at={:sent} />
            <p :if={@offers.sent == []} class="text-read text-text-muted">
              You have sent no copies.
            </p>
            <div
              :for={offer <- @offers.sent}
              id={"sent-#{offer.offer_id}"}
              class={[
                "space-y-2 rounded-lg border border-border-default p-3",
                made_class(MapSet.member?(@made, {:sent, offer.offer_id}))
              ]}
            >
              <div class="flex flex-wrap items-center justify-between gap-2 text-read">
                <span class="text-text-primary" data-test="offer-who">
                  To {person(@people, offer.recipient)}
                </span>
                <span class="text-note text-text-secondary" data-test="sent-status">
                  {sent_status(offer.status)}
                </span>
              </div>
              <ul class="space-y-0.5 text-note text-text-secondary">
                <li :for={file <- offer.files} class="flex justify-between gap-2">
                  <span class="font-mono">{file.filename}</span>
                  <span>{size_label(file.size)}</span>
                </li>
              </ul>
              <.button
                :if={offer.status == "offered"}
                variant="ghost"
                size="sm"
                phx-click="withdraw"
                phx-value-offer_id={offer.offer_id}
              >
                Withdraw
              </.button>
              <.answer_at answer={@answer} at={{:sent, offer.offer_id}} />
            </div>
          </div>
        </.part>
      </div>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end
end
